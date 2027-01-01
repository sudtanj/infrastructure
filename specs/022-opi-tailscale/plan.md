# Implementation plan: minimal Tailscale image and manual Pi deploy

**Branch**: `opi-tailscale` | **Spec**: [spec.md](spec.md) | **Date**: 2026-12-31

Revised after the security, devops and critic reviews.

## Hard rule

Nobody dispatches `opi-tailscale.yml` until the owner says so. This covers the lead, engineers, qa and every agent, in `check` mode too. `opi-health` is outside this feature and no step here runs it. Pull request and push CI lint, unit test, build images, smoke test and run the script against stubs or against a throwaway control server on the CI runner itself. No automatic job contacts the Pi.

## Owner actions

| Action | Needed before |
|---|---|
| Enable "Allow GitHub Actions to create and approve pull requests" | S3 |
| Add `test`, `build` and `scope` as required checks in the `main` ruleset | S3 |
| Stop `infrastructure-tools` publishing and deploying `sudtanj/tailscale` | S3 |
| Give the CI OAuth client `auth_keys`, `devices:core` and `devices:routes`, owning `tag:ci` and the Pi's tags | first dispatch |
| Allow `tag:ci` to reach port 22 on the Pi in the tailnet policy | first dispatch |
| Make sure the Pi carries a tag listed in `OPI_TS_TAGS` (all of them without `OPI_TS_HOSTNAME`) | first dispatch |
| Have console or LAN access ready, then say the Pi may be touched | first dispatch |

## Settled by the owner

- The Pi takes a new image only through a manual `apply` run on `main`. No timer on the Pi and no scheduled deploy.
- The shared `BWS_ACCESS_TOKEN` reach is accepted and documented (see Security assessment). No environment-scoped token.

## Architecture

1. **Image** (`docker-images/tailscale/`): a Go builder on the build platform cross-compiles one combined `tailscaled`+`tailscale` binary and a small entrypoint. The final stage is distroless static, pinned by digest, `COPY` only, so arm64 needs no QEMU.
2. **Multi-arch in the existing workflow**: a `platforms` file in an image folder adds arm64. `publish` joins two pushed images into one manifest by digest and records the manifest digest.
3. **Updates**: a daily job proposes version and toolchain bumps, and a second pull request that moves the Pi's pin to a digest recorded by a publish run on `main`.
4. **Pi deploy**: a dispatch-only job asks the Tailscale API where the Pi is, then streams `scripts/opi/tailscale.sh` over `dilu-ssh`. Three phases (image, tags and routes, IP) each need their own confirmation, or a systemd timer reverts them.
5. **dilu**: an opt-in lets a joined step receive the OAuth secret.

### Alternatives rejected

| Alternative | Why not |
|---|---|
| QEMU build | slower, one more action, Go cross-compiles without it |
| Native arm64 runner matrix | matrix in `build`, merged artifacts, new guard rules |
| `buildx build --push` in `publish` | `publish` holds the token and must run no build code |
| `FROM scratch` | the owner asked for pinned, auto-bumped distroless |
| `featuretags --min --add` | drops upstream defaults the script may touch; the lead chose an explicit `--remove` list |
| Dependabot for the bumps | separate pull requests for module and toolchain, cannot move the pin |
| Pin from the `:version` tag | the tag is mutable |
| Second OAuth key in Bitwarden | the owner chose the dilu passthrough |
| Stubs as the only test of `apply` | they cannot show that systemd, Docker and the daemon behave |

## Feature parity

Sources: `infrastructure-tools` `bash-scripts/opi-init-tailscale-docker.sh`, `builder-tools/tailscale/{Dockerfile,entrypoint/main.go,docker-compose*.yml}`, and `scripts/opi/health.sh`. Feature names come from `feature/featuretags` at v1.106.7.

The build keeps upstream's defaults and removes an explicit list:

```text
featuretags --add=cli --remove=ace,acme,androidbin,androiddns,appconnectors,aws,bird,cachenetmap,capture,
cliconndiag,clientupdate,colorable,completion,completion_scripts,conn25,dbus,debug,debugeventbus,debugportmapper,
desktop_sessions,dnsresolvecache,doctor,drive,favorites,flashappliance,gro,identityfederation,iptables,kube,logtail,netlog,
netstack,networkmanager,outboundproxy,portlist,posture,qrcodes,relayserver,remoteconfig,resolved,serve,serviceclientprefs,
ssh,synology,syslog,syspolicy,systray,taildrop,tap,tpm,wakeonlan,webbrowser,webclient
```

(one argument, no line breaks). The list is closed under upstream's dependencies, so `featuretags` accepts it.

| Used by the script, compose or entrypoint | Feature | Smoke check |
|---|---|---|
| both command names in one binary | `cli` added | both run |
| `--config`, JSON `Version`, `Locked`, `AuthKey`, `ServerURL` (tests) | core | node logs in from a config written by the script |
| `Hostname`, `acceptDNS:false`, `acceptRoutes:false`, `RunSSHServer:false` | kept | `get` shows the values; `/etc/resolv.conf` unchanged |
| `AdvertiseRoutes`, `AdvertiseExitNode` | `advertiseroutes`, `advertiseexitnode` | second node uses the subnet route and exit node |
| DNS for exit node clients and names of this node | `dns`, `peerapiserver` | second node resolves a test name through the exit node, and the image node's name |
| `--port`, `TS_TAILSCALED_EXTRA_ARGS`, `--statedir`, `--socket` | core, `unixsocketidentity` | listens on the given port; non-root `set` refused |
| `--version` | core | `docker run --rm --network none --cap-drop ALL --read-only IMAGE --version` exits 0 |
| `tailscale version`, `ip -4`, `status`, `status --json --peers=false` | core, `health` | fields `BackendState`, `Self.ID`, `Self.Tags`, `Self.Online` |
| `tailscale up` (login hint) | `ipnbus` | logged out, prints a login URL within 20 s |
| `tailscale set`, `get advertise-routes` | core | exit 0, expected output |
| `tailscale lock status` | `tailnetlock` | exit 0 and reports the lock off |
| NAT traversal, relay | `udptransport`, `nattraversal`, `portmapper`, `listenrawdisco` | peers connect |
| kernel TUN, nftables (`TS_DEBUG_FIREWALL_MODE=nftables`) | `osrouter` | `tailscale0` and `ts-` chains exist |
| `use-exit-node`, `accept-routes` settings | `useexitnode`, `useroutes` | `set --accept-routes=false` exits 0 |
| `netcheck` | core | `netcheck --help` exits 0 |
| OAuth and device API | host `curl`, not the binary | n/a |
| `serve`, `funnel`, `ssh`, `cert`, `file`, `drive`, `web`, `update`, `debug`, userspace networking | not used, removed | feature list |

