# Implementation Plan: PacketStream on the Orange Pi, built here and deployed by hand

**Branch**: `opi-packetstream-plan` | **Date**: 2027-01-02 | **Spec**: [spec.md](spec.md) | **Tasks**: [tasks.md](tasks.md)

Status: draft. The devops and security assessments are not yet folded in. Research, data model and contracts live in this file, as in specs 022 and 023.

## Hard rules

1. Nobody dispatches `opi-packetstream.yml` until the owner says so, in `check` mode too. No agent contacts the Pi.
2. Pull request and push CI never contacts the Pi, never uses the real CID, and runs the PacketStream binaries only with no network.
3. No tracked file, log, summary, artifact or error message holds the CID, device name or suffix, an owner address, a tailnet name, container logs or `psbootstrap status` output.

## Where the plan departs from the spec text

Task T001 writes these into `spec.md`. T004 finishes it once gate G1 has run.

| # | Change | Where | Why |
|---|---|---|---|
| D1 | NC-1 is answered: (a), run the hash-pinned client directly and drop `psbootstrap` | NC-1 | Owner answer after spec commit 880ea22. |
| D2 | The catalog is signed. The build verifies its ed25519 signature against a key committed here | Evidence, FR-002, Accepted risks | `catalog.signatures.json` and `trust.json` exist beside the catalog. Applies if G1 finds the signed payload format (check G5). |
| D3 | AC-002 is met by never downloading the bootstrap archive or an installer | AC-002 | The archive holds only `psbootstrap` and CA certificates, and distroless has certificates. |
| D4 | Branch F only: "settled" means the container stays up for 60 s with no restart and no OOM kill. No `status` output exists | AC-012, AC-022, AC-045 | `status` is a `psbootstrap` command. |
| D5 | Branch F only: the image holds and labels no supervisor, and a supervisor release alone triggers nothing (a `sequence` rise still does) | FR-001, AC-003, AC-040 | Nothing ships it. |
| D6 | A restored container from `packetstream-net` keeps restart `no` and runs under the supervisor | AC-026 | Same as 023 D5: Docker must not start it before the lock. |
| D7 | New refusal `lock-outdated`: PacketStream will not replace the lock under a running Honeygain supervisor | AC-016, AC-034 | See "Shared pieces". |

## Summary

Build `sudtanj/packetstream` here on `distroless/static` from the client PacketStream lists in its signed catalog, publish it for arm64 and amd64, and let a daily job rebuild it. Deploy it with `scripts/opi/packetstream.sh` on 023's `earn-net` and lock. The change, confirm, rollback and supervisor code moves out of `honeygain.sh` into `scripts/opi/earn-app.sh`, which both apps use.

Gate G1 runs first and picks the branch:

- **Branch A**: `psbootstrap` starts the client from the image under the required restrictions. It is the entrypoint.
- **Branch F** (fallback, owner decision): the catalog's client binary is the entrypoint, as the `infrastructure-tools` image runs it today.

**Expect branch F.** Static reading of `psbootstrap` v1.0.1 from the official arm64 archive (nothing was run) shows a role manager that downloads artifacts into slots under `/var/lib/packetstream`, verifies them and executes them there, with probation and rollback between two slots. The spec forbids an executable state area, and no path to a client elsewhere was found. The plan is written for F; "Branch A deltas" lists what changes if G1 says otherwise.

## Technical Context

- **Execution Environment**: `docker.io/sudtanj/dilu-runner` by digest. Exceptions: the image jobs (a fourth: `build-packetstream`), the daily update job and the CI apply job, on bare hosted runners. The Pi script uses the Pi's own tools.
- **Language**: bash 5.3 builtins in CI; bash on the Pi; one Dockerfile. `jq`, `openssl`, `curl` and `sha256sum` on the hosted runner only, in `upstream.sh` and `fetch.sh`.
- **Secrets**: `PACKETSTREAM_CID`, `PACKETSTREAM_DEVICE?`, and spec 022's Pi access keys. No new key type.
- **Dependencies**: as 023, plus `dd` and `od` on the Pi for one DNS query.
- **Storage**: `/var/lib/packetstream-deploy` on the Pi (mode 700). The container's state area is a tmpfs; there is no volume.
- **Testing**: `tests/*.sh` in dilu-runner; `docker-images/packetstream/smoke.sh` in the image job; `tests/integration/packetstream-apply.sh` on a hosted runner.
- **Target**: Orange Pi Zero 3, `aarch64`, SD card.
- **Constraints**: container 0.25 CPU, 128 MiB (target at most 96 MiB used), 64 processes; 5 minute confirm window; `test` job limit 10 minutes; the planning VM runs no docker, make, go or test suites.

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

