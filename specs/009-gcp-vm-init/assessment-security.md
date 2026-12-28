# Security assessment: 009 GCP VM init (threat model)

Reviewer: security. Date: 2026-12-28. Read-only review of spec.md, plan.md, tasks.md, the current `scripts/vm/*.sh`, `vm-run.yml`, `ci.yml`, the reference scripts and `dilu-env`. Nothing was run and nothing was changed.

**Summary**: the secret transport (header on stdin, per-script allowlist, `GCPVM_IN_` prefix, env file) is sound. Two things block the build: feiyi may listen unauthenticated on a host port next to full-access agents, and the control that keeps write-access users away from 28 secrets is an owner step the plan marks "Pass". Six majors follow: exit node and routes, the metadata server, two unverified downloads, and a weak test for the public-log rule.

## Not covered

- No live check of the VM, the tailnet ACL, the Bitwarden machine account, the GitHub environment settings, the rulesets or the `FEIYI_AUTOMERGE` variable. Each finding that depends on one says so.
- The feiyi daemon's own auth protocol (what `PASEO_PASSWORD` protects, rate limits, relay behaviour). Its source is not in this repository.
- Tailscale and Docker CLI behaviour (`--auth-key=file:`, `--env-file` on a pipe) was not run. Both are marked "verify".
- `scripts/ci/*`, `dilu-gcp-ssh` internals beyond its output path, the gh-runner image, and the repository the runner serves.
- No script exists yet, so every script-level item is a requirement on T003 and T004, not a bug in code.

## Trust boundaries and data

| Boundary | Who is on each side | What crosses |
|----------|--------------------|--------------|
| B1 Dispatch | Any user with write access, to the workflow | Three booleans |
| B2 Environment gate | `gcp-vm` branch policy, then Bitwarden | The Bitwarden access token, then up to 28 values |
| B3 Public log | Hosted runner step output, to the whole internet | Exact-match masked text from the step and from the VM |
| B4 IAP SSH stdin | Hosted runner, to root on the VM | Header lines, then script text |
| B5 VM root, to feiyi container | Host root, to uid 1000 agents with `danger-full-access` | Env file values: GitHub token, Anthropic and Codex keys, `PASEO_PASSWORD`, Turso token and passphrase |
| B6 Network | VPC, tailnet, internet, to the VM | Port 6768, exit-node and subnet-route traffic, port 22 via IAP |
| B7 Supply chain | Docker Hub, `pkgs.tailscale.com`, upstream releases, to root on the VM | A root-run binary and a container that receives every secret |

Highest-value secrets: `TS_AUTHKEY`, `GH_TOKEN`, `ANTHROPIC_*`, `CLAUDE_CODE_OAUTH_TOKEN`, `CODEX_API_KEY`, `PASEO_PASSWORD`, `FEIYI_BACKUP_TURSO_TOKEN` with `FEIYI_BACKUP_PASSPHRASE` (together they open the backups), `GCP_SA_KEY` (root on the VM through OS Login and `sudo`).

## Findings

### Blocker

**B-1. feiyi can run on the host network with no password, next to full-access agents.**
Where: plan.md:167 (`CODEX_API_KEY` and `GH_TOKEN` must be non-empty, no mention of `PASEO_PASSWORD`), spec.md FR-010 and AC-015 (`PASEO_PASSWORD` optional). Reference: `init-feiyi.sh:299` only warns; `:487` `--network=host`; `:505` `PASEO_LISTEN=0.0.0.0:6768`; `:579-580` seeds `sandbox_mode = "danger-full-access"` and `approval_policy = "never"`; `:530` `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0`.
Attack: with an empty password the reference's own warning says direct connections are unauthenticated. Anyone who reaches 6768 can start an agent that runs shell commands without approval inside a container that holds every feiyi secret. Reach: any VPC host (the default network allows internal traffic), any tailnet peer the ACL lets through, and anything the exit node or accepted routes bridge. The only GCP firewall rule the bootstrap creates is IAP port 22, so the internet is closed, but nothing on the VM restricts 6768.
Impact: remote code execution as uid 1000, theft of all feiyi secrets, push access through `GH_TOKEN`, and access to the metadata server (B-1 chains into M-2).
Fix:
1. `input` step: fail when `PASEO_PASSWORD` is empty, as for `CODEX_API_KEY` and `GH_TOKEN`. Require 24 or more characters. Name the key only.
2. Add a VM firewall rule in `feiyi.sh`, idempotent, in its own chain like `boot.sh` does: accept 6768 on `lo` and `tailscale0`, reject elsewhere. Match on interface names; `public.sh` bans private-range literals.
3. Static rule `feiyi-password`: `feiyi.sh` holds a failure branch that names `PASEO_PASSWORD`.
4. AC-015 and FR-010: move `PASEO_PASSWORD` from optional to required. Update the empty-value step in the quickstart.

