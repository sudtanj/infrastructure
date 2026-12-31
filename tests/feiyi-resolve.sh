#!/usr/bin/bash
# Table of cases for scripts/ci/feiyi-pins.sh and scripts/ci/feiyi-resolve.sh (specs/007-feiyi-image, plan D3 and
# Tests; ACs 007, 010 to 013 and 015 of the resolver half; invariants 2, 3 and 11).
# It sources the real scripts, replaces every io_* wrapper of
# scripts/ci/feiyi-io.sh with a stub that prints canned lines and records its calls, and compares stdout, the
# files the resolver writes and the exit code. No network, no external tool: bash builtins only (dilu-runner has
# no coreutils); every run is made with PATH empty.
#
# INTERFACE the engineer must provide (the plan fixes most of it; "decided here" settles what it left open)
#
# scripts/ci/feiyi-pins.sh (sourced, defines functions, prints nothing, returns 0; bash builtins only)
#   sig_status_ok STATUS PIN  0 when the gpg status lines hold GOODSIG, none of EXPKEYSIG EXPSIG REVKEYSIG ERRSIG BADSIG,
#                        and a VALIDSIG whose last field (primary fingerprint) equals PIN exactly, else 1.
#   ver_cmp A B          sets REPLY to -1, 0 or 1 comparing two x.y.z versions numerically field by field
#                        (bash arithmetic, base 10 so 08 is not octal, a 20 digit field must not wrap). Both
#                        arguments are valid x.y.z. (decided here)
#   validate_pins TEXT   return 0 when TEXT is a good versions.env of FR-002 (exactly five keys CLAUDE_CODE_VERSION,
#                        CLAUDE_CODE_SHA256, CODEX_VERSION, CODEX_SHA256, FEIYI_SHA256 in that order, versions
#                        x.y.z, hashes 64 lowercase hex, LF only, final newline, nothing else), else 1 with
#                        stderr lines "feiyi-pins: ..." (offending text through printf %q). TEXT is the file
#                        content as one string. (decided here: text in, not a path, so tests need no files.)
#   validate_tags_file TAGS PINS
#                        return 0 when TAGS is a good feiyi tags file (FR-004 grammar and exactly three lines in
#                        order: latest, claude-<CLAUDE_CODE_VERSION>-codex-<CODEX_VERSION>, feiyi-<first 12 hex
#                        of FEIYI_SHA256>, agreeing with the PINS text), else 1 with "feiyi-pins: " stderr.
#
# scripts/ci/feiyi-resolve.sh (755; sources feiyi-pins.sh and feiyi-io.sh from its own folder)
#   Sourced: defines the functions and runs nothing, prints nothing, source returns 0. Executed: runs main.
#   main reads these variables at call time (decided here, so the test needs no repository files):
#     PINS_FILE          the current versions.env (default docker-images/feiyi/versions.env)
#     TAGS_FILE          the current tags file (default docker-images/feiyi/tags)
#     OUT                a folder that must exist; main writes OUT/versions.env and OUT/tags (the candidates)
#     GITHUB_OUTPUT      main appends "changed=true" or "changed=false"
#     GITHUB_STEP_SUMMARY main appends a change table that names the old and the new value of each changed pin
#   Order of work: read both files byte for byte (a missing final newline is an error, so do not use $(<file)), validate PINS_FILE and TAGS_FILE (invalid: exit 1, write nothing, no changed line, no wrapper
#   call); call io_now exactly once; resolve Claude Code, Codex and feiyi, each on its own; validate the candidate
#   pins and tags with feiyi-pins.sh; write both candidate files (always, equal to the current files when nothing
#   changed); append changed=; exit 0 when no dependency failed, else 1.
#   A failed dependency prints "::error::feiyi-resolve: <what>" (upstream values only through printf %q), keeps
#   its current pin in the candidate files and sets the exit code to 1 after the outputs are written; the other
#   dependencies still resolve.
#   Wrapper output formats are the plan's table. io_claude_manifest exits 4 on 404, 1 on any other failure.
#   Claude Code (D3): keep npm lines "<version> <epoch>" whose version matches ^[0-9]+\.[0-9]+\.[0-9]+$ and whose
#     epoch is numeric (others are ignored); zero usable lines is a failure. Eligible: epoch <= now - 72*3600 and
#     version not older than the pin. Candidates newest version first, at most 5; a candidate equal to the pin
#     ends the search with the pin kept (no manifest call). Per candidate io_claude_manifest: exit 4 goes to the
#     next candidate; any other non-zero exit fails the dependency; output must be "<candidate> <64 lowercase hex>"
#     exactly, else failure. All five candidates answering 404 keeps the pin, prints one ::warning:: and is not an error. (decided here)
#   Codex (D3): io_codex_releases lines "<tag> <prerelease 0/1> <epoch> <sha256 hex or ->". prerelease 1 lines are
#     skipped first. A stable tag that does not start with rust-v is skipped with "::warning::" and no failure. A
#     stable rust-v tag that does not match ^rust-v[0-9]+\.[0-9]+\.[0-9]+$ fails the dependency. Eligible: epoch
#     <= now - 72*3600 and version not older than the pin; newest wins; its digest must be 64 lowercase hex, else
#     failure. Zero lines is a failure. The version written is the tag without rust-v.
#   feiyi (D3): io_feiyi_sha must print "<64 hex> feiyi-x86_64-linux-musl"; io_hash is called with
#     https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl and must print the same
#     hash, else failure. No cooldown: the owner overwrites the rolling release asset, so a held-back pin would
#     stop every build.
#   Tags: latest, claude-<v>-codex-<v>, feiyi-<first 12 hex of FEIYI_SHA256> built from the candidate pins.
#
# Run: bash tests/feiyi-resolve.sh.
set -uo pipefail
cd "${0%/*}/.." || exit 1

pins_script=scripts/ci/feiyi-pins.sh
io_script=scripts/ci/feiyi-io.sh
script=scripts/ci/feiyi-resolve.sh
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

for f in "$pins_script" "$io_script" "$script"; do
	if [[ ! -f $f ]]; then
		echo "FAIL $f: [missing] the file does not exist yet (007 task T010)"
		fail=1
	fi
done
((fail)) && exit 1

fx=$PWD/tests/fixtures/feiyi/work
calls=$fx/calls.log
errf=$fx/stderr.txt
outf=$fx/stdout.txt
ghout=$fx/github_output
ghsum=$fx/summary
pins_in=$fx/pins.in
tags_in=$fx/tags.in
trap 'command -v rm >/dev/null && rm -f "$fx"/*' EXIT

