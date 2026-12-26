/* rgfd_module.c --- Native dynamic module backend for helm-rgfd.
 *
 * Spawns rg/fd on a background pthread, reads and parses stdout/stderr
 * off the Emacs Lisp thread, enforces the candidate limit, and notifies
 * Emacs through a pipe-process channel (env->open_channel).
 */

#define _GNU_SOURCE
#include <emacs-module.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/prctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

int plugin_is_GPL_compatible;

extern char **environ;

/* ---- Data structures ---- */

typedef enum {
  RGFD_STATE_RUNNING = 0,
  RGFD_STATE_DONE    = 1,
  RGFD_STATE_LIMIT   = 2,
  RGFD_STATE_ERROR   = 3,
  RGFD_STATE_STOPPED = 4,
} rgfd_state_t;

typedef struct {
  int64_t beg;
  int64_t end;
} rgfd_span_t;

typedef struct {
  char *rel;
  size_t rel_len;
  int64_t line;
  int64_t col;
  char *text;
  size_t text_len;
  rgfd_span_t *spans;
  size_t nspans;
} rgfd_rec_t;

typedef struct {
  rgfd_rec_t *items;
  size_t len;
  size_t cap;
} rgfd_rec_vec_t;

typedef struct {
  atomic_int refcount;
  pthread_mutex_t mu;

  bool is_rg;
  int64_t limit;
  char *root;
  char *program;
  char **argv;
  char **envp;

  int notify_fd;      /* owned by worker thread */
  int stop_fd;        /* eventfd; closed in job_free */

  pid_t child_pid;    /* guarded by mu */
  bool stopped;       /* guarded by mu */
  bool notified;      /* guarded by mu */
  rgfd_state_t state; /* guarded by mu */

  rgfd_rec_vec_t queue; /* guarded by mu */
  char *stderr_buf;     /* guarded by mu */
  size_t stderr_len;    /* guarded by mu */
} rgfd_job_t;

static void rec_free(rgfd_rec_t *r) {
  free(r->rel);
  free(r->text);
  free(r->spans);
}

static void rec_vec_free(rgfd_rec_vec_t *v) {
  for (size_t i = 0; i < v->len; i++)
    rec_free(&v->items[i]);
  free(v->items);
  v->items = NULL;
  v->len = 0;
  v->cap = 0;
}

static bool rec_vec_push(rgfd_rec_vec_t *v, rgfd_rec_t rec) {
  if (v->len == v->cap) {
    size_t ncap = v->cap ? v->cap * 2 : 64;
    rgfd_rec_t *ni = realloc(v->items, ncap * sizeof(*ni));
    if (!ni) {
      rec_free(&rec);
      return false;
    }
    v->items = ni;
    v->cap = ncap;
  }
  v->items[v->len++] = rec;
  return true;
}

static void strvec_free(char **sv) {
  if (!sv)
    return;
  for (size_t i = 0; sv[i]; i++)
    free(sv[i]);
  free(sv);
}

static void job_free(rgfd_job_t *job) {
  if (job->stop_fd >= 0)
    close(job->stop_fd);
  rec_vec_free(&job->queue);
  free(job->stderr_buf);
  free(job->root);
  free(job->program);
  strvec_free(job->argv);
  strvec_free(job->envp);
  pthread_mutex_destroy(&job->mu);
  free(job);
}

static void job_unref(rgfd_job_t *job) {
  if (atomic_fetch_sub_explicit(&job->refcount, 1, memory_order_acq_rel) == 1)
    job_free(job);
}

static void job_stop_internal(rgfd_job_t *job) {
  pid_t pid = -1;
  int sfd = -1;

  pthread_mutex_lock(&job->mu);
  if (!job->stopped) {
    job->stopped = true;
    if (job->state == RGFD_STATE_RUNNING)
      job->state = RGFD_STATE_STOPPED;
    pid = job->child_pid;
    sfd = job->stop_fd;
  }
  pthread_mutex_unlock(&job->mu);

  if (pid > 0) {
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
  }
  if (sfd >= 0) {
    uint64_t one = 1;
    ssize_t r = write(sfd, &one, sizeof(one));
    (void)r;
  }
}

/* ---- UTF-8 & SGR parsing ---- */

