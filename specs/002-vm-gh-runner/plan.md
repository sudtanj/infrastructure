# Implementation Plan: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Branch**: `002-vm-gh-runner` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No Dockerfile, script, workflow or test is written here. Implementation starts after the owner answers the open questions in the spec (each has a default the plan assumes) and the blocking unverified items below are cleared. `tasks.md` is generated from this plan and marks the tasks only the owner can do.

> **Revision 2026-12-27, first pass (devops and security assessments).** [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md) were folded in: `/state` read-only, a root-owned install tree, no `.env` or `.path` persistence, stray-process kill, `publish` only from `main`, the private-repository check, the firewall rules, the `vm` environment for `BWS_ACCESS_TOKEN`, a 256 MiB container with 256 MiB of container swap, a 2 GiB `fallocate` host swap, 420 s pull. Kept: the custom slim image (the owner asked for it) and `--disableupdate`.
>
> **Revision 2026-12-27, second pass (the critic's findings; the lead's decisions).** (1) `--restart unless-stopped` (round 4; the second pass chose `on-failure:5`), with `boot.sh` still starting the container after the firewall rules (Docker may restart it earlier, at `dockerd` start, and the entrypoint probe fails closed until the rules exist); `runner.sh` compares the restart policy; the probe retries the egress check for about 30 s. (2) The 63-day check lists the 10 newest runner releases, takes the oldest one newer than the pin and fails when it is over 45 days old. (3) `runner-watch.yml` is deleted: `ci.yml` gets a weekly `schedule:` and the `vm-setup` guard becomes "push to `main`, or schedule on `main`", so the scheduled run heals as well as reports; the version check lives in the helper's `token` mode. (4) Registration writes real files in the container layer, then copies three files into `/state`; U-B is a blocker. (5) Test harness: full stub list, injectable clock, a seam for `boot.sh`, a `flock` stub (real locking proven live), a smoke step that runs both hooks, `BOOT_REV`, `HOME` under `_work`. (6) The Dockerfile is tested by the CI smoke test, not by grep; Dependabot covers `github-actions` only. (7) The minors N1 to N7. Section "Assessments from the lead" maps every blocker to where it is handled.

## Summary

CI converges the VM in two IAP SSH sessions inside the existing `vm-setup` step, on every push to `main` and once a week on a schedule. The first streams `scripts/vm/setup.sh` as in feature 001. The second streams the new `scripts/vm/runner.sh` after two lines: a one-hour GitHub registration token (empty when the runner is already online) and the runner repository name. `runner.sh` checks Docker, prepares swap, the firewall rules and the journal, pulls `ghcr.io/sudtanj/gh-runner@sha256:<digest>`, registers one non-ephemeral runner through a one-shot container that reads the token from stdin, and starts one long-running container with hard memory, CPU, process and log limits, no socket, no capabilities, a read-only root and no mounts but two named volumes (one read-only). The container has `--restart unless-stopped`, so a crashed listener comes back. After a reboot `boot.sh` installs the firewall rules first and then runs `docker start gh-runner`, because Docker may restart the container at `dockerd` start before the rules exist; the entrypoint probe fails closed until they do, so the runner never works unprotected. No systemd unit and no `/etc` file exists.

The PAT stays in Bitwarden and in the CI step's memory. CI uses it to check that the runner repository is private, to list the repository's runners and, only when none is online, to request a registration token. A helper script `scripts/ci/gh-runner-api.sh` does these calls with dilu-runner's private curl. After the sessions, the same helper polls GitHub until the runner shows `online`, which is the end-to-end proof. The weekly scheduled run repeats all of this, so a runner that stopped, or that GitHub removed, comes back without a push; on that run only, the helper also fails the job when a runner release newer than the pin has been out for more than 45 days. That failed run and GitHub's failure email are the reminder.

The image is built from `images/gh-runner/` on `debian:bookworm-slim` (digest-pinned) plus the runner tarball (checksum-pinned), as uid 10001, with a root-owned install tree, self-update off, invariant globalization and job hooks that wipe the workspace and kill stray processes. A new workflow builds it on pull requests (no push, no login) and publishes it from `main` only, with `GITHUB_TOKEN`; its smoke test runs the image's hooks and fail-closed probe in a real container. The script pins the digest; the owner bumps it by pull request. Dependabot proposes action-SHA bumps.

Three parts need the owner: a one-time `startup-script` metadata key (`scripts/vm/boot.sh`, re-applies the firewall rules and swap at boot and starts the container), making the ghcr package public with access limited to this repository, and moving `BWS_ACCESS_TOKEN` from a repository secret into the `vm` environment. Everything else runs from CI.

## Technical Context

**Execution Environment**: CI jobs in dilu-runner, pinned by digest, except the two image jobs, which need a Docker daemon and run on `ubuntu-24.04` (constitution amendment below). The VM scripts run as root on COS, under the VM's own bash, with `docker`, `iptables`, `swapon`, `fallocate` and coreutils (U1). The CI helper runs in dilu-runner: bash 5.3 builtins plus the private curl by path.

