# Infrastructure Constitution

This public, MIT-licensed repository holds sudtanj's infrastructure scripts and CI workflows.
Its defaults, names and limits fit one owner. Anyone may read, fork and reuse it, with no
promise of support or stable interfaces.

## Core Principles

### I. dilu-runner by Default

- Every CI job MUST run inside `docker.io/sudtanj/dilu-runner`, pinned by digest
  (`docker.io/sudtanj/dilu-runner@sha256:...`). On GitHub Actions that means `container:` on
  every job; on other vendors, the job image.
- Scripts MUST run on what the image provides: static bash 5.3 builtins, `bws`, `dilu-env` and `dilu-ssh`.
  The image has no coreutils, package manager, `curl` or `git`. A script that needs another tool
  MUST justify it in the feature's `plan.md` (Complexity Tracking) and say where the tool comes
  from.
- A step that needs secrets MUST load them through `dilu-env`, list the keys it needs in
  `DILU_KEYS`, and set `BWS_ACCESS_TOKEN` on that step only, never on the job.
- Moving to a new dilu-runner digest is one change that updates every pin together.
- Only four CI job containers may join the tailnet (the fourth is feature 024's, below): the one in `.github/workflows/opi-health.yml`, which reads
  the Orange Pi's health, and those in `.github/workflows/opi-tailscale.yml` and
  `.github/workflows/opi-honeygain.yml`, which the owner starts by hand to deploy Tailscale and Honeygain there.
  They MUST equal `tests/golden/opi-health.yml`, `tests/golden/opi-tailscale.yml` and
  `tests/golden/opi-honeygain.yml`. The scripts they send to the device, `scripts/opi/health.sh`,
  `scripts/opi/tailscale.sh` and `scripts/opi/honeygain.sh`, MUST equal `tests/golden/health.sh`,
  `tests/golden/tailscale.sh` and `tests/golden/honeygain.sh`. `scripts/opi/earn-net.sh`, the shared network and
  lock of the bandwidth-sharing apps, is sent to the device with the Honeygain script and MUST equal
  `tests/golden/earn-net.sh`. Feature 024 adds a fourth joined workflow, `.github/workflows/opi-packetstream.yml`,
  which the owner starts by hand to deploy PacketStream. It MUST equal `tests/golden/opi-packetstream.yml`, and
  `scripts/opi/packetstream.sh`, sent after `earn-net.sh` and `honeygain.sh`, MUST equal
  `tests/golden/packetstream.sh`. The rules below for `opi-honeygain.yml` hold for it too. Changing a file means changing it and its golden
  copy in one reviewed pull request. `tests/repo.sh` checks that each pair matches and that no file under
  `.github`, `scripts` or `actions` literally names the tailnet switch, except the joined workflows; the change
  that adds a pair also adds its rules. Review judges the content of the golden files. A text check cannot stop
  names built at runtime, so review is the real control. `opi-tailscale.yml` and `opi-honeygain.yml` start only
  on a dispatch from `main` by the repository owner, and call dilu's private `curl` for the device API. A joined
  step keeps Loki shipping on, workflow text holds no tailnet name or address, and a self-hosted runner's
  repository never gets the token.
- A workflow declares an environment only as `environment: vm` or `environment: docker-hub`, and the only
  job-level `uses:` allowed is
  `./.github/workflows/gcp-vm-run.yml`.
- Exception: the jobs of `.github/workflows/docker-images.yml` (`build`, `build-honeygain`, `build-packetstream` and `publish`) run without a job
  container, on a GitHub-hosted runner, because dilu-runner has no Docker daemon or git. Every action is
  pinned by commit SHA, every checkout sets `persist-credentials: false`, permissions are `contents: read`
  only, and no build cache is used. Only `publish` reads `BWS_ACCESS_TOKEN`, only as the `env:` of its login
  step, from the environment `docker-hub`, which deploys only from `main`. No repository-controlled build or
  smoke code runs in a job that holds a secret. Before its login step, `publish` runs
  `docker-images/packetstream/upstream.sh` from its own checkout. `main` is protected by a ruleset (pull request required, no
  bypass, no force push, no deletion). Images carry only content that is already public. `tests/repo.sh`
  enforces each rule. `build-honeygain` alone builds and runs the closed Honeygain binary. It holds no secret,
  uploads its own artifact, and `publish` takes from that artifact only the image named `honeygain`. The
  `tailscale` and `honeygain` images resolve their inputs at build time, `publish` moves the tag `current` after
  both platforms verify, and the Pi deploys the digest it names; CI job containers stay pinned. Only this job
  sets up QEMU, with `docker/setup-qemu-action` pinned by commit SHA and its binfmt image pinned by digest, for
  `arm64` only and with its image cache off.
  `build-packetstream` follows the rules of `build-honeygain` for the closed PacketStream client, QEMU included,
  and these two jobs are the ones that set up QEMU. It resolves its inputs at build time from PacketStream's signed
  catalog. `publish` takes from its artifact only the image named `packetstream`, takes the version, tags and
  hashes from its own resolve, and reads the client out of both images without running it.
- Exception: job `check` of `.github/workflows/feiyi-versions.yml` runs without a job container, because
  it needs `curl`, `gh`, `git`, `gpg` and `jq`. It holds no secret but `github.token` with `contents`,
  `pull-requests` and `actions` write, runs only from `main` on a schedule or a manual start, and has no
  pull request trigger. Job `scope` of `.github/workflows/ci.yml` runs on a bare `ubuntu-24.04` hosted
  runner with `permissions: contents: read` and no secret, because it needs `git` and a full history that
  dilu-runner lacks. The 002 FR-021 rule is amended with them: `workflow_dispatch` is allowed in a workflow
  that holds `vm-setup` only when the `vm-setup` job's `if:` excludes dispatch events.
- Exception: job `opi-apply` of `.github/workflows/ci.yml` runs without a job container, because it needs
  systemd and a Docker daemon to run `scripts/opi/tailscale.sh` for real. It runs on a bare `ubuntu-24.04`
  hosted runner, holds no secret, has `permissions: contents: read`, joins no real tailnet and reaches no
  device. `tests/repo.sh` enforces each point and allows this job name only.
- Exception: job `check` of `.github/workflows/tailscale-versions.yml` runs without a job container, because
  it needs `docker`, `gh` and `jq`. It holds no secret but `github.token` with `contents: read` and `actions: write`,
  runs only from `main` on a schedule or a manual start, and has no pull request trigger. It opens no pull
  request and writes nothing to git; it only starts the image build from `main`.
- Exception: job `check` of `.github/workflows/honeygain-versions.yml` runs without a job container, because
  it needs `docker`, `gh`, `jq` and `skopeo`. It holds no secret but `github.token` with `contents: read` and `actions: write`,
  runs only from `main` on a schedule or a manual start, and has no pull request trigger. It opens no pull
  request and writes nothing to git.
- Exception: job `check` of `.github/workflows/packetstream-versions.yml` (feature 024) runs without a job
  container, on the terms of the `honeygain-versions.yml` job. It needs `curl`, `docker`, `gh`, `jq` and
  `openssl`.
- Exception: job `packetstream-apply` of `.github/workflows/ci.yml` (feature 024) runs without a job
  container, on the terms of `honeygain-apply`.
- Exception: job `honeygain-apply` of `.github/workflows/ci.yml` runs without a job container, because it
  needs systemd, a Docker daemon and nftables. It runs on a bare `ubuntu-24.04` hosted runner, holds no
  secret, has `permissions: contents: read`, joins no real tailnet and reaches no device.

Rationale: one small, known image makes every job reproducible and keeps secret handling in one
audited place, whichever CI vendor runs it.

### II. CI Secrets

- The CI vendor holds exactly one secret: `BWS_ACCESS_TOKEN`, the access token of a Bitwarden Secrets
  Manager machine account. Every other secret and setting comes from Bitwarden at run time, by key.
- The joined jobs (Principle I) read that secret, run only from `main` and need no approval. Any workflow
  that can read `BWS_ACCESS_TOKEN` can read the Pi credentials, which include `sudo` on the device and an
  OAuth client that can edit devices and routes; the owner accepted this on 2026-12-31. It can also read the
  Honeygain account email and password, and the PacketStream CID.
- A machine account MUST be read-only and scoped to the secrets its jobs need.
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
- Auto-merge stays off, except on the one pull request from `bot/feiyi-versions` that the checker opens. It
  changes only `docker-images/feiyi/versions.env` and `docker-images/feiyi/tags`, and the owner enables it
  with the repository variable `FEIYI_AUTOMERGE`. An image folder may carry a `tags` file that opts it into
  extra published tags.

## Governance

- This constitution overrides conflicting practices, docs and plans in this repository.
- Amendments go through a pull request that edits this file, explains the reason, and updates
  affected templates and docs in the same change.
- Versioning follows semantic versioning: MAJOR for removing or redefining a principle, MINOR
  for adding a principle or materially expanding guidance, PATCH for wording fixes.
- Reviewers MUST check each pull request against these principles. A violation without a
  Complexity Tracking entry blocks merge.
- Reviewers MUST check pull request text and commit messages against Principle VI.

**Version**: 2.8.0 | **Ratified**: 2026-12-25 | **Last Amended**: 2027-01-02