static size_t utf8_char_bytes(const unsigned char *s, size_t rem) {
  unsigned char b0 = s[0];
  if (b0 < 0x80)
    return 1;
  if ((b0 & 0xE0) == 0xC0 && rem >= 2 &&
      (s[1] & 0xC0) == 0x80 && b0 >= 0xC2)
    return 2;
  if ((b0 & 0xF0) == 0xE0 && rem >= 3 &&
      (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80 &&
      (b0 != 0xE0 || s[1] >= 0xA0) &&
      (b0 != 0xED || s[1] < 0xA0))
    return 3;
  if ((b0 & 0xF8) == 0xF0 && rem >= 4 &&
      (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80 &&
      (s[3] & 0xC0) == 0x80 &&
      (b0 != 0xF0 || s[1] >= 0x90) &&
      (b0 != 0xF4 || s[1] < 0x90) && b0 <= 0xF4)
    return 4;
  return 1;
}

static size_t count_utf8_chars(const char *s, size_t len) {
  const unsigned char *u = (const unsigned char *)s;
  size_t i = 0, chars = 0;
  while (i < len) {
    i += utf8_char_bytes(u + i, len - i);
    chars++;
  }
  return chars;
}

/* If s[0..rem) begins with "\e[([0-9;]*)m", return total sequence length
 * and set *is_reset_out (true iff codes is "" or "0"). Else return 0. */
static size_t match_sgr(const char *s, size_t rem, bool *is_reset_out) {
  if (rem < 3 || s[0] != '\x1b' || s[1] != '[')
    return 0;
  size_t i = 2;
  while (i < rem && ((s[i] >= '0' && s[i] <= '9') || s[i] == ';'))
    i++;
  if (i >= rem || s[i] != 'm')
    return 0;
  size_t code_len = i - 2;
  if (is_reset_out)
    *is_reset_out = (code_len == 0 || (code_len == 1 && s[2] == '0'));
  return i + 1;
}

/* Strip SGR sequences from src[0..len) and strip leading "./". */
static char *strip_sgr_and_rel(const char *src, size_t len, size_t *out_len) {
  char *buf = malloc(len + 1);
  if (!buf)
    return NULL;
  size_t w = 0;
  for (size_t i = 0; i < len; ) {
    if (src[i] == '\x1b') {
      size_t slen = match_sgr(src + i, len - i, NULL);
      if (slen > 0) {
        i += slen;
        continue;
      }
    }
    buf[w++] = src[i++];
  }
  buf[w] = '\0';
  if (w >= 2 && buf[0] == '.' && buf[1] == '/') {
    memmove(buf, buf + 2, w - 1);
    w -= 2;
  }
  *out_len = w;
  return buf;
}

static bool parse_rg_record(const char *rec, size_t rec_len, rgfd_rec_t *out) {
  const char *nul = memchr(rec, '\0', rec_len);
  if (!nul)
    return false;
  size_t path_len = (size_t)(nul - rec);
  const char *rest = nul + 1;
  size_t rest_len = rec_len - path_len - 1;

  /* Parse SGR in rest -> clean bytes + character spans. */
  char *clean = malloc(rest_len + 1);
  if (!clean)
    return false;

  rgfd_span_t *spans = NULL;
  size_t nspans = 0, spans_cap = 0;
  bool in_span = false;
  int64_t span_start = 0;
  size_t w = 0;
  int64_t char_len = 0;

  size_t seg_start = 0;
  for (size_t i = 0; i < rest_len; ) {
    if (rest[i] == '\x1b') {
      bool is_reset = false;
      size_t slen = match_sgr(rest + i, rest_len - i, &is_reset);
      if (slen > 0) {
        size_t chunk = i - seg_start;
        if (chunk > 0) {
          memcpy(clean + w, rest + seg_start, chunk);
          char_len += (int64_t)count_utf8_chars(rest + seg_start, chunk);
          w += chunk;
        }
        if (is_reset) {
          if (in_span) {
            if (char_len > span_start) {
              if (nspans == spans_cap) {
                size_t nc = spans_cap ? spans_cap * 2 : 4;
                rgfd_span_t *ns = realloc(spans, nc * sizeof(*ns));
                if (!ns) {
                  free(clean);
                  free(spans);
                  return false;
                }
                spans = ns;
                spans_cap = nc;
              }
              spans[nspans++] = (rgfd_span_t){span_start, char_len};
            }
            in_span = false;
          }
        } else {
          if (!in_span) {
            span_start = char_len;
            in_span = true;
          }
        }
        i += slen;
        seg_start = i;
        continue;
      }
    }
    i++;
  }
  if (seg_start < rest_len) {
    size_t chunk = rest_len - seg_start;
    memcpy(clean + w, rest + seg_start, chunk);
    char_len += (int64_t)count_utf8_chars(rest + seg_start, chunk);
    w += chunk;
  }
  clean[w] = '\0';
  if (in_span && char_len > span_start) {
    if (nspans == spans_cap) {
      size_t nc = spans_cap ? spans_cap * 2 : 4;
      rgfd_span_t *ns = realloc(spans, nc * sizeof(*ns));
      if (!ns) {
        free(clean);
        free(spans);
        return false;
      }
      spans = ns;
      spans_cap = nc;
    }
    spans[nspans++] = (rgfd_span_t){span_start, char_len};
  }

  /* Match "^([0-9]+):([0-9]+):" at start of clean. */
  size_t p = 0;
  if (p >= w || clean[p] < '0' || clean[p] > '9') {
    free(clean);
    free(spans);
    return false;
  }
  int64_t line = 0;
  while (p < w && clean[p] >= '0' && clean[p] <= '9') {
    line = line * 10 + (clean[p] - '0');
    p++;
  }
  if (p >= w || clean[p] != ':') {
    free(clean);
    free(spans);
    return false;
  }
  p++;
  if (p >= w || clean[p] < '0' || clean[p] > '9') {
    free(clean);
    free(spans);
    return false;
  }
  int64_t col = 0;
  while (p < w && clean[p] >= '0' && clean[p] <= '9') {
    col = col * 10 + (clean[p] - '0');
    p++;
  }
  if (p >= w || clean[p] != ':') {
    free(clean);
    free(spans);
    return false;
  }
  p++; /* offset in both bytes and chars (prefix is pure ASCII) */

  int64_t offset = (int64_t)p;
  size_t text_len = w - p;
  int64_t text_char_len = char_len - offset;
  if (text_len > 0 && clean[w - 1] == '\r') {
    text_len--;
    text_char_len--;
  }

  char *text = malloc(text_len + 1);
  if (!text) {
    free(clean);
    free(spans);
    return false;
  }
  memcpy(text, clean + p, text_len);
  text[text_len] = '\0';
  free(clean);

  /* Shift spans by -offset and clamp to text_char_len. */
  size_t out_nspans = 0;
  for (size_t i = 0; i < nspans; i++) {
    int64_t beg = spans[i].beg - offset;
    int64_t end = spans[i].end - offset;
    if (end > text_char_len)
      end = text_char_len;
    if (beg >= 0 && end > beg) {
      spans[out_nspans].beg = beg;
      spans[out_nspans].end = end;
      out_nspans++;
    }
  }
  if (out_nspans == 0) {
    free(spans);
    spans = NULL;
  }

  size_t rel_len = 0;
  char *rel = strip_sgr_and_rel(rec, path_len, &rel_len);
  if (!rel) {
    free(text);
    free(spans);
    return false;
  }

  out->rel = rel;
  out->rel_len = rel_len;
  out->line = line;
  out->col = col;
  out->text = text;
  out->text_len = text_len;
  out->spans = spans;
  out->nspans = out_nspans;
  return true;
}

static bool parse_fd_record(const char *rec, size_t rec_len, rgfd_rec_t *out) {
  if (rec_len == 0)
    return false;
  const char *p = rec;
  size_t len = rec_len;
  if (len >= 2 && p[0] == '.' && p[1] == '/') {
    p += 2;
    len -= 2;
  }
  char *rel = malloc(len + 1);
  if (!rel)
    return false;
  memcpy(rel, p, len);
  rel[len] = '\0';
  memset(out, 0, sizeof(*out));
  out->rel = rel;
  out->rel_len = len;
  return true;
}

/* ---- Worker thread ---- */

static void notify_emacs(rgfd_job_t *job) {
  if (job->notify_fd >= 0) {
    char b = 'x';
    ssize_t r = write(job->notify_fd, &b, 1);
    if (r < 0 && errno == EPIPE) {
      sigset_t set;
      sigemptyset(&set);
      sigaddset(&set, SIGPIPE);
      struct timespec ts = {0, 0};
      while (sigtimedwait(&set, NULL, &ts) == SIGPIPE) {}
    }
  }
}

static void flush_local_batch(rgfd_job_t *job, rgfd_rec_vec_t *local) {
  if (local->len == 0)
    return;
  bool need_notify = false;
  pthread_mutex_lock(&job->mu);
  if (!job->stopped) {
    if (job->queue.len == 0) {
      free(job->queue.items);
      job->queue = *local;
      local->items = NULL;
      local->len = 0;
      local->cap = 0;
    } else {
      size_t need = job->queue.len + local->len;
      if (need > job->queue.cap) {
        size_t ncap = job->queue.cap ? job->queue.cap * 2 : 64;
        while (ncap < need)
          ncap *= 2;
        rgfd_rec_t *ni = realloc(job->queue.items, ncap * sizeof(*ni));
        if (ni) {
          job->queue.items = ni;
          job->queue.cap = ncap;
        }
      }
      if (job->queue.len + local->len <= job->queue.cap) {
        memcpy(job->queue.items + job->queue.len, local->items,
               local->len * sizeof(rgfd_rec_t));
        job->queue.len += local->len;
        local->len = 0;
      } else {
        rec_vec_free(local);
      }
    }
    if (!job->notified) {
      job->notified = true;
      need_notify = true;
    }
  } else {
    rec_vec_free(local);
  }
  pthread_mutex_unlock(&job->mu);

  if (need_notify)
    notify_emacs(job);
}

static void *worker_main(void *arg) {
  rgfd_job_t *job = (rgfd_job_t *)arg;
  sigset_t sigpipe_set;
  sigemptyset(&sigpipe_set);
  sigaddset(&sigpipe_set, SIGPIPE);
  pthread_sigmask(SIG_BLOCK, &sigpipe_set, NULL);

  int out_pipe[2] = {-1, -1};
  int err_pipe[2] = {-1, -1};
  int exec_pipe[2] = {-1, -1};
  char *partial = NULL;
  size_t partial_len = 0, partial_cap = 0;
  char *stderr_buf = NULL;
  size_t stderr_len = 0, stderr_cap = 0;
  const size_t stderr_max = 65536;
  rgfd_rec_vec_t local = {0};
  int64_t total_count = 0;
  bool stopped = false;
  bool limit_reached = false;

  pthread_mutex_lock(&job->mu);
  stopped = job->stopped;
  pthread_mutex_unlock(&job->mu);
  if (stopped)
    goto cleanup_early;

  if (pipe2(out_pipe, O_CLOEXEC) != 0 ||
      pipe2(err_pipe, O_CLOEXEC) != 0 ||
      pipe2(exec_pipe, O_CLOEXEC) != 0) {
    int e = errno;
    const char *msg = strerror(e);
    bool need_notify = false;
    pthread_mutex_lock(&job->mu);
    if (!job->stopped) {
      job->state = RGFD_STATE_ERROR;
      job->stderr_buf = strdup(msg);
      job->stderr_len = job->stderr_buf ? strlen(job->stderr_buf) : 0;
      if (!job->notified) {
        job->notified = true;
        need_notify = true;
      }
    }
    pthread_mutex_unlock(&job->mu);
    if (need_notify)
      notify_emacs(job);
    goto cleanup_pipes;
  }

  pid_t parent_pid = getpid();
  pid_t pid = fork();
  if (pid == 0) {
    /* Child process: async-signal-safe calls only! */
    pthread_sigmask(SIG_UNBLOCK, &sigpipe_set, NULL);
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    if (getppid() != parent_pid)
      _exit(127);
    setpgid(0, 0);

    int devnull = open("/dev/null", O_RDONLY);
    if (devnull >= 0) {
      if (devnull != STDIN_FILENO) {
        dup2(devnull, STDIN_FILENO);
        close(devnull);
      }
    }
    dup2(out_pipe[1], STDOUT_FILENO);
    dup2(err_pipe[1], STDERR_FILENO);

    if (chdir(job->root) != 0) {
      int e = errno;
      ssize_t r = write(exec_pipe[1], &e, sizeof(e));
      (void)r;
      _exit(127);
    }
    execvpe(job->program, job->argv, job->envp);
    int e = errno;
    ssize_t r = write(exec_pipe[1], &e, sizeof(e));
    (void)r;
    _exit(127);
  }

  close(out_pipe[1]); out_pipe[1] = -1;
  close(err_pipe[1]); err_pipe[1] = -1;
  close(exec_pipe[1]); exec_pipe[1] = -1;

  if (pid < 0) {
    int e = errno;
    const char *msg = strerror(e);
    bool need_notify = false;
    pthread_mutex_lock(&job->mu);
    if (!job->stopped) {
      job->state = RGFD_STATE_ERROR;
      job->stderr_buf = strdup(msg);
      job->stderr_len = job->stderr_buf ? strlen(job->stderr_buf) : 0;
      if (!job->notified) {
        job->notified = true;
        need_notify = true;
      }
    }
    pthread_mutex_unlock(&job->mu);
    if (need_notify)
      notify_emacs(job);
    goto cleanup_pipes;
  }

  pthread_mutex_lock(&job->mu);
  job->child_pid = pid;
  stopped = job->stopped;
  pthread_mutex_unlock(&job->mu);

  if (stopped) {
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
    int wstatus = 0;
    while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
    pthread_mutex_lock(&job->mu);
    job->child_pid = -1;
    pthread_mutex_unlock(&job->mu);
    goto cleanup_pipes;
  }

  fcntl(out_pipe[0], F_SETFL, fcntl(out_pipe[0], F_GETFL, 0) | O_NONBLOCK);
  fcntl(err_pipe[0], F_SETFL, fcntl(err_pipe[0], F_GETFL, 0) | O_NONBLOCK);

  int out_fd = out_pipe[0];
  int err_fd = err_pipe[0];
  char sep = job->is_rg ? '\n' : '\0';
  char rbuf[32768];

  while (!stopped && !limit_reached && (out_fd >= 0 || err_fd >= 0)) {
    struct pollfd pfds[3];
    pfds[0].fd = job->stop_fd;
    pfds[0].events = POLLIN;
    pfds[0].revents = 0;
    pfds[1].fd = out_fd;
    pfds[1].events = POLLIN;
    pfds[1].revents = 0;
    pfds[2].fd = err_fd;
    pfds[2].events = POLLIN;
    pfds[2].revents = 0;

    int pr = poll(pfds, 3, -1);
    if (pr < 0) {
      if (errno == EINTR)
        continue;
      break;
    }

    if (pfds[0].revents & (POLLIN | POLLHUP)) {
      stopped = true;
      break;
    }

    if (out_fd >= 0 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
      for (;;) {
        ssize_t n = read(out_fd, rbuf, sizeof(rbuf));
        if (n < 0) {
          if (errno == EINTR)
            continue;
          if (errno == EAGAIN || errno == EWOULDBLOCK)
            break;
          /* Read error: treat as EOF */
          close(out_fd);
          out_fd = out_pipe[0] = -1;
          break;
        }
        if (n == 0) {
          close(out_fd);
          out_fd = out_pipe[0] = -1;
          break;
        }

        /* Append to partial buffer */
        if (partial_len + (size_t)n > partial_cap) {
          size_t nc = partial_cap ? partial_cap * 2 : 65536;
          while (nc < partial_len + (size_t)n)
            nc *= 2;
          char *np = realloc(partial, nc);
          if (!np) {
            stopped = true;
            break;
          }
          partial = np;
          partial_cap = nc;
        }
        memcpy(partial + partial_len, rbuf, (size_t)n);
        partial_len += (size_t)n;

        /* Extract complete records */
        size_t start = 0;
        while (!limit_reached) {
          char *end = memchr(partial + start, sep, partial_len - start);
          if (!end)
            break;
          size_t rec_len = (size_t)(end - (partial + start));
          rgfd_rec_t rec;
          bool ok = job->is_rg
            ? parse_rg_record(partial + start, rec_len, &rec)
            : parse_fd_record(partial + start, rec_len, &rec);
          start = (size_t)(end - partial) + 1;
          if (ok) {
            if (rec_vec_push(&local, rec)) {
              total_count++;
              if (total_count >= job->limit) {
                limit_reached = true;
                break;
              }
            }
          }
        }
        if (start > 0) {
          size_t rem = partial_len - start;
          if (rem > 0)
            memmove(partial, partial + start, rem);
          partial_len = rem;
        }
        if (limit_reached)
          break;
      }
      flush_local_batch(job, &local);
    }

    if (err_fd >= 0 && (pfds[2].revents & (POLLIN | POLLHUP | POLLERR))) {
      for (;;) {
        ssize_t n = read(err_fd, rbuf, sizeof(rbuf));
        if (n < 0) {
          if (errno == EINTR)
            continue;
          if (errno == EAGAIN || errno == EWOULDBLOCK)
            break;
          close(err_fd);
          err_fd = err_pipe[0] = -1;
          break;
        }
        if (n == 0) {
          close(err_fd);
          err_fd = err_pipe[0] = -1;
          break;
        }
        if (stderr_len < stderr_max) {
          size_t take = (size_t)n;
          if (stderr_len + take > stderr_max)
            take = stderr_max - stderr_len;
          if (stderr_len + take + 1 > stderr_cap) {
            size_t nc = stderr_cap ? stderr_cap * 2 : 1024;
            while (nc < stderr_len + take + 1)
              nc *= 2;
            char *nb = realloc(stderr_buf, nc);
            if (nb) {
              stderr_buf = nb;
              stderr_cap = nc;
            }
          }
          if (stderr_buf && stderr_len + take + 1 <= stderr_cap) {
            memcpy(stderr_buf + stderr_len, rbuf, take);
            stderr_len += take;
            stderr_buf[stderr_len] = '\0';
          }
        }
      }
    }
  }

  /* Flush trailing partial record on normal EOF */
  if (!stopped && !limit_reached && partial_len > 0) {
    rgfd_rec_t rec;
    bool ok = job->is_rg
      ? parse_rg_record(partial, partial_len, &rec)
      : parse_fd_record(partial, partial_len, &rec);
    if (ok && rec_vec_push(&local, rec)) {
      total_count++;
      if (total_count >= job->limit)
        limit_reached = true;
    }
    flush_local_batch(job, &local);
  }

  /* Stop or reap child */
  if (stopped || limit_reached) {
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL);
  }

  if (out_pipe[0] >= 0) { close(out_pipe[0]); out_pipe[0] = -1; }
  if (err_pipe[0] >= 0) { close(err_pipe[0]); err_pipe[0] = -1; }

  int exec_err = 0;
  if (exec_pipe[0] >= 0) {
    ssize_t er = read(exec_pipe[0], &exec_err, sizeof(exec_err));
    if (er != (ssize_t)sizeof(exec_err))
      exec_err = 0;
    close(exec_pipe[0]);
    exec_pipe[0] = -1;
  }

  int wstatus = 0;
  while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}

  rgfd_state_t final_state = RGFD_STATE_DONE;
  if (stopped) {
    final_state = RGFD_STATE_STOPPED;
  } else if (limit_reached) {
    final_state = RGFD_STATE_LIMIT;
  } else {
    bool ok_exit = (exec_err == 0 && WIFEXITED(wstatus) &&
                    (WEXITSTATUS(wstatus) == 0 ||
                     (job->is_rg && WEXITSTATUS(wstatus) == 1)));
    if (ok_exit || total_count > 0) {
      final_state = RGFD_STATE_DONE;
    } else {
      final_state = RGFD_STATE_ERROR;
      if (stderr_len == 0 && exec_err != 0) {
        const char *msg = strerror(exec_err);
        stderr_buf = strdup(msg);
        stderr_len = stderr_buf ? strlen(stderr_buf) : 0;
      }
    }
  }

  bool need_notify = false;
  pthread_mutex_lock(&job->mu);
  job->child_pid = -1;
  if (!job->stopped) {
    job->state = final_state;
    if (stderr_buf) {
      free(job->stderr_buf);
      job->stderr_buf = stderr_buf;
      job->stderr_len = stderr_len;
      stderr_buf = NULL;
      stderr_len = 0;
    }
    if (!job->notified) {
      job->notified = true;
      need_notify = true;
    }
  }
  pthread_mutex_unlock(&job->mu);

  if (need_notify)
    notify_emacs(job);

cleanup_pipes:
  if (out_pipe[0] >= 0) close(out_pipe[0]);
  if (out_pipe[1] >= 0) close(out_pipe[1]);
  if (err_pipe[0] >= 0) close(err_pipe[0]);
  if (err_pipe[1] >= 0) close(err_pipe[1]);
  if (exec_pipe[0] >= 0) close(exec_pipe[0]);
  if (exec_pipe[1] >= 0) close(exec_pipe[1]);

cleanup_early:
  free(partial);
  free(stderr_buf);
  rec_vec_free(&local);
  if (job->notify_fd >= 0) {
    close(job->notify_fd);
    job->notify_fd = -1;
  }
  job_unref(job);
  return NULL;
}

