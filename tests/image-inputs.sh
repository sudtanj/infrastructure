#!/usr/bin/bash
# Table of cases for scripts/ci/image-inputs.sh (specs/007-feiyi-image, plan D5 and Tests; ACs 001, 004, 006;
# invariants 1, 4 and 6).
#
# INTERFACE the engineer must provide (mode 755, bash builtins only: the rows run with PATH empty)
#   image-inputs.sh NAME   reads $IMAGES_DIR/NAME/versions.env and $IMAGES_DIR/NAME/tags; IMAGES_DIR defaults
#                          to docker-images. (decided here: the override lets the test use committed fixture
#                          folders, because dilu-runner has no mkdir.)
#   stdout   on success, one "arg KEY=VALUE" line per versions.env line, in file order, then one "tag VALUE"
#            line per tags line, in file order, then one "platform VALUE" line per platforms line (022 S2).
#            Nothing else.
#   no versions.env and no tags: no output, exit 0. Only one of the two present: only its lines.
#   stderr   on exit 1 one or more lines starting "image-inputs: "; the offending text goes through printf %q.
#   exit     0 or 1. On exit 1 stdout is empty (nothing is printed before every line passed).
#   versions.env (generic grammar, FR-002): key ^[A-Z][A-Z0-9_]*$, value ^[A-Za-z0-9._-]+$, no duplicate key,
#            final newline, no CR, no empty line, no NUL.
#   tags (FR-004): at most 5 lines, each ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$, no duplicate, not starting with
#            sha- in any case, not "smoke", final newline, no empty line, no CR, no templating.
#   platforms (022 S2, check_platforms_text in feiyi-pins.sh): NAME/platforms holds LF lines, each exactly
#            linux/arm64, once, with a final newline and no NUL. No file or an empty file prints nothing.
#   max-unpacked (023 S1, check_size_text in feiyi-pins.sh): NAME/max-unpacked holds one line of 1 to 9 digits with
#            no leading zero and a final newline; prints "maxsize N" after the other lines. No file or an empty file
#            prints nothing (the workflow then uses 22000000).
#   The feiyi-specific rules (five keys in order, readable tag agrees with the pins) live in feiyi-pins.sh and
#   are tested in tests/feiyi-resolve.sh, not here.
set -uo pipefail
cd "${0%/*}/.." || exit 1

script=scripts/ci/image-inputs.sh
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

if [[ ! -f $script ]]; then
	echo "FAIL $script: [missing] the input script does not exist yet (007 task T011)"
	exit 1
fi

fx=$PWD/tests/fixtures/image-inputs
work=$fx/work
trap 'command -v rm >/dev/null && rm -f "$work/versions.env" "$work/tags" "$work/platforms" "$work/max-unpacked" "$work/.err"' EXIT
hex=$(printf 'a%.0s' {1..64})
good_env=$'CLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_SHA256='$hex$'\nCODEX_VERSION=0.180.0\nCODEX_SHA256='$hex$'\nFEIYI_SHA256='$hex$'\n'
good_tags=$'latest\nclaude-2.1.358-codex-0.180.0\nfeiyi-aaaaaaaaaaaa\n'

