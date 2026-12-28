# Quickstart: check that gcp-vm-run works

Placeholders only. Every live check runs after the pull request merges, because GitHub shows a `workflow_dispatch` workflow only once its file is on the default branch. Do not run suites, Docker builds or `tests/repo.sh` on the 1 GB VM.

## Before merge (CI, no VM)

The `test` job must print its `ok repo:` line. Also check:

- `git diff <base> -- scripts/gcp/bootstrap.sh specs/001-ci-vm-iap specs/002-vm-gh-runner specs/006-docker-images specs/007-feiyi-image specs/008-vm-run` prints nothing (AC-002).
- `git diff <base> -- .github/workflows/ci.yml` shows three changed lines.
- `tests/public.sh` is green.
- Read `scripts/gcp-vm/feiyi.sh` against `init-feiyi.sh` once, function by function, with the legacy rollback in mind (R6).

## 1. Owner settings and Bitwarden (before merge)

1. Create the environment `gcp-vm`: deployment branches "Selected branches", exactly `main`, no wildcard. Add `BWS_ACCESS_TOKEN` (move it from `vm`). It is the only secret.
2. In Bitwarden, create the 22 keys that `vm-setup` does not use: `TS_AUTHKEY TS_HOSTNAME TS_PING_PEER CODEX_BASE_URL CODEX_API_KEY CODEX_MODEL CODEX_MAX_TOKEN GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE FEIYI_BACKUP_INTERVAL_SECS`. `CODEX_API_KEY` and `GH_TOKEN` need real values to run `feiyi`; `TS_AUTHKEY` needs one to run `tailscale` on a VM that is not yet on the tailnet. Leave unused keys empty.
3. Confirm Bitwarden accepts an empty value and the machine account can read the new keys. If an empty value is refused, stop and tell the engineer, who switches to one `dilu-env` step per script (plan, open risk 1).
4. On the VM, copy the two feiyi volumes (`paseo-lite-home`, `paseo-workspace`) to a tarball outside Docker. Note the size and where it is.
5. Rulesets for `main`, repository secrets and the PAT scope are as in 008 quickstart 1 and do not change.

## 2. The rename went through (AC-001, AC-003, AC-011)

1. Merge. Open the `vm-setup` run on `main`. It runs in `gcp-vm` and ends green.
2. On the VM: `docker inspect gh-runner --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.CpuShares}} {{.HostConfig.OomScoreAdj}}'` prints `167772160 536870912 128 1000`. The runner was recreated only after it was idle. The runner shows `online`.
3. Error case (before step 1 of this section, or on a copy of the repository settings): with `gcp-vm` missing, `vm-setup` fails at the Bitwarden step before any SSH call, and no step names a VM.
4. Delete the old `vm` environment only after this run is green.

## 3. Nothing ticked (AC-005)

Run workflow on `main` with no box ticked. Expect red in `Select scripts` with `gcp-vm-run: tick at least one script`. The next step does not start; no Bitwarden or SSH call appears.

## 4. Branch with the guard removed is refused (008 H1, AC-007)

Push a throwaway branch that deletes the job `if:` line, dispatch it with `runner` ticked. Expect GitHub to refuse ("branch not allowed to deploy to gcp-vm") before any step. Delete the branch.

## 5. tailscale (AC-021 to AC-025)

1. Dispatch from `main` with `tailscale` ticked. Expect `gcp-vm-tailscale:` lines for each step, ending `ok install` on a bare VM, and nothing else: no address, name or tailnet.
2. On the VM: `tailscaled` active, `tailscale0` up, a tailnet IPv4. The identity block is in `/var/log/gcp-vm-tailscale.log`, not in Actions.
3. Dispatch again. Expect every step `unchanged` and no `tailscaled` restart (`systemctl show tailscaled -p ActiveEnterTimestamp` did not move).
4. Error cases, one at a time: empty `TS_AUTHKEY` on a VM with no login (expect failure naming `TS_AUTHKEY`, host network untouched); a `TS_PING_PEER` that does not answer (expect failure); a peer advertising a route that covers the metadata server (expect `routes changed`, accept-routes off).
5. Read the unit: `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`.

## 6. feiyi (AC-012 to AC-020, AC-026, AC-029)

1. Dispatch with `feiyi` ticked. Expect `gcp-vm-feiyi:` step lines. A first pull can take minutes; a `pull waiting` line appears about every minute. If it times out at 360 s, tick `feiyi` alone and retry (decision 2).
2. On the VM: `docker inspect feiyi --format '{{.HostConfig.Memory}} {{.HostConfig.CpuShares}} {{.HostConfig.OomScoreAdj}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}'` prints `671088640 1024 -500 1750000000 320`. The two volumes are mounted. No Docker socket mount.
3. With an old `paseo-lite` container present: expect it stopped first, feiyi started on the same volumes, the old container and image removed after about 5 s. Take this check on the volume copy if one exists (R6). Rollback check: make the new container fail to start (for example, occupy port 6768 on the copy) and expect the old container running again and a failed run.
4. Second dispatch with the same secrets: expect `container unchanged` and an unchanged `State.StartedAt`.
5. Change one secret in Bitwarden, dispatch: expect `changed` and a recreate.
6. Error cases: empty `CODEX_API_KEY` (fails before the pull, running container untouched); a `DNS64_MODE`-style bad value cannot be set from the workflow, so the AC-019 check is code review of the `case` blocks.
7. With host swap off (only if safe on a copy): expect `swap none` in the log, no `/swapfile`.

## 7. All three, and stop on failure (AC-006, AC-031)

1. Tick all three on a converged VM: three summaries in the order tailscale, feiyi, runner, each `unchanged`. Wall time under 5 minutes (SC-002).
2. Break `TS_AUTHKEY` on a VM with no login and tick all three: `tailscale` fails, `feiyi` and `runner` never start.
3. Load check: start a runner job that needs about 300 MiB while feiyi has work. feiyi `OOMKilled` stays `false` and its restart count does not change; the runner finishes from swap (read its `mem peak, swap peak, oom_kill` line).

## 8. Read the first ten logs (AC-027, SC-004)

Read the Actions log of each of the first ten dispatches by hand. Only `gcp-vm-<script>:` or `vm-runner:` lines and the fixed workflow messages may appear. Search for: any token or key fragment, an IP address, a hostname, a tailnet or node name, a tag, a container id, a URL. One hit means stop, rotate the value and fix the script.

## 9. Reboot (open question 1, decision 1)

Look at the VM once: after a stop and start, check whether `/etc/systemd/system/tailscaled.service`, the `oom.conf` drop-ins and zram survive (`swapon --show`). The decision is already "accept and re-run by hand". If the files persist, update the README limitation to say so.

## 10. After 14 and 30 days

- 14 days: feiyi `RestartCount` and `OOMKilled` zero while the runner ran at least 5 jobs (SC-003). A feiyi OOM means re-cut the caps.
- 30 days: at least one dispatch with `feiyi` or `tailscale` ticked, and no use of the `infrastructure-tools` scripts on this VM (SC-005). More than 1 job in 10 OOM-killed in the runner means move 160m to 192m (SC-006).

## Drift check (any time)

On a scratch branch, change one word in the `runner` block of `gcp-vm-run.yml`: `tests/repo.sh` must fail with `vmrun-drift` and name the line. Remove one key from `DILU_KEYS`: it must fail with `vmrun-keys`. Discard the branch.
