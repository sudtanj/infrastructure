# Data model: Secrets exporter

No value-holding type derives `Debug`.

## ExportMap (pipeline.rs)

- `entries: Vec<(Slot, String)>` sorted by slot; `Slot` is 1 to 50, printed as two digits. 1 to 50 entries.
- Source: top-level table `[export]`. Keys `EXPORT_01`..`EXPORT_50` only; values strings; anything else refuses the list.
- Each name passes `valid_secret_name` and `^[A-Z_][A-Z0-9_]{0,127}$`; no name repeats. Problems say `slot NN` and a reason only; a non-slot key is never printed.

## Source (export.rs)

- `Entry(n)`, `n` from `^[1-9][0-9]?$|^100$`. Resolved to one `WatchEntry` with an `id` and the owner of `GITHUB_REPOSITORY_OWNER`. Printed only as `entry N`.
- Every mapped name must be in `WatchEntry.secrets`.
- Target project: `FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` when `WatchEntry.allow_docker`.

## Picked value (export.rs)

- `(slot, Outcome)`; `Outcome` is `Skip` (missing or empty), `Value(String)` or `Bad(Reason)`; `Reason` is `TooShort`, `TooLong` or `Refused`. Built by exact key; unmapped keys are dropped unread.

## Row (store.rs)

- `id`, `key`, and the stored value kept only to compare. Dropped after the decision.

## Action (export.rs)

- `Create`, `Edit(id)`, `Same`, `Ambiguous`. No `Delete` variant.

## Counts

- `created, updated, unchanged, skipped, failed`; the sum equals the mapped slots.

## Flow per slot

```
missing or empty --> skipped
value_problem --Some--> failed (reason line)
rows whose key equals the name (exact)
     | 0   --> Create --ok--> created ; fails --> failed (no retry)
     | 1   --> equal --> unchanged ; differs --> Edit --ok--> updated ; fails --> failed (no retry)
     | 2+  --> Ambiguous --> failed
dry run: same decisions, no write; the line says "would create" and "would update".
```
