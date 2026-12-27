# Quickstart: 006-docker-images

## Owner prerequisites (once, before merging PR 1)

1. In Bitwarden Secrets Manager, create a machine account that can read only the secrets keyed `DOCKERHUB_TOKEN` and `DOCKER_HUB_KEY` (read-only). Create an access token for it.
2. In the GitHub repository settings, create the environment `docker-hub`. Set deployment branches to `main` only. Add one environment secret named `BWS_ACCESS_TOKEN` with that access token.
3. Check that the Docker Hub account creates new repositories as public, and that the Hub token has write scope.

## Validate on the branch (no secrets, no Docker)

```bash
bash tests/public.sh && bash tests/repo.sh && bash tests/image.sh && bash tests/detect-images.sh && bash tests/vm-runner.sh
```

Expected: every script ends with an `ok` line.

## Validate on GitHub

1. Open a pull request that edits one file in `docker-images/gh-runner/`. The `build` job runs once, for `gh-runner`. No `publish` job and no `docker-hub` deployment appears.
2. Merge PR 1. The push run lists `gh-runner` in `detect`, then `publish` shows `image digest: docker.io/sudtanj/gh-runner@sha256:...` in its summary.
3. If `publish` failed at login, fix the environment, then run the workflow from `main` with the `image` input empty.
4. On Docker Hub, `sudtanj/gh-runner` has a `sha-<12>` tag and is public.
5. Merge a change that touches only the README. No image run starts.

## Re-pin the VM (PR 2)

Put the digest from step 2 into `scripts/vm/runner.sh` as `docker.io/sudtanj/gh-runner@sha256:<digest>`, update the matching tests and docs (plan, PR 2), and merge. The next `vm-setup` run pulls it.

## Add an image

Create `docker-images/<name>/Dockerfile`, optionally `smoke.sh` (it receives the built image tag as `$1`). The name must match `^[a-z0-9][a-z0-9_-]{1,62}$`. Open a pull request.
