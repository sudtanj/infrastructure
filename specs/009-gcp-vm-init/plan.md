# Implementation Plan: GCP VM init for tailscale and feiyi, scripts renamed to gcp-vm

**Branch**: `009-gcp-vm-init` | **Date**: 2026-12-28 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No script, workflow or test is written here. [tasks.md](./tasks.md) holds one engineer brief per task. [quickstart.md](./quickstart.md) holds the live checks.

> **Revision 2 (2026-12-28)**: reworked after [assessment-devops.md](./assessment-devops.md), [assessment-security.md](./assessment-security.md) and [critique.md](./critique.md). The disposition table near the end maps every blocker and major finding to its fix or to an accepted risk. The lead's decisions L1 to L13 below are applied as given.

## Decisions

**From the owner (spec, final)**: reboot persistence option A (no `boot.sh` change); job cap 20 minutes and pull timeout 360 s; feiyi caps `--memory 640m`, `--cpu-shares 1024`, `--oom-score-adj -500`, `--cpus 1.75`, `--memory-reservation 512m`, `--pids-limit 320`; runner `--memory 160m`.

**From the lead (this revision)**:

| ID | Decision |
|----|----------|
| L1 | No `vmrun-oldname` rule and no fixtures. AC-001 becomes a review check (a manual search in T001 and T008). The `probe.sh` comment is not edited, so the gh-runner image is not republished. The `# vm-run BEGIN` and `# vm-run END` markers stay. |
| L2 | `feiyi.sh` fails before changing anything when `PASEO_PASSWORD` is empty or shorter than 24 characters. It also owns a small iptables chain that limits port 6768 to `lo` and `tailscale0` (about 25 lines, so it stays in). |
| L3 | No systemd OOM drop-ins. The scripts write `-900` to `/proc/<pid>/oom_score_adj` of `dockerd`, `containerd`, `sshd` and `tailscaled`. Owner caps stay. The budget table uses a 200 to 300 MiB COS base. A measurement step goes into the quickstart. |
| L4 | Reboot: accept, re-run by hand, `boot.sh` gets comment edits only. feiyi comes back through its Docker restart policy. Tailscale, zram, the OOM values and the port firewall are lost until the next run. |
| L5 | Both scripts ignore SIGPIPE (`trap '' PIPE`) and `say` never fails the script. feiyi has a restore path for the legacy container on TERM, HUP, INT and a start-of-run recovery after a KILL. Remote timeouts: tailscale 180 s, feiyi 480 s, `-k 45`; runner 900 s stays verbatim. |
| L6 | `DILU_KEYS` is trimmed to what the scripts read. `${!k:-}` under `set -u`. The workflow checks each value for control characters and a size cap. One `dilu-env` step stays; there is no VM-side allowlist. A `file:` auth key is required (no argv fallback). |
| L7 | Dead knobs are removed: `FORCE`, `TS_FORCE_REAUTH`, the enum settings, `INIT_DEBUG`, `PASEO_DOCKER_SOCKET` and the socket mount. AC-019, AC-020 and AC-022 are rewritten. |
| L8 | Exit node and accept-routes stay on, with the VPC guard. Security M-1 and M-2 are accepted risks. Tailscale tarballs are verified against the `.sha256` file Tailscale publishes. |
| L9 | `sudtanj/feiyi:latest` stays. Security M-3 is accepted. |
| L10 | `tests/gcp-vm-init.sh` (stub-based, like `tests/vm-runner.sh`) is required. `tests/repo.sh` gets 12 to 15 fixtures for new mechanisms only. |
| L11 | Step output of `dilu-env` goes to Loki, not the Actions page. AC-027, SC-004 and the quickstart read Loki by `run_id`. |
| L12 | Owner order: the environment keeps its name `vm`; run the security B-2 proofs before merge. |
| L13 | Factual fixes: `repo.sh` takes about 2 minutes in CI; README has three runner-memory spots; FR-002 and the constitution agree (no edit). |

**Planner calls where nothing was decided**:

| ID | Call | Why |
|----|------|-----|
| D1 | `runner.sh` keeps `vm-runner:`, `setup.sh` keeps `vm-setup:`. The new scripts print `gcp-vm-tailscale:` and `gcp-vm-feiyi:`. | FR-006 limits `runner.sh` edits; `tests/vm-runner.sh` asserts the prefix. |
| D2 | The constitution has no old names, so it is not edited and stays at 1.5.0. | `tests/repo.sh` pins the version string. |
| D4 | Secrets travel as `NAME=value` header lines, a blank line, then the script. A generic `--command` exports each line as `GCPVM_IN_<line>`. The script reads `${GCPVM_IN_<NAME>:-}` for its own names and unsets every `GCPVM_IN_*`. The workflow block sends only that script's keys, and an unticked script's block never runs, so its secrets never reach the VM. | Shortest design that meets L6. The prefix keeps a header name from becoming `PATH` or `LD_PRELOAD`. |
| D6 | The value check is `[[ $v != *[[:cntrl:]]* && ${#v} -le 4096 ]]`. NUL cannot exist in an environment variable. | Covers newline, carriage return and every other control character, and bounds the header. |
| D8 | `TS_HOSTNAME` is a script constant (`gcp-free-tier-vm`); `TS_PING_PEER` and `CODEX_MAX_TOKEN` (8192) and `FEIYI_BACKUP_INTERVAL_SECS` are dropped as keys. | Non-secret tuning stays a script default (spec Non-Goals). `CODEX_BASE_URL` gives the strict peer check. |
| D9 | `feiyi.sh` tags the image it is about to replace as `sudtanj/feiyi:prev` and logs both image ids. | Cheap manual rollback of a bad `:latest`. A tagged image is not dangling, so `docker image prune -f` keeps it. |
| D10 | The Codex seed script receives `CODEX_BASE_URL` and `CODEX_MODEL` as the first two lines of `docker exec -i` stdin. No second env file and no `-e` value. | Smaller than a second file; nothing in argv. |

## Summary

Rename `scripts/vm/` to `scripts/gcp-vm/`, `vm-run.yml` to `gcp-vm-run.yml` and the environment `vm` to `gcp-vm`. Add `tailscale.sh` and `feiyi.sh`, ports of the two reference scripts, with status lines only on fd 3 and every detail in a log on the VM. Lower the runner to 160m and bump `CONFIG_REV` to 6. Add two checkboxes in the order `tailscale`, `feiyi`, `runner`. Extend `tests/repo.sh` for the workflow text and add `tests/gcp-vm-init.sh`, which runs both scripts against stubs.

