#!/usr/bin/bash
# The Honeygain image folder and the size gate of its smoke test (specs/023-opi-honeygain, step S1; ACs 001 to
# 004). Text and function checks only: no docker. The image itself is built and inspected by the image workflow.
#
# INTERFACE the engineer must provide in docker-images/honeygain/smoke.sh
#   - sourcing it defines size_ok and max_compressed and does nothing else (guard with
#     [[ ${BASH_SOURCE[0]} == "$0" ]]); source returns 0.
#   - size_ok BYTES LIMIT: exit 0 when BYTES <= LIMIT, non-zero otherwise, also when BYTES is not a number.
#   - max_compressed: the compressed gate, at most 18500000. It may be lowered to the measured size plus 5%.
# Run: bash tests/honeygain-image.sh
set -uo pipefail
cd "${0%/*}/.." || exit 1

dir=docker-images/honeygain
fail=0
bad() { # AC what
	echo "FAIL 023-$1: $2"
	fail=1
}

for f in Dockerfile versions.env tags platforms max-unpacked smoke.sh README.md; do
	[[ -f $dir/$f ]] || bad AC-005 "$dir/$f does not exist"
done
((fail)) && exit 1

read_file() { IFS= read -r -d '' REPLY <"$1"; }

# --- the pins ------------------------------------------------------------------------------------------------
declare -A pin=()
keys=""
while IFS== read -r k v; do
	keys+="$k "
	pin[$k]=$v
