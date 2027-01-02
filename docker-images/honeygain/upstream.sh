#!/usr/bin/bash
# Resolves the inputs of the Honeygain image at build time (specs/023-opi-honeygain, step S2b) and writes
# versions.env and tags beside the Dockerfile; both are ignored by git. The version is the highest x.y.z tag of
# honeygain/honeygain, never below the one of current. Exit 0 written, 3 when that tag is older than current or
# lacks amd64 or arm64, 1 otherwise; 1 and 3 leave neither file. Sourced: defines functions only.
# shellcheck source=scripts/ci/upstream-lib.sh
source "${BASH_SOURCE[0]%/*}/../../scripts/ci/upstream-lib.sh"

# one line per tag of the upstream repository, all pages
io_hg_tags() (
	set -o pipefail
	timeout 120 skopeo list-tags docker://docker.io/honeygain/honeygain | jq -r '.Tags[]'
)

# upstream_write FOLDER
upstream_write() {
	local folder=$1 floor tags line ver="" hg cc static

	current_floor honeygain || return 1
	floor=$REPLY
	tags=$(io_hg_tags) || { up_err "could not list the upstream tags"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || continue
		if [[ -n $ver ]]; then
			ver_cmp "$line" "$ver"
			((REPLY > 0)) || continue
		fi
		ver=$line
	done <<<"$tags"
	[[ -n $ver ]] || { up_err "upstream has no x.y.z tag"; return 1; }
	if [[ -n $floor ]]; then
		ver_cmp "$ver" "$floor"
		((REPLY >= 0)) || { up_note "the highest upstream tag $ver is older than current $floor"; return 3; }
	fi

	# no older tag is tried when this one lacks a platform
	index_digest "honeygain/honeygain:$ver" || return
	hg=${REPLY#sha256:}
	index_digest gcr.io/distroless/cc-debian13 || return 1
	cc=${REPLY#sha256:}
	index_digest gcr.io/distroless/static-debian13:nonroot || return 1
	static=${REPLY#sha256:}

	printf 'HONEYGAIN_VERSION=%s\nHONEYGAIN_SHA256=%s\nCC_SHA256=%s\nSTATIC_SHA256=%s\n' \
		"$ver" "$hg" "$cc" "$static" >"$folder/versions.env" &&
		printf '%s\ncurrent\n' "$ver" >"$folder/tags" || { up_err "cannot write to" "$folder"; return 1; }
}

upstream_main() {
	local folder=${IMAGES_DIR:-docker-images}/honeygain rc
	local -a files=("$folder/versions.env" "$folder/tags")
	rm -f "${files[@]}"
	upstream_write "$folder"
	rc=$?
	((rc == 0)) || rm -f "${files[@]}"
	return "$rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	upstream_main
	exit
fi
