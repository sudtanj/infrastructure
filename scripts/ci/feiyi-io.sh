#!/usr/bin/bash
# Sourced, also by upstream-lib.sh. Every external tool of the feiyi checker (curl, gh, git, gpg, jq, sha256sum)
# lives in one small function here; the scripts call only these, and the tests replace them with stubs. These
# wrappers run only on the hosted runner and are proven by the first live run. Each prints the normalised lines
# the callers parse and exits non-zero on failure. $REPO is the repository (owner/name) and must be set for the
# io_gh_* calls.
# io_claude_manifest also needs sig_status_ok from feiyi-pins.sh.

io_now() { printf '%(%s)T\n' -1; }
io_sleep() { sleep "$1"; }

# io_fetch MAXTIME MAXSIZE URL: a plain GET to stdout, https only.
io_fetch() {
	curl --silent --show-error --location --proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time "$1" --max-filesize "$2" -- "$3"
}

io_gh() { timeout 60 gh "$@"; }
io_git() { timeout 120 git "$@"; }

# lines "<x.y.z> <epoch>" of every Claude Code version on npm
io_npm_versions() (
	set -o pipefail
	io_fetch 120 67108864 https://registry.npmjs.org/@anthropic-ai/claude-code |
		jq -r '.time | to_entries[] | select(.key | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))
			| "\(.key) \(.value | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)"'
)

# lines "<tag> <prerelease 0/1> <published epoch> <sha256 hex or ->" of the published Codex releases. GraphQL
# returns only these fields: the REST list carries every asset, and GitHub cancels a page of 100 releases.
io_codex_releases() {
	io_gh api graphql -f query='{repository(owner: "openai", name: "codex") {
		releases(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {nodes {
			tagName isDraft isPrerelease publishedAt
			releaseAssets(first: 1, name: "codex-x86_64-unknown-linux-musl.tar.gz") {nodes {digest}}}}}}' \
		--jq '.data.repository.releases.nodes[] | select(.isDraft | not)
		| "\(.tagName) \(if .isPrerelease then 1 else 0 end) \(.publishedAt | fromdateiso8601) \(
			[.releaseAssets.nodes[].digest // empty | sub("^sha256:"; "")] | first // "-")"'
}

