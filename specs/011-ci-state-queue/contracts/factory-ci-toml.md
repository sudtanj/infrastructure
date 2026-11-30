# Contract: `[schedule]`, step `schedule = true` and step `vault` in `.factory-ci.toml`

Status: final as of 2026-11-29 (third revision of the day: ledger in the watched repo, vault by domain, step key `schedule`). The factory-monorepo plans for the Honeygain Lucky Pot project cite this file. A change here needs a dated clarification in `spec.md`.

Runner release: everything below ships in 0.7.0 (one release). Runner 0.6.0 and older refuse `[schedule]`, `schedule = true`, `results`, `vault` and the watch key `accept_unprotected_main` (`pipeline file refused` or a watch-file error), so a project adds them only after the tick runs 0.7.0.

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
- Examples: `every = "1d"`, `offset = "15m"` is 00:15 UTC daily (the Lucky Pot schedule). `every = "6h"` is 00, 06, 12, 18 UTC. `every = "7d"` lands on Thursday 00:00 UTC (the epoch was a Thursday); Monday 09:00 UTC weekly is `every = "7d"`, `offset = "105h"`.
- Missed slots run once. The tick runs a due slot on its next run: usually within 5 to 10 minutes of the slot, at worst behind the longest tick (job limit 45 minutes). A due slot stays due until the next slot starts.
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
- `[schedule]` with no marked step: `pipeline file refused`. A marked step with no `[schedule]` table is allowed: `plan` never schedules it, push rows skip it, and `ci --step NAME` can run it (a supervised first run before the schedule is on).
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
| marked step, no `[schedule]` table | file accepted; never scheduled; push skips it; `ci --step` runs it |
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

