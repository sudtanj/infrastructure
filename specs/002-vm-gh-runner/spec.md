# Feature Specification: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Feature Branch**: `002-vm-gh-runner`

**Created**: 2026-12-27

**Status**: Draft (planning only: no Dockerfile, no script, no workflow is written by this work)

**Input**: User description: "A bash script under scripts/ that sets up a minimal, resource-optimised GitHub Actions self-hosted runner on the owner's free-tier GCP VM, running inside a custom optimised Docker image." The VM is an e2-micro (2 shared vCPU, 1 GB RAM, about 30 GB standard disk) running Container-Optimized OS (COS). The image is built and published from this repository.

## Who and why

The owner has one private repository whose workflows should run on the owner's own machine, not on GitHub-hosted minutes. The free-tier VM from feature 001 is the machine. It is tiny, so the runner must idle small, cap what a job can take, and clean up after itself. The VM runs COS, which has a read-only root, no package manager and a `/etc` that resets on reboot, so the runner runs as a Docker container from a purpose-built image.

The owner wants this converged by the same CI job that already converges the VM (`vm-setup`, feature 001), with no manual login. The VM must not gain a way in from the internet, no credential may land on its disk, and a job that turns hostile must not be able to reach the VM's cloud identity or the Docker daemon.

This document covers what the owner gets and how it is judged. The base image, runner mode, registration flow and limits are chosen in [plan.md](./plan.md) and [research.md](./research.md). The owner named Docker, COS, a custom image on ghcr.io, a Bitwarden-held PAT and one private repository, so they appear here as fixed constraints.

## Clarifications

### Session 2026-12-27

The owner was not available; the planner answered from the owner's fixed decisions and the sources in [research.md](./research.md). Questions that stay open are under "Open questions for the owner".

- Q: Should the runner be ephemeral (one job, then re-register) or long-running? → A: Long-running and non-ephemeral. An ephemeral runner needs a fresh registration per job, which needs the PAT or a new one-use config on the VM after every job; the owner ruled the PAT off the VM. The cost (state shared between jobs, runner credentials on the VM) is handled by the work-directory cleanup hooks and the threat model (research D3).
- Q: Which mechanism stops a job reaching the cloud metadata server? → A: A host firewall rule in the `DOCKER-USER` chain that rejects container traffic to `169.254.169.254` on ports 80 and 443, re-applied by the script and by the boot hook, plus an entrypoint that refuses to start when the server answers. A blackhole route inside the container was rejected: on GCE the metadata address is also the DNS server, so the route would break name resolution (research D6).
- Q: When does CI request a registration token? → A: Only when GitHub's runner list shows no `online` runner with the configured name. Otherwise CI passes an empty token line and the VM keeps its stored registration (FR-006, AC-013).
- Q: Does the runner setup go into `scripts/vm/setup.sh` or a new file? → A: A new `scripts/vm/runner.sh`, streamed in a second SSH session of the same CI step. The VM holds no repository files, so one script cannot call the other; separate sessions keep the registration token out of `setup.sh`, give each script its own lock, log and test, and let the owner re-run the runner part alone (research D8).
- Q: Which base for the image, the official `ghcr.io/actions/actions-runner` or the runner tarball on a slim base? → A: The runner tarball, checksum-pinned, on a digest-pinned `debian:bookworm-slim`. The official image adds `sudo`, the Docker CLI, buildx, `jq`, `unzip` and a PPA git, none of which a socket-less runner uses. Alpine is out: the runner ships no musl build (research D1).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - The runner takes jobs (Priority: P1)

After a merge to `main` the `vm-setup` job runs the runner script on the VM. The script checks Docker, pulls the pinned runner image, registers one runner to the owner's private repository and starts it. A workflow in that repository with `runs-on: [self-hosted, ...]` then runs on the VM and passes.

**Why this priority**: This is the feature. Nothing else has value without a runner that picks up a job.

**Independent Test**: With the Bitwarden values in place, merge to `main`. The runner shows `online` in the runner repository's settings, and a one-line test workflow in that repository (`echo ok`) runs on it and passes.

**Acceptance Scenarios**:

