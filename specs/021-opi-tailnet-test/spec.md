# Feature Specification: Health test of the Orange Pi over the tailnet

**Feature Branch**: `021-opi-tailnet-test`

**Created**: 2026-12-30

**Status**: Draft (planning only: this work writes no script, workflow or test)

**Input**: User description: "test it to connect to my orange pi zero 3 like the one on infrastructure-tools repo. Build it on infrastructure folder speckit and create bash script to run a test, build it similar to gcp vm way, the ip address and the ssh is stored on bitwarden secret already"

## Who and why

The reader is the repository owner, who has an Orange Pi Zero 3 at home on their tailnet and wants to check from CI that they can reach it and that it is in good shape.

Evidence:

- This repository has no path to the device. `gcp-vm-run` reaches one GCP VM through `dilu-gcp-ssh`, which speaks IAP and nothing else.
- `infrastructure-tools` reaches the device with `orangepi-bash-script-runner.yaml`. That workflow runs on a bare hosted runner, installs Tailscale and `sshpass` there, keeps its values as GitHub secrets and turns host key checking off. Constitution principles I and II and `tests/repo.sh` reject each of these here.
- Dilu is adding the two missing parts: a tailnet join inside `dilu-env` (`DILU_TAILNET=1`) and a password SSH client (`dilu-ssh`).
- The owner already keeps `OPI_TAILSCALE_IP`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD` and the optional `OPI_SSH_PORT` in Bitwarden.

**Announcement.** Start `opi-health` from the Actions tab. A job in `dilu-runner` joins your tailnet, logs in to the Orange Pi with its password, and reports kernel, uptime, root disk, memory, container counts and Tailscale state. It changes nothing on the device and prints no address, name or account. When the run is green, CI reached the Pi and collected each field.

This is a hypothesis: a manual CI run is a useful way for the owner to check the Pi. Success Criteria say how we measure it.

## Clarifications

### Session 2026-12-30 (owner decisions)

- Build it the way `gcp-vm-run` works: a workflow plus a bash script that runs on the target over SSH.
- Login is password SSH with the Bitwarden keys above. The port defaults to 22.
- The first script is a read-only health check: `uname`, uptime, disk, memory, a Docker container count and the device's own Tailscale status.
- The owner grants `tag:ci` access to the device's tailnet IP on `tcp:22`.
- The job runs in `dilu-runner`, joins with `DILU_TAILNET=1` and `TAILSCALE_OAUTH_CLIENT_SECRET`, uses TUN mode, sits in its own job and has the dilu cleanup step.
- Login goes through the image's `dilu-ssh --host H [--port P] --user U --command CMD`, which reads the password from the environment variable `DILU_SSH_PASSWORD`. Dilu is designing it; this spec takes that interface as given.
- The job never runs for a pull request. The tailnet machine account token is `TAILNET_BWS_ACCESS_TOKEN` in the `main`-only GitHub environment `tailnet`.

### Session 2026-12-30 (PM calls)

- **One workflow, one script, no checkboxes.** `.github/workflows/opi-health.yml` runs `scripts/opi/health.sh`. A second script would bring the `gcp-vm-run` checkbox form with it.
- **The consumer guard ships here.** Dilu's tailnet plan (step 6) describes it as a separate change. It lands with the first joined job so that no commit holds an unguarded one.
- **Guard scope is the wider one.** A job counts as joined when it names `DILU_TAILNET` or `TAILNET_BWS_ACCESS_TOKEN`, or declares `environment: tailnet`, as dilu defines it.
- **The job filters the device's output twice.** `dilu-env` masks secrets, `*.ts.net` names and tailnet addresses. It does not mask host names, LAN addresses, user names or emails, so the script prints computed fields and the job drops each line that does not match a known field.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Check the Pi from the Actions tab (Priority: P1)

The owner starts `opi-health` on `main`. The job joins the tailnet, logs in to the Pi, runs the script and reports the result.

**Why this priority**: This is the request.

**Independent Test**: With the owner setup done and the Pi online, dispatch the workflow. It goes green and the step output holds one line for each field in FR-009.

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

**Independent Test**: Apply one broken variant per rule in FR-016 to a copy of the workflow. Each fails with that rule's name, and the real workflow passes.

**Acceptance Scenarios**:

1. **Given** a joined job that lacks `environment: tailnet`, **When** the tests run, **Then** they fail.
2. **Given** a `pull_request` trigger on the workflow, **When** the tests run, **Then** they fail.
3. **Given** a job outside `environment: tailnet` that reads `TAILNET_BWS_ACCESS_TOKEN`, **When** the tests run, **Then** they fail.

---

### Edge Cases

| Case | Expected behaviour |
|---|---|
| Pi offline or asleep | The login fails or the job times out. Red run, no address printed. |
| Wrong password or user | One attempt, red run. The job does not retry, so the device's login limiter is not tripped. |
| Tailnet join fails | `dilu-env` exits 69 and the script does not run. The dilu README lists what to check. |
| ACL denies, or the SSH port is not the granted one | Looks like an offline Pi: the connection fails. The owner checks the grant and the port. |
| `OPI_TAILSCALE_IP` is not a tailnet IPv4 address | The job fails before any connection and names the key. A public or LAN value would send the password outside the tailnet. |
| Host key | See FR-007. |
| Login or a device command hangs | A device-side limit on the script and `timeout-minutes` on the job bound the run. |
| Run cancelled or job timed out | The `if: always()` cleanup step ends the joined process and logs the CI device out. The script writes nothing, so nothing is left half done on the Pi. |
| Runner destroyed | Cleanup does not run. Tailscale removes the ephemeral device later. |
| Two runs at once | A concurrency group queues them. GitHub keeps one pending run and replaces an older pending one. |
| `infrastructure-tools` is deploying to the Pi | The check reads and can report a half-finished state. A Tailscale redeploy there can drop the connection. Run the check again. |

`feiyi-edge-cases` answers:

- **Inputs**: applies. The workflow has no inputs. Bitwarden values are checked before use (FR-006); device output is checked before printing (FR-010, FR-011).
- **State**: applies. No state on the runner or the device. A repeat run is safe.
- **Time and concurrency**: applies. Join limit 60 s (dilu), script limit 60 s, job limit 5 minutes, one concurrency group.
- **Resources**: applies. A full disk on the Pi is a reported value, not a script failure, since the script writes nothing. Output is bounded to the fields in FR-009.
- **Permissions and trust boundaries**: applies. See FR-012 to FR-016 and Risks.
- **UI**: N/A. The run form has no inputs.

## Requirements *(mandatory)*

### Functional Requirements

**Workflow**

- **FR-001**: `.github/workflows/opi-health.yml` MUST trigger on `workflow_dispatch` and on no other event, and MUST never have a `pull_request` trigger. [NEEDS CLARIFICATION: should a push to `main` that changes the workflow or `scripts/opi/` also run the test? Default: no, because a powered-off Pi would turn `main` red.]
- **FR-002**: The workflow MUST hold one job with: the `if:` line `github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)`, `runs-on: ubuntu-24.04`, `environment: tailnet`, `permissions: contents: read`, `timeout-minutes: 5`, a concurrency group of its own with `cancel-in-progress: false`, the digest-pinned `dilu-runner` with `options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun`, and only these steps: a SHA-pinned checkout with `persist-credentials: false`, one joined `dilu-env` step, the cleanup step.
- **FR-003**: The joined step MUST set `BWS_ACCESS_TOKEN` from `secrets.TAILNET_BWS_ACCESS_TOKEN`, `DILU_TAILNET: "1"` and `DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TAILSCALE_IP OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_PORT?"`. The cleanup step MUST follow it directly, with the `if: always()` text from the dilu README unchanged.
- **FR-004**: Every `dilu-runner` pin in the repository MUST move in one change to a digest that has both the tailnet join and `dilu-ssh`.

