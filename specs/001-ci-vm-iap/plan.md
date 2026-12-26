# Implementation Plan: CI presetup on the GCP VM over IAP SSH

**Branch**: `001-ci-vm-iap` | **Date**: 2026-12-26 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: assessment and plan only. Nothing here was built or run, no GCP setup was done, and there is no `tasks.md`. Implementation starts after the owner answers the decisions in the spec and the blocking unverified items below are cleared.

## Summary

CI opens an SSH session to the VM through Google's IAP tunnel with `gcloud compute ssh --tunnel-through-iap`, streams a presetup bash script to `sudo`, passes the script's exit status to the job, and ends the session. Authentication uses Workload Identity Federation from GitHub OIDC, locked to this repository's `main`, with OS Login on the VM and roles bound on that one instance. The step runs in a new job `vm-setup` in `ci.yml`, in the digest-pinned slim Google Cloud CLI image, because dilu-runner has neither `gcloud` nor `ssh`. That breaks constitution Principle I and loosens Principle II; both are handled by a proposed MINOR amendment and Complexity Tracking below. See [research.md](./research.md) for the options compared.

## Technical Context

**Execution Environment**: job `vm-setup` runs in `google-cloud-cli` slim, pinned by digest (justified in Complexity Tracking). Every other job stays in `docker.io/sudtanj/dilu-runner` pinned by digest. The VM script runs on the VM under its own bash and `sudo`.

**Language/Version**: bash. The VM script targets the VM's bash (version unknown; keep to bash 4 features). CI-side tests target dilu-runner's bash 5.3 builtins.

**Secrets**: none in the VM job. No `dilu-env`, no `BWS_ACCESS_TOKEN`, no GCP key. The existing `test` job does not use `BWS_ACCESS_TOKEN` today and stays as is.

**Primary Dependencies**: `google-github-actions/auth` pinned by commit SHA; `actions/checkout` (already pinned in `ci.yml`); the gcloud image's `gcloud` and `ssh`. On the GCP side: IAP, OS Login, IAM Credentials and STS APIs.

**Storage**: N/A. The script keeps its log at `/var/log/vm-setup.log` on the VM.

**Testing**: static bash tests in `tests/repo.sh` and a new `tests/vm-setup.sh`, run by the `test` job in dilu-runner. Live checks are the VM job itself and the owner checks V1 to V7 in [quickstart.md](./quickstart.md).

**Target Platform**: GitHub Actions on `ubuntu-24.04` with a job container; the target VM is Linux with OS Login.

**Project Type**: CI workflow plus a bash script.

**Performance Goals**: a run ends in under 10 minutes for a script under 5 minutes (SC-001).

**Constraints**: job limit 15 minutes, below IAP's one-hour idle drop; one session at a time; the dev machine has 1 GB of memory, so nothing in this plan needs a build there. The image is about 241 MB compressed and is pulled on every run.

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
| III. Nothing private in public logs | AT RISK: no masking in the VM job; guarded by script output rules |
| IV. Simplicity | Watch: second image, second test allowlist, WIF; each has a Complexity Tracking row |
| V. Every acceptance criterion has an automated test | PARTIAL: live criteria cannot run in dilu-runner; see spec Gaps |
| V. `tests/repo.sh` stays green | Needs a change to allow the one exception, in the same pull request |

### After design

| Gate | Result |
|------|--------|
| I | Handled by amendment 1.1.0 (below) and one Complexity Tracking row. After the amendment: PASS, with `tests/repo.sh` allowlisting the gcloud image for the job named `vm-setup` only |
| II (secrets) | PASS. The VM job reads no `secrets.` at all, and `tests/repo.sh` enforces it |
| II (settings) | PASS after the amendment: non-secret identifiers may be repository variables named `GCP_*`, read only by `vm-setup`. Bitwarden stays the source for everything secret |
| III | PASS by design: the script prints only `vm-setup:` lines, tool output goes to the VM's log, and the job never sets `-x` or dumps the environment. Identifiers still appear in the log (owner decision 3) |
| IV | PASS with rows: second image, WIF, repository variables, second test script. Each is the smallest thing that meets the spec; options 2 to 5 in research were worse |
| V | PASS with a stated gap: five criteria have a live half. Each has a static check on the workflow text and a live check run by the job on `main` or by the owner. The amendment's Principle V line makes this explicit |