Not known: whether the client runs without `psbootstrap` at this version (the `infrastructure-tools` image does so with whatever `psclient:latest` holds), what it writes to `$HOME`, and its memory use. G1 answers all three offline. Only the live run shows that PacketStream accepts it.

### Decisions

| Decision | Chosen | Rejected |
|---|---|---|
| Base | `distroless/static-debian13:nonroot` by digest | copying `psbootstrap`'s one-layer image (unsigned tarball load, no gain) |
| Download and check | `upstream.sh` resolves, `fetch.sh` downloads and checks size and SHA-256, the Dockerfile only copies | `ADD --checksum` (no size check, and failure cases cannot be stubbed); downloading in `upstream.sh` (the daily check would fetch 30 MB to compare a few lines) |
| Authenticity | pin the catalog public key; a signature failure fails the resolve | TLS only; verifying `trust.json`'s root signatures (the root keys are only inside `psbootstrap`) |
| Where the closed binary runs in CI | its own job `build-packetstream` and artifact, as `build-honeygain` | the shared `build` job (a hostile binary could poison other images); turning both closed jobs into a matrix (renames 023's job and rewrites its rules) |
| State area | tmpfs, `noexec`, 64 MiB, counted in the 128 MiB cap | a named volume (no size limit); a loop-mounted file (root setup on an SD card) |
| Deploy code | extract `earn-app.sh` from `honeygain.sh`; each app is a short script of settings and hooks | a copy of `honeygain.sh` (about 850 lines twice, and every fix made twice) |
| CID into the container | `CID="$cid" docker create -e CID` | `-e CID=value` (on the process list); an env file on disk |

## Architecture

```text
image:   catalog (signed) -> upstream.sh -> fetch.sh -> job build-packetstream -> publish -> manifest + current
updates: packetstream-versions.yml -> image-update.sh packetstream -> dispatch docker-images.yml
deploy:  opi-packetstream.yml -> registry (current -> version, digest) -> dilu-ssh -> bash -s
         stdin: earn-net.sh + earn-app.sh + packetstream.sh
Pi:      opi-earn-lock (before Docker) -> supervisor opi-packetstream.service -> container on earn-net
         rollback timer (300 s) and boot unit revert anything unconfirmed
```

## Shared pieces and merge order

| Shared file | 023 owner | What 024 changes | 024 step |
|---|---|---|---|
| `scripts/opi/earn-net.sh`, `tests/golden/earn-net.sh` | S3 | `EARN_APPS` gains `packetstream`; `br-pstream` in `bridges` and a same-bridge drop; `earn_net_ok` knows `packetstream-net`; new `EARN_VARS` array | P3 |
| `scripts/opi/honeygain.sh` and golden | S3 | generic code moves to `earn-app.sh`; behaviour and output unchanged | P3 |
| `scripts/opi/tailscale.sh` and golden | S3 | busy while a PacketStream change is pending | P3 |
| `.github/workflows/opi-honeygain.yml` and golden | S4 | sends `earn-app.sh` too | P3 |
| `.github/workflows/docker-images.yml` | S1, S2a, S2b | job `build-packetstream`; `publish` takes a third artifact | P1 |
| `tests/repo.sh` | all | rules per step; constitution version string | P1 to P5 |
| `.specify/memory/constitution.md` | 2.7.0 in S3 | 2.8.0 in P1, 2.9.0 in P3 (next free numbers if 023 takes them) | P1, P3 |
| `tests/public.sh` | S3 | the `packetstream-net` subnet in the allow-list | P3 |
| `.github/workflows/ci.yml` | S3 | job `packetstream-apply` | P4 |

**Merge order.** 023 S3, then 023 S2b, then 023 S4. Then 024 P1, P2, P3, P4, P5, one pull request each. P1 and P2 need only S3 and S2b; P3 needs S4. P3 may be written while P1 and P2 are in review, and rebases on them. Before branching any step, run `git fetch` and read the merged 023 files: this plan was written against S3 while it was still changing (PR #49).

**The lock and a running Honeygain.** The installed `lock.sh` and `lock.nft` are shared. A new ruleset loaded under a Honeygain supervisor can make it see a table that differs from its saved list for a moment and stop its container. So after P3 merges, the owner runs `opi-honeygain` `apply` once (it reports `repair` or `replace`). PacketStream's preflight refuses with `lock-outdated` while a Honeygain supervisor is active and the installed `lock.nft` differs from `earn_ruleset`. Every later PacketStream change then loads an identical table.

## Contracts

### Resolve (`docker-images/packetstream/upstream.sh`)

Writes `versions.env` and `tags` (both gitignored), in the grammar `image-inputs.sh` reads:

```text
PS_VERSION=x.y.z          PS_SEQUENCE=n          PS_TRUST_GENERATION=n
PS_SHA256_AMD64=<64 hex>  PS_SIZE_AMD64=n
PS_SHA256_ARM64=<64 hex>  PS_SIZE_ARM64=n
STATIC_SHA256=<64 hex>
```

`tags` is `x.y.z` then `current` (the upstream `v` is stripped). Rules, each red (exit 1, no files left): catalog, `version.json` or signature file unreachable or unreadable; signature does not verify; `schema` not 1; `version.json` and catalog name different client versions; `linux_amd64` or `linux_arm64` missing; `path` not equal to `dist/linux-v1/blobs/sha256/<sha256>`; size not 1 to 9 digits. Compared with the label of `current` (none: accept): `trust_generation` differs; `sequence` lower; client version older. The base is taken by index digest with both platforms (`index_digest`).

The key file `catalog-key` holds the base64 public key. A key rotation turns the daily job red until the owner commits the new key.

### Fetch (`docker-images/packetstream/fetch.sh`)

Reads `versions.env`, downloads both blobs over HTTPS from `client-dl.packetstream.io` with `io_fetch` capped at the expected size, checks size then SHA-256, and writes `client-amd64` and `client-arm64` (gitignored) beside the Dockerfile. Any mismatch removes both and exits non-zero. It runs no downloaded file.

### Image

- `FROM gcr.io/distroless/static-debian13:nonroot@sha256:${STATIC_SHA256}`; `ARG TARGETARCH`; `COPY --chmod=0555 client-${TARGETARCH} /usr/local/bin/psclient`.
- `ENV PS_IS_DOCKER=true HOME=/var/lib/packetstream GOMEMLIMIT=80MiB`; `USER 65532:65532`; entrypoint `/usr/local/bin/psclient`.
- Labels: `org.opencontainers.image.version`, `io.github.sudtanj.upstream` (`versions.env` on one line, added by the build job).
- `platforms`: `linux/arm64`. Compressed size at most 25,000,000 bytes per platform (`docker save | gzip | wc -c`).

### Container flags

`--restart no --hostname <base>-<6 hex> --network earn-net --dns 94.140.14.15 --dns 94.140.15.16 --sysctl net.ipv6.conf.all.disable_ipv6=1 --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m --tmpfs /var/lib/packetstream:rw,noexec,nosuid,nodev,size=64m,uid=65532,gid=65532,mode=0700 --cpus 0.25 --cpu-shares 256 --memory 128m --memory-swap 128m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges --log-driver json-file --log-opt max-size=1m --log-opt max-file=1 --label com.centurylinklabs.watchtower.enable=false --label opi-packetstream.spec=<image>|<LIMITS> -e CID`. No published port, no volume, no override.

### `earn-app.sh`

Sent after `earn-net.sh`, before the app script; defines functions only. It holds what `honeygain.sh` has today: the generic `io_*` wrappers, output and change record, preflight frame, classify, usage and health, units, arm, prepare, change, restore, confirm, retire, supervise, `check`, `apply`, `status`, `main`.

An app script sets variables and defines hooks, then calls `main`:

| Name | Honeygain | PacketStream |
|---|---|---|
| `APP` (gives container names, `opi-$APP` units and prefix, `/var/lib/$APP-deploy`) | `honeygain` | `packetstream` |
| `image_re`, `LIMITS` | as today | `^docker\.io/sudtanj/packetstream:x.y.z@sha256:...$` |
| `APP_OLD_NET`, `APP_OLD_UNIT`, `APP_OLD_SCRIPT`, `APP_OLD_CHAIN` | `honeygain-net` and its lock | `packetstream-net`, `packetstream-dns-lock`, `PACKETSTREAM-DNS` |
| `app_inputs` | email, password, device | CID, device |
| `app_create NAME DEVICE` | today's flags | flags above |
| `app_config_match` | `args_match` | `CID=` in `.Config.Env` and the hostname `^<base>-[0-9a-f]{6}$` |
| `app_find_old` | `CTR`, by label or network | name and kind of the old container, or a refusal |
| `app_preflight` | none | memory, DNS, installer, legacy conflict, `lock-outdated` |
| `app_settle` | today's 20 s | 60 s |

`run.sh` for the units is `declare -p "${EARN_VARS[@]}" "${APP_VARS[@]}"` plus `declare -f`, so a new variable cannot be left out of one list. A test runs the generated file under `env -i` with `set -u` for every unit mode.

The `prev` record gains `old_name` and `old_kind`. Rollback renames the kept container back to `old_name`.

### PacketStream states on the Pi

| Found | `change` | On rollback |
|---|---|---|
| no PacketStream container | `install` | no container left; network and lock removed only if no app container exists |
| `packetstream` on `packetstream-net` (infrastructure-tools) | `takeover` | name and network back, restart `no`, supervisor in `restored` mode with the recorded DNS pair, new lock plus the old rules |
| a container whose image is `packetstream/psclient`, any name, not on `packetstream-net` | `takeover` | name, network, restart policy and DNS back, started as before; no supervisor, no lock |
| entrypoint `psbootstrap` without our label | refuse `installer` | |
| both legacy kinds, or more than one `psclient` container | refuse `legacy-conflict` | |
| ours, same image, CID, base name, limits, lock and units | `none` | |
| ours, something differs | `replace` (container) or `repair` (lock or units only) | previous container |

`docker ps` or `inspect` failing is `preflight fail docker`, never "absent". Confirm removes the old container and, for the first takeover kind, `packetstream-net`, the unit, the script and the chain. The `psclient` image and the installer's volume are left alone. A `watchtower` container gets `warn watchtower-present` and is not touched.

### Preflight additions

On top of 023's list: `client-dl.packetstream.io` resolves through `94.140.14.15` to an address other than `0.0.0.0` (`preflight fail dns`; one UDP query built in bash, read with `dd bs=512 count=1`); `MemAvailable` at least 131072 kB when no PacketStream container exists (`memory`); the installed lock is current or no Honeygain supervisor is active (`lock-outdated`). Disk: 200 MB on Docker's root and `/var/lib`, as 023.

New output lines, each in the grammar and in the workflow filter: `preflight fail (dns|memory|installer|legacy-conflict|lock-outdated)`, `preflight fail input (PACKETSTREAM_CID|PACKETSTREAM_DEVICE|IMAGE)`, `warn (watchtower-present|honeygain-pending|tailscale-pending)`.

### Workflow `opi-packetstream.yml`

A byte-for-byte copy of the merged `opi-honeygain.yml` with the names, `DILU_KEYS`, resolve target (`packetstream:current`) and three scripts changed. Dispatch from `main` by the owner only, `mode` `check` or `apply`, concurrency group `opi-health`. CID and device are validated on the runner before any connection and sent only for `apply`.

### Branch A deltas

Used only if G1 passes branch A. `versions.env` adds `PS_SUPERVISOR_VERSION`, `_SHA256_*`, `_SIZE_*`; the image holds `psbootstrap` as entrypoint and the client at the path G1 found, plus any file G1 shows it needs, with `max-unpacked` set to the measured size plus 5%; `app_settle` polls `psbootstrap status --json --require-settled` for up to 120 s with its output discarded; `check` prints `settled (yes|no|unknown)`; D4 and D5 do not apply.

## Steps and engineer briefs

Common constraints for every brief: public repository, placeholders only; no `set -x`; no secret in a file, log or CI argument; private addresses in tests built from fragments; never contact the Pi, dispatch a workflow against it or run `gh workflow run` by hand; on the planning VM run only `bash -n`, `tests/public.sh`, `git` and `grep`, and push to read CI; load the anti-slop and edge-case skills first. Write tests before code.

### G1. Gate: how the binaries behave offline

**Goal**: choose branch A or F with CI evidence.

**Files**: a temporary `.github/workflows/g1-packetstream.yml` on a draft pull request titled "temporary: gate G1, do not merge"; results into this file under "G1 results". The workflow never reaches `main`. `tests/repo.sh` will reject it in the `test` job; that is expected on this branch.

**Interfaces**: matrix `ubuntu-24.04` and `ubuntu-24.04-arm` (native, so memory figures are real; use QEMU if the arm runner is not offered), `contents: read`, no secret. Resolve from the catalog, check size and SHA-256, build a throwaway image on digest-pinned distroless with `psbootstrap` and `psclient` in `/usr/local/bin`. Every run: `--network none --read-only`, the two tmpfs of "Container flags", `--cap-drop ALL`, `--memory 128m --memory-swap 128m`, `CID=1TestCid`.

| Check | What runs | Record |
|---|---|---|
| G1 | `psbootstrap`, 180 s, `PS_IS_DOCKER=true` | process list with each `/proc/<pid>/exe` path and SHA-256, state listing, exit code, output |
| G2 | the same with an executable, writable state volume (observation only, still offline) | what it creates, and whether it then starts anything |
| G3 | `psclient` directly, 180 s | as G1, plus `memory.peak` and bytes written to state |
| G4 | SHA-256 of `psclient` against the `linux_arm64` and `linux_amd64` client inside `packetstream/psclient:latest`, pulled by digest and not run | equal or not |
| G5 | `openssl pkeyutl -verify -rawin` of `catalog.json` with the `trust.json` key | verifies or not; if not, try to find the signed form |

**Pass and fail**:

- **A passes** only if G1 shows a process, within 120 s, whose executable is an image path outside the state area with the client's SHA-256, and no other non-image executable. Anything else fails A, including "waits for the network": that means it must download before it can run a client.
- **F passes** if G3 shows the client as the only process, no exec, permission, read-only or missing-file error, `memory.peak` at most 96 MiB, at most 8 MiB in state, no ELF file in state, and either still running at 180 s or exiting with a network error that it also produces with a writable state. No OOM kill.
- **F fails** otherwise. Stop the feature, publish nothing, and send the owner the evidence.
- G4 unequal is a warning in the record. G5 failing drops D2 and keeps the spec's accepted risk; record it.

Also record, from static evidence, what `psbootstrap` does on a newer catalog release (download to the other slot, probation, fall back) and that state must survive a restart for that to work.

**Accept**: AC-006 (evidence), FR-004. **Constraint**: no networked run of any PacketStream binary.

### P1. Image and publishing (US1)

**Goal**: `sudtanj/packetstream` built, tested and published from `main`.

**Files**: new `docker-images/packetstream/{Dockerfile,upstream.sh,fetch.sh,catalog-key,platforms,smoke.sh,README.md}`, `tests/packetstream-image.sh`, `tests/fixtures/packetstream/`; change `.github/workflows/docker-images.yml`, `.gitignore`, `tests/{image-update,image-workflow,detect-images,repo}.sh`, constitution (2.8.0), `CLAUDE.md`, `README.md`.

**Work**:

1. Constitution 2.8.0 covers all of 024's CI additions at once: job `build-packetstream` with QEMU, build-time inputs, the daily job, the fourth joined workflow and its golden pairs, job `packetstream-apply`, the Principle II sentence.
2. `upstream.sh`, `fetch.sh`, Dockerfile and `smoke.sh` per Contracts. Reuse `upstream-lib.sh` and `feiyi-io.sh`.
3. `build-packetstream`: the shape of `build-honeygain` after S2b (resolve, then `fetch.sh`, both builds, size, smoke, artifact `images-packetstream`). No secret, `contents: read`, `GH_TOKEN` on the resolve step only.
4. `build` skips `packetstream` in both loops. `publish`: `needs` three jobs; the `if:` gains the third clause; each closed artifact contributes only its own name and `images` contributes neither; tags come from the resolver output in the checkout, never from an artifact; record `packetstream-digest`.
5. `smoke.sh <image>`, for both platforms: no shell, package manager, setuid or setgid file; uid 65532; `PS_IS_DOCKER=true`; the label hash equals the SHA-256 of `/usr/local/bin/psclient` in `docker export`; compressed size gate. Then the G1 run: real image with the flags above and no network, up 30 s or the exit G1 recorded, executable hash equal to the label. A digest-pinned busybox with the same tmpfs options shows that a script written to `/tmp` or state is refused, that 64 MiB fits and one more byte fails.
6. `tests/repo.sh`: turn the honeygain job rules into rules for a closed-image job taking name and job, and apply them to both. QEMU only in those two jobs.

**Accept**: AC-001 to AC-010. Other images build and publish as before.

**Tests**: `tests/packetstream-image.sh` (fixtures: one byte changed, size plus and minus one, missing platform, bad path, bad signature, 25,000,000 passes and 25,000,001 fails; no file names `dist/linux-v1/bootstrap` or an installer; no committed hash); `tests/image-workflow.sh` (publish with each combination of three jobs, one platform failing, crossed artifact rejected in all directions); `tests/detect-images.sh`.

### P2. Daily updates (US5)

**Goal**: a new release is published within 24 hours, with nothing written to git.

**Files**: new `.github/workflows/packetstream-versions.yml` (cron `11 5 * * *`, from `main`, `contents: read`, `actions: write`, the shape of `honeygain-versions.yml`); change `tests/{image-update,repo}.sh`, `README.md`.

**Work**: the job runs `scripts/ci/image-update.sh packetstream`. The library is unchanged. The image README says how to hold back a release (disable the workflow, retag `current` to an old digest, `apply`) and that the resolver's floor then refuses the newer release only until the tag moves again.

**Accept**: AC-040 to AC-042. **Tests**: rows in `tests/image-update.sh` for each trigger, no change, each red case, older client with higher sequence, no `current`, no git write.

### P3. Share the deploy code (US3, prerequisite)

**Goal**: `earn-app.sh` holds the generic code, Honeygain behaves exactly as before, and the lock knows PacketStream.

**Files**: new `scripts/opi/earn-app.sh`, `tests/golden/earn-app.sh`; change `scripts/opi/{honeygain,earn-net,tailscale}.sh`, their golden copies, `.github/workflows/opi-honeygain.yml` and golden, `tests/{opi-honeygain,opi-tailscale,public,repo}.sh`, `tests/integration/honeygain-apply.sh`, constitution (2.9.0), `README.md`.

**Work**: move code without rewriting it; introduce only the names in the `earn-app.sh` table; add the `earn-net.sh` changes of "Shared pieces"; add the PacketStream pending check to `honeygain.sh` and `tailscale.sh` (exit 13).

**Accept**: every 023 test passes with its assertions unchanged, apart from the added bridge in ruleset expectations, the three-file send and `run.sh` content. If that cannot be done, stop and report; do not weaken a 023 assertion. AC-033, AC-034 (CI half).

**Tests**: 023's stub and integration suites; `run.sh` under `env -i`; busy cases in `tests/opi-tailscale.sh` and `tests/opi-honeygain.sh`; `tests/repo.sh` golden pair and a mutation that removes `earn-app.sh` from the send.

### P4. PacketStream script and real test (US2, US3)

**Goal**: `scripts/opi/packetstream.sh`, proven with stubs and with real Docker, systemd and nftables.

**Files**: new `scripts/opi/packetstream.sh`, `tests/golden/packetstream.sh`, `tests/opi-packetstream.sh`, `tests/integration/packetstream-apply.sh`; change `.github/workflows/ci.yml`, `tests/repo.sh`. Take the takeover commands for the integration fixtures from `infrastructure-tools` `bash-scripts/init-packetstream.sh`.

**Work**: settings and hooks only. Anything that looks generic belongs in `earn-app.sh`, with its golden copy. Job `packetstream-apply`: `ubuntu-24.04`, `timeout-minutes: 20`, `contents: read`, no secret; same rules in `tests/repo.sh` as `honeygain-apply`.

**Accept**: AC-011 to AC-035, AC-038, AC-043.

**Tests**: stubs cover the input table, every refusal and both sides of each boundary, each row of "states on the Pi", a failure at each step, sentinel values in every command output. Integration covers only what differs from Honeygain: install and confirm, missed confirmation, failing container, both takeovers with their rollback, `packetstream-net` retire, coexistence with a running Honeygain stand-in (no restart, no reachability, lock intact), a probe container named `packetstream` for AC-032, and a lock that cannot load. Keep it under 12 minutes.

### P5. Workflow and docs (US4)

**Goal**: owner-only dispatch.

**Files**: new `.github/workflows/opi-packetstream.yml`, `tests/golden/opi-packetstream.yml`; change `tests/{repo,opi-packetstream}.sh`, `README.md`, `CLAUDE.md`, `.specify/templates/plan-template.md`.

**Accept**: AC-036 to AC-039. **Tests**: golden pair, the four-condition `if:` fixtures, `run:` block cases (bad CID ends before a connection; `check` sends no PacketStream value), resolve cases. Do not dispatch the workflow.

### Parallel work

G1 first. Then P1 beside P3. P2 follows P1. P4 follows P3 (its stub tests can start against the contract). P5 follows P4 and needs an image published by P1.

## Test plan (qa)

| Criteria | Where |
|---|---|
| AC-001, AC-002 | `tests/packetstream-image.sh` fixtures |
| AC-003 to AC-008 | `smoke.sh` in `build-packetstream`; size boundary in `tests/packetstream-image.sh` |
| AC-009, AC-010 | `tests/image-workflow.sh`; one anonymous manifest read after merge |
| AC-011 to AC-030 | `tests/opi-packetstream.sh`; AC-025, AC-026 also `packetstream-apply` |
| AC-031 to AC-035 | `packetstream-apply` and `honeygain-apply`; AC-034 also stubs |
| AC-036, AC-037 | `tests/repo.sh` fixtures |
| AC-038, AC-039 | `tests/opi-packetstream.sh` |
| AC-040 to AC-042 | `tests/image-update.sh` |
| AC-043 | `packetstream-apply` |
| AC-044, AC-045 | owner, live |

Beyond the suites, qa checks on the built pull requests: a temporary commit that corrupts one fixture hash turns CI red and is reverted; no log of any job holds the fake CID outside test sources; the property tests below exist.

### Invariants (property tests)

1. No input sequence makes `check` call a writing `io_*` function.
2. For a failure injected at any `io_*` call during `apply`, the end state is `confirmed`, `rolled-back` or `rollback-failed`, with at most one PacketStream container running.
3. A PacketStream container runs only if the lock table loaded, except a restored default-network `psclient` container.
4. A container is renamed or removed only after `prev` and every saved file are on disk.
5. No output line falls outside the grammar, and no line holds a sentinel CID, device, address or command output.
6. A CID is accepted if and only if it matches the regex (random strings around lengths 0, 1, 11, 12).
7. PacketStream runs never stop, start, rename or remove a container whose name starts with `honeygain` or `tailscale`.
8. Resolve output never has a lower `sequence` or client version than `current`'s label.
9. Running rollback twice gives the same state as once.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| resolve | catalog unreachable, bad JSON, bad signature, rotated key, withdrawn release | `upstream.sh` rules | job red, nothing dispatched or published | `image-update.sh` |
| fetch | short, long or altered blob | size, SHA-256 | build red | `packetstream-image.sh` |
| build | client needs a writable or executable path | smoke run | build red, `current` unmoved | `smoke.sh` |
| publish | one platform or one job fails | per-image checks | no manifest for it; other images publish | `image-workflow.sh` |
| workflow resolve | no `current`, no annotation, registry down | shape checks | red before SSH | stub |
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
| coexistence | new ruleset under a running Honeygain | preflight compare | refuse `lock-outdated` | stub |
| run time | upstream forces an update or refuses the version | dashboard | nothing executes from a writable path; owner applies a newer image | `smoke.sh`, live |
| run time | tmpfs plus heap exceed 128 MiB | kernel OOM | container restarts under the supervisor; `oom yes` in `check` | live AC-045 |

## Pre-mortem

The five likeliest ways this ships and breaks:

1. **The client runs but earns nothing**, because PacketStream now expects `psbootstrap` or drops old clients. Nothing in CI can show it. Prevention: G4 ties the binary to the one the legacy image runs; the owner checks the dashboard within 30 minutes of the first `apply` (AC-044); SC-003 reopens NC-1.
2. **Honeygain stops after a PacketStream deploy**, through the shared lock or member check. Prevention: `lock-outdated`, one Honeygain `apply` after P3, the coexistence rows in `packetstream-apply`.
3. **The `earn-app.sh` refactor changes Honeygain behaviour.** Prevention: 023's suites run unchanged in P3; a generated `run.sh` runs under `env -i`.
4. **A takeover rollback leaves the old container wrong** (name `psclient`, default network, restart policy). Prevention: one stub row and one integration case per legacy kind; AC-018 refuses what is not recognised.
5. **The daily job goes red and stays red** (key rotation, schema change, DNS block), so the Pi falls behind. Prevention: a red scheduled run mails the owner; the README names each cause and the one-line fix.

## feiyi-edge-cases

- **Inputs**: applies. CID and device limits (AC-013 to AC-015); newline, space, empty; malformed catalog, annotation and registry answers; unicode refused by `LC_ALL=C` classes.
- **State**: applies. First install, two legacy layouts, reboot mid-change, partial failure per step, rerun is `none`, Honeygain deployed by older code (`lock-outdated`, `repair`).
- **Time and concurrency**: applies. One `flock` for all Pi scripts, pending checks in all three, `opi-health` concurrency group, timeouts on every external call, monotonic deadlines, confirm at 299 s and 301 s.
- **Resources**: applies. Disk boundary, memory boundary, tmpfs limit, capped logs, images pruned to the last two confirmed, no cache or volume that grows.
- **Permissions and trust**: applies. Owner-only dispatch; the closed binary runs in a job with no secret; `publish` trusts names from the checkout; CID readable by root on the Pi (accepted).
- **UI**: N/A beyond the one `mode` input; every outcome has a fixed line and exit code.

## CI runtime budget

Measured on `main` on 2027-01-01 (run 53219768821): `test` 5 min 25 s of 10; within it `tests/repo.sh` about 2 min and `tests/opi-tailscale.sh` 67 s. `honeygain-apply` took 14 min of 20 on an early S3 run. 023 S3 and S4 add to `test`; measure again before P1.

- 024 may add at most 90 s to `test`: `tests/opi-packetstream.sh` 60 s (generic cases stay in the Honeygain suite), `repo.sh` 20 s, the rest 10 s.
- If a pull request puts `test` above 8 min, it moves `tests/opi-*.sh` into a second dilu-runner job, `test-opi`, with its `repo.sh` rule, in the same pull request.
- `packetstream-apply` runs beside `honeygain-apply`, under 12 min. `build-packetstream` runs only when selected.

## Rollout

1. Merge in the order above. Publishing starts with P1; check the manifest without login.
2. Owner: disable the PacketStream publish in `infrastructure-tools` before P1 merges.
3. Owner: confirm the Bitwarden keys, machine-account access and Docker Hub push right.
4. Owner, after P3: `opi-honeygain` `apply` (skip if Honeygain was never applied).
5. Owner: stop using `init-packetstream.sh`; have console or LAN access ready.
6. Owner: `opi-packetstream` `check`, then `apply`; dashboard within 30 minutes; `check` after 24 hours (client version, memory under 96 MiB, no OOM).

## Rollback

- **A change on the Pi**: automatic within 5 minutes unless confirmed.
- **A bad image after confirm**: disable `packetstream-versions`, retag `current` to the earlier digest (`docker buildx imagetools create -t ...:current ...@<digest>`), `apply`.
- **Remove PacketStream**: `systemctl disable --now opi-packetstream.service`, `docker rm -f packetstream`; the README gives the lines, including when the shared lock must stay for Honeygain.
- **Repository**: each step reverts alone. Reverting P3 after a Pi deployment needs one Honeygain `apply` from the reverted `main`. There is no way back to the `infrastructure-tools` container after confirm; its script still exists in that repository.

## Open risks

| # | Risk | Handling |
|---|---|---|
| R1 | The directly run client may be rejected or unsupported | AC-044, SC-003; owner decides |
| R2 | Nobody has measured memory with traffic; CI sees an offline floor only | AC-045; cap 128 MiB, `GOMEMLIMIT` 80 MiB |
| R3 | Anyone holding the catalog signing key or the Docker Hub token reaches the Pi at the next `apply` | accepted; signature check narrows it from "controls the server" |
| R4 | Signature payload format unverified | G5 |
| R5 | `earn-app.sh` refactor of code that has not run on the Pi yet | P3 acceptance rule |
| R6 | 023 S3 and S4 are still changing; names here may drift | re-read merged files before each step |
| R7 | `ubuntu-24.04-arm` may be unavailable for G1 | QEMU, and memory figures from amd64 only |
| R8 | Terms of service: public republication | accepted by owner |

## Infrastructure assessment

Pending. The lead sends it; its required changes get folded into the steps above.

## Threat model

Pending. The lead sends the security assessment; its required changes get folded into the steps above.

## G1 results

Pending (T003).

## Complexity Tracking

| Addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| `scripts/opi/earn-app.sh` | second app on the same change machinery | a copy doubles every fix on a script that runs as root |
| Fourth image job | a closed binary runs during the build | sharing a job lets it touch other images' artifact |
| `fetch.sh` beside `upstream.sh` | the daily check must not download binaries | one script would fetch 30 MB a day to compare lines |
| Catalog signature check with a committed key | the only evidence of who wrote a release | TLS alone trusts whoever serves the file |
| `jq`, `openssl`, `curl` on the hosted runner | parse and verify upstream files | bash builtins cannot verify ed25519 |
| `dd`, `od` on the Pi | resolve one name through AdGuard without changing the Pi | the system resolver is not the container's resolver |
| Temporary G1 workflow | evidence before building | nothing may run these binaries on the planning VM |
