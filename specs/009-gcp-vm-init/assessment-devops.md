# Devops assessment: 009 gcp-vm-init

Scope: spec, plan, tasks and quickstart of 009, read against `scripts/vm/*.sh`, `ci.yml`, `vm-run.yml`, the two reference scripts, and the `dilu-env` and `dilu-gcp-ssh` sources in the dilu repo. Nothing was run on the VM and no suite was run locally. Numbers marked "est." are estimates for a 1 GiB e2-micro on COS and need one `free -m` / `ps` reading on the real VM before the caps are final.

Verdict: one blocker (CI goes red on its own tree), six major findings, the rest minor. The memory budget is workable only because of swap, and the plan has no monitoring that would tell you when it stops working.

## Blocker

### B1. `vmrun-oldname` flags names the plan keeps

The plan's `vm-run` pattern is `(^|[^a-z-])vm-run`, with no trailing boundary. It matches `vm-runner`. The plan keeps `vm-runner:` as the output prefix (D1), `/run/vm-runner.lock` and `/var/log/vm-runner.log` in `runner.sh`, the `vm-runner` service account in `scripts/gcp/bootstrap.sh` (inside the scanned glob `scripts/*/*.sh`), and `tests/vm-runner.sh` by name in README and `ci.yml`. `tests/vm-runner.sh` is in the scanned `tests/*.sh` set and holds dozens of `vm-runner` lines, and `bootstrap.sh` and `runner.sh` add more. `tests/repo.sh` would fail on the finished tree, and the fixture "text with `gcp-vm-run` passes" would not catch it.

Fix: add a trailing boundary: `(^|[^a-z-])vm-run([^a-z0-9_-]|$)`. I ran that pattern over `.github scripts tests README.md CLAUDE.md .specify/memory docker-images` on the current tree. It leaves only `vm-run.yml` (3 hits) and README (4 hits), which are the real old names. Add two passing fixtures (`vm-runner:` and a `vm-runner` service-account string) next to the failing ones.

## Major

### M1. The caps oversubscribe RAM, and the failure mode is swap thrash, not an OOM kill

Caps: 640 + 160 + 80 (tailscaled) = 880 MiB. Usable RAM on this machine class is about 950 MiB (a box I read showed MemTotal 967 MiB; it may not be the target VM). COS base (kernel, systemd, journald, dockerd, containerd, guest agent, osconfig agent, logging agent) is est. 200 to 300 MiB, not the 140 MiB R5 assumes. Worst case resident is est. 1.1 to 1.2 GiB against 950 MiB. The difference goes to zram (compressed, still RAM) and then to a disk swap file on a shared-vCPU VM with a standard persistent disk (tens of IOPS).

What that means for OOM:
- The kernel OOM killer fires late. Before it fires, reclaim and swap-in storms stall everything, including `sshd` and `dockerd`. The visible symptom is a hung VM and a hard reset by the owner, not a clean runner kill. Reboot then triggers M3.
- Score order is fine on paper. `oom_badness` adds `adj * totalpages / 1000`, and totalpages counts RAM plus all swap (about 3.5 GiB here). So -500 and -900 both clamp feiyi, `dockerd`, `sshd` and `tailscaled` to score 1. The -500 vs -900 difference does nothing. The runner at +1000 dies first, then the pick among the clamped set is arbitrary. State this in the README budget table instead of implying a ranking.
- `--memory-reservation 512m` maps to `memory.low` on cgroup v2. It helps: reclaim takes from the runner and the page cache first. It also pushes reclaim into `sshd`, `dockerd` and `containerd`, which have no protection.
- `--memory-swap` caps how much swap feiyi may use (512m). It does not choose the device. The reference comment "container swap goes to zram only" is wrong. Once zram (about 480 MiB) is full, or the runner has taken it first, feiyi pages go to the disk swap file.
- `vm.swappiness` 20 (set by `runner.sh` and `boot.sh`) suits a disk swap file and suits zram badly: the kernel drops file cache, including binary pages of `dockerd` and `sshd`, before it compresses idle anonymous memory. Do not change it in this feature (FR-006 forbids it). Record it as a tuning candidate and decide from the pressure numbers in M6.