/* ---- Emacs module helpers ---- */

static char *copy_lisp_string(emacs_env *env, emacs_value val) {
  ptrdiff_t size = 0;
  if (!env->copy_string_contents(env, val, NULL, &size))
    return NULL;
  char *buf = malloc((size_t)size);
  if (!buf)
    return NULL;
  if (!env->copy_string_contents(env, val, buf, &size)) {
    free(buf);
    return NULL;
  }
  return buf;
}

static char **build_envp_with_dumb_term(void) {
  size_t count = 0;
  bool has_term = false;
  if (environ) {
    for (size_t i = 0; environ[i]; i++) {
      if (strncmp(environ[i], "TERM=", 5) == 0)
        has_term = true;
      count++;
    }
  }
  char **envp = calloc(count + (has_term ? 1 : 2), sizeof(char *));
  if (!envp)
    return NULL;
  size_t w = 0;
  if (environ) {
    for (size_t i = 0; environ[i]; i++) {
      if (strncmp(environ[i], "TERM=", 5) == 0) {
        envp[w] = strdup("TERM=dumb");
      } else {
        envp[w] = strdup(environ[i]);
      }
      if (!envp[w]) {
        strvec_free(envp);
        return NULL;
      }
      w++;
    }
  }
  if (!has_term) {
    envp[w] = strdup("TERM=dumb");
    if (!envp[w]) {
      strvec_free(envp);
      return NULL;
    }
    w++;
  }
  envp[w] = NULL;
  return envp;
}