### Proposed amendment (constitution 1.1.0, MINOR; not applied here)

The constitution is not edited by this plan. The first implementation pull request edits it, explains the reason, and updates templates and docs in the same change (Governance).

- **Principle I**, new bullet: "A job MAY run in another image only when it needs a tool dilu-runner cannot hold. The image MUST be pinned by digest, the feature's `plan.md` Complexity Tracking MUST name the tool and the image, and `tests/repo.sh` MUST allowlist the image by job name. Such a job MUST NOT read any secret, because it has no `dilu-env`."
- **Principle II**, new bullet: "Non-secret identifiers (resource names, IDs, provider paths) MAY be GitHub repository variables when the job's image has no `dilu-env`. The variable names are listed in the feature's `plan.md`. A secret MUST NOT be a variable."
- **Principle III**, new bullet: "A job without `dilu-env` has no masking. Its scripts MUST limit what they print and MUST NOT print secrets or the environment."
- **Principle V**, new bullet: "A criterion that needs live infrastructure MAY be tested by a workflow job that runs on `main`, provided a static test in `tests/` checks the workflow text that guards it."
- Version line: `1.1.0`, `Last Amended` set to the merge date.
- Same change: `.specify/templates/plan-template.md` (Execution Environment paragraph and the Constitution Check gate list), `CLAUDE.md` ("Every CI job" sentence), `README.md` (How it runs, Layout).

## Project Structure

### Documentation (this feature)

```text
specs/001-ci-vm-iap/
├── plan.md              # this file
├── research.md          # options table, decisions D1 to D10, unverified items
├── quickstart.md        # owner setup and live checks V1 to V7 (unverified commands)
├── checklists/requirements.md
└── spec.md
```

`data-model.md` is skipped: the only data is five variables and one script, both described under Interfaces. `contracts/` is skipped for the same reason; the interface section below is enough. `tasks.md` is not created; the ordered steps with briefs are in this file.

### Source Code (repository root)

```text
.github/workflows/ci.yml        # add workflow_dispatch trigger and the vm-setup job
scripts/vm/setup.sh             # new: idempotent presetup script, runs on the VM
tests/repo.sh                   # change: allow the one second image, add guards
tests/vm-setup.sh               # new: static checks on the script and the job text
.specify/memory/constitution.md # amend to 1.1.0
.specify/templates/plan-template.md
CLAUDE.md
README.md
```

**Structure Decision**: the repository's default layout (`scripts/<area>/`, `tests/<feature>.sh`, workflows). The VM script lives in `scripts/vm/`. No new top-level directory.

## Architecture decision

Use IAP SSH with OS Login, authenticated by WIF, in a separate job on a digest-pinned gcloud image. Research ranks it first because it alone gives streamed output and the exit code, needs no long-lived key and never opens port 22. The costs are one constitution exception and about 241 MB of image per run.

Alternatives rejected, in short (details in research.md): the bare runner host (floating image, worse for Principle I); Compute REST with serial-port polling (reboots the VM each run, fragile parsing); OS Config policies (no output, asynchronous); a static IAP client inside dilu-runner (own binaries against an undocumented protocol); `google-github-actions/ssh-compute` (no exit code).

## Settled design questions

(a) **Settings location.** Five repository variables, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `GCP_WIF_PROVIDER`, `GCP_SERVICE_ACCOUNT`, read only by the `vm-setup` job. Reason: the Bitwarden route needs a first job whose `dilu-env`-loaded values are masked, and GitHub drops masked values from job outputs, so the second job would get empty strings. Variables are native, hold no secret and keep identifiers out of the public files. Hardcoding is simpler but puts real identifiers in a public repo. Needs amendment bullet II.

