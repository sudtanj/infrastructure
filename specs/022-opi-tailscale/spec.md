# Feature Specification: Minimal Tailscale image for the Orange Pi, and a manual deploy

**Feature Branch**: `opi-tailscale`

**Created**: 2026-12-31

**Status**: Draft, revised after review. The owner's decisions are recorded below; no question is open.

**Input**: Owner decisions: build a minimal, hardened Tailscale image here; publish it as `docker.io/sudtanj/tailscale` for `linux/arm64` and `linux/amd64`; bring the idempotent Orange Pi init script into this repository; run it from a manual workflow over the tailnet; run nothing on the Pi until the owner says so; keep every feature the source script relies on; stay on the latest upstream Tailscale release.

## Who and why

The reader is the repository owner, who runs Tailscale in a container on an Orange Pi Zero 3 that boots from an SD card. The Pi is their exit node, their subnet router and their way into the home network.

Evidence:

- `infrastructure-tools` builds the image by copying upstream's `tailscaled` and `tailscale` (v1.104.1) onto distroless. Both carry features the Pi does not use: Tailscale SSH, Taildrop, Serve, Funnel, web client, log upload and more. Its README reports 30 to 50 MB of memory in use.
- Its init script deploys `:latest`, so a run can change the image without a reviewed change.
- The script counts a takeover as done when the local daemon reports `Running`. That does not show that anyone can still reach the Pi over the tailnet.
- This repository can read the Pi's health (spec 021) and has no way to deploy to it.

**Announcement.** `sudtanj/tailscale` is now built here from Tailscale source with the unused features compiled out: one static binary, no shell, a read-only root filesystem and two capabilities. A daily job proposes each new Tailscale release as a pull request. Start `opi-tailscale` from the Actions tab to check the Orange Pi, and choose `apply` to move it to the pinned image. If the Pi cannot be reached over the tailnet after the change, it puts the old setup back by itself.

This is a hypothesis: a smaller image and a reviewed, self-reverting deploy are worth owning a source build. Success Criteria say how to measure it.

## Smallest version worth shipping

Ship in this order. Each slice has value without the next.

1. The image, its tests and publishing (US1, US2).
2. The script and its stub tests (US3, US4).
3. The workflow. Its first run on the Pi waits for the owner (US5).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A small image that still does the job (Priority: P1)

The owner gets an image that connects to the tailnet, serves DNS, and works as exit node and subnet router, with the other optional features compiled out.

**Independent Test**: In CI, run the built image against a throwaway control server with a second node. No real tailnet or credential takes part.

1. **Given** the image, **When** two test nodes join, **Then** they reach each other, resolve each other's names, and the second reaches a test network through the first as subnet route and as exit node.
2. **Given** the image, **When** a test looks for a shell or package manager, **Then** it finds none.

### User Story 2 - Publish and update without surprises (Priority: P1)

A merged change to the image folder publishes a two-platform image. A new Tailscale release arrives as a pull request.

**Independent Test**: Read the published manifest anonymously and check both platforms and the version tag.

### User Story 3 - Check the Pi without changing it (Priority: P1)

The owner runs the workflow in `check` mode, the default, and learns whether `apply` would work and what it would change.

**Independent Test**: Run the script with stubbed commands and record that no command writes.

### User Story 4 - Change the Pi and keep the way in (Priority: P1)

The owner runs `apply`. The Pi takes over from the host `tailscaled` or replaces the running container. The change stays only if CI reaches the Pi again over the tailnet and confirms it.

**Independent Test**: Stubbed runs that fail at each step, plus a run with no confirmation. Each ends with the previous setup restored.

### User Story 5 - Deploy from the Actions tab (Priority: P2)

The owner dispatches `opi-tailscale` from `main`. No other event starts it.

**Independent Test**: `tests/repo.sh` compares the workflow with its golden copy.

## Requirements *(mandatory)*

### Functional Requirements

**Image** (`docker-images/tailscale/`)

