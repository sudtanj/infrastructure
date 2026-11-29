# Data model: scheduled tick runs and the vault login

The earlier model (ticket, state asset, artifact bundle, store repo) is in `deferred/data-model-full.md`.

## Schedule

The `[schedule]` table of a project's `.factory-ci.toml`, evaluated by `plan` and recomputed by the run job. `Schedule.every`: string, `^[1-9][0-9]{0,4}[mhd]$`, 900 s to 2,678,400 s. `Schedule.offset`: string, `^(0|[1-9][0-9]{0,4}[mhd])$`, smaller than `every`, default 0. `due(now) = now - ((now - offset) mod every)`, seconds since the Unix epoch, UTC. Honoured only for `main` of a private repo whose entry has an `id`, `allow_docker = false` and `secret_branches` exactly `["main"]`, for a project that is not `docker/<name>`.

## Step additions

`Step.schedule`: bool, default false. `Step.vault`: list of `VaultEntry { domain, field, env }`, only on a step with `schedule = true`. `Step.results`: list of at most 8 unique strings of 1 to 80 printable ASCII characters, only on a marked step. Rules and limits: contracts/factory-ci-toml.md.

## Claim

A prerelease in the watched repo. A project whose file has no `[schedule]` table never gets one.

| Field | Rule |
|---|---|
| `Claim.tag` | `factory-ci-schedule/<project>/<slot>-<n>`, grammar and regex in contracts/factory-ci-toml.md; `<slot>` is `YYYYMMDDTHHMMSSZ` UTC; `<n>` is 0, or 1 for the retry of a stale claim |
| `Claim.name` | equals the tag |
| `Claim.body` | `^[rpf]\.[0-9]+\.[0-9a-f]{16}$`: `r` running, `p` passed, `f` failed; the epoch of the creator's server `Date`; the row's run id |
| writer | its creator only: create, then `PATCH` of the body |
| stale | body missing or malformed, epoch more than 120 s ahead of the reader's `Date`, or `r` with the epoch 3600 s or more behind it |
| retention | the 4 newest names per project; at most 5 deletions per run |

State machine: absent -> `r` (after the pipeline checks and the vault read, before any container) -> `p` or `f` (right after `run_pipeline`) -> swept. A stale `r` with `n = 0` is followed by a new claim `n = 1`; a stale `n = 1` closes the slot (one `error` status). A cancelled job leaves `r`.

## Watch entry

One new key: `WatchEntry.accept_unprotected_main`, a bool that must be the literal `true` when present (0.6.0 refuses it). `id` (numeric, already parsed) becomes required for scheduling; `secret_branches` exactly `["main"]` and a private repo give `store_allowed`; the merge gate (one rules call, contracts/factory-ci-toml.md) must also pass or the key must be `true`.

## Runner keys

The four 008 keys plus six, resolved as `<repo>/<NAME>`: `FACTORY_CI_SCHEDULE_TOKEN`, `FACTORY_CI_VAULT_CLIENTID`, `FACTORY_CI_VAULT_CLIENTSECRET`, `FACTORY_CI_VAULT_PASSWORD`, `FACTORY_CI_VAULT_ORGID`, `FACTORY_CI_VAULT_COLLECTIONID`. They arrive as process variables from the frozen names route, only for scheduled `main` rows that need them; the runner takes each once and removes it. Value rule as 010 (`Held::take`).

## Scheduled row

A plan row with `prev_sha == sha`, `secrets_ok = true`, `retry = false`, no `pending` status. Context: `factory-ci-schedule` (root project) or `factory-ci-schedule/<project>`.

## Vault read

Input: the distinct `(domain, field)` pairs of the marked steps. Output: a map from `env` name to value, in memory, passed only to the steps that declared it. Chosen item per domain: the lowest item id among login items with an https URI on the domain or a subdomain. No name or value reaches a log line.

## Public texts

Status descriptions: `schedule token not configured`, `schedule claim failed`, `vault unavailable`, a declared `results` string on a pass, plus the 010 and 012 reasons. Stderr fault lines: `vault unavailable`, `step not allowed`, `main not protected`.

## Field names cited by tasks

`Schedule.every`, `Schedule.offset`, `Step.schedule`, `Step.vault`, `Step.results`, `WatchEntry.accept_unprotected_main`, `Claim.tag`, `Claim.body`, `Runner keys`, `Scheduled row`, `Vault read.map`.
