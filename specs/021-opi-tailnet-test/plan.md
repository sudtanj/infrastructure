# Implementation Plan: Health test of the Orange Pi over the tailnet

**Branch**: `021-opi-tailnet-test` | **Date**: 2026-12-30 | **Spec**: [spec.md](./spec.md)

Nothing here was built or run.

## Summary

A `workflow_dispatch` workflow, `opi-health`, joins the tailnet from `dilu-runner`, sends `scripts/opi/health.sh` to the Orange Pi with `dilu-ssh`, and prints only the lines that match six field patterns. `tests/repo.sh` gains a guard for every job that can reach the tailnet, and the constitution moves to 2.0.0 to allow the environment secret `TAILNET_BWS_ACCESS_TOKEN`. The image digest pin comes last, after dilu publishes an image with the tailnet join and `dilu-ssh`.

## Technical Context

**Execution Environment**: `dilu-runner` by digest, `--user 0 --cap-add=NET_ADMIN --device=/dev/net/tun` for this job only. No coreutils in the image.

**Language/Version**: bash builtins in the job and tests. `health.sh` runs on the device and uses its `uname`, `df`, `timeout`, `docker` and `tailscale`.

**Secrets**: `TAILSCALE_OAUTH_CLIENT_SECRET OPI_TAILSCALE_IP OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_PORT? OPI_SSH_HOST_KEY?`, plus the `DILU_LOKI_*` keys that `dilu-env` reads itself.

**Primary Dependencies**: `dilu-ssh` and the `DILU_TAILNET` join (dilu branches `dilu-ssh` and `tailscale-plan`). Neither is released.

**Storage**: none.

**Testing**: `tests/opi-health.sh` (new) and `tests/repo.sh`, run by `ci.yml`.

**Target Platform**: GitHub Actions; the device is Linux with bash.

**Constraints**: job limit 5 minutes, device script limit 60 s, one login attempt.

## Constitution Check

| Gate | Result |
|------|--------|
| I. Runs in dilu-runner by digest | Pass after step 5. Until then the new workflow holds a placeholder and CI is red on purpose |
| II. Only `BWS_ACCESS_TOKEN` on CI | Violated, amended to 2.0.0 in step 1 (see Complexity Tracking) |
| III. Nothing private in public logs | Pass: `dilu-env` masks, and the job prints only pattern-matched fields and fixed messages |
| IV. Simplicity | Rows in Complexity Tracking |
| V. Every acceptance criterion has a test | Pass: AC table below. AC-001, 004, 012 are live |
| VI. Public repository | Pass: key names only. Tests use values from `100.64.0.0/10` and build emails and private addresses at run time |
| VII. Lean, fast runs | Manual runs only. `ci.yml` gains one test file and one one-second step |

## Decisions

| Decision | Chosen | Rejected, and why |
|---|---|---|
| Job logic | Inline `run:` block of the workflow, as `gcp-vm-run` does. The test extracts that block and runs it with a stubbed `dilu-ssh` | A second script such as `scripts/opi/run.sh`: rule 6 and the spec allow one script, and an extra file adds nothing the extraction does not |
| Field patterns | Written twice, in `health.sh` and the workflow. One test feeds the script's output through the job block, so drift fails CI | A shared file: it would have to be sent to the device or parsed by the job |
| Host key | Map `OPI_SSH_HOST_KEY?` to `DILU_SSH_HOST_KEY` when non-empty. Worth it: two lines, and the owner can pin later by adding one Bitwarden key. A pin closes dilu's open risk that an unpinned password reaches whoever answers at a wrong address | No mapping: pinning would then need a pull request |
| Guard | A function `tailnet_rules` called from `scan_workflow`, using the job text it already collects | A separate parser like `check_vm_run`: duplicates the YAML handling and its fail-closed rules |
| TUN options | Required on every joined job, with exactly one joined step | Spec rule 7 only binds jobs that already have the options. The lead's brief requires them. Step 4 amends FR-016 |
| Placeholder | `opi-health.yml` carries `sha256:PENDING_DILU_DIGEST` until step 5. `tests/repo.sh` rejects it, so the pull request cannot merge early | The current digest: it ignores `DILU_TAILNET`, exports the OAuth secret to the command and would merge green |
| Device script limit | `timeout -k 5 60 bash -s`, plus `timeout 10` on each `docker` and `tailscale` call | Outer limit only: one hung Docker daemon would lose every field |