**B-2. The gate between write access and 28 secrets is unverified, and the plan scores it "Pass".**
Where: plan.md:414 ("Owner check"), spec.md R8 and owner step 1; `vm-run.yml:15` and the planned job `if:`.
The `if: github.ref == 'refs/heads/main'` line protects nothing: a user with write access pushes a branch, edits that line, and dispatches from the branch. The real gates are (a) the `gcp-vm` deployment branch policy, (b) the token living only as an environment secret, (c) the `main` ruleset, and (d) the Bitwarden machine account scope. None is code, none is tested, and R8 admits that a missing environment is auto-created with no protection.
Attack: if the Bitwarden token also exists at repository or organisation level, or the environment has no branch policy, a collaborator's branch workflow loads it, calls `dilu-env` with an empty `DILU_KEYS` (which loads every secret the account can read), and prints the values base64-encoded. Masking is exact-match, so the encoded text passes into a public log. That is the whole secret set in one dispatch.
Fix, as pre-merge conditions the owner proves with commands and pastes the output into the PR (placeholders for names):
1. `gh api repos/<owner>/<repo>/environments/gcp-vm` shows `deployment_branch_policy` with `custom_branch_policies: true` and one policy, `main`, type branch. No tag policy.
2. `gh api repos/<owner>/<repo>/actions/secrets` and the org equivalent list no `BWS_ACCESS_TOKEN`. It exists only as an environment secret.
3. Add the owner as required reviewer on `gcp-vm`. A dispatch then waits for a click, so a merged change or a stolen collaborator token cannot run unattended. Leave "prevent self-review" off (sole owner).
4. The `main` ruleset requires a pull request, blocks force push and deletion, and has no bypass list that includes collaborators.
5. The Bitwarden machine account is read-only and scoped to one project that holds only the keys in `DILU_KEYS`. Never share it with other projects.
6. `tests/repo.sh` rule `wf-triggers`: the only `on:` keys across `.github/workflows/*.yml` are `push` (main), `pull_request`, `schedule`, `workflow_dispatch`. No `pull_request_target`, no `workflow_run`. Cheap, and it stops the next edit from opening the gate.
7. Change plan.md:414 from "Owner check" to "Open until the checks above are pasted".

### Major

**M-1. Exit node plus accept-routes plus a broad tag can turn the VM into a pivot into the VPC.**
Where: spec.md FR-007 (exit node default on, accept-routes default on), plan.md:152 and 154; reference `init-tailscale.sh:370-400` (forwarding sysctls), `:486` (`up` flags), `:614-632` (route guard).
- A tailnet peer that may use the exit node sends packets to any destination through the VM: VPC hosts (the VM NATs them out of its VPC interface) and the metadata server at the link-local address. The `GHR_FW` and `GHR_IN` chains in `boot.sh` and `runner.sh` match `docker0` only, so they never see `tailscale0` traffic.
- Metadata through the exit node returns the VM service account token. Tailscale may filter link-local forwarding; I did not verify it. Treat it as reachable until a live check shows otherwise.
- The route guard checks only the gateway and the metadata address. A peer that advertises a narrower prefix (one other VPC host, the VPC DNS address) passes the guard and hijacks that traffic. The guard also runs once, at deploy time; a route approved later is not checked.
- `tag:home` names the owner's home-side policy. If the ACL gives that tag reach into home subnets, a VM that runs agents and CI inherits it, and accept-routes lets the VM route into them.
Fix:
1. Default `TS_EXIT_NODE` to off. The spec lists it as a script default, so this is a one-word change. Turn it on only after the ACL is written. If the owner keeps it on, do 3 first.
2. Use a dedicated tag for this VM (for example `tag:gcp-vm`, a placeholder), not `tag:home`. ACL: only the owner's devices may reach it, on 22 and 6768; the VM may reach only the Codex endpoint it needs. No `autoApprovers` for exit node or routes on this tag.
3. When forwarding is on, `tailscale.sh` adds a drop rule for traffic that enters `tailscale0` and leaves any other interface towards the metadata address and the VM's own connected subnet. Derive the subnet from `ip -4 route` at run time (no literals). Put the rule in a script-owned chain with a lock, as `runner.sh` does.
4. Extend the `routes` step to re-check after 10 s and to fail on any accepted route that covers a connected-subnet host, not only the gateway and metadata.
5. Keep Tailscale SSH (`--ssh`) out. Add rule `ts-nossh`: no `--ssh` text in `tailscale.sh`.

