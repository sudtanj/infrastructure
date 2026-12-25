#!/usr/bin/bash
# Enforces constitution Principles I and II on .github/workflows: every job runs in one pinned
# dilu-runner digest, and the only CI secret a workflow reads is BWS_ACCESS_TOKEN.
# ponytail: line-based YAML matching; switch to a real parser if workflows outgrow one job style.
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

fail=0
digests=()
pin='^[[:space:]]+image:[[:space:]]+docker\.io/sudtanj/dilu-runner@(sha256:[0-9a-f]{64})[[:space:]]*$'
secret='secrets\.([A-Za-z0-9_]+)'

for f in .github/workflows/*.yml .github/workflows/*.yaml; do
	jobs=0 pins=0
	while IFS= read -r line || [[ -n $line ]]; do
		[[ $line =~ ^[[:space:]]+runs-on: ]] && ((jobs++))
		[[ $line =~ $pin ]] && { ((pins++)); digests+=("${BASH_REMATCH[1]}"); }
		rest=$line
		while [[ $rest =~ $secret ]]; do
			if [[ ${BASH_REMATCH[1]} != BWS_ACCESS_TOKEN ]]; then
				echo "FAIL $f reads secrets.${BASH_REMATCH[1]}; only BWS_ACCESS_TOKEN may live on CI"
				fail=1
			fi
			rest=${rest#*"${BASH_REMATCH[0]}"}
		done
	done <"$f"
	if ((jobs != pins)); then
		echo "FAIL $f has $jobs jobs but $pins pinned dilu-runner images"
		fail=1
	fi
done

for d in "${digests[@]}"; do
	if [[ $d != "${digests[0]}" ]]; then
		echo "FAIL workflows pin different dilu-runner digests: ${digests[0]} and $d"
		fail=1
		break
	fi
done

((fail)) || echo "ok repo: ${#digests[@]} jobs pinned to dilu-runner, only BWS_ACCESS_TOKEN used"
exit "$fail"
