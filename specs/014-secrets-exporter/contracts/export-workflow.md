# Contract: `.github/workflows/factory-ci-export.yml`

Header comment: owner decision, why this file holds the exportable values and the write token, never switch to a self-hosted runner, `:latest` is an owner decision (security S3 closed).

```
name: factory-ci-export
on:
  workflow_dispatch:
    inputs:
      source:  required string, no default. Use the watch list entry number. The description warns
               that a typed owner/name shows on the public run page.
      folder:  string, default "."
      dry_run: boolean, default false
concurrency: group factory-ci-export, cancel-in-progress: false
permissions: {}
jobs:
  export:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 10
    environment: factory-ci-export
    permissions: {}
    steps:
      1. "resolve the runner image" (id: image). No secret in env. env: RUNNER_IMAGE_DIGEST (variable),
         GITHUB_REPOSITORY_OWNER. Like the tick: docker pull -q, docker image inspect
         --format '{{index .RepoDigests 0}}', regex ^ghcr\.io/[^@]+@sha256:[0-9a-f]{64}$ (a set
         RUNNER_IMAGE_DIGEST pins the digest). Then:
           docker run --rm "$image" help | grep -q export-secrets || { message; exit 1; }
         message: "runner image has no export-secrets; wait for release 0.6.0 or clear RUNNER_IMAGE_DIGEST".
         Writes image=<digest reference> to GITHUB_OUTPUT.
      2. "export": the only step with secrets, and the last.
         env: BWS_ACCESS_TOKEN, BWS_ACCESS_TOKEN_EXPORT (secrets); EXPORT_01 .. EXPORT_50 (fifty
              entries, each `EXPORT_NN: ${{ secrets.EXPORT_NN }}`); FACTORY_CI_BWS_SERVER_URL,
              FACTORY_CI_BWS_PROJECT, FACTORY_CI_BWS_PROJECT_EXPORT, FACTORY_CI_EXPORT_SLOTS (vars);
              GITHUB_REPOSITORY_OWNER; RUNNER_IMAGE (steps.image.outputs.image); SOURCE, FOLDER,
              DRY_RUN (inputs).
         run: pick --entry or --repo by a bash regex on $SOURCE (digits only means entry), add
              --dry-run when DRY_RUN is true, then
              jq -n 'env | with_entries(select(.key | test("^EXPORT_[0-9][0-9]$")))' | \
              docker run -q -i --rm --init --user "$(id -u):$(id -g)" --cap-drop ALL \
                --security-opt no-new-privileges --read-only --tmpfs /tmp:rw,size=256m \
                --ulimit core=0 --memory 1g --pids-limit 128 -e HOME=/tmp \
                -e BWS_ACCESS_TOKEN -e BWS_ACCESS_TOKEN_EXPORT -e FACTORY_CI_BWS_SERVER_URL \
                -e FACTORY_CI_BWS_PROJECT -e FACTORY_CI_BWS_PROJECT_EXPORT -e FACTORY_CI_EXPORT_SLOTS \
                -e GITHUB_REPOSITORY_OWNER "$RUNNER_IMAGE" export-secrets "${flags[@]}" --work /tmp
```

The step holds the fifty slot values and both tokens in its environment for its lifetime (same user, same throwaway VM as the argv exposure). `jq` selects only slot names, so no token enters the stdin JSON. No `set -o pipefail`: the exit code of the step is the runner's, and a `jq` or `docker` failure must not turn into a SIGPIPE status.

No docker login (the image is public), no docker socket, no checkout, no `set -x`, no artifact, no cache, no `GITHUB_ENV` write of a value, no job summary, no `run-name`, no debug variable.

## Checks (`tests/export_workflow.rs`, FR-034)

All text matches are case-insensitive on the whole file.

1. Exactly one trigger, `workflow_dispatch:`; none of `schedule`, `pull_request`, `pull_request_target`, `push`, `workflow_run`.
2. Inputs `source` (required, no default), `folder` (default `.`), `dry_run` (boolean, default false), no other input.
3. The `secrets` context: every occurrence of the word `secrets` inside `${{ }}` is `secrets.NAME` with NAME one of `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT`, `EXPORT_01`..`EXPORT_50`, and each of the 52 appears exactly once. `toJSON`, `toJson`, `format(`, `join(`, `secrets[` and a bare `secrets` fail. Across `.github/workflows/*.yml` no file contains `toJSON(secrets` (the selftest's own pattern text uses `[s]ecrets` so it does not match).
4. No `${{` inside any `run:` block (a block ends at the first line indented no deeper than its `run:` key).
5. `environment: factory-ci-export`; top-level and job `permissions: {}`; `if: github.ref == 'refs/heads/main'`; `timeout-minutes: 10`; concurrency group `factory-ci-export` with `cancel-in-progress: false`.
6. No `upload-artifact`, `actions/cache`, `set -x`, `GITHUB_STEP_SUMMARY`, `/var/run/docker.sock`, `ACTIONS_STEP_DEBUG`, `ACTIONS_RUNNER_DEBUG`, `continue-on-error`, `run-name`, `always()`, `::add-mask`, `pipefail`.
7. Every `uses:` is pinned to a 40-character SHA (none are planned).
8. Exactly two steps. The step that holds `secrets.` is the second. The first step's `env:` has no `secrets.` reference.
9. The second step has none of these print commands: `echo`, `printenv`, `declare -p`, `export -p`, `env` as a bare command, `cat /proc`.
10. Step 1 contains `export-secrets` and the digest regex `sha256:[0-9a-f]{64}`.
11. The `docker run` of step 2 has `--ulimit core=0`, `--memory 1g`, `--pids-limit 128`, `--cap-drop ALL`, `--read-only`, `no-new-privileges`, and no `RUST_BACKTRACE`, `RUST_LOG` or `-e` of anything but the named variables.
12. The tick file has no `toJSON(secrets` and `.github/scripts/factory-ci-lint-workflow.sh` is unchanged (the second half is a review item).
13. The tests refuse a mutated copy: a self-test feeds the checker a spelling variant (`tojson(secrets)`, `format('{0}', secrets)`, a third step) and expects each to fail.