## Technical Context

**Execution environment**: workflow job in the pinned dilu-runner image. The scripts run on the VM (Container-Optimized OS) as root with the VM's own tools: `awk sed grep curl ip ss cmp tee tar mountpoint modprobe flock timeout journalctl sha256sum iptables systemctl docker`. Quickstart 1 runs `command -v` over that list once. Tests run in dilu-runner: bash 5.3 builtins only.

**Secrets**: `BWS_ACCESS_TOKEN` only, from the `vm` environment. 24 Bitwarden keys in `DILU_KEYS`.

**Where output goes**: `dilu-env` sends the step's output to Grafana Loki, labelled with the run id. The Actions page shows only the exit status. All "read the log" checks read Loki. The rule that no tailnet detail, address or name reaches that stream stays.

**Constraints**: job cap 20 minutes. VM has 1 GB RAM: one SSH session at a time. Nobody runs `tests/repo.sh`, Docker or a build on the planning machine; CI runs the suites (the whole `test` job takes about 2 minutes).

## Constitution Check

| Principle | Result |
|-----------|--------|
| I. dilu-runner by digest | PASS. Same digest, `dilu-env`, token on that step only. VM scripts use VM tools (CLAUDE.md says so). |
| II. One CI secret | PASS. No new `secrets.` name. |
| III. Nothing private in logs | PASS by design (status lines only, `say` takes literals, `redact()`), proved by `tests/gcp-vm-init.sh` sentinels and quickstart 8. |
| IV. Simplicity | PASS with cost: two ported scripts. Complexity Tracking lists what is cut. |
| V. Tested changes | PASS with gaps: kernel, Docker and Tailscale behaviour is live only. |
| VI. Public repo | PASS. Placeholders only. `tag:home` and `gcp-free-tier-vm` are generic text. |

## Project Structure

```text
specs/009-gcp-vm-init/{spec,plan,tasks,quickstart}.md    (+ the three reviews)
scripts/vm/                         git mv  ->  scripts/gcp-vm/   (boot.sh, runner.sh, setup.sh)
scripts/gcp-vm/runner.sh            edit    160m, CONFIG_REV=6, comment paths
scripts/gcp-vm/setup.sh             edit    comment path
scripts/gcp-vm/boot.sh              edit    comment paths only (BOOT_REV stays 5)
scripts/gcp-vm/tailscale.sh         new     port of init-tailscale.sh
scripts/gcp-vm/feiyi.sh             new     port of init-feiyi.sh
.github/workflows/vm-run.yml        git mv  ->  gcp-vm-run.yml, then edit
.github/workflows/ci.yml            edit    two script paths, environment
tests/repo.sh                       edit    rename, workflow rules, 12 to 15 fixtures
tests/gcp-vm-init.sh                new     stub-based tests of the two scripts
tests/vm-runner.sh, vm-setup.sh, public.sh   edit   paths; 160m and rev 6 in vm-runner.sh
README.md, CLAUDE.md                edit    names, budget, keys, owner steps, log location
```

Unchanged on purpose: `scripts/gcp/bootstrap.sh` (its `vm-runner` is a service account), `scripts/ci/gh-runner-api.sh`, the constitution, `docker-images/` (the `probe.sh` comment keeps the old path; AC-001 notes the exception), `specs/00x`.

Mode bits: the new scripts are 644 like `runner.sh`; the workflow only reads them with `$(<...)`.

## Architecture decision

**Chosen**: keep the 008 design (the allowlist is the workflow text, one `if` block per script, exact-lines test) with two new blocks. The new scripts follow the `runner.sh` convention (`main()`, lock, log, fd 3). Script behaviour is tested by running the scripts against stubs, in a new file, as `tests/vm-runner.sh` does for `runner.sh`.

**Rejected**:

| Alternative | Why not |
|-------------|---------|
| One `dilu-env` step per script (security M-6) | Triples the step texts the test pins and breaks the `vmrun-token` rule. Cost accepted: see disposition M-6; the B-2 gate proofs become hard preconditions. It stays the fallback if Bitwarden refuses empty values. |
| VM-side allowlist array (security keeps, critic drops) | The workflow block already sends only its own keys and the exact-lines test pins them. A VM list is a fourth copy of the key list. Dropped (L6). |
| `GCPVM_IN_` prefix dropped too | It costs nothing and stops a header name becoming `PATH`. Kept. |
| Secret allowlist inside `--command` | AC-009 forbids secret names there. |
| Pinned Tailscale version and hash constants (security M-4) | The owner's reference auto-updates. We verify the published `.sha256` instead (L8). |
| Digest-pinned feiyi image (security M-3) | Owner decision in 007 (L9). Accepted risk. |
| Tailscale as a container, or `boot.sh` restore block (devops M3) | Owner decision 1 and L4. |
| Stub test left optional | Required now (L10): the migration touches live volumes. |

## Interfaces

### Workflow `.github/workflows/gcp-vm-run.yml`

Start from `vm-run.yml` (`git mv`), then change exactly:

- `name: gcp-vm-run`; job id `gcp-vm-run`; `environment: vm`.
- Inputs, in this order, each `type: boolean`, `default: false`, description by file name only (no `scripts/` text): `tailscale` (`tailscale.sh (install or update Tailscale and join the tailnet)`), `feiyi` (`feiyi.sh (replace the feiyi container with fixed caps)`), `runner` (unchanged).
- Job `env:` in the same order: `RUN_TAILSCALE`, `RUN_FEIYI`, `RUN_RUNNER`, each `${{ inputs.<x> }}`.
- Step 2, exactly: `[[ $RUN_TAILSCALE == true || $RUN_FEIYI == true || $RUN_RUNNER == true ]] || { echo "gcp-vm-run: tick at least one script"; exit 1; }`
- `DILU_KEYS` (25 keys) is built by expressions from the inputs: `GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME` always, then `TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS` when `inputs.tailscale`, then the feiyi keys when `inputs.feiyi`, then `GH_RUNNER_PAT GH_RUNNER_REPO` when `inputs.runner`. The feiyi keys are `CODEX_BASE_URL CODEX_API_KEY CODEX_MODEL GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE`. `CODEX_BASE_URL` belongs to feiyi only.
- The run block holds three `if` blocks. `runner` is `vm-setup`'s eight lines verbatim at the new path (the final `exit "$vrc"` is correct because `runner` is last). The new blocks, lines trimmed, indented two spaces per level in the file:

