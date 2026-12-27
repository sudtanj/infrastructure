# Implementation Plan: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Branch**: `002-vm-gh-runner` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No Dockerfile, script, workflow or test is written here. Implementation starts after the owner answers the open questions in the spec (each has a default the plan assumes) and the blocking unverified items below are cleared. `tasks.md` is generated from this plan and marks the tasks only the owner can do.

> **Revision 2026-12-27 (devops and security assessments folded in).** [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md) were reviewed against this plan and the lead resolved their conflicts. What changed: container `--restart no` with `boot.sh` starting it after the firewall rules (security B2); `--memory 512m --memory-swap 512m`, `--cpus 1`, `fallocate` swap, 420 s pull, unconditional journal vacuum, `docker image prune -a -f`, a truncated log, no build cache (devops B3); `/state` read-only, a root-owned install tree, no `.env` or `.path` persistence, stray-process kill in the completion hook (security B3); `publish` only from `main`, `persist-credentials: false` (security B4); a weekly read-only watcher workflow, the "private repository" check and the host and RFC1918 firewall rules (devops B1, B2, B4; security recommendations); `BWS_ACCESS_TOKEN` moved into the `vm` environment (security B1); Dependabot. Kept: the custom slim image (the owner asked for it; devops 5.1 rejected) and `--disableupdate` (security B3 needs the root-owned tree that self-update would break). Section "Assessments from the lead" lists each blocker and where it is addressed.

## Summary

CI converges the VM in two IAP SSH sessions inside the existing `vm-setup` step. The first streams `scripts/vm/setup.sh` as in feature 001. The second streams the new `scripts/vm/runner.sh` after two lines: a one-hour GitHub registration token (empty when the runner is already online) and the runner repository name. `runner.sh` checks Docker, prepares swap, the firewall rules and the journal, pulls `ghcr.io/sudtanj/gh-runner@sha256:<digest>`, registers one non-ephemeral runner through a one-shot container that reads the token from stdin, and starts one long-running container with hard memory, CPU, process and log limits, no socket, no capabilities, a read-only root and no host mounts but two named volumes (one read-only). The container has `--restart no`: after a reboot `boot.sh` installs the firewall rules first and then runs `docker start gh-runner`, so the runner never starts unprotected. No systemd unit and no `/etc` file exists.

The PAT stays in Bitwarden and in the CI step's memory. CI uses it to check that the runner repository is private, to list the repository's runners and, only when none is online, to request a registration token. A helper script `scripts/ci/gh-runner-api.sh` does these calls with dilu-runner's private curl. After the sessions, the same helper polls GitHub until the runner shows `online`, which is the end-to-end proof. A weekly read-only workflow (`runner-watch.yml`) runs the same checks on `main` and also fails when the pinned runner version is too old, so a runner that silently stopped taking jobs raises GitHub's failure email.

The image is built from `images/gh-runner/` on `debian:bookworm-slim` (digest-pinned) plus the runner tarball (checksum-pinned), as uid 10001, with a root-owned install tree, self-update off, invariant globalization and job hooks that wipe the workspace and kill stray processes. A new workflow builds it on pull requests (no push, no login) and publishes it from `main` only, with `GITHUB_TOKEN`. The script pins the digest; the owner bumps it by pull request. Dependabot proposes the base-digest and action-SHA bumps.

Three parts need the owner: a one-time `startup-script` metadata key (`scripts/vm/boot.sh`, re-applies the firewall rules and swap at boot and starts the container), making the ghcr package public with access limited to this repository, and moving `BWS_ACCESS_TOKEN` from a repository secret into the `vm` environment. Everything else runs from CI.

## Technical Context

**Execution Environment**: CI jobs in dilu-runner, pinned by digest, except the two image jobs, which need a Docker daemon and run on `ubuntu-24.04` (constitution amendment below). The VM scripts run as root on COS, under the VM's own bash, with `docker`, `iptables`, `swapon`, `fallocate` and coreutils (U1). The CI helper runs in dilu-runner: bash 5.3 builtins plus the private curl by path. The weekly watcher job runs in dilu-runner too.

