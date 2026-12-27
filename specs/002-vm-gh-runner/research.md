# Research: a small GitHub Actions runner on a COS e2-micro

Date: 2026-12-27. Nothing here was run on the VM, and no image was built (the planning machine has 1 GB of RAM and no Docker). Facts marked "checked" were read from the cited page or source on this date. Items marked unverified need one command on the VM or one build; plan.md lists the ones that block implementation.

## Decisions at a glance

| # | Question | Decision |
|---|----------|----------|
| D1 | Base image | Runner tarball (checksum-pinned) on digest-pinned `debian:bookworm-slim`, not `ghcr.io/actions/actions-runner`, not Alpine |
| D2 | Runner software settings | Non-root uid, `--disableupdate`, invariant globalization, diagnostics off, no `sudo`, no Docker CLI |
| D3 | Runner mode and registration | Long-running, non-ephemeral, registered once with a one-hour token that CI fetches with the PAT |
| D4 | How the token reaches the VM | First line of the SSH stream, read by `read`, handed to a one-shot registration container on stdin |
| D5 | Surviving reboot on COS | Docker `--restart unless-stopped`; no systemd unit; a boot hook (`startup-script`) for swap and the metadata block |
| D6 | Metadata server | Host `DOCKER-USER` reject rule plus a fail-closed entrypoint check |
| D7 | Memory, swap, CPU, logs, disk, journald | Limits and numbers below |
| D8 | Script layout | New `scripts/vm/runner.sh`, second SSH session in the same CI step |
| D9 | Image build and publish | Separate workflow, bare hosted runner, `GITHUB_TOKEN`, digest in the summary, bumped by hand |
| D10 | CI-side HTTP | dilu-runner's private static curl by path, PAT through a stdin curl config |
| D11 | Job isolation | No socket, no host mounts, caps dropped, no-new-privileges, pids limit, workspace wiped between jobs |

## D1. Base image

**Options**

| # | Option | Size and contents | Fit |
|---|--------|-------------------|-----|
| 1a | `ghcr.io/actions/actions-runner` (official) | Built on `mcr.microsoft.com/dotnet/runtime-deps:8.0-noble`. Installs `sudo`, `lsb-release`, `gpg-agent`, `software-properties-common`, `curl`, `jq`, `unzip`, `libatomic1`, git from a PPA, the Docker CLI and buildx, and gives `runner` passwordless `sudo` and membership of the `docker` group (checked: `images/Dockerfile` in actions/runner, 2026-12-27). Size unverified | Bad. A runner with no socket has no use for the Docker CLI, buildx, `sudo` or the PPA; passwordless `sudo` is root for any job |
| 1b | Runner tarball on `debian:bookworm-slim`, digest-pinned | Slim base about 75 MB unpacked (unverified); `git`, `curl`, `ca-certificates` and the .NET native dependencies added by hand; tarball is 142,750,439 bytes compressed (checked) | Chosen |
| 1c | Runner tarball on `mcr.microsoft.com/dotnet/runtime-deps:8.0-bookworm-slim` | Same as 1b with the .NET dependency list maintained by Microsoft, but it adds ICU | Fallback if 1b misses a library (build smoke test catches it) |
| 1d | Alpine (musl) | Small base | Rejected. The runner release publishes glibc `linux-x64` and `linux-arm64` builds only (checked: asset list of v2.339.1), no musl build, and JavaScript actions ship a glibc Node |
| 1e | Chiseled or distroless runtime-deps | Smallest | Rejected. Jobs need `bash` and `git`; a distroless shell-less image cannot run `run:` steps |

**Why 1b.** It removes everything a socket-less, sudo-less runner does not use and keeps the one thing the owner can pin and audit: a tarball with a published SHA-256. Debian 12 is a supported .NET 8 platform (unverified for Debian 13, so the plan uses bookworm). The runner bundles its own .NET runtime and Node externals in the tarball, so the image needs only the native libraries the runtime loads.

