# packetstream

The PacketStream client that PacketStream's signed catalog lists, on distroless static, published as
`docker.io/sudtanj/packetstream` for `linux/arm64` and `linux/amd64` (specs/024-opi-packetstream). It holds the
client and what the base ships: no `psbootstrap`, no installer, no shell, and it runs as uid 65532.

## Run

```bash
docker run -d --name packetstream --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m \
  --tmpfs /var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532,gid=65532,mode=0700 \
  -e CID=<your CID> docker.io/sudtanj/packetstream:<version>
```

The client takes the CID from the environment, so `docker inspect` on the host shows it. This command does not
filter DNS or keep the container off your local network.

PacketStream's terms say you may not copy or modify its software. This repository publishes the client anyway,
and PacketStream may suspend the account or ask Docker Hub to take the image down.

## Versions

No version or binary hash is committed. Before each build `upstream.sh` reads
`client-dl.packetstream.io`, checks the catalog's ed25519 signature against the key in `catalog-key`, and writes
the version, `sequence`, `trust_generation`, the size and SHA-256 of both binaries and the base digest to
`versions.env` and `tags`, both ignored by git. `fetch.sh` downloads the two binaries and checks size and hash.

The resolve fails on a bad signature, a redirect, a changed `trust_generation`, a lower `sequence` or an older
client than `current` has. A key rotation therefore stops builds until the new key is committed to
`catalog-key`. To hold releases back, commit a file `hold` with the highest `sequence` to build, or deploy an older
image by its digest.

`packetstream-versions.yml` runs the resolve once a day and starts a build when the result differs from `current`.
A run that starts a build also ends red if the last completed PacketStream build failed.

## Checks

`test.sh` runs the resolve and fetch cases with real `openssl`, `jq` and `sha256sum` before each build.
`smoke.sh` checks both platforms' configuration, file list, binary hash and sizes, then runs each for 30 s with no
network; arm64 runs under QEMU. The publish job resolves again and compares the binary and configuration of both
images without starting them. A green build does not show that the client logs in or earns.