How the item is chosen (amended 2026-11-29: the owner replaced the item name by the domain; the owner's "first found" rule stays):

1. The runner lists the one collection of the dedicated account (`--organizationid` and `--collectionid`) and parses it into a minimal record per item (`id`, `type`, URIs, the declared fields). Other items are dropped unread.
2. A login item matches a domain when at least one of its URIs has the scheme `https` (any letter case) and a host that, lower-cased and without a trailing dot, equals the domain or ends with `.` plus the domain. The host is the authority up to the first of `/`, `?`, `#` or `\`. A URI with userinfo (`@` in the authority), a control character, a tab or newline, a `%` in the host, an empty host or a leading dot never matches. A port is ignored. `http`, other schemes and items with no URI never match.
3. Matching items are sorted by item id, bytewise ascending, and the first is the item. The id is a UUID: the order is the same on every run and is not the order of creation. When more than one item matches, the runner still takes the first and writes the fixed line `vault domain matched <n> items` (count only).
4. Match: `https://www.honeygain.com/`, `https://honeygain.com:8443/x`, `HTTPS://honeygain.com/`. No match: `http://honeygain.com`, `https://evilhoneygain.com`, `https://honeygain.com.evil.test`, `https://honeygain.com@evil.test`, `https://evil.test#.honeygain.com`, `https://evil.test?.honeygain.com`, `https://evil.test\.honeygain.com`, `https://honeygain.com%2eevil.test`, `https://.honeygain.com`, `https:///honeygain.com`. Each is a unit test.
5. No match: `vault unavailable` (reason `no match`), no container. The runner logs a count, never an item name, username, domain or value.
6. Failures map to a closed list of reasons: `key`, `bw`, `login`, `unlock`, `list`, `parse`, `no match`, `field`, `short`, `wipe`. The runner calls one script, `bw-list`, which does login, unlock, list, logout and the wipe in one process inside the runner image (on the tick in a throwaway container started by the runner from `FACTORY_CI_RUNNER_IMAGE`; in the manual `ci` directly), prints only the list, discards `bw` stderr and exits 11 (login), 12 (unlock), 13 (list), 14 (`bw` missing or wrong version) or 15 (wipe). No error text derived from `bw-list` or a parser reaches any line. After the read the runner prints `::add-mask::` for each value, its base64 form and each line of 4 or more characters. The data directory is in the container tmpfs, 0700, never in the mounted checkout.

Keep one login item per domain in the collection and give the runner's account the view-only role. A subdomain item with a lower id wins over the apex item (`admin.honeygain.com` before `honeygain.com`), and that is by the owner's rule.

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
- The vault is read only for scheduled `main` rows of an entry with `secret_branches = ["main"]` and an `id`, and for a manual `ci --step` run under the gate of the manual-run section. A push row never reads it.

## Bitwarden keys the tick reads (owner-created)

Stored in the plain lane's Bitwarden project as `<repo>/<NAME>` where `<repo>` is the watched repo `owner/name` (separator `/`, `FCI_KEY_SEP`), for example `sudtanj/factory-monorepo/FACTORY_CI_VAULT_CLIENTID`:

| Key | Needed for |
|---|---|
| `FACTORY_CI_TOKEN` | the claim write of a scheduled row (and every other call): fine-grained, watched repo only, Contents read and write, Commit statuses read and write, Metadata read; a `FACTORY_CI_SCHEDULE_TOKEN` variable is ignored |
| `FACTORY_CI_VAULT_CLIENTID`, `FACTORY_CI_VAULT_CLIENTSECRET`, `FACTORY_CI_VAULT_PASSWORD` | a `vault` row, handed to the `bw` child only as `BW_CLIENTID`, `BW_CLIENTSECRET`, `BW_PASSWORD` |
| `FACTORY_CI_VAULT_ORGID`, `FACTORY_CI_VAULT_COLLECTIONID` | a `vault` row, `--organizationid` and `--collectionid` |

The watch entry needs a numeric `id`, or the frozen script cannot resolve the per-repo names.

## Manual run of one marked step

Added 2026-11-29 (owner requirement). The manual workflow `factory-monorepo-ci.yml` has an optional input `step` (empty by default); a non-empty value becomes `ci --step NAME`.

| Case | Expect |
|---|---|
| `ci --step claim`, private repo, ref `main`, entry `secret_branches` exactly `["main"]`, `claim` marked | runs `claim` and its needs only (`install`, not `check`); no claim written, no schedule status; Loki line `manual run`; vault and secrets read as on a scheduled row; works with no `[schedule]` table |
| ref other than `main`, a pull-request or fork ref | `[runner] step not allowed`, no `bw` call, no container; the runner is the enforcement point (the workflow passes `REF` unchanged), pinned by a Rust test |
| `main` not protected and no `accept_unprotected_main` | `[runner] main not protected`, no `bw` call, no container |
| `NAME` unmarked or unknown | `[runner] step not allowed` (refused, not run without secrets) |
| repo not private, or `secret_branches` not the literal `["main"]` | `[runner] step not allowed` |
| `local --step claim` where `claim` has `vault` | `[runner] vault unavailable`; `local` never reads the vault |
| `ci` without `--step` | marked steps skipped, as in the table above |

Authorization: `workflow_dispatch` is limited to users with write access to the infrastructure repo, and the job runs only from `main` of that repo in the Environment `factory-ci`. A manual run writes no claim, posts no schedule status and never reads `FACTORY_CI_SCHEDULE_TOKEN`. Step output stays dark as on a scheduled run.

## Step key `results`

Added 2026-11-29 (lead decision 5). A marked step may declare `results = ["claimed", "not ready"]`.

| Rule | Value |
|---|---|
| where | only on a step with `schedule = true`; on an unmarked step the file is refused |
| size | at most 8 strings; each 1 to 80 printable ASCII characters (0x20 to 0x7E); unique |
| shipped | only a stdout line equal to a declared string byte for byte (line end removed): to Loki as `result <string>`, and as the description of the final schedule status (last match wins) |
| dark | every other line stays dark, as for any step that holds secrets |
| refusal | after the vault read, a declared string that contains or is contained in a vault value, a secret value, or a base64 form or line of one: `pipeline file refused` before the claim |
| manual run | matching lines go to Loki; no status |

Test rows: declared line shipped; `claimed ` with a trailing space, `Claimed` and a line holding a canary not shipped; 8 entries pass, 9 fail; 80 characters pass, 81 fail; a tab or a non-ASCII character fails; `results` on an unmarked step fails; a string equal to a vault value ends the row before the claim.

## The merge gate and `accept_unprotected_main`

Added 2026-11-29 (lead decision 3), reduced to one call by the critique decision. A scheduled row is planned, and a manual step run proceeds, only when `main` of the watched repo is protected:

1. One call: `GET /repos/{o}/{r}/rules/branches/main` (token `FACTORY_CI_TOKEN`, read only) lists a `pull_request` rule with `required_approving_review_count >= 1`, `require_code_owner_review: true`, `dismiss_stale_reviews_on_push: true` and `require_last_push_approval: true`, a `non_fast_forward` rule and a `deletion` rule. `plan` makes the call for scheduled rows (once per repo per tick); the job does not repeat it; `ci --step` makes it itself.
2. Or the watch entry has `accept_unprotected_main = true` (the literal; any other value is a watch-file error). The row runs and the warning `main unprotected accepted` is written.
3. Neither: `plan` plans no row and adds the problem line `entry N: main not protected`; a manual run ends `[runner] main not protected` before any `bw-list` call. A 403, 404 or unreadable answer counts as "not protected".

There is no branch-protection fallback and no ruleset follow-up. The rules endpoint does not return bypass actors, so the runner cannot check "no bypass": the owner keeps the ruleset's bypass list empty (README, owner action). Private-repo rulesets need GitHub Pro on personal accounts, so on a free personal repo only the key can pass; canary C8 (first in the quickstart) decides which applies.

The key is new to the watch parser; 0.6.0 refuses an entry that has it. Set it only after the 0.7.0 bump; remove it before a rollback to 0.6.0. Test rows: each missing rule, a 403, a 404, the key with each wrong value, the key with a good value and the warning, and the manual run in each case.
