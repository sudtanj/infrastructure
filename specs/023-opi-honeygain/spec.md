# Feature Specification: Honeygain on the Orange Pi, built here and deployed by hand

**Feature Branch**: `opi-honeygain-plan`

**Created**: 2027-01-01

**Status**: Draft. The owner's decisions are recorded below. One of them, public redistribution, has new evidence the owner should read (Risks).

**Input**: Owner goal: copy the custom Honeygain image from `infrastructure-tools` into this repository and shrink its resources and attack surface; port the idempotent deploy script to the Orange Pi Zero 3 with the AdGuard DNS safety; add a manual, owner-only workflow that deploys it; publish upstream updates daily. Follow the safety model of spec 022.

## Clarifications

### Session 2027-01-01

The author settled these against the owner's decisions without asking the owner.

- Q: What must be true for a change to stay on the Pi? → A: The new container stays up for the settle window, the network lock is in place, and CI confirms over a new tailnet connection before the deadline. A Honeygain login is not part of the test, because the client offers no check we can rely on.
- Q: How far does the DoH block go? → A: HTTPS over TCP and UDP to a committed list of known public DoH resolvers, AdGuard Family excepted. A resolver outside the list is a residual risk.
- Q: May the Honeygain container reach the Pi, the home network or the tailnet? → A: No. It relays strangers' traffic, so it gets the public internet only.
- Owner decision (supersedes the update pull requests of the first draft): there are no bump pull requests for Honeygain or Tailscale. Actions may not create pull requests and `main` takes changes only through one. A daily job builds and publishes a new image when upstream has a newer version, re-pushes a version or changes a base image digest; the Pi workflows deploy the newest published image by digest and print its version and digest.
- Q: What happens to the container that `infrastructure-tools` already deployed? → A: The first `apply` moves it to the shared network. If the change is not confirmed, it goes back to its old network, under the shared lock and the supervisor.
- Owner decision: every bandwidth-sharing app (bitping, earnapp, earnfm, packetstream, pawns, repocket, traffmonetizer, wipter, proxyrack, grass and Honeygain) runs on one shared, isolated Docker network, and apps on it do not reach each other. This feature ships Honeygain only; each other app joins through its own follow-up spec.
- Q: What are the network and its bridge called? → A: `earn-net` and `br-earn`, named for the group, with room for at least 12 containers.
- Q: Who owns the lock? → A: The network. It is installed with the first app and removed only when no app container remains.
- Q: What happens when something unexpected joins the network? → A: Honeygain stops and reports it. The script does not touch a container it did not create.
- Q: How are apps kept from each other? → A: Docker inter-container communication is off, and the lock drops the same traffic on its own, so either one failing leaves the other.

## Who and why

The reader is the repository owner, who sells spare home bandwidth through Honeygain from an Orange Pi Zero 3 that boots from an SD card. The same Pi is the owner's way into the home network. Honeygain rejects datacenter addresses, so the Pi is the one deploy target.

Evidence, from `infrastructure-tools` (`builder-tools/honeygain/`, `bash-scripts/init-honeygain.sh`) and Docker Hub:

- The deploy script pulls `sudtanj/honeygain:latest`, and `latest` moved weekly (tags v0.1.0 to v0.1.13). A run can change the image with no reviewed change.
- It removes the old container before it starts the new one. A failed start leaves the Pi with no Honeygain and no way back.
- Its DNS lock drops ports 53 and 853 to other resolvers. It leaves DoH on port 443 open.
- Its rules cover forwarded traffic only. The container can reach services on the Pi itself and on the home network.
- A unit ordered after Docker applies the rules at boot, so a container that Docker restarts can run before they exist.
- It prints masked container logs into a public Actions log.
- The published image is about 18.4 MB compressed on amd64 and 18.2 MB on arm64. The official image is about 38.7 MB and 38.5 MB.

**Announcement.** `sudtanj/honeygain` is now built here: the official client on a distroless base, pinned by digest, for arm64 and amd64. Start `opi-honeygain` from the Actions tab to check the Orange Pi, and choose `apply` to deploy. The container resolves names through AdGuard Family Protection and reaches nothing at home. If the Pi does not answer over the tailnet after a change, it puts the old container back on its own. A daily job publishes each new Honeygain release; the Pi gets it at your next `apply`, with no review in between.

