#!/usr/bin/bash
# Table of cases for scripts/ci/tailscale-bump.sh (specs/022-opi-tailscale, plan S3, AC-021 and AC-032, invariant 11).
# It sources the real script, replaces every io_* wrapper with a stub that records its call and prints the
# lines the real wrapper returns, and compares the call log, the committed files, stdout and the exit code.
# No network, git, gh, docker or jq: bash builtins only, every run is made with PATH empty.
#
# INTERFACE the engineer must provide
#
# scripts/ci/tailscale-bump.sh (mode 755). Sources feiyi-pins.sh and feiyi-io.sh from its own folder. Sourced: defines
# functions, prints nothing. Executed: set -uo pipefail; bump_main. Bash builtins only outside the wrappers.
# Variables: REPO (owner/name), GITHUB_SHA (head of main), GITHUB_STEP_SUMMARY, WORK (an existing scratch folder),
#   TAILSCALE_DIR (default docker-images/tailscale), PIN_FILE (default scripts/opi/tailscale.image).
# Exit: 0 when everything is proposed or nothing is to do; 1 with a "::error::tailscale-bump: ..." line otherwise.
#   Only ::error::, ::warning:: and ::notice:: lines prefixed "tailscale-bump: " may start with "::". Upstream, API
#   and artifact text is printed only through printf %q.
#
# Wrappers (defined in the script or in feiyi-io.sh). bump_main calls no other tool: io_git, io_gh and io_fetch are
# used inside wrappers only. Each exits non-zero on failure.
#   io_ts_release                    one line "<draft 0/1> <prerelease 0/1> <tag>" of the latest release
#   io_ts_gomod vX.Y.Z               go.mod of tailscale.com at that version, from proxy.golang.org
#   io_go_versions                   one Go version per line without "go", any order; may hold rc and beta lines
#   io_golang_digest X.Y.Z           "sha256:<64 hex>" of golang:X.Y.Z-alpine
#   io_distroless_digest             "sha256:<64 hex>" of gcr.io/distroless/static-debian13 now
#   io_go_get GOVER GOHEX vX.Y.Z DIR inside golang:GOVER-alpine@sha256:GOHEX, from an empty go.mod, go get of
#                                    tailscaled and featuretags at vX.Y.Z; leaves DIR/go.mod and DIR/go.sum.
#                                    The script passes DIR="$WORK".
#   io_branch_sha BRANCH             SHA of the remote branch, or nothing
#   io_branch_switch BRANCH          git switch --discard-changes -C BRANCH main
#   io_branch_paths                  git diff --name-only --no-renames main, repository paths
#   io_branch_commit MESSAGE         commits as github-actions[bot]
#   io_git_head_sha, io_git_tree_of REV   (feiyi-io.sh)
#   io_branch_push BRANCH LEASE      push HEAD to refs/heads/BRANCH with --force-with-lease=BRANCH:LEASE
#   io_pr_list BRANCH                open pull requests: "<number> <cross 0/1> <author login> <head SHA>"
#   io_pr_create BRANCH TITLE BODY
#   io_image_runs                    docker-images.yml runs with branch=main, newest first:
#                                    "<run id> <event> <status> <conclusion or -> <head SHA> <run title>"
#   io_image_record RUN_ID           the file of that run's tailscale-digest artifact:
#                                    "<version> sha256:<manifest> <GITHUB_SHA>"; exit 4 when the run has none
#   io_registry_digest TAG REPO      (feiyi-io.sh; REPO is new and defaults to sudtanj/feiyi) "sha256:..."; exit 4 on 404
#   io_gh_dispatch WORKFLOW REF [KEY=VALUE]   (feiyi-io.sh)
#
# Flow of bump_main
#   Version step. A release is used only when draft=0, prerelease=0, the tag matches ^v1\.[0-9]+\.[0-9]+$, the minor
#   is even and it is at or above the pin; otherwise the pinned version stays (Go and base digests are still
#   refreshed) and the run is not red for that reason. Go: the newest x.y.z of io_go_versions at or above the "go"
#   line of io_ts_gomod (none, or no readable "go" line: red). Then the digests, then io_go_get. A go.mod with a
#   replace or exclude directive is red. When versions.env, go.mod, go.sum or tags differ from main:
#   io_branch_switch bot/tailscale-version, THEN write the files, io_branch_paths (a non-empty subset of the four
#   docker-images/tailscale/ paths, else red before the commit), commit, push with the lease of io_branch_sha, and
#   when io_pr_list has no line with cross 0 and author app/github-actions, io_pr_create (two or more such lines:
#   red). Then io_gh_dispatch ci.yml bot/tailscale-version and docker-images.yml bot/tailscale-version image=tailscale.
#   Any verification failure (release read, Go, digest, go get, replace/exclude, paths) pushes nothing on the
#   version branch; the pin step still runs and the run ends red. A remote branch that already holds the same
#   tree is neither pushed nor dispatched again. A refused pull request is fine when a same-repository one is open.
#   Pin step, only when PIN_FILE exists, always with the version that is on main. io_registry_digest VERSION
#   sudtanj/tailscale says only whether the tag is published (its output is never used). The record is the first one
#   for that version among the runs with event push or workflow_dispatch and conclusion success. The registry digest
#   of sha-<first 12 of the record's SHA> must equal the recorded one, else red. When PIN_FILE differs from
#   "docker.io/sudtanj/tailscale:<version>@sha256:<digest>\n": the same branch and pull request steps on
#   bot/tailscale-image (only scripts/opi/tailscale.image; the body holds
#   https://github.com/$REPO/actions/runs/<id>), then io_gh_dispatch ci.yml bot/tailscale-image.
#   Version tag 404, no usable record, or the sha- tag 404: no pin; io_gh_dispatch docker-images.yml main
#   image=tailscale. When a completed workflow_dispatch run with head SHA GITHUB_SHA and title "docker
#   images tailscale" is already listed: red. A record must name its own run's head SHA. A published version the
#   pin already names needs no dispatch when no record is left.
#   io_pr_create failing: keep the pushed branch, dispatch its checks, write
#   https://github.com/$REPO/compare/main...<branch> to GITHUB_STEP_SUMMARY, exit 1.
#   Never a merge: no io_gh_pr_merge_auto, pr merge, --auto or merge endpoint in the script or the workflow.
#
# Run: bash tests/tailscale-bump.sh.
set -uo pipefail
cd "${0%/*}/.." || exit 1

script=scripts/ci/tailscale-bump.sh
workflow=.github/workflows/tailscale-versions.yml
fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL $cur: $*"
	fail=1
}

if [[ ! -f $script ]]; then
	echo "FAIL $script: [missing] the file does not exist yet (022 S3)"
	exit 1
fi

fx=$PWD/tests/fixtures/tailscale-bump/work
tree=$PWD/tests/fixtures/tailscale-bump/tree
scratch=$PWD/tests/fixtures/tailscale-bump/scratch
calls=$fx/calls.log
errf=$fx/stderr.txt
outf=$fx/stdout.txt
summary=$fx/summary
pinf=$fx/tailscale.image
branchf=$fx/branch
commitf=$fx/committed
mergef=$fx/merged
rawf=$fx/raw
trap 'command -v rm >/dev/null && rm -f "$fx"/* "$tree"/* "$scratch"/* "$fx"/../repo/docker-images/tailscale/* "$fx"/../repo/scripts/opi/*' EXIT
: >"$mergef"
: >"$rawf"

src_out=$(source "$script" 2>&1) || bad "sourcing $script failed or exited: $src_out"
[[ -z $src_out ]] || bad "sourcing $script printed: $src_out"
# shellcheck source=/dev/null
source "$script"
set +e
set -u

