#!/usr/bin/bash
# Smoke test of the built packetstream image, run by the image workflow before anything is published:
#   smoke.sh <image>
# <image>-arm64 must be on the daemon too. Both run with no network: the closed client never gets one in CI.
# Needs sudo, for /proc of the running client. Sourcing defines size_ok and max_compressed only
# (tests/packetstream-image.sh).
# The measured size plus 5% (amd64, the larger one: 9821479 bytes here, 19981824 for max-unpacked).
max_compressed=10312552

# size_ok BYTES LIMIT: BYTES is a number no larger than LIMIT.
size_ok() { [[ $1 =~ ^[0-9]+$ ]] && (($1 <= $2)); }

fail() {
	echo "smoke: $*" >&2
	exit 1
}

main() {
	local img=${1:?usage: smoke.sh <image>} dir=${BASH_SOURCE[0]%/*}
	local key value label="" max_unpacked ref arch format want got compressed unpacked listing found sum pid exe logs token
	local -A env=()
	while IFS== read -r key value; do
		env[$key]=$value
		label+="${label:+ }$key=$value"
	done <"$dir/versions.env"
	max_unpacked=$(<"$dir/max-unpacked")
	tmp=$(mktemp -d)
	cid=""
	trap '[[ -z $cid ]] || docker rm -f "$cid" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

	# publish compares this string too, with more fields, before it pushes
	format=$'{{.Config.User}}|{{json .Config.Entrypoint}}|{{json .Config.Cmd}}|{{index .Config.Labels "org.opencontainers.image.version"}}|{{index .Config.Labels "io.github.sudtanj.upstream"}}\n{{range .Config.Env}}{{println .}}{{end}}'
	want="65532:65532|[\"/usr/local/bin/psclient\"]|null|${env[PS_VERSION]}|$label"
	want+=$'\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\nSSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt'
	want+=$'\nPS_IS_DOCKER=true\nHOME=/var/lib/packetstream\nGOMEMLIMIT=64MiB'

	for ref in "$img" "$img-arm64"; do
		arch=amd64
		[[ $ref != *-arm64 ]] || arch=arm64
		got=$(docker image inspect --format "$format" "$ref")
		[[ $got == "$want" ]] || fail "$ref has the wrong user, entrypoint, command, labels or environment: $got"
		sum=${env[PS_SHA256_${arch^^}]}

		cid=$(docker create "$ref")
		docker export "$cid" >"$tmp/fs.tar"
		docker rm "$cid" >/dev/null
		cid=""
		unpacked=$(wc -c <"$tmp/fs.tar")
		compressed=$(docker save "$ref" | gzip | wc -c)
		echo "size: $ref compressed $compressed bytes, unpacked $unpacked bytes"
		size_ok "$compressed" "$max_compressed" || fail "$ref is over $max_compressed bytes compressed"
		size_ok "$unpacked" "$max_unpacked" || fail "$ref is over $max_unpacked bytes unpacked"

		listing=$(tar -tvf "$tmp/fs.tar")
		# directory entries end in /, so /var/lib/dpkg/ does not count
		found=$(grep -E '[ /](sh|bash|dash|ash|zsh|busybox|apt|apt-get|dpkg|apk|rpm|yum|dnf|microdnf)( -> .*)?$' <<<"$listing" || true)
		[[ -z $found ]] || fail "$ref holds a shell or package manager: $found"
		found=$(grep -E '^[^d](..|.....)[sS]' <<<"$listing" || true)
		[[ -z $found ]] || fail "$ref holds a setuid or setgid file: $found"
		got=$(tar -xOf "$tmp/fs.tar" usr/local/bin/psclient | sha256sum)
		[[ ${got%% *} == "$sum" ]] || fail "$ref: psclient does not hash to its label"

		# the run of gate G1, with a made-up CID
		cid=$(timeout 60 docker run -d --platform "linux/$arch" --network none --read-only \
			--tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m \
			--tmpfs /var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532,gid=65532,mode=0700 \
			--cap-drop ALL --security-opt no-new-privileges --memory 128m --memory-swap 128m --pids-limit 64 \
			-e CID=1TestCid "$ref")
		sleep 30
		logs=$(docker logs "$cid" 2>&1)
		# the client's output must not run as workflow commands
		printf -v token '%08x%08x%08x' "$SRANDOM" "$SRANDOM" "$SRANDOM"
		printf '::stop-commands::%s\n%s\n::%s::\n' "$token" "$logs" "$token"
		[[ $(docker inspect --format '{{.State.Running}}' "$cid") == true ]] || fail "$ref: the client stopped"
		[[ ${logs,,} != @(*permission\ denied*|*read-only\ file\ system*|*exec\ format\ error*) ]] ||
			fail "$ref: the client hit an exec, permission or read-only error"
		pid=$(docker inspect --format '{{.State.Pid}}' "$cid")
		exe=/proc/$pid/exe
		# under QEMU exe is the emulator, so the client is read through the container's root
		[[ $arch == amd64 ]] || exe=/proc/$pid/root/usr/local/bin/psclient
		got=$(sudo sha256sum "$exe")
		[[ ${got%% *} == "$sum" ]] || fail "$ref: the running client does not hash to its label"
		docker rm -f "$cid" >/dev/null
		cid=""
	done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -euo pipefail
	main "$@"
fi