**Pinning.** The Dockerfile takes the tarball with `ADD --checksum=sha256:<hash> <url>` (BuildKit), so no `curl` is needed in the build and a changed asset fails the build. For v2.339.1 the release notes list `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` for `actions-runner-linux-x64-2.339.1.tar.gz`; a streamed download on 2026-12-27 produced the same hash (checked). The base image is pinned by `@sha256:` digest, resolved when the Dockerfile is written.

**What the runner needs.** Native libraries for .NET 8: `libc6`, `libgcc-s1`, `libstdc++6`, `zlib1g`, `libssl3`, plus `ca-certificates` (TLS to GitHub). Most are already in `bookworm-slim` (unverified). ICU is not needed with `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1`, which saves the ICU packages (about 30 MB unpacked, unverified) and the time to load them. Tools for jobs: `git` (used by `actions/checkout`; without it the action falls back to an API archive download, unverified), `curl` and `ca-certificates`; `tar` and `gzip` come with the base. Not installed: `sudo`, the Docker CLI, `jq`, `unzip`, `openssh-client`, compilers.

**Size.** Expected compressed size about 190 to 230 MB: the slim base (about 28 MB compressed), git and its libraries (about 15 MB), the tarball (143 MB). Unverified; the plan sets ceilings (compressed 260 MB, unpacked 700 MB) that the first build tightens. Candidate trims after measuring: drop one of the two bundled Node externals once the owner's workflows use only the newer one; remove `*.pdb` files from `bin/`.

## D2. Runner settings that save memory and attack surface

| Setting | Effect | Status |
|---------|--------|--------|
| Run as a non-root uid (10001) | Avoids `RUNNER_ALLOW_RUNASROOT`; `config.sh` refuses to run as root unless that variable is set (documented runner behaviour, unverified here: a grep of `Constants.cs` did not find the name) | Decided |
| `config.sh --disableupdate` | The runner never downloads and swaps itself. The self-update path needs a writable runner directory and extra disk and RAM, and in an image it would drift from the pinned digest | Decided. Cost: GitHub requires an update within 63 days of a newer release (checked, docs "Self-hosted runners reference", 2026-12-27); the owner bumps the version in the Dockerfile |
| `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` | No ICU load | Decided. Effect on RAM unverified |
| `DOTNET_EnableDiagnostics=0` | No diagnostics IPC thread or `/tmp` pipe files | Decided (documented .NET switch). Saving unverified |
| `DOTNET_gcServer=0`, `DOTNET_gcConcurrent=0` | Workstation GC without a background GC thread | Decided; measure idle RSS with and without before keeping `gcConcurrent` |
| .NET heap limit | When a container memory limit is set the runtime defaults its heap hard limit to a fraction of it (documented behaviour, unverified for .NET 8 on cgroup v2), so no manual `GCHeapHardLimit` | Decided: none |
| `ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1`, `RUNNER_MANUALLY_TRAP_SIG=1` | Logs go to `docker logs` (bounded by the log driver) instead of `_diag` files; clean stop on SIGTERM. Both set by the official image | Decided |
| `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `..._JOB_COMPLETED` | Run a cleanup script around each job (checked: docs "Running scripts before or after a job"; no timeout is applied, so the scripts add their own) | Decided |
| Ephemeral flag | Not used (D3) | Decided |
| `run.sh` vs `Runner.Listener run` | `run.sh` loops, copies `run-helper.sh.template` into the runner directory, and exits 0 on a normal stop (checked, `src/Misc/layoutroot/run.sh`). Running the listener directly saves about 2 MB (unverified) but skips the restart-on-update loop that `--disableupdate` makes moot | Decided: use `run.sh`; revisit only if idle RSS misses the budget |

**Idle memory.** No measured number exists for this setup. Reported idle RSS for `Runner.Listener` is in the tens of megabytes (unverified, expect 60 to 120 MB), and `Runner.Worker` adds roughly 100 MB or more while a job runs (unverified). The plan sets the idle budget at 150 MiB for the container and has the engineer record the measured value in this file after the first build.

## D3. Runner mode: long-running, ephemeral with re-registration, or JIT

GitHub's own guidance prefers ephemeral runners for autoscaling and warns that a persistent runner can be handed a job while it is shutting down (checked, docs "Running scripts before or after a job"). The owner's rule is that the long-lived PAT never lands on the VM. The three options against that rule:

| # | Option | What re-registration needs | PAT on the VM | Job isolation | Verdict |
|---|--------|-----------------------------|---------------|---------------|---------|
| 3a | Ephemeral runner, `config.sh --ephemeral`, re-register after each job | A new registration token after every job (one hour life) | Yes, or a second system that mints tokens | Best: a clean runner per job | Rejected: breaks the PAT rule |
| 3b | Ephemeral, JIT config (`POST .../actions/runners/generate-jitconfig`, checked, needs "Administration" write) | A new one-use JIT config after every job | Yes, same as 3a | Best | Rejected: same reason. A JIT config is one-use, so a fresh CI-delivered config buys exactly one job |
| 3c | Non-ephemeral, long-running, registered once | One token at the first registration and when the registration is lost | No | Weaker: jobs share a runner and its credentials | Chosen |

Making 3a work would need CI to trigger on every job end in the runner repository and re-run the SSH step. That is a second pipeline, a PAT in a second place and a gap between jobs in which the runner does not exist. The owner's single-owner private repository does not justify it.

**What 3c costs and how the plan pays.**

- Jobs share the runner process and its credentials. A hostile job can read the runner's registration files (same uid) and impersonate the runner for this one repository. Deleting the runner in GitHub invalidates them (runbook Q8). The files grant no GCP access and no PAT.
- Jobs share the work volume. The job-started and job-completed hooks wipe workspaces and `/tmp` (D7).
- A runner offline for more than 14 days is removed by GitHub (checked, docs "Removing self-hosted runners"). If the VM sleeps that long, the next CI run finds no `online` runner, fetches a token and registers again (US2 scenario 3).
- Persistent runners can race GitHub's job assignment during shutdown. A job assigned to a runner that is stopping is requeued by GitHub (unverified). The script waits for an idle worker before replacing the container.

**Registration command.** `./config.sh --unattended --url https://github.com/<owner>/<repo> --name gce-e2micro --labels e2micro --work _work --replace --disableupdate`, with the token and URL supplied through `ACTIONS_RUNNER_INPUT_TOKEN` and `ACTIONS_RUNNER_INPUT_URL`. The runner reads every variable with the prefix `ACTIONS_RUNNER_INPUT_` as the matching command-line flag and clears it afterwards (checked, `CommandSettings.cs` lines 111 to 138). That keeps the token out of the process argument list. Default labels `self-hosted`, `Linux` and `X64` stay; `e2micro` is added.