Fixes, in order of cost:
1. Measure before the caps are final: `free -m`, `ps -eo rss,comm --sort=-rss | head -15` and `cat /proc/pressure/memory` on the idle VM, and put the base number in the README budget table.
2. Add `MemoryLow=64M` drop-ins for `docker`, `containerd` and `sshd`, written next to the OOM drop-ins, so feiyi's `memory.low` does not push the host daemons into swap. If that is too much for this feature, list it as the first tuning step after SC-003 fails.
3. If the base is above 250 MiB, cut feiyi to 576m or the runner to 128m now. Do not wait for a 14-day window to learn it.

### M2. OOM drop-ins never take effect

`feiyi.sh` writes `OOMScoreAdjust=-900` drop-ins and runs `daemon-reload`. A drop-in applies to a running service only on its next restart. `docker` and `sshd` are not restarted (restarting docker would bounce feiyi and the runner). The only restart that applies the file is a reboot, and on COS `/etc` is a tmpfs-backed overlay, so the reboot deletes the file first. The -900 protection is therefore never active.

Fix: in the same step, write the live value: for each of `docker`, `containerd`, `sshd`, `tailscaled`, read `systemctl show -p MainPID --value <unit>` and write `-900` to `/proc/<pid>/oom_score_adj` when the PID is non-zero. Keep the drop-in for restarts. Log the value read back. Add a quickstart check: `cat /proc/$(pidof dockerd)/oom_score_adj` prints `-900`. Read the value first: COS units may already set one, and then the step is `unchanged`.

### M3. Reboot leaves tailscaled, zram and the swap tuning dead (decision 1 is riskier than it reads)

COS keeps `/var/lib/docker` and `/var/lib/tailscale` across reboot and loses `/etc`. After a reboot, the following hold:
- The tailscaled unit, its `wants` symlink, the sysctl file and the OOM drop-ins are gone. `tailscaled` does not start. The node state in `/var/lib/tailscale` survives, so a restored unit would rejoin without a key.
- The exec bind mount on `/var/lib/docker/tailscale-bin` is gone (COS mounts `/var` noexec). The reference unit re-creates it in `ExecStartPre`, but the unit is gone as well.
- zram is gone. feiyi restarts with `--memory-swap` of 1152m and no zram, so its swap goes to disk (M1).
- The binary in `/var/lib/docker/tailscale-bin` does work: the reference remounts it `exec` and the plan keeps that logic. The failure is the unit, not the location.

The plan expects the owner to notice and re-run. The likeliest reboot is the hard reset that follows a swap-thrash hang (M1), and the Codex endpoint check in feiyi may depend on the tailnet. The owner will not know until something stops answering.

Fix (small, one metadata paste): keep the unit text on the stateful partition (`/var/lib/gcp-vm/units/tailscaled.service`, written by `tailscale.sh` on every run) and add a restore block to `boot.sh` that copies it back, runs `daemon-reload` and `systemctl enable --now tailscaled`, and re-applies zram with `swapon -p 100`. Bump `BOOT_REV` to 6 and `BOOT_REV_EXPECTED` with it so `runner.sh` reports a stale paste. The existing boot.sh contract ("makes no network call, never creates the swap file or the container") still holds.

Option without any boot hook: run tailscaled as a container (`tailscale/tailscale`, host network, `NET_ADMIN`, `/dev/net/tun`, state volume, `--restart always`, `--memory 80m`). Docker restarts it at boot with nothing in `/etc`, and there is no noexec problem and no tarball download. This changes the brief ("tailscaled on the host"), so it is an owner decision. Say which in the plan.

If decision 1 stands, change the wording from "may be lost" to "is lost: COS `/etc` is not persistent" and keep quickstart 9 as a check of that claim, not a question.

### M4. A cancelled or timed-out job can kill a script mid-migration

`dilu-gcp-ssh` runs the command without a pty and, on cancel (SIGTERM from the runner) or a lost link, closes the connection. sshd does not send SIGHUP to a pty-less session. The remote script keeps running until its next write to fd 3 (stdout), which now fails. A builtin `printf` to a closed pipe raises SIGPIPE, which neither `on_signal` (TERM HUP INT) nor the ERR trap handles. bash dies on the spot, between `stop_legacy` and the 5 s stability gate, with the old container stopped, the new one half-created and no restore. `runner.sh` has the same property today; the feiyi migration is the first script where it costs state.

The 20-minute cap makes this reachable: 240 + 480 + 900 s of remote budget against 1200 s of job minus checkout, the dilu-runner image pull and Bitwarden.