```bash
if [[ $RUN_TAILSCALE == true ]]; then
  hdr=""
  for k in TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS; do
    v=${!k:-}
    [[ $v != *[[:cntrl:]]* && ${#v} -le 4096 ]] || { echo "gcp-vm-run: $k holds a control character or is over 4096 characters"; exit 1; }
    [[ -z $v ]] || hdr+=$k=$v$'\n'
  done
  printf '%s\n%s\n' "$hdr" "$(<scripts/gcp-vm/tailscale.sh)" |
    dilu-gcp-ssh --command 'sudo timeout -k 45 180 bash -c '\''set +x; exec 2>/dev/null; while IFS= read -r l && [[ -n $l ]]; do export "GCPVM_IN_$l"; done; s=$(cat); [[ -n $s ]] || exit 66; exec bash -c "$s"'\'''
fi
```

The `feiyi` block is identical except `RUN_FEIYI`, its key list (`CODEX_BASE_URL` then the 16 feiyi-only keys, in `DILU_KEYS` order), `feiyi.sh` and `timeout -k 45 480`. The `runner` block keeps `timeout -k 10 900`.

Notes for the engineer:

- The `--command` holds no key name, no `${{`, no `$'...'`. `exec 2>/dev/null` keeps bash error text (a lock error, a bad header) out of the stream until the script opens its own log. `s=$(cat); [[ -n $s ]] || exit 66` turns an empty script into a red step instead of a green no-op.
- `hdr`, `k`, `v`, `l` and `s` are never echoed; the one message names `$k`.
- `dilu-env` masks values of four characters or more, line by line. Nothing secret is shorter.
- No comment, `set +e`, `trap` or `|| true` in the run block.
- Sum of remote ceilings is 180 + 480 + 900 = 1560 s, more than the 1200 s job cap. One script always fits (900 s plus about 2 minutes of job overhead). "All three" is supported on a converged VM (about 5 minutes). A first run on a bare VM is three separate dispatches (L5). With SIGPIPE ignored, a cancelled job lets the VM-side script finish or roll back on its own.

### VM-side contract (both new scripts)

`main()` starts with, in this order:

1. `umask 077`; `trap '' PIPE`. Take the header values from `${GCPVM_IN_<NAME>:-}` into plain shell variables for the script's own names, map every value of `-` to unset, then `unset` every `GCPVM_IN_*` (`compgen -v GCPVM_IN_`). This comes before `flock` or any other child process, so no child (the `flock` stub included) ever sees a header name. Export a value only where a child needs it (none does; Docker gets an env file, Tailscale a key file).
2. Lock `/run/gcp-vm-<script>.lock` with `exec 9>` and `flock -n 9 || { echo "gcp-vm-<script>: busy"; exit 75; }`. Every long-lived child (`docker pull` in the background) runs with `9>&-`.
3. `LC_ALL=C`; trim the log to its last megabyte; `exec 3>&1 >>/var/log/gcp-vm-<script>.log 2>&1`; `say() { printf 'gcp-vm-<script>: %s\n' "$*" >&3 || true; }`.
4. `set -euo pipefail; set -o errtrace`; `trap 'on_err $LINENO' ERR`; `trap on_signal TERM HUP INT`. `on_err` runs the undo (legacy restore for feiyi, `.bak` restore for Tailscale) and prints `failed <step> line <n>`.
5. Steps. Each ends `say "<step> unchanged|changed|skipped"`.

Rules for `say`: its arguments are a quoted literal, or only `$step`, `$LINENO` and `$action` where `action` is assigned from a fixed list. Nothing else is expanded in a `say` line. `>&3` appears only inside `say`. No `set -x`, `BASH_XTRACEFD`, `PS4=`, `declare -p`, `env` or `export -p` listing, `docker inspect` without `--format`, and no DEBUG trap.

Port by minimal change: wrap the reference code in `main()` and indent. Do not convert statements to `local x=$(cmd)` (it hides failures under `set -e`) and do not add `local` to reference globals.

Detail (hostname, addresses, tailnet, node, tags, container ids, host snapshot) goes to the log only. Every captured output goes through `redact()` first. `redact()` masks the literal value of every secret the script holds, plus `gh[pousr]_`, `github_pat_`, `sk-` shapes, `tskey-[A-Za-z0-9-]+` and `login.tailscale.com/a/[A-Za-z0-9]+`.

### `scripts/gcp-vm/tailscale.sh`

Port of `init-tailscale.sh`. Reads `TAILSCALE_OAUTH_CLIENT_SECRET` and `TAILSCALE_TAGS`. Constants: hostname `gcp-free-tier-vm`, exit node on, accept routes on, DNS64 auto, check interval 720 minutes.

| Step | Reference section | Port notes |
|------|-------------------|------------|
| `input` | env parsing | Map every value of `-` to unset. Fails name-only. |
| `precheck` | new | Node already authenticated (`tailscale ip -4` answers or state `Running`), or `TAILSCALE_OAUTH_CLIENT_SECRET` non-empty. Else fail `TAILSCALE_OAUTH_CLIENT_SECRET is empty`, before any network, mount or sysctl change (AC-023). |
| `bindir` | exec-capable dir | Fixed dir `/var/lib/docker/tailscale-bin`. COS mounts `/var` noexec, so the dir is bound onto itself and remounted `exec` on every run; the unit repeats the mount after a reboot. No exec probe, no reuse of another install dir, no tmpfs fallback. |
| `dns64` | `ensure_dns64` | Auto detection only (no `on` or `off`). |
| `binary` | version check and install | Version from the JSON endpoint; skip the check when the stamp is under 720 minutes old. Download the tarball and its `<tarball>.sha256` (Tailscale publishes one next to each tarball, hash only), compare with `sha256sum` (the published value must be 64 lowercase hex digits), then `tar`. A mismatch fails the run and the EXIT trap restores the `.bak` binaries and deletes the tarball. After the unpack the new binary must answer `tailscale version`. This detects corruption, not a hostile origin (accepted, disposition M-4). `curl --proto '=http,https' --max-redirs 0 -m <n>` on every request. |
| `sysctl` | exit-node forwarding | Ported with the `accept_ra` guard. |
| `unit` | systemd unit | Reference text with `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`, `GOMEMLIMIT=40MiB` and `OOMScoreAdjust=-900`. `cmp` first; restart only when unit or binary changed or the service is down. |
| `auth` | `up` or `set` | Authenticated and not `NeedsLogin`: `tailscale set` only. Otherwise `tailscale up --auth-key=file:<root-only file under /run>` (the file holds the secret plus `?ephemeral=false&preauthorized=true` unless it already holds a `?`) (removed at once and by trap), `--hostname`, `--advertise-tags="$TAILSCALE_TAGS"` (validated in `precheck` for a first login only), `--accept-dns=true`, `--force-reauth` (a node with an expired key otherwise ignores the auth key), `--timeout=60s`. If `tailscale up --help` does not mention `file:`, fail with `TAILSCALE_OAUTH_CLIENT_SECRET needs file: support`. No argv fallback. All `up` output goes to the log, so a login URL never reaches fd 3. A revoked node re-enrols on the next run because `NeedsLogin` with a key triggers `up`. |
| `protect` | new (L3) | Write `-900` to `/proc/<pid>/oom_score_adj` of `tailscaled` (the unit also sets it for restarts). |
| `health` | verification 1 to 10 | Checks by exit status and `tailscale status --json`, not by parsing text: unit active, restart count, `BackendState` Running, a tailnet IPv4, `tailscale0` present, health list empty (warning only), `MemoryMax` applied, forwarding applied. Detail to the log; any `bad` fails the run. |
| `routes` | step 10 | Ported with the VPC-gateway and metadata guard. When it turns accept-routes off: `routes changed`; the log says `turned off`. |
| `peers` | step 11 | Warning for auto-picked peers. |
| `identity` | identity block | Log only. Fails if the control plane says offline. |
| `done` | summary | One line: `ok <action>`. |