**Language/Version**: bash for the VM scripts (bash 4 features only; the VM's bash version is unverified), the entrypoint and hooks (Debian bookworm's bash 5.2), the CI helper (dilu-runner's bash 5.3, builtins only), and the tests. Dockerfile syntax `docker/dockerfile:1`.

**Secrets**: CI holds only `BWS_ACCESS_TOKEN`, as a secret of the Environment `vm` (the owner moves it out of the repository secrets; quickstart step 9). New Bitwarden keys read through `DILU_KEYS`: `GH_RUNNER_PAT`, `GH_RUNNER_REPO`, in `vm-setup` and in the watcher job. The image jobs hold no secret but the automatic `GITHUB_TOKEN` (publish job, `packages: write`).

**Primary Dependencies**: `dilu-env`, `dilu-gcp-ssh` and the private curl from dilu-runner; `docker/setup-buildx-action`, `docker/login-action`, `docker/build-push-action`, `actions/checkout` (each pinned by SHA at implementation); Dependabot for the SHA pins and the base digest; on the VM `docker`, `iptables`, `swapon`, `mkswap`, `fallocate`, `dd`, `flock`, `timeout`, `journalctl`.

**Storage**: VM: swap file `/mnt/stateful_partition/swapfile` (512 MiB); `/var/lib/vm-runner/docker` (empty Docker client config); Docker volumes `gh-runner-state` and `gh-runner-work`; log `/var/log/vm-runner.log` (truncated above 1 MiB); lock `/run/vm-runner.lock`. Nothing under `/etc`.

**Testing**: bash tests in `tests/`, in dilu-runner, builtins and stubs only: `tests/vm-runner.sh` (runner.sh and boot.sh), `tests/runner-api.sh` (CI helper, including its `watch` mode), `tests/image.sh` (Dockerfile, entrypoint, hooks, image workflow text, Dependabot file), plus extended `tests/repo.sh` and `tests/vm-setup.sh`. Live checks are the image workflow's smoke step and the quickstart.

**Target Platform**: COS on an e2-micro (linux/amd64); image `linux/amd64`.

**Project Type**: bash scripts, one Dockerfile, three workflows (`ci.yml` changed, `runner-image.yml`, `runner-watch.yml`), one Dependabot file.

**Performance Goals**: runner online within 10 minutes of merge on a cold VM (SC-001). The runner session ends in under 15 minutes (remote limit 900 s: swap creation and a 420 s pull on a pd-standard disk of about 3.6 MB/s, devops B3).

**Budgets** (ceilings the live checks measure; research D1, D7): idle container memory 150 MiB; host available memory at least 250 MiB with the runner idle and at least 100 MiB with a checkout-sized job running; container limit 512 MiB (final value by the rule in research D7: `MemTotal` minus the host's steady use minus 150 MiB, measured); image 260 MB compressed and 700 MB unpacked until the first build sets real numbers; disk after 50 jobs at most 5 GiB for the work volume (guarded at 3 GiB free), runner images (the current one only, after `docker image prune -a -f`) and logs (30 MB for the container, 1 MiB for `vm-runner.log`).

**Constraints**: 1 GiB RAM, 30 GB disk; the stream is one command argument for `setup.sh` (64 KB cap) and a stdin payload for `runner.sh` (same cap kept); job limit stays at 20 minutes. The two remote windows (840 s for `setup.sh`, 900 s for `runner.sh`) add up to more than that, but `setup.sh` ends in seconds while it is a skeleton; the job limit is the ceiling, and the remote `timeout` ends whatever GitHub cancels. Every self-hosted job sets `timeout-minutes` of 20 or less (`tests/repo.sh`). The planning machine has 1 GB and no Docker: nothing here was built.

**Scale/Scope**: one VM, one runner, one repository.

## Constitution Check

*GATE: Must pass before research. Re-checked after design.*

### Before research

| Gate | Result |
|------|--------|
| I. Every job in dilu-runner by digest | FAIL for the image build and publish jobs: they need a Docker daemon and BuildKit; dilu-runner has no Docker CLI, daemon or coreutils |
| I. Tools beyond the image justified | Pending: the private curl by path, `docker`, `iptables` on the VM (the VM is not a CI image) |
| I. Secrets through `dilu-env`, token on the step only | PASS for `vm-setup` and `runner-watch` (PAT and repository load through `dilu-env`; `BWS_ACCESS_TOKEN` stays on that step). The image jobs have no Bitwarden access |
| II. One CI secret | AT RISK: the publish job needs `GITHUB_TOKEN`. It is generated per run and scoped by `permissions`, not stored. The amendment says so; `tests/repo.sh` currently flags `secrets.GITHUB_TOKEN` |
| III. Nothing private in public logs | PASS with work: the token is masked before use, API bodies are never printed, the repository name is a Bitwarden value masked by `dilu-env` |
| IV. Simplicity | Watch: second script, second session, boot hook, image workflow, watcher workflow, Dependabot file, three new tests; each has a Complexity Tracking row |
| V. Every AC has a test | PARTIAL: live ACs listed in the spec Gaps |
| VI. Public repository | PASS: placeholders only; the repository name, token and PAT never appear; image name `ghcr.io/sudtanj/gh-runner` is a public package name the owner chose |
| VII. Lean runs | PASS: image jobs run only when `images/gh-runner/**` changes; no build cache (the build is under a minute, devops 3); the runner session adds one SSH handshake, which the plan accepts (D8) |

### After design

| Gate | Result |
|------|--------|
| I | Handled by amendment 1.3.0 (below): the image jobs are the one allowed class of non-dilu-runner job, named in `tests/repo.sh` with strict rules. After the amendment: PASS |
| II | Handled by the same amendment: `GITHUB_TOKEN` referenced only as `github.token` on the login step of the publish job. PASS |
| III | PASS. Tests: `tests/runner-api.sh` (no body printed, mask line first), `tests/repo.sh` fixtures |
| IV | PASS with the Complexity Tracking rows below |
| V | PASS with the gaps in the spec; each live AC has a CI step or an owner check |
| VI | PASS. `tests/public.sh` already rejects `ghp_`, `github_pat_` and `ghs_` shapes (line 41); no extension is needed |
| VII | PASS |

### Proposed amendment (constitution 1.3.0, MINOR; applied by step S1)

Principle I gets one exception: a job whose purpose is to build and publish a container image MAY run without a job container, on a GitHub-hosted runner, if all hold: it sits in `.github/workflows/runner-image.yml` under the job names the tests allow; every action in it is pinned by commit SHA and every checkout sets `persist-credentials: false`; its `permissions` block lists `contents: read` and, for the publish job only, `packages: write`; it reads no Bitwarden value and no `secrets.` context; it uses no build cache; it runs only for the paths it builds, and the publish job runs only from `main`. Principle II gets one sentence: the per-run `GITHUB_TOKEN` is not a stored secret; a workflow MAY reference it only as `github.token` in the publish job's registry login. `tests/repo.sh` enforces both. Principle VII's cache sentence needs no change: no job in this feature restores a cache.

### Principle VII note

The image workflow adds a Docker build to CI. It runs only when `images/gh-runner/**` or its workflow changes, uses no cache, and downloads the 143 MB runner tarball on every run (under a minute, devops 3). The weekly watcher adds one short job a week.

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
├── probe.sh                 # NEW: metadata and egress probe, sourced
└── hooks/
    ├── job-started.sh       # NEW
    └── job-completed.sh     # NEW
.github/
├── dependabot.yml           # NEW: 5 lines, action SHAs and base digest
└── workflows/
    ├── ci.yml               # CHANGE: DILU_KEYS, run block of vm-setup
    ├── runner-image.yml     # NEW: build (PR) and publish (main)
    └── runner-watch.yml     # NEW: weekly read-only check
scripts/
├── ci/gh-runner-api.sh      # NEW: token | online | watch, runs in dilu-runner
└── vm/
    ├── setup.sh             # UNCHANGED
    ├── runner.sh            # NEW
    └── boot.sh              # NEW: startup-script body
tests/
├── vm-runner.sh             # NEW: runner.sh and boot.sh
├── runner-api.sh            # NEW: includes watch mode
├── image.sh                 # NEW: includes the Dependabot file
├── repo.sh                  # CHANGE: image-job, watcher, self-hosted and publish-guard rules, vm-setup run block, DILU_KEYS
└── vm-setup.sh              # CHANGE: job-text checks accept the second session
.specify/memory/constitution.md  # CHANGE: 1.3.0
README.md                    # CHANGE: layout, how it runs, new secrets, image bump
CLAUDE.md                    # CHANGE: one line on the image and runner script
```
## Architecture decision

**Chosen.** One long-running, non-ephemeral runner in one container, registered with a CI-fetched one-hour token that travels on the SSH stream's first line; state kept in two named Docker volumes (the state volume read-only for the runner); `--restart no`, with `boot.sh` installing the firewall rules and then starting the container after a reboot; per-boot kernel state (firewall, swap) re-applied by that hook and by each CI run; a fail-closed probe at container start and at every job start; image built from the runner tarball on Debian slim with a root-owned install tree; script separate from `setup.sh`; a weekly read-only watcher for the cases no push would catch.

**Alternatives rejected** (detail in [research.md](./research.md)):

| Alternative | Why not |
|-------------|---------|
| Ephemeral runner (flag) or JIT config, one registration per job | Needs a new credential after every job, so the PAT or a token minter on the VM, which the owner ruled out (D3) |
| PAT on the VM, VM mints tokens | Same rule; the PAT would sit in memory and in crash dumps |
| Official `ghcr.io/actions/actions-runner` image (devops 5.1) | The owner asked for a customised image. It also ships a passwordless `sudo`, the Docker CLI, buildx, a PPA git and a writable install tree (D1) |
| Alpine base | No musl runner build (D1) |
| Runner self-update (drop `--disableupdate`, devops B1 option a) | The read-only, root-owned install tree (security B3) cannot update itself, and a writable one lets a job replace the runner binaries. The watcher closes the 63-day cliff instead (D12) |
| `--restart always` or `unless-stopped` (devops, earlier draft) | Docker would start the container before `boot.sh` installs the rules, a race the probe alone cannot close (security B2) |
| systemd unit recreated each boot by cloud-init | `/etc` is tmpfs; the boot hook already needs a metadata key, and `docker start` from it is simpler (D5) |
| Runner on the host (no Docker) | COS has no package manager, root is read-only, `/home` and `/var` are noexec |
| Docker socket or Docker-in-Docker for jobs | Root on the VM for any job; the owner ruled it out |
| In-container blackhole route for the metadata server | Metadata address is also the DNS resolver; breaks name resolution (D6) |
| Runner steps inside `setup.sh` | Puts the token in every setup stream and couples failure domains (D8) |
| zram swap | Module and tool availability on COS unverified; a file needs neither (D7) |
| Container swap (`--memory-swap` above `--memory`) | A swap storm on a 3.6 MB/s standard disk stalls dockerd and the SSH path CI deploys through (devops B3) |
| `type=gha` build cache | The build takes under a minute, and a poisoned cache entry could reach a published image (devops 3, security) |
| Automatic digest bump by a workflow | Needs a write token; the bump is one line per release |

## Settled design questions

- **Which name and labels.** Runner name `gce-e2micro`, labels `e2micro` plus the defaults. Both are constants in `runner.sh` and the helper (not identifiers of the owner's project). Workflows target `runs-on: [self-hosted, e2micro]`.
- **Constant values in the script.** Image reference, runner name, limits, volume names, swap size and the config revision (`CONFIG_REV`) are constants at the top of `main`.
- **When does the container get replaced.** When it is missing, stopped with a changed config, or its image digest or `io.gh-runner.rev` label differs from the script's. Replacement waits up to 240 seconds for an idle worker (`docker top` shows no `Runner.Worker`), then exits 75 with `vm-runner: busy running a job`. The old container is stopped and renamed, not removed, until the new one runs; a failure restores it (see the `container` step).
- **Registration.** Happens when the token line is non-empty. Registration with `--replace` overwrites any runner of the same name. A missing registration with an empty token fails with a message that names the cause.
- **Exit codes of the script.** 0 ok; 1 a step failed (the ERR trap prints `failed <step> line <n>`); 75 busy (lock or running job); 2 usage or bad input before any change.
- **Output channel.** As in 001: tool output goes to `/var/log/vm-runner.log` (truncated above 1 MiB at the start of a run); fd 3 carries only lines starting `vm-runner:`. The repository name and token never go to fd 3 or the log. The registration container's output goes to `/dev/null` on success and is reduced to a fixed line on failure.
- **Failure to apply swap** prints `vm-runner: swap skipped (<reason>)` and continues. **Failure to apply the firewall rules fails the run**: the runner must not start unprotected.
- **Root filesystem.** The run container is `--read-only` with three small tmpfs mounts; the install tree is root-owned (research D11).
- **Timeouts.** Every `docker pull` runs under `timeout 420` (about 700 MB unpacked on a disk that sustains roughly 3.6 MB/s, devops B3), every other `docker` call under `timeout 60`, `docker stop` under 45. The remote wrapper uses `timeout -k 10 900`.
- **Crash recovery.** With `--restart no`, a runner that exits (OOM kill, crash, listener exit) stays stopped until the next CI run starts it or the weekly watcher reports it (R10). The owner accepted fail-closed over self-restart.
## Interfaces

### CI step (change to `.github/workflows/ci.yml`, job `vm-setup`)

Same two steps (checkout, then the `dilu-env` step). `DILU_KEYS` becomes `"GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO"`. The `run:` block becomes, in outline (the engineer settles the quoting and keeps every Bitwarden value quoted, which `tests/repo.sh` enforces):

```text
pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT
tok=$(GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh token)
[[ -z $tok ]] || echo "::add-mask::$tok"
dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh
printf '%s\n%s\n%s\n' "$tok" "$GH_RUNNER_REPO" "$(<scripts/vm/runner.sh)" |
  dilu-gcp-ssh --command 'sudo timeout -k 10 900 bash -c '\''set +x; IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'\'''
GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online
```

- The `token` call comes first so a public or wrong repository (exit 25, 26), a bad PAT (20) or a GitHub outage stops the job before the VM changes.
- `dilu-env` puts every loaded key in the process environment of the whole step, so the step copies the PAT into a plain shell variable, unsets the exported one before `dilu-gcp-ssh` starts, and hands the value to the helper with a per-command assignment only (security recommendation). `GH_RUNNER_REPO` is not a secret and stays exported.
- dilu-runner has no `cat`: the local side uses `$(<file)`. Because `$(<file)` drops trailing newlines, the script ends with `main "$@"` and bash does not need the final newline.
- The `--command` strings are static text: `tests/repo.sh` fails if `tok`, `pat` or `GH_RUNNER_PAT` appear inside one.

### `scripts/ci/gh-runner-api.sh`

Modes: `token` (checks the repository, then prints one line: the token or nothing; exit 0), `online` (polls up to 120 s every 5 s; exit 0 when online), `watch` (used by the weekly workflow: repository check, one online check with no poll, version checks). Inputs: `GH_RUNNER_PAT` (validated `^[A-Za-z0-9_]{20,255}$`), `GH_RUNNER_REPO` (validated `^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$`, no `..` segment), optional `GH_RUNNER_NAME` (default `gce-e2micro`), `GH_RUNNER_CURL` (default `/usr/local/libexec/dilu/curl`, a test seam), `GH_RUNNER_NOW` (epoch seconds, a test seam for the clock), `GH_RUNNER_DOCKERFILE` (default `images/gh-runner/Dockerfile`), and from Actions `GITHUB_REPOSITORY` (the infra repository, which the runner repository must not equal). Calls, with headers `Accept: application/vnd.github+json` and `X-GitHub-Api-Version: 2022-11-28`:

| Call | URL | Success |
|------|-----|---------|
| repo | `GET https://api.github.com/repos/<repo>` | 200 and body has `"private": true` |
| list | `GET https://api.github.com/repos/<repo>/actions/runners?name=<name>&per_page=100` | 200 |
| token | `POST https://api.github.com/repos/<repo>/actions/runners/registration-token` | 201, body has `"token":"<value>"` |
| pinned release | `GET https://api.github.com/repos/actions/runner/releases/tags/v<pinned>` (`watch` only, no PAT sent) | 200, body has `published_at` |
| latest release | `GET https://api.github.com/repos/actions/runner/releases/latest` (`watch` only, no PAT sent) | 200, body has `published_at` |

The pinned version is the `ARG RUNNER_VERSION=` line of the Dockerfile, read with `$(<file)` and a bash regex. Online test: body matches `"name":"<name>"` followed, with no brace or bracket between, by `"status":"online"` (U14: the `name` filter may be ignored by the endpoint; the regex still holds). Timestamps parse with bash arithmetic (days from civil date), no `date`.

Curl rules (tested): `--proto =https`, `--noproxy '*'`, `-sS`, `--max-time 20`, `--retry 2`, no `-L`, no `-v`, no `--trace`, no `-o`; the PAT reaches curl only as `header = "Authorization: Bearer ..."` on a config piped to `-K -`, built after the charset check so a quote or newline cannot inject a directive. The body is read into a variable with `-w '\n%{http_code}'` and never printed.

Exit codes: 0 ok; 2 bad input; 20 HTTP 401 or 403 (`gh-runner: PAT rejected or lacks Administration access`); 21 HTTP 404 (`gh-runner: repository not found or PAT cannot see it`); 22 other HTTP status (`gh-runner: GitHub answered <status>`); 23 body without the expected field; 24 runner not online (`gh-runner: runner not online`); 25 repository is not private (`gh-runner: repository is public, refusing`); 26 repository equals `GITHUB_REPOSITORY` (`gh-runner: refusing to use this repository as the runner repository`); 27 the pinned runner release is more than 45 days old (`gh-runner: runner version pin is older than 45 days, bump it`); 28 the pinned release is more than 63 days older than the latest release (`gh-runner: pinned runner version is past GitHub's update cutoff`).

### Stream protocol to `runner.sh`

| Line | Content | Validation on the VM |
|------|---------|----------------------|
| 1 | registration token, or empty | empty, or `^[A-Za-z0-9_=-]{10,200}$` |
| 2 | repository `owner/name` | `^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$`, no `..`; required only when line 1 is non-empty |
| 3 onward | the script text | n/a |

The wrapper exports line 1 as `RUNNER_REG_TOKEN` and line 2 as `RUNNER_REPO`. The script copies them into local variables as its first action after the lock, runs `unset RUNNER_REG_TOKEN RUNNER_REPO` and never prints either. A value that fails validation exits 2 before any change and prints `vm-runner: bad token format` or `vm-runner: bad repository format` (never the value).

### Firewall rules (the same text in `runner.sh` and `boot.sh`)

Seven rules, in this order at the top of their chains. DNS to the metadata resolver stays open; everything else on that address, the RFC 1918 ranges (VPC peers) and the host's own listeners (sshd) are refused for traffic that comes from the Docker bridge.

| # | Chain | Rule |
|---|-------|------|
| 1 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -p udp --dport 53 -j ACCEPT` |
| 2 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -p tcp --dport 53 -j ACCEPT` |
| 3 | `DOCKER-USER` | `-i docker0 -d 169.254.169.254 -j REJECT` |
| 4 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 10/8> -j REJECT` |
| 5 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 172.16/12> -j REJECT` |
| 6 | `DOCKER-USER` | `-i docker0 -d <RFC 1918 block 192.168/16> -j REJECT` |

The script writes the three blocks in full dotted form (`iptables` reads `10/8` as a different address). `tests/public.sh` flags any four-octet private address, including these, so step S1 gives it an exact allow-list for the three block literals in `scripts/vm/runner.sh` and `scripts/vm/boot.sh` only, with self-test fixtures that a host address in the same ranges still fails. The blocks are reserved ranges, not an address of the owner's network (Complexity Tracking row).
| 7 | `INPUT` | `-i docker0 -m conntrack --ctstate NEW -j REJECT` |

A step checks each rule with `iptables -C`; if any is missing it deletes the ones present and inserts all seven in order (so a half-applied set cannot leave rule 3 before rule 1). U15 covers whether DNS from the container still works with rule 7 and rules 4 to 6 in place; the isolation step proves it each run.

### `scripts/vm/runner.sh` steps

Structure as 001: comments, `main() { ... }`, `main "$@"`. First lines of `main`: `umask 077`, `exec 9>/run/vm-runner.lock`, `flock -n 9` (busy: `vm-runner: busy`, exit 75), truncate `/var/log/vm-runner.log` when it is over 1 MiB, `exec 3>&1 >>/var/log/vm-runner.log 2>&1`, `say()` writing `vm-runner: ...` to fd 3, `set -euo pipefail`, an ERR trap (restores the previous container, below, then prints `vm-runner: failed <step> line <n>`), `say start`. Long-lived children run with `9>&-`. Each step prints `vm-runner: <step> changed|unchanged` (or `skipped <reason>` for swap).

| Step | State check | Action |
|------|-------------|--------|
| `docker` | `command -v docker`; poll `docker version --format '{{.Server.Version}}'` up to 60 s | Fails with `vm-runner: docker missing` or `vm-runner: docker not answering`. No change. Always first, before any input handling |
| `input` | Validate token and repository as above | Exit 2 on a bad value. Prints `input unchanged` |
| `swap` | `swapon --show=NAME --noheadings` lists the file | If missing: if free space under 4 GiB, `skipped (low disk)`; else `fallocate -l 512M`, `chmod 600`, `mkswap`, `swapon`; if `swapon` rejects the file (holes), retry once with a `dd`-made file. Any failure prints `swap skipped (<reason>)` and continues |
| `sysctl` | `/proc/sys/vm/swappiness` equals 20 | Write 20 with a builtin redirect |
| `firewall` | Seven `iptables -C` checks | Insert as above. The `DOCKER-USER` chain must exist, else the step fails the run before any container starts |
| `journal` | Run `journalctl --vacuum-size=64M` every time | `unchanged` when the output says it freed 0B, else `changed` |
| `image` | `docker image inspect <image>@sha256:<digest>` | `timeout 420 docker pull`; on failure prints a hint (`unauthorized`: package must be public; otherwise the daemon's message class, not its text) |
| `volumes` | `docker volume inspect` for each | `docker volume create` |
| `register` | Token non-empty? | If token empty: pass when the state volume holds `.runner` (checked through a throwaway container that overrides the entrypoint), else fail `vm-runner: not registered and no token`. If non-empty: wait for idle, `docker stop` the runner, run the registration container (below) with token and repository on stdin; `changed` |
| `container` | `docker inspect gh-runner`: image digest, `io.gh-runner.rev` label and running state match | Missing or drifted: wait for idle, `docker stop gh-runner`, `docker rename gh-runner gh-runner-old`, `docker run -d --name gh-runner ...` (flags below), then `docker rm gh-runner-old`. Stopped but matching: `docker start gh-runner`. `changed`. If any command after the stop fails, the ERR trap removes the new container, renames `gh-runner-old` back, starts it and prints `restored previous container` |
| `isolation` | `docker exec gh-runner bash -c '...'` as the container user | Checks: `id -u` is not 0; `/var/run/docker.sock` is absent; `/dev/tcp/169.254.169.254/80` refuses at once (under 1 s, not a timeout); `getent hosts github.com` resolves; no global or ULA address in `/proc/net/if_inet6`; `/dev/tcp/fd20:ce::254/80` does not connect; `docker network inspect bridge` shows `EnableIPv6` false. Any failure exits 1 with the failing check named. Prints `isolation unchanged` |
| `health` | `docker inspect` running after 20 s | Fails `vm-runner: container not running` with the last log line class (`auth`, `metadata`, `other`) |
| `prune` | Run `docker image prune -a -f` after the container is up | `changed` when it reports reclaimed space |
| `df` | Print `vm-runner: df <GiB free>` for the stateful partition | Pure report so a disk trend shows in CI logs |
| end | | `say ok` |

The script uses no `curl`, no `wget`, no network tool other than `docker pull`, no `printenv`, no `set -x`.

**Container flags.** Registration container: `docker run --rm -i --user 0 -e RUNNER_ALLOW_RUNASROOT=1 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --memory 256m --pids-limit 128 -v gh-runner-state:/state <image> register`. It runs as root for seconds so it can write `.env`, `.path` and the install tree's files in its throwaway layer; it chowns the three state files to 10001 with mode 0400 and exits. Run container: `docker run -d --name gh-runner --init --restart no --memory 512m --memory-swap 512m --cpus 1 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges --ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=64m --tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 --tmpfs /home/runner/.home:rw,nosuid,size=16m,uid=10001 -e HOME=/home/runner/.home --stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 -v gh-runner-state:/state:ro -v gh-runner-work:/home/runner/_work --label io.gh-runner.rev=<N> <image>`. Never `--privileged`, `--network host`, `--pid host`, `--ipc host`, `--device`, `--cap-add`, `--security-opt apparmor=unconfined` or `seccomp=unconfined`, a `:rw` state mount, a restart policy other than `no`, the Docker socket.

### `images/gh-runner/` contract

- **Dockerfile.** Stage `fetch`: `FROM debian:bookworm-slim@sha256:<pin>`, `ADD --checksum=sha256:<hash> <release url for ${RUNNER_VERSION}> /runner.tgz`, `tar -xzf` into `/runner`. Final stage: same base digest; `apt-get install -y --no-install-recommends ca-certificates git curl libssl3 libstdc++6 zlib1g libgcc-s1` (drop any already present after measuring); remove apt lists; strip setuid and setgid bits (`find / -xdev -perm /6000 -type f -exec chmod a-s {} +`); `useradd --uid 10001 --home-dir /home/runner runner` (no home directory creation); `COPY --from=fetch /runner /home/runner` left **root-owned**, `chmod -R go-w`; create the mount points `/state`, `/home/runner/_work`, `/home/runner/_diag` and `/home/runner/.home` (only `_work` owned by 10001; the tmpfs mounts set their own uid); root-owned symlinks `/home/runner/.runner`, `.credentials` and `.credentials_rsaparams` pointing at `/state/...`; `COPY` entrypoint, probe and hooks to `/opt/gh-runner` (root-owned, 0755); `ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 DOTNET_EnableDiagnostics=0 DOTNET_gcServer=0 DOTNET_gcConcurrent=0 ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/gh-runner/hooks/job-started.sh ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/gh-runner/hooks/job-completed.sh`; `USER 10001`; `WORKDIR /home/runner`; `ENTRYPOINT ["/opt/gh-runner/entrypoint.sh"]`; labels `org.opencontainers.image.source`, `org.opencontainers.image.revision` and the runner version. `ARG RUNNER_VERSION` and the checksum sit on adjacent lines so a version bump edits both. The image contains no `.env` and no `.path`.
- **entrypoint.sh** (`#!/bin/bash`, `set -euo pipefail`). Mode `register` (runs as root in the one-shot container): read line 1 (token) and line 2 (repository) from stdin, validate with the same patterns, export `ACTIONS_RUNNER_INPUT_TOKEN` and `ACTIONS_RUNNER_INPUT_URL`, run `./config.sh --unattended --name gce-e2micro --labels e2micro --work _work --replace --disableupdate`, then `chown 10001:10001` and `chmod 0400` the three files in `/state`, print `registered`. Mode `run` (default, uid 10001): run the probe (below); refuse with exit 78 when `/state/.runner` is missing; `exec /home/runner/bin/Runner.Listener run` directly (the `run.sh` wrapper copies a file into the install tree on every loop and would need a writable tree; with `--restart no` and `--disableupdate` its restart loop has no job; U-G checks SIGTERM handling). No copying from `/state`: the symlinks read it in place. Any other mode exits 2.
- **probe.sh** (sourced by the entrypoint and the job-started hook). Passes only when (a) general egress works (`getent hosts github.com` succeeds) and (b) a TCP connect to `169.254.169.254` port 80 is refused within 1 second. A connect that succeeds, a timeout and an unreachable network all fail. Prints `vm-runner-image: metadata reachable or firewall not ready` and returns 1.
- **hooks/job-started.sh.** Run the probe and exit 1 when it fails (a rule lost at runtime stops the next job). Remove every non-underscore entry under `/home/runner/_work` and everything under `/tmp`. Read free space of `/home/runner/_work`; below 3 GiB remove `_tool` and `_actions`; below 2 GiB print `disk low` and exit 1 (fails the job). Uses fixed absolute paths, no variable in an `rm` operand.
- **hooks/job-completed.sh.** Same removal without the disk check, then kill every process of the runner uid other than itself, its ancestors (the worker and listener tree) and PID 1, by iterating `/proc` with builtins. Never fails the job (`|| true` on removals and kills).

### Boot hook `scripts/vm/boot.sh`

Runs as root on each boot from `startup-script` metadata, which holds the script text, not a URL. In order: wait up to 120 s for Docker and the `DOCKER-USER` chain; install the seven firewall rules (the same text as `runner.sh`); activate the swap file if present and not active; write swappiness 20; then, only if the rules are confirmed present, `docker start gh-runner` when that container exists and is not running. Prints one line per outcome (rules added, rules present, chain wait timed out, swap on, swap absent, container started, container absent) to the startup-script journal. Always exits 0. No secrets and no network calls. It does not create the swap file or the container (the CI run does). If the chain never appears, the container stays stopped.

### Image workflow `.github/workflows/runner-image.yml`

| Job | Trigger | Permissions | Steps |
|-----|---------|-------------|-------|
| `build` | `pull_request` touching `images/gh-runner/**` or the workflow | `contents: read` | checkout (SHA, `persist-credentials: false`), setup-buildx (SHA), build with `load: true`, smoke test with `--network none`, size check; no login, no push |
| `publish` | `push` to `branches: [main]` touching the same paths, and `workflow_dispatch`; job-level `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'` | `contents: read`, `packages: write` | checkout (SHA, `persist-credentials: false`), setup-buildx (SHA), build once with `load: true` and `provenance: false`, smoke test with `--network none` (before any login), then login (password `${{ github.token }}`), `docker tag` and `docker push` the image that was tested as `ghcr.io/sudtanj/gh-runner:sha-<12 hex>`, read the digest from the push output, write it and the sizes to `$GITHUB_STEP_SUMMARY` |

Both have `timeout-minutes` (15), concurrency per ref, `runs-on: ubuntu-24.04`, and no build cache (`cache-from`, `cache-to` and `type=gha` are forbidden by `tests/repo.sh`). The smoke test runs the image with `--network none --entrypoint bash` and no volume: prints `id -u` (must be 10001), checks `command -v sudo docker` find nothing, `bin/Runner.Listener --version` and `config.sh --help` run, `git --version` runs, the install tree is not writable by 10001 (`test ! -w /home/runner/bin`), and `docker image inspect` size is under the ceilings. It also runs `Runner.Listener --version` with `--read-only` and the planned tmpfs mounts to prove the read-only layout (U-F).

### Weekly watcher `.github/workflows/runner-watch.yml`

Trigger: `schedule` (weekly) and `workflow_dispatch`. One job `runner-watch` in the dilu-runner container (digest pin), `environment: vm`, job-level `if: github.ref == 'refs/heads/main'`, `permissions: contents: read` and nothing else, `timeout-minutes: 10`, concurrency group. Two steps: the SHA-pinned checkout (`persist-credentials: false`) and a `dilu-env` step with `BWS_ACCESS_TOKEN` and `DILU_KEYS: "GH_RUNNER_PAT GH_RUNNER_REPO"` running `scripts/ci/gh-runner-api.sh watch`. It fails (and GitHub emails the owner) when the repository is public or equals this one, the PAT is rejected, the runner is not online, the pinned runner release is more than 45 days old, or it is more than 63 days older than the latest release. It writes nothing: no issue, no comment, no artifact, no publish. The owner's reminder is the failed run.

### Dependabot `.github/dependabot.yml`

Five lines cover both ecosystems (flow style; `tests/repo.sh` reads only `.github/workflows/`):

```text
version: 2
updates:
  - {package-ecosystem: github-actions, directory: /, schedule: {interval: weekly}}
  - {package-ecosystem: docker, directory: /images/gh-runner, schedule: {interval: weekly}}
```

It bumps the action SHA pins (keeping the version comment) and the `FROM ...@sha256:` base digest. It does not bump `RUNNER_VERSION` or its checksum (the watcher and the owner do) or the digest in `runner.sh` (a manual line per image release). A merged base bump runs `publish`; the owner then bumps the script's digest.

### Constitution, tests and docs interfaces

- `tests/repo.sh` learns: file `runner-image.yml` may hold jobs `build` and `publish` without a `container:`; those jobs must pass the rules in the amendment; `publish` must have the `if` guard above, `push: branches: [main]`, and `persist-credentials: false` on every checkout in both jobs; `github.token` may appear once, on a `password:` line under `docker/login-action`, in `publish` only; no `secrets.` context, no `cache-from`, `cache-to` or `type=gha`, and `--network none` in the smoke step; `runner-watch.yml` rules above (including `DILU_KEYS` exactly two keys, two steps, `contents: read` only); `vm-setup` keeps exactly two steps and its `DILU_KEYS` line may name only the six keys above; every job whose `runs-on` contains `self-hosted` sets `timeout-minutes` of 20 or less and its workflow has no `pull_request` trigger (the infra repository has no such job today; a runner registered to another repository would never pick it up, so the rule guards against a later mistake). `vm_jobs` still counts one.
- `tests/vm-setup.sh` job-text checks accept the multi-line run block with two `dilu-gcp-ssh` calls, require the exact first command, and require the second command's text.
- README: a layout line for each new file, how the runner works, the two Bitwarden keys, the image bump, the one-time owner steps, the label to use, the line that the runner is not a sandbox and serves one private repository.
## Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|-----------------------|------------|--------------------------------------|
| Image jobs outside dilu-runner (amendment 1.3.0) | A Docker build needs a daemon and BuildKit | A build inside dilu-runner has no daemon; moving the build to the owner's laptop makes the image unreproducible |
| `GITHUB_TOKEN` as `github.token` in one job | Publishing to ghcr.io from CI | A PAT in CI breaks Principle II and adds a stored secret |
| Private curl by path in dilu-runner | CI must call the GitHub API and the image has no `curl` on `PATH` | A new dilu-runner helper is cleaner but needs a change and a digest bump in another repository (open question 3) |
| Second script and second SSH session | Keeps the token out of `setup.sh`; separate failure domain (D8) | Folding into `setup.sh` is smaller but couples both and puts the token in every stream |
| `tests/vm-runner.sh` adapted from `tests/vm-setup.sh` | The new script needs the same structure checks | Parametrising the old test is a refactor of 600 lines for one more file; defer until a third script exists |
| `startup-script` boot hook that also starts the container (owner step) | Firewall rules and swap are kernel state lost at reboot; with `--restart no` the hook is the only thing that starts the runner after a reboot (security B2) | `--restart unless-stopped` starts the runner before the rules exist (a boot race the probe alone cannot close) |
| `--restart no` | Closes the boot race by construction | `always` or `unless-stopped` restart the container before `boot.sh` runs. Cost: a crash or OOM kill leaves the runner stopped until the next CI run or the weekly watcher notices (R10) |
| Non-ephemeral runner | PAT rule (D3) | Ephemeral needs the PAT on the VM |
| `--disableupdate` plus a weekly watcher workflow | The root-owned, read-only install tree (security B3) would break self-update; the watcher closes the 63-day cliff (devops B1) | Self-update (devops B1 option a) needs a writable tree the jobs can also write |
| Weekly watcher workflow `runner-watch.yml` and a second job that reads Bitwarden | Nothing else notices a runner that is offline or too old between pushes (devops B1, B2) | A manual check is the chore that gets forgotten |
| Custom image kept (devops 5.1 rejected) | The owner asked for a customised image; it also removes `sudo`, the Docker CLI and setuid binaries | The official image is simpler to run but larger and ships a passwordless `sudo` |
| RFC 1918 block literals allow-listed in `tests/public.sh` | The firewall rules must name the three blocks in dotted form, and the public-repo check flags four-octet private addresses | Writing `10/8` is read by `iptables` as another address; building the literals from parts hides them from the check instead of stating the exception |
| Digest bump by pull request | Pin by digest, no write token in CI | Automatic bump needs a token with `contents: write` |
| Dependabot file (5 lines) | Keeps action SHAs and the base digest from going stale | A manual calendar chore; Dependabot cannot bump the runner version and its checksum, so the watcher stays |
## Implementation steps

Order and parallelism: S1 first (the tests enforce the constitution). S2, S3, S4, S5 and S10 run in parallel after S1. S6 (owner) needs S3 merged, because the package must exist before it can be made public. S7 needs S3 and S6. S5 merges only after S7, because `runner.sh` pins a real digest. S8 needs S4, S5 and S7. S9 needs S8. Pull requests: PR1a = S1, PR1b = S2, S3, S10 (Dependabot), PR2 = S4, S5, S8 and the watcher (after S7), PR3 = S9 evidence if any doc changes. Every PR reaches `main` with green CI.

### S1. Constitution 1.3.0, `tests/repo.sh` rules (PR1a, first)

**Goal.** Allow the two image jobs and `github.token` under strict rules, add the watcher and self-hosted rules, and keep `repo.sh` green.
**Files.** `.specify/memory/constitution.md` (principles I and II text, version 1.3.0, amended date), `tests/repo.sh` (rules and fixtures), `CLAUDE.md` and `README.md` lines that state "every job".
**Acceptance.** `tests/repo.sh` passes on the current `ci.yml` and on fixture `runner-image.yml` and `runner-watch.yml` files; each violation fails with its own tag: image job in another file, job name not `build` or `publish`, `packages: write` on `build`, any `secrets.` reference, `github.token` outside the login `password:` line of `publish`, an action not pinned by SHA, a checkout without `persist-credentials: false` in an image job, `publish` without the exact `if` guard or without `push: branches: [main]`, a cache key (`cache-from`, `cache-to`, `type=gha`), a smoke step without `--network none`, a Bitwarden or `dilu-env` use in an image job, `id-token`, `pull_request_target`; for `runner-watch`: not in dilu-runner, no `environment: vm`, missing main guard, permissions other than `contents: read`, timeout above 10, more or fewer than two steps, `DILU_KEYS` other than the two keys, `BWS_ACCESS_TOKEN` outside the `dilu-env` step; for any job with `self-hosted` in `runs-on`: `timeout-minutes` above 20 or absent, or a `pull_request` trigger in its workflow. Existing fixtures still pass.
**Constraints.** Keep the line-based parser style; fail closed on forms it cannot read. No change to the rules for `vm-setup` yet (S8). Also in this step: extend `tests/public.sh` with an exact allow-list for the three RFC 1918 block literals in `scripts/vm/runner.sh` and `scripts/vm/boot.sh` (see "Firewall rules"), with self-test fixtures that a host address in those ranges, or the blocks in any other file, still fail.

### S2. Image files and `tests/image.sh` (PR1b, parallel)

**Goal.** The Dockerfile, entrypoint, probe and hooks per the contract, plus text checks.
**Files.** `images/gh-runner/Dockerfile`, `entrypoint.sh`, `probe.sh`, `hooks/job-started.sh`, `hooks/job-completed.sh`, `tests/image.sh`.
**Acceptance.** AC-010, AC-015 and AC-027 checks pass with mutation fixtures: base by digest, tarball `--checksum`, `--no-install-recommends`, numeric non-root `USER`, the `ENV` values, no `sudo` or Docker CLI package, setuid strip line, install tree left root-owned (no `--chown` on the runner copy, a `chmod -R go-w` line), symlinks to `/state`, no `.env` or `.path` creation, entrypoint order (probe before `exec`), `exec` of `Runner.Listener run` and not `run.sh`, token via `read -r`, no token in argv, hooks (probe in the start hook, every `rm` target starts with a fixed absolute path, the completion hook never fails the job and kills stray processes), `bash -n` clean. The engineer resolves the base image digest with `wget` against the registry API (the planning machine has no `curl`), takes the runner version and checksum from the release notes and records that the checksum was cross-checked against a streamed download (v2.339.1: both gave `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` on 2026-12-27), and records measured sizes in research.md after the first build.
**Constraints.** Nothing runs Docker locally. The build happens in CI (S3). Entry script reads the token only with `read -r`, never from arguments. The registration container, not the run container, may set `RUNNER_ALLOW_RUNASROOT`.

### S3. Image workflow (PR1b, after S1 and S2)

**Goal.** Build and smoke-test on PRs, publish from `main` only.
**Files.** `.github/workflows/runner-image.yml`, a `tests/image.sh` addition for the workflow text.
**Acceptance.** AC-014, AC-016 and AC-025: path filters, job permissions, SHA pins, `persist-credentials: false`, the publish guard, `provenance: false`, smoke step with `--network none` before any login, a single build that is smoke-tested and then pushed, size ceilings, digest in the summary, no cache. The first run on `main` publishes the image and prints a digest.
**Constraints.** Resolve each action's SHA at implementation time from the action's release page; write the tag as a comment as `ci.yml` does. `timeout-minutes: 15`. No `secrets.` context. The login password line is `${{ github.token }}`.

### S4. CI helper `scripts/ci/gh-runner-api.sh` and `tests/runner-api.sh` (PR2, parallel)

**Goal.** The `token`, `online` and `watch` modes and their exit codes.
**Files.** `scripts/ci/gh-runner-api.sh`, `tests/runner-api.sh`.
**Acceptance.** AC-012, AC-013, AC-023 and AC-024 against an exported stub function used through `GH_RUNNER_CURL`: online runner gives an empty token and no POST; offline gives a POST; HTTP 401, 403, 404, 500 map to exit 20, 21, 22; a body without `token` exits 23; a public repository exits 25 before any list or token call; the infra repository exits 26; a poll that never goes online exits 24 after bounded polls, pausing with `read -t`; `watch` exits 27 when the pinned release is older than 45 days and 28 when it is more than 63 days older than the latest (stub clock through `GH_RUNNER_NOW`, boundary cases at exactly 45 and 63 days); no PAT is sent to the release calls; bad inputs (space, newline, `..`, quote, 101 characters, empty, a PAT with a quote or newline or 256 characters) exit 2 before any call; the stub records that the PAT arrived only on the stdin config and never in argv, and that the curl flags include `--proto =https` and `--noproxy` and exclude `-L`, `-v`, `--trace`; no case prints a response body or a header; a stub that echoes the PAT in a header proves nothing leaves on stdout or stderr.
**Constraints.** Bash builtins only (`printf`, `[[ =~ ]]`, `read -t` for the poll pause: `read -r -t 5 <> <(:)`). No `cat`, `sleep`, `grep`, `sed`, `date`. The script must be runnable under `set -euo pipefail` in dilu-runner's bash 5.3.

### S5. `scripts/vm/runner.sh`, `scripts/vm/boot.sh`, `tests/vm-runner.sh` (PR2, parallel with S2 to S4, merge after S7)

**Goal.** The VM script per the steps table, and the boot hook.
**Files.** `scripts/vm/runner.sh`, `scripts/vm/boot.sh`, `tests/vm-runner.sh`.
**Acceptance.** AC-001 to AC-009 and AC-026. Structure checks adapted from `tests/vm-setup.sh` (wrapper, top level, lock, fd 3, `vm-runner:` prefix, ERR trap, no `set -x`, no `printenv`, truncated copies fail `bash -n`). Behaviour checks use the `check_runtime` technique of `tests/vm-setup.sh`: write a copy of the script with the lock, log, swap and state paths replaced by scratch paths, and run it with exported function stubs for `docker`, `iptables`, `swapon`, `mkswap`, `fallocate`, `dd`, `journalctl`, `flock`. Cases: all-present run prints `unchanged` for every changing step and issues no `docker run`, `rm`, `pull`, `volume create`, `iptables -I`; a first run issues each create once, in order; the stub `docker` records argv and stdin, so the test proves the token appears only on stdin and never in argv, environment or logs; Docker missing or not answering stops before any other call; bad token or repository values exit 2 with no stub call after `docker version`; the container argv has every flag of the plan and none of the forbidden ones (mutation fixtures); registration uses root only in the one-shot container; the failure paths (swap rejected, replacement fails after the old container stopped, so the old one is renamed back and started); a missing firewall chain fails the run; the seven rules appear in the same text in `runner.sh` and `boot.sh`; `boot.sh` installs rules before `docker start`, never starts the container when the chain never appears, and exits 0; a held lock exits 75; `vm-runner.log` over 1 MiB is truncated.
**Constraints.** Bash 4 features only. No `curl`, `wget`, `printenv`. Image digest constant in the form `ghcr.io/sudtanj/gh-runner@sha256:<64 hex>` (the real digest from S7; fixtures use a dummy one). Tests use only builtins; the image has no `mktemp`, `rm`, `tee`. Long-lived children use `9>&-`. `docker stop`, `docker rm` and `docker run` for the runner container never run while a job is active (idle wait, then exit 75).

### S6. Owner setup (owner, no repository change)

The owner does, in this order (details in [quickstart.md](./quickstart.md)): create the runner repository's fine-grained PAT (90 days); add `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to Bitwarden and give the CI machine account read on them; move `BWS_ACCESS_TOKEN` into the `vm` environment and delete the repository secret (security B1); after S3's first publish, make the ghcr package public and limit its Actions access to this repository; run the one-line checks U1, U2, U3, U4, U15; check that the VM's service account is not the default compute account and that the CI deploy account cannot set instance metadata; set the infra repository's fork approval and the runner repository's settings; after S5 merges, paste `scripts/vm/boot.sh` into the `startup-script` metadata key.

### S7. First publish and digest (after S3 and S6)

**Goal.** A published image whose digest the script can pin.
**Acceptance.** The `publish` job's summary shows `sha256:<64 hex>`, sizes within the ceilings (or the ceilings are updated in this file with the measured numbers and a reason), the package is public with access limited to this repository, and an anonymous `docker pull` of the digest works from the VM (quickstart Q0). The pull request that pins the digest names the previous digest, or "none" for the first.

### S8. Wire the job (PR2, after S4, S5 and S7)

**Goal.** `vm-setup` runs the second session and the online check.
**Files.** `.github/workflows/ci.yml`, `tests/repo.sh` (vm-setup run-block rule and `DILU_KEYS` allow-list), `tests/vm-setup.sh` (job-text checks), `scripts/vm/runner.sh` (digest), `README.md`, `CLAUDE.md`.
**Acceptance.** AC-011 and AC-012: two steps still, `DILU_KEYS` exact, the PAT unset before the first `dilu-gcp-ssh`, mask line before any `dilu-gcp-ssh`, no `tok`, `pat` or `GH_RUNNER_PAT` in a `--command` string, no `${{` in the run block, Bitwarden values quoted, no `GITHUB_ENV` or artifact. All tests green. First live run: runner shows `online` and the job passes. Owner check (AC-028): the repository's secret list is empty and `BWS_ACCESS_TOKEN` sits in the `vm` environment.
**Constraints.** The sum of the two remote windows (840 + 900 s) exceeds the 20-minute job limit on paper. If the first live run shows `setup.sh` ends in seconds, leave it; do not raise the job limit (`tests/repo.sh` caps it at 20 minutes). Record the measured durations here.

### S9. Live proof and docs (owner plus engineer)

Run quickstart Q1 to Q10. Record the measured idle memory, in-job memory, image sizes, journal findings, disk throughput and the verified or refuted unverified items in research.md. Update README.

### S10. Watcher workflow and Dependabot (PR1b for Dependabot, PR2 for the watcher)

**Goal.** Something notices a stopped or too-old runner between pushes, and action pins and the base digest do not go stale.
**Files.** `.github/workflows/runner-watch.yml`, `.github/dependabot.yml`, additions to `tests/repo.sh` (S1 holds the rules), `tests/image.sh` (Dependabot file text), `tests/runner-api.sh` (`watch`).
**Acceptance.** AC-023 and AC-029: the workflow text matches the rules in S1; `dependabot.yml` names both ecosystems with the right directories; the first manual run from the Actions tab passes with an online runner and fails (exit 24) with the container stopped.
**Constraints.** Read-only: `contents: read`, no issue or comment, no artifact, no publish. The watcher never receives `GH_RUNNER_PAT` outside `dilu-env`.

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Static | `bash -n` on every `*.sh`, including the Dockerfile's shell scripts | `ci.yml` syntax step (it globs `**/*.sh`) |
| Static | `tests/repo.sh`, `tests/public.sh`, `tests/vm-setup.sh` still green with the new workflows and the changed job | dilu-runner |
| Behaviour | `tests/vm-runner.sh`: structure, truncated copies, stubbed runs (all-present, first run, docker missing, bad input, swap fail, firewall fail, replacement failure and restore, busy lock, flags, stdin-only token, boot hook order) | dilu-runner |
| Behaviour | `tests/runner-api.sh`: status mapping, private and infra-repo checks, version-age checks, no body or header printed, PAT on stdin only, curl flags, input validation, poll timeout (stub clock) | dilu-runner |
| Static | `tests/image.sh`: Dockerfile, entrypoint, probe and hooks text rules with mutation fixtures, workflow text, Dependabot file | dilu-runner |
| Build | Image build, smoke test with `--network none` and `--read-only`, size ceilings | `runner-image.yml` `build` (PR) and `publish` (main) |
| Live | Quickstart Q0 (anonymous pull), Q1 (first run online), Q2 (second run all `unchanged`, no token requested), Q3 (reboot), Q4 (workspace cleaned, disk returns), Q5 (isolation from a job), Q6 (PAT rotation), Q7 (forced re-registration), Q8 (removal), Q9 (watcher passes and fails as expected), Q10 (firewall and DNS from a container) | Owner and the `vm-setup` job |
| Property | The invariants below | qa, as bash loops over generated inputs in the test files |

Mapping of AC to test is in the spec table and tracked in tasks.md.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Repository check | Runner repository is public, or equals this repository, or the PAT cannot see it | Helper exit 25, 26, 21 | Job fails before any VM change; the watcher fails the same way | `tests/runner-api.sh` |
| PAT | Expired (90 days), revoked, wrong repository, missing Administration permission | HTTP 401, 403 or 404 from the helper | Job fails with a message that names the PAT or the repository; nothing changes on the VM; a runner already online keeps working | `tests/runner-api.sh`; Q6 |
| GitHub API | Down, slow, returns garbage | `--max-time 20`, `--retry 2`, status map, parse check | Exit 22 or 23; no retry beyond curl's own; job fails | `tests/runner-api.sh` |
| Token | Older than one hour or malformed | Format check on the VM; registration failure | Exit 2 before any change, or registration fails: previous state stays, container keeps running | `tests/vm-runner.sh`; Q7 |
| Stream | Dropped before the script is read | Wrapper `read` gets EOF; truncated script fails `bash -n` | Nothing runs; job fails (non-zero exit) | `tests/vm-runner.sh` truncation |
| Docker | Missing, daemon not up, hung | `command -v`, 60 s poll, per-call `timeout` | Fails first with `docker missing` or `docker not answering`; no change | `tests/vm-runner.sh` |
| Image | Private package, tag moved, digest wrong, registry down, disk full during pull | Pull failure under `timeout 420` | Fails with the hint class; previous container keeps running | `tests/vm-runner.sh` stub failing pull; Q0 |
| Volumes | Create fails | `set -e`, ERR trap | Fails with the step name | stub |
| Swap | Kernel refuses, holes, low disk, create fails halfway | `swapon` status, free-space check | `fallocate` then `dd` retry, else `swap skipped (reason)`; a half-written file is removed before the next try | stub |
| Firewall | `iptables` missing, no `DOCKER-USER` chain, partial rule set | `-C` and `-I` exit status | Run fails; no container is (re)started in this run; an already-running container keeps running; the rule set is deleted and re-inserted whole | stub |
| Firewall at runtime | Rules flushed after start (dockerd restart, manual flush) | Probe in the job-start hook | The next job fails at start with the probe message; the next CI run re-applies the rules | `tests/image.sh`; Q10 |
| Reboot | Boot hook missing or late | No `docker start` | Container stays stopped (fail closed); the next CI run or the weekly watcher shows it | Q3 |
| Reboot | Probe passes during network start-up | Probe needs working egress and an immediate refusal | Unreachable or timeout counts as exposed, so it fails closed | `tests/image.sh` |
| Register | Name taken, GitHub rejects | Registration container exit status | `register` fails; state volume unchanged; `--replace` handles name clashes | stub |
| Container | `docker run` fails (flags), OOM at start | Exit status, `health` step | Fails with the step name; the old container was renamed, not removed, so the ERR trap restores and restarts it (`restored previous container`) | stub |
| Replace while busy | A job is running | `docker top` shows `Runner.Worker` | Waits up to 240 s, then exit 75 `busy running a job`; the job is untouched | stub |
| Runner crash | OOM kill, listener exit | `--restart no`: container stays stopped | Next CI run starts it; the weekly watcher exits 24 if none ran (R10) | stub; Q5 variant |
| Runner offline in GitHub | Network, deleted runner, 14-day expiry | CI `online` poll times out (exit 24); weekly watcher | Job fails; next run sees no online runner and passes a token | Q7 |
| Runner too old | 45 days after the pinned release | Watcher exit 27 (reminder); exit 28 past GitHub's cutoff | Owner bumps version and checksum | `tests/runner-api.sh` |
| Hooks | Cleanup fails, disk low, probe fails | Hook exit status | Job fails at start with `disk low` or the probe message; completion hook never fails the job | `tests/image.sh`; Q4 |
| OOM | A job exceeds 512 MiB (no container swap) | Container killed | Job fails; VM survives; runner stays stopped until the next run (R10) | Q5 variant |
| Disk | Work volume, logs, images fill the disk | Start hook guard, log caps, `prune -a`, journal vacuum, log truncation | Job fails early instead of the VM filling | Q4 |
| Journal | Volatile journal eats RAM | `journal` step vacuums to 64 MB each run | Bounded | stub |
| Image build | Checksum mismatch, base moved, tarball URL gone | `ADD --checksum` fails | Build fails; nothing published | build job |
| Publish | Run from a branch or by dispatch off `main`; `packages: write` denied; package linked to another repository | Job-level `if`; push fails | Job skipped or fails; the script keeps the old digest | `tests/repo.sh`; publish job |
| Public repo | A repository name, token or PAT lands in a file or log | `tests/public.sh`, mask line, review | Blocked at PR, or treat as leaked: rotate the PAT, delete and re-register the runner | `tests/public.sh`, `tests/runner-api.sh` |
| Concurrency | Two `vm-setup` runs | CI concurrency group; `flock` | Second waits, or exits 75 | `tests/vm-runner.sh` |
| Secret location | `BWS_ACCESS_TOKEN` still a repository secret | Owner check (AC-028) | Any branch workflow can read it; the owner fixes before the first live run | Q1 pre-check |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **The PAT or the registration token leaked: into a public log, a process list, `docker inspect`, or the VM's disk, or `BWS_ACCESS_TOKEN` was readable from a branch.** Prevented by the stdin-only curl config with a charset-checked PAT, masking before first use, no API bodies printed, `--proto =https` and no redirects, the PAT unset from the step environment before any SSH call, a static remote wrapper with the token read from stdin and `unset` after use, a stdin-fed registration container, the token moved into the `vm` environment, `tests/runner-api.sh` and `tests/vm-runner.sh` checking argv and environment of every stub call, and `tests/public.sh`. A leak means: rotate the PAT, delete the runner in GitHub, re-register; if `BWS_ACCESS_TOKEN` leaked, rotate it too.
2. **A job escaped to the VM, the VPC or the GCP identity, or planted a foothold.** Prevented by a non-root uid, dropped capabilities, `no-new-privileges`, stripped setuid bits, a read-only root, a root-owned install tree, a read-only state mount, no `.env` persistence, hooks the job cannot replace, a firewall that refuses metadata (except DNS), VPC ranges and host listeners, the probe at start and at every job, the isolation check on every run (it fails the run), and a stray-process kill after every job. Residual: a kernel or runc escape (R1), and the runner's own credentials readable by a job.
3. **The VM ran out of memory or disk and CI deployment died with it.** Prevented by the 512 MiB limit with no container swap, a 512 MiB host swap as a safety net only, the pids limit, `--cpus 1`, log caps, the start hook's disk guard, `docker image prune -a -f`, journal vacuum, a truncated script log, and the host reserve. The numbers are unverified until S9; the live checks measure them and the limit follows the rule in research D7.
4. **The runner silently stopped taking jobs.** Causes: older than 63 days without a bump, offline over 14 days and deleted, registration lost, boot hook missing, a crash with `--restart no`. Prevented by the `online` poll in CI, the token fetch that re-registers when it is not online, the weekly watcher (online, 45-day pin age, 63-day cutoff), and the runbooks. A crash between two CI runs and two watcher runs is the residual (R10).
5. **The first live run failed on a COS assumption.** `swapon` on a file, the `DOCKER-USER` chain, `iptables` backend, DNS through the new rules, `startup-script` ordering, the Docker client config home, an image library missing for .NET, the read-only layout. Prevented by the unverified items with a one-command check each before S8, the build smoke test that runs the runner binary under `--read-only`, and degrade rules (swap) versus fail rules (firewall).

## Invariants (qa turns these into property tests)

- I1. For any workflow file, every job outside `runner-image.yml` runs in the one dilu-runner digest; in `runner-image.yml` only jobs named `build` and `publish` may lack a container.
- I2. For any workflow file, `secrets.X` implies `X` is `BWS_ACCESS_TOKEN`; `github.token` appears at most once, on a `password:` line of the publish job; no `id-token`, no `vars.`, no `pull_request_target`; `runner-image.yml` has no `cache-from`, `cache-to` or `type=gha`.
- I3. For any run of `runner.sh` with any token and repository values, the token never appears in any argument vector of a stub call, in any stub call's environment, on fd 3, or in the log file; the repository value never appears on fd 3.
- I4. For any token that does not match the allowed class, and any repository value that does not match `owner/name`, `runner.sh` exits 2 and makes no stub call after `docker version`.
- I5. For any state in which every stub reports "present and matching", a run prints `unchanged` for every changing step and makes no `docker run`, `docker rm`, `docker stop`, `docker pull`, `docker volume create`, `iptables -I`, `swapon`, `mkswap`, `fallocate` or `dd` call.
- I6. Running `runner.sh` twice yields the same state as running it once.
- I7. For any proper prefix of `runner.sh` that cuts inside `main`, bash reports a syntax error and runs no statement.
- I8. For any `docker run` argv built by `runner.sh` for the runner container, it contains `--memory 512m`, `--memory-swap 512m`, `--cpus 1`, `--pids-limit`, `--restart no`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only`, `--log-driver local` with both log options, a `:ro` state mount and exactly one other `-v` (the work volume), and none of `--privileged`, `--net host`/`--network host`, `--pid host`, `--ipc host`, `--device`, `--cap-add`, `apparmor=unconfined`, `seccomp=unconfined`, `docker.sock`, `/mnt/stateful_partition`, or a restart policy other than `no`.
- I9. For any image reference in a tracked file under `scripts/`, it has the form `ghcr.io/sudtanj/gh-runner@sha256:` followed by 64 lowercase hex characters, and no tag form appears.
- I10. For any HTTP status the helper's stub returns, the exit code is the one in the table, and stdout holds at most the token line.
- I11. For any `online` poll whose stub never reports online, the helper exits 24 after at most the configured number of polls and pauses through `read -t`, never an external command.
- I12. For any Dockerfile, the final `USER` is numeric and not 0, the base reference has `@sha256:`, the tarball `ADD` carries `--checksum=sha256:`, and the runner copy has no `--chown`.
- I13. For any hook script, no `rm` operand is built from an unset-able variable; every `rm` target begins with a fixed absolute path.
- I14. For any tracked file, no line matches a token shape or a four-octet private address, except the three RFC 1918 block literals in `scripts/vm/runner.sh` and `scripts/vm/boot.sh` that `tests/public.sh` allow-lists exactly (a host address in those ranges, or the blocks in another file, still fails). The metadata address is not private and needs no exception.
- I15. For any two `runner.sh` executions, even when GitHub cancelled the first CI job, their running times do not overlap: the second exits 75.
- I16. For any version-age input, the `watch` mode exits 27 when the pinned release is more than 45 days old and 28 when it is more than 63 days older than the latest release, and exits 0 at exactly 45 and 63 days.
- I17. For any repository the stub reports as public, or equal to the infra repository, the helper exits 25 or 26 before any list or token request.
- I18. For any `--command` string in a workflow, the names `tok`, `pat` and `GH_RUNNER_PAT` do not appear in it.
- I19. For any run of `boot.sh`, every `iptables` insertion precedes every `docker start`; when the chain never appears, no `docker start` is issued and the exit status is 0.
- I20. For any self-hosted job in any workflow, `timeout-minutes` is a number of 20 or less.

## feiyi-edge-cases checklist

- **Inputs**: Handled. Empty, space, newline, quote, `..`, 101-character and non-ASCII repository values exit 2 before use (AC-006, I4). Empty token is a valid input (no registration). Token with newline or space fails the class check. A PAT with a quote or newline or outside `^[A-Za-z0-9_]{20,255}$` exits 2 before curl is built. Duplicate runner name: `--replace`. Truncated or malformed API JSON: exit 23. Repository value in a URL is validated first (no path injection). Maximum script size stays under 64 KB (AC-004). Dockerfile version string that is not `[0-9.]+`: the watcher exits 2.
- **State**: Handled. First run on a bare VM, a second run, a run after a partial first run (image pulled, no volumes; volumes, no registration; registered, no container), a run after a reboot with and without the boot hook, a run after the runner was deleted in GitHub, an upgrade run with a new digest and a failed replacement are all defined by the steps table (state check first, old container kept until the new one runs). Crash midway: each step checks state, so re-running finishes the rest. State from an older version: the `io.gh-runner.rev` label and the image digest tell the script when to replace the container; volumes survive replacement.
- **Time and concurrency**: Handled. CI concurrency group plus `flock`; replacement waits for an idle worker (240 s cap); `timeout` on every Docker call, 900 s on the session, 15-minute build jobs, 10-minute watcher, 20-minute self-hosted jobs; the registration token lives one hour and is used within seconds; the watcher's age checks use one clock reading per run and are tested at the 45 and 63 day boundaries; a push event delivered twice runs twice and the second is all `unchanged`; a PAT that expires at the boundary fails with exit 20 in both the deploy job and the watcher.
- **Resources**: Handled. Memory limit 512 MiB with no container swap and a 512 MiB host swap, `--cpus 1`, pids cap, log caps (30 MB), disk guard in the job-start hook, `docker image prune -a -f`, journal vacuum each run, script log truncated above 1 MiB, tmpfs mounts of 64, 16 and 16 MiB counted against the container limit. Everything that grows is bounded. The 1 GB limit also applies to the VM scripts (they do not buffer large data) and to the planning machine (nothing here builds). Free-tier egress above 1 GB a month is a cost the plan does not cap (R4).
- **Permissions and trust boundaries**: Handled and the main risk. PAT: repository-scoped, Administration write, 90 days, only in Bitwarden, the `vm` environment steps on `main`, and an unset-before-SSH shell variable; the token is one hour and repository-scoped; `BWS_ACCESS_TOKEN` lives in the `vm` environment only; the container user is non-root without capabilities, with a root-owned tree and a read-only state mount; the runner's own credentials are readable by a job (R1); the VM's cloud identity and the VPC are blocked from jobs (D6) and the owner checks the VM's service account. Values trusted by mistake: the repository value and the token come from Bitwarden and the API and are validated by class before use; the image digest is pinned in the script, not read from the environment; the runner repository's visibility is checked, not assumed.
- **UI**: N/A. There is no screen; the job log is the only surface. Its states are queued, running, passed, failed, skipped and cancelled, as in 001. The runner's online status shows in GitHub's runner settings.

## Assessments from the lead

[devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md) were produced by separate reviewers against commit 7c6b7ef of this plan. The lead resolved the conflicts between them; this plan follows those resolutions. The tables below record each blocker and where the plan addresses it. Every blocker is addressed.

### Devops blockers

| ID | Finding | Resolution | Where |
|----|---------|------------|-------|
| B1 | The 63-day cutoff fails silently | Keep `--disableupdate` (security B3 needs the root-owned tree). A weekly read-only watcher fails when the pinned release is more than 45 days old or more than 63 days older than the latest release | Interfaces: Weekly watcher, exit codes 27 and 28; S10; research D12; R2 |
| B2 | Nothing watches the runner between runs | The watcher checks `online` weekly; `tests/repo.sh` requires every self-hosted job to set `timeout-minutes` of 20 or less | Interfaces: Weekly watcher, tests interfaces; S1, S10; I20 |
| B3 | Swap, memory and timeouts do not fit the standard disk | `--memory 512m --memory-swap 512m`, `--cpus 1`, `fallocate` 512 MiB swap, 420 s pull, 900 s session, unconditional journal vacuum, `docker image prune -a -f`, log truncation, no build cache | Interfaces: runner.sh steps and container flags; Technical Context budgets; research D7 |
| B4 | A public repository plus a self-hosted runner runs fork code | The helper requires `"private": true` and refuses the infra repository; `tests/repo.sh` forbids a `pull_request` trigger on a self-hosted workflow; the owner sets fork approval and the runner repository's fork settings | Interfaces: helper exit codes 25 and 26; S1; quickstart steps 10 and 11 |
| Rec | `--restart always` | Not adopted: `--restart no` with `boot.sh` starting the container (security B2); the ERR trap restores the old container | Settled design questions; `container` step |
| Rec | Dependabot, boot output lines, log truncation, `df` line, previous digest in PRs, IPv4-only check | Adopted | S10, S7, `boot.sh`, `df` step, isolation step |
| 5.1 | Use the official image | Rejected by the lead: the owner asked for a customised image | Architecture decision: alternatives |
| 5.2 | Drop `--disableupdate` | Rejected (see B1) | Architecture decision |
| 5.3 | Drop the PAT | Not adopted: the owner chose CI-driven recovery | Spec decision 5 |

### Security blockers and recommendations

| ID | Finding | Resolution | Where |
|----|---------|------------|-------|
| B1 | `BWS_ACCESS_TOKEN` is a repository secret, so the `vm` environment protects nothing | Owner step: move it into the `vm` environment, deployment branches `main`, delete the repository secret; rotation optional (the owner is the only collaborator and fork workflows need approval); AC-028 | S6, S8; quickstart step 9 |
| B2 | Boot race and a probe that passes on "unreachable" | `--restart no`; `boot.sh` installs the rules, then `docker start`; the probe passes only on an immediate refusal with working egress and also runs in the job-start hook; the ERR trap restores the old container | Interfaces: `boot.sh`, `probe.sh`, hooks, `container` step |
| B3 | Job-writable runner state and install tree | `/state` mounted `:ro`; no `.env` or `.path`; root-owned install tree with `_work`, `_diag` and `.home` the only writable paths; `Runner.Listener` executed directly; stray processes killed in the completion hook | Interfaces: image contract, container flags; S2; research D11 |
| B4 | The publish job can run from any ref | Job-level `if` plus `push: branches: [main]`; `persist-credentials: false`; `tests/repo.sh` asserts them | Interfaces: image workflow; S1, S3 |
| R-PRIV | Refuse to register on a public repository | Helper checks `"private": true`, refuses the infra repository | Interfaces: helper; AC-024 |
| R-NET | Close host and VPC paths | Seven firewall rules: DNS only to the metadata address, RFC 1918 and host listeners refused | Interfaces: firewall rules; AC-026 |
| R-V6 | Keep the container IPv4-only | Isolation step checks `/proc/net/if_inet6`, the bridge setting and the IPv6 metadata address | `isolation` step |
| R-PAT | Shorten and isolate the PAT | 90 days, charset check, PAT unset before SSH. A separate machine account is not adopted (the owner keeps one `BWS_ACCESS_TOKEN`; B1 matters more) | Interfaces: CI step, helper; quickstart step 1 |
| R-SA | Make the VM service account harmless | Owner check that it is not the default compute account | quickstart step 4 |
| Medium | Token handling, supply chain, digest flow, boot-hook source, curl flags, no GHA cache, smoke test `--network none`, ghcr access list, rebuild cadence | Adopted: curl flags tested; build cache removed; smoke test before login with `--network none`; package access limited to this repository; the watcher's 45-day reminder is the rebuild cadence (a fresh bump rebuilds the apt layer; the weekly Dependabot base bump covers the base); `startup-script` holds text, not a URL | Interfaces; research D9, D12 |
| Optional | A required reviewer on the `vm` environment | Not adopted: it blocks unattended deploys; the owner may add it | Open item O3 |
| Low | Egress cap, README wording, no self-hosted job in the infra repository | Egress: accepted (R4); README says "not a sandbox"; the self-hosted rule allows only a bounded job and no `pull_request` trigger | Interfaces: README line; S1 |

The infrastructure and security notes the plan carried before the reviews are superseded by these tables.

## Rollout and rollback

**Rollout.** PR1a and PR1b merge and publish the first image. The owner does S6, then S7 records the digest. PR2 (helper, script, job, watcher) merges; its first `vm-setup` run registers the runner and the online poll proves it. The boot hook is attached after PR2 merges. A failing run before the first registration changes nothing on the runner side.

**Rollback.**
- Stop using the runner: delete it in GitHub (runbook Q8) and run `docker rm -f gh-runner` on the VM (an IAP SSH session). Optional: `docker volume rm gh-runner-state gh-runner-work`, `swapoff` and delete the swap file, remove the `startup-script` key, delete the seven firewall rules (`iptables -D`).
- Revert PR2: `ci.yml` runs the first session only; the VM keeps the container until removed as above (no step removes it). Disable or delete `runner-watch.yml` in the same revert, or it fails every week.
- Revert the image: bump the digest back to the previous one (named in the bump PR); the script replaces the container and prunes.
- Remove the secrets: delete `GH_RUNNER_PAT` and `GH_RUNNER_REPO` from Bitwarden and revoke the PAT in GitHub.
- The constitution amendment stays unless the owner reverts S1.

## Unverified items that block implementation

U1, U2, U2b, U3, U6 and U15 block S5 and S8: run the one-line checks in the quickstart before writing the script and the CI step. U10, U13 and U-F block the Dockerfile (S2) only at build time, and the CI smoke test catches them. U9 blocks S3 until the first build. The rest are measured in S9.

## Open risks

- **R1 Runner credentials readable by a job.** A hostile job can impersonate the runner for the one repository until the owner deletes it. Accepted; consequence of the non-ephemeral mode. The read-only state mount and root-owned tree stop it from changing the runner's own code.
- **R2 Runner version drift.** 63-day cutoff; the watcher fails at 45 days and at 63. Needs the owner to act on the failed run.
- **R3 COS assumptions.** Swap on a file, `DOCKER-USER`, boot order. Degrade or fail closed; U1, U2, U5.
- **R4 Egress cost.** Jobs that upload more than 1 GB a month cost money. No cap. A billing budget alert is the owner's control.
- **R5 Host SSH and VPC reachable from containers.** Closed by firewall rules 4 to 7; the rules are IPv4 and depend on U2 and U15.
- **R6 No image scan, unpinned Debian package versions.** Accept for v1; Dependabot bumps the base digest weekly, and the 45-day bump rebuilds the packages.
- **R7 The private curl path.** An internal path of dilu-runner; a change in that image breaks the helper. `tests/` cannot see it. The `vm-setup` job and the watcher fail loudly at the first call (U6). Open question 3 is the fix.
- **R8 Duplicate test structure.** About 400 lines copied from `tests/vm-setup.sh`; drift risk between the two. Refactor when a third script arrives.
- **R9 A fine-grained PAT with Administration write is powerful inside its repository.** Single repository, 90 days, Bitwarden only.
- **R10 `--restart no`.** An OOM kill or listener crash leaves the runner stopped until the next push to `main` or the next weekly watcher run, which fails and emails. Accepted by the lead for fail-closed boots. The owner can start it by hand (`docker start gh-runner`).
- **R11 The watcher is a second job holding the Bitwarden token.** It runs on `main` only in the `vm` environment with `contents: read`; a mistake in its rules widens the token's reach. `tests/repo.sh` pins its shape.
- **R12 Read-only root layout is untested.** U-F: the smoke test proves the listener starts, not that every job tool works; a job that writes outside `_work`, `/tmp` or the home tmpfs fails by design.
