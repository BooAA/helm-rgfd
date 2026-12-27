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
  helm-rgfd runs rg and fd itself. Their process filters only *parse* lines
  into candidate strings in Lisp lists (no buffer insertion) and stop
  (SIGKILL) a tool as soon as its cap is reached. The helm sources are
  ordinary sync sources (`:match-dynamic t`, `:volatile t`) whose candidate
  functions return those lists, so helm renders them the normal way — erase
  and insert sequentially at the end of the buffer, the fast path — in a
  fixed order (Content, then Files). A throttled timer asks helm to
  re-render while results stream in.
- **(c) Native code** — either a dynamic module (B) or an external helper
  binary (C) doing the reading, parsing and capping. Both were built as
  prototypes and measured against (b): see section 3.2. Neither is faster in
  any scenario, because once results are capped, parsing is a small part of
  Emacs's work; the cost that remains — helm rendering the candidates — has
  to happen in the Lisp thread whatever produces the strings.

## 2. Design

### 2.1 Tools and sessions

- A *tool* (`helm-rgfd--tool`) describes one external search program: how
  to find it, its arguments, its record separator, a parser from one output
  record to a helm candidate, a narrowing function, its candidate limit, its
  actions and persistent action. rg and fd are the two tools; each becomes
  one helm source. `helm-rgfd-tools` chooses which are shown and in which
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
- Processes are created with `process-adaptive-read-buffering` off; parsing
  and rendering run with `gc-cons-threshold` raised to 64 MiB, which halves
  the number of collections during a burst (section 3.1).
- Each tool stops itself at its cap (`helm-rgfd-rg-limit` 1000,
  `helm-rgfd-fd-limit` 500). stderr goes to a separate pipe; errors (an
  invalid regexp…) are shown in the echo area, as helm shows no header for
  an empty source.
- Cleanup: the sources' `cleanup` functions and an `unwind-protect` around
  the helm call stop all processes and timers however the session ends.

### 2.3 Display

- Results stream: the first results of a search and the final state are
  shown after `helm-rgfd-first-refresh-delay` (10 ms), intermediate batches
  at most every `helm-rgfd-refresh-interval` (150 ms).
- **Caps.** Each tool stops at its collection cap (`helm-rgfd-rg-limit`
  1000, `helm-rgfd-fd-limit` 500) and the header then says "first N". All
  collected candidates are shown by default; rendering them all takes
  about 13 ms (section 3.3). An optional display cap
  (`helm-rgfd-display-limit`, `C-c +` to show all) exists for slow
  machines. An earlier version defaulted to 300/200 collected and 100
  shown: because rg prints in a different order on every run, a query with
  ~600 matches showed a different, incomplete subset each time — a user
  saw a file's matches appear only on a retry. The caps are now high
  enough for normal queries, and finished results are sorted by file and
  line so every run shows the same list in the same order.
- A refresh renders through `helm-update` with the candidate lists passed
  in, so helm cannot skip it because of pending input. When the rendered
  lists did not change (only counts/states changed, e.g. more results beyond
  the display cap), only the header overlays are updated.
- A refresh keeps the selected candidate (found again by its real value).
- Refreshes are deferred (at the refresh interval) while the action menu,
  a persistent action, another minibuffer or another helm session is
  active, and dropped when the input is ahead of the searched pattern.
- Until the first result of a new pattern arrives, the previous results
  stay on screen (header "updating…") instead of blanking the buffer.
- `helm-allow-mouse` is off in the session by default
  (`helm-rgfd-allow-mouse`): with it, helm builds a keymap per candidate.

### 2.4 Incremental narrowing

When the new pattern contains the previous one, both are printable ASCII
without regexp operators, the previous search of a tool exited normally
(not stopped by a new input, by its limit or by a signal), and the tool
has no extra arguments (nor, for rg, a ripgrep config
file), the new results are computed from the previous ones in Emacs: same
smart-case rule as rg/fd, match spans and the byte column recomputed, fd
matching on the base name. rg results are not narrowed if a previous line
was truncated by `--max-columns`. A property test checks that narrowed
results are identical (including faces) to a fresh search.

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

### 3.4 Current version

Same harness, medians of 3 runs, default settings (1000 / 500 collected,
all shown):

| scenario | timer lateness max ms | input lag p95 / max ms | first results ms (Content / Files) | GC n / longest ms | Emacs CPU s |
|---|---|---|---|---|---|
| flood `e` (C-n presses during it) | 31.7 | 11.2 / 30.0 | 137 / 187 | 8 / 15.3 | 0.49 |
| flood `re` | 19.4 | 12.2 / 32.0 | 145 / 208 | 6 / 15.4 | 0.45 |
| `render` | 20.9 | 3.6 / 3.6 | 146 / 205 | 5 / 12.9 | 0.20 |
| sparse `uniqtok_1999` | 19.1 | 3.4 / 3.6 | 421 / – | 1 / 14.2 | 0.12 |
| extend a finished search (narrowed) | 14.6 | 3.4 / 3.8 | 112 / – | 2 / 12.4 | 0.21 |
| file names only | 16.1 | 3.7 / 3.7 | – / 120 | 1 / 10.5 | 0.11 |

"First results" counts from the last key and includes the 100 ms input
debounce. Input lag includes about 3 ms of X event delivery. No run left a
child process behind; no key was lost. With the 2000 / 1000 caps tried
first, a one-letter flood reached 70–90 ms input lag, hence 1000 / 500.

On a Linux kernel tree, `kswapd` (591 matching lines in 82 files) shows
all 591 lines, identical to rg's output and in the same order, in 20 of 20
runs typed at 20–250 ms per key with the input cleared between runs; the
displayed count grows monotonically while streaming (e.g. 27 → 504 →
586 → 591).

## 4. Reproducing

```sh
python3 test/make-tree.py /tmp/helm-rgfd-tree 220000
make test                     # unit + property tests, checkdoc, byte-compile
make test-interactive         # real helm sessions (needs Xvfb, xdotool)
make bench TREE=/tmp/helm-rgfd-tree
python3 test/harness/render_cost.py --root /tmp/helm-rgfd-tree
```

The B and C prototypes are built with the Makefiles in
`test/investigation/backend-*`.
