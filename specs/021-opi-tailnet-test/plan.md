# Implementation Plan: Health test of the Orange Pi over the tailnet

**Branch**: `021-opi-tailnet-test` | **Date**: 2026-12-30 | **Spec**: [spec.md](./spec.md)

Nothing here was built or run.

**Amendment 2026-12-31**: the job uses the repository secret `BWS_ACCESS_TOKEN`, names no environment and needs no approval. Any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31.

**Amendment 2026-12-31 (host key)**: `OPI_SSH_HOST_KEY` is optional. Without it the tailnet's WireGuard peer identity authenticates the Pi, and the job accepts only a Tailscale address (spec FR-006). Owner decision 2026-12-31.

## Summary

A `workflow_dispatch` workflow, `opi-health`, joins the tailnet from `dilu-runner`, sends `scripts/opi/health.sh` to the Orange Pi with `dilu-ssh` (host key pinned when stored), and prints only the lines that match six field patterns. It ships in three pull requests, each green on its own:

| PR | Content | Waits for |
|---|---|---|
| A | Constitution 2.0.0, the guard and its fixtures, `health.sh` and its tests | nothing |
| B | The `dilu-runner` digest bump and a `dilu-ssh` presence check | dilu publishes the join and `dilu-ssh` |
| C | `opi-health.yml`, its golden copy, job tests and the README section | A and B merged, owner setup done |

`scripts/opi/health.sh` is pinned by `tests/golden/health.sh` through `check_golden_script`. A PR C change to `health.sh`, like any later one, updates the golden copy in the same PR.

## Technical Context

**Execution Environment**: `dilu-runner` by digest. The new job runs with `--user 0 --cap-add=NET_ADMIN --device=/dev/net/tun`. No coreutils in the image.

**Language/Version**: bash builtins in the job and tests. `health.sh` runs on the device and uses its `uname`, `df`, `timeout`, `docker` and `tailscale`.

**Secrets**: `TAILSCALE_OAUTH_CLIENT_SECRET OPI_TAILSCALE_IP OPI_TS_IP? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?`, plus the `DILU_LOKI_*` keys that `dilu-env` reads itself.

**Primary Dependencies**: `dilu-ssh` (dilu `docs/plans/dilu-ssh/plan.md`, commit `41b6eac`) and the `DILU_TAILNET` join (dilu pull request 8). Neither is released.

**Storage**: none. **Testing**: `tests/opi-health.sh` (new) and `tests/repo.sh`, run by `ci.yml`.

**Target Platform**: GitHub Actions; the device is Linux with bash.

**Constraints**: job limit 5 minutes, device script limit 60 s, `dilu-ssh` connect 10 s per attempt and 30 s in total, handshake 15 s, one login attempt. Worst case inside the job: join 60 s, connect 30 s, handshake 15 s, session setup 15 s, script 65 s, about 3 minutes, which leaves about 2 minutes of the 5 for the image pull, checkout, secret load, Loki flush, logout and cleanup. 5 minutes stays.

## Constitution Check

| Gate | Result |
|------|--------|
| I. Runs in dilu-runner by digest | Pass in all three PRs |
| II. Only `BWS_ACCESS_TOKEN` on CI | Violated, amended to 2.0.0 in PR A; that row was removed on 2026-12-31 when the second token was dropped |
| III. Nothing private in public logs | Pass: `dilu-env` masks, and the job prints only pattern-matched fields and fixed messages |
| IV. Simplicity | Rows in Complexity Tracking |
| V. Every acceptance criterion has a test | Pass: AC table below. AC-001, 002, 004, 012 need a live run |
| VI. Public repository | Pass: key names only. Tests build private addresses and emails at run time |
| VII. Lean, fast runs | Manual runs only. `ci.yml` gains one test file and one short step |

## Decisions

| Decision | Chosen | Rejected, and why |
|---|---|---|
| Guard | Name allow-list plus golden copies: only `opi-health.yml` may literally name the tailnet switch. It must equal `tests/golden/opi-health.yml` apart from the checkout ref, and `health.sh` must equal `tests/golden/health.sh` | Per-rule YAML checks: a line parser cannot cover every YAML form, and each gap is a bypass |
| Job logic | Inline `run:` block. Tests extract it from the golden file and run it with a stubbed `dilu-ssh` | A second script such as `scripts/opi/run.sh`: the spec allows one script, and the block would still need guarding |
| Tests read the golden file | So that a rollback can delete the workflow and stay green | Reading the workflow |
| Field patterns | Written twice, in `health.sh` and the job block; one test feeds the script's output through the block | A shared file that would have to be sent or parsed |
| Host key | Optional: `OPI_SSH_HOST_KEY` mapped to `DILU_SSH_HOST_KEY`; without it, only a Tailscale address reached in TUN mode (owner decision 2026-12-31) | Required pin: Bitwarden holds none. No pin for any address: a non-tailnet address has no WireGuard peer identity |
| Password input | Assignment prefix on the `dilu-ssh` call; `dilu-env` does not load `DILU_*` names from Bitwarden | A `--password-env` flag: rejected by dilu |
| First dispatch | A boolean input `probe` runs `true` on the Pi instead of the script, so the owner can see whether the console shows the fields' route (Loki only) before any field exists | A written manual check alone: the first dispatch would already print the fields if the Loki keys were unreadable |
| Checkout bumps | `[golden]` ignores the SHA and version comment on the one `actions/checkout` line; `sha-pin` still requires a 40-character SHA | Byte for byte on that line: every Dependabot bump would be red |
| Device script limit | `timeout -k 5 60 bash -s`, plus `timeout 10` on each `docker` and `tailscale` call | Outer limit only: one hung Docker daemon would lose every field |

