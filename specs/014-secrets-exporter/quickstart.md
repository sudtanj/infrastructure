# Quickstart: Secrets exporter (owner steps and first run)

Names below are fake. Never paste a real name or value into a spec, issue, commit or run input.

## Owner steps, once

0. Bitwarden, Machine accounts: count them. The free plan allows 3 and `BWS_ACCESS_TOKEN` and `BWS_ACCESS_TOKEN_DOCKER` use 2. If there are 3, delete one you do not use. Do not add a second token to an existing account: permissions belong to the account.
1. Back up what the export will write: Bitwarden web app, export the default project (and the docker project if an `allow_docker` entry will export). Bitwarden keeps no value history and the export always upserts. Keep the file off the repo.
2. Create a machine account with "Can read, write" on the default project (and the docker project if needed). Create its token with a 30 day expiry. Deleting the account frees the slot; revoking the token does not.
3. GitHub, repo `sudtanj/infrastructure`: create the Environment `factory-ci-export`. Deployment branches: custom, the single branch `main`. Required reviewer: you. Read the settings back in the UI or with `gh api repos/sudtanj/infrastructure/environments/factory-ci-export`.
4. Add these Environment secrets: `BWS_ACCESS_TOKEN` (the read token `factory-ci` holds), `BWS_ACCESS_TOKEN_EXPORT` (the write token), and `EXPORT_01`.. one per value (unused slots stay empty; keep the total under 512 KiB, or the step fails to start with no runner line).
5. Add the variables `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_DOCKER` (the project ids `factory-ci` uses, UUIDs) and, outside the US, `FACTORY_CI_BWS_SERVER_URL`. Variables show in the public step header; they are not secret.
6. Check repository-level and organization-level Actions secrets (`gh secret list`, `gh secret list --org <org>`): a branch outside the Environment can read those.
7. Tag protection for `rust-ci-runner-v*`. No `main` ruleset is required.
8. Confirm the Bitwarden value limit (the SDK says 25,000 characters).
9. For each new name: add it to the entry's `secrets` in `FACTORY_CI_REPOS` and set `secret_branches` (Bitwarden web app edit). The exporter refuses a name the entry does not list, because a pipeline would fail with "step secret not allowed". Note the entry number.
10. After release 0.6.0 is `latest`, add to the private repo's `.factory-ci.toml`:

    ```toml
    [export]
    EXPORT_01 = "NAME_ONE"
    EXPORT_02 = "NAME_TWO"
    ```

    Before 0.6.0 is `latest`, an older runner refuses an `[export]` table and fails that repo's pipeline.

An `allow_docker` entry exports into the docker project, every other entry into the default project. One run has one target.

## First run

The first run for every source is a dry run. The run title shows the inputs publicly: `source` is only a number. Dispatch, approve, wait for the run to finish, then dispatch the next: a third queued dispatch cancels the second.

1. Actions, `factory-ci-export`, Run workflow on `main`: `source` is the entry number, `folder` `.`, `dry_run` on. Approve.
2. Read the step header. It must show slot names and `***` only. If a value or a Bitwarden name shows, stop and revoke the token.
3. Expect `[export] entry N`, then `[export] dry run: would create 2, would update 0, unchanged 0, skipped 0, failed 0`, green. If `would update` is above 0 and you rotated nothing, stop and compare the Environment secrets with Bitwarden. The real run makes GitHub the winner.
4. Throwaway write: map one fake name that you first added to the entry's `secrets` (`EXPORT_01 = "NAME_THROWAWAY"`), set `EXPORT_01` to a fake value of 8 or more characters, run with `dry_run` off. Expect `created 1, ...`. Open the web app, confirm key, value and project. Change the value, run again: `updated 1`. Confirm the key is still in the project, then delete it.
5. Real names: run with `dry_run` off. Run again: `created 0, updated 0, unchanged N, skipped 0, failed 0`.
6. Rotate: change one Environment secret, run: `updated 1`.

## Failures you can read

| Line | Meaning |
| --- | --- |
| step 1 red, "runner image has no export-secrets" | wait for release 0.6.0 or clear `RUNNER_IMAGE_DIGEST` |
| step 2 red before any runner line | environment too large, or `jq` missing |
| `[runner] bad arguments` | `source` is not a number 1 to 100, or `folder` is bad |
| `[runner] repository not in the watch list` | no such entry, another owner, or no `id` |
| `[runner] no export table`, `export list is empty`, `export list refused` | file problem; nothing written |
| `[export] slot NN: not allowed` | the entry's `secrets` does not list that name (step 9) |
| `[runner] export project unusable` | the project variable for this entry is missing or not a UUID |
| `[export] slot NN: empty` | no value in that slot; skipped, not a failure |
| `[export] slot NN: too short`, `too long`, `refused` | the value fails the pipeline reader's rule: every non-blank line 8 characters or more, no tab, no trailing newline (a value pasted with a trailing newline is `refused`) |
| `[export] slot NN: write failed` | Bitwarden refused or timed out; rerun, the upsert is safe |
| `[runner] secret store rejected the access token` | a token is wrong, expired or out of scope |

## Stop and rollback

In this order: (1) `gh workflow disable factory-ci-export`; (2) revoke the export token and delete its machine account; (3) read the last count line to see what changed; (4) restore overwritten values by hand from the backup; (5) only then clear `RUNNER_IMAGE_DIGEST` or re-pin it. The feature never deletes; remove a wrong secret in the web app. A pin to 0.5.0 breaks the export (it fails at step 1) and fails the `ci` run of any repo whose file has `[export]`: remove `[export]` before pinning.
