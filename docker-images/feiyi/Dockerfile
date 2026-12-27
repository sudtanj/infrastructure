# feiyi: Rust Paseo daemon + native Claude Code CLI + native Codex CLI on Alpine, amd64 only.
# Every download is pinned by a SHA-256. The five pins arrive as build arguments from the pins file
# (see scripts/ci/image-inputs.sh); there are no defaults, so an unset pin fails the build.

FROM alpine:3.23 AS codex
ARG CODEX_VERSION
ARG CODEX_SHA256
ADD --checksum=sha256:${CODEX_SHA256} https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/codex-x86_64-unknown-linux-musl.tar.gz /tmp/codex.tar.gz
RUN tar -xzf /tmp/codex.tar.gz -C /tmp \
 && install -m755 /tmp/codex-x86_64-unknown-linux-musl /usr/local/bin/codex

# gh and jadx are pinned by hand here; the checker does not track them.
FROM alpine:3.23 AS tools
ARG GH_VERSION=2.63.2
ARG GH_SHA256=912fdb1ca29cb005fb746fc5d2b787a289078923a29d0f9ec19a0b00272ded00
ARG JADX_VERSION=1.5.6
ARG JADX_SHA256=545ea2be9c242511bc145755cf4bda2485ade42966e096f8b4d3da2a230e8974
ADD --checksum=sha256:${GH_SHA256} https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz /tmp/gh.tar.gz
ADD --checksum=sha256:${JADX_SHA256} https://github.com/skylot/jadx/releases/download/v${JADX_VERSION}/jadx-${JADX_VERSION}.zip /tmp/jadx.zip
RUN apk add --no-cache unzip \
 && tar -xzf /tmp/gh.tar.gz -C /tmp \
 && install -m755 "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh \
 && mkdir -p /opt/jadx \
 && unzip -q /tmp/jadx.zip -d /opt/jadx \
 && chmod 755 /opt/jadx/bin/jadx

FROM alpine:3.23
ARG FEIYI_SHA256
ARG CLAUDE_CODE_VERSION
ARG CLAUDE_CODE_SHA256

# What agents need to do real work: a shell, git (+ssh remotes), ripgrep for Claude's search tools, and the
# C++ runtime the native Claude binary links. tini reaps orphaned grandchildren; su-exec drops root -> paseo.
# docker-cli drives the host Docker when the deploy shares its socket (PASEO_DOCKER_SOCKET=1). The second
# line backs feiyi's reverse-engineering skill: binaries (binutils, radare2), archives and HAR (unzip, jq),
# captures (tshark), APKs (jadx on the JRE).
RUN apk add --no-cache bash git openssh-client ca-certificates libgcc libstdc++ ripgrep tini su-exec docker-cli docker-cli-compose \
      binutils file xxd unzip jq radare2 tshark openjdk17-jre-headless \
 && ln -s /opt/jadx/bin/jadx /usr/local/bin/jadx \
 && adduser -D -u 1000 -h /home/paseo -s /bin/bash paseo \
 && mkdir -p /workspace \
 && chown paseo:paseo /workspace

COPY --from=tools /usr/local/bin/gh /usr/local/bin/gh
COPY --from=tools /opt/jadx /opt/jadx

# Low-priority launcher: agents run at the lowest CPU priority (and idle I/O class when available), so the
# daemon and its relay pings always win when the shared e2-micro core is contended.
COPY --chmod=755 <<'EOF2' /usr/local/bin/lowprio
#!/bin/sh
real="$1"; shift
if command -v ionice >/dev/null 2>&1; then
  exec nice -n 19 ionice -c3 "$real" "$@"
fi
exec nice -n 19 "$real" "$@"
EOF2
COPY --chmod=755 <<'EOF2' /usr/local/bin/claude
#!/bin/sh
exec /usr/local/bin/lowprio /usr/local/lib/agents/claude "$@"
EOF2
COPY --chmod=755 <<'EOF2' /usr/local/bin/codex
#!/bin/sh
exec /usr/local/bin/lowprio /usr/local/lib/agents/codex "$@"
EOF2

COPY --chmod=755 configure-codex-provider.sh /usr/local/bin/configure-codex-provider
COPY --chmod=755 entrypoint.sh /usr/local/bin/feiyi-entrypoint

# Daemon defaults for a network-reachable container on a free-tier VM. Claude Code: use the system ripgrep
# (musl), silence background work and never update itself (the binary is pinned and checksummed).
ENV DISABLE_UPDATES=1
ENV HOME=/home/paseo \
    PASEO_LISTEN=0.0.0.0:6768 \
    PASEO_RELAY_ENABLED=true \
    PASEO_LOG_CONSOLE_LEVEL=warn \
    USE_BUILTIN_RIPGREP=0 \
    DISABLE_AUTOUPDATER=1 \
    DISABLE_TELEMETRY=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    DISABLE_NON_ESSENTIAL_MODEL_CALLS=1 \
    DISABLE_ERROR_REPORTING=1 \
    DISABLE_BUG_COMMAND=1 \
    DISABLE_COST_WARNINGS=1 \
    GH_PROMPT_DISABLED=1 \
    GH_NO_UPDATE_NOTIFIER=1 \
    JAVA_HOME=/usr/lib/jvm/java-17-openjdk

# Most volatile last: a Claude-only bump rebuilds one layer.
ADD --checksum=sha256:${FEIYI_SHA256} --chmod=755 https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl /usr/local/bin/feiyi
COPY --from=codex /usr/local/bin/codex /usr/local/lib/agents/codex
ADD --checksum=sha256:${CLAUDE_CODE_SHA256} --chmod=755 https://downloads.claude.ai/claude-code-releases/${CLAUDE_CODE_VERSION}/linux-x64-musl/claude /usr/local/lib/agents/claude

WORKDIR /workspace
EXPOSE 6768

# Stays root so the entrypoint can heal volume ownership, then drops to paseo.
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/feiyi-entrypoint"]
CMD []