# --- sourcing prints nothing and exits nothing -------------------------------------------------------------
src_out=$(source "$script" 2>&1) || bad "sourcing $script failed or exited: $src_out"
[[ -z $src_out ]] || bad "sourcing $script printed: $src_out"
# shellcheck source=/dev/null
source "$script"
set +e
set -u
for fn in main ver_cmp validate_pins validate_tags_file; do
	declare -F "$fn" >/dev/null || bad "after sourcing $script the function $fn must exist"
done
declare -F main >/dev/null || exit 1

# the real Codex wrapper, with io_gh stubbed: the REST list of 100 releases is too large for GitHub to serve
t AC-012 "io_codex_releases asks GraphQL for the one asset it needs"
q=$(io_gh() { printf '%s ' "$@"; } && io_codex_releases)
[[ $q == "api graphql "* && $q == *'name: "codex-x86_64-unknown-linux-musl.tar.gz"'* ]] ||
	bad "unexpected gh call: $(printf '%q' "$q")"

# the wrapper's --jq filter over a canned GraphQL answer. dilu-runner may lack jq: then the skip is printed.
t AC-012 "io_codex_releases: lines from a GraphQL answer"
if command -v jq >/dev/null; then
	gql() ( # JSON: runs the real wrapper, io_gh being jq over JSON with the filter the wrapper passes
		set -o pipefail
		json=$1
		io_gh() {
			while (($# > 1)) && [[ $1 != --jq ]]; do shift; done
			printf '%s' "$json" | jq -r "$2"
		}
		io_codex_releases
	)
	hex=$(printf '%064d' 7)
	node() { # tag draft prerelease assets
		printf '{"tagName":"%s","isDraft":%s,"isPrerelease":%s,"publishedAt":"2026-01-02T03:04:05Z","releaseAssets":{"nodes":[%s]}}' "$1" "$2" "$3" "$4"
	}
	page() { printf '{"data":{"repository":{"releases":{"nodes":[%s]}}}}' "$1"; }
	out=$(gql "$(page "$(node rust-v1.2.3 false false "{\"digest\":\"sha256:$hex\"}"),$(node rust-v1.3.0 true false ""),$(node rust-v1.2.4-alpha.1 false true ""),$(node rust-v1.2.2 false false '{"digest":null}')")") ||
		bad "a good answer must succeed"
	want="rust-v1.2.3 0 1767323045 $hex"$'\nrust-v1.2.4-alpha.1 1 1767323045 -\nrust-v1.2.2 0 1767323045 -'
	[[ $out == "$want" ]] || bad "got $(printf '%q' "$out"), want $(printf '%q' "$want")"
	for json in '{"data":null}' '{"data":{"repository":null}}' '{"errors":[{"message":"timeout"}]}' '<html>' \
		"$(page "$(node rust-v1.2.3 false false "" | jq -c '.publishedAt = null')")"; do
		gql "$json" >/dev/null 2>&1 && bad "this answer must fail the wrapper: $json"
	done
	unset -f gql node page
else
	echo "skip $cur_ac $cur_name: no jq"
fi
(io_gh() { return 1; } && io_codex_releases) && bad "a failed gh call must fail the wrapper"

H=3600
hx() { # char: 64 copies
	local s
	printf -v s '%64s' ""
	printf '%s' "${s// /$1}"
}
C0=$(hx c) C1=$(hx 1) D0=$(hx d) D1=$(hx b) F0=$(hx f) F1=$(hx a) E0=$(hx e)

mk_pins() { # claude_v claude_h codex_v codex_h feiyi_h
	printf 'CLAUDE_CODE_VERSION=%s\nCLAUDE_CODE_SHA256=%s\nCODEX_VERSION=%s\nCODEX_SHA256=%s\nFEIYI_SHA256=%s\n' "$1" "$2" "$3" "$4" "$5"
}
mk_tags() { # claude_v codex_v feiyi_h
	printf 'latest\nclaude-%s-codex-%s\nfeiyi-%s\n' "$1" "$2" "${3:0:12}"
}
PINS0=$(mk_pins 2.1.358 "$C0" 0.180.0 "$D0" "$F0")
PINS0+=$'\n'
TAGS0=$(mk_tags 2.1.358 0.180.0 "$F0")
TAGS0+=$'\n'

# =============================================================================================================
# feiyi-pins.sh unit rows
# =============================================================================================================
perr=""
pcheck() { # fn args...: captures stderr; stdout must stay empty
	local o
	o=$("$@" 2>"$errf")
	PRC=$?
	perr=""
	IFS= read -r -d '' perr <"$errf" || true
	[[ -z $o ]] || bad "$1 printed on stdout: $(printf '%q' "$o")"
}
pins_ok() {
	t AC-012 "validate_pins accepts: $1"
	pcheck validate_pins "$2"
	((PRC == 0)) || bad "rejected a good file; stderr: $perr"
}
pins_no() {
	t AC-012 "validate_pins rejects: $1"
	pcheck validate_pins "$2"
	((PRC == 1)) || bad "exit $PRC, want 1"
	[[ $perr == "feiyi-pins: "* ]] || bad "stderr must start with 'feiyi-pins: ', got $(printf '%q' "$perr")"
}
pins_ok "the seed shape" "$PINS0"
pins_ok "large versions" "$(mk_pins 12.345.6789 "$C0" 0.0.0 "$D0" "$F0")"$'\n'
pins_no "four lines" $'CLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_SHA256='"$C0"$'\nCODEX_VERSION=0.180.0\nCODEX_SHA256='"$D0"$'\n'
pins_no "six lines" "${PINS0}EXTRA=1"$'\n'
pins_no "empty text" ""
pins_no "empty line at the end" "$PINS0"$'\n'
pins_no "no final newline" "${PINS0%$'\n'}"
pins_no "CRLF" "${PINS0//$'\n'/$'\r\n'}"
pins_no "keys in another order" $'CODEX_VERSION=0.180.0\nCODEX_SHA256='"$D0"$'\nCLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_SHA256='"$C0"$'\nFEIYI_SHA256='"$F0"$'\n'
pins_no "FEIYI_SHA256 first" "FEIYI_SHA256=$F0"$'\n'"${PINS0%FEIYI_SHA256=*}"
pins_no "duplicate key replacing another" $'CLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_VERSION=2.1.358\nCODEX_VERSION=0.180.0\nCODEX_SHA256='"$D0"$'\nFEIYI_SHA256='"$F0"$'\n'
pins_no "unknown key" "${PINS0/FEIYI_SHA256/FEIYI_SHA257}"
pins_no "lower-case key" "${PINS0/CODEX_VERSION/codex_version}"
pins_no "two part version" "${PINS0/2.1.358/2.1}"
pins_no "four part version" "${PINS0/2.1.358/2.1.358.1}"
pins_no "v prefix" "${PINS0/2.1.358/v2.1.358}"
pins_no "pre-release version" "${PINS0/2.1.358/2.1.358-rc.1}"
pins_no "x in the version" "${PINS0/2.1.358/2.1.x}"
pins_no "empty version" "${PINS0/2.1.358/}"
pins_no "hash of 63 digits" "${PINS0/"$C0"/${C0:0:63}}"
pins_no "hash of 65 digits" "${PINS0/"$C0"/${C0}c}"
pins_no "upper-case hash" "${PINS0/"$D0"/${D0^^}}"
pins_no "non-hex hash" "${PINS0/"$F0"/${F0:0:63}g}"
pins_no "space around equals" "${PINS0/CODEX_VERSION=/CODEX_VERSION = }"
pins_no "trailing space" "${PINS0/0.180.0/0.180.0 }"
pins_no "comment line" "# c"$'\n'"$PINS0"
pins_no "shell metacharacter in a version" "${PINS0/0.180.0/0.180.\$x}"
pins_no "Unicode digit lookalike" "${PINS0/2.1.358/2.1.35$'\xd9\xa8'}"

tags_ok() {
	t AC-006 "validate_tags_file accepts: $1"
	pcheck validate_tags_file "$2" "$3"
	((PRC == 0)) || bad "rejected a good file; stderr: $perr"
}
tags_no() {
	t AC-006 "validate_tags_file rejects: $1"
	pcheck validate_tags_file "$2" "$3"
	((PRC == 1)) || bad "exit $PRC, want 1"
	[[ $perr == "feiyi-pins: "* ]] || bad "stderr must start with 'feiyi-pins: ', got $(printf '%q' "$perr")"
}
tags_ok "the seed shape" "$TAGS0" "$PINS0"
tags_no "readable tag names another Claude version" $'latest\nclaude-2.1.359-codex-0.180.0\nfeiyi-ffffffffffff\n' "$PINS0"
tags_no "readable tag names another Codex version" $'latest\nclaude-2.1.358-codex-0.181.0\nfeiyi-ffffffffffff\n' "$PINS0"
tags_no "feiyi tag names another hash" $'latest\nclaude-2.1.358-codex-0.180.0\nfeiyi-999999999999\n' "$PINS0"
tags_no "feiyi tag of 11 digits" $'latest\nclaude-2.1.358-codex-0.180.0\nfeiyi-fffffffffff\n' "$PINS0"
tags_no "feiyi tag of 13 digits" $'latest\nclaude-2.1.358-codex-0.180.0\nfeiyi-fffffffffffff\n' "$PINS0"
tags_no "latest missing" $'claude-2.1.358-codex-0.180.0\nfeiyi-ffffffffffff\n' "$PINS0"
tags_no "order swapped" $'claude-2.1.358-codex-0.180.0\nlatest\nfeiyi-ffffffffffff\n' "$PINS0"
tags_no "two lines" $'latest\nclaude-2.1.358-codex-0.180.0\n' "$PINS0"
tags_no "four lines" "${TAGS0}extra"$'\n' "$PINS0"
tags_no "an extra sha- line" $'latest\nclaude-2.1.358-codex-0.180.0\nsha-feiyi\n' "$PINS0"
tags_no "no final newline" "${TAGS0%$'\n'}" "$PINS0"
tags_no "CRLF" "${TAGS0//$'\n'/$'\r\n'}" "$PINS0"
tags_no "empty file" "" "$PINS0"


# sig_status_ok: the gpg status lines of a manifest signature (fixtures, no gpg here)
FP=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
SUB=0123456789ABCDEF0123456789ABCDEF01234567
OTHER=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
sig_good="[GNUPG:] NEWSIG"$'\n'"[GNUPG:] KEY_CONSIDERED $FP 0"$'\n'"[GNUPG:] GOODSIG BAA929FF1A7ECACE Claude Code Release Signing"$'\n'"[GNUPG:] VALIDSIG $FP 2026-12-20 1797700000 0 4 0 1 10 00 $FP"
sig_ok() { # name status want(0|1)
	sig_status_ok "$2" "$FP" 2>/dev/null
	local r=$?
	((r == $3)) || bad "sig_status_ok on '$1' returned $r, want $3"
}
t AC-012 "sig_status_ok: a good signature by the pinned key passes"
sig_ok "good" "$sig_good" 0
sig_ok "good, made by a subkey of the pinned primary key" "${sig_good/VALIDSIG $FP/VALIDSIG $SUB}" 0
t AC-012 "sig_status_ok: an expired key (EXPKEYSIG next to a VALIDSIG) fails"
sig_ok "expired key" "${sig_good/GOODSIG/EXPKEYSIG}" 1
sig_ok "expired key, GOODSIG kept as well" "$sig_good"$'\n[GNUPG:] EXPKEYSIG BAA929FF1A7ECACE x' 1
sig_ok "expired signature" "$sig_good"$'\n[GNUPG:] EXPSIG BAA929FF1A7ECACE x' 1
t AC-012 "sig_status_ok: a revoked key fails"
sig_ok "revoked key" "$sig_good"$'\n[GNUPG:] REVKEYSIG BAA929FF1A7ECACE x' 1
sig_ok "revoked key without GOODSIG" "${sig_good/GOODSIG/REVKEYSIG}" 1
t AC-012 "sig_status_ok: a bad or unverifiable signature fails"
sig_ok "BADSIG" "${sig_good/GOODSIG/BADSIG}" 1
sig_ok "ERRSIG" $'[GNUPG:] ERRSIG BAA929FF1A7ECACE 1 10 00 1797700000 9 '"$FP" 1
sig_ok "ERRSIG next to a good one" "$sig_good"$'\n[GNUPG:] ERRSIG BAA929FF1A7ECACE 1 10 00 1797700000 9 x' 1
t AC-012 "sig_status_ok: the primary fingerprint must be the pin, exactly"
sig_ok "wrong primary fingerprint" "${sig_good/%$FP/$OTHER}" 1
sig_ok "pin as a prefix of a longer last field" "${sig_good}00" 1
sig_ok "pin as a suffix of a longer last field" "${sig_good/%$FP/00$FP}" 1
sig_ok "lower-case pin" "${sig_good/%$FP/${FP,,}}" 1
sig_ok "VALIDSIG cut short, last field is the class" "[GNUPG:] GOODSIG BAA929FF1A7ECACE x"$'\n'"[GNUPG:] VALIDSIG $FP 2026-12-20 1797700000 0 4 0 1 10 00" 1
t AC-012 "sig_status_ok: GOODSIG and VALIDSIG are both needed"
sig_ok "no GOODSIG" "${sig_good/GOODSIG BAA929FF1A7ECACE Claude Code Release Signing/NOTE x}" 1
sig_ok "no VALIDSIG" "[GNUPG:] GOODSIG BAA929FF1A7ECACE x" 1
sig_ok "empty status" "" 1
sig_ok "text that only mentions the pin" "the key is $FP" 1
sig_ok "a status line not at the start of the line" "x [GNUPG:] GOODSIG a"$'\n'"x [GNUPG:] VALIDSIG $FP 1 1 0 4 0 1 10 00 $FP" 1
# ver_cmp
vc() { # a b want
	ver_cmp "$1" "$2" 2>"$errf"
	[[ ${REPLY-} == "$3" ]] || bad "ver_cmp $1 $2 gave ${REPLY-nothing}, want $3"
	[[ ! -s $errf ]] || bad "ver_cmp $1 $2 printed on stderr: $(<"$errf")"
}
t AC-010 "ver_cmp: 2.1.9 against 2.1.10 (a string compare gets this wrong)"
vc 2.1.9 2.1.10 -1
vc 2.1.10 2.1.9 1
t AC-010 "ver_cmp: 1.99.0 against 2.0.0"
vc 1.99.0 2.0.0 -1
vc 2.0.0 1.99.0 1
t AC-013 "ver_cmp: equal, and the three fields each decide"
vc 2.1.358 2.1.358 0
vc 0.0.0 0.0.0 0
vc 3.0.0 2.9.9 1
vc 2.2.0 2.1.9 1
vc 2.1.1 2.1.0 1
t AC-013 "ver_cmp: leading zeros are decimal, not octal, and raise no error"
vc 2.08.0 2.8.0 0
vc 2.09.1 2.10.0 -1
vc 2.1.010 2.1.9 1
t AC-013 "ver_cmp: a 20 digit field does not wrap around"
vc 99999999999999999999.0.0 2.1.0 1
vc 2.1.0 99999999999999999999.0.0 -1
vc 18446744073709551617.0.0 1.0.0 1

# =============================================================================================================
# feiyi-resolve.sh: the stubbed world
# =============================================================================================================
NOW=1798000000
NOW_CALLS=0
NPM=""
CODEX=""
FSHA=""
FHASH=""
FHASH_RC=0
declare -A CM_OUT=() CM_RC=()
CM_DEFAULT=1
NPM_RC=0 CODEX_RC=0 FSHA_RC=0

log() { printf '%s\n' "$*" >>"$calls"; }
io_now() {
	log "io_now"
	printf '%s\n' "$NOW"
}
io_npm_versions() {
	log "io_npm_versions"
	printf '%s' "$NPM"
	return "$NPM_RC"
}
io_codex_releases() {
	log "io_codex_releases"
	printf '%s' "$CODEX"
	return "$CODEX_RC"
}
io_claude_manifest() {
	log "io_claude_manifest $1"
	if [[ -n ${CM_RC[$1]-} ]]; then
		[[ -n ${CM_OUT[$1]-} ]] && printf '%s\n' "${CM_OUT[$1]}"
		return "${CM_RC[$1]}"
	fi
	if [[ -n ${CM_OUT[$1]-} ]]; then
		printf '%s\n' "${CM_OUT[$1]}"
		return 0
	fi
	if ((CM_DEFAULT)); then
		printf '%s %s\n' "$1" "$E0"
		return 0
	fi
	return 4
}
io_feiyi_sha() {
	log "io_feiyi_sha"
	printf '%s' "$FSHA"
	return "$FSHA_RC"
}
io_hash() {
	log "io_hash $1"
	printf '%s\n' "$FHASH"
	return "$FHASH_RC"
}
FEIYI_URL=https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl
FEIYI_NAME=feiyi-x86_64-linux-musl

STALE=STALE-SENTINEL
rc=0
sout=""
serr=""
cand_env=""
cand_tags=""
gho=""
gsum=""
world() { # a world where upstream equals the pins; tests then change a part
	NOW=1798000000
	NPM="2.1.358 $((NOW - 200 * H))"$'\n'
	CODEX="rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
	FSHA="$F0 $FEIYI_NAME"$'\n'
	FHASH=$F0
	FHASH_RC=0 NPM_RC=0 CODEX_RC=0 FSHA_RC=0
	CM_OUT=()
	CM_RC=()
	CM_DEFAULT=1
	PINS_TEXT=$PINS0
	TAGS_TEXT=$TAGS0
}
slurp() { # file var: whole file into a variable, "" when empty
	local v=""
	IFS= read -r -d '' v <"$1" || true
	printf -v "$2" '%s' "$v"
}
go() { # runs main in a subshell with an empty PATH
	: >"$calls"
	: >"$ghout"
	: >"$ghsum"
	printf '%s' "$PINS_TEXT" >"$pins_in"
	printf '%s' "$TAGS_TEXT" >"$tags_in"
	printf '%s' "$STALE" >"$fx/versions.env"
	printf '%s' "$STALE" >"$fx/tags"
	(
		export PINS_FILE=$pins_in TAGS_FILE=$tags_in OUT=$fx GITHUB_OUTPUT=$ghout GITHUB_STEP_SUMMARY=$ghsum
		export LC_ALL=C
		PATH=
		main
	) >"$outf" 2>"$errf"
	rc=$?
	slurp "$outf" sout
	slurp "$errf" serr
	slurp "$fx/versions.env" cand_env
	slurp "$fx/tags" cand_tags
	slurp "$ghout" gho
	slurp "$ghsum" gsum
}
expect() { # env text, tags text, changed true|false, exit code
	((rc == $4)) || bad "exit $rc, want $4; stdout: $sout stderr: $serr"
	[[ $cand_env == "$1" ]] || bad "candidate versions.env was $(printf '%q' "$cand_env"), want $(printf '%q' "$1")"
	[[ $cand_tags == "$2" ]] || bad "candidate tags was $(printf '%q' "$cand_tags"), want $(printf '%q' "$2")"
	[[ $gho == *"changed=$3"* ]] || bad "GITHUB_OUTPUT must say changed=$3, got $(printf '%q' "$gho")"
	local other=true
	[[ $3 == true ]] && other=false
	[[ $gho != *"changed=$other"* ]] || bad "GITHUB_OUTPUT must not say changed=$other, got $(printf '%q' "$gho")"
	annotations_ok
}
annotations_ok() { # every line of stdout that starts with :: is one of ours
	local l
	while IFS= read -r l; do
		[[ $l != "::"* || $l == "::error::feiyi-resolve: "* || $l == "::warning::feiyi-resolve: "* ]] ||
			bad "an output line starts a workflow command the script did not mean to: $(printf '%q' "$l")"
	done <<<"$sout"
}
called() { # needle: the call log holds the line
	local c
	slurp "$calls" c
	[[ $'\n'$c == *$'\n'"$1"$'\n'* ]]
}
count_calls() { # prefix
	local c n=0 l
	slurp "$calls" c
	while IFS= read -r l; do [[ $l == "$1"* ]] && ((n++)); done <<<"$c"
	printf '%s' "$n"
}
errors() { # number of ::error:: lines on stdout
	local n=0 l
	while IFS= read -r l; do [[ $l == "::error::"* ]] && ((n++)); done <<<"$sout"
	printf '%s' "$n"
}
warnings() {
	local n=0 l
	while IFS= read -r l; do [[ $l == "::warning::"* ]] && ((n++)); done <<<"$sout"
	printf '%s' "$n"
}
unchanged_expect() { expect "$PINS0" "$TAGS0" false "${1:-0}"; }

NEWC=2.1.359
NEWC_H=$E0

pe() { # claude_v claude_h codex_v codex_h feiyi_h: expected env text
	mk_pins "$@"
	printf '\n'
}
te() { # claude_v codex_v feiyi_h
	mk_tags "$@"
	printf '\n'
}
ex() { # expected pins and tags built from the five parts: ex cv ch xv xh fh ; sets E_ENV E_TAGS
	E_ENV=$(mk_pins "$1" "$2" "$3" "$4" "$5")$'\n'
	E_TAGS=$(mk_tags "$1" "$3" "$5")$'\n'
}

# --- AC-007: nothing changed -------------------------------------------------------------------------------
t AC-007 "upstream equals the pins: no change, green, candidates equal the current files"
world
go
unchanged_expect 0
((($(count_calls io_now)) == 1)) || bad "io_now must be called exactly once, was $(count_calls io_now)"
(($(errors) == 0)) || bad "no ::error:: lines expected"
called "io_hash $FEIYI_URL" || bad "feiyi must be cross-checked with io_hash of $FEIYI_URL"

# --- AC-008: one dependency newer ---------------------------------------------------------------------------
t AC-008 "a Claude Code version 100 hours old is adopted: versions.env and tags change, nothing else"
world
NPM="2.1.358 $((NOW - 200 * H))"$'\n'"$NEWC $((NOW - 100 * H))"$'\n'
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
called "io_claude_manifest $NEWC" || bad "the manifest of the chosen version must be fetched"
[[ $gsum == *2.1.358* && $gsum == *"$NEWC"* ]] || bad "the step summary must name the old and the new version, got $(printf '%q' "$gsum")"

t AC-008 "only Codex is newer: the readable tag and the Codex pin change, Claude and feiyi stay"
world
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0

t AC-008 "only feiyi is newer (no cooldown): FEIYI_SHA256 and the feiyi- tag change"
world
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH=$F1
go
ex 2.1.358 "$C0" 0.180.0 "$D0" "$F1"
expect "$E_ENV" "$E_TAGS" true 0
[[ $cand_tags == *"feiyi-${F1:0:12}"* ]] || bad "the third tag must hold the first 12 digits of the new hash"

t AC-008 "all three newer at once: one candidate pair with all three changes"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'"2.1.358 $((NOW - 200 * H))"$'\n'
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH=$F1
go
ex "$NEWC" "$NEWC_H" 0.181.0 "$D1" "$F1"
expect "$E_ENV" "$E_TAGS" true 0

# --- AC-010: the 72 hour cooldown -------------------------------------------------------------------------
t AC-010 "Claude Code X 20 hours old and W 100 hours old: picks W"
world
NPM="2.1.360 $((NOW - 20 * H))"$'\n'"$NEWC $((NOW - 100 * H))"$'\n'"2.1.358 $((NOW - 200 * H))"$'\n'
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
called "io_claude_manifest 2.1.360" && bad "a version 20 hours old must not even be fetched"
t AC-010 "a release exactly 72 hours old is eligible"
world
NPM="$NEWC $((NOW - 72 * H))"$'\n'
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-010 "a release 72 hours minus one second old is not eligible"
world
NPM="$NEWC $((NOW - 72 * H + 1))"$'\n'
go
unchanged_expect 0
t AC-010 "all Claude Code releases too young: the pin stays, green"
world
NPM="2.1.360 $((NOW - 1 * H))"$'\n'"$NEWC $((NOW - 71 * H))"$'\n'
go
unchanged_expect 0
t AC-010 "a release published in the future (clock skew) is too young"
world
NPM="$NEWC $((NOW + 5 * H))"$'\n'
go
unchanged_expect 0
t AC-010 "Codex follows the same rule on published_at: 20 hours old skipped for 100 hours old"
world
CODEX="rust-v0.182.0 0 $((NOW - 20 * H)) $D1"$'\n'"rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-010 "Codex too young everywhere: pin stays"
world
CODEX="rust-v0.182.0 0 $((NOW - 20 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
unchanged_expect 0
t AC-010 "Codex exactly 72 hours: eligible; 72 hours minus one second: not"
world
CODEX="rust-v0.181.0 0 $((NOW - 72 * H)) $D1"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
CODEX="rust-v0.181.0 0 $((NOW - 72 * H + 1)) $D1"$'\n'
go
unchanged_expect 0
t AC-010 "feiyi has no cooldown: a hash that differs is adopted at once (the release asset is rolling, a held-back pin would stop the build)"
world
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH=$F1
go
[[ $gho == *changed=true* ]] || bad "feiyi must change without any age check"

# --- AC-013: never downgrade ------------------------------------------------------------------------------
t AC-013 "every Claude Code candidate is older than the pin: the pin stays, no manifest call"
world
NPM="2.1.357 $((NOW - 200 * H))"$'\n'"2.0.5 $((NOW - 300 * H))"$'\n'
go
unchanged_expect 0
called "io_claude_manifest 2.1.357" && bad "an older version must not be fetched"
t AC-013 "the pin itself is the newest eligible: no manifest call"
world
go
unchanged_expect 0
(($(warnings) == 0)) || bad "no warning when the pin is reached"
((($(count_calls io_claude_manifest)) == 0)) || bad "no manifest call expected when the pin is the newest eligible"
t AC-013 "every Codex release is older than the pin: the pin stays"
world
CODEX="rust-v0.179.0 0 $((NOW - 300 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
unchanged_expect 0
t AC-013 "a pin newer than every candidate stays (a withdrawn release)"
world
NPM="2.1.300 $((NOW - 300 * H))"$'\n'
CODEX="rust-v0.100.0 0 $((NOW - 300 * H)) $D1"$'\n'
go
unchanged_expect 0
t AC-010 "version order is numeric: 2.1.9 pinned, 2.1.10 published"
world
PINS_TEXT=$(mk_pins 2.1.9 "$C0" 0.180.0 "$D0" "$F0")$'\n'
TAGS_TEXT=$(mk_tags 2.1.9 0.180.0 "$F0")$'\n'
NPM="2.1.9 $((NOW - 300 * H))"$'\n'"2.1.10 $((NOW - 100 * H))"$'\n'
go
ex 2.1.10 "$E0" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-010 "version order is numeric: 1.99.0 pinned, 2.0.0 published"
world
PINS_TEXT=$(mk_pins 1.99.0 "$C0" 0.180.0 "$D0" "$F0")$'\n'
TAGS_TEXT=$(mk_tags 1.99.0 0.180.0 "$F0")$'\n'
NPM="1.99.0 $((NOW - 300 * H))"$'\n'"2.0.0 $((NOW - 100 * H))"$'\n'
go
ex 2.0.0 "$E0" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-013 "numeric order never downgrades: 2.1.10 pinned, 2.1.9 published"
world
PINS_TEXT=$(mk_pins 2.1.10 "$C0" 0.180.0 "$D0" "$F0")$'\n'
TAGS_TEXT=$(mk_tags 2.1.10 0.180.0 "$F0")$'\n'
NPM="2.1.9 $((NOW - 300 * H))"$'\n'"2.1.10 $((NOW - 200 * H))"$'\n'
go
expect "$PINS_TEXT" "$TAGS_TEXT" false 0
t AC-010 "Codex numeric order: 0.9.0 pinned, 0.10.0 published"
world
PINS_TEXT=$(mk_pins 2.1.358 "$C0" 0.9.0 "$D0" "$F0")$'\n'
TAGS_TEXT=$(mk_tags 2.1.358 0.9.0 "$F0")$'\n'
CODEX="rust-v0.10.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.9.0 0 $((NOW - 300 * H)) $D0"$'\n'
go
ex 2.1.358 "$C0" 0.10.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0

# --- Claude Code candidates and manifests -----------------------------------------------------------------
t AC-012 "npm lines that are not x.y.z or have no numeric epoch are ignored"
world
NPM="2.1.360-rc.1 $((NOW - 100 * H))"$'\n'"2.1.x $((NOW - 100 * H))"$'\n'"v2.1.361 $((NOW - 100 * H))"$'\n'"2.1.362 notanumber"$'\n'"$NEWC $((NOW - 100 * H))"$'\n'"2.1.358 $((NOW - 200 * H))"$'\n'
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-012 "npm output with extra spaces or a third field: that line is ignored"
world
NPM="2.1.360 $((NOW - 100 * H)) extra"$'\n'"$NEWC $((NOW - 100 * H))"$'\n'
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-012 "first candidate's manifest answers 404 (exit 4): falls to the next one"
world
NPM="2.1.360 $((NOW - 100 * H))"$'\n'"$NEWC $((NOW - 110 * H))"$'\n'"2.1.358 $((NOW - 200 * H))"$'\n'
CM_RC[2.1.360]=4
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
called "io_claude_manifest 2.1.360" || bad "the newest candidate must be tried first"
t AC-012 "all candidates answer 404: the pin stays and the run is green (decided here)"
world
NPM="2.1.360 $((NOW - 100 * H))"$'\n'"$NEWC $((NOW - 110 * H))"$'\n'"2.1.358 $((NOW - 200 * H))"$'\n'
CM_DEFAULT=0
go
unchanged_expect 0
(($(warnings) == 1)) || bad "want one ::warning:: when every candidate answered 404, got $(warnings)"
t AC-012 "at most five candidates are tried, newest first"
world
NPM=""
for v in 2.1.359 2.1.360 2.1.361 2.1.362 2.1.363 2.1.364 2.1.365; do NPM+="$v $((NOW - 100 * H))"$'\n'; done
NPM+="2.1.358 $((NOW - 200 * H))"$'\n'
CM_DEFAULT=0
go
unchanged_expect 0
((($(count_calls io_claude_manifest)) == 5)) || bad "want 5 manifest calls, got $(count_calls io_claude_manifest)"
called "io_claude_manifest 2.1.365" || bad "newest candidate must be tried"
called "io_claude_manifest 2.1.361" || bad "fifth newest must be tried"
called "io_claude_manifest 2.1.360" && bad "sixth newest must not be tried"
(($(warnings) == 1)) || bad "want one ::warning:: when all five candidates answered 404, got $(warnings)"
t AC-012 "manifest wrapper fails with exit 1: Claude keeps its pin, the others still update, run red"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'
CM_RC[$NEWC]=1
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 1
(($(errors) >= 1)) || bad "an ::error:: line is expected"
t AC-012 "manifest exit 4 on the first candidate and exit 1 on the second: failure, pin stays"
world
NPM="2.1.360 $((NOW - 100 * H))"$'\n'"$NEWC $((NOW - 110 * H))"$'\n'
CM_RC[2.1.360]=4
CM_RC[$NEWC]=1
go
unchanged_expect 1
t AC-012 "manifest exit 2 or 127 (any other code) is a failure, not a skip"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CM_RC[$NEWC]=127
go
unchanged_expect 1
t AC-012 "manifest version differs from the requested one"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CM_OUT[$NEWC]="2.1.360 $E0"
go
unchanged_expect 1
t AC-012 "manifest checksum missing"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CM_OUT[$NEWC]="$NEWC"
go
unchanged_expect 1
t AC-012 "manifest checksum 63 digits"
CM_OUT[$NEWC]="$NEWC ${E0:0:63}"
go
unchanged_expect 1
t AC-012 "manifest checksum upper case"
CM_OUT[$NEWC]="$NEWC ${E0^^}"
go
unchanged_expect 1
t AC-012 "manifest checksum with a trailing field"
CM_OUT[$NEWC]="$NEWC $E0 extra"
go
unchanged_expect 1
t AC-012 "manifest answer with two lines"
CM_OUT[$NEWC]="$NEWC $E0"$'\n'"$NEWC $E0"
go
unchanged_expect 1
t AC-012 "manifest wrapper prints nothing and exits 0"
CM_OUT=()
CM_RC[$NEWC]=0
go
unchanged_expect 1
t AC-012 "Claude npm answer empty: Claude fails, Codex still updates"
world
NPM=""
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 1
t AC-012 "Claude npm answer is garbage (an HTML page)"
world
NPM=$'<html>\n<body>503</body>\n'
go
unchanged_expect 1
t AC-012 "Claude npm wrapper exits non-zero"
world
NPM_RC=22
go
unchanged_expect 1
t AC-012 "Claude npm answer whose every line is unusable"
world
NPM="x y"$'\n'"2.1 3"$'\n'
go
unchanged_expect 1

# --- AC-011: Codex ----------------------------------------------------------------------------------------
t AC-011 "a newer Codex prerelease is skipped for the newest stable one"
world
CODEX="rust-v0.183.0-alpha.1 1 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-011 "a prerelease whose tag is odd does not fail Codex (it is skipped before the tag check)"
world
CODEX="whatever 1 $((NOW - 100 * H)) -"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
unchanged_expect 0
t AC-011 "a stable tag without rust-v is skipped with a ::warning::, no failure"
world
CODEX="v0.200.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
(($(warnings) == 1)) || bad "want exactly one ::warning:: line, got $(warnings)"
(($(errors) == 0)) || bad "no ::error:: expected"
t AC-011 "a malformed rust-v tag (two part) fails Codex only: pin stays, Claude updates, run red"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CODEX="rust-v0.181 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 1
t AC-011 "a stable tag rust-v0.181.0-beta.1 does not match x.y.z and fails Codex"
world
CODEX="rust-v0.181.0-beta.1 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
unchanged_expect 1
t AC-011 "a rust-v tag with a trailing dot or text fails Codex"
for tg in rust-v0.181.0. rust-v0.181.0x rust-v.0.1 rust-v rust-vx.y.z RUST-v0.181.0; do
	world
	CODEX="$tg 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
	go
	if [[ $tg == RUST-v0.181.0 ]]; then
		unchanged_expect 0
	else
		unchanged_expect 1
	fi
done
t AC-011 "a 100 line Codex answer: the right release is picked"
world
CODEX=""
for ((i = 1; i <= 100; i++)); do
	CODEX+="rust-v0.$((100 + i)).0 0 $((NOW - (400 - i) * H)) $D1"$'\n'
done
go
ex 2.1.358 "$C0" 0.200.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-011 "a 100 line Codex answer with the newest 30 too young: picks the newest eligible"
world
CODEX=""
for ((i = 1; i <= 100; i++)); do
	age=$((i * 10))
	CODEX+="rust-v0.$((300 - i)).0 0 $((NOW - age * H)) $D1"$'\n'
done
go
# release i has version 0.(300-i).0 and age 10*i hours; eligible when 10*i >= 72, i >= 8; newest eligible is i=8
ex 2.1.358 "$C0" 0.292.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0
t AC-012 "Codex answer empty"
world
CODEX=""
go
unchanged_expect 1
t AC-012 "Codex answer is garbage"
world
CODEX=$'<html>\n'
go
unchanged_expect 1
t AC-012 "Codex wrapper exits non-zero"
world
CODEX_RC=1
go
unchanged_expect 1
t AC-012 "Codex chosen release has no digest (-)"
world
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) -"$'\n'"rust-v0.180.0 0 $((NOW - 200 * H)) $D0"$'\n'
go
unchanged_expect 1
t AC-012 "Codex digest 63 digits"
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) ${D1:0:63}"$'\n'
go
unchanged_expect 1
t AC-012 "Codex digest upper case"
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) ${D1^^}"$'\n'
go
unchanged_expect 1
t AC-012 "Codex epoch not numeric on the chosen line"
CODEX="rust-v0.181.0 0 soon $D1"$'\n'
go
unchanged_expect 1
t AC-012 "Codex line with a missing field"
CODEX="rust-v0.181.0 0 $((NOW - 100 * H))"$'\n'
go
unchanged_expect 1
t AC-012 "Codex draft-free answer: a digest-less older stable release does not matter when a newer one is picked"
world
CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'"rust-v0.179.0 0 $((NOW - 300 * H)) -"$'\n'
go
ex 2.1.358 "$C0" 0.181.0 "$D1" "$F0"
expect "$E_ENV" "$E_TAGS" true 0

