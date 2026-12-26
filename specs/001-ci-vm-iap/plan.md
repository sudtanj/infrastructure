# Implementation Plan: CI presetup on the GCP VM over IAP SSH

**Branch**: `001-ci-vm-iap` | **Date**: 2026-12-26 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: assessment and plan only. Nothing here was built or run, no GCP setup was done. Implementation starts after the owner answers the decisions in the spec and the blocking unverified items below are cleared. `tasks.md` does not exist yet: the engineer briefs in this file were asked for by the planning brief, and `/speckit-tasks` produces `tasks.md` later from this plan.

## Summary

CI opens an SSH session to the VM through Google's IAP tunnel with `gcloud compute ssh --tunnel-through-iap`, streams a presetup bash script to `sudo`, and ends the session. The job passes only if the remote exit status is 0 and the script's last line `vm-setup: ok` appeared. Authentication uses Workload Identity Federation from GitHub OIDC, locked to this repository, to `refs/heads/main` and to the GitHub Environment `vm`, with OS Login on the VM and the login and tunnel roles bound on that one instance. The step runs in a new job `vm-setup` in `ci.yml`, in the digest-pinned slim Google Cloud CLI image, because dilu-runner has neither `gcloud` nor `ssh`. That breaks constitution Principle I and loosens Principle II; both are handled by a proposed MINOR amendment and Complexity Tracking below. [research.md](./research.md) compares the options. Because push access to `main` means root on the VM, a ruleset on `main` is part of the design, not an extra.

## Technical Context

**Execution Environment**: job `vm-setup` runs in `google-cloud-cli` slim, pinned by digest (Complexity Tracking). Every other job stays in `docker.io/sudtanj/dilu-runner` pinned by digest. The VM script runs on the VM under its own bash and `sudo`. First spike in S0: try the job on the bare hosted runner with no `container:`, which avoids the container problems U6 and U7 (see research D3).

**Language/Version**: bash. The VM script targets the VM's bash (version unknown; keep to bash 4 features). CI-side tests target dilu-runner's bash 5.3 builtins.

**Secrets**: none in the VM job. No `dilu-env`, no `BWS_ACCESS_TOKEN`, no GCP key.

**Primary Dependencies**: `google-github-actions/auth` pinned by commit SHA; `actions/checkout` (already pinned in `ci.yml`); the gcloud image's `gcloud`, `ssh`, `grep`, `tee`. On the VM: `flock` and `timeout` from util-linux and coreutils (unverified on the owner's image). On the GCP side: IAP, OS Login, IAM Credentials, STS and Compute APIs.

**Storage**: N/A. The script keeps its log at `/var/log/vm-setup.log` on the VM and its lock at `/run/vm-setup.lock`.

**Testing**: bash tests in `tests/repo.sh` and a new `tests/vm-setup.sh`, run by the `test` job in dilu-runner. Most checks read workflow or script text; they catch regressions in what the files say and do not prove how the job behaves. One check parses truncated copies of the script. Live checks are the VM job itself and the owner checks V1 to V8 in [quickstart.md](./quickstart.md).

**Target Platform**: GitHub Actions on `ubuntu-24.04` with a job container; the target VM is Linux with OS Login.

**Project Type**: CI workflow plus a bash script.

**Performance Goals**: a run ends in under 10 minutes for a script under 5 minutes (SC-001).

**Constraints**: remote script limit 840 seconds, job limit 15 minutes, both below IAP's one-hour idle drop; one session at a time; the script is capped at 64 KB because it travels as one command argument (Linux allows 128 KB per argument, MAX_ARG_STRLEN); the dev machine has 1 GB, so nothing in this plan needs a build there. The image is about 241 MB compressed and is pulled on every run.

**Scale/Scope**: one VM, one zone, one script, one job.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-checked after Phase 1 design.*

### Before research

| Gate | Result |
|------|--------|
| I. Every job in dilu-runner by digest | FAIL for the new job: it needs `gcloud` and `ssh`, which dilu-runner lacks and cannot hold within its size budget |
| I. Tools beyond the image justified in Complexity Tracking | Pending: row added below |
| I. Secrets through `dilu-env`, token on the step only | N/A for the VM job (no secrets); unchanged for `test` |
| II. One CI secret | PASS: WIF removes the need for any GCP secret |
| II. Every setting from Bitwarden | FAIL for the five run settings: no `dilu-env` in the image |
| III. Nothing private in public logs | AT RISK: no `dilu-env` masking in the VM job; guarded by explicit masks and script output rules |
| IV. Simplicity | Watch: second image, second test allowlist, WIF, Environment; each has a Complexity Tracking row |
| V. Every acceptance criterion has an automated test | PARTIAL: live criteria cannot run in dilu-runner; see spec Gaps |
| V. `tests/repo.sh` stays green | Needs a change to allow the one exception, in the same pull request |

### After design

