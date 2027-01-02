# Implementation Plan: PacketStream on the Orange Pi, built here and deployed by hand

**Branch**: `opi-packetstream-plan` | **Date**: 2027-01-02 | **Spec**: [spec.md](spec.md) | **Tasks**: [tasks.md](tasks.md)

Status: revised after the security and devops assessments and the critic review of 2f8b68b. Research, data model and contracts live in this file, as in specs 022 and 023.

## Hard rules

1. Nobody dispatches `opi-packetstream.yml` until the owner says so, in `check` mode too. No agent contacts the Pi.
2. Pull request and push CI never contacts the Pi, never uses the real CID, and runs the PacketStream binaries only with no network.
3. No tracked file, log, summary, artifact or error message holds the CID, device name or suffix, an owner address, a tailnet name or container logs.

## Summary

Build `sudtanj/packetstream` here on `distroless/static` from the client PacketStream lists in its signed catalog, publish it for arm64 and amd64, and let a daily job rebuild it. Deploy it with `scripts/opi/packetstream.sh` on 023's `earn-net` and lock. The script is sent after `honeygain.sh`, which is parameterised in place: `packetstream.sh` sets variables and redefines hooks.

The client runs directly as the entrypoint (NC-1). Static reading of `psbootstrap` v1.0.1 from the official arm64 archive (nothing was run) shows a role manager that downloads artifacts into slots under `/var/lib/packetstream` and executes them there, which the spec forbids. Gate G1 confirms this and that the client runs under the restrictions. If `psbootstrap` starts the client from the image instead, stop and re-plan.

## Technical Context

- **Execution Environment**: `docker.io/sudtanj/dilu-runner` by digest. Exceptions: the image jobs (a fourth: `build-packetstream`), the daily update job and the CI apply job, on bare hosted runners. The Pi script uses the Pi's own tools.
- **Language**: bash 5.3 builtins in CI; bash on the Pi; one Dockerfile. `jq`, `openssl`, `curl` and `sha256sum` on the hosted runner only, in `upstream.sh`, `fetch.sh` and `test.sh`.
- **Secrets**: `PACKETSTREAM_CID`, `PACKETSTREAM_DEVICE?`, and spec 022's Pi access keys. No new key type.
- **Dependencies**: as 023.
- **Storage**: `/var/lib/packetstream-deploy` on the Pi (mode 700). The container's state area is a tmpfs; there is no volume.
- **Testing**: `tests/*.sh` in dilu-runner; `docker-images/packetstream/{test,smoke}.sh` in the image job; `tests/integration/packetstream-apply.sh` on a hosted runner.
- **Target**: Orange Pi Zero 3, `aarch64`, SD card.
- **Constraints**: container 0.25 CPU, 128 MiB (target at most 96 MiB used), 64 processes; 5 minute confirm window; `test` job limit raised from 10 to 15 minutes; the planning VM runs no docker, make, go or test suites but `tests/public.sh`.

## Constitution Check

| Gate | Result |
|---|---|
| I. Runs in dilu-runner by digest | Violation until amended (2.8.0, P1): a fourth joined workflow, a fourth image job, two more bare-runner jobs. |
| II. Only the CI secrets Principle II names | Pass. Only `BWS_ACCESS_TOKEN`. Principle II gains: readers of the token also reach the PacketStream CID. |
| III. Nothing private in public logs | Pass. Fixed output grammar, no container logs. |
| IV. Simplicity | Pass with the rows in Complexity Tracking. |
| V. Every criterion has a test | Pass. See the test plan; AC-044 and AC-045 are live. |
| VI. Public repository | Pass. One more private subnet literal, in `earn-net.sh` and its golden copy only, added to the `tests/public.sh` allow-list. |
| VII. Lean runs | Slower: one image job and one apply job, both parallel, and `test` may now run up to 15 minutes. See "CI runtime budget". |

Re-checked after design: no further violation.

## Research

Measured or read on 2027-01-02. Nothing from PacketStream was executed.

| Fact | Evidence |
|---|---|
| Catalog: `schema` 1, `sequence` 3, `trust_generation` 1, client v2.5.2, supervisor v1.0.2, previous client v2.5.0 | `wget` of `dist/linux-v1/catalog.json` |
| `version.json` says v2.5.2 | `wget` of `dist/version.json` |
| The catalog has a detached signature (`dist/linux-v1/catalog.signatures.json`, ed25519) and `trust.json` names its key; `trust.json` is signed by two further keys | `wget` of the three files. Not verified: the planning VM has no `openssl`. |
| arm64 client: 15.3 MB, 8.16 MB gzipped, static ELF | downloaded, hash matches the catalog |
| The bootstrap archive holds `ca-certificates.crt`, `psbootstrap` and an empty state directory | `tar -t` |
| `psbootstrap` fetches the catalog, trust and signatures, keeps slots A and B under the state volume, and sets `PS_UPDATE_MODE=docker_supervisor` | strings and Go symbol names (`linuxupdate.RoleManager`, `slots`, `Downloader`) |
| The installer runs `--restart=always`, a named volume, `/tmp` tmpfs 16 MiB | installer script |
| `sudtanj/packetstream` on Docker Hub has tags `latest` and `v0.1.0` to `v0.1.11`, no `current` | anonymous registry read |
| `honeygain.sh` ends with a guard that calls `main` when read from stdin, so a second script sent after it needs that guard narrowed | 023 S3 at `57b1c82` |

Not known: whether the client runs without `psbootstrap` at this version (the `infrastructure-tools` image does so with whatever `psclient:latest` holds), what it writes to `$HOME`, its memory use, and whether `client-dl` redirects. G1 answers the first two offline; `fetch.sh` answers the last by refusing redirects. Only the live run shows memory use with traffic and that PacketStream accepts the client.

### Decisions

