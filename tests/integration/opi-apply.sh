#!/usr/bin/bash
# Runs the real scripts/opi/tailscale.sh apply with systemd, Docker and a packaged tailscaled against a
# throwaway headscale (specs/022-opi-tailscale FR-027, AC-031). Only for a disposable ubuntu-24.04 runner:
#   sudo bash tests/integration/opi-apply.sh
# It takes over the runner's network and sshd settings. No real tailnet, device or credential takes part.
# Overrides, and nothing else: io_arch, control_url, image_re, confirm_secs and the io_api_* functions.
# The image inputs come from the real docker-images/tailscale/upstream.sh; only its release lookup is replaced,
# because this job holds no token (023 S2a). Before the apply it proves, on the throwaway registry, that the
# annotated index publish creates can be read and retagged the way the deploy relies on.
set -euo pipefail
cd "${0%/*}/../.."
repo_root=$PWD
[[ ${GITHUB_ACTIONS-} == true ]] || { echo "opi-apply: runs on a GitHub-hosted runner only" >&2; exit 1; }
((EUID == 0)) || { echo "opi-apply: needs root" >&2; exit 1; }

script=$repo_root/scripts/opi/tailscale.sh
sd=/var/lib/tailscale-docker
work=/run/opi-apply
hs_image=docker.io/headscale/headscale:0.29.9@sha256:283bc78297214ae91da36c90ac0ee71c81a98afc2d47e0f4bd1eecde049ae1c8
reg_image=docker.io/library/registry:2.8.3@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
login=http://127.0.0.1:8080
repo=localhost:5000/tailscale
route=198.51.100.0/24
client=192.0.2.10
mkdir -p "$work"

fail() {
	echo "opi-apply: $*" >&2
	{
		journalctl --no-pager -n 80 -u 'opi-tailscale-*' -u tailscaled
		docker ps -a
		docker logs --tail 40 tailscale
		docker logs --tail 40 hs
	} >&2 2>&1 || true
	exit 1
}
retry() {
	local i
	for ((i = 0; i < $1; i++)); do
		"${@:2}" && return 0
		sleep 1
	done
	return 1
}
headscale() { docker exec hs headscale "$@" </dev/null; }