- **FR-001**: The build MUST compile Tailscale from a pinned release, with the module version and its checksums committed. The version and the builder and base image digests MUST live in `docker-images/tailscale/versions.env`, not in the Dockerfile. `go.mod` MUST hold no `replace` or `exclude`.
- **FR-002**: The image MUST hold one static, stripped binary that answers as `tailscaled` and `tailscale`, the CA certificates, and at most one small static entrypoint. It MUST have no shell, libc, package manager or setuid file. It MUST NOT be packed with UPX, which trades memory for disk and needs writable executable pages.
- **FR-003**: The build MUST keep upstream's default feature set and remove an explicit, committed list: the FR-004 features and others the source script cannot touch. It MUST keep every feature the source script, its compose file and entrypoint use, and Tailnet Lock (the parity table in plan.md). A test MUST compare upstream's feature names and the kept or omitted choice with `features.txt`, so that an upstream release that adds a feature fails CI.
- **FR-004**: Tailscale SSH, Taildrop, Taildrive, Serve, Funnel, web client, log upload, auto-update, on-disk netmap and DNS caches, port advertising, debug and capture, and userspace networking MUST be absent.
- **FR-005**: The image MUST keep the current run contract: `--config=<file>`, `--port=<n>`, `TS_TAILSCALED_EXTRA_ARGS`, state in `/var/lib/tailscale`, socket in `/var/run/tailscale`.
- **FR-006**: It MUST run with a read-only root filesystem, a small `/tmp` tmpfs, all capabilities dropped except `NET_ADMIN` and `NET_RAW`, `no-new-privileges` and the TUN device. The owner keeps `NET_RAW` although the smoke checks pass without it: the Pi is behind CGNAT and needs every NAT traversal aid. It runs as root, which those capabilities need under Docker.

**Publishing and updates**

- **FR-007**: The shared image workflow MUST build and publish `linux/arm64` and `linux/amd64` under one manifest for this image. Other images MUST keep their current platforms and behaviour. The rules of spec 006 on secrets and on which job runs repository code stay. arm64 MUST be cross-compiled on the existing runner without QEMU. Spec 006 put multi-arch out of scope; this feature changes that for this image.
- **FR-008**: Published tags MUST be `sha-<12>` and the Tailscale version, each a two-platform manifest joined from image digests, plus the per-platform `sha-<12>-amd64` and `sha-<12>-arm64`. The version tag MUST never point at one platform. The manifest MUST have exactly two children. `publish` MUST record the manifest digest as a run artifact. This repository MUST NOT push `latest`.
- **FR-009**: A daily workflow MUST read the latest stable Tailscale release, verify the module against the Go checksum database, and open a pull request that changes only `versions.env`, `go.mod`, `go.sum` and `tags`. It MUST NOT merge, call a merge API, run upstream code or hold a secret, and `ci.yml`'s `scope` job MUST hold its branches to their files. It MUST open a second pull request that moves the Pi's pin to a digest recorded by a publish run on `main` and confirmed by the registry, never read from the version tag. No update reaches the Pi without a merged pull request and an owner-started run.

**Init script** (`scripts/opi/`)

- **FR-010**: The script MUST be adapted from `opi-init-tailscale-docker.sh`, keep its idempotence, host takeover, identity recovery, IP forwarding, firewall rules, route approval, tags and IP pin, and drop behaviour that only an interactive run needs. It MUST deploy the image by the line in `scripts/opi/tailscale.image`, `docker.io/sudtanj/tailscale:<version>@sha256:<digest>`, and confirm the version by running the pulled image with `--version` and no network. It MUST keep the exit node and port inputs and the host `tailscale` wrapper. It MUST hold no address, name or other real identifier, examples included.
- **FR-011**: It MUST have a `check` mode that writes nothing and an `apply` mode. `check` reports: preflight pass or fail, which change `apply` would make (none, take over host, replace container, change IP), and the deployed and target versions.
- **FR-012**: `apply` MUST refuse before any change when: the Pi is not `aarch64`; a required tool, systemd or the TUN device is missing; Docker is unavailable or reports no memory limit support; free disk is under 200 MB on Docker's data root or `/var/lib`; the image cannot be pulled or reports another version; the target is older than the running one, unless it is exactly the digest confirmed before the current one; a required value is malformed; `sshd -T -C` for the SSH user and client address does not allow password login; `tailscale lock status` errors, or the lock is on and no saved identity exists; an earlier change ended `rollback-failed`; or the extra arguments hold anything but `--port` and `--verbose`.
- **FR-013**: Every printed line MUST come from a fixed set of messages with values that match fixed patterns. It MUST NOT print hostnames, tailnet names, addresses, routes, tags, user names, keys, API response bodies or container logs.