(b) **Trigger.** `vm-setup` is a job in `ci.yml` with `needs: test`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, and `workflow_dispatch` added. Concurrency group `vm-setup` with `cancel-in-progress: false`; `timeout-minutes: 15`. Reason: tests gate the deploy with no extra workflow; the `if` and the WIF ref condition each block pull requests and forks, so one mistake does not open access; waiting runs never kill a running script, and GitHub keeps only the newest pending run, which is enough for a converge script.

(c) **Host keys.** Enable guest attributes on the VM and pass `--strict-host-key-checking=yes`. Reason: the container is fresh each run, so trust on first use would accept anything. Failure is closed. If V4 fails, pin the host key as a committed non-secret value; never `no`.

(d) **Script delivery.** `gcloud compute ssh ... --command='sudo bash -c "$(cat)"' < scripts/vm/setup.sh`. Reason: the script never lands on disk, and the remote shell reads the whole script before running it, so a command inside it that reads stdin cannot eat the next lines (the failure mode of `bash -s`). The exit code reaching the job is unverified (U1); V2 checks it before implementation. If gcloud swallows it, the script prints a final `vm-setup: ok` line and the step uses `set -o pipefail` plus `grep -qx` on a captured copy.

(e) **Public logs.** The script redirects all tool output to `/var/log/vm-setup.log` and prints only `vm-setup:` lines. It never enables `-x`, never prints the environment, and receives no secret from CI. If it later needs one, the VM fetches it itself with its own identity. The VM job reads no `secrets.`.

(f) **Tests inside dilu-runner.** See the test plan: `tests/repo.sh` allowlists the second image for the job named `vm-setup` only, confines `id-token: write`, forbids `secrets.` in that job, restricts `vars.` to `GCP_*` inside it, and checks the guards from (b), (c) and (g); `tests/vm-setup.sh` checks the script and the job's command line text; `bash -n` on the VM script already runs in the `ci.yml` syntax step through `**/*.sh`.

(g) **IAM scope.** Instance-level `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the one VM, plus `roles/iam.serviceAccountUser` on the VM's attached service account if it has one. Reason: the CI identity then reaches this VM only. Project level is the fallback if V1 shows gcloud needs project reads (U4). Note that `osAdminLogin` is root: anyone who can push to `main` runs code as root on the VM, so branch protection on `main` is part of the control.

## Interfaces

**Workflow variables** (repository variables, non-secret): `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `GCP_WIF_PROVIDER`, `GCP_SERVICE_ACCOUNT`.

**Job sketch** (shape only; digests and SHAs are filled at implementation; the container user is U7):

```yaml
vm-setup:
  needs: test
  if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
  runs-on: ubuntu-24.04
  timeout-minutes: 15
  concurrency:
    group: vm-setup
    cancel-in-progress: false
  permissions:
    contents: read
    id-token: write
  container:
    image: <google-cloud-cli slim>@sha256:<digest>
  steps:
    - uses: actions/checkout@<sha>
      with:
        persist-credentials: false
    - uses: google-github-actions/auth@<sha>
      with:
        workload_identity_provider: ${{ vars.GCP_WIF_PROVIDER }}
        service_account: ${{ vars.GCP_SERVICE_ACCOUNT }}
    - run: >
        gcloud compute ssh "${{ vars.GCP_VM_NAME }}"
        --project="${{ vars.GCP_PROJECT_ID }}" --zone="${{ vars.GCP_ZONE }}"
        --tunnel-through-iap --quiet --strict-host-key-checking=yes
        --ssh-key-expire-after=10m
        --ssh-flag='-o ServerAliveInterval=30' --ssh-flag='-o ConnectTimeout=30'
        --command='sudo bash -c "$(cat)"' < scripts/vm/setup.sh
```