**Language/Version**: bash for the VM scripts (bash 4 features only; the VM's bash version is unverified), the entrypoint and hooks (Debian bookworm's bash 5.2), the CI helper (dilu-runner's bash 5.3, builtins only), and the tests. Dockerfile syntax `docker/dockerfile:1`.

**Secrets**: CI holds only `BWS_ACCESS_TOKEN`, as a secret of the Environment `vm` (the owner moves it out of the repository secrets; quickstart step 9). New Bitwarden keys read through `DILU_KEYS`: `GH_RUNNER_PAT`, `GH_RUNNER_REPO`, in `vm-setup` only. The image jobs hold no secret but the automatic `GITHUB_TOKEN` (publish job, `packages: write`).

**Primary Dependencies**: `dilu-env`, `dilu-gcp-ssh` and the private curl from dilu-runner; `docker/setup-buildx-action`, `docker/login-action`, `actions/checkout` (each pinned by SHA at implementation); Dependabot for the SHA pins; on the VM `docker`, `iptables`, `swapon`, `mkswap`, `fallocate`, `dd`, `flock`, `timeout`, `journalctl`.

**Storage**: VM: swap file `/mnt/stateful_partition/swapfile` (2 GiB); `/var/lib/vm-runner/docker` (empty Docker client config); Docker volumes `gh-runner-state` and `gh-runner-work`; log `/var/log/vm-runner.log` (truncated above 1 MiB); lock `/run/vm-runner.lock`. Nothing under `/etc`.

**Testing**: bash tests in `tests/`, in dilu-runner, builtins and stubs only: `tests/vm-runner.sh` (runner.sh and boot.sh), `tests/runner-api.sh` (CI helper), `tests/image.sh` (three text checks and the Dependabot file), plus extended `tests/repo.sh`, `tests/public.sh` and `tests/vm-setup.sh`. The image's own behaviour is tested by the image workflow's smoke step. Live checks are in the quickstart.

**Target Platform**: COS on an e2-micro (linux/amd64); image `linux/amd64`.

**Project Type**: bash scripts, one Dockerfile, two workflows (`ci.yml` changed, `runner-image.yml` new), one Dependabot file.

**Performance Goals**: runner online within 10 minutes of merge on a cold VM (SC-001). The runner session ends in under 15 minutes (remote limit 900 s: swap creation and a 420 s pull on a pd-standard disk of about 3.6 MB/s, devops B3).

**Budgets** (ceilings the live checks measure; research D1, D7): idle container memory 150 MiB; host available memory at least 250 MiB with the runner idle and at least 100 MiB with a checkout-sized job running; container limit 256 MiB (final value by the rule in research D7: `MemTotal` minus the host's steady use minus 150 MiB, measured); image 225 MB compressed and 651 MB unpacked (measured 592 MB and 204 MB in PR 11 run 52058077606, plus 10 percent; the first build was 1.01 GB with a duplicated tree); disk after 50 jobs at most 5 GiB for the work volume (guarded at 3 GiB free), runner images (the current one only, after `docker image prune -a -f`) and logs (30 MB for the container, 1 MiB for `vm-runner.log`).

**Constraints**: 1 GiB RAM, 30 GB disk; the stream is one command argument for `setup.sh` (64 KB cap) and a stdin payload for `runner.sh` (same cap kept); job limit stays at 20 minutes. The two remote windows (840 s for `setup.sh`, 900 s for `runner.sh`) add up to more than that, but `setup.sh` ends in seconds while it is a skeleton; the job limit is the ceiling, and the remote `timeout` ends whatever GitHub cancels. Every self-hosted job sets `timeout-minutes` of 20 or less (`tests/repo.sh`). The planning machine has 1 GB and no Docker: nothing here was built.

**Scale/Scope**: one VM, one runner, one repository.

## Constitution Check

*GATE: Must pass before research. Re-checked after design.*

### Before research

| Gate | Result |
|------|--------|
| I. Every job in dilu-runner by digest | FAIL for the image build and publish jobs: they need a Docker daemon and BuildKit; dilu-runner has no Docker CLI, daemon or coreutils |
| I. Tools beyond the image justified | Pending: the private curl by path, `docker`, `iptables` on the VM (the VM is not a CI image) |
| I. Secrets through `dilu-env`, token on the step only | PASS for `vm-setup` (PAT and repository load through `dilu-env`; `BWS_ACCESS_TOKEN` stays on that step). The image jobs have no Bitwarden access |
| II. One CI secret | AT RISK: the publish job needs `GITHUB_TOKEN`. It is generated per run and scoped by `permissions`, not stored. The amendment says so; `tests/repo.sh` currently flags `secrets.GITHUB_TOKEN` |
| III. Nothing private in public logs | PASS with work: the token is masked before use, API bodies are never printed, the repository name is a Bitwarden value masked by `dilu-env` |
| IV. Simplicity | Watch: second script, second session, boot hook, image workflow, Dependabot file, three new tests; each has a Complexity Tracking row |
| V. Every AC has a test | PARTIAL: live ACs listed in the spec Gaps |
| VI. Public repository | PASS: placeholders only; the repository name, token and PAT never appear; image name `ghcr.io/sudtanj/gh-runner` is a public package name the owner chose. The firewall's three RFC 1918 block literals need an exact allow-list (Complexity Tracking) |
| VII. Lean runs | PASS: image jobs run only when `images/gh-runner/**` changes; no build cache; the runner session adds one SSH handshake, which the plan accepts (D8); the weekly scheduled run is one more `vm-setup` run a week |

### After design

| Gate | Result |
|------|--------|
| I | Handled by amendment 1.3.0 (below): the image jobs are the one allowed class of non-dilu-runner job, named in `tests/repo.sh` with strict rules. After the amendment: PASS |
| II | Handled by the same amendment: `GITHUB_TOKEN` referenced only as `github.token` on the login step of the publish job. PASS |
| III | PASS. Tests: `tests/runner-api.sh` (no body printed, mask line first), `tests/repo.sh` fixtures |
| IV | PASS with the Complexity Tracking rows below. The critic's decision to drop a second workflow and a second Bitwarden-reading job removes the largest addition |
| V | PASS with the gaps in the spec; each live AC has a CI step or an owner check |
| VI | PASS. `tests/public.sh` already rejects `ghp_`, `github_pat_` and `ghs_` shapes (line 41) |
| VII | PASS |

### Proposed amendment (constitution 1.3.0, MINOR; applied by step S1)

Principle I gets one exception: a job whose purpose is to build and publish a container image MAY run without a job container, on a GitHub-hosted runner, if all hold: it sits in `.github/workflows/runner-image.yml` under the job names the tests allow; every action in it is pinned by commit SHA and every checkout sets `persist-credentials: false`; its `permissions` block lists `contents: read` and, for the publish job only, `packages: write`; it reads no Bitwarden value and no `secrets.` context; it uses no build cache; it runs only for the paths it builds, and the publish job runs only from `main`. Principle II gets one sentence: the per-run `GITHUB_TOKEN` is not a stored secret; a workflow MAY reference it only as `github.token` in the publish job's registry login. `tests/repo.sh` enforces both. Principle VII's cache sentence needs no change: no job in this feature restores a cache.

### Principle VII note

The image workflow adds a Docker build to CI. It runs only when `images/gh-runner/**` or its workflow changes, uses no cache, and downloads the 143 MB runner tarball on every run (under a minute, devops 3). The weekly scheduled `vm-setup` run costs about the time of a push run.

## Project Structure

### Documentation (this feature)

```text
specs/002-vm-gh-runner/
├── spec.md
├── plan.md
├── research.md
├── quickstart.md
├── tasks.md
├── devops-assessment.md      # review input, folded into this plan
├── security-assessment.md    # review input, folded into this plan
└── checklists/requirements.md
```

### Source code (repository root)

```text
images/gh-runner/
├── Dockerfile               # NEW
├── entrypoint.sh            # NEW: modes register | run
├── probe.sh                 # NEW: egress and metadata probe, sourced
├── clean.sh                 # NEW: workspace wipe and disk guard, called by both hooks
└── hooks/
    ├── job-started.sh       # NEW: probe, then clean.sh
    └── job-completed.sh     # NEW: clean.sh wipe, then stray-process kill
.github/
├── dependabot.yml           # NEW: 3 lines, github-actions only
└── workflows/
    ├── ci.yml               # CHANGE: weekly schedule, vm-setup guard, DILU_KEYS, run block
    └── runner-image.yml     # NEW: build (PR) and publish (main), with the smoke step
scripts/
├── ci/gh-runner-api.sh      # NEW: token | online, runs in dilu-runner
└── vm/
    ├── setup.sh             # UNCHANGED
    ├── runner.sh            # NEW
    └── boot.sh              # NEW: startup-script body
tests/
├── vm-runner.sh             # NEW: runner.sh and boot.sh
├── runner-api.sh            # NEW
├── image.sh                 # NEW: three text checks and the Dependabot file
├── repo.sh                  # CHANGE: image-job, schedule and guard, self-hosted and publish-guard rules, vm-setup run block, DILU_KEYS
├── public.sh                # CHANGE: exact allow-list for three RFC 1918 block literals
└── vm-setup.sh              # CHANGE: job-text checks accept the second session
.specify/memory/constitution.md  # CHANGE: 1.3.0
README.md                    # CHANGE: layout, how it runs, new secrets, image bump, schedule note
CLAUDE.md                    # CHANGE: one line on the image and runner script
```

## Architecture decision

**Chosen.** One long-running, non-ephemeral runner in one container, registered with a CI-fetched one-hour token that travels on the SSH stream's first line; state kept in two named Docker volumes (the state volume read-only for the runner); `--restart unless-stopped` for crashes, and `boot.sh` installing the firewall rules and then starting the container after a reboot; per-boot kernel state (firewall, swap) re-applied by that hook and by each CI run; a fail-closed probe at container start and at every job start; image built from the runner tarball on Debian slim with a root-owned install tree; script separate from `setup.sh`; one weekly scheduled run of the existing `vm-setup` job to heal and to remind.

**Alternatives rejected** (detail in [research.md](./research.md)):

| Alternative | Why not |
|-------------|---------|
| Ephemeral runner (flag) or JIT config, one registration per job | Needs a new credential after every job, so the PAT or a token minter on the VM, which the owner ruled out (D3) |
| PAT on the VM, VM mints tokens | Same rule; the PAT would sit in memory and in crash dumps |
| Official `ghcr.io/actions/actions-runner` image (devops 5.1) | The owner asked for a customised image. It also ships a passwordless `sudo`, the Docker CLI, buildx, a PPA git and a writable install tree (D1) |
| Alpine base | No musl runner build (D1) |
| Runner self-update (drop `--disableupdate`, devops B1 option a) | The read-only, root-owned install tree (security B3) cannot update itself, and a writable one lets a job replace the runner binaries. The scheduled run closes the 63-day cliff instead (D12) |
| A second workflow (`runner-watch.yml`) with its own job reading Bitwarden | A second pipeline, a second place holding the token and PAT, and a second set of `repo.sh` rules. The scheduled `vm-setup` run does the same checks and also heals (D12) |
| `--restart always` or `unless-stopped` | Docker would start the container at `dockerd` start, before `boot.sh` installs the rules, a race the probe alone cannot close (security B2) |
| `--restart no` (the first draft) | A crashed listener or OOM kill left the runner down until the next run (R10 of the first pass); `unless-stopped` retries without the boot race (D5) |
| systemd unit recreated each boot by cloud-init | `/etc` is tmpfs; the boot hook already needs a metadata key, and `docker start` from it is simpler (D5) |
| Runner on the host (no Docker) | COS has no package manager, root is read-only, `/home` and `/var` are noexec |
| Docker socket or Docker-in-Docker for jobs | Root on the VM for any job; the owner ruled it out |
| In-container blackhole route for the metadata server | Metadata address is also the DNS resolver; breaks name resolution (D6) |
| Runner steps inside `setup.sh` | Puts the token in every setup stream and couples failure domains (D8) |
| zram swap | Module and tool availability on COS unverified; a file needs neither (D7) |
| Container swap beyond 256 MiB (`--memory-swap` above 512m) | A swap storm on a 3.6 MB/s disk stalls dockerd and the SSH path CI deploys through (devops B3) |
| `type=gha` build cache | The build takes under a minute, and a poisoned cache entry could reach a published image (devops 3, security) |
| Dependabot `docker` ecosystem | The base digest moves by hand with the runner version; a weekly bump pull request would add a publish run with no digest bump to follow (D13) |
| Grep-style mutation tests on the Dockerfile and hooks | They prove the files say something, not that the image behaves; the smoke test runs the image (research D9) |
| Automatic digest bump by a workflow | Needs a write token; the bump is one line per release |

## Settled design questions

- **Which name and labels.** Runner name `gce-e2micro`, labels `e2micro` plus the defaults. Both are constants in `runner.sh` and the helper (not identifiers of the owner's project). Workflows target `runs-on: [self-hosted, e2micro]`.
- **Constant values in the script.** Image reference, runner name, limits, restart policy, volume names, swap size, `CONFIG_REV` and `BOOT_REV_EXPECTED` are constants at the top of `main`. `CONFIG_REV` is bumped whenever the flag set changes (it covers the restart policy as of this revision).
- **When does the container get replaced.** When it is missing, or its image digest, its `io.gh-runner.rev` label or its restart policy (`unless-stopped` and 0, read from `docker inspect`) differs from the script's. Replacement waits up to 240 seconds for an idle worker (`docker top` shows no `Runner.Worker`), then exits 75 with `vm-runner: busy running a job`. The old container is stopped and renamed, not removed, until the new one runs; a failure restores it (see the `container` step). A stopped container whose config matches is started, not replaced.
- **Idle race (N3).** The idle check and `docker stop` are two steps; a job assigned in between is interrupted, and GitHub reports it failed or requeues it (unverified). The window is seconds. The plan accepts it and documents it; the alternative (a lock shared with the GitHub service) does not exist.
- **Restart policy limits.** `unless-stopped`: the retry counter lives in dockerd's memory and stops at 5; the policy applies only after 10 s of uptime; a `dockerd` restart does not restart the container. All three leave the runner down until the next scheduled or `main` run, or `docker start` by hand (U-L).
- **Registration.** Happens when the token line is non-empty. Registration with `--replace` overwrites any runner of the same name. A missing registration with an empty token fails with a message that names the cause.
- **Exit codes of the script.** 0 ok; 1 a step failed (the ERR trap prints `failed <step> line <n>`); 75 busy (lock or running job); 2 usage or bad input before any change.
- **Output channel.** As in 001: tool output goes to `/var/log/vm-runner.log` (truncated above 1 MiB at the start of a run); fd 3 carries only lines starting `vm-runner:`. The repository name and token never go to fd 3 or the log. The registration container's output goes to `/dev/null` on success and is reduced to a fixed line on failure.
- **Failure to apply swap** prints `vm-runner: swap skipped (<reason>)` and continues. **Failure to apply the firewall rules fails the run**: the runner must not start unprotected.
- **Root filesystem.** The run container is `--read-only` with two small tmpfs mounts (`/tmp`, `_diag`); `HOME` is on the work volume; the install tree is root-owned (research D11).
- **Timeouts.** Every `docker pull` runs under `timeout 420` (about 700 MB unpacked on a disk that sustains roughly 3.6 MB/s, devops B3), every other `docker` call under `timeout 60`, `docker stop` under 45. The remote wrapper uses `timeout -k 10 900`.
- **Real locking is proven live.** The tests stub `flock` (one stub answers success, one answers 1 to reach the exit-75 branch); only the live overlapping-run check (quickstart Q2) proves the kernel lock.

## Interfaces

### CI step (change to `.github/workflows/ci.yml`, job `vm-setup`)

`ci.yml` gets `schedule:` with one weekly cron entry (a fixed minute off the hour, one day of the week). The `vm-setup` job's `if:` becomes exactly `(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'`. Same two steps (checkout, then the `dilu-env` step). `DILU_KEYS` becomes `"GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO"`. The `run:` block becomes, in outline (the engineer settles the quoting and keeps every Bitwarden value quoted, which `tests/repo.sh` enforces):

```text
pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT
vrc=0; tok=$(GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh token) || vrc=$?
((vrc == 0 || vrc == 27)) || exit "$vrc"
[[ -z $tok ]] || echo "::add-mask::$tok"
dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh
printf '%s\n%s\n%s\n' "$tok" "$GH_RUNNER_REPO" "$(<scripts/vm/runner.sh)" |
  dilu-gcp-ssh --command 'sudo timeout -k 10 900 bash -c '\''set +x; IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'\'''
GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online
exit "$vrc"
```

- The `token` call comes first so a public or wrong repository (exit 25, 26), a bad PAT (20) or a GitHub outage stops the job before the VM changes. Exit 27 (a runner release newer than the pin has been out for more than 45 days; scheduled runs only) is the one failure the step defers: it heals first and fails at the last line.
- `dilu-env` puts every loaded key in the process environment of the whole step, so the step copies the PAT into a plain shell variable, unsets the exported one before `dilu-gcp-ssh` starts, and hands the value to the helper with a per-command assignment only (security recommendation). `GH_RUNNER_REPO` is not a secret and stays exported.
- dilu-runner has no `cat`: the local side uses `$(<file)`. Because `$(<file)` drops trailing newlines, the script ends with `main "$@"` and bash does not need the final newline.
- The `--command` strings are static text: `tests/repo.sh` fails if `tok`, `pat` or `GH_RUNNER_PAT` appear inside one.
- `tests/repo.sh` replaces its `vm-if` rule with the new exact guard, requires exactly one weekly `cron` entry under `schedule:`, and keeps `pull_request` out of `vm-setup`'s reach. `workflow_dispatch` stays out of `ci.yml` (a dispatch could run from another branch), so a manual re-run uses "Re-run all jobs".

### `scripts/ci/gh-runner-api.sh`

Modes: `token` (checks the repository, checks whether the runner is online, prints one line: the token or nothing; on a scheduled run also does the version check) and `online` (polls up to 120 s every 5 s; exit 0 when online). Inputs: `GH_RUNNER_PAT` (validated `^[A-Za-z0-9_]{20,255}$`), `GH_RUNNER_REPO` (validated `^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$`, no `..` segment), optional `GH_RUNNER_NAME` (default `gce-e2micro`), `GH_RUNNER_CURL` (default `/usr/local/libexec/dilu/curl`, a test seam), `GH_RUNNER_NOW` (epoch seconds, a test seam for the clock), `GH_RUNNER_DOCKERFILE` (default `images/gh-runner/Dockerfile`), and from Actions `GITHUB_REPOSITORY` (the infra repository, which the runner repository must not equal) and `GITHUB_EVENT_NAME`. Calls, with headers `Accept: application/vnd.github+json` and `X-GitHub-Api-Version: 2022-11-28`:

| Call | URL | Success |
|------|-----|---------|
| repo | `GET https://api.github.com/repos/<repo>` | 200 and body has `"private"` `:` `true` |
| list | `GET https://api.github.com/repos/<repo>/actions/runners?name=<name>&per_page=100` | 200 |
| token | `POST https://api.github.com/repos/<repo>/actions/runners/registration-token` | 201, body has `"token"` `:` `"<value>"` |
| releases | `GET https://api.github.com/repos/actions/runner/releases?per_page=10` (scheduled runs only, no PAT sent) | 200, per release `tag_name`, `prerelease`, `published_at` |

The patterns tolerate whitespace around the colons (`[[:space:]]*`), because the API's formatting is not a contract (N4). Online test: body matches `"name"` `:` `"<name>"` followed, with no brace or bracket between, by `"status"` `:` `"online"` (U14: the `name` filter may be ignored by the endpoint; the regex still holds). The pinned version is the `ARG RUNNER_VERSION=` line of the Dockerfile, read with `$(<file)` and a bash regex.

**Version check.** From the releases list, skip drafts and prereleases, keep releases whose version is greater than the pin, take the oldest of them, and fail with exit 27 when `now - published_at` is over 45 days. The pin newest: nothing newer, pass. The pin not in the list: the oldest listed release is newer, same rule. Timestamps parse with bash arithmetic (days from civil date), no `date`. The helper prints the token line before it exits 27.

Curl rules (tested): `--proto =https`, `--noproxy '*'`, `-sS`, `--max-time 20`, `--retry 2`, no `-L`, no `-v`, no `--trace`, no `-o`; the PAT reaches curl only as `header = "Authorization: Bearer ..."` on a config piped to `-K -`, built after the charset check so a quote or newline cannot inject a directive. The body is read into a variable with `-w '\n%{http_code}'` and never printed.

Exit codes: 0 ok; 2 bad input; 20 HTTP 401 or 403 (`gh-runner: PAT rejected or lacks Administration access`); 21 HTTP 404 (`gh-runner: repository not found or PAT cannot see it`); 22 other HTTP status (`gh-runner: GitHub answered <status>`); 23 body without the expected field; 24 runner not online after the poll (`gh-runner: runner not online`); 25 repository is not private (`gh-runner: repository is public, refusing`); 26 repository equals `GITHUB_REPOSITORY` (`gh-runner: refusing to use this repository as the runner repository`); 27 a runner release newer than the pin has been out for more than 45 days (`gh-runner: runner version pin is behind, bump it`).

### Stream protocol to `runner.sh`

| Line | Content | Validation on the VM |
|------|---------|----------------------|
| 1 | registration token, or empty | empty, or `^[A-Za-z0-9_=-]{10,200}$` |
| 2 | repository `owner/name` | `^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$`, no `..`; required only when line 1 is non-empty |
| 3 onward | the script text | n/a |

The wrapper exports line 1 as `RUNNER_REG_TOKEN` and line 2 as `RUNNER_REPO`. The script copies them into local variables as its first action after the lock, runs `unset RUNNER_REG_TOKEN RUNNER_REPO` and never prints either. A value that fails validation exits 2 before any change and prints `vm-runner: bad token format` or `vm-runner: bad repository format` (never the value).

### Firewall rules (the same text in `runner.sh` and `boot.sh`)

Fourteen rules, in this order at the top of their chains. Each reject has a TCP twin in front that answers with a reset, because on the VM the default ICMP refusal never reaches the container and the connect hangs. DNS to the metadata resolver stays open; everything else on that address, the RFC 1918 ranges (VPC peers), the tailscale range 100.64.0.0/10 and the host's own listeners (sshd) are refused for traffic that comes from the default Docker bridge `docker0`. A container on another bridge is not covered, so the script passes no `--network` flag (N5).

| # | Chain | Rule |
|---|-------|------|
| 1 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -p udp --dport 53 -j ACCEPT` |
| 2 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -p tcp --dport 53 -j ACCEPT` |
| 3 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -p tcp -j REJECT --reject-with tcp-reset` |
| 4 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -j REJECT` |
| 5 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 10/8> -p tcp -j REJECT --reject-with tcp-reset` |
| 6 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 10/8> -j REJECT` |
| 7 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 172.16/12> -p tcp -j REJECT --reject-with tcp-reset` |
| 8 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 172.16/12> -j REJECT` |
| 9 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 192.168/16> -p tcp -j REJECT --reject-with tcp-reset` |
| 10 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 192.168/16> -j REJECT` |
| 11 | `DOCKER-USER` | `-i docker0 -d 100.64.0.0/10 -p tcp -j REJECT --reject-with tcp-reset` |
| 12 | `DOCKER-USER` | `-i docker0 -d 100.64.0.0/10 -j REJECT` (tailscale peers, CGNAT range) |
| 13 | `INPUT` | `-i docker0 -p tcp -m conntrack --ctstate NEW -j REJECT --reject-with tcp-reset` |
| 14 | `INPUT` | `-i docker0 -m conntrack --ctstate NEW -j REJECT` |
| 15 | mangle `FORWARD` | `-i docker0 -o tailscale0 -j DROP` |

Rule 15 keeps the runner off the tailnet and its accepted subnet routes. `tailscaled` puts its `ts-forward` chain, which accepts `-o tailscale0`, at the top of `FORWARD` again at every start, ahead of the `DOCKER-USER` jump, so a filter rule's position does not hold. The mangle table is traversed before every filter chain and `tailscaled` adds no rule to its `FORWARD` chain. `REJECT` is not allowed in mangle, so this one refusal hangs instead of failing at once. `boot.sh` adds it before it waits for anything. Both scripts add an `ip6tables` twin, best effort and outside `fw_complete`; the other rules are IPv4 only, and the isolation step checks each run that the container has no IPv6 address.

The script writes the three blocks in full dotted form (`iptables` reads `10/8` as a different address). `tests/public.sh` flags any four-octet private address, including these, so step S1 gives it an exact allow-list for the three block literals in `scripts/vm/runner.sh` and `scripts/vm/boot.sh` only, with self-test fixtures that a host address in the same ranges still fails. The blocks are reserved ranges, not an address of the owner's network (Complexity Tracking row).

Rule 15 only restricts, so it is added first, even while a job runs; when it was the only rule missing, the runner is left alone, and when it cannot be added the runner is stopped and the step fails. The runner is stopped before the two chains are rebuilt, and non-empty chains are flushed only when `docker ps` answers that it is stopped or absent; otherwise they stay. `boot.sh` installs into absent or empty chains regardless, since there is nothing to flush. A step checks each rule with `iptables -C`; if any is missing it deletes the ones present and inserts rules 1 to 14 in order (so a half-applied set cannot leave a reject before the DNS accepts). U15 covers whether DNS from the container still works with the rejects and rules 13 and 14 in place; the isolation step proves it each run.

### `scripts/vm/runner.sh` steps

Structure as 001: comments, `main() { ... }`, `main "$@"`. First lines of `main`: `umask 077`, `exec 9>/run/vm-runner.lock`, `flock -n 9` (busy: `vm-runner: busy`, exit 75), truncate `/var/log/vm-runner.log` when it is over 1 MiB, `exec 3>&1 >>/var/log/vm-runner.log 2>&1`, `say()` writing `vm-runner: ...` to fd 3, `set -euo pipefail`, an ERR trap (restores the previous container, below, then prints `vm-runner: failed <step> line <n>`), `say start`. Long-lived children run with `9>&-`. Each step prints `vm-runner: <step> changed|unchanged` (or `skipped <reason>` for swap). Waits and time limits read the clock through one function, so tests can inject it.

| Step | State check | Action |
|------|-------------|--------|
| `docker` | `command -v docker`; poll `docker version --format '{{.Server.Version}}'` up to 60 s | Fails with `vm-runner: docker missing` or `vm-runner: docker not answering`. No change. Always first, before any input handling |
| `input` | Validate token and repository as above | Exit 2 on a bad value. Prints `input unchanged` |
| `swap` | `swapon --show=NAME --noheadings` lists the file as a whole line (or lists `swapfile.new`) and the file is 2 GiB | If not: if free space under 6 GiB, `skipped (low disk)`; else build the file at `swapfile.new` (`rm -f`, `fallocate -l 2048M`, or a `timeout 300 dd` retry when it fails), `chmod 600`, `mkswap`, `swapon`. When an old file is active, `swapoff` it only if the swap in use is under half of `MemAvailable`, under `timeout 120`; then `mv` the new file over it (the kernel lists it as `swapfile.new` until the next boot, where `boot.sh` activates `swapfile`). A listed `swapfile.new` is never unlinked: with the target size it is moved into place, otherwise the step skips until the next boot. If the new file cannot be built, the old one stays. If the old one cannot be switched off, the new one is switched off (same guard and timeout) and removed when that works, else both stay active for the next run. The step prints `swap resize skipped`. Any other failure prints `swap skipped (<reason>)` and continues |
| `sysctl` | `/proc/sys/vm/swappiness` equals 20 | Write 20 with a builtin redirect |
| `firewall` | Fifteen `iptables -C` checks | Insert as above. The `DOCKER-USER` chain must exist, else the step fails the run before any container starts |
| `boot` | Last `vm-boot: rev N` line in `journalctl -u google-startup-scripts.service` | Warn only: prints `vm-runner: boot rev <N> expected <BOOT_REV_EXPECTED>` when it differs, or `boot rev unknown` when the journal has no line. Never fails the run |
| `journal` | Run `journalctl --vacuum-size=64M` every time | `unchanged` when the output says it freed 0B, else `changed` |
| `image` | `docker image inspect <image>@sha256:<digest>` | `timeout 420 docker pull`; on failure prints a hint (`unauthorized`: package must be public; otherwise the daemon's message class, not its text) |
| `volumes` | `docker volume inspect` for each | `docker volume create` |
| `register` | Token non-empty? | If token empty: pass when the state volume holds `.runner` (checked through a throwaway container that overrides the entrypoint), else fail `vm-runner: not registered and no token`. If non-empty: wait for idle, `docker stop` the runner, run the registration container (below) with token and repository on stdin; `changed` |
| `container` | `docker inspect gh-runner`: image digest, `io.gh-runner.rev` label (equal to `CONFIG_REV`), restart policy (`unless-stopped` with 0) and running state match | Missing or drifted: wait for idle, `docker stop gh-runner`, `docker rename gh-runner gh-runner-old`, `docker run -d --name gh-runner ...` (flags below), then `docker rm gh-runner-old`. Stopped but matching: `docker start gh-runner`. `changed`. If any command after the stop fails, the ERR trap removes the new container, renames `gh-runner-old` back, starts it and prints `restored previous container` |
| `isolation` | `docker exec gh-runner bash -c '...'` as the container user | Checks: `id -u` is not 0; `/var/run/docker.sock` is absent; `/dev/tcp/169.254.169.254/80` refuses at once (under 1 s, not a timeout); `getent hosts github.com` resolves; no global or ULA address in `/proc/net/if_inet6`; `/dev/tcp/fd20:ce::254/80` does not connect. Any failure exits 1 with the failing check named. Prints `isolation unchanged`. A failed isolation or health check also stops the container and runs the probe's four checks in a throwaway `gh-runner-diag` container from the pinned image (default bridge, no capabilities, read-only, under `timeout 40`), because the pinned image may not name the failing check. It prints each failing check with its status, and how many packets the metadata and host reject rules counted meanwhile |
| `health` | `docker inspect` running after 20 s | Fails `vm-runner: container not running` with the last log line class (`auth`, `metadata`, `other`) |
| `prune` | Run `docker image prune -a -f` after the container is up | `changed` when it reports reclaimed space |
| `df` | Print `vm-runner: df <GiB free>` for the stateful partition | Pure report so a disk trend shows in CI logs |
| end | | `say ok` |

The script uses no `curl`, no `wget`, no network tool other than `docker pull`, no `printenv`, no `set -x`.

**Container flags.** Registration container: `docker run --rm -i --dns 169.254.169.254 --dns-search . --user 0 -e RUNNER_ALLOW_RUNASROOT=1 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --memory 256m --pids-limit 128 -v gh-runner-state:/state <image> register`. It removes the image's three state symlinks, lets `config.sh` write real files into the container's own layer, copies `.runner`, `.credentials` and `.credentials_rsaparams` into `/state` with mode 0400 and owner 10001, and exits; the layer, with its `.env` and `.path`, is discarded (critic M1; U-B is a blocker). Run container: `docker run -d --name gh-runner --dns 169.254.169.254 --dns-search . --init --restart unless-stopped --memory 256m --memory-swap 512m --cpus 1 --cpu-shares 128 --oom-score-adj 1000 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges --ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=32m --tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 -e HOME=/home/runner/_work/_home --stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 -v gh-runner-state:/state:ro -v gh-runner-work:/home/runner/_work --label io.gh-runner.rev=<CONFIG_REV> <image>`. Never `--privileged`, any `--network`, `--pid host`, `--ipc host`, `--device`, `--cap-add`, `--security-opt apparmor=unconfined` or `seccomp=unconfined`, a `:rw` state mount, a restart policy other than `unless-stopped`, the Docker socket. Every `docker run` in `runner.sh`, the throwaway checks included, passes `--dns 169.254.169.254 --dns-search .` (research, "Container DNS").

### `images/gh-runner/` contract

- **Dockerfile.** Stage `fetch`: `FROM debian:bookworm-slim@sha256:<pin>`, `ADD --checksum=sha256:<hash> <release url for ${RUNNER_VERSION}> /runner.tgz`, `tar -xzf` into `/runner`. Final stage: same base digest; `apt-get install -y --no-install-recommends ca-certificates git curl libssl3 libstdc++6 zlib1g libgcc-s1` (drop any already present after measuring); remove apt lists; strip setuid and setgid bits (`find / -xdev -perm /6000 -type f -exec chmod a-s {} +`); `useradd --uid 10001 --home-dir /home/runner runner` (no home directory creation); `COPY --from=fetch /runner /home/runner` left **root-owned**, `chmod -R go-w`; create the mount points `/state`, `/home/runner/_work` and `/home/runner/_diag` (only `_work` owned by 10001; the `_diag` tmpfs sets its own uid); root-owned symlinks `/home/runner/.runner`, `.credentials` and `.credentials_rsaparams` pointing at `/state/...`; `COPY` entrypoint, probe, `clean.sh` and hooks to `/opt/gh-runner` (root-owned, 0755); `ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 DOTNET_EnableDiagnostics=0 DOTNET_gcServer=0 DOTNET_gcConcurrent=0 ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/gh-runner/hooks/job-started.sh ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/gh-runner/hooks/job-completed.sh`; `USER 10001`; `WORKDIR /home/runner`; `ENTRYPOINT ["/opt/gh-runner/entrypoint.sh"]`; labels `org.opencontainers.image.source`, `org.opencontainers.image.revision` and the runner version. `ARG RUNNER_VERSION` and the checksum sit on adjacent lines so a version bump edits both. The image contains no `.env` and no `.path`.
- **entrypoint.sh** (`#!/bin/bash`, `set -euo pipefail`). Mode `register` (runs as root in the one-shot container): read line 1 (token) and line 2 (repository) from stdin, validate with the same patterns (exit 2 on a bad value, never echoing it), remove the three symlinks, export `ACTIONS_RUNNER_INPUT_TOKEN` and `ACTIONS_RUNNER_INPUT_URL`, run `./bin/Runner.Listener configure --unattended --name gce-e2micro --labels e2micro --work _work --replace --disableupdate`, copy the three files into `/state`, `chown 10001:10001` and `chmod 0400` them, print `registered`. Mode `run` (default, uid 10001): `mkdir -p "$HOME"`, run the probe (below); refuse with exit 78 when `/state/.runner` is missing; `exec /home/runner/bin/Runner.Listener run` directly (the `run.sh` wrapper copies a file into the install tree on every loop and would need a writable tree; U-G checks SIGTERM handling). No copying from `/state`: the symlinks read it in place. Any other mode exits 2.
- **probe.sh** (sourced by the entrypoint and the job-started hook). First waits for general egress (`getent hosts github.com` resolves), retrying for about 30 s (critic M8). Then one strict check: a TCP connect to `169.254.169.254` port 80 must be refused within 1 second. A connect that succeeds, a timeout, or no egress after 30 s all fail. The IPv6 metadata address and port 22 on the bridge gateway are checked the same way. A failure prints `vm-runner-image: probe failed: <dns|metadata4|metadata6|gateway-ssh>` with the connect status for the last three (124 hung, 0 connected), then `vm-runner-image: metadata or host reachable, or firewall not ready`, and returns 1. No address is printed.
- **clean.sh** (called by both hooks). Remove every non-underscore entry under `/home/runner/_work` and everything under `/tmp`; empty `/home/runner/_work/_home` and recreate it. When free space on `/home/runner/_work` is below 3 GiB remove `_tool` and `_actions`; below 2 GiB print `disk low` and return 1. Fixed absolute paths only, no variable in an `rm` operand.
- **hooks/job-started.sh.** Run the probe and exit 1 when it fails (a rule lost at runtime stops the next job), then `clean.sh`, and exit 1 if it did.
- **hooks/job-completed.sh.** `clean.sh` without the disk check, then kill every process of the runner uid other than itself, its ancestors (the worker and listener tree) and PID 1, by iterating `/proc` with builtins. Never fails the job (`|| true` on removals and kills).

### Boot hook `scripts/vm/boot.sh`

Runs as root on each boot from `startup-script` metadata, which holds the script text, not a URL. It starts with `BOOT_REV=<n>` (bumped on every change) and prints `vm-boot: rev <n>` first, so the startup-script journal shows which version ran (critic M9); `runner.sh`'s `boot` step and quickstart Q3 compare it with the repository, and the quickstart gives a drift-check command. In order: wait up to 120 s for Docker and the `DOCKER-USER` chain; install the fifteen firewall rules (the same text as `runner.sh`); activate the swap file if present and not active; write swappiness 20; then, only if the rules are confirmed present, `docker start gh-runner` when that container exists and is not running (Docker may already have restarted it at `dockerd` start; its probe fails closed until the rules exist, and the hook stops and starts it around a rule rebuild). Prints one line per outcome (rules added, rules present, chain wait timed out, swap on, swap absent, container started, container absent) to the startup-script journal. Always exits 0. No secrets and no network calls. It does not create the swap file or the container (the CI run does). If the chain never appears, the container is stopped. Test seam: the script's path constants (`/proc/sys/vm/swappiness`, the swap file path) and its wait limit are plain variables set at the top of `main`, so `tests/vm-runner.sh` can copy the text with scratch paths and a small limit, the same technique `tests/vm-setup.sh` uses.

### Image workflow `.github/workflows/runner-image.yml`

| Job | Trigger | Permissions | Steps |
|-----|---------|-------------|-------|
| `build` | `pull_request` touching `images/gh-runner/**` or the workflow | `contents: read` | checkout (SHA, `persist-credentials: false`), setup-buildx (SHA), build with `load: true`, smoke test, size check; no login, no push |
| `publish` | `push` to `branches: [main]` touching the same paths, and `workflow_dispatch`; job-level `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'` | `contents: read`, `packages: write` | checkout (SHA, `persist-credentials: false`), setup-buildx (SHA), build once with `load: true` and `provenance: false`, smoke test (before any login), then login (password `${{ github.token }}`), `docker tag` and `docker push` the image that was tested as `ghcr.io/sudtanj/gh-runner:sha-<12 hex>`, read the digest from the push output, write it and the sizes to `$GITHUB_STEP_SUMMARY` |

Both have `timeout-minutes` (15), concurrency per ref, `runs-on: ubuntu-24.04`, and no build cache (`cache-from`, `cache-to` and `type=gha` are forbidden by `tests/repo.sh`).

**Smoke step** (the image's test; every `docker run` uses `--network none`):
1. `--entrypoint bash`: `id -u` is 10001; `command -v sudo docker` finds nothing; `find / -xdev -perm /6000 -type f` prints nothing; the install tree is not writable (`test ! -w /home/runner/bin`); `.env` and `.path` do not exist; the three state symlinks exist; `Runner.Listener --version` and `git --version` run, and the real listener starts with no network.
2. The same `--version` run under `--read-only` with the `/tmp` and `_diag` tmpfs mounts and `HOME` on a tmpfs at `_work` (the read-only layout, U-F).
3. `run` mode: `docker run <image> run` exits 1 (no egress, so the probe fails closed). `register` with `bad` on stdin exits 2 and prints nothing containing `bad`. An unknown mode exits 2.
4. Hooks (critic M4): `--tmpfs /home/runner/_work:uid=10001`, then in bash: create a fake workspace directory with a file, `_tool/x`, `_actions/y`, a populated `_home`, and start a stray `sleep` as the runner user in the background; run `/opt/gh-runner/hooks/clean.sh`, assert the workspace is gone, `_tool` and `_actions` remain and `_home` is empty; start the stray process again and run `/opt/gh-runner/hooks/job-completed.sh`, assert the stray process is dead and the calling shell survived.
5. `docker image inspect` size is under the ceilings.

### Scheduled run and version check (no second workflow)

See "CI step" and the helper's version check above. The scheduled run is the `vm-setup` job: it heals (starts a stopped container, re-registers a deleted runner) and then, on a scheduled run only, fails with exit 27 when a runner release newer than the pin has been out for more than 45 days. It writes no issue, artifact or package. **Risk R11:** GitHub disables scheduled workflows in public repositories after 60 days without repository activity (documented, not re-read, U-M). A push to `main` re-arms it. The quickstart has the re-enable note and the runbook a line to check the schedule.

### Dependabot `.github/dependabot.yml`

Three lines, flow style (`tests/repo.sh` reads only `.github/workflows/`):

```text
version: 2
updates:
  - {package-ecosystem: github-actions, directory: /, schedule: {interval: weekly}}
```

It bumps the action SHA pins (keeping the version comment). It does not bump the base-image digest, `RUNNER_VERSION` or its checksum (the owner does, on the 45-day reminder) or the digest in `runner.sh` (a manual line per image release).

### Constitution, tests and docs interfaces

- `tests/repo.sh` learns: file `runner-image.yml` may hold jobs `build` and `publish` without a `container:`; those jobs must pass the rules in the amendment; `publish` must have the `if` guard above, `push: branches: [main]`, and `persist-credentials: false` on every checkout in both jobs; `github.token` may appear once, on a `password:` line under `docker/login-action`, in `publish` only; no `secrets.` context, no `cache-from`, `cache-to` or `type=gha`; `ci.yml`'s weekly `schedule:` and the new `vm-setup` guard; `vm-setup` keeps exactly two steps and its `DILU_KEYS` line may name only the six keys above; every job whose `runs-on` contains `self-hosted` sets `timeout-minutes` of 20 or less and its workflow has no `pull_request` trigger (the infra repository has no such job today; a runner registered to another repository would never pick it up, so the rule guards against a later mistake). `vm_jobs` still counts one.
- `tests/image.sh`: three text checks (both `FROM` lines carry `@sha256:` and 64 hex digits; the tarball `ADD` carries `--checksum=sha256:` and 64 hex digits; the final `USER` is numeric and not 0) and the Dependabot file. Everything else about the image is the smoke test.
- `tests/vm-setup.sh` job-text checks accept the multi-line run block with two `dilu-gcp-ssh` calls, require the exact first command, and require the second command's text.
- **Test harness for `tests/vm-runner.sh`** (critic M2, M3). The script runs from a copy with its lock, log, swap, state and swappiness paths replaced by scratch paths (the `check_runtime` technique). Stubs, as exported shell functions: `docker`, `iptables`, `swapon`, `mkswap`, `fallocate`, `dd`, `journalctl`, `flock`, `timeout`, `sleep`, `df`, `chmod`, `mkdir`, `mv`, `getent`. Each stub logs its argv (and the stub `docker` its stdin) to a capture variable so the test reads call order and arguments. `timeout` passes through its command; `sleep` and every wait read an injectable clock (a function the copy sources, advancing a counter) so a 240 s wait costs no time. `flock` has two stubs: one returns 0 and one returns 1 to reach the exit-75 branch. Real kernel locking is not tested here; the live overlapping-run check (Q2) proves it.
- README: a layout line for each new file, how the runner works, the two Bitwarden keys, the image bump, the weekly schedule and the 60-day auto-disable note, the one-time owner steps, the label to use, the line that the runner is not a sandbox and serves one private repository.

## Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|-----------------------|------------|--------------------------------------|
| Image jobs outside dilu-runner (amendment 1.3.0) | A Docker build needs a daemon and BuildKit | A build inside dilu-runner has no daemon; moving the build to the owner's laptop makes the image unreproducible |
| `GITHUB_TOKEN` as `github.token` in one job | Publishing to ghcr.io from CI | A PAT in CI breaks Principle II and adds a stored secret |
| Private curl by path in dilu-runner | CI must call the GitHub API and the image has no `curl` on `PATH` | A new dilu-runner helper is cleaner but needs a change and a digest bump in another repository (open question 3) |
| Second script and second SSH session | Keeps the token out of `setup.sh`; separate failure domain (D8) | Folding into `setup.sh` is smaller but couples both and puts the token in every stream |
| `tests/vm-runner.sh` adapted from `tests/vm-setup.sh` | The new script needs the same structure checks | Parametrising the old test is a refactor of 600 lines for one more file; defer until a third script exists |
| `startup-script` boot hook that also starts the container (owner step) | Firewall rules and swap are kernel state lost at reboot; Docker restarts an `unless-stopped` container at `dockerd` start, before the rules exist, so the hook installs them (stopping and starting the container around a rebuild) and starts the runner behind them (security B2) | Relying on the probe alone: it fails closed, but a container that retries in a loop until the next run is a worse failure mode than a hook that applies the rules at boot |
| `--restart unless-stopped` | Retries a crashed listener without the boot race | `no` leaves the runner down after any crash; `always` reopens the boot race. Limits: in-memory counter capped at 5, a `dockerd` restart leaves it down (R10) |
| Non-ephemeral runner | PAT rule (D3) | Ephemeral needs the PAT on the VM |
| `--disableupdate` plus a weekly scheduled `vm-setup` run | The root-owned, read-only install tree (security B3) would break self-update; the scheduled run closes the 63-day cliff (devops B1) and heals (B2) | Self-update (devops B1 option a) needs a writable tree the jobs can also write |
| Weekly `schedule:` on `ci.yml` | Nothing else notices a runner that is offline or too old between pushes | A second workflow and a second Bitwarden-reading job (rejected by the lead); a manual check is the chore that gets forgotten |
| Custom image kept (devops 5.1 rejected) | The owner asked for a customised image; it also removes `sudo`, the Docker CLI and setuid binaries | The official image is simpler to run but larger and ships a passwordless `sudo` |
| Smoke step in the image workflow (hooks, fail-closed probe, read-only layout) | The image's shell code is only proven by running it | Text mutation tests prove a file says something, not that it works (critic M11b) |
| Digest bump by pull request | Pin by digest, no write token in CI | Automatic bump needs a token with `contents: write` |
| Dependabot file (3 lines, actions only) | Keeps action SHAs from going stale | A manual calendar chore; Dependabot cannot bump the runner version or the base digest, so the 45-day reminder stays |
| RFC 1918 block literals allow-listed in `tests/public.sh` | The firewall rules must name the three blocks in dotted form, and the public-repo check flags four-octet private addresses | Writing `10/8` is read by `iptables` as another address; building the literals from parts hides them from the check instead of stating the exception |

## Implementation steps

Order and parallelism: tests come before the code they check, inside every step. S1 first (the tests enforce the constitution). S2, S3, S4 and S5 run in parallel after S1. S6 (owner) needs S3 merged, because the package must exist before it can be made public. S7 needs S3 and S6. S5 merges only after S7, because `runner.sh` pins a real digest. S8 needs S4, S5 and S7. S9 needs S8. Pull requests: PR1a = S1, PR1b = S2 and S3, PR2 = S4, S5 and S8 (after S7), PR3 = S9 evidence if any doc changes. PR2 is opened only after the test and code tasks of S4, S5 and S8 are all done (critic M6). Every PR reaches `main` with green CI.

### S1. Constitution 1.3.0, `tests/repo.sh` and `tests/public.sh` rules (PR1a, first)

**Goal.** Allow the two image jobs and `github.token` under strict rules, add the self-hosted rule, allow-list the three firewall block literals, and keep the tests green.
**Files.** `.specify/memory/constitution.md` (principles I and II text, version 1.3.0, amended date), `tests/repo.sh` (rules and fixtures), `tests/public.sh` (allow-list and fixtures), `CLAUDE.md` and `README.md` lines that state "every job".
**Acceptance.** `tests/repo.sh` passes on the current `ci.yml` and on a fixture `runner-image.yml`; each violation fails with its own tag: image job in another file, job name not `build` or `publish`, `packages: write` on `build`, any `secrets.` reference, `github.token` outside the login `password:` line of `publish`, an action not pinned by SHA, a checkout without `persist-credentials: false` in an image job, `publish` without the exact `if` guard or without `push: branches: [main]`, a cache key (`cache-from`, `cache-to`, `type=gha`), a Bitwarden or `dilu-env` use in an image job, `id-token`, `pull_request_target`; for any job with `self-hosted` in `runs-on`: `timeout-minutes` above 20 or absent, or a `pull_request` trigger in its workflow. `tests/public.sh` allows the three RFC 1918 block literals only in `scripts/vm/runner.sh` and `scripts/vm/boot.sh`, and still fails a host address in those ranges and the blocks in any other file. Existing fixtures still pass. The `vm-setup` schedule and guard rules wait for S8 (they would fail the current `ci.yml`).
**Constraints.** Keep the line-based parser style; fail closed on forms it cannot read.

### S2. Image files and `tests/image.sh` (PR1b, parallel)

**Goal.** The Dockerfile, entrypoint, probe, `clean.sh` and hooks per the contract, and the three text checks.
**Files.** `tests/image.sh`, then `images/gh-runner/Dockerfile`, `entrypoint.sh`, `probe.sh`, `clean.sh`, `hooks/job-started.sh`, `hooks/job-completed.sh`.
**Acceptance.** `tests/image.sh` passes with fixtures for: both `FROM` lines carry `@sha256:` and 64 hex digits; the tarball `ADD` carries `--checksum=sha256:` and 64 hex digits; the final `USER` is numeric and not 0 (AC-015). `bash -n` is clean on the shell files. Everything else is proven by the smoke step (S3). The engineer resolves the base image digest with `wget` against the registry API (the planning machine has no `curl`), takes the runner version and checksum from the release notes and records that the checksum was cross-checked against a streamed download (v2.339.1: both gave `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` on 2026-12-27), and records measured sizes in research.md after the first build. U-B (the registration layout) is settled here before anything else is built on it.
**Constraints.** Nothing runs Docker locally. The build happens in CI (S3). Entry script reads the token only with `read -r`, never from arguments. The registration container, not the run container, may set `RUNNER_ALLOW_RUNASROOT`.

### S3. Image workflow and Dependabot (PR1b, after S1 and S2)

**Goal.** Build and smoke-test on PRs, publish from `main` only, keep action pins current.
**Files.** `.github/workflows/runner-image.yml`, `.github/dependabot.yml`, a `tests/image.sh` check for the Dependabot file, workflow text rules already in `tests/repo.sh` (S1).
**Acceptance.** AC-014, AC-016, AC-025, AC-029: path filters, job permissions, SHA pins, `persist-credentials: false`, the publish guard, `provenance: false`, the smoke step as listed in "Image workflow" before any login, a single build that is smoke-tested and then pushed, size ceilings, digest in the summary, no cache. The first run on `main` publishes the image and prints a digest.
**Constraints.** Resolve each action's SHA at implementation time from the action's release page; write the tag as a comment as `ci.yml` does. `timeout-minutes: 15`. No `secrets.` context. The login password line is `${{ github.token }}`.

### S4. CI helper `scripts/ci/gh-runner-api.sh` and `tests/runner-api.sh` (PR2, parallel)

**Goal.** The `token` and `online` modes, the version check and their exit codes.
**Files.** `tests/runner-api.sh`, then `scripts/ci/gh-runner-api.sh`.
**Acceptance.** AC-012, AC-013, AC-023 (helper half) and AC-024 against an exported stub function used through `GH_RUNNER_CURL`: online runner gives an empty token and no POST; offline gives a POST; HTTP 401, 403, 404, 500 map to exit 20, 21, 22; a body without `token` exits 23; a public repository exits 25 before any list or token call; the infra repository exits 26; a poll that never goes online exits 24 after bounded polls, pausing with `read -t`; the version check (scheduled event only, stub clock `GH_RUNNER_NOW`): the oldest release newer than the pin being 46 days old exits 27 after the token line is printed, 45 days exits 0, the pin newest exits 0, the pin missing from the 10 listed uses the oldest listed, prereleases and drafts are skipped, no version check on a `push` event; whitespace variations in the JSON (`"private":true`, `"private" : true`) all parse; no PAT is sent to the releases call; bad inputs (space, newline, `..`, quote, 101 characters, empty; a PAT with a quote or newline, outside the charset, 256 characters) exit 2 before any call; the stub records that the PAT arrived only on the stdin config and never in argv, and that the curl flags include `--proto =https` and `--noproxy` and exclude `-L`, `-v`, `--trace`; no case prints a response body or header; a stub that echoes the PAT in a header proves nothing leaves on stdout or stderr.
**Constraints.** Bash builtins only (`printf`, `[[ =~ ]]`, `read -t` for the poll pause: `read -r -t 5 <> <(:)`). No `cat`, `sleep`, `grep`, `sed`, `date`. The script must be runnable under `set -euo pipefail` in dilu-runner's bash 5.3.

### S5. `scripts/vm/runner.sh`, `scripts/vm/boot.sh`, `tests/vm-runner.sh` (PR2, parallel with S2 to S4, merge after S7)

**Goal.** The VM script per the steps table, and the boot hook.
**Files.** `tests/vm-runner.sh` first, then `scripts/vm/runner.sh`, then `scripts/vm/boot.sh`.
**Acceptance.** AC-001 to AC-009 and AC-026, AC-027 (argv half). Structure checks adapted from `tests/vm-setup.sh` (wrapper, top level, lock, fd 3, `vm-runner:` prefix, ERR trap, no `set -x`, no `printenv`, truncated copies fail `bash -n`). Behaviour checks use the harness in "Test harness" above. Cases: an all-present run prints `unchanged` for every changing step and issues no `docker run`, `rm`, `stop`, `pull`, `volume create`, `iptables -I`, `swapon`, `mkswap`, `fallocate` or `dd` call; a first run issues each create once, in order; the stub `docker` records argv and stdin, so the test proves the token appears only on stdin and never in argv, environment or logs; Docker missing or not answering stops before any other call; bad token or repository values exit 2 with no stub call after `docker version`; the container argv has every flag of the plan and none of the forbidden ones (mutation fixtures, including any `--network` flag and a restart policy other than `unless-stopped`); a container whose `docker inspect` answer shows a different restart policy or label is replaced once, one with matching config is only started; registration uses root only in the one-shot container, with the stdin protocol; swap uses `fallocate` and retries with `dd`; a failing `swapon` prints `swap skipped` and the run ends `ok`; a missing firewall chain fails the run; the isolation step fails with the named check for each of uid 0, socket present, metadata not refused at once, DNS not resolving, a global IPv6 address, the IPv6 metadata address connecting; a replacement that fails after the old container stopped renames it back and starts it; a running job delays replacement, then exit 75; the `flock`-returns-1 stub exits 75 and prints `busy`; `vm-runner.log` over 1 MiB is truncated; the `boot` step warns on a rev mismatch and never fails; the fourteen rules appear in the same text in `runner.sh` and `boot.sh`; `boot.sh` (run from a copy with scratch paths and a small wait limit) prints `vm-boot: rev`, installs rules before any `docker start`, never starts the container and exits 0 when the chain never appears, and makes no network calls.
**Constraints.** Bash 4 features only. No `curl`, `wget`, `printenv`. Image digest constant in the form `ghcr.io/sudtanj/gh-runner@sha256:<64 hex>` (the real digest from S7; fixtures use a dummy one). Tests use only builtins; the image has no `mktemp`, `rm`, `tee`. Long-lived children use `9>&-`. `docker stop`, `docker rm` and `docker run` for the runner container never run while a job is active (idle wait, then exit 75).

### S6. Owner setup (owner, no repository change)

The owner does, in this order (details in [quickstart.md](./quickstart.md)): create the runner repository's fine-grained PAT (90 days); add `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to Bitwarden and give the CI machine account read on them; move `BWS_ACCESS_TOKEN` into the `vm` environment and delete the repository secret (security B1); decide the open questions in one sitting (task T004); after S3's first publish, make the ghcr package public and limit its Actions access to this repository; run the VM checks U1, U2, U3, U4, U15 and the CI curl check U6; check that the VM's service account is not the default compute account and that the CI deploy account cannot set instance metadata; set the infra repository's fork approval and the runner repository's settings; after S5 merges, paste `scripts/vm/boot.sh` into the `startup-script` metadata key.

### S7. First publish and digest (after S3 and S6)

**Goal.** A published image whose digest the script can pin.
**Acceptance.** The `publish` job's summary shows `sha256:<64 hex>`, sizes within the ceilings (or the ceilings are updated in this file with the measured numbers and a reason), the package is public with access limited to this repository, and an anonymous `docker pull` of the digest works from the VM (quickstart Q0). The pull request that pins the digest names the previous digest, or "none" for the first.

### S8. Wire the job (PR2, after S4, S5 and S7)

**Goal.** `vm-setup` runs the second session and the online check, weekly as well as on push.
**Files.** `tests/repo.sh` and `tests/vm-setup.sh` rules first (the new guard, the weekly cron, the run-block rule, the `DILU_KEYS` allow-list), then `.github/workflows/ci.yml`, `scripts/vm/runner.sh` (digest), `README.md`, `CLAUDE.md`.
**Acceptance.** AC-011, AC-012, AC-023 (workflow half): two steps still, `DILU_KEYS` exact, the PAT unset before the first `dilu-gcp-ssh`, mask line before any `dilu-gcp-ssh`, no `tok`, `pat` or `GH_RUNNER_PAT` in a `--command` string, no `${{` in the run block, Bitwarden values quoted, no `GITHUB_ENV` or artifact, the new exact `if`, exactly one weekly cron. All tests green. First live run: runner shows `online` and the job passes. Owner check (AC-028): the repository's secret list is empty and `BWS_ACCESS_TOKEN` sits in the `vm` environment.
**Constraints.** The sum of the two remote windows (840 + 900 s) exceeds the 20-minute job limit on paper. If the first live run shows `setup.sh` ends in seconds, leave it; do not raise the job limit (`tests/repo.sh` caps it at 20 minutes). Record the measured durations here.

### S9. Live proof and docs (owner plus engineer)

Run quickstart Q1 to Q11. Record the measured idle memory, in-job memory, image sizes, journal findings, disk throughput and the verified or refuted unverified items in research.md. Update README.

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Static | `bash -n` on every `*.sh`, including the Dockerfile's shell scripts | `ci.yml` syntax step (it globs `**/*.sh`) |
| Static | `tests/repo.sh`, `tests/public.sh`, `tests/vm-setup.sh` still green with the new workflow and the changed job | dilu-runner |
| Behaviour | `tests/vm-runner.sh`: structure, truncated copies, stubbed runs (all-present, first run, docker missing, bad input, swap fail, firewall fail, replacement failure and restore, restart-policy drift, busy lock via the `flock` stub, flags, stdin-only token, boot hook order and seam) | dilu-runner |
| Behaviour | `tests/runner-api.sh`: status mapping, private and infra-repo checks, the version check at its boundaries (stub clock), no body or header printed, PAT on stdin only, curl flags, whitespace-tolerant parsing, input validation, poll timeout | dilu-runner |
| Static | `tests/image.sh`: base and tarball digests, final `USER`, Dependabot file | dilu-runner |
| Build and behaviour | Image build and the smoke step (tree, files, hooks against a fake tree and a stray process, fail-closed `run` mode, bad modes, read-only layout), size ceilings | `runner-image.yml` `build` (PR) and `publish` (main) |
| Live | Quickstart Q0 (anonymous pull), Q1 (first run online), Q2 (second run all `unchanged`; overlapping runs prove the kernel lock), Q3 (reboot and `BOOT_REV`), Q4 (workspace cleaned, disk returns), Q5 (isolation from a job), Q6 (PAT rotation), Q7 (forced re-registration), Q8 (removal), Q9 (the scheduled run heals and reminds), Q10 (firewall and DNS from a container), Q11 (kill the listener: it returns, the rules are unchanged) | Owner and the `vm-setup` job |
| Property | The invariants below | qa, as bash loops over generated inputs in the test files |

Mapping of AC to test is in the spec table and tracked in tasks.md.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Repository check | Runner repository is public, or equals this repository, or the PAT cannot see it | Helper exit 25, 26, 21 | Job fails before any VM change (push and scheduled runs alike) | `tests/runner-api.sh` |
| PAT | Expired (90 days), revoked, wrong repository, missing Administration permission | HTTP 401, 403 or 404 from the helper | Job fails with a message that names the PAT or the repository; nothing changes on the VM; a runner already online keeps working | `tests/runner-api.sh`; Q6 |
| GitHub API | Down, slow, returns garbage | `--max-time 20`, `--retry 2`, status map, parse check | Exit 22 or 23; no retry beyond curl's own; job fails | `tests/runner-api.sh` |
| Token | Older than one hour or malformed | Format check on the VM; registration failure | Exit 2 before any change, or registration fails: previous state stays, container keeps running | `tests/vm-runner.sh`; Q7 |
| Stream | Dropped before the script is read | Wrapper `read` gets EOF; truncated script fails `bash -n` | Nothing runs; job fails (non-zero exit) | `tests/vm-runner.sh` truncation |
| Docker | Missing, daemon not up, hung | `command -v`, 60 s poll, per-call `timeout` | Fails first with `docker missing` or `docker not answering`; no change | `tests/vm-runner.sh` |
| Image | Private package, tag moved, digest wrong, registry down, disk full during pull | Pull failure under `timeout 420` | Fails with the hint class; previous container keeps running | `tests/vm-runner.sh` stub failing pull; Q0 |
| Volumes | Create fails | `set -e`, ERR trap | Fails with the step name | stub |
| Swap | Kernel refuses, holes, low disk, create fails halfway | `swapon` status, free-space check | `fallocate` then `dd` retry, else `swap skipped (reason)`; a half-written file is removed before the next try | stub |
| Firewall | `iptables` missing, no `DOCKER-USER` chain, partial rule set | `-C` and `-I` exit status | Run fails; no container is (re)started in this run; an already-running container keeps running; the rule set is deleted and re-inserted whole | stub |
| Firewall at runtime | Rules flushed after start (dockerd restart, manual flush) | Probe in the job-start hook | The next job fails at start with the probe message; the next run re-applies the rules | smoke step (probe fails closed); Q10 |
| Reboot | Boot hook missing or late | No `docker start` | Container stays stopped (fail closed); the next scheduled or `main` run starts it | Q3 |
| Reboot | Probe passes during network start-up | Probe needs working egress (30 s retry) and an immediate refusal | Unreachable or timeout counts as exposed, so it fails closed | smoke step |
| Boot hook | A stale or edited hook | `BOOT_REV` in the boot log differs from the repository (`runner.sh` warns; Q3; drift check) | Warning only; owner pastes the current file | `tests/vm-runner.sh`; Q3 |
| Register | Name taken, GitHub rejects, registration layout wrong (U-B) | Registration container exit status | `register` fails; state volume unchanged; `--replace` handles name clashes | stub; first live run |
| Container | `docker run` fails (flags), OOM at start | Exit status, `health` step | Fails with the step name; the old container was renamed, not removed, so the ERR trap restores and restarts it (`restored previous container`) | stub |
| Replace while busy | A job is running, or one is assigned between the idle check and the stop | `docker top` shows `Runner.Worker`; the race is not detectable | Waits up to 240 s, then exit 75 `busy running a job`; a job assigned in the race window is interrupted and GitHub fails or requeues it (accepted, N3) | stub |
| Listener crash | OOM kill, crash after 10 s of uptime | Docker's policy | Restarted up to 5 times, running the entrypoint and probe each time | Q11 |
| Runner down for good | Counter exhausted (5), `dockerd` restarted, exit code 0 | `online` poll; next run | The next scheduled or `main` run starts the container; the owner can `docker start gh-runner` (R10) | stub (stopped matching container is started); Q9 |
| Runner offline in GitHub | Network, deleted runner, 14-day expiry | CI `online` poll times out (exit 24) | Job fails; next run sees no online runner and passes a token | Q7 |
| Runner too old | A release newer than the pin has been out over 45 days | Exit 27 on the scheduled run, after healing | Job fails last (reminder email); owner bumps version and checksum | `tests/runner-api.sh` |
| Schedule stops | GitHub disables scheduled workflows after 60 days without activity (public repository) | No weekly run appears | Silent; the runbook says to check and re-enable (R11) | none (documented, U-M) |
| Hooks | Cleanup fails, disk low, probe fails | Hook exit status | Job fails at start with `disk low` or the probe message; completion hook never fails the job | smoke step; Q4 |
| OOM | A job exceeds 256 MiB of RAM and 256 MiB of swap | Container killed | Job fails; VM survives; Docker restarts the container (up to 5) | Q5 variant, Q11 |
| Disk | Work volume, logs, images fill the disk | Start hook guard, log caps, `prune -a`, journal vacuum, log truncation | Job fails early instead of the VM filling | Q4 |
| Journal | Volatile journal eats RAM | `journal` step vacuums to 64 MB each run | Bounded | stub |
| Image build | Checksum mismatch, base moved, tarball URL gone | `ADD --checksum` fails | Build fails; nothing published | build job |
| Publish | Run from a branch or by dispatch off `main`; `packages: write` denied; package linked to another repository | Job-level `if`; push fails | Job skipped or fails; the script keeps the old digest | `tests/repo.sh`; publish job |
| Public repo | A repository name, token or PAT lands in a file or log | `tests/public.sh`, mask line, review | Blocked at PR, or treat as leaked: rotate the PAT, delete and re-register the runner | `tests/public.sh`, `tests/runner-api.sh` |
| Concurrency | Two `vm-setup` runs | CI concurrency group; `flock` | Second waits, or exits 75 | stub (exit-75 branch); Q2 (kernel lock) |
| Secret location | `BWS_ACCESS_TOKEN` still a repository secret | Owner check (AC-028) | Any branch workflow can read it; the owner fixes before the first live run | Q1 pre-check |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **The PAT or the registration token leaked: into a public log, a process list, `docker inspect`, or the VM's disk, or `BWS_ACCESS_TOKEN` was readable from a branch.** Prevented by the stdin-only curl config with a charset-checked PAT, masking before first use, no API bodies printed, `--proto =https` and no redirects, the PAT unset from the step environment before any SSH call, a static remote wrapper with the token read from stdin and `unset` after use, a stdin-fed registration container, the token moved into the `vm` environment, `tests/runner-api.sh` and `tests/vm-runner.sh` checking argv and environment of every stub call, and `tests/public.sh`. A leak means: rotate the PAT, delete the runner in GitHub, re-register; if `BWS_ACCESS_TOKEN` leaked, rotate it too.
2. **A job escaped to the VM, the VPC or the GCP identity, or planted a foothold.** Prevented by a non-root uid, dropped capabilities, `no-new-privileges`, stripped setuid bits, a read-only root, a root-owned install tree, a read-only state mount, no `.env` persistence, hooks the job cannot replace, a firewall that refuses metadata (except DNS), VPC ranges and host listeners, the probe at start and at every job, the isolation check on every run (it fails the run), and a stray-process kill after every job. Residual: a kernel or runc escape (R1), and the runner's own credentials readable by a job.
3. **The VM ran out of memory or disk and CI deployment died with it.** Prevented by the 256 MiB limit with up to 256 MiB of container swap (and `--oom-score-adj 1000`, so a host OOM kills the runner before feiyi), a 2 GiB host swap file, the pids limit, `--cpus 1`, log caps, the start hook's disk guard, `docker image prune -a -f`, journal vacuum, a truncated script log, and the host reserve. The numbers are unverified until S9; the live checks measure them and the limit follows the rule in research D7.
4. **The runner silently stopped taking jobs.** Causes: older than 63 days without a bump, offline over 14 days and deleted, registration lost, boot hook missing, the 5 restarts used up, a `dockerd` restart, GitHub disabling the schedule. Prevented by the `online` poll in CI, the token fetch that re-registers when it is not online, the weekly scheduled run (heals, then fails at 45 days past a newer release), and the runbooks. The residual is a runner that dies between two runs with nothing to restart it, and a silent schedule after 60 quiet days (R10, R11).
5. **The first live run failed on a COS or runner assumption.** `swapon` on a file, the `DOCKER-USER` chain, `iptables` backend, DNS through the new rules, `startup-script` ordering, the registration layout (U-B), the read-only layout (U-F), the `unless-stopped` behaviour at `dockerd` start (U-L), an image library missing for .NET. Prevented by the unverified items with a one-command check each before S8, the build smoke test that runs the runner binary under `--read-only`, and degrade rules (swap) versus fail rules (firewall).

## Invariants (qa turns these into property tests)

- I1. For any workflow file, every job outside `runner-image.yml` runs in the one dilu-runner digest; in `runner-image.yml` only jobs named `build` and `publish` may lack a container.
- I2. For any workflow file, `secrets.X` implies `X` is `BWS_ACCESS_TOKEN`; `github.token` appears at most once, on a `password:` line of the publish job; no `id-token`, no `vars.`, no `pull_request_target`; `runner-image.yml` has no `cache-from`, `cache-to` or `type=gha`.
- I3. For any run of `runner.sh` with any token and repository values, the token never appears in any argument vector of a stub call, in any stub call's environment, on fd 3, or in the log file; the repository value never appears on fd 3.
- I4. For any token that does not match the allowed class, and any repository value that does not match `owner/name`, `runner.sh` exits 2 and makes no stub call after `docker version`.
- I5. For any state in which every stub reports "present and matching", a run prints `unchanged` for every changing step and makes no `docker run`, `docker rm`, `docker stop`, `docker pull`, `docker volume create`, `iptables -I`, `swapon`, `mkswap`, `fallocate` or `dd` call.
- I6. Running `runner.sh` twice yields the same state as running it once.
- I7. For any proper prefix of `runner.sh` that cuts inside `main`, bash reports a syntax error and runs no statement.
- I8. For any `docker run` argv built by `runner.sh` for the runner container, it contains `--memory 256m`, `--memory-swap 512m`, `--cpus 1`, `--cpu-shares 128`, `--oom-score-adj 1000`, `--pids-limit`, `--restart unless-stopped`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only`, `--log-driver local` with both log options, a `:ro` state mount and exactly one other `-v` (the work volume), and none of `--privileged`, any `--network` or `--net` flag, `--pid host`, `--ipc host`, `--device`, `--cap-add`, `apparmor=unconfined`, `seccomp=unconfined`, `docker.sock`, `/mnt/stateful_partition`, or a restart policy other than `unless-stopped`.
- I9. For any image reference in a tracked file under `scripts/`, it has the form `ghcr.io/sudtanj/gh-runner@sha256:` followed by 64 lowercase hex characters, and no tag form appears.
- I10. For any HTTP status the helper's stub returns, the exit code is the one in the table, and stdout holds at most the token line.
- I11. For any `online` poll whose stub never reports online, the helper exits 24 after at most the configured number of polls and pauses through `read -t`, never an external command.
- I12. For any Dockerfile, both base references have `@sha256:` and 64 hex digits, the tarball `ADD` carries `--checksum=sha256:` and 64 hex digits, and the final `USER` is numeric and not 0.
- I13. For any release list the stub returns and any clock value, the helper exits 27 exactly when the oldest non-draft, non-prerelease release newer than the pin has `now - published_at` over 45 days (45 days exactly passes), prints the token line first, and does not run the check on a `push` event.
- I14. For any tracked file, no line matches a token shape or a four-octet private address, except the three RFC 1918 block literals in `scripts/vm/runner.sh` and `scripts/vm/boot.sh` that `tests/public.sh` allow-lists exactly (a host address in those ranges, or the blocks in another file, still fails). The metadata address is not private and needs no exception.
- I15. For any two `runner.sh` executions, even when GitHub cancelled the first CI job, their running times do not overlap: the second exits 75 (stub proves the branch; Q2 proves the lock).
- I16. For any repository the stub reports as public, or equal to the infra repository, the helper exits 25 or 26 before any list or token request.
- I17. For any `--command` string in a workflow, the names `tok`, `pat` and `GH_RUNNER_PAT` do not appear in it.
- I18. For any run of `boot.sh`, every `iptables` insertion precedes every `docker start`; when the chain never appears, no `docker start` is issued and the exit status is 0; the first line it prints is `vm-boot: rev <BOOT_REV>`.
- I19. For any self-hosted job in any workflow, `timeout-minutes` is a number of 20 or less.
- I20. For any container whose `docker inspect` answer differs from the script's image digest, `CONFIG_REV` label or restart policy, `runner.sh` replaces it exactly once; for one that matches and is stopped, it only starts it.
- I21. For any `ci.yml`, the `vm-setup` guard is exactly `(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'`, `schedule:` holds exactly one weekly cron, and `workflow_dispatch` is absent.

## feiyi-edge-cases checklist

- **Inputs**: Handled. Empty, space, newline, quote, `..`, 101-character and non-ASCII repository values exit 2 before use (AC-006, I4). Empty token is a valid input (no registration). Token with newline or space fails the class check. A PAT with a quote or newline or outside `^[A-Za-z0-9_]{20,255}$` exits 2 before curl is built. Duplicate runner name: `--replace`. Truncated or malformed API JSON: exit 23; whitespace changes in valid JSON parse. A release list shorter than 10, or without the pin: defined. Repository value in a URL is validated first (no path injection). Maximum script size stays under 64 KB (AC-004). A Dockerfile version string that is not `[0-9.]+`: the helper exits 2.
- **State**: Handled. First run on a bare VM, a second run, a run after a partial first run (image pulled, no volumes; volumes, no registration; registered, no container), a run after a reboot with and without the boot hook, a run after the runner was deleted in GitHub, an upgrade run with a new digest, a restart-policy change and a failed replacement are all defined by the steps table (state check first, old container kept until the new one runs). Crash midway: each step checks state, so re-running finishes the rest. State from an older version: the `io.gh-runner.rev` label, the image digest and the restart policy tell the script when to replace the container; volumes survive replacement.
- **Time and concurrency**: Handled. CI concurrency group plus `flock` (stub tests the branch, Q2 the lock); replacement waits for an idle worker (240 s cap) and the idle race is documented; `timeout` on every Docker call, 900 s on the session, 15-minute build jobs, 20-minute self-hosted jobs; the registration token lives one hour and is used within seconds; the version check uses one clock reading per run and is tested at the 45-day boundary; a push event delivered twice runs twice and the second is all `unchanged`; a PAT that expires at the boundary fails with exit 20; the scheduled and a push run can overlap, and the concurrency group serialises them.
- **Resources**: Handled. Memory limit 256 MiB plus up to 256 MiB of container swap in a 2 GiB host swap file, `--cpus 1`, pids cap, log caps (30 MB), disk guard in the job-start hook, `docker image prune -a -f`, journal vacuum each run, script log truncated above 1 MiB, tmpfs mounts of 32 and 16 MiB counted against the container limit. Everything that grows is bounded. The restart counter is capped at 5. The 1 GB limit also applies to the VM scripts (they do not buffer large data) and to the planning machine (nothing here builds). Free-tier egress above 1 GB a month is a cost the plan does not cap (R4).
- **Permissions and trust boundaries**: Handled and the main risk. PAT: repository-scoped, Administration write, 90 days, only in Bitwarden, the `vm` environment step on `main` (push or schedule), and an unset-before-SSH shell variable; the token is one hour and repository-scoped; `BWS_ACCESS_TOKEN` lives in the `vm` environment only; the container user is non-root without capabilities, with a root-owned tree and a read-only state mount; the runner's own credentials are readable by a job (R1); the VM's cloud identity and the VPC are blocked from jobs (D6) and the owner checks the VM's service account. Values trusted by mistake: the repository value and the token come from Bitwarden and the API and are validated by class before use; the image digest is pinned in the script, not read from the environment; the runner repository's visibility is checked, not assumed; release dates come from a public endpoint and only decide a reminder.
- **UI**: N/A. There is no screen; the job log is the only surface. Its states are queued, running, passed, failed, skipped and cancelled, as in 001. The runner's online status shows in GitHub's runner settings.

## Assumptions not stated elsewhere

- The default Docker bridge is `docker0`, unchanged by the owner; the runner container is the only container using it, and it has no `--network` flag. A container on another bridge is not covered by the firewall rules (N5).
- The VM's resolver is the metadata server (`169.254.169.254`), so DNS needs rules 1 and 2; the VM has no IPv6.
- The VM's clock is right; the helper's age arithmetic uses the CI runner's clock, not the VM's.
- `sudo` works for the OS Login user CI uses (001); `iptables`, `fallocate` and the coreutils are on COS (U1).
- COS's Docker accepts `--restart unless-stopped`, `--read-only`, `--tmpfs ...uid=`, `--init` and the `local` log driver.
- The runner repository has one workflow author, the owner, and Actions is enabled; a runner label `e2micro` is not used by another runner.
- GitHub keeps the runner API paths, the `2022-11-28` version header and the releases list shape; a change makes the helper fail loudly (exit 22 or 23), not silently.
- An idle runner is one whose container shows no `Runner.Worker` process; a job assigned a second later is the accepted race (N3).

## Assessments from the lead

[devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md) were produced by separate reviewers against commit 7c6b7ef of this plan. The lead resolved the conflicts between them and, after the critic's review, changed several resolutions (first pass versus second pass in the revision note). The tables below record each blocker and where the plan addresses it, as it stands now. Every blocker is addressed.

### Devops blockers

| ID | Finding | Resolution | Where |
|----|---------|------------|-------|
| B1 | The 63-day cutoff fails silently | Keep `--disableupdate` (security B3 needs the root-owned tree). The weekly scheduled `vm-setup` run heals and then fails when a runner release newer than the pin has been out for more than 45 days (exit 27) | Interfaces: CI step, helper version check; S4, S8; research D12; R2, R11 |
| B2 | Nothing watches the runner between runs | The scheduled `vm-setup` run checks `online`, re-registers and starts the container, so it heals as well as reports; `tests/repo.sh` requires every self-hosted job to set `timeout-minutes` of 20 or less | Interfaces: CI step, tests interfaces; S1, S8; I19, I21 |
| B3 | Swap, memory and timeouts do not fit the standard disk | `--memory 256m --memory-swap 512m`, `--cpus 1`, `fallocate` 2 GiB swap, 420 s pull, 900 s session, unconditional journal vacuum, `docker image prune -a -f`, log truncation, no build cache | Interfaces: runner.sh steps and container flags; Technical Context budgets; research D7 |
| B4 | A public repository plus a self-hosted runner runs fork code | The helper requires `"private": true` and refuses the infra repository; `tests/repo.sh` forbids a `pull_request` trigger on a self-hosted workflow; the owner sets fork approval and the runner repository's fork settings | Interfaces: helper exit codes 25 and 26; S1; quickstart steps 10 and 11 |
| Rec | `--restart always` | Not adopted: `--restart unless-stopped` with `boot.sh` starting the container (security B2); the ERR trap restores the old container | Settled design questions; `container` step |
| Rec | Dependabot, boot output lines, log truncation, `df` line, previous digest in PRs, IPv4-only check | Adopted; Dependabot for actions only | S3, S7, `boot.sh`, `df` step, isolation step |
| 5.1 | Use the official image | Rejected by the lead: the owner asked for a customised image | Architecture decision: alternatives |
| 5.2 | Drop `--disableupdate` | Rejected (see B1) | Architecture decision |
| 5.3 | Drop the PAT | Not adopted: the owner chose CI-driven recovery | Spec decision 5 |

### Security blockers and recommendations

| ID | Finding | Resolution | Where |
|----|---------|------------|-------|
| B1 | `BWS_ACCESS_TOKEN` is a repository secret, so the `vm` environment protects nothing | Owner step: move it into the `vm` environment, deployment branches `main`, delete the repository secret; rotation optional (the owner is the only collaborator and fork workflows need approval); AC-028 | S6, S8; quickstart step 9 |
| B2 | Boot race and a probe that passes on "unreachable" | `--restart unless-stopped`, which Docker does not apply at `dockerd` start; `boot.sh` installs the rules, then `docker start`; the probe passes only on an immediate refusal after an egress wait, and also runs in the job-start hook; the ERR trap restores the old container | Interfaces: `boot.sh`, `probe.sh`, hooks, `container` step; research D5 |
| B3 | Job-writable runner state and install tree | `/state` mounted `:ro`; no `.env` or `.path`; root-owned install tree with `_work` (including `HOME`) and `_diag` the only writable paths; `Runner.Listener` executed directly; stray processes killed in the completion hook; registration against real files, then three files copied into `/state` | Interfaces: image contract, container flags; S2; research D11; U-B |
| B4 | The publish job can run from any ref | Job-level `if` plus `push: branches: [main]`; `persist-credentials: false`; `tests/repo.sh` asserts them | Interfaces: image workflow; S1, S3 |
| R-PRIV | Refuse to register on a public repository | Helper checks `"private": true`, refuses the infra repository | Interfaces: helper; AC-024 |
| R-NET | Close host and VPC paths | Seven firewall rules: DNS only to the metadata address, RFC 1918 and host listeners refused; `docker0` only, no `--network` flag | Interfaces: firewall rules; AC-026 |
| R-V6 | Keep the container IPv4-only | Isolation step: no global or ULA address in `/proc/net/if_inet6`, the IPv6 metadata address does not connect (the bridge inspect was dropped as redundant) | `isolation` step; research D6 |
| R-PAT | Shorten and isolate the PAT | 90 days, charset check, PAT unset before SSH. A separate machine account is not adopted | Interfaces: CI step, helper; quickstart step 1 |
| R-SA | Make the VM service account harmless | Owner check that it is not the default compute account | quickstart step 4 |
| Medium | Token handling, supply chain, digest flow, boot-hook source, curl flags, no GHA cache, smoke test `--network none`, ghcr access list, rebuild cadence | Adopted: curl flags tested; build cache removed; smoke test before login with `--network none`; package access limited to this repository; the 45-day reminder is the rebuild cadence; `startup-script` holds text, not a URL | Interfaces; research D9, D12 |
| Optional | A required reviewer on the `vm` environment | Not adopted: it blocks unattended and scheduled deploys; the owner decides in T004 | Open question 7 |
| Low | Egress cap, README wording, no self-hosted job in the infra repository | Egress: accepted (R4); README says "not a sandbox"; the self-hosted rule allows only a bounded job and no `pull_request` trigger | Interfaces: README line; S1 |

The infrastructure and security notes the plan carried before the reviews are superseded by these tables.

## Rollout and rollback

**Rollout.** PR1a and PR1b merge and publish the first image. The owner does S6, then S7 records the digest. PR2 (helper, script, job and their tests) merges; its first `vm-setup` run registers the runner and the online poll proves it. The boot hook is attached after PR2 merges. A failing run before the first registration changes nothing on the runner side.

**Rollback.**
- Stop using the runner: delete it in GitHub (runbook Q8) and run `docker rm -f gh-runner` on the VM (an IAP SSH session). Optional: `docker volume rm gh-runner-state gh-runner-work`, `swapoff` and delete the swap file, remove the `startup-script` key, delete the eight firewall rules (`iptables -D`).
- Revert PR2: `ci.yml` runs the first session only and loses its weekly `schedule:`; the VM keeps the container until removed as above (no step removes it).
- Revert the image: bump the digest back to the previous one (named in the bump PR); the script replaces the container and prunes.
- Remove the secrets: delete `GH_RUNNER_PAT` and `GH_RUNNER_REPO` from Bitwarden and revoke the PAT in GitHub.
- The constitution amendment stays unless the owner reverts S1.

## Unverified items that block implementation

U-B (the registration layout: real files in the layer, three files copied into `/state`, a `:ro` mount, no rewrite while running) blocks S2: settle it first with one scratch registration, because the entrypoint and the container flags depend on it. U1, U2, U2b, U3, U6, U15 and U-L block S5 and S8: run the one-line checks in the quickstart before writing the script and the CI step (the U6 and U15 commands are in quickstart step 3). U10, U13, U-F and U-G are caught by the CI smoke test at build time. U9 blocks S3 until the first build. The rest are measured in S9.

## Open risks

- **R1 Runner credentials readable by a job.** A hostile job can impersonate the runner for the one repository until the owner deletes it. Accepted; consequence of the non-ephemeral mode. The read-only state mount and root-owned tree stop it from changing the runner's own code.
- **R2 Runner version drift.** 63-day cutoff; the scheduled run fails when a newer release has been out more than 45 days. Needs the owner to act on the failed run.
- **R3 COS assumptions.** Swap on a file, `DOCKER-USER`, boot order. Degrade or fail closed; U1, U2, U5.
- **R4 Egress cost.** Jobs that upload more than 1 GB a month cost money. No cap. A billing budget alert is the owner's control.
- **R5 Host SSH and VPC reachable from containers.** Closed by firewall rules 4 to 7 for the default bridge; the rules are IPv4 and depend on U2 and U15.
- **R6 No image scan, unpinned Debian package versions.** Accept for v1; the 45-day bump rebuilds the packages and the owner bumps the base digest then.
- **R7 The private curl path.** An internal path of dilu-runner; a change in that image breaks the helper. `tests/` cannot see it. The `vm-setup` job fails loudly at the first call (U6). Open question 3 is the fix.
- **R8 Duplicate test structure.** About 400 lines copied from `tests/vm-setup.sh`; drift risk between the two. Refactor when a third script arrives.
- **R9 A fine-grained PAT with Administration write is powerful inside its repository.** Single repository, 90 days, Bitwarden only.
- **R10 Restart behaviour.** `unless-stopped` has no retry budget. A container that keeps failing its probe restarts in a loop (each attempt waits up to 30 s for egress), which costs CPU but is bounded by the one VM. A container stopped on purpose stays stopped until the next run or `boot.sh` starts it. Q11 proves the retry path.
- **R11 GitHub disables scheduled workflows in a public repository after 60 days without activity.** The healing and reminder run then stops without notice. A push to `main` re-arms it; the quickstart and runbook say how to re-enable it (U-M).
- **R12 Read-only root layout is untested.** U-F: the smoke test proves the listener starts, not that every job tool works; a job that writes outside `_work`, `/tmp` or `_diag` fails by design.
- **R13 The hooks are hygiene, not a security boundary (review rounds 1 to 3).** The job-completed hook stops and kills every stray process of the runner uid and wipes the workspace and every `_`-prefixed directory of the work volume except `_temp`. The job-started hook, which runs after the runner has set up the job, runs the probe, kills strays, empties `_home`, `/tmp` and `_tool`, and checks free disk space. On start-up the entrypoint wipes the work volume the same way, so a restart after a killed worker or listener starts clean. This protects against honest or buggy jobs: a leftover process, a cached tool, a read-only module cache. It does not stop a malicious job in the repository, which can:
  - kill its own Worker so the job-completed hook never runs;
  - exhaust the pids limit, so the hooks cannot fork (`reap.sh` uses only builtins and fails closed, killing the listener so the container restarts and wipes, but the job is already over by then);
  - ptrace or take over the listener, which runs as the same uid;
  - read the runner's credentials in `/state` and impersonate the runner for the one repository until the owner deletes it.

  This is acceptable because the runner serves one private repository with one owner, who writes every workflow. Jobs of different trust must not share this runner. Untrusted code needs an ephemeral runner (`--ephemeral`) with a fresh container per job, which this design deliberately does not do (decision D3: the PAT would have to live on the VM).
- **R14 `runner.sh` exits 75 and turns `vm-setup` red when a job is running.** The replacement, the registration and a firewall repair all wait up to 240 s for an idle worker. A longer job ends the run with `vm-runner: busy running a job`. Re-run the job later; nothing was changed.
- **Round 1 changes to the design above.** The firewall rules live in two chains (`GHR_FW` from `DOCKER-USER`, `GHR_IN` from `INPUT`) behind one jump each, checked by the first rule of the parent chain; a repair stops the container first. `--restart` and the flags are unchanged. The old container is kept until isolation and health pass; `Dependabot` also proposes base-image bumps for `images/gh-runner` (the digest and `RUNNER_VERSION` still move together by hand).