out=""
err=""
rc=0
errf=$fx/work/.err
run() { # name: runs the script with an empty PATH against the fixture folder
	out=$(PATH= IMAGES_DIR=$fx "$BASH" "$script" "$1" 2>"$errf")
	rc=$?
	err=""
	IFS= read -r -d '' err <"$errf" || true
}
# put ENV TAGS: writes the work folder; a literal "-" means no file
put() {
	: >"$work/versions.env"
	: >"$work/tags"
	: >"$work/platforms"
	: >"$work/max-unpacked"
	[[ $1 == - ]] || printf '%s' "$1" >"$work/versions.env"
	[[ $2 == - ]] || printf '%s' "$2" >"$work/tags"
}
# Folders cannot be removed here, so "absent" file rows use fixture folders; in work both files always exist,
# an empty file being the "nothing in it" row.
accept() { # expected stdout
	((rc == 0)) || bad "exit $rc, want 0; stderr: $err"
	[[ $out == "$1" ]] || bad "stdout was $(printf '%q' "$out"), want $(printf '%q' "$1")"
}
reject() { # needle for stderr
	((rc == 1)) || bad "exit $rc, want 1 (stdout: $(printf '%q' "$out"))"
	[[ -z $out ]] || bad "stdout must be empty on failure, got $(printf '%q' "$out")"
	[[ $err == "image-inputs: "* ]] || bad "stderr must start with 'image-inputs: ', got $(printf '%q' "$err")"
	[[ -z ${1-} || $err == *"$1"* ]] || bad "stderr must mention $1, got $(printf '%q' "$err")"
	local l
	while IFS= read -r l; do
		[[ -z $l || $l == "image-inputs: "* ]] || bad "stderr line without the prefix: $(printf '%q' "$l")"
		[[ $l != "::"* ]] || bad "a stderr line starts with :: and could become a workflow command"
	done <<<"$err"
}
valid_out=$'arg CLAUDE_CODE_VERSION=2.1.358\narg CLAUDE_CODE_SHA256='$hex$'\narg CODEX_VERSION=0.180.0\narg CODEX_SHA256='$hex$'\narg FEIYI_SHA256='$hex
tag_out=$'tag latest\ntag claude-2.1.358-codex-0.180.0\ntag feiyi-aaaaaaaaaaaa'

# --- the script is sourceable-free: a plain executable, mode 755 --------------------------------------------
t AC-001 "script is executable"
[[ -x $script ]] || bad "$script must have mode 755"

# --- no files, one file ---------------------------------------------------------------------------------------
t AC-004 "no versions.env and no tags: no output, exit 0"
run none
accept ""
[[ -z $err ]] || bad "stderr must be empty, got $(printf '%q' "$err")"
t AC-004 "a folder that does not exist at all: no output, exit 0"
run no-such-folder-here
accept ""
t AC-004 "versions.env without tags: only arg lines"
run notags
accept "$valid_out"
t AC-001 "valid versions.env and valid tags: arg lines then tag lines, file order"
put "$good_env" "$good_tags"
run work
accept "$valid_out"$'\n'"$tag_out"
t AC-004 "tags only, empty versions.env: only tag lines"
put "" "$good_tags"
run work
accept "$tag_out"
t AC-001 "empty versions.env and empty tags: no output"
put "" ""
run work
accept ""

# --- versions.env rows ----------------------------------------------------------------------------------------
env_bad() { # name text needle
	t AC-001 "versions.env: $1"
	put "$2" ""
	run work
	reject "${3-}"
}
env_bad "lower-case key" $'foo=1\n'
env_bad "key starting with a digit" $'1FOO=1\n'
env_bad "key with a dash" $'A-B=1\n'
env_bad "empty key" $'=1\n'
env_bad "empty value" $'FOO=\n'
env_bad "no equals sign" $'FOO\n'
env_bad "second equals sign in the value" $'FOO=a=b\n'
env_bad "value with a space" $'FOO=a b\n'
env_bad "value with a semicolon" $'FOO=a;b\n'
env_bad "value with a dollar sign" $'FOO=a$b\n'
env_bad "value with a backtick" $'FOO=a`b\n'
env_bad "value with a double quote" $'FOO=a"b\n'
env_bad "value with a single quote" $'FOO=a\'b\n'
env_bad "value with a slash" $'FOO=a/b\n'
env_bad "value with a backslash" $'FOO=a\\b\n'
env_bad "value with a pipe" $'FOO=a|b\n'
env_bad "value with an ampersand" $'FOO=a&b\n'
env_bad "value with parentheses" $'FOO=$(id)\n'
env_bad "value with a newline continuation (empty line)" $'FOO=a\n\nBAR=b\n'
env_bad "duplicate key" $'FOO=1\nFOO=2\n'
env_bad "duplicate key far apart" $'FOO=1\nBAR=2\nBAZ=3\nFOO=4\n'
env_bad "no final newline" 'FOO=1'
env_bad "CRLF line ends" $'FOO=1\r\nBAR=2\r\n'
env_bad "one CR in the middle" $'FOO=1\rBAR=2\n'
env_bad "leading space on a line" $' FOO=1\n'
env_bad "trailing space" $'FOO=1 \n'
env_bad "a comment line" $'# hi\nFOO=1\n'
env_bad "export prefix" $'export FOO=1\n'
env_bad "Unicode in the value" $'FOO=caf\xc3\xa9\n'
env_bad "Unicode combining mark" $'FOO=e\xcc\x81\n'
env_bad "right-to-left override in the value" $'FOO=a\xe2\x80\xaeb\n'
env_bad "emoji in the key" $'FO\xf0\x9f\x98\x80=1\n'
t AC-001 "versions.env: a long allowed value passes"
long=$(printf 'a%.0s' {1..5000})
put "FOO=$long"$'\n' ""
run work
accept "arg FOO=$long"
t AC-001 "versions.env: dots, dashes and underscores in a value pass"
put $'FOO=1.2.3-rc_1\nBAR_2=x\n' ""
run work
accept $'arg FOO=1.2.3-rc_1\narg BAR_2=x'

