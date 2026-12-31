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

## Change the version

The daily `tailscale-versions` workflow proposes these changes in a pull request. It never edits `features.txt`:
when a release adds or renames a feature, that pull request is red, so open one from another branch with the bump
and the new line.

Set `TAILSCALE_VERSION` in `versions.env` and the same line in `tags`, then update `go.mod` and `go.sum` with
`go get tailscale.com/cmd/tailscaled@v<version> tailscale.com/cmd/featuretags@v<version>`, not `go mod tidy`. `GO_VERSION`, `GOLANG_SHA256` and `DISTROLESS_SHA256` pin the builder and the base.

`smoke.sh` runs in CI against a throwaway headscale with a second node. The build fails over 17,000,000 bytes
for the binary, 22,000,000 for the unpacked image and 9,000,000 compressed; the logged-out daemon may use
30 MiB.
The amd64 binary is compiled without inlining to meet the first limit.
