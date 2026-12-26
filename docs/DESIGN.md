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
  `helm-rgfd` runs `rg` and `fd` itself. Their process filters only *parse*
  lines into candidate strings in Lisp lists (no buffer insertion), and stop
  (SIGKILL) a tool as soon as its cap is reached. The two helm sources are
  ordinary sync sources (`:match-dynamic t`, `:volatile t`) whose candidate
  functions just return those lists, so helm renders them the normal way —
  erase and insert sequentially at the end of the buffer, the fast path — in
  a fixed order (Content, then Files). A throttled timer asks helm to
  re-render while results stream in. Navigation, marking, actions,
  persistent action and follow mode are all stock helm behaviour.
- **(c) Native module.** Only if Lisp parsing were the bottleneck. It is not:
  see the measurements of the final implementation in section 3. Parsing is
  bounded by the candidate caps (a few hundred lines per tool per search) and
  the expensive work — walking the tree, reading files, matching — already
  happens in the external processes.

## 2. Design of the chosen approach

### 2.1 Session and processes

- `helm-rgfd` computes the root (`project-current` → `project-root`, else
  `default-directory`) and whether to include hidden and ignored files
  (`C-u`). It builds a session object captured by both sources.
- The candidate function of a source is called by helm on every update.
  When it sees a pattern different from the one being searched, it stops
  both tools and starts new ones for the new pattern. Process creation and
  bookkeeping run with `inhibit-quit` bound, because helm computes candidates
  inside `while-no-input`; an input event can therefore never leave a started
  process unrecorded.
- **Debounce:** the session sets helm's `helm-input-idle-delay` for its buffer
  to `helm-rgfd-input-idle-delay`, so helm updates (and new searches) only
  start once typing pauses.
- **Kill stale processes on each new input:** a buffer-local
  `post-command-hook` in the helm minibuffer stops the running tools as soon
  as the minibuffer text no longer equals the searched pattern, before the
  debounce expires. Old processes therefore never compete with the next
  search for CPU, and their output is never parsed.
- `rg` is always given an explicit path (`.`): without one, ripgrep searches
  standard input when it is not a terminal, and an Emacs pipe is not.
- Output: `rg --null --line-number --column --no-heading --color=always`
  with every color except the match disabled; the NUL after the path makes
  paths with colons unambiguous, and the ANSI match markers give exact match
  highlighting without re-implementing rg's regex syntax in Emacs.
  `--max-columns` (with preview) keeps minified one-line files from flooding
  Emacs. `fd --print0` gives NUL separated names.
- Each tool stops itself at its cap (`helm-rgfd-rg-limit`,
  `helm-rgfd-fd-limit`); its status (running / done / limit / error) is shown
  in the source header. stderr goes to a separate pipe so error messages (bad
  regexp, ...) can be shown instead of being mixed into results.
- Cleanup: the sources' `cleanup` functions and an `unwind-protect` around the
  helm call stop all processes and timers when the session ends, however it
  ends (action, `C-g`, error).

### 2.2 Display

- Results stream: the first batch for a new pattern is rendered quickly
  (`helm-rgfd-first-refresh-delay`), later batches at most every
  `helm-rgfd-refresh-interval`, and once more when a tool finishes.
- A refresh keeps the user's selection: if the selection is not the first
  candidate, the same candidate is selected again after re-rendering.
- Refreshes are skipped while the action menu is shown, during a persistent
  action, while helm updates are suspended, or while the minibuffer text is
  ahead of the searched pattern (helm will update anyway).
- Until the first result for a new pattern arrives, the previous results stay
  on screen (header marked as updating) instead of blanking the buffer, which
  removes flicker while typing.

### 2.3 Actions

- Files: open file (default), open in other window. Persistent action
  (`C-j`) previews the file.
- Content: go to file at line and column (default), other window. The column
  rg reports is a byte offset; it is converted with `byte-to-position`, so
  lines with non-ASCII text land on the right character. Persistent action
  previews and highlights the line.
- Marked candidates are honoured by the open actions.

## 3. Measurements of the implementation

(Filled in from `test/harness/measure.py` runs; see section 4.)

## 4. Reproducing

```sh
python3 test/make-tree.py /tmp/helm-rgfd-tree 220000
make test                     # unit tests, checkdoc, byte-compile
make test-interactive         # needs Xvfb and xdotool
make bench TREE=/tmp/helm-rgfd-tree
```