| Gate | Result |
|------|--------|
| I | Handled by amendment 1.1.0 (below) and one Complexity Tracking row. After the amendment: PASS, with `tests/repo.sh` allowlisting the gcloud image for the job named `vm-setup` only |
| II (secrets) | PASS. The VM job reads no `secrets.` at all, and `tests/repo.sh` enforces it |
| II (settings) | PASS after the amendment: non-secret identifiers may be GitHub variables named `GCP_*`, read only by `vm-setup`. Bitwarden stays the source for everything secret |
| III | PASS by design with a named residue. The job has no `dilu-env`, but its first step adds `::add-mask::` for each identifier it can name. The script prints only `vm-setup:` lines of its own. Values that cannot be masked are listed in research D8 and accepted in owner decision 3 |
| IV | PASS with rows: second image, WIF, variables, Environment, second test script. Each is the smallest thing that meets the spec |
| V | PASS with a stated gap: five criteria have a live half. Each has a text check on the workflow plus a live check run by the job on `main` or by the owner. The amendment's Principle V line makes this explicit |

### Proposed amendment (constitution 1.1.0, MINOR; not applied here)

The constitution is not edited by this plan. The first implementation pull request edits it, explains the reason, and updates templates and docs in the same change (Governance).

- **Principle I**, new bullet: "A job MAY run in another image only when it needs a tool dilu-runner cannot hold. The image MUST be pinned by digest, the feature's `plan.md` Complexity Tracking MUST name the tool and the image, and `tests/repo.sh` MUST allowlist the image by job name. Such a job MUST NOT read any secret, because it has no `dilu-env`."
- **Principle II**, new bullet: "Non-secret identifiers (resource names, IDs, provider paths) MAY be GitHub repository or environment variables when the job's image has no `dilu-env`. The variable names are listed in the feature's `plan.md`. A secret MUST NOT be a variable."
- **Principle III**, new bullet: "A job without `dilu-env` has no automatic masking. It MUST mask the identifiers it reads with `::add-mask::` before first use, its scripts MUST limit what they print, and they MUST NOT print secrets or the environment."
- **Principle V**, new bullet: "A criterion that needs live infrastructure MAY be tested by a workflow job that runs on `main`, provided a test in `tests/` checks the workflow text that guards it."
- Version line: `1.1.0`, `Last Amended` set to the merge date.
- Same change: `.specify/templates/plan-template.md` (Execution Environment paragraph and the Constitution Check gate list), `CLAUDE.md` ("Every CI job" sentence), `README.md` (How it runs, Layout).

## Project Structure

### Documentation (this feature)

```text
specs/001-ci-vm-iap/
├── plan.md              # this file
├── research.md          # options table, decisions D1 to D11, unverified items
├── quickstart.md        # owner setup and live checks V1 to V8 (unverified commands)
├── checklists/requirements.md
└── spec.md
```

`data-model.md` is skipped: the only data is five variables and one script, both described under Interfaces. `contracts/` is skipped for the same reason. `tasks.md` is deferred to `/speckit-tasks`.

### Source Code (repository root)

```text
.github/workflows/ci.yml        # add workflow_dispatch trigger and the vm-setup job
scripts/vm/setup.sh             # new: idempotent presetup script, runs on the VM
tests/repo.sh                   # change: allow the one second image, add guards
tests/vm-setup.sh               # new: checks on the script and the job text
.specify/memory/constitution.md # amend to 1.1.0
.specify/templates/plan-template.md
CLAUDE.md
README.md
```

**Structure Decision**: the repository's default layout (`scripts/<area>/`, `tests/<feature>.sh`, workflows). The VM script lives in `scripts/vm/`. No new top-level directory.

## Architecture decision

Use IAP SSH with OS Login, authenticated by WIF, in a separate job on a digest-pinned gcloud image, gated by an Environment and a ruleset on `main`. Research ranks the transport first because it alone gives streamed output and the exit code, needs no long-lived key and never opens port 22. The costs are one constitution exception and about 241 MB of image per run.

Alternatives rejected, in short (details in research.md): the bare runner host as the final design (floating image, worse for Principle I; kept as the first spike only); Compute REST with serial-port polling (reboots the VM each run, fragile parsing); OS Config policies (no output, asynchronous); a static IAP client inside dilu-runner (own binaries against an undocumented protocol); `google-github-actions/ssh-compute` (no exit code).

## Settled design questions

(a) **Settings location.** Five variables, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `GCP_WIF_PROVIDER`, `GCP_SERVICE_ACCOUNT`, set on the `vm` Environment (so only a job that deploys to `vm` reads them) and read only by `vm-setup`. The job passes them through `env:` and uses them as `"$GCP_*"`; no `${{ vars.* }}` appears inside a `run:` block, so a value can never become shell syntax. Its first step masks each one. Reason for variables: the Bitwarden route needs a first job whose `dilu-env`-loaded values are masked, and GitHub drops masked values from job outputs, so the second job would get empty strings. Hardcoding is simpler but puts real identifiers in a public repo. Needs amendment bullet II.

