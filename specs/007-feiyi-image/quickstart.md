# Quickstart: 007-feiyi-image

Names below are placeholders; no value goes in the repository.

## Owner setup, part one (before merging 007)

1. Docker Hub: `sudtanj/feiyi` exists and is public. The 006 `docker-hub` environment and its token cover it (account-wide Read and Write, no Delete).
2. GitHub App: Settings, Developer settings, New GitHub App. No webhook. Repository permissions: Contents write, Pull requests write, Metadata read. Nothing else, in particular no Workflows. "Only on this account". Generate a private key. Install it on this repository only.
3. Bitwarden Secrets Manager: a new project holding exactly two secrets, `FEIYI_BOT_APP_ID` (the App id) and `FEIYI_BOT_APP_KEY` (the whole PEM). A new machine account with read access to that project only.
4. GitHub: create the environment `feiyi-checker`, deployment branches `main` only. Add its secret `BWS_ACCESS_TOKEN` with the new machine account's token.
5. Settings, Actions: keep "Require approval" for fork pull requests as in 006.

## Owner setup, part two (after 007 merged and the first feiyi publish is confirmed)

6. Settings, General: enable "Allow auto-merge" and "Automatically delete head branches".
7. The `main` ruleset: add the required status checks `test`, `build`, `guard` (the check names, from the Actions integration). Keep no bypass, no force push, no deletion, pull request required.
8. Do part two after the merge: `guard` does not exist before it, and a required missing check blocks every pull request.

## Validate on the branch (no secrets, no Docker)

```bash
bash tests/public.sh && bash tests/repo.sh && bash tests/image.sh && bash tests/detect-images.sh \
  && bash tests/image-meta.sh && bash tests/feiyi-resolve.sh && bash tests/bot-pr-guard.sh && bash tests/vm-runner.sh
```

Expected: each script ends with an `ok` line.

## Validate on GitHub

1. A pull request that edits `docker-images/feiyi/versions.env` builds `feiyi` and runs `smoke.sh`. `publish` is skipped.
2. Merge 007. The run publishes `sha-<12>`, `latest` and `claude-<v>-codex-<v>`; the summary lists the digest and the three tags and each anonymous inspect passes.
3. After part two, change one pin to an older version in a throwaway pull request and merge it. Start `feiyi versions` by hand. Expect one pull request from `bot/feiyi-versions` with `guard`, `build` and `test` green and auto-merge enabled, then a push run that publishes.
4. Open a pull request that edits a README only. `build` and `guard` report green and nothing is built.

## Runbook

- Checker run red at "token": the Bitwarden project holds exactly the two keys, the App is installed on this repository, the environment secret is the right machine account.
- Checker run red with "bot pull request older than 48 hours": open the pull request, read why `build` is red (a new Claude Code or Codex version failing smoke, or feiyi re-rolled), fix by hand or wait for the next bump.
- Bump pull request green but never merges: auto-merge setting, or `guard` not reported (R2). Merge by hand.
- Merged but nothing published (R3): start `docker images` by hand on `main`, image `feiyi`.
- `latest` is behind (R1): start `docker images` by hand on `main`, image `feiyi`.
- Add another image with versions or tags: put `versions.env` and `tags` in its folder; the 006 workflow needs no edit.
