# Feature Specification: One folder per Docker image, published to Docker Hub on change

**Feature Branch**: `006-docker-images`

**Created**: 2026-12-27

**Status**: Draft

**Input**: User description: "Use Spec Kit to make `images/gh-runner` the place that hosts all Docker images. Change the folder name to reflect that. Every change in the folder triggers a Docker build and deploy for that specific change, publishing selectively to Docker Hub according to what changed."

## Who and why

The owner keeps Docker images in this repository. Today one image (`gh-runner`) has its own workflow, hard-wired to one path and to ghcr.io. A second image would need a copy of that workflow. The owner wants a folder that holds every image, where a change to one image's folder builds and publishes that image and nothing else, on Docker Hub under the `sudtanj` namespace.

Decisions the owner already made, treated here as fixed constraints:

- The folder `images/` becomes `docker-images/`. Each direct subfolder that holds a `Dockerfile` is one image, named after the folder.
- Docker Hub only, namespace `sudtanj`, for every image including `gh-runner`. ghcr.io publishing ends.
- "Deploy" means publish. Nothing redeploys the VM. The VM's image pin changes in a reviewed pull request, as it does today.
- The Docker Hub token already lives in Bitwarden Secrets Manager. GitHub keeps only `BWS_ACCESS_TOKEN`.

How the selection, login and workflow work is in [plan.md](./plan.md).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A merged change publishes only the images it touched (Priority: P1)

The owner merges a pull request that edits files under `docker-images/gh-runner/`. After the merge, `gh-runner` is built, smoke-tested and pushed to Docker Hub. An image whose folder was not touched is not built and not pushed.

**Why this priority**: this is the whole feature. Without it the owner keeps one workflow per image.

**Independent Test**: run the selection step on a list of changed paths and check which images it picks, then read the workflow text for the publish rules.

**Acceptance Scenarios**:

1. **AC-001** **Given** a push to `main` that changes only files in `docker-images/a/`, **When** the workflow selects images, **Then** the list is exactly `a`.
2. **AC-002** **Given** a push to `main` that changes files in two image folders, **When** the workflow selects images, **Then** both are listed once each and nothing else.
3. **AC-003** **Given** a push to `main` with a selected image, **When** the image builds and its smoke test passes, **Then** it is pushed as `docker.io/sudtanj/<name>:sha-<first 12 characters of the commit>` and the job summary shows its digest as `docker.io/sudtanj/<name>@sha256:<digest>`.
4. **AC-004** **Given** a push to `main` that changes no image folder, no image build, login or push step runs.
5. **AC-005** **Given** two selected images where one fails its build or smoke test, **When** the run ends, **Then** the other is still built and pushed, and the run is marked failed.

---

### User Story 2 - A pull request checks only what it changes, with no secrets (Priority: P1)

A pull request that edits one image folder builds and smoke-tests that image only. It reads no secret, logs in nowhere and pushes nothing, including a pull request from a fork.

**Why this priority**: the repository is public. A pull request is untrusted input and must not reach the Docker Hub credential.

**Independent Test**: read the workflow text and check which jobs and steps can run on a pull request, and which secrets they read.

**Acceptance Scenarios**:

1. **AC-006** **Given** a pull request that changes only `docker-images/a/`, **When** the workflow runs, **Then** only `a` is built and smoke-tested.
2. **AC-007** **Given** a pull request, **When** the workflow runs, **Then** no job reads `BWS_ACCESS_TOKEN` or any other secret, none logs in to Docker Hub and none pushes.
3. **AC-008** **Given** an image folder without `smoke.sh`, **When** it is built, **Then** a successful `docker build` is the whole check. **Given** a folder with `smoke.sh`, **Then** `smoke.sh` runs against the built image and a non-zero exit fails the job.

---

### User Story 3 - The owner rebuilds an image by hand (Priority: P2)

The owner starts the workflow manually and names one image, or leaves the name empty to build all of them. On `main` this publishes, from any other branch it only builds and tests.

**Why this priority**: it covers a failed publish, a base-image refresh and the first publish of an image that has not changed since this feature.