(b) **Trigger.** `vm-setup` is a job in `ci.yml` with `needs: test`, `environment: vm`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, and `workflow_dispatch` added. Concurrency group `vm-setup` with `cancel-in-progress: false`; `timeout-minutes: 15`. On `workflow_dispatch` from a branch other than `main`, `test` runs on that branch and `vm-setup` is skipped by the `if`; the Environment's deployment-branch rule and the WIF condition would each refuse it as well. GitHub cancels a pending run when a newer one queues behind it, so an older commit's `vm-setup` can show as cancelled; that is safe because the newest run deploys the newest script, and the script converges to the latest `main`. Recommendation: keep the job in `ci.yml` and accept the cancelled status. A separate workflow would avoid it but needs `workflow_run` to wait for tests and a second file for `tests/repo.sh` to track. Cancelling a run on GitHub does not stop a remote script; the VM-side lock and timeout in (h) cover that.

(c) **Host keys.** Enable guest attributes on the VM and pass `--strict-host-key-checking=yes`. Reason: the container is fresh each run, so trust on first use would accept anything. Failure is closed. If V4 fails, pin the host key as a committed non-secret value; never `no`.

(d) **Script delivery and completion signal.** `gcloud compute ssh ... --command='sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh`. The remote shell reads the whole script before running it, so a command inside the script that reads stdin cannot eat the next lines (the failure mode of `bash -s`). Two rules guard against a stream that drops partway:
1. The file contains only comments, `main() { ... }` and a last line `main "$@"`. The shell must parse the whole function before running anything, so a copy cut inside it is a syntax error and runs nothing. A copy cut after the closing brace defines the function and exits 0 without running it; the sentinel catches that.
2. The job passes only if the session exits 0 and the captured output has the line `vm-setup: ok`. Both signals are mandatory. The captured copy comes from `tee`, and the step uses `shell: bash` (which sets `pipefail`), so gcloud's status survives the pipe. This also covers U1, the unverified claim that gcloud passes the remote exit code through.

(e) **Public logs.** The script sends all tool output to `/var/log/vm-setup.log` and writes only `vm-setup:` lines to the CI channel. The CI channel is file descriptor 3, the session's original stdout, written only by a `say` helper; the lock message in (h) uses the same stdout before fd 3 is set up. It never enables `-x`, never prints the environment, and receives no secret from CI. If it later needs one, the VM fetches it itself with its own identity. The VM job reads no `secrets.`. This limits the script's own output only: gcloud and ssh print their own lines to the same log, and research D8 lists which of those can leak identifiers.

(f) **Tests inside dilu-runner.** See the test plan. `tests/repo.sh` allowlists the second image for the job named `vm-setup` only, confines `id-token: write`, forbids `secrets.` in that job, restricts `vars.` to `GCP_*` inside it, requires `environment: vm`, checks the guards from (b), (c) and (d), and fails closed on YAML forms its line parser cannot read (anchors and aliases, `<<:` merge keys, flow-style job maps). `tests/vm-setup.sh` checks the script and the job's command text and parses truncated copies of the script. These are text checks: they catch a file that stops saying the right thing and prove nothing about how the job behaves on GitHub. `bash -n` on the VM script already runs in the `ci.yml` syntax step through `**/*.sh`.

(g) **IAM scope.** Instance-level `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the one VM, project-level `roles/compute.viewer` (read-only; `gcloud compute ssh` reads instance and project metadata and, with host key checking, guest attributes), and `roles/iam.serviceAccountUser` on the VM's attached service account if it has one. Reason: the two roles that grant access are limited to this VM, and only the read-only role is project wide. Note that `osAdminLogin` is root.

(h) **Trust boundary and overlap on the VM.** Anyone who can push to `main` runs code as root on the VM. Three controls, all required:
- A ruleset on `main`: pull request required, the `test` check required, no force push, no deletion, no bypass actors (quickstart step 7).
- The Environment `vm` with a deployment-branch rule limited to `main`, and the WIF condition `assertion.environment=='vm'` in addition to the repository ID and the ref. Chosen over pinning `job_workflow_ref` because the Environment is a GitHub-side control the owner can tighten (required reviewers, branch rule) without touching GCP, and the claim also changes the token's subject so a job outside `vm` cannot mint it. Pinning `job_workflow_ref` would tie GCP to one file path and make a rename a GCP change.
- On the VM, the script's first statement is `exec 9>/run/vm-setup.lock; flock -n 9 || { echo "vm-setup: busy"; exit 75; }`, and the remote command runs under `timeout -k 10 840`. A GitHub timeout or cancel ends the local ssh but does not kill the remote script; the lock stops a later run from overlapping it, and `timeout` bounds how long a hung script holds it. A child process that inherits fd 9 keeps the lock after bash dies, which is the safe direction. A busy VM fails the run with exit 75, and the retry loop in (i) does not retry it.

(i) **Retries and failure messages.** The job step retries the ssh command up to 3 times, with a 15 second pause, only when the session fails with exit 255 or gcloud's IAP tunnel error (a four-digit 4xxx code, format unverified) and the output has no `vm-setup: start` line. Once `start` has appeared the script has begun, so a failure is reported and never retried. Auth failure fails in its own step. The step prints one of: `tunnel or ssh failed (attempt n of 3)`, `script failed with exit n`, `session lost after start`, `finished without the ok line`, or `vm busy`. Each of these is distinct from an auth failure.

## Interfaces

**Workflow variables** (non-secret, on the `vm` Environment): `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `GCP_WIF_PROVIDER`, `GCP_SERVICE_ACCOUNT`.

