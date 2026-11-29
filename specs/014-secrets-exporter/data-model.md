# Data model: Secrets exporter

No value-holding type derives `Debug`.

## ExportList (pipeline.rs)

- `names: Vec<String>`, order as written, 1 to 50 entries.
- Rules: each passes `valid_secret_name` and `^[A-Z_][A-Z0-9_]{0,127}$`; no repeat. Any breach refuses the whole list; problems say `name P` (1-based) and a reason only.
- Source: top-level table `[export]` with the single key `secrets`. Any other key at either level is an error.

## Source (export.rs)

- `Entry(n)` for `^[1-9][0-9]?$|^100$`, or `Repo(owner, name)` for `^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$` with no `..`, a name part that is not `.`, and an owner part with no leading or trailing `-`.
- Resolved to one `WatchEntry` that has an `id` and the owner of `GITHUB_REPOSITORY_OWNER`. Printed only as `entry N`.

## Picked value (export.rs)

- `(position, Result<String, Reason>)`, `Reason` is one of `NoValue, Ambiguous, TooShort, TooLong, Refused`.
- Built from the secrets JSON by key match ignoring case; two matches is `Ambiguous`.

## Row (store.rs)

- `id`, `key`, and the stored value kept only to compare. Dropped after the decision.

## Action (export.rs)

- `Create`, `Edit(id)`, `Same`, `Ambiguous`. No `Delete` variant exists.

## Counts

- `created, updated, unchanged, failed`; invariant: the sum equals the number of names listed.

## Flow per name

```
picked value --Err--> failed (reason line)
     | Ok
rows whose key equals the name (exact)
     | 0   --> Create --ok--> created
     |                  --fails--> retry only after a fresh list shows no key --> failed
     | 1   --> value equal --> unchanged
     |         value differs --> Edit --ok--> updated ; --fails--> retry once --> failed
     | 2+  --> Ambiguous --> failed
dry run: same decisions, no write; the line says "would create" and "would update".
```