static void job_finalizer(void *ptr) {
  rgfd_job_t *job = (rgfd_job_t *)ptr;
  if (!job)
    return;
  job_stop_internal(job);
  job_unref(job);
}

/* Cached symbols */
static emacs_value Qnil;
static emacs_value Qrg;
static emacs_value Qdone;
static emacs_value Qlimit;
static emacs_value Qerror;
static emacs_value Qstopped;
static emacs_value Qcons;
static emacs_value Qmake_vector;
static emacs_value Qfile_error;

/* (rgfd-mod-start pipe-proc tool root program argv-vec limit) -> user-ptr */
static emacs_value Frgfd_mod_start(emacs_env *env, ptrdiff_t nargs,
                                   emacs_value *args, void *data) {
  (void)nargs;
  (void)data;

  emacs_value pipe_proc = args[0];
  bool is_rg = env->eq(env, args[1], Qrg);
  char *root = copy_lisp_string(env, args[2]);
  char *program = copy_lisp_string(env, args[3]);
  emacs_value argv_vec = args[4];
  int64_t limit = (int64_t)env->extract_integer(env, args[5]);

  if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
    free(root);
    free(program);
    return Qnil;
  }

  ptrdiff_t argc = env->vec_size(env, argv_vec);
  if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
    free(root);
    free(program);
    return Qnil;
  }

  char **argv = calloc((size_t)argc + 1, sizeof(char *));
  if (!argv) {
    free(root);
    free(program);
    return Qnil;
  }
  for (ptrdiff_t i = 0; i < argc; i++) {
    emacs_value elem = env->vec_get(env, argv_vec, i);
    argv[i] = copy_lisp_string(env, elem);
    if (!argv[i] || env->non_local_exit_check(env) != emacs_funcall_exit_return) {
      strvec_free(argv);
      free(root);
      free(program);
      return Qnil;
    }
  }

  int notify_fd = env->open_channel(env, pipe_proc);
  if (notify_fd < 0 || env->non_local_exit_check(env) != emacs_funcall_exit_return) {
    if (notify_fd >= 0)
      close(notify_fd);
    strvec_free(argv);
    free(root);
    free(program);
    return Qnil;
  }
  fcntl(notify_fd, F_SETFD, FD_CLOEXEC);
  fcntl(notify_fd, F_SETFL, fcntl(notify_fd, F_GETFL, 0) | O_NONBLOCK);

  char **envp = build_envp_with_dumb_term();
  if (!envp) {
    close(notify_fd);
    strvec_free(argv);
    free(root);
    free(program);
    return Qnil;
  }

  rgfd_job_t *job = calloc(1, sizeof(*job));
  if (!job) {
    close(notify_fd);
    strvec_free(envp);
    strvec_free(argv);
    free(root);
    free(program);
    return Qnil;
  }

  job->stop_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  if (job->stop_fd < 0) {
    close(notify_fd);
    strvec_free(envp);
    strvec_free(argv);
    free(root);
    free(program);
    free(job);
    env->non_local_exit_signal(env, Qfile_error, Qnil);
    return Qnil;
  }

  atomic_init(&job->refcount, 2);
  pthread_mutex_init(&job->mu, NULL);
  job->is_rg = is_rg;
  job->limit = limit;
  job->root = root;
  job->program = program;
  job->argv = argv;
  job->envp = envp;
  job->notify_fd = notify_fd;
  job->child_pid = -1;
  job->state = RGFD_STATE_RUNNING;

  pthread_t tid;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  int rc = pthread_create(&tid, &attr, worker_main, job);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
    close(job->notify_fd);
    job->notify_fd = -1;
    job_free(job);
    env->non_local_exit_signal(env, Qfile_error, Qnil);
    return Qnil;
  }

  return env->make_user_ptr(env, job_finalizer, job);
}