**Job sketch** (shape only; digests and SHAs are filled at implementation; the container block is provisional until the S0 spike and U6, U7 are settled):

```yaml
vm-setup:
  needs: test
  if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
  runs-on: ubuntu-24.04
  timeout-minutes: 15
  environment: vm
  concurrency:
    group: vm-setup
    cancel-in-progress: false
  permissions:
    contents: read
    id-token: write
  container:
    image: <google-cloud-cli slim>@sha256:<digest>
    options: --user root          # ssh needs a passwd entry for the uid (U7)
  env:
    HOME: /root
    GCP_PROJECT_ID: ${{ vars.GCP_PROJECT_ID }}
    GCP_ZONE: ${{ vars.GCP_ZONE }}
    GCP_VM_NAME: ${{ vars.GCP_VM_NAME }}
    GCP_WIF_PROVIDER: ${{ vars.GCP_WIF_PROVIDER }}
    GCP_SERVICE_ACCOUNT: ${{ vars.GCP_SERVICE_ACCOUNT }}
  steps:
    - name: Mask identifiers
      shell: bash
      run: |
        for v in "$GCP_PROJECT_ID" "$GCP_ZONE" "$GCP_VM_NAME" "$GCP_WIF_PROVIDER" "$GCP_SERVICE_ACCOUNT"; do
          echo "::add-mask::$v"
        done
        n=${GCP_WIF_PROVIDER#projects/}
        echo "::add-mask::${n%%/*}"
    - uses: actions/checkout@<sha>
      with:
        persist-credentials: false
    - uses: google-github-actions/auth@<sha>
      with:
        workload_identity_provider: ${{ vars.GCP_WIF_PROVIDER }}
        service_account: ${{ vars.GCP_SERVICE_ACCOUNT }}
    - name: Run the VM script
      shell: bash            # bash -eo pipefail
      run: |
        out=$RUNNER_TEMP/vm-setup.out
        for attempt in 1 2 3; do
          rc=0
          gcloud compute ssh "$GCP_VM_NAME" --project="$GCP_PROJECT_ID" --zone="$GCP_ZONE" \
            --tunnel-through-iap --quiet --strict-host-key-checking=yes \
            --ssh-key-expire-after=10m \
            --ssh-flag='-o ServerAliveInterval=30' --ssh-flag='-o ConnectTimeout=30' \
            --command='sudo timeout -k 10 840 bash -c "$(cat)"' \
            < scripts/vm/setup.sh 2>&1 | tee "$out" || rc=${PIPESTATUS[0]}
          # then, in order: ok line and rc 0 -> success; "vm-setup: busy" -> fail;
          # "vm-setup: start" seen -> fail, no retry; rc 255 or 4xxx code -> sleep 15 and retry
        done
```

**Script contract** (`scripts/vm/setup.sh`): reads no arguments and no stdin; runs as root. Top level holds only comments, `main() { ... }` and the last line `main "$@"`. Inside `main`: first the lock line from (h); then `exec 3>&1 >>/var/log/vm-setup.log 2>&1`; then `set -euo pipefail` and an ERR trap; then `say start`. It prints `vm-setup: <step> changed` or `vm-setup: <step> unchanged` per step, `vm-setup: failed <step> line <n>` from the trap, and `vm-setup: ok` as the last statement of `main`. It exits 0 only if every step finished. Each step checks the current state before acting. The first version has one step that writes a version marker file, enough to prove the pipeline and idempotency. The file stays under 64 KB.

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| `vm-setup` job runs in `google-cloud-cli` slim, not dilu-runner (Principle I). Tools: `gcloud`, `ssh`. Source: the image's own contents, pinned by digest | IAP SSH needs the gcloud IAP client and an ssh client; the slim variant is the one listing `openssh-client` and works with the runner's mounted node for the `auth` action | Adding both to dilu-runner is far over its 64 MiB budget and widens an image every job uses; the bare runner host floats and has no pin (kept as the first spike only); a static IAP client means maintaining our own binaries against an undocumented protocol |
| Workload Identity Federation and `id-token: write` on one job | Removes any long-lived GCP key (spec FR-006) | A service account key in a secret breaks Principle II and never expires |
| GitHub Environment `vm` and a ruleset on `main` | Root on the VM is reachable by anything that can run on `main`; these narrow who and what | WIF on repository and ref alone lets any workflow edit on `main` mint the token without review |
| Variables for five identifiers (Principle II) | The image has no `dilu-env`; masked Bitwarden values cannot cross jobs | Bitwarden through a first job loses the values to output masking; hardcoding puts identifiers in a public repo |
| `tests/repo.sh` allowlist for one second image | Principle V requires the rules stay enforced, with the one exception exact | Dropping the digest check for that job would let any image in |
| Second test script `tests/vm-setup.sh` | The VM script and job text need their own checks | Folding them into `repo.sh` mixes workflow policy with script lint |
| Lock, remote timeout and retry loop | A cancelled job leaves the remote script running; a dropped tunnel is a normal event | Relying on GitHub's cancel and one attempt allows overlap and flaky failures |

