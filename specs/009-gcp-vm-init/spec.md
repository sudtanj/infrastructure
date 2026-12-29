# Feature Specification: GCP VM init for tailscale and feiyi, rebalanced with the runner, scripts renamed to gcp-vm

**Feature Branch**: `009-gcp-vm-init`

**Created**: 2026-12-28

**Status**: Draft (planning only: no script, workflow or test is written by this work). Builds on `007-feiyi-image` and `008-vm-run`.

**Input**: User description: "create init feiyi bash script, use reference from infrastructure tools, balance out the resource between gh runner and feiyi, feiyi should be the dominant resource usage, also add init tailscale similar to what on infrastructure tools, also make vm-run become gcp-vm-run so we can focus all the script in here for gcp since i will also add another script for another specific platform, please rename the folder as well to reflect that"

## Who and why

The reader is the repository owner, who runs one free-tier GCP VM (1 GB RAM, 2 shared vCPU) that hosts three things: a GitHub Actions runner, the feiyi daemon and Tailscale. This repository deploys the runner. A second repository (`infrastructure-tools`) deploys feiyi and Tailscale with two hand-run scripts, `init-feiyi.sh` (704 lines) and `init-tailscale.sh` (761 lines). The owner wants all VM scripts for this platform in one repository, driven from the manual `vm-run` workflow, and wants the memory split changed so feiyi, not CI, is the main tenant.

Evidence:

- `scripts/vm/runner.sh` starts the runner with `--memory 256m --memory-swap 512m`, `--cpu-shares 128`, `--oom-score-adj 1000`. On 1 GB that is a quarter of the RAM for a job runner, while `init-feiyi.sh` sizes feiyi from what is left (`MemTotal - 120 MB`, floor 640 MB) and then loses RAM to the runner it never knew about.
- `.github/workflows/vm-run.yml` has one checkbox, `runner`. The workflow text is the allowlist (008 FR-003): adding a script is one input, one `env:` line, one `if` block and one step-2 term, guarded by `tests/repo.sh`.
- `scripts/vm/runner.sh` already owns host swap (2 GiB file in `/mnt/stateful_partition`, swappiness 20) and the firewall. The VM is a Container-Optimized OS image (the swap path and `boot.sh` say so; `init-tailscale.sh` says "e2-micro / COS").
- The reference scripts print the tailnet name, node name, tailnet IP, hostname, kernel and container ids. This repository is public and its Actions logs are public.
- The names say "vm" with no platform. The owner will add scripts for another platform, so `scripts/vm/`, `vm-run.yml` and the `vm` environment need a `gcp-` prefix now, while the rename is still cheap.

This feature is a hypothesis: one repository and one manual workflow can deploy the whole VM, with feiyi dominant, without breaking the runner. Success Criteria say how it is measured.

## Clarifications

### Session 2026-12-28 (owner decisions, not open for debate)

- **Rename**. `scripts/vm/` becomes `scripts/gcp-vm/`. `.github/workflows/vm-run.yml` becomes `gcp-vm-run.yml`. The GitHub environment stays `vm`. Every reference follows: `ci.yml` `vm-setup`, the `tests/repo.sh` rules and fixtures, README, `CLAUDE.md`, the constitution and the `boot.sh` paths. `scripts/gcp/bootstrap.sh` (owner-side project bootstrap) stays. Folders under `specs/` are history and are not rewritten.
- **Resources on the VM** (1 GB RAM, 2 shared vCPU, the 2 GiB host swap file). feiyi: `--memory 640m`, `--cpu-shares 1024`, `--oom-score-adj -500`. Runner: `--memory 160m`, `--cpu-shares 128` and `--oom-score-adj 1000` unchanged. Tailscale runs on the host and uses about 40 MB. feiyi must be the dominant user and CI must never starve it.
- **init feiyi** is a full port of `init-feiyi.sh`: zram, automatic DNS64, the Turso backup secrets, the legacy `paseo-lite` migration that reuses the volumes, debug lines that redact secrets, the pull timeout and live OOM score writes. One exception: fixed `640m` and CPU caps replace its auto-sizing. Image `sudtanj/feiyi` (feature 007). It reuses the existing container volumes so agents, logins and state survive.
- **init tailscale** is a port of `init-tailscale.sh`: host binary under `/var/lib/docker`, systemd unit, exit node, accept routes with the VPC-gateway guard, DNS64, the ping-peer check and the check interval.
- **Triggering**: new boolean checkboxes `feiyi` and `tailscale` in `gcp-vm-run.yml` next to `runner`, in a fixed order, stop on fail. The push-triggered `vm-setup` keeps `setup.sh` plus `runner.sh`.
- **Secrets** come from Bitwarden through `dilu-env` in the `vm` environment, with the key names the reference scripts use. They travel to the VM over SSH stdin, never on a command line, and are never printed.
- `infrastructure-tools` is left alone. Both repositories deploy to the same VM and the last run wins (accepted risk R1).

### Session 2026-12-28 (PM calls)

