# helm-rgfd design notes

`helm-rgfd` shows two kinds of results in one helm session while you type:

- **Content** — lines matching the pattern, from `rg` (ripgrep);
- **Files** — file names matching the pattern, from `fd`.

This document records why it is built the way it is, with the measurements
behind each decision. The investigation tools live under `test/` and can be
re-run (see "Reproducing" at the end).

## 1. The question: two async sources in one helm session

Helm already has a class for process-backed sources, `helm-source-async`
(`candidates-process`). The obvious design is two such sources, one running
`rg` and one running `fd`. Helm's own documentation of that class warns:

> Note that using multiples asynchronous sources is not fully working,
> expect weird behavior if you try this.

So before writing any code we read helm-core (version 20261105) and measured
a minimal two-source prototype (`test/investigation/proto-two-async.el`).

### 1.1 How helm runs an async source (helm-core.el)

- `helm-update` first calls `helm-kill-async-processes`, then computes all
  sources. For an async source, `helm-get-cached-candidates` calls the
  `candidates-process` function, pushes `(PROCESS . SOURCE)` on
  `helm-async-processes` and installs `helm-output-filter` as the process
  filter. Its "matches" are `nil`; the buffer is erased and only sync sources
  are rendered there.
- `helm-output-filter` does the rendering for async sources, **per output
  chunk** (typically 4 KiB): on the first chunk of a process it goes to
  `point-max`, inserts the source header and remembers an insertion marker;
  every later chunk is split into lines, transformed, and each candidate is
  inserted with `insert-before-markers` at that marker through
  `helm-insert-match`, which adds 4–6 text properties per line
  (`helm-cur-source`, `helm-cand-num`, `read-only`, `helm-realvalue`, and with
  `helm-allow-mouse` — on by default — a fresh keymap and `help-echo`). After
  each chunk it runs `helm-output-filter--post-process` (selection, mode line,
  `helm-after-update-hook`). When `item-count` reaches the source's
  `candidate-number-limit` the process gets SIGKILL.
