# tailscale

Tailscale built from source for an Orange Pi and published as `docker.io/sudtanj/tailscale` for
`linux/arm64` and `linux/amd64` (specs/022-opi-tailscale). One static binary answers as `tailscaled` and
`tailscale`, on distroless static with a small entrypoint. No shell, libc or package manager.

`features.txt` lists every upstream feature as `keep` or `omit`. The `omit` lines become
`featuretags --remove=`, so Tailscale SSH, Taildrop, Serve, Funnel, the web client, log upload, auto-update
and userspace networking are not compiled in. The build fails when upstream adds or renames a feature, until
the file says what to do with it. Without userspace networking `100.100.100.100` does not answer on the node
itself; other nodes are not affected.

## Run

```bash
docker run -d --name tailscale --network host \
  --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \
  --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --security-opt no-new-privileges \
  --device /dev/net/tun --memory 128m --memory-swap 128m -e GOMEMLIMIT=96MiB --pids-limit 64 \
  -v tailscale-state:/var/lib/tailscale -v /run/tailscale:/var/run/tailscale \
  -v "$PWD/tailscaled.json:/etc/tailscale/tailscaled.json:ro" \
  docker.io/sudtanj/tailscale:<version> --config=/etc/tailscale/tailscaled.json --port=41641
```

`TS_TAILSCALED_EXTRA_ARGS` adds `tailscaled` flags, split on spaces and added last, so they win. The image
writes nftables rules only; a host that filters with legacy iptables needs its own forward rules.

## Versions

Nothing is committed. `upstream.sh` writes `versions.env`, `tags`, `go.mod` and `go.sum` here before each build:
the latest stable release with an even minor (never below the one of `current`), the newest Go patch and the
digests of the builder and base images. `go.mod` and `go.sum` come from `go get -tool`, checked against the Go
checksum database. Run `bash docker-images/tailscale/upstream.sh` to get the same files on your machine (needs
`gh`, `docker`, `curl` and `jq`).

The daily `tailscale-versions` workflow starts a build when these inputs change. It never edits `features.txt`:
when a release adds or renames a feature the build fails, so add the line in a pull request.

`smoke.sh` runs in CI against a throwaway headscale with a second node. The build fails over 17,000,000 bytes
for the binary, 22,000,000 for the unpacked image and 9,000,000 compressed; the logged-out daemon may use
30 MiB.
The amd64 binary is compiled without inlining to meet the first limit.