**Keeping the way in**

- **FR-014**: The change MUST run in a systemd unit that does not depend on the SSH session. Before the first change it MUST save the node state, the settings and a record of what ran (host service or container and image), and arm a rollback that fires unless confirmed within 5 minutes. The image is pulled and checked before the timer is armed. The change unit has less than 300 seconds, and rollback stops it before taking the lock. The rollback MUST survive the loss of the CI runner and a reboot of the Pi.
- **FR-015**: Confirmation MUST arrive over a new SSH connection through the tailnet after the change. `Running` in the local daemon is not enough. Until confirmation the script MUST keep the previous container, image and host state file. Before asking for confirmation the script MUST check the tunnel device, firewall chains, forwarding settings and advertised routes. `confirm` names the change ID and records `confirmed` durably before it disarms the timer.
- **FR-016**: Rollback MUST restore the previous container or host service, its state and, when this run changed them, its tags, approved routes and tailnet IP. It MUST NOT depend on the new image working.
- **FR-017**: Tags and routes, then the IP, MUST each change in their own step with their own confirmation, after the image change is confirmed. An untagged node MUST NOT be tagged, and the script MUST report it. CI MUST contact the requested address only after the IP step ran and only when the API shows the same device holding it.
- **FR-018**: A second run while a change is unconfirmed MUST follow it and MUST NOT start another. It reports that change's ID and ends red without confirming it.
- **FR-019**: When a rollback fails, the script MUST leave the saved state in place and the README MUST give the console or LAN steps to restore it.

**Workflow** (`.github/workflows/opi-tailscale.yml`)

- **FR-020**: It MUST trigger on `workflow_dispatch` only and offer one input `mode` with `check` (default) and `apply`, read through a step variable and a fixed allowlist. The job `if:` and its first step MUST require `main`, a dispatch, and both `github.actor` and `github.triggering_actor` equal to the repository owner. `tests/repo.sh` MUST assert each.
- **FR-021**: It MUST follow `opi-health.yml`: digest-pinned `dilu-runner`, `DILU_TAILNET=1`, login through `dilu-ssh`, the same input validation, golden copies of workflow and script, and the cleanup step. It MUST share the `opi-health` concurrency group so a health check cannot run in parallel.
- **FR-022**: Values MUST come from Bitwarden through `BWS_ACCESS_TOKEN` under these keys: `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD`, and the optional `OPI_TS_IP`, `OPI_TS_ROUTES`, `OPI_TS_HOSTNAME`, `OPI_TS_TAILSCALED_EXTRA_ARGS`, `OPI_TS_EXIT_NODE`, `OPI_TS_PORT`, `OPI_SSH_PORT`, `OPI_SSH_HOST_KEY`. The step sets `DILU_TAILNET_PASS_KEY=1`, a new opt-in in `dilu-env`; this needs a new `dilu-runner` digest. The workflow MUST keep the OAuth secret unexported, send it to the Pi only for changing steps and never for `check`, send every value on stdin, and check the `sudo` password on its own first. The Pi MUST delete the secret in every terminal state and on boot.
- **FR-023**: The constitution and `tests/repo.sh` MUST be amended, with a minor version bump each time, to allow this second joined workflow and two container-less jobs (the daily update check and the CI `apply` test), and no other. README and CLAUDE.md change with them.
- **FR-024**: Pull request and push CI MUST only check: lint, unit tests, image build and smoke test, and stubbed script runs. It MUST NOT contact the Pi, and no schedule, test or agent may. Only a run the owner starts by hand on `main` may, and that run may use `sudo` through `apply`. Nobody dispatches the Pi workflow until the owner says so.
- **FR-025**: The image MUST keep every subcommand, flag, variable, path and runtime behaviour the source script relies on. The smoke test MUST exercise each against the built binary.
- **FR-026**: Before any SSH, the workflow MUST find the Pi through the Tailscale API: exactly one device matching the hostname and at least one of the tags, else all of the tags, authorized and unexpired. It connects only to that device's current Tailscale address and pins `OPI_SSH_HOST_KEY` when set.
- **FR-027**: CI MUST run the real script's `apply` with systemd and Docker against a throwaway control server: takeover from a packaged `tailscaled`, confirmation, a missed confirmation and a failing new container. It MUST verify the units and execute the generated script. It never touches the Pi.

