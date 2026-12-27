#!/usr/bin/bash
# Proposes the candidate pins: pushes bot/feiyi-versions with the two candidate files, finds or opens the one
# pull request, enables squash auto-merge when AUTOMERGE is exactly "true" and the ruleset requires test, build
# and scope, and dispatches ci.yml and docker-images.yml on the branch unless those checks already ran or are
# running on its head. Reads REPO, OWNER, AUTOMERGE, OUT (the candidate files) and FEIYI_DIR (the working-tree
# folder they are written to). Sourced: defines functions only.
dir=${BASH_SOURCE[0]%/*}
# shellcheck source=scripts/ci/feiyi-io.sh
source "$dir/feiyi-io.sh"

paths_ok=$'docker-images/feiyi/tags\ndocker-images/feiyi/versions.env'
branch=bot/feiyi-versions

# perr, pwarn and pnotice print a workflow annotation; the optional second argument is upstream text, shown through %q.
perr() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::error::feiyi-propose: %s%s\n' "$1" "$q"
}
pwarn() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::warning::feiyi-propose: %s%s\n' "$1" "$q"
}
pnotice() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::notice::feiyi-propose: %s%s\n' "$1" "$q"
}

# is_two_paths TEXT: TEXT is exactly the two feiyi paths, one per line, in either order.
is_two_paths() {
	case $1 in
	"$paths_ok" | $'docker-images/feiyi/versions.env\ndocker-images/feiyi/tags') return 0 ;;
	esac
	return 1
}

# find_pr SHA: sets pr_number to the one open pull request that is ours, pr_count to how many are. Ours is a
# same-repository pull request by the Actions bot whose head is SHA: a fork can use the same branch name.
find_pr() {
	local list line
	pr_number="" pr_count=0
	list=$(io_gh_pr_list) || { perr "could not list the pull requests of $branch"; return 1; }
	while IFS= read -r line; do
		[[ -n $line ]] || continue
		if [[ $line =~ ^([0-9]{1,9})\ 0\ app/github-actions\ ([0-9a-f]{40})$ && ${BASH_REMATCH[2]} == "$1" ]]; then
			pr_number=$((10#${BASH_REMATCH[1]}))
			((pr_count++))
		else
			pwarn "ignored a pull request line that is not ours:" "$line"
		fi
	done <<<"$list"
	return 0
}

propose_main() {
	local owner=${OWNER:?OWNER is not set} automerge=${AUTOMERGE:-}
	local out=${OUT:?OUT is not set} feiyi_dir=${FEIYI_DIR:-docker-images/feiyi}
	local red=0 remote="" sha="" tree_head tree_remote paths env tags body i check missing="" rules rc
	local runs line name status conclusion
	local pr_number pr_count
	local -A satisfied=()

	: "${REPO:?REPO is not set}"

	remote=$(io_git_remote_sha) || { perr "could not read the remote $branch"; return 1; }
	io_git_switch_branch || { perr "could not switch to $branch"; return 1; }
	IFS= read -r -d '' env <"$out/versions.env"
	IFS= read -r -d '' tags <"$out/tags"
	printf '%s' "$env" >"$feiyi_dir/versions.env" && printf '%s' "$tags" >"$feiyi_dir/tags" ||
		{ perr "cannot write the candidate files to" "$feiyi_dir"; return 1; }
	paths=$(io_git_changed_paths) || { perr "could not list the changed paths"; return 1; }
	is_two_paths "$paths" || { perr "the change touches paths other than the two pin files:" "$paths"; return 1; }
	io_git_commit || { perr "could not commit the pins"; return 1; }
	sha=$(io_git_head_sha) || { perr "could not read the commit SHA"; return 1; }
	if [[ -n $remote ]] && tree_head=$(io_git_tree_of "$sha") && tree_remote=$(io_git_tree_of "$remote") &&
		[[ -n $tree_head && $tree_head == "$tree_remote" ]]; then
		sha=$remote
	else
		io_git_push "$remote" || { perr "could not push $branch (the lease may have been lost)"; return 1; }
	fi

	find_pr "$sha" || return 1
	# gh pr list can lag behind a fresh push, so look a few times before creating
	for i in 1 2 3; do
		((pr_count)) && break
		io_sleep 5
		find_pr "$sha" || return 1
	done
	if ((pr_count == 0)); then
		printf -v body 'Pins proposed by the daily checker (versions.env):\n\n```\n%s```\n' "$env"
		if io_gh_pr_create "$owner" "feiyi: bump pins" "$body"; then
			for i in 1 2 3; do
				io_sleep 5
				find_pr "$sha" || return 1
				((pr_count)) && break
			done
		else
			# a lagging list can also make create fail with "already exists"
			find_pr "$sha" || return 1
			((pr_count)) || { perr "could not create the pull request"; return 1; }
		fi
	fi
	((pr_count == 1)) || { perr "expected one pull request of ours for $branch, found $pr_count"; return 1; }

	paths=$(io_gh_pr_files "$pr_number") || { perr "could not list the files of pull request $pr_number"; return 1; }
	is_two_paths "$paths" || { perr "pull request $pr_number changes files other than the two pin files:" "$paths"; return 1; }

	rules=$(io_gh_required_checks)
	rc=$?
	for check in test build scope; do
		[[ $'\n'$rules$'\n' == *$'\n'"$check 15368"$'\n'* ]] || missing+=" $check"
	done
	pnotice "required checks of main (name, integration id):" "${rules//$'\n'/, }"
	if [[ $automerge == true ]]; then
		if ((rc != 0)); then
			perr "could not read the ruleset of main: no auto-merge"
			red=1
		elif [[ -n $missing ]]; then
			perr "the ruleset of main does not require these checks from GitHub Actions, so no auto-merge:$missing"
			red=1
		else
			io_gh_pr_merge_auto "$pr_number" "$sha" ||
				{ perr "could not enable auto-merge on pull request $pr_number: check that Allow auto-merge is on"; red=1; }
		fi
	fi

	if runs=$(io_gh_check_runs "$sha"); then
		while IFS= read -r line; do
			[[ $line =~ ^([^\ ]+)\ ([a-z_]+)\ ([^\ ]+)$ ]] || continue
			name=${BASH_REMATCH[1]} status=${BASH_REMATCH[2]} conclusion=${BASH_REMATCH[3]}
			if [[ $status == queued || $status == in_progress || ($status == completed && $conclusion == success) ]]; then
				satisfied[$name]=1
			fi
		done <<<"$runs"
		if [[ -z ${satisfied[test]:-} || -z ${satisfied[build]:-} || -z ${satisfied[scope]:-} ]]; then
			io_gh_dispatch ci.yml "$branch" || { perr "could not dispatch ci.yml"; red=1; }
			io_gh_dispatch docker-images.yml "$branch" image=feiyi || { perr "could not dispatch docker-images.yml"; red=1; }
		fi
	else
		perr "could not read the check runs of $sha"
		red=1
	fi
	return "$red"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	propose_main "$@"
	exit
fi
