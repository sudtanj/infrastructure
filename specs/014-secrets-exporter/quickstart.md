# Quickstart: Secrets exporter (owner steps and first run)

Names below are fake. Never paste a real name or value into a spec, issue, commit or run input.

## Owner steps, once

0. Bitwarden, Machine accounts: count them. The free plan allows 3 and the repo already uses 2 (`BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_DOCKER`). If there are 3, delete one you do not use, or create the export account only for the run and delete it afterwards (the Environment secret then goes stale on purpose). Do not add a second token to an existing account: permissions belong to the account, so a second token on the read account would give the read path write access. Count projects too (free plan: 3).
1. Pick the target project. Today a pipeline reads exported keys only from `FACTORY_CI_BWS_PROJECT` (and from the docker project for `allow_docker`).
   - (b) A separate export project: the write token cannot touch the watch list or the clone token. Use this for the first dry runs and the throwaway write. Pipelines cannot read what it holds until a pipeline project points at it.
   - (a) The project pipelines read: exported values work in pipelines at once, and a leaked write token can overwrite every key there, including `FACTORY_CI_REPOS` and `FACTORY_CI_TOKEN` (the exporter itself refuses `FACTORY_CI*` names). If you choose (a), `README.md` loses the sentence "a project that holds only the four keys" (task T017) and this plan's security note applies.
   The target is one id in `FACTORY_CI_BWS_PROJECT_EXPORT`. There is no workflow input and no per-repo choice.
2. Back up the target project: Bitwarden web app, export the project's secrets, keep the file off the repo. Bitwarden keeps no value history, and the export always upserts.
3. Bitwarden: create a machine account with "Can read, write" on the target project only (list needs read, create and edit need write). Create its token with a 30 day expiry. To free a machine-account slot later, delete the account; revoking the token does not free it.
4. GitHub, repo `sudtanj/infrastructure`: create the Environment `factory-ci-export`. Deployment branches: custom, the single branch `main`. Required reviewer: you (one click per run, as for `factory-ci`). Read the settings back in the UI or with `gh api repos/sudtanj/infrastructure/environments/factory-ci-export` and confirm the branch policy and the reviewer.
5. In that Environment add these secrets:
   - `BWS_ACCESS_TOKEN`: the same read token the `factory-ci` Environment holds.
   - `BWS_ACCESS_TOKEN_EXPORT`: the write token from step 3.
   - `EXPORT_01` to `EXPORT_50`: one per value to export. Unused slots stay empty. Keep the total size of the values under 512 KiB (an oversized environment makes the step fail to start before the runner prints anything).
6. Add the variables `FACTORY_CI_BWS_PROJECT` (the read project, as in `factory-ci`), `FACTORY_CI_BWS_PROJECT_EXPORT` (the target project id: a UUID, not a name; `valid_project` refuses anything else), `FACTORY_CI_EXPORT_SLOTS` (for example `3:01-10`, entry number 3, slots 01 to 10) and, outside the US, `FACTORY_CI_BWS_SERVER_URL`. Variables show in the public step header. They are not secret. Re-check `FACTORY_CI_EXPORT_SLOTS` if you reorder the watch list: it is keyed by entry number.
7. Check that repository-level and organization-level Actions secrets hold nothing you would not want a branch outside the Environment to see: `gh secret list` and `gh secret list --org <org>`. The export step names only its own 52 secrets, but a stray repo secret is visible to any branch.
8. Protections: confirm the `main` ruleset is on (pull request required, code-owner review for `.github/**`, `rust-ci-runner/**` and `.specify/**`, no force-push, no deletion) and a tag ruleset for `rust-ci-runner-v*`. The Environment secrets are only as safe as the workflow file on `main`.
9. Confirm the Bitwarden value limit (the SDK says 25,000 characters).
10. Make sure the private repo is in the watch list (`FACTORY_CI_REPOS`) with an `id`. Note its entry number.
11. After release 0.6.0 is `latest` (Rollout in plan.md), add to the private repo's `.factory-ci.toml`:

    ```toml
    [export]
    EXPORT_01 = "NAME_ONE"
    EXPORT_02 = "NAME_TWO"
    ```

    Before 0.6.0 is `latest`, an older runner refuses an `[export]` table and fails that repo's pipeline.

## First run

The first run for every source is a dry run. The run title in the Actions list shows the inputs publicly: use the entry number, never a typed repo name, for the private repo. Dispatch, approve, wait for the run to finish, then dispatch the next: a third queued dispatch cancels the second.

1. Actions, `factory-ci-export`, Run workflow on `main`: `source` is the entry number, `folder` is `.`, `dry_run` on. Approve it.
2. Read the step header in the run log. It must show slot names and `***` for the secrets and tokens, no Bitwarden name. If a value or a Bitwarden name shows, stop and revoke the token.
3. Expect `[export] entry N`, then `[export] dry run: would create 2, would update 0, unchanged 0, skipped 0, failed 0`, and a green run. If `would update` is above 0 and you rotated nothing, stop: read the Environment secrets against Bitwarden before any real run. The real run makes GitHub the winner.
4. Throwaway write: map one fake name in the file (`EXPORT_01 = "NAME_THROWAWAY"`), set `EXPORT_01` to a fake 8-or-more-character value, run with `dry_run` off. Expect `created 1, updated 0, unchanged 0, skipped 0, failed 0`. Open the Bitwarden web app, confirm key, value and project. Change the value, run again: `updated 1`. Confirm the key is still in the target project, then delete it there.
5. Real names: run with `dry_run` off. Expect `created N, ...`. Run again: `created 0, updated 0, unchanged N, skipped 0, failed 0`.
6. Rotate: change one Environment secret and run again: `updated 1`.

## Failures you can read

| Line | Meaning |
| --- | --- |
| job red, no runner line, step 1 message | image has no `export-secrets`: wait for release 0.6.0 or clear `RUNNER_IMAGE_DIGEST` |
| job red before any runner line, step 2 | the step environment is too large, or `jq` is missing; check `gh secret list` sizes |
| `[runner] bad arguments` | `source` or `folder` is malformed |
| `[runner] repository not in the watch list` | not on the list, another owner, or no `id` |
| `[runner] no export table`, `export list is empty`, `export list refused` | file problem; nothing was written |
| `[runner] export allowlist unusable` | `FACTORY_CI_EXPORT_SLOTS` is missing or malformed |
| `[export] slot NN: not allowed` | the slot is outside this entry's allowance |
| `[export] slot NN: empty` | the slot has no value; skipped, not a failure |
| `[export] slot NN: too short`, `too long`, `refused` | the value fails the pipeline reader's rule (8 characters per line, no tab, no trailing newline) |
| `[export] slot NN: write failed` | Bitwarden refused or timed out, the deadline passed, or the run stopped; later slots count failed |
| `[runner] secret store rejected the access token` | a token is wrong, expired or out of scope |

## Stop and rollback

In this order: (1) `gh workflow disable factory-ci-export`; (2) revoke the export token and delete its machine account to free the slot; (3) read the last count line to see what changed; (4) restore overwritten values by hand from the backup of step 2; (5) only then clear `RUNNER_IMAGE_DIGEST` or re-pin it. The feature never deletes; remove a wrong secret in the Bitwarden web app. A pin to 0.5.0 breaks the export (it fails early at step 1) and also fails the `ci` run of any repo whose file has `[export]`: remove `[export]` before pinning.
