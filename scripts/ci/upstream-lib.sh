#!/usr/bin/bash
# Sourced by docker-images/<name>/upstream.sh and scripts/ci/image-update.sh (specs/023-opi-honeygain): the newest
# published image ("current") and the input images. Defines functions only, prints nothing when sourced.
dir=${BASH_SOURCE[0]%/*}
# shellcheck source=scripts/ci/feiyi-pins.sh
source "$dir/feiyi-pins.sh"
# shellcheck source=scripts/ci/feiyi-io.sh
source "$dir/feiyi-io.sh"

# line 1 the index digest of REF now, then one "os/arch" line per platform of that index
io_index() (
	set -o pipefail
	timeout 60 docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' |
		jq -r '.digest, (.manifests[]?.platform | "\(.os)/\(.architecture)")'
)

# the index annotation KEY of REF; jq's own "no output" status 4 must not read as "no current tag"
io_ref_annotation() (
	set -o pipefail
	timeout 60 docker buildx imagetools inspect --raw "$1" | jq -er --arg key "$2" '.annotations[$key]' || exit 1
)
# the label KEY of the amd64 image of the index REF, empty when it has none
io_ref_label() (
	set -o pipefail
	timeout 60 docker buildx imagetools inspect "$1" --format '{{json .Image}}' |
		jq -er --arg key "$2" '.["linux/amd64"] | .config.Labels[$key] // ""' || exit 1
)

# docker.io/sudtanj/NAME:current by digest. Exit 4 when there is no current tag, 1 when it cannot be read.
io_current_ref() {
	local digest
	digest=$(io_registry_digest current "sudtanj/$1") || return
	printf 'docker.io/sudtanj/%s@%s\n' "$1" "$digest"
}
io_current_version() {
	local ref
	ref=$(io_current_ref "$1") || return
	io_ref_annotation "$ref" org.opencontainers.image.version
}
io_current_label() {
	local ref
	ref=$(io_current_ref "$1") || return
	io_ref_label "$ref" io.github.sudtanj.upstream
}

# up_err and up_note print a workflow annotation; the optional second argument is outside text, shown through %q.
up_err() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::error::upstream: %s%s\n' "$1" "$q"
}
up_note() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::notice::upstream: %s%s\n' "$1" "$q"
}

# index_digest REF: sets REPLY to the index digest of REF. 1 when it cannot be read, 3 when it lacks linux/amd64 or
# linux/arm64.
index_digest() {
	local out
	out=$(io_index "$1") && [[ $out =~ ^(sha256:[0-9a-f]{64})($'\n'|$) ]] || { up_err "no index digest for" "$1"; return 1; }
	REPLY=${BASH_REMATCH[1]}
	[[ $out$'\n' == *$'\nlinux/amd64\n'* && $out$'\n' == *$'\nlinux/arm64\n'* ]] ||
		{ up_err "the index lacks amd64 or arm64:" "$1"; return 3; }
}

# current_floor NAME: sets REPLY to the version of current, empty when there is no current tag.
current_floor() {
	local floor rc
	floor=$(io_current_version "$1")
	rc=$?
	REPLY=""
	((rc != 4)) || return 0
	((rc == 0)) && [[ $floor =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] ||
		{ up_err "could not read the version of current of $1" "$floor"; return 1; }
	REPLY=$floor
}
