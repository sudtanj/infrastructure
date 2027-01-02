# honeygain

The official [`honeygain/honeygain`](https://hub.docker.com/r/honeygain/honeygain) client, repackaged as
`docker.io/sudtanj/honeygain` for `linux/arm64` and `linux/amd64` (specs/023-opi-honeygain). It holds the
client, `libhg.so`, `libmsquic.so.2`, the glibc loader, `libc`, `libpthread`, `libdl`, `libgcc_s` and what
distroless static ships. No shell or package manager, and it runs as uid 65532.

## Run

```bash
docker run -d --name honeygain --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  docker.io/sudtanj/honeygain:<version> -tou-accept -email <email> -pass <password> -device <name>
```

The client takes the password only as `-pass`, so `docker inspect` and `ps` on the host show it. Use a password
this account alone uses. This command does not filter DNS or keep the container off your local network.

Honeygain's terms of use forbid republishing its application. This repository publishes it anyway, and
Honeygain may suspend the account or ask Docker Hub to take the image down.

## Versions

No version is committed. Before each build `upstream.sh` takes the highest `x.y.z` tag of
`honeygain/honeygain`, never below the version of `sudtanj/honeygain:current`, and the index digests of that
tag and of the two distroless images. It writes `versions.env` and `tags`, both ignored by git. The publish job
tags the image with the version and `current`.

The `honeygain-versions` workflow runs the same resolver once a day and starts the image build from `main` when
the result differs from what `current` was built from. Each new upstream version is built without review and
can be deployed without review. The build starts the client (`-tou-get`, no account, no network), so running
the daily job means you accept Honeygain's terms for each new version. To stop new versions, disable the
workflow and do not merge changes under `docker-images/`, which also start a build.

If a new upstream version grows past `max-unpacked` or `max_compressed`, the build fails every day and
`current` stays on the old version. Check the new size and raise both caps in one PR.

`current` never moves to a lower version. If upstream publishes a wrong high tag such as `999.0.0` and
`current` follows it, wait until upstream removes that tag, then delete the `current` tag on Docker Hub;
the next daily run rebuilds from the real highest tag.

## Checks

The Dockerfile starts the client on both platforms, so a missing library fails the build. `smoke.sh` checks the
user, the version label, the file list and the sizes: at most `max-unpacked` bytes unpacked and `max_compressed`
bytes as `docker save | gzip`. A green build does not show that the client logs in.