The review that added `tailnetlock` says the source script runs `tailscale lock status`. A search of the current source copy finds no such call. The feature stays and the Pi preflight uses the command, so the outcome is the same.

**One behaviour changes.** Upstream serves `100.100.100.100` through netstack, so on the Pi a lookup against that address stops answering. The host does not use it (`acceptDNS` is off). The script warns (`warn quad100-dns`) when a host container or `/etc/docker/daemon.json` points there. If the smoke DNS checks fail without netstack, take `netstack` off the remove list and amend FR-004.

## Files

| Step | Repo | Files |
|---|---|---|
| S1 | dilu | `bin/dilu-env`, `tests/run.sh`, `README.md` |
| S2 | infra | `docker-images/tailscale/*` (new), `scripts/ci/{image-inputs,feiyi-pins}.sh`, `.github/workflows/docker-images.yml`, `tests/{image-inputs,repo}.sh`, `tests/tailscale-image.sh` (new), fixtures, `README.md` |
| S3 | infra | `scripts/ci/tailscale-bump.sh`, `.github/workflows/tailscale-versions.yml`, `tests/tailscale-bump.sh` (new); `scripts/ci/feiyi-io.sh`, `.github/workflows/ci.yml` (`scope`), `tests/repo.sh`, constitution, `README.md` |
| S4 | infra | dilu-runner digest in every workflow and `tests/golden/opi-health.yml` |
| S5 | infra | `scripts/opi/tailscale.sh`, `tests/opi-tailscale.sh`, `tests/integration/opi-apply.sh` (new); `.github/workflows/ci.yml` (`opi-apply`), `tests/repo.sh`, constitution |
| S6 | infra | `.github/workflows/opi-tailscale.yml`, `tests/golden/{opi-tailscale.yml,tailscale.sh}`, `scripts/opi/tailscale.image` (new); `tests/{repo,opi-tailscale}.sh`, constitution, `plan-template.md`, `CLAUDE.md`, `README.md` |

## Steps

S1 and S2 run in parallel. S3 needs S2 merged, one publish and the first three owner actions. S4 needs S1 released. S5 needs S2. S6 needs S3, S4 and S5. Each step is its own pull request. Each step that amends the constitution bumps its minor version and the version string `tests/repo.sh` pins.

### S1. dilu passthrough (repo `sudtanj/dilu`)

**Goal**: a joined step can ask to receive the OAuth secret.

**Contract**: `DILU_TAILNET_PASS_KEY` is unset or empty (default), or `1`. `1` needs `DILU_TAILNET=1`; any other case exits 64 with `dilu-env: DILU_TAILNET_PASS_KEY needs DILU_TAILNET=1 and the value 1`, before `bws` runs. With `1`, the command gets `TAILSCALE_OAUTH_CLIENT_SECRET`, masked. `dilu-env` removes the flag from the command's variables.

**Changes in `bin/dilu-env`**:

- Parent section, beside `ts_opt=${DILU_TAILNET:-}`: read `pass_opt`, add the name to the `unset` list, validate.
- In the `if [[ -n $ts_opt ]]` block, after the key is validated and before `unset ts_key`: when `pass_opt`, `export TAILSCALE_OAUTH_CLIENT_SECRET=$ts_key` and append the name to `DILU_NAMES`.
- Run mode, the `::add-mask::` loop: skip `ts_key` only when `TAILSCALE_OAUTH_CLIENT_SECRET` is unset.
- Header comment. Dump mode stays as it is.

**Tests** (`tests/run.sh`, beside `ts-AC2` to `ts-AC4`, fake `bws` and `tailscale`): flag and join give the command the value; every echo prints `***` on stdout, stderr and in recorded Loki bodies; `::add-mask::` is emitted on GitHub; without the flag every existing test passes unchanged; flag without `DILU_TAILNET`, and values `0`, `true`, `yes`, exit 64; a Bitwarden secret named `DILU_TAILNET_PASS_KEY` does not turn the flag on; `DILU_KEYS` without the key fails as today; the command does not see the flag; the join still uses the key.

**Accept**: AC-022. README states the flag, that the command then holds a credential that can mint keys, and that an older image ignores the flag.

**Constraints**: public repository, no secrets or identifiers; bash builtins only in `dilu-env`; no docker, make or go on the planning VM. After the merge to `main`, report the new `dilu-runner` manifest digest.

### S2. Image and multi-platform CI

**Goal**: build, test, publish and record `docker.io/sudtanj/tailscale` for amd64 and arm64.

**Folder** `docker-images/tailscale/`:

