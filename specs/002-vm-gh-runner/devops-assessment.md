# DevOps assessment: feature 002, self-hosted runner on the COS e2-micro

Reviewed: spec, research, plan, tasks, quickstart, `scripts/vm/setup.sh`, `.github/workflows/ci.yml`, and the 001 plan, on branch `002-vm-gh-runner` (commit 7c6b7ef). Nothing was run: no VM, no Docker, no build. "Checked" means I read the cited page on 2026-12-27. "Unverified" means it needs one command on the VM or one build.

## Verdict

The design holds together: a non-ephemeral runner in one container, Docker's restart policy instead of a unit file, kernel state re-applied by a boot hook and by each CI run, and a fail-closed entrypoint. Every COS piece should work or degrade safely. Four things must change before implementation (B1 to B4). The plan can also lose roughly a third of its machinery without losing the goal (section 5).

## Blockers (must change)

- **B1. The 63-day cutoff fails silently.** GitHub's docs (checked) say that with `--disableupdate` you "must update your runner version within 63 days of a newer version being made available", after which the service stops assigning jobs. The plan's own failure table says the CI `online` poll "may still pass" in that case, and R2 has no automation. A runner that shows online and takes no jobs is the worst outcome: queued jobs wait with no alert. Change one of two ways: (a) drop `--disableupdate` and let the runner self-update inside the container (the `run.sh` loop handles the restart; the update lands in the container layer and disappears on the next container replacement, which then starts from the image's version and updates again); or (b) keep the flag and add a check against the runner-version deprecation fields in GitHub's REST API (`registration_deprecates_at`, `runtime_deprecates_at`) to the scheduled monitor in B2. Option (a) is the simpler call and removes a chore. I recommend it.
- **B2. Nothing watches the runner between CI runs.** `ci.yml` runs on push to `main` and on pull requests. If the container crash-loops (metadata probe, lost registration, OOM loop), nothing runs until the next push, and a job that targets the runner waits queued with no signal. Add a scheduled workflow (weekly is enough) that runs only `gh-runner-api.sh online` and fails on anything but online. Missing data counts as failure, so an API error or an empty list must exit non-zero (the helper already does, exit 20 to 24). GitHub's failure email is the alert. Also add a `tests/repo.sh` rule: every job that uses `runs-on: [self-hosted, ...]` has `timeout-minutes` at most 20. GitHub's default job timeout is 360 minutes; a stuck job would hold the only runner and fill the work volume for six hours.
- **B3. Swap, memory and timeouts do not fit a standard persistent disk.** The free-tier disk is pd-standard. Its published per-GB baseline (0.12 MB/s per GB, about 3.6 MB/s for 30 GB; check the PD performance table) makes three plan numbers wrong or risky:
  - `dd` of a 1 GiB swap file can take minutes inside a 600 s remote window that also pulls the image. Use `fallocate -l 1G` (ext4 supports swap files from `fallocate`; fall back to `dd` only if `swapon` rejects it, "swapfile has holes").
  - `timeout 240` on `docker pull` is short for roughly 700 MB unpacked on that disk. Set 420 s, or measure the first pull and size it with 2x margin, and check the 600 s remote budget adds up (swap + pull + health 20 s).
  - `--memory-swap 1152m` lets the container push 512 MiB through swap on the same slow disk that holds dockerd, the journal and sshd. A swap storm stalls the whole VM, including the IAP SSH path that CI deploys through. Start with `--memory 512m --memory-swap 512m` (no container swap; the job OOM-dies and the VM stays up), and keep the host swap file as a small safety net only (512 MiB is enough).
- **B4. A public repository plus a self-hosted runner runs fork code on the VM.** GitHub's own guidance (cited in the plan's facts) is that self-hosted runners should almost never serve public repositories. The plan targets `runs-on: [self-hosted, e2micro]` without saying who can trigger it. State in the plan: no workflow in the public repo may use the label on `pull_request` from forks; set the repository's fork-approval setting to "Require approval for all outside collaborators"; add a `tests/repo.sh` rule that a `self-hosted` job appears only under `push` to `main` or `workflow_dispatch`. The security assessment owns the detail; this is the CI-side change.