**Independent Test**: run the selection step with a dispatch input and check the list and the rejected inputs.

**Acceptance Scenarios**:

1. **AC-009** **Given** a manual run naming `a`, **When** images are selected, **Then** the list is exactly `a`.
2. **AC-010** **Given** a manual run with an empty name, **When** images are selected, **Then** every valid image is listed.
3. **AC-011** **Given** a manual run naming a folder that does not exist, has no `Dockerfile`, or is not a valid Docker repository name, **When** images are selected, **Then** the run fails with a message naming the input.

---

### User Story 4 - Adding an image is adding a folder (Priority: P2)

The owner creates `docker-images/<name>/Dockerfile` (and optionally `smoke.sh`). The next pull request builds it and the next merge publishes it, with no workflow edit.

**Why this priority**: it is the reason for the rename. It follows from US1 and US2 and needs no extra mechanism.

**Independent Test**: run the selection step with a path in a folder it has never seen.

**Acceptance Scenarios**:

1. **AC-012** **Given** a new folder with a `Dockerfile` and a valid name, **When** a change touches it, **Then** it is selected without any other file changing.
2. **AC-013** **Given** a changed folder with a `Dockerfile` whose name is not a valid Docker Hub repository name (for example `My Image`), **When** images are selected, **Then** the run fails naming the folder and builds nothing from that folder.

---

### User Story 5 - gh-runner moves to Docker Hub and the VM follows in a second step (Priority: P1)

`gh-runner` lives in `docker-images/gh-runner/`. Its first Docker Hub publish happens when this feature merges. The VM keeps running the ghcr image until a second, reviewed pull request pins the Docker Hub digest.

**Why this priority**: the real digest does not exist until the first publish, and the VM must never be pointed at an image that does not exist.

**Independent Test**: check that no tracked file outside spec history names `images/gh-runner` or ghcr.io after the second pull request, and that the VM script pins a `docker.io/sudtanj/gh-runner@sha256:` digest of 64 hex characters.

**Acceptance Scenarios**:

1. **AC-014** **Given** this feature merged, **When** its first run on `main` finishes, **Then** `gh-runner` is on Docker Hub and the summary gives its digest.
2. **AC-015** **Given** the follow-up pull request, **When** it merges, **Then** `scripts/vm/runner.sh` pins `docker.io/sudtanj/gh-runner@sha256:<digest>`, the pull-refusal message says the Docker Hub repository must be public, and no file under the workflows, scripts, tests or README names ghcr.io.
3. **AC-016** **Given** any merge of this feature, **When** it completes, **Then** nothing connects to the VM from the image workflow.

---

### Edge Cases