# a NUL byte cannot sit in a bash string; write it with printf to the file directly
t AC-001 "versions.env: a NUL byte"
: >"$work/tags"
printf 'FOO=a\0b\n' >"$work/versions.env"
run work
reject ""
t AC-006 "tags: a NUL byte"
: >"$work/versions.env"
printf 'latest\0\n' >"$work/tags"
run work
reject ""

# the failure message never starts a workflow command, and shows the value quoted with %q
t AC-001 "versions.env: a line that starts with :: is reported with %q"
put $'::error::x=1\n' ""
run work
reject ""
t AC-001 "versions.env: an invalid value is shown through printf %q"
put $'FOO=a b\n' ""
run work
reject "a\\ b"

# --- tags rows ------------------------------------------------------------------------------------------------
tag_bad() { # name text
	t AC-006 "tags: $1"
	put "" "$2"
	run work
	reject
}
tag_bad "sha- prefix" $'sha-abc\n'
tag_bad "SHA- prefix" $'SHA-abc\n'
tag_bad "Sha- prefix" $'Sha-abc\n'
tag_bad "sHa- prefix" $'sHa-abc\n'
tag_bad "sha- alone" $'sha-\n'
tag_bad "smoke" $'smoke\n'
tag_bad "slash" $'a/b\n'
tag_bad "colon" $'a:b\n'
tag_bad "at sign" $'a@b\n'
tag_bad "space" $'a b\n'
tag_bad "tab" $'a\tb\n'
tag_bad "leading dot" $'.a\n'
tag_bad "leading dash" $'-a\n'
tag_bad "dollar" $'a$b\n'
tag_bad "templating" $'claude-${CLAUDE_CODE_VERSION}\n'
tag_bad "braces" $'a{b}\n'
tag_bad "backtick" $'a`b\n'
tag_bad "empty line first" $'\nlatest\n'
tag_bad "empty line in the middle" $'latest\n\nb\n'
tag_bad "empty line last" $'latest\n\n'
tag_bad "duplicate" $'latest\nlatest\n'
tag_bad "duplicate apart" $'a\nb\nc\na\n'
tag_bad "six lines" $'a\nb\nc\nd\ne\nf\n'
tag_bad "129 characters" "$(printf 'a%.0s' {1..129})"$'\n'
tag_bad "no final newline" 'latest'
tag_bad "CRLF" $'latest\r\n'
tag_bad "Unicode" $'caf\xc3\xa9\n'
tag_bad "emoji" $'a\xf0\x9f\x98\x80\n'
tag_bad "right-to-left override" $'a\xe2\x80\xaeb\n'
t AC-006 "tags: five lines pass"
put "" $'a\nb\nc\nd\ne\n'
run work
accept $'tag a\ntag b\ntag c\ntag d\ntag e'
t AC-006 "tags: 128 characters pass"
t128=$(printf 'a%.0s' {1..128})
put "" "$t128"$'\n'
run work
accept "tag $t128"
t AC-006 "tags: a leading underscore and digit pass"
put "" $'_a\n9\nA.b-c_d\n'
run work
accept $'tag _a\ntag 9\ntag A.b-c_d'
t AC-006 "tags: shas that only contain sha not as prefix pass"
put "" $'asha-1\nshaw\n'
run work
accept $'tag asha-1\ntag shaw'
t AC-006 "tags: a bad tag after good ones leaves stdout empty"
put "$good_env" $'latest\nsha-1\n'
run work
reject

