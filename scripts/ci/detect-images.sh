#!/usr/bin/bash
# Prints the docker-images/ folders to build, one per line (specs/006-docker-images). Input: EVENT,
# BASE (push), INPUT_IMAGE (dispatch). Exit 1 with a "detect-images: " line on stderr on any error.
readonly name_re='^[a-z0-9]+([_-][a-z0-9]+)*$'

has_dockerfile() { [[ -f docker-images/$1/Dockerfile ]]; }

all_images() {
	local d
	for d in docker-images/*/; do
		[[ -d $d ]] || continue
		d=${d#docker-images/}
		printf '%s\n' "${d%/}"
	done
}

bad_name() { printf 'detect-images: invalid image folder name: %q\n' "$1" >&2; }

main() {
	local LC_ALL=C all=0 p n i t zeros
	local -a base=() paths=() cands=() sorted=()
	local -A seen=()
	printf -v zeros '%040d' 0
	case ${EVENT-} in
	pull_request) base=(HEAD^1) ;;
	push)
		if [[ ${BASE-} =~ ^[0-9a-f]{40}$ && $BASE != "$zeros" ]] && git fetch --no-tags --depth=1 origin "$BASE"; then
			base=("$BASE")
		else
			all=1
		fi
		;;
	workflow_dispatch)
		if [[ -z ${INPUT_IMAGE-} ]]; then
			all=1
		elif [[ ! $INPUT_IMAGE =~ $name_re ]]; then
			bad_name "$INPUT_IMAGE"
			return 1
		elif has_dockerfile "$INPUT_IMAGE"; then
			printf '%s\n' "$INPUT_IMAGE"
			return 0
		else
			printf 'detect-images: no Dockerfile for image: %q\n' "$INPUT_IMAGE" >&2
			return 1
		fi
		;;
	*)
		echo "detect-images: EVENT must be pull_request, push or workflow_dispatch" >&2
		return 1
		;;
	esac
	if ((!all)); then
		mapfile -d '' -t paths < <(git diff -z --name-only --no-renames "${base[@]}" HEAD)
		wait $! || {
			echo "detect-images: git diff failed" >&2
			return 1
		}
		for p in "${paths[@]}"; do
			[[ $EVENT == pull_request && $p == @(.github/workflows/docker-images.yml|scripts/ci/detect-images.sh|scripts/ci/image-inputs.sh|scripts/ci/feiyi-pins.sh|scripts/ci/upstream-lib.sh|scripts/ci/feiyi-io.sh) ]] && all=1
			[[ $p == docker-images/*/* ]] || continue
			p=${p#docker-images/}
			cands+=("${p%%/*}")
		done
	fi
	((all)) && mapfile -t cands < <(all_images)
	for n in "${cands[@]}"; do
		[[ -n ${seen[$n]-} ]] && continue
		seen[$n]=1
		has_dockerfile "$n" || continue
		if [[ ! $n =~ $name_re ]]; then
			bad_name "$n"
			return 1
		fi
		sorted+=("$n")
		for ((i = ${#sorted[@]} - 1; i > 0; i--)); do
			[[ ${sorted[i]} < ${sorted[i - 1]} ]] || break
			t=${sorted[i]} sorted[i]=${sorted[i - 1]} sorted[i - 1]=$t
		done
	done
	((${#sorted[@]})) && printf '%s\n' "${sorted[@]}"
	return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	main
fi
