# Feature Specification: PacketStream on the Orange Pi, built here and deployed by hand

**Feature Branch**: `024-opi-packetstream`

**Created**: 2027-01-01

**Status**: Draft. NC-1 is answered: the hash-pinned client runs directly, without `psbootstrap`. The plan, the assessments and the critic review are folded in.

**Input**: Owner goal: move PacketStream here from `infrastructure-tools`, publish `sudtanj/packetstream` from the client PacketStream lists in its catalog, and deploy it to the Orange Pi Zero 3 on `earn-net` with confirm and rollback, mirroring spec 023. Work runs in parallel with 023.

## Who and why

The reader is the repository owner, who sells spare home bandwidth from an Orange Pi Zero 3 that boots from an SD card and is also the owner's way into the home network. PacketStream relays strangers' traffic from the home address.

Evidence:

- PacketStream's Linux install is now `curl https://packetstream.io/install.sh`. It downloads a pinned bootstrap archive from `client-dl.packetstream.io` and runs a supervisor, `psbootstrap`, with a named volume at `/var/lib/packetstream`.
- Static reading of `psbootstrap` v1.0.1 shows that it downloads clients into that volume and executes them there. This repository ships pinned, verified, read-only images, so `psbootstrap` is not used.
- The [catalog](https://client-dl.packetstream.io/dist/linux-v1/catalog.json) lists the client with a SHA-256 and size per platform, for a current and a previous release. On 2027-01-01 it named client v2.5.2. A detached ed25519 signature (`catalog.signatures.json`) and the key that names it (`trust.json`) sit beside it.
- The old image sets `PS_IS_DOCKER=true`, which stops the client from replacing itself, and caps memory at 64 MB. The arm64 client has grown from 7.06 to 8.29 MB compressed.
- The `infrastructure-tools` image is built from `packetstream/psclient:latest`, and its deploy script defaults to `sudtanj/packetstream:latest`. It removes the old container before it starts the new one, prints masked client logs, and accepts a CID of any 1 to 64 letters, digits, `_` or `-`.
- On 2027-01-02 Docker Hub held `sudtanj/packetstream` tags `latest` and `v0.1.0` to `v0.1.11`, and no `current`.

**Announcement.** `sudtanj/packetstream` is now built here from the client PacketStream lists in its signed catalog, checked against its hash, on a distroless base. Start `opi-packetstream` from the Actions tab to check the Orange Pi, and choose `apply` to deploy. The container runs only the code in its image, resolves names through AdGuard Family Protection and reaches nothing at home. If the change is not confirmed, the Pi puts the old container back on its own. A daily job publishes each new PacketStream release, and the Pi gets it at your next `apply`.

## Runtime updates

- **Runtime self-update is not allowed.** Every executable that runs in the container comes from the image. No file on a writable mount in the container can be executed. `noexec` does not stop code the binary writes into its own memory (Accepted risks).
- Updates arrive only as a new image, built by the daily job and deployed by the owner's `apply`.
- If PacketStream releases a newer client before the owner's next `apply`, the pinned client keeps running.

**Gate G1 (first task of the plan).** CI runs the catalog's client with no network, a read-only root and non-executable writable mounts, and records errors, memory and what it writes. It also confirms the static reading of `psbootstrap` and checks the catalog signature. **The rule:** if the client does not run under these restrictions, or the signature cannot be verified, nothing is published or deployed and the owner gets the evidence. If `psbootstrap` turns out to start the client from the image without a download, work also stops for the owner.

G1 proves neither that the client earns nor how much memory it uses with traffic. Only the live checks after the first `apply` do (AC-044, AC-045).

**NC-1** (answered 2027-01-01: option a): run the catalog's client binary directly, pinned by hash, as the old image does. PacketStream may stop supporting a client run this way.

## Hard rules

1. Nothing runs on the Orange Pi until the owner says so.
2. Pull request and push CI never contacts the Pi. No test, schedule or agent does.
3. No tracked file, public log, summary, artifact or error message shows the CID, device name or suffix, an IP address of the owner's, a tailnet name or container logs.
4. CI never uses the real CID. CI runs the PacketStream binaries with no network and a made-up CID.

## Smallest version worth shipping

0. Gate G1.
1. The image, its tests and publishing (US1).
2. The daily update job (US5).
3. The deploy script with stub tests and a real lock test (US2, US3).
4. The workflow (US4). Its first run on the Pi waits for the owner.

Slices 1 and 2 can be built beside 023. Slice 3 starts after 023's `scripts/opi/earn-net.sh` and `honeygain.sh` are on `main`, slice 4 after its workflow.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A pinned image, published from here (Priority: P1)

The owner gets a two-platform image that holds the client and CA certificates, with no shell.

**Independent Test**: CI builds and inspects both platforms; after a merge, read the manifest without logging in.

1. **Given** a merged change to the image folder, **When** publishing finishes, **Then** `sudtanj/packetstream` holds one arm64 and amd64 manifest and the run records its digest.

### User Story 2 - Check the Pi without changing it (Priority: P1)

The owner runs `check`, the default, and learns whether `apply` would work and what it would change.

**Independent Test**: A stubbed run that records every command and finds no write.

1. **Given** the `infrastructure-tools` container, **When** `check` runs, **Then** it reports a takeover and changes nothing.

### User Story 3 - Change the Pi and keep the way back (Priority: P1)

The owner runs `apply`. The change stays if CI reaches the Pi again and confirms it. Otherwise the Pi restores what it had.

**Independent Test**: Stubbed runs that fail at each step, and one with no confirmation.

1. **Given** a change waiting for confirmation, **When** 5 minutes pass without one, **Then** the previous container and network return.

### User Story 4 - Deploy from the Actions tab (Priority: P2)

The owner dispatches `opi-packetstream` from `main`. Nothing else starts it.

**Independent Test**: `tests/repo.sh` compares the workflow with its golden copy and rejects altered fixtures.

1. **Given** a dispatch by anyone but the owner, **When** the job is evaluated, **Then** no step that contacts the Pi runs.

### User Story 5 - Updates are published on their own (Priority: P2)

A new PacketStream release is built and published within a day, with nothing written to git.

**Independent Test**: Run the resolver and the daily check against stubbed catalog, version, registry and run-history answers.

1. **Given** a newer client in the catalog, **When** the daily job runs, **Then** it starts the image build.

## Acceptance Criteria

"CI" runs on hosted runners with no tailnet and no real account. "Stub" runs the script with device commands faked. "Live" needs the Pi and waits for the owner. MB is 10^6 bytes.

### Image and publishing

| ID | Criterion | Test |
|---|---|---|
| AC-001 | WHEN a platform is built, THE SYSTEM SHALL take the client binary of the catalog's current release, and fail the build if the catalog's signature does not verify, a downloaded file's size or SHA-256 differs from the catalog's, or the platform has no entry | CI with real tools: unsigned, wrong key, altered byte, size off by one |
| AC-002 | WHEN the image is built, THE SYSTEM SHALL download no bootstrap archive and no installer | CI: no build file names either |
| AC-003 | WHEN a build succeeds, THE SYSTEM SHALL label the image with the client version and SHA-256s, the catalog `sequence` and the base digest, and the binary inside SHALL hash to the labelled value | CI |
| AC-004 | WHEN the image is inspected, THE SYSTEM SHALL hold no shell, package manager or setuid or setgid file, SHALL run as uid 65532 and SHALL set `PS_IS_DOCKER=true` | CI |
| AC-005 | WHEN either platform's compressed image exceeds 25,000,000 bytes, THE SYSTEM SHALL fail the build; exactly that size passes | CI: limit boundary fixture |
| AC-006 | WHEN the image runs in CI with a read-only root, non-executable state area and `/tmp` and no network, THE SYSTEM SHALL start the client whose SHA-256 equals the label, with no exec, permission or read-only error (gate G1); otherwise the build fails and publishes nothing | CI, both platforms |
| AC-007 | WHEN the container is created, THE SYSTEM SHALL mount the state area and `/tmp` with `noexec`, `nosuid` and `nodev` | Stub: the create arguments |
| AC-008 | WHEN the container is created, THE SYSTEM SHALL bound the state area at 16 MiB and `/tmp` at 8 MiB | Stub: the create arguments |
| AC-009 | WHEN a build from `main` succeeds, THE SYSTEM SHALL publish one manifest with exactly `linux/arm64` and `linux/amd64`, tagged `<client version>`, `sha-<12>` and, after both platforms are verified, `current`, record its digest and push no `latest` | CI |
| AC-010 | WHEN one platform fails to build, verify or push, THE SYSTEM SHALL publish no manifest and leave `current` unmoved | CI |

### Script: check, inputs and refusals

| ID | Criterion | Test |
|---|---|---|
| AC-011 | WHEN `check` runs, THE SYSTEM SHALL write no file, change no container, network or firewall rule, and send no `PACKETSTREAM_*` value to the Pi | Stub |
| AC-012 | WHEN `check` runs, THE SYSTEM SHALL report preflight pass or fail, the change `apply` would make (none, take over, install, replace, repair), deployed and target versions, the running container's memory, peak memory (or `unknown`) and CPU, its health, and that credentials were not compared | Stub; live |
| AC-013 | WHEN `PACKETSTREAM_CID` matches `^[1-9A-Za-z][0-9A-Za-z]{0,10}$`, THE SYSTEM SHALL accept it | Stub: 1 and 11 characters, a letter first |
| AC-014 | WHEN `PACKETSTREAM_CID` is missing, empty, 12 characters, starts with `0`, or holds any other character, including `_`, `-`, space or newline, THE SYSTEM SHALL end before connecting to the Pi and name the key only | Stub: each case |
| AC-015 | WHEN `PACKETSTREAM_DEVICE` is 1 to 56 characters of letters, digits, `.`, `_` or `-`, THE SYSTEM SHALL accept it; at 57 characters or with another character, refuse it; when empty, use the Pi's host name | Stub |
| AC-016 | WHEN the Pi is not `aarch64`; a required tool, systemd or a Docker daemon that answers is missing; memory cannot be limited; the lock cannot be enforced; the image cannot be pulled or its version label differs from the resolved one; the Pi reaches the internet through its tailnet interface; the installed lock differs from the script's while Honeygain is active; or an earlier change ended `rollback-failed`, THE SYSTEM SHALL change nothing, exit non-zero and name the condition | Stub: each condition |
| AC-017 | WHEN Docker's data root or `/var/lib` has less than 200 MB free, or available memory is under 192 MiB on a Pi with no PacketStream container, THE SYSTEM SHALL refuse; at exactly those values it SHALL pass | Stub: both boundaries |
| AC-018 | WHEN the Pi holds a `packetstream/psclient` container, a container made by PacketStream's installer, or a container named `packetstream` that is neither this script's nor on `packetstream-net`, THE SYSTEM SHALL change nothing and report which | Stub |

### Script: apply, confirm, rollback and migration

| ID | Criterion | Test |
|---|---|---|
| AC-019 | WHEN `apply` creates a container, THE SYSTEM SHALL name it `packetstream`, set its host name to `<base>-<6 random hex digits>`, use a read-only root, the mounts of AC-007 and AC-008, all capabilities dropped, no new privileges, no published port, 0.25 CPU, 128 MiB of memory without swap, 64 processes, an OOM score that makes it die first, capped logs, and an opt-out label for Watchtower | Stub |
| AC-020 | WHEN the running container already matches the image, CID, base name and limits, and the lock is intact, THE SYSTEM SHALL restart nothing and report no change | Stub |
| AC-021 | WHEN the CID or any setting differs, THE SYSTEM SHALL replace the container and run one PacketStream container at a time | Stub |
| AC-022 | WHEN the new container exits, restarts or is killed for memory within 60 s, THE SYSTEM SHALL restore the previous setup and end red | Stub; CI |
| AC-023 | WHEN no confirmation arrives within 5 minutes of the change, THE SYSTEM SHALL roll back; WHEN one arrives over a new tailnet connection before the deadline, keep the change | Stub with a fake clock at both sides |
| AC-024 | WHEN the SSH session drops, the run is cancelled or the Pi reboots during a change, THE SYSTEM SHALL end in `confirmed` or `rolled-back` with at most one PacketStream container running | Stub |
| AC-025 | WHEN `apply` finds the `infrastructure-tools` container (`packetstream` on `packetstream-net`), THE SYSTEM SHALL keep it, stopped, renamed and with restart off, until the change is confirmed, then remove it with its network, firewall rules and `packetstream-dns-lock` unit | Stub; CI |
| AC-026 | WHEN that takeover is rolled back, THE SYSTEM SHALL restore the old container with its name, network and recorded DNS pair and restart `no`, running under the supervisor, the shared lock and its old rules | Stub; CI |
| AC-027 | WHEN a rollback has no previous deployment, THE SYSTEM SHALL leave no PacketStream container | Stub |
| AC-028 | WHEN a rollback fails, THE SYSTEM SHALL keep the saved data, leave no new PacketStream container running without a lock and report `rollback-failed` | Stub |
| AC-029 | WHEN a second run starts during a change, or another app's or Tailscale's change is unconfirmed, THE SYSTEM SHALL change nothing and exit busy | Stub |
| AC-030 | WHEN a Watchtower container is present, THE SYSTEM SHALL leave it unchanged and report a fixed warning code | Stub |

### Network safety

The network, the lock and FR-021 to FR-023 of spec 023 apply as they stand.

| ID | Criterion | Test |
|---|---|---|
| AC-031 | WHEN PacketStream joins, THE SYSTEM SHALL attach it to `earn-net` only, with DNS `94.140.14.15` and `94.140.15.16`, and pass 023's member check | Stub; CI |
| AC-032 | WHEN the PacketStream container addresses another resolver on 53 or 853, a listed DoH resolver, the Pi, a private, tailnet, link-local or multicast destination, IPv6, or TCP 25, THE SYSTEM SHALL block it; TCP 443 to another public address SHALL pass | CI with real Docker and a probe container named as the app |
| AC-033 | WHEN PacketStream and Honeygain containers are both on `earn-net`, THE SYSTEM SHALL let neither reach the other | CI |
| AC-034 | WHEN `apply` or a rollback for PacketStream runs on a Pi with a running Honeygain deployment, THE SYSTEM SHALL not restart or stop Honeygain, and a later Honeygain `check` SHALL report the lock intact | Stub; CI |
| AC-035 | WHEN the lock cannot load, or the Pi boots or Docker restarts before it loads, THE SYSTEM SHALL keep the PacketStream container from running | CI |

### Workflow, privacy and updates

| ID | Criterion | Test |
|---|---|---|
| AC-036 | WHEN any event other than a dispatch from `main` by the repository owner occurs, or actor or triggering actor differs from the owner, THE SYSTEM SHALL start no step that contacts the Pi | CI fixtures |
| AC-037 | WHEN the workflow or a script differs from its golden copy, adds a trigger, or another file joins the tailnet, THE SYSTEM SHALL fail `tests/repo.sh` | CI fixtures |
| AC-038 | WHEN secrets, device names, addresses or client logs reach the script or a command's output, in success or failure, THE SYSTEM SHALL print none of them | Stub with sentinel values |
| AC-039 | WHEN `check` or `apply` runs, THE SYSTEM SHALL resolve `current`, or the `digest` input when given, to a version and digest of `sudtanj/packetstream` once, before contacting the Pi, and deploy that digest; WHEN it cannot, or the input is not `sha256:` and 64 hex characters, end red | Stub |
| AC-040 | WHEN the catalog's current client version is newer than the published label, a hash for the same version changed, `sequence` rose, the base digest changed or there is no `current`, THE SYSTEM SHALL start the build from `main`; otherwise do nothing. It SHALL never commit, push to git or open a pull request | CI: each trigger and the no-change case |
| AC-041 | WHEN `version.json`, the catalog or its signature is unreachable or unreadable, answers other than 200, or does not verify; a value is off its format; `schema` is not 1; `trust_generation` differs from the published one; `sequence` is lower; the two files name different client versions; arm64 or amd64 is missing; or `current` lacks a readable label, THE SYSTEM SHALL start no build and end red | CI with real tools: each case |
| AC-042 | WHEN the catalog names an older client version than `current` with a higher `sequence`, THE SYSTEM SHALL start no build and end red, so the owner decides on a withdrawn release | CI |
| AC-043 | WHEN `apply` runs in CI against a stand-in image with real Docker, systemd and firewall, THE SYSTEM SHALL pass install, the takeover, confirmation, missed confirmation and a failing container | CI |

### Trust, updates and the shared lock

| ID | Criterion | Test |
|---|---|---|
| AC-046 | WHEN the inputs differ from `current` and the newest completed PacketStream image build failed, THE SYSTEM SHALL end the daily check red, after dispatching the build | Stub: failed, successful and in-progress runs |
| AC-047 | WHEN PacketStream is published, THE SYSTEM SHALL take tags, version and hashes from a resolve the publish job runs itself, and publish only if the binary read from both images (never run) and their entrypoint, user and environment match | CI fixtures |
| AC-048 | WHEN a rollback restores files, THE SYSTEM SHALL NOT restore a saved lock over an installed one that loads | Stub |

### Live

| ID | Criterion | Test |
|---|---|---|
| AC-044 | WHEN the owner first runs `apply`, THE SYSTEM SHALL end `confirmed`, and the owner SHALL see the Pi's address as an active device in the PacketStream dashboard within 30 minutes | Live |
| AC-045 | WHEN the container has run for 24 hours, `check` SHALL report it running with no restart or OOM kill, and memory and peak memory under 96 MiB | Live |

## Requirements *(mandatory)*

### Functional Requirements

**Image** (`docker-images/packetstream/`)

- **FR-001**: The image MUST hold the catalog's current client binary, unaltered, and CA certificates, on a distroless base used by digest. Each build resolves the version and hashes and records them in labels; no hash or version is bumped in git. It MUST NOT be built from `packetstream/psclient`.
- **FR-002**: Every download MUST be checked before use, over HTTPS from `client-dl.packetstream.io` only, and MUST answer 200 with no redirect (AC-001, AC-002). The catalog's signature MUST verify against a key committed here, and every upstream value MUST match a fixed format before use. If the signature cannot be verified, work stops for the owner; TLS alone is not enough.
- **FR-003**: The build job that runs the closed binary MUST hold no secret and give it no network at run time, as 023 does for Honeygain.

**Runtime**

- **FR-004**: No runtime self-update. The state area at `/var/lib/packetstream` is a memory-backed, non-executable mount of 16 MiB that counts against the 128 MiB cap and starts empty with each new container.
- **FR-005**: Limits are those of AC-019. Nothing overrides the image, DNS or limits at run time. The plan MAY tighten the memory cap after measuring, to no less than 1.5 times the observed peak. The CID reaches the container as `CID` in its environment.

**Egress**

- **FR-006**: The lock is not loosened and gets no PacketStream-specific rule. The client gets the public internet only: its API and relay traffic passes, names resolve through AdGuard Family, IPv6 and TCP 25 stay blocked. No proxy variable is set.

**Deploy script and workflow**

- **FR-007**: `scripts/opi/packetstream.sh` MUST follow 023's FR-005 to FR-011: `check` and `apply`, fixed messages, a change that survives the session and reboot, confirmation over a new connection, one change at a time across all Pi scripts, rollback without the new image.
- **FR-008**: It MUST reuse `scripts/opi/earn-net.sh` without copying its lock and reuse the change machinery of `scripts/opi/honeygain.sh` without copying it, add `packetstream` to the known apps, and add `br-pstream` to the bridges the lock covers for takeover rollback. Each edit changes the golden copy in the same pull request, and AC-034 holds.
- **FR-009**: `.github/workflows/opi-packetstream.yml` MUST follow 023's FR-016 to FR-018: dispatch from `main` by the owner only, input `mode` of `check` (default) or `apply`, golden copies, digest-pinned runner, `dilu-ssh`, the `opi-health` concurrency group. It adds one optional input, `digest`, to deploy an earlier image without writing to the registry.
- **FR-010**: Values come from Bitwarden as `PACKETSTREAM_CID` and the optional `PACKETSTREAM_DEVICE`, plus the Pi access keys of spec 022. No new key. Values travel on stdin.

**Updates and governance**

- **FR-011**: A daily job MUST meet AC-040 to AC-042 and AC-046. The signed catalog is the source of versions and hashes; `version.json` is a cross-check. The job runs no upstream code, holds no secret beyond the workflow token and writes nothing to git. A committed `hold` number stops releases above that `sequence` without turning runs red.
- **FR-012**: The constitution (minor version), `tests/repo.sh`, `README.md` and `CLAUDE.md` MUST be amended to allow the fourth tailnet-joined workflow, the PacketStream build job, daily checker and CI apply job, and nothing else.

### Key Entities

- **Catalog**: PacketStream's signed JSON of releases, with `schema`, `sequence`, `trust_generation` and per-platform hashes.
- **Current tag**: the tag only a publish run moves; the Pi deploys its digest.
- **State area**: the bounded, non-executable `/var/lib/packetstream`.
- **Change record**: what ran before, what replaces it, deadline and result (`confirmed`, `rolled-back`, `rollback-failed`).

## Edge Cases

| Case | Expected behaviour |
|---|---|
| PacketStream releases while the pinned client runs | The pinned client keeps running. The daily job publishes the new one. |
| PacketStream refuses an old client | The dashboard shows the device offline until the next `apply`. |
| A wrong but well-formed CID | CI cannot tell. The owner checks the dashboard (AC-044). |
| `client-dl` or the API is down during `apply` | The script does not notice unless the client exits; then the change rolls back (AC-022). Otherwise the dashboard shows it. |
| AdGuard Family blocks a PacketStream domain | The device stays offline on the dashboard. No other resolver is used. |
| Same public address as Honeygain | Accepted. Both run, each under its own caps. |
| Old `sudtanj/packetstream` tags on Docker Hub | Left alone. Only `current` and a given digest are read. |
| A `packetstream/psclient` container | `apply` refuses; the owner removes it with `docker rm`. |
| `earn-net` does not exist because Honeygain was never applied | `apply` creates it and the lock. |

`feiyi-edge-cases`: **Inputs** apply (AC-013 to AC-015, AC-041). **State** applies (AC-020 to AC-028). **Time and concurrency** apply (AC-022, AC-023, AC-029; deadlines use monotonic time). **Resources** apply (AC-005, AC-008, AC-017, AC-019). **Permissions** apply (AC-036, AC-038, Accepted risks). **UI** is the run form's two inputs.

## Success Criteria *(mandatory)*

Memory and CPU figures are targets. Nobody has measured this client on the Pi.

- **SC-001**: Memory of the whole container at most 96 MiB after 24 hours, and never killed for memory in the 30 days after the first `apply`.
- **SC-002**: Idle CPU at most 3% of one core averaged over 10 minutes.
- **SC-003**: The dashboard shows the device active on at least 27 of the 30 days after the first `apply`. This is the measure of whether a directly run client works; below it, revisit NC-1.
- **SC-004**: In the 90 days after the first `apply`, the owner needs console or LAN access zero times because of this feature.
- **SC-005**: A new catalog release that builds is published within 24 hours.
- **SC-006**: A read of the first 5 run logs finds no CID, device, address or tailnet value.

## Accepted risks

- **Terms of service (owner decision).** PacketStream's terms, section 10, say you "may not copy, modify" the software. Publishing `sudtanj/packetstream` publicly republishes its binaries. The account can be suspended and the repository taken down. The owner accepts this.
- **Signing key and registry.** The catalog signature shows the holder of PacketStream's catalog key listed the file. Whoever holds that key, or the Docker Hub token, reaches the Pi at the next `apply`.
- **No review between upstream and the Pi.** What `current` names is what the next `apply` runs.
- **Closed binary, relayed traffic** from the owner's home address. The container and the lock limit what it reaches; they cannot vouch for the traffic.
- **Unsupported setup.** PacketStream supports its installer. A client run without the supervisor may stop working with no notice.
- **CID readable on the Pi** by root through `docker inspect`.
- **In-memory code.** `noexec` does not block `memfd_create` or anonymous executable mappings.
- **A DoH list is incomplete**, as in 023.
- **Root on the Pi** (accepted in spec 022). This workflow is one more reader of `BWS_ACCESS_TOKEN`.

## Out of scope

- Any target but the Orange Pi.
- `psbootstrap`, PacketStream's installer, and taking over a container it made.
- Taking over a `packetstream/psclient` container.
- Runtime self-update, and Watchtower.
- Earnings reports and payouts.
- Compose files, `.env` example, x86 32-bit and ARM 32-bit images.
- Scheduled or automatic deploys, a `latest` tag, image signing.
- Changes to the lock's rules, other apps, and edits to `infrastructure-tools` (owner action 1).

## Assumptions

- The Pi is on the tailnet and accepts password SSH from CI, as spec 022 requires.
- 023's `earn-net.sh` and `honeygain.sh` merge with the names and behaviour in its spec.
- The legacy container on the Pi, if any, is the `infrastructure-tools` one.
- The catalog facts above are as read on 2027-01-01. The plan re-reads them and does not copy hashes from this document.
- Feature number 024 is free on `origin/main`.

## Owner decisions (settled)

1. Use `psbootstrap` only if it needs no runtime code download; if it does, run the catalog's client directly, pinned by hash. Never the Docker Hub `packetstream/psclient` image.
2. Publish public `sudtanj/packetstream`, terms risk accepted.
3. Use `PACKETSTREAM_CID` and optional `PACKETSTREAM_DEVICE` from Bitwarden.
4. Deploy to the Orange Pi on `earn-net`, with confirm and rollback, from a manual owner-only workflow. PR and push CI never touch the Pi.
5. Work in parallel with 023 and reuse its network, lock and update model once merged.
6. No app-to-app traffic.

## Owner actions

1. Before P1 merges, disable the PacketStream publish in `infrastructure-tools` (including any scheduled dispatch and Dependabot entry) and revoke any separate Docker Hub token it holds for `sudtanj/packetstream`. Before the first `apply`, stop running its `init-packetstream.sh` on the Pi.
2. Before P1 merges, confirm Bitwarden holds `PACKETSTREAM_CID` (and `PACKETSTREAM_DEVICE` if wanted), that the CI machine account can read them, and that the Docker Hub token can push `sudtanj/packetstream`.
3. Before P1 merges, add required status checks to the `main` ruleset, which has none today (the list is in plan.md).
4. If a `packetstream/psclient` container is on the Pi, remove it with `docker rm -f`.
5. Have console or LAN access ready for the first `apply`, then say when the Pi may be touched.
6. After the first confirmed `apply`, remove any Watchtower container you no longer need.
7. Run `check` on days 1 and 7, and look at the date of the last daily update run.
