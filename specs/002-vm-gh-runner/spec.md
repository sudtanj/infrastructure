# Feature Specification: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Feature Branch**: `002-vm-gh-runner`

**Created**: 2026-12-27

**Status**: Draft, revised 2026-12-27 after the devops and security reviews (planning only: no Dockerfile, no script, no workflow is written by this work)

**Input**: User description: "A bash script under scripts/ that sets up a minimal, resource-optimised GitHub Actions self-hosted runner on the owner's free-tier GCP VM, running inside a custom optimised Docker image." The VM is an e2-micro (2 shared vCPU, 1 GB RAM, about 30 GB standard disk) running Container-Optimized OS (COS). The image is built and published from this repository.

## Who and why

The owner has one private repository whose workflows should run on the owner's own machine, not on GitHub-hosted minutes. The free-tier VM from feature 001 is the machine. It is tiny, so the runner must idle small, cap what a job can take, and clean up after itself. The VM runs COS, which has a read-only root, no package manager and a `/etc` that resets on reboot, so the runner runs as a Docker container from a purpose-built image.

The owner wants this converged by the same CI job that already converges the VM (`vm-setup`, feature 001), with no manual login. The VM must not gain a way in from the internet, no credential may land on its disk, and a job that turns hostile must not be able to reach the VM's cloud identity or the Docker daemon.

This document covers what the owner gets and how it is judged. The base image, runner mode, registration flow and limits are chosen in [plan.md](./plan.md) and [research.md](./research.md). The owner named Docker, COS, a custom image on ghcr.io, a Bitwarden-held PAT and one private repository, so they appear here as fixed constraints.

## Clarifications

### Session 2026-12-27

The owner was not available; the planner answered from the owner's fixed decisions and the sources in [research.md](./research.md). Questions that stay open are under "Open questions for the owner".

- Q: Should the runner be ephemeral (one job, then re-register) or long-running? → A: Long-running and non-ephemeral. An ephemeral runner needs a fresh registration per job, which needs the PAT or a new one-use config on the VM after every job; the owner ruled the PAT off the VM. The cost (state shared between jobs, runner credentials on the VM) is handled by the work-directory cleanup hooks and the threat model (research D3).
- Q: Which mechanism stops a job reaching the cloud metadata server? → A: Host firewall rules in the `DOCKER-USER` chain that reject container traffic to `169.254.169.254` except DNS (port 53), re-applied by the script and by the boot hook, plus a probe that refuses to start the runner (and any job) when the server answers; the first draft rejected only ports 80 and 443, widened after the security review. A blackhole route inside the container was rejected: on GCE the metadata address is also the DNS server, so the route would break name resolution (research D6).
- Q: When does CI request a registration token? → A: Only when GitHub's runner list shows no `online` runner with the configured name. Otherwise CI passes an empty token line and the VM keeps its stored registration (FR-006, AC-013).
- Q: Does the runner setup go into `scripts/vm/setup.sh` or a new file? → A: A new `scripts/vm/runner.sh`, streamed in a second SSH session of the same CI step. The VM holds no repository files, so one script cannot call the other; separate sessions keep the registration token out of `setup.sh`, give each script its own lock, log and test, and let the owner re-run the runner part alone (research D8).
- Q: Which base for the image, the official `ghcr.io/actions/actions-runner` or the runner tarball on a slim base? → A: The runner tarball, checksum-pinned, on a digest-pinned `debian:bookworm-slim`. The official image adds `sudo`, the Docker CLI, buildx, `jq`, `unzip` and a PPA git, none of which a socket-less runner uses. Alpine is out: the runner ships no musl build (research D1).

### Session 2026-12-27 (after the devops and security reviews)

The lead resolved the conflicts between [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md). Each answer below replaces the first-draft answer it touches.