- **First push to a branch, force push, or unreachable previous commit**: the base commit is all zeros or cannot be fetched. The run treats it as "everything changed" and selects all images (**AC-017**).
- **The workflow file or the selection script changes**: all images are selected, because a change to how images are built can change every image (**AC-018**).
- **An image folder is deleted or renamed away**: the old path no longer has a `Dockerfile`, so it is skipped and the run does not fail (**AC-019**).
- **A subfolder has no `Dockerfile`** (shared files, notes): skipped, never an error (**AC-020**).
- **A file directly under `docker-images/`** (a README): not an image, ignored (**AC-021**).
- **Nested folders** (`docker-images/a/b/Dockerfile`): only direct subfolders are images; a change in `a/b/` counts as a change to `a` (**AC-022**).
- **A change outside `docker-images/`** (README, tests): selects nothing (**AC-023**).
- **A folder name with a space, newline, uppercase or a leading dash**: rejected as in AC-013; it never reaches a shell command unquoted (**AC-024**).
- **Two pushes in quick succession**: each push runs its own publish for its own changed images; a newer push does not cancel an older one that is publishing (**AC-025**).
- **A re-run of the same commit**: pushes `sha-<12>` again. The digest in the summary is the one to pin.
- **Docker Hub or Bitwarden is down, or the token is wrong**: the publish job fails before pushing, names which step failed, and prints no secret value (**AC-026**).
- **Only the changed image's smoke test fails**: nothing is pushed for that image.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: Every image MUST live in a direct subfolder of `docker-images/` that holds a `Dockerfile`, and its Docker Hub repository MUST be `sudtanj/<folder name>`.
- **FR-002**: The workflow MUST build only the images whose folder changed between the base and head commits: the pull request base, or the push's previous commit.
- **FR-003**: When the base commit is unknown, all zeros or cannot be fetched, the workflow MUST select all images.
- **FR-004**: A change to the image workflow or to the selection script MUST select all images.
- **FR-005**: A selected folder with no `Dockerfile` (including a deleted folder) MUST be skipped without failing. A changed folder with a `Dockerfile` and an invalid Docker repository name MUST fail the run with the folder name in the message.
- **FR-006**: A manual run MUST accept an optional image name; empty selects all, a named image selects that one, and an invalid or unknown name fails the run.
- **FR-007**: Each selected image MUST be built and, when `smoke.sh` exists in its folder, smoke-tested before anything is pushed.
- **FR-008**: Pull request jobs MUST NOT read a secret, log in to a registry or push, whether or not the pull request comes from a fork.
- **FR-009**: On `main`, each selected image that passed MUST be pushed as `docker.io/sudtanj/<name>:sha-<first 12 characters of the commit>`. No other tag is pushed. The job summary MUST give the pushed digest.
- **FR-010**: Only the publish job MAY read `BWS_ACCESS_TOKEN`. It MUST read it from a dedicated GitHub environment limited to `main`, and fetch the Docker Hub token from Bitwarden at run time. The token MUST NOT appear in any log, summary or file.
- **FR-011**: Jobs MUST hold the least permissions they need (`contents: read` only), check out with `persist-credentials: false`, pin every action by commit SHA, and pass image names to shell commands only as quoted environment variables, never by expression substitution into a script.
- **FR-012**: One image failing MUST NOT stop the other selected images from building or publishing.
- **FR-013**: The workflow MUST NOT publish to ghcr.io and MUST NOT redeploy the VM.
- **FR-014**: The VM pin in `scripts/vm/runner.sh` MUST move to `docker.io/sudtanj/gh-runner@sha256:<digest>` in a separate pull request after the first publish.
- **FR-015**: Dependabot MUST watch every image folder's `Dockerfile` for base-image updates.
- **FR-016**: `README.md`, `CLAUDE.md` and the constitution MUST describe the new layout and registry in the same pull request that changes them.

### Key Entities

- **Image**: a direct subfolder of `docker-images/` with a `Dockerfile`. Its name is the folder name. It may have a `smoke.sh`.
- **Selection**: the sorted list of image names a run builds, derived from the changed paths, the event and the manual input.
- **Published tag**: `sha-<12>` on `docker.io/sudtanj/<name>`, identified by its digest.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: A pull request that edits one image folder starts exactly one image build, whatever the number of images in `docker-images/`.
- **SC-002**: Adding a second image takes one new folder and no edit to any workflow, script or test.
- **SC-003**: After a merge that changes one image, the Docker Hub repository for every other image has no new tag.
- **SC-004**: Across the logs and summary of a publish run and a pull request run, the Docker Hub token and the Bitwarden access token appear zero times.
- **SC-005**: A reader can go from a merged change to the pushed digest by opening one job summary.

## Assumptions

- The Docker Hub repositories are created by the first push and are public, as the account default says. The access token has write scope.
- `BWS_ACCESS_TOKEN` for publishing belongs to a machine account that can read only the Docker Hub token secrets (`DOCKERHUB_TOKEN`, with `DOCKER_HUB_KEY` as fallback). The owner creates the GitHub environment and its secret before the merge. This is a one-time manual step, listed in [quickstart.md](./quickstart.md).
- Only `gh-runner` exists today. Other images are future work and are not specified here.
- Specs `001` and `002` are history. Their text keeps the old paths and ghcr references, except where a later feature says otherwise.
- Image-specific build arguments stay in each image's `Dockerfile`. The workflow passes one build argument, `GIT_REVISION`, to every image; an image that does not declare it ignores it.
- Out of scope: multi-arch builds, build caches, image signing, a `latest` tag, retention of old tags, redeploying the VM.