## Implementation steps

Order and parallelism: S0 first and outside the repo. S1 before everything else in the repo, because `tests/repo.sh` enforces the constitution. S2 and S3 run in parallel after S1. S4 needs S2 and S3. S5 needs S4. Each step is one pull request or commit as noted; all reach `main` through a PR with green CI.

### S0. Owner setup, spike and blocking checks (owner, no repo change)

- Goal: GCP side ready, the spike done, and U1 to U4 answered.
- Spike first: on a throwaway branch, run `gcloud --version` and `ssh -V` on the bare `ubuntu-24.04` runner with no `container:`. If both exist and `auth` works there, record it. The job would then avoid U6 and U7, at the price of an unpinned image; the owner decides between that and the pinned container (owner decision 11).
- Files: none. Follow [quickstart.md](./quickstart.md) steps 0 to 8 and checks V1 to V4.
- Acceptance: V1 to V4 pass; the roles needed beyond the quickstart list, the working `iap_tunnel` binding syntax and the working `--command` quoting are written back into quickstart.md and research.md; the ruleset and Environment exist.
- Constraints: no firewall rule from `0.0.0.0/0` on port 22; no key file created; run from the owner's shell, not CI.

### S1. Constitution amendment 1.1.0 and docs (PR 1)

- Goal: make the exception legal before any workflow change.
- Files: `.specify/memory/constitution.md`, `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md`.
- Acceptance: the four bullets above are in; version 1.1.0 with the merge date; plan template's gate list mentions the exception row; README "How it runs" says one job may use another pinned image and that `vm-setup` does; CLAUDE.md "Every CI job" sentence matches. `tests/repo.sh` still passes unchanged.
- Constraints: no em dashes or filler; no real identifiers; docs use `GCP_*` names only.

### S2. Tests first (PR 2, parallel with S3)

- Goal: encode the rules so S4 cannot pass by accident.
- Files: `tests/repo.sh`, `tests/vm-setup.sh`, `tests/fixtures/` (small text files, never executed).
- Acceptance: with the current `ci.yml` both scripts pass. Against fixture text for each violation in the test plan, the matching check fails and names itself. A line-based job-name tracker replaces the global `runs-on` versus `image:` count; dilu-runner digests must still all match; the gcloud image must be `@sha256:` pinned, appear once, and sit in the job named `vm-setup`. `repo.sh` exits non-zero on `<<:`, YAML anchors or aliases, and flow-style job maps, because its parser cannot read them.
- Constraints: bash builtins only (dilu-runner has no coreutils, `grep` or `sed`); keep the `ponytail` line-based note and add that these are text checks.

### S3. VM script (PR 2 or its own, parallel with S2)

- Goal: `scripts/vm/setup.sh` per the script contract.
- Files: `scripts/vm/setup.sh`.
- Acceptance: `bash -n` passes; `tests/vm-setup.sh` passes; every step checks state first; a failing step prints `vm-setup: failed <step> line <n>` and exits non-zero; the last statement of `main` is `say ok`; no `set -x`, no `env` or `printenv`, no stdin read; under 64 KB.
- Constraints: no secret, no network call in v1; no package install; one step (version marker); written for the VM's bash, `flock` and `sudo`, not dilu-runner's.

### S4. Workflow job (PR 3, after S2 and S3)

- Goal: add `vm-setup` to `ci.yml` as sketched, with U6, U7 and U8 resolved at write time.
- Files: `.github/workflows/ci.yml`.
- Acceptance: both test scripts pass; the job is skipped on a pull request; actions are pinned by SHA with the tag in a comment; the image digest is pinned with its tag in a comment; the sketch's retry and classification logic is complete.
- Constraints: smallest change to the workflow (keep the existing `test` job byte-identical); top-level `permissions` stays `contents: read`; `id-token: write` only in `vm-setup`; no `secrets.`; no `${{ ... }}` inside any `run:` block of this job; no `&`, `nohup` or `start-iap-tunnel`; the guard `if` is not optional.

