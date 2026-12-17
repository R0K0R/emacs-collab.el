;;; emacs-collab.el --- Real-time collaborative editing via bridges  -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Package-Requires: ((emacs "30.1"))
;; Keywords: collaboration, comm
;; Version: 0.1

;;; Commentary:

;; Emacs client for the emacs-collab protocol (see PROTOCOL.md).  A
;; "bridge" subprocess speaks the protocol on stdin/stdout and the
;; collaboration service's own protocol on the network.  This file
;; starts the bridge, mirrors edits of attached buffers to it, applies
;; remote edits, and shows peers' cursors.
;;
;; Usage:
;;   (emacs-collab-connect '("python3" "bridge-ref/loopback.py")
;;                         '((dir . "/path/to/project")))
;;
;; After the bridge reports `ready', every file buffer under the
;; project root (existing and future) gets `emacs-collab-mode'.
;;
;; Undo: remote edits are applied as ordinary buffer changes and are
;; recorded in `buffer-undo-list' (with undo boundaries around them).
;; The undo list therefore stays a faithful history of the buffer, so
;; `undo' can never corrupt the text or our sync state: undoing walks
;; back through remote edits too, and each undo is just another local
;; edit that is sent to the bridge.  Binding `buffer-undo-list' to t
;; around remote edits (the alternative) would leave earlier undo
;; entries with stale positions, which makes `undo' delete the wrong text.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'emacs-collab-ot)

(defgroup emacs-collab nil
  "Real-time collaborative editing through emacs-collab bridges."
  :group 'applications
  :prefix "emacs-collab-")

