;;; repro-filter.el --- investigation: cost of helm-output-filter with 1 vs 2 async sources  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Replays captured rg and fd output, in 4 KiB chunks, through helm's
;; own async process filter `helm-output-filter', without any real
;; process or display, to isolate the cost measured in docs/DESIGN.md.
;;
;;   cd TREE
;;   rg --no-heading --line-number --column --color=never -e re . \
;;      | head -c 200000 > /tmp/rg.txt
;;   fdfind --color=never --type f re | head -c 200000 > /tmp/fd.txt
;;   emacs -Q --batch -L HELM... -l repro-filter.el /tmp/rg.txt /tmp/fd.txt

;;; Code:

(require 'helm)

(defun repro-chunks (file)
  "Return the contents of FILE as a list of 4096 character strings."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((s (buffer-string)) res)
      (while (> (length s) 0)
        (push (substring s 0 (min 4096 (length s))) res)
        (setq s (substring s (min 4096 (length s)))))
      (nreverse res))))

(defun repro-run (chunk-lists nsrc order)
  "Replay CHUNK-LISTS through NSRC async sources.
ORDER is `seq' (all chunks of one source, then the next) or
`interleave' (one chunk of each source in turn, as with real
processes).  Return a plist with the time spent."
  (let* ((buf (get-buffer-create "*repro*"))
         (helm-buffer "*repro*")
         (srcs (list (helm-make-source "A" 'helm-source-async
                       :candidates-process #'ignore :candidate-number-limit 500)
                     (helm-make-source "B" 'helm-source-async
                       :candidates-process #'ignore :candidate-number-limit 500)))
         (procs (cl-loop for i below nsrc collect
                         (make-process :name (format "repro-%d" i)
                                       :command '("sleep" "30") :noquery t)))
         (helm-async-processes
          (cl-loop for p in procs for s in srcs collect
                   (cons p (append s (list (cons 'item-count 0)
                                           (cons 'incomplete-line ""))))))
         (t0 (float-time)) (gc0 gc-elapsed))
    (with-current-buffer buf (erase-buffer))
    (cl-letf (((symbol-function 'helm-output-filter--post-process) #'ignore)
              ((symbol-function 'helm-kill-async-process)
               (lambda (p &rest _) (set-process-filter p t))))
      (if (eq order 'interleave)
          (cl-loop for i below 50 do
                   (cl-loop for p in procs for c in chunk-lists
                            when (and (nth i c) (not (eq (process-filter p) t)))
                            do (helm-output-filter p (nth i c))))
        (cl-loop for p in procs for c in chunk-lists do
                 (cl-loop for ch in c until (eq (process-filter p) t)
                          do (helm-output-filter p ch)))))
    (prog1 (list :sources nsrc :order order
                 :ms (round (* 1000 (- (float-time) t0)))
                 :gc-ms (round (* 1000 (- gc-elapsed gc0)))
                 :lines (with-current-buffer buf (count-lines 1 (point-max))))
      (mapc #'delete-process procs))))

(when command-line-args-left
  (let ((chunks (list (repro-chunks (nth 0 command-line-args-left))
                      (repro-chunks (nth 1 command-line-args-left)))))
    (setq command-line-args-left nil)
    (dolist (args '((1 seq) (2 seq) (2 interleave) (1 seq) (2 interleave)))
      (message "%S" (repro-run chunks (car args) (cadr args))))))

(provide 'repro-filter)
;;; repro-filter.el ends here
