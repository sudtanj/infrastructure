# DevOps assessment: feature 011, scheduled tick runs and the vault login

Date 2026-11-29. Read: spec, plan, tasks, research, data-model, quickstart, contracts at `a5daf4f`, plus the tick workflow, the release workflow, the selftest, the lint script, `factory-ci-job.sh`, `factory-ci-status.sh`, `job.rs`, `engine.rs`, `log.rs` and the README rollback text. Nothing was run: no cargo, docker, `bw`, `bws`, no secret read. The companion file for feature 006 is `specs/006-honeygain-lucky-pot/devops-assessment.md` in the factory-monorepo worktree.

## Answer to the `--prev` question

Yes. `.github/scripts/factory-ci-job.sh` line 53 appends `--prev "$prev_sha"` to `args` whenever the decrypted row has a non-empty `prev_sha`, and `args` is built before the prepare call (line 54, under `env -i`) and reused by the final `exec`. So prepare mode gets `--prev` and a scheduled row (`prev_sha == sha`) is visible to it. `job.rs` parses `--prev` in the shared flag set (lines 410 to 451), so prepare accepts it. Today prepare ignores the value (it only feeds `run_env`), so 011 T015 is what starts to depend on it.

Gap: `test-factory-ci-secrets.sh` (lines 260 to 263) asserts `--prev` only on the real run, not on the prepare call. 011 forbids script edits, so cover it in `job_schedule_tests`: a prepare run with `--prev` equal to `--sha` lists the names (superseded 2026-11-30: no schedule token is listed any more), and one without `--prev` does not. `factory-ci-status.sh` passes no `--prev`; D6 routes by reading the push context instead, which is consistent.

## Ranked findings

### Blockers

**B1. The rollout contradicts the owner's `:latest` decision, and the rollback as written can restore nothing.**
README and `rust-ci-runner/README.md` say `RUNNER_IMAGE_DIGEST` is empty by default (tick and manual workflow follow `:latest`) and is only a rollback pin. The release workflow moves `latest` right after the smoke step, so tagging 0.7.0 puts it live on the next tick, before the "watch two ticks" window. T019, T024, quickstart section 2 and FR-038 instead say "set the variable to the new digest" and "set the recorded digest back". If the variable is empty today, the recorded value is empty, and "setting it back" means following `latest`, which is the new runner. `latest` also never moves down, so it cannot be used to roll back.
Fix: rewrite T018, T019, T024 and quickstart sections 2 and 6 as a pin-first sequence.
1. Record the 0.6.0 digest before tagging: `docker buildx imagetools inspect ghcr.io/sudtanj/rust-ci-runner:0.6.0 --format '{{.Manifest.Digest}}'`, and write it in the pull request.
2. Set `RUNNER_IMAGE_DIGEST` to that digest, so the tag does not reach the tick.
3. Tag `rust-ci-runner-v0.7.0`; read the new digest from the release summary line "Optional rollback pin".
4. Set the variable to the new digest, watch two ticks (`fail_tick=0`, same statuses, no new public line), then clear the variable so the tick follows `latest` again.
Rollback is one command: `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<0.6.0 digest>`. Never an empty value, never "latest". Repeat for 0.8.0 with the 0.7.0 digest as the rollback target. The pins in the README cover this; a pin below 0.5.0 needs the tick disabled first, which does not apply here.

