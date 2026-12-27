#!/usr/bin/bash
# Resolves the feiyi pins: the newest Claude Code and Codex release at least 72 hours old, and the current
# feiyi binary, each on its own. Writes the candidate versions.env and tags to $OUT and "changed=true|false"
# to $GITHUB_OUTPUT. A dependency that fails keeps its pin, the others still move, and the script exits 1 after
# writing the files. The feiyi release waits 72 hours too, from the later of its published and asset update times.
# Reads PINS_FILE, TAGS_FILE (the current files) and OUT. Sourced: defines functions only.
dir=${BASH_SOURCE[0]%/*}
# shellcheck source=scripts/ci/feiyi-pins.sh
source "$dir/feiyi-pins.sh"
# shellcheck source=scripts/ci/feiyi-io.sh
source "$dir/feiyi-io.sh"

feiyi_url=https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl
feiyi_asset=feiyi-x86_64-linux-musl

# rerr and rwarn print a workflow annotation; the optional second argument is upstream text, shown through %q.
rerr() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::error::feiyi-resolve: %s%s\n' "$1" "$q"
}
rwarn() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::warning::feiyi-resolve: %s%s\n' "$1" "$q"
}

# The resolve_* functions read main's variables (pin_*, cutoff) and set its new_* ones; return 1 on failure.

resolve_claude() {
	local npm line v i best cand out rc usable=0 tried=0 round
	local -a eligible=() used=()
	npm=$(io_npm_versions) || { rerr "could not read the npm versions of Claude Code"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^([0-9]+\.[0-9]+\.[0-9]+)\ ([0-9]{1,12})$ ]] || continue
		((usable++))
		v=${BASH_REMATCH[1]}
		((${BASH_REMATCH[2]} <= cutoff)) || continue
		ver_cmp "$v" "$pin_claude_v"
		((REPLY >= 0)) && eligible+=("$v")
	done <<<"$npm"
	((usable)) || { rerr "the npm versions of Claude Code held no usable line"; return 1; }
	for ((round = 0; round < 5 && round < ${#eligible[@]}; round++)); do
		best=-1
		for i in "${!eligible[@]}"; do
			[[ -z ${used[i]:-} ]] || continue
			if ((best < 0)); then
				best=$i
			else
				ver_cmp "${eligible[i]}" "${eligible[best]}"
				((REPLY > 0)) && best=$i
			fi
		done
		used[best]=1
		cand=${eligible[best]}
		ver_cmp "$cand" "$pin_claude_v"
		((REPLY == 0)) && break
		((tried++))
		out=$(io_claude_manifest "$cand")
		rc=$?
		((rc == 4)) && continue
		((rc == 0)) || { rerr "the manifest of Claude Code failed for" "$cand"; return 1; }
		[[ $out =~ ^"$cand"\ ([0-9a-f]{64})$ ]] || { rerr "the manifest of Claude Code answered" "$out"; return 1; }
		new_claude_v=$cand
		new_claude_h=${BASH_REMATCH[1]}
		return 0
	done
	((tried)) && rwarn "no manifest found for the newest eligible Claude Code versions, keeping the pin:" "$tried tried"
	return 0
}

resolve_codex() {
	local releases line tag v best="" best_h="" usable=0
	releases=$(io_codex_releases) || { rerr "could not read the Codex releases"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^([^\ ]+)\ ([01])\ ([0-9]{1,12})\ ([^\ ]+)$ ]] || continue
		((usable++))
		tag=${BASH_REMATCH[1]}
		[[ ${BASH_REMATCH[2]} == 0 ]] || continue
		local epoch=${BASH_REMATCH[3]} digest=${BASH_REMATCH[4]}
		if [[ $tag != rust-v* ]]; then
			rwarn "skipped a Codex release whose tag does not start with rust-v:" "$tag"
			continue
		fi
		[[ $tag =~ ^rust-v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || { rerr "a stable Codex tag is not rust-vX.Y.Z:" "$tag"; return 1; }
		v=${BASH_REMATCH[1]}
		((epoch <= cutoff)) || continue
		ver_cmp "$v" "$pin_codex_v"
		((REPLY >= 0)) || continue
		if [[ -n $best ]]; then
			ver_cmp "$v" "$best"
			((REPLY > 0)) || continue
		fi
		best=$v
		best_h=$digest
	done <<<"$releases"
	((usable)) || { rerr "the Codex releases held no usable line"; return 1; }
	[[ -n $best ]] || return 0
	ver_cmp "$best" "$pin_codex_v"
	((REPLY == 0)) && return 0
	[[ $best_h =~ ^[0-9a-f]{64}$ ]] || { rerr "the Codex digest is not 64 lowercase hex digits:" "$best_h"; return 1; }
	new_codex_v=$best
	new_codex_h=$best_h
}

resolve_feiyi() {
	local listed hash released
	listed=$(io_feiyi_sha) || { rerr "could not read the feiyi checksum"; return 1; }
	[[ $listed =~ ^([0-9a-f]{64})\ "$feiyi_asset"$ ]] || { rerr "the feiyi checksum file answered" "$listed"; return 1; }
	listed=${BASH_REMATCH[1]}
	hash=$(io_hash "$feiyi_url") || { rerr "could not hash the feiyi binary"; return 1; }
	[[ $hash == "$listed" ]] || { rerr "the feiyi binary does not match its checksum file:" "$hash"; return 1; }
	if [[ $hash != "$pin_feiyi_h" ]]; then
		released=$(io_feiyi_release) || { rerr "could not read the feiyi release time"; return 1; }
		[[ $released =~ ^[0-9]{1,12}$ ]] || { rerr "the feiyi release time is not an epoch:" "$released"; return 1; }
		((released <= cutoff)) || return 0
	fi
	new_feiyi_h=$hash
}

main() {
	local pins_file=${PINS_FILE:-docker-images/feiyi/versions.env} tags_file=${TAGS_FILE:-docker-images/feiyi/tags}
	local out=${OUT:?OUT is not set} pins_text="" tags_text="" failed=0 now cutoff env tags changed=false
	local pin_claude_v pin_codex_v new_claude_v new_claude_h new_codex_v new_codex_h new_feiyi_h
	local pin_claude_h pin_codex_h pin_feiyi_h
	[[ -r $pins_file && -r $tags_file ]] || { rerr "cannot read the current pins or tags:" "$pins_file $tags_file"; return 1; }
	IFS= read -r -d '' pins_text <"$pins_file"
	IFS= read -r -d '' tags_text <"$tags_file"
	validate_tags_file "$tags_text" "$pins_text" || { rerr "the current versions.env or tags is invalid"; return 1; }
	pin_claude_v=$PIN_CLAUDE_V pin_claude_h=$PIN_CLAUDE_H pin_codex_v=$PIN_CODEX_V pin_codex_h=$PIN_CODEX_H pin_feiyi_h=$PIN_FEIYI_H
	new_claude_v=$pin_claude_v new_claude_h=$pin_claude_h new_codex_v=$pin_codex_v new_codex_h=$pin_codex_h new_feiyi_h=$pin_feiyi_h

	now=$(io_now) || { rerr "could not read the clock"; return 1; }
	cutoff=$((now - 72 * 3600))
	resolve_claude || failed=1
	resolve_codex || failed=1
	resolve_feiyi || failed=1

	printf -v env 'CLAUDE_CODE_VERSION=%s\nCLAUDE_CODE_SHA256=%s\nCODEX_VERSION=%s\nCODEX_SHA256=%s\nFEIYI_SHA256=%s\n' \
		"$new_claude_v" "$new_claude_h" "$new_codex_v" "$new_codex_h" "$new_feiyi_h"
	printf -v tags 'latest\nclaude-%s-codex-%s\nfeiyi-%s\n' "$new_claude_v" "$new_codex_v" "${new_feiyi_h:0:12}"
	validate_tags_file "$tags" "$env" || { rerr "the candidate pins failed validation"; return 1; }
	printf '%s' "$env" >"$out/versions.env" && printf '%s' "$tags" >"$out/tags" || { rerr "cannot write the candidate files to" "$out"; return 1; }

	[[ $env == "$pins_text" && $tags == "$tags_text" ]] || changed=true
	printf 'changed=%s\n' "$changed" >>"${GITHUB_OUTPUT:-/dev/null}"
	if [[ $changed == true ]]; then
		{
			printf '| pin | old | new |\n|---|---|---|\n'
			[[ $new_claude_v == "$pin_claude_v" ]] || printf '| Claude Code | %s | %s |\n' "$pin_claude_v" "$new_claude_v"
			[[ $new_codex_v == "$pin_codex_v" ]] || printf '| Codex | %s | %s |\n' "$pin_codex_v" "$new_codex_v"
			[[ $new_feiyi_h == "$pin_feiyi_h" ]] || printf '| feiyi | %s | %s |\n' "${pin_feiyi_h:0:12}" "${new_feiyi_h:0:12}"
		} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
	fi
	return "$failed"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	main "$@"
	exit
fi
