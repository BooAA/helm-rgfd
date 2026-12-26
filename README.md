# helm-rgfd

Search **file contents** with [ripgrep](https://github.com/BurntSushi/ripgrep)
and **file names** with [fd](https://github.com/sharkdp/fd) at the same time,
as you type, in one [helm](https://github.com/emacs-helm/helm) session:

```
rg/fd: render
Content (rg) in ~/src/project/  [first 300]
  ui/view.cc:120:  void RenderFrame(const Frame& frame) {
  ...
Files (fd)  [42]
  ui/render_widget.cc
  ...
```

- Both tools run as asynchronous processes in the project root
  (`project-current`), or in `default-directory` outside a project.
- Emacs stays responsive on very large trees: searches are debounced, the
  previous rg/fd processes are killed as soon as the input changes, each tool
  is stopped once it has produced enough results, and results are displayed
  while they stream in.
- `.gitignore` & co. and hidden files are respected; with `C-u` they are
  searched too.

## Requirements

- Emacs 28.1 or later, helm 3.9 or later.
- `rg` and `fd` in `exec-path`. Debian and Ubuntu install fd as `fdfind`;
  both names are detected (`fdfind` first, because `fd` can be an unrelated
  program there). If only one of the tools is installed, helm-rgfd works with
  that one.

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
characters, 2 by default). The pattern is passed as is to `rg` (a regexp,
smart case) and to `fd` (a regexp on the base name, smart case).

| Key | In "Content (rg)" | In "Files (fd)" |
|---|---|---|
| `RET` | go to the file at the matching line and column | open the file |
| `C-j` | preview the match (helm stays open) | preview the file |
| `C-c o` | go to the match in another window | open in another window |
| `C-c +` | show all collected results, not only the first 100 | same |
| `TAB` | action menu | action menu |
| `C-o` | next source | next source |

Marked candidates (`C-SPC`, `M-a`) are all opened. `C-u M-x helm-rgfd`
includes hidden and ignored files. `M-x helm-rgfd-in-directory` searches a
directory you choose instead of the project root.

Each source header shows the search state: `123...` while running, `123`
when done, `first 300` when the tool was stopped at its limit, and `, 100
shown` when only part of the results is displayed. Errors (for example an
invalid regexp) are shown in the echo area.

When you extend the pattern of a finished search (`uniqtok` → `uniqtok_5`)
and both patterns are plain strings, the new results are computed from the
previous ones in Emacs, without running rg and fd again.

## Customization

`M-x customize-group RET helm-rgfd`. The main options:

| Option | Default | Meaning |
|---|---|---|
| `helm-rgfd-rg-executable` | `"rg"` | ripgrep program |
| `helm-rgfd-fd-executable` | `nil` | fd program; `nil` detects `fdfind` or `fd` |
| `helm-rgfd-rg-extra-args` | `nil` | extra rg arguments, e.g. `("--type" "cpp")` |
| `helm-rgfd-fd-extra-args` | `nil` | extra fd arguments, e.g. `("--full-path")` |
| `helm-rgfd-tools` | `(rg fd)` | which searches to show, in order |
| `helm-rgfd-rg-limit` / `helm-rgfd-fd-limit` | 300 / 200 | results collected per pattern |
| `helm-rgfd-display-limit` | 100 | results shown per source (`C-c +` shows all) |
| `helm-rgfd-narrow` | `t` | narrow finished results instead of searching again |
| `helm-rgfd-allow-mouse` | `nil` | `helm-allow-mouse` in the session (costs render time) |
| `helm-rgfd-min-input-length` | 2 | characters before searching |
| `helm-rgfd-input-idle-delay` | 0.1 | idle seconds before a new search |
| `helm-rgfd-refresh-interval` | 0.15 | seconds between redisplays while streaming |
| `helm-rgfd-first-refresh-delay` | 0.01 | delay before showing the first results |
| `helm-rgfd-max-columns` | 300 | longer lines are shown truncated |
| `helm-rgfd-use-project` | `t` | search from the project root |
| `helm-rgfd-kill-preview-buffers` | `t` | kill buffers opened only for a preview |

Your ripgrep configuration file (`RIPGREP_CONFIG_PATH`) is honoured. Options
that change rg's output format there may confuse helm-rgfd; add
`"--no-config"` to `helm-rgfd-rg-extra-args` if needed.

## How it works

Helm's async sources are not designed to be combined: with two of them
Emacs froze for ~370 ms per search in our measurements, and the section order
depended on which process printed first. helm-rgfd therefore runs rg and fd
itself, parses their output into capped lists, and shows them through two
ordinary helm sources that it refreshes while results arrive. The full
investigation, with measurements, is in [docs/DESIGN.md](docs/DESIGN.md).

## Development

```sh
make test EMACS=/path/to/emacs HELM_LOAD_PATH=/path/to/helm:/path/to/helm-core:/path/to/async:/path/to/wfnames
make test-interactive ...   # real helm sessions on a private Xvfb display (needs Xvfb, xdotool)
make bench ...              # responsiveness on a generated 220k-file tree
```

All targets run `emacs -Q` with a temporary `HOME`.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
