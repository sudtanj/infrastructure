# Implementation Plan: [FEATURE]

**Branch**: `[###-feature-name]` | **Date**: [DATE] | **Spec**: [spec.md](./spec.md)

**Note**: This template is filled in by the `/speckit-plan` command; its definition describes the execution workflow.

## Summary

[Extract from feature spec: primary requirement + technical approach from research]

## Technical Context

<!--
  ACTION REQUIRED: Replace the content in this section with the technical details
  for the project. The structure here is presented in advisory capacity to guide
  the iteration process.
-->

**Execution Environment**: `docker.io/sudtanj/dilu-runner` pinned by digest (default). Static
bash 5.3, `bws`, `dilu-env`; no coreutils, no package manager, no network tools, uid 65532. A job
may use another image only for a tool dilu-runner cannot hold: pin it by digest, name the tool and
the image in a Complexity Tracking row, and allowlist it by job name in `tests/repo.sh`. That job
has no `dilu-env`; it reads only `BWS_ACCESS_TOKEN`, on the one step that loads Bitwarden secrets
with `bitwarden/sm-action` pinned by commit SHA, and only `google-github-actions/auth` and its own
`run` steps follow that step.

**Language/Version**: [default: bash 5.3 builtins only; otherwise justify, e.g. a Go static binary]

**Secrets**: [Bitwarden keys the feature reads through `dilu-env`, listed in `DILU_KEYS`; never values]

**Primary Dependencies**: [default: none beyond the dilu-runner image]

**Storage**: [if applicable, or N/A]

**Testing**: [default: `tests/<feature>.sh`, plain bash asserts, run by `.github/workflows/ci.yml` inside dilu-runner]

**Target Platform**: [default: GitHub Actions job container `docker.io/sudtanj/dilu-runner`; GitLab job image works the same]

**Project Type**: [e.g., library/cli/web-service/mobile-app/compiler/desktop-app or NEEDS CLARIFICATION]

**Performance Goals**: [domain-specific, e.g., 1000 req/s, 10k lines/sec, 60 fps or NEEDS CLARIFICATION]

**Constraints**: [domain-specific, e.g., <200ms p95, <100MB memory, offline-capable or NEEDS CLARIFICATION]

**Scale/Scope**: [domain-specific, e.g., 10k users, 1M LOC, 50 screens or NEEDS CLARIFICATION]

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

[Gates determined based on constitution file. Always include one row each:]

| Gate | Result |
|------|--------|
| I. Runs in dilu-runner by digest; any other image has a Complexity Tracking row and a `tests/repo.sh` allowlist entry | |
| II. Only `BWS_ACCESS_TOKEN` on CI | |
| III. Nothing private in public logs; a job without `dilu-env` masks what it loads | |
| IV. Simplicity: every extra piece has a Complexity Tracking row | |
| V. Every acceptance criterion has a test; `tests/repo.sh` and `tests/public.sh` stay green | |
| VI. Public repository: no secret, key, private IP, personal email or real identifier in any tracked file, commit message or PR text | |
| VII. Lean, fast runs: caches keyed on inputs, parallel jobs, `timeout-minutes`, any slowdown explained | |

## Project Structure

### Documentation (this feature)

```text
specs/[###-feature]/
├── plan.md              # This file (/speckit-plan command output)
├── research.md          # Phase 0 output (/speckit-plan command)
├── data-model.md        # Phase 1 output (/speckit-plan command)
├── quickstart.md        # Phase 1 output (/speckit-plan command)
├── contracts/           # Phase 1 output (/speckit-plan command)
└── tasks.md             # Phase 2 output (/speckit-tasks command - NOT created by /speckit-plan)
```

### Source Code (repository root)
<!--
  ACTION REQUIRED: Replace the placeholder tree below with the concrete layout
  for this feature. Delete unused options and expand the chosen structure with
  real paths (e.g., apps/admin, packages/something). The delivered plan must
  not include Option labels.
-->

```text
# Default layout; delete what the feature does not touch.
scripts/<area>/          # bash scripts that run inside dilu-runner
tests/<feature>.sh       # bash assert tests, run in dilu-runner by ci.yml
.github/workflows/       # every job sets container: docker.io/sudtanj/dilu-runner@sha256:...
```

**Structure Decision**: [Document the selected structure and reference the real
directories captured above]

## Complexity Tracking

> **Fill ONLY if Constitution Check has violations that must be justified**

| Violation | Why Needed | Simpler Alternative Rejected Because |
|-----------|------------|-------------------------------------|
| [e.g., 4th project] | [current need] | [why 3 projects insufficient] |
| [e.g., Repository pattern] | [specific problem] | [why direct DB access insufficient] |