| File | Content |
|---|---|
| `versions.env` | `TAILSCALE_VERSION`, `GO_VERSION`, `GOLANG_SHA256`, `DISTROLESS_SHA256` (hex digits without the `sha256:` prefix, which fits the existing grammar) |
| `Dockerfile` | `ARG`s before `FROM`; `golang:${GO_VERSION}-alpine@sha256:${GOLANG_SHA256}` on `$BUILDPLATFORM`; `gcr.io/distroless/static-debian13@sha256:${DISTROLESS_SHA256}` last. No literal version or digest. |
| `go.mod`, `go.sum` | wrapper module; no `replace` or `exclude` |
| `entrypoint/main.go` | copied from `infrastructure-tools` |
| `features.txt` | one line per upstream feature, `keep <name>` or `omit <name>`; the `omit` lines are the remove list above |
| `platforms` | `linux/arm64` |
| `tags` | the version, equal to `TAILSCALE_VERSION` |
| `smoke.sh`, `README.md` | |

**Build rules**:

- Start from stage `tsbuild` in the `sudtanj/dilu` `Dockerfile`.
- `ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOFLAGS="-mod=readonly -buildvcs=false"`. No `GOOS` or `GOARCH` in `ENV`, so `go run featuretags` runs on amd64.
- `go mod download` comes before `ARG TARGETOS TARGETARCH`.
- Read the feature names with `featuretags --list`; fail when they differ from the names in `features.txt`. Build the tags with `--add=cli --remove=<omit names>`.
- Compile with `CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -tags "$tags" -trimpath -ldflags "-s -w -X tailscale.com/version.longStamp=$V -X tailscale.com/version.shortStamp=$V"`, where `$V` is the module version and must equal `TAILSCALE_VERSION`.
- Fail when `go version -m` shows the wrong `GOARCH`, tags, `CGO_ENABLED`, `-trimpath` or version, or when the binary exceeds 17,000,000 bytes. This runs for both platforms.
- Final `ENV TS_NO_LOGS_NO_SUPPORT=true TS_DEBUG_FIREWALL_MODE=nftables HOME=/tmp XDG_CACHE_HOME=/tmp/.cache`.

**amd64 size decision (S2)**: with inlining the amd64 binary is 17,858,720 bytes with every feature above removed, over the 17,000,000 cap. Fitting it meant also removing features such as the TLS fallback roots and system proxy support, so amd64 alone is compiled with `-gcflags=all=-l`: 16,720,032 bytes, a margin of 279,968. arm64, which the Pi runs, keeps inlining (16,449,696 bytes).

**Image workflow**:

- `platforms` grammar: LF lines, each `linux/arm64`; anything else fails that image. `image-inputs.sh` validates it (`check_platforms_text`) and prints `platform linux/arm64`.
- `build`: tag `$name:smoke` as today and `$name:smoke-arm64` for the second platform, each `buildx build ... --load --provenance=false ... </dev/null`. No `break`, `return` or `exit` in the loop; a failure appends to `failed` and `continue`s. Check the arm64 image size with `docker create` plus `docker export <id> | wc -c` (at most 22,000,000).
- Artifact: `$name.tar`, `$name.arm64.tar`, `arm64.txt` with `name=imageID`. `publish` checks both IDs; a mismatch sends the image to `rejected.txt` and pushes nothing for it.
- `publish`, for a multi-platform image: push `sha-X-amd64` and `sha-X-arm64`; run `imagetools create -t name:sha-X name@sha256:A name@sha256:B`; require `imagetools inspect --raw` to list exactly two children, `linux/amd64` and `linux/arm64`. Extra tags are created from `name@sha256:<manifest>`, never pushed single-platform, under the existing head-of-`main` rule.
- Record: after the checks pass, write `<version> sha256:<manifest> <GITHUB_SHA>` to an artifact `tailscale-digest` (30 days) and to the step summary.

**Smoke** (`smoke.sh`, amd64): run the image with the Pi's flags: `--read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --security-opt no-new-privileges --device /dev/net/tun --memory 128m --memory-swap 128m -e GOMEMLIMIT=96MiB --pids-limit 64 --log-opt max-size=1m --log-opt max-file=1`. Control server: `headscale` pinned by digest with its embedded relay and an empty DERP URL list, so no public relay takes part. Second node: a stock `tailscale` image pinned by digest, on a private Docker network. Perform every row of the parity table, including the exact `--version` line. Check unpacked size at most 22,000,000 and `docker save | gzip` at most 9,000,000 (AC-001), resident memory at most 30 MiB after 60 s logged out, and a `docker export` listing with no shell, package manager or setuid file. S2 found that the checks also pass without `NET_RAW`; the owner keeps it (the Pi is behind CGNAT).

**Tests**:

- `tests/image-inputs.sh`: `platforms` present, absent, empty, wrong value, CRLF, no final newline.
- `tests/tailscale-image.sh`: no literal version or digest in the Dockerfile; `tags` equals `TAILSCALE_VERSION` equals the `go.mod` requirement; no `replace` or `exclude`; `GOOS` absent from `ENV`; each `tailscale <sub>` named in `scripts/opi/*.sh` appears in `smoke.sh`.
- `tests/repo.sh` fixtures: arm64 build line dropped; both builds tagged `$name:smoke` (collision); arm64 ID unchecked; rejected entry still pushed; single-platform push of the version tag; manifest created from tags; `--raw` check dropped; `--push` in `build`; `break`, `return`, `exit` in the loop; digest record missing.

**Accept**: AC-001, 002, 004, 005, 006, 007, 020. `gh-runner` and `feiyi` build and publish the same commands and tags as before. The pull request reports measured binary and image sizes per platform and idle memory, next to the current `infrastructure-tools` image measured the same way. That is a report, not a gate; the AC limits are gates, and loosening one needs the owner.

