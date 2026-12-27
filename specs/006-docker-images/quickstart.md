# Quickstart: 006-docker-images

## Owner prerequisites (all before merging PR 1)

1. In the GitHub repository settings, create the environment `docker-hub` and restrict its deployment branches to `main`.
2. In Bitwarden Secrets Manager, create a project that holds only the secret keyed `DOCKERHUB_TOKEN`. Create a machine account with read access to that project only. Store its access token as the secret `BWS_ACCESS_TOKEN` of the `docker-hub` environment.
3. Create a Docker Hub access token with Read and Write scope, account-wide so it can create repositories, and without Delete. Save it as `DOCKERHUB_TOKEN`.
4. On Docker Hub, create `sudtanj/gh-runner` as a public repository.
5. Add a ruleset on `main`: pull request required, no bypass, force push and deletion blocked.
6. Keep Dependabot auto-merge off.
7. In the Actions settings, set "Require approval for all outside collaborators" for fork pull request workflows.

## Validate on the branch (no secrets, no Docker)

```bash
bash tests/public.sh && bash tests/repo.sh && bash tests/image.sh && bash tests/detect-images.sh && bash tests/vm-runner.sh
```

Expected: each script ends with an `ok` line.

## Validate on GitHub

1. Open a pull request that edits one file in `docker-images/gh-runner/`. `build` builds `gh-runner` only. `publish` is skipped and no `docker-hub` deployment appears.
2. Merge PR 1. `build` selects `gh-runner`, `publish` shows `docker.io/sudtanj/gh-runner@sha256:...` in its summary, and the anonymous inspect step passes. PR 1 is done here.
3. A change that touches only the README starts no image run.

## Runbook: a publish failed

Run the workflow from `main` with `workflow_dispatch`, leaving `image` empty to rebuild all images or naming one folder. Check the step that failed:

- login: the environment secret, the Bitwarden project (exactly one secret, `DOCKERHUB_TOKEN`) or the Hub token.
- push: the repository exists and the token has Write scope.
- anonymous inspect: the Docker Hub repository is private; make it public.

## Add an image

Create `docker-images/<name>/Dockerfile` and, optionally, `smoke.sh` (it receives the built image tag as `$1`). The name must match `^[a-z0-9]+([._-][a-z0-9]+)*$`. Create `sudtanj/<name>` as a public repository on Docker Hub, then open a pull request.

## PR 2 (follow-up, not part of PR 1's acceptance)

Pin `scripts/vm/runner.sh` to the digest from the first publish summary. In the PR description, give the current ghcr digest for rollback and keep the ghcr package until the Docker Hub pin has run stable.
