;;; fuzz-batch.el --- Randomized differential fuzzer for helm-rgfd  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Differential fuzzer comparing helm-rgfd's final state (totals,
;; deterministic sorted order, reachable set via paging, narrowing
;; both below and above the size threshold, safety limit, error
;; handling, and zero leaked processes/buffers) against direct rg/fd.
;;
;; Run:
;;   emacs -Q --batch -L . -L <helm...> -l test/fuzz-batch.el \
;;     --eval '(helm-rgfd-fuzz-run 1000 42)'

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'helm-rgfd)

(defun helm-rgfd-fuzz--write (root rel content &optional raw)
  "Write CONTENT to REL under ROOT."
  (let ((file (expand-file-name rel root)))
    (make-directory (file-name-directory file) t)
    (with-temp-buffer
      (if raw
          (progn
            (set-buffer-multibyte nil)
            (insert content)
            (let ((coding-system-for-write 'binary))
              (write-region (point-min) (point-max) file nil 'silent)))
        (set-buffer-multibyte t)
        (insert content)
        (let ((coding-system-for-write 'utf-8-unix))
          (write-region (point-min) (point-max) file nil 'silent))))))

(defun helm-rgfd-fuzz--make-corpus (root)
  "Populate ROOT with a rich corpus exercising edge cases and sizes."
  (make-directory (expand-file-name ".git" root) t)
  (helm-rgfd-fuzz--write root ".gitignore" "ignored/\n")
  (helm-rgfd-fuzz--write root "ignored/secret_token.txt" "render ignored token\n")
  (helm-rgfd-fuzz--write root ".hidden/hid_token.txt" "render hidden token\n")
  (helm-rgfd-fuzz--write root "special/colon:name.txt" "render colon a.b a+b\n")
  (helm-rgfd-fuzz--write root "special/with space.md" "foo bar baz Render RENDER\n")
  (helm-rgfd-fuzz--write root "special/crlf.txt" "dos line render\r\nsecond end\r\n")
  (helm-rgfd-fuzz--write root "special/unicode.txt"
                         "caf\u00e9 cr\u00e8me br\u00fbl\u00e9e\n\u4e2d\u6587\u641c\u7d22 \u6e2c\u8a66\nemoji \U0001F600 smile\n")
  (helm-rgfd-fuzz--write root "special/long.txt"
                         (concat (make-string 400 ?x) " render tail\nshort render\n"))
  (helm-rgfd-fuzz--write root "special/binary.bin"
                         (concat "abc\0render\0" (make-string 32 ?z)) t)
  (helm-rgfd-fuzz--write root "special/latin1.txt"
                         "caf\xe9 \xff needle latin1\n" t)
  (helm-rgfd-fuzz--write root "special/has\nnewline_file.txt" "")
  ;; 120 files with common/medium/rare tokens so queries span both sides of
  ;; narrowing threshold (when threshold is varied in fuzz cases).
  (dotimes (i 120)
    (let ((dir (format "pkg%02d" (% i 12))))
      (helm-rgfd-fuzz--write
       root (format "%s/mod_%03d_%s.c" dir i (if (= 0 (% i 5)) "render" "util"))
       (format "/* file %d */\nint alpha_%d = 0;\nvoid Render_%d(void) { return %d; }\n// common token -flag a.b foo(bar) [abc]\n"
               i i i i)))))

(defun helm-rgfd-fuzz--direct-rg (root pattern hidden)
  "Run rg + LC_ALL=C sort directly; return (STATUS . RECORDS) where
STATUS is `ok' or `error', and RECORDS is a list of (REL LINE COL TEXT)."
  (let ((default-directory root)
        (rg (helm-rgfd--rg-program)))
    (with-temp-buffer
      (let* ((coding-system-for-read 'utf-8-unix)
             (code (apply #'call-process rg nil t nil
                          (append '("--no-heading" "--line-number" "--column"
                                    "--null" "--color=never" "--smart-case")
                                  (and helm-rgfd-max-columns
                                       (list (format "--max-columns=%d"
                                                     helm-rgfd-max-columns)
                                             "--max-columns-preview"))
                                  (and hidden '("--hidden" "--no-ignore" "--glob=!.git"))
                                  (list "-e" pattern "--" ".")))))
        (if (not (memq code '(0 1)))
            (cons 'error nil)
          (let (res)
            (goto-char (point-min))
            (while (re-search-forward
                    "^\\(?:\\./\\)?\\([^\0]*\\)\0\\([0-9]+\\):\\([0-9]+\\):\\(.*\\)$"
                    nil t)
              (push (list (match-string 1)
                          (string-to-number (match-string 2))
                          (string-to-number (match-string 3))
                          (string-remove-suffix "\r" (match-string 4)))
                    res))
            (cons 'ok
                  (sort (nreverse res)
                        (lambda (a b)
                          (or (string< (car a) (car b))
                              (and (string= (car a) (car b))
                                   (or (< (nth 1 a) (nth 1 b))
                                       (and (= (nth 1 a) (nth 1 b))
                                            (< (nth 2 a) (nth 2 b)))))))))))))))

(defun helm-rgfd-fuzz--direct-fd (root pattern hidden)
  "Run fd + rg --null-data directly on relative paths in ROOT.
Return (STATUS . SORTED-REL-NAMES)."
  (let ((default-directory root)
        (fd (helm-rgfd--fd-program))
        (rg (helm-rgfd--rg-program)))
    (with-temp-buffer
      (let* ((coding-system-for-read 'utf-8-unix)
             (fd-code (apply #'call-process fd nil t nil
                             (append '("--color=never" "--print0"
                                       "--strip-cwd-prefix"
                                       "--type" "f" "--type" "l")
                                     (and hidden '("--hidden" "--no-ignore"
                                                   "--exclude" ".git"))
                                     (list "--" "")))))
        (if (not (eq fd-code 0))
            (cons 'error nil)
          (let ((rg-code (call-process-region
                          (point-min) (point-max) rg t t nil
                          "-a" "--color=never" "--null-data" "--smart-case"
                          "-e" pattern)))
            (if (not (memq rg-code '(0 1)))
                (cons 'error nil)
              (cons 'ok
                    (sort (split-string (buffer-string) "\0" t)
                          #'string<)))))))))

(defun helm-rgfd-fuzz--direct-rg-multi (root pattern hidden style)
  "Independent oracle for multi-term rg in STYLE (`any-order' or `ordered')."
  (let* ((parsed (helm-rgfd--parse-pattern pattern))
         (pos (car parsed))
         (neg (cdr parsed)))
    (cond
     ((and (null pos) (null neg)) '(ok . nil))
     ((and (helm-rgfd--multi-term-p parsed)
           (cl-some (lambda (t0) (not (helm-rgfd--balanced-parens-p t0)))
                    (append pos neg)))
      '(error . nil))
     ((not (helm-rgfd--multi-term-p parsed))
      (helm-rgfd-fuzz--direct-rg root (or (car pos) pattern) hidden))
     (t
      (catch 'err
        (let* ((first-pat
                (if (and (eq style 'ordered) pos)
                    (mapconcat #'helm-rgfd--term-case-wrap pos ".*?")
                  (or (car pos) "")))
               (first-res (helm-rgfd-fuzz--direct-rg root first-pat hidden))
               (acc (if (eq (car first-res) 'error)
                        (throw 'err '(error . nil))
                      (cdr first-res))))
          (cl-flet ((to-set (recs)
                      (let ((ht (make-hash-table :test 'equal)))
                        (dolist (r recs)
                          (puthash (cons (nth 0 r) (nth 1 r)) t ht))
                        ht)))
            ;; Validate every positive term and intersect (for any-order).
            (dolist (p (if (eq style 'ordered) pos (cdr pos)))
              (let ((res (helm-rgfd-fuzz--direct-rg root p hidden)))
                (when (eq (car res) 'error) (throw 'err '(error . nil)))
                (unless (eq style 'ordered)
                  (let ((set (to-set (cdr res))))
                    (setq acc (cl-remove-if-not
                               (lambda (r) (gethash (cons (nth 0 r) (nth 1 r)) set))
                               acc))))))
            (dolist (n neg)
              (let ((res (helm-rgfd-fuzz--direct-rg root n hidden)))
                (when (eq (car res) 'error) (throw 'err '(error . nil)))
                (let ((set (to-set (cdr res))))
                  (setq acc (cl-remove-if
                             (lambda (r) (gethash (cons (nth 0 r) (nth 1 r)) set))
                             acc)))))
            (cons 'ok acc))))))))

(defun helm-rgfd-fuzz--direct-fd-multi (root pattern hidden style)
  "Independent oracle for multi-term fd in STYLE (`any-order' or `ordered')."
  (let* ((parsed (helm-rgfd--parse-pattern pattern))
         (pos (car parsed))
         (neg (cdr parsed)))
    (cond
     ((and (null pos) (null neg)) '(ok . nil))
     ((and (helm-rgfd--multi-term-p parsed)
           (cl-some (lambda (t0) (not (helm-rgfd--balanced-parens-p t0)))
                    (append pos neg)))
      '(error . nil))
     ((not (helm-rgfd--multi-term-p parsed))
      (helm-rgfd-fuzz--direct-fd root (or (car pos) pattern) hidden))
     (t
      (catch 'err
        (let* ((first-pat
                (if (and (eq style 'ordered) pos)
                    (mapconcat #'helm-rgfd--term-case-wrap pos ".*?")
                  (or (car pos) "")))
               (first-res (helm-rgfd-fuzz--direct-fd root first-pat hidden))
               (acc (if (eq (car first-res) 'error)
                        (throw 'err '(error . nil))
                      (cdr first-res))))
          (cl-flet ((to-set (files)
                      (let ((ht (make-hash-table :test 'equal)))
                        (dolist (f files) (puthash f t ht))
                        ht)))
            (dolist (p (if (eq style 'ordered) pos (cdr pos)))
              (let ((res (helm-rgfd-fuzz--direct-fd root p hidden)))
                (when (eq (car res) 'error) (throw 'err '(error . nil)))
                (unless (eq style 'ordered)
                  (let ((set (to-set (cdr res))))
                    (setq acc (cl-remove-if-not (lambda (f) (gethash f set)) acc))))))
            (dolist (n neg)
              (let ((res (helm-rgfd-fuzz--direct-fd root n hidden)))
                (when (eq (car res) 'error) (throw 'err '(error . nil)))
                (let ((set (to-set (cdr res))))
                  (setq acc (cl-remove-if (lambda (f) (gethash f set)) acc)))))
            (cons 'ok acc))))))))

(defun helm-rgfd-fuzz--wait (session)
  "Wait for SESSION searches (including sort) to finish."
  (let ((deadline (+ (float-time) 20.0)))
    (while (and (< (float-time) deadline)
                (cl-some (lambda (s)
                           (and s (or (helm-rgfd--search-busy-p s)
                                      (process-live-p (helm-rgfd--search-process s))
                                      (process-live-p (helm-rgfd--search-sort-process s))
                                      (timerp (helm-rgfd--search-sort-timer s)))))
                         (helm-rgfd--all-searches session)))
      (accept-process-output nil 0.005))
    (when (>= (float-time) deadline)
      (error "Timeout waiting for session"))))

(defun helm-rgfd-fuzz--extract-all-by-paging (session tool page-size)
  "Walk all pages of TOOL in SESSION using PAGE-SIZE; return all candidates."
  (let* ((search (helm-rgfd--search-of session tool))
         (root (helm-rgfd--session-root session))
         (count (and search (helm-rgfd--search-count search)))
         (out nil)
         (off 0))
    (when (and search (> count 0))
      (while (< off count)
        (setf (helm-rgfd--search-page-offset search) off)
        (let ((page (helm-rgfd--search-page search root page-size)))
          ;; When near the end, `helm-rgfd--search-page' clamps offset to
          ;; max(0, count - page-size); slice the unread tail.
          (let* ((actual-off (helm-rgfd--search-page-offset search))
                 (skip (- off actual-off)))
            (setq out (nconc out (nthcdr skip page))))
          (setq off (+ off page-size)))))
    out))

(defconst helm-rgfd-fuzz--patterns
  '("re" "ren" "rend" "render" "Render" "RENDER" "rE" "alpha" "alpha_1"
    "alpha_10" "common" "token" "-flag" "a.b" "a\\.b" "a\\+b" "foo\\("
    "foo(bar)" "\\[abc\\]" "^int" "end$" "caf\u00e9" "\u4e2d\u6587"
    "\U0001F600" "needle" "mod_" "pkg0" "return" "void" "zzz_none"
    "a(b" "[unclosed" "*bad" "" "e" "x" "newline"
    ;; Multi-term, negation, escaping, smart-case, paren-injection:
    "render void" "void render" "Render return" "return Render"
    "common token -flag" "render !util" "mod_ !render" "!alpha"
    "render !" "foo\\ bar" "dos\\ line" "\\!render"
    "render  void " "a( b)" "render foo(" "render ![" "xxxx render")
  "Pattern pool covering literal, smart-case, regex, multi-term, invalid, unicode.")

(defun helm-rgfd-fuzz--pick (seq state)
  "Pick a random element from SEQ using random STATE."
  (nth (cl-random (length seq) state) seq))

(defun helm-rgfd-fuzz--ours-rg (cands root)
  "Convert rg CANDS in ROOT to (REL LINE COL TEXT)."
  (mapcar (lambda (cand)
            (pcase-let ((`(,file ,line ,col) (cdr cand)))
              (let* ((disp (car cand))
                     (lpos (text-property-any 0 (length disp) 'face
                                              'helm-rgfd-line-number disp))
                     (tpos (string-search ":" disp lpos)))
                (list (file-relative-name file root) line col
                      (substring-no-properties disp (1+ tpos))))))
          cands))

(defun helm-rgfd-fuzz--ours-fd (cands root)
  "Convert fd CANDS in ROOT to relative names."
  (mapcar (lambda (cand) (file-relative-name (cdr cand) root)) cands))

(defun helm-rgfd-fuzz-run (&optional n-cases seed)
  "Run N-CASES (default 1000) randomized differential fuzz cases with SEED."
  (let* ((n-cases (or n-cases 1000))
         (seed (or seed 42))
         (state (cl-make-random-state seed))
         (root (file-name-as-directory (make-temp-file "helm-rgfd-fuzz-" t)))
         (direct-rg-cache (make-hash-table :test 'equal))
         (direct-fd-cache (make-hash-table :test 'equal))
         (narrowed-hits 0)
         (rerun-above-thresh 0)
         (overflow-hits 0)
         (error-hits 0)
         (t0 (float-time)))
    (unwind-protect
        (progn
          (helm-rgfd-fuzz--make-corpus root)
          (dotimes (case-i n-cases)
            (let* ((hidden (= 0 (cl-random 4 state)))
                   ;; Vary narrowing threshold so BOTH narrowed and async-rerun
                   ;; paths are heavily exercised!
                   (helm-rgfd--narrow-max-count
                    (helm-rgfd-fuzz--pick '(10 50 500 5000) state))
                   (helm-rgfd-min-input-length
                    (helm-rgfd-fuzz--pick '(1 2 3) state))
                   (helm-rgfd-match-style
                    (helm-rgfd-fuzz--pick '(any-order any-order ordered) state))
                   ;; Occasionally set a low safety limit to fuzz overflow handling.
                   (low-limit (= 0 (cl-random 25 state)))
                   (helm-rgfd-max-matches (if low-limit 25 2000000))
                   (page-size (helm-rgfd-fuzz--pick '(5 13 25 100) state))
                   (steps (+ 1 (cl-random 5 state)))
                   (session (helm-rgfd--make-session root hidden))
                   (final-pat nil))
              (unwind-protect
                  (progn
                    ;; Run random transition schedule (extensions, backspaces, stops).
                    (dotimes (step steps)
                      (let ((pat (if (and final-pat
                                          (> (length final-pat) 1)
                                          (= 0 (cl-random 3 state)))
                                     ;; Extend or backspace previous pattern.
                                     (if (= 0 (cl-random 2 state))
                                         (substring final-pat 0 (1- (length final-pat)))
                                       (concat final-pat
                                               (helm-rgfd-fuzz--pick '("r" "e" "_" "1" "E") state)))
                                   (helm-rgfd-fuzz--pick helm-rgfd-fuzz--patterns state))))
                        (setq final-pat pat)
                        (helm-rgfd--set-pattern session pat)
                        (if (and (< step (1- steps)) (= 0 (cl-random 3 state)))
                            ;; Mid-search paging + interruption (simulates paging/C-g while streaming).
                            (progn
                              (accept-process-output nil 0.004)
                              (dolist (tool '(rg fd))
                                (when-let* ((s (helm-rgfd--search-of session tool)))
                                  (helm-rgfd--poll-buffer s)
                                  (when (> (helm-rgfd--search-count s) 0)
                                    (let ((cnt (helm-rgfd--search-count s)))
                                      (dolist (off (list 0 (/ cnt 2) (max 0 (- cnt page-size))))
                                        (setf (helm-rgfd--search-page-offset s) off)
                                        (let ((p (helm-rgfd--search-page s root page-size)))
                                          (when (null p)
                                            (error "Case %d mid-stream empty page tool=%S off=%d cnt=%d"
                                                   case-i tool off cnt))))))))
                              (helm-rgfd--stop-searches session))
                          (helm-rgfd-fuzz--wait session)
                          (when-let* ((rg (helm-rgfd--search-of session 'rg)))
                            (when (helm-rgfd--search-narrowed rg)
                              (cl-incf narrowed-hits))
                            (when (and (not (helm-rgfd--search-narrowed rg))
                                       (> (helm-rgfd--search-count rg)
                                          helm-rgfd--narrow-max-count))
                              (cl-incf rerun-above-thresh))))))
                    ;; Final settle and differential verification.
                    (helm-rgfd-fuzz--wait session)
                    (if (not (helm-rgfd--pattern-long-enough-p final-pat))
                        (progn
                          (when (helm-rgfd--search-of session 'rg)
                            (error "Case %d: expected nil rg for short pattern %S" case-i final-pat))
                          (when (helm-rgfd--search-of session 'fd)
                            (error "Case %d: expected nil fd for short pattern %S" case-i final-pat)))
                      ;; Verify rg
                      (let* ((style helm-rgfd-match-style)
                             (multi (helm-rgfd--multi-term-p
                                     (helm-rgfd--parse-pattern final-pat)))
                             (key (list hidden style final-pat))
                             (exp-rg (or (gethash key direct-rg-cache)
                                         (puthash key (helm-rgfd-fuzz--direct-rg-multi
                                                       root final-pat hidden style)
                                                  direct-rg-cache)))
                             (exp-fd (or (gethash key direct-fd-cache)
                                         (puthash key (helm-rgfd-fuzz--direct-fd-multi
                                                       root final-pat hidden style)
                                                  direct-fd-cache)))
                             (rg (helm-rgfd--search-of session 'rg))
                             (fd (helm-rgfd--search-of session 'fd)))
                        (cond
                         ((eq (car exp-rg) 'error)
                          (cl-incf error-hits)
                          (unless (eq (helm-rgfd--search-status rg) 'error)
                            (error "Case %d rg pat=%S style=%S expected error, got %S"
                                   case-i final-pat style (helm-rgfd--search-status rg))))
                         ((eq (helm-rgfd--search-status rg) 'overflow)
                          (cl-incf overflow-hits)
                          (unless (> (length (cdr exp-rg)) helm-rgfd-max-matches)
                            (error "Case %d rg pat=%S unexpected overflow (exp=%d limit=%d)"
                                   case-i final-pat (length (cdr exp-rg)) helm-rgfd-max-matches))
                          (unless (string-match-p "too many matches"
                                                  (helm-rgfd--header session 'rg "Content"))
                            (error "Case %d rg missing overflow header" case-i)))
                         (t
                          (unless (eq (helm-rgfd--search-status rg) 'done)
                            (error "Case %d rg pat=%S style=%S expected done, got %S"
                                   case-i final-pat style (helm-rgfd--search-status rg)))
                          (unless (= (helm-rgfd--search-count rg) (length (cdr exp-rg)))
                            (error "Case %d rg pat=%S style=%S count=%d != direct=%d"
                                   case-i final-pat style (helm-rgfd--search-count rg)
                                   (length (cdr exp-rg))))
                          (let ((ours (helm-rgfd-fuzz--ours-rg
                                       (helm-rgfd-fuzz--extract-all-by-paging
                                        session 'rg page-size)
                                       root)))
                            (if multi
                                ;; In multi-term mode col is computed from earliest visible match
                                ;; and rg's --max-columns-preview suffix count may differ from
                                ;; single-term rg; verify exact (REL LINE) and exact text (modulo
                                ;; truncated-line preview suffix).
                                (unless (and (= (length ours) (length (cdr exp-rg)))
                                             (cl-every
                                              (lambda (a b)
                                                (and (equal (nth 0 a) (nth 0 b))
                                                     (eql (nth 1 a) (nth 1 b))
                                                     (or (equal (nth 3 a) (nth 3 b))
                                                         (and (string-match-p helm-rgfd--truncated-regexp (nth 3 a))
                                                              (string-match-p helm-rgfd--truncated-regexp (nth 3 b))))))
                                              ours (cdr exp-rg)))
                                  (error "Case %d rg multi pat=%S style=%S hidden=%S mismatch"
                                         case-i final-pat style hidden))
                              (unless (equal ours (cdr exp-rg))
                                (error "Case %d rg pat=%S hidden=%S paged set mismatch (ours=%d exp=%d)"
                                       case-i final-pat hidden (length ours) (length (cdr exp-rg))))))))
                        ;; Verify fd
                        (cond
                         ((eq (car exp-fd) 'error)
                          (unless (eq (helm-rgfd--search-status fd) 'error)
                            (error "Case %d fd pat=%S expected error, got %S"
                                   case-i final-pat (helm-rgfd--search-status fd))))
                         ((eq (helm-rgfd--search-status fd) 'overflow)
                          (unless (> (length (cdr exp-fd)) helm-rgfd-max-matches)
                            (error "Case %d fd pat=%S unexpected overflow" case-i final-pat)))
                         (t
                          (unless (eq (helm-rgfd--search-status fd) 'done)
                            (error "Case %d fd pat=%S expected done, got %S"
                                   case-i final-pat (helm-rgfd--search-status fd)))
                          (unless (= (helm-rgfd--search-count fd) (length (cdr exp-fd)))
                            (error "Case %d fd pat=%S count=%d != direct=%d"
                                   case-i final-pat (helm-rgfd--search-count fd)
                                   (length (cdr exp-fd))))
                          (let ((ours (helm-rgfd-fuzz--ours-fd
                                       (helm-rgfd-fuzz--extract-all-by-paging
                                        session 'fd page-size)
                                       root)))
                            (unless (equal ours (cdr exp-fd))
                              (error "Case %d fd pat=%S hidden=%S paged set mismatch"
                                     case-i final-pat hidden))))))))
                (helm-rgfd--session-stop session))
              ;; Check zero leaked processes and zero leaked buffers every case.
              (let ((leaked-p (cl-remove-if-not
                               (lambda (p) (and (string-prefix-p "helm-rgfd-" (process-name p))
                                                (process-live-p p)))
                               (process-list)))
                    (leaked-b (cl-remove-if-not
                               (lambda (b) (string-prefix-p " *helm-rgfd-" (buffer-name b)))
                               (buffer-list))))
                (when leaked-p
                  (error "Case %d leaked processes: %S" case-i leaked-p))
                (when leaked-b
                  (error "Case %d leaked buffers: %S" case-i leaked-b))))
            (when (= 0 (% (1+ case-i) 200))
              (princ (format "fuzz progress: %d/%d cases OK (%.1fs)\n"
                             (1+ case-i) n-cases (- (float-time) t0)))))
          (princ (format "FUZZ_PASS: %d/%d cases OK in %.1fs (narrowed=%d rerun_above_thresh=%d overflow=%d error=%d)\n"
                         n-cases n-cases (- (float-time) t0)
                         narrowed-hits rerun-above-thresh overflow-hits error-hits)))
      (delete-directory root t))))

(provide 'fuzz-batch)
;;; fuzz-batch.el ends here
