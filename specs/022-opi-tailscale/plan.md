# Implementation plan: minimal Tailscale image and manual Pi deploy

**Branch**: `opi-tailscale` | **Spec**: [spec.md](spec.md) | **Date**: 2026-12-31

## Hard rule

Nobody dispatches `opi-tailscale.yml` until the owner says so. This covers the lead, engineers, qa and every agent, in `check` mode too. `opi-health` is outside this feature and no step here runs it. Pull request and push CI only lint, unit test, build images, smoke test and run the script against stubs. No automatic job contacts the Pi.

## Architecture

1. **Image** (`docker-images/tailscale/`): a Go builder stage on the build platform cross-compiles one combined `tailscaled`+`tailscale` binary and the small entrypoint for `$TARGETARCH`. The final stage is `gcr.io/distroless/static-debian13`, pinned by digest, with `COPY` only. With no `RUN` in the final stage, arm64 needs no QEMU.
2. **Multi-arch in the existing workflow**: an image folder may hold a `platforms` file listing extra platforms (`linux/arm64`). `build` loads and smokes amd64 as today, then builds each extra platform with `--platform ... --load` and saves it as a second tar. `publish` pushes `sha-<12>-amd64` and `sha-<12>-arm64` and joins them with `docker buildx imagetools create`. Folders without the file take the current path unchanged.
3. **Updates**: a daily workflow proposes a pull request for a new stable Tailscale release, Go patch or base digest, and a second pull request that moves the Pi's image pin once the new image is published.
4. **Pi deploy**: a `workflow_dispatch`-only job streams `scripts/opi/tailscale.sh` over `dilu-ssh`, under `sudo`. The change runs in a systemd unit with a persistent rollback timer, and a second SSH connection confirms it.
5. **dilu**: a small opt-in lets a joined step receive the OAuth secret.

### Alternatives rejected

| Alternative | Why not |
|---|---|
| QEMU build (`setup-qemu-action`) | Slower, one more action, and Go cross-compiles without it. |
| Native `ubuntu-24.04-arm` matrix | Needs a matrix in `build`, a merged artifact and new `tests/repo.sh` rules. Revisit if an arm64-only fault reaches the Pi. |
| `buildx build --platform a,b --push` in `publish` | `publish` holds the token and must run no repository build code (spec 006). |
| OCI layout artifact | Needs a new push tool or the containerd image store. |
| `FROM scratch` | The owner asked for auto-bumped, pinned distroless. `static` adds CA certificates and about 2 MB. |
| Dependabot for the Tailscale bump | It bumps module and Go toolchain in separate pull requests, so a release that needs a newer Go goes red, and it cannot move the Pi pin. |
| Second OAuth key in Bitwarden | The owner chose the dilu passthrough. |
| A workflow that commits the pin to `main` | The ruleset forbids it, and a change for the Pi needs review. |

## Feature parity

Source: `infrastructure-tools` `bash-scripts/opi-init-tailscale-docker.sh`, `builder-tools/tailscale/{Dockerfile,entrypoint/main.go,docker-compose*.yml}`, and this repo's `scripts/opi/health.sh`. Feature names are from `feature/featuretags` at v1.106.7.

Build tags: `go run tailscale.com/cmd/featuretags --min --add=cli,udptransport,nattraversal,portmapper,osrouter,dns,ipnbus,unixsocketidentity,advertiseroutes,advertiseexitnode`. Dependencies pull in `c2n` and `peerapiserver`.

