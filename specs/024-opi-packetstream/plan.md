# Implementation Plan: PacketStream on the Orange Pi, built here and deployed by hand

**Branch**: `opi-packetstream-plan` | **Date**: 2027-01-02 | **Spec**: [spec.md](spec.md) | **Tasks**: [tasks.md](tasks.md)

Status: revised after the security and devops assessments (see "Infrastructure assessment" and "Threat model"). Research, data model and contracts live in this file, as in specs 022 and 023.

## Hard rules

1. Nobody dispatches `opi-packetstream.yml` until the owner says so, in `check` mode too. No agent contacts the Pi.
2. Pull request and push CI never contacts the Pi, never uses the real CID, and runs the PacketStream binaries only with no network.
3. No tracked file, log, summary, artifact or error message holds the CID, device name or suffix, an owner address, a tailnet name, container logs or `psbootstrap status` output.

## Where the plan departs from the spec text

D1 to D3, D6 to D8 and the assessment changes are already in `spec.md`. T004 applies D4 and D5 once gate G1 has picked the branch.

| # | Change | Where | Why |
|---|---|---|---|
| D1 | NC-1 is answered: (a), run the hash-pinned client directly and drop `psbootstrap` | NC-1 | Owner answer after spec commit 880ea22. |
| D2 | The catalog is signed. The build verifies its ed25519 signature against a key committed here. If G5 cannot verify it, work stops for the owner | Evidence, FR-002, Accepted risks | `catalog.signatures.json` and `trust.json` exist beside the catalog. |
| D3 | AC-002 is met by never downloading the bootstrap archive or an installer | AC-002 | The archive holds only `psbootstrap` and CA certificates, and distroless has certificates. |
| D4 | Branch F only: "settled" means the container stays up for 60 s with no restart and no OOM kill. No `status` output exists | AC-012, AC-022, AC-045 | `status` is a `psbootstrap` command. |
| D5 | Branch F only: the image holds and labels no supervisor, and a supervisor release alone triggers nothing (a `sequence` rise still does) | FR-001, AC-003, AC-040 | Nothing ships it. |
| D6 | A restored container from `packetstream-net` keeps restart `no` and runs under the supervisor | AC-026 | As 023 D5: Docker must not start it before the lock. |
| D7 | New refusals `lock-outdated` and `lock-newer`; a rollback never restores a lock older than the installed one | AC-016, AC-034, AC-048 | See "Shared pieces". |
| D8 | A `packetstream/psclient` container outside `packetstream-net` is restored stopped, restart `no` | AC-026 | No earn container runs without the lock (owner decision). |

## Summary

Build `sudtanj/packetstream` here on `distroless/static` from the client PacketStream lists in its signed catalog, publish it for arm64 and amd64, and let a daily job rebuild it. Deploy it with `scripts/opi/packetstream.sh` on 023's `earn-net` and lock. The change, confirm, rollback and supervisor code moves out of `honeygain.sh` into `scripts/opi/earn-app.sh`, which both apps use.

Gate G1 runs first and picks the branch:

- **Branch A**: `psbootstrap` starts the client from the image under the required restrictions. It is the entrypoint.
- **Branch F** (fallback, owner decision): the catalog's client binary is the entrypoint, as the `infrastructure-tools` image runs it today.

**Expect branch F.** Static reading of `psbootstrap` v1.0.1 from the official arm64 archive (nothing was run) shows a role manager that downloads artifacts into slots under `/var/lib/packetstream`, verifies them and executes them there, with probation and rollback between two slots. The spec forbids executing files from a writable mount, and no path to a client elsewhere was found. The plan is written for F; "Branch A deltas" lists what changes if G1 says otherwise.

## Technical Context

- **Execution Environment**: `docker.io/sudtanj/dilu-runner` by digest. Exceptions: the image jobs (a fourth: `build-packetstream`), the daily update job and the CI apply job, on bare hosted runners. The Pi script uses the Pi's own tools.
- **Language**: bash 5.3 builtins in CI; bash on the Pi; one Dockerfile. `jq`, `openssl`, `curl` and `sha256sum` on the hosted runner only, in `upstream.sh` and `fetch.sh`.
- **Secrets**: `PACKETSTREAM_CID`, `PACKETSTREAM_DEVICE?`, and spec 022's Pi access keys. No new key type.
- **Dependencies**: as 023, plus `dd` and `od` on the Pi for one DNS query.
- **Storage**: `/var/lib/packetstream-deploy` on the Pi (mode 700). The container's state area is a tmpfs; there is no volume.
- **Testing**: `tests/*.sh` in dilu-runner; `docker-images/packetstream/smoke.sh` in the image job; `tests/integration/packetstream-apply.sh` on a hosted runner.
- **Target**: Orange Pi Zero 3, `aarch64`, SD card.
- **Constraints**: container 0.25 CPU, 128 MiB (target at most 96 MiB used), 64 processes; 5 minute confirm window; `test` job limit 10 minutes; the planning VM runs no docker, make, go or test suites but `tests/public.sh`.

## Constitution Check

| Gate | Result |
|---|---|
| I. Runs in dilu-runner by digest | Violation until amended (2.8.0, P1): a fourth joined workflow, a fourth image job, two more bare-runner jobs. |
| II. Only the CI secrets Principle II names | Pass. Only `BWS_ACCESS_TOKEN`. Principle II gains: readers of the token also reach the PacketStream CID. |
| III. Nothing private in public logs | Pass. Fixed output grammar, no container logs. |
| IV. Simplicity | Pass with the rows in Complexity Tracking. |
| V. Every criterion has a test | Pass. See the test plan; AC-044 and AC-045 are live. |
| VI. Public repository | Pass. One more private subnet literal, in `earn-net.sh` and its golden copy only, added to the `tests/public.sh` allow-list. |
| VII. Lean runs | Slower: one image job and one apply job, both parallel. See "CI runtime budget". |

Re-checked after design: no further violation.

## Research

Measured or read on 2027-01-02. Nothing from PacketStream was executed.

