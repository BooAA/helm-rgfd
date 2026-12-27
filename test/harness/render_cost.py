#!/usr/bin/env python3
"""Render cost of helm-update in a real (X) helm-rgfd session versus the
number of candidates, with and without helm-allow-mouse / font-lock.

  render_cost.py --root TREE [--json out.json]

Prints, for each configuration and per-source candidate count N (two
sources, so 2N lines), the median and max wall time of one helm-update
over 15 repetitions (GC forced before each and excluded).
"""

import argparse
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drive  # noqa: E402

FORM = r"""
(let ((counts '(25 50 100 200 300))
      (res nil))
  (dolist (cfg '((mouse . t) (mouse . nil) (font-lock . nil)))
    (dolist (n counts)
      (let ((times nil)
            (helm-allow-mouse (if (eq (car cfg) 'mouse) (cdr cfg) helm-allow-mouse)))
        (with-current-buffer helm-buffer
          (when (eq (car cfg) 'font-lock) (font-lock-mode -1)))
        (dotimes (_ 15)
          (let* ((lists (cl-loop for src in (buffer-local-value
                                            'helm-sources (get-buffer helm-buffer))
                                 collect (seq-take (helm-rgfd--search-visible
                                                    (helm-rgfd--search-of
                                                     (car (last probe--session-ref))
                                                     (assoc-default 'helm-rgfd-tool src)))
                                                   n))))
            (garbage-collect)
            (let ((t0 (float-time)) (gc0 gc-elapsed))
              (helm-update nil nil lists)
              (push (* 1000 (- (float-time) t0 (- gc-elapsed gc0))) times))))
        (with-current-buffer helm-buffer
          (when (eq (car cfg) 'font-lock) (font-lock-mode 1)))
        (setq times (sort times #'<))
        (push (list (format "%s=%s" (car cfg) (cdr cfg)) n
                    (nth (/ (length times) 2) times) (car (last times))
                    (with-current-buffer helm-buffer
                      (count-lines (point-min) (point-max))))
              res))))
  (json-encode (vconcat (mapcar #'vconcat (nreverse res)))))
"""

CAPTURE = ("(progn (defvar probe--session-ref nil)"
           " (advice-add 'helm-rgfd--set-pattern :after"
           " (lambda (s &rest _) (setq probe--session-ref (list s)))))")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--pattern", default="ren")
    ap.add_argument("--json")
    args = ap.parse_args()
    evals = ["(require 'helm-rgfd)", CAPTURE,
             "(setq helm-rgfd-rg-limit 300 helm-rgfd-fd-limit 300"
             " helm-rgfd-display-limit nil)"]
    with drive.Session(args.root, "helm-rgfd", evals=evals) as s:
        s.launch()
        time.sleep(1)
        s.type(args.pattern, delay=0.05)
        time.sleep(3)
        out = s.rpc(FORM, timeout=300)
    rows = json.loads(out)
    print("%-16s %5s %10s %8s %6s" % ("config", "N/src", "median ms", "max ms",
                                       "lines"))
    for cfg, n, med, mx, lines in rows:
        print("%-16s %5d %10.1f %8.1f %6d" % (cfg, n, med, mx, lines))
    if args.json:
        with open(args.json, "w") as f:
            json.dump(rows, f, indent=1)


if __name__ == "__main__":
    main()
