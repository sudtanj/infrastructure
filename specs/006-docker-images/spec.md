# Feature Specification: One folder per Docker image, published to Docker Hub on change

**Feature Branch**: `006-docker-images`

**Created**: 2026-12-27

**Status**: Draft, revised after the critic, security and devops reviews

**Input**: User description: "Use Spec Kit to make `images/gh-runner` the place that hosts all Docker images. Change the folder name to reflect that. Every change in the folder triggers a Docker build and deploy for that specific change, publishing selectively to Docker Hub according to what changed."

## Who and why

The owner keeps Docker images in this repository. Today one image (`gh-runner`) has its own workflow, hard-wired to one path and to ghcr.io. A second image would need a copy of that workflow. The owner wants a folder that holds every image, where a change to one image's folder builds and publishes that image and nothing else, on Docker Hub under the `sudtanj` namespace.

Decisions the owner already made, treated as fixed constraints:

- `images/` becomes `docker-images/`. Each direct subfolder that holds a `Dockerfile` is one image, named after the folder.
- Docker Hub only, namespace `sudtanj`, for every image including `gh-runner`. ghcr.io publishing ends.
- "Deploy" means publish. Nothing redeploys the VM. The VM's image pin changes in a reviewed pull request.
- The Docker Hub token lives in Bitwarden Secrets Manager under the key `DOCKERHUB_TOKEN`. GitHub holds only `BWS_ACCESS_TOKEN`.

How selection, login and the workflow work is in [plan.md](./plan.md).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A merged change publishes only the images it touched (Priority: P1)

The owner merges a pull request that edits files under `docker-images/gh-runner/`. After the merge, `gh-runner` is built, smoke-tested and pushed to Docker Hub. An image whose folder was not touched is not built and not pushed.

**Why this priority**: this is the feature. Without it the owner keeps one workflow per image.

**Independent Test**: run the selection script against a stub `git` and check the names it prints; read the workflow text for the publish rules.

**Acceptance Scenarios**:

1. **AC-001** **Given** a push to `main` that changes only files in `docker-images/a/`, **When** images are selected, **Then** the list is exactly `a`.
2. **AC-002** **Given** a push to `main` that changes two image folders, **When** images are selected, **Then** both are listed once each and nothing else.
3. **AC-003** **Given** a push to `main` with a selected image that passed its build and smoke test, **When** publish ends, **Then** `docker.io/sudtanj/<name>:sha-<first 12 characters of the commit>` exists and the step summary shows `docker.io/sudtanj/<name>@sha256:<digest>`.
4. **AC-004** **Given** a push to `main` that changes no image folder, **When** the run ends, **Then** it is green, nothing is built and no login or push happens.
5. **AC-005** **Given** two selected images where one fails its build or smoke test, **When** the run ends, **Then** the other is still built and pushed, and the run is marked failed.
6. **AC-006** **Given** a pushed image, **When** publish ends, **Then** the registry digest was checked against the push, and the image was inspected anonymously (no login), which proves the repository is public.
7. **AC-007** **Given** a built image whose ID no longer matches the one recorded at build time, **When** publish loads it, **Then** publish fails for that image and does not push it.

---

### User Story 2 - A pull request checks only what it changes, with no secrets (Priority: P1)

A pull request that edits one image folder builds and smoke-tests that image only. It reads no secret, logs in nowhere and pushes nothing, including a pull request from a fork.

**Why this priority**: the repository is public. A pull request is untrusted input and must not reach the Docker Hub credential.

**Independent Test**: read the workflow text and check which jobs can run on a pull request, which secrets they read and what they execute.

**Acceptance Scenarios**:

1. **AC-008** **Given** a pull request that changes only `docker-images/a/`, **When** the workflow runs, **Then** only `a` is built and smoke-tested.
2. **AC-009** **Given** a pull request, **When** the workflow runs, **Then** no job reads `BWS_ACCESS_TOKEN` or any other secret, none uses a deployment environment, none logs in to a registry and none pushes.
3. **AC-010** **Given** an image folder without `smoke.sh`, **When** it is built, **Then** the build succeeding and the image existing is the whole check. **Given** a folder with `smoke.sh`, **Then** `smoke.sh` runs against the built image and a non-zero exit fails that image.
4. **AC-011** **Given** the publish job, **When** it runs, **Then** it runs no `smoke.sh`, no `Dockerfile` build and no repository script other than the login script, so repository-controlled code never shares a machine with the token.

---

### User Story 3 - The owner rebuilds an image by hand (Priority: P2)

