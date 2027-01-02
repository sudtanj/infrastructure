#!/usr/bin/bash
# Resolves the inputs of the PacketStream image at build time (specs/024-opi-packetstream, step P1) from the
# signed catalog and writes versions.env and tags beside the Dockerfile; both are ignored by git. Exit 0 written,
# 3 when the sequence is above the one in the file hold, 1 otherwise; 1 and 3 leave neither file.
# fetch.sh sources it for ps_get.
# shellcheck source=scripts/ci/upstream-lib.sh
source "${BASH_SOURCE[0]%/*}/../../scripts/ci/upstream-lib.sh"

ps_num='^(0|[1-9][0-9]{0,8})$'
ps_ver='^v?(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){2}$'
ps_sha='^[0-9a-f]{64}$'
# the largest client accepted; curl takes --max-filesize 0 for no limit, so 0 is refused too
ps_max_size=67108864

# ps_get FILE MAXSIZE PATH: one download from PacketStream. Anything but 200 fails, a redirect too.
ps_get() {
	local code
	code=$(curl --silent --show-error --proto '=https' --max-redirs 0 --connect-timeout 30 --max-time 300 \
		--max-filesize "$2" -o "$1" -w '%{http_code}' "https://client-dl.packetstream.io/$3") && [[ $code == 200 ]] ||
		{ up_err "could not download" "$3"; return 1; }
}

# ps_val FILE JQ_PATH TYPE REGEX: sets REPLY to the value, which must have that JSON type and match REGEX.
ps_val() {
	REPLY=$(jq -er "$2 | select(type == \"$3\") | tostring" <"$1") && [[ $REPLY =~ $4 ]] ||
		{ up_err "missing or malformed value:" "$2"; return 1; }
}

# ps_verify KEYFILE DIR: one signature of DIR/catalog.signatures.json covers the bytes of DIR/catalog.json. The key
# is the committed one only, never one the server names.
ps_verify() {
	local key sig sigs dir=$2
	key=$(<"$1") && [[ $key =~ ^[A-Za-z0-9+/]{43}=$ ]] || { up_err "no usable catalog key in" "$1"; return 1; }
	# the DER header of an ed25519 public key, then its 32 raw bytes
	{ printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00' && base64 -d <<<"$key"; } >"$dir/key.der" || return 1
	sigs=$(jq -r '.signatures[].signature' <"$dir/catalog.signatures.json") || { up_err "unreadable signature file"; return 1; }
	while IFS= read -r sig; do
		[[ $sig =~ ^[A-Za-z0-9+/]{86}==$ ]] && base64 -d <<<"$sig" >"$dir/sig" || continue
		openssl pkeyutl -verify -pubin -keyform DER -inkey "$dir/key.der" -rawin -in "$dir/catalog.json" \
			-sigfile "$dir/sig" >/dev/null 2>&1 && return 0
	done <<<"$sigs"
	up_err "the catalog signature does not verify"
	return 1
}

# ps_against_current VERSION SEQUENCE TRUST: refuses a release that is behind the published one.
ps_against_current() {
	local label rc cver cseq ctrust
	label=$(io_current_label packetstream)
	rc=$?
	((rc != 4)) || return 0
	((rc == 0)) || { up_err "could not read current"; return 1; }
	[[ " $label " =~ \ PS_VERSION=([0-9.]+)\  ]] && cver=${BASH_REMATCH[1]} && [[ $cver =~ $ps_ver ]] &&
		[[ " $label " =~ \ PS_SEQUENCE=(0|[1-9][0-9]{0,8})\  ]] && cseq=${BASH_REMATCH[1]} &&
		[[ " $label " =~ \ PS_TRUST_GENERATION=(0|[1-9][0-9]{0,8})\  ]] && ctrust=${BASH_REMATCH[1]} ||
		{ up_err "current has no readable upstream label:" "$label"; return 1; }
	[[ $3 == "$ctrust" ]] || { up_err "trust_generation differs from current:" "$3"; return 1; }
	(($2 >= cseq)) || { up_err "sequence is lower than current:" "$2"; return 1; }
	ver_cmp "$1" "$cver"
	((REPLY >= 0)) || { up_err "the client is older than current, a withdrawn release:" "$1"; return 1; }
}

# upstream_write FOLDER TMP
upstream_write() {
	local folder=$1 tmp=$2 cat=$2/catalog.json f seq trust ver static arch sha hold
	local -a out=()

	ps_get "$cat" 1048576 dist/linux-v1/catalog.json &&
		ps_get "$tmp/catalog.signatures.json" 65536 dist/linux-v1/catalog.signatures.json &&
		ps_get "$tmp/version.json" 65536 dist/version.json || return 1
	ps_verify "$folder/catalog-key" "$tmp" || return 1

	ps_val "$cat" .schema number '^1$' || return 1
	ps_val "$cat" .sequence number "$ps_num" || return 1
	seq=$REPLY
	ps_val "$cat" .trust_generation number "$ps_num" || return 1
	trust=$REPLY
	ps_val "$cat" .releases.current.client.version string "$ps_ver" || return 1
	ver=${REPLY#v}
	ps_val "$tmp/version.json" .version string "$ps_ver" || return 1
	[[ ${REPLY#v} == "$ver" ]] || { up_err "version.json and the catalog name different clients:" "$REPLY"; return 1; }

	for arch in amd64 arm64; do
		f=.releases.current.client.artifacts.linux_$arch
		ps_val "$cat" "$f.sha256" string "$ps_sha" || return 1
		sha=$REPLY
		ps_val "$cat" "$f.path" string "^dist/linux-v1/blobs/sha256/$sha\$" || return 1
		ps_val "$cat" "$f.size" number "$ps_num" || return 1
		((REPLY > 0 && REPLY <= ps_max_size)) || { up_err "size out of bounds:" "$arch"; return 1; }
		out+=("PS_SHA256_${arch^^}=$sha" "PS_SIZE_${arch^^}=$REPLY")
	done
	ps_against_current "$ver" "$seq" "$trust" || return 1

	if [[ -e $folder/hold ]]; then
		hold=$(<"$folder/hold") && [[ $hold =~ $ps_num ]] || { up_err "hold must be one number"; return 1; }
		((seq <= hold)) || { up_note "sequence $seq is above hold $hold, nothing to build"; return 3; }
	fi

	index_digest gcr.io/distroless/static-debian13:nonroot || return 1
	static=${REPLY#sha256:}

	printf '%s\n' "PS_VERSION=$ver" "PS_SEQUENCE=$seq" "PS_TRUST_GENERATION=$trust" "${out[@]}" \
		"STATIC_SHA256=$static" >"$folder/versions.env" &&
		printf '%s\ncurrent\n' "$ver" >"$folder/tags" || { up_err "cannot write to" "$folder"; return 1; }
}

upstream_main() {
	local folder=${IMAGES_DIR:-docker-images}/packetstream tmp rc
	local -a files=("$folder/versions.env" "$folder/tags")
	rm -f "${files[@]}"
	tmp=$(mktemp -d) || return 1
	upstream_write "$folder" "$tmp"
	rc=$?
	rm -rf "$tmp"
	((rc == 0)) || rm -f "${files[@]}"
	return "$rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	upstream_main
	exit
fi
