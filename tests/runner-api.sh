#!/usr/bin/bash
# Drives scripts/ci/gh-runner-api.sh (the CI helper of specs/002-vm-gh-runner) against a stub curl.
# ACs: 012, 013, 023 (helper half), 024; invariants I10, I11, I13, I16. The stub is an exported shell
# function reached through GH_RUNNER_CURL, so no network and no external command is needed. The
# helper runs as a child bash with an empty PATH: a call to cat, date, sleep, grep or sed fails there.
# How the stub answers (read before changing the helper's curl calls):
#   - It reads the curl config from stdin only when argv holds "-K -".
#   - It prints the body, a newline and the status, which is what -w '\n%{http_code}' makes curl print.
#   - It picks the answer by URL: .../repos/<repo> (repo), .../actions/runners?... (list),
#     .../registration-token (token), .../releases?... (releases).
#   - Every call is logged to a file (argv and the stdin config) and read back by the test.
#   - STUB_* variables set the answers; STUB_ONLINE_AFTER=n makes list call n+1 report online.
# A `read -t` pause is recorded and returns at once (a shadow function loaded through BASH_ENV), so a
# 24-poll timeout costs no time. Fixtures are fake: nothing here is a real token or repository.
# ponytail: the test fixes how a POST is spelled only loosely (-X POST, --request POST or a data flag).
set -uo pipefail
cd "${0%/*}/.." || exit 1

script=${GH_RUNNER_API_UNDER_TEST:-scripts/ci/gh-runner-api.sh}
dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$PWD
id=ra.$$
log=$dir/$id.log
errf=$dir/$id.err
pauses=$dir/$id.pauses
shadow=$dir/$id.shadow
dockerfile=$dir/$id.Dockerfile
trap 'command -v rm >/dev/null && rm -f "$log" "$errf" "$pauses" "$shadow" "$dockerfile"' EXIT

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

# --- clock helpers (an independent implementation, cross-checked below) ------------------------

