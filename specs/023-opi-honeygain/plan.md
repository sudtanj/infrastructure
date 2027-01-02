# Implementation Plan: Honeygain on the Orange Pi, built here and deployed by hand

**Branch**: `opi-honeygain-plan` | **Date**: 2027-01-01 | **Spec**: [spec.md](spec.md) | **Tasks**: [tasks.md](tasks.md)

Status: revised after the security, devops and critic reviews (see Infrastructure assessment, Threat model and Critic review). Research, data model and contracts live in this file, as in spec 022.

## Hard rules

1. Nobody dispatches `opi-honeygain.yml` until the owner says so, in `check` mode too. No agent contacts the Pi.
2. Pull request and push CI never contacts the Pi and never uses the Honeygain account.
3. No tracked file, log, summary, artifact or error message holds the email, password, device name or suffix, device ID, an owner address or a tailnet name.
4. Nobody runs the first `apply` until the owner actions under Rollout are done.

## Where the spec text changed with this plan

| # | Change | Where | Why |
|---|---|---|---|
| D1 | `94.140.14.15` and `94.140.15.16` | FR-012, AC-022 | The [AdGuard public DNS page](https://adguard-dns.io/en/public-dns.html) names this pair for Family Protection. |
| D3 | Allow-list entry for the two scripts and their golden copies; test files build private addresses from fragments | FR-020 | The golden copy holds the same bytes. |
| D4 | The version is the image label `org.opencontainers.image.version` | AC-009 | Nobody has found a version flag in the client. |
| D5 | A restored deployment runs under the new lock and the supervisor | AC-019 | Its old lock lets it reach the Pi, the home network, the tailnet and DoH. |
| D6 | Drop all traffic to listed DoH resolvers | AC-023, FR-013 | Covers DoQ and alternate ports. |
| D7 | Refuse a Pi whose public route is the tailnet interface | AC-009, edge cases | A deployment there would run with no network. |
| D8 | All IPv6 and TCP 25 dropped, also after address rewrites | AC-024, FR-014 | Neither is needed; SMTP invites abuse of the home address. |
| D9 | The state volume stays in place, never copied or restored | FR-003, FR-007, AC-019 | Root copying a tree the container controls costs more than it protects. |
| D10 | No update pull requests and no pin files: publish moves `current`, the Pi workflows deploy it by digest (owner decision) | AC-005, AC-009, AC-033 to AC-035, FR-001, FR-019 | Actions may not create pull requests. |
| D11 | One shared network `earn-net` for all bandwidth-sharing apps; lock and checks in `earn-net.sh`; Honeygain moves off its own network (owner decision) | AC-019, AC-039 to AC-042, FR-003, FR-015, FR-020 to FR-023 | Later apps join without a second lock. |

One difference needs no spec edit: FR-020 asks for one change set, and the plan makes one constitution amendment (2.5.0) in S1, with each later step adding its own `tests/repo.sh` rules.

## Summary

Build `sudtanj/honeygain` here from the official client's three files on `distroless/static`, publish it for arm64 and amd64, and let a daily job rebuild it when upstream or a base changes. The Pi workflows deploy the newest published digest. Deploy it with `scripts/opi/honeygain.sh`, an idempotent, self-reverting script modelled on `scripts/opi/tailscale.sh`, from a dispatch-only workflow. All bandwidth-sharing apps will share one network, `earn-net`, and its nftables lock; Honeygain is the first. A systemd supervisor starts the container and watches it.

## Technical Context

- **Execution Environment**: `docker.io/sudtanj/dilu-runner` by digest. Exceptions: the image jobs (now three), the daily update job and the new CI apply job run on bare hosted runners. The Pi script uses the Pi's own tools.
- **Language**: bash 5.3 builtins in CI; bash on the Pi; one Dockerfile.
- **Secrets**: `HONEYGAIN_EMAIL`, `HONEYGAIN_PASSWORD`, `HONEYGAIN_DEVICE?`, and spec 022's `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_TS_HOSTNAME?`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD`, `OPI_SSH_PORT?`, `OPI_SSH_HOST_KEY?`.
- **Dependencies**: Docker, systemd, `nft`, `ip`, `flock`, `od`, `cp` on the Pi. One new action, `docker/setup-qemu-action`, pinned by SHA.
- **Storage**: `/var/lib/honeygain-deploy` (mode 700) and the `honeygain-data` volume, left in place.
- **Testing**: `tests/*.sh` in dilu-runner; `docker-images/honeygain/smoke.sh` in the image job; `tests/integration/honeygain-apply.sh` on a hosted runner.
- **Target**: Orange Pi Zero 3, `aarch64`, SD card.
- **Constraints**: container 0.25 CPU, 64 MiB, 64 processes; 5 minute confirm window; planning machine runs no docker, make, go or heavy tests.
- **Scale**: one device, one container.

## Constitution Check

| Gate | Result |
|---|---|
| I. Runs in dilu-runner by digest | Violation until amended: a third joined workflow, a third image job and two more bare-runner jobs. Amendment 2.5.0 in S1. |
| II. Only the CI secrets Principle II names | Pass. Only `BWS_ACCESS_TOKEN`. Principle II gains one sentence: readers of the token also reach the Honeygain password. |
| III. Nothing private in public logs | Pass. Fixed output grammar, no container logs. |
| IV. Simplicity | Pass with the rows in Complexity Tracking. |
| V. Every criterion has a test | Pass. The test plan maps AC-001 to AC-038; 037 and 038 are live. |
| VI. Public repository | Violation until justified: private range literals in the script. Public resolver addresses are allowed. |
| VII. Lean runs | Slower: S1 adds a QEMU step and an image job; S3 adds one parallel job and stub tests. Path filters stay. No new cache, and the QEMU action's cache is off. |

Re-checked after design: no further violation.

## Research

### What the current image carries

Measured on 2027-01-01 from `sudtanj/honeygain:v0.1.13` on Docker Hub: `wget` of the registry layers, `tar -t` listings, `readelf -d` on extracted files. Nothing ran.

| | arm64 | amd64 |
|---|---|---|
| Compressed (registry layer sum) | 18,159,593 B | 18,449,534 B |
| Unpacked (sum of layer tars) | 57.0 MB | 48.6 MB |
| `honeygain` | 6.4 MB | 6.9 MB |
| `libhg.so` | 7.7 MB | 9.1 MB |
| `libmsquic.so.2` | 3.1 MB | 3.4 MB |
| Largest unused: glibc with `gconv`, `libcrypto`, `libssl`, `libstdc++`, `libgomp`, `libzstd` | about 35 MB | about 25 MB |

The dynamic dependencies are closed and small: `honeygain` needs `libhg` and `libc`; `libhg` needs `libmsquic`, `libpthread`, `libgcc_s`, `libc` and the loader; `msquic` needs `libdl`, `libpthread`, `libc`. No binary names another `.so` in its strings, so I found no `dlopen` target. This is static evidence; only a logged-in run (AC-037) proves it.

Estimate for the new image: 9 to 10 MB compressed and 23 to 26 MB unpacked. That beats SC-001 (14.7 MB). It also exceeds the shared 22,000,000 byte unpacked cap, so the cap becomes per image.

### Decisions

| Decision | Chosen | Rejected |
|---|---|---|
| Base | `distroless/static-debian13:nonroot` plus the loader, `libc`, `libpthread`, `libdl` and `libgcc_s` from `distroless/cc-debian13`, both by digest | `cc-debian13` as the final base (ships the unused 35 MB); `base-nossl` (keeps `gconv`); libraries from the upstream image (last pushed 2025-12-04, no security updates); `scratch` (no CA bundle or passwd maintenance) |
| arm64 execution (AC-003) | QEMU, `RUN --network=none` in the Dockerfile | an arm64 runner (restructures publishing); a static `NEEDED` check (does not prove the client starts) |
| Where the closed binary runs in CI | its own job `build-honeygain` with its own artifact; QEMU only there | the shared `build` job, whose artifact `publish` pushes with the Docker Hub token |
| Per-image size cap | `docker-images/<name>/max-unpacked`, printed by `image-inputs.sh`, default 22,000,000 | raising the shared cap (weakens Tailscale) |
| Network lock | own table `inet opi_earn`: prerouting, input and forward chains, loaded with one `nft -f` | `DOCKER-USER` iptables rules (forwarded traffic only, lost on flush, partial application possible); an `--internal` network with a proxy (a new component) |
| Start order | container `--restart no`; `opi-honeygain.service` loads the lock, verifies, starts and watches; a oneshot also loads the lock before Docker | Docker restart policy plus a unit `After=docker` (the old race); a lock unit with `RequiredBy=docker` (a lock error would stop Docker, and Tailscale with it) |
| Change machinery | copy the patterns of `tailscale.sh` into `honeygain.sh` | a shared sourced library (the script travels on stdin; a library changes the Tailscale golden file and workflow) |
| Password on disk | the SSH session creates the new container, stopped, after the timer is armed; no env file | an `env` file as in 022 (a copy to delete on every path) |
| Updates | the daily job compares the upstream inputs with a label on `current` and dispatches the build; each image resolves its own inputs in `upstream.sh` | bump pull requests (Actions may not create them); a state file in git (needs the same pull request); the digest record (expires) |
| Newest published | moving tag `current`, pushed by `publish` only after both platforms verify | the Docker Hub tag list filtered by version: JSON parsing in builtins, old hand-pushed tags and a growing list of `sha-` tags, and the highest number wins forever, so a bad release cannot be withdrawn |
| Shared network | `earn-net` with its lock in `earn-net.sh`, sent ahead of each app's script | a network and lock per app (ten copies of one ruleset); a section of `honeygain.sh` (moved again by the next app) |

## Architecture

```text
image:   upstream + cc (libs) + static -> job build-honeygain -> publish -> sudtanj/honeygain@manifest -> honeygain-digest record
updates: honeygain-versions.yml -> upstream.sh vs label of :current -> dispatch docker-images.yml
deploy:  opi-honeygain.yml -> registry (:current -> version, digest) -> device API -> dilu-ssh -> bash -s honeygain.sh
Pi:      lock unit (before Docker); change unit -> supervisor -> nft table -> container on earn-net
         rollback timer (300 s) and boot unit revert anything unconfirmed
```

## Project Structure

| Step | Files |
|---|---|
| S1 image and governance | new `docker-images/honeygain/{Dockerfile,versions.env,tags,platforms,max-unpacked,smoke.sh,README.md}`, `tests/honeygain-image.sh`; change `.github/workflows/docker-images.yml`, `scripts/ci/{image-inputs,feiyi-pins,detect-images}.sh`, `tests/{image-inputs,image-workflow,detect-images,repo}.sh`, fixtures, constitution, `CLAUDE.md`, `README.md` |
| S2a Tailscale update model | new `scripts/ci/{image-update,upstream-lib}.sh`, `docker-images/tailscale/upstream.sh`, `tests/image-update.sh`; delete `scripts/ci/tailscale-bump.sh`, `tests/tailscale-bump.sh`, `scripts/opi/tailscale.image`, `docker-images/tailscale/{versions.env,tags,go.mod,go.sum}`; change `.github/workflows/{docker-images,tailscale-versions,opi-tailscale,ci}.yml`, golden copy, `docker-images/tailscale/{smoke.sh,README.md}`, `tests/{repo,image-workflow,tailscale-image,opi-tailscale,scope-job,detect-images}.sh`, `tests/integration/opi-apply.sh`, `scripts/ci/detect-images.sh`, `.gitignore`, constitution, `README.md`, `specs/022-opi-tailscale/spec.md` |
| S2b Honeygain updates | new `docker-images/honeygain/upstream.sh`, `.github/workflows/honeygain-versions.yml`; delete `docker-images/honeygain/{versions.env,tags}`; change `.github/workflows/docker-images.yml`, `tests/{image-update,honeygain-image,image-workflow,repo}.sh`, `.gitignore`, `README.md` |
| S3 script | new `scripts/opi/{earn-net,honeygain}.sh`, `tests/golden/{earn-net,honeygain}.sh`, `tests/opi-honeygain.sh`, `tests/integration/honeygain-apply.sh`; change `scripts/opi/tailscale.sh`, `tests/golden/tailscale.sh`, `tests/{opi-tailscale,public,repo}.sh`, `.github/workflows/ci.yml` (`honeygain-apply`), `README.md`, constitution |
| S4 workflow | new `.github/workflows/opi-honeygain.yml`, `tests/golden/opi-honeygain.yml`; change `tests/{repo,opi-honeygain}.sh`, `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md` |
**Structure decision**: the existing layout. No new top-level folder.

## Contracts

### Image

- `versions.env`: `HONEYGAIN_VERSION`, `HONEYGAIN_SHA256` (upstream index digest), `CC_SHA256`, `STATIC_SHA256`; hex without `sha256:`. The Dockerfile holds no literal version or digest. S1 commits this file and `tags`; S2b replaces both with files that `upstream.sh` writes at build time.
- distroless is usrmerged, so loaders go to their real paths: `/usr/lib64/ld-linux-x86-64.so.2` and `/usr/lib/ld-linux-aarch64.so.1`, never through the `/lib` or `/lib64` links.
- Final image: user `65532`, `HOME` and `WORKDIR` `/home/nonroot`, `LD_LIBRARY_PATH=/usr/lib`, entrypoint `/usr/local/bin/honeygain`, label `org.opencontainers.image.version`.
- Smoke in the build: `RUN --network=none ["/usr/local/bin/honeygain","-tou-get"]`. If `-tou-get` needs the network, use `-h`. No credential.
- Sizes: `docker save | gzip | wc -c` at most 18,500,000 per platform; `docker export | wc -c` at most `max-unpacked`. After the first CI measurement the same pull request lowers both to that number plus 5%, measured the same way. This is not the registry's compressed size; report the registry layer sum beside it.
- `platforms`: `linux/arm64`. `tags`: the version in S1; S2b adds `current`. Never `latest`.
- Publish record: artifact and summary line `honeygain-digest`, content `<version> sha256:<manifest> <commit sha>`, 30 days.

### Image jobs in `docker-images.yml`

- `build` skips `honeygain`. It never builds or runs the closed binary.
- `build-honeygain`: no secret, no environment, `contents: read`, SHA-pinned actions. It runs `detect-images.sh` and does nothing unless `honeygain` is listed. QEMU comes before buildx: `setup-qemu-action` with `platforms: arm64`, `cache-image: false` and a digest-pinned `image:`. It uploads its own artifact `images-honeygain`.
- Both build jobs set the outputs `passed` and `failed` (counts). An image that fails turns its own job red. `build-honeygain` reports `passed=0` when the image is not selected.
- `publish` needs both jobs and runs when either passed something:

  ```text
  !cancelled() && github.ref == 'refs/heads/main' && ((needs.build.outputs.passed != '' && needs.build.outputs.passed != '0') || (needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0'))
  ```

- Each download step runs only when its job's `passed` says it uploaded an artifact: `images` into `$RUNNER_TEMP/images`, `images-honeygain` into `$RUNNER_TEMP/images-honeygain`.
- `publish` checks names before it merges anything: from `images` it drops an entry named `honeygain`, from `images-honeygain` it keeps only that name. It then merges `ids.txt`, `arm64.txt` and `tags.txt` from the accepted entries and loads each tar from its own directory. So a hostile client can poison its own image and no other.
- The build-all list of `detect-images.sh` gains `scripts/ci/feiyi-pins.sh`.

### Updates and the newest image (both images; S2a builds it, S2b adds Honeygain)

**Resolve.** `docker-images/<name>/upstream.sh` writes `versions.env` and `tags` into its own folder (Tailscale also `go.mod` and `go.sum`), in the grammar `image-inputs.sh` already reads. Both files are gitignored. `tags` is `<version>` then `current`. The build steps, `image-inputs.sh`, the Dockerfiles and `smoke.sh` read the same files as before.

- Every input image (upstream, builder, base) is taken by its index digest, and the index must list `linux/amd64` and `linux/arm64`.
- Versions match `^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$`. The floor is the version annotation of the published `current`, if there is one.
- Honeygain: the highest such tag of `honeygain/honeygain`. If it is below the floor or lacks a platform, exit 3; no older tag is tried.
- Tailscale: the rules `bump_version` applies today (stable release with an even minor, upstream's `go` line, newest Go patch, `go get` checked by `GOSUMDB`, no `replace` or `exclude`), with the floor in place of the pinned version. An unstable latest release keeps the floor, so base updates still go out; with no floor it fails.
- Unreachable or unreadable: exit 1. Either exit leaves no files, so nothing builds or publishes for that image.

**Build.** A step before the build loop runs `upstream.sh` for each selected image that has one, with `GH_TOKEN: ${{ github.token }}` on that step only. A failure counts the image in `failed`. The build adds the label `io.github.sudtanj.upstream` holding `versions.env` on one line.

**Publish.** `publish` creates the manifest with `--annotation index:org.opencontainers.image.version=<version>`. The runner's Docker pushes Docker media types, and buildx refuses annotations on a list of those, so `publish` first rewrites both pushed manifests as OCI with the runner's `skopeo`. `current` goes out through the existing extra-tags step: from the verified manifest digest, and only while the built commit is the head of `main`. The record holds the `x.y.z` tag, never `current`.

**Daily check.** `scripts/ci/image-update.sh <name>` runs `upstream.sh` and compares the resulting `versions.env` with the label of `docker.io/sudtanj/<name>:current`. Equal: notice. Different or no `current`: `gh workflow run docker-images.yml --ref main -f image=<name>` from inside the job. Exit 3: notice. It writes nothing to git. Workflows `tailscale-versions.yml` (cron `43 4 * * *`) and `honeygain-versions.yml` (`29 5 * * *`) run it, from `main`, with `contents: read` and `actions: write`.

**Deploy.** The Pi workflow step resolves before anything else, with the same private `curl` it uses for the device API: an anonymous pull token from `auth.docker.io`, then `GET registry-1.docker.io/v2/sudtanj/<name>/manifests/current`. The digest is the `Docker-Content-Digest` header, the version is the index annotation. Both must match their shapes or the run ends red before SSH. It prints `opi-<name>: image <x.y.z> sha256:<64 hex>` and passes `docker.io/sudtanj/<name>:<x.y.z>@sha256:<64 hex>` to the script, the same shape the pin file had, so the Pi scripts do not change.

**Holding back a bad release.** Disable the daily workflow, then move the tag by hand with an owner login: `docker buildx imagetools create -t docker.io/sudtanj/<name>:current docker.io/sudtanj/<name>@<old digest>` (digests are in earlier run logs), and `apply`. The Tailscale script accepts the older version only if it is the previous confirmed image.

### Script

`bash -s -- check|apply|status`, `bash -s -- confirm <id>`; units call `change`, `rollback`, `lock`, `supervise`. Inputs `OPI_IN_HONEYGAIN_EMAIL`, `OPI_IN_HONEYGAIN_PASSWORD`, `OPI_IN_HONEYGAIN_DEVICE` (`apply` only; `check` gets none) and `OPI_IN_IMAGE`.

`main` starts with `exec 3>&1 >/dev/null 2>&1`, so only `say` prints, and runs `export -n` on every `OPI_IN_*` value before it starts any child. `status` prints the change ID for the workflow, which strips it from the log.

Every printed line matches one of these:

```text
^opi-honeygain: preflight pass$
^opi-honeygain: preflight fail (arch|tools|systemd|docker|cgroup|firewall-(base|fib|sets|ipopt|bridge)|disk|image|version|network|rollback-failed)$
^opi-honeygain: preflight fail input (HONEYGAIN_EMAIL|HONEYGAIN_PASSWORD|HONEYGAIN_DEVICE|IMAGE)$
^opi-honeygain: change (none|install|takeover|replace|repair)$
^opi-honeygain: note credentials-not-compared$
^opi-honeygain: version (deployed|target) ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|unknown)$
^opi-honeygain: usage (none|memory-mib [0-9]{1,5} cpu-percent (unknown|[0-9]{1,3}\.[0-9]{2} over-seconds [0-9]{1,8}))$
^opi-honeygain: health (running|stopped|unknown) restarts ([0-9]{1,6}|unknown) oom (yes|no|unknown) lock (present|missing|unknown)$
^opi-honeygain: (settle|start) exit ([0-9]{1,3}|unknown) oom (yes|no|unknown)$
^opi-honeygain: state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?$
^opi-honeygain: warn (settle-failed|lock-repaired|cleanup-incomplete|tailscale-pending|config-mismatch)$
```

CPU comes from the container's cgroup, never from a `docker stats` sample: `usage_usec` in `cpu.stat` (found through `/proc/<pid>/cgroup`) divided by the time since the container's process started (`/proc/<pid>/stat` against `/proc/uptime`, both monotonic). The interval is printed as `over-seconds`, so a `check` 10 minutes after start gives the SC-003 average. No cgroup v2 file means `cpu-percent unknown`. The arithmetic sits in a function of integers that the stub test calls.

`check` and `status` both print the `health` line. Restarts and OOM come from a record the supervisor keeps in `health` (it resets at each change) together with systemd `NRestarts`; Docker's `RestartCount` stays 0 under `--restart no`. A value that cannot be read prints `unknown`.

Exit codes follow spec 022: 0 success, 10 preflight refusal, 11 rolled back, 12 rollback failed, 13 busy.

### State in `/var/lib/honeygain-deploy`

| Path | Content |
|---|---|
| `run.sh`, `container.id`, `mode`, `health` | what the units run and verify. Each is written by rename, never in place |
| `change/{id,state,kind,run.sh,prev,warn}` | the change record; its own `run.sh`, so a rollback never runs new supervisor code |
| `change/{run.sh.prev,lock.sh.prev,lock.nft.prev,mode.prev,unit.prev}` | what ran before |
| `confirmed` | image references of the last confirmed change and the one before |

`mode` says which deployment the supervisor guards: `own`, or `restored` with the DNS pair recorded from the old container. `prev` records the old container, its restart policy and DNS pair, the network, the lock kind and whether the supervisor unit was enabled. States: `changing -> awaiting-confirm -> confirmed`, or `-> rolled-back | rollback-failed`. A retried rollback may move `rollback-failed` to `rolled-back`. Writes are tmp, `sync`, rename, `sync`.

Containers: `honeygain`, `honeygain-next` (created, not yet in place), `honeygain-previous` (kept until confirm). The label `opi-honeygain.spec` holds the image and the version of the fixed limits, and nothing derived from a credential. To compare credentials and name, the script reads the container's `.Args` line by line and matches email, password and `^<base>-[0-9a-f]{6}$` directly. The old `honeygain.config` label marks a takeover.

### State volume

`honeygain-data` stays where it is. No step copies, restores or deletes it, and a rollback starts the old container on the same volume. Consequences, both accepted: the volume has no size limit (R11), and a bad release can leave state there that the old release reads. A size-limited tmpfs is the upgrade path once we know what the client writes there.

### Shared network `earn-net` (AC-039 to AC-042, FR-021 to FR-023)

**Split.** `scripts/opi/earn-net.sh` (golden `tests/golden/earn-net.sh`) holds everything that belongs to the network: its constants, the ruleset, the lock unit, network create, check and remove, the member check and the `io_*` wrappers those use. It defines functions only. The workflow and the CI test send it on stdin ahead of `honeygain.sh`; a later app sends the same file ahead of its own script. This is the smallest split that reuses the lock without a copy: a section inside `honeygain.sh` would have to be moved out, golden copy and workflow included, by the next spec.

**On the Pi.** `/var/lib/opi-earn/` (700) holds `lock.nft` and `lock.sh`, a script generated from `earn-net.sh` with two modes, `load` and `members`. The lock unit, every supervisor's `ExecStartPre` and `ExecReload`, and the supervisor loop call the installed `lock.sh` (through `io_earn_lock`), so all apps run one version of the rules and one list of known apps. It is written by rename at each change, from the `earn-net.sh` that change carries. The loader saves the table listing to `/run/opi-earn.list`, and supervisors compare against that file, so one reloading for a new uplink does not trip another.

**Network.** `docker network create --driver bridge --subnet <a /27, third octet one above the old /29's> -o com.docker.network.bridge.name=br-earn -o com.docker.network.bridge.enable_icc=false earn-net`, IPv6 off. A /27 has room for 29 containers; a /28 (13) leaves no slack. It does not overlap the old network, so both exist during a takeover. Only the literal in `earn-net.sh` defines it.

**Members.** `lock.sh members` lists every container attached to `earn-net`, stopped ones included (`docker ps -a --filter network=earn-net`). Each must be named `<app>`, `<app>-next` or `<app>-previous` for a known app (today: `honeygain`), have `earn-net` as its only network, the two resolver addresses, no published port, no added capability and no privilege. On the old `honeygain-net` only `honeygain` is allowed. A failure stops the caller's own container with `config-mismatch`; other containers are left alone.

**Between containers.** Three layers: `enable_icc=false`; the lock's `forward` rules `iifname "br-earn" oifname "br-earn" drop` (and the same for `br-honeygain`); and the private-range drop in `destinations`. The lock's rules see bridged frames only with `br_netfilter`, so `load` runs `modprobe br_netfilter` if needed, sets `net.bridge.bridge-nf-call-iptables` and `-ip6tables` to 1, reads them back and fails otherwise. Docker sets the same values, so other traffic is unchanged. Preflight reports `firewall-bridge` when neither the value is 1 nor `modprobe -n` finds the module. ARP between members is not filtered; no member has `NET_RAW`.

**Removal.** `earn-net` is removed only when no container is attached to it. The table, `opi-earn-lock.service` and `/var/lib/opi-earn` are removed only when `earn-net` has no container and no container with a known app name exists anywhere.

**A later app** adds its name to the known list, sends `earn-net.sh` ahead of its script, takes `/run/opi-tailscale.lock`, treats any app's pending change as busy, and meets FR-023. Nothing else of the network changes. This feature plans none of them.

### Network lock (AC-022 to AC-027)

Table `inet opi_earn`. Its named set `bridges` holds `br-earn` and `br-honeygain` (the old network, which a takeover rollback returns to; a name match is harmless when the interface is absent). The three base chains return at once unless `iifname` is in the set.

The regular chain `destinations` holds the destination rules. A match on step 4 returns to the caller; it never accepts, so the caller's later rules still run.

1. drop `fib daddr type { local, broadcast, multicast }`;
2. drop destinations in `0/8`, the three RFC 1918 blocks, `100.64.0.0/10`, `127/8`, `169.254/16`, `192.0.0.0/24`, `198.18.0.0/15`, `224/4`, `240/4`;
3. drop all IPv6;
4. return for TCP and UDP 53 and 853 to `94.140.14.15` and `94.140.15.16`;
5. drop everything to the set `doh4`, any protocol and port;
6. drop every other TCP and UDP 53 and 853;
7. drop TCP 25.

Base chains, all with policy accept:

- `prerouting`, priority `raw`: drop IPv4 options `lsrr` and `ssrr`, then jump `destinations`.
- `input`, priority `filter`: `iifname @bridges drop`. The container needs nothing from the Pi itself (its resolver is inside its own namespace), so a DNAT that turns a public address into a local one ends here.
- `forward`, priority `filter`: first the two same-bridge drops above; then drop `oifname "tailscale0"`; drop `oifname != @uplinks`, the interfaces that hold a default route in the main table (with none, drop all); then jump `destinations` again, which sees the address after any DNAT.

A drop in any nftables base chain is final and an accept is not, so the table can only tighten what Docker and Tailscale allow. The file declares the table, deletes it and defines it again, so `nft -f` replaces it in one transaction. The supervisor reloads it when the uplink set changes. Only "Removal" above deletes the table.

`doh4` (committed in the script): `1.1.1.1 1.0.0.1 1.1.1.2 1.0.0.2 1.1.1.3 1.0.0.3 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 9.9.9.10 149.112.112.10 9.9.9.11 149.112.112.11 208.67.222.222 208.67.220.220 208.67.222.123 208.67.220.123 94.140.14.14 94.140.15.15 94.140.14.140 94.140.14.141 185.228.168.9 185.228.169.9 185.228.168.168 185.228.169.168 45.90.28.0/24 45.90.30.0/24 194.242.2.0/24 76.76.2.0/24 76.76.10.0/24 185.222.222.222 45.11.45.11 223.5.5.5 223.6.6.6 1.12.12.12 120.53.53.53 77.88.8.8 77.88.8.1`.

### Units

| Unit | Role |
|---|---|
| `opi-earn-lock.service` | the network's, not Honeygain's: oneshot, `RemainAfterExit`, `Wants` and `After=network-online.target`, `Before=docker.service`, `WantedBy=multi-user.target`, `PartOf` and `ReloadPropagatedFrom=nftables.service`, `ExecStart=/bin/bash /var/lib/opi-earn/lock.sh load`. No `Requires` or `RequiredBy`, so a load error never stops Docker. Enabled when a change is armed; stays after a takeover rollback |
| `opi-honeygain.service` | supervisor. `After=docker.service opi-earn-lock.service opi-honeygain-boot.service`, `Requires=docker.service`, `PartOf=docker.service nftables.service`, `ReloadPropagatedFrom=nftables.service`, `WantedBy=multi-user.target docker.service`, enabled with `systemctl enable`. `ExecStartPre=/bin/bash /var/lib/opi-earn/lock.sh load`, `ExecStart=run.sh supervise`, `ExecReload=/bin/bash /var/lib/opi-earn/lock.sh load`, `ExecStopPost=` `docker stop honeygain`, `Restart=always`, `RestartSec=60`, `StartLimitIntervalSec=0` |
| `opi-honeygain-change.service` | the change, `RuntimeMaxSec=360` |
| `opi-honeygain-rollback.{timer,service}` | `OnActiveSec=300`, monotonic |
| `opi-honeygain-boot.service` | enabled while a change is pending; rolls back at boot |

The boot unit is ordered before the supervisor, so a rollback run by the boot unit starts the supervisor with `systemctl start --no-block`; a blocking start there would deadlock. Every other caller starts it blocking and then checks `is-active`. `lock` and `supervise` never take the change `flock`, so that blocking start cannot wait on its own caller.

`supervise` refuses to start a container on `rollback-failed`, and on `changing` unless the change unit started it (a marker in `/run` holding the change ID). `lock` never refuses: loading the table only tightens.

Before each start, and every 60 s after, it verifies its own container: the ID equals `container.id`; `NetworkMode` is the network `mode` names (`earn-net` for `own`, `honeygain-net` for `restored`) and that is its only network; `HostConfig.Dns` equals that mode's pair; the bridge, IPv6 and (for `earn-net`) the inter-container setting are as created. It then runs `lock.sh members`: every member of the network is a known app container. Any mismatch stops the container (`config-mismatch`). It blocks on `docker wait` for exit, and every 5 s polls only `nft list table inet opi_earn` against `/run/opi-earn.list`. A missing or changed table stops the container and exits non-zero. A manual `nft flush ruleset` leaves up to 5 s without the lock (R6).

### Change flow

`apply`, in the SSH session: read inputs, take `/run/opi-tailscale.lock` (shared with 022), refuse when either script has a pending change, preflight, classify. For `none`, stop. Otherwise pull by digest and check the label, then:

1. record `prev` and save `run.sh.prev`, `lock.sh.prev`, `lock.nft.prev`, `mode.prev` and `unit.prev`;
2. install `run.sh`, `change/run.sh` and the network's `lock.sh` and `lock.nft`, each by rename, then write the units;
3. enable the lock and boot units, start the rollback timer, write `changing`. A failure in steps 2 or 3 puts the saved copies back;
4. load the lock, create `earn-net` if missing, then `docker create` as `honeygain-next` with `--restart no` and the device name `<base>-<6 hex>`;
5. start the change unit and print `state changing change <id>`.

Change unit: stop the supervisor and the old container, set the old one's restart policy to `no`, rename it to `honeygain-previous`, rename `next` to `honeygain`, write `container.id` and `mode` `own`, `enable` the supervisor, start it. Settle 20 s: running, same `StartedAt`, not `OOMKilled`, no restart recorded, supervisor `NRestarts` 0. Then `awaiting-confirm`; else restore now.

`repair` (same container settings, lock or unit missing or different) takes the same path: a new container with a new device suffix replaces the running one.

Confirm: lock, match the ID and `awaiting-confirm`, write `confirmed`, disarm, then remove `honeygain-previous`, images other than the last two confirmed, and after a takeover the `honeygain-net` network, then the old `honeygain-dns-lock` unit, script and `HONEYGAIN-DNS` chain. After this there is no automatic way back to the `infrastructure-tools` deployment.

Rollback: stop the change unit, take the lock, re-read the state, stop the supervisor, remove `honeygain-next`, restore the old container's name. Then:

- previous was this script's (`own` or `restored`): restore `run.sh.prev`, `lock.sh.prev`, `lock.nft.prev`, `mode.prev` and the unit, restore its restart policy `no` and the unit's enabled state;
- previous was `infrastructure-tools`': the old container keeps restart `no`, so only the supervisor can start it. The old container is still on `honeygain-net`, which the shared lock covers. Keep the new `run.sh`, `lock.sh`, `lock.nft`, lock unit and supervisor (enabled); remove `earn-net` if nothing is attached to it; write `container.id` with the old ID and `mode` `restored 94.140.14.15 94.140.14.16` (the pair recorded from the container); run the old lock script too. Our table drops DNS to `.14.16`, so the restored client resolves through `.14.15` alone;
- there was none: `disable --now` and delete the supervisor, remove the containers, then apply "Removal" to `earn-net` and the lock.

For the first two, in this order: load the lock inline, write the terminal state, start the supervisor, check `is-active` (not from the boot unit). A load failure writes `rollback-failed`. A failed start is tried once more after 90 s (not from the boot unit) and then writes `rollback-failed`. A failed settle and a failed start each record the container's exit code and OOM flag, and `status` prints them. A later `apply` from `restored` is a takeover again, and its rollback returns to `restored`.

On `rollback-failed`, every Honeygain container is stopped with restart `no`. Every step is safe to run twice.

### Preflight (AC-009, AC-010)

`aarch64`; `docker`, `nft`, `ip`, `systemctl`, `flock`, `od`, `cp` present (`modprobe` too when `br_netfilter` is not loaded); systemd runs; Docker answers and reports a memory limit; `nft -c -f -` accepts four probes in turn, and the first refusal names the missing feature (`firewall-base` for tables and chains, `firewall-fib`, `firewall-sets` for interval sets, `firewall-ipopt`; `firewall-bridge` from the `br_netfilter` check); `ip route get 94.140.14.15`, which follows the policy rules and so Tailscale's table 52, does not leave through `tailscale0` (`network`: the Pi uses an exit node, and the lock would leave the client with no way out); 200 MB free on Docker's data root and `/var/lib`; an existing `honeygain-net` has the old script's /29 subnet, bridge `br-honeygain`, no IPv6 and no container but `honeygain`; an existing `earn-net` has the /27, bridge `br-earn`, no IPv6, inter-container communication off and only known members; no `rollback-failed`; image: `check` uses `docker manifest inspect`, `apply` pulls and reads the label.

**Assumption**: nobody has checked that the Orange Pi's kernel has these features, and no agent may contact it. Failing closed is the fallback: a missing feature stops `apply` before any change, `check` names it, and a table that will not load leaves the container stopped. There is no connection cap (`ct count` would need another module).

### Container flags

`--restart no --hostname <dev> --network earn-net --dns 94.140.14.15 --dns 94.140.15.16 --sysctl net.ipv6.conf.all.disable_ipv6=1 -v honeygain-data:/home/nonroot --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m --cpus 0.25 --cpu-shares 256 --memory 64m --memory-swap 64m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges --log-driver json-file --log-opt max-size=1m --log-opt max-file=1`, then `-tou-accept -email E -pass P -device <dev>`. No published port. None of it is configurable.

### Workflow `opi-honeygain.yml`

A copy of `opi-tailscale.yml` with: one phase, no `settings` or `ip`; a connect command that does not append the client address (the script takes no client argument); script `scripts/opi/earn-net.sh` followed by `scripts/opi/honeygain.sh` on stdin; no pin file, the resolve step of "Updates and the newest image"; `DILU_KEYS` as listed under Secrets; concurrency group `opi-health`; `timeout-minutes: 20`. It keeps the four-condition job `if:`, the first guard step, the checkout pin, `find_pi`, the output grammar filter, the masked change ID, the follow loop (status, then confirm over a new connection) and the cancelled-join cleanup.

The step moves `HONEYGAIN_*` into unexported variables and unsets the originals before it starts any program. It validates email and password (non-empty, no newline) and the device name before any connection, and sends Honeygain values only for `apply`. The OAuth secret stays on the runner.

## Ordered steps and engineer briefs

Merge order: S1, S2a, S2b, S3, S4. S3 may be developed beside S1 to S2b and merges after S2a (both touch `tests/opi-tailscale.sh`, `ci.yml` and `tests/repo.sh`). S4 needs S2b published (a `current` to resolve) and S3 merged. Each step is one pull request. Common constraints: public repository, placeholders only; no `set -x`; secrets never in a file, log or CI argv; private addresses in tests built from fragments; never contact the Pi, dispatch a workflow or run `gh workflow run` by hand; on the planning VM run only `bash -n`, `tests/public.sh`, `git`, `grep` and push to read CI; load the anti-slop and edge-case skills first.

### S1. Image, publishing and governance (US1)

**Goal**: `sudtanj/honeygain` built, tested and published from this repository; the constitution covers the feature.

**Files**: row S1. Source: `infrastructure-tools` `builder-tools/honeygain/Dockerfile` (read only).

**Work**:

1. Constitution 2.5.0: image-job exception gains `build-honeygain` and QEMU (`setup-qemu-action` and its binfmt image); third joined workflow `opi-honeygain.yml` with its golden pairs; container-less `check` of `honeygain-versions.yml` (`contents: read`, `actions: write`, no pull requests) and `honeygain-apply` of `ci.yml`; the Principle II sentence about the Honeygain password. The pull request says it merges before S2a.
2. `Dockerfile`: `ARG`s before the first `FROM`; stages `upstream`, `libs`, `base`, `rt-amd64`, `rt-arm64`, then `FROM rt-${TARGETARCH}`. Per-arch stages copy the loader to its real path; the last stage copies `libc`, `libpthread`, `libdl`, `libgcc_s` with `/usr/lib/*-linux-gnu/` wildcards, then the client and its two libraries, then the `RUN` smoke line. Check that `nsswitch.conf`, the CA bundle and tzdata come with `static`.
3. `smoke.sh <image>`: for the image and `<image>-arm64`, no shell, package manager, setuid or setgid file, non-root user, both size gates, label equals `HONEYGAIN_VERSION`; run amd64 with `--network none --cap-drop ALL --read-only ... -tou-get`. Keep the size comparison in a function a test can source.
4. `check_size_text` in `feiyi-pins.sh` (1 to 9 digits, no leading zero, final newline); `image-inputs.sh` prints `maxsize N`.
5. `docker-images.yml` per "Image jobs"; `publish` runs the two conditional downloads and the merge, and writes `honeygain-digest` (from the `x.y.z` tag) beside `tailscale-digest`. The `ma-rejected` rule in `tests/repo.sh` (only the load step reads `ids.txt`) must still hold: merge before that step, and extend the rule and its mutation to both directories.
6. `tests/repo.sh`: allow the job name; the new `want_publish_if` string; four QEMU rules (action pinned by SHA, `image:` by digest, `platforms: arm64`, `cache-image: false`); QEMU only in `build-honeygain`; `build` never builds or runs honeygain; artifact name check in `publish`; record row; version 2.5.0. One mutation each.

**Accept**: AC-001 to AC-006, FR-020. Tailscale, gh-runner and feiyi build and publish as before. The pull request reports measured sizes and registry layer sums per platform. S1 meets AC-005 with committed pins and the version and `sha-` tags; S2b adds build-time resolution and `current`.

**Tests**: `tests/honeygain-image.sh` (no literal pins; `tags` equals the version; `--network=none`; 18,500,000 passes, 18,500,001 fails), `tests/image-inputs.sh`, `tests/image-workflow.sh` (honeygain job; `publish` with honeygain only, Tailscale only, both, and one job failed; crossed artifact rejected; one platform failing), `tests/detect-images.sh`.

### S2a. Tailscale without bump pull requests (US5)

**Goal**: the daily job publishes, `opi-tailscale` deploys `current` by digest, no pin file or pull request remains. Keep it small: move `bump_version`'s checks into `upstream.sh`, delete the propose and pin code.

**Files**: row S2a.

**Work**: "Updates and the newest image" for Tailscale, including the generic build, publish and daily-check parts. Shared helpers (index digest with both platforms, floor and label of `current`) go in `upstream-lib.sh`; add it to the build-all list of `detect-images.sh`. `smoke.sh` keeps reading `versions.env`. Remove the `bot/tailscale-*` branches from `scope`. `tests/repo.sh`: drop the pin checks; `tv_wf_rules` for the two permissions and the new script name, no `git push`, `pr create` or `auth setup-git`; the resolve step in the golden. `opi-apply.sh` proves the annotation on a throwaway local registry (digest-pinned `registry` image): push two stub platforms, create the annotated index, read header and annotation back, retag by digest and read the same digest. Amend the constitution to 2.6.0: the `tailscale-versions` paragraph, and one sentence saying these two images resolve inputs at build time, `publish` moves `current` after both platforms verify, and the Pi deploys the digest it names; CI job containers stay pinned. Update spec 022 (FR-001, FR-009, FR-010, AC-021, AC-032) and the README rollback text.

**Accept**: AC-033 to AC-035 for Tailscale; AC-005's `current` rule. The script `tailscale.sh` and its golden copy are untouched.

**Tests**: `tests/image-update.sh` with every outside call stubbed: same, newer, older, re-pushed digest, new base, unstable latest with and without `current`, four-digit part, tag with shell characters, missing platform, unreachable, unreadable, no `current`, no git write. `tests/image-workflow.sh`: annotation, `current` only after verification and only from the head of `main`, record not `current`, failed resolve publishes nothing. `tests/opi-tailscale.sh`: resolve cases (no header, no annotation, malformed, 404) end before SSH; one lookup per run; the printed line. Delete `tests/tailscale-bump.sh`.

### S2b. Honeygain updates (US5)

**Goal**: the same for Honeygain.

**Files**: row S2b.

**Work**: `upstream.sh` (Honeygain rules) on the S2a helpers; the new daily workflow; delete the committed `versions.env` and `tags`; the resolve step also in `build-honeygain`; `tests/repo.sh` allows job `check` of the new workflow under the same rules. The image README says each new version is built and deployable without review and that running this accepts Honeygain's terms for it.

**Accept**: AC-005, AC-033, AC-035.

**Tests**: Honeygain rows in `tests/image-update.sh`; in `tests/honeygain-image.sh` replace the checks that read the committed `versions.env` and `tags` with the resolver's output under stubs; `current` for honeygain in `tests/image-workflow.sh`.

### S3. Pi script and real lock test (US2, US3)

**Goal**: `scripts/opi/honeygain.sh` on the shared network of `scripts/opi/earn-net.sh`, proven with stubs and with real Docker, systemd and nftables.

**Files**: row S3. Start from `infrastructure-tools` `bash-scripts/init-honeygain.sh` for flags and takeover, and from `scripts/opi/tailscale.sh` for structure.

**Work**: the Contracts above, "Shared network" included: write `earn-net.sh` first. Both scripts have golden copies; `honeygain.sh` does not source `earn-net.sh` (they arrive concatenated). Amend the constitution (2.7.0, after S2a's 2.6.0) to name `earn-net.sh` and its golden copy as sent to the device with the Honeygain script; `tests/repo.sh` checks the pair, the version and that only the Honeygain workflow and job name either script. Add the honeygain pending check to `tailscale.sh` `apply` and `api_phase` (busy exit 13) with its golden copy. `tests/public.sh`: a second allow-list for the four files in D3 holding the three RFC 1918 blocks, the old /29 and the new /27, with self-test rows that a host address still fails there and the literals fail elsewhere. `ci.yml` job `honeygain-apply` (`ubuntu-24.04`, `contents: read`, no secret, `timeout-minutes: 20`), its `tests/repo.sh` rules, and a rule that only the opi workflow and this job name the script.

**Accept**: AC-007 to AC-027, AC-031, AC-032, AC-036, AC-039 to AC-042, FR-021 to FR-023.

**Network wrappers** (in `earn-net.sh`, so the tests and the next app share names): `EARN_DIR=/var/lib/opi-earn`; `io_earn_lock load|members` (runs the installed `lock.sh`); `io_net_members NAME` (every attached container, stopped ones too); `io_net_inspect NAME` also prints `icc true|false`; `io_ctr_ports NAME`, `io_ctr_caps NAME` (added capabilities), `io_ctr_privileged NAME`; `io_br_netfilter check|load`.

**Constraints**: no container log, host name, address or API body is printed; no password in a file or label; nothing removes the table while an app container exists; no other app is named or handled; the script must not contain text that `tests/tailscale-image.sh` reads as a Tailscale CLI call.

**Tests**: `tests/opi-honeygain.sh` with every `io_*` stubbed and `tests/integration/honeygain-apply.sh`, covering the test plan rows for the ACs above (including `Before=docker.service`, `WantedBy`, `enable`, `systemd-analyze verify`, the planted DNAT rule, forwarding through another interface and a veth named `tailscale0`, two containers that cannot reach each other, unknown members, takeover to `earn-net` and rollback to `honeygain-net`, and the CPU arithmetic); write the tests first.

### S4. Workflow and docs (US4)

**Goal**: the owner can dispatch `check` and `apply`.

**Files**: row S4. No pin file: S2b must have published `current` first.

**Work**: the workflow contract; golden copy; `tests/repo.sh`: third entry in `check_tailnet_name`, shape check (trigger, `if:`, guard step, no `${{ }}` in `run:`), golden and old-image checks; the S2a resolve step; README with the owner actions, dashboard check, `check` schedule, console or LAN restore (FR-011), removal steps and the weaker-rules warning; `CLAUDE.md` names the third joined workflow and "never dispatch".

**Accept**: AC-028 to AC-031, AC-034, FR-016 to FR-018.

**Tests**: `tests/opi-honeygain.sh` runs the workflow's `run:` blocks against stubbed `dilu-ssh`, registry and API; `tests/repo.sh` mutation fixtures.

## Test plan (qa)

| AC | Where | What must be shown |
|---|---|---|
| 001 | `smoke.sh`, `tests/honeygain-image.sh` | 18,500,000 passes, one more fails; both platforms |
| 002, 003, 004 | `smoke.sh`, Dockerfile `RUN` | clean listing, non-root; a removed library fails the build (try once in S1, then revert); `--network=none`, no credential |
| 005, 006 | `tests/image-workflow.sh`, `tests/repo.sh` | two platforms, version and `sha-` tags, record, no `latest`; `publish` for honeygain only, Tailscale only, both, and one job failed; a failed platform gives no manifest and no record; crossed artifact rejected; QEMU rules |
| 007, 008 | stub | `check` calls no writing `io_*`; each `change` kind; usage, with the CPU arithmetic on given `usage_usec` and interval (200000 over 10 s is 2.00) and `unknown` without the file; `health` line for running, stopped, OOM, missing lock, unreadable |
| 009, 010 | stub | one case per preflight code; each failing `nft -c` probe names its feature; a route through `tailscale0` is `network`; 199 MB fails, 200 passes |
| 011, 012 | stub, workflow blocks | missing and newline values stop before `dilu-ssh`; 56 passes, 57 and `a b` fail; empty uses host name |
| 013 to 015 | stub | 6 hex suffix equals hostname and `-device`; converged restarts nothing; changed password replaces; `.Args` comparison; no label holds a hash; never two running |
| 016 | stub, CI | exit, OOM and restart in the settle window for install, takeover, replace |
| 017, 018 | stub with fake clock, CI | 299 s confirm keeps, 301 s rolls back; kill after every step, including between installing `run.sh` and writing `changing`; boot rollback; supervisor refuses on `changing` after boot and on `rollback-failed` |
| 019, 020 | stub, CI | each previous kind restored; state written after the lock load and before the supervisor start; a supervisor that does not stay active gives `rollback-failed`; after a takeover rollback the old container has restart `no`, runs under the enabled supervisor with `mode` `restored`, and a second network stops it; no step touches the volume; units carry `Before=docker.service` and `WantedBy`, and `systemctl enable` is called; `systemd-analyze verify` passes on the generated units |
| 021 | stub | second run busy; Tailscale pending blocks honeygain and the reverse |
| 022, 023, 027 | `honeygain-apply.sh` | the probe uses the script's own network and lock functions, resolves through `127.0.0.11`, and a counter on `br-earn` shows the query crossed it; AdGuard passes, others and the host's own resolver fail; `doh4` address blocked on 443 and on another port; with AdGuard's listener down, lookup fails |
| 024 | `honeygain-apply.sh` | private, shared-range, link-local, multicast, broadcast, Pi-own and IPv6 targets fail; a public address routed through a second interface or through a veth named `tailscale0` fails; TCP 25 fails; with a planted DNAT rule that rewrites a public test address to a private target, and another to the host itself, both fail from Honeygain and succeed from a second container |
| 025 | `honeygain-apply.sh` | the runner and a second container reach every target, and a namespace on another interface forwards to them, including out through the veth named `tailscale0` |
| 039 | `honeygain-apply.sh` | two containers on `earn-net` cannot connect by TCP, UDP or ping, checked with the lock alone (a scratch network of that name with inter-container communication on) and with Docker alone (table deleted); the same pair on a control network can |
| 040, 041 | stub | each member fault (unknown name, DNS, second network, port, capability, privileged) stops Honeygain; network and lock stay while any app or attached container remains and go when none does |
| 042 | stub, CI | takeover confirmed leaves `earn-net` only and no `honeygain-net`; unconfirmed returns the old container to `honeygain-net`, locked, and removes an empty `earn-net` |
| 026 | `honeygain-apply.sh` | `systemctl restart docker`: table present before `StartedAt`; with a broken `lock.nft` a stopped container stays stopped, a running one stops, Docker stays up; `nft flush ruleset` stops the container within 10 s; `config-mismatch` on a second network |
| 028, 029 | `tests/repo.sh` | mutated workflow, script, extra joined file, non-owner, non-main all fail |
| 030, 031 | stub | four bad lookups end before SSH; sentinel email, password, device, suffix, address and log text never appear in output or CI argv; `::add-mask::` and `::error` lines from a device command are dropped |
| 032 | stub, CI | no file under the state folder or `/run` holds the sentinel password in any terminal state; `honeygain-next` absent |
| 033, 035 | `tests/image-update.sh` | listed under S2a and S2b |
| 034 | `tests/opi-tailscale.sh`, `tests/opi-honeygain.sh` | `current` resolved once before SSH; each bad answer ends red; version and digest printed |
| 036 | CI | install, takeover of a deployment made by a copy of the old script's commands, confirm, missed confirm, failing container |
| 037, 038 | live, owner | one new active device within 30 minutes; at most 40 MiB and 2% CPU after 10 minutes |

Harness rules: the network namespace targets must not use cloud metadata or wireserver addresses, or anything that overlaps the runner's NIC or Docker subnets (pick another address in `169.254/16` for link-local). Run the `nft flush ruleset` case last, or restart Docker after it. The stand-in image is a digest-pinned BusyBox whose entrypoint accepts the client's flags and sleeps or exits on demand. Overrides: `io_arch`, `image_re`, `confirm_secs` and `io_uplinks` (the harness veth). Forwarded test traffic needs its own accept rules in `DOCKER-USER`.

## Invariants (property tests)

1. After any prefix of `apply`, `change` or `rollback`, followed by a boot, at most one of `honeygain`, `honeygain-previous`, `honeygain-next` runs.
2. Every state the scripts reach with a running Honeygain container has the nftables table loaded and the supervisor watching it, restored old deployments included.
3. Every output line matches the grammar, whatever a device command prints.
4. No output, label, state file, unit file or CI argv contains the password or the device suffix. Docker's own record of a container is the exception.
5. `rollback` run any number of times ends in the same state as once.
6. `apply` twice with the same inputs: the second reports `change none` and calls no writing command.
7. Traffic from `br-earn` or `br-honeygain` reaches nothing on the Pi or on the same bridge, and leaves it only if the destination (before and after any DNAT) is public, not in `doh4`, not DNS outside the two AdGuard addresses, not TCP 25, and the egress is an uplink other than `tailscale0`.
8. Traffic on any incoming interface but those two gets no drop from this table.
9. `check` performs no write for any device state.
10. The image reference a workflow passes to a Pi script is `docker.io/sudtanj/<name>:<x.y.z>@sha256:<64 hex>` or nothing is passed.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Build | upstream adds a library | smoke `RUN` | nothing publishes, PR red | 003 |
| Build | QEMU or binfmt pull fails | build error | `build-honeygain` red; other images publish | 005 |
| Publish | one platform push fails | digest check | no manifest, no record | 006 |
| Daily check | upstream or registry down or odd answer | exit code, regex | red, no dispatch | 035 |
| Publish | `current` push fails, or `main` moved | digest check, head check | `current` stays; next daily check dispatches again | 005 |
| Deploy | `current` missing or unreadable | shape checks | red before SSH | 034 |
| Lookup | device offline or ambiguous | `find_pi` | red before SSH | 030 |
| Preflight | old subnet or bridge differs | inspect | `fail network` | 009 |
| Preflight | Pi routes through an exit node | `ip route get` | `fail network` | 009 |
| Preflight | kernel lacks an nftables feature | `nft -c` probes | `fail firewall-*`, nothing changed | 009 |
| Arm | install, timer or unit write fails | exit code | saved copies put back, `rolled-back` | 018 |
| Arm | power loss after `run.sh` is installed, before `changing` | config check | old container runs if it still matches, else stopped `config-mismatch`; next `apply` repairs | 018 |
| Create next | wrong flag, disk full | exit code | restore now | 018 |
| Lock load | `nft -f` fails | exit code | supervisor does not start the container | 026 |
| Start | client exits | settle | restore | 016 |
| Running | client exits or is OOM-killed later | `docker wait` | restart after 60 s, counted in `health` | 008 |
| Running | second network, changed DNS | 60 s check | stopped, `config-mismatch` | 026 |
| Running | unknown container on `earn-net` | 60 s member check | Honeygain stopped, `config-mismatch`; the other container untouched | 040 |
| Lock load | `br_netfilter` cannot load | sysctl read back | load fails, nothing starts | 039 |
| Confirm | `honeygain-net` still has a member | `network rm` exit code | `warn cleanup-incomplete`, stays locked | 042 |
| Running | ruleset flushed or nftables stopped | `PartOf`, 5 s poll | stop, reload, restart | 026 |
| Running | uplink changes | poll | reload lock | 024 |
| Running | Docker restarts | `PartOf` | supervisor restarts after Docker | 026 |
| Change | SSH drops, run cancelled | timer | confirm or rollback | 018 |
| Change | reboot or power loss | boot unit | roll back | 018 |
| Rollback | lock cannot load, or supervisor does not stay active | presence and `is-active` checks | stopped, `rollback-failed` | 020 |
| Confirm | a cleanup remove fails | exit code | `warn cleanup-incomplete`, stays confirmed | 020 |

## Pre-mortem

It shipped and broke. The likeliest causes:

1. **The client needs something the small image dropped.** Prevention: dependency closure measured above, settle check, automatic rollback on exit. A silent idle client shows only in the dashboard, so the owner checks it after the first `apply` and whenever the logged version changes.
2. **The lock blocks something the client needs** (local discovery, a DoH bootstrap in `doh4`, IPv6). Prevention: rollback covers a crash; AC-037 and the `health` line cover the rest. Fix by a reviewed change, never a run-time option.
3. **The Pi's kernel or firewall differs from the runner's** (no `nft_fib`, interval sets or cgroup memory). Prevention: `check` first and the `nft -c` probes; failing closed otherwise.
4. **Honeygain bans or rejects** (redistribution, many stale devices). Prevention: none in code; dashboard check.
5. **A takeover rollback meets an old deployment in an unexpected shape.** Prevention: preflight refuses unknown network shapes; `check` runs first; `rollback-failed` keeps everything and the README gives console steps.
6. **A bad upstream release goes straight to `current`.** Prevention: settle check and rollback catch a crash; the run log names the digest; holding back is documented.

## Edge cases (feiyi-edge-cases)

| Group | Items |
|---|---|
| Inputs | empty, newline, 56/57 characters: handled (011, 012). Unicode device name rejected by the pattern; shell characters in a password pass as one quoted argv item (stub row). Malformed registry, API, pin: handled (030, 035). Several matching devices refused (030). |
| Updates | no `current` yet: daily check dispatches, Pi run ends red. Two publishes racing: head-of-`main` gate; a stale winner is rebuilt next day. `current` moving between `check` and `apply`: both runs print their digest. Docker Hub or upstream slow: 30 s timeouts, red. Handled (005, 033 to 035). |
| State | first install, takeover of older data, crash mid-change, partial failure, retry: handled (014 to 020, invariants 1, 5, 6). |
| Time and concurrency | double run, cross-script lock, monotonic timer, confirm against timer (both take the flock), timeouts on every `docker`, `nft`, `systemctl` and API call: handled (017, 021). Wall clock only for the device key expiry on the runner, as in 022. |
| Shared network | unknown member, second app absent, both networks present, old network left behind: handled (039 to 042). A /27 outlasts the planned eleven apps. |
| Resources | disk 199/200 MB, one 1 MB log, one previous container, two images, 64 MiB: handled (010, 038). Volume growth and connection count are not capped (R11, R12). |
| Permissions | owner-only dispatch, root script behind a golden copy, values re-validated on the Pi: handled (028, 029, 031). The script never reads or writes inside the volume. `ps` shows the password: accepted by the spec. |
| UI | the run form's one choice input applies. Empty, loading and offline states: N/A, no UI; an offline Pi ends red (030). |

## Rollout and rollback

### Owner actions

| Action | Before |
|---|---|
| Check that the Docker Hub token can push `sudtanj/honeygain` | S1 merge |
| Require `test` and `scope` on `main`, and `honeygain-apply` after S3 | S2a, S3 |
| Confirm that agent tokens cannot dispatch workflows or push branches that change them | S4 |
| Stop `infrastructure-tools` rebuilding `sudtanj/honeygain` weekly, and remove or exclude `init-honeygain` from its Orange Pi script runner, which defaults to it | first `apply` |
| Check the Bitwarden account can read the three `HONEYGAIN_*` keys | first `check` |
| Set `OPI_SSH_HOST_KEY`; this run carries the Honeygain password | first `check` |
| Turn off router WAN administration and NAT hairpin, review port forwards | first `apply` |
| Have console or LAN access ready, then say the Pi may be touched | first `apply` |
| Recommended, not a gate: move the Pi workflows' BWS token into a `main`-only environment and delete the repository-level secret | a future spec (it covers 022 too) |

### Rollout

1. Merge S1; confirm the manifest reads without login and note the record.
2. Merge S2a (wait for its publish to create `tailscale:current` before any `opi-tailscale` dispatch), S2b, S3, S4.
3. Owner: dispatch `check`, read the report, dispatch `apply`, look for one new device in the dashboard.
4. Owner: run `check` after 10 minutes (SC-002, SC-003), at day 1, day 7 and after each `apply`, and read `health` with the dashboard. No scheduled job contacts the Pi.

### Rollback

- Before confirm: automatic.
- A bad image after confirm: "Holding back a bad release" under Contracts.
- A bad script: revert on `main`, then `apply`.
- A bad S1, S2a or S2b: revert. Published tags stay.
- After confirm there is no automatic way back to the `infrastructure-tools` deployment.

Removal on the Pi, by hand: `systemctl disable --now` for `opi-honeygain`, `opi-honeygain-rollback.timer` and `opi-honeygain-boot`, and `systemctl stop` for the change and rollback services; `docker rm -f honeygain honeygain-previous honeygain-next`; then, only if no other app uses the network, `opi-earn-lock`, `nft delete table inet opi_earn`, `docker network rm earn-net honeygain-net` and `/var/lib/opi-earn`; delete the unit files and `/var/lib/honeygain-deploy`; `systemctl daemon-reload`. In the repository, revert in reverse order.

## Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| Third tailnet-joined workflow | deploys to the Pi | a mode in `opi-tailscale.yml` mixes two secret sets and two golden files |
| Third image job | keeps the closed binary away from other images' artifact | the shared job lets it poison them |
| Container-less update and CI apply jobs | need Docker, `gh`, systemd, nftables | dilu-runner has none |
| Private range literals in two files | the lock must name what it blocks and keep the old network | building them at run time hides them from the check and from review |
| QEMU action | proves the arm64 client starts | static checks do not |
| Moving tag `current` and a resolve step | the Pi needs the newest digest without a commit | a pin needs a pull request Actions may not create |
| Supervisor and lock units | lock before first packet, fail closed, stay locked and watched after a restore | Docker restart policy races the lock |
| A second script, `earn-net.sh` | the owner's apps share one lock | copying the lock into each app script |

## Infrastructure assessment

From the devops review of the first draft. No new paid service.

| Area | Decided |
|---|---|
| CI | new job `honeygain-apply` and new stub tests; `test` must stay under 10 minutes |
| Build and publish | new job `build-honeygain`, one more artifact and record; the existing Docker Hub account |
| Deploy | dispatch only; the OAuth and SSH keys of spec 022 |
| Pi | new supervisor, lock, change, rollback and boot units, one nftables table, one state folder; needs `nft_fib`, interval sets, IP option matching (probed by preflight, unverified on the Pi) and cgroup memory |
| Capacity | container 0.25 CPU and 64 MiB, plus a bash supervisor polling every 5 s; 200 MB free disk; two images kept. SD writes only at changes, reloads and exits |
| Monitoring | `health` line in `check` and `status`, plus the Honeygain dashboard. No scheduled Pi contact |
| Rollback | see Rollout and rollback |

| Devops finding | Disposition | Step, AC |
|---|---|---|
| 1 tests fail `public.sh` (blocker) | tests build addresses from fragments; the allow-list covers only the script and its golden copy (D3) | S3 |
| 2 supervisor not enabled (blocker) | enable, record, disable and delete on a first-install rollback | S3; AC-019, 026 |
| 3 no health signal (blocker) | `health` line, owner check schedule | S3, S4; AC-008, SC-004 |
| 4 QEMU action caches (blocker) | four pinned settings and rules | S1; AC-003 |
| 5 QEMU before buildx, name it in 2.5.0 | done; the amendment moved to S1 | S1; FR-020 |
| 6 usrmerged loader paths | real paths | S1; AC-003 |
| 7 refuse on bad states | `supervise` refuses; `lock` does not (see Threat model) | S3; AC-018, 026 |
| 8 restart storm, polling | `RestartSec=60`, `docker wait`, 5 s table poll | S3; AC-016 |
| 9 bump parameters | obsolete: no bump pull requests (D10) | none |
| 10 expired record | obsolete: nothing reads the record to deploy | none |
| 11, 12 old repo still deploys; checks not required | owner actions | rollout |
| 13 `feiyi-pins.sh` paths | build-all list only; the push `paths:` entry would do nothing | S1; AC-005 |
| 14 harness addresses and order | harness rules | S3; AC-024, 026 |
| 15 removal steps | full list, no way back after confirm | S4; FR-011 |
| 22 size measurement | gate set from `docker save` numbers; registry sum reported | S1; AC-001 |

## Threat model

**Assets**: Honeygain account, home network, tailnet, root on the Pi, `BWS_ACCESS_TOKEN`. **Actors**: a hostile Honeygain release, a stranger whose traffic the client relays, a hostile upstream or base image, a pull request or branch author, another local user on the Pi.

| Security finding | Decided | Step, AC |
|---|---|---|
| H1 takeover rollback drops the lock | table kept, loaded before Docker, old container supervised (D5) | S3; AC-019, 024, 026 |
| M2 hostile volume tree | closed by not touching the volume (D9) | S3; AC-019 |
| M3 unbounded volume | accepted (R11) | none |
| M4 egress interface unfiltered | forward chain (D7) | S3; AC-024 |
| M5 DoH on other ports | drop everything to `doh4` (D6) | S3; AC-023 |
| M6 container config drift | verify before start and every 60 s | S3; AC-022, 026 |
| M7 closed binary in the shared build job | `build-honeygain` with its own artifact | S1; AC-003, 005 |
| M8 bump review is blind | superseded: no review at all (R15); bounded version parts | S2a, S2b; AC-035 |
| M9 branch workflows can read the token | out of scope: recommended owner action and a future spec; it predates 023 and affects 022 | none |
| L10 exported secrets | unexported variables, `export -n` | S3, S4; AC-031 |
| L11 password hash in a label | compare `.Args` | S3; AC-014 |
| L12 router hairpin | owner action | rollout |
| L13 nftables stop | `PartOf`; manual flush accepted | S3; AC-026 |
| L14 SMTP, connection flood | drop TCP 25; no connection cap (R12) | S3; AC-024 |
| L15 SSH host key | owner action | rollout |
| L16 source routing | drop `lsrr`, `ssrr` | S3; AC-024 |
| L17 probe fidelity | script's own functions, counter, failing-lock case | S3; AC-022, 026 |

The script's output rules (fd redirect at start, change ID stripped from the log) are in Contracts "Script".

Two findings are applied with a limit:

- **M6**: the review asked for the configuration check on each poll. It runs before every start and every 60 s, because a `docker inspect` every 5 s costs CPU on the Pi, and changing a container's network needs Docker access, which already means root.
- **Devops 7**: the review asked `lock` to refuse on `rollback-failed` or `changing` as well. Only `supervise` refuses. Refusing to load the table would leave a restored container unlocked, against H1.

## Accepted risks

- **R1 Redistribution: accepted by the owner.** Honeygain's terms forbid republishing; the owner keeps public `sudtanj/honeygain` and accepts the risk of suspension or takedown. The build also uploads the image as a workflow artifact for one day. If the owner changes this later: a private repository needs a pull token on the Pi, a separate publish path and a pin job that trusts the record alone; building on the Pi publishes nothing.
- **R3** The DoH list is incomplete, and the client may reach DoH on a shared CDN address.
- **R4** The client is closed source and relays strangers' traffic from the home address. The home router's public address stays reachable until the owner turns off hairpin.
- **R5** Confirmation proves reachability, not earnings.
- **R6** A manual `nft flush ruleset` leaves up to 5 s without the lock. If the lock unit fails at boot, the supervisor does not start the container.
- **R7** Password readable by local users on the Pi and in Docker's record (accepted in the spec).
- **R8** No test logs in. A new version's first proof is the dashboard.
- **R9** `-tou-get` may need the network (S1 finds out; fallback `-h`).
- **R10** Libraries come from `cc-debian13` while the client was built against upstream's Debian trixie; a mismatch would fail the smoke `RUN`.

R2 (the AdGuard secondary address) is closed by D1.
- **R11** `honeygain-data` can grow without limit, and a bad release can leave state that the old release cannot read; rollback does not undo it. Upgrade path: a size-limited tmpfs once we know what the client writes.
- **R12** No cap on the client's connections; a flood can fill the Pi's connection table.
- **R13** The Pi workflows' BWS token stays a repository secret until the future spec.
- **R14** Kernel support on the Pi is unverified; see the assumption under Preflight.
- **R15** Accepted by the owner: no review between upstream and the Pi. Whoever can push to the Docker Hub repository, or a bad upstream release, controls what the next `apply` runs; the reviewed digest pin that limited this is gone. Mitigations: owner-only dispatch, the digest in the log, the container limits and the network lock.
- **R16** Rolling back after confirm takes a hand retag; there is no workflow input for an older digest.
- **R17** Apps that join later share one lock: a bug in `earn-net.sh` reaches all of them, and ARP between members is open.

## Critic review

Findings on the plan at 9582d56 and what changed. D10 came later and removed the bump pull requests, so rows 12 and 13 now apply to the daily build.

| # | Finding | Change |
|---|---|---|
| 1 blocker | publish wiring | build outputs, `publish` condition, conditional downloads into two directories, merge after the name check |
| 2 major | DNAT after the raw hook | `input` drop, destination rules repeated in `forward`, CI case |
| 3 major | restored container unlocked | runs under the supervisor with restart `no`, `mode` file, install before enable |
| 4 major | volume safety over-built | copy, restore, cap and watcher removed (R11) |
| 5 major | CPU from a sample | `cpu.stat` over a known interval |
| 6 major | S5 out of scope | removed (R13) |
| 7 major | exit node | preflight route check |
| 8 major | spec text behind | spec.md updated |
| 9 major | two criteria partly tested | unit assertions, `systemd-analyze verify`, forwarding cases |
| 10 major | kernel support assumed | assumption stated, named probes, `ct count` dropped |
| 11 minor | early restore success | load, write state, start, check |
| 12 minor | bump over-builds | library and size report removed |
| 13 minor | AC-035 | newest version or nothing |
| 14 minor | push path | removed |
| 15 minor | client address, grammar test | dropped; `note`, `usage`, `health` tested |