static emacs_value make_lisp_vector(emacs_env *env, ptrdiff_t len) {
  emacs_value vargs[2] = {env->make_integer(env, len), Qnil};
  return env->funcall(env, Qmake_vector, 2, vargs);
}

/* (rgfd-mod-poll handle) -> (BATCH-VEC . DONE-INFO)
 * BATCH-VEC is nil or a vector of parsed records.
 * DONE-INFO is nil while running, else [status-sym stderr-or-nil]. */
static emacs_value Frgfd_mod_poll(emacs_env *env, ptrdiff_t nargs,
                                  emacs_value *args, void *data) {
  (void)nargs;
  (void)data;

  rgfd_job_t *job = (rgfd_job_t *)env->get_user_ptr(env, args[0]);
  if (!job)
    return Qnil;

  rgfd_rec_vec_t batch = {0};
  rgfd_state_t state;
  char *err_buf = NULL;
  size_t err_len = 0;
  bool is_rg = job->is_rg;

  pthread_mutex_lock(&job->mu);
  batch = job->queue;
  job->queue.items = NULL;
  job->queue.len = 0;
  job->queue.cap = 0;
  job->notified = false;
  state = job->state;
  if (state != RGFD_STATE_RUNNING && job->stderr_buf) {
    err_buf = job->stderr_buf;
    err_len = job->stderr_len;
    job->stderr_buf = NULL;
    job->stderr_len = 0;
  }
  pthread_mutex_unlock(&job->mu);

  emacs_value batch_val = Qnil;
  if (batch.len > 0) {
    batch_val = make_lisp_vector(env, (ptrdiff_t)batch.len);
    for (size_t i = 0; i < batch.len; i++) {
      rgfd_rec_t *r = &batch.items[i];
      if (is_rg) {
        emacs_value rec_vec = make_lisp_vector(env, 5);
        env->vec_set(env, rec_vec, 0,
                     env->make_string(env, r->rel, (ptrdiff_t)r->rel_len));
        env->vec_set(env, rec_vec, 1, env->make_integer(env, r->line));
        env->vec_set(env, rec_vec, 2, env->make_integer(env, r->col));
        env->vec_set(env, rec_vec, 3,
                     env->make_string(env, r->text, (ptrdiff_t)r->text_len));
        if (r->nspans > 0) {
          emacs_value sv = make_lisp_vector(env, (ptrdiff_t)(r->nspans * 2));
          for (size_t j = 0; j < r->nspans; j++) {
            env->vec_set(env, sv, (ptrdiff_t)(j * 2),
                         env->make_integer(env, r->spans[j].beg));
            env->vec_set(env, sv, (ptrdiff_t)(j * 2 + 1),
                         env->make_integer(env, r->spans[j].end));
          }
          env->vec_set(env, rec_vec, 4, sv);
        }
        env->vec_set(env, batch_val, (ptrdiff_t)i, rec_vec);
      } else {
        env->vec_set(env, batch_val, (ptrdiff_t)i,
                     env->make_string(env, r->rel, (ptrdiff_t)r->rel_len));
      }
    }
  }
  rec_vec_free(&batch);

  emacs_value done_val = Qnil;
  if (state != RGFD_STATE_RUNNING) {
    done_val = make_lisp_vector(env, 2);
    emacs_value st_sym = Qdone;
    switch (state) {
    case RGFD_STATE_DONE:    st_sym = Qdone; break;
    case RGFD_STATE_LIMIT:   st_sym = Qlimit; break;
    case RGFD_STATE_ERROR:   st_sym = Qerror; break;
    case RGFD_STATE_STOPPED: st_sym = Qstopped; break;
    default: break;
    }
    env->vec_set(env, done_val, 0, st_sym);
    if (err_buf && err_len > 0) {
      env->vec_set(env, done_val, 1,
                   env->make_string(env, err_buf, (ptrdiff_t)err_len));
    }
  }
  free(err_buf);

  emacs_value cargs[2] = {batch_val, done_val};
  return env->funcall(env, Qcons, 2, cargs);
}

