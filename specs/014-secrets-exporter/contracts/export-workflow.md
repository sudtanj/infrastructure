# Contract: `.github/workflows/factory-ci-export.yml`

Header comment: owner decision, why this file holds the exportable values and the write token; never use a self-hosted runner; `:latest` is an owner decision.

```
name: factory-ci-export
on:
  workflow_dispatch:
    inputs:
      source:  required string, no default. The watch list entry number (1 to 100).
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
         RUNNER_IMAGE_DIGEST pins the digest). Then
           docker run --rm "$image" help | grep -q export-secrets || { message; exit 1; }
         message: "runner image has no export-secrets; wait for release 0.6.0 or clear RUNNER_IMAGE_DIGEST".
         Writes image=<digest reference> to GITHUB_OUTPUT.
      2. "export": the only step with secrets, and the last.
         env: BWS_ACCESS_TOKEN, BWS_ACCESS_TOKEN_EXPORT (secrets); EXPORT_01 .. EXPORT_50 (fifty
              entries, each `EXPORT_NN: ${{ secrets.EXPORT_NN }}`); FACTORY_CI_BWS_SERVER_URL,
              FACTORY_CI_BWS_PROJECT, FACTORY_CI_BWS_PROJECT_DOCKER (vars); GITHUB_REPOSITORY_OWNER;
              RUNNER_IMAGE (steps.image.outputs.image); SOURCE, FOLDER, DRY_RUN (inputs).
         run: flags=(--entry "$SOURCE" --folder "$FOLDER"); add --dry-run when DRY_RUN is true; then
              jq -n 'env | with_entries(select(.key | test("^EXPORT_[0-9][0-9]$")))' | \
              docker run -q -i --rm --init --user "$(id -u):$(id -g)" --cap-drop ALL \
                --security-opt no-new-privileges --read-only --tmpfs /tmp:rw,size=256m \
                --ulimit core=0 --memory 1g --pids-limit 128 -e HOME=/tmp \
                -e BWS_ACCESS_TOKEN -e BWS_ACCESS_TOKEN_EXPORT -e FACTORY_CI_BWS_SERVER_URL \
                -e FACTORY_CI_BWS_PROJECT -e FACTORY_CI_BWS_PROJECT_DOCKER \
                -e GITHUB_REPOSITORY_OWNER "$RUNNER_IMAGE" export-secrets "${flags[@]}" --work /tmp
```

The runner validates `source` and `folder` (a bad value is `bad arguments`); the shell passes them as data. The step holds the fifty slot values and both tokens in its environment for its lifetime (same user, same throwaway VM as the argv exposure). `jq` selects slot names only, so no token enters the stdin JSON. `set -o pipefail` is on: a failed `jq` fails the step, and the runner exits 0 only when no slot failed, so the step exit is the runner's otherwise.

No docker login (the image is public), no docker socket, no checkout, no `set -x`, no artifact, no cache, no `GITHUB_ENV` write of a value, no job summary.

## Checks (`tests/export_workflow.rs`, FR-034)

Text matches are case-insensitive on the whole file.

1. Exactly one trigger, `workflow_dispatch:`; none of `schedule`, `pull_request`, `pull_request_target`, `push`, `workflow_run`; inputs `source` (required, no default), `folder`, `dry_run`.
2. Every `secrets` inside `${{ }}` is `secrets.NAME` with NAME one of `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT`, `EXPORT_01`..`EXPORT_50`, each exactly once. No file in `.github/workflows/` contains `toJSON(secrets` (the selftest's own pattern text uses `[s]ecrets`).
3. `environment: factory-ci-export`; top-level and job `permissions: {}`; `if: github.ref == 'refs/heads/main'`; `timeout-minutes: 10`; concurrency group `factory-ci-export` with `cancel-in-progress: false`.
4. No `upload-artifact`, `actions/cache`, `set -x`, `GITHUB_STEP_SUMMARY`, `/var/run/docker.sock`.
5. Exactly two steps; `secrets.` appears only in the second; the first step's `env:` has none. Step 1 contains `export-secrets`.
6. No `${{` inside a `run:` block (a block ends at the first line indented no deeper than its `run:` key).
7. Every `uses:` is pinned to a 40-character SHA (none are planned).

The container flags (FR-033) are reviewed, not linted. `.github/scripts/factory-ci-lint-workflow.sh` is unchanged and does not lint this file.
