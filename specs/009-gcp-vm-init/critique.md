# Critique of feature 009 (plan, tasks, spec, quickstart)

Reviewer: plan critic. Read-only review of `spec.md`, `plan.md`, `tasks.md`, `quickstart.md` against the code at base `1b73556`, the 008 precedent and the two reference scripts. Nothing was run locally (no `tests/repo.sh`, Docker or builds). Run history was read with `gh run list` / `gh run view`.

Severity: blocker = the plan cannot meet its own acceptance as written. major = likely production or CI failure, or a spec requirement with no working path. minor = cost, clarity or small risk.

Line references: `spec.md` = S, `plan.md` = P, `tasks.md` = T, `quickstart.md` = Q.

## Three likeliest production failures

1. CI goes red on the first push. The `vmrun-oldname` rule matches `vm-runner` everywhere (B1).
2. The first `gcp-vm-run` dispatch fails at `dilu-env`, or the runner and swap assumptions are false because `vm-setup` has been red on `main` since the runner landed (M1, M2, M3).
3. A feiyi migration is cut halfway by an SSH drop. The legacy container stays stopped and the new one is half-built (M4).

## Blockers

### B1. `vmrun-oldname` false-positives on every `vm-runner` string

P:216 defines the old-name match as `(^|[^a-z-])vm-run`. It has no trailing boundary. It matches `vm-runner` in:

- `scripts/vm/runner.sh:7,12,13,19,20` (the `vm-runner:` prefix; P D1 keeps it)
- `docker-images/gh-runner/entrypoint.sh:18-69` (`vm-runner-image:`)
- `scripts/gcp/bootstrap.sh:153-176` (the service account `vm-runner`)
- `tests/vm-runner.sh` (about 40 lines)
- `tests/bootstrap.sh`
- `README.md:169` (`tests/vm-runner.sh`)

All of these are in the scanned list at P:216 (`scripts/*/*.sh`, `tests/*.sh`, `docker-images/*/*.sh`, `README.md`). The rule fails on the real tree. P:216 and T005 step 5 never mention it. The tag rename `vm-run-expr` to `vm-setup-expr` is handled, but this is a different match.

Fix, preferred: delete `vmrun-oldname`, `check_old_names` and fixture group 11 (P:230). The rename is one-time. Real protection already exists:

- `vmrun-script` requires `[[ -f scripts/gcp-vm/x.sh ]]` (`tests/repo.sh:2694`).
- `tests/vm-setup.sh` and `tests/vm-runner.sh` read the new paths and fail when missing.
- `bash -n` over `**/*.sh` in `ci.yml:34`.
- T001's own acceptance already requires a manual `grep`.

AC-001 (S:180) becomes a review check, like AC-002.

Fix, if the rule stays: end the pattern with `($|[^A-Za-z0-9])` and add a fixture with `vm-runner:` that must pass.

## Major

### M1. Empty Bitwarden values are an unverified gate on every dispatch (S:244, P:427, Q:1.3)

All 28 `DILU_KEYS` must exist or `dilu-env` exits 65. That applies to a `runner`-only dispatch too. The plan hard-codes 28 keys in the workflow, tests, README and T009 before checking that Bitwarden accepts empty values. It also does not check how `dilu-env` exports an empty value. The block does `v=${!k}` under `set -u` (P:110). If `dilu-env` skips empty values, every optional key aborts the step with "unbound variable".

Fix:
- Add a gate before T003 to T007: the owner creates one empty throwaway key and dispatches with it in `DILU_KEYS`. Record the result in the plan.
- Write `v=${!k:-}` in the block.
- Better: put only the keys the owner actually sets today into `DILU_KEYS`. Optional keys not in use (the four `ANTHROPIC_*`, the three `FEIYI_BACKUP_*` plus interval, `PASEO_*`) can be added later by a test edit, as D7 already does for the tuning variables.

### M2. The baseline is red, and several premises depend on it being green

`gh run list --workflow ci.yml --branch main` shows the last 7 pushes with `vm-setup` failed. The last success is `a203903` (Dec 26), before the runner landed. The latest failure (run 52190015689) exits with status 2 about 2 s after `dilu-env` starts. That fits `scripts/ci/gh-runner-api.sh:133-141` (`die 2` on a missing or malformed `GH_RUNNER_PAT` or `GH_RUNNER_REPO`). The cause is not verified, because `dilu-env` sends output to Loki only.

