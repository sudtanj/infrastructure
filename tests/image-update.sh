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
#   023 S2b
#   docker-images/honeygain/upstream.sh   mode 755, same shape as the Tailscale one: sourced defines upstream_main and
#     prints nothing. Writes versions.env (HONEYGAIN_VERSION, HONEYGAIN_SHA256, CC_SHA256, STATIC_SHA256) and tags
#     ("<x.y.z>\ncurrent\n"). Exit 0 written; 3 when the highest x.y.z tag is below the floor or its index lacks a
#     platform (no older tag is tried); 1 for anything unreachable or unreadable. 1 and 3 leave no file. Outside
#     calls: io_current_version honeygain, io_hg_tags (new: one tag name of honeygain/honeygain per line, all of
#     them), io_index honeygain/honeygain:<x.y.z>, gcr.io/distroless/cc-debian13 and
#     gcr.io/distroless/static-debian13:nonroot. Bash builtins and rm only outside the io_* functions.
#   io_go_get GOVER GOHEX vX.Y.Z DIR (security L1 of S2a): mounts only a folder from "mktemp -d" that holds go.mod
#     and go.sum copied from DIR, copies both back after success, and fails, copying nothing, when either became a
#     symlink.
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

# --- 023 S2b: io_go_get mounts a scratch folder (security L1 of S2a) ----------------------------------------------
gg=$work/goget gg_tmp=$work/goget-tmp target=$work/goget-target
ggmod=$'module m\n\ngo 1.27.4\n'
# goget MKTEMP_DIR SIM: the real io_go_get with fake docker and mktemp. SIM: ok or fail. rc, out, log.
goget() {
	local f
	for f in go.mod go.sum calls; do [[ ! -f $gg_tmp/$f ]] || : >"$gg_tmp/$f"; done
	printf '%s' "$ggmod" >"$gg/go.mod"
	: >"$gg/go.sum"
	printf 'keep\n' >"$gg/Dockerfile"
	: >"$target/go.mod"
	: >"$target/go.sum"
	: >"$calls"
	(
		scratch=$1 sim=$2
		# shellcheck source=/dev/null
		source "$up" || exit 98
		mktemp() { printf '%s\n' "$scratch"; }
		timeout() { while [[ ${1-} == -* || ${1-} == [0-9]* ]]; do shift; done; "$@"; }
		# dilu-runner has no coreutils; truncating stands for removing, and keeps the committed fixtures
		rm() { local f; for f; do [[ $f == -* || ! -f $f ]] || : >"$f"; done; printf 'rm %s\n' "$*" >>"$calls"; }
		copy() { local from=$1 to=$2 text=""; [[ -f $from ]] || return 1; IFS= read -r -d '' text <"$from" || true; printf '%s' "$text" >"$to"; }
		# always faked: BusyBox cp replaces a symlink at the destination, GNU cp writes through it
		cp() {
			local -a a=()
			local f last
			for f; do [[ $f == -* ]] || a+=("$f"); done
			last=${a[-1]}
			unset 'a[-1]'
			for f in "${a[@]}"; do
				if [[ -d $last ]]; then copy "$f" "$last/${f##*/}" || return 1; else copy "$f" "$last" || return 1; fi
			done
		}
		mv() { cp "$@"; }
		docker() {
			local src="" n=0 a
			while (($#)); do
				case $1 in
				-v | --volume) src=${2%%:*} n=$((n + 1)); shift ;;
				--mount) a=${2#*source=}; a=${a#*src=}; src=${a%%,*} n=$((n + 1)); shift ;;
				esac
				shift
			done
			printf 'mounts %s\nsource %s\n' "$n" "$src" >>"$calls"
			for a in "$src"/*; do printf 'holds %s\n' "${a##*/}" >>"$calls"; done
			a=""
			[[ ! -f $src/go.mod ]] || IFS= read -r -d '' a <"$src/go.mod" || true
			[[ $a != "$ggmod" ]] || echo "saw-gomod" >>"$calls"
			[[ $sim != fail ]] || return 1
			printf 'new-mod\n' >"$src/go.mod"
			printf 'new-sum\n' >"$src/go.sum"
		}
		io_go_get 1.27.5 "$GOH" v1.108.0 "$gg"
	) >"$outf" 2>&1
	rc=$?
	slurp "$outf"
	out=$REPLY
	slurp "$calls"
	log=$REPLY
}
gg_is() { # file text
	slurp "$gg/$1"
	[[ $REPLY == "$2" ]] || bad "$1 in the image folder is $(printf '%q' "$REPLY"), want $(printf '%q' "$2")"
}