**Owner note.** Honeygain is the first app on `earn-net`, a network meant for all of your bandwidth-sharing apps. Each later app must join that network and get nothing more: no second network, no published port, no added capability, no other resolver. An app that cannot run that way needs a spec that changes the lock, so read its requirements before you ask for it.

This is a hypothesis: a reviewed, self-reverting deploy and a tighter container are worth owning a second image. Success Criteria say how to measure it.

## Hard rules

1. Nothing runs on the Orange Pi until the owner says so. Nobody dispatches the workflow before that.
2. Pull request and push CI never contacts the Pi. No test, schedule or agent does.
3. No tracked file, public log, summary, artifact or error message shows the Honeygain email, password, device name or suffix, device ID, an IP address of the owner's or a tailnet name.
4. CI never uses the real Honeygain account.

## Smallest version worth shipping

Each slice has value without the next.

1. The image, its tests and publishing (US1).
2. The deploy script with stub tests and a real lock test in CI (US2, US3).
3. The workflow (US4). Its first run on the Pi waits for the owner.
4. The daily update job (US5).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A smaller image, published from here (Priority: P1)

The owner gets a two-platform image that holds the client, the libraries it needs and nothing to run a shell with.

**Independent Test**: CI builds both platforms and inspects them; after a merge, read the manifest without logging in.

1. **Given** a merged change to the image folder, **When** publishing finishes, **Then** `sudtanj/honeygain` holds one manifest with arm64 and amd64, and the run records its digest.

### User Story 2 - Check the Pi without changing it (Priority: P1)

The owner runs `check`, the default, and learns whether `apply` would work, what it would change, and how much memory and CPU the running container uses.

**Independent Test**: A stubbed run that records every command and finds no write.

1. **Given** the container deployed by `infrastructure-tools`, **When** `check` runs, **Then** it reports a takeover and the current resource use, and changes nothing.

### User Story 3 - Change the Pi and keep the way back (Priority: P1)

The owner runs `apply`. The change stays if CI reaches the Pi again and confirms it. Otherwise the Pi restores what it had.

**Independent Test**: Stubbed runs that fail at each step, and one with no confirmation. Each ends with the previous setup.

1. **Given** a change waiting for confirmation, **When** 5 minutes pass without one, **Then** the previous container and network lock return.

### User Story 4 - Deploy from the Actions tab (Priority: P2)

The owner dispatches `opi-honeygain` from `main`. No other person or event starts it.

**Independent Test**: `tests/repo.sh` compares the workflow with its golden copy and rejects altered fixtures.

1. **Given** a dispatch by anyone but the owner, **When** the job is evaluated, **Then** no step that contacts the Pi runs.

### User Story 5 - Updates are published on their own (Priority: P2)

A new Honeygain release is built and published the same day. The owner's next `apply` deploys it, and the run log records which version and digest the Pi got.

**Independent Test**: Run the daily check and the workflow's resolve step against stubbed registry answers.

1. **Given** a newer upstream version, **When** the daily job runs, **Then** it starts the image build and changes nothing in git.

## Acceptance Criteria

"CI" runs on hosted runners with no tailnet and no real account. "Stub" runs the script with device commands faked. "Live" needs the Pi and waits for the owner. MB is 10^6 bytes.

### Image and publishing

| ID | Criterion | Test |
|---|---|---|
| AC-001 | WHEN either platform is built, THE SYSTEM SHALL fail the build if the compressed image exceeds 18,500,000 bytes (exactly that size passes; one byte more fails) | CI |
| AC-002 | WHEN the image is inspected, THE SYSTEM SHALL hold no shell, package manager or setuid or setgid file, and SHALL run as a non-root user | CI |
| AC-003 | WHEN either platform is built, THE SYSTEM SHALL prove that the client starts and every shared library it needs resolves; WHEN one is missing, the build SHALL fail and publish nothing | CI |
| AC-004 | WHEN CI starts the client, THE SYSTEM SHALL give it no network and no credential, using information flags only | CI |
| AC-005 | WHEN a build from `main` succeeds, THE SYSTEM SHALL resolve the upstream version and digests at build time, publish one manifest with exactly `linux/arm64` and `linux/amd64`, tagged `<version>`, `sha-<12>` and, after both platforms are verified, `current`, record its digest, and push no `latest` | CI |
| AC-006 | WHEN one platform fails to build or push, THE SYSTEM SHALL publish no manifest and record no digest | CI |