## D4. Getting the token to the VM without the PAT

**CI side.** In the `vm-setup` step, CI calls `GET /repos/{repo}/actions/runners` with the PAT and looks for a runner named `gce-e2micro` with `"status":"online"`. If it finds one, the token line is empty. If not, CI calls `POST /repos/{repo}/actions/runners/registration-token` (checked: needs the fine-grained permission "Administration" repository write; the token expires after one hour) and takes `token` from the JSON with a bash regex. It masks the value with `::add-mask::` before anything else. The list call needs the same fine-grained permission set (checked: "Administration" read or write for the list endpoint, unverified for read-only).

**Transport.** The token travels as the first line of the SSH stream, followed by the repository (`owner/name`) and then the script. The remote command is static text:

`sudo timeout -k 10 600 bash -c 'IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'`

- Nothing secret is in an argument list or in sudo's log line. The 001 form `bash -c "$(cat)"` expands the script on the remote shell before `sudo` runs, so sudo logs the whole script; the new form logs only the static wrapper text (journal contents unverified).
- The token sits in the environment of one root process for the length of the session. The script reads it into a shell variable, `unset`s the environment copy and feeds the registration container through its standard input (`docker run -i`, one `read` in the entrypoint). It never goes into `docker run -e`, so `docker inspect` cannot show it.
- If the session drops before the script reads the lines, nothing was stored.

**Not chosen.** (a) PAT as the first line, VM fetches the token: the PAT would sit in VM memory and in any crash dump; rejected by the owner's rule. (b) Token as `--command` argument: lands in `ps`, sudo's log and the IAP session metadata. (c) Writing the token to a file on the VM: rejected by FR-007.

