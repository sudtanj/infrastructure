# Contract: `[schedule]`, step `schedule = true` and step `vault` in `.factory-ci.toml`

Status: final as of 2026-11-29 (third revision of the day: ledger in the watched repo, vault by domain, step key `schedule`). The factory-monorepo plans for the Honeygain Lucky Pot project cite this file. A change here needs a dated clarification in `spec.md`.

Runner releases: `[schedule]` and `schedule = true` are accepted from 0.7.0. A `vault` list is parsed and validated from 0.7.0 and read from 0.8.0 (in 0.7.0 a scheduled row whose marked step declares a valid list ends `vault unavailable`). Runner 0.6.0 and older refuse all three keys (`pipeline file refused`), so a project adds them only after the tick runs the matching digest.

## Syntax

```toml
[schedule]
every  = "1d"      # required
offset = "15m"     # optional, default "0"

[steps.check]
image    = "alpine:3.23@sha256:<digest>"
commands = ["./lint.sh"]

[steps.claim]
schedule = true    # runs only on scheduled rows
image    = "alpine:3.23@sha256:<digest>"
commands = ["./claim.sh"]
vault = [{ domain = "honeygain.com", field = "username", env = "HG_USER" }, { domain = "honeygain.com", field = "password", env = "HG_PASS" }]
```

The step also takes every key it takes today (`image`, `commands`, `depends_on`, `env`, `secrets`, `timeout`, `docker`). Each inline table of `vault` is written on one line (TOML 1.0). Two entries with the same `domain` are one lookup: the runner picks one item for `honeygain.com` once and reads both fields from it.

## `[schedule]`

| Key | Type | Rule |
|---|---|---|
| `every` | string, required | `^[1-9][0-9]{0,4}[mhd]$`, from `15m` (900 s) to `31d` (2,678,400 s). `m` minutes, `h` hours, `d` days of 86,400 s |
| `offset` | string, optional | `^(0|[1-9][0-9]{0,4}[mhd])$`, strictly smaller than `every`, default `0` |

- At most one `[schedule]` table per file. No other key. A `[schedule]` with no `every`, a bad value or unit, a value outside the range, `offset` not smaller than `every`, or a second table: `pipeline file refused`.
- UTC only. A slot is an instant `t` in seconds since the Unix epoch with `t = offset (mod every)`. `due(now) = now - ((now - offset) mod every)`. No cron text, no time zone, no daylight saving.
- Examples: `every = "1d"`, `offset = "15m"` is 00:15 UTC daily (the Lucky Pot schedule). `every = "6h"` is 00, 06, 12, 18 UTC. `every = "7d"` lands on Thursday 00:00 UTC (the epoch was a Thursday); Monday 09:00 UTC weekly is `every = "7d"`, `offset = "4d9h"`.
- Missed slots run once. The tick runs a due slot on its next run, within about 10 minutes of the slot.
- Honoured only for `main` of a private repo whose watch entry has a numeric `id`, `allow_docker = false` and `secret_branches = ["main"]`, and for a project that is not `docker/<name>`. Anywhere else the table is parsed and checked, then ignored.
- A scheduled pipeline is capped at 10 minutes from its start. Make the marked steps finish well inside that.
- `[schedule]` needs at least one step with `schedule = true` (below).

## The claim tag

Each claimed slot is a GitHub prerelease, and so a git tag, in the watched repo:

```
factory-ci-schedule/<project>/<slot>-<n>
```

- `<project>`: the project path with the root project `.` written `-`. Nested paths keep their `/`. Components match `[A-Za-z0-9_][A-Za-z0-9._-]*`, never end in `.` or `.lock`, never contain `..`, and never look like a slot stamp. A project that cannot form a valid tag is a plan problem and gets no schedule.
- `<slot>`: the slot instant in UTC as `YYYYMMDDTHHMMSSZ`. Name order is time order.
- `<n>`: `0` for the first claim of the slot, `1` for the retry after a stale claim.
- Regex: `^factory-ci-schedule/(-|[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*)*)/[0-9]{8}T[0-9]{6}Z-[01]$`.
- Examples: `factory-ci-schedule/-/20261130T001500Z-0` (root project, 00:15 UTC on 2026-11-30); `factory-ci-schedule/honeygain-lucky-pot/20261130T001500Z-0`.
- The tag, the release name and the release body carry nothing secret: no key, vault domain, field, item name or token. The body is `r.<epoch>.<runid>`, `p.` or `f.` after the run.
- Creating the release with a tag that exists answers 422 `already_exists`: the slot is taken. The 4 newest claims of a project stay; older ones are deleted after a run.