The owner starts the workflow manually and names one image, or leaves the name empty to build all of them. On `main` this publishes; from any other branch it only builds and tests. This is also the runbook when a publish fails.

**Why this priority**: it covers a failed publish and the first publish of an image that did not change.

**Independent Test**: run the selection script with a dispatch input and check the list and the rejected inputs.

**Acceptance Scenarios**:

1. **AC-012** **Given** a manual run naming `a`, **When** images are selected, **Then** the list is exactly `a`.
2. **AC-013** **Given** a manual run with an empty name, **When** images are selected, **Then** every valid image is listed.
3. **AC-014** **Given** a manual run naming a folder that does not exist, has no `Dockerfile`, or is not a valid Docker repository name, **When** images are selected, **Then** the run fails with a message that quotes the input safely.

---

### User Story 4 - Adding an image is adding a folder (Priority: P2)

The owner creates `docker-images/<name>/Dockerfile` (and optionally `smoke.sh`). The next pull request builds it and the next merge publishes it, with no workflow edit. The Docker Hub repository is created public beforehand.

**Why this priority**: it is the reason for the rename. It follows from US1 and US2.

**Independent Test**: run the selection script on a path in a folder it has not seen.

**Acceptance Scenarios**:

1. **AC-015** **Given** a new folder with a `Dockerfile` and a valid name, **When** a change touches it, **Then** it is selected with no other file changed.
2. **AC-016** **Given** a changed folder with a `Dockerfile` whose name is invalid (a space, a newline, uppercase, a leading or trailing separator), **When** images are selected, **Then** the run fails, and the message prints the name escaped, never raw.

---

### User Story 5 - gh-runner moves to Docker Hub (Priority: P1)

`gh-runner` lives in `docker-images/gh-runner/`. Its first Docker Hub publish happens when this feature merges. This pull request is done when it merges green and that first publish succeeds, including the anonymous inspect.

**Why this priority**: the real digest does not exist until the first publish.

**Independent Test**: the first run on `main` after the merge.

**Acceptance Scenarios**:

1. **AC-017** **Given** this feature merged, **When** its first run on `main` finishes, **Then** `gh-runner` is on Docker Hub, its digest is in the summary, and the anonymous inspect passed.
2. **AC-018** **Given** this feature merged, **When** the run completes, **Then** nothing connects to the VM and `scripts/vm/runner.sh` is unchanged.
3. **AC-019** **Given** the default `GH_RUNNER_DOCKERFILE` path in `scripts/ci/gh-runner-api.sh`, **When** the tests run, **Then** that path names an existing file.

**Follow-up, outside this pull request's acceptance (PR 2)**: pin `scripts/vm/runner.sh` to `docker.io/sudtanj/gh-runner@sha256:<digest>`, update the pull-refusal message and the `tests/vm-runner.sh` expectations. The PR 2 description states the current ghcr digest (`sha256:bd41e87b...dd27`, as in `runner.sh` today) for rollback, and keeps the ghcr package until the Docker Hub pin has run stable.

---

### Edge Cases

