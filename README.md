# emacs-collab.el

Emacs client for the emacs-collab protocol (see `PROTOCOL.md`): a bridge
subprocess speaks the protocol on stdin/stdout and the collaboration
service's own protocol on the network; `emacs-collab.el` syncs the buffers,
`emacs-collab-layout.el` builds the project windows, and
`emacs-collab-ot.el` is the operational-transform core.

## Choosing the local mirror directory

Workspaces that mirror a remote project (`overleaf-workspace`,
`texlyre-workspace`, `noteworthy-workspace`) never hardcode where the copy
lives. They call

```elisp
(emacs-collab-read-mirror-dir SERVICE PROJECT-KEY &optional SUGGESTION FORCE)
```

and pass the result to the bridge as `mirror_dir`.

- A directory remembered for (SERVICE, PROJECT-KEY) is returned without a
  prompt (and created if it vanished), unless FORCE (the workspaces' `C-u`).
- Otherwise `read-directory-name` asks ("Local copy of PROJECT in: "),
  starting from the remembered directory, else SUGGESTION, else
  `emacs-collab-mirror-root`/SERVICE/PROJECT when that option is set, else
  `default-directory`. The directory is created.
- The choice is remembered in `emacs-collab-mirror-state-file` (default
  `emacs-collab-mirrors.eld` next to the layout state; written atomically).
  `M-x emacs-collab-forget-mirror` drops one.
- A `.emacs-collab` marker file in the mirror records service and project.
  A directory marked as a different project is refused with a `user-error`;
  a non-empty directory without a marker only draws a warning.

`emacs-collab-mirror-root` defaults to nil.

## Mirror sync

Files that appear or change in the mirror outside an attached buffer (a pasted image, a new file saved from a buffer, a script's output) are uploaded to the service, if the bridge has the `files` capability (`upload` as well for non-text files; see `PROTOCOL.md` section 6.1). `emacs-collab-sync` turns it off, `emacs-collab-sync-interval` sets the scan period (default 3 s), and a save under the mirror triggers a scan at once. A file saved from a new buffer is created on the service first and the buffer is attached when the service has it. Symbolic links are followed (the target's content is sent; nothing is written through a link).

Each file has a **base**, the content both sides last agreed on, and changes carry it. When the service changed a text file meanwhile, the bridge merges (three-way, by OT) and the merge replaces the mirror file (an unattached, unmodified buffer is reverted). A binary file changed on both sides is kept as `NAME.conflict.EXT` here and the service's version is written back; `*.conflict.*` is never synced.

A file deleted in the mirror is deleted on the service only after you confirm: once Emacs is idle it asks "Delete N file(s) on SERVICE? (y/n/v=view list)", once for the batch. Only files that were seen on disk while connected, and that the service has, are candidates, so nothing is asked after a reconnect for files that never arrived. Answer `n` and they stay deleted locally and are not asked about again; `M-x emacs-collab-restore-file` fetches one back from the service (needs a bridge that supports `file restore`). `emacs-collab-sync-delete` turns the question off. `emacs-collab-rename-file` and `emacs-collab-delete-file` rename or delete a file here and on the service at once. `emacs-collab-sync-file` (for other packages) uploads one file right away.

A workspace excludes paths (build output) per connection with `(setf (emacs-collab-conn-sync-ignore conn) FN)`, FN called as `(CONN PATH)` with a trailing slash for directories; `emacs-collab-sync-ignore-regexp` is a global extra. Dotfiles, `.git`, Emacs lock/backup/auto-save files and conflict copies are always skipped. `emacs-collab-build.el` provides `emacs-collab-build-output-p`, the rule for LaTeX: a path is build output if a `*.fls` file of the mirror lists it as `OUTPUT` (or an `.fdb_latexmk` as generated), plus latexmk's output directories and, before any build, the files named after the main file.