| Fact | Evidence |
|---|---|
| Catalog: `schema` 1, `sequence` 3, `trust_generation` 1, client v2.5.2, supervisor v1.0.2, previous client v2.5.0 | `wget` of `dist/linux-v1/catalog.json` |
| `version.json` says v2.5.2 | `wget` of `dist/version.json` |
| The catalog has a detached signature (`dist/linux-v1/catalog.signatures.json`, ed25519) and `trust.json` names its key; `trust.json` is signed by two further keys | `wget` of the three files. Not verified: the planning VM has no `openssl`. |
| arm64 client: 15.3 MB, 8.16 MB gzipped, static ELF; supervisor: 9.9 MB, 5.5 MB gzipped | downloaded, hashes match the catalog |
| The bootstrap archive holds `ca-certificates.crt`, `psbootstrap` and an empty state directory | `tar -t` |
| `psbootstrap` fetches the catalog, trust and signatures, keeps slots A and B under the state volume, and sets `PS_UPDATE_MODE=docker_supervisor` | strings and Go symbol names (`linuxupdate.RoleManager`, `slots`, `Downloader`) |
| The installer runs `--restart=always`, a named volume, `/tmp` tmpfs 16 MiB, `psbootstrap status --json --require-settled` | installer script |

Not known: whether the client runs without `psbootstrap` at this version (the `infrastructure-tools` image does so with whatever `psclient:latest` holds), what it writes to `$HOME`, its memory use, and whether `client-dl` redirects. G1 answers these offline except the last, which `fetch.sh` answers by refusing redirects. Only the live run shows that PacketStream accepts the client.

### Decisions

