;;; checkdoc-batch.el --- run checkdoc on files, fail on any warning  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Usage: emacs -Q --batch -l test/checkdoc-batch.el FILE...

;;; Code:

(require 'checkdoc)

(let ((failed nil))
  (dolist (file command-line-args-left)
    (with-current-buffer (find-file-noselect file)
      (let* ((checkdoc-diagnostic-buffer "*checkdoc-batch*")
             (checkdoc-autofix-flag 'never)
             (checkdoc-spellcheck-documentation-flag nil))
        (when (get-buffer checkdoc-diagnostic-buffer)
          (kill-buffer checkdoc-diagnostic-buffer))
        (checkdoc-current-buffer t)
        (let ((buf (get-buffer checkdoc-diagnostic-buffer)))
          (when buf
            (with-current-buffer buf
              (goto-char (point-min))
              (while (re-search-forward "^.+:[0-9]+: .*$" nil t)
                (setq failed t)
                (message "%s" (match-string 0)))))))))
  (setq command-line-args-left nil)
  (if failed
      (kill-emacs 1)
    (message "checkdoc: clean")))

;;; checkdoc-batch.el ends here
