#!/usr/bin/bash
# Table of cases for scripts/ci/detect-images.sh (specs/006-docker-images, plan "Detection"; ACs 001, 002,
# 004, 008, 012 to 016, 020 to 025). It sources the script, replaces git, has_dockerfile and all_images with
# functions fed from the case table, and compares stdout, stderr and the exit code. No real git, no docker,
# bash builtins only (dilu-runner has no coreutils); the unit rows run with PATH empty to prove it.
#
# INTERFACE the engineer must provide in scripts/ci/detect-images.sh (mode 755). The plan fixes most of it;
# the lines marked "decided here" settle what the plan left open.
#
# Sourcing and running
#   - Executed (bash scripts/ci/detect-images.sh): runs main with no arguments.
#   - Sourced: defines the functions below and runs nothing, prints nothing, does not exit, and source
#     returns 0 (end the file so the guard failing does not leave status 1). Guard with
#     [[ ${BASH_SOURCE[0]} == "$0" ]]. (decided here: the entry function is named main.)
#   - The functions must work with errexit off and nounset on; the test resets both after sourcing, so
#     a top-level `set -e` in the file is harmless. main is called in a subshell, so `exit` or `return`
#     both end it. (decided here)
#
# Functions (the tests replace the first three)
#   git ARGS          Always called as plain `git` (never `command git`, never a path), so a function can
#                     replace it. Exactly these calls, in these spellings:
#                       git fetch --no-tags --depth=1 origin "$BASE"          (push with a valid BASE only)
#                       git diff -z --name-only --no-renames HEAD^1 HEAD      (pull_request)
#                       git diff -z --name-only --no-renames "$BASE" HEAD     (push, after a good fetch)
#                     diff prints NUL-separated paths on stdout. Nothing else may call git. A non-zero
#                     diff exit is an error. A non-zero fetch exit means "select all images".
#   has_dockerfile N  Exit 0 when docker-images/N/Dockerfile is a regular file, else non-zero. N is a name
#                     that has not been validated yet; it must be safe to call with any string. (decided
#                     here)
#   all_images        Prints the name of every direct subfolder of docker-images/, one per line, names only
#                     (no docker-images/ prefix, no trailing slash), from the glob docker-images/*/ .
#                     (decided here: names, not paths.) May print names without a Dockerfile or with an
#                     invalid name; main filters them.
#   main              The whole selection. Reads the inputs below, prints the result, returns 0 or 1.
#
# Inputs (variables of the process, no arguments)
#   EVENT         github.event_name: pull_request, push or workflow_dispatch. Any other value, including
#                 empty or unset, is an error: exit 1. (decided here)
#   BASE          the push's "before" SHA. Used only when EVENT is push. Must match ^[0-9a-f]{40}$ and not
#                 be 40 zeros, else all images are selected without calling git at all. A failed fetch also
#                 selects all images.
#   INPUT_IMAGE   the dispatch input. Used only when EVENT is workflow_dispatch; ignored for other events.
#                 (decided here)
#   GITHUB_OUTPUT is never written.
#
# Selection (candidates, then the rules)
#   pull_request   candidates from the diff; if the diff holds .github/workflows/docker-images.yml or
#                  scripts/ci/detect-images.sh, the candidates are all_images instead. Those two files are
#                  the only trigger files: an edit of scripts/ci/dockerhub-login.sh selects nothing.
#                  (decided here)
#   push           candidates from the diff; no path selects all.
#   dispatch       INPUT_IMAGE empty: all_images. Otherwise exactly that name; no git call is made.
#   Path to candidate: the first component after "docker-images/"; a path with no second "/" (a file
#   directly under docker-images/) or outside docker-images/ gives none. Diff output is read with
#   read -r -d '' so a newline inside a path is kept.
#   For each candidate, in this order: no Dockerfile (has_dockerfile fails) is skipped silently, whatever
#   the name; a name that fails ^[a-z0-9]+([_-][a-z0-9]+)*$ fails the run. (A dot is not allowed.)
#   A dispatch name is the exception to the first rule: it is checked against the name rule first, and then
#   a missing Dockerfile also fails the run (AC-014). (decided here)
#
# Output
#   stdout: the selected names, sorted (C locale byte order: "-" before digits before "_"), unique, one per line, each ending in a newline;
#           nothing at all (no blank line) when the selection is empty. Names reach stdout only after the
#           name rule passed. Use builtins for the sort: PATH holds no sort in dilu-runner.
#   stderr: on exit 1, one or more lines, each starting with the fixed prefix "detect-images: ". A bad name
#           is reported as "detect-images: invalid image folder name: " followed by printf %q of the name,
#           so a name that begins with "::" or holds a newline never starts a line. The test runs main with
#           LC_ALL=C, so a non-ASCII name prints as $'\303\251'. A dispatch name with no
#           Dockerfile is reported as "detect-images: no Dockerfile for image: " followed by printf %q of
#           the name. Any other error (bad EVENT, git diff failed) is a line with the same prefix and any
#           text. (decided here)
#   On exit 1 stdout is empty: nothing is printed before every candidate has passed. (decided here)
# Exit codes: 0 selection printed (possibly empty); 1 any error. No other code.
#
# Run: bash tests/detect-images.sh. The case rows below follow the plan's table, one block per row.
set -uo pipefail
cd "${0%/*}/.." || exit 1