**Script contract** (`scripts/vm/setup.sh`): reads no arguments and no stdin; runs as root; starts with `set -euo pipefail`; opens file descriptor 3 as the CI-visible channel and sends everything else to `/var/log/vm-setup.log`; prints `vm-setup: <step> changed` or `vm-setup: <step> unchanged` per step, `vm-setup: failed <step> line <n>` from an ERR trap, and `vm-setup: ok` last; exits 0 only if every step finished. Each step checks the current state before acting. The first version has one step that writes a version marker file, enough to prove the pipeline and idempotency.

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| `vm-setup` job runs in `google-cloud-cli` slim, not dilu-runner (Principle I). Tools: `gcloud`, `ssh`. Source: the image's own contents, pinned by digest | IAP SSH needs the gcloud IAP client and an ssh client; the slim variant is the one listing `openssh-client` and works with the runner's mounted node for the `auth` action | Adding both to dilu-runner is far over its 64 MiB budget and widens an image every job uses; the bare runner host floats and has no pin; a static IAP client means maintaining our own binaries against an undocumented protocol |
| Workload Identity Federation and `id-token: write` on one job | Removes any long-lived GCP key (spec FR-006) | A service account key in a secret breaks Principle II and never expires |
| Repository variables for five identifiers (Principle II) | The image has no `dilu-env`; masked Bitwarden values cannot cross jobs | Bitwarden through a first job loses the values to output masking; hardcoding puts identifiers in a public repo |
| `tests/repo.sh` allowlist for one second image | Principle V requires the rules stay enforced, with the one exception exact | Dropping the digest check for that job would let any image in |
| Second test script `tests/vm-setup.sh` | The VM script and job text need their own checks | Folding them into `repo.sh` mixes workflow policy with script lint |

## Implementation steps

Order and parallelism: S0 first and outside the repo. S1 before everything else in the repo, because `tests/repo.sh` enforces the constitution. S2 and S3 run in parallel after S1. S4 needs S2 and S3. S5 needs S4. Each step is one pull request or commit as noted; all reach `main` through a PR with green CI.

### S0. Owner setup and blocking smoke checks (owner, no repo change)

- Goal: GCP side ready, and U1 to U4 answered.
- Files: none. Follow [quickstart.md](./quickstart.md) steps 1 to 6 and checks V1 to V4.
- Acceptance: V1 to V4 pass; the roles needed beyond the quickstart list, the working `iap_tunnel` binding syntax and the working `--command` quoting are written back into quickstart.md and research.md.
- Constraints: no port 22 rule from `0.0.0.0/0`; no key file created; run from the owner's shell, not CI.

### S1. Constitution amendment 1.1.0 and docs (PR 1)

- Goal: make the exception legal before any workflow change.
- Files: `.specify/memory/constitution.md`, `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md`.
- Acceptance: the four bullets above are in; version 1.1.0 with the merge date; plan template's gate list mentions the exception row; README "How it runs" says one job may use another pinned image and that `vm-setup` does; CLAUDE.md "Every CI job" sentence matches. `tests/repo.sh` still passes unchanged.
- Constraints: no em dashes or filler; no real identifiers; docs use `GCP_*` names only.

### S2. Tests first (PR 2, parallel with S3)

- Goal: encode the rules so S4 cannot pass by accident.
- Files: `tests/repo.sh`, `tests/vm-setup.sh`.
- Acceptance: with the current `ci.yml` both scripts pass. Against fixture workflow text for each violation listed in the test plan, the matching check fails and prints which one. A line-based job-name tracker replaces the global `runs-on` versus `image:` count; dilu-runner digests still must all match; the gcloud image must be `@sha256:` pinned, appear once, and sit in the job named `vm-setup`.
- Constraints: bash builtins only (dilu-runner has no coreutils, `grep` or `sed`); keep the `ponytail` line-based note; fixtures live under `tests/fixtures/` as small text files and are not executed.

### S3. VM script (PR 2 or its own, parallel with S2)

- Goal: `scripts/vm/setup.sh` per the script contract.
- Files: `scripts/vm/setup.sh`.
- Acceptance: `bash -n` passes; `tests/vm-setup.sh` passes; every step checks state first; a failing step prints `vm-setup: failed <step> line <n>` and exits non-zero; no `set -x`, no `env` or `printenv`, no stdin read.
- Constraints: no secret, no network call in v1; no package install; one step (version marker) so the pipeline is provable; written for the VM's bash and `sudo`, not dilu-runner's.