### S5. Live proof and docs (PR 4 or in PR 3)

- Goal: V5 to V8 pass on real runs; README layout lists the new files.
- Files: `README.md`, `quickstart.md` notes.
- Acceptance: two dispatches show `unchanged` on the second; a dispatch from a non-`main` branch is skipped and, with the `if` removed on a test branch, refused by the Environment or WIF; the log is inspected for identifiers and secrets; the ruleset check from V8 shows an active ruleset on the default branch with required pull request, required `test` check, no force push, no deletion and no bypass actors.
- Constraints: delete any test branch afterwards; do not leave the `if` removed.

## Test plan (what qa runs)

Static checks in dilu-runner on every PR. All except T-trunc read text; they fail when the file stops saying the right thing and do not prove behaviour on GitHub or the VM.

| Check | File | Fails when |
|-------|------|-----------|
| Every job is pinned to dilu-runner, except `vm-setup` which is pinned to the gcloud image | `tests/repo.sh` | a job has no pin; any other job uses another image; the gcloud image is unpinned, duplicated or in another job |
| All dilu-runner digests match | `tests/repo.sh` | two differ |
| `id-token: write` only inside `vm-setup`; top level has none | `tests/repo.sh` | it appears elsewhere |
| No `secrets.` other than `BWS_ACCESS_TOKEN`; none inside `vm-setup` | `tests/repo.sh` | any |
| `vars.` only `GCP_*`, only inside `vm-setup`, and none inside a `run:` block | `tests/repo.sh` | other name, other job or `run:` use |
| `vm-setup` has `environment: vm`, the `if` main guard, `needs: test`, a concurrency group with `cancel-in-progress: false`, and `timeout-minutes` of at most 15 | `tests/repo.sh` | any missing |
| First step of `vm-setup` contains `::add-mask::` | `tests/repo.sh` | missing |
| No `credentials_json`, `pull_request_target`, `strict-host-key-checking=no` or `StrictHostKeyChecking=no` in workflows | `tests/repo.sh` | present |
| Workflows hold no `<<:`, anchors or aliases, or flow-style job maps | `tests/repo.sh` | present (fails closed, because the parser cannot read them) |
| Third-party actions pinned to a 40-character SHA | `tests/repo.sh` | tag or branch ref |
| Command has `--tunnel-through-iap`, `--strict-host-key-checking=yes`, `--ssh-key-expire-after`, `timeout -k 10 840`, `shell: bash`, `tee`, the `vm-setup: ok` grep, and no background operator | `tests/vm-setup.sh` | missing or present |
| Script top level is only comments, `main() {` and `main "$@"` as the last line | `tests/vm-setup.sh` | other top-level statements |
| First statement of `main` is the `flock -n 9` line with `exit 75`; last statement is `say ok` | `tests/vm-setup.sh` | otherwise |
| Script has `set -euo pipefail`, no `set -x`, no `env` or `printenv` line, writes to the CI channel only through `say`; size is under 65536 bytes | `tests/vm-setup.sh` | otherwise |
| T-trunc: for each line boundary inside `main`, a copy of the script cut there fails `bash -n` | `tests/vm-setup.sh` | a truncated copy parses (this one is a real parse, not a text match) |
| `bash -n` on all `*.sh` | `ci.yml` syntax step | syntax error |