Fix, in the VM-side contract for both new scripts:
- `trap '' PIPE` and `say() { printf ... >&3 || true; }`, so a dropped client never kills the script and it finishes or rolls back on its own timeout.
- Add `PIPE` to the `on_signal` list only if you want a rollback on disconnect; the first option is safer (the run completes).
- Raise `timeout -k 10` to `-k 45` for the feiyi block. `restore_legacy` runs `docker rm -f` (10 s stop grace), `rename` and `start` on a swapping VM; ten seconds is less than one of them. The template line and its test table change with it.
- Lower the sum: tailscale 180, feiyi 480, runner 900 stays verbatim (008 drift rule). Document that "all three" on a bare VM is not a supported first run: run `tailscale`, then `feiyi`, then `runner` as separate dispatches.

### M5. Rollback path stated twice, contradictory

Plan "Rollout and rollback" says delete the `vm` environment only after the first green weeks. Owner step 5 and quickstart 2.4 say delete it after the first green `vm-setup`. A revert PR needs `vm` and its `BWS_ACCESS_TOKEN`; GitHub cannot show a secret again, so the owner needs the token from Bitwarden at that moment.

Fix: keep `vm` for at least 14 days (SC-003 window). Write the owner step as "delete after day 14 and a green weekly `vm-setup`". Add: "keep the old token value recoverable".

Feiyi image rollback is missing as well. The script pulls `sudtanj/feiyi:latest`, the config hash includes the image ID (good: a new image recreates the container), and `docker image prune` then removes the previous image. A bad release cannot be rolled back. Fix: before the pull, `docker tag <current image id> sudtanj/feiyi:prev` and log the digest; keep that tag out of the prune; the rollback is `docker tag ...:prev ...:latest` plus a run with the pull skipped, or a pinned digest in a Bitwarden key. Do not write "set it back to latest".

### M6. No monitoring for what SC-003 and the budget depend on

The only checks are manual `docker inspect` readings at 14 and 30 days. Nothing reports feiyi restarts, OOM kills, memory pressure or tailscaled being down. Missing data would read as healthy.

Fix, cheap and native: add a `health` step to `scripts/gcp-vm/setup.sh` (runs on every push and on the weekly schedule, so a red run is the alert). It prints, with the existing `vm-setup:` prefix:
`feiyi restarts N oom 0|1`, `tailscaled active|inactive`, `psi mem avg10 X`, `swap used N MiB of M, zram N MiB`, `oom_kill N` (runner already prints its own).
Rules: any value that cannot be read prints `unknown` and counts as a failure after the first deploy that created the container; fail on feiyi `OOMKilled` true, restart count above a stored baseline, tailscaled inactive when the unit exists, or PSI `some avg10` above 20. The step label and names must match what is emitted; the test pins them. Weekly cadence means up to 7 days of detection lag; say so. If that is too slow, a `schedule` cron on `gcp-vm-run` is not an option (dispatch only); add a second daily `vm-setup` cron instead.

Not recommended: Ops Agent. It costs more RAM than the budget leaves.

## Minor

### m1. Pull timeout and first run
Killing the `docker pull` client cancels the daemon pull, but the layers already fetched stay. The retry resumes; say so in the quickstart. On a 0.25 vCPU baseline, extraction of a large image likely exceeds 360 s, so plan the first feiyi run as a feiyi-only dispatch with the runner idle. The `pull waiting` line every 60 s is harmless; `dilu-gcp-ssh` already sends a keepalive every 30 s, so it is not needed for IAP idle time. Keep it as a progress line.

### m2. cpu-shares, `--cpus`, pids
- cgroup v2 converts shares to weight. With the classic runc formula 1024 gives weight 39 and 128 gives 5, below the default 100 of host services (tailscaled sets 50). The 8:1 ratio between feiyi and the runner holds on every runc version; the absolute value differs. Add `cat .../cpu.weight` to quickstart 6 so the number is on record.
- e2-micro has 0.25 vCPU sustained, burst to 2. `--cpus 1.75` and the runner's `--cpus 1` never bind. CPU contention shows up as steal, not throttling. Keep them; do not rely on them.
- `--pids-limit` counts threads, not processes. Bun and git/rg children can reach 320 threads with a few agents; the symptom is `fork: retry: Resource temporarily unavailable`, not an OOM. Read `pids.peak` in the same quickstart check. `--ulimit nproc=640` is per uid across the host, not per container; it binds only if feiyi runs as non-root.