### S4. Workflow job (PR 3, after S2 and S3)

- Goal: add `vm-setup` to `ci.yml` as sketched, with U6, U7 and U8 resolved at write time.
- Files: `.github/workflows/ci.yml`.
- Acceptance: `tests/repo.sh` and `tests/vm-setup.sh` pass; the job is skipped on a pull request; actions are pinned by SHA with the tag in a comment; the image digest is pinned with its tag in a comment.
- Constraints: smallest change to the workflow (keep the existing `test` job byte-identical); top-level `permissions` stays `contents: read`; `id-token: write` only in `vm-setup`; no `secrets.`; no `&`, `nohup` or `start-iap-tunnel`; the guard `if` is not optional.

### S5. Live proof and docs (PR 4 or in PR 3)

- Goal: V5 to V7 pass on real runs; README layout lists the new files.
- Files: `README.md`, `quickstart.md` notes.
- Acceptance: two dispatches show `unchanged` on the second; a dispatch from a non-`main` branch is skipped and, with the `if` removed on a test branch, refused by WIF; log inspected for identifiers and secrets.
- Constraints: delete any test branch afterwards; do not leave the `if` removed.

## Test plan (what qa runs)

Static, in dilu-runner on every PR:

| Check | File | Fails when |
|-------|------|-----------|
| Every job is pinned to dilu-runner, except `vm-setup` which is pinned to the gcloud image | `tests/repo.sh` | a job has no pin; any other job uses another image; the gcloud image is unpinned, duplicated or in another job |
| All dilu-runner digests match | `tests/repo.sh` | two differ |
| `id-token: write` only inside `vm-setup`; top level has none | `tests/repo.sh` | it appears elsewhere |
| No `secrets.` other than `BWS_ACCESS_TOKEN`; none inside `vm-setup` | `tests/repo.sh` | any |
| `vars.` only `GCP_*`, only inside `vm-setup` | `tests/repo.sh` | other name or other job |
| `vm-setup` has the `if` main guard, `needs: test`, concurrency group with `cancel-in-progress: false`, `timeout-minutes` at most 30 | `tests/repo.sh` | any missing |
| No `credentials_json`, `pull_request_target`, `strict-host-key-checking=no` or `StrictHostKeyChecking=no` anywhere in workflows | `tests/repo.sh` | present |
| Command line has `--tunnel-through-iap`, `--strict-host-key-checking=yes`, `--ssh-key-expire-after`, and no background operator | `tests/vm-setup.sh` | missing or present |
| Script has `set -euo pipefail`, no `set -x`, no `env` or `printenv` line, only `vm-setup:` echoes to fd 3 | `tests/vm-setup.sh` | otherwise |
| Third-party actions pinned to a 40-character SHA | `tests/repo.sh` | tag or branch ref |
| `bash -n` on all `*.sh` | `ci.yml` syntax step | syntax error |