# --- feiyi cross-check ------------------------------------------------------------------------------------
t AC-012 "feiyi .sha256 and the hashed binary disagree: feiyi keeps its pin, others update, run red"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH=$F0
go
ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F0"
expect "$E_ENV" "$E_TAGS" true 1
t AC-012 "feiyi .sha256 names another file"
world
FSHA="$F1 feiyi-aarch64-linux-musl"$'\n'
FHASH=$F1
go
unchanged_expect 1
t AC-012 "feiyi .sha256 has a short hash"
FSHA="${F1:0:63} $FEIYI_NAME"$'\n'
FHASH=$F1
go
unchanged_expect 1
t AC-012 "feiyi .sha256 has an upper-case hash"
FSHA="${F1^^} $FEIYI_NAME"$'\n'
FHASH=${F1^^}
go
unchanged_expect 1
t AC-012 "feiyi .sha256 is empty"
FSHA=""
go
unchanged_expect 1
t AC-012 "feiyi .sha256 is an HTML page"
FSHA=$'<html>\n'
go
unchanged_expect 1
t AC-012 "feiyi .sha256 has a trailing field"
FSHA="$F1 $FEIYI_NAME extra"$'\n'
go
unchanged_expect 1
t AC-012 "feiyi .sha256 wrapper exits non-zero"
world
FSHA_RC=22
go
unchanged_expect 1
t AC-012 "feiyi io_hash fails"
world
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH_RC=1
FHASH=""
go
unchanged_expect 1
t AC-012 "feiyi io_hash prints a short hash that equals nothing"
world
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH=${F1:0:63}
go
unchanged_expect 1
t AC-012 "feiyi .sha256 equals the pin: the binary is still hashed (cross-check on every run)"
world
go
called "io_hash $FEIYI_URL" || bad "io_hash must be called even when the .sha256 equals the pin"