- **Order is tailscale, feiyi, runner.** Tailscale first, because feiyi's final check of the Codex endpoint may need the tailnet route. I looked for a reason to put the runner before feiyi (the runner step creates the host swap on a bare VM) and rejected it: the push-triggered `vm-setup` already runs `runner.sh` on every merge, so swap exists. Stop-on-fail stays as decided, so a failing earlier script blocks the later ones; R4 records the cost.
- **File names follow the 008 allowlist rule** (input `<x>` runs `scripts/gcp-vm/<x>.sh`): `tailscale.sh`, `feiyi.sh`, `runner.sh`.
- **Rebalancing needs `runner.sh` only.** `setup.sh` keeps its marker step and changes only its path. The runner container flags change, so `runner.sh` bumps `CONFIG_REV` and the next push-triggered `vm-setup` recreates the container with the new cap. The runner's `--memory-swap` becomes `512m`: 160m of RAM plus 352m of swap, the same 512m ceiling it has today, so a job that needs more than 160m runs from swap instead of dying. The one-shot registration container keeps its 256m cap (it exists for seconds and only when a token is issued).
- **Secrets never reach a `docker run` argument.** The reference passes `-e NAME=value`, which shows in `ps` on the VM. The port passes them with `--env-file` on a root-only file in tmpfs, deleted at once (`docker inspect` still shows them to root, as it does today).
- **The log carries status lines only.** (Step output reaches Loki, not the Actions page.) The reference prints debug detail. The port sends all detail (hostname, addresses, tailnet and node names, tags, container ids, host snapshot) to a log file on the VM and sends only `gcp-vm-<script>: <step> <unchanged|changed|failed>` lines to the SSH session, the convention of `runner.sh` (fd 3). The VM log always holds the detail.
- **Fixed caps beyond the three the owner named**, to be confirmed in plan: feiyi `--cpus 1.75` (reference formula for 2 vCPU), `--memory-reservation 512m` (80 percent of 640m), `--memory-swap` equal to 640m plus the zram size up to 512m, or 640m when zram is absent (reference behaviour: a clean OOM kill and auto-restart beat disk thrash), Tailscale unit `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`.
- **Host swap stays owned by `runner.sh`.** `feiyi.sh` does not create `/swapfile` or set `vm.swappiness` (the reference sets 10, `runner.sh` sets 20, and the COS root is read-only). It reports `swap none` when no swap is active and continues.
- **Per-script secrets.** A script's workflow block sends only the keys that script reads (FR-010). An unticked script's block never runs, so its secrets never reach the VM. There is no second allowlist on the VM (review decision L6).

### Session 2026-12-28 (review decisions, final)

Applied after the devops, security and critic reviews (`assessment-devops.md`, `assessment-security.md`, `critique.md`). Where an older line below says otherwise, this list wins and the older line has been edited to match.