### Script: check and refusals

| ID | Criterion | Test |
|---|---|---|
| AC-007 | WHEN `check` runs, THE SYSTEM SHALL write no file, change no container, network or firewall rule, and send no Honeygain value to the Pi | Stub |
| AC-008 | WHEN `check` runs, THE SYSTEM SHALL report preflight pass or fail, the change `apply` would make (none, take over, install, replace, repair lock; judged without credentials, and the report says so), the deployed and target versions, and the running container's memory and CPU as numbers | Stub; live |
| AC-009 | WHEN the Pi is not `aarch64`; a required tool, systemd or Docker is missing; Docker cannot limit memory; the firewall cannot enforce FR-012 to FR-015; the image cannot be pulled or its version label differs from the version the workflow resolved; the Pi reaches the public internet through its tailnet interface; or an earlier change ended `rollback-failed`, THE SYSTEM SHALL change nothing, exit non-zero and name the condition | Stub: each condition |
| AC-010 | WHEN Docker's data root or `/var/lib` has less than 200 MB free, THE SYSTEM SHALL refuse; WHEN it has 200 MB, it SHALL pass | Stub: 199 and 200 |
| AC-011 | WHEN `HONEYGAIN_EMAIL` or `HONEYGAIN_PASSWORD` is missing or holds a newline, THE SYSTEM SHALL end before connecting to the Pi and name the key only | Stub |
| AC-012 | WHEN `HONEYGAIN_DEVICE` is 1 to 56 characters of letters, digits, `.`, `_` or `-`, THE SYSTEM SHALL accept it; WHEN it is 57 characters or holds another character, refuse it; WHEN it is empty, use the Pi's host name | Stub |

### Script: apply, confirm and rollback

| ID | Criterion | Test |
|---|---|---|
| AC-013 | WHEN `apply` creates a container, THE SYSTEM SHALL name the device `<base>-<6 random hex digits>` and use it as the host name | Stub |
| AC-014 | WHEN the running container already matches the image, credentials, base name and limits, and the lock is intact, THE SYSTEM SHALL restart nothing, keep the device name and report no change | Stub; live |
| AC-015 | WHEN the password or any other setting differs, or the lock or a unit needs repair, THE SYSTEM SHALL replace the container, keep the state volume and run one Honeygain container at a time | Stub |
| AC-016 | WHEN the new container exits, restarts or is killed for memory within the settle window of at least 20 s, THE SYSTEM SHALL restore the previous setup and end red | Stub: install, takeover, replace |
| AC-017 | WHEN no confirmation arrives within 5 minutes of the change, THE SYSTEM SHALL roll back; WHEN one arrives over a new tailnet connection before the deadline, keep the change | Stub with a fake clock at both sides |
| AC-018 | WHEN the SSH session drops, the run is cancelled or the Pi reboots during a change, THE SYSTEM SHALL end in `confirmed` or `rolled-back` with at most one Honeygain container running | Stub |
| AC-019 | WHEN a rollback restores a previous deployment, THE SYSTEM SHALL bring back that container on the network it ran on, under the shared lock and the supervisor, with the state volume left as it is; WHEN that deployment came from `infrastructure-tools`, that is its old network, its own lock rules stay too and only its recorded DNS pair is accepted; WHEN there was none, leave no Honeygain container | Stub |
| AC-020 | WHEN a rollback fails, THE SYSTEM SHALL keep the saved data, leave no Honeygain container running without a lock, and report `rollback-failed` | Stub |
| AC-021 | WHEN a second run starts during a change, or a Tailscale change from spec 022 is unconfirmed, THE SYSTEM SHALL change nothing and exit busy | Stub |

### Network safety

