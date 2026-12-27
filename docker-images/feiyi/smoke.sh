#!/bin/bash
# Smoke test of the built feiyi image, run by the image workflow before anything is published:
#   smoke.sh <image>
# Every container runs with no network, a read-only root and no credential, and starts the named binary
# directly, so the entrypoint and the daemon never run. feiyi itself is only hashed and run with --help.
set -euo pipefail
img=${1:?usage: smoke.sh <image>}
dir=${BASH_SOURCE[0]%/*}
fail() { echo "smoke: $*" >&2; exit 1; }
sm() { docker run --rm --network none --read-only --tmpfs /tmp --tmpfs /home/paseo --entrypoint "$1" "$img" "${@:2}" </dev/null; }

declare -A pin
while IFS== read -r key value; do pin[$key]=$value; done <"$dir/versions.env"
for key in CLAUDE_CODE_VERSION CODEX_VERSION FEIYI_SHA256; do
	[[ -n ${pin[$key]:-} ]] || fail "$key missing from versions.env"
done

sm test -x /usr/local/lib/agents/claude || fail "claude is missing or not executable"
out=$(sm claude --version) || fail "claude --version failed"
[[ $out == "${pin[CLAUDE_CODE_VERSION]}"* ]] || fail "claude reports $out, want ${pin[CLAUDE_CODE_VERSION]}"
out=$(sm codex --version) || fail "codex --version failed"
[[ $out == *"${pin[CODEX_VERSION]}" ]] || fail "codex reports $out, want ${pin[CODEX_VERSION]}"
out=$(sm sha256sum /usr/local/bin/feiyi) || fail "sha256sum of feiyi failed"
[[ $out == "${pin[FEIYI_SHA256]}  "* ]] || fail "feiyi hash is $out, want ${pin[FEIYI_SHA256]}"
out=$(sm /usr/local/bin/feiyi --help) || fail "feiyi --help failed"
[[ -n $out ]] || fail "feiyi --help printed nothing"
for script in feiyi-entrypoint configure-codex-provider; do
	sm test -x "/usr/local/bin/$script" || fail "$script is not executable"
	sm bash -n "/usr/local/bin/$script" || fail "$script does not parse (sh -n)"
done
echo "smoke: ok"