1. **Given** a fresh VM with Docker and no runner, **When** the script runs with a registration token, **Then** the image is pulled by digest, one runner registers, one container runs, and GitHub lists the runner as `online`.
2. **Given** the script runs on a VM where Docker is missing or not answering, **When** it starts, **Then** it stops before changing anything and names Docker as the cause.
3. **Given** a job is queued for the runner's labels, **When** the runner is idle, **Then** it starts the job within the time GitHub takes to dispatch it and reports the result.

---

### User Story 2 - Re-run, reboot and recover safely (Priority: P1)

The owner re-runs the job, the VM reboots, or the runner disappears from GitHub. Each run converges to the same state, and a second run on a healthy VM changes nothing.

**Why this priority**: 001 made the VM script idempotent for a reason. A runner that needs hand repair after a reboot defeats the point.

**Independent Test**: Run the job twice: the second run prints `unchanged` for every step. Reboot the VM: the runner container is back without a CI run, or (swap and metadata rule) the next run restores them. Delete the runner in GitHub's settings: the next run registers a new one.

**Acceptance Scenarios**:

1. **Given** the runner is online and the image digest is the pinned one, **When** the script runs again, **Then** every step reports `unchanged`, no container restarts and no token is used.
2. **Given** the VM rebooted, **When** Docker starts, **Then** the runner container starts by itself and keeps its registration.
3. **Given** GitHub removed the runner (offline over 14 days, or deleted by hand), **When** the next CI run finds it missing, **Then** the script registers it again.
4. **Given** the script changed the pinned image digest, **When** it runs, **Then** the new image is pulled, the container is replaced and the old image is removed.

---

### User Story 3 - It fits on an e2-micro (Priority: P1)

The runner and its host stay inside 1 GB of RAM and 30 GB of disk through many jobs, without the owner cleaning anything.

**Why this priority**: An out-of-memory kill or a full disk takes down the VM that CI also uses for deployment.

**Independent Test**: After the first start, read the container's memory use and the host's free memory and disk. After a job that writes 1 GB to its workspace, the workspace is empty again and free disk is back to within 100 MB of before.

**Acceptance Scenarios**:

1. **Given** the runner is idle, **When** memory is read, **Then** the container uses no more than the idle budget in the plan, and the host keeps the free memory the plan reserves.
2. **Given** a job uses more memory than the container limit, **When** the limit is hit, **Then** the job is killed, the VM and the runner process survive and the container restarts.
3. **Given** many jobs ran, **When** disk use is read, **Then** logs, the work directory and old images stay under their caps.
4. **Given** the image, **When** its size is read, **Then** it is within the size budget in the plan, enforced in CI.

---

### User Story 4 - A hostile job stays in its box (Priority: P1)

A job in the runner repository runs attacker-chosen commands (a poisoned dependency, a compromised action, a stolen owner login). It must not become root on the VM, reach the Docker daemon, read the VM's cloud credentials or leave a foothold that outlives the job's work directory.

**Why this priority**: The repository is private, but the VM also deploys. A runner is code execution by design.

**Independent Test**: From inside a running job (or `docker exec` as the job user), the Docker socket is absent, the user is not root, the cloud metadata server refuses the connection, and a file written outside the work directory is gone after the next job.

**Acceptance Scenarios**:

1. **Given** a job runs, **When** it lists its mounts, **Then** it sees no Docker socket and no host path except its work volume.
2. **Given** a job runs, **When** it connects to the cloud metadata server, **Then** the connection is refused.
3. **Given** a job ran as the container user, **When** it tries `sudo` or a setuid binary, **Then** it gets no privilege.
4. **Given** one job leaves files in its workspace, **When** the next job starts, **Then** the workspace is empty.

---

### User Story 5 - No credential reaches the VM's disk or a public log (Priority: P1)

The registration needs a GitHub credential. The long-lived PAT stays in Bitwarden and in CI memory. Only a short-lived registration token reaches the VM, over the SSH stream, and it is never printed, never in a command line and never stored.

**Why this priority**: The repository and its logs are public (constitution VI).

**Independent Test**: Read one full job log and the VM script's log: neither contains the PAT or the token. List the VM's disk for either value after a run.

**Acceptance Scenarios**:

