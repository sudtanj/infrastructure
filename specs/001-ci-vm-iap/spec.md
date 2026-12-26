# Feature Specification: CI presetup on the GCP VM over IAP SSH

**Feature Branch**: `001-ci-vm-iap`

**Created**: 2026-12-26

**Status**: Draft (assessment only: no setup, no implementation, no tasks)

**Input**: User description: "find a way for the ci to connect to my gcp vm and run some presetup idempotent bash script on close the ssh iap connection", without exposing the SSH port to the internet, using the GCP CLI. "Please assess the best way to do it first using speckit. I don't need you to do any setup."

## Who and why

The owner runs one GCP Compute Engine VM and wants it converged to a known state by CI, so that a fresh or drifted VM needs no manual login. The CI job connects to the VM, runs a presetup bash script that is safe to run any number of times, and closes the connection when the script ends. The VM must not accept SSH from the internet, and the repository and GitHub must not hold a GCP key. The one service account key lives in Bitwarden.

This document covers what the owner gets and how it is judged. The mechanism (IAP tunnel, OS Login, a service account key from Bitwarden) is chosen in [plan.md](./plan.md) and [research.md](./research.md). The owner named IAP and the GCP CLI, so they appear here as fixed constraints.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Converge the VM on every merge (Priority: P1)

After a commit lands on `main` and the tests pass, CI opens an IAP-tunnelled SSH session to the VM, runs the presetup script, reports its exit status as the job result, and closes the session.

**Why this priority**: This is the whole feature. Without it nothing else has value.

**Independent Test**: Push a commit to `main` with a script that writes a marker and exits 0. The run is green and the marker exists on the VM. The failing case (a script that exits 7) is tried only from the owner's own shell, never as a push to `main` (quickstart V2).

**Acceptance Scenarios**:

1. **Given** green tests on `main` and a reachable VM, **When** the workflow runs, **Then** the script runs on the VM as root and the job passes only if the script exits 0.
2. **Given** the script exits non-zero, **When** the job ends, **Then** the job fails and the log names the failing step.
3. **Given** the script ends, **When** the step returns, **Then** no SSH or tunnel process from this run is left open.

---

### User Story 2 - Re-run safely (Priority: P1)

The owner re-runs the job, or two merges land back to back. The script converges to the same state each time and two runs never execute on the VM at once.

**Why this priority**: The owner asked for an idempotent script. A script that breaks on the second run makes every re-run a risk.

**Independent Test**: Run the job twice in a row. The second run reports every step as unchanged and exits 0. Start two runs together and confirm the second waits.

**Acceptance Scenarios**:

1. **Given** the VM was already converged, **When** the job runs again, **Then** each step reports "unchanged" and the VM state is identical.
2. **Given** a run is in progress, **When** another is triggered, **Then** it waits and does not start a second session until the first ends.
3. **Given** a run failed halfway, **When** the job is re-run, **Then** the script finishes the remaining steps.

---

### User Story 3 - Nothing exposed (Priority: P1)

The owner keeps port 22 closed to the internet, keeps the GCP key only in Bitwarden (never in GitHub or the repository), and gives the key the least access that works.

**Why this priority**: Exposure and a leaked key are the risks the owner named. The owner chose a service account key over Workload Identity Federation so a moved or new repository can reuse it with no GCP change; that makes the key's handling part of the feature.

**Independent Test**: List the effective firewall rules and confirm none opens tcp:22 to the internet. Search the repository and its CI secrets for a service account key. Trigger the job from a pull request and from a non-`main` ref and confirm neither receives the Bitwarden token.

**Acceptance Scenarios**:

1. **Given** the setup is done, **When** firewall rules are listed, **Then** tcp:22 is allowed only from the IAP range.
2. **Given** a pull request from a fork or branch, **When** CI runs, **Then** the VM job is skipped, and a forced run from another ref cannot read the Bitwarden token.
3. **Given** the repository and CI settings, **When** they are searched, **Then** the only CI secret is `BWS_ACCESS_TOKEN` and no GCP key exists outside Bitwarden.
4. **Given** the key is suspected leaked, **When** the owner follows the revocation runbook, **Then** the key stops working and a new one is in use within one working session.

---

### User Story 4 - Safe public logs (Priority: P2)

The repository is public, so the job log is public. The script's output in that log shows no secret, and the key is masked.

**Why this priority**: The VM job has no `dilu-env`, so the guard is the secrets action's masking, explicit masks for derived values, and the script's output rule.

