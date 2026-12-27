;;; helm-rgfd-test.el --- ERT tests for helm-rgfd  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 BooAA
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Batch tests: parsing, root detection, program detection, command
;; lines, actions, and the process driver (real rg and fd processes,
;; no helm window).  Interactive behaviour is tested by
;; test/harness/interactive_test.py.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'helm-rgfd)

(defvar helm-rgfd-test--timeout 20
  "Seconds to wait for rg and fd in a test.")

(defun helm-rgfd-test--write (root rel content)
  "Write CONTENT to file REL under ROOT, creating directories."
  (let ((file (expand-file-name rel root)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (set-buffer-multibyte t)
      (let ((coding-system-for-write 'utf-8-unix))
        (insert content)))
    file))

(defmacro helm-rgfd-test--with-tree (var files &rest body)
  "Bind VAR to a fresh temporary directory holding FILES and run BODY.
FILES is a list of (RELATIVE-NAME . CONTENT).  The directory is a
git work tree (an empty .git directory) so ignore files apply."
  (declare (indent 2))
  `(let ((,var (file-name-as-directory
                (make-temp-file "helm-rgfd-test-" t))))
     (unwind-protect
         (progn
           (make-directory (expand-file-name ".git" ,var))
           (dolist (f ,files)
             (helm-rgfd-test--write ,var (car f) (cdr f)))
           ,@body)
       (delete-directory ,var t))))

(defun helm-rgfd-test--session (root &optional hidden)
  "Return a new session searching ROOT, HIDDEN as in `helm-rgfd--run'."
  (helm-rgfd--make-session root hidden))

(defun helm-rgfd-test--wait (session)
  "Wait until the searches of SESSION are finished (including sorting)."
  (let ((deadline (+ (float-time) helm-rgfd-test--timeout)))
    (while (and (< (float-time) deadline)
                (cl-some (lambda (s)
                           (and s (or (helm-rgfd--search-busy-p s)
                                      (process-live-p
                                       (helm-rgfd--search-process s))
                                      (process-live-p
                                       (helm-rgfd--search-sort-process s))
                                      (timerp
                                       (helm-rgfd--search-sort-timer s)))))
                         (helm-rgfd--all-searches session)))
      (accept-process-output nil 0.02))
    (should (< (float-time) deadline))))

(defun helm-rgfd-test--search (root pattern &optional hidden)
  "Search PATTERN in ROOT; return the finished session."
  (let ((session (helm-rgfd-test--session root hidden)))
    (helm-rgfd--set-pattern session pattern)
    (helm-rgfd-test--wait session)
    session))

(defun helm-rgfd-test--all (session tool)
  "Return all parsed candidates of TOOL in SESSION."
  (helm-rgfd--search-all (helm-rgfd--search-of session tool)
                         (helm-rgfd--session-root session)))

(defun helm-rgfd-test--reals (session tool)
  "Return the real values found by TOOL in SESSION, sorted."
  (sort (mapcar #'cdr (helm-rgfd-test--all session tool))
        (lambda (a b) (string< (format "%S" a) (format "%S" b)))))

(defun helm-rgfd-test--our-processes ()
  "Return live processes started by helm-rgfd."
  (cl-remove-if-not (lambda (p) (and (string-prefix-p "helm-rgfd-" (process-name p))
                                     (process-live-p p)))
                    (process-list)))

(defun helm-rgfd-test--our-buffers ()
  "Return live hidden buffers created by helm-rgfd."
  (cl-remove-if-not (lambda (b) (string-prefix-p " *helm-rgfd-" (buffer-name b)))
                    (buffer-list)))

;;;; Parsing

(ert-deftest helm-rgfd-test-parse-sgr ()
  (should (equal (helm-rgfd--parse-sgr "plain") '("plain")))
  (should (equal (helm-rgfd--parse-sgr "a\e[0m\e[1mbc\e[0md\e[1me")
                 '("abcde" (1 . 3) (4 . 5))))
  (should (equal (helm-rgfd--strip-sgr "\e[0mx\e[0m") "x")))

(ert-deftest helm-rgfd-test-parse-rg-record ()
  (let ((cand (helm-rgfd--parse-rg
               "\e[0m./a:b/c.txt\e[0m\0\e[0m12\e[0m:\e[0m5\e[0m:\e[0mfoo \e[1mbar\e[0m baz\r"
               "/root/")))
    (should (equal (cdr cand) '("/root/a:b/c.txt" 12 5)))
    (should (equal (substring-no-properties (car cand)) "a:b/c.txt:12:foo bar baz"))
    (let ((pos (string-search "bar" (car cand))))
      (should (memq 'helm-rgfd-match
                    (ensure-list (get-text-property pos 'face (car cand)))))
      (should-not (memq 'helm-rgfd-match
                        (ensure-list (get-text-property (1- pos) 'face (car cand)))))))
  (should-not (helm-rgfd--parse-rg "no separator" "/"))
  (should-not (helm-rgfd--parse-rg "file\0garbage" "/")))

(ert-deftest helm-rgfd-test-parse-fd-record ()
  (let ((cand (helm-rgfd--parse-fd "./src/FooBar.cc" "/root/" "foobar")))
    (should (equal (cdr cand) "/root/src/FooBar.cc"))
    (should (equal (substring-no-properties (car cand)) "src/FooBar.cc"))
    (should (memq 'helm-rgfd-match
                  (ensure-list (get-text-property 4 'face (car cand))))))
  (should (equal (cdr (helm-rgfd--parse-fd "x.el" "/r/" "x")) "/r/x.el"))
  (should-not (helm-rgfd--parse-fd "" "/r/" "x")))

(ert-deftest helm-rgfd-test-highlight-literal ()
  (let ((s (helm-rgfd--highlight-literal "abcABC" "abc")))
    (should (get-text-property 0 'face s))
    (should (get-text-property 3 'face s)))
  ;; Smart case: an upper case letter makes it case sensitive.
  (let ((s (helm-rgfd--highlight-literal "abcABC" "ABC")))
    (should-not (get-text-property 0 'face s))
    (should (get-text-property 3 'face s)))
  ;; Regexps are not translated.
  (should-not (get-text-property
               0 'face (helm-rgfd--highlight-literal "aaa" "a+"))))

;;;; Root, programs and arguments

(ert-deftest helm-rgfd-test-root-project ()
  (helm-rgfd-test--with-tree root '(("sub/dir/f.txt" . "x\n"))
    (let ((default-directory (expand-file-name "sub/dir/" root)))
      (should (equal (helm-rgfd--root) root))
      (let ((helm-rgfd-use-project nil))
        (should (equal (helm-rgfd--root) default-directory))))))

(ert-deftest helm-rgfd-test-root-no-project ()
  (let ((dir (file-name-as-directory (make-temp-file "helm-rgfd-noproj-" t))))
    (unwind-protect
        (let ((default-directory dir))
          (should-not (project-current nil dir))
          (should (equal (helm-rgfd--root) dir))
          (should (equal (helm-rgfd--root (concat dir "x/..")) dir)))
      (delete-directory dir t))))

(defun helm-rgfd-test--fake-bin (dir name)
  "Create an executable named NAME in DIR."
  (let ((file (expand-file-name name dir)))
    (with-temp-file file (insert "#!/bin/sh\nexit 0\n"))
    (set-file-modes file #o755)
    file))

(ert-deftest helm-rgfd-test-fd-detection ()
  (let ((dir (make-temp-file "helm-rgfd-bin-" t)))
    (unwind-protect
        (let ((exec-path (list dir))
              (helm-rgfd-fd-executable nil))
          (should-not (helm-rgfd--fd-program))
          (helm-rgfd-test--fake-bin dir "fd")
          (should (equal (helm-rgfd--fd-program) (expand-file-name "fd" dir)))
          ;; Debian's name wins, since "fd" may be another program there.
          (helm-rgfd-test--fake-bin dir "fdfind")
          (should (equal (helm-rgfd--fd-program) (expand-file-name "fdfind" dir)))
          (delete-file (expand-file-name "fd" dir))
          (should (equal (helm-rgfd--fd-program) (expand-file-name "fdfind" dir)))
          (helm-rgfd-test--fake-bin dir "my-fd")
          (let ((helm-rgfd-fd-executable "my-fd"))
            (should (equal (helm-rgfd--fd-program) (expand-file-name "my-fd" dir))))
          (let ((helm-rgfd-rg-executable "nonexistent-rg"))
            (should-not (helm-rgfd--rg-program))))
      (delete-directory dir t))))

(ert-deftest helm-rgfd-test-args ()
  (let ((helm-rgfd-rg-extra-args '("--type" "cpp"))
        (helm-rgfd-fd-extra-args '("-e" "el"))
        (helm-rgfd-max-columns 120))
    (let ((rg (helm-rgfd--rg-args "-foo" nil)))
      (should (equal (last rg 4) '("-e" "-foo" "--" ".")))
      (should (member "--max-columns=120" rg))
      (should (member "cpp" rg))
      (should-not (member "--hidden" rg)))
    (should (member "--hidden" (helm-rgfd--rg-args "x" t)))
    (should (member "--no-ignore" (helm-rgfd--rg-args "x" t)))
    (let ((fd (helm-rgfd--fd-args "-foo" nil)))
      (should (equal (last fd 2) '("--" "-foo")))
      (should (member "el" fd))
      (should-not (member "--hidden" fd)))
    (should (member "--no-ignore" (helm-rgfd--fd-args "x" t)))))

;;;; Actions

(ert-deftest helm-rgfd-test-goto-line-column ()
  (helm-rgfd-test--with-tree root
      '(("u.txt" . "first\nh\u00e9ll\u00f6 w\u00f6rld needle here\n"))
    ;; Take the column from rg itself: it is a byte offset.
    (let* ((session (helm-rgfd-test--search root "needle")))
      (unwind-protect
          (let ((cand (cdr (car (helm-rgfd-test--all session 'rg)))))
            (should (equal (nth 1 cand) 2))
            (should (> (nth 2 cand) (length "h\u00e9ll\u00f6 w\u00f6rld ")))
            (let ((buf nil))
              (unwind-protect
                  (save-window-excursion
                    (helm-rgfd--visit-match cand #'find-file)
                    (setq buf (current-buffer))
                    (should (equal (buffer-file-name) (expand-file-name "u.txt" root)))
                    (should (looking-at "needle")))
                (when buf (kill-buffer buf)))))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-preview-buffers-killed ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "a\n") ("b.txt" . "b\n"))
    (let* ((session (helm-rgfd-test--session root))
           (a (expand-file-name "a.txt" root))
           (b (expand-file-name "b.txt" root))
           (keep (find-file-noselect b)))
      (unwind-protect
          (progn
            (save-window-excursion
              (helm-rgfd--fd-persistent session a)
              (helm-rgfd--fd-persistent session b))
            ;; Only the buffer created by the preview is tracked.
            (should (equal (helm-rgfd--session-previews session)
                           (list (get-file-buffer a))))
            (helm-rgfd--kill-previews session)
            (should-not (get-file-buffer a))
            (should (buffer-live-p keep)))
        (kill-buffer keep)))))

;;;; Process driver

(ert-deftest helm-rgfd-test-search-both ()
  (helm-rgfd-test--with-tree root
      '(("src/alpha.c" . "int needle = 1;\n")
        ("src/needle_file.h" . "nothing\n")
        ("doc/readme.txt" . "a needle\nand another needle\n"))
    (let ((session (helm-rgfd-test--search root "needle")))
      (unwind-protect
          (progn
            (should (equal (helm-rgfd-test--reals session 'rg)
                           (list (list (expand-file-name "doc/readme.txt" root) 1 3)
                                 (list (expand-file-name "doc/readme.txt" root) 2 13)
                                 (list (expand-file-name "src/alpha.c" root) 1 5))))
            (should (equal (helm-rgfd-test--reals session 'fd)
                           (list (expand-file-name "src/needle_file.h" root))))
            (should (eq (helm-rgfd--search-status (helm-rgfd--search-of session 'rg)) 'done))
            (should (eq (helm-rgfd--search-status (helm-rgfd--search-of session 'fd)) 'done))
            (should-not (helm-rgfd-test--our-processes)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-short-pattern ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "a\n"))
    (let ((helm-rgfd-min-input-length 3)
          (session (helm-rgfd-test--session root)))
      (helm-rgfd--set-pattern session "ab")
      (should-not (helm-rgfd--search-of session 'rg))
      (should-not (helm-rgfd--search-of session 'fd))
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-safety-limit ()
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 60
               collect (cons (format "d/match_%02d.txt" i) "match\nmatch\n"))
    ;; Match-count safety limit.
    (let* ((helm-rgfd-max-matches 7)
           (helm-rgfd-max-output-bytes nil)
           (session (helm-rgfd-test--search root "match")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of session 'rg))
                (fd (helm-rgfd--search-of session 'fd)))
            (should (eq (helm-rgfd--search-status rg) 'overflow))
            (should (> (helm-rgfd--search-count rg) 7))
            (should (string-match-p "too many matches"
                                    (helm-rgfd--header session 'rg "Content")))
            (should (eq (helm-rgfd--search-status fd) 'overflow))
            (should-not (helm-rgfd--narrowable-p rg "match_")))
        (helm-rgfd--session-stop session))
      (should-not (helm-rgfd-test--our-processes)))
    ;; Byte-size safety limit.
    (let* ((helm-rgfd-max-matches nil)
           (helm-rgfd-max-output-bytes 200)
           (session (helm-rgfd-test--search root "match")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of session 'rg)))
            (should (eq (helm-rgfd--search-status rg) 'overflow))
            (should (string-match-p "too many matches"
                                    (helm-rgfd--status-string rg))))
        (helm-rgfd--session-stop session))
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-hidden-and-ignored ()
  (helm-rgfd-test--with-tree root
      '((".gitignore" . "out/\n")
        ("visible.txt" . "token\n")
        ("out/ignored_token.txt" . "token\n")
        (".hidden/hidden_token.txt" . "token\n"))
    (let ((normal (helm-rgfd-test--search root "token"))
          (all (helm-rgfd-test--search root "token" t)))
      (unwind-protect
          (progn
            (should (equal (mapcar #'car (helm-rgfd-test--reals normal 'rg))
                           (list (expand-file-name "visible.txt" root))))
            (should-not (helm-rgfd-test--reals normal 'fd))
            (should (equal (mapcar #'car (helm-rgfd-test--reals all 'rg))
                           (list (expand-file-name ".hidden/hidden_token.txt" root)
                                 (expand-file-name "out/ignored_token.txt" root)
                                 (expand-file-name "visible.txt" root))))
            (should (equal (helm-rgfd-test--reals all 'fd)
                           (list (expand-file-name ".hidden/hidden_token.txt" root)
                                 (expand-file-name "out/ignored_token.txt" root)))))
        (helm-rgfd--session-stop normal)
        (helm-rgfd--session-stop all)))))

(ert-deftest helm-rgfd-test-error-status ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "a(b\n"))
    (let* ((session (helm-rgfd-test--search root "a(b"))
           (rg (helm-rgfd--search-of session 'rg)))
      (unwind-protect
          (progn
            (should (eq (helm-rgfd--search-status rg) 'error))
            (should (string-match-p "regex" (helm-rgfd--status-string rg)))
            (should-not (helm-rgfd-test--our-processes)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-missing-program ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "abc\n"))
    (let ((session (helm-rgfd-test--session root)))
      (unwind-protect
          (progn
            (setf (alist-get 'rg (helm-rgfd--session-programs session)) "/nonexistent/rg")
            (helm-rgfd--set-pattern session "abc")
            (helm-rgfd-test--wait session)
            (should (eq (helm-rgfd--search-status (helm-rgfd--search-of session 'rg))
                        'error))
            (should-not (helm-rgfd-test--our-processes)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-stale-processes-killed ()
  ;; A tree big enough that rg and fd are still running when the
  ;; pattern changes.
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 3000
               collect (cons (format "d%02d/f%04d.txt" (% i 30) i)
                             "alpha beta gamma\n"))
    (let ((session (helm-rgfd-test--session root))
          (old nil))
      (dolist (p '("al" "alp" "alph" "alpha" "alpha " "alpha b"))
        (helm-rgfd--set-pattern session p)
        (push (helm-rgfd--search-process (helm-rgfd--search-of session 'rg)) old)
        (push (helm-rgfd--search-process (helm-rgfd--search-of session 'fd)) old))
      ;; Every replaced process is gone at once, not just later.
      (dolist (proc (cddr old))
        (should-not (process-live-p proc)))
      (helm-rgfd-test--wait session)
      (should (> (helm-rgfd--search-count (helm-rgfd--search-of session 'rg)) 0))
      (helm-rgfd--session-stop session)
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-stale-results-shown-until-new ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "foo\nfoobar\n"))
    (let ((helm-rgfd-narrow nil)
          (session (helm-rgfd-test--search root "foo")))
      (unwind-protect
          (let ((old (helm-rgfd--displayed session 'rg)))
            (should (= (length old) 2))
            (helm-rgfd--set-pattern session "foob")
            ;; Nothing read yet: the previous results are still visible.
            (should (equal (helm-rgfd--displayed session 'rg) old))
            (should (equal (helm-rgfd--status-string (helm-rgfd--search-of session 'rg))
                           "updating..."))
            (helm-rgfd-test--wait session)
            (should (= (length (helm-rgfd--displayed session 'rg)) 1)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-refresh-matches ()
  (helm-rgfd-test--with-tree root '(("a/needle.txt" . "needle\n"))
    (let* ((session (helm-rgfd-test--search root "needle")))
      (unwind-protect
          (let* ((helm-sources (list (helm-rgfd--make-source session 'rg)
                                     (helm-rgfd--make-source session 'fd)))
                 (helm-pattern "needle")
                 (helm-source-filter nil)
                 (matches (helm-rgfd--refresh-matches session)))
            (should (equal (mapcar (lambda (l) (mapcar #'cdr l)) matches)
                           (list (list (list (expand-file-name "a/needle.txt" root) 1 1))
                                 (list (expand-file-name "a/needle.txt" root)))))
            ;; Sources filtered out by the user are skipped, as `helm-update' does.
            (let ((helm-source-filter '("Files (fd)")))
              (should (= (length (helm-rgfd--refresh-matches session)) 1))))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-paging-and-headers ()
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 25 collect (cons (format "f%02d.txt" i) "cap\n"))
    (let* ((helm-rgfd-page-size 6)
           (session (helm-rgfd-test--search root "cap")))
      (unwind-protect
          (let* ((rg (helm-rgfd--search-of session 'rg))
                 (all (helm-rgfd-test--all session 'rg)))
            (should (= (length all) 25))
            (should (= (length (helm-rgfd--displayed session 'rg)) 6))
            (should (equal (helm-rgfd--displayed session 'rg) (seq-take all 6)))
            (should (string-match-p "\\[25, 1-6\\]"
                                    (helm-rgfd--header session 'rg "Content")))
            ;; Advance to middle page.
            (setf (helm-rgfd--search-page-offset rg) 10)
            (should (equal (helm-rgfd--displayed session 'rg)
                           (cl-subseq all 10 16)))
            (should (string-match-p "\\[25, 11-16\\]"
                                    (helm-rgfd--header session 'rg "Content")))
            ;; Jump to last page.
            (setf (helm-rgfd--search-page-offset rg) 19)
            (should (equal (helm-rgfd--displayed session 'rg)
                           (cl-subseq all 19 25)))
            (should (string-match-p "\\[25, 20-25\\]"
                                    (helm-rgfd--header session 'rg "Content")))
            ;; Jump back to start.
            (setf (helm-rgfd--search-page-offset rg) 0)
            (should (equal (helm-rgfd--displayed session 'rg) (seq-take all 6))))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-session-stop ()
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 2000
               collect (cons (format "d%02d/f%04d.txt" (% i 20) i) "zzz\n"))
    (let ((session (helm-rgfd-test--session root)))
      (helm-rgfd--set-pattern session "zz")
      (helm-rgfd--schedule-refresh session)
      (helm-rgfd--session-stop session)
      (should-not (helm-rgfd--session-timer session))
      (should-not (helm-rgfd-test--our-processes))
      ;; Candidates of an ended session never restart processes.
      (let ((helm-pattern "zzz"))
        (helm-rgfd--candidates session 'rg))
      (should-not (helm-rgfd-test--our-processes)))))


;;;; Property tests: same results as running rg and fd directly

(defconst helm-rgfd-test--corpus
  `(("src/main.c" . "int main(void) {\n  return render_frame(argc);\n}\n")
    ("src/Render.cc" . "void Render() {}\nvoid render() {}\nRENDER_ALL();\n")
    ("src/specials.txt"
     . "a.b axb a+b\nfoo(bar) foo bar\nx+y=z\n[abc] abc\nstart here\nthe end\n-x flag\n")
    ("docs/unicode.txt"
     . "caf\u00e9 cr\u00e8me br\u00fbl\u00e9e\n\u4e2d\u6587\u641c\u7d22 \u6e2c\u8a66\nemoji \U0001F600 smile\nna\u00efve CAF\u00c9\n")
    ("docs/with space name.md" . "space in name\nfoo bar baz\n")
    ("docs/colon:name.txt" . "colon file render\n")
    ("win/crlf.txt" . "dos line render\r\nsecond line\r\n")
    ("tabs/t.txt" . "\tindented\trender\n")
    ("long/line.txt" . ,(concat (make-string 400 ?x) " render tail\nshort render\n"))
    ("deep/a/b/c/d/e/f/g/h/render_deep.txt" . "deep render\n")
    (".hidden/secret.txt" . "render hidden\n")
    ("out/gen.txt" . "render ignored\n")
    (".gitignore" . "out/\n"))
  "Files of the property test tree.")

(defconst helm-rgfd-test--queries
  '("render" "Render" "RENDER" "re" "a.b" "a\\.b" "foo\\(" "foo(bar)" "x\\+y"
    "\\[abc\\]" "^start" "end$" "fo+" "b.r" "caf\u00e9" "CAF\u00c9" "\u4e2d\u6587"
    "\U0001F600" "foo\\ bar" "-x" "\\.txt$" "name" "deep" "line" "zzz_nothing"
    "re.der" "[Rr]ender" "\\bend\\b" "\u00e9e")
  "Queries of the property tests, including regexp operators.")

(defun helm-rgfd-test--direct-rg (root pattern hidden)
  "Run rg directly for PATTERN in ROOT; return (REL LINE COL TEXT) list."
  (let ((default-directory root)
        (pat (or (car (car (helm-rgfd--parse-pattern pattern))) pattern))
        res)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (apply #'call-process (helm-rgfd--rg-program) nil t nil
               (append '("--no-heading" "--line-number" "--column" "--null"
                         "--color=never" "--smart-case")
                       (and helm-rgfd-max-columns
                            (list (format "--max-columns=%d" helm-rgfd-max-columns)
                                  "--max-columns-preview"))
                       (and hidden '("--hidden" "--no-ignore" "--glob=!.git"))
                       (list "-e" pat "--" "."))))
      (goto-char (point-min))
      (while (re-search-forward "^\\(?:\\./\\)?\\([^\0]*\\)\0\\([0-9]+\\):\\([0-9]+\\):\\(.*\\)$" nil t)
        (push (list (match-string 1) (string-to-number (match-string 2))
                    (string-to-number (match-string 3))
                    (string-remove-suffix "\r" (match-string 4)))
              res)))
    res))

(defun helm-rgfd-test--direct-fd (root pattern hidden)
  "Run fd + rg --null-data directly on relative paths in ROOT."
  (let ((default-directory root)
        (pat (or (car (car (helm-rgfd--parse-pattern pattern))) pattern)))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (apply #'call-process (helm-rgfd--fd-program) nil t nil
               (append '("--color=never" "--print0" "--strip-cwd-prefix"
                         "--type" "f" "--type" "l")
                       (and hidden '("--hidden" "--no-ignore" "--exclude" ".git"))
                       (list "--" "")))
        (let ((code (call-process-region
                     (point-min) (point-max) (helm-rgfd--rg-program) t t nil
                     "-a" "--color=never" "--null-data" "--smart-case" "-e" pat)))
          (when (memq code '(0 1))
            (split-string (buffer-string) "\0" t)))))))

(defun helm-rgfd-test--ours-rg (session root)
  "Return the rg results of SESSION in ROOT as (REL LINE COL TEXT)."
  (mapcar (lambda (cand)
            (pcase-let ((`(,file ,line ,col) (cdr cand)))
              (let* ((disp (car cand))
                     (lpos (text-property-any 0 (length disp) 'face
                                              'helm-rgfd-line-number disp))
                     (tpos (string-search ":" disp lpos)))
                (list (file-relative-name file root) line col
                      (substring-no-properties disp (1+ tpos))))))
          (helm-rgfd-test--all session 'rg)))

(defun helm-rgfd-test--ours-fd (session)
  "Return the fd results of SESSION as relative names."
  (mapcar (lambda (cand) (substring-no-properties (car cand)))
          (helm-rgfd-test--all session 'fd)))

(defun helm-rgfd-test--sorted (list)
  "Return LIST sorted by printed representation."
  (sort (copy-sequence list)
        (lambda (a b) (string< (format "%S" a) (format "%S" b)))))

(ert-deftest helm-rgfd-test-property-same-as-direct ()
  "Results equal running rg and fd directly, for many queries."
  (helm-rgfd-test--with-tree root helm-rgfd-test--corpus
    (let ((helm-rgfd-min-input-length 1)
          (helm-rgfd-narrow nil))
      (dolist (hidden '(nil t))
        (dolist (q helm-rgfd-test--queries)
          (let* ((session (helm-rgfd-test--search root q hidden))
                 (ours-rg (helm-rgfd-test--ours-rg session root))
                 (ours-fd (helm-rgfd-test--ours-fd session)))
            (unwind-protect
                (ert-info ((format "query %S hidden %S" q hidden))
                  ;; No duplicates.
                  (should (= (length ours-rg) (length (delete-dups (copy-sequence ours-rg)))))
                  (should (= (length ours-fd) (length (delete-dups (copy-sequence ours-fd)))))
                  (should (equal (helm-rgfd-test--sorted ours-rg)
                                 (helm-rgfd-test--sorted
                                  (helm-rgfd-test--direct-rg root q hidden))))
                  (should (equal (helm-rgfd-test--sorted ours-fd)
                                 (helm-rgfd-test--sorted
                                  (helm-rgfd-test--direct-fd root q hidden)))))
              (helm-rgfd--session-stop session))))))))

(ert-deftest helm-rgfd-test-property-jump-targets ()
  "Every content match jumps to a position where the query matches."
  (helm-rgfd-test--with-tree root helm-rgfd-test--corpus
    (let ((helm-rgfd-min-input-length 1)
          (helm-rgfd-narrow nil))
      (dolist (q '("render" "caf\u00e9" "\u6e2c\u8a66" "smile" "br\u00fbl\u00e9e" "tail"))
        (let ((session (helm-rgfd-test--search root q)))
          (unwind-protect
              (dolist (cand (helm-rgfd-test--all session 'rg))
                (ert-info ((format "query %S candidate %S" q (cdr cand)))
                  (let (buf)
                    (unwind-protect
                        (save-window-excursion
                          (helm-rgfd--visit-match (cdr cand) #'find-file)
                          (setq buf (current-buffer))
                          (should (= (line-number-at-pos) (nth 1 (cdr cand))))
                          (let ((case-fold-search (helm-rgfd--smart-case-fold q)))
                            (should (looking-at (regexp-quote q)))))
                      (when buf (kill-buffer buf))))))
            (helm-rgfd--session-stop session)))))))

(ert-deftest helm-rgfd-test-binary-and-long-lines ()
  (helm-rgfd-test--with-tree root
      `(("bin/blob.bin" . ,(concat "abc\0render\0" (make-string 10 ?z)))
        ("min/x.min.js" . ,(concat (mapconcat #'identity (make-list 2000 "word") ";")
                                   ";render;" (make-string 1000 ?y) "\n")))
    (let* ((session (helm-rgfd-test--search root "render"))
           (rg (helm-rgfd-test--all session 'rg)))
      (unwind-protect
          (progn
            ;; The binary file is skipped, the long line shown truncated.
            (should (= (length rg) 1))
            (should (string-match-p "min/x.min.js:1:word;word" (car (car rg))))
            (should (< (length (car (car rg))) 400)))
        (helm-rgfd--session-stop session)))))

(defun helm-rgfd-test--feed (tool records pattern seed)
  "Feed RECORDS of TOOL to the filter in random chunks; check snapshots.
Return all final parsed candidates."
  (let* ((session (helm-rgfd--session-create :root "/r/" :tools (list tool)))
         (buf (helm-rgfd--make-buffer tool))
         (search (helm-rgfd--search-create :tool tool :pattern pattern :buffer buf))
         (proc (make-pipe-process :name "helm-rgfd-test-dummy" :noquery t
                                  :buffer nil :sentinel #'ignore))
         (data (encode-coding-string (apply #'concat records) 'utf-8-unix))
         (state (cl-make-random-state seed))
         (pos 0) (prev nil))
    (unwind-protect
        (progn
          (setf (helm-rgfd--search-process search) proc
                (helm-rgfd--session-searches session) (list (cons tool search)))
          (while (< pos (length data))
            (let ((end (min (length data) (+ pos 1 (cl-random 300 state)))))
              (helm-rgfd--filter session search proc (substring data pos end))
              (setq pos end)
              (let ((now (helm-rgfd--search-all search "/r/")))
                ;; Append only: what was shown stays, in the same order.
                (should (equal prev (cl-subseq now 0 (length prev))))
                (setq prev now))))
          prev)
      (helm-rgfd--session-stop session)
      (delete-process proc))))

(ert-deftest helm-rgfd-test-chunked-output ()
  "Records split at any byte arrive exactly once, in order."
  (dolist (seed '(1 2 3 4 5))
    (let* ((n 500)
           (rg (cl-loop for i below n collect
                        (format "\e[0m./d/f%d.txt\e[0m\0\e[0m%d\e[0m:\e[0m3\e[0m:\e[0mab\e[0m\e[1mstream\e[0m \u00e9 %d\n"
                                i (1+ i) i)))
           (fd (cl-loop for i below n collect (format "./d/stream_%d.txt\0" i)))
           (rg-final (helm-rgfd-test--feed 'rg rg "stream" seed))
           (fd-final (helm-rgfd-test--feed 'fd fd "stream" seed)))
      (should (equal (mapcar #'cdr rg-final)
                     (cl-loop for i below n collect
                              (list (format "/r/d/f%d.txt" i) (1+ i) 3))))
      (should (equal (mapcar #'substring-no-properties (mapcar #'car rg-final))
                     (cl-loop for i below n collect
                              (format "d/f%d.txt:%d:abstream \u00e9 %d" i (1+ i) i))))
      (should (equal (mapcar #'cdr fd-final)
                     (cl-loop for i below n collect
                              (format "/r/d/stream_%d.txt" i)))))))

;;;; Narrowing

(ert-deftest helm-rgfd-test-literal-p ()
  (should (helm-rgfd--literal-p "render frame"))
  (should (helm-rgfd--literal-p "Foo_bar-1"))
  (dolist (p '("a.b" "a*" "(x" "x|y" "\\d" "[a]" "^a" "a$" "a+" "a?" "{1}" "caf\u00e9" ""))
    (should-not (helm-rgfd--literal-p p))))

(ert-deftest helm-rgfd-test-narrowing-equals-search ()
  "Narrowed results are exactly the results of a new search."
  (helm-rgfd-test--with-tree root helm-rgfd-test--corpus
    (let ((helm-rgfd-min-input-length 1))
      (dolist (chain '(("re" "ren" "rend" "render" "render_")
                       ("e" "en" "end")
                       ("foo" "foo b" "foo bar")
                       ("r" "rE" "rEN")
                       ("in" "line" "lines")))
        (let ((session (helm-rgfd-test--session root)))
          (dolist (q chain)
            (helm-rgfd--set-pattern session q)
            (helm-rgfd-test--wait session)
            (let ((fresh (helm-rgfd-test--search root q))
                  (narrowed-p (cl-some #'helm-rgfd--search-narrowed
                                       (helm-rgfd--all-searches session))))
              (ert-info ((format "chain %S query %S narrowed %S" chain q narrowed-p))
                (dolist (tool '(rg fd))
                  (should (equal-including-properties
                           (helm-rgfd-test--sorted (helm-rgfd-test--all session tool))
                           (helm-rgfd-test--sorted (helm-rgfd-test--all fresh tool))))))
              (helm-rgfd--session-stop fresh)))
          (helm-rgfd--session-stop session))
        ;; The later patterns of a chain were narrowed, not searched.
        (let ((session (helm-rgfd-test--session root)))
          (helm-rgfd--set-pattern session (car chain))
          (helm-rgfd-test--wait session)
          (helm-rgfd--set-pattern session (cadr chain))
          ;; fd always can; rg not after the truncated long line.
          (should (helm-rgfd--search-narrowed (helm-rgfd--search-of session 'fd)))
          (should (eq (helm-rgfd--search-narrowed (helm-rgfd--search-of session 'rg))
                      (not (member (car chain) '("re" "e" "r")))))
          (helm-rgfd--session-stop session)
          (should-not (helm-rgfd-test--our-processes)))))))

(ert-deftest helm-rgfd-test-narrowing-not-used-when-unsafe ()
  (helm-rgfd-test--with-tree root helm-rgfd-test--corpus
    (let ((helm-rgfd-min-input-length 1))
      (cl-flet ((narrowed (old new)
                  (let ((session (helm-rgfd-test--session root)))
                    (helm-rgfd--set-pattern session old)
                    (helm-rgfd-test--wait session)
                    (helm-rgfd--set-pattern session new)
                    (prog1 (mapcar (lambda (s) (cons (helm-rgfd--search-tool s)
                                                     (helm-rgfd--search-narrowed s)))
                                   (helm-rgfd--all-searches session))
                      (helm-rgfd--session-stop session)))))
        ;; Regexp operators, non-ASCII, not an extension.
        (should-not (cl-some #'cdr (narrowed "a" "a.b")))
        (should-not (cl-some #'cdr (narrowed "caf" "caf\u00e9")))
        (should-not (cl-some #'cdr (narrowed "render" "rend")))
        (should-not (cl-some #'cdr (narrowed "Re" "re")))
        ;; Overflowed previous search.
        (let ((helm-rgfd-max-matches 2))
          (should-not (cl-some #'cdr (narrowed "e" "en"))))
        ;; Above narrowing size threshold.
        (let ((helm-rgfd--narrow-max-count 2))
          (should-not (cl-some #'cdr (narrowed "e" "en"))))
        ;; Extra arguments may change the matching.
        (let ((helm-rgfd-rg-extra-args '("-w")))
          (should (equal (narrowed "foo" "foo ") '((rg) (fd . t)))))
        ;; A truncated line in the previous results.
        (should (equal (narrowed "r" "re") '((rg) (fd . t))))
        (let ((helm-rgfd-narrow nil))
          (should-not (cl-some #'cdr (narrowed "re" "ren"))))))))

(ert-deftest helm-rgfd-test-fd-buffer-time-detection ()
  (let ((fd (helm-rgfd--fd-program)))
    (should (member "--max-buffer-time=0" (helm-rgfd--fd-args "x" nil fd))))
  (let ((dir (make-temp-file "helm-rgfd-bin-" t)))
    (unwind-protect
        (let ((old-fd (expand-file-name "old-fd" dir)))
          ;; An fd that rejects unknown options.
          (with-temp-file old-fd
            (insert "#!/bin/sh\nfor a; do [ \"$a\" = --max-buffer-time=0 ] && exit 2; done\nexit 0\n"))
          (set-file-modes old-fd #o755)
          (should-not (member "--max-buffer-time=0"
                              (helm-rgfd--fd-args "x" nil old-fd))))
      (delete-directory dir t))))

;;;; Completeness

(defun helm-rgfd-test--script (dir name body)
  "Create an executable shell script NAME in DIR running BODY."
  (let ((file (expand-file-name name dir)))
    (with-temp-file file (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes file #o755)
    file))

(defun helm-rgfd-test--fake-rg-session (root body)
  "Return a session in ROOT whose rg is a script running BODY."
  (let ((session (helm-rgfd-test--session root)))
    (setf (alist-get 'rg (helm-rgfd--session-programs session))
          (helm-rgfd-test--script root "fake-rg" body))
    session))

(ert-deftest helm-rgfd-test-last-record-without-newline ()
  "The last record is kept when the output does not end in a separator."
  (helm-rgfd-test--with-tree root '(("x" . "x\n"))
    (let ((session (helm-rgfd-test--fake-rg-session
                    root "printf 'a.txt\\0001:1:first\\nb.txt\\0002:3:last'")))
      (unwind-protect
          (progn
            (helm-rgfd--set-pattern session "last")
            (helm-rgfd-test--wait session)
            (should (equal (mapcar #'cdr (helm-rgfd-test--all session 'rg))
                           (list (list (concat root "a.txt") 1 1)
                                 (list (concat root "b.txt") 2 3))))
            (should (eq (helm-rgfd--search-status (helm-rgfd--search-of session 'rg))
                        'done)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-killed-search-not-complete ()
  "A process killed by a signal is never treated as complete."
  (helm-rgfd-test--with-tree root '(("x" . "x\n"))
    (let ((session (helm-rgfd-test--fake-rg-session
                    root "printf 'a.txt\\0001:1:kswap\\n'; kill -9 $$")))
      (unwind-protect
          (progn
            (helm-rgfd--set-pattern session "kswap")
            (helm-rgfd-test--wait session)
            (let ((rg (helm-rgfd--search-of session 'rg)))
              (should (eq (helm-rgfd--search-status rg) 'error))
              (should (= (helm-rgfd--search-count rg) 1))
              (should-not (helm-rgfd--narrowable-p rg "kswapd"))))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-stopped-or-capped-search-not-narrowed ()
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 50 collect (cons (format "f%02d.txt" i) "kswap kswapd\n"))
    (let ((session (helm-rgfd-test--session root)))
      ;; Stopped by new input.
      (helm-rgfd--set-pattern session "kswap")
      (helm-rgfd--stop-searches session)
      (dolist (s (helm-rgfd--all-searches session))
        (should-not (helm-rgfd--narrowable-p s "kswapd")))
      ;; Overflowed.
      (let ((helm-rgfd-max-matches 10))
        (helm-rgfd--set-pattern session "kswa")
        (helm-rgfd-test--wait session)
        (should (eq (helm-rgfd--search-status (helm-rgfd--search-of session 'rg))
                    'overflow))
        (should-not (helm-rgfd--narrowable-p (helm-rgfd--search-of session 'rg)
                                             "kswapd")))
      ;; Complete: narrowable, and equal to a fresh search.
      (helm-rgfd--set-pattern session "kswap")
      (helm-rgfd-test--wait session)
      (helm-rgfd--set-pattern session "kswapd")
      (should (helm-rgfd--search-narrowed (helm-rgfd--search-of session 'rg)))
      (should (= (length (helm-rgfd-test--all session 'rg)) 50))
      (helm-rgfd--session-stop session))))

(ert-deftest helm-rgfd-test-results-sorted-and-repeatable ()
  "Finished results are complete and in the same order on every run."
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 600
               collect (cons (format "d%02d/f%03d.c" (% i 37) i)
                             (if (= 0 (% i 7)) "x\nkswapd\nkswapd y\n" "kswapd\n")))
    (let ((helm-rgfd-narrow nil) runs)
      (dotimes (_ 5)
        (let* ((session (helm-rgfd-test--search root "kswapd"))
               (vis (mapcar #'cdr (helm-rgfd-test--all session 'rg))))
          (helm-rgfd--session-stop session)
          (push vis runs)))
      (should (= (length (car runs)) (length (helm-rgfd-test--direct-rg root "kswapd" nil))))
      (dolist (r (cdr runs)) (should (equal r (car runs))))
      (should (equal (car runs)
                     (sort (copy-sequence (car runs))
                           (lambda (a b)
                             (or (string< (car a) (car b))
                                 (and (string= (car a) (car b))
                                      (or (< (nth 1 a) (nth 1 b))
                                          (and (= (nth 1 a) (nth 1 b))
                                               (< (nth 2 a) (nth 2 b)))))))))))))

;;;; v0.4 buffer, paging, sort fallback, hygiene and encoding tests

(ert-deftest helm-rgfd-test-goto-record-both-separators ()
  "Random and sequential access work for both newline and NUL separators."
  (dolist (spec '((rg . "\n") (fd . "\0")))
    (let* ((tool (car spec))
           (sep (cdr spec))
           (buf (helm-rgfd--make-buffer tool))
           (n 200)
           (search (helm-rgfd--search-create :tool tool :pattern "x"
                                             :buffer buf :count n)))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (dotimes (i n)
                (insert (if (eq tool 'rg)
                            (format "./f%03d.c\0%d:1:x%d\n" i (1+ i) i)
                          (format "./f%03d_x.c\0" i)))))
            (dolist (idx '(0 1 50 199 198 100 101 99 2 0 150 75 195))
              (let ((cands (helm-rgfd--extract-records search idx 3 "/r/")))
                (should (= (length cands) (min 3 (- n idx))))
                (let ((first-real (cdr (car cands))))
                  (if (eq tool 'rg)
                      (should (equal first-real
                                     (list (format "/r/f%03d.c" idx) (1+ idx) 1)))
                    (should (equal first-real
                                   (format "/r/f%03d_x.c" idx))))))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest helm-rgfd-test-buffers-killed-on-replace-and-stop ()
  "Search data (temp files and hidden buffers) are freed on replace and stop."
  (let ((before (helm-rgfd-test--our-buffers)))
    (helm-rgfd-test--with-tree root '(("a.txt" . "alpha\nbeta\n"))
      (let ((session (helm-rgfd-test--session root)))
        (helm-rgfd--set-pattern session "alpha")
        (helm-rgfd-test--wait session)
        (let* ((s1 (helm-rgfd--search-of session 'rg))
               (f1 (helm-rgfd--search-file s1))
               (b1 (helm-rgfd--search-buffer s1)))
          (should (or (and f1 (file-exists-p f1)) (buffer-live-p b1)))
          (helm-rgfd--set-pattern session "beta")
          (when f1 (should-not (file-exists-p f1)))
          (when b1 (should-not (buffer-live-p b1)))
          (helm-rgfd-test--wait session)
          (let* ((s2 (helm-rgfd--search-of session 'rg))
                 (f2 (helm-rgfd--search-file s2))
                 (b2 (helm-rgfd--search-buffer s2)))
            (should (or (and f2 (file-exists-p f2)) (buffer-live-p b2)))
            (helm-rgfd--session-stop session)
            (when f2 (should-not (file-exists-p f2)))
            (when b2 (should-not (buffer-live-p b2)))))))
    (should (equal (helm-rgfd-test--our-buffers) before))))

(ert-deftest helm-rgfd-test-file-stride-index-and-chunk-boundary ()
  "File-backed stride indexing handles multi-stride files and split chunks."
  (dolist (spec '((rg . "\n") (fd . "\0")))
    (let* ((tool (car spec))
           (sep (cdr spec))
           (tmp (make-temp-file "helm-rgfd-test-stride-"))
           (n 2500)
           (helm-rgfd--scan-chunk 4096) ; force many chunk splits mid-record
           (search (helm-rgfd--search-create :tool tool :pattern "x"
                                             :file tmp
                                             :index (helm-rgfd--make-index)
                                             :index-len 1)))
      (unwind-protect
          (progn
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (dotimes (i n)
                (insert (if (eq tool 'rg)
                            (format "./f%04d.c\0%d:1:x%d\n" i (1+ i) i)
                          (format "./f%04d_x.c\0" i))))
              (let ((coding-system-for-write 'binary))
                (write-region (point-min) (point-max) tmp nil 'silent)))
            (while (< (helm-rgfd--search-file-pos search)
                      (helm-rgfd--file-size tmp))
              (helm-rgfd--poll-file search))
            (should (= (helm-rgfd--search-count search) n))
            (should (= (helm-rgfd--search-index-len search)
                       (1+ (/ n helm-rgfd--index-stride))))
            (dolist (idx '(0 1 1023 1024 1025 2047 2048 2497 2499))
              (let* ((cands (helm-rgfd--extract-records search idx 3 "/r/"))
                     (first-real (cdr (car cands))))
                (should (= (length cands) (min 3 (- n idx))))
                (if (eq tool 'rg)
                    (should (equal first-real
                                   (list (format "/r/f%04d.c" idx) (1+ idx) 1)))
                  (should (equal first-real
                                 (format "/r/f%04d_x.c" idx)))))))
        (helm-rgfd--stop-search search nil t)
        (should-not (file-exists-p tmp))))))

(ert-deftest helm-rgfd-test-sort-fallback-shows-unsorted ()
  "When external sort is unavailable, complete results show `unsorted'."
  (helm-rgfd-test--with-tree root '(("b.txt" . "tok\n") ("a.txt" . "tok\n"))
    (let ((helm-rgfd--sort-support nil))
      (let ((session (helm-rgfd-test--search root "tok")))
        (unwind-protect
            (let ((rg (helm-rgfd--search-of session 'rg)))
              (should (eq (helm-rgfd--search-status rg) 'done))
              (should-not (helm-rgfd--search-sorted rg))
              (should (= (helm-rgfd--search-count rg) 2))
              (should (string-match-p "2, unsorted"
                                      (helm-rgfd--status-string rg))))
          (helm-rgfd--session-stop session))))))

(ert-deftest helm-rgfd-test-non-utf8-and-newline-filename ()
  "Non-UTF-8 content/filename and filenames with newlines are handled safely."
  (helm-rgfd-test--with-tree root nil
    ;; Non-UTF-8 content (raw Latin-1 / 0xff bytes before needle).
    (let ((latin1 (expand-file-name "latin1.txt" root)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert "caf\xe9 \xff needle here\n")
        (let ((coding-system-for-write 'binary))
          (write-region (point-min) (point-max) latin1 nil 'silent))))
    ;; Filename containing a newline.
    (let ((nlfile (expand-file-name "has\nnewline_needle.txt" root)))
      (with-temp-file nlfile (insert "plain\n")))
    (let ((session (helm-rgfd-test--search root "needle")))
      (unwind-protect
          (let ((rg-cands (helm-rgfd-test--all session 'rg))
                (fd-cands (helm-rgfd-test--all session 'fd)))
            ;; Content match found, decoded without error, and jumps to the right file & line.
            (should (= (length rg-cands) 1))
            (should (equal (nth 1 (cdr (car rg-cands))) 1))
            (should (= (nth 2 (cdr (car rg-cands))) 8))
            ;; Narrowing on non-UTF-8 content preserves exact file byte column (8, not 10).
            (helm-rgfd--set-pattern session "needle h")
            (helm-rgfd-test--wait session)
            (should (helm-rgfd--search-narrowed (helm-rgfd--search-of session 'rg)))
            (should (= (nth 2 (cdr (car (helm-rgfd-test--all session 'rg)))) 8))
            ;; Multi-term rg --pcre2 must also match after raw non-UTF-8 bytes.
            (let ((helm-rgfd-narrow nil))
              (helm-rgfd--set-pattern session "needle here !nope")
              (helm-rgfd-test--wait session)
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of session 'rg)) 1)))
            (let (buf)
              (unwind-protect
                  (save-window-excursion
                    (helm-rgfd--visit-match (cdr (car rg-cands)) #'find-file)
                    (setq buf (current-buffer))
                    (should (equal (buffer-file-name)
                                   (expand-file-name "latin1.txt" root)))
                    (should (= (line-number-at-pos) 1)))
                (when buf (kill-buffer buf))))
            ;; Newline filename: display has no raw newline, real path is exact.
            (should (= (length fd-cands) 1))
            (should-not (string-search "\n" (car (car fd-cands))))
            (should (equal (cdr (car fd-cands))
                           (expand-file-name "has\nnewline_needle.txt" root))))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-totals-above-old-cap ()
  "Common patterns with > 1000 matches report exact totals without truncation."
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 300
               collect (cons (format "d%02d/common_%03d.txt" (% i 10) i)
                             "common 1\ncommon 2\ncommon 3\ncommon 4\ncommon 5\n"))
    (let ((session (helm-rgfd-test--search root "common")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of session 'rg))
                (fd (helm-rgfd--search-of session 'fd)))
            (should (eq (helm-rgfd--search-status rg) 'done))
            (should (= (helm-rgfd--search-count rg) 1500))
            (should (= (length (helm-rgfd-test--all session 'rg)) 1500))
            (should (string-match-p "\\[1,500," (helm-rgfd--header session 'rg "Content")))
            (should (eq (helm-rgfd--search-status fd) 'done))
            (should (= (helm-rgfd--search-count fd) 300)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-goto-record-uncounted-trailing ()
  "Uncounted trailing records (from :filter nil) never shift goto-record."
  (dolist (spec '((rg . "\n") (fd . "\0")))
    (let* ((tool (car spec))
           (buf (helm-rgfd--make-buffer tool))
           (counted 200)
           (uncounted 300)
           (search (helm-rgfd--search-create :tool tool :pattern "x"
                                             :buffer buf :count 0)))
      (unwind-protect
          (progn
            ;; Insert 200 records and count them via poll-buffer.
            (with-current-buffer buf
              (dotimes (i counted)
                (insert (if (eq tool 'rg)
                            (format "./f%03d.c\0%d:1:x%d\n" i (1+ i) i)
                          (format "./f%03d_x.c\0" i)))))
            (helm-rgfd--poll-buffer search)
            (should (= (helm-rgfd--search-count search) counted))
            ;; Append 300 uncounted records + partial bytes without polling.
            (with-current-buffer buf
              (goto-char (point-max))
              (dotimes (j uncounted)
                (let ((i (+ counted j)))
                  (insert (if (eq tool 'rg)
                              (format "./f%03d.c\0%d:1:x%d\n" i (1+ i) i)
                            (format "./f%03d_x.c\0" i)))))
              (insert "./partial_unterminated"))
            ;; Jumping near end of counted range must land on counted records,
            ;; never shifted into the 300 uncounted trailing records.
            (dolist (idx '(150 195 199 0 180))
              (let* ((cands (helm-rgfd--extract-records search idx 3 "/r/"))
                     (first-real (cdr (car cands))))
                (should (= (length cands) (min 3 (- counted idx))))
                (if (eq tool 'rg)
                    (should (equal first-real
                                   (list (format "/r/f%03d.c" idx) (1+ idx) 1)))
                  (should (equal first-real
                                 (format "/r/f%03d_x.c" idx)))))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest helm-rgfd-test-start-sort-schedules-refresh ()
  "Entering `sorting' state marks session dirty and schedules a refresh."
  (helm-rgfd-test--with-tree root '(("b.txt" . "tok\n") ("a.txt" . "tok\n"))
    (let* ((session (helm-rgfd-test--session root))
           (buf (helm-rgfd--make-buffer 'rg))
           (search (helm-rgfd--search-create :tool 'rg :pattern "tok"
                                             :buffer buf :count 2)))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (insert "./b.txt\01:1:tok\n./a.txt\01:1:tok\n")
              (setf (helm-rgfd--search-counted-pos search) (point-max)
                    (helm-rgfd--search-counted-end search) (point-max)))
            (setf (helm-rgfd--session-searches session) (list (cons 'rg search))
                  (helm-rgfd--session-dirty session) nil)
            (helm-rgfd--start-sort session search)
            (should (eq (helm-rgfd--search-status search) 'sorting))
            (should (helm-rgfd--session-dirty session))
            (should (timerp (helm-rgfd--session-timer session)))
            (helm-rgfd-test--wait session)
            (should (eq (helm-rgfd--search-status search) 'done))
            (should (helm-rgfd--search-sorted search)))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-sort-stderr-and-truncation ()
  "Sort stderr never pollutes results; truncated sort keeps unsorted buffer."
  (helm-rgfd-test--with-tree root '(("b.txt" . "tok\n") ("a.txt" . "tok\n"))
    ;; Case 1: sort writes warning to stderr AND truncates stdout -> keep original unsorted.
    (let* ((fake-trunc (helm-rgfd-test--script
                        root "fake-sort-trunc"
                        "echo 'sort: write failed' >&2; head -n 1 \"$4\""))
           (helm-rgfd--sort-support fake-trunc)
           (session (helm-rgfd-test--search root "tok")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of session 'rg)))
            (should (eq (helm-rgfd--search-status rg) 'done))
            (should-not (helm-rgfd--search-sorted rg))
            (should (= (helm-rgfd--search-count rg) 2))
            (should (= (length (helm-rgfd-test--all session 'rg)) 2))
            (should (string-match-p "unsorted" (helm-rgfd--status-string rg))))
        (helm-rgfd--session-stop session)))
    ;; Case 2: sort writes noise to stderr but produces valid sorted stdout -> stderr discarded.
    (let* ((real-sort (executable-find "sort"))
           (fake-noisy (helm-rgfd-test--script
                        root "fake-sort-noisy"
                        (format "echo 'sort: noisy stderr' >&2; exec %s \"$@\""
                                (shell-quote-argument real-sort))))
           (helm-rgfd--sort-support fake-noisy)
           (session (helm-rgfd-test--search root "tok")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of session 'rg))
                (all (helm-rgfd-test--all session 'rg)))
            (should (eq (helm-rgfd--search-status rg) 'done))
            (should (helm-rgfd--search-sorted rg))
            (should (= (length all) 2))
            (should (equal (mapcar (lambda (c) (car (cdr c))) all)
                           (list (expand-file-name "a.txt" root)
                                 (expand-file-name "b.txt" root)))))
        (helm-rgfd--session-stop session)))))

(ert-deftest helm-rgfd-test-parse-pattern-and-parens ()
  "Multi-term tokenizer handles spaces, escaping, negation and paren balance."
  (should (equal (helm-rgfd--parse-pattern "render") '(("render"))))
  (should (equal (helm-rgfd--parse-pattern "render alpha") '(("render" "alpha"))))
  (should (equal (helm-rgfd--parse-pattern "  render   alpha  ") '(("render" "alpha"))))
  (should (equal (helm-rgfd--parse-pattern "foo\\ bar") '(("foo bar"))))
  (should (equal (helm-rgfd--parse-pattern "foo\\\\ bar") '(("foo\\\\" "bar"))))
  (should (equal (helm-rgfd--parse-pattern "render !test") '(("render") . ("test"))))
  (should (equal (helm-rgfd--parse-pattern "render !") '(("render"))))
  (should (equal (helm-rgfd--parse-pattern "\\!render") '(("!render"))))
  (should (equal (helm-rgfd--parse-pattern "!!foo") '(nil . ("!foo"))))
  (should (equal (helm-rgfd--parse-pattern "") '(nil)))
  (should (equal (helm-rgfd--parse-pattern "   !  ") '(nil)))
  (should (helm-rgfd--balanced-parens-p "(a|b)"))
  (should (helm-rgfd--balanced-parens-p "[)]"))
  (should (helm-rgfd--balanced-parens-p "foo\\("))
  (should-not (helm-rgfd--balanced-parens-p "a("))
  (should-not (helm-rgfd--balanced-parens-p "b)"))
  (should-not (helm-rgfd--balanced-parens-p "[unclosed")))

(ert-deftest helm-rgfd-test-multi-term-any-order-and-ordered ()
  "Multi-term any-order is permutation-invariant; ordered respects order."
  (helm-rgfd-test--with-tree root
      '(("src/alpha_render.c" . "alpha then render\nrender then alpha\nalpha only\nRender ALPHA\nfoo bar literal\nbar foo reversed\n")
        ("src/render_alpha.h" . "plain\n")
        ("src/alpha_only.c" . "alpha\n"))
    ;; Any-order: permuting terms gives identical sets for both rg and fd.
    (let ((helm-rgfd-match-style 'any-order))
      (let ((s1 (helm-rgfd-test--search root "alpha render"))
            (s2 (helm-rgfd-test--search root "render alpha")))
        (unwind-protect
            (progn
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of s1 'rg)) 3))
              (should (equal (mapcar (lambda (c) (list (nth 0 (cdr c)) (nth 1 (cdr c))))
                                     (helm-rgfd-test--all s1 'rg))
                             (mapcar (lambda (c) (list (nth 0 (cdr c)) (nth 1 (cdr c))))
                                     (helm-rgfd-test--all s2 'rg))))
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of s1 'fd)) 2))
              (should (equal (helm-rgfd-test--reals s1 'fd)
                             (helm-rgfd-test--reals s2 'fd))))
          (helm-rgfd--session-stop s1)
          (helm-rgfd--session-stop s2)))
      ;; Per-term smart-case: ALPHA is case-sensitive, render is case-insensitive.
      (let ((s (helm-rgfd-test--search root "render ALPHA")))
        (unwind-protect
            (progn
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of s 'rg)) 1))
              (should (= (nth 1 (cdr (car (helm-rgfd-test--all s 'rg)))) 4)))
          (helm-rgfd--session-stop s)))
      ;; Negation: alpha !render excludes lines/files with render.
      (let ((s (helm-rgfd-test--search root "alpha !render")))
        (unwind-protect
            (progn
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of s 'rg)) 2))
              (should (equal (helm-rgfd-test--reals s 'fd)
                             (list (expand-file-name "src/alpha_only.c" root)))))
          (helm-rgfd--session-stop s)))
      ;; Escaped literal space: foo\ bar matches only "foo bar", not "bar foo".
      (let ((s (helm-rgfd-test--search root "foo\\ bar")))
        (unwind-protect
            (progn
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of s 'rg)) 1))
              (should (= (nth 1 (cdr (car (helm-rgfd-test--all s 'rg)))) 5)))
          (helm-rgfd--session-stop s)))
      ;; Cross-term unbalanced parens rejected as error.
      (let ((s (helm-rgfd-test--search root "a( b)")))
        (unwind-protect
            (progn
              (should (eq (helm-rgfd--search-status (helm-rgfd--search-of s 'rg)) 'error))
              (should (eq (helm-rgfd--search-status (helm-rgfd--search-of s 'fd)) 'error)))
          (helm-rgfd--session-stop s))))
    ;; Ordered mode: "alpha render" matches only alpha...render (lines 1 and 4? line 4 is Render ALPHA -> NO!).
    (let ((helm-rgfd-match-style 'ordered))
      (let ((s (helm-rgfd-test--search root "alpha render")))
        (unwind-protect
            (progn
              (should (= (helm-rgfd--search-count (helm-rgfd--search-of s 'rg)) 1))
              (should (= (nth 1 (cdr (car (helm-rgfd-test--all s 'rg)))) 1))
              (should (equal (helm-rgfd-test--reals s 'fd)
                             (list (expand-file-name "src/alpha_render.c" root))))
              (should (string-match-p "\\[ordered\\]"
                                      (helm-rgfd--header s 'rg "Content (rg)"))))
          (helm-rgfd--session-stop s))))))

(ert-deftest helm-rgfd-test-fd-relative-full-path-excludes-parent ()
  "File-name search matches the relative path, never parent directories above root."
  (let* ((base (make-temp-file "helm-rgfd-parenttok-" t))
         (root (file-name-as-directory (expand-file-name "proj" base))))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "sub_dir" root) t)
          (with-temp-file (expand-file-name "plain.txt" root) (insert "x\n"))
          (with-temp-file (expand-file-name "sub_dir/file.txt" root) (insert "x\n"))
          ;; Parent dir name ("parenttok") must NOT match files inside root.
          (let ((s (helm-rgfd-test--search root "parenttok")))
            (unwind-protect
                (should-not (helm-rgfd-test--reals s 'fd))
              (helm-rgfd--session-stop s)))
          ;; Relative subdir ("sub_dir") DOES match, and ^sub_dir anchor works.
          (let ((s (helm-rgfd-test--search root "^sub_dir")))
            (unwind-protect
                (should (equal (helm-rgfd-test--reals s 'fd)
                               (list (expand-file-name "sub_dir/file.txt" root))))
              (helm-rgfd--session-stop s)))
          ;; Multi-term subdir + basename matches relative path cleanly.
          (let ((s (helm-rgfd-test--search root "sub_dir file")))
            (unwind-protect
                (should (equal (helm-rgfd-test--reals s 'fd)
                               (list (expand-file-name "sub_dir/file.txt" root))))
              (helm-rgfd--session-stop s))))
      (delete-directory base t))))

(ert-deftest helm-rgfd-test-fd-pipeline-no-orphans-or-rc-leaks ()
  "Stopping multi-term fd pipelines mid-flight leaves no orphans or .rc files."
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 2000
               collect (cons (format "d%02d/item_%04d.txt" (% i 20) i) "x\n"))
    (let* ((tmp (make-temp-file "helm-rgfd-rctest-" t))
           (temporary-file-directory tmp)
           (session (helm-rgfd-test--session root)))
      (unwind-protect
          (progn
            (dolist (p '("d0 item" "d1 item" "item !d0" "d0 item !00"))
              (helm-rgfd--set-pattern session p)
              (accept-process-output nil 0.002))
            (helm-rgfd--session-stop session)
            (sleep-for 0.05)
            (should-not (helm-rgfd-test--our-processes))
            (should-not (directory-files tmp nil "\\`helm-rgfd-")))
        (helm-rgfd--session-stop session)
        (delete-directory tmp t)))))

(ert-deftest helm-rgfd-test-multi-term-pcre2-match-limit-fallback ()
  "Multi-term rg retries with linear-time Rust pipeline on >10 MB single lines."
  (helm-rgfd-test--with-tree root '(("small.txt" . "offsetTop else \n"))
    (let ((huge (expand-file-name "huge.js.map" root))
          (latin1 (expand-file-name "latin1.txt" root)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert (make-string 12000000 ?a) " offsetTop " (make-string 500000 ?b) " else \n")
        (let ((coding-system-for-write 'binary))
          (write-region (point-min) (point-max) huge nil 'silent)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert "caf\xe9 \xff offsetTop else \n")
        (let ((coding-system-for-write 'binary))
          (write-region (point-min) (point-max) latin1 nil 'silent))))
    ;; Matching case: must find small.txt, latin1.txt, and huge.js.map.
    (let ((s (helm-rgfd-test--search root "offsetTop else\\ ")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of s 'rg)))
            (should (eq (helm-rgfd--search-status rg) 'done))
            (should (helm-rgfd--search-pcre2-fallback rg))
            (should (= (helm-rgfd--search-count rg) 3)))
        (helm-rgfd--session-stop s)))
    ;; Non-matching case: must finish with status `done' and 0 matches (not `error').
    (let ((s (helm-rgfd-test--search root "IDATx offsetTop")))
      (unwind-protect
          (let ((rg (helm-rgfd--search-of s 'rg)))
            (should (eq (helm-rgfd--search-status rg) 'done))
            (should (helm-rgfd--search-pcre2-fallback rg))
            (should (= (helm-rgfd--search-count rg) 0)))
        (helm-rgfd--session-stop s)))))

(provide 'helm-rgfd-test)
;;; helm-rgfd-test.el ends here