Spec markers resolved by the owner: no push trigger (FR-001), no required pin (FR-007), no thresholds (FR-009).

## Project Structure

| File | Change | Step |
|---|---|---|
| `.specify/memory/constitution.md` | 2.0.0: Principles I and II | 1 |
| `.specify/templates/plan-template.md` | Gate II row and the Secrets hint | 1 |
| `tests/repo.sh` | Allow the second secret name, add `tailnet_rules`, fixtures, move the constitution version check | 1 |
| `scripts/opi/health.sh` | New, mode 644 | 2 |
| `tests/opi-health.sh` | New. Script cases in step 2, job and workflow cases in step 3 | 2, 3 |
| `.github/workflows/opi-health.yml` | New | 3 |
| `README.md`, `CLAUDE.md`, `spec.md` | Docs and the spec amendments | 4 |
| `.github/workflows/{ci,gcp-vm-run,docker-images,opi-health}.yml`, `README.md` | Digest | 5 |

No `research.md`, `data-model.md`, `contracts/` or `quickstart.md`: there is no stored data, the contracts are below and the README holds the live steps.

## Contracts

### Field lines

`opi-health: <field> <value>`, value at most 80 characters, or `unavailable`.

| Field | Pattern for the value | Required | Source on the device |
|---|---|---|---|
| `kernel` | `^Linux [0-9]+\.[0-9]+\.[0-9]+([+-][A-Za-z0-9._+-]*)? (aarch64\|armv[0-9]+l\|x86_64)$` | yes | `uname -s -r -m` (never `-a` or `-n`) |
| `uptime` | `^[0-9]{1,10}$` | yes | `/proc/uptime`, integer part |
| `disk` | `^used [0-9]{1,3}% free [0-9]{1,9} MiB$` | yes | `df -P -k /`, second line, columns 4 and 5 |
| `memory` | `^total [0-9]{1,9} MiB available [0-9]{1,9} MiB$` | yes | `MemTotal`, `MemAvailable` in `/proc/meminfo`, kB / 1024 |
| `containers` | `^running [0-9]{1,5} total [0-9]{1,5}$` | no | `docker ps -q`, `docker ps -aq` |
| `tailscale` | `^state (NoState\|NeedsLogin\|NeedsMachineAuth\|Stopped\|Starting\|Running\|InUseOtherUser) online (yes\|no)$` | no | `tailscale status --json --peers=false`, host then container `tailscale` |

The `\|` above is Markdown escaping; the code uses `|`. `containers` uses `docker ps` because `docker info` can exit 0 with zero counts when the daemon refuses the user.

### `dilu-ssh`

```
DILU_SSH_PASSWORD=... [DILU_SSH_HOST_KEY=...] dilu-ssh --host IP --port P --user U --command CMD < script
exit: 0-199 remote status; 200 usage, 201 auth, 202 hostkey, 203 tunnel, 204 ssh, 205 status, 206 lost, 207 internal
```

A remote 124 means the 60 s limit hit. Source: dilu `docs/plans/dilu-ssh/plan.md`.

## Steps

Order: 1 and 2 in parallel (different files), then 3, then 4, then 5. Step 5 is blocked until dilu publishes.

Constraints for every step: the repository is public, so no real address, name, account, identifier or secret in any file or commit. The planning VM is low on memory: run only `bash -n` and `bash tests/public.sh` there. CI on a draft pull request is the test run. Match the style of the neighbouring files. Load `feiyi-anti-slop-code` before code and `feiyi-anti-slop-writing` before prose.

### Step 1: constitution and consumer guard

**Goal**: no joined job can merge unguarded. **Files**: `.specify/memory/constitution.md`, `.specify/templates/plan-template.md`, `tests/repo.sh`. **Lands before or with the first joined job.** Read `specs/021-opi-tailnet-test/spec.md` FR-013 to FR-017 and `tests/repo.sh` lines 1-53, 562-1006 and 1092-1197 first. `tests/repo.sh` is over 3,500 lines; do not read it whole.