- Consequences when there are **two** async sources:
  1. **Section order is decided by whichever process prints first**, because
     the header is inserted at `point-max` on first output. The order can flip
     from one keystroke to the next.
  2. While the second section exists, every candidate of the first source is
     inserted **in the middle of the buffer**, before a section full of
     distinct per-line text-property intervals. That is the slow path measured
     below.
  3. Several bits of bookkeeping only consider one async source: the comment
     in `helm-update` ("When there is only one async source, update mode-line
     and run `helm-after-update-hook' in `helm-output-filter--post-process'"),
     and `helm-read-from-minibuffer` binds `inhibit-quit` only when the
     *first or current* source is async.

### 1.2 Measurements

Setup: a synthetic tree of 220,100 files / 860 MB (`test/make-tree.py`, a git
work tree with a `.gitignore`), on tmpfs, so the tools are never I/O bound.
`emacs -Q` (32.0.50, X11, no toolkit) with a private copy of helm, on a
private Xvfb display. Real X key events (xdotool) type `render`, one key
every 80 ms. A 10 ms repeating timer measures timer lateness; a
`pre-command-hook` records when Emacs actually runs each key, so *input lag* =
time the key was sent → time Emacs ran its command. Three runs each
(`test/harness/measure.py`).

| Variant (same prototype code) | worst timer lateness | input lag p95 | first rg result after last key |
|---|---|---|---|
| **two async sources** (rg + fd), limit 500 each | **370 / 378 / 387 ms** | **351 / 359 / 367 ms** | 14–15 ms |
| one async source (rg only), limit 500 | 20 / 15 / 11 ms | 5.0 / 3.1 / 3.2 ms | 14 ms |

With two async sources Emacs freezes for ~370 ms on every search, and the
keys typed during the freeze are queued (several keys then arrive in the same
millisecond). With the very same code and a single source there is no freeze.

**Root cause, isolated in batch** (`test/investigation/repro-filter.el`):
replay the same captured `rg` and `fd` output (4 KiB chunks) through
`helm-output-filter` with no process and no display involved:

| Replay | time | GC |
|---|---|---|
| 1 source | 4 ms | 0 ms |
| 2 sources, all chunks of source A then all of B | 17 ms | 10 ms |
| 2 sources, chunks interleaved (what really happens) | **365 / 415 ms** | 88 / 125 ms |

Bisecting `helm-insert-match` in the interleaved replay (undo off, mouse off,
then removing one text-property call at a time) brings it from 62 ms down to
10 ms: the cost is spread over every text-property call, i.e. the per-line
property updates become ~20–40× more expensive when they happen in the middle
of a buffer full of distinct intervals instead of at its end. `helm-allow-mouse`
(the default) and undo recording in the helm buffer each roughly double it.
Nothing in a helm source definition can avoid this path: it is how
`helm-output-filter` renders async output.

The CPU profile of the GUI session agrees: 63% of the time inside
`read-from-minibuffer` is `helm-output-filter` → `helm-insert-match` →
`put-text-property` / `remove-text-properties` / `add-text-properties`, plus
36% automatic GC.

### 1.3 Options and decision

- **(a) Two real `helm-source-async` sources.** Rejected: the 370 ms freezes
  above are inherent to how `helm-output-filter` renders interleaved output,
  section order is non-deterministic, and helm itself documents the setup as
  unsupported. Tweaks (mouse off, undo off) still leave 60+ ms per burst in
  batch and do not fix ordering.
- **(b) One process driver, plain sync sources for display.** **Chosen.**
  helm-rgfd runs rg and fd itself, collects their raw output into a temporary
  file per search under `temporary-file-directory`, indexes records in 512 KiB
  yielding chunks with a 1024-record byte-offset stride index, sorts finished
  results asynchronously with external `sort -o`, and feeds only the active
  page of parsed candidates to ordinary sync helm sources (`:match-dynamic t`,
  `:volatile t`). Helm renders them the normal way — erase and insert
  sequentially at the end of the buffer, the fast path — in a fixed order
  (Content, then Files). A throttled timer asks helm to re-render (or updates
  only header overlays when the active page is unchanged) while results
  stream in.
- **(c) Native code** — either a dynamic module (B) or an external helper
  binary (C). Both were built as prototypes and measured against (b): see
  section 3.1. For v0.4 (500k–1M+ matches), we also measured every remaining
  large-list operation in Emacs C primitives (section 3.4): incremental
  counting, cached-cursor page extraction, chunked async external `sort`, and
  thresholded narrowing all stay well below 16 ms on the main thread, so no
  native module is needed.

## 2. Design

### 2.1 Tools and sessions

- A *tool* (`helm-rgfd--tool`) describes one external search program: how
  to find it, its arguments, its record separator, a parser from one output
  record to a helm candidate, a narrowing function, its actions and persistent
  action. rg and fd are the two tools; each becomes one helm source. `helm-rgfd-tools` chooses which are shown and in which
  order. Another async source only needs another tool entry; the driver,
  refresh and narrowing code are tool-agnostic.
- `helm-rgfd` computes the root (`project-current` → `project-root`, else
  `default-directory`) and whether to include hidden and ignored files
  (`C-u`), and creates a session holding one search per tool.

### 2.2 Processes

- The candidate function of a source is called by helm on every update.
  When it sees a pattern different from the one being searched, it stops all
  searches and starts new ones. Process creation and bookkeeping run with
  `inhibit-quit` bound, because helm computes candidates inside
  `while-no-input`; an input event can never leave a started process
  unrecorded.
- **Debounce:** `helm-input-idle-delay` is set for the session buffer to
  `helm-rgfd-input-idle-delay` (0.1 s), so new searches start only when
  typing pauses.
- **Kill stale processes on each new input:** a buffer-local
  `post-command-hook` in the helm minibuffer stops the running tools as soon
  as the minibuffer text differs from the searched pattern, before the
  debounce expires, so old processes never compete with the next search.
- rg always gets an explicit path (`.`): without one it reads standard
  input, which is an Emacs pipe. Output uses `--null` (paths with colons are
  unambiguous), `--color=always` with only matches colored (exact match
  highlighting without translating rg regexps), `--max-columns 300
  --max-columns-preview` (minified one-line files cannot flood Emacs) and
  `--line-buffered`. fd uses `--print0` and, when the fd binary accepts it
  (checked once per program), `--max-buffer-time=0`: by default fd holds
  results back for up to 100 ms to sort them, which delayed the Files source
  by ~80 ms (section 3.1).
- **Collection without per-line Lisp cost or redisplay storms.** Each search
  writes raw tool output to a temporary file under `temporary-file-directory`,
  avoiding Emacs's per-chunk `redisplay_preserve_echo_area` overhead on piped
  output (section 3.6). A monitor timer (5 ms until the first match arrives,
  then 50 ms) scans newly written bytes in 512 KiB chunks (~0.85 ms per tick
  using `forward-line`), maintaining a 1024-record byte-offset stride index
  and checking the safety limits.
- **Safety limit (memory only).** Instead of small per-tool caps that
  silently drop matches on common queries, a single high safety limit
  (`helm-rgfd-max-matches` 2,000,000, `helm-rgfd-max-output-bytes` 512 MiB)
  protects memory. If a tool exceeds it, the tool is stopped and the source
  header shows a prominent warning (`too many matches, refine your pattern`)
  using `helm-rgfd-warning`.
- **Deterministic asynchronous sorting.** Parallel `rg` and `fd` print in
  non-deterministic order, and `rg --sort path` is 7–10× slower (single
  threaded; section 3.4). In-Emacs `sort-lines` blocks the main thread for
  seconds on 500k lines. Instead, once a tool exits normally with > 1 match,
  external GNU `sort` sorts the output file directly to a fresh temporary
  file (`LC_ALL=C sort -s -t '\0' -k1,1 -o sorted raw` for `rg`, `LC_ALL=C
  sort -z -o sorted raw` for `fd`), with zero pipe traffic into Emacs. While
  sorting and chunked post-sort indexing run, the header shows `sorting...`
  and the unsorted file stays readable; when ready, the sorted file swaps in
  atomically while preserving the selected candidate. If GNU `sort` is absent
  or fails, the complete unsorted results remain usable with an explicit
  `unsorted` header state.
- **Hygiene & cleanup.** Replaced search files are freed immediately once
  narrowing and previous-page snapshots complete. Pipelines are terminated by
  process group (`signal-process` on `(- pid)`) so stopping a search kills
  every stage atomically. The sources' `cleanup` functions and an
  `unwind-protect` around the helm call stop all processes, cancel all
  timers, and delete all temporary files however the session ends.

### 2.3 Display and paging

- Results stream: the first results of a search and the final state are
  shown after `helm-rgfd-first-refresh-delay` (10 ms), intermediate updates
  at most every `helm-rgfd-refresh-interval` (150 ms).
- **Sliding-window paging.** Helm renders every candidate a source returns
  (~9 µs per candidate line, section 3.3). Each source therefore returns only
  one page (`max(2 × window-height, 100)` candidates by default, or
  `helm-rgfd-page-size`), parsed lazily from its output file (decoding UTF-8
  with raw bytes preserved) with `:candidate-number-limit nil`. Each search
  maintains a 1024-record byte-offset stride index so random access,
  sequential paging, and `M->`/`M-<` read only the active slice in
  O(page-size) (< 1 ms even at 2M lines).
- **Auto-paging & jumps.** A buffer-local `post-command-hook` in the helm
  minibuffer slides the window by `page-size / 2` whenever selection enters a
  hysteresis margin (`min(20, page-size / 5)`) near the top or bottom of a
  multi-page source, keeping the exact selected candidate via `preselect`.
  `M->` and `C-c >` jump straight to the last match; `M-<` and `C-c <` jump
  to the first. Because helm keeps `helm-marked-candidates` by real value,
  candidates marked across different pages are all opened together.
- **Header-only updates during floods.** Once page 0 is full, its cached
  candidate list is returned `eq`-identically while the rest of a 500k–2M
  match flood streams in; `helm-rgfd--refresh` detects this and updates only
  the header overlays in place (~0.1 ms, zero `helm-update`).
- Refreshes are deferred while the action menu, a persistent action, another
  minibuffer or another helm session is active, and dropped when the input is
  ahead of the searched pattern. Until the first result of a new pattern
  arrives, the previous page stays on screen (`updating...`).
- `helm-allow-mouse` is off in the session by default
  (`helm-rgfd-allow-mouse`).

### 2.4 Multi-term matching and incremental narrowing

Whitespace separates terms. By default (`helm-rgfd-match-style` = `any-order`),
a line or file name matches if it contains all positive terms in any order and
none of the `!term` negated terms; `ordered` requires positive terms in input
order (`C-c m` toggles the active session). `\ ` inserts a literal space, `\!`
at the start of a term inserts a literal `!`, a bare `!` is ignored while
typing, and each term uses independent smart-case.

- **Single-term fast path:** when input parses to one positive term and no
  negations, `rg` and `fd` run identically to single-pattern mode (Rust regex,
  native `--color=always` SGR spans and `--column`), with zero overhead on
  single-term floods.
- **Content (`rg`) multi-term:** uses a single `rg --pcre2` process with
  `^`-anchored non-greedy lookaheads (`^(?=.*?(?i:t1))(?=.*?(?-i:T2))(?!.*?(?i:n1))`,
  positive terms ordered longest-first; `--no-pcre2-unicode` when all terms
  are ASCII so non-UTF-8 bytes never drop matches), or linear-time Rust regex
  directly for `ordered` without negations (`(?i:t1).*?(?-i:T2)`). Anchoring
  with `^` is essential: unanchored PCRE2 lookaheads exhibit $O(L^2)$
  backtracking on 1 MB minified lines (>2 min), whereas `^` + `.*?` finishes
  in 13–26 ms and runs 2.3×–3.4× faster than piped `rg | rg` (389 ms vs
  910 ms on `render alpha`, 341 ms vs 1147 ms on skewed `u uniqtok_1999`),
  while avoiding ANSI-code corruption, path leakage, and `--max-columns`
  truncation drops. If `rg --pcre2` hits PCRE2's hardcoded 10M match limit on
  a >10 MB single-line minified file (or if `rg` lacks PCRE2), `helm-rgfd`
  automatically retries once with a linear-time Rust `rg` pipeline (anchored
  with `(?-u:^[^\x00]*\x00[0-9]+:[0-9]+:.*)`, applying `--max-columns` only
  on the final stage). Unbalanced parentheses/brackets are rejected per term
  before joining to prevent cross-term paren injection. Positive-term
  highlighting and first-match byte column are computed lazily on the visible
  ~100-line page only (< 0.2 ms).
- **Files (`fd`) relative full-path & multi-term:** `fd --full-path` matches
  against the absolute path (including parent directories above the project
  root). To match strictly against the **relative** path (without `./` or
  parent directories) in both single-term and multi-term modes, `fd` pre-filters
  with `--full-path --strip-cwd-prefix` (using `""` when anchored with `^`/`\A`)
  and pipes NUL-delimited relative paths into `rg -a --color=never --null-data`
  (single-term `--smart-case`, multi-term `--pcre2`), terminated by process
  group on cancellation so no stage or temp file can linger.
- **Rejected — fuzzy/flex matching:** character-subsequence flex scoring in
  Emacs over 90k–220k file names blocked the main thread for 62–358 ms (and
  334 ms–4+ s on 100k–1M content lines) and broke streaming and deterministic
  order; omitted.
- **Incremental narrowing:** when the new pattern refines the previous one in
  the same `match-style`, all terms are printable ASCII literals, the previous
  search of a tool exited normally below the synchronous size threshold
  (`<= 5,000` records and `<= 1 MiB`), and the tool has no extra arguments
  (nor, for rg, a ripgrep config file), the new results are computed from the
  previous output in Emacs (< 5 ms): same per-term smart-case rule as rg/fd,
  match spans and on-disk byte column recomputed (via `encode-coding-string` so
  non-UTF-8 raw bytes keep exact byte columns), fd matching on the relative
  path. Above the threshold, rg/fd re-run asynchronously so the main thread
  never blocks. rg results are not narrowed if a previous line was truncated
  by `--max-columns`.

Known limitation: `rg` emits literal newlines inside file names that contain
`\n` in its line-oriented output, so such file names split across lines in
`rg` (whereas `fd --print0` handles them cleanly; display replaces `\n` with
`\n` text while keeping the exact path as the real value).

For large searches, a tmpfs `temporary-file-directory` (the default `/tmp` on
modern Linux distributions) is recommended so temporary output and sort files
stay in memory without disk writeback.

### 2.5 Actions

- Files: open (default), other window; `C-j` previews.
- Content: go to file, line and column (rg's column is a byte offset,
  converted with `byte-to-position`); other window; `C-j` previews and
  highlights the line. Buffers opened only for a preview are killed at the
  end of the session (`helm-rgfd-kill-preview-buffers`).

## 3. Measurements

Same setup as section 1.2: 220,100-file tree on tmpfs plus worst cases
(`minified/`: 100 one-line files of ~1 MB; `binary/`; a 40-level `deep/`
chain), `emacs -Q` 32.0.50 with private package copies, private Xvfb, real
key events, all runs under a shared lock with the machine otherwise idle
(< 15 % CPU busy checked before each batch). Metrics per run: lateness of a
10 ms timer (p50/p95/max), input lag (key sent → command run) p95/max, time
from the last key to the first fresh candidate of each source, GC count /
total / longest pause, Emacs CPU seconds. Tables show medians of 3 runs per
variant, variants interleaved (`test/harness/bench.py`).

### 3.1 Tuning screen (before the display cap)

Baseline "A" is the first committed version (no display cap, 300 + 200
candidates rendered, mouse on). Each row adds one change.

| variant | flood (`e`, 30 C-n during it): timer max / input p95 / max ms | GC n / total ms | typical (`render`): first Content / Files ms | names (`kilo_token`): first Files ms |
|---|---|---|---|---|
| A | 25.9 / 10.0 / 18.5 | 8 / 101 | 142 / 199 | 200 |
| + rg `--line-buffered` | 30.8 / 10.2 / 11.0 | 9 / 103 | 142 / 205 | 193 |
| + fd `--max-buffer-time=0` | 34.1 / 10.3 / 12.0 | 7 / 74 | **127 / 127** | **118** |
| + no adaptive read buffering | 35.5 / 10.0 / 10.8 | 7 / 76 | 142 / 197 | 193 |
| + `read-process-output-max` 1 MiB | 38.2 / 9.6 / 15.8 | 8 / 88 | 143 / 214 | 194 |
| + GC headroom while parsing/rendering | **20.3** / 10.0 / 11.2 | **4 / 47** | 146 / 190 | 197 |
| + mouse off | 27.9 / 10.6 / 14.5 | 7 / 84 | 146 / 187 | 203 |
| + first refresh after 30 ms | 33.2 / 10.1 / 11.6 | 7 / 80 | 161 / 161 | 214 |
| B: native module backend | 35.5 / 10.6 / 10.9 | 5 / 60 | 142 / 185 | 196 |
| C: helper binary backend | 29.7 / 10.0 / 10.7 | 6 / 68 | 127 / 182 | 198 |

Kept: fd `--max-buffer-time=0` (Files 40–80 ms sooner), GC headroom (half
the collections), `--line-buffered` and no adaptive buffering (neutral here,
they bound latency for sparse matches), mouse off (with the display cap).
Dropped: 1 MiB reads (no gain, worse max), later first refresh (slower).
B and C: no measurable gain in any of the five scenarios (also sparse,
rapid typing): parsing ≤ 500 capped records is not where Emacs spends its
time.

### 3.2 Where Emacs time goes (flood `e`, version A)

CPU profile of the whole session (byte-compiled, 1 ms samples): 69 %
automatic GC, 11 % refresh (all of it `helm-update` → `helm-insert-match`,
mostly `put-text-property`), 12 % redisplay, 4 % our process filter
(parsing). Memory profile: rendering (`helm-insert-match`: insert,
`put-text-property`, `add-text-properties`, per-line mouse keymaps) 40 %,
our parsing 27 %, redisplay 12 %. Hence GC headroom and the display cap.

### 3.3 Render cost versus candidates

`test/harness/render_cost.py`: one `helm-update` of the two sources in a
real session, median of 15, GC excluded, mouse support off.

| candidates per source | 25 | 50 | 100 | 200 | 300 |
|---|---|---|---|---|---|
| render ms | 0.7 | 1.1 | 1.8 | 3.5 | 5.2 |

That is about 9 µs per candidate line: rendering all 1500 candidates
collected at the default caps takes about 13 ms, plus GC.

### 3.4 Large-list primitives at 100k–1M lines (v0.4)

Before finalizing the v0.4 architecture (and deciding whether any C native
module is needed), we measured Emacs C primitives and external tools on
100k, 500k and 1M lines (9.2 / 45.8 / 91.7 MB) and on a shallow Linux kernel
tree (~90k files):

| operation | 100k lines | 500k lines | 1M lines | decision |
|---|---|---|---|---|
| `count-lines` (full buffer) | 0.80 ms | 4.45 ms | 8.18 ms | Incremental per-region count (< 0.2 ms) |
| `forward-line` from bob to N/2 | 3.84 ms | 20.91 ms | 33.92 ms | Cached cursor + bob/eob choice |
| `forward-line -100` from eob | 0.03 ms | 0.03 ms | 0.03 ms | `M->` / `C-c >` stays < 1 ms |
| `search-forward` (100% match) | 68.5 ms | 399.1 ms | 680.8 ms | Narrow only below 5k lines / 1 MiB (< 5 ms) |
| Emacs `sort-lines` (blocks UI) | 461.7 ms | 2364.8 ms | — | Rejected (blocks main thread) |
| `rg --sort path` (kernel `static`, 958k) | — | — | 4941 ms (vs 672 ms parallel) | Rejected (7–10× slower) |
| `write-region` 130 MB (1 shot vs 8 MiB chunks) | — | — | 63.5 ms (1 shot) / ~4 ms per 8 MiB chunk | Chunked async `write-region` |
| External `LC_ALL=C sort -s -t '\0' -k1,1` (958k, off-thread) | — | — | 261.8 ms (0 ms main-thread block) | **Chosen** |

Every main-thread operation stays well below 16 ms even at 1M lines, so a
native module is unnecessary.

### 3.5 Profiling optimization: Lisp filter vs native C buffer insertion (v0.4)

Profiling the initial v0.4 prototype (which used a Lisp `:filter` for every
output chunk) on a 958k-line / 2M-line flood revealed that Emacs allocated a
fresh Lisp string per 64 KiB read, causing 76% CPU in automatic GC (182–370
collections, 2.5–4.2 s total GC) and starving X11 input events (`flood2`
input lag p95 = 146.1 ms). Switching the process filter to `nil` after the
first chunk (so Emacs inserts directly into the hidden unibyte buffer in C)
and polling the buffer every 50 ms cut GC by ~10× and brought input lag back
within targets:

| scenario (idle host, 3-run medians) | before (`:filter` Lisp): input p95 / max ms | before: GC n / total ms | after (`:filter nil`): input p95 / max ms | after: GC n / total ms |
|---|---|---|---|---|
| 220k `flood1` (`e`, 30 C-n) | 29.4 / 34.5 | 329 / 3473 | **15.6 / 17.8** | **33 / 355** |
| 220k `flood2` (`re`, 30 C-n) | 146.1 / 156.3 | 182 / 2473 | **18.6 / 23.9** | **36 / 373** |
| kernel `e` (2M safety limit, 30 C-n) | 25.7 / 31.1 | 370 / 4239 | **15.4 / 21.7** | **43 / 496** |
| kernel `static` (958k, 30 C-n) | 112.1 / 142.7 | 192 / 2232 | **16.1 / 25.4** | **51 / 521** |

Raising `read-process-output-max` above the 64 KiB default (tested at 128 KiB,
256 KiB and 1 MiB) sped up total drain time but worsened input lag p95/max
(e.g. 50–74 ms at 1 MiB due to larger single-read buffer growth and GC
pauses), so the default 64 KiB is kept.

### 3.6 v0.5 optimizations: session GC headroom & file-backed output

Profiling v0.4.1 on heavy floods (`return`, `static`, `re`) revealed two
remaining bottlenecks:

1. **Automatic GC pauses during floods:** `helm-rgfd--with-gc-headroom` only
   wrapped `helm-update`, leaving ~30 automatic 10–13 ms GCs during a flood.
   Binding `gc-cons-threshold` (≥ 64 MiB) and `gc-cons-percentage` (≥ 0.5)
   around the `helm` call in `helm-rgfd--run` (automatically restored on
   exit) eliminated automatic GCs during searches (`kernel return` input lag
   p95 19.0 → 13.4 ms, p = 0.036; `kernel static` 18.6 → 12.9 ms, p = 0.012;
   `220k re` 16.3 → 13.6 ms, p = 0.037; 5-pair interleaved A/B).
2. **Redisplay storms from piped process output:** Emacs's `process.c` calls
   `redisplay_preserve_echo_area` after every 64 KiB `read_process_output`
   chunk, even into an invisible buffer, causing 4,300–5,300 wasted
   redisplays per flood (85–88% of Emacs CPU, 3.7–4.0 s) and ~160 MB peak
   RSS. Redirecting `rg`/`fd` stdout to a temporary file under
   `temporary-file-directory`, sorting directly with `sort -o`, and indexing
   in 512 KiB yielding chunks with `forward-line` (~0.85 ms per chunk) and a
   1024-record byte-offset stride index eliminated the redisplay storm:

| scenario (5-pair interleaved A/B, idle host 7.5% CPU) | input lag p95 / max ms | first rg ms | Emacs CPU s | peak RSS MB | GC n |
|---|---|---|---|---|---|
| kernel `e` (2M limit, 30 C-n) | **10.6 / 15.6** (-26% p95) | 119.6 | **0.31** (-92%) | **70.5** (-57%) | 0 |
| kernel `return` (1.4M, 20 C-n) | **12.6 / 14.2** (-16% p95) | 117.9 | **0.67** (-82%) | **72.4** (-55%) | 0 |
| kernel `static` (958k, 30 C-n) | **13.4 / 16.0** | **117.1** | **0.63** (-84%) | **72.5** (-55%) | 0 |
| 220k `re` (30 C-n) | **11.8 / 13.5** (-11% p95) | **110.1** (-9%) | **0.70** (-83%) | **73.1** (-56%) | 0 |
| 220k `e` (30 C-n) | **11.8 / 14.5** (-19% p95) | **111.5** (-8%) | **0.50** (-88%) | **72.3** (-52%) | 0 |
| kernel `kswapd` (591 rg) | **3.3 / 3.3** | 125.3 | **0.10** (-57%) | 68.7 | 0 |
| 220k `rapid30` (30 keys/s) | **3.9 / 4.3** | – | 0.13 | 67.3 | 0 |

Rejected in v0.5 measurements:
- **4 MiB file-scan chunks with `search-forward`:** blocked 14–24 ms per
  tick (regressed input p95 to 20–22 ms); replaced by 512 KiB +
  `forward-line` (0.85 ms/tick).
- **`rg --mmap`:** 3.3×–9.9× slower on the 220k tree (2938 ms vs 878 ms on
  `render`; 2662 ms vs 268 ms on sparse).
- **Persistent search server / warm process pool:** direct `rg`/`fd` spawn
  cost is 1.1–1.25 ms (`sh -c exec` adds 0.85 ms), so < 2 ms potential gain
  does not justify the complexity.
- **Custom `rg`/`fd`/`sort` thread/buffer overrides:** defaults are optimal
  on the 220k tree (`sort` 151.5 ms for 498k lines; `-S 64M` spills to
  273.9 ms).
- **Lowering `helm-rgfd-input-idle-delay` to `0.05` s:** fires intermediate
  searches between normal 80–100 ms keystrokes, regressing `rapid10` input
  lag p95 from 8.3 → 37.9 ms (+357%, p = 0.012) and CPU +314%; `0.1` s is
  kept.
- **External paging/counting daemon ("Emacs only UI"):** considered and not
  pursued — the file-backed design with 512 KiB `forward-line` stride
  indexing already keeps every main-thread call under 4 ms and meets input-lag
  targets even on multi-million-file trees, so an external daemon would add
  complexity without meaningful gain.

All complete queries report exact totals matching direct `rg | wc -l` and
`fd --full-path | wc -l`, and `C-c >` / `M->` jumps directly to the exact
last match in sorted order; `e` on the kernel tree hits the 2M safety limit
cleanly with a prominent warning header.

## 4. Reproducing

```sh
python3 test/make-tree.py /tmp/helm-rgfd-tree 220000
make test                     # unit + property tests, checkdoc, byte-compile
make fuzz                     # 1000-case randomized differential fuzzer
make test-interactive         # real helm sessions (needs Xvfb, xdotool)
make bench TREE=/tmp/helm-rgfd-tree
python3 test/harness/render_cost.py --root /tmp/helm-rgfd-tree
```
