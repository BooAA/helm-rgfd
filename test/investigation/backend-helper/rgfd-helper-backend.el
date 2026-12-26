;;; rgfd-helper-backend.el --- External helper binary backend (C) for helm-rgfd  -*- lexical-binding: t; -*-

;;; Commentary:

;; Investigation prototype C for helm-rgfd: runs the small C helper
;; `rgfd-helper' instead of rg/fd directly.  `rgfd-helper' parses rg's
;; ANSI SGR match markers, strips leading "./", enforces the candidate
;; limit, and writes pre-parsed records in batches so the Lisp filter
;; only splits fields and builds candidates.
;;
;; Load after `helm-rgfd' to replace `helm-rgfd--start-search'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'helm-rgfd)

(defvar rgfd-helper-backend--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory containing `rgfd-helper-backend.el' and the `rgfd-helper' binary.")

(defvar rgfd-helper-backend-program
  (expand-file-name "rgfd-helper" rgfd-helper-backend--dir)
  "Path to the `rgfd-helper' binary.")

(defun rgfd-helper-backend--build-rg (rec root)
  "Build an rg candidate from pre-parsed helper record REC in ROOT.
REC is \"REL\\0LINE\\0COL\\0SPANS\\0TEXT\"."
  (let* ((p1 (string-search "\0" rec))
         (p2 (and p1 (string-search "\0" rec (1+ p1))))
         (p3 (and p2 (string-search "\0" rec (1+ p2))))
         (p4 (and p3 (string-search "\0" rec (1+ p3)))))
    (when p4
      (let* ((rel (substring rec 0 p1))
             (line-str (substring rec (1+ p1) p2))
             (line (string-to-number line-str))
             (col (string-to-number (substring rec (1+ p2) p3)))
             (text (substring rec (1+ p4))))
        (when (> p4 (1+ p3))
          (let ((spos (1+ p3))
                (send p4))
            (while (< spos send)
              (let* ((c1 (string-search "," rec spos))
                     (beg (string-to-number (substring rec spos c1)))
                     (c2 (string-search "," rec (1+ c1))))
                (when (or (null c2) (> c2 send))
                  (setq c2 send))
                (let ((end (string-to-number (substring rec (1+ c1) c2))))
                  (add-face-text-property beg end 'helm-rgfd-match nil text))
                (setq spos (if (< c2 send) (1+ c2) send))))))
        (cons (concat (propertize rel 'face 'helm-rgfd-file)
                      ":"
                      (propertize line-str 'face 'helm-rgfd-line-number)
                      ":"
                      text)
              (list (expand-file-name rel root) line col))))))

(defun rgfd-helper-backend--build-fd (rel root pattern)
  "Build an fd candidate from pre-parsed helper record REL in ROOT for PATTERN."
  (let ((dir (file-name-directory rel))
        (base (file-name-nondirectory rel)))
    (cons (concat (if dir (propertize dir 'face 'helm-rgfd-directory) "")
                  (helm-rgfd--highlight-literal base pattern))
          (expand-file-name rel root))))

(defun rgfd-helper-backend--add-record (session search rec)
  "Add pre-parsed helper record REC to SEARCH in SESSION."
  (let* ((tool (helm-rgfd--search-tool search))
         (root (helm-rgfd--session-root session))
         (cand (if (eq tool 'rg)
                   (rgfd-helper-backend--build-rg rec root)
                 (rgfd-helper-backend--build-fd
                  rec root (helm-rgfd--search-pattern search)))))
    (when cand
      (push cand (helm-rgfd--search-results search))
      (when (>= (cl-incf (helm-rgfd--search-count search))
                (helm-rgfd--limit tool))
        (helm-rgfd--stop-search search 'limit)
        (setf (helm-rgfd--search-end-time search) (float-time))))))

(defun rgfd-helper-backend--filter (session search proc output)
  "Process filter for helper PROC of SEARCH in SESSION receiving OUTPUT."
  (when (and (eq proc (helm-rgfd--search-process search))
             (eq (helm-rgfd--search-status search) 'running))
    (let* ((partial (helm-rgfd--search-partial search))
           (data (if (string-empty-p partial) output (concat partial output)))
           (sep (if (eq (helm-rgfd--search-tool search) 'rg) "\n" "\0"))
           (start 0)
           end)
      (while (and (eq (helm-rgfd--search-status search) 'running)
                  (setq end (string-search sep data start)))
        (rgfd-helper-backend--add-record session search (substring data start end))
        (setq start (1+ end)))
      (setf (helm-rgfd--search-partial search)
            (if (eq (helm-rgfd--search-status search) 'running)
                (substring data start)
              ""))
      (when (and (> (helm-rgfd--search-count search) 0)
                 (null (helm-rgfd--search-first-time search)))
        (setf (helm-rgfd--search-first-time search) (float-time)))
      (helm-rgfd--schedule-refresh session))))

(defun rgfd-helper-backend--sentinel (session search proc _event)
  "Process sentinel for helper PROC of SEARCH in SESSION."
  (when (and (eq proc (helm-rgfd--search-process search))
             (not (process-live-p proc)))
    (let ((err (helm-rgfd--search-stderr-process search)))
      (when (process-live-p err)
        (accept-process-output err 0 nil t))
      (when (processp err)
        (delete-process err)))
    (when (eq (helm-rgfd--search-status search) 'running)
      (let ((rest (helm-rgfd--search-partial search)))
        (setf (helm-rgfd--search-partial search) "")
        (unless (string-empty-p rest)
          (rgfd-helper-backend--add-record session search rest)))
      (when (eq (helm-rgfd--search-status search) 'running)
        (let ((code (process-exit-status proc))
              (tool (helm-rgfd--search-tool search)))
          (setf (helm-rgfd--search-status search)
                (if (or (and (eq (process-status proc) 'exit)
                             (or (= code 0) (and (eq tool 'rg) (= code 1))))
                        (> (helm-rgfd--search-count search) 0))
                    'done
                  'error))))
      (setf (helm-rgfd--search-end-time search) (float-time)))
    (setf (helm-rgfd--session-dirty session) t)
    (helm-rgfd--schedule-refresh session)))

(defun rgfd-helper-backend--start-search (session tool pattern previous)
  "Start TOOL searching PATTERN for SESSION via `rgfd-helper'."
  (let* ((search (helm-rgfd--search-create
                  :tool tool :pattern pattern :start-time (float-time)
                  :previous (and previous
                                 (helm-rgfd--search-visible previous))))
         (root (helm-rgfd--session-root session))
         (hidden (helm-rgfd--session-hidden session))
         (program (if (eq tool 'rg)
                      (helm-rgfd--program session 'rg)
                    (helm-rgfd--program session 'fd)))
         (args (if (eq tool 'rg)
                   (helm-rgfd--rg-args pattern hidden)
                 (helm-rgfd--fd-args pattern hidden program)))
         (limit (helm-rgfd--limit tool))
         (process-adaptive-read-buffering nil)
         (cmd (append (list rgfd-helper-backend-program
                            (symbol-name tool)
                            (number-to-string limit)
                            "--"
                            program)
                      args))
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
                        :command cmd
                        :connection-type 'pipe
                        :noquery t
                        :coding 'utf-8-unix
                        :stderr stderr
                        :filter (lambda (proc out)
                                  (rgfd-helper-backend--filter
                                   session search proc out))
                        :sentinel (lambda (proc event)
                                    (rgfd-helper-backend--sentinel
                                     session search proc event))))))
          (setf (helm-rgfd--search-process search) proc))
      (error
       (helm-rgfd--stop-search search)
       (setf (helm-rgfd--search-status search) 'error
             (helm-rgfd--search-error search) (error-message-string err))))
    search))

(advice-add 'helm-rgfd--start-search :override #'rgfd-helper-backend--start-search)

(provide 'rgfd-helper-backend)
;;; rgfd-helper-backend.el ends here
