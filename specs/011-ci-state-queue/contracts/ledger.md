# Contract: the claim ledger

The ledger is the watched repo itself. One claimed slot is one GitHub release and so one git tag. Nothing is seeded and no other repo exists. Tag, name and body grammar: [factory-ci-toml.md](factory-ci-toml.md) (section "The claim tag"). All calls go to `api.github.com`, redirects off, 30 s limit, one retry on no answer or 5xx. A 403, a 429 or `x-ratelimit-remaining: 0` pauses calls until `retry-after`, `x-ratelimit-reset` or 60 s, at most 120 s. Mutations are at least 1 s apart.

## Calls

| Who | Purpose | Call | Token |
|---|---|---|---|
| plan | find the claim of slot `due` | `GET /repos/{o}/{r}/releases/tags/{tag}` for `-0`, then `-1` only after a stale `-0`; 404 is "no claim"; the `Date` header is the server time | `FACTORY_CI_TOKEN` (read) |
| job | read before create | the same GET | `FACTORY_CI_TOKEN` |
| job | claim | `POST /repos/{o}/{r}/releases` `{"tag_name":T,"target_commitish":SHA,"name":T,"body":"r.<epoch>.<runid>","draft":false,"prerelease":true,"make_latest":"false"}`; 201 claimed, 422 taken | `FACTORY_CI_TOKEN` |
| job | finish | `PATCH /repos/{o}/{r}/releases/{id}` `{"body":"p.<epoch>.<runid>"}` or `f.`; 3 tries | `FACTORY_CI_TOKEN` |
| job | list for retention | `GET /repos/{o}/{r}/git/matching-refs/tags/factory-ci-schedule/{project}/?per_page=100`; keep only names that match the grammar for exactly that project | `FACTORY_CI_TOKEN` |
| job | delete an old claim | `GET releases/tags/{tag}` for the id, `DELETE /repos/{o}/{r}/releases/{id}`, `DELETE /repos/{o}/{r}/git/refs/tags/{tag}`; 404 counts as gone; at most 5 per run | `FACTORY_CI_TOKEN` |

The `{tag}` path segment is the tag with `/` as is; if the canary C3 shows GitHub wants `%2F`, the client encodes it (one place in `ledger.rs`).

## Rules

- The token goes only into the `Authorization` header of `api.github.com` calls and the clone header scoped to `https://github.com/`; never into argv, a file or a git config.
- A claim is changed only by its creator. Readers read a body that is missing, malformed, more than 120 s ahead of their `Date`, or whose epoch is earlier than the slot instant (a forgery: a real claim is made at or after its slot) as stale; `r` with the epoch 3600 s or more behind `Date` is stale.
- Create decision: 201 claimed. 422: look the tag up; a body with this run's id means created, anything else (or no confirmation) means lost and the job exits silently. Timeout or 5xx: look the tag up once and decide the same way, else retry the create once. Any other 4xx: `schedule claim failed`.
- Attempt: `-0` absent: create `-0`. `-0` stale: create `-1`. `-1` exists: nothing to do (a stale `-1` makes `plan` post one `error` status, no third run). Otherwise lost.
- Sweep keeps the 4 newest names of the project (name order is time order), never the claim just run.
- No cancel handler: a cancelled job leaves `r`, which goes stale (FR-064).

## Order in the scheduled job (amended 2026-11-29)

1. Read-only lookup of `-0` (and `-1` after a stale `-0`); a taken slot ends silently (`claim lost`) before any master-password login.
2. Pull the step images, read the vault, check `results`.
3. Create the claim; a 422 here is also "lost". Failures at step 2 are pre-claim errors (FR-074): the slot stays due.
4. The claim create and the finish `PATCH` read the response header `github-authentication-token-expiration`; at 14 days or less the job writes `schedule token expires in <n> days` (count only, no status).

The tag is at most 200 bytes. The sweep's prefix list also returns nested projects (`x` returns `x/y/...`); only exact-project names are kept.
