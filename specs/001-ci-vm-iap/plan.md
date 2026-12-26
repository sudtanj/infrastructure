# Implementation Plan: CI presetup on the GCP VM over IAP SSH

**Branch**: `001-ci-vm-iap` | **Date**: 2026-12-26 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: assessment and plan only. Nothing here was built or run, no GCP setup was done. Implementation starts after the owner answers the open decisions in the spec and the blocking unverified items below are cleared. `tasks.md` is generated from this plan by `/speckit-tasks` and marks the tasks only the owner can do.

## Summary

CI opens an SSH session to the VM through Google's IAP tunnel with `gcloud compute ssh --tunnel-through-iap`, streams a presetup bash script to `sudo`, and ends the session. The job passes only if the remote exit status is 0 and the script's last line `vm-setup: ok` appeared. The job gets its GCP credential from Bitwarden: `bitwarden/sm-action`, using only `BWS_ACCESS_TOKEN`, loads a service account JSON key (`GCP_SA_KEY`) plus `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`, and `google-github-actions/auth` takes the key through `credentials_json`. This is the owner's decision, made so a moved or new repository reuses the setup with no GCP change; Workload Identity Federation was the original recommendation and stays documented as the fallback. The step runs in a new job `vm-setup` in `ci.yml`, in the digest-pinned slim Google Cloud CLI image, because dilu-runner has neither `gcloud` nor `ssh`. That breaks constitution Principle I and loosens how Principle III is met; a proposed MINOR amendment and Complexity Tracking handle both. Principle II holds; the amendment only tightens its machine account wording. The amendment also adds Principle VI, "Public Repository, Security First", which keeps real identifiers and secrets out of every tracked file and drives how the plan handles Bitwarden secret IDs (U15). A one-time, idempotent `scripts/gcp/bootstrap.sh`, run from the owner's shell, prepares GCP for a VM and creates the key.

The honest cost of the key: GCP no longer checks which repository or branch is calling. Whoever holds the key, or the Bitwarden token that releases it, is root on the VM until the key is revoked. The controls are on the GitHub and Bitwarden side (R1).

## Technical Context

**Execution Environment**: job `vm-setup` runs in `google-cloud-cli` slim, pinned by digest (Complexity Tracking). Every other job stays in `docker.io/sudtanj/dilu-runner` pinned by digest. The VM script runs on the VM under its own bash and `sudo`. The bootstrap script runs in the owner's Google Cloud Shell, not in CI. First spike in S5: try the job on the bare hosted runner with no `container:`, which avoids the container problems U6 and U7 (see research D3).

**Language/Version**: bash. The VM script targets the VM's bash (version unknown; keep to bash 4 features). The bootstrap targets the owner's bash and uses only bash builtins and `gcloud`, so a stub `gcloud` lets dilu-runner test its logic. CI-side tests target dilu-runner's bash 5.3 builtins.

**Secrets**: `BWS_ACCESS_TOKEN` only, held as a secret of the Environment `vm` and read by one step of the VM job. Bitwarden keys read by that step: `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`. No `dilu-env` in the job.

**Primary Dependencies**: `bitwarden/sm-action` and `google-github-actions/auth`, both pinned by commit SHA; `actions/checkout` (already pinned in `ci.yml`); the gcloud image's `gcloud`, `ssh`, `grep`, `tee`. On the VM: `flock` and `timeout` (unverified on the owner's image). On the GCP side: IAP, OS Login and Compute APIs.

**Storage**: N/A. The script keeps its log at `/var/log/vm-setup.log` on the VM and its lock at `/run/vm-setup.lock`.

**Testing**: bash tests in `tests/repo.sh`, `tests/public.sh`, `tests/vm-setup.sh` and `tests/bootstrap.sh`, run by the `test` job in dilu-runner. Most checks read workflow or script text; they catch regressions in what the files say and do not prove how the job behaves. Two checks run code: a parse of truncated copies of the VM script, and the bootstrap against a stub `gcloud`. Live checks are the VM job itself and the owner checks V1 to V10 in [quickstart.md](./quickstart.md).

**Target Platform**: GitHub Actions on `ubuntu-24.04` with a job container; the target VM is Linux with OS Login.

**Project Type**: CI workflow plus two bash scripts.

**Performance Goals**: a run ends in under 10 minutes for a script under 5 minutes (SC-001).

**Constraints**: remote script limit 840 seconds, job limit 15 minutes, both below IAP's one-hour idle drop; one session at a time; the script is capped at 64 KB because it travels as one command argument (Linux allows 128 KB per argument, MAX_ARG_STRLEN); the dev machine has 1 GB, so nothing in this plan needs a build there. The image is about 241 MB compressed and is pulled on every run.

**Scale/Scope**: one VM in CI, one zone, one script, one job. The bootstrap can prepare more VMs.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-checked after Phase 1 design.*

### Before research

| Gate | Result |
|------|--------|
| I. Every job in dilu-runner by digest | FAIL for the new job: it needs `gcloud` and `ssh`, which dilu-runner lacks and cannot hold within its size budget |
| I. Tools beyond the image justified in Complexity Tracking | Pending: rows added below |
| I. Secrets through `dilu-env`, token on the step only | FAIL for the VM job: no `dilu-env`. The token is set on the one step that loads Bitwarden secrets |
| II. One CI secret, all else from Bitwarden | PASS: `BWS_ACCESS_TOKEN` is the only secret; the key and the settings are Bitwarden secrets |
| III. Nothing private in public logs | AT RISK: no `dilu-env` masking in the VM job; guarded by `sm-action` masking (unverified for multiline) and script output rules |
| IV. Simplicity | Watch: second image, second secrets action, second test allowlist, Environment, bootstrap script; each has a Complexity Tracking row |
| V. Every acceptance criterion has an automated test | PARTIAL: live criteria cannot run in dilu-runner; see spec Gaps |
| V. `tests/repo.sh` stays green | Needs a change to allow the one exception, in the same pull request |

### After design

| Gate | Result |
|------|--------|
| I | Handled by amendment 1.1.0 (below) and Complexity Tracking. After the amendment: PASS, with `tests/repo.sh` allowlisting the gcloud image for the job named `vm-setup` only and allowing `BWS_ACCESS_TOKEN` there only on the `sm-action` step |
| II | PASS; the amendment makes the machine account MUST be read-only and scoped (SHOULD before): no GitHub variables, one secret, and the four values and the key live in Bitwarden |
| III | PASS by design with a named residue. `sm-action` masks what it loads; the key is stored on one line to keep masking exact; the job uploads no artifacts; the script prints only `vm-setup:` lines of its own. The residue is listed in research D8 and accepted in owner decision 3. Whether multiline masking works is unverified (U16), so V9 reads a real log before the pipeline is trusted |
| IV | PASS with rows: second image, secrets action, key, Environment, bootstrap, second test script. Each is the smallest thing that meets the spec |
| VI (new) | PASS with one owner-recorded exception: the four Bitwarden secret IDs in `ci.yml` (U15, see Public repository section). Everything else uses placeholders; `tests/public.sh` enforces it |
| V | PASS with a stated gap: eight criteria have a live half. Each has a text check on the workflow plus a live check run by the job on `main` or by the owner. The amendment's Principle V line makes this explicit |

### Proposed amendment (constitution 1.1.0, MINOR; not applied here)

The constitution is not edited by this plan. The first implementation pull request edits it, explains the reason, and updates templates and docs in the same change (Governance). Principle II gets one wording change (below).