# --- both files together ---------------------------------------------------------------------------------------
t AC-006 "a bad tags file fails the image even when versions.env is good"
put "$good_env" $'smoke\n'
run work
reject
t AC-005 "a bad versions.env fails the image even when tags are good"
put $'FOO=a b\n' "$good_tags"
run work
reject

# --- platforms (022 S2) ---------------------------------------------------------------------------------------
t 022-AC-007 "platforms: linux/arm64 prints one platform line after args and tags"
put "$good_env" "$good_tags"
printf 'linux/arm64\n' >"$work/platforms"
run work
accept "$valid_out"$'\n'"$tag_out"$'\n'"platform linux/arm64"
t 022-AC-007 "platforms: alone"
put "" ""
printf 'linux/arm64\n' >"$work/platforms"
run work
accept "platform linux/arm64"
t 022-AC-007 "platforms: absent file prints no platform line"
run notags
accept "$valid_out"
t 022-AC-007 "platforms: empty file prints no platform line"
put "" ""
run work
accept ""

platform_bad() { # name text
	t 022-AC-007 "platforms: $1"
	put "$good_env" "$good_tags"
	printf '%s' "$2" >"$work/platforms"
	run work
	reject platforms
}
platform_bad "amd64 is built anyway and may not be listed" $'linux/amd64\n'
platform_bad "a wrong value" $'linux/arm/v7\n'
platform_bad "a good line then a bad one" $'linux/arm64\nwindows/arm64\n'
platform_bad "two values on one line" $'linux/arm64,linux/amd64\n'
platform_bad "the same line twice" $'linux/arm64\nlinux/arm64\n'
platform_bad "a longer value" $'linux/arm64/v8\n'
platform_bad "upper case" $'Linux/ARM64\n'
platform_bad "CRLF" $'linux/arm64\r\n'
platform_bad "no final newline" 'linux/arm64'
platform_bad "an empty line" $'linux/arm64\n\n'
platform_bad "leading space" $' linux/arm64\n'
platform_bad "trailing space" $'linux/arm64 \n'
platform_bad "shell text" $'linux/arm64;id\n'
platform_bad "a workflow command" $'::error::x\n'
t 022-AC-007 "platforms: a NUL byte"
put "" ""
printf 'linux/arm64\0\n' >"$work/platforms"
run work
reject ""
put "" ""

# --- the other images keep their inputs (022 S2: gh-runner and feiyi build as before) --------------------------
for img in feiyi gh-runner; do
	t 022-AC-007 "$img prints no platform line"
	out=$(PATH= "$BASH" "$script" "$img" 2>"$errf")
	rc=$?
	((rc == 0)) || bad "exit $rc"
	[[ $'\n'$out != *$'\nplatform '* ]] || bad "$img must stay single platform"
done

# --- max-unpacked (023 S1) -----------------------------------------------------------------------------------
for n in 1 28000000 999999999; do
	t 023-AC-002 "max-unpacked: $n prints one maxsize line, last"
	put "$good_env" "$good_tags"
	printf 'linux/arm64\n' >"$work/platforms"
	printf '%s\n' "$n" >"$work/max-unpacked"
	run work
	accept "$valid_out"$'\n'"$tag_out"$'\nplatform linux/arm64\nmaxsize '"$n"