**B2. Nothing tells you a slot did not run.** The plan defines Loki lines but no alert, and the alerts the spec mentions do not match what is emitted.
- "Alert on a tick longer than 20 minutes" (FR-071, M6 answer): no emitted line carries tick duration.
- No signal exists for "no claim today". The failure modes are silent: the dispatcher stops, the gate ignores the schedule (`schedule ignored <n>` is only a count), the token expires, `plan` backs off.
- Failures before the claim (`schedule claim failed`, `vault unavailable`, pipeline refused) produce only a commit status on `factory-ci-schedule/<project>`. The loki-lines contract has no line for them, so nothing in Grafana sees them.
Fix: add these to the loki-lines contract and to T006 and T015 tests, then define the alerts by name against emitted strings only. Labels are `service_name="factory-ci"`, `repo`, `project`, so alerts can be per project.
- New line `schedule pre-claim error <token|claim|vault|pipeline>` (fixed words, no names), emitted next to the status post.
- Alert `schedule-slot-missing`: count of `claim created slot` per project over 26 h (for a daily schedule; use `every` plus 2 h for others), with no-data treated as alerting, not as healthy.
- Alert `schedule-claim-failed`: any `claim failed` or `claim finish failed`. Warn on `claim stale break`, `claim sweep failed`, three `schedule ledger unreadable` in an hour, and more than three `schedule silent exit` in a row (the N1 rule).
- Tick length: set the existing 5-minute heartbeat ping alert grace to 20 minutes. The ping fires only after a finished tick, so a tick over 20 minutes trips it. Drop the "tick longer than 20 minutes" wording or point it at this.
- Dispatcher: it is outside the repo and not documented in it. Name it in the README runbook (who dispatches, how often, how to restart). The ping alert is its only monitor.

### Major