| Decision | Chosen | Rejected |
|---|---|---|
| Base | `distroless/static-debian13:nonroot` by digest | copying `psbootstrap`'s one-layer image (unsigned tarball load, no gain) |
| Download and check | `upstream.sh` resolves, `fetch.sh` downloads and checks size and SHA-256, the Dockerfile only copies | `ADD --checksum` (no size check); downloading in `upstream.sh` (the daily check would fetch 15 MB twice to compare a few lines) |
| Authenticity | pin the catalog public key; any signature failure fails the resolve | TLS only; verifying `trust.json`'s root signatures (the root keys are only inside `psbootstrap`) |
| What `publish` trusts | its own run of `upstream.sh`, and the binary hash it reads out of both loaded images | tags and versions from the build artifact (the job that made it ran the closed binary) |
| Where the closed binary runs in CI | its own job `build-packetstream` and artifact, as `build-honeygain` | the shared `build` job (a hostile binary could poison other images); a matrix over both closed jobs (renames 023's job and rewrites its rules) |
| State area | tmpfs, `noexec`, 16 MiB, counted in the 128 MiB cap | a named volume (no size limit); 64 MiB (with the heap it passes the cap) |
| Deploy code | parameterise `honeygain.sh` in place and send `packetstream.sh` after it | extracting `earn-app.sh` (moves most of 850 lines, changes the Honeygain workflow and waits for 023 S4); a copy of `honeygain.sh` (every fix made twice) |
| `psclient` container found | refuse; the owner removes it | taking it over (it could only be restored stopped, so there is nothing to keep) |
| CID into the container | `CID="$cid" docker create -e CID` | `-e CID=value` (on the process list); an env file on disk |
| Rolling back a confirmed release | `apply` with a `digest` input | retagging `current` by hand (needs the Docker Hub token outside CI, and the next build moves it back) |

## Architecture

```text
image:   catalog (signed) -> upstream.sh -> fetch.sh -> job build-packetstream -> publish (re-resolves, re-hashes) -> manifest + current
updates: packetstream-versions.yml -> image-update.sh packetstream -> dispatch docker-images.yml
deploy:  opi-packetstream.yml -> registry (current or digest -> version, digest) -> dilu-ssh -> bash -s
         stdin: OPI_IN_APP=packetstream and inputs, earn-net.sh, honeygain.sh, packetstream.sh
Pi:      opi-earn-lock (before Docker) -> supervisor opi-packetstream.service -> container on earn-net
         rollback timer (300 s) and boot unit revert anything unconfirmed
```

## Shared pieces and merge order

| Shared file | 023 owner | What 024 changes | 024 step |
|---|---|---|---|
| `scripts/opi/earn-net.sh`, golden | S3 | `EARN_APPS` gains `packetstream`; per-app old network names (below); `EARN_VARS` | P3 |
| `scripts/opi/honeygain.sh`, golden | S3 | parameterised in place; behaviour and output unchanged but for the other-app pending check and the lock restore rule | P3 |
| `scripts/opi/tailscale.sh`, golden | S3 | busy while a PacketStream change is pending | P3 |
| `.github/workflows/docker-images.yml` | S1, S2a | job `build-packetstream`; `publish` takes a third artifact and verifies it itself | P1 |
| `scripts/ci/image-update.sh` | S2a | opt-in red exit when the last build failed | P2 |
| `.github/workflows/ci.yml` | S3 | `test` timeout 15 minutes (P1); job `packetstream-apply` (P4) | P1, P4 |
| `tests/repo.sh` | all | rules per step; constitution version string | P1 to P5 |
| `.specify/memory/constitution.md` | 2.7.0 in S3 | 2.8.0, or the next free number | P1 |
| `tests/public.sh` | S3 | the `packetstream-net` subnet in the allow-list | P3 |

**Merge order.** G1 can start now and is never merged. P1 and P2 depend on no open 023 step; each takes the next constitution number and rebases on whatever has merged. P3 needs 023 S3 on `main`. Then P3, P4, P5, one pull request each; P5 copies 023's `opi-honeygain.yml` (S4). Before branching any step, run `git fetch` and read the merged files: this plan was written against S3 at `57b1c82`, still unmerged.

**The shared lock.**

- `earn-net.sh` names each app's old network: `HG_OLD_NET`, `HG_OLD_BRIDGE`, `HG_OLD_SUBNET` for `honeygain-net`, and `PS_OLD_NET`, `PS_OLD_BRIDGE` (`br-pstream`), `PS_OLD_SUBNET` for `packetstream-net`. The ruleset lists `br-earn` and both old bridges, with a same-bridge drop for each, and reads the same whichever app sends it. Each app script sets `OLD_NET`, `OLD_BRIDGE` and `OLD_SUBNET` from its own three.
- `restore_files` never restores `lock.nft` or `lock.sh` over one that loads (`lock.sh load` succeeds), and never deletes them. Only `earn_remove` deletes a lock.
- PacketStream's preflight refuses `lock-outdated` when the installed `lock.nft` text differs from `earn_ruleset` and the Honeygain supervisor is active. This covers the P3 transition: after P3 merges, the owner runs `opi-honeygain` `apply` once (it reports `repair` or `replace`), which also installs the new `run.sh` and its restore rule.

## Contracts

### Resolve (`docker-images/packetstream/upstream.sh`)

Writes `versions.env` and `tags` (both gitignored), in the grammar `image-inputs.sh` reads:

```text
PS_VERSION=x.y.z          PS_SEQUENCE=n          PS_TRUST_GENERATION=n
PS_SHA256_AMD64=<64 hex>  PS_SIZE_AMD64=n
PS_SHA256_ARM64=<64 hex>  PS_SIZE_ARM64=n
STATIC_SHA256=<64 hex>
```

`tags` is `x.y.z` then `current` (the upstream `v` is stripped).

**Signature first.** Download `catalog.json` once to a file, verify that file against `catalog.signatures.json` with the key in the committed `catalog-key`, then parse the same file. The fetched `trust.json` is never a source of keys. No signature, a signature by another key, or a changed byte fails. If G5 cannot establish the signed form, stop and ask the owner; there is no TLS-only fallback.

**Every value is matched before use**, in the catalog, in `version.json` and in the label of `current`, and no unmatched string reaches `(( ))`, `[[ -lt ]]` or a URL:

| Value | Form |
|---|---|
| `schema`, `sequence`, `trust_generation`, size | `^(0\|[1-9][0-9]{0,8})$` |
| version | `^v?(0\|[1-9][0-9]{0,2})(\.(0\|[1-9][0-9]{0,2})){2}$` |
| SHA-256 | `^[0-9a-f]{64}$` |

Rules, each red (exit 1, no files left): any file unreachable or unreadable, or answering anything but 200; signature failure; a value off its form; `schema` not 1; `version.json` and catalog name different client versions; `linux_amd64` or `linux_arm64` missing; `path` not equal to `dist/linux-v1/blobs/sha256/<sha256>`. Against the label of `current`: `trust_generation` differs, `sequence` lower, client version older. Only "there is no `current` tag" skips these; a `current` with a missing or malformed label is red. If the committed file `hold` exists (one number) and `sequence` is above it, exit 3 with a notice and build nothing. The base is taken by index digest with both platforms (`index_digest`).

Downloads go through one local wrapper: `curl --proto '=https' --max-redirs 0` with a size cap, to URLs that begin `https://client-dl.packetstream.io/`, and it requires `%{http_code}` to be `200`, because `--max-redirs 0` alone does not fail a 3xx. `io_fetch` in `feiyi-io.sh` follows redirects and keeps doing so for its other users.

A key rotation turns the daily job red until the owner commits the new key.

### Fetch (`docker-images/packetstream/fetch.sh`)

Reads `versions.env`, downloads both blobs with the same wrapper capped at the expected size, checks size then SHA-256, and writes `client-amd64` and `client-arm64` (gitignored) beside the Dockerfile. Any mismatch removes both and exits non-zero. It runs no downloaded file.

### Build job

`build-packetstream` runs `docker-images/packetstream/test.sh` first, then resolve, `fetch.sh`, both builds, size, smoke and the artifact `images-packetstream`. `upstream.sh` exit 3 (hold) ends the job green with `passed=0` and `failed=0`.

`test.sh` uses the runner's real `openssl`, `jq` and `sha256sum`, which dilu-runner does not have. It generates an ed25519 key, signs fixture catalogs with it, points the resolver at that key and at local files, and covers AC-001 and AC-041: signature, hash, size and catalog cases. `tests/repo.sh` requires the step and its place before the resolve.

### Publish

`publish` runs `upstream.sh` from its own checkout, before the Docker Hub login, only when the PacketStream artifact passed (`passed` is not `0`), and takes tags, version and hashes only from that run. A failing resolve skips PacketStream alone, publishes the other images and ends the run red; exit 3 skips it and stays green. After loading each PacketStream image it does `docker create`, `docker cp` of `/usr/local/bin/psclient`, and never starts it. It requires, for both platforms: the SHA-256 equals its own resolved hash; entrypoint, user (`65532:65532`), empty `Cmd`, the `ENV` of "Image" and the upstream and version labels equal the expected values. Anything else, including upstream having moved between the jobs, publishes nothing for PacketStream. Just before tagging `current` it reads the label of `current` again and skips the tag if that `sequence` is higher. It writes the manifest digest to the run summary and the `packetstream-digest` artifact.

### Image

- `FROM gcr.io/distroless/static-debian13:nonroot@sha256:${STATIC_SHA256}`; `ARG TARGETARCH`; `COPY --chmod=0555 client-${TARGETARCH} /usr/local/bin/psclient`.
- `ENV PS_IS_DOCKER=true HOME=/var/lib/packetstream GOMEMLIMIT=64MiB`; `USER 65532:65532`; entrypoint `/usr/local/bin/psclient`.
- Labels: `org.opencontainers.image.version`, `io.github.sudtanj.upstream` (`versions.env` on one line, added by the build job).
- `platforms`: `linux/arm64`. The build only copies files; QEMU serves the arm64 smoke run, which shows liveness and nothing about memory.
- Size: at most 25,000,000 bytes compressed per platform (AC-005). As for Honeygain, P1 then commits a tighter compressed gate and `max-unpacked` at the measured size plus 5%.

### Container flags

`--restart no --hostname <base>-<6 hex> --network earn-net --dns 94.140.14.15 --dns 94.140.15.16 --sysctl net.ipv6.conf.all.disable_ipv6=1 --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m --tmpfs /var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532,gid=65532,mode=0700 --cpus 0.25 --cpu-shares 256 --memory 128m --memory-swap 128m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges --log-driver json-file --log-opt max-size=1m --log-opt max-file=1 --label com.centurylinklabs.watchtower.enable=false --label opi-packetstream.spec=<image>|<LIMITS> -e CID`. No published port, no volume, no override.

`noexec` stops files on writable mounts from being executed. It does not stop the binary from running code it writes into its own memory (`memfd_create`, anonymous mappings).

### Parameterised `honeygain.sh`

The three scripts arrive on one stdin in the order `earn-net.sh`, `honeygain.sh`, `packetstream.sh`. `honeygain.sh`'s last line becomes: call `main` only when it is the script being run (as now) and `${OPI_IN_APP:-honeygain}` is `honeygain`. `packetstream.sh` ends with the same call for `packetstream`. The Honeygain workflow does not set `OPI_IN_APP` and does not change. A PacketStream send without it runs Honeygain's `main`, which refuses the PacketStream image reference (`input IMAGE` or a missing Honeygain input) before any change.

Move only what names the app behind a variable or a hook. Honeygain keeps its current values and bodies:

| Variable or hook | Honeygain | PacketStream |
|---|---|---|
| `APP` (output prefix, spec label, unit descriptions, image repository `sudtanj/$APP`) | `honeygain` | `packetstream` |
| `STATE_DIR`, `CTR`, `CTR_PREV`, `CTR_NEXT`, `UNIT`, `CHANGE_MARK`, `image_re`, `LIMITS` | as today | the `packetstream` forms |
| `OLD_SCRIPT`, `OLD_UNIT`, `OLD_CHAIN`, `OLD_NET`, `OLD_BRIDGE`, `OLD_SUBNET` | as today, `HONEYGAIN-DNS` | `packetstream-dns-lock`, its unit, `PACKETSTREAM-DNS`, the `PS_OLD_*` values |
| `PEER_STATE` (other app's change record) | PacketStream's | Honeygain's |
| `settle_secs` | 20 | 60 |
| `app_env` (reads `OPI_IN_*`) | email, password, device | CID, device |
| `read_inputs`, `create_container`, `args_match`, `is_old` | as today | redefined; `args_match` compares `CID=` in `.Config.Env` and the hostname `^<base>-[0-9a-f]{6}$`; `is_old` is the network test |
| `app_preflight` (end of `preflight`) | nothing | memory, installer, `psclient`, name conflict, lock |
| `app_usage` (end of `say_usage`) | nothing | the `peak-mib` line |

Both apps refuse `apply` while the other's change is pending: after the Tailscale check, if `PEER_STATE` reads `changing` or `awaiting-confirm`, `say_state; return 13`, as for a held lock. No new output code, so the Honeygain workflow filter stays. `tailscale.sh` gains the PacketStream record beside its `honeygain_pending`.

Rules for this root code:

- `main` accepts only `APP` in `{honeygain, packetstream}`. Every removal uses `"${STATE_DIR:?}"`.
- Image listing and pruning match `sudtanj/$APP` only. Tests prove neither app removes the other's images, containers or units.
- `run.sh` for the units is `declare -p` of `EARN_VARS` and a list of the script's own variables, plus `declare -f`. A test runs the generated file with an empty environment and `set -u` for every unit mode.
- No CID, device or password variable is in either list. The script de-exports every `OPI_IN_*` value before it starts a child.

### PacketStream states on the Pi

| Found | `change` | On rollback |
|---|---|---|
| no PacketStream container | `install` | no container left; network and lock removed only if no app container exists |
| `packetstream` on `packetstream-net` (infrastructure-tools) | `takeover` | name and network back, restart `no`, supervisor in `restored` mode with the recorded DNS pair, new lock plus the old rules |
| any container whose image repository is `packetstream/psclient` | refuse `legacy-psclient`; README: `docker rm -f <name>` | |
| entrypoint `psbootstrap` without our label | refuse `installer` | |
| `packetstream` neither ours nor on `packetstream-net` | refuse `legacy-conflict` | |
| ours, same image, CID, base name, limits, lock and units | `none` | |
| ours, something differs | `replace` (the container differs) or `repair` (only the lock or units do). Both create a new container with a new device suffix | previous container |

The image repository is read from `.Config.Image` with or without `docker.io/`, tag or digest. `docker ps` or `inspect` failing is `preflight fail docker`, never "absent". Confirm removes the old container, `packetstream-net`, the unit, the script and the chain. The installer's volume is left alone; the README says how to remove it. A `watchtower` container gets `warn watchtower-present` and is not touched.

A rollback that stopped before the change unit touched anything leaves a running legacy container as it is; every path through `restore` puts it under the supervisor. The README gives the manual restart (`docker update --restart unless-stopped packetstream && docker start packetstream`) and says that the container then runs with no network lock.

### Preflight additions

On top of 023's list:

- `MemAvailable` at least 196608 kB (192 MiB) when no PacketStream container exists (`memory`).
- `lock-outdated` (see "The shared lock").
- The refusals of the states table.
- Disk: 200 MB on Docker's root and `/var/lib`, as 023.

New output lines, each in the grammar and in the workflow filter: `preflight fail (memory|installer|legacy-psclient|legacy-conflict|lock-outdated)`, `preflight fail input (PACKETSTREAM_CID|PACKETSTREAM_DEVICE|IMAGE)`, `warn watchtower-present`, and from `check`: `usage peak-mib (<n>|unknown)`, read from the container cgroup's `memory.peak`. `check` also prints `note credentials-not-compared`, and it compares neither the CID nor the device suffix of the host name: `args_match` runs only for `apply`.

### Workflow `opi-packetstream.yml`

Starts as a copy of the merged `opi-honeygain.yml` with the names, `DILU_KEYS`, resolve target and script list changed, plus one input. It sends `OPI_IN_APP=packetstream` and then `earn-net.sh`, `honeygain.sh`, `packetstream.sh`. Dispatch from `main` by the owner only, concurrency group `opi-health`. Inputs: `mode` (`check` default, or `apply`) and optional `digest`.

- Empty `digest`: resolve `sudtanj/packetstream:current`.
- `digest` set: it must match `^sha256:[0-9a-f]{64}$` (through `env:`, never `${{ }}` inside `run:`); the step reads that manifest from `sudtanj/packetstream` only, requires the same digest back and a version annotation of the usual form, and deploys it. Both modes honour it.

CID and device go into plain variables and the exported ones are unset before `curl` or `dilu-ssh`, as `opi-tailscale.yml` does; they are validated before any connection and sent only for `apply`.

To find a digest to roll back to, use the run summary of the publishing run, or the version tag on Docker Hub (which points at the newest build of that version). Do not use `sha-<12>`: a daily rebuild of the same commit moves it.

### Daily check failure

`image-update.sh` gains an opt-in, the environment variable `FAIL_ON_FAILED_BUILD=1`, set in `packetstream-versions.yml`. When the inputs differ from `current`, it reads the run history before dispatching, takes the newest completed run titled `docker images packetstream` (in-progress and queued runs are ignored), dispatches the build, and exits 1 only if that run failed. Inputs equal to `current` is always green. A scheduled red run mails the owner; a failed build dispatched with the workflow token does not. A build that keeps failing therefore turns the daily run red from the second day. GitHub delays scheduled runs and disables them after 60 days without repository activity, so the owner's checks also look at the date of the last run.

## Steps and engineer briefs

Common constraints for every brief: public repository, placeholders only; no `set -x`; no secret in a file, log or CI argument; private addresses in tests built from fragments; never contact the Pi, dispatch a workflow against it or run `gh workflow run` by hand; on the planning VM run only `bash -n`, `tests/public.sh`, `git` and `grep`, and push to read CI; load the anti-slop and edge-case skills first. Write tests before code.

### G1. Gate: how the binaries behave offline

**Goal**: confirm that the directly run client works under the restrictions, with CI evidence.

G1 proves neither that the client earns nor how much memory it really uses. Only the live checks after `apply` do (AC-044, AC-045).

**Files**: a temporary `.github/workflows/g1-packetstream.yml` on a draft pull request titled "temporary: gate G1, do not merge"; results into this file under "G1 results". The workflow never reaches `main`. `tests/repo.sh` will reject it in the `test` job; that is expected on this branch.

**Workflow rules**: `on: pull_request`; `permissions: contents: read`; no secret; `persist-credentials: false`; SHA-pinned actions; `timeout-minutes: 20`; matrix `ubuntu-24.04` and `ubuntu-24.04-arm` (native; QEMU if the arm runner is not offered). Resolve from the catalog, check size and SHA-256, build a throwaway image on digest-pinned distroless with `psbootstrap` and `psclient` in `/usr/local/bin`. Every run: `--network none --read-only`, the two tmpfs of "Container flags", `--cap-drop ALL`, `--memory 128m --memory-swap 128m`, `CID=1TestCid`.

**Sampling**: tmpfs contents and the cgroup are gone after exit, `docker cp` cannot read tmpfs and the image has no shell. So sample while it runs, with `sudo`: `/proc/<pid>/exe`, `/proc/<pid>/root/var/lib/packetstream`, and the cgroup's `memory.peak`.

| Check | What runs | Record |
|---|---|---|
| G1 | `psbootstrap`, 180 s, `PS_IS_DOCKER=true` | process list with each executable path and SHA-256, state listing, exit code, output |
| G3 | `psclient` directly, 180 s, `GOMEMLIMIT=64MiB` | as G1, plus `memory.peak` and bytes written to state |
| G4 | SHA-256 of `psclient` against the client inside `packetstream/psclient:latest`, pulled by digest, read with `docker create` and `docker cp`, never run | equal or not |
| G5 | `openssl pkeyutl -verify -rawin` of `catalog.json` with the `trust.json` key | verifies or not; if not, find the signed form |

Read the output before pasting any of it into this public file.

**Pass and fail**:

- **G3 passes** if the client is the only process, there is no exec, permission, read-only or missing-file error, `memory.peak` is at most 96 MiB, state holds at most 8 MiB and no ELF file, and the client is still running at 180 s or exits with a network error that it also produces with a writable state. No OOM kill.
- **G3 fails** otherwise. Stop the feature, publish nothing, and send the owner the evidence.
- **G5 fails** (no signed form verifies): stop and send the owner the evidence. No TLS-only build.
- **G1** is expected to show no client starting from the image. If `psbootstrap` does start it, stop and re-plan.
- G4 unequal is a warning in the record.

**Accept**: AC-006 (evidence), FR-004. **Constraint**: no networked run of any PacketStream binary.

### P1. Image and publishing (US1)

**Goal**: `sudtanj/packetstream` built, tested and published from `main`.

**Before coding**: nothing waits on 023 or the owner. Check that `sudtanj/packetstream:current` still does not exist; if one has appeared without the upstream label, the owner deletes the tag before the merge (the resolver is red on it by design).

**Gate before merge**: owner actions 1 to 3.

**Files**: new `docker-images/packetstream/{Dockerfile,upstream.sh,fetch.sh,test.sh,catalog-key,platforms,max-unpacked,smoke.sh,README.md}`, `tests/packetstream-image.sh`, `tests/fixtures/packetstream/`; change `.github/workflows/{docker-images,ci}.yml`, `.gitignore`, `tests/{image-workflow,detect-images,repo}.sh`, constitution (2.8.0), `CLAUDE.md`, `README.md`.

**Work**:

1. Constitution 2.8.0 covers 024's CI additions at once: job `build-packetstream` with QEMU, build-time inputs, `publish` running the resolver before its login, the daily job, the fourth joined workflow and its golden pairs, job `packetstream-apply`, the Principle II sentence.
2. `upstream.sh`, `fetch.sh`, `test.sh`, Dockerfile per Contracts. Reuse `upstream-lib.sh`.
3. `build-packetstream`: the shape of `build-honeygain`, with the "Build job" contract. No secret, `contents: read`, `GH_TOKEN` on the resolve step only.
4. `build` skips `packetstream` in both loops. `publish`: `needs` three jobs; the `if:` gains the third clause; each closed artifact contributes only its own name and `images` contributes neither; the "Publish" contract.
5. `smoke.sh <image>`, for both platforms: no shell, package manager, setuid or setgid file; uid 65532; `PS_IS_DOCKER=true`; the label hash equals the SHA-256 of `/usr/local/bin/psclient` in `docker export`; compressed size gate. Then the G3 run: real image with the flags above and no network, up 30 s or the exit G1 recorded, executable hash equal to the label, sampled with `sudo`.
6. `tests/repo.sh`: turn the honeygain job rules into rules for a closed-image job taking name and job, and apply them to both. Require the `test.sh` step. QEMU only in those two jobs. `publish` reads no tag or version from the PacketStream artifact.
7. Raise the `test` job's `timeout-minutes` from 10 to 15 and say why in the pull request: it measured 7 min 21 s and 024 adds suites.

**Accept**: AC-001 to AC-006, AC-009, AC-010, AC-047. Other images build and publish as before.

**Tests**: `test.sh` (real tools: one byte of a blob changed, size plus and minus one, missing platform, bad path; catalog unsigned, signed by another key, one byte altered; each value off its form, including a command substitution in `sequence`; `current` with no label and with a malformed one; a 302 answer; `hold`). `tests/packetstream-image.sh`, builtins only (25,000,000 passes and 25,000,001 fails; no file names `dist/linux-v1/bootstrap` or an installer; no committed hash). `tests/image-workflow.sh` (publish with each combination of three jobs, one platform failing, crossed artifact rejected in all directions, artifact tags ignored, wrong binary hash, wrong entrypoint, user or env, upstream moved between jobs, resolve failing or held with other images passing, lower `sequence` than `current` at tag time). `tests/detect-images.sh`.

### P2. Daily updates (US5)

**Goal**: a new release is published within 24 hours, nothing is written to git, and a failing build is visible.

**Files**: new `.github/workflows/packetstream-versions.yml` (cron `11 5 * * *`, from `main`, `contents: read`, `actions: write`, the shape of `honeygain-versions.yml`); change `scripts/ci/image-update.sh`, `tests/{image-update,repo}.sh`, `README.md`.

**Work**: "Daily check failure" in Contracts. Without the variable the script behaves as before. The image README says how to hold back a release (commit `hold`, or deploy an older digest with `apply`).

**Accept**: AC-040 to AC-042, AC-046. **Tests**: rows in `tests/image-update.sh` for each trigger, no change, each red case, older client with higher sequence, no `current`, `hold`, no git write, newest completed run failed, newest succeeded after a failure, an in-progress run above a failed one, inputs equal with a failed last run, and Tailscale unchanged without the variable.

### P3. Parameterise the deploy code (US3, prerequisite)

**Goal**: `honeygain.sh` runs either app, Honeygain behaves as before, and the lock knows PacketStream.

**Files**: change `scripts/opi/{honeygain,earn-net,tailscale}.sh`, their golden copies, `tests/{opi-honeygain,opi-tailscale,public,repo}.sh`, `README.md`.

**Work**: the "Parameterised `honeygain.sh`" and "The shared lock" contracts. Move no function and rewrite no body beyond the names in the table. No workflow changes.

**Accept**: every 023 test passes with its assertions unchanged, apart from the added bridge and drop in ruleset expectations, the `run.sh` variable list, and any assertion that a rollback restores the lock files over a loading lock. If more must change, stop and report; do not weaken a 023 assertion. AC-033, AC-034 (CI half), AC-048.

**Tests**: 023's stub and integration suites; `run.sh` with an empty environment and `set -u`; busy while the other app is pending, both directions and from Tailscale; `OPI_IN_APP` unset, `honeygain` and `packetstream` with the scripts concatenated on stdin (exactly one `main` runs); lock restore with a loading and a failing lock; prune and removal isolation; `APP` outside the list, empty `STATE_DIR`.

### P4. PacketStream script and real test (US2, US3)

**Goal**: `scripts/opi/packetstream.sh`, proven with stubs and with real Docker, systemd and nftables.

**Files**: new `scripts/opi/packetstream.sh`, `tests/golden/packetstream.sh`, `tests/opi-packetstream.sh`, `tests/integration/packetstream-apply.sh`; change `.github/workflows/ci.yml`, `tests/repo.sh`. Take the takeover commands for the integration fixtures from `infrastructure-tools` `bash-scripts/init-packetstream.sh`.

**Work**: variables and hooks only. Anything that looks generic belongs in `honeygain.sh`, with its golden copy. Job `packetstream-apply`: `ubuntu-24.04`, `timeout-minutes: 20`, `contents: read`, no secret; same rules in `tests/repo.sh` as `honeygain-apply`, whose name rule for `honeygain.sh` and `earn-net.sh` now allows this job. The harness overrides `confirm_secs`, so a missed confirmation does not wait 300 s.

**Accept**: AC-007, AC-008, AC-011 to AC-035, AC-038, AC-043.

**Tests**: stubs cover the input table, every refusal and both sides of each boundary, each row of "states on the Pi", the create arguments (both tmpfs options and sizes), a failure at each step, sentinel values in every command output, and a sentinel CID that is absent from `run.sh`, the change record, the units, the lock files and every recorded command line. Integration covers only what differs from Honeygain: install and confirm, missed confirmation, failing container, the takeover with its rollback, `packetstream-net` retire, coexistence with a running Honeygain stand-in (no restart, no reachability, lock intact), a probe container named `packetstream` for AC-032, and a lock that cannot load. Target under 12 minutes; unproven, since `honeygain-apply` took 13 to 14.

### P5. Workflow and docs (US4)

**Goal**: owner-only dispatch, with a way back to an older image and out altogether.

**Files**: new `.github/workflows/opi-packetstream.yml`, `tests/golden/opi-packetstream.yml`; change `tests/{repo,opi-packetstream}.sh`, `README.md`, `CLAUDE.md`, `.specify/templates/plan-template.md`.

**Work**: the "Workflow" contract. README: owner actions; `check` on days 1 and 7 and after each `apply`; read the `opi-packetstream:` lines in Loki by run ID (Actions shows only the exit status), and treat missing lines or exit 69 as unknown; `docker rm -f` for a `psclient` container; the manual legacy restart; rollback by digest and where to find one; the full removal of "Rollback"; leftover cleanup (installer volume).

**Accept**: AC-036 to AC-039. **Tests**: golden pair, the four-condition `if:` fixtures, `run:` block cases (bad CID ends before a connection; `check` sends no PacketStream value; exported values are unset before the first program), resolve cases for `current` and `digest` (malformed, unknown, digest of another value returned, no annotation). Do not dispatch the workflow.

### Parallel work

G1 first. Then P1 beside P3. P2 follows P1. P4 follows P3 (its stub tests can start against the contract). P5 follows P4 and needs 023 S4 and an image published by P1.

## Test plan (qa)

| Criteria | Where |
|---|---|
| AC-001, AC-041 | `test.sh` in `build-packetstream` |
| AC-002 | `tests/packetstream-image.sh` |
| AC-003, AC-004, AC-006 | `smoke.sh` in `build-packetstream` |
| AC-005 | `smoke.sh`; boundary in `tests/packetstream-image.sh` |
| AC-007, AC-008 | `tests/opi-packetstream.sh`, create arguments |
| AC-009, AC-010, AC-047 | `tests/image-workflow.sh`; one anonymous manifest read after merge |
| AC-011 to AC-030 | `tests/opi-packetstream.sh`; AC-022, AC-025, AC-026 also `packetstream-apply` |
| AC-031 to AC-035 | `packetstream-apply` and `honeygain-apply`; AC-034 also stubs |
| AC-036, AC-037 | `tests/repo.sh` fixtures |
| AC-038, AC-039 | `tests/opi-packetstream.sh` |
| AC-040, AC-042, AC-046 | `tests/image-update.sh`; AC-042 also `test.sh` |
| AC-043 | `packetstream-apply` |
| AC-044, AC-045 | owner, live |
| AC-048 | `tests/opi-honeygain.sh` and `tests/opi-packetstream.sh` |

Beyond the suites, qa checks on the built pull requests: a temporary commit that corrupts one fixture hash turns CI red and is reverted; no log of any job holds the fake CID outside test sources; the property tests below exist.

### Invariants (property tests)

1. No input sequence makes `check` call a writing `io_*` function.
2. For a failure injected at any `io_*` call during `apply`, the end state is `confirmed`, `rolled-back` or `rollback-failed`, with at most one PacketStream container running.
3. This script starts a PacketStream container only after the lock table loaded, and leaves none running without it. No exception.
4. A container is renamed or removed only after `prev` and every saved file are on disk.
5. No output line falls outside the grammar, and no line holds a sentinel CID, device, address or command output.
6. A CID is accepted if and only if it matches the regex (random strings around lengths 0, 1, 11, 12).
7. PacketStream runs never stop, start, rename or remove a container or image of `honeygain` or `tailscale`, and the reverse.
8. Resolve and publish never move `current` to a lower `sequence` or client version.
9. Running rollback twice gives the same state as once.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| resolve | catalog unreachable, bad JSON, bad signature, rotated key, withdrawn release, non-200 | `upstream.sh` rules | job red, nothing dispatched or published | `test.sh`, `image-update.sh` |
| resolve | held release | `hold` | green, nothing built or published | `test.sh`, `image-workflow.sh` |
| fetch | short, long or altered blob | size, SHA-256 | build red | `test.sh` |
| build | client needs a writable or executable path | smoke run | build red, `current` unmoved | `smoke.sh` |
| publish | artifact differs from what upstream lists, or upstream moved | own resolve and re-hash | nothing published for PacketStream; next daily run rebuilds | `image-workflow.sh` |
| publish | resolve fails, one platform or one job fails | per-image checks | PacketStream skipped; other images publish | `image-workflow.sh` |
| daily | build or publish keeps failing | run history | daily run red from the second day | `image-update.sh` |
| workflow resolve | no `current`, unknown digest, no annotation, registry down | shape checks | red before SSH | stub |
| preflight | Docker unresponsive | `io_*` status 2 | refuse `docker`, change nothing | stub |
| pull | partial or wrong image | digest, version label | refuse | stub |
| arm | disk full while saving | `arm` fails with `kept=0` or 1 | unarm; restore only saved files | stub |
| switch | old container will not stop or rename | command status | restore | stub |
| settle | client exits, restarts, OOM within 60 s | supervisor health, `StartedAt` | restore | stub, integration |
| settle | client up but not connected | not detected | change confirms; dashboard shows offline | live AC-044 |
| confirm | SSH drops, run cancelled | timer | roll back at 300 s | stub, integration |
| reboot mid-change | boot unit | state file | roll back | stub |
| lock load | nft refuses, Docker restart, nftables restart | unit failure, table check | container stays stopped | integration |
| rollback | old container gone, rename fails | command status | `rollback-failed`, containers stopped, data kept | stub |
| rollback | another app installed a newer lock since arm | the installed lock loads | keep it | stub |
| coexistence | new ruleset under a Honeygain installed by old code | preflight compare | refuse `lock-outdated` | stub |
| run time | upstream forces an update or refuses the version | dashboard | nothing executes from a writable mount; owner applies a newer image | `smoke.sh`, live |
| run time | tmpfs plus heap exceed 128 MiB | kernel OOM | container restarts under the supervisor; `oom yes` and `peak-mib` in `check` | live AC-045 |

## Pre-mortem

The five likeliest ways this ships and breaks:

1. **The client runs but earns nothing**, because PacketStream now expects `psbootstrap` or drops old clients. Nothing in CI can show it. Prevention: G4 ties the binary to the one the legacy image runs; the owner checks the dashboard within 30 minutes of the first `apply` (AC-044); SC-003 reopens NC-1.
2. **Honeygain stops after a PacketStream deploy**, through the shared lock or member check. Prevention: `lock-outdated`, one Honeygain `apply` after P3, the coexistence rows in `packetstream-apply`.
3. **Parameterising `honeygain.sh` changes Honeygain behaviour**, or both `main`s run. Prevention: 023's suites run unchanged in P3; the concatenated-stdin test; a generated `run.sh` runs with an empty environment.
4. **A takeover rollback leaves the old container wrong** (running unlocked, wrong network or DNS). Prevention: stub rows and an integration case; anything else is refused (AC-018).
5. **Updates stop without anyone noticing** (key rotation, schema change, failed publish, delayed or disabled cron). Prevention: the daily check goes red on a failed build or resolve; owner checks on days 1 and 7.

## feiyi-edge-cases

- **Inputs**: applies. CID and device limits (AC-013 to AC-015); newline, space, empty; catalog, label and registry values matched before use; `digest` input matched; unicode refused by `LC_ALL=C` classes.
- **State**: applies. First install, three legacy layouts (one taken over, two refused), reboot mid-change, partial failure per step, rerun is `none`, Honeygain deployed by older code (`lock-outdated`), late rollback over a newer lock.
- **Time and concurrency**: applies. One `flock` for all Pi scripts, pending checks in all three, `opi-health` concurrency group, timeouts on every external call, monotonic deadlines, confirm at 299 s and 301 s, `current` re-checked before tagging.
- **Resources**: applies. Disk boundary, memory boundary, tmpfs limits, capped logs, images pruned to the last two confirmed; rolled-back pulls stay until the next confirm, and the installer volume stays until the owner removes it.
- **Permissions and trust**: applies. Owner-only dispatch; the closed binary runs in a job with no secret; `publish` re-derives what it trusts; CID readable by root on the Pi (accepted).
- **UI**: N/A beyond the `mode` and `digest` inputs; every outcome has a fixed line and exit code.

## CI runtime budget

Measured: `test` took 5 min 25 s on `main` (2027-01-01) and 7 min 21 s on an S3 run (2027-01-02), of 10. 024 adds about 90 s and 023 S4 adds its own cases, which leaves too little room under 10. P1 raises `test`'s `timeout-minutes` to 15; the constitution asks only that each job sets one and that a slower change says why. If `test` passes 12 minutes, split it. `honeygain-apply` takes 13 to 14 min of 20. `packetstream-apply` runs beside it. `build-packetstream` runs only when selected.

Cost is $0 (public repository, standard runners); the price is wall time.

## Owner actions

| # | Action | When |
|---|---|---|
| 1 | Disable the PacketStream publish in `infrastructure-tools` (scheduled dispatch and Dependabot entry included) and revoke any separate Docker Hub token it holds for `sudtanj/packetstream` | before P1 merges |
| 2 | Add required status checks to the `main` ruleset, which has none today: `test`, `scope`, `opi-apply`, `honeygain-apply`, `build`, `build-honeygain`, and as they appear `build-packetstream`, `packetstream-apply` | before P1 merges, then at P4 |
| 3 | Confirm Bitwarden holds `PACKETSTREAM_CID` (and `PACKETSTREAM_DEVICE` if wanted), the machine account can read them, and the Docker Hub token can push `sudtanj/packetstream` | before P1 merges |
| 4 | Run `opi-honeygain` `apply` once (skip if Honeygain was never applied) | after P3 |
| 5 | Stop using `init-packetstream.sh`; `docker rm -f` any `packetstream/psclient` container; have console or LAN access ready | before the first `apply` |
| 6 | `opi-packetstream` `check`, then `apply`; dashboard within 30 minutes; `check` on days 1 and 7 (version, memory and peak under 96 MiB, no OOM, date of the last daily run) | after P5 |
| 7 | Remove Watchtower and the installer volume if no longer needed | after the first confirm |

## Rollout

Merge in the order of "Merge order", with the owner actions at the points above. Publishing starts with P1; read the manifest without login afterwards.

## Rollback

- **A change on the Pi**: automatic within 5 minutes unless confirmed.
- **A bad image after confirm**: `opi-packetstream` `apply` with `digest` set to an earlier manifest (from the run summary or the version tag, not `sha-<12>`). Commit `docker-images/packetstream/hold` to keep `current` from advancing. No registry write by hand.
- **Remove PacketStream** (README):

  ```bash
  systemctl stop opi-packetstream-rollback.timer opi-packetstream-change.service
  systemctl disable --now opi-packetstream.service opi-packetstream-boot.service
  docker rm -f packetstream packetstream-previous packetstream-next
  rm -f /etc/systemd/system/opi-packetstream{,-change,-rollback,-boot}.service \
        /etc/systemd/system/opi-packetstream-rollback.timer /run/opi-packetstream.change
  rm -rf /var/lib/packetstream-deploy
  systemctl daemon-reload
  # then remove the sudtanj/packetstream images with docker rmi
  # only when no honeygain container exists:
  systemctl disable --now opi-earn-lock.service
  docker network rm earn-net
  nft delete table inet opi_earn
  rm -rf /var/lib/opi-earn /run/opi-earn.list /etc/systemd/system/opi-earn-lock.service
  systemctl daemon-reload
  ```

  A missing container or unit in these lines is an error message and no harm.
- **Repository**: each step reverts alone. Reverting P3 after a Pi deployment needs one Honeygain `apply` from the reverted `main`. There is no way back to the `infrastructure-tools` container after confirm; its script still exists in that repository.

## Open risks

| # | Risk | Handling |
|---|---|---|
| R1 | The directly run client may be rejected or unsupported | AC-044, SC-003; owner decides |
| R2 | Nobody has measured memory with traffic; CI sees an offline floor only | AC-045, `peak-mib`; cap 128 MiB |
| R3 | Anyone holding the catalog signing key or the Docker Hub token reaches the Pi at the next `apply` | accepted |
| R4 | Signature payload format unverified | G5; stop if it fails |
| R5 | Parameterising code that has not run on the Pi yet | P3 acceptance rule |
| R6 | 023 S3 is unmerged; names may drift | re-read merged files before P3 |
| R7 | `ubuntu-24.04-arm` may be unavailable for G1 | QEMU, and memory figures from amd64 only |
| R8 | Terms of service: public republication | accepted by owner |
| R9 | `publish` checks the binary and the image settings, not every other file a hostile build job could add | residual; the entrypoint is the verified binary on a read-only root |
| R10 | Running code from anonymous memory is not blocked | accepted, as any network client |
| R11 | `packetstream-apply` may exceed its time | P4 measures; split cases if over 15 min |

## Infrastructure assessment

From devops, 2027-01-02, on the plan before the critic review; dispositions show the current plan. No new infrastructure and no cost beyond wall time. Read only: the Pi's kernel and Docker are unverified.

| Item | Finding | Disposition |
|---|---|---|
| B1 (Blocker) | Retagging `current` by hand needs the token outside CI and is undone; removal commands incomplete | `digest` input, `hold`, full removal list (P5, Rollback) |
| S1 | A failed dispatched build mails nobody; crons are delayed or disabled | P2 daily failure rule; owner checks |
| S2 | tmpfs plus `GOMEMLIMIT` pass the cap | state 16 MiB, `/tmp` 8 MiB, `GOMEMLIMIT` 64 MiB, 192 MiB preflight, `peak-mib` |
| S3 | tmpfs and cgroup vanish at exit | sample while running (G1, `smoke.sh`) |
| S4 | `test` near its limit | timeout 15 minutes in P1; `confirm_secs` override; apply time unproven (R11) |
| S5 | `main` requires no status check | owner action 2 |
| S6 | 023's prune names `sudtanj/honeygain` | repository derived from `APP`, tested both ways |
| S7 | 023 steps unmerged | merge order rewritten |
| S8 | Pi output is in Loki only; nothing watches the app | README, owner checks days 1 and 7 |
| N1 | arm64 build needs no QEMU | kept for the smoke run, stated as liveness only |
| N2 | 25 MB gate is loose | commit measured plus 5% |
| N3 | Two runs may race on `current` | `publish` re-checks the floor before tagging |
| N4 | Leftover volume | README cleanup, owner action 7 |

## Threat model

From the security review, 2027-01-02, on the plan before the critic review; dispositions show the current plan. No unauthenticated path to the Pi. Not covered by it: no tests run, signature not verified, binaries not analysed, 023 S4 unread. It found no log shipper for the Pi's container logs in the repository (not checked on the Pi). The restore rule (M1) and the `psclient` refusal (H2) changed after the review, so security re-reviews them on P3 and P4.

| Item | Finding | Disposition |
|---|---|---|
| H1 (High) | `publish` could take tags and images from the job that ran the binary | "Publish" contract, AC-047 |
| H2 (High) | a rolled-back `psclient` takeover ran with no lock | no `psclient` takeover at all, invariant 3 |
| M1 | a late rollback could restore a stale lock | a loading lock is never overwritten or deleted, AC-048 |
| M2 | G5 failure fell back to TLS | stop and escalate; contract and fixtures |
| M3 | unvalidated upstream values reach arithmetic; redirects followed | value forms, fail closed, require 200 |
| M4 | CID tests covered output only | sentinel across files and command lines; de-export |
| M5 | `APP` drives removal in root code | `APP` list, `${STATE_DIR:?}`, isolation tests |
| L1 | retagging is undone by a later build | `hold` |
| L2 | `noexec` does not stop in-memory code | spec reworded; accepted (R10). A seccomp rule is deferred: a custom profile to keep in step with Docker's default, for a binary that already runs as the network client |
| L3 | G1 workflow rules | in G1 |
| L4 | DNS reply handling | the DNS preflight is removed |
| L5 | `infrastructure-tools` publisher | merge gate on P1, owner action 1 |
| Info | copy of the 023 S4 workflow unreviewed | P5 re-reads it; security re-reviews P5 |

## G1 results

Run 2027-01-02 on `ubuntu-24.04` (amd64) and `ubuntu-24.04-arm` (arm64, native), temporary workflow on draft pull request #53, [run 53229436702](https://github.com/sudtanj/infrastructure/actions/runs/53229436702). Every PacketStream binary ran with no network and `CID=1TestCid`. **G3 and G5 pass, and `psbootstrap` starts no client from the image. Nothing to escalate.**

| Check | amd64 | arm64 |
|---|---|---|
| G1, installer's `psbootstrap` v1.0.1 | only `psbootstrap` ran; exit 1 after 61 s | only `psbootstrap` ran; exit 1 after 62 s |
| G3, `psclient` v2.5.2 | pass: running at 180 s | pass: running at 180 s |
| G3 `memory.peak` (limit 96 MiB) | 4,374,528 bytes (4.2 MiB) | 3,809,280 bytes (3.6 MiB) |
| G3 state written (limit 8 MiB) | 28 bytes, no ELF file | 28 bytes, no ELF file |
| G4, client equals `packetstream/psclient` | equal | equal |
| G5, catalog signature | verifies | verifies |

**G5.** `openssl pkeyutl -verify -rawin` verifies the signature over the raw bytes of `catalog.json`, with no canonical form or prefix, and fails after one appended byte. Catalog: `schema` 1, `sequence` 3, `trust_generation` 1, SHA-256 `f9f7efaf99a5dc15e06fc6b1b05bfa85a0391ddbc715d68c29bb9bdc776d7b08`. Key ID `aa22312048406610d872904ed037781d6c6c98b6f9c18e806b1304dce353f3b6`, public key `gy3pvP6GBwjjNtNenItbki+cqhHnafN7cyzGAioOOu4=`.

**G3.** `psclient` is the entrypoint and was the only process seen. No exec, permission, read-only or missing-file error and no OOM event. It logs `Checking for updates...`, `Starting tunnel`, then `Unable to connect to validation server` every 15 s. A control run with a writable root and executable tmpfs behaved the same. It wrote `$HOME/.packetstream/` with `data` and `init` (empty) and `login_code` (28 bytes). It needed no download to start and stay up offline.

**G1.** The installer runs its own bootstrap archive, not the catalog's `supervisor`: user 65532, `HOME=/var/lib/packetstream/home`, a named volume at `/var/lib/packetstream`, `--read-only`, `/tmp` tmpfs 16 MiB. The probe loaded that archive (hash from the pinned `install.sh`), added `psclient` to `/usr/local/bin` and ran it that way. `psbootstrap` created `bootstrap/`, `supervisor/slots/{a,b}` and `metadata/` in the volume, tried to fetch `trust.json`, and exited with `role has no verified executable`. It never started the `psclient` in the image: it needs runtime downloads, as the static reading said.

The run the brief describes (catalog `supervisor` v1.0.2, the two tmpfs) exited at once on both platforms with `load accepted metadata for initial client architecture: open durable directory: no such file or directory`. It did not get far enough to say anything, so the G1 verdict rests on the installer-like run.

**G4.** The legacy image (index `sha256:d606cb554996f6d08952bf102f46f48c13776d5fc70f05e5292b5d9bf1e1a522`) holds `usr/local/bin/linux_<arch>/psclient` for four architectures, each equal to the catalog hash, and its entrypoint is `pslauncher`.

| Platform | `psclient` SHA-256 | bytes |
|---|---|---|
| amd64 | `c1d62405116de2f1a2c4c852e7a92a72c6671ecbb96ca978708f5f354f90392b` | 16,623,492 |
| arm64 | `0991624be2717cad9d1944516cc4e26af8fe690ca0833b4ef25b50b4204ecf6f` | 15,329,673 |

**Limits.** Processes and files were sampled (every 0.2 s for 10 s, then every 2 s), so a child that lived between two samples would be missed. The memory figures are an idle, offline floor. Nothing here shows that the client earns, what it does after `Checking for updates...` when it has a network, or that PacketStream accepts it (AC-044, AC-045).

## Complexity Tracking

| Addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| Hooks and variables in `honeygain.sh` | second app on the same change machinery | a copy doubles every fix on a script that runs as root |
| Fourth image job | a closed binary runs during the build | sharing a job lets it touch other images' artifact |
| `fetch.sh` beside `upstream.sh` | the daily check must not download binaries | one script would fetch 30 MB a day to compare lines |
| `test.sh` in the image job | dilu-runner has no `openssl`, `jq` or `sha256sum` | stubs would not test the verification |
| Catalog signature check with a committed key | the only evidence of who wrote a release | TLS alone trusts whoever serves the file |
| `publish` resolves and re-hashes | the build job is not trusted | its own output would vouch for it |
| `digest` workflow input | rollback without a registry write | retagging by hand |
| Run history in the daily check | a failed publish is otherwise silent | git state would need commits |
| `jq`, `openssl`, `curl` on the hosted runner | parse and verify upstream files | bash builtins cannot verify ed25519 |
| Temporary G1 workflow | evidence before building | nothing may run these binaries on the planning VM |
