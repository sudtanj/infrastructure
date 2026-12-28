# Implementation Plan: GCP VM init for tailscale and feiyi, scripts renamed to gcp-vm

**Branch**: `009-gcp-vm-init` | **Date**: 2026-12-28 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No script, workflow or test is written here. [tasks.md](./tasks.md) holds one engineer brief per task. [quickstart.md](./quickstart.md) holds the live checks.

**Decisions from the lead (final)**:

1. Reboot persistence (spec open question 1): option A. The `/etc` state (Tailscale unit, OOM drop-ins, sysctl file) and zram may be lost on reboot. The owner re-runs the workflow by hand. `boot.sh` changes only its comment paths. Recorded as a known limitation.
2. Job time (open question 2): keep `timeout-minutes: 20` and the 360 s pull timeout. A slow first pull is retried as a feiyi-only run.
3. The extra feiyi caps are accepted: `--cpus 1.75`, `--memory-reservation 512m`, `--pids-limit 320`.

**Decisions I took where the spec was silent** (flagged, change them in review if you disagree):

| ID | Decision | Why |
|----|----------|-----|
| D1 | `runner.sh` keeps its `vm-runner:` output prefix and `setup.sh` keeps `vm-setup:`. Only the new scripts print `gcp-vm-tailscale:` and `gcp-vm-feiyi:`. | FR-006 says nothing else in `runner.sh` changes, and `tests/vm-runner.sh` asserts the prefix. Renaming it is churn with no safety gain. |
| D2 | The constitution has no `scripts/vm`, `vm-run` or `environment: vm` text (grep), so it needs no edit and keeps version 1.5.0. | `tests/repo.sh` pins `**Version**: 1.5.0`. FR-002's amendment clause has nothing to amend. A VM-scripts clause would be a separate MINOR bump. |
| D3 | The comment in `docker-images/gh-runner/probe.sh` names `scripts/vm/boot.sh`. It is edited to the new path to satisfy AC-001. | Side effect: `probe.sh` is COPYed into the gh-runner image, so the merge rebuilds and republishes that image. `runner.sh` pins the old digest, so the VM is unaffected. |
| D4 | Secrets reach the VM as `NAME=value` header lines, a blank line, then the script. The `--command` string is generic: it exports each header line as `GCPVM_IN_<line>` and runs the script. The script holds its own allowlist, copies the allowed names, unsets every `GCPVM_IN_*`. | AC-009 forbids a secret name inside a `--command` string, so the allowlist cannot live there. No NUL byte and no newline literal cross the SSH session. |
| D5 | `tailscale up` receives the key as `--auth-key=file:<root-only tmpfs file>` when `tailscale up --help` mentions `file:`, else on argv (reference behaviour, visible to root only). | Keeps the key out of `ps` where the installed version allows. Unverified which version supports it; the fallback is logged to the VM log only. |
| D6 | The workflow-side check refuses a value with a newline or carriage return. NUL needs no check: an environment variable cannot hold one. | Stricter than AC-014 by one character, same code path. |
| D7 | `TS_EXTRA_ARGS`, `TS_BIN_DIR`, `TS_AUTHKEY_FILE`, `TAILSCALE_*` aliases, `FORCE`, `TS_FORCE_REAUTH`, `TS_CHECK_MINUTES`, `TS_DNS64*`, `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `DNS64_MODE`, `INIT_DEBUG` and the feiyi tuning vars are not in any allowlist. They stay script defaults (spec Non-Goals). The validation of the enum values (AC-019) stays in the script for the day a key is added. | The reference word-splits `TS_EXTRA_ARGS` into a root command line: a trust boundary the spec did not ask to keep. |

## Summary

Rename `scripts/vm/` to `scripts/gcp-vm/`, `vm-run.yml` to `gcp-vm-run.yml` and the environment `vm` to `gcp-vm`. Add `scripts/gcp-vm/tailscale.sh` and `scripts/gcp-vm/feiyi.sh`, ports of the two reference scripts, with output reduced to status lines on fd 3 and all detail in a log on the VM. Lower the runner to `--memory 160m` and bump `CONFIG_REV` to 6. Add two checkboxes to the workflow, in the order `tailscale`, `feiyi`, `runner`. Extend `tests/repo.sh` so the workflow text, the key lists and the cap strings stay in step.

## Technical Context

**Execution environment**: unchanged from 008. Workflow job in the pinned dilu-runner image. The scripts run on the VM (Container-Optimized OS) as root with the VM's own tools (`awk`, `curl`, `ip`, `ss`, `sed`, `grep`, `cmp`, `tee`, `systemctl`, `docker`). Tests run in dilu-runner: bash 5.3 builtins only, no `command rm`.

**Secrets**: `BWS_ACCESS_TOKEN` only, from the `gcp-vm` environment. Bitwarden keys through `DILU_KEYS` (28 keys, below).

**Constraints**: job cap 20 minutes. VM has 1 GB RAM: one SSH session at a time. Nobody runs `tests/repo.sh`, Docker or a build on the planning or engineering machine; CI runs the suites (about 10 minutes for `repo.sh`).

## Constitution Check

| Principle | Result |
|-----------|--------|
| I. dilu-runner by digest | PASS. Workflow keeps the same digest, `dilu-env`, `DILU_KEYS`, token on that step only. VM scripts run on VM tools (CLAUDE.md already says so). |
| II. One CI secret | PASS. No new `secrets.` name. |
| III. Nothing private in logs | PASS by design: status lines only on fd 3, values never printed, `dilu-env` masks. Checked by AC-027 and quickstart 8. |
| IV. Simplicity | PASS with one cost: two ported scripts of several hundred lines each. Complexity Tracking lists what is cut from the reference. |
| V. Tested changes | PASS with gaps (spec "Gaps against Principle V"): text checks in `tests/repo.sh`, live checks in quickstart. |
| VI. Public repo | PASS. Placeholders only. The tag `tag:home` and `gcp-free-tier-vm` hostname default are generic policy text. |

## Project Structure

```text
specs/009-gcp-vm-init/{spec,plan,tasks,quickstart}.md
scripts/vm/                         git mv  ->  scripts/gcp-vm/   (boot.sh, runner.sh, setup.sh)
scripts/gcp-vm/runner.sh            edit    160m, CONFIG_REV=6, comment paths
scripts/gcp-vm/setup.sh             edit    comment path
scripts/gcp-vm/boot.sh              edit    comment paths only
scripts/gcp-vm/tailscale.sh         new     port of init-tailscale.sh
scripts/gcp-vm/feiyi.sh             new     port of init-feiyi.sh
.github/workflows/vm-run.yml        git mv  ->  gcp-vm-run.yml, then edit
.github/workflows/ci.yml            edit    two script paths, environment
tests/repo.sh                       edit    rename, new rules, fixtures
tests/vm-runner.sh                  edit    paths, 160m, rev 6
tests/vm-setup.sh                   edit    paths
tests/public.sh                     edit    paths in allow lists
README.md, CLAUDE.md                edit    names, budget table, keys, owner steps
docker-images/gh-runner/probe.sh    edit    comment path only (D3)
```

Unchanged on purpose: `scripts/gcp/bootstrap.sh` (owner-side bootstrap; its `vm-runner` service account name is unrelated), `scripts/ci/gh-runner-api.sh`, `.specify/memory/constitution.md` (D2), every folder under `specs/` except 009, `tests/bootstrap.sh`, `tests/runner-api.sh`, `tests/image.sh`.

Mode bits: the new scripts are mode 644, like `runner.sh`. The workflow only reads them with `$(<...)`, and `repo.sh`'s exec-bit scan treats that form as safe.

## Architecture decision

**Chosen**: keep the 008 design (allowlist is the workflow text, one `if` block per script, exact-lines test) and add two blocks with their own exact text. The two new scripts follow the `runner.sh` convention: `main()` plus final call at top level, lock, log file, fd 3 status lines.

**Rejected**:

| Alternative | Why not |
|-------------|---------|
| One `dilu-env` step per script, each with its own `DILU_KEYS` | Needed only if Bitwarden refuses empty values. It triples the step texts the test must pin. Kept as the documented fallback (open risk 1). |
| Secret allowlist inside the `--command` string | AC-009 forbids secret names there. D4 puts it in the script. |
| Secrets as `-e NAME=value` or `--authkey=` on a command line | Shows in `ps` on the VM. `--env-file` on tmpfs, deleted at once (FR-011). |
| Header with a NUL terminator | Unproven through `dilu-gcp-ssh` stdin. D4 needs only text lines. |
| Re-applying zram, the unit and drop-ins from `boot.sh` | Lead decision 1. |
| Shared library sourced by both scripts | Spec non-goal; two self-contained streams are easier to review and truncate safely. |
| Stub-based behaviour tests for the new scripts | The lead wants the tests in `tests/repo.sh`. The rollback path (R6) is then covered by review and a live run on a volume copy. Optional follow-up listed in tasks (T015), not built unless asked. |
| Putting `exit "$vrc"` handling in a new helper | Not needed: `runner` is last in textual order, so its block keeps `vm-setup`'s lines verbatim, including the final `exit "$vrc"`. The tailscale and feiyi blocks sit before it and do not exit. 008's "second script rewrite" does not apply. |

## Interfaces

### Workflow `.github/workflows/gcp-vm-run.yml`

Start from `vm-run.yml` (`git mv`), then change exactly:

- `name: gcp-vm-run`; job id `gcp-vm-run`; `environment: gcp-vm`.
- Inputs in this order, each `type: boolean`, `default: false`, description by file name only (no `scripts/` text): `tailscale` (`tailscale.sh (install or update Tailscale and join the tailnet)`), `feiyi` (`feiyi.sh (replace the feiyi container with fixed caps)`), `runner` (unchanged).
- Job `env:` in the same order: `RUN_TAILSCALE`, `RUN_FEIYI`, `RUN_RUNNER`, each `${{ inputs.<x> }}`.
- Step 2 run line, exactly: `[[ $RUN_TAILSCALE == true || $RUN_FEIYI == true || $RUN_RUNNER == true ]] || { echo "gcp-vm-run: tick at least one script"; exit 1; }`
- `DILU_KEYS` (one line, quoted), in this order:
  `GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO` then
  `TS_AUTHKEY TS_HOSTNAME TS_PING_PEER CODEX_BASE_URL` then
  `CODEX_API_KEY CODEX_MODEL CODEX_MAX_TOKEN GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE FEIYI_BACKUP_INTERVAL_SECS`.
  That is 6 + 4 + 18 = 28 keys, no duplicate (`CODEX_BASE_URL` is listed once, forwarded to two scripts).
- Run block, three `if` blocks in order. The `runner` block is `vm-setup`'s eight lines verbatim with `runner.sh` at its new path. The new blocks (each line shown trimmed, indented two spaces per level in the file):

```bash
if [[ $RUN_TAILSCALE == true ]]; then
  hdr=""
  for k in TS_AUTHKEY TS_HOSTNAME TS_PING_PEER CODEX_BASE_URL; do
    v=${!k}
    [[ $v != *[$'\n\r']* ]] || { echo "gcp-vm-run: $k holds a line break"; exit 1; }
    [[ -z $v ]] || hdr+=$k=$v$'\n'
  done
  printf '%s\n%s\n' "$hdr" "$(<scripts/gcp-vm/tailscale.sh)" |
    dilu-gcp-ssh --command 'sudo timeout -k 10 240 bash -c '\''set +x; while IFS= read -r l && [[ -n $l ]]; do export "GCPVM_IN_$l" 2>/dev/null; done; exec bash -c "$(cat)"'\'''