**CI-side HTTP client.** dilu-runner has no `curl` on `PATH`; it has a private static HTTPS-only curl at `/usr/local/libexec/dilu/curl`, mode 0755 (checked: dilu `Dockerfile` installs it with `install -m 0755`; the README says only `dilu-env` uses it). The plan calls that path from a helper script. The PAT goes in through a curl config read from stdin (`printf 'header = "Authorization: Bearer %s"\n' "$GH_RUNNER_PAT" | curl -K - ...`), so it is never in the argument list. Responses are captured into a variable with `-w` for the HTTP status and never printed. Alternative if the owner prefers a supported interface: a `dilu-gh-runner-token` helper in the dilu repository (open question 3).

## D5. COS facts and reboot survival

Sources: Google Cloud, Container-Optimized OS docs, "Disks and file system overview", "Creating and configuring instances", "Security", "Configuring the host firewall" (all checked 2026-12-27).

| Fact | Source | Consequence |
|------|--------|-------------|
| Root `/` is read-only and executable; `/home` and `/var` are writable, non-executable, stateful, mounted from `/mnt/stateful_partition` | Disks and file system | Nothing run from `/home` or `/var` directly; a bind mount of a `/var` path into a container is non-executable inside it |
| `/var/lib/docker`, `/var/lib/google`, `/var/lib/toolbox` are writable, executable, stateful | same | Docker named volumes (stored in `/var/lib/docker/volumes`) are executable. Use named volumes for the work directory, not a bind mount from `/var` or `/mnt/stateful_partition` |
| `/etc`, `/tmp`, `/var/lib/cloud` and `/mnt/disks` are tmpfs: writable, not persistent | same | A systemd unit written to `/etc` is gone after reboot |
| "cloud-init modules such as `write_files` and `runcmd` ... are run on every boot on Container-Optimized OS"; `systemctl enable` does not persist, `systemctl start` is the substitute | Creating and configuring instances | A unit can be recreated each boot, but only by cloud-init user-data (instance metadata) |
| A `startup-script` metadata key runs at boot | Creating and configuring instances | Gives the boot hook a home without cloud-init |
| iptables rules "will not persist across reboots" | Configuring the host firewall | The metadata rule needs the boot hook or the script to re-add it |
| Default host firewall drops incoming TCP and UDP except SSH on port 22 | Security | A container is not reachable from outside; the host's port 22 is reachable from containers (residual risk, D11) |

**Decision.** The runner survives a reboot with Docker alone: dockerd is enabled at boot, its state lives in `/var/lib/docker`, and a container with `--restart unless-stopped` starts again. No systemd unit, no cloud-init and no `/etc` file. Docker's own restart policy replaces the unit, which sidesteps the "`/etc` resets" problem rather than working around it.

What Docker cannot restore: swap and the metadata rule (kernel state, lost at reboot). Those go in `scripts/vm/boot.sh`, which the owner attaches once as `startup-script` metadata. Without it, the entrypoint's metadata check fails the container closed and the next CI run restores both (US2). Cloud-init user-data was considered: it can also recreate a unit, but it is a metadata key the owner must set too, and it needs a unit that duplicates Docker's restart policy. Rejected as more machinery for the same owner step.

**Boot order.** `startup-script` can run before dockerd has created `DOCKER-USER`. The boot hook waits up to 120 seconds for the chain, then gives up and exits 0 (the entrypoint check still protects). Unverified: exact ordering on current COS images.

**Docker client config.** COS root's home is not guaranteed writable or empty. The script sets `DOCKER_CONFIG` to a directory under `/var/lib/vm-runner` so the anonymous pull neither depends on nor changes the host's registry credentials (unverified whether COS needs this; harmless).

## D6. Blocking the metadata server from jobs

On GCE the metadata server answers on `169.254.169.254` and is also the VM's DNS resolver (documented for Compute Engine, unverified for the COS default `resolv.conf`). A container that can reach it can read instance metadata (including any `startup-script` or `ssh-keys` values) and request an access token for the VM's service account.

