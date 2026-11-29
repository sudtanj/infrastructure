# Contract: Loki lines of step `ci`

Shipped by `log.out("ci", ...)` after redaction. `ci` is a reserved step name, so a pipeline step cannot forge these lines. No line holds a token, key, tag, repo, project, domain, field, item name or username. Each string has a test.

| String | Release | When |
|---|---|---|
| `claim created slot <s> attempt <n>` | 0.7.0 | the create returned 201 |
| `claim exists` | 0.7.0 | the create returned 422 and the claim is not ours |
| `claim passed` / `claim failed` | 0.7.0 | the body was set at the end |
| `claim finish failed` | 0.7.0 | three body writes failed |
| `claim stale break` | 0.7.0 | a stale claim led to attempt 1 |
| `claim swept <n>` | 0.7.0 | the sweep deleted `<n>` old claims |
| `claim sweep failed` | 0.7.0 | the sweep list or a delete failed |
| `schedule silent exit <reason>` | 0.7.0 | `nothing due` or `claim lost` |
| `schedule status skipped <reason>` | 0.7.0 | no flip, under one hour, or HTTP 422 |
| `schedule due <n> rows` (plan heartbeat) | 0.7.0 | rows planned this tick |
| `schedule ledger unreadable` (plan) | 0.7.0 | a ledger read failed, no scheduled row |
| `schedule backoff <n>` (plan) | 0.7.0 | projects skipped by the error backoff |
| `schedule ignored <n>` (plan) | 0.7.0 | schedules ignored by the gate, counts only |
| `vault candidates <n>` | 0.8.0 | items that matched one declared domain |
| `vault read <n> of <m> entries` | 0.8.0 | positions and counts only |
| `manual run` | 0.7.0 | a `ci --step` run started; no repo, project or step name |
| `vault unavailable <reason>` | 0.8.0 | the read failed; reason without names (`no match`, `field`, `bw`, `wipe`, `key`) |

Public fault lines (FR-037): `vault unavailable`, `step not allowed`. Public status texts of the tick: `schedule token not configured`, `schedule claim failed`, `vault unavailable`, plus the existing 010 and 012 reasons.