**M-2. feiyi on the host network skips the firewall the runner container has, and the agents can read the VM's cloud credentials.**
Where: reference `init-feiyi.sh:487` (`--network=host`), `:489` (`apparmor=unconfined`); plan.md:179; `runner.sh:334-336` shows the runner gets `--cap-drop ALL`, `no-new-privileges`, and a metadata and private-range reject.
A prompt-injected agent in feiyi can `curl` the metadata server and read the VM service account token, reach every VPC host, and reach loopback services on the host. The seeded config removes sandbox and approvals.
Fix:
1. Owner check: the VM service account has no roles and the narrowest scopes (log write at most). Record the result in the PR.
2. Block metadata for the agents: an `OUTPUT` rule in a script-owned chain that rejects the metadata address for uid 1000 (`-m owner --uid-owner`). Root, dockerd and tailscaled keep access. Verify that uid 1000 owns no other host process.
3. Accept host network only for the port-6768 reason. Record in the PR why bridge mode with a publish bound to the tailnet address is rejected.
4. Drop `--security-opt apparmor=unconfined` if the Codex bubblewrap sandbox is not used. The seeded config sets `danger-full-access`, so the sandbox is already off and the flag buys nothing.

**M-3. The feiyi image is pulled by mutable tag, and an auto-merge chain feeds that tag.**
Where: spec.md:84 and plan.md:417 (`sudtanj/feiyi:latest`, "Note, unverified"); `feiyi-versions.yml:66` (`AUTOMERGE`); `docker-images/feiyi/versions.env` (hashes pinned inside the image build, good).
Chain: a daily bot opens a PR bumping the Claude Code, Codex and feiyi pins, resolved from the same upstream that serves the files, so the hash proves nothing against a hostile upstream. The PR auto-merges when the variable is set. The publish job moves `latest`. The next `feiyi` dispatch pulls it and hands it all eight secrets. One poisoned upstream release reaches the secrets with no human step.
Fix:
1. `feiyi.sh` pins `IMAGE=<repo>@sha256:<64 hex>` as a constant, like `runner.sh:60`. A reviewed PR updates it, with a 24-hour hold after the bump lands. Rule `feiyi-digest`: `IMAGE=` matches `@sha256:[0-9a-f]{64}`, no `:latest`.
2. Leave `FEIYI_AUTOMERGE` empty for the file that holds the digest, or keep the digest out of the bot's two pin files.
3. If the owner insists on `latest`: record accepted risk R10 in spec.md with the chain above, and put the pulled digest in the config hash and the VM log so a silent change shows.