- **Principle I**, new bullet: "A job MAY run in another image only when it needs a tool dilu-runner cannot hold. The image MUST be pinned by digest, the feature's `plan.md` Complexity Tracking MUST name the tool and the image, and `tests/repo.sh` MUST allowlist the image by job name. Such a job has no `dilu-env`. It MAY read only `BWS_ACCESS_TOKEN`, set on the single step that loads Bitwarden secrets with `bitwarden/sm-action` pinned by commit SHA, and it MUST read every other secret and setting from Bitwarden. After that step, only `google-github-actions/auth` and the job's own `run` steps may follow; no other third-party action."
- **Principle III**, new bullet: "A job without `dilu-env` MUST load secrets with an action that masks them, and a real log MUST be read once to confirm it. It MUST mask any value it derives, MUST NOT upload artifacts, and its scripts MUST limit what they print and MUST NOT print secrets or the environment. It MUST NOT use `--log-http`, `--verbosity=debug` or `ssh -v`."
- **Principle II**, wording: "Each pipeline MUST use its own machine account, read-only and scoped to the secrets the job needs." (SHOULD and "the Bitwarden projects it needs" before.)
- **Principle V**, new bullet: "A criterion that needs live infrastructure MAY be tested by a workflow job that runs on `main`, provided a test in `tests/` checks the workflow text that guards it."
- **Principle V**, second new bullet: "`tests/public.sh` enforces Principle VI on tracked files. It MUST stay green." Commit messages and pull request text are outside what a test in the image can read; reviewers check them (Governance).
- **Principle VI**, new (text below).
- **Principle VII**, new (text below), at the owner's request. For `vm-setup` it favours the bare-runner spike (no 241 MB image pull per run) and `needs: test` so a red test run skips the VM job.
- Version line: `1.1.0`, `Last Amended` set to the merge date.
- Same change: `.specify/templates/plan-template.md` (Execution Environment paragraph and the Constitution Check gate list), `CLAUDE.md` ("Every CI job" sentence), `README.md` (How it runs, Layout).

Principle VI and VII text, as the amendment adds it:

```text
### VI. Public Repository, Security First

- This repository is public. Anyone can read every tracked file, commit message, pull request and log.
- A secret, credential, key, token, password, private IP address or personal email address MUST NOT be
  hardcoded in any tracked file, including docs, tests, fixtures and commit messages.
- Real identifiers (project ID, project number, VM name, Bitwarden secret IDs, account emails) MUST
  also stay out, unless the feature's plan.md justifies each one in Complexity Tracking. Docs, tests
  and fixtures use placeholders.
- Every change MUST consider its security impact, and when options differ the choice defaults to the
  safer one.
- Only an explicit owner instruction overrides this principle, and only for identifiers, never for
  a secret, key or token. The owner records it in a commit or review from their own account, or in
  the plan: the instruction quoted, and the identifiers it covers.

Rationale: a public repo leaks whatever it holds, forever, in its history. Keeping values out is
cheaper than rotating them.

### VII. Lean, Fast Runs

- Every CI run MUST use as little time, compute, memory, network and storage as it can, and run
  only the steps it needs.
- A run MUST reuse work where it can: cache dependencies, tool downloads and build layers with a
  cache keyed on the inputs that change them, and skip work whose inputs did not change.
- A cache MUST NOT hold a secret, a credential or anything Principle VI keeps out, and a cache miss
  MUST still produce a correct run.
- Jobs that do not depend on each other run in parallel; jobs that do use `needs:`. Every job sets
  `timeout-minutes`.
- The `tests/` scripts never skip: no path filter or condition hides a check. A job that holds
  secrets for live infrastructure restores no cache.
- A change that makes a run slower or heavier MUST say why in its plan or pull request.

Rationale: CI minutes, runner memory and the owner's wait are all finite, and waste repeats on
every push.
```

- Governance gets one line: reviewers MUST check pull request text and commit messages against Principle VI.
- The Principle I bullet on `dilu-env` stays as is for every job in dilu-runner. The owner's shell is not a CI job, so Principle I does not apply to `scripts/gcp/bootstrap.sh`; it follows Principles II to V.

## Project Structure

### Documentation (this feature)

```text
specs/001-ci-vm-iap/
├── plan.md              # this file
├── research.md          # options table, decisions D1 to D11, unverified items
├── quickstart.md        # owner setup, live checks V1 to V10, rotation, revocation, moving repos
├── checklists/requirements.md
└── spec.md
```

`data-model.md` is skipped: the only data is four Bitwarden secrets and one script, described under Interfaces. `contracts/` is skipped for the same reason. `tasks.md` is deferred to `/speckit-tasks`.

### Source Code (repository root)

```text
.github/workflows/ci.yml        # add workflow_dispatch trigger and the vm-setup job
scripts/vm/setup.sh             # new: idempotent presetup script, runs on the VM
scripts/gcp/bootstrap.sh        # new: idempotent GCP preparation, runs in the owner's shell
tests/repo.sh                   # change: allow the one second image, add guards
tests/public.sh                 # new: Principle VI scan of tracked files, bash builtins only
tests/vm-setup.sh               # new: checks on the VM script and the job text
tests/bootstrap.sh              # new: stub-gcloud behaviour tests and text checks
.specify/memory/constitution.md # amend to 1.1.0
.specify/templates/plan-template.md
CLAUDE.md
README.md
```

**Structure Decision**: the repository's default layout (`scripts/<area>/`, `tests/<feature>.sh`, workflows). The VM script lives in `scripts/vm/`, the bootstrap in `scripts/gcp/`. No new top-level directory.

## Architecture decision

Use IAP SSH with OS Login, authenticated by a service account key held in Bitwarden, in a separate job on a digest-pinned gcloud image, gated by an Environment and a ruleset on `main`. Research ranks the transport first because it alone gives streamed output and the exit code and never opens port 22. The owner chose the key over WIF so the setup moves between repositories with no GCP change. The costs are one constitution exception, about 241 MB of image per run, and a long-lived credential with a rotation duty.

Alternatives rejected, in short (details in research.md): WIF (option 1a; the owner chose against it, and it is the fallback if the organisation blocks keys); the bare runner host as the final design (floating image, worse for Principle I; kept as the first spike only); Compute REST with serial-port polling (reboots the VM each run, fragile parsing); OS Config policies (no output, asynchronous); a static IAP client inside dilu-runner (own binaries against an undocumented protocol); `google-github-actions/ssh-compute` (no exit code).

## Settled design questions

(a) **Settings location.** Bitwarden, all four values: `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`. `bitwarden/sm-action` loads them in the VM job with `access_token` from the Environment secret. The values reach the shell only as quoted environment variables (`"$GCP_PROJECT_ID"`); no `${{ ... }}` appears inside a `run:` block. No GitHub variables and no first job: the masked-output problem that ruled out a Bitwarden first job does not arise, because loading and use share one job. The `sm-action` mapping may need Bitwarden secret IDs (U15); that conflicts with Principle VI and is settled in the next section.

(b) **Trigger.** `vm-setup` is a job in `ci.yml` with `needs: test`, `environment: vm`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, and `workflow_dispatch` added. Concurrency group `vm-setup` with `cancel-in-progress: false`; `timeout-minutes: 15`. On `workflow_dispatch` from a branch other than `main`, `test` runs on that branch and `vm-setup` is skipped by the `if`; the Environment's deployment-branch rule would refuse it as well and never release the token. GitHub cancels a pending run when a newer one queues behind it, so an older commit's `vm-setup` can show as cancelled; that is safe because the newest run deploys the newest script, and the script converges to the latest `main`. Recommendation: keep the job in `ci.yml` and accept the cancelled status. A separate workflow would avoid it but needs `workflow_run` to wait for tests and a second file for `tests/repo.sh` to track. Cancelling a run on GitHub does not stop a remote script; the VM-side lock and timeout in (h) cover that.

