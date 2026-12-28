# Quickstart: check that gcp-vm-run works

Placeholders only. Live checks run after the pull request merges, because GitHub shows a `workflow_dispatch` workflow only once its file is on the default branch. Do not run suites, builds or `tests/repo.sh` on the 1 GB VM.

**Where logs are.** `dilu-env` sends step output to Grafana Loki, labelled with the run id. The Actions page shows only "command exited with status N". Every "read the log" step below means Loki, filtered by `run_id`. You need Loki access to diagnose a red run.

## 0. Baseline (before anything else)

The last runs of `vm-setup` on `main` failed (status 2, about 2 s after `dilu-env` starts). Read the latest run in Loki, fix the cause (likely `GH_RUNNER_PAT` or `GH_RUNNER_REPO` missing or malformed in Bitwarden), re-run `vm-setup` on `main` and get one green run. On the VM record `free -m`, `swapon --show` and whether the runner is `online`. Nothing below is meaningful until this is green.

## Before merge (CI, no VM)

- The `test` job prints `ok repo:` and `ok gcp-vm-init:`.
- `git diff <base> -- scripts/gcp/bootstrap.sh docker-images specs/001-ci-vm-iap specs/002-vm-gh-runner specs/006-docker-images specs/007-feiyi-image specs/008-vm-run` prints nothing (AC-002).
- `git diff <base> -- .github/workflows/ci.yml` shows three changed lines.
- A manual search outside `specs/` for `scripts/vm/`, `vm-run` as a name (not `vm-runner`) and `environment: vm` finds only the comment in `docker-images/gh-runner/probe.sh` (AC-001).
- `tests/public.sh` is green.

## 1. Owner settings and checks (before merge)

Paste the output of each proof into the pull request, with placeholders for names.

1. Create the environment `gcp-vm`. **Copy** `BWS_ACCESS_TOKEN` into it; leave the old `vm` environment and its token alone until quickstart 11, so pushes to `main` keep working until the merge.
2. Gate proofs (security B-2):
   - `gh api repos/<owner>/<repo>/environments/gcp-vm` shows `deployment_branch_policy` with `custom_branch_policies: true` and exactly one policy, `main`, type branch, no tag policy.
   - `gh api repos/<owner>/<repo>/actions/secrets` and the organisation equivalent list no `BWS_ACCESS_TOKEN`. It exists only as an environment secret.
   - The `main` ruleset requires a pull request, blocks force push and deletion, has a required `test` check, and no bypass for collaborators. Check it does not "require deployments to succeed" on `vm`.
   - The Bitwarden machine account is read-only and scoped to one project that holds only the keys in `DILU_KEYS`.
   - Optional one-liner: add yourself as required reviewer on `gcp-vm`, so a dispatch waits for a click.
3. Create the 18 keys that `vm-setup` does not use: `TS_AUTHKEY CODEX_BASE_URL CODEX_API_KEY CODEX_MODEL GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE`. Required to run `feiyi`: `CODEX_API_KEY`, `GH_TOKEN`, and `PASEO_PASSWORD` of at least 24 characters. `TS_AUTHKEY` should be a one-off, expiring key limited to the tag. Give every key a non-empty value. An optional key you do not use gets the placeholder `-`, which the scripts treat as unset. A value of `-` for `CODEX_API_KEY`, `GH_TOKEN` or `PASEO_PASSWORD` fails the run. Use a Turso token limited to one database and a `GH_TOKEN` scoped to named repositories with no admin or workflow scope.
4. There is no pre-merge test of `dilu-env` with Bitwarden values: `gcp-vm-run.yml` and the `gcp-vm` environment work only from `main`. Every key therefore has a non-empty value (step 3), and the first dispatch after merge (`runner` alone, section 3 or 2) is the check. A missing key shows as exit 65 in Loki.
5. On the VM, run `command -v` over: `awk sed grep curl ip ss cmp tee tar mountpoint modprobe flock timeout journalctl sha256sum iptables ip6tables systemctl docker nproc free`. Record any missing tool. Also record `ls /sys/block/zram0` and whether `/etc` is a writable overlay.
6. VM service account: no roles, narrowest scopes (log write at most). This is the mitigation for the accepted metadata-server exposure (security M-1, M-2).
7. On the VM, copy the two feiyi volumes (`paseo-lite-home`, `paseo-workspace`) to a tarball outside Docker. Note size and place.

## 2. The rename went through (AC-003, AC-011)

1. Merge. Read the `vm-setup` run in Loki. It runs in `gcp-vm` and ends green.
2. On the VM: `docker inspect gh-runner --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.CpuShares}} {{.HostConfig.OomScoreAdj}}'` prints `167772160 536870912 128 1000`. The first post-merge run exits 75 if the runner holds a job for over 240 s, which delays the 160m cap to the next push or the Monday run. **Do not dispatch `feiyi` until this prints the 160m value.**
3. Error case, on a copy of the settings: with `gcp-vm` missing, `vm-setup` and `gcp-vm-run` fail at the Bitwarden step before any SSH call.
4. If `feiyi` ran before any `runner.sh` run created the `GHR_IN` firewall chain, the next push-triggered `vm-setup` rebuilds the runner firewall and restarts the runner once (it can exit 75 for up to 240 s while a job runs). That is expected, not a failure.
5. After any dispatch, check the run list: a push run and a dispatch share one group and one pending slot, so one can displace the other.

## 3. Nothing ticked (AC-005)

Dispatch on `main` with no box ticked. The `Select scripts` step turns red with `gcp-vm-run: tick at least one script` on the Actions page. The next step does not start; no Bitwarden or SSH call appears.

## 4. Branch with the guard removed is refused (AC-007)