**M-4. The Tailscale tarball is installed as root with no integrity check, and it auto-updates.**
Where: plan.md:149 and 417; reference `init-tailscale.sh:210` (version from a JSON endpoint), `:226` (download), `:229` (extract).
The version and the file both come from `pkgs.tailscale.com` over TLS. A compromised origin or a mis-issued certificate serves a trojaned `tailscaled` that runs as root, holds the node key, forwards traffic as an exit node, and sees the auth key. The check runs every 12 hours, so the VM takes the new binary unattended.
Fix: pin `TS_VERSION` and `TS_SHA256` as constants in `tailscale.sh`, update them by PR (reuse the bot pattern of `feiyi-versions.yml` without auto-merge), and verify with `sha256sum -c` before `tar -x`. Delete the 12-hour network check and the `TS_CHECK_MINUTES` stamp, which also removes an outbound request. If auto-update stays, verify the `.sha256` file Tailscale publishes next to each tarball (confirm the URL exists) and fail closed on a mismatch; that defends against corruption only, not a hostile origin. Rule `ts-pin`: a 64-hex constant, `sha256sum` before `tar`.

**M-5. The test that guards the public log cannot see what leaks.**
Where: plan.md:239 (`gcpvm-fd3`), plan.md:134 (`say`), plan.md:132-133 (steps 1 and 2 run before the redirect).
`gcpvm-fd3` rejects an unredirected `echo` or `printf`. It passes `say "peer $u failed"`, `say "$(tailscale status)"` and `say "identity $name"`, which write a tailnet name or address into the public log. `redact()` masks the literal secret values and a token shape, so a tailnet IP or node name is never masked. Everything printed before `exec 3>&1 >>log 2>&1` (lock, header read) also goes to the public log; today that is only names, but an error from `flock` or a missing `/run` prints bash text.
Fix:
1. Rule `gcpvm-say`: every `say` argument is a quoted literal, or only `$step`, `$LINENO` and `$action`, where `action` is assigned from a fixed list. Any other `$` in a `say` line fails. Fixtures: `say "peer $u"`, `say "$(...)"`, `say "$TS_IP"`.
2. Ban in both scripts, outside a comment: any command that lists all variables, `docker inspect` without `--format`, `docker logs`, `>&3` outside `say`, `BASH_XTRACEFD`, `PS4=`, and a `DEBUG` trap.
3. In the wrapper `--command`, send stderr of the whole `bash -c` to `/dev/null` until the script opens its log: `exec 2>/dev/null` before the loop, and let the script reopen it. Then step 1 and 2 errors cannot reach the log.
4. `redact()` also masks `tskey-[A-Za-z0-9-]+` and `login.tailscale.com/a/[A-Za-z0-9]+`. The login URL lets whoever opens it enrol the node into their own tailnet. Send all `tailscale up` output to the log only.
5. AC-029 says feiyi prints the redacted error. Reword to "writes it to the VM log; fd 3 gets `failed container line <n>`".

**M-6. Every dispatch loads every secret, and the child processes inherit them.**
Where: plan.md:99-103 and 126; `vm-run.yml:34-36` pattern.
A `runner`-only run loads `TS_AUTHKEY`, `PASEO_PASSWORD`, the Turso pair and the rest into the environment of `dilu-gcp-ssh` and `gh-runner-api.sh`. Both are pinned and trusted today, so this widens blast radius and opens no hole. Combined with B-2 it is why a gate bypass costs 28 secrets, not 6.
Fix (cheap if the plan needs the per-script `dilu-env` fallback for empty Bitwarden values anyway): one `dilu-env` step per script, each guarded by its `RUN_*`, each with its own `DILU_KEYS`. The `runner` step keeps today's six keys. If that stays rejected, note the cost in R7 and make B-2 items 1 to 5 hard preconditions.

### Minor

**m-1. The argv fallback for the auth key is not "root only".** plan.md:21 (D5) and 410. A process's command line is world-readable under `/proc` unless `hidepid` is set, so for up to 60 s every local user can read `--authkey=`. Fix: fail closed when `tailscale up --help` lacks `file:`, with `TS_AUTHKEY needs file: support`; the script installs a current binary, so the branch should never fire. Use a one-off, expiring key scoped to the tag, and empty the Bitwarden value once the node is enrolled (the script needs the key only for a first login). Add a fixture for `--authkey=` and `--auth-key=$` under `ts-noargv`.

