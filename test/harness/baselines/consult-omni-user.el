;;; consult-omni-user.el --- consult-omni (ripgrep + fd) + vertico baseline  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA

;; This file is part of helm-rgfd and is licensed under the GNU General
;; Public License version 3 or later.

;;; Commentary:

;; Benchmark baseline replicating a consult-omni (ripgrep + fd) setup with
;; Vertico and `vertico-buffer-mode'.  Packages (`vertico', `consult',
;; `consult-omni', and `consult-omni' sources) are expected on `load-path'
;; (supplied by the harness via RGFD_LOADPATH).
;;
;; Entry point: `consult-omni-project'.

;;; Code:

(require 'project)
(require 'consult)
(require 'vertico)
(require 'vertico-buffer)
(require 'consult-omni)

(vertico-buffer-mode 1)

(setopt consult-omni-multi-sources '("ripgrep" "fd"))
(setopt consult-omni-highlight-matches-in-file nil)

(require 'consult-omni-fd)
(require 'consult-omni-ripgrep)

;; `consult-omni-fd' selects its fd executable from the car of
;; `consult-omni-fd-args'.  Debian/Ubuntu ship fd as `fdfind'; use the same
;; fdfind/fd detection as `helm-rgfd' while keeping consult-omni's default
;; flags intact.
(setopt consult-omni-fd-args
        (list (if (executable-find "fdfind") "fdfind" "fd")
              "--full-path --color=never"))

(defmacro consult-omni-with-vertico (&rest body)
  "Run BODY with `vertico-mode' enabled and `consult-project-function' nil."
  `(unwind-protect
       (progn
         (setopt consult-project-function nil)
         (vertico-mode 1)
         ,@body)
     (setopt consult-project-function
             #'consult--default-project-function)
     (vertico-mode -1)))

(defun consult-omni-project ()
  "Run `consult-omni-multi' in the current project root with Vertico."
  (interactive)
  (consult-omni-with-vertico
   (let ((default-directory (project-root (project-current t))))
     (call-interactively #'consult-omni-multi))))

(defun consult-omni-default-directory ()
  "Run `consult-omni-multi' in `default-directory' with Vertico."
  (interactive)
  (consult-omni-with-vertico
   (call-interactively #'consult-omni-multi)))

;;;; Probe integration (for rgfd-probe.el / measure.py)

(defun baseline--strip-async-prefix (str)
  "Strip leading consult async split character (e.g. `#') from STR."
  (if (and (stringp str)
           (> (length str) 0)
           (let ((initial (plist-get (alist-get consult-async-split-style
                                                consult-async-split-styles-alist)
                                     :initial)))
             (and initial (= (aref str 0) initial))))
      (substring str 1)
    str))

(defun baseline-consult-omni--sink-advice (orig)
  "Wrap `consult--async-sink' closure ORIG to record first display per source."
  (let (pending)
    (lambda (action)
      (cond
       ((memq action '(flush cancel destroy))
        (setq pending nil)
        (funcall orig action))
       ((consp action)
        (let* ((first-cand (car action))
               (src (and (stringp first-cand)
                         (get-text-property 0 :source first-cand)))
               (pat (and (stringp first-cand)
                         (get-text-property 0 :query first-cand))))
          (when (and src pat)
            (let ((pair (cons src pat)))
              (unless (member pair pending)
                (push pair pending)))))
        (funcall orig action))
       ((eq action 'refresh)
        (prog1 (funcall orig action)
          (when (and pending
                     (fboundp 'probe-mark-first-insert)
                     (active-minibuffer-window)
                     (with-selected-window (active-minibuffer-window)
                       (and (boundp 'vertico--input)
                            (not (eq vertico--input t)))))
            (dolist (pair (nreverse pending))
              (probe-mark-first-insert (car pair) (cdr pair)))
            (setq pending nil))))
       (t
        (funcall orig action))))))

(advice-add 'consult--async-sink :filter-return
            #'baseline-consult-omni--sink-advice)

(defun baseline-snapshot-lines ()
  "Return Vertico candidates as (KIND SOURCE TEXT) lists like `probe-helm-buffer-lines'."
  (when-let* ((win (active-minibuffer-window)))
    (with-selected-window win
      (when (and (boundp 'vertico--candidates) vertico--candidates)
        (let (res cur-src)
          (dolist (c vertico--candidates)
            (let* ((src (or (and (stringp c) (get-text-property 0 :source c))
                            "unknown"))
                   (raw (if (fboundp 'consult--tofu-strip)
                            (consult--tofu-strip c)
                          c))
                   (text (substring-no-properties raw)))
              (unless (equal src cur-src)
                (setq cur-src src)
                (push (list "header" src src) res))
              (push (list "cand" src text) res)))
          (nreverse res))))))

(with-eval-after-load 'rgfd-probe
  (advice-add 'probe-helm-buffer-lines :around
              (lambda (orig)
                (or (funcall orig) (baseline-snapshot-lines))))
  (advice-add 'probe-snapshot :filter-return
              (lambda (res)
                (when (and (null (plist-get res :pattern))
                           (stringp (plist-get res :minibuffer)))
                  (plist-put res :pattern
                             (baseline--strip-async-prefix
                              (plist-get res :minibuffer)))
                  (plist-put res :alive t))
                res)))

(provide 'consult-omni-user)
;;; consult-omni-user.el ends here
