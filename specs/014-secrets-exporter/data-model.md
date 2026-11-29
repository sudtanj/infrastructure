# Data model: Secrets exporter

No value-holding type derives `Debug`.

## ExportMap (pipeline.rs)

- `entries: Vec<(Slot, String)>`, sorted by slot, 1 to 50 entries. `Slot` is 1 to 50, printed as two digits.
- Source: top-level table `[export]`. Keys must be `EXPORT_01`..`EXPORT_50`; values strings. Any other key or value type refuses the list.
- Rules: each name passes `valid_secret_name` and `^[A-Z_][A-Z0-9_]{0,127}$`; no name repeats. Any breach refuses the whole list; problems say `slot NN` and a reason only. A key that is not a slot name is never printed.

## Allowance (export.rs)

- Parsed from `FACTORY_CI_EXPORT_SLOTS`: `entry -> set of slots`. Every mapped slot of the resolved entry must be in its set. Malformed text is an error, not an empty set.

## Source (export.rs)

- `Entry(n)` for `^[1-9][0-9]?$|^100$`, or `Repo(owner, name)` for `^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$` with no `..`, a name part that is not `.`, and an owner part with no leading or trailing `-`.
- Resolved to one `WatchEntry` that has an `id` and the owner of `GITHUB_REPOSITORY_OWNER`. Printed only as `entry N`, and only for the number form.

## Picked value (export.rs)

- `(slot, Outcome)`, `Outcome` is `Skip` (missing or empty) or `Value(String)` or `Bad(Reason)`; `Reason` is one of `TooShort, TooLong, Refused`.
- Built from the slot JSON by exact key. Unmapped keys are dropped without being read.

## Row (store.rs)

- `id`, `key`, and the stored value kept only to compare. Dropped after the decision.

## Action (export.rs)

- `Create`, `Edit(id)`, `Same`, `Ambiguous`. No `Delete` variant exists.

## Counts

- `created, updated, unchanged, skipped, failed`; invariant: the sum equals the number of mapped slots, on every path.

## Run state (export.rs)

- `start: Instant`, `consecutive_failures`, `stopped: bool`. Once stopped, every slot not yet written is `failed`.

## Flow per slot

```
slot value --missing or empty--> skipped
     | Ok
value_problem --Some--> failed (reason line)
     | None
rows whose key equals the mapped name (exact)
     | 0   --> Create --ok--> created
     |                  --fails--> pause 2 s, fresh list shows key absent --> retry once --> failed
     | 1   --> value equal --> unchanged
     |         value differs --> Edit --ok--> updated ; --fails--> pause 2 s, retry once --> failed
     | 2+  --> Ambiguous --> failed
before each write: deadline passed, 3 consecutive transient failures, or token rejected --> stop, rest failed
dry run: same decisions, no write; the line says "would create" and "would update".
```