**m-2. The header values sit in the exec-time snapshot of the running script's process environment.** plan.md:115, 133. `unset` clears the shell's copy for children, not the kernel's snapshot, which lives for 240 to 480 s. Root only, so low. Option: the wrapper puts the header on fd 4 (`exec 4< <(...)`) and the script reads it from there, so the values never enter an environment. Accept it if the cost is a wrapper rewrite, and write that down.

**m-3. The env file can outlive a SIGKILL.** plan.md:177. `timeout -k 10` sends KILL 10 s after TERM, and an `EXIT` trap does not run on KILL, so `/run/gcp-vm-feiyi.env.$$` can stay in tmpfs with all secrets until reboot. Fix: at the start of `main()` delete `/run/gcp-vm-feiyi.env.*` and the seed file; or pass `--env-file <(emit_env)` so the values live only in a pipe (verify the Docker CLI accepts a pipe path). Rule `feiyi-envfile` also asserts the stale-file cleanup line.

**m-4. The docker-socket opt-in stays as live code that is root-equivalent.** plan.md:179, spec.md:130, reference `init-feiyi.sh:162-176`. With `PASEO_DOCKER_SOCKET=1` the agent container gets the daemon: it starts a privileged container with the host filesystem mounted, reads every container's variables (runner token, feiyi secrets) and edits the firewall chains. Not reachable from the workflow today because the key is not forwarded, and `sudo` resets the environment, so no header or SSH session can set it. The code path, the default and AC-020 stay one line from a root compromise. Fix: delete the code path and drop AC-020 (preferred; YAGNI). Otherwise hard-code `PASEO_DOCKER_SOCKET=0` as a constant, never read it from the environment, and add rule `feiyi-nosock`: no `docker.sock` text outside a comment. If the legacy container ran with the socket mounted, tell the owner the first run removes agent Docker access.

**m-5. Header injection is well handled; two gaps remain.** Tested locally with bash: a subscript name (`GCPVM_IN_a[$(cmd)]=1`) is rejected as an invalid identifier, `=` in a value stays in the value (the first `=` splits), a name without `=` exports nothing, and the `GCPVM_IN_` prefix stops `LD_PRELOAD`, `BASH_ENV` and `PATH` from becoming real variables. Names are fixed by the workflow and the VM rejects any unknown name with exit 2.
- A blank line ends the header and the remainder runs as root script. A value containing a line break would inject script text, so the workflow check at plan.md:111 (`*[$'\n\r']*`) is the only barrier. It is correct, but fixture 8 (plan.md:227) only proves its line exists. Add a live fixture (quickstart) with a value of `a<LF><LF>touch marker` against a stub, expect exit 1 and no marker. Reject all C0 control characters (`[[:cntrl:]]`), not only LF and CR.
- Cap each value at 4096 bytes and the header at 64 lines in the wrapper's `read` loop.

**m-6. Peer and URL checks accept more than they need.** plan.md:146. `TS_PING_PEER` allows `@ % ? = &`, and `curl --url` accepts `file:`, `gopher:` and redirects. Add `--proto '=http,https' --max-redirs 0` to every `curl`, and restrict peers to `host`, `host:port` or `http(s)://host[:port][/path]`. Require `https://` for `CODEX_BASE_URL` unless the host is a tailnet name or address; the key travels in cleartext over any other `http://` path, and the DNS64 resolvers the script may add are third-party services.

**m-7. Tailnet DNS and `accept-dns`.** The reference passes `--accept-dns=true`. A tailnet admin setting can then answer names the VM resolves (registries, `github.com`). Fine while the owner is the only admin. Pass `--accept-dns=false` unless `CODEX_BASE_URL` needs a MagicDNS name.

**m-8. The agent container holds both halves of the backup secret.** `FEIYI_BACKUP_TURSO_TOKEN` and `FEIYI_BACKUP_PASSPHRASE` sit in one container with `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0`, so every agent subprocess inherits them. A prompt injection can read, delete or decrypt the backups. By design in feiyi; record it in R7. Use a Turso token limited to the one database, and a fine-grained `GH_TOKEN` scoped to named repositories with no admin or workflow scope. `docker inspect` shows the same values to the Docker group and root (R7, accepted).