| ID | Criterion | Test |
|---|---|---|
| AC-022 | WHEN the Honeygain container sends DNS over UDP or TCP 53 or 853 to any server but 94.140.14.15 and 94.140.15.16, including an address of the Pi, THE SYSTEM SHALL block it; queries to those two SHALL pass | CI with real Docker and a probe container |
| AC-023 | WHEN the container sends anything, on any protocol or port, to a resolver on the committed DoH list, THE SYSTEM SHALL block it; HTTPS to an address outside the list SHALL pass | CI, as AC-022 |
| AC-024 | WHEN the container addresses the Pi itself, a private, shared-range (tailnet), link-local or multicast destination, including after an address rewrite on the Pi, sends any IPv6 packet, or opens TCP 25, THE SYSTEM SHALL block it | CI, as AC-022 |
| AC-025 | WHEN the lock is applied, THE SYSTEM SHALL leave the traffic of the host, other containers, tailnet clients and the exit node as before | CI, as AC-022 |
| AC-026 | WHEN the Pi boots or Docker restarts, THE SYSTEM SHALL have the lock in place before the Honeygain container can send a packet; WHEN the lock cannot be applied, the container SHALL not run | CI: restart Docker, then fail the lock |
| AC-027 | WHEN AdGuard does not answer, THE SYSTEM SHALL give the container no other resolver | CI, as AC-022 |
| AC-039 | WHEN two containers are on the shared network, THE SYSTEM SHALL let neither reach the other, with Docker's setting alone and with the lock rule alone | CI with two containers |
| AC-040 | WHEN a container on the shared network is not a known app container, or has another resolver pair, a second network, a published port, an added capability or privileges, THE SYSTEM SHALL stop Honeygain, start it no more while that holds, and report it | Stub |
| AC-041 | WHEN a rollback leaves an app container, THE SYSTEM SHALL keep the lock; it SHALL remove the shared network and the lock only when no app container remains | Stub |
| AC-042 | WHEN `apply` takes over the old deployment and is confirmed, THE SYSTEM SHALL leave Honeygain on the shared network only and remove the old network and its old lock | Stub; CI |

### Workflow, privacy and updates

| ID | Criterion | Test |
|---|---|---|
| AC-028 | WHEN any event other than a dispatch from `main` by the repository owner occurs, or actor or triggering actor differs from the owner, THE SYSTEM SHALL start no step that contacts the Pi | CI fixtures |
| AC-029 | WHEN the workflow or the script differs from its golden copy, names another trigger, or another file joins the tailnet, THE SYSTEM SHALL fail `tests/repo.sh` | CI fixtures |
| AC-030 | WHEN the device lookup returns no matching device, several, an unauthorized one or an expired one, THE SYSTEM SHALL end before any SSH | Stub |
| AC-031 | WHEN secrets, device names, device IDs, addresses or container logs reach the script or a command's output, in success or failure, THE SYSTEM SHALL print none of them | Stub with sentinel values |
| AC-032 | WHEN a change reaches any terminal state, and on boot, THE SYSTEM SHALL delete every copy of the password it wrote outside Docker's own record of a kept container | Stub |
| AC-033 | WHEN upstream has a newer `x.y.z` version than `current`, re-pushes that version, a base image digest changes or there is no `current`, THE SYSTEM SHALL start the image build from `main`; otherwise do nothing. It SHALL never commit, push to git or open a pull request | Stub |
| AC-034 | WHEN `check` or `apply` runs, THE SYSTEM SHALL resolve `current` to a version and digest once, before contacting the Pi, deploy that digest and print only that version and digest; WHEN it cannot resolve them, end red | Stub |
| AC-035 | WHEN upstream is unreachable, returns an unreadable version, or lacks arm64 or amd64 in the index of any input image, THE SYSTEM SHALL push nothing; an unreachable or unreadable answer SHALL end the run red. An older upstream version SHALL never replace a newer one: Honeygain builds nothing, and Tailscale keeps the `current` version and may rebuild it for a new base | Stub |
| AC-036 | WHEN `apply` runs in CI against a stand-in image with real Docker, systemd and firewall, THE SYSTEM SHALL pass install, takeover of the old script's deployment, confirmation, missed confirmation and failing container | CI |

### Live

| ID | Criterion | Test |
|---|---|---|
| AC-037 | WHEN the owner first runs `apply`, THE SYSTEM SHALL end `confirmed`, and the owner SHALL see one new active device in the Honeygain dashboard within 30 minutes | Live |
| AC-038 | WHEN the container has run for 10 minutes on the Pi, `check` SHALL report at most 40 MiB of memory and at most 2% of one core | Live |