wrappers="io_ts_release io_ts_gomod io_go_versions io_golang_digest io_distroless_digest io_go_get io_branch_sha io_branch_switch io_branch_paths io_branch_commit io_git_head_sha io_git_tree_of io_branch_push io_pr_list io_pr_create io_image_runs io_image_record io_registry_digest io_gh_dispatch"
missing=0
for fn in bump_main ver_cmp $wrappers; do
	declare -F "$fn" >/dev/null || { bad "the function $fn must exist after sourcing $script"; missing=1; }
done
((missing)) && exit 1
[[ -x $script ]] || bad "$script must have mode 755"

slurp() {
	local __s=""
	IFS= read -r -d '' __s <"$1" || true
	printf -v "$2" '%s' "$__s"
}

# --- wrapper text, read before the stubs replace the functions -----------------------------------------------
t "AC-021 io_go_get runs go get in the pinned Go image with the S2 settings but not -mod=readonly"
txt=$(declare -f io_go_get)
for n in docker 'golang:' '@sha256:' 'go get' 'tailscale.com/cmd/tailscaled@' 'tailscale.com/cmd/featuretags@' \
	'CGO_ENABLED=0' 'GOTOOLCHAIN=local' 'GOPROXY=https://proxy.golang.org' 'GOSUMDB=sum.golang.org'; do
	[[ $txt == *"$n"* ]] || bad "missing: $n"
done
for n in '-mod=readonly' 'go run' 'go build' 'go generate' 'go test' 'go install' GONOSUMDB GONOSUMCHECK GOPRIVATE GOINSECURE 'GOSUMDB=off' '--privileged' 'docker.sock'; do
	[[ $txt != *"$n"* ]] || bad "must not contain: $n"
