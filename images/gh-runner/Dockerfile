# syntax=docker/dockerfile:1
# Runner image for the self-hosted GitHub runner (specs/002-vm-gh-runner). Both base references are
# pinned by digest and the runner tarball by checksum; bump RUNNER_VERSION and the checksum together.
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c AS fetch
ARG RUNNER_VERSION=2.339.1
ADD --checksum=sha256:54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz /runner.tgz
# Root ownership and no group or other write are fixed here, before the copy, so the final stage stores the tree once.
RUN mkdir /runner && tar --no-same-owner -xzf /runner.tgz -C /runner && chown -R root:root /runner && chmod -R go-w /runner

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
ARG GIT_REVISION=unknown
LABEL io.gh-runner.image=true
LABEL org.opencontainers.image.source="https://github.com/sudtanj/sudtanj-infrastructure" \
      org.opencontainers.image.revision="${GIT_REVISION}"
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git curl libssl3 libstdc++6 zlib1g libgcc-s1 \
 && rm -rf /var/lib/apt/lists/* \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} + \
 && useradd --uid 10001 --home-dir /home/runner --no-create-home --shell /usr/sbin/nologin runner
# The install tree stays root-owned: a job can write only _work, /tmp and _diag.
COPY --from=fetch /runner /home/runner
RUN mkdir -p /state /home/runner/_work /home/runner/_diag \
 && chown 10001:10001 /home/runner/_work \
 && ln -s /state/.runner /home/runner/.runner \
 && ln -s /state/.credentials /home/runner/.credentials \
 && ln -s /state/.credentials_rsaparams /home/runner/.credentials_rsaparams
COPY --chmod=0755 entrypoint.sh probe.sh clean.sh reap.sh /opt/gh-runner/
COPY --chmod=0755 hooks/ /opt/gh-runner/hooks/
ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
    DOTNET_EnableDiagnostics=0 \
    DOTNET_gcServer=0 \
    DOTNET_gcConcurrent=0 \
    ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 \
    ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/gh-runner/hooks/job-started.sh \
    ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/gh-runner/hooks/job-completed.sh
USER 10001
WORKDIR /home/runner
ENTRYPOINT ["/opt/gh-runner/entrypoint.sh"]