## Requirements *(mandatory)*

### Functional Requirements

**Image** (`docker-images/honeygain/`)

- **FR-001**: The image MUST hold the client from `honeygain/honeygain`, the libraries and CA certificates it needs, and a distroless base, with both the upstream and the base image resolved at build time and used by digest. It MUST NOT alter the binaries in a way that changes their behaviour. The plan MUST measure what the current image carries and remove what the client does not load.
- **FR-002**: The shared image workflow MUST publish both platforms as spec 022 does, with a size limit set per image. The Tailscale image keeps its limits and behaviour. Publishing rules for secrets stay as they are.

**Deploy script** (`scripts/opi/`)

- **FR-003**: The script MUST be adapted from `init-honeygain.sh`, keep its idempotence, settle check, random device suffix, state volume (kept in place, never copied or restored) and small rotated logs, move from its own network to the shared one, and drop what only an interactive run needs. It MUST deploy one committed line `docker.io/sudtanj/honeygain:<version>@sha256:<digest>`.
- **FR-004**: Runtime limits MUST be at least as tight as today: 0.25 CPU, 64 MiB without swap, 64 processes, first to be killed under memory pressure, read-only root, a small non-executable `/tmp`, all capabilities dropped, no new privileges, no published port, capped logs. The plan MAY tighten them after measuring. Nothing overrides the image, DNS or limits at run time.
- **FR-005**: It MUST have a `check` mode that writes nothing and an `apply` mode.
- **FR-006**: Every printed line MUST come from a fixed set of messages whose values match fixed patterns. No container log, host name, address or API body is printed.
- **FR-007**: The change MUST run independently of the SSH session, save what ran before (container, network, lock), leave the state volume in place, arm a rollback before the first change, and survive the loss of the runner and a reboot. The image is pulled and checked before the timer starts.
- **FR-008**: Confirmation MUST come over a new SSH connection through the tailnet and name the change. The previous container and image stay until then.
- **FR-009**: Rollback MUST work without the new image.
- **FR-010**: One change at a time on the device, shared with the Tailscale script.
- **FR-011**: A failed rollback MUST keep the saved data, and the README MUST give the console or LAN steps to restore.

**Network safety** (never weaker than `init-honeygain.sh`, not configurable)

- **FR-012**: The container MUST resolve only through AdGuard Family Protection (94.140.14.15, 94.140.15.16), with every other resolver blocked on 53 and 853.
- **FR-013**: All traffic to known public DoH resolvers MUST be blocked, on every protocol and port. The list is committed and includes the unfiltered resolvers of AdGuard itself.
- **FR-014**: The container MUST NOT reach the Pi, the home network, the tailnet or other containers. It MUST send no IPv6 and no TCP 25.
- **FR-015**: The lock MUST fail closed across boot, Docker restart and partial application, and MUST affect no traffic outside the shared network and the old Honeygain network. The mechanism is the plan's choice.
- **FR-021**: All bandwidth-sharing apps MUST run on one shared network, `earn-net` on bridge `br-earn`, sized for at least 12 containers. Containers on it MUST NOT reach each other (AC-039).
- **FR-022**: The lock, its boot-time loading before Docker and its checks MUST belong to the network, written once so that a later app reuses them without copying. They are removed only when no app container remains (AC-040, AC-041).
- **FR-023**: Every app that joins later MUST join `earn-net` and no other network, publish no port, add no capability and no privilege, use the same resolver pair, share the one change lock on the device and be added to the known apps in a reviewed change. It MUST NOT loosen the lock without a spec that says so.

**Workflow** (`.github/workflows/opi-honeygain.yml`)

- **FR-016**: Dispatch only, with one input `mode` of `check` (default) or `apply`, guarded for `main` and the owner as in spec 022, with a golden copy of workflow and script, the digest-pinned runner, `dilu-ssh`, input validation, tailnet cleanup and the `opi-health` concurrency group.
- **FR-017**: Honeygain values come from Bitwarden as `HONEYGAIN_EMAIL`, `HONEYGAIN_PASSWORD` and the optional `HONEYGAIN_DEVICE`, and no other names. Access to the Pi reuses the keys of spec 022: `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD` and the optional `OPI_TS_HOSTNAME`, `OPI_SSH_PORT`, `OPI_SSH_HOST_KEY`. Values travel on stdin. The OAuth secret stays on the runner.
- **FR-018**: The workflow finds the Pi as spec 022 FR-026 does.

