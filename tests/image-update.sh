#!/usr/bin/bash
# The daily update check and the Tailscale resolver (specs/023-opi-honeygain, step S2a; ACs 033, 035). The real
# scripts/ci/image-update.sh and docker-images/tailscale/upstream.sh run with every outside call replaced by a stub.
# Bash builtins only; no network, docker, gh, git or jq.
#
# INTERFACE the engineer must provide
#   scripts/ci/upstream-lib.sh   sources feiyi-pins.sh and feiyi-io.sh. Defines, prints nothing:
#     io_index REF              line 1 "sha256:<64 hex>" (the index digest of REF now), then one "os/arch" line per
#                               platform of the index. Non-zero when it cannot be read.
#     io_current_version NAME   the org.opencontainers.image.version index annotation of docker.io/sudtanj/NAME:current
#     io_current_label NAME     the io.github.sudtanj.upstream label of that image: versions.env on one line, its
#                               lines joined by one space
#                               Both exit 4 when there is no current tag, 1 when it cannot be read.
#   docker-images/tailscale/upstream.sh   mode 755. Sourced: defines upstream_main and prints nothing. Executed:
#     upstream_main. Writes versions.env, tags ("<x.y.z>\ncurrent\n"), go.mod and go.sum into
#     ${IMAGES_DIR:-docker-images}/tailscale. Exit 0 written, 1 otherwise, and then none of the four files is left.
#     Reads the floor with io_current_version tailscale. Its other outside calls are the ones of the old bump script:
#     io_ts_release, io_ts_gomod vX.Y.Z, io_go_versions, io_go_get GOVER GOHEX vX.Y.Z DIR (DIR may be the folder
#     itself: go.mod with a module line and go line is there before the call), and io_index for
#     golang:<go>-alpine and gcr.io/distroless/static-debian13. Bash builtins and rm only outside the io_* functions.
#   scripts/ci/image-update.sh    mode 755. image-update.sh NAME; sourced: defines update_main NAME and io_upstream.
#     io_upstream NAME          runs bash ${IMAGES_DIR:-docker-images}/NAME/upstream.sh and returns its status
#     Then compares versions.env (joined as above) with io_current_label NAME. Equal: a notice. Different, or no
#     current: dispatches docker-images.yml on main with image=NAME (io_gh_dispatch or gh; REPO and GH_TOKEN come
#     from the job). upstream exit 3: a notice, exit 0. Anything else that fails: exit 1 and no dispatch.
# Run: bash tests/image-update.sh
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

script=scripts/ci/image-update.sh
lib=scripts/ci/upstream-lib.sh
up=docker-images/tailscale/upstream.sh
fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL $cur: $*"
	fail=1
}

missing=0
for f in "$script" "$lib" "$up"; do
	[[ -f $f ]] || { echo "FAIL [missing] $f does not exist yet (023 S2a)"; missing=1; }
done
((missing)) && exit 1
[[ -x $script ]] || bad "$script must have mode 755"
[[ -x $up ]] || bad "$up must have mode 755"

root=$PWD
work=$root/tests/fixtures/image-update/work
folder=$work/tailscale
calls=$work/tailscale/calls
outf=$work/tailscale/out

hx() {
	local s
	printf -v s '%64s' ""
	printf '%s' "${s// /$1}"
}
GOH=$(hx a) GOH2=$(hx b) DLH=$(hx d) DLH2=$(hx 3)
both=$'linux/amd64\nlinux/arm64'

env_text() { printf 'TAILSCALE_VERSION=%s\nGO_VERSION=%s\nGOLANG_SHA256=%s\nDISTROLESS_SHA256=%s\n' "$@"; }
one_line() { local s; s=$(env_text "$@"); printf '%s' "${s//$'\n'/ }"; }

# W_*: the world the stubs answer from
reset() {
	W_release='0 0 v1.106.7'
	W_golist=$'1.26.9\n1.27.4\n1.27.5\n1.28rc1\n1.27.0'
	W_goline=1.27.4
	W_golang="sha256:$GOH"$'\n'"$both"
	W_distro="sha256:$DLH"$'\n'"$both"
	W_floor=1.106.7
	W_label=$(one_line 1.106.7 1.27.5 "$GOH" "$DLH")
	W_rc_release=0 W_rc_gomod=0 W_rc_golist=0 W_rc_golang=0 W_rc_distro=0 W_rc_goget=0 W_rc_floor=0 W_rc_label=0 W_rc_dispatch=0
	W_replace=""
}