### m3. zram and swap file priorities
They coexist. `swapon -p 100 /dev/zram0` beats the swap file, which `runner.sh` and `boot.sh` activate without `-p` (auto priority, negative). No change needed. Notes:
- zram compressed pages stay in RAM; a full 480 MiB at 3:1 holds about 160 MiB. It buys capacity, not headroom.
- The runner's swap (352m) can fill zram before feiyi does. cgroups cannot pin a device. Accept; the runner is the first to die anyway.
- `runner.sh` `swap_idle_enough` counts zram usage as "swap in use", so a resize that never happens anyway stays skipped. No action.
- COS kernel support for `zram` and `lz4` is unverified. The port is best effort and prints `skipped`; check `ls /sys/block/zram0` once on the VM.
- On a read of the dev box I found zram at priority 100 and swappiness 100, while `runner.sh` forces 20. If that box is the VM, `runner.sh` and a hand setting disagree. Decide which one wins.

### m4. D4 stdin header
The design holds: names are fixed by the workflow, values travel on stdin, `--command` has no secret, no pty is requested (checked in `session.go`), so nothing echoes. The empty-header case works (`printf '%s\n%s\n' "" script` gives a blank first line). Values with `=`, spaces and backslashes pass through `read -r` with `IFS=`. Gaps:
- An empty or missing script file gives `bash -c ""`, exit 0, a green step that ran nothing (`$(<missing)` inside a pipeline does not abort). Change the `--command` tail to `s=$(cat); [[ -n $s ]] || exit 66; exec bash -c "$s"`. The `vmrun-script` file check covers the static case; this covers the runtime one.
- `unset GCPVM_IN_*` does not scrub `/proc/<pid>/environ`, and the copied names stay exported to every child (`curl`, `docker`, `systemctl`). Root-only, so accept; but copy into shell variables and export only where a child needs it (`docker` never does, `--env-file` carries them).
- `bash -c "$s"` is limited to 128 KiB per argument (`MAX_ARG_STRLEN`). References are 38 KB and 32 KB; the ports will grow. Add a `repo.sh` rule: each `scripts/gcp-vm/*.sh` is at most 96 KiB.
- `dilu-env` masks values of 4 characters or more, line by line. A 1 to 3 character value such as a short `TS_HOSTNAME` is not masked. Not a secret; keep secrets out of `TS_HOSTNAME`.

### m5. Empty Bitwarden values
`dilu-env` is not the obstacle: it loads a present-but-empty value (`[[ -v ]]` and the export attribute), exports it, and fails with 65 only on a missing key. The open question is Bitwarden Secrets Manager's own validation of an empty value, which I could not check from here. Test once before any engineer builds: `bws secret create` with an empty value on a throwaway key, delete it, record the result in the quickstart. Empty also matters in steady state, not only for unused keys: `TS_AUTHKEY` is empty or expired once the node is logged in.

If refused, prefer the per-script `dilu-env` step now rather than a sentinel. It also shrinks the blast radius: a `runner`-only dispatch would no longer load 22 feiyi and tailscale secrets into the job, and one missing key would not block every dispatch. The cost is the test change the plan already lists (risk 1). A sentinel (`-`) in the template works only with a changed `[[ -z $v || $v == - ]]` line and its test.

### m6. Environment rename, push-triggered `vm-setup`, owner order
- Order is right: create and limit `gcp-vm`, move the secret, take the volume copy, merge. Add two gates: (a) the first `vm-setup` after merge exits 75 if the runner holds a job for more than 240 s, which delays the 160m cap until the next push or the Monday schedule; the feiyi dispatch must not run before quickstart 2 step 2 prints `167772160 536870912 128 1000`. Make that a stated precondition of owner step 6. (b) The shared `vm-setup` group keeps one pending run; a push during a dispatch can displace a queued dispatch, and the reverse. Check the run list after each dispatch (README already says so).
- GitHub cannot rename an environment, so "rename" is create, copy, delete. The agent PAT already gets 403 on Actions variables and packages, so treat environment creation as an owner step.
- If a branch ruleset requires a deployment to `vm` before merge, it blocks the merge. Check the ruleset for "require deployments to succeed" before step 4.
- `needs: test` stays; the required check name `vm-setup` is unchanged, so rulesets keep working.
- Do not bump `BOOT_REV`: the boot.sh edit is comments only, and the pasted startup script in metadata keeps working with the old path text. (If M3 is taken, bump it and re-paste once.)

