# PacketStream (specs/024-opi-packetstream): the client of PacketStream's signed catalog on distroless static.
# fetch.sh downloads client-<arch> and checks it; upstream.sh writes the values of the ARGs to versions.env.
ARG STATIC_SHA256

FROM gcr.io/distroless/static-debian13:nonroot@sha256:${STATIC_SHA256}
ARG TARGETARCH
ARG PS_VERSION
ARG GIT_REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/sudtanj/infrastructure" \
      org.opencontainers.image.revision="${GIT_REVISION}" \
      org.opencontainers.image.version="${PS_VERSION}"
COPY --chmod=0555 client-${TARGETARCH} /usr/local/bin/psclient
ENV PS_IS_DOCKER=true HOME=/var/lib/packetstream GOMEMLIMIT=64MiB
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/psclient"]
