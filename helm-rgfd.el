;;; helm-rgfd.el --- Search file contents (rg) and file names (fd) in one helm session  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA

;; Author: BooAA <s930054123yaoyao@gmail.com>
;; Maintainer: BooAA <s930054123yaoyao@gmail.com>
;; Version: 0.5.2
;; Package-Requires: ((emacs "28.1") (helm "3.9"))
;; Keywords: matching, files, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `helm-rgfd' searches, as you type, file contents with ripgrep (rg)
;; and file names with fd, and shows both result sets as two sources
;; of a single helm session: "Content" and "Files".
;;
;; Both tools run as external asynchronous processes in the project
;; root (or `default-directory' outside a project).  Output is
;; collected directly into a temporary file per search (with a hidden
;; unibyte buffer fallback), indexed in small yielding chunks without
;; per-line Lisp parsing, and only the currently visible page of
;; candidates is parsed and passed to helm.  Moving near the edge of a
;; page loads the next or previous page seamlessly; `M->' and `C-c >'
;; jump to the last match.  Finished results are sorted asynchronously
;; in deterministic order.  A single high memory-safety limit stops
;; runaway queries and shows a clear warning in the source header.
;;
;; With a prefix argument, hidden files and files ignored by
;; .gitignore and similar files are searched too.
;;
;; Actions: RET on a file name opens it; RET on a content match jumps
;; to the file at that line and column.  C-j previews either without
;; leaving helm.  C-c o opens in another window.
;;
;; See docs/DESIGN.md in the source repository for the architecture
;; and measurements.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'project)
(require 'helm)
(require 'helm-utils)

;;;; Customization

(defgroup helm-rgfd nil
  "Search file contents with rg and file names with fd in one helm session."
  :group 'helm
  :prefix "helm-rgfd-")

(defcustom helm-rgfd-tools '(rg fd)
  "Searches shown by `helm-rgfd', in display order.
Each element is the name of a tool: `rg' (file contents) or `fd'
\(file names)."
  :type '(repeat (choice (const :tag "File contents (rg)" rg)
                         (const :tag "File names (fd)" fd))))

