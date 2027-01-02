#!/usr/bin/bash
# Resolve and fetch of the PacketStream image against the real openssl, jq and sha256sum, which dilu-runner has
# not (specs/024-opi-packetstream; ACs 001, 041, 042). The image job runs it before it resolves. No network: curl
# and docker are programs on PATH that serve local files, and a fresh ed25519 key signs the fixture catalogs.
#
# INTERFACE of upstream.sh and fetch.sh, beyond the plan's contracts
#   - both run as "bash docker-images/packetstream/<name>.sh" and work in ${IMAGES_DIR:-docker-images}/packetstream,
#     where upstream.sh also finds catalog-key (one line: the base64 of the 32 raw bytes of the public key) and hold.
#   - they reach the network only through curl and docker found on PATH: the downloads through curl, "current" and
#     the base through the functions of scripts/ci/upstream-lib.sh.
#   - catalog.signatures.json is {"schema":1,"signatures":[{"key_id":..,"signature":<base64>}]}; one signature that
#     verifies with catalog-key is needed, and key_id picks no key.
# Run: bash docker-images/packetstream/test.sh
set -uo pipefail
cd "${0%/*}/../.." || exit 1
repo=$PWD
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
export SRV=$T/srv
IMG=$T/images
dir=$IMG/packetstream
host=https://client-dl.packetstream.io
fail=0 name=""
bad() {
	echo "FAIL $name: $*"
	fail=1
}

mkdir -p "$T/bin"
cat >"$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SRV/curl.log"
out="" fmt="" max="" follow=0 redirs=50 failflag=0 url="" digest=""
while (($#)); do
	case $1 in
	-o | --output) out=$2; shift ;;
	-w | --write-out) fmt=$2; shift ;;
	--max-filesize) max=$2; shift ;;
	--max-redirs) redirs=$2; shift ;;
	--max-time | --connect-timeout | --proto | --proto-redir | -H | --header | --retry) shift ;;
	--location) follow=1 ;;
	--fail) failflag=1 ;;
	--*) ;;
	-*)
		[[ $1 != *L* ]] || follow=1
		[[ $1 != *f* ]] || failflag=1
		case $1 in
		*o) out=$2; shift ;;
		*w) fmt=$2; shift ;;
		esac
		;;
	*) url=$1 ;;
	esac
	shift
done
body=""
case $url in
https://auth.docker.io/token*) code=200 body=$SRV/token ;;
https://registry-1.docker.io/v2/sudtanj/packetstream/manifests/current)
	code=404
	[[ ! -f $SRV/current.label ]] || code=200
	[[ ! -f $SRV/registry.status ]] || code=$(<"$SRV/registry.status")
	[[ $code != 200 ]] || digest=sha256:$(printf '%064d' 7)
	;;
https://client-dl.packetstream.io/*)
	body=$SRV/dl/${url#https://client-dl.packetstream.io/}
	code=200
	[[ -f $body ]] || code=404
	[[ ! -f $body.status ]] || code=$(<"$body.status")
	;;
*) echo "curl fake: unexpected URL $url" >&2; exit 99 ;;
esac
finish() {
	local s=$fmt
	s=${s//'%{http_code}'/$code}
	s=${s//'%header{docker-content-digest}'/$digest}
	printf '%b' "$s"
	exit "$1"
}
[[ $code != down ]] || { code=000; finish 7; }
if [[ $code == 30? ]] && ((follow)); then
	[[ $redirs != 0 ]] || finish 47
	code=200
fi
((failflag && code >= 400)) && finish 22
if [[ -f $body ]]; then
	size=$(wc -c <"$body")
	[[ -z $max ]] || ((size <= max)) || finish 63
	if [[ -n $out ]]; then cat "$body" >"$out"; else cat "$body"; fi
fi
finish 0
CURL
cat >"$T/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
label=""
[[ ! -f $SRV/current.label ]] || label=$(<"$SRV/current.label")
case "$*" in
"buildx imagetools inspect gcr.io/distroless/static-debian13:nonroot "*.Manifest*) cat "$SRV/base.json" ;;
"buildx imagetools inspect docker.io/sudtanj/packetstream@"*.Image*)
	jq -n --arg l "$label" '(if $l == "" then {} else {"io.github.sudtanj.upstream": $l} end) as $labels
		| {"linux/amd64": {config: {Labels: $labels}}, "linux/arm64": {config: {Labels: $labels}}}'
	;;