(defcustom emacs-collab-cursor-idle-delay 0.3
  "Seconds of idle time before our cursor position is sent."
  :type 'number)

(defcustom emacs-collab-client-name "emacs-collab.el"
  "Client name sent in `hello'."
  :type 'string)

(defcustom emacs-collab-ack-idle-delay 0.5
  "Seconds of idle time before remote edits are acknowledged to the bridge."
  :type 'number)

(defcustom emacs-collab-replace-timeout 1.0
  "Max seconds `replace-buffer-contents' may spend on a `doc' update."
  :type 'number)

(defvar emacs-collab-ready-functions nil
  "Abnormal hook run with the connection after the bridge sent `ready'.")

(defvar emacs-collab-message-functions nil
  "Abnormal hook run with (CONNECTION MESSAGE) for every bridge message.
MESSAGE is an alist with symbol keys.  Runs before normal handling.")

(defvar emacs-collab-need-auth-function nil
  "Function called as (CONN FIELDS REASON) on `need_auth'.
It should return a credentials alist, which is sent in a new `open',
or nil to give up.")

(defvar emacs-collab-attach-predicate nil
  "When non-nil, a function called as (CONN PATH) before a buffer is auto-attached.
PATH is relative to the project root.  Return nil to leave the buffer
alone (build output, binary files).  `emacs-collab-mode' can still be
enabled by hand.")

(defvar emacs-collab-peer-functions nil
  "Abnormal hook run with (CONNECTION PEER) after a peer changed.")

;;; Data

(cl-defstruct (emacs-collab-conn (:constructor emacs-collab--make-conn)
                                 (:copier nil))
  process stderr-buffer (partial "") root root-true self bridge capabilities
  project preview (status "connecting") status-detail command params credentials
  (docs (make-hash-table :test 'equal))
  (peers (make-hash-table :test 'equal))
  cursor-timer ready
  ;; Mirror sync (see "Mirror sync" below).
  (sync-table (make-hash-table :test 'equal))   ; path -> (SIZE MTIME SHA1)
  (sync-known (make-hash-table :test 'equal))   ; paths the service has
  (sync-pending (make-hash-table :test 'equal)) ; path -> (SIG . TIME) sent, unanswered
  (sync-failed (make-hash-table :test 'equal))  ; path -> SHA1 that failed or was skipped
  (sync-wait (make-hash-table :test 'equal))    ; paths whose buffer to attach once known
  sync-dirty sync-timer sync-debounce)

(cl-defstruct (emacs-collab-doc (:constructor emacs-collab--make-doc)
                                (:copier nil))
  path buffer (sent 0) (seen 0) pending synced dirty (acked 0) ack-timer)

(cl-defstruct (emacs-collab-peer (:constructor emacs-collab--make-peer)
                                 (:copier nil))
  id name color path pos mark overlays)

(defvar emacs-collab--connections nil
  "Live connections, most recent first.")

(defvar emacs-collab-mode)
(defvar-local emacs-collab--conn nil "Connection of this buffer.")
(defvar-local emacs-collab--path nil "Project-relative path of this buffer.")
(defvar-local emacs-collab--applying nil
  "Non-nil while we apply a remote or `doc' change to this buffer.")
(defvar-local emacs-collab--before nil
  "State captured by `before-change-functions': (SIZE BEG END OLDTEXT).")
(defvar-local emacs-collab--known-size nil
  "Buffer size after the last change we tracked.")
(defvar-local emacs-collab--last-cursor nil "Last (POS . MARK) sent.")
(defvar-local emacs-collab--locked nil
  "Non-nil while we hold the buffer read-only, awaiting the bridge's `doc'.
Then the value is (OLD) where OLD is the previous `buffer-read-only'.")

(dolist (v '(emacs-collab-mode emacs-collab--conn emacs-collab--path
             emacs-collab--known-size emacs-collab--last-cursor
             emacs-collab--locked))
  (put v 'permanent-local t))

;;; Logging

(defun emacs-collab--log (fmt &rest args)
  "Append a line to the internal log buffer."
  (with-current-buffer (get-buffer-create " *emacs-collab-log*")
    (goto-char (point-max))
    (insert (format-time-string "%H:%M:%S ") (apply #'format fmt args) "\n")))

;;; Sending

(defun emacs-collab--send (conn msg)
  "Send the plist MSG to the bridge of CONN as one JSON line."
  (let ((proc (emacs-collab-conn-process conn)))
    (when (process-live-p proc)
      (process-send-string proc (concat (json-serialize msg) "\n")))))

;;; Connection

;;;###autoload
(defun emacs-collab-connect (command params &optional credentials)
  "Start the bridge COMMAND (an argv list) and open a project with PARAMS.
PARAMS is an alist (symbol keys) sent as `open.params'; CREDENTIALS, if
non-nil, as `open.credentials'.  Return the connection."
  (interactive
   (list (split-string-and-unquote (read-string "Bridge command: "))
         (read (read-string "Params (alist): " "nil"))))
  (let* ((stderr (generate-new-buffer " *emacs-collab-stderr*"))
         (conn (emacs-collab--make-conn :stderr-buffer stderr :command command
                                        :params params :credentials credentials))
         (proc (make-process :name "emacs-collab"
                             :command command
                             :connection-type 'pipe
                             :coding 'utf-8-unix
                             :noquery t
                             :stderr stderr
                             :filter #'emacs-collab--filter
                             :sentinel #'emacs-collab--sentinel)))
    (when-let* ((sp (get-buffer-process stderr)))
      (set-process-query-on-exit-flag sp nil))
    (setf (emacs-collab-conn-process conn) proc)
    (process-put proc 'emacs-collab-conn conn)
    (push conn emacs-collab--connections)
    (add-hook 'find-file-hook #'emacs-collab--find-file-hook)
    (emacs-collab--send conn (list :t "hello" :client emacs-collab-client-name
                                   :version 0))
    (emacs-collab--send-open conn)
    conn))

(defun emacs-collab--send-open (conn &optional credentials)
  (let ((creds (or credentials (emacs-collab-conn-credentials conn))))
    (emacs-collab--send
     conn (append (list :t "open" :params (or (emacs-collab-conn-params conn) '()))
                  (and creds (list :credentials creds))))))

(defun emacs-collab-disconnect (&optional conn)
  "Close CONN (default: the most recent connection) and kill its bridge."
  (interactive)
  (when-let* ((conn (or conn (car emacs-collab--connections))))
    (setf (emacs-collab-conn-ready conn) nil
          (emacs-collab-conn-status conn) "disconnecting")
    (dolist (buf (emacs-collab--attached-buffers conn))
      (with-current-buffer buf (emacs-collab-mode -1)))
    (let ((proc (emacs-collab-conn-process conn)))
      (when (process-live-p proc)
        (emacs-collab--send conn (list :t "close"))
        (ignore-errors (process-send-eof proc))
        (let ((deadline (+ (float-time) 2)))
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.05)))
        (when (process-live-p proc) (delete-process proc))))
    (emacs-collab--drop-conn conn)))

(defun emacs-collab--drop-conn (conn)
  (when (timerp (emacs-collab-conn-cursor-timer conn))
    (cancel-timer (emacs-collab-conn-cursor-timer conn)))
  (emacs-collab--sync-stop conn)
  (maphash (lambda (_ p) (emacs-collab--clear-peer-overlays p))
           (emacs-collab-conn-peers conn))
  (setq emacs-collab--connections (delq conn emacs-collab--connections))
  (unless emacs-collab--connections
    (remove-hook 'find-file-hook #'emacs-collab--find-file-hook))
  (setf (emacs-collab-conn-status conn) "disconnected")
  (force-mode-line-update t))

(defun emacs-collab--sentinel (proc _event)
  (let ((conn (process-get proc 'emacs-collab-conn)))
    (when (and conn (not (process-live-p proc)))
      (emacs-collab--log "bridge process exited")
      (when (memq conn emacs-collab--connections)
        (unless (equal (emacs-collab-conn-status conn) "disconnecting")
          (message "emacs-collab: bridge exited; buffers keep their text, save them yourself"))
        (dolist (buf (emacs-collab--attached-buffers conn))
          (with-current-buffer buf (emacs-collab-mode -1)))
        (emacs-collab--drop-conn conn)))))

(defun emacs-collab--attached-buffers (conn)
  (let (bufs)
    (maphash (lambda (_ d)
               (when (buffer-live-p (emacs-collab-doc-buffer d))
                 (push (emacs-collab-doc-buffer d) bufs)))
             (emacs-collab-conn-docs conn))
    bufs))

;;; Reading

(defun emacs-collab--filter (proc string)
  (when-let* ((conn (process-get proc 'emacs-collab-conn)))
    (let ((data (concat (emacs-collab-conn-partial conn) string))
          (start 0) nl)
      (while (setq nl (string-search "\n" data start))
        (let ((line (substring data start nl)))
          (setq start (1+ nl))
          (unless (string-empty-p (string-trim line))
            (emacs-collab--handle-line conn line))))
      (setf (emacs-collab-conn-partial conn) (substring data start)))))

(defun emacs-collab--handle-line (conn line)
  (let ((msg (condition-case err
                 (json-parse-string line :object-type 'alist :array-type 'list)
               (error (emacs-collab--log "bad JSON from bridge: %S (%s)" err line)
                      nil))))
    (when (consp msg)
      (condition-case err
          (progn
            (run-hook-with-args 'emacs-collab-message-functions conn msg)
            (emacs-collab--dispatch conn msg))
        (error (emacs-collab--log "error handling %S: %S" (alist-get 't msg) err)
               (message "emacs-collab: internal error on %s: %S"
                        (alist-get 't msg) err))))))

(defun emacs-collab--dispatch (conn msg)
  (pcase (alist-get 't msg)
    ("hello" (setf (emacs-collab-conn-bridge conn) (alist-get 'bridge msg)
                   (emacs-collab-conn-capabilities conn) (alist-get 'capabilities msg)))
    ("ready" (emacs-collab--handle-ready conn msg))
    ("doc" (emacs-collab--handle-doc conn msg))
    ("remote" (emacs-collab--handle-remote conn msg))
    ("ack" (emacs-collab--handle-ack conn msg))
    ("peer" (emacs-collab--handle-peer conn msg))
    ("peer_left" (emacs-collab--handle-peer-left conn msg))
    ("file_event" (emacs-collab--handle-file-event conn msg))
    ("chat" (message "[collab] %s: %s" (alist-get 'from msg) (alist-get 'text msg)))
    ("status" (setf (emacs-collab-conn-status conn) (alist-get 'state msg)
                    (emacs-collab-conn-status-detail conn) (alist-get 'detail msg))
     (force-mode-line-update t))
    ("preview" (setf (emacs-collab-conn-preview conn) (alist-get 'url msg)))
    ("need_auth" (emacs-collab--handle-need-auth conn msg))
    ("error" (emacs-collab--handle-error conn msg))
    (_ nil)))

(defun emacs-collab--handle-ready (conn msg)
  (let* ((project (alist-get 'project msg))
         (root (file-name-as-directory (alist-get 'root project))))
    (setf (emacs-collab-conn-project conn) project
          (emacs-collab-conn-self conn) (alist-get 'self msg)
          (emacs-collab-conn-root conn) root
          (emacs-collab-conn-root-true conn) (file-name-as-directory (file-truename root))
          (emacs-collab-conn-ready conn) t)
    (emacs-collab--sync-start conn)
    (dolist (buf (buffer-list))
      (with-current-buffer buf (emacs-collab--maybe-attach conn)))
    (run-hook-with-args 'emacs-collab-ready-functions conn)))

(defun emacs-collab--handle-need-auth (conn msg)
  (let ((creds (and emacs-collab-need-auth-function
                    (funcall emacs-collab-need-auth-function conn
                             (alist-get 'fields msg) (alist-get 'reason msg)))))
    (if creds
        (emacs-collab--send-open conn creds)
      (message "emacs-collab: credentials needed (%S): %s"
               (alist-get 'fields msg) (or (alist-get 'reason msg) "")))))

(defun emacs-collab--handle-error (conn msg)
  (let ((code (alist-get 'code msg)) (path (alist-get 'path msg)))
    (message "emacs-collab: %s%s: %s%s" code (if path (format " [%s]" path) "")
             (alist-get 'message msg)
             (if (eq (alist-get 'fatal msg) t) " (fatal)" ""))
    (emacs-collab--log "error %s %s %s" code path (alist-get 'message msg))
    (when (and path (equal code "file_failed"))
      (emacs-collab--sync-failed conn path))
    (when (and path (member code '("desync" "resync")))
      (when-let* ((d (gethash path (emacs-collab-conn-docs conn))))
        (if (equal code "desync")
            (emacs-collab--reattach conn d)
          ;; The bridge sends a fresh `doc' itself after `resync'.
          (setf (emacs-collab-doc-synced d) nil))))))

;;; Attaching buffers

(defun emacs-collab--path-for (conn file)
  "Project-relative path of FILE under CONN's root, or nil."
  (when (and file (emacs-collab-conn-root-true conn) (not (file-remote-p file)))
    (let ((true (file-truename file)))
      (when (file-in-directory-p true (emacs-collab-conn-root-true conn))
        (file-relative-name true (emacs-collab-conn-root-true conn))))))

(defun emacs-collab--maybe-attach (conn)
  "Enable `emacs-collab-mode' in the current buffer if it is under CONN's root."
  (when-let* (((and buffer-file-name (not emacs-collab-mode)
                    (emacs-collab-conn-ready conn)))
              (path (emacs-collab--path-for conn buffer-file-name))
              ((emacs-collab--sync-attachable-p conn path))
              ((or (null emacs-collab-attach-predicate)
                   (funcall emacs-collab-attach-predicate conn path))))
    (setq emacs-collab--conn conn)
    (emacs-collab-mode 1)))

(defun emacs-collab--find-file-hook ()
  (dolist (conn emacs-collab--connections)
    (emacs-collab--maybe-attach conn)))

(defun emacs-collab--lighter ()
  (let ((conn emacs-collab--conn))
    (format " Collab[%s]" (if conn (emacs-collab-conn-status conn) "none"))))

(define-minor-mode emacs-collab-mode
  "Collaboratively edit this buffer through an emacs-collab bridge."
  :lighter (:eval (emacs-collab--lighter))
  (if emacs-collab-mode
      (emacs-collab--enable)
    (emacs-collab--disable)))

(defun emacs-collab--enable ()
  (let* ((conn (or emacs-collab--conn
                   (cl-find-if (lambda (c) (emacs-collab--path-for c buffer-file-name))
                               emacs-collab--connections)))
         (path (and conn (emacs-collab--path-for conn buffer-file-name))))
    (unless path
      (setq emacs-collab-mode nil)
      (user-error "emacs-collab: this buffer is not a file under a connected project"))
    (setq emacs-collab--conn conn
          emacs-collab--path path
          emacs-collab--known-size (buffer-size)
          emacs-collab--before nil
          emacs-collab--last-cursor nil)
    (let ((d (emacs-collab--make-doc :path path :buffer (current-buffer))))
      (puthash path d (emacs-collab-conn-docs conn))
      (add-hook 'before-change-functions #'emacs-collab--before-change nil t)
      (add-hook 'after-change-functions #'emacs-collab--after-change nil t)
      (add-hook 'kill-buffer-hook #'emacs-collab--kill-hook nil t)
      (add-hook 'post-command-hook #'emacs-collab--post-command nil t)
      (emacs-collab--lock)
      (emacs-collab--send conn (list :t "attach" :path path)))))

(defun emacs-collab--lock ()
  "Make the current buffer read-only until the bridge's `doc' arrives.
No edit can then be made that the `doc' reset would have to discard."
  (unless emacs-collab--locked
    (setq emacs-collab--locked (list buffer-read-only)
          buffer-read-only t)))

(defun emacs-collab--unlock ()
  "Restore the `buffer-read-only' value from before `emacs-collab--lock'."
  (when emacs-collab--locked
    (setq buffer-read-only (car emacs-collab--locked)
          emacs-collab--locked nil)))

(dolist (f '(emacs-collab--before-change emacs-collab--after-change
             emacs-collab--kill-hook emacs-collab--post-command))
  (put f 'permanent-local-hook t))

(defun emacs-collab--disable ()
  (remove-hook 'before-change-functions #'emacs-collab--before-change t)
  (remove-hook 'after-change-functions #'emacs-collab--after-change t)
  (remove-hook 'kill-buffer-hook #'emacs-collab--kill-hook t)
  (remove-hook 'post-command-hook #'emacs-collab--post-command t)
  (emacs-collab--unlock)
  (when (and emacs-collab--conn emacs-collab--path)
    (when-let* ((d (gethash emacs-collab--path (emacs-collab-conn-docs emacs-collab--conn))))
      (emacs-collab--cancel-ack d))
    (when (gethash emacs-collab--path (emacs-collab-conn-docs emacs-collab--conn))
      (remhash emacs-collab--path (emacs-collab-conn-docs emacs-collab--conn))
      (emacs-collab--send emacs-collab--conn
                          (list :t "detach" :path emacs-collab--path))))
  (remove-overlays nil nil 'emacs-collab-peer t)
  (setq emacs-collab--before nil))

(defun emacs-collab--kill-hook ()
  (when emacs-collab-mode (emacs-collab-mode -1)))

(defun emacs-collab--doc ()
  "Document state of the current buffer."
  (and emacs-collab--conn emacs-collab--path
       (gethash emacs-collab--path (emacs-collab-conn-docs emacs-collab--conn))))

(defun emacs-collab--reattach (conn d)
  "Ask the bridge for D's full text again; local edits are held back until then."
  (setf (emacs-collab-doc-synced d) nil
        (emacs-collab-doc-sent d) 0
        (emacs-collab-doc-seen d) 0
        (emacs-collab-doc-pending d) nil
        (emacs-collab-doc-acked d) 0)
  (emacs-collab--cancel-ack d)
  (when (buffer-live-p (emacs-collab-doc-buffer d))
    (with-current-buffer (emacs-collab-doc-buffer d) (emacs-collab--lock)))
  (emacs-collab--send conn (list :t "attach" :path (emacs-collab-doc-path d))))

(defun emacs-collab--resync (conn d why)
  "We detected a protocol problem on D: tell the bridge, then re-attach."
  (message "emacs-collab: %s desynchronised (%s); resynchronising" (emacs-collab-doc-path d) why)
  (emacs-collab--log "desync %s: %s" (emacs-collab-doc-path d) why)
  (emacs-collab--send conn (list :t "error" :code "desync" :message why
                                 :path (emacs-collab-doc-path d)))
  (emacs-collab--reattach conn d))

;;; `doc'

(defun emacs-collab--buffer-string ()
  (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max))))

(defun emacs-collab--replace-text (text)
  "Make the buffer hold TEXT, preserving point and markers where possible."
  (unless (string= text (emacs-collab--buffer-string))
    (let ((emacs-collab--applying t)
          (inhibit-read-only t)
          (src (generate-new-buffer " *emacs-collab-src*")))
      (unwind-protect
          (progn
            (with-current-buffer src (insert text))
            (undo-boundary)
            (save-restriction
              (widen)
              (replace-region-contents (point-min) (point-max) (lambda () src)
                                       emacs-collab-replace-timeout))
            (undo-boundary))
        (kill-buffer src)))))

(defun emacs-collab--handle-doc (conn msg)
  (let* ((path (alist-get 'path msg))
         (d (gethash path (emacs-collab-conn-docs conn)))
         (buf (and d (emacs-collab-doc-buffer d))))
    (when (and buf (buffer-live-p buf))
      (with-current-buffer buf
        (when (emacs-collab-doc-dirty d)
          (message "emacs-collab: %s: edits made before it synced were replaced by the shared text"
                   path))
        (emacs-collab--replace-text (or (alist-get 'text msg) ""))
        (setf (emacs-collab-doc-sent d) 0
              (emacs-collab-doc-seen d) 0
              (emacs-collab-doc-pending d) nil
              (emacs-collab-doc-acked d) 0
              (emacs-collab-doc-dirty d) nil
              (emacs-collab-doc-synced d) t)
        (emacs-collab--cancel-ack d)
        (emacs-collab--unlock)
        (setq emacs-collab--known-size (buffer-size)
              emacs-collab--before nil
              emacs-collab--last-cursor nil)
        (maphash (lambda (_ p) (when (equal (emacs-collab-peer-path p) path)
                                 (emacs-collab--render-peer conn p)))
                 (emacs-collab-conn-peers conn))
        (emacs-collab--send-cursor conn)))))

;;; Local edits

(defun emacs-collab--before-change (beg end)
  (when (and emacs-collab-mode (not emacs-collab--applying))
    (setq emacs-collab--before
          (list (buffer-size) beg end
                (and (<= (- end beg) 20000)
                     (buffer-substring-no-properties beg end))))))

(defun emacs-collab--after-change (beg end oldlen)
  (when (and emacs-collab-mode (not emacs-collab--applying))
    (let ((b emacs-collab--before)
          (d (emacs-collab--doc))
          (conn emacs-collab--conn))
      (setq emacs-collab--before nil)
      (when d
        (cond
         ;; Not yet synced: nothing to send; remember we have edits to report.
         ((not (emacs-collab-doc-synced d))
          (setf (emacs-collab-doc-dirty d) t)
          (setq emacs-collab--known-size (buffer-size)))
         ;; A change happened that we did not see in full (hooks inhibited).
         ((or (null b) (/= (car b) emacs-collab--known-size)
              (/= (- (nth 2 b) (nth 1 b)) oldlen))
          (emacs-collab--resync conn d "untracked buffer change"))
         (t
          (let ((ins (buffer-substring-no-properties beg end)))
            (unless (and (= oldlen (- end beg)) (equal ins (nth 3 b)))
              (let ((op (emacs-collab-ot-from-change (car b) (1- beg) oldlen ins)))
                (setq emacs-collab--known-size (buffer-size))
                (unless (emacs-collab-ot-noop-p op)
                  (emacs-collab--send-edit conn d op)))))))))))

(defun emacs-collab--send-edit (conn d op)
  ;; The edit's `seen' acknowledges everything applied so far.
  (emacs-collab--cancel-ack d)
  (setf (emacs-collab-doc-acked d) (emacs-collab-doc-seen d))
  (let ((seq (cl-incf (emacs-collab-doc-sent d))))
    (setf (emacs-collab-doc-pending d)
          (nconc (emacs-collab-doc-pending d) (list (cons seq op))))
    (emacs-collab--send conn (list :t "edit" :path (emacs-collab-doc-path d)
                                   :seq seq :seen (emacs-collab-doc-seen d)
                                   :op (vconcat op)))))

;;; Remote edits

(defun emacs-collab--apply-op (op)
  "Apply OP to the current buffer without triggering our change tracking."
  (let ((emacs-collab--applying t)
        (inhibit-read-only t))
    (undo-boundary)
    (save-excursion
      (save-restriction
        (widen)
        (let ((pos (point-min)))
          (dolist (c op)
            (cond ((stringp c)
                   (goto-char pos)
                   (insert c)
                   (setq pos (+ pos (length c))))
                  ((> c 0) (setq pos (+ pos c)))
                  (t (delete-region pos (- pos c))))))))
    (undo-boundary)
    (setq emacs-collab--known-size (buffer-size))))

(defun emacs-collab--handle-remote (conn msg)
  (let* ((path (alist-get 'path msg))
         (d (gethash path (emacs-collab-conn-docs conn)))
         (buf (and d (emacs-collab-doc-buffer d))))
    (when (and buf (buffer-live-p buf) (emacs-collab-doc-synced d))
      (let ((seq (alist-get 'seq msg))
            (s (alist-get 'seen msg))
            (op (alist-get 'op msg)))
        (condition-case err
            (with-current-buffer buf
              (unless (and (integerp seq) (integerp s) (listp op))
                (error "malformed remote message"))
              (unless (= seq (1+ (emacs-collab-doc-seen d)))
                (error "sequence gap: expected %d, got %s"
                       (1+ (emacs-collab-doc-seen d)) seq))
              (let ((pending (cl-remove-if (lambda (p) (<= (car p) s))
                                           (emacs-collab-doc-pending d)))
                    (op (emacs-collab-ot-normalize op))
                    (new nil))
                (dolist (p pending)
                  (let ((r (emacs-collab-ot-transform op (cdr p))))
                    (setq op (car r))
                    (push (cons (car p) (cdr r)) new)))
                (setq new (nreverse new))
                (unless (= (emacs-collab-ot-base-length op) (buffer-size))
                  (error "base length %d does not match buffer size %d"
                         (emacs-collab-ot-base-length op) (buffer-size)))
                (setf (emacs-collab-doc-pending d) new)
                (emacs-collab--apply-op op)
                (setf (emacs-collab-doc-seen d) seq)
                (emacs-collab--schedule-ack conn d)))
          (error (emacs-collab--resync conn d (error-message-string err))))))))

;;; Acknowledgements

(defun emacs-collab--cancel-ack (d)
  (when (timerp (emacs-collab-doc-ack-timer d))
    (cancel-timer (emacs-collab-doc-ack-timer d)))
  (setf (emacs-collab-doc-ack-timer d) nil))

(defun emacs-collab--schedule-ack (conn d)
  "Acknowledge the bridge's edits once idle, unless we send an edit first."
  (unless (emacs-collab-doc-ack-timer d)
    (setf (emacs-collab-doc-ack-timer d)
          (run-with-idle-timer emacs-collab-ack-idle-delay nil
                               #'emacs-collab--ack-timer conn d))))

(defun emacs-collab--ack-timer (conn d)
  (setf (emacs-collab-doc-ack-timer d) nil)
  (when (and (emacs-collab-doc-synced d)
             (eq d (gethash (emacs-collab-doc-path d) (emacs-collab-conn-docs conn)))
             (> (emacs-collab-doc-seen d) (emacs-collab-doc-acked d)))
    (setf (emacs-collab-doc-acked d) (emacs-collab-doc-seen d))
    (emacs-collab--send conn (list :t "ack" :path (emacs-collab-doc-path d)
                                   :seen (emacs-collab-doc-seen d)))))

(defun emacs-collab--handle-ack (conn msg)
  "The bridge has applied our edits up to `seen': forget them."
  (let* ((path (alist-get 'path msg))
         (d (gethash path (emacs-collab-conn-docs conn)))
         (s (alist-get 'seen msg)))
    (when (and d (emacs-collab-doc-synced d))
      (if (and (integerp s) (<= 0 s (emacs-collab-doc-sent d)))
          (setf (emacs-collab-doc-pending d)
                (cl-remove-if (lambda (p) (<= (car p) s))
                              (emacs-collab-doc-pending d)))
        (emacs-collab--resync conn d (format "ack.seen %s out of range" s))))))

;;; Cursors and peers

(defun emacs-collab--post-command ()
  (when-let* ((conn emacs-collab--conn))
    (unless (emacs-collab-conn-cursor-timer conn)
      (setf (emacs-collab-conn-cursor-timer conn)
            (run-with-idle-timer emacs-collab-cursor-idle-delay nil
                                 #'emacs-collab--cursor-timer conn)))))

(defun emacs-collab--cursor-timer (conn)
  (setf (emacs-collab-conn-cursor-timer conn) nil)
  (emacs-collab--send-cursor conn))

(defun emacs-collab--send-cursor (conn &optional buffer)
  "Send point and mark of BUFFER (default: current) if it changed."
  (with-current-buffer (or buffer (current-buffer))
    (when (and emacs-collab-mode (eq emacs-collab--conn conn)
               (let ((d (emacs-collab--doc))) (and d (emacs-collab-doc-synced d))))
      (let* ((pos (1- (point)))
             (mark (and (region-active-p) (mark t) (1- (mark t))))
             (cur (cons pos mark)))
        (unless (equal cur emacs-collab--last-cursor)
          (setq emacs-collab--last-cursor cur)
          (emacs-collab--send
           conn (append (list :t "cursor" :path emacs-collab--path :pos pos)
                        (and mark (list :mark mark)))))))))

(defun emacs-collab--clear-peer-overlays (peer)
  (mapc #'delete-overlay (emacs-collab-peer-overlays peer))
  (setf (emacs-collab-peer-overlays peer) nil))

(defun emacs-collab--peer-color (peer)
  (let ((c (emacs-collab-peer-color peer)))
    (if (and (stringp c) (color-defined-p c)) c "orange")))

(defun emacs-collab--render-peer (conn peer)
  "Redraw PEER's cursor overlays in the buffer of its document."
  (emacs-collab--clear-peer-overlays peer)
  (let* ((d (and (emacs-collab-peer-path peer)
                 (gethash (emacs-collab-peer-path peer) (emacs-collab-conn-docs conn))))
         (buf (and d (emacs-collab-doc-buffer d)))
         (pos (emacs-collab-peer-pos peer)))
    (when (and buf (buffer-live-p buf) (integerp pos))
      (with-current-buffer buf
        (save-restriction
          (widen)
          (let* ((color (emacs-collab--peer-color peer))
                 (name (or (emacs-collab-peer-name peer) "peer"))
                 (p (max (point-min) (min (point-max) (1+ pos))))
                 (mk (emacs-collab-peer-mark peer))
                 ov)
            (if (or (>= p (point-max)) (eq (char-after p) ?\n))
                (setq ov (make-overlay p p buf))
              (setq ov (make-overlay p (1+ p) buf))
              (overlay-put ov 'face `(:background ,color :foreground "black")))
            (when (or (>= p (point-max)) (eq (char-after p) ?\n))
              (overlay-put ov 'before-string
                           (propertize " " 'face `(:background ,color)
                                       'cursor t)))
            (overlay-put ov 'help-echo name)
            (overlay-put ov 'emacs-collab-peer t)
            (overlay-put ov 'priority 100)
            (push ov (emacs-collab-peer-overlays peer))
            (when (integerp mk)
              (let* ((m (max (point-min) (min (point-max) (1+ mk))))
                     (mo (make-overlay (min p m) (max p m) buf)))
                (overlay-put mo 'face `(:underline (:color ,color :style line)))
                (overlay-put mo 'help-echo name)
                (overlay-put mo 'emacs-collab-peer t)
                (push mo (emacs-collab-peer-overlays peer))))))))))

(defun emacs-collab--handle-peer (conn msg)
  (let* ((id (alist-get 'id msg))
         (peers (emacs-collab-conn-peers conn))
         (peer (or (gethash id peers)
                   (puthash id (emacs-collab--make-peer :id id) peers))))
    (when (assq 'name msg) (setf (emacs-collab-peer-name peer) (alist-get 'name msg)))
    (when (assq 'color msg) (setf (emacs-collab-peer-color peer) (alist-get 'color msg)))
    (when (assq 'path msg)
      (setf (emacs-collab-peer-path peer) (alist-get 'path msg)
            (emacs-collab-peer-pos peer) (alist-get 'pos msg)
            (emacs-collab-peer-mark peer) (alist-get 'mark msg)))
    (emacs-collab--render-peer conn peer)
    (run-hook-with-args 'emacs-collab-peer-functions conn peer)))

(defun emacs-collab--handle-peer-left (conn msg)
  (let* ((id (alist-get 'id msg))
         (peer (gethash id (emacs-collab-conn-peers conn))))
    (when peer
      (emacs-collab--clear-peer-overlays peer)
      (remhash id (emacs-collab-conn-peers conn)))))

;;; Files

(defun emacs-collab--handle-file-event (conn msg)
  (let* ((op (alist-get 'op msg))
         (path (alist-get 'path msg))
         (own (emacs-collab--sync-note-event conn msg))
         (file (and (stringp path) (emacs-collab-conn-root conn)
                    (expand-file-name path (emacs-collab-conn-root conn))))
         (buf (and file (find-buffer-visiting file))))
    (when (and buf (not own) (member op '("create" "change"))
               (not (buffer-local-value 'emacs-collab-mode buf))
               (not (buffer-modified-p buf)))
      (with-current-buffer buf (revert-buffer t t t)))
    (when (and buf (equal op "rename"))
      (message "emacs-collab: %s was renamed to %s on the service" path (alist-get 'to msg)))
    (emacs-collab--sync-attach-waiting conn)))

;;; Commands

(defun emacs-collab-status ()
  "Show the state of the current collaboration connection."
  (interactive)
  (if-let* ((conn (or emacs-collab--conn (car emacs-collab--connections))))
      (message "emacs-collab: %s%s; root %s; %d document(s), %d peer(s)"
               (emacs-collab-conn-status conn)
               (if-let* ((x (emacs-collab-conn-status-detail conn))) (format " (%s)" x) "")
               (or (emacs-collab-conn-root conn) "-")
               (hash-table-count (emacs-collab-conn-docs conn))
               (hash-table-count (emacs-collab-conn-peers conn)))
    (message "emacs-collab: not connected")))

(defun emacs-collab-show-log (&optional internal)
  "Show the bridge's stderr log.  With prefix INTERNAL, show our own log."
  (interactive "P")
  (let ((conn (or emacs-collab--conn (car emacs-collab--connections))))
    (pop-to-buffer
     (if (or internal (not conn) (not (buffer-live-p (emacs-collab-conn-stderr-buffer conn))))
         (get-buffer-create " *emacs-collab-log*")
       (emacs-collab-conn-stderr-buffer conn)))))

(defun emacs-collab-send-chat (text)
  "Send the chat message TEXT."
  (interactive "sChat: ")
  (when-let* ((conn (or emacs-collab--conn (car emacs-collab--connections))))
    (emacs-collab--send conn (list :t "chat" :text text))))

(defun emacs-collab-file-create (conn path &optional text b64)
  "Ask the bridge of CONN to create PATH (project-relative) with TEXT.
With B64 (the standard base64 of the bytes, needs the `upload'
capability) instead of TEXT, the file is binary.  The bridge answers with
a `file_event' once the service has it."
  (emacs-collab--send conn (append (list :t "file" :op "create" :path path)
                                   (and text (list :text text))
                                   (and b64 (list :b64 b64)))))

(defun emacs-collab-file-change (conn path &optional text b64)
  "Send the new content of the unattached file PATH to the bridge of CONN.
Give TEXT, or B64 (base64 of the bytes, needs `upload')."
  (emacs-collab--send conn (append (list :t "file" :op "change" :path path)
                                   (and text (list :text text))
                                   (and b64 (list :b64 b64)))))

(defun emacs-collab-file-rename (conn path to)
  "Ask the bridge of CONN to rename PATH to TO (both project-relative)."
  (emacs-collab--send conn (list :t "file" :op "rename" :path path :to to)))

(defun emacs-collab-file-delete (conn path)
  "Ask the bridge of CONN to delete PATH (project-relative)."
  (emacs-collab--send conn (list :t "file" :op "delete" :path path)))

;;; Mirror sync
;;
;; Files that appear or change in the mirror outside an attached buffer
;; (a new image, a file saved from a new buffer, a script's output) are
;; uploaded to the service through `file' create/change messages.
;; Deletions are never propagated automatically; see
;; `emacs-collab-rename-file' and `emacs-collab-delete-file'.

(defcustom emacs-collab-sync t
  "Non-nil: upload new and changed unattached files of the mirror.
Only for bridges with the `files' capability (binary files also need `upload')."
  :type 'boolean)

(defcustom emacs-collab-sync-interval 3
  "Seconds between scans of the mirror for new or changed files."
  :type 'number)

(defcustom emacs-collab-sync-max-text 1048576
  "Largest file, in bytes, that is sent as text; bigger ones go as base64."
  :type 'integer)

(defcustom emacs-collab-sync-max-file (* 64 1048576)
  "Largest file, in bytes, that is uploaded at all."
  :type 'integer)

(defvar emacs-collab-sync-ignore-regexp nil
  "Project-relative paths the mirror sync never uploads (a regexp, or nil).
Workspaces set this while a session is open (Overleaf: its build
output).  Dotfiles and dot-directories, `.git', Emacs lock, backup and
auto-save files are always ignored.  A directory is matched with a
trailing slash.  May also be a function called as (CONN PATH).")

(defconst emacs-collab--sync-pending-timeout 120
  "Seconds after which an unanswered upload is forgotten (and may be re-sent).")

(defun emacs-collab--sync-active-p (conn)
  (and emacs-collab-sync (emacs-collab-conn-ready conn)
       (member "files" (emacs-collab-conn-capabilities conn))
       t))

(defun emacs-collab--sync-ignored-p (conn path &optional dir)
  "Non-nil if PATH (project-relative; DIR if a directory) is not synced."
  (or (cl-some (lambda (c) (or (string-prefix-p "." c) (string-suffix-p "~" c)
                               (and (> (length c) 1) (string-prefix-p "#" c)
                                    (string-suffix-p "#" c))))
               (split-string path "/" t))
      (let ((ig emacs-collab-sync-ignore-regexp)
            (p (if dir (concat path "/") path)))
        (cond ((stringp ig) (string-match-p ig p))
              ((functionp ig) (funcall ig conn p))))))

(defun emacs-collab--sync-stat (file)
  "(SIZE MTIME) of the regular file FILE, or nil."
  (when-let* ((a (file-attributes file)))
    (and (null (file-attribute-type a))
         (list (file-attribute-size a)
               (float-time (file-attribute-modification-time a))))))

(defun emacs-collab--sync-read (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun emacs-collab--sync-sig (file)
  "(SIZE MTIME SHA1) of FILE as it is now, or nil."
  (when-let* ((st (emacs-collab--sync-stat file)))
    (append st (list (secure-hash 'sha1 (emacs-collab--sync-read file))))))

(defun emacs-collab--sync-list (conn &optional only)
  "List of (PATH . (SIZE MTIME)) of the syncable files of CONN's mirror.
With ONLY, a list of paths, look just at those."
  (let ((root (emacs-collab-conn-root conn)) out)
    (if only
        (dolist (rel only)
          (let ((st (and (not (emacs-collab--sync-ignored-p conn rel))
                         (emacs-collab--sync-stat (expand-file-name rel root)))))
            (when st (push (cons rel st) out))))
      (cl-labels
          ((walk (dir rel)
             (dolist (e (ignore-errors (directory-files-and-attributes dir nil nil t)))
               (let* ((name (car e)) (type (file-attribute-type (cdr e)))
                      (r (concat rel name)))
                 (unless (or (member name '("." ".."))
                             (emacs-collab--sync-ignored-p conn r (eq type t)))
                   (cond ((eq type t) (walk (concat dir name "/") (concat r "/")))
                         ((null type)
                          (push (cons r (list (file-attribute-size (cdr e))
                                              (float-time (file-attribute-modification-time
                                                           (cdr e)))))
                                out))))))))
        (walk root "")))
    out))

(defun emacs-collab--sync-start (conn)
  "Set up the sync state of CONN from its mirror and start the scan timer."
  (emacs-collab--sync-stop conn)
  (clrhash (emacs-collab-conn-sync-table conn))
  (clrhash (emacs-collab-conn-sync-known conn))
  (clrhash (emacs-collab-conn-sync-pending conn))
  (clrhash (emacs-collab-conn-sync-failed conn))
  (when (emacs-collab--sync-active-p conn)
    (dolist (f (alist-get 'files (emacs-collab-conn-project conn)))
      (puthash f t (emacs-collab-conn-sync-known conn)))
    (pcase-dolist (`(,rel . ,st) (emacs-collab--sync-list conn))
      (puthash rel t (emacs-collab-conn-sync-known conn))
      (puthash rel (append st (list (secure-hash
                                     'sha1 (emacs-collab--sync-read
                                            (expand-file-name
                                             rel (emacs-collab-conn-root conn))))))
               (emacs-collab-conn-sync-table conn)))
    (setf (emacs-collab-conn-sync-timer conn)
          (run-with-timer emacs-collab-sync-interval emacs-collab-sync-interval
                          #'emacs-collab--sync-tick conn))
    (add-hook 'after-save-hook #'emacs-collab--sync-after-save)))

(defun emacs-collab--sync-stop (conn)
  (dolist (slot '(sync-timer sync-debounce))
    (let ((tm (if (eq slot 'sync-timer) (emacs-collab-conn-sync-timer conn)
                (emacs-collab-conn-sync-debounce conn))))
      (when (timerp tm) (cancel-timer tm))))
  (setf (emacs-collab-conn-sync-timer conn) nil
        (emacs-collab-conn-sync-debounce conn) nil
        (emacs-collab-conn-sync-dirty conn) nil)
  (unless (cl-some (lambda (c) (and (not (eq c conn)) (emacs-collab-conn-sync-timer c)))
                   emacs-collab--connections)
    (remove-hook 'after-save-hook #'emacs-collab--sync-after-save)))

(defun emacs-collab--sync-live-p (conn)
  (and (memq conn emacs-collab--connections) (emacs-collab--sync-active-p conn)))

(defun emacs-collab--sync-tick (conn)
  (if (not (emacs-collab--sync-live-p conn))
      (emacs-collab--sync-stop conn)
    (condition-case err (emacs-collab--sync-scan conn)
      (error (emacs-collab--log "sync scan failed: %S" err)))))

(defun emacs-collab--sync-scan (conn &optional only)
  "Upload what is new or changed in CONN's mirror (just the paths ONLY, if given)."
  (when (emacs-collab--sync-live-p conn)
    (let ((now (float-time)))
      (maphash (lambda (k v)
                 (when (> (- now (cdr v)) emacs-collab--sync-pending-timeout)
                   (remhash k (emacs-collab-conn-sync-pending conn))))
               (emacs-collab-conn-sync-pending conn)))
    (pcase-dolist (`(,rel . ,st) (emacs-collab--sync-list conn only))
      (emacs-collab--sync-check conn rel st))
    (emacs-collab--sync-attach-waiting conn)))

(defun emacs-collab--sync-check (conn rel st)
  "Upload REL (stat ST = (SIZE MTIME)) if it differs from what the service has."
  (let* ((table (emacs-collab-conn-sync-table conn))
         (entry (gethash rel table))
         (size (car st)) (mtime (cadr st)))
    (cond
     ;; Attached buffers are authoritative and sync live; just track them.
     ((gethash rel (emacs-collab-conn-docs conn))
      (puthash rel (list size mtime nil) table))
     ((gethash rel (emacs-collab-conn-sync-pending conn)))
     ((and entry (equal size (nth 0 entry)) (equal mtime (nth 1 entry))))
     ((> size emacs-collab-sync-max-file)
      (unless (gethash rel (emacs-collab-conn-sync-failed conn))
        (puthash rel 'too-big (emacs-collab-conn-sync-failed conn))
        (message "emacs-collab: %s is too big to upload (%d bytes)" rel size)))
     (t
      (let* ((bytes (emacs-collab--sync-read
                     (expand-file-name rel (emacs-collab-conn-root conn))))
             (sha (secure-hash 'sha1 bytes))
             (sig (list size mtime sha)))
        (cond
         ((and entry (equal sha (nth 2 entry))) (puthash rel sig table))
         ((equal (gethash rel (emacs-collab-conn-sync-failed conn)) sha))
         (t (emacs-collab--sync-upload
             conn rel bytes sig
             (if (or entry (gethash rel (emacs-collab-conn-sync-known conn)))
                 "change" "create")))))))))

(defun emacs-collab--sync-bytes-text (bytes)
  "BYTES decoded as text if they are valid UTF-8 without NUL, else nil."
  (and (not (string-search "\0" bytes))
       (let ((s (decode-coding-string bytes 'utf-8-unix t)))
         (and (not (memq 'eight-bit (find-charset-string s)))
              (string-replace "\r\n" "\n" s)))))

(defun emacs-collab--sync-upload (conn rel bytes sig op)
  (let ((text (and (<= (length bytes) emacs-collab-sync-max-text)
                   (emacs-collab--sync-bytes-text bytes))))
    (cond
     ((or text (member "upload" (emacs-collab-conn-capabilities conn)))
      (puthash rel (cons sig (float-time)) (emacs-collab-conn-sync-pending conn))
      (remhash rel (emacs-collab-conn-sync-failed conn))
      (emacs-collab--send
       conn (append (list :t "file" :op op :path rel)
                    (if text (list :text text)
                      (list :b64 (base64-encode-string bytes t))))))
     (t (puthash rel (nth 2 sig) (emacs-collab-conn-sync-failed conn))
        (message "emacs-collab: %s is binary and the bridge cannot take uploads; not synced"
                 rel)))))

(defun emacs-collab--sync-failed (conn path)
  "The bridge refused an upload (or other file op) of PATH."
  (when-let* ((p (gethash path (emacs-collab-conn-sync-pending conn))))
    (remhash path (emacs-collab-conn-sync-pending conn))
    ;; Not retried until the file changes again.
    (puthash path (nth 2 (car p)) (emacs-collab-conn-sync-failed conn))))

(defun emacs-collab--sync-note-event (conn msg)
  "Update the sync state for the `file_event' MSG.
Return non-nil if it acknowledges one of our uploads."
  (let ((op (alist-get 'op msg)) (path (alist-get 'path msg))
        (to (alist-get 'to msg))
        (table (emacs-collab-conn-sync-table conn))
        (known (emacs-collab-conn-sync-known conn))
        (pending (emacs-collab-conn-sync-pending conn)))
    (when (stringp path)
      (pcase op
        ((or "create" "change")
         (puthash path t known)
         (let ((p (gethash path pending)))
           (cond
            (p (remhash path pending)
               (when (car p) (puthash path (car p) table)))
            ((and (emacs-collab--sync-active-p conn)
                  (not (emacs-collab--sync-ignored-p conn path)))
             (let ((file (expand-file-name path (emacs-collab-conn-root conn))))
               (if (gethash path (emacs-collab-conn-docs conn))
                   (when-let* ((st (emacs-collab--sync-stat file)))
                     (puthash path (append st '(nil)) table))
                 (when-let* ((sig (ignore-errors (emacs-collab--sync-sig file))))
                   (puthash path sig table))))))
           (and p t)))
        ("rename"
         (when (stringp to)
           (when-let* ((e (gethash path table)))
             (puthash to e table))
           (remhash path table) (remhash path known)
           (puthash to t known)
           (emacs-collab--sync-follow-rename conn path to))
         nil)
        ("delete"
         (remhash path table) (remhash path known) (remhash path pending)
         (let ((file (expand-file-name path (emacs-collab-conn-root conn))))
           (when (and (file-exists-p file) (not (file-directory-p file)))
             (ignore-errors (delete-file file))))
         nil)))))

(defun emacs-collab--sync-follow-rename (conn path to)
  "The service renamed PATH to TO: make the mirror and an unattached buffer follow.
The bridge normally moved the mirror file already; if it did not, we do."
  (let* ((root (emacs-collab-conn-root conn))
         (old (expand-file-name path root)) (new (expand-file-name to root)))
    (when (and (file-exists-p old) (not (file-exists-p new)))
      (ignore-errors
        (make-directory (file-name-directory new) t)
        (rename-file old new)))
    (when-let* ((buf (find-buffer-visiting old)))
      (unless (buffer-local-value 'emacs-collab-mode buf)
        (with-current-buffer buf
          (let ((mod (buffer-modified-p)))
            (set-visited-file-name new nil t)
            (set-buffer-modified-p mod)))))))

(defun emacs-collab--sync-attachable-p (conn path)
  "Non-nil if a buffer of PATH may be attached now: the service has the file."
  (or (not (emacs-collab--sync-active-p conn))
      (gethash path (emacs-collab-conn-sync-known conn))))

(defun emacs-collab--sync-attach-waiting (conn)
  "Attach the buffers of new files that the service has by now."
  (let ((wait (emacs-collab-conn-sync-wait conn)))
    (maphash
     (lambda (rel _)
       (when (and (gethash rel (emacs-collab-conn-sync-known conn))
                  (not (gethash rel (emacs-collab-conn-sync-pending conn))))
         (let ((buf (find-buffer-visiting
                     (expand-file-name rel (emacs-collab-conn-root conn)))))
           (cond ((not (buffer-live-p buf)) (remhash rel wait))
                 ((buffer-local-value 'emacs-collab-mode buf) (remhash rel wait))
                 ((not (buffer-modified-p buf))
                  (remhash rel wait)
                  (with-current-buffer buf (emacs-collab--maybe-attach conn)))))))
     wait)))

(defun emacs-collab--sync-conn-for-file (file)
  "The live syncing connection whose mirror contains FILE, and its path."
  (when (and file (not (file-remote-p file)))
    (cl-some (lambda (c)
               (when (emacs-collab--sync-live-p c)
                 (when-let* ((p (emacs-collab--path-for c file)))
                   (cons c p))))
             emacs-collab--connections)))

(defun emacs-collab--sync-after-save ()
  "`after-save-hook': upload a file saved under a mirror, soon."
  (when-let* ((cp (emacs-collab--sync-conn-for-file buffer-file-name)))
    (let ((conn (car cp)) (rel (cdr cp)))
      (unless (or emacs-collab-mode (emacs-collab--sync-ignored-p conn rel))
        (when (and (not (gethash rel (emacs-collab-conn-sync-known conn)))
                   (or (null emacs-collab-attach-predicate)
                       (funcall emacs-collab-attach-predicate conn rel)))
          (puthash rel t (emacs-collab-conn-sync-wait conn)))
        (cl-pushnew rel (emacs-collab-conn-sync-dirty conn) :test #'equal)
        (unless (timerp (emacs-collab-conn-sync-debounce conn))
          (setf (emacs-collab-conn-sync-debounce conn)
                (run-with-timer 0.2 nil #'emacs-collab--sync-debounced conn)))))))

(defun emacs-collab--sync-debounced (conn)
  (let ((paths (emacs-collab-conn-sync-dirty conn)))
    (setf (emacs-collab-conn-sync-dirty conn) nil
          (emacs-collab-conn-sync-debounce conn) nil)
    (when paths
      (condition-case err (emacs-collab--sync-scan conn paths)
        (error (emacs-collab--log "sync scan failed: %S" err))))))

;;;###autoload
(defun emacs-collab-sync-file (file)
  "Upload FILE now if it is in a mirror and new or changed.
Does not wait for the timer."
  (when-let* ((cp (emacs-collab--sync-conn-for-file file)))
    (emacs-collab--sync-scan (car cp) (list (cdr cp)))
    t))

(defun emacs-collab-sync-now (&optional conn)
  "Scan the whole mirror of CONN (default: the current one) and upload changes."
  (interactive)
  (when-let* ((conn (or conn emacs-collab--conn (car emacs-collab--connections))))
    (emacs-collab--sync-scan conn)))

(defun emacs-collab--sync-target-file ()
  (or buffer-file-name
      (and (derived-mode-p 'dired-mode) (fboundp 'dired-get-filename)
           (dired-get-filename nil t))
      (user-error "This buffer is not visiting a file")))

;;;###autoload
(defun emacs-collab-rename-file (new-name &optional file)
  "Rename FILE (default: this buffer's file) to NEW-NAME, here and on the service."
  (interactive
   (let ((f (emacs-collab--sync-target-file)))
     (list (read-file-name (format "Rename %s to: " (file-name-nondirectory f))
                           (file-name-directory f) nil nil
                           (file-name-nondirectory f))
           f)))
  (let* ((file (or file (emacs-collab--sync-target-file)))
         (cp (or (emacs-collab--sync-conn-for-file file)
                 (user-error "Not a file of a connected project")))
         (conn (car cp)) (rel (cdr cp))
         (new (expand-file-name new-name))
         (to (or (cdr (emacs-collab--sync-conn-for-file new))
                 (user-error "The new name must be inside the project")))
         (buf (find-buffer-visiting file)))
    (when (file-exists-p new) (user-error "%s already exists" new))
    ;; The bridge moves the mirror file; the buffer follows on its `file_event'.
    (when buf
      (with-current-buffer buf
        (when (buffer-modified-p) (save-buffer))
        (when emacs-collab-mode (emacs-collab-mode -1)))
      (puthash to t (emacs-collab-conn-sync-wait conn)))
    (let ((table (emacs-collab-conn-sync-table conn)))
      (when-let* ((e (gethash rel table))) (puthash to e table))
      (remhash rel table))
    (emacs-collab--send conn (list :t "file" :op "rename" :path rel :to to))
    (message "emacs-collab: renamed %s to %s" rel to)))

;;;###autoload
(defun emacs-collab-delete-file (&optional file)
  "Delete FILE (default: this buffer's file) here and on the service.
Asks first."
  (interactive)
  (let* ((file (or file (emacs-collab--sync-target-file)))
         (cp (or (emacs-collab--sync-conn-for-file file)
                 (user-error "Not a file of a connected project")))
         (conn (car cp)) (rel (cdr cp)))
    (when (y-or-n-p (format "Delete %s locally and on the service? " rel))
      (when-let* ((buf (find-buffer-visiting file)))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      ;; The bridge removes the mirror file (we do on its `file_event').  Until
      ;; then the file must not look new to the scan.
      (puthash rel (cons nil (float-time)) (emacs-collab-conn-sync-pending conn))
      (remhash rel (emacs-collab-conn-sync-table conn))
      (remhash rel (emacs-collab-conn-sync-wait conn))
      (emacs-collab--send conn (list :t "file" :op "delete" :path rel))
      (message "emacs-collab: deleted %s" rel))))

(provide 'emacs-collab)
;;; emacs-collab.el ends here
