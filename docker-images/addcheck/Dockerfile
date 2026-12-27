FROM alpine:3.23
ADD --checksum=sha256:ef4c574a90b1cfe128cd39f4a607567fad10312e130db64057e9a60ed3c4c3ac --chmod=755 https://downloads.claude.ai/claude-code-releases/2.1.358/linux-x64-musl/claude /usr/local/bin/claude
RUN apk add --no-cache libgcc libstdc++ \
 && test -x /usr/local/bin/claude \
 && /usr/local/bin/claude --version
