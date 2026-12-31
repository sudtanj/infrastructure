#!/usr/bin/bash
# The daily Tailscale bump (specs/022-opi-tailscale, S3). The version step proposes a newer stable release, Go patch
# or base digest on bot/tailscale-version; the pin step proposes the published image of main's version on
# bot/tailscale-image. It never merges. Reads REPO, GITHUB_SHA, GITHUB_STEP_SUMMARY, WORK (a scratch folder),
# TAILSCALE_DIR and PIN_FILE. Sourced: defines functions only.
dir=${BASH_SOURCE[0]%/*}
# shellcheck source=scripts/ci/feiyi-pins.sh
source "$dir/feiyi-pins.sh"
# shellcheck source=scripts/ci/feiyi-io.sh
source "$dir/feiyi-io.sh"

version_branch=bot/tailscale-version
image_branch=bot/tailscale-image
version_paths="docker-images/tailscale/versions.env docker-images/tailscale/go.mod docker-images/tailscale/go.sum docker-images/tailscale/tags"
image_paths=scripts/opi/tailscale.image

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
io_golang_digest() { timeout 60 docker buildx imagetools inspect "golang:$1-alpine" --format '{{.Manifest.Digest}}'; }
io_distroless_digest() { timeout 60 docker buildx imagetools inspect gcr.io/distroless/static-debian13 --format '{{.Manifest.Digest}}'; }
# io_go_get GOVER GOHEX vX.Y.Z DIR: resolves the two packages into DIR/go.mod and DIR/go.sum. No upstream code runs.
io_go_get() {
	timeout 600 docker run --rm --cap-drop ALL --security-opt no-new-privileges --user "$UID:${GROUPS[0]}" \
		-v "$4:/src" -w /src -e HOME=/tmp -e CGO_ENABLED=0 -e GOTOOLCHAIN=local \
		-e GOPROXY=https://proxy.golang.org -e GOSUMDB=sum.golang.org \
		"golang:$1-alpine@sha256:$2" go get -tool "tailscale.com/cmd/tailscaled@$3" "tailscale.com/cmd/featuretags@$3"
}

# the SHA of the remote branch, or nothing when it does not exist
io_branch_sha() {
	local out
	out=$(io_git ls-remote origin "refs/heads/$1") || return 1
	[[ -z $out ]] || printf '%s\n' "${out%%[[:space:]]*}"
}
# drops whatever a failed step left uncommitted in the tree
io_branch_switch() { io_git switch --quiet --discard-changes -C "$1" main; }
io_branch_paths() { io_git diff --name-only --no-renames main; }
io_branch_commit() {
	local email
	printf -v email '%s@%s' '41898282+github-actions[bot]' users.noreply.github.com
	io_git -c user.name='github-actions[bot]' -c user.email="$email" commit --quiet --all --message "$1"
}
io_branch_push() { io_git push --quiet --force-with-lease="$1:$2" origin "HEAD:refs/heads/$1"; }
# lines "<number> <cross-repository 0/1> <author login> <head SHA>" of the open pull requests of BRANCH
io_pr_list() {
	io_gh pr list --repo "$REPO" --head "$1" --state open --json number,isCrossRepository,author,headRefOid \
		--jq '.[] | "\(.number) \(if .isCrossRepository then 1 else 0 end) \(.author.login) \(.headRefOid)"'
}
io_pr_create() { io_gh pr create --repo "$REPO" --base main --head "$1" --title "$2" --body "$3"; }
# lines "<run id> <event> <status> <conclusion or -> <head SHA> <run title>" of docker-images.yml on main, newest first
io_image_runs() {
	io_gh api "repos/$REPO/actions/workflows/docker-images.yml/runs?branch=main&per_page=100" \
		--jq '.workflow_runs[] | "\(.id) \(.event) \(.status) \(.conclusion // "-") \(.head_sha) \(.display_title)"'
}
# the file of the tailscale-digest artifact of run ID. Exit 4 when the run has none, or it expired.
io_image_record() (
	count=$(io_gh api "repos/$REPO/actions/runs/$1/artifacts?per_page=100" \
		--jq '[.artifacts[] | select(.name == "tailscale-digest" and (.expired | not))] | length') || exit 1
	[[ $count != 0 ]] || exit 4
	tmp=$(mktemp -d) || exit 1
	trap 'rm -rf "$tmp"' EXIT
	io_gh run download "$1" --repo "$REPO" --name tailscale-digest --dir "$tmp" || exit 1
	record=$(<"$tmp/tailscale-digest") || exit 1
	printf '%s\n' "$record"
)

# bump_err and bump_note print a workflow annotation; the optional second argument is outside text, shown through %q.
bump_err() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::error::tailscale-bump: %s%s\n' "$1" "$q"
}
bump_note() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::notice::tailscale-bump: %s%s\n' "$1" "$q"
}

# bump_read VAR FILE: the whole file, final newline included.
bump_read() {
	[[ -f $2 ]] || { bump_err "missing file" "$2"; return 1; }
	IFS= read -r -d '' "$1" <"$2"
	return 0
}

# bump_propose BRANCH ALLOWED TITLE BODY: commits the files written on BRANCH if every changed path is in ALLOWED,
# pushes under a lease, keeps or opens the one pull request and dispatches its checks. A branch that already holds
# the same tree is neither pushed nor dispatched again.
bump_propose() {
	local branch=$1 allowed=" $2 " title=$3 body=$4 paths path lease list line
	local head new_tree remote_tree pushed=1 ours=0 others=0 rc=0
	paths=$(io_branch_paths) || { bump_err "could not list the changed paths of $branch"; return 1; }
	[[ -n $paths ]] || { bump_err "nothing changed on $branch"; return 1; }
	while IFS= read -r path; do
		[[ $allowed == *" $path "* ]] || { bump_err "refusing to commit a path the job does not own:" "$path"; return 1; }
	done <<<"$paths"
	io_branch_commit "$title" || { bump_err "could not commit on $branch"; return 1; }
	lease=$(io_branch_sha "$branch") || { bump_err "could not read the remote $branch"; return 1; }
	if [[ -n $lease ]] && head=$(io_git_head_sha) && new_tree=$(io_git_tree_of "$head") &&
		remote_tree=$(io_git_tree_of "$lease") && [[ -n $new_tree && $new_tree == "$remote_tree" ]]; then
		pushed=0
	else
		io_branch_push "$branch" "$lease" || { bump_err "could not push $branch (the lease may have been lost)"; return 1; }
	fi

	list=$(io_pr_list "$branch") || { bump_err "could not list the pull requests of $branch"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^[0-9]+\ 0\ app/github-actions\  ]] && ((ours++))
		[[ $line =~ ^[0-9]+\ 0\  ]] && ((others++))
	done <<<"$list"
	((ours <= 1)) || { bump_err "found $ours open pull requests of ours for $branch"; return 1; }
	if ((ours == 0)) && ! io_pr_create "$branch" "$title" "$body"; then
		if ((others)); then
			bump_note "kept the pull request already open for $branch"
		else
			printf 'Open the pull request by hand: https://github.com/%s/compare/main...%s\n' "$REPO" "$branch" >>"$GITHUB_STEP_SUMMARY"
			bump_err "could not create the pull request of $branch (is Actions allowed to create pull requests?)"
			rc=1
		fi
	fi
	((pushed)) || return "$rc"

	io_gh_dispatch ci.yml "$branch" || { bump_err "could not dispatch ci.yml on $branch"; rc=1; }
	if [[ $branch == "$version_branch" ]]; then
		io_gh_dispatch docker-images.yml "$branch" image=tailscale || { bump_err "could not dispatch docker-images.yml on $branch"; rc=1; }
	fi
	return "$rc"
}

# bump_version PINNED: the version step. PINNED is TAILSCALE_VERSION on main.
bump_version() {
	local ver=$1 folder=${TAILSCALE_DIR:-docker-images/tailscale}
	local rel new minor upmod line goline="" gomin vers gover="" godig distless module
	local env tags mod sum old_env old_tags old_mod old_sum title body

	rel=$(io_ts_release) && [[ -n $rel ]] || { bump_err "could not read the latest release"; return 1; }
	# only this exact shape lets the tag into a shell word, go get or a pull request
	if [[ $rel =~ ^0\ 0\ v(1\.[0-9]+\.[0-9]+)$ ]]; then
		new=${BASH_REMATCH[1]}
		minor=${new#1.}
		minor=${minor%.*}
		ver_cmp "$new" "$ver"
		if [[ $minor == *[02468] ]] && ((REPLY >= 0)); then
			ver=$new
		else
			bump_note "keeping $ver, the latest release is unstable or older:" "$rel"
		fi
	else
		bump_note "keeping $ver, the latest release is not a stable one:" "$rel"
	fi

	upmod=$(io_ts_gomod "v$ver") || { bump_err "could not read the go.mod of v$ver"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^go[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]] && goline=${BASH_REMATCH[1]}
	done <<<"$upmod"
	[[ -n $goline ]] || { bump_err "the go.mod of v$ver has no readable go line"; return 1; }
	gomin=$goline
	[[ $gomin == *.*.* ]] || gomin+=.0

	vers=$(io_go_versions) || { bump_err "could not list the Go versions"; return 1; }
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
	[[ -n $gover ]] || { bump_err "no stable Go at or above $goline"; return 1; }

	godig=$(io_golang_digest "$gover") && [[ $godig =~ ^sha256:[0-9a-f]{64}$ ]] ||
		{ bump_err "no digest for golang:$gover-alpine" "$godig"; return 1; }
	distless=$(io_distroless_digest) && [[ $distless =~ ^sha256:[0-9a-f]{64}$ ]] ||
		{ bump_err "no digest for the distroless base" "$distless"; return 1; }

	bump_read old_env "$folder/versions.env" && bump_read old_tags "$folder/tags" &&
		bump_read old_mod "$folder/go.mod" && bump_read old_sum "$folder/go.sum" || return 1

	# go get starts from a go.mod with no requirement; upstream's go line keeps the result stable from day to day
	[[ $old_mod =~ (^|$'\n')(module[[:space:]][^$'\n']+) ]] || { bump_err "go.mod has no module line"; return 1; }
	module=${BASH_REMATCH[2]}
	printf '%s\n\ngo %s\n' "$module" "$goline" >"$WORK/go.mod" && : >"$WORK/go.sum" || { bump_err "cannot write to" "$WORK"; return 1; }
	io_go_get "$gover" "${godig#sha256:}" "v$ver" "$WORK" || { bump_err "go get of v$ver failed"; return 1; }
	bump_read mod "$WORK/go.mod" && bump_read sum "$WORK/go.sum" || return 1
	[[ -n $mod && -n $sum ]] || { bump_err "go get left an empty go.mod or go.sum"; return 1; }
	while IFS= read -r line; do
		[[ ! $line =~ ^[[:space:]]*(replace|exclude)([[:space:]]|\(|$) ]] ||
			{ bump_err "the new go.mod has a replace or exclude directive:" "$line"; return 1; }
	done <<<"$mod"

	printf -v env 'TAILSCALE_VERSION=%s\nGO_VERSION=%s\nGOLANG_SHA256=%s\nDISTROLESS_SHA256=%s\n' \
		"$ver" "$gover" "${godig#sha256:}" "${distless#sha256:}"
	printf -v tags '%s\n' "$ver"
	[[ $env != "$old_env" || $tags != "$old_tags" || $mod != "$old_mod" || $sum != "$old_sum" ]] || return 0

	io_branch_switch "$version_branch" || { bump_err "could not switch to $version_branch"; return 1; }
	printf '%s' "$env" >"$folder/versions.env" && printf '%s' "$tags" >"$folder/tags" &&
		printf '%s' "$mod" >"$folder/go.mod" && printf '%s' "$sum" >"$folder/go.sum" ||
		{ bump_err "cannot write the new files to" "$folder"; return 1; }
	title="tailscale: bump pins for $ver"
	printf -v body 'Pins proposed by the daily checker (versions.env):\n\n```\n%s```\n' "$env"
	bump_propose "$version_branch" "$version_paths" "$title" "$body"
}

# bump_pin VERSION: the pin step, for the VERSION on main. A digest comes only from a publish record of this
# repository, checked against the registry's sha- tag, never from the :VERSION tag.
bump_pin() {
	local ver=$1 pin=${PIN_FILE:-scripts/opi/tailscale.image}
	local runs line id head record rc published run_id="" digest="" sha="" got want old

	[[ -f $pin ]] || return 0
	# only asks whether the version is published; 4 is "no"
	io_registry_digest "$ver" sudtanj/tailscale >/dev/null
	rc=$?
	((rc == 0 || rc == 4)) || { bump_err "could not ask the registry for sudtanj/tailscale:$ver"; return 1; }
	published=$((rc == 0))
	runs=$(io_image_runs) || { bump_err "could not list the image runs"; return 1; }
	if ((published)); then
		while IFS= read -r line; do
			[[ $line =~ ^([0-9]+)\ (push|workflow_dispatch)\ completed\ success\ ([0-9a-f]{40})(\ |$) ]] || continue
			id=${BASH_REMATCH[1]} head=${BASH_REMATCH[3]}
			record=$(io_image_record "$id")
			rc=$?
			((rc != 4)) || continue
			((rc == 0)) || { bump_err "could not read the record of run $id"; return 1; }
			if [[ ! $record =~ ^([0-9]+\.[0-9]+\.[0-9]+)\ (sha256:[0-9a-f]{64})\ ([0-9a-f]{40})$ ]]; then
				bump_note "ignored a malformed record of run $id:" "$record"
			elif [[ ${BASH_REMATCH[3]} != "$head" ]]; then
				bump_note "ignored a record of run $id that names another commit:" "$record"
			elif [[ ${BASH_REMATCH[1]} == "$ver" ]]; then
				run_id=$id digest=${BASH_REMATCH[2]} sha=${BASH_REMATCH[3]}
				break
			fi
		done <<<"$runs"
	fi
	if [[ -n $run_id ]]; then
		got=$(io_registry_digest "sha-${sha:0:12}" sudtanj/tailscale)
		rc=$?
		((rc == 0 || rc == 4)) || { bump_err "could not read the digest of sha-${sha:0:12}"; return 1; }
		((rc == 0)) || run_id=""
	fi

	if [[ -z $run_id ]]; then
		# artifacts expire: a published version that the pin already names needs no rebuild
		bump_read old "$pin" || return 1
		((!published)) || [[ $old != "docker.io/sudtanj/tailscale:$ver@"* ]] || return 0
		while IFS= read -r line; do
			[[ ! $line =~ ^[0-9]+\ workflow_dispatch\ completed\ [^\ ]+\ ([0-9a-f]{40})\ docker\ images\ tailscale$ || ${BASH_REMATCH[1]} != "$GITHUB_SHA" ]] ||
				{ bump_err "$ver is still not published after a dispatch on this commit"; return 1; }
		done <<<"$runs"
		bump_note "$ver has no usable published image, dispatching the publish on main"
		io_gh_dispatch docker-images.yml main image=tailscale || { bump_err "could not dispatch docker-images.yml on main"; return 1; }
		return 0
	fi

	[[ $got == "$digest" ]] || { bump_err "the registry digest of sha-${sha:0:12} differs from the record of run $run_id"; return 1; }
	printf -v want 'docker.io/sudtanj/tailscale:%s@%s\n' "$ver" "$digest"
	bump_read old "$pin" || return 1
	[[ $old != "$want" ]] || return 0
	io_branch_switch "$image_branch" || { bump_err "could not switch to $image_branch"; return 1; }
	printf '%s' "$want" >"$pin" || { bump_err "cannot write" "$pin"; return 1; }
	bump_propose "$image_branch" "$image_paths" "tailscale: pin the $ver image" \
		"Published by https://github.com/$REPO/actions/runs/$run_id"
}

bump_main() {
	local env rc=0
	: "${REPO:?REPO is not set}" "${GITHUB_SHA:?}" "${GITHUB_STEP_SUMMARY:?}" "${WORK:?WORK is not set}"
	bump_read env "${TAILSCALE_DIR:-docker-images/tailscale}/versions.env" || return 1
	[[ $env =~ (^|$'\n')TAILSCALE_VERSION=([0-9]+\.[0-9]+\.[0-9]+)($'\n'|$) ]] ||
		{ bump_err "versions.env has no TAILSCALE_VERSION=x.y.z"; return 1; }
	env=${BASH_REMATCH[2]}
	# a failed version step does not hold back the pin of what is already on main
	bump_version "$env" || rc=1
	bump_pin "$env" || rc=1
	return "$rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	bump_main
	exit
fi
