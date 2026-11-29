# Quickstart: validating scheduled runs and the vault login

Nobody prints a value in any step below; checks read status codes, counts and names only. No agent runs `bws` or `bw` or reads a secret. Contracts: [factory-ci-toml](contracts/factory-ci-toml.md), [ledger](contracts/ledger.md), [config-files](contracts/config-files.md), [loki-lines](contracts/loki-lines.md).

## 1. Before the tag (CI proves it)

- `factory-ci-selftest` is green; the `rust-ci-runner` pipeline passes with the new test groups; `make lint` and the workflow lint pass.
- 0.7.0: `git diff --stat origin/main -- .github` is empty. 0.8.0: it lists only `factory-ci-tick.yml`.
- After the merge, dispatch `factory-monorepo-ci` for project `rust-ci-runner` (the process groups run only there); green before the tag, never "green before merge". After each tag the release run finished and `docker pull` of the digest works.

## 2. Tick variable, pin-first (owner, or an agent the owner approves in writing)

1. Record the previous release's digest before tagging: `docker buildx imagetools inspect ghcr.io/sudtanj/rust-ci-runner:<previous> --format '{{.Manifest.Digest}}'` (0.6.0 for the 0.7.0 release, 0.7.0 for 0.8.0). Put it in the pull request. Tell feature 012's owner.
2. Pin it: `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<previous digest>`, so the tag cannot reach the tick or the manual workflow.
3. Tag `rust-ci-runner-v<new>` on the green `main` commit; read the new digest from the release summary line "Optional rollback pin".
4. Pin the new digest: `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<new digest>`. Watch two ticks: `fail_tick=0`, the same statuses (`factory-ci`, `factory-ci/<project>`), no scheduled row, no new public line.
5. Clear the variable (`gh variable delete RUNNER_IMAGE_DIGEST`) so the tick and the manual workflow follow `latest` again.
6. On any failure set the recorded digest back with step 2's command. Never an empty value, never `latest`.

## 3. Owner actions

As the list in plan.md: entry `id` and `secret_branches`, the scoped token, the `main` ruleset, the release and tag trigger check, the Environment check, the vault item URI.

## 4. Canaries on the real repo (owner or approved agent; scratch project, no value printed)

| ID | Check | Expect |
|---|---|---|
| C1 (scratch project name, never a real one; delete claims after with `--cleanup-tag`) | token scope: `POST releases` with the schedule token on the watched repo, then on another repo | 201 on the watched repo; 403 or 404 on the other |
| C2 | duplicate: create the same tag twice | 201, then 422 `already_exists` |
| C3 | lookup of a tag with `/`: `GET releases/tags/factory-ci-schedule/<project>/<stamp>-0` right after the create, 50 trials; then the `%2F` form | found every time; record which form works. If neither, switch the client to `matching-refs` plus `GET releases/{id}` |
| C4 | `PATCH` the body, `GET` it back; `GET matching-refs`, delete release then tag | body changed; the list shows the name; deletes return 204 |
| C5 | server time: `Date` header on a 404 lookup | present |
| C6 (0.8.0) | on the tick VM: `bw --version`; one scheduled scratch row with a canary vault item | version prints; the step holds only the declared variables; no `BW_*` name, no data directory; no value in any log |
| C7 | the two marked-step cases: push to the scratch project, then a scheduled row | push skips the marked step; the schedule runs only it |
| C8 | merge gate: `GET rules/branches/main`, `GET rulesets/{id}` and `GET branches/main/protection` with `FACTORY_CI_TOKEN`; then `gh api repos/sudtanj/factory-monorepo/rulesets` | record which answer the token can read and whether this plan offers rulesets; if none can pass, set `accept_unprotected_main = true` knowingly |
| C8b | with the schedule token: `PATCH git/refs/heads/main` and a direct push to `main` | both refused when `main` is protected (skip with the key set) |
| C9 | token expiry header: `gh api -i` with the schedule token | `github-authentication-token-expiration` present |
| C10 | results: a scratch marked step prints a declared line, then a near-miss | only the declared line reaches Loki and the status |

If C3 fails both forms, the plan changes (R28), not the code under test.

## 5. First real runs

Loki: `{service_name="factory-ci", repo="sudtanj/factory-monorepo"}`, step `ci`.

1. Scratch project with `every = "15m"`: one `claim created` per slot, never twice, `claim passed`, a status only on the first run and on a flip.
2. Kill a run job mid-run: expect `claim stale break` after 3600 s and one retry.
3. Remove the schedule token key for one tick: `error` on `factory-ci-schedule/<project>`, the push context unchanged, no new row for `min(every, 1 h)`.
4. After 5 claims: 4 claim tags remain.
5. Lucky Pot: `every = "1d"`, `offset = "15m"`; expect the run between 00:15 and 00:30 UTC for 7 days (SC-010).

## 5b. Supervised manual run (owner or approved agent; no value printed)

Actions, workflow `factory-monorepo-ci`, Run workflow from `main` (write access to the infrastructure repo is required; that is the boundary).

1. 0.7.0, scratch project with a marked step that has no `vault`: inputs `entry`, `ref = main`, `project`, `step = <marked name>`. Expect: only that step and its needs run, a `manual run` Loki line, no claim release and no `factory-ci-schedule` status.
2. Refusals: the same with `ref` set to another branch, with an unmarked step name, and with an unknown name. Expect `step not allowed` and no container each time.
3. 0.8.0, Lucky Pot: `step = claim`. Expect the vault read (`vault candidates 1`), the step runs once, no value in the Actions log or Loki, no claim, no status.

## 6. Rollback

Fastest stop, no deploy: remove `secret_branches` from the watch entry in the Bitwarden value; the gate then ignores the schedule from the next tick (`schedule ignored <n>`).
Full rollback, in this order: (1) revert the project toml keys (`[schedule]`, `schedule = true`, `results`, `vault`), because 0.6.0 refuses them and would fail the whole project, push rows included; (2) remove `accept_unprotected_main` from the watch entry, because 0.6.0 refuses the key; (3) pin the recorded previous digest (`gh variable set RUNNER_IMAGE_DIGEST --body sha256:<recorded>`); confirm one tick passes; (4) revert the `install bw` step, the `step` input and the Rust commits. 0.8.0 to 0.7.0 is benign: a vault row ends `vault unavailable`. Claims stay as prereleases and tags; delete by hand with `gh release delete <tag> --cleanup-tag --yes`.

## 7. Runbooks

- A failed slot is final for its period. To run it again: `gh release delete factory-ci-schedule/<project>/<slot>-0 --cleanup-tag --yes` in the watched repo; the next tick plans the slot again. The same command frees a stale `r` before the hour passes.
- Token rotation (the 90-day token, reminder 14 days before; the runner also logs `schedule token expires in <n> days`): create the new token, change the Bitwarden value; the next row picks it up, no deploy.
- Scheduled `error` on the tip of `main`: test-gate checks read named contexts (`factory-ci`, `factory-ci/<project>`), never the combined state.
- Cap budget (the 10-minute cap, measured on the first scheduled run, accepted only under 7 minutes): image pull happens before the claim and outside the cap; inside it count step start, `install`, the login and the step itself. Record each in the README table. When the cap fires the claim is `f`.
