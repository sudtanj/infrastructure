# Image of the runner for the manual CI job (feature 008): the runner, the docker client, git,
# CA certificates and the pinned bws. Built by .github/workflows/rust-ci-runner-release.yml from
# binaries staged in amd64/ and arm64/ next to this file.
# Base: alpine 3.23, pinned by the multi-arch index digest (3.21 is end of life).
ARG TARGETARCH

# Throwaway stage: the apk unzip is the full one (busybox unzip lacks -Z) and never reaches the final image.
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2 AS unzip
RUN apk add --no-cache unzip

# One stage per architecture; ADD --checksum fails the build when the zip differs from its pin.
FROM unzip AS bws-amd64
ADD --checksum=sha256:f59ee150e42b82128d437087e9bac920053c6bfddcb960d20ce9386e5ac9bba6 https://github.com/bitwarden/sdk-sm/releases/download/bws-v2.1.0/bws-x86_64-unknown-linux-musl-2.1.0.zip /bws.zip
RUN unzip -p /bws.zip bws > /bws && chmod +x /bws

FROM unzip AS bws-arm64
ADD --checksum=sha256:eb0f1ae61d1c3b74244d2841233276e05c77e8be4da197ed90fc6248387005e1 https://github.com/bitwarden/sdk-sm/releases/download/bws-v2.1.0/bws-aarch64-unknown-linux-musl-2.1.0.zip /bws.zip
RUN unzip -p /bws.zip bws > /bws && chmod +x /bws

# bw: the standalone linux build of the Bitwarden CLI, 2026.10.1 (cli-v2026.10.1), pinned per architecture.
# The npm-build bundle was tried first and rejected: its bw.js requires ~25 node_modules at start-up that the zip does not hold.
FROM unzip AS bw-amd64
ADD --checksum=sha256:53384064abe7555039281bc2e6fe51846368ba60db9b7ba89de183409d7f6738 https://github.com/bitwarden/clients/releases/download/cli-v2026.10.1/bw-oss-linux-2026.10.1.zip /bw.zip
RUN unzip -p /bw.zip bw > /bw && chmod +x /bw

FROM unzip AS bw-arm64
ADD --checksum=sha256:9413e412ba2f8d3b179c54314c3d2d51c0b2ec25ed17b96a98b7c2d404b6d2a7 https://github.com/bitwarden/clients/releases/download/cli-v2026.10.1/bw-oss-linux-arm64-2026.10.1.zip /bw.zip
RUN unzip -p /bw.zip bw > /bw && chmod +x /bw

FROM bws-${TARGETARCH} AS bws

FROM bw-${TARGETARCH} AS bw

FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
# A global ARG is not visible inside a stage.
ARG TARGETARCH
LABEL org.opencontainers.image.source=https://github.com/sudtanj/infrastructure
# git: the ci command fetches the branch. docker-cli: it starts the step containers through the
# host socket. ca-certificates: https to GitHub, Bitwarden and the log store.
# gcompat, libstdc++ and libgcc: the standalone bw is a glibc build.
RUN apk add --no-cache git docker-cli ca-certificates gcompat libstdc++ libgcc
COPY --from=bws /bws /usr/local/bin/bws
COPY --from=bw /bw /usr/local/bin/bw
# bw-list: login, list, logout and wipe in one process (011 D3). The one caller is the runner.
COPY --chmod=0755 bw-list.sh /usr/local/bin/bw-list
# A broken bw fails the build here. The arm64 stage is not run (QEMU), only checksummed.
RUN if [ "$TARGETARCH" = amd64 ]; then bw --version; fi
# The binary stays at /rust-ci-runner: the tick's fetch step runs docker cp "$id:/rust-ci-runner".
COPY ${TARGETARCH}/rust-ci-runner /rust-ci-runner
USER 65532:65532
ENTRYPOINT ["/rust-ci-runner"]