1. **Given** a run that registers the runner, **When** the job log is read, **Then** it shows no PAT, no registration token and no runner repository name.
2. **Given** the run ended, **When** the VM is searched, **Then** neither value is on disk, in the process list, in `docker inspect` output or in the container's environment.
3. **Given** the runner is already online, **When** CI runs, **Then** no registration token is requested.

---

### User Story 6 - The image is built and published from this repository (Priority: P2)

A change to the image's files builds it in CI, tests it, and on `main` publishes it to ghcr.io under a public package, so the VM pulls it with no credential. The script pins the image by digest.

**Why this priority**: The script cannot run without an image, but the first runner works with a hand-built one if CI publishing slips.

**Independent Test**: Open a pull request that edits the Dockerfile: CI builds and tests the image and publishes nothing. Merge it: CI publishes one image and prints its digest.

**Acceptance Scenarios**:

1. **Given** a pull request touches the image files, **When** CI runs, **Then** the image builds, its smoke test passes and nothing is pushed.
2. **Given** the change merged to `main`, **When** CI runs, **Then** the image is pushed with the repository's own `GITHUB_TOKEN`, no other secret, and the digest is in the job summary.
3. **Given** the owner bumps the digest in the script, **When** `tests/` run, **Then** a check fails if the digest is not a 64-hex `sha256` of the expected package.

---

### User Story 7 - Set up, rotate and tear down without guesswork (Priority: P2)

The owner can set the three Bitwarden values, make the package public, install the boot hook, rotate the PAT, replace a stale runner and remove the runner, each from a short runbook.

**Why this priority**: Owner-only steps that live only in someone's head are the ones that fail in a year.

**Independent Test**: Follow [quickstart.md](./quickstart.md) from a clean state on a scratch VM. Each check in it passes or names the owner step that is missing.

**Acceptance Scenarios**:

1. **Given** the quickstart, **When** the owner follows it once, **Then** the runner is online and each live check passes.
2. **Given** the PAT expired, **When** CI runs, **Then** the job fails with a message that names the PAT and not the VM, and a runner already online keeps working.

---

### Edge Cases