## Step key `schedule`

`schedule` is a boolean on a step, default `false`.

| Run kind | Steps that run | Marked steps |
|---|---|---|
| Push row (any branch), the manual `ci`, `local` | every unmarked step | skipped, no refusal, their `vault` and `secrets` are never read |
| Scheduled row (`main`, through the gate) | the marked steps and the steps they need, transitively through `depends_on` | run |

- A marked step may `depends_on` an unmarked step; that step runs on the scheduled row too.
- An unmarked step may not list a marked step in `depends_on` (`pipeline file refused`).
- `[schedule]` with no marked step, or a marked step with no `[schedule]` table: `pipeline file refused`.
- Only a marked step may declare `vault`. An unmarked step with `vault`: `pipeline file refused`.
- The secrets lift: on a scheduled `main` row that passes the gate, the `secrets` names of marked steps are resolved from Bitwarden like 010 (`<repo>/<NAME>`) and given only to the step that declared them. On every other row, and for unmarked steps, a `secrets` list keeps the 010 tick refusal (`NO_JOB_SECRETS`).
- A marked step with `docker = true` may not declare `vault` or `secrets`.

Test rows (each is one runner test; fixture pipeline: unmarked `check`, unmarked `install`, marked `claim` with `depends_on = ["install"]`, `vault` and `secrets` on `claim`):

| Case | Expect |
|---|---|
| push row on `main` | `install` and `check` run (both unmarked); `claim` skipped; no vault or secret read |
| push row on a feature branch | same as above; row passes; the vault is never touched |
| pull-request style row (non-`main`) | same as above |
| manual `ci` without `--step`, and `local` | `install` and `check` run; `claim` skipped; no `bw` call |
| scheduled `main` row, gate passes | `install` and `claim` run; `check` does not; vault and secrets read |
| scheduled row, gate fails (no `secret_branches` literal or no `id`) | no row planned (the schedule is ignored) |
| `[schedule]`, no marked step | file refused |
| marked step, no `[schedule]` | file refused |
| unmarked step depends on `claim` | file refused |
| `vault` on an unmarked step | file refused |
| unmarked step with `secrets`, push row | `NO_JOB_SECRETS` as before |
| marked step with `docker = true` and `vault` | file refused |

## Step `vault`

`vault` is an array of inline tables, each with exactly three string keys:

| Key | Rule |
|---|---|
| `domain` | a lower-case DNS name with at least one dot: labels `[a-z0-9]([a-z0-9-]*[a-z0-9])?` joined by `.`, at most 253 bytes. No scheme, path, port, wildcard, uppercase or trailing dot. Example `honeygain.com` |
| `field` | `username`, `password`, or the exact name of a custom field of the item (1 to 128 bytes, no NUL, no newline). `uri` is not readable |
| `env` | the environment variable that receives the value. Same shape as a `secrets` name (`^[A-Za-z_][A-Za-z0-9_]*$`) and not reserved: refused when upper-cased it starts with `FACTORY_CI`, `BW_`, `BWS_`, `BITWARDENCLI`, `DOCKER_`, `GITHUB_`, `RUNNER_` or another prefix the 010 secret-name rule refuses, or equals `PATH`, `HOME` and the other exact names of that rule |

How the item is chosen (amended 2026-11-29: the owner replaced the item name by the domain):

1. The runner lists the one collection of the dedicated account (`--organizationid` and `--collectionid`).
2. A login item matches a domain when at least one of its URIs has the scheme `https` (any letter case) and a host that, lower-cased and without a trailing dot, equals the domain or ends with `.` plus the domain. A URI with userinfo (`@` before the host) never matches. A port is ignored. `http`, other schemes and items with no URI never match.
3. Matching items are sorted by item id, bytewise ascending, and the first is the item. The order is the same on every run. No other item is read.
4. `https://www.honeygain.com/` and `https://honeygain.com:8443/x` match `honeygain.com`. `http://honeygain.com`, `https://evilhoneygain.com`, `https://honeygain.com.evil.test` and `https://honeygain.com@evil.test` do not.
5. No match: `vault unavailable`, no container. The runner logs a count of candidates, never an item name, username, domain or value.