**Login**

- **FR-005**: The job MUST reach the device only through `dilu-ssh`, MUST pass the password in `DILU_SSH_PASSWORD` and never as an argument or file, and MUST make one login attempt per run. It MUST install nothing.
- **FR-006**: Before connecting, the job MUST check that `OPI_TAILSCALE_IP` is an IPv4 address in the Tailscale range (`100.64.0.0/10`), that `OPI_SSH_USER` matches `^[a-z_][a-z0-9_-]{0,31}$`, and that the port is a number from 1 to 65535, using 22 when the key is absent or empty. A failed check MUST name the key and not the value.
- **FR-007**: Host key handling MUST follow the owner's decision and be written in the README. [NEEDS CLARIFICATION: is the tailnet's device identity enough, or must the Pi's SSH host key be pinned in a new Bitwarden key? Default: the tailnet is enough, since WireGuard authenticates the device that holds the address. Pinning needs a `dilu-ssh` option that the given interface lacks.]

**Health script**

- **FR-008**: `scripts/opi/health.sh` MUST be sent to the device over the SSH session and run there with a 60 s limit. It MUST NOT create, edit or delete a file, install a package, start or stop a service or container, change a setting, or use `sudo`.
- **FR-009**: The script MUST print one line per field, as `opi-health: <field> <value>`, for: `kernel` (system, release, machine), `uptime` (whole seconds), `disk` (root filesystem percent used and MiB free), `memory` (total and available MiB), `containers` (running and total), `tailscale` (backend state and online yes or no). The Tailscale client may run on the host or in a container named `tailscale`; the script MUST try both. [NEEDS CLARIFICATION: should the run fail on an unhealthy value, such as a nearly full disk, little free memory or Tailscale not running? Default: no thresholds; the run fails when the check cannot reach the device or cannot collect a required field.]
- **FR-010**: Each value MUST match a fixed pattern for its field, at most 80 characters. A value the script cannot read or that does not match MUST become `unavailable`. `containers` and `tailscale` may be `unavailable` in a green run. The other fields are required.
- **FR-011**: The job MUST print only lines from the device that match a field line in FR-009 and FR-010, each field once. It MUST drop everything else, including the device's stderr, and MUST fail when a field line is missing, a required field is `unavailable`, or the login or script exits non-zero.
- **FR-012**: No output of the workflow MAY hold the password, user name, port, any IP address, host name, tailnet or device name, MAC address, email or login URL. The `kernel` field MUST NOT include the node name that `uname -a` prints.