# the generated files, as the image job writes them
(
	source docker-images/tailscale/upstream.sh
	# the /releases/latest redirect instead of the API: runner addresses share the 60/h anonymous API limit, and
	# "latest" never points at a draft or prerelease
	io_ts_release() {
		local url
		url=$(curl -fsS --proto =https --max-time 30 -o /dev/null -w '%{redirect_url}' \
			https://github.com/tailscale/tailscale/releases/latest) && [[ $url == */releases/tag/v* ]] || return 1
		printf '0 0 %s\n' "${url##*/}"
	}
	upstream_main
) || fail "upstream.sh did not resolve the image inputs"

versions=()
while IFS='=' read -r key value; do
	[[ -z $key ]] || versions+=(--build-arg "$key=$value")
	[[ $key != TAILSCALE_VERSION ]] || ver=$value
done <docker-images/tailscale/versions.env

export DEBIAN_FRONTEND=noninteractive
. /etc/os-release
curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg
curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/$VERSION_CODENAME.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list
apt-get update -qq
# the newest packaged daemon not newer than the image, so the takeover is never a downgrade. A release can reach
# the image build before the apt repository.
host_ver=""
for v in $(apt-cache madison tailscale | awk '{print $3}' | sort -V); do
	[[ $(printf '%s\n%s\n' "$v" "$ver" | sort -V | head -n1) != "$v" ]] || host_ver=$v
done
[[ -n $host_ver ]] || fail "no packaged tailscale at or below $ver"
apt-get install -y -qq "tailscale=$host_ver" nftables openssh-server >/dev/null
printf 'PasswordAuthentication yes\n' >/etc/ssh/sshd_config.d/00-opi-apply.conf
ssh-keygen -A >/dev/null
mkdir -p /run/sshd

docker run -d --name registry -p 127.0.0.1:5000:5000 "$reg_image" >/dev/null
push() { # tag -> the digest reference
	docker push -q "$repo:$1" >/dev/null
	docker image inspect -f '{{index .RepoDigests 0}}' "$repo:$1"
}
# --- the index publish creates (023 AC-005, AC-034): two platforms, the version annotation, current by digest ------
stub=localhost:5000/stub
children=()
for arch in amd64 arm64; do
	printf 'FROM scratch\nCOPY %s /arch\nLABEL io.github.sudtanj.upstream="A=1 B=2"\n' "$arch" >"$work/Dockerfile.stub"
	printf '%s\n' "$arch" >"$work/$arch"
	docker buildx build --load --provenance=false --platform "linux/$arch" -f "$work/Dockerfile.stub" -t "$stub:$arch" "$work" >/dev/null ||
		fail "stub build for $arch failed"
	docker push -q "$stub:$arch" >/dev/null || fail "stub push for $arch failed"
	# as publish does: the daemon pushes Docker media types, and an index of those cannot carry an annotation
	ref=$(docker image inspect -f '{{index .RepoDigests 0}}' "$stub:$arch")
	skopeo copy --quiet --format oci --digestfile "$work/oci.digest" --src-tls-verify=false --dest-tls-verify=false \
		"docker://$stub@${ref##*@}" "docker://$stub:$arch" || fail "the $arch manifest was not rewritten as OCI"
	ref=$(<"$work/oci.digest")
	children+=("$stub@$ref")
done
docker buildx imagetools create --annotation index:org.opencontainers.image.version=1.2.3 -t "$stub:sha" "${children[@]}" ||
	fail "the annotated index was not created"
# read_index TAG: sets digest and body from one GET, as the deploy workflow does
read_index() {
	curl -fsS --max-time 30 -D "$work/headers" -o "$work/body" \
		-H 'Accept: application/vnd.oci.image.index.v1+json' "http://127.0.0.1:5000/v2/stub/manifests/$1" ||
		fail "the index of $1 cannot be read as an OCI index"
	digest=""
	while IFS=': ' read -r key value; do
		[[ ${key,,} != docker-content-digest ]] || digest=${value%$'\r'}
	done <"$work/headers"
	[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || fail "no Docker-Content-Digest header for $1"
	body=$(<"$work/body")
}
read_index sha
jq -e '.mediaType == "application/vnd.oci.image.index.v1+json"' <<<"$body" >/dev/null || fail "not an OCI index"
jq -e '.annotations["org.opencontainers.image.version"] == "1.2.3"' <<<"$body" >/dev/null || fail "the annotation is missing"
jq -e '[.manifests[].platform.architecture] | sort == ["amd64", "arm64"]' <<<"$body" >/dev/null || fail "not both platforms"
first=$digest
docker buildx imagetools create -t "$stub:current" "$stub@$first" || fail "the retag by digest failed"
read_index current
[[ $digest == "$first" ]] || fail "current has digest $digest, the verified index was $first"
jq -e '.annotations["org.opencontainers.image.version"] == "1.2.3"' <<<"$body" >/dev/null || fail "the retag lost the annotation"
# the wrappers that read current, against the same index
(
	source scripts/ci/upstream-lib.sh
	index_digest "$stub:current" && [[ $REPLY == "$first" ]] || fail "io_index reads $REPLY, not $first"
	got=$(io_ref_annotation "$stub:current" org.opencontainers.image.version) && [[ $got == 1.2.3 ]] ||
		fail "io_ref_annotation reads '${got-}'"
	got=$(io_ref_label "$stub:current" io.github.sudtanj.upstream) && [[ $got == "A=1 B=2" ]] ||
		fail "io_ref_label reads '${got-}'"
) || exit 1

docker build -q "${versions[@]}" -t "$repo:$ver" docker-images/tailscale >/dev/null || fail "image build failed"
digest=$(push "$ver")
img=$repo:$ver@${digest##*@}
# a container that reports the right version and then dies
docker build -q -t "$repo:broken" - >/dev/null <<EOF || fail "broken image build failed"
FROM $reg_image
ENTRYPOINT ["/bin/sh", "-c", "case \"\$*\" in --version) echo $ver ;; *) exit 1 ;; esac", "broken"]
CMD []
EOF
digest=$(push broken)
broken=$repo:$ver@${digest##*@}

cat >"$work/headscale.yaml" <<YAML
server_url: $login
listen_addr: 127.0.0.1:8080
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
    enabled: false
  urls: []
  paths: [/etc/headscale/derp.yaml]
  auto_update_enabled: false
disable_check_updates: true
dns:
  magic_dns: false
  override_local_dns: false
  base_domain: apply.test
unix_socket: /var/run/headscale/headscale.sock
YAML
# headscale refuses an empty relay map; this region answers nothing and no traffic needs it
cat >"$work/derp.yaml" <<'YAML'
regions:
  900:
    regionid: 900
    regioncode: none
    regionname: none
    nodes:
      - name: 900a
        regionid: 900
        hostname: relay.invalid
YAML
docker run -d --name hs --network host --tmpfs /var/lib/headscale --tmpfs /var/run/headscale \
	-v "$work/headscale.yaml:/etc/headscale/config.yaml:ro" -v "$work/derp.yaml:/etc/headscale/derp.yaml:ro" \
	"$hs_image" serve >/dev/null
retry 30 headscale users create ci >/dev/null 2>&1 || fail "headscale is not ready"
user_id=$(headscale users list -o json | jq -er '.[0].id')
printf '%s\n' "$user_id" >"$work/user"

# The generated run.sh is made with declare -f, so these definitions travel into the units.
cat >"$work/overrides.sh" <<EOF
control_url=$login
image_re='^localhost:5000/tailscale:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}\$'
confirm_secs=120
EOF
cat >>"$work/overrides.sh" <<'EOF'
io_arch() { echo aarch64; }
hsx() { docker exec hs headscale "$@" </dev/null; }
io_api_authkey() { hsx preauthkeys create --user "$(</run/opi-apply/user)" --expiration 1h --tags "$1" -o json | jq -er .key; }
io_api_tags_set() { hsx nodes tag --identifier "$1" --tags "$2" >/dev/null; }
io_api_routes_get() { hsx nodes list-routes --identifier "$1" -o json | jq -r '.[0].approved_routes // [] | join(",")'; }
io_api_routes_set() { hsx nodes approve-routes --identifier "$1" --routes "$2" >/dev/null; }
io_api_ip_set() { return 1; }
io_api_ip_holder() { :; }
io_api_delete() { hsx nodes delete --identifier "$1" --force >/dev/null; }
EOF

export OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET=tskey-client-kCIPLACEHOLDER-notasecret
export OPI_IN_OPI_TS_TAGS=tag:opi OPI_IN_OPI_TS_ROUTES=$route OPI_IN_OPI_TS_HOSTNAME=opi-apply-ci
export OPI_IN_IMAGE=$img OPI_IN_VERSION=$ver
export SUDO_USER=${SUDO_USER:-runner}

# opi MODE [ID]: one SSH session's worth of the script. Every printed line must be in the grammar.
opi() {
	local rc=0 l out
	out=$(bash -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$script" "$work/overrides.sh" "$@" "$client" 2>&1) || rc=$?
	printf '%s\n' "$out"
	while IFS= read -r l; do
		[[ -z $l || $l =~ ^opi-tailscale:\ (preflight|change|version|state|warn)\ [a-zA-Z0-9\ ._()-]+$ ]] ||
			[[ $1 == status && $l =~ ^opi-tailscale:\ node\ [A-Za-z0-9]{1,32}$ ]] ||
			fail "a line outside the output grammar from $1"
	done <<<"$out"
	return "$rc"
}
change_id() { local v; v=$(<"$sd/change/id"); printf '%s' "$v"; }
state() { local v; v=$(<"$sd/change/state"); printf '%s' "$v"; }
# wait_state WANT SECONDS
wait_state() {
	local i s=""
	for ((i = 0; i < $2; i += 2)); do
		s=$(state)
		[[ $s == "$1" ]] && return 0
		[[ $s != rollback-failed ]] || break
		sleep 2
	done
	fail "state is $s, wanted $1"
}
running() { [[ $(docker inspect -f '{{.State.Running}}' tailscale 2>/dev/null) == true ]]; }
backend() { docker exec tailscale tailscale status --json --peers=false | jq -r .BackendState; }
one_daemon() {
	local n=0 p
	for p in /proc/[0-9]*/comm; do
		{ [[ $(<"$p") == tailscaled ]] && ((n += 1)); } 2>/dev/null || true
	done
	((n == 1)) || fail "$n tailscaled processes"
}

# the packaged daemon, joined the way a host install is
systemctl enable --now tailscaled >/dev/null 2>&1
key=$(headscale preauthkeys create --user "$user_id" --expiration 1h --tags tag:opi -o json | jq -er .key)
tailscale up --login-server="$login" --auth-key="$key" --accept-dns=false --timeout=60s || fail "the host node did not join"
ip_before=$(tailscale ip -4)

echo "== takeover and confirm"
opi apply || fail "apply failed"
wait_state awaiting-confirm 280
systemd-analyze verify /etc/systemd/system/opi-tailscale-change.service /etc/systemd/system/opi-tailscale-rollback.service \
	/etc/systemd/system/opi-tailscale-rollback.timer /etc/systemd/system/opi-tailscale-boot.service ||
	fail "systemd-analyze verify failed"
systemctl is-active --quiet opi-tailscale-rollback.timer || fail "the rollback timer is not armed"
opi confirm "$(change_id)" || fail "confirm failed"
[[ $(state) == confirmed ]] || fail "not confirmed"
! systemctl is-active --quiet opi-tailscale-rollback.timer || fail "the timer is still armed"
running || fail "no container"
[[ $(backend) == Running ]] || fail "the container daemon is not Running"
# the script reads its own ID and tags out of the status text; the stub tests only know the fake's layout
self=$(docker exec tailscale tailscale status --json --peers=false | jq -er .Self.ID)
[[ $(bash -c 'source "$1"; node_id' _ "$script") == "$self" ]] || fail "node_id does not read this node's ID"
[[ $(bash -c 'source "$1"; node_tags' _ "$script") == tag:opi ]] || fail "node_tags does not read this node's tags"
[[ $(systemctl is-enabled tailscaled) == masked* ]] || fail "the host tailscaled is not masked"
[[ $(docker exec tailscale tailscale ip -4) == "$ip_before" ]] || fail "the node address changed"
[[ ! -e $sd/change/env ]] || fail "change/env is left after confirm"
one_daemon
spec_before=$(docker inspect -f '{{index .Config.Labels "tailscale-docker.spec"}}' tailscale)
out=$(opi apply) || fail "second apply failed"
[[ $out == *'change none'* ]] || fail "a converged host was not reported as such"

same_as_before() {
	running || fail "no container after rollback"
	[[ $(docker inspect -f '{{.Config.Image}}' tailscale) == "$img" ]] || fail "the previous image does not run"
	[[ $(docker inspect -f '{{index .Config.Labels "tailscale-docker.spec"}}' tailscale) == "$spec_before" ]] ||
		fail "the previous settings do not run"
	retry 30 eval '[[ $(backend) == Running ]]' || fail "the previous daemon is not Running"
	[[ $(docker exec tailscale tailscale ip -4) == "$ip_before" ]] || fail "the node address changed"
	[[ ! -e $sd/change/env ]] || fail "change/env is left after rollback"
	one_daemon
}

echo "== missed confirmation"
OPI_IN_OPI_TS_PORT=41700 opi apply || fail "apply failed"
wait_state awaiting-confirm 280
wait_state rolled-back 200
same_as_before

echo "== failing new container"
OPI_IN_IMAGE=$broken opi apply || fail "apply failed"
wait_state rolled-back 280
same_as_before
rc=0
opi status || rc=$?
((rc == 11)) || fail "status after a rollback exits $rc, expected 11"
echo "opi-apply: ok"