### `scripts/gcp-vm/feiyi.sh`

Port of `init-feiyi.sh`. Reads the 17 keys: `CODEX_BASE_URL CODEX_API_KEY CODEX_MODEL GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE`.

| Area | Port |
|------|------|
| `input` | Map every value of `-` to unset. Fails, name only, before any change, when `CODEX_API_KEY`, `GH_TOKEN` or `PASEO_PASSWORD` is empty, or `PASEO_PASSWORD` is under 24 characters. `CODEX_MODEL` and `CODEX_BASE_URL` hold no `"`, backslash or control character (they land in TOML). URL keys empty or `http(s)://` with no space. The three backup keys all set or all empty. |
| Caps | Constants once, with the comment `640 + 160 + 80 = 880 MB of caps on a 1 GB VM`: `--memory 640m --memory-reservation 512m --cpu-shares 1024 --cpus 1.75 --oom-score-adj -500 --pids-limit 320 --ulimit nproc=640:640`. `--memory-swap` is 640 plus zram (at most 512), or 640 with no zram. No auto-sizing, no overrides. |
| `swap` | No `fallocate`, no `/swapfile`, no `swappiness`. If `swapon --show --noheadings` is empty: log `swap none`, continue. The 2 GiB host swap may not exist on the VM today (critique M2); this is a normal case, not an edge. |
| `zram` | Ported, best effort, label `skipped` when the kernel lacks it. |
| `protect` | Write `-900` to `/proc/<pid>/oom_score_adj` for `dockerd`, `containerd`, `sshd` (`MainPID` from `systemctl show`). Read first; equal means `unchanged`. No drop-in files. -500 and -900 both clamp feiyi and the host daemons to the lowest score; the only real ordering is "the runner first". |
| `firewall` | Chain `GCPVM_FEIYI` in `iptables` and, best effort, `ip6tables`: `-i lo -j ACCEPT`, `-i tailscale0 -j ACCEPT`, `-j REJECT`, reached by one jump `-p tcp --dport 6768 -j GCPVM_FEIYI` directly after the `GHR_IN` jump when `INPUT` row 1 is that jump (`GHR_IN` stays row 1, as `fw_complete` in `runner.sh` and `boot.sh` requires). When `GHR_IN` does not exist yet, the jump goes to row 1, the only place it is effective; the next `vm-setup` run then rebuilds the runner firewall (`-I INPUT 1`), which puts `GHR_IN` back at row 1 with the feiyi jump at row 2, and restarts the runner once (README and quickstart 2 say so). A re-run of `feiyi.sh` finds its jump with `-C` anywhere in `INPUT` and never moves it. `-C` before `-N` and `-I`; rebuild the chain only if `-S` differs. No address literals. A failure to apply exits 1 before the container starts. State is lost at reboot (L4). |
| Pull | `PULL_TIMEOUT_SECS=360`, background pull with `9>&-` and output in a root-only file under `/run`, removed on every exit. A `pull waiting` line on fd 3 every 60 s. Timeout: kill, leave the container alone, exit 1. Layers already fetched stay, so a retry resumes. Before the pull, `docker tag <current image id> sudtanj/feiyi:prev` and log both ids (D9). |
| Hash | Reference inputs plus the new caps, the zram swap size and the DNS choice; `CONFIG_REV=9`. The digest is a 64-bit FNV-1a computed in bash, not `sha256sum`: it only detects change, and the test stub for `sha256sum` returns a constant. Equal digest and running: `container unchanged`, finish the legacy removal if needed, exit 0. |
| `recover` | At the start: delete stale `/run/gcp-vm-feiyi.env.*` (a KILL skips the `EXIT` trap). If a legacy container exists with restart policy `no` and no `feiyi` container, the normal flow migrates again; no special code. |
| Legacy | `stop_legacy`, `restore_legacy`, `remove_legacy` ported. `on_err`, TERM, HUP and INT call `restore_legacy` while `phase` says the legacy container is stopped and feiyi is not yet stable. Remove the old container and image only after feiyi runs 5 s with zero restarts. |
| Port check | `ss` finds 6768 busy after the legacy stop: call `restore_legacy` (starts the old container if the port is free again, else reports), exit 1, before any volume is created. |
| `docker run` | Secrets and `PASEO_ZILONG_API_KEY` go through `--env-file /run/gcp-vm-feiyi.env.$$` (mode 600, removed right after the call and by the `EXIT` trap). No `-e` carries a secret. No `docker.sock` mount, no `--group-add`. Keeps `--network=host` and `--security-opt apparmor=unconfined` as the reference (accepted, disposition M-2). A failure writes the redacted error to the log, removes the file, restores legacy, fails. |
| Seed | `{ printf '%s\n%s\n' "$CODEX_BASE_URL" "$CODEX_MODEL"; printf '%s\n' "$SEED_SCRIPT"; } | docker exec -i -u 0 feiyi sh -c 'IFS= read -r CODEX_BASE_URL; IFS= read -r CODEX_MODEL; export CODEX_BASE_URL CODEX_MODEL; exec sh -s'`. |
| Codex check | Ported; key on curl stdin; `--proto '=http,https' --max-redirs 0`; never fails the run; host part only, in the log. |
| Output | Steps: `docker input zram protect firewall pull container seed gitcred codex legacy done`. Pairing is not printed. |