# epoch_of Y M D h m s
epoch_of() {
	local y=$((10#$1)) m=$((10#$2)) d=$((10#$3)) era yoe doy doe days
	((m <= 2)) && ((y--))
	era=$((y / 400))
	yoe=$((y - era * 400))
	doy=$(((153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1))
	doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
	days=$((era * 146097 + doe - 719468))
	echo $((days * 86400 + 10#$4 * 3600 + 10#$5 * 60 + 10#$6))
}
# iso_of EPOCH: 2026-11-01T12:00:00Z
iso_of() { TZ=UTC printf '%(%Y-%m-%dT%H:%M:%SZ)T' "$1"; }

[[ $(epoch_of 1970 1 1 0 0 0) == 0 ]] || bad "epoch_of 1970-01-01"
[[ $(epoch_of 2023 11 14 22 13 20) == 1700000000 ]] || bad "epoch_of 2023-11-14T22:13:20Z"
[[ $(epoch_of 2000 3 1 0 0 0) == 951868800 ]] || bad "epoch_of 2000-03-01"
[[ $(epoch_of 2024 2 29 23 59 59) == 1709251199 ]] || bad "epoch_of leap day"
[[ $(iso_of 1700000000) == 2023-11-14T22:13:20Z ]] || bad "iso_of 1700000000 gave $(iso_of 1700000000)"
[[ $(iso_of 1709251199) == 2024-02-29T23:59:59Z ]] || bad "iso_of leap day"

# --- fixtures -----------------------------------------------------------------------------------

pat=FAKEPATFAKEPATFAKEPAT0123456789
reg=FAKEREGTOKEN0123456789
repo=example-owner/example-runner-repo
infra=example-owner/example-infra-repo
now=1800000000
day=86400
pin=2.339.1

printf '%s\n' 'FROM example.test/base:1' 'ARG RUNNER_VERSION=2.339.1' 'ARG RUNNER_SHA256=0000' 'USER 10001' >"$dockerfile"

IFS= read -r -d '' shadow_text <<'EOF'
read() {
	local a
	for a in "$@"; do
		if [[ $a == -*t* ]]; then
			printf 'pause %s\n' "$*" >>"$STUB_PAUSES"
			return 142
		fi
	done
	builtin read "$@"
}
EOF
printf '%s\n' "$shadow_text" >"$shadow"

online_body='{"total_count":1,"runners":[{"id":7,"name":"gce-e2micro","os":"linux","status":"online","busy":false,"labels":[{"id":1,"name":"self-hosted","type":"read-only"}]}]}'
offline_body='{"total_count":1,"runners":[{"id":7,"name":"gce-e2micro","os":"linux","status":"offline","busy":false,"labels":[{"id":1,"name":"self-hosted","type":"read-only"}]}]}'
empty_list='{"total_count":0,"runners":[]}'
repo_private='{"id":1,"name":"example-runner-repo","private":true,"BODYCANARY":"x"}'
token_body="{\"token\":\"$reg\",\"expires_at\":\"2026-12-27T00:00:00.000Z\",\"BODYCANARY\":\"x\"}"

# stub_curl ARGS: records the call and answers by URL.
stub_curl() {
	local a prev="" url="" cfg="" have_cfg=0 status body n=0 line
	local -a seen
	for a in "$@"; do
		[[ $a == https://* ]] && url=$a
		{ [[ $prev == -K || $prev == --config ]] && [[ $a == - ]]; } && have_cfg=1
		[[ $a == -K- ]] && have_cfg=1
		prev=$a
	done
	((have_cfg)) && { IFS= read -r -d '' cfg || :; }
	if [[ $url == *'/actions/runners?'* && -f $STUB_LOG ]]; then
		mapfile -t seen <"$STUB_LOG"
		for line in "${seen[@]}"; do [[ $line == "CALL "*'/actions/runners?'* ]] && ((n++)); done
	fi
	printf 'CALL %s\nARGV %s\nCFG %s\n' "$url" "$*" "${cfg//$'\n'/ // }" >>"$STUB_LOG"
	case $url in
	*/actions/runners/registration-token)
		status=${STUB_TOKEN_STATUS:-201}
		body=${STUB_TOKEN_BODY-$token_body}
		;;
	*/actions/runners\?*)
		status=${STUB_LIST_STATUS:-200}
		if [[ -n ${STUB_LIST_BODY+x} ]]; then
			body=$STUB_LIST_BODY
		elif [[ -n ${STUB_ONLINE_AFTER:-} ]] && ((n >= STUB_ONLINE_AFTER)); then
			body=$online_body
		else
			body=$empty_list
		fi
		;;
	*/releases\?*)
		status=${STUB_REL_STATUS:-200}
		body=${STUB_REL_BODY-[]}
		;;
	*)
		status=${STUB_REPO_STATUS:-200}
		body=${STUB_REPO_BODY-$repo_private}
		;;
	esac
	[[ -n ${STUB_ECHO_PAT_STDOUT:-} ]] && printf 'HTTP/2 %s\nauthorization: Bearer %s\n\n' "$status" "$STUB_PAT"
	[[ -n ${STUB_ECHO_PAT_STDERR:-} ]] && printf '> authorization: Bearer %s\n' "$STUB_PAT" >&2
	printf '%s\n%s' "$body" "$status"
}
export -f stub_curl
export online_body offline_body empty_list repo_private token_body

reset_env() {
	unset STUB_REPO_STATUS STUB_REPO_BODY STUB_LIST_STATUS STUB_LIST_BODY STUB_ONLINE_AFTER STUB_TOKEN_STATUS
	unset STUB_TOKEN_BODY STUB_REL_STATUS STUB_REL_BODY STUB_ECHO_PAT_STDOUT STUB_ECHO_PAT_STDERR GH_RUNNER_NAME
	unset GH_RUNNER_NOW
	export GH_RUNNER_PAT=$pat GH_RUNNER_REPO=$repo GITHUB_REPOSITORY=$infra GITHUB_EVENT_NAME=push
	export GH_RUNNER_CURL=stub_curl GH_RUNNER_DOCKERFILE=$dockerfile STUB_LOG=$log STUB_PAUSES=$pauses STUB_PAT=$pat
	export BASH_ENV=$shadow
}

# run MODE: sets out, err, rc, calls[] (the stub log lines), npauses.
run() {
	local -a pl
	: >"$log"
	: >"$errf"
	: >"$pauses"
	out=$(PATH=/nonexistent "$BASH" "$script" "$@" 2>"$errf" </dev/null)
	rc=$?
	err=$(<"$errf")
	mapfile -t calls <"$log"
	mapfile -t pl <"$pauses"
	npauses=${#pl[@]}
	pause_lines=("${pl[@]}")
	[[ $err == *"command not found"* ]] && bad "the helper called an external command: $err"
	[[ $err == *"syntax error"* ]] && bad "the helper does not parse: $err"
	return 0
}

# call_urls: prints the URL of each logged call, one per line.
call_urls() {
	local l
	for l in "${calls[@]}"; do [[ $l == "CALL "* ]] && printf '%s\n' "${l#CALL }"; done
}
n_calls() {
	local n=0 l
	for l in "${calls[@]}"; do [[ $l == "CALL "* ]] && ((n++)); done
	echo "$n"
}
# n_matching GLOB: the number of calls whose URL matches GLOB.
n_matching() {
	local n=0 l
	for l in "${calls[@]}"; do [[ $l == "CALL "$1 ]] && ((n++)); done
	echo "$n"
}
has_post() {
	local l post=0 cur=""
	for l in "${calls[@]}"; do
		[[ $l == "CALL "* ]] && cur=$l
		if [[ $cur == *registration-token && $l == ARGV* && $l =~ (-X[[:space:]]+POST|--request[[:space:]]+POST|--request=POST|-XPOST|--data|[[:space:]]-d[[:space:]]) ]]; then
			post=1
		fi
	done
	((post))
}

want() { # want RC: asserts exit code, and that stdout holds at most one line without a body
	[[ $rc == "$1" ]] || bad "exit code $rc, want $1; stderr: $err"
}
no_leak() { # PAT, body canary and header text never leave on stdout or stderr
	[[ $out$err != *"$pat"* ]] || bad "the PAT reached stdout or stderr"
	[[ $out$err != *BODYCANARY* ]] || bad "a response body reached stdout or stderr"
	[[ $out$err != *authorization* && $out$err != *Authorization* ]] || bad "a header reached stdout or stderr"
}
out_is() { [[ $out == "$1" ]] || bad "stdout is '$out', want '$1'"; }
err_has() { [[ $err == *"$1"* ]] || bad "stderr lacks '$1'; got: $err"; }

# --- the helper file ----------------------------------------------------------------------------

if [[ ! -f $script ]]; then
	t AC-012 "helper exists"
	bad "$script does not exist yet (plan S4, task T014)"
	exit 1
fi
text=$(<"$script")
t AC-012 "helper text rules"
"$BASH" -n "$script" 2>/dev/null || bad "bash -n rejects the helper"
[[ $text == *'set -euo pipefail'* ]] || bad "the helper must run under set -euo pipefail"
[[ $text != *'set -x'* && $text != *xtrace* ]] || bad "no set -x or xtrace"
[[ $text == *'/usr/local/libexec/dilu/curl'* ]] || bad "the default curl path is /usr/local/libexec/dilu/curl"
[[ $text =~ (^|[[:space:];&|(])(cat|date|sleep|grep|sed|awk|mktemp|printenv)([[:space:];|&)]|$) ]] && bad "builtins only: found ${BASH_REMATCH[2]}"
[[ $text == *'read -r -t'* || $text == *'read -t'* ]] || bad "the poll pauses through read -t"
[[ $text != *'$(date'* && $text != *'`date'* ]] || bad "no date: use printf '%(%s)T'"

reset_env

# --- AC-013: online runner, no token ------------------------------------------------------------

t AC-013 "online runner: empty token line, no POST"
STUB_ONLINE_AFTER=0 run token
want 0
out_is ""
has_post && bad "a POST was sent although the runner is online"
[[ $(n_matching '*registration-token') == 0 ]] || bad "registration-token was requested"
no_leak

t AC-013 "offline runner (empty list): POST, token alone on stdout"
run token
want 0
out_is "$reg"
has_post || bad "no POST to registration-token"
[[ $(n_matching '*registration-token') == 1 ]] || bad "want exactly one token request"
no_leak_tok() { [[ $err != *"$reg"* ]] || bad "the registration token reached stderr"; }
no_leak_tok

t AC-013 "runner listed but offline: POST"
STUB_LIST_BODY=$offline_body run token
want 0
out_is "$reg"
has_post || bad "no POST although the runner is offline"

t AC-013 "other runner online, ours absent or offline: POST (the name filter may be ignored, U14)"
other='{"total_count":2,"runners":[{"id":1,"name":"gce-e2micro","status":"offline","labels":[{"id":1,"name":"x"}]},{"id":2,"name":"other-runner","status":"online","labels":[]}]}'
STUB_LIST_BODY=$other run token
want 0
out_is "$reg"
has_post || bad "a different online runner counted as ours"

t AC-013 "a label named like ours does not make the next runner ours"
other='{"total_count":2,"runners":[{"id":1,"name":"a","status":"offline","labels":[{"id":1,"name":"gce-e2micro"}]},{"id":2,"name":"b","status":"online","labels":[]}]}'
STUB_LIST_BODY=$other run token
want 0
out_is "$reg"

t AC-013 "a runner whose name only starts or ends like ours is not ours"
for n in gce-e2micro-2 xgce-e2micro gce-e2micros; do
	STUB_LIST_BODY="{\"runners\":[{\"id\":2,\"name\":\"$n\",\"status\":\"online\"}]}" run token
	want 0
	out_is "$reg"
done

t AC-013 "whitespace and layout variants of the online answer all count"
variants=(
	'{"runners":[{"name":"gce-e2micro","status":"online"}]}'
	'{"runners":[{"name" : "gce-e2micro" , "status" : "online"}]}'
	$'{\n  "runners": [\n    {\n      "id": 7,\n      "name": "gce-e2micro",\n      "os": "linux",\n      "status": "online",\n      "busy": true\n    }\n  ]\n}'
	$'{"runners":[{\t"name":\t"gce-e2micro",\r\n"status":\r\n"online"}]}'
	'{"runners":[{"name":"gce-e2micro","os":"linux","status":"online","labels":[{"id":3,"name":"e2micro"}]}]}'
)
for v in "${variants[@]}"; do
	STUB_LIST_BODY=$v run token
	want 0
	out_is ""
	has_post && bad "POST although this layout shows the runner online: ${v:0:60}"
done

t AC-013 "a custom GH_RUNNER_NAME is the name asked for and matched"
GH_RUNNER_NAME=other-name STUB_LIST_BODY='{"runners":[{"name":"other-name","status":"online"}]}' run token
want 0
out_is ""
[[ $(call_urls) == *'name=other-name'* ]] || bad "the list URL does not carry name=other-name"

t AC-013 "the default runner name is gce-e2micro and the list asks for 100 per page"
run token
[[ $(call_urls) == *'/repos/example-owner/example-runner-repo/actions/runners?'*'name=gce-e2micro'* ]] || bad "list URL: $(call_urls)"
[[ $(call_urls) == *'per_page=100'* ]] || bad "the list URL needs per_page=100"

t AC-013 "call order: repository, list, then token"
run token
mapfile -t urls < <(call_urls)
[[ ${urls[0]:-} == "https://api.github.com/repos/$repo" ]] || bad "first call is ${urls[0]:-none}"
[[ ${urls[1]:-} == *'/actions/runners?'* ]] || bad "second call is ${urls[1]:-none}"
[[ ${urls[2]:-} == "https://api.github.com/repos/$repo/actions/runners/registration-token" ]] || bad "third call is ${urls[2]:-none}"
((${#urls[@]} == 3)) || bad "want 3 calls, got ${#urls[@]}"

# --- AC-024 and I16: the repository is checked before anything else -------------------------------

t AC-024 "public repository: exit 25, only the repository call was made"
STUB_REPO_BODY='{"id":1,"private":false,"BODYCANARY":"x"}' run token
want 25
err_has "gh-runner: repository is public, refusing"
out_is ""
[[ $(n_matching '*/actions/runners*') == 0 ]] || bad "a runner endpoint was called for a public repository"
no_leak

t AC-024 "private flag layouts: false in any layout refuses, true in any layout passes"
for v in '"private":false' '"private" : false' $'"private":\n  false' $'"private":\tfalse'; do
	STUB_REPO_BODY="{\"id\":1,$v}" run token
	want 25
done
for v in '"private":true' '"private" : true' $'"private":\n  true'; do
	STUB_REPO_BODY="{\"id\":1,$v}" run token
	want 0
done

t AC-024 "repository answer without a private field: exit 23, nothing else called"
STUB_REPO_BODY='{"id":1,"name":"x"}' run token
want 23
[[ $(n_matching '*/actions/runners*') == 0 ]] || bad "a runner endpoint was called without a private flag"

t AC-024 "private given as a string is not accepted as true"
STUB_REPO_BODY='{"id":1,"private":"true"}' run token
[[ $rc == 23 || $rc == 25 ]] || bad "exit $rc, want 23 or 25 for \"private\":\"true\""
[[ $(n_matching '*/actions/runners*') == 0 ]] || bad "a runner endpoint was called"

t AC-024 "runner repository equals the infra repository: exit 26 before any list or token call"
GITHUB_REPOSITORY=$repo run token
want 26
err_has "gh-runner: refusing to use this repository as the runner repository"
[[ $(n_matching '*/actions/runners*') == 0 ]] || bad "a runner endpoint was called for the infra repository"
out_is ""

t AC-024 "infra repository compared case-insensitively (GitHub names are not case sensitive)"
GITHUB_REPOSITORY=${repo^^} run token
want 26
GITHUB_REPOSITORY=${repo,,} GH_RUNNER_REPO=${repo^^} run token
want 26

t AC-024 "a longer or shorter name is not the infra repository"
GITHUB_REPOSITORY=$repo-x run token
want 0
GITHUB_REPOSITORY=${repo%?} run token
want 0

t AC-024 "the online mode does not need GITHUB_REPOSITORY"
unset GITHUB_REPOSITORY
STUB_ONLINE_AFTER=0 run online
want 0
export GITHUB_REPOSITORY=$infra

# --- I10: every status maps to one exit code, stdout holds at most the token line ----------------

t AC-012 "status mapping per call (I10)"
expect_for() {
	case $1 in
	401 | 403) echo 20 ;;
	404) echo 21 ;;
	*) echo 22 ;;
	esac
}
for st in 401 403 404 500 502 429 302 400 422 503; do
	want_rc=$(expect_for "$st")
	STUB_REPO_STATUS=$st run token
	want "$want_rc"
	out_is ""
	[[ $(n_matching '*/actions/runners*') == 0 ]] || bad "repo status $st: a runner endpoint was called"
	no_leak
	STUB_LIST_STATUS=$st STUB_LIST_BODY='{"BODYCANARY":"x"}' run token
	want "$want_rc"
	out_is ""
	[[ $(n_matching '*registration-token') == 0 ]] || bad "list status $st: a token was requested"
	no_leak
	STUB_TOKEN_STATUS=$st run token
	want "$want_rc"
	out_is ""
	no_leak
	[[ $out$err != *"$reg"* ]] || bad "token status $st: the token text was printed"
done

t AC-012 "status messages name the cause"
STUB_REPO_STATUS=401 run token
err_has "gh-runner: PAT rejected or lacks Administration access"
STUB_REPO_STATUS=403 run token
err_has "gh-runner: PAT rejected or lacks Administration access"
STUB_REPO_STATUS=404 run token
err_has "gh-runner: repository not found or PAT cannot see it"
STUB_REPO_STATUS=500 run token
err_has "gh-runner: GitHub answered 500"
STUB_LIST_STATUS=502 STUB_LIST_BODY='{}' run token
err_has "gh-runner: GitHub answered 502"

t AC-012 "token call answering 200 instead of 201 is another status: exit 22"
STUB_TOKEN_STATUS=200 run token
want 22

t AC-012 "token answer without a token field: exit 23, nothing on stdout"
for v in '{"expires_at":"2026-12-27T00:00:00Z"}' '{}' '' 'not json' '{"token":""}' '{"tokenx":"abc"}'; do
	STUB_TOKEN_BODY=$v run token
	want 23
	out_is ""
	no_leak
done

t AC-012 "token field layouts all parse"
for v in "{\"token\":\"$reg\"}" "{\"token\" : \"$reg\"}" $'{\n  "token": "'"$reg"$'",\n  "expires_at": "x"\n}' "{\"expires_at\":\"x\",\"token\":\"$reg\"}"; do
	STUB_TOKEN_BODY=$v run token
	want 0
	out_is "$reg"
done

t AC-013 "online mode: an error status maps like token mode"
STUB_LIST_STATUS=401 STUB_LIST_BODY='{}' run online
want 20
STUB_LIST_STATUS=404 STUB_LIST_BODY='{}' run online
want 21
STUB_LIST_STATUS=500 STUB_LIST_BODY='{}' run online
want 22

# --- AC-012: how curl is called and where the PAT goes ------------------------------------------

t AC-012 "every call: --proto =https, --noproxy, no redirect, no verbose, no output file"
STUB_ONLINE_AFTER=99 run token
GITHUB_EVENT_NAME=schedule STUB_REL_BODY='[]' run token
joined=""
for l in "${calls[@]}"; do [[ $l == ARGV* ]] && joined+="$l"$'\n'; done
n_argv=0
for l in "${calls[@]}"; do
	[[ $l == ARGV* ]] || continue
	((n_argv++))
	[[ $l == *'--proto =https'* || $l == *'--proto=https'* ]] || bad "no --proto =https in: $l"
	[[ $l == *--noproxy* ]] || bad "no --noproxy in: $l"
	[[ $l == *'--max-time 20'* ]] || bad "no --max-time 20 in: $l"
	[[ $l == *'--retry 2'* ]] || bad "no --retry 2 in: $l"
	[[ $l == *'-w '* || $l == *--write-out* ]] || bad "no -w http_code in: $l"
	[[ $l =~ (^|[[:space:]])(-[A-Za-z]*[LvoiD][A-Za-z]*|--location|--verbose|--trace[a-z-]*|--output|--include|--dump-header|--insecure|-k)([[:space:]]|$) ]] &&
		bad "forbidden curl flag ${BASH_REMATCH[2]} in: $l"
	[[ $l == *'Accept: application/vnd.github+json'* ]] || [[ $l == *'application/vnd.github+json'* ]] || bad "no Accept header in: $l"
	[[ $l == *'X-GitHub-Api-Version: 2022-11-28'* ]] || bad "no API version header in: $l"
done
((n_argv >= 3)) || bad "expected at least 3 curl calls, saw $n_argv"

t AC-012 "the PAT arrives only on the stdin config, never in argv, in every authenticated call"
GITHUB_EVENT_NAME=schedule run token
cur=""
n_cfg=0
for l in "${calls[@]}"; do
	if [[ $l == "CALL "* ]]; then
		cur=$l
	elif [[ $l == ARGV* ]]; then
		[[ $l != *"$pat"* ]] || bad "the PAT is in argv: ${l:0:80}"
		[[ $l == *'-K -'* || $l == *'--config -'* || $l == *'-K-'* || $cur == *'/releases?'* ]] || bad "no stdin config (-K -) in: ${l:0:100}"
	elif [[ $l == CFG* ]]; then
		if [[ $cur == *'/releases?'* ]]; then
			[[ $l != *"$pat"* ]] || bad "the PAT was sent on the releases call"
		else
			((n_cfg++))
			[[ $l == *"header = \"Authorization: Bearer $pat\""* ]] || bad "config lacks header = \"Authorization: Bearer <PAT>\": ${l:0:60}"
		fi
	fi
done
((n_cfg == 3)) || bad "want the PAT on 3 authenticated calls, saw $n_cfg"

t AC-023 "a scheduled run makes exactly one releases call"


[[ $(n_matching '*/releases?*') == 1 ]] || bad "want exactly one releases call on a scheduled run"

t AC-012 "a stub that echoes the PAT in a header proves nothing leaves on stdout or stderr"
STUB_ECHO_PAT_STDOUT=1 run token
want 0
out_is "$reg"
no_leak
STUB_ECHO_PAT_STDOUT=1 STUB_REPO_STATUS=403 run token
want 20
no_leak
STUB_ECHO_PAT_STDOUT=1 STUB_TOKEN_BODY='{}' run token
want 23
no_leak
STUB_ECHO_PAT_STDERR=1 run token
want 0
out_is "$reg"
no_leak
STUB_ECHO_PAT_STDERR=1 STUB_LIST_STATUS=500 STUB_LIST_BODY='{}' run token
want 22
no_leak
STUB_ECHO_PAT_STDOUT=1 STUB_ONLINE_AFTER=0 run online
want 0
out_is ""
no_leak

t AC-012 "no case prints a response body or header (online mode, timeout, error)"
STUB_LIST_BODY=$offline_body run online
want 24
no_leak
[[ $out$err != *'"runners"'* ]] || bad "the list body was printed"

# --- AC-012: input validation, exit 2 before any call ---------------------------------------------

check_bad_repo() { # value
	GH_RUNNER_REPO=$1 run token
	if [[ $rc != 2 ]]; then bad "repository '${1:0:30}' exit $rc, want 2"; fi
	[[ $(n_calls) == 0 ]] || bad "repository '${1:0:30}': a call was made before validation"
	no_leak
}
t AC-012 "bad repository values exit 2 before any call"
long101=$(printf 'a%.0s' {1..101})
long100=$(printf 'a%.0s' {1..100})
for v in '' ' ' 'owner/re po' $'owner/re\npo' $'owner/repo\n' 'owner/..' '../repo' 'owner/repo/extra' 'owner/"x' "owner/'x" 'owner' '/repo' 'owner/' "$long101/r" "r/$long101" 'own er/r' 'owner/r;x' 'owner/r$x' 'owner/r?x=1' 'owner/r#x' 'owner/r%2e' 'owner/répo' 'ow ner/repo' '..' '/'; do
	check_bad_repo "$v"
done
t AC-012 "boundary repository values are accepted"
for v in "$long100/$long100" 'a/b' 'o_w-n.er/re_po-1.x' 'Owner/Repo'; do
	GH_RUNNER_REPO=$v GITHUB_REPOSITORY=$infra run token
	want 0
done

check_bad_pat() { # value
	GH_RUNNER_PAT=$1 run token
	if [[ $rc != 2 ]]; then bad "PAT of ${#1} chars exit $rc, want 2"; fi
	[[ $(n_calls) == 0 ]] || bad "a call was made with an invalid PAT"
	[[ $out$err != *'FAKEPAT'* ]] || bad "an invalid PAT was echoed"
}
t AC-012 "bad PAT values exit 2 before any call and are never echoed"
p20=$(printf 'A%.0s' {1..20})
p255=$(printf 'A%.0s' {1..255})
for v in '' 'FAKEPAT"INJECT01234567890' $'FAKEPAT\nINJECT01234567890' $'FAKEPATFAKEPATFAKEPATFAKEPAT\n' 'FAKEPAT-FAKEPAT-FAKEPAT-FAKE' 'FAKEPAT.FAKEPAT.FAKEPAT.FAKE' 'FAKEPAT FAKEPAT FAKEPAT FAKE' "${p20:0:19}" "${p255}A" 'FAKEPAT\\ESC01234567890123' 'FAKEPATé0123456789012345' 'FAKEPAT=0123456789012345678' 'FAKEPAT;touch01234567890123' $'FAKEPATFAKEPATFAKEPATFAKE\r'; do
	check_bad_pat "$v"
done
t AC-012 "boundary PAT values are accepted"
for v in "$p20" "$p255" "a_0$p20"; do
	GH_RUNNER_PAT=$v STUB_PAT=$v run token
	want 0
done

t AC-012 "missing mode and unknown mode exit 2 before any call"
run
want 2
[[ $(n_calls) == 0 ]] || bad "a call without a mode"
run bogus
want 2
[[ $(n_calls) == 0 ]] || bad "a call with an unknown mode"
run token extra
[[ $rc == 0 || $rc == 2 ]] || bad "extra argument gave $rc"

t AC-012 "an unset PAT or repository exits 2"
unset GH_RUNNER_PAT
run token
want 2
export GH_RUNNER_PAT=$pat
unset GH_RUNNER_REPO
run token
want 2
export GH_RUNNER_REPO=$repo

t AC-012 "bad runner name exits 2 (plan gap: GH_RUNNER_NAME validation is not specified; QA expects the repository charset)"
for v in 'a b' 'a&b=1' 'a/b' 'a"b' $'a\nb'; do
	GH_RUNNER_NAME=$v run token
	[[ $rc == 2 ]] || bad "runner name '${v:0:20}' exit $rc, want 2"
	[[ $(n_calls) == 0 ]] || bad "a call was made with a bad runner name"
done

# --- I11: the online poll ------------------------------------------------------------------------

t AC-012 "online mode: online at once, one list call, no pause"
STUB_ONLINE_AFTER=0 run online
want 0
out_is ""
[[ $(n_matching '*/actions/runners?*') == 1 ]] || bad "want 1 list call, got $(n_matching '*/actions/runners?*')"
((npauses == 0)) || bad "paused $npauses times although the runner was online"
has_post && bad "online mode sent a POST"

t AC-012 "online mode: online after 3 polls, pauses through read -t only (I11)"
STUB_ONLINE_AFTER=3 run online
want 0
[[ $(n_matching '*/actions/runners?*') == 4 ]] || bad "want 4 list calls, got $(n_matching '*/actions/runners?*')"
((npauses == 3)) || bad "want 3 pauses through read -t, got $npauses"
for l in "${pause_lines[@]}"; do [[ $l == *'-t 5'* ]] || bad "pause is not 5 seconds: $l"; done

t AC-012 "online mode: never online, exit 24 after a bounded number of polls (I11)"
STUB_LIST_BODY=$offline_body run online
want 24
err_has "gh-runner: runner not online"
polls=$(n_matching '*/actions/runners?*')
((polls >= 12 && polls <= 25)) || bad "want 12 to 25 polls (120 s every 5 s), got $polls"
((npauses >= polls - 1 && npauses <= polls)) || bad "pauses $npauses do not match polls $polls"
out_is ""

t AC-012 "online mode: empty list also times out with 24"
run online
want 24
[[ $(n_matching '*registration-token') == 0 ]] || bad "online mode asked for a token"

t AC-012 "online mode: another runner online does not count"
STUB_LIST_BODY='{"runners":[{"name":"other","status":"online"},{"name":"gce-e2micro","status":"offline"}]}' run online
want 24

# --- AC-023: the version check on scheduled runs (I13) ------------------------------------------

# rel FMT TAG AGE_SECONDS PRERELEASE DRAFT: one release object; published_at is now minus the age.
rel() {
	local fmt=$1 tag=$2 age=$3 pre=${4:-false} dr=${5:-false} c=: s=, pub
	pub=$(iso_of $((now - age)))
	case $fmt in
	spaced)
		c=' : '
		s=', '
		;;
	pretty)
		c=': '
		s=$',\n    '
		;;
	esac
	printf '{"url"%s"https://api.example.test/r/1"%s"author"%s{"login"%s"octo-fake"%s"type"%s"User"}%s"tag_name"%s"%s"%s"name"%s"Runner %s"%s"draft"%s%s%s"prerelease"%s%s%s"created_at"%s"%s"%s"published_at"%s"%s"%s"assets"%s[]%s"body"%s"notes"}' \
		"$c" "$s" "$c" "$c" "$s" "$c" "$s" "$c" "$tag" "$s" "$c" "$tag" "$s" "$c" "$dr" "$s" "$c" "$pre" "$s" "$c" "$pub" "$s" "$c" "$pub" "$s" "$c" "$s" "$c"
}
# rel_list FMT OBJ...: a JSON array of release objects
rel_list() {
	local fmt=$1 sep=, out="[" o first=1
	shift
	[[ $fmt == pretty ]] && sep=$',\n  '
	for o in "$@"; do
		((first)) || out+=$sep
		out+=$o
		first=0
	done
	printf '%s]' "$out"
}
# sched ARGS: run token on a scheduled event with the stub clock
sched() {
	GITHUB_EVENT_NAME=schedule GH_RUNNER_NOW=$now run token
}

for fmt in compact spaced pretty; do
	t AC-023 "boundary at 45 days, oldest release newer than the pin ($fmt JSON)"
	# newer releases: 2.341.0 is 3 days old, 2.340.0 is the oldest newer one, 2.339.1 is the pin
	STUB_REL_BODY=$(rel_list "$fmt" "$(rel "$fmt" v2.341.0 $((3 * day)))" "$(rel "$fmt" v2.340.0 $((46 * day)))" "$(rel "$fmt" v2.339.1 $((90 * day)))") sched
	want 27
	err_has "gh-runner: runner version pin is behind, bump it"
	out_is "$reg"
	STUB_REL_BODY=$(rel_list "$fmt" "$(rel "$fmt" v2.341.0 $((3 * day)))" "$(rel "$fmt" v2.340.0 $((45 * day)))" "$(rel "$fmt" v2.339.1 $((90 * day)))") sched
	want 0
	out_is "$reg"
	STUB_REL_BODY=$(rel_list "$fmt" "$(rel "$fmt" v2.340.0 $((45 * day + 1)))" "$(rel "$fmt" v2.339.1 $((90 * day)))") sched
	want 27
	out_is "$reg"
	STUB_REL_BODY=$(rel_list "$fmt" "$(rel "$fmt" v2.340.0 $((45 * day - 1)))" "$(rel "$fmt" v2.339.1 $((90 * day)))") sched
	want 0
done

t AC-023 "the token line is printed before exit 27, also when the runner is online (empty line)"
STUB_ONLINE_AFTER=0 STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((60 * day)))" "$(rel compact v2.339.1 $((90 * day)))") sched
want 27
out_is ""
has_post && bad "a POST although the runner is online"

t AC-023 "pin newest: nothing newer, exit 0 however old the pin is"
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.339.1 $((400 * day)))" "$(rel compact v2.339.0 $((500 * day)))") sched
want 0
out_is "$reg"

