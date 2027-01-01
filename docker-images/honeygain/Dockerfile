# Honeygain (specs/023-opi-honeygain): the official client and its two libraries on distroless static, with the
# loader and four glibc libraries from distroless cc. versions.env holds the version and every digest.
ARG HONEYGAIN_VERSION
ARG HONEYGAIN_SHA256
ARG CC_SHA256
ARG STATIC_SHA256

FROM honeygain/honeygain:${HONEYGAIN_VERSION}@sha256:${HONEYGAIN_SHA256} AS upstream
FROM gcr.io/distroless/cc-debian13@sha256:${CC_SHA256} AS libs
FROM gcr.io/distroless/static-debian13:nonroot@sha256:${STATIC_SHA256} AS base

# distroless is usrmerged: each loader goes to its real path, never through the /lib or /lib64 link.
FROM base AS rt-amd64
COPY --from=libs /usr/lib64/ld-linux-x86-64.so.2 /usr/lib64/ld-linux-x86-64.so.2

FROM base AS rt-arm64
COPY --from=libs /usr/lib/ld-linux-aarch64.so.1 /usr/lib/ld-linux-aarch64.so.1

FROM rt-${TARGETARCH}
ARG HONEYGAIN_VERSION
ARG GIT_REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/sudtanj/infrastructure" \
      org.opencontainers.image.revision="${GIT_REVISION}" \
      org.opencontainers.image.version="${HONEYGAIN_VERSION}"
COPY --from=libs /usr/lib/*-linux-gnu/libc.so.6 /usr/lib/*-linux-gnu/libpthread.so.0 \
     /usr/lib/*-linux-gnu/libdl.so.2 /usr/lib/*-linux-gnu/libgcc_s.so.1 /usr/lib/
COPY --from=upstream /app/honeygain /usr/local/bin/honeygain
COPY --from=upstream /usr/lib/libhg.so* /usr/lib/
COPY --from=upstream /usr/lib/libmsquic.so.2* /usr/lib/
ENV LD_LIBRARY_PATH=/usr/lib HOME=/home/nonroot
WORKDIR /home/nonroot
USER 65532:65532
# No shell and no ldd here, so starting the client is how a missing library fails the build. arm64 runs under QEMU.
RUN --network=none ["/usr/local/bin/honeygain", "-tou-get"]
ENTRYPOINT ["/usr/local/bin/honeygain"]