# One line "<version> <sha256>" from the signed manifest of Claude Code VERSION. Exit 4 when the manifest is
# not there (404), 1 on any other failure, including a signature that is not from the pinned key.
io_claude_manifest() (
	local pin=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
	local base=https://downloads.claude.ai/claude-code-releases/$1 work code fpr status
	[[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
	work=$(mktemp -d) || exit 1
	trap 'rm -rf "$work"' EXIT
	code=$(curl --silent --show-error --proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time 30 --max-filesize 1048576 -o "$work/manifest.json" -w '%{http_code}' -- "$base/manifest.json")
	[[ $code == 404 ]] && exit 4
	[[ $code == 200 ]] || exit 1
	io_fetch 30 1048576 "$base/manifest.json.sig" >"$work/manifest.json.sig" || exit 1
	io_fetch 30 1048576 https://downloads.claude.ai/keys/claude-code.asc >"$work/key.asc" || exit 1
	export GNUPGHOME=$work/gnupg
	mkdir -m 700 "$GNUPGHOME" || exit 1
	gpg --batch --quiet --import "$work/key.asc" || exit 1
	fpr=$(gpg --batch --with-colons --fingerprint | while IFS=: read -r kind _ _ _ _ _ _ _ _ field _; do
		[[ $kind == fpr ]] && { printf '%s' "$field"; break; }
	done)
	[[ $fpr == "$pin" ]] || exit 1
	status=$(gpg --batch --status-fd 1 --verify "$work/manifest.json.sig" "$work/manifest.json" 2>/dev/null) || exit 1
	sig_status_ok "$status" "$pin" || exit 1
	jq -r '"\(.version) \(.platforms["linux-x64-musl"].checksum)"' "$work/manifest.json"
)

# one line "<64 hex> <name>" from the feiyi .sha256 release asset
io_feiyi_sha() {
	local body hash name rest
	body=$(io_fetch 30 1048576 https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl.sha256) || return 1
	read -r hash name rest <<<"$body"
	printf '%s %s%s\n' "$hash" "$name" "${rest:+ $rest}"
}

# the SHA-256 of the file at URL, as 64 hex digits
io_hash() (
	local file hash _
	file=$(mktemp) || exit 1
	trap 'rm -f "$file"' EXIT
	io_fetch 120 67108864 "$1" >"$file" || exit 1
	read -r hash _ < <(sha256sum "$file")
	printf '%s\n' "$hash"
)

# The HTTP status of a manifest HEAD for sudtanj/feiyi:TAG, read with an anonymous pull token. --fail makes curl
# exit 22 on a 404, but -w still prints the status, so the status is read whatever the exit code is.
io_registry_status() {
	local repo=sudtanj/feiyi token code
	token=$(io_fetch 30 1048576 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | jq -r '.token // empty') || return 1
	[[ -n $token ]] || return 1
	code=$(curl --silent --proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time 30 --max-filesize 1048576 --head -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json' -- "https://registry-1.docker.io/v2/$repo/manifests/$1")
	[[ $code =~ ^[0-9]{3}$ && $code != 000 ]] || return 1
	printf '%s\n' "$code"
}

# The manifest digest (sha256:...) of REPO:TAG (REPO defaults to sudtanj/feiyi), from the Docker-Content-Digest
# header of the same anonymous HEAD. Exit 4 when the tag is not there (404), 1 on any other failure.
io_registry_digest() {
	local repo=${2:-sudtanj/feiyi} token out code digest
	token=$(io_fetch 30 1048576 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | jq -r '.token // empty') || return 1
	[[ -n $token ]] || return 1
	out=$(curl --silent --proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time 30 --max-filesize 1048576 --head -o /dev/null -w '%{http_code} %header{docker-content-digest}' -H "Authorization: Bearer $token" -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json' -- "https://registry-1.docker.io/v2/$repo/manifests/$1")
	read -r code digest <<<"$out"
	[[ $code == 404 ]] && return 4
	[[ $code == 200 && -n $digest ]] || return 1
	printf '%s\n' "$digest"
}

io_git_remote_sha() {
	local out
	out=$(io_git ls-remote origin refs/heads/bot/feiyi-versions) || return 1
	# no output: the branch does not exist yet
	[[ -z $out ]] || printf '%s\n' "${out%%[[:space:]]*}"
}
io_git_switch_branch() { io_git switch -C bot/feiyi-versions main; }
io_git_changed_paths() { io_git diff --name-only main; }
io_git_commit() {
	local email
	printf -v email '%s@%s' '41898282+github-actions[bot]' users.noreply.github.com
	io_git -c user.name='github-actions[bot]' -c user.email="$email" commit --quiet --all --message 'feiyi: bump pins'
}
io_git_head_sha() { io_git rev-parse HEAD; }
io_git_tree_of() {
	io_git rev-parse --verify --quiet "$1^{tree}" ||
		{ io_git fetch --quiet --depth=1 origin "$1" && io_git rev-parse --verify --quiet "$1^{tree}"; }
}
io_git_push() { io_git push --quiet --force-with-lease=bot/feiyi-versions:"$1" origin HEAD:refs/heads/bot/feiyi-versions; }

# lines "<number> <cross-repository 0/1> <author login> <head SHA>"
io_gh_pr_list() {
	io_gh pr list --repo "$REPO" --head bot/feiyi-versions --state open --json number,isCrossRepository,author,headRefOid \
		--jq '.[] | "\(.number) \(if .isCrossRepository then 1 else 0 end) \(.author.login) \(.headRefOid)"'
}
io_gh_pr_create() { io_gh pr create --repo "$REPO" --base main --head bot/feiyi-versions --assignee "$1" --title "$2" --body "$3"; }
io_gh_pr_files() { io_gh pr view "$1" --repo "$REPO" --json files --jq '.files[].path'; }
# lines "<context> <integration id or ->" of the required status checks of main
io_gh_required_checks() {
	io_gh api "repos/$REPO/rules/branches/main" \
		--jq '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | "\(.context) \(.integration_id // "-")"'
}
io_gh_pr_merge_auto() { io_gh pr merge "$1" --repo "$REPO" --auto --squash --match-head-commit "$2"; }
# lines "<name> <status> <conclusion or ->"
io_gh_check_runs() {
	io_gh api "repos/$REPO/commits/$1/check-runs?per_page=100" --jq '.check_runs[] | "\(.name) \(.status) \(.conclusion // "-")"'
}
# io_gh_dispatch WORKFLOW REF [KEY=VALUE]
io_gh_dispatch() { io_gh workflow run "$1" --repo "$REPO" --ref "$2" ${3:+-f "$3"}; }
# lines "<event> <status> <created epoch> <head SHA>" of docker-images.yml runs on main created at or after SINCE (epoch)
io_gh_runs() {
	local TZ=UTC since
	printf -v since '%(%Y-%m-%dT%H:%M:%SZ)T' "$1"
	io_gh api -X GET "repos/$REPO/actions/workflows/docker-images.yml/runs" -f branch=main -f per_page=100 -f "created=>=$since" \
		--jq '.workflow_runs[] | select(.event == "workflow_dispatch" or .event == "push") | "\(.event) \(.status) \(.created_at | fromdateiso8601) \(.head_sha)"'
}
# lines "<status> <conclusion or -> <display title>" of docker-images.yml runs on main, newest first
io_gh_build_runs() {
	io_gh api -X GET "repos/$REPO/actions/workflows/docker-images.yml/runs" -f branch=main -f per_page=100 \
		--jq '.workflow_runs[] | "\(.status) \(.conclusion // "-") \(.display_title)"'
}