t "S2a-L1 go get sees a scratch folder that holds only go.mod and go.sum"
goget "$gg_tmp" ok
((rc == 0)) || bad "exit $rc: $out"
[[ $log == *"mounts 1"$'\n'* ]] || bad "want exactly one mount: $log"
[[ $log == *"source $gg_tmp"$'\n'* ]] || bad "the mount source must be the mktemp folder, not the image folder: $log"
got=""
while IFS= read -r l; do [[ $l != "holds "* ]] || got+="${l#holds } "; done <<<"$log"
[[ $got == "go.mod go.sum " ]] || bad "the mounted folder holds '$got', want go.mod and go.sum"
[[ $log == *saw-gomod* ]] || bad "go get did not get the image folder's go.mod"
gg_is go.mod $'new-mod\n'
gg_is go.sum $'new-sum\n'
gg_is Dockerfile $'keep\n'

t "S2a-L1 a failed go get copies nothing back"
goget "$gg_tmp" fail
((rc != 0)) || bad "exit 0"
gg_is go.mod "$ggmod"
gg_is go.sum ""

for f in mod sum; do
	t "S2a-L1 go.$f turned into a symlink is rejected and nothing is copied back"
	[[ -L $work/goget-link-$f/go.$f ]] || bad "the fixture goget-link-$f/go.$f is not a symlink"
	goget "$work/goget-link-$f" ok
	((rc != 0)) || bad "exit 0"
	gg_is go.mod "$ggmod"
	gg_is go.sum ""
done

# --- 023 S2b: the Honeygain resolver and its daily check (ACs 005, 033, 035) -------------------------------------
hgup=docker-images/honeygain/upstream.sh
folder=$work/honeygain
files=(versions.env tags)
HGH=$(hx 5) HGH2=$(hx 6) CCH=$(hx 7) CCH2=$(hx 8) STH=$(hx 9) STH2=$(hx c)

t "S2b-033 $hgup exists with mode 755"
if [[ ! -f $hgup ]]; then
	bad "does not exist yet"
else
	[[ -x $hgup ]] || bad "must have mode 755"
fi

hg_env() { printf 'HONEYGAIN_VERSION=%s\nHONEYGAIN_SHA256=%s\nCC_SHA256=%s\nSTATIC_SHA256=%s\n' "$@"; }
hg_label() { local s; s=$(hg_env "$@"); printf '%s' "${s//$'\n'/ }"; }
hg_reset() {
	reset
	W_tags=$'latest\n0.7.0\n0.10.0\n0.9.0'
	W_hg="sha256:$HGH"$'\n'"$both"
	W_cc="sha256:$CCH"$'\n'"$both"
	W_static="sha256:$STH"$'\n'"$both"
	W_floor=0.10.0
	W_label=$(hg_label 0.10.0 "$HGH" "$CCH" "$STH")
	W_rc_tags=0 W_rc_hg=0 W_rc_cc=0 W_rc_static=0
}
hg_stubs() {
	stubs
	io_hg_tags() { rec hgtags; ((W_rc_tags == 0)) || return "$W_rc_tags"; printf '%s\n' "$W_tags"; }
	io_index() {
		rec "index $1"
		case $1 in
		honeygain/honeygain:* | docker.io/honeygain/honeygain:*) ((W_rc_hg == 0)) || return "$W_rc_hg"; printf '%s\n' "$W_hg" ;;
		gcr.io/distroless/cc-debian13 | gcr.io/distroless/cc-debian13:*) ((W_rc_cc == 0)) || return "$W_rc_cc"; printf '%s\n' "$W_cc" ;;
		gcr.io/distroless/static-debian13:nonroot) ((W_rc_static == 0)) || return "$W_rc_static"; printf '%s\n' "$W_static" ;;
		*) rec "unexpected-index"; return 1 ;;
		esac
	}
}
hg_resolve() {
	clear_files
	(
		cd "$root" || exit 99
		export IMAGES_DIR=$work
		# shellcheck source=/dev/null
		source "$hgup" || exit 98
		hg_stubs
		upstream_main
	) >"$outf" 2>&1
	rc=$?
	slurp "$outf"
	out=$REPLY
}
# hg_written VERSION HGHEX CCHEX STATICHEX
hg_written() {
	((rc == 0)) || bad "exit $rc, want 0: $out"
	slurp "$folder/versions.env"
	[[ $REPLY == "$(hg_env "$@")"$'\n' ]] || bad "versions.env is $(printf '%q' "$REPLY")"
	slurp "$folder/tags"
	[[ $REPLY == "$1"$'\ncurrent\n' ]] || bad "tags is $(printf '%q' "$REPLY")"
}
hg_refused() { # exit code, or "any" for any failure
	if [[ $1 == any ]]; then
		((rc != 0 && rc < 98)) || bad "exit $rc, want a failure: $out"
	else
		((rc == $1)) || bad "exit $rc, want $1: $out"
	fi
	no_files
}