- Q: Keep the custom image, or use the official one? → A: Keep the custom slim image; the owner asked for a customised image (rejects devops 5.1).
- Q: Self-update or `--disableupdate`? → A: `--disableupdate`, because the read-only, root-owned install tree (security B3) cannot update itself. The weekly scheduled `vm-setup` run (no second workflow) heals the runner and fails when a runner release newer than the pin has been out for more than 45 days (closes devops B1 and B2).
- Q: Which restart policy? → A: `--restart unless-stopped` (decided by the lead after review round 4; it replaces `--restart on-failure:5`, whose lifetime budget of five restarts ran out). Docker restarts the container when `dockerd` starts, possibly before the firewall rules exist, so the entrypoint probe fails closed until they do, and `boot.sh` installs the rules and then starts the container itself. The probe passes only on an immediate refusal and also runs in the job-start hook; a failed replacement restarts the old container. A container stopped by `docker stop` stays stopped until a run or `boot.sh` starts it.
- Q: Which resource limits? → A: `--memory 256m --memory-swap 512m` (256 MiB of RAM, up to 256 MiB of swap), `--cpus 1`, a `fallocate` swap file, a 420 s pull timeout, an unconditional journal vacuum, `docker image prune -a -f`, a log truncated above 1 MiB and no build cache (devops B3).
- Q: What can a job write? → A: Only `_work`, a small `_diag` and home tmpfs and `/tmp`. `/state` is read-only, `.env` and `.path` are not persisted, the install tree is root-owned, and the completion hook kills stray processes (security B3).
- Q: Where may the image publish job run? → A: Only from `main`: a job-level `if`, `push` branches `[main]`, `persist-credentials: false`, asserted by `tests/repo.sh` (security B4).
- Q: May the runner serve a public repository? → A: No. The helper checks `"private": true` and refuses this repository (devops B4, security R-PRIV).
- Q: Where does `BWS_ACCESS_TOKEN` live? → A: In the `vm` environment, not as a repository secret; the owner moves it. Rotation is optional (security B1).
- Q: How long may the PAT live? → A: 90 days, charset-checked, unset from the step environment before any SSH call, used with `curl --proto =https` and no redirects.
- Q: Dependabot? → A: Yes, for action SHA pins only: a three-line flow-style `.github/dependabot.yml` with the `github-actions` ecosystem at `/`. The `docker` ecosystem was dropped (the base digest is bumped by hand with the runner version, on the 45-day reminder).

### Session 2026-12-27 (after the critic's review)

The lead decided each point below; the spec, plan, research, tasks and quickstart were changed to match.

- Q: How does registration write files when the install tree is read-only? → A: The one-shot registration container removes the image's three symlinks, lets `config.sh` write real files into its own layer, copies them into `/state` with mode 0400 and the runner uid as owner, and exits. Whether `config.sh` and the runner behave with that layout is a blocking unverified item (U-B).
- Q: Where is the runner's HOME? → A: Under the work volume (`/home/runner/_work/_home`), emptied at every job start, so the root filesystem stays read-only without a home tmpfs.
- Q: How long does the egress check wait? → A: The probe retries it for about 30 s (network start-up after a boot). The metadata refusal check stays strict: one attempt, an immediate refusal.
- Q: How is the image's shell code tested? → A: By the image workflow's smoke test (a real container: no `sudo`, root-owned tree, hooks against a fake work tree and a stray process, `run` mode refusing to start without egress, bad modes exiting 2). Text checks stay only for the digest pins and the final `USER` line.
- Q: Is the `docker` Dependabot ecosystem kept? → A: No. Dependabot covers `github-actions` only; the base digest moves by hand with the runner version.
- Q: Is the 63-day rule checked by comparing releases? → A: No. The scheduled run lists the 10 newest runner releases, takes the oldest one newer than the pin and fails when it is more than 45 days old.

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
2. **Given** the VM rebooted and the boot hook is installed, **When** Docker is up, **Then** the hook installs the firewall rules and swap first, starts the container, and the runner keeps its registration. Without the hook the container stays stopped until the next CI run.
3. **Given** GitHub removed the runner (offline over 14 days, or deleted by hand), **When** the next CI run finds it missing, **Then** the script registers it again.
4. **Given** the script changed the pinned image digest, **When** it runs, **Then** the new image is pulled, the container is replaced and the old image is removed.

---

### User Story 3 - It fits on an e2-micro (Priority: P1)

The runner and its host stay inside 1 GB of RAM and 30 GB of disk through many jobs, without the owner cleaning anything.

**Why this priority**: An out-of-memory kill or a full disk takes down the VM that CI also uses for deployment.

**Independent Test**: After the first start, read the container's memory use and the host's free memory and disk. After a job that writes 1 GB to its workspace, the workspace is empty again and free disk is back to within 100 MB of before.

**Acceptance Scenarios**:

