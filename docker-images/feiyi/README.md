# feiyi

[feiyi](https://github.com/sudtanj/feiyi) is a Rust rewrite of the [Paseo](https://github.com/getpaseo/paseo)
daemon for low-spec hosts. This image adds the native Claude Code CLI and the native Codex CLI on Alpine, with
no Node.js. It is published as `sudtanj/feiyi` for `linux/amd64` only.

The daemon is idle until you send a prompt. Open `http://<host>:6768` for the pairing page (needs
`PASEO_PASSWORD`), or scan the QR code or link in the container log. Print it again with
`docker exec -u paseo <container> feiyi pair`. Mount a folder at `/workspace` and a volume at `/home/paseo`
(feiyi state, Claude and Codex config).

## Environment variables

| Variable | Purpose |
|---|---|
| `PASEO_PASSWORD` | password for direct (non-relay) connections; set it for anything network-reachable |
| `PASEO_LISTEN` | bind address, default `0.0.0.0:6768` |
| `PASEO_HOSTNAMES` | extra DNS names for the Host check (`paseo.example.com,.lan`); IPs and localhost always pass |
| `PASEO_RELAY_ENABLED` | `true` or `false`: the Paseo E2EE relay for remote pairing |
| `PASEO_LOG_CONSOLE_LEVEL` | `debug`, `info`, `warn` or `error` |
| `ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN` | Claude Code auth (or run `claude /login` once in the container) |
| `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_MODEL` | Claude Code BYOK |
| `OPENAI_API_KEY` | Codex auth, seeded on first start |
| `CODEX_BASE_URL`, `CODEX_API_KEY`, `CODEX_MODEL` | Codex BYOK (Responses API endpoints only) |
| `GH_TOKEN`, `GITHUB_TOKEN` | `gh` and the git credential helper for private repositories |
| `GH_USERNAME`, `GH_EMAIL` | global git identity set at every start; the email defaults to `<username>@users.noreply.github.com` |

Optional: `PASEO_CLAUDE_MAX_LIVE` (3), `PASEO_CLAUDE_IDLE_SECS` (90), `PASEO_CODEX_IDLE_SECS` (300),
`PASEO_RELAY_ENDPOINT` (`relay.paseo.sh:443`).

## Pins

`versions.env` holds the five pins: the Claude Code and Codex versions and SHA-256 hashes, and the SHA-256 of
the feiyi binary. The build checks each download against its hash, and Claude Code never updates itself
(`DISABLE_UPDATES=1`). `gh` and `jadx` are pinned by hand in the `Dockerfile`. A daily workflow
(`feiyi-versions.yml`) proposes bumps: see the root README.

## Tags

`tags` lists the extra tags published next to `sha-<12>`: `latest`, `claude-<version>-codex-<version>` and
`feiyi-<first 12 hex of the feiyi hash>`. The `sha-<12>` tag of a commit maps to the `versions.env` at that
commit.
