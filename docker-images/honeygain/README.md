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

## Change the version

Set `HONEYGAIN_VERSION` in `versions.env` and the same line in `tags`, and `HONEYGAIN_SHA256` to the index
digest of that upstream tag. `CC_SHA256` and `STATIC_SHA256` pin the two distroless images. Running a new
version in CI (`-tou-get`, no account, no network) means you accept Honeygain's terms for it.

## Checks

The Dockerfile starts the client on both platforms, so a missing library fails the build. `smoke.sh` checks the
user, the version label, the file list and the sizes: at most `max-unpacked` bytes unpacked and `max_compressed`
bytes as `docker save | gzip`. A green build does not show that the client logs in.