Consequences:
- S:248 ("the 2 GiB host swap exists since 002") and P's argument for putting `runner` last (S:39: "push-triggered `vm-setup` already runs `runner.sh` on every merge, so swap exists") are unsupported. Neither `setup.sh` nor `runner.sh` appears to have reached the VM since 002.
- US1 AC1 and AC-011 ("`vm-setup` goes green and recreates the runner at 160m") cannot pass until that is fixed.
- The 160m cap has no `mem peak` data behind it. README:36 says the line exists to tune the cap, but it has never been printed.

Fix:
- Add a T000 owner or engineer task: find why `vm-setup` exits 2 and get one green push run before merge.
- Make the baseline an explicit precondition in the spec.
- Decide `feiyi.sh`'s swap behaviour for "no host swap" as the normal case. AC-026 treats it as the edge.

### M3. Verification reads the wrong place

The failed run's log shows `dilu-env: output goes to Grafana Loki only: {job="dilu",run_id=...}`. The `gcp-vm-<script>:` status lines never reach the Actions page. AC-027 (S:206), SC-004, Q:5.1, Q:8 and the "CI log" wording in FR-003 and FR-008 assume they do. In the Actions UI the owner will see only "command exited with status N".

Fix:
- Say in the spec, README and quickstart that step output is read in Loki by `run_id`.
- Re-point AC-027 and SC-004 to Loki.
- Note that failure diagnosis depends on Loki access.
- Check that `::add-mask::` (existing runner block) still works when stdout is redirected. Out of scope here, but it affects the stated secrecy model (R7).

### M4. SSH drop or job cancel can leave feiyi half-migrated

The scripts trap `TERM HUP INT` (P:135) but not `PIPE`. When the SSH channel closes (job cancel at the 20-minute cap, IAP drop), the next `say` writes to a closed fd 3. That gives SIGPIPE, which the shell dies on with no trap, or ERR then `on_err` calling `say` again. The legacy container is then left stopped and feiyi half-created. The failure table (P:342) says "job cancelled mid-run: `timeout -k`, `on_signal`: legacy restored". That holds only for TERM. `timeout` runs on the VM and does not fire when the client vanishes.

The same gap makes the R3 mitigation (S:259) false: 240 + 480 + 900 s = 27 min exceeds the 20-minute job cap, so GitHub cancels first.

Fix:
- In both new scripts: `trap '' PIPE` and `say() { printf ... >&3 || true; }`.
- Restore the legacy container in `on_signal` for HUP as well.
- Add a stubbed test where the `say` sink is closed (see M6).
- Align the remote timeouts with the job cap. Either raise `timeout-minutes` to a value the tests allow (the test allows 20 max, `tests/repo.sh:2909`), or cut the remote `timeout` values so their sum is under 20 minutes.

### M5. The ported logic has no executable test; the budget goes into text-shape fixtures

About 1500 lines of ported root scripts, including the migration that touches live volumes (R6), are covered only by greps in `tests/repo.sh`. T015 (the stub test) is "optional". The 002 precedent is `tests/vm-runner.sh` (1042 lines, stubbed `docker`/`flock`/`iptables`) and `tests/vm-setup.sh`. Script behaviour tests got their own files and ran the script against stubs.

Fix:
- Promote T015 to required. One `tests/gcp-vm-init.sh` that copies the `vm-runner.sh` stub harness and asserts, with sentinel secret values:
  - nothing but `gcp-vm-<script>:` lines reaches fd 3, and no sentinel appears there (AC-027, the real test, instead of the `echo` grep in `gcpvm-fd3`);
  - the env file is gone after success, failure and TERM (AC-029);
  - equal hash gives `unchanged` and no `docker run` (AC-013);
  - port busy leaves legacy intact (AC-017);
  - rollback restores legacy (AC-016);
  - the pull loop honours 360 s (AC-018, currently covered by nothing; S:197 promises a "text check of the loop" that no task builds).
- Keep script-shape rules out of `tests/repo.sh`, which is already 3115 lines. T005 deviates from the 002 file layout.

### M6. Spec and plan contradict each other on settings nobody can set

