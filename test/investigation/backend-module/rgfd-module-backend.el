;;; rgfd-module-backend.el --- Native C module backend for helm-rgfd  -*- lexical-binding: t; -*-

;;; Commentary:

;; Prototype B: replaces `helm-rgfd--start-search' and advises
;; `helm-rgfd--stop-search' to run rg/fd on a background pthread inside
;; `rgfd_module.so', parsing output off the Emacs Lisp thread and waking
;; Emacs through a pipe process opened via `env->open_channel'.

;;; Code:

(require 'cl-lib)
(require 'helm-rgfd)

(defconst rgfd-mod--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory containing `rgfd_module.so'.")

(unless (featurep 'rgfd-module)
  (module-load (expand-file-name (concat "rgfd_module" module-file-suffix)
                                 rgfd-mod--dir)))

(declare-function rgfd-mod-start "rgfd-module")
(declare-function rgfd-mod-poll "rgfd-module")
(declare-function rgfd-mod-stop "rgfd-module")

(defvar rgfd-mod--handles (make-hash-table :test 'eq :weakness 'key)
  "Map from `helm-rgfd--search' to its native module handle.")

(defun rgfd-mod--build-rg (rec root)
  "Build a helm candidate from native rg record REC in ROOT."
  (let* ((rel (aref rec 0))
         (line (aref rec 1))
         (col (aref rec 2))
         (text (aref rec 3))
         (spans (aref rec 4)))
    (when spans
      (let ((n (length spans))
            (i 0))
        (while (< i n)
          (add-face-text-property (aref spans i) (aref spans (1+ i))
                                  'helm-rgfd-match nil text)
          (setq i (+ i 2)))))
    (cons (concat (propertize rel 'face 'helm-rgfd-file)
                  ":"
                  (propertize (number-to-string line)
                              'face 'helm-rgfd-line-number)
                  ":" text)
          (list (expand-file-name rel root) line col))))

(defun rgfd-mod--build-fd (rel root pattern)
  "Build a helm candidate from native fd record REL in ROOT for PATTERN."
  (let ((dir (file-name-directory rel))
        (base (file-name-nondirectory rel)))
    (cons (concat (if dir (propertize dir 'face 'helm-rgfd-directory) "")
                  (helm-rgfd--highlight-literal base pattern))
          (expand-file-name rel root))))

(defun rgfd-mod--drain (session search proc)
  "Drain ready records and completion status for SEARCH in SESSION."
  (when (and (eq proc (helm-rgfd--search-process search))
             (eq (helm-rgfd--search-status search) 'running))
    (let ((handle (gethash search rgfd-mod--handles)))
      (when handle
        (let* ((res (rgfd-mod-poll handle))
               (batch (car res))
               (done (cdr res))
               (root (helm-rgfd--session-root session))
               (is-rg (eq (helm-rgfd--search-tool search) 'rg))
               (pattern (helm-rgfd--search-pattern search))
               (had-work nil))
          (when batch
            (setq had-work t)
            (let ((n (length batch))
                  (i 0))
              (while (< i n)
                (let ((cand (if is-rg
                                (rgfd-mod--build-rg (aref batch i) root)
                              (rgfd-mod--build-fd (aref batch i) root pattern))))
                  (push cand (helm-rgfd--search-results search))
                  (cl-incf (helm-rgfd--search-count search)))
                (setq i (1+ i))))
            (when (and (> (helm-rgfd--search-count search) 0)
                       (null (helm-rgfd--search-first-time search)))
              (setf (helm-rgfd--search-first-time search) (float-time))))
          (when done
            (setq had-work t)
            (let ((st (aref done 0))
                  (err (aref done 1)))
              (when (and err (not (string-empty-p err)))
                (setf (helm-rgfd--search-error search) err))
              (setf (helm-rgfd--search-status search) st
                    (helm-rgfd--search-end-time search) (float-time))
              (remhash search rgfd-mod--handles)
              (when (processp proc)
                (set-process-filter proc #'ignore)
                (set-process-sentinel proc #'ignore)
                (delete-process proc))
              (setf (helm-rgfd--session-dirty session) t)))
          (when had-work
            (helm-rgfd--schedule-refresh session)))))))

(defun rgfd-mod--start-search (session tool pattern previous)
  "Start TOOL searching PATTERN for SESSION via the native module."
  (let* ((search (helm-rgfd--search-create
                  :tool tool :pattern pattern :start-time (float-time)
                  :previous (and previous
                                 (helm-rgfd--search-visible previous))))
         (root (helm-rgfd--session-root session))
         (hidden (helm-rgfd--session-hidden session))
         (program (if (eq tool 'rg)
                      (helm-rgfd--program session 'rg)
                    (helm-rgfd--program session 'fd)))
         (args (if (eq tool 'rg)
                   (helm-rgfd--rg-args pattern hidden)
                 (helm-rgfd--fd-args pattern hidden program)))
         (limit (helm-rgfd--limit tool)))
    (condition-case err
        (let* ((proc (make-pipe-process
                      :name (format "helm-rgfd-%s" tool)
                      :buffer nil
                      :noquery t
                      :coding 'binary
                      :filter (lambda (p _out)
                                (rgfd-mod--drain session search p))
                      :sentinel (lambda (p _ev)
                                  (rgfd-mod--drain session search p)
                                  (when (and (eq p (helm-rgfd--search-process search))
                                             (not (process-live-p p)))
                                    (remhash search rgfd-mod--handles)))))
               (argv (vconcat (cons program args))))
          (setf (helm-rgfd--search-process search) proc)
          (let ((handle (rgfd-mod-start proc tool root program argv limit)))
            (puthash search handle rgfd-mod--handles)))
      (error
       (helm-rgfd--stop-search search)
       (setf (helm-rgfd--search-status search) 'error
             (helm-rgfd--search-error search) (error-message-string err)
             (helm-rgfd--search-end-time search) (float-time))))
    search))

(defun rgfd-mod--before-stop (search &optional _status)
  "Stop the native search job associated with SEARCH."
  (when search
    (let ((handle (gethash search rgfd-mod--handles)))
      (when handle
        (remhash search rgfd-mod--handles)
        (rgfd-mod-stop handle)))))

(advice-add 'helm-rgfd--start-search :override #'rgfd-mod--start-search)
(advice-add 'helm-rgfd--stop-search :before #'rgfd-mod--before-stop)

(provide 'rgfd-module-backend)
;;; rgfd-module-backend.el ends here