script=scripts/ci/detect-images.sh
fail=0
cur_ac=AC-000
cur_name=""
t() { # AC name: names the case that follows
	cur_ac=$1
	cur_name=$2
}
bad() {
	echo "FAIL $cur_ac $cur_name: $*"
	fail=1
}

if [[ ! -f $script ]]; then
	echo "FAIL $script: [missing] the selection script does not exist yet (plan Detection, task T006)"
	exit 1
fi

dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$PWD
id=di.$$
outf=$dir/$id.out
errf=$dir/$id.err
glog=$dir/$id.git
gho=$dir/$id.ghout
trap 'command -v rm >/dev/null && rm -f "$outf" "$errf" "$glog" "$gho"' EXIT

# shellcheck source=/dev/null
src_out=$(source "$script" 2>&1) || bad "sourcing $script failed or exited: $src_out"
[[ -z $src_out ]] || bad "sourcing $script printed: $src_out"
# shellcheck source=/dev/null
source "$script"
set +e
set -u
for fn in main has_dockerfile all_images; do
	declare -F "$fn" >/dev/null || bad "the script must define the function $fn"
done
declare -F main >/dev/null || {
	echo "FAIL $script: [main] no function main, cannot run the table"
	exit 1
}

# --- the real helpers, before the stubs replace them ---------------------------------------------------
t AC-015 "real has_dockerfile and all_images"
has_dockerfile gh-runner || bad "has_dockerfile gh-runner must succeed (docker-images/gh-runner/Dockerfile exists)"
has_dockerfile no-such-image-here && bad "has_dockerfile of a missing folder must fail"
has_dockerfile "a b" && bad "has_dockerfile of a name with a space must fail, not crash"
has_dockerfile "" && bad "has_dockerfile of an empty name must fail"
real_all=$(all_images)
[[ $'\n'$real_all$'\n' == *$'\ngh-runner\n'* ]] || bad "all_images must list gh-runner as a bare name, got: $real_all"
[[ $real_all != */* ]] || bad "all_images must print names, not paths, got: $real_all"
t 024-AC-009 "the packetstream folder is an image the job can select"
has_dockerfile packetstream || bad "has_dockerfile packetstream must succeed (docker-images/packetstream/Dockerfile)"
[[ $'\n'$real_all$'\n' == *$'\npacketstream\n'* ]] || bad "all_images must list packetstream"

# --- stubs and the case table --------------------------------------------------------------------------
declare -a DF=() ALL=() PATHS=()
FETCH_RC=0
DIFF_RC=0
has_dockerfile() {
	local n
	for n in "${DF[@]}"; do [[ $n == "$1" ]] && return 0; done
	return 1
}
all_images() {
	((${#ALL[@]})) && printf '%s\n' "${ALL[@]}"
	return 0
}
git() {
	printf '%s\n' "$*" >>"$glog"
	case ${1-} in
	fetch) return "$FETCH_RC" ;;
	diff)
		((DIFF_RC)) && return "$DIFF_RC"
		((${#PATHS[@]})) && printf '%s\0' "${PATHS[@]}"
		return 0
		;;
	esac
	return 99
}

sha=1234567890abcdef1234567890abcdef12345678
printf -v zeros '%040d' 0

reset() { # a fresh world: folders a b c have a Dockerfile; "nodf" is a folder without one
	DF=(a b c)
	ALL=(a b c nodf)
	PATHS=()
	FETCH_RC=0
	DIFF_RC=0
}

raw=""
rc=0
run() { # event base input: runs main in a subshell with an empty PATH
	: >"$glog"
	: >"$outf"
	: >"$errf"
	(
		export EVENT=$1 BASE=$2 INPUT_IMAGE=$3 GITHUB_OUTPUT=$gho
		PATH=
		export LC_ALL=C
		main
	) >"$outf" 2>"$errf"
	rc=$?
	raw=""
	IFS= read -r -d '' raw <"$outf" || true
}
gitcalls() {
	local g
	g=""
	IFS= read -r -d '' g <"$glog" || true
	printf '%s' "$g"
}
ok() { # expected names, space separated, in output order ("" for none)
	local want=""
	local n
	for n in $1; do want+=$n$'\n'; done
	((rc == 0)) || bad "exit $rc, want 0; stderr: $(<"$errf")"
	[[ $raw == "$want" ]] || bad "stdout was $(printf '%q' "$raw"), want $(printf '%q' "$want")"
	[[ ! -s $errf ]] || bad "stderr must be empty on success, got: $(<"$errf")"
	[[ ! -e $gho ]] || bad "GITHUB_OUTPUT must not be written"
}
err_prefix_ok() {
	local line any=0
	while IFS= read -r line || [[ -n $line ]]; do
		any=1
		[[ $line == "detect-images: "* ]] || bad "stderr line without the fixed prefix: $(printf '%q' "$line")"
	done <"$errf"
	((any)) || bad "stderr must say why the run failed"
}
nok() { # needle for stderr ("" for none): exit 1, empty stdout, prefixed stderr
	((rc == 1)) || bad "exit $rc, want 1"
	[[ -z $raw ]] || bad "stdout must be empty on failure, got $(printf '%q' "$raw")"
	err_prefix_ok
	if [[ -n $1 && $(<"$errf") != *"$1"* ]]; then bad "stderr must contain $(printf '%q' "$1"), got: $(<"$errf")"; fi
	[[ ! -e $gho ]] || bad "GITHUB_OUTPUT must not be written"
}
calls_are() {
	local got
	got=$(gitcalls)
	[[ $got == "$1" ]] || bad "git calls were $(printf '%q' "$got"), want $(printf '%q' "$1")"
}
q() { local x LC_ALL=C; printf -v x '%q' "$1"; printf '%s' "$x"; }

pre="detect-images: invalid image folder name: "
fetch_a="fetch --no-tags --depth=1 origin $sha"
diff_push="diff -z --name-only --no-renames $sha HEAD"
diff_pr="diff -z --name-only --no-renames HEAD^1 HEAD"

# AC-008, AC-001: pull_request, one folder changed
t AC-008 "PR, one folder changed"
reset
PATHS=(docker-images/a/Dockerfile)
run pull_request "" ""
ok "a"
calls_are "$diff_pr"
t AC-008 "PR ignores BASE and INPUT_IMAGE"
run pull_request "$sha" "junk name"
ok "a"
calls_are "$diff_pr"

# AC-001, AC-002: push
t AC-001 "push, one folder changed"
reset
PATHS=(docker-images/a/x.txt)
run push "$sha" ""
ok "a"
calls_are "$fetch_a"$'\n'"$diff_push"
t AC-001 "push ignores INPUT_IMAGE"
run push "$sha" "b"
ok "a"
t AC-002 "push, two folders, listed once each in sorted order"
PATHS=(docker-images/c/Dockerfile docker-images/a/x docker-images/c/y docker-images/a/z docker-images/b/w)
run push "$sha" ""
ok "a b c"
t AC-002 "push, two folders, the third untouched"
PATHS=(docker-images/b/Dockerfile docker-images/a/x)
run push "$sha" ""
ok "a b"

# AC-020: a base that cannot be trusted selects all images
t AC-020 "push, all-zeros base: all images, no git call"
reset
run push "$zeros" ""
ok "a b c"
calls_are ""
t AC-020 "push, empty base: all images, no git call"
run push "" ""
ok "a b c"
calls_are ""
for badbase in "${sha:0:39}" "${sha}0" "${sha^^}" "${sha:0:39}g" "$sha " " $sha" "HEAD" "$sha"$'\n'"$sha"; do
	t AC-020 "push, malformed base $(printf '%q' "$badbase"): all images, no git call"
	run push "$badbase" ""
	ok "a b c"
	calls_are ""
done
t AC-020 "push, fetch fails: all images, diff not called"
FETCH_RC=128
PATHS=(docker-images/a/x)
run push "$sha" ""
ok "a b c"
calls_are "$fetch_a"
FETCH_RC=0
t AC-020 "push, all images skips a folder without a Dockerfile"
reset
run push "$zeros" ""
[[ $raw != *nodf* ]] || bad "nodf has no Dockerfile and must not be selected"

# AC-021: the two trigger files select all on PR, nothing on push
t AC-021 "PR, workflow file edited: all images"
reset
PATHS=(.github/workflows/docker-images.yml)
run pull_request "" ""
ok "a b c"
calls_are "$diff_pr"
t AC-021 "push, workflow file edited: nothing, exit 0"
run push "$sha" ""
ok ""
calls_are "$fetch_a"$'\n'"$diff_push"
t AC-021 "PR, script file edited: all images"
PATHS=(scripts/ci/detect-images.sh)
run pull_request "" ""
ok "a b c"
t AC-021 "push, script file edited: nothing, exit 0"
run push "$sha" ""
ok ""
t AC-021 "PR, script edit plus one folder: all images"
PATHS=(docker-images/b/x scripts/ci/detect-images.sh)
run pull_request "" ""
ok "a b c"
t AC-021 "push, script edit plus one folder: only that folder"
run push "$sha" ""
ok "b"
t AC-021 "PR, the login script edit selects nothing"
PATHS=(scripts/ci/dockerhub-login.sh)
run pull_request "" ""
ok ""
t AC-021 "PR, a look-alike path is not a trigger file"
PATHS=(.github/workflows/docker-images.yml.bak scripts/ci/detect-images.sh2 x/scripts/ci/detect-images.sh)
run pull_request "" ""
ok ""

# 007 plan Files row: scripts/ci/image-inputs.sh joins the select-all list next to detect-images.sh
t AC-001 "007: PR, image-inputs.sh edited: all images"
PATHS=(scripts/ci/image-inputs.sh)
run pull_request "" ""
ok "a b c"
t AC-001 "007: push, image-inputs.sh edited: nothing, exit 0"
run push "$sha" ""
ok ""
t AC-001 "007: PR, image-inputs.sh edit plus one folder: all images"
PATHS=(docker-images/b/x scripts/ci/image-inputs.sh)
run pull_request "" ""
ok "a b c"
t AC-001 "007: PR, look-alike image-inputs paths select nothing"
PATHS=(scripts/ci/image-inputs.sh2 x/scripts/ci/image-inputs.sh x/scripts/ci/feiyi-pins.sh)
run pull_request "" ""
ok ""

# 023 S2a: upstream.sh sources upstream-lib.sh
t 023-AC-033 "PR, upstream-lib.sh edited: all images"
PATHS=(scripts/ci/upstream-lib.sh)
run pull_request "" ""
ok "a b c"
t 023-AC-033 "PR, feiyi-io.sh edited (upstream-lib.sh sources it): all images"
PATHS=(scripts/ci/feiyi-io.sh)
run pull_request "" ""
ok "a b c"
# 023 S1: image-inputs.sh sources feiyi-pins.sh, which holds the grammar of max-unpacked
t 023-AC-005 "PR, feiyi-pins.sh edited: all images"
PATHS=(scripts/ci/feiyi-pins.sh)
run pull_request "" ""
ok "a b c"
t 023-AC-005 "push, feiyi-pins.sh edited: nothing, exit 0"
run push "$sha" ""
ok ""

# AC-012, AC-013, AC-014: dispatch
t AC-012 "dispatch with a name: exactly that name, no git call"
reset
run workflow_dispatch "$sha" "b"
ok "b"
calls_are ""
t AC-012 "dispatch with a name not listed by all_images but with a Dockerfile"
DF=(a b c fresh)
run workflow_dispatch "" "fresh"
ok "fresh"
t AC-013 "dispatch with an empty input: all valid images, sorted, no git call"
reset
ALL=(c a nodf b)
run workflow_dispatch "$sha" ""
ok "a b c"
calls_are ""
t AC-013 "dispatch with an empty input and a Dockerfile-less folder with an odd name: skipped"
ALL=(a "Odd Name" b)
run workflow_dispatch "" ""
ok "a b"
t AC-004 "dispatch with an empty input and no image folders: nothing, exit 0"
ALL=()
DF=()
run workflow_dispatch "" ""
ok ""
reset
for bn in Upper -lead trail- trail_ "a b" a..b a.b a--b a_-b "x/y" ../x . .. "a;b" 'a$b' 'a`b`' "é" "a"$'\n'"b"; do
	t AC-014 "dispatch with an invalid name $(printf '%q' "$bn")"
	DF=(a b c "$bn")
	run workflow_dispatch "" "$bn"
	nok "$pre$(q "$bn")"
	calls_are ""
done
t AC-014 "dispatch with a hostile name ::error::x: the line starts with the prefix"
DF=(a "::error::x")
run workflow_dispatch "" "::error::x"
nok "$pre::error::x"
t AC-014 "dispatch with an unknown folder"
reset
run workflow_dispatch "" "ghost"
nok "detect-images: no Dockerfile for image: ghost"
t AC-014 "dispatch with a valid name whose folder has no Dockerfile"
run workflow_dispatch "" "nodf"
nok "detect-images: no Dockerfile for image: nodf"
t AC-014 "dispatch with a name made of spaces"
run workflow_dispatch "" "   "
nok ""

# AC-022, AC-023: things that are not images
t AC-022 "deleted folder: its files are in the diff but it has no Dockerfile, skipped"
reset
PATHS=(docker-images/gone/Dockerfile docker-images/gone/x.sh)
run push "$sha" ""
ok ""
t AC-022 "folder without a Dockerfile next to a real change"
PATHS=(docker-images/nodf/readme docker-images/a/x)
run pull_request "" ""
ok "a"
t AC-022 "folder without a Dockerfile and a name that would be invalid: skipped, not an error"
PATHS=("docker-images/Bad Name/x")
run pull_request "" ""
ok ""
t AC-023 "file directly under docker-images/"
PATHS=(docker-images/README.md docker-images/Dockerfile)
run push "$sha" ""
ok ""
t AC-023 "a file named like an image directly under docker-images/ is not that image"
DF=(a b c README.md)
PATHS=(docker-images/README.md)
run push "$sha" ""
ok ""
t AC-023 "paths outside docker-images/"
reset
PATHS=(README.md scripts/ci/x.sh a/docker-images/a/Dockerfile docker-images-old/a/Dockerfile docker-imagesa/x docker-images)
run push "$sha" ""
ok ""
t AC-023 "a leading ./ or an absolute path is outside docker-images/"
PATHS=(./docker-images/a/x /docker-images/a/x)
run push "$sha" ""
ok ""

# AC-024: nested paths
t AC-024 "nested path counts for the top folder"
reset
PATHS=(docker-images/a/b/c/d.txt)
run push "$sha" ""
ok "a"
t AC-024 "a nested folder named like another image does not select it"
PATHS=(docker-images/a/b/Dockerfile)
run push "$sha" ""
ok "a"

# AC-016: invalid names with a Dockerfile fail the run
for bn in Upper -lead trail- trail_ "a b" a.b a..b my.image a--b a_-b _a "é" "x"$'\t'"y"; do
	t AC-016 "changed folder with an invalid name $(printf '%q' "$bn") and a Dockerfile fails"
	reset
	DF=(a "$bn")
	PATHS=("docker-images/$bn/Dockerfile")
	run push "$sha" ""
	nok "$pre$(q "$bn")"
	[[ $(<"$errf") != *$'\n'*$'\n'* ]] || bad "one bad name must give one message line"
done
t AC-016 "a dotted name fails even in a PR"
reset
DF=(a my.image)
PATHS=(docker-images/my.image/Dockerfile)
run pull_request "" ""
nok "$pre"my.image
t AC-016 "a valid name next to an invalid one: the run fails and prints no name"
DF=(a bad.name)
PATHS=(docker-images/a/x docker-images/bad.name/Dockerfile)
run pull_request "" ""
nok "$pre"bad.name
t AC-016 "an invalid name found through all_images fails the run"
reset
DF=(a Bad)
ALL=(a Bad)
run workflow_dispatch "" ""
nok "$pre"Bad
t AC-016 "an invalid name on a PR that selects all fails the run"
PATHS=(.github/workflows/docker-images.yml)
run pull_request "" ""
nok "$pre"Bad
t AC-016 "an invalid name never reaches stdout even when valid names come first"
[[ -z $raw ]] || bad "stdout was $(printf '%q' "$raw")"

# AC-025, AC-016: newline in a name or a path
t AC-025 "a newline in a file name under a valid folder is read intact"
reset
PATHS=("docker-images/a/notes"$'\n'"docker-images/b/Dockerfile")
run push "$sha" ""
ok "a"
t AC-025 "a newline in a folder name with a Dockerfile fails, one escaped line"
nlname="x"$'\n'"y"
DF=(a "$nlname")
PATHS=("docker-images/$nlname/Dockerfile")
run push "$sha" ""
nok "$pre$(q "$nlname")"
t AC-025 "a newline then ::error:: in a folder name cannot start a line"
hostile=$'x\n::error::boom'
DF=(a "$hostile")
PATHS=("docker-images/$hostile/Dockerfile")
run push "$sha" ""
nok "$pre$(q "$hostile")"
while IFS= read -r line || [[ -n $line ]]; do
	[[ $line != "::"* ]] || bad "a stderr line starts with :: and could become a workflow command"
done <"$errf"
t AC-025 "a space in a folder name with a Dockerfile fails"
DF=(a "my image")
PATHS=("docker-images/my image/Dockerfile")
run push "$sha" ""
nok "$pre$(q "my image")"
t AC-025 "a newline in a folder name without a Dockerfile is skipped"
DF=(a)
PATHS=("docker-images/$nlname/Dockerfile")
run push "$sha" ""
ok ""

# AC-016: hostile name
t AC-016 "hostile name ::error::x appears only after the fixed prefix"
reset
DF=(a "::error::x")
PATHS=("docker-images/::error::x/Dockerfile")
run push "$sha" ""
nok "$pre::error::x"
while IFS= read -r line || [[ -n $line ]]; do
	[[ $line != "::"* ]] || bad "a stderr line starts with ::"
done <"$errf"
t AC-016 "hostile name with ::add-mask:: and a percent escape"
hostile='::add-mask::%0A'
DF=(a "$hostile")
PATHS=("docker-images/$hostile/Dockerfile")
run push "$sha" ""
nok "$pre$(q "$hostile")"

# AC-015: a new folder needs no other change
t AC-015 "a new valid folder is selected with no other file changed"
reset
DF=(a b c brand-new_2)
PATHS=(docker-images/brand-new_2/Dockerfile)
run pull_request "" ""
ok "brand-new_2"
t AC-015 "valid names: digits, single dash, single underscore"
DF=(0 a-b a_b a1-2c z9)
PATHS=(docker-images/0/Dockerfile docker-images/a-b/x docker-images/a_b/x docker-images/a1-2c/x docker-images/z9/x)
run push "$sha" ""
ok "0 a-b a1-2c a_b z9"

# AC-004: empty result
t AC-004 "no changed path: nothing printed, exit 0, no blank line"
reset
run push "$sha" ""
ok ""
[[ ! -s $outf ]] || bad "stdout must be empty, not a blank line"
t AC-004 "PR with no changed path"
run pull_request "" ""
ok ""

# failure modes: git diff fails, unknown event
t AC-020 "push, git diff fails: exit 1, nothing built"
reset
DIFF_RC=128
PATHS=(docker-images/a/x)
run push "$sha" ""
nok ""
calls_are "$fetch_a"$'\n'"$diff_push"
t AC-008 "PR, git diff fails: exit 1"
run pull_request "" ""
nok ""
t AC-004 "unknown event: exit 1"
reset
run schedule "" ""
nok ""
calls_are ""
t AC-004 "empty event: exit 1"
run "" "" ""
nok ""

# the executed script, no stub: dispatch needs no git, and PATH is empty
t AC-012 "executed, dispatch naming gh-runner (real files, no git, empty PATH)"
out=$(PATH= EVENT=workflow_dispatch INPUT_IMAGE=gh-runner BASE="" "$BASH" "$script" 2>"$errf")
rc=$?
((rc == 0)) && [[ $out == gh-runner ]] || bad "rc $rc, stdout '$out', stderr: $(<"$errf")"
t AC-013 "executed, dispatch with an empty input lists gh-runner"
out=$(PATH= EVENT=workflow_dispatch INPUT_IMAGE="" BASE="" "$BASH" "$script" 2>"$errf")
rc=$?
((rc == 0)) && [[ $'\n'$out$'\n' == *$'\ngh-runner\n'* ]] || bad "rc $rc, stdout '$out', stderr: $(<"$errf")"
t AC-014 "executed, dispatch naming an unknown image exits 1"
out=$(PATH= EVENT=workflow_dispatch INPUT_IMAGE=ghost BASE="" "$BASH" "$script" 2>"$errf")
rc=$?
((rc == 1)) && [[ -z $out && $(<"$errf") == "detect-images: "* ]] || bad "rc $rc, stdout '$out', stderr: $(<"$errf")"
t AC-014 "executed, dispatch naming a dotted image exits 1"
out=$(PATH= EVENT=workflow_dispatch INPUT_IMAGE=gh.runner BASE="" "$BASH" "$script" 2>"$errf")
rc=$?
((rc == 1)) && [[ -z $out && $(<"$errf") == "detect-images: invalid image folder name: gh.runner"* ]] || bad "rc $rc, stdout '$out', stderr: $(<"$errf")"

# end to end: the executed script in a fixture checkout, git replaced by an exported function (no git
# binary, empty PATH). Covers every event with the real has_dockerfile and all_images.
if command -v mkdir >/dev/null; then
	fx=$dir/$id.fx
	mkdir -p "$fx/docker-images/alpha" "$fx/docker-images/beta" "$fx/docker-images/nodf" \
		"$fx/docker-images/dirdf/Dockerfile"
	: >"$fx/docker-images/alpha/Dockerfile"
	: >"$fx/docker-images/beta/Dockerfile"
	: >"$fx/docker-images/README.md"
	git() {
		printf '%s\n' "git $*" >>"$glog"
		case $1 in
		fetch) return "${E2E_FETCH_RC:-0}" ;;
		diff)
			local -a ps
			read -r -a ps <<<"${E2E_DIFF-}"
			((${#ps[@]})) && printf '%s\0' "${ps[@]}"
			return "${E2E_DIFF_RC:-0}"
			;;
		esac
		return 99
	}
	export glog
	export -f git
	e2e() { # event base input; E2E_* in the environment: runs the executed script, sets out rc
		: >"$glog"
		out=$(cd "$fx" && PATH= EVENT=$1 BASE=$2 INPUT_IMAGE=$3 "$BASH" "$OLDPWD/$script" 2>"$errf")
		rc=$?
	}
	zero=0000000000000000000000000000000000000000
	sha=1111111111111111111111111111111111111111
	t AC-020 "e2e push with an all-zero before SHA: every valid image, no git call"
	e2e push $zero ""
	((rc == 0)) && [[ $out == $'alpha\nbeta' && ! -s $glog ]] || bad "rc $rc, out '$out', git: $(<"$glog"), stderr: $(<"$errf")"
	t AC-020 "e2e push with a failed fetch: every valid image"
	E2E_FETCH_RC=128 e2e push $sha ""
	((rc == 0)) && [[ $out == $'alpha\nbeta' && $(<"$glog") == "git fetch --no-tags --depth=1 origin $sha" ]] || bad "rc $rc, out '$out', git: $(<"$glog"), stderr: $(<"$errf")"
	t AC-001 "e2e push touching one image"
	E2E_DIFF="docker-images/beta/a docker-images/beta/b README.md" e2e push $sha ""
	((rc == 0)) && [[ $out == beta ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-008 "e2e pull_request touching one image"
	E2E_DIFF="docker-images/alpha/Dockerfile" e2e pull_request "" ""
	((rc == 0)) && [[ $out == alpha && $(<"$glog") == "git diff -z --name-only --no-renames HEAD^1 HEAD" ]] || bad "rc $rc, out '$out', git: $(<"$glog"), stderr: $(<"$errf")"
	t AC-021 "e2e pull_request touching the workflow selects every image"
	E2E_DIFF=".github/workflows/docker-images.yml" e2e pull_request "" ""
	((rc == 0)) && [[ $out == $'alpha\nbeta' ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-021 "e2e push touching the workflow selects nothing"
	E2E_DIFF=".github/workflows/docker-images.yml" e2e push $sha ""
	((rc == 0)) && [[ -z $out ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-012 "e2e dispatch naming an image: no git call"
	e2e workflow_dispatch "" beta
	((rc == 0)) && [[ $out == beta && ! -s $glog ]] || bad "rc $rc, out '$out', git: $(<"$glog"), stderr: $(<"$errf")"
	t AC-013 "e2e dispatch with an empty input: every valid image"
	e2e workflow_dispatch "" ""
	((rc == 0)) && [[ $out == $'alpha\nbeta' && ! -s $glog ]] || bad "rc $rc, out '$out', git: $(<"$glog"), stderr: $(<"$errf")"
	t AC-022 "e2e deleted image folder: not selected, exit 0"
	E2E_DIFF="docker-images/gone/Dockerfile" e2e push $sha ""
	((rc == 0)) && [[ -z $out ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-022 "e2e folder without a Dockerfile (or with a Dockerfile directory): skipped"
	E2E_DIFF="docker-images/nodf/x docker-images/dirdf/Dockerfile/y docker-images/alpha/x" e2e push $sha ""
	((rc == 0)) && [[ $out == alpha ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-014 "e2e dispatch naming a folder without a Dockerfile exits 1"
	e2e workflow_dispatch "" nodf
	((rc == 1)) && [[ -z $out && $(<"$errf") == "detect-images: no Dockerfile for image: nodf" ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	mkdir -p "$fx/docker-images/Bad_Name"
	: >"$fx/docker-images/Bad_Name/Dockerfile"
	t AC-016 "e2e invalid folder name with a Dockerfile fails the run, stdout empty"
	E2E_DIFF="docker-images/alpha/x docker-images/Bad_Name/Dockerfile" e2e push $sha ""
	((rc == 1)) && [[ -z $out && $(<"$errf") == "detect-images: invalid image folder name: Bad_Name" ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-016 "e2e invalid folder name fails the all-images run too"
	e2e push $zero ""
	((rc == 1)) && [[ -z $out ]] || bad "rc $rc, out '$out'"
	t AC-016 "e2e dispatch with an invalid name exits 1"
	e2e workflow_dispatch "" "../x"
	((rc == 1)) && [[ -z $out && $(<"$errf") == "detect-images: invalid image folder name: "* ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	t AC-008 "e2e git diff failure exits 1"
	E2E_DIFF_RC=128 e2e pull_request "" ""
	((rc == 1)) && [[ -z $out && $(<"$errf") == "detect-images: "* ]] || bad "rc $rc, out '$out', stderr: $(<"$errf")"
	unset -f git
	command -v rm >/dev/null && rm -rf "$fx"
else
	echo "skip detect-images e2e: no mkdir on this PATH"
fi
t AC-004 "the script file is executable"
[[ -x $script ]] || bad "$script must have mode 755"

((fail)) || echo "ok detect-images: every case passed"
exit "$fail"