/* (rgfd-mod-stop handle) -> nil */
static emacs_value Frgfd_mod_stop(emacs_env *env, ptrdiff_t nargs,
                                  emacs_value *args, void *data) {
  (void)nargs;
  (void)data;

  rgfd_job_t *job = (rgfd_job_t *)env->get_user_ptr(env, args[0]);
  if (job)
    job_stop_internal(job);
  return Qnil;
}

static void bind_fn(emacs_env *env, const char *name, ptrdiff_t min_arity,
                    ptrdiff_t max_arity, emacs_function fn, const char *doc) {
  emacs_value sym = env->intern(env, name);
  emacs_value f = env->make_function(env, min_arity, max_arity, fn, doc, NULL);
  emacs_value fset = env->intern(env, "fset");
  emacs_value fargs[2] = {sym, f};
  env->funcall(env, fset, 2, fargs);
}

int emacs_module_init(struct emacs_runtime *ert) {
  if (ert->size < (ptrdiff_t)sizeof(*ert))
    return 1;
  emacs_env *env = ert->get_environment(ert);
  if (env->size < (ptrdiff_t)sizeof(struct emacs_env_28))
    return 1;

  Qnil         = env->make_global_ref(env, env->intern(env, "nil"));
  Qrg          = env->make_global_ref(env, env->intern(env, "rg"));
  Qdone        = env->make_global_ref(env, env->intern(env, "done"));
  Qlimit       = env->make_global_ref(env, env->intern(env, "limit"));
  Qerror       = env->make_global_ref(env, env->intern(env, "error"));
  Qstopped     = env->make_global_ref(env, env->intern(env, "stopped"));
  Qcons        = env->make_global_ref(env, env->intern(env, "cons"));
  Qmake_vector = env->make_global_ref(env, env->intern(env, "make-vector"));
  Qfile_error  = env->make_global_ref(env, env->intern(env, "file-error"));

  bind_fn(env, "rgfd-mod-start", 6, 6, Frgfd_mod_start,
          "Start a native search job writing wakeups to PIPE-PROC.");
  bind_fn(env, "rgfd-mod-poll", 1, 1, Frgfd_mod_poll,
          "Drain queued records and status from HANDLE.");
  bind_fn(env, "rgfd-mod-stop", 1, 1, Frgfd_mod_stop,
          "Stop the native search job HANDLE immediately.");

  emacs_value provide = env->intern(env, "provide");
  emacs_value feat = env->intern(env, "rgfd-module");
  env->funcall(env, provide, 1, &feat);
  return 0;
}