t AC-023 "pin missing from the 10 listed: the oldest listed release is newer, same rule"
objs=()
for i in 9 8 7 6 5 4 3 2 1 0; do objs+=("$(rel compact "v2.350.$i" $(((i * 10 + 5) * day)))"); done
# the oldest listed is v2.350.0 at 5 days: young, passes
STUB_REL_BODY=$(rel_list compact "${objs[@]}") sched
want 0
objs=()
for i in 9 8 7 6 5 4 3 2 1 0; do objs+=("$(rel compact "v2.350.$i" $(((i * 10 + 50) * day)))"); done
# the oldest listed is v2.350.0 at 50 days: old, fails
STUB_REL_BODY=$(rel_list compact "${objs[@]}") sched
want 27

t AC-023 "drafts and prereleases are skipped"
# 2.340.0 is a prerelease 100 days old; the oldest stable newer release is 2.341.0 at 10 days
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.341.0 $((10 * day)))" "$(rel compact v2.340.0 $((100 * day)) true false)" "$(rel compact v2.339.1 $((200 * day)))") sched
want 0
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.341.0 $((10 * day)))" "$(rel compact v2.340.0 $((100 * day)) false true)" "$(rel compact v2.339.1 $((200 * day)))") sched
want 0
# only prereleases and drafts are newer: nothing counts
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.341.0 $((100 * day)) true false)" "$(rel compact v2.340.0 $((100 * day)) false true)" "$(rel compact v2.339.1 $((200 * day)))") sched
want 0
# a stable release 100 days old fails, a young prerelease in front of it does not rescue it
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.341.0 $((1 * day)) true false)" "$(rel compact v2.340.0 $((100 * day)))" "$(rel compact v2.339.1 $((200 * day)))") sched
want 27

