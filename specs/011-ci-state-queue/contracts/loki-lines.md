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
| `vault candidates <n>` | 0.8.0 | items that matched one declared domain (superseded by `vault domain matched <n> items` when n is above 1) |
| `vault read <n> of <m> entries` | 0.8.0 | positions and counts only |
| `manual run` | 0.7.0 | a `ci --step` run started; no repo, project or step name |
| `vault unavailable <reason>` | 0.8.0 | the read failed; reason without names (`no match`, `field`, `bw`, `wipe`, `key`) |

Public fault lines (FR-037): `vault unavailable`, `step not allowed`. Public status texts of the tick: `schedule token not configured`, `schedule claim failed`, `vault unavailable`, plus the existing 010 and 012 reasons.

## Added 2026-11-29

| String | Release | When |
|---|---|---|
| `schedule pre-claim error <token\|claim\|vault\|pipeline>` | 0.7.0 | a failure before the claim, next to the `error` status; `token` the schedule token, `claim` a failed create, `vault` the vault, `pipeline` a refused file or failed image pull |
| `schedule token expires in <n> days` | 0.7.0 | the token has 14 days or less left (count only) |
| `main unprotected accepted` | 0.7.0 | `accept_unprotected_main = true` let a row or manual run proceed |
| `schedule gate refused <n>` / `schedule unprotected accepted <n>` (plan) | 0.7.0 | counts in the heartbeat |
| `result <declared string>` | 0.7.0 | a stdout line equal to a `results` string |
| `vault domain matched <n> items` | 0.8.0 | more than one item matched a domain (count only) |

The `<reason>` of `vault unavailable` comes from the closed list `key`, `bw`, `login`, `unlock`, `list`, `parse`, `no match`, `field`, `short`, `wipe`. Public fault lines: `vault unavailable`, `step not allowed`, `main not protected`. Alert rules over these strings: `rust-ci-runner/alerts/factory-ci.yaml` (FR-085).
