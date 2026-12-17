# emacs-collab protocol, version 0

emacs-collab is the only protocol Emacs speaks for real-time collaborative
editing. Each collaboration service (a Yjs server, Overleaf, TeXlyre, …) has a
**bridge**: a local program that Emacs starts as a subprocess, speaking this
protocol on stdin/stdout and the service's own protocol on the network.

This document is the contract. A bridge may be written in any language. The
conformance suite (`conformance/`) checks a bridge against it, and
`bridge-ref/loopback.py` is a minimal reference implementation.

## 1. Transport

- Emacs starts the bridge (`argv` comes from the workspace config). It talks
  over the bridge's **stdin and stdout**. **stderr** is free-form logging, which
  Emacs shows in a log buffer and never parses.
- Every message is one JSON object, UTF-8, on one line, ending in `\n`. JSON
  string escaping keeps a message's newlines inside strings.
- Each message has a `"t"` field naming its type. Unknown types must be
  ignored by both sides. Unknown fields must be ignored too.
- Message types starting with `x-` are extensions (section 8).
- The bridge exits when stdin is closed.

## 2. Positions and text

- A document is a sequence of **Unicode scalar values** (code points). This is
  what an Emacs buffer holds; one character is one position.
- Every position and length on the wire counts code points, 0-based. Whatever
  the service uses (UTF-16 units for Overleaf and Yjs, UTF-8 bytes elsewhere),
  the bridge converts.
- Line endings are `\n`. The bridge normalises `\r\n` from services.
- Paths are project-relative, use `/` as the separator, and never begin with `/`
  or contain `..`.

## 3. Edits: text operations

An edit is an **operation** over the whole document, in the ot.js
`TextOperation` form. It is a JSON array of components:

- a positive integer `n`: **retain** `n` characters;
- a string `s`: **insert** `s`;
- a negative integer `-n`: **delete** `n` characters.

The components' retains and deletes must cover the document exactly: their
total is the document's length before the edit (its *base length*). Two
adjacent components never have the same kind, and none is `0` or `""`. Where an
insert and a delete are adjacent, the **insert comes first** (canonical form, as
in ot.js). Example: on `"hello"`, `[1, "a", -2, 2]` keeps `h`, inserts `a`,
deletes `el` and keeps `lo`, giving `"halo"`.

Both sides implement:

- `apply(doc, op)`;
- `compose(a, b)` (optional). **Never compose pending edits** for the sync in
  section 4. Each sent edit stays a separate pending entry: ot.js `transform` is
  not associative with `compose` when inserts tie, so composing could resolve a
  tie differently on the two sides.
- `transform(a, b)`, which returns `(a', b')` such that
  `apply(apply(d, a), b') == apply(apply(d, b), a')`. **Ties:** when `a` and `b`
  insert at the same position, `a`'s insert comes first.

The reference implementations are `bridge-ref/ot.py` and `emacs-collab-ot.el`.

## 4. Two-party synchronisation

Emacs and the bridge are the only two parties on this connection; the bridge
alone deals with the service's other clients. Each document (`path`) has
independent state on each side:

- `sent`: how many edits this side has sent for the document;
- `seen`: how many of the other side's edits it has applied;
- `pending`: its own sent edits the other side hasn't yet confirmed, in order,
  each with its sequence number.

**Sending an edit** made locally: increment `sent`, then send
`{"t":"edit","path":P,"seq":sent,"seen":seen,"op":OP}`, and append `(seq, OP)`
to `pending`. The bridge sends `"t":"remote"` messages, with the same fields,
for edits that came from the service.

**Receiving** `{seq, seen: s, op}` from the other side:

1. Drop every `pending` entry whose sequence number is `<= s`. The other side
   had already applied those when it made this edit.
2. For each remaining `pending` entry `p`, in order:
   `(op, p.op) = transform(op, p.op)` with the **bridge's edit as the first
   argument**, so that ties resolve the same way on both sides. On the Emacs
   side, the incoming `op` is the bridge's edit; on the bridge side, `p.op` is
   the bridge's own, so there it is `(p.op, op) = transform(p.op, op)`.
3. Apply `op` locally and set `seen = seq`.