**m-9. Public-repo disclosure.** The repository states the tag name, the default hostname, the memory budget and port 6768, which tells a scanner what to look for. None is secret. With B-1 fixed it is harmless; without B-1 it is a pointer. Keep real tailnet, node and VM names out of tests and PR text (T008 already says so).

## What already holds

- Header on stdin, names fixed in the workflow, per-script allowlist on the VM, `GCPVM_IN_` prefix, unknown names refused (plan.md:20, 133).
- No secret name in a `--command` string (AC-009) and the exact-lines test on the run block.
- `dilu-env` masks every loaded value of 4 or more characters, per line, longest first, and also emits `::add-mask::`. It unsets the Bitwarden token before the command runs. `dilu-gcp-ssh` requests no PTY, so the header is never echoed back, and it checks the host key against guest attributes.
- Values never reach argv or `-e`. The stream truncation rule (only `main()` at top level) makes a cut upload a syntax error.
- `TS_EXTRA_ARGS`, `TS_BIN_DIR` and the other word-split knobs are removed (D7).
- Mask limits to remember: exact match only, so base64, URL-encoded or split copies of a secret pass; values under 4 characters are not masked; derived values (tailnet IP, node name, container id) are not in `DILU_KEYS` and are never masked. This is why M-5 matters.

## Controls the plan must include (paste list)

1. [B-1] `PASEO_PASSWORD` required, 24 or more characters, checked in `input` before any change; rule `feiyi-password`.
2. [B-1] Port 6768 reachable only from `lo` and `tailscale0`, through a script-owned firewall chain, idempotent.
3. [B-2] Owner pastes into the PR: environment branch policy is exactly `main` (branches only); the Bitwarden token absent at repo and org level; owner is required reviewer on `gcp-vm`; `main` ruleset requires a PR and has no collaborator bypass; the Bitwarden machine account is read-only on one project holding only these keys.
4. [B-2] Rule `wf-triggers`: no `pull_request_target`, no `workflow_run`; `workflow_dispatch` only in `gcp-vm-run.yml`.
5. [M-1] `TS_EXIT_NODE` default off; dedicated tag instead of `tag:home`; no `autoApprovers`; drop rule for exit-node traffic to metadata and the connected subnet; route re-check covers any connected-subnet host.
6. [M-2] VM service account has no roles; metadata blocked for uid 1000; drop `apparmor=unconfined` or justify it.
7. [M-3] `IMAGE` pinned by digest in `feiyi.sh`, rule `feiyi-digest`, no auto-merge on the digest; or accepted risk R10 written down.
8. [M-4] `TS_VERSION` and `TS_SHA256` pinned, `sha256sum -c` before `tar -x`, rule `ts-pin`.
9. [M-5] Rules `gcpvm-say` and the ban list; stderr to `/dev/null` before the log opens; `redact()` covers `tskey-` and login URLs; AC-029 reworded to log only.
10. [M-6] One `dilu-env` step per script, or an explicit R7 note and the B-2 preconditions as hard gates.
11. [m-1] `file:` auth key required, otherwise fail; one-off expiring key; Bitwarden value emptied after enrolment.
12. [m-3] Stale env-file cleanup at start, or `--env-file` on a pipe.
13. [m-4] Docker-socket code path deleted, or constant 0 plus rule `feiyi-nosock`.
14. [m-5] Cap value and header size; reject all control characters; live fixture for an injected blank line.
15. [m-6] `curl` always with `--proto '=http,https' --max-redirs 0 --url`; `https://` required off-tailnet.
16. [all] Quickstart 8 stays: read the first ten run logs by hand for any address, name or tag before closing the feature.

## Severity table

| ID | Severity | Needs live proof |
|----|----------|------------------|
| B-1 | Blocker | No (reference line 299 states it) |
| B-2 | Blocker | Yes: environment and secret listings |
| M-1 | Major | Yes: ACL, exit-node approval, metadata through the VM |
| M-2 | Major | Yes: VM service account roles |
| M-3 | Major | No |
| M-4 | Major | No |
| M-5 | Major | No (static) |
| M-6 | Major | No |
| m-1 to m-9 | Minor | m-1 and m-3 on the VM |
