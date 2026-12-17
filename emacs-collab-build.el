;;; emacs-collab-build.el --- Which files of a LaTeX mirror are build output  -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Author: Joy H.J. Lee
;; Keywords: tex, tools
;; Package-Requires: ((emacs "30.1") (emacs-collab "0.1"))

;; This file is free software; see COPYING.

;;; Commentary:

;; The mirror sync (`emacs-collab-sync') must not upload what the local
;; latexmk builds.  It uses the rule Overleaf itself uses: a file is build
;; output if some `*.fls' file of the mirror (latexmk always writes one, with
;; -recorder) lists it in an `OUTPUT' line, or an `.fdb_latexmk' file lists it
;; as generated.  So a figure `plot.pdf' that nobody's LaTeX run wrote is
;; uploaded, and `main.pdf' is not.
;;
;; Also never synced: the .fls and .fdb_latexmk files, latexmk's -outdir and
;; -auxdir (from AUCTeX's `TeX-output-dir' or a latexmkrc in the mirror), and,
;; before any build has left an .fls, the files named after the main file with
;; a build extension and `_minted-<main>/'.
;;
;;   (setf (emacs-collab-conn-sync-ignore conn)
;;         (lambda (conn path) (emacs-collab-build-output-p conn path "main.tex")))

;;; Code:

(require 'cl-lib)
(require 'emacs-collab)

(defvar TeX-output-dir)

(defvar emacs-collab-build-cache-ttl 1
  "Seconds the list of .fls files and their contents is trusted.")

(defconst emacs-collab-build--extensions
  '("pdf" "aux" "log" "out" "toc" "lof" "lot" "synctex.gz" "blg" "bcf" "run.xml"
    "nav" "snm" "vrb" "xdv" "fls" "fdb_latexmk")
  "Extensions of what a build of the main file leaves next to it.")

(defvar emacs-collab-build--cache (make-hash-table :test 'equal)
  "Root -> plist (:checked TIME :stamps ALIST :outputs HASH :dirs LIST).")

(defun emacs-collab-build--mtime (file)
  (when-let* ((a (file-attributes file))) (file-attribute-modification-time a)))

(defun emacs-collab-build--files (root)
  "The .fls, .fdb_latexmk and latexmkrc files under ROOT."
  (let (out)
    (cl-labels
        ((walk (dir)
           (dolist (e (ignore-errors (directory-files-and-attributes dir t nil t)))
             (let ((name (file-name-nondirectory (car e)))
                   (type (file-attribute-type (cdr e))))
               (cond ((member name '("." "..")))
                     ((eq type t)
                      (unless (string-prefix-p "." name) (walk (car e))))
                     ((string-match-p "\\.\\(?:fls\\|fdb_latexmk\\)\\'\\|\\`\\.?latexmkrc\\'" name)
                      (push (car e) out)))))))
      (walk (directory-file-name root)))
    (sort out #'string<)))

(defun emacs-collab-build--rel (root pwd name)
  "NAME (relative to PWD, or absolute) as a path relative to ROOT, or nil."
  (let* ((root (file-name-as-directory root))
         (abs (expand-file-name name pwd))
         (pwd-dir (file-name-as-directory (expand-file-name pwd))))
    ;; PWD may be where latexmk ran on another machine or mount: only its
    ;; relation to the file matters.
    (when (and (file-name-absolute-p name) (string-prefix-p pwd-dir abs)
               (not (string-prefix-p root abs)))
      (setq abs (expand-file-name (substring abs (length pwd-dir)) root)))
    (when (string-prefix-p root abs)
      (substring abs (length root)))))

(defun emacs-collab-build--parse (root file outputs dirs)
  "Add what FILE (.fls, .fdb_latexmk or latexmkrc) says to OUTPUTS and DIRS."
  (let ((name (file-name-nondirectory file))
        (pwd (file-name-as-directory root)))
    (with-temp-buffer
      (ignore-errors (insert-file-contents file))
      (goto-char (point-min))
      (cond
       ((string-suffix-p ".fls" name)
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties (point) (line-end-position))))
            (cond ((string-prefix-p "PWD " line)
                   (let ((p (string-trim (substring line 4))))
                     ;; Inside the mirror, or (another mount) taken to be it.
                     (setq pwd (if (string-prefix-p (file-name-as-directory root)
                                                    (file-name-as-directory p))
                                   p root))))
                  ((string-prefix-p "OUTPUT " line)
                   (when-let* ((r (emacs-collab-build--rel
                                   root pwd (string-trim (substring line 7)))))
                     (puthash r t outputs)))))
          (forward-line 1)))
       ((string-suffix-p ".fdb_latexmk" name)
        (let ((generated nil))
          (while (not (eobp))
            (let ((line (buffer-substring-no-properties (point) (line-end-position))))
              (cond
               ((string-prefix-p "[" line) (setq generated nil))
               ((string-match-p "\\`\\s-*(generated)\\s-*\\'" line) (setq generated t))
               ((and generated (string-match "\\`\\s-+\"\\([^\"]+\\)\"\\s-*\\'" line))
                (when-let* ((r (emacs-collab-build--rel root root (match-string 1 line))))
                  (puthash r t outputs)))
               ;; "file" MTIME SIZE "md5" "creator": a creator means we built it
               ((string-match
                 "\\`\\s-+\"\\([^\"]+\\)\"\\s-+[0-9]+\\s-+[0-9]+\\s-+\"[^\"]*\"\\s-+\"[^\"]+\""
                 line)
                (when-let* ((r (emacs-collab-build--rel root root (match-string 1 line))))
                  (puthash r t outputs)))))
            (forward-line 1))))
       (t                               ; latexmkrc
        (while (re-search-forward
                "\\$\\(?:out\\|aux\\)_dir\\s-*=\\s-*['\"]\\([^'\"]+\\)['\"]" nil t)
          (when-let* ((r (emacs-collab-build--rel root root (match-string 1))))
            (unless (member r '("" "." "./"))
              (push (file-name-as-directory r) dirs)))))))
    dirs))