fi
```

The `feiyi` block is identical except `RUN_FEIYI`, the key list (the 19 feiyi keys of FR-010, in the order above, starting with `CODEX_BASE_URL`), `feiyi.sh` and `timeout -k 10 480`. The `runner` block keeps `timeout -k 10 900`.

Notes for the engineer:

- `hdr`, `k`, `v` and `l` are plain shell variables that are never echoed. The only message names the key (`$k`), never `$v`. Under `set -u`, a key missing from `DILU_KEYS` aborts the step (fail closed).
- The `--command` text holds no key name and no `$'...'` form, so AC-009's check on it is a plain substring test.
- No comment, `set +e`, `trap` or `|| true` may appear in the run block (FR-012).
- `dilu-gcp-ssh` and the rest of the step inherit every loaded key in their environment. That is `dilu-env`'s design and the same as `vm-setup`. The VM-side allowlist is what limits each script.

### VM-side contract (both new scripts)

The first lines of `main()`, before anything else, in this order:

1. `umask 077`; `exec 9>/run/gcp-vm-<script>.lock`; `flock -n 9 || { echo "gcp-vm-<script>: busy"; exit 75; }`.
2. Read inputs: for each name in the script's `allowed=( ... )` array, if `GCPVM_IN_<name>` is set, `export <name>` with that value. Then collect every other `GCPVM_IN_*` name; if any exists, print `gcp-vm-<script>: input <NAME> is not accepted` (name only) and exit 2. Then `unset` all `GCPVM_IN_*`. The `allowed` array is the only place the names live on the VM.
3. `LC_ALL=C`; trim the log to its last megabyte as `runner.sh` does; `exec 3>&1 >>/var/log/gcp-vm-<script>.log 2>&1`; `say() { printf 'gcp-vm-<script>: %s\n' "$*" >&3; }`.
4. `set -euo pipefail; set -o errtrace; trap 'on_err $LINENO' ERR; trap on_signal TERM HUP INT`. `on_err` runs the script's undo (legacy restore for feiyi, backup restore for Tailscale) and prints `failed <step> line <n>`.
5. The step labels, each ending in `say "<step> unchanged|changed|skipped"`.

The log gets full detail (host snapshot, hostname, addresses, tailnet, node, tags, container ids). `INIT_DEBUG` governs the log only. Captured Docker and curl output passes through `redact()` (ported, with the key list extended to every secret name) before it reaches the log, and never reaches fd 3. Printing a value anywhere is a bug; printing the value of a URL key is never needed, only `url_host` in the log.

### `scripts/gcp-vm/tailscale.sh`

Port of `init-tailscale.sh`, stage by stage. Step labels and what changes from the reference:

| Step label | Reference section | Port notes |
|------------|-------------------|------------|
| `input` | env parsing | Allowlist `TS_AUTHKEY TS_HOSTNAME TS_PING_PEER CODEX_BASE_URL`. `TS_HOSTNAME` default `gcp-free-tier-vm`, must match `^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$`. `TS_PING_PEER` entries match `^[A-Za-z0-9._:/@%?=&+,-]+$` and none starts with `-`; `CODEX_BASE_URL` must start `http://` or `https://` and hold no space, quote or backslash. Enum vars (`TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `TS_DNS64`) keep the reference `case` and fail naming the variable (AC-019). Failure prints the key name only. |
| `bindir` | exec-capable dir | Reuse an existing install dir first (`systemctl show` path must match `^/[A-Za-z0-9._/-]+$` or it is ignored), else `/var/lib/docker/tailscale-bin`. Bind mount, remount `exec`, tmpfs last resort: ported as is. |
| `dns64` | `ensure_dns64` | Ported. Detail to log. |
| `binary` | version check, install, update | `TS_CHECK_MINUTES` fixed 720, `FORCE` unset. Stamp file under `/var/cache/tailscale`. `curl -m` on every request, `--max-time 300` on the tarball. `.bak` restore on any failure and on `on_signal`. Label prints `unchanged` when action is `none`, else `changed`. |
| `sysctl` | exit-node forwarding | Ported with the `accept_ra` guard. |
| `unit` | systemd unit | Ported with `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`. `cmp` first, restart only when the unit or the binary changed or the service is down. |
| `auth` | `up` or `set` | Authenticated and no force: `tailscale set` only. Not authenticated and `TS_AUTHKEY` empty: **fail**, print `TS_AUTHKEY is empty` (the reference only warns; AC-023 requires a failure and no host network change, so this check runs before any step that touches the network, right after `input`). Otherwise `up` with D5 for the key, `--advertise-tags=tag:home`, `--hostname`, `--timeout=60s`. |
| `health` | verification 1 to 10 | Ported. Detail to log. `bad` fails the run. |
| `routes` | step 10 | Ported with the VPC-gateway and metadata guard. Prints `routes changed` and the log line `turned off` when it turns accept-routes off. The AC-024 word `turned off` goes to fd 3 as `routes changed (accept-routes turned off)`, no address. |
| `peers` | step 11 | Strict for `TS_PING_PEER` and `CODEX_BASE_URL`, warning for auto-picked peers. Every `curl` uses `--url "$u"` so a URL cannot be read as an option. |
| `identity` | registered identity | Block goes to the log only. Fails when the control plane says offline. |
| `done` | summary | One line on fd 3: `ok <action>`. |