**Acknowledging.** Without a reply, a side's `pending` would only shrink when
the other side edits too. So either side may send `{"t":"ack","path":P,"seen":seen}`
at any time; the receiver drops its `pending` entries numbered `<= seen`,
exactly as in step 1. Each side SHOULD acknowledge the other's edits within
about a second of applying them, when it has sent nothing for that document
since. It can batch: one `ack` covers everything up to `seen`.

`seq` values from one side are consecutive (1, 2, 3, …) per document and arrive
in order, since stdio is an ordered stream. A gap or a base-length mismatch is a
protocol error:
- the receiver answers `error {code:"desync", path}`;
- the bridge then ignores that document's edits until the next `attach`, so
  edits already in flight don't cause a loop of errors;
- **Emacs resynchronises** by sending `attach` for the path. Emacs does the
  same when it detects a desync itself.

## 5. Messages

### Emacs → bridge

| Message | Meaning |
|---|---|
| `hello {client, version:0}` | First message. |
| `open {params, credentials?}` | Open a project. `params` is bridge-specific (server URL, project id, room, …). `credentials` comes from Emacs's auth-source; the bridge must not read secrets from disk on its own. |
| `attach {path}` | Emacs has opened `path` and wants to edit it. This (re)starts that document's sync state. Until the `doc` reply arrives, Emacs keeps the buffer read-only, so no edit is made that the reset would have to discard. |
| `detach {path}` | Emacs closed the buffer. |
| `edit {path, seq, seen, op}` | A local edit (section 4). |
| `ack {path, seen}` | Acknowledges the bridge's edits up to `seen` (section 4). |
| `cursor {path, pos, mark?}` | Emacs's point (and mark, if the region is active), sent debounced. |
| `file {op:"create"\|"rename"\|"delete"\|"change"\|"restore", path, to?, text?, b64?, base?}` | Change the file tree, upload file content, or ask for the service's copy of a file (section 6.1). |
| `chat {text}` | A chat message, when the bridge has the `chat` capability. |
| `close {}` | Leave the project; the bridge should then exit. |

### Bridge → Emacs

| Message | Meaning |
|---|---|
| `hello {bridge, service?, version:0, capabilities:[…]}` | Reply to `hello`. `service` is an optional human name of the service ("Overleaf"), used in prompts such as the deletion question; without it Emacs uses `bridge`. Capabilities: `"cursors"`, `"chat"`, `"files"` (tree edits), `"preview"`, `"binary"` (mirrors binary files), `"upload"` (accepts file bytes, section 6.1). |
| `ready {project:{name, root, main?, files:[…]}, self:{id, name, color}}` | The project is open. `root` is an absolute local directory: the **mirror**, holding every file of the project (section 6). `files` lists the project-relative paths. |
| `doc {path, text, seen}` | Reply to `attach`: the full current text. In v0 `seen` is always `0`. Both sides reset this document's state (`sent` = 0, `seen` = 0, `pending` empty): Emacs after replacing its buffer's text when it differs, the bridge when it sends `doc`. |
| `remote {path, seq, seen, op}` | An edit from the service (section 4). |
| `ack {path, seen}` | Acknowledges Emacs's edits up to `seen` (section 4). |
| `peer {id, name, color, path?, pos?, mark?}` | Another participant appeared, or moved. |
| `peer_left {id}` | That participant left. |
| `file_event {op:"create"\|"rename"\|"delete"\|"change", path, to?, sha1?, merged?, held?}` | The tree changed on the service. For unattached files the bridge has already updated the mirror, unless `held` (section 6.1). |
| `chat {from, from_id?, text, ts}` | A chat message. `from` is the sender's display name (a string), `ts` Unix seconds. |
| `status {state:"connecting"\|"connected"\|"offline"\|"resyncing", detail?}` | Connection state, for the mode line. |
| `preview {url}` | A URL showing the rendered project, when the bridge has the `preview` capability. |
| `need_auth {fields:[…], reason?}` | Credentials are missing or were rejected. Emacs asks auth-source or the user and sends `open` again. |
| `error {code, message, path?, fatal?}` | A failure. When `fatal` is true, the bridge exits after sending it. |

## 6. The mirror

- `ready.root` is a local directory with every file of the project. Emacs
  visits files there, so ordinary tools (compilers, LSP, grep) see real files.
- The bridge keeps **unattached** files up to date on disk, writing atomically
  (temporary file, then rename).
- For an **attached** file the buffer is authoritative. The bridge does not
  write it while it is attached; Emacs saves the buffer as usual.
