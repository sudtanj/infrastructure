# Quickstart: 007-feiyi-image

Names below are placeholders; no value goes in the repository. The checker needs no secret, no App and no extra environment.

## Owner steps, in this order

1. Task T001 passes in a scratch repository (see tasks). If it fails, stop: the plan's fallback appendix applies.
2. Settings, Actions, General: allow GitHub Actions to create and approve pull requests.
3. Settings, Rules: confirm the `main` ruleset requires a pull request with 0 approvals, no "up to date" requirement, no signed-commit requirement, no bypass, no force push.
4. Settings, Actions, General, fork pull request workflows: choose "Require approval for all outside collaborators".
5. Settings, Actions, General, workflow permissions: set the default token to read-only.
6. Docker Hub: `sudtanj/feiyi` exists and is public; the 006 `docker-hub` environment covers it.
7. Protect the feiyi release pipeline in `sudtanj/feiyi`: the `latest` release has no build attestation, so whoever can edit that release can ship to the image. Limit write access, require two-factor sign-in, protect the release workflow, and consider adding build attestations (then `io_hash` can verify them).
8. Merge 006, then 007. The push run publishes `sha-<12>` and the three feiyi tags. Confirm the summary and the anonymous inspects.
9. Start the checker once by hand on `main` with `FEIYI_AUTOMERGE` unset: `gh workflow run feiyi-versions.yml`. This is the live proof of the `gpg` check and every fetch. Read the run: green with no change, or a bump pull request with `test`, `build` and `scope` dispatched. A red run with nothing changed is a wrapper bug: fix it before going on.
10. Throwaway downgrade bump, with `FEIYI_AUTOMERGE` still unset: in a pull request set one version in `versions.env` to an older release and merge it by hand, then start the checker. It opens one pull request from `bot/feiyi-versions` assigned to you and dispatches `test`, `build` and `scope`. Wait until each has reported once.
11. Add `test`, `build` and `scope` to the ruleset as required checks, choosing GitHub Actions as the source (integration id 15368). Start the checker again: it finds the open pull request, takes the existing branch head, and reads and logs the ruleset. Check the log shows the three names with the Actions id and that the author string and check runs parsed. If the rules API shows no integration id, stop and tell the planner: the matching rule changes before step 12. Then merge the pull request by hand.
12. Only then: Settings, General: enable "Allow auto-merge" and "Automatically delete head branches".
13. Set the repository variable `FEIYI_AUTOMERGE` to `true`. Until it is set, the checker opens bump pull requests, runs their checks, and leaves the merge to you.

Owner rule, not a control: before any manual merge of a pull request from a human or from `bot/feiyi-versions`, read the diff of `.github/`, `tests/` and `scripts/ci/`. `scope` and the tests run from the pull request's own files, and a commit pushed to an armed bot pull request is not blocked by the checker (plan R12).

## Validate on the branch (no Docker)

```bash
for t in tests/*.sh; do bash "$t" || break; done
```

Expected: each script ends with an `ok` line.

## Validate on GitHub

1. A pull request that edits `docker-images/feiyi/versions.env` builds `feiyi` and runs `smoke.sh`; `publish` is skipped.
2. A pull request that edits a README only: `build`, `test` and `scope` report green and nothing is built.
3. After step 13, with the seed current: the run ends green with no pull request. The first real bump arrives when upstream releases a new version past the 72-hour cooldown. Expect `test`, `build` and `scope` green, a squash merge, then a publish run on `main` started by the next daily backstop (start the checker by hand to see it sooner).

## Runbook

- Pause: `gh workflow disable feiyi-versions.yml`. Resume: `gh workflow enable feiyi-versions.yml`.
- Monthly: `gh workflow list --all` and look for `disabled_inactivity`; enable it again if present.
- The checker run is red every day while the pins on `main` have no published image (after a bump merge, until the backstop dispatch lands). That is expected for a day. Red twice in a row with a missing tag means the publish did not work: read the last `docker images` run on `main`, fix it, start it by hand with image `feiyi`.
- A stale pin (a bump that never merges) leaves the backstop red daily. Merge or close the pull request.
- Bump pull request red: read `build`, `test` or `scope`. A new Claude Code or Codex version failing smoke waits for the next release; a feiyi hash mismatch heals on the next run.
- Bump pull request green and never merges: `FEIYI_AUTOMERGE`, the "Allow auto-merge" setting or the required-check names. Merge by hand.
- Roll back an image: revert the `versions.env` and `tags` change (Claude and Codex URLs are immutable), or `docker buildx imagetools create -t docker.io/sudtanj/feiyi:latest docker.io/sudtanj/feiyi@<previous digest>`.
- Add another image with pins or tags: put `versions.env` or `tags` in its folder; the 006 workflow needs no edit.