Constitution (MAJOR, 1.5.0 to 2.0.0, amended date updated):
- Principle II becomes "CI Secrets": CI holds `BWS_ACCESS_TOKEN`, plus `TAILNET_BWS_ACCESS_TOKEN` as a secret of the `tailnet` environment only, for a separate read-only machine account. Reason: any pull request from the same repository can use a repository secret, and an environment limited to `main` cannot be used that way. Keep the other bullets.
- Principle I gains: the joined-job rules of FR-016 and the TUN options; the `tailnet` environment deploys from `main` only; a joined step keeps Loki shipping on; workflow text holds no tailnet name or address; a self-hosted runner's repository never gets the token; the installer word list is a reminder and review stops other installers (FR-017). Add `dilu-ssh` to the list of tools in the image.

`plan-template.md`: the gate row reads "II. Only the CI secrets Principle II names". Update the `Secrets` hint only if it names the single secret.

`tests/repo.sh`:
1. Line 620: allow `TAILNET_BWS_ACCESS_TOKEN` as a name (placement is checked by the guard). Every other name still fails with `[secrets]`. Also fail `[secrets]` on `secrets[` and `toJSON(secrets`; no workflow uses either today.
2. In `scan_workflow`, outside `jobs:` (`top_key != jobs` or indent 0), a line naming `DILU_TAILNET` or `TAILNET_BWS_ACCESS_TOKEN` fails `[tailnet-token]`.
3. In the per-job loop, a job with a job-level `environment:` whose value is not a plain name (block form, flow map, `${{`) fails `[tailnet-env]`.
4. Add `tailnet_rules`, called for every job. A job is joined when its text contains `DILU_TAILNET` or `TAILNET_BWS_ACCESS_TOKEN`, or its environment (quotes stripped) is `tailnet`. Job text is `f_stext[$j:0..n]`; index 0 is the job keys before `steps:`, and keys written after the steps land in the last step, which fails closed. A dilu-env step has `shell: dilu-env ` as a key of the step itself (dash indent + 2, or on the dash line). A joined step is a dilu-env step naming `DILU_TAILNET`.