**Constraints**: public repository; `publish` runs no repository script but the login; `build` holds no secret; no build cache; actions pinned by SHA; do not run docker, make, go or `tests/repo.sh` on the planning VM, push and read CI.

### S3. Daily updates

**Goal**: pull requests for new releases and for the Pi pin.

**Workflow** `tailscale-versions.yml`: cron `43 4 * * *` and `workflow_dispatch`; `permissions: {}`; job `check` on `ubuntu-24.04`, `if: github.ref == 'refs/heads/main'`, `timeout-minutes: 20`, `contents`, `pull-requests`, `actions` write, no secret, no container, concurrency group `tailscale-versions`.

**Script** `scripts/ci/tailscale-bump.sh`: sources `feiyi-pins.sh` (`ver_cmp`) and `feiyi-io.sh` (`io_git`, `io_gh`, `io_fetch`, `io_gh_dispatch`); every other tool sits behind its own `io_*` function. `io_registry_digest` gains an optional repository argument.

1. Latest release of `tailscale/tailscale`: not draft, not prerelease, tag matching `^v1\.[0-9]+\.[0-9]+$` with an even minor, at or above the pin. Check the regex before the value reaches a shell word, `go get` or a pull request body.
2. Read the `go` directive of that version's `go.mod` from `proxy.golang.org`. Pick the newest stable Go patch at or above it, then its `golang:<v>-alpine` digest, and the current distroless digest.
3. In that Go image, with the S2 Go settings except `-mod=readonly` for this one command, start from an empty `go.mod` and run `go get tailscale.com/cmd/tailscaled@vX tailscale.com/cmd/featuretags@vX`. No upstream code runs.
4. Reject a resulting `go.mod` holding `replace` or `exclude`.
5. When anything changed, push `bot/tailscale-version` with only `versions.env`, `go.mod`, `go.sum`, `tags` (`--force-with-lease`), open one pull request, dispatch `ci.yml` and `docker-images.yml image=tailscale` on the branch.
6. **Pin**, only when `scripts/opi/tailscale.image` exists: take the newest successful `docker-images.yml` run on `main` (event `push` or `workflow_dispatch`) holding a `tailscale-digest` artifact for the version on `main`. Require the registry digest of that run's `sha-<12>` tag to equal the recorded one. When the pin differs, push `bot/tailscale-image` with that one line, `docker.io/sudtanj/tailscale:<version>@sha256:<digest>`, open one pull request whose body links the run, and dispatch `ci.yml`. The `:version` tag is never read for a digest.
7. When the version on `main` has no published tag (404) or no usable record, skip step 6 and dispatch `docker-images.yml image=tailscale` on `main`. When an earlier dispatch on the same head already finished and it is still missing, end red.
8. When creating a pull request fails (the repository setting is off), keep the pushed branch, dispatch the checks, write the compare URL to the step summary and end red.

The job never merges, never calls a merge API and never edits `features.txt` or a Dockerfile. A release that adds or renames a feature turns the pull request red; a person then opens a pull request from another branch with the bump and the new `features.txt` line.

**`ci.yml` `scope` job**: for `bot/tailscale-version`, the changed files are a non-empty subset of the four bump files; for `bot/tailscale-image`, exactly the pin file. The file lists stay inline.

**Tests** (`tests/tailscale-bump.sh`, all `io_*` stubbed, modelled on `tests/feiyi-resolve.sh` and `tests/feiyi-propose.sh`): same, newer, older release; odd minor; prerelease; tag with shell metacharacters; Go image chosen before `go get` (call order); `go get` checksum failure pushes no version branch (the pin step still runs); `replace` or `exclude` rejected; open pull request updated, two open pull requests red; PR creation refused gives URL and red; 404 then second run red; artifact missing; registry digest disagreeing with the record; pin line format; `io_gh_pr_merge_auto` stubbed to fail the test and never called, and no `pr merge`, `--auto` or merge endpoint in the script or workflow. `tests/repo.sh`: workflow shape (triggers, permissions, no secret, no container), the two `scope` branches with a mutation each.

**Accept**: AC-021, 032.

**Constraints**: public repository; no secret; no auto-merge; do not run docker, make, go or `tests/repo.sh` on the planning VM. Constitution: add this job to the container-less exception.

### S4. dilu-runner digest bump (own pull request)

**Goal**: every pin moves to the S1 digest.

**Files**: each `dilu-runner@sha256` and `DILU_RUNNER` value in `.github/workflows/`, `tests/golden/opi-health.yml`, fixtures that name the real digest.

**Tests**: `tests/repo.sh` green in CI (one digest everywhere, golden matches).

**Accept**: the diff changes digests only. **Constraints**: do not dispatch `opi-health` or anything else that reaches a device.

### S5. Pi script and a real `apply` in CI

**Goal**: an idempotent, self-reverting deploy script, proven with systemd and Docker.

**Start from** `infrastructure-tools` `opi-init-tailscale-docker.sh`. Keep: host takeover, identity recovery, IP forwarding and `rp_filter`, the legacy iptables forward rules and unit, route approval, tags, IP pin, leftover removal, container flags, log caps on SD, `OPI_TS_EXIT_NODE`, `OPI_TS_PORT`, and the `/usr/local/bin/tailscale` wrapper. Drop: `OPI_TS_ATTACH`, `OPI_TS_MIGRATE=0`, image and memory overrides, every message that prints node data.

**Modes**: `bash -s -- MODE [CHANGE_ID] CLIENT_ADDR`, `MODE` one of `check`, `apply`, `status`, `confirm`, `settings`, `ip`. Units run `run.sh change` and `run.sh rollback`.