The ordering rule from AC-023: the `input`, `auth precheck` and `dns64` steps never change host network state before the key check passes. Reference order puts DNS64 before auth; the port checks "authenticated or key present" first, because `dns64 auto` can rewrite resolver config.

### `scripts/gcp-vm/feiyi.sh`

Port of `init-feiyi.sh`. Differences from the reference and why:

| Area | Port |
|------|------|
| Allowlist | The 19 keys of FR-010. `CODEX_API_KEY` and `GH_TOKEN` must be non-empty (AC-015), checked in step `input` before the image pull. Empty optional keys are unset. |
| Validation | `CODEX_MODEL` and `CODEX_BASE_URL` hold no `"`, backslash or control character (they land in a TOML file). `CODEX_MAX_TOKEN` defaults to 8192 and must be digits. `FEIYI_BACKUP_INTERVAL_SECS` empty or digits. `PASEO_APP_BASE_URL`, `PASEO_ZILONG_MCP_URL`, `ANTHROPIC_BASE_URL`, `FEIYI_BACKUP_TURSO_URL`: empty or `http(s)://` with no space. All three backup keys set together or none (the reference rule), else fail naming the key that is missing. |
| Caps | Constants once, with the budget comment (`# budget on 1 GB: feiyi 640 + runner 160 + tailscaled 80 = 880 MB of caps`): `--memory 640m --memory-reservation 512m --cpu-shares 1024 --cpus 1.75 --oom-score-adj -500 --pids-limit 320 --ulimit nproc=640:640`. `--memory-swap` = 640 plus the zram size (at most 512), or 640 with no zram. No `MEM_MB`, `CPU_LIMIT`, `HOST_RESERVE_MB`, `PIDS_LIMIT`, `CONTAINER_SWAP_MB` override. |
| Host swap | No `fallocate`, no `/swapfile`, no `vm.swappiness`. If `swapon --show --noheadings` is empty: log `swap none` and continue. |
| zram | Ported, best effort. Label `zram changed|unchanged|skipped`. Lost on reboot (decision 1). |
| OOM drop-ins | `OOMScoreAdjust=-900` for `ssh sshd tailscaled docker`, written if missing, one `daemon-reload`. |
| Pull | `PULL_TIMEOUT_SECS=360`. The pull runs in the background with its output in a file under `/run` (mode 600, removed on every exit). A status line `pull waiting` goes to fd 3 every 60 s so the SSH session does not look idle; no value in it. A timeout kills the pull, leaves the container alone and exits 1 with `pull timed out`. |
| Hash | Same inputs as the reference plus the new caps and `CONFIG_REV`. Bump `CONFIG_REV` to `9` (the reference is at 8). Equal hash and running: `unchanged`, remove the legacy container if present, exit 0 (AC-013). |
| Legacy | `stop_legacy`, `restore_legacy`, `remove_legacy` ported. The old container is removed only after feiyi has run 5 s with zero restarts (AC-016). `on_signal` and `on_err` call `restore_legacy` while `phase` says feiyi replaced it. |
| Port check | `ss` finds port 6768 in use: exit 1 before `docker volume create`, legacy container kept, log says how to free the port (AC-017). |
| `docker run` | Secrets and the other `-e` values go through `--env-file "$envf"` where `envf=/run/gcp-vm-feiyi.env.$$`, created under `umask 077`, removed right after `docker run` returns and by an `EXIT` trap. Non-secret fixed values may stay as `-e`. The `PASEO_ZILONG_API_KEY=$CODEX_API_KEY` line goes into the env file. A failed `docker run` prints the redacted error to the log, removes the file, restores the legacy container, fails (AC-029). |
| Seeding | `docker exec -i -u 0 --env-file` with a second root-only file for `CODEX_BASE_URL` and `CODEX_MODEL`, not `-e NAME=value`. The seed script is unchanged apart from the comment text. |
| Docker socket | `PASEO_DOCKER_SOCKET` and `DOCKER_SOCK` are not forwarded keys, so the default 0 holds and the socket is never mounted from this workflow. The code path stays (AC-020) and is exercised only if a later change adds the key. |
| Codex check | Ported. The key goes in on curl stdin (`-K -`). Never fails the run. Only the host part reaches the log. |
| Pairing | Not printed anywhere. |
| Output | `say` lines: `docker`, `input`, `zram`, `dns64`, `protect`, `pull`, `container`, `seed`, `gitcred`, `codex`, `legacy`, `done`. Each ends `changed`, `unchanged` or `skipped`; `failed <step> line <n>` on error. |

