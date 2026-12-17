;;; emacs-collab-sync-test.el --- Mirror sync against bridge-ref/loopback.py  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'emacs-collab)
(require 'emacs-collab-test)

(defvar emacs-collab-sync-test--sent nil
  "`file' messages sent to the bridge, newest first.")

(defun emacs-collab-sync-test--log (_conn msg)
  (when (equal (plist-get msg :t) "file")
    (push msg emacs-collab-sync-test--sent)))

(defvar emacs-collab-sync-test-interval 0.2
  "Scan interval of `emacs-collab-sync-test--session'.")

(defmacro emacs-collab-sync-test--session (spec &rest body)
  "Like `emacs-collab-test--with-session' with a fast scan and a log of sent files."
  (declare (indent 1))
  `(let ((emacs-collab-sync-interval emacs-collab-sync-test-interval)
         (emacs-collab-sync-delete-idle 1000)
         (emacs-collab-sync-ignore-regexp nil)
         (emacs-collab-sync-test--sent nil))
     (advice-add 'emacs-collab--send :before #'emacs-collab-sync-test--log)
     (unwind-protect
         (emacs-collab-test--with-session ,spec ,@body)
       (advice-remove 'emacs-collab--send #'emacs-collab-sync-test--log))))

(defun emacs-collab-sync-test--sent-for (path &optional op)
  (cl-remove-if-not (lambda (m) (and (equal (plist-get m :path) path)
                                     (or (null op) (equal (plist-get m :op) op))))
                    emacs-collab-sync-test--sent))

(defun emacs-collab-sync-test--write (dir rel data &optional binary)
  (let ((f (expand-file-name rel dir)))
    (make-directory (file-name-directory f) t)
    (let ((coding-system-for-write (if binary 'binary 'utf-8-unix)))
      (with-temp-file f
        (when binary (set-buffer-multibyte nil))
        (insert data)))))

(defun emacs-collab-sync-test--idle (&optional secs)
  "Let the sync timer run a few times."
  (let ((end (+ (float-time) (or secs 1.0))))
    (while (< (float-time) end) (accept-process-output nil 0.05))))


(ert-deftest emacs-collab-sync-test-new-text-file ()
  (emacs-collab-sync-test--session (conn dir)
    (emacs-collab-sync-test--write dir "sub/new.txt" "hello é 😀\n")
    (emacs-collab-test--wait
     (lambda () (gethash "sub/new.txt" (emacs-collab-conn-sync-known conn))))
    (let ((m (car (emacs-collab-sync-test--sent-for "sub/new.txt"))))
      (should (equal (plist-get m :op) "create"))
      (should (equal (plist-get m :text) "hello é 😀\n"))
      (should-not (plist-member m :b64)))
    (should (equal (emacs-collab-test--bridge-text conn "sub/new.txt") "hello é 😀\n"))
    ;; acknowledged: not sent again
    (emacs-collab-sync-test--idle)
    (should (= 1 (length (emacs-collab-sync-test--sent-for "sub/new.txt"))))))

(ert-deftest emacs-collab-sync-test-new-binary-file ()
  (emacs-collab-sync-test--session (conn dir)
    (let ((bytes (concat "\x89PNG\r\n\x1a\n\0\1\2\377" )))
      (emacs-collab-sync-test--write dir "images/p.png" bytes t)
      (emacs-collab-test--wait
       (lambda () (gethash "images/p.png" (emacs-collab-conn-sync-known conn))))
      (let ((m (car (emacs-collab-sync-test--sent-for "images/p.png"))))
        (should (equal (plist-get m :op) "create"))
        (should-not (plist-member m :text))
        (should (equal (base64-decode-string (plist-get m :b64))
                       (encode-coding-string bytes 'binary)))))))

(ert-deftest emacs-collab-sync-test-no-upload-capability-skips-binary ()
  (emacs-collab-sync-test--session (conn dir)
    (setf (emacs-collab-conn-capabilities conn)
          (remove "upload" (emacs-collab-conn-capabilities conn)))
    (emacs-collab-sync-test--write dir "p.bin" "\0\1\2\377" t)
    (emacs-collab-sync-test--write dir "t.txt" "text\n")
    (emacs-collab-test--wait
     (lambda () (gethash "t.txt" (emacs-collab-conn-sync-known conn))))
    (should-not (emacs-collab-sync-test--sent-for "p.bin"))))

(ert-deftest emacs-collab-sync-test-external-change ()
  (emacs-collab-sync-test--session (conn dir)
    (emacs-collab-sync-test--write dir "a.txt" "changed outside\n")
    (emacs-collab-test--wait (lambda () (emacs-collab-sync-test--sent-for "a.txt")))
    (let ((m (car (emacs-collab-sync-test--sent-for "a.txt"))))
      (should (equal (plist-get m :op) "change"))
      (should (equal (plist-get m :text) "changed outside\n")))
    (emacs-collab-test--wait
     (lambda () (null (gethash "a.txt" (emacs-collab-conn-sync-pending conn)))))
    (emacs-collab-sync-test--idle)
    (should (= 1 (length (emacs-collab-sync-test--sent-for "a.txt"))))
    ;; touching without changing the content sends nothing
    (set-file-times (expand-file-name "a.txt" dir) (time-add nil 100))
    (emacs-collab-sync-test--idle)
    (should (= 1 (length (emacs-collab-sync-test--sent-for "a.txt"))))))

(ert-deftest emacs-collab-sync-test-bridge-written-file-not-resent ()
  (emacs-collab-sync-test--session (conn dir)
    (let ((len (length (emacs-collab-test--bridge-text conn "a.txt"))))
      (emacs-collab--send conn (list :t "x-test-remote" :path "a.txt"
                                     :op (vector len "from the service\n")))
      (emacs-collab-test--wait
       (lambda () (with-temp-buffer
                    (insert-file-contents (expand-file-name "a.txt" dir))
                    (string-suffix-p "from the service\n" (buffer-string)))))
      (emacs-collab-sync-test--idle)
      (should-not (emacs-collab-sync-test--sent-for "a.txt")))))

(ert-deftest emacs-collab-sync-test-ignored-files ()
  (emacs-collab-sync-test--session (conn dir)
    (setq emacs-collab-sync-ignore-regexp "\\.aux\\'\\|\\(?:\\`\\|/\\)build/")
    (dolist (f '(".hidden" ".git/config" "#auto#" "x.txt~" "doc.aux" "build/o.txt"
                 ".#lock"))
      (emacs-collab-sync-test--write dir f "ignored\n"))
    (emacs-collab-sync-test--write dir "keep.txt" "kept\n")
    (emacs-collab-test--wait
     (lambda () (gethash "keep.txt" (emacs-collab-conn-sync-known conn))))
    (emacs-collab-sync-test--idle)
    (should (equal (mapcar (lambda (m) (plist-get m :path)) emacs-collab-sync-test--sent)
                   '("keep.txt")))))

(ert-deftest emacs-collab-sync-test-disabled ()
  (let ((emacs-collab-sync nil))
    (emacs-collab-sync-test--session (conn dir)
      (should-not (emacs-collab-conn-sync-timer conn))
      (emacs-collab-sync-test--write dir "new.txt" "x\n")
      (emacs-collab-sync-test--idle)
      (should-not emacs-collab-sync-test--sent))))

(ert-deftest emacs-collab-sync-test-new-buffer-created-then-attached ()
  (emacs-collab-sync-test--session (conn dir)
    (let ((buf (find-file-noselect (expand-file-name "brand-new.tex" dir))))
      (with-current-buffer buf
        ;; not on the service yet: not attached, no attach sent
        (should-not emacs-collab-mode)
        (insert "\\section{New}\n")
        (save-buffer))
      (emacs-collab-test--wait (lambda () (buffer-local-value 'emacs-collab-mode buf)))
      (emacs-collab-test--wait (lambda () (emacs-collab-test--synced-p buf)))
      (let ((m (car (emacs-collab-sync-test--sent-for "brand-new.tex"))))
        (should (equal (plist-get m :op) "create"))
        (should (equal (plist-get m :text) "\\section{New}\n")))
      ;; and it now syncs live
      (with-current-buffer buf (goto-char (point-max)) (insert "more\n"))
      (emacs-collab-test--settle conn "brand-new.tex" buf))))

(ert-deftest emacs-collab-sync-test-rename-command ()
  (emacs-collab-sync-test--session (conn dir)
    (let ((buf (emacs-collab-test--visit conn dir "a.txt")))
      (with-current-buffer buf
        (emacs-collab-rename-file (expand-file-name "docs/b.txt" dir)))
      (emacs-collab-test--wait
       (lambda () (and (file-exists-p (expand-file-name "docs/b.txt" dir))
                       (not (file-exists-p (expand-file-name "a.txt" dir))))))
      (emacs-collab-test--wait
       (lambda () (equal (buffer-file-name buf) (expand-file-name "docs/b.txt" dir))))
      (emacs-collab-test--wait (lambda () (emacs-collab-test--synced-p buf)))
      (should (equal (buffer-local-value 'emacs-collab--path buf) "docs/b.txt"))
      (emacs-collab-sync-test--idle)
      ;; the renamed file was never uploaded as new
      (should-not (emacs-collab-sync-test--sent-for "docs/b.txt" "create")))))

(ert-deftest emacs-collab-sync-test-delete-command ()
  (emacs-collab-sync-test--session (conn dir)
    (let ((buf (emacs-collab-test--visit conn dir "a.txt")))
      ;; declined: nothing happens
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
        (with-current-buffer buf (emacs-collab-delete-file)))
      (should (file-exists-p (expand-file-name "a.txt" dir)))
      (should (buffer-live-p buf))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (with-current-buffer buf (emacs-collab-delete-file)))
      (should-not (buffer-live-p buf))
      (emacs-collab-test--wait
       (lambda () (not (file-exists-p (expand-file-name "a.txt" dir)))))
      (emacs-collab-sync-test--idle)
      (should-not (file-exists-p (expand-file-name "a.txt" dir)))
      (should-not (emacs-collab-sync-test--sent-for "a.txt" "create")))))

(ert-deftest emacs-collab-sync-test-sync-file-is-immediate ()
  (let ((emacs-collab-sync-interval 1000))
    (emacs-collab-sync-test--session (conn dir)
      (emacs-collab-sync-test--write dir "now.txt" "x\n")
      (should-not (emacs-collab-sync-test--sent-for "now.txt"))
      (should (emacs-collab-sync-file (expand-file-name "now.txt" dir)))
      (should (emacs-collab-sync-test--sent-for "now.txt" "create"))
      (should-not (emacs-collab-sync-file "/nonexistent/elsewhere.txt")))))

(ert-deftest emacs-collab-sync-test-timer-stops-on-disconnect ()
  (let (tm)
    (emacs-collab-sync-test--session (conn dir)
      (setq tm (emacs-collab-conn-sync-timer conn))
      (should (memq tm timer-list))
      (should (memq #'emacs-collab--sync-after-save after-save-hook))
      (emacs-collab-disconnect conn)
      (should-not (memq tm timer-list))
      (should-not (memq #'emacs-collab--sync-after-save after-save-hook)))))


;;; emacs-collab-sync-test.el ends here

(ert-deftest emacs-collab-sync-test-replace-keeps-the-service-version ()
  "A service replace over a local change: conflict copy, nothing uploaded."
  (emacs-collab-sync-test--session (conn dir)
    (let ((d1 "\211PNG\0\1") (d2 "\211PNG\0\2\2") (d3 "\211PNG\0\3\3\3"))
      (emacs-collab-sync-test--write dir "r.png" d1 t)
      (emacs-collab-test--wait
       (lambda () (gethash "r.png" (emacs-collab-conn-sync-known conn))))
      (emacs-collab-sync-test--idle 0.5)
      (setq emacs-collab-sync-test--sent nil)
      ;; a local change and, at once, the service replacing the file
      (emacs-collab-sync-test--write dir "r.png" d3 t)
      (emacs-collab--send conn (list :t "x-test-remote-file" :path "r.png" :op "replace"
                                     :b64 (base64-encode-string (encode-coding-string d2 'binary) t)))
      (emacs-collab-test--wait
       (lambda () (file-exists-p (expand-file-name "r.conflict.png" dir))) 15)
      (emacs-collab-test--wait
       (lambda () (file-exists-p (expand-file-name "r.png" dir))) 15)
      (emacs-collab-sync-test--idle 1.0)
      (should (equal (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally (expand-file-name "r.png" dir))
                       (buffer-string))
                     (encode-coding-string d2 'binary)))
      (should (equal (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally (expand-file-name "r.conflict.png" dir))
                       (buffer-string))
                     (encode-coding-string d3 'binary)))
      ;; the conflict copy and the service's file were not uploaded as ours
      (should-not (cl-find-if (lambda (m) (equal (plist-get m :op) "create"))
                              (emacs-collab-sync-test--sent-for "r.png"))))))

(provide 'emacs-collab-sync-test)
;;; emacs-collab-sync-test.el ends here
