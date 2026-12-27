# Implementation Plan: One runner container for several private repositories

**Branch**: `003-multi-repo-runner` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

**Background**: [specs/002-vm-gh-runner](../002-vm-gh-runner/plan.md). Read it first; this plan only states what changes.

## Summary

One container, up to three `Runner.Listener` processes, one per repository. Each listener runs from its own slot root, `/home/runner/slots/<i>/`, whose `bin` files are hard links of the shared `bin`, so the .NET host finds a different root for each. Credentials sit in `/state/<slug>/`. A lock file on a tmpfs, taken by the job-started hook and released by the job-completed hook, lets one job run at a time. The entrypoint supervises the listeners in a bash loop and exits non-zero when one dies. CI fetches one registration token per offline repository and sends the list over the existing SSH stdin stream.

## Technical Context

| Item | Value |
|------|-------|
| Languages | bash (5.x in the runner image, static 5.3 in dilu-runner), a Dockerfile, GitHub Actions YAML |
| Runner | actions/runner v2.339.1, .NET 8, pinned by checksum in the Dockerfile |
| VM | e2-micro, 1 GB RAM, COS; container `--memory 512m --memory-swap 512m` (no container swap), `--cpus 1` |
| Tests | `tests/*.sh` in dilu-runner (no coreutils); `images/gh-runner/smoke.sh` in the image workflow (Docker, coreutils, `flock`) |
| Limits | 1 to 3 repositories; wait for the lock at most 900 s; image ceilings in `smoke.sh` |
| Constraint | The dev machine has 1 GB: nothing in this plan is built or run there; engineers use `bash -n` and let CI run the suites |

## Constitution Check

| Principle | Result |
|-----------|--------|
| I dilu-runner by default | Scripts under `scripts/ci` and `tests/` use builtins only. Image scripts run in the runner image, which has coreutils and `flock` (util-linux is essential in Debian); the plan says so in Complexity Tracking. |
| II One CI secret | No new secret. `GH_RUNNER_REPO` stays a Bitwarden value with a new shape. |
| III Nothing private in logs | Repository names are derived secrets (FR-002 of 002). They are masked in CI and never printed; messages use positions. |
| IV Simplicity | A bash loop, a lock file, `+` in a slug. No process manager. Complexity Tracking lists the three additions that need a reason. |
| V Tested changes | Every AC maps to a test (spec.md). Cases that need Docker sit in `smoke.sh` with a `tests/image.sh` check that the case exists, as 002 did for AC-010 and AC-016. |
| VI Public repository | Placeholders only (`owner/repo-a`). No real name enters a file. |
| VII Lean runs | No new job. One extra API round trip per repository. Image growth is near zero because of hard links. |

## Complexity Tracking

| Addition | Why | Simpler option rejected |
|----------|-----|------------------------|
| Hard-linked `bin` per slot, built in the Dockerfile | The .NET host resolves symlinks (research below), so a symlinked `bin` gives every listener the same root | Copy `bin` per slot: +84.8 MB unpacked per slot (measured from the tarball listing), over the ceiling. Symlinks: do not work. |
| `flock` guard around the lock file | Two waiters can both see a dead owner and both take over; a plain `rm` then `ln` races | Plain atomic create: cannot take over a stale lock safely |
| `reap.sh` keeps other Workers' trees | A second job's Worker is live while it waits for the lock | Keep only own chain (002): kills the waiting Worker |
| `CAP_DAC_READ_SEARCH` on the one-shot migrate container | Root without it cannot read 0400 files owned by uid 10001 | Hard link or `mv` of legacy files: needs `CAP_FOWNER` or breaks rollback |

## Research: how does the runner find its root?

**Question.** Does runner v2.339.1 find its root directory in a way that follows directory symlinks, so that `roots/<slug>/bin -> /home/runner/bin` gives each listener its own root?

**Answer: no.** A symlinked `bin` leaves every listener with the shared root. The chain:

1. `HostContext.GetDirectory(WellKnownDirectory.Bin)` is `Path.GetDirectoryName(Assembly.GetEntryAssembly().Location)`, and `Root` is the parent of `Bin` (`src/Runner.Common/HostContext.cs` at tag v2.339.1, lines 377 to 394). `.runner`, `.credentials`, `_work`, `_diag` and `externals` are all joined onto `Root` (same file; `ConfigurationStore.cs` lines 207 to 219; `HostContext.cs` line 140 for `_diag`). The runner does not use `AppContext.BaseDirectory` for this.
2. The entry assembly's location comes from the native apphost `bin/Runner.Listener`. In the apphost's `exe_start` (`src/native/corehost/corehost.cpp`, dotnet/runtime v8.0.0, lines 105 to 140) the executable path is passed through `pal::realpath` (POSIX `realpath(3)`), and `app_root` is the directory of that resolved path. `realpath` follows every symlink in the path, including a symlinked directory.
3. So `roots/<slug>/bin/Runner.Listener` resolves to `/home/runner/bin/Runner.Listener`, the dll location is `/home/runner/bin/Runner.Listener.dll`, and the root is `/home/runner`. The same applies to `Runner.Worker`, which is another apphost started from `Bin`.

A hard link is not a symlink: `realpath` returns the path used to reach the link, so each slot's root is its own directory. The tarball has 282 files in `bin` (84.8 MB) and 5,894 entries in `externals` (336.8 MB). `externals` is only joined as a path (`Root/externals/node24/bin/node`), so a symlink to it is fine.

**Sources.** `https://github.com/actions/runner/blob/v2.339.1/src/Runner.Common/HostContext.cs`, `.../ConfigurationStore.cs`, `.../Runner.Listener/Program.cs` line 89; `https://github.com/dotnet/runtime/blob/v8.0.0/src/native/corehost/corehost.cpp`; `https://github.com/dotnet/runtime/blob/v8.0.0/src/native/corehost/hostmisc/pal.unix.cpp` (`get_own_executable_path` reads `/proc/self/exe`). Tarball listing: `actions-runner-linux-x64-2.339.1.tar.gz` (142,750,439 bytes compressed), streamed and listed, not unpacked.

**Not verified.** The sources are those of runtime 8.0.0; the runner bundles a later 8.0.x. The `realpath` call has been in that file since .NET Core 3, so this is low risk, but only the smoke case (S1) proves it for the shipped binary. A second unverified point: that `docker build` (`COPY --from`) and the registry round trip keep hard links. The smoke case checks link counts, and the compressed ceiling would fail if they were copied.