(c) **Host keys.** Enable guest attributes on the VM and pass `--strict-host-key-checking=yes`. Reason: the container is fresh each run, so trust on first use would accept anything. Failure is closed. If V4 fails, pin the host key as a committed non-secret value; never `no`.

(d) **Script delivery and completion signal.** `gcloud compute ssh ... --command='sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh`. The remote shell reads the whole script before running it, so a command inside the script that reads stdin cannot eat the next lines (the failure mode of `bash -s`). Two rules guard against a stream that drops partway:
1. The file contains only comments, `main() { ... }` and a last line `main "$@"`. The shell must parse the whole function before running anything, so a copy cut inside it is a syntax error and runs nothing. A copy cut after the closing brace defines the function and exits 0 without running it; the sentinel catches that.
2. The job passes only if the session exits 0 and the captured output has the line `vm-setup: ok`. Both signals are mandatory. The captured copy comes from `tee`, and the step uses `shell: bash` (which sets `pipefail`), so gcloud's status survives the pipe. This also covers U1, the unverified claim that gcloud passes the remote exit code through.

(e) **Public logs.** The script sends all tool output to `/var/log/vm-setup.log` and writes only `vm-setup:` lines to the CI channel. The CI channel is file descriptor 3, the session's original stdout, written only by a `say` helper; the lock message in (h) uses the same stdout before fd 3 is set up. It never enables `-x`, never prints the environment, and receives no secret from CI. If it later needs one, the VM fetches it itself with its own identity. This limits the script's own output only: gcloud and ssh print their own lines to the same log, and research D8 lists which of those can leak identifiers.

(f) **Key handling in the job.** `sm-action` masks the key; the key is stored minified on one line so exact-string masking applies (U16 asks whether multiline would also work). `auth` receives it as `credentials_json: ${{ env.GCP_SA_KEY }}` and writes `gha-creds-*.json` into the workspace, exports `GOOGLE_APPLICATION_CREDENTIALS`, and deletes the file in its post step. The runner is discarded after the job, the job has no artifact upload (text-checked), and checkout runs first with `persist-credentials: false`. A job killed before the post step loses the file with the runner.