Live, run by the VM job on `main` and by the owner: V1 to V8 in the quickstart. The failing-script case (`exit 7`) runs only in the owner's shell (V2), never as a push to `main`. QA also reads one real run log for identifiers, secrets and a closed session.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Test job | Tests red | `needs: test` | VM job does not run | text check |
| Auth | Ref, repo or environment does not match the WIF condition | `auth` exits with a token-exchange error | Job fails in the auth step; no VM contact | V5 |
| Auth | OIDC request variables missing in the container (U6) | `auth` error | Job fails; fix at S4 or use the bare-runner spike | first live run |
| Tunnel | VM stopped, wrong name or zone, firewall rule gone | exit 255 or a 4xxx tunnel error with no `start` line | Up to 3 attempts, then `tunnel or ssh failed` | V3 |
| Tunnel | Role missing | permission-denied message, not 255 | Job fails at once with gcloud's message | V1 |
| SSH | Host key unknown or changed | ssh refuses | Job fails closed (retried only if exit 255, which is harmless); owner inspects the VM | V4 |
| SSH | Connection hangs | `ConnectTimeout`, `ServerAliveInterval`, remote `timeout 840`, job timeout | Job fails within 15 minutes | text check |
| Stream | Script copy truncated by a dropped stream | syntax error, or exit 0 with no `ok` line | Nothing runs, or the job fails on the missing sentinel | T-trunc, text check |
| Script | A step fails | ERR trap line and non-zero exit | Job fails with `script failed with exit n`; VM log has detail | V2 with a fixture |
| Script | Crash midway (VM reboot, SSH drop after start) | non-zero exit, or 255 after `start` | `session lost after start`; no retry; a manual re-run converges the rest | V7 |
| Exit code | gcloud swallows the remote status (U1) | V2; the sentinel also catches a failed script that exits 0 only if it never printed `ok` | Both signals required | V2 |
| Overlap | Earlier run cancelled or timed out on GitHub but the script still runs | `flock -n` fails | `vm-setup: busy`, exit 75, job fails, no retry; next run after the old one ends | text check, V7 |
| Overlap | Two workflow runs together | concurrency group | Second waits; only the newest pending run is kept; older pending is cancelled | text check |
| Remote hang | Script never ends | `timeout -k 10 840` | Killed at 840 seconds; lock freed unless a child keeps fd 9 (the safe direction) | text check |
| Key | Per-run OS Login key not removed | key still listed after 10 minutes | Expiry flag removes it; fallback cleanup step | V1 |
| Logs | Script prints a secret | review, lint | Blocked at PR by `tests/vm-setup.sh` rules; residual risk is human | `tests/vm-setup.sh` |
| Logs | gcloud or ssh print a numeric ID or OS Login user | read a real log | Accepted, owner decision 3 | first live run |
| Image | gcloud image tag moves or the registry is down | pull failure | Job fails; repin | none (external) |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **A partial or failed script showed green** (a dropped stream, or gcloud not passing the exit code). Prevented by the `main()` wrapper, the mandatory `vm-setup: ok` line together with exit 0, `pipefail`, and V2 before implementation.
2. **Someone got root on the VM through `main`.** Prevented by the ruleset on `main` (V8), the Environment and its branch rule, the WIF condition on repository ID, ref and environment, the job `if`, and no `pull_request_target`.
3. **A secret or identifier leaked in the public log.** Prevented by the first-step masks, `vm-setup:` only script output, no `-x`, no secret in the job, no `${{ }}` in `run:`; the unmaskable numeric IDs are accepted knowingly in decision 3.
4. **The job could not run in the container: wrong uid for ssh, missing OIDC variables, node mismatch.** Caught by the S0 spike and the first live run (U6, U7); the job sketch is provisional until then. The `test` job is unchanged, so a broken `vm-setup` never blocks pull requests (it is skipped there).
5. **Two scripts overlapped on the VM, or a hung one held it.** Prevented by the concurrency group, `flock` on the VM, `timeout 840`, and the busy exit that fails loudly instead of running a second copy.

## Invariants (qa turns these into property tests)

- I1. For any workflow file, every job's image is either the one dilu-runner digest or the single gcloud digest in the job named `vm-setup`.
- I2. For any workflow file, `id-token: write` occurs only in `vm-setup`.
- I3. For any workflow file, `secrets.X` implies `X` is `BWS_ACCESS_TOKEN` and the job is not `vm-setup`.
- I4. For any workflow file, `vars.X` implies `X` starts with `GCP_`, the job is `vm-setup`, and the use is not inside a `run:` block.
- I5. For any workflow event, the VM job runs only if the event is not a pull request and the ref is `refs/heads/main`.
- I6. For any two executions of the script on the VM, even when GitHub cancelled or timed out the first, their running times do not overlap; the second exits 75 without running a step.
- I7. For any state of the VM, running the script twice yields the same state as running it once, and the second run prints no `changed`.
- I8. For any run, the job result is success if and only if the session exit status is 0 and the output contains the line `vm-setup: ok`.
- I9. For any run, every line the script itself writes to the CI channel starts with `vm-setup:`. (Lines from gcloud and ssh are outside this invariant.)
- I10. For any run, the host key is verified or the connection is refused.
- I11. After any run, no ssh, gcloud or tunnel process from it survives the step, and its OS Login key expires within the configured time.
- I12. For any proper prefix of the script that cuts inside `main`, bash reports a syntax error and runs no statement.

## feiyi-edge-cases checklist

