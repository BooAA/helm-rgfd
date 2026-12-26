;;; consult-ripgrep.el --- consult-ripgrep + vertico baseline  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA

;; This file is part of helm-rgfd and is licensed under the GNU General
;; Public License version 3 or later.

;;; Commentary:

;; Benchmark baseline running stock `consult-ripgrep' on the current project
;; root with Vertico and `vertico-buffer-mode'.  Packages (`vertico',
;; `consult') are expected on `load-path' (supplied via RGFD_LOADPATH).
;;
;; Entry point: `baseline-consult-ripgrep'.

;;; Code:

(require 'project)
(require 'consult)
(require 'vertico)
(require 'vertico-buffer)

(vertico-buffer-mode 1)

(defun baseline-consult-ripgrep ()
  "Run `consult-ripgrep' on the current project root with Vertico."
  (interactive)
  (let ((dir (project-root (project-current t))))
    (unwind-protect
        (progn
          (vertico-mode 1)
          (consult-ripgrep dir))
      (vertico-mode -1))))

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

(defun baseline-consult-rg--sink-advice (orig)
  "Wrap `consult--async-sink' closure ORIG to record first display for Content."
  (let (current-input flushed has-cands)
    (lambda (action)
      (cond
       ((stringp action)
        (setq current-input action
              flushed nil
              has-cands nil)
        (funcall orig action))
       ((eq action 'flush)
        (setq flushed t
              has-cands nil)
        (funcall orig action))
       ((memq action '(cancel destroy))
        (setq flushed nil
              has-cands nil)
        (funcall orig action))
       ((consp action)
        (when flushed
          (setq has-cands t))
        (funcall orig action))
       ((eq action 'refresh)
        (prog1 (funcall orig action)
          (when (and flushed
                     has-cands
                     current-input
                     (fboundp 'probe-mark-first-insert)
                     (active-minibuffer-window)
                     (with-selected-window (active-minibuffer-window)
                       (and (boundp 'vertico--input)
                            (not (eq vertico--input t)))))
            (probe-mark-first-insert "Content" current-input))))
       (t
        (funcall orig action))))))

(advice-add 'consult--async-sink :filter-return
            #'baseline-consult-rg--sink-advice)

(defun baseline-snapshot-lines ()
  "Return Vertico candidates as (KIND SOURCE TEXT) lists like `probe-helm-buffer-lines'."
  (when-let* ((win (active-minibuffer-window)))
    (with-selected-window win
      (when (and (boundp 'vertico--candidates) vertico--candidates)
        (cons (list "header" "Content" "Content")
              (mapcar (lambda (c)
                        (list "cand" "Content" (substring-no-properties c)))
                      vertico--candidates))))))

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

(provide 'consult-ripgrep)
;;; consult-ripgrep.el ends here