**Updates**

- **FR-019**: A daily job MUST meet AC-033 and AC-035, run no upstream code, write nothing to git and hold no secret beyond the workflow token. The image README MUST say that running the daily job accepts Honeygain's terms for each new version.

**Governance**

- **FR-020**: The constitution (minor version) and `tests/repo.sh` MUST be amended to allow a third tailnet-joined workflow, the daily checker job and the CI lock test, and nothing else; the amendment that names the shared network script ships with that script. If the scripts need address ranges that `tests/public.sh` rejects, the allow-list grows by those literals in the scripts and their golden copies only, justified in the plan. README and CLAUDE.md change with them.

### Key Entities

- **Current tag**: the tag only a publish run moves; it names the version and manifest digest the Pi deploys next.
- **Shared network**: `earn-net` and its lock, used by every bandwidth-sharing app; Honeygain is the only member in this feature.
- **Change record**: what ran before, what replaces it, saved data, deadline and result (`confirmed`, `rolled-back`, `rollback-failed`).
- **Device name**: base name plus a random suffix, one per container, never printed.

## Edge Cases

| Case | Expected behaviour |
|---|---|
| Pi offline | Red at login. Nothing changes. |
| Wrong credentials and the client exits | The settle check fails and rollback runs. |
| Wrong credentials and the client keeps running | The run cannot see it. The owner checks the dashboard (AC-037). |
| SD card full mid-change | The step fails and rollback runs. The preflight keeps room for saved data. |
| Power loss mid-change | The unconfirmed change rolls back on boot. |
| Registry down | Refuse before any change. |
| Lock network exists with another range | Refuse and say so, without printing the range. |
| `infrastructure-tools` deploys afterwards | It replaces the container and rewrites the weaker rules. Owner action 2 prevents it. |
| Pi routes its own traffic through a cloud exit node | Refuse with `network`: the route to a public address leaves through the tailnet interface. If the exit node is turned on later, the container gets no network and the next `check` reports `network`. |
| Many redeploys | The dashboard collects stale devices. Accepted: the owner asked for a fresh name each time. |
| An unknown container is attached to `earn-net` | Honeygain stops and `check` reports `network` until it is gone (AC-040). |
| The old network cannot be removed at confirm | Report `cleanup-incomplete`; the lock still covers it. |
| New upstream version needs a library the image lacks | The build fails, `current` stays on the last good image and the daily job tries again (AC-003). |

`feiyi-edge-cases`: **Inputs** apply (AC-011, AC-012, AC-035). **State** applies (AC-014 to AC-020). **Time and concurrency** apply (AC-017, AC-021; the deadline uses monotonic time, since the Pi may lack a battery clock). **Resources** apply (AC-001, AC-010, AC-038; logs capped, one previous container kept). **Permissions** apply (AC-028, AC-031, Risks). **UI** is the run form's one input. The shared network applies (AC-039 to AC-042).

## Success Criteria *(mandatory)*

The size, memory and CPU figures are targets. Nobody has measured the client's unpacked size or its use on the Pi. The plan measures the image; the first `check` measures the running container before any change.

- **SC-001**: Compressed image at least 20% below today's: at most 14.7 MB on amd64 and 14.5 MB on arm64. AC-001 is the hard gate. The plan measures, then lowers that gate to its result plus 5% and gates unpacked size the same way. If the libraries leave no room for 20%, the plan says so and the owner accepts the smaller gain.
- **SC-002**: Idle memory on the Pi at most 40 MiB, under a hard cap of 64 MiB, and no higher than the container it replaces.
- **SC-003**: Idle CPU at most 2% of one core averaged over 10 minutes, under a cap of 0.25 core.
- **SC-004**: In the 30 days after the first `apply`, the container is never killed for memory and the dashboard shows the device active on at least 27 days.
- **SC-005**: In the 90 days after the first `apply`, the owner needs console or LAN access zero times because of this feature.
- **SC-006**: A read of the first 5 run logs finds no account, device, address or tailnet value.
- **SC-007**: A new upstream release that builds is published within 24 hours. It reaches the Pi at the owner's next `apply`.

