# Infrastructure Constitution

This public, MIT-licensed repository holds sudtanj's infrastructure scripts and CI workflows.
Its defaults, names and limits fit one owner. Anyone may read, fork and reuse it, with no
promise of support or stable interfaces.

## Core Principles

### I. dilu-runner by Default

- Every CI job MUST run inside `docker.io/sudtanj/dilu-runner`, pinned by digest
  (`docker.io/sudtanj/dilu-runner@sha256:...`). On GitHub Actions that means `container:` on
  every job; on other vendors, the job image.
- Scripts MUST run on what the image provides: static bash 5.3 builtins, `bws` and `dilu-env`.
  The image has no coreutils, package manager, `curl` or `git`. A script that needs another tool
  MUST justify it in the feature's `plan.md` (Complexity Tracking) and say where the tool comes
  from.
- A step that needs secrets MUST load them through `dilu-env`, list the keys it needs in
  `DILU_KEYS`, and set `BWS_ACCESS_TOKEN` on that step only, never on the job.
- Moving to a new dilu-runner digest is one change that updates every pin together.
- A job MAY run in another image only when it needs a tool dilu-runner cannot hold. The image
  MUST be pinned by digest, the feature's `plan.md` Complexity Tracking MUST name the tool and the
  image, and `tests/repo.sh` MUST allowlist the image by job name. Such a job has no `dilu-env`.
  It MAY read only `BWS_ACCESS_TOKEN`, set on the single step that loads Bitwarden secrets with
  `bitwarden/sm-action` pinned by commit SHA, and it MUST read every other secret and setting
  from Bitwarden. After that step, only `google-github-actions/auth` and the job's own `run`
  steps may follow; no other third-party action.

Rationale: one small, known image makes every job reproducible and keeps secret handling in one
audited place, whichever CI vendor runs it.

### II. One CI Secret

- The CI vendor holds exactly one secret: `BWS_ACCESS_TOKEN`, the access token of a Bitwarden
  Secrets Manager machine account. Every other secret and setting comes from Bitwarden at run
  time, by key.
- Each pipeline MUST use its own machine account, read-only and scoped to the secrets the job
  needs.
- A secret MUST NOT be committed in any file, including examples, fixtures and specs. Docs name
  a secret by its Bitwarden key, never by value.

Rationale: a public repo can show its whole setup only if every value lives outside it, and one
token means one value to rotate and audit.

### III. Nothing Private in Public Logs

- Workflow logs, job summaries, commit statuses, artifacts and error messages are public. They
  MUST NOT contain a secret value or anything derived from it.
- Jobs MUST NOT print secrets, with or without `set -x`. `dilu-env` masks loaded values; a script
  that derives a new secret value (for example a signed URL) MUST mask it before use.
- A job without `dilu-env` MUST load secrets with an action that masks them, and a real log MUST
  be read once to confirm it. It MUST mask any value it derives, MUST NOT upload artifacts, and
  its scripts MUST limit what they print and MUST NOT print secrets or the environment. It MUST
  NOT use `--log-http`, `--verbosity=debug` or `ssh -v`.

Rationale: anyone on the internet can read every log of this repository.

### IV. Simplicity (YAGNI)

- Build what the current spec needs. No abstractions, options or config for hypothetical needs.
- Prefer bash builtins and the CI platform's native features over a new tool or dependency.
- Any added complexity MUST be justified in the feature's `plan.md` (Complexity Tracking).

Rationale: every extra layer is paid for by every pipeline that passes through it.

### V. Tested Changes

- Every acceptance criterion in a feature spec MUST map to at least one automated test.
- Tests are bash scripts in `tests/`, run by `.github/workflows/ci.yml` inside dilu-runner. A
  test exits non-zero on failure and prints which check failed.
- `tests/repo.sh` enforces Principles I and II on the workflows. It MUST stay green.
- A criterion that needs live infrastructure MAY be tested by a workflow job that runs on `main`,
  provided a test in `tests/` checks the workflow text that guards it.
- `tests/public.sh` enforces Principle VI on tracked files. It MUST stay green.

Rationale: a change nobody can test in the image it runs in is a change nobody can trust.

### VI. Public Repository, Security First

- This repository is public. Anyone can read every tracked file, commit message, pull request and log.
- A secret, credential, key, token, password, private IP address or personal email address MUST NOT be
  hardcoded in any tracked file, including docs, tests, fixtures and commit messages.
- Real identifiers (project ID, project number, VM name, Bitwarden secret IDs, account emails) MUST
  also stay out, unless the feature's plan.md justifies each one in Complexity Tracking. Docs, tests
  and fixtures use placeholders.
- Every change MUST consider its security impact, and when options differ the choice defaults to the
  safer one.
- Only an explicit owner instruction overrides this principle, and only for identifiers, never for
  a secret, key or token. The owner records it in a commit or review from their own account, or in
  the plan: the instruction quoted, and the identifiers it covers.

Rationale: a public repo leaks whatever it holds, forever, in its history. Keeping values out is
cheaper than rotating them.

### VII. Lean, Fast Runs

- Every CI run MUST use as little time, compute, memory, network and storage as it can, and run
  only the steps it needs.
- A run MUST reuse work where it can: cache dependencies, tool downloads and build layers with a
  cache keyed on the inputs that change them, and skip work whose inputs did not change.
- A cache MUST NOT hold a secret, a credential or anything Principle VI keeps out, and a cache miss
  MUST still produce a correct run.
- Jobs that do not depend on each other run in parallel; jobs that do use `needs:`. Every job sets
  `timeout-minutes`.
- The `tests/` scripts never skip: no path filter or condition hides a check. A job that holds
  secrets for live infrastructure restores no cache.
- A change that makes a run slower or heavier MUST say why in its plan or pull request.

Rationale: CI minutes, runner memory and the owner's wait are all finite, and waste repeats on
every push.

## Development Workflow

- Every feature goes through Spec Kit: `/speckit-specify`, `/speckit-plan`, `/speckit-tasks`,
  then `/speckit-implement`. The templates in `.specify/templates/` default to dilu-runner.
- Changes reach `main` through a pull request with green CI.
- A change to what the repo holds, how it is set up or its rules updates `README.md` in the same
  pull request, and the GitHub description when it merges.

## Governance

- This constitution overrides conflicting practices, docs and plans in this repository.
- Amendments go through a pull request that edits this file, explains the reason, and updates
  affected templates and docs in the same change.
- Versioning follows semantic versioning: MAJOR for removing or redefining a principle, MINOR
  for adding a principle or materially expanding guidance, PATCH for wording fixes.
- Reviewers MUST check each pull request against these principles. A violation without a
  Complexity Tracking entry blocks merge.
- Reviewers MUST check pull request text and commit messages against Principle VI.

**Version**: 1.1.0 | **Ratified**: 2026-12-25 | **Last Amended**: 2026-12-26