# --- AC-012 and invariant 11: one failing dependency never changes another ------------------------------
t AC-012 "invariant 11: each dependency failing alone leaves the other two free to change"
for failing in claude codex feiyi; do
	world
	NPM="$NEWC $((NOW - 100 * H))"$'\n'
	CODEX="rust-v0.181.0 0 $((NOW - 100 * H)) $D1"$'\n'
	FSHA="$F1 $FEIYI_NAME"$'\n'
	FHASH=$F1
	case $failing in
	claude) NPM=$'<html>\n'; ex 2.1.358 "$C0" 0.181.0 "$D1" "$F1" ;;
	codex) CODEX=$'<html>\n'; ex "$NEWC" "$NEWC_H" 0.180.0 "$D0" "$F1" ;;
	feiyi) FSHA=$'<html>\n'; ex "$NEWC" "$NEWC_H" 0.181.0 "$D1" "$F0" ;;
	esac
	go
	cur_name="invariant 11: $failing fails alone"
	expect "$E_ENV" "$E_TAGS" true 1
done
t AC-012 "two dependencies fail: the third still updates"
world
NPM=""
CODEX=""
FSHA="$F1 $FEIYI_NAME"$'\n'
FHASH=$F1
go
ex 2.1.358 "$C0" 0.180.0 "$D0" "$F1"
expect "$E_ENV" "$E_TAGS" true 1
t AC-012 "all three fail: the files equal the pins, changed=false, red"
world
NPM=""
CODEX=""
FSHA=""
go
unchanged_expect 1
((($(errors)) >= 3)) || bad "want an ::error:: line per failed dependency, got $(errors)"