- **First push to a branch, force push, unreachable or malformed previous commit**: a base of all zeros, empty, not 40 hex, or one that cannot be fetched selects all images (**AC-020**).
- **The workflow file or the selection script changes**: on a pull request or a manual run all images are selected; on a push to `main` they are not, so an action bump does not republish every image (**AC-021**).
- **An image folder is deleted or renamed away, or a subfolder has no `Dockerfile`**: skipped, never an error (**AC-022**).
- **A file directly under `docker-images/`, or a path outside it**: not an image, selects nothing (**AC-023**).
- **Nested folders** (`docker-images/a/b/...`): a change there counts as a change to `a` (**AC-024**).
- **A folder name with a newline or a space**: rejected like AC-016. A changed path containing a newline is read intact (NUL-separated diff) (**AC-025**).
- **A dispatch and a push on the same commit**: neither cancels or replaces the other (**AC-026**).
- **Docker Hub or Bitwarden is down, or the token is wrong**: publish fails before pushing, says which step failed, and prints no secret (**AC-027**).
- **The machine account reads no secret or more than one secret keyed `DOCKERHUB_TOKEN`**: login fails closed. Other keys are ignored (**AC-028**).
- **A re-run of the same commit**: pushes `sha-<12>` again. The digest in the summary is the one to pin.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: Every image MUST live in a direct subfolder of `docker-images/` that holds a `Dockerfile`; its repository is `docker.io/sudtanj/<folder>`.
- **FR-002**: The workflow MUST select only images whose folder changed between the base and head commits: the parent of the pull request's merge commit, or the push's previous commit.
- **FR-003**: A base that is all zeros, empty, not 40 hex characters or unfetchable MUST select all images.
- **FR-004**: A change to the workflow file or the selection script MUST select all images on `pull_request` and `workflow_dispatch`, and MUST NOT on `push`.
- **FR-005**: A folder with no `Dockerfile` MUST be skipped. A folder with a `Dockerfile` and a name that does not match `^[a-z0-9]+([_-][a-z0-9]+)*$` MUST fail the run. Names are printed only escaped.
- **FR-006**: A manual run MUST accept an optional image name: empty selects all, a name selects that one, an invalid or unknown name fails before anything is written.
- **FR-007**: Each selected image MUST be built; if `smoke.sh` exists it MUST run against the built image; if not, `docker image inspect` on the built image is the check. One image failing MUST NOT stop the others, and the run MUST end failed.
- **FR-008**: The `build` job MUST run on every event, read no secret, use no environment, and exit green on an empty selection.
- **FR-009**: On `main`, the `build` job MUST save each passed image and its image ID as a one-day artifact. The `publish` job MUST run only on `main`, only when that artifact has images, and MUST load each image and check its ID against the recorded one. The ID check detects a corrupt or truncated artifact; it is not a defence against a hostile one, because only `main`-branch code produces the artifact and that is the trust anchor. Publish tags the push ref from the verified ID, not from a tag in the tar.
- **FR-010**: `publish` MUST push `docker.io/sudtanj/<name>:sha-<first 12 characters of the commit>` and no other tag, verify each pushed digest against the registry, log out, remove its Docker config, inspect each digest anonymously, and write the digests to the step summary.
- **FR-011**: Only `publish` MAY read `BWS_ACCESS_TOKEN`, only in the login step, the repository secret shared with the other workflows, in the job gated by the environment `docker-hub` restricted to `main`. The Docker Hub token MUST come from the one Bitwarden secret keyed `DOCKERHUB_TOKEN` and MUST NOT appear in any log, summary or file in the workspace.
- **FR-012**: `publish` MUST NOT run a `Dockerfile` build, a `smoke.sh` or any repository script other than the login script.
- **FR-013**: Jobs MUST hold only `contents: read`, check out with `persist-credentials: false`, pin every action by commit SHA, and receive image names only through quoted environment variables, never by expression substitution into a script.
- **FR-014**: The workflow MUST NOT publish to ghcr.io and MUST NOT redeploy the VM.
- **FR-015**: Dependabot MUST watch every image folder's `Dockerfile` without a per-image config edit.
- **FR-016**: `README.md` and `CLAUDE.md` MUST describe the new layout and registry in this pull request.

### Key Entities

- **Image**: a direct subfolder of `docker-images/` with a `Dockerfile`; the name is the folder name; may have `smoke.sh`.
- **Selection**: the sorted names a run builds.
- **Published tag**: `sha-<12>` on `docker.io/sudtanj/<name>`, identified by its digest.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: A pull request that edits one image folder builds exactly one image, whatever the number of images in `docker-images/`.
- **SC-002**: Adding a second image takes one new folder and no edit to any workflow, script, test or Dependabot file.
- **SC-003**: After a merge that changes one image, no other repository under the namespace has a new tag.
- **SC-004**: Across the logs and summaries of one publish run and one pull request run, the Docker Hub token and the Bitwarden access token appear zero times.
- **SC-005**: A reader goes from a merged change to the pushed digest by opening one job summary.

## Assumptions

- The owner does these once before the merge, listed in [quickstart.md](./quickstart.md): the `docker-hub` environment, the Bitwarden secret `DOCKERHUB_TOKEN`, readable by the shared `BWS_ACCESS_TOKEN` account, an account-wide Read and Write Docker Hub token without Delete, the Docker Hub repository `sudtanj/gh-runner` created public, a branch ruleset on `main`, Dependabot auto-merge off, and approval required for fork pull request workflows.
- Images carry only content that is already public in this repository. The one-day build artifact is readable by anyone who can read the repository's runs, which is acceptable for that reason.
- Only `gh-runner` exists today.
- Specs `001` and `002` stay as written, as history.
- The workflow passes one build argument, `GIT_REVISION`, to every image; an image that does not declare it ignores it.
- Out of scope: multi-arch builds, build caches, image signing, a `latest` tag, tag retention, redeploying the VM, the VM re-pin (PR 2).