**Rules and guard**

- **FR-013**: The constitution MUST move to 2.0.0. Principle II becomes: CI holds `BWS_ACCESS_TOKEN`, plus `TAILNET_BWS_ACCESS_TOKEN` as a secret of the `tailnet` environment only, for a separate read-only machine account. The amendment states the reason: any pull request from the same repository can use a repository secret.
- **FR-014**: Principle I MUST gain the joined-job rule of FR-016, plus the parts a text check cannot enforce: the `tailnet` environment deploys from `main` only; a joined step keeps Loki shipping on; workflow text holds no tailnet name or address; the self-hosted runner's repository never gets the token.
- **FR-015**: `tests/repo.sh` MUST allow `secrets.TAILNET_BWS_ACCESS_TOKEN` only as the `BWS_ACCESS_TOKEN` of a joined step in a job with `environment: tailnet`, and MUST keep rejecting every other secret name except `BWS_ACCESS_TOKEN`.
- **FR-016**: For each joined job, `tests/repo.sh` MUST fail, including on a form it cannot parse, unless:
  1. the `if:` is the line in FR-002, and the workflow has no `pull_request` trigger;
  2. the job declares `environment: tailnet`;
  3. it does not run on a self-hosted runner;
  4. every `dilu-env` step has a non-empty `DILU_KEYS`;
  5. the cleanup step, with the exact text, follows each joined step directly;
  6. its only steps are an optional SHA-pinned checkout, `dilu-env` steps and cleanup steps, and no `run:` text installs a dependency (`npm`, `npx`, `yarn`, `pnpm`, `pip`, `pip3`, `apt`);
  7. a job with the TUN options holds exactly one joined step.