# stubs: defined after the scripts are sourced, so they win over the real wrappers
stubs() {
	rec() { printf '%s\n' "$*" >>"$calls"; }
	io_ts_release() { rec release; ((W_rc_release == 0)) || return "$W_rc_release"; printf '%s\n' "$W_release"; }
	io_ts_gomod() {
		rec "gomod $1"
		((W_rc_gomod == 0)) || return "$W_rc_gomod"
		printf 'module tailscale.com\n\ngo %s\n' "$W_goline"
	}
	io_go_versions() { rec golist; ((W_rc_golist == 0)) || return "$W_rc_golist"; printf '%s\n' "$W_golist"; }
	io_go_get() {
		rec "goget $1 $2 $3"
		((W_rc_goget == 0)) || return "$W_rc_goget"
		local mod=""
		IFS= read -r -d '' mod <"$4/go.mod" || true
		[[ $mod == 'module github.com/sudtanj/infrastructure/docker-images/tailscale'$'\n'* && $mod == *$'\ngo '"$W_goline"$'\n'* ]] ||
			rec "bad-gomod-before-goget"
		printf 'module github.com/sudtanj/infrastructure/docker-images/tailscale\n\ngo %s\n\nrequire tailscale.com %s // indirect\n%s' \
			"$W_goline" "$3" "$W_replace" >"$4/go.mod"
		printf 'tailscale.com %s h1:sum=\n' "$3" >"$4/go.sum"
	}
	io_index() {
		rec "index $1"
		case $1 in
		*golang:*) ((W_rc_golang == 0)) || return "$W_rc_golang"; printf '%s\n' "$W_golang" ;;
		gcr.io/distroless/static-debian13*) ((W_rc_distro == 0)) || return "$W_rc_distro"; printf '%s\n' "$W_distro" ;;
		*) rec "unexpected-index"; return 1 ;;
		esac
	}
	io_current_version() {
		rec "floor $1"
		((W_rc_floor == 0)) || return "$W_rc_floor"
		printf '%s\n' "$W_floor"
	}
	io_current_label() {
		rec "label $1"
		((W_rc_label == 0)) || return "$W_rc_label"
		printf '%s\n' "$W_label"
	}
	gh() { rec "gh $*"; return "$W_rc_dispatch"; }
	io_gh() { gh "$@"; }
	git() { rec "git $*"; return 1; }
	io_git() { git "$@"; }
	curl() { rec "NETWORK curl"; return 99; }
	docker() { rec "NETWORK docker $*"; return 99; }
	jq() { rec "NETWORK jq"; return 99; }
	# dilu-runner has no coreutils: a removed file may stay empty
	rm() {
		local f
		# type -P, not command -v: that one finds this function and claims rm exists
		if type -P rm >/dev/null; then command rm "$@"; return; fi
		for f; do [[ $f != -* && -f $f ]] && : >"$f"; done
		return 0
	}
}

files=(versions.env tags go.mod go.sum)
clear_files() {
	local f
	for f in "${files[@]}" calls out; do
		[[ ! -f $folder/$f ]] || : >"$folder/$f"
	done
	: >"$calls"
}
slurp() { # file: REPLY is its text, empty when absent
	REPLY=""
	[[ ! -f $1 ]] || IFS= read -r -d '' REPLY <"$1" || true
}
no_files() {
	local f
	for f in "${files[@]}"; do
		slurp "$folder/$f"
		[[ -z $REPLY ]] || bad "$f is left behind: ${REPLY:0:80}"
	done
}
no_writes_elsewhere() {
	slurp "$calls"
	[[ $'\n'$REPLY != *$'\ngit '* ]] || bad "git was called: $REPLY"
	[[ $REPLY != *'gh pr'* && $REPLY != *'gh api'*'-X'* ]] || bad "a write besides the dispatch: $REPLY"
	[[ $REPLY != *NETWORK* ]] || bad "an unstubbed tool was used: $REPLY"
	[[ $REPLY != *bad-gomod* ]] || bad "go get ran without the module and upstream go line in go.mod"
}

