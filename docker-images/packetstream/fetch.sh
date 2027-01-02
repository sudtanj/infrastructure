#!/usr/bin/bash
# Downloads the client of both platforms that versions.env names into client-amd64 and client-arm64 beside the
# Dockerfile (specs/024-opi-packetstream, step P1), and runs neither. A wrong size or SHA-256 removes both.
# shellcheck source=docker-images/packetstream/upstream.sh
source "${BASH_SOURCE[0]%/*}/upstream.sh"

# fetch_write FOLDER
fetch_write() {
	local folder=$1 key value arch sha size file got
	local -A env=()
	while IFS== read -r key value; do env[$key]=$value; done <"$folder/versions.env"
	for arch in amd64 arm64; do
		sha=${env[PS_SHA256_${arch^^}]-} size=${env[PS_SIZE_${arch^^}]-} file=$folder/client-$arch
		[[ $sha =~ $ps_sha && $size =~ $ps_num ]] && ((size > 0 && size <= ps_max_size)) || { up_err "versions.env lacks a usable hash or size of" "$arch"; return 1; }
		ps_get "$file" "$size" "dist/linux-v1/blobs/sha256/$sha" || return 1
		got=$(wc -c <"$file") && ((got == size)) || { up_err "wrong size of the client:" "$arch"; return 1; }
		read -r got _ < <(sha256sum <"$file")
		[[ $got == "$sha" ]] || { up_err "wrong SHA-256 of the client:" "$arch"; return 1; }
	done
}

fetch_main() {
	local folder=${IMAGES_DIR:-docker-images}/packetstream
	local -a files=("$folder/client-amd64" "$folder/client-arm64")
	rm -f "${files[@]}"
	fetch_write "$folder" && return 0
	rm -f "${files[@]}"
	return 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	fetch_main
	exit
fi
