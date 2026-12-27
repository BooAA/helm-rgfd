# helm-rgfd

Search **file contents** with [ripgrep](https://github.com/BurntSushi/ripgrep)
and **file names** with [fd](https://github.com/sharkdp/fd) at the same time,
as you type, in one [helm](https://github.com/emacs-helm/helm) session:

```
rg/fd: render
Content (rg) in ~/src/project/  [1,248, 1-100]
  ui/view.cc:120:  void RenderFrame(const Frame& frame) {
  ...
Files (fd)  [42]
  ui/render_widget.cc
  ...
```

- Both tools run as asynchronous processes in the project root
  (`project-current`), or in `default-directory` outside a project.
- Complete results for large match counts: output is collected into a
  temporary file per search (under `temporary-file-directory`; a tmpfs
  directory is recommended for large searches), indexed incrementally without
  holding raw output in Emacs memory, sorted asynchronously in deterministic
  order, and displayed a page at a time so Emacs stays responsive while every
  match remains reachable by paging.
- A single high memory-safety limit stops runaway queries and shows a clear
  warning in the source header; results are never silently truncated.
- `.gitignore` & co. and hidden files are respected; with `C-u` they are
  searched too.

## Requirements

- Emacs 28.1 or later, helm 3.9 or later, and POSIX `sh` in `exec-path`.
- `rg` and `fd` in `exec-path`. Debian and Ubuntu install fd as `fdfind`;
  both names are detected (`fdfind` first, because `fd` can be an unrelated
  program there). If only one of the tools is installed, helm-rgfd works with
  that one.
- GNU `sort` in `exec-path` (optional; used asynchronously for deterministic
  result order. When absent, complete results are still shown with an
  `unsorted` indicator).

## Installation

With `package-vc` (Emacs 29+), from a clone or directly from its URL:

```elisp
(package-vc-install-from-checkout "/path/to/helm-rgfd" "helm-rgfd")
;; or
(package-vc-install "<repository URL>")
```

With `use-package` and `:vc` (Emacs 30+):

```elisp
(use-package helm-rgfd
  :vc (:url "<repository URL>" :rev :newest)
  :bind ("C-c s" . helm-rgfd))
```

From a local clone:

```elisp
(use-package helm-rgfd
  :load-path "/path/to/helm-rgfd"
  :commands (helm-rgfd helm-rgfd-in-directory)
  :bind ("C-c s" . helm-rgfd))
```

## Usage

`M-x helm-rgfd` and start typing (at least `helm-rgfd-min-input-length`
characters, 3 by default).

### Patterns and multi-term matching

Whitespace separates terms. By default (`helm-rgfd-match-style` =
`any-order`), a line or file name matches when it contains all positive terms
in any order, and none of the negated terms:

- `render alpha` — matches lines (or full relative file paths) containing both
  `render` and `alpha` in either order.
- `render !test` — matches lines (or paths) containing `render` and not
  containing `test`. A bare `!` is ignored while you type the term after it.
- `foo\ bar` — `\ ` matches a literal space (strict phrase).
- `\!render` — `\!` at the start of a term matches a literal `!`.
- Each term is a regular expression with independent smart-case (case-sensitive
  only when that term contains an uppercase letter).
- Single-term input (no unescaped spaces or leading `!`) is passed directly to
  `rg` and `fd`. File-name search (`fd`) matches the whole relative path
  (`--full-path`).
- Press `C-c m` (`helm-rgfd-toggle-match-style`) to switch the current session
  between `any-order` and `ordered` (where spaces require terms to appear in
  the order typed, showing `[ordered]` in the header).

| Key | In "Content (rg)" | In "Files (fd)" |
|---|---|---|
| `RET` | go to the file at the matching line and column | open the file |
| `C-j` | preview the match (helm stays open) | preview the file |
| `C-c o` | go to the match in another window | open in another window |
| `C-c m` | toggle `any-order` / `ordered` multi-term matching | same |
| `C-n` / `C-p` / `C-v` / `M-v` | navigate; slides the page automatically near an edge | same |
| `M->` / `C-c >` | jump to the last match of the current source | same |
| `M-<` / `C-c <` | jump to the first match | same |
| `TAB` | action menu | action menu |
| `C-o` | next source | next source |

Marked candidates (`C-SPC`) are all opened, including candidates marked
across different pages; `M-a` marks all candidates on the current page.
`C-u M-x helm-rgfd` includes hidden and ignored files.
`M-x helm-rgfd-in-directory` searches a directory you choose instead of the
project root.

Each source header shows the true running total and state:

- `12,345...` while collecting;
- `12,345, sorting...` while sorting finished results;
- `12,345` when complete (sorted by file and line; `12,345, unsorted` if
  external `sort` is unavailable);
- `, 1-100` (or the current range) when results span multiple pages;
- `2,000,000+ — too many matches, refine your pattern` if a search exceeds
  the memory-safety limit.

Errors (for example an invalid regexp) are shown in the echo area.

When you extend the pattern of a small finished search (`uniqtok` →
`uniqtok_5`) and both patterns are plain strings, the new results are
computed from the previous ones in Emacs without running rg and fd again.

## Customization

`M-x customize-group RET helm-rgfd`. The main options:

| Option | Default | Meaning |
|---|---|---|
| `helm-rgfd-rg-executable` | `"rg"` | ripgrep program |
| `helm-rgfd-fd-executable` | `nil` | fd program; `nil` detects `fdfind` or `fd` |
| `helm-rgfd-rg-extra-args` | `nil` | extra rg arguments, e.g. `("--type" "cpp")` |
| `helm-rgfd-fd-extra-args` | `nil` | extra fd arguments, e.g. `("--extension" "el")` |
| `helm-rgfd-tools` | `(rg fd)` | which searches to show, in order |
| `helm-rgfd-match-style` | `any-order` | multi-term matching: `any-order` (AND) or `ordered` |
| `helm-rgfd-max-matches` | `2000000` | safety limit on matches per tool (`nil` for none) |
| `helm-rgfd-max-output-bytes` | `512 MiB` | safety limit on raw output bytes per tool (`nil` for none) |
| `helm-rgfd-page-size` | `nil` | candidates per page (`nil` = `max(2 × height, 100)`) |
| `helm-rgfd-narrow` | `t` | narrow small finished results instead of searching again |
| `helm-rgfd-allow-mouse` | `nil` | `helm-allow-mouse` in the session (costs render time) |
| `helm-rgfd-min-input-length` | `3` | characters before searching |
| `helm-rgfd-input-idle-delay` | `0.1` | idle seconds before a new search |
| `helm-rgfd-refresh-interval` | `0.15` | seconds between redisplays while streaming |
| `helm-rgfd-first-refresh-delay` | `0.01` | delay before showing the first results |
| `helm-rgfd-max-columns` | `300` | longer lines are shown truncated |
| `helm-rgfd-use-project` | `t` | search from the project root |
| `helm-rgfd-kill-preview-buffers` | `t` | kill buffers opened only for a preview |

Your ripgrep configuration file (`RIPGREP_CONFIG_PATH`) is honoured. Options
that change rg's output format there may confuse helm-rgfd; add
`"--no-config"` to `helm-rgfd-rg-extra-args` if needed.

## How it works

helm-rgfd runs rg and fd asynchronously into temporary files under
`temporary-file-directory` (a tmpfs directory is recommended for large
searches), indexes them in small yielding chunks, sorts finished results
asynchronously with external `sort -o`, and feeds only the active page of
parsed candidates to ordinary helm sources. All temporary files are deleted
when a search is replaced or the session ends. The design notes are in
[docs/DESIGN.md](docs/DESIGN.md).

## Development

```sh
make test EMACS=/path/to/emacs HELM_LOAD_PATH=/path/to/helm:/path/to/helm-core:/path/to/async:/path/to/wfnames
make fuzz ...               # randomized differential fuzzer against direct rg/fd
make test-interactive ...   # real helm sessions on a private Xvfb display (needs Xvfb, xdotool)
make bench ...              # responsiveness measurements on a generated tree
```

All targets run `emacs -Q` with a temporary `HOME`.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