### m7. CI time claim is off
Plan says `repo.sh` takes "about 10 minutes". `gh run list` shows whole `ci` runs finishing in about 90 to 120 seconds on the hosted runner; 10 minutes is the 1 GiB dev machine. The `test` job cap is `timeout-minutes: 10`. Forty more fixtures are safe. Fix the sentence so nobody raises the cap, and record the before and after duration in the PR.

### m8. `probe.sh` comment edit republishes the gh-runner image (D3)
The merge rebuilds an identical image under a new digest for a comment. The VM stays on its pin, but the pinned digest and the published one now differ for no reason. Prefer open risk 6's option: leave the comment, exclude `docker-images/` from `vmrun-oldname`, and state the AC-001 exception.

### m9. Tailscale unit and defaults
- `MemoryMax=80M` kills tailscaled if an exit-node burst passes it; `Restart=on-failure` brings it back in 5 s. Add `Environment=GOMEMLIMIT=40MiB` so Go collects before the cgroup limit. Cheap.
- `TS_EXIT_NODE` defaults on. Any tailnet peer that picks the VM as exit node sends its traffic out through the free-tier egress allowance (1 GB a month) and the CPU quota. Default it off unless the owner uses it; keep the ACL approval requirement either way.
- `--auth-key=file:` needs a recent Tailscale; the script installs the latest stable, so it is supported. Log the version when the fallback to argv is taken.
- `curl` tarball download has no signature check (security table says so). Accept; pin the checksum from the same host only if the owner wants.

### m10. Tool list on COS
The plan lists `awk`, `curl`, `ip`, `ss`, `sed`, `grep`, `cmp`, `tee`, `systemctl`, `docker`. The ports also call `mountpoint`, `modprobe`, `tar`, `flock`, `timeout`, `journalctl`. Run `command -v` over the whole set once and put the result in quickstart 1. `bash -c` runs under `/usr/bin/bash`, as `runner.sh` does today.

## What the plan needs, by area (paste-ready)

- CI: no new job. Add the `vmrun-oldname` trailing boundary (B1) and a script size rule (m4). Keep the `test` cap at 10 minutes; real runs take about 2 minutes. No pre-merge dispatch is possible, so live checks start after merge.
- Build: no image change except the D3 side effect (m8). Pinned digests stay.
- Deploy: rename first, then `tailscale`, `feiyi`, `runner` as separate first dispatches. Per-script `-k` and signal handling per M4. Image `:prev` tag per M5.
- Infrastructure: `gcp-vm` environment limited to `main`; keep `vm` 14 days; Bitwarden empty-value test; one startup-script re-paste only if M3 is accepted.
- Capacity: 880 MiB of caps on about 950 MiB of RAM works only through swap. Measure the base first, add `MemoryLow` drop-ins, write live `oom_score_adj` values (M1, M2).
- Cost: free tier. No new paid resource. Watch exit-node egress (m9). CI minutes on a public repo are free.
- Monitoring: add the `health` step in `setup.sh` (M6). Missing readings print `unknown` and fail. Names in the test equal names emitted.
- Rollback: revert the PR (runner recreated at 256m because label 6 differs from rev 5); feiyi keeps its new caps until a hand re-run of the old script; feiyi image via `:prev`; `vm` environment still present; disabling the workflow in the Actions tab stops dispatches without a revert.

## Edge-case checklist (answered)

- Inputs: handled. Line breaks refused by name; empty header and empty script covered by m4; NUL cannot exist in an env var; oversize guarded by the size rule.
- State: handled with the gaps above. First run, converged re-run, a crash mid-migration (M4), and state from the reference scripts (container recreated once) are covered; reboot is M3.
- Time and concurrency: partly. Sum of remote timeouts exceeds the cap (M4); concurrency group displacement (m6); `flock` per script holds.
- Resources: M1 (RAM, swap, no pressure signal), m2 (pids), disk fine (one tarball, log trim at 1 MB, prune with a `:prev` exception).
- Permissions and trust: D4 holds (m4); R9 stands; PAT limits (m6).
- UI: N/A, three checkboxes only.

## Not verified

- Real COS base memory, zram and lz4 support, `/etc` persistence, the runc cpu-weight formula and the live `oom_score_adj` of docker and sshd: all need one read-only look on the VM.
- Bitwarden acceptance of an empty value.
- That `dilu-gcp-ssh` closing the session does not terminate the remote process group (read from the Go source, not exercised).