### Key Entities

- **Image**: two-platform manifest, identified by digest.
- **Change record**: what ran before, what replaces it, the saved state, the confirmation deadline and the result (`confirmed`, `rolled-back`, `rollback-failed`).

## Acceptance Criteria

"CI" runs on hosted runners with no real tailnet. "Stub" runs the script with every device command faked. "Live" needs the Pi and waits for the owner. Size is in MB (10^6 bytes), memory in MiB.

| ID | Criterion | Test |
|---|---|---|
| AC-001 | WHEN either platform is built, THE SYSTEM SHALL produce a binary of at most 17 MB and an image of at most 22 MB unpacked and 9 MB compressed, and SHALL fail the build one byte over | CI |
| AC-002 | WHEN the image runs logged out for 60 s on amd64, THE SYSTEM SHALL use at most 30 MiB resident memory | CI |
| AC-003 | WHEN the Pi has been connected and idle for 10 minutes, THE SYSTEM SHALL use at most 40 MiB, and less than the image it replaced | Live |
| AC-004 | WHEN either platform is built, THE SYSTEM SHALL check the binary's architecture, version, static linking and exact feature tags; on amd64 it SHALL also run both command names. arm64 is not executed in CI; the Pi runs the image with `--version` and no network before any change. WHEN a check fails, THE SYSTEM SHALL publish nothing for this image | CI |
| AC-005 | WHEN the amd64 image runs with the FR-006 restrictions against the test control server, THE SYSTEM SHALL pass the connectivity, subnet route and exit node checks of US1, and the second node SHALL resolve the image node's name and a test name through the exit node | CI |
| AC-006 | WHEN the image is inspected, THE SYSTEM SHALL contain no shell, package manager, setuid file or FR-004 feature | CI |
| AC-007 | WHEN a change to this folder merges, THE SYSTEM SHALL publish both platforms under the FR-008 tags, readable without login. WHEN one platform fails, THE SYSTEM SHALL publish no manifest | CI |
| AC-008 | WHEN `check` runs, THE SYSTEM SHALL write no file, restart no service or container and call no API that changes the tailnet | Stub |
| AC-009 | WHEN any FR-012 condition holds, THE SYSTEM SHALL exit non-zero before any change and name the condition | Stub: each condition, disk at 199 and 200 MB, older and equal version |
| AC-010 | WHEN `apply` runs on a Pi that already matches, THE SYSTEM SHALL report no change, restart nothing and create no key | Stub; live |
| AC-011 | WHEN the new daemon does not become ready, THE SYSTEM SHALL restore the previous setup and end red | Stub: host takeover and container replace |
| AC-012 | WHEN no confirmation arrives within 5 minutes, THE SYSTEM SHALL roll back, even if the daemon reports `Running`; WHEN it arrives before the deadline, THE SYSTEM SHALL keep the change | Stub with a fake clock at both sides of the deadline |
| AC-013 | WHEN the SSH session drops, the run is cancelled or the Pi reboots during a change, THE SYSTEM SHALL end in `confirmed` or `rolled-back` with one `tailscaled` running | Stub; live once by cancelling |
| AC-014 | WHEN the IP change is refused or the address is taken by another machine, THE SYSTEM SHALL keep the current IP, leave that machine alone and report it without naming it | Stub |
| AC-015 | WHEN two runs overlap, THE SYSTEM SHALL perform one change | Stub |
| AC-016 | WHEN a secret or identifier reaches the script or a command's output, THE SYSTEM SHALL print none of it | Stub with sentinel values |
| AC-017 | WHEN the workflow differs from its golden copy, names another trigger or is joined by a third workflow, THE SYSTEM SHALL fail `tests/repo.sh` | CI fixtures |
| AC-018 | WHEN a required Bitwarden key is missing or malformed, THE SYSTEM SHALL end red before connecting and name the key; WHEN an optional one is empty, THE SYSTEM SHALL use its default | Stub |
| AC-019 | WHEN the owner first runs `apply`, THE SYSTEM SHALL keep the same node identity and address (unless `OPI_TS_IP` asks for another), with exit node and routes approved | Live |
| AC-020 | WHEN the image is built, THE SYSTEM SHALL run each subcommand, flag and daemon mode of the parity table against it, and SHALL publish nothing when one fails | CI |
| AC-021 | WHEN a newer stable release, Go patch or base digest exists, THE SYSTEM SHALL open or update one pull request; WHEN the published image differs from the Pi's pin, another. WHEN verification of a step fails, THE SYSTEM SHALL push nothing for that step and end red; the other step still runs | Stub |
| AC-022 | WHEN a joined step sets `DILU_TAILNET_PASS_KEY=1`, `dilu-env` SHALL pass the OAuth secret to the command, masked; without the flag it SHALL withhold it | dilu CI |
| AC-023 | WHEN any event other than a dispatch on `main` occurs, THE SYSTEM SHALL start no step that contacts the Pi | CI fixtures |
| AC-024 | WHEN the IP change succeeds, THE SYSTEM SHALL keep it only after its own confirmation, and SHALL restore the old address without one | Stub |
| AC-025 | WHEN a tag, route or IP step is not confirmed, THE SYSTEM SHALL restore the old tags, routes and address | Stub |
| AC-026 | WHEN `sshd -T -C` for the SSH user and client address refuses passwords, THE SYSTEM SHALL change nothing | Stub |
| AC-027 | WHEN a second run starts during a change, THE SYSTEM SHALL report the change ID, exit busy and confirm nothing | Stub |
| AC-028 | WHEN the host install has Serve or Tailscale SSH settings, THE SYSTEM SHALL warn and configure the new daemon with SSH off | Stub |
| AC-029 | WHEN a host container or the Docker daemon uses `100.100.100.100` for DNS, THE SYSTEM SHALL warn | Stub |
| AC-030 | WHEN the actor or triggering actor is not the owner, THE SYSTEM SHALL run no step that contacts the Pi | CI fixtures |
| AC-031 | WHEN CI runs, THE SYSTEM SHALL pass the FR-027 scenarios | CI |
| AC-032 | WHEN the recorded digest and the registry disagree, THE SYSTEM SHALL propose no pin | Stub |
| AC-033 | WHEN the target is the digest confirmed before the current one, THE SYSTEM SHALL accept the older version; any other older one it SHALL refuse | Stub |
| AC-034 | WHEN the API shows no matching device, several, an unauthorized or an expired one, THE SYSTEM SHALL end before any SSH | Stub |