Push a throwaway branch that deletes the job `if:` line and dispatch it with `runner` ticked. GitHub must refuse ("branch not allowed to deploy to gcp-vm") before any step. Delete the branch.

## 5. tailscale (AC-021 to AC-025)

1. First run on a VM with no Tailscale: tick `tailscale` alone. Loki shows `gcp-vm-tailscale:` step lines ending `ok install`, and nothing else: no address, name or tailnet.
2. On the VM: `tailscaled` active, `tailscale0` up, a tailnet IPv4. The identity block is in `/var/log/gcp-vm-tailscale.log`.
3. Dispatch again: every step `unchanged`; `systemctl show tailscaled -p ActiveEnterTimestamp` did not move.
4. Unit and OOM: `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`; `cat /proc/$(pidof tailscaled)/oom_score_adj` prints `-900`.
5. Error cases, one at a time: `TS_AUTHKEY` set to `-` on a VM that is not logged in (fails naming `TS_AUTHKEY`, host network untouched); a `CODEX_BASE_URL` whose host does not answer (fails); a peer advertising a route that covers the metadata server (`routes changed`, accept-routes off).
6. After the node is enrolled, set the `TS_AUTHKEY` value in Bitwarden to `-`. A later run uses `tailscale set` only.

## 6. feiyi (AC-012 to AC-018, 026 to 029)

1. Measure first, with the runner idle: `free -m`, `ps -eo rss,comm --sort=-rss | head -15`, `cat /proc/pressure/memory`. Put the COS base (used minus caches) in the README budget table. If it is above 250 MiB, tell the lead: the caps are the owner's choice but the margin is gone.
2. Dispatch with `feiyi` ticked alone, runner idle. A first pull can take minutes; a `pull waiting` line appears each minute. A 360 s timeout leaves fetched layers in place, so a second `feiyi`-only dispatch resumes.
3. `docker inspect feiyi --format '{{.HostConfig.Memory}} {{.HostConfig.CpuShares}} {{.HostConfig.OomScoreAdj}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}'` prints `671088640 1024 -500 1750000000 320`. Both volumes are mounted; no socket mount. Record `cat` of the container's `cpu.weight` and `pids.peak`, and `docker images` shows `sudtanj/feiyi:prev` after a second pull of a new image.
4. Host protection: `cat /proc/$(pidof dockerd)/oom_score_adj` prints `-900`; the same for `sshd` and `containerd`. `iptables -S GCPVM_FEIYI` shows the three rules; port 6768 answers from the tailnet and from `lo` and is refused from another VPC host.
5. Password: tick `feiyi` with `PASEO_PASSWORD` set to `-`, then 23 characters. Both fail naming `PASEO_PASSWORD` before the pull; the running container is untouched.
6. Migration, on the volume copy if possible: with an old `paseo-lite` container present, it is stopped first, feiyi starts on the same volumes, and the old container and image are removed after about 5 s. Rollback: occupy port 6768 with another process; expect the old container started again and a red run.
7. Second dispatch, same secrets: `container unchanged`, same `State.StartedAt`. Change one secret and dispatch: `container changed`.
8. With host swap off (only on a copy): the log says `swap none`; no `/swapfile` appears.

## 7. All three, stop on failure, load (AC-006, AC-031)

1. Tick all three on a converged VM: three summaries in order, all `unchanged`, under 5 minutes. A first run on a bare VM is three separate dispatches; the three remote ceilings (180, 480, 900 s) exceed the 20-minute job cap together.
2. Break `TS_AUTHKEY` on a VM that is not logged in and tick all three: `tailscale` fails and the others never start.
3. Load: run a runner job that needs about 300 MiB while feiyi has work. feiyi `OOMKilled` stays `false`, its restart count does not move, and the job finishes from swap (read the runner's `mem peak, swap peak, oom_kill` line). Read `/proc/pressure/memory` during the job: if `some avg10` stays above 20, the VM is swapping hard; tell the lead.

## 8. Read the first ten runs (AC-027, SC-004)

Read the Loki output of the first ten dispatches by hand. Only `gcp-vm-<script>:` or `vm-runner:` lines and the fixed `gcp-vm-run:` messages may appear. Look for any token or key fragment, IP address, hostname, tailnet or node name, tag, login URL, container id or URL. One hit: stop, rotate the value, fix the script.

## 9. Reboot (decision 1)

After a VM stop and start: feiyi comes back through its Docker restart policy. `/etc/systemd/system/tailscaled.service`, the sysctl file, zram, the `/proc` OOM values and the `GCPVM_FEIYI` chain are expected to be gone (confirm: this check tests the claim). Re-dispatch `tailscale` then `feiyi`. Until then, port 6768 relies on the password alone.

## 10. After 14 and 30 days

- 14 days: feiyi `RestartCount` and `OOMKilled` zero while the runner ran at least 5 jobs (SC-003). Keep the `vm` environment until now.
- 30 days: at least one dispatch with `feiyi` or `tailscale` ticked, and no use of the `infrastructure-tools` scripts on this VM (SC-005).
- Runner: if any of the first 5 jobs after the 160m cap is OOM-killed or takes more than three times as long as before, move the cap to 192m (SC-006).

## 11. Delete the old environment

14 days after the first green run and a green weekly `vm-setup`: delete `vm`. Keep the old token value recoverable in Bitwarden until then, because a revert of the pull request needs `vm` and its secret.

## Drift check (any time)

On a scratch branch, change one word in the `runner` block of `gcp-vm-run.yml`: `tests/repo.sh` must fail with `vmrun-drift`. Remove one name from `DILU_KEYS`: it must fail with `vmrun-keys`. Discard the branch.