done
size_bad() { # name text
	t 023-AC-002 "max-unpacked: $1"
	put "$good_env" "$good_tags"
	printf '%s' "$2" >"$work/max-unpacked"
	run work
	reject max-unpacked
}
size_bad "ten digits" $'1000000000\n'
size_bad "zero" $'0\n'
size_bad "a leading zero" $'028000000\n'
size_bad "no final newline" 28000000
size_bad "CRLF" $'28000000\r\n'
size_bad "two lines" $'28000000\n28000000\n'
size_bad "an empty second line" $'28000000\n\n'
size_bad "only a newline" $'\n'
size_bad "a sign" $'-1\n'
size_bad "digit separators" $'28_000_000\n'
size_bad "a unit" $'28MB\n'
size_bad "hex" $'0x10\n'
size_bad "an arithmetic expression" $'a[$(id)]\n'
size_bad "a leading space" $' 28000000\n'
size_bad "a workflow command" $'::error::x\n'
t 023-AC-002 "max-unpacked: a NUL byte"
put "" ""
printf '1\0\n' >"$work/max-unpacked"
run work
reject ""
put "" ""

t 023-AC-002 "honeygain prints its platform and its own cap"
out=$(PATH= "$BASH" "$script" honeygain 2>"$errf")
[[ $'\n'$out$'\n' == *$'\nplatform linux/arm64\n'* ]] || bad "no platform line: $(printf '%q' "$out")"
[[ $'\n'$out$'\n' == *$'\nmaxsize '[1-9]* ]] || bad "no maxsize line: $(printf '%q' "$out")"
for img in tailscale feiyi gh-runner; do
	t 023-AC-002 "$img keeps the default cap: no maxsize line"
	out=$(PATH= "$BASH" "$script" "$img" 2>"$errf")
	[[ $'\n'$out != *$'\nmaxsize '* ]] || bad "$img prints a cap"
done

# --- the script uses bash builtins only ---------------------------------------------------------------------
t AC-001 "runs with PATH empty (builtins only)"
put "$good_env" "$good_tags"
run work
accept "$valid_out"$'\n'"$tag_out"

# --- invariants 1 and 6: exhaustive over every single ASCII byte and every sha- spelling -------------------
t AC-001 "invariant 1: a value accepted for any single byte contains none of the shell metacharacters"
n=0
for ((c = 1; c < 128; c++)); do
	printf -v hexc '%02x' "$c"
	printf -v ch "\\x$hexc"
	[[ $ch == $'\n' ]] && continue
	put "FOO=a${ch}b"$'\n' ""
	run work
	if ((rc == 0)); then
		v=${out#arg FOO=}
		case $v in
		*[\$\`\"\'\ \;/$'\n'\\\|\&\(\)\<\>\*\?\!\#\~]*) bad "byte 0x$hexc was accepted in a value: $(printf '%q' "$v")" ;;
		esac
		[[ $v =~ ^[A-Za-z0-9._-]+$ ]] || bad "byte 0x$hexc accepted and the value is outside the grammar"
		((n++))
	fi
done
((n == 65)) || bad "expected exactly 65 accepted bytes (62 alphanumerics plus . - _), got $n"

t AC-006 "invariant 6: no tag that starts with sha- in any case is accepted"
for a in s S; do for b in h H; do for c in a A; do
	put "" "$a$b$c-1"$'\n'
	run work
	((rc == 1)) || bad "$a$b$c-1 was accepted"
done; done; done

t AC-004 "invariant 4: no tags file means exactly the sha tag is left to publish: no tag line is printed"
run notags
[[ $out != *"tag "* ]] || bad "a folder without tags printed a tag line: $(printf '%q' "$out")"

((fail)) || echo "ok image-inputs"
exit "$fail"
