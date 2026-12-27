;;; helm-rgfd.el --- Search file contents (rg) and file names (fd) in one helm session  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA

;; Author: BooAA <s930054123yaoyao@gmail.com>
;; Maintainer: BooAA <s930054123yaoyao@gmail.com>
;; Version: 0.3.0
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
;; root (or `default-directory' outside a project).  Searching is
;; debounced, stale processes are killed as soon as the input changes,
;; each tool is stopped once it has produced enough candidates, and
;; results are shown while they stream in, so Emacs stays responsive
;; on very large trees.  When the new input only extends the previous
;; one and the previous search was complete, its results are narrowed
;; in Emacs instead of running the tools again.
;;
;; With a prefix argument, hidden files and files ignored by
;; .gitignore and similar files are searched too.
;;
;; Actions: RET on a file name opens it; RET on a content match jumps
;; to the file at that line and column.  C-j previews either without
;; leaving helm.  C-c o opens in another window.
;;
;; See docs/DESIGN.md in the source repository for why the sources
;; are fed by one process driver instead of helm async sources.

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
For example (\"--extension\" \"el\") or (\"--full-path\")."
  :type '(repeat string))

(defcustom helm-rgfd-rg-limit 1000
  "Maximum number of content matches collected for one pattern.
rg is stopped once it has produced that many lines; the source
header then says \"first N\".  rg searches files in parallel, so
which matches make it below the limit varies between runs."
  :type 'natnum)

(defcustom helm-rgfd-fd-limit 500
  "Maximum number of file names collected for one pattern.
fd is stopped once it has produced that many names; the source
header then says \"first N\"."
  :type 'natnum)

(defcustom helm-rgfd-display-limit nil
  "Maximum number of candidates shown per source, or nil for all.
When non-nil, more results may be collected than shown (see
`helm-rgfd-rg-limit' and `helm-rgfd-fd-limit'); the header then
says \"N shown\" and \\<helm-rgfd-map>\\[helm-rgfd-show-more] shows all of them."
  :type '(choice (const :tag "All collected" nil) natnum))