## Project Structure

| File | Change | PR |
|---|---|---|
| `.specify/memory/constitution.md` | 2.0.0: Principles I and II | A |
| `.specify/templates/plan-template.md` | Gate II row | A |
| `tests/repo.sh` | Guard, fixtures, constitution version check | A |
| `scripts/opi/health.sh` | New, mode 644 | A |
| `tests/golden/health.sh` | New: the pinned copy of `health.sh`; changes with it | A |
| `tests/fixtures/opi-escape/`, `tests/fixtures/opi-symlink/` | New: guard fixtures | A |
| `tests/opi-health.sh` | New: script cases in A, job cases in C | A, C |
| `CLAUDE.md`, `README.md` | Secrets rule and `scripts/opi/` | A |
| `.github/workflows/{ci,gcp-vm-run,docker-images}.yml`, `README.md` | Digest; `dilu-ssh` check in `ci.yml` | B |
| `.github/workflows/opi-health.yml`, `tests/golden/opi-health.yml` | New, identical | C |
| `README.md`, constitution tool list | `opi-health` section, `dilu-ssh` in the image tools | C |

No `research.md`, `data-model.md`, `contracts/` or `quickstart.md`: there is no stored data, the contracts are below and the README holds the live steps.

## Contracts

### Field lines

`opi-health: <field> <value>`, value at most 80 characters, or `unavailable`. For `containers` and `tailscale`, `unavailable` means unknown, not healthy.

| Field | Pattern for the value | Required | Source on the device |
|---|---|---|---|
| `kernel` | `^Linux [0-9]+\.[0-9]+\.[0-9]+([-+][a-z0-9]{1,16}){0,3}\+? (aarch64\|armv[0-9]+l\|x86_64)$` | yes | `uname -s -r -m` (never `-a` or `-n`) |
| `uptime` | `^[0-9]{1,10}$` | yes | `/proc/uptime`, integer part |
| `disk` | `^used [0-9]{1,3}% free [0-9]{1,9} MiB$` | yes | `df -P -k /`, second line, columns 4 and 5 |
| `memory` | `^total [0-9]{1,9} MiB available [0-9]{1,9} MiB$` | yes | `MemTotal`, `MemAvailable` in `/proc/meminfo`, kB / 1024 |
| `containers` | `^running [0-9]{1,5} total [0-9]{1,5}$` | no | `docker ps -q`, `docker ps -aq` |
| `tailscale` | `^state (NoState\|NeedsLogin\|NeedsMachineAuth\|Stopped\|Starting\|Running\|InUseOtherUser) online (yes\|no)$` | no | `tailscale status --json --peers=false`, host then container `tailscale` |

The `\|` above is Markdown escaping; the code uses `|`. `containers` uses `docker ps` because `docker info` can exit 0 with zero counts when the daemon refuses the user.

### `dilu-ssh`

```
DILU_SSH_PASSWORD=... DILU_SSH_HOST_KEY=... dilu-ssh --host IP [--port P] --user U --command CMD < script
```