Live, run by the VM job on `main` and by the owner: V1 to V7 in the quickstart. QA also reads one real run log for identifiers, secrets and a closed session.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Test job | Tests red | `needs: test` | VM job does not run | workflow text check |
| Auth | Ref or repo does not match the WIF condition | `auth` exits with a token-exchange error | Job fails; no VM contact | V5 |
| Auth | OIDC request variables missing in the container (U6) | `auth` error | Job fails; fix at S4 | first live run |
| Tunnel | VM stopped, wrong name or zone, firewall rule gone | gcloud error naming the instance or the tunnel | Job fails with a non-zero code | V3 |
| Tunnel | Role missing | permission-denied message | Job fails | V1 |
| SSH | Host key unknown or changed | ssh refuses | Job fails closed; owner inspects the VM | V4 |
| SSH | Connection hangs | `ConnectTimeout`, `ServerAliveInterval`, job timeout | Job fails at 15 minutes at most | workflow text check |
| Script | A step fails | ERR trap line and non-zero exit | Job fails; VM log has detail | `tests/vm-setup.sh` fixture, V2 |
| Script | Crash midway (VM reboot, SSH drop) | non-zero exit or 255 | Job fails; re-run converges the rest | V7 |
| Exit code | gcloud swallows the remote status (U1) | V2 | Fallback: `vm-setup: ok` sentinel | V2 |
| Concurrency | Two runs overlap | concurrency group | Second waits; newest pending kept | workflow text check |
| Key | Per-run OS Login key not removed | key still listed after 10 minutes | Expiry flag removes it; fallback cleanup step | V1 |
| Logs | Script prints a secret | review, lint | Blocked at PR by `tests/vm-setup.sh` rules; residual risk is human | `tests/vm-setup.sh` |
| Image | gcloud image tag moves or digest is pulled from the registry | pull failure | Job fails; repin | none (external) |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **The exit code did not reach the job and a failing script showed green.** Prevented by V2 before implementation and the `vm-setup: ok` sentinel fallback.
2. **The WIF condition was too loose and a branch or fork got VM root.** Prevented by `repository_id` plus the `refs/heads/main` condition, the job `if`, no `pull_request_target` (tested), and branch protection on `main`.
3. **A secret or identifier leaked in the public log.** Prevented by the `vm-setup:` only output rule, no `-x`, no secret in the job, and owner decision 3 accepting identifiers knowingly.
4. **The job could not run in the container: wrong uid for ssh, missing OIDC variables, node mismatch.** Caught on the first live run (U6, U7); the job sketch is a sketch until then. Keep the `test` job unchanged so a broken `vm-setup` never blocks CI for pull requests (it is skipped there).
5. **The host key check or role set blocks the job after a VM rebuild, or the VM is rebuilt and loses OS Login or guest attributes.** Prevented by writing the setup in quickstart as repeatable steps, failing closed with a clear message, and V6 and V4 as re-runnable checks.

## Invariants (qa turns these into property tests)

- I1. For any workflow file, every job's image is either the one dilu-runner digest or the single gcloud digest in the job named `vm-setup`.
- I2. For any workflow file, `id-token: write` occurs only in `vm-setup`.
- I3. For any workflow file, `secrets.X` implies `X` is `BWS_ACCESS_TOKEN` and the job is not `vm-setup`.
- I4. For any workflow file, `vars.X` implies `X` starts with `GCP_` and the job is `vm-setup`.
- I5. For any workflow event, the VM job runs only if the event is not a pull request and the ref is `refs/heads/main`.
- I6. For any two runs of `vm-setup`, their VM sessions do not overlap in time.
- I7. For any state of the VM, running the script twice yields the same state as running it once, and the second run prints no `changed`.
- I8. For any exit status of the script, the job result is success if and only if the status is 0.
- I9. For any run, no line of the job log from the script starts with anything other than `vm-setup:`.
- I10. For any run, the host key is verified or the connection is refused.
- I11. After any run, no ssh, gcloud or tunnel process from it survives the step, and its OS Login key expires within the configured time.

## feiyi-edge-cases checklist