**Inputs**: exactly these names, each re-validated on the Pi: `OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET` (`apply`, `settings`, `ip` only), `OPI_IN_OPI_TS_TAGS`, `OPI_IN_OPI_TS_IP`, `OPI_IN_OPI_TS_ROUTES`, `OPI_IN_OPI_TS_HOSTNAME`, `OPI_IN_OPI_TS_TAILSCALED_EXTRA_ARGS`, `OPI_IN_OPI_TS_EXIT_NODE`, `OPI_IN_OPI_TS_PORT`, `OPI_IN_IMAGE`, `OPI_IN_VERSION`. Node IDs read from the API or daemon must match `^[A-Za-z0-9]{1,32}$`. Extra arguments: `--port <n>`, `--port=<n>`, `--verbose=<n>` only.

**Output**: every line matches one of these, and nothing else is printed:

```text
^opi-tailscale: preflight pass$
^opi-tailscale: preflight fail (arch|tools|systemd|tun|docker|cgroup|disk|image|version|downgrade|sshd|tailnet-lock|extra-args|rollback-failed)$
^opi-tailscale: preflight fail input (TAILSCALE_OAUTH_CLIENT_SECRET|OPI_TS_TAGS|OPI_TS_IP|OPI_TS_ROUTES|OPI_TS_HOSTNAME|OPI_TS_TAILSCALED_EXTRA_ARGS|OPI_TS_EXIT_NODE|OPI_TS_PORT|IMAGE|VERSION|CLIENT_ADDR)$
^opi-tailscale: change (none|takeover|replace|settings|ip)$
^opi-tailscale: version (deployed|target) ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|unknown)$
^opi-tailscale: state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?$
^opi-tailscale: warn (serve-configured|ssh-enabled|quad100-dns|untagged-node|routes-not-approved|ip-refused|ip-taken|api-failed|settings-not-applied)$
^opi-tailscale: node [A-Za-z0-9]{1,32}$
```

The `node` line comes from `status` only. The workflow reads it and never prints it.

Exit: 0 success, 1 when `apply` on a converged node could not reapply its kernel settings or firewall rules (`warn settings-not-applied`), 10 preflight refusal, 11 rolled back, 12 rollback failed, 13 busy.

**Preflight**: `uname -m` is `aarch64`; `curl`, `flock`, `nft`, `sshd` present; systemd; TUN; Docker answers and reports a memory limit capability; 200 MB free on both Docker's data root and `/var/lib` (199 fails); no `rollback-failed` record (`fail rollback-failed` blocks a new `apply`); inputs valid; `sshd -T -C user=$SUDO_USER,host=<client>,addr=<client>` reports `passwordauthentication yes`; `tailscale lock status` on the running daemon succeeds (error means fail), and when the lock is on, a saved identity exists; the target is not older than the deployed version, except the one digest confirmed before the current one. `check` uses `docker manifest inspect` for the image, pulls nothing and writes nothing.

**Before the change**: pull by digest, then run exactly `docker run --rm --network none --cap-drop ALL --read-only <image> --version` and require the first line to equal `OPI_IN_VERSION`. On a host install, record Serve and Tailscale SSH settings and print `warn serve-configured` or `warn ssh-enabled`. The new config writes `"RunSSHServer": false`. Pull and checks happen before the timer is armed.

**Phases**: `apply` changes the image or takes over the host. `settings` changes tags and approved routes, after the image change is `confirmed`. `ip` changes the address, after `settings`. Each phase has its own change ID (16 hex), saved state, timer and `confirm <id>`. `settings` records the old tags and routes first and refuses to tag a node that has none (`warn untagged-node`). `ip` records the old address.

**State** in `/var/lib/tailscale-docker` (mode 700): `change/{id,phase,state,prev,tailscaled.state.prev,tailscaled.json.prev,settings.prev,env}` and `confirmed` (the last two confirmed digests).

- `env` holds the OAuth secret, mode 600. It is deleted in every terminal state (`confirmed`, `rolled-back`, `rollback-failed`), and at boot after the boot rollback. No secret appears in `declare -f` output, unit files, `systemd-run` arguments or process arguments; API headers come from a mode 600 file.
- `tailscaled.state.prev` is deleted at `confirmed`.

**Units**: the change unit has `RuntimeMaxSec=280`. `opi-tailscale-rollback.timer` has `OnActiveSec=300` (monotonic). `opi-tailscale-boot.service` is enabled while a change is pending and rolls back at boot. Arming failure refuses the change.

- `rollback`: if `state` is `confirmed`, exit. Stop the change unit, take the `flock`, read `state` again, then restore. It never needs the new image.
  When the state turns pending while it waits for the lock, it leaves the new change and its units alone.
  It writes the old tags and routes back first, and compares them with the current ones only when that write fails.
- `confirm <id>`: take the `flock`, require a matching ID and `awaiting-confirm`, write `state.tmp`, `sync`, rename to `state`, `sync`, then disable the timer and boot unit, delete `env` and `tailscaled.state.prev`, and remove `sudtanj/tailscale` images other than the current and previous confirmed ones.
- Before `awaiting-confirm`: daemon ready, `tailscale0` present, the `ts-` nft chains present, forwarding sysctls set, `tailscale get advertise-routes` equal to the request. Otherwise roll back now.
- A second `apply` while a change is pending prints `state <state> change <id>` and exits 13.

**Code shape**: every device command sits in an `io_*` function. Top level holds definitions and, last, `if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then main "$@" </dev/null; fi`, which runs under `bash -s` and stays quiet when sourced. `apply` writes `run.sh` from `declare -f` and `declare -p` of constants. `control_url`, `image_re` and `confirm_secs` are variables the CI harness overrides.