### `tests/repo.sh` changes

All work sits between `# vm-run BEGIN` and `# vm-run END`, apart from the rename edits listed in the next section. Rename the markers to `# gcp-vm-run BEGIN` and `# gcp-vm-run END`. Keep the `vmrun-*` tag names (they are internal, contain no `vm-run` substring).

**Parser and variables**

- `vr_file=.github/workflows/gcp-vm-run.yml`; `re_vr_script='scripts/gcp-vm/([A-Za-z0-9_-]+)\.sh(.*)'`; every `scripts/vm/` in the section becomes `scripts/gcp-vm/`; `VR_JOBS` must equal `gcp-vm-run`; `VR_ENV` must equal `gcp-vm`.
- In `vr_ci_read` the setup line match becomes `*scripts/gcp-vm/setup.sh*`; the CI environment rule at line 935 (`vm-env`) wants `gcp-vm`.
- `vr_parse` records, per `if` block, the `for k in ...; do` key list in `VR_KEYS[$blk]` (regex `^for k in ([A-Z][A-Z0-9_]*( [A-Z][A-Z0-9_]*)*); do$`).

**Rules (tag, rule, AC)**

| Tag | Rule | AC |
|-----|------|----|
| `vmrun-input` | inputs are exactly `tailscale feiyi runner`, in that order, each boolean with default false, description with no `scripts/` text | 004 |
| `vmrun-block` | unchanged mechanism: input, env line, step-2 term and `if` line agree one to one, in order | 004 |
| `vmrun-script` | each `scripts/gcp-vm/<f>.sh` named is a regular file; `setup` and `boot` never named; block `x` names `scripts/gcp-vm/x.sh` | 004 |
| `vmrun-steps` | step-2 run line equals the guard in the interface above, message `gcp-vm-run: tick at least one script` | 005 |
| `vmrun-env` | `environment: gcp-vm` | 007 |
| `vmrun-runblock` | rewritten, see below | 006, 009, 014 |
| `vmrun-keys` | new, see below | 008 |
| `vmrun-drift` | the runner block still matches `vm-setup`'s eight lines; `DILU_KEYS` check changes to prefix | 008 |
| `vmrun-order` | block order in the run step is `tailscale`, `feiyi`, `runner` (inputs order proves it through `vmrun-block`; this rule names a swapped run step on its own) | 006 |
| `vmrun-oldname` | new: no `scripts/vm/`, `vm-run` (not preceded by `gcp-`) or `environment: vm` in the scanned files | 001 |

**`vmrun-runblock`**: for each input in order, build the expected lines from a template table keyed by input name:

