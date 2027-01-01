#!/usr/bin/bash
# Prints the validated build arguments, extra tags, extra platforms and size cap of one image folder, for the image
# workflow:
#   image-inputs.sh NAME
# Reads $IMAGES_DIR/NAME/versions.env (default IMAGES_DIR=docker-images), NAME/tags, NAME/platforms and
# NAME/max-unpacked. Prints one "arg KEY=VALUE" line per versions.env line, then "tag VALUE" per tags line, then
# "platform VALUE" per platforms line, then "maxsize N" from max-unpacked; a missing file prints nothing. Exit 1 with
# "image-inputs: ..." on stderr and nothing on stdout when a file breaks its grammar. Bash builtins only.
set -uo pipefail
LC_ALL=C
dir=${BASH_SOURCE[0]%/*}
# shellcheck source=scripts/ci/feiyi-pins.sh
source "$dir/feiyi-pins.sh"

name=${1:?usage: image-inputs.sh NAME}
folder=${IMAGES_DIR:-docker-images}/$name

# read_file FILE VAR: the file byte for byte into VAR; a NUL byte is an error (read stops at it and succeeds).
read_file() {
	local content=""
	if IFS= read -r -d '' content <"$1"; then
		pins_fail image-inputs "$1 holds a NUL byte"
		return 1
	fi
	printf -v "$2" '%s' "$content"
}

out=""
failed=0
if [[ -f $folder/versions.env ]]; then
	if read_file "$folder/versions.env" text && check_env_text image-inputs "$text"; then
		for line in "${ENV_LINES[@]}"; do out+="arg $line"$'\n'; done
	else
		failed=1
	fi
fi
if [[ -f $folder/tags ]]; then
	if read_file "$folder/tags" text && check_tags_text image-inputs "$text"; then
		for line in "${TAG_LINES[@]}"; do out+="tag $line"$'\n'; done
	else
		failed=1
	fi
fi
if [[ -f $folder/platforms ]]; then
	if read_file "$folder/platforms" text && check_platforms_text image-inputs "$text"; then
		for line in "${PLATFORM_LINES[@]}"; do out+="platform $line"$'\n'; done
	else
		failed=1
	fi
fi
if [[ -f $folder/max-unpacked ]]; then
	if read_file "$folder/max-unpacked" text && check_size_text image-inputs "$text"; then
		for line in "${SIZE_LINES[@]}"; do out+="maxsize $line"$'\n'; done
	else
		failed=1
	fi
fi
((failed)) && exit 1
[[ -z $out ]] || printf '%s' "$out"
