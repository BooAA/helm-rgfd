/* rgfd-helper.c --- External helper process for helm-rgfd (prototype C).
 *
 * Usage:
 *   rgfd-helper rg|fd LIMIT -- PROGRAM ARGS...
 *
 * Runs PROGRAM ARGS... as a child (PR_SET_PDEATHSIG SIGKILL, stdin /dev/null),
 * parses its stdout (rg: PATH\0LINE:COL:TEXT\n with SGR match markers;
 * fd: NUL-separated paths), enforces LIMIT (kills child once reached), and
 * writes pre-parsed records to stdout in batches (flushing whenever the child
 * pipe has no more immediately available data):
 *
 *   rg output record: REL\0LINE\0COL\0SPANS\0TEXT\n
 *     where SPANS is "" or "b1,e1,b2,e2,..." (UTF-8 char offsets into TEXT)
 *   fd output record: REL\0
 *
 * Stderr is inherited directly from the parent (Emacs's stderr pipe).
 * Exit status is 0 when LIMIT is reached, else the child's exit code
 * (or 128 + signal if terminated by signal).
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct {
    unsigned char *data;
    size_t len;
    size_t cap;
} buf_t;

typedef struct {
    size_t beg;
    size_t end;
} span_t;

typedef struct {
    span_t *data;
    size_t len;
    size_t cap;
} span_vec_t;

static void die_oom(void) {
    const char msg[] = "rgfd-helper: out of memory\n";
    ssize_t unused = write(STDERR_FILENO, msg, sizeof(msg) - 1);
    (void)unused;
    _exit(126);
}

static void buf_reserve(buf_t *b, size_t extra) {
    if (extra > SIZE_MAX - b->len) die_oom();
    size_t need = b->len + extra;
    if (need <= b->cap) return;
    size_t ncap = b->cap ? b->cap : 65536;
    while (ncap < need) {
        if (ncap > SIZE_MAX / 2) {
            ncap = need;
            break;
        }
        ncap *= 2;
    }
    unsigned char *p = realloc(b->data, ncap);
    if (!p) die_oom();
    b->data = p;
    b->cap = ncap;
}

static void buf_append(buf_t *b, const void *src, size_t n) {
    if (n == 0) return;
    buf_reserve(b, n);
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

static void buf_push(buf_t *b, unsigned char c) {
    if (b->len == b->cap) buf_reserve(b, 1);
    b->data[b->len++] = c;
}

static void buf_append_size(buf_t *b, size_t v) {
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%zu", v);
    if (n > 0) buf_append(b, tmp, (size_t)n);
}

static void span_push(span_vec_t *v, size_t beg, size_t end) {
    if (v->len == v->cap) {
        size_t ncap = v->cap ? v->cap * 2 : 16;
        span_t *p = realloc(v->data, ncap * sizeof(span_t));
        if (!p) die_oom();
        v->data = p;
        v->cap = ncap;
    }
    v->data[v->len].beg = beg;
    v->data[v->len].end = end;
    v->len++;
}

/* Return byte length of the next UTF-8 codepoint (1..4), or 1 for invalid bytes,
 * matching Emacs utf-8-unix character counting. */
static inline size_t utf8_char_bytes(const unsigned char *s, size_t rem) {
    unsigned char b0 = s[0];
    if (b0 < 0x80) return 1;
    if ((b0 & 0xE0) == 0xC0) {
        if (rem >= 2 && b0 >= 0xC2 && (s[1] & 0xC0) == 0x80) return 2;
        return 1;
    }
    if ((b0 & 0xF0) == 0xE0) {
        if (rem >= 3 && (s[1] & 0xC0) == 0x80 && (s[2] & 0xC0) == 0x80 &&
            !(b0 == 0xE0 && s[1] < 0xA0) && !(b0 == 0xED && s[1] >= 0xA0)) {
            return 3;
        }
        return 1;
    }
    if ((b0 & 0xF8) == 0xF0) {
        if (rem >= 4 && b0 <= 0xF4 && (s[1] & 0xC0) == 0x80 &&
            (s[2] & 0xC0) == 0x80 && (s[3] & 0xC0) == 0x80 &&
            !(b0 == 0xF0 && s[1] < 0x90) && !(b0 == 0xF4 && s[1] >= 0x90)) {
            return 4;
        }
        return 1;
    }
    return 1;
}