# resolve: the real upstream_main as one process. rc, out.
resolve() {
	clear_files
	(
		cd "$root" || exit 99
		export IMAGES_DIR=$work
		# shellcheck source=/dev/null
		source "$up" || exit 98
		stubs
		upstream_main
	) >"$outf" 2>&1
	rc=$?
	slurp "$outf"
	out=$REPLY
}
# written VERSION GOVER GOHEX DLHEX: the four files, in the grammar image-inputs.sh reads
written() {
	((rc == 0)) || bad "exit $rc, want 0: $out"
	slurp "$folder/versions.env"
	[[ $REPLY == "$(env_text "$@")"$'\n' ]] || bad "versions.env is $(printf '%q' "$REPLY")"
	slurp "$folder/tags"
	[[ $REPLY == "$1"$'\ncurrent\n' ]] || bad "tags is $(printf '%q' "$REPLY")"
	slurp "$folder/go.mod"
	[[ $REPLY == *"require tailscale.com v$1"* ]] || bad "go.mod does not require tailscale.com v$1"
	slurp "$folder/go.sum"
	[[ $REPLY == *"tailscale.com v$1 h1:"* ]] || bad "go.sum has no checksum for v$1"
	slurp "$calls"
	[[ $REPLY == *"gomod v$1"$'\n'* && $REPLY == *"goget $2 $3 v$1"$'\n'* ]] || bad "gomod and go get must use v$1 and golang $2@$3: $REPLY"
}
refused() { # exit code must be non-zero, and nothing is left
	((rc == 1)) || { [[ ${1-} == any ]] && ((rc != 0 && rc < 98)); } || bad "exit $rc, want 1: $out"
	no_files
}

t "033 sourcing prints nothing and defines the functions"
got=$(source "$up" 2>&1) || bad "sourcing $up failed"
[[ -z $got ]] || bad "sourcing $up printed: $got"
(source "$up" >/dev/null 2>&1; declare -F upstream_main io_index io_current_version io_current_label >/dev/null) ||
	bad "upstream_main and the upstream-lib wrappers must exist after sourcing $up"

t "033 the resolver writes the four files for the latest stable release"
reset
resolve
written 1.106.7 1.27.5 "$GOH" "$DLH"
no_writes_elsewhere
t "033 the files pass the real image-inputs.sh"
got=$(IMAGES_DIR=$work bash scripts/ci/image-inputs.sh tailscale) || bad "image-inputs.sh refused the files"
for l in "arg TAILSCALE_VERSION=1.106.7" "arg GOLANG_SHA256=$GOH" "tag 1.106.7" "tag current"; do
	[[ $'\n'$got$'\n' == *$'\n'"$l"$'\n'* ]] || bad "image-inputs.sh lacks: $l"
done

t "035 both base images are read by their index digest"
slurp "$calls"
[[ $REPLY == *"index golang:1.27.5-alpine"* || $REPLY == *"index docker.io/library/golang:1.27.5-alpine"* ]] || bad "no index read of golang:1.27.5-alpine: $REPLY"
[[ $REPLY == *"index gcr.io/distroless/static-debian13"* ]] || bad "no index read of the distroless base"

# --- versions and the floor ------------------------------------------------------------------------------------
# release | floor ('' = no current) | want version, or 'fail'
while IFS='|' read -r rel floor want; do
	reset
	W_release=$rel
	if [[ -n $floor ]]; then W_floor=$floor; else W_rc_floor=4; fi
	t "035 release '$rel', floor '${floor:-none}' gives $want"
	resolve
	if [[ $want == fail ]]; then
		refused
	else
		written "$want" 1.27.5 "$GOH" "$DLH"
	fi
	no_writes_elsewhere
done <<'EOF2'
0 0 v1.108.0|1.106.7|1.108.0
0 0 v1.106.8|1.106.7|1.106.8
0 0 v1.106.7|1.106.7|1.106.7
0 0 v1.106.0|1.106.7|1.106.7
0 0 v1.98.9|1.106.7|1.106.7
0 0 v1.110.0|1.98.4|1.110.0
0 0 v1.107.2|1.106.7|1.106.7
0 1 v1.108.0|1.106.7|1.106.7
1 0 v1.108.0|1.106.7|1.106.7
0 0 v1.108.0.1|1.106.7|1.106.7
0 0 v1.108.1000|1.106.7|1.106.7
0 0 v1.108.0;id|1.106.7|1.106.7
0 0 v1.108.0$(id)|1.106.7|1.106.7
0 0 v2.0.0|1.106.7|1.106.7
0 0 v1.108.0|1.106.7|1.108.0
0 0 v1.108.0||1.108.0
0 0 v1.107.2||fail
0 1 v1.108.0||fail
0 0 v1.108.0;id||fail
0 0 v1.108.0|latest|fail
0 0 v1.108.0|1.106|fail
0 0 v1.108.0|1.106.7;id|fail
0 0 v1.108.0|1000.1.1|fail
EOF2