- `runner`: `if` line, `vm-setup`'s eight lines (path swapped as today), `fi`.
- `tailscale` and `feiyi`: the exact lines in the interface section above, with the key list taken from the block's own `for` line and the timeout and script file taken from a table (`tailscale` 240, `feiyi` 480). Any line that differs, any extra line and any comment fails and is named. An input with no template fails (`no block template for input x`), so adding a script is a test change by design.

**`vmrun-keys`**: (a) `DILU_KEYS` words equal `vm-setup`'s six, then the four tailscale keys, then the 18 feiyi-only keys, in that order, with no duplicate; (b) every key in a block's `for` list is in `DILU_KEYS`; (c) each block's key list equals the `allowed=( ... )` array in its script file (read with the same line parser); (d) the `--command` strings contain no key name from `DILU_KEYS` (substring test over the list); (e) the tailscale list is `TS_AUTHKEY TS_HOSTNAME TS_PING_PEER CODEX_BASE_URL` and the feiyi list is the 19 keys of FR-010. (e) is hard-coded so a widened list needs a test edit.

**`vmrun-oldname`**: `check_old_names NAME TEXT` over each file of this fixed list (no `git`, no recursion in dilu-runner, so globs): `.github/workflows/*.yml`, `scripts/*/*.sh`, `tests/*.sh` except `tests/repo.sh` itself, `README.md`, `CLAUDE.md`, `.specify/memory/constitution.md`, `docker-images/*/*.sh`, `docker-images/*/Dockerfile`. `tests/repo.sh` is excluded because its fixtures spell the old names; the old strings in its own rules are built by concatenation anyway, as `public.sh` does. The `vm-run` match is a regex with a boundary: `(^|[^a-z-])vm-run`. The existing tag `vm-run-expr` in the `vm-setup` rule is renamed `vm-setup-expr` (three places: the rule and two fixtures) so it no longer matches.

**Fixtures to add** (one mutation of the real `gcp-vm-run.yml` text each, `vr_mut`; keep all existing ones, with paths and names updated):

1. inputs in the wrong order (`feiyi` before `tailscale`) (`vmrun-input`);
2. `tailscale` input missing with its env line, term and block left in (`vmrun-block`);
3. `RUN_FEIYI` env line missing (`vmrun-block`); step-2 term for `feiyi` missing (`vmrun-block`); `if` block for `tailscale` missing (`vmrun-block`);
4. blocks swapped in the run step (`vmrun-order`);
5. `feiyi.sh` replaced by `setup.sh` in the feiyi block (`vmrun-script`);
6. a key in the tailscale `for` list that is not in `DILU_KEYS` (`vmrun-keys`); a key dropped from `DILU_KEYS` (`vmrun-keys`); a duplicate in `DILU_KEYS` (`vmrun-keys`); the six leading keys reordered (`vmrun-keys`);
7. a key name inside a `--command` string (`vmrun-keys`);
8. the line-break check line removed from the feiyi block (`vmrun-runblock`); `echo "$v"` added to the tailscale block (`vmrun-runblock`); a comment inside the feiyi block (`vmrun-runblock`); `timeout -k 10 240` changed to `600` in the tailscale block (`vmrun-runblock`);
9. `environment: vm` (`vmrun-env`) and `environment: prod` (existing);
10. guard message still saying `vm-run:` (`vmrun-steps`);
11. `old name` fixtures for `check_old_names`: a text with `scripts/vm/x.sh`, one with `vm-run.yml`, one with `environment: vm`: each must fail; a text with `gcp-vm-run` and `scripts/gcp-vm/` must pass;
12. the script `allowed=` array of the real `tailscale.sh` with one name removed (text fixture) (`vmrun-keys`).

Static script-shape rules for the two new files, in a function `check_gcpvm_script NAME TEXT FILE` with its own fixtures (tags `gcpvm-*`):

| Tag | Rule | AC |
|-----|------|----|
| `gcpvm-toplevel` | the only non-comment, non-blank top-level lines are `main() {`, its closing `}` and `main "$@"` | 028 |
| `gcpvm-lock` | holds `umask 077`, `flock -n 9` and a lock path under `/run/gcp-vm-` | FR-003 |
| `gcpvm-fd3` | holds `exec 3>&1 >>` and a `say()` that writes `>&3`; no `echo` or bare `printf` that is not redirected to `>&3` or a file (lines outside heredocs) | 027 |
| `gcpvm-trace` | no `set -x`, no `xtrace`, no `GITHUB_` text; holds `set +x` | FR-003 |
| `gcpvm-allowlist` | holds one `allowed=(` line; every name matches `^[A-Z][A-Z0-9_]*$` | 008 |
| `feiyi-caps` | feiyi.sh holds each of `--memory 640m`, `--cpu-shares 1024`, `--oom-score-adj -500`, `--cpus 1.75`, `--memory-reservation 512m`, `--pids-limit 320`, `PULL_TIMEOUT_SECS=360`, `OOMScoreAdjust=-900`, each exactly once as a constant or flag | 012, 018 |
| `feiyi-swap` | no `fallocate`, no `/swapfile`, no `swappiness` outside a comment | 026 |
| `feiyi-envfile` | holds `--env-file`; no `-e` flag whose value names a secret key (list of the 8 secret names plus `PASEO_ZILONG_API_KEY`) | FR-011 |
| `feiyi-legacy` | holds `restore_legacy`, `stop_legacy`, `remove_legacy`, `sleep 5` before the remove, and a `docker update --restart=no` | 016 |
| `ts-limits` | tailscale.sh holds `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`, `--advertise-tags=tag:home` | FR-007 |
| `ts-noargv` | no `TS_EXTRA_ARGS` | D7 |

`runner.sh` rule `gcpvm-runner-caps`: the runner `docker run` line holds `--memory 160m --memory-swap 512m`, `--cpu-shares 128`, `--oom-score-adj 1000`; `CONFIG_REV=6`; the registration container still holds `--memory 256m` (AC-010). `tests/vm-runner.sh` carries the same edit (its argv fixtures change `256m` to `160m` for the run container only).