/* Strip ANSI SGR sequences (\e[[0-9;]*m) from src[0..len) into dst. */
static void strip_sgr(const unsigned char *src, size_t len, buf_t *dst) {
    dst->len = 0;
    size_t i = 0;
    while (i < len) {
        if (src[i] == 0x1b && i + 1 < len && src[i + 1] == '[') {
            size_t j = i + 2;
            while (j < len && ((src[j] >= '0' && src[j] <= '9') || src[j] == ';')) {
                j++;
            }
            if (j < len && src[j] == 'm') {
                i = j + 1;
                continue;
            }
        }
        buf_push(dst, src[i++]);
    }
}

/* Strip SGR sequences from src[0..len) into dst and record highlighted spans
 * (in UTF-8 character offsets) into spans. Returns total char count of dst. */
static size_t parse_sgr(const unsigned char *src, size_t len, buf_t *dst,
                        span_vec_t *spans) {
    dst->len = 0;
    spans->len = 0;
    size_t i = 0;
    size_t char_pos = 0;
    int in_span = 0;
    size_t span_start = 0;

    while (i < len) {
        if (src[i] == 0x1b && i + 1 < len && src[i + 1] == '[') {
            size_t j = i + 2;
            while (j < len && ((src[j] >= '0' && src[j] <= '9') || src[j] == ';')) {
                j++;
            }
            if (j < len && src[j] == 'm') {
                size_t clen = j - (i + 2);
                int is_reset = (clen == 0) || (clen == 1 && src[i + 2] == '0');
                if (is_reset) {
                    if (in_span) {
                        if (char_pos > span_start) {
                            span_push(spans, span_start, char_pos);
                        }
                        in_span = 0;
                    }
                } else {
                    if (!in_span) {
                        in_span = 1;
                        span_start = char_pos;
                    }
                }
                i = j + 1;
                continue;
            }
        }
        size_t cb = utf8_char_bytes(src + i, len - i);
        buf_append(dst, src + i, cb);
        i += cb;
        char_pos++;
    }
    if (in_span && char_pos > span_start) {
        span_push(spans, span_start, char_pos);
    }
    return char_pos;
}