## Non-goals

- Deploying anywhere but the Orange Pi, including the GCP VM.
- Any app but Honeygain. The others only share its network later, each through its own spec.
- Earnings reports, reward claiming.
- The Compose files and `.env` example. They are a second way to deploy without the firewall lock.
- Automatic or scheduled deploys, automatic merges, a `latest` tag, image signing.
- Settings for DNS, image or limits.
- Content filtering beyond what AdGuard Family does.
- Edits to `infrastructure-tools`.

## Risks

- **Redistribution breaks Honeygain's terms as written (owner decision).** The [terms of use](https://www.honeygain.com/terms-of-use/) say "You may not upload or republish any part of the Application on any Internet, extranet, or intranet site" and forbid distributing, modifying and deriving from it. A public `sudtanj/honeygain` does that, and the terms allow account suspension and a takedown may follow. Options: keep the public repository as decided; make it private and give the Pi a pull credential; or build on the Pi from the official image and publish nothing. The spec follows the owner's decision. Ask legal or decide before the first publish from here.
- **The password is readable on the Pi (accepted).** The client takes it only as `-pass`. The Docker Hub page lists no environment variable or config file, and a [third-party guide](https://exitcode0.net/posts/honeygain-docker-compose-setup/) reports the same from `-h`. Root reads it with `docker inspect`; any local user can read it in the process list, because Linux shows command lines to all users by default. Use a password this account alone uses.
- **Closed binary, relayed traffic.** The client sends strangers' traffic from the owner's home address. The container limits what a bad release could reach; it cannot vouch for the traffic.
- **A DoH list is incomplete.** A private or new resolver, or DoH behind a shared CDN address, gets through. AdGuard filtering is then bypassed for that client.
- **Blocking private ranges may break the client.** If it needs local discovery, AC-037 will show it.
- **No test logs in.** CI cannot show that a new version connects. The first proof is the dashboard after `apply`.
- **Confirmation proves reachability, not earnings.** A container that runs and earns nothing stays.
- **No review between upstream and the Pi (owner decision).** Whatever `current` names is what the next `apply` runs, so a bad upstream release, or anyone who can push to the Docker Hub repository, reaches the Pi without a pull request.
- **Root on the Pi (accepted in spec 022).** This workflow is one more reader of `BWS_ACCESS_TOKEN`, which also reaches the Honeygain password.

## Assumptions

- The Pi is on the tailnet and accepts password SSH from CI, as spec 022 requires.
- The three `HONEYGAIN_*` keys exist in Bitwarden.
- Upstream's newest version is 0.9.0, the version the current image uses.
- "Idle" means no unusual relay load; the client's own use varies with demand.
- Feature number 023 is free on `origin/main`. Check before merging.

## Owner decisions (settled)

1. Deploy by an idempotent script with spec 022's confirm and rollback, from a manual owner-only workflow, dispatched when the owner says so.
2. Publish `sudtanj/honeygain` from here with base and upstream images used by digest; `infrastructure-tools` stops.
3. Use `HONEYGAIN_EMAIL`, `HONEYGAIN_PASSWORD` and optional `HONEYGAIN_DEVICE`.
4. Publish upstream updates daily with no pull request; deploy the newest published digest. Each new container gets a fresh random suffix.
5. Build arm64 and amd64.
6. Keep the AdGuard Family DNS lock mandatory, and cover DoH where feasible.
7. The Pi is the only target.
8. Every bandwidth-sharing app runs on one shared, isolated network where apps cannot reach each other. Honeygain ships first; the others follow one spec each.

## Owner actions

1. Read the redistribution risk and keep or change decision 2.
2. Before the first `apply`, stop `infrastructure-tools` publishing `sudtanj/honeygain` (including its scheduled dispatch and Dependabot entry) and stop running its `init-honeygain` on the Pi.
3. Check that the CI Bitwarden account can read the three `HONEYGAIN_*` keys and that the Docker Hub token can push `sudtanj/honeygain`.
4. Delete or keep the old `latest` and `v0.1.x` tags. Nothing here moves them.
5. Have console or LAN access ready for the first `apply`, then say when the Pi may be touched.