- Docker is installed but its daemon is still starting after a boot: the script waits a bounded time, then fails naming Docker.
- The ghcr package is still private: the pull fails with "unauthorized"; the message tells the owner to make the package public.
- The registration token expired (older than one hour) or is malformed: registration fails with GitHub's status, no retry loop, the previous state stays.
- Two runs overlap: the second exits busy (same lock rule as 001).
- The stream drops mid-script: nothing runs from a cut copy (same wrapper rule as 001).
- The runner version is older than GitHub accepts: the runner stops taking jobs; the plan names the 63-day update rule and where the reminder lives.
- The swap file cannot be created or the kernel refuses `swapon`: the script reports `swap skipped` with the reason and continues; it never fails the run for swap alone.
- The boot hook is not installed and the VM rebooted: the runner container refuses to start until the metadata block is back (fail closed), so jobs wait instead of running exposed.
- Disk is nearly full: the job-start hook cleans caches, then fails the job with a clear message instead of filling the disk.
- A job forks a process that outlives it: the next job-completed hook and the container limits bound it; a stuck container is restarted by the restart policy.
- The runner repository name is wrong or the PAT lacks access: the token call fails with a distinct message; nothing is changed on the VM.
- GitHub is unreachable from the VM: the container restarts with backoff; the script reports not-online and does not loop forever.
- The `main` push that changes the digest lands while a job is running on the runner: the replacement waits for the job to finish (or is skipped as busy) and does not kill it.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: A bash script under `scripts/vm/` MUST set up the runner on the VM. It MUST first check that Docker is present and answering, and stop with a clear message when it is not, before any change.
- **FR-002**: The script MUST run one runner, registered to the one private repository named by a Bitwarden value (`GH_RUNNER_REPO`, `owner/name` form). The repository name MUST NOT appear in any tracked file or public log.
- **FR-003**: The script MUST pull the runner image by digest from ghcr.io and run it as a Docker container. The digest MUST be pinned in the script; a tag MUST NOT be accepted.
- **FR-004**: The script MUST be idempotent in the style of 001: each step checks state first and prints `changed` or `unchanged`, a second run on a converged VM changes nothing, only comments, `main()` and the final call sit at the top level, and a stream cut short runs nothing.
- **FR-005**: The runner MUST survive a VM reboot with no CI run, using what COS keeps across reboots. The plan MUST say which per-boot state (swap, metadata block) needs a boot hook and what happens when the hook is missing.
- **FR-006**: The PAT (`GH_RUNNER_PAT`) MUST stay in Bitwarden and CI memory. CI MUST use it to ask GitHub whether the runner is online and, only when it is not, to request a registration token. Only the token, never the PAT, MUST be sent to the VM.
- **FR-007**: The registration token MUST reach the VM over the SSH stream, never as a command-line argument, and MUST NOT be written to disk, printed, put in a container's environment as seen by `docker inspect`, or kept after registration.
- **FR-008**: Every value derived from a secret (the registration token) MUST be masked in the CI log before first use (constitution III). The run MUST print only HTTP status and fixed text on a failed API call, never a response body.
- **FR-009**: The image MUST be a custom image built from a Dockerfile in this repository, linux/amd64, with only what the runner needs, a non-root user and the runner's self-update disabled. Its size and idle memory MUST fit the budgets in the plan.
- **FR-010**: CI MUST build and smoke-test the image on pull requests that touch it, and on `main` publish it to a public ghcr.io package using only `GITHUB_TOKEN` with `packages: write`. No new CI secret is allowed.
- **FR-011**: The runner MUST run in a mode that keeps the PAT off the VM (see research D3), with a documented trade-off against ephemeral mode.
- **FR-012**: The container MUST have a memory limit, a CPU limit, a process limit, a restart policy and a bounded log, so a runaway job cannot take the VM.
- **FR-013**: The VM MUST have a swap file on the stateful partition, activated by the script and re-activated on boot, and the script MUST degrade to `swap skipped` rather than fail when the kernel refuses.
- **FR-014**: The work directory MUST be cleaned between jobs, and the volume MUST have a disk-use guard. Old runner images MUST be removed after an update.
- **FR-015**: A job MUST NOT get the Docker socket, any host mount other than the work volume, extra capabilities, or privileged mode. The container user MUST be non-root with no way to gain root.
- **FR-016**: A job MUST NOT reach the GCP metadata server. The plan MUST name the mechanism, how it survives reboot and what happens in the window before it is applied.
- **FR-017**: The script MUST NOT call a tool the COS image lacks. It MUST use only bash builtins plus `docker`, `iptables`, `swapon` and the coreutils COS ships (the VM, unlike the CI image, has them), and MUST say which in the plan.
- **FR-018**: Tests for the script and the workflow MUST run in the dilu-runner CI image with bash builtins and stubs only, in the style of `tests/bootstrap.sh`.
- **FR-019**: The change MUST update the constitution, `tests/repo.sh`, the README and the `vm-setup` job where they contradict it (publish job without dilu-runner, `GITHUB_TOKEN`, the second SSH session).
- **FR-020**: The runbooks MUST cover first setup, PAT rotation, forced re-registration, runner removal and image update, each needing no repository change except the digest bump.
- **FR-021**: The `vm-setup` job MUST fail, with a message that names the cause, when the PAT is invalid or lacks access, when the runner repository is not found, when registration fails, and when the runner does not become `online` within a fixed time.
- **FR-022**: No real project ID, VM name, zone, email, repository name or secret MUST appear in any tracked file or commit; docs use placeholders (constitution VI).

### Key Entities

- **VM**: the one e2-micro COS instance from 001.
- **Runner image**: `ghcr.io/sudtanj/gh-runner`, built from `images/gh-runner/`, pinned by digest in the script.
- **Runner container**: one container named `gh-runner` on the VM, restarted by Docker.
- **Runner state volume**: a Docker volume holding the runner's registration files, so a restart keeps the registration.
- **Work volume**: a Docker volume mounted as the runner's work directory, cleaned between jobs.
- **Bitwarden secrets**: `GH_RUNNER_PAT` and `GH_RUNNER_REPO`, added to the `DILU_KEYS` list of `vm-setup`.
- **Registration token**: a one-hour GitHub token, requested by CI, passed to the VM, used once.
- **Boot hook**: a short script in the repository that the owner points the VM's `startup-script` metadata at once; it re-applies swap and the metadata block on each boot.

