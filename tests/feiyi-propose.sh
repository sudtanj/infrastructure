#!/usr/bin/bash
# Table of cases for scripts/ci/feiyi-propose.sh and scripts/ci/feiyi-backstop.sh (specs/007-feiyi-image, plan D2,
# D4 and Tests; ACs 008, 009, 014, 015, 019, 021 and the security finding H-1; invariants 5 and 9).
# It sources the real scripts, replaces every io_*
# wrapper of scripts/ci/feiyi-io.sh with a stub that prints the pre-filtered lines the real wrapper returns and
# records its calls, and compares the call log, stdout and the exit code. No network, no git, no gh, no jq:
# bash builtins only, every run is made with PATH empty. The wrappers themselves are proven by the first live run
# (plan R6); the rows that read wrapper TEXT (the Accept list, the lease and the refspec, the merge flags) read it
# with declare -f from the real feiyi-io.sh before the stubs replace it.
#
# INTERFACE the engineer must provide (the plan fixes the flow; "decided here" fixes names the plan left open)
#
# Wrappers in scripts/ci/feiyi-io.sh (functions; the tests stub exactly these names and arguments)
#   io_now                          epoch seconds
#   io_sleep SECONDS                sleeps (dilu-runner has no sleep); decided here
#   io_git_remote_sha               SHA of refs/heads/bot/feiyi-versions on the remote, or nothing
#   io_git_switch_branch            git switch -C bot/feiyi-versions from main
#   io_git_changed_paths            one path per line: git diff --name-only main after the files were written
#   io_git_commit                   commits as github-actions[bot]
#   io_git_head_sha                 prints git rev-parse HEAD
#   io_git_tree_of REV              prints the tree id of REV, exit 1 when unknown
#   io_git_push LEASE               pushes with --force-with-lease=bot/feiyi-versions:LEASE and the refspec
#                                   HEAD:refs/heads/bot/feiyi-versions; LEASE is the remote SHA or empty
#   io_gh_pr_list                   lines "<number> <cross 0/1> <author login> <headRefOid>"
#   io_gh_pr_create OWNER TITLE BODY  creates the pull request assigned to OWNER; its output is ignored
#   io_gh_pr_files N                one path per line
#   io_gh_required_checks           lines "<context> <integration id or ->"
#   io_gh_pr_merge_auto N SHA       gh pr merge N --auto --squash --match-head-commit SHA
#   io_gh_check_runs SHA            lines "<name> <status> <conclusion or ->"
#   io_gh_dispatch WORKFLOW REF [KEY=VALUE]   gh workflow run WORKFLOW --ref REF [-f KEY=VALUE]
#   io_registry_status TAG          the HTTP status of a manifest HEAD (3 digits); exit 0 whenever a status was read
#   io_gh_runs SINCE                lines "<event> <status> <created epoch>" of docker-images.yml on main, events
#                                   workflow_dispatch and push, created at or after SINCE (epoch)
#   A wrapper that fails exits non-zero.
#
# scripts/ci/feiyi-propose.sh (755; sources feiyi-io.sh; sourced: defines functions, runs nothing; executed: runs
#   propose_main)
#   Variables read at call time: REPO, OWNER, AUTOMERGE, OUT (folder holding the candidate versions.env and tags),
#   FEIYI_DIR (the working-tree folder the two files are written to; default docker-images/feiyi). Exit 0 or 1;
#   every failure prints "::error::feiyi-propose: ..." (upstream or API values only through printf %q) and the
#   script goes red at the end or at once as the rows below say. (decided here: propose_main is the entry name.)
#   Order: io_git_remote_sha; io_git_switch_branch; write the two candidate files into FEIYI_DIR; io_git_changed_paths
#   must be exactly docker-images/feiyi/tags and docker-images/feiyi/versions.env in either order, else exit 1 before
#   io_git_commit and io_git_push; io_git_commit; io_git_head_sha. If the remote SHA is non-empty and io_git_tree_of
#   of both are equal: no push and SHA is the remote SHA. Else io_git_push "<remote SHA or empty>"; a failed push
#   is red at once (no PR call). Then io_gh_pr_list: accept a line only when it has exactly four fields, number
#   ^[0-9]+$, cross 0, author app/github-actions, headRefOid == SHA; others give a ::warning:: and are ignored. None
#   accepted: io_gh_pr_create "$OWNER" "feiyi: bump pins" BODY (BODY names every new value), then up to 3 more reads
#   of io_gh_pr_list, each preceded by io_sleep 5; still none: red. More than one accepted: red. io_gh_pr_files N must
#   be the two paths, else red and nothing further. io_gh_required_checks is read and logged on every run; it passes
#   when each of test, build and scope appears with integration id 15368. Auto-merge only when AUTOMERGE is exactly
#   true: ruleset passes: io_gh_pr_merge_auto N SHA; ruleset fails: no merge, ::error:: naming each missing check,
#   red. AUTOMERGE anything else: no merge and the run is not red because of the ruleset. (decided here) A failed
#   merge call is red and names "Allow auto-merge". Then io_gh_check_runs SHA: a check is satisfied when one of its
#   lines is queued, in_progress, or completed with conclusion success; when test, build and scope are all
#   satisfied dispatch nothing, else io_gh_dispatch ci.yml bot/feiyi-versions and io_gh_dispatch docker-images.yml
#   bot/feiyi-versions image=feiyi (both are tried; a failure of either is red). The merge call comes before the
#   dispatch calls.
#
# scripts/ci/feiyi-backstop.sh (755; sourced: functions only; executed: backstop_main)
#   Variables: TAGS_FILE (default docker-images/feiyi/tags). Order: read and validate TAGS_FILE (unreadable or
#   invalid: exit 1, no wrapper call); io_now once; for each tag but latest, in file order, io_registry_status:
#   200 present, 404 missing, anything else or a failed wrapper is red (carry on, that tag is not missing). No tag
#   missing: done. A tag missing: io_gh_runs "<now - 36*3600>"; lines older than that are ignored by the script too.
#   A failed io_gh_runs is red with no dispatch. A run with status queued or in_progress: do nothing (no dispatch,
#   no red). Else a completed workflow_dispatch run in the window: io_gh_dispatch docker-images.yml main image=feiyi
#   and red. Else the same dispatch, green. One dispatch per run however many tags are missing. A failed dispatch is
#   red. Every red result prints one "::error::feiyi-backstop: ..." line saying why. Exit 0 or 1; the later workflow steps run either way
#   (the workflow, not the script, handles that).
#
# Run: bash tests/feiyi-propose.sh.
set -uo pipefail
cd "${0%/*}/.." || exit 1

io_script=scripts/ci/feiyi-io.sh
propose=scripts/ci/feiyi-propose.sh
backstop=scripts/ci/feiyi-backstop.sh
fail=0
cur_ac=AC-000
cur_name=""
t() {
	cur_ac=$1
	cur_name=$2
}
bad() {
	echo "FAIL $cur_ac $cur_name: $*"
	fail=1
}

for f in "$io_script" "$propose" "$backstop"; do
	if [[ ! -f $f ]]; then
		echo "FAIL $f: [missing] the file does not exist yet (007 tasks T010, T012)"
		fail=1
	fi
done
((fail)) && exit 1

fx=$PWD/tests/fixtures/feiyi/work
tree=$PWD/tests/fixtures/feiyi/tree
calls=$fx/p-calls.log
errf=$fx/p-stderr.txt
outf=$fx/p-stdout.txt
ghsum=$fx/p-summary
cnt=$fx/p-counter
trap 'command -v rm >/dev/null && rm -f "$fx"/* "$tree"/versions.env "$tree"/tags' EXIT

