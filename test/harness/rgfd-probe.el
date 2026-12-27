;;; rgfd-probe.el --- in-Emacs probe for interactive helm-rgfd tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA

;; This file is part of helm-rgfd and is licensed under the GNU General
;; Public License version 3 or later.

;;; Commentary:

;; Loaded into a private `emacs -Q' running on a private X display and driven
;; by drive.py through real X key events (xdotool).  It:
;;
;; - measures timer latency with a 10 ms repeating timer,
;; - logs every command with its wall-clock time (pre/post command),
;; - records when the first candidate of each source is inserted for each
;;   pattern (advice on `helm-insert-match'),
;; - runs a tiny file based RPC: drive.py writes DIR/rpc-N.el, the probe
;;   evaluates the form and writes the printed result to DIR/rpc-N.out.
;;
;; Configuration comes from the environment:
;;   PROBE_DIR      directory for RPC files and results (required)
;;   PROBE_ROOT     `default-directory' for the session
;;   PROBE_COMMAND  command bound to C-c r

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)

(defvar probe-dir (file-name-as-directory (getenv "PROBE_DIR")))
(defvar probe-tick-times nil "Reverse list of latency timer fire times.")
(defvar probe-commands nil "Reverse list of (TIME PHASE COMMAND EVENT).")
(defvar probe-first-insert (make-hash-table :test 'equal)
  "Map (SOURCE-NAME . PATTERN) to time of first candidate insertion.")
(defvar probe-gc-pauses nil "Reverse list of (TIME . SECONDS) per GC.")
(defvar probe--gc-elapsed nil)
(defvar probe-rpc-counter 0)
(defvar probe-latency-timer nil)
(defvar probe-rpc-timer nil)

(defun probe--tick ()
  (push (float-time) probe-tick-times))

(defun probe--post-gc ()
  (let ((now gc-elapsed))
    (when probe--gc-elapsed
      (push (cons (float-time) (- now probe--gc-elapsed)) probe-gc-pauses))
    (setq probe--gc-elapsed now)))

(defun probe--pre-command ()
  (push (list (float-time) "pre" (probe--command-name this-command)
              (and (characterp last-command-event) last-command-event))
        probe-commands))

(defun probe--command-name (cmd)
  (if (symbolp cmd) (symbol-name cmd) "<anonymous>"))

(defun probe--post-command ()
  (push (list (float-time) "post" (probe--command-name this-command) nil) probe-commands))

(defun probe--source-name (source)
  (cond ((null source) nil)
        ((stringp source) source)
        ((consp source) (cdr (assq 'name source)))))

(defun probe--insert-match-advice (_match _fn &optional _num source)
  (let ((key (cons (probe--source-name source)
                   (and (boundp 'helm-pattern) helm-pattern))))
    (unless (gethash key probe-first-insert)
      (puthash key (float-time) probe-first-insert))))

(defun probe-mark-first-insert (source-name pattern)
  "Record the first insertion for SOURCE-NAME and PATTERN.
Implementations with their own insertion path call this."
  (let ((key (cons source-name pattern)))
    (unless (gethash key probe-first-insert)
      (puthash key (float-time) probe-first-insert))))

(defun probe--rgfd-refresh-advice (session &rest _)
  "Record when fresh helm-rgfd results are first displayed for SESSION."
  (when (fboundp 'helm-rgfd--session-pattern)
    (let ((pattern (helm-rgfd--session-pattern session)))
      (dolist (pair '((rg . "Content (rg)") (fd . "Files (fd)")))
        (let ((search (helm-rgfd--search-of session (car pair))))
          (when (and search
                     (> (helm-rgfd--search-count search) 0)
                     (equal (helm-rgfd--session-refreshed-pattern session)
                            pattern)
                     (equal (helm-rgfd--search-pattern search) pattern))
            (probe-mark-first-insert (concat "fresh:" (cdr pair)) pattern)))))))

(defun probe--rpc-poll ()
  (let ((file (expand-file-name (format "rpc-%d.el" probe-rpc-counter)
                                probe-dir)))
    (when (file-exists-p file)
      (let* ((form (with-temp-buffer
                     (insert-file-contents file)
                     (read (current-buffer))))
             (result (condition-case err
                         (eval form t)
                       (error (list 'probe-error err)))))
        (delete-file file)
        (let ((out (concat (file-name-sans-extension file) ".out")))
          (with-temp-file (concat out ".tmp")
            (insert (json-encode result)))
          (rename-file (concat out ".tmp") out t))
        (cl-incf probe-rpc-counter)))))

(defun probe-helm-buffer-lines ()
  "Return the helm buffer as a list of (KIND SOURCE TEXT)."
  (when (and (boundp 'helm-buffer) helm-buffer (get-buffer helm-buffer))
    (with-current-buffer helm-buffer
      (save-excursion
        (goto-char (point-min))
        (let (res)
          (while (not (eobp))
            (let* ((bol (line-beginning-position))
                   (display (cl-some (lambda (o) (overlay-get o 'display))
                                     (overlays-at bol)))
                   (text (if (stringp display)
                             (substring-no-properties display)
                           (buffer-substring-no-properties
                            bol (line-end-position)))))
              (push (list (cond ((get-text-property bol 'helm-header) "header")
                                ((get-text-property bol 'helm-header-separator) "sep")
                                ((get-text-property bol 'helm-candidate-separator) "csep")
                                (t "cand"))
                          (probe--source-name (get-text-property bol 'helm-cur-source))
                          text)
                    res))
            (forward-line 1))
          (nreverse res))))))

(defun probe-snapshot ()
  "Return a plist describing the current helm state."
  (list :time (float-time)
        :pattern (and (boundp 'helm-pattern) helm-pattern)
        :minibuffer (and (active-minibuffer-window)
                         (with-selected-window (active-minibuffer-window)
                           (minibuffer-contents-no-properties)))
        :alive (and (boundp 'helm-alive-p) helm-alive-p)
        :processes (vconcat
                    (mapcar (lambda (p) (vector (process-name p)
                                                (symbol-name (process-status p))
                                                (process-id p)))
                            (process-list)))
        :lines (vconcat (mapcar #'vconcat (probe-helm-buffer-lines)))))

(defun probe-dump (file)
  "Write all collected measurements to FILE."
  (with-temp-file file
    (let (inserts)
      (maphash (lambda (k v) (push (vector (car k) (cdr k) v) inserts))
               probe-first-insert)
      (insert (json-encode (list :ticks (vconcat (reverse probe-tick-times))
                   :commands (vconcat (mapcar #'vconcat (reverse probe-commands)))
                   :first-inserts (vconcat inserts)
                   :gc-pauses (vconcat (mapcar (lambda (p) (vector (car p) (cdr p)))
                                               (reverse probe-gc-pauses)))
                   :gcs gcs-done :gc-elapsed gc-elapsed)))))
  file)

(defun probe-reset ()
  "Clear collected measurements."
  (setq probe-tick-times nil probe-commands nil probe-gc-pauses nil)
  (clrhash probe-first-insert)
  t)

(defun probe-start ()
  "Start the probe."
  (when-let* ((root (getenv "PROBE_ROOT")))
    (setq default-directory (file-name-as-directory root)))
  (when-let* ((cmd (getenv "PROBE_COMMAND")))
    (global-set-key (kbd "C-c r") (intern cmd)))
  (with-eval-after-load 'helm-core
    (advice-add 'helm-insert-match :before #'probe--insert-match-advice))
  (with-eval-after-load 'helm-rgfd
    (advice-add 'helm-rgfd--refresh :after #'probe--rgfd-refresh-advice))
  (setq probe--gc-elapsed gc-elapsed)
  (add-hook 'post-gc-hook #'probe--post-gc)
  (add-hook 'pre-command-hook #'probe--pre-command)
  (add-hook 'post-command-hook #'probe--post-command)
  (setq probe-latency-timer (run-at-time 0 0.01 #'probe--tick))
  (setq probe-rpc-timer (run-at-time 0 0.05 #'probe--rpc-poll))
  (with-temp-file (expand-file-name "ready" probe-dir)
    (insert (format "%d" (emacs-pid)))))

(provide 'rgfd-probe)
;;; rgfd-probe.el ends here