# the floor invariant, over every pair: success never goes below the floor, and an even stable release above it wins
versions=(1.98.4 1.100.0 1.106.6 1.106.7 1.108.0)
for ((i = 0; i < ${#versions[@]}; i++)); do
	for ((j = 0; j < ${#versions[@]}; j++)); do
		reset
		W_release="0 0 v${versions[i]}" W_floor=${versions[j]}
		t "035 invariant: release ${versions[i]} over floor ${versions[j]}"
		resolve
		((k = i > j ? i : j))
		written "${versions[k]}" 1.27.5 "$GOH" "$DLH"
	done
done

t "035 the newest Go at or above upstream's go line, never a release candidate"
reset
W_goline=1.27
resolve
written 1.106.7 1.27.5 "$GOH" "$DLH"

while IFS='|' read -r what var val; do
	reset
	printf -v "$var" '%b' "$val"
	t "035 $what"
	resolve
	refused
done <<'EOF2'
the release cannot be read|W_rc_release|1
the go.mod cannot be read|W_rc_gomod|1
the go.mod has no go line|W_goline|x
the Go list cannot be read|W_rc_golist|1
no Go is new enough|W_golist|1.26.9\n1.28rc1
the golang index cannot be read|W_rc_golang|1
the distroless index cannot be read|W_rc_distro|1
the golang digest is not a digest|W_golang|sha256:abc\nlinux/amd64\nlinux/arm64
the distroless digest has shell characters|W_distro|sha256:$(id)\nlinux/amd64\nlinux/arm64
go get fails (GOSUMDB mismatch)|W_rc_goget|1
go.mod gains a replace|W_replace|replace x => y v1.0.0\n
go.mod gains an exclude block|W_replace|exclude (\n)\n
current cannot be read|W_rc_floor|1
EOF2

for row in golang:amd64 golang:arm64 distro:amd64 distro:arm64; do
	reset
	var=W_${row%:*}
	printf -v "$var" 'sha256:%s\nlinux/%s' "$GOH" "${row#*:}"
	t "035 the ${row%:*} index lists only ${row#*:}"
	resolve
	refused any
done

t "035 a failure removes the files an earlier run left"
reset
resolve
W_rc_distro=1
clear_files
env_text 9.9.9 x y z >"$folder/versions.env"
(
	export IMAGES_DIR=$work
	# shellcheck source=/dev/null
	source "$up"
	stubs
	upstream_main
) >"$outf" 2>&1 && bad "exit 0"
no_files

# --- the daily check -------------------------------------------------------------------------------------------
t "033 sourcing image-update.sh prints nothing"
got=$(source "$script" 2>&1) || bad "sourcing $script failed"
[[ -z $got ]] || bad "sourcing $script printed: $got"
[[ $(source "$script" >/dev/null 2>&1; declare -f io_upstream) == *upstream.sh* ]] || bad "io_upstream must run upstream.sh"

t "033 io_upstream runs the folder's upstream.sh as a process and passes its status on"
got=$(
	export IMAGES_DIR=$root/tests/fixtures/image-update/src
	# shellcheck source=/dev/null
	source "$script" >/dev/null 2>&1
	io_upstream probe 2>&1
)
rc=$?
[[ $rc == 3 && $got == probe-ran ]] || bad "exit $rc, output '$got', want 3 and probe-ran"

t "033 the real wrappers of current name the label, the annotation and the tag"
got=$(source "$script" >/dev/null 2>&1; declare -f io_current_label)
[[ $got == *io.github.sudtanj.upstream* && $got == *current* ]] || bad "io_current_label: $got"
got=$(source "$script" >/dev/null 2>&1; declare -f io_current_version)
[[ $got == *org.opencontainers.image.version* && $got == *current* ]] || bad "io_current_version: $got"

# update [NAME]: the real update_main with the real resolver behind io_upstream. rc, out, log.
update() {
	clear_files
	(
		cd "$root" || exit 99
		export IMAGES_DIR=$work REPO=sudtanj/infrastructure GH_TOKEN=tok-sim
		# shellcheck source=/dev/null
		source "$script" || exit 98
		stubs
		io_upstream() (
			rec "upstream $1"
			[[ $1 == tailscale ]] || exit "${W_rc_upstream-1}"
			[[ -z ${W_rc_upstream-} ]] || exit "$W_rc_upstream"
			# shellcheck source=/dev/null
			source "$up"
			stubs
			upstream_main
		)
		update_main "${1-tailscale}"
	) >"$outf" 2>&1
	rc=$?
	slurp "$outf"
	out=$REPLY
	slurp "$calls"
	log=$REPLY
}
dispatched() {
	((rc == 0)) || bad "exit $rc, want 0: $out"
	local l n=0
	while IFS= read -r l; do
		[[ $l == 'gh '* ]] || continue
		((++n))
		[[ $l == 'gh workflow run docker-images.yml '* && " $l " == *' --ref main '* && " $l " == *' -f image=tailscale '* ]] ||
			bad "not the dispatch of tailscale from main: $l"
	done <<<"$log"
	((n == 1)) || bad "$n dispatches, want 1: $log"
}
quiet() {
	[[ $'\n'$log != *$'\ngh '* ]] || bad "dispatched: $log"
}

t "033 same inputs as current: a notice and no dispatch"
reset
update
((rc == 0)) || bad "exit $rc: $out"
[[ $out == *::notice::* ]] || bad "no notice: $out"
quiet
no_writes_elsewhere

while IFS='|' read -r what var val; do
	reset
	printf -v "$var" '%b' "$val"
	t "033 $what: dispatch"
	update
	dispatched
	no_writes_elsewhere
done <<EOF2
a newer version|W_release|0 0 v1.108.0
a re-pushed golang digest|W_golang|sha256:$GOH2\nlinux/amd64\nlinux/arm64
a new distroless base|W_distro|sha256:$DLH2\nlinux/amd64\nlinux/arm64
a newer Go patch|W_golist|1.27.6
current has no label|W_label|
current has an older label|W_label|$(one_line 1.106.6 1.27.5 "$GOH" "$DLH")
current's label is a prefix of the new one|W_label|TAILSCALE_VERSION=1.106.7
EOF2

t "033 no current at all: dispatch"
reset
W_rc_floor=4 W_rc_label=4
update
dispatched

t "033 an unstable latest release with an unchanged current does nothing"
reset
W_release='0 0 v1.107.0'
update
((rc == 0)) || bad "exit $rc: $out"
quiet

while IFS='|' read -r what var val; do
	reset
	printf -v "$var" '%b' "$val"
	t "035 $what: red, no dispatch"
	update
	((rc == 1)) || bad "exit $rc, want 1: $out"
	quiet
done <<'EOF2'
the resolver fails|W_rc_golang|1
the label of current cannot be read|W_rc_label|1
upstream is unreachable|W_rc_release|1
EOF2

t "035 the dispatch itself fails: red"
reset
W_release='0 0 v1.108.0' W_rc_dispatch=1
update
((rc == 1)) || bad "exit $rc, want 1: $out"

t "033 resolver exit 3 (no acceptable version): a notice, no dispatch"
reset
W_rc_upstream=3
update
unset W_rc_upstream
((rc == 0)) || bad "exit $rc: $out"
[[ $out == *::notice::* ]] || bad "no notice: $out"
quiet

for n in "" ../tailscale 'tailscale;id' nosuchimage; do
	t "035 image name '$n' is refused"
	reset
	update "$n"
	((rc != 0)) || bad "exit 0"
	quiet
done

# --- the daily workflow ----------------------------------------------------------------------------------------
t "033 tailscale-versions runs the check with the token and repository the dispatch needs"
wf=.github/workflows/tailscale-versions.yml
text=$(<"$wf")
for w in 'scripts/ci/image-update.sh tailscale' 'GH_TOKEN: ${{ github.token }}' 'REPO: ${{ github.repository }}' \
	"cron: '43 4 * * *'" "if: github.ref == 'refs/heads/main'" 'contents: read' 'actions: write'; do
	[[ $text == *"$w"* ]] || bad "$wf lacks: $w"
done
for w in 'contents: write' 'pull-requests' 'git push' 'pr create' 'auth setup-git' 'tailscale-bump'; do
	[[ $text != *"$w"* ]] || bad "$wf still holds: $w"
done

# --- no pins, no bump --------------------------------------------------------------------------------------------
t "033 no pin file, bump script or committed resolver output"
for f in scripts/ci/tailscale-bump.sh scripts/opi/tailscale.image; do
	[[ ! -e $f ]] || bad "$f still exists"
done
for f in versions.env tags go.mod go.sum; do
	[[ ! -e docker-images/tailscale/$f ]] || bad "docker-images/tailscale/$f still exists"
	got=$'\n'$(<.gitignore)$'\n'
	[[ $got == *$'\n'"docker-images/tailscale/$f"$'\n'* || $got == *$'\n'"/docker-images/tailscale/$f"$'\n'* ]] ||
		bad ".gitignore lacks docker-images/tailscale/$f"
done

clear_files
((fail)) || echo "ok image-update"
exit "$fail"