if [[ -f $hgup ]]; then
	t "S2b-033 sourcing the Honeygain resolver prints nothing and defines the functions"
	got=$(source "$hgup" 2>&1) || bad "sourcing $hgup failed"
	[[ -z $got ]] || bad "sourcing $hgup printed: $got"
	(source "$hgup" >/dev/null 2>&1; declare -F upstream_main io_hg_tags io_index io_current_version >/dev/null) ||
		bad "upstream_main, io_hg_tags and the upstream-lib wrappers must exist"
	[[ $(source "$hgup" >/dev/null 2>&1; declare -f io_hg_tags) == *honeygain/honeygain* ]] || bad "io_hg_tags must list honeygain/honeygain"

	t "S2b-005 the resolver writes versions.env and tags for the highest x.y.z tag, numerically"
	hg_reset
	hg_resolve
	hg_written 0.10.0 "$HGH" "$CCH" "$STH"
	no_writes_elsewhere
	t "S2b-005 the files pass the real image-inputs.sh"
	got=$(IMAGES_DIR=$work bash scripts/ci/image-inputs.sh honeygain) || bad "image-inputs.sh refused the files"
	for l in "arg HONEYGAIN_VERSION=0.10.0" "arg HONEYGAIN_SHA256=$HGH" "arg CC_SHA256=$CCH" "arg STATIC_SHA256=$STH" "tag 0.10.0" "tag current"; do
		[[ $'\n'$got$'\n' == *$'\n'"$l"$'\n'* ]] || bad "image-inputs.sh lacks: $l"
	done
	t "S2b-035 upstream and both bases are read by index digest"
	slurp "$calls"
	for w in 'honeygain/honeygain:0.10.0' 'gcr.io/distroless/cc-debian13' 'gcr.io/distroless/static-debian13:nonroot' 'floor honeygain'; do
		[[ $REPLY == *"$w"* ]] || bad "no read of $w: $REPLY"
	done

	# tag list (\n separated) | floor ('' = no current) | want a version, or an exit code
	while IFS='|' read -r tags floor want; do
		hg_reset
		printf -v W_tags '%b' "$tags"
		if [[ -n $floor ]]; then W_floor=$floor; else W_rc_floor=4; fi
		t "S2b-035 tags '$tags', floor '${floor:-none}' gives $want"
		hg_resolve
		if [[ $want == *.* ]]; then hg_written "$want" "$HGH" "$CCH" "$STH"; else hg_refused "$want"; fi
		no_writes_elsewhere
	done <<'EOF3'