- **Inputs**: Applies. The script takes no input, so empty and malformed input do not exist. The variables could be empty or have a trailing newline: `gcloud` fails with a named error, and `tests/repo.sh` does not read values. Unicode and NUL: N/A, the script is committed text and `bash -c "$(cat)"` cannot carry NUL, which a committed script never has. Size: the script must stay under the argument limit (about 2 MB); handled by `tests/vm-setup.sh` checking its size under 100 KB.
- **State**: Handled. First run on a fresh VM and re-run on a converged VM are both defined (S3 acceptance, V7). Crash midway: each step checks state first, so a re-run finishes the rest. Older-version data: the version marker file lets a later script migrate; v1 has nothing to migrate. Partial failure leaves earlier steps applied and the failing step named.
- **Time and concurrency**: Handled. Concurrency group with no cancel; `ConnectTimeout`, `ServerAliveInterval` and a 15-minute job limit bound every wait; the OS Login key expires in 10 minutes; the push event can arrive twice or out of order, and the idempotent script converges to the latest `main` because only the newest pending run is kept. Clock skew: WIF tokens last minutes; a skewed runner clock fails closed with an auth error. Daylight saving: N/A, no schedule.
- **Resources**: Handled. Image of about 241 MB pulled per run costs time, not disk on the VM; the VM log grows without bound, so the script must not append unbounded output (S3 constraint: rotate with the OS's logrotate config as a later step, or truncate when over a set size; open risk R3). The 1 GB limit applies to the dev machine, where nothing runs; on the target VM, v1 uses no memory beyond bash. A slow or down IAP, STS or Compute API fails the job and a re-run recovers.
- **Permissions and trust boundaries**: Handled and the main risk. Only `main` commits can mint credentials; the identity can reach one VM; it is root there. The client trusts the host key only through guest attributes. Variables come from the repository and are trusted; an attacker who can edit them can already edit the workflow. Fork pull requests get no OIDC token and the job is skipped.
- **UI**: N/A. There is no screen; the job log is the only surface, and its states are queued, running, passed, failed and skipped.

## Assessments from the lead

The lead did not hand over a devops infrastructure assessment or a security assessment with this brief. The engineering manager's own notes stand in until they arrive, and the plan must be amended if either one contradicts them.

**Infrastructure (EM notes).** One firewall rule, one service account, one WIF pool and provider, a few IAM bindings and two metadata keys on the VM, five repository variables. No new running cost is expected (IAP forwarding, WIF and OS Login are free per the research, medium confidence); Cloud NAT is a cost only if the VM needs egress and has no external IP. The VM job pulls a large image each run; GitHub-hosted minutes are free for public repositories.

**Security (EM notes).** Strong points: no long-lived key, repository ID and branch locked, no public port 22, per-run key that expires, host key verified. Weak points: the identity is root on the VM; whoever merges to `main` runs as root; the log is public and unmasked; the third-party `auth` action runs with an OIDC token (pinned by SHA). Required controls folded into the steps: branch protection on `main`, no `pull_request_target`, job `if` guard, no `secrets.` in the job, output allowlist in the script, SHA pins.

## Rollout and rollback

Rollout: S0 by the owner; S1 to S4 as separate pull requests; S5 proves it live. Until S4 merges nothing in CI touches GCP. After S4, the first push to `main` runs the job; if it fails, `test` is unaffected.

Rollback: revert the S4 pull request to stop CI contact with the VM (the quickstart setup can stay). To revoke access fully, remove the repository variables, delete the WIF provider, and remove the IAM bindings and firewall rule. OS Login keys expire in 10 minutes. The constitution amendment can stay or be reverted separately; reverting it while `vm-setup` exists makes `tests/repo.sh` fail, so revert the workflow first.

## Unverified items that block implementation

U1 (exit code through gcloud and IAP), U2 (`--command` quoting), U3 (host key verification), U4 (exact roles and the instance-level binding syntax), U7 (container uid for ssh), U8 (image path, tag and digest), U6 (OIDC in container). U1 to U4 are checked by the owner in S0. U6 and U7 only show on the first live run, so S4 must treat the job sketch as provisional. Full table in research.md.

## Open risks

- R1. Root on the VM from `main`: mitigated by branch protection, not removable under the owner's goal.
- R2. A cloud-side change (VM rebuilt, firewall edited, metadata reset) stops the job until the owner repeats a quickstart step. The job fails closed.
- R3. `/var/log/vm-setup.log` grows each run. Decide log rotation when the real script lands.
- R4. Live acceptance criteria rely on the job itself being the test. A regression that skips the job is caught only by the static workflow checks.
- R5. gcloud's behaviour may change between image versions; the digest pin freezes it, and a repin is a deliberate change.
- R6. IAP TCP forwarding pricing is stated with medium confidence in the research.