**Independent Test**: Read the log of a run. Every line the script wrote is a progress line, and no secret or key text appears anywhere in the log.

**Acceptance Scenarios**:

1. **Given** a run, **When** the log is read, **Then** the script's own output holds only step lines, with no command output or environment dump. Lines printed by the connection tools themselves are outside the script's control; identifiers in them are masked where possible and the rest is accepted (owner decision 3).
2. **Given** the script needs a secret, **When** it runs, **Then** the VM fetches that secret itself and CI never carries it.
3. **Given** the key is loaded, **When** the log is read, **Then** no line of the key JSON appears.

---

### User Story 5 - Set up and rotate without guesswork (Priority: P2)

The owner runs one idempotent bootstrap script in Google Cloud Shell for a project, zone and VM. It prepares GCP, creates the key and says where to put it. The owner can run it again for a new VM, rotate the key on a schedule, and move the pipeline to another repository.

**Why this priority**: Setup by hand is the likeliest place to leave port 22 open or a key lying around.

**Independent Test**: Run the bootstrap twice for the same VM. The second run creates nothing. Run it for a second VM and confirm only the VM-specific pieces are added.

**Acceptance Scenarios**:

1. **Given** a prepared VM, **When** the bootstrap runs again, **Then** it creates nothing and exits 0.
2. **Given** a new VM and zone, **When** the bootstrap runs with them, **Then** it tags the VM, turns on OS Login and binds the instance-level roles for it, and reuses the existing service account and firewall rule.
3. **Given** a new repository, **When** the owner adds the token secret, the job and the script, **Then** the pipeline works with no GCP change.

### Edge Cases

- The stream drops partway through the script: nothing runs from a cut copy, and a missing `ok` line fails the job.
- GitHub cancels or times out the job while the script runs: the script keeps running on the VM, a later run exits as busy, and the remote time limit ends it.
- The VM is stopped or deleted: the job fails with a tunnel or instance error and does not retry forever.
- The tunnel connects but SSH hangs: the job times out at a set limit.
- The VM's host key changes (rebuilt VM): the job fails closed and does not trust the new key silently.
- The script reads stdin: it must not consume the rest of its own source.
- The VM has no internet egress: steps that download fail with a clear step name.
- `workflow_dispatch` from a branch other than `main`: the job is skipped, and the Environment refuses to release the token.
- The OS Login key from a run outlives the run: it expires on its own.
- The IAP session drops after one hour idle: the job limit is below that.
- GitHub drops or fails to deliver the push event: the next push converges the VM.
- The organisation blocks service account key creation: the bootstrap stops with a clear message and the owner decides (owner decision 13).
- The key was rotated in GCP but not yet in Bitwarden, or the reverse: the job fails at authentication with its own message.
- Bitwarden is unreachable: the secrets step fails and nothing reaches GCP.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: CI MUST run a presetup script on the VM over an IAP-tunnelled SSH session started with the GCP CLI.
- **FR-002**: The job MUST pass only if the session exits 0 and the script's last line `vm-setup: ok` appears in its output; a non-zero status, or a missing line, fails the job. A script cut short by a dropped stream MUST NOT run any statement or pass.
- **FR-003**: The session MUST close when the script ends, on success and on failure, and MUST leave no background tunnel.
- **FR-004**: The script MUST be idempotent: a second run on a converged VM changes nothing and exits 0.
- **FR-005**: The VM MUST NOT accept SSH from the internet; port 22 is reachable only through IAP.
- **FR-006**: CI MUST authenticate to GCP with a service account key held only in Bitwarden under the name `GCP_SA_KEY`, loaded at run time with the machine account token. The key MUST NOT appear in the repository, in GitHub secrets or variables, or in any log.
- **FR-007**: CI MUST hold no secret other than `BWS_ACCESS_TOKEN`. In the VM job it MUST be readable only by the step that loads the Bitwarden secrets. The project ID, zone and VM name come from Bitwarden (`GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`); no GitHub variable is needed.
- **FR-008**: The VM job MUST run only on `main` (push or manual), only after the tests pass, and MUST be skipped for pull requests.
- **FR-009**: Two script executions MUST NOT overlap on the VM, even when GitHub cancelled or timed out the earlier run (which does not stop a remote script); a busy VM fails the later run loudly. A running script MUST NOT be cancelled by a newer run, and every execution MUST end within a fixed time on the VM itself.
- **FR-010**: The client MUST verify the VM's host key and fail if it cannot.
- **FR-011**: The script's own output in the public log MUST be limited to progress lines and MUST NOT include secret values. Every value loaded from Bitwarden MUST be masked before first use, and the job MUST NOT upload artifacts.
- **FR-012**: The job MUST stop after a fixed time limit.
- **FR-013**: The service account MUST hold only these: the tunnel role and the admin-login role on this one VM, and a custom role on the VM with `compute.instances.getGuestAttributes` that `dilu-gcp-ssh` needs. It MUST NOT hold any role at project level except the conditional tunnel role.
- **FR-014**: The change MUST update the constitution, templates and README it contradicts, and `tests/repo.sh` MUST keep enforcing the rules that remain.
- **FR-015**: Push access to `main` and possession of the key or the token are each root on the VM, so `main` MUST be protected by a ruleset (pull request and passing `test` required, no force push, no deletion, no bypass), and the token MUST be released only to a job on `main`.
- **FR-016**: A dropped tunnel before the script starts MUST be retried a bounded number of times; a failure after the script started MUST NOT be retried. Authentication, tunnel and script failures MUST produce distinct messages.
- **FR-017**: One idempotent bootstrap script, run from the owner's shell with a VM name and zone, MUST prepare GCP for that VM, and MUST check before each create. It MUST NOT print the key.
- **FR-018**: The key MUST be rotated at least every 90 days and on any suspected leak, by documented runbooks that need no repository change.
- **FR-019**: Moving the pipeline to another repository MUST need no GCP change.