(defun emacs-collab-build--state (root)
  "The parsed build state of ROOT, refreshed when an .fls changed."
  (let* ((c (gethash root emacs-collab-build--cache))
         (now (float-time)))
    (if (and c (< (- now (plist-get c :checked)) emacs-collab-build-cache-ttl))
        c
      (let* ((files (emacs-collab-build--files root))
             (stamps (mapcar (lambda (f) (cons f (emacs-collab-build--mtime f))) files)))
        (if (and c (equal (length stamps) (length (plist-get c :stamps)))
                 (cl-every (lambda (a b) (and (equal (car a) (car b))
                                              (time-equal-p (cdr a) (cdr b))))
                           stamps (plist-get c :stamps)))
            (plist-put c :checked now)
          (let ((outputs (make-hash-table :test 'equal)) dirs)
            (dolist (f files)
              (setq dirs (emacs-collab-build--parse root f outputs dirs)))
            (puthash root (list :checked now :stamps stamps :outputs outputs :dirs dirs)
                     emacs-collab-build--cache)))))))

(defun emacs-collab-build--tex-output-dir (root main)
  "AUCTeX's output directory for MAIN (relative to ROOT), or nil."
  (let* ((buf (and main (get-file-buffer (expand-file-name main root))))
         (out (cond ((and buf (local-variable-p 'TeX-output-dir buf))
                     (buffer-local-value 'TeX-output-dir buf))
                    ((boundp 'TeX-output-dir) (default-value 'TeX-output-dir))))
         (dir (file-name-directory (expand-file-name (or main "x") root))))
    (when (and (stringp out) (not (member out '("" "." "./"))))
      (let ((r (emacs-collab-build--rel root root (expand-file-name out dir))))
        (and r (not (member r '("" "."))) (file-name-as-directory r))))))

(defun emacs-collab-build-output-p (conn path &optional main)
  "Non-nil if PATH (relative to CONN's root; trailing slash for a directory) is build output.
MAIN is the main .tex file (relative, or absolute), a function of CONN
returning it, or nil if not known."
  (let* ((root (file-name-as-directory (expand-file-name (emacs-collab-conn-root conn))))
         (main (if (functionp main) (funcall main conn) main))
         (main (and (stringp main)
                    (if (file-name-absolute-p main)
                        (emacs-collab-build--rel root root main)
                      main)))
         (st (emacs-collab-build--state root))
         (dirp (string-suffix-p "/" path))
         (name (file-name-nondirectory (directory-file-name path)))
         (dirs (append (plist-get st :dirs)
                       (when-let* ((d (emacs-collab-build--tex-output-dir root main))) (list d)))))
    (or (and (not dirp) (string-match-p "\\.\\(?:fls\\|fdb_latexmk\\)\\'" name))
        (and (not dirp) (gethash path (plist-get st :outputs)))
        (cl-some (lambda (d) (string-prefix-p d path)) dirs)
        ;; Before any build: what is named after the main file.
        (when main
          (let* ((base (file-name-base main))
                 (mdir (or (file-name-directory main) ""))
                 (sub (or (file-name-directory (directory-file-name path)) "")))
            (and (or (equal sub mdir)
                     (cl-some (lambda (d) (equal (file-name-as-directory (concat d mdir)) sub)) dirs)
                     (cl-some (lambda (d) (equal d (file-name-as-directory sub))) dirs))
                 (if dirp
                     (equal name (concat "_minted-" base))
                   (cl-some (lambda (e) (equal name (concat base "." e)))
                            emacs-collab-build--extensions))))))))

(provide 'emacs-collab-build)
;;; emacs-collab-build.el ends here