- **Inputs**: Applies. The script takes no input. The variables could be empty or have a trailing newline: gcloud fails with a named error. Unicode and NUL: N/A, the script is committed text, and a NUL cannot travel in an argument. Size: the script travels as one argument and Linux caps a single argument at 128 KB (MAX_ARG_STRLEN), not the 2 MB total limit; `tests/vm-setup.sh` caps the file at 64 KB.
- **State**: Handled. First run on a fresh VM and re-run on a converged VM are both defined (S3 acceptance, V7). Crash midway: each step checks state first, so a re-run finishes the rest. Older-version data: the version marker file lets a later script migrate. Partial failure leaves earlier steps applied and the failing step named. A truncated stream is handled by the wrapper and the sentinel (T-trunc).
- **Time and concurrency**: Handled. Concurrency group with no cancel; `flock` on the VM covers what GitHub cannot (a cancelled run's script keeps running); `ConnectTimeout`, `ServerAliveInterval`, `timeout 840` and the 15-minute job limit bound every wait; the OS Login key expires in 10 minutes; the push event can arrive twice or out of order, and the idempotent script converges to the latest `main` because only the newest pending run is kept. Clock skew: WIF tokens last minutes; a skewed runner clock fails closed with an auth error. Daylight saving: N/A, no schedule.
- **Resources**: Handled. The image of about 241 MB is pulled per run and costs time, not VM disk. The VM log grows without bound, so rotation is open risk R3. The 1 GB limit applies to the dev machine, where nothing runs; on the VM, v1 uses no memory beyond bash. A slow or down IAP, STS or Compute API fails the job after bounded retries and a re-run recovers.
- **Permissions and trust boundaries**: Handled and the main risk. Only `main` commits, in the `vm` Environment, can mint credentials; the identity can log in to one VM, as root, and read Compute metadata project wide; the ruleset controls who can reach `main`. The client trusts the host key only through guest attributes. Variables come from the Environment and are trusted; they reach the shell only as quoted environment variables. Fork pull requests get no OIDC token and the job is skipped.
- **UI**: N/A. There is no screen; the job log is the only surface, and its states are queued, running, passed, failed, cancelled (an older pending run) and skipped.

## Assessments from the lead

The lead did not hand over a devops infrastructure assessment or a security assessment with this brief. The engineering manager's own notes stand in until they arrive, and the plan must be amended if either one contradicts them.

**Infrastructure (EM notes).** One firewall rule with a target tag, one service account, one WIF pool and provider, a few IAM bindings and two metadata keys on the VM, one Environment, one ruleset, five variables. No new running cost is expected (IAP forwarding, WIF and OS Login are free per the research, medium confidence); Cloud NAT is a cost only if the VM needs egress and has no external IP. The VM job pulls a large image each run; GitHub-hosted minutes are free for public repositories.

**Security (EM notes).** Strong points: no long-lived key, repository, ref and environment locked, no public port 22, per-run key that expires, host key verified, lock and timeout on the VM. Weak points: the identity is root on the VM; whoever merges to `main` runs as root, so the ruleset matters as much as the WIF condition; the log is public and only partly masked; the third-party `auth` action runs with an OIDC token (pinned by SHA). Required controls folded into the steps: ruleset on `main`, Environment, no `pull_request_target`, job `if` guard, no `secrets.` in the job, output allowlist in the script, masks, SHA pins.

## Rollout and rollback

Rollout: S0 by the owner; S1 to S4 as separate pull requests; S5 proves it live. Until S4 merges nothing in CI touches GCP. After S4, the first push to `main` runs the job; if it fails, `test` is unaffected.

Rollback: revert the S4 pull request to stop CI contact with the VM (the quickstart setup can stay). To revoke access fully, remove the Environment and its variables, delete the WIF provider, and remove the IAM bindings and firewall rule. OS Login keys expire in 10 minutes. The constitution amendment can stay or be reverted separately; reverting it while `vm-setup` exists makes `tests/repo.sh` fail, so revert the workflow first.

## Unverified items that block implementation

U1 (exit code through gcloud and IAP; the sentinel makes the job safe either way, but V2 still decides the message), U2 (`--command` quoting with `timeout`), U3 (host key verification), U4 (exact roles and the instance-level binding syntax), U7 (container uid for ssh), U8 (image path, tag and digest), U6 (OIDC in container), U11 (`flock` and `timeout` on the VM image). U1 to U4 and U11 are checked by the owner in S0. U6 and U7 only show on the first live run, or disappear if the bare-runner spike wins, so S4 must treat the job sketch as provisional. Full table in research.md.

## Open risks

- R1. Root on the VM from `main`: mitigated by the ruleset on `main`, the Environment and the WIF condition. Not removable under the owner's goal. If the owner turns off the ruleset or adds a bypass actor, this risk returns in full; S5 and V8 check it once, and the owner must recheck after any repository settings change.
- R2. A cloud-side change (VM rebuilt, firewall edited, metadata reset) stops the job until the owner repeats a quickstart step. The job fails closed.
- R3. `/var/log/vm-setup.log` grows each run. Decide log rotation when the real script lands.
- R4. Live acceptance criteria rely on the job itself being the test. A regression that skips the job is caught only by the text checks on the workflow.
- R5. gcloud's behaviour may change between image versions; the digest pin freezes it, and a repin is a deliberate change. Dependabot's `github-actions` ecosystem renews action SHAs; I believe it does not update a `container:` image in a workflow (unverified), so the owner renews the gcloud digest by hand. Put a quarterly reminder in the README when the job lands.
- R6. IAP TCP forwarding pricing is stated with medium confidence in the research.
- R7. A pending `vm-setup` run cancelled by a newer one shows as cancelled on the older commit. Accepted in (b).