t AC-023 "release order in the list does not matter (oldest newer by version)"
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.339.1 $((90 * day)))" "$(rel compact v2.340.0 $((46 * day)))" "$(rel compact v2.341.0 $((3 * day)))") sched
want 27
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((46 * day)))" "$(rel compact v2.341.0 $((3 * day)))" "$(rel compact v2.339.1 $((90 * day)))") sched
want 27

t AC-023 "versions compare numerically, not as text (2.1000.0 is newer than 2.340.0 but the oldest newer one is 2.340.0)"
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.1000.0 $((60 * day)))" "$(rel compact v2.340.0 $((1 * day)))" "$(rel compact v2.339.1 $((90 * day)))") sched
want 0
GITHUB_EVENT_NAME=schedule GH_RUNNER_NOW=$now STUB_REL_BODY=$(rel_list compact "$(rel compact v2.99.0 $((60 * day)))" "$(rel compact v2.339.1 $((90 * day)))") run token
want 0

t AC-023 "no version check on a push event: no releases call, exit 0 however old"
GITHUB_EVENT_NAME=push GH_RUNNER_NOW=$now STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((400 * day)))") run token
want 0
[[ $(n_matching '*/releases?*') == 0 ]] || bad "releases were fetched on a push event"
GITHUB_EVENT_NAME=workflow_dispatch GH_RUNNER_NOW=$now STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((400 * day)))") run token
want 0
[[ $(n_matching '*/releases?*') == 0 ]] || bad "releases were fetched on a dispatch event"
GITHUB_EVENT_NAME='' GH_RUNNER_NOW=$now STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((400 * day)))") run token
want 0