(defcustom helm-rgfd-allow-mouse nil
  "Value of `helm-allow-mouse' in `helm-rgfd' sessions.
Mouse support makes helm build a keymap for every candidate line,
which roughly doubles the cost of each redisplay."
  :type 'boolean)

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
  "When non-nil, narrow complete results instead of searching again.
If the new pattern contains the previous one, both are plain ASCII
strings without regexp operators, and the previous search finished
below its limit, the new results are computed in Emacs from the
previous ones.  This is skipped for a tool whose extra arguments
are set, since they may change what a match is."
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

(defconst helm-rgfd-buffer "*helm rgfd*"
  "Name of the helm buffer used by `helm-rgfd'.")

(defvar helm-rgfd--gc-cons-threshold (* 64 1024 1024)
  "`gc-cons-threshold' while parsing output and redisplaying, or nil.
Parsing a burst of output and re-rendering the helm buffer
allocate a few megabytes; collecting garbage once afterwards is
cheaper than several times in the middle.")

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
  args            ; function (PATTERN HIDDEN) -> argument list
  separator       ; record separator in the output
  parse           ; function (RECORD ROOT PATTERN) -> candidate or nil
  narrow          ; function (CANDIDATES ROOT NEW-PATTERN) -> list or `fail'
  limit           ; symbol of the variable holding the candidate limit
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

(defun helm-rgfd--limit (name)
  "Return the candidate limit of the tool named NAME."
  (symbol-value (helm-rgfd--tool-limit (helm-rgfd--tool name))))

;;;; Data

(cl-defstruct (helm-rgfd--search
               (:constructor helm-rgfd--search-create)
               (:copier nil))
  "One run of a tool for one pattern."
  tool                 ; tool name
  pattern
  process
  stderr-process
  (results nil)        ; candidates, most recent first
  (count 0)
  (partial "")         ; incomplete record from the last output chunk
  (status 'running)    ; running, done, limit, error or stopped
  (error nil)          ; text written to stderr
  (previous nil)       ; candidates shown until this search has some
  (displayed nil)      ; non-nil once some of its results were shown
  (narrowed nil)       ; non-nil if computed from a previous search
  start-time
  first-time
  end-time)

(cl-defstruct (helm-rgfd--session
               (:constructor helm-rgfd--session-create)
               (:copier nil))
  "State shared by the sources of one `helm-rgfd' session."
  root
  hidden
  (tools nil)          ; names of the tools of this session, in order
  (programs nil)       ; alist (NAME . PROGRAM)
  (pattern nil)        ; pattern of the current searches
  (searches nil)       ; alist (NAME . `helm-rgfd--search')
  (timer nil)          ; pending refresh timer
  (timer-time nil)     ; when it fires
  (dirty nil)          ; new results not displayed yet
  (last-refresh nil)
  (refreshed-pattern nil)
  (previews nil)       ; buffers opened by the persistent action
  (display-limit nil)  ; candidates shown per source, nil for all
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

(defmacro helm-rgfd--with-gc-headroom (&rest body)
  "Run BODY with `gc-cons-threshold' raised to `helm-rgfd--gc-cons-threshold'."
  (declare (indent 0) (debug t))
  `(let ((gc-cons-threshold (if helm-rgfd--gc-cons-threshold
                                (max gc-cons-threshold
                                     helm-rgfd--gc-cons-threshold)
                              gc-cons-threshold)))
     ,@body))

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
   '("--color=never" "--print0" "--type" "f" "--type" "l")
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

(defun helm-rgfd--parse-rg (record root &optional _pattern)
  "Parse one rg output RECORD for a search in ROOT.
RECORD is \"PATH\\0LINE:COLUMN:TEXT\", possibly with ANSI colors
around matches.  Return a candidate (DISPLAY . (FILE LINE COLUMN))
with FILE absolute, or nil if RECORD cannot be parsed."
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
                 (text (substring rest offset)))
            (when (string-suffix-p "\r" text)
              (setq text (substring text 0 -1)))
            (helm-rgfd--rg-candidate
             rel line col text
             (mapcar (lambda (s) (cons (- (car s) offset) (- (cdr s) offset)))
                     (cdr parsed))
             root)))))))

(defun helm-rgfd--highlight-literal (string pattern)
  "Return a copy of STRING with occurrences of PATTERN highlighted.
PATTERN is matched literally, case-insensitively unless it contains
an upper case letter.  Nothing is highlighted when PATTERN contains
regexp operators other than \".\", because rg and fd regexps cannot
be translated to Emacs regexps exactly."
  (let ((s (copy-sequence string)))
    (when (and (> (length pattern) 0)
               (not (string-match-p "[][*+?^$(){}|\\]" pattern)))
      (let ((case-fold-search (not (let ((case-fold-search nil))
                                     (string-match-p "[[:upper:]]" pattern))))
            (re (regexp-quote pattern))
            (start 0))
        (while (and (< start (length s)) (string-match re s start))
          (add-face-text-property (match-beginning 0) (match-end 0)
                                  'helm-rgfd-match nil s)
          (setq start (max (1+ start) (match-end 0))))))
    s))

(defun helm-rgfd--parse-fd (record root pattern)
  "Parse one fd output RECORD (a file name) for a search in ROOT.
PATTERN is highlighted in the base name when it is a plain string.
Return a candidate (DISPLAY . FILE) with FILE absolute, or nil."
  (unless (string-empty-p record)
    (let* ((rel (helm-rgfd--relative record))
           (dir (file-name-directory rel))
           (base (file-name-nondirectory rel)))
      (cons (concat (if dir (propertize dir 'face 'helm-rgfd-directory) "")
                    (helm-rgfd--highlight-literal base pattern))
            (concat root rel)))))

(defun helm-rgfd--parse (search record root)
  "Parse RECORD of SEARCH run in ROOT into a candidate, or return nil."
  (funcall (helm-rgfd--tool-parse (helm-rgfd--tool (helm-rgfd--search-tool search)))
           record root (helm-rgfd--search-pattern search)))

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

(defun helm-rgfd--narrow-rg (candidates root pattern)
  "Return the CANDIDATES of a rg search that also match PATTERN.
The candidates come from a complete search in ROOT for a string
that PATTERN contains.  Return `fail' if that cannot be done
exactly, for example for truncated lines."
  (catch 'fail
    (let (result)
      (dolist (cand candidates)
        (let* ((disp (car cand))
               (lpos (text-property-any 0 (length disp)
                                        'face 'helm-rgfd-line-number disp))
               (tpos (and lpos (string-search ":" disp lpos)))
               (text (and tpos (substring-no-properties disp (1+ tpos)))))
          (unless text (throw 'fail 'fail))
          (when (string-match-p helm-rgfd--truncated-regexp text)
            (throw 'fail 'fail))
          (let ((spans (helm-rgfd--literal-spans text pattern)))
            (when spans
              (pcase-let ((`(,file ,line ,_col) (cdr cand)))
                (push (helm-rgfd--rg-candidate
                       (file-relative-name file root) line
                       (1+ (string-bytes (substring text 0 (caar spans))))
                       text spans root)
                      result))))))
      (nreverse result))))

(defun helm-rgfd--narrow-fd (candidates root pattern)
  "Return the CANDIDATES of a fd search that also match PATTERN.
The candidates come from a complete search in ROOT for a string
that PATTERN contains.  fd matches the base name."
  (catch 'fail
    (let (result)
      (dolist (cand candidates)
        (let* ((rel (substring-no-properties (car cand)))
               (base (file-name-nondirectory rel)))
          (when (string-empty-p base) (throw 'fail 'fail))
          (when (helm-rgfd--literal-spans base pattern)
            (push (helm-rgfd--parse-fd rel root pattern) result))))
      (nreverse result))))

(defun helm-rgfd--narrowable-p (search pattern)
  "Return non-nil if PATTERN results can be computed from SEARCH's."
  (and helm-rgfd-narrow
       search
       (eq (helm-rgfd--search-status search) 'done)
       (< (helm-rgfd--search-count search)
          (helm-rgfd--limit (helm-rgfd--search-tool search)))
       (null (symbol-value (helm-rgfd--tool-extra-args
                            (helm-rgfd--tool (helm-rgfd--search-tool search)))))
       ;; A ripgrep configuration file may change what matches.
       (not (and (eq (helm-rgfd--search-tool search) 'rg)
                 (getenv "RIPGREP_CONFIG_PATH")))
       (helm-rgfd--literal-p (helm-rgfd--search-pattern search))
       (helm-rgfd--literal-p pattern)
       (string-search (helm-rgfd--search-pattern search) pattern)))

(defun helm-rgfd--narrow-search (session search pattern)
  "Return a finished search for PATTERN computed from SEARCH, or nil.
SESSION is the session of SEARCH."
  (let* ((name (helm-rgfd--search-tool search))
         (cands (funcall (helm-rgfd--tool-narrow (helm-rgfd--tool name))
                         (reverse (helm-rgfd--search-results search))
                         (helm-rgfd--session-root session)
                         pattern)))
    (unless (eq cands 'fail)
      (let ((now (float-time)))
        (helm-rgfd--search-create
         :tool name :pattern pattern :status 'done :narrowed t
         :results (reverse cands) :count (length cands)
         :start-time now :first-time (and cands now) :end-time now)))))

;;;; Processes

(defun helm-rgfd--stop-search (search &optional status)
  "Stop the processes of SEARCH.
If SEARCH is still running, set its status to STATUS (default
`stopped')."
  (when search
    (when (eq (helm-rgfd--search-status search) 'running)
      (setf (helm-rgfd--search-status search) (or status 'stopped)))
    (let ((proc (helm-rgfd--search-process search))
          (err (helm-rgfd--search-stderr-process search)))
      (when (processp proc)
        (set-process-filter proc #'ignore)
        (set-process-sentinel proc #'ignore)
        (delete-process proc))
      (when (processp err)
        (set-process-filter err #'ignore)
        (delete-process err)))))

(defun helm-rgfd--candidate-key< (a b)
  "Return non-nil if candidate A sorts before candidate B.
Content matches sort by file, line and column, file names by name."
  (let ((ra (cdr a)) (rb (cdr b)))
    (if (consp ra)
        (or (string< (car ra) (car rb))
            (and (string= (car ra) (car rb))
                 (or (< (nth 1 ra) (nth 1 rb))
                     (and (= (nth 1 ra) (nth 1 rb))
                          (< (nth 2 ra) (nth 2 rb))))))
      (string< ra rb))))

(defun helm-rgfd--sort-results (search)
  "Sort the results of the finished SEARCH, so every run shows them alike.
rg and fd work in parallel and print in a different order each time."
  (setf (helm-rgfd--search-results search)
        ;; Results are kept most recent first.
        (nreverse (sort (helm-rgfd--search-results search)
                        #'helm-rgfd--candidate-key<))))

(defun helm-rgfd--add-record (session search record)
  "Add RECORD to the results of SEARCH in SESSION.
Stop SEARCH when it reaches its limit."
  (let ((cand (helm-rgfd--parse search record
                                (helm-rgfd--session-root session))))
    (when cand
      (push cand (helm-rgfd--search-results search))
      (when (>= (cl-incf (helm-rgfd--search-count search))
                (helm-rgfd--limit (helm-rgfd--search-tool search)))
        (helm-rgfd--stop-search search 'limit)
        (helm-rgfd--sort-results search)
        (setf (helm-rgfd--search-end-time search) (float-time))))))

(defun helm-rgfd--filter (session search proc output)
  "Process filter for PROC of SEARCH in SESSION receiving OUTPUT."
  (when (and (eq proc (helm-rgfd--search-process search))
             (eq (helm-rgfd--search-status search) 'running))
    (helm-rgfd--with-gc-headroom
      (let* ((partial (helm-rgfd--search-partial search))
             (data (if (string-empty-p partial) output (concat partial output)))
             (sep (helm-rgfd--tool-separator
                   (helm-rgfd--tool (helm-rgfd--search-tool search))))
             (start 0)
             end)
        (while (and (eq (helm-rgfd--search-status search) 'running)
                    (setq end (string-search sep data start)))
          (helm-rgfd--add-record session search (substring data start end))
          (setq start (1+ end)))
        (setf (helm-rgfd--search-partial search)
              (if (eq (helm-rgfd--search-status search) 'running)
                  (substring data start)
                ""))
        (when (and (> (helm-rgfd--search-count search) 0)
                   (null (helm-rgfd--search-first-time search)))
          (setf (helm-rgfd--search-first-time search) (float-time)))
        (helm-rgfd--schedule-refresh session)))))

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
    (when (eq (helm-rgfd--search-status search) 'running)
      (let ((rest (helm-rgfd--search-partial search)))
        (setf (helm-rgfd--search-partial search) "")
        (unless (string-empty-p rest)
          (helm-rgfd--add-record session search rest)))
      (when (eq (helm-rgfd--search-status search) 'running)
        (let ((code (process-exit-status proc))
              (tool (helm-rgfd--tool (helm-rgfd--search-tool search))))
          ;; `done' means complete: only a normal exit qualifies (rg
          ;; also exits with 2 after errors such as unreadable files,
          ;; having searched everything else).  A process killed by a
          ;; signal is an error even if it printed results, so its
          ;; results are never narrowed as if they were complete.
          (setf (helm-rgfd--search-status search)
                (if (and (eq (process-status proc) 'exit)
                         (or (memq code (helm-rgfd--tool-ok-codes tool))
                             (and (eq (helm-rgfd--search-tool search) 'rg)
                                  (= code 2)
                                  (> (helm-rgfd--search-count search) 0))))
                    'done
                  'error))
          (helm-rgfd--sort-results search)
          (when (and (eq (helm-rgfd--search-status search) 'error)
                     (helm-rgfd--session-active session))
            ;; With no candidates helm shows no source header, so
            ;; show the error (e.g. an invalid regexp) in the echo area.
            (message "%s" (format "%s: %s" (helm-rgfd--search-tool search)
                                  (helm-rgfd--status-string search))))))
      (setf (helm-rgfd--search-end-time search) (float-time)))
    (setf (helm-rgfd--session-dirty session) t)
    (helm-rgfd--schedule-refresh session)))

(defun helm-rgfd--start-search (session name pattern previous)
  "Start the tool NAME searching PATTERN for SESSION; return the search.
PREVIOUS is the search it replaces, whose visible candidates are
shown until the new one has results."
  (let* ((tool (helm-rgfd--tool name))
         (search (helm-rgfd--search-create
                  :tool name :pattern pattern :start-time (float-time)
                  :previous (and previous
                                 (helm-rgfd--search-visible previous))))
         (program (helm-rgfd--program session name))
         (args (funcall (helm-rgfd--tool-args tool) pattern
                        (helm-rgfd--session-hidden session) program))
         (default-directory (helm-rgfd--session-root session))
         (process-environment (cons "TERM=dumb" process-environment))
         ;; Read output as soon as it arrives (no adaptive delays).
         (process-adaptive-read-buffering nil))
    (condition-case err
        (let* ((stderr (make-pipe-process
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
                        :buffer nil
                        :command (cons program args)
                        :connection-type 'pipe
                        :noquery t
                        :coding 'utf-8-unix
                        :stderr stderr
                        :filter (lambda (proc out)
                                  (helm-rgfd--filter session search proc out))
                        :sentinel (lambda (proc event)
                                    (helm-rgfd--sentinel
                                     session search proc event))))))
          (setf (helm-rgfd--search-process search) proc))
      (error
       (helm-rgfd--stop-search search)
       (setf (helm-rgfd--search-status search) 'error
             (helm-rgfd--search-error search) (error-message-string err))))
    search))

(defun helm-rgfd--stop-searches (session &optional status)
  "Stop the searches of SESSION, marking running ones with STATUS."
  (dolist (search (helm-rgfd--all-searches session))
    (helm-rgfd--stop-search search status)))

(defun helm-rgfd--set-pattern (session pattern)
  "Make SESSION search PATTERN, stopping the current searches."
  ;; Helm computes candidates inside `while-no-input'; never let an
  ;; input event interrupt us between starting a process and
  ;; recording it.
  (let ((inhibit-quit t)
        (long-enough (>= (length pattern) helm-rgfd-min-input-length)))
    (helm-rgfd--stop-searches session)
    (setf (helm-rgfd--session-pattern session) pattern
          (helm-rgfd--session-display-limit session) helm-rgfd-display-limit)
    (setf (helm-rgfd--session-searches session)
          (mapcar
           (lambda (name)
             (let ((old (helm-rgfd--search-of session name)))
               (cons name
                     (and long-enough
                          (helm-rgfd--program session name)
                          (or (and (helm-rgfd--narrowable-p old pattern)
                                   (helm-rgfd--narrow-search session old pattern))
                              (helm-rgfd--start-search
                               session name pattern old))))))
           (helm-rgfd--session-tools session)))
    ;; Narrowed or empty results produce no process output that would
    ;; trigger a redisplay; make sure they get shown even if helm's own
    ;; update is interrupted by input.
    (when (helm-rgfd--all-finished-p session)
      (helm-rgfd--schedule-refresh session))))

(defun helm-rgfd--search-restartable-p (session)
  "Return non-nil if a search of SESSION was stopped before finishing."
  (cl-some (lambda (s) (eq (helm-rgfd--search-status s) 'stopped))
           (helm-rgfd--all-searches session)))

(defun helm-rgfd--session-stop (session)
  "End SESSION: stop its processes and timer."
  (setf (helm-rgfd--session-active session) nil)
  (helm-rgfd--stop-searches session)
  (when (timerp (helm-rgfd--session-timer session))
    (cancel-timer (helm-rgfd--session-timer session)))
  (setf (helm-rgfd--session-timer session) nil))

(defun helm-rgfd--kill-previews (session)
  "Kill the preview buffers of SESSION that are no longer needed."
  (when helm-rgfd-kill-preview-buffers
    (dolist (buf (helm-rgfd--session-previews session))
      (when (and (buffer-live-p buf)
                 (not (buffer-modified-p buf))
                 (not (get-buffer-window buf t)))
        (kill-buffer buf))))
  (setf (helm-rgfd--session-previews session) nil))

;;;; Display

(defun helm-rgfd--search-visible (search)
  "Return the candidates to display for SEARCH, in display order."
  (cond ((null search) nil)
        ((> (helm-rgfd--search-count search) 0)
         (reverse (helm-rgfd--search-results search)))
        ((eq (helm-rgfd--search-status search) 'running)
         (helm-rgfd--search-previous search))))

(defun helm-rgfd--displayed (session name)
  "Return the candidates of the tool NAME that SESSION shows."
  (let ((all (helm-rgfd--search-visible (helm-rgfd--search-of session name)))
        (cap (helm-rgfd--session-display-limit session)))
    (if (and cap (nthcdr cap all))
        (seq-take all cap)
      all)))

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
  (let ((n (helm-rgfd--search-count search)))
    (pcase (helm-rgfd--search-status search)
      ('running (if (and (= n 0) (helm-rgfd--search-previous search))
                    "updating..."
                  (format "%d..." n)))
      ('done (format "%d" n))
      ('limit (format "first %d" n))
      ('stopped (format "%d, stopped" n))
      ('error (format "%s%s"
                      (if (> n 0) (format "%d, " n) "")
                      (let ((msg (string-trim
                                  (or (helm-rgfd--search-error search) ""))))
                        (if (string-empty-p msg)
                            "error"
                          (car (split-string msg "\n")))))))))

(defun helm-rgfd--header (session name title)
  "Return the header of the source TITLE of the tool NAME in SESSION."
  (let* ((search (helm-rgfd--search-of session name))
         (cap (helm-rgfd--session-display-limit session))
         (hidden-count (and search cap
                            (> (helm-rgfd--search-count search) cap))))
    (concat title
            (if (eq name (car (helm-rgfd--session-tools session)))
                (format " in %s%s"
                        (abbreviate-file-name (helm-rgfd--session-root session))
                        (if (helm-rgfd--session-hidden session)
                            " (with hidden and ignored files)"
                          ""))
              "")
            (if search
                (propertize (format "  [%s%s]" (helm-rgfd--status-string search)
                                    (if hidden-count
                                        (format ", %d shown" cap)
                                      ""))
                            'face 'helm-rgfd-status)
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
  "Return non-nil if no search of SESSION is running."
  (not (cl-some (lambda (s) (eq (helm-rgfd--search-status s) 'running))
                (helm-rgfd--all-searches session))))

(defun helm-rgfd--schedule-refresh (session &optional min-delay)
  "Arrange for the helm buffer of SESSION to show new results soon.
The first results of a search, and the final results once all
searches are finished, are shown after
`helm-rgfd-first-refresh-delay'; others at most every
`helm-rgfd-refresh-interval'.  Wait at least MIN-DELAY seconds."
  (setf (helm-rgfd--session-dirty session) t)
  (when (helm-rgfd--session-active session)
    (let* ((now (float-time))
           (last (helm-rgfd--session-last-refresh session))
           (delay (if (or (null last)
                          (helm-rgfd--first-results-pending-p session)
                          (helm-rgfd--all-finished-p session))
                      helm-rgfd-first-refresh-delay
                    (max helm-rgfd-first-refresh-delay
                         (- (+ last helm-rgfd-refresh-interval) now))))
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
                         (= (length old) (length new))
                         (cl-every #'eq old new)))))

(defun helm-rgfd--own-session-p (session)
  "Return non-nil if the current helm session is SESSION."
  (and helm-alive-p
       (equal helm-buffer helm-rgfd-buffer)
       (get-buffer helm-buffer)
       (eq session (assoc-default 'helm-rgfd-session
                                  (car (buffer-local-value
                                        'helm-sources (get-buffer helm-buffer)))))))

(defun helm-rgfd--refresh (session)
  "Redisplay the results of SESSION, keeping the selected candidate."
  (when (timerp (helm-rgfd--session-timer session))
    (cancel-timer (helm-rgfd--session-timer session)))
  (setf (helm-rgfd--session-timer session) nil)
  (when (and (helm-rgfd--session-active session)
             (helm-rgfd--session-dirty session)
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
        (let* ((real (and (not (helm-rgfd--selection-at-top-p))
                          (helm-get-selection)))
               (preselect (and real
                               (lambda ()
                                 (goto-char (or (helm-rgfd--find-candidate real)
                                                (point-min)))))))
          ;; `helm-sources' is local to the helm buffer.
          (let ((matches (with-current-buffer helm-buffer
                           (helm-rgfd--refresh-matches session))))
            (if (and matches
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

(defun helm-rgfd--on-input (session)
  "Stop the searches of SESSION as soon as the minibuffer input changes.
Run from `post-command-hook' in the helm minibuffer."
  (when (and (helm-rgfd--session-active session)
             (not (helm-action-window)))
    (let ((input (minibuffer-contents-no-properties)))
      (cond ((not (equal input (helm-rgfd--session-pattern session)))
             (helm-rgfd--stop-searches session))
            ;; Input changed and came back before helm updated: restart.
            ((and (equal input helm-pattern)
                  (helm-rgfd--search-restartable-p session))
             (helm-rgfd--set-pattern session input)
             (helm-rgfd--schedule-refresh session))))))

;;;; Actions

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

(defun helm-rgfd-show-more ()
  "Show all collected candidates, not only `helm-rgfd-display-limit'."
  (interactive)
  (with-helm-alive-p
    (let ((session (assoc-default 'helm-rgfd-session (helm-get-current-source))))
      (when session
        (setf (helm-rgfd--session-display-limit session) nil
              (helm-rgfd--session-dirty session) t)
        (helm-rgfd--refresh session)))))
(put 'helm-rgfd-show-more 'helm-only t)

(defvar helm-rgfd-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map helm-map)
    (define-key map (kbd "C-c o") #'helm-rgfd-run-other-window)
    (define-key map (kbd "C-c +") #'helm-rgfd-show-more)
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
                  :narrow #'helm-rgfd--narrow-rg
                  :limit 'helm-rgfd-rg-limit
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
                  :narrow #'helm-rgfd--narrow-fd
                  :limit 'helm-rgfd-fd-limit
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
       :candidate-number-limit (max 1 (helm-rgfd--limit name))
       :header-name (lambda (title) (helm-rgfd--header session name title))
       :action (helm-rgfd--tool-actions tool)
       :persistent-action (lambda (c)
                            (funcall (helm-rgfd--tool-persistent tool) session c))
       :persistent-help "Preview"
       :cleanup (lambda () (helm-rgfd--session-stop session))
       :keymap helm-rgfd-map))))

(defun helm-rgfd--make-session (root hidden)
  "Return a session searching ROOT with the installed tools.
HIDDEN non-nil means include hidden and ignored files."
  (let ((programs (cl-loop for name in helm-rgfd-tools
                           for program = (funcall (helm-rgfd--tool-program
                                                   (helm-rgfd--tool name)))
                           when program collect (cons name program))))
    (helm-rgfd--session-create
     :root root :hidden hidden :programs programs
     :tools (mapcar #'car programs)
     :display-limit helm-rgfd-display-limit)))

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
        (minibuffer-with-setup-hook
            (lambda ()
              (add-hook 'post-command-hook
                        (lambda () (helm-rgfd--on-input session))
                        nil t))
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
