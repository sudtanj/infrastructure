#!/usr/bin/bash
# CI helper for the self-hosted runner (specs/002-vm-gh-runner). Runs in dilu-runner, which has bash
# builtins and the private curl, so every pause, parse and clock read below is a builtin.
#   token:  checks the runner repository, prints one line (a registration token, or empty when the
#           runner is already online). On a scheduled run it then fails with 27 when a runner release
#           newer than the Dockerfile pin has been out for more than 45 days.
#   online: polls until the runner shows online (24 polls, 5 s apart).
# Input: GH_RUNNER_PAT, GH_RUNNER_REPO (owner/name); optional GH_RUNNER_NAME, GH_RUNNER_CURL,
# GH_RUNNER_NOW (epoch seconds), GH_RUNNER_DOCKERFILE; from Actions GITHUB_REPOSITORY, GITHUB_EVENT_NAME.
# Exit: 0 ok, 2 bad input, 20 PAT rejected, 21 not found, 22 other status, 23 unexpected body,
# 24 not online, 25 repository public, 26 repository is this one, 27 version pin behind.
# Nothing from a response is printed, and the PAT only ever travels on curl's stdin config.
set -euo pipefail
LC_ALL=C

readonly api=https://api.github.com
readonly max_age=$((45 * 86400))
readonly polls=24

msg() { printf 'gh-runner: %s\n' "$*" >&2; }
die() { # code text
	msg "$2"
	exit "$1"
}

# call METHOD URL AUTH: sets status and body. Only the PAT call sends the PAT, on a config read from stdin.
call() {
	local method=$1 url=$2 auth=$3 resp rc=0
	local -a args=(--proto '=https' --noproxy '*' -sS --max-time 20 --retry 2
		-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28'
		-w '\n%{http_code}')
	[[ $method == GET ]] || args+=(-X "$method")
	if [[ $auth == auth ]]; then
		resp=$(printf 'header = "Authorization: Bearer %s"\n' "$pat" | "$curl" "${args[@]}" -K - "$url" 2>/dev/null) || rc=$?
	else
		resp=$("$curl" "${args[@]}" "$url" 2>/dev/null) || rc=$?
	fi
	((rc == 0)) || die 22 "GitHub did not answer (curl $rc)"
	status=${resp##*$'\n'}
	body=${resp%$'\n'*}
	[[ $status =~ ^[0-9]{3}$ ]] || die 22 "GitHub answered with no status"
}

# expect CODE: maps any other status to its exit code.
expect() {
	case $status in
	"$1") ;;
	401 | 403) die 20 "PAT rejected or lacks Administration access" ;;
	404) die 21 "repository not found or PAT cannot see it" ;;
	*) die 22 "GitHub answered $status" ;;
	esac
}