## 1. Does each piece work on COS?

| Piece | Verdict | Notes and sources |
|-------|---------|-------------------|
| Swap file on `/mnt/stateful_partition` | Likely works, degrades safely | COS docs list `/mnt/stateful_partition` as persistent and writable ([disks and file system](https://docs.cloud.google.com/container-optimized-os/docs/concepts/disks-and-filesystem)); the page does not mention swap. GKE documents boot-disk node swap on COS nodes ([node memory swap](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/node-memory-swap)), which implies the COS kernel has swap support, but I found no COS statement that `swapon` on a file works on a plain GCE VM. Needs `swapon`, `mkswap`, `fallocate` or `dd` on the image (U1). The plan's "skip and continue" is the right failure mode. Use `fallocate` (B3). |
| `iptables` and `DOCKER-USER` | Works, with two caveats | COS docs use `iptables` on the host and say rules do not persist across reboot ([host firewall](https://docs.cloud.google.com/container-optimized-os/docs/how-to/firewall)). Docker documents `DOCKER-USER` as the chain processed before Docker's own forward rules ([Docker packet filtering](https://docs.docker.com/engine/network/firewall-iptables/)); container-to-metadata traffic is forwarded, so it hits that chain. Docker's page does not say whether a daemon restart preserves rules in the chain. Check once (U2b): add the rule, `systemctl restart docker`, run `iptables -C`. The plan already re-applies at boot and in each CI run, which covers a wipe. Caveat 1: the rule is IPv4 only. If the VM or subnet has IPv6, the metadata server has an IPv6 address too; confirm the VM is IPv4-only. Caveat 2: `iptables` on COS may be the nft or legacy build; run the check with the same binary Docker uses (U2). |
| Persistence across reboot | Handled by design | The rule and swap are lost at reboot. `boot.sh` plus the fail-closed entrypoint probe is correct: an unprotected start exits 1 and Docker retries with backoff. |
| Startup-script ordering vs dockerd | Not guaranteed, plan copes | I found no COS statement that `google-startup-scripts.service` is ordered after `docker.service`. Old COS docs show Google's own container launcher ordered after the startup scripts and `docker.socket`, which suggests the scripts can run before dockerd has created `DOCKER-USER`. The 120 s wait in `boot.sh` is the right fix. Verify on the VM with `systemctl show google-startup-scripts.service -p After` (U5). Output goes to `journalctl -u google-startup-scripts.service` ([startup scripts](https://docs.cloud.google.com/compute/docs/instances/startup-scripts/linux)), so `boot.sh` should print one line per outcome there, including the timeout case. |
| journald vacuum | Works, simplify | `journalctl --vacuum-size=64M` works on volatile and persistent journals alike and prints "freed 0B" when nothing is over. Run it unconditionally; the `--disk-usage` parse with unit handling (K, M, G) is more code than the vacuum. It cannot be made permanent (`/etc` is tmpfs), so the CI-run vacuum is the native route. Whether the COS journal is volatile or persistent is unverified (U4); either way the growth is bounded by journald's defaults (10 percent of the filesystem or of RAM). |
| `docker --memory-swap` | Works on cgroup v2 | On cgroup v2, Docker sets `memory.swap.max` to `memory-swap` minus `memory`, and swap accounting is built in; the "no swap limit support" warning belongs to cgroup v1. `--memory-swap` equal to `--memory` disables container swap. `--memory-swappiness` is ignored on v2 (the plan does not use it). Whether the COS image runs cgroup v2 is unverified here: run `docker info --format '{{.CgroupVersion}}'` (U3). If the host has no swap, `--memory-swap` above `--memory` is accepted and does nothing. |
| `--log-driver local`, `--restart`, `--init`, `--cap-drop ALL`, `no-new-privileges` | Work | Plain Docker features; no COS dependency. |
| Named volumes | Work | `/var/lib/docker` is writable and executable on COS (docs, checked), so the work volume can run job binaries. |
| `/var/log/vm-runner.log` and `/var/log/vm-setup.log` | Unbounded | Both append on every CI run and nothing rotates them. Each run adds pull and docker output. Truncate the file at the start of `runner.sh` when it exceeds 1 MiB. |

## 2. Is the memory budget realistic?

All numbers below are estimates from typical figures, not measurements. Measure first (item 3 below).

| Consumer | Estimate (MiB) |
|----------|----------------|
| Kernel, page tables, slab on 1 GiB | 60 to 100 |
| systemd, journald, udev | 40 to 60 |
| dockerd plus containerd | 90 to 140 |
| Guest agent and OS Login pieces | 30 to 60 |
| sshd plus one IAP session (bash, `docker` CLI calls) | 15 to 40, transient |
| Host total | about 250 to 400 |
| `Runner.Listener` idle, .NET 8 with the plan's GC settings | 60 to 120 |
| `Runner.Worker` plus a `node` action plus `git` during a job | 150 to 350 |

- **Usable RAM is about 970 MiB, so 640 MiB leaves about 330 MiB for the host**, which sits at the high end of the host estimate. With a job that fills its limit, the host has no slack and the kernel starts reclaiming from the host's page cache and swapping. 640 m is too high. A limit of 512 MiB (B3) leaves 450 MiB and still fits `Runner.Worker` plus checkout.
- **Rule for the final number:** limit = `MemTotal` minus the host's steady-state use (`MemTotal - MemAvailable` after a day, with an SSH session open) minus 150 MiB. Record the measurement in research.md.
- **The 250 MiB "host available with runner idle" budget is sensible** and measurable. Add a second budget: available memory with a job running (checkout plus `npm ci` or equivalent) at least 100 MiB.
- **A cgroup OOM does not take the VM down** (the container's biggest process dies, the job fails), which is the point of the limit. `dockerd` runs with a low OOM score, so a global OOM prefers containers.
- **CPU.** `--cpus 1.5` does not help when credits run out: e2-micro sustains 0.25 vCPU per vCPU after bursting and the hypervisor throttles the whole VM, sshd and dockerd included. Use `--cpus 1` and expect slow jobs.
- `--pids-limit 512` and `--ulimit nofile` are fine.

## 3. Image build and publish workflow

- **Correct as designed**: path filter, `build` without login on pull requests, `publish` on `main` with job-level `packages: write`, `provenance: false`, digest in the step summary, SHA-pinned actions, 15 minute limit. Read the digest from the build step's `digest` output rather than parsing logs. `sbom: false` too (default is already off; setting it states the intent).
- **Smoke test the pushed image.** The plan has the publish job build with `load: true`, smoke test, then build and push. Make the second call reuse the first's layers (same job, same builder) so the pushed image is the one that was tested; unpinned `apt-get install` means a rebuild on another day is a different image.
- **Drop the `type=gha` cache.** The workflow runs only on image changes. The 143 MB tarball download and one `apt-get` take under a minute; the cache adds a dependency on GitHub's cache service API version and the pinned buildx version for no saving.
- **Stale base.** The base image digest and apt packages freeze at build time, and the workflow only runs on path changes, so Debian security fixes never arrive. Add `.github/dependabot.yml` with the `docker` ecosystem for `images/gh-runner` (it bumps the base digest by pull request) and `github-actions` (it bumps the SHA pins). Both are native; no new workflow. A merged base bump triggers the publish job; the digest bump in `runner.sh` is still a manual line.
- **Digest-pinning flow.** The order in the plan is correct: merge image PR, publish, owner makes package public, second PR pins the digest, then wire CI. Two additions. (1) `tests/vm-runner.sh` must also accept the dummy digest only in fixtures, as the plan says, and `tests/public.sh` must stay green with `ghcr.io/<owner>/gh-runner@sha256:...` in `scripts/` (it should; the name is public). (2) Rollback of a bad image is a pull request that sets the previous digest. Name the previous digest in the PR description each time, since "go back one" is not recoverable from a tag.
- **Visibility.** The plan's assumption is right: a package first pushed with `GITHUB_TOKEN` starts private, and GitHub has no REST endpoint to change package visibility. The owner flips it once in package settings. An anonymous `docker pull` of the digest from the VM (quickstart Q0) is the proof. The agent PAT cannot read packages, so CI cannot check this; keep Q0 as an owner step. The step order (S3, then S6, then S7) is right: the package must exist first.
- **Registry pull on COS.** The anonymous pull needs no credentials. `DOCKER_CONFIG` under `/var/lib/vm-runner` is harmless; keep it, since root's home on COS is not a reliable place.
- **Old package versions** accumulate in ghcr (one per `sha-` tag). Not a cost issue; ignore until it is a clutter issue.

## 4. Failure and recovery

| Event | What happens | Gap |
|-------|--------------|-----|
| VM reboot | dockerd starts, container restarts, entrypoint probe exits 1 until `boot.sh` adds the rule, then runs. Swap returns via `boot.sh`. | `boot.sh` is an owner step. Without it, recovery waits for the next push to `main` (B2 makes that visible). |
| Script stops the container, then fails | `--restart unless-stopped` keeps a manually stopped container stopped, **including across reboot**. A failure between `docker stop` and `docker start` leaves no runner until the next CI run. | Use `--restart always` (a stop survives only until dockerd restarts, which is the behaviour you want), and in `runner.sh` restart the old container in the ERR trap if the step that stopped it failed. |
| Offline over 14 days | GitHub removes the registration. The container crash-loops (credentials invalid). Next CI run: list shows no online runner, fetches a token, re-registers with `--replace`. Works as designed. | A crash loop on removed credentials burns CPU at 1-minute backoff. Harmless but noisy; the monitor catches it. If the VM is off for 14 days, same recovery. |
| Runner stale (63 days) | See B1. | |
| PAT expiry | Every `vm-setup` run calls the list endpoint (needs the PAT), so an expired PAT turns **every deploy red**, though setup.sh already ran and the runner still works. | Accept; GitHub emails before a fine-grained PAT expires. Put the expiry date next to the secret in Bitwarden's notes field, and pick the longest lifetime the owner is comfortable with. Failure message already names the PAT (exit 20). |
| Disk full | The start hook checks free space (3 GiB and 2 GiB thresholds). A job can fill the disk mid-job; the hook does not run then. | Bounded in practice by the job timeout (B2) times the disk's few MB/s. A full stateful partition stops dockerd and journald but not IAP SSH. Cheapest extra guard: `docker image prune -a -f` after the container check (replaces the per-image `prune` loop) and a `df` line in `runner.sh`'s output so a trend is visible in CI logs. |
| Registration token race | Token is fetched only when no runner is online, used within seconds. | None. |
| Two CI runs | `flock` plus CI concurrency. | None. |
| Rollback of the whole feature | Remove the `runner.sh` call from `ci.yml` (one commit). On the VM: `docker rm -f gh-runner`, `docker volume rm gh-runner-state gh-runner-work`, `swapoff` and delete the swap file, delete the `startup-script` key, delete the runner in repository settings. Put these in quickstart Q8 if not already listed in this order. | |
| Rollback of an image | Pull request with the previous digest; the script replaces the container when idle. | |

## 5. Anything simpler?

In order of saving:

1. **Use the official runner image, pinned by digest, instead of a custom one.** The plan rejects it for `sudo`, the Docker CLI and extra tools. With `--cap-drop ALL` and `--security-opt no-new-privileges` the setuid `sudo` cannot gain root, and the Docker CLI has no socket to talk to. What remains of the custom image's case is disk and pull time on a slow disk. Measure the official image's size first (I did not). If it is acceptable, you delete: `runner-image.yml`, the constitution 1.3.0 amendment, the `GITHUB_TOKEN` exception, the ghcr visibility step, the digest-bump loop for your own image, `tests/image.sh`, and about a third of the plan. The entrypoint logic (probe, register, copy state) moves into the script streamed to the VM and runs through `--entrypoint bash`. You lose the workspace-wipe hooks; replace them by wiping the work volume from `runner.sh` when the runner is idle, or accept the runner's own checkout clean. If you keep the custom image, leave the plan as is.
2. **Drop `--disableupdate`** (B1). Removes the version-bump chore and the 63-day cliff.
3. **Drop the PAT.** A non-ephemeral runner registers once. The owner can copy a one-hour registration token from the repository's runner settings and run the registration once over IAP SSH. That deletes the PAT, the Administration permission, `gh-runner-api.sh`, `tests/runner-api.sh`, the token line of the stream protocol and two Bitwarden keys. Cost: recovery after a 14-day outage is manual, and the CI "online" proof is replaced by the scheduled check from B2, which needs the PAT or the equivalent read permission anyway. Keep the PAT if you want CI-only recovery; this is the owner's call, and the PAT's scope (Administration write on the repository) is the plan's largest credential.
4. Drop the `type=gha` cache, make the journal vacuum unconditional, and replace the `prune` loop with `docker image prune -a -f` (above).
5. Keep: Docker's restart policy (no unit), `boot.sh`, the entrypoint probe, `flock`, the two-session split.

## Needs from CI, build, deploy, infrastructure, capacity, cost, monitoring

- **CI.** `ci.yml`: `DILU_KEYS` gains two keys, second `dilu-gcp-ssh` call, `online` poll (adds about 30 s). New `runner-image.yml` (unless 5.1 is taken) on `ubuntu-24.04`; a scheduled monitor workflow (B2). `tests/repo.sh` rules for B2 and B4. Pre-merge CI exists in this repo (`ci.yml` runs on pull requests), so "green before merge" is a valid gate here.
- **Build.** One image, linux/amd64, runs on path changes; Dependabot for base digest and action pins.
- **Deploy.** Order: image PR, publish, owner makes package public, digest PR, `boot.sh` and `startup-script` key, then wire CI. A first deploy takes a cold pull plus swap creation; budget the 600 s window (B3).
- **Infrastructure.** No new GCP resource. One metadata key (`startup-script`), one GitHub PAT (unless 5.3), one public package, two Bitwarden secrets.
- **Capacity.** Section 2. One runner, one job at a time, slow CPU after credits. Do not promise anything that builds large artifacts.
- **Cost.** Zero inside the free tier. Exposures: outbound traffic above 1 GB a month (job uploads, artifacts, pushes), disk above 30 GB. Image pulls and clones are inbound.
- **Monitoring.** The scheduled `online` check (B2), the per-run `online` poll, and Q3 after the first reboot. Alert names match what exists: the failing workflow's name and GitHub's failure email. There is no metric or Loki output for the VM; do not add any (YAGNI at one VM).

## Recommendations (not blockers)

1. `--restart always`, plus restart of the old container in the ERR trap (section 4).
2. `--cpus 1` instead of 1.5.
3. Measure before fixing numbers: run the first live check with `free -m`, `docker stats --no-stream`, `df -h /mnt/stateful_partition`, `journalctl --disk-usage` at idle and during one real job; write the results into research.md and set the limits by the rule in section 2.
4. Truncate `/var/log/vm-runner.log` above 1 MiB; do the same for `vm-setup.log` in the next change to `setup.sh`.
5. Print one `vm-runner: df <GiB free>` line so disk trend shows in CI logs.
6. `boot.sh` prints one line per outcome (rule added, rule present, chain wait timed out, swap on, swap absent) to the startup-script journal.
7. Confirm the VM is IPv4-only, or add an `ip6tables` rule for the IPv6 metadata address.
8. Document the previous digest in every digest-bump pull request.

## Unverified (one command or build each)

| ID | Item | Check |
|----|------|-------|
| U1 | `swapon`, `mkswap`, `fallocate`, `dd`, `flock`, `iptables` exist; the kernel accepts a swap file on the stateful partition | `command -v ...; fallocate -l 64M f; chmod 600 f; mkswap f; swapon f; swapon --show` (then `swapoff`, `rm`) |
| U2 | `DOCKER-USER` exists; the rule blocks a container's `curl` to the metadata address and leaves DNS working | `iptables -S DOCKER-USER`; container test before and after |
| U2b | The chain's rules survive `systemctl restart docker` | add rule, restart, `iptables -C` |
| U3 | COS cgroup version and swap limit support | `docker info --format '{{.CgroupVersion}}'`; read `docker info` warnings |
| U4 | Journal volatile or persistent, its size | `journalctl --disk-usage; df /run` |
| U5 | `startup-script` ordering against `docker.service`; whether COS auto-update reboots are on | `systemctl show google-startup-scripts.service -p After`; reboot once |
| U7 | Idle and in-job memory of the container; image sizes | `docker stats`, first build |
| U8 | Official image size (if 5.1 is considered) | registry manifest sizes via `wget` against ghcr |
| U9 | PD throughput for a 30 GB standard disk on the live VM | `dd` write of 256 MiB with `oflag=direct` during setup |
| U10 | `ADD --checksum` and the `digest` output in the pinned action versions | first build |
| U11 | Fine-grained PAT lifetime options on a personal account | token settings page |

## Edge-case checklist (feiyi-edge-cases)

- **Inputs:** handled by the plan (repository and token validation, exit 2 before change). Added: none.
- **State:** handled for partial runs and replacement; gap found for stop-then-fail (restart policy, section 4).
- **Time and concurrency:** `flock`, CI concurrency, 240 s idle wait handled; gap: no job timeout on self-hosted jobs (B2); pull timeout too short for the disk (B3).
- **Resources:** gap: memory and swap sizing (B3), unbounded `/var/log/vm-runner.log`; journal, images, work volume bounded.
- **Permissions and trust boundaries:** gap: fork pull requests reach the runner (B4); PAT scope noted in 5.3. Detail in the security assessment.
- **UI:** N/A (no screen; the job log is the surface).

## Sources

- GitHub Docs, [Self-hosted runners reference](https://docs.github.com/en/actions/reference/runners/self-hosted-runners): `--disableupdate`, 63-day rule, version deprecation fields (checked).
- Google Cloud, [COS disks and file system](https://docs.cloud.google.com/container-optimized-os/docs/concepts/disks-and-filesystem): writable and persistent paths (checked).
- Google Cloud, [COS host firewall](https://docs.cloud.google.com/container-optimized-os/docs/how-to/firewall): iptables rules do not persist (read earlier by the plan, not re-read).
- Google Cloud, [Use startup scripts on Linux VMs](https://docs.cloud.google.com/compute/docs/instances/startup-scripts/linux): output via `journalctl -u google-startup-scripts.service` (search result).
- Google Cloud, [GKE node memory swap](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/node-memory-swap): swap on COS nodes (search result, not read in full).
- Docker Docs, [Docker with iptables](https://docs.docker.com/engine/network/firewall-iptables/): `DOCKER-USER` ordering (checked).
- Docker `--memory-swap` on cgroup v2 and `memory.swap.max`: from search summaries of Docker and kernel documentation, not a primary page; treat as unverified until U3.
