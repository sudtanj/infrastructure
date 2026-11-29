# Contract: `export-secrets`

```
rust-ci-runner export-secrets (--entry N | --repo OWNER/NAME) [--folder PATH] [--dry-run] --work DIR
```

- Strict like `ci`: no unknown flag, no repeat, no value starting with `--`, no stray word. `--entry` is digits, no leading zero, 1 to 100. `--repo` passes the Source pattern. `--folder` is `.` (default) or passes `folder_name_ok`. `--work` is an existing directory equal to its canonical path (the workflow passes `/tmp`). There is no overwrite flag: every run upserts.
- stdin: one JSON object of string values keyed `EXPORT_01`..`EXPORT_50`, at most 1 MiB, read after the list is known. A repeated key, a non-string value or anything else is `export secrets unreadable`.
- Environment, read once through the `env` closure; both tokens are removed from the process first: `BWS_ACCESS_TOKEN` (read), `BWS_ACCESS_TOKEN_EXPORT` (write), `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT` (`valid_project`), `FACTORY_CI_EXPORT_SLOTS` (allowance, grammar below), `FACTORY_CI_BWS_SERVER_URL` (optional, allowlisted hosts), `GITHUB_REPOSITORY_OWNER`.
- Exit: 0 when failed is 0; 1 otherwise and for every fault.
- Limits: one deadline of 8 minutes from start (`Instant`); one retry per `bws` call after a 2 s pause; stop after 3 consecutive transient write failures; stop on a rejected token. A stop makes every slot not yet written count failed and the count line still prints.

## `[export]` in `.factory-ci.toml`

```toml
[export]
EXPORT_01 = "NAME_ONE"
EXPORT_02 = "NAME_TWO"
```

Keys `EXPORT_01`..`EXPORT_50` only. Values pass `valid_secret_name` and `^[A-Z_][A-Z0-9_]{0,127}$`, no two equal. Anything else refuses the whole list.

## `FACTORY_CI_EXPORT_SLOTS`

`ENTRY:SLOTS(;ENTRY:SLOTS)*`, `ENTRY` 1 to 100, `SLOTS` a comma list of `NN` or `NN-NN` (01 to 50, low to high). Example `3:01-10;5:11-12`. The mapped slots of the resolved entry must all be inside its group. The rule is checked after the file is parsed and before stdin is read. Missing, empty or malformed: `export allowlist unusable`. No group for the entry, or a slot outside: `export list refused` plus `[export] slot NN: not allowed` per slot.

## Value rule

Order: empty or missing key is `skipped` (`empty`). Then NUL is `refused`; over 25,000 characters or 32,768 bytes is `too long`; a non-blank line under 8 characters (trimmed) is `too short`; otherwise `store::usable_secret(v)` must be true, else `refused`. `value_problem` calls the same `usable_secret` (made `pub(crate)`), so the exporter and the reader cannot drift.

## Output

Stdout (events):

- `[export] entry N` (only when `--entry` was used)
- `[export] slot NN: empty|ambiguous|too short|too long|refused|bad name|repeated name|not allowed|write failed`
- `[export] created N, updated M, unchanged U, skipped S, failed K` (real run)
- `[export] dry run: would create N, would update M, unchanged U, skipped S, failed K`

`NN` is a two-digit slot. N, M, U, S, K are digits. The five numbers sum to the mapped slots.

Stderr (faults, from `FAULTS`): `[runner] bad arguments`, `repository not in the watch list`, `watch list unusable`, `secret store unreachable`, `secret store rejected the access token`, `repository identity check failed`, `clone failed`, `no .factory-ci.toml`, `no export table`, `export list is empty`, `export list refused`, `export allowlist unusable`, `export secrets unreadable`, `internal error`.

No line holds a Bitwarden name, value, repo, folder or project id. A file read error maps to a fixed fault; the OS text never passes on.

## `bws` calls (store.rs only)

Child: `env_clear`, then `PATH`, `HOME`, the token of that call (one only), `BWS_SERVER_URL` when valid. 30 s cap. stdout and stderr captured and dropped. Retry once after 2 s on a transient failure; never on 400, 401, 403.

| Call | Token (`BWS_ACCESS_TOKEN` in the child) | Project | argv |
| --- | --- | --- | --- |
| watch-list list, `FACTORY_CI_TOKEN` read (existing) | read token (`BWS_ACCESS_TOKEN`) | `FACTORY_CI_BWS_PROJECT` | `secret list PROJECT -o json` |
| target list (first list, pre-write list, fresh list before a create retry) | write token (`BWS_ACCESS_TOKEN_EXPORT`) | `FACTORY_CI_BWS_PROJECT_EXPORT` | `secret list PROJECT -o json` |
| create | write token | `FACTORY_CI_BWS_PROJECT_EXPORT` | `secret create -o none -- KEY VALUE PROJECT` |
| edit | write token | (id from the list) | `secret edit --value=VALUE -o none -- ID` |

Consequences: the read machine account needs no access to the target project; the write account needs "Can read, write" there (list needs read). A dry run proves the write token can read, not that it can write; the throwaway write of the quickstart proves that. A test shows the read call never carries the write token and the reverse.

The shapes come from reading the `bws` source. The stub tests pin them. The owner's throwaway write confirms them. No `secret delete` anywhere. `secret edit` keeps the old key, note and one project link; the exporter cannot see other links.
