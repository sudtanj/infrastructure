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

Rationale: one small, known image makes every job reproducible and keeps secret handling in one
audited place, whichever CI vendor runs it.

### II. One CI Secret

- The CI vendor holds exactly one secret: `BWS_ACCESS_TOKEN`, the access token of a Bitwarden
  Secrets Manager machine account. Every other secret and setting comes from Bitwarden at run
  time, by key.
- Each pipeline SHOULD use its own machine account, scoped to the Bitwarden projects it needs.
- A secret MUST NOT be committed in any file, including examples, fixtures and specs. Docs name
  a secret by its Bitwarden key, never by value.

Rationale: a public repo can show its whole setup only if every value lives outside it, and one
token means one value to rotate and audit.

### III. Nothing Private in Public Logs

- Workflow logs, job summaries, commit statuses, artifacts and error messages are public. They
  MUST NOT contain a secret value or anything derived from it.
- Jobs MUST NOT print secrets, with or without `set -x`. `dilu-env` masks loaded values; a script
  that derives a new secret value (for example a signed URL) MUST mask it before use.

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

Rationale: a change nobody can test in the image it runs in is a change nobody can trust.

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

**Version**: 1.0.0 | **Ratified**: 2026-12-25 | **Last Amended**: 2026-12-25
