# Feature Specification: Health test of the Orange Pi over the tailnet

**Feature Branch**: `021-opi-tailnet-test`

**Created**: 2026-12-30

**Status**: Implemented (PR #35 script and guard, PR #36 image pin and workflow)

**Input**: User description: "test it to connect to my orange pi zero 3 like the one on infrastructure-tools repo. Build it on infrastructure folder speckit and create bash script to run a test, build it similar to gcp vm way, the ip address and the ssh is stored on bitwarden secret already"

## Who and why

The reader is the repository owner, who has an Orange Pi Zero 3 at home on their tailnet and wants to check from CI that they can reach it and that it is in good shape.

Evidence:

- This repository has no path to the device. `gcp-vm-run` reaches one GCP VM through `dilu-gcp-ssh`, which speaks IAP and nothing else.
- `infrastructure-tools` reaches the device with `orangepi-bash-script-runner.yaml`. That workflow runs on a bare hosted runner, installs Tailscale and `sshpass` there, keeps its values as GitHub secrets and turns host key checking off. Constitution principles I and II and `tests/repo.sh` reject each of these here.
- Dilu is adding the two missing parts: a tailnet join inside `dilu-env` (`DILU_TAILNET=1`) and a password SSH client (`dilu-ssh`).
- The owner already keeps `OPI_TAILSCALE_IP`, `OPI_TS_IP`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD` and the optional `OPI_SSH_PORT` in Bitwarden. `OPI_SSH_HOST_KEY`, the Pi's SSH host key, is optional.

**Announcement.** Start `opi-health` from the Actions tab. A job in `dilu-runner` joins your tailnet, checks the Orange Pi's host key when you stored one, logs in with its password, and reports kernel, uptime, root disk, memory, container counts and Tailscale state. It changes nothing on the device and prints no address, name or account. When the run is green, CI reached the Pi and collected the kernel, uptime, disk and memory. `containers` or `tailscale` reading `unavailable` means unknown, not healthy.

This is a hypothesis: a manual CI run is a useful way for the owner to check the Pi. Success Criteria say how we measure it.

## Clarifications

### Session 2026-12-30 (owner decisions)

- Build it the way `gcp-vm-run` works: a workflow plus a bash script that runs on the target over SSH.
- Login is password SSH with the Bitwarden keys above. The port defaults to 22.
- The first script is a read-only health check: `uname`, uptime, disk, memory, a Docker container count and the device's own Tailscale status.
- The owner grants `tag:ci` access to the device's tailnet IP on `tcp:22`.
- The job runs in `dilu-runner`, joins with `DILU_TAILNET=1` and `TAILSCALE_OAUTH_CLIENT_SECRET`, uses TUN mode, sits in its own job and has the dilu cleanup step.
- Login goes through the image's `dilu-ssh --host IP [--port P] --user U --command CMD`, which reads `DILU_SSH_PASSWORD` and the pin `DILU_SSH_HOST_KEY` (optional for a Tailscale address since 2026-12-31) (dilu `docs/plans/dilu-ssh/plan.md`, commit `41b6eac`).
- The job never runs for a pull request. It runs from `main` only.

### Session 2026-12-31 (owner decision)

- The job uses the repository secret `BWS_ACCESS_TOKEN`, names no environment and needs no approval. Any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31.
- The host key pin is optional. Without `OPI_SSH_HOST_KEY`, the tailnet's WireGuard peer identity authenticates the Pi. This replaces the required pin decided on 2026-12-30 (owner decision 2026-12-31).

### Session 2026-12-30 (lead decisions after the devops and security review)

- The host key pin is required, as `OPI_SSH_HOST_KEY` (replaced on 2026-12-31, see above). In userspace mode tailscale's SOCKS proxy dials a non-peer address outside the tunnel.
- The work ships as three pull requests: rules and health script; image digest and a `dilu-ssh` check; workflow and README section.
- The guard is a name allow-list plus a golden copy of the one joined workflow. It replaces the per-rule checks and the wider "joined job" scope below.
- No push trigger and no thresholds.

### Session 2026-12-30 (PM calls)

- **One workflow, one script, no checkboxes.** `.github/workflows/opi-health.yml` runs `scripts/opi/health.sh`. A second script would bring the `gcp-vm-run` checkbox form with it.
- **The consumer guard ships here.** Dilu's tailnet plan (step 6) describes it as a separate change. It lands before the first joined job, so no commit holds an unguarded one.
- **The guard names one file.** Only `.github/workflows/opi-health.yml` may name the tailnet switch.
- **The job filters the device's output twice.** `dilu-env` masks secrets, `*.ts.net` names and tailnet addresses. It does not mask host names, LAN addresses, user names or emails, so the script prints computed fields and the job drops each line that does not match a known field.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Check the Pi from the Actions tab (Priority: P1)

The owner starts `opi-health` on `main`. The job joins the tailnet, logs in to the Pi, runs the script and reports the result.

**Why this priority**: This is the request.

**Independent Test**: With the owner setup done and the Pi online, dispatch the workflow. It goes green. With Loki shipping on, the fields appear only in Loki: one line for each field in FR-009.

**Acceptance Scenarios**:

1. **Given** the Pi is online, **When** the owner runs the workflow from `main`, **Then** the run goes green and reports each field.
2. **Given** the Pi is powered off, **When** the run starts, **Then** it fails at the login within the job timeout and prints no address.
3. **Given** the password in Bitwarden is wrong, **When** the run starts, **Then** it fails after one login attempt and prints no password or user name.
4. **Given** the SSH user cannot use Docker, **When** the script runs, **Then** the container field reads `unavailable` and the run stays green.

---

### User Story 2 - Read the result in public without leaking the home network (Priority: P1)

Anyone can read this repository's workflow runs. A run shows the fields and nothing that identifies the device, the tailnet or the owner.

**Why this priority**: A leak into a public log cannot be taken back.

**Independent Test**: Feed the output filter a banner, a host name, a LAN address and an email beside valid field lines. Only the field lines come out.

**Acceptance Scenarios**:

1. **Given** the device prints a login banner with its host name, **When** the run ends, **Then** the output holds no banner line.
2. **Given** a device command returns text the script does not expect, **When** the script runs, **Then** that field reads `unavailable`.
3. **Given** the output lacks a field, **When** the job checks it, **Then** the run fails and names the field.

---

### User Story 3 - A mistake cannot expose the tailnet (Priority: P1)

A later edit that would give an unsafe job the tailnet fails `tests/repo.sh` before it merges.

**Why this priority**: The joined job runs as root and holds a credential that can create devices on the tailnet.

**Independent Test**: Apply one broken variant per rule in FR-016 to a fixture. Each fails with that rule's name, and the real files pass.

**Acceptance Scenarios**:

1. **Given** the workflow differs from its golden copy by one byte, **When** the tests run, **Then** they fail.
2. **Given** another workflow, script or action literally names `DILU_TAILNET`, **When** the tests run, **Then** they fail.
3. **Given** a job reads any secret other than `BWS_ACCESS_TOKEN`, **When** the tests run, **Then** they fail.

---

### Edge Cases

| Case | Expected behaviour |
|---|---|
| Pi offline or asleep | The login fails or the job times out. Red run, no address printed. |
| Wrong password or user | One attempt, red run. The job does not retry, so the device's login limiter is not tripped. |
| Tailnet join fails | `dilu-env` exits 69 and the script does not run. The dilu README lists what to check. |
| ACL denies, or the SSH port is not the granted one | Looks like an offline Pi: the connection fails. The owner checks the grant and the port. |
| The target address is not one FR-006 allows | The job fails before any connection. A public or LAN value would send the password outside the tailnet. |
| Host key differs from the pin, or the Pi was reinstalled | `dilu-ssh` exits 202 before the password is sent. The owner stores the new key. Without a pin, `dilu-ssh` does not compare host keys. |
| Old image without the tailnet join | The first line of the job sees the OAuth secret and fails. Nothing is sent. |
| `ALL_PROXY` is set | The join is not in TUN mode. The job fails before the login. |
| Login or a device command hangs | A device-side limit on the script and `timeout-minutes` on the job bound the run. |
| Run cancelled or job timed out | The `if: always()` cleanup step ends the joined process and logs the CI device out. The script writes nothing, so nothing is left half done on the Pi. |
| Runner destroyed | Cleanup does not run. Tailscale removes the ephemeral device later. |
| Two runs at once | A concurrency group queues them. GitHub keeps one pending run and replaces an older pending one. |
| `infrastructure-tools` is deploying to the Pi | The check reads and can report a half-finished state. A Tailscale redeploy there can drop the connection. Run the check again. |

`feiyi-edge-cases` answers:

- **Inputs**: applies. The workflow has one boolean input, `probe`. Bitwarden values are checked before use (FR-006); device output is bounded and checked before printing (FR-010, FR-011).
- **State**: applies. No state on the runner or the device. A repeat run is safe.
- **Time and concurrency**: applies. Join limit 60 s (dilu), connect 10 s per attempt and 30 s in total, handshake 15 s (`dilu-ssh`), script limit 60 s, job limit 5 minutes, one concurrency group.
- **Resources**: applies. A full disk on the Pi is a reported value, not a script failure, since the script writes nothing. The job keeps at most 8192 characters of device output.
- **Permissions and trust boundaries**: applies. See FR-012 to FR-016 and Risks.
- **UI**: applies only to the run form, which has one described checkbox.

## Requirements *(mandatory)*

### Functional Requirements

**Workflow**

- **FR-001**: `.github/workflows/opi-health.yml` MUST trigger on `workflow_dispatch` and on no other event, with one boolean input `probe`, default false, which runs `true` on the device instead of the health script.
- **FR-002**: The workflow MUST hold one job with: the `if:` line `github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)`, `runs-on: ubuntu-24.04`, no `environment`, `permissions: contents: read`, `timeout-minutes: 5`, a concurrency group of its own with `cancel-in-progress: false`, the digest-pinned `dilu-runner` with `options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun`, no job-level `env`, `services`, `volumes` or `defaults`, no `${{` in a `run:` block, and only these steps: a SHA-pinned checkout with `persist-credentials: false` and no `ref` or `repository`, one joined `dilu-env` step, the cleanup step.
- **FR-003**: The joined step MUST use `shell: dilu-env bash --noprofile --norc -euo pipefail {0}` and set `BWS_ACCESS_TOKEN` from `secrets.BWS_ACCESS_TOKEN`, `DILU_TAILNET: "1"` and `DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TAILSCALE_IP OPI_TS_IP? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"`. Its first line MUST fail the run when `TAILSCALE_OAUTH_CLIENT_SECRET` is visible to the command. The cleanup step MUST follow it directly, with the `if: always()` text from the dilu README unchanged.
- **FR-004**: Every `dilu-runner` pin in the repository MUST move in one change, containing nothing else but a `dilu-ssh` presence check, to a released digest that has both the tailnet join and `dilu-ssh`.

**Login**

- **FR-005**: The job MUST reach the device only through `dilu-ssh`, MUST pass the password and the pin as `DILU_SSH_PASSWORD` and `DILU_SSH_HOST_KEY` assignments on that call and never as an argument or file, MUST unset `OPI_SSH_PASSWORD` before the call, and MUST make one login attempt per run. It MUST install nothing.
- **FR-006**: Before connecting, the job MUST check that `ALL_PROXY` is unset, that the target address is an IPv4 address in the Tailscale range (`100.64.0.0/10`) when `OPI_SSH_HOST_KEY` is set, or else such an address outside `100.100.100.0/24` or an address in `fd7a:115c:a1e0::/48`, that `OPI_SSH_USER` matches `^[a-z_][a-z0-9_-]{0,31}$`, that the port is a number from 1 to 65535 (22 when the key is absent or empty) and nothing more about `OPI_SSH_HOST_KEY`, which may be absent or empty. The target address is `OPI_TS_IP`, or `OPI_TAILSCALE_IP` when `OPI_TS_IP` is absent or empty, because `OPI_TAILSCALE_IP` may be a MagicDNS name or a LAN IP; the same value MUST be the `dilu-ssh --host` argument. A failed check MUST name the variable, or "the Pi address" for the target address, and not its value.
- **FR-007**: The job MUST pin the Pi's SSH host key when `OPI_SSH_HOST_KEY`, one `authorized_keys` line, is set, and the README MUST say how to get it. Without it, the tailnet's WireGuard peer identity authenticates the Pi.

**Health script**

- **FR-008**: `scripts/opi/health.sh` MUST be sent to the device over the SSH session and run there with a 60 s limit. It MUST NOT create, edit or delete a file, install a package, start or stop a service or container, change a setting, or use `sudo`.
- **FR-009**: The script MUST print one line per field, as `opi-health: <field> <value>`, for: `kernel` (system, release, machine), `uptime` (whole seconds), `disk` (root filesystem percent used and MiB free), `memory` (total and available MiB), `containers` (running and total), `tailscale` (backend state and online yes or no). The Tailscale client may run on the host or in a container named `tailscale`; the script MUST try both. There are no thresholds: the run fails when the check cannot reach the device or cannot collect a required field.
- **FR-010**: Each value MUST match a fixed pattern for its field, at most 80 characters. A value the script cannot read or that does not match MUST become `unavailable`. `containers` and `tailscale` may be `unavailable` in a green run, which means unknown, not healthy. The other fields are required. The `kernel` release suffix is limited to `([-+][a-z0-9]{1,16}){0,3}\+?`.
- **FR-011**: The job MUST cap the number and length of the lines it reads from the device without losing the exit status. It MUST print only lines that match a field line in FR-009 and FR-010, each field once, and, when `dilu-ssh` exits 200 to 207, the last `dilu-ssh: error[class]:` line whose class is one of the eight `dilu-ssh` classes and whose detail is limited to letters, digits, `_`, space, `,`, `;` and `-`. It MUST drop everything else, and MUST fail when a field line is missing, a required field is `unavailable`, or `dilu-ssh` exits non-zero. A `probe` run prints no field and ends with the `dilu-ssh` status.
- **FR-012**: No output of the workflow MAY hold the password, user name, port, any IP address, host name, tailnet or device name, MAC address, email or login URL. The `kernel` field MUST NOT include the node name that `uname -a` prints.

**Rules and guard**

- **FR-013**: The constitution MUST move to 2.1.0. Principle II: CI holds exactly one secret, `BWS_ACCESS_TOKEN`. The joined job reads it, runs from `main` only and needs no approval. The amendment states the trade-off: any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials.
- **FR-014**: Principle I MUST gain the rule of FR-016, plus the parts a text check cannot enforce: `scripts/opi/health.sh` equals `tests/golden/health.sh`, changed with it in one reviewed pull request; a joined step keeps Loki shipping on; workflow text holds no tailnet name or address; the self-hosted runner's repository never gets the token.
- **FR-015**: `tests/repo.sh` MUST match secret expressions without regard to case and fail any use of `secrets` other than `secrets.BWS_ACCESS_TOKEN` and the existing `secrets: inherit` in `gcp-vm-tailscale-update.yml`.
- **FR-016**: `tests/repo.sh` MUST fail, and name the rule, when:
  1. a file under `.github`, `scripts` or `actions` other than `opi-health.yml` literally names `DILU_TAILNET` or the retired tailnet token secret, in any case;
  2. a workflow declares an environment in any form other than `environment: vm` or `environment: docker-hub`;
  3. a job-level `uses:` is not `./.github/workflows/gcp-vm-run.yml`;
  4. `opi-health.yml` exists and differs from `tests/golden/opi-health.yml` in anything but the SHA and version comment of the `actions/checkout` line;
  5. `opi-health.yml` pins the pre-join digest that starts `cd825a668a96`;
  6. a file or directory under `.github`, `scripts` or `actions`, or one of those three, is a symlink. The walk fails on it and does not follow it;
  7. a YAML file under those directories has a `\x`, `\u` or `\U` escape, or a trailing `\`, on any line, block scalars included;
  8. a step uses a local action (`uses: ./`);
  9. `scripts/opi/health.sh` exists and differs from `tests/golden/health.sh` in any byte (`check_golden_script`). Every `health.sh` edit MUST update the golden copy in the same pull request.

  The workflow loops run with `dotglob`, so a dot-named workflow is checked too.
- **FR-017**: A golden copy proves only that the two files match. FR-002, FR-003 and FR-008 are judged by review of the golden files, and the constitution MUST say so. It MUST also say that a text check cannot stop names built at runtime, so review is the real control.
- **FR-018**: The README MUST cover what the check reports, how to run it, where to read the output, the owner setup, the revocation steps from the dilu README, the rollback rule (in one commit, delete `opi-health.yml` and remove the `dilu-ssh` presence check from `ci.yml` with any pin older than the first image with the tailnet join) and the risks below. No tracked file or commit MAY hold an address, tailnet name, account or other identifier.

### Key Entities

- **Joined job**: the job of `opi-health.yml`, the only one that may join the tailnet.
- **Health field**: a name, a value pattern and whether the run requires it.

## Acceptance Criteria

"Static" checks run in `tests/repo.sh` on text. "Script" checks run in `tests/opi-health.sh` in `dilu-runner`, with device commands and `dilu-ssh` stubbed by bash. "Review" means a reader checks the golden file. "Live" checks need the Pi and run by dispatch after merge.

| ID | Criterion | Test |
|---|---|---|
| AC-001 | WHEN the owner dispatches the workflow from `main` with the Pi online, THE SYSTEM SHALL join in TUN mode, print all six fields and end green | Live |
| AC-002 | WHEN the workflow is dispatched from another ref, THE SYSTEM SHALL start no step and load no secret | Review: `if:`. Live |
| AC-003 | WHEN the join fails or the image cannot join, THE SYSTEM SHALL not attempt a login and SHALL end red | Dilu's AC 7; Script |
| AC-004 | WHEN the Pi is offline or the ACL denies the port, THE SYSTEM SHALL end red within 5 minutes and print no address | Live |
| AC-005 | WHEN the password or the host key is wrong, THE SYSTEM SHALL call `dilu-ssh` once, end red and print neither password nor user | Script; live |
| AC-006 | WHEN the target address falls outside the ranges FR-006 allows, or another check in FR-006 fails, THE SYSTEM SHALL exit non-zero before calling `dilu-ssh` and name the variable | Script, including both edges of the range and ports 0, 1, 65535 and 65536 |
| AC-007 | WHEN `OPI_SSH_PORT` is absent or empty, THE SYSTEM SHALL use port 22 | Script |
| AC-008 | WHEN a device command fails, is missing or returns unexpected text, THE SYSTEM SHALL report that field as `unavailable` | Script, one case per field, with 80 and 81 character values |
| AC-009 | WHEN a required field is `unavailable` or a field line is missing, THE SYSTEM SHALL end red and name the field; WHEN only `containers` or `tailscale` is `unavailable`, THE SYSTEM SHALL end green | Script |
| AC-010 | WHEN the device returns a banner, host name, address, email, duplicate field or stderr text, THE SYSTEM SHALL print none of it | Script with sentinel values |
| AC-011 | WHEN the script runs, THE SYSTEM SHALL call only read commands and write no file | Script: the stubs record each call against an allow list. Static: no `sudo`, no output redirection to a file |
| AC-012 | WHEN the owner cancels a run during the login, THE SYSTEM SHALL leave no `tag:ci` device in the admin console | Live, once |
| AC-013 | WHEN a change breaks any rule in FR-016, THE SYSTEM SHALL fail `tests/repo.sh` and name the rule | Static: fixtures for each rule |
| AC-014 | WHEN a workflow uses `secrets` in a form FR-015 does not allow, THE SYSTEM SHALL fail `tests/repo.sh` | Static: fixtures |
| AC-015 | WHEN `tests/repo.sh` and `tests/public.sh` run on the change, THE SYSTEM SHALL pass, with one `dilu-runner` digest across the repository and existing jobs unjoined | CI |
| AC-016 | WHEN the `dilu-ssh` or remote script exit status is non-zero, THE SYSTEM SHALL fail the step even if every field line arrived | Script |
| AC-017 | WHEN the owner dispatches with `probe`, THE SYSTEM SHALL run `true` on the device and print no field | Script; live |
| AC-018 | WHEN the golden file loses its `if:`, secret, timeout, concurrency, shell, `DILU_KEYS` or cleanup text, THE SYSTEM SHALL fail `tests/opi-health.sh` | Script: exact-line assertions |

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: The first dispatch after setup reports all six fields in under 3 minutes from dispatch.
- **SC-002**: In the 30 days after merge the owner starts at least 4 runs, and at least 90% of runs started with the Pi online end green. Fewer than 4 runs means the workflow did not earn its place; remove it and its `OPI_` keys.
- **SC-003**: A manual read of console and Loki output for the first 10 runs finds zero values from the list in FR-012.
- **SC-004**: No `tag:ci` device remains 2 hours after any of those runs.
- **SC-005**: A before-and-after look at the Pi on the first run shows the same containers, services and packages.

## Owner setup

Do all of this, and dilu's own owner setup, before the workflow merges. The `docker-hub` fix in item 4 concerns an environment that exists today and can be done at once.

1. **Tailscale**: save the current policy first; restoring it is the rollback. Add `tag:ci` to `tagOwners` and to the existing OAuth client, which needs the `auth_keys` write scope. Add explicit grants and policy `tests` before removing or narrowing any rule whose source is `*`. Grant `tag:ci` the Pi's tailnet IP on `tcp:22` and nothing wider. `infrastructure-tools` runners also SSH to the Pi, so keep a grant and a test for them. Keep Tailnet Lock off.
2. **Pi**: use a dedicated non-root account for `OPI_SSH_USER` with a distinctive name (`dilu-env` masks values of 4 characters or more) and a long password used nowhere else. `sshd` needs `PasswordAuthentication yes`. Turn Tailscale SSH off on the Pi, or run `sshd` on another port and grant that port. Do not give the account Docker access: it equals root, and the accepted OAuth risk below relies on the account being unprivileged. `containers` then reads `unavailable`. To pin the host key (optional), run `cat /etc/ssh/ssh_host_ed25519_key.pub` on the Pi and store that one line as `OPI_SSH_HOST_KEY`. Run `uname -r` on the Pi and check it against the `kernel` pattern in FR-010. If you turn off node key expiry for the Pi, it stays authorized until you remove it: when it is lost, sold or reinstalled, delete it under Machines in the Tailscale admin console.
3. **Bitwarden**: the account behind `BWS_ACCESS_TOKEN` reads the `OPI_` keys, `TAILSCALE_OAUTH_CLIENT_SECRET` and the three `DILU_LOKI_` keys.
4. **GitHub**: the job reads the repository secret `BWS_ACCESS_TOKEN`, from `main` only, with no approval. Any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31. The existing `docker-hub` environment has no branch policy: limit it to `main`.
5. **Before the first dispatch**: in Bitwarden, check that the account can read all three of `DILU_LOKI_URL`, `DILU_LOKI_USER` and `DILU_LOKI_TOKEN`. Dispatch first with `probe` ticked and confirm the console shows the `dilu-env: output goes to Grafana Loki only` line. Dispatch the health check only after that.

## Out of scope

- Any script that changes the device, a second script, a script picker or free command input.
- Scheduled runs, alerts, notifications, job summaries, artifacts or history of values.
- Thresholds.
- SSH keys, Tailscale SSH and a second device.
- Changes to `infrastructure-tools` or to its Orange Pi workflow.
- Changes to the GCP VM scripts, beyond the shared image digest.
- Building `dilu-ssh` or the tailnet join, which belong to dilu.

## Assumptions

- `dilu-ssh` behaves as dilu's plan at `41b6eac` says: both variables required, stdin forwarded, remote status 0 to 199 passed through, 200 to 255 reported as 205, connect attempts of 10 s retried for up to 30 s, 15 s handshake. A result is an exit of 0 to 63 with no `error[` or `interrupted` line.
- The Pi runs Linux with bash and a `timeout` command.
- With the Loki keys readable, `dilu-env` sends the step output to Grafana Loki and the Actions page shows only its status lines. The owner reads the fields in Loki by run id. The job cannot check that shipping is on.
- The target address (FR-006) is the Pi's own tailnet address, not a LAN address behind a subnet router, since the join accepts no routes.
- Feature number 021 is the one the owner chose.

## Dependencies

- Dilu's tailnet join and `dilu-ssh`, merged and published, with dilu's live tailnet checks passing.
- The owner setup above.

## Risks

- **The secret reaches further than the ACL.** The reused OAuth client can create devices with each tag it holds, including the GCP VM's. A leak from this job therefore reaches what those tags reach.
- **The job runs as root** to get TUN mode. Code in it can read the token and the key. One job, no installs and one third-party action limit this.
- **The tests are text checks.** A branch can edit the workflow, `health.sh`, their golden copies and the guard together. Review is the control.
- **OWNER-ACCEPTED RISK: the OAuth secret is readable from pull requests.** The owner chose to keep reusing `TAILSCALE_OAUTH_CLIENT_SECRET`. Any pull request from this repository can read it through the repository-wide `BWS_ACCESS_TOKEN`, join as `tag:ci` and log in to the Pi with the `OPI_*` values. Any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31. Mitigations: the owner is the sole collaborator, and the Pi account is dedicated and unprivileged. Owner setup item 2 therefore withholds Docker access, which equals root.
- **Password SSH** gives CI whatever the account can do. Read-only is a property of the script, not of the account.
- **The new image reaches the GCP jobs** through the shared digest. A fault in it breaks them too; re-pin the previous digest, after following dilu's rollback order.
- **`dilu-ssh` is not released.** A change there changes this spec.
- **A public run history** shows when the check ran and whether the Pi answered, and the fields are visible to whoever can read the Loki account.
- **Loki shipping is not enforced.** If the account cannot read all three `DILU_LOKI_*` keys, the fields are printed in the public console. The Bitwarden check and the `probe` dispatch are manual.
- **A one-word lowercase host name** used as a kernel release suffix passes the pattern. Accepted while Loki shipping is on, which the owner setup requires.
