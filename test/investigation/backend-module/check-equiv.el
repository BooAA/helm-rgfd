;;; check-equiv.el --- Equivalence tests for backend A vs native module backend B  -*- lexical-binding: t; -*-

;;; Commentary:

;; Compares stock helm-rgfd (backend A) and rgfd-module-backend (backend B)
;; on a synthetic fixture tree (with UTF-8, multiple matches per line, CRLF,
;; colons in filenames, hidden/ignored files, errors) and on
;; /tmp/helm-rgfd-tree (patterns "render", "uniqtok_1999", "kilo_token", "e").

;;; Code:

(require 'cl-lib)
(require 'helm-rgfd)

(defconst rgfd-equiv--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(load (expand-file-name "rgfd-module-backend.el" rgfd-equiv--dir) nil t)

(defun rgfd-equiv--set-backend (which)
  "Activate backend WHICH (`a' or `b')."
  (if (eq which 'b)
      (progn
        (advice-add 'helm-rgfd--start-search :override #'rgfd-mod--start-search)
        (advice-add 'helm-rgfd--stop-search :before #'rgfd-mod--before-stop))
    (advice-remove 'helm-rgfd--start-search #'rgfd-mod--start-search)
    (advice-remove 'helm-rgfd--stop-search #'rgfd-mod--before-stop)))

(defun rgfd-equiv--wait (session &optional timeout)
  "Wait for all searches in SESSION to finish."
  (let ((deadline (+ (float-time) (or timeout 30))))
    (while (and (< (float-time) deadline)
                (cl-some (lambda (s)
                           (and s (or (eq (helm-rgfd--search-status s) 'running)
                                      (process-live-p
                                       (helm-rgfd--search-process s)))))
                         (list (helm-rgfd--session-rg session)
                               (helm-rgfd--session-fd session))))
      (accept-process-output nil 0.01))
    (when (>= (float-time) deadline)
      (helm-rgfd--session-stop session)
      (error "Timeout waiting for search pattern %S"
             (helm-rgfd--session-pattern session)))))

(defun rgfd-equiv--run (which root pattern &optional hidden)
  "Run backend WHICH (`a' or `b') on ROOT for PATTERN."
  (rgfd-equiv--set-backend which)
  (let ((session (helm-rgfd--session-create
                  :root (file-name-as-directory (expand-file-name root))
                  :hidden hidden
                  :rg-program (helm-rgfd--rg-program)
                  :fd-program (helm-rgfd--fd-program))))
    (unwind-protect
        (progn
          (helm-rgfd--set-pattern session pattern)
          (rgfd-equiv--wait session)
          (list :rg (helm-rgfd--session-rg session)
                :fd (helm-rgfd--session-fd session)))
      (helm-rgfd--session-stop session))))

(defun rgfd-equiv--sort-cands (cands)
  "Sort CANDS deterministically by real value then display text."
  (sort (copy-sequence cands)
        (lambda (x y)
          (let ((rx (format "%S" (cdr x)))
                (ry (format "%S" (cdr y))))
            (if (string= rx ry)
                (string< (car x) (car y))
              (string< rx ry))))))

(defun rgfd-equiv--assert-equal-sets (label tool sa sb)
  "Assert searches SA and SB have identical candidate sets and status."
  (let ((ca (rgfd-equiv--sort-cands (helm-rgfd--search-visible sa)))
        (cb (rgfd-equiv--sort-cands (helm-rgfd--search-visible sb))))
    (unless (eq (helm-rgfd--search-status sa) (helm-rgfd--search-status sb))
      (error "[%s/%s] status mismatch: A=%S B=%S (errA=%S errB=%S)"
             label tool
             (helm-rgfd--search-status sa) (helm-rgfd--search-status sb)
             (helm-rgfd--search-error sa) (helm-rgfd--search-error sb)))
    (unless (= (length ca) (length cb))
      (error "[%s/%s] count mismatch: A=%d B=%d"
             label tool (length ca) (length cb)))
    (unless (= (helm-rgfd--search-count sa) (helm-rgfd--search-count sb))
      (error "[%s/%s] search-count mismatch: A=%d B=%d"
             label tool
             (helm-rgfd--search-count sa) (helm-rgfd--search-count sb)))
    (cl-loop for a in ca
             for b in cb
             for idx from 0
             do (unless (and (equal (cdr a) (cdr b))
                             (equal-including-properties (car a) (car b)))
                  (error "[%s/%s] candidate %d mismatch:\n  A=%S\n  B=%S"
                         label tool idx a b)))
    (princ (format "  OK [%s/%s] uncapped: %d candidates, status=%s\n"
                   label tool (length cb) (helm-rgfd--search-status sb)))))

(defun rgfd-equiv--assert-capped (label tool sa sb limit)
  "Assert capped searches SA and SB agree on status and count."
  (let ((sta (helm-rgfd--search-status sa))
        (stb (helm-rgfd--search-status sb))
        (na (helm-rgfd--search-count sa))
        (nb (helm-rgfd--search-count sb)))
    (unless (eq sta stb)
      (error "[%s/%s] capped status mismatch: A=%S B=%S" label tool sta stb))
    (unless (= na nb)
      (error "[%s/%s] capped count mismatch: A=%d B=%d" label tool na nb))
    (when (eq stb 'limit)
      (unless (= nb limit)
        (error "[%s/%s] limit status but count=%d != limit=%d"
               label tool nb limit)))
    (unless (= (length (helm-rgfd--search-visible sb)) nb)
      (error "[%s/%s] visible len mismatch: %d != %d"
             label tool (length (helm-rgfd--search-visible sb)) nb))
    (princ (format "  OK [%s/%s] capped(%d): count=%d, status=%s\n"
                   label tool limit nb stb))))

(defun rgfd-equiv--write (root rel content)
  (let ((file (expand-file-name rel root)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (set-buffer-multibyte t)
      (let ((coding-system-for-write 'utf-8-unix))
        (insert content)))))

(defun rgfd-equiv--check-no-children ()
  "Verify this Emacs process has no lingering child processes."
  (let* ((pid (number-to-string (emacs-pid)))
         (out (with-output-to-string
                (call-process "ps" nil standard-output nil
                              "-o" "pid=,comm=" "--ppid" pid)))
         (lines (cl-remove-if
                 (lambda (l)
                   (or (string-empty-p (string-trim l))
                       (string-match-p "\\bps\\b" l)))
                 (split-string out "\n"))))
    (when lines
      (error "Leftover child processes of emacs (%s): %S" pid lines))))

(defun rgfd-equiv-run ()
  "Run all equivalence checks."
  (let ((helm-rgfd-min-input-length 1))
    ;; 1. Synthetic fixture tree
    (princ "=== Fixture tree checks ===\n")
    (let ((root (file-name-as-directory (make-temp-file "rgfd-equiv-" t))))
      (unwind-protect
          (progn
            (make-directory (expand-file-name ".git" root))
            (rgfd-equiv--write root ".gitignore" "ignored/\n")
            (rgfd-equiv--write root "ignored/needle_ign.txt" "needle in ignored\n")
            (rgfd-equiv--write root ".hidden/needle_hid.txt" "needle in hidden\n")
            (rgfd-equiv--write root "a:b/needle_colon.txt" "foo needle bar needle baz\r\n")
            (rgfd-equiv--write root "utf8/héllö_needle.txt"
                               "héllö wörld needle 中文 needle end\n")
            (rgfd-equiv--write root "long/line.txt"
                               (concat (make-string 400 ?x) " needle " (make-string 400 ?y) "\n"))
            (dotimes (i 25)
              (rgfd-equiv--write root (format "many/match_%02d.txt" i)
                                 (format "line1 match %d\nline2 match %d\n" i i)))

            ;; Uncapped normal
            (let ((helm-rgfd-rg-limit 1000)
                  (helm-rgfd-fd-limit 1000))
              (let ((a (rgfd-equiv--run 'a root "needle" nil))
                    (b (rgfd-equiv--run 'b root "needle" nil)))
                (rgfd-equiv--assert-equal-sets "fixture/needle" 'rg (plist-get a :rg) (plist-get b :rg))
                (rgfd-equiv--assert-equal-sets "fixture/needle" 'fd (plist-get a :fd) (plist-get b :fd)))
              ;; Uncapped hidden
              (let ((a (rgfd-equiv--run 'a root "needle" t))
                    (b (rgfd-equiv--run 'b root "needle" t)))
                (rgfd-equiv--assert-equal-sets "fixture/needle-hidden" 'rg (plist-get a :rg) (plist-get b :rg))
                (rgfd-equiv--assert-equal-sets "fixture/needle-hidden" 'fd (plist-get a :fd) (plist-get b :fd)))
              ;; Bad regex error
              (let ((a (rgfd-equiv--run 'a root "a(b" nil))
                    (b (rgfd-equiv--run 'b root "a(b" nil)))
                (rgfd-equiv--assert-equal-sets "fixture/bad-regex" 'rg (plist-get a :rg) (plist-get b :rg))
                (rgfd-equiv--assert-equal-sets "fixture/bad-regex" 'fd (plist-get a :fd) (plist-get b :fd))))

            ;; Capped
            (let ((helm-rgfd-rg-limit 7)
                  (helm-rgfd-fd-limit 5))
              (let ((a (rgfd-equiv--run 'a root "match" nil))
                    (b (rgfd-equiv--run 'b root "match" nil)))
                (rgfd-equiv--assert-capped "fixture/match" 'rg (plist-get a :rg) (plist-get b :rg) 7)
                (rgfd-equiv--assert-capped "fixture/match" 'fd (plist-get a :fd) (plist-get b :fd) 5))))
        (delete-directory root t)))

    ;; 2. Large tree (/tmp/helm-rgfd-tree)
    (let ((big "/tmp/helm-rgfd-tree"))
      (if (not (file-directory-p big))
          (princ (format "SKIP: %s does not exist\n" big))
        (princ (format "=== Large tree checks (%s) ===\n" big))
        ;; Uncapped on selective patterns
        (let ((helm-rgfd-rg-limit 100000)
              (helm-rgfd-fd-limit 100000))
          (dolist (pat '("uniqtok_1999" "kilo_token"))
            (let ((a (rgfd-equiv--run 'a big pat nil))
                  (b (rgfd-equiv--run 'b big pat nil)))
              (rgfd-equiv--assert-equal-sets (concat "big/" pat) 'rg
                                             (plist-get a :rg) (plist-get b :rg))
              (rgfd-equiv--assert-equal-sets (concat "big/" pat) 'fd
                                             (plist-get a :fd) (plist-get b :fd)))))
        ;; Capped on all 4 patterns
        (let ((helm-rgfd-rg-limit 300)
              (helm-rgfd-fd-limit 200))
          (dolist (pat '("render" "uniqtok_1999" "kilo_token" "e"))
            (let ((a (rgfd-equiv--run 'a big pat nil))
                  (b (rgfd-equiv--run 'b big pat nil)))
              (rgfd-equiv--assert-capped (concat "big/" pat) 'rg
                                         (plist-get a :rg) (plist-get b :rg) 300)
              (rgfd-equiv--assert-capped (concat "big/" pat) 'fd
                                         (plist-get a :fd) (plist-get b :fd) 200))))))

    ;; 3. Check no leftover processes
    (sleep-for 0.05)
    (rgfd-equiv--check-no-children)
    (princ "=== ALL EQUIVALENCE CHECKS PASSED ===\n")))

(provide 'check-equiv)
;;; check-equiv.el ends here
