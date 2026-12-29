# Research: a small GitHub Actions runner on a COS e2-micro

Date: 2026-12-27. Nothing here was run on the VM, and no image was built (the planning machine has 1 GB of RAM and no Docker). Facts marked "checked" were read from the cited page or source on this date. Items marked unverified need one command on the VM or one build; plan.md lists the ones that block implementation.

## Decisions at a glance

| # | Question | Decision |
|---|----------|----------|
| D1 | Base image | Runner tarball (checksum-pinned) on digest-pinned `debian:bookworm-slim`, not `ghcr.io/actions/actions-runner`, not Alpine |
| D2 | Runner software settings | Non-root uid, `--disableupdate`, invariant globalization, diagnostics off, root-owned install tree, no `sudo`, no Docker CLI, `Runner.Listener` run directly |
| D3 | Runner mode and registration | Long-running, non-ephemeral, registered once with a one-hour token that CI fetches with the PAT |
| D4 | How the token reaches the VM, and CI-side HTTP | First line of the SSH stream, read by `read`, handed to a one-shot registration container on stdin; CI uses dilu-runner's private curl, the PAT only on a stdin config, unset before SSH |
| D5 | Surviving reboot and crashes on COS | `--restart unless-stopped`; Docker does not start the container when `dockerd` starts, so `boot.sh` (a `startup-script`) installs the firewall rules and then runs `docker start`; no systemd unit |
| D6 | Metadata server, host and VPC | Seven host firewall rules (DNS only to the metadata address), a fail-closed probe at start and at every job, IPv6 checks |
| D7 | Memory, swap, CPU, logs, disk, journald | 256 MiB container with 256 MiB of container swap, 1 CPU, 2 GiB `fallocate` host swap, log caps, unconditional vacuum, `prune -a`, 420 s pull |
| D8 | Script layout | New `scripts/vm/runner.sh`, second SSH session in the same CI step |
| D9 | Image build and publish | Separate workflow, bare hosted runner, `GITHUB_TOKEN`, publish only from `main`, no cache, tested image is the pushed image |
| D10 | Threat model | Table of assets and controls |
| D11 | Container flags | Read-only root, `:ro` state, no capabilities, two volumes, registration container as the one root phase |
| D12 | Scheduled healing run | A weekly `schedule:` on the existing `ci.yml`; the `vm-setup` run heals the runner and fails when a runner release newer than the pin has been out more than 45 days |
| D13 | Dependabot | Three lines, `github-actions` only |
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
| Run as a non-root uid (10001) | Avoids `RUNNER_ALLOW_RUNASROOT` in the run container; `config.sh` refuses to run as root unless that variable is set (documented runner behaviour, unverified here: a grep of `Constants.cs` did not find the name). The install tree is root-owned and not writable by that uid | Decided. Only the one-shot registration container sets the variable (D11) |
| `config.sh --disableupdate` | The runner never downloads and swaps itself. Self-update needs a writable install tree, which is exactly what a job must not get (security B3: a job that can write `run.sh`, `Runner.Listener` or `.env` persists across jobs, restarts and workflow deletion) | Decided. Cost: GitHub requires an update within 63 days of a newer release (checked, docs "Self-hosted runners reference", 2026-12-27); the weekly scheduled run (D12) fails when a release newer than the pin has been out for 45 days, and the owner bumps the version and checksum in the Dockerfile |
| `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` | No ICU load | Decided. Effect on RAM unverified |
| `DOTNET_EnableDiagnostics=0` | No diagnostics IPC thread or `/tmp` pipe files | Decided (documented .NET switch). Saving unverified |
| `DOTNET_gcServer=0`, `DOTNET_gcConcurrent=0` | Workstation GC without a background GC thread | Decided; measure idle RSS with and without before keeping `gcConcurrent` |
| .NET heap limit | When a container memory limit is set the runtime defaults its heap hard limit to a fraction of it (documented behaviour, unverified for .NET 8 on cgroup v2), so no manual `GCHeapHardLimit` | Decided: none |
| `ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1` | Logs go to `docker logs` (bounded by the log driver) instead of `_diag` files. Set by the official image | Decided. `RUNNER_MANUALLY_TRAP_SIG` is dropped with `run.sh` (U-G) |
| `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `..._JOB_COMPLETED` | Run a cleanup script around each job (checked: docs "Running scripts before or after a job"; no timeout is applied, so the scripts add their own) | Decided |
| Ephemeral flag | Not used (D3) | Decided |
| `run.sh` vs `Runner.Listener run` | `run.sh` loops, copies `run-helper.sh.template` into the runner directory on every iteration, and exits 0 on a normal stop (checked, `src/Misc/layoutroot/run.sh`). With a root-owned install tree (D11) that copy fails | Decided: the entrypoint execs `bin/Runner.Listener run` directly. With `--disableupdate` the wrapper's restart loop has no job. SIGTERM handling without the wrapper is unverified (U-G) |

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

**CI side.** In the `vm-setup` step, CI first checks that the repository is private and is not this one (D4, below). Then it calls `GET /repos/{repo}/actions/runners` with the PAT and looks for a runner named `gce-e2micro` with `"status":"online"`. If it finds one, the token line is empty. If not, CI calls `POST /repos/{repo}/actions/runners/registration-token` (checked: needs the fine-grained permission "Administration" repository write; the token expires after one hour) and takes `token` from the JSON with a bash regex. It masks the value with `::add-mask::` before anything else. The PAT lives 90 days (security R-PAT; a fine-grained PAT with Administration write can delete the repository, flip its visibility, add collaborators and deploy keys and change branch protection, and GitHub offers no narrower permission for runner endpoints on a personal account). The list call needs the same fine-grained permission set (checked: "Administration" read or write for the list endpoint, unverified for read-only).

**Transport.** The token travels as the first line of the SSH stream, followed by the repository (`owner/name`) and then the script. The remote command is static text:

`sudo timeout -k 10 900 bash -c 'set +x; IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'`

- Nothing secret is in an argument list or in sudo's log line. The 001 form `bash -c "$(cat)"` expands the script on the remote shell before `sudo` runs, so sudo logs the whole script; the new form logs only the static wrapper text (journal contents unverified).
- The token sits in the environment of one root process for the length of the session. The script reads it into a shell variable, `unset`s the environment copy and feeds the registration container through its standard input (`docker run -i`, one `read` in the entrypoint). It never goes into `docker run -e`, so `docker inspect` cannot show it.
- If the session drops before the script reads the lines, nothing was stored.

**Not chosen.** (a) PAT as the first line, VM fetches the token: the PAT would sit in VM memory and in any crash dump; rejected by the owner's rule. (b) Token as `--command` argument: lands in `ps`, sudo's log and the IAP session metadata; `tests/repo.sh` fails if the token variable appears inside a `--command` string. (c) Writing the token to a file on the VM: rejected by FR-007.

**Registration container output.** `config.sh` can print the runner repository URL. The registration container's output goes to `/dev/null` on success and is reduced to a fixed line on failure, so `/var/log/vm-runner.log` (root only, mode 600) holds no repository name. Whether COS log shipping reads that file is unverified (U-D).

**Repository check.** Before any runner call the helper does `GET /repos/{repo}` and requires `"private": true`; it also refuses a repository equal to `GITHUB_REPOSITORY` (the infra repository). A runner on a public repository would run fork pull request code on the VM (GitHub's own guidance, checked), and the owner flipping visibility once by mistake would otherwise go unnoticed until the next incident. The call needs only Metadata read, which the PAT has.

**CI-side HTTP client.** dilu-runner has no `curl` on `PATH`; it has a private static HTTPS-only curl at `/usr/local/libexec/dilu/curl`, mode 0755 (checked: dilu `Dockerfile` installs it with `install -m 0755`; the README says only `dilu-env` uses it). The plan calls that path from a helper script. The PAT goes in through a curl config read from stdin (`printf 'header = "Authorization: Bearer %s"\n' "$pat" | curl -K - ...`), so it is never in the argument list; the PAT is first checked against `^[A-Za-z0-9_]{20,255}$` so a quote or newline cannot inject a config directive. Curl runs with `--proto =https`, `--noproxy '*'`, no `-L`, no `-v` and no `--trace`, so the `Authorization` header can reach only `api.github.com`. Responses are captured into a variable with `-w` for the HTTP status and never printed. `dilu-env` puts every loaded key in the environment of the whole step, so the step copies the PAT into a plain variable, unsets the exported one before `dilu-gcp-ssh` starts, and passes it back only to the helper calls that need it. `::add-mask::` masks an exact string only: no transformed form of the token (URL-encoded, base64, truncated) is ever logged. Alternative if the owner prefers a supported interface: a `dilu-gh-runner-token` helper in the dilu repository (open question 3).

## D5. COS facts and reboot survival

Sources: Google Cloud, Container-Optimized OS docs, "Disks and file system overview", "Creating and configuring instances", "Security", "Configuring the host firewall" (all checked 2026-12-27).

| Fact | Source | Consequence |
|------|--------|-------------|
| Root `/` is read-only and executable; `/home` and `/var` are writable, non-executable, stateful, mounted from `/mnt/stateful_partition` | Disks and file system | Nothing run from `/home` or `/var` directly; a bind mount of a `/var` path into a container is non-executable inside it |
| `/var/lib/docker`, `/var/lib/google`, `/var/lib/toolbox` are writable, executable, stateful | same | Docker named volumes (stored in `/var/lib/docker/volumes`) are executable. Use named volumes for the work directory, not a bind mount from `/var` or `/mnt/stateful_partition` |
| `/etc`, `/tmp`, `/var/lib/cloud` and `/mnt/disks` are tmpfs: writable, not persistent | same | A systemd unit written to `/etc` is gone after reboot |
| "cloud-init modules such as `write_files` and `runcmd` ... are run on every boot on Container-Optimized OS"; `systemctl enable` does not persist, `systemctl start` is the substitute | Creating and configuring instances | A unit can be recreated each boot, but only by cloud-init user-data (instance metadata) |
| A `startup-script` metadata key runs at boot | Creating and configuring instances | Gives the boot hook a home without cloud-init |
| iptables rules "will not persist across reboots" | Configuring the host firewall | The firewall rules need the boot hook or the script to re-add them |
| Default host firewall drops incoming TCP and UDP except SSH on port 22 | Security | A container is not reachable from outside; the host's port 22 is reachable from containers until rule 7 (D6) |
| `startup-script` ordering against `docker.service` is not documented | devops review (not found in docs) | `boot.sh` waits for the chain; it never assumes the order (U-J) |

**Decision.** The container runs with `--restart unless-stopped` (lead's decision after review round 4; the earlier drafts used `--restart no`, then `on-failure:5`, whose lifetime budget of five restarts that Docker never resets ran out after a few listener kills). `unless-stopped` has no budget: a crash of the listener at run time is retried by Docker, and a container stopped by `docker stop` stays stopped. Docker also restarts the container when `dockerd` starts, before the `startup-script` has installed the firewall rules. That boot window is closed by the entrypoint probe, which fails closed (exit 1, no listener) until the rules exist, so the container keeps retrying behind it; `boot.sh` then installs the rules under the firewall lock, stopping and starting the container around the rebuild, and starts it itself. If the hook is missing, the runner comes up on its own once the rules exist, which the next scheduled or `main` run creates. There is still no systemd unit and no `/etc` file.

**Limits of `unless-stopped`, stated.** (1) A container that keeps failing its probe restarts in a loop, each attempt waiting up to 30 s for egress; that costs CPU, bounded by the one VM. (2) A container stopped on purpose (the failure paths of `runner.sh`, a rule rebuild) stays stopped until a run or `boot.sh` starts it, also across a `dockerd` restart. (3) An exit code of 0 restarts it too, so a clean exit of the listener does not leave the container down. Each restart runs the entrypoint again, including the probe and the work-volume wipe, so a restart after the firewall rules vanished fails closed.

What the hook does, in order: wait for Docker and `DOCKER-USER`, install the rules (D6), activate the swap file, write swappiness, start the container only when the rules are confirmed present. `boot.sh` lives in the instance's `startup-script` metadata as text, not as a URL, so no second supply path exists (a bucket or raw URL someone else can overwrite would run as root at every boot). Anyone with `compute.instances.setMetadata` on the VM is root, so the owner confirms the CI deploy account does not hold it (quickstart).

Cloud-init user-data was considered: it can also recreate a unit, but it is a metadata key the owner must set too, and the unit would duplicate what `docker start` does. Rejected as more machinery for the same owner step.

**Boot order.** `startup-script` can run before dockerd has created `DOCKER-USER` (the docs do not order them). The boot hook waits up to 120 seconds for the chain, then gives up without starting the container and exits 0.

**Crash recovery.** A listener crash or OOM kill is retried by Docker up to 5 times (limits above). What it does not cover (counter exhausted, `dockerd` restarted) stays stopped until the next scheduled or `main` run starts it. Live check Q11 kills the listener and watches it return with the firewall rules unchanged.

**Docker client config.** COS root's home is not guaranteed writable or empty. The script sets `DOCKER_CONFIG` to a directory under `/var/lib/vm-runner` so the anonymous pull neither depends on nor changes the host's registry credentials (unverified whether COS needs this; harmless).

## D6. Blocking the metadata server, the host and the VPC from jobs

On GCE the metadata server answers on `169.254.169.254` and is also the VM's DNS resolver (documented for Compute Engine, unverified for the COS default `resolv.conf`). A container that can reach it can read instance metadata (including any `startup-script` or `ssh-keys` values) and request an access token for the VM's service account. A container can also reach the Docker bridge gateway, so the host's sshd, and any VPC peer through the default network's `default-allow-internal` rule (security R-NET).

| # | Option | Works on COS | Reboot | DNS | Verdict |
|---|--------|--------------|--------|-----|---------|
| 6a | Host rules in `DOCKER-USER` and `INPUT`: accept DNS to the metadata address, reject everything else on it, reject the RFC 1918 ranges, reject new connections from `docker0` to the host | `iptables` is on COS (docs show `sudo iptables -L`); `DOCKER-USER` exists on dockerd (unverified chain name and backend, U2, U15) | Lost; re-added by the boot hook and by each CI run | Kept by the first two rules | Chosen |
| 6b | In-container blackhole route plus dropped capabilities | Needs `iproute2`, `setpriv`, a root start phase and `NET_ADMIN` for a moment | Persists with the container | Breaks DNS if containers use the metadata resolver | Rejected |
| 6c | Container `--dns` to public resolvers plus 6b | Works | Persists | Depends on a third-party resolver | Rejected: more moving parts |
| 6d | Turn the metadata server off, or give the VM no service account | No: the guest agent, OS Login and IAP SSH (feature 001) use the metadata server | n/a | n/a | Rejected |
| 6e | `--network none` | Jobs lose the network | n/a | n/a | Rejected |
| 6f | Require the header `Metadata-Flavor: Google` | Always set by an attacker | n/a | n/a | Not a control |

**The base rules.** All with `-i docker0` (traffic from the default bridge) except the last: (1) accept UDP 53 to `169.254.169.254`; (2) accept TCP 53 to it; (3) reject everything else to it, so a future port on that address (NTP, HTTPS) needs no plan change; (4) to (6) reject the three RFC 1918 blocks (10/8, 172.16/12, 192.168/16); (7) in `INPUT`, reject `NEW` connections from `docker0`, which covers the host's own listeners. Container DNS goes to the metadata resolver (rules 1 and 2), not to the host, so rule 7 does not break it (U15 verifies; the isolation step resolves a name every run).

**TCP reset.** A live run showed that the default ICMP refusal of rules 3 and 7 never reaches the container: the connect hung while the rule counted the packet. Each reject is therefore preceded by a `-p tcp` twin with `--reject-with tcp-reset`, fourteen rules in all. The cause of the lost ICMP is not known.

**Applying them.** `runner.sh` and `boot.sh` carry the same text. Each rule is checked with `iptables -C`; if any is missing, the step deletes the present ones and inserts all fourteen in order, so a half-applied set cannot leave the reject rule above the accept rules. Non-empty chains are not flushed unless Docker confirms the runner is stopped or absent.

**Tailscale.** A fifteenth rule, `-i docker0 -o tailscale0 -j DROP` in the mangle `FORWARD` chain, does not depend on filter chain order: `tailscaled` re-inserts `ts-forward`, which accepts `-o tailscale0`, above `DOCKER-USER` at every start, and mangle is traversed first. Not yet verified on the VM.

**Container DNS (MagicDNS).** The host joins Tailscale with `--accept-dns=true`, so its resolver list holds MagicDNS at `100.100.100.100`, and Docker copies that list into a container started without `--dns`. Lookups worked only because `ts-forward` accepted `docker0` to `tailscale0`, which was the leak itself; with the mangle drop in place the runner's probe failed with `dns 124`. Every container `runner.sh` runs now gets `--dns 169.254.169.254`, the GCP metadata resolver that rules 1 and 2 accept. The host keeps `--accept-dns`: `feiyi` may rely on MagicDNS. The runner container therefore cannot resolve tailnet names. `--dns-search .` goes with it: Docker otherwise copies the host's search domains, the tailnet name among them, into the container's `resolv.conf`, where a job could read it.

**Fail closed.** The probe (`probe.sh`) first waits for general egress (`getent hosts github.com` resolves), retrying for about 30 s so a boot with a slow network does not fail the container for nothing (critic M8). Then it makes one strict check: a TCP connect to the metadata address on port 80 must be refused within 1 second. A successful connect, a timeout and an unreachable network after the 30 s all fail it. It runs in the entrypoint and at the start of every job through the job-start hook, so a rule lost at runtime (a Docker restart that rebuilds chains, a manual flush) stops the next job at its first step instead of running it exposed (security B2). `/dev/tcp` works because the image runs real bash.

**IPv6.** GCP's metadata server also has an IPv6 address, `fd20:ce::254`. Docker's default bridge has no IPv6, so the path is closed today. The isolation step asserts it each run with two one-line checks inside the container: no global or unique-local address in `/proc/net/if_inet6`, and a connect to `fd20:ce::254` port 80 does not succeed. (The earlier third check, `docker network inspect bridge`, is dropped: the first check already proves the container has no IPv6 address.) If IPv6 is ever enabled, every rule needs an `ip6tables` twin first.

**`docker0` only.** The rules match `-i docker0`, the default bridge. A container on another bridge (`br-<id>`) is not covered, so the script passes no `--network` flag and `tests/vm-runner.sh` rejects one (invariant I8). The isolation step does not check the bridge name; the test of the argv does.

**Not covered.** Egress to the internet stays open (R4). A kernel or runc escape (R1).

## D7. Resource budget for a 1 GB machine

Assumptions: e2-micro has 2 shared vCPUs burstable to a 25 percent sustained share per vCPU and 1 GiB of RAM; the free tier gives 30 GB of standard disk (Google Cloud free tier page, checked). The devops review puts the sustained throughput of a 30 GB standard persistent disk near 3.6 MB/s (published per-GB baseline of 0.12 MB/s, not re-checked here, U-I). Memory numbers other than the ones set by flags are unverified until measured on the VM.

**Host memory estimate (devops review, unverified).** Kernel and page tables 60 to 100 MiB; systemd, journald and udev 40 to 60; dockerd and containerd 90 to 140; guest agent and OS Login 30 to 60; sshd and an IAP session 15 to 40, transient. Host total about 250 to 400 MiB of roughly 970 usable. `Runner.Listener` idle 60 to 120 MiB; `Runner.Worker`, a `node` action and `git` during a job 150 to 350 MiB.

| Item | Setting | Numbers | Why |
|------|---------|---------|-----|
| Container memory | `--memory 512m` | Leaves about 450 MiB for the host, at the high end of its estimate with room. Final rule: limit = `MemTotal` minus the host's steady use (`MemTotal - MemAvailable` after a day, with an SSH session open) minus 150 MiB, measured and recorded in this file. Budgets: 250 MiB available with the runner idle, 100 MiB available with a checkout-sized job running | The limit turns a runaway job into a dead container, not a stalled VM. A cgroup OOM kills the container's biggest process; dockerd has a low OOM score |
| Container swap | `--memory 256m --memory-swap 512m` (256 MiB of RAM plus 256 MiB of swap) | On cgroup v2 Docker sets `memory.swap.max` to the difference, and equal values would disable swap (documented behaviour, unverified for COS, U3) | The 256 MiB cap keeps a swap storm through a 3.6 MB/s disk from stalling dockerd, the journal and the SSH path CI deploys through |
| Host swap | 2 GiB file at `/mnt/stateful_partition/swapfile`, made with `fallocate -l 2048M`, built at `swapfile.new` and moved into place once active, mode 600, `mkswap`, `swapon`; `vm.swappiness=20` written to `/proc/sys/vm/swappiness` | Safety net for the host only. `dd` would take minutes on this disk; `fallocate` is instant on ext4. If `swapon` rejects the file ("swapfile has holes"), the script retries once with a `dd`-made file. Kernel swap support on COS is unverified (U1, U-H); failure prints `swap skipped` | Kernel and daemons survive a short peak |
| zram | Not used | Needs the `zram` module and `zramctl`; COS kernel config unverified | A file needs neither |
| CPU | `--cpus 1` | e2-micro sustains 0.25 vCPU per vCPU; after the burst credits end the hypervisor throttles the whole VM, sshd and dockerd included, whatever the cap says. On a 2-vCPU machine `--cpus 1` leaves one vCPU for the host while credits last; a 1.5 cap does not help once they run out | Jobs will be slow; that is the free tier |
| Processes | `--pids-limit 512` | A fork bomb stops at 512 | |
| Open files | `--ulimit nofile=8192:8192` | | |
| Docker log | `--log-driver local --log-opt max-size=10m --log-opt max-file=3` | At most 30 MB per container. The default `json-file` driver has no limit (documented Docker behaviour) | `local` stores compact binary and compresses rotated files |
| Restart policy | `--restart unless-stopped` | See D5: a crashed listener comes back up to 5 times; a reboot or a `dockerd` restart does not start it (the boot hook or the next run does) | Crash recovery without the boot race |
| Stop time | `--stop-timeout 30` | The listener handles SIGTERM (U-G) | |
| Work directory | Named volume at `/home/runner/_work`; hooks wipe workspace directories and `/tmp` at job start and end; the start hook frees `_tool` and `_actions` when free disk is under 3 GiB and fails the job under 2 GiB | The volume sits on the boot disk; 2 GiB is a margin for dockerd and the journal | An unbounded disk takes the whole VM down. Every self-hosted job has `timeout-minutes` of 20 or less so a stuck job cannot fill the disk over six hours (devops B2) |
| Old images | `docker image prune -a -f` after the container is up | Each image is up to 700 MB unpacked; only the running one remains | Simpler than a per-image loop |
| journald | `journalctl --vacuum-size=64M` every run | Works on volatile and persistent journals and reports `freed 0B` when nothing is over, so no parsing of `--disk-usage` is needed. Whether COS keeps the journal in RAM (`/run/log/journal`, default cap 10 percent of RAM) or on disk is unverified (U4). The vacuum cannot be made permanent (`/etc` is tmpfs), so the CI run is the native route | A volatile journal would eat RAM; a persistent one eats disk |
| `vm-runner.log` | Truncated at the start of a run when over 1 MiB | The file appends on every run and nothing rotates it | Bounded growth |
| Image pull | `timeout 420`; remote session `timeout 900` | About 700 MB unpacked at 3.6 MB/s is up to 200 s; 420 s leaves 2x margin. Swap creation, pull and the 20 s health wait must fit 900 s | A short timeout fails the first deploy |
| Idle container RAM | Budget 150 MiB | Unverified (D2) | |
| Image size | Ceilings: 260 MB compressed, 700 MB unpacked | Unverified (D1) | The first build sets the real numbers |
| Disk report | One `vm-runner: df <GiB free>` line per run | | A trend shows in CI logs |

**Free-tier traffic.** 1 GB a month of outbound transfer from North America is free (checked); job uploads (artifacts, caches, pushes) leave the VM through that allowance. Image pulls and `git` clones are inbound and not counted. A job that uploads gigabytes costs money. Not capped by this feature; a billing budget alert on the project is the owner's control.
## D8. Script layout: `runner.sh` separate from `setup.sh`

The VM holds no repository files: CI streams one script over stdin and it runs once. A file cannot "call" another, so the real choice is between adding steps to `setup.sh` and streaming a second script.

| | Steps inside `setup.sh` | Separate `runner.sh`, second session |
|---|-------------------------|--------------------------------------|
| Existing tests | `tests/vm-setup.sh` rules cover it for free | New `tests/vm-runner.sh` copies the structure and prefix rules, trimmed |
| Token exposure | The whole `setup.sh` stream and every run carries the token line | Only the runner session carries it |
| Failure isolation | A pull failure fails the base presetup run | Base presetup finishes first; the runner session fails alone |
| Time budget | One 840 s window for both | Each script has its own; runner window 900 s, job limit stays 20 minutes |
| Size and clarity | `setup.sh` grows toward the 64 KB argument cap | Each file stays small |
| Re-run by hand | Re-runs everything | Owner can stream `runner.sh` alone |
| CI changes | Edit one command line | One more `dilu-gcp-ssh` call in the same step; `repo.sh` still sees two steps |

Chosen: separate. Cost: about 400 lines of structure checks in `tests/vm-runner.sh` are adapted from `tests/vm-setup.sh` (the plan accepts the duplication; a shared helper is a later cleanup if a third VM script appears). Lock `/run/vm-runner.lock`, log `/var/log/vm-runner.log`, output prefix `vm-runner:`, exit 75 when busy, same umask and trap rules as 001.

## D9. Building and publishing the image

- **Where.** A new workflow `.github/workflows/runner-image.yml` on the bare `ubuntu-24.04` runner. A Docker build needs a Docker daemon and BuildKit; dilu-runner has neither and no coreutils. That breaks Principle I for these jobs; the plan proposes constitution 1.3.0 and `tests/repo.sh` rules for them (plan: Constitution Check, Complexity Tracking).
- **Credentials.** `GITHUB_TOKEN` with `packages: write` on the publish job only (GitHub documents `GITHUB_TOKEN` publishing to ghcr.io for a package linked to the repository; not re-read for this plan, unverified). Referenced as `github.token` on the `docker/login-action` password line, not as `secrets.GITHUB_TOKEN`; the constitution amendment says why that token is not a stored secret. Every checkout sets `persist-credentials: false`.
- **Pull requests.** A `build` job builds and smoke-tests with `load: true`, no login, `contents: read`. Triggered only by changes under `images/gh-runner/**` and the workflow file (a path filter is allowed because `tests/` do not depend on it; Principle VII).
- **Main only.** A `publish` job runs on `push` to `branches: [main]` with the same path filter, plus `workflow_dispatch`. A job-level `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'` stops a dispatch from another branch (security B4: `workflow_dispatch` accepts any ref). `tests/repo.sh` asserts both the filter and the guard. The job builds once with `load: true`, smoke-tests the loaded image with `--network none` and no volume, logs in, then `docker tag`s and `docker push`es that same image, so the pushed image is the tested one even though the apt layer is not version-pinned (devops 3). Tags: `sha-<12 hex of the commit>` for people. No `latest` tag: the script pins by digest. The digest comes from the push output.
- **Attestations.** `provenance: false` keeps the loaded image a single manifest, so the digest in the summary is the digest `docker pull` resolves (unverified whether the default is on in the pinned build-push action version). This removes the only machine-checkable link between a digest and a commit. The alternative, `actions/attest-build-provenance`, needs `id-token: write` and `attestations: write`, which `tests/repo.sh` rejects (no `id-token` permission is allowed anywhere in this repository). Recorded as a trade-off, not an oversight.
- **Cache.** None. The build takes under a minute (one `apt-get` and a 143 MB download), and a poisoned cache entry from an earlier job could reach a published image (devops 3, security). `tests/repo.sh` rejects `cache-from`, `cache-to` and `type=gha` in the image workflow.
- **Visibility and access.** A package first pushed by `GITHUB_TOKEN` is private until its owner changes it, and the REST API has no endpoint for that on a personal account (unverified). The owner makes the package public once in the package settings (open question 4) and, in the same settings page, limits "Manage Actions access" to this repository with the Write role and nobody else. The `org.opencontainers.image.source` label links the package to the repository so the workflow can keep pushing with `GITHUB_TOKEN`. The owner also confirms no personal token with `write:packages` exists.
- **Pin bump.** After the first publish, and after every image change, a pull request edits the digest in `scripts/vm/runner.sh`. A test checks the format. The pull request names the previous digest (rollback is a revert to it) and the checklist line "this digest is in the summary of a `publish` run on `main` for the commit in its tag". Automating the bump needs a write token and is out of scope.
- **Platforms.** `linux/amd64` only.
- **Scanning.** Not in v1 (YAGNI); the image has no network listener. Open risk R6.
- **Dependabot.** D13 (action SHA pins only).
- **Smoke test is the Dockerfile's test.** Instead of grep-style mutation tests on the Dockerfile and the shell scripts (critic M11b), the smoke step runs the loaded image with `--network none` and checks behaviour: `id -u` is 10001; `sudo` and `docker` are absent; no setuid file remains (`find / -xdev -perm /6000`); the install tree is not writable by 10001; no `.env` and no `.path`; the three state symlinks exist; `Runner.Listener --version` and `config.sh --help` run (also under `--read-only` with the tmpfs mounts); `entrypoint run` exits 1 (no egress, so the probe fails closed); `entrypoint register` with a malformed token on stdin exits 2 without echoing it; an unknown mode exits 2; and the hooks work against a fake tree: a tmpfs mounted at `/home/runner/_work` holds a fake workspace, `_tool`, `_actions` and `_home` directories and a stray background process of the runner user, and after `clean.sh` and `job-completed.sh` the workspace and the stray process are gone while `_tool` and `_actions` remain and `_home` is empty (critic M4). `tests/image.sh` keeps text checks only for the digest pins (both `FROM` lines and the tarball `--checksum`) and the final `USER` line.

## D10. Threat model

The runner repository is private and has one writer, so the assumed attacker is not a stranger with a pull request (the GitHub guidance against self-hosted runners for public repositories is a Non-Goal, checked in "Secure use" docs, and the helper enforces "private" on every run). The attackers are a poisoned dependency or action, a stolen owner login or token, and a mistake. What each can reach:

| Asset | Reachable by a hostile job? | Control |
|-------|-----------------------------|---------|
| VM root, host files | No: non-root uid, only two named volumes, `--cap-drop ALL`, `no-new-privileges`, setuid bits stripped, seccomp default, `--read-only` | D11 |
| Docker daemon | No socket, no `docker` group, no Docker CLI | D11 |
| GCP identity (metadata, service account token) | No: the firewall refuses the metadata address except DNS, the probe fails closed, and the owner checks that the VM's service account is not the default compute account | D6, quickstart |
| The PAT | Never on the VM; unset from the CI step environment before any SSH call | D4 |
| The registration token | Used by a separate container that exits; never in the runner container | D4 |
| The runner's own credentials | Readable (same uid), grant impersonating the runner for this repository only; not writable | Accepted; runbook Q8 deletes them (R1) |
| The runner's code, hooks and environment | No: root-owned tree, hook paths from the image `ENV`, no `.env`, state read-only | D11 |
| Other jobs' files and processes | Workspaces and `/tmp` wiped at job start and end; stray processes of the runner user killed at job end | Hooks |
| Disk, CPU, memory | Can exhaust its share | Limits, hooks, the scheduled run |
| Network egress | Open; can cost money past 1 GB a month | Not controlled (R4) |
| Host listeners (sshd) and VPC peers | No: firewall rules 4 to 7 | D6 |
| IPv6 | Closed while Docker has no IPv6; checked each run | D6, isolation step |
| `BWS_ACCESS_TOKEN` | Not reachable from a branch workflow once it lives in the `vm` environment | Owner step (security B1) |

## D11. Container flags (all in `runner.sh`)

Run container: `docker run -d --name gh-runner --init --restart unless-stopped --memory 256m --memory-swap 512m --cpus 1 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges --ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=64m --tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 -e HOME=/home/runner/_work/_home --stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 -v gh-runner-state:/state:ro -v gh-runner-work:/home/runner/_work --label io.gh-runner.rev=<N> <image>@sha256:<digest>` (no `--network` flag: the default bridge, which the firewall rules match)

- Two named volumes only. The state volume is read-only for the runner; only the one-shot registration container mounts it read-write (security B3). A job can still read the runner's registration files (same uid, accepted, D10) but cannot change them or the runner code.
- The install tree under `/home/runner` is root-owned and not writable by uid 10001. Its three registration files are root-owned symlinks into `/state`. The image has no `.env` and no `.path`, and the run container never creates them, so a job cannot make the runner load an environment file or a replaced hook path. `Runner.Listener` is executed directly because `run.sh` copies a file into the install tree on every loop (U-G).
- **Registration (critic M1).** `docker run --rm -i --user 0 -e RUNNER_ALLOW_RUNASROOT=1 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --memory 256m --pids-limit 128 -v gh-runner-state:/state <image> register`. It lives a few seconds and takes the token on stdin. It first removes the three symlinks, so `config.sh` writes real files into the container's own layer (no write through a dangling link, which is untested). It then copies the three files into `/state`, sets mode 0400 and the runner uid as owner, and exits; the layer, with its `.env` and `.path`, is discarded. Whether the run container then starts from symlinks to those copies is U-B, a blocking item.
- `HOME` is `/home/runner/_work/_home` on the work volume (critic M10), so the root stays read-only without a home tmpfs. `clean.sh` empties it at every job start, so a planted `.gitconfig` does not carry from one job to the next.
- `--restart unless-stopped`: see D5 for what it does and does not cover. `boot.sh` runs `docker start gh-runner` after the rules are in place; each run starts a stopped container.
- `--read-only` with two tmpfs mounts (`/tmp` 64 MiB, `_diag` 16 MiB) counts toward the 256 MiB limit. The writable set is `_work` (a volume, including `_home`), `/tmp` and `_diag`. A job that writes elsewhere fails by design (U-F, plan R12).
- No `--privileged`, `--network` of any kind, `--pid host`, `--ipc host`, device or socket mount, `--cap-add`, unconfined seccomp or AppArmor, `:rw` state mount or restart policy other than `unless-stopped`. `tests/vm-runner.sh` rejects each by name (AC-007).
- Drift detection: the label carries a revision integer (`CONFIG_REV`, bumped in the script whenever the flag set changes, including this policy change) and the script also compares the live container's restart policy (`unless-stopped` and 0) with `docker inspect`, so a container created under the old policy is replaced on the next run.
- Replacement keeps the old container: stop, rename to `gh-runner-old`, run the new one, remove the old one. A failure in between restores it (ERR trap). The idle check (`docker top` shows no `Runner.Worker`) races with job assignment: a job assigned between the check and `docker stop` is interrupted, and GitHub reports it failed or requeues it (unverified). The window is seconds; the plan accepts it.
## D12. The scheduled healing run and the runner-version cutoff

`--disableupdate` is kept (D2). GitHub requires an update within 63 days of a newer release (checked), after which the service may stop assigning jobs while the runner still shows online. Devops B1 offered two closes: allow self-update, or monitor. Self-update is rejected because the read-only, root-owned install tree (D11) cannot update itself, and a tree a job can write is the foothold security B3 removes.

The monitor is the existing pipeline, not a second one. `ci.yml` gets a weekly `schedule:` trigger, and the `vm-setup` job's guard becomes `(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'`. A scheduled run does what a push run does: the helper confirms the repository is private, finds out whether the runner is `online`, hands over a registration token only if not, `setup.sh` and `runner.sh` run (starting a stopped container, re-registering a deleted runner), and the `online` poll proves it. So the scheduled run heals as well as reports (devops B2). There is no second workflow, no second job holding the Bitwarden token and no second machine account (this removes the critic's findings on the watcher).

**The version check.** On a scheduled run only (`GITHUB_EVENT_NAME` is `schedule`), the helper's `token` mode also calls `GET /repos/actions/runner/releases?per_page=10` (public, no PAT sent), skips drafts and prereleases, takes the oldest release that is newer than the pin, and exits 27 when `now - published_at` is over 45 days. The pin is the `ARG RUNNER_VERSION=` line of the Dockerfile. Cases: the pin is the newest release, so nothing newer exists and the check passes; the pin is not among the 10 newest, so the oldest listed release is newer than the pin and the same age rule applies (a pin that old is certainly late); no release newer than the pin is older than 45 days, so it passes. The 45 days leave 18 days before GitHub's 63-day cutoff. The helper prints the token line first and exits 27 afterwards, and the CI step defers that failure until the runner session and the `online` poll have finished, so the run heals first and then fails; the failed run's email is the reminder. It opens no issue (that needs `issues: write`), writes no artifact and never publishes.

The release list is parsed with bash regex over the JSON text: per release, `"tag_name"`, `"prerelease"` and `"published_at"` in that order, with whitespace tolerated around the colons (U-K: field order and the absence of `published_at` inside asset objects).

**Risk: GitHub disables scheduled workflows in public repositories after 60 days without repository activity** (documented GitHub behaviour, not re-read for this plan, unverified). A quiet repository then loses its healing run without notice. Controls: any push to `main` counts as activity and restarts the clock; the quickstart has a re-enable note ("Actions tab, `ci`, Enable workflow") and the runbook a line to check the schedule; plan R11.

**Rebuild cadence.** The image's apt packages are not version-pinned (D1), so they freeze at build time. The 45-day reminder doubles as the rebuild cadence: a runner-version bump rebuilds the apt layer, and the owner bumps the base-image digest by hand in the same pull request. Both end in the same two pull requests (image, then the digest in `runner.sh`).

## D13. Dependabot

A three-line `.github/dependabot.yml` in flow style covers the `github-actions` ecosystem at `/` (bumps the SHA pins and keeps the version comment). The `docker` ecosystem is not used: the base digest moves by hand with the runner version (D12), and a weekly bump pull request for it only adds a publish run with no digest bump to follow. Dependabot cannot bump `RUNNER_VERSION` and its checksum, which sit in `ARG` lines, or the digest in `runner.sh`. `tests/repo.sh` reads only `.github/workflows/`, so the flow-style form does not trip its fail-closed YAML rule. Dependabot pull requests run the `test` job with the restricted token that applies to pull requests; they hold no secret.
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
- Reviews folded in on 2026-12-27: [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md). Their primary sources: Docker packet-filtering docs (`DOCKER-USER` is processed before Docker's forward rules, checked by the devops reviewer), COS host firewall and startup-script pages, GKE node swap page (swap on COS nodes, not read in full), GitHub docs on `--disableupdate` and the 63-day rule (checked). The devops figures for standard persistent disk throughput and for memory use are estimates (U-I, D7).
- Constitution check for the scheduled trigger and the image jobs: `.specify/memory/constitution.md` 1.2.0 Principles I, II, V, VI, VII (plan, Constitution Check).

## Unverified items

| ID | Item | How to check | Blocks |
|----|------|--------------|--------|
| U1 | COS kernel supports `swapon` on a file on `/mnt/stateful_partition`; `mkswap`, `swapon`, `fallocate`, `iptables` and coreutils exist on the VM | `command -v swapon mkswap iptables dd flock; swapon --show` in an IAP SSH session | Swap step (degrades), metadata step (blocks) |
| U2 | `DOCKER-USER` exists on the VM's Docker and blocks container traffic to the metadata address | `iptables -S DOCKER-USER`; run a container, curl the metadata address before and after | Metadata step |
| U3 | Docker has swap-limit support in the COS kernel | `docker info` warnings | None (script notes it) |
| U4 | Journal is volatile or persistent, and its current size | `journalctl --disk-usage; df /run` | Journald step |
| U5 | `startup-script` runs after dockerd creates `DOCKER-USER`; boot order | Reboot once and read the boot log | Boot hook (it waits) |
| U6 | The libexec curl in dilu-runner is runnable by uid 1001 and reaches `api.github.com` | One CI step that calls it with `-V` and fetches an unauthenticated URL | CI helper |
| U7 | Idle RSS of the runner container and image sizes | First build and `docker stats` | Budgets (set to ceilings now) |
| U8 | ghcr package visibility cannot be set by API on a personal account | GitHub docs or one `gh api` attempt | Owner step wording |
| U9 | `provenance`/`sbom` defaults in the pinned build-push action; `ADD --checksum` accepted by the pinned BuildKit | First build | Image workflow |
| U10 | Registration files the runner needs across restarts (`.runner`, `.credentials`, `.credentials_rsaparams`; `.env` and `.path` are not persisted, see U-A) | Register once in a scratch container, restart, check `Connected` | Entrypoint copy list |
| U11 | The fine-grained PAT lifetime limit on a personal account and the list endpoint's permission need | GitHub token settings page | Quickstart text |
| U12 | A runner job-start hook failure fails the job with its message in the log | One hook that exits 1 | Hooks |
| U13 | The runner needs no `libicu`, `libkrb5` or `liblttng-ust` with invariant globalization on bookworm-slim | Build smoke test runs `bin/Runner.Listener --version` and starts the listener. `config.sh` itself demands libicu (`ldconfig | grep libicu`), so the entrypoint calls `Runner.Listener configure` directly | Image |
| U14 | The runner list endpoint honours the `name` query parameter | One authenticated call with and without it | Helper (regex holds either way) |
| U15 | DNS from a container still works with firewall rules 4 to 7 in place, and `iptables` uses the same backend as Docker | Run the firewall rules, then `docker run --rm <image> getent hosts github.com`; list rules with Docker's binary | Firewall step |
| U-A | The runner ignores hook variables from a `.env` file, or the file can be omitted; with the install tree read-only the listener still starts | Smoke test under `--read-only`; write a `.env` in a throwaway container and watch which hook runs | Entrypoint (S2) |
| U-B | **Blocking.** `config.sh` writes real `.runner`, `.credentials` and `.credentials_rsaparams` files once the three symlinks are removed; the run container, starting from root-owned symlinks into a `:ro` `/state`, connects; the runner never rewrites those files while running | Register once in a scratch container, copy the files to a volume, start the run layout with `:ro`, check it connects and runs a job | Dockerfile and entrypoint (S2); blocks implementation |
| U-K | The runner releases list returns `tag_name`, `prerelease` and `published_at` per release in that order, and `published_at` appears only at release level | One unauthenticated `GET /repos/actions/runner/releases?per_page=10` | Version check |
| U-L | Docker on COS restarts an `unless-stopped` container at `dockerd` start (before the startup script), keeps restarting one that exits 1, and leaves one stopped by `docker stop` stopped after a daemon restart | `docker run --restart unless-stopped` a container that exits 1 after 15 s; `systemctl restart docker`; read `docker ps -a` and `RestartCount`; then `docker stop` it and restart the daemon again | Restart policy (S5) |
| U-M | GitHub disables scheduled workflows in a public repository after 60 days without activity, and a push re-arms it | GitHub docs ("Events that trigger workflows", schedule) | Runbook text |
| U-D | COS logging (fluent-bit) does not read `/var/log/vm-runner.log` or container logs | `systemctl status fluent-bit` and its config on the VM | Log handling |
| U-E | `ACTIONS_RUNNER_HOOK_JOB_STARTED` runs before the job's first step | One hook that prints | Hooks |
| U-F | The runner and common job tools work with `--read-only` and the three tmpfs mounts | Smoke test, then Q4 and Q5 | Container flags (R12) |
| U-G | `Runner.Listener run` exits cleanly on SIGTERM without `run.sh` | `docker stop` a scratch container and read the exit code | Entrypoint (S2) |
| U-H | `fallocate` swap files are accepted by `swapon` on the stateful partition | devops U1 command | Swap step (retries with `dd`) |
| U-I | The reviewers' throughput figure for a 30 GB standard persistent disk (about 3.6 MB/s) | `dd` write of 256 MiB with `oflag=direct` on the live VM | Pull timeout and swap size |
| U-J | Whether COS auto-update reboots are on, and `startup-script` ordering against `docker.service` | `systemctl show google-startup-scripts.service -p After`; reboot once | Boot hook |