- **FR-017**: The word list in rule 6 is a reminder. The constitution MUST say that review, not the list, stops other installers.
- **FR-018**: The README MUST cover what the check reports, how to run it, where to read the output, the owner setup, the revocation and rollback steps from the dilu README, and the risks below. No tracked file or commit MAY hold an address, tailnet name, account or other identifier.

### Key Entities

- **Joined job**: a job that sets `DILU_TAILNET`, names `TAILNET_BWS_ACCESS_TOKEN` or declares `environment: tailnet`.
- **Health field**: a name, a value pattern and whether the run requires it.

## Acceptance Criteria

"Static" checks run in `tests/repo.sh` on text. "Script" checks run in `tests/opi-health.sh` in `dilu-runner`, with device commands and `dilu-ssh` stubbed by bash. "Live" checks need the Pi and run by dispatch after merge.

| ID | Criterion | Test |
|---|---|---|
| AC-001 | WHEN the owner dispatches the workflow from `main` with the Pi online, THE SYSTEM SHALL join in TUN mode, print all six fields and end green | Live |
| AC-002 | WHEN the workflow is dispatched from another ref, THE SYSTEM SHALL start no step and load no secret | Static: `if:`. Live |
| AC-003 | WHEN the join fails, THE SYSTEM SHALL not attempt a login and SHALL end red | Dilu's AC 7; static: the login sits inside the joined step |
| AC-004 | WHEN the Pi is offline or the ACL denies the port, THE SYSTEM SHALL end red within 5 minutes and print no address | Live |
| AC-005 | WHEN the password is wrong, THE SYSTEM SHALL call `dilu-ssh` once, end red and print neither password nor user | Script; live |
| AC-006 | WHEN `OPI_TAILSCALE_IP` falls outside `100.64.0.0/10`, or the user or port fails FR-006, THE SYSTEM SHALL exit non-zero before calling `dilu-ssh` and name the key | Script, including both edges of the range and ports 0, 1, 65535 and 65536 |
| AC-007 | WHEN `OPI_SSH_PORT` is absent or empty, THE SYSTEM SHALL use port 22 | Script |
| AC-008 | WHEN a device command fails, is missing or returns unexpected text, THE SYSTEM SHALL report that field as `unavailable` | Script, one case per field, with 80 and 81 character values |
| AC-009 | WHEN a required field is `unavailable` or a field line is missing, THE SYSTEM SHALL end red and name the field; WHEN only `containers` or `tailscale` is `unavailable`, THE SYSTEM SHALL end green | Script |
| AC-010 | WHEN the device returns a banner, host name, address, email, duplicate field or stderr text, THE SYSTEM SHALL print none of it | Script with sentinel values |
| AC-011 | WHEN the script runs, THE SYSTEM SHALL call only read commands and write no file | Script: the stubs record each call against an allow list. Static: no `sudo`, no output redirection to a file |
| AC-012 | WHEN the owner cancels a run during the login, THE SYSTEM SHALL leave no `tag:ci` device in the admin console | Live, once |
| AC-013 | WHEN a joined job breaks any of the seven rules in FR-016, THE SYSTEM SHALL fail `tests/repo.sh` and name the rule | Static: one broken fixture per rule, plus `pull_request` |
| AC-014 | WHEN any workflow reads `TAILNET_BWS_ACCESS_TOKEN` outside a joined step, or reads a third secret name, THE SYSTEM SHALL fail `tests/repo.sh` | Static: fixtures |
| AC-015 | WHEN `tests/repo.sh` and `tests/public.sh` run on the change, THE SYSTEM SHALL pass, with one `dilu-runner` digest across the repository and existing jobs unjoined | CI |
| AC-016 | WHEN the `dilu-ssh` or remote script exit status is non-zero, THE SYSTEM SHALL fail the step even if every field line arrived | Script |

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: The first dispatch after setup reports all six fields in under 3 minutes.
- **SC-002**: In the 30 days after merge the owner starts at least 4 runs, and at least 90% of runs started with the Pi online end green. Fewer than 4 runs means the workflow did not earn its place; remove it, its token and its environment.
- **SC-003**: A manual read of console and Loki output for the first 10 runs finds zero values from the list in FR-012.
- **SC-004**: No `tag:ci` device remains 2 hours after any of those runs.
- **SC-005**: A before-and-after look at the Pi on the first run shows the same containers, services and packages.

