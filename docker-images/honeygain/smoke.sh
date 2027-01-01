#!/usr/bin/bash
# Smoke test of the built honeygain image, run by the image workflow before anything is published:
#   smoke.sh <image>
# <image>-arm64 must be on the daemon too; it is inspected and measured, and its client already ran in the
# Dockerfile. Sourcing defines size_ok and max_compressed only (tests/honeygain-image.sh).
# The measured size plus 5% (amd64, the larger one: 9536518 bytes here, 25193472 for max-unpacked).
max_compressed=10013344

# size_ok BYTES LIMIT: BYTES is a number no larger than LIMIT.
size_ok() { [[ $1 =~ ^[0-9]+$ ]] && (($1 <= $2)); }

fail() {
	echo "smoke: $*" >&2
	exit 1
}

main() {
	local img=${1:?usage: smoke.sh <image>} dir=${BASH_SOURCE[0]%/*}
	local key value ver="" max_unpacked ref user label compressed unpacked listing found
	while IFS== read -r key value; do [[ $key != HONEYGAIN_VERSION ]] || ver=$value; done <"$dir/versions.env"
	max_unpacked=$(<"$dir/max-unpacked")
	tmp=$(mktemp -d)
	cid=""
	trap '[[ -z $cid ]] || docker rm "$cid" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

	for ref in "$img" "$img-arm64"; do
		user=$(docker image inspect --format '{{.Config.User}}' "$ref")
		[[ $user == 65532:65532 ]] || fail "$ref runs as '$user', not 65532"
		label=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$ref")
		[[ $label == "$ver" ]] || fail "$ref is labelled version '$label', not $ver"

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
	done

	timeout 60 docker run --rm --network none --cap-drop ALL --read-only --security-opt no-new-privileges \
		"$img" -tou-get >/dev/null 2>&1 || fail "the client did not start"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -euo pipefail
	main "$@"
fi