# shellcheck source=/dev/null
for f in "$propose" "$backstop"; do
	src_out=$(source "$f" 2>&1) || bad "sourcing $f failed or exited: $src_out"
	[[ -z $src_out ]] || bad "sourcing $f printed: $src_out"
done
# shellcheck source=/dev/null
source "$propose"
# shellcheck source=/dev/null
source "$backstop"
set +e
set -u
for fn in propose_main backstop_main; do
	declare -F "$fn" >/dev/null || bad "the scripts must define the function $fn"
done
wrappers="io_now io_sleep io_git_remote_sha io_git_switch_branch io_git_changed_paths io_git_commit io_git_head_sha io_git_tree_of io_git_push io_gh_pr_list io_gh_pr_create io_gh_pr_files io_gh_required_checks io_gh_pr_merge_auto io_gh_check_runs io_gh_dispatch io_registry_status io_gh_runs io_registry_digest"
for fn in $wrappers; do
	declare -F "$fn" >/dev/null || bad "scripts/ci/feiyi-io.sh must define the wrapper $fn"
done
declare -F propose_main >/dev/null && declare -F backstop_main >/dev/null || exit 1

# wrapper text, read before the stubs replace the functions
txt_push=$(declare -f io_git_push)
txt_merge=$(declare -f io_gh_pr_merge_auto)
txt_reg=$(declare -f io_registry_status)
txt_dispatch=$(declare -f io_gh_dispatch)
txt_sleep=$(declare -f io_sleep)
txt_digest=$(declare -f io_registry_digest)
real_remote_sha=$(declare -f io_git_remote_sha)

H=3600
hx() {
	local s
	printf -v s '%64s' ""
	printf '%s' "${s// /$1}"
}
C0=$(hx c) D0=$(hx d) F0=$(hx f) E0=$(hx e)
S=$(hx c)
S=${S:0:40}
R=$(hx a)
R=${R:0:40}
O=$(hx b)
O=${O:0:40}
TS=$(hx 7)
TR=$(hx 8)
TREE_EQ=$(hx 9)
BRANCH=bot/feiyi-versions
P_ENV=docker-images/feiyi/versions.env
P_TAGS=docker-images/feiyi/tags
BOT=app/github-actions

# the real wrapper, with io_git stubbed: no bot branch yet is an empty success, a failed ls-remote is not
t AC-009 "io_git_remote_sha: missing branch, existing branch, failed ls-remote"
out=$(io_git() { :; } && io_git_remote_sha) && [[ -z $out ]] || bad "a missing branch must print nothing and succeed"
out=$(io_git() { printf '%s\trefs/heads/bot/feiyi-versions\n' "$R"; } && io_git_remote_sha) && [[ $out == "$R" ]] ||
	bad "an existing branch must print its SHA, got $(printf '%q' "$out")"
(io_git() { return 128; } && io_git_remote_sha) && bad "a failed ls-remote must fail"

slurp() {
	local v=""
	IFS= read -r -d '' v <"$1" || true
	printf -v "$2" '%s' "$v"
}
log() { printf '%s\n' "$*" >>"$calls"; }
# call log helpers
cl=""
load_calls() { slurp "$calls" cl; }
has_call() { # exact line
	load_calls
	[[ $'\n'$cl == *$'\n'"$1"$'\n'* ]]
}
n_calls() { # prefix: number of call lines starting with prefix
	local n=0 l
	load_calls
	while IFS= read -r l; do [[ $l == "$1"* ]] && ((n++)); done <<<"$cl"
	printf '%s' "$n"
}
pos_call() { # prefix: line number of the first call starting with prefix, 0 if none
	local n=0 l
	load_calls
	while IFS= read -r l; do
		((n++))
		[[ $l == "$1"* ]] && {
			printf '%s' "$n"
			return
		}
	done <<<"$cl"
	printf '0'
}
before() { # prefix prefix: both called, the first before the second
	local a b
	a=$(pos_call "$1")
	b=$(pos_call "$2")
	((a > 0 && b > a)) || bad "expected a call starting '$1' before one starting '$2' (at $a and $b); calls: $(printf '%q' "$cl")"
}
no_call() { # prefix
	(($(n_calls "$1") == 0)) || bad "no call starting '$1' expected; calls: $(printf '%q' "$cl")"
}

# =============================================================================================================
# feiyi-propose.sh: the stubbed world
# =============================================================================================================
REMOTE="" HEADSHA=$S TREE_HEAD=$TS TREE_REMOTE=$TR PUSH_RC=0 COMMIT_RC=0 SWITCH_RC=0
CHANGED="" PR_FILES="" PRF_RC=0 RULES="" RULES_RC=0 CHECKS="" CHECKS_RC=0 MERGE_RC=0 CREATE_RC=0 LIST_RC=0
declare -A DISP_RC=()
declare -a PRL=()
AUTOMERGE=true

