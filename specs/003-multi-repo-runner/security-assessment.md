# Security assessment: feature 003

Scope: what the redesign changes about trust, credentials and exposure. The first section summarises the security findings against commit 4050c70, the second maps them to the redesign, the third weighs the token change the redesign forces. No separate reviewer wrote this file; the planner wrote it from the coordinator's summary of the reviews and the code.

## Findings against commit 4050c70

| ID | Finding | Severity |
|----|---------|----------|
| S1 | Reap and lock identified a Worker by the name `Runner.Worker`; any job could copy `bash` to that name | Blocker |
| S2 | A lock file in a job-writable tmpfs let any job wedge every repository | Blocker |
| S3 | The risk text said a shared uid "affects only availability"; stolen credentials let a job in A receive B's jobs and secrets, and removing the state did not revoke them | Blocker |
| S4 | Repository validation checked privacy only: a fork, a repository of another owner, or a name with a leading dot or dash passed | Major |
| S5 | Migration used `CAP_DAC_READ_SEARCH` and trusted legacy files; symlinks and paths were not refused | Major |
| S6 | The list syntax allowed stray spaces and CR; the PAT scope (only the listed repositories) was not required | Major |
| S7 | Masking missed the original-case entries of `GH_RUNNER_REPO` | Major |
| S8 | Test knobs came from the environment, which jobs control, and hooks run with the job's environment | Major |
| S9 | State could be left half-migrated or inconsistent without detection | Major |

## How the plan answers each finding

| Finding | Answer | Where |
|---------|--------|-------|
| S1 identity | There is no lock and no multi-Worker reap. The supervisor counts a Worker only when its parent is the listener it started and its executable is `/home/runner/bin/Runner.Worker` (`readlink /proc/<pid>/exe`). A job cannot become a child of the listener and cannot change an executable path, so it cannot fake a Worker to stop the rotation. `reap.sh` keeps the supervisor because it keeps its own ancestors (checked by a fake-tree test and a smoke case). | FR-306, FR-309; AC-306, AC-309; I7, I9 |
| S2 lock | Removed with the design. The supervisor's state (backoff table, timers) lives in the supervisor's memory, not in a file a job can write. The only job-writable control surface left is `/run/gh`, which holds three symlinks: see S3. | plan Architecture decision |
| S3 R1 | Rewritten in plan R1: no "availability only". The statement is that a job in A can read B's credentials in `/state/<slug>/` (same uid) and impersonate B's runner, receive B's jobs and secrets, and that removing B's state from the VM does not revoke the stolen credentials, which stay valid until the runner entry is deleted in GitHub. Required for listing a repository: private; the same writer set on all listed repositories; actions pinned by commit SHA; workflows from fork pull requests off; the same owner. Compromise procedure: delete every runner entry in GitHub, stop the container and delete the state volume (including the 002 files), rotate the PAT, recreate the container and let CI re-register. | plan R1; FR-323; AC-321 |
| S4 validation | Each repository must have `owner.login` equal to `GITHUB_REPOSITORY_OWNER` (case-insensitive), `"private": true` and `"fork": false`, and must not be the infra repository. Name parts must start with an alphanumeric character, which also rules out `.` and `..`. | FR-301, FR-302, FR-303; AC-301, AC-302 |
| S5 migration | No new capability. A reader container (`--user 10001 --network none`, `/state` read-only, `tar` only) streams the three legacy files to a writer container (`--user 0 --cap-drop ALL --cap-add CHOWN --network none`). The writer buffers at most 256 KiB, lists the tar and refuses anything but exactly the three names as regular files (no symlink, no hard link, no `..`, no absolute path), extracts with `--no-same-owner` into a fresh staging directory, checks that the `.runner` URL names a listed repository, then chmod 0400, chown 10001 and renames into place. Cleanup uses `rm -rf --`. The legacy files are not modified. | FR-312; AC-312 |
| S6 syntax, PAT | The whole value must match `^R( R)?$` (one space, no CR, no tab, no leading or trailing space). The PAT must be a fine-grained token with "Only select repositories" set to exactly the listed repositories and a life of at most 90 days. This is a documented owner step (T324) and the helper warns, without failing, when `GET /user/repos` shows more repositories than are listed. That check is unverified (U6), so it never blocks a run. | FR-301, FR-323; AC-301, AC-321 |
| S7 masking | CI masks each original-case entry of `GH_RUNNER_REPO`, each normalised repository and each token, before first use. Nothing is written to `GITHUB_ENV`, `GITHUB_OUTPUT` or the job summary; a test pins this. | FR-320; AC-320 |
| S8 knobs | Test overrides are honoured only when `GH_TEST=1`; image scripts also need a `.test-mode` file beside them, which the image does not contain (explicit `COPY` list, `.dockerignore`, a text test). A job that sets `GH_TEST=1` in a workflow still gets the production behaviour. No workflow sets `GH_TEST`; a test asserts it. A smoke case runs a hook with the knobs set and shows nothing changes. | FR-321; AC-325; I14 |
| S9 consistency | `state_ok` checks a directory of exactly three regular, non-symlink files, mode 400, owner 10001, whose `.runner` URL names the slug's repository. It runs after `register`, in a read-only probe by `runner.sh`, and again in `run` for each slug before each visit. `register` replaces a state by staging, renaming the old one aside, renaming the new one in, then deleting the old one, so a crash leaves old, new or none. | FR-304, FR-311; AC-304, AC-311 |

