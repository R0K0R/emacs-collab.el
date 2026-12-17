;;; emacs-collab-merge-test.el --- Base, merge, deletions, conflicts, restore  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'emacs-collab)
(require 'emacs-collab-test)
(require 'emacs-collab-sync-test)

(defvar emacs-collab-merge-test--answers nil
  "Answers `read-char-choice' gives, in order; ?n once empty.")
(defvar emacs-collab-merge-test--prompts nil)
(defvar emacs-collab-merge-test--messages nil)

(defmacro emacs-collab-merge-test--with (&rest body)
  "Stub the question and collect messages while running BODY."
  `(let ((emacs-collab-merge-test--prompts nil)
         (emacs-collab-merge-test--messages nil))
     (cl-letf (((symbol-function 'read-char-choice)
                (lambda (prompt _chars &rest _)
                  (push prompt emacs-collab-merge-test--prompts)
                  (or (pop emacs-collab-merge-test--answers) ?n)))
               ((symbol-function 'message)
                (lambda (fmt &rest args)
                  (when fmt (push (apply #'format-message fmt args)
                                  emacs-collab-merge-test--messages))
                  nil)))
       ,@body)))

(defun emacs-collab-merge-test--sha (text)
  (secure-hash 'sha1 (if (multibyte-string-p text) (encode-coding-string text 'utf-8-unix) text)))

(defun emacs-collab-merge-test--base (conn path)
  (gethash path (emacs-collab-conn-sync-base conn)))

(defun emacs-collab-merge-test--read (dir rel)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally (expand-file-name rel dir))
    (buffer-string)))

(defun emacs-collab-merge-test--utf8 (dir rel)
  (decode-coding-string (emacs-collab-merge-test--read dir rel) 'utf-8-unix))

(defun emacs-collab-merge-test--remote (conn path text &optional op)
  (emacs-collab--send conn (append (list :t "x-test-remote-file" :path path)
                                   (and op (list :op op))
                                   (and text (list :text text)))))

(defun emacs-collab-merge-test--msgs-p (re)
  (cl-some (lambda (m) (string-match-p re m)) emacs-collab-merge-test--messages))

(defconst emacs-collab-merge-test--orig "hello\nwörld 😀 𝒳\n")

;;; The base

(ert-deftest emacs-collab-merge-test-base-tracks-service-sha1 ()
  (emacs-collab-sync-test--session (conn dir)
    ;; at start: what is on disk
    (should (equal (emacs-collab-merge-test--base conn "a.txt")
                   (emacs-collab-merge-test--sha emacs-collab-merge-test--orig)))
    ;; a new file: the event's sha1
    (emacs-collab-sync-test--write dir "new.txt" "brand new\n")
    (emacs-collab-test--wait (lambda () (emacs-collab-merge-test--base conn "new.txt")))
    (should (equal (emacs-collab-merge-test--base conn "new.txt")
                   (emacs-collab-merge-test--sha "brand new\n")))
    (should (member (list "new.txt" nil)
                    (list (list (plist-get (car (emacs-collab-sync-test--sent-for "new.txt")) :path)
                                (plist-get (car (emacs-collab-sync-test--sent-for "new.txt")) :base)))))
    ;; a change carries the base it was made against
    (emacs-collab-sync-test--write dir "new.txt" "second\n")
    (emacs-collab-test--wait
     (lambda () (equal (emacs-collab-merge-test--base conn "new.txt")
                       (emacs-collab-merge-test--sha "second\n"))))
    (should (equal (plist-get (car (emacs-collab-sync-test--sent-for "new.txt" "change")) :base)
                   (emacs-collab-merge-test--sha "brand new\n")))))

;;; Merge

(ert-deftest emacs-collab-merge-test-held-change-then-merge ()
  (let ((emacs-collab-attach-predicate (lambda (&rest _) nil))
        (emacs-collab-sync-test-interval 1000))
    (emacs-collab-merge-test--with
     (emacs-collab-sync-test--session (conn dir)
       (let* ((orig emacs-collab-merge-test--orig)
              (local (concat orig "local\n"))
              (remote (concat "remote\n" orig))
              (merged (concat "remote\n" orig "local\n"))
              (buf (find-file-noselect (expand-file-name "a.txt" dir))))
         (should-not (buffer-local-value 'emacs-collab-mode buf))
         ;; an unsent local edit, then the service changes the same file
         (emacs-collab-sync-test--write dir "a.txt" local)
         (emacs-collab-merge-test--remote conn "a.txt" remote)
         (emacs-collab-test--wait
          (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                            (emacs-collab-merge-test--sha merged))))
         (let ((m (car (emacs-collab-sync-test--sent-for "a.txt" "change"))))
           (should (equal (plist-get m :text) local))
           (should (equal (plist-get m :base) (emacs-collab-merge-test--sha orig))))
         (should (equal (emacs-collab-merge-test--utf8 dir "a.txt") merged))
         ;; the unattached, unmodified buffer shows the merge
         (emacs-collab-test--wait
          (lambda () (equal (with-current-buffer buf (emacs-collab-test--buf-text)) merged)))
         ;; and the merged file is not sent again
         (emacs-collab--sync-scan conn)
         (should (= 1 (length (emacs-collab-sync-test--sent-for "a.txt"))))
         (should (equal (emacs-collab-test--bridge-text conn "a.txt") merged)))))))

(ert-deftest emacs-collab-merge-test-modified-buffer-kept-on-merge ()
  (let ((emacs-collab-attach-predicate (lambda (&rest _) nil))
        (emacs-collab-sync-test-interval 1000))
    (emacs-collab-merge-test--with
     (emacs-collab-sync-test--session (conn dir)
       (let* ((orig emacs-collab-merge-test--orig)
              (buf (find-file-noselect (expand-file-name "a.txt" dir)))
              (merged (concat "remote\n" orig "local\n")))
         (with-current-buffer buf (goto-char (point-max)) (insert "unsaved\n"))
         (emacs-collab-sync-test--write dir "a.txt" (concat orig "local\n"))
         (emacs-collab-merge-test--remote conn "a.txt" (concat "remote\n" orig))
         (emacs-collab-test--wait
          (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                            (emacs-collab-merge-test--sha merged))))
         (should (buffer-modified-p buf))
         (should (string-suffix-p "unsaved\n" (with-current-buffer buf (emacs-collab-test--buf-text))))
         (should (emacs-collab-merge-test--msgs-p "unsaved edits")))))))

(ert-deftest emacs-collab-merge-test-clean-remote-change-just-updates-base ()
  (let ((emacs-collab-attach-predicate (lambda (&rest _) nil)))
    (emacs-collab-merge-test--with
     (emacs-collab-sync-test--session (conn dir)
       (let ((buf (find-file-noselect (expand-file-name "a.txt" dir))))
         (emacs-collab-merge-test--remote conn "a.txt" "from the service\n")
         (emacs-collab-test--wait
          (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                            (emacs-collab-merge-test--sha "from the service\n"))))
         (emacs-collab-test--wait
          (lambda () (equal (with-current-buffer buf (emacs-collab-test--buf-text))
                            "from the service\n")))
         (emacs-collab-sync-test--idle)
         (should-not (emacs-collab-sync-test--sent-for "a.txt")))))))

;;; Held deletion

(ert-deftest emacs-collab-merge-test-held-delete-recreates ()
  (let ((emacs-collab-sync-test-interval 1000))
    (emacs-collab-merge-test--with
     (emacs-collab-sync-test--session (conn dir)
       (let ((local (concat emacs-collab-merge-test--orig "mine\n")))
         (emacs-collab-sync-test--write dir "a.txt" local)
         (emacs-collab-merge-test--remote conn "a.txt" nil "delete")
         (emacs-collab-test--wait
          (lambda () (emacs-collab-sync-test--sent-for "a.txt" "create")))
         (let ((m (car (emacs-collab-sync-test--sent-for "a.txt" "create"))))
           (should (equal (plist-get m :text) local))
           (should-not (plist-member m :base)))
         (emacs-collab-test--wait
          (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                            (emacs-collab-merge-test--sha local))))
         (should (equal (emacs-collab-merge-test--utf8 dir "a.txt") local))
         (should (emacs-collab-merge-test--msgs-p "deleted on the service but you changed it"))
         (should (equal (emacs-collab-test--bridge-text conn "a.txt") local)))))))

(ert-deftest emacs-collab-merge-test-unheld-service-delete-removes-file ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (emacs-collab-merge-test--remote conn "a.txt" nil "delete")
     (emacs-collab-test--wait
      (lambda () (not (file-exists-p (expand-file-name "a.txt" dir)))))
     (emacs-collab-test--wait
      (lambda () (not (gethash "a.txt" (emacs-collab-conn-sync-known conn)))))
     (should (eq (gethash "a.txt" (emacs-collab-conn-sync-base conn) :none) :none)))))

;;; Binary conflict

(ert-deftest emacs-collab-merge-test-binary-conflict-sets-copy-aside ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (let ((v1 "\x89PNG\0\1") (v2 "\x89PNG\0\2\2") (v3 "\x89PNG\0\3\3\3"))
       (emacs-collab-sync-test--write dir "p.png" v1 t)
       (emacs-collab-test--wait
        (lambda () (equal (emacs-collab-merge-test--base conn "p.png")
                          (emacs-collab-merge-test--sha v1))))
       ;; the service changes it; we miss the news (our base stays old)
       (emacs-collab--send conn (list :t "x-test-remote-file" :path "p.png"
                                      :b64 (base64-encode-string v2)))
       (emacs-collab-test--wait
        (lambda () (equal (emacs-collab-merge-test--read dir "p.png") v2)))
       (emacs-collab-test--wait
        (lambda () (equal (emacs-collab-merge-test--base conn "p.png")
                          (emacs-collab-merge-test--sha v2))))
       (puthash "p.png" (emacs-collab-merge-test--sha v1) (emacs-collab-conn-sync-base conn))
       ;; a local edit on the old base
       (emacs-collab-sync-test--write dir "p.png" v3 t)
       (emacs-collab-test--wait
        (lambda () (file-exists-p (expand-file-name "p.conflict.png" dir))))
       (should (equal (emacs-collab-merge-test--read dir "p.conflict.png") v3))
       ;; the bridge writes the service's version back
       (emacs-collab-test--wait
        (lambda () (equal (ignore-errors (emacs-collab-merge-test--read dir "p.png")) v2)))
       (should (emacs-collab-merge-test--msgs-p "p.conflict.png"))
       ;; the conflict copy is ignored by the sync, and nothing is re-sent
       (emacs-collab-sync-test--idle)
       (should-not (emacs-collab-sync-test--sent-for "p.conflict.png"))
       (should (= 1 (length (emacs-collab-sync-test--sent-for "p.png" "change"))))
       (should (emacs-collab--sync-ignored-p conn "p.conflict.png"))
       (should (emacs-collab--sync-ignored-p conn "dir/notes.conflict"))
       (should-not (emacs-collab--sync-ignored-p conn "p.png"))
       (should-not (gethash "p.png" (emacs-collab-conn-sync-gone conn)))))))

(ert-deftest emacs-collab-merge-test-conflict-name ()
  (let ((dir (make-temp-file "conf" t)))
    (unwind-protect
        (progn
          (should (equal (emacs-collab--sync-conflict-name (expand-file-name "fig.png" dir))
                         (expand-file-name "fig.conflict.png" dir)))
          (should (equal (emacs-collab--sync-conflict-name (expand-file-name "data" dir))
                         (expand-file-name "data.conflict" dir)))
          (write-region "" nil (expand-file-name "fig.conflict.png" dir))
          (should (equal (emacs-collab--sync-conflict-name (expand-file-name "fig.png" dir))
                         (expand-file-name "fig.conflict-2.png" dir))))
      (delete-directory dir t))))

;;; Deletions

(ert-deftest emacs-collab-merge-test-delete-batch-asked-once-and-sent-with-base ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (setq emacs-collab-merge-test--answers (list ?v ?y))
     (delete-file (expand-file-name "a.txt" dir))
     (delete-file (expand-file-name "notes/b.txt" dir))
     (emacs-collab-test--wait
      (lambda () (= 2 (hash-table-count (emacs-collab-conn-sync-gone conn)))))
     ;; nothing is sent before the question is answered
     (should-not (emacs-collab-sync-test--sent-for "a.txt"))
     (emacs-collab--sync-ask-gone conn)
     (should (= 2 (length emacs-collab-merge-test--prompts)))   ; view, then y
     (should (string-match-p "Delete 2 file(s) on loopback\\? (y/n/v=view list)"
                             (car emacs-collab-merge-test--prompts)))
     (with-current-buffer "*emacs-collab deletions*"
       (should (string-match-p "a\\.txt\nnotes/b\\.txt" (buffer-string))))
     (let ((m (car (emacs-collab-sync-test--sent-for "a.txt" "delete"))))
       (should (equal (plist-get m :base)
                      (emacs-collab-merge-test--sha emacs-collab-merge-test--orig))))
     (should (emacs-collab-sync-test--sent-for "notes/b.txt" "delete"))
     (emacs-collab-test--wait
      (lambda () (null (gethash "a.txt" (emacs-collab-conn-sync-known conn)))))
     (emacs-collab-test--wait
      (lambda () (null (gethash "notes/b.txt" (emacs-collab-conn-sync-known conn)))))
     (emacs-collab-sync-test--idle)
     (should (= 2 (length emacs-collab-merge-test--prompts)))   ; not asked again
     (should-not (file-exists-p (expand-file-name "a.txt" dir)))
     (should-not (emacs-collab-sync-test--sent-for "a.txt" "create")))))

(ert-deftest emacs-collab-merge-test-delete-declined-not-asked-again ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (setq emacs-collab-merge-test--answers (list ?n))
     (delete-file (expand-file-name "a.txt" dir))
     (emacs-collab-test--wait
      (lambda () (gethash "a.txt" (emacs-collab-conn-sync-gone conn))))
     (emacs-collab--sync-ask-gone conn)
     (should (= 1 (length emacs-collab-merge-test--prompts)))
     (should-not (emacs-collab-sync-test--sent-for "a.txt"))
     (should (gethash "a.txt" (emacs-collab-conn-sync-kept conn)))
     (should (emacs-collab-merge-test--msgs-p "emacs-collab-restore-file"))
     ;; further scans leave it alone
     (emacs-collab--sync-scan conn)
     (emacs-collab--sync-scan conn)
     (should (= 0 (hash-table-count (emacs-collab-conn-sync-gone conn))))
     (emacs-collab--sync-ask-gone conn)
     (should (= 1 (length emacs-collab-merge-test--prompts)))
     ;; until it comes back
     (emacs-collab-sync-test--write dir "a.txt" "back\n")
     (emacs-collab--sync-scan conn)
     (should-not (gethash "a.txt" (emacs-collab-conn-sync-kept conn)))
     (emacs-collab-test--wait
      (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                        (emacs-collab-merge-test--sha "back\n")))))))

(ert-deftest emacs-collab-merge-test-delete-safeguards ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     ;; in the base table but never on disk (never downloaded): not a candidate
     (puthash "ghost.txt" "0123" (emacs-collab-conn-sync-base conn))
     (puthash "ghost.txt" t (emacs-collab-conn-sync-known conn))
     ;; seen, but not in the base table (not the service's): not a candidate
     (puthash "orphan.txt" t (emacs-collab-conn-sync-seen conn))
     ;; ignored: not a candidate
     (puthash "x.aux" "0123" (emacs-collab-conn-sync-base conn))
     (puthash "x.aux" t (emacs-collab-conn-sync-seen conn))
     (setf (emacs-collab-conn-sync-ignore conn) (lambda (_c p) (string-suffix-p ".aux" p)))
     (emacs-collab--sync-scan conn)
     (emacs-collab--sync-scan conn)
     (should (= 0 (hash-table-count (emacs-collab-conn-sync-gone conn))))
     ;; absent at the first scan after (re)connecting: not a candidate
     (delete-file (expand-file-name "a.txt" dir))
     (emacs-collab--sync-start conn)
     (emacs-collab--sync-scan conn)
     (should (= 0 (hash-table-count (emacs-collab-conn-sync-gone conn))))
     (emacs-collab--sync-ask-gone conn)
     (should-not emacs-collab-merge-test--prompts)
     ;; deleted while an attached buffer has it: not a candidate
     (let ((buf (emacs-collab-test--visit conn dir "notes/b.txt")))
       (delete-file (expand-file-name "notes/b.txt" dir))
       (emacs-collab--sync-scan conn)
       (should (= 0 (hash-table-count (emacs-collab-conn-sync-gone conn))))
       (with-current-buffer buf (set-buffer-modified-p nil))))))

(ert-deftest emacs-collab-merge-test-delete-undone-by-the-time-we-ask ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (setq emacs-collab-merge-test--answers (list ?y))
     (let ((f (expand-file-name "a.txt" dir)))
       (delete-file f)
       (emacs-collab-test--wait
        (lambda () (gethash "a.txt" (emacs-collab-conn-sync-gone conn))))
       ;; an editor's save put it back
       (emacs-collab-sync-test--write dir "a.txt" emacs-collab-merge-test--orig)
       (emacs-collab--sync-ask-gone conn)
       (should-not emacs-collab-merge-test--prompts)
       (should-not (emacs-collab-sync-test--sent-for "a.txt" "delete"))))))

(ert-deftest emacs-collab-merge-test-delete-conflict-keeps-the-file ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (let ((new (concat emacs-collab-merge-test--orig "added on the service\n"))
           (old (emacs-collab-merge-test--sha emacs-collab-merge-test--orig)))
       (emacs-collab-merge-test--remote conn "a.txt" new)
       (emacs-collab-test--wait
        (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                          (emacs-collab-merge-test--sha new))))
       ;; we missed that: our base is the old one
       (puthash "a.txt" old (emacs-collab-conn-sync-base conn))
       (setq emacs-collab-merge-test--answers (list ?y))
       (delete-file (expand-file-name "a.txt" dir))
       (emacs-collab-test--wait (lambda () (gethash "a.txt" (emacs-collab-conn-sync-gone conn))))
       (emacs-collab--sync-ask-gone conn)
       (should (equal (plist-get (car (emacs-collab-sync-test--sent-for "a.txt" "delete")) :base)
                      old))
       (emacs-collab-test--wait
        (lambda () (emacs-collab-merge-test--msgs-p "kept a\\.txt: changed on the service since")))
       ;; the bridge put the service's file back
       (emacs-collab-test--wait
        (lambda () (equal (ignore-errors (emacs-collab-merge-test--utf8 dir "a.txt")) new)))
       (emacs-collab-test--wait
        (lambda () (equal (emacs-collab-merge-test--base conn "a.txt")
                          (emacs-collab-merge-test--sha new))))
       (emacs-collab-sync-test--idle)
       ;; not asked again, not uploaded again
       (should (= 1 (length emacs-collab-merge-test--prompts)))
       (should-not (emacs-collab-sync-test--sent-for "a.txt" "create"))))))

;;; Restore

(ert-deftest emacs-collab-merge-test-restore-file ()
  (emacs-collab-merge-test--with
   (emacs-collab-sync-test--session (conn dir)
     (setq emacs-collab-merge-test--answers (list ?n))
     (delete-file (expand-file-name "a.txt" dir))
     (emacs-collab-test--wait (lambda () (gethash "a.txt" (emacs-collab-conn-sync-gone conn))))
     (emacs-collab--sync-ask-gone conn)
     (should (member "a.txt" (emacs-collab--sync-restorable conn)))
     (emacs-collab-restore-file "a.txt" conn)
     (emacs-collab-test--wait (lambda () (file-exists-p (expand-file-name "a.txt" dir))))
     (should (equal (emacs-collab-merge-test--utf8 dir "a.txt") emacs-collab-merge-test--orig))
     (emacs-collab-test--wait
      (lambda () (null (gethash "a.txt" (emacs-collab-conn-sync-restoring conn)))))
     (should-not (gethash "a.txt" (emacs-collab-conn-sync-kept conn)))
     (emacs-collab-sync-test--idle)
     (should-not (emacs-collab-sync-test--sent-for "a.txt" "delete"))
     (should-not (emacs-collab-sync-test--sent-for "a.txt" "change"))
     (should (equal (emacs-collab-merge-test--base conn "a.txt")
                    (emacs-collab-merge-test--sha emacs-collab-merge-test--orig)))
     (should-error (emacs-collab-restore-file "a.txt" conn) :type 'user-error))))

(ert-deftest emacs-collab-merge-test-restore-unsupported-degrades ()
  (let ((emacs-collab-sync-restore-timeout 0.5))
    (emacs-collab-merge-test--with
     (emacs-collab-sync-test--session (conn dir)
       ;; the loopback bridge refuses a path the service does not have
       (emacs-collab-restore-file "nothing-here.txt" conn)
       (emacs-collab-test--wait
        (lambda () (emacs-collab-merge-test--msgs-p "can.t restore nothing-here\\.txt; reconnect")))
       (should-not (gethash "nothing-here.txt" (emacs-collab-conn-sync-restoring conn)))
       ;; a bridge that ignores the message: the timeout says so
       (setq emacs-collab-merge-test--messages nil)
       (cl-letf (((symbol-function 'emacs-collab--send)
                  (lambda (&rest _) nil)))
         (emacs-collab-restore-file "ignored.txt" conn))
       (emacs-collab-test--wait
        (lambda () (emacs-collab-merge-test--msgs-p "can.t restore ignored\\.txt; reconnect"))
        5)))))

;;; Symlinks

(ert-deftest emacs-collab-merge-test-symlinks-are-followed ()
  (let ((ext (make-temp-file "emacs-collab-ext" t)))
    (unwind-protect
        (emacs-collab-sync-test--session (conn dir)
          (emacs-collab-sync-test--write ext "target.txt" "linked content\n")
          (emacs-collab-sync-test--write ext "d/e.txt" "in a linked dir\n")
          (make-symbolic-link (expand-file-name "target.txt" ext) (expand-file-name "link.txt" dir))
          (make-symbolic-link (expand-file-name "d" ext) (expand-file-name "dlink" dir))
          (make-symbolic-link dir (expand-file-name "loop" dir))      ; must not recurse
          (make-symbolic-link "/nonexistent/x" (expand-file-name "broken" dir))
          (emacs-collab-test--wait
           (lambda () (and (gethash "link.txt" (emacs-collab-conn-sync-known conn))
                           (gethash "dlink/e.txt" (emacs-collab-conn-sync-known conn)))))
          (should (equal (plist-get (car (emacs-collab-sync-test--sent-for "link.txt")) :text)
                         "linked content\n"))
          (should (equal (plist-get (car (emacs-collab-sync-test--sent-for "dlink/e.txt")) :text)
                         "in a linked dir\n"))
          (emacs-collab-sync-test--idle)
          (should-not (cl-some (lambda (m) (string-prefix-p "loop" (plist-get m :path)))
                               emacs-collab-sync-test--sent))
          (should-not (emacs-collab-sync-test--sent-for "broken"))
          ;; never written through: the links are still links, the targets untouched
          (should (file-symlink-p (expand-file-name "link.txt" dir)))
          (should (equal (emacs-collab-merge-test--utf8 ext "target.txt") "linked content\n"))
          ;; a change in the target is seen through the link
          (emacs-collab-sync-test--write ext "target.txt" "linked, changed\n")
          (emacs-collab-test--wait
           (lambda () (equal (emacs-collab-merge-test--base conn "link.txt")
                             (emacs-collab-merge-test--sha "linked, changed\n"))))
          (should (file-symlink-p (expand-file-name "link.txt" dir))))
      (delete-directory ext t))))

;;; Protocol bits

(ert-deftest emacs-collab-merge-test-send-with-base ()
  (emacs-collab-sync-test--session (conn dir)
    (emacs-collab-file-change conn "a.txt" "x\n" nil "abc")
    (let ((m (car (emacs-collab-sync-test--sent-for "a.txt" "change"))))
      (should (equal (plist-get m :base) "abc")))
    (emacs-collab-file-delete conn "nothing.txt" "def")
    (should (equal (plist-get (car (emacs-collab-sync-test--sent-for "nothing.txt")) :base) "def"))))

(provide 'emacs-collab-merge-test)
;;; emacs-collab-merge-test.el ends here