- Binary files, such as images, are written by the bridge only if it has the
  `binary` capability.

### 6.1 Uploading files

Files that appear or change in the mirror outside an attached buffer (a pasted
image, a file saved from a new buffer, a script's output) are sent to the
service by Emacs. This needs the `files` capability; bytes that are not text
also need `upload`.

- `{"t":"file","op":"create","path":P,"text":S}` creates P (or, if the service
  already has P, changes it) from the text S.
- `{"t":"file","op":"create","path":P,"b64":B}` does the same for bytes: B is
  the standard base64 (RFC 4648, with padding) of the file's content. Needs
  `upload`.
- `{"t":"file","op":"change","path":P,"text":S}` or `...,"b64":B}` is the new
  content of a file that is **not attached** and changed on disk in the mirror.
  The bridge pushes it to the service: text as an edit (a diff), binary as a
  re-upload. `create` of an existing path means the same as `change`.
- Each message has exactly one of `text` and `b64` (a plain `create` with
  neither makes an empty file). Emacs sends `text` only for valid UTF-8 without
  NUL bytes and of at most 1 MiB, with `\n` line endings; everything else as `b64`.
- The bridge answers `file_event {op:"create"|"change", path}` once the service
  has the file, or `error {code:"file_failed", path}` (also for malformed
  `b64`, or both/neither of the fields where one is required).
- Emacs has already written the file in the mirror, and the bridge does **not**
  rewrite it for these messages. Files that change on the service are still
  written by the bridge for unattached paths, with `file_event {op:"change"}`.
#### Base, merge and conflicts

Emacs keeps, for each unattached file, the **base**: the SHA-1 (lower-case
hex) of the content both sides last agreed on. It is what the service had
after the last `file_event` with a `sha1` for that path (the mirror's content
at `ready` for files not yet mentioned). SHA-1 is taken of the bytes the
service stores: for text, the UTF-8 of the text with `\n` line ends; for
`b64`, the decoded bytes. Changes and deletions carry the base, so the bridge
can tell whether the service changed the file since:

- `{"t":"file","op":"change","path":P,"text":S,"base":H}` (or `b64`), and
  `{"t":"file","op":"delete","path":P,"base":H}`. `create` may carry `base`
  too; absent means the file is new, and a `change` without `base` replaces
  the service's content (last writer wins). A `base` the bridge does not know
  is treated as absent.
- Every `file_event` of op `create` or `change` carries `sha1`, the hex SHA-1
  of the file as the service now has it. Emacs sets its base to it exactly.
- **Text change, service changed since the base:** the bridge merges by OT: it
  rebases the difference between the base text and S over the service's
  changes since the base. The merge is the new service content. The answer is
  `file_event {op:"change", path, sha1, merged}`. `merged:true` means the mirror
  file now holds the merge, which differs from S (the bridge wrote it,
  atomically); otherwise (`merged` false or absent) the mirror is as Emacs left
  it. On `merged`, Emacs sets the base to `sha1` and reverts an unattached,
  unmodified buffer visiting the file; a modified buffer is kept, and its next
  save sends its text again.
- **Binary change (`b64`, or a file that is not text), service changed since
  the base:** `error {code:"conflict", path}`; nothing is stored. Emacs renames
  its file to `NAME.conflict.EXT` (`NAME.conflict` without an extension;
  `NAME.conflict-2.EXT` if that exists), tells the user, and never syncs
  `*.conflict.*` or `*.conflict`. The bridge, seeing P gone from the mirror,
  writes the service's version back and sends `file_event {op:"create", path,
  sha1}`.
- **Delete with a stale base:** `error {code:"conflict", path}`, the file is not
  deleted; the bridge writes the service's file back into the mirror if it is
  missing and sends `file_event {op:"create", path, sha1}`. Emacs says "kept P:
  changed on the service since".
- **`held`:** a `file_event` of op `change` or `delete` with `held:true` means
  the bridge did **not** write or delete the mirror file because it differs
  from the bridge's copy of the previous service content (an unsent local
  edit). For `change`, `sha1` is the new service content; Emacs sends its text
  as a `change` with its (old) base, which merges. For `delete` (the service
  deleted a file Emacs changed), Emacs re-creates the file on the service with
  `create` without `base` and tells the user. The bridge must not report
  `held` for a file with a pending `file change` that it has not yet processed.
- **Replace:** a service that replaces a file by removing and re-adding it
  (Overleaf does, for every upload over an existing name) must not report it as
  a `delete`: that would make Emacs send its own version over the service's.
  The bridge waits a moment after a removal for the same path to come back
  and then treats the pair as a change of the file (written, or `held:true`,
  by the rules above). Only a removal that stays final is a `delete`.
- **Attach right after create:** `attach` for a document the bridge has just
  created or been told of may arrive before the bridge has loaded it; the
  bridge answers it once the document is ready rather than with
  `attach_failed`. If `attach_failed` does come, Emacs unlocks the buffer,
  leaves collaboration mode for it and tries once more after a second.
- **`restore`:** `{"t":"file","op":"restore","path":P}` asks for the service's
  current copy of P. The bridge writes it into the mirror (it was deleted
  locally and kept on the service) and sends `file_event {op:"create", path,
  sha1}`, or an `error` for P (for example `file_failed`) if it cannot. Emacs
  treats an error, or no answer within a few seconds, as "this bridge cannot
  restore".

#### Deletions

Emacs sends `file delete` for a file removed from the mirror only when
all of these hold, and after asking the user once for the whole batch:

- the service has the file (it came from the service, or was synced to it);
- Emacs saw the file on disk at an earlier scan while connected, so a file that
  is absent at the first scan after `ready` (never downloaded, or deleted while
  Emacs was away) is never deleted;
- the path is not ignored, not an attached buffer, and not a path the bridge
  failed to write.

It carries `base`. The bridge removes the mirror file if it is still there (it
usually is not) and answers `file_event {op:"delete"}`. If the user declines,
the file stays deleted locally and is not asked about again until it reappears;
`emacs-collab-restore-file` brings it back with `file restore`.
Renames and deletions Emacs does by command (`emacs-collab-rename-file`,
`emacs-collab-delete-file`) are sent at once, with the same fields.

#### Which files are synced

Dotfiles and dot-directories, `.git`, Emacs lock/backup/auto-save files and
conflict copies are never synced. Symbolic links are followed: the target's
content is what is sent, and Emacs never writes through a link. Workspaces add
their own rules (a LaTeX workspace ignores what latexmk built, see its `.fls`
file).

## 7. Errors and reconnection

- When the service connection drops, the bridge reports `status
  {state:"offline"}`. Emacs keeps editing; its edits are sent as usual and the
  bridge queues them.
- On reconnect, the bridge brings each attached document up to date with the
  service and reports `resyncing`, then `connected`. It sends any missed
  service edits to Emacs as ordinary `remote` messages.
- If it cannot reconcile a document, it sends that document's `doc` again,
  after sending `error {code:"resync", path}`.
- Emacs must never lose an edit without telling the user.

## 8. Extensions

Types starting with `x-` are reserved for extensions. Unknown ones are ignored.

`x-test-*` messages are reserved for conformance testing; a bridge accepts them
only when started with `--test`:

- `x-test-remote {path, op}` (Emacs → bridge): make `op` arrive as if from the
  service, based on the bridge's current text of `path`.
  - If `path` is attached, the bridge forwards it to Emacs as an ordinary `remote`.
  - Otherwise it updates the mirror file and sends `file_event {op:"change", sha1}`.
- `x-test-text {path}` (Emacs → bridge), answered by `x-test-text {path, text}`:
  the bridge's current text of `path`.
- `x-test-remote-file {path, text?, b64?, op?}` (Emacs → bridge): a change (or,
  with `op:"delete"`, a deletion; with `op:"replace"`, the service removing and
  re-adding the file, as an upload over an existing name does) of the
  **unattached** file `path` on the
  service; `text` or `b64` is the new content. The bridge keeps a history of
  contents by SHA-1, for merging. If the mirror file still has what the service
  had, the bridge writes it (or removes it) and sends `file_event` with `sha1`;
  otherwise the mirror file has unsent local edits, the bridge leaves it alone
  and sends the `file_event` with `held:true`.
- `x-test-pending {path}` (Emacs → bridge), answered by
  `x-test-pending {path, count}`: how many of the bridge's sent edits for `path`
  are still in its `pending` list (0 for an unattached path).
- `x-test-peer {id, name, color, path?, pos?}` (Emacs → bridge): make a peer
  appear, as a `peer` message.