## Token minting: all repositories each run, against 002's "only when offline"

002 requested a registration token only when the runner was offline, and so exposed one only when it was needed. With rotation, the runner for the other repository is always offline, so "offline" no longer means "needs registration". The recommended design mints a token for every listed repository on every `vm-setup` run and lets the VM use only the ones it needs.

| | 002 (online-based) | 003 (all repositories every run) |
|--|--------------------|----------------------------------|
| Tokens minted per run | 0 when converged, else 1 | N (at most 2) |
| Where they exist | CI memory, SSH stdin, VM process memory | the same |
| Lifetime | one hour | one hour |
| Scope | one repository, registration only | one repository each, registration only |
| Written to disk | never | never |
| Logged | masked | masked, each one, before first use |
| Use of an unused token | n/a | none; the VM drops it. It expires in an hour |
| Cost of exposure if leaked | register a runner for that repository within the hour | the same, for at most two repositories |
| Needs CI to know VM state | no (used GitHub's online flag) | no (the `force` flag uses GitHub's runner list: no entry means stale) |

The increase is one extra unused one-hour, repository-scoped, registration-only token per run, handled exactly like the existing one. A leaked token lets an attacker register a runner in a repository for an hour, which needs the repository's Administration permission anyway through the same PAT that CI already holds. The alternative (a first SSH session to read which states exist, then mint only the needed tokens) removes the extra token at the price of another session, a read channel from the VM and more protocol. Rejected for Principle IV. A cheaper hardening already included: the `force` flag, which keeps the 002 self-heal (a runner entry GitHub deleted after 14 days offline) without re-registering on every run, so a working runner's credentials are not invalidated by a needless `--replace`.

## Other security facts introduced by the redesign

- **One root, three symlinks.** `/home/runner/.runner*` point to `/run/gh/*`, a 1 MiB tmpfs the job can write (same uid). A job can repoint the links to another repository's files, which it can already read. No new capability results. The supervisor repoints before every visit and checks `state_ok`.
- **Install tree.** Unchanged from 002: root-owned, no group or other write; the listener's heap limit is baked into its own `runtimeconfig.json` at build time, not set through the environment, so jobs do not inherit it.
- **Capabilities.** The runner container keeps `--cap-drop ALL`. `register` keeps `CAP_CHOWN`. `migrate` uses the same and no network. The read-only probe and the tar reader run as uid 10001 with `/state` read-only.
- **Firewall.** The tailscale CGNAT range and, where possible, the tailscale ULA range are rejected from `docker0`, so a hostile job cannot reach tailnet peers through the host. The isolation check tries the tailscale resolver address.
- **OOM priority.** `--oom-score-adj 1000` makes the runner the first process the kernel kills, protecting feiyi from a runaway job. It is also a small availability lever for a job: a job that allocates memory kills the runner, not feiyi.
- **Repository names.** Derived secrets (FR-002 of 002): masked in CI, absent from fd 3 and every message, present only in `docker inspect`, process arguments and `/state` directory names on the VM, which root and the owner reach. A job can read them in the container's process list; a job already runs inside a runner registered to them.
- **Daily online-only run.** It has the PAT in memory and no SSH, no token minting. It needs no extra permission.

## Residual risks

- R1 (plan.md) stays the main risk. Isolation between the listed repositories does not exist. The same-writers rule is a policy the owner keeps, not something the VM enforces.
- A leaked PAT reaches both repositories until it is revoked. Keep it to the listed repositories and 90 days.
- The stop race can cancel a job (plan R-B). It costs a re-run, not data.
- U6 (the PAT-reach check) is unverified and advisory.
