# bridge-ref

Reference code for the emacs-collab protocol (`../PROTOCOL.md`). Python 3, standard library only.

- `ot.py`: ot.js-style text operations over code points (`apply`, `compose`, `transform`, `normalize`, `from_change`, `diff`, `merge3`, ...).
- `loopback.py`: a complete bridge whose "service" is a local directory. `open {params:{dir}}` makes that directory the mirror. It is single-user: edits only sync between Emacs and the bridge's in-memory text. Unattached files are written to disk atomically, attached files only on `detach`. It advertises `cursors`, `chat`, `files` and `upload`. For `file` create/change the directory is the service: an uploaded file is already in it (Emacs wrote it), so the bridge only answers `file_event` (with `sha1`), and writes the bytes only when the path does not exist yet or after a merge. It keeps the service's content and every version by SHA-1, so `file change/delete` with a `base` merge (text, `ot.merge3`), report `conflict` (binary, deletions), `restore`, and use `held`. `--test` adds `x-test-remote-file` to make the service change an unattached file. With `--test` it accepts the `x-test-*` messages.
- `test_ot.py`: unit and randomized property tests for `ot.py`.

## Run

    python3 bridge-ref/loopback.py            # speaks the protocol on stdin/stdout
    python3 bridge-ref/loopback.py --test     # also accepts x-test-*

Emacs would use argv `("python3" "/path/to/bridge-ref/loopback.py")` with open params `{"dir": "/some/dir"}`.

## Tests

    python3 -m unittest bridge-ref/test_ot.py
    python3 conformance/run.py --bridge "python3 bridge-ref/loopback.py"

The conformance runner plays the Emacs side against any bridge (it appends `--test`). `--params '{"dir":"{dir}"}'` sets the open params; `{dir}` expands to a temporary copy of `conformance/fixture/`. Use `--rounds N` to change the number of random concurrent rounds (default 50), `--only NAME` for one scenario, and `CONF_VERBOSE=1` to show the bridge's stderr.