| # | Option | Works on COS | Reboot | DNS | Verdict |
|---|--------|--------------|--------|-----|---------|
| 6a | Host rule: `iptables -I DOCKER-USER -d 169.254.169.254 -p tcp -m multiport --dports 80,443 -j REJECT` | `iptables` is on COS (docs show `sudo iptables -L`); `DOCKER-USER` exists on dockerd (unverified chain name on the COS Docker version) | Lost; re-added by boot hook and script | Unaffected (DNS is UDP 53) | Chosen |
| 6b | In-container blackhole route plus dropped capabilities | Needs `iproute2`, `setpriv`, a root start phase and `NET_ADMIN` for a moment | Persists with the container | Breaks DNS if containers use the metadata resolver | Rejected |
| 6c | Container `--dns` to public resolvers plus 6b | Works | Persists | Depends on a third-party resolver | Rejected: more moving parts |
| 6d | Turn the metadata server off, or give the VM no service account | No: the guest agent, OS Login and IAP SSH (feature 001) use the metadata server | n/a | n/a | Rejected |
| 6e | `--network none` | Jobs lose the network | n/a | n/a | Rejected |
| 6f | Require the header `Metadata-Flavor: Google` | Always set by an attacker | n/a | n/a | Not a control |

**Fail closed.** The race between "container starts after reboot" and "boot hook adds the rule" is closed by the entrypoint: before it starts the runner it tries a TCP connect to the metadata address on port 80 with a 3 second limit and exits non-zero if it connects. Docker's restart policy retries with backoff until the rule exists. `/dev/tcp` works because the image runs real bash (the dilu-runner shell does not, but this image is Debian's bash).