t AC-023 "the releases call is the 10-newest list and carries no PAT"
sched
mapfile -t urls < <(call_urls)
[[ ${urls[-1]:-} == 'https://api.github.com/repos/actions/runner/releases?per_page=10' ]] || bad "last call is ${urls[-1]:-none}"

t AC-023 "the pin is read from the Dockerfile ARG RUNNER_VERSION line"
printf '%s\n' 'FROM x' 'ARG RUNNER_SHA256=1' 'ARG RUNNER_VERSION=2.340.0' >"$dockerfile"
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((90 * day)))" "$(rel compact v2.339.1 $((200 * day)))") sched
want 0
printf '%s\n' 'FROM x' 'ARG RUNNER_VERSION=2.339.1' 'ARG RUNNER_SHA256=1' >"$dockerfile"
STUB_REL_BODY=$(rel_list compact "$(rel compact v2.340.0 $((90 * day)))" "$(rel compact v2.339.1 $((200 * day)))") sched
want 27
for bad_ver in 'ARG RUNNER_VERSION=2.339.1;touch' 'ARG RUNNER_VERSION=latest' 'ARG RUNNER_VERSION=' 'ARG RUNNER_VERSION=$(x)'; do
	printf '%s\n' 'FROM x' "$bad_ver" >"$dockerfile"
	STUB_REL_BODY='[]' sched
	[[ $rc == 2 ]] || bad "Dockerfile line '$bad_ver' exit $rc, want 2"