The password is required. The pin is one `authorized_keys` line, and `dilu-ssh` accepts an empty or unset one only for a Tailscale address reached through the tailnet. Exit: 0 to 199 is the remote status; 200 usage (also a missing pin for another address), 201 auth, 202 hostkey, 203 tunnel, 204 ssh, 205 status (also a remote 200 to 255), 206 lost, 207 internal. Each connect attempt has 10 s and is retried 2 s apart for up to 30 s. A run is a result only on exit 0 to 63 with no `dilu-ssh: error[` or `dilu-ssh: interrupted` line. The job is green only on exit 0, which is stricter. `health.sh` exits 0; the wrapping `timeout` gives 124 or 137, which count as failures. The step needs `--user 0 --cap-add=NET_ADMIN --device=/dev/net/tun` (TUN; dilu's default example is proxy mode, which this job rejects).

Host prerequisites on the Pi: Tailscale SSH off (or `sshd` on another port), `PasswordAuthentication yes`, and a distinctive non-root user name, because `dilu-env` masks values of 4 characters or more and a common name would mangle tool lines.

## Steps and briefs

Constraints for every step: the repository is public, so no real address, name, account, identifier or secret in any file or commit. The planning VM is low on memory: run only `bash -n` and `bash tests/public.sh` there. CI on the pull request is the test run. Match the style of the neighbouring files. Load `feiyi-anti-slop-code` before code and `feiyi-anti-slop-writing` before prose.

Order: steps 1 and 2 in parallel (PR A), step 3 (PR B, blocked on dilu), then steps 4 and 5 in parallel (PR C).

### Step 1 (PR A): constitution and guard

**Goal**: nothing but the reviewed `opi-health.yml` can name the tailnet. **Files**: `.specify/memory/constitution.md`, `.specify/templates/plan-template.md`, `tests/repo.sh`, `README.md`, `CLAUDE.md`. Read spec FR-013 to FR-016 and `tests/repo.sh` lines 1-53, 562-1006 and 1092-1197. The file is over 3,500 lines; do not read it whole.

Constitution (MAJOR, 1.5.0 to 2.0.0):
- Principle II is "CI Secrets": CI holds exactly one secret, `BWS_ACCESS_TOKEN`. The joined job reads it, runs from `main` only and needs no approval. Any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31. Keep the other bullets.
- Principle I gains: the only job that may join the tailnet is the one in `.github/workflows/opi-health.yml`, which must equal `tests/golden/opi-health.yml`; `scripts/opi/health.sh` must equal `tests/golden/health.sh`; changing either means changing it and its golden copy in one reviewed pull request. `tests/repo.sh` checks that each pair matches and that no file under `.github`, `scripts` or `actions` literally names the tailnet switch, except `opi-health.yml`; review judges the content. A text check cannot stop names built at runtime, so review is the real control. A joined step keeps Loki shipping on; workflow text holds no tailnet name or address; a self-hosted runner's repository never gets the token.

`plan-template.md`: the gate row reads "II. Only the CI secrets Principle II names".

`README.md` and `CLAUDE.md`: state the two-secret rule where they say CI holds one. Do not say a workflow exists. This is the only step that edits `CLAUDE.md`: also add `scripts/opi/` beside `scripts/gcp-vm/` as scripts that use the target's own tools, and write the image tool list so that `dilu-ssh` applies once the pinned image has it.

`tests/repo.sh` rules (tags in brackets). "The workflow" is `.github/workflows/opi-health.yml`:

1. `[tailnet-name]`: walk `.github`, `scripts` and `actions` (when present) recursively with `walk_tailnet`, hidden files included. A file other than the workflow whose lowercased text holds `dilu_tailnet` or the retired tailnet token name fails. A symlink, below a root or as a root, fails with `[tailnet-symlink]` and is not followed.
2. `[tailnet-env]`: in every workflow, each line, block scalars included (a comment line only when it also holds a quote), that holds `environment` (any case) must be `environment: vm` or `environment: docker-hub` (trailing comment allowed). Every other form fails, block, flow, quoted and expression forms included.
3. `[secrets]`: replace the `re_secret` loop (lines 618-624). Per line, block scalars included (a comment line only when it holds `${{`, or a quote and one of `environment`, `secrets` or `uses`): remove the exact text `secrets.BWS_ACCESS_TOKEN` when no word character follows it; in `gcp-vm-tailscale-update.yml` also a line that is only `secrets: inherit`. If the lowercased rest still holds `secrets` as a word, fail. This rejects `secrets: inherit` elsewhere, `secrets[...]`, `toJSON(secrets)` and any case variant. The one `inherit` exception exists because `check_tsu` requires it.
4. `[job-uses]`: a job-level `uses:` must be `./.github/workflows/gcp-vm-run.yml`.
5. `[golden]`: when the workflow exists, `tests/golden/opi-health.yml` must exist and match. Read each file with `mapfile -d ''` (`$(<file)` drops trailing newlines), then in both strings replace the first match of `actions/checkout@[0-9a-f]{40} # v[0-9]+(\.[0-9]+)*` with a fixed word and compare exactly. Dependabot bumps that line in the workflow only; `sha-pin` still checks its form. An absent workflow passes, with or without the golden file.
6. `[old-image]`: the workflow must not contain `cd825a668a96`, the digest from before dilu's tailnet join.
7. `[yaml-escape]`: in every YAML file that `walk_tailnet` reads, the workflow included, a `\x`, `\u` or `\U` escape or a trailing `\` on any line fails, block scalars and comment lines included.
8. `[local-uses]`: a step-level `uses: ./` fails, as does a `uses:` whose value is not on the same line.
9. `[golden-script]`: when `scripts/opi/health.sh` exists, `tests/golden/health.sh` must exist and match byte for byte (`check_golden_script`).

Both loops over `.github/workflows` run with `shopt -s dotglob`.

Put the logic in small functions that take strings, so fixtures can call them without files: `dilu-runner` has no `mkdir` or `rm`. The golden function takes both texts and whether each file exists. Fixtures, in the style of `base` and `mutate`: each name in upper, lower and mixed case in a workflow, a script and an action file, and in a comment; `environment: tailnet`, `"tailnet"`, block `name: tailnet`, flow map, `${{ 'tailnet' }}`, all outside the workflow; `secrets.OTHER`, `SECRETS.OTHER`, `secrets['X']`, `toJSON(secrets)`, `secrets: inherit` in another file; a job-level `uses:` of another path; golden equal (pass), another checkout SHA and version (pass), a checkout tag instead of a SHA (fail), one byte changed elsewhere, extra trailing newline, golden missing, workflow absent (pass); the old digest; symlinks and YAML escapes (`tests/fixtures/opi-symlink`, `opi-escape`); local `uses:`; a `health.sh` that differs from its golden copy. All existing fixtures and real files still pass. Change `**Version**: 1.5.0` (line 1067) to `**Version**: 2.0.0` and fix the header comment and the final `ok repo:` message that name only one secret.

**Acceptance**: AC-013, AC-014. CI green.

### Step 2 (PR A): health script and its tests

**Goal**: a read-only script that prints the six field lines. **Files**: `scripts/opi/health.sh`, `tests/golden/health.sh` (identical copy), `tests/opi-health.sh`. Read `scripts/gcp-vm/tailscale.sh` (header and `main`) and `tests/gcp-vm-init.sh` (stub technique). The field table is the contract. The script must not contain the tailnet names rule 1 bans.

`health.sh`:
- Only comments, `main()` and `main </dev/null` at the top level, so a truncated copy is a syntax error and no child reads the script from stdin.
- The first lines inside `main` are `set -uo pipefail` (no `-e`) and `LC_ALL=C`, followed by the definition of `emit NAME VALUE PATTERN`, so that nothing but comments, `main` and its call is at the top level. Every value goes through `emit`, which prints `unavailable` when the value is empty, over 80 characters or does not match. Emit in table order. Exit 0 even with `unavailable` fields.
- `docker` and `tailscale` calls run under `timeout 10`, stderr to `/dev/null`. `containers` is `unavailable` when either `docker ps` fails.
- Tailscale: try `tailscale status --json --peers=false`, then `docker exec tailscale tailscale status --json --peers=false`; stop at the first answer whose `BackendState` is `Running`, else keep the first parsed one. `online` comes from `"Online": true|false`.
- No `sudo`, no file write, no redirection to a file other than `/dev/null`.

`tests/opi-health.sh`: run a copy of the script with `/proc/` rewritten to flat scratch files, `PATH` empty, and device commands as functions from a `BASH_ENV` stub file. Each stub logs its arguments; `command_not_found_handle` logs anything else. `dilu-runner` has no `mkdir`, `rm`, `cat` or `grep`.

Cases: all six present; per field, command failing, missing and unexpected output give `unavailable`; kernel releases `6.1.31-sun50iw9`, `6.6.62-current-sunxi64` and `6.6.31+` pass; kernel values of 80 and 81 characters; a release suffix holding a LAN address, a MAC address with colons and with hyphens, and a host name with a dot or a space all give `unavailable` (build addresses from fragments); Docker denied; Tailscale on the host, only in the container, host stopped with container running, neither; the call log holds only `uname -s -r -m`, `df -P -k /`, `timeout`, `docker ps`, `docker exec tailscale tailscale status`, `tailscale status`; static: no `sudo`, no `>` to a path except `/dev/null`.

**Acceptance**: AC-008, AC-011, FR-012 kernel rule. CI green.

### Step 3 (PR B): the released image

**Waits for**: dilu pull request 8 and `dilu-ssh` merged and published, and dilu's live tailnet checks passed. Record the digest of the post-#8 image as the rollback floor. Take digests from dilu's release run on `main`; do not use a tag or a local build, and do not invent one.

**Files**: put the new digest (`<NEW_DILU_DIGEST>`) at every pin in one commit: `ci.yml` (two), `gcp-vm-run.yml`, `docker-images.yml` (`DILU_RUNNER`), `README.md`. Add to the `ci.yml` test job, after the `dilu-gcp-ssh` check, the same check for `dilu-ssh` (no arguments, expect 200). Nothing else.

Read the released digest with a registry query, no docker needed. `<sha>` is the full dilu `main` commit of the release run:

```bash
t=$(wget -qO- 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:sudtanj/dilu-runner:pull' | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
wget -S -O /dev/null --header "Authorization: Bearer $t" \
  --header 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
  https://registry-1.docker.io/v2/sudtanj/dilu-runner/manifests/sha-<sha> 2>&1 | grep -i docker-content-digest
```

**Acceptance**: FR-004, AC-015. CI green. After merge, `vm-setup` on `main` is green.

### Step 4 (PR C): workflow, golden file and job tests

**Goal**: the dispatchable check. `health.sh` is pinned by `tests/golden/health.sh`: if this PR edits it, update the golden copy in the same PR. **Files**: `.github/workflows/opi-health.yml`, `tests/golden/opi-health.yml`, `tests/opi-health.sh`. Write the file below once and copy it byte for byte. `<NEW_DILU_DIGEST>` is the digest PR B pinned. Copy the cleanup `run:` text from the published dilu README and confirm it matches this one; confirm the `dilu-ssh` flags and exit codes there too.

```yaml
name: opi-health

on:
  workflow_dispatch:
    inputs:
      probe:
        description: Log in and run true instead of the health script
        type: boolean
        default: false

permissions:
  contents: read

jobs:
  opi-health:
    if: github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    permissions:
      contents: read
    concurrency:
      group: opi-health
      cancel-in-progress: false
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:<NEW_DILU_DIGEST>
      options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - name: Check the Orange Pi
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_TAILNET: "1"
          DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TAILSCALE_IP OPI_TS_IP? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"
          OPI_PROBE: ${{ inputs.probe }}
        run: |
          [[ -z ${TAILSCALE_OAUTH_CLIENT_SECRET:-} ]] || { echo "opi-health: this image did not join the tailnet"; exit 1; }
          fail() { echo "opi-health: $1"; exit 1; }
          LC_ALL=C
          [[ -z ${ALL_PROXY:-}${all_proxy:-} ]] || fail "ALL_PROXY is set; the join is not in TUN mode"
          o='(0|[1-9][0-9]{0,2})'
          v4=
          # OPI_TS_IP wins: OPI_TAILSCALE_IP may be a MagicDNS name or a LAN IP
          host=${OPI_TS_IP:-$OPI_TAILSCALE_IP}
          [[ $host =~ ^100\.$o\.$o\.$o$ ]] &&
            ((BASH_REMATCH[1] >= 64 && BASH_REMATCH[1] <= 127 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255)) && v4=1
          if [[ -n ${OPI_SSH_HOST_KEY:-} ]]; then
            [[ $v4 ]] || fail "the Pi address is not a tailnet IPv4 address"
          else
            # no pin: only the tailnet's WireGuard peer identity authenticates the Pi
            [[ ($v4 && $host != 100.100.100.*) || $host =~ ^fd7a:115c:a1e0:[0-9a-f:]{1,24}$ ]] ||
              fail "OPI_SSH_HOST_KEY is unset and the Pi address is not a Tailscale address"
          fi
          [[ $OPI_SSH_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "OPI_SSH_USER is not a plain user name"
          port=${OPI_SSH_PORT:-22}
          [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || fail "OPI_SSH_PORT is not a port number"
          cmd='timeout -k 5 60 bash -s'
          [[ ${OPI_PROBE:-} != true ]] || cmd=true
          pw=$OPI_SSH_PASSWORD
          unset OPI_SSH_PASSWORD
          exec {fd}< <(DILU_SSH_PASSWORD=$pw DILU_SSH_HOST_KEY=${OPI_SSH_HOST_KEY:-} dilu-ssh --host "$host" \
            --port "$port" --user "$OPI_SSH_USER" --command "$cmd" < scripts/opi/health.sh 2>&1)
          pid=$!
          out=
          IFS= read -r -N 8192 -u "$fd" out || true
          while IFS= read -r -N 4096 -u "$fd" _; do :; done
          rc=0
          wait "$pid" || rc=$?
          if ((rc >= 200 && rc <= 207)); then
            re='^dilu-ssh: error\[(usage|auth|hostkey|tunnel|ssh|status|lost|internal)\]: [A-Za-z0-9_ ,;-]{1,100}$'
            err=
            while IFS= read -r line; do
              if [[ $line =~ $re ]]; then err=$line; fi
            done <<<"$out"
            [[ -z $err ]] || echo "$err"
          fi
          if [[ $cmd == true ]]; then
            echo "opi-health: probe, dilu-ssh exit $rc"
            exit "$rc"
          fi
          n='[0-9]{1,9}'
          declare -A got=() pat=(
            [kernel]='^Linux [0-9]+\.[0-9]+\.[0-9]+([-+][a-z0-9]{1,16}){0,3}\+? (aarch64|armv[0-9]+l|x86_64)$'
            [uptime]='^[0-9]{1,10}$'
            [disk]="^used [0-9]{1,3}% free $n MiB\$"
            [memory]="^total $n MiB available $n MiB\$"
            [containers]='^running [0-9]{1,5} total [0-9]{1,5}$'
            [tailscale]='^state (NoState|NeedsLogin|NeedsMachineAuth|Stopped|Starting|Running|InUseOtherUser) online (yes|no)$'
          )
          lines=0
          while IFS= read -r line && ((lines++ < 40)); do
            ((${#line} <= 120)) && [[ $line =~ ^opi-health:\ ([a-z]+)\ (.*)$ ]] || continue
            k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
            [[ -v pat[$k] && ! -v got[$k] ]] && ((${#v} <= 80)) || continue
            [[ $v == unavailable || $v =~ ${pat[$k]} ]] || continue
            got[$k]=$v
          done <<<"$out"
          bad=0
          for k in kernel uptime disk memory containers tailscale; do
            if [[ ! -v got[$k] ]]; then
              echo "opi-health: missing $k"
              bad=1
              continue
            fi
            echo "opi-health: $k ${got[$k]}"
            if [[ ${got[$k]} == unavailable && $k != containers && $k != tailscale ]]; then
              echo "opi-health: required $k unavailable"
              bad=1
            fi
          done
          if ((rc != 0)); then
            echo "opi-health: dilu-ssh exited $rc"
            bad=1
          fi
          exit "$bad"
      - name: End a cancelled join
        if: always()
        shell: bash --noprofile --norc {0}
        run: |
          n=0
          for f in /proc/[0-9]*/cmdline; do
            mapfile -d '' a 2>/dev/null <"$f" || continue
            if [[ " ${a[*]} " == *"/dilu-env --dilu-run "* ]]; then p=${f%/cmdline}; kill -TERM "${p#/proc/}" && n=1; fi
          done
          if ((n)); then read -r -t 15 <> <(:) || true; fi
```

The bounded read keeps at most 8192 characters and drains the rest, so `dilu-ssh` is not killed by a closed pipe and its exit status survives. Stdout and stderr share the pipe. The only stderr printed is the last `dilu-ssh: error[class]:` line on exit 200 to 207, with one of the eight classes and a detail limited to letters, digits, `_`, space, `,`, `;` and `-`. A hostile device can print one such line before `dilu-ssh` prints its own; the job keeps the last, which is the tool's.

Job tests, appended to `tests/opi-health.sh`: extract the first `run: |` block from the golden file, dedent it, run it with `bash --noprofile --norc -euo pipefail` from the repository root with a stubbed `dilu-ssh` that logs each call, its arguments, the two `DILU_SSH_*` variables, whether `OPI_SSH_PASSWORD` is still set, and its stdin. Use marker values.

Cases: success, with stdin equal to `health.sh`, and `OPI_SSH_PASSWORD` unset in the call; `health.sh` output under the step 2 stubs passes unchanged; `TAILSCALE_OAUTH_CLIENT_SECRET` set gives the "did not join" line and no call; `ALL_PROXY` and `all_proxy` set fail with no call; exit 200, 201, 202, 203, 205 and 124 with all six lines still fail, one call each, no password or user in output; address edges `100.63.255.255` fail, `100.64.0.0` pass, `100.127.255.255` pass, `100.128.0.0` fail, leading zero, 256, a name, empty, trailing newline; users with uppercase, space, leading `-`, 33 characters; ports 0, 1, 65535, 65536, `022`, text; port absent and empty give `--port 22`; no or empty host key passes with a Tailscale address and fails with no call for another one, including `100.100.100.100`; a banner, host name, address, email, duplicate field, unknown field, over-long value and stderr sentinel never appear; a line over 120 characters, output over 8192 characters and over 40 lines are cut and the run still reports `rc`; each field missing fails and names it; each required field `unavailable` fails; `containers` and `tailscale` `unavailable` pass.

Probe and error cases: `OPI_PROBE=true` sends `--command true`, prints only the probe line (and any tool error line) and exits with the status; `false` and unset run the script; a `dilu-ssh: error[tunnel]:` line with exit 203 is printed; the same line with exit 1 is not; a detail holding a dot or a quote is not.

Golden assertions, each an exact whole line in the golden file: the `if:` line; `    timeout-minutes: 5`; `      cancel-in-progress: false`; the `dilu-env` `shell:` line; the `DILU_KEYS` line. The last `run: |` block must equal the cleanup text, held in the test as a literal copied from the dilu README.

**Acceptance**: AC-002, 003, 005, 006, 007, 009, 010, 016. CI green, which includes the golden match.

### Step 5 (PR C): docs

**Files**: `README.md` and the constitution's tool list (add `dilu-ssh`; no version bump).

README: an `opi-health` section with what it reports (and that `unavailable` means unknown), how to run it (first with `probe` ticked), where to read the output (Loki, by the run id the console prints), the whole owner setup from the spec including the host prerequisites, exit codes (1 check failed; `dilu-ssh` 124, 200 to 207), how to change the workflow or `health.sh` (the file and its golden copy in one pull request; `check_golden_script` fails a `health.sh` edit without `tests/golden/health.sh`), revocation from the dilu README, the rollback runbook below, and the spec's risks.

**Acceptance**: FR-018, AC-015.

## Test plan (qa)

1. CI green on each of the three pull requests.
2. On PR C, apply to a scratch copy: a one-byte workflow edit, a second workflow naming `DILU_TAILNET`, the old digest. Read the failure tags.
3. Review the golden file line by line against spec FR-002 and FR-003; the guard does not judge it.
4. Live, after owner setup: first dispatch with `probe` ticked, confirm the console shows "output goes to Grafana Loki only" and no `opi-health:` line, and find the probe line in Loki. Then AC-001 (six fields, under 3 minutes after dispatch); AC-002 (dispatch from a branch starts no step); AC-004 (Pi off); AC-005 (wrong password, then restore); a wrong pin gives 202; AC-012 (cancel, no `tag:ci` device left).
5. Read console and Loki output for any value FR-012 bans (SC-003). Compare containers, services and packages on the Pi before and after (SC-005).

| AC | Test |
|---|---|
| 001, 004, 012 | Live |
| 002 | Golden file review; live |
| 003 | Dilu's AC 7; the login is inside the joined step |
| 005, 006, 007, 009, 010, 016 | `opi-health.sh` job cases |
| 008, 011 | `opi-health.sh` script cases |
| 013, 014 | `repo.sh` fixtures |
| 015 | CI |

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Image | Old image, no join | first line of the block; `[old-image]` | red, nothing sent | job case, fixture |
| Join | Bad secret, tag or scope | `dilu-env` | exit 69, script not run | dilu |
| Join | Proxy mode instead of TUN | `ALL_PROXY` set | red before login | job case |
| Validate | Bad address (stricter without a pin), user, port | job block | red, key named | job cases |
| Login | Pi off, ACL, wrong port | 203 | red, one attempt | job case; live |
| Login | Wrong password or pin | 201, 202 | red, one attempt | job case; live |
| Script | A command hangs | `timeout 10`, then 60 s | `unavailable`, or 124 | script and job cases |
| Script | Connection drops | 206 | red, missing fields named | job case |
| Output | Flood or unexpected text | caps and patterns | cut or dropped | job cases |
| Cancel | Run cancelled | cleanup step | joined process ended | live |
| Guard | Workflow edited alone, or the tailnet named elsewhere | `repo.sh` | CI red | fixtures |

## Pre-mortem

| Likely cause of breakage | Prevention |
|---|---|
| No ACL grant for `tag:ci` to the Pi's SSH port, or `tag:ci` missing from the OAuth client | Owner setup before PR C merges |
| Narrowing the ACL cuts `infrastructure-tools` off the Pi | Save the policy first, grant its runners explicitly, add policy tests |
| A stored pin is wrong, or the Pi's host key changes: 200 or 202 | README shows the one command; the code names the class |
| The new image breaks `vm-setup` or `gcp-vm-run` | PR B is the digest alone; watch its `main` run; revert it |
| A real kernel release or command output does not match, so a field reads `unavailable` | Test cases use real release formats; live run; patterns in one table |

## Invariants for property tests

1. For any device output, every line the job prints is a fixed message, a field line that matches the table, or a tool error line that matches its pattern.
2. For any input values, no printed line contains the password, user, port or address.
3. `dilu-ssh` is called at most once, never when a check fails, and never sees `OPI_SSH_PASSWORD`.
4. A run without `probe` is green exactly when the status is 0, all six lines arrived and the four required ones are not `unavailable`.
5. No address outside `100.64.0.0/10` reaches `dilu-ssh`.
6. For any device command behaviour, `health.sh` prints six lines, each matching or `unavailable`, and exits 0.
7. Any one-byte change to the workflow alone, outside the checkout ref, makes `repo.sh` fail.

## Edge cases (feiyi-edge-cases)

| Group | Answer |
|---|---|
| Inputs | Applies: empty, missing and malformed keys, 80/81 characters, duplicate, unknown and flooding output, the `probe` boolean (job cases) |
| State | Applies: a rerun is safe; nothing is written on the device or runner. A dropped stream cannot run a partial script (`main`). No migration |
| Time and concurrency | Applies: join 60 s, connect 30 s in total, handshake 15 s, command 10 s, script 60 s, job 5 min (budget under Technical Context); one concurrency group. Clocks: N/A |
| Resources | Applies: a full disk is reported; the job keeps at most 8192 characters of device output |
| Permissions and trust | Applies: repository secret, `main` only, golden guard, host key pin or tailnet peer identity, device output untrusted |
| UI | The run form has one checkbox with a description; no other UI |

## Rollout and rollback

1. Now, independent of this feature: give the `docker-hub` environment its `main`-only branch policy.
2. Merge PR A.
3. After dilu publishes: merge PR B. It changes the image of `vm-setup`, `gcp-vm-run` and the weekly Tailscale update, and starts an image build and publish. Watch those runs.
4. Owner setup (spec).
5. Merge PR C. Dispatch with `probe` ticked, confirm the Loki-only line, then dispatch without it and read the six fields in Loki.

Rollback:
1. To stop the check: disable `opi-health`, then revoke the read access to the `OPI_` keys. Do not delete the OAuth secret; the VM uses it.
2. To pin any digest older than the post-#8 floor: in the same commit, delete `.github/workflows/opi-health.yml` and remove PR B's `dilu-ssh` presence check from `ci.yml`. An older image ignores `DILU_TAILNET`, exports the OAuth secret to the step and has no `dilu-ssh`. The golden file and tests may stay.
3. A bad image newer than the floor: re-pin in the workflow and the golden file together with the other pins.

## Assessments

Finding IDs and subjects as the lead relayed them; the lead confirmed this list is complete.

| Finding | Resolution |
|---|---|
| Devops B1: delivery | Three green pull requests (PR A, B, C); the placeholder digest is gone |
| Devops B2: a rollback to an old image would export the OAuth secret and join nothing | First line of the job block fails when the secret is visible, with a test; `[old-image]` rejects `cd825a668a96`; the runbook deletes the workflow with any pin below the floor |
| Devops B3 and security S2, S3, S4, S5: guard | Removed by construction: the guard no longer parses joined jobs. Names are allow-listed to one file, and that file must equal a reviewed golden copy. Remaining trust: review of the golden diff |
| **OWNER-ACCEPTED RISK**: any same-repository pull request can read `TAILSCALE_OAUTH_CLIENT_SECRET` through `BWS_ACCESS_TOKEN` | The owner chose to keep reusing it. See Open risks |
| Security B1: Bitwarden project scoping | Owner setup item 3: superseded 2026-12-31: the account behind `BWS_ACCESS_TOKEN` reads `OPI_*` |
| Security B2: `docker-hub` environment has no branch policy | Owner setup item 4 and rollout step 1: limit it to `main`. It predates this feature |
| Security S1: approval of a joined run | Superseded 2026-12-31: no approval; SC-001 is measured from dispatch |
| Security S7: host identity, since tailscale's SOCKS proxy dials non-peer addresses outside the tunnel | Pin required; `dilu-ssh` refuses to run without it; the job also fails on `ALL_PROXY` |
| Security S6, S8 and nits: `health.sh` and the job | Narrower kernel suffix with address, MAC and host name cases; bounded read that keeps the exit status; `[[ -v pat[$k] ]]`; password moved to a local and unset; `ALL_PROXY` fails; spec states `unavailable` is unknown; `scripts/opi/` added to `CLAUDE.md` |
| Devops and security: rest of owner setup | Spec "Owner setup": custom `main`-only policy, ACL backup, grants and tests, dedicated account, Loki line, device removal |
| Constitution | Superseded 2026-12-31: one repository secret, `main` only |
| Critic on `07b4984` | Checkout ref ignored by `[golden]`; `probe` input and Loki risk reworded; repinned to `41b6eac` with host prerequisites; rollback also removes the `ci.yml` check; golden assertions; brief nits |

Two departures from the relayed instructions:

- `secrets: inherit` stays allowed in `gcp-vm-tailscale-update.yml` only. That file uses it today and `check_tsu` requires it.
- The golden file is added in PR C with the workflow, since it carries the digest PR B pins.

## Complexity Tracking

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| Job runs as root with `NET_ADMIN` | TUN mode, per the spec | Proxy mode cannot prove the peer |
| Golden copy of a workflow | A guard with no YAML parsing | Text rules per property leave forms they cannot read |

## Open risks

- Neither the join nor `dilu-ssh` is released. A change there changes PR C's golden file.
- The job cannot check that Loki shipping is on: the command never sees the `DILU_LOKI_*` keys. If the account cannot read all three, the fields are printed in the public console. Owner setup and the `probe` dispatch are the controls, and both are manual.
- **OWNER-ACCEPTED RISK**: the owner chose to keep reusing `TAILSCALE_OAUTH_CLIENT_SECRET`. Any same-repository pull request can read it through the repository-wide `BWS_ACCESS_TOKEN`, join as `tag:ci` and reach the Pi's `tcp:22`, where it could try passwords. Since 2026-12-31 it can also read the `OPI_*` values. Mitigations: the owner is the sole collaborator, and the Pi account is dedicated and unprivileged. Owner setup item 2 therefore withholds Docker access, which equals root.
- Accepted: a one-word lowercase host name used as a kernel release suffix passes the pattern, because it looks like a platform tag. It is acceptable while Loki shipping is on, which the owner setup requires.
- `tailscale status` inside a `tailscale` container may not find its socket; the field then reads `unavailable`. Not checked on the device.
- With Loki shipping on, the fields reach Loki and not the console.
- A branch can edit the workflow, `health.sh`, their golden copies and the guard together. Review is the control.