| Decision | Chosen | Rejected |
|---|---|---|
| Base | `distroless/static-debian13:nonroot` by digest | copying `psbootstrap`'s one-layer image (unsigned tarball load, no gain) |
| Download and check | `upstream.sh` resolves, `fetch.sh` downloads and checks size and SHA-256, the Dockerfile only copies | `ADD --checksum` (no size check, and failure cases cannot be stubbed); downloading in `upstream.sh` (the daily check would fetch 30 MB to compare a few lines) |
| Authenticity | pin the catalog public key; any signature failure fails the resolve | TLS only; verifying `trust.json`'s root signatures (the root keys are only inside `psbootstrap`) |
| What `publish` trusts | its own run of `upstream.sh`, and the binary hash it reads out of both loaded images | tags and versions from the build artifact (the job that made it ran the closed binary) |
| Where the closed binary runs in CI | its own job `build-packetstream` and artifact, as `build-honeygain` | the shared `build` job (a hostile binary could poison other images); turning both closed jobs into a matrix (renames 023's job and rewrites its rules) |
| State area | tmpfs, `noexec`, 16 MiB, counted in the 128 MiB cap | a named volume (no size limit); 64 MiB (with the heap it passes the cap) |
| Deploy code | extract `earn-app.sh` from `honeygain.sh`; each app is a short script of settings and hooks | a copy of `honeygain.sh` (about 850 lines twice, and every fix made twice) |
| CID into the container | `CID="$cid" docker create -e CID` | `-e CID=value` (on the process list); an env file on disk |
| Rolling back a confirmed release | `apply` with a `digest` input | retagging `current` by hand (needs the Docker Hub token outside CI, and the next build moves it back) |

## Architecture

```text
image:   catalog (signed) -> upstream.sh -> fetch.sh -> job build-packetstream -> publish (re-resolves, re-hashes) -> manifest + current
updates: packetstream-versions.yml -> image-update.sh packetstream -> dispatch docker-images.yml
deploy:  opi-packetstream.yml -> registry (current or digest -> version, digest) -> dilu-ssh -> bash -s
         stdin: earn-net.sh + earn-app.sh + packetstream.sh
Pi:      opi-earn-lock (before Docker) -> supervisor opi-packetstream.service -> container on earn-net
         rollback timer (300 s) and boot unit revert anything unconfirmed
```

## Shared pieces and merge order

| Shared file | 023 owner | What 024 changes | 024 step |
|---|---|---|---|
| `scripts/opi/earn-net.sh`, `tests/golden/earn-net.sh` | S3 | `EARN_APPS` gains `packetstream`; `br-pstream` in `bridges` and a same-bridge drop; `earn_net_ok` knows `packetstream-net`; `EARN_VARS`; `EARN_LOCK_SEQ` | P3 |
| `scripts/opi/honeygain.sh` and golden | S3 | generic code moves to `earn-app.sh`; behaviour and output unchanged | P3 |
| `scripts/opi/tailscale.sh` and golden | S3 | busy while a PacketStream change is pending | P3 |
| `.github/workflows/opi-honeygain.yml` and golden | S4 | sends `earn-app.sh` too | P3 |
| `.github/workflows/docker-images.yml` | S1, S2a, S2b | job `build-packetstream`; `publish` takes a third artifact and verifies it itself | P1 |
| `scripts/ci/image-update.sh` | S2a | opt-in failure when the last build failed or `current` is over 48 h behind | P2 |
| `.github/workflows/ci.yml` | S3 | job `test-opi` (P3b), job `packetstream-apply` (P4) | P3b, P4 |
| `tests/repo.sh` | all | rules per step; constitution version string | P1 to P5 |
| `.specify/memory/constitution.md` | 2.7.0 in S3 | 2.8.0 in P1, 2.9.0 in P3 (next free numbers if 023 takes them) | P1, P3 |
| `tests/public.sh` | S3 | the `packetstream-net` subnet in the allow-list | P3 |

**Merge order.** G1 can start now and is never merged. P1 and P2 wait for 023 S3 and S2b. P3 also waits for 023 S4. Then P3, P3b, P4, P5, one pull request each. P3 may be written while P1 and P2 are in review, and rebases on them. Before branching any step, run `git fetch`, read the merged 023 files and check the constitution numbers: this plan was written against S3 while it was a draft with conflicts (PR #49).

**The shared lock.**

- `earn-net.sh` carries `EARN_LOCK_SEQ`, written as `# opi-earn-lock <n>` into `lock.nft` and `lock.sh`. A file with no such line (023's) counts as 0. P3 sets 1. Every later change to the ruleset, the member check or `EARN_APPS`, a revert included, raises it.
- `restore_files` puts a saved `lock.sh` or `lock.nft` back only when its number is at least the installed one. It never deletes a lock file; only `earn_remove` does. So a late rollback, such as a boot unit retrying `rollback-failed` after the other app installed a newer lock, leaves the newer lock in place.
- PacketStream's preflight refuses `lock-newer` when the installed number is above its own, and `lock-outdated` when the installed lock differs and a Honeygain supervisor is active, or Honeygain is `rollback-failed`.
- A new ruleset loaded under a Honeygain supervisor can stop its container for a mismatch. So after P3 merges, the owner runs `opi-honeygain` `apply` once (it reports `repair` or `replace`). That also replaces the installed `run.sh`, which lacks the number check.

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

Rules, each red (exit 1, no files left): any file unreachable, unreadable or redirected; signature failure; a value off its form; `schema` not 1; `version.json` and catalog name different client versions; `linux_amd64` or `linux_arm64` missing; `path` not equal to `dist/linux-v1/blobs/sha256/<sha256>`. Against the label of `current`: `trust_generation` differs, `sequence` lower, client version older. Only "there is no `current` tag" skips these; a `current` with a missing or malformed label is red. If the committed file `hold` exists (one number) and `sequence` is above it, exit 3 with a notice and build nothing. The base is taken by index digest with both platforms (`index_digest`).

Downloads use `curl --max-redirs 0 --proto '=https'` with a size cap, to URLs that begin `https://client-dl.packetstream.io/` (a local wrapper; `io_fetch` in `feiyi-io.sh` follows redirects and keeps doing so for its other users).

A key rotation turns the daily job red until the owner commits the new key.

### Fetch (`docker-images/packetstream/fetch.sh`)

Reads `versions.env`, downloads both blobs with the same no-redirect wrapper capped at the expected size, checks size then SHA-256, and writes `client-amd64` and `client-arm64` (gitignored) beside the Dockerfile. Any mismatch removes both and exits non-zero. It runs no downloaded file.

### Publish

Before the Docker Hub login, `publish` runs `upstream.sh` from its own checkout and takes tags, version and hashes only from that. After loading each PacketStream image it does `docker create`, `docker cp` of `/usr/local/bin/psclient`, and never starts it. It requires, for both platforms: the SHA-256 equals its own resolved hash; entrypoint, user (`65532:65532`), empty `Cmd`, the `ENV` of "Image" and the upstream and version labels equal the expected values. Anything else, including upstream having moved between the jobs, publishes nothing for PacketStream. Just before tagging `current` it reads the label of `current` again and skips the tag if that `sequence` is higher.

### Image

- `FROM gcr.io/distroless/static-debian13:nonroot@sha256:${STATIC_SHA256}`; `ARG TARGETARCH`; `COPY --chmod=0555 client-${TARGETARCH} /usr/local/bin/psclient`.
- `ENV PS_IS_DOCKER=true HOME=/var/lib/packetstream GOMEMLIMIT=64MiB`; `USER 65532:65532`; entrypoint `/usr/local/bin/psclient`.
- Labels: `org.opencontainers.image.version`, `io.github.sudtanj.upstream` (`versions.env` on one line, added by the build job).
- `platforms`: `linux/arm64`. The build only copies files; QEMU serves the arm64 smoke run, which shows liveness and nothing about memory.
- Size: at most 25,000,000 bytes compressed per platform (AC-005). As for Honeygain, P1 then commits a tighter compressed gate and `max-unpacked` at the measured size plus 5%.

### Container flags

`--restart no --hostname <base>-<6 hex> --network earn-net --dns 94.140.14.15 --dns 94.140.15.16 --sysctl net.ipv6.conf.all.disable_ipv6=1 --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m --tmpfs /var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532,gid=65532,mode=0700 --cpus 0.25 --cpu-shares 256 --memory 128m --memory-swap 128m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges --log-driver json-file --log-opt max-size=1m --log-opt max-file=1 --label com.centurylinklabs.watchtower.enable=false --label opi-packetstream.spec=<image>|<LIMITS> -e CID`. No published port, no volume, no override.

`noexec` stops files on writable mounts from being executed. It does not stop the binary from running code it writes into its own memory (`memfd_create`, anonymous mappings).

### `earn-app.sh`

Sent after `earn-net.sh`, before the app script; defines functions only. It holds what `honeygain.sh` has today: the generic `io_*` wrappers, output and change record, preflight frame, classify, usage and health, units, arm, prepare, change, restore, confirm, retire, supervise, `check`, `apply`, `status`, `main`.

An app script sets variables and defines hooks, then calls `main`:

| Name | Honeygain | PacketStream |
|---|---|---|
| `APP` (gives container names, `opi-$APP` units and prefix, `/var/lib/$APP-deploy`, image repository `sudtanj/$APP`) | `honeygain` | `packetstream` |
| `image_re`, `LIMITS` | as today | `^docker\.io/sudtanj/packetstream:x.y.z@sha256:...$` |
| `APP_OLD_NET`, `APP_OLD_UNIT`, `APP_OLD_SCRIPT`, `APP_OLD_CHAIN` | `honeygain-net` and its lock | `packetstream-net`, `packetstream-dns-lock`, `PACKETSTREAM-DNS` |
| `app_inputs` | email, password, device | CID, device |
| `app_create NAME DEVICE` | today's flags | flags above |
| `app_config_match` | `args_match` | `CID=` in `.Config.Env` and the hostname `^<base>-[0-9a-f]{6}$` |
| `app_find_old` | `CTR`, by label or network | name and kind of the old container, or a refusal |
| `app_preflight` | none | memory, DNS, installer, legacy conflict, lock |
| `app_settle` | today's 20 s | 60 s |
| `app_usage_extra` | none | the `peak-mib` line |

Rules for this root code:

- `main` accepts only `APP` in `{honeygain, packetstream}`. Every removal uses `"${STATE_DIR:?}"`.
- Image listing and pruning match `sudtanj/$APP` only (023's `io_images` names `sudtanj/honeygain` literally). Tests prove neither app removes the other's images, containers or units.
- `old_name` from the Docker API or the record must match `^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$` before any rename.
- `run.sh` for the units is `declare -p "${EARN_VARS[@]}" "${APP_VARS[@]}"` plus `declare -f`. A test runs the generated file under `env -i` with `set -u` for every unit mode.
- No CID, device or password variable is in `EARN_VARS` or `APP_VARS`. The script de-exports every `OPI_IN_*` value before it starts a child.

The `prev` record gains `old_name` and `old_kind`. Rollback renames the kept container back to `old_name`.

### PacketStream states on the Pi

| Found | `change` | On rollback |
|---|---|---|
| no PacketStream container | `install` | no container left; network and lock removed only if no app container exists |
| `packetstream` on `packetstream-net` (infrastructure-tools) | `takeover` | name and network back, restart `no`, supervisor in `restored` mode with the recorded DNS pair, new lock plus the old rules |
| a container whose image is `packetstream/psclient`, any name, not on `packetstream-net` | `takeover` | name, network and DNS back, restart `no`, **stopped**; `warn legacy-left-stopped` kept in the record; no supervisor |
| entrypoint `psbootstrap` without our label | refuse `installer` | |
| both legacy kinds, or more than one `psclient` container | refuse `legacy-conflict` | |
| ours, same image, CID, base name, limits, lock and units | `none` | |
| ours, something differs | `replace` (container) or `repair` (lock or units only) | previous container |

A rollback that happens before the change unit has touched anything leaves a running legacy container as it is only on the `unarm` path; every path through `restore` stops it. The README gives the manual restart (`docker ps -a`, then `docker update --restart unless-stopped <name> && docker start <name>`) and says that the container then runs with no network lock.

`docker ps` or `inspect` failing is `preflight fail docker`, never "absent". Confirm removes the old container and, for the first takeover kind, `packetstream-net`, the unit, the script and the chain. The `psclient` image and the installer's volume are left alone; the README says how to remove them. A `watchtower` container gets `warn watchtower-present` and is not touched.

### Preflight additions

On top of 023's list:

- `client-dl.packetstream.io` resolves through `94.140.14.15` to an address other than `0.0.0.0` (`dns`). One UDP query built in bash on a connected `/dev/udp` socket, read with `timeout 5 dd bs=512 count=1`. The reply's ID must equal the query's; the reply is only ever compared as `od` text, never evaluated as a number.
- `MemAvailable` at least 196608 kB (192 MiB) when no PacketStream container exists (`memory`).
- `lock-outdated` and `lock-newer` (see "The shared lock").
- Disk: 200 MB on Docker's root and `/var/lib`, as 023.

New output lines, each in the grammar and in the workflow filter: `preflight fail (dns|memory|installer|legacy-conflict|lock-outdated|lock-newer)`, `preflight fail input (PACKETSTREAM_CID|PACKETSTREAM_DEVICE|IMAGE)`, `warn (watchtower-present|legacy-left-stopped|honeygain-pending|tailscale-pending)`, and from `check` and `status`: `usage peak-mib (<n>|unknown)`, read from the container cgroup's `memory.peak`.

### Workflow `opi-packetstream.yml`

Starts as a copy of the merged `opi-honeygain.yml` with the names, `DILU_KEYS`, resolve target and three scripts changed, plus one input. Dispatch from `main` by the owner only, concurrency group `opi-health`. Inputs: `mode` (`check` default, or `apply`) and optional `digest`.

- Empty `digest`: resolve `sudtanj/packetstream:current`.
- `digest` set: it must match `^sha256:[0-9a-f]{64}$` (through `env:`, never `${{ }}` inside `run:`); the step reads that manifest from `sudtanj/packetstream` only, requires the same digest back and a version annotation of the usual form, and deploys it. Both modes honour it.

CID and device go into plain variables and the exported ones are unset before `curl` or `dilu-ssh`, as `opi-tailscale.yml` does; they are validated before any connection and sent only for `apply`.

Digests come from the `docker images` run summary and the `sha-<12>` tags on Docker Hub. The `packetstream-digest` artifact expires after 30 days.

### Daily check failure

`image-update.sh` gains an opt-in, on when `docker-images/<name>/stale-hours` exists (PacketStream: `48`). The check still dispatches a build when inputs differ, then exits 1 when either holds: the newest `docker images <name>` run failed; or the inputs differ from `current` and the oldest `docker images <name>` run since `current` was created (or, with no `current`, ever) is more than 48 h old. A scheduled red run mails the owner; a failed build dispatched with the workflow token does not. GitHub delays scheduled runs and disables them after 60 days without repository activity, so the owner's checks also look at the date of the last run.

### Branch A deltas

Used only if G1 passes branch A. `versions.env` adds `PS_SUPERVISOR_VERSION`, `_SHA256_*`, `_SIZE_*`; the image holds `psbootstrap` as entrypoint and the client at the path G1 found, plus any file G1 shows it needs; `publish` hashes both; `app_settle` polls `psbootstrap status --json --require-settled` for up to 120 s with its output discarded; `check` prints `settled (yes|no|unknown)`; D4 and D5 do not apply.

## Steps and engineer briefs

Common constraints for every brief: public repository, placeholders only; no `set -x`; no secret in a file, log or CI argument; private addresses in tests built from fragments; never contact the Pi, dispatch a workflow against it or run `gh workflow run` by hand; on the planning VM run only `bash -n`, `tests/public.sh`, `git` and `grep`, and push to read CI; load the anti-slop and edge-case skills first. Write tests before code.

### G1. Gate: how the binaries behave offline

**Goal**: choose branch A or F with CI evidence.

**Files**: a temporary `.github/workflows/g1-packetstream.yml` on a draft pull request titled "temporary: gate G1, do not merge"; results into this file under "G1 results". The workflow never reaches `main`. `tests/repo.sh` will reject it in the `test` job; that is expected on this branch.

**Workflow rules**: `on: pull_request`; `permissions: contents: read`; no secret; `persist-credentials: false`; SHA-pinned actions; `timeout-minutes: 20`; matrix `ubuntu-24.04` and `ubuntu-24.04-arm` (native; about 10 min per leg; QEMU if the arm runner is not offered). Resolve from the catalog, check size and SHA-256, build a throwaway image on digest-pinned distroless with `psbootstrap` and `psclient` in `/usr/local/bin`. Every run: `--network none --read-only`, the two tmpfs of "Container flags", `--cap-drop ALL`, `--memory 128m --memory-swap 128m`, `CID=1TestCid`.

**Sampling**: tmpfs contents and the cgroup are gone after exit, `docker cp` cannot read tmpfs and the image has no shell. So sample while it runs, with `sudo`: `/proc/<pid>/exe`, `/proc/<pid>/root/var/lib/packetstream`, and the cgroup's `memory.peak`.

| Check | What runs | Record |
|---|---|---|
| G1 | `psbootstrap`, 180 s, `PS_IS_DOCKER=true` | process list with each executable path and SHA-256, state listing, exit code, output |
| G2 | the same with an executable, writable state volume (observation only, still offline) | what it creates, and whether it then starts anything |
| G3 | `psclient` directly, 180 s, `GOMEMLIMIT=64MiB` | as G1, plus `memory.peak` and bytes written to state |
| G4 | SHA-256 of `psclient` against the client inside `packetstream/psclient:latest`, pulled by digest, read with `docker create` and `docker cp`, never run | equal or not |
| G5 | `openssl pkeyutl -verify -rawin` of `catalog.json` with the `trust.json` key | verifies or not; if not, find the signed form |

Read the output before pasting any of it into this public file.

**Pass and fail**:

- **A passes** only if G1 shows a process, within 120 s, whose executable is an image path outside the state area with the client's SHA-256, and no other non-image executable. Anything else fails A, including "waits for the network": that means it must download before it can run a client.
- **F passes** if G3 shows the client as the only process, no exec, permission, read-only or missing-file error, `memory.peak` at most 96 MiB, at most 8 MiB in state, no ELF file in state, and either still running at 180 s or exiting with a network error that it also produces with a writable state. No OOM kill.
- **F fails** otherwise. Stop the feature, publish nothing, and send the owner the evidence.
- **G5 fails** (no signed form verifies): stop and send the owner the evidence. No TLS-only build.
- G4 unequal is a warning in the record.

Also record, from static evidence, what `psbootstrap` does on a newer catalog release (download to the other slot, probation, fall back) and that state must survive a restart for that to work.

**Accept**: AC-006 (evidence), FR-004. **Constraint**: no networked run of any PacketStream binary.

### P1. Image and publishing (US1)

**Goal**: `sudtanj/packetstream` built, tested and published from `main`.

**Gate before merge**: the owner has disabled the PacketStream publish in `infrastructure-tools` and revoked any separate Docker Hub token it holds for `sudtanj/packetstream` (owner actions 1).

**Files**: new `docker-images/packetstream/{Dockerfile,upstream.sh,fetch.sh,catalog-key,platforms,max-unpacked,smoke.sh,README.md}`, `tests/packetstream-image.sh`, `tests/fixtures/packetstream/`; change `.github/workflows/docker-images.yml`, `.gitignore`, `tests/{image-update,image-workflow,detect-images,repo}.sh`, constitution (2.8.0), `CLAUDE.md`, `README.md`.

**Work**:

1. Constitution 2.8.0 covers 024's CI additions at once: job `build-packetstream` with QEMU, build-time inputs, `publish` running the resolver before its login, the daily job, the fourth joined workflow and its golden pairs, jobs `test-opi` and `packetstream-apply`, the Principle II sentence.
2. `upstream.sh`, `fetch.sh`, Dockerfile per Contracts. Reuse `upstream-lib.sh`.
3. `build-packetstream`: the shape of `build-honeygain` after S2b (resolve, `fetch.sh`, both builds, size, smoke, artifact `images-packetstream`). No secret, `contents: read`, `GH_TOKEN` on the resolve step only.
4. `build` skips `packetstream` in both loops. `publish`: `needs` three jobs; the `if:` gains the third clause; each closed artifact contributes only its own name and `images` contributes neither; the "Publish" contract, with the resolver step before the login; record `packetstream-digest`.
5. `smoke.sh <image>`, for both platforms: no shell, package manager, setuid or setgid file; uid 65532; `PS_IS_DOCKER=true`; the label hash equals the SHA-256 of `/usr/local/bin/psclient` in `docker export`; compressed size gate. Then the G1 run: real image with the flags above and no network, up 30 s or the exit G1 recorded, executable hash equal to the label, sampled with `sudo` as in G1. A digest-pinned busybox with the same tmpfs options shows that a script written to `/tmp` or state is refused, that 16 MiB fits in state and one more byte fails.
6. `tests/repo.sh`: turn the honeygain job rules into rules for a closed-image job taking name and job, and apply them to both. QEMU only in those two jobs. `publish` resolves before it logs in and reads no tag or version from the PacketStream artifact.

**Accept**: AC-001 to AC-010, AC-047. Other images build and publish as before.

**Tests**: `tests/packetstream-image.sh` (fixtures: one byte of a blob changed, size plus and minus one, missing platform, bad path; catalog unsigned, signed by another key, one byte altered; each value off its form, including a command substitution in `sequence`; `current` with no label and with a malformed one; a redirect; `hold`; 25,000,000 passes and 25,000,001 fails; no file names `dist/linux-v1/bootstrap` or an installer; no committed hash); `tests/image-workflow.sh` (publish with each combination of three jobs, one platform failing, crossed artifact rejected in all directions, artifact tags ignored, wrong binary hash, wrong entrypoint, user or env, upstream moved between jobs, lower `sequence` than `current` at tag time); `tests/detect-images.sh`.

### P2. Daily updates (US5)

**Goal**: a new release is published within 24 hours, nothing is written to git, and a stuck pipeline is visible.

**Files**: new `.github/workflows/packetstream-versions.yml` (cron `11 5 * * *`, from `main`, `contents: read`, `actions: write`, the shape of `honeygain-versions.yml`), `docker-images/packetstream/stale-hours`; change `scripts/ci/image-update.sh`, `tests/{image-update,repo}.sh`, `README.md`.

**Work**: "Daily check failure" in Contracts. Without `stale-hours` the script behaves as before. The image README says how to hold back a release (commit `hold`, or deploy an older digest with `apply`).

**Accept**: AC-040 to AC-042, AC-046. **Tests**: rows in `tests/image-update.sh` for each trigger, no change, each red case, older client with higher sequence, no `current`, no git write, last run failed, 47 h and 49 h behind, and Tailscale unchanged without the file.

### P3. Share the deploy code (US3, prerequisite)

**Goal**: `earn-app.sh` holds the generic code, Honeygain behaves exactly as before, and the lock knows PacketStream.

**Files**: new `scripts/opi/earn-app.sh`, `tests/golden/earn-app.sh`; change `scripts/opi/{honeygain,earn-net,tailscale}.sh`, their golden copies, `.github/workflows/opi-honeygain.yml` and golden, `tests/{opi-honeygain,opi-tailscale,public,repo}.sh`, `tests/integration/honeygain-apply.sh`, constitution (2.9.0), `README.md`.

**Work**: move code without rewriting it; introduce only the names and rules of the `earn-app.sh` contract; add "The shared lock" and the other `earn-net.sh` changes; add the PacketStream pending check to `honeygain.sh` and `tailscale.sh` (exit 13). Re-read the merged `opi-honeygain.yml` for the workflow gate, which the security review did not see.

**Accept**: every 023 test passes with its assertions unchanged, apart from the added bridge and sequence line in ruleset expectations, the three-file send and `run.sh` content. If that cannot be done, stop and report; do not weaken a 023 assertion. AC-033, AC-034 (CI half), AC-048.

**Tests**: 023's stub and integration suites; `run.sh` under `env -i`; busy cases; the stale-lock order (arm, `rollback-failed`, newer lock installed, retry leaves it); prune and removal isolation in both directions; `APP` outside the list, empty `STATE_DIR`, a hostile `old_name`; `tests/repo.sh` golden pair and a mutation that removes `earn-app.sh` from the send.

### P3b. Split the CI test job

**Goal**: `test` keeps room under its 10 minutes.

**Files**: `.github/workflows/ci.yml`, `tests/repo.sh`, `CLAUDE.md`, `README.md`.

**Work**: job `test-opi`, dilu-runner by the same digest, `timeout-minutes: 10`, runs `tests/opi-*.sh`; `test` runs the rest. `tests/repo.sh` requires both loops, so no suite can be dropped. Skip this step if 023 has done it. Tell the owner to add `test-opi` to the required checks.

**Accept**: every `tests/*.sh` file runs in exactly one job. **Tests**: `tests/repo.sh` fixtures for a missing job and an excluded suite.

### P4. PacketStream script and real test (US2, US3)

**Goal**: `scripts/opi/packetstream.sh`, proven with stubs and with real Docker, systemd and nftables.

**Files**: new `scripts/opi/packetstream.sh`, `tests/golden/packetstream.sh`, `tests/opi-packetstream.sh`, `tests/integration/packetstream-apply.sh`; change `.github/workflows/ci.yml`, `tests/repo.sh`. Take the takeover commands for the integration fixtures from `infrastructure-tools` `bash-scripts/init-packetstream.sh`.

**Work**: settings and hooks only. Anything that looks generic belongs in `earn-app.sh`, with its golden copy. Job `packetstream-apply`: `ubuntu-24.04`, `timeout-minutes: 20`, `contents: read`, no secret; same rules in `tests/repo.sh` as `honeygain-apply`. The harness overrides `confirm_secs`, so a missed confirmation does not wait 300 s.

**Accept**: AC-011 to AC-035, AC-038, AC-043.

**Tests**: stubs cover the input table, every refusal and both sides of each boundary, each row of "states on the Pi", a failure at each step, sentinel values in every command output, and a sentinel CID that is absent from `run.sh`, the change record, the units, the lock files and every recorded command line. Integration covers only what differs from Honeygain: install and confirm, missed confirmation, failing container, both takeovers with their rollback (the `psclient` one ends stopped), `packetstream-net` retire, coexistence with a running Honeygain stand-in (no restart, no reachability, lock intact), a probe container named `packetstream` for AC-032, and a lock that cannot load. Target under 12 minutes; unproven, since `honeygain-apply` took 13 to 14.

### P5. Workflow and docs (US4)

**Goal**: owner-only dispatch, with a way back to an older image and out altogether.

**Files**: new `.github/workflows/opi-packetstream.yml`, `tests/golden/opi-packetstream.yml`; change `tests/{repo,opi-packetstream}.sh`, `README.md`, `CLAUDE.md`, `.specify/templates/plan-template.md`.

**Work**: the "Workflow" contract. README: owner actions; `check` on days 1 and 7 and after each `apply`; read the `opi-packetstream:` lines in Loki by run ID (Actions shows only the exit status), and treat missing lines or exit 69 as unknown; the manual legacy restart; rollback by digest; the full removal of "Rollback"; leftover cleanup (`psclient` image, installer volume).

**Accept**: AC-036 to AC-039. **Tests**: golden pair, the four-condition `if:` fixtures, `run:` block cases (bad CID ends before a connection; `check` sends no PacketStream value; exported values are unset before the first program), resolve cases for `current` and `digest` (malformed, unknown, digest of another value returned, no annotation). Do not dispatch the workflow.

### Parallel work

G1 first. Then P1 beside P3. P2 follows P1. P3b follows P3. P4 follows P3b (its stub tests can start against the contract). P5 follows P4 and needs an image published by P1.

## Test plan (qa)

| Criteria | Where |
|---|---|
| AC-001, AC-002 | `tests/packetstream-image.sh` fixtures |
| AC-003 to AC-008 | `smoke.sh` in `build-packetstream`; size boundary in `tests/packetstream-image.sh` |
| AC-009, AC-010, AC-047 | `tests/image-workflow.sh`; one anonymous manifest read after merge |
| AC-011 to AC-030 | `tests/opi-packetstream.sh`; AC-025, AC-026 also `packetstream-apply` |
| AC-031 to AC-035 | `packetstream-apply` and `honeygain-apply`; AC-034 also stubs |
| AC-036, AC-037 | `tests/repo.sh` fixtures |
| AC-038, AC-039 | `tests/opi-packetstream.sh` |
| AC-040 to AC-042, AC-046 | `tests/image-update.sh` |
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
10. The installed lock number never decreases while the lock exists.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| resolve | catalog unreachable, bad JSON, bad signature, rotated key, withdrawn release, redirect | `upstream.sh` rules | job red, nothing dispatched or published | `image-update.sh`, `packetstream-image.sh` |
| fetch | short, long or altered blob | size, SHA-256 | build red | `packetstream-image.sh` |
| build | client needs a writable or executable path | smoke run | build red, `current` unmoved | `smoke.sh` |
| publish | artifact differs from what upstream lists, or upstream moved | own resolve and re-hash | nothing published for PacketStream; next daily run rebuilds | `image-workflow.sh` |
| publish | one platform or one job fails | per-image checks | no manifest for it; other images publish | `image-workflow.sh` |
| daily | build or publish fails, or `current` skipped | run history | daily run red after 48 h or on the failed run | `image-update.sh` |
| workflow resolve | no `current`, unknown digest, no annotation, registry down | shape checks | red before SSH | stub |
| preflight | Docker unresponsive | `io_*` status 2 | refuse `docker`, change nothing | stub |
| pull | partial or wrong image | digest, version label | refuse | stub |
| arm | disk full while saving | `arm` fails with `kept=0` or 1 | unarm; restore only saved files | stub |
| switch | old container will not stop or rename | command status | restore | stub |
| settle | client exits, restarts, OOM | supervisor health, `StartedAt` | restore | stub, integration |
| settle | client up but not connected (branch F) | not detected | change confirms; dashboard shows offline | live AC-044 |
| confirm | SSH drops, run cancelled | timer | roll back at 300 s | stub, integration |
| reboot mid-change | boot unit | state file | roll back | stub |
| lock load | nft refuses, Docker restart, nftables restart | unit failure, table check | container stays stopped | integration |
| rollback | old container gone, rename fails | command status | `rollback-failed`, containers stopped, data kept | stub |
| rollback | a newer lock was installed since arm | lock number | keep the newer lock | stub |
| coexistence | new ruleset under a running Honeygain | preflight compare | refuse `lock-outdated` | stub |
| run time | upstream forces an update or refuses the version | dashboard | nothing executes from a writable mount; owner applies a newer image | `smoke.sh`, live |
| run time | tmpfs plus heap exceed 128 MiB | kernel OOM | container restarts under the supervisor; `oom yes` and `peak-mib` in `check` | live AC-045 |

## Pre-mortem

The five likeliest ways this ships and breaks:

1. **The client runs but earns nothing**, because PacketStream now expects `psbootstrap` or drops old clients. Nothing in CI can show it. Prevention: G4 ties the binary to the one the legacy image runs; the owner checks the dashboard within 30 minutes of the first `apply` (AC-044); SC-003 reopens NC-1.
2. **Honeygain stops after a PacketStream deploy**, through the shared lock or member check. Prevention: `lock-outdated`, the lock number, one Honeygain `apply` after P3, the coexistence rows in `packetstream-apply`.
3. **The `earn-app.sh` refactor changes Honeygain behaviour.** Prevention: 023's suites run unchanged in P3; a generated `run.sh` runs under `env -i`.
4. **A takeover rollback leaves the old container wrong** (name `psclient`, default network, running unlocked). Prevention: one stub row and one integration case per legacy kind; AC-018 refuses what is not recognised.
5. **Updates stop without anyone noticing** (key rotation, schema change, failed publish, delayed or disabled cron). Prevention: the daily check goes red on a failed build or 48 h of lag; owner checks on days 1 and 7.

## feiyi-edge-cases

- **Inputs**: applies. CID and device limits (AC-013 to AC-015); newline, space, empty; catalog, label and registry values matched before use; `digest` input matched; unicode refused by `LC_ALL=C` classes.
- **State**: applies. First install, two legacy layouts, reboot mid-change, partial failure per step, rerun is `none`, Honeygain deployed by older code (`lock-outdated`, `repair`), late rollback over a newer lock.
- **Time and concurrency**: applies. One `flock` for all Pi scripts, pending checks in all three, `opi-health` concurrency group, timeouts on every external call, monotonic deadlines, confirm at 299 s and 301 s, `current` re-checked before tagging.
- **Resources**: applies. Disk boundary, memory boundary, tmpfs limits, capped logs, images pruned to the last two confirmed; rolled-back pulls stay until the next confirm, and the old `psclient` image and volume stay until the owner removes them.
- **Permissions and trust**: applies. Owner-only dispatch; the closed binary runs in a job with no secret; `publish` re-derives what it trusts; CID readable by root on the Pi (accepted).
- **UI**: N/A beyond the `mode` and `digest` inputs; every outcome has a fixed line and exit code.

## CI runtime budget

Measured: `test` took 5 min 25 s on `main` (2027-01-01) and 7 min 21 s on an S3 run (2027-01-02), of 10. Adding 024's 90 s before a split gives about 8 min 51 s, before S4 adds its cases. `honeygain-apply` takes 13 to 14 min of 20.

- P1 and P2 add at most 20 s to `test`. If a pull request puts `test` above 8 min, it brings P3b forward.
- P3b splits `test-opi` before P4 adds `tests/opi-packetstream.sh` (at most 60 s; generic cases stay in the Honeygain suite).
- `packetstream-apply` runs beside `honeygain-apply`. `build-packetstream` runs only when selected.

Cost is $0 (public repository, standard runners); the price is wall time.

## Owner actions

| # | Action | When |
|---|---|---|
| 1 | Disable the PacketStream publish in `infrastructure-tools` (scheduled dispatch and Dependabot entry included) and revoke any separate Docker Hub token it holds for `sudtanj/packetstream` | before P1 merges |
| 2 | Add required status checks to the `main` ruleset, which has none today: `test`, `scope`, `opi-apply`, `honeygain-apply`, `build`, `build-honeygain`, and as they appear `build-packetstream`, `test-opi`, `packetstream-apply` | before P1 merges, then at P3b and P4 |
| 3 | Confirm Bitwarden holds `PACKETSTREAM_CID` (and `PACKETSTREAM_DEVICE` if wanted), the machine account can read them, and the Docker Hub token can push `sudtanj/packetstream` | before P1 merges |
| 4 | Run `opi-honeygain` `apply` once (skip if Honeygain was never applied) | after P3 |
| 5 | Stop using `init-packetstream.sh`; have console or LAN access ready | before the first `apply` |
| 6 | `opi-packetstream` `check`, then `apply`; dashboard within 30 minutes; `check` on days 1 and 7 (version, memory and peak under 96 MiB, no OOM, date of the last daily run) | after P5 |
| 7 | Remove Watchtower, the `psclient` image and the installer volume if no longer needed | after the first confirm |

## Rollout

Merge in the order of "Merge order", with the owner actions at the points above. Publishing starts with P1; read the manifest without login afterwards.

## Rollback

- **A change on the Pi**: automatic within 5 minutes unless confirmed.
- **A bad image after confirm**: `opi-packetstream` `apply` with `digest` set to an earlier manifest (from the run summary or the `sha-` tags). Commit `docker-images/packetstream/hold` to keep `current` from advancing. No registry write by hand.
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
- **Repository**: each step reverts alone. A revert of `earn-net.sh` must still raise `EARN_LOCK_SEQ`. Reverting P3 after a Pi deployment needs one Honeygain `apply` from the reverted `main`. There is no way back to the `infrastructure-tools` container after confirm; its script still exists in that repository.

## Open risks

| # | Risk | Handling |
|---|---|---|
| R1 | The directly run client may be rejected or unsupported | AC-044, SC-003; owner decides |
| R2 | Nobody has measured memory with traffic; CI sees an offline floor only | AC-045, `peak-mib`; cap 128 MiB |
| R3 | Anyone holding the catalog signing key or the Docker Hub token reaches the Pi at the next `apply` | accepted |
| R4 | Signature payload format unverified | G5; stop if it fails |
| R5 | `earn-app.sh` refactor of code that has not run on the Pi yet | P3 acceptance rule |
| R6 | 023 S3 is a draft with conflicts, S2b has no pull request; names may drift | re-read merged files before each step |
| R7 | `ubuntu-24.04-arm` may be unavailable for G1 | QEMU, and memory figures from amd64 only |
| R8 | Terms of service: public republication | accepted by owner |
| R9 | `publish` checks the binary and the image settings, not every other file a hostile build job could add | residual; the entrypoint is the verified binary on a read-only root |
| R10 | Running code from anonymous memory is not blocked | accepted, as any network client |
| R11 | `packetstream-apply` may exceed its time | P4 measures; split cases if over 15 min |

## Infrastructure assessment

From devops, 2027-01-02. No new infrastructure and no cost beyond wall time. Read only: the Pi's kernel and Docker are unverified.

| Item | Finding | Disposition |
|---|---|---|
| B1 (Blocker) | Retagging `current` by hand needs the token outside CI and is undone; removal commands incomplete | `digest` input, `hold`, full removal list (P5, Rollback) |
| S1 | A failed dispatched build mails nobody; crons are delayed or disabled | P2 daily failure rules; owner checks |
| S2 | tmpfs plus `GOMEMLIMIT` pass the cap | state 16 MiB, `/tmp` 8 MiB, `GOMEMLIMIT` 64 MiB, 192 MiB preflight, `peak-mib` |
| S3 | tmpfs and cgroup vanish at exit | sample while running (G1, `smoke.sh`) |
| S4 | `test` near its limit | P3b; `confirm_secs` override; apply time unproven (R11) |
| S5 | `main` requires no status check | owner action 2 |
| S6 | 023's prune names `sudtanj/honeygain` | repository derived from `APP`, tested both ways |
| S7 | 023 S3 draft, S2b absent | merge order rewritten |
| S8 | Pi output is in Loki only; nothing watches the app | README, owner checks days 1 and 7 |
| N1 | arm64 build needs no QEMU | kept for the smoke run, stated as liveness only |
| N2 | 25 MB gate is loose | commit measured plus 5% |
| N3 | Two runs may race on `current` | `publish` re-checks the floor before tagging |
| N4 | Leftover images and volume | README cleanup, owner action 7 |

## Threat model

From the security review, 2027-01-02. No unauthenticated path to the Pi. Not covered by it: no tests run, signature not verified, binaries not analysed, 023 S4 unread. It found no log shipper for the Pi's container logs in the repository (not checked on the Pi).

| Item | Finding | Disposition |
|---|---|---|
| H1 (High) | `publish` could take tags and images from the job that ran the binary | "Publish" contract, AC-047 |
| H2 (High) | a rolled-back `psclient` takeover ran with no lock | restored stopped (D8), invariant 3 |
| M1 | a late rollback could restore a stale lock | lock number, AC-048; no deletion in `restore_files` |
| M2 | G5 failure fell back to TLS | stop and escalate; contract and fixtures |
| M3 | unvalidated upstream values reach arithmetic; redirects followed | value forms, fail closed, `--max-redirs 0` |
| M4 | CID tests covered output only | sentinel across files and command lines; de-export |
| M5 | `APP` drives removal in root code | `APP` list, `${STATE_DIR:?}`, name check, isolation tests |
| L1 | retagging is undone by a later build | `hold` |
| L2 | `noexec` does not stop in-memory code | spec reworded; accepted (R10). A seccomp rule is deferred: a custom profile to keep in step with Docker's default, for a binary that already runs as the network client |
| L3 | G1 workflow rules | in G1 |
| L4 | DNS reply handling | in "Preflight additions" |
| L5 | `infrastructure-tools` publisher | gate on P1, owner action 1 |
| Info | copy of the 023 S4 workflow unreviewed | P3 re-reads it; security re-reviews P5 |

## G1 results

Pending (T003).

## Complexity Tracking

| Addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| `scripts/opi/earn-app.sh` | second app on the same change machinery | a copy doubles every fix on a script that runs as root |
| Fourth image job | a closed binary runs during the build | sharing a job lets it touch other images' artifact |
| `fetch.sh` beside `upstream.sh` | the daily check must not download binaries | one script would fetch 30 MB a day to compare lines |
| Catalog signature check with a committed key | the only evidence of who wrote a release | TLS alone trusts whoever serves the file |
| `publish` resolves and re-hashes | the build job is not trusted | its own output would vouch for it |
| `EARN_LOCK_SEQ` | two apps install one lock | restoring by content alone cannot tell older from newer |
| `digest` workflow input | rollback without a registry write | retagging by hand |
| `stale-hours` and run history in the daily check | a failed publish is otherwise silent | git state would need commits |
| `test-opi` job | `test` is near 10 minutes | fewer tests |
| `jq`, `openssl`, `curl` on the hosted runner | parse and verify upstream files | bash builtins cannot verify ed25519 |
| `dd`, `od` on the Pi | resolve one name through AdGuard without changing the Pi | the system resolver is not the container's resolver |
| Temporary G1 workflow | evidence before building | nothing may run these binaries on the planning VM |