"buildx imagetools inspect "*docker.io/sudtanj/packetstream@*)
	v=""
	[[ ! $label =~ ^PS_VERSION=([0-9.]+)\  ]] || v=${BASH_REMATCH[1]}
	jq -n --arg v "$v" '{schemaVersion: 2, manifests: []} + (if $v == "" then {} else {annotations: {"org.opencontainers.image.version": $v}} end)'
	;;
*) echo "docker fake: unexpected call: $*" >&2; exit 99 ;;
esac
DOCKER
chmod 0755 "$T/bin/curl" "$T/bin/docker"
export PATH=$T/bin:$PATH

# keygen NAME: $T/NAME.pem, and REPLY is the public key as catalog-key holds it
keygen() {
	openssl genpkey -algorithm ed25519 -out "$T/$1.pem" 2>/dev/null &&
		openssl pkey -in "$T/$1.pem" -pubout -outform DER -out "$T/$1.der" || { echo "FAIL: openssl cannot make an ed25519 key"; exit 1; }
	REPLY=$(tail -c 32 "$T/$1.der" | base64 -w0)
}
keygen good
goodkey=$REPLY
keygen other
otherkey=$REPLY

# sign [KEY]: signs the served catalog.json as it is now
cat_dir=$SRV/dl/dist/linux-v1
sign() {
	openssl pkeyutl -sign -inkey "$T/${1:-good}.pem" -rawin -in "$cat_dir/catalog.json" -out "$T/sig" &&
		jq -nc --arg s "$(base64 -w0 "$T/sig")" '{schema: 1, signatures: [{key_id: "fixture", signature: $s}]}' >"$cat_dir/catalog.signatures.json"
}
# blob ARCH TEXT: one release binary. Running it would leave $T/ran.
blob() {
	printf '#!/bin/sh\n: >%s\n# %s\n' "$T/ran" "$2" >"$T/blob-$1"
	local sum
	sum=$(sha256sum <"$T/blob-$1")
	printf -v "sum_$1" %s "${sum%% *}"
	printf -v "size_$1" %d "$(wc -c <"$T/blob-$1")"
}
size_amd64="" size_arm64="" sum_amd64="" sum_arm64=""
blob amd64 "client linux amd64"
blob arm64 "client linux arm64 build"
static=$(printf '%064d' 5)

# new_case NAME: a good release (sequence 3, client v2.5.2), no "current", a signed catalog
new_case() {
	name=$1
	rm -rf "$SRV" "$IMG" "$T/ran" "$T/pwn"
	mkdir -p "$cat_dir/blobs/sha256" "$dir"
	printf '%s\n' "$goodkey" >"$dir/catalog-key"
	: >"$SRV/curl.log"
	printf '{"token":"t"}\n' >"$SRV/token"
	jq -nc --arg d "sha256:$static" '{digest: $d, manifests: [{platform: {os: "linux", architecture: "amd64"}}, {platform: {os: "linux", architecture: "arm64"}}]}' >"$SRV/base.json"
	local a
	for a in amd64 arm64; do
		local s=sum_$a
		cat "$T/blob-$a" >"$cat_dir/blobs/sha256/${!s}"
	done
	jq -nc --arg a "$sum_amd64" --argjson as "$size_amd64" --arg b "$sum_arm64" --argjson bs "$size_arm64" '
		def art($s; $n): {path: "dist/linux-v1/blobs/sha256/\($s)", sha256: $s, size: $n};
		{schema: 1, sequence: 3, trust_generation: 1,
		 releases: {current: {client: {version: "v2.5.2", artifacts: {linux_amd64: art($a; $as), linux_arm64: art($b; $bs)}}}}}' >"$cat_dir/catalog.json"
	printf '{"version":"v2.5.2","sha256_sums":[],"Raw":null}\n' >"$SRV/dl/dist/version.json"
	sign
}
# edit FILTER: rewrites the catalog with jq and signs it again
edit() {
	jq -c "$@" "$cat_dir/catalog.json" >"$T/edit" && cat "$T/edit" >"$cat_dir/catalog.json" || bad "fixture: jq failed"
	sign
}
# current SEQ TRUST VERSION: the label of the published "current"
current() {
	printf 'PS_VERSION=%s PS_SEQUENCE=%s PS_TRUST_GENERATION=%s PS_SHA256_AMD64=%s PS_SIZE_AMD64=%s PS_SHA256_ARM64=%s PS_SIZE_ARM64=%s STATIC_SHA256=%s\n' \
		"$3" "$1" "$2" "$sum_amd64" "$size_amd64" "$sum_arm64" "$size_arm64" "$static" >"$SRV/current.label"
}
run() { # script
	(IMAGES_DIR=$IMG timeout 60 bash "$repo/docker-images/packetstream/$1" </dev/null) >"$T/out" 2>&1
	rc=$?
}
# no downloaded text or file was ever executed
inert() {
	[[ ! -e $T/pwn ]] || bad "a value from the catalog or the label was executed"
	[[ ! -e $T/ran ]] || bad "a downloaded binary was executed"
}
resolves() { # [sequence] [version]
	run upstream.sh
	((rc == 0)) || { bad "exit $rc, want 0: $(<"$T/out")"; return; }
	local want got
	want="PS_VERSION=${2:-2.5.2}
PS_SEQUENCE=${1:-3}
PS_TRUST_GENERATION=1
PS_SHA256_AMD64=$sum_amd64
PS_SIZE_AMD64=$size_amd64
PS_SHA256_ARM64=$sum_arm64
PS_SIZE_ARM64=$size_arm64
STATIC_SHA256=$static"
	got=$(cat "$dir/versions.env" 2>/dev/null)
	[[ $got == "$want" ]] || bad "versions.env is: $got"
	[[ $(cat "$dir/tags" 2>/dev/null) == "${2:-2.5.2}"$'\ncurrent' ]] || bad "tags is: $(cat "$dir/tags" 2>/dev/null)"
	inert
}
refuses() { # [exit status, 1]
	printf 'STALE=1\n' >"$dir/versions.env"
	printf 'stale\n' >"$dir/tags"
	run upstream.sh
	((rc == ${1:-1})) || bad "exit $rc, want ${1:-1}: $(<"$T/out")"
	[[ ! -e $dir/versions.env && ! -e $dir/tags ]] || bad "a refusal must leave neither versions.env nor tags"
	inert
}

