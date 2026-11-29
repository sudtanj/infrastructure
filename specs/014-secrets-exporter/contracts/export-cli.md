# Contract: `export-secrets`

```
rust-ci-runner export-secrets (--entry N | --repo OWNER/NAME) [--folder PATH] [--dry-run] --work DIR
```

- Strict like `ci`: no unknown flag, no repeat, no value starting with `--`, no stray word. `--entry` is digits, no leading zero, 1 to 100. `--repo` passes the Source pattern. `--folder` is `.` (default) or passes `folder_name_ok`. `--work` is an existing directory equal to its canonical path (the workflow passes `/tmp`).
- stdin: one JSON object of string values (the Actions secrets of the Environment), at most 1 MiB, read after the list is known.
- Environment, read once through the `env` closure; both tokens are removed from the process first: `BWS_ACCESS_TOKEN` (read), `BWS_ACCESS_TOKEN_EXPORT` (write), `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT` (`valid_project`), `FACTORY_CI_BWS_SERVER_URL` (optional, allowlisted hosts), `GITHUB_REPOSITORY_OWNER`.
- Exit: 0 when failed is 0; 1 otherwise and for every fault.

## Output

Stdout (events):

- `[export] entry N`
- `[export] name P: no value|ambiguous|too short|too long|refused|repeated|write failed`
- `[export] created N, updated M, unchanged U, failed K` (real run)
- `[export] dry run: would create N, would update M, unchanged U, failed K`

Stderr (faults, from `FAULTS`): `[runner] bad arguments`, `repository not in the watch list`, `watch list unusable`, `secret store unreachable`, `secret store rejected the access token`, `repository identity check failed`, `clone failed`, `no .factory-ci.toml`, `no export table`, `export list is empty`, `export list refused`, `export secrets unreadable`, `internal error`.

No line holds a name, value, repo, folder or project id.

## `bws` calls (store.rs only)

Child: `env_clear`, then `PATH`, `HOME`, `BWS_ACCESS_TOKEN` (the write token for these calls), `BWS_SERVER_URL` when valid. 30 s cap. stdout and stderr captured and dropped.

| Call | argv |
| --- | --- |
| list | `secret list PROJECT -o json` (existing) |
| create | `secret create -o none -- KEY VALUE PROJECT` |
| edit | `secret edit --value=VALUE -o none -- ID` |

The shapes come from reading the source. The stub tests pin them. The owner's throwaway write confirms them. No `secret delete` anywhere.