(defcustom helm-rgfd-rg-executable "rg"
  "Name or absolute file name of the ripgrep executable."
  :type 'string)

(defcustom helm-rgfd-fd-executable nil
  "Name or absolute file name of the fd executable.
When nil, use \"fdfind\" (the name used by Debian and Ubuntu) if
it is found in the variable `exec-path', else \"fd\"."
  :type '(choice (const :tag "Detect fdfind or fd" nil) string))

(defcustom helm-rgfd-rg-extra-args nil
  "Extra command line arguments passed to rg, before the pattern.
For example (\"--type\" \"cpp\") or (\"--no-config\")."
  :type '(repeat string))

(defcustom helm-rgfd-fd-extra-args nil
  "Extra command line arguments passed to fd, before the pattern.
For example (\"--extension\" \"el\") or (\"--max-depth\" \"4\")."
  :type '(repeat string))

(defcustom helm-rgfd-max-matches 2000000
  "Safety limit on matches collected per tool, or nil for no line limit.
When a tool exceeds this limit or `helm-rgfd-max-output-bytes', it
is stopped and the source header warns that there are too many
matches."
  :type '(choice (const :tag "No line limit" nil) natnum))

(defcustom helm-rgfd-max-output-bytes (* 512 1024 1024)
  "Safety limit on raw output bytes collected per tool, or nil.
When a tool exceeds this limit or `helm-rgfd-max-matches', it is
stopped and the source header warns that there are too many
matches."
  :type '(choice (const :tag "No byte limit" nil) natnum))

(defcustom helm-rgfd-page-size nil
  "Number of candidates rendered per source page, or nil for automatic.
When nil, each source renders `max(2 * height, 100)' candidates
at a time (where height is the helm window body height) and
slides the page automatically as you navigate."
  :type '(choice (const :tag "Automatic" nil) natnum))

(defcustom helm-rgfd-allow-mouse nil
  "Value of `helm-allow-mouse' in `helm-rgfd' sessions.
Mouse support makes helm build a keymap for every candidate line,
which roughly doubles the cost of each redisplay."
  :type 'boolean)

(defcustom helm-rgfd-match-style 'any-order
  "How multiple whitespace-separated terms are matched.
`any-order' matches lines and file names containing all positive
terms in any order (and none of the `!term' negated terms).
`ordered' requires positive terms to appear in the order typed.
Use `\\ ' for a literal space and `\\!' for a literal leading bang."
  :type '(choice (const :tag "Any order (AND)" any-order)
                 (const :tag "Ordered (space = .*)" ordered)))

(defcustom helm-rgfd-min-input-length 2
  "Minimum pattern length before searching starts."
  :type 'natnum)

(defcustom helm-rgfd-input-idle-delay 0.1
  "Seconds of idle time after typing before a new search starts."
  :type 'number)

(defcustom helm-rgfd-first-refresh-delay 0.01
  "Seconds to wait after the first results of a search before showing them."
  :type 'number)

(defcustom helm-rgfd-refresh-interval 0.15
  "Minimum seconds between two redisplays while results stream in."
  :type 'number)

(defcustom helm-rgfd-max-columns 300
  "Content lines longer than this many bytes are shown truncated.
Passed to rg as --max-columns together with --max-columns-preview.
nil means no limit."
  :type '(choice (const :tag "No limit" nil) natnum))

(defcustom helm-rgfd-narrow t
  "When non-nil, narrow small complete results instead of searching again.
If the new pattern contains the previous one, both are plain ASCII
strings without regexp operators, and the previous search finished
completely below the narrowing size threshold, the new results are
computed in Emacs from the previous ones.  This is skipped for a
tool whose extra arguments are set, since they may change what a
match is."
  :type 'boolean)

(defcustom helm-rgfd-use-project t
  "When non-nil, search from the root of the current project.
The project is found with `project-current'.  When nil, or when
there is no project, search from `default-directory'."
  :type 'boolean)

(defcustom helm-rgfd-kill-preview-buffers t
  "When non-nil, kill buffers that were only opened for a preview.
At the end of the session, file buffers created by the persistent
action are killed unless they are displayed in a window or modified."
  :type 'boolean)

(defface helm-rgfd-file
  '((t :inherit compilation-info))
  "Face for file names of content matches.")

(defface helm-rgfd-line-number
  '((t :inherit compilation-line-number))
  "Face for line numbers of content matches.")

(defface helm-rgfd-match
  '((t :inherit helm-match))
  "Face for the matching part of a candidate.")

(defface helm-rgfd-directory
  '((t :inherit shadow))
  "Face for the directory part of file name candidates.")

(defface helm-rgfd-status
  '((t :inherit shadow))
  "Face for the search status shown in source headers.")

(defface helm-rgfd-warning
  '((t :inherit warning))
  "Face for overflow and warning status shown in source headers.")

(defconst helm-rgfd-buffer "*helm rgfd*"
  "Name of the helm buffer used by `helm-rgfd'.")

(defvar helm-rgfd--gc-cons-threshold (* 64 1024 1024)
  "`gc-cons-threshold' while parsing output and redisplaying, or nil.
Parsing a burst of output and re-rendering the helm buffer
allocate a few megabytes; collecting garbage once afterwards is
cheaper than several times in the middle.")

(defvar helm-rgfd--sort-write-chunk (* 8 1024 1024)
  "Bytes written per tick when feeding large buffers to external sort.")

(defvar helm-rgfd--scan-chunk (* 512 1024)
  "Maximum bytes scanned per tick when indexing a file-backed search.")

(defconst helm-rgfd--index-stride 1024
  "Number of records between consecutive file byte-offset index entries.")

(defvar helm-rgfd--narrow-max-count 5000
  "Maximum record count for synchronous in-Emacs narrowing.")

(defvar helm-rgfd--narrow-max-bytes (* 1024 1024)
  "Maximum buffer size in bytes for synchronous in-Emacs narrowing.")

;;;; Tools
;;
;; A tool describes one external search program and how its results
;; are shown.  Each tool becomes one helm source.  Only rg and fd
;; exist now; another tool only needs a `helm-rgfd--tool' entry in
;; `helm-rgfd--tools' (and a name in `helm-rgfd-tools').

(cl-defstruct (helm-rgfd--tool
               (:constructor helm-rgfd--tool-create)
               (:copier nil))
  "An external search program shown as one helm source."
  name            ; symbol
  title           ; source name
  program         ; function () -> program file name or nil
  args            ; function (PATTERN HIDDEN PROGRAM) -> argument list
  separator       ; single-char record separator string ("\n" or "\0")
  parse           ; function (RECORD ROOT PATTERN) -> candidate or nil
  narrow          ; function (OLD-BUF ROOT NEW-PATTERN) -> (NEW-BUF . N) or `fail'
  sort-args       ; argument list for GNU sort
  extra-args      ; symbol of the variable holding user arguments
  ok-codes        ; exit codes meaning success
  actions         ; helm actions
  other-window    ; action for `helm-rgfd-run-other-window'
  persistent)     ; function (SESSION CANDIDATE)

(defvar helm-rgfd--tools nil
  "Alist of (NAME . `helm-rgfd--tool') of the known tools.")

(defun helm-rgfd--tool (name)
  "Return the tool named NAME."
  (or (alist-get name helm-rgfd--tools)
      (error "Unknown helm-rgfd tool: %S" name)))

;;;; Data

(cl-defstruct (helm-rgfd--search
               (:constructor helm-rgfd--search-create)
               (:copier nil))
  "One run of a tool for one pattern."
  tool                 ; tool name
  pattern
  (match-style 'any-order)
  process
  stderr-process
  buffer               ; hidden unibyte buffer (fallback when file is nil)
  file                 ; temp file collecting raw/sorted output
  (file-pos 0)         ; 0-based byte offset scanned so far in file
  (file-end 0)         ; 0-based byte offset right after the count-th sep
  (index nil)          ; vector of 0-based byte offsets at stride multiples
  (index-len 0)        ; number of valid entries in index
  (scan-timer nil)     ; timer for chunked post-exit file scanning
  (last-poll 0.0)      ; timestamp of last monitor poll for this search
  (count 0)            ; number of complete records
  (counted-pos 1)      ; buffer position up to which separators were scanned
  (counted-end 1)      ; exact buffer position right after the count-th sep
  (status 'running)    ; running, sorting, done, overflow, error or stopped
  (error nil)          ; text written to stderr
  (previous nil)       ; candidates shown until this search has some
  (displayed nil)      ; non-nil once some of its results were shown
  (narrowed nil)       ; non-nil if computed from a previous search
  (pcre2-fallback nil) ; non-nil if retried with linear-time Rust pipeline
  (sorted nil)         ; non-nil once buffer is in deterministic order
  (page-offset 0)      ; 0-based index of first displayed candidate
  (page-cache-offset nil)
  (page-cache-size nil)
  (page-cache-count 0)
  (page-cache-sorted nil)
  (page-cache-cands nil)
  (cursor-idx 0)       ; cached 0-based record index in buffer
  (cursor-pos 1)       ; cached buffer position for cursor-idx
  sort-process
  sort-stderr-process
  sort-buffer
  sort-file
  sort-timer
  start-time
  first-time
  end-time)

(cl-defstruct (helm-rgfd--session
               (:constructor helm-rgfd--session-create)
               (:copier nil))
  "State shared by the sources of one `helm-rgfd' session."
  root
  hidden
  (match-style 'any-order)
  (tools nil)          ; names of the tools of this session, in order
  (programs nil)       ; alist (NAME . PROGRAM)
  (pattern nil)        ; pattern of the current searches
  (searches nil)       ; alist (NAME . `helm-rgfd--search')
  (timer nil)          ; pending refresh timer
  (timer-time nil)     ; when it fires
  (monitor-timer nil)  ; periodic poll timer while processes stream
  (monitor-fast nil)   ; non-nil while monitor runs at fast first-result rate
  (dirty nil)          ; new results not displayed yet
  (last-refresh nil)
  (refreshed-pattern nil)
  (previews nil)       ; buffers opened by the persistent action
  (rendered nil)       ; alist (NAME . candidates last rendered)
  (active t))

(defun helm-rgfd--search-of (session name)
  "Return the current search of the tool NAME in SESSION."
  (alist-get name (helm-rgfd--session-searches session)))

(defun helm-rgfd--all-searches (session)
  "Return the current searches of SESSION."
  (delq nil (mapcar #'cdr (helm-rgfd--session-searches session))))

(defun helm-rgfd--program (session name)
  "Return the program of the tool NAME in SESSION."
  (alist-get name (helm-rgfd--session-programs session)))

(defun helm-rgfd--search-busy-p (search)
  "Return non-nil if SEARCH is still collecting or sorting."
  (and search
       (memq (helm-rgfd--search-status search) '(running sorting))))

(defmacro helm-rgfd--with-gc-headroom (&rest body)
  "Run BODY with GC thresholds raised to `helm-rgfd--gc-cons-threshold'."
  (declare (indent 0) (debug t))
  `(let ((gc-cons-threshold (if helm-rgfd--gc-cons-threshold
                                (max gc-cons-threshold
                                     helm-rgfd--gc-cons-threshold)
                              gc-cons-threshold))
         (gc-cons-percentage (if helm-rgfd--gc-cons-threshold
                                 (max gc-cons-percentage 0.5)
                               gc-cons-percentage)))
     ,@body))

(defun helm-rgfd--make-buffer (name)
  "Create a hidden unibyte buffer for tool NAME."
  (let ((buf (generate-new-buffer (format " *helm-rgfd-%s*" name))))
    (with-current-buffer buf
      (setq buffer-undo-list t)
      (set-buffer-multibyte nil))
    buf))

(defun helm-rgfd--invalidate-cache (search)
  "Invalidate the cached page and cursor of SEARCH."
  (setf (helm-rgfd--search-page-cache-cands search) nil
        (helm-rgfd--search-page-cache-offset search) nil
        (helm-rgfd--search-page-cache-size search) nil
        (helm-rgfd--search-page-cache-count search) 0
        (helm-rgfd--search-cursor-idx search) 0
        (helm-rgfd--search-cursor-pos search) 1))

;;;; Root and programs

(defun helm-rgfd--root (&optional directory)
  "Return the directory to search from, as a directory name.
That is the root of the project containing DIRECTORY (default
`default-directory') when `helm-rgfd-use-project' is non-nil and
there is one, else DIRECTORY itself."
  (let* ((dir (expand-file-name (or directory default-directory)))
         (project (and helm-rgfd-use-project
                       (let ((default-directory dir))
                         (project-current nil dir)))))
    (file-name-as-directory
     (expand-file-name (if project (project-root project) dir)))))

(defun helm-rgfd--rg-program ()
  "Return the rg program to run, or nil if it is not installed."
  (and helm-rgfd-rg-executable
       (executable-find helm-rgfd-rg-executable)))

(defun helm-rgfd--fd-program ()
  "Return the fd program to run, or nil if it is not installed."
  (if helm-rgfd-fd-executable
      (executable-find helm-rgfd-fd-executable)
    (or (executable-find "fdfind")
        (executable-find "fd"))))

(defvar helm-rgfd--fd-buffer-time-support (make-hash-table :test 'equal)
  "Cache: fd program -> whether it accepts --max-buffer-time.")

(defun helm-rgfd--fd-supports-buffer-time-p (program)
  "Return non-nil if fd PROGRAM accepts --max-buffer-time.
fd normally holds back its first results for up to 100 ms to sort
them; --max-buffer-time=0 streams them at once.  The option is not
documented, so check it once per program."
  (let ((cached (gethash program helm-rgfd--fd-buffer-time-support 'unknown)))
    (if (not (eq cached 'unknown))
        cached
      (puthash program
               (ignore-errors
                 (eq 0 (call-process program nil nil nil
                                     "--max-buffer-time=0" "--version")))
               helm-rgfd--fd-buffer-time-support))))

(defvar helm-rgfd--sh-support 'unknown
  "Cached path to POSIX sh for file-backed process output, or nil.")

(defun helm-rgfd--sh-program ()
  "Return the path to POSIX sh, or nil if unavailable."
  (if (not (eq helm-rgfd--sh-support 'unknown))
      helm-rgfd--sh-support
    (setq helm-rgfd--sh-support (executable-find "sh"))))

(defvar helm-rgfd--sort-support 'unknown
  "Cached path to GNU sort supporting -s -t \\0 -k1,1 and -z, or nil.")

(defun helm-rgfd--sort-program ()
  "Return the path to a compatible GNU sort executable, or nil."
  (if (not (eq helm-rgfd--sort-support 'unknown))
      helm-rgfd--sort-support
    (setq helm-rgfd--sort-support
          (let ((prog (executable-find "sort"))
                (process-environment (cons "LC_ALL=C" process-environment)))
            (and prog
                 (ignore-errors
                   (eq 0 (call-process prog "/dev/null" nil nil
                                       "-s" "-t" "\\0" "-k1,1" "-z")))
                 prog)))))

(defvar helm-rgfd--rg-pcre2-support (make-hash-table :test 'equal)
  "Cache: rg program -> whether it was built with PCRE2 support.")

(defun helm-rgfd--rg-supports-pcre2-p (program)
  "Return non-nil if rg PROGRAM supports --pcre2."
  (let ((cached (gethash program helm-rgfd--rg-pcre2-support 'unknown)))
    (if (not (eq cached 'unknown))
        cached
      (puthash program
               (ignore-errors
                 (eq 0 (call-process program nil nil nil "--pcre2-version")))
               helm-rgfd--rg-pcre2-support))))

(defun helm-rgfd--parse-pattern (pattern)
  "Split PATTERN into (POSITIVE . NEGATIVE) term lists.
Unescaped ASCII spaces and tabs separate terms.  `\\ ' inserts a
literal space, `\\!' at the start of a term inserts a literal bang,
and `\\\\' preserves an escaped backslash.  A term starting with
unescaped `!' is negated; a bare `!' is ignored."
  (let ((i 0)
        (len (length pattern))
        (pos nil)
        (neg nil)
        (chars nil)
        (in-tok nil)
        (negated nil))
    (cl-flet ((flush ()
                (when in-tok
                  (let ((tok (concat (nreverse chars))))
                    (cond
                     (negated
                      (unless (string-empty-p tok)
                        (push tok neg)))
                     ((not (string-empty-p tok))
                      (push tok pos))))
                  (setq chars nil in-tok nil negated nil))))
      (while (< i len)
        (let ((ch (aref pattern i)))
          (cond
           ((or (eq ch ?\s) (eq ch ?\t))
            (flush)
            (setq i (1+ i)))
           ((and (not in-tok) (eq ch ?!))
            (setq in-tok t negated t i (1+ i)))
           ((and (eq ch ?\\) (< (1+ i) len))
            (let ((next (aref pattern (1+ i))))
              (cond
               ((or (eq next ?\s) (eq next ?\t))
                (setq in-tok t)
                (push next chars)
                (setq i (+ i 2)))
               ((and (not in-tok) (eq next ?!))
                (setq in-tok t)
                (push ?! chars)
                (setq i (+ i 2)))
               ((eq next ?\\)
                (setq in-tok t)
                (push ?\\ chars)
                (push ?\\ chars)
                (setq i (+ i 2)))
               (t
                (setq in-tok t)
                (push ?\\ chars)
                (push next chars)
                (setq i (+ i 2))))))
           (t
            (setq in-tok t)
            (push ch chars)
            (setq i (1+ i))))))
      (flush))
    (cons (nreverse pos) (nreverse neg))))

(defun helm-rgfd--balanced-parens-p (term)
  "Return non-nil if unescaped parentheses and brackets in TERM are balanced."
  (let ((i 0) (len (length term)) (depth 0) (in-class nil) (class-start nil))
    (catch 'bad
      (while (< i len)
        (let ((ch (aref term i)))
          (cond
           ((and (eq ch ?\\) (< (1+ i) len))
            (setq i (+ i 2)))
           (in-class
            (when (and (eq ch ?\])
                       (not (= i class-start))
                       (not (and (= i (1+ class-start))
                                 (eq (aref term class-start) ?^))))
              (setq in-class nil))
            (setq i (1+ i)))
           ((eq ch ?\[)
            (setq in-class t class-start (1+ i) i (1+ i)))
           ((eq ch ?\()
            (setq depth (1+ depth) i (1+ i)))
           ((eq ch ?\))
            (setq depth (1- depth) i (1+ i))
            (when (< depth 0) (throw 'bad nil)))
           (t (setq i (1+ i))))))
      (and (not in-class) (= depth 0)))))

(defun helm-rgfd--pattern-long-enough-p (pattern)
  "Return non-nil if PATTERN has enough content to start searching."
  (if (<= helm-rgfd-min-input-length 0)
      t
    (let* ((parsed (helm-rgfd--parse-pattern pattern))
           (terms (append (car parsed) (cdr parsed))))
      (and terms
           (>= (cl-reduce #'+ terms :key #'length :initial-value 0)
               helm-rgfd-min-input-length)))))

(defun helm-rgfd--multi-term-p (parsed)
  "Return non-nil if PARSED (POS . NEG) requires multi-term matching."
  (or (> (length (car parsed)) 1)
      (not (null (cdr parsed)))))

(defun helm-rgfd--term-case-wrap (term)
  "Wrap TERM with PCRE2/Rust inline smart-case modifier."
  (let ((cs (let ((case-fold-search nil))
              (string-match-p "[[:upper:]]" term))))
    (concat (if cs "(?-i:" "(?i:") term ")")))

(defun helm-rgfd--sort-terms-selective (terms)
  "Return a copy of TERMS sorted longest-first for selectivity."
  (sort (copy-sequence terms) (lambda (a b) (> (length a) (length b)))))

(defun helm-rgfd--rg-multi-pcre2 (pos neg style)
  "Build a `^'-anchored PCRE2 pattern for POS, NEG and match STYLE."
  (let ((pos-part
         (cond
          ((null pos) "")
          ((eq style 'ordered)
           (concat "(?=.*?"
                   (mapconcat #'helm-rgfd--term-case-wrap pos ".*?")
                   ")"))
          (t
           (mapconcat (lambda (p)
                        (concat "(?=.*?" (helm-rgfd--term-case-wrap p) ")"))
                      (helm-rgfd--sort-terms-selective pos)
                      ""))))
        (neg-part
         (mapconcat (lambda (n)
                      (concat "(?!.*?" (helm-rgfd--term-case-wrap n) ")"))
                    neg "")))
    (concat "^" pos-part neg-part)))

(defun helm-rgfd--fd-multi-pcre2 (pos neg style full-path)
  "Build a PCRE2 `--null-data' filter pattern for fd POS, NEG and STYLE.
When FULL-PATH is non-nil, match against the whole path, else the basename."
  (let* ((wild (if full-path ".*?" "[^/]*?"))
         (prefix (if full-path "^(?s:" "^(?:(?s:.*)/)?"))
         (suffix (if full-path ")" "[^/]*$"))
         (pos-part
          (cond
           ((null pos) "")
           ((eq style 'ordered)
            (concat "(?=" wild
                    (mapconcat #'helm-rgfd--term-case-wrap pos wild)
                    ")"))
           (t
            (mapconcat (lambda (p)
                         (concat "(?=" wild (helm-rgfd--term-case-wrap p) ")"))
                       (helm-rgfd--sort-terms-selective pos)
                       ""))))
         (neg-part
          (mapconcat (lambda (n)
                       (concat "(?!" wild (helm-rgfd--term-case-wrap n) ")"))
                     neg "")))
    (concat prefix pos-part neg-part suffix)))

(defun helm-rgfd--all-ascii-p (terms)
  "Return non-nil if every string in TERMS contains only ASCII bytes."
  (cl-every (lambda (s) (string-match-p "\\`[\0-\177]*\\'" s)) terms))

(defun helm-rgfd--rg-multi-args (pos neg style hidden)
  "Return rg --pcre2 arguments for multi-term POS, NEG, STYLE and HIDDEN."
  (append
   '("--no-heading" "--line-number" "--column" "--null"
     "--line-buffered" "--pcre2" "--color=never")
   ;; When all terms are ASCII, disable PCRE2 UTF-8 validation so `.*?'
   ;; can advance across non-UTF-8 bytes (e.g. EUC-JP, Latin-1) on a line.
   (and (helm-rgfd--all-ascii-p (append pos neg))
        '("--no-pcre2-unicode"))
   (and helm-rgfd-max-columns
        (list (format "--max-columns=%d" helm-rgfd-max-columns)
              "--max-columns-preview"))
   (and hidden '("--hidden" "--no-ignore" "--glob=!.git"))
   helm-rgfd-rg-extra-args
   (list "-e" (helm-rgfd--rg-multi-pcre2 pos neg style) "--" ".")))

(defun helm-rgfd--rg-args (pattern hidden)
  "Return the rg arguments searching PATTERN.
HIDDEN non-nil means search hidden and ignored files too."
  (append
   '("--no-heading" "--line-number" "--column" "--null"
     ;; Write each match at once instead of in 8 KiB blocks.
     "--line-buffered"
     ;; Color only the matches, so they can be highlighted exactly.
     "--color=always" "--colors=path:none" "--colors=line:none"
     "--colors=column:none" "--colors=match:none"
     "--colors=match:style:bold"
     "--smart-case")
   (and helm-rgfd-max-columns
        (list (format "--max-columns=%d" helm-rgfd-max-columns)
              "--max-columns-preview"))
   (and hidden '("--hidden" "--no-ignore" "--glob=!.git"))
   helm-rgfd-rg-extra-args
   ;; An explicit path: without one rg reads stdin, which is a pipe here.
   (list "-e" pattern "--" ".")))

(defun helm-rgfd--fd-args (pattern hidden &optional program)
  "Return the fd arguments searching PATTERN.
HIDDEN non-nil means search hidden and ignored files too.  PROGRAM
is the fd program that will run, used to check optional features."
  (append
   '("--color=never" "--print0" "--full-path" "--type" "f" "--type" "l")
   (and program (helm-rgfd--fd-supports-buffer-time-p program)
        '("--max-buffer-time=0"))
   (and hidden '("--hidden" "--no-ignore" "--exclude" ".git"))
   helm-rgfd-fd-extra-args
   (list "--" pattern)))

;;;; Parsing

(defconst helm-rgfd--sgr-regexp "\e\\[\\([0-9;]*\\)m"
  "Regexp matching an ANSI SGR escape sequence.")

(defun helm-rgfd--strip-sgr (string)
  "Return STRING without ANSI SGR escape sequences."
  (if (string-search "\e" string)
      (replace-regexp-in-string helm-rgfd--sgr-regexp "" string t t)
    string))

(defun helm-rgfd--parse-sgr (string)
  "Remove ANSI SGR sequences from STRING and find the highlighted spans.
Return (TEXT . SPANS) where SPANS is a list of (START . END)
positions in TEXT that were rendered with any non-reset attribute."
  (if (not (string-search "\e" string))
      (list string)
    (let ((pos 0) (len 0) (parts nil) (spans nil) (start nil))
      (while (string-match helm-rgfd--sgr-regexp string pos)
        (let* ((mb (match-beginning 0))
               (reset (= (match-beginning 1) (match-end 1)))
               (seg (and (> mb pos) (substring string pos mb))))
          (unless reset
            ;; "0" is a reset too.
            (setq reset (and (= (- (match-end 1) (match-beginning 1)) 1)
                             (eq (aref string (match-beginning 1)) ?0))))
          (when seg
            (push seg parts)
            (setq len (+ len (length seg))))
          (if reset
              (when start
                (when (> len start) (push (cons start len) spans))
                (setq start nil))
            (unless start (setq start len)))
          (setq pos (match-end 0))))
      (when (< pos (length string))
        (let ((seg (substring string pos)))
          (push seg parts)
          (setq len (+ len (length seg)))))
      (when (and start (> len start))
        (push (cons start len) spans))
      (cons (apply #'concat (nreverse parts)) (nreverse spans)))))

(defun helm-rgfd--relative (file)
  "Return FILE without a leading \"./\"."
  (if (string-prefix-p "./" file) (substring file 2) file))

(defun helm-rgfd--rg-candidate (rel line col text spans root)
  "Return the candidate of a content match.
REL is the file name relative to ROOT, LINE and COL the line and
byte column of the match, TEXT the line and SPANS a list of
\(START . END) positions of matches in TEXT."
  (dolist (span spans)
    (let ((beg (car span))
          (end (min (cdr span) (length text))))
      (when (and (>= beg 0) (> end beg))
        (add-face-text-property beg end 'helm-rgfd-match nil text))))
  (cons (concat (propertize rel 'face 'helm-rgfd-file)
                ":"
                (propertize (number-to-string line)
                            'face 'helm-rgfd-line-number)
                ":" text)
        (list (concat root rel) line col)))

(defun helm-rgfd--term-spans (text terms)
  "Return a list of (START . END) spans matching literal TERMS in TEXT.
Each term uses smart-case; terms containing regexp operators other
than `.' are skipped because rg/fd regexps do not translate to
Emacs regexps."
  (let (spans)
    (dolist (term terms)
      (when (and (> (length term) 0)
                 (not (string-match-p "[][*+?^$(){}|\\]" term)))
        (let* ((case-fold-search
                (not (let ((case-fold-search nil))
                       (string-match-p "[[:upper:]]" term))))
               (re (regexp-quote term))
               (start 0))
          (while (and (< start (length text)) (string-match re text start))
            (let ((mb (match-beginning 0))
                  (me (match-end 0)))
              (when (> me mb)
                (push (cons mb me) spans))
              (setq start (max (1+ start) me)))))))
    (nreverse spans)))

(defun helm-rgfd--parse-rg (record root &optional pattern)
  "Parse one rg output RECORD for a search in ROOT.
RECORD is \"PATH\\0LINE:COLUMN:TEXT\", possibly with ANSI colors
around matches.  In multi-term mode (when ANSI colors are absent),
highlights positive terms from PATTERN on the visible page and
computes the first-match byte column.  Return a candidate
\(DISPLAY . (FILE LINE COLUMN)) with FILE absolute, or nil."
  (let ((nul (string-search "\0" record)))
    (when nul
      (let* ((rel (helm-rgfd--relative
                   (helm-rgfd--strip-sgr (substring record 0 nul))))
             (parsed (helm-rgfd--parse-sgr (substring record (1+ nul))))
             (rest (car parsed)))
        (when (string-match "\\`\\([0-9]+\\):\\([0-9]+\\):" rest)
          (let* ((line (string-to-number (match-string 1 rest)))
                 (col (string-to-number (match-string 2 rest)))
                 (offset (match-end 0))
                 (text (substring rest offset))
                 (spans (mapcar (lambda (s) (cons (- (car s) offset) (- (cdr s) offset)))
                                (cdr parsed))))
            (when (string-suffix-p "\r" text)
              (setq text (substring text 0 -1)))
            (when (and (null spans) pattern (not (string-empty-p pattern)))
              (let ((pp (helm-rgfd--parse-pattern pattern)))
                (when (and (helm-rgfd--multi-term-p pp) (car pp))
                  (setq spans (helm-rgfd--term-spans text (car pp)))
                  (when spans
                    (let ((first-beg (apply #'min (mapcar #'car spans))))
                      (setq col (1+ (length (encode-coding-string
                                             (substring text 0 first-beg)
                                             'utf-8-unix)))))))))
            (helm-rgfd--rg-candidate rel line col text spans root)))))))

(defun helm-rgfd--highlight-literal (string pattern)
  "Return a copy of STRING with occurrences of PATTERN highlighted.
PATTERN is split into positive terms; each term is matched
smart-case (literally when it has no regexp operators)."
  (let ((s (copy-sequence string))
        (pos (car (helm-rgfd--parse-pattern pattern))))
    (dolist (span (helm-rgfd--term-spans s pos))
      (add-face-text-property (car span) (cdr span) 'helm-rgfd-match nil s))
    s))

(defun helm-rgfd--parse-fd (record root pattern)
  "Parse one fd output RECORD (a file name) for a search in ROOT.
PATTERN terms are highlighted across the relative path.
Return a candidate (DISPLAY . FILE) with FILE absolute, or nil."
  (unless (string-empty-p record)
    (let* ((rel (helm-rgfd--relative record))
           ;; Keep helm single-line rendering intact if a filename has \n.
           (disp-rel (if (string-search "\n" rel)
                         (string-replace "\n" "\\n" rel)
                       rel))
           (dir (file-name-directory disp-rel))
           (disp (copy-sequence disp-rel)))
      (when dir
        (add-face-text-property 0 (length dir) 'helm-rgfd-directory t disp))
      (dolist (span (helm-rgfd--term-spans disp (car (helm-rgfd--parse-pattern pattern))))
        (add-face-text-property (car span) (cdr span) 'helm-rgfd-match nil disp))
      (cons disp (concat root rel)))))

(defun helm-rgfd--parse (search record root)
  "Parse RECORD of SEARCH run in ROOT into a candidate, or return nil."
  (funcall (helm-rgfd--tool-parse (helm-rgfd--tool (helm-rgfd--search-tool search)))
           record root (helm-rgfd--search-pattern search)))

;;;; Buffer indexing and lazy page extraction

(defun helm-rgfd--count-separators (sep start end)
  "Count occurrences of single-char string SEP between START and END."
  (if (<= end start)
      0
    (if (eq (aref sep 0) ?\n)
        (let ((n (count-lines start end)))
          (if (eq (char-before end) ?\n) n (1- n)))
      (let ((n 0))
        (goto-char start)
        (while (search-forward sep end t)
          (setq n (1+ n)))
        n))))

(defun helm-rgfd--goto-record (search target sep)
  "Move point in the current buffer of SEARCH to 0-based record TARGET.
SEP is the single-character record separator string.  Update the
cached cursor of SEARCH."
  (let* ((count (helm-rgfd--search-count search))
         (cidx (helm-rgfd--search-cursor-idx search))
         (cpos (helm-rgfd--search-cursor-pos search))
         (end-pos (helm-rgfd--search-counted-end search))
         (sep-char (aref sep 0))
         (end-valid (and (> end-pos (point-min))
                         (<= end-pos (point-max))
                         (eq (char-before end-pos) sep-char)))
         (d-bob target)
         (d-eob (if end-valid (- count target) most-positive-fixnum))
         (d-cur (if (and (<= 0 cidx count)
                         (<= (point-min) cpos (point-max)))
                    (abs (- target cidx))
                  most-positive-fixnum))
         (nl-p (eq sep-char ?\n)))
    (cond
     ((<= target 0)
      (goto-char (point-min)))
     ((>= target count)
      (goto-char (if end-valid end-pos (point-max))))
     ((and (<= d-bob d-eob) (<= d-bob d-cur))
      (goto-char (point-min))
      (if nl-p
          (forward-line target)
        (search-forward sep nil t target)))
     ((<= d-eob d-cur)
      (goto-char end-pos)
      (if nl-p
          (forward-line (- target count))
        (search-backward sep nil t (1+ (- count target)))
        (forward-char 1)))
     (t
      (goto-char cpos)
      (let ((delta (- target cidx)))
        (cond
         ((= delta 0) nil)
         ((> delta 0)
          (if nl-p
              (forward-line delta)
            (search-forward sep nil t delta)))
         (t
          (if nl-p
              (forward-line delta)
            (search-backward sep nil t (1+ (- delta)))
            (forward-char 1)))))))
    (setf (helm-rgfd--search-cursor-idx search) target
          (helm-rgfd--search-cursor-pos search) (point))))

(defun helm-rgfd--file-size (file)
  "Return the byte size of FILE, or nil if FILE does not exist."
  (and file
       (let ((attrs (file-attributes file)))
         (and attrs (file-attribute-size attrs)))))

(defun helm-rgfd--make-index ()
  "Return a fresh stride index vector with slot 0 set to byte offset 0."
  (make-vector 64 0))

(defun helm-rgfd--index-push (vec len val)
  "Store VAL at slot LEN of index vector VEC, growing if needed.
Return (NEW-VEC . (1+ LEN))."
  (when (>= len (length vec))
    (let ((new (make-vector (* 2 (length vec)) 0)))
      (dotimes (i len)
        (aset new i (aref vec i)))
      (setq vec new)))
  (aset vec len val)
  (cons vec (1+ len)))

(defun helm-rgfd--scan-file-chunk (file sep file-pos count file-end
                                        index index-len limit-bytes
                                        &optional file-size)
  "Scan up to LIMIT-BYTES of FILE from FILE-POS for separator SEP.
COUNT, FILE-END, INDEX and INDEX-LEN are the current scan state.
When FILE-SIZE is non-nil, reuse it instead of calling `file-attributes'.
Return (NEW-POS NEW-COUNT NEW-END NEW-INDEX NEW-INDEX-LEN)."
  (let* ((size (or file-size (helm-rgfd--file-size file) 0))
         (read-end (min size (+ file-pos limit-bytes)))
         (stride helm-rgfd--index-stride)
         (nl-p (eq (aref sep 0) ?\n)))
    (if (<= read-end file-pos)
        (list file-pos count file-end index index-len)
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file nil file-pos read-end)
        (goto-char (point-min))
        (let ((rem (- stride (% count stride)))
              (done nil))
          (while (and (not done) (not (eobp)))
            (if (if nl-p
                    (let ((p (point)))
                      (if (and (= 0 (forward-line rem))
                               (eq (char-before) ?\n))
                          t
                        (goto-char p)
                        nil))
                  (search-forward sep nil t rem))
                (let ((off (+ file-pos (- (point) 1))))
                  (setq count (+ count rem)
                        file-end off)
                  (let ((pushed (helm-rgfd--index-push index index-len off)))
                    (setq index (car pushed)
                          index-len (cdr pushed)))
                  (setq rem stride))
              (if nl-p
                  (let* ((p (point))
                         (pmax (point-max))
                         (n (helm-rgfd--count-separators sep p pmax)))
                    (when (> n 0)
                      (setq count (+ count n))
                      (if (eq (char-before pmax) ?\n)
                          (setq file-end (+ file-pos (- pmax 1)))
                        (goto-char pmax)
                        (when (search-backward "\n" p t)
                          (setq file-end (+ file-pos (point)))))))
                (let ((n 0))
                  (while (search-forward sep nil t)
                    (setq n (1+ n)))
                  (when (> n 0)
                    (setq count (+ count n)
                          file-end (+ file-pos (- (point) 1))))))
              (setq done t))))
        (list read-end count file-end index index-len)))))

(defun helm-rgfd--extract-records-file (search offset limit root)
  "Parse up to LIMIT records of file-backed SEARCH from OFFSET in ROOT."
  (let ((file (helm-rgfd--search-file search))
        (count (helm-rgfd--search-count search)))
    (when (and file (> count 0) (< offset count) (> limit 0)
               (file-exists-p file))
      (let* ((tool (helm-rgfd--tool (helm-rgfd--search-tool search)))
             (sep (helm-rgfd--tool-separator tool))
             (parse (helm-rgfd--tool-parse tool))
             (pattern (helm-rgfd--search-pattern search))
             (stride helm-rgfd--index-stride)
             (index (helm-rgfd--search-index search))
             (index-len (helm-rgfd--search-index-len search))
             (take (min limit (- count offset)))
             (chunk (/ offset stride))
             (byte-beg (if (< chunk index-len) (aref index chunk) 0))
             (end-chunk (1+ (/ (1- (+ offset take)) stride)))
             (byte-end (if (< end-chunk index-len)
                           (aref index end-chunk)
                         (helm-rgfd--search-file-end search)))
             (skip (% offset stride))
             (res nil))
        (when (> byte-end byte-beg)
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file nil byte-beg byte-end)
            (goto-char (point-min))
            (when (> skip 0)
              (search-forward sep nil t skip))
            (dotimes (_ take)
              (unless (eobp)
                (let* ((beg (point))
                       (found (search-forward sep nil t))
                       (end (if found (1- (point)) (point-max)))
                       (raw (buffer-substring-no-properties beg end))
                       (rec (decode-coding-string raw 'utf-8-unix))
                       (cand (funcall parse rec root pattern)))
                  (when cand
                    (push cand res)))))))
        (nreverse res)))))

(defun helm-rgfd--extract-records (search offset limit root)
  "Parse up to LIMIT records of SEARCH starting at OFFSET in ROOT.
Return a list of helm candidates."
  (if (helm-rgfd--search-file search)
      (helm-rgfd--extract-records-file search offset limit root)
    (let ((buf (helm-rgfd--search-buffer search))
          (count (helm-rgfd--search-count search)))
      (when (and (buffer-live-p buf) (> count 0) (< offset count) (> limit 0))
        (let* ((tool (helm-rgfd--tool (helm-rgfd--search-tool search)))
               (sep (helm-rgfd--tool-separator tool))
               (nl-p (eq (aref sep 0) ?\n))
               (parse (helm-rgfd--tool-parse tool))
               (pattern (helm-rgfd--search-pattern search))
               (take (min limit (- count offset)))
               (res nil))
          (with-current-buffer buf
            (helm-rgfd--goto-record search offset sep)
            (dotimes (_ take)
              (let ((beg (point))
                    end next)
                (if nl-p
                    (progn
                      (end-of-line)
                      (setq end (point))
                      (setq next (if (< end (point-max)) (1+ end) end)))
                  (if (search-forward sep nil t)
                      (setq end (1- (point))
                            next (point))
                    (setq end (point-max)
                          next (point-max))))
                (let* ((raw (buffer-substring-no-properties beg end))
                       (rec (decode-coding-string raw 'utf-8-unix))
                       (cand (funcall parse rec root pattern)))
                  (when cand
                    (push cand res)))
                (goto-char next))))
          (nreverse res))))))

(defun helm-rgfd--window-height ()
  "Return the body height of the helm window, or 30 if none."
  (let ((win (and (fboundp 'helm-window) (helm-window))))
    (if (window-live-p win) (window-body-height win) 30)))

(defun helm-rgfd--effective-page-size ()
  "Return the number of candidates to render per source page."
  (if (and (integerp helm-rgfd-page-size) (> helm-rgfd-page-size 0))
      helm-rgfd-page-size
    (max (* 2 (helm-rgfd--window-height)) 100)))

(defun helm-rgfd--search-page (search root &optional page-size)
  "Return the current page of candidates for SEARCH in ROOT.
Use PAGE-SIZE if given, else `helm-rgfd--effective-page-size'.
Uses a per-search cache so unchanged pages return the same list."
  (cond
   ((null search) nil)
   ((> (helm-rgfd--search-count search) 0)
    (let* ((count (helm-rgfd--search-count search))
           (size (or page-size (helm-rgfd--effective-page-size)))
           (max-off (max 0 (- count size)))
           (off (min (max 0 (helm-rgfd--search-page-offset search)) max-off))
           (sorted (helm-rgfd--search-sorted search)))
      (setf (helm-rgfd--search-page-offset search) off)
      (if (and (helm-rgfd--search-page-cache-cands search)
               (eql (helm-rgfd--search-page-cache-offset search) off)
               (eql (helm-rgfd--search-page-cache-size search) size)
               (eq (helm-rgfd--search-page-cache-sorted search) sorted)
               (or (= (helm-rgfd--search-page-cache-count search) size)
                   (= (helm-rgfd--search-page-cache-count search) (- count off))))
          (helm-rgfd--search-page-cache-cands search)
        (let ((cands (helm-rgfd--extract-records search off size root)))
          (setf (helm-rgfd--search-page-cache-offset search) off
                (helm-rgfd--search-page-cache-size search) size
                (helm-rgfd--search-page-cache-count search) (length cands)
                (helm-rgfd--search-page-cache-sorted search) sorted
                (helm-rgfd--search-page-cache-cands search) cands)
          cands))))
   ((eq (helm-rgfd--search-status search) 'running)
    (helm-rgfd--search-previous search))))

(defun helm-rgfd--search-all (search root)
  "Return all parsed candidates of SEARCH in ROOT (for small sets/tests)."
  (cond
   ((null search) nil)
   ((> (helm-rgfd--search-count search) 0)
    (helm-rgfd--extract-records search 0 (helm-rgfd--search-count search) root))
   ((eq (helm-rgfd--search-status search) 'running)
    (helm-rgfd--search-previous search))))

;;;; Narrowing

(defun helm-rgfd--literal-p (pattern)
  "Return non-nil if PATTERN means the same as a regexp and a string.
That is, it is printable ASCII without regexp operators, so rg,
fd and Emacs all match it as a plain string."
  (and (string-match-p "\\`[ -~]+\\'" pattern)
       (not (string-match-p "[][.*+?^$(){}|\\]" pattern))))

(defun helm-rgfd--smart-case-fold (pattern)
  "Return the `case-fold-search' value rg and fd use for PATTERN."
  (let ((case-fold-search nil))
    (not (string-match-p "[A-Z]" pattern))))

(defun helm-rgfd--literal-spans (text pattern)
  "Return the (START . END) spans of PATTERN in TEXT, smart case."
  (let ((case-fold-search (helm-rgfd--smart-case-fold pattern))
        (re (regexp-quote pattern))
        (start 0) spans)
    (while (and (<= start (length text)) (string-match re text start))
      (push (cons (match-beginning 0) (match-end 0)) spans)
      (setq start (match-end 0)))
    (nreverse spans)))

(defconst helm-rgfd--truncated-regexp
  "\\[\\.\\.\\. \\(?:omitted end of long line\\|[0-9]+ more match\\(?:es\\)?\\)]\\'"
  "Regexp matching the end of a line rg truncated (--max-columns-preview).")

(defun helm-rgfd--encode-sgr (text spans)
  "Insert bold ANSI SGR markers around SPANS in TEXT."
  (if (null spans)
      text
    (let ((pos 0) parts)
      (dolist (s spans)
        (when (> (car s) pos)
          (push (substring text pos (car s)) parts))
        (push "\e[1m" parts)
        (push (substring text (car s) (cdr s)) parts)
        (push "\e[0m" parts)
        (setq pos (cdr s)))
      (when (< pos (length text))
        (push (substring text pos) parts))
      (apply #'concat (nreverse parts)))))

(defun helm-rgfd--terms-match-text-p (text pos neg style)
  "Return non-nil if TEXT matches literal POS and NEG terms in STYLE."
  (and (cl-every (lambda (n) (null (helm-rgfd--literal-spans text n))) neg)
       (if (eq style 'ordered)
           (let ((idx 0) (ok t))
             (dolist (p pos)
               (when ok
                 (let ((case-fold-search (helm-rgfd--smart-case-fold p))
                       (re (regexp-quote p)))
                   (if (and (<= idx (length text)) (string-match re text idx))
                       (setq idx (match-end 0))
                     (setq ok nil)))))
             ok)
         (cl-every (lambda (p) (helm-rgfd--literal-spans text p)) pos))))

(defun helm-rgfd--narrow-rg-buffer (old-buf _root pattern &optional style)
  "Narrow rg records in OLD-BUF to those also matching PATTERN in STYLE.
Return (NEW-BUF . COUNT) or `fail' if narrowing cannot be exact."
  (let* ((parsed (helm-rgfd--parse-pattern pattern))
         (pos (car parsed))
         (neg (cdr parsed))
         (multi (helm-rgfd--multi-term-p parsed))
         (style (or style 'any-order))
         (new-buf (helm-rgfd--make-buffer 'rg))
         (count 0)
         (ok nil))
    (unwind-protect
        (let ((res
               (catch 'fail
                 (with-current-buffer old-buf
                   (goto-char (point-min))
                   (while (not (eobp))
                     (let* ((beg (point))
                            (end (line-end-position))
                            (raw (buffer-substring-no-properties beg end))
                            (rec (decode-coding-string raw 'utf-8-unix))
                            (nul (string-search "\0" rec)))
                       (forward-line 1)
                       (unless nul (throw 'fail 'fail))
                       (let* ((rel (helm-rgfd--strip-sgr (substring rec 0 nul)))
                              (rest (helm-rgfd--strip-sgr (substring rec (1+ nul)))))
                         (unless (string-match "\\`\\([0-9]+\\):\\([0-9]+\\):" rest)
                           (throw 'fail 'fail))
                         (let* ((line (match-string 1 rest))
                                (text (substring rest (match-end 0)))
                                (text (if (string-suffix-p "\r" text)
                                          (substring text 0 -1)
                                        text)))
                           (when (string-match-p helm-rgfd--truncated-regexp text)
                             (throw 'fail 'fail))
                           (when (helm-rgfd--terms-match-text-p text pos neg style)
                             (let* ((spans (if multi
                                               nil
                                             (helm-rgfd--literal-spans text (car pos))))
                                    (first-beg (cond
                                                (spans (caar spans))
                                                (pos (let ((all (helm-rgfd--term-spans text pos)))
                                                       (and all (apply #'min (mapcar #'car all)))))))
                                    (col (if first-beg
                                             (1+ (length
                                                  (encode-coding-string
                                                   (substring text 0 first-beg)
                                                   'utf-8-unix)))
                                           1))
                                    (out (encode-coding-string
                                          (concat rel "\0" line ":"
                                                  (number-to-string col) ":"
                                                  (if multi
                                                      text
                                                    (helm-rgfd--encode-sgr text spans))
                                                  "\n")
                                          'utf-8-unix)))
                               (with-current-buffer new-buf
                                 (goto-char (point-max))
                                 (insert out))
                               (setq count (1+ count)))))))))
                 (cons new-buf count))))
          (if (eq res 'fail)
              'fail
            (setq ok t)
            res))
      (unless ok
        (when (buffer-live-p new-buf)
          (kill-buffer new-buf))))))

(defun helm-rgfd--narrow-fd-buffer (old-buf _root pattern &optional style)
  "Narrow fd records in OLD-BUF to those whose relative path matches PATTERN.
STYLE is `any-order' or `ordered'.  Return (NEW-BUF . COUNT) or `fail'."
  (let* ((parsed (helm-rgfd--parse-pattern pattern))
         (pos (car parsed))
         (neg (cdr parsed))
         (style (or style 'any-order))
         (new-buf (helm-rgfd--make-buffer 'fd))
         (count 0)
         (ok nil))
    (unwind-protect
        (let ((res
               (catch 'fail
                 (with-current-buffer old-buf
                   (goto-char (point-min))
                   (while (not (eobp))
                     (let* ((beg (point))
                            (found (search-forward "\0" nil t))
                            (end (if found (1- (point)) (point-max)))
                            (raw (buffer-substring-no-properties beg end))
                            (rec (decode-coding-string raw 'utf-8-unix)))
                       (unless found (goto-char (point-max)))
                       (unless (string-empty-p rec)
                         (let ((rel (helm-rgfd--relative rec)))
                           (when (helm-rgfd--terms-match-text-p rel pos neg style)
                             (with-current-buffer new-buf
                               (goto-char (point-max))
                               (insert raw "\0"))
                             (setq count (1+ count))))))))
                 (cons new-buf count))))
          (if (eq res 'fail)
              'fail
            (setq ok t)
            res))
      (unless ok
        (when (buffer-live-p new-buf)
          (kill-buffer new-buf))))))

(defun helm-rgfd--search-data-size (search)
  "Return the raw output byte size of SEARCH, or nil if data is gone."
  (let ((file (helm-rgfd--search-file search))
        (buf (helm-rgfd--search-buffer search)))
    (cond
     (file (helm-rgfd--file-size file))
     ((buffer-live-p buf) (buffer-size buf)))))

(defun helm-rgfd--narrowable-p (search pattern &optional style)
  "Return non-nil if PATTERN in STYLE can be narrowed from SEARCH's data."
  (let* ((size (and search (helm-rgfd--search-data-size search)))
         (old-parsed (and search (helm-rgfd--parse-pattern
                                  (helm-rgfd--search-pattern search))))
         (new-parsed (helm-rgfd--parse-pattern pattern))
         (old-pos (car old-parsed))
         (old-neg (cdr old-parsed))
         (new-pos (car new-parsed))
         (new-neg (cdr new-parsed))
         (eff-style (or style (and search (helm-rgfd--search-match-style search))
                        'any-order)))
    (and helm-rgfd-narrow
         search
         (eq (helm-rgfd--search-status search) 'done)
         (eq (helm-rgfd--search-match-style search) eff-style)
         size
         (<= (helm-rgfd--search-count search) helm-rgfd--narrow-max-count)
         (<= size helm-rgfd--narrow-max-bytes)
         (null (symbol-value (helm-rgfd--tool-extra-args
                              (helm-rgfd--tool (helm-rgfd--search-tool search)))))
         ;; A ripgrep configuration file may change what matches.
         (not (and (eq (helm-rgfd--search-tool search) 'rg)
                   (getenv "RIPGREP_CONFIG_PATH")))
         (or new-pos new-neg)
         (cl-every #'helm-rgfd--literal-p (append old-pos old-neg new-pos new-neg))
         ;; Every old negative term must still be negated (exact match).
         (cl-every (lambda (n) (member n new-neg)) old-neg)
         ;; Every old positive term must be refined by a new positive term.
         (if (eq eff-style 'ordered)
             ;; In ordered mode, every old positive term must match in order.
             (let ((rem new-pos) (ok t))
               (dolist (op old-pos)
                 (let ((found nil))
                   (while (and rem (not found))
                     (when (string-search op (car rem))
                       (setq found t))
                     (setq rem (cdr rem)))
                   (unless found (setq ok nil))))
               ok)
           (cl-every (lambda (op)
                       (cl-some (lambda (np) (string-search op np)) new-pos))
                     old-pos)))))

(defun helm-rgfd--narrow-search (session search pattern)
  "Return a finished search for PATTERN computed from SEARCH, or nil.
SESSION is the session of SEARCH."
  (let* ((name (helm-rgfd--search-tool search))
         (narrow-fn (helm-rgfd--tool-narrow (helm-rgfd--tool name)))
         (root (helm-rgfd--session-root session))
         (style (helm-rgfd--session-match-style session))
         (old-file (helm-rgfd--search-file search))
         (res (if old-file
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally old-file)
                    (funcall narrow-fn (current-buffer) root pattern style))
                (funcall narrow-fn (helm-rgfd--search-buffer search)
                         root pattern style))))
    (unless (eq res 'fail)
      (let ((now (float-time))
            (buf (car res))
            (cnt (cdr res)))
        (if old-file
            (let ((new-file (make-temp-file "helm-rgfd-out-"))
                  (sep (helm-rgfd--tool-separator (helm-rgfd--tool name))))
              (unwind-protect
                  (with-current-buffer buf
                    (let ((coding-system-for-write 'binary))
                      (write-region (point-min) (point-max) new-file nil 'silent)))
                (when (buffer-live-p buf) (kill-buffer buf)))
              (let* ((scan (helm-rgfd--scan-file-chunk
                            new-file sep 0 0 0 (helm-rgfd--make-index) 1
                            (max 1 (or (helm-rgfd--file-size new-file) 0)))))
                (helm-rgfd--search-create
                 :tool name :pattern pattern
                 :match-style (helm-rgfd--session-match-style session)
                 :status 'done :narrowed t
                 :sorted (helm-rgfd--search-sorted search)
                 :file new-file
                 :file-pos (nth 0 scan) :count (nth 1 scan)
                 :file-end (nth 2 scan) :index (nth 3 scan)
                 :index-len (nth 4 scan)
                 :start-time now :first-time (and (> cnt 0) now) :end-time now)))
          (let ((maxp (with-current-buffer buf (point-max))))
            (helm-rgfd--search-create
             :tool name :pattern pattern
             :match-style (helm-rgfd--session-match-style session)
             :status 'done :narrowed t
             :sorted (helm-rgfd--search-sorted search)
             :buffer buf :count cnt :counted-pos maxp :counted-end maxp
             :start-time now :first-time (and (> cnt 0) now) :end-time now)))))))

;;;; Sorting (asynchronous external GNU sort)

(defun helm-rgfd--cleanup-sort (search)
  "Cancel any pending sort timer, process, temp file and buffer of SEARCH."
  (when (timerp (helm-rgfd--search-sort-timer search))
    (cancel-timer (helm-rgfd--search-sort-timer search)))
  (setf (helm-rgfd--search-sort-timer search) nil)
  (let ((proc (helm-rgfd--search-sort-process search))
        (err (helm-rgfd--search-sort-stderr-process search)))
    (when (processp proc)
      (set-process-filter proc #'ignore)
      (set-process-sentinel proc #'ignore)
      (delete-process proc))
    (when (processp err)
      (set-process-filter err #'ignore)
      (delete-process err)))
  (setf (helm-rgfd--search-sort-process search) nil
        (helm-rgfd--search-sort-stderr-process search) nil)
  (let ((sbuf (helm-rgfd--search-sort-buffer search)))
    (when (buffer-live-p sbuf)
      (kill-buffer sbuf)))
  (setf (helm-rgfd--search-sort-buffer search) nil)
  (let ((file (helm-rgfd--search-sort-file search)))
    (when (and file (file-exists-p file))
      (ignore-errors (delete-file file))))
  (setf (helm-rgfd--search-sort-file search) nil))

(defun helm-rgfd--finish-sort (session search)
  "Complete sorting of SEARCH in SESSION and schedule a refresh."
  (helm-rgfd--invalidate-cache search)
  (setf (helm-rgfd--search-status search) 'done
        (helm-rgfd--search-end-time search) (float-time))
  (setf (helm-rgfd--session-dirty session) t)
  (helm-rgfd--schedule-refresh session))

(defun helm-rgfd--spawn-sort (session search)
  "Spawn the external sort process for SEARCH in SESSION."
  (let* ((name (helm-rgfd--search-tool search))
         (tool (helm-rgfd--tool name))
         (prog (helm-rgfd--sort-program))
         (file (helm-rgfd--search-sort-file search))
         (sbuf (helm-rgfd--make-buffer (format "%s-sort" name)))
         (process-environment (cons "LC_ALL=C" process-environment))
         (process-adaptive-read-buffering nil))
    (setf (helm-rgfd--search-sort-buffer search) sbuf)
    (condition-case nil
        (let* ((stderr (make-pipe-process
                        :name (format "helm-rgfd-%s-sort-stderr" name)
                        :buffer nil :noquery t
                        :filter #'ignore :sentinel #'ignore))
               (proc (progn
                       (setf (helm-rgfd--search-sort-stderr-process search) stderr)
                       (make-process
                        :name (format "helm-rgfd-%s-sort" name)
                        :buffer sbuf
                        :command (append (list prog)
                                         (helm-rgfd--tool-sort-args tool)
                                         (list file))
                        :connection-type 'pipe
                        :noquery t
                        :coding 'binary
                        :stderr stderr
                        :sentinel
                        (lambda (p _event)
                          (when (and (eq p (helm-rgfd--search-sort-process search))
                                     (not (process-live-p p)))
                            (let ((ok (and (eq (process-status p) 'exit)
                                           (= (process-exit-status p) 0)))
                                  (out (helm-rgfd--search-sort-buffer search))
                                  (old (helm-rgfd--search-buffer search))
                                  (tmp (helm-rgfd--search-sort-file search))
                                  (serr (helm-rgfd--search-sort-stderr-process search)))
                              (setf (helm-rgfd--search-sort-process search) nil
                                    (helm-rgfd--search-sort-stderr-process search) nil
                                    (helm-rgfd--search-sort-file search) nil)
                              (when (processp serr)
                                (set-process-filter serr #'ignore)
                                (delete-process serr))
                              (when (and tmp (file-exists-p tmp))
                                (ignore-errors (delete-file tmp)))
                              (if (and (eq (helm-rgfd--search-status search) 'sorting)
                                       ok (buffer-live-p out) (buffer-live-p old)
                                       (= (buffer-size out) (buffer-size old)))
                                  (let ((maxp (with-current-buffer out (point-max))))
                                    (setf (helm-rgfd--search-buffer search) out
                                          (helm-rgfd--search-sort-buffer search) nil
                                          (helm-rgfd--search-counted-pos search) maxp
                                          (helm-rgfd--search-counted-end search) maxp
                                          (helm-rgfd--search-sorted search) t)
                                    (kill-buffer old)
                                    (helm-rgfd--finish-sort session search))
                                (when (buffer-live-p out)
                                  (kill-buffer out))
                                (setf (helm-rgfd--search-sort-buffer search) nil)
                                (when (eq (helm-rgfd--search-status search) 'sorting)
                                  (helm-rgfd--finish-sort session search))))))))))
          (setf (helm-rgfd--search-sort-process search) proc))
      (error
       (helm-rgfd--cleanup-sort search)
       (when (eq (helm-rgfd--search-status search) 'sorting)
         (helm-rgfd--finish-sort session search))))))

(defun helm-rgfd--write-sort-chunk (session search pos)
  "Write one chunk of SEARCH's buffer in SESSION starting at POS.
Yields via a zero-delay timer between chunks so large buffers
never block Emacs input."
  (setf (helm-rgfd--search-sort-timer search) nil)
  (when (and (eq (helm-rgfd--search-status search) 'sorting)
             (buffer-live-p (helm-rgfd--search-buffer search))
             (helm-rgfd--search-sort-file search))
    (let* ((buf (helm-rgfd--search-buffer search))
           (file (helm-rgfd--search-sort-file search))
           (maxp (with-current-buffer buf (point-max)))
           (end (min maxp (+ pos helm-rgfd--sort-write-chunk))))
      (condition-case nil
          (progn
            (with-current-buffer buf
              (let ((coding-system-for-write 'binary))
                (write-region pos end file (> pos (point-min)) 'silent)))
            (if (< end maxp)
                (setf (helm-rgfd--search-sort-timer search)
                      (run-at-time 0 nil #'helm-rgfd--write-sort-chunk
                                   session search end))
              (helm-rgfd--spawn-sort session search)))
        (error
         (helm-rgfd--cleanup-sort search)
         (helm-rgfd--finish-sort session search))))))

(defun helm-rgfd--index-sorted-file (session search sort-file total-size
                                             pos count end index index-len)
  "Index SORT-FILE of SEARCH in SESSION in yielding chunks.
TOTAL-SIZE is the expected byte size; POS, COUNT, END, INDEX and
INDEX-LEN track progress.  When finished, swaps SORT-FILE in."
  (setf (helm-rgfd--search-sort-timer search) nil)
  (when (and (eq (helm-rgfd--search-status search) 'sorting)
             (equal sort-file (helm-rgfd--search-sort-file search)))
    (if (not (file-exists-p sort-file))
        (progn
          (setf (helm-rgfd--search-sort-file search) nil)
          (helm-rgfd--finish-sort session search))
      (let* ((sep (helm-rgfd--tool-separator
                   (helm-rgfd--tool (helm-rgfd--search-tool search))))
             (scan (helm-rgfd--scan-file-chunk
                    sort-file sep pos count end index index-len
                    helm-rgfd--scan-chunk))
             (npos (nth 0 scan))
             (ncnt (nth 1 scan))
             (nend (nth 2 scan))
             (nidx (nth 3 scan))
             (nlen (nth 4 scan)))
        (if (and (> npos pos) (< npos total-size))
            (setf (helm-rgfd--search-sort-timer search)
                  (run-at-time 0.001 nil #'helm-rgfd--index-sorted-file
                               session search sort-file total-size
                               npos ncnt nend nidx nlen))
          (let ((old (helm-rgfd--search-file search)))
            (if (and (= ncnt (helm-rgfd--search-count search))
                     (= npos total-size))
                (progn
                  (setf (helm-rgfd--search-file search) sort-file
                        (helm-rgfd--search-sort-file search) nil
                        (helm-rgfd--search-file-pos search) npos
                        (helm-rgfd--search-file-end search) nend
                        (helm-rgfd--search-index search) nidx
                        (helm-rgfd--search-index-len search) nlen
                        (helm-rgfd--search-sorted search) t)
                  (when (and old (file-exists-p old))
                    (ignore-errors (delete-file old)))
                  (helm-rgfd--finish-sort session search))
              (when (file-exists-p sort-file)
                (ignore-errors (delete-file sort-file)))
              (setf (helm-rgfd--search-sort-file search) nil)
              (helm-rgfd--finish-sort session search))))))))

(defun helm-rgfd--spawn-sort-file (session search)
  "Spawn external sort for SEARCH in SESSION directly into a sorted file."
  (let* ((name (helm-rgfd--search-tool search))
         (tool (helm-rgfd--tool name))
         (prog (helm-rgfd--sort-program))
         (in-file (helm-rgfd--search-file search))
         (out-file (helm-rgfd--search-sort-file search))
         (process-environment (cons "LC_ALL=C" process-environment)))
    (condition-case nil
        (let* ((stderr (make-pipe-process
                        :name (format "helm-rgfd-%s-sort-stderr" name)
                        :buffer nil :noquery t
                        :filter #'ignore :sentinel #'ignore))
               (proc (progn
                       (setf (helm-rgfd--search-sort-stderr-process search) stderr)
                       (make-process
                        :name (format "helm-rgfd-%s-sort" name)
                        :buffer nil
                        :command (append (list prog)
                                         (helm-rgfd--tool-sort-args tool)
                                         (list "-o" out-file in-file))
                        :connection-type 'pipe
                        :noquery t
                        :filter #'ignore
                        :stderr stderr
                        :sentinel
                        (lambda (p _event)
                          (when (and (eq p (helm-rgfd--search-sort-process search))
                                     (not (process-live-p p)))
                            (let ((ok (and (eq (process-status p) 'exit)
                                           (= (process-exit-status p) 0)))
                                  (serr (helm-rgfd--search-sort-stderr-process search))
                                  (old-size (helm-rgfd--file-size in-file))
                                  (new-size (helm-rgfd--file-size out-file)))
                              (setf (helm-rgfd--search-sort-process search) nil
                                    (helm-rgfd--search-sort-stderr-process search) nil)
                              (when (processp serr)
                                (set-process-filter serr #'ignore)
                                (delete-process serr))
                              (if (and (eq (helm-rgfd--search-status search) 'sorting)
                                       ok old-size new-size (= new-size old-size))
                                  (helm-rgfd--index-sorted-file
                                   session search out-file new-size
                                   0 0 0 (helm-rgfd--make-index) 1)
                                (when (and out-file (file-exists-p out-file))
                                  (ignore-errors (delete-file out-file)))
                                (setf (helm-rgfd--search-sort-file search) nil)
                                (when (eq (helm-rgfd--search-status search) 'sorting)
                                  (helm-rgfd--finish-sort session search))))))))))
          (setf (helm-rgfd--search-sort-process search) proc))
      (error
       (helm-rgfd--cleanup-sort search)
       (when (eq (helm-rgfd--search-status search) 'sorting)
         (helm-rgfd--finish-sort session search))))))

(defun helm-rgfd--start-sort (session search)
  "Start asynchronous deterministic sorting of SEARCH in SESSION.
If sorting is unnecessary or unavailable, finish SEARCH directly."
  (let ((count (helm-rgfd--search-count search))
        (file (helm-rgfd--search-file search))
        (buf (helm-rgfd--search-buffer search))
        (prog (helm-rgfd--sort-program)))
    (cond
     ((<= count 1)
      (setf (helm-rgfd--search-sorted search) t)
      (helm-rgfd--finish-sort session search))
     ((and prog file (file-exists-p file))
      (setf (helm-rgfd--search-status search) 'sorting)
      (helm-rgfd--schedule-refresh session)
      (condition-case nil
          (let ((tmp (make-temp-file "helm-rgfd-sorted-")))
            (setf (helm-rgfd--search-sort-file search) tmp)
            (helm-rgfd--spawn-sort-file session search))
        (error
         (helm-rgfd--cleanup-sort search)
         (helm-rgfd--finish-sort session search))))
     ((and prog (buffer-live-p buf))
      (setf (helm-rgfd--search-status search) 'sorting)
      (helm-rgfd--schedule-refresh session)
      (condition-case nil
          (let ((tmp (make-temp-file "helm-rgfd-sort-")))
            (setf (helm-rgfd--search-sort-file search) tmp)
            (helm-rgfd--write-sort-chunk session search
                                         (with-current-buffer buf (point-min))))
        (error
         (helm-rgfd--cleanup-sort search)
         (helm-rgfd--finish-sort session search))))
     (t
      (helm-rgfd--finish-sort session search)))))

;;;; Processes

(defun helm-rgfd--stop-search (search &optional status kill-buffer)
  "Stop the processes of SEARCH.
If SEARCH is still running or sorting, set its status to STATUS
\(default `stopped').  When KILL-BUFFER is non-nil, also free
SEARCH's data buffer and output file."
  (when search
    (when (helm-rgfd--search-busy-p search)
      (setf (helm-rgfd--search-status search) (or status 'stopped)))
    (when (timerp (helm-rgfd--search-scan-timer search))
      (cancel-timer (helm-rgfd--search-scan-timer search)))
    (setf (helm-rgfd--search-scan-timer search) nil)
    (let ((proc (helm-rgfd--search-process search))
          (err (helm-rgfd--search-stderr-process search)))
      (when (processp proc)
        (set-process-filter proc #'ignore)
        (set-process-sentinel proc #'ignore)
        (when (process-live-p proc)
          (let ((pid (process-id proc)))
            (when (and pid (> pid 0))
              (ignore-errors (signal-process (- pid) 'KILL)))))
        (delete-process proc))
      (when (processp err)
        (set-process-filter err #'ignore)
        (delete-process err)))
    (setf (helm-rgfd--search-process search) nil
          (helm-rgfd--search-stderr-process search) nil)
    (helm-rgfd--cleanup-sort search)
    (helm-rgfd--invalidate-cache search)
    (when kill-buffer
      (let ((buf (helm-rgfd--search-buffer search))
            (file (helm-rgfd--search-file search)))
        (when (buffer-live-p buf)
          (kill-buffer buf))
        (when file
          (when (file-exists-p file)
            (ignore-errors (delete-file file)))
          (let ((rc (concat file ".rc")))
            (when (file-exists-p rc)
              (ignore-errors (delete-file rc))))))
      (setf (helm-rgfd--search-buffer search) nil
            (helm-rgfd--search-file search) nil))))

(defun helm-rgfd--overflow-p (search &optional buf file-size)
  "Return non-nil if SEARCH exceeded a memory-safety limit.
BUF is optional (used for buffer-backed searches).  When FILE-SIZE
is non-nil, reuse it instead of calling `file-attributes'."
  (let ((bytes (cond
                (file-size file-size)
                ((helm-rgfd--search-file search)
                 (or (helm-rgfd--file-size (helm-rgfd--search-file search)) 0))
                ((buffer-live-p buf) (buffer-size buf))
                (t 0))))
    (or (and helm-rgfd-max-matches
             (> (helm-rgfd--search-count search) helm-rgfd-max-matches))
        (and helm-rgfd-max-output-bytes
             (> bytes helm-rgfd-max-output-bytes)))))

(defun helm-rgfd--poll-file (search)
  "Scan newly written bytes in SEARCH's output file and check safety limits.
Return non-nil if new bytes were scanned or overflow occurred."
  (let* ((file (helm-rgfd--search-file search))
         (size (helm-rgfd--file-size file)))
    (when size
      (if (and (eq (helm-rgfd--search-status search) 'running)
               helm-rgfd-max-output-bytes
               (> size helm-rgfd-max-output-bytes))
          (progn
            (helm-rgfd--stop-search search 'overflow)
            (setf (helm-rgfd--search-end-time search) (float-time))
            t)
        (let ((pos (helm-rgfd--search-file-pos search)))
          (when (> size pos)
            (let* ((sep (helm-rgfd--tool-separator
                         (helm-rgfd--tool (helm-rgfd--search-tool search))))
                   (scan (helm-rgfd--scan-file-chunk
                          file sep pos
                          (helm-rgfd--search-count search)
                          (helm-rgfd--search-file-end search)
                          (or (helm-rgfd--search-index search)
                              (helm-rgfd--make-index))
                          (max 1 (helm-rgfd--search-index-len search))
                          helm-rgfd--scan-chunk
                          size)))
              (setf (helm-rgfd--search-file-pos search) (nth 0 scan)
                    (helm-rgfd--search-count search) (nth 1 scan)
                    (helm-rgfd--search-file-end search) (nth 2 scan)
                    (helm-rgfd--search-index search) (nth 3 scan)
                    (helm-rgfd--search-index-len search) (nth 4 scan))
              (when (and (> (helm-rgfd--search-count search) 0)
                         (null (helm-rgfd--search-first-time search)))
                (setf (helm-rgfd--search-first-time search) (float-time)))
              (when (and (eq (helm-rgfd--search-status search) 'running)
                         (helm-rgfd--overflow-p search nil size))
                (helm-rgfd--stop-search search 'overflow)
                (setf (helm-rgfd--search-end-time search) (float-time)))
              t)))))))

(defun helm-rgfd--poll-buffer (search)
  "Count newly arrived records of SEARCH and check safety limits.
Return non-nil if new bytes were seen."
  (if (helm-rgfd--search-file search)
      (helm-rgfd--poll-file search)
    (let ((buf (helm-rgfd--search-buffer search)))
      (when (buffer-live-p buf)
        (let* ((sep (helm-rgfd--tool-separator
                     (helm-rgfd--tool (helm-rgfd--search-tool search))))
               (start (helm-rgfd--search-counted-pos search))
               (end (with-current-buffer buf (point-max))))
          (when (> end start)
            (let ((added (with-current-buffer buf
                           (helm-rgfd--count-separators sep start end))))
              (setf (helm-rgfd--search-counted-pos search) end)
              (when (> added 0)
                (let ((last-end
                       (with-current-buffer buf
                         (if (eq (char-before end) (aref sep 0))
                             end
                           (save-excursion
                             (goto-char end)
                             (and (search-backward sep start t)
                                  (1+ (point))))))))
                  (when last-end
                    (setf (helm-rgfd--search-counted-end search) last-end)))
                (cl-incf (helm-rgfd--search-count search) added)
                (when (null (helm-rgfd--search-first-time search))
                  (setf (helm-rgfd--search-first-time search) (float-time))))
              (when (and (eq (helm-rgfd--search-status search) 'running)
                         (helm-rgfd--overflow-p search buf))
                (helm-rgfd--stop-search search 'overflow)
                (setf (helm-rgfd--search-end-time search) (float-time)))
              t)))))))

(defun helm-rgfd--set-monitor-rate (session fast)
  "Ensure SESSION's monitor timer runs at FAST (5 ms) or normal (50 ms) rate."
  (when (or (not (timerp (helm-rgfd--session-monitor-timer session)))
            (not (eq (not (not fast))
                     (not (not (helm-rgfd--session-monitor-fast session))))))
    (when (timerp (helm-rgfd--session-monitor-timer session))
      (cancel-timer (helm-rgfd--session-monitor-timer session)))
    (let ((interval (if fast 0.005 0.05)))
      (setf (helm-rgfd--session-monitor-fast session) (and fast t)
            (helm-rgfd--session-monitor-timer session)
            (run-at-time interval interval #'helm-rgfd--monitor session)))))

(defun helm-rgfd--monitor (session)
  "Poll running searches of SESSION and stop when none are running."
  (let ((inhibit-quit t)
        (now (float-time))
        (running nil)
        (want-fast nil)
        (changed nil))
    (when (helm-rgfd--session-active session)
      (dolist (search (helm-rgfd--all-searches session))
        (when (and (eq (helm-rgfd--search-status search) 'running)
                   (not (timerp (helm-rgfd--search-scan-timer search))))
          ;; While another tool still has 0 matches (5 ms fast-poll mode),
          ;; throttle already-streaming searches to 50 ms so large floods
          ;; are not scanned 10x more often than needed.
          (when (or (= (helm-rgfd--search-count search) 0)
                    (>= (- now (helm-rgfd--search-last-poll search)) 0.05))
            (setf (helm-rgfd--search-last-poll search) now)
            (when (helm-rgfd--poll-buffer search)
              (setq changed t)))
          (when (and (eq (helm-rgfd--search-status search) 'running)
                     (process-live-p (helm-rgfd--search-process search)))
            (setq running t)
            (when (and (helm-rgfd--search-file search)
                       (= (helm-rgfd--search-count search) 0)
                       (< (- now (or (helm-rgfd--search-start-time search) now))
                          0.5))
              (setq want-fast t))))))
    (when changed
      (helm-rgfd--schedule-refresh session))
    (if running
        (helm-rgfd--set-monitor-rate session want-fast)
      (when (timerp (helm-rgfd--session-monitor-timer session))
        (cancel-timer (helm-rgfd--session-monitor-timer session)))
      (setf (helm-rgfd--session-monitor-timer session) nil
            (helm-rgfd--session-monitor-fast session) nil))))

(defun helm-rgfd--ensure-monitor (session &optional fast)
  "Start the periodic poll timer for SESSION if not running.
When FAST is non-nil, start at the 10 ms first-result poll rate."
  (when (helm-rgfd--session-active session)
    (if fast
        (helm-rgfd--set-monitor-rate session t)
      (unless (timerp (helm-rgfd--session-monitor-timer session))
        (helm-rgfd--set-monitor-rate session nil)))))

(defun helm-rgfd--filter (session search proc output)
  "Process filter for PROC of SEARCH in SESSION receiving OUTPUT.
After the first complete record arrives, switches PROC to native
C buffer insertion (nil filter) to avoid per-chunk Lisp string
allocation during large floods."
  (let ((inhibit-quit t))
    (when (and (eq proc (helm-rgfd--search-process search))
               (eq (helm-rgfd--search-status search) 'running))
      (let ((buf (helm-rgfd--search-buffer search)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (goto-char (point-max))
            (insert output)
            (when (eq (process-buffer proc) buf)
              (set-marker (process-mark proc) (point-max))))
          (helm-rgfd--poll-buffer search)
          (when (and (> (helm-rgfd--search-count search) 0)
                     (eq (helm-rgfd--search-status search) 'running)
                     (eq (process-buffer proc) buf))
            (set-process-filter proc nil)
            (helm-rgfd--ensure-monitor session))
          (helm-rgfd--schedule-refresh session))))))

(defun helm-rgfd--finish-file-scan (session search)
  "Scan any remaining bytes of file-backed SEARCH in SESSION in yielding chunks.
Once all bytes are scanned, ensures trailing separator and starts sort."
  (setf (helm-rgfd--search-scan-timer search) nil)
  (when (eq (helm-rgfd--search-status search) 'running)
    (let* ((file (helm-rgfd--search-file search))
           (size (or (helm-rgfd--file-size file) 0)))
      (when (< (helm-rgfd--search-file-pos search) size)
        (helm-rgfd--poll-file search))
      (cond
       ((eq (helm-rgfd--search-status search) 'overflow)
        (setf (helm-rgfd--session-dirty session) t)
        (helm-rgfd--schedule-refresh session))
       ((< (helm-rgfd--search-file-pos search) size)
        (setf (helm-rgfd--search-scan-timer search)
              (run-at-time 0.001 nil #'helm-rgfd--finish-file-scan
                           session search)))
       (t
        (let* ((tool (helm-rgfd--tool (helm-rgfd--search-tool search)))
               (sep (helm-rgfd--tool-separator tool)))
          ;; Ensure a trailing record without separator is counted and terminated.
          (when (and file (> size 0))
            (let ((last-byte
                   (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file nil (1- size) size)
                     (char-after (point-min)))))
              (unless (eq last-byte (aref sep 0))
                (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert sep)
                  (let ((coding-system-for-write 'binary))
                    (write-region (point-min) (point-max) file t 'silent)))
                (helm-rgfd--poll-file search))))
          (if (eq (helm-rgfd--search-status search) 'overflow)
              (progn
                (setf (helm-rgfd--session-dirty session) t)
                (helm-rgfd--schedule-refresh session))
            (helm-rgfd--start-sort session search))))))))

(defun helm-rgfd--sentinel (session search proc _event)
  "Process sentinel for PROC of SEARCH in SESSION."
  (when (and (eq proc (helm-rgfd--search-process search))
             (not (process-live-p proc)))
    (let ((err (helm-rgfd--search-stderr-process search)))
      ;; Read what the process wrote to stderr before exiting.
      (when (process-live-p err)
        (accept-process-output err 0 nil t))
      (when (processp err)
        (delete-process err)))
    (setf (helm-rgfd--search-process search) nil
          (helm-rgfd--search-stderr-process search) nil)
    (when (eq (helm-rgfd--search-status search) 'running)
      (helm-rgfd--poll-buffer search)
      (when (eq (helm-rgfd--search-status search) 'overflow)
        (setf (helm-rgfd--session-dirty session) t)
        (helm-rgfd--schedule-refresh session)))
    (when (eq (helm-rgfd--search-status search) 'running)
      (let* ((file (helm-rgfd--search-file search))
             (buf (helm-rgfd--search-buffer search))
             (tool (helm-rgfd--tool (helm-rgfd--search-tool search)))
             (sep (helm-rgfd--tool-separator tool))
             (code (process-exit-status proc))
             (has-output (if file
                             (> (or (helm-rgfd--file-size file) 0) 0)
                           (> (helm-rgfd--search-count search) 0))))
        (cond
         ;; If rg --pcre2 hit PCRE2's hardcoded 10M match limit on a huge
         ;; minified line, retry once with the linear-time Rust rg pipeline so
         ;; matches are never silently dropped or errored out.
         ((and (eq (helm-rgfd--search-tool search) 'rg)
               (eq (process-status proc) 'exit)
               (= code 2)
               (not (helm-rgfd--search-pcre2-fallback search))
               (helm-rgfd--sh-program)
               (string-match-p "match limit exceeded"
                               (or (helm-rgfd--search-error search) "")))
          (let ((pat (helm-rgfd--search-pattern search)))
            (helm-rgfd--stop-search search 'stopped t)
            (when (and (helm-rgfd--session-active session)
                       (equal pat (helm-rgfd--session-pattern session)))
              (let ((retry (helm-rgfd--start-search session 'rg pat nil t)))
                (setf (alist-get 'rg (helm-rgfd--session-searches session))
                      retry)))))
         ((and (eq (process-status proc) 'exit)
               (or (memq code (helm-rgfd--tool-ok-codes tool))
                   (and (eq (helm-rgfd--search-tool search) 'rg)
                        (= code 2)
                        has-output)))
          (if file
              (helm-rgfd--finish-file-scan session search)
            ;; Buffer-backed fallback: ensure trailing record is terminated.
            (when (and (buffer-live-p buf) (> (buffer-size buf) 0))
              (with-current-buffer buf
                (unless (eq (char-before (point-max)) (aref sep 0))
                  (goto-char (point-max))
                  (insert sep)
                  (setf (helm-rgfd--search-counted-pos search) (point-max)
                        (helm-rgfd--search-counted-end search) (point-max))
                  (cl-incf (helm-rgfd--search-count search))
                  (when (null (helm-rgfd--search-first-time search))
                    (setf (helm-rgfd--search-first-time search) (float-time))))))
            (helm-rgfd--start-sort session search)))
         (t
          (setf (helm-rgfd--search-status search) 'error
                (helm-rgfd--search-end-time search) (float-time))
          (when (helm-rgfd--session-active session)
            ;; With no candidates helm shows no source header, so
            ;; show the error (e.g. an invalid regexp) in the echo area.
            (message "%s" (format "%s: %s" (helm-rgfd--search-tool search)
                                  (helm-rgfd--status-string search))))
          (setf (helm-rgfd--session-dirty session) t)
          (helm-rgfd--schedule-refresh session)))))))

(defun helm-rgfd--fd-prefilter-term (term)
  "Return TERM if safe as an `fd --full-path' pre-filter, else \"\".
Because `fd --full-path' matches against the absolute path, terms
anchored with `^' or `\\A' would fail against the leading directory
prefix; pre-filtering with \"\" lets the downstream relative-path
filter apply the anchor accurately."
  (if (or (null term)
          (string-empty-p term)
          (string-search "^" term)
          (string-search "\\A" term))
      ""
    term))

(defun helm-rgfd--rg-pipeline-command (program pos neg style hidden out-file sh)
  "Build a linear-time Rust `rg' shell pipeline for POS, NEG and STYLE.
Used when `rg' lacks PCRE2 or when PCRE2 hits its match limit on
multi-megabyte single lines.  PROGRAM is the rg binary, HIDDEN
controls hidden/ignored files, OUT-FILE is the target file or
nil, and SH is POSIX sh."
  (let* ((sorted-pos (if (eq style 'ordered)
                         pos
                       (helm-rgfd--sort-terms-selective pos)))
         (first-pat (cond
                     ((and (eq style 'ordered) pos)
                      (mapconcat #'helm-rgfd--term-case-wrap pos ".*?"))
                     (sorted-pos
                      (helm-rgfd--term-case-wrap (car sorted-pos)))
                     (t "")))
         (rest-pos (if (eq style 'ordered) nil (cdr sorted-pos)))
         (filters (append (mapcar (lambda (p) (cons nil p)) rest-pos)
                          (mapcar (lambda (n) (cons t n)) neg)))
         (stage1 (append
                  (list program "--no-heading" "--line-number" "--column"
                        "--null" "--line-buffered" "--color=never")
                  (and (null filters) helm-rgfd-max-columns
                       (list (format "--max-columns=%d" helm-rgfd-max-columns)
                             "--max-columns-preview"))
                  (and hidden '("--hidden" "--no-ignore" "--glob=!.git"))
                  helm-rgfd-rg-extra-args
                  (list "-e" first-pat "--" ".")))
         (total-filters (length filters))
         (stages
          (cons
           (mapconcat #'shell-quote-argument stage1 " ")
           (cl-loop for f in filters
                    for idx from 1
                    for neg-p = (car f)
                    for term = (cdr f)
                    for anchored = (string-prefix-p "^" term)
                    for body = (if anchored (substring term 1) term)
                    for fpat = (concat "(?-u:^[^\\x00]*\\x00[0-9]+:[0-9]+:"
                                       (if anchored "" ".*")
                                       ")"
                                       (helm-rgfd--term-case-wrap body))
                    for fargs = (append
                                 (list program "-a" "--color=never")
                                 (and neg-p '("-v"))
                                 (and (= idx total-filters) helm-rgfd-max-columns
                                      (list (format "--max-columns=%d"
                                                    helm-rgfd-max-columns)
                                            "--max-columns-preview"))
                                 (list "-e" fpat))
                    collect (mapconcat #'shell-quote-argument fargs " "))))
         (pipe (mapconcat #'identity stages " | ")))
    (if out-file
        (list sh "-c"
              (concat "out=$1; [ -f \"$out\" ] || exit 0; "
                      pipe " > \"$out\"; "
                      "rc=$?; [ \"$rc\" -le 1 ] && exit 0; exit \"$rc\"")
              "_" out-file)
      (list sh "-c"
            (concat pipe "; rc=$?; [ \"$rc\" -le 1 ] && exit 0; exit \"$rc\"")))))

(defun helm-rgfd--build-command (session name program pattern out-file sh
                                         &optional pcre2-fallback)
  "Build the process command list for tool NAME in SESSION.
PROGRAM is the tool binary, PATTERN the raw user input, OUT-FILE
the output file (or nil for buffer mode), SH the shell path, and
PCRE2-FALLBACK non-nil forces the linear-time Rust `rg' pipeline."
  (let* ((tool (helm-rgfd--tool name))
         (hidden (helm-rgfd--session-hidden session))
         (style (helm-rgfd--session-match-style session))
         (parsed (helm-rgfd--parse-pattern pattern))
         (pos (car parsed))
         (neg (cdr parsed))
         (multi (helm-rgfd--multi-term-p parsed)))
    (cond
     ;; fd (both single-term and multi-term): match against the relative path
     ;; (without `./' and without the parent directory prefix above root) by
     ;; pre-filtering with `fd --full-path --strip-cwd-prefix' and filtering
     ;; NUL-delimited relative paths with `rg -a --null-data'.
     ((eq name 'fd)
      (let* ((rg-prog (or (helm-rgfd--program session 'rg)
                          (helm-rgfd--rg-program)))
             (best (if multi
                       (car (helm-rgfd--sort-terms-selective pos))
                     (or (car pos) pattern)))
             (pre (helm-rgfd--fd-prefilter-term best))
             (pre-cs (and (not (string-empty-p pre))
                          (let ((case-fold-search nil))
                            (string-match-p "[[:upper:]]" pre))))
             (fd-args (append
                       '("--color=never" "--print0" "--strip-cwd-prefix"
                         "--full-path" "--type" "f" "--type" "l")
                       (and (helm-rgfd--fd-supports-buffer-time-p program)
                            '("--max-buffer-time=0"))
                       (and (not (string-empty-p pre))
                            (list (if pre-cs "--case-sensitive" "--ignore-case")))
                       (and hidden '("--hidden" "--no-ignore" "--exclude" ".git"))
                       helm-rgfd-fd-extra-args
                       (list "--" pre))))
        (cond
         ((and sh rg-prog (or (not multi) (helm-rgfd--rg-supports-pcre2-p rg-prog)))
          (let* ((rg-flags
                  (if multi
                      (concat "-a --pcre2 "
                              (if (helm-rgfd--all-ascii-p (append pos neg))
                                  "--no-pcre2-unicode "
                                "")
                              "--color=never --null-data")
                    "-a --color=never --null-data --smart-case"))
                 (filter-pat
                  (if multi
                      (helm-rgfd--fd-multi-pcre2 pos neg style t)
                    (or (car pos) pattern))))
            (if out-file
                (append
                 (list sh "-c"
                       (concat
                        "out=$1; shift; [ -f \"$out\" ] || exit 0; "
                        "errf=\"$out.rc\"; rg_prog=$1; shift; rg_pat=$1; shift; "
                        "( \"$@\"; echo $? > \"$errf\" ) | "
                        "\"$rg_prog\" " rg-flags " -e \"$rg_pat\" > \"$out\"; "
                        "rgrc=$?; fdrc=$(cat \"$errf\" 2>/dev/null); rm -f \"$errf\"; "
                        "[ \"${fdrc:-1}\" -ne 0 ] && exit \"$fdrc\"; "
                        "[ \"$rgrc\" -le 1 ] && exit 0; exit \"$rgrc\"")
                       "_" out-file rg-prog filter-pat program)
                 fd-args)
              (append
               (list sh "-c"
                     (concat
                      "errf=$(mktemp); trap 'rm -f \"$errf\"' EXIT; "
                      "rg_prog=$1; shift; rg_pat=$1; shift; "
                      "( \"$@\"; echo $? > \"$errf\" ) | "
                      "\"$rg_prog\" " rg-flags " -e \"$rg_pat\"; "
                      "rgrc=$?; fdrc=$(cat \"$errf\" 2>/dev/null); "
                      "[ \"${fdrc:-1}\" -ne 0 ] && exit \"$fdrc\"; "
                      "[ \"$rgrc\" -le 1 ] && exit 0; exit \"$rgrc\"")
                     "_" rg-prog filter-pat program)
               fd-args))))
         ((not multi)
          (let ((args (funcall (helm-rgfd--tool-args tool)
                               (or (car pos) pattern) hidden program)))
            (if out-file
                (append (list sh "-c"
                              "out=$1; shift; [ -f \"$out\" ] || exit 0; exec \"$@\" > \"$out\""
                              "_" out-file program)
                        args)
              (cons program args))))
         (t
          (error "Multi-term file search requires sh and rg with PCRE2 support")))))
     ;; Single-term fast path (rg / other tools): exact v0.4 command.
     ((not multi)
      (let* ((term (or (car pos) pattern))
             (args (funcall (helm-rgfd--tool-args tool) term hidden program)))
        (if out-file
            (append (list sh "-c"
                          "out=$1; shift; [ -f \"$out\" ] || exit 0; exec \"$@\" > \"$out\""
                          "_" out-file program)
                    args)
          (cons program args))))
     ;; Multi-term rg: Rust regex for ordered without negation (linear time
     ;; even on multi-MB minified lines), PCRE2 lookaheads by default, or
     ;; linear-time Rust pipeline fallback when PCRE2 is absent or hits its
     ;; match limit.
     ((eq name 'rg)
      (cond
       ((and (eq style 'ordered) (null neg))
        (let ((args
               (append
                '("--no-heading" "--line-number" "--column" "--null"
                  "--line-buffered" "--color=never")
                (and helm-rgfd-max-columns
                     (list (format "--max-columns=%d" helm-rgfd-max-columns)
                           "--max-columns-preview"))
                (and hidden '("--hidden" "--no-ignore" "--glob=!.git"))
                helm-rgfd-rg-extra-args
                (list "-e" (mapconcat #'helm-rgfd--term-case-wrap pos ".*?")
                      "--" "."))))
          (if out-file
              (append (list sh "-c"
                            "out=$1; shift; [ -f \"$out\" ] || exit 0; exec \"$@\" > \"$out\""
                            "_" out-file program)
                      args)
            (cons program args))))
       ((and (not pcre2-fallback) (helm-rgfd--rg-supports-pcre2-p program))
        (let ((args (helm-rgfd--rg-multi-args pos neg style hidden)))
          (if out-file
              (append (list sh "-c"
                            "out=$1; shift; [ -f \"$out\" ] || exit 0; exec \"$@\" > \"$out\""
                            "_" out-file program)
                      args)
            (cons program args))))
       (sh
        (helm-rgfd--rg-pipeline-command
         program pos neg style hidden out-file sh))
       (t
        (error "Multi-term content search requires rg with PCRE2 or POSIX sh"))))
     (t
      (let ((args (funcall (helm-rgfd--tool-args tool) pattern hidden program)))
        (if out-file
            (append (list sh "-c"
                          "out=$1; shift; [ -f \"$out\" ] || exit 0; exec \"$@\" > \"$out\""
                          "_" out-file program)
                    args)
          (cons program args)))))))

(defun helm-rgfd--start-search (session name pattern previous
                                        &optional pcre2-fallback)
  "Start the tool NAME searching PATTERN for SESSION; return the search.
PREVIOUS is the search it replaces, whose visible page is shown
until the new one has results.  PCRE2-FALLBACK non-nil uses the
linear-time Rust pipeline fallback for multi-term `rg'."
  (let* ((sh (helm-rgfd--sh-program))
         (parsed (helm-rgfd--parse-pattern pattern))
         (multi (helm-rgfd--multi-term-p parsed))
         (bad-term (and multi
                        (cl-find-if-not #'helm-rgfd--balanced-parens-p
                                        (append (car parsed) (cdr parsed)))))
         (out-file (and (not bad-term) sh
                        (ignore-errors (make-temp-file "helm-rgfd-out-"))))
         (buf (unless (or bad-term out-file) (helm-rgfd--make-buffer name)))
         (search (helm-rgfd--search-create
                  :tool name :pattern pattern
                  :match-style (helm-rgfd--session-match-style session)
                  :pcre2-fallback pcre2-fallback
                  :buffer buf :file out-file
                  :index (and out-file (helm-rgfd--make-index))
                  :index-len (if out-file 1 0)
                  :start-time (float-time)
                  :previous (and previous
                                 (helm-rgfd--search-page
                                  previous (helm-rgfd--session-root session)))))
         (program (helm-rgfd--program session name))
         (default-directory (helm-rgfd--session-root session))
         (process-environment (cons "TERM=dumb" process-environment))
         ;; Read output as soon as it arrives (no adaptive delays).
         (process-adaptive-read-buffering nil))
    (if bad-term
        (setf (helm-rgfd--search-status search) 'error
              (helm-rgfd--search-error search)
              (format "regex parse error: unbalanced parentheses in %s" bad-term)
              (helm-rgfd--search-end-time search) (float-time))
      (condition-case err
          (let* ((cmd (helm-rgfd--build-command
                       session name program pattern out-file sh pcre2-fallback))
                 (stderr (make-pipe-process
                          :name (format "helm-rgfd-%s-stderr" name)
                          :buffer nil :noquery t
                          :coding 'utf-8-unix
                          :filter (lambda (_proc out)
                                    ;; Only the first line is shown.
                                    (let ((old (or (helm-rgfd--search-error search)
                                                   "")))
                                      (when (< (length old) 4096)
                                        (setf (helm-rgfd--search-error search)
                                              (concat old out)))))
                          :sentinel #'ignore))
                 (proc (progn
                         (setf (helm-rgfd--search-stderr-process search) stderr)
                         (make-process
                          :name (format "helm-rgfd-%s" name)
                          :buffer buf
                          :command cmd
                          :connection-type 'pipe
                          :noquery t
                          :coding 'binary
                          :stderr stderr
                          :filter (if out-file
                                      #'ignore
                                    (lambda (proc out)
                                      (helm-rgfd--filter session search proc out)))
                          :sentinel (lambda (proc event)
                                      (helm-rgfd--sentinel
                                       session search proc event))))))
            (setf (helm-rgfd--search-process search) proc)
            (when out-file
              (helm-rgfd--ensure-monitor session t)))
        (error
         (helm-rgfd--stop-search search 'error t)
         (setf (helm-rgfd--search-status search) 'error
               (helm-rgfd--search-error search) (error-message-string err)
               (helm-rgfd--search-end-time search) (float-time)))))
    search))

(defun helm-rgfd--stop-searches (session &optional status kill-buffers)
  "Stop the searches of SESSION, marking busy ones with STATUS.
When KILL-BUFFERS is non-nil, also kill each search's buffer."
  (dolist (search (helm-rgfd--all-searches session))
    (helm-rgfd--stop-search search status kill-buffers)))

(defun helm-rgfd--set-pattern (session pattern)
  "Make SESSION search PATTERN, stopping and cleaning up old searches."
  ;; Helm computes candidates inside `while-no-input'; never let an
  ;; input event interrupt us between starting a process and
  ;; recording it.
  (let ((inhibit-quit t)
        (long-enough (helm-rgfd--pattern-long-enough-p pattern))
        (old-searches (helm-rgfd--session-searches session)))
    ;; Stop running processes immediately, but keep buffers momentarily
    ;; so narrowing and previous-page snapshots can read them.
    (helm-rgfd--stop-searches session)
    (setf (helm-rgfd--session-pattern session) pattern)
    (setf (helm-rgfd--session-searches session)
          (mapcar
           (lambda (name)
             (let ((old (alist-get name old-searches)))
               (cons name
                     (and long-enough
                          (helm-rgfd--program session name)
                          (or (and (helm-rgfd--narrowable-p
                                    old pattern
                                    (helm-rgfd--session-match-style session))
                                   (helm-rgfd--narrow-search session old pattern))
                              (helm-rgfd--start-search
                               session name pattern old))))))
           (helm-rgfd--session-tools session)))
    ;; Immediately free all replaced search buffers.
    (dolist (pair old-searches)
      (when (cdr pair)
        (helm-rgfd--stop-search (cdr pair) nil t)))
    ;; Narrowed or empty results produce no process output that would
    ;; trigger a redisplay; make sure they get shown even if helm's own
    ;; update is interrupted by input.
    (when (helm-rgfd--all-finished-p session)
      (helm-rgfd--schedule-refresh session))))

(defun helm-rgfd--search-restartable-p (session)
  "Return non-nil if a search of SESSION was stopped or lost its data."
  (cl-some (lambda (s)
             (or (eq (helm-rgfd--search-status s) 'stopped)
                 (and (not (helm-rgfd--search-data-size s))
                      (not (eq (helm-rgfd--search-status s) 'error)))))
           (helm-rgfd--all-searches session)))

(defun helm-rgfd--session-stop (session)
  "End SESSION: stop its processes, kill its buffers and cancel its timers."
  (setf (helm-rgfd--session-active session) nil)
  (helm-rgfd--stop-searches session nil t)
  (when (timerp (helm-rgfd--session-timer session))
    (cancel-timer (helm-rgfd--session-timer session)))
  (setf (helm-rgfd--session-timer session) nil)
  (when (timerp (helm-rgfd--session-monitor-timer session))
    (cancel-timer (helm-rgfd--session-monitor-timer session)))
  (setf (helm-rgfd--session-monitor-timer session) nil
        (helm-rgfd--session-monitor-fast session) nil))

(defun helm-rgfd--kill-previews (session)
  "Kill the preview buffers of SESSION that are no longer needed."
  (when helm-rgfd-kill-preview-buffers
    (dolist (buf (helm-rgfd--session-previews session))
      (when (and (buffer-live-p buf)
                 (not (buffer-modified-p buf))
                 (not (get-buffer-window buf t)))
        (kill-buffer buf))))
  (setf (helm-rgfd--session-previews session) nil))

;;;; Display and paging

(defun helm-rgfd--format-count (n)
  "Format non-negative integer N with thousands separators."
  (let* ((s (number-to-string n))
         (len (length s)))
    (if (<= len 3)
        s
      (let ((parts nil)
            (i len))
        (while (> i 3)
          (push (substring s (- i 3) i) parts)
          (setq i (- i 3)))
        (push (substring s 0 i) parts)
        (mapconcat #'identity parts ",")))))

(defun helm-rgfd--displayed (session name)
  "Return the current page of candidates of the tool NAME in SESSION."
  (helm-rgfd--search-page (helm-rgfd--search-of session name)
                          (helm-rgfd--session-root session)))

(defun helm-rgfd--candidates (session name)
  "Return the candidates of the tool NAME for the pattern of SESSION.
Start new searches when the pattern changed."
  ;; `helm-resume' brings back the sources of an ended session.
  (when (and (not (helm-rgfd--session-active session))
             helm-alive-p
             (equal helm-buffer helm-rgfd-buffer))
    (setf (helm-rgfd--session-active session) t))
  (when (helm-rgfd--session-active session)
    (when (or (not (equal helm-pattern (helm-rgfd--session-pattern session)))
              (helm-rgfd--search-restartable-p session))
      (helm-rgfd--set-pattern session helm-pattern))
    ;; Helm may not render what we return (its update can be
    ;; interrupted by input), so the next refresh must render.
    (setf (alist-get name (helm-rgfd--session-rendered session)) 'unknown)
    (helm-rgfd--displayed session name)))

(defun helm-rgfd--status-string (search)
  "Return a short description of the state of SEARCH."
  (let* ((n (helm-rgfd--search-count search))
         (ns (helm-rgfd--format-count n)))
    (pcase (helm-rgfd--search-status search)
      ('running (if (and (= n 0) (helm-rgfd--search-previous search))
                    "updating..."
                  (format "%s..." ns)))
      ('sorting (format "%s, sorting..." ns))
      ('done (if (and (> n 1) (not (helm-rgfd--search-sorted search)))
                 (format "%s, unsorted" ns)
               ns))
      ('overflow (format "%s+ — too many matches, refine your pattern" ns))
      ('stopped (format "%s, stopped" ns))
      ('error (format "%s%s"
                      (if (> n 0) (format "%s, " ns) "")
                      (let ((msg (string-trim
                                  (or (helm-rgfd--search-error search) ""))))
                        (if (string-empty-p msg)
                            "error"
                          (car (split-string msg "\n")))))))))

(defun helm-rgfd--header (session name title)
  "Return the header of the source TITLE of the tool NAME in SESSION."
  (let* ((search (helm-rgfd--search-of session name))
         (count (and search (helm-rgfd--search-count search)))
         (size (helm-rgfd--effective-page-size))
         (paged (and search (> count size)))
         (off (and paged (helm-rgfd--search-page-offset search)))
         (end (and paged (min count (+ off size))))
         (face (if (and search (eq (helm-rgfd--search-status search) 'overflow))
                   'helm-rgfd-warning
                 'helm-rgfd-status)))
    (concat title
            (if (eq name (car (helm-rgfd--session-tools session)))
                (format " in %s%s%s"
                        (abbreviate-file-name (helm-rgfd--session-root session))
                        (if (helm-rgfd--session-hidden session)
                            " (with hidden and ignored files)"
                          "")
                        (if (eq (helm-rgfd--session-match-style session) 'ordered)
                            " [ordered]"
                          ""))
              "")
            (if search
                (propertize
                 (format "  [%s%s]"
                         (helm-rgfd--status-string search)
                         (if paged
                             (format ", %s-%s"
                                     (helm-rgfd--format-count (1+ off))
                                     (helm-rgfd--format-count end))
                           ""))
                 'face face)
              ""))))

(defun helm-rgfd--update-headers (session)
  "Refresh the source headers of SESSION in place, without re-rendering."
  (with-current-buffer helm-buffer
    (dolist (ov (overlays-in (point-min) (point-max)))
      (let ((pos (overlay-start ov)))
        (when (and (overlay-get ov 'display)
                   (get-text-property pos 'helm-header))
          (let* ((title (buffer-substring-no-properties
                         pos (save-excursion (goto-char pos) (line-end-position))))
                 (name (cl-loop for name in (helm-rgfd--session-tools session)
                                when (equal (helm-rgfd--tool-title
                                             (helm-rgfd--tool name))
                                            title)
                                return name)))
            (when name
              (overlay-put ov 'display
                           (helm-rgfd--header session name title)))))))))

(defun helm-rgfd--first-results-pending-p (session)
  "Return non-nil if a search of SESSION has results never shown yet."
  (cl-some (lambda (s)
             (and (> (helm-rgfd--search-count s) 0)
                  (not (helm-rgfd--search-displayed s))))
           (helm-rgfd--all-searches session)))

(defun helm-rgfd--all-finished-p (session)
  "Return non-nil if no search of SESSION is running or sorting."
  (not (cl-some #'helm-rgfd--search-busy-p
                (helm-rgfd--all-searches session))))

(defun helm-rgfd--first-page-ready-p (session)
  "Return non-nil if a pending search of SESSION already filled page 0."
  (let ((size (helm-rgfd--effective-page-size)))
    (cl-some (lambda (s)
               (and (>= (helm-rgfd--search-count s) size)
                    (not (helm-rgfd--search-displayed s))))
             (helm-rgfd--all-searches session))))

(defun helm-rgfd--schedule-refresh (session &optional min-delay)
  "Arrange for the helm buffer of SESSION to show new results soon.
The first results of a search, and the final results once all
searches are finished, are shown after
`helm-rgfd-first-refresh-delay' (or immediately once a full page
is ready); others at most every `helm-rgfd-refresh-interval'.
Wait at least MIN-DELAY seconds."
  (setf (helm-rgfd--session-dirty session) t)
  (when (helm-rgfd--session-active session)
    (let* ((now (float-time))
           (last (helm-rgfd--session-last-refresh session))
           (delay (cond
                   ((helm-rgfd--first-page-ready-p session) 0)
                   ((or (null last)
                        (helm-rgfd--first-results-pending-p session)
                        (helm-rgfd--all-finished-p session))
                    helm-rgfd-first-refresh-delay)
                   (t
                    (max helm-rgfd-first-refresh-delay
                         (- (+ last helm-rgfd-refresh-interval) now)))))
           (delay (max delay (or min-delay 0)))
           (timer (helm-rgfd--session-timer session)))
      ;; Bring a pending refresh forward when first results arrive.
      (when (and timer (> (helm-rgfd--session-timer-time session)
                          (+ now delay)))
        (cancel-timer timer)
        (setq timer nil))
      (unless timer
        (setf (helm-rgfd--session-timer-time session) (+ now delay)
              (helm-rgfd--session-timer session)
              (run-at-time delay nil #'helm-rgfd--refresh session))))))

(defun helm-rgfd--find-candidate (real)
  "Return the position of the candidate whose real value is REAL, or nil."
  (let ((pos (point-min)) found)
    (while (and (not found)
                (setq pos (next-single-property-change pos 'helm-realvalue)))
      (when (equal (get-text-property pos 'helm-realvalue) real)
        (setq found pos)))
    found))

(defun helm-rgfd--selection-at-top-p ()
  "Return non-nil if the first candidate of the helm buffer is selected."
  (let ((win (helm-window)))
    (or (null win)
        (with-selected-window win
          (save-excursion
            (forward-line -1)
            (and (bobp) (helm-pos-header-line-p)))))))

(defun helm-rgfd--minibuffer-input ()
  "Return the text of the active minibuffer, or nil."
  (let ((win (active-minibuffer-window)))
    (and win (with-current-buffer (window-buffer win)
               (minibuffer-contents-no-properties)))))

(defun helm-rgfd--refresh-matches (session)
  "Return the candidates of each displayed source of SESSION.
The result is a list with one list of candidates per source of the
current helm session that `helm-update' would update, in order."
  (cl-loop for src in helm-sources
           when (helm-update-source-p src)
           collect (let ((name (assoc-default 'helm-rgfd-tool src)))
                     (and name (helm-rgfd--displayed session name)))))

(defun helm-rgfd--same-rendering-p (session matches)
  "Return non-nil if MATCHES are what SESSION rendered last."
  (cl-loop for src in helm-sources
           when (helm-update-source-p src)
           always (let* ((name (assoc-default 'helm-rgfd-tool src))
                         (old (alist-get name (helm-rgfd--session-rendered session)))
                         (new (pop matches)))
                    (and (listp old)
                         (eq old new)))))

(defun helm-rgfd--own-session-p (session)
  "Return non-nil if the current helm session is SESSION."
  (and helm-alive-p
       (equal helm-buffer helm-rgfd-buffer)
       (get-buffer helm-buffer)
       (eq session (assoc-default 'helm-rgfd-session
                                  (car (buffer-local-value
                                        'helm-sources (get-buffer helm-buffer)))))))

(defun helm-rgfd--refresh (session &optional preselect-fn)
  "Redisplay the results of SESSION, keeping the selected candidate.
When PRESELECT-FN is non-nil, pass it to `helm-update' instead of
preserving the current selection."
  (when (timerp (helm-rgfd--session-timer session))
    (cancel-timer (helm-rgfd--session-timer session)))
  (setf (helm-rgfd--session-timer session) nil)
  (when (and (helm-rgfd--session-active session)
             (or preselect-fn (helm-rgfd--session-dirty session))
             (equal helm-pattern (helm-rgfd--session-pattern session)))
    (if (or (not (helm-rgfd--own-session-p session))
            (not (get-buffer-window helm-buffer 'visible))
            helm-in-persistent-action
            helm-suspend-update-flag
            (helm-action-window)
            ;; Another minibuffer (nested command) is active.
            (not (equal (helm-rgfd--minibuffer-input) helm-pattern)))
        ;; Try again later.
        (helm-rgfd--schedule-refresh session helm-rgfd-refresh-interval)
      (progn
        (setf (helm-rgfd--session-dirty session) nil
              (helm-rgfd--session-last-refresh session) (float-time)
              (helm-rgfd--session-refreshed-pattern session)
              (helm-rgfd--session-pattern session))
        (dolist (search (helm-rgfd--all-searches session))
          (when (> (helm-rgfd--search-count search) 0)
            (setf (helm-rgfd--search-displayed search) t)))
        (let* ((first-search
                (cl-loop for name in (helm-rgfd--session-tools session)
                         for s = (helm-rgfd--search-of session name)
                         when (and s (> (helm-rgfd--search-count s) 0))
                         return s))
               (at-top (and (helm-rgfd--selection-at-top-p)
                            (or (null first-search)
                                (= (helm-rgfd--search-page-offset first-search) 0))))
               (real (and (null preselect-fn)
                          (not at-top)
                          (helm-get-selection)))
               (preselect (or preselect-fn
                              (and real
                                   (lambda ()
                                     (goto-char (or (helm-rgfd--find-candidate real)
                                                    (point-min))))))))
          ;; `helm-sources' is local to the helm buffer.
          (let ((matches (with-current-buffer helm-buffer
                           (helm-rgfd--refresh-matches session))))
            (if (and matches
                     (null preselect-fn)
                     (with-current-buffer helm-buffer
                       (helm-rgfd--same-rendering-p session matches)))
                ;; Only the counts and states in the headers changed.
                (helm-rgfd--update-headers session)
              (with-current-buffer helm-buffer
                (cl-loop with rest = matches
                         for src in helm-sources
                         when (helm-update-source-p src)
                         do (let ((name (assoc-default 'helm-rgfd-tool src))
                                  (m (pop rest)))
                              (when name
                                (setf (alist-get name (helm-rgfd--session-rendered
                                                       session))
                                      m)))))
              ;; Pass the candidates ourselves: helm would otherwise
              ;; compute them inside `while-no-input' and silently skip
              ;; the redisplay when an input event is pending.
              (helm-rgfd--with-gc-headroom
                (helm-update preselect nil matches)))))))))

(defun helm-rgfd--maybe-page (session)
  "Slide the page window of the current source in SESSION if near an edge."
  (when (and (helm-rgfd--own-session-p session)
             (not helm-in-persistent-action)
             (not (helm-action-window))
             (not (memq this-command
                        '(helm-rgfd-last-page helm-rgfd-first-page
                          helm-rgfd-end-of-buffer
                          helm-rgfd-beginning-of-buffer)))
             (equal (helm-rgfd--minibuffer-input)
                    (helm-rgfd--session-pattern session)))
    (let* ((src (helm-get-current-source))
           (name (assoc-default 'helm-rgfd-tool src))
           (search (and name (helm-rgfd--search-of session name))))
      (when (and search (> (helm-rgfd--search-count search) 0))
        (let* ((count (helm-rgfd--search-count search))
               (size (helm-rgfd--effective-page-size))
               (off (helm-rgfd--search-page-offset search))
               (shown (min size (- count off))))
          (when (> count size)
            (let* ((idx (1- (helm-candidate-number-at-point)))
                   (margin (max 1 (min 20 (/ size 5))))
                   (step (max 1 (/ size 2)))
                   (new-off
                    (when (>= idx 0)
                      (cond
                       ((and (>= idx (- shown margin))
                             (< (+ off shown) count))
                        (min (+ off step) (max 0 (- count size))))
                       ((and (< idx margin) (> off 0))
                        (max 0 (- off step)))))))
              (when (and new-off (/= new-off off))
                (let ((real (helm-get-selection)))
                  (setf (helm-rgfd--search-page-offset search) new-off
                        (helm-rgfd--session-dirty session) t)
                  (helm-rgfd--refresh
                   session
                   (and real
                        (lambda ()
                          (goto-char (or (helm-rgfd--find-candidate real)
                                         (point-min)))))))))))))))

(defun helm-rgfd--on-input (session)
  "Handle minibuffer post-command for SESSION: stop stale searches or page."
  (when (and (helm-rgfd--session-active session)
             (not (helm-action-window)))
    (let ((input (minibuffer-contents-no-properties)))
      (cond ((not (equal input (helm-rgfd--session-pattern session)))
             (helm-rgfd--stop-searches session))
            ;; Input changed and came back before helm updated: restart.
            ((and (equal input helm-pattern)
                  (helm-rgfd--search-restartable-p session))
             (helm-rgfd--set-pattern session input)
             (helm-rgfd--schedule-refresh session))
            (t
             (helm-rgfd--maybe-page session))))))

;;;; Actions and navigation commands

(defun helm-rgfd--goto-line-column (line column)
  "Move point to LINE and the 1-based byte COLUMN reported by rg."
  (widen)
  (goto-char (point-min))
  (forward-line (1- line))
  (when (and column (> column 1))
    (let ((target (byte-to-position (+ (position-bytes (point)) column -1))))
      (when target
        (goto-char (min target (line-end-position)))))))

(defun helm-rgfd--visit-match (candidate find-fn)
  "Visit the content match CANDIDATE, opening its file with FIND-FN."
  (pcase-let ((`(,file ,line ,column) candidate))
    (funcall find-fn file)
    (helm-rgfd--goto-line-column line column)))

(defun helm-rgfd-rg-action (_candidate)
  "Go to the selected content matches; the last one is shown."
  (dolist (cand (helm-marked-candidates))
    (helm-rgfd--visit-match cand #'find-file)))

(defun helm-rgfd-rg-action-other-window (_candidate)
  "Go to the selected content matches in another window."
  (let ((find #'find-file-other-window))
    (dolist (cand (helm-marked-candidates))
      (helm-rgfd--visit-match cand find)
      (setq find #'find-file))))

(defun helm-rgfd-fd-action (_candidate)
  "Open the selected files; the last one is shown."
  (dolist (file (helm-marked-candidates))
    (find-file file)))

(defun helm-rgfd-fd-action-other-window (_candidate)
  "Open the selected files in another window."
  (let ((find #'find-file-other-window))
    (dolist (file (helm-marked-candidates))
      (funcall find file)
      (setq find #'find-file))))

(defun helm-rgfd--preview-file (session file)
  "Show FILE in the selected window for a preview in SESSION."
  (let ((existing (get-file-buffer file)))
    (find-file file)
    (unless existing
      (push (current-buffer) (helm-rgfd--session-previews session)))))

(defun helm-rgfd--rg-persistent (session candidate)
  "Preview the content match CANDIDATE of SESSION."
  (helm-rgfd--visit-match candidate
                          (lambda (file) (helm-rgfd--preview-file session file)))
  (helm-highlight-current-line))

(defun helm-rgfd--fd-persistent (session candidate)
  "Preview the file CANDIDATE of SESSION."
  (helm-rgfd--preview-file session candidate))

(defun helm-rgfd-run-other-window ()
  "Exit helm and open the selection in another window."
  (interactive)
  (with-helm-alive-p
    (let ((name (assoc-default 'helm-rgfd-tool (helm-get-current-source))))
      (when name
        (helm-exit-and-execute-action
         (helm-rgfd--tool-other-window (helm-rgfd--tool name)))))))
(put 'helm-rgfd-run-other-window 'helm-only t)

(defun helm-rgfd--goto-source-last (title)
  "Move point in `helm-buffer' to the last candidate of source TITLE."
  (goto-char (point-min))
  (let ((found nil))
    (while (and (not found) (not (eobp)))
      (when (and (get-text-property (point) 'helm-header)
                 (equal (buffer-substring-no-properties
                         (point) (line-end-position))
                        title))
        (setq found t))
      (unless found (forward-line 1)))
    (when found
      (forward-line 1)
      (let ((next (helm-get-next-header-pos)))
        (if next
            (progn (goto-char next) (forward-line -2))
          (goto-char (point-max))
          (forward-line -1))))))

(defun helm-rgfd-last-page ()
  "Jump to the last match of the current source."
  (interactive)
  (with-helm-alive-p
    (let* ((src (helm-get-current-source))
           (session (assoc-default 'helm-rgfd-session src))
           (name (assoc-default 'helm-rgfd-tool src))
           (search (and session name (helm-rgfd--search-of session name))))
      (when (and search (> (helm-rgfd--search-count search) 0))
        (let* ((count (helm-rgfd--search-count search))
               (size (helm-rgfd--effective-page-size))
               (target (max 0 (- count size)))
               (title (helm-rgfd--tool-title (helm-rgfd--tool name))))
          (setf (helm-rgfd--search-page-offset search) target
                (helm-rgfd--session-dirty session) t)
          (helm-rgfd--refresh session
                              (lambda () (helm-rgfd--goto-source-last title))))))))
(put 'helm-rgfd-last-page 'helm-only t)

(defun helm-rgfd-first-page ()
  "Jump to the first match of the current source."
  (interactive)
  (with-helm-alive-p
    (let* ((src (helm-get-current-source))
           (session (assoc-default 'helm-rgfd-session src))
           (name (assoc-default 'helm-rgfd-tool src))
           (search (and session name (helm-rgfd--search-of session name))))
      (when search
        (let ((title (helm-rgfd--tool-title (helm-rgfd--tool name))))
          (setf (helm-rgfd--search-page-offset search) 0
                (helm-rgfd--session-dirty session) t)
          (helm-rgfd--refresh
           session
           (lambda ()
             (goto-char (point-min))
             (while (and (not (eobp))
                         (not (and (get-text-property (point) 'helm-header)
                                   (equal (buffer-substring-no-properties
                                           (point) (line-end-position))
                                          title))))
               (forward-line 1))
             (forward-line 1))))))))
(put 'helm-rgfd-first-page 'helm-only t)

(defun helm-rgfd-end-of-buffer ()
  "Jump to the last match of the current source, or the last source."
  (interactive)
  (with-helm-alive-p
    (let* ((src (helm-get-current-source))
           (session (assoc-default 'helm-rgfd-session src))
           (name (assoc-default 'helm-rgfd-tool src))
           (search (and session name (helm-rgfd--search-of session name)))
           (size (helm-rgfd--effective-page-size)))
      (if (and search
               (> (helm-rgfd--search-count search) 0)
               (< (+ (helm-rgfd--search-page-offset search) size)
                  (helm-rgfd--search-count search)))
          (helm-rgfd-last-page)
        ;; Also load the last page of the last non-empty source.
        (when session
          (let ((last-search
                 (cl-loop for n in (reverse (helm-rgfd--session-tools session))
                          for s = (helm-rgfd--search-of session n)
                          when (and s (> (helm-rgfd--search-count s) 0))
                          return s)))
            (when (and last-search
                       (< (+ (helm-rgfd--search-page-offset last-search) size)
                          (helm-rgfd--search-count last-search)))
              (setf (helm-rgfd--search-page-offset last-search)
                    (max 0 (- (helm-rgfd--search-count last-search) size))
                    (helm-rgfd--session-dirty session) t)
              (helm-rgfd--refresh session
                                  (lambda ()
                                    (goto-char (point-max))
                                    (forward-line -1))))))
        (helm-end-of-buffer)))))
(put 'helm-rgfd-end-of-buffer 'helm-only t)

(defun helm-rgfd-beginning-of-buffer ()
  "Jump to the first match of the first source, resetting its page to 0."
  (interactive)
  (with-helm-alive-p
    (let* ((src (helm-get-current-source))
           (session (assoc-default 'helm-rgfd-session src)))
      (when session
        (let ((changed nil))
          (dolist (s (helm-rgfd--all-searches session))
            (when (> (helm-rgfd--search-page-offset s) 0)
              (setf (helm-rgfd--search-page-offset s) 0)
              (setq changed t)))
          (when changed
            (setf (helm-rgfd--session-dirty session) t)
            (helm-rgfd--refresh session (lambda () (goto-char (point-min)))))))
      (helm-beginning-of-buffer))))
(put 'helm-rgfd-beginning-of-buffer 'helm-only t)

(defun helm-rgfd-toggle-match-style ()
  "Toggle the session between `any-order' and `ordered' multi-term matching."
  (interactive)
  (with-helm-alive-p
    (let* ((src (helm-get-current-source))
           (session (assoc-default 'helm-rgfd-session src)))
      (when session
        (let ((next (if (eq (helm-rgfd--session-match-style session) 'ordered)
                        'any-order
                      'ordered)))
          (setf (helm-rgfd--session-match-style session) next)
          (helm-rgfd--set-pattern session helm-pattern)
          (helm-rgfd--schedule-refresh session)
          (message "helm-rgfd match style: %s" next))))))
(put 'helm-rgfd-toggle-match-style 'helm-only t)

(defvar helm-rgfd-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map helm-map)
    (define-key map (kbd "C-c o") #'helm-rgfd-run-other-window)
    (define-key map (kbd "C-c m") #'helm-rgfd-toggle-match-style)
    (define-key map (kbd "C-c >") #'helm-rgfd-last-page)
    (define-key map (kbd "C-c <") #'helm-rgfd-first-page)
    (define-key map [remap helm-end-of-buffer] #'helm-rgfd-end-of-buffer)
    (define-key map [remap helm-beginning-of-buffer]
                #'helm-rgfd-beginning-of-buffer)
    map)
  "Keymap used in `helm-rgfd' sessions.")

;;;; The rg and fd tools

(setq helm-rgfd--tools
      (list
       (cons 'rg (helm-rgfd--tool-create
                  :name 'rg :title "Content (rg)"
                  :program #'helm-rgfd--rg-program
                  :args (lambda (pattern hidden _program)
                          (helm-rgfd--rg-args pattern hidden))
                  :separator "\n"
                  :parse #'helm-rgfd--parse-rg
                  :narrow #'helm-rgfd--narrow-rg-buffer
                  :sort-args '("-s" "-t" "\\0" "-k1,1")
                  :extra-args 'helm-rgfd-rg-extra-args
                  :ok-codes '(0 1)
                  :actions '(("Go to line" . helm-rgfd-rg-action)
                             ("Go to line in other window"
                              . helm-rgfd-rg-action-other-window))
                  :other-window #'helm-rgfd-rg-action-other-window
                  :persistent #'helm-rgfd--rg-persistent))
       (cons 'fd (helm-rgfd--tool-create
                  :name 'fd :title "Files (fd)"
                  :program #'helm-rgfd--fd-program
                  :args #'helm-rgfd--fd-args
                  :separator "\0"
                  :parse #'helm-rgfd--parse-fd
                  :narrow #'helm-rgfd--narrow-fd-buffer
                  :sort-args '("-z")
                  :extra-args 'helm-rgfd-fd-extra-args
                  :ok-codes '(0)
                  :actions '(("Find file" . helm-rgfd-fd-action)
                             ("Find file in other window"
                              . helm-rgfd-fd-action-other-window))
                  :other-window #'helm-rgfd-fd-action-other-window
                  :persistent #'helm-rgfd--fd-persistent))))

;;;; Sources and commands

(defun helm-rgfd--make-source (session name)
  "Return the helm source of the tool NAME for SESSION."
  (let ((tool (helm-rgfd--tool name)))
    (cl-list*
     (cons 'helm-rgfd-tool name)
     (cons 'helm-rgfd-session session)
     (helm-make-source (helm-rgfd--tool-title tool) 'helm-source-sync
       :candidates (lambda () (helm-rgfd--candidates session name))
       :match-dynamic t
       :volatile t
       :nohighlight t
       :candidate-number-limit nil
       :header-name (lambda (title) (helm-rgfd--header session name title))
       :action (helm-rgfd--tool-actions tool)
       :persistent-action (lambda (c)
                            (funcall (helm-rgfd--tool-persistent tool) session c))
       :persistent-help "Preview"
       :cleanup (lambda ()
                  (helm-rgfd--session-stop session)
                  (helm-rgfd--kill-previews session))
       :keymap helm-rgfd-map))))

(defun helm-rgfd--make-session (root hidden)
  "Return a session searching ROOT with the installed tools.
HIDDEN non-nil means include hidden and ignored files."
  (let ((programs (cl-loop for name in helm-rgfd-tools
                           for program = (funcall (helm-rgfd--tool-program
                                                   (helm-rgfd--tool name)))
                           when program collect (cons name program))))
    (helm-rgfd--session-create
     :root root :hidden hidden :match-style helm-rgfd-match-style
     :programs programs
     :tools (mapcar #'car programs))))

(defun helm-rgfd--minibuffer-setup ()
  "Configure the helm minibuffer for a `helm-rgfd' session or `helm-resume'.
Installs the buffer-local `post-command-hook', prevents async
`C-g' quit during streaming output (matching `helm-source-async'),
and restarts searches whose buffers were freed on quit."
  (when (and (equal helm-buffer helm-rgfd-buffer)
             (get-buffer helm-buffer))
    (let ((session (assoc-default 'helm-rgfd-session
                                  (car (buffer-local-value
                                        'helm-sources
                                        (get-buffer helm-buffer))))))
      (when (helm-rgfd--session-p session)
        ;; Match `helm-read-from-minibuffer' for async sources: inside its
        ;; dynamic `inhibit-quit' binding, keep C-g delivered as a key event
        ;; to `helm-keyboard-quit' rather than an async quit during floods.
        (setq inhibit-quit t)
        (unless (helm-rgfd--session-active session)
          (setf (helm-rgfd--session-active session) t)
          (when (and (helm-rgfd--search-restartable-p session)
                     (helm-rgfd--session-pattern session))
            (helm-rgfd--set-pattern session
                                    (helm-rgfd--session-pattern session))))
        (add-hook 'post-command-hook
                  (lambda () (helm-rgfd--on-input session))
                  nil t)))))

(add-hook 'helm-minibuffer-set-up-hook #'helm-rgfd--minibuffer-setup)

(defun helm-rgfd--run (root hidden &optional input)
  "Run a `helm-rgfd' session searching ROOT.
HIDDEN non-nil means include hidden and ignored files.  INPUT is
the initial pattern."
  (when (file-remote-p root)
    (user-error "Remote directories are not supported by helm-rgfd"))
  (let* ((session (helm-rgfd--make-session root hidden))
         (tools (helm-rgfd--session-tools session))
         (sources (mapcar (lambda (name) (helm-rgfd--make-source session name))
                          tools)))
    (unless sources
      (user-error "None of the programs of `helm-rgfd-tools' was found"))
    (let ((missing (cl-set-difference helm-rgfd-tools tools)))
      (when missing
        (message "Not found, skipped: %s"
                 (mapconcat #'symbol-name missing ", "))))
    (helm-set-local-variable 'helm-input-idle-delay helm-rgfd-input-idle-delay
                             'helm-allow-mouse helm-rgfd-allow-mouse)
    (unwind-protect
        (helm-rgfd--with-gc-headroom
          (let ((default-directory root))
            (helm :sources sources
                  :buffer helm-rgfd-buffer
                  :prompt (if hidden "rg/fd (all files): " "rg/fd: ")
                  :input input
                  :truncate-lines t)))
      (helm-rgfd--session-stop session)
      (helm-rgfd--kill-previews session))))

;;;###autoload
(defun helm-rgfd (&optional arg)
  "Search file contents with rg and file names with fd, as you type.
Search from the root of the current project, or from
`default-directory' when there is no project.  Files ignored by
.gitignore and similar files, and hidden files, are skipped unless
called with a prefix argument ARG."
  (interactive "P")
  (helm-rgfd--run (helm-rgfd--root) (and arg t)))

;;;###autoload
(defun helm-rgfd-in-directory (directory &optional arg)
  "Run `helm-rgfd' searching DIRECTORY instead of the project root.
With prefix argument ARG, include hidden and ignored files."
  (interactive (list (read-directory-name "Search in directory: " nil nil t)
                     current-prefix-arg))
  (helm-rgfd--run (file-name-as-directory (expand-file-name directory))
                  (and arg t)))

(provide 'helm-rgfd)
;;; helm-rgfd.el ends here