# --- a good release ------------------------------------------------------------------------------------------
new_case "a signed release with no current is written out"
resolves
while IFS= read -r l; do
	[[ $l == *client-dl.packetstream.io* ]] || continue
	[[ $l == *"--proto =https"* && $l == *"--max-redirs 0"* && $l == *"--max-filesize "* && $l != *--location* ]] ||
		bad "a download without https only, no redirect and a size cap: $l"
done <"$SRV/curl.log"
[[ $(<"$SRV/curl.log") != *blobs/sha256* ]] || bad "the resolver must not download a binary"

# --- the signature -------------------------------------------------------------------------------------------
new_case "no signature file"
rm "$cat_dir/catalog.signatures.json"
refuses
new_case "an empty signature list"
printf '{"schema":1,"signatures":[]}\n' >"$cat_dir/catalog.signatures.json"
refuses
new_case "a signature that is not base64"
printf '{"schema":1,"signatures":[{"key_id":"fixture","signature":"!!!"}]}\n' >"$cat_dir/catalog.signatures.json"
refuses
new_case "signed by another key"
sign other
refuses
new_case "signed by the key that the served trust.json names"
printf '{"catalog_keys":[{"algorithm":"ed25519","key_id":"fixture","public_key":"%s"}]}\n' "$otherkey" >"$cat_dir/trust.json"
sign other
refuses
new_case "one byte appended after signing"
printf ' ' >>"$cat_dir/catalog.json"
refuses
new_case "a value altered after signing"
t=$(<"$cat_dir/catalog.json")
printf '%s\n' "${t/\"sequence\":3/\"sequence\":4}" >"$cat_dir/catalog.json"
refuses
new_case "no catalog-key"
rm "$dir/catalog-key"
refuses
new_case "signed, but not JSON"
printf 'not json\n' >"$cat_dir/catalog.json"
sign
refuses

# --- answers other than 200 ----------------------------------------------------------------------------------
for f in linux-v1/catalog.json linux-v1/catalog.signatures.json version.json; do
	for status in 302 206 404 500 down; do
		new_case "$f answers $status with the right body"
		printf '%s\n' "$status" >"$SRV/dl/dist/$f.status"
		refuses
	done
done