## Edge Cases

| Case | Expected behaviour |
|---|---|
| Pi offline | Red at login. Nothing changes. |
| SD card full or a write fails mid-change | The step fails and rollback runs. The preflight keeps room for the saved state. |
| Power loss mid-change | On boot the unconfirmed change rolls back (FR-014). |
| Tailscale API down or scope missing | The run cannot find the Pi and ends red before SSH. A failure in a later step warns, and the confirmed container stays. |
| Tags or policy change cuts CI off | No confirmation arrives, so the script restores what it changed, tags included. |
| Tailnet Lock is on | A saved identity is kept. Without one, `apply` refuses before any change. |
| Node removed from the admin console | The script recovers the saved identity, else logs in as a new node with a one-off key, as today. |
| `infrastructure-tools` deploys at the same time | The two can undo each other. Owner action 2 removes it. |
| Host has Serve or Tailscale SSH settings in its state | `check` reports that they will stop working. |

`feiyi-edge-cases` answers: **Inputs** apply (FR-012, FR-013, AC-018). **State** applies (idempotence, partial failure, reboot: FR-014 to FR-019). **Time and concurrency** apply (5 minute deadline, job timeout, AC-012, AC-015; a clock jump on a Pi without a battery clock must not move the deadline, so use monotonic time). **Resources** apply (AC-001 to AC-003, full disk; container logs stay capped and saved state keeps one copy). **Permissions** apply (FR-022, Risks). **UI**: the run form's one input.

## Success Criteria *(mandatory)*