1. **Given** the runner is idle, **When** memory is read, **Then** the container uses no more than the idle budget in the plan, and the host keeps the free memory the plan reserves.
2. **Given** a job uses more memory than the container limit, **When** the limit is hit, **Then** the job is killed and the VM and its SSH path stay up. Docker restarts the runner container (up to 5 times, `unless-stopped`); if it stays down, the next run starts it.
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
- A runner release newer than the pin has been out for more than 45 days: the scheduled run heals the runner and then fails, which is the reminder. GitHub's own cutoff for a runner with self-update off is 63 days after a newer release.
- The schedule stops: GitHub disables scheduled workflows in a public repository after 60 days without repository activity. The runbook says how to re-enable it.
- The swap file cannot be created or the kernel refuses `swapon`: the script reports `swap skipped` with the reason and continues; it never fails the run for swap alone.
- The boot hook is not installed and the VM rebooted: nothing starts the container, so no job runs exposed (fail closed). The next scheduled or `main` run starts it.
- The firewall rules are lost while the runner runs (a Docker restart, a manual flush): the probe in the job-start hook fails the next job at its first step instead of running it exposed.
- A replacement container fails to start after the old one stopped: the script removes the new one, renames the old one back and starts it.
- The runner repository was made public by mistake: the helper exits before any runner request, in every `vm-setup` run, scheduled or not.
- Disk is nearly full: the job-start hook cleans caches, then fails the job with a clear message instead of filling the disk.
- A job forks a process that outlives it: the job-completed hook kills stray processes of the runner user, and the container limits bound the rest.
- The runner repository name is wrong or the PAT lacks access: the token call fails with a distinct message; nothing is changed on the VM.
- GitHub is unreachable from the VM: the runner reconnects by itself while the container runs; the script reports not-online and does not loop forever. A container that exited stays stopped once its 5 restarts are used, or after a Docker daemon restart, until the next run or the owner starts it.
- The `main` push that changes the digest lands while a job is running on the runner: the replacement waits for the job to finish (or is skipped as busy) and does not kill it.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: A bash script under `scripts/vm/` MUST set up the runner on the VM. It MUST first check that Docker is present and answering, and stop with a clear message when it is not, before any change.
- **FR-002**: The script MUST run one runner, registered to the one private repository named by a Bitwarden value (`GH_RUNNER_REPO`, `owner/name` form). The repository name MUST NOT appear in any tracked file or public log.
- **FR-003**: The script MUST pull the runner image by digest from ghcr.io and run it as a Docker container. The digest MUST be pinned in the script; a tag MUST NOT be accepted.
- **FR-004**: The script MUST be idempotent in the style of 001: each step checks state first and prints `changed` or `unchanged`, a second run on a converged VM changes nothing, only comments, `main()` and the final call sit at the top level, and a stream cut short runs nothing.
- **FR-005**: The runner MUST come back after a VM reboot with no CI run, using what COS keeps across reboots. Docker restarts the `unless-stopped` container when `dockerd` starts, and its entrypoint probe fails closed until the firewall rules exist. The boot hook installs the rules and swap and then starts the container itself. Without the hook the container keeps retrying behind the probe and comes up once the rules exist, which the next run creates. The plan MUST say which per-boot state needs the hook.
- **FR-006**: The PAT (`GH_RUNNER_PAT`, 90-day lifetime, charset validated) MUST stay in Bitwarden and CI memory, and MUST be unset from the step environment before any SSH call. CI MUST use it to check the repository, ask GitHub whether the runner is online and, only when it is not, to request a registration token. Only the token, never the PAT, MUST be sent to the VM.
- **FR-007**: The registration token MUST reach the VM over the SSH stream, never as a command-line argument, and MUST NOT be written to disk, printed, put in a container's environment as seen by `docker inspect`, or kept after registration.
- **FR-008**: Every value derived from a secret (the registration token) MUST be masked in the CI log before first use (constitution III). The run MUST print only HTTP status and fixed text on a failed API call, never a response body.
- **FR-009**: The image MUST be a custom image built from a Dockerfile in this repository, linux/amd64, with only what the runner needs, a non-root user and the runner's self-update disabled. Its size and idle memory MUST fit the budgets in the plan.
- **FR-010**: CI MUST build and smoke-test the image on pull requests that touch it, and on `main` publish it to a public ghcr.io package using only `GITHUB_TOKEN` with `packages: write`. No new CI secret is allowed. The image that was smoke-tested is the image that is pushed.
- **FR-011**: The runner MUST run in a mode that keeps the PAT off the VM (see research D3), with a documented trade-off against ephemeral mode.
- **FR-012**: The container MUST have a memory limit (256 MiB of RAM and up to 256 MiB of swap), a CPU limit (1), a process limit, `--restart unless-stopped` and a bounded log, so a runaway job cannot take the VM and a crashed listener comes back. If a replacement fails after the old container stopped, the script MUST restart the old one.
- **FR-013**: The VM MUST have a 2 GiB swap file, replaced when it has another size (the new file is built and activated beside it first, and the old one stays if that fails or `swapoff` fails), on the stateful partition, created with `fallocate`, activated by the script and re-activated by the boot hook, and the script MUST degrade to `swap skipped` rather than fail when the kernel refuses. The container gets up to 256 MiB of it.
- **FR-014**: The work directory MUST be cleaned between jobs, and the volume MUST have a disk-use guard. Old runner images MUST be removed after an update.
- **FR-015**: A job MUST NOT get the Docker socket, any mount other than the work volume and the read-only state volume, extra capabilities, or privileged mode. The container user MUST be non-root with no way to gain root.
- **FR-016**: A job MUST NOT reach the GCP metadata server except for DNS. The plan MUST name the mechanism, how it survives reboot and what happens in the window before it is applied (`dockerd` restarts the container at boot; the entrypoint probe fails closed until the chains `GHR_FW` and `GHR_IN` are live; the boot hook then stops the container, applies the rules under the firewall lock and starts it; the probe also runs at every job start).
- **FR-017**: The script MUST NOT call a tool the COS image lacks. It MUST use only bash builtins plus `docker`, `iptables`, `swapon`, `fallocate` and the coreutils COS ships (the VM, unlike the CI image, has them), and MUST say which in the plan.
- **FR-018**: Tests for the script and the workflow MUST run in the dilu-runner CI image with bash builtins and stubs only, in the style of `tests/bootstrap.sh`.
- **FR-019**: The change MUST update the constitution, `tests/repo.sh`, the README and the `vm-setup` job where they contradict it (publish job without dilu-runner, `GITHUB_TOKEN`, the second SSH session).
- **FR-020**: The runbooks MUST cover first setup, PAT rotation, forced re-registration, runner removal and image update, each needing no repository change except the digest bump.
- **FR-021**: The `vm-setup` job MUST fail, with a message that names the cause, when the PAT is invalid or lacks access, when the runner repository is not found, when registration fails, and when the runner does not become `online` within a fixed time.
- **FR-022**: No real project ID, VM name, zone, email, repository name or secret MUST appear in any tracked file or commit; docs use placeholders (constitution VI).
- **FR-023**: `ci.yml` MUST run `vm-setup` weekly on a schedule on `main` as well as on every push to `main`. The scheduled run MUST heal the runner (re-register it when offline, start it when stopped) and MUST fail when a runner release newer than the pinned one has been out for more than 45 days. It MUST NOT write an issue, an artifact or a package.
- **FR-024**: CI MUST confirm through the GitHub API that the runner repository is private and is not the repository running the workflow, and MUST refuse to register or to request a token otherwise.
- **FR-025**: The runner MUST get its registration files from a read-only mount (written by the one-shot registration container against real files in its own layer, then copied in), MUST NOT persist `.env` or `.path`, MUST run from an install tree its user cannot write, and the job-completed hook MUST kill stray processes of the runner user.
- **FR-026**: The image publish job MUST run only from `main` (job-level guard and `push` branch filter), every checkout in the image workflow MUST set `persist-credentials: false`, the build MUST use no cache, and the smoke test MUST run with no network before any registry login.
- **FR-027**: `BWS_ACCESS_TOKEN` MUST be a secret of the `vm` environment, limited to `main`, not a repository secret. The owner moves it before the first live run.
- **FR-028**: The host firewall MUST refuse container traffic to the host's own listeners, to the RFC 1918 ranges and to the metadata address except DNS; the isolation check MUST fail the run if the IPv6 metadata address is reachable or the container has a global or unique-local IPv6 address.
- **FR-029**: A Dependabot configuration MUST keep the action SHA pins current by pull request. Every job whose `runs-on` includes `self-hosted` MUST set `timeout-minutes` of 20 or less (enforced by `tests/repo.sh`).