# --- the catalog's content -----------------------------------------------------------------------------------
new_case "schema 2"
edit '.schema = 2'
refuses
new_case "version.json names another client"
printf '{"version":"v2.5.3"}\n' >"$SRV/dl/dist/version.json"
refuses
new_case "version.json without a version"
printf '{}\n' >"$SRV/dl/dist/version.json"
refuses
for a in amd64 arm64; do
	new_case "linux_$a is missing"
	edit "del(.releases.current.client.artifacts.linux_$a)"
	refuses
done
for p in "dist/linux-v1/blobs/sha256/$(printf '%064d' 1)" "https://example.com/dist/linux-v1/blobs/sha256/x" "../../x" ""; do
	new_case "path '$p'"
	edit --arg p "$p" '.releases.current.client.artifacts.linux_arm64.path = $p'
	refuses
done
new_case "no base for arm64"
jq -c 'del(.manifests[1])' "$SRV/base.json" >"$T/edit" && cat "$T/edit" >"$SRV/base.json"
refuses

# --- values off their form, executing nothing ----------------------------------------------------------------
for v in "\$(touch $T/pwn)" "a[\$(touch $T/pwn)]" 03 -1 1.5 1000000000 "3 4" "" $'3\n4'; do
	for key in .sequence .trust_generation .releases.current.client.artifacts.linux_amd64.size .schema; do
		new_case "$key is '$v'"
		edit --arg v "$v" "$key = \$v"
		refuses
	done
done
for v in "v2.5" "2.5.2.1" "v2.05.2" "v2.5.1000" "v2.5.2;id" "v2.5.2 current" "\$(touch $T/pwn)" latest ""; do
	new_case "client version '$v' in both files"
	edit --arg v "$v" '.releases.current.client.version = $v'
	jq -nc --arg v "$v" '{version: $v}' >"$SRV/dl/dist/version.json"
	refuses
done
for v in "${sum_arm64^^}x" "${sum_arm64:1}" "${sum_arm64}0" "\$(touch $T/pwn)"; do
	new_case "sha256 '$v'"
	edit --arg v "$v" '.releases.current.client.artifacts.linux_arm64 |= (.sha256 = $v | .path = "dist/linux-v1/blobs/sha256/\($v)")'
	refuses
done
new_case "sequence 999999999 is inside the form"
edit '.sequence = 999999999'
resolves 999999999

# --- the size bounds: curl takes --max-filesize 0 for no limit ---------------------------------------------
for a in amd64 arm64; do
	for n in 0 67108865; do
		new_case "$a: a size of $n in the catalog"
		edit --argjson n "$n" ".releases.current.client.artifacts.linux_$a.size = \$n"
		refuses
	done
	for n in 1 67108864; do
		new_case "$a: a size of $n is inside the bounds"
		edit --argjson n "$n" ".releases.current.client.artifacts.linux_$a.size = \$n"
		run upstream.sh
		((rc == 0)) || bad "exit $rc, want 0: $(<"$T/out")"
		grep -qx "PS_SIZE_${a^^}=$n" "$dir/versions.env" || bad "versions.env lacks the size $n"
	done
done

# --- against current -----------------------------------------------------------------------------------------
for row in "3 1 2.5.2" "2 1 2.5.0" "0 1 0.0.0" "3 1 2.4.999"; do
	new_case "current '$row' does not hold the release back"
	read -r s g v <<<"$row"
	current "$s" "$g" "$v"
	resolves
done
new_case "2.10.0 is newer than 2.9.0: compared as numbers"
edit '.releases.current.client.version = "v2.10.0"'
printf '{"version":"v2.10.0"}\n' >"$SRV/dl/dist/version.json"
current 3 1 2.9.0
resolves 3 2.10.0
for row in "4 1 2.5.2|a lower sequence" "3 2 2.5.2|another trust_generation" "3 0 2.5.2|another trust_generation" \
	"2 1 2.5.3|an older client with a higher sequence (a withdrawn release)" "2 1 2.10.0|an older client, compared as numbers"; do
	new_case "current '${row%%|*}': ${row#*|}"
	read -r s g v <<<"${row%%|*}"
	current "$s" "$g" "$v"
	refuses
done
new_case "current without a label"
: >"$SRV/current.label"
refuses
for bad_label in "junk" "PS_VERSION=2.5.2" "PS_VERSION=2.5.2 PS_SEQUENCE=\$(touch $T/pwn) PS_TRUST_GENERATION=1" \
	"PS_VERSION=2.5.2 PS_SEQUENCE=a[\$(touch $T/pwn)] PS_TRUST_GENERATION=1" "PS_VERSION=x PS_SEQUENCE=1 PS_TRUST_GENERATION=1"; do
	new_case "current with the label '$bad_label'"
	printf '%s\n' "$bad_label" >"$SRV/current.label"
	refuses