## Owner setup

Do all of this, and dilu's own owner setup, before the merge.

1. **Tailscale**: add `tag:ci` to `tagOwners` and to the existing OAuth client, which needs the `auth_keys` write scope. Grant `tag:ci` the Pi's tailnet IP on `tcp:22` and nothing wider. Remove or narrow each rule whose source is `*`. Keep Tailnet Lock off.
2. **Pi**: check that sshd accepts the password of `OPI_SSH_USER`. Use an account without `sudo` if you can. The `containers` field needs Docker access, which is equal to root; leave it `unavailable` if you do not want that. Turn off node key expiry for the Pi, or it drops off the tailnet when the key expires.
3. **Bitwarden**: create a machine account for CI that no other workflow uses. Give it read access to the projects that hold `TAILSCALE_OAUTH_CLIENT_SECRET`, the `OPI_` keys and the three `DILU_LOKI_` keys, and to no project with `DOCKERHUB_TOKEN` or the VM's credentials.
4. **GitHub**: create the environment `tailnet` with deployment branches limited to `main`, then store the account's token there as `TAILNET_BWS_ACCESS_TOKEN`, never as a repository secret. GitHub creates a missing environment with no protection, so do this first. Check that `main` is the one entry: `gh api repos/<owner>/<repo>/environments/tailnet/deployment-branch-policies`.

## Out of scope

- Any script that changes the device, a second script, a script picker or free command input.
- Scheduled runs, alerts, notifications, job summaries, artifacts or history of values.
- Thresholds, unless the owner asks for them (FR-009).
- SSH keys, Tailscale SSH and a second device.
- Changes to `infrastructure-tools` or to its Orange Pi workflow.
- Changes to the GCP VM scripts, beyond the shared image digest.
- Building `dilu-ssh` or the tailnet join, which belong to dilu.

## Assumptions

- `dilu-ssh` forwards standard input to the remote command, as `dilu-gcp-ssh` does, returns the remote exit status, gives up on a connection that does not open, and never prints the password. The given interface names none of these. Confirm them with dilu before planning.
- The Pi runs Linux with bash and a `timeout` command.
- With the Loki keys readable, `dilu-env` sends the step output to Grafana Loki and the Actions page shows the status lines. The owner reads the fields in Loki by run id. FR-011 keeps the output safe on the console too.
- `OPI_TAILSCALE_IP` is the Pi's own tailnet address, not a LAN address behind a subnet router, since the join accepts no routes.
- Feature number 021 is the one the owner chose.

## Dependencies

- Dilu's tailnet join and `dilu-ssh`, merged and published, with dilu's live tailnet checks passing.
- The owner setup above.

## Risks

- **The secret reaches further than the ACL.** The reused OAuth client can create devices with each tag it holds, including the GCP VM's. A leak from this job therefore reaches what those tags reach.
- **The job runs as root** to get TUN mode. Code in it can read the token and the key. One job, no installs and one third-party action limit this.
- **The tests are text checks.** A branch can edit both workflow and test. The `main`-only environment policy is the control that holds.
- **Password SSH** gives CI whatever the account can do. Read-only is a property of the script, not of the account.
- **The new image reaches the GCP jobs** through the shared digest. A fault in it breaks them too; re-pin the previous digest, after following dilu's rollback order.
- **`dilu-ssh` does not exist yet.** An interface or behaviour change there changes this spec.
- **A public run history** shows when the check ran and whether the Pi answered, and the fields are visible to whoever can read the Loki account.