### Key Entities

- **VM**: the one e2-micro COS instance from 001.
- **Runner image**: `ghcr.io/sudtanj/gh-runner`, built from `images/gh-runner/`, pinned by digest in the script.
- **Runner container**: one container named `gh-runner` on the VM, started by the script and, after a reboot, by the boot hook; Docker restarts it after a crash (`unless-stopped`).
- **Runner state volume**: a Docker volume holding the runner's registration files; the runner mounts it read-only, only the one-shot registration container writes it.
- **Work volume**: a Docker volume mounted as the runner's work directory, cleaned between jobs.
- **Bitwarden secrets**: `GH_RUNNER_PAT` (90 days) and `GH_RUNNER_REPO`, added to the `DILU_KEYS` list of `vm-setup`.
- **Registration token**: a one-hour GitHub token, requested by CI, passed to the VM, used once.
- **Boot hook**: a short script in the repository that the owner pastes into the VM's `startup-script` metadata once; on each boot it installs the firewall rules, activates swap and then starts the runner container.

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
| AC-007 | The runner container is started with `--memory 256m --memory-swap 512m`, `--cpus 1`, a pids limit, `--restart unless-stopped`, a `local` log driver with size and file caps, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only`, no `--network` flag (default bridge only), and without `--privileged`, `--net host`, `--pid host`, `--ipc host`, `--cap-add`, an unconfined seccomp or AppArmor profile, the Docker socket or any `-v` other than the state volume (`:ro`) and the work volume; the container step replaces a container whose restart policy or `io.gh-runner.rev` label differs | `tests/vm-runner.sh`: argv and `docker inspect` answers recorded by the stub `docker`, plus mutation fixtures |
| AC-008 | The script creates a 2 GiB swap file with `fallocate` (retrying once with `dd`) on the stateful partition with mode 600 and `swapon`, and reports `swap skipped` without failing when it cannot, and `swap resize skipped` while keeping the old file when a resize cannot finish | `tests/vm-runner.sh`: stubbed `fallocate`, `swapon` and `swapoff` failing, `/proc/meminfo` fixtures; text check |
| AC-009 | The firewall step adds its rules only when `iptables -C` says one is missing, `DOCKER-USER` must exist or the run fails, and `boot.sh` uses the same rule text | `tests/vm-runner.sh` (covers `scripts/vm/boot.sh` too): stub `iptables` records calls |
| AC-010 | The entrypoint and the job-start hook run a probe that retries the egress check for about 30 s and then passes only when the metadata server refuses a connection at once; a successful connect, a timeout or no egress fails closed | Image workflow smoke step (`run` mode under `--network none` must exit 1); live check Q5 in the quickstart (a hosted runner can itself reach a metadata address) |
| AC-011 | In `ci.yml`, the `vm-setup` job still has exactly two steps, runs both sessions in the one `dilu-env` step, adds only `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to `DILU_KEYS`, has no new `secrets.` reference, and masks the token with `::add-mask::` before any use | `tests/repo.sh`, `tests/vm-setup.sh`: text checks and fixtures |
| AC-012 | The token and PAT never appear in a `run:` line, a `--command` string, `GITHUB_ENV`, an artifact or a printed API response; the PAT is unset from the step environment before the first SSH call; the API call passes the PAT through a stdin curl config, not an argument, with `--proto =https`, no redirect, no verbose flag and a validated PAT charset | `tests/repo.sh`, `tests/runner-api.sh`: text checks and a stub curl |
| AC-013 | When the runner repository shows an `online` runner with the configured name, `token` mode prints an empty token line and sends no `POST`; otherwise it requests exactly one registration token, after the repository check and the list call. An HTTP 401, 403, 404 or other status, or an answer without the expected field, ends with its own exit code and prints no response body | `tests/runner-api.sh` (T013); live: quickstart Q2 |
| AC-014 | The image workflow builds on pull requests touching `images/gh-runner/**` with no push and no `packages: write`, and on `main` pushes with only `GITHUB_TOKEN`; every action is pinned by SHA | `tests/repo.sh` (extended for the publish job), `tests/image.sh` |
| AC-015 | The Dockerfile pins both base image references by digest and the runner tarball by `sha256` (`--checksum`), and the final `USER` is numeric and not zero. The rest of the image contract (no `sudo` or Docker CLI, setuid bits stripped, root-owned tree, no `.env` or `.path`, symlinks, entrypoint refuses to start without egress, bad modes exit 2) is proven by the image workflow's smoke test, not by text checks | `tests/image.sh` (three text checks); image workflow smoke step |
| AC-016 | The built image is within the size budget in the plan and its smoke test passes (runner binary runs, user is not root, no `sudo`) | CI: image workflow step; not in `tests/` (needs Docker) |
| AC-017 | `tests/public.sh` still passes: no repository name, token, PAT or private IP in a tracked file | `tests/public.sh` (already rejects the `ghp_`, `github_pat_` and `ghs_` token forms; no extension needed) |
| AC-018 | A second CI run on a converged VM prints `unchanged` for every step, requests no registration token and the runner stays `online` | Live: two dispatches (quickstart Q2) |
| AC-019 | After a job that writes data, the work volume is empty at the next job start and free disk returns to within 100 MB | Live: quickstart Q4 |
| AC-020 | From a job, the Docker socket is absent, the user is not root, the metadata server and the host's sshd refuse a connection, an RFC 1918 address is unreachable, and DNS still resolves | Live: quickstart Q5 and Q10, run as a test workflow in the runner repository |
| AC-021 | After a reboot with the boot hook installed, the firewall rules are present and the container is running without a CI run; without the hook the container stays stopped. The boot log shows the `BOOT_REV` of the script in the repository | Live: quickstart Q3 |
| AC-022 | Rotation, forced re-registration and removal runbooks work as written | Live: quickstart Q6 to Q8 |
| AC-023 | `ci.yml` has a weekly `schedule:` trigger and the `vm-setup` guard allows only push to `main` or schedule on `main`; the helper's `token` mode checks, on a scheduled run only, the 10 newest runner releases, finds the oldest one newer than the pin and fails (exit 27) when that release is more than 45 days old, after the run has healed the runner | `tests/runner-api.sh` (stub clock, boundary at 45 days, pin not listed, pin newest), `tests/repo.sh` (trigger and guard); live Q9 |
| AC-024 | The helper requests nothing from the runner endpoints until it has confirmed the runner repository is `"private": true` and is not the repository running the workflow | `tests/runner-api.sh`: stub answers public, infra repository, and private |
| AC-025 | `publish` has the job-level guard `github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, runs on `push` to `branches: [main]`, and every checkout in the image workflow sets `persist-credentials: false`; the workflow has no build cache; the smoke test runs with `--network none` before any login | `tests/repo.sh`, `tests/image.sh`: text checks and fixtures |
| AC-026 | The host firewall holds the fourteen rules in the plan (DNS only to the metadata address, RFC 1918 ranges, the tailscale range 100.64.0.0/10 and host listeners refused), applied whole by `runner.sh` and `boot.sh`, which run `iptables` before `docker start` | `tests/vm-runner.sh`: stub `iptables` and `docker` record call order and text |
| AC-027 | The runner runs with `/state` mounted read-only, no `.env` or `.path` in the image or the state volume, a root-owned install tree, a read-only root filesystem, and a job-completed hook that kills stray processes; the hooks clean a fake work tree and kill a stray process | `tests/vm-runner.sh` (argv); image workflow smoke step (tree, files, hooks); live Q5 |
| AC-028 | `BWS_ACCESS_TOKEN` is a secret of the `vm` environment, deployment branches limited to `main`, and the repository-level secret list is empty | Owner check (quickstart step 9); `tests/repo.sh` checks `environment: vm` and the `main` guard only |
| AC-029 | `.github/dependabot.yml` covers the `github-actions` ecosystem at `/` (the base-image digest is bumped by hand with the runner version) | `tests/image.sh`: text check |
| AC-030 | After the runner process is killed, the container comes back by itself (up to 5 times), the firewall rules are unchanged, and the next job still starts | Live: quickstart Q11 |

The grep-style checks prove that a file says something. The behaviour is proven by the live checks.

### Gaps against Principle V

AC-010 (live half), AC-016, AC-018 to AC-023 (live half), AC-028 and AC-030 need Docker, a real VM, real GitHub or the owner and cannot run inside dilu-runner on a pull request.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: From the merge of the script to a runner showing `online`, no more than 10 minutes pass on a VM that has never pulled the image.
- **SC-002**: Ten consecutive CI runs on a converged VM print `unchanged` for every step and request zero registration tokens.
- **SC-003**: The idle runner container uses no more than the idle memory budget in the plan, the host keeps at least 250 MB of memory available with the runner idle and at least 100 MB with a checkout-sized job running, and a job that exceeds the 256 MiB RAM limit dies without taking the VM or its SSH path down.
- **SC-004**: The image is within the compressed and unpacked size budgets in the plan.
- **SC-005**: After 50 jobs, the work volume, logs and images use less than the disk budget in the plan (5 GiB), and `vm-runner.log` is under 1 MiB at the start of every run.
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
- Automatic image or runner-version updates. The owner bumps the version, the checksum and the digest in pull requests; the scheduled run only reminds, and Dependabot only proposes action SHA bumps.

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

8. **Runner mode.** Long-running, non-ephemeral, registered once with a short-lived token, with `--disableupdate`. Reason: an ephemeral runner needs a new registration per job, which needs the PAT on the VM; self-update would need a writable install tree that a job could also write. Plan D3.
9. **Script layout.** A new `scripts/vm/runner.sh`, streamed in a second SSH session of the same CI step. Plan D8.
10. **Constitution amendment (MINOR, 1.3.0).** Allow one job class outside dilu-runner (the image build and publish jobs, which need a Docker daemon) and state that the automatic `GITHUB_TOKEN` is not a stored CI secret. Default: approve. Without it the image cannot be built in CI.

Decided by the lead after the devops and security reviews ([devops-assessment.md](./devops-assessment.md), [security-assessment.md](./security-assessment.md)); recorded here so the spec and the plan agree:

11. **Custom image kept.** The owner asked for a customised image; the reviewers' "use the official image" is rejected.
12. **Restart and boot order.** `--restart unless-stopped`. Docker does not restart such a container when `dockerd` starts, so `scripts/vm/boot.sh` installs the firewall rules and then runs `docker start`. A probe that passes only on an immediate refusal (after retrying the egress check for about 30 s) runs at container start and in the job-start hook. If a replacement fails after the old container stopped, the script restarts the old one. `runner.sh` compares the restart policy when it decides whether to replace the container.
13. **Resources.** Container `--memory 256m --memory-swap 512m` (256 MiB of RAM, up to 256 MiB of swap), `--cpus 1`; a 2 GiB swap file made with `fallocate`; image pull timeout 420 s; journal vacuum every run; `docker image prune -a -f`; `vm-runner.log` truncated above 1 MiB; no build cache.
14. **Runner hardening.** `/state` read-only for the runner, no `.env` or `.path` persistence, a root-owned install tree, stray processes killed in the job-completed hook, `--read-only` root with small tmpfs mounts.
15. **Publish only from `main`.** Job-level `if`, `push: branches: [main]`, `persist-credentials: false`, asserted by `tests/repo.sh`.
16. **Scheduled healing run.** `ci.yml` gets a weekly `schedule:` trigger and the `vm-setup` guard becomes "push to `main`, or schedule on `main`". The scheduled run does everything a push run does (check the runner is online, re-register it, start the container) and fails when a runner release newer than the pin has been out for more than 45 days, so it heals as well as reports. There is no second workflow and no second machine account. GitHub disables scheduled workflows in public repositories after 60 days without repository activity (plan R11).
17. **Private repository only.** The CI helper checks through the API that the runner repository is `"private": true` and is not this repository, and fails otherwise.
18. **`BWS_ACCESS_TOKEN` location.** An owner step moves it from a repository secret into the `vm` environment's secrets and deletes the repository-level one. Rotation is optional: the owner is the only collaborator, and fork workflows need approval.
19. **Network rules.** The host firewall rejects container traffic to the host's own listeners (sshd), to the RFC 1918 ranges and to everything on the metadata address except DNS (port 53). The isolation check asserts that the IPv6 metadata address is unreachable.
20. **PAT.** 90-day lifetime, charset validated, unset from the step environment before any SSH call. curl runs with `--proto =https` and no redirects.
21. **Owner checks.** The VM's service account is not the default compute account, and the CI deploy account cannot set instance metadata.
22. **Supply chain.** The tarball hash is cross-checked against the release notes; the smoke test runs with `--network none` before any registry login and also exercises the hooks and the fail-closed probe; the ghcr package's Actions access is limited to this repository; a rebuild and bump cadence of 45 days (the scheduled run's reminder), with the base-image digest bumped by hand at that time; Dependabot proposes action SHA bumps only, through a three-line `.github/dependabot.yml`.

## Open questions for the owner

The reviews and the lead's decisions settled the questions that were open in the first draft (version freshness, the memory split and the PAT lifetime). What remains, each with the default the plan assumes:

1. **Runner version freshness.** Settled: the weekly scheduled `vm-setup` run (decision 16) is the control. Left for the owner: act on its failed run within the 63-day cutoff, and keep the repository active so GitHub does not disable the schedule (plan R11).
2. **Boot hook via `startup-script` metadata.** With `unless-stopped` Docker still does not start the container when `dockerd` starts, so the hook is what starts the runner after a reboot as well as what re-applies firewall rules and swap. Default: the owner pastes `scripts/vm/boot.sh` (the text, not a URL) into the VM's `startup-script` key once. If the VM already has a startup script, the owner merges the two. Without the hook a reboot leaves the runner stopped until the next scheduled or `main` run.
3. **Where CI gets `curl`.** dilu-runner has no `curl` on `PATH`, only its private `/usr/local/libexec/dilu/curl`. Default: the CI helper calls that path directly. Alternative: add a helper to the dilu repository and bump the digest. Default is cheaper; the alternative is cleaner.
4. **ghcr package visibility.** A new ghcr package is private until its owner changes it, and no API exists for a personal account (unverified). Default: the owner sets it public once and limits its Actions access to this repository (quickstart steps).
5. **Memory split.** Settled by the lead (256 MiB RAM and 256 MiB swap for the container, so jobs that spill into swap run slower on the standard persistent disk; `--oom-score-adj 1000`, `--cpu-shares 128`, so the runner keeps the lowest OOM and CPU priority next to feiyi). The final limit follows the measurement rule in research D7 after the first live run.
6. **PAT lifetime.** Settled: 90 days.
7. **Required reviewer on the `vm` environment.** Optional hardening from the security review: a solo owner can approve their own run, so it pauses an unattended push without adding a second person, and it blocks unattended deploys. Default: not enabled. The owner may add it.
8. **Reminder channel.** The failed scheduled `vm-setup` run (GitHub's failure email) is the only reminder, because opening an issue needs `issues: write` and the job keeps `contents: read` only. Default: accept. The owner may allow `issues: write` later.
9. **Runtime crash recovery.** Settled by the lead: `--restart unless-stopped`, which has no retry budget. Limits to accept: a container that keeps failing its probe restarts in a loop, each attempt waiting up to 30 s for egress, and a container stopped on purpose stays down until the next scheduled or `main` run, or the hook, starts it; the owner can run `docker start gh-runner` by hand.
## Assumptions

- The VM is the one from 001 (e2-micro, COS, reachable through IAP SSH, `vm-setup` working), and `scripts/vm/setup.sh` runs as root with `flock`, coreutils and `docker` available. COS ships coreutils (including `fallocate`), `iptables` and `swapon` (unverified; the quickstart has a one-line check).
- The VM can reach `ghcr.io`, `github.com`, `api.github.com` and the GitHub Actions endpoints outbound.
- The runner repository exists, is private, has Actions enabled, fork pull request workflows off and forking off. The owner created the PAT with only that repository and only the Administration permission, valid for 90 days. The owner is the only collaborator on this repository, and fork workflows need approval.
- The image targets linux/amd64 only: e2-micro is x86-64.
- Jobs in the runner repository use shell steps and JavaScript actions, and the owner accepts that Docker-based actions and `container:` jobs do not work on this runner.
- The free tier covers one e2-micro, 30 GB of standard disk and 1 GB of North America egress a month (Google Cloud free tier page, checked 2026-12-27). Jobs that upload more than that cost money; the spec does not cap egress.
- GitHub keeps a private-repository self-hosted runner free of Actions minutes (GitHub docs; verify on the billing page).
- The VM is IPv4-only and its service account is not the default compute account (owner checks in the quickstart). The VM's disk is a standard persistent disk of about 3.6 MB/s sustained (devops review, unverified), which is why the pull timeout is 420 s and swap is small.
- The infra repository's own workflows never run on the self-hosted runner: the runner is registered to another repository and cannot pick up their jobs.
- Not stated elsewhere, assumed: the default Docker bridge is named `docker0` and is the only network the runner container uses (the firewall rules match `-i docker0`; a container on another network would not be covered, so the script passes no `--network` flag); the VM's clock is correct; the Docker engine on COS runs with its default bridge settings; the VM resolves names through the metadata resolver; `sudo` is available to the OS Login user that CI uses; the image's `getent` and bash are Debian's; GitHub's API keeps the `2022-11-28` version header working; the runner name `gce-e2micro` is unique in the repository; and an idle check can race with a job being assigned (the replacement then interrupts that job, which GitHub reports as failed or requeues, unverified).