done <"$dir/versions.env"
[[ $keys == "HONEYGAIN_VERSION HONEYGAIN_SHA256 CC_SHA256 STATIC_SHA256 " ]] || bad AC-005 "versions.env keys are: $keys"
[[ ${pin[HONEYGAIN_VERSION]-} =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || bad AC-005 "HONEYGAIN_VERSION is not x.y.z"
for k in HONEYGAIN_SHA256 CC_SHA256 STATIC_SHA256; do
	[[ ${pin[$k]-} =~ ^[0-9a-f]{64}$ ]] || bad AC-005 "$k is not 64 lowercase hex digits"
done
read_file "$dir/tags"
[[ $REPLY == "${pin[HONEYGAIN_VERSION]-}"$'\n' ]] || bad AC-005 "tags must be the one line HONEYGAIN_VERSION, never latest"
read_file "$dir/platforms"
[[ $REPLY == $'linux/arm64\n' ]] || bad AC-005 "platforms must be linux/arm64"
read_file "$dir/max-unpacked"
[[ $REPLY =~ ^[1-9][0-9]{0,8}$'\n'$ ]] && ((${REPLY%$'\n'} <= 28000000)) || bad AC-001 "max-unpacked must be a number up to 28000000"

# --- the Dockerfile ------------------------------------------------------------------------------------------
declare -a lines=()
cur=""
while IFS= read -r l || [[ -n $l ]]; do
	[[ $l =~ ^[[:space:]]*# ]] && continue
	if [[ $l == *'\' ]]; then
		cur+="${l%\\} "
		continue
	fi
	cur+=$l
	[[ -z ${cur//[[:space:]]/} ]] || lines+=("$cur")
	cur=""
done <"$dir/Dockerfile"
text=$(printf '%s\n' "${lines[@]}")
has() { # AC regex what: some instruction matches
	local l
	for l in "${lines[@]}"; do [[ $l =~ $2 ]] && return 0; done
	bad "$1" "Dockerfile: $3"
}

[[ $text =~ [0-9a-f]{64} ]] && bad AC-005 "Dockerfile holds a literal digest; pins live in versions.env"
[[ -n ${pin[HONEYGAIN_VERSION]-} && $text == *"${pin[HONEYGAIN_VERSION]}"* ]] && bad AC-005 "Dockerfile holds the literal version"
before_from=${text%%FROM *}
for k in HONEYGAIN_VERSION HONEYGAIN_SHA256 CC_SHA256 STATIC_SHA256; do
	[[ $before_from =~ ARG[[:space:]]+$k([[:space:]]|$) ]] || bad AC-005 "Dockerfile: ARG $k before the first FROM, without a default"
done
final=()
for l in "${lines[@]}"; do
	if [[ $l =~ ^FROM[[:space:]] ]]; then
		final=()
		[[ $l =~ @sha256:\$\{?[A-Z0-9_]+_SHA256\}? || $l =~ ^FROM[[:space:]]+(upstream|libs|base|rt-\$\{TARGETARCH\}|rt-amd64|rt-arm64)([[:space:]]|$) ]] ||
			bad AC-005 "Dockerfile: base not pinned by digest: $l"
	fi
	final+=("$l")
done
for s in upstream libs base rt-amd64 rt-arm64; do
	has AC-003 "^FROM[[:space:]].*[[:space:]]AS[[:space:]]+$s[[:space:]]*\$" "stage $s"
done
[[ ${final[0]-} =~ ^FROM[[:space:]]+rt-\$\{TARGETARCH\}[[:space:]]*$ ]] || bad AC-003 'Dockerfile: the last stage is FROM rt-${TARGETARCH}'
last=$(printf '%s\n' "${final[@]}")
[[ $last =~ $'\n'USER[[:space:]]+65532(:65532)?($'\n'|$) ]] || bad AC-002 "Dockerfile: the last stage runs as USER 65532"
has AC-002 '^WORKDIR[[:space:]]+/home/nonroot/?$' "WORKDIR /home/nonroot"
has AC-002 '^ENV[[:space:]](.*[[:space:]])?HOME=/home/nonroot([[:space:]]|$)' "ENV HOME=/home/nonroot"
has AC-003 '^ENV[[:space:]](.*[[:space:]])?LD_LIBRARY_PATH=/usr/lib([[:space:]]|$)' "ENV LD_LIBRARY_PATH=/usr/lib"
has AC-002 '^ENTRYPOINT[[:space:]]+\["/usr/local/bin/honeygain"\][[:space:]]*$' 'ENTRYPOINT ["/usr/local/bin/honeygain"]'
has AC-005 '^LABEL[[:space:]].*org\.opencontainers\.image\.version="?\$\{?HONEYGAIN_VERSION\}?' "the version label"
has AC-003 '[[:space:]]/usr/lib64/ld-linux-x86-64\.so\.2[[:space:]]*$' "the amd64 loader at its real path"
has AC-003 '[[:space:]]/usr/lib/ld-linux-aarch64\.so\.1[[:space:]]*$' "the arm64 loader at its real path"
for l in "${lines[@]}"; do
	[[ $l =~ ^COPY[[:space:]].*[[:space:]]/lib(64)?/[^[:space:]]*[[:space:]]*$ ]] && bad AC-003 "Dockerfile: copies through the /lib links: $l"
done
[[ $last =~ $'\n'RUN[[:space:]]+--network=none[[:space:]]+\[\"/usr/local/bin/honeygain\",[[:space:]]*\"(-tou-get|-h)\"\] ]] ||
	bad AC-004 "Dockerfile: the last stage needs RUN --network=none with the client and one information flag"
for w in '-pass' '-email' 'HONEYGAIN_EMAIL' 'HONEYGAIN_PASSWORD'; do
	[[ $text == *"$w"* ]] && bad AC-004 "Dockerfile: no credential, found $w"
done

# --- the smoke test ------------------------------------------------------------------------------------------
smoke=$(<"$dir/smoke.sh")
for w in '--network none' '--cap-drop ALL' '--read-only' 'docker save' 'gzip' 'docker export' '-arm64' 'HONEYGAIN_VERSION' \
	'org.opencontainers.image.version' 'max-unpacked'; do
	[[ $smoke == *"$w"* ]] || bad AC-002 "smoke.sh lacks: $w"
done
[[ $smoke == *-tou-get* || $smoke == *' -h'* ]] || bad AC-004 "smoke.sh starts the client with an information flag"
for w in HONEYGAIN_EMAIL HONEYGAIN_PASSWORD ' -pass ' ' -email '; do
	[[ $smoke == *"$w"* ]] && bad AC-004 "smoke.sh: no credential, found $w"
done

# sourcing an unguarded script would run docker, so the guard is read before it is sourced
if [[ $smoke != *'BASH_SOURCE[0]} == "$0"'* ]]; then
	bad AC-001 "smoke.sh has no source guard, so its size gate cannot be tested"
else
	# shellcheck source=/dev/null
	source "$dir/smoke.sh"
	set +eu
	if ! declare -F size_ok >/dev/null; then
		bad AC-001 "smoke.sh does not define size_ok"
	else
		size_ok 18500000 18500000 || bad AC-001 "18500000 of 18500000 bytes must pass"
		size_ok 18500001 18500000 && bad AC-001 "18500001 of 18500000 bytes must fail"
		size_ok 0 18500000 || bad AC-001 "0 bytes passes the comparison"
		size_ok "" 18500000 2>/dev/null && bad AC-001 "an empty size (a failed docker save) must fail"
		size_ok x 18500000 2>/dev/null && bad AC-001 "a size that is no number must fail"
		[[ ${max_compressed-} =~ ^[1-9][0-9]*$ ]] && ((max_compressed <= 18500000)) ||
			bad AC-001 "max_compressed must be set and at most 18500000, got '${max_compressed-}'"
	fi
fi

# security L4: the closed client's own output, stderr too, never reaches the public log. The real main runs with
# every tool faked; only docker run says something.
if declare -F main >/dev/null; then
	# smoke_run STATUS: REPLY is what main prints when the client exits STATUS, RRC main's status
	smoke_run() {
		REPLY=$(
			run_status=$1
			docker() {
				case "$1 ${2-}" in
				"image inspect")
					if [[ $* == *Config.User* ]]; then echo 65532:65532; else echo "${pin[HONEYGAIN_VERSION]}"; fi
					;;
				create\ *) echo cid ;;
				run\ *)
					echo out-sentinel
					echo err-sentinel >&2
					return "$run_status"
					;;
				esac
			}
			mktemp() { echo "${TMPDIR:-/tmp}"; }
			timeout() { shift; "$@"; }
			wc() { echo 1; }
			gzip() { :; }
			tar() { echo 'drwxr-xr-x 0/0 0 1970-01-01 00:00 usr/'; }
			grep() { return 1; }
			rm() { :; }
			# the export goes into the scratch folder, which need not exist
			set -uo pipefail
			main sentinel-image 2>&1
		)
		RRC=$?
	}
	smoke_run 0
	[[ $REPLY != *out-sentinel* ]] || bad AC-004 "the client's stdout reaches the log"
	[[ $REPLY != *err-sentinel* ]] || bad AC-004 "the client's stderr reaches the log (security L4)"
	smoke_run 1
	[[ $RRC != 0 && $REPLY == *"did not start"* ]] || bad AC-004 "a client that fails must fail the smoke test (exit $RRC): $REPLY"
	[[ $REPLY != *err-sentinel* ]] || bad AC-004 "the stderr of a failing client reaches the log (security L4)"
fi

((fail)) || echo "ok honeygain-image"
exit "$fail"
