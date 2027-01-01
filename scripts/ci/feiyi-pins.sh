#!/usr/bin/bash
# Sourced. The grammar of an image folder's versions.env, tags, platforms and max-unpacked, the stricter feiyi form
# of versions.env and tags, and the version compare. Defines functions only, prints nothing. Bash builtins only
# (dilu-runner has no coreutils).
# Every message goes to stderr as "<prefix>: <what>", with upstream or file text only through printf %q.

# pins_fail PREFIX WHAT [VALUE]: prints one message and returns 1.
pins_fail() {
	local q=""
	[[ $# -ge 3 ]] && printf -v q ' %q' "$3"
	printf '%s: %s%s\n' "$1" "$2" "$q" >&2
	return 1
}

# ver_cmp A B: sets REPLY to -1, 0 or 1. Fields compare as decimal numbers of any length, so 08 is not octal
# and a 20 digit field does not wrap.
ver_cmp() {
	local LC_ALL=C a b i x y
	local -a fa fb
	IFS=. read -r -a fa <<<"$1"
	IFS=. read -r -a fb <<<"$2"
	for i in 0 1 2; do
		x=${fa[i]}
		y=${fb[i]}
		while [[ $x == 0?* ]]; do x=${x#0}; done
		while [[ $y == 0?* ]]; do y=${y#0}; done
		if ((${#x} != ${#y})); then
			((${#x} < ${#y})) && REPLY=-1 || REPLY=1
			return 0
		fi
		if [[ $x != "$y" ]]; then
			[[ $x < $y ]] && REPLY=-1 || REPLY=1
			return 0
		fi
	done
	REPLY=0
}

# check_env_text PREFIX TEXT: the generic versions.env grammar (FR-002). Sets ENV_LINES to the KEY=VALUE lines.
# An empty TEXT is fine; a non-empty one needs LF line ends, a final newline and no empty line.
check_env_text() {
	local LC_ALL=C prefix=$1 text=$2 line key value
	local -A seen=()
	ENV_LINES=()
	[[ -z $text ]] && return 0
	[[ $text != *$'\r'* ]] || { pins_fail "$prefix" "versions.env has a carriage return"; return 1; }
	[[ $text == *$'\n' ]] || { pins_fail "$prefix" "versions.env has no final newline"; return 1; }
	while IFS= read -r line; do
		[[ -n $line ]] || { pins_fail "$prefix" "versions.env has an empty line"; return 1; }
		[[ $line == *=* ]] || { pins_fail "$prefix" "versions.env line has no =" "$line"; return 1; }
		key=${line%%=*}
		value=${line#*=}
		[[ $key =~ ^[A-Z][A-Z0-9_]*$ ]] || { pins_fail "$prefix" "invalid key" "$key"; return 1; }
		[[ $value =~ ^[A-Za-z0-9._-]+$ ]] || { pins_fail "$prefix" "invalid value for $key" "$value"; return 1; }
		[[ -z ${seen[$key]:-} ]] || { pins_fail "$prefix" "duplicate key" "$key"; return 1; }
		seen[$key]=1
		ENV_LINES+=("$line")
	done <<<"${text%$'\n'}"
}

# check_tags_text PREFIX TEXT: the generic tags grammar (FR-004). Sets TAG_LINES. An empty TEXT is fine.
check_tags_text() {
	local LC_ALL=C prefix=$1 text=$2 line seen=$'\n'
	TAG_LINES=()
	[[ -z $text ]] && return 0
	[[ $text != *$'\r'* ]] || { pins_fail "$prefix" "tags has a carriage return"; return 1; }
	[[ $text == *$'\n' ]] || { pins_fail "$prefix" "tags has no final newline"; return 1; }
	while IFS= read -r line; do
		[[ -n $line ]] || { pins_fail "$prefix" "tags has an empty line"; return 1; }
		[[ $line =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || { pins_fail "$prefix" "invalid tag" "$line"; return 1; }
		[[ ${line,,} != sha-* && ${line,,} != smoke ]] || { pins_fail "$prefix" "reserved tag" "$line"; return 1; }
		[[ $seen != *$'\n'"$line"$'\n'* ]] || { pins_fail "$prefix" "duplicate tag" "$line"; return 1; }
		seen+=$line$'\n'
		TAG_LINES+=("$line")
	done <<<"${text%$'\n'}"
	((${#TAG_LINES[@]} <= 5)) || { pins_fail "$prefix" "tags has more than 5 lines"; return 1; }
}

# check_platforms_text PREFIX TEXT: the platforms grammar, one platform built besides linux/amd64. Sets
# PLATFORM_LINES. An empty TEXT is fine.
check_platforms_text() {
	local LC_ALL=C prefix=$1 text=$2
	PLATFORM_LINES=()
	[[ -z $text ]] && return 0
	[[ $text == $'linux/arm64\n' ]] || { pins_fail "$prefix" "platforms must be the one line linux/arm64" "$text"; return 1; }
	PLATFORM_LINES=(linux/arm64)
}

# check_size_text PREFIX TEXT: the max-unpacked grammar, one byte count. Sets SIZE_LINES. An empty TEXT is fine.
check_size_text() {
	local LC_ALL=C prefix=$1 text=$2
	SIZE_LINES=()
	[[ -z $text ]] && return 0
	[[ $text =~ ^[1-9][0-9]{0,8}$'\n'$ ]] || { pins_fail "$prefix" "max-unpacked must be one number of 1 to 9 digits" "$text"; return 1; }
	SIZE_LINES=("${text%$'\n'}")
}

# validate_pins TEXT: TEXT is the feiyi versions.env of FR-002. Sets PIN_CLAUDE_V, PIN_CLAUDE_H, PIN_CODEX_V,
# PIN_CODEX_H and PIN_FEIYI_H.
validate_pins() {
	local LC_ALL=C text=$1 line key value i=0
	local -a keys=(CLAUDE_CODE_VERSION CLAUDE_CODE_SHA256 CODEX_VERSION CODEX_SHA256 FEIYI_SHA256)
	local -a vals=()
	check_env_text feiyi-pins "$text" || return 1
	[[ -n $text ]] || { pins_fail feiyi-pins "versions.env is empty"; return 1; }
	while IFS= read -r line; do
		key=${line%%=*}
		value=${line#*=}
		[[ $key == "${keys[i]:-}" ]] || { pins_fail feiyi-pins "unexpected key, want ${keys[i]:-end of file}" "$key"; return 1; }
		case $key in
		*_VERSION) [[ $value =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { pins_fail feiyi-pins "$key is not x.y.z" "$value"; return 1; } ;;
		*) [[ $value =~ ^[0-9a-f]{64}$ ]] || { pins_fail feiyi-pins "$key is not 64 lowercase hex digits" "$value"; return 1; } ;;
		esac
		vals+=("$value")
		((i++))
	done <<<"${text%$'\n'}"
	((i == 5)) || { pins_fail feiyi-pins "versions.env needs exactly five keys, found $i"; return 1; }
	PIN_CLAUDE_V=${vals[0]} PIN_CLAUDE_H=${vals[1]} PIN_CODEX_V=${vals[2]} PIN_CODEX_H=${vals[3]} PIN_FEIYI_H=${vals[4]}
}

# validate_tags_file TAGS PINS: TAGS is the feiyi tags file: latest, then the readable tag, then the feiyi tag,
# the last two agreeing with the PINS text.
validate_tags_file() {
	local LC_ALL=C
	validate_pins "$2" || return 1
	check_tags_text feiyi-pins "$1" || return 1
	((${#TAG_LINES[@]} == 3)) || { pins_fail feiyi-pins "tags needs exactly three lines, found ${#TAG_LINES[@]}"; return 1; }
	[[ ${TAG_LINES[0]} == latest ]] || { pins_fail feiyi-pins "first tag must be latest" "${TAG_LINES[0]}"; return 1; }
	[[ ${TAG_LINES[1]} == "claude-$PIN_CLAUDE_V-codex-$PIN_CODEX_V" ]] ||
		{ pins_fail feiyi-pins "second tag disagrees with versions.env" "${TAG_LINES[1]}"; return 1; }
	[[ ${TAG_LINES[2]} == "feiyi-${PIN_FEIYI_H:0:12}" ]] ||
		{ pins_fail feiyi-pins "third tag disagrees with versions.env" "${TAG_LINES[2]}"; return 1; }
}

# sig_status_ok STATUS PIN: STATUS is the --status-fd output of gpg --verify. It passes when a GOODSIG line is
# there, no EXPKEYSIG, EXPSIG, REVKEYSIG, ERRSIG or BADSIG line is, and the primary key fingerprint of a VALIDSIG
# line (its last field) is exactly PIN.
sig_status_ok() {
	local LC_ALL=C line good=0 primary=0 tag kind
	local -a f
	while IFS= read -r line; do
		[[ $line == "[GNUPG:] "* ]] || continue
		read -r -a f <<<"$line"
		kind=${f[1]:-}
		case $kind in
		EXPKEYSIG | EXPSIG | REVKEYSIG | ERRSIG | BADSIG) return 1 ;;
		GOODSIG) good=1 ;;
		VALIDSIG) [[ ${#f[@]} -ge 12 && ${f[-1]} == "$2" ]] && primary=1 ;;
		esac
	done <<<"$1"
	((good && primary))
}