done
for status in 401 500 down; do
	new_case "the registry answers $status for current"
	current 1 1 2.0.0
	printf '%s\n' "$status" >"$SRV/registry.status"
	refuses
done

# --- hold ----------------------------------------------------------------------------------------------------
for h in 3 4; do
	new_case "hold $h lets sequence 3 through"
	printf '%s\n' "$h" >"$dir/hold"
	resolves
done
for h in 2 0; do
	new_case "hold $h stops sequence 3 with exit 3"
	printf '%s\n' "$h" >"$dir/hold"
	refuses 3
done
for h in "" x "2 3" "\$(touch $T/pwn)" "a[\$(touch $T/pwn)]"; do
	new_case "hold '$h' is red, not ignored"
	printf '%s\n' "$h" >"$dir/hold"
	refuses
done
new_case "hold does not turn a bad signature green"
printf '2\n' >"$dir/hold"
sign other
refuses

# --- fetch ---------------------------------------------------------------------------------------------------
# fetch_case NAME: a resolved release, ready for fetch.sh
fetch_case() {
	new_case "$1"
	printf 'PS_VERSION=2.5.2\nPS_SEQUENCE=3\nPS_TRUST_GENERATION=1\nPS_SHA256_AMD64=%s\nPS_SIZE_AMD64=%s\nPS_SHA256_ARM64=%s\nPS_SIZE_ARM64=%s\nSTATIC_SHA256=%s\n' \
		"$sum_amd64" "$size_amd64" "$sum_arm64" "$size_arm64" "$static" >"$dir/versions.env"
}
fetch_fails() {
	printf 'stale\n' >"$dir/client-amd64"
	printf 'stale\n' >"$dir/client-arm64"
	run fetch.sh
	((rc != 0 && rc != 124)) || bad "exit $rc, want a failure: $(<"$T/out")"
	[[ ! -e $dir/client-amd64 && ! -e $dir/client-arm64 ]] || bad "a failure must remove both binaries"
	inert
}
fetch_case "both binaries are downloaded and match"
run fetch.sh
((rc == 0)) || bad "exit $rc: $(<"$T/out")"
for a in amd64 arm64; do
	[[ $(cat "$dir/client-$a" 2>/dev/null) == "$(<"$T/blob-$a")" ]] || bad "client-$a is not the released binary"
done
inert
for a in amd64 arm64; do
	s=sum_$a
	fetch_case "$a: one byte changed, same size"
	f=$cat_dir/blobs/sha256/${!s}
	t=$(<"$T/blob-$a")
	printf '%s\n' "${t/client linux/clienT linux}" >"$f"
	fetch_fails
	fetch_case "$a: one byte longer"
	printf x >>"$cat_dir/blobs/sha256/${!s}"
	fetch_fails
	fetch_case "$a: one byte shorter"
	head -c -1 "$T/blob-$a" >"$cat_dir/blobs/sha256/${!s}"
	fetch_fails
	fetch_case "$a: the size in versions.env is one more than the file"
	n=size_$a
	t=$(<"$dir/versions.env")
	printf '%s\n' "${t/PS_SIZE_${a^^}=${!n}/PS_SIZE_${a^^}=$((${!n} + 1))}" >"$dir/versions.env"
	fetch_fails
	for status in 302 206 404 down; do
		fetch_case "$a: the blob answers $status"
		printf '%s\n' "$status" >"$cat_dir/blobs/sha256/${!s}.status"
		fetch_fails
	done
done
for a in amd64 arm64; do
	for n in 0 67108865; do
		fetch_case "$a: a size of $n in versions.env is refused before the download"
		s=sum_$a m=size_$a
		t=$(<"$dir/versions.env")
		printf '%s\n' "${t/PS_SIZE_${a^^}=${!m}/PS_SIZE_${a^^}=$n}" >"$dir/versions.env"
		fetch_fails
		[[ $(<"$SRV/curl.log") != *"blobs/sha256/${!s}"* ]] || bad "the blob was requested with that size as the cap"
	done
done

((fail)) || echo "ok packetstream test"
exit "$fail"
