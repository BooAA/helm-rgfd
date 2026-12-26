;;; check-equiv.el --- Equivalence & safety checks for backend C vs A  -*- lexical-binding: t; -*-

;;; Commentary:
;; Run in batch mode with Emacs -Q, helm load-path, helm-rgfd on load-path:
;;   emacs -Q --batch -L ... -l check-equiv.el -f rgfd-helper-check-equiv-and-exit

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'helm-rgfd)

(defvar rgfd-helper-check--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(load (expand-file-name "rgfd-helper-backend.el" rgfd-helper-check--dir) nil t)
;; Start with advice removed; we toggle it explicitly per run.
(advice-remove 'helm-rgfd--start-search #'rgfd-helper-backend--start-search)

(defun rgfd-helper-check--write (root rel content)
  (let ((file (expand-file-name rel root)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (set-buffer-multibyte t)
      (let ((coding-system-for-write 'utf-8-unix))
        (insert content)))))

(defun rgfd-helper-check--wait (session &optional timeout)
  (let ((deadline (+ (float-time) (or timeout 30))))
    (while (and (< (float-time) deadline)
                (cl-some (lambda (s)
                           (and s (or (eq (helm-rgfd--search-status s) 'running)
                                      (process-live-p
                                       (helm-rgfd--search-process s)))))
                         (list (helm-rgfd--session-rg session)
                               (helm-rgfd--session-fd session))))
      (accept-process-output nil 0.02))
    (when (>= (float-time) deadline)
      (helm-rgfd--session-stop session)
      (error "Timed out waiting for session (pattern=%S)"
             (helm-rgfd--session-pattern session)))))

(defun rgfd-helper-check--run (backend root pattern &optional hidden rg-lim fd-lim)
  (let ((helm-rgfd-rg-limit (or rg-lim helm-rgfd-rg-limit))
        (helm-rgfd-fd-limit (or fd-lim helm-rgfd-fd-limit))
        (helm-rgfd-min-input-length 1))
    (if (eq backend 'C)
        (advice-add 'helm-rgfd--start-search :override #'rgfd-helper-backend--start-search)
      (advice-remove 'helm-rgfd--start-search #'rgfd-helper-backend--start-search))
    (unwind-protect
        (let ((session (helm-rgfd--session-create
                        :root (file-name-as-directory (expand-file-name root))
                        :hidden hidden
                        :rg-program (helm-rgfd--rg-program)
                        :fd-program (helm-rgfd--fd-program))))
          (helm-rgfd--set-pattern session pattern)
          (rgfd-helper-check--wait session)
          session)
      (advice-remove 'helm-rgfd--start-search #'rgfd-helper-backend--start-search))))

(defun rgfd-helper-check--sort-cands (cands)
  (sort (copy-sequence cands)
        (lambda (a b)
          (let ((ka (format "%S" (cdr a)))
                (kb (format "%S" (cdr b))))
            (if (equal ka kb)
                (string< (substring-no-properties (car a))
                         (substring-no-properties (car b)))
              (string< ka kb))))))

(defun rgfd-helper-check--assert-equal-sets (label cands-a cands-c)
  (let ((sa (rgfd-helper-check--sort-cands cands-a))
        (sc (rgfd-helper-check--sort-cands cands-c)))
    (unless (= (length sa) (length sc))
      (error "%s: count mismatch A=%d C=%d" label (length sa) (length sc)))
    (cl-loop for a in sa
             for c in sc
             for idx from 0
             do (unless (and (equal (cdr a) (cdr c))
                             (equal-including-properties (car a) (car c)))
                  (error "%s: mismatch at %d:\n  A=%S\n  C=%S"
                         label idx a c)))))

(defun rgfd-helper-check--assert-search-meta (label s)
  (when (> (helm-rgfd--search-count s) 0)
    (unless (numberp (helm-rgfd--search-first-time s))
      (error "%s: missing first-time" label)))
  (unless (numberp (helm-rgfd--search-end-time s))
    (error "%s: missing end-time" label))
  (unless (= (helm-rgfd--search-count s) (length (helm-rgfd--search-results s)))
    (error "%s: count=%d != length(results)=%d"
           label (helm-rgfd--search-count s) (length (helm-rgfd--search-results s)))))

(defun rgfd-helper-check--ps (&rest args)
  (with-temp-buffer
    (apply #'call-process "ps" nil t nil args)
    (buffer-string)))

(defun rgfd-helper-check--check-no-children ()
  (let* ((out (rgfd-helper-check--ps "--no-headers" "-o" "pid=,comm="
                                     "--ppid" (number-to-string (emacs-pid))))
         (lines (cl-remove-if
                 (lambda (l)
                   (or (string-empty-p (string-trim l))
                       (string-match-p "\\bps\\b" l)))
                 (split-string out "\n"))))
    (when lines
      (error "Leftover child processes of Emacs (pid %d): %S"
             (emacs-pid) lines))))

(defun rgfd-helper-check--fixture ()
  (let ((root (file-name-as-directory
               (make-temp-file "helm-rgfd-equiv-" t))))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" root))
          (rgfd-helper-check--write root ".gitignore" "ignored/\n")
          (rgfd-helper-check--write
           root "a:b/utf8.txt"
           "h\u00e9ll\u00f6 w\u00f6rld needle and another needle here\r\n")
          (rgfd-helper-check--write
           root "sub/commas_and_tabs.txt"
           "a,b\tc,needle,d\te,needle\nno match\n")
          (rgfd-helper-check--write
           root "sub/needle_file.el"
           "plain needle\n")
          (rgfd-helper-check--write
           root "sub/NEEDLE_UPPER.txt"
           "UPPER NEEDLE\n")
          (rgfd-helper-check--write
           root "ignored/needle_ignored.txt"
           "needle in ignored\n")
          (rgfd-helper-check--write
           root ".hidden/needle_hidden.txt"
           "needle in hidden\n")

          ;; Uncapped equivalence (normal & hidden, smart-case lower & upper)
          (dolist (spec '(("needle" nil) ("needle" t) ("NEEDLE" nil) ("a,b" nil)))
            (pcase-let ((`(,pat ,hid) spec))
              (let ((sa (rgfd-helper-check--run 'A root pat hid 1000 1000))
                    (sc (rgfd-helper-check--run 'C root pat hid 1000 1000)))
                (dolist (tool '(rg fd))
                  (let ((ra (helm-rgfd--search-of sa tool))
                        (rc (helm-rgfd--search-of sc tool)))
                    (rgfd-helper-check--assert-search-meta
                     (format "fixture %s %S hid=%s" tool pat hid) rc)
                    (unless (eq (helm-rgfd--search-status ra)
                                (helm-rgfd--search-status rc))
                      (error "fixture %s %S status mismatch A=%s C=%s"
                             tool pat (helm-rgfd--search-status ra)
                             (helm-rgfd--search-status rc)))
                    (rgfd-helper-check--assert-equal-sets
                     (format "fixture %s %S hid=%s" tool pat hid)
                     (helm-rgfd--search-visible ra)
                     (helm-rgfd--search-visible rc)))))))

          ;; Error status equivalence (bad regex)
          (let ((sa (rgfd-helper-check--run 'A root "a(b" nil 100 100))
                (sc (rgfd-helper-check--run 'C root "a(b" nil 100 100)))
            (unless (and (eq (helm-rgfd--search-status (helm-rgfd--session-rg sa)) 'error)
                         (eq (helm-rgfd--search-status (helm-rgfd--session-rg sc)) 'error))
              (error "fixture bad-regex: expected error status"))
            (unless (string-match-p "regex"
                                    (or (helm-rgfd--search-error
                                         (helm-rgfd--session-rg sc))
                                        ""))
              (error "fixture bad-regex: missing stderr in C")))

          ;; Capped check on fixture
          (let ((sc (rgfd-helper-check--run 'C root "needle" t 2 2)))
            (dolist (tool '(rg fd))
              (let ((rc (helm-rgfd--search-of sc tool)))
                (rgfd-helper-check--assert-search-meta
                 (format "fixture capped %s" tool) rc)
                (unless (and (eq (helm-rgfd--search-status rc) 'limit)
                             (= (helm-rgfd--search-count rc) 2))
                  (error "fixture capped %s: status=%s count=%d"
                         tool (helm-rgfd--search-status rc)
                         (helm-rgfd--search-count rc))))))

          (message "PASS: fixture equivalence, error & cap checks"))
      (delete-directory root t))))

(defun rgfd-helper-check--large-tree ()
  (let ((root "/tmp/helm-rgfd-tree/"))
    (unless (file-directory-p root)
      (error "Expected large tree at %s" root))

    ;; 1. Uncapped equivalence for uniqtok_1999 and kilo_token (both rg & fd)
    (dolist (pat '("uniqtok_1999" "kilo_token"))
      (let ((sa (rgfd-helper-check--run 'A root pat nil 10000 10000))
            (sc (rgfd-helper-check--run 'C root pat nil 10000 10000)))
        (dolist (tool '(rg fd))
          (let ((ra (helm-rgfd--search-of sa tool))
                (rc (helm-rgfd--search-of sc tool)))
            (rgfd-helper-check--assert-search-meta
             (format "tree uncapped %s %S" tool pat) rc)
            (unless (eq (helm-rgfd--search-status ra)
                        (helm-rgfd--search-status rc))
              (error "tree uncapped %s %S status A=%s C=%s"
                     tool pat (helm-rgfd--search-status ra)
                     (helm-rgfd--search-status rc)))
            (rgfd-helper-check--assert-equal-sets
             (format "tree uncapped %s %S" tool pat)
             (helm-rgfd--search-visible ra)
             (helm-rgfd--search-visible rc))
            (message "PASS: tree uncapped %s %S (%d matches, status=%s)"
                     tool pat (helm-rgfd--search-count rc)
                     (helm-rgfd--search-status rc))))))

    ;; 2. Uncapped fd equivalence for "render" (9k files)
    (let* ((sa (rgfd-helper-check--run 'A root "render" nil 50 50000))
           (sc (rgfd-helper-check--run 'C root "render" nil 50 50000))
           (ra (helm-rgfd--session-fd sa))
           (rc (helm-rgfd--session-fd sc)))
      (rgfd-helper-check--assert-search-meta "tree uncapped fd render" rc)
      (rgfd-helper-check--assert-equal-sets
       "tree uncapped fd render"
       (helm-rgfd--search-visible ra)
       (helm-rgfd--search-visible rc))
      (message "PASS: tree uncapped fd \"render\" (%d matches, status=%s)"
               (helm-rgfd--search-count rc) (helm-rgfd--search-status rc)))

    ;; 3. Capped checks for all 4 patterns with default limits (300/200)
    (dolist (pat '("render" "uniqtok_1999" "kilo_token" "e"))
      (let ((sa (rgfd-helper-check--run 'A root pat nil 300 200))
            (sc (rgfd-helper-check--run 'C root pat nil 300 200)))
        (dolist (tool '(rg fd))
          (let ((ra (helm-rgfd--search-of sa tool))
                (rc (helm-rgfd--search-of sc tool)))
            (rgfd-helper-check--assert-search-meta
             (format "tree capped %s %S" tool pat) rc)
            (unless (and (eq (helm-rgfd--search-status ra)
                             (helm-rgfd--search-status rc))
                         (= (helm-rgfd--search-count ra)
                            (helm-rgfd--search-count rc)))
              (error "tree capped %s %S mismatch: A=(%s %d) C=(%s %d)"
                     tool pat
                     (helm-rgfd--search-status ra) (helm-rgfd--search-count ra)
                     (helm-rgfd--search-status rc) (helm-rgfd--search-count rc)))
            (message "PASS: tree capped %s %S (count=%d, status=%s)"
                     tool pat (helm-rgfd--search-count rc)
                     (helm-rgfd--search-status rc))))))

    ;; 4. Mid-flight stop + orphan check
    (let ((helm-rgfd-min-input-length 1)
          (helm-rgfd-rg-limit 100000)
          (helm-rgfd-fd-limit 100000))
      (advice-add 'helm-rgfd--start-search :override #'rgfd-helper-backend--start-search)
      (unwind-protect
          (let ((session (helm-rgfd--session-create
                          :root root :hidden nil
                          :rg-program (helm-rgfd--rg-program)
                          :fd-program (helm-rgfd--fd-program))))
            (helm-rgfd--set-pattern session "e")
            (accept-process-output nil 0.05)
            (helm-rgfd--stop-searches session)
            (sleep-for 0.15)
            (rgfd-helper-check--check-no-children)
            (message "PASS: mid-flight stop left 0 child processes"))
        (advice-remove 'helm-rgfd--start-search #'rgfd-helper-backend--start-search)))

    ;; 5. SIGKILL helper directly -> verify child rg dies via PR_SET_PDEATHSIG
    (let* ((default-directory root)
           (cmd (append (list rgfd-helper-backend-program
                              "rg" "1000000" "--" (helm-rgfd--rg-program))
                        (helm-rgfd--rg-args "e" nil)))
           (proc (make-process :name "rgfd-sigkill-test"
                               :buffer nil
                               :command cmd
                               :connection-type 'pipe
                               :noquery t
                               :filter #'ignore
                               :sentinel #'ignore))
           (hpid (process-id proc))
           (cpid nil))
      (unwind-protect
          (progn
            (let ((deadline (+ (float-time) 2.0)))
              (while (and (< (float-time) deadline) (null cpid))
                (let ((out (string-trim
                            (rgfd-helper-check--ps "--no-headers" "-o" "pid="
                                                   "--ppid" (number-to-string hpid)))))
                  (unless (string-empty-p out)
                    (setq cpid (string-to-number (car (split-string out))))))
                (unless cpid (sleep-for 0.01))))
            (signal-process hpid 'SIGKILL)
            (sleep-for 0.2)
            (when (and cpid (> cpid 0))
              (let ((alive (string-trim
                            (rgfd-helper-check--ps "--no-headers" "-o" "pid="
                                                   "-p" (number-to-string cpid)))))
                (unless (string-empty-p alive)
                  (error "Orphan child pid %d survived SIGKILL of helper %d!"
                         cpid hpid))))
            (message "PASS: SIGKILL helper (%d) killed child (%S) via PR_SET_PDEATHSIG"
                     hpid cpid))
        (when (process-live-p proc)
          (delete-process proc))))

    (rgfd-helper-check--check-no-children)))

(defun rgfd-helper-check-equiv-and-exit ()
  (rgfd-helper-check--fixture)
  (rgfd-helper-check--large-tree)
  (message "ALL EQUIVALENCE AND SAFETY CHECKS PASSED"))

(provide 'check-equiv)
;;; check-equiv.el ends here
