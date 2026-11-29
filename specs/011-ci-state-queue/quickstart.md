# Quickstart: validating scheduled runs and the vault login

Nobody prints a value in any step below; checks read status codes, counts and names only. No agent runs `bws` or `bw` or reads a secret. Contracts: [factory-ci-toml](contracts/factory-ci-toml.md), [ledger](contracts/ledger.md), [config-files](contracts/config-files.md), [loki-lines](contracts/loki-lines.md).

## 1. Before the tag (CI proves it)

- `factory-ci-selftest` is green; the `rust-ci-runner` pipeline passes with the new test groups; `make lint` and the workflow lint pass.
- 0.7.0: `git diff --stat origin/main -- .github` is empty. 0.8.0: it lists only `factory-ci-tick.yml`.
- After each tag the release run finished and `docker pull` of the digest works.

## 2. Tick variable (owner, or an agent the owner approves in writing)

1. `gh variable get RUNNER_IMAGE_DIGEST`: record it in the pull request.
2. `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<digest>`.
3. Watch two ticks: `fail_tick=0`, the same statuses (`factory-ci`, `factory-ci/<project>`), no scheduled row, no new public line.
4. On any failure set the recorded digest back and report.

## 3. Owner actions

As the list in plan.md: entry `id` and `secret_branches`, the scoped token, the `main` ruleset, the release and tag trigger check, the Environment check, the vault item URI.

## 4. Canaries on the real repo (owner or approved agent; scratch project, no value printed)

| ID | Check | Expect |
|---|---|---|
| C1 | token scope: `POST releases` with the schedule token on the watched repo, then on another repo | 201 on the watched repo; 403 or 404 on the other |
| C2 | duplicate: create the same tag twice | 201, then 422 `already_exists` |
| C3 | lookup of a tag with `/`: `GET releases/tags/factory-ci-schedule/<project>/<stamp>-0` right after the create, 50 trials; then the `%2F` form | found every time; record which form works. If neither, switch the client to `matching-refs` plus `GET releases/{id}` |
| C4 | `PATCH` the body, `GET` it back; `GET matching-refs`, delete release then tag | body changed; the list shows the name; deletes return 204 |
| C5 | server time: `Date` header on a 404 lookup | present |
| C6 (0.8.0) | on the tick VM: `bw --version`; one scheduled scratch row with a canary vault item | version prints; the step holds only the declared variables; no `BW_*` name, no data directory; no value in any log |
| C7 | the two marked-step cases: push to the scratch project, then a scheduled row | push skips the marked step; the schedule runs only it |

If C3 fails both forms, the plan changes (R28), not the code under test.

## 5. First real runs

Loki: `{service_name="factory-ci", repo="sudtanj/factory-monorepo"}`, step `ci`.

1. Scratch project with `every = "15m"`: one `claim created` per slot, never twice, `claim passed`, a status only on the first run and on a flip.
2. Kill a run job mid-run: expect `claim stale break` after 3600 s and one retry.
3. Remove the schedule token key for one tick: `error` on `factory-ci-schedule/<project>`, the push context unchanged, no new row for `min(every, 1 h)`.
4. After 5 claims: 4 claim tags remain.
5. Lucky Pot: `every = "1d"`, `offset = "15m"`; expect the run between 00:15 and 00:30 UTC for 7 days (SC-010).

## 6. Rollback check

Remove the project keys; set the recorded digest back; confirm one tick passes; revert the workflow step and the Rust commits; delete claim releases by hand if wanted.

## 5b. Supervised manual run (owner or approved agent; no value printed)

Actions, workflow `factory-monorepo-ci`, Run workflow from `main` (write access to the infrastructure repo is required; that is the boundary).

1. 0.7.0, scratch project with a marked step that has no `vault`: inputs `entry`, `ref = main`, `project`, `step = <marked name>`. Expect: only that step and its needs run, a `manual run` Loki line, no claim release and no `factory-ci-schedule` status.
2. Refusals: the same with `ref` set to another branch, with an unmarked step name, and with an unknown name. Expect `step not allowed` and no container each time.
3. 0.8.0, Lucky Pot: `step = claim`. Expect the vault read (`vault candidates 1`), the step runs once, no value in the Actions log or Loki, no claim, no status.
