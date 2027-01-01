#!/usr/bin/bash
# Runs the inline script of the scope job of .github/workflows/ci.yml (specs/007-feiyi-image AC-020, AC-019, SC-003)
# against a stub git. tests/repo.sh checks the text of the job; nothing else executes the shell it carries, and this
# script is what stops an auto-merged bump from carrying a third path. Bash builtins only: the rows run in dilu-runner,
# which has no git, so git is a function that prints canned paths and records its arguments.
set -uo pipefail
cd "${0%/*}/.." || exit 1

workflow=.github/workflows/ci.yml
fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL $cur: $*"
	fail=1
}

# pull the run: block of the job named scope out of the real workflow
block="" in_job=0 in_run=0
while IFS= read -r line; do
	if ((!in_job)); then
		[[ $line == '  scope:' ]] && in_job=1
		continue
	fi
	if ((in_run)); then
		if [[ $line == '          '* ]]; then
			block+="${line:10}"$'\n'
			continue
		fi
		[[ -z $line ]] && continue
		break
	fi
	[[ $line == '  '[a-z]*:* && $line != '    '* ]] && break
	[[ $line == '        run: |' ]] && in_run=1
done <"$workflow"
if [[ -z $block ]]; then
	echo "FAIL could not find the run: block of the scope job in $workflow"
	exit 1
fi

# git runs inside $( ), so a record kept in a variable would be lost: a wrong command line prints a marker instead
GIT_OUT="" GIT_RC=0
git() {
	if [[ $* != 'diff --name-only --no-renames origin/main...HEAD' ]]; then
		printf 'git called with the wrong arguments\n'
		return 2
	fi
	((GIT_RC == 0)) && printf '%s' "$GIT_OUT"
	return "$GIT_RC"
}

# run_scope HEAD_REF PATHS RC: PATHS is what git diff would print (without the final newline); a failing git prints nothing
run_scope() {
	GIT_OUT=$2 GIT_RC=${3:-0}
	if [[ -n $2 ]]; then GIT_OUT+=$'\n'; fi
	(
		HEAD_REF=$1
		eval "$block"
	) >/dev/null 2>&1
	RC=$?
}

T=docker-images/feiyi/tags V=docker-images/feiyi/versions.env

t "AC-020 the bump branch with exactly the two paths passes"
run_scope bot/feiyi-versions "$T"$'\n'"$V"
((RC == 0)) || bad "rc $RC (also fails when git is called with other arguments)"

t "AC-020 a third path fails"
run_scope bot/feiyi-versions "$T"$'\n'"$V"$'\n'.github/workflows/ci.yml
((RC == 1)) || bad "rc $RC"

t "AC-020 a third path that sorts first fails"
run_scope bot/feiyi-versions ".github/workflows/ci.yml"$'\n'"$T"$'\n'"$V"
((RC == 1)) || bad "rc $RC"

t "AC-020 only versions.env fails"
run_scope bot/feiyi-versions "$V"
((RC == 1)) || bad "rc $RC"

t "AC-020 only tags fails"
run_scope bot/feiyi-versions "$T"
((RC == 1)) || bad "rc $RC"

t "AC-020 an empty diff fails"
run_scope bot/feiyi-versions ""
((RC == 1)) || bad "rc $RC"

t "AC-020 a path next to the two that only shares their prefix fails"
run_scope bot/feiyi-versions "$T"$'\n'"$V"$'\n'"docker-images/feiyi/versions.env.bak"
((RC == 1)) || bad "rc $RC"

t "AC-020 a different folder with the same file names fails"
run_scope bot/feiyi-versions "docker-images/other/tags"$'\n'"$V"
((RC == 1)) || bad "rc $RC"

t "AC-020 git failing on the bump branch fails closed"
run_scope bot/feiyi-versions "$T"$'\n'"$V" 128
((RC == 1)) || bad "rc $RC (git exited 128 and printed nothing)"

t "AC-020 another branch passes without calling git"
run_scope feature/x ".github/workflows/ci.yml" 128
((RC == 0)) || bad "rc $RC (git must not matter off the bump branch)"

t "AC-020 branch names that only resemble the bump branch pass"
for ref in bot/feiyi-versions2 xbot/feiyi-versions bot/feiyi-version BOT/feiyi-versions main ""; do
	run_scope "$ref" "unrelated" 128
	((RC == 0)) || bad "ref $(printf '%q' "$ref"): rc $RC"
done

# 023 S2a: Tailscale opens no bump pull requests, so its old bot branch names get no rule and no git call.
for ref in bot/tailscale-version bot/tailscale-image; do
	t "023 $ref is an ordinary branch"
	run_scope "$ref" ".github/workflows/ci.yml" 128
	((RC == 0)) || bad "rc $RC"
done
t "023 the scope job names no tailscale bump"
[[ $block != *tailscale* ]] || bad "the block still names tailscale"

((fail)) && exit 1
echo "ok scope-job"