## Acceptance Criteria

Each row maps to a test in the implementation. "Static" tests are bash scripts in `tests/` run in dilu-runner. "Live" checks run against the real VM and GitHub and are performed by the `vm-setup` job or by the owner from [quickstart.md](./quickstart.md).

| ID | Criterion | Test |
|----|-----------|------|
| AC-001 | The script checks `docker` is on the path and answers before any other step, and exits non-zero with `vm-runner: docker` text when it does not | `tests/vm-runner.sh`: run against a stub `docker`; text check on step order |
| AC-002 | The image reference in the script is `ghcr.io/sudtanj/gh-runner@sha256:<64 hex>` and no other form (no tag, no `latest`) appears | `tests/vm-runner.sh`: text check with mutation fixtures |
| AC-003 | Every step prints `changed` or `unchanged`; with every stub answering "present", a run prints `unchanged` for each step and issues no `docker run`, `rm`, `pull` or `volume create` | `tests/vm-runner.sh`: behaviour test on a stub |
| AC-004 | The script file is `main() { ... }` plus a last line `main "$@"`, under 64 KB, with `set -euo pipefail`, no `set -x`, no `env` or `printenv`, and a lock that exits 75 when busy; any cut copy is a syntax error | `tests/vm-runner.sh`: structure check, parse of truncated copies |
| AC-005 | The token is read from stdin by `read`, never from `$1` or a command line, never echoed, never written to a file, never passed with `docker run -e KEY=value` or in an argv; it is validated against a character class before use | `tests/vm-runner.sh`: text checks and a stub `docker` that records its argv and stdin |
| AC-006 | The repository value is validated as `owner/name` before use; anything else exits with a message and changes nothing | `tests/vm-runner.sh`: behaviour test with bad values (empty, space, newline, `..`, quote, too long) |
| AC-007 | The container is started with a memory limit, memory-swap limit, CPU limit, pids limit, `--restart unless-stopped`, a `local` log driver with size and file caps, `--cap-drop ALL`, `--security-opt no-new-privileges`, and without `--privileged`, `--net host`, `--pid host`, the Docker socket or any `-v` other than the two named volumes | `tests/vm-runner.sh`: argv recorded by the stub `docker`, plus mutation fixtures |
| AC-008 | The script creates and enables a swap file on the stateful partition with mode 600 and `swapon`, and reports `swap skipped` without failing when `swapon` fails | `tests/vm-runner.sh`: stubbed `swapon` failing; text check |
| AC-009 | The metadata block is an iptables rule in `DOCKER-USER`, added only when `-C` says it is missing, and the same rule is in the boot hook | `tests/vm-runner.sh` (covers `scripts/vm/boot.sh` too): stub `iptables` records calls |
| AC-010 | The container's entrypoint refuses to start when the metadata server answers on port 80 | `tests/image.sh`: text check that the guard runs before `exec`; live check Q5 in the quickstart (the CI smoke test cannot run it, because a hosted runner can itself reach a metadata address) |
| AC-011 | In `ci.yml`, the `vm-setup` job still has exactly two steps, runs both sessions in the one `dilu-env` step, adds only `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to `DILU_KEYS`, has no new `secrets.` reference, and masks the token with `::add-mask::` before any use | `tests/repo.sh`, `tests/vm-setup.sh`: text checks and fixtures |
| AC-012 | The token and PAT never appear in a `run:` line, in `GITHUB_ENV`, in an artifact or in a printed API response; the API call passes the PAT through a stdin curl config, not an argument | `tests/repo.sh`: text checks |
| AC-013 | CI sends a registration-token request only when the list call shows no runner with the configured name in `online` state | `tests/runner-token.sh`: behaviour test against a stub curl |
| AC-014 | The image workflow builds on pull requests touching `images/gh-runner/**` with no push and no `packages: write`, and on `main` pushes with only `GITHUB_TOKEN`; every action is pinned by SHA | `tests/repo.sh` (extended for the publish job), `tests/image.sh` |
| AC-015 | The Dockerfile pins the base image by digest and the runner tarball by `sha256`, installs with `--no-install-recommends`, sets `USER` to a non-root uid, sets the invariant-globalization and diagnostics-off variables, and does not install `sudo` or the Docker CLI | `tests/image.sh`: text checks |
| AC-016 | The built image is within the size budget in the plan and its smoke test passes (runner binary runs, user is not root, no `sudo`) | CI: image workflow step; not in `tests/` (needs Docker) |
| AC-017 | `tests/public.sh` still passes: no repository name, token, PAT or private IP in a tracked file | `tests/public.sh` (already rejects the `ghp_`, `github_pat_` and `ghs_` token forms; no extension needed) |
| AC-018 | A second CI run on a converged VM prints `unchanged` for every step, requests no registration token and the runner stays `online` | Live: two dispatches (quickstart Q2) |
| AC-019 | After a job that writes data, the work volume is empty at the next job start and free disk returns to within 100 MB | Live: quickstart Q4 |
| AC-020 | From a job, the Docker socket is absent, the user is not root, and a connection to the metadata server is refused | Live: quickstart Q5, run as a test workflow in the runner repository |
| AC-021 | After a reboot, the container is running and the runner is `online` without a CI run | Live: quickstart Q3 |
| AC-022 | Rotation, forced re-registration and removal runbooks work as written | Live: quickstart Q6 to Q8 |

The grep-style checks prove that a file says something. The behaviour is proven by the live checks.

### Gaps against Principle V

AC-010 (live half), AC-016, AC-018 to AC-022 need Docker, a real VM or real GitHub and cannot run inside dilu-runner on a pull request. The plan covers each with a CI step on the image workflow, a check the `vm-setup` job performs on `main`, or an owner command in the quickstart.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: From the merge of the script to a runner showing `online`, no more than 10 minutes pass on a VM that has never pulled the image.
- **SC-002**: Ten consecutive CI runs on a converged VM print `unchanged` for every step and request zero registration tokens.
- **SC-003**: The idle runner container uses no more than the idle memory budget in the plan, and the host keeps at least 250 MB of memory available for itself with the runner idle.
- **SC-004**: The image is within the compressed and unpacked size budgets in the plan.
- **SC-005**: After 50 jobs, the work volume plus logs plus old images use less than the disk budget in the plan (5 GiB).
- **SC-006**: Zero GitHub credentials exist on the VM's disk; the PAT lives only in Bitwarden.
- **SC-007**: In every attempt the live check makes (Q5), a job cannot reach the metadata server, the Docker daemon or a root shell.
- **SC-008**: A pull request that edits the image publishes nothing; a merge publishes exactly one digest.

## Non-Goals

- Autoscaling, several runners, ephemeral-per-job runners, or an organisation or enterprise runner group. One runner, one repository.
- Docker-in-Docker, a Docker socket for jobs, Kubernetes, or the runner container hooks. Jobs are plain shell steps (and JavaScript actions the runner runs itself).
- Container jobs (`container:` in a workflow) and service containers: they need the Docker socket.
- Running the runner for a public repository. A public repository can take pull requests from anyone, which makes this runner unsafe (GitHub's guidance).
- Installing a toolchain (Node, Python, Go, compilers) in the image beyond what the runner ships. A job that needs one uses an action that fetches it into the work directory, or this spec is extended.
- Managing the VM's GCP IAM, firewall or the service account (feature 001 owns them), and Cloud NAT.
- GitHub Apps, organisation runners and webhooks.
- Log shipping from the runner to Grafana or Cloud Logging. The container log is bounded and local.
- Automatic image or runner-version updates. The owner bumps the digest in a pull request.

## Owner Decisions

Fixed by the owner (recorded here, not reopened):

1. One runner, registered to one private repository on a personal GitHub account (no organisation). The repository is a Bitwarden value (`GH_RUNNER_REPO`), never hardcoded.
2. The runner runs in Docker on the VM. The VM runs COS (read-only root, no package manager, Docker preinstalled, writable state under `/mnt/stateful_partition` and `/var`, `/etc` resets on reboot).
3. The bash script first checks that Docker is present and working, then pulls and runs the runner image.
4. A custom, optimised image is built from a Dockerfile in this repository, published to `ghcr.io/sudtanj/<name>` by a GitHub Actions workflow in this repository with `GITHUB_TOKEN` and `packages: write`, as a public package, pinned by digest in the script. Jobs get no Docker socket.
5. Registration uses a fine-grained PAT limited to the runner repository with Administration write, stored in Bitwarden (`GH_RUNNER_PAT`). The PAT is never logged and never written to disk on the VM.
6. Resource use is assessed with numbers where known and `unverified` where not (RAM, swap, log limits, restart policy, CPU and memory limits, work-directory cleanup, journald).
7. A malicious job is in the threat model. The script is idempotent and re-runnable like `scripts/vm/setup.sh`.

Chosen in the plan (the owner reviews; each has a default):

8. **Runner mode.** Long-running, non-ephemeral, registered once with a short-lived token, with `--disableupdate`. Reason: an ephemeral runner needs a new registration per job, which needs the PAT on the VM. Plan D3.
9. **Script layout.** A new `scripts/vm/runner.sh`, streamed in a second SSH session of the same CI step. Plan D8.
10. **Constitution amendment (MINOR, 1.3.0).** Allow one job outside dilu-runner (the image publish job, which needs a Docker daemon) and state that the automatic `GITHUB_TOKEN` is not a stored CI secret. Default: approve. Without it the image cannot be built in CI.

## Open questions for the owner

These are the only items the plan could not settle from the sources. Each has a default the plan assumes.

1. **Runner version freshness.** With `--disableupdate`, GitHub requires an update within 63 days of a new release (docs, 2026-12-27). Default: no automation; the owner bumps `RUNNER_VERSION` and its checksum in the Dockerfile, with a calendar reminder at 45 days. Alternative: a weekly workflow that fails when the pinned version is older than the latest release (costs one more job outside the table of rules).
2. **Boot hook via `startup-script` metadata.** Swap and the metadata block do not survive a reboot on COS unless something re-applies them. Default: the owner sets the VM's `startup-script` metadata key to `scripts/vm/boot.sh` once (quickstart step). If the VM already has a startup script, the owner merges the two. Without it, a reboot leaves the runner stopped (fail closed) until the next CI run.
3. **Where CI gets `curl`.** dilu-runner has no `curl` on `PATH`, only its private `/usr/local/libexec/dilu/curl`. Default: the CI step calls that path directly. Alternative: add a `dilu-gh-runner-token` helper to the dilu repository and bump the digest. Default is cheaper; the alternative is cleaner.
4. **ghcr package visibility.** A new ghcr package is private until its owner changes it. Default: the owner sets it public once in the package settings after the first publish (quickstart step), because no API exists for a personal account's package visibility (unverified).
5. **Memory split.** Default: container limit 640 MiB, swap allowance 512 MiB on top, 1 GiB swap file, host reserve 250 MiB or more. The owner may trade job headroom for host headroom.
6. **PAT lifetime.** Default: one year, the longest a fine-grained PAT lasts on a personal account (unverified). The owner may choose shorter.

## Assumptions

- The VM is the one from 001 (e2-micro, COS, reachable through IAP SSH, `vm-setup` working), and `scripts/vm/setup.sh` runs as root with `flock`, coreutils and `docker` available. COS ships coreutils, `iptables` and `swapon` (unverified; the quickstart has a one-line check).
- The VM can reach `ghcr.io`, `github.com`, `api.github.com` and the GitHub Actions endpoints outbound.
- The runner repository exists, is private and has Actions enabled. The owner created the PAT with only that repository and only the Administration permission.
- The image targets linux/amd64 only: e2-micro is x86-64.
- Jobs in the runner repository use shell steps and JavaScript actions, and the owner accepts that Docker-based actions and `container:` jobs do not work on this runner.
- The free tier covers one e2-micro, 30 GB of standard disk and 1 GB of North America egress a month (Google Cloud free tier page, checked 2026-12-27). Jobs that upload more than that cost money; the spec does not cap egress.
- GitHub keeps a private-repository self-hosted runner free of Actions minutes (GitHub docs; verify on the billing page).