| Used by the script, compose or entrypoint | Feature kept | Smoke check (AC-020) |
|---|---|---|
| `tailscaled` and `tailscale` in one binary, symlink | `cli` | both names run |
| `--config=<file>`, JSON `Version`, `Locked`, `AuthKey` | core conffile (plain JSON; `hujsonconf` omitted) | node logs in from a config written by the script's own `config` function |
| Config `Hostname`, `acceptDNS:false`, `acceptRoutes:false` | core | `status --json` shows the name; `/etc/resolv.conf` unchanged |
| Config `AdvertiseRoutes`, `AdvertiseExitNode` | `advertiseroutes`, `advertiseexitnode` | second node reaches the test subnet and uses the exit node |
| Exit node DNS for clients, names of this node seen by others | `dns`, `peerapiserver` | second node resolves a public test name through the exit node, and resolves the image node's name |
| `--port=<n>`, `TS_TAILSCALED_EXTRA_ARGS` (entrypoint) | core | daemon listens on the port given through the variable |
| `--statedir`, `--socket`, `/var/lib/tailscale`, `/var/run/tailscale`, host CLI on the socket | core; `unixsocketidentity` keeps LocalAPI writes to root | a non-root uid is refused `set` |
| `--version`, `version` | core | exit 0, pinned version |
| `tailscale ip -4` | core | prints one address |
| `tailscale status`, `status --json --peers=false` (`BackendState`, `Self.ID`, `Self.Tags`, `Self.Online`) | core (`health` omitted) | fields present |
| `tailscale up` (the script's login hint) | `ipnbus` | logged out, `up` prints a login URL within 20 s |
| `tailscale set` (compose comment, `Locked:false`) | core | `set --hostname`, `--accept-dns=false`, `--advertise-exit-node`, `--advertise-routes` exit 0 |
| `tailscale lock status` (new preflight) | none: asked of the old daemon | n/a |
| NAT traversal, DERP relay | `udptransport`, `nattraversal`, `portmapper` | peers connect; DERP is core |
| Kernel TUN, host network | `osrouter` | `tailscale0` exists in the container namespace |
| nftables rules, `TS_DEBUG_FIREWALL_MODE=nftables` | `osrouter` (nftables code is independent of the `iptables` feature) | daemon adds its `ts-` chains |
| Auth keys and OAuth API (`/oauth/token`, `/keys`, `/devices`, `/device/{id}` delete, tags, routes, ip) | none: the script calls them with the host's `curl` | n/a |
| `TS_NO_LOGS_NO_SUPPORT` | `logtail` omitted, so there is no upload to disable | no connection to the log host |
| `--advertise-tags` | not used: tags come from the auth key and the API | n/a |
| `netcheck` | core CLI, not used by the script | `netcheck --help` exits 0 |
| `serve`, `funnel`, `ssh`, `cert`, `file`, `drive`, `web`, `update`, `debug` | not used; omitted | the build's feature list |
| Userspace networking (`netstack`) | not used; omitted (FR-004) | see below |

**One behaviour changes.** Upstream serves `100.100.100.100` through netstack, so on the Pi itself a lookup against that address stops answering. The script sets `acceptDNS: false`, so the host resolver never points there. Exit node clients and other tailnet nodes are unaffected. The smoke test asserts both DNS paths they use. If either fails without netstack, add `netstack`, record it here and amend FR-004.

**Extra arguments.** `apply` accepts only `--port <n>`, `--port=<n>` and `--verbose=<n>` in `OPI_TS_TAILSCALED_EXTRA_ARGS`, so a flag that needs an omitted feature cannot reach the daemon.

**Tailnet Lock** is omitted. `check` and `apply` ask the running daemon and refuse when the lock is on.

## Contracts

### dilu (separate repository `sudtanj/dilu`)

`DILU_TAILNET_PASS_KEY`: unset or empty (default), or `1`. `1` requires `DILU_TAILNET=1`, else exit 64 with `dilu-env: DILU_TAILNET_PASS_KEY needs DILU_TAILNET=1 and the value 1`. With `1`, the command receives `TAILSCALE_OAUTH_CLIENT_SECRET`, masked in output and registered with `::add-mask::`. `dilu-env` removes the flag from the command's variables. A secret named `DILU_TAILNET_PASS_KEY` cannot set it, because dump mode already skips `DILU_*`.

The change is in `bin/dilu-env`:

- Parent section, beside `ts_opt=${DILU_TAILNET:-}`: read `pass_opt`, add the name to the `unset` list, validate.
- In the `if [[ -n $ts_opt ]]` block, after the key is validated and before `unset ts_key`: when `pass_opt`, `export TAILSCALE_OAUTH_CLIENT_SECRET=$ts_key` and append the name to `DILU_NAMES`, so run mode masks it with the other secrets.
- Run mode, the `::add-mask::` loop: skip `ts_key` only when `TAILSCALE_OAUTH_CLIENT_SECRET` is unset.
- The header comment.

Dump mode stays as it is. An image without the change ignores the flag, so the infrastructure script fails with a missing secret before it connects.

### Image folder

```text
docker-images/tailscale/
  Dockerfile        builder golang:<x>-alpine@sha256 (BUILDPLATFORM), final distroless@sha256
  go.mod, go.sum    wrapper module pinning tailscale.com
  entrypoint/main.go  copied from infrastructure-tools
  features.txt      the one line the build prints (the full tag string)
  platforms         "linux/arm64"
  tags              "1.106.7"
  smoke.sh, README.md
```

The build fails when the computed tag string differs from `features.txt`, when `go version -m` shows the wrong `GOARCH`, tags, `CGO_ENABLED` or version, or when the binary passes 20,000,000 bytes. `ENV`: `TS_NO_LOGS_NO_SUPPORT=true TS_DEBUG_FIREWALL_MODE=nftables HOME=/tmp XDG_CACHE_HOME=/tmp/.cache`.

### Image workflow

- `platforms` grammar: LF lines, each `linux/arm64`. Any other content fails that image. `scripts/ci/image-inputs.sh` validates it and prints `platform linux/arm64`.
- Artifact: `$name.tar`, `$name.arm64.tar`, and `arm64.txt` with `name=imageID` lines. `ids.txt` and `tags.txt` keep their format.
- `publish`: an image listed in `arm64.txt` whose arm64 tar fails to load or match its ID goes to `rejected.txt` and pushes nothing. Otherwise push `sha-X-amd64` and `sha-X-arm64`, create `sha-X` from the two, verify its digest, and create each extra tag from `name@digest` with `imagetools create`.

### Pi script `scripts/opi/tailscale.sh`

Invocation: `bash -s -- MODE`, `MODE` one of `check`, `apply`, `status`, `confirm`, `ip`. The units run `run.sh change` and `run.sh rollback`.

Inputs are variables named `OPI_IN_*`: `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_TS_IP`, `OPI_TS_ROUTES`, `OPI_TS_HOSTNAME`, `OPI_TS_TAILSCALED_EXTRA_ARGS`, `IMAGE`.

Transport: the runner writes to `dilu-ssh` stdin, in order: the SSH password, one `OPI_IN_KEY=value` line per input, `OPI_BEGIN`, the script. The remote command is:

```bash
sudo -k -S -p '' bash -c 'while IFS= read -r l; do case $l in OPI_BEGIN) exec bash -s -- MODE;; OPI_IN_[A-Z]*=*) export "$l";; esac; done; exit 90'
```

A password line that `sudo` leaves unread (NOPASSWD) has no prefix and is dropped, never executed. `MODE` is a literal chosen by the workflow.

Output: lines matching `^opi-tailscale: (preflight|change|version|state|error) [a-z0-9 .:_-]{0,80}$`. The workflow prints only lines that match, as `opi-health` does.

| Line | Values |
|---|---|
| `preflight` | `pass`, or `fail <code>`: `systemd`, `tun`, `docker`, `disk`, `image`, `downgrade`, `input <key>`, `sshd`, `tailnet-lock`, `extra-args` |
| `change` | `none`, `takeover`, `replace`, `ip` |
| `version` | `deployed x.y.z` or `deployed unknown`, `target x.y.z` |
| `state` | `idle`, `changing`, `awaiting-confirm`, `confirmed`, `rolled-back`, `rollback-failed` |

Exit: 0 success, 10 preflight refusal, 11 rolled back, 12 rollback failed, 13 busy.

Structure: every device command (`docker`, `systemctl`, `systemd-run`, `curl`, `df`, file writes and reads, clock) sits in an `io_*` function, as in `scripts/ci/feiyi-io.sh`. Tests source the script and replace them, so `dilu-runner` needs no coreutils. Only definitions and the final guarded `main "$@"` sit at top level, so a cut stream runs nothing. `apply` writes `/var/lib/tailscale-docker/run.sh` from `declare -f` output, so the units need no second transfer. `check` writes nothing.

Change record, `/var/lib/tailscale-docker/change/` (mode 700): `state`, `prev` (kind `host` or `container`, image ID, container name, old IP), `tailscaled.state.prev`, `tailscaled.json.prev`, `settings.prev`, `env` (mode 600, deleted at `confirmed` or `rolled-back`).

Rollback units: `opi-tailscale-rollback.timer` (`OnActiveSec=300`, enabled, `WantedBy=timers.target`) and its service, with `ConditionPathExists=` on the pending marker. `OnActiveSec` is monotonic, so a clock jump does not move the deadline, and after a reboot the enabled timer fires 300 s after boot. `confirm` takes the same `flock` as `rollback`, disarms the timer and then writes `confirmed`.

### Workflow `.github/workflows/opi-tailscale.yml`

Copy the job shape of `opi-health.yml`: same image digest, container options, `shell: dilu-env`, host-key and address rules, cleanup step, `concurrency: opi-health`.

- `on:` holds `workflow_dispatch` only, with one `choice` input `mode`: `check` (default), `apply`.
- `jobs.opi-tailscale.if: github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch'`.
- First step, with no `if:` or `continue-on-error`: `run: '[[ $GITHUB_REF == refs/heads/main && $GITHUB_EVENT_NAME == workflow_dispatch ]]'`. It fails the job if the job `if:` is ever loosened.
- `timeout-minutes: 25`.
- `DILU_TAILNET: "1"`, `DILU_TAILNET_PASS_KEY: "1"`, `DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP? OPI_TS_ROUTES? OPI_TS_HOSTNAME? OPI_TS_TAILSCALED_EXTRA_ARGS? OPI_TAILSCALE_IP? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"`.
- Image pin: read `scripts/opi/tailscale.image`, require `^docker\.io/sudtanj/tailscale@sha256:[0-9a-f]{64}$`.
- Address: candidates are `OPI_TS_IP` then `OPI_TAILSCALE_IP`, keeping those that are Tailscale IPv4 addresses. None means red before connecting.
- Every value is rejected when it holds a newline, before it goes on stdin. A failed check prints the key name only.
- `apply`: run `apply`; then every 10 s for at most 8 minutes, over a new `dilu-ssh` connection, run `status` against each candidate. On `awaiting-confirm` run `confirm`. `ip` follows the same loop when the address differs. The job is green only after it reads `confirmed`.

### Image pin `scripts/opi/tailscale.image`

One line, `docker.io/sudtanj/tailscale@sha256:<manifest digest>`. It has no golden copy, so the bump pull request changes one file. `tests/repo.sh` checks its shape.

### Daily updates `.github/workflows/tailscale-versions.yml`

Cron `43 4 * * *` and `workflow_dispatch`; `permissions: {}`; one job `check` on `ubuntu-24.04`, `if: github.ref == 'refs/heads/main'`, 20 minutes, `contents`, `pull-requests` and `actions` write, no secret, no container. It runs `scripts/ci/tailscale-bump.sh`, which sources `feiyi-pins.sh` (`ver_cmp`) and `feiyi-io.sh` (`io_git`, `io_gh`, `io_fetch`, `io_gh_dispatch`) and adds its own branch functions.

1. **Version**: read the latest release of `tailscale/tailscale`. Require a non-draft, non-prerelease `v1.<even>.<patch>` newer than or equal to the pin.
2. **Verify and pin**: in the pinned `golang` container, start from an empty `go.mod` and run `go get tailscale.com/cmd/tailscaled@vX tailscale.com/cmd/featuretags@vX` with `GOSUMDB=sum.golang.org`. A checksum mismatch stops the run. No upstream code executes in this job.
3. **Toolchain and base**: newest stable Go patch at or above the `go` directive, its `golang:<v>-alpine` digest, and the current `distroless/static-debian13` digest.
4. **Propose**: if anything changed, push `bot/tailscale-version` (only `docker-images/tailscale/{Dockerfile,go.mod,go.sum,tags}`), open one pull request, dispatch `ci.yml` and `docker-images.yml image=tailscale` on the branch. A token-made push starts no workflow by itself.
5. **Pin**: if the digest of `docker.io/sudtanj/tailscale:<version on main>` differs from `scripts/opi/tailscale.image`, open `bot/tailscale-image` with that one file and dispatch `ci.yml`.

The job never edits `features.txt`. A release that adds a feature turns the pull request red until someone reads the list. No release-age delay: the owner asked to stay on latest and reviews each pull request. Auto-merge stays off. `dependabot.yml` ignores `golang` and `distroless/static-debian13`, which this job owns.

### Latency

| Hop | Time |
|---|---|
| Upstream release to pull request | up to 24 h (cron), minutes if dispatched by hand |
| Merge | the owner |
| Merge to published image | about 30 min of CI (estimate) |
| Published image to pin pull request | up to 24 h, minutes if dispatched |
| Merge, then `apply` | the owner |

Worst automated delay is about 49 h plus GitHub's cron lag. Acting on both pull requests the same day keeps SC-004 (7 days). Nothing reaches the Pi without the owner. A repository idle for 60 days has its cron disabled.

## Files

| Repo | File | Change |
|---|---|---|
| dilu | `bin/dilu-env` | passthrough (above) |
| dilu | `tests/run.sh` | cases for AC-022 |
| dilu | `README.md` | the flag, its risk, the old-image behaviour |
| infra | `docker-images/tailscale/*` | new |
| infra | `scripts/ci/image-inputs.sh` | validate and print `platforms` |
| infra | `scripts/ci/feiyi-pins.sh` | `check_platforms_text` beside `check_tags_text` |
| infra | `.github/workflows/docker-images.yml` | second platform in `build`, manifest in `publish` |
| infra | `tests/image-inputs.sh`, `tests/fixtures/image-inputs/*` | platform cases |
| infra | `tests/tailscale-image.sh` | new: text checks on the Dockerfile and pins |
| infra | `tests/repo.sh` | image rules; new workflow rules; golden and dispatch rules; constitution text |
| infra | `scripts/ci/tailscale-bump.sh`, `.github/workflows/tailscale-versions.yml`, `tests/tailscale-bump.sh` | new |
| infra | `scripts/ci/feiyi-io.sh` | `io_registry_digest` takes an optional repository |
| infra | `.github/dependabot.yml` | the two ignores |
| infra | `scripts/opi/tailscale.sh`, `scripts/opi/tailscale.image` | new |
| infra | `.github/workflows/opi-tailscale.yml`, `tests/golden/opi-tailscale.yml`, `tests/golden/tailscale.sh` | new |
| infra | `tests/opi-tailscale.sh` | new: stubbed script and job block |
| infra | all workflows with a dilu-runner digest, `tests/golden/opi-health.yml` | new digest |
| infra | `.specify/memory/constitution.md` (2.2.0), `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md` | second joined workflow, the container-less job, new files |

## Steps and order

S1 and S2 run in parallel. S3 needs S2 merged and one published image. S4 needs S2; S5 needs S1's released digest and S4. S6 needs S5 and one published image. Each step is its own pull request.

Every brief shares these constraints: public repository, so no secret, address, tailnet name, email, user name or private repository name in any file, commit or log; placeholders only. The planning VM is low on memory, so do not run docker, make, go or `tests/repo.sh` there; push and read CI. Commit with the trailer the lead gives you. Never dispatch `opi-tailscale.yml` or `opi-health.yml`.

### S1. dilu passthrough (repo `sudtanj/dilu`)

- **Goal**: `DILU_TAILNET_PASS_KEY=1` hands the OAuth secret to a joined command.
- **Files**: `bin/dilu-env`, `tests/run.sh`, `README.md`.
- **Do**: the four edits under Contracts. Write the tests first, next to the `ts-AC2` to `ts-AC4` cases, with the existing fake `bws` and `tailscale`.
- **Accept**: flag `1` with `DILU_TAILNET=1` gives the command the value and every echo of it prints `***`, on stdout, stderr and in shipped Loki bodies; `::add-mask::` is emitted on GitHub; no flag behaves as today (every existing test passes unchanged); flag without `DILU_TAILNET`, or any other value, exits 64 before `bws` runs; the command does not see the flag; `DILU_KEYS` without the key still fails as today; the join still uses the key.
- **Constraints**: no new dependency; keep `dilu-env` builtins only. After merge to `main`, report the new `dilu-runner` manifest digest to the lead.

### S2. Image and multi-platform CI

- **Goal**: build, test and publish `sudtanj/tailscale` for amd64 and arm64.
- **Files**: `docker-images/tailscale/*`, `scripts/ci/{image-inputs,feiyi-pins}.sh`, `.github/workflows/docker-images.yml`, `tests/{image-inputs,tailscale-image,repo}.sh`, fixtures, `.github/dependabot.yml`, `README.md`.
- **Do**: measure first. Copy the builder approach from `sudtanj/dilu` `Dockerfile` (stage `tsbuild`, `image/tailscale/go.mod`) with the tag list under Feature parity and no `netstack`. Copy `entrypoint/main.go` from `infrastructure-tools`. `smoke.sh` runs the image with `--read-only --tmpfs /tmp --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --security-opt no-new-privileges --device /dev/net/tun`, against a throwaway `headscale` pinned by digest and a second stock `tailscale` node on a private Docker network, and performs each row of the parity table. It also checks size (AC-001), idle memory (AC-002) and, via `docker export`, no shell, package manager or setuid file (AC-006). `tests/repo.sh` image rules gain: the arm64 build line, the `arm64.txt` handling, `imagetools create`, and a fixture for each mutation (arm64 push dropped, rejected entry still pushed, `--push` in `build`).
- **Accept**: AC-001, 002, 004, 005, 006, 007, 020. `gh-runner` and `feiyi` produce the same tags and commands as before.
- **Constraints**: `publish` runs no repository script but the login; `build` holds no secret; no cache; actions pinned by SHA; no `exit`, `break` or `return` inside the build loop.

### S3. Daily updates

- **Goal**: pull requests for new releases and for the Pi pin.
- **Files**: `scripts/ci/tailscale-bump.sh`, `.github/workflows/tailscale-versions.yml`, `tests/tailscale-bump.sh`, `scripts/ci/feiyi-io.sh`, `tests/repo.sh`, constitution (the container-less exception), `README.md`.
- **Do**: follow Daily updates. Model tests on `tests/feiyi-resolve.sh` and `tests/feiyi-propose.sh`: every tool behind an `io_*` stub. Skip step 5 while `scripts/opi/tailscale.image` does not exist.
- **Accept**: AC-021.
- **Constraints**: no secret, no auto-merge, no upstream code executed, only the listed paths pushed, `--force-with-lease` on bot branches.

### S4. dilu digest bump

- **Goal**: move every pin to the S1 digest.
- **Files**: each workflow with `dilu-runner@sha256`, `tests/golden/opi-health.yml`, `DILU_RUNNER` values.
- **Accept**: `tests/repo.sh` green; one digest everywhere. May be folded into S5.
- **Constraints**: digest change only.

### S5. Pi script

- **Goal**: an idempotent, self-reverting deploy script with `check` and `apply`.
- **Files**: `scripts/opi/tailscale.sh`, `tests/opi-tailscale.sh`.
- **Do**: port `opi-init-tailscale-docker.sh`. Keep: host takeover, identity recovery, IP forwarding and `rp_filter`, legacy iptables forward rules and unit, route approval, tags, IP pin, leftover removal, container flags and `GOMEMLIMIT`, log caps on SD. Drop: `OPI_TS_ATTACH`, `OPI_TS_MIGRATE=0`, image and memory overrides, host CLI hints that print node data. Add: the preflight codes, change record, rollback timer, `status`, `confirm`, `ip`. Deploy by the digest in `OPI_IN_IMAGE`. Replace every message with the fixed lines.
- **Accept**: AC-008 to 016 and 018 in stubbed tests, including a failure injected after each step of `change`.
- **Constraints**: builtins only in the test; no real identifier, examples included; secrets never in argv (API header from a mode 600 file, as upstream does); no `set -x`.

### S6. Workflow, pin and governance

- **Goal**: the dispatch-only workflow.
- **Files**: `.github/workflows/opi-tailscale.yml`, `tests/golden/{opi-tailscale.yml,tailscale.sh}`, `scripts/opi/tailscale.image`, `tests/{repo,opi-tailscale}.sh`, constitution 2.2.0, `plan-template.md`, `CLAUDE.md`, `README.md`.
- **Do**: follow the workflow contract. Take the digest from the S2 publish summary. `tests/repo.sh` allows the tailnet switch in exactly `opi-health.yml` and `opi-tailscale.yml`; asserts for the latter: only trigger `workflow_dispatch`, the job `if:`, the failing first step, the golden copies, the pin shape; and asserts no other workflow names `scripts/opi/tailscale.sh`. README gets the console and LAN restore steps (FR-019) and the hard rule.
- **Accept**: AC-017, 018, 023.
- **Constraints**: do not dispatch the workflow.

### Owner actions before the first dispatch

1. Stop `infrastructure-tools` publishing `sudtanj/tailscale` and deploying it to the Pi.
2. Give the CI OAuth client `auth_keys`, `devices:core` and `devices:routes`, owning `tag:ci` and the Pi's tags.
3. Confirm the policy lets `tag:ci` reach SSH on the current and requested address.
4. Keep console or LAN access ready, then say the Pi may be touched. Run `check` first.

## Test plan (qa)

| AC | Test | Where |
|---|---|---|
| 001 | binary size in the Dockerfile; unpacked and compressed size in `smoke.sh` (`docker save` + gzip) | `build`; arm64 binary by the Dockerfile check, arm64 image size from the published manifest |
| 002 | `smoke.sh` reads `docker stats` after 60 s logged out | `build` |
| 003 | owner measures before and after | live |
| 004 | Dockerfile `go version -m` and `features.txt` checks, both platforms; amd64 runs both names | `build` |
| 005 | `smoke.sh` with headscale | `build` |
| 006 | `smoke.sh` export listing and feature list | `build` |
| 007 | `tests/repo.sh` fixtures; anonymous manifest inspect in `publish` | CI, main |
| 008 | stubbed `check`: the write stubs record nothing | `tests/opi-tailscale.sh` |
| 009 | one case per preflight code; disk 199 and 200 MB; older, equal, newer | same |
| 010 | stubbed converged Pi: no restart, no key | same; live |
| 011 | daemon never ready, takeover and replace | same |
| 012 | fake timer at 299 s and 301 s | same |
| 013 | kill after each step, then run the rollback entry; reboot case | same; live once |
| 014 | API refuses; address held by another machine | same |
| 015 | second `apply` while pending; `confirm` racing `rollback` under the lock | same |
| 016 | sentinel secret, tags, routes and host names; grep the captured output with `[[` | same, script and job block |
| 017 | golden and trigger fixtures, third joined workflow | `tests/repo.sh` |
| 018 | missing, malformed and newline values in the job block | `tests/opi-tailscale.sh` |
| 019 | first `apply` | live |
| 020 | parity rows in `smoke.sh`; `tests/tailscale-image.sh` checks each `tailscale <sub>` named in `scripts/opi/*.sh` appears in `smoke.sh` | `build`, `test` |
| 021 | stubbed releases: same, newer, odd minor, prerelease, garbage, checksum failure, open pull request, pin drift | `tests/tailscale-bump.sh` |
| 022 | dilu cases | dilu CI |
| 023 | only the two named workflows join; both dispatch-only; `main` guard | `tests/repo.sh` |

Regression: `tests/*.sh` green, `opi-health` golden differs by the digest only, `docker images` on the S2 pull request builds all three folders.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Module fetch | checksum mismatch | Go | build or bump red | 021 |
| Feature list | upstream adds a feature | `features.txt` diff | red until reviewed | 004 |
| Minimal build | `up`, DNS or routes silently broken | smoke | nothing published | 005, 020 |
| arm64 build | compile failure | build loop | image not passed, no manifest | 007 |
| Publish | arm64 push or manifest create fails | exit status, digest check | run red, `sha-X` absent | 007 |
| Bump | stale bot branch, two open PRs | PR count check | red, no second PR | 021 |
| Preflight | disk full, no sshd password, lock on | codes | exit 10, nothing changed | 009 |
| Arm rollback | unit cannot be enabled | `systemctl is-enabled` | refuse before the change | 013 |
| Change | new daemon not ready | `wait_ready` | immediate rollback | 011 |
| Change | SSH drops | unit is detached | follow by `status` | 013 |
| Confirm | no route to the Pi | no `confirm` | timer rolls back | 012 |
| Confirm | arrives as the timer fires | `flock` and state check | one of the two wins, the other reports state | 015 |
| Rollback | old image gone, disk full | exit status | `rollback-failed`, state kept, README steps | 011 |
| IP step | API refuses or address taken | response code | keep the address, warn | 014 |
| Power loss | mid-change | enabled timer and marker | rollback after boot | 013 |
| Secrets | cut stream during transfer | `OPI_BEGIN` never seen | exit 90, nothing runs | 016 |

## Pre-mortem

1. **The Pi is unreachable after `apply`.** A missing feature or a kernel without the needed nftables support breaks networking that amd64 smoke cannot see. Prevented by: the Pi runs `docker run --rm IMAGE version` before any change, confirmation needs a fresh tailnet connection, the timer restores the old setup.
2. **Rollback itself fails** because the old image was pruned or the card filled. Prevented by: the previous image and container stay until `confirmed`, a 200 MB preflight, one saved copy of state.
3. **CI goes red forever on updates** because each minor release changes `features.txt`, and security patches queue behind it. Prevented by: patch releases keep the list; the pull request body names the difference. Watch SC-004.
4. **The two repositories fight over the Pi or the `sudtanj/tailscale` repository.** Prevented by: owner action 1, and this repository never pushes `latest`.
5. **A secret or address shows in a public log.** Prevented by: fixed output lines, the workflow's line filter, `dilu-env` masking, sentinel tests.

## Invariants (qa property tests)

1. `check` performs no write for any input.
2. For any failure point in `apply`, the end state is `confirmed` or `rolled-back` (or `rollback-failed` with the saved state present), with at most one `tailscaled` running.
3. A change record without a confirmation is rolled back; a confirmed one never is.
4. A second `apply` on a converged Pi changes nothing.
5. Every output line matches the fixed grammar for any input, including hostile API bodies.
6. No input secret appears in output, argv or a world-readable file.
7. The tag string equals `features.txt` on both platforms.
8. `sha-X` exists for this image only with both platforms in it.
9. No event but a dispatch on `main` reaches a `dilu-ssh` call in `opi-tailscale.yml`.
10. The bump job pushes only its listed paths, to `bot/` branches.

## Edge-case checklist

| Group | Answer |
|---|---|
| Inputs | Applies. Empty optional keys, malformed CIDR, tag, address, port, newline in a value, extra args (AC-009, 018). Unicode in names: rejected by the ASCII patterns. Truncated stream: `OPI_BEGIN` and the `main` guard. |
| State | Applies. First run, host takeover, existing container from the old image and old `ROOT` layout (same paths, so it migrates in place), crash after each step, rerun (AC-010, 011, 013). |
| Time and concurrency | Applies. 5 min monotonic deadline, job timeout 25 min, `curl` `-m` and `timeout` on docker calls, `opi-health` group, `flock` (AC-012, 015). Time zones N/A. |
| Resources | Applies. Disk preflight, capped logs, one saved state, image and memory limits (AC-001 to 003). Docker Hub or API down: refuse or warn before the change. The bot keeps two branches. |
| Permissions and trust | Applies. See Security assessment. |
| UI | One `choice` input. Other states N/A: there is no screen. |

## Infrastructure assessment (devops)

The lead handed me no devops assessment, so this is mine.

- `build` gains two compiles of Tailscale with no cache (constitution VII forbids one in image jobs). Expect several more minutes on a pull request that touches this folder. Other folders pay nothing.
- `publish` pushes two helper tags per release (`sha-X-amd64`, `sha-X-arm64`).
- One daily job of a few minutes. Docker Hub anonymous pulls are within limits.
- The Pi gains one timer unit and keeps one saved copy of state. No new host packages; `curl` and `flock` are required and checked.
- Required changes, folded into the steps: size measured before limits are trusted (S2), `timeout-minutes` on every new job, concurrency shared with `opi-health` (S6).

## Security assessment

The lead handed me none, so this is mine.

- **Root on the Pi.** The workflow's `main` guard stops mistakes. It does not stop someone who can push a branch: a new workflow there can read `BWS_ACCESS_TOKEN`, and that now reaches `sudo` on the Pi and an OAuth client with `devices:core`. Forks get no secrets. The owner accepted `apply` through CI; the README must state this reach. Putting the token in a `main`-only environment would close it and changes spec 021's single-secret decision.
- **The passthrough** widens nothing for a BWS token holder, who could already read the secret without `DILU_TAILNET`. It does put the secret in the command's variables, so only this workflow sets it.
- **SSH without a pinned host key** relies on the tailnet's peer identity (spec 021). The password goes to whichever device holds that address. Set `OPI_SSH_HOST_KEY`: with `sudo` behind the password, the pin is worth it.
- **Supply chain**: module checksums through `sum.golang.org`, images by digest, human merge, no upstream code in the job with write access. The `headscale` test image is a test-only dependency.
- **Image**: root in the container with `NET_ADMIN` and `NET_RAW` on the host network. It controls host networking by design.
- Required changes, folded in: stdin protocol that never executes the password line (S5), fixed output grammar (S5), `tests/repo.sh` guard on the flag and the workflow (S6).

## Rollback

| What | How |
|---|---|
| A bad change on the Pi | automatic within 5 min; else the README console steps |
| A bad published image | the Pi is pinned by digest; revert the pin file, dispatch `apply` |
| A downgrade on purpose | `apply` refuses an older version; follow the README console steps |
| Image workflow change | revert the pull request; other images never left the old path |
| Daily job | disable `tailscale versions` in Actions |
| Workflow | disable `opi-tailscale`; the Pi keeps running |
| dilu passthrough | pin the previous digest; the flag is ignored and `apply` cannot run |

## Rollout

S1 and S2 merge, then S3, then S4 to S6. Publishing starts with S2 and touches no device. The Pi changes only at the owner's first `apply`.

## Complexity tracking

| Addition | Why | Simpler option rejected |
|---|---|---|
| Container-less job in `tailscale-versions.yml` | needs git, gh, docker | dilu-runner has none |
| Second joined workflow | the deploy | by hand on the Pi: the owner asked for a workflow |
| Golden copy of a long script | it runs as root on the Pi | review without it lets a change slip in unnoticed |
| `headscale` test dependency | tests connectivity with no real tailnet | help-text checks cannot see broken routes |
| Uncached source builds | image jobs forbid caches | amend principle VII: not worth it for a weekly build |

## Open risks

- arm64 runs for the first time on the Pi.
- Size and memory limits are unmeasured targets. S2 measures; loosening one needs the owner.
- `100.100.100.100` stops answering on the Pi (see Feature parity).
- `NET_RAW` may be unneeded with raw disco omitted. S2 may try the smoke without it; keep it unless every check passes.
- `headscale` is not Tailscale's control server (AC-019 is the check).

## Owner choice still open

How the Pi takes a new image. The plan builds A.

| Option | What happens | Cost |
|---|---|---|
| **A. Manual workflow (recommended)** | you dispatch `apply` after merging the pin pull request | a security fix waits for you |
| B. Timer on the Pi | the Pi pulls a newly pinned digest and applies it alone | no outside confirmation, so the rollback cannot tell that the Pi is unreachable; the OAuth secret or a weaker apply path lives on the Pi |
| C. Scheduled `apply` from CI | excluded by your rule that only a run you start may touch the Pi | |