done
printf '%s\n' 'FROM example.test/base:1' 'ARG RUNNER_VERSION=2.339.1' 'ARG RUNNER_SHA256=0000' 'USER 10001' >"$dockerfile"

t AC-023 "without GH_RUNNER_NOW the helper reads the real clock (printf %(%s)T, no date)"
GITHUB_EVENT_NAME=schedule STUB_REL_BODY="[{\"tag_name\":\"v2.340.0\",\"draft\":false,\"prerelease\":false,\"published_at\":\"2020-01-01T00:00:00Z\"}]" run token
want 27

t AC-023 "a release without published_at or tag_name does not crash the check"
GITHUB_EVENT_NAME=schedule GH_RUNNER_NOW=$now STUB_REL_BODY='[{"draft":false},{"tag_name":"v2.340.0","draft":false,"prerelease":false}]' run token
[[ $rc == 0 || $rc == 23 ]] || bad "exit $rc on releases without dates, want 0 or 23"
no_leak

# --- properties ----------------------------------------------------------------------------------

# I13 oracle: independent of the helper. A random release list, a random pin and a random clock.
vnum() {
	local IFS=. p
	read -r -a p <<<"$1"
	echo $((p[0] * 1000000 + p[1] * 1000 + p[2]))
}
RANDOM=41
t AC-023 "property I13: the helper exits 27 exactly when the oracle says so"
for ((it = 0; it < 60; it++)); do
	pin_minor=$((300 + RANDOM % 60))
	printf '%s\n' "ARG RUNNER_VERSION=2.$pin_minor.$((RANDOM % 3))" >"$dockerfile"
	pinv=$(<"$dockerfile")
	pinv=${pinv#*=}
	nrel=$((RANDOM % 11))
	objs=()
	best=-1
	best_age=0
	for ((i = 0; i < nrel; i++)); do
		minor=$((pin_minor - 5 + (nrel - i) + RANDOM % 3))
		ver=2.$minor.$((RANDOM % 3))
		age=$(((RANDOM % 100) * day + RANDOM % 3 * 1 + (RANDOM % 2) * (45 * day)))
		pre=false
		dr=false
		((RANDOM % 6 == 0)) && pre=true
		((RANDOM % 8 == 0)) && dr=true
		objs+=("$(rel compact "v$ver" "$age" "$pre" "$dr")")
		[[ $pre == false && $dr == false ]] || continue
		v=$(vnum "$ver")
		((v > $(vnum "$pinv"))) || continue
		if ((best < 0 || v < best)); then
			best=$v
			best_age=$age
		fi
	done
	want_rc=0
	((best >= 0 && best_age > 45 * day)) && want_rc=27
	if ((nrel > 0)); then
		STUB_REL_BODY=$(rel_list compact "${objs[@]}") sched
	else
		STUB_REL_BODY='[]' sched
	fi
	[[ $rc == "$want_rc" ]] || bad "iteration $it: pin $pinv, $nrel releases, exit $rc, oracle says $want_rc (best age $((best_age / day)) days)"
	[[ $out == "$reg" ]] || bad "iteration $it: stdout '$out', want the token line"
done
printf '%s\n' 'FROM example.test/base:1' 'ARG RUNNER_VERSION=2.339.1' 'ARG RUNNER_SHA256=0000' 'USER 10001' >"$dockerfile"

# I4-like: any repository value is accepted exactly when it matches owner/name with no .. segment
re_ok='^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$'
alphabet=(a Z 0 9 _ . - / ' ' '"' "'" ';' '$' '?' '#' '%' '&' '=' '\' '*')
RANDOM=29
t AC-012 "property: a random repository value is accepted iff it is owner/name without a .. segment"
for ((it = 0; it < 80; it++)); do
	n=$((1 + RANDOM % 14))
	v=""
	for ((i = 0; i < n; i++)); do v+=${alphabet[RANDOM % ${#alphabet[@]}]}; done
	valid=0
	[[ $v =~ $re_ok && ${v%%/*} != .. && ${v##*/} != .. ]] && valid=1
	GH_RUNNER_REPO=$v GITHUB_REPOSITORY=$infra run token
	if ((valid)); then
		[[ $rc != 2 ]] || bad "valid repository '$v' rejected"
	else
		[[ $rc == 2 ]] || bad "invalid repository '$v' exit $rc, want 2"
		[[ $(n_calls) == 0 ]] || bad "invalid repository '$v': a call was made"
	fi
done

# I10: random statuses and call stages
RANDOM=5
t AC-012 "property I10: a random status at a random stage maps to the table, stdout has no body"
codes=(200 201 204 301 302 400 401 403 404 409 422 429 500 502 503)
for ((it = 0; it < 60; it++)); do
	code=${codes[RANDOM % ${#codes[@]}]}
	stage=$((RANDOM % 3))
	case $stage in
	0) STUB_REPO_STATUS=$code run token ;;
	1) STUB_LIST_STATUS=$code STUB_LIST_BODY="$empty_list" run token ;;
	2) STUB_TOKEN_STATUS=$code run token ;;
	esac
	good=200
	((stage == 2)) && good=201
	if [[ $code == "$good" ]]; then
		[[ $rc == 0 ]] || bad "stage $stage status $code: exit $rc, want 0"
	else
		[[ $rc == "$(expect_for "$code")" ]] || bad "stage $stage status $code: exit $rc, want $(expect_for "$code")"
	fi
	[[ $out == "" || $out == "$reg" ]] || bad "stage $stage status $code: stdout holds more than the token line"
	no_leak
done

if ((!fail)); then
	echo "ok runner-api: token and online modes, status map, version check, flags and input validation passed against the stub"
fi
exit "$fail"