# --- value escaping in error text ---------------------------------------------------------------------------
t AC-012 "an upstream value is printed through %q: no command substitution text and no line starting ::"
world
CODEX=$'rust-v$(id) 0 1 -\nrust-v0.180.0 0 1 -\n'
go
[[ $sout != *'$(id)'* ]] || bad "the raw upstream value reached stdout: $(printf '%q' "$sout")"
((rc == 1)) || bad "a malformed rust-v tag must fail Codex, exit was $rc"
t AC-012 "an upstream tag that looks like a workflow command is quoted"
world
CODEX=$'::error::injected 0 1 -\nrust-v0.180.0 0 1 -\n'
go
annotations_ok
[[ $sout != *$'\n::error::injected'* && $sout != "::error::injected"* ]] || bad "an upstream value started a workflow command"
t AC-012 "a manifest version with control characters is printed quoted"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CM_OUT[$NEWC]=$'2.1.359\x1b[31m '"$E0"
go
annotations_ok
[[ $sout != *$'\x1b'* ]] || bad "a raw escape byte reached stdout"
((rc == 1)) || bad "exit $rc, want 1"

# --- the inputs themselves ------------------------------------------------------------------------------
t AC-015 "an invalid current versions.env: exit 1, nothing written, no wrapper called"
world
PINS_TEXT=${PINS0%$'\n'}
go
((rc == 1)) || bad "exit $rc, want 1"
[[ $cand_env == "$STALE" && $cand_tags == "$STALE" ]] || bad "candidate files must not be written when the inputs are invalid"
[[ $gho != *changed=true* ]] || bad "changed=true must not be written"
((($(count_calls io_)) == 0)) || bad "no wrapper may be called, got: $(<"$calls")"
t AC-015 "an invalid current tags file (readable tag disagrees with the pins): exit 1, nothing written"
world
TAGS_TEXT=$'latest\nclaude-1.0.0-codex-0.180.0\nfeiyi-ffffffffffff\n'
go
((rc == 1)) || bad "exit $rc, want 1"
[[ $cand_env == "$STALE" ]] || bad "nothing may be written"
t AC-015 "the candidate files are written only after every new value passed feiyi-pins.sh"
world
NPM="$NEWC $((NOW - 100 * H))"$'\n'
CM_OUT[$NEWC]="$NEWC $E0"
go
validate_pins "$cand_env" 2>/dev/null || bad "the written versions.env fails validate_pins"
validate_tags_file "$cand_tags" "$cand_env" 2>/dev/null || bad "the written tags fail validate_tags_file"