static int write_all(int fd, const unsigned char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static int flush_out(buf_t *out) {
    if (out->len == 0) return 0;
    int rc = write_all(STDOUT_FILENO, out->data, out->len);
    out->len = 0;
    return rc;
}

/* Parse one rg record (without trailing \n) and append formatted output to out.
 * Returns 1 if a valid record was emitted, 0 if skipped. */
static int handle_rg_record(const unsigned char *rec, size_t len, buf_t *out,
                            buf_t *tmp_path, buf_t *tmp_rest,
                            span_vec_t *spans) {
    const unsigned char *nul = memchr(rec, '\0', len);
    if (!nul) return 0;
    size_t path_len = (size_t)(nul - rec);
    strip_sgr(rec, path_len, tmp_path);

    const unsigned char *rel = tmp_path->data;
    size_t rel_len = tmp_path->len;
    if (rel_len >= 2 && rel[0] == '.' && rel[1] == '/') {
        rel += 2;
        rel_len -= 2;
    }

    size_t rest_src_len = len - path_len - 1;
    size_t rest_chars = parse_sgr(nul + 1, rest_src_len, tmp_rest, spans);

    /* Match ^[0-9]+:[0-9]+: */
    const unsigned char *r = tmp_rest->data;
    size_t rlen = tmp_rest->len;
    size_t i = 0;
    while (i < rlen && r[i] >= '0' && r[i] <= '9') i++;
    if (i == 0 || i >= rlen || r[i] != ':') return 0;
    size_t line_end = i;
    i++; /* skip ':' */
    size_t col_start = i;
    while (i < rlen && r[i] >= '0' && r[i] <= '9') i++;
    if (i == col_start || i >= rlen || r[i] != ':') return 0;
    size_t col_end = i;
    size_t offset = i + 1; /* byte == char offset since digits and ':' are ASCII */

    const unsigned char *text = r + offset;
    size_t text_bytes = rlen - offset;
    size_t text_chars = rest_chars - offset;
    if (text_bytes > 0 && text[text_bytes - 1] == '\r') {
        text_bytes--;
        text_chars--;
    }

    /* Emit: REL\0LINE\0COL\0SPANS\0TEXT\n */
    buf_append(out, rel, rel_len);
    buf_push(out, '\0');
    buf_append(out, r, line_end);
    buf_push(out, '\0');
    buf_append(out, r + col_start, col_end - col_start);
    buf_push(out, '\0');

    int first_span = 1;
    for (size_t k = 0; k < spans->len; k++) {
        if (spans->data[k].end <= offset) continue;
        if (spans->data[k].beg < offset) continue;
        size_t beg = spans->data[k].beg - offset;
        size_t end = spans->data[k].end - offset;
        if (end > text_chars) end = text_chars;
        if (end > beg) {
            if (!first_span) buf_push(out, ',');
            buf_append_size(out, beg);
            buf_push(out, ',');
            buf_append_size(out, end);
            first_span = 0;
        }
    }
    buf_push(out, '\0');
    buf_append(out, text, text_bytes);
    buf_push(out, '\n');
    return 1;
}

/* Parse one fd record (without trailing \0) and append REL\0 to out.
 * Returns 1 if emitted, 0 if skipped. */
static int handle_fd_record(const unsigned char *rec, size_t len, buf_t *out) {
    if (len == 0) return 0;
    if (len >= 2 && rec[0] == '.' && rec[1] == '/') {
        rec += 2;
        len -= 2;
    }
    buf_append(out, rec, len);
    buf_push(out, '\0');
    return 1;
}

static void kill_and_reap(pid_t child) {
    if (child <= 0) return;
    kill(-child, SIGKILL);
    kill(child, SIGKILL);
    int st;
    while (waitpid(child, &st, 0) < 0 && errno == EINTR) {}
}

int main(int argc, char **argv) {
    /* Die immediately if parent (Emacs) dies, even by SIGKILL. */
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    signal(SIGPIPE, SIG_IGN);

    if (argc < 5 || strcmp(argv[3], "--") != 0) {
        fprintf(stderr, "Usage: %s rg|fd LIMIT -- PROGRAM ARGS...\n", argv[0]);
        return 2;
    }

    int is_rg = 0;
    if (strcmp(argv[1], "rg") == 0) {
        is_rg = 1;
    } else if (strcmp(argv[1], "fd") == 0) {
        is_rg = 0;
    } else {
        fprintf(stderr, "rgfd-helper: unknown mode '%s'\n", argv[1]);
        return 2;
    }

    char *endptr = NULL;
    errno = 0;
    unsigned long long lim_ull = strtoull(argv[2], &endptr, 10);
    if (errno != 0 || !endptr || *endptr != '\0') {
        fprintf(stderr, "rgfd-helper: invalid limit '%s'\n", argv[2]);
        return 2;
    }
    size_t limit = (size_t)lim_ull;

    int pipefd[2];
    if (pipe2(pipefd, O_CLOEXEC) < 0) {
        perror("rgfd-helper: pipe2");
        return 126;
    }

    pid_t helper_pid = getpid();
    pid_t child = fork();
    if (child < 0) {
        perror("rgfd-helper: fork");
        close(pipefd[0]);
        close(pipefd[1]);
        return 126;
    }

    if (child == 0) {
        /* Child: ensure we die if rgfd-helper dies, even by SIGKILL. */
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != helper_pid) _exit(127);

        /* Put child in its own process group so kill(-child, SIGKILL) works. */
        setpgid(0, 0);

        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }
        dup2(pipefd[1], STDOUT_FILENO);
        close(pipefd[0]);
        close(pipefd[1]);

        /* Reset SIGPIPE to default for the child. */
        signal(SIGPIPE, SIG_DFL);

        execvp(argv[4], &argv[4]);
        fprintf(stderr, "%s: %s\n", argv[4], strerror(errno));
        _exit(127);
    }

    /* Parent (rgfd-helper). */
    close(pipefd[1]);
    int rfd = pipefd[0];
    int fl = fcntl(rfd, F_GETFL, 0);
    if (fl >= 0) fcntl(rfd, F_SETFL, fl | O_NONBLOCK);

    const unsigned char sep = is_rg ? '\n' : '\0';
    const size_t FLUSH_THRESH = 32768;

    buf_t inbuf = {0};
    buf_t outbuf = {0};
    buf_t tmp_path = {0};
    buf_t tmp_rest = {0};
    span_vec_t spans = {0};

    buf_reserve(&inbuf, 65536);
    buf_reserve(&outbuf, 65536);

    size_t count = 0;
    int hit_limit = 0;
    int eof = 0;
    int broken_stdout = 0;

    while (!eof && !hit_limit && !broken_stdout) {
        struct pollfd pfd;
        pfd.fd = rfd;
        pfd.events = POLLIN;
        pfd.revents = 0;

        int prc = poll(&pfd, 1, -1);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }

        /* Drain all currently available bytes from child pipe. */
        for (;;) {
            buf_reserve(&inbuf, 65536);
            ssize_t n = read(rfd, inbuf.data + inbuf.len, 65536);
            if (n > 0) {
                inbuf.len += (size_t)n;
                size_t pos = 0;
                while (!hit_limit && pos < inbuf.len) {
                    unsigned char *p = memchr(inbuf.data + pos, sep,
                                              inbuf.len - pos);
                    if (!p) break;
                    size_t rec_len = (size_t)(p - (inbuf.data + pos));
                    int emitted = is_rg
                        ? handle_rg_record(inbuf.data + pos, rec_len, &outbuf,
                                           &tmp_path, &tmp_rest, &spans)
                        : handle_fd_record(inbuf.data + pos, rec_len, &outbuf);
                    pos = (size_t)(p - inbuf.data) + 1;
                    if (emitted) {
                        count++;
                        if (count >= limit) {
                            hit_limit = 1;
                            break;
                        }
                        if (outbuf.len >= FLUSH_THRESH) {
                            if (flush_out(&outbuf) < 0) {
                                broken_stdout = 1;
                                break;
                            }
                        }
                    }
                }
                if (pos > 0) {
                    size_t rem = inbuf.len - pos;
                    if (rem > 0) memmove(inbuf.data, inbuf.data + pos, rem);
                    inbuf.len = rem;
                }
                if (hit_limit || broken_stdout) break;
            } else if (n == 0) {
                eof = 1;
                break;
            } else {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    /* Pipe drained for now: flush promptly for low latency. */
                    if (flush_out(&outbuf) < 0) broken_stdout = 1;
                    break;
                }
                eof = 1;
                break;
            }
        }
    }

    if (eof && !hit_limit && !broken_stdout && inbuf.len > 0) {
        int emitted = is_rg
            ? handle_rg_record(inbuf.data, inbuf.len, &outbuf,
                               &tmp_path, &tmp_rest, &spans)
            : handle_fd_record(inbuf.data, inbuf.len, &outbuf);
        if (emitted) {
            count++;
            if (count >= limit) hit_limit = 1;
        }
    }

    if (!broken_stdout) {
        flush_out(&outbuf);
    }

    close(rfd);

    int exit_code = 0;
    if (hit_limit || broken_stdout) {
        kill_and_reap(child);
        exit_code = 0;
    } else {
        int st = 0;
        while (waitpid(child, &st, 0) < 0 && errno == EINTR) {}
        if (WIFEXITED(st)) {
            exit_code = WEXITSTATUS(st);
        } else if (WIFSIGNALED(st)) {
            exit_code = 128 + WTERMSIG(st);
        } else {
            exit_code = 1;
        }
    }

    free(inbuf.data);
    free(outbuf.data);
    free(tmp_path.data);
    free(tmp_rest.data);
    free(spans.data);
    return exit_code;
}