## Every reference to the old names (grep result)

| File | What changes |
|------|--------------|
| `.github/workflows/ci.yml` | line 78 `environment: gcp-vm`; lines 102 and 103 `scripts/gcp-vm/setup.sh` and `scripts/gcp-vm/runner.sh`. Nothing else. Job and group stay `vm-setup`. |
| `.github/workflows/vm-run.yml` | `git mv` to `gcp-vm-run.yml`, then the interface above |
| `tests/repo.sh` | markers, `vr_*` section, plus the `vm-setup` rule fixtures at 1129, 1147, 1236 to 1246, 1328, 1356 to 1363, 1728, 1743 to 1744, 2135, 2333 (`environment: vm` becomes `gcp-vm`, `scripts/vm/` becomes `scripts/gcp-vm/`), rule at 935 (`vm-env` wants `gcp-vm`), tag `vm-run-expr` |
| `tests/vm-runner.sh` | lines 2, 16, 17 paths; 850, 872, 887 `256m` to `160m` for the run container (417 registration keeps 256m); 926 `rev == 6` and its message |
| `tests/vm-setup.sh` | paths at 2, 11, 360, 419 to 448, 520, 760 to 886 |
| `tests/public.sh` | line 30 and 259 and 275 and 289 to 291 paths. The three private-range literals stay allowed only in `runner.sh` and `boot.sh` at their new paths. |
| `README.md` | lines 15 to 25, 49, 118 to 152, 161 to 163: names, a new section, the budget table, the keys per script, owner steps, accepted risks |
| `CLAUDE.md` | line 5 `scripts/gcp-vm/` |
| `scripts/gcp-vm/{setup,runner,boot}.sh` | comment paths; `runner.sh` 160m and rev 6 |
| `docker-images/gh-runner/probe.sh` | line 8 comment (D3) |
| `.specify/memory/constitution.md` | none (D2) |
| `scripts/gcp/bootstrap.sh` | none. Its `vm-runner` is a service account name, not a path. |
| `specs/00x` folders | none (AC-002) |

`tests/public.sh` needs one check: the new scripts must not contain a private-range literal. The reference scripts contain none (they use `169.254.169.254`, `100.` as a grep pattern and `2001:4860:4860::` resolvers), so no new allow-list entry. If an engineer adds one, `public.sh` fails: remove the literal instead of widening the list.

## Resource budget (README table, FR-005)

| Tenant | Memory cap | Swap ceiling | CPU | OOM score |
|--------|-----------|--------------|-----|-----------|
| feiyi | 640m (reservation 512m) | 640m + zram up to 512m | shares 1024, `--cpus 1.75` | -500 |
| runner | 160m | 512m total (352m of swap) | shares 128, `--cpus 1` | 1000 |
| tailscaled | `MemoryMax=80M` (about 40M used) | none set | `CPUQuota=20%` | -900 drop-in |
| sshd, docker | none | none | none | -900 drop-in |

640 + 160 + 80 = 880 MB of caps on 1 GB. Caps are limits, not reservations. Under host pressure the kernel kills the runner first.

## Implementation steps

One pull request. The renames go first because every later task edits files at the new paths.

- **S1 (sequential)**: T001 the rename and path edits.
- **S2 (parallel after S1)**: T002 `runner.sh` and `tests/vm-runner.sh`; T003 `tailscale.sh`; T004 `feiyi.sh`; T005 `tests/repo.sh` rules; T006 README and CLAUDE.md. T005 reads the key lists and the `allowed=` line shape from this plan, so it does not wait for T003 and T004.
- **S3**: T007 the workflow edit (needs T003 and T004 so the script files exist, and T005 so the rules can run). T008 integrate: push, read CI, review the diff.
- **S4 (owner)**: T009 environment and Bitwarden before merge; T010 live checks after merge.

Briefs are in [tasks.md](./tasks.md).

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Syntax | `bash -n` on every changed `*.sh` and on `tests/repo.sh` | `ci.yml` test job |
| Static, workflow | rules and fixtures above | `tests/repo.sh` |
| Static, scripts | `check_gcpvm_script` rules and fixtures, `gcpvm-runner-caps` | `tests/repo.sh`, `tests/vm-runner.sh` |
| Static, names | `vmrun-oldname` plus fixtures | `tests/repo.sh` |
| Static, public | no real identifier, no private-range literal in new files | `tests/public.sh` |
| Diff | `scripts/gcp/bootstrap.sh` and `specs/00[1-8]*` unchanged against base; `ci.yml` diff is three lines | review in T008 |
| Live | AC-003, 011 to 026, 029, 031 | quickstart |

Tests qa can write before any code exists (all in `tests/repo.sh`; each fails until its task lands):

1. `vmrun-input`: the real file has inputs `tailscale feiyi runner`; fixtures for wrong order, string type, default true.
2. `vmrun-block`: fixtures that drop one partner (env line, term, `if` line) for `feiyi` and for `tailscale`.
3. `vmrun-order`: swapped blocks fail.
4. `vmrun-runblock`: exact lines per template; mutation fixtures (extra echo, comment, `set +e`, `|| true`, line-break check removed, timeout changed).
5. `vmrun-keys`: prefix, no duplicate, every forwarded key listed, equality with the script `allowed=` array, no key name in a `--command`.
6. `vmrun-steps`: the guard line with three terms and the `gcp-vm-run:` message.
7. `vmrun-env`, `vmrun-if`, `vmrun-timeout`, `vmrun-concurrency`: names updated, old fixtures re-pointed.
8. `vmrun-oldname`: three failing fixtures and one passing text that uses `gcp-vm-run` and `scripts/gcp-vm/`.
9. `gcpvm-*`, `feiyi-*`, `ts-*`: one mutation fixture each (remove a cap, add `fallocate`, add `-e GH_TOKEN=`, add a line after `main "$@"`).
10. `gcpvm-runner-caps`: `256m` back on the run container fails; `CONFIG_REV=5` fails.
11. Properties (mutation loops): dropping any one line of any block fails `vmrun-runblock`; dropping any one name from `DILU_KEYS` fails `vmrun-keys`; removing any one cap string from `feiyi.sh` fails `feiyi-caps`.