(g) **IAM scope.** Instance-level `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the one VM, project-level `roles/compute.viewer` (read-only; `gcloud compute ssh` reads instance and project metadata and, with host key checking, guest attributes), and `roles/iam.serviceAccountUser` on the VM's attached service account if it has one. Reason: the two roles that grant access are limited to this VM, and only the read-only role is project wide. The bootstrap creates all of these. Note that `osAdminLogin` is root.

(h) **Trust boundary and overlap on the VM.** Anyone holding the key or the Bitwarden token is root on the VM, and GCP cannot tell which repository called. Controls, all required:
- A ruleset on `main`: pull request required, the `test` check required, no force push, no deletion, no bypass actors.
- The job guard (`if`) and the Environment `vm` with a deployment-branch rule limited to `main`, holding `BWS_ACCESS_TOKEN` as an Environment secret. This still adds something: a workflow on any other same-repository branch, or a pull request ref, is refused the environment and never receives the token (fork pull requests get no secrets either way). Without it, any branch workflow could read a plain repository secret, load the key and run `gcloud`.
- A Bitwarden machine account used only by this pipeline, scoped to the four secrets.
- Only the owner pushes to the repository.
- On the VM, after `umask 077` the script takes the lock: `exec 9>/run/vm-setup.lock || { echo "vm-setup: cannot open lock (run as root)"; exit 1; }`, then `flock -n 9 || { echo "vm-setup: busy"; exit 75; }`, and the remote command runs under `timeout -k 10 840`. A GitHub timeout or cancel ends the local ssh but does not kill the remote script; the lock stops a later run from overlapping it, and `timeout` bounds how long a hung script holds it. A child process that inherits fd 9 keeps the lock after bash dies, which is the safe direction. A busy VM fails the run with exit 75, and the retry loop in (i) does not retry it.

(i) **Retries and failure messages.** The job step retries the ssh command up to 3 times, with a 15 second pause, only when the session fails with exit 255 or gcloud's IAP tunnel error (a four-digit 4xxx code, format unverified) and the output has no `vm-setup: start` line. Once `start` has appeared the script has begun, so a failure is reported and never retried. Bitwarden loading and authentication fail in their own steps. The step prints one of: `tunnel or ssh failed (attempt n of 3)`, `script failed with exit n`, `session lost after start`, `finished without the ok line`, or `vm busy`. Each is distinct from a Bitwarden or authentication failure.

(j) **Tests inside dilu-runner.** See the test plan. `tests/repo.sh` allowlists the second image for the job named `vm-setup` only, forbids any `id-token` permission and any `vars.`, limits `secrets.` to `BWS_ACCESS_TOKEN` and, in the VM job, to the `access_token:` line of the `sm-action` step, allows `credentials_json` only as `${{ env.GCP_SA_KEY }}`, forbids `upload-artifact` in the job, requires `environment: vm`, checks the guards from (b), (c) and (d), and fails closed on YAML forms its line parser cannot read (anchors and aliases, `<<:` merge keys, flow-style job maps). `tests/vm-setup.sh` checks the script and the job's command text and parses truncated copies of the script. `tests/bootstrap.sh` runs the bootstrap against a stub. These are mostly text checks: they catch a file that stops saying the right thing and prove nothing about how the job behaves on GitHub. `bash -n` on every script already runs in the `ci.yml` syntax step through `**/*.sh`.

(k) **Rotation and revocation.** Rotate every 90 days, create-new-then-delete-old; revoke on any suspected leak by disabling the account first. Runbooks are in [quickstart.md](./quickstart.md). No repository change is needed for either. The 90-day limit has no automatic enforcement, so the owner keeps a reminder (R8).

## Public repository (Principle VI) and the secret IDs (U15)

This repository is public, so the plan treats every tracked file, commit message and PR text as published. No key, token, password, private IP or personal email goes anywhere. Docs and tests use placeholders (`PROJECT_ID`, `VM`, `ZONE`, `KEYFILE`, `<id>`). The service account name `ci-deploy` and the rule name pattern are generic defaults, not real identifiers. The real project ID, project number, VM name, zone and account emails live only in Bitwarden and the owner's shell.

**Decision for U15: option (a), an owner-recorded override limited to four secret IDs. Option (b) is rejected.** Reasons:
- Reading a secret needs the machine account token, not its ID. An ID names a record and grants nothing. The machine account is scoped to these four secrets, so a leaked ID alone gives an attacker at most proof that the secret exists.
- Option (b), looking the IDs up by key name with `bws secret list`, keeps the IDs out but needs `bws` in the gcloud job. That image has no `bws`; installing it is a network download, a new tool and a supply-chain step in the one job that holds the key. A first job in dilu-runner (which has `bws`) would pass the IDs as outputs, and the plan already rejected that path because GitHub masks the values. A project-scoped machine account does not help, because `sm-action` still needs each ID.
- Putting the IDs in a GitHub variable or secret fails `tests/repo.sh` (no `vars.`) and breaks Principle II (one CI secret).

Order of preference, so IDs stay out when they can:
1. In the S5 spike the owner reads the `sm-action` README for the pinned version. If it accepts secret names, the job uses names, no ID enters the repo and no override is needed.
2. Otherwise option (a). Principle VI lets only an explicit owner instruction override it, and the owner approved this plan before the principle existed, so the plan does not assume the override. The owner writes it in the S6 pull request description: the instruction quoted, and "covers the four Bitwarden secret IDs for `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME` in `.github/workflows/ci.yml`". S6 does not merge without it.
3. If the owner declines, the fallback is option (b) with `bws` fetched into the gcloud job by a pinned, checksum-verified download, as a new Complexity Tracking row. That is the owner's call. The default is (a).

How the exception stays small: the IDs appear only in `.github/workflows/ci.yml`, only on the four mapping lines (`<id> > <KEY>`), never in docs, tests, quickstart or commit messages. The comment beside each line names the key and never a value. `tests/public.sh` allows a UUID-shaped string only on such a line in that one file.

**Enforcement test** (`tests/public.sh`, bash builtins only, because dilu-runner has no `grep` and no `git`). It walks every regular file under the repo root with `globstar` and `dotglob`, skips `.git/`, reads each line with `read -r` and matches with `[[ =~ ]]`. In CI the checkout holds only tracked files. On a match it prints `FAIL <file>:<line> <rule>` and never the matched text, so a leak is not echoed into the public log. Rules:
- a private-key header (`-----BEGIN` followed by `PRIVATE KEY-----`);
- the JSON key file markers: its private key field and its account type field set to the service account value;
- a UUID-shaped string, except on an allowlisted mapping line in `.github/workflows/ci.yml` (the U15 override). The allowlist is one path plus one line pattern, with a comment citing the override;
- a token shape: `ghp_`, `github_pat_`, `gho_`, `AKIA` plus 16 characters, and a Bitwarden access token (`0.`, a UUID, then `.`);
- a private IPv4 address (`10.x`, `172.16` to `172.31`, `192.168`);
- an email address, except `noreply@anthropic.com` and `*@users.noreply.github.com`.

The script builds its patterns from fragments so it does not match itself, and exposes the line check as a function. Its self-test calls that function with strings assembled at run time (one per rule, plus a clean line) and expects the matching rule, so no violation text is stored in the repo and no temp directory is needed. Limits, listed in R11: it cannot read commit messages or PR text (reviewers do, per the Governance line), it finds shapes and not meanings (a project ID or VM name has no shape), and a split or encoded secret passes.

## Interfaces

**Bitwarden secrets** (one project, readable by one machine account): `GCP_SA_KEY` (the JSON key on one line), `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`.

**GitHub**: Environment `vm` (branch rule `main`) holding the secret `BWS_ACCESS_TOKEN`; a ruleset on `main`.

**Job sketch** (shape only; digests, SHAs and secret IDs are filled at implementation; the container block is provisional until the S5 spike and U6, U7 are settled):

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
  container:
    image: <google-cloud-cli slim>@sha256:<digest>
    options: --user root          # ssh needs a passwd entry for the uid (U7)
  env:
    HOME: /root
  steps:
    - uses: actions/checkout@<sha>
      with:
        persist-credentials: false
    - name: Load Bitwarden secrets
      uses: bitwarden/sm-action@<sha>
      with:
        access_token: ${{ secrets.BWS_ACCESS_TOKEN }}
        secrets: |
          <id> > GCP_SA_KEY        # key name beside each id; ids need the U15 override
          <id> > GCP_PROJECT_ID
          <id> > GCP_ZONE
          <id> > GCP_VM_NAME
    - uses: google-github-actions/auth@<sha>
      with:
        credentials_json: ${{ env.GCP_SA_KEY }}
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

**VM script contract** (`scripts/vm/setup.sh`): reads no arguments and no stdin; runs as root. Top level holds only comments, `main() { ... }` and the last line `main "$@"`. Inside `main`: first `umask 077` (log and marker are not world-readable), then the lock lines from (h) (exit 1 when the lock file cannot open, exit 75 only when `flock` fails; children inherit fd 9, so a step that starts a long-lived process runs it with `9>&-`); then `exec 3>&1 >>/var/log/vm-setup.log 2>&1`; then `set -euo pipefail` and an ERR trap; then `say start`. It prints `vm-setup: <step> changed` or `vm-setup: <step> unchanged` per step, `vm-setup: failed <step> line <n>` from the trap, and `vm-setup: ok` as the last statement of `main`. It exits 0 only if every step finished. Each step checks the current state before acting. The first version has one step that writes a version marker file, enough to prove the pipeline and idempotency. The file stays under 64 KB.

**Bootstrap contract** (`scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM [--new-key] [--allow-broad-vm-sa]`): runs once in Google Cloud Shell as the owner; uses only bash builtins, `mktemp` and `gcloud` (values read with `--format=value(...)`), so a stub `gcloud` function and a stub `mktemp` can drive it in tests. With a missing positional or an unknown flag it prints usage and exits 2 before any `gcloud` call. Steps, each checking before it creates and printing `bootstrap: <step> created` or `present`:
1. preflight, reads only: signed in, project and VM exist; the key-creation policy (legacy `iam.disableServiceAccountKeyCreation` and `iam.managed.disableServiceAccountKeyCreation`) is not enforced (stop if it is; print `key policy not checked` when the read fails); the VM's attached service account (print `vm service account absent` when none) is classed broad when it is the default compute account or holds project-level `roles/owner` or `roles/editor`. An unreadable project policy stops the run;
2. VM service account, only when it is broad and `--allow-broad-vm-sa` is not given (with the flag it warns and continues): print that the VM will be stopped and restarted to run as `vm-runner@PROJECT_ID.iam.gserviceaccount.com` with scope `logging-write`, and that workloads relying on the old account lose its access; read one line from stdin after `Continue? [y/N]` and stop with no change on anything but `y` or `Y`. Then create `vm-runner` (no roles) if the describe says NOT_FOUND, record the VM status, stop the VM if it is RUNNING, run `set-service-account`, and start the VM only if it was RUNNING. If the script fails while it holds the VM stopped, the error output says so and gives the exact start command. From here `vm-runner` is the VM's service account;
3. enable the `iap`, `oslogin` and `compute` APIs;
4. tag the VM `iap-ssh` (exact tag match); create the rule `allow-ssh-from-iap-<network>` (tcp:22 from the IAP range, target tag `iap-ssh`) if missing; if it exists, compare source ranges (exactly the IAP range), allowed (exactly tcp:22) and target tags (exactly the tag) and stop on any difference, never changing the rule; list any other ingress rule from `0.0.0.0/0` or `::/0` whose allowed items cover tcp port 22 (`all`, bare `tcp`, `tcp:22`, any range with A <= 22 <= B; not 2222 or 8022), with the delete command, and never delete it;
5. self-login: if the active account holds neither `roles/compute.osLogin` nor `roles/compute.osAdminLogin` on the project or the VM, bind `roles/compute.osAdminLogin` for it on the VM (`self-login created`, else `self-login present`). Policy reads fail closed;
6. set `enable-oslogin=TRUE` and `enable-guest-attributes=TRUE` if they differ (the script prints the OS Login lock-out warning before the OS Login change);
7. create the service account `ci-deploy` if the describe says NOT_FOUND (any other error stops the run);
8. bind `roles/compute.viewer` and `roles/compute.osAdminLogin` on the VM, and `roles/iap.tunnelResourceAccessor` on the VM with the condition `destination.port == 22`, each only if the policy lacks it; create the custom project role `ciDeployProjectGet` holding only `compute.projects.get` (U4: the exact permission set `gcloud compute ssh` needs is unverified) and bind it at project level; bind `roles/iam.serviceAccountUser` on the VM's service account when it has one. Unconditional binds pass `--condition=None`. The first bind after creating the account is retried up to 3 times for IAM propagation;
9. create a key only if the account has no user-managed key or `--new-key` is given, with `umask 077`, into `$d/key.json` where `d=$(mktemp -d)`. It never prints the key. It prints the file path, the existing key IDs (to delete after Bitwarden is updated), and the next steps: copy the key with `tr -d '\n' < PATH` into Bitwarden as `GCP_SA_KEY`, add `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`, delete the key directory (`shred` is unreliable on SSDs and copy-on-write file systems), test with `gcloud compute ssh VM --zone=ZONE --project=PROJECT --tunnel-through-iap`, then delete any open port 22 rule it listed.
No write happens before preflight passes. Exit 0 when every step ended present or created; non-zero on the first failure, with the step named.

## Moving the pipeline to another repository

A new or moved repository needs exactly three things and no GCP change:
1. the secret `BWS_ACCESS_TOKEN`, as an Environment secret on `vm` limited to `main`, plus the ruleset on `main` (both are GitHub settings);
2. the `vm-setup` job in its `ci.yml`, with its pinned image digest and action SHAs;
3. `scripts/vm/setup.sh`.

The four Bitwarden secrets and the service account stay where they are. The machine account's token may be reused or replaced by one scoped to the same four secrets. If the old repository is abandoned, revoke its copy of the token.

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| `vm-setup` job runs in `google-cloud-cli` slim, not dilu-runner (Principle I). Tools: `gcloud`, `ssh`. Source: the image's own contents, pinned by digest | IAP SSH needs the gcloud IAP client and an ssh client; the slim variant is the one listing `openssh-client` and works with the runner's mounted node for the node actions | Adding both to dilu-runner is far over its 64 MiB budget and widens an image every job uses; the bare runner host floats and has no pin (kept as the first spike only); a static IAP client means maintaining our own binaries against an undocumented protocol |
| `bitwarden/sm-action` in place of `dilu-env` (Principle I) | The gcloud image has no `dilu-env` or `bws`; the action loads Bitwarden secrets with the same token, so Principle II holds | A first job in dilu-runner passing values as outputs loses them to output masking; adding `bws` to the gcloud job means installing a tool from the network |
| A service account key (long-lived), loaded from Bitwarden | The owner's requirement: a moved or new repository must work with no GCP change | WIF needs a provider and IAM edit per repository; a key in GitHub secrets breaks Principle II |
| GitHub Environment `vm` and a ruleset on `main` | With a key, GCP cannot check the caller, so these are the barrier between any same-repository branch and the key | A plain repository secret lets any branch workflow read the token |
| `tests/repo.sh` allowlist for one second image | Principle V requires the rules stay enforced, with the one exception exact | Dropping the digest check for that job would let any image in |
| Four secret IDs in `ci.yml` (Principle VI exception, U15) | `sm-action` may take IDs only; no other way avoids a new tool or a GitHub variable | `bws secret list` needs `bws` downloaded into the key-holding job; a variable breaks Principle II; the owner records the override in the S6 PR |
| Second, third and fourth test scripts (`vm-setup.sh`, `bootstrap.sh`, `public.sh`) | The VM script, the job text and the bootstrap need their own checks | Folding them into `repo.sh` mixes workflow policy with script lint |
| Lock, remote timeout and retry loop | A cancelled job leaves the remote script running; a dropped tunnel is a normal event | Relying on GitHub's cancel and one attempt allows overlap and flaky failures |
| `scripts/gcp/bootstrap.sh` | The one-time setup is about a dozen commands where one skipped step leaves port 22 open or a key lying around; it must be repeatable for a new VM | A manual runbook is where setup drift comes from |

## Implementation steps

Order and parallelism: S1 first, because `tests/repo.sh` enforces the constitution. S2, S3 and S4 run in parallel after S1. S5 (owner) needs S4. S6 needs S2, S3 and S5. S7 needs S6. Each step is one pull request or commit as noted; all reach `main` through a PR with green CI.

### S1. Constitution amendment 1.1.0 and docs (PR 1)

- Goal: make the exception legal before any workflow change.
- Files: `.specify/memory/constitution.md`, `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md`.
- Acceptance: the amendment bullets above and Principle VI (text as given above) are in, with the Governance line; the plan template's gate list has a Principle VI row; version 1.1.0 with the merge date; plan template's gate list mentions the exception row; README "How it runs" says one job may use another pinned image and load Bitwarden secrets with a pinned action, and that `vm-setup` does; CLAUDE.md "Every CI job" sentence matches. `tests/repo.sh` still passes unchanged. S1 merges with `tests/public.sh` (S2) or after it, so Principle VI never exists without its test.
- Constraints: no em dashes or filler; no real identifiers; no key text; Principle II untouched.

### S2. Tests first (PR 2, parallel with S3 and S4)

- Goal: encode the rules so S6 cannot pass by accident.
- Files: `tests/repo.sh`, `tests/vm-setup.sh`, `tests/public.sh`, `tests/fixtures/` (small text files for the workflow checks, never executed; none holds a secret-shaped string).
- Acceptance: `tests/public.sh` passes on the repo; its self-test flags one run-time-built string per rule and passes a clean line; it never prints matched text. With the current `ci.yml` all three scripts pass. Against fixture text for each violation in the test plan, the matching check fails and names itself. A line-based job-name tracker replaces the global `runs-on` versus `image:` count; dilu-runner digests must still all match; the gcloud image must be `@sha256:` pinned, appear once, and sit in the job named `vm-setup`. `repo.sh` exits non-zero on `<<:`, YAML anchors or aliases, and flow-style job maps, because its parser cannot read them.
- Constraints: bash builtins only (dilu-runner has no coreutils, `grep` or `sed`); keep the `ponytail` line-based note and add that these are text checks.

### S3. VM script (PR 2 or its own, parallel with S2 and S4)

- Goal: `scripts/vm/setup.sh` per the VM script contract.
- Files: `scripts/vm/setup.sh`.
- Acceptance: `bash -n` passes; `tests/vm-setup.sh` passes; every step checks state first; a failing step prints `vm-setup: failed <step> line <n>` and exits non-zero; the last statement of `main` is `say ok`; no `set -x`, no `env` or `printenv`, no stdin read; under 64 KB.
- Constraints: no secret, no network call in v1; no package install; one step (version marker); written for the VM's bash, `flock` and `sudo`, not dilu-runner's.

### S4. Bootstrap script and its test (PR 2 or its own, parallel with S2 and S3)

- Goal: `scripts/gcp/bootstrap.sh` per the bootstrap contract, and `tests/bootstrap.sh`.
- Files: `scripts/gcp/bootstrap.sh`, `tests/bootstrap.sh`.
- Acceptance: `bash -n` passes. `tests/bootstrap.sh` checks: no arguments gives usage and exit 2 with the stub never called; with a stub `gcloud` (an exported shell function that records each call and answers "present" to every describe, list and policy read) a full run makes no create, enable or write call and exits 0; with a stub answering "missing", each create happens once and the calls come in the documented order; the key text never appears on stdout or stderr; the script file contains `umask 077`, `set -euo pipefail`, no `delete` call, and a describe or list call before each `create`. These test the script's logic, not GCP.
- Constraints: bash builtins and `gcloud` only; arguments `PROJECT_ID ZONE VM [--new-key] [--allow-broad-vm-sa]`; never print the key; never delete a firewall rule or a key and never change an existing rule; works for a second VM by reusing the service account and rule; the OS Login lock-out warning prints before the OS Login change.

### S5. Owner setup, spike and blocking checks (owner, no repo change)

- Goal: GCP, Bitwarden and GitHub ready, the spike done, and U1 to U4, U11, U15 to U18 answered. For U15 the owner reads the pinned `sm-action` README and records whether it accepts names (no override needed) or only IDs (override needed). Real IDs go into Bitwarden and the owner's notes only.
- Spike first: on a throwaway branch, run `gcloud --version` and `ssh -V` on the bare `ubuntu-24.04` runner with no `container:`. If both exist and the node actions work there, record it. The job would then avoid U6 and U7, at the price of an unpinned image; the owner decides (owner decision 11).
- Files: none. Follow [quickstart.md](./quickstart.md) steps 0 to 5 (the bootstrap does the GCP part) and checks V1 to V4, V10.
- Acceptance: V1 to V4 and V10 pass; the roles needed beyond the bootstrap's list, the working `iap_tunnel` binding syntax, the working `--command` quoting, the `sm-action` mapping syntax and the org-policy result are written back into quickstart.md and research.md; the ruleset, the Environment and the Bitwarden secrets exist.
- Constraints: no firewall rule from `0.0.0.0/0` on port 22 after step 5 of the quickstart; the key file's directory deleted with `rm -r` after it reaches Bitwarden (`shred` is unreliable on SSDs and copy-on-write file systems); run from the owner's shell, not CI.

### S6. Workflow job (PR 3, after S2, S3 and S5)

- Goal: add `vm-setup` to `ci.yml` as sketched, with U6, U7, U8 and U15 resolved at write time.
- Files: `.github/workflows/ci.yml`.
- Acceptance: all four test scripts pass; the PR description holds the owner's recorded override for the four IDs, or the job uses names and no ID is present; the job is skipped on a pull request; actions are pinned by SHA with the tag in a comment; the image digest is pinned with its tag in a comment; the retry and classification logic from the sketch is complete; `BWS_ACCESS_TOKEN` appears once, on the `access_token:` line.
- Constraints: smallest change to the workflow (keep the existing `test` job byte-identical); top-level `permissions` stays `contents: read`; no `id-token`; no `vars.`; no `${{ ... }}` inside any `run:` block of this job; no `upload-artifact`; no `&`, `nohup` or `start-iap-tunnel`; the guard `if` is not optional.

### S7. Live proof and docs (PR 4 or in PR 3)

- Goal: V5 to V9 pass on real runs; README layout lists the new files.
- Files: `README.md`, `quickstart.md` notes.
- Acceptance: two dispatches show `unchanged` on the second; a dispatch from a non-`main` branch is skipped and, with the `if` removed on a test branch, the Environment refuses it; one whole run log is read and holds no key line (V9, U16); the rotation runbook is walked once and the disabled-account failure message is seen; the ruleset check from V8 shows an active ruleset on the default branch with required pull request, required `test` check, no force push, no deletion and no bypass actors.
- Constraints: delete any test branch afterwards; do not leave the `if` removed; re-enable the service account after the disable test.

## Test plan (what qa runs)

Static checks in dilu-runner on every PR. Except T-trunc and T-stub, they read text; they fail when a file stops saying the right thing and do not prove behaviour on GitHub, GCP or the VM.

| Check | File | Fails when |
|-------|------|-----------|
| Every job is pinned to dilu-runner, except `vm-setup` which is pinned to the gcloud image | `tests/repo.sh` | a job has no pin; any other job uses another image; the gcloud image is unpinned, duplicated or in another job |
| All dilu-runner digests match | `tests/repo.sh` | two differ |
| No `id-token` permission and no `vars.` in any workflow | `tests/repo.sh` | present |
| `secrets.` only `BWS_ACCESS_TOKEN`; in `vm-setup` only on the `access_token:` line of the `sm-action` step | `tests/repo.sh` | any other secret or place |
| `credentials_json` only as `${{ env.GCP_SA_KEY }}`; no JSON key text in any file | `tests/repo.sh` | a literal or another source |
| `vm-setup` has `environment: vm`, the `if` main guard, `needs: test`, a concurrency group with `cancel-in-progress: false`, and `timeout-minutes` of at most 15 | `tests/repo.sh` | any missing |
| `vm-setup` has no `upload-artifact`, and no `${{` inside a `run:` block | `tests/repo.sh` | present |
| No `pull_request_target`, `strict-host-key-checking=no` or `StrictHostKeyChecking=no` in workflows | `tests/repo.sh` | present |
| Workflows hold no `<<:`, anchors or aliases, or flow-style job maps | `tests/repo.sh` | present (fails closed, because the parser cannot read them) |
| Third-party actions (`sm-action`, `auth`, `checkout`) pinned to a 40-character SHA | `tests/repo.sh` | tag or branch ref |
| After the `sm-action` step in `vm-setup`, only `google-github-actions/auth` and `run` steps follow (constitution Principle I, T019) | `tests/repo.sh` | any other `uses:` after the load step |
| `vm-setup` text has no `--log-http`, `--verbosity=debug` or `ssh -v` (Principle III, T019) | `tests/repo.sh` | present |
| `vm-setup` has no `actions/cache` step and no `cache:` key (Principle VII, T019) | `tests/repo.sh` | present |
| The vm-setup rules in `tests/repo.sh` and `tests/vm-setup.sh` run unconditionally once the job exists (Principle VII, T019) | `tests/repo.sh`, `tests/vm-setup.sh` | a skip path remains |
| Command has `--tunnel-through-iap`, `--strict-host-key-checking=yes`, `--ssh-key-expire-after`, `timeout -k 10 840`, `shell: bash`, `tee`, the `vm-setup: ok` grep, and no background operator | `tests/vm-setup.sh` | missing or present |
| Script top level is only comments, `main() {` and `main "$@"` as the last line | `tests/vm-setup.sh` | other top-level statements |
| First statements of `main` are `umask 077`, then the lock lines with `exit 75`; last statement is `say ok` | `tests/vm-setup.sh` | otherwise |
| Script has `set -euo pipefail`, no `set -x`, no `env` or `printenv` line, writes to the CI channel only through `say`; size under 65536 bytes | `tests/vm-setup.sh` | otherwise |
| T-trunc: for each line boundary inside `main`, a copy of the script cut there fails `bash -n` | `tests/vm-setup.sh` | a truncated copy parses (a real parse, not a text match) |
| T-stub: the bootstrap, run against a stub `gcloud`, prints usage and exits 2 with no arguments, creates nothing when all is present, creates each item once when all is missing, never prints the key | `tests/bootstrap.sh` | otherwise (tests the script's logic, not GCP) |
| Bootstrap text: `set -euo pipefail`, `umask 077`, no delete call, a check before each create | `tests/bootstrap.sh` | otherwise |
| No private-key header, JSON key marker, token shape, private IPv4 or non-allowlisted email in any file | `tests/public.sh` | a line matches (prints file, line, rule; not the text) |
| UUID-shaped strings only on the four mapping lines of `ci.yml` (U15 override) | `tests/public.sh` | any other UUID, or a mapping line outside `ci.yml` |
| Self-test: each rule fires on a string built at run time; a clean line passes | `tests/public.sh` | a rule is dead or too broad |
| `bash -n` on all `*.sh` | `ci.yml` syntax step | syntax error |

Live, run by the VM job on `main` and by the owner: V1 to V10 in the quickstart. The failing-script case (`exit 7`) runs only in the owner's shell (V2), never as a push to `main`. QA also reads one real run log for identifiers, key lines and a closed session (V9).

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Test job | Tests red | `needs: test` | VM job does not run | text check |
| Token release | Run from a non-`main` ref or a pull request | Environment branch rule, `if` | Job skipped or refused; no token released | V5 |
| Bitwarden | Down, token revoked or expired, wrong secret ID | `sm-action` step fails | Job fails in that step with Bitwarden's message; nothing reaches GCP | first live run, V9 |
| Key | Key deleted, rotated in GCP but not in Bitwarden (or reverse), account disabled, malformed JSON | `auth` step error | Job fails in the auth step with its own message | V9 |
| Key | Organisation policy blocks creation (bootstrap) | preflight | Bootstrap stops with a message; owner decision 13 | V10 |
| Key | Key or token leaked | audit logs, owner alert, GitHub or Google notice | Revocation runbook | V9 |
| Key | Key text shown in a log (multiline masking gap, U16) | read a real log | Stop using the pipeline; revoke; fix before re-enabling | V9 |
| Tunnel | VM stopped, wrong name or zone, firewall rule gone | exit 255 or a 4xxx tunnel error with no `start` line | Up to 3 attempts, then `tunnel or ssh failed` | V3 |
| Tunnel | Role missing | permission-denied message, not 255 | Job fails at once with gcloud's message | V1 |
| SSH | Host key unknown or changed | ssh refuses | Job fails closed (retried only if exit 255, which is harmless); owner inspects the VM | V4 |
| SSH | Connection hangs | `ConnectTimeout`, `ServerAliveInterval`, remote `timeout 840`, job timeout | Job fails within 15 minutes | text check |
| Stream | Script copy truncated by a dropped stream | syntax error, or exit 0 with no `ok` line | Nothing runs, or the job fails on the missing sentinel | T-trunc, text check |
| Script | A step fails | ERR trap line and non-zero exit | Job fails with `script failed with exit n`; VM log has detail | V2 with a fixture |
| Script | Crash midway (VM reboot, SSH drop after start) | non-zero exit, or 255 after `start` | `session lost after start`; no retry; a manual re-run converges the rest | V7 |
| Exit code | gcloud swallows the remote status (U1) | V2; both signals are required to pass | Missing `ok` line fails the job | V2 |
| Overlap | Earlier run cancelled or timed out on GitHub but the script still runs | `flock -n` fails | `vm-setup: busy`, exit 75, job fails, no retry; next run after the old one ends | text check, V7 |
| Overlap | Two workflow runs together | concurrency group | Second waits; only the newest pending run is kept; older pending is cancelled | text check |
| Remote hang | Script never ends | `timeout -k 10 840` | Killed at 840 seconds; lock freed unless a child keeps fd 9 (the safe direction) | text check |
| Session key | Per-run OS Login key not removed | key still listed after 10 minutes | Expiry flag removes it; fallback cleanup step | V1 |
| Logs | Script prints a secret | review, lint | Blocked at PR by `tests/vm-setup.sh` rules; residual risk is human | `tests/vm-setup.sh` |
| Logs | gcloud or ssh print a numeric ID or OS Login user | read a real log | Accepted, owner decision 3 | first live run |
| Bootstrap | Re-run, partial earlier run, second VM | checks before create | Creates only what is missing; never deletes | T-stub, V10 |
| Public repo | A secret, key, private IP, email or UUID lands in a tracked file | `tests/public.sh` on every PR | `test` job fails and blocks merge; the finding names file and line, not the value | `tests/public.sh` self-test |
| Public repo | A real project ID, VM name or secret lands in a commit message or PR text, or an identifier has no detectable shape | reviewer, Governance line | Blocked by review only; if it landed, treat it as leaked (git history keeps it): rotate or rename | none (human) |
| Image | gcloud image tag moves or the registry is down | pull failure | Job fails; repin | none (external) |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes (Principle VI adds a sixth, 1b, listed with the first):

1. **The key or the token leaked, or a branch workflow read it, and someone got root on the VM.** Prevented by the Environment branch rule that releases the token only to `main`, the ruleset on `main`, a machine account scoped to four secrets, no artifacts, rotation every 90 days, and the revocation runbook. GCP no longer helps here; this is why R1 is the top risk.
1b. **A value reached the public repo, in a doc, fixture or commit message, and stays in history.** Prevented by Principle VI, placeholders in every doc, `tests/public.sh` on every PR, a reviewer check of commit and PR text, and the rule that a leaked value counts as burned, since history cannot be unpublished. The one planned exception is four secret IDs, which grant nothing without the token.
2. **The key showed in a public log because multiline masking failed.** Prevented by storing the key on one line, V9 reading a real log before the pipeline is trusted, and the rule that a leak means revoke first.
3. **A partial or failed script showed green** (a dropped stream, or gcloud not passing the exit code). Prevented by the `main()` wrapper, the mandatory `vm-setup: ok` line together with exit 0, `pipefail`, and V2 before implementation.
4. **The job could not run in the container: wrong uid for ssh, node actions failing, secret ID syntax.** Caught by the S5 spike and the first live run (U6, U7, U15); the job sketch is provisional until then. The `test` job is unchanged, so a broken `vm-setup` never blocks pull requests (it is skipped there).
5. **The key expired or was rotated out of step, or the organisation blocked key creation, and deploys stopped.** Prevented by create-new-then-delete-old rotation, a distinct auth-step failure message, the preflight in the bootstrap, and the WIF fallback.

## Invariants (qa turns these into property tests)

- I1. For any workflow file, every job's image is either the one dilu-runner digest or the single gcloud digest in the job named `vm-setup`.
- I2. For any workflow file, no `id-token` permission and no `vars.` appear.
- I3. For any workflow file, `secrets.X` implies `X` is `BWS_ACCESS_TOKEN`, and inside `vm-setup` it appears only on the `access_token:` line of the `sm-action` step.
- I4. For any workflow file, `credentials_json` has the value `${{ env.GCP_SA_KEY }}` and nothing else.
- I5. For any workflow event, the VM job runs only if the event is not a pull request and the ref is `refs/heads/main`.
- I6. For any two executions of the script on the VM, even when GitHub cancelled or timed out the first, their running times do not overlap; the second exits 75 without running a step.
- I7. For any state of the VM, running the script twice yields the same state as running it once, and the second run prints no `changed`.
- I8. For any run, the job result is success if and only if the session exit status is 0 and the output contains the line `vm-setup: ok`.
- I9. For any run, every line the script itself writes to the CI channel starts with `vm-setup:`. (Lines from gcloud and ssh are outside this invariant.)
- I10. For any run, the host key is verified or the connection is refused.
- I11. After any run, no ssh, gcloud or tunnel process from it survives the step, and its OS Login key expires within the configured time.
- I12. For any proper prefix of the VM script that cuts inside `main`, bash reports a syntax error and runs no statement.
- I13. For any state of GCP as the stub models it, running the bootstrap twice leaves the second run with no create, enable or write call; and no run prints the key or deletes anything.
- I14. For any tracked file, no line matches a private-key header, the key file's private key field or its account type field, a token shape, a private IPv4 address or a non-allowlisted email.
- I15. For any tracked file other than `.github/workflows/ci.yml`, no UUID-shaped string appears; in `ci.yml` one appears only on a line of the form `<id> > <KEY>` for the four Bitwarden keys.
- I16. For any failing check in `tests/public.sh`, the output names file, line and rule and never contains the matched text.

## feiyi-edge-cases checklist

- **Inputs**: Applies. `tests/public.sh` reads every file: no trailing newline, CRLF, very long lines and names with spaces are handled by `read -r` and quoted paths; a binary file is skipped by name (none exist today) and a new one needs a decision; an empty directory passes. The VM script takes no input. The bootstrap takes a VM name and zone: empty, missing and extra arguments print usage and exit 2; names with spaces or newlines are passed quoted and rejected by gcloud with a named error (the script does not interpolate them unquoted). Bitwarden values could be empty or carry a trailing newline or space: `auth` or `gcloud` fails with a named error, and the key is stored on one line. Unicode and NUL: N/A, the script is committed text, and a NUL cannot travel in an argument. Size: the script travels as one argument and Linux caps a single argument at 128 KB (MAX_ARG_STRLEN), not the 2 MB total limit; `tests/vm-setup.sh` caps the file at 64 KB.
- **State**: Handled. First run on a fresh VM and re-run on a converged VM are both defined (S3 acceptance, V7). Bootstrap first run, re-run, partial earlier run and second VM are defined (S4 acceptance, V10). Crash midway: each step checks state first, so a re-run finishes the rest. Older-version data: the version marker file lets a later script migrate. A truncated stream is handled by the wrapper and the sentinel (T-trunc). A key rotated in one place and not the other fails in the auth step.
- **Time and concurrency**: Handled. Concurrency group with no cancel; `flock` on the VM covers what GitHub cannot (a cancelled run's script keeps running); `ConnectTimeout`, `ServerAliveInterval`, `timeout 840` and the 15-minute job limit bound every wait; the OS Login key expires in 10 minutes; the service account key lives until rotated, so the 90-day rule and the runbooks cover it; the push event can arrive twice or out of order, and the idempotent script converges to the latest `main` because only the newest pending run is kept. Clock skew: N/A for key auth beyond Google's normal tolerance. Daylight saving: N/A, no schedule.
- **Resources**: Handled. The image of about 241 MB is pulled per run and costs time, not VM disk. The VM log grows without bound, so rotation is open risk R3. The 1 GB limit applies to the dev machine, where nothing runs; on the VM, v1 uses no memory beyond bash. A slow or down IAP, Bitwarden or Compute API fails the job after bounded retries (tunnel only) and a re-run recovers. Old service account keys accumulate if never deleted: the bootstrap lists them and the runbook deletes them (GCP allows at most 10 user-managed keys per account, unverified).
- **Permissions and trust boundaries**: Handled and the main risk. The key and the token are each root on the VM; the Environment releases the token only to `main`; the ruleset controls who reaches `main`; the machine account sees four secrets; GCP no longer checks repository, ref or Environment. The client trusts the host key only through guest attributes. Bitwarden values are trusted and reach the shell only as quoted environment variables. Fork pull requests get no secrets and the job is skipped.
- **UI**: N/A. There is no screen; the job log is the only surface, and its states are queued, running, passed, failed, cancelled (an older pending run) and skipped.

## Assessments from the lead

The lead did not hand over a devops infrastructure assessment or a security assessment with this brief. The engineering manager's own notes stand in until they arrive, and the plan must be amended if either one contradicts them.

**Infrastructure (EM notes).** One firewall rule with a target tag, one service account with one key, a few IAM bindings and two metadata keys on the VM, one Environment, one ruleset, four Bitwarden secrets, one machine account. No new running cost is expected (IAP forwarding and OS Login are free per the research, medium confidence); Cloud NAT is a cost only if the VM needs egress and has no external IP. The VM job pulls a large image each run; GitHub-hosted minutes are free for public repositories.

**Security (EM notes).** Principle VI adds: the public repo holds no secret or private value, the four secret IDs are the one owner-recorded exception, and `tests/public.sh` checks every PR. Strong points: port 22 closed to the internet, per-run OS Login key that expires, host key verified, lock and timeout on the VM, token released only to `main`, no artifacts. Weak points, and the price of the owner's key decision: the key is long-lived and GCP cannot tie it to a repository, branch or Environment; the identity is root on the VM; the log is public and only partly masked; two third-party actions handle the key and the token (pinned by SHA); multiline masking is unverified. Required controls folded into the steps: Environment-held token with a `main` branch rule, ruleset on `main`, scoped machine account, 90-day rotation, revocation runbook, no `pull_request_target`, job `if` guard, output allowlist in the script, SHA pins, key stored on one line, no artifacts. The EM would still have preferred WIF; the owner decided, and the plan keeps it as the fallback.

## Rollout and rollback

Rollout: S1 to S4 as pull requests, S5 by the owner, S6 as the workflow pull request, S7 proves it live. Until S6 merges nothing in CI touches GCP or Bitwarden. After S6, the first push to `main` runs the job; if it fails, `test` is unaffected.

Rollback: revert the S6 pull request to stop CI contact with the VM (the GCP and Bitwarden setup can stay). To revoke access fully, follow the revocation runbook: disable the service account, delete its keys, revoke the machine account token, remove the Environment secret. OS Login keys expire in 10 minutes. The constitution amendment can stay or be reverted separately; reverting it while `vm-setup` exists makes `tests/repo.sh` fail, so revert the workflow first.

## Unverified items that block implementation

U1 (exit code through gcloud and IAP; the sentinel makes the job safe either way, but V2 still decides the message), U2 (`--command` quoting with `timeout`), U3 (host key verification), U4 (exact roles and the instance-level binding syntax), U7 (container uid for ssh), U8 (image path, tag and digest), U6 (node actions in the container), U11 (`flock` and `timeout` on the VM image), U15 (`sm-action` secret ID mapping), U16 (multiline key masking), U17 (organisation policy on key creation), U18 (`credentials_json` on the slim image and removal of the credentials file). U1 to U4, U11 and U17 are checked by the owner in S5. U6, U7, U15, U16 and U18 only show on the first live run, or disappear if the bare-runner spike wins (U6, U7), so S6 must treat the job sketch as provisional. Retired: the OIDC half of U6, since the job no longer uses OIDC. Full table in research.md.

## Open risks

- R1. **Key or token holder is root on the VM, and GCP cannot tell who called.** With WIF, GCP checked repository, ref and environment. With the key, it checks nothing about the caller: anyone who holds `GCP_SA_KEY`, or `BWS_ACCESS_TOKEN` and the Bitwarden machine account, can run `gcloud compute ssh` as root from anywhere. The `BWS_ACCESS_TOKEN` is a GitHub secret, so a workflow on any same-repository branch could read it unless it is held in the Environment `vm` with a branch rule limited to `main`; fork pull requests get no secrets. Mitigations: only the owner pushes; the ruleset on `main` (pull request, `test` required, no force push, no bypass); the Environment branch rule; a Bitwarden machine account scoped to the four secrets; 90-day rotation; the revocation runbook; no artifacts and masked output. Residual: an owner account takeover, anyone with repository admin rights, or a leaked key or token. If the owner disables the ruleset or adds a bypass actor, this risk returns in full; V8 checks it once, and the owner rechecks after any repository settings change.
- R2. A cloud-side change (VM rebuilt, firewall edited, metadata reset) stops the job until the owner re-runs the bootstrap. The job fails closed.
- R3. `/var/log/vm-setup.log` grows each run. Decide log rotation when the real script lands.
- R4. Live acceptance criteria rely on the job itself being the test. A regression that skips the job is caught only by the text checks on the workflow.
- R5. gcloud's behaviour may change between image versions; the digest pin freezes it, and a repin is a deliberate change. Dependabot's `github-actions` ecosystem renews action SHAs; I believe it does not update a `container:` image in a workflow (unverified), so the owner renews the gcloud digest by hand. Put a quarterly reminder in the README when the job lands.
- R6. IAP TCP forwarding pricing is stated with medium confidence in the research.
- R7. A pending `vm-setup` run cancelled by a newer one shows as cancelled on the older commit. Accepted in (b).
- R8. The 90-day key age has no automatic enforcement. A missed rotation leaves a long-lived key in place. The owner sets a reminder; a later spec could add a scheduled check of the key age.
- R9. The organisation policy may block key creation, or be turned on later and block rotation. The fallback is WIF; the bootstrap preflight reports it.
- R10. `sm-action` is a third-party action that sees the token and the key. It is pinned by SHA, and renewing the pin is a deliberate review.
- R11. `tests/public.sh` finds shapes, not meanings. A project ID, VM name or personal name has no shape, so only review keeps them out; reviewers check commit messages and PR text, no test does. Git history keeps anything that slips in, so a leaked value counts as burned. A binary or encoded file bypasses the scan until someone extends it.
- R12. The U15 override is a standing exception. If the owner revokes it later, the IDs move to option (b) with a Complexity Tracking row for `bws`; the four IDs already in history stay public and harmless without the token.
