# Contract: scripts/ci/detect-images.sh

## Environment (executed mode)

| Variable | Meaning |
|---|---|
| `EVENT` | `pull_request`, `push` or `workflow_dispatch` (the workflow passes `github.event_name`) |
| `BASE` | base commit: PR base SHA, or the push's `before`; empty for dispatch. Must match `^[0-9a-f]{40}$` or be empty. |
| `INPUT_IMAGE` | dispatch input; empty selects all |
| `GITHUB_OUTPUT` | file that receives the outputs |

The workflow fetches `BASE` (`git fetch --no-tags --depth=1 origin "$BASE"`) in a step before the script and passes `FETCH_OK=1` or `0`. The script runs `git diff --name-only --no-renames "$BASE" HEAD` only when `FETCH_OK=1` and `BASE` is not 40 zeros.

## Outputs

`images=<compact JSON array of names>` and `count=<integer>`, appended to `$GITHUB_OUTPUT`, and the same two lines on stdout.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | selection printed (possibly empty) |
| 1 | invalid folder name with a Dockerfile, invalid or unknown dispatch input, or a failed `git diff` |
| 2 | bad environment (unknown `EVENT`, malformed `BASE`) |

## Functions (sourced mode, used by tests)

| Function | Behaviour |
|---|---|
| `valid_name NAME` | true when NAME matches `^[a-z0-9][a-z0-9_-]{1,62}$` |
| `has_dockerfile NAME` | true when `docker-images/NAME/Dockerfile` is a file (tests redefine it) |
| `base_mode EVENT BASE FETCH_OK` | prints `all`, `diff` or `dispatch` |
| `select_images MODE INPUT` | reads changed paths on stdin (and lists folders itself in `all` mode); prints one name per line, sorted, unique; returns 1 on an invalid name |
| `to_json` | reads names on stdin, prints the JSON array |

Sourcing the file defines the functions and runs nothing.