**Fallbacks, in order, if S1 fails.**
- F1 (hard links lost in the build): build `slots/` in the `fetch` stage as now, but copy it into the final stage with a separate `COPY --from=fetch --link` and check the link count again. Doing the `cp -al` in the final stage is no option: linking a file from a lower layer copies it up, which duplicates the data. If the count is still 1, go to F2.
- F2 (partial copy): per slot, real copies of the apphosts (`Runner.Listener`, `Runner.Worker`) and the managed `Runner.*.dll`, `Sdk.dll`, `*.deps.json`, `*.runtimeconfig.json` (a few MB), and symlinks to everything else. Costs about 5 MB per slot. Relies on coreclr not resolving symlinks when it loads the assembly, which the same smoke case proves or disproves.
- F3 (neither works): copy the F2 set into a tmpfs at start-up (`/run/gh/<i>/bin`, noexec off), about 5 MB each of memory. Needs `exec` on that tmpfs, which weakens the mount; use only if F1 and F2 fail, and record it in Complexity Tracking.

No step after S1 may start before the smoke case is green in the pull request's image workflow.

## Architecture decision

**Chosen.** One container, `Runner.Listener` per slug, each from `/home/runner/slots/<i>/` with a hard-linked `bin`. Slot `i` is the index of the slug in the sorted list. The slot's `.runner` files, `_work` and `_diag` are symlinks the image bakes in; their targets under `/run/gh/<i>/` (credentials) are created by the entrypoint at start. A lock file serialises jobs. The container receives its slugs as arguments, so what runs is what `runner.sh` decided, not what the state volume happens to hold.

**Alternatives rejected.**