- **SC-001**: Image at or under the AC-001 limits, and smaller than the image it replaces.
- **SC-002**: Idle memory on the Pi at least 20% below the current image, both measured the same way before and after the first `apply`. If it is not, the owner reconsiders building from source.
- **SC-003**: In the 90 days after the first `apply`, zero cases where the owner needs console or LAN access to get the Pi back.
- **SC-004**: Each Tailscale security release reaches a published image within 7 days. Automated delay is at most about 49 hours; the rest is the owner's two merges. It reaches the Pi at the owner's next `apply`.
- **SC-005**: A read of the logs of the first 5 runs finds no address, name, account or key.

## Non-goals

- Tailscale features beyond FR-003, FR-004 and FR-025.
- Accepting routes or tailnet DNS on the Pi. Both stay off, as today.
- Other devices, other architectures, a `latest` tag, image signing.
- Scheduled or automatic deploys to the Pi, Compose files, a shell inside the image.
- Changes to `infrastructure-tools` or to the GCP VM's Tailscale.

## Risks

- **Root on the Pi (accepted by the owner).** Anyone who can push a branch can add a workflow that reads `BWS_ACCESS_TOKEN`, and so gain `sudo` on a home device and an OAuth client that can edit devices and routes. The `main` and actor guards stop mistakes and bot tokens, not that person. The README documents it.
- **No pinned host key.** The owner uses the existing keys only, so the password goes to the address the control plane reports for the one matching device.
- **Minimal builds break in quiet ways.** Upstream tests builds with features removed less than its default build, and one reported bug leaves `tailscale up` doing nothing when the notification bus is omitted (tailscale issue 20709). AC-005 and AC-020 guard this.
- **The test control server is not Tailscale's.** AC-005 can pass while the real control plane behaves differently. AC-019 is the check.
- **CI does not execute arm64.** It is cross-compiled and inspected; it first runs on the Pi, before any change.
- **Testing the script.** `dilu-runner` has no coreutils. The script routes every device command through `io_*` functions that tests replace.
- **Legacy iptables.** The image writes nftables rules only. The script's host rules remain necessary for exit node traffic.
- **Upstream rebuild cost.** Two uncached source builds add CI time to changes in this image folder.
- **MagicDNS on the Pi.** Without netstack, `100.100.100.100` does not answer on the Pi itself. The Pi never points there (`acceptDNS` is off).

## Assumptions

- "DNS" means MagicDNS and the DNS service an exit node offers its clients.
- "Same keys" means the existing Bitwarden keys; `OPI_TAILSCALE_IP` stays for `opi-health` and this workflow does not read it.
- The `OPI_SSH_USER` account can use `sudo` with its password.
- The throwaway control server is a test-only dependency, pinned by digest.
- Feature number 022 is free on `origin/main`. Check before committing.
- The size and memory limits are targets drawn from third-party figures: a stock 1.104 daemon near 28 MB and a router-capable combined build near 16 MB on arm64 (v1.106.3). The plan measures first and may tighten them. Loosening one needs the owner.

## Owner decisions (2026-12-31)

1. **OAuth secret**: change dilu so `dilu-env` passes it to the command, opt-in. No second Bitwarden key.
2. **Pi access**: pull request and push CI only check. Only a run the owner starts on `main` may touch the Pi, and it may use `sudo`.
3. **No dispatch** of the Pi workflow until the owner says so.
4. **Parity**: the image supports everything the source script relies on.
5. **Updates**: the image follows the latest upstream release automatically, by pull request.
6. **Pi updates**: only through the manual `apply` run on `main`.
7. **Shared token reach**: accepted and documented. No environment-scoped token.

## Owner actions

1. Enable "Allow GitHub Actions to create and approve pull requests".
2. Add `test`, `build` and `scope` as required checks in the `main` ruleset.
3. Stop `infrastructure-tools` publishing and deploying `sudtanj/tailscale`, before the daily job starts.
4. Give the CI OAuth client `auth_keys`, `devices:core` and `devices:routes`, owning `tag:ci` and the Pi's tags.
5. Allow `tag:ci` to reach port 22 on the Pi in the tailnet policy.
6. Have console or LAN access ready for the first `apply`, then say when the Pi may be touched.
