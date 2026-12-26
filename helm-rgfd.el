;;; helm-rgfd.el --- Search file contents (rg) and file names (fd) in one helm session  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA

;; Author: BooAA <s930054123yaoyao@gmail.com>
;; Maintainer: BooAA <s930054123yaoyao@gmail.com>
;; Version: 0.1.0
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
;; on very large trees.
;;
;; With a prefix argument, hidden files and files ignored by
;; .gitignore and similar files are searched too.
;;
;; Actions: RET on a file name opens it; RET on a content match jumps
;; to the file at that line and column.  C-j previews either without
;; leaving helm.  C-c o opens in another window.
;;
;; See docs/DESIGN.md in the source repository for why the two
;; sources are fed by one process driver instead of two helm async
;; sources.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'project)
(require 'helm)
(require 'helm-utils)

;;;; Customization

(defgroup helm-rgfd nil
  "Search file contents with rg and file names with fd in one helm session."
  :group 'helm
  :prefix "helm-rgfd-")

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

(defcustom helm-rgfd-rg-limit 300
  "Maximum number of content matches collected for one pattern.
rg is stopped once it has produced that many lines."
  :type 'natnum)

(defcustom helm-rgfd-fd-limit 200
  "Maximum number of file names collected for one pattern.
fd is stopped once it has produced that many names."
  :type 'natnum)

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

;;;; Data

(cl-defstruct (helm-rgfd--search
               (:constructor helm-rgfd--search-create)
               (:copier nil))
  "One run of rg or fd for one pattern."
  tool                 ; `rg' or `fd'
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
  start-time
  first-time
  end-time)

(cl-defstruct (helm-rgfd--session
               (:constructor helm-rgfd--session-create)
               (:copier nil))
  "State shared by the two sources of one `helm-rgfd' session."
  root
  hidden
  rg-program
  fd-program
  (pattern nil)        ; pattern of the current searches
  (rg nil)             ; current `helm-rgfd--search' of each tool
  (fd nil)
  (timer nil)          ; pending refresh timer
  (timer-time nil)     ; when it fires
  (dirty nil)          ; new results not displayed yet
  (last-refresh nil)
  (refreshed-pattern nil)
  (previews nil)       ; buffers opened by the persistent action
  (active t))

(defun helm-rgfd--search-of (session tool)
  "Return the current search of TOOL in SESSION."
  (if (eq tool 'rg)
      (helm-rgfd--session-rg session)
    (helm-rgfd--session-fd session)))

(defun helm-rgfd--limit (tool)
  "Return the candidate limit of TOOL."
  (if (eq tool 'rg) helm-rgfd-rg-limit helm-rgfd-fd-limit))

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

(defun helm-rgfd--rg-args (pattern hidden)
  "Return the rg arguments searching PATTERN.
HIDDEN non-nil means search hidden and ignored files too."
  (append
   '("--no-heading" "--line-number" "--column" "--null"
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

(defun helm-rgfd--fd-args (pattern hidden)
  "Return the fd arguments searching PATTERN.
HIDDEN non-nil means search hidden and ignored files too."
  (append
   '("--color=never" "--print0" "--type" "f" "--type" "l")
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
        (let ((seg (substring string pos (match-beginning 0)))
              (codes (match-string 1 string)))
          (push seg parts)
          (setq len (+ len (length seg)))
          (if (member codes '("" "0"))
              (when start
                (when (> len start) (push (cons start len) spans))
                (setq start nil))
            (unless start (setq start len)))
          (setq pos (match-end 0))))
      (let ((seg (substring string pos)))
        (push seg parts)
        (setq len (+ len (length seg))))
      (when (and start (> len start))
        (push (cons start len) spans))
      (cons (apply #'concat (nreverse parts)) (nreverse spans)))))

(defun helm-rgfd--relative (file)
  "Return FILE without a leading \"./\"."
  (if (string-prefix-p "./" file) (substring file 2) file))

(defun helm-rgfd--parse-rg (record root)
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
            (dolist (span (cdr parsed))
              (let ((beg (- (car span) offset))
                    (end (min (- (cdr span) offset) (length text))))
                (when (and (>= beg 0) (> end beg))
                  (add-face-text-property beg end 'helm-rgfd-match nil text))))
            (cons (concat (propertize rel 'face 'helm-rgfd-file)
                          ":"
                          (propertize (number-to-string line)
                                      'face 'helm-rgfd-line-number)
                          ":" text)
                  (list (expand-file-name rel root) line col))))))))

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
            (expand-file-name rel root)))))

(defun helm-rgfd--parse (search record root)
  "Parse RECORD of SEARCH run in ROOT into a candidate, or return nil."
  (if (eq (helm-rgfd--search-tool search) 'rg)
      (helm-rgfd--parse-rg record root)
    (helm-rgfd--parse-fd record root (helm-rgfd--search-pattern search))))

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
        (delete-process err)))))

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
        (setf (helm-rgfd--search-end-time search) (float-time))))))

(defun helm-rgfd--filter (session search proc output)
  "Process filter for PROC of SEARCH in SESSION receiving OUTPUT."
  (when (and (eq proc (helm-rgfd--search-process search))
             (eq (helm-rgfd--search-status search) 'running))
    (let* ((data (concat (helm-rgfd--search-partial search) output))
           (sep (if (eq (helm-rgfd--search-tool search) 'rg) "\n" "\0"))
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
      (helm-rgfd--schedule-refresh session))))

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
              (tool (helm-rgfd--search-tool search)))
          (setf (helm-rgfd--search-status search)
                (if (or (and (eq (process-status proc) 'exit)
                             (or (= code 0) (and (eq tool 'rg) (= code 1))))
                        ;; rg exits with 2 after errors such as unreadable
                        ;; files even when it found matches.
                        (> (helm-rgfd--search-count search) 0))
                    'done
                  'error))))
      (setf (helm-rgfd--search-end-time search) (float-time)))
    (setf (helm-rgfd--session-dirty session) t)
    (helm-rgfd--schedule-refresh session)))

(defun helm-rgfd--start-search (session tool pattern previous)
  "Start TOOL searching PATTERN for SESSION and return the search.
PREVIOUS is the search it replaces, whose visible candidates are
shown until the new one has results."
  (let* ((search (helm-rgfd--search-create
                  :tool tool :pattern pattern :start-time (float-time)
                  :previous (and previous
                                 (helm-rgfd--search-visible previous))))
         (root (helm-rgfd--session-root session))
         (hidden (helm-rgfd--session-hidden session))
         (program (if (eq tool 'rg)
                      (helm-rgfd--session-rg-program session)
                    (helm-rgfd--session-fd-program session)))
         (args (if (eq tool 'rg)
                   (helm-rgfd--rg-args pattern hidden)
                 (helm-rgfd--fd-args pattern hidden)))
         (default-directory root)
         (process-environment (cons "TERM=dumb" process-environment)))
    (condition-case err
        (let* ((stderr (make-pipe-process
                        :name (format "helm-rgfd-%s-stderr" tool)
                        :buffer nil :noquery t
                        :coding 'utf-8-unix
                        :filter (lambda (_proc out)
                                  (setf (helm-rgfd--search-error search)
                                        (concat (helm-rgfd--search-error search)
                                                out)))
                        :sentinel #'ignore))
               (proc (progn
                       (setf (helm-rgfd--search-stderr-process search) stderr)
                       (make-process
                        :name (format "helm-rgfd-%s" tool)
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
  (helm-rgfd--stop-search (helm-rgfd--session-rg session) status)
  (helm-rgfd--stop-search (helm-rgfd--session-fd session) status))

(defun helm-rgfd--set-pattern (session pattern)
  "Make SESSION search PATTERN, stopping the current searches."
  ;; Helm computes candidates inside `while-no-input'; never let an
  ;; input event interrupt us between starting a process and
  ;; recording it.
  (let ((inhibit-quit t)
        (long-enough (>= (length pattern) helm-rgfd-min-input-length)))
    (helm-rgfd--stop-searches session)
    (setf (helm-rgfd--session-pattern session) pattern)
    (setf (helm-rgfd--session-rg session)
          (and long-enough (helm-rgfd--session-rg-program session)
               (helm-rgfd--start-search session 'rg pattern
                                        (helm-rgfd--session-rg session))))
    (setf (helm-rgfd--session-fd session)
          (and long-enough (helm-rgfd--session-fd-program session)
               (helm-rgfd--start-search session 'fd pattern
                                        (helm-rgfd--session-fd session))))))

(defun helm-rgfd--search-restartable-p (session)
  "Return non-nil if a search of SESSION was stopped before finishing."
  (cl-some (lambda (s) (and s (eq (helm-rgfd--search-status s) 'stopped)))
           (list (helm-rgfd--session-rg session)
                 (helm-rgfd--session-fd session))))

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

(defun helm-rgfd--candidates (session tool)
  "Return the candidates of TOOL for the current pattern of SESSION.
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
    (helm-rgfd--search-visible (helm-rgfd--search-of session tool))))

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

(defun helm-rgfd--header (session tool name)
  "Return the header of the TOOL source named NAME in SESSION."
  (let ((search (helm-rgfd--search-of session tool)))
    (concat name
            (if (eq tool 'rg)
                (format " in %s%s"
                        (abbreviate-file-name (helm-rgfd--session-root session))
                        (if (helm-rgfd--session-hidden session)
                            " (with hidden and ignored files)"
                          ""))
              "")
            (if search
                (propertize (format "  [%s]" (helm-rgfd--status-string search))
                            'face 'helm-rgfd-status)
              ""))))

(defun helm-rgfd--first-results-pending-p (session)
  "Return non-nil if a search of SESSION has results never shown yet."
  (cl-some (lambda (s)
             (and s (> (helm-rgfd--search-count s) 0)
                  (not (helm-rgfd--search-displayed s))))
           (list (helm-rgfd--session-rg session)
                 (helm-rgfd--session-fd session))))

(defun helm-rgfd--schedule-refresh (session)
  "Arrange for the helm buffer of SESSION to show new results soon.
The first results of a search are shown after
`helm-rgfd-first-refresh-delay'; later ones at most every
`helm-rgfd-refresh-interval'."
  (setf (helm-rgfd--session-dirty session) t)
  (when (helm-rgfd--session-active session)
    (let* ((now (float-time))
           (last (helm-rgfd--session-last-refresh session))
           (delay (if (or (null last)
                          (helm-rgfd--first-results-pending-p session))
                      helm-rgfd-first-refresh-delay
                    (max helm-rgfd-first-refresh-delay
                         (- (+ last helm-rgfd-refresh-interval) now))))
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
           collect (let ((tool (assoc-default 'helm-rgfd-tool src)))
                     (and tool (helm-rgfd--search-visible
                                (helm-rgfd--search-of session tool))))))

(defun helm-rgfd--refresh (session)
  "Redisplay the results of SESSION, keeping the selected candidate."
  (setf (helm-rgfd--session-timer session) nil)
  (when (and (helm-rgfd--session-active session)
             (helm-rgfd--session-dirty session)
             helm-alive-p
             (equal helm-buffer helm-rgfd-buffer)
             (get-buffer-window helm-buffer 'visible)
             (equal helm-pattern (helm-rgfd--session-pattern session)))
    (if (or helm-in-persistent-action
            helm-suspend-update-flag
            (helm-action-window))
        ;; Try again later.
        (helm-rgfd--schedule-refresh session)
      ;; When the input is ahead of `helm-pattern' helm is about to
      ;; update on its own.
      (when (equal (helm-rgfd--minibuffer-input) helm-pattern)
        (setf (helm-rgfd--session-dirty session) nil
              (helm-rgfd--session-last-refresh session) (float-time)
              (helm-rgfd--session-refreshed-pattern session)
              (helm-rgfd--session-pattern session))
        (dolist (search (list (helm-rgfd--session-rg session)
                              (helm-rgfd--session-fd session)))
          (when (and search (> (helm-rgfd--search-count search) 0))
            (setf (helm-rgfd--search-displayed search) t)))
        (let* ((real (and (not (helm-rgfd--selection-at-top-p))
                          (helm-get-selection)))
               (preselect (and real
                               (lambda ()
                                 (goto-char (or (helm-rgfd--find-candidate real)
                                                (point-min)))))))
          ;; Pass the candidates ourselves: helm would otherwise compute
          ;; them inside `while-no-input' and silently skip the redisplay
          ;; when an input event is pending.
          (helm-update preselect nil (helm-rgfd--refresh-matches session)))))))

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
  (dolist (cand (helm-marked-candidates))
    (helm-rgfd--visit-match cand #'find-file-other-window)))

(defun helm-rgfd-fd-action (_candidate)
  "Open the selected files; the last one is shown."
  (dolist (file (helm-marked-candidates))
    (find-file file)))

(defun helm-rgfd-fd-action-other-window (_candidate)
  "Open the selected files in another window."
  (dolist (file (helm-marked-candidates))
    (find-file-other-window file)))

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
    (helm-exit-and-execute-action
     (if (eq (assoc-default 'helm-rgfd-tool (helm-get-current-source)) 'rg)
         #'helm-rgfd-rg-action-other-window
       #'helm-rgfd-fd-action-other-window))))
(put 'helm-rgfd-run-other-window 'helm-only t)

(defvar helm-rgfd-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map helm-map)
    (define-key map (kbd "C-c o") #'helm-rgfd-run-other-window)
    map)
  "Keymap used in `helm-rgfd' sessions.")

;;;; Sources and commands

(defun helm-rgfd--make-source (session tool)
  "Return the helm source of TOOL for SESSION."
  (let ((rg (eq tool 'rg)))
    (cons
     (cons 'helm-rgfd-tool tool)
     (helm-make-source (if rg "Content (rg)" "Files (fd)") 'helm-source-sync
       :candidates (lambda () (helm-rgfd--candidates session tool))
       :match-dynamic t
       :volatile t
       :nohighlight t
       :candidate-number-limit (max 1 (helm-rgfd--limit tool))
       :header-name (lambda (name) (helm-rgfd--header session tool name))
       :action (if rg
                   '(("Go to line" . helm-rgfd-rg-action)
                     ("Go to line in other window"
                      . helm-rgfd-rg-action-other-window))
                 '(("Find file" . helm-rgfd-fd-action)
                   ("Find file in other window"
                    . helm-rgfd-fd-action-other-window)))
       :persistent-action (if rg
                              (lambda (c) (helm-rgfd--rg-persistent session c))
                            (lambda (c) (helm-rgfd--fd-persistent session c)))
       :persistent-help "Preview"
       :cleanup (lambda () (helm-rgfd--session-stop session))
       :keymap helm-rgfd-map))))

(defun helm-rgfd--run (root hidden &optional input)
  "Run a `helm-rgfd' session searching ROOT.
HIDDEN non-nil means include hidden and ignored files.  INPUT is
the initial pattern."
  (when (file-remote-p root)
    (user-error "Remote directories are not supported by helm-rgfd"))
  (let* ((rg (helm-rgfd--rg-program))
         (fd (helm-rgfd--fd-program))
         (session (helm-rgfd--session-create
                   :root root :hidden hidden :rg-program rg :fd-program fd))
         (sources (delq nil (list (and rg (helm-rgfd--make-source session 'rg))
                                  (and fd (helm-rgfd--make-source session 'fd))))))
    (unless sources
      (user-error "Neither rg nor fd was found in `exec-path'"))
    (unless (and rg fd)
      (message "Searching with %s only: %s was not found"
               (if rg "rg" "fd") (if rg "fd (or fdfind)" "rg")))
    (helm-set-local-variable 'helm-input-idle-delay helm-rgfd-input-idle-delay)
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
  (interactive (list (read-directory-name "Search in directory: ")
                     current-prefix-arg))
  (helm-rgfd--run (file-name-as-directory (expand-file-name directory))
                  (and arg t)))

(provide 'helm-rgfd)
;;; helm-rgfd.el ends here
