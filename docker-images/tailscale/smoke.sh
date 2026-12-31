#!/usr/bin/bash
# Smoke test of the built tailscale image, run by the image workflow before anything is published:
#   smoke.sh <image>
# <image>-arm64 must be on the daemon too; it is only measured. The containers join a throwaway headscale with
# its own relay on private Docker networks, so no real tailnet, public relay or credential takes part.
# Needs jq, openssl and passwordless sudo for nsenter. The second argument is used by the script itself.
set -euo pipefail
img=${1:?usage: smoke.sh <image>}
mode=${2:-full}
dir=${BASH_SOURCE[0]%/*}
hs_image=docker.io/headscale/headscale:0.29.9@sha256:283bc78297214ae91da36c90ac0ee71c81a98afc2d47e0f4bd1eecde049ae1c8
peer_image=docker.io/tailscale/tailscale:v1.106.6@sha256:b6f00ab1c0a8423591e587847c58ac21f64c043fc644a161a7f85791dbd94f45
login=https://headscale:8443

ver=""
while IFS== read -r key value; do [[ $key != TAILSCALE_VERSION ]] || ver=$value; done <"$dir/versions.env"

id=tssmoke-$$
node=$id-node peer=$id-peer hs=$id-hs idle=$id-idle target=$id-target
tmp=$(mktemp -d)
cleanup() {
	local c
	for c in "$node" "$peer" "$hs" "$idle" "$target"; do docker rm -fv "$c" >/dev/null 2>&1 || true; done
	docker network rm "$id" "$id-lan" >/dev/null 2>&1 || true
	rm -rf "$tmp"
}
trap cleanup EXIT
fail() {
	local c
	echo "smoke: $*" >&2
	for c in "$hs" "$node" "$peer" "$idle"; do
		echo "--- $c" >&2
		docker logs --tail 40 "$c" >&2 2>&1 || true
	done
	exit 1
}
# retry N CMD...: CMD until it succeeds, N attempts one second apart.
retry() {
	local i
	for ((i = 0; i < $1; i++)); do
		"${@:2}" && return 0
		sleep 1
	done
	return 1
}
ts() { timeout 30 docker exec "$node" tailscale "$@" </dev/null; }
on_peer() { timeout 30 docker exec "$peer" "$@" </dev/null; }
headscale() { timeout 30 docker exec "$hs" headscale "$@" </dev/null; }
in_netns() { sudo nsenter -t "$(docker inspect -f '{{.State.Pid}}' "$1")" -n "${@:2}"; }
listens_on() { [[ $(in_netns "$1" ss -Huln) == *":$2 "* ]]; }

caps=(--cap-drop ALL --cap-add NET_ADMIN)
[[ $mode == without-net-raw ]] || caps+=(--cap-add NET_RAW)
# the flags the Pi runs the container with; /var/lib/tailscale is its state volume
run_flags=(--read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m --tmpfs /var/run:rw,noexec,nosuid,nodev,size=1m
	-v /var/lib/tailscale "${caps[@]}" --security-opt no-new-privileges --device /dev/net/tun
	--memory 128m --memory-swap 128m -e GOMEMLIMIT=96MiB --pids-limit 64 --log-opt max-size=1m --log-opt max-file=1)

if [[ $mode == full ]]; then
	out=$(docker run --rm --network none --cap-drop ALL --read-only "$img" --version </dev/null) || fail "--version failed"
	[[ ${out%%$'\n'*} == "$ver" ]] || fail "--version reports ${out%%$'\n'*}, want $ver"
	for name in tailscale tailscaled; do
		out=$(docker run --rm --network none --cap-drop ALL --read-only --entrypoint "$name" "$img" --version </dev/null) ||
			fail "$name --version failed"
		[[ ${out%%$'\n'*} == "$ver" ]] || fail "$name reports ${out%%$'\n'*}, want $ver"
	done

	for ref in "$img-arm64" "$img"; do
		cid=$(docker create "$ref") || fail "docker create $ref failed"
		docker export "$cid" >"$tmp/image.tar" || fail "docker export $ref failed"
		docker rm "$cid" >/dev/null
		unpacked=$(wc -c <"$tmp/image.tar")
		packed=$(docker save "$ref" | gzip | wc -c)
		tar -tvf "$tmp/image.tar" >"$tmp/list"
		echo "size: $ref unpacked $unpacked bytes, compressed $packed bytes"
		grep 'usr/local/bin/' "$tmp/list"
		((unpacked <= 22000000)) || fail "$ref is over 22000000 bytes unpacked"
		((packed <= 9000000)) || fail "$ref is over 9000000 bytes compressed"
		! grep -E '[ /](sh|bash|dash|ash|zsh|busybox|apt|apt-get|apk|dpkg|rpm|yum|dnf)( -> .*)?$|\.so(\.[0-9]+)*( -> .*)?$' "$tmp/list" ||
			fail "$ref holds a shell, a package manager or a shared library"
		! grep -E '^-(..[sS]|.....[sS])' "$tmp/list" || fail "$ref holds a setuid or setgid file"
	done
fi

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=headscale \
	-addext subjectAltName=DNS:headscale -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null || fail "openssl failed"
# 192.0.2.1 answers nothing: names resolve on the second node only through the exit node or MagicDNS.
cat >"$tmp/headscale.yaml" <<YAML
server_url: $login
listen_addr: 0.0.0.0:8443
tls_cert_path: /etc/headscale/cert.pem
tls_key_path: /etc/headscale/key.pem
noise:
  private_key_path: /var/lib/headscale/noise.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
database:
  type: sqlite
  sqlite:
    path: /var/lib/headscale/db.sqlite
derp:
  server:
    enabled: true
    region_id: 999
    region_code: smoke
    region_name: smoke
    stun_listen_addr: 0.0.0.0:3478
    private_key_path: /var/lib/headscale/derp.key
    automatically_add_embedded_derp_region: true
  urls: []
  paths: []
  auto_update_enabled: false
disable_check_updates: true
dns:
  magic_dns: true
  base_domain: smoke.test
  override_local_dns: true
  nameservers:
    global: [192.0.2.1]
unix_socket: /var/run/headscale/headscale.sock
YAML
chmod 644 "$tmp"/*
ca=(-v "$tmp/cert.pem:/etc/headscale-ca.pem:ro" -e SSL_CERT_FILE=/etc/headscale-ca.pem)

for ref in "$hs_image" "$peer_image"; do
	timeout 300 docker pull -q "$ref" >/dev/null || fail "pull of $ref failed"
done
docker network create "$id" >/dev/null || fail "network create failed"
docker network create "$id-lan" >/dev/null || fail "network create failed"
docker run -d --name "$hs" --network "$id" --network-alias headscale \
	--tmpfs /var/lib/headscale --tmpfs /var/run/headscale -v "$tmp/headscale.yaml:/etc/headscale/config.yaml:ro" \
	-v "$tmp/cert.pem:/etc/headscale/cert.pem:ro" -v "$tmp/key.pem:/etc/headscale/key.pem:ro" \
	"$hs_image" serve >/dev/null || fail "headscale did not start"
hs_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$hs")
retry 30 headscale users create smoke >/dev/null 2>&1 || fail "headscale is not ready"
user=$(headscale users list -o json | jq -er '.[0].id') || fail "no headscale user"
key=$(headscale preauthkeys create --user "$user" --reusable --expiration 1h --tags tag:smoke -o json | jq -er .key) ||
	fail "no preauth key"
# /etc/hosts, so the control server stays resolvable after the second node takes the tailnet DNS
join=(--network "$id" --add-host "headscale:$hs_ip" "${ca[@]}")

# logged out: idle memory, then the login hint
docker run -d --name "$idle" "${join[@]}" "${run_flags[@]}" "$img" --port=41600 >/dev/null || fail "the image did not start"
if [[ $mode == full ]]; then
	sleep 60
	rss=""
	while read -r key_name value _; do [[ $key_name != VmRSS: ]] || rss=$value; done \
		<"/proc/$(docker inspect -f '{{.State.Pid}}' "$idle")/status"
	echo "memory: logged out after 60 s: VmRSS $rss KiB, cgroup $(docker stats --no-stream --format '{{.MemUsage}}' "$idle")"
	((rss <= 30720)) || fail "resident memory is over 30 MiB"
fi
retry 30 listens_on "$idle" 41600 || fail "tailscaled does not listen on --port"
timeout 20 docker exec "$idle" tailscale up --login-server="$login" </dev/null >"$tmp/up.log" 2>&1 || true
grep -q "$login/" "$tmp/up.log" || fail "tailscale up printed no login URL within 20 s: $(<"$tmp/up.log")"
docker rm -fv "$idle" >/dev/null

docker run -d --name "$target" --network "$id-lan" --network-alias target.smoke --entrypoint sleep "$peer_image" 900 >/dev/null ||
	fail "the target did not start"
lan=$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$id-lan")
target_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$target")

cat >"$tmp/tailscaled.json" <<JSON
{
  "Version": "alpha0",
  "Locked": false,
  "ServerURL": "$login",
  "AuthKey": "$key",
  "Hostname": "smoke-node",
  "acceptDNS": false,
  "acceptRoutes": false,
  "RunSSHServer": false,
  "AdvertiseRoutes": ["$lan"],
  "AdvertiseExitNode": true
}
JSON
chmod 644 "$tmp/tailscaled.json"
docker create --name "$node" "${join[@]}" "${run_flags[@]}" \
	--sysctl net.ipv4.ip_forward=1 --sysctl net.ipv6.conf.all.forwarding=1 \
	-v "$tmp/tailscaled.json:/etc/tailscale/tailscaled.json:ro" -e "TS_TAILSCALED_EXTRA_ARGS=--port 41700" \
	"$img" --config=/etc/tailscale/tailscaled.json --port=41600 >/dev/null || fail "docker create failed"
docker network connect "$id-lan" "$node" || fail "network connect failed"
docker start "$node" >/dev/null || fail "the image did not start"
docker cp "$node:/etc/resolv.conf" "$tmp/resolv.before" || fail "cannot read /etc/resolv.conf"

status_is_running() {
	ts status --json --peers=false 2>/dev/null |
		jq -e '.BackendState == "Running" and (.Self.ID | length > 0) and .Self.Tags == ["tag:smoke"] and .Self.Online == true' >/dev/null
}
retry 60 status_is_running || fail "the node is not Running, tagged and online: $(ts status --json --peers=false)"
retry 30 listens_on "$node" 41700 || fail "TS_TAILSCALED_EXTRA_ARGS did not override --port"
args=$(docker top "$node")
[[ $args == *--statedir=/var/lib/tailscale* && $args == *--socket=/var/run/tailscale/tailscaled.sock* ]] ||
	fail "tailscaled lacks --statedir or --socket: $args"

docker run -d --name "$peer" "${join[@]}" --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --device /dev/net/tun \
	--entrypoint tailscaled "$peer_image" --statedir=/var/lib/tailscale >/dev/null || fail "the second node did not start"
retry 30 on_peer test -S /var/run/tailscale/tailscaled.sock || fail "the second node has no socket"
on_peer tailscale up --login-server="$login" --authkey="$key" --hostname=smoke-peer --timeout=20s ||
	fail "the second node did not log in"

node_id=$(headscale nodes list -o json | jq -er '.[] | select(.given_name == "smoke-node") | .id') || fail "headscale lacks smoke-node"
headscale nodes approve-routes --identifier "$node_id" --routes "$lan,0.0.0.0/0,::/0" >/dev/null || fail "route approval failed"

node_ip=$(ts ip -4) || fail "tailscale ip -4 failed"
[[ $node_ip == 100.* ]] || fail "tailscale ip -4 printed $node_ip"
out=$(ts version) || fail "tailscale version failed"
[[ ${out%%$'\n'*} == "$ver" ]] || fail "tailscale version reports ${out%%$'\n'*}"
out=$(ts status) || fail "tailscale status failed"
[[ $out == *smoke-peer* ]] || fail "status lacks the second node: $out"
ts get >/dev/null || fail "tailscale get failed"
for row in hostname=smoke-node accept-dns=false accept-routes=false ssh=false advertise-exit-node=true; do
	out=$(ts get "${row%=*}") || fail "tailscale get ${row%=*} failed"
	[[ $out == "${row#*=}" ]] || fail "${row%=*} is $out, want ${row#*=}"
done
out=$(ts get advertise-routes) || fail "get advertise-routes failed"
[[ $out == "$lan" ]] || fail "get advertise-routes is $out, want $lan"
out=$(ts lock status) || fail "tailscale lock status failed"
[[ $out == *"NOT enabled"* ]] || fail "lock status says: $out"
ts netcheck --help >/dev/null 2>&1 || fail "netcheck --help failed"
ts set --accept-routes=false || fail "set --accept-routes=false failed"
! docker exec --user 65534 "$node" tailscale set --hostname=other </dev/null >/dev/null 2>&1 || fail "a non-root set was accepted"
[[ $(ts get hostname) == smoke-node ]] || fail "a non-root set changed the hostname"
in_netns "$node" ip link show tailscale0 >/dev/null || fail "no tailscale0"
rules=$(in_netns "$node" nft list ruleset) || fail "nft failed"
[[ $rules == *"chain ts-forward"* && $rules == *"chain ts-postrouting"* ]] || fail "the ts- nftables chains are missing"

reaches() { on_peer ping -c 1 -W 2 "$1" >/dev/null 2>&1; }
resolves() { [[ $(on_peer getent hosts "$1" 2>/dev/null) == "$2 "* ]]; }
retry 30 reaches "$node_ip" || fail "the second node cannot reach the image node"
retry 30 resolves smoke-node.smoke.test "$node_ip" || fail "the second node cannot resolve the image node's name"
! reaches "$target_ip" || fail "the test network is reachable without the image node"
! resolves target.smoke "$target_ip" || fail "the test name resolves without the exit node"
on_peer tailscale set --accept-routes || fail "set --accept-routes failed"
retry 30 reaches "$target_ip" || fail "the subnet route does not work"
exit_on() { on_peer tailscale set --accept-routes=false --exit-node="$node_ip" 2>/dev/null; }
on_peer tailscale set --accept-routes=false || fail "set --accept-routes=false failed on the second node"
! reaches "$target_ip" || fail "the subnet route stayed after accept-routes=false"
retry 30 exit_on || fail "the second node cannot select the exit node"
retry 30 reaches "$target_ip" || fail "the exit node does not forward"
retry 30 resolves target.smoke "$target_ip" || fail "the exit node does not serve DNS"

docker cp "$node:/etc/resolv.conf" "$tmp/resolv.after" || fail "cannot read /etc/resolv.conf"
cmp -s "$tmp/resolv.before" "$tmp/resolv.after" || fail "/etc/resolv.conf changed"
! grep -q 100.100.100.100 "$tmp/resolv.after" || fail "/etc/resolv.conf points at MagicDNS"

if [[ $mode == full ]]; then
	if "$BASH" "${BASH_SOURCE[0]}" "$img" without-net-raw >"$tmp/no-raw.log" 2>&1; then
		echo "NET_RAW: every check passed without it"
	else
		echo "NET_RAW: needed, the checks without it ended with:"
		grep '^smoke:' "$tmp/no-raw.log" || tail -n 20 "$tmp/no-raw.log"
	fi
fi
echo "smoke: ok"