| Alternative | Why not |
|-------------|---------|
| One container per repository | Fixed by the owner: doubles idle memory |
| Organisation-level runner | Fixed by the owner |
| Root directories of symlinks to a shared `bin` (the lead's default) | The apphost resolves symlinks; every listener gets the shared root (research above) |
| A full copy of `bin` per slot | +84.8 MB unpacked and about +50 MB compressed per slot; over the ceilings |
| Roots keyed by slug | The image bakes the symlinks, so it cannot know slugs; a slot number can be baked, and the slug stays in the state path |
| Entrypoint enumerates `/state/*/` | A removed repository's state would still start a listener until pruned, and pruning before health breaks rollback. Arguments are explicit. |
| `flock` held by a long-lived holder process as the job lock | The holder dies with the hook's process group or is killed by `reap.sh`; the lock must outlive the hook |
| Lock directory with `mkdir` | No atomic way to write the owner pid with it, so a reader sees an ownerless lock |
| `runner.sh` deregisters removed repositories through the API | The removed repository is no longer in the list CI reads, and the VM must not hold the PAT. Manual removal, and GitHub removes a runner that has been offline for 14 days |
| A process manager (s6, supervisord) | Fixed by the owner: bash loop |
| Per-listener restart without restarting the container | Fixed by the owner: any exit restarts the container |

## Decisions that differ from the lead's defaults

| Default | What the plan does | Why |
|---------|--------------------|-----|
| Roots `/home/runner/roots/<slug>` with symlinks to `bin` | Roots `/home/runner/slots/<i>`, `bin` hard-linked at build time | Symlinks do not work (research). Slugs are unknown at build time, slot numbers are not. |
| State `/state/<slug>/` with slug "from the repo name" | `owner+name`, lower case | `+` is outside the repository character class, so no two repositories collide; GitHub names are case-insensitive |
| Migrate or re-register | Migrate (copy), no re-registration | The `.runner` file names the repository (`gitHubUrl`); a copy needs only `CAP_DAC_READ_SEARCH` |
| Entrypoint finds listeners from state | Entrypoint takes slugs as arguments | Order of prune and rollback (above) |
| reap keeps every Listener and ancestors | Also keeps every process inside any other Worker | The "no other Worker is live" assumption fails: a Worker is spawned before its job-started hook runs, so a waiting job's Worker (and one still downloading actions) is live while another job completes |
| Deregister removed repositories if cheap | Not done | See rejected table |
| Bump `BOOT_REV` as needed | `BOOT_REV` stays 4; `CONFIG_REV` 2 to 3 | `boot.sh` knows nothing about repositories and starts `gh-runner` by name |
| Wait bounded below 20 minutes | 900 s | The wait counts against the waiting job's own timeout (unverified for pre-job hooks); 15 minutes leaves a 5-minute margin on a 20-minute job |

## Project Structure

### Documentation

```text
specs/003-multi-repo-runner/
  spec.md
  plan.md
  tasks.md
```

### Source code

```text
images/gh-runner/Dockerfile            changed: slots, symlinks, no legacy /state links, /run/gh mount point
images/gh-runner/slots.sh              new: slug and slot helpers, sourced by the entrypoint and the smoke test
images/gh-runner/entrypoint.sh         changed: run <slug>..., register, migrate; supervisor
images/gh-runner/lock.sh               new: acquire, release, reset
images/gh-runner/reap.sh               changed: protect other Workers and all Listeners
images/gh-runner/clean.sh              changed: per slot; "all" mode
images/gh-runner/hooks/job-started.sh  changed: probe, lock, reap, clean
images/gh-runner/hooks/job-completed.sh changed: reap, clean, release
images/gh-runner/smoke.sh              changed: new cases
scripts/ci/gh-runner-api.sh            changed: repos, token, online per repository
scripts/vm/runner.sh                   changed: list, per-repo registration, migrate, prune, label, health
scripts/vm/boot.sh                     unchanged
.github/workflows/ci.yml               changed: vm-setup run block
tests/image.sh tests/runner-api.sh tests/vm-runner.sh tests/vm-setup.sh tests/repo.sh   changed
README.md, specs/002-vm-gh-runner/quickstart.md                                          changed
```

## Interfaces

### Image layout

```text
/home/runner/                         root-owned, go-w (as 002); config.sh and register run here
  bin/ externals/                     shared, real
  slots/<i>/                          i = 0,1,2; root-owned
    bin/                              hard links of /home/runner/bin (link count 4)
    externals -> /home/runner/externals
    _work  -> /home/runner/_work/slot<i>
    _diag  -> /home/runner/_diag/<i>
    .runner .credentials .credentials_rsaparams -> /run/gh/<i>/<same name>
/home/runner/_work                    work volume (as 002); HOME stays _work/_home
/home/runner/_diag                    tmpfs, uid 10001, 32m (was 16m)
/run/gh                               tmpfs, uid 10001, mode 0700, 1m, noexec, nosuid
  <i>/.runner ...                     symlinks to /state/<slug>/<name>, made by the entrypoint
  lock guard                          the lock file and its flock guard
/state/<slug>/                        root:root 0755; three files 0400 owned by 10001
```

The three symlinks the 002 image put in `/home/runner` are removed. `register` still runs `config.sh` in `/home/runner`, which removes stale files first (as 002 does).

### Slug and slot (`slots.sh`)

```text
slug_of REPO  : s=${REPO,,}; echo "${s/\//+}"        # REPO already matches the repo class
slug_ok SLUG  : ^[a-z0-9._-]{1,100}\+[a-z0-9._-]{1,100}$ and neither part is . or ..
slot of slug  : position in the slugs given on the command line after sorting with LC_ALL=C
max slots     : 3
```

### Entrypoint modes

| Mode | Input | Effect |
|------|-------|--------|
| `register` | stdin line 1 token, line 2 `owner/name` | As 002, but copies the three files into `/state/<slug>/` (directory created `root:root 0755`, files staged as `.new`, renamed when all three are staged). Exit 2 on bad input, 1 on failure. |
| `migrate` | stdin line 1: space-separated slugs wanted | If `/state/.runner` exists: read `gitHubUrl`, derive the slug; if wanted, copy the three files into `/state/<slug>/` with the same staging; print `migrated` or `skipped`. Never deletes. Needs root with `CAP_CHOWN` and `CAP_DAC_READ_SEARCH`. |
| `run SLUG...` | 1 to 3 slugs | Validate (exit 2), probe (exit 1), require `/state/<slug>/.runner` (exit 78), `lock.sh reset`, `clean.sh all`, prepare slots, start listeners, verify exe, supervise. |

Other modes exit 2. Nothing arrives in the environment; a bad value is never echoed.

Supervisor, in outline:

```text
for each slot i: ( cd /home/runner/slots/i && GH_RUNNER_SLOT=i exec /home/runner/slots/i/bin/Runner.Listener run ) &
trap: stopping=1; kill -TERM listeners
verify: readlink /proc/<pid>/exe == /home/runner/slots/<i>/bin/Runner.Listener, else kill all, exit 1
wait -n; if stopping: wait; exit 143
otherwise: kill -TERM the others, wait, exit 1
```

### `lock.sh` (`acquire`, `release`, `reset`)

Variables, for tests only: `GH_LOCK_DIR` (default `/run/gh`), `GH_LOCK_WAIT` (900), `GH_LOCK_POLL` (2), `GH_PROC_DIR`, `GH_LOCK_OWNER_NAME` (`Runner.Worker`).

- Owner pid: the nearest ancestor of the script whose `Name` in `/proc/<pid>/status` equals the owner name. None found: exit 1 (fails closed).
- `acquire`: loop until the deadline. Inside `flock -w 30` on `$GH_LOCK_DIR/guard`: read `$GH_LOCK_DIR/lock`; if missing, or its pid is not a live (not zombie) process with the owner name, or the pid is the caller's own owner pid, write `<pid> <slot>` to `lock.tmp` and `mv -f` it to `lock`, return 0. Otherwise leave the guard, `sleep $GH_LOCK_POLL`. At the deadline print `gh-runner: another repository's job held the runner for 900 s` and exit 1.
- `release`: inside the guard, remove `lock` only when it names the caller's owner pid.
- `reset`: remove `lock`, `lock.tmp`; used at container start.
- The slot comes from `GH_RUNNER_SLOT` (`^[0-2]$`, else exit 1).

### `reap.sh`

Keep set (all re-evaluated at every scan, because a freeze pass can see new processes):
1. 002: itself, its ancestors, PID 1.
2. Every process named `Runner.Listener`, and its ancestors.
3. Every process that has an ancestor named `Runner.Worker` other than the Worker in its own ancestor chain, and that Worker.

Everything else of the runner's uid is stopped, then killed, as in 002. `kill-listener` still kills only its own listener on failure.

### `clean.sh`

`GH_CLEAN_WORK` defaults to `/home/runner/_work/slot${GH_RUNNER_SLOT}`; `GH_RUNNER_SLOT` missing or invalid and no override: exit 1. `GH_CLEAN_HOME` defaults to `/home/runner/_work/_home` (HOME no longer sits inside the slot's work). New mode `all` (container start): for every `slot*` directory of the volume run the 002 full wipe on it; remove every other top-level entry of the volume except `_home` (the 002 layout's leftovers); empty `/tmp`; recreate `_home` 0700.

### Hooks

```text
job-started:   probe || exit 1 ; lock.sh acquire || exit 1 ; reap.sh || { lock.sh release; exit 1; } ;
               clean.sh start (status 1 -> release, exit 1; status 2 tolerated)
job-completed: reap.sh kill-listener || true ; clean.sh || true ; lock.sh release || true ; exit 0
```

A Worker that dies without running job-completed leaves a lock whose owner is dead, which the next `acquire` takes over.

### CI helper `scripts/ci/gh-runner-api.sh`

| Mode | Output | Notes |
|------|--------|-------|
| `repos` | one line, the normalised list | Needs no PAT; validates FR-301; exit 2 on failure |
| `token` | one line, tokens separated by single spaces, `-` for an online repository, same order as `repos` | Per repository: repo check (private, not infra), runner list, token POST when offline. Exit codes as 002; messages add `repository i of n`. The version check runs once, after the loop. |
| `online` | nothing | 24 polls, 5 s apart; each poll lists every repository; exit 24 when any is offline after the last poll |

Input is `GH_RUNNER_REPO` (the list) and `GH_RUNNER_PAT`, as before. Output never contains a name.

### CI step (`ci.yml`, job `vm-setup`, same two steps)

```text
pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT
repos=$(scripts/ci/gh-runner-api.sh repos)                     # no PAT needed
for r in $repos; do echo "::add-mask::$r"; done
vrc=0; tok=$(GH_RUNNER_PAT=$pat GH_RUNNER_REPO=$repos scripts/ci/gh-runner-api.sh token) || vrc=$?
((vrc == 0 || vrc == 27)) || exit "$vrc"
for t in $tok; do [[ $t == - ]] || echo "::add-mask::$t"; done
dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh
printf '%s\n%s\n%s\n' "$tok" "$repos" "$(<scripts/vm/runner.sh)" | dilu-gcp-ssh --command '... export RUNNER_REG_TOKENS=$t RUNNER_REPOS=$r ...'
GH_RUNNER_PAT=$pat GH_RUNNER_REPO=$repos scripts/ci/gh-runner-api.sh online
exit "$vrc"
```

The wire format is the 002 format with lists in the two lines. `DILU_KEYS` does not change. The session timeouts (840, 900) do not change.

### `scripts/vm/runner.sh`

Inputs `RUNNER_REG_TOKENS` and `RUNNER_REPOS`, unset at once. Validation (exit 2, before any change): repos 1 to 3, class and `.`/`..` checks, no duplicate after lower-casing, token count equals repo count, each token `-` or the 002 token class. `-` is outside the token class's length range, so it cannot be mistaken for a token.

Step order (002 steps keep their names and behaviour; new or changed ones in bold):

1. docker, **input** (list checks), recover, swap, sysctl, firewall, boot, journal, image, volumes (unchanged).
2. **migrate**: when `/state/.runner` exists, one container (`--network none --memory 128m --pids-limit 64 --user 0 --cap-drop ALL --cap-add CHOWN --cap-add DAC_READ_SEARCH --security-opt no-new-privileges`, state volume rw) runs `migrate` with the slugs on stdin. Prints `migrate changed` or `unchanged`.
3. **register**: for each repository with a token: first time only, `wait_idle` and stop the running container (`phase=1`); then `printf '%s\n%s\n' token repo | docker run ... register` (as 002, one container per repository, 60 s timeout). For each repository without a token, `/state/<slug>/.runner` must exist or the run fails with `not registered and no token`, naming the position.
4. **container**: as 002, with `CONFIG_REV=3`, the label `io.gh-runner.repos=<slugs joined by space>` compared with the desired one, the args `run <slugs>`, `--tmpfs /run/gh:rw,noexec,nosuid,size=1m,uid=10001,mode=0700`, `--tmpfs /home/runner/_diag:rw,nosuid,size=32m,uid=10001`. Memory flags unchanged.
5. isolation (unchanged), **health**: `docker top` lists the count of `Runner.Listener` processes; equal to the repository count, else the container is rolled back (`fail_container`). Then `say "mem <MiB> MiB"` from `docker stats --no-stream` under `timeout 30`.
6. **legacy and prune** (after health, after the old container is removed): one throwaway root container with no capabilities removes the three legacy top-level files, and every `/state` directory whose name matches the slug class and is not wanted. Failure here prints `state cleanup failed` and does not fail the run.
7. prune (images), df (unchanged).

All `say` lines name repositories by position. `BOOT_REV_EXPECTED` stays 4.

### Compatibility

- A single value in `GH_RUNNER_REPO` produces a one-element list; the helper's `token` line is one token or `-`, and the 002 wire format is unchanged.
- First run on a VM with the 002 container: `CONFIG_REV` differs, so the container is replaced; the state is migrated by copy before; the 002 container is restored by `restore_old` on failure with its files intact.

## Implementation steps

PR-A is S1 and S2 (image). PR-B is S3 to S7 (CI and VM) and needs the digest the image publish produces. PR-A merges first.

| Step | What | Depends on | Parallel with |
|------|------|-----------|---------------|
| S1 | Slots in the image and the `root-resolution` smoke case (feasibility gate) | none | S3 |
| S2a | `lock.sh`, hooks | S1 (paths) | S2b, S2c |
| S2b | `reap.sh` | S1 | S2a, S2c |
| S2c | `clean.sh` | S1 | S2a, S2b |
| S2d | `entrypoint.sh`, `slots.sh` | S1 | S2a to S2c, then integrate |
| S3 | `gh-runner-api.sh` and `tests/runner-api.sh` | none | S1, S2 |
| S4 | `runner.sh` and `tests/vm-runner.sh` | S2d interface (arguments, labels); placeholder digest | S3 |
| S5 | `ci.yml` and `tests/vm-setup.sh`, `tests/repo.sh` | S3, S4 | none |
| S6 | Digest bump | PR-A merged and published | none |
| S7 | Docs (README, 002 quickstart) | S4 | S5 |
| S8 | Live proof (owner) | PR-B merged | none |

Every test is written before the code it checks (tasks.md).

### Engineer briefs

#### S1. Slots and the feasibility gate

**Goal.** Each slot has a real `bin`, hard-linked, and a smoke case proves each listener reports its own root.

**Files.** `images/gh-runner/Dockerfile`, `images/gh-runner/slots.sh` (new), `images/gh-runner/smoke.sh`, `tests/image.sh`.

**Do.**
1. In the `fetch` stage, in the same `RUN` as the extraction and after `chown`/`chmod`: for `i` in 0 1 2, `mkdir -p /runner/slots/$i`, `cp -al /runner/bin /runner/slots/$i/bin`, and create the symlinks of the layout above (`externals`, `_work`, `_diag`, the three credential names). Keep the `RUN` one layer.
2. In the final stage remove the three `/home/runner/.runner*` symlinks, `mkdir -p /state /run/gh /home/runner/_work /home/runner/_diag`, keep `chown 10001:10001 /home/runner/_work`. Copy `slots.sh` with the other scripts.
3. `slots.sh`: `slug_of`, `slug_ok`, `prepare_slot I SLUG` (mkdirs `/home/runner/_work/slot$I`, `/home/runner/_diag/$I`, `/run/gh/$I`; symlinks `/run/gh/$I/<name> -> /state/SLUG/<name>`). Function names only; sourced, no top-level effects.
4. `smoke.sh`: add case `root-resolution`. Fake state as in 002, now in `/state/example-owner+example-repo/`. With the production layout (`--read-only`, tmpfs `/tmp`, `/home/runner/_diag:uid=10001`, `/run/gh:uid=10001`, `-e ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1` is already in the image), source `slots.sh`, `prepare_slot` for slots 0 and 1, run `/home/runner/slots/$i/bin/Runner.Listener --version` and require the output to contain `Well known directory 'Root': '/home/runner/slots/$i'`. Control: `ln -s /home/runner/bin /tmp/ctl/bin` and run `/tmp/ctl/bin/Runner.Listener --version`; require the root in the output to be `/home/runner` (this proves the case can tell the two apart). Add case `slot-links`: `stat -c %h` of `bin/Runner.Listener`, `bin/Runner.Worker`, `bin/libcoreclr.so` is 4 for the shared copy and every slot copy; no file under `/home/runner/slots` is writable by uid 10001; the three credential symlinks of each slot point into `/run/gh/<i>/`.
5. Measure (record in the PR text): unpacked size and the `docker save | gzip` size before and after. If the unpacked figure grows by more than 5 MB the hard links were not kept: stop and apply fallback F1 then F2 (research above), keeping the same smoke cases.

**Acceptance.** AC-304 and AC-305 pass in the image workflow of the pull request. `tests/image.sh` fails when `smoke.sh` lacks either case title.

**Constraints.** No Docker on the dev machine. Do not change the base digests or the runner checksum. No file under 10001's write access except `_work`, `_diag`, `/tmp`, `/run/gh`.

#### S2a. Lock and hooks

**Goal.** One job at a time across slots, with stale takeover.

**Files.** `images/gh-runner/lock.sh` (new), `images/gh-runner/hooks/job-started.sh`, `images/gh-runner/hooks/job-completed.sh`, `images/gh-runner/Dockerfile` (copy `lock.sh`), `images/gh-runner/smoke.sh`, `tests/image.sh`.

**Do.** Implement `lock.sh` exactly as the interface above (coreutils and `flock` allowed; `set -uo pipefail`; never print the pid of anything but the owner check; no repository name appears here). Change the hooks to the order above. Smoke cases:
- `lock-wait`: with `GH_LOCK_DIR` on a tmpfs, a stub owner process named `Runner.Worker` (a copy of `bash` named so, living under `/tmp`, started with a sleep) holds the lock; a second acquirer with `GH_LOCK_WAIT=6 GH_LOCK_POLL=1` is still waiting after 3 s, and gets the lock within 2 s after the stub calls release; a third with `GH_LOCK_WAIT=3` exits 1 with the busy message.
- `lock-stale`: the lock names a pid that does not exist, then a live pid with another name; both are taken over. A live owner is not.
- `flock-present`: `command -v flock` succeeds in the image.
- `lock-race`: 8 acquirers start together on a stale lock; exactly one gets it in the first second (count successes with `GH_LOCK_WAIT=1`).
- `release` by a non-owner leaves the lock.

`tests/image.sh` (fake `/proc` via `GH_PROC_DIR`, stubbed `lock.sh`, `reap.sh`, `clean.sh`, `probe`): the hook order (AC-312), release on failure after acquire, exit 0 from job-completed whatever fails.

**Acceptance.** AC-307, AC-308, AC-312.

**Constraints.** The lock must live under `/run/gh`, never under `/tmp` (clean.sh empties `/tmp`). The wait is at most 900 s. A missing owner pid is a failure, not a skip.

#### S2b. `reap.sh`

**Goal.** Keep other Workers and all Listeners.

**Files.** `images/gh-runner/reap.sh`, `tests/image.sh` (and its fixtures under `tests/fixtures/gh-runner`), `images/gh-runner/smoke.sh`.

**Do.** Replace the one-time `keep` set with a function `kept PID` evaluated at each scan: static keep (self chain, PID 1, Listeners and their ancestors, computed once), or the pid has an ancestor named `Runner.Worker` that is not in the self chain. Walk ancestors by reading `status` (bounded to 64 steps). Keep using only builtins. Fixtures: Listener A, Worker A, hook, stray of A, orphan under PID 1, Listener B, Worker B with a child hook and sleep, Listener C idle. Expect: stray and orphan killed; B's whole tree, C and all Listeners kept. A process that appears under Worker B during a pass (the stub's `STUB_SPAWN`) is kept. Smoke case `reap-multi`: real processes with the `Runner.Worker` name (copy of `bash` named so) as above.

**Acceptance.** AC-310.

**Constraints.** Builtins only (the pids limit may be exhausted). Keep exit codes and `kill-listener` behaviour. Do not scan more than 10 passes.

#### S2c. `clean.sh`

**Files.** `images/gh-runner/clean.sh`, `tests/image.sh`, `images/gh-runner/smoke.sh`.

**Do.** Per the interface: slot from `GH_RUNNER_SLOT`, `GH_CLEAN_HOME`, `all` mode. Keep the free-space check (it now checks the volume). Smoke case `startup-wipe`: plant `slot0/_actions/x`, `slot1/job`, a lock file, a legacy `_work/_actions`, `_work/_temp`, `_home/x`; run the entrypoint with a stub probe and listener (as the 002 case) and expect all gone, `_home` back, slot directories present.

**Acceptance.** AC-309, AC-311.

**Constraints.** Wipe a symlink by removing it, never by following it (as now). `all` never touches `/state`.

#### S2d. Entrypoint and `slots.sh`

**Goal.** `register`, `migrate` and `run SLUG...` as specified.

**Files.** `images/gh-runner/entrypoint.sh`, `images/gh-runner/slots.sh`, `images/gh-runner/smoke.sh`, `tests/image.sh`.

**Do.**
- `register`: derive the slug from line 2, `mkdir -p /state/<slug>` (root, 0755), stage and rename as 002 but under that directory.
- `migrate`: read line 1 (slugs, validated); parse `gitHubUrl` with a bash regex (`"gitHubUrl"[[:space:]]*:[[:space:]]*"https://github.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)"`); refuse `.` or `..` parts; derive and check the slug is wanted; stage and rename the three files; print `migrated` or `skipped`. A missing legacy file set or an incomplete one prints `skipped`.
- `run`: validate arguments (count 1 to 3, `slug_ok`, no duplicates; exit 2) before the probe; probe; for each slug require the three files (exit 78 and the position, not the name); `lock.sh reset`; `clean.sh all`; `prepare_slot`; start listeners; check each `/proc/<pid>/exe`; supervise as in the outline. Keep `exec` out: the loop owns the listeners.
- Smoke cases: `run-supervisor`. Mount a stub script over each slot's `bin/Runner.Listener` (read-only bind mount; the hard link itself cannot be replaced on a read-only root). The stub records `GH_RUNNER_SLOT` and sleeps, or exits when a marker file appears. Require: both stubs start with slot 0 and 1; when one exits, the other gets TERM and the entrypoint exits 1 within 2 s; a TERM sent to the entrypoint reaches both and the exit status is 143; a stub for slot 1 that does `exec` of another file makes the exe check fail and the entrypoint exit 1. `migrate`: legacy files in a volume, `migrate` as root with the two capabilities, result in the slug directory with mode 0400 and owner 10001, legacy untouched, second run idempotent, unwanted slug skipped. `register-twice` from 002 adapted to the new directory.
- Keep the 002 refusal tests (bad token, bad repository, unknown mode) green; `run` with no slug exits 2.

**Acceptance.** AC-303 (image side), AC-306, AC-314 (image side).

**Constraints.** Nothing in env or argv except slugs for `run`; tokens only on stdin. Never echo a bad value. Exit codes: 2 input, 1 failure, 78 not registered.

#### S3. CI helper

**Files.** `scripts/ci/gh-runner-api.sh`, `tests/runner-api.sh`.

**Do.** Parse `GH_RUNNER_REPO` with `read -r -a` after checking the raw value contains only the repository class and single spaces (no tab, newline or comma); lower-case; check duplicates with an associative array; count 1 to 3. Add `repos`. Loop the 002 checks per repository for `token`; build the token line; keep the order of 002's checks per repository (repo, list, then token POST) and put the version check once at the end. `online` loops all repositories per poll. Replace the repository-specific `die` texts with `repository $i of $n: ...` (a variable `ctx`), keep exit codes. `repos` needs no PAT; the other modes need it. Tests first: extend the stub `curl` of `tests/runner-api.sh` to key answers by URL path so each repository has its own status; table of bad lists; property: for generated lists of 1 to 3, the token line has the same field count as `repos`, token `i` was the answer to repository `i`'s POST, and no output channel contains a name.

**Acceptance.** AC-301, AC-302, AC-317, AC-319 (helper side).

**Constraints.** PAT only on curl's stdin config. No new tool. All pauses through `read -t`. Output only the one line.

#### S4. `runner.sh`

**Files.** `scripts/vm/runner.sh`, `tests/vm-runner.sh`.

**Do.** Per the interface. The wrapper variable names change to the plural. Compute slugs with the same two lines as `slots.sh`. Keep the structure (`main`, traps, `phase`, `restore_old`). The registration loop must not leave a half state: a failure on repository k calls `restore_old` and exits 1 (the earlier repositories stay registered, which is harmless and repeated next run). Add the `io.gh-runner.repos` label to `docker run` and read it in the compare. Add `migrate`, `health` listener count, `mem`, and the cleanup step. Until PR-A has published, the digest line holds the current digest; S6 replaces it. Tests first in `tests/vm-runner.sh`: the argv checker (I8) gains `--tmpfs /run/gh`, the label and `run <slugs>`; add the bad-list table, step-order cases (migrate before register before container before health before cleanup), the token-per-stdin property, the label-differs replacement, the cleanup that only touches slug-class names, failure of registration k, failure of the health count, and that no stub receives a name in argv except `run <slugs>`, the `register` stdin and the label. fd 3 never holds a name.

**Acceptance.** AC-301 to AC-303, AC-313 to AC-316, AC-319, AC-320, AC-322.

**Constraints.** Same top-level shape (AC-004 of 002: only comments, `main()` and the last line). Keep every `timeout`. Bump `CONFIG_REV` to 3. `BOOT_REV_EXPECTED` stays 4. The script must stay under 64 KB.

#### S5. `ci.yml`

**Files.** `.github/workflows/ci.yml`, `tests/vm-setup.sh`, `tests/repo.sh` (only if a rule needs the new text).

**Do.** The run block in the interface above. Update the text checks that pin the wrapper (`RUNNER_REG_TOKEN=$t RUNNER_REPO=$r` becomes the plural), the stream order, and add: masks before first use of the repositories and of each token, no `pat`, `tok`, `repos` inside a `--command`, `DILU_KEYS` unchanged, still exactly two steps.

**Acceptance.** AC-318.

#### S6. Digest bump

After PR-A merges and `publish` runs, put the new digest in `runner.sh`. One line, plus whatever `tests/` pins. Own commit.

#### S7. Docs

README (list format, the trade-off, manual removal, 14-day removal, no deregistration), a short note in the 002 quickstart where `GH_RUNNER_REPO` is described, and add a `tests/repo.sh` text check for the trade-off phrase (AC-321).

#### S8. Live proof (owner)

See "Test plan", Q1 to Q5.

## Test plan (what qa runs)

| Where | What |
|-------|------|
| `bash -n` on every `.sh` | CI `Syntax check` |
| `tests/runner-api.sh` | AC-301, 302, 317, 319 |
| `tests/vm-runner.sh` | AC-301 to 303, 313 to 316, 319, 320, 322 |
| `tests/vm-setup.sh`, `tests/repo.sh` | AC-318, 321 |
| `tests/image.sh` | AC-303, 306 (refusals), 310 to 312, existence of smoke case titles |
| `smoke.sh` (image workflow) | AC-304 to 309, 311, 314 |
| Live | Q1 two repositories online after one run; Q2 a second run changes nothing and requests no token; Q3 queue one job in each repository at once, both finish, one waited (log shows the wait message, no repository name); Q4 migration: a VM on the 002 runner takes this change with no token requested; Q5 `mem` line with 2 repositories idle, then during a job plus a waiting Worker; with 3 if the owner lists three |

Every case title in the tests carries its AC tag, as in 002.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| List parse | Empty, 4, duplicate, bad class, `..`, wrong separator | Regexes in helper and `runner.sh` | Exit 2 before any call | AC-302 |
| Helper | One of N repositories public, missing, infra, PAT lacks access | Per-repository status map | Exit 25, 21, 26, 20; message holds the position | AC-317 |
| Helper | Token for repository k answers 4xx | `expect 201` | Exit with the code; no token line printed (a partial line is never printed) | AC-317 |
| Stream | Token list shorter than repo list | Count check in `runner.sh` | Exit 2, no change | AC-302 |
| Migrate | Legacy `.runner` unreadable or names an unlisted repository | `migrate` prints `skipped` | Nothing copied; the 002 container runs on until replaced; the unlisted repository's runner is registered if offline | AC-314 |
| Migrate | Killed between files | Staged `.new` files, renamed after all three | Old set whole; re-run completes | AC-314 |
| Register k of N | Network, expired token, timeout | Non-zero from the container | `restore_old`, exit 1; earlier registrations stay and are not repeated | AC-313 |
| Container replace | New image fails the probe or health | 002 `fail_container` | Rollback to the old container, whose state files are intact | AC-316, AC-320 |
| Listener count | Fewer listeners than repositories | `docker top` count | Rollback or stop | AC-320 |
| Root resolution | Image gives two listeners the same root | `root-resolution` smoke; entrypoint exe check | Image never publishes; at run time the container exits 1 | AC-304, AC-306 |
| Hard links | Build or pull copies files | `slot-links` smoke; size ceilings | Image never publishes; on the VM only disk grows | AC-305 |
| Listener exit | Crash, auth failure, OOM kill | `wait -n` | Others get TERM, container exits 1, Docker restarts it; a job in another repository fails with "runner lost" | AC-306 |
| Lock | Owner Worker killed, hook skipped | Owner not a live Worker | Taken over within one poll | AC-308 |
| Lock | Two takers on a stale lock | `flock` guard | One wins | AC-308 |
| Lock | A job runs longer than the wait | Deadline | Waiting job fails, message, exit 1 | AC-307 |
| Lock | `/run/gh` missing or unwritable | `flock` or `mv` error | Hook fails closed (job fails) | AC-312 |
| Reap | Waiting Worker killed by another job's cleanup | Tree rule | Not killed | AC-310 |
| Reap | Strays under a Worker that died, now orphans | Not under any Worker | Killed by the next job-started | AC-310 |
| Clean | Slot variable missing | Check at the top | Exit 1, nothing removed; job fails | AC-311 |
| Disk | Three work trees on one volume | Existing 2 GiB free check at job start | Job fails with `disk low`; start-up wipe empties all | AC-309 |
| Memory | OOM kill with listeners and Workers | Container exit or job failure | See R2 | Q5 |
| Prune | Unlisted state removal fails | Exit status | `state cleanup failed`, run continues | AC-315 |
| Prune | A name outside the slug class in `/state` | Class check | Left alone | AC-315 |
| Removed repository | Runner entry stays in GitHub | None automatic | Manual removal; GitHub removes it after 14 days offline | AC-321 |
| Reboot | Docker restarts the container before the firewall | Probe fails closed (002) | `boot.sh` starts it; unchanged | 002 tests |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **Two listeners share one root.** They would share `.runner`, `_work` and `_diag`, register as one, and corrupt each other's work. Prevented by hard links, the `root-resolution` smoke case with a symlink control, the entrypoint's `/proc/<pid>/exe` check that exits 1, and the gate that no other step starts before S1 is green. If the build drops the hard links, the link-count case and the size ceilings stop the publish.
2. **Out of memory.** A waiting Worker holds 80 to 120 MiB (estimate) while another job runs, on top of idle listeners (below). Prevented only in part: N is capped at 3, the run prints the container's memory, Q5 measures the worst case before the owner lists a third repository, and R2 names the levers.
3. **The lock wedges both repositories.** Stale owner, a reap that kills a waiter, a lock under `/tmp` wiped mid-job, or a wait that outlasts the job timeout. Prevented by the owner-liveness rule, the guard against double takeover, the tree rule in `reap.sh`, the lock in its own tmpfs, the start-up reset, and the 900 s bound, each with a smoke or fake-`/proc` case.
4. **State lost or the wrong repository removed.** Migration deletes the only copy, prune removes a live repository, two repositories share a slug. Prevented by copy-then-delete-after-health, prune limited to the slug class and to names not in the list, the `+` slug with case folding and duplicate refusal, and the property tests on slugs.
5. **A repository name or token reaches a public log, or tokens pair with the wrong repository.** Prevented by masking before use, messages that carry positions, an output-channel property test, and the aligned-list property (token `i` comes from repository `i`'s POST). A token paired wrongly fails at GitHub, which only costs a run.

## Invariants (qa turns these into property tests)

- I1. For any list of 1 to 3 valid repositories, `repos` prints them lower-cased, in input order, without duplicates; for any list with a duplicate after lower-casing, 0 or more than 3 entries, or an invalid entry, it exits 2 and makes no `curl` call.
- I2. For any two distinct case-folded repositories, `slug_of` differs; for any one, it is stable and matches the slug class; `runner.sh`, the entrypoint and `migrate` agree on it.
- I3. For any list and tokens, no token is in an argv, environment of a stub call, fd 3 or the log; no repository name is on fd 3, in the helper's output or in an error message.
- I4. For any `token` run, the output has exactly as many space-separated fields as repositories; field `i` is `-` exactly when repository `i` showed an online runner; otherwise it is the token from repository `i`'s POST.
- I5. For any state in which every stub reports a match (image, `CONFIG_REV`, label, policy, listener count), a run makes no `docker run`, `rm`, `stop`, `pull`, `volume create`, `iptables -I`, `swapon`, `mkswap`, `fallocate` or `dd`, except the read-only checks of the migrate and cleanup probes, which run only when legacy files or unwanted directories exist.
- I6. For any `docker run` argv of the runner container, it holds all 002 flags (I8 of 002), `--tmpfs /run/gh:...`, the label with the desired slugs, and `run` followed by exactly those slugs in sorted order.
- I7. For any pair of Workers whose hooks run concurrently, at most one is between the end of `acquire` and the start of `release`, and a live owner's lock is never taken.
- I8. For any lock file whose owner is not a live `Runner.Worker`, `acquire` succeeds within one poll interval.
- I9. For any process tree with Listeners, Workers and strays, `reap.sh` run by Worker W leaves alive every Listener, every ancestor of W, every process inside a Worker other than W, and kills every other process of the uid.
- I10. For any slot variable not in 0 to 2, `clean.sh` and `lock.sh` exit 1 and remove nothing.
- I11. For any slot `i` and file `f` in `bin`, `slots/<i>/bin/f` and `bin/f` are the same inode in a fresh image.
- I12. For any failure after the 002 container was stopped, the old container is running again at exit, and the state files it needs exist.
- I13. For any run, `/state` entries removed are only legacy top-level credential names and directories matching the slug class that are not in the list, and only after the health step passed.
- I14. For any listener exit while the supervisor is not stopping, the container exit status is 1.
- I15. For any `tests/` or `docs` file, no real repository name or identifier appears (AC-017 of 002 still holds).

## feiyi-edge-cases checklist

- **Inputs**: Handled. One, three, zero and four repositories; duplicates in any case; `.` and `..`; unicode, tab, newline, comma and 101-character names are refused by the class check (AC-302). A `-` token is a placeholder, a malformed token fails the class. Slugs cannot collide because `+` is outside the class.
- **State**: Handled. First run, converged run, 002 layout (migrated), a run killed between migrate and register, a rollback to 002 (one automatic re-registration: the runner is offline, CI mints a token, the 002 script registers), a removed repository (state pruned after health), a state directory for a repository whose runner GitHub already deleted (registration is by offline status, so a new token is requested). Partial failure and retry are covered in the failure table; every step checks state first.
- **Time and concurrency**: Handled. Two Workers at once (lock, guard, I7), a stale owner (I8), a pid reuse (the owner must also be named `Runner.Worker`), two `runner.sh` runs (002 `flock`), the wait bound against the job timeout, and `timeout` on every Docker call. Clock changes do not matter: waits count polls, not wall time, except the 900 s bound, which uses the `SECONDS` counter.
- **Resources**: Handled with a named risk. Disk: three work trees share one volume, wiped each job and at start. Memory: R2. Logs: `_diag` tmpfs grows to 32 MiB at most and counts against the 512 MiB. Listing size: bounded at 3. The lock and symlink files are a few hundred bytes.
- **Permissions and trust**: Handled and the main risk (R1). The PAT stays in CI memory; only per-repository one-hour tokens reach the VM; state is root-owned with 0400 files; the one new capability (`DAC_READ_SEARCH`) is on a no-network, one-shot container.
- **UI**: N/A. The only surface is the job log; the wait message and the `mem` line are its new states.

## Devops infrastructure assessment

No assessment was handed over with the brief; this is the planner's own, to be replaced if the lead supplies one.

- **Disk.** The hard-linked slots add about nothing to the compressed image. If the registry or the VM's Docker flattens them, the unpacked image grows by 170 MB and the VM pull needs the room; the 4 GiB free-space guard before swap and the `prune` step stay. The smoke case checks the link count.
- **Memory.** See R2. Container limit unchanged. Swap file stays a host safety net only.
- **Rollout.** The first run replaces the container, as any `CONFIG_REV` bump does, after `wait_idle` (240 s). A job running longer makes the run exit 75 with nothing changed.
- **Boot.** `boot.sh` is unchanged and starts the container by name; the container carries its arguments and label, so a reboot restores the same listeners. `/run/gh` is a fresh tmpfs on every start.
- **Observability.** The run prints the listener count check and a `mem` line. No names.
- **CI time.** One extra API round trip per repository (3 calls) in `vm-setup`, and the `online` poll lists every repository. No new job.
- **Budget.** The `vm-setup` job's 20-minute limit holds: registrations add at most 60 s each, inside the 900 s session timeout.

## Security assessment

No assessment was handed over with the brief; this is the planner's own, to be replaced if the lead supplies one.

- **PAT.** Unchanged path: Bitwarden, then the CI step, then curl's stdin config. One PAT now covers N repositories; its blast radius is N repositories with Administration write. Keep it to the listed repositories and the 90-day life.
- **Tokens.** One per offline repository, one hour, over stdin, masked before use, never in argv or the VM's disk.
- **Repository names.** Derived secrets: masked in CI, not on fd 3, not in messages. They are in `docker inspect` (label, args) and `/state` directory names on the VM, which only root and the owner reach. The runner container's own process list shows the slugs; a job can read them. Acceptable: a job already runs in a runner registered to those repositories.
- **Credential sharing (R1).** Every listener and every job runs as uid 10001, so a job in `owner/repo-a` can read `/state/<slug-b>/` (0400, same uid) and impersonate repository B's runner, and can read B's work tree. This is accepted only because all listed repositories are private and have one owner. A public repository, a fork-accepting repository or a repository with other writers MUST NOT be listed. The README says so.
- **Isolation gains and losses.** The root of each slot is root-owned and read-only, as 002; `/run/gh` is writable by the job (same uid), so a job can tamper with the lock or the symlinks. That affects only availability and credential selection inside the shared domain.
- **Migrate container.** Root with `CAP_CHOWN` and `CAP_DAC_READ_SEARCH`, `--network none`, `--memory 128m`, no new privileges, runs once and exits. It reads credential files and writes copies. No other container gains a capability.
- **Public log.** Hook messages include no repository names. The lock file holds a pid and a slot number.
- **No new secret, no new workflow permission, no new action.**

## Rollout and rollback

**Rollout.**
1. PR-A (S1, S2): image workflow runs the smoke cases; merge; `publish` produces the digest.
2. PR-B (S3 to S7): CI passes the static suites; merge to `main`. The first `vm-setup` run migrates a 002 state, replaces the container (listeners for the repositories listed at that moment) and checks health.
3. The owner adds the second repository to `GH_RUNNER_REPO` in Bitwarden, and the PAT's repository access. The next run (push, or a manual re-run) registers it.
4. Live proof Q1 to Q5.

**Rollback.**
- Remove the second repository from the Bitwarden list: the next run prunes its state and drops its listener; remove the runner entry in GitHub by hand.
- Revert PR-B and re-pin the previous digest: the old script replaces the container with the old image. The state is in the new layout, so the old container finds no `/state/.runner`: the runner shows offline, the next run mints a token and registers once. No manual step. Documented in the README.
- Revert PR-A: no effect on the VM until a digest changes.
- An interrupted run restores the previous container through the 002 `phase` logic.

## Unverified items that block implementation

- **U1** (blocks everything after S1): the shipped runner binary derives its root from the apphost's resolved path, and a hard-linked `bin` yields a distinct root. Settled by the `root-resolution` smoke case.
- **U2**: the build keeps hard links across `COPY --from` and the registry. Settled by `slot-links` and the size figures.
- **U3**: the job-started hook inherits the Listener's environment (for `GH_RUNNER_SLOT`). 002 already relies on this for `HOME`; the smoke case `run-supervisor` also reads the variable in a child of a stub.
- **U4**: that a pre-job hook's wait counts against the job's `timeout-minutes` rather than a separate cap. Not found in the runner source read; assume the shorter case (it does count). The 900 s bound is below 20 minutes either way.
- **U5**: idle and waiting memory figures. Estimates only.

## Open risks

- **R1 Shared uid and shared credentials.** Jobs of every listed repository run as uid 10001. A job in one repository can read the other repositories' runner credentials in `/state/<slug>/` and their work trees, can kill or replace the other listeners' processes, and can edit `/run/gh`. This is acceptable only because every listed repository is private and has the same owner, who writes every workflow. Untrusted repositories, public repositories, and repositories that accept workflow changes from other people must not be listed. Per-repository isolation would need a container (or uid) per repository, which the owner ruled out.
- **R2 Memory.** Estimates, to confirm in Q5: an idle `Runner.Listener` (.NET 8, workstation non-concurrent GC, diagnostics off) is about 55 to 75 MiB RSS, about 30 to 40 MiB of it file-backed pages shared between listeners (the hard links share one inode, so the page cache holds them once). So the first listener costs about 60 MiB and each extra one about 35 to 45 MiB: 2 listeners about 100 to 120 MiB idle, 3 about 140 to 170 MiB. A `Runner.Worker` is 80 to 120 MiB. Because the Worker is spawned before the hook can make it wait, at worst the container holds the idle listeners, the running job's Worker and tools, and N-1 waiting Workers: with N=2 about 100 + 100 + 100 = 300 MiB before the job's own tools; with N=3 about 150 + 100 + 200 = 450 MiB, leaving almost nothing for a build. There is no container swap. N=2 fits a modest job; N=3 only fits when jobs are light or rarely queue together. Levers if Q5 shows pressure, cheapest first: set `DOTNET_GCHeapHardLimit` for the listeners (not the Worker) from the entrypoint; lower the maximum to 2 (one constant in four places, a test pins them equal); raise `--memory` (the VM has 1 GB, and the host needs about 300 MB). The plan keeps the owner's 512m and N up to 3, and flags this to the lead.
- **R3 A listener exit restarts all repositories.** A crash or auth failure for one repository kills the idle or waiting jobs of the others with "runner lost" and costs a restart (about 20 s). Chosen by the owner for simplicity.
- **R4 A long job starves the other repository.** A job in A longer than 15 minutes fails every queued job in B at the wait bound. Fairness is not planned: waiters poll every 2 s, order is arbitrary. Keep job timeouts at 20 minutes or less (I19 of 002 already enforces it for this repository's workflows; the other repositories' workflows are outside this repository's tests, so the owner must apply it).
- **R5 The `/tmp` wipe with several .NET processes alive.** `clean.sh` empties `/tmp`, including `/tmp/.dotnet`, while other listeners and waiting Workers run. 002 did the same with one listener. With diagnostics off and no named mutexes in the runner this is believed harmless, unverified. Live check Q3 runs overlapping jobs; if a listener fails, exclude `.dotnet` from the wipe.
- **R6 Removed repositories linger in GitHub.** The runner entry stays offline until removed by hand or until GitHub removes it after 14 days offline. Its credentials are gone from the VM.
- **R7 One PAT, N repositories.** A leaked PAT reaches every listed repository.
- **R8 The hook wait is a pre-job step.** If GitHub's own job timeout is shorter than assumed, a waiting job fails with GitHub's message, not ours.
- **R9 Registration order and partial success.** A run that fails at repository 2 leaves repository 1 registered but not running until the next successful run. The next run does not request a token for repository 1 if its runner shows online, which it does not (no listener), so it requests one again. Harmless; costs one API call.
- **R10 The apphost behaviour could differ in a future runner.** A runner bump (Dependabot or the 45-day check) is gated by the same smoke case, which would fail the image build.
