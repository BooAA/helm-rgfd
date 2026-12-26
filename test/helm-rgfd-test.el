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
  (helm-rgfd--session-create
   :root root :hidden hidden
   :rg-program (helm-rgfd--rg-program)
   :fd-program (helm-rgfd--fd-program)))

(defun helm-rgfd-test--wait (session)
  "Wait until the searches of SESSION are finished."
  (let ((deadline (+ (float-time) helm-rgfd-test--timeout)))
    (while (and (< (float-time) deadline)
                (cl-some (lambda (s)
                           (and s (or (eq (helm-rgfd--search-status s) 'running)
                                      (process-live-p
                                       (helm-rgfd--search-process s)))))
                         (list (helm-rgfd--session-rg session)
                               (helm-rgfd--session-fd session))))
      (accept-process-output nil 0.02))
    (should (< (float-time) deadline))))

(defun helm-rgfd-test--search (root pattern &optional hidden)
  "Search PATTERN in ROOT; return the finished session."
  (let ((session (helm-rgfd-test--session root hidden)))
    (helm-rgfd--set-pattern session pattern)
    (helm-rgfd-test--wait session)
    session))

(defun helm-rgfd-test--reals (session tool)
  "Return the real values found by TOOL in SESSION, sorted."
  (sort (mapcar #'cdr (helm-rgfd--search-visible
                       (helm-rgfd--search-of session tool)))
        (lambda (a b) (string< (format "%S" a) (format "%S" b)))))