**Stub tests** (`tests/opi-tailscale.sh`, builtins only): `check` performs no write; one case per preflight code, disk 199 and 200 MB, older, equal, newer, previous confirmed digest; converged Pi restarts nothing and mints no key; daemon never ready (takeover and replace); timer at 299 s and 301 s; a failure injected after each step of `change`; boot rollback; `rollback` against a stuck change unit (unit stopped before the lock); confirm order (rename and `sync` before timer disable); confirm with a wrong ID; second `apply` busy; successful IP change with its own confirm, and its rollback; tags and IP restored; untagged node refused; API refusal and address taken; Serve and SSH warnings; `quad100-dns` warning; `sshd -T -C` yes and no; `env` gone in every terminal state; sentinel secret, host, tag and route values never in output or argv; hostile command output (newlines, `::add-mask::`, `##[`, very long lines) yields only grammar lines; the exact `docker run` flags of the daemon and the pre-change check; the script run through `bash -s` executes `main`.

**CI job** `opi-apply` in `ci.yml`: bare `ubuntu-24.04`, `permissions: contents: read`, no secret, `timeout-minutes: 20`. `tests/integration/opi-apply.sh` (outside `tests/*.sh`, which run in dilu-runner):

- builds the image from the checkout, starts a local registry and `headscale`, installs `tailscaled` from Tailscale's apt repository;
- overrides only `io_arch`, `control_url`, `image_re`, the `io_api_*` functions (translated to `headscale` commands) and `confirm_secs`;
- runs the real script's `apply`: takeover from the apt `tailscaled` then `confirm`; a missed confirm ending in rollback; a new container that fails, ending in rollback;
- runs `systemd-analyze verify` on every generated unit, and lets the units execute the generated `run.sh`.

It runs on the CI runner and never touches the Pi.

**Constitution exception** (add in this step): job `opi-apply` of `ci.yml` runs without a job container because it needs systemd and a Docker daemon. It holds no secret, has `contents: read`, joins no real tailnet and reaches no device. `tests/repo.sh` enforces each point and allows this job name only.

**Accept**: AC-008 to 016, 018, 024 to 029, 031, 033.

**Constraints**: public repository, placeholders only, no `set -x`, secrets never in argv; do not run docker, make, go, `tests/repo.sh` or the integration harness on the planning VM.

### S6. Workflow, pin and governance

**Goal**: the dispatch-only workflow.

**Workflow** `opi-tailscale.yml`, shaped like `opi-health.yml` (same container options, `shell: dilu-env`, cleanup step, `concurrency: opi-health`), with the S4 digest:

- `on:` `workflow_dispatch` only; one `choice` input `mode`: `check` (default), `apply`.
- Job `if: github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && github.actor == github.repository_owner && github.triggering_actor == github.repository_owner`.
- First step, no `if:` or `continue-on-error`, testing the same four conditions from variables set in `env:`. Bot tokens with `actions: write` therefore cannot deploy.
- `inputs.mode` enters through `env: OPI_MODE:` and a `case` allowlist. No `${{ inputs.` inside `run:`.
- `timeout-minutes: 45` (worst case: three 300 s pull attempts, the 120 s version check and three 8-minute waits come to about 41 minutes; a shorter limit would cancel a slow `apply` halfway), `DILU_TAILNET: "1"`, `DILU_TAILNET_PASS_KEY: "1"`, `DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP? OPI_TS_ROUTES? OPI_TS_HOSTNAME? OPI_TS_TAILSCALED_EXTRA_ARGS? OPI_TS_EXIT_NODE? OPI_TS_PORT? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"`.
- Secret handling: copy it to an unexported variable and `unset TAILSCALE_OAUTH_CLIENT_SECRET` at once, so no `dilu-ssh` or other child inherits it. It goes on stdin for `apply`, `settings` and `ip`, never for `check`, `status` or `confirm`.
- Pin: `scripts/opi/tailscale.image` must match `^docker\.io/sudtanj/tailscale:(1\.[0-9]+\.[0-9]+)@sha256:[0-9a-f]{64}$`; the group is `OPI_IN_VERSION`.
- Values holding a newline are refused, naming the key.

