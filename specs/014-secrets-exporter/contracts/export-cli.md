# Contract: `export-secrets`

```
rust-ci-runner export-secrets --entry N [--folder PATH] [--dry-run] --work DIR
```

- Strict like `ci`: no unknown flag, no repeat, no value starting with `--`, no stray word. `--entry` is digits, no leading zero, 1 to 100. `--folder` is `.` (default) or passes `folder_name_ok`. `--work` is an existing directory equal to its canonical path (the workflow passes `/tmp`). No `--repo`, no overwrite flag: every run upserts.
- stdin: one JSON object of string values keyed `EXPORT_01`..`EXPORT_50`, at most 1 MiB, read after the list is known. A repeated key, a non-string value or anything else is `export secrets unreadable`.
- Environment, read once through the `env` closure; both tokens are removed from the process first: `BWS_ACCESS_TOKEN` (read), `BWS_ACCESS_TOKEN_EXPORT` (write), `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_DOCKER` (both `valid_project` when used), `FACTORY_CI_BWS_SERVER_URL` (optional, allowlisted hosts), `GITHUB_REPOSITORY_OWNER`.
- Exit: 0 when failed is 0; 1 otherwise and for every fault.
- Limits: 30 s per `bws` call. No retry of a write, no runner deadline (the workflow's `timeout-minutes: 10` is the limit). A rerun is safe.

## Target project

`FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` when the resolved entry has `allow_docker`. A missing or invalid id for the chosen one gives `export project unusable` before any write.

## `[export]` in `.factory-ci.toml`

```toml
[export]
EXPORT_01 = "NAME_ONE"
EXPORT_02 = "NAME_TWO"
```

Limits: the parser accepts up to 50 slots (`EXPORT_01`..`EXPORT_50`). The watch entry's `secrets` holds at most 20 names (`watch.rs` MAX_LIST) and every mapped name must be listed, so a real run exports at most 20 names. Keys: `EXPORT_01`..`EXPORT_50` only. Values pass `valid_secret_name` and `^[A-Z_][A-Z0-9_]{0,127}$`, no two equal. Every name must also appear in the resolved entry's `secrets`. Anything else refuses the whole list (`export list refused`); `slot NN: not allowed` marks a name the entry does not list.

## Value rule

Empty or missing is `skipped` (`empty`). Then NUL is `refused`; over 25,000 characters or 32,768 bytes is `too long`; a non-blank line under 8 characters (trimmed) is `too short`; otherwise `store::usable_secret(v)` must be true, else `refused`. `value_problem` calls the same `usable_secret` (`pub(crate)`), so exporter and reader cannot drift.

## Output

Stdout:

- `[export] entry N`
- `[export] slot NN: empty|ambiguous|too short|too long|refused|bad name|repeated name|not allowed|write failed`
- `[export] created N, updated M, unchanged U, skipped S, failed K`
- `[export] dry run: would create N, would update M, unchanged U, skipped S, failed K`

`NN` is a two-digit slot, the numbers are digits, and the five sum to the mapped slots.

Stderr (faults from `FAULTS`): `[runner] bad arguments`, `repository not in the watch list`, `watch list unusable`, `secret store unreachable`, `secret store rejected the access token`, `repository identity check failed`, `clone failed`, `no .factory-ci.toml`, `no export table`, `export list is empty`, `export list refused`, `export project unusable`, `export secrets unreadable`, `internal error`.

No line holds a Bitwarden name, value, repo, folder or project id. A file read error maps to a fixed fault.

## `bws` calls (store.rs only)

Child: `env_clear`, then `PATH`, `HOME`, the token of that call (one only), `BWS_SERVER_URL` when valid. 30 s cap, stdout and stderr captured and dropped.

| Call | Token (`BWS_ACCESS_TOKEN` in the child) | Project | argv |
| --- | --- | --- | --- |
| watch list and `FACTORY_CI_TOKEN` read (existing) | read token | `FACTORY_CI_BWS_PROJECT` | `secret list PROJECT -o json` |
| target list | write token | target project | `secret list PROJECT -o json` |
| create | write token | target project | `secret create -o none -- KEY VALUE PROJECT` |
| edit | write token | (id from the list) | `secret edit --value=VALUE -o none -- ID` |

The write account needs "Can read, write" on the target project(s); the read account needs nothing new. A dry run uses the write token to list (it compares values). The shapes come from reading the `bws` source; stub tests pin them; the owner's throwaway write confirms them. No `secret delete` anywhere. `secret edit` keeps the old key, note and one project link.
