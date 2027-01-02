#!/usr/bin/bash
# Resolves the inputs of the Tailscale image at build time (specs/023-opi-honeygain, step S2a) and writes
# versions.env, tags, go.mod and go.sum beside the Dockerfile; all four are ignored by git. The version is the
# latest stable release with an even minor, never below the one of current. Exit 0 written, 1 otherwise, and then
# none of the four is left. Sourced: defines functions only.
# shellcheck source=scripts/ci/upstream-lib.sh
source "${BASH_SOURCE[0]%/*}/../../scripts/ci/upstream-lib.sh"

# one line "<draft 0/1> <prerelease 0/1> <tag>" of the latest Tailscale release
io_ts_release() {
	io_gh api repos/tailscale/tailscale/releases/latest \
		--jq '"\(if .draft then 1 else 0 end) \(if .prerelease then 1 else 0 end) \(.tag_name)"'
}
io_ts_gomod() { io_fetch 30 1048576 "https://proxy.golang.org/tailscale.com/@v/$1.mod"; }
io_go_versions() (
	set -o pipefail
	io_fetch 30 8388608 'https://go.dev/dl/?mode=json' | jq -r '.[] | select(.stable) | .version | ltrimstr("go")'
)
# io_go_get GOVER GOHEX vX.Y.Z DIR: resolves the two packages into DIR/go.mod and DIR/go.sum. No upstream code runs.
# The container sees a scratch folder with those two files only, and a symlink left there is not followed.
io_go_get() (
	dir=$(mktemp -d) || exit 1
	trap 'rm -rf "$dir"' EXIT
	cp "$4/go.mod" "$4/go.sum" "$dir/" || exit 1
	timeout 600 docker run --rm --cap-drop ALL --security-opt no-new-privileges --user "$UID:${GROUPS[0]}" \
		-v "$dir:/src" -w /src -e HOME=/tmp -e CGO_ENABLED=0 -e GOTOOLCHAIN=local \
		-e GOPROXY=https://proxy.golang.org -e GOSUMDB=sum.golang.org \
		"golang:$1-alpine@sha256:$2" go get -tool "tailscale.com/cmd/tailscaled@$3" "tailscale.com/cmd/featuretags@$3" || exit 1
	for f in go.mod go.sum; do
		[[ -f $dir/$f && ! -L $dir/$f ]] || { up_err "go get did not leave a regular file:" "$f"; exit 1; }
	done
	cp "$dir/go.mod" "$dir/go.sum" "$4/"
)

# upstream_write FOLDER: FOLDER is an absolute path.
upstream_write() {
	local folder=$1 floor ver="" rel new minor upmod line goline="" gomin vers gover="" godig distless mod

	current_floor tailscale || return 1
	floor=$REPLY
	rel=$(io_ts_release) && [[ -n $rel ]] || { up_err "could not read the latest release"; return 1; }
	# only this exact shape lets the tag into a shell word or go get
	if [[ $rel =~ ^0\ 0\ v(1\.[0-9]{1,3}\.[0-9]{1,3})$ ]]; then
		new=${BASH_REMATCH[1]}
		minor=${new#1.}
		minor=${minor%.*}
		REPLY=0
		[[ -z $floor ]] || ver_cmp "$new" "$floor"
		[[ $minor != *[02468] ]] || ((REPLY < 0)) || ver=$new
	fi
	if [[ -z $ver ]]; then
		[[ -n $floor ]] || { up_err "no current image, and the latest release is not a stable one:" "$rel"; return 1; }
		up_note "keeping $floor, the latest release is unstable or older:" "$rel"
		ver=$floor
	fi

	upmod=$(io_ts_gomod "v$ver") || { up_err "could not read the go.mod of v$ver"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^go[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]] && goline=${BASH_REMATCH[1]}
	done <<<"$upmod"
	[[ -n $goline ]] || { up_err "the go.mod of v$ver has no readable go line"; return 1; }
	gomin=$goline
	[[ $gomin == *.*.* ]] || gomin+=.0

	vers=$(io_go_versions) || { up_err "could not list the Go versions"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
		ver_cmp "$line" "$gomin"
		((REPLY >= 0)) || continue
		if [[ -n $gover ]]; then
			ver_cmp "$line" "$gover"
			((REPLY > 0)) || continue
		fi
		gover=$line
	done <<<"$vers"
	[[ -n $gover ]] || { up_err "no stable Go at or above $goline"; return 1; }

	index_digest "golang:$gover-alpine" || return 1
	godig=${REPLY#sha256:}
	index_digest gcr.io/distroless/static-debian13 || return 1
	distless=${REPLY#sha256:}

	# go get starts from a go.mod with no requirement; upstream's go line keeps the result stable from day to day.
	# go.sum is made here so that go get only rewrites files.
	printf 'module github.com/sudtanj/infrastructure/docker-images/tailscale\n\ngo %s\n' "$goline" >"$folder/go.mod" &&
		: >"$folder/go.sum" || { up_err "cannot write to" "$folder"; return 1; }
	io_go_get "$gover" "$godig" "v$ver" "$folder" || { up_err "go get of v$ver failed"; return 1; }
	[[ -s $folder/go.mod && -s $folder/go.sum ]] || { up_err "go get left an empty go.mod or go.sum"; return 1; }
	IFS= read -r -d '' mod <"$folder/go.mod"
	while IFS= read -r line; do
		[[ ! $line =~ ^[[:space:]]*(replace|exclude)([[:space:]]|\(|$) ]] ||
			{ up_err "the new go.mod has a replace or exclude directive:" "$line"; return 1; }
	done <<<"$mod"

	printf 'TAILSCALE_VERSION=%s\nGO_VERSION=%s\nGOLANG_SHA256=%s\nDISTROLESS_SHA256=%s\n' \
		"$ver" "$gover" "$godig" "$distless" >"$folder/versions.env" &&
		printf '%s\ncurrent\n' "$ver" >"$folder/tags" || { up_err "cannot write to" "$folder"; return 1; }
}

upstream_main() {
	local folder=${IMAGES_DIR:-docker-images}/tailscale
	[[ $folder == /* ]] || folder=$PWD/$folder
	local -a files=("$folder/versions.env" "$folder/tags" "$folder/go.mod" "$folder/go.sum")
	rm -f "${files[@]}"
	upstream_write "$folder" && return 0
	rm -f "${files[@]}"
	return 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	upstream_main
	exit
fi