**Find the Pi before any SSH**: get an API token with the OAuth client and list devices, using `/usr/local/libexec/dilu/curl` (the image's only HTTP client; justified below). Match `OPI_TS_HOSTNAME` plus at least one tag of `OPI_TS_TAGS` when the hostname is set, else all of `OPI_TS_TAGS`: any device can claim a hostname, and only a tag owner can tag one. So the Pi must carry an owned tag before the first run. Require exactly one match, authorized, with key expiry disabled or in the future. Remember its node ID. SSH only to that device's current Tailscale IPv4. With `OPI_SSH_HOST_KEY` set, pin it. Contact a requested `OPI_TS_IP` only after the `ip` phase returned `change ip`, and only when the API shows the same node ID holding it. Every reconnect re-queries the API and requires the same node ID, with one exception for identity recovery during `apply`:

- When two devices match on a later lookup, take the connected one: the replaced machine stays listed, offline. Two matches at the first lookup stop the job.
- A new node ID counts only when `status` on that device prints `node <ID>` with the same ID and a state line with this run's change ID. Until then the job sends it that one connection and nothing else, and after it the node ID is fixed again.
- Recovery can leave the node holding `OPI_TS_IP`. The workflow may contact it there only under the same confirmation.

**Transport**: first a connection running `sudo -k -S -p '' true` with only the password on stdin; a non-zero status ends the job, so a wrong password never makes `sudo` read later lines as passwords. Then, on stdin: password, one `OPI_IN_NAME=value` line per input, `OPI_BEGIN`, the script. Remote command:

```bash
sudo -k -S -p '' bash -c 'c=$1; while IFS= read -r l; do case $l in OPI_BEGIN) exec bash -s -- MODE "$c";; NAME_PATTERNS) export "$l";; esac; done; exit 90' _ "${SSH_CONNECTION%% *}"
```

`NAME_PATTERNS` is the literal alternation of the ten input names followed by `=*`. A password line that `sudo` left unread matches none and is dropped. `MODE` and the change ID are literals the workflow validated.

**Flow**: the workflow prints only grammar lines from S5, with ` change <id>` cut from `state` lines. Stderr passes through only for lines matching `^dilu-ssh: error\[(usage|auth|hostkey|tunnel|ssh|status|lost|internal)\]: [A-Za-z0-9_ ,;-]{1,100}$`. For `apply`: run `apply`; every 10 s for at most 8 minutes, over a new connection, run `status`; on `awaiting-confirm` run `confirm <id>`. Then `settings` and `ip` when needed, the same way. Green only when each started phase read `confirmed`. Exit 13 ends red without confirming. `settings` or `ip` ending with `change none` after `warn api-failed` or `warn ip-taken` ends red, and so does `settings` returning `change replace`. An `ip` phase that printed `warn ip-refused` ends red after its confirmation.

Between phases the workflow tries the device list three times, 5 s apart, before it ends red.

**Tests**: `tests/opi-tailscale.sh` runs the job block against stubs (the curl path is replaced by a function of that name): zero, two, unauthorized and expired devices stop before any SSH; address taken from the API; `OPI_TS_IP` untouched before the `ip` phase and when another node holds it; secret absent from `check` stdin and from the `dilu-ssh` stub's variables; wrong sudo password stops after one connection; wrong actor or ref fails; bad mode; newline value; malformed pin; hostile remote output and stderr; the reader command with an unread password line. `tests/repo.sh`: golden copies of workflow and script; only trigger `workflow_dispatch`; the four-part `if:` and first step, one mutation each; no `${{ inputs.` in `run:`; `check_tailnet_name` allows exactly `opi-health.yml` and this file; this file refuses the old dilu-runner digests; no other workflow names `scripts/opi/tailscale.sh` outside `ci.yml`'s `opi-apply`; the pin shape.

**Pin**: take the line from the newest S2 publish record.

**Docs**: README covers the workflow, the hard rule, console and LAN restore steps, the reach of `BWS_ACCESS_TOKEN` (branch writers can reach `sudo` on the Pi and the OAuth client), a narrow tailnet ACL for `tag:ci`, limiting password SSH to Tailscale sources with sshd `Match Address 100.64.0.0/10,fd7a:115c:a1e0::/48`, and rolling back a bad release: disable `tailscale versions` or revert the bump before restoring the older pin. Constitution, `plan-template.md` and `CLAUDE.md` name the second joined workflow.

**Accept**: AC-017, 018, 023, 030, 034.

**Constraints**: public repository; never dispatch `opi-tailscale` or `opi-health`; do not run docker, make, go or `tests/repo.sh` on the planning VM.

## Latency

| Hop | Time |
|---|---|
| Upstream release to pull request | up to 24 h, minutes if dispatched |
| Merge | owner |
| Merge to published image | about 30 min (estimate) |
| Published image to pin pull request | up to 24 h, minutes if dispatched |
| Merge, then `apply` | owner |

Worst automated delay is about 49 h plus cron lag. Nothing reaches the Pi without the owner. GitHub disables cron after 60 idle days.

## Test plan (qa)

| AC | Test | Step |
|---|---|---|
| 001, 002, 004, 005, 006, 020 | Dockerfile checks and `smoke.sh` | S2 |
| 003, 019 | owner measures and runs | live |
| 007 | `tests/repo.sh` fixtures, `--raw` check, anonymous inspect | S2 |
| 008 to 016, 024 to 029, 033 | `tests/opi-tailscale.sh`; 011 to 013 also in `opi-apply` | S5 |
| 017, 023, 030 | `tests/repo.sh` fixtures | S6 |
| 018, 034 | stubbed job block | S6 |
| 021, 032 | `tests/tailscale-bump.sh` | S3 |
| 022 | dilu cases | S1 |
| 031 | `opi-apply` | S5 |

Regression: `tests/*.sh` green; `opi-health` golden differs by the digest only; the image workflow builds all three folders.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Module fetch | checksum mismatch | Go | red, nothing pushed | 021 |
| Feature list | upstream adds a feature | `features.txt` | red until a person edits it | 004 |
| arm64 build or push | compile, ID or push failure | loop, ID check, `--raw` | no manifest, no record | 007 |
| Pin | record or registry disagree | digest compare | red, no pin PR | 032 |
| PR creation | setting off | API error | URL in summary, red | 021 |
| Find the Pi | zero or several devices | API | red before SSH | 034 |
| sudo | wrong password | probe connection | red, no values sent | 018 |
| Preflight | disk, arch, sshd, lock, old failure | codes | exit 10, nothing changed | 009 |
| Change | daemon not ready, unit hangs | checks, `RuntimeMaxSec` | rollback | 011 |
| Confirm | no route | no `confirm` | timer rolls back | 012 |
| Confirm vs timer | both at once | `flock`, state re-read | one wins | 015 |
| Rollback | old image gone, disk full | exit status | `rollback-failed`, state kept, later `apply` refused | 011 |
| Settings or IP | new tags or address cut CI off | no `confirm` | old tags, routes or address restored | 025 |
| Power loss | mid-change | boot unit | rollback after boot | 013 |

## Pre-mortem

1. **The Pi is unreachable after `apply`** (kernel or nftables difference amd64 cannot show). Prevented by the pre-change run of the image on the Pi, the local network checks, the fresh-connection confirm and the timer.
2. **Rollback fails** (image pruned, card full). Prevented by keeping two confirmed images, two disk preflights and blocking the next `apply`.
3. **Updates stall** (bot cannot open a PR, feature list red, cron disabled). Prevented by owner actions, a red run for each case and SC-004.
4. **The two repositories overwrite each other.** Prevented by the owner action before S3 and a pin taken from this repository's publish record.
5. **A secret or address leaks** into a public log or to the wrong device. Prevented by the output grammar, API device resolution, the secret staying out of `check`, and sentinel tests.

## Invariants (property tests)

1. `check` writes nothing.
2. Every failure point ends `confirmed`, `rolled-back`, or `rollback-failed` with state kept, with at most one `tailscaled`.
3. An unconfirmed change is rolled back; a confirmed one never is.
4. A second `apply` on a converged Pi changes nothing.
5. Every printed line matches the grammar for any input.
6. No secret reaches output, argv, a unit file or a world-readable file, and none remains after a terminal state.
7. Feature tags follow `features.txt` on both platforms.
8. The version tag and `sha-X` never point at a single platform.
9. No SSH happens without exactly one authorized matching device.
10. Only a dispatch on `main` by the owner reaches a `dilu-ssh` call.
11. The bump job pushes only its listed files and never merges.

## Edge-case checklist

| Group | Answer |
|---|---|
| Inputs | Applies. Empty optional keys, malformed CIDR, tag, address, port, newline, extra args, hostile output (AC-009, 016, 018). Non-ASCII names fail the ASCII patterns. Cut stream: `OPI_BEGIN` and the `main` guard. |
| State | Applies. First run, takeover, the old image with the same paths, crash after each step, rerun, earlier `rollback-failed` (AC-010, 011, 013, 027). |
| Time and concurrency | Applies. 300 s monotonic deadline, 280 s unit budget, job timeouts, `curl` and docker timeouts, `opi-health` group, `flock`, change ID. Device key expiry compared in UTC. |
| Resources | Applies. Disk on two filesystems, memory limit, capped logs, two kept images, one saved state, API or Docker Hub down (refuse before the change). |
| Permissions and trust | Applies. See Security assessment. |
| UI | One `choice` input. No screen. |

## Infrastructure assessment (devops)

Findings from the devops review, applied above.

- Rollback for a bad newer release: the previous confirmed digest is accepted (S5).
- Distinct image tags per platform, Go cross settings on the build line only, manifest verification (S2).
- Pull request creation needs the repository setting; a fallback ends red with a URL (S3).
- Rollback stops the change unit first; confirm is durable before the timer stops (S5).
- Cost: `build` compiles Tailscale twice without a cache; `opi-apply` adds an image build and a few minutes to every CI run, because `tests` never skip (constitution VII: this is the price of testing `apply` for real).

## Security assessment

Findings from the security review, applied above.

- **Accepted reach (owner decision).** Anyone who can push a branch can add a workflow that reads `BWS_ACCESS_TOKEN`, and so reach the Pi with `sudo` and use an OAuth client with `devices:core` and `devices:routes`. The `main` and actor guards stop mistakes and bot tokens, not that person. Forks get no secrets. The README says this.
- **No host key.** The owner has no `OPI_SSH_HOST_KEY` and uses the existing keys only. The address comes from the control plane: one authorized, unexpired device that carries the Pi's tag (and its hostname when set), rechecked by node ID. Whoever controls the tailnet is trusted. Setting the key later adds a pin with no code change.
- The OAuth secret reaches the Pi only for changing phases, and is deleted in every terminal state.
- **Accepted risk.** Checking a new node ID costs one `status` connection, so the `sudo` password reaches that device before its ID is confirmed. It has already passed the tag match (and the hostname match when set), authorization and expiry checks, so only someone who can tag a device can receive it. Such a node is not adopted: it must report the run's change ID, and the workflow strips change IDs from every line it prints, so the public log does not give one away.
- Bot pull requests cannot edit a Dockerfile or workflow (`scope`), once `scope` is a required check (owner action).
- The pin comes from a publish run on `main`, checked against the registry.
- The image runs as root with `NET_ADMIN` and `NET_RAW` on the host network, by design.

## Rollback

| What | How |
|---|---|
| Bad change on the Pi | automatic within 5 minutes, else README console steps |
| Bad newer release, already confirmed | disable `tailscale versions` or revert the bump, restore the previous pin, `apply` (the previous confirmed digest is allowed) |
| Image workflow | revert; other images never left the old path |
| Daily job, workflow | disable in Actions; the Pi keeps running |
| dilu passthrough | pin the previous digest; `apply` then cannot start |

## Complexity tracking

| Addition | Why | Simpler option rejected |
|---|---|---|
| Container-less jobs `tailscale-versions/check` and `ci/opi-apply` | git, gh, Docker, systemd | dilu-runner has none |
| dilu's private `curl` path in the workflow | the device API needs HTTP and the image has no client on `PATH` | SSH to an unverified address (security review) |
| Second joined workflow | the deploy | the owner asked for it |
| Golden copy of the script | runs as root on the Pi | a change could slip in unnoticed |
| `headscale` test dependency | tests with no real tailnet | help output cannot show broken routing |
| Uncached source builds | image jobs forbid caches | amending principle VII is not worth it |

## Open risks

- arm64 runs for the first time on the Pi.
- The 17,000,000 byte cap is unmeasured with upstream defaults kept. If S2 exceeds it, first add features the parity table does not use to the remove list; loosening the cap needs the owner.
- `100.100.100.100` stops answering on the Pi.
- The workflow depends on an internal path of `dilu-runner`; a dilu change could move it. `ci.yml` should check it exists, next to the `dilu-ssh` check (S6).
- The owner action lists `test`, `build` and `scope` as required. `opi-apply` is not on that list, so a red run does not block a merge. Adding it is a one-line ruleset change.
- `headscale` is not Tailscale's control server, and CI stubs the device API (AC-019 is the check).