**M1. The `install bw` step can fail every item of the tick.** A failed download or pin mismatch ends the step with `exit 1`; the `job` step is then skipped and the status fallback posts `error` on every row, push rows of every repo included (the plan's own failure table says so). The step serves one project once a day.
Fix: add `continue-on-error: true` to that step (the lint forbids it only on the `plan` step and on the `plan` and `verdict` jobs; the run job is free), and on a mismatch delete the downloaded file before exiting 0. A vault row then ends `vault unavailable` (`bw` absent), and all other rows are untouched. Add a lint mutation or a shell test that the step keeps the flag. Also: use the upstream checksum asset of the release if it publishes one (check at T020, as `install bws` does with its checksums file) as a second check next to the pin; record the version bump procedure in T026 (version and pin change together, one commit, canary C6 after).
Cost, for the record: about 46 MB download and 143 MB written per run item, a few seconds; the run job exists only on ticks with a changed row. Free minutes on a public repo, so no spend. Gating by row needs a plan output and a script edit, so it stays as R25.

**M2 (superseded 2026-11-30: `FACTORY_CI_SCHEDULE_TOKEN` no longer exists, the clone token carries the ledger; see threat-model R1). The claim token cannot be fenced the way owner action 3 says.** The plan relies on a ruleset on `main` blocking pushes for the token. The owner's note of 2026-11-28 says branch protection and rulesets return 403 on this private repo without GitHub Pro. If that holds, a leaked `FACTORY_CI_SCHEDULE_TOKEN` (contents write) can push to `main`, and code on `main` is what scheduled rows run with the vault credentials.
Fix: before the token is created, check with a read call (`gh api repos/sudtanj/factory-monorepo/rulesets`) whether rulesets exist on this plan. If not, change owner action 3 to an accepted residual written into R1, and name the real mitigations: 90-day expiry with a calendar entry, repository access to `factory-monorepo` only, the token held only in Bitwarden (never a GitHub secret), and the kill switch in M6. A claims-only repo (the dropped store repo) is the one design that isolates the scope; say so once so the owner can choose knowingly.

**M3. A failed slot is final for the day, with no way to run it again and no runbook.** The claim is made before any container, so an image pull failure, an npm or Tailscale download failure or an offline exit node ends the row as `f`. Nothing re-runs `f`; only a stale `r` retries. Plan 006 expects a manual run (see its B2) and 011 has none.
Fix, two parts. (a) Runbook line in T026: to re-run a slot, delete its claim, `gh release delete factory-ci-schedule/<project>/<slot>-0 --cleanup-tag --yes` in the watched repo; the next tick plans the slot again (no claim, and `failure` is not a backoff status). To unstick a stale `r` before the hour passes, the same command. (b) Cheap code change worth a task: pull the images of the selected steps before the claim (a pull is not a container), so a registry outage ends before the claim as a backoff `error` and the slot stays due. Today the pull happens after the claim.

**M4. The 10-minute cap has no measured budget.** Image pull, step start and `install` all count inside it. For the Lucky Pot that is the Playwright image (about a gigabyte or more to pull on a fresh VM), `npm install` with no cache, a Tailscale download, `tailscale up` (30 s limit) and the 240 s worker deadline. 005's `install` step carries `timeout = 600`, equal to the whole cap. Nobody has measured this.
Fix: T025 records start to result time of the first scheduled run and accepts it only under 7 minutes. Put the number in the README with the cap. If it is over, options in order: pre-pull before the claim (M3b), shorten the step timeout, move the pull into a pre-baked image. State that when the cap fires the claim is `f`.

**M5. Token expiry fails quietly and then repeats.** After day 90 every scheduled row ends `schedule claim failed`; `plan` backs off one hour, so there is one hosted VM run and one `error` status per hour, for ever, and no Loki line until B2 adds one.
Fix: calendar reminder 14 days before expiry (GitHub also mails seven days before), the new pre-claim line and alert from B2, and the rotation steps in the runbook: create the new token, change the Bitwarden value, the next row picks it up, no deploy.

### Minor

- **m1. `Date` and slot lateness are described too tightly.** The contract says a slot runs "within about 10 minutes". The tick is serial (`concurrency` group, `cancel-in-progress: false`, one pending run kept). A tick that contains a 40-minute push item delays the slot by that much. Say "usually within 5 to 10 minutes, at worst behind the longest tick (job limit 45 minutes)". A due slot stays due until the next slot starts, so a dispatcher outage of hours delays the claim and does not lose the day; only an outage that spans a whole period loses it.
- **m2. Release and tag effects on factory-monorepo.** The main checkout of factory-monorepo has no `.github` directory, and the repo rule forbids workflows, so no `release` or tag trigger exists and R29 closes with one check (`gh api repos/sudtanj/factory-monorepo/contents/.github` returns 404). Remaining effects: claims show on the Releases page (prerelease, `make_latest` false, at most four per project), and GitHub may email release notifications to watchers; check the watch setting. The tags point at `main` commits, so they pin no extra objects of note.
- **m3. Retention.** Four newest per project, at most five deletions per run, so growth is bounded unless deletes fail for ever (one tag a day). `matching-refs` pages at 30 by default; set `per_page=100` in `ledger.rs`, or the sweep sees only the oldest 30 after a month of failed deletes (it still converges, since it deletes oldest first). Alert on `claim sweep failed` (B2). Four claims is four days of history for a daily project; SC-010 needs seven days of evidence, so it depends on Loki retention (not stated anywhere; confirm it is at least 14 days) and not on the claims.
- **m4. Status evidence is thinner than SC-010 assumes.** A scheduled `success` posts only when it differs from the latest status on that sha. With an unchanged `main`, days 2 to 7 post nothing. Measure SC-010 from Loki lines, not statuses.
- **m5. A scheduled `error` lands on the tip of `main`.** Any agent or script that reads the combined status of `main` sees failure from a schedule problem. Test-gate checks must read named contexts (`factory-ci`, `factory-ci/<project>`), not the combined state.
- **m6. Kill switch is missing from the rollback text.** The fastest stop without a deploy is editing the watch entry in the Bitwarden value (drop `secret_branches = ["main"]`): the gate then ignores the schedule from the next tick (`schedule ignored <n>`). Deleting the token key also stops claims, but costs an hourly `error`. Add the first to the rollback section.
- **m7. Rollback order by version.** 0.8.0 to 0.7.0 is benign (a vault row ends `vault unavailable`). 0.7.0 to 0.6.0 with `[schedule]`, `schedule = true` or `vault` in a toml makes `pipeline file refused` for the whole project, push rows included. Revert the toml first, then pin the older digest. The plan's reverse order is right; say why.
- **m8. Pre-merge proof.** The selftest runs `cargo test` and `make lint` on branch pushes before main, so Rust tests are covered pre-merge. The process groups in `rust-ci-runner/.factory-ci.toml` (pids limit 512 in a step container) can only run by dispatching `factory-monorepo-ci` after the merge. Order: merge, dispatch that workflow for project `rust-ci-runner`, green, then tag. The release workflow itself refuses a tag whose commit is not on `main` or whose `Cargo.toml` version differs from the tag. Write "green before the tag", never "green before merge".
- **m9. 011 contradicts itself on manual `ci`.** Clarification of 2026-11-29 says `ci` ends `vault unavailable` when a `vault` declaration exists; FR-069 and the selection table say `ci` skips marked steps and never reads `vault`. If the first is built, a manual run of `typescript-worker` fails once 006 enables its step. Pick FR-069 and delete the sentence.
- **m10. Canaries write real claims.** C1 to C4 create releases and tags in factory-monorepo. Use a scratch project name, never `typescript-worker`, and delete them after (`--cleanup-tag`).
- **m11. `bw` path.** `vault.rs` clears the child environment. Resolve `bw` to an absolute path first (PATH is `$RUNNER_TEMP/bin`), and give the child a writable `HOME`/`TMPDIR`, or the packaged binary can fail in a way the fake `bw` test will not show. Canary C6 covers it; add it to T022.

## What the change needs, by area

- **CI.** Selftest on the branch (cargo tests, clippy, workflow lint with the new step, image build). After merge: dispatch `factory-monorepo-ci` for `rust-ci-runner` to run the toml pipeline with the new process groups. `git diff --stat origin/main -- .github` must be empty for 0.7.0 and list only `factory-ci-tick.yml` for 0.8.0.
- **Build and release.** Tag `rust-ci-runner-v0.7.0` then `v0.8.0` on `main`; the release workflow builds amd64 and arm64, smoke tests the digest, moves `latest`, creates the release. Cargo.toml and Cargo.lock root entry agree with the tag.
- **Deploy.** The tick takes the runner by digest from the plan job; the only new VM dependency is the `bw` zip (M1). Sequence per B1. Toml keys only after the tick runs the matching release (0.6.0 refuses them).
- **Infrastructure.** One fine-grained token (contents write, one repo, 90 days) in the plain Bitwarden lane; five vault keys; watch entry `id` and `secret_branches`; Environment `factory-ci` must allow `main`. Dispatcher is outside the repo (B2).
- **Capacity.** One scheduled row per project per period, capped at 10 minutes, serial tick, `max-parallel: 4`. Calls: one GET per scheduled project per tick (about 290 a day), about four per claim, against 5,000 an hour.
- **Cost.** No new spend: public repo minutes, public GHCR, one 46 MB download per run item. Hourly wasted runs only in the token-expiry and persistent-fault cases (M5).
- **Monitoring.** Lines in `contracts/loki-lines.md` plus the additions and alert names of B2, and the 5-minute heartbeat.

## Rollback path

1. Fastest stop, no deploy: remove `secret_branches` from the factory-monorepo watch entry (m6).
2. Revert the project toml keys (`[schedule]`, `schedule = true`, `vault`) in the project's repo.
3. Pin the runner: `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<previous release digest>`; clear it later to follow `latest` (B1).
4. Revert the `install bw` step and the Rust commits.
5. Claims stay as prereleases and tags in the watched repo; delete by hand if wanted: `gh release delete <tag> --cleanup-tag --yes`.

## Not verified

- Whether `RUNNER_IMAGE_DIGEST` is empty or set now, and the 0.6.0 digest.
- Whether rulesets are unavailable on this repo (taken from the owner's memory note).
- The `bw` zip pin, size, glibc need and flags; `releases/tags/<tag>` with slashes (R28); Loki retention; the dispatcher's identity and its alerting.
- The lint script was read, not run, against the new step.