0.10.0\n0.9.0|0.10.0|0.10.0
0.11.0\n0.10.0|0.10.0|0.11.0
0.9.9\n0.10.0\n0.9.10|0.9.9|0.10.0
1.0.0\n0.999.999||1.0.0
0.9.0\n0.8.0|0.10.0|3
0.10.0|0.10.1|3
latest\n1.0.0-rc1\nv2.0.0\n9.9\n1.2.3.4\n1000.0.0\n0.11.0|0.10.0|0.11.0
0.11.0;id\n$(id)\n 2.0.0\n0.10.0|0.10.0|0.10.0
latest\nedge||1
||1
0.10.0|latest|1
0.10.0|1.2;id|1
EOF3

	t "S2b-035 the highest tag of a long unordered list wins"
	hg_reset
	W_tags=""
	for ((i = 0; i < 300; i++)); do W_tags+="1.$((i * 7 % 300)).0"$'\n'; done
	W_tags=${W_tags%$'\n'}
	hg_resolve
	hg_written 1.299.0 "$HGH" "$CCH" "$STH"

	# a success is never below the floor
	versions=(0.7.0 0.9.0 0.9.10 0.10.0 1.0.0)
	for ((i = 0; i < ${#versions[@]}; i++)); do
		for ((j = 0; j < ${#versions[@]}; j++)); do
			hg_reset
			W_tags=${versions[i]} W_floor=${versions[j]}
			t "S2b-035 invariant: upstream ${versions[i]}, floor ${versions[j]}"
			hg_resolve
			if ((i >= j)); then hg_written "${versions[i]}" "$HGH" "$CCH" "$STH"; else hg_refused 3; fi
		done
	done

	for arch in amd64 arm64; do
		hg_reset
		W_hg="sha256:$HGH"$'\n'"linux/$arch"
		t "S2b-035 the highest tag lists only $arch: exit 3, no older tag is tried"
		hg_resolve
		hg_refused 3
		slurp "$calls"
		[[ $REPLY != *honeygain:0.9.0* ]] || bad "an older tag was tried: $REPLY"
		for base in cc static; do
			hg_reset
			var=W_$base
			printf -v "$var" 'sha256:%s\nlinux/%s' "$CCH" "$arch"
			t "S2b-035 the $base index lists only $arch"
			hg_resolve
			hg_refused any
		done
	done

	while IFS='|' read -r what var val; do
		hg_reset
		printf -v "$var" '%b' "$val"
		t "S2b-035 $what: exit 1, no files"
		hg_resolve
		hg_refused 1
	done <<'EOF3'
the tag list cannot be read|W_rc_tags|1
the upstream index cannot be read|W_rc_hg|1
the cc index cannot be read|W_rc_cc|1
the static index cannot be read|W_rc_static|1
the upstream digest is not a digest|W_hg|sha256:abc\nlinux/amd64\nlinux/arm64
the static digest has shell characters|W_static|sha256:$(id)\nlinux/amd64\nlinux/arm64
current cannot be read|W_rc_floor|1
EOF3

	for why in unreadable older; do
		t "S2b-035 an $why upstream removes the files an earlier run left"
		hg_reset
		if [[ $why == unreadable ]]; then W_rc_cc=1; else W_floor=2.0.0; fi
		clear_files
		hg_env 9.9.9 x y z >"$folder/versions.env"
		printf '9.9.9\ncurrent\n' >"$folder/tags"
		(
			export IMAGES_DIR=$work
			# shellcheck source=/dev/null
			source "$hgup"
			hg_stubs
			upstream_main
		) >"$outf" 2>&1 && bad "exit 0"
		no_files
	done

	# hg_update: the real update_main honeygain with the real resolver behind io_upstream
	hg_update() {
		clear_files
		(
			cd "$root" || exit 99
			export IMAGES_DIR=$work REPO=sudtanj/infrastructure GH_TOKEN=tok-sim
			# shellcheck source=/dev/null
			source "$script" || exit 98
			hg_stubs
			io_upstream() (
				[[ $1 == honeygain ]] || exit 1
				# shellcheck source=/dev/null
				source "$hgup"
				hg_stubs
				upstream_main
			)
			update_main honeygain
		) >"$outf" 2>&1
		rc=$?
		slurp "$outf"
		out=$REPLY
		slurp "$calls"
		log=$REPLY
	}
	t "S2b-033 same inputs as current: a notice and no dispatch"
	hg_reset
	hg_update
	((rc == 0)) || bad "exit $rc: $out"
	[[ $out == *::notice::* ]] || bad "no notice: $out"
	quiet
	no_writes_elsewhere

	while IFS='|' read -r what var val; do
		hg_reset
		printf -v "$var" '%b' "$val"
		t "S2b-033 $what: one dispatch of honeygain from main"
		hg_update
		((rc == 0)) || bad "exit $rc: $out"
		got=""
		n=0
		while IFS= read -r l; do [[ $l != 'gh '* ]] || { got=$l n=$((n + 1)); }; done <<<"$log"
		((n == 1)) && [[ $got == 'gh workflow run docker-images.yml '* && " $got " == *' --ref main '* && " $got " == *' -f image=honeygain '* ]] ||
			bad "$n dispatches: $log"
		no_writes_elsewhere
	done <<EOF3
a newer version|W_tags|0.11.0
a re-pushed upstream tag|W_hg|sha256:$HGH2\nlinux/amd64\nlinux/arm64
a new cc base|W_cc|sha256:$CCH2\nlinux/amd64\nlinux/arm64
a new static base|W_static|sha256:$STH2\nlinux/amd64\nlinux/arm64
current has no label|W_label|
no current|W_rc_label|4
EOF3

	t "S2b-035 upstream older than current: builds nothing, and the run stays green"
	hg_reset
	W_floor=1.0.0
	hg_update
	((rc == 0)) || bad "exit $rc: $out"
	[[ $out == *::notice::* ]] || bad "no notice: $out"
	quiet

	while IFS='|' read -r what var; do
		hg_reset
		printf -v "$var" 1
		t "S2b-035 $what: red, no dispatch"
		hg_update
		((rc == 1)) || bad "exit $rc, want 1: $out"
		quiet
	done <<'EOF3'
the tag list is unreachable|W_rc_tags
an index is unreachable|W_rc_static
the label of current cannot be read|W_rc_label
EOF3
fi

# --- 023 S2b: the daily workflow, the pins and the README --------------------------------------------------------
t "S2b-033 honeygain-versions runs the check with the token and repository the dispatch needs"
wf=.github/workflows/honeygain-versions.yml
if [[ ! -f $wf ]]; then
	bad "$wf does not exist yet"
else
	text=$(<"$wf")
	for w in 'scripts/ci/image-update.sh honeygain' 'GH_TOKEN: ${{ github.token }}' 'REPO: ${{ github.repository }}' \
		"cron: '29 5 * * *'" 'workflow_dispatch:' "if: github.ref == 'refs/heads/main'" 'contents: read' 'actions: write'; do
		[[ $text == *"$w"* ]] || bad "$wf lacks: $w"
	done
	for w in 'contents: write' 'pull-requests' 'git push' 'pr create' 'auth setup-git' 'secrets.'; do
		[[ $text != *"$w"* ]] || bad "$wf holds: $w"
	done
fi

t "S2b-033 no committed versions.env or tags for honeygain, both ignored by git"
got=$'\n'$(<.gitignore)$'\n'
for f in versions.env tags; do
	[[ $got == *$'\n'"docker-images/honeygain/$f"$'\n'* || $got == *$'\n'"/docker-images/honeygain/$f"$'\n'* ]] ||
		bad ".gitignore lacks docker-images/honeygain/$f"
	[[ ! -e docker-images/honeygain/$f ]] || bad "docker-images/honeygain/$f still exists"
done

t "S2b-019 the image README says new versions are built without review and accept the terms"
text=$(<docker-images/honeygain/README.md)
text=${text//$'\n'/ }
[[ ${text,,} == *'without review'* ]] || bad "README does not say each new version is built and deployable without review"
[[ ${text,,} == *daily*terms* || ${text,,} == *terms*daily* ]] || bad "README does not tie the daily job to Honeygain's terms"
[[ $text != *'Set `HONEYGAIN_VERSION` in `versions.env`'* ]] || bad "README still tells to edit the deleted versions.env"

clear_files
((fail)) || echo "ok image-update"
exit "$fail"