**Not covered.** The host's other addresses: a container can reach the Docker bridge gateway and, through it, the host's sshd on port 22 (COS's input policy allows it). It needs a valid credential; OS Login gives none to a job. Noted as residual risk R5. Traffic to the VPC's other internal hosts is limited by the VPC firewall, not by this feature.

## D7. Resource budget for a 1 GB machine

Assumptions: e2-micro has 2 shared vCPUs burstable to a 25 percent sustained share per vCPU and 1 GiB of RAM; the free tier gives 30 GB of standard disk (Google Cloud free tier page, checked). Memory numbers other than the ones set by flags are unverified until measured on the VM.

| Item | Setting | Numbers | Why |
|------|---------|---------|-----|
| Container memory | `--memory 640m` | Host keeps about 330 MiB of 970 usable (unverified) for kernel, dockerd, containerd, the guest agent and page cache; the plan's floor is 250 MiB available with the runner idle | The container limit is what turns a runaway job into a container restart instead of a VM stall |
| Container swap allowance | `--memory-swap 1152m` (640 plus 512) | Needs swap accounting in the COS kernel (unverified). If missing, Docker warns and ignores the swap part; the script prints a note | Lets a short peak (a `git` pack, a linker) spill instead of die |
| Host swap | 1 GiB file at `/mnt/stateful_partition/swapfile`, mode 600, `mkswap`, `swapon`; `vm.swappiness=20` by writing `/proc/sys/vm/swappiness` | 1 GiB of 30 GB. Kernel swap support on COS is unverified; the script degrades to `swap skipped`. A file on the stateful ext4 partition should work with `dd`-made (non-sparse) files | Writing the swap file costs I/O on a standard disk (slow, unverified IOPS) |
| zram | Not used | Needs the `zram` module and `zramctl` (`util-linux`); COS kernel config unverified | A file works without either |
| CPU | `--cpus 1.5` | e2-micro sustains 0.5 vCPU of CPU in total over time and bursts to 2; the cap keeps the host responsive during a burst | Heavy jobs will be slow; that is the free tier |
| Processes | `--pids-limit 512` | A fork bomb stops at 512 | |
| Open files | `--ulimit nofile=8192:8192` | | |
| Docker log | `--log-driver local --log-opt max-size=10m --log-opt max-file=3` | At most 30 MB per container. The default `json-file` driver has no limit (documented Docker behaviour) | `local` stores compact binary and compresses rotated files |
| Restart policy | `--restart unless-stopped` | Docker backs off up to 1 minute between crash restarts | Survives reboot and crashes; a deliberate `docker stop` stays stopped |
| Stop time | `--stop-timeout 30` | The runner traps SIGTERM (`RUNNER_MANUALLY_TRAP_SIG=1`) | |
| Work directory | Named volume at `/home/runner/_work`; job hooks wipe workspace directories and `/tmp` at job start and end; the start hook frees `_tool` and `_actions` when free disk is under 3 GiB and fails the job under 2 GiB | The volume sits on the boot disk; 2 GiB is a margin for dockerd and the journal | An unbounded disk takes the whole VM down |
| Old images | After a replacement, remove runner images other than the current one | Each image is up to 700 MB unpacked | |
| journald | The script reads `journalctl --disk-usage` and vacuums to 64 MB above that | Whether COS keeps the journal in RAM (`/run/log/journal`, default cap 10 percent of RAM, which would be about 100 MB) or on disk is unverified. Check with `journalctl --disk-usage` and `df /run` | A volatile journal would eat RAM; a persistent one eats disk |
| Idle container RAM | Budget 150 MiB | Unverified (D2) | |
| Image size | Ceilings: 260 MB compressed, 700 MB unpacked | Unverified (D1) | The first build sets the real numbers |

**Free-tier traffic.** 1 GB a month of outbound transfer from North America is free (checked); job uploads (artifacts, caches, pushes) and `docker pull` of nothing leave the VM through that allowance. Image pulls and `git` clones are inbound and not counted. A job that uploads gigabytes costs money. Not capped by this feature.

## D8. Script layout: `runner.sh` separate from `setup.sh`

The VM holds no repository files: CI streams one script over stdin and it runs once. A file cannot "call" another, so the real choice is between adding steps to `setup.sh` and streaming a second script.

| | Steps inside `setup.sh` | Separate `runner.sh`, second session |
|---|-------------------------|--------------------------------------|
| Existing tests | `tests/vm-setup.sh` rules cover it for free | New `tests/vm-runner.sh` copies the structure and prefix rules, trimmed |
| Token exposure | The whole `setup.sh` stream and every run carries the token line | Only the runner session carries it |
| Failure isolation | A pull failure fails the base presetup run | Base presetup finishes first; the runner session fails alone |
| Time budget | One 840 s window for both | Each script has its own; runner window 600 s, job limit stays 20 minutes |
| Size and clarity | `setup.sh` grows toward the 64 KB argument cap | Each file stays small |
| Re-run by hand | Re-runs everything | Owner can stream `runner.sh` alone |
| CI changes | Edit one command line | One more `dilu-gcp-ssh` call in the same step; `repo.sh` still sees two steps |

Chosen: separate. Cost: about 400 lines of structure checks in `tests/vm-runner.sh` are adapted from `tests/vm-setup.sh` (the plan accepts the duplication; a shared helper is a later cleanup if a third VM script appears). Lock `/run/vm-runner.lock`, log `/var/log/vm-runner.log`, output prefix `vm-runner:`, exit 75 when busy, same umask and trap rules as 001.

## D9. Building and publishing the image

- **Where.** A new workflow `.github/workflows/runner-image.yml` on the bare `ubuntu-24.04` runner. A Docker build needs a Docker daemon and BuildKit; dilu-runner has neither and no coreutils. That breaks Principle I for these jobs; the plan proposes constitution 1.3.0 and `tests/repo.sh` rules for them (plan: Constitution Check, Complexity Tracking).
- **Credentials.** `GITHUB_TOKEN` with `packages: write` on the publish job only (GitHub documents `GITHUB_TOKEN` publishing to ghcr.io for a package linked to the repository; not re-read for this plan, unverified). Referenced as `github.token` on the `docker/login-action` password line, not as `secrets.GITHUB_TOKEN`; the constitution amendment says why that token is not a stored secret.
- **Pull requests.** A `build` job builds and smoke-tests with `load: true`, no login, `contents: read`. Triggered only by changes under `images/gh-runner/**` and the workflow file (a path filter is allowed because `tests/` do not depend on it; Principle VII).
- **Main.** A `publish` job on `push` to `main` with the same path filter, plus `workflow_dispatch`. It builds, smoke-tests, pushes, and writes the digest to the job summary. Tags: `sha-<12 hex of the commit>` for people. No `latest` tag: the script pins by digest.
- **Attestations.** `provenance: false` and `sbom: false` keep the pushed manifest a single image rather than an index, so the digest in the summary is the digest `docker pull` resolves (unverified whether either default is on in the pinned build-push action version).
- **Cache.** `type=gha` build cache keyed by the action's default scope; the publish job holds no secret beyond `GITHUB_TOKEN`, so Principle VII's "no cache with live secrets" rule does not apply (the amendment states it).
- **Visibility.** A package first pushed by `GITHUB_TOKEN` is private until its owner changes it, and the REST API has no endpoint for that on a personal account (unverified). The owner makes the package public once in the package settings (open question 4). The `org.opencontainers.image.source` label links the package to the repository so the workflow can keep pushing with `GITHUB_TOKEN`.
- **Pin bump.** After the first publish, and after every image change, a pull request edits the digest in `scripts/vm/runner.sh`. A test checks the format. Automating the bump needs a write token and is out of scope.
- **Platforms.** `linux/amd64` only.
- **Scanning.** Not in v1 (YAGNI); the image has no network listener and a short life of contents. Open risk R6.

## D10. Threat model

The runner repository is private and has one writer, so the assumed attacker is not a stranger with a pull request (the GitHub guidance against self-hosted runners for public repositories is a Non-Goal, checked in "Secure use" docs). The attackers are a poisoned dependency or action, a stolen owner login or token, and a mistake. What each can reach:

| Asset | Reachable by a hostile job? | Control |
|-------|-----------------------------|---------|
| VM root, host files | No: non-root uid, no host mounts except named volumes, `--cap-drop ALL`, `no-new-privileges`, setuid bits stripped, seccomp default | D11 |
| Docker daemon | No socket, no `docker` group, no Docker CLI | D11 |
| GCP identity (metadata, service account token) | No | D6 |
| The PAT | Never on the VM | D4 |
| The registration token | Used by a separate container that exits; never in the runner container | D4 |
| The runner's own credentials | Yes (same uid), grants impersonating the runner for this repository only | Accepted; runbook Q8 deletes them |
| Other jobs' files | Wiped by hooks; a job can leave a background process until the container is replaced | Hooks, `pids-limit`, container restart on update |
| Disk, CPU, memory | Can exhaust its share | Limits, hooks, restart policy |
| Network egress | Open; can cost money past 1 GB a month | Not controlled (R4) |
| Host SSH on the bridge gateway | Reachable, needs a credential | R5 |
| The VM's other tenants (VPC peers) | By VPC firewall | Out of scope |

## D11. Container flags (all in `runner.sh`)

`docker run -d --name gh-runner --init --restart unless-stopped --memory 640m --memory-swap 1152m --cpus 1.5 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges --stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 -v gh-runner-state:/state -v gh-runner-work:/home/runner/_work --label io.gh-runner.rev=<N> <image>@sha256:<digest>`

- The only mounts are two named volumes: the state volume (registration files, read by the entrypoint) and the work volume. The state volume is mounted for the runner process too, because the entrypoint copies files from it; a hostile job (same uid) could read it. Accepted (D10). A variant that mounts the state volume only in the registration container and copies the files into a tmpfs at start was rejected: the runner rewrites some registration files, and a copy back needs a writable mount again.
- No `--privileged`, `--network host`, `--pid host`, `--ipc host`, device or socket mount. `tests/vm-runner.sh` rejects each by name (AC-007).
- `--read-only` root is a later hardening: the runner writes `.runner`, `.env`, `.path`, `run-helper.sh` and `_diag` in its own directory, so it needs several writable paths. Not in v1.
- Drift detection: the label carries a revision integer bumped in the script whenever the flag set changes; the script compares the label and the image digest before deciding `unchanged`.

## Facts and sources (checked 2026-12-27)

- actions/runner release v2.339.1, published 2026-12-16: linux-x64 tarball 142,750,439 bytes, SHA-256 `54f8...ba11f`; assets for linux-x64 and linux-arm64 only (GitHub API, `releases/latest`).
- Official runner image Dockerfile (`images/Dockerfile` in actions/runner): base `mcr.microsoft.com/dotnet/runtime-deps:8.0-noble`, packages and sudo setup as in D1.
- Runner environment input: `CommandSettings.cs` reads `ACTIONS_RUNNER_INPUT_*`.
- Runner wrapper: `src/Misc/layoutroot/run.sh`.
- GitHub docs "Running scripts before or after a job": the two hook variables; no timeout applied; GitHub recommends ephemeral runners for autoscaling.
- GitHub docs "Self-hosted runners reference": `--disableupdate` requires updating within 63 days; automatic removal after 14 days offline (1 day for ephemeral).
- GitHub REST docs, "Self-hosted runners": registration token endpoint (repository), JIT config endpoint, runner list, a runner-version end-of-life endpoint (new, API version 2026-03-10); the registration-token and JIT-config endpoints need "Administration" repository permission (write) for a fine-grained PAT; a registration token expires after one hour.
- GitHub docs "Secure use of GitHub Actions": self-hosted runners should almost never be used for public repositories.
- COS docs: disks and file system, creating and configuring instances, security, host firewall (D5).
- Google Cloud free tier: one non-preemptible e2-micro, 30 GB-months of standard disk, 1 GB outbound from North America a month, in three US regions.
- Repository facts: `ci.yml` job `vm-setup` (two steps, `DILU_KEYS`, `dilu-gcp-ssh --command ... < scripts/vm/setup.sh`), `tests/repo.sh` rules (every job image is a dilu-runner digest, only `BWS_ACCESS_TOKEN` read as a secret, `vm-setup` exactly two steps), constitution 1.2.0, and the dilu-runner image contents (README of the dilu repository: no `curl` on `PATH`, private curl at `/usr/local/libexec/dilu/curl`).

## Unverified items

| ID | Item | How to check | Blocks |
|----|------|--------------|--------|
| U1 | COS kernel supports `swapon` on a file on `/mnt/stateful_partition`; `mkswap`, `swapon`, `iptables` and coreutils exist on the VM | `command -v swapon mkswap iptables dd flock; swapon --show` in an IAP SSH session | Swap step (degrades), metadata step (blocks) |
| U2 | `DOCKER-USER` exists on the VM's Docker and blocks container traffic to the metadata address | `iptables -S DOCKER-USER`; run a container, curl the metadata address before and after | Metadata step |
| U3 | Docker has swap-limit support in the COS kernel | `docker info` warnings | None (script notes it) |
| U4 | Journal is volatile or persistent, and its current size | `journalctl --disk-usage; df /run` | Journald step |
| U5 | `startup-script` runs after dockerd creates `DOCKER-USER`; boot order | Reboot once and read the boot log | Boot hook (it waits) |
| U6 | The libexec curl in dilu-runner is runnable by uid 1001 and reaches `api.github.com` | One CI step that calls it with `-V` and fetches an unauthenticated URL | CI helper |
| U7 | Idle RSS of the runner container and image sizes | First build and `docker stats` | Budgets (set to ceilings now) |
| U8 | ghcr package visibility cannot be set by API on a personal account | GitHub docs or one `gh api` attempt | Owner step wording |
| U9 | `provenance`/`sbom` defaults in the pinned build-push action; `ADD --checksum` accepted by the pinned BuildKit | First build | Image workflow |
| U10 | Registration files the runner needs across restarts (`.runner`, `.credentials`, `.credentials_rsaparams`, `.env`, `.path`) | Register once in a scratch container, restart, check `Connected` | Entrypoint copy list |
| U11 | The fine-grained PAT lifetime limit on a personal account and the list endpoint's permission need | GitHub token settings page | Quickstart text |
| U12 | A runner job-start hook failure fails the job with its message in the log | One hook that exits 1 | Hooks |
| U13 | The runner needs no `libicu`, `libkrb5` or `liblttng-ust` with invariant globalization on bookworm-slim | Build smoke test runs `bin/Runner.Listener --version` and `config.sh --help` | Image |
