# Research: 006-docker-images

No open clarifications. Each decision below is final for this feature.

## Change detection

- **Decision**: `git diff --name-only --no-renames BASE HEAD` in a `detect` job, after `git fetch --no-tags --depth=1 origin BASE`. A failed fetch, an empty base or 40 zeros selects all images.
- **Rationale**: a two-dot diff compares two trees, so shallow commits are enough. `--no-renames` lists both sides of a move. The hosted runner has `git`; dilu-runner does not.
- **Alternatives**: `dorny/paths-filter` and `tj-actions/changed-files` (third-party code, static per-image filter lists, the second had a supply-chain incident in 2025); `fetch-depth: 0` (full history for a tree comparison); per-folder `paths:` filters (cannot be generated).

## Tags

- **Decision**: `sha-<first 12 characters of the commit>` only. No `latest`.
- **Rationale**: the VM and every consumer pin a digest. A floating tag needs ordering guarantees the workflow does not give (two pushes finish out of order).
- **Alternatives**: `latest` plus `sha`: one more push step and a race for no consumer.

## GitHub environment

- **Decision**: new environment `docker-hub`, deployment branch `main`, one secret `BWS_ACCESS_TOKEN` of a dedicated read-only machine account scoped to the Docker Hub token secrets.
- **Rationale**: constitution II (one account per pipeline); PR jobs cannot satisfy the branch rule; the `vm` account reads GCP keys and the runner PAT.
- **Alternatives**: reuse `vm` (wider exposure); a repository secret (visible to every job that asks, including future PR jobs).

## Registry login

- **Decision**: `scripts/ci/dockerhub-login.sh`, adapted from the sibling repo's `.github/dockerhub-login.sh`: `bws` from the pinned dilu-runner via `docker run`, `jq` to pick the key, `docker login --password-stdin`.
- **Rationale**: it is already in use and keeps GitHub at one secret.
- **Alternatives**: `docker/login-action` with a repository secret (second CI secret); `dilu-env` as the step shell (needs the job to run in dilu-runner, which has no Docker daemon).

## Dependabot

- **Decision**: one `docker` entry with `directories: ['/docker-images/*']`.
- **Rationale**: a new image needs no config edit.
- **Alternatives**: one entry per image (edit per image, and a test update each time).

## Workflow file name

- **Decision**: `docker-images.yml`. The old name described one image.

## Superseded history

- `specs/001-*` and `specs/002-*` keep their paths and ghcr text. A one-line pointer goes into `specs/002-vm-gh-runner/spec.md`, and the one operational step in `specs/002-vm-gh-runner/quickstart.md` ("make the package public") is rewritten in PR 2.