No test uses `command rm`, `mktemp`, `grep`, `sed` or `awk`.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Rename | a reference to `scripts/vm/` is missed | `vmrun-oldname`, `bash -n`, `vmrun-script` | `repo.sh` red | fixtures in item 8 |
| Rename | environment `gcp-vm` missing at merge | `dilu-env` gets an empty token | job red at the Bitwarden step, no SSH | live AC-003 |
| Dispatch | nothing ticked | step 2 | exit 1, no secret loaded | `vmrun-steps`, live |
| Bitwarden | a key is missing, or an empty value is refused | `dilu-env` exit 65 | job red before SSH. Fallback: one `dilu-env` step per script | open risk 1, quickstart 1 |
| Workflow | value holds a line break | block check | exit 1 naming the key, no SSH | `vmrun-runblock`, live |
| SSH | IAP down, remote timeout, script fails | non-zero (pipefail) | later scripts do not start | flags static, live |
| VM input | unknown `GCPVM_IN_*` name | step `input` | exit 2 naming the name | `gcpvm-allowlist`, live |
| tailscale | key empty and node not authenticated | auth precheck | fail naming `TS_AUTHKEY`, no network change | live AC-023 |
| tailscale | download fails mid-update | `install_ts` returns 1 | `.bak` binaries restored, service started, exit 1 | review, live |
| tailscale | run killed between stop and restore | `on_signal` | same restore | review |
| tailscale | accepted route captures the gateway | step `routes` | accept-routes off, `routes changed` | live AC-024 |
| tailscale | peer does not answer | step `peers` | strict: fail; auto-picked: warn | live AC-025 |
| feiyi | `CODEX_API_KEY` or `GH_TOKEN` empty | step `input` | exit 1 before pull, container untouched | live AC-015 |
| feiyi | pull stalls | 360 s loop | pull killed, container untouched, exit 1 | `feiyi-caps`, live |
| feiyi | port 6768 taken | `ss` check | exit 1, legacy kept | live AC-017 |
| feiyi | `docker run` fails | non-zero | redacted error to the log, env file removed, legacy restored | live AC-029 |
| feiyi | new container unstable within 5 s | state and restart count | legacy restored, exit 1 | review (R6) |
| feiyi | job cancelled mid-run | `timeout -k`, `on_signal` | legacy restored, env file removed by `EXIT` trap | review |
| feiyi | zram or drop-in cannot be written | best effort | `skipped`, run continues | live |
| runner | busy with a job | `wait_idle` (existing) | exit 75, next push run retries | existing |
| Concurrency | two runs | shared group plus per-script `flock` | second waits or prints `busy` | existing, live |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **A secret in the public log.** Likely paths: `set -x` in a VM script, a Docker error echoing `-e` values, `export` error text on a malformed header line, `ps` on the VM, `redact()` missing a key. Prevented by `gcpvm-trace`, `feiyi-envfile`, `2>/dev/null` on the header export, header names fixed by the workflow, `redact()` covering every secret name, `dilu-env` masking, and quickstart 8 (read the first ten logs).
2. **`dilu-env` refuses empty Bitwarden values, so every `gcp-vm-run` dispatch fails.** The push-triggered `vm-setup` keeps its six keys and is unaffected. Prevented by quickstart 1 (create the keys, dispatch `runner` alone first) and the per-script `dilu-env` fallback.
3. **feiyi is OOM-killed or the VM hangs with 880 MB of caps.** Prevented by the runner at 160m with score 1000, drop-ins at -900, host swap kept by `runner.sh`, and SC-003 (14 days of `OOMKilled`). A hit means re-cut the caps.
4. **The legacy migration loses state.** Prevented by the rollback path, the 5 s stability gate, volumes never removed, the owner's volume copy before the first run, and a function-by-function review of the port (T004 acceptance).
5. **A missed rename breaks the weekly deploy.** `vm-setup` streams `scripts/gcp-vm/setup.sh`; a wrong path is a red deploy. Prevented by `vmrun-oldname`, `bash -n` over `scripts/**`, the updated `vm-setup` command rules in `tests/vm-setup.sh`, and the post-merge `vm-setup` run (quickstart 2).

## Invariants (qa turns these into property tests)

- I1: for every input there is exactly one `RUN_<X>` env line, one step-2 term and one `if` block; inputs are exactly `tailscale feiyi runner`, in that order.
- I2: step 2 never mentions a secret, `dilu-env`, `dilu-gcp-ssh` or the API helper.
- I3: the `runner` block equals `vm-setup`'s eight lines, in order, contiguously.
- I4: the run block holds only the template lines; any extra or missing line fails.
- I5: `DILU_KEYS` starts with `vm-setup`'s six keys and has no duplicate; every key in a `for` list is in it; each `for` list equals its script's `allowed=` array.
- I6: no `--command` string holds a key name, `${{`, `set -x` or a `GITHUB_*` file name.
- I7: every `scripts/gcp-vm/*.sh` named is a file; `setup.sh` and `boot.sh` are never named.
- I8: the only trigger is `workflow_dispatch`; the job `if:` is the `main` guard; the environment is `gcp-vm`.
- I9: each new script has only comments, `main()` and its call at top level.
- I10: each cap constant appears once in its script; `feiyi.sh` has no swap file or swappiness text.
- I11: no scanned file outside `specs/` holds `scripts/vm/`, an unprefixed `vm-run`, or `environment: vm`.
- I12: a second run on a converged VM prints no `changed` line and restarts no container (live).

## feiyi-edge-cases checklist