Keep one login item per domain in the collection. A subdomain item with a lower id wins over the apex item (`admin.honeygain.com` before `honeygain.com`), and that is by design.

Pipeline rules, all `pipeline file refused` before any vault call:

- An unknown or missing key in an entry, or a non-string value.
- At most 20 entries per step and 50 per pipeline.
- `env` repeated within one step, across the step's `env`, `secrets` and `vault`.
- An `env` name that appears in any `secrets` list or `env` map anywhere in the pipeline.
- One `env` name mapped to two different `(domain, field)` pairs anywhere in the pipeline. The same name mapped to the same pair in two steps is allowed.
- `vault` on a step that is not marked `schedule = true`, or that has `docker = true`.

Runtime rules:

- Only a step that declares an entry receives its value. A sibling step gets nothing.
- Each domain is resolved once and each distinct `(domain, field)` is read once, before the first container starts, with the vault credentials the runner holds. The runner then logs out and deletes the `bw` data directory before any step starts.
- Refused with the fixed text `vault unavailable` (no name, no count): no matching item, the field is missing or empty or holds a NUL, a value has a trimmed line under 4 characters, a vault key is missing from Bitwarden, `bw` is missing or fails, logout or cleanup fails. No container starts.
- Not supported: TOTP codes, attachments, notes, more than one account, `uri` as a field.
- Values are masked in every output like step secrets. A step that prints one in a transformed form (reversed, split) is not masked; the step is reviewed code on `main`.
- The vault is read only for scheduled `main` rows of an entry with `secret_branches = ["main"]` and an `id`, and for a manual `ci --step` run under the gate of the manual-run section (0.8.0). A push row never reads it.

## Bitwarden keys the tick reads (owner-created)

Stored in the plain lane's Bitwarden project as `<repo>/<NAME>` where `<repo>` is the watched repo `owner/name` (separator `/`, `FCI_KEY_SEP`), for example `sudtanj/factory-monorepo/FACTORY_CI_VAULT_CLIENTID`:

| Key | Needed for |
|---|---|
| `FACTORY_CI_SCHEDULE_TOKEN` | a scheduled row (the claim write): a fine-grained token for the watched repo only, Contents read and write, nothing else |
| `FACTORY_CI_VAULT_CLIENTID`, `FACTORY_CI_VAULT_CLIENTSECRET`, `FACTORY_CI_VAULT_PASSWORD` | a `vault` row, handed to the `bw` child only as `BW_CLIENTID`, `BW_CLIENTSECRET`, `BW_PASSWORD` |
| `FACTORY_CI_VAULT_ORGID`, `FACTORY_CI_VAULT_COLLECTIONID` | a `vault` row, `--organizationid` and `--collectionid` |

The watch entry needs a numeric `id`, or the frozen script cannot resolve the per-repo names.

## Manual run of one marked step

Added 2026-11-29 (owner requirement). The manual workflow `factory-monorepo-ci.yml` has an optional input `step` (empty by default); a non-empty value becomes `ci --step NAME`.

| Case | Expect |
|---|---|
| `ci --step claim`, private repo, ref `main`, entry `secret_branches` exactly `["main"]`, `claim` marked | runs `claim` and its needs only (`install`, not `check`); no claim written, no schedule status; Loki line `manual run`; vault and secrets read as on a scheduled row (0.8.0 for `vault`) |
| ref other than `main`, a pull-request or fork ref | `[runner] step not allowed`, no `bw` call, no container |
| `NAME` unmarked or unknown | `[runner] step not allowed` (refused, not run without secrets) |
| repo not private, or `secret_branches` not the literal `["main"]` | `[runner] step not allowed` |
| marked step with `vault` on 0.7.0 | `[runner] vault unavailable` |
| `local --step claim` where `claim` has `vault` | `[runner] vault unavailable`; `local` never reads the vault |
| `ci` without `--step` | marked steps skipped, as in the table above |

Authorization: `workflow_dispatch` is limited to users with write access to the infrastructure repo, and the job runs only from `main` of that repo in the Environment `factory-ci`. A manual run writes no claim, posts no schedule status and never reads `FACTORY_CI_SCHEDULE_TOKEN`. Step output stays dark as on a scheduled run. A real Honeygain test run needs the vault, so it works from runner 0.8.0.