# epoch_of Y M D h m s: seconds since 1970 for a UTC time (days from the calendar day).
epoch_of() {
	local y=$((10#$1 - (10#$2 <= 2))) m=$((10#$2)) d=$((10#$3)) era yoe doy doe
	era=$((y / 400))
	yoe=$((y - era * 400))
	doy=$(((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1))
	doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
	echo $(((era * 146097 + doe - 719468) * 86400 + 10#$4 * 3600 + 10#$5 * 60 + 10#$6))
}

# version_number A.B.C: a number that sorts like the version.
version_number() {
	local IFS=.
	local -a p
	read -r -a p <<<"$1"
	echo $((10#${p[0]} * 1000000000000 + 10#${p[1]} * 1000000 + 10#${p[2]}))
}

# pinned_version: RUNNER_VERSION from the Dockerfile, or exit 2.
pinned_version() {
	local line
	local -a lines
	mapfile -t lines <"$dockerfile"
	for line in "${lines[@]}"; do
		if [[ $line =~ ^ARG[[:space:]]+RUNNER_VERSION=([0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6})$ ]]; then
			echo "${BASH_REMATCH[1]}"
			return
		fi
	done
	die 2 "RUNNER_VERSION in the Dockerfile is missing or not x.y.z"
}

# version_check PIN: exit 27 when the oldest stable release newer than PIN is over 45 days old.
version_check() {
	local pin_n rest chunk v best=-1 best_at=0 at now
	pin_n=$(version_number "$1")
	call GET "$api/repos/actions/runner/releases?per_page=10" none
	expect 200
	rest=$body
	while [[ $rest == *'"tag_name"'* ]]; do
		rest=${rest#*'"tag_name"'}
		chunk=${rest%%'"tag_name"'*}
		[[ $chunk =~ ^[[:space:]]*:[[:space:]]*\"v?([0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6})\" ]] || continue
		v=${BASH_REMATCH[1]}
		[[ $chunk =~ \"draft\"[[:space:]]*:[[:space:]]*true ]] && continue
		[[ $chunk =~ \"prerelease\"[[:space:]]*:[[:space:]]*true ]] && continue
		[[ $chunk =~ \"published_at\"[[:space:]]*:[[:space:]]*\"([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z\" ]] || continue
		at=$(epoch_of "${BASH_REMATCH[@]:1:6}")
		v=$(version_number "$v")
		((v > pin_n)) || continue
		if ((best < 0 || v < best)); then
			best=$v
			best_at=$at
		fi
	done
	((best >= 0)) || return 0
	printf -v now '%(%s)T' -1
	now=${GH_RUNNER_NOW:-$now}
	((now - best_at > max_age)) && die 27 "runner version pin is behind, bump it"
	return 0
}

# is_online: the runner list in $body has our runner with status online.
is_online() {
	local re='"name"[[:space:]]*:[[:space:]]*"'${name//./\\.}'"[^][{}]*"status"[[:space:]]*:[[:space:]]*"online"'
	[[ $body =~ $re ]]
}

# list_runners: asks for our runner by name and checks the status.
list_runners() {
	call GET "$api/repos/$repo/actions/runners?name=$name&per_page=100" auth
	expect 200
}

main() {
	local mode=${1:-} token=""
	local re_pat='^[A-Za-z0-9_]{20,255}$'
	local re_repo='^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$'
	local re_name='^[A-Za-z0-9_.-]{1,100}$'
	[[ $mode == token || $mode == online ]] || die 2 "usage: gh-runner-api.sh token|online"
	pat=${GH_RUNNER_PAT:-}
	unset GH_RUNNER_PAT
	repo=${GH_RUNNER_REPO:-}
	name=${GH_RUNNER_NAME:-gce-e2micro}
	curl=${GH_RUNNER_CURL:-/usr/local/libexec/dilu/curl}
	dockerfile=${GH_RUNNER_DOCKERFILE:-docker-images/gh-runner/Dockerfile}
	[[ $pat =~ $re_pat ]] || die 2 "GH_RUNNER_PAT is missing or malformed"
	[[ $repo =~ $re_repo && ${repo%%/*} != .. && ${repo##*/} != .. ]] || die 2 "GH_RUNNER_REPO is missing or malformed"
	[[ $name =~ $re_name ]] || die 2 "GH_RUNNER_NAME is malformed"

	if [[ $mode == online ]]; then
		local i
		for ((i = 1; i <= polls; i++)); do
			list_runners
			is_online && return 0
			((i == polls)) || read -r -t 5 <> <(:) || true
		done
		die 24 "runner not online"
	fi

	local pin="" scheduled=0 infra=${GITHUB_REPOSITORY:-}
	[[ ${GITHUB_EVENT_NAME:-} == schedule ]] && scheduled=1
	[[ -z $infra || ${repo,,} != "${infra,,}" ]] || die 26 "refusing to use this repository as the runner repository"
	((scheduled == 0)) || pin=$(pinned_version)

	call GET "$api/repos/$repo" auth
	expect 200
	[[ $body =~ \"private\"[[:space:]]*:[[:space:]]*(true|false) ]] || die 23 "repository answer has no private flag"
	[[ ${BASH_REMATCH[1]} == true ]] || die 25 "repository is public, refusing"

	list_runners
	if ! is_online; then
		call POST "$api/repos/$repo/actions/runners/registration-token" auth
		expect 201
		[[ $body =~ \"token\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9_=-]{10,200})\" ]] || die 23 "token answer has no token"
		token=${BASH_REMATCH[1]}
	fi
	printf '%s\n' "$token"
	((scheduled == 0)) || version_check "$pin"
}
main "$@"