### Key Entities

- **VM**: the one Compute Engine instance, identified by project, zone and name.
- **CI identity**: the service account `ci-deploy`, with access to the VM only, and its JSON key.
- **Bitwarden secrets**: `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, readable by a machine account scoped to them.
- **Presetup script**: a bash file in the repository, streamed to the VM and run as root.
- **Bootstrap script**: a bash file run by the owner, outside CI.

## Acceptance Criteria

Each row maps to a test in the implementation. "Static" tests are bash scripts in `tests/` run in dilu-runner. "Live" checks can only run against the real VM and are performed by the VM job itself or by the owner commands in [quickstart.md](./quickstart.md).

| ID | Criterion | Test |
|----|-----------|------|
| AC-001 | A green push to `main` runs the script on the VM and the job passes only when the session exits 0 and the `vm-setup: ok` line appears | Live: VM job; exit-code smoke (quickstart V2, owner's shell); text check of the job's sentinel test in `tests/vm-setup.sh` |
| AC-002 | No ingress rule, effective on the VM, allows tcp:22 from the internet | Live: owner command (quickstart V6). Not in CI, see Gaps |
| AC-003 | Two consecutive runs: the second reports every step unchanged | Live: two dispatches (quickstart V7); static: each step prints `changed` or `unchanged` |
| AC-004 | The only `secrets.` reference in the workflows is `BWS_ACCESS_TOKEN`, in the VM job only on the step that loads Bitwarden secrets; `credentials_json` is set only from the Bitwarden-loaded key; no `vars.` and no key text in any file | Text check: `tests/repo.sh` |
| AC-005 | The VM job is skipped for pull requests and guarded to `main`; the token is released only through the Environment's branch rule | Text check: `tests/repo.sh` checks the guard and `environment: vm`; live: dispatch from a branch (quickstart V5) |
| AC-006 | The VM job has a concurrency group with `cancel-in-progress: false`; after `umask 077` the script takes `flock -n` and exits 75 when busy; the remote command runs under `timeout -k 10 840` | Text checks: `tests/repo.sh`, `tests/vm-setup.sh`; live: overlapping dispatches (quickstart V7) |
| AC-007 | No `&`, `start-iap-tunnel` or `nohup` in the job; the session key expires on its own | Text check: `tests/vm-setup.sh` |
| AC-008 | The script has `set -euo pipefail`, no `set -x`, no `env` or `printenv`, and writes to the CI channel (file descriptor 3) only lines starting `vm-setup:`. This covers the script's own output, not gcloud's or ssh's | Text check: `tests/vm-setup.sh` |
| AC-009 | No `StrictHostKeyChecking=no` and no `--strict-host-key-checking=no` anywhere | Text check: `tests/repo.sh` |
| AC-010 | There is no `id-token` permission in any workflow; the second image is digest-pinned and allowed only for the VM job; the secrets action and the auth action are pinned by SHA; the VM job has no artifact upload | Text check: `tests/repo.sh` |
| AC-011 | Auth failure, tunnel failure and script failure each fail the job with a distinct message | Live: induced failures (quickstart V3, V4, V9) |
| AC-012 | The VM job sets `timeout-minutes` below the one-hour IAP idle limit | Text check: `tests/repo.sh` |
| AC-013 | `bash -n` passes on every script, including the VM script and the bootstrap | Static: `ci.yml` syntax step |
| AC-014 | The script is only `main() { ... }` plus a last line `main "$@"`, under 64 KB; any copy cut inside `main` is a syntax error | `tests/vm-setup.sh`: structure check and a parse of truncated copies |
| AC-015 | The ruleset on `main` and the Environment `vm` exist as specified | Live: owner commands (quickstart V8, checked again in plan step S7); `tests/repo.sh` checks `environment: vm` in the job text |
| AC-016 | Values from Bitwarden reach the shell only as quoted environment variables, and the key reaches `auth` only through `credentials_json` | Text check: `tests/repo.sh` |
| AC-017 | Retry happens only on exit 255 or an IAP 4xxx error before the script's `start` line, at most 3 attempts | Text check: `tests/vm-setup.sh`; live: V3 |
| AC-018 | The bootstrap with fewer than three positional arguments or an unknown flag prints usage and exits 2 before calling `gcloud`; with a stub `gcloud` reporting everything present it makes no create or write call; it writes a new key as one line to `gcp-sa-key.json` at the repo root (gitignored) and never prints it on stdout or stderr; it stops before `keys create` if that file already exists; the owner deletes the file after the upload to Bitwarden; it checks before each create | `tests/bootstrap.sh`: behaviour tests against a stub, plus text checks. The stub does not prove what real GCP does; quickstart V10 runs it twice for real |
| AC-019 | The key does not appear in any log line of a run | Live: read one run log (quickstart V9); depends on unverified U16 |
| AC-020 | Rotation and revocation runbooks exist and work: after rotation the old key is deleted and a run passes; after revocation a run fails at authentication | Live: owner commands (quickstart V9) |

The grep-style checks above prove that a file says something, not that the job behaves that way. The behaviour is proven by the live checks.

### Gaps against Principle V

AC-001, AC-002, AC-003, AC-005 (live half), AC-011, AC-015, AC-019 and AC-020 need a real VM or real Bitwarden and cannot run inside dilu-runner on a pull request. The plan covers each with a text check on the workflow plus a live check that the VM job itself performs on `main`, or that the owner runs. AC-002 has no CI check, because that would grant the CI identity a firewall read role; the owner decides in item 8 below.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: A merged change reaches the VM and its result shows in the job within 10 minutes for a script that takes under 5 minutes.
- **SC-002**: Zero firewall rules allow tcp:22 from the internet on the VM's network.
- **SC-003**: Zero GCP credentials exist in GitHub or in the repository; the one key lives in Bitwarden and is younger than 90 days.
- **SC-004**: Ten consecutive runs on a converged VM report all steps unchanged and exit 0.
- **SC-005**: No secret value, and no line of the key, appears in any job log of this workflow.
- **SC-006**: Moving the pipeline to a new repository takes three additions (the token secret, the job, the script) and no GCP command.

## Non-Goals

- Doing any GCP setup now. This work only assesses and plans; the owner runs the setup later.
- Opening port 22 to the internet, even for a short time or a narrow range.
- Workload Identity Federation. The owner chose a key (see research option 1b); WIF stays documented as the alternative.
- A GCP key in GitHub secrets, GitHub variables, repository files or any log. The one key lives in Bitwarden.
- Managing more than one VM from the same pipeline run, or a fleet. The bootstrap can prepare another VM, and a later spec wires it into CI.
- The real content of the presetup script. The first implementation ships a minimal skeleton that proves the pipeline; the owner's real tasks come in later specs.
- Bitwarden access from the VM, and secret handling on the VM. A later spec covers it if the script needs secrets.
- Configuration management tools (Ansible and similar), and VM Manager OS policies.
- Notifications beyond GitHub's own failed-run mail.

## Owner Decisions

Only the owner can settle these. Each has a recommended default; the plan assumes the default. Item 2 was decided by the owner and is recorded here.

1. **Constitution amendment (MINOR, 1.1.0; reverted in 1.2.0 when the job moved to dilu-runner with `dilu-gcp-ssh`).** Allow one non-dilu-runner job image with a Complexity Tracking row (that job reads only `BWS_ACCESS_TOKEN`, on the step that loads Bitwarden secrets), and require masking and an output rule in jobs without `dilu-env`. No change to Principle II is needed. Default: approve. Without it the feature cannot ship, because Principle I forces every job into dilu-runner and dilu-runner has no `ssh` or `gcloud`.
2. **Authentication (decided by the owner).** A service account JSON key in Bitwarden, loaded with `dilu-env` and used by `dilu-gcp-ssh` (earlier design: `bitwarden/sm-action` and `google-github-actions/auth`). Not WIF. Reason given: a moved or new repository reuses it with no GCP change. Consequence the owner accepts: the key is long-lived, GCP cannot tell which repository or branch holds it, and whoever holds the key or the token is root on the VM (plan R1).
3. **Public identifiers in logs.** The project ID, zone and VM name come from Bitwarden and are masked by the secrets action. The job cannot mask the VM's numeric instance ID (it appears in known_hosts lines), the OS Login user name `sa_<number>`, the service account email (it sits inside the key, not as its own secret), or resource paths that gcloud prints in some errors in forms the masks miss. Default: accept those. None of them opens access.
4. **Trigger.** Default: every push to `main` after tests pass, plus manual dispatch. Alternative: only when `scripts/vm/**` changes.
5. **IAM scope.** Default: the tunnel and admin-login roles bound on the one instance, plus `roles/compute.viewer` at project level (read-only). Fallback to project-level login roles only if the live smoke shows the instance-level binding is not enough.
6. **Host key verification.** Default: enable guest attributes on the VM so gcloud can verify its host key, and fail closed if it cannot. Alternative (not recommended): turn host key checking off.
7. **VM egress and external IP.** Say whether the VM has an external IP or Cloud NAT. Default: keep the external IP the VM has now and rely on the firewall to close port 22 (the IAP rule is scoped by a target tag, and `default-allow-ssh` is deleted by the owner after the bootstrap lists it). Remove the external IP only together with Cloud NAT if the VM needs egress. The first script makes no network calls. If the script later needs the internet and the VM has no egress, Cloud NAT costs about $1/month plus an IP (unverified).
8. **A firewall check in CI.** Default: no. It needs an extra read role on the CI identity. The owner runs the check from the quickstart instead.
9. **VM operating system.** Say which image the VM runs. Default assumption: a Debian or Ubuntu LTS image with bash, sudo and OS Login support. Another distro changes the script, not the pipeline.
10. **Smoke runs.** The plan needs a few one-off live checks before implementation (see plan, "Unverified items that block implementation"). Default: the owner runs them from their own shell after the bootstrap, since the owner has `gcloud` and the agent has no GCP access.
11. **Job image.** Default: the digest-pinned `google-cloud-cli` slim container. The first spike in the plan tries the bare hosted runner (no container), which avoids a container problem but has an unpinned image. If the spike works, the owner picks between the two.
12. **Ruleset and Environment on `main`.** Default: create both before the first live run, and hold `BWS_ACCESS_TOKEN` as a secret of the Environment `vm`, released only to jobs on `main`. They are required, because without them any same-repository branch workflow could read the token and load the key. Turning on OS Login also disables existing metadata SSH keys on the VM, so the owner confirms their own login role first (quickstart step 0).
13. **Organisation policy on key creation.** `iam.disableServiceAccountKeyCreation` may block the key, and new organisations enforce it by default (projects with no organisation are not affected). Default: the owner checks first (quickstart step 1). If it blocks, the owner either grants a project-level exception or the plan reverts to WIF.
14. **Key age.** Default: rotate every 90 days. The owner may choose shorter. There is no automatic expiry; a calendar reminder is the control.
15. **Machine account.** Default: a Bitwarden machine account used only by this pipeline, with read access to only the four secrets.

## Assumptions

- One VM, one zone, one project. The VM runs a Linux image that supports OS Login.
- The owner has `gcloud` and project-owner rights to run the bootstrap, and admin rights on the repository.
- The repository stays public and its default branch stays `main`.
- GitHub-hosted `ubuntu-24.04` runners can reach Google's IAP endpoint and Bitwarden.
- IAP TCP forwarding has no usage charge (medium confidence in the research; verify on the billing page).
- The first script is a skeleton. Idempotency of later real tasks is the script author's job and is reviewed per script.