- **Baseline first.** `vm-setup` has been red on `main` since the runner landed (status 2, about 2 s after `dilu-env` starts). One green push run is a precondition of this feature (plan T000, quickstart 0). Host swap may not exist yet; `feiyi.sh` treats "no host swap" as a normal case.
- **Logs.** `dilu-env` sends step output to Grafana Loki, not to the Actions page. All "read the log" checks read Loki by run id. The rule that no tailnet detail, address or name reaches that stream stays.
- **feiyi must be authenticated and firewalled.** `PASEO_PASSWORD` is required and non-empty (no length rule since 2026-12-29, owner decision). Port 6768 is limited to `lo` and `tailscale0` by a script-owned iptables chain.
- **OOM protection** is written live to `/proc/<pid>/oom_score_adj` (`-900` for `dockerd`, `containerd`, `sshd`, `tailscaled`). No systemd drop-ins. The kernel clamps -500 and -900 to the same lowest score, so the only ordering is "the runner dies first".
- **Reboot**: accepted. `/etc` is lost on COS. feiyi returns by its Docker restart policy; Tailscale, zram, the OOM values and the firewall chain stay gone until the next run by hand.
- **Cancel and SIGPIPE**: both new scripts ignore SIGPIPE; feiyi restores the legacy container on TERM, HUP, INT and error; remote ceilings are tailscale 180 s, feiyi 480 s, runner 900 s with `-k 45` on the new two. The three ceilings still sum to more than the 20-minute job cap; a first run on a bare VM is three dispatches.
- **Dead knobs removed**: `FORCE`, `TS_FORCE_REAUTH`, `TS_CHECK_MINUTES`, `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `TS_DNS64`, `DNS64_MODE`, `INIT_DEBUG`, `PASEO_DOCKER_SOCKET`, `DOCKER_SOCK`, `TS_HOSTNAME`, `TS_PING_PEER`, `CODEX_MAX_TOKEN`, `FEIYI_BACKUP_INTERVAL_SECS` are no longer settings. Exit node and accept-routes stay on, DNS64 stays automatic, the Docker socket is never mounted.
- **Accepted risks**: exit node and accepted routes reach the VPC (M-1); host-network feiyi can reach the metadata server (M-2), mitigated by a VM service account with minimal scopes; `sudtanj/feiyi:latest` is pulled by tag (M-3, owner decision in 007); one `dilu-env` step loads the keys of the ticked scripts (M-6).
- **Tests**: `tests/gcp-vm-init.sh` runs both scripts against stubs. `tests/repo.sh` keeps the workflow rules and about 12 fixtures. No old-name rule; AC-001 is a review check.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Rename to gcp-vm without breaking the deploy (Priority: P1)

The owner merges the rename after creating the `vm` environment. The next push-triggered `vm-setup` runs `scripts/gcp-vm/setup.sh` and `runner.sh` in `vm`, goes green, and recreates the runner with the 160m cap. `gcp-vm-run` replaces `vm-run` in the Actions list.

**Why this priority**: Every later story builds on the new names, and a missed reference breaks the weekly deploy.

**Independent Test**: `tests/repo.sh` finds no `scripts/vm/` or `environment: vm` outside `specs/`; after merge, `vm-setup` goes green and `docker inspect` on the VM shows `Memory` 167772160.

**Acceptance Scenarios**:

1. **Given** the `vm` environment holds `BWS_ACCESS_TOKEN`, **When** the rename merges, **Then** `vm-setup` runs in `vm` and ends green.
2. **Given** the environment does not exist when the rename merges, **When** `vm-setup` starts, **Then** it fails at the Bitwarden step (secret empty) and the owner steps say to create it first.

---

### User Story 2 - Bring up Tailscale from the workflow (Priority: P1)

The owner ticks `tailscale` and runs `gcp-vm-run` from `main`. The VM installs or updates Tailscale on the boot disk, writes the systemd unit with its memory and CPU limits, joins the tailnet with the OAuth client secret `TAILSCALE_OAUTH_CLIENT_SECRET` as a persistent, pre-approved node tagged by `TAILSCALE_TAGS`, advertises an exit node, accepts routes unless one captures the VPC gateway or metadata server, and checks that peers answer.

**Why this priority**: feiyi's Codex endpoint is often reached over the tailnet, and Tailscale is the owner's way into the VM.

**Independent Test**: first run on a VM with no Tailscale: green, `tailscale0` up. Second run: every step `unchanged`, `tailscaled` not restarted.

**Acceptance Scenarios**:

1. **Given** a VM without Tailscale and a valid key, **When** `tailscale` runs, **Then** the node is online with a tailnet IPv4 and the summary names action `install`.
2. **Given** the node is already authenticated, **When** it runs again within `TS_CHECK_MINUTES`, **Then** it skips the network version check and restarts nothing.
3. **Given** a peer advertises a range that covers the metadata server, **When** the route check runs, **Then** accept-routes is turned off and the run says so.
4. **Given** no key and no earlier login, **When** it runs, **Then** it fails and names the missing key.

---

### User Story 3 - Bring up feiyi, dominant on the VM (Priority: P1)

The owner ticks `feiyi`. The VM pulls `sudtanj/feiyi:latest`, then replaces the container with the fixed caps, reusing the existing volumes. If an old `paseo-lite` container exists, it is stopped, replaced and removed once feiyi has stayed up, with a rollback if feiyi does not start.

**Why this priority**: This is the feature's purpose.

**Independent Test**: on the VM, `docker inspect feiyi` shows memory 640 MiB, CPU shares 1024, OOM score adjust -500, volumes `paseo-lite-home` and `paseo-workspace`; a second run prints `unchanged - container left running` and does not restart it.

**Acceptance Scenarios**:

1. **Given** no feiyi and no legacy container, **When** `feiyi` runs, **Then** feiyi is running with the fixed caps and the volumes are created.
2. **Given** a running `paseo-lite` container, **When** `feiyi` runs, **Then** it is stopped gracefully, feiyi starts on the same volumes, and the old container and image are removed after feiyi has run 5 seconds without a restart.
3. **Given** feiyi does not start, **When** the legacy container exists, **Then** the legacy container is running again and the run fails.
4. **Given** a secret changed in Bitwarden, **When** `feiyi` runs, **Then** the container is recreated (the config hash differs) and no secret value appears in the step output (Loki).

---

### User Story 4 - CI yields to feiyi (Priority: P1)

A runner job that wants more memory than 160m uses swap; under CPU contention feiyi gets eight times the share; under host memory pressure the kernel kills the runner first.

**Why this priority**: "feiyi must never be starved by CI" is the owner's requirement.

**Independent Test**: `docker inspect` on both containers shows the flags in FR-004 and FR-005; the runner's own `mem peak` line shows no OOM kill on a normal job.

**Acceptance Scenarios**:

1. **Given** the merge has recreated the runner, **When** its flags are read, **Then** they are `--memory 160m --memory-swap 512m --cpu-shares 128 --oom-score-adj 1000`.
2. **Given** a job needs 300 MiB, **When** it runs, **Then** it finishes (slower, in swap) and feiyi's restart count does not change.

---

### User Story 5 - Tick several scripts in one run (Priority: P2)

The owner ticks all three. They run tailscale, feiyi, runner, one at a time. If one fails, the next does not start.

**Independent Test**: tick all three on a converged VM: three `unchanged` summaries in that order. Break the tailscale key: feiyi and runner never start.

---

### Edge Cases

Answers to the `feiyi-edge-cases` checklist, one line per group.

- **Inputs**: applies, handled. Checkboxes only (008 AC-009). Secret values are single-line: a value with any control character, or over 4096 characters, is refused before that script runs (AC-014; scripts ticked earlier have already run; NUL cannot exist in an environment variable). Empty optional keys count as unset (AC-015). Zero, one and all three ticked are all valid; zero fails fast (008 AC-002).
- **State**: applies, handled. First run on a VM with nothing, rerun on a converged VM (idempotent, `unchanged`), the legacy `paseo-lite` migration on existing volumes, and a crash mid-run: the legacy container is restored on failure, on TERM, HUP and INT, and a dropped SSH session (SIGPIPE ignored) lets the script finish or restore by itself; after a KILL the next run repeats the migration and deletes a stale env file; a killed Tailscale update restores the `.bak` binaries; a half-written unit is rewritten on the next run. A truncated stream is a syntax error and runs nothing, because only comments, `main()` and the final call sit at top level (FR-002).
- **Time and concurrency**: applies, handled. The shared `vm-setup` concurrency group serialises runs in this repository. Each script holds its own `flock` on the VM. The other repository's pipeline is not serialised with this one (R1). Every external call has a bound: pull 360 s, Docker preflight 20 s, `timeout -k` on each VM session, `curl -m` on every request, job `timeout-minutes` 20 (R3).
- **Resources**: applies, handled. This feature is the resource budget: feiyi 640m, runner 160m, Tailscale at most 80M (limit, normal use about 40M), against about 950 MiB of usable RAM and a COS base of an estimated 200 to 300 MiB. That is oversubscribed by 130 to 230 MiB by design; the difference goes to zram (compressed RAM) and the disk swap file, so the failure mode under pressure is a swap storm, not a clean kill. The kernel clamps -500 and -900 to the same lowest score, so the only ordering is "the runner first". The first live step measures the base (quickstart 6). Disk: the Tailscale tarball cache keeps one file, Docker log files rotate (5m x 2 for feiyi), the pull log is removed. An image pull on a throttled VM that stalls ends with a named error.
- **Permissions and trust boundaries**: applies, handled. Anyone with write access can press Run workflow; `gcp-vm` is limited to `main` (owner step) and each script receives only its own keys. Secrets reach the VM on stdin, reach Docker through an env file, and appear in no argument. The Docker socket is never mounted. Port 6768 needs a non-empty password and is firewalled to `lo` and `tailscale0`. Step output reaches Loki, and carries no address, name or tailnet detail.
- **UI**: applies, partly. The run form shows three unticked checkboxes. A job skipped on a wrong ref is the one unclear state, as in 008.

## Requirements *(mandatory)*

### Functional Requirements

**Rename**

- **FR-001**: `git mv` `scripts/vm/` to `scripts/gcp-vm/` and `.github/workflows/vm-run.yml` to `gcp-vm-run.yml`. The workflow `name:` and its job become `gcp-vm-run`, and its messages say `gcp-vm-run:`. The environment named in `ci.yml` and `gcp-vm-run.yml` stays `vm`. `scripts/gcp/bootstrap.sh` and every file under `specs/` stay unedited. The job `vm-setup` and the concurrency group `vm-setup` keep their names.
- **FR-002**: Every reference follows the rename: `ci.yml` (script paths, environment), `tests/repo.sh` (rules, fixtures, the exact-lines allowlist, the exec-bit scan), `tests/public.sh` if it names a path, `README.md`, `CLAUDE.md`, the comments of `setup.sh`, `runner.sh` and `boot.sh`, and the `boot.sh` path in owner steps. The constitution names none of them and is not edited. A search outside `specs/` finds no `scripts/vm/`, no `vm-run` as a name (`vm-runner` is a different name and stays) and no `environment: vm`, except the comment in `docker-images/gh-runner/probe.sh`, which is left alone so the gh-runner image is not republished.

**Scripts**

- **FR-003**: Each new script follows the `runner.sh` and `setup.sh` convention: comments, `main()` and the final call at top level; `umask 077`; a per-script lock under `/run`; `trap '''' PIPE` so a dropped session cannot kill it; `exec 3>&1` with detail to a log under `/var/log` (size-capped) and only `gcp-vm-<script>: <step> <unchanged|changed|failed|skipped>` lines on fd 3, where `say` takes literals only and never fails the script; a step label and an `ERR` trap that names the step and line; every step checks state first. Secret values are never echoed, never set in a traced shell (`set +x`), and the VM log is written under `umask 077`. The wrapper sends stderr to `/dev/null` until the script opens its log.
- **FR-004**: `scripts/gcp-vm/feiyi.sh` ports `init-feiyi.sh` in full, with these differences only: (a) container caps `--memory 640m`, `--cpu-shares 1024`, `--oom-score-adj -500`, `--cpus 1.75`, `--memory-reservation 512m`, no auto-sizing and no `MEM_MB`, `CPU_LIMIT`, `HOST_RESERVE_MB` override; (f) `PASEO_PASSWORD` is required (non-empty) and port 6768 is limited to `lo` and `tailscale0` by a script-owned iptables chain whose jump sits after the runner's `GHR_IN` jump, which stays `INPUT` row 1; (g) OOM protection by live `/proc/<pid>/oom_score_adj` writes, no drop-ins; (h) no Docker socket mount and no `INIT_DEBUG`; (i) SIGPIPE ignored, legacy restored on error and signals; (b) no host swap file and no swappiness (host swap belongs to `runner.sh`); (c) the output rule in FR-003; (d) secrets by env file (FR-011); (e) `--pids-limit` fixed at 320, the reference's value for 640m. It keeps: image `sudtanj/feiyi:latest`, container `feiyi`, volumes `paseo-lite-home` and `paseo-workspace`, port 6768, zram, automatic DNS64, the Turso backup keys, the legacy migration with rollback, the config hash that skips a restart, the pull timeout (cut to 360 s, R3), the 20 s Docker preflight, the `-900` OOM score for `sshd`, `containerd` and `docker` processes, redaction of every captured Docker error, the Codex endpoint check that never fails the run, and the Codex config seeding. The CONFIG_REV label is bumped whenever a flag changes.
- **FR-005**: The final state on the VM MUST satisfy: feiyi `Memory` = 640 MiB, `CpuShares` = 1024, `OomScoreAdj` = -500; runner `Memory` = 160 MiB, `MemorySwap` = 512 MiB, `CpuShares` = 128, `OomScoreAdj` = 1000. The cap constants appear once each in their script, with a comment naming the budget (640 + 160 + 80 = 880 MB of caps on a 1 GB VM).
- **FR-006**: `scripts/gcp-vm/runner.sh` changes `--memory 256m --memory-swap 512m` to `--memory 160m --memory-swap 512m` on the runner container, and bumps `CONFIG_REV` from 5 to 6 so a converged VM recreates it (waiting for an idle runner, as it does now). Nothing else in `runner.sh` changes beyond the rename. The registration container keeps 256m.
- **FR-007**: `scripts/gcp-vm/tailscale.sh` ports `init-tailscale.sh`: host binaries under `/var/lib/docker/tailscale-bin` (reuse an existing install dir first), exec-capable directory handling (bind mount, remount `exec`, tmpfs last resort), version check every 720 minutes (a constant), the published `.sha256` checked before extraction, install and update with backup restore, the sysctl file for exit-node forwarding with the `accept_ra` guard, the systemd unit with its limits (FR-005 budget), `systemctl enable`, authentication with `TAILSCALE_OAUTH_CLIENT_SECRET` passed as `--auth-key=file:` (fails closed if the installed version lacks it; `?ephemeral=false&preauthorized=true` is appended unless the secret holds a `?`) and `--advertise-tags=$TAILSCALE_TAGS` (required and validated for a first login, not for a logged-in node), exit node (always on), accept routes (always on) with the VPC-gateway and metadata-server guard, automatic DNS64, the health checks, the peer check (warning only), and the registered-identity check. Output follows FR-003: the identity block (tailnet name, node name, IP, tags) goes to the VM log only.
- **FR-008**: The ported scripts print nothing that names a project, VM, zone, address, account, tailnet or node to the SSH session (constitution VI, public logs).

**Workflow**

- **FR-009**: `gcp-vm-run.yml` has three boolean inputs in this order: `tailscale`, `feiyi`, `runner`, each default `false`, each with a description that names the file only (`tailscale.sh`, `feiyi.sh`, `runner.sh`). Each has one job-level `env:` line, one `if [[ $RUN_<INPUT> == true ]]; then ... fi` block in the run step, in that textual order, and one term in the step-2 check. Order of execution is textual order. All 008 rules remain: only `workflow_dispatch`; `main` only; `environment: vm`; the same dilu-runner digest as `ci.yml`; SHA-pinned checkout with `persist-credentials: false`; `timeout-minutes` 20 or less; the `vm-setup` concurrency group with `cancel-in-progress: false`; no `${{ }}` in a `run:` block; `-euo pipefail`; stop on first failure.
- **FR-010**: `DILU_KEYS` of `gcp-vm-run` is built from the inputs: the four GCP keys of `vm-setup` always, then the group of each ticked script, in the order `tailscale`, `feiyi`, `runner`, each group gated on its own input. A run loads only the keys of its ticked scripts. A script's block forwards only its own keys, and only the keys that are non-empty. Every key exists in Bitwarden with a non-empty value: a key the owner does not use holds the placeholder `-`, which each script maps to unset right after reading it. Required keys (`CODEX_API_KEY`, `GH_TOKEN`, `PASEO_PASSWORD`) hold real values. The list is trimmed to what the scripts read; tuning values are script constants. Anything absent is unset on the VM.
  - `tailscale`: `TAILSCALE_OAUTH_CLIENT_SECRET`, `TAILSCALE_TAGS`.
  - `feiyi`: `CODEX_BASE_URL`, `CODEX_API_KEY`, `CODEX_MODEL`, `GH_TOKEN`, `GH_USERNAME`, `GH_EMAIL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`, `CLAUDE_CODE_OAUTH_TOKEN`, `PASEO_PASSWORD`, `PASEO_APP_BASE_URL`, `PASEO_ZILONG_MCP_URL`, `FEIYI_BACKUP_TURSO_URL`, `FEIYI_BACKUP_TURSO_TOKEN`, `FEIYI_BACKUP_PASSPHRASE`. Required to run: `CODEX_API_KEY`, `GH_TOKEN`, `PASEO_PASSWORD`.
  - `runner`: `GH_RUNNER_PAT`, `GH_RUNNER_REPO`, as in `vm-setup`.
  The `DILU_KEYS` check in `tests/repo.sh` parses the four keys and the three gated groups, and pins each group to the list above with no duplicate.
- **FR-011**: The `tailscale` and `feiyi` blocks send secrets in one SSH session over stdin: a header of `NAME=value` lines, one per forwarded non-empty key, a blank line, then the script text. The workflow side refuses a value with any control character or over 4096 characters, naming the key. The VM side reads the header with `read` and exports each line as `GCPVM_IN_<line>`; the script reads its own names, then unsets every `GCPVM_IN_*`. There is no second allowlist on the VM: the block sends only its own keys and the exact-lines test pins them. No value appears in `--command`, in `ps`, in `set -x` output, in `GITHUB_ENV`, `GITHUB_OUTPUT` or `GITHUB_PATH`. `feiyi.sh` hands values to `docker run` through `--env-file` on a root-only file in `/run`, removed at once, on any exit, and (if a KILL skipped the trap) at the start of the next run; the Codex seed script gets its two values on stdin. `tailscale.sh` hands the key to `tailscale up` as `--auth-key=file:` on a root-only file and fails if that form is unsupported.
- **FR-012**: The run step's exact-lines allowlist in `tests/repo.sh` gains the lines of the `tailscale` and `feiyi` blocks and keeps the `runner` block verbatim equal to `vm-setup`'s runner lines (008 FR-012, AC-012). No comment, `set +e`, `trap` or `|| true` may sit in the run block. The VM-side `--command` strings carry `timeout`: tailscale 180 s and feiyi 480 s with `-k 45`, runner 900 s with `-k 10` (unchanged).
- **FR-013**: `tests/repo.sh` fails on: an input, `env:` line, `if` block or step-2 term missing its partner; an input order other than `tailscale`, `feiyi`, `runner`; a `scripts/gcp-vm/*.sh` named in the workflow that is not a file or is `setup.sh` or `boot.sh`; and a forwarded key that is not in `DILU_KEYS`. Its existing `vm-setup` rules (job count, guard, steps) stay, changed only by the new path and environment name. There is no old-name rule: AC-001 is a review check. `tests/gcp-vm-init.sh` runs both scripts against stubs.
- **FR-014**: The push-triggered `vm-setup` keeps `setup.sh` plus `runner.sh` and gains no `tailscale` or `feiyi` step.

**Docs**

- **FR-015**: README documents: the new names, how to run each script by hand and the fixed order, the resource budget table, the Bitwarden keys per script, the owner steps below, and the accepted risks. `CLAUDE.md` and the constitution use the new names. No real project ID, VM name, zone, email, tailnet or private repository name appears in any tracked file or commit.

### Key Entities

- **Script block**: input, `env:` line, step-2 term, `if` block and, for `tailscale` and `feiyi`, a forwarded key list.
- **Resource budget**: the four caps in FR-005 plus the Tailscale unit limits.
- **Legacy container**: the pre-rename `paseo-lite` container, stopped and replaced, never deleted before feiyi is stable.

## Acceptance Criteria

"Static" tests are in `tests/repo.sh`, text only, in dilu-runner (bash builtins). "Live" checks need the VM and run by dispatch after merge. Nobody runs a suite, Docker or a build on the 1 GB VM.

| ID | Criterion | Test |
|----|-----------|------|
| AC-001 | WHEN the repository is searched outside `specs/`, THE SYSTEM SHALL show no `scripts/vm/`, no `vm-run` as a name and no `environment: vm`, except the comment in `docker-images/gh-runner/probe.sh` | Review check (manual search in T001, scoped, and T008, full tree) |
| AC-002 | WHEN `scripts/gcp/bootstrap.sh` and the folders under `specs/` are compared with the base branch, THE SYSTEM SHALL show them unchanged (boundary: the one folder the rename must not touch) | Review check on the diff |
| AC-003 | WHEN the `vm` environment is missing or has no `BWS_ACCESS_TOKEN`, THE SYSTEM SHALL fail `vm-setup` and `gcp-vm-run` at the Bitwarden step before any SSH call | Live: quickstart (error case) |
| AC-004 | WHEN `gcp-vm-run.yml` is read, THE SYSTEM SHALL show inputs `tailscale`, `feiyi`, `runner` in that order, all boolean, default false, each with its `env:` line, `if` block and step-2 term | Static: `tests/repo.sh`, fixtures: wrong order, missing partner, non-boolean |
| AC-005 | WHEN no checkbox is ticked, THE SYSTEM SHALL exit non-zero in the first step with no secret loaded and no SSH call | Static (008 AC-002 extended to three terms). Live |
| AC-006 | WHEN several scripts are ticked, THE SYSTEM SHALL run them in the order tailscale, feiyi, runner and start none after a failure | Static: block order, `-euo pipefail`. Live: all three, then a failing tailscale key |
| AC-007 | WHEN `gcp-vm-run.yml` or `ci.yml` is read, THE SYSTEM SHALL show `environment: vm`, the `main` guard, `permissions: contents: read`, `timeout-minutes` 1 to 20 and the shared dilu-runner digest | Static: `tests/repo.sh` |
| AC-008 | WHEN `DILU_KEYS` of `gcp-vm-run` is read, THE SYSTEM SHALL show `vm-setup`'s six keys first and then exactly the FR-010 keys, with no duplicate and every forwarded key listed | Static: `tests/repo.sh`, fixtures: reordered, duplicate, unlisted forwarded key |
| AC-009 | WHEN the workflow text is read, THE SYSTEM SHALL show no secret name inside a `--command` string, no `${{ }}` in a `run:` block, no `set -x`, and no write to `GITHUB_ENV`, `GITHUB_OUTPUT` or `GITHUB_PATH` | Static: `tests/repo.sh`, fixtures |
| AC-010 | WHEN `runner.sh` is read, THE SYSTEM SHALL show `--memory 160m --memory-swap 512m --cpu-shares 128 --oom-score-adj 1000` on the runner container and `CONFIG_REV=7` (6 when this feature shipped; 7 since the containers gained `--dns`) | Static: grep rule in `tests/repo.sh` |
| AC-011 | WHEN the push-triggered `vm-setup` runs after the merge on a VM with the old runner, THE SYSTEM SHALL recreate the runner with `Memory` 167772160, `MemorySwap` 536870912, wait for an idle runner first, and end green | Live: quickstart |
| AC-012 | WHEN `feiyi` finishes on the VM, THE SYSTEM SHALL show the feiyi container with `Memory` 671088640, `CpuShares` 1024, `OomScoreAdj` -500 and the volumes `paseo-lite-home` and `paseo-workspace` | Live: `docker inspect` (static: grep for the flags in `feiyi.sh`) |
| AC-013 | WHEN `feiyi` runs a second time with the same image and the same secrets, THE SYSTEM SHALL print `unchanged` and leave the container running with an unchanged start time | Live |
| AC-014 | WHEN a forwarded value holds a control character or is over 4096 characters, THE SYSTEM SHALL fail before that script changes anything on the VM (a script ticked earlier has already run; R4), name the key and not the value | Static: workflow-side check text. Live: fixture value (error case) |
| AC-015 | WHEN an optional key is empty or holds the placeholder `-`, THE SYSTEM SHALL treat it as unset (boundary: `-` is not a value), and WHEN `CODEX_API_KEY`, `GH_TOKEN` or `PASEO_PASSWORD` is empty or `-`, THE SYSTEM SHALL exit non-zero naming the key before that script changes anything on the VM and leave the running container untouched | `tests/gcp-vm-init.sh`; live (error case) |
| AC-016 | WHEN a `paseo-lite` container exists, THE SYSTEM SHALL stop it gracefully, start feiyi on the same volumes, remove the old container and image after feiyi runs 5 s with zero restarts, and WHEN feiyi does not start THE SYSTEM SHALL restart the old container and exit non-zero | Live: migration on a copy of the state if available, else code review of the port (R6) |
| AC-017 | WHEN port 6768 is still in use after the legacy container was stopped, THE SYSTEM SHALL try to start the legacy container again, exit non-zero without removing it and say how to free the port | `tests/gcp-vm-init.sh`; live (error case) |
| AC-018 | WHEN `docker pull` takes longer than 360 s, THE SYSTEM SHALL stop it, leave the current container untouched and exit non-zero with a named cause | `tests/gcp-vm-init.sh` (stub clock) |
| AC-019 | WHEN `feiyi` or `tailscale` runs, THE SYSTEM SHALL use automatic DNS64, exit node on and accept routes on, with no workflow or environment setting that changes them (boundary: no setting exists) | `tests/gcp-vm-init.sh`: Shape group asserts the scripts hold no `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `TS_DNS64`, `DNS64_MODE`, `FORCE`, `TS_FORCE_REAUTH`, `INIT_DEBUG` text; Tailscale group asserts the stub `tailscale` receives `--advertise-exit-node` and `--accept-routes` on `up`, and `--advertise-exit-node` only (no `--accept-routes=true`) on `set` |
| AC-020 | WHEN feiyi starts, THE SYSTEM SHALL never mount the Docker socket (boundary: the code path does not exist) | `tests/gcp-vm-init.sh` (no `docker.sock` in the script or the `docker run` argv); live `docker inspect` mounts |
| AC-021 | WHEN `tailscale` runs on a VM without Tailscale, THE SYSTEM SHALL install the binaries under `/var/lib/docker`, write the unit, join the tailnet, report `tailscale0` up and a tailnet IPv4, and end green | Live |
| AC-022 | WHEN `tailscale` runs again within 720 minutes of the last check, THE SYSTEM SHALL make no version request and not restart `tailscaled` (boundary: 720 minutes) | Live |
| AC-023 | WHEN the node is not authenticated and `TAILSCALE_OAUTH_CLIENT_SECRET` is empty, THE SYSTEM SHALL exit non-zero naming `TAILSCALE_OAUTH_CLIENT_SECRET` and leave the host network unchanged | Live (error case) |
| AC-024 | WHEN an accepted subnet route would capture the VPC gateway or the metadata server, THE SYSTEM SHALL turn accept-routes off and report `turned off` | Live, or code review of the check |
| AC-025 | WHEN an auto-picked peer does not answer, THE SYSTEM SHALL only warn; `tailscale.sh` reads no `CODEX_BASE_URL` | Live |
| AC-026 | WHEN the VM has no swap active, THE SYSTEM SHALL report `swap none` from `feiyi.sh`, create no swap file and continue | Live on a VM with swap off, else review |
| AC-027 | WHEN the output of any run is read in Loki by run id, THE SYSTEM SHALL show only `gcp-vm-<script>: ...` status lines, and no secret value, address, hostname, tailnet name, node name, tag, login URL or container id | `tests/gcp-vm-init.sh` sentinels (fd 3 holds only status lines, no value); live: read the first 10 runs in Loki |
| AC-028 | WHEN a ported script's stream is cut before the final line, THE SYSTEM SHALL run nothing | Static: only comments, `main()` and its call at top level |
| AC-029 | WHEN `docker run` for feiyi fails, THE SYSTEM SHALL write its redacted error to the VM log only (fd 3 gets `failed container line <n>`), remove the env file, restore the legacy container if one exists and exit non-zero | `tests/gcp-vm-init.sh`; live (error case) |
| AC-030 | WHEN `tests/public.sh` runs, THE SYSTEM SHALL fail on a real project ID, VM name, zone, email, tailnet or private repository name in any tracked file | `tests/public.sh` |
| AC-031 | WHEN all three scripts run on the VM and feiyi is under load, THE SYSTEM SHALL show feiyi's `OOMKilled` false and its restart count unchanged while a runner job runs | Live: quickstart load check |
| AC-032 | WHEN the README is read, THE SYSTEM SHALL list the new names, the order, the budget, the keys per script and the owner steps | Review check in the pull request |

### Gaps against Principle V

AC-003, AC-011, AC-012, AC-021 to AC-026 (the kernel, Docker and Tailscale parts) and AC-031 are live only

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: From a bare dispatch, ticking `tailscale` and `feiyi` on a VM that has neither leaves both healthy in under 15 minutes of wall time. Measured on the first live dispatch (AC-012, AC-021).
- **SC-002**: A repeat dispatch of all three scripts on a converged VM finishes in under 5 minutes, prints `unchanged` for every step, and restarts no container.
- **SC-003**: Over the first 14 days, feiyi's restart count and `OOMKilled` stay at zero while the runner runs at least 5 jobs. Measured with `docker inspect` plus the `mem peak, swap peak, oom_kill` line the runner prints. Any feiyi OOM in that window means the budget is wrong; the next step is to re-cut the caps, not to add features.
- **SC-004**: Zero secret or identifying values in the Loki output of the first 10 runs, read by hand once.
- **SC-005**: Over 30 days, at least one `gcp-vm-run` dispatch with `feiyi` or `tailscale` ticked, and no use of the `infrastructure-tools` scripts on this VM. Zero dispatches means the feature is not earning its place.
- **SC-006**: Runner jobs still pass: the runner shows `online` after the first green `vm-setup` post-merge, and the first real job that needs more than 160 MiB finishes (slower) without an OOM kill. If any of the first 5 jobs is OOM-killed or runs more than three times slower than before, or more than 1 job in 10 over 30 days is OOM-killed, the cap moves to 192m after the feiyi budget is re-measured.

## Non-Goals

- Any change to `infrastructure-tools`, or to the retirement of its scripts.
- Making `tailscale` or `feiyi` part of the push-triggered `vm-setup`.
- Re-applying zram, the Tailscale unit, the OOM values or the firewall chain after a VM reboot (R2, open question 1).
- Auto-sizing of feiyi from host memory, or workflow inputs that change a cap.
- Workflow inputs or keys for tuning (`DNS64_MODE`, `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `FORCE`, `TS_FORCE_REAUTH`, `TS_HOSTNAME`, `TS_PING_PEER`, `CODEX_MAX_TOKEN`, `FEIYI_BACKUP_INTERVAL_SECS`, `PASEO_DOCKER_SOCKET`): they are script constants; a later change may add a key.
- Creating a host swap file from `feiyi.sh`, or touching `vm.swappiness`.
- A second platform's scripts, a `scripts/<platform>-vm/` layout for them, or a shared library between platforms.
- Rewriting history or the old `specs/` folders, or renaming the `vm-setup` job and group.
- Building or publishing the feiyi image (feature 007).
- Pairing a device with feiyi, or printing the pairing link.

## Assumptions

- The VM is the Container-Optimized OS free-tier VM `vm-setup` already manages: Docker present, host swap in `/mnt/stateful_partition`, root read-only, and the tools the reference scripts use (`awk`, `curl`, `ip`, `ss`, `free`, `nproc`, `systemctl`, `sudo`). The reference scripts already ran there. The engineer checks the tool list once on the VM before relying on it.
- `dilu-env` fails closed on a missing key (exit 65, per its README), so every required key in `DILU_KEYS` must exist in Bitwarden (keys marked `?` are optional since 2026-12-29, see the note below). No key is created empty: the owner gives each one a real value, or the placeholder `-` for an optional key that is unused. Both scripts treat a value of `-` as unset. The OAuth client secret stays set: a later run needs it again only if the node is logged out.
- The tags are policy, not a secret, but live in Bitwarden as `TAILSCALE_TAGS` so the repo names none.
- `sudtanj/feiyi:latest` is public and pulls anonymously.
- The runner's 160m cap is the owner's choice and a first guess from the reference peak. No `mem peak` line has been printed yet because `vm-setup` has been red (plan T000). US4 AC2 (a 300 MiB job finishes) is only tested after that baseline is green.
- Whether the 2 GiB host swap exists is not verified: `vm-setup` has been red, so `runner.sh` may never have run on the VM. T000 records `swapon --show`; `feiyi.sh` treats "no swap" as a normal case (AC-026).

**Note, 2026-12-29:** `dilu-env` now accepts `KEY?` in `DILU_KEYS` for a key that may be absent from Bitwarden. The feiyi group marks 14 keys that way. `CODEX_API_KEY`, `GH_TOKEN` and `PASEO_PASSWORD` stay required, as do the GCP and tailscale keys. This supersedes the placeholder `-` for unused feiyi keys; `feiyi.sh` still accepts `-` and an absent header alike. `tests/repo.sh` pins which keys carry the `?`.

## Open questions for the owner

1. **Reboot persistence. Decided: option A.** `/etc` is lost on a COS reboot. feiyi returns through its Docker restart policy; the Tailscale unit, zram, the OOM values and the firewall chain stay gone until the next run by hand. `boot.sh` changes only its comments.
2. **Job time. Decided: keep the 20-minute cap and the 360 s pull.** The three remote ceilings (180, 480, 900 s) still sum to more than the cap; one script always fits; a first run on a bare VM is three dispatches.

## Risks

- **R1. Last run wins (accepted).** `infrastructure-tools` also deploys `init-feiyi.sh` (auto-sized, `--oom-score-adj 500`, `--cpu-shares 128`) and `init-tailscale.sh` to the same VM. If it runs after this repository, it replaces the feiyi container with its own caps and undoes the rebalance; if this repository runs after, it replaces that container back. The config hash does not know the other repository's flags, so each run recreates the container. Mitigation: README says which repository owns the VM; retire the old scripts when ready.
- **R2. Reboot.** See open question 1.
- **R3. Job timeout.** The three remote ceilings (180 + 480 + 900 s) sum to more than the 20-minute job; one script always fits, and a first run on a bare VM is three dispatches. The VM-side `timeout -k 45` cuts each new script, SIGPIPE is ignored so a cancelled job does not kill a script mid-step, and the legacy rollback covers feiyi; a cut Tailscale update restores its backup binaries. For the two new scripts a cancelled job leaves a clean or restored state. `runner.sh` is not covered: it is verbatim (FR-006), its `say` has no `|| true` and it has no `PIPE` trap, so a cancel during the runner leg can still kill it mid-recreate; the next push run repairs it (existing `recover` step).
- **R4. Stop-on-fail couples scripts.** A bad `TAILSCALE_OAUTH_CLIENT_SECRET` stops feiyi and runner in the same run. Mitigation: tick only what you need; each box works alone.
- **R5. Memory budget is tight.** 640 + 160 + 80 = 880 MB of caps leaves about 140 MB for the OS on 1 GB. Caps are limits, not reservations, and the kernel kills the runner first (score 1000), then feiyi's agents (container -500), never `sshd`, `tailscaled` or `docker` (-900). A first feiyi OOM kill is data for SC-003.
- **R6. Migration on live state.** The `paseo-lite` migration reuses volumes with agents and logins. The port is long and copied, not run. A bug in the rollback path is found only on the live VM. Mitigation: the legacy container is stopped and kept until feiyi has stayed up; take a Docker volume copy before the first run (owner step).
- **R7. Secrets on a public repository.** The workflow is public; step output goes to Loki, not the Actions page. The controls are FR-003, FR-008, FR-011, the `gcp-vm` branch limit (owner proofs in quickstart 1), and AC-027. One `dilu-env` step loads the keys of the ticked scripts into the job, so a bypass of the `main` gate costs those (security M-6, accepted); the owner proofs are hard preconditions. Docker still stores container env in `docker inspect`, readable by root. The agent container holds both Turso halves by design.
- **R8. Environment.** Dropped: the environment keeps its name `vm`, so the merge needs no environment change.
- **R9. Allowlist growth.** Two more scripts widen what a write-access user can run as root on the VM, and an exit node plus accepted routes reach into the VPC (accepted, M-1), and host-network feiyi can reach the metadata server (accepted, M-2; the VM service account keeps minimal scopes). Review each addition for what it does alone, out of order or twice.
- **R10. Reboot opens port 6768 to the host network (accepted).** The `GCPVM_FEIYI` chain lives in the kernel and is lost at reboot. feiyi comes back through its Docker restart policy and listens on all interfaces with only its password in front until `feiyi.sh` runs again. The GCP VPC ingress rules still block outside traffic, and the password is required. Mitigation: run `feiyi` after every reboot; the README says so.

## Owner steps

Before merge:

0. Get one green push `vm-setup` run (it has been red; plan T000).
1. Check that the GitHub environment `vm` has deployment branches limited to exactly `main` and holds `BWS_ACCESS_TOKEN`. Paste the gate proofs of quickstart 1 into the pull request.
2. In Bitwarden, create the required keys of FR-010 that do not exist yet (optional `?` keys may stay absent, see the note below), each with a non-empty value: a real value, or `-` for an optional key you do not use (the scripts treat `-` as unset). There is no pre-merge dispatch to test this; the first live dispatch is the test.
3. Take a copy of the two feiyi volumes on the VM (state, logins).
4. Merge. `vm-setup` runs in `vm` and recreates the runner at 160m.

After merge:

5. No environment cleanup: the environment keeps its name `vm`.
6. Dispatch `gcp-vm-run` from `main` with `tailscale`, then with `feiyi`, then all three, and read the checks in the quickstart.
7. Look at `/etc` on the VM once to confirm the reboot limitation (quickstart 9).

## Note 2026-12-29

The owner decided that the runner registration takes its PAT from the Bitwarden key `GH_TOKEN`, the one feiyi already uses, in place of `GH_RUNNER_PAT`. The token needs Administration read and write on the `GH_RUNNER_REPO` repository. The feiyi container holds it too, so agents there have admin rights on that repository; the owner accepted this.
