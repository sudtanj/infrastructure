# Implementation Plan: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Branch**: `002-vm-gh-runner` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No Dockerfile, script, workflow or test is written here. Implementation starts after the owner answers the open questions in the spec (each has a default the plan assumes) and the blocking unverified items below are cleared. `tasks.md` is generated from this plan and marks the tasks only the owner can do.

## Summary

CI converges the VM in two IAP SSH sessions inside the existing `vm-setup` step. The first streams `scripts/vm/setup.sh` as in feature 001. The second streams the new `scripts/vm/runner.sh` after two lines: a one-hour GitHub registration token (empty when the runner is already online) and the runner repository name. `runner.sh` checks Docker, prepares swap, the metadata block and the journal, pulls `ghcr.io/sudtanj/gh-runner@sha256:<digest>`, registers one non-ephemeral runner through a one-shot container that reads the token from stdin, and starts one long-running container with hard memory, CPU, process and log limits, no socket, no capabilities and no host mounts but two named volumes. Docker's `--restart unless-stopped` keeps it alive across reboots, so no systemd unit and no `/etc` file exists.

The PAT stays in Bitwarden and in the CI step's memory. CI uses it to list the repository's runners and, only when none is online, to request a registration token. A helper script `scripts/ci/gh-runner-api.sh` does both calls with dilu-runner's private curl. After the sessions, the same helper polls GitHub until the runner shows `online`, which is the end-to-end proof.

The image is built from `images/gh-runner/` on `debian:bookworm-slim` (digest-pinned) plus the runner tarball (checksum-pinned), as uid 10001, with self-update off, invariant globalization and job hooks that wipe the workspace. A new workflow builds it on pull requests (no push) and publishes it on `main` with `GITHUB_TOKEN`. The script pins the digest; the owner bumps it by pull request.

Two parts need the owner: a one-time `startup-script` metadata key (`scripts/vm/boot.sh`, re-applies swap and the metadata block at boot) and making the ghcr package public. Everything else runs from CI.

## Technical Context

**Execution Environment**: CI jobs in dilu-runner, pinned by digest, except the two image jobs, which need a Docker daemon and run on `ubuntu-24.04` (constitution amendment below). The VM scripts run as root on COS, under the VM's own bash, with `docker`, `iptables`, `swapon` and coreutils (U1). The CI helper runs in dilu-runner: bash 5.3 builtins plus the private curl by path.