(defun helm-rgfd-test--our-processes ()
  "Return live processes started by helm-rgfd."
  (cl-remove-if-not (lambda (p) (and (string-prefix-p "helm-rgfd-" (process-name p))
                                     (process-live-p p)))
                    (process-list)))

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
    (let* ((session (helm-rgfd-test--search root "needle"))
           (cand (cdr (car (helm-rgfd--search-visible
                            (helm-rgfd--session-rg session))))))
      (should (equal (nth 1 cand) 2))
      (should (> (nth 2 cand) (length "h\u00e9ll\u00f6 w\u00f6rld ")))
      (let ((buf nil))
        (unwind-protect
            (save-window-excursion
              (helm-rgfd--visit-match cand #'find-file)
              (setq buf (current-buffer))
              (should (equal (buffer-file-name) (expand-file-name "u.txt" root)))
              (should (looking-at "needle")))
          (when buf (kill-buffer buf)))))))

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
      (should (equal (helm-rgfd-test--reals session 'rg)
                     (list (list (expand-file-name "doc/readme.txt" root) 1 3)
                           (list (expand-file-name "doc/readme.txt" root) 2 13)
                           (list (expand-file-name "src/alpha.c" root) 1 5))))
      (should (equal (helm-rgfd-test--reals session 'fd)
                     (list (expand-file-name "src/needle_file.h" root))))
      (should (eq (helm-rgfd--search-status (helm-rgfd--session-rg session)) 'done))
      (should (eq (helm-rgfd--search-status (helm-rgfd--session-fd session)) 'done))
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-short-pattern ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "a\n"))
    (let ((helm-rgfd-min-input-length 3)
          (session (helm-rgfd-test--session root)))
      (helm-rgfd--set-pattern session "ab")
      (should-not (helm-rgfd--session-rg session))
      (should-not (helm-rgfd--session-fd session))
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-limit ()
  (helm-rgfd-test--with-tree root
      (cl-loop for i below 60
               collect (cons (format "d/match_%02d.txt" i) "match\nmatch\n"))
    (let* ((helm-rgfd-rg-limit 7)
           (helm-rgfd-fd-limit 5)
           (session (helm-rgfd-test--search root "match")))
      (let ((rg (helm-rgfd--session-rg session))
            (fd (helm-rgfd--session-fd session)))
        (should (eq (helm-rgfd--search-status rg) 'limit))
        (should (= (helm-rgfd--search-count rg) 7))
        (should (= (length (helm-rgfd--search-visible rg)) 7))
        (should (eq (helm-rgfd--search-status fd) 'limit))
        (should (= (helm-rgfd--search-count fd) 5)))
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-hidden-and-ignored ()
  (helm-rgfd-test--with-tree root
      '((".gitignore" . "out/\n")
        ("visible.txt" . "token\n")
        ("out/ignored_token.txt" . "token\n")
        (".hidden/hidden_token.txt" . "token\n"))
    (let ((normal (helm-rgfd-test--search root "token"))
          (all (helm-rgfd-test--search root "token" t)))
      (should (equal (mapcar #'car (helm-rgfd-test--reals normal 'rg))
                     (list (expand-file-name "visible.txt" root))))
      (should-not (helm-rgfd-test--reals normal 'fd))
      (should (equal (mapcar #'car (helm-rgfd-test--reals all 'rg))
                     (list (expand-file-name ".hidden/hidden_token.txt" root)
                           (expand-file-name "out/ignored_token.txt" root)
                           (expand-file-name "visible.txt" root))))
      (should (equal (helm-rgfd-test--reals all 'fd)
                     (list (expand-file-name ".hidden/hidden_token.txt" root)
                           (expand-file-name "out/ignored_token.txt" root)))))))

(ert-deftest helm-rgfd-test-error-status ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "a(b\n"))
    (let* ((session (helm-rgfd-test--search root "a(b"))
           (rg (helm-rgfd--session-rg session)))
      (should (eq (helm-rgfd--search-status rg) 'error))
      (should (string-match-p "regex" (helm-rgfd--status-string rg)))
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-missing-program ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "abc\n"))
    (let ((session (helm-rgfd-test--session root)))
      (setf (helm-rgfd--session-rg-program session) "/nonexistent/rg")
      (helm-rgfd--set-pattern session "abc")
      (helm-rgfd-test--wait session)
      (should (eq (helm-rgfd--search-status (helm-rgfd--session-rg session))
                  'error))
      (should-not (helm-rgfd-test--our-processes)))))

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
        (push (helm-rgfd--search-process (helm-rgfd--session-rg session)) old)
        (push (helm-rgfd--search-process (helm-rgfd--session-fd session)) old))
      ;; Every replaced process is gone at once, not just later.
      (dolist (proc (cddr old))
        (should-not (process-live-p proc)))
      (helm-rgfd-test--wait session)
      (should (> (helm-rgfd--search-count (helm-rgfd--session-rg session)) 0))
      (helm-rgfd--session-stop session)
      (should-not (helm-rgfd-test--our-processes)))))

(ert-deftest helm-rgfd-test-stale-results-shown-until-new ()
  (helm-rgfd-test--with-tree root '(("a.txt" . "foo\nfoobar\n"))
    (let ((session (helm-rgfd-test--search root "foo")))
      (let ((old (helm-rgfd--search-visible (helm-rgfd--session-rg session))))
        (should (= (length old) 2))
        (helm-rgfd--set-pattern session "foob")
        ;; Nothing read yet: the previous results are still visible.
        (should (equal (helm-rgfd--search-visible (helm-rgfd--session-rg session))
                       old))
        (should (equal (helm-rgfd--status-string (helm-rgfd--session-rg session))
                       "updating..."))
        (helm-rgfd-test--wait session)
        (should (= (length (helm-rgfd--search-visible
                            (helm-rgfd--session-rg session)))
                   1))))))

(ert-deftest helm-rgfd-test-refresh-matches ()
  (helm-rgfd-test--with-tree root '(("a/needle.txt" . "needle\n"))
    (let* ((session (helm-rgfd-test--search root "needle"))
           (helm-sources (list (helm-rgfd--make-source session 'rg)
                               (helm-rgfd--make-source session 'fd)))
           (helm-pattern "needle")
           (helm-source-filter nil)
           (matches (helm-rgfd--refresh-matches session)))
      (should (equal (mapcar (lambda (l) (mapcar #'cdr l)) matches)
                     (list (list (list (expand-file-name "a/needle.txt" root) 1 1))
                           (list (expand-file-name "a/needle.txt" root)))))
      ;; Sources filtered out by the user are skipped, as `helm-update' does.
      (let ((helm-source-filter '("Files (fd)")))
        (should (= (length (helm-rgfd--refresh-matches session)) 1))))))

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

(provide 'helm-rgfd-test)
;;; helm-rgfd-test.el ends here
