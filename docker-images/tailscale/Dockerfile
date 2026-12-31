# syntax=docker/dockerfile:1
# Minimal Tailscale (specs/022-opi-tailscale): tailscaled and the CLI as one static binary built from source,
# on distroless static. versions.env holds every version and digest. The builder runs on the build platform
# and cross-compiles, and the last stage only copies, so arm64 needs no QEMU.
ARG TAILSCALE_VERSION
ARG GO_VERSION
ARG GOLANG_SHA256
ARG DISTROLESS_SHA256

FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine@sha256:${GOLANG_SHA256} AS build
ARG TAILSCALE_VERSION
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org \
    GOFLAGS="-mod=readonly -buildvcs=false"
WORKDIR /src
COPY go.mod go.sum features.txt ./
RUN go mod download
ARG TARGETOS TARGETARCH
COPY entrypoint ./entrypoint
# A feature that upstream adds or renames must be listed in features.txt before the image builds again.
# amd64 is built without inlining to stay under 17 MB. arm64, which the Pi runs, fits with inlining on.
RUN set -eu; \
    go run tailscale.com/cmd/featuretags --list >/tmp/list; \
    sed -n 's/^ *\([a-z0-9_]*\): .*/\1/p' /tmp/list | sort >/tmp/upstream; \
    sed 's/^[a-z]* //' features.txt | sort >/tmp/listed; \
    diff /tmp/listed /tmp/upstream || { echo "features.txt differs from featuretags --list" >&2; exit 1; }; \
    omit=$(sed -n 's/^omit //p' features.txt | tr '\n' ,); \
    tags=$(go run tailscale.com/cmd/featuretags --add=cli --remove="${omit%,}"); \
    echo "tags: $tags"; \
    test "$(go list -m -f '{{.Version}}' tailscale.com)" = "v$TAILSCALE_VERSION"; \
    gcflags=; \
    if [ "$TARGETARCH" = amd64 ]; then gcflags=all=-l; fi; \
    CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -tags "$tags" -trimpath -gcflags="$gcflags" \
        -ldflags "-s -w -X tailscale.com/version.longStamp=$TAILSCALE_VERSION -X tailscale.com/version.shortStamp=$TAILSCALE_VERSION" \
        -o /out/bin/tailscaled tailscale.com/cmd/tailscaled; \
    CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags "-s -w" -o /out/bin/entrypoint ./entrypoint; \
    info=$(go version -m /out/bin/tailscaled); \
    echo "$info" | grep -q "GOARCH=$TARGETARCH\$"; \
    echo "$info" | grep -qE "[[:space:]]-tags=$tags\$"; \
    echo "$info" | grep -q 'CGO_ENABLED=0'; \
    echo "$info" | grep -q -- '-trimpath=true'; \
    echo "$info" | grep -qE "(mod|dep)[[:space:]]+tailscale\.com[[:space:]]+v$TAILSCALE_VERSION([[:space:]]|\$)"; \
    size=$(wc -c </out/bin/tailscaled); \
    echo "size: tailscaled linux/$TARGETARCH $size bytes, entrypoint $(wc -c </out/bin/entrypoint) bytes"; \
    test "$size" -le 17000000; \
    ln -s tailscaled /out/bin/tailscale; \
    install -D -m 0644 "$(go list -m -f '{{.Dir}}' tailscale.com)/LICENSE" /out/licenses/tailscale/LICENSE

FROM gcr.io/distroless/static-debian13@sha256:${DISTROLESS_SHA256}
ARG GIT_REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/sudtanj/infrastructure" \
      org.opencontainers.image.revision="${GIT_REVISION}"
COPY --from=build /out/bin/ /usr/local/bin/
COPY --from=build /out/licenses/ /usr/share/licenses/
# No log upload and with it no on-disk log buffer; nftables because there is no iptables binary; caches on
# the /tmp tmpfs so the root filesystem can be read-only.
ENV TS_NO_LOGS_NO_SUPPORT=true TS_DEBUG_FIREWALL_MODE=nftables HOME=/tmp XDG_CACHE_HOME=/tmp/.cache
ENTRYPOINT ["/usr/local/bin/entrypoint"]
