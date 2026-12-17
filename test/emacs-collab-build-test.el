;;; emacs-collab-build-test.el --- latexmk build output detection  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'emacs-collab)
(require 'emacs-collab-build)
(require 'emacs-collab-sync-test)

(defvar TeX-output-dir)

(defmacro emacs-collab-build-test--with-root (&rest body)
  "Run BODY with `dir' a fresh directory and `conn' a bare connection on it."
  `(let* ((dir (file-name-as-directory (make-temp-file "emacs-collab-build-" t)))
          (conn (emacs-collab--make-conn :root dir))
          (emacs-collab-build-cache-ttl 0)
          (emacs-collab-build--cache (make-hash-table :test 'equal)))
     (unwind-protect (progn ,@body) (delete-directory dir t))))

(defun emacs-collab-build-test--out (conn path &optional main)
  (and (emacs-collab-build-output-p conn path main) t))

(ert-deftest emacs-collab-build-test-fallback-before-first-build ()
  (emacs-collab-build-test--with-root
   (dolist (p '("main.pdf" "main.aux" "main.log" "main.synctex.gz" "main.run.xml"
                "main.fls" "main.fdb_latexmk" "main.xdv" "_minted-main/"))
     (should (emacs-collab-build-test--out conn p "main.tex")))
   ;; a figure and other files are uploaded
   (dolist (p '("plot.pdf" "images/a.png" "main.tex" "main.bbl" "refs.bib" "other.aux"
                "sub/main.pdf" "_minted-other/"))
     (should-not (emacs-collab-build-test--out conn p "main.tex")))
   ;; main in a subdirectory
   (should (emacs-collab-build-test--out conn "doc/paper.pdf" "doc/paper.tex"))
   (should-not (emacs-collab-build-test--out conn "paper.pdf" "doc/paper.tex"))
   ;; an absolute main file is relative to the root
   (should (emacs-collab-build-test--out conn "main.pdf" (expand-file-name "main.tex" dir)))
   ;; no main known: nothing but the .fls/.fdb_latexmk files
   (should-not (emacs-collab-build-test--out conn "main.pdf"))
   (should (emacs-collab-build-test--out conn "x.fls"))))

(ert-deftest emacs-collab-build-test-fls-rule ()
  (emacs-collab-build-test--with-root
   (emacs-collab-sync-test--write
    dir "main.fls"
    (concat "PWD " dir "\nINPUT /usr/share/texlive/article.cls\nINPUT main.tex\n"
            "OUTPUT main.log\nINPUT plot.pdf\nOUTPUT main.aux\nOUTPUT main.pdf\n"
            "OUTPUT ./gen/fig1.pdf\nOUTPUT " dir "abs.out\nOUTPUT /tmp/elsewhere/x.pdf\n"
            "OUTPUT sub/../tikz-ext.pdf\n"))
   (dolist (p '("main.pdf" "gen/fig1.pdf" "abs.out" "tikz-ext.pdf" "main.fls" "main.log"))
     (should (emacs-collab-build-test--out conn p)))
   ;; INPUT files, and files nobody wrote, are not build output
   (dolist (p '("plot.pdf" "main.tex" "images/b.png" "elsewhere/x.pdf" "x.pdf"))
     (should-not (emacs-collab-build-test--out conn p)))
   ;; the same with the main file known, still: plot.pdf is a figure
   (should-not (emacs-collab-build-test--out conn "plot.pdf" "main.tex"))))

(ert-deftest emacs-collab-build-test-fls-other-mount-and-subdir ()
  (emacs-collab-build-test--with-root
   (emacs-collab-sync-test--write
    dir "paper/out/p.fls"
    "PWD /somewhere/else/project\nOUTPUT out/p.pdf\nOUTPUT paper/out/p.aux\n")
   ;; the PWD is not in the mirror: it is taken to be the mirror root
   (should (emacs-collab-build-test--out conn "out/p.pdf"))
   (should (emacs-collab-build-test--out conn "paper/out/p.aux"))
   (should-not (emacs-collab-build-test--out conn "paper/p.pdf"))))

(ert-deftest emacs-collab-build-test-fls-reread-on-change ()
  (emacs-collab-build-test--with-root
   (emacs-collab-sync-test--write dir "main.fls" (concat "PWD " dir "\nOUTPUT a.pdf\n"))
   (should (emacs-collab-build-test--out conn "a.pdf"))
   (should-not (emacs-collab-build-test--out conn "b.pdf"))
   (emacs-collab-sync-test--write dir "main.fls" (concat "PWD " dir "\nOUTPUT a.pdf\nOUTPUT b.pdf\n"))
   (set-file-times (expand-file-name "main.fls" dir) (time-add nil 5))
   (should (emacs-collab-build-test--out conn "b.pdf"))
   ;; a new .fls elsewhere counts, a deleted one stops counting
   (emacs-collab-sync-test--write dir "sub/x.fls" (concat "PWD " dir "\nOUTPUT c.pdf\n"))
   (should (emacs-collab-build-test--out conn "c.pdf"))
   (delete-file (expand-file-name "sub/x.fls" dir))
   (should-not (emacs-collab-build-test--out conn "c.pdf"))))

(ert-deftest emacs-collab-build-test-fdb-latexmk ()
  (emacs-collab-build-test--with-root
   (emacs-collab-sync-test--write
    dir "main.fdb_latexmk"
    (concat "# Fdb version 4\n"
            "[\"pdflatex\"] 1700000000 \"main.tex\" \"main.pdf\" \"main\" 1700000001 0\n"
            "  \"main.tex\" 1700000000 1234 \"abc\" \"\"\n"
            "  \"gen.aux\" 1700000001 5 \"def\" \"pdflatex\"\n"
            "  (generated)\n"
            "  \"main.log\"\n"
            "  \"made.pdf\"\n"))
   (dolist (p '("made.pdf" "main.log" "gen.aux" "main.fdb_latexmk"))
     (should (emacs-collab-build-test--out conn p)))
   (should-not (emacs-collab-build-test--out conn "main.tex"))
   (should-not (emacs-collab-build-test--out conn "plot.pdf"))))

(ert-deftest emacs-collab-build-test-output-directories ()
  (emacs-collab-build-test--with-root
   (emacs-collab-sync-test--write dir "latexmkrc" "$out_dir = 'build';\n$aux_dir = \"aux/\";\n")
   (should (emacs-collab-build-test--out conn "build/main.pdf"))
   (should (emacs-collab-build-test--out conn "build/"))
   (should (emacs-collab-build-test--out conn "aux/main.aux"))
   (should-not (emacs-collab-build-test--out conn "builds/x.pdf"))
   (should-not (emacs-collab-build-test--out conn "plot.pdf")))
  (emacs-collab-build-test--with-root
   ;; AUCTeX's TeX-output-dir
   (let ((TeX-output-dir "tmp-out"))
     (should (emacs-collab-build-test--out conn "tmp-out/x.pdf" "main.tex"))
     (should-not (emacs-collab-build-test--out conn "plot.pdf" "main.tex")))
   ;; "." as the output dir must not ignore everything
   (emacs-collab-sync-test--write dir ".latexmkrc" "$out_dir = '.';\n")
   (should-not (emacs-collab-build-test--out conn "plot.pdf"))))

(ert-deftest emacs-collab-build-test-sync-uploads-figure-not-build-output ()
  (emacs-collab-sync-test--session (conn dir)
    (emacs-collab-sync-test--write dir "main.fls"
                                   (concat "PWD " dir "\nOUTPUT out/gen.pdf\nOUTPUT main.pdf\n"))
    (setf (emacs-collab-conn-sync-ignore conn)
          (lambda (c p) (emacs-collab-build-output-p c p "main.tex")))
    (let ((emacs-collab-build-cache-ttl 0))
      (emacs-collab-sync-test--write dir "plot.pdf" "%PDF-fake\0\1\2" t)
      (emacs-collab-sync-test--write dir "main.pdf" "%PDF-built\0\1\2" t)
      (emacs-collab-sync-test--write dir "out/gen.pdf" "%PDF-gen\0\1\2" t)
      (emacs-collab-sync-test--write dir "main.aux" "aux\n")
      (emacs-collab-test--wait (lambda () (gethash "plot.pdf" (emacs-collab-conn-sync-known conn))))
      (emacs-collab-sync-test--idle)
      (should (equal (sort (mapcar (lambda (m) (plist-get m :path)) emacs-collab-sync-test--sent)
                           #'string<)
                     '("plot.pdf"))))))

(provide 'emacs-collab-build-test)
;;; emacs-collab-build-test.el ends here