D7 (P:23) removes `FORCE`, `TS_FORCE_REAUTH`, `TS_CHECK_MINUTES`, `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `TS_DNS64`, `DNS64_MODE`, `PASEO_DOCKER_SOCKET` and `INIT_DEBUG` from every allowlist. The spec still requires behaviour only those settings reach:

- AC-019 (S:198): bad enum value fails. Q:6.6 admits it "cannot be set from the workflow".
- AC-020 (S:199): mount the Docker socket when `PASEO_DOCKER_SOCKET=1`. Not forwardable (P:179).
- AC-022 (S:201): "WHEN `FORCE` is set it SHALL check anyway". Unreachable.
- FR-007 (S:148) and S:127 list `FORCE`.
- A revoked or expired node cannot be re-authed on demand (`TS_FORCE_REAUTH` is gone).

These AC cannot pass, and the validation code and Docker socket branch are dead code in a "full port".

Fix (YAGNI, matches the owner's preference): delete the enum `case` blocks, the socket block and `FORCE`/`INIT_DEBUG` reads, and set the defaults as constants. Rewrite AC-019, AC-020 and AC-022 as "never mounted / always default". The rest of the DNS64 and exit-node logic is the ported behaviour and stays. If the owner wants any knob, add one key later.

### M7. 160m for the runner container is untested and probably too small

The GitHub runner listener and worker plus checkout and tool steps do not fit in 160 MB; most of the job would run in swap. Evidence is thin (no peak data, M2) but the plan itself calls it "a first guess from the reference peak" (S:247). Swap is on a boot disk with no IO isolation: `--cpu-shares` (P:276) does not protect feiyi from the runner's swap traffic, and OOM adjust only governs who is killed, not who stalls. The budget (S:129, R5) ignores the real RAM that zram uses (the reference creates `MemTotal/2` = 512M of zram; at 3x compression a full zram holds about 170 MB of resident RAM) and page cache.

Fix:
- State in the spec that US4 AC2 (a 300 MiB job finishes, feiyi untouched) is only tested after M2 is resolved.
- Put an exit criterion on SC-006 (revert to 256m if the first N jobs hit OOM or exceed a duration) rather than "14 days".
- Count zram's resident RAM in the budget table.

### M8. Owner step order breaks `vm-setup` before merge

S:271 and Q:1.1 say to *move* `BWS_ACCESS_TOKEN` from `vm` to `gcp-vm` before merge. Until merge, every push to `main`, the weekly cron and the other PRs' post-merge runs use `environment: vm` with no token, so `vm-setup` fails at the Bitwarden step. R8 covers the gap after merge only.

Fix: copy the secret into `gcp-vm`, merge, confirm green, then delete `vm` (steps 5 and 2.4 already delete late). Say "copy".

## Minor

### m1. D4 secret header is more machinery than the threat needs (P:20, P:115, P:133, S:159)

The header carries names from a workflow whose text is pinned line by line by `vmrun-runblock`. Anyone who can change those lines can change the script that runs as root. The VM-side allowlist therefore protects nothing, yet it adds:

- the `GCPVM_IN_` prefix and unset dance;
- the `allowed=` array;
- the "input X is not accepted" exit 2 path;
- test (c) (array equals `for` list), `gcpvm-allowlist`, and the hard-coded test (e).

The same list lives in five places: `for k in`, `DILU_KEYS`, `allowed=`, test (e), the README.

Fix: header lines `NAME=value`. The `--command` loop does `export "$l"`. The script reads its own variables with `${TS_AUTHKEY:-}`. Keep the workflow-side `for k` list, pinned by the exact-lines rule, plus the check that each key is in `DILU_KEYS`. Drop the VM allowlist and the allowlist tests. This keeps secrets off argv and out of `--command`.

### m2. 28-key `DILU_KEYS` (P:99-103, S:154-158)

All 28 secrets are loaded and inherited by `dilu-gcp-ssh` and `gh-runner-api.sh` in every dispatch. `vm-setup` loads 6. Non-secret config (`CODEX_MODEL`, `CODEX_MAX_TOKEN`, URLs, `GH_USERNAME`, `GH_EMAIL`, `TS_HOSTNAME`, `FEIYI_BACKUP_INTERVAL_SECS`) does not need Bitwarden. The owner fixed the key names, not that every one must be forwarded now. Cut to the keys in use (M1). The masking of short values like `8192` can also mangle logs.

### m3. About 40 new fixtures, most repeat an existing mechanism

Fixture group 8 (P:227: line-break line removed, `echo "$v"`, comment, timeout change) and group 3 re-prove the exact-lines and partner checks that `tests/repo.sh:3021-3025` and `3067-3071` already prove for the runner block. The `gcpvm-fd3` rule (P:239) tests nothing real: after `exec 3>&1 >>log` any `echo` goes to the log, and only `>&3` leaks. Rules `feiyi-swap` and `ts-noargv` are negative greps of removed features.

Keep fixtures for: input order, `DILU_KEYS` prefix and duplicate, forwarded key not listed, `--command` containing a key name, runner caps, and the script top-level shape (`gcpvm-toplevel`, from the `structure` function in `tests/vm-runner.sh:170`). That is about 12 to 15. Spend the savings on M5.

### m4. D5 `--auth-key=file:` (P:21)

It needs a `tailscale up --help` probe, a tmpfs file, cleanup and a fallback to argv, and the plan marks it unverified. The reference passes the key on argv. On this VM the only local users are root-equivalent. Drop D5 and keep the reference behaviour, unless the argv exposure is a stated requirement. The same applies to the second env file for `docker exec` seeding (P:178): `docker inspect` already shows the same values to root, as S:42 says.

### m5. Wrapping 700-line top-level scripts in `main()` (S:127, P:130)

Both references run `set -euo pipefail` at top level with global variables. Moving them into `main()` while adding `local` or ERR traps can change `set -e` behaviour (`local x=$(cmd)` hides failures; `[ c ] && cmd` as a function's last statement returns 1). Say in T003 and T004: wrap verbatim, indent only, no `local` conversion. The AC-028 reason is sound; the stub test (M5) is what catches regressions. Check the stream size too: references are 37.8 KB and 31.9 KB, and the port adds more, all passed through `bash -c "$(cat)"` (argv limit 128 KiB per argument). Add a size guard or note the headroom.

### m6. D3 republishes the gh-runner image for a comment (P:19, P:432)

Editing `docker-images/gh-runner/probe.sh:8` triggers `docker-images.yml` publish on `main`. P's own open risk 6 offers the cheaper option. Take it: leave the comment, scope the scan (or the review `grep`) to exclude `docker-images/`, and state the exception in AC-001.

### m7. D2 contradicts FR-002 (S:140 vs P:18)

The spec says the constitution is amended; the plan correctly finds nothing to amend (`.specify/memory/constitution.md` only names `vm-setup`). Update FR-002 so tasks and spec agree.

### m8. Stale or overstated cost notes

- "`repo.sh` about 10 minutes" (T:16, P:404): the last green `test` job took about 2 minutes total (run 52189622207: created 23:41:15, updated 23:42:59) and `repo.sh` about 1.5 minutes. Drop the "watch 10-minute baseline" item; the `test` job cap is 10 minutes for all of `tests/*.sh`, so only a 5x growth would matter.
- README has three places for the runner memory (README:24, 36, 37: "256 MiB RAM and up to 256 MiB swap"), not one. T006 names one.
- Do not rename the `# vm-run BEGIN/END` markers (`tests/repo.sh:2607-2609`, "used by the quick harness"). The rename gains nothing and may break an external tool.
- `docker run -d` in `feiyi.sh` and any background `docker pull` should keep runner.sh's `9>&-` hygiene so the lock fd is not inherited (`runner.sh:339`). The plan's step list does not say so.
- AC-017: with the legacy container stopped and the port busy, the legacy container is left stopped (reference behaviour). State that the run exits red with the service down until the port is freed; or restore legacy if its own port is the one that is busy.
- Reboot (S:252): decision A is made before the one-time `/etc` check. Fine, but the owner should know feiyi comes back with no zram and no OOM drop-ins, and Tailscale may be down while feiyi's Codex endpoint is on the tailnet.

## Requirements or criteria no task or test covers

| Item | Gap |
|---|---|
| AC-018 pull timeout 360 s | No task builds the "text check of the loop"; `feiyi-caps` checks the constant only. |
| AC-019, AC-020, AC-022 (FORCE) | Unreachable from the workflow (M6). |
| AC-027 | Test is a static `echo` grep; live check reads the wrong log (M3). |
| AC-011, US1 AC1 | Depend on a green `vm-setup` that is not green today (M2). |
| FR-003 "size-capped log" | No rule or test for the trim. |
| AC-005 "no secret loaded" | Covered by step 2 text rules only; fine, but the live check needs M1 resolved first. |
| Signal and SIGPIPE paths | Review only (M4). |

## Unstated assumptions

- `vm-setup` currently works and the runner and 2 GiB swap exist on the VM (M2).
- Step output is visible in Actions (M3).
- Bitwarden accepts empty values and `dilu-env` exports them (M1).
- An SSH drop is as harmless as a TERM (M4).
- `awk`, `ss`, `cmp`, `flock`, `free`, `nproc`, `timeout` exist on COS. S:243 assigns a one-time check but no task owns it; add it to T009.
- `tailscale up --auth-key=file:` exists in the installed version (D5, listed as unverified).
- Docker `--env-file` keeps values with trailing spaces and `$`. Likely fine, but the plan never says so.
- 880 MB of caps leaves room beyond zram, page cache and overlayfs on 1 GB (M7).

## What I checked (so "no blocker beyond B1" is bounded)

Real code: `ci.yml:34-106`, `vm-run.yml` (whole), `scripts/vm/{setup,runner,boot}.sh` (run line, flags, `CONFIG_REV`, registration cap, lock and fd handling), `tests/repo.sh:2607-3115` (parser, rules, fixtures, property loop), `tests/repo.sh` and `tests/vm-*.sh`/`public.sh` line lists in P:257-260 against `grep`, `tests/public.sh` IP and email rules against the reference scripts (no private-range literals; `tag:home` and `100.64.x` strings pass), `scripts/ci/gh-runner-api.sh` exit codes, `docker-images/gh-runner` references to the old paths, README:100-170, `CLAUDE.md`, constitution text.
Reference scripts: key names and counts (19 feiyi keys, 18 new plus shared `CODEX_BASE_URL`, 28 total matches), auto-sizing block, `--network=host` (so the docker0 firewall in `runner.sh` does not block feiyi's tailnet route), `redact()`, `set -euo pipefail`, swap and zram handling.
Verified correct in the plan: the three-line `ci.yml` diff, the `tests/vm-runner.sh` lines 850/872/887 (and 417 staying 256m), `vm-env` at `repo.sh:935`, the `public.sh` path lines, the 28-key count and order, the `if`/`fi` regex handling for the new blocks, the D4 command's quoting against the runner block's pattern.
Not verified: live behaviour, the cause of the exit 2, Bitwarden empty values, `dilu-env` empty export, Tailscale `file:` support, runner memory needs.

## Recheck (d207bfd)

Read: spec, plan, tasks, quickstart at d207bfd against `ci.yml`, `vm-run.yml`, `scripts/vm/runner.sh`, `tests/repo.sh` and `tests/public.sh` at that commit. Nothing run. Note: the worktree already has uncommitted edits in `tests/` from someone else, so I read the commit, not the tree.

**Q1, earlier findings.** B1 is resolved: no `vmrun-oldname` in the plan, and `ci.yml` needs exactly three changed lines (78, 102, 103). M3 to M5 and M8 are resolved as the table says. M6 is resolved except for one test (finding 3). M1 and M2 are only partly resolved (findings 1 and 4). **Q2, new breakage:** finding 2 (T001 cannot pass) and finding 5 (contract versus test). **Q3, uncovered criteria:** findings 3 and 6. No new blockers.

### Major

**1. The empty-value gate cannot be run where the plan puts it (`quickstart.md:31`, `plan.md:281`, `spec.md:258`).**
`gcp-vm` is limited to `main`, `vm-setup` runs only on `main`, and `gcp-vm-run.yml` does not exist on `main` until merge. So a "scratch branch" cannot exercise `dilu-env`. "Read the Bitwarden result" tests only `bws secret create`, not whether `dilu-env` exports an empty value under `set -u`. That second half was the point of CR-M1, and it gates every dispatch (all 24 keys must exist). If it fails after merge, the one-step-per-script fallback is unbuilt work.
Fix: replace step 4 with a local run of the pinned dilu-runner image with a read-only BWS token and `DILU_KEYS=<throwaway>`, running `dilu-env bash -c 'v=${X-unset}; echo "${#v}"'`. Pass only if it prints `0` and exits 0. Alternatively, cut `DILU_KEYS` to the keys the owner uses today and drop the gate.

**2. T001's acceptance cannot pass at its own position (`tasks.md:43-47`).**
It says a search outside `specs/` finds nothing except `probe.sh` and the section T005 owns. But after T001:
- `README.md` lines 15, 25, 118-152, 161-163 still hold `scripts/vm/` and `vm-run`. T007 owns them and T001's build list omits them.
- The moved `gcp-vm-run.yml` still holds `name: vm-run`, `environment: vm` and `vm-run:`. T008 owns those.
- README and `repo.sh` comments name `specs/008-vm-run`, which is not renamed. The search term "`vm-run` as a name" matches it.
Fix: say T001's search covers only the files T001 lists. Make the full search a T009 step (`plan.md:268` says T009 but `tasks.md:135` does not). State that `008-vm-run` and `vm-runner` are exempt.

**3. AC-019 has no test, and AC-014 and AC-015 promise more than the workflow can deliver (`spec.md:207-208,212`, `plan.md:233`).**
- AC-019 names shape rules for `TS_EXIT_NODE`, `TS_ACCEPT_ROUTES`, `TS_DNS64` and `DNS64_MODE`. The Shape group (`plan.md:233`) lists neither these nor the old knobs (`FORCE`, `INIT_DEBUG`). It also never asserts that exit node and accept-routes are actually on. Fix: add to Shape the banned names and `FORCE`, `TS_FORCE_REAUTH`, `INIT_DEBUG`. Add a Tailscale stub assertion that `tailscale` receives `--advertise-exit-node` and `--accept-routes`.
- AC-014 and AC-015 say "before any change on the VM". The checks sit inside each block, and the feiyi password and required-key checks run on the VM. With all three ticked, tailscale has already changed the host when feiyi's value is refused. Fix: reword to "before that script changes anything". Say that earlier ticked scripts have already run (R4 covers it).

**4. Spec still asserts the host swap exists (`spec.md:262`).**
It reads "The 2 GiB host swap exists (made by `runner.sh` on any push-triggered run since feature 002)". This contradicts `spec.md:261`, T000, AC-026 and `plan.md:188`. The 7 red `vm-setup` runs mean no one knows. Fix: reword to "not verified; T000 records `swapon --show`; `feiyi.sh` treats no swap as normal".
Also reword R3 (`spec.md:273`). "A cancelled job leaves a clean or restored state" is true only for the two new scripts. `runner.sh` is verbatim (FR-006): its `say` writes `>&3` with no `|| true` and has no `PIPE` trap (`runner.sh:20,55-56`). A cancel during the runner leg can still kill it mid-recreate. State the exception.

**5. The VM contract order contradicts the Secrets test (`plan.md:147-148` versus `plan.md:223`).**
Step 1 runs `flock` (an external command, so a child) while every `GCPVM_IN_*` is still exported. Unsetting happens in step 2. The Secrets group asserts every `GCPVM_IN_*` is unset before the first child. The `flock` stub is that child, so the test fails against the plan's own order.
Fix: read the names into plain variables and `unset` first, then `exec 9>` and `flock -n 9`. Or restate the test as "before the first non-lock child".

**6. The sequence "feiyi first, then runner" is untested against the firewall check (`plan.md:191`, `plan.md:225`; `runner.sh:196-205`).**
`fw_complete` requires INPUT row 1 to be exactly `-j GHR_IN`. If `feiyi.sh` runs on a VM without `GHR_IN`, it puts `GCPVM_FEIYI` at position 1. The next `vm-setup` then sees `fw_complete` fail. It waits for the runner to be idle, stops it, and rebuilds (`-D`, `-I 1`). That works, but only by accident. It costs a runner stop and a `firewall changed` on the first post-feiyi push, and could exit 75 for up to 240 s. The Firewall group tests only "GHR_IN first".
Fix: add a Firewall case, "no `GHR_IN` yet, jump goes to position 1". Add a README and quickstart 2 note that the next push run restarts the runner once.