**Language/Version**: bash for the VM scripts (bash 4 features only; the VM's bash version is unverified), the entrypoint and hooks (Debian bookworm's bash 5.2), the CI helper (dilu-runner's bash 5.3, builtins only), and the tests. Dockerfile syntax `docker/dockerfile:1`.

**Secrets**: CI holds only `BWS_ACCESS_TOKEN`. New Bitwarden keys read by the `vm-setup` step through `DILU_KEYS`: `GH_RUNNER_PAT`, `GH_RUNNER_REPO`. The image jobs hold no secret but the automatic `GITHUB_TOKEN` (publish job, `packages: write`).

**Primary Dependencies**: `dilu-env`, `dilu-gcp-ssh` and the private curl from dilu-runner; `docker/setup-buildx-action`, `docker/login-action`, `docker/build-push-action`, `actions/checkout` (each pinned by SHA at implementation); on the VM `docker`, `iptables`, `swapon`, `mkswap`, `dd`, `flock`, `timeout`, `journalctl`.

**Storage**: VM: swap file `/mnt/stateful_partition/swapfile`; `/var/lib/vm-runner/docker` (empty Docker client config); Docker volumes `gh-runner-state` and `gh-runner-work`; log `/var/log/vm-runner.log`; lock `/run/vm-runner.lock`. Nothing under `/etc`.

**Testing**: bash tests in `tests/`, in dilu-runner, builtins and stubs only: `tests/vm-runner.sh` (runner.sh and boot.sh), `tests/runner-api.sh` (CI helper), `tests/image.sh` (Dockerfile, entrypoint, hooks, image workflow text), plus extended `tests/repo.sh` and `tests/vm-setup.sh`. Live checks are the image workflow's smoke step and the quickstart.

**Target Platform**: COS on an e2-micro (linux/amd64); image `linux/amd64`.

**Project Type**: bash scripts, one Dockerfile, two workflows.

**Performance Goals**: runner online within 10 minutes of merge on a cold VM (SC-001). The runner session ends in under 10 minutes (remote limit 600 s).

**Budgets** (ceilings the live checks measure; research D1, D7): idle container memory 150 MiB; host available memory at least 250 MiB with the runner idle; image 260 MB compressed and 700 MB unpacked until the first build sets real numbers; disk after 50 jobs at most 5 GiB for the work volume (guarded at 3 GiB free), runner images (the current one, plus one old one while a replacement runs) and logs (30 MB).

**Constraints**: 1 GiB RAM, 30 GB disk; the stream is one command argument for `setup.sh` (64 KB cap) and a stdin payload for `runner.sh` (same cap kept); job limit stays at 20 minutes. The two remote windows (840 s for `setup.sh`, 600 s for `runner.sh`) can add up to more than that, but `setup.sh` ends in seconds while it is a skeleton; the job limit is the ceiling, and the remote `timeout` ends whatever GitHub cancels. The planning machine has 1 GB and no Docker: nothing here was built.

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
| IV. Simplicity | Watch: second script, second session, boot hook, image workflow, three new tests; each has a Complexity Tracking row |
| V. Every AC has a test | PARTIAL: live ACs listed in the spec Gaps |
| VI. Public repository | PASS: placeholders only; the repository name, token and PAT never appear; image name `ghcr.io/sudtanj/gh-runner` is a public package name the owner chose |
| VII. Lean runs | PASS: image jobs run only when `images/gh-runner/**` changes; `type=gha` cache; the runner session adds one SSH handshake, which the plan accepts (D8) |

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

Principle I gets one exception: a job whose purpose is to build and publish a container image MAY run without a job container, on a GitHub-hosted runner, if all hold: it sits in `.github/workflows/runner-image.yml` under the job names the tests allow; every action in it is pinned by commit SHA; its `permissions` block lists `contents: read` and, for the publish job only, `packages: write`; it reads no Bitwarden value and no `secrets.` context; it runs only for the paths it builds. Principle II gets one sentence: the per-run `GITHUB_TOKEN` is not a stored secret; a workflow MAY reference it only as `github.token` in the publish job's registry login. `tests/repo.sh` enforces both.

### Principle VII note

The image workflow adds a Docker build to CI. It runs only when `images/gh-runner/**` or its workflow changes, reuses layers with the GHA cache, and its build stage downloads the 143 MB runner tarball only on a cache miss.

## Project Structure

### Documentation (this feature)

```text
specs/002-vm-gh-runner/
├── spec.md
├── plan.md
├── research.md
├── quickstart.md
├── tasks.md
└── checklists/requirements.md
```

### Source code (repository root)

```text
images/gh-runner/
├── Dockerfile               # NEW
├── entrypoint.sh            # NEW: modes register | run
└── hooks/
    ├── job-started.sh       # NEW
    └── job-completed.sh     # NEW
.github/workflows/
├── ci.yml                   # CHANGE: DILU_KEYS, run block of vm-setup
└── runner-image.yml         # NEW: build (PR) and publish (main)
scripts/
├── ci/gh-runner-api.sh      # NEW: token | online, runs in dilu-runner
└── vm/
    ├── setup.sh             # UNCHANGED
    ├── runner.sh            # NEW
    └── boot.sh              # NEW: startup-script body
tests/
├── vm-runner.sh             # NEW: runner.sh and boot.sh
├── runner-api.sh            # NEW
├── image.sh                 # NEW
├── repo.sh                  # CHANGE: image-job rules, vm-setup run block, DILU_KEYS
└── vm-setup.sh              # CHANGE: job-text checks accept the second session
.specify/memory/constitution.md  # CHANGE: 1.3.0
README.md                    # CHANGE: layout, how it runs, new secrets, image bump
CLAUDE.md                    # CHANGE: one line on the image and runner script
```

## Architecture decision

**Chosen.** One long-running, non-ephemeral runner in one container, registered with a CI-fetched one-hour token that travels on the SSH stream's first line; state kept in two named Docker volumes; restart by Docker's policy; per-boot kernel state (swap, metadata block) re-applied by a `startup-script` boot hook and by each CI run; a fail-closed entrypoint check; image built from the runner tarball on Debian slim; script separate from `setup.sh`.

**Alternatives rejected** (detail in [research.md](./research.md)):

| Alternative | Why not |
|-------------|---------|
| Ephemeral runner (flag) or JIT config, one registration per job | Needs a new credential after every job, so the PAT or a token minter on the VM, which the owner ruled out (D3) |
| PAT on the VM, VM mints tokens | Same rule; the PAT would sit in memory and in crash dumps |
| Official `ghcr.io/actions/actions-runner` image | Ships `sudo` with no password, the Docker CLI, buildx, a PPA git and extra tools a socket-less runner does not use (D1) |
| Alpine base | No musl runner build (D1) |
| systemd unit recreated each boot by cloud-init | `/etc` is tmpfs; a unit duplicates what Docker's restart policy gives, and still needs a metadata key (D5) |
| Runner on the host (no Docker) | COS has no package manager, root is read-only, `/home` and `/var` are noexec |
| Docker socket or Docker-in-Docker for jobs | Root on the VM for any job; the owner ruled it out |
| In-container blackhole route for the metadata server | Metadata address is also the DNS resolver; breaks name resolution (D6) |
| Runner steps inside `setup.sh` | Puts the token in every setup stream and couples failure domains (D8) |
| zram swap | Module and tool availability on COS unverified; a file needs neither (D7) |
| Automatic digest bump by a workflow | Needs a write token; the bump is one line per release |

## Settled design questions

- **Which name and labels.** Runner name `gce-e2micro`, labels `e2micro` plus the defaults. Both are constants in `runner.sh` and the helper (not identifiers of the owner's project). Workflows target `runs-on: [self-hosted, e2micro]`.
- **Constant values in the script.** Image reference, runner name, limits, volume names, swap size and the config revision (`CONFIG_REV`) are constants at the top of `main`.
- **When does the container get replaced.** When it is missing, stopped with a changed config, or its image digest or `io.gh-runner.rev` label differs from the script's. Replacement waits up to 240 seconds for an idle worker (`docker top` shows no `Runner.Worker`), then exits 75 with `vm-runner: busy running a job`.
- **Registration.** Happens when the token line is non-empty. Registration with `--replace` overwrites any runner of the same name. A missing registration with an empty token fails with a message that names the cause.
- **Exit codes of the script.** 0 ok; 1 a step failed (the ERR trap prints `failed <step> line <n>`); 75 busy (lock or running job); 2 usage or bad input before any change.
- **Output channel.** As in 001: tool output goes to `/var/log/vm-runner.log`; fd 3 carries only lines starting `vm-runner:`. The repository name and token never go to fd 3 or the log (the script logs `register: <name>` only; `docker logs` output stays in the log file and is not forwarded).
- **Failure to apply swap** prints `vm-runner: swap skipped (<reason>)` and continues. **Failure to apply the metadata rule fails the run**: the runner must not start unprotected.
- **`--read-only` root** is not in v1 (research D11).
- **Timeouts.** Every `docker pull` runs under `timeout 240`, every other `docker` call under `timeout 60`, `docker stop` under 45. The remote wrapper uses `timeout -k 10 600`.

## Interfaces

### CI step (change to `.github/workflows/ci.yml`, job `vm-setup`)

Same two steps (checkout, then the `dilu-env` step). `DILU_KEYS` becomes `"GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO"`. The `run:` block becomes, in outline (the engineer settles the quoting and keeps every Bitwarden value quoted, which `tests/repo.sh` enforces):

```text
dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh
tok=$(scripts/ci/gh-runner-api.sh token)
[[ -z $tok ]] || echo "::add-mask::$tok"
printf '%s\n%s\n%s\n' "$tok" "$GH_RUNNER_REPO" "$(<scripts/vm/runner.sh)" |
  dilu-gcp-ssh --command 'sudo timeout -k 10 600 bash -c '\''IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'\'''
scripts/ci/gh-runner-api.sh online
```

dilu-runner has no `cat`: the local side uses `$(<file)`. Because `$(<file)` drops trailing newlines, the script ends with `main "$@"` and bash does not need the final newline. The `tok` assignment must not echo the token; `gh-runner-api.sh` writes diagnostics to stderr with fixed text only.

### `scripts/ci/gh-runner-api.sh`

Modes: `token` (prints one line: the token or nothing; exit 0), `online` (polls up to 120 s every 5 s; exit 0 when online). Inputs: `GH_RUNNER_PAT`, `GH_RUNNER_REPO` (validated `^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$`, no `..` segment), optional `GH_RUNNER_NAME` (default `gce-e2micro`), `GH_RUNNER_CURL` (default `/usr/local/libexec/dilu/curl`, a test seam). Calls, with headers `Accept: application/vnd.github+json` and `X-GitHub-Api-Version: 2022-11-28`:

| Call | URL | Success |
|------|-----|---------|
| list | `GET https://api.github.com/repos/<repo>/actions/runners?name=<name>&per_page=100` | 200 |
| token | `POST https://api.github.com/repos/<repo>/actions/runners/registration-token` | 201, body has `"token":"<value>"` |

Online test: body matches `"name":"<name>"` followed, with no brace or bracket between, by `"status":"online"` (U14: the `name` filter may be ignored by the endpoint; the regex still holds). The PAT reaches curl only as `header = "Authorization: Bearer ..."` on a config piped to `-K -`. Curl runs with `-sS --max-time 20 --retry 2 -o /dev/null`-free capture: the body is read into a variable with `-w '\n%{http_code}'`. Never prints a body. Exit codes: 0 ok; 20 HTTP 401 or 403 (`gh-runner: PAT rejected or lacks Administration access`); 21 HTTP 404 (`gh-runner: repository not found or PAT cannot see it`); 22 other HTTP status (`gh-runner: GitHub answered <status>`); 23 body without the expected field; 24 `online` timed out (`gh-runner: runner not online after 120 s`); 2 bad input.

### Stream protocol to `runner.sh`

| Line | Content | Validation on the VM |
|------|---------|----------------------|
| 1 | registration token, or empty | empty, or `^[A-Za-z0-9_=-]{10,200}$` |
| 2 | repository `owner/name` | `^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$`, no `..`; required only when line 1 is non-empty |
| 3 onward | the script text | n/a |

The wrapper exports line 1 as `RUNNER_REG_TOKEN` and line 2 as `RUNNER_REPO`. The script copies them into local variables, runs `unset RUNNER_REG_TOKEN RUNNER_REPO` and never prints either. A value that fails validation exits 2 before any change and prints `vm-runner: bad token format` or `vm-runner: bad repository format` (never the value).

### `scripts/vm/runner.sh` steps

Structure as 001: comments, `main() { ... }`, `main "$@"`. First lines of `main`: `umask 077`, `exec 9>/run/vm-runner.lock`, `flock -n 9` (busy: `vm-runner: busy`, exit 75), `exec 3>&1 >>/var/log/vm-runner.log 2>&1`, `say()` writing `vm-runner: ...` to fd 3, `set -euo pipefail`, ERR trap printing `vm-runner: failed <step> line <n>`, `say start`. Long-lived children run with `9>&-`. Each step prints `vm-runner: <step> changed|unchanged` (or `skipped <reason>` for swap, `ok`/`unchanged` for pure checks).

| Step | State check | Action |
|------|-------------|--------|
| `docker` | `command -v docker`; poll `docker version --format '{{.Server.Version}}'` up to 60 s | Fails with `vm-runner: docker missing` or `vm-runner: docker not answering`. No change. Always first, before any input handling |
| `input` | Validate token and repository as above | Exit 2 on a bad value. Not a changing step; prints `input unchanged` |
| `swap` | `swapon --show=NAME --noheadings` lists the file | If missing: if free space under 4 GiB, `skipped (low disk)`; else `dd` 1 GiB non-sparse, `chmod 600`, `mkswap`, `swapon`. Any failure prints `swap skipped (<reason>)` and continues |
| `sysctl` | `/proc/sys/vm/swappiness` equals 20 | Write 20 with a builtin redirect |
| `metadata` | `iptables -C DOCKER-USER -d 169.254.169.254 -p tcp -m multiport --dports 80,443 -j REJECT` | If missing, `iptables -I DOCKER-USER 1 ...` (the chain must exist, else the step fails the run). The same rule is in `boot.sh` |
| `journal` | `journalctl --disk-usage` parsed to bytes | Above 64 MB: `journalctl --vacuum-size=64M`, `changed` |
| `image` | `docker image inspect <image>@sha256:<digest>` | `timeout 240 docker pull`; on failure prints a hint (`unauthorized`: package must be public; otherwise the daemon's message class, not its text) |
| `volumes` | `docker volume inspect` for each | `docker volume create` |
| `register` | Token non-empty? | If token empty: pass when the state volume holds `.runner` (checked through a throwaway container that overrides the entrypoint), else fail `vm-runner: not registered and no token`. If non-empty: wait for idle, `docker stop` the runner, run the registration container: `docker run --rm -i -v gh-runner-state:/state <image> register` with token and repository on stdin; `changed` |
| `container` | `docker inspect gh-runner`: image digest, `io.gh-runner.rev` label and running state match | Missing or drifted: wait for idle, `docker rm -f`, `docker run -d ...` (flags in research D11). Stopped but matching: `docker start`. `changed` |
| `isolation` | `docker exec gh-runner bash -c '...'` as the container user | Checks `id -u` is not 0, `/var/run/docker.sock` is absent, `/dev/tcp/169.254.169.254/80` refuses. Any failure exits 1 with the failing check named. Prints `isolation unchanged` |
| `health` | `docker inspect` running and `RestartCount` unchanged after 20 s | Fails `vm-runner: container restarting` with the last log line class (`auth`, `metadata`, `other`) |
| `prune` | Runner images other than the current one | `docker image rm` each (skip if in use); `changed` when any removed |
| end | | `say ok` |

The script uses no `curl`, no `wget`, no network tool other than `docker pull`, no `env`/`printenv`, no `set -x`.

### `images/gh-runner/` contract

- **Dockerfile.** Stage `fetch`: `FROM debian:bookworm-slim@sha256:<pin>`, `ADD --checksum=sha256:<hash> <release url for ${RUNNER_VERSION}> /runner.tgz`, `tar -xzf` into `/runner`. Final stage: same base digest; `apt-get install -y --no-install-recommends ca-certificates git curl libssl3 libstdc++6 zlib1g libgcc-s1` (drop any already present after measuring); remove apt lists; strip setuid and setgid bits (`find / -xdev -perm /6000 -type f -exec chmod a-s {} +`); `useradd --uid 10001 --create-home --home-dir /home/runner runner`; `COPY --from=fetch --chown=10001:10001 /runner /home/runner`; create `/state` and `/home/runner/_work` owned by 10001 so named volumes inherit the owner; `COPY` entrypoint and hooks to `/opt/gh-runner` (root-owned, mode 0755, not writable by the runner user); `ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 DOTNET_EnableDiagnostics=0 DOTNET_gcServer=0 DOTNET_gcConcurrent=0 ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 RUNNER_MANUALLY_TRAP_SIG=1 ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/gh-runner/hooks/job-started.sh ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/gh-runner/hooks/job-completed.sh`; `USER 10001`; `WORKDIR /home/runner`; `ENTRYPOINT ["/opt/gh-runner/entrypoint.sh"]`; labels `org.opencontainers.image.source`, `org.opencontainers.image.revision` and the runner version. `ARG RUNNER_VERSION` and the checksum sit on adjacent lines so a version bump edits both.
- **entrypoint.sh** (`#!/bin/bash`, `set -euo pipefail`). Mode `register`: read line 1 (token) and line 2 (repository) from stdin, validate with the same patterns, export `ACTIONS_RUNNER_INPUT_TOKEN` and `ACTIONS_RUNNER_INPUT_URL`, run `./config.sh --unattended --name gce-e2micro --labels e2micro --work _work --replace --disableupdate`, then copy `.runner`, `.credentials`, `.credentials_rsaparams`, `.env` and `.path` into `/state` (mode 600), print `registered`. Mode `run` (default): refuse when the metadata server accepts a TCP connect on port 80 within 3 seconds (`vm-runner-image: metadata reachable, refusing to start`, exit 1); refuse with exit 78 when `/state/.runner` is missing; copy the five files back from `/state`; clear stale workspaces; `exec ./run.sh`. Any other mode exits 2.
- **hooks/job-started.sh.** Remove every non-underscore entry under `/home/runner/_work` and everything under `/tmp` owned by the runner user. Read free space of `/home/runner/_work`; below 3 GiB remove `_tool` and `_actions`; below 2 GiB print `disk low` and exit 1 (fails the job). Uses fixed absolute paths, no variable in an `rm` operand.
- **hooks/job-completed.sh.** Same removal without the disk check. Never fails the job (`|| true` on removals).

### Boot hook `scripts/vm/boot.sh`

Runs as root on each boot from `startup-script` metadata. Waits up to 120 s for `DOCKER-USER`, adds the metadata rule if missing, activates the swap file if present and not active, writes swappiness 20, always exits 0, prints to the serial console only (stdout). It has no secrets and no network calls. It does not create the swap file (the CI run does).

### Image workflow `.github/workflows/runner-image.yml`

| Job | Trigger | Permissions | Steps |
|-----|---------|-------------|-------|
| `build` | `pull_request` touching `images/gh-runner/**` or the workflow | `contents: read` | checkout (SHA), setup-buildx (SHA), build with `load: true`, smoke test, size check; no login, no push |
| `publish` | `push` to `main` touching the same paths, and `workflow_dispatch` on `main` | `contents: read`, `packages: write` | the same, then login (password `${{ github.token }}`), build and push `ghcr.io/sudtanj/gh-runner:sha-<12 hex>` with `provenance: false`, write the digest and sizes to `$GITHUB_STEP_SUMMARY` |

Both have `timeout-minutes` (15), concurrency per ref, `runs-on: ubuntu-24.04`. The smoke test runs the image with `--entrypoint bash`: prints `id -u` (must be 10001), checks `command -v sudo docker` find nothing, `bin/Runner.Listener --version` and `config.sh --help` run, `git --version` runs, and `docker image inspect` size is under the ceilings.

### Constitution, tests and docs interfaces

- `tests/repo.sh` learns: file `runner-image.yml` may hold jobs `build` and `publish` without a `container:`; those jobs must pass the rules in the amendment; `github.token` may appear once, on a `password:` line under `docker/login-action`, in `publish` only; no `secrets.` context in the file; `vm-setup` keeps exactly two steps and its `DILU_KEYS` line may name only the six keys above. `vm_jobs` still counts one.
- `tests/vm-setup.sh` job-text checks accept the multi-line run block with two `dilu-gcp-ssh` calls, require the exact first command, and require the second command's text.
- README: a layout line for each new file, how the runner works, the two Bitwarden keys, the image bump, the one-time owner steps, the label to use.

## Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|-----------------------|------------|--------------------------------------|
| Image jobs outside dilu-runner (amendment 1.3.0) | A Docker build needs a daemon and BuildKit | A build inside dilu-runner has no daemon; moving the build to the owner's laptop makes the image unreproducible |
| `GITHUB_TOKEN` as `github.token` in one job | Publishing to ghcr.io from CI | A PAT in CI breaks Principle II and adds a stored secret |
| Private curl by path in dilu-runner | CI must call the GitHub API and the image has no `curl` on `PATH` | A new dilu-runner helper is cleaner but needs a change and a digest bump in another repository (open question 3) |
| Second script and second SSH session | Keeps the token out of `setup.sh`; separate failure domain (D8) | Folding into `setup.sh` is smaller but couples both and puts the token in every stream |
| `tests/vm-runner.sh` adapted from `tests/vm-setup.sh` | The new script needs the same structure checks | Parametrising the old test is a refactor of 600 lines for one more file; defer until a third script exists |
| `startup-script` boot hook (owner step) | Swap and the metadata rule are kernel state lost at reboot; COS keeps no `/etc` | No hook leaves a window or a stopped runner after every reboot (fail closed) |
| Non-ephemeral runner | PAT rule (D3) | Ephemeral needs the PAT on the VM |
| Digest bump by pull request | Pin by digest, no write token in CI | Automatic bump needs a token with `contents: write` |

## Implementation steps

Order and parallelism: S1 first (the tests enforce the constitution). S2, S3, S4 and S5 run in parallel after S1. S6 (owner) needs S3 merged, because the package must exist before it can be made public. S7 needs S3 and S6. S5 merges only after S7, because `runner.sh` pins a real digest. S8 needs S4, S5 and S7. S9 needs S8. Pull requests: PR1 = S1 to S4, PR2 = S5 and S8 (after S7), PR3 = S9 evidence if any doc changes. Every PR reaches `main` with green CI.

### S1. Constitution 1.3.0, `tests/repo.sh` rules (PR1, first)

**Goal.** Allow the two image jobs and `github.token` under strict rules, and keep `repo.sh` green.
**Files.** `.specify/memory/constitution.md` (principles I and II text, version 1.3.0, amended date), `tests/repo.sh` (rules and fixtures), `CLAUDE.md` and `README.md` lines that state "every job".
**Acceptance.** `tests/repo.sh` passes on the current `ci.yml` and on a fixture `runner-image.yml`; each violation in the amendment fails with its own tag: image job in another file, job name not `build` or `publish`, `packages: write` on `build`, any `secrets.` reference, `github.token` outside the login `password:` line, an action not pinned by SHA, a Bitwarden or `dilu-env` use in an image job, `id-token`, `pull_request_target`. Existing fixtures still pass.
**Constraints.** Keep the line-based parser style; fail closed on forms it cannot read. No change to rules for `vm-setup` yet (S8).

### S2. Image files and `tests/image.sh` (PR1, parallel)

**Goal.** The Dockerfile, entrypoint and hooks per the contract, plus text checks.
**Files.** `images/gh-runner/Dockerfile`, `entrypoint.sh`, `hooks/job-started.sh`, `hooks/job-completed.sh`, `tests/image.sh`.
**Acceptance.** AC-015 checks pass with mutation fixtures: base by digest, tarball `--checksum`, `--no-install-recommends`, numeric non-root `USER`, the six `ENV` values, no `sudo`/Docker CLI package, setuid strip line, entrypoint order (metadata check before `exec ./run.sh`), no `rm` operand built from a variable in the hooks, `bash -n` clean. The engineer resolves the base digest with `wget` against the registry, and records the checksum source (release notes) and the measured sizes in research.md after the first build.
**Constraints.** Nothing runs Docker locally. The build happens in CI (S3). The checksum for v2.339.1 is `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` (checked against a streamed download on 2026-12-27); re-check against the release page if the version differs. Entry script reads the token only with `read -r`, never from arguments.

### S3. Image workflow (PR1, after S1 and S2)

**Goal.** Build and smoke-test on PRs, publish on `main`.
**Files.** `.github/workflows/runner-image.yml`, a `tests/image.sh` addition for the workflow text.
**Acceptance.** AC-014 and AC-016: path filters, job permissions, SHA pins, `provenance: false`, smoke step, size ceilings, digest in the summary. The first run on `main` publishes the image and prints a digest.
**Constraints.** Resolve each action's SHA at implementation time from the action's release page; write the tag as a comment as `ci.yml` does. `timeout-minutes: 15`. No `secrets.` context. The login password line is `${{ github.token }}`.

### S4. CI helper `scripts/ci/gh-runner-api.sh` and `tests/runner-api.sh` (PR1, parallel)

**Goal.** The `token` and `online` modes and their exit codes.
**Files.** `scripts/ci/gh-runner-api.sh`, `tests/runner-api.sh`.
**Acceptance.** AC-012 and AC-013 against an exported stub function used through `GH_RUNNER_CURL`: online runner gives an empty token and no POST; offline gives a POST; HTTP 401, 403, 404, 500 map to exit 20, 21, 22; a body without `token` exits 23; the stub records that the PAT came only on stdin config and never in argv; no run prints a body or a token to stdout other than the token line in `token` mode; a repository value with a space, newline, `..`, quote or 101 characters exits 2 before any call.
**Constraints.** Bash builtins only (`printf`, `[[ =~ ]]`, `read -t` for the poll pause: `read -r -t 5 <> <(:)`). No `cat`, `sleep`, `grep`, `sed`. The script must be runnable under `set -euo pipefail` in dilu-runner's bash 5.3.

### S5. `scripts/vm/runner.sh`, `scripts/vm/boot.sh`, `tests/vm-runner.sh` (PR2, parallel with S2 to S4, merge after S7)

**Goal.** The VM script per the steps table, and the boot hook.
**Files.** `scripts/vm/runner.sh`, `scripts/vm/boot.sh`, `tests/vm-runner.sh`.
**Acceptance.** AC-001 to AC-009. Structure checks adapted from `tests/vm-setup.sh` (wrapper, top level, lock, fd 3, `vm-runner:` prefix, ERR trap, no `set -x`, no `env`, truncated copies fail `bash -n`). Behaviour checks use the `check_runtime` technique of `tests/vm-setup.sh`: write a copy of the script with the lock, log, swap and state paths replaced by scratch paths, and run it with exported function stubs for `docker`, `iptables`, `swapon`, `mkswap`, `dd`, `journalctl`, `flock`. Cases: all-present run prints `unchanged` for every step and issues no `docker run`, `rm`, `pull`, `volume create`; a first run issues each create once, in order; the stub `docker` records argv and stdin, so the test proves the token appears only on stdin and never in argv, environment or logs; Docker missing or not answering stops before any other call; bad token or repository values exit 2 with no stub call after `docker version`; the container argv has every flag of D11 and none of the forbidden ones (mutation fixtures); `swapon` failing prints `swap skipped` and the run still ends `ok`; missing `iptables` or chain fails the run; a held lock exits 75.
**Constraints.** Bash 4 features only. No `curl`, `wget`, `env`, `printenv`. Image digest constant in the form `ghcr.io/sudtanj/gh-runner@sha256:<64 hex>` (the real digest from S7; fixtures use a dummy one). Tests use only builtins; the image has no `mktemp`, `rm`, `tee`. Long-lived children use `9>&-`. `docker stop`, `docker rm` and `docker run` for the runner container never run while a job is active (idle wait, then exit 75).

### S6. Owner setup (owner, no repository change)

The owner does, in this order (details in [quickstart.md](./quickstart.md)): create the runner repository's fine-grained PAT; add `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to Bitwarden and give the CI machine account read access; after S3's first publish, make the ghcr package public; run the one-line checks U1, U2, U4 on the VM; set the `startup-script` metadata to `scripts/vm/boot.sh` (after S5 merges).

### S7. First publish and digest (after S3 and S6)

**Goal.** A published image whose digest the script can pin.
**Acceptance.** The `publish` job's summary shows `sha256:<64 hex>`, sizes within the ceilings (or the ceilings are updated in this file with the measured numbers and a reason), the package is public, and an anonymous `docker pull` of the digest works from the VM (quickstart Q0).

### S8. Wire the job (PR2, after S4, S5 and S7)

**Goal.** `vm-setup` runs the second session and the online check.
**Files.** `.github/workflows/ci.yml`, `tests/repo.sh` (vm-setup run-block rule and `DILU_KEYS` allow-list), `tests/vm-setup.sh` (job-text checks), `scripts/vm/runner.sh` (digest), `README.md`, `CLAUDE.md`.
**Acceptance.** AC-011 and AC-012: two steps still, `DILU_KEYS` exact, mask line before the second `dilu-gcp-ssh`, no `${{` in the run block, Bitwarden values quoted, no `GITHUB_ENV`/artifact. All tests green. First live run: runner shows `online` and the job passes.
**Constraints.** The sum of the two remote windows (840 + 600 s) exceeds the 20-minute job limit on paper. If the first live run shows `setup.sh` ends in seconds, leave it; do not raise the job limit (`tests/repo.sh` caps it at 20 minutes). Record the measured durations here.

### S9. Live proof and docs (owner plus engineer)

Run quickstart Q1 to Q8. Record the measured idle memory, image sizes, journal findings and the verified or refuted unverified items in research.md. Update README.

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Static | `bash -n` on every `*.sh`, including the Dockerfile's shell scripts | `ci.yml` syntax step (it globs `**/*.sh`) |
| Static | `tests/repo.sh`, `tests/public.sh`, `tests/vm-setup.sh` still green with the new workflows and the changed job | dilu-runner |
| Behaviour | `tests/vm-runner.sh`: structure, truncated copies, stubbed runs (all-present, first run, docker missing, bad input, swap fail, iptables fail, busy lock, flags, stdin-only token) | dilu-runner |
| Behaviour | `tests/runner-api.sh`: status mapping, no body printed, PAT on stdin only, input validation, poll timeout (stub clock) | dilu-runner |
| Static | `tests/image.sh`: Dockerfile, entrypoint and hooks text rules with mutation fixtures, workflow text | dilu-runner |
| Build | Image build, smoke test, size ceilings | `runner-image.yml` `build` (PR) and `publish` (main) |
| Live | Quickstart Q0 (anonymous pull), Q1 (first run online), Q2 (second run all `unchanged`, no token requested), Q3 (reboot), Q4 (workspace cleaned, disk returns), Q5 (isolation from a job), Q6 (PAT rotation), Q7 (forced re-registration), Q8 (removal) | Owner and the `vm-setup` job |
| Property | The invariants below | qa, as bash loops over generated inputs in the test files |

Mapping of AC to test is in the spec table and tracked in tasks.md.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| PAT | Expired, revoked, wrong repository, missing Administration permission | HTTP 401, 403 or 404 from the helper | Job fails with a message that names the PAT or the repository; nothing changes on the VM; a runner already online keeps working | `tests/runner-api.sh`; Q6 |
| GitHub API | Down, slow, returns garbage | `--max-time 20`, `--retry 2`, status map, parse check | Exit 22 or 23; no retry beyond curl's own; job fails | `tests/runner-api.sh` |
| Token | Older than one hour or malformed | Format check on the VM; registration failure | Exit 2 before any change, or registration fails: previous state stays, container keeps running | `tests/vm-runner.sh`; Q7 |
| Stream | Dropped before the script is read | Wrapper `read` gets EOF; truncated script fails `bash -n` | Nothing runs; job fails (non-zero exit) | `tests/vm-runner.sh` truncation |
| Docker | Missing, daemon not up, hung | `command -v`, 60 s poll, per-call `timeout` | Fails first with `docker missing` or `docker not answering`; no change | `tests/vm-runner.sh` |
| Image | Private package, tag moved, digest wrong, registry down, disk full during pull | Pull failure under `timeout 240` | Fails with the hint class; previous container keeps running | `tests/vm-runner.sh` stub failing pull; Q0 |
| Volumes | Create fails | `set -e`, ERR trap | Fails with the step name | stub |
| Swap | Kernel refuses, low disk, create fails halfway | `swapon` status, free-space check | `swap skipped (reason)`; a half-written file is removed before the next try (the step deletes a file that is not an active swap area and has the wrong size) | stub |
| Metadata rule | `iptables` missing, no `DOCKER-USER` chain | `-C` and `-I` exit status | Run fails; container not (re)started in this run; an already-running container keeps running | stub |
| Metadata at reboot | Boot hook missing or late | Entrypoint probe | Container exits 1 and Docker retries with backoff; jobs wait; no exposure | Q3 |
| Register | Name taken, GitHub rejects | Registration container exit status | `register` fails; state volume unchanged; `--replace` handles name clashes | stub |
| Container | `docker run` fails (flags), OOM at start | Exit status, `health` step | Fails with the step name. The old container is removed just before the new one starts, so a failed start leaves no runner until the next run; the image was pulled and verified first, which keeps that window short | stub |
| Replace while busy | A job is running | `docker top` shows `Runner.Worker` | Waits up to 240 s, then exit 75 `busy running a job`; the job is untouched | stub |
| Runner offline in GitHub | Network, deleted runner, 14-day expiry | CI `online` poll times out (exit 24) | Job fails; next run sees no online runner and passes a token | Q7 |
| Runner too old | Past 63 days without bump | Runner stops taking jobs; `online` poll may still pass | Owner reminder; GitHub's deprecation endpoint (future check) | none (R2) |
| Hooks | Cleanup fails, disk low | Hook exit status | Job fails at start with `disk low`; completion hook never fails the job | `tests/image.sh`; Q4 |
| OOM | A job exceeds 640 MiB | Container killed, restarts | Job fails; VM survives | Q5 variant |
| Disk | Work volume, logs, images fill the disk | Start hook guard, log caps, prune step, journal step | Job fails early instead of the VM filling | Q4 |
| Journal | Volatile journal eats RAM | `journal` step parses usage | Vacuum to 64 MB | stub |
| Image build | Checksum mismatch, base moved, tarball URL gone | `ADD --checksum` fails | Build fails; nothing published | build job |
| Publish | `packages: write` denied, package linked to another repository | Push fails | Job fails; the script keeps the old digest | publish job |
| Public repo | A repository name, token or PAT lands in a file or log | `tests/public.sh`, mask line, review | Blocked at PR, or treat as leaked: rotate the PAT, delete and re-register the runner | `tests/public.sh`, `tests/runner-api.sh` |
| Concurrency | Two `vm-setup` runs | CI concurrency group; `flock` | Second waits, or exits 75 | `tests/vm-runner.sh` |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **The PAT or the registration token leaked: into a public log, a process list, `docker inspect`, or the VM's disk.** Prevented by the stdin-only curl config, masking before first use, no API bodies printed, a static remote wrapper with the token read from stdin and `unset` after use, stdin-fed registration container, `tests/runner-api.sh` and `tests/vm-runner.sh` checking argv and environment of every stub call, and `tests/public.sh`. A leak means: rotate the PAT, delete the runner in GitHub, re-register.
2. **A job escaped to the VM or the GCP identity.** Prevented by a non-root uid, dropped capabilities, `no-new-privileges`, stripped setuid bits, no socket, only named volumes, the `DOCKER-USER` reject rule, the fail-closed entrypoint and the isolation check on every run (it fails the run, not just logs). Residual: host SSH on the bridge gateway needs a credential (R5).
3. **The VM ran out of memory or disk and CI deployment died with it.** Prevented by the 640 MiB limit, swap allowance, pids limit, log caps, the start hook's disk guard, image pruning, journal vacuum, a host reserve of 250 MiB. The numbers are unverified until S9; the ceilings are conservative and the live check Q4 measures them.
4. **The runner silently stopped taking jobs.** Causes: older than 63 days without a bump, offline over 14 days and deleted, registration lost, boot hook missing so the entrypoint refuses to start. Prevented by the `online` poll in CI (the job fails when it is not online), the token fetch that re-registers when it is not, the runbooks, and R2's reminder. The 63-day case is the one the plan does not automate (open question 1).
5. **The first live run failed on a COS assumption.** `swapon` on a file, the `DOCKER-USER` chain, `iptables` presence, a missing `flock`, the Docker client config home, an image library missing for .NET. Prevented by the unverified items U1 to U13 with a one-command check each before S8, the build smoke test that runs the runner binary, and degrade rules (swap) versus fail rules (metadata).

## Invariants (qa turns these into property tests)

- I1. For any workflow file, every job outside `runner-image.yml` runs in the one dilu-runner digest; in `runner-image.yml` only jobs named `build` and `publish` may lack a container.
- I2. For any workflow file, `secrets.X` implies `X` is `BWS_ACCESS_TOKEN`; `github.token` appears at most once, on a `password:` line of the publish job; no `id-token`, no `vars.`, no `pull_request_target`.
- I3. For any run of `runner.sh` with any token and repository values, the token never appears in any argument vector of a stub call, in any stub call's environment, on fd 3, or in the log file; the repository value never appears on fd 3.
- I4. For any token that does not match the allowed class, and any repository value that does not match `owner/name`, `runner.sh` exits 2 and makes no stub call after `docker version`.
- I5. For any state in which every stub reports "present and matching", a run prints `unchanged` for every changing step and makes no `docker run`, `docker rm`, `docker stop`, `docker pull`, `docker volume create`, `iptables -I`, `swapon`, `mkswap`, `dd` or `journalctl --vacuum` call.
- I6. Running `runner.sh` twice yields the same state as running it once.
- I7. For any proper prefix of `runner.sh` that cuts inside `main`, bash reports a syntax error and runs no statement.
- I8. For any `docker run` argv built by `runner.sh`, it contains `--memory`, `--memory-swap`, `--cpus`, `--pids-limit`, `--restart unless-stopped`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--log-driver local` with both log options, exactly two `-v` options naming the two volumes, and none of `--privileged`, `--net host`/`--network host`, `--pid host`, `--ipc host`, `--device`, `--cap-add`, `docker.sock`, `/mnt/stateful_partition`.
- I9. For any image reference in a tracked file under `scripts/`, it has the form `ghcr.io/sudtanj/gh-runner@sha256:` followed by 64 lowercase hex characters, and no tag form appears.
- I10. For any HTTP status the helper's stub returns, the exit code is the one in the table, and stdout holds at most the token line.
- I11. For any `online` poll whose stub never reports online, the helper exits 24 after at most the configured number of polls and sleeps through `read -t`, never an external command.
- I12. For any Dockerfile, the final `USER` is numeric and not 0, the base reference has `@sha256:`, and the tarball `ADD` carries `--checksum=sha256:`.
- I13. For any hook script, no `rm` operand is built from an unset-able variable; every `rm` target begins with a fixed absolute path.
- I14. For any tracked file, no line matches a token shape or a private IP (existing `tests/public.sh` rule, still green).
- I15. For any two `runner.sh` executions, even when GitHub cancelled the first CI job, their running times do not overlap: the second exits 75.

## feiyi-edge-cases checklist

- **Inputs**: Handled. Empty, space, newline, quote, `..`, 101-character and non-ASCII repository values exit 2 before use (AC-006, I4). Empty token is a valid input (no registration). Token with newline or space fails the class check. Duplicate runner name: `--replace`. Unicode in the PAT: not a valid token form, the API answers 401 and the helper exits 20. Truncated or malformed API JSON: exit 23. Repository value in curl URL is validated before use (no path injection). Maximum script size stays under 64 KB (AC-004).
- **State**: Handled. First run on a bare VM, a second run, a run after a partial first run (image pulled, no volumes; volumes, no registration; registered, no container), a run after a reboot with and without the boot hook, a run after the runner was deleted in GitHub, and an upgrade run with a new digest are all defined by the steps table (state check first). Crash midway: each step checks state, so re-running finishes the rest. State from an older version: the `io.gh-runner.rev` label and the image digest tell the script when to replace the container; volumes survive replacement.
- **Time and concurrency**: Handled. CI concurrency group plus `flock`; replacement waits for an idle worker (240 s cap); `timeout` on every Docker call, 600 s on the session, 15-minute build jobs; the registration token lives one hour and is used within seconds; clock changes do not matter to a one-hour token used immediately; a poll with a 120 s cap ends the job; a push event delivered twice runs twice and the second is all `unchanged`.
- **Resources**: Handled. Memory limit with swap allowance and a host reserve, CPU and pids caps, log caps (30 MB), disk guard in the job-start hook, image pruning, journal vacuum, swap on a 30 GB disk. Everything that grows is bounded: logs (driver caps), the work volume (hooks), images (prune), the journal (vacuum), the swap file (fixed size). The 1 GB limit also applies to the VM scripts (they do not buffer large data) and to the planning machine (nothing here builds). The runner's own diagnostic files: output goes to the container log, so `_diag` stays small. Free-tier egress above 1 GB a month is a cost the plan does not cap (R4).
- **Permissions and trust boundaries**: Handled and the main risk. PAT: repository-scoped, Administration write, only in Bitwarden and the `vm-setup` step on `main`; the token is one hour and repository-scoped; the container user is non-root without capabilities; the runner's own credentials are readable by a job (R1); the VM's cloud identity is blocked from jobs (D6). Which values come from the client and are trusted by mistake: the repository value and the token come from Bitwarden and the API; both are validated by class before use. The image digest is pinned by the script, not read from the environment.
- **UI**: N/A. There is no screen; the job log is the only surface. Its states are queued, running, passed, failed, skipped and cancelled, as in 001. The runner's online status shows in GitHub's runner settings.

## Assessments from the lead

The lead did not hand over a devops infrastructure assessment or a security assessment with this brief. The engineering manager's notes stand in until they arrive. If either assessment contradicts them, the plan is amended and any required change is folded into the steps above.

**Infrastructure (EM notes).** No new GCP resources: no firewall rule, service account, IAM binding or API. Two metadata items on the VM: an optional `startup-script` (owner step). GitHub side: one fine-grained PAT, one public ghcr package, one workflow. Bitwarden: two new secrets and read access for the existing CI machine account. Cost: none expected within the free tier; egress above 1 GB a month and disk beyond 30 GB are the exposures (R4). Capacity: 640 MiB for the container on a VM of about 970 MiB usable leaves about 330 MiB for the host; the plan's floor is 250 MiB. The e2-micro's sustained CPU share is low (D7), so builds in jobs will be slow. COS auto-update reboots, if enabled, are survived by the restart policy and the boot hook (U5). The VM's IAP SSH path from feature 001 is the only way in; this feature opens no port.

**Security (EM notes).** Threats and controls are in research D10. Top items: (1) PAT exposure, handled by never putting it on the VM and masking every derived value; the PAT's Administration permission is broad within its one repository (settings, branches, hooks), so the owner keeps its lifetime short and its repository single. (2) A hostile job: non-root, no capabilities, no socket, metadata blocked, limits. (3) Runner impersonation after a job reads `.credentials`: bounded to one private repository, revoked by deleting the runner. (4) Supply chain: runner tarball checksum-pinned, base image digest-pinned, actions pinned by SHA, image pinned by digest in the script; the Debian packages are not version-pinned (apt resolves from the pinned base's snapshot at build time, unverified) and the image has no scan in v1 (R6). (5) GitHub's guidance against self-hosted runners on public repositories is recorded as a Non-Goal; the owner must keep the runner repository private. If it ever becomes public, remove the runner first.

## Rollout and rollback

**Rollout.** PR1 (S1 to S4) merges and publishes the first image. The owner does S6, then S7 records the digest. PR2 (S5, S8) merges; its first `vm-setup` run registers the runner and the online poll proves it. The boot hook is attached after PR2 merges. A failing run before the first registration changes nothing on the runner side.

**Rollback.**
- Stop using the runner: delete it in GitHub (runbook Q8) and run `docker rm -f gh-runner` on the VM (an IAP SSH session). Optional: `docker volume rm gh-runner-state gh-runner-work`, `swapoff` and delete the swap file, remove the `startup-script` key, delete the `DOCKER-USER` rule (`iptables -D`).
- Revert PR2: `ci.yml` runs the first session only; the VM keeps the container until removed as above (no step removes it).
- Revert the image: bump the digest back to the previous one; the script replaces the container and prunes.
- Remove the secrets: delete `GH_RUNNER_PAT` and `GH_RUNNER_REPO` from Bitwarden and revoke the PAT in GitHub.
- The constitution amendment stays unless the owner reverts S1.

## Unverified items that block implementation

U1, U2 and U6 block S5 and S8: run the one-line checks in the quickstart (Q-pre) before writing the script and the CI step. U10 and U13 block the Dockerfile (S2) only at build time, and the CI smoke test catches them. U9 blocks S3 until the first build. The rest are measured in S9.

## Open risks

- **R1 Runner credentials readable by a job.** A hostile job can impersonate the runner for the one repository until the owner deletes it. Accepted; consequence of the non-ephemeral mode.
- **R2 Runner version drift.** 63 days; no automation (open question 1).
- **R3 COS assumptions.** Swap on a file, `DOCKER-USER`, boot order. Degrade or fail closed; U1, U2, U5.
- **R4 Egress cost.** Jobs that upload more than 1 GB a month cost money. No cap.
- **R5 Host SSH reachable from containers.** Needs a credential no job has. Revisit if OS Login ever grants one to a service identity a job can use.
- **R6 No image scan, unpinned Debian package versions.** Accept for v1; the first scan finding turns it into a step.
- **R7 The private curl path.** An internal path of dilu-runner; a change in that image breaks the helper. `tests/` cannot see it. The `vm-setup` job fails loudly at the token call (U6). Open question 3 is the fix.
- **R8 Duplicate test structure.** About 400 lines copied from `tests/vm-setup.sh`; drift risk between the two. Refactor when a third script arrives.
- **R9 A fine-grained PAT with Administration write is powerful inside its repository.** Single repository, short life, Bitwarden only.