done
t "AC-021 io_branch_push pushes under a lease"
txt=$(declare -f io_branch_push)
[[ $txt == *--force-with-lease=* && $txt == *refs/heads/* ]] || bad "needs --force-with-lease=BRANCH:LEASE and a refs/heads/ refspec"
[[ $txt != *'--force '* && $txt != *' -f '* ]] || bad "no plain force"
t "AC-032 io_image_runs lists runs of main only"
[[ $(declare -f io_image_runs) == *branch=main* ]] || bad "needs branch=main"

# the real io_registry_digest of feiyi-io.sh with curl, jq and io_fetch replaced
reg_real() ( # TAG [REPO]
	jq() { printf 'tok\n'; }
	io_fetch() { printf 'fetch %s\n' "$*" >>"$calls"; }
	curl() {
		printf 'curl %s\n' "$*" >>"$calls"
		printf '200 sha256:abc'
	}
	io_registry_digest "$@"
)
t "AC-032 io_registry_digest takes a repository and defaults to sudtanj/feiyi"
: >"$calls"
out=$(reg_real sha-0123456789ab sudtanj/tailscale) || bad "failed"
slurp "$calls" got
[[ $out == sha256:abc ]] || bad "printed $(printf '%q' "$out")"
[[ $got == *"repository:sudtanj/tailscale:pull"* && $got == *"/v2/sudtanj/tailscale/manifests/sha-0123456789ab"* && $got != *sudtanj/feiyi* ]] ||
	bad "token scope and manifest URL must name the given repository: $got"
: >"$calls"
reg_real latest >/dev/null || bad "failed without a repository"
slurp "$calls" got
[[ $got == *"/v2/sudtanj/feiyi/manifests/latest"* ]] || bad "the default repository must stay sudtanj/feiyi: $got"

real_record=$(declare -f io_image_record)

# --- never merges: text of the script and the workflow --------------------------------------------------------
t "plan S3 no merge in the script or the workflow"
for f in "$script" "$workflow"; do
	if [[ ! -f $f ]]; then
		bad "$f does not exist"
		continue
	fi
	slurp "$f" txt
	for n in 'pr merge' '--auto' '/merge' '/merges' mergePullRequest enablePullRequestAutoMerge io_gh_pr_merge_auto 'git merge'; do
		[[ $txt != *"$n"* ]] || bad "$f must not contain: $n"
	done
done

# --- the stubbed world ---------------------------------------------------------------------------------------
hx() {
	local s
	printf -v s '%64s' ""
	printf '%s' "${s// /$1}"
}
GOH=$(hx a) GOH2=$(hx b) DLH=$(hx d) DLH2=$(hx 3)
DIG=sha256:$(hx 5) DIG2=sha256:$(hx 6) POISON=sha256:$(hx e)
MAIN=$(hx 1) MAIN=${MAIN:0:40}
NEW=$(hx 2) NEW=${NEW:0:40}
REMOTE_SHA=$(hx 4) REMOTE_SHA=${REMOTE_SHA:0:40}
OTHER=$(hx 9) OTHER=${OTHER:0:40}
BOT=app/github-actions
VB=bot/tailscale-version
IB=bot/tailscale-image
REPO_NAME=sudtanj/infrastructure

mk_env() { printf 'TAILSCALE_VERSION=%s\nGO_VERSION=%s\nGOLANG_SHA256=%s\nDISTROLESS_SHA256=%s\n' "$1" "$2" "$3" "$4"; }
mk_mod() { printf 'module github.com/sudtanj/infrastructure/docker-images/tailscale\n\ngo 1.27.4\n\nrequire tailscale.com v%s // indirect\n' "$1"; }
mk_sum() { printf 'tailscale.com v%s h1:%s=\n' "$1" "$1"; }
mk_pin() { printf 'docker.io/sudtanj/tailscale:%s@%s\n' "$1" "$2"; }

M_ENV=$(mk_env 1.106.7 1.27.5 "$GOH" "$DLH")$'\n'
M_MOD=$(mk_mod 1.106.7)$'\n'
M_SUM=$(mk_sum 1.106.7)$'\n'
M_TAGS=$'1.106.7\n'
M_PIN=$(mk_pin 1.106.7 "$DIG")$'\n'

restore_main() {
	printf '%s' "$M_ENV" >"$tree/versions.env"
	printf '%s' "$M_MOD" >"$tree/go.mod"
	printf '%s' "$M_SUM" >"$tree/go.sum"
	printf '%s' "$M_TAGS" >"$tree/tags"
	printf 'keep cli\n' >"$tree/features.txt"
	printf 'FROM scratch\n' >"$tree/Dockerfile"
	printf '%s' "$M_PIN" >"$pinf"
}

log() { printf '%s\n' "$*" >>"$calls"; }
io_git() { echo "io_git $*" >>"$rawf"; return 1; }
io_gh() { echo "io_gh $*" >>"$rawf"; return 1; }
io_fetch() { echo "io_fetch $*" >>"$rawf"; return 1; }
io_gh_pr_merge_auto() { echo "merge $*" >>"$mergef"; return 1; }
io_sleep() { :; }
io_ts_release() {
	log "io_ts_release"
	[[ -z $RELEASE ]] || printf '%s\n' "$RELEASE"
	return "$REL_RC"
}
io_ts_gomod() {
	log "io_ts_gomod $1"
	printf '%s\n' "$UPMOD"
}
io_go_versions() {
	log "io_go_versions"
	printf '%s\n' "$GOVERS"
}
io_golang_digest() {
	log "io_golang_digest $1"
	if [[ $1 == 1.27.5 ]]; then printf '%s\n' "$GOD"; else printf 'sha256:%s\n' "$GOH2"; fi
	return "$GOD_RC"
}
io_distroless_digest() {
	log "io_distroless_digest"
	printf '%s\n' "$DLD"
	return "$DLD_RC"
}
io_go_get() {
	log "io_go_get $*"
	((GG_RC)) && {
		echo 'verifying module: checksum mismatch' >&2
		return "$GG_RC"
	}
	local v=${3#v} start=""
	slurp "$4/go.mod" start
	printf '%s' "$start" >"$fx/start-mod"
	slurp "$4/go.sum" start
	printf '%s' "$start" >"$fx/start-sum"
	if [[ -n $GG_MOD ]]; then printf '%s\n' "$GG_MOD" >"$4/go.mod"; else mk_mod "$v" >"$4/go.mod"; fi
	if ((GG_NOSUM)); then : >"$4/go.sum"; else mk_sum "$v" >"$4/go.sum"; fi
}
io_branch_sha() {
	log "io_branch_sha $1"
	((BSHA_RC)) && return "$BSHA_RC"
	[[ -z ${BSHA[$1]:-} ]] || printf '%s\n' "${BSHA[$1]}"
}
io_branch_switch() {
	log "io_branch_switch $1"
	restore_main
	printf '%s' "$1" >"$branchf"
	: >"$commitf"
	return "$SWITCH_RC"
}
io_branch_paths() {
	log "io_branch_paths"
	((PATHS_NONE)) && return 0
	local f now
	for f in versions.env go.mod go.sum tags features.txt Dockerfile; do
		slurp "$tree/$f" now
		case $f in
		versions.env) [[ $now == "$M_ENV" ]] ;;
		go.mod) [[ $now == "$M_MOD" ]] ;;
		go.sum) [[ $now == "$M_SUM" ]] ;;
		tags) [[ $now == "$M_TAGS" ]] ;;
		features.txt) [[ $now == $'keep cli\n' ]] ;;
		Dockerfile) [[ $now == $'FROM scratch\n' ]] ;;
		esac || printf 'docker-images/tailscale/%s\n' "$f"
	done
	slurp "$pinf" now
	[[ $now == "$M_PIN" ]] || printf 'scripts/opi/tailscale.image\n'
	[[ -z $PATHS_EXTRA ]] || printf '%s\n' "$PATHS_EXTRA"
}
io_branch_commit() {
	log "io_branch_commit $1"
	local b f v
	slurp "$branchf" b
	b=${b#bot/tailscale-}
	for f in versions.env go.mod go.sum tags; do
		slurp "$tree/$f" v
		printf '%s' "$v" >"$fx/c-$b-$f"
	done
	slurp "$pinf" v
	printf '%s' "$v" >"$fx/c-$b-pin"
	printf '1' >"$commitf"
	return "$COMMIT_RC"
}
io_git_head_sha() {
	log "io_git_head_sha"
	local c=""
	slurp "$commitf" c
	if [[ -n $c ]]; then printf '%s\n' "$NEW"; else printf '%s\n' "$MAIN"; fi
}
io_git_tree_of() {
	log "io_git_tree_of $1"
	if [[ $1 == "$NEW" ]]; then printf 'new-tree\n'; else printf '%s\n' "$RTREE"; fi
}
io_branch_push() {
	log "io_branch_push $1 ${2-}"
	return "$PUSH_RC"
}
io_pr_list() {
	log "io_pr_list $1"
	[[ -z ${PRS[$1]:-} ]] || printf '%s\n' "${PRS[$1]}"
	return "$LIST_RC"
}
io_pr_create() {
	log "io_pr_create $1|$2|${3//$'\n'/ }"
	return "$CREATE_RC"
}
io_image_runs() {
	log "io_image_runs"
	[[ -z $RUNS ]] || printf '%s\n' "$RUNS"
	return "$RUNS_RC"
}
io_image_record() {
	log "io_image_record $1"
	((RECORD_RC)) && return "$RECORD_RC"
	[[ -n ${REC[$1]+x} ]] || return 4
	printf '%s\n' "${REC[$1]}"
}
io_registry_digest() {
	log "io_registry_digest $*"
	if [[ $1 == sha-* ]]; then
		((SHA_RC)) && return "$SHA_RC"
		printf '%s\n' "$SHA_DIG"
	else
		((VTAG_RC)) && return "$VTAG_RC"
		printf '%s\n' "$POISON"
	fi
}
io_gh_dispatch() {
	log "io_gh_dispatch $*"
	[[ -z $DISPATCH_FAIL || "$1 $2" != "$DISPATCH_FAIL" ]]
}

declare -A BSHA=() PRS=() REC=()
rec() { printf '%s %s %s' "$1" "$2" "$3"; }
RUNSHA=$(hx 7)
RUNSHA=${RUNSHA:0:40}
TAG12=sha-${RUNSHA:0:12}

# world: main is current, no new release, the pin is up to date, one good publish record
world() {
	RELEASE='0 0 v1.106.7' REL_RC=0
	UPMOD=$'module tailscale.com\n\ngo 1.27.4'
	GOVERS=$'1.27.5\n1.27.4\n1.26.9'
	GOD=sha256:$GOH GOD_RC=0 DLD=sha256:$DLH DLD_RC=0
	GG_RC=0 GG_MOD="" GG_NOSUM=0 PATHS_EXTRA="" PATHS_NONE=0 PUSH_RC=0 LIST_RC=0 CREATE_RC=0
	RTREE=old-tree SWITCH_RC=0 BSHA_RC=0 COMMIT_RC=0 DISPATCH_FAIL="" BREAK=""
	M_MOD=$(mk_mod 1.106.7)$'\n' M_SUM=$(mk_sum 1.106.7)$'\n' M_TAGS=$'1.106.7\n'
	RUNS="100 push completed success $RUNSHA" RUNS_RC=0 RECORD_RC=0 SHA_RC=0 VTAG_RC=0 SHA_DIG=$DIG
	BSHA=() PRS=()
	REC=([100]="$(rec 1.106.7 "$DIG" "$RUNSHA")")
	PINFILE=$pinf
	M_PIN=$(mk_pin 1.106.7 "$DIG")$'\n'
}
newrel() { RELEASE='0 0 v1.108.0'; }
stalepin() { M_PIN=$(mk_pin 1.104.0 "$DIG2")$'\n'; }

rc=0 sout="" serr="" cl="" sum=""
run() {
	: >"$calls"
	: >"$summary"
	: >"$branchf"
	: >"$commitf"
	local f
	for f in "$fx"/c-* "$scratch"/go.mod "$scratch"/go.sum; do [[ -f $f ]] && : >"$f"; done
	restore_main
	[[ -z $BREAK ]] || eval "$BREAK"
	# a leftover in the scratch folder must not reach go get
	printf 'require stale v1.0.0\n' >"$scratch/go.mod"
	printf 'stale h1:x=\n' >"$scratch/go.sum"
	(
		export REPO=$REPO_NAME GITHUB_SHA=$MAIN GITHUB_STEP_SUMMARY=$summary WORK=$scratch LC_ALL=C
		export TAILSCALE_DIR=$tree PIN_FILE=$PINFILE
		PATH=
		bump_main
	) >"$outf" 2>"$errf"
	rc=$?
	slurp "$outf" sout
	slurp "$errf" serr
	slurp "$calls" cl
	slurp "$summary" sum
	local l raw merged
	slurp "$rawf" raw
	[[ -z $raw ]] || { bad "bump_main called a raw tool, not a wrapper: $raw"; : >"$rawf"; }
	slurp "$mergef" merged
	[[ -z $merged ]] || { bad "a merge was requested: $merged"; : >"$mergef"; }
	while IFS= read -r l; do
		[[ $l != ::* || $l == "::error::tailscale-bump: "* || $l == "::warning::tailscale-bump: "* || $l == "::notice::tailscale-bump: "* ]] ||
			bad "an output line starts a workflow command the script did not mean to: $(printf '%q' "$l")"
	done <<<"$sout"
}

n_calls() {
	local n=0 l
	while IFS= read -r l; do [[ $l == "$1"* ]] && ((n++)); done <<<"$cl"
	REPLY=$n
}
has() { [[ $'\n'$cl == *$'\n'"$1"$'\n'* ]] || bad "expected the call '$1'; calls: $(printf '%q' "$cl")"; }
no() {
	n_calls "$1"
	((REPLY == 0)) || bad "no call starting '$1' expected; calls: $(printf '%q' "$cl")"
}
count() { # prefix want
	n_calls "$1"
	((REPLY == $2)) || bad "'$1' called $REPLY times, want $2; calls: $(printf '%q' "$cl")"
}
before() {
	local n=0 a=0 b=0 l
	while IFS= read -r l; do
		((n++))
		((a == 0)) && [[ $l == "$1"* ]] && a=$n
		((b == 0)) && [[ $l == "$2"* ]] && b=$n
	done <<<"$cl"
	((a > 0 && b > a)) || bad "want '$1' before '$2' (at $a and $b); calls: $(printf '%q' "$cl")"
}
green() { ((rc == 0)) || bad "exit $rc, want 0; stdout: $sout stderr: $serr"; }
red() {
	((rc == 1)) || bad "exit $rc, want 1; calls: $(printf '%q' "$cl")"
	[[ $sout == *"::error::tailscale-bump: "* ]] || bad "a red run needs an ::error::tailscale-bump: line, got $(printf '%q' "$sout")"
}
quiet() { # nothing was proposed or dispatched
	no io_branch_commit
	no io_branch_push
	no io_pr_create
	no io_gh_dispatch
}
nothing_pushed() {
	no io_branch_push
	no io_pr_create
}
committed() { # file want-with-newline
	local got=""
	[[ -f $fx/$1 ]] && slurp "$fx/$1" got
	[[ $got == "$2" ]] || bad "committed $1 is $(printf '%q' "$got"), want $(printf '%q' "$2")"
}
dispatched_version() {
	has "io_gh_dispatch ci.yml $VB"
	has "io_gh_dispatch docker-images.yml $VB image=tailscale"
}
dispatched_publish() {
	has "io_gh_dispatch docker-images.yml main image=tailscale"
	no "io_gh_dispatch ci.yml"
}

# =============================================================================================================
# version step
# =============================================================================================================
t "AC-021 nothing new: no commit, push, pull request or dispatch"
world
run
green
quiet

t "AC-021 newer release: one pull request with the four files and both checks"
world
newrel
run
green
has "io_go_get 1.27.5 $GOH v1.108.0 $scratch"
has "io_branch_switch $VB"
has "io_branch_push $VB "
count io_pr_create 1
[[ $cl == *"io_pr_create $VB|"*1.108.0* ]] || bad "the pull request must name the new version"
committed c-version-versions.env "$(mk_env 1.108.0 1.27.5 "$GOH" "$DLH")"$'\n'
committed c-version-tags $'1.108.0\n'
committed c-version-go.mod "$(mk_mod 1.108.0)"$'\n'
committed c-version-go.sum "$(mk_sum 1.108.0)"$'\n'
committed c-version-pin "$M_PIN"
dispatched_version
count io_gh_dispatch 2
t "AC-021 the Go image is chosen before go get (call order)"
before "io_ts_gomod v1.108.0" io_golang_digest
before io_golang_digest io_go_get
before io_go_get "io_branch_push"
before "io_branch_switch $VB" io_branch_paths
before io_branch_paths io_branch_commit
before io_branch_commit io_branch_push

t "AC-021 a newer patch compares as a number (1.106.10 is above 1.106.7)"
world
RELEASE='0 0 v1.106.10'
run
green
committed c-version-tags $'1.106.10\n'

for tag in v1.104.2 v1.98.5 v1.106.6; do
	t "AC-021 older release $tag is not taken (no downgrade)"
	world
	RELEASE="0 0 $tag"
	run
	green
	quiet
	[[ $cl != *"$tag"* ]] || bad "the older tag reached a wrapper"
done

for r in '0 0 v1.107.1' '0 1 v1.108.0' '1 0 v1.108.0' '0 0 v1.108.0-pre' '0 0 v1.108.0-rc1'; do
	t "AC-021 release '$r' is not stable: ignored"
	world
	RELEASE=$r
	run
	green
	quiet
	[[ $cl != *"${r##* }"* ]] || bad "the tag reached a wrapper"
done

t "AC-021 an ignored release does not hold back a base digest update"
world
RELEASE='0 0 v1.107.1'
DLD=sha256:$DLH2
run
green
committed c-version-versions.env "$(mk_env 1.106.7 1.27.5 "$GOH" "$DLH2")"$'\n'
committed c-version-tags "$M_TAGS"

# shell and workflow syntax in a tag: it must never reach a wrapper, the output or a file
hostile=('v1.108.0;>pwned' 'v1.108.0$(>pwned)' 'v1.108.0`>pwned`' 'v1.108.0&&>pwned' 'v1.108.0|x' 'v1.108.0 extra'
	'v1.108.0::set-env' '${{secrets.X}}' "v1.108.0'\"" 'v1.108.0/../..' '-v1.108.0' 'v1.108.0*' 'v2.0.0' '1.108.0' 'v1.108' 'v1.108.0.1' 'v1.0x6c.0')
for tag in "${hostile[@]}"; do
	t "AC-021 tag $(printf '%q' "$tag") is refused before it reaches a shell word"
	world
	RELEASE="0 0 $tag"
	run
	((rc == 0 || rc == 1)) || bad "exit $rc"
	quiet
	[[ $cl != *"$tag"* ]] || bad "the tag reached a wrapper: $(printf '%q' "$cl")"
	[[ $sum != *"$tag"* ]] || bad "the tag reached the step summary"
	[[ ! -e pwned ]] || bad "the tag was evaluated"
done

t "AC-021 the release read fails: red, nothing pushed"
world
newrel
REL_RC=1
stalepin
run
red
no "io_branch_push $VB"
count "io_branch_push $IB" 1
t "AC-021 an empty release answer is red"
world
RELEASE=""
run
red
nothing_pushed

t "AC-021 newest Go at or above the go line, compared as numbers, no rc"
world
GOVERS=$'1.27.6\n1.28rc1\n1.27.10\n1.27.9\n1.28beta1\n1.26.12'
run
green
has "io_golang_digest 1.27.10"
has "io_go_get 1.27.10 $GOH2 v1.106.7 $scratch"
committed c-version-versions.env "$(mk_env 1.106.7 1.27.10 "$GOH2" "$DLH")"$'\n'

t "AC-021 a new Go minor is taken"
world
GOVERS=$'1.27.5\n1.28.0'
run
green
committed c-version-versions.env "$(mk_env 1.106.7 1.28.0 "$GOH2" "$DLH")"$'\n'
dispatched_version

t "AC-021 no Go version at or above the go line: red before go get"
world
newrel
UPMOD=$'module tailscale.com\n\ngo 1.29.0'
run
red
no io_go_get
nothing_pushed

for m in $'module tailscale.com' $'module tailscale.com\n\ngo 1.27.4;>pwned' $'module tailscale.com\n\ngo $(>pwned)' ""; do
	t "AC-021 upstream go.mod without a readable go line: $(printf '%q' "$m")"
	world
	newrel
	UPMOD=$m
	run
	red
	no io_go_get
	nothing_pushed
	[[ ! -e pwned ]] || bad "the go line was evaluated"
done

t "AC-021 the Go image digest alone changed"
world
GOD=sha256:$GOH2
run
green
committed c-version-versions.env "$(mk_env 1.106.7 1.27.5 "$GOH2" "$DLH")"$'\n'

t "AC-021 the distroless digest alone changed"
world
DLD=sha256:$DLH2
run
green
count io_pr_create 1
committed c-version-versions.env "$(mk_env 1.106.7 1.27.5 "$GOH" "$DLH2")"$'\n'

for d in "" "sha256:abc" "$GOH" "sha256:${GOH^^}" "sha256:$GOH;x" "sha256:$GOH"$'\nX=1'; do
	t "AC-021 malformed Go digest $(printf '%q' "$d"): red before go get"
	world
	newrel
	GOD=$d
	run
	red
	no io_go_get
	nothing_pushed
	t "AC-021 malformed distroless digest $(printf '%q' "$d"): red, nothing pushed"
	world
	newrel
	DLD=$d
	run
	red
	nothing_pushed
done
for v in GOD_RC DLD_RC; do
	t "AC-021 a failed digest read ($v) is red"
	world
	newrel
	printf -v "$v" 1
	run
	red
	nothing_pushed
done

t "AC-021 go get checksum failure pushes no version branch; the pin is still proposed and the run is red"
world
newrel
stalepin
GG_RC=1
run
red
count io_branch_commit 1
no "io_branch_push $VB"
count "io_branch_push $IB" 1
count io_gh_dispatch 1

for d in $'replace a.example/x => b.example/x v1.0.0' $'replace (\n\ta.example/x => ./x\n)' $'replace(\n\ta.example/x => ./x\n)' \
	$'\treplace a.example/x => ./x' $'exclude a.example/x v1.0.0' $'exclude (\n\ta.example/x v1.0.0\n)' $'exclude\ta.example/x v1.0.0'; do
	t "AC-021 go.mod with $(printf '%q' "$d") is rejected"
	world
	newrel
	GG_MOD=$(mk_mod 1.108.0)$'\n\n'$d
	run
	red
	nothing_pushed
done
t "AC-021 a module path that only contains the words is accepted"
world
newrel
GG_MOD=$(mk_mod 1.108.0)$'\n\nrequire (\n\texample.com/replace v1.0.0\n\texample.com/exclude v1.0.0\n)'
run
green
count "io_branch_push $VB" 1

for p in docker-images/tailscale/features.txt docker-images/tailscale/Dockerfile .github/workflows/ci.yml docker-images/tailscale/go.mod.bak; do
	t "invariant 11 an extra changed path $p is never committed"
	world
	newrel
	PATHS_EXTRA=$p
	run
	red
	no io_branch_commit
	nothing_pushed
done

t "AC-021 the job edits neither features.txt nor the Dockerfile"
world
newrel
run
slurp "$tree/features.txt" got
[[ $got == $'keep cli\n' ]] || bad "features.txt changed"
slurp "$tree/Dockerfile" got
[[ $got == $'FROM scratch\n' ]] || bad "the Dockerfile changed"

# --- the pull request ----------------------------------------------------------------------------------------
t "AC-021 an open pull request is updated, not doubled"
world
newrel
BSHA[$VB]=$REMOTE_SHA
PRS[$VB]="5 0 $BOT $REMOTE_SHA"
run
green
has "io_branch_push $VB $REMOTE_SHA"
no io_pr_create
dispatched_version

t "AC-021 two open pull requests are red"
world
newrel
PRS[$VB]="5 0 $BOT $NEW"$'\n'"6 0 $BOT $NEW"
run
red
no io_pr_create

t "AC-021 a fork or another author is not our pull request"
world
newrel
PRS[$VB]="5 1 $BOT $NEW"$'\n'"6 0 someone $NEW"
run
green
count io_pr_create 1

t "AC-021 a lost lease is red and opens nothing"
world
newrel
PUSH_RC=1
run
red
no io_pr_create
no "io_gh_dispatch ci.yml"

t "AC-021 a failed pull request list is red and creates nothing"
world
newrel
LIST_RC=1
run
red
no io_pr_create

t "AC-021 PR creation refused: branch kept, checks dispatched, compare URL, red"
world
newrel
CREATE_RC=1
run
red
count "io_branch_push $VB" 1
dispatched_version
[[ $sum == *"https://github.com/$REPO_NAME/compare/main...$VB"* ]] || bad "the step summary lacks the compare URL: $(printf '%q' "$sum")"

# =============================================================================================================
# pin step
# =============================================================================================================
t "AC-021 pin up to date: nothing proposed"
world
run
green
quiet
has "io_registry_digest $TAG12 sudtanj/tailscale"

t "AC-021 published image differs from the pin: the second pull request"
world
stalepin
run
green
has "io_branch_switch $IB"
has "io_branch_push $IB "
count io_pr_create 1
[[ $cl == *"io_pr_create $IB|"*"https://github.com/$REPO_NAME/actions/runs/100"* ]] || bad "the body must link the publish run"
committed c-image-pin "docker.io/sudtanj/tailscale:1.106.7@$DIG"$'\n'
committed c-image-versions.env "$M_ENV"
committed c-image-go.mod "$M_MOD"
has "io_registry_digest $TAG12 sudtanj/tailscale"
has "io_gh_dispatch ci.yml $IB"
count io_gh_dispatch 1
t "AC-032 the pin never takes a digest from the version tag"
got=""
slurp "$fx/c-image-pin" got
[[ $got != *"$POISON"* ]] || bad "the pin holds the digest of the :version tag"
[[ $got =~ ^docker\.io/sudtanj/tailscale:1\.106\.7@sha256:[0-9a-f]{64}$'\n'$ ]] || bad "pin line format: $(printf '%q' "$got")"

t "AC-021 an updated pin pull request is not doubled"
world
stalepin
BSHA[$IB]=$REMOTE_SHA
PRS[$IB]="8 0 $BOT $REMOTE_SHA"
run
green
has "io_branch_push $IB $REMOTE_SHA"
no io_pr_create
t "AC-021 two open pin pull requests are red"
world
stalepin
PRS[$IB]="8 0 $BOT $NEW"$'\n'"9 0 $BOT $NEW"
run
red
no io_pr_create
t "AC-021 pin PR creation refused: compare URL and red"
world
stalepin
CREATE_RC=1
run
red
has "io_gh_dispatch ci.yml $IB"
[[ $sum == *"https://github.com/$REPO_NAME/compare/main...$IB"* ]] || bad "the step summary lacks the compare URL: $(printf '%q' "$sum")"

t "AC-021 both pull requests in one run; the pin keeps the version of main"
world
newrel
stalepin
run
green
count io_pr_create 2
committed c-version-tags $'1.108.0\n'
committed c-version-pin "$M_PIN"
committed c-image-pin "docker.io/sudtanj/tailscale:1.106.7@$DIG"$'\n'
committed c-image-tags "$M_TAGS"
count io_branch_push 2

t "AC-032 the newest successful push or dispatch run with a record for this version wins"
world
stalepin
RUNS="300 push completed failure $RUNSHA
299 pull_request completed success $RUNSHA
298 workflow_dispatch in_progress - $RUNSHA
297 push completed success $OTHER
296 schedule completed success $RUNSHA
295 push completed success $OTHER
294 workflow_dispatch completed success $RUNSHA
293 push completed success $RUNSHA"
REC=([300]="$(rec 1.106.7 "$DIG2" "$RUNSHA")" [299]="$(rec 1.106.7 "$DIG2" "$RUNSHA")"
	[298]="$(rec 1.106.7 "$DIG2" "$RUNSHA")" [297]="$(rec 1.104.0 "$DIG2" "$OTHER")" [296]="$(rec 1.106.7 "$DIG2" "$RUNSHA")"
	[294]="$(rec 1.106.7 "$DIG" "$RUNSHA")" [293]="$(rec 1.106.7 "$DIG2" "$RUNSHA")")
run
green
committed c-image-pin "docker.io/sudtanj/tailscale:1.106.7@$DIG"$'\n'
[[ $cl == *"actions/runs/294"* ]] || bad "the body must link run 294"

t "AC-032 the recorded and the registry digest disagree: no pin, red"
world
stalepin
SHA_DIG=$DIG2
run
red
nothing_pushed
no io_branch_commit

t "AC-032 a registry error on the sha- tag is red, no pin"
world
stalepin
SHA_RC=1
run
red
nothing_pushed
t "AC-032 a registry error on the version tag is red, no pin"
world
stalepin
VTAG_RC=1
run
red
nothing_pushed
t "AC-032 a failed run list is red, no pin"
world
stalepin
RUNS_RC=1
run
red
nothing_pushed
t "AC-032 a failed artifact read is red, no pin"
world
stalepin
RECORD_RC=1
run
red
nothing_pushed

t "AC-032 a record that names another commit than its run is not used"
world
stalepin
REC[100]="$(rec 1.106.7 "$DIG" "$OTHER")"
run
green
nothing_pushed
no "io_registry_digest sha-"

t "AC-021 an expired record of a published, pinned version dispatches nothing"
world
REC=()
run
green
quiet
t "AC-021 a pin of this version but no published tag still dispatches the publish"
world
REC=()
VTAG_RC=4
run
green
dispatched_publish

t "AC-021 a branch that already holds this tree is not pushed or dispatched again"
for step in newrel stalepin; do
	world
	$step
	b=$VB
	[[ $step == stalepin ]] && b=$IB
	BSHA[$b]=$REMOTE_SHA RTREE=new-tree PRS[$b]="5 0 $BOT $REMOTE_SHA"
	run
	green
	no io_branch_push
	no io_pr_create
	no io_gh_dispatch
done
t "AC-021 the same tree without a pull request still opens one"
world
newrel
BSHA[$VB]=$REMOTE_SHA RTREE=new-tree
run
green
no io_branch_push
count io_pr_create 1

t "AC-021 a refused create keeps the open same-repository pull request and stays green"
world
newrel
CREATE_RC=1
PRS[$VB]="6 0 someone $NEW"
run
green
dispatched_version
t "AC-021 a refused create with only a fork pull request is red"
world
newrel
CREATE_RC=1
PRS[$VB]="6 1 someone $NEW"
run
red

# step 7: version tag 404, artifact missing, sha- tag 404
missing_case() { # name, the variables are already set by the caller
	t "AC-021 $1: no pin, the publish is dispatched on main"
	run
	green
	nothing_pushed
	dispatched_publish
}
world
stalepin
VTAG_RC=4
missing_case "version tag 404"
world
stalepin
SHA_RC=4
missing_case "sha- tag of the record 404"
world
stalepin
REC=()
missing_case "artifact missing"
world
stalepin
RUNS=""
missing_case "no publish run at all"
world
stalepin
REC[100]="$(rec 1.104.0 "$DIG" "$RUNSHA")"
missing_case "only a record for another version"

for r in "" "1.106.7" "1.106.7 $DIG" "1.106.7 ${DIG#sha256:} $RUNSHA" "1.106.7 sha256:abc $RUNSHA" "1.106.7 ${DIG};>pwned $RUNSHA" \
	"1.106.7 $DIG $RUNSHA extra" "1.106.7 $DIG \$(>pwned)" "1.106.7 $DIG ${RUNSHA:0:11}" "1.106.7 $DIG $RUNSHA"$'\n'"1.106.7 $DIG2 $RUNSHA"; do
	t "AC-032 malformed record $(printf '%q' "$r") is never pinned"
	world
	stalepin
	REC[100]=$r
	run
	((rc == 0 || rc == 1)) || bad "exit $rc"
	nothing_pushed
	no "io_registry_digest sha-"
	[[ ! -e pwned ]] || bad "record text was evaluated"
done

for how in "VTAG_RC=4" "record"; do
	setup() {
		world
		stalepin
		if [[ $how == record ]]; then REC=(); else VTAG_RC=4; fi
	}
	t "AC-021 still missing ($how) after a finished dispatch on this head: second run is red"
	for concl in success failure; do
		setup
		RUNS="201 workflow_dispatch completed $concl $MAIN docker images tailscale"$'\n'"100 push completed success $RUNSHA"
		run
		red
		nothing_pushed
	done
	for title in "docker images feiyi" "docker images all" "docker images tailscale-x"; do
		t "AC-021 a finished dispatch titled $title is not ours ($how)"
		setup
		RUNS="201 workflow_dispatch completed success $MAIN $title"
		run
		green
		dispatched_publish
	done
	t "AC-021 a finished dispatch on another head does not turn the run red ($how)"
	setup
	RUNS="201 workflow_dispatch completed success $OTHER docker images tailscale"
	run
	green
	dispatched_publish
	t "AC-021 a finished push run on this head is not an earlier dispatch ($how)"
	setup
	RUNS="201 push completed failure $MAIN"
	run
	green
	dispatched_publish
	t "AC-021 a dispatch still running on this head is not red ($how)"
	setup
	RUNS="201 workflow_dispatch in_progress - $MAIN"
	run
	green
done

t "AC-021 the image workflow titles a dispatch with the image it asked for"
slurp .github/workflows/docker-images.yml got
[[ $got == *"format('docker images {0}', inputs.image || 'all')"* ]] || bad "docker-images.yml needs that run-name"

t "plan S3 without the pin file the pin step does nothing"
world
PINFILE=$fx/no-such-pin
run
green
quiet
no io_image_runs
no io_image_record
t "plan S3 without the pin file the version pull request still opens"
world
newrel
PINFILE=$fx/no-such-pin
run
green
count io_pr_create 1
no "io_branch_push $IB"
[[ ! -e $fx/no-such-pin ]] || bad "the job must not create the pin file"

# =============================================================================================================
# failure branches
# =============================================================================================================
t "plan S3 step 3: go get starts from the module line and upstream's go line only, with an empty go.sum"
world
newrel
UPMOD=$'module tailscale.com\n\ngo 1.27.3\n\nrequire x.example/y v1.0.0'
run
green
slurp "$fx/start-mod" got
[[ $got == $'module github.com/sudtanj/infrastructure/docker-images/tailscale\n\ngo 1.27.3\n' ]] || bad "starting go.mod is $(printf '%q' "$got")"
slurp "$fx/start-sum" got
[[ -z $got ]] || bad "starting go.sum is $(printf '%q' "$got")"

t "AC-021 a two-part go line means patch 0, and the starting go.mod keeps upstream's spelling"
world
UPMOD=$'module tailscale.com\n\ngo 1.28'
GOVERS=$'1.27.9\n1.28.0'
run
green
has "io_golang_digest 1.28.0"
slurp "$fx/start-mod" got
[[ $got == *$'\ngo 1.28\n' ]] || bad "starting go.mod is $(printf '%q' "$got")"

for f in M_TAGS M_MOD M_SUM; do
	t "AC-021 only $f differs from what the pinned version yields: a pull request"
	world
	if [[ $f == M_MOD ]]; then M_MOD=$(mk_mod 1.1.1)$'\n'; else printf -v "$f" '%s' $'1.1.1\n'; fi
	run
	green
	count "io_branch_push $VB" 1
done

t "AC-021 a failed version step still runs the pin step, and a failed pin step alone is red"
world
stalepin
CREATE_RC=0 GG_RC=1
run
red
has "io_gh_dispatch ci.yml $IB"
world
stalepin
RUNS_RC=1
run
red

for how in 'printf "GO_VERSION=1\n" >"$tree/versions.env"' 'printf "TAILSCALE_VERSION=1.106.7;x\n" >"$tree/versions.env"' \
	'printf "go 1.27.4\n" >"$tree/go.mod"'; do
	t "AC-021 broken file on main ($how) is red and runs no go get"
	world
	newrel
	BREAK=$how
	run
	red
	no io_go_get
	nothing_pushed
done

t "AC-021 go get leaving an empty go.sum is red"
world
newrel
GG_NOSUM=1
run
red
nothing_pushed

t "AC-021 no changed path after writing the files is red"
world
newrel
PATHS_NONE=1
run
red
no io_branch_commit
nothing_pushed

# the last is owned by the version branch, not by the pin branch
for p in docker-images/tailscale/go tailscale/tags docker-images/tailscale/versions.env; do
	t "invariant 11 the pin branch refuses the extra path $p"
	world
	stalepin
	PATHS_EXTRA=$p
	run
	red
	no io_branch_commit
	nothing_pushed
done
t "invariant 11 a substring of an owned path is not an owned path"
world
newrel
PATHS_EXTRA=docker-images/tailscale/go
run
red
nothing_pushed

for v in SWITCH_RC COMMIT_RC BSHA_RC; do
	for step in newrel stalepin; do
		t "AC-021 $v fails ($step): red, nothing pushed"
		world
		$step
		printf -v "$v" 1
		run
		red
		nothing_pushed
	done
done

for d in "ci.yml $VB" "docker-images.yml $VB"; do
	t "AC-021 a failed dispatch ($d) is red"
	world
	newrel
	DISPATCH_FAIL=$d
	run
	red
done
t "AC-021 a failed dispatch of the pin checks is red"
world
stalepin
DISPATCH_FAIL="ci.yml $IB"
run
red
t "AC-021 a failed publish dispatch on main is red"
world
stalepin
VTAG_RC=4
DISPATCH_FAIL="docker-images.yml main"
run
red

t "AC-021 an author that only starts like the bot is not our pull request"
world
newrel
PRS[$VB]="5 0 ${BOT}-x $NEW"
run
green
count io_pr_create 1

for r in "100 push completed failure $RUNSHA" "100 schedule completed success $RUNSHA" "100 push completed cancelled $RUNSHA"; do
	t "AC-032 the run '${r% *}' is never a source of the pin"
	world
	stalepin
	RUNS=$r
	run
	green
	no io_image_record
	nothing_pushed
done

# --- the real io_image_record, gh replaced -------------------------------------------------------------------
rec_real() ( # COUNT_OUTPUT|fail [download rc]
	count_out=$1 dl=${2:-0}
	io_gh() {
		printf 'gh %s\n' "$*" >>"$calls"
		if [[ $1 == api ]]; then
			[[ $count_out != fail ]] && printf '%s\n' "$count_out"
		else
			((dl == 0)) && printf 'the record\n' >"${!#}/tailscale-digest"
		fi
	}
	mktemp() { printf '%s\n' "$scratch"; }
	rm() { :; }
	REPO=$REPO_NAME
	eval "$real_record"
	io_image_record 42
)
t "AC-032 io_image_record: no live artifact is exit 4, without a download"
: >"$calls"
rec_real 0 >/dev/null 2>&1
rc=$?
slurp "$calls" got
((rc == 4)) || bad "exit $rc, want 4"
[[ $got == *"actions/runs/42/artifacts"* && $got == *tailscale-digest* && $got == *".expired | not"* && $got != *"run download"* ]] || bad "calls: $got"
t "AC-032 io_image_record: prints the record of the named artifact of that run"
: >"$calls"
out=$(rec_real 1)
rc=$?
slurp "$calls" got
[[ $rc == 0 && $out == 'the record' ]] || bad "exit $rc, printed $(printf '%q' "$out")"
[[ $got == *"gh run download 42 --repo $REPO_NAME --name tailscale-digest --dir $scratch"* ]] || bad "calls: $got"
t "AC-032 io_image_record: an API or download failure is exit 1, not 4"
rec_real fail >/dev/null 2>&1
rc=$?
((rc == 1)) || bad "API failure: exit $rc"
: >"$scratch/tailscale-digest"
rec_real 1 1 >/dev/null 2>&1
rc=$?
((rc == 1)) || bad "download failure: exit $rc"

# =============================================================================================================
# simulation: the workflow's run block starts the real script as a process with the job's environment (no
# TAILSCALE_DIR or PIN_FILE). git, gh, docker, curl and jq are exported functions that record their arguments, so
# every real io_* wrapper runs.
# =============================================================================================================
root=$PWD
repo=$root/tests/fixtures/tailscale-bump/repo
e2e_log=$fx/e2e.log
block="" found=0 in_run=0
while IFS= read -r line; do
	if ((in_run)); then
		[[ $line == '          '* ]] || break
		block+="${line:10}"$'\n'
	elif [[ $line == '      - name: Propose the bumps' ]]; then
		found=1
	elif ((found)) && [[ $line == '        run: |' ]]; then
		in_run=1
	fi
done <"$workflow"
t "sim: the run block of the workflow"
[[ $block == $'mkdir -p "$WORK"\nscripts/ci/tailscale-bump.sh\n' ]] || bad "unexpected run block: $(printf '%q' "$block")"

e2e_main() {
	printf '%s' "$M_ENV" >"$repo/docker-images/tailscale/versions.env"
	printf '%s' "$M_MOD" >"$repo/docker-images/tailscale/go.mod"
	printf '%s' "$M_SUM" >"$repo/docker-images/tailscale/go.sum"
	printf '%s' "$M_TAGS" >"$repo/docker-images/tailscale/tags"
	printf '%s' "$M_PIN" >"$repo/scripts/opi/tailscale.image"
}
e2e() ( # CURL_FAIL names a URL part whose fetch fails
	say() { printf '%s\n' "$*" >>"$e2e_log"; }
	mkdir() { say "mkdir $*"; }
	timeout() {
		say "timeout $1 $2"
		shift
		"$@"
	}
	mktemp() { printf '%s\n' "$scratch"; }
	rm() { :; }
	jq() {
		local x
		while IFS= read -r x; do :; done
		case $2 in
		'.token // empty') echo tok ;;
		'.[] | select(.stable) | .version | ltrimstr("go")') printf '1.27.4\n1.27.6\n' ;;
		*) say "jq unexpected $*" ;;
		esac
	}
	curl() {
		local url=${!#}
		say "curl $url"
		[[ -z $CURL_FAIL || $url != *"$CURL_FAIL"* ]] || return 22
		case $url in
		https://proxy.golang.org/tailscale.com/@v/v1.108.0.mod) printf 'module tailscale.com\n\ngo 1.27.4\n' ;;
		https://registry-1.docker.io/v2/sudtanj/tailscale/manifests/*) printf '200 %s' "$DIG" ;;
		*) echo '{}' ;;
		esac
	}
	docker() {
		say "docker $*"
		if [[ $1 == buildx ]]; then
			if [[ $4 == golang:* ]]; then echo "sha256:$GOH"; else echo "sha256:$DLH"; fi
			return
		fi
		local a src="" m=""
		for a; do [[ $a == *:/src ]] && src=${a%:/src}; done
		IFS= read -r -d '' m <"$src/go.mod"
		printf '%srequire tailscale.com v1.108.0 // indirect\n' "$m" >"$src/go.mod"
		mk_sum 1.108.0 >"$src/go.sum"
	}
	gh() {
		say "gh[${GH_TOKEN-unset}] $*"
		case "$1 $2" in
		"api repos/tailscale/tailscale/releases/latest") echo '0 0 v1.108.0' ;;
		"api repos/$REPO/actions/workflows/docker-images.yml/runs"*) echo "100 push completed success $RUNSHA" ;;
		"api repos/$REPO/actions/runs/100/artifacts"*) echo 1 ;;
		"run download") rec 1.106.7 "$DIG" "$RUNSHA" >"${!#}/tailscale-digest" ;;
		esac
	}
	git() {
		if [[ $1 == diff ]]; then
			[[ $* == 'diff --name-only --no-renames main' ]] || return 2
			local f branch=""
			IFS= read -r -d '' branch <"$fx/branch"
			if [[ $branch == "$IB" ]]; then
				echo scripts/opi/tailscale.image
			else
				for f in versions.env go.mod go.sum tags; do echo "docker-images/tailscale/$f"; done
			fi
			return 0
		fi
		say "git $*"
		[[ $1 != "$GIT_FAIL" ]] || return 128
		[[ $1 != ls-remote || -z $REMOTE ]] || printf '%s\trefs/heads/x\n' "$REMOTE"
		[[ $1 != rev-parse ]] || echo same-tree
		if [[ $1 == switch ]]; then
			e2e_main
			printf '%s' "$5" >"$fx/branch"
		fi
	}
	export -f say mkdir timeout mktemp rm jq curl docker gh git e2e_main mk_sum rec
	export e2e_log fx repo scratch CURL_FAIL GIT_FAIL REMOTE DIG GOH DLH RUNSHA IB M_ENV M_MOD M_SUM M_TAGS M_PIN
	unset TAILSCALE_DIR PIN_FILE
	export GH_TOKEN=job-token REPO=$REPO_NAME WORK=$scratch GITHUB_SHA=$MAIN GITHUB_STEP_SUMMARY=$summary
	cd "$repo" || exit 9
	PATH=
	"$BASH" -e -c "${block/scripts\/ci\/tailscale-bump.sh/\"\$BASH\" \'$root/$script\'}"
)
e2e_run() {
	: >"$e2e_log"
	: >"$fx/branch"
	: >"$summary"
	: >"$scratch/go.mod"
	: >"$scratch/go.sum"
	: >"$scratch/tailscale-digest"
	e2e_main
	e2e >"$outf" 2>"$errf"
	rc=$?
	slurp "$outf" sout
	slurp "$errf" serr
	slurp "$e2e_log" cl
}

t "sim: a new release and a stale pin, both proposed through the real wrappers"
world
stalepin
CURL_FAIL="" GIT_FAIL="" REMOTE=""
e2e_run
green
# gh runs these --jq programs itself, so the fake cannot evaluate them: pin their text
q='\(if .isDraft then 1 else 0 end)'
q=${q/isDraft/draft}
has "gh[job-token] api repos/tailscale/tailscale/releases/latest --jq \"$q \\(if .prerelease then 1 else 0 end) \\(.tag_name)\""
has "gh[job-token] pr list --repo $REPO_NAME --head $VB --state open --json number,isCrossRepository,author,headRefOid --jq .[] | \"\\(.number) \\(if .isCrossRepository then 1 else 0 end) \\(.author.login) \\(.headRefOid)\""
has "gh[job-token] api repos/$REPO_NAME/actions/workflows/docker-images.yml/runs?branch=main&per_page=100 --jq .workflow_runs[] | \"\\(.id) \\(.event) \\(.status) \\(.conclusion // \"-\") \\(.head_sha) \\(.display_title)\""
[[ -z $serr ]] || bad "stderr: $serr"
has "mkdir -p $scratch"
has "timeout 600 docker"
has "docker run --rm --cap-drop ALL --security-opt no-new-privileges --user $UID:${GROUPS[0]} -v $scratch:/src -w /src -e HOME=/tmp -e CGO_ENABLED=0 -e GOTOOLCHAIN=local -e GOPROXY=https://proxy.golang.org -e GOSUMDB=sum.golang.org golang:1.27.6-alpine@sha256:$GOH go get -tool tailscale.com/cmd/tailscaled@v1.108.0 tailscale.com/cmd/featuretags@v1.108.0"
has "docker buildx imagetools inspect golang:1.27.6-alpine --format {{.Manifest.Digest}}"
has "docker buildx imagetools inspect gcr.io/distroless/static-debian13 --format {{.Manifest.Digest}}"
has "curl https://go.dev/dl/?mode=json"
for b in "$VB" "$IB"; do
	has "git switch --quiet --discard-changes -C $b main"
	has "git ls-remote origin refs/heads/$b"
	has "git push --quiet --force-with-lease=$b: origin HEAD:refs/heads/$b"
	[[ $cl == *"gh[job-token] pr list --repo $REPO_NAME --head $b --state open --json number,isCrossRepository,author,headRefOid"* ]] || bad "no pr list of $b"
	[[ $cl == *"gh[job-token] pr create --repo $REPO_NAME --base main --head $b --title tailscale: "* ]] || bad "no pr create of $b"
	has "gh[job-token] workflow run ci.yml --repo $REPO_NAME --ref $b"
done
has "gh[job-token] workflow run docker-images.yml --repo $REPO_NAME --ref $VB -f image=tailscale"
has "git -c user.name=github-actions[bot] -c user.email=41898282+github-actions[bot]@users.noreply.github.com commit --quiet --all --message tailscale: bump pins for 1.108.0"
[[ $cl == *"runs?branch=main&per_page=100"* ]] || bad "the run list is not limited to main"
has "curl https://registry-1.docker.io/v2/sudtanj/tailscale/manifests/sha-${RUNSHA:0:12}"
slurp "$repo/scripts/opi/tailscale.image" got
[[ $got == "docker.io/sudtanj/tailscale:1.106.7@$DIG"$'\n' ]] || bad "pin file: $(printf '%q' "$got")"
[[ $cl != *"jq unexpected"* && $cl != *" merge"* ]] || bad "unexpected call: $cl"

for u in go.dev proxy.golang.org; do
	t "sim: a failed fetch from $u is red and pushes only the pin"
	world
	stalepin
	CURL_FAIL=$u
	e2e_run
	red
	[[ $cl != *"refs/heads/$VB"* && $cl == *"git push"*"refs/heads/$IB"* ]] || bad "want the pin pushed and no version branch: $cl"
done

t "sim: branches that already hold the tree are left alone"
world
stalepin
CURL_FAIL="" GIT_FAIL="" REMOTE=$REMOTE_SHA
e2e_run
green
[[ $cl == *"git rev-parse --verify --quiet $REMOTE_SHA^{tree}"* && $cl != *"git push"* && $cl != *"workflow run"* ]] || bad "pushed or dispatched an unchanged tree: $cl"
REMOTE=""

t "sim: a failed git ls-remote is red, not read as a missing branch"
world
CURL_FAIL="" GIT_FAIL=ls-remote
e2e_run
red
[[ $cl == *"git ls-remote"* && $cl != *"git push"* ]] || bad "pushed without a lease value: $cl"

((fail)) && exit 1
echo "ok tailscale-bump"
