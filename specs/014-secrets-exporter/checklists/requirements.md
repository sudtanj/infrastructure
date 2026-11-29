# Specification Quality Checklist: Secrets exporter

**Purpose**: Validate specification completeness and quality before planning
**Created**: 2026-11-29
**Feature**: [spec.md](../spec.md)

## Content Quality

- [x] No implementation details beyond the interfaces the brief fixed (`export-secrets`, `[export]`, the workflow and variable names are the owner's defaults)
- [x] Focused on user value: the owner stops typing secrets into the Bitwarden UI
- [x] Written so the owner can read it without the code
- [x] All mandatory sections completed

## Requirement Completeness

- [x] No [NEEDS CLARIFICATION] markers remain (0 used)
- [x] Requirements are testable: each is WHEN/SHALL with an observable output
- [x] Success criteria are measurable (SC-001 to SC-006)
- [x] Success criteria avoid tool names except where the check is a repo scan
- [x] Acceptance scenarios cover the three stories
- [x] Edge cases are identified and answered by group
- [x] Scope is bounded (Out of Scope lists ten cuts)
- [x] Dependencies and assumptions identified (013 merged, runner image contents)
- [x] At least one error and one boundary criterion (marked [E] and [B])

## Feature Readiness

- [x] Every functional requirement has a check
- [x] User scenarios cover the primary flow, the failure flow and the dry run
- [x] Owner actions and threat notes listed (T1 to T10)
- [x] Public-repo rule kept: no private repo, folder, Bitwarden name or value written (slot names `EXPORT_NN` are public by design)

## Notes

- Revision 3: opaque slots, always upsert, `:latest`, target = the entry's pipeline project, entry-number source, unlisted names refused, retries and deadline cut; reviews folded in; `/speckit-analyze` run.
- Changed against the brief: names also pass `valid_secret_name`; count line has `unchanged U`; `source` is an entry number only (the typed `owner/name` form is cut); source limited to the watch list; value reaches `bws` as argv (the CLI has no other input); parse stays strict for the whole list, isolation after.
- Unverified: bws CLI has no stdin or file option (read from source, not run); the Bitwarden value limit; whether origin/main already holds spec 014 (no fetch was possible).
- Conflict to resolve: the standing note "no workflow YAML edits, toml only" versus the one new workflow file this brief needs.