| Tag | A joined job fails unless |
|---|---|
| `tailnet-if` | `if:` is exactly `github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)` and the workflow has no `pull_request` trigger |
| `tailnet-env` | `environment: tailnet` |
| `tailnet-runner` | `runs-on:` is one line naming `ubuntu-latest` or `ubuntu-NN.NN` |
| `tailnet-keys` | every dilu-env step has a one-line, non-empty `DILU_KEYS` |
| `tailnet-cleanup` | the step directly after each joined step equals the cleanup step of the dilu README (compare after removing the step's indent; comments and blank lines are already skipped) |
| `tailnet-steps` | each step is the SHA-pinned checkout (first only), a dilu-env step or that cleanup step, and no dilu-env step text holds `npm`, `npx`, `yarn`, `pnpm`, `pip`, `pip3` or `apt` as a word (`apt-get` counts) |
| `tailnet-tun` | the job has `options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun` and exactly one joined step |
| `tailnet-token` | every line naming `TAILNET_BWS_ACCESS_TOKEN` is exactly `BWS_ACCESS_TOKEN: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}` inside a joined step; each joined step has that line and `DILU_TAILNET: "1"`; `DILU_TAILNET` appears nowhere else in the job |

The cleanup text, verbatim from the dilu README:

```yaml
- if: always()
  shell: bash --noprofile --norc {0}
  run: |
    n=0
    for f in /proc/[0-9]*/cmdline; do
      mapfile -d '' a 2>/dev/null <"$f" || continue
      if [[ " ${a[*]} " == *"/dilu-env --dilu-run "* ]]; then p=${f%/cmdline}; kill -TERM "${p#/proc/}" && n=1; fi
    done
    if ((n)); then read -r -t 15 <> <(:) || true; fi
```

`joined()` already exists in `repo.sh`; use another name for helpers.

5. Fixtures, in the style of `base` and `mutate`: one good joined workflow that must pass; one mutation per tag above; plus `pull_request` added (block and inline `on:` forms), `runs-on: self-hosted`, missing `environment:`, block-form environment, empty and missing `DILU_KEYS`, cleanup removed, cleanup edited, a step between the two, a `run:` step added, `npm ci` and `apt-get` in the joined step, TUN options removed and two joined steps, the token in a non-joined job, at workflow level and under another env name, a third secret name, `secrets['X']`.
6. Change `**Version**: 1.5.0` in the constitution check (line 1067) to `**Version**: 2.0.0`, add `TAILNET_BWS_ACCESS_TOKEN` to that list, and fix the header comment and the final `ok repo:` message that say only `BWS_ACCESS_TOKEN` is used.

**Acceptance**: AC-013 (each rule fails its fixture and names its tag), AC-014, AC-002 (static `if:`). The existing workflows and fixtures pass unchanged.

### Step 2: health script and its tests

**Goal**: a read-only script that prints the six field lines. **Files**: `scripts/opi/health.sh`, `tests/opi-health.sh`. Read `scripts/gcp-vm/tailscale.sh` (header and `main`) and `tests/gcp-vm-init.sh` (stub technique) first. Field table above is the contract.

`health.sh`:
- Only comments, `main()` and `main </dev/null` at the top level, so a truncated copy is a syntax error and no child can read the script from stdin.
- `set -uo pipefail` (no `-e`), `LC_ALL=C`. Every value goes through one `emit NAME VALUE PATTERN` that prints `unavailable` when the value is empty, over 80 characters or does not match. Emit in table order. Exit 0 even with `unavailable` fields.
- `docker` and `tailscale` calls run under `timeout 10`, stderr to `/dev/null`. Containers is `unavailable` when either `docker ps` fails.
- Tailscale: try `tailscale status --json --peers=false`, then `docker exec tailscale tailscale status --json --peers=false`; stop at the first answer whose `BackendState` is `Running`, else keep the first parsed one. `online` comes from `"Online": true|false`.
- No `sudo`, no file write, no redirection to a file other than `/dev/null`.

`tests/opi-health.sh`: run a copy of the script with `/proc/` rewritten to flat scratch files, `PATH` empty, and device commands as functions from a `BASH_ENV` stub file. Each stub logs its arguments; `command_not_found_handle` logs any other command. `dilu-runner` has no `mkdir`, `rm`, `cat` or `grep`.

Cases: all six present; per field, command failing, command missing and unexpected output give `unavailable`; kernel values of 80 and 81 characters; Docker denied; Tailscale on the host, only in the container, host stopped with container running, neither; the call log holds only `uname -s -r -m`, `df -P -k /`, `timeout`, `docker ps`, `docker exec tailscale tailscale status`, `tailscale status`; static: no `sudo`, no `>` to a path except `/dev/null`.

**Acceptance**: AC-008, AC-011, FR-012 kernel rule.

### Step 3: workflow and job tests

**Goal**: the dispatchable check. **Files**: `.github/workflows/opi-health.yml`, `tests/opi-health.sh`. Needs steps 1 and 2.

Workflow: `name: opi-health`; `on: workflow_dispatch:` only; top-level `permissions: contents: read`; one job `opi-health` with the FR-002 `if:`, `runs-on: ubuntu-24.04`, `environment: tailnet`, job `permissions: contents: read`, `timeout-minutes: 5`, `concurrency: {group: opi-health, cancel-in-progress: false}` written as a block, `container.image: docker.io/sudtanj/dilu-runner@sha256:PENDING_DILU_DIGEST`, `options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun`. Steps: the checkout line copied from `ci.yml` with `persist-credentials: false`; the joined step; the cleanup step from step 1, unchanged. The joined step has `shell: dilu-env bash --noprofile --norc -euo pipefail {0}`, the `env:` of FR-003 with `OPI_SSH_HOST_KEY?` appended to `DILU_KEYS`, and:

```bash
fail() { echo "opi-health: $1"; exit 1; }
LC_ALL=C
o='(0|[1-9][0-9]{0,2})'
[[ $OPI_TAILSCALE_IP =~ ^100\.$o\.$o\.$o$ ]] &&
  ((BASH_REMATCH[1] >= 64 && BASH_REMATCH[1] <= 127 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255)) ||
  fail "OPI_TAILSCALE_IP is not a tailnet IPv4 address"
[[ $OPI_SSH_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "OPI_SSH_USER is not a plain user name"
port=${OPI_SSH_PORT:-22}
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || fail "OPI_SSH_PORT is not a port number"
[[ -z ${OPI_SSH_HOST_KEY:-} ]] || export DILU_SSH_HOST_KEY=$OPI_SSH_HOST_KEY
rc=0
out=$(DILU_SSH_PASSWORD=$OPI_SSH_PASSWORD dilu-ssh --host "$OPI_TAILSCALE_IP" --port "$port" --user "$OPI_SSH_USER" \
  --command 'timeout -k 5 60 bash -s' < scripts/opi/health.sh 2>/dev/null) || rc=$?
```

Then filter `$out`: an associative array of the six patterns; keep a line only if it matches `^opi-health: ([a-z]+) (.*)$`, the name is in the array, not seen yet, and the value is at most 80 characters and is `unavailable` or matches. Print the kept lines in table order as `opi-health: <field> <value>`. For a missing field print `opi-health: missing <field>`; for a required `unavailable` print `opi-health: required <field> unavailable`; for `rc != 0` print `opi-health: dilu-ssh exited <rc>`. Any of the three exits 1. Print nothing else: no `$out`, no stderr, no value of a key.

Tests, appended to `tests/opi-health.sh`: extract the first `run: |` block from the workflow file, dedent it, run it with `bash --noprofile --norc -euo pipefail` from the repository root with a stubbed `dilu-ssh` that logs each call, its arguments, whether `DILU_SSH_PASSWORD` and `DILU_SSH_HOST_KEY` are set, and its stdin. Use marker values for password, user and port.

Cases: success, with stdin equal to `health.sh`; `health.sh` output under the step 2 stubs passes the block unchanged; `dilu-ssh` exit 201, 203 and 124 with all six lines still fail, one call each, and no password or user in the output; address edges `100.63.255.255` fail, `100.64.0.0` pass, `100.127.255.255` pass, `100.128.0.0` fail, leading zero, 256, a name, empty and a trailing newline fail; users with uppercase, space, leading `-`, 33 characters; ports 0, 1, 65535, 65536, `022`, text; port absent and empty give `--port 22`; no validation failure calls `dilu-ssh`; host key absent leaves the variable unset, present sets it; a banner, host name, address, email, duplicate field, unknown field, over-long value and stderr sentinel never appear (build the email and LAN sentinels from fragments so `tests/public.sh` passes); each field missing in turn fails and names it; each required field `unavailable` fails; `containers` and `tailscale` `unavailable` pass.

Static: `on:` holds only `workflow_dispatch`; the job has `timeout-minutes: 5`, the concurrency block and three steps; `DILU_KEYS` is exact; no `set -x`.

**Acceptance**: AC-002, 003 (the login is inside the joined step), 005, 006, 007, 009, 010, 016. On CI, `tests/opi-health.sh` passes and `tests/repo.sh` reports exactly one failure, the placeholder `[pin]` for `opi-health.yml`. `ci.yml` stops at that file, so `runner-api`, `scope-job`, `vm-runner` and `vm-setup` tests run only after step 5.

### Step 4: docs and spec amendments

**Files**: `README.md`, `CLAUDE.md`, `specs/021-opi-tailnet-test/spec.md`.

README: a section for `opi-health` with what it reports, how to run it, where to read the output (Loki, by the run id the console prints), the owner setup from the spec, the optional `OPI_SSH_HOST_KEY` (type and base64 only; `ssh-keyscan -t ed25519 <host>` from a trusted machine, host field removed), a short exit code list (1 check failed; `dilu-ssh` 124, 201, 202, 203, 204, 206), revocation and rollback copied from the dilu README, and the spec's risks. Fix "CI holds one secret", the layout section and any statement that `tests/repo.sh` allows only one secret. `CLAUDE.md`: the image tool list and the secrets line.

Spec: replace the three `NEEDS CLARIFICATION` markers with the owner decisions; FR-003 gains `OPI_SSH_HOST_KEY?`; FR-007 describes the optional pin; FR-016 rule 7 reads "a joined job has the TUN options and exactly one joined step".

**Acceptance**: AC-015 (`tests/public.sh`), FR-018.

### Step 5: pin the released image (last, blocked)

**Waits for**: dilu pull request 8 (tailnet join) and `dilu-ssh` merged and published, and dilu's live tailnet checks passed. Take the digest from dilu's release run on `main`. Do not use a tag or a local build, and do not invent one.

In one commit, put the new digest (`<NEW_DILU_DIGEST>`) at every pin: `ci.yml` (two), `gcp-vm-run.yml`, `docker-images.yml` (`DILU_RUNNER`), `README.md`, and in place of `PENDING_DILU_DIGEST` in `opi-health.yml`. Add to the `ci.yml` test job, after the `dilu-gcp-ssh` check, the same check for `dilu-ssh` (no arguments, expect 200). Before marking the pull request ready, confirm against the published dilu README that the cleanup text, `TAILSCALE_OAUTH_CLIENT_SECRET`, the flags and the exit codes are unchanged.

**Acceptance**: AC-015, FR-004. CI green, including the four tests that were skipped. `git grep PENDING_DILU` outside `specs/` and `tests/` returns nothing.

## Test plan (qa)

1. CI on the draft pull request after step 3: one expected failure, as above.
2. CI after step 5: all green.
3. Review: apply one broken variant per tag to a copy of `opi-health.yml` and read the failure names.
4. Live, after merge and owner setup: AC-001 (six fields, under 3 minutes), AC-002 (dispatch from a branch starts no step), AC-004 (Pi off: red within 5 minutes), AC-005 (wrong password, then restore), AC-012 (cancel during login, no `tag:ci` device left).
5. Read console and Loki output of the first runs for any value FR-012 bans (SC-003). Compare containers, services and packages on the Pi before and after (SC-005).

| AC | Test |
|---|---|
| 001, 004, 012 | Live |
| 002 | `repo.sh` `tailnet-if`; live |
| 003 | Dilu's AC 7; `opi-health.sh` static |
| 005, 006, 007, 009, 010, 016 | `opi-health.sh` job cases |
| 008, 011 | `opi-health.sh` script cases |
| 013, 014 | `repo.sh` fixtures |
| 015 | CI |

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Image | Old or wrong digest | placeholder pin; `dilu-ssh` check | cannot merge | `repo.sh`, `ci.yml` |
| Join | Bad secret, tag or scope | `dilu-env` | exit 69, script not run | dilu |
| Validate | Bad address, user, port | job block | red, key named, no connection | job cases |
| Login | Pi off, ACL, wrong port | `dilu-ssh` 203 | red, one attempt | job case; live |
| Login | Wrong password or pin | 201, 202 | red, one attempt | job case; live |
| Script | A command hangs | `timeout 10`, then 60 s | field `unavailable`, or 124 | script and job cases |
| Script | Connection drops | 206 | red, missing fields named | job case |
| Filter | Unexpected device text | pattern | dropped | job cases |
| Cancel | Run cancelled | cleanup step | joined process ended | `tailnet-cleanup`; live |
| Guard | Later unsafe edit | `repo.sh` | cannot merge | fixtures |

## Pre-mortem

| Likely cause of breakage | Prevention |
|---|---|
| No ACL grant for `tag:ci` to the Pi's SSH port, or `tag:ci` missing from the OAuth client | README owner setup, done before merge |
| The new image breaks `vm-setup` or `gcp-vm-run` through the shared digest | CI checks on the pull request; watch the first `main` run; re-pin the previous digest |
| The released `dilu-ssh` or join differs from the plan used here | Step 5 compares against the published README; `ci.yml` checks the binary exists |
| Real `uname`, `df`, `docker` or `tailscale` output differs from the stubs, so a field reads `unavailable` | Live run; optional fields do not fail; patterns are in one table |
| `environment: tailnet` created by GitHub with no branch limit | Owner creates it first and checks the policy list |

## Invariants for property tests

1. For any device output, every line the job prints is a fixed message or a field line that matches the table.
2. For any input values, no printed line contains the password, user, port or address.
3. `dilu-ssh` is called at most once per run, and never when a key fails validation.
4. The run is green exactly when the status is 0, all six lines arrived and the four required ones are not `unavailable`.
5. No address outside `100.64.0.0/10` reaches `dilu-ssh`.
6. For any device command behaviour, `health.sh` prints six lines, each matching or `unavailable`, and exits 0.
7. Removing or altering any one guarded line of the joined fixture makes `repo.sh` fail.

## Edge cases (feiyi-edge-cases)

| Group | Answer |
|---|---|
| Inputs | Applies: empty, missing and malformed keys (job cases), 80/81 characters, duplicate and unknown lines. NUL in output is dropped by command substitution. No workflow inputs |
| State | Applies: a rerun is safe; nothing is written on the device or runner. A dropped run leaves at most a script bounded by 60 s. No migration |
| Time and concurrency | Applies: join 60 s, connect 10 s, handshake 15 s, command 10 s, script 60 s, job 5 min; one concurrency group. Clocks and time zones: N/A |
| Resources | Applies: a full disk is reported, the script writes nothing; output is captured in memory and comes from our script over an exec channel with no banner. A hostile device could exhaust the runner, which ends red |
| Permissions and trust | Applies: environment secret, `main` only, guard, password from env only, device output untrusted and filtered |
| UI | N/A: no run form |

## Devops assessment

The lead handed over none. Written by the engineering manager, not by a devops review.

- Rollout: owner setup (spec, plus dilu's), steps 1 to 4 on a draft pull request, step 5, merge, one dispatch.
- The merge also changes the image of `vm-setup`, `gcp-vm-run` and the weekly Tailscale update, and `DILU_RUNNER` in `docker-images.yml`, whose path filter starts an image build and publish. Watch those runs.
- Rollback: follow the dilu order (disable `opi-health` or remove the secret from its `DILU_KEYS`, revoke the CI account's read access, then pin the previous digest everywhere). Do not delete the OAuth secret; the VM uses it. Reverting the pull request does the code part.
- No new infrastructure, cache or schedule.

## Security assessment

The lead handed over none. Written by the engineering manager, not by a security review.

- The control is the `main`-only `tailnet` environment. `tests/repo.sh` catches mistakes, not a branch that edits both.
- The OAuth client can create devices with every tag it holds, including the VM's.
- The job is root in its container. One job, no installs, one SHA-pinned action.
- Without a pin, host identity rests on the tailnet. In TUN mode `dilu-ssh` also requires a tailnet local address before it sends anything. Set `OPI_SSH_HOST_KEY` to close the rest.
- The password gives whatever the account can do. Use an account without `sudo`; Docker group membership equals root.
- Required changes folded in: token and `DILU_TAILNET` banned outside joined steps, `secrets[` and `toJSON(secrets` rejected, placeholder as a merge gate.

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| Second CI secret (Principle II) | The tailnet account must be unreachable from pull requests | A repository secret is usable by any same-repository pull request |
| Job runs as root with `NET_ADMIN` | TUN mode, per the spec | Proxy mode: the owner chose TUN |
| Guard of eight rules in `repo.sh` | The joined job holds a key that can create tailnet devices | Review alone lets one edit expose it |
| Optional host key mapping | Lets the owner pin without a code change | Leaving it out saves two lines and removes the only defence beyond tailnet identity |

## Open risks

- Neither the join nor `dilu-ssh` is released. A change there changes step 5 and possibly the guard text.
- `OPI_SSH_HOST_KEY?` depends on the optional-key syntax and on the key names in the released image.
- `tailscale status` inside a `tailscale` container may not find its socket; the field then reads `unavailable`. Not checked on the device.
- With Loki keys set, the fields reach Loki and not the console. SC-001 is read in Loki.
- The four `tests/` files after `repo.sh` do not run on the draft until step 5.