### `tests/repo.sh` changes

Between `# vm-run BEGIN` and `# vm-run END` (markers unchanged):

- Re-point: `vr_file`, `re_vr_script` (`scripts/gcp-vm/`), job `gcp-vm-run`, `environment: vm`, the guard message, the missing-file message. In `vr_ci_read` the setup line is `*scripts/gcp-vm/setup.sh*`. Rule `vm-env` at line 935 wants `gcp-vm`.
- `vmrun-input`: inputs exactly `tailscale feiyi runner` in that order. `vmrun-block` and `vmrun-script` keep their mechanism. New `vmrun-order`: run-step block order equals the input order.
- `vmrun-runblock`: a template table keyed by input name. `runner`: `vm-setup`'s lines as today. `tailscale` and `feiyi`: the exact lines above, with the key list from the block's own `for` line, the script file from the input name and the timeout from a table (180, 480). An input with no template fails, so a new script is a test edit by design.
- `vmrun-keys`: `DILU_KEYS` is the four GCP keys, then one group per script gated on its own input (tailscale, feiyi, runner), each group exactly its list above, no duplicate in a group (`check_vm_drift` checks that `vm-setup`'s six keys appear); each block's `for` keys are in `DILU_KEYS`; each `GCPVM_IN_<NAME>` read in a script is in its block's list; the tailscale list is `TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS` and the feiyi list is the 17 keys (hard-coded, so widening needs a test edit); no `--command` string holds a key name.
- `vmrun-steps`: the guard line with three terms.

Fixtures (one mutation of the real file each; keep the existing ones, re-pointed): 1 inputs in the wrong order; 2 `RUN_FEIYI` env line missing; 3 blocks swapped; 4 extra `echo "$v"` in the tailscale block; 5 a key in a `for` list that is not in `DILU_KEYS`; 6 `DILU_KEYS` with the six leading keys reordered; 7 a duplicate in `DILU_KEYS`; 8 a key name inside a `--command`; 9 `timeout -k 45 480` changed in the feiyi block; 10 the control-character check line removed; 11 `environment: vm`; 12 the guard message still `vm-run:`; 13 `--memory 256m` back on the runner (in `tests/vm-runner.sh`); 14 `CONFIG_REV=5` (same file). That is 12 in `repo.sh` and 2 in `vm-runner.sh`.

Properties (loops over the real text): dropping any one line of any block fails `vmrun-runblock`; dropping any one name from `DILU_KEYS` fails `vmrun-keys`.

### `tests/gcp-vm-init.sh` (new, required)

Follows `tests/vm-runner.sh`: each script runs from a copy whose lock, log, env file and key file paths point at scratch files, in a child bash with exported stubs (`docker`, `iptables`, `ip6tables`, `ss`, `systemctl`, `curl`, `tailscale`, `flock`, `timeout`, `sleep`, `free`, `swapon`, `sha256sum`, `tar`, and a writable `/proc` stand-in path). Each stub logs its argv, docker also its stdin, to `$STUB_LOG`. Sentinel values are fake. Bash builtins and the same guarded cleanup as `vm-runner.sh`; no `command rm`.

| Group | Asserts | AC |
|-------|---------|----|
| Output | fd 3 holds only `gcp-vm-<script>:` lines; no sentinel appears on fd 3, in any stub argv, or in a file left under the scratch `/run` after success, after failure and after TERM; `say` arguments pass the literal-only text rule; the banned constructs are absent; `>&3` only in `say` | 027, 029 |
| Secrets | each script reads only its own `GCPVM_IN_` names; every `GCPVM_IN_*` is unset before the first child process, the `flock` stub included (the stub records its environment and holds no `GCPVM_IN_` name); a feiyi-only sentinel present when `tailscale.sh` runs never reaches a stub | FR-011 |
| Password | empty, `-`, 23 and 24 characters: the first two exit non-zero naming `PASEO_PASSWORD` with an empty docker and iptables stub log | L2 |
| Firewall | chain created once; second run makes no change; jump at row 2 when `GHR_IN` is row 1; jump at row 1 when `GHR_IN` is absent; "feiyi first, then runner": after a stub runner inserts `GHR_IN` at row 1, `GHR_IN` is row 1, the feiyi jump is row 2, and a second `feiyi.sh` run reports `firewall unchanged` and moves nothing; failure exits before `docker run` | L2 |
| Migration | legacy present and `docker run` fails: legacy started, exit 1. Legacy present, run succeeds, container exits within 5 s: legacy started, exit 1. Stable: old container and image removed after the gate. TERM mid-migration: legacy started | 016 |
| Idempotence | equal hash and running: no `docker run`, label `unchanged` | 013 |
| Port | busy port: no `docker volume create`, legacy start attempted, exit 1 | 017 |
| Pull | stub pull that never ends: killed at 360 (the stub `sleep` advances a fake clock), container untouched, exit 1 | 018 |
| SIGPIPE | stdout closed after the first line: the run still completes and the stub log shows the later steps | L5 |
| Env file | present during `docker run`, mode 600, absent afterwards; a stale file is deleted at start | FR-011 |
| Tailscale | key arrives as `file:` and the file holds the sentinel; argv never holds it; a `TAILSCALE_OAUTH_CLIENT_SECRET` of `-` counts as no key; the stub `tailscale` receives `--advertise-exit-node` and `--accept-routes` on `up` and on `set` (AC-019); `up --help` without `file:` fails; empty key and logged out fails before any `sysctl`, `mount` or resolver stub call; sha256 mismatch fails and restores `.bak` | 021 to 025 |
| Shape | only comments, `main()` and its call at top level; one definition of each cap constant; every cap string present; no `fallocate`, `/swapfile`, `swappiness`, `docker.sock`, `--authkey`, `TS_EXTRA_ARGS`, `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `TS_DNS64`, `DNS64_MODE`, `FORCE`, `TS_FORCE_REAUTH`, `INIT_DEBUG` (AC-019); `sha256sum` before `tar`; script size under 96 KiB | 012, 026, 028 |

## Resource budget (README table, FR-005)

| Tenant | Memory cap | Swap ceiling | CPU | OOM score adjust written |
|--------|-----------|--------------|-----|--------------------------|
| feiyi | 640m (reservation 512m) | 640m + zram up to 512m | shares 1024, `--cpus 1.75` | -500 (container flag) |
| runner | 160m | 512m total (352m of swap) | shares 128, `--cpus 1` | 1000 (container flag) |
| tailscaled | `MemoryMax=80M` (about 40M used) | none set | `CPUQuota=20%` | -900 |
| dockerd, containerd, sshd | none | none | none | -900 |
| COS base (kernel, systemd, journald, agents) | not capped | | | estimate 200 to 300 MiB, to be measured |

Usable RAM is about 950 MiB. Caps total 880 MiB and the base adds 200 to 300 MiB, so the worst case is 1.1 to 1.2 GiB resident against 950 MiB. That works only through swap. zram is compressed RAM: a full 512 MiB zram holds about 170 MiB of real memory at 3:1. The disk swap file sits on a shared-vCPU VM with a standard persistent disk, so the failure mode under pressure is a swap storm that stalls `sshd` and `dockerd`, not a clean OOM kill. The OOM scores clamp: -500 and -900 both reduce feiyi and the host daemons to the lowest score, so the only ordering the kernel applies is "the runner dies first". The README says this instead of implying a ranking. Quickstart 6 measures the base and the pressure before the caps are called final; SC-003 and SC-006 hold the exit criteria.

## Implementation steps

One pull request. The rename goes first because every later task edits files at the new paths.

- **S0 (owner or engineer)**: T000, get one green push `vm-setup` run before merge (critique M2).
- **S1 (sequential)**: T001 rename and path edits.
- **S2 (parallel after S1)**: T002 `runner.sh`; T003 `tailscale.sh`; T004 `feiyi.sh`; T005 `tests/repo.sh`; T006 `tests/gcp-vm-init.sh`; T007 README and CLAUDE.md. T005 and T006 read the contracts in this plan, so they do not wait for T003 and T004.
- **S3**: T008 the workflow edit and the full-tree old-name search (after T003, T004, T005, T007). T009 integrate.
- **S4 (owner)**: T010 before merge; T011 after.

Briefs are in [tasks.md](./tasks.md).

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Syntax | `bash -n` on every changed `*.sh` | `ci.yml` test job |
| Static, workflow | rules and the 12 fixtures above | `tests/repo.sh` |
| Behaviour, scripts | stub runs of both scripts | `tests/gcp-vm-init.sh` |
| Static, runner | `--memory 160m`, `CONFIG_REV=6`, registration still 256m | `tests/vm-runner.sh` |
| Static, public | no identifier or private-range literal | `tests/public.sh` |
| Review | `bootstrap.sh` and `specs/00[1-8]*` unchanged; `ci.yml` diff is three lines; a manual search finds no `scripts/vm/`, `vm-run` (as a name; `vm-runner`, `specs/008-vm-run` and the markers are exempt) or `environment: vm` outside `specs/` and the `probe.sh` comment | T001 (scoped), T008 (full tree) |
| Live | AC-003, 011 to 026, 029, 031 | quickstart |

Tests qa can write before any code exists: the `repo.sh` rules and fixtures (all fail until T008), and the whole of `tests/gcp-vm-init.sh` (fails until T003 and T004). No test uses `command rm`, `mktemp`, `grep`, `sed` or `awk`.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Baseline | `vm-setup` already red on `main` (critique M2) | Loki, run list | merge blocked until one green run | quickstart 0 |
| Rename | a reference to `scripts/vm/` is missed | `bash -n`, `vmrun-script`, `tests/vm-setup.sh`, manual search | CI red | review |
| Rename | `gcp-vm` missing or without the token | `dilu-env` gets an empty token | red at Bitwarden, no SSH | live AC-003 |
| Dispatch | nothing ticked | step 2 | exit 1, no secret loaded | `vmrun-steps` |
| Bitwarden | a key is missing | `dilu-env` exit 65 | red before SSH. The owner creates every key with a non-empty value (placeholder `-` for unused optional keys), so no empty value is ever read | quickstart 1 |
| Workflow | a value has a control character or is over 4096 characters | block check | exit 1 naming the key, no SSH | fixture 10, live |
| SSH | IAP down, remote timeout, script fails | non-zero (pipefail) | later scripts do not start | flags static |
| SSH | session dropped or job cancelled | SIGPIPE ignored, TERM trap | script finishes or restores on its own | stub group SIGPIPE, TERM |
| VM input | empty script text | `[[ -n $s ]]` | exit 66 | live |
| feiyi | `PASEO_PASSWORD` short or empty; `CODEX_API_KEY` or `GH_TOKEN` empty | step `input` | exit 1 before any change | stub group Password |
| feiyi | firewall cannot be applied | step `firewall` | exit 1 before the container starts | stub group Firewall |
| feiyi | pull stalls | 360 s loop | killed, container untouched, exit 1 | stub group Pull |
| feiyi | port 6768 taken | `ss` check | legacy start attempted, exit 1 | stub group Port |
| feiyi | `docker run` fails or the container is unstable in 5 s | exit status, state | legacy restored, exit 1 | stub group Migration |
| feiyi | killed by `-k 45` mid-migration | next run's `recover` and normal flow | migration repeats; stale env file deleted | stub group Env file |
| tailscale | key empty, not logged in | step `precheck` | exit 1 naming `TAILSCALE_OAUTH_CLIENT_SECRET`, nothing changed | stub group Tailscale |
| tailscale | `up` lacks `file:` | `--help` probe | exit 1 | stub group Tailscale |
| tailscale | tarball hash mismatch or download fails | step `binary` | tarball deleted, `.bak` restored, exit 1 | stub group Tailscale |
| tailscale | accepted route captures the gateway | step `routes` | accept-routes off, `routes changed` | live AC-024 |
| runner | busy with a job | `wait_idle` | exit 75, next push run retries | existing |
| Reboot | `/etc`, zram, OOM values, the firewall chain lost | none | feiyi restarts by policy; re-run `tailscale` and `feiyi` by hand | quickstart 9 |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **The first dispatch fails at `dilu-env`** (a key missing from Bitwarden) or the baseline `vm-setup` is still red. Prevented by quickstart 0 and by creating every key with a non-empty value; the placeholder `-` replaces the empty-value test, which nobody can run before merge.
2. **A secret or tailnet detail leaves the VM on fd 3.** Prevented by literal-only `say`, `exec 2>/dev/null` in the wrapper, `redact()`, and the sentinel runs in `tests/gcp-vm-init.sh`. Quickstart 8 reads the first ten runs in Loki.
3. **Memory pressure hangs the VM.** The budget oversubscribes RAM by design. Prevented only partly: runner first to die, zram, measurement step, SC-003 and SC-006 exit criteria. A hard reset then loses the `/etc` state (L4), which the README names.
4. **The legacy migration loses state or leaves the service down.** Prevented by the restore on TERM, HUP, INT, ERR; SIGPIPE ignored; the 5 s gate; stale-file cleanup and a repeatable flow after a KILL; the owner's volume copy; the stub tests of each rollback branch.
5. **The firewall chain locks the owner out of feiyi or breaks the runner firewall.** Prevented by interface-name rules only, `GHR_IN`-first handling, a stub test, and a live check from the tailnet and from `lo` (quickstart 6).

## Invariants (qa turns these into property tests)

- I1: for every input there is one `RUN_<X>` line, one step-2 term and one `if` block; inputs are `tailscale feiyi runner` in that order.
- I2: step 2 never mentions a secret, `dilu-env`, `dilu-gcp-ssh` or the API helper.
- I3: the `runner` block equals `vm-setup`'s eight lines, contiguously.
- I4: the run block holds only the template lines.
- I5: `DILU_KEYS` is the four GCP keys plus one gated group per script, no duplicate in a group, and holds every key of every `for` list; each script reads only names in its block's list.
- I6: no `--command` string holds a key name, `${{`, `set -x` or a `GITHUB_*` file name.
- I7: every `scripts/gcp-vm/*.sh` named is a file; `setup.sh` and `boot.sh` are never named.
- I8: the only trigger is `workflow_dispatch`; the `if:` is the `main` guard; the environment is `gcp-vm`.
- I9: each new script has only comments, `main()` and its call at top level.
- I10: each cap appears once in its script; no swap file, swappiness, socket mount or argv key.
- I11: for any run of either script, fd 3 holds only `gcp-vm-<script>:` lines and no secret value.
- I12: a second run on a converged VM prints no `changed` line and restarts no container (live).

## feiyi-edge-cases checklist

- **Inputs**: handled. Checkboxes only. A value with any control character or over 4096 characters fails on the workflow side naming the key (`vmrun-runblock`, fixture 10). NUL cannot exist in an environment variable (N/A). Empty optional keys are unset. A value that would break the Codex TOML (`"`, backslash) is refused by name in `input`. Zero, one or all ticked are valid; zero fails fast.
- **State**: handled. First run on a bare VM; rerun on a converged VM (`unchanged`); state from the reference scripts (one recreate because the caps differ, R1). Crash or KILL mid-run: legacy restored on signal, repeatable flow after a KILL, stale env file deleted, `.bak` restored. Retry safe. Truncated stream: syntax error, nothing runs (I9). Reboot: see L4.
- **Time and concurrency**: handled. Shared group, `flock -n` per script, `timeout -k 45` at 180 and 480 s, runner 900 s, `curl -m`, pull 360 s, preflight 20 s, job cap 20 minutes. The sum of ceilings exceeds the cap; SIGPIPE is ignored so a cancel does not corrupt state. Clock changes only move the next Tailscale version check.
- **Resources**: handled. Budget above, oversubscribed by design and measured in quickstart 6. Disk: one tarball kept, logs trimmed at 1 MB, env and key files in `/run`, `:prev` image kept. Slow first pull may need a feiyi-only dispatch.
- **Permissions and trust**: handled. Write access dispatches; `gcp-vm` limited to `main` (owner proofs, quickstart 1). Each block sends only its keys. No value in argv, `ps`, log or `GITHUB_*`. Port 6768 needs a 24-character password and is firewalled to `lo` and `tailscale0` until the VM reboots: the chain is lost at reboot until `feiyi.sh` runs again, and feiyi (Docker restart policy, host network) then listens on all interfaces behind only its password. The GCP VPC ingress rules still block outside traffic (accepted, R10 in spec.md). No socket mount. Residual: two more root scripts (R9), exit node and routes (accepted M-1), host-network agents (accepted M-2).
- **UI**: handled. Three unticked checkboxes with file-name descriptions; a skipped job on a wrong ref. The Actions page shows only exit status; step output is in Loki.

## Complexity Tracking

| Item | Why |
|------|-----|
| Two ported scripts | The spec asks for full ports. Cut from the reference: `TS_EXTRA_ARGS`, `TS_BIN_DIR`, `TS_AUTHKEY_FILE`, `FORCE`, `TS_FORCE_REAUTH`, the enum modes, `INIT_DEBUG`, `PASEO_DOCKER_SOCKET` and its mount, the host swap file, swappiness, auto-sizing, systemd OOM drop-ins. |
| Header protocol with `GCPVM_IN_*` | Keeps names out of `--command` and values out of argv with no NUL and no newline literal. |
| `tests/gcp-vm-init.sh` | The only way to test the migration rollback and the output rule without a VM. |

## Assessments

The real reviews are [assessment-devops.md](./assessment-devops.md), [assessment-security.md](./assessment-security.md) and [critique.md](./critique.md). Findings below use their IDs (`B1`, `M1`... for devops and critique, prefixed `DO-` and `CR-`; `B-1`, `M-1`... for security, prefixed `SEC-`).

### Disposition of blockers and majors

| ID | Finding | Disposition |
|----|---------|-------------|
| DO-B1, CR-B1 | `vmrun-oldname` matches `vm-runner` | **Fixed**: rule, helper and fixtures deleted (L1). AC-001 is a review check; plan "Test plan" lists the manual search. |
| DO-M1 | Caps oversubscribe RAM; swap thrash, not clean OOM | **Partly fixed, partly accepted.** Fixed: budget table with the base estimate and zram residency, OOM clamping stated, measurement in quickstart 6. Accepted: `MemoryLow` drop-ins (L3 removed drop-ins; first tuning step if SC-003 fails) and cutting the caps (owner's choice). |
| DO-M2 | OOM drop-ins never take effect | **Fixed** (L3): live `/proc/<pid>/oom_score_adj` writes, read-back, quickstart check. |
| DO-M3 | Reboot leaves tailscaled, zram and the firewall dead | **Accepted** (L4, owner decision 1). Wording is plain: `/etc` is lost, feiyi returns by restart policy, the rest waits for a hand run. Quickstart 9 checks the claim. |
| DO-M4, CR-M4 | SIGPIPE and cancel kill the script mid-migration; timeouts exceed the cap | **Fixed** (L5): `trap '' PIPE`, `say ... || true`, restore on TERM HUP INT, `-k 45`, tailscale 180 s. **Not fixable**: 180 + 480 + 900 s still exceeds 1200 s with the runner line verbatim; stated, single scripts fit, first runs are separate dispatches. |
| DO-M5 | Rollback wording contradicts; no image rollback | **Fixed**: the environment keeps its name `vm` (L12); `:prev` image tag (D9). The script has no skip-pull path, so the manual rollback is `docker tag` plus a hand `docker run` (accepted). |
| DO-M6 | No monitoring | **Accepted.** A `health` step in `setup.sh` changes a file the spec fixes to path-only edits (PM call) and the weekly cadence is slow. Replaced by quickstart 6 and 10 readings. Listed as the follow-up if SC-003 fails. |
| SEC-B-1 | feiyi unauthenticated on 6768 | **Fixed** (L2): password required, 24 characters; firewall chain. |
| SEC-B-2 | The `main` gate is an unverified owner setting | **Fixed as preconditions**: quickstart 1 holds the proofs (environment branch policy, no repo or org token, ruleset, scoped Bitwarden account) to paste into the pull request. Required reviewer is an optional one-liner there. A `wf-triggers` rule is **accepted as skipped** (not a one-line change). |
| SEC-M-1 | Exit node, routes and tag reach into the VPC | **Accepted** (L8): reference behaviour the owner asked for. Mitigation: VM service account with minimal scopes (owner check, quickstart 1), VPC guard kept, ACL approval of the exit node is manual. Dedicated tag and drop rules left as owner-side hardening. |
| SEC-M-2 | Host-network feiyi can reach the metadata server | **Accepted** (L8) with the same service-account mitigation. `apparmor=unconfined` stays as the reference. |
| SEC-M-3 | `:latest` plus auto-merge chain | **Accepted** (L9). Partial mitigation: both image ids logged, `:prev` kept. |
| SEC-M-4 | Tailscale tarball unverified | **Partly fixed**: the published `.sha256` is fetched and checked before `tar`. It detects corruption only, since it comes from the same origin; version pinning is accepted as not done. |
| SEC-M-5 | Public-log test too weak | **Fixed**: literal-only `say`, banned constructs, stderr to `/dev/null` before the log opens, `redact()` covers `tskey-` and login URLs, sentinel tests, AC-029 reworded. |
| SEC-M-6 | Every dispatch loads every secret | **Accepted** with cost noted in R7: one `dilu-env` step kept, but `DILU_KEYS` holds only the ticked scripts' keys; B-2 proofs are hard preconditions; unticked scripts send nothing to the VM. |
| CR-M1 | Empty Bitwarden values unverified; `v=${!k}` aborts | **Fixed**: `${!k:-}`; keys trimmed (24); no key is empty: unused optional keys hold the placeholder `-`, which both scripts map to unset (recheck item 1). |
| CR-M2 | `vm-setup` red on `main`; swap and runner assumptions unsupported | **Fixed as a precondition**: T000 and quickstart 0 (read Loki, get one green run). `feiyi.sh` treats "no host swap" as normal (`swap none`). |
| CR-M3 | Log verification reads the wrong place | **Fixed** (L11). |
| CR-M5 | Ported logic has no executable test | **Fixed** (L10): `tests/gcp-vm-init.sh`. |
| CR-M6 | Spec ACs for unreachable settings | **Fixed** (L7): code removed; AC-019, AC-020, AC-022 rewritten. |
| CR-M7 | 160m untested | **Accepted** (owner's cap). zram residency counted in the budget; SC-006 now has an exit criterion tied to the first jobs. |
| CR-M8 | Moving the token breaks `vm-setup` before merge | **Fixed** (L12): copy, do not move. |

Minor findings applied: DO-m1 (retry resumes, quickstart), DO-m2 (`cpu.weight`, `pids.peak` readings), DO-m4 (empty script exits 66, size cap 96 KiB), DO-m5 (placeholder `-` instead of empty values), DO-m6 (gates, copy order), DO-m7 and CR-m8 (CI time, README spots, `9>&-`, AC-017 text, markers kept), DO-m10 (tool list), CR-m1 (VM allowlist dropped), CR-m2 (keys trimmed), CR-m3 (fixtures cut), CR-m4 (D5 deleted), CR-m5 (port by minimal change), CR-m6 (probe untouched), CR-m7 (FR-002), SEC-m-1 (no argv fallback), SEC-m-3 (stale file cleanup), SEC-m-4 (socket code deleted), SEC-m-5 (control characters, size cap), SEC-m-6 (curl flags). Accepted as not done: DO-m3 (swappiness, zram priority tuning), DO-m8 (moot), DO-m9 (exit node stays on, L8), SEC-m-2 (header via fd 4; root-only, would rewrite the wrapper), SEC-m-6 `https://` requirement (tailnet traffic is encrypted), SEC-m-7 (`--accept-dns` as the reference), SEC-m-8 (feiyi design, R7), SEC-m-9 (public names are generic).

## Rollout and rollback

**Rollout**: T000, then owner steps (quickstart 1), then one pull request, `test` green, merge. `vm-setup` runs in `vm` and recreates the runner at 160m once it is idle. Dispatch `tailscale`, then `feiyi`, then all three.

**Rollback**: revert the pull request. The reverted `runner.sh` (rev 5, label 6) recreates the runner at 256m on the next push run. A feiyi container with the new caps keeps running; the previous image is `sudtanj/feiyi:prev`. The reverted workflows use the same `vm` environment. To stop without a revert, disable the workflow in the Actions tab.

## Open risks

1. `dilu-env` fails closed on a missing key, so a typo in a key name turns every dispatch red; the first live dispatch (`runner` alone) is the check. No empty value is used, so the empty-value question is closed.
2. `tailscale up --auth-key=file:` support is unverified; the script fails closed if the installed version lacks it.
3. The migration port is tested against stubs, not Docker. A live run on a volume copy is the real proof (R6).
4. Memory: the budget is oversubscribed and the caps are untested on this VM (CR-M7, DO-M1).
5. The three remote ceilings do not fit the job cap together (DO-M4).
6. Reboot, last run wins, exit node and host-network exposure, `:latest`: accepted (L4, L8, L9, R1).
7. `dilu-env` masking: `::add-mask::` behaviour when output goes to Loki is outside this feature (CR-M3).