- **Inputs**: handled. Checkboxes only. A secret value with a newline or carriage return fails on the workflow side naming the key (`vmrun-runblock`, live). NUL cannot exist in an environment variable (N/A). Empty optional keys are unset. One, all and zero ticked are valid or fail fast. Unicode and long values travel as bytes on stdin and into an env file; a value that would break the Codex TOML (`"`, backslash, control character in `CODEX_*`) is refused by name in step `input`. A duplicated header line: the later export wins. Oversize: far below the per-string environment limit.
- **State**: handled. First run on a bare VM; rerun on a converged VM (`unchanged`, I12); state from the reference scripts (the container is recreated once because the caps differ, R1). Crash mid-run: legacy restored, Tailscale `.bak` restored, env file removed by trap, half-written unit rewritten next run. Retry is safe. A truncated stream is a syntax error and runs nothing (I9).
- **Time and concurrency**: handled. Shared concurrency group, `flock -n` per script, `timeout -k 10` at 240, 480 and 900 s, `curl -m` on every request, pull 360 s, Docker preflight 20 s, job cap 20 minutes. A cancelled job leaves a restored or clean state. A clock step only moves the next Tailscale version check. The other repository's pipeline is not serialised (R1, accepted).
- **Resources**: handled. Budget table above. Disk: one Tailscale tarball kept, `docker image prune`, feiyi logs 5m x 2, VM logs trimmed at 1 MB, env files in `/run` and removed. First slow pull may exceed 360 s (decision 2). zram lost at reboot (decision 1).
- **Permissions and trust**: handled. Write access dispatches; `gcp-vm` limited to `main`; per-script allowlist on the VM; no value in argv, `ps`, log or `GITHUB_*`; `TS_EXTRA_ARGS` removed (D7); the Docker socket key is not forwardable. Two more root scripts for write-access users (R9).
- **UI**: handled. Three unticked checkboxes with file-name descriptions; a skipped job on a wrong ref, as in 008. Old run history stays under the old workflow name.

## Complexity Tracking

| Item | Why it is here |
|------|----------------|
| Two ported scripts, several hundred lines each | The spec asks for full ports. Cut from the reference: `TS_EXTRA_ARGS`, `TS_BIN_DIR`, `TS_AUTHKEY_FILE`, alias and `FORCE` knobs; the host swap file and swappiness; auto-sizing. |
| Header protocol with `GCPVM_IN_*` | The smallest scheme that keeps names out of `--command`, values out of argv, and needs no NUL or newline literal. |
| `check_gcpvm_script` rules | Cheap text checks that pin the caps and the output rule without running Docker. |

## Assessments

The lead had not handed over devops or security assessments when this was written. These are the planner's own review; replace them if either returns findings.

### Devops assessment

| Item | Finding | Result |
|------|---------|--------|
| Runner image digest | `gcp-vm-run.yml` keeps the digest `ci.yml` pins; the existing cross-check fails on a mismatch. | Pass |
| Timeouts | Job 20 minutes. Remote 240 + 480 + 900 s can exceed it; `timeout -k` and the rollback cover each script (R3, decision 2). | Pass, accepted |
| Concurrency | Group `vm-setup`, no cancel, unchanged. The 008 displacement risk stays. | Pass, accepted |
| Environment rename | Create and limit `gcp-vm`, move the secret, merge, then delete `vm` (R8). | Owner steps |
| Bitwarden | 28 keys must exist. Empty-value acceptance is unverified. | Open risk 1 |
| Image side effect | The `probe.sh` comment edit republishes the gh-runner image (D3). | Note |
| Reboot | `/etc` and zram may be lost; re-run by hand (decision 1). Look at `/etc` once (quickstart 9). | Accepted |
| CI time | `repo.sh` gains about 40 fixtures, each a parse of the workflow text. Watch the 10-minute baseline. | Watch |

### Security assessment

| Item | Finding | Result |
|------|---------|--------|
| Secrets in argv | Header on stdin; `--env-file` for Docker; `--auth-key=file:` when supported (D5). The argv fallback is visible to root only. | Pass, one unverified |
| Secrets in logs | fd 3 carries status lines only; `redact()` on captured output; no `set -x`; `dilu-env` masks. | Pass after quickstart 8 |
| Per-script allowlist | VM-side `allowed=` equals the workflow key list (`vmrun-keys` c). | Pass |
| Injection | Header names fixed by the workflow; values exported or written to an env file only; URLs passed with `--url`; hostnames and URLs validated; TOML-breaking characters refused. | Pass |
| Branch limit | `gcp-vm` limited to `main`; the `if:` guard is unchanged. | Owner check |
| Privilege | Two more root scripts reachable by write access (R9). The Docker socket key is not forwardable. | Accepted |
| Container env visibility | `docker inspect` shows env to root, as today (R7). The config-hash label is a hash of the secrets; only root can read it. | Accepted |
| Supply chain | Tailscale tarball over TLS with no signature check, as the reference. `sudtanj/feiyi:latest` by tag, as the spec says. | Note, unverified |

## Rollout and rollback

**Rollout**: owner steps 1 to 3 first (environment, Bitwarden keys, volume copy). One pull request, `test` green, merge. `vm-setup` runs in `gcp-vm` and recreates the runner at 160m. Then dispatch `tailscale`, then `feiyi`, then all three (quickstart).

**Rollback**: revert the pull request. A feiyi container with the new caps keeps running. The reverted `runner.sh` (rev 5, label 6) recreates the runner at 256m on the next push run. The reverted workflows need the `vm` environment, so delete it only after the first green weeks (owner step 5). To stop without a revert, disable the workflow in the Actions tab.

## Open risks

1. **Empty Bitwarden values**: unverified. If refused, switch to one `dilu-env` step per script (the tests change with it).
2. **`--auth-key=file:` support** depends on the installed Tailscale version (D5).
3. **The migration port (R6)** is read, not run. Mitigation: function-by-function review against the reference, the owner's volume copy, a live run on a copy.
4. **CI time** of `repo.sh` grows with the fixtures.
5. **Reboot (R2)** and **last run wins (R1)** as in the spec.
6. **`probe.sh` edit republishes the gh-runner image** (D3). To avoid it, exclude `docker-images/` from `vmrun-oldname` and leave the comment; AC-001 then has a stated exception.
7. **IAP idle behaviour during a long silent pull** is unverified; the 60 s `pull waiting` line is the guard.