io_now() {
	log "io_now"
	printf '%s\n' "${NOW:-1798000000}"
}
io_sleep() { log "io_sleep $1"; }
io_git_remote_sha() {
	log "io_git_remote_sha"
	[[ -z $REMOTE ]] || printf '%s\n' "$REMOTE"
}
io_git_switch_branch() {
	log "io_git_switch_branch"
	return "$SWITCH_RC"
}
io_git_changed_paths() {
	log "io_git_changed_paths"
	[[ -z $CHANGED ]] || printf '%s\n' "$CHANGED"
}
io_git_commit() {
	log "io_git_commit"
	return "$COMMIT_RC"
}
io_git_head_sha() {
	log "io_git_head_sha"
	printf '%s\n' "$HEADSHA"
}
io_git_tree_of() {
	log "io_git_tree_of $1"
	if [[ $1 == "$HEADSHA" ]]; then
		printf '%s\n' "$TREE_HEAD"
	elif [[ -n $REMOTE && $1 == "$REMOTE" ]]; then
		printf '%s\n' "$TREE_REMOTE"
	else
		return 1
	fi
}
io_git_push() {
	log "io_git_push $1"
	return "$PUSH_RC"
}
io_gh_pr_list() {
	local n=0 i
	log "io_gh_pr_list"
	[[ -f $cnt ]] && read -r n <"$cnt"
	i=$n
	((i >= ${#PRL[@]})) && i=$((${#PRL[@]} - 1))
	printf '%s\n' "$((n + 1))" >"$cnt"
	((${#PRL[@]})) && [[ -n ${PRL[$i]} ]] && printf '%s\n' "${PRL[$i]}"
	return "$LIST_RC"
}
io_gh_pr_create() {
	log "io_gh_pr_create $1|$2|$3"
	return "$CREATE_RC"
}
io_gh_pr_files() {
	log "io_gh_pr_files $1"
	[[ -z $PR_FILES ]] || printf '%s\n' "$PR_FILES"
	return "$PRF_RC"
}
io_gh_required_checks() {
	log "io_gh_required_checks"
	[[ -z $RULES ]] || printf '%s\n' "$RULES"
	return "$RULES_RC"
}
io_gh_pr_merge_auto() {
	log "io_gh_pr_merge_auto $1 $2"
	return "$MERGE_RC"
}
io_gh_check_runs() {
	log "io_gh_check_runs $1"
	[[ -z $CHECKS ]] || printf '%s\n' "$CHECKS"
	return "$CHECKS_RC"
}
io_gh_dispatch() {
	log "io_gh_dispatch $*"
	return "${DISP_RC[$1]:-0}"
}

GOOD_RULES=$'test 15368\nbuild 15368\nscope 15368'
GOOD_FILES=$P_TAGS$'\n'$P_ENV
rc=0 sout="" serr=""
pworld() {
	REMOTE="" HEADSHA=$S TREE_HEAD=$TS TREE_REMOTE=$TR PUSH_RC=0 COMMIT_RC=0 SWITCH_RC=0
	CHANGED=$P_TAGS$'\n'$P_ENV
	PRL=("" "" "" "" "8 0 $BOT $S")
	PR_FILES=$GOOD_FILES PRF_RC=0 RULES=$GOOD_RULES RULES_RC=0 CHECKS="" CHECKS_RC=0
	MERGE_RC=0 CREATE_RC=0 LIST_RC=0
	DISP_RC=()
	AUTOMERGE=true
}
pgo() {
	: >"$calls"
	: >"$ghsum"
	: >"$cnt"
	printf '%s' "$(mk_pins_old)" >"$tree/versions.env"
	printf '%s' "$(mk_tags_old)" >"$tree/tags"
	printf '%s' "$(mk_pins_new)" >"$fx/versions.env"
	printf '%s' "$(mk_tags_new)" >"$fx/tags"
	(
		export REPO=sudtanj/infrastructure OWNER=sudtanj AUTOMERGE OUT=$fx FEIYI_DIR=$tree GITHUB_STEP_SUMMARY=$ghsum
		export LC_ALL=C
		PATH=
		propose_main
	) >"$outf" 2>"$errf"
	rc=$?
	slurp "$outf" sout
	slurp "$errf" serr
	load_calls
}
mk_pins_old() { printf 'CLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_SHA256=%s\nCODEX_VERSION=0.180.0\nCODEX_SHA256=%s\nFEIYI_SHA256=%s\n' "$C0" "$D0" "$F0"; }
mk_tags_old() { printf 'latest\nclaude-2.1.358-codex-0.180.0\nfeiyi-%s\n' "${F0:0:12}"; }
mk_pins_new() { printf 'CLAUDE_CODE_VERSION=2.1.359\nCLAUDE_CODE_SHA256=%s\nCODEX_VERSION=0.180.0\nCODEX_SHA256=%s\nFEIYI_SHA256=%s\n' "$E0" "$D0" "$F0"; }
mk_tags_new() { printf 'latest\nclaude-2.1.359-codex-0.180.0\nfeiyi-%s\n' "${F0:0:12}"; }
green() {
	((rc == 0)) || bad "exit $rc, want 0; stdout: $sout stderr: $serr; calls: $(printf '%q' "$cl")"
	annotations_ok
}
red() { # optional needle for stdout
	((rc == 1)) || bad "exit $rc, want 1; calls: $(printf '%q' "$cl")"
	[[ $sout == *"::error::feiyi-propose: "* ]] || bad "a red run needs an ::error::feiyi-propose: line, got $(printf '%q' "$sout")"
	[[ -z ${1-} || $sout == *"$1"* ]] || bad "stdout must mention $1, got $(printf '%q' "$sout")"
	annotations_ok
}
annotations_ok() {
	local l
	while IFS= read -r l; do
		[[ $l != "::"* || $l == "::error::feiyi-"* || $l == "::warning::feiyi-"* || $l == "::notice::feiyi-"* ]] ||
			bad "an output line starts a workflow command the script did not mean to: $(printf '%q' "$l")"
	done <<<"$sout"
}
no_merge() { no_call "io_gh_pr_merge_auto"; }
merged() { has_call "io_gh_pr_merge_auto $1 $2" || bad "want io_gh_pr_merge_auto $1 $2; calls: $(printf '%q' "$cl")"; }

# --- AC-008: a new branch and a new pull request -------------------------------------------------------------
t AC-008 "new branch, new PR assigned to the owner, checks dispatched, auto-merge on"
pworld
pgo
green
has_call "io_git_push " || bad "first push has an empty lease; calls: $(printf '%q' "$cl")"
(($(n_calls io_gh_pr_create) == 1)) || bad "exactly one PR must be created"
[[ $cl == *"io_gh_pr_create sudtanj|feiyi: bump pins|"* ]] || bad "the PR is assigned to OWNER and titled 'feiyi: bump pins'; calls: $(printf '%q' "$cl")"
[[ $cl == *"2.1.359"* ]] || bad "the PR body must name the new Claude Code version"
merged 8 "$S"
has_call "io_gh_dispatch ci.yml $BRANCH" || bad "ci.yml must be dispatched on the bump branch"
has_call "io_gh_dispatch docker-images.yml $BRANCH image=feiyi" || bad "docker-images.yml must be dispatched with image=feiyi"
before "io_gh_pr_create" "io_gh_pr_merge_auto"
before "io_gh_required_checks" "io_gh_pr_merge_auto"
before "io_gh_pr_merge_auto" "io_gh_dispatch"
before "io_git_push" "io_gh_pr_list"
before "io_git_changed_paths" "io_git_commit"
before "io_git_commit" "io_git_push"
t AC-008 "the candidate files are written into the working tree"
slurp "$tree/versions.env" got
[[ $got == "$(mk_pins_new)"$'\n' || $got == "$(mk_pins_new)" ]] || bad "FEIYI_DIR/versions.env must hold the candidate, got $(printf '%q' "$got")"
slurp "$tree/tags" got
[[ $got == "$(mk_tags_new)"$'\n' || $got == "$(mk_tags_new)" ]] || bad "FEIYI_DIR/tags must hold the candidate, got $(printf '%q' "$got")"
t AC-008 "the PR is read again after create until it shows"
pworld
pgo
(($(n_calls io_gh_pr_list) == 5)) || bad "four reads before create and one after, got $(n_calls io_gh_pr_list)"
(($(n_calls io_sleep) == 4)) || bad "three sleeps before create and one after, got $(n_calls io_sleep)"

# --- AC-009: reruns and the answer changing ---------------------------------------------------------------
t AC-009 "rerun with an unmerged bump: tree equals the remote branch, SHA comes from io_git_remote_sha, existing PR accepted, not red"
pworld
REMOTE=$R TREE_REMOTE=$TS TREE_HEAD=$TS
PRL=("5 0 $BOT $R")
pgo
green
no_call "io_git_push"
no_call "io_gh_pr_create"
merged 5 "$R"
has_call "io_gh_dispatch ci.yml $BRANCH" || bad "no run on the head yet: dispatch"
t AC-009 "rerun, tree equal: the check runs are looked up on the remote SHA, not on the local commit"
has_call "io_gh_check_runs $R" || bad "io_gh_check_runs must receive the remote branch SHA; calls: $(printf '%q' "$cl")"
t AC-009 "the answer differs: the branch is rewritten under a lease on the remote SHA, no second PR"
pworld
REMOTE=$R TREE_REMOTE=$TR TREE_HEAD=$TS
PRL=("5 0 $BOT $S")
pgo
green
has_call "io_git_push $R" || bad "the push must lease the remote SHA $R; calls: $(printf '%q' "$cl")"
no_call "io_gh_pr_create"
merged 5 "$S"
t AC-009 "a stale branch with no open PR is pushed anew under a lease and a PR is created"
pworld
REMOTE=$R TREE_REMOTE=$TR TREE_HEAD=$TS
PRL=("" "" "" "" "9 0 $BOT $S")
pgo
green
has_call "io_git_push $R" || bad "lease on the stale branch SHA"
(($(n_calls io_gh_pr_create) == 1)) || bad "a PR must be created"
merged 9 "$S"
t AC-009 "remote SHA given but its tree cannot be read: treated as different, pushed under a lease"
pworld
REMOTE=$R TREE_REMOTE=$TR TREE_HEAD=$TS
io_git_tree_of() {
	log "io_git_tree_of $1"
	[[ $1 == "$HEADSHA" ]] && printf '%s\n' "$TREE_HEAD" && return 0
	return 1
}
PRL=("5 0 $BOT $S")
pgo
has_call "io_git_push $R" || bad "an unreadable remote tree must lead to a push under the lease; calls: $(printf '%q' "$cl")"
io_git_tree_of() {
	log "io_git_tree_of $1"
	if [[ $1 == "$HEADSHA" ]]; then
		printf '%s\n' "$TREE_HEAD"
	elif [[ -n $REMOTE && $1 == "$REMOTE" ]]; then
		printf '%s\n' "$TREE_REMOTE"
	else
		return 1
	fi
}

# --- AC-015: stray paths abort before the push ------------------------------------------------------------
for bad_set in "$P_TAGS"$'\n'"$P_ENV"$'\n'".github/workflows/ci.yml" "$P_ENV" "$P_TAGS" "" "$P_TAGS"$'\n'"docker-images/feiyi/Dockerfile" \
	"$P_ENV"$'\n'"$P_ENV" "docker-images/feiyi/versions.env2"$'\n'"$P_TAGS" "$P_TAGS"$'\n'"$P_ENV"$'\n'"scripts/ci/feiyi-io.sh" \
	"$P_TAGS"$'\n'"$P_ENV"$'\n'"docker-images/feiyi/../../x"; do
	t AC-015 "changed paths $(printf '%q' "$bad_set"): abort before the commit and the push"
	pworld
	CHANGED=$bad_set
	pgo
	red
	no_call "io_git_commit"
	no_call "io_git_push"
	no_call "io_gh_pr_create"
	no_merge
	no_call "io_gh_dispatch"
done
t AC-015 "the two paths in the other order pass"
pworld
CHANGED=$P_ENV$'\n'$P_TAGS
pgo
green
t AC-015 "a failed git switch ends red before any file is written or pushed"
pworld
SWITCH_RC=1
pgo
red
no_call "io_git_push"
t AC-015 "a failed commit ends red before the push"
pworld
COMMIT_RC=1
pgo
red
no_call "io_git_push"
t AC-015 "a lost lease (push rejected) is red at once: no PR call, no merge, no dispatch"
pworld
REMOTE=$R TREE_REMOTE=$TR
PUSH_RC=1
pgo
red
no_call "io_gh_pr_list"
no_call "io_gh_pr_create"
no_merge
no_call "io_gh_dispatch"
t AC-015 "the push wrapper uses the lease on the bot branch and the explicit refspec (wrapper text)"
[[ $txt_push == *"--force-with-lease=bot/feiyi-versions:"* ]] || bad "io_git_push must use --force-with-lease=bot/feiyi-versions:<sha>"
[[ $txt_push == *"HEAD:refs/heads/bot/feiyi-versions"* ]] || bad "io_git_push must use the refspec HEAD:refs/heads/bot/feiyi-versions"
[[ $txt_push != *" --force "* && $txt_push != *" -f "* && $txt_push != *"+HEAD"* ]] || bad "io_git_push must not force without the lease"
t AC-015 "the merge wrapper passes --auto --squash --match-head-commit (wrapper text)"
[[ $txt_merge == *"--auto"* && $txt_merge == *"--squash"* && $txt_merge == *"--match-head-commit"* ]] || bad "io_gh_pr_merge_auto must pass --auto --squash --match-head-commit"
[[ $txt_merge == *'"$2"'* || $txt_merge == *'$2'* ]] || bad "io_gh_pr_merge_auto must pass its second argument (the SHA) to --match-head-commit"

# --- AC-019 and H-1: foreign pull requests -----------------------------------------------------------------
t AC-019 "H-1: a cross-repository PR with the same head name is ignored, ours is merged"
pworld
PRL=("7 1 $BOT $S" "7 1 $BOT $S"$'\n'"8 0 $BOT $S")
pgo
green
merged 8 "$S"
has_call "io_gh_pr_merge_auto 7 $S" && bad "the cross-repository PR 7 must never be merged"
[[ $sout == *"::warning::feiyi-propose: "* ]] || bad "a rejected PR line needs a ::warning::"
t AC-019 "H-1: only a cross-repository PR exists: it is ignored, a PR is created, then red when only it is visible"
pworld
PRL=("7 1 $BOT $S")
pgo
red
no_merge
(($(n_calls io_gh_pr_create) == 1)) || bad "a PR must be created when no line is accepted"
t AC-019 "H-1: the ignored cross-repository PR is never passed to io_gh_pr_files or dispatch decisions"
has_call "io_gh_pr_files 7" && bad "files of the foreign PR were read"

mk_case() { # name line
	t AC-019 "$1"
	pworld
	PRL=("$2")
	pgo
	red
	no_merge
	has_call "io_gh_pr_files 7" && bad "an ignored PR was read for its files"
}
mk_case "author is the owner" "7 0 sudtanj $S"
mk_case "author is dependabot" "7 0 app/dependabot $S"
mk_case "author github-actions without app/" "7 0 github-actions $S"
mk_case "author github-actions[bot]" "7 0 github-actions[bot] $S"
mk_case "author upper case" "7 0 APP/GITHUB-ACTIONS $S"
mk_case "author look-alike app/github-actions-x" "7 0 app/github-actions-x $S"
mk_case "author empty (three fields)" "7 0 $S"
mk_case "headRefOid is another commit" "7 0 $BOT $O"
mk_case "headRefOid is the remote SHA but not the pushed one" "7 0 $BOT $R"
mk_case "headRefOid short" "7 0 $BOT ${S:0:39}"
mk_case "headRefOid upper case" "7 0 $BOT ${S^^}"
mk_case "number with a letter" "12a 0 $BOT $S"
mk_case "number with a sign" "-3 0 $BOT $S"
mk_case "number empty" " 0 $BOT $S"
mk_case "number is command substitution text" '$(id) 0 '"$BOT $S"
mk_case "number with a semicolon" "12;x 0 $BOT $S"
mk_case "number in hex" "0x1f 0 $BOT $S"
mk_case "number in exponent form" "1e3 0 $BOT $S"
mk_case "cross flag 2" "7 2 $BOT $S"
mk_case "cross flag empty word" "7 x $BOT $S"
mk_case "a fifth field" "7 0 $BOT $S extra"
mk_case "number like a workflow command" "::error::x 0 $BOT $S"
t AC-019 "a numeric number with leading zeros is accepted as a number"
pworld
PRL=("0007 0 $BOT $S")
pgo
green
t AC-019 "two accepted lines: red, no merge, no create"
pworld
PRL=("5 0 $BOT $S"$'\n'"6 0 $BOT $S")
pgo
red
no_merge
no_call "io_gh_pr_create"
t AC-019 "a bad line next to a good one is ignored with a warning, the good one is used"
pworld
PRL=("7 1 $BOT $S"$'\n'"x9 0 $BOT $S"$'\n'"6 0 $BOT $S")
pgo
green
merged 6 "$S"
[[ $sout == *"::warning::"* ]] || bad "warnings expected for the two ignored lines"
t AC-019 "PR never visible: three re-reads before create and three after, five seconds apart, then red"
pworld
PRL=("")
pgo
red
no_merge
(($(n_calls io_sleep) == 6)) || bad "want 3 sleeps before create and 3 after, got $(n_calls io_sleep)"
has_call "io_sleep 5" || bad "each wait is io_sleep 5"
(($(n_calls io_gh_pr_list) == 7)) || bad "want 4 reads before create and 3 after, got $(n_calls io_gh_pr_list)"
t AC-019 "PR visible on the second re-read before create: two sleeps, no create, green"
pworld
PRL=("" "" "8 0 $BOT $S")
pgo
green
(($(n_calls io_sleep) == 2)) || bad "want 2 sleeps, got $(n_calls io_sleep)"
no_call "io_gh_pr_create"
merged 8 "$S"
t AC-019 "a lagging gh pr list (PR shows on the first re-read): no create, so no already-exists failure"
pworld
PRL=("" "8 0 $BOT $S")
CREATE_RC=1
pgo
green
no_call "io_gh_pr_create"
(($(n_calls io_sleep) == 1)) || bad "want 1 sleep, got $(n_calls io_sleep)"
t AC-019 "create fails (already exists) and the PR shows on the last look: green, merged"
pworld
PRL=("" "" "" "" "8 0 $BOT $S")
CREATE_RC=1
pgo
green
(($(n_calls io_gh_pr_create) == 1)) || bad "one create call"
(($(n_calls io_sleep) == 3)) || bad "three sleeps before create, none after a failed create, got $(n_calls io_sleep)"
merged 8 "$S"
t AC-019 "PR visible after create on the second re-read: five sleeps in all"
pworld
PRL=("" "" "" "" "" "8 0 $BOT $S")
pgo
green
(($(n_calls io_sleep) == 5)) || bad "want 3 plus 2 sleeps, got $(n_calls io_sleep)"
t AC-019 "io_gh_pr_list fails: red, no create, no merge"
pworld
LIST_RC=1
PRL=("")
pgo
red
no_merge
t AC-019 "io_gh_pr_create fails: red, no merge"
pworld
CREATE_RC=1
PRL=("")
pgo
red
no_merge
t AC-019 "io_sleep is a wrapper with no real sleep in the script text"
txt=$(<"$propose")
txt=${txt//io_sleep/}
[[ $txt != *sleep* ]] || bad "the script must call io_sleep, not sleep"

# --- AC-019: the two-file list ------------------------------------------------------------------------------
for files in "$P_TAGS"$'\n'"$P_ENV"$'\n'".github/workflows/ci.yml" "$P_ENV" "" "$P_TAGS"$'\n'"docker-images/feiyi/Dockerfile" \
	"$P_ENV"$'\n'"$P_ENV" "$P_TAGS"$'\n'"$P_ENV"$'\n'"$P_ENV"; do
	t AC-019 "PR file list $(printf '%q' "$files"): refused, no auto-merge"
	pworld
	PR_FILES=$files
	pgo
	red
	no_merge
done
t AC-019 "PR file list in the other order is accepted"
pworld
PR_FILES=$P_ENV$'\n'$P_TAGS
pgo
green
merged 8 "$S"
t AC-019 "io_gh_pr_files fails: red, no merge"
pworld
PRF_RC=1
pgo
red
no_merge

# --- AC-021, M-2: the ruleset --------------------------------------------------------------------------------
rules_case() { # name rules want(merge|nomerge) [automerge]
	t AC-021 "$1"
	pworld
	RULES=$2
	[[ -z ${4-} ]] || AUTOMERGE=$4
	pgo
	if [[ $3 == merge ]]; then
		green
		merged 8 "$S"
	else
		no_merge
		[[ ${4-true} != true ]] || red
	fi
	has_call "io_gh_required_checks" || bad "the ruleset must be read on every run"
}
rules_case "all three with 15368" $'test 15368\nbuild 15368\nscope 15368' merge
rules_case "order does not matter" $'scope 15368\ntest 15368\nbuild 15368' merge
rules_case "other checks next to the three are fine" $'lint 15368\ntest 15368\nbuild 15368\nscope 15368\nx -' merge
rules_case "scope missing" $'test 15368\nbuild 15368' nomerge
rules_case "test missing" $'build 15368\nscope 15368' nomerge
rules_case "build missing" $'test 15368\nscope 15368' nomerge
rules_case "no rules at all" "" nomerge
rules_case "scope with another integration id" $'test 15368\nbuild 15368\nscope 99999' nomerge
rules_case "build with no id" $'test 15368\nbuild -\nscope 15368' nomerge
rules_case "test with a longer id" $'test 153680\nbuild 15368\nscope 15368' nomerge
rules_case "test with a shorter id" $'test 1536\nbuild 15368\nscope 15368' nomerge
rules_case "test with a non-numeric id" $'test x15368\nbuild 15368\nscope 15368' nomerge
rules_case "name look-alike (tests)" $'tests 15368\nbuild 15368\nscope 15368' nomerge
rules_case "name look-alike (Scope)" $'test 15368\nbuild 15368\nScope 15368' nomerge
rules_case "name with a trailing field" $'test 15368 x\nbuild 15368\nscope 15368' nomerge
rules_case "one name twice, once with the right id" $'test 99\ntest 15368\nbuild 15368\nscope 15368' merge
t AC-021 "ruleset incomplete: the error names the missing checks and the run is red"
pworld
RULES=$'test 15368\nbuild -'
pgo
red "scope"
[[ $sout == *build* ]] || bad "the error must also name build"
t AC-021 "io_gh_required_checks fails: no auto-merge, red"
pworld
RULES_RC=1
pgo
red
no_merge
t AC-021 "AUTOMERGE unset: the ruleset is still read and logged, no merge, green"
pworld
AUTOMERGE=""
pgo
green
no_merge
has_call "io_gh_required_checks" || bad "the ruleset must be read even with AUTOMERGE unset"
t AC-021 "AUTOMERGE unset and the ruleset incomplete: no merge, not red because of the ruleset (decided here)"
pworld
AUTOMERGE=""
RULES=$'test 15368'
pgo
green
no_merge
for v in false TRUE True 1 yes " true" "true " "true;"; do
	t AC-008 "AUTOMERGE=$(printf '%q' "$v"): no merge call"
	pworld
	AUTOMERGE=$v
	pgo
	no_merge
	has_call "io_gh_required_checks" || bad "the ruleset is read whatever AUTOMERGE says"
done
t AC-008 "AUTOMERGE unset: dispatch still happens"
pworld
AUTOMERGE=""
pgo
has_call "io_gh_dispatch ci.yml $BRANCH" || bad "the checks are dispatched whatever AUTOMERGE says"
t AC-008 "the merge call fails: red, naming the Allow auto-merge setting"
pworld
MERGE_RC=1
pgo
red "auto-merge"
t AC-008 "a failed merge call does not stop the check dispatch"
has_call "io_gh_dispatch ci.yml $BRANCH" || bad "dispatch must still run after a failed merge call"

# --- AC-009: the dispatch decision ------------------------------------------------------------------------
dispatched() { (($(n_calls io_gh_dispatch) == 2)) && has_call "io_gh_dispatch ci.yml $BRANCH" && has_call "io_gh_dispatch docker-images.yml $BRANCH image=feiyi"; }
disp_case() { # name checks want(dispatch|skip)
	t AC-009 "$1"
	pworld
	CHECKS=$2
	pgo
	green
	has_call "io_gh_check_runs $S" || bad "io_gh_check_runs must receive the pushed SHA"
	if [[ $3 == dispatch ]]; then
		dispatched || bad "both workflows must be dispatched once; calls: $(printf '%q' "$cl")"
	else
		no_call "io_gh_dispatch"
	fi
}
disp_case "all three queued: skip" $'test queued -\nbuild queued -\nscope queued -' skip
disp_case "all three in progress: skip" $'test in_progress -\nbuild in_progress -\nscope in_progress -' skip
disp_case "all three green: skip" $'test completed success\nbuild completed success\nscope completed success' skip
disp_case "a mix of queued, running and green: skip" $'test queued -\nbuild in_progress -\nscope completed success' skip
disp_case "no run at all: dispatch" "" dispatch
disp_case "scope missing: dispatch" $'test completed success\nbuild completed success' dispatch
disp_case "build failed: dispatch" $'test completed success\nbuild completed failure\nscope completed success' dispatch
disp_case "test cancelled: dispatch" $'test completed cancelled\nbuild completed success\nscope completed success' dispatch
disp_case "scope timed out: dispatch" $'test completed success\nbuild completed success\nscope completed timed_out' dispatch
disp_case "build skipped is not success: dispatch" $'test completed success\nbuild completed skipped\nscope completed success' dispatch
disp_case "build neutral is not success: dispatch" $'test completed success\nbuild completed neutral\nscope completed success' dispatch
disp_case "a name look-alike does not count (tests)" $'tests completed success\nbuild completed success\nscope completed success' dispatch
disp_case "red then green on one SHA: the green one wins, skip" $'build completed failure\nbuild completed success\ntest completed success\nscope completed success' skip
disp_case "green then red on one SHA: still satisfied, skip" $'build completed success\nbuild completed failure\ntest completed success\nscope completed success' skip
disp_case "failed then queued: skip" $'build completed failure\nbuild queued -\ntest completed success\nscope completed success' skip
disp_case "other check names are ignored" $'lint completed failure\ntest completed success\nbuild completed success\nscope completed success' skip
t AC-009 "red-then-green across two runs on one SHA: dispatch first, then skip"
pworld
CHECKS=$'test completed success\nbuild completed failure\nscope completed success'
pgo
dispatched || bad "first run must dispatch"
CHECKS=$'test completed success\nbuild completed failure\nscope completed success\nbuild completed success'
pgo
no_call "io_gh_dispatch"
t AC-009 "io_gh_check_runs fails: red, and no dispatch is guessed"
pworld
CHECKS_RC=1
pgo
red
t AC-009 "dispatch of ci.yml fails: red, docker-images.yml is still tried"
pworld
DISP_RC[ci.yml]=1
pgo
red
has_call "io_gh_dispatch docker-images.yml $BRANCH image=feiyi" || bad "the second workflow must still be dispatched"
t AC-009 "dispatch of docker-images.yml fails: red"
pworld
DISP_RC[docker-images.yml]=1
pgo
red
t AC-009 "the dispatch wrapper names the workflow and ref (wrapper text)"
[[ $txt_dispatch == *"workflow run"* && $txt_dispatch == *"--ref"* ]] || bad "io_gh_dispatch must run gh workflow run --ref"
t AC-009 "io_sleep is a real sleep (wrapper text, not exercised here)"
[[ $txt_sleep == *sleep* ]] || bad "io_sleep must sleep"

# --- invariant 9: the dispatch decision is a function of check status only (216 combinations) ----------------
t AC-009 "invariant 9: dispatch iff one of test, build, scope is not queued, running or green (all 216 combinations)"
states=("" "queued -" "in_progress -" "completed success" "completed failure" "completed cancelled")
for a in 0 1 2 3 4 5; do for b in 0 1 2 3 4 5; do for c in 0 1 2 3 4 5; do
	pworld
	CHECKS=""
	sat=1
	i=0
	for k in "$a" "$b" "$c"; do
		nm=(test build scope)
		nm=${nm[$i]}
		((i++))
		[[ -z ${states[$k]} ]] || CHECKS+="$nm ${states[$k]}"$'\n'
		((k >= 1 && k <= 3)) || sat=0
	done
	CHECKS=${CHECKS%$'\n'}
	pgo
	if ((sat)); then
		(($(n_calls io_gh_dispatch) == 0)) || { bad "combination $a$b$c: all satisfied but dispatched; checks $(printf '%q' "$CHECKS")"; break 3; }
	else
		(($(n_calls io_gh_dispatch) == 2)) || { bad "combination $a$b$c: not satisfied but dispatch count was $(n_calls io_gh_dispatch); checks $(printf '%q' "$CHECKS")"; break 3; }
	fi
done; done; done

# --- invariant 5: merge only for the one fully checked PR (randomised sweep) ------------------------------------
t AC-019 "invariant 5: io_gh_pr_merge_auto only for one accepted line with the two files and the ruleset and AUTOMERGE=true"
RANDOM=20261228
nums=(8 x8 "8;" "")
authors=("$BOT" sudtanj "github-actions[bot]")
for ((iter = 0; iter < 160; iter++)); do
	pworld
	num=${nums[$((RANDOM % 4))]}
	cross=$((RANDOM % 2))
	au=${authors[$((RANDOM % 3))]}
	oid=$S
	((RANDOM % 4 == 0)) && oid=$O
	line="$num $cross $au $oid"
	ok_line=0
	[[ $num == 8 && $cross == 0 && $au == "$BOT" && $oid == "$S" ]] && ok_line=1
	files_ok=1
	((RANDOM % 3 == 0)) && { PR_FILES=$GOOD_FILES$'\n'extra; files_ok=0; }
	rules_ok=1
	((RANDOM % 3 == 0)) && { RULES=$'test 15368\nbuild 15368\nscope 1'; rules_ok=0; }
	am=true
	((RANDOM % 4 == 0)) && am=false
	AUTOMERGE=$am
	PRL=("$line" "$line")
	pgo
	want=0
	((ok_line && files_ok && rules_ok)) && [[ $am == true ]] && want=1
	got=$(n_calls io_gh_pr_merge_auto)
	if ((got != want)); then
		bad "iteration $iter: line $(printf '%q' "$line") files_ok=$files_ok rules_ok=$rules_ok AUTOMERGE=$am: merge calls $got, want $want"
		break
	fi
	if ((want)); then
		has_call "io_gh_pr_merge_auto 8 $S" || { bad "iteration $iter: the merge call had the wrong arguments"; break; }
	fi
done

# =============================================================================================================
# feiyi-backstop.sh
# =============================================================================================================
declare -A REG=() REG_RC=()
RUNS="" RUNS_RC=0
io_registry_status() {
	log "io_registry_status $1"
	[[ -n ${REG[$1]-} ]] && printf '%s\n' "${REG[$1]}"
	return "${REG_RC[$1]:-0}"
}
declare -A DIG=() DIG_RC=()
io_registry_digest() {
	log "io_registry_digest $1"
	[[ -n ${DIG[$1]-} ]] && printf '%s\n' "${DIG[$1]}"
	return "${DIG_RC[$1]:-0}"
}
io_gh_runs() {
	log "io_gh_runs $1"
	[[ -z $RUNS ]] || printf '%s\n' "$RUNS"
	return "$RUNS_RC"
}
CT=claude-2.1.358-codex-0.180.0
FT=feiyi-ffffffffffff
BTAGS=$'latest\n'$CT$'\n'$FT$'\n'
NOW=1798000000
bworld() {
	REG=([$CT]=200 [$FT]=200)
	DIG=([latest]=sha256:$(hx a) [$CT]=sha256:$(hx a))
	DIG_RC=()
	HEADSHA=$S
	REG_RC=()
	RUNS="" RUNS_RC=0
	DISP_RC=()
	BTAGS_TEXT=$BTAGS
	NOW=1798000000
}
bgo() {
	: >"$calls"
	printf '%s' "$BTAGS_TEXT" >"$fx/b-tags"
	(
		export TAGS_FILE=$fx/b-tags
		export LC_ALL=C
		PATH=
		backstop_main
	) >"$outf" 2>"$errf"
	rc=$?
	slurp "$outf" sout
	slurp "$errf" serr
	load_calls
}
bred() {
	((rc == 1)) || bad "exit $rc, want 1; calls: $(printf '%q' "$cl") out: $sout"
	[[ $sout == *"::error::feiyi-backstop: "* ]] || bad "a red run needs an ::error::feiyi-backstop: line, got $(printf '%q' "$sout")"
	bannot
}
bgreen() {
	((rc == 0)) || bad "exit $rc, want 0; calls: $(printf '%q' "$cl") out: $sout"
	bannot
}
bannot() {
	local l
	while IFS= read -r l; do
		[[ $l != "::"* || $l == "::error::feiyi-backstop: "* || $l == "::warning::feiyi-backstop: "* || $l == "::notice::feiyi-backstop: "* ]] ||
			bad "an output line starts a workflow command the script did not mean to: $(printf '%q' "$l")"
	done <<<"$sout"
}
dispatch_line="io_gh_dispatch docker-images.yml main image=feiyi"
since=$((1798000000 - 36 * H))

t AC-014 "all tags present: no run lookup, no dispatch, green; latest is never asked"
bworld
bgo
bgreen
no_call "io_gh_runs"
no_call "io_gh_dispatch"
no_call "io_registry_status latest"
(($(n_calls io_registry_status) == 2)) || bad "two HEADs expected (every tag but latest), got $(n_calls io_registry_status)"
before "io_registry_status $CT" "io_registry_status $FT"
t AC-014 "a tags file with only latest: nothing is asked, green"
bworld
BTAGS_TEXT=$'latest\n'
bgo
bgreen
no_call "io_registry_status"
t AC-014 "one tag missing (404), no run: dispatch image=feiyi on main, green"
bworld
REG[$FT]=404
bgo
bgreen
has_call "$dispatch_line" || bad "want $dispatch_line; calls: $(printf '%q' "$cl")"
has_call "io_gh_runs $since" || bad "io_gh_runs must be asked for the last 36 hours (since $since); calls: $(printf '%q' "$cl")"
before "io_gh_runs" "io_gh_dispatch"
t AC-014 "the readable tag missing alone is enough"
bworld
REG[$CT]=404
bgo
bgreen
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "both tags missing: one dispatch only"
bworld
REG[$CT]=404
REG[$FT]=404
bgo
bgreen
(($(n_calls io_gh_dispatch) == 1)) || bad "one dispatch per run, got $(n_calls io_gh_dispatch)"
t AC-014 "one missing, a push run queued: no dispatch, green"
bworld
REG[$FT]=404
RUNS="push queued $((NOW - 2 * H)) $S"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "one missing, a push run in progress: no dispatch, green"
RUNS="push in_progress $((NOW - 2 * H)) $S"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "one missing, a dispatched run queued: no dispatch, green"
RUNS="workflow_dispatch queued $((NOW - 2 * H)) $S"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "one missing, a dispatched run in progress: no dispatch, green"
RUNS="workflow_dispatch in_progress $((NOW - 2 * H)) $S"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "one missing, a completed dispatch in the window: dispatch again and red"
RUNS="workflow_dispatch completed $((NOW - 5 * H)) $S"
bgo
bred
has_call "$dispatch_line" || bad "the second miss dispatches again"
t AC-014 "one missing, a completed dispatch and a queued push: the active run wins, no dispatch, green"
RUNS=$'workflow_dispatch completed '"$((NOW - 5 * H)) $S"$'\npush queued '"$((NOW - 1 * H)) $S"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "one missing, only a completed push run in the window: dispatch, green"
RUNS="push completed $((NOW - 5 * H)) $S"
bgo
bgreen
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "a completed dispatch older than 36 hours that the wrapper returned anyway is ignored: dispatch, green"
RUNS="workflow_dispatch completed $((NOW - 40 * H)) $S"
bgo
bgreen
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "a completed dispatch exactly 36 hours old still counts (window is inclusive)"
RUNS="workflow_dispatch completed $((NOW - 36 * H)) $S"
bgo
bred
t AC-014 "an active run older than 36 hours is not in the window: dispatch"
RUNS="push in_progress $((NOW - 40 * H)) $S"
bgo
has_call "$dispatch_line" || bad "an active run outside the window must not block the dispatch"
t AC-014 "garbage lines from io_gh_runs are ignored"
RUNS=$'<html>\nx y\n'
bgo
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "io_gh_runs fails: red and no dispatch"
RUNS="" RUNS_RC=1
bgo
bred
no_call "io_gh_dispatch"
t AC-014 "dispatch fails: red"
bworld
REG[$FT]=404
DISP_RC[docker-images.yml]=1
bgo
bred

# an earlier dispatch counts only on the current head of main
t AC-014 "a completed dispatch run of an older head of main is not a failed attempt: dispatch, green"
bworld
REG[$FT]=404
RUNS="workflow_dispatch completed $((NOW - 20 * H)) $O"
bgo
bgreen
has_call "$dispatch_line" || bad "a bump on another day must not turn the run red; calls: $(printf '%q' "$cl")"
has_call "io_git_head_sha" || bad "the head of main must be read to match the runs"
t AC-014 "a completed dispatch run of the current head: dispatch again and red"
RUNS="workflow_dispatch completed $((NOW - 20 * H)) $S"
bgo
bred
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "a mix of an old-head and a current-head completed dispatch: red"
RUNS="workflow_dispatch completed $((NOW - 30 * H)) $O"$'\n'"workflow_dispatch completed $((NOW - 20 * H)) $S"
bgo
bred
t AC-014 "an active run of any head still blocks the dispatch"
RUNS="workflow_dispatch in_progress $((NOW - 2 * H)) $O"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "a run line without a head SHA, or with a short one, is ignored"
RUNS="workflow_dispatch completed $((NOW - 2 * H))"$'\n'"workflow_dispatch completed $((NOW - 2 * H)) ${S:0:39}"
bgo
bgreen
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "the head of main cannot be read: red, no dispatch"
io_git_head_sha_ok=$(declare -f io_git_head_sha)
io_git_head_sha() { log "io_git_head_sha"; return 1; }
bworld
REG[$FT]=404
bgo
bred
no_call "io_gh_dispatch"
eval "$io_git_head_sha_ok"

# latest: pushed after the readable tags, so its digest must match the readable tag
t AC-014 "latest and the readable tag share a digest: nothing to do, green"
bworld
bgo
bgreen
no_call "io_gh_dispatch"
has_call "io_registry_digest latest" || bad "the digest of latest must be read"
has_call "io_registry_digest $CT" || bad "the digest of the readable tag must be read"
t AC-014 "latest points at another digest than the readable tag: counts as missing, dispatch, green"
bworld
DIG[latest]=sha256:$(hx b)
bgo
bgreen
has_call "$dispatch_line" || bad "a stale latest must dispatch the publish; calls: $(printf '%q' "$cl")"
t AC-014 "latest is not there (404): dispatch, green"
bworld
unset 'DIG[latest]'
DIG_RC[latest]=4
bgo
bgreen
has_call "$dispatch_line" || bad "a missing latest must dispatch the publish"
t AC-014 "stale latest while a push run is queued: no dispatch, green"
bworld
DIG[latest]=sha256:$(hx b)
RUNS="push queued $((NOW - 1 * H)) $S"
bgo
bgreen
no_call "io_gh_dispatch"
t AC-014 "stale latest and the last dispatch on this head already ran: dispatch and red"
bworld
DIG[latest]=sha256:$(hx b)
RUNS="workflow_dispatch completed $((NOW - 5 * H)) $S"
bgo
bred
has_call "$dispatch_line" || bad "dispatch expected"
t AC-014 "the digest of latest cannot be read (not a 404): red, no dispatch"
bworld
DIG_RC[latest]=1
bgo
bred
no_call "io_gh_dispatch"
t AC-014 "the digest of the readable tag cannot be read: red, no dispatch"
bworld
DIG_RC[$CT]=1
bgo
bred
no_call "io_gh_dispatch"
for dg in "" garbage sha256:abc "sha256:$(hx A)" "sha256:$(hx a) x"; do
	t AC-014 "a digest of latest that is not sha256 plus 64 hex ($(printf '%q' "$dg")): red, no dispatch"
	bworld
	DIG[latest]=$dg
	bgo
	bred
	no_call "io_gh_dispatch"
done
t AC-014 "the readable tag is missing: latest is not compared"
bworld
REG[$CT]=404
bgo
no_call "io_registry_digest"
t AC-014 "the readable tag errored (500): latest is not compared"
bworld
REG[$CT]=500
bgo
no_call "io_registry_digest"
t AC-014 "a tags file with no latest line: no digest is read"
bworld
BTAGS_TEXT=$CT$'\n'$FT$'\n'
bgo
bgreen
no_call "io_registry_digest"
t AC-014 "the digest HEAD sends the pull token to the registry only and reads Docker-Content-Digest (wrapper text)"
[[ $txt_digest == *"docker-content-digest"* && $txt_digest == *"--head"* && $txt_digest == *"registry-1.docker.io"* && $txt_digest == *"auth.docker.io"* ]] ||
	bad "io_registry_digest must send a HEAD with the anonymous pull token and read the Docker-Content-Digest header"
for ty in application/vnd.docker.distribution.manifest.v2+json application/vnd.docker.distribution.manifest.list.v2+json \
	application/vnd.oci.image.manifest.v1+json application/vnd.oci.image.index.v1+json; do
	[[ $txt_digest == *"$ty"* ]] || bad "io_registry_digest must send Accept: $ty"
done

# registry 404 versus everything else
t AC-014 "registry 500: red, no run lookup, no dispatch"
bworld
REG[$FT]=500
bgo
bred
no_call "io_gh_runs"
no_call "io_gh_dispatch"
for st in 301 400 401 403 429 502 503 000 abc "" "20" "2000" "404 404" "4040"; do
	t AC-014 "registry status $(printf '%q' "$st") is an error, not a miss"
	bworld
	REG[$FT]=$st
	bgo
	bred
	no_call "io_gh_dispatch"
done
t AC-014 "registry wrapper exits non-zero: red, no dispatch"
bworld
REG_RC[$FT]=1
bgo
bred
no_call "io_gh_dispatch"
t AC-014 "one tag 500 and the other 404: the miss is dispatched and the run is red"
bworld
REG[$CT]=500
REG[$FT]=404
bgo
bred
has_call "$dispatch_line" || bad "a miss is still dispatched when another tag errored"
(($(n_calls io_registry_status) == 2)) || bad "an error on one tag does not stop the check of the next"
t AC-014 "the manifest HEAD names all four manifest types in its Accept header (wrapper text)"
for ty in application/vnd.docker.distribution.manifest.v2+json application/vnd.docker.distribution.manifest.list.v2+json \
	application/vnd.oci.image.manifest.v1+json application/vnd.oci.image.index.v1+json; do
	[[ $txt_reg == *"$ty"* ]] || bad "io_registry_status must send Accept: $ty"
done
[[ $txt_reg == *"auth.docker.io"* ]] || bad "io_registry_status must fetch an anonymous pull token from auth.docker.io"
[[ $txt_reg == *"Authorization"* ]] && [[ $txt_reg == *"registry-1.docker.io"* ]] || bad "io_registry_status must send the pull token to registry-1.docker.io only"
t AC-014 "the status wrapper prints the status even when curl --fail exits 22 on a 404 (wrapper text)"
[[ $txt_reg == *"http_code"* ]] || bad "io_registry_status must read the status with -w %{http_code} so a 404 is told from a failure"
[[ $txt_reg == *"--head"* || $txt_reg == *" -I "* || $txt_reg == *"-X HEAD"* ]] || bad "io_registry_status must send HEAD"

# the tags file itself
for bt in "" $'latest\nsha-abc\n' $'latest\nclaude-1\nclaude-1\n' $'latest\nclaude-1' $'latest\r\nx\r\n' $'a\nb\nc\nd\ne\nf\n' $'latest\n\nx\n' $'latest\nbad tag\n'; do
	t AC-014 "an invalid tags file $(printf '%q' "$bt"): red before any wrapper call"
	bworld
	BTAGS_TEXT=$bt
	bgo
	bred
	no_call "io_registry_status"
	no_call "io_gh_dispatch"
done
t AC-014 "a missing tags file: red before any wrapper call"
: >"$calls"
(
	export TAGS_FILE=$fx/no-such-tags LC_ALL=C
	PATH=
	backstop_main
) >"$outf" 2>"$errf"
rc=$?
slurp "$outf" sout
load_calls
bred
no_call "io_registry_status"


t AC-014 "io_now is called once per run"
bworld
REG[$FT]=404
bgo
(($(n_calls io_now) == 1)) || bad "io_now must be called exactly once, was $(n_calls io_now)"

# randomised sweep over every registry and run combination
t AC-014 "sweep: dispatch once iff a tag is 404 and no run is active; red as the plan says"
rstates=(200 404 500)
runs_sets=("" "push queued X $S" "workflow_dispatch in_progress X $S" "workflow_dispatch completed X $S" "push completed X $S")
for a in 0 1 2; do for b in 0 1 2; do for r in 0 1 2 3 4; do for dfail in 0 1; do
	bworld
	REG[$CT]=${rstates[$a]}
	REG[$FT]=${rstates[$b]}
	RUNS=${runs_sets[$r]//X/$((NOW - 3 * H))}
	((dfail)) && DISP_RC[docker-images.yml]=1
	bgo
	miss=0 err=0
	((a == 1 || b == 1)) && miss=1
	((a == 2 || b == 2)) && err=1
	want_d=0 want_red=$err
	if ((miss)); then
		if [[ $r == 1 || $r == 2 ]]; then
			want_d=0
		else
			want_d=1
			[[ $r == 3 ]] && want_red=1
			((dfail)) && want_red=1
		fi
	fi
	got_d=$(n_calls io_gh_dispatch)
	if ((got_d != want_d)); then
		bad "sweep $a$b$r$dfail: dispatches $got_d, want $want_d; calls $(printf '%q' "$cl")"
		break 4
	fi
	if ((rc != want_red)); then
		bad "sweep $a$b$r$dfail: exit $rc, want $want_red"
		break 4
	fi
done; done; done; done

# propose_main with the real io_git_remote_sha over a stubbed io_git: absent branch, existing branch, failed ls-remote
remote_world() { # io_git body
	pworld
	eval "$real_remote_sha"
	eval "io_git() { $1; }"
	pgo
}
(
	fail=0
	t AC-009 "no bot branch yet: proposes, pushing with an empty lease"
	remote_world ':'
	((rc == 0)) || bad "exit $rc, want 0; stdout: $sout"
	has_call "io_git_push " || bad "want a push with an empty lease; calls: $(printf '%q' "$cl")"
	t AC-009 "existing bot branch: its SHA is the lease"
	remote_world "printf '%s\trefs/heads/bot/feiyi-versions\n' $R"
	((rc == 0)) || bad "exit $rc, want 0; stdout: $sout"
	has_call "io_git_push $R" || bad "want a push with lease $R; calls: $(printf '%q' "$cl")"
	t AC-009 "failed ls-remote: red before anything is touched"
	remote_world 'return 128'
	((rc == 1)) || bad "exit $rc, want 1"
	[[ $sout == *"::error::feiyi-propose: could not read the remote"* ]] || bad "got $(printf '%q' "$sout")"
	no_call io_git_switch_branch
	no_call io_git_push
	no_call io_gh_
	exit "$fail"
) || fail=1

((fail)) || echo "ok feiyi-propose"
exit "$fail"