# --- invariant 3 and 2: a randomised sweep ------------------------------------------------------------
t AC-010 "invariant 3: never below the pin, never younger than 72 hours, always the newest eligible (200 random worlds)"
RANDOM=20261227
ok_sweep=1
for ((iter = 0; iter < 200; iter++)); do
	world
	pmaj=$((RANDOM % 3 + 1)) pmin=$((RANDOM % 12)) ppat=$((RANDOM % 12))
	pin="$pmaj.$pmin.$ppat"
	PINS_TEXT=$(mk_pins "$pin" "$C0" 0.180.0 "$D0" "$F0")$'\n'
	TAGS_TEXT=$(mk_tags "$pin" 0.180.0 "$F0")$'\n'
	NOW=$((1790000000 + RANDOM * 100))
	n=$((RANDOM % 9))
	NPM=""
	best=""
	bestkey=-1
	for ((i = 0; i < n; i++)); do
		a=$((RANDOM % 4)) b=$((RANDOM % 14)) c=$((RANDOM % 14))
		age=$((RANDOM % 200))
		ep=$((NOW - age * H - RANDOM % 3600))
		NPM+="$a.$b.$c $ep"$'\n'
		key=$((a * 1000000 + b * 1000 + c))
		pkey=$((pmaj * 1000000 + pmin * 1000 + ppat))
		if ((ep <= NOW - 72 * H && key > pkey && key > bestkey)); then
			bestkey=$key
			best="$a.$b.$c"
		fi
	done
	go
	want=${best:-$pin}
	cand_v=${cand_env#CLAUDE_CODE_VERSION=}
	cand_v=${cand_v%%$'\n'*}
	if [[ $cand_v != "$want" ]]; then
		bad "iteration $iter: pin $pin, npm $(printf '%q' "$NPM") now $NOW: wrote $cand_v, want $want"
		ok_sweep=0
		break
	fi
done
((ok_sweep)) || true

t AC-012 "invariant 2: whatever the world, a written versions.env passes validate_pins"
RANDOM=7
for ((iter = 0; iter < 60; iter++)); do
	world
	((RANDOM % 2)) && NPM="$NEWC $((NOW - 100 * H))"$'\n'
	((RANDOM % 2)) && NPM=""
	((RANDOM % 2)) && CODEX="rust-v0.18$((RANDOM % 9)).0 0 $((NOW - 100 * H)) $D1"$'\n'
	((RANDOM % 3 == 0)) && CODEX=""
	((RANDOM % 2)) && { FSHA="$F1 $FEIYI_NAME"$'\n'; FHASH=$F1; }
	go
	validate_pins "$cand_env" 2>/dev/null || { bad "iteration $iter wrote an invalid versions.env: $(printf '%q' "$cand_env")"; break; }
	validate_tags_file "$cand_tags" "$cand_env" 2>/dev/null || { bad "iteration $iter wrote invalid tags: $(printf '%q' "$cand_tags")"; break; }
done

t AC-022 "io_now is called exactly once per run, however many candidates are tried"
world
NPM=""
for v in 2.1.359 2.1.360 2.1.361; do NPM+="$v $((NOW - 100 * H))"$'\n'; done
CM_DEFAULT=0
go
((($(count_calls io_now)) == 1)) || bad "io_now was called $(count_calls io_now) times"

t AC-022 "a manual run behaves as a scheduled run: the script reads no event name"
text=$(<"$script")
[[ $text != *GITHUB_EVENT_NAME* && $text != *github.event* ]] || bad "the resolver must not branch on the event name"

((fail)) || echo "ok feiyi-resolve"
exit "$fail"
