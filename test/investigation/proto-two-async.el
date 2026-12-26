;;; proto-two-async.el --- investigation: rg and fd as two helm async sources  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The design helm-rgfd rejected (see docs/DESIGN.md, section 1): two
;; `helm-source-async' sources in one session.  Used by
;; test/harness/measure.py to reproduce the freezes:
;;
;;   measure.py --root TREE --load test/investigation/proto-two-async.el \
;;              --command proto-two-async
;;
;; `proto-one-async' is the same code with the rg source only.

;;; Code:

(require 'helm)

(defvar proto-root (or (getenv "PROBE_ROOT") default-directory)
  "Directory searched by the prototype.")

(defvar proto-limit 500
  "Candidate limit of each prototype source.")

(defun proto--start (name program args)
  "Start PROGRAM with ARGS as process NAME in `proto-root'."
  (let ((default-directory proto-root))
    (make-process :name name :buffer nil :noquery t
                  :connection-type 'pipe
                  :command (cons program args))))

(defun proto-rg-process ()
  "Start rg for `helm-pattern'."
  (proto--start "proto-rg" "rg"
                (list "--no-heading" "--line-number" "--column"
                      "--color=never" "--smart-case" "-e" helm-pattern
                      ;; rg reads stdin without an explicit path.
                      ".")))

(defun proto-fd-process ()
  "Start fd for `helm-pattern'."
  (proto--start "proto-fd" (if (executable-find "fdfind") "fdfind" "fd")
                (list "--color=never" "--type" "f" helm-pattern)))

(defun proto--source (name fn)
  "Return an async source NAME running FN."
  (helm-make-source name 'helm-source-async
    :candidates-process fn
    :requires-pattern 2
    :nohighlight t
    :candidate-number-limit proto-limit
    :action #'identity))

(defun proto-two-async ()
  "Search with rg and fd as two helm async sources."
  (interactive)
  (helm :sources (list (proto--source "Proto rg" #'proto-rg-process)
                       (proto--source "Proto fd" #'proto-fd-process))
        :buffer "*proto*"))

(defun proto-one-async ()
  "Search with rg only, as one helm async source."
  (interactive)
  (helm :sources (list (proto--source "Proto rg" #'proto-rg-process))
        :buffer "*proto*"))

(provide 'proto-two-async)
;;; proto-two-async.el ends here
