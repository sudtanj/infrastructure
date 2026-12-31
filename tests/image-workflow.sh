#!/usr/bin/bash
# Runs the run: blocks of .github/workflows/docker-images.yml (specs/022-opi-tailscale, step S2; ACs 001, 004,
# 007) as GitHub runs them (bash -e, publish stops at a failed step except if: always()), against the real
# docker-images/ folders and the real scripts/ci/image-inputs.sh. docker and git are functions that behave like
# the real programs; detect-images.sh and smoke.sh are answered by the test. The Docker Hub login step is not run.
#
# INTERFACE the engineer must provide in the two jobs
#   - run blocks use bash builtins and docker, git, df, mkdir, rm, wc -c, timeout, sleep (all faked here), and may
#     use jq. Without jq (dilu-runner) the publish rows are skipped if publish calls it, so prefer builtins.
#   - mkdir does nothing here: write into $RUNNER_TEMP or $RUNNER_TEMP/images only.
#   - build: tags <name>:smoke and <name>:smoke-arm64; the arm64 size is "docker create", then
#     "docker export <id> | wc -c"; the artifact holds <name>.tar, <name>.arm64.tar, ids.txt and arm64.txt.
#   - publish: the digest record is a file named in "path:" of the upload step whose artifact is tailscale-digest.
# Run: bash tests/image-workflow.sh
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

wf=.github/workflows/docker-images.yml
W=$PWD/tests/fixtures/image-workflow/work
fail=0
case_name=""
bad() {
	echo "FAIL $case_name: $*"
	fail=1
}

sha=$(printf '1%.0s' {1..40})
short=${sha::12}
hex() { local i s=""; for ((i = 0; i < 64; i++)); do s+=$1; done; REPLY=sha256:$s; }
hex a; id_amd=$REPLY
hex b; id_arm=$REPLY
hex c; id_other=$REPLY
hex 1; d_amd=$REPLY
hex 2; d_arm=$REPLY
hex 3; d_one=$REPLY
hex 4; d_list=$REPLY
repo=docker.io/sudtanj/tailscale
ver=""
if [[ -f docker-images/tailscale/versions.env ]]; then
	while IFS== read -r k v; do [[ $k == TAILSCALE_VERSION ]] && ver=$v; done <docker-images/tailscale/versions.env
else
	case_name="022-AC-007"
	bad "docker-images/tailscale does not exist yet"
fi

# --- the fakes -----------------------------------------------------------------------------------------------
log() { printf '%s\n' "$*" >>"$W/calls"; }
digest_of() { # ref: REPLY is the digest the fake registry holds, or fails
	local r d
	[[ $1 == *@sha256:* ]] && { REPLY=${1##*@}; return 0; }
	REPLY=""
	while read -r r d; do [[ $r == "$1" ]] && REPLY=$d; done <"$W/registry"
	[[ -n $REPLY ]]
}
raw_manifest() {
	if [[ $SIM_RAW == variant ]]; then
		printf '{"manifests":[{"digest":"%s","platform":{"architecture":"amd64","os":"linux"}},{"digest":"%s","platform":{"architecture":"arm64","os":"linux","variant":"v8"}}]}\n' "$d_amd" "$d_arm"
		return
	fi
	local -a archs=(amd64 arm64)
	local a d sep=""
	case $SIM_RAW in
	three) archs=(amd64 arm64 arm) ;;
	one) archs=(amd64) ;;
	twice) archs=(amd64 amd64) ;;
	foreign) archs=(amd64 riscv64) ;;
	esac
	printf '{\n  "schemaVersion": 2,\n  "mediaType": "application/vnd.oci.image.index.v1+json",\n  "manifests": ['
	for a in "${archs[@]}"; do
		d=$d_amd
		[[ $a == amd64 ]] || d=$d_arm
		printf '%s\n    {\n      "mediaType": "application/vnd.oci.image.manifest.v1+json",\n      "digest": "%s",\n      "size": 1234,\n      "platform": {\n        "architecture": "%s",\n        "os": "linux"\n      }\n    }' "$sep" "$d" "$a"
		sep=,
	done
	printf '\n  ]\n}\n'
}
docker() {
	log "docker $*"
	local a t="" platform="" ref="" raw=0 format="" file="" d out
	local -a tags=() srcs=()
	case "$1 ${2-}" in
	"buildx build")
		shift 2
		while (($#)); do
			case $1 in
			-t | --tag) t=$2; shift ;;
			esac
			shift
		done
		[[ $t != "$SIM_BUILD_FAIL" ]] || return 1
		;;
	"buildx imagetools")
		local verb=$3
		shift 3
		while (($#)); do
			case $1 in
			--raw) raw=1 ;;
			--format) format=$2; shift ;;
			-t | --tag) tags+=("$2"); shift ;;
			-*) ;;
			*) srcs+=("$1") ;;
			esac
			shift
		done
		if [[ $verb == create ]]; then
			d=$d_list
			# one source that is already a manifest is a retag, and keeps its digest
			((${#srcs[@]} == 1)) && { digest_of "${srcs[0]}" || return 1; d=$REPLY; }
			for a in "${srcs[@]}"; do digest_of "$a" || return 1; done
			for a in "${tags[@]}"; do [[ $a != "$SIM_CREATE_FAIL" ]] || return 1; done
			for a in "${tags[@]}"; do printf '%s %s\n' "$a" "$d" >>"$W/registry"; done
			return 0
		fi
		ref=${srcs[0]-}
		# a private repository: nothing can be read once logged out
		calls '^docker logout '  # not count: the workflow has its own function of that name
		((SIM_PRIVATE && ${#CALLS[@]})) && { echo "ERROR: $ref: unauthorized" >&2; return 1; }
		digest_of "$ref" || { echo "ERROR: $ref: not found" >&2; return 1; }
		if ((raw)); then raw_manifest; elif [[ -n $format ]]; then printf '%s\n' "$REPLY"; else echo "Name: $ref"; fi
		;;
	"image inspect")
		shift 2
		while (($#)); do
			case $1 in
			--format | -f) format=$2; shift ;;
			*) ref=$1 ;;
			esac
			shift
		done
		local id=$id_other arch=amd64
		case $ref in
		tailscale:smoke-arm64 | "$id_arm") id=$id_arm arch=arm64 ;;
		tailscale:smoke | "$id_amd") id=$id_amd ;;
		esac
		[[ $SIM_PHASE == publish && $ref == "$SIM_WRONG_ID" ]] && id=$id_other
		out=${format:-ok}
		out=${out//'{{.Id}}'/$id}
		out=${out//'{{.Size}}'/1000}
		out=${out//'{{.Architecture}}'/$arch}
		out=${out//'{{.Os}}'/linux}
		printf '%s\n' "$out"
		;;
	save\ *)
		shift
		while (($#)); do
			case $1 in
			-o) file=$2; shift ;;
			*) ref=$1 ;;
			esac
			shift
		done
		printf '%s\n' "$ref" >"$file"
		;;
	load\ *) [[ $2 == -i && -s ${3-} ]] ;;
	create\ *)
		for a in "$@"; do [[ $a == *:smoke* ]] && ref=$a; done
		[[ -n $ref ]] || return 1
		echo "cid-$ref"
		;;
	export\ *)
		if [[ ${!#} == *-arm64 ]]; then echo "$SIM_ARM_BYTES"; else echo 1000; fi
		;;
	tag\ * | rm\ * | logout\ * | login\ *) ;;
	push\ *)
		ref=${!#}
		# shellcheck disable=SC2053
		[[ -z $SIM_PUSH_FAIL || $ref != $SIM_PUSH_FAIL ]] || { echo "denied"; return 1; }
		case $ref in
		*-amd64) d=$d_amd ;;
		*-arm64) d=$d_arm ;;
		*) d=$d_one ;;
		esac
		printf '%s %s\n' "$ref" "$d" >>"$W/registry"
		printf '%s: digest: %s size: 1234\n' "${ref##*:}" "$d"
		;;
	*)
		echo "sim: docker $* is not faked" >&2
		return 99
		;;
	esac
}
git() {
	log "git $*"
	[[ $1 == ls-remote ]] || return 99
	printf '%s\trefs/heads/main\n' "${SIM_HEAD:-$GITHUB_SHA}"
}
bash() {
	case $1 in
	scripts/ci/detect-images.sh) printf '%s\n' $SIM_IMAGES ;;
	docker-images/*/smoke.sh)
		log "smoke $*"
		[[ $2 != "$SIM_SMOKE_FAIL" ]]
		;;
	*) command "$BASH" "$@" ;;
	esac
}
timeout() {
	while [[ ${1-} == -* || ${1-} == [0-9]* ]]; do shift; done
	"$@"
}
wc() {
	local first="" l
	IFS= read -r first
	while IFS= read -r l; do :; done
	printf '%s\n' "$first"
}
df() { :; }
mkdir() { :; }
rm() { :; }
sleep() { :; }

# --- reading the workflow ------------------------------------------------------------------------------------
# steps_of JOB: S_RUN, S_IF and S_ENV hold one entry per step of the job that has a run:; JOB_ENV its env.
declare -a S_RUN=() S_IF=() S_ENV=()
JOB_ENV=""
record_path=""
steps_of() {
	local job=$1 line in_job=0 in_run=0 run="" cond="" env="" env_ind=0 ind t want_record=0
	S_RUN=() S_IF=() S_ENV=() JOB_ENV=""
	flush() {
		[[ -n $run ]] && { S_RUN+=("$run"); S_IF+=("$cond"); S_ENV+=("$env"); }
		run="" cond="" env="" in_run=0 env_ind=0 want_record=0
	}
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		if [[ $line =~ ^\ \ ([A-Za-z0-9_-]+):[[:space:]]*$ ]]; then
			flush
			in_job=0
			[[ ${BASH_REMATCH[1]} == "$job" ]] && in_job=1
			continue
		fi
		((in_job)) || continue
		t=${line#"${line%%[! ]*}"}
		ind=$((${#line} - ${#t}))
		if ((in_run)); then
			if [[ -z $t ]] || ((ind >= 10)); then
				run+=${line:10}$'\n'
				continue
			fi
			in_run=0
		fi
		if ((ind == 6)) && [[ $t == '- '* ]]; then
			flush
			t=${t#- }
		fi
		if ((env_ind)); then
			if ((ind > env_ind)) && [[ $t =~ ^([A-Z_][A-Z0-9_]*):[[:space:]]+(.*)$ ]]; then
				local k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
				v=${v#\"}
				v=${v%\"}
				if [[ $v != *'${{'* ]]; then
					if ((env_ind == 4)); then JOB_ENV+="$k=$v"$'\n'; else env+="$k=$v"$'\n'; fi
				fi
				continue
			fi
			env_ind=0
		fi
		case $t in
		env:) env_ind=$ind ;;
		'if: '*) cond=${t#if: } ;;
		'run: |'*) in_run=1 ;;
		'run: '*) run=${t#run: } ;;
		'name: tailscale-digest') want_record=1 ;;
		'path: '*)
			((want_record)) && record_path=${t#*'runner.temp }}/'}
			;;
		esac
	done <"$wf"
	flush
}

run_block() { # code env
	(
		while IFS= read -r kv; do [[ -n $kv ]] && export "$kv"; done <<<"$JOB_ENV"$'\n'"$2"
		set -e
		set +u
		eval "$1"
	) </dev/null >>"$W/log" 2>&1
}

out_value() { # key: REPLY is the last value written to GITHUB_OUTPUT
	local k v
	REPLY=""
	while IFS== read -r k v; do [[ $k == "$1" ]] && REPLY=$v; done <"$W/output"
}

reset() {
	local f
	for f in "$W"/* "$W"/images/*; do [[ -f $f ]] && : >"$f"; done
	: >"$W/calls"
	: >"$W/log"
	: >"$W/output"
	: >"$W/summary"
	: >"$W/registry"
	: >"$W/docker-env"
	SIM_IMAGES=tailscale SIM_ARM_BYTES=20000000 SIM_BUILD_FAIL="" SIM_SMOKE_FAIL="" SIM_WRONG_ID="" SIM_PUSH_FAIL=""
	SIM_RAW=two SIM_HEAD="" SIM_PHASE=build SIM_CREATE_FAIL="" SIM_PRIVATE=0
}
export RUNNER_TEMP=$W GITHUB_SHA=$sha GITHUB_REPOSITORY=sudtanj/infrastructure GITHUB_OUTPUT=$W/output \
	GITHUB_STEP_SUMMARY=$W/summary GITHUB_ENV=$W/docker-env DOCKER_CONFIG=$W/docker-cfg EVENT=push BASE="" INPUT_IMAGE=""

build() {
	local i
	SIM_PHASE=build
	steps_of build
	for i in "${!S_RUN[@]}"; do
		case ${S_IF[i]} in
		*outputs.failed*) continue ;;
		*outputs.passed*) out_value passed; [[ $REPLY != 0 ]] || continue ;;
		esac
		run_block "${S_RUN[i]}" "${S_ENV[i]}" || bad "a build step failed: $(<"$W/log")"
	done
}
pub_rc=0
publish() {
	local i
	SIM_PHASE=publish
	pub_rc=0
	steps_of publish
	for i in "${!S_RUN[@]}"; do
		[[ ${S_RUN[i]} != *dockerhub-login.sh* ]] || continue
		((pub_rc == 0)) || [[ ${S_IF[i]} == *'always()'* ]] || continue
		run_block "${S_RUN[i]}" "${S_ENV[i]}" || pub_rc=1
	done
}

# --- what was called -----------------------------------------------------------------------------------------
calls() { # regex: CALLS holds the logged lines that match
	local l
	CALLS=()
	while IFS= read -r l; do [[ $l =~ $1 ]] && CALLS+=("$l"); done <"$W/calls"
}
count() { calls "$1"; REPLY=${#CALLS[@]}; }
want_count() { # n regex what
	count "$2"
	((REPLY == $1)) || bad "$3: expected $1 call(s), got $REPLY: ${CALLS[*]-}"
}
record() {
	REPLY=""
	[[ -n $record_path && -f $W/$record_path ]] && REPLY=$(<"$W/$record_path")
}
built() { # failed passed
	out_value failed
	[[ $REPLY == "$1" ]] || bad "failed=$REPLY, want $1: $(<"$W/log")"
	out_value passed
	[[ $REPLY == "$2" ]] || bad "passed=$REPLY, want $2: $(<"$W/log")"
}
nothing_published() { # why
	want_count 0 "imagetools create .*$repo:$ver " "$1: the version tag"
	want_count 0 "^docker push .*$repo:$ver\$" "$1: a pushed version tag"
	record
	[[ -z $REPLY ]] || bad "$1: a digest record was written: $REPLY"
	((pub_rc != 0)) || bad "$1: publish must end red"
}

# --- build ---------------------------------------------------------------------------------------------------
reset
case_name="022-AC-004 both platforms built, only amd64 smoke tested"
build
built 0 1
want_count 2 '^docker buildx build ' "builds"
want_count 1 '^docker buildx build .*-t tailscale:smoke ' "the amd64 build"
[[ ${CALLS[0]-} != *arm64* ]] || bad "the amd64 build names arm64: ${CALLS[0]}"
want_count 1 '^docker buildx build .*-t tailscale:smoke-arm64 ' "the arm64 build"
[[ ${CALLS[0]-} =~ --platform[\ =]linux/arm64 ]] || bad "the arm64 build needs --platform linux/arm64: ${CALLS[0]-}"
for a in --load --provenance=false "--build-arg TAILSCALE_VERSION=$ver" "--build-arg GIT_REVISION=$sha" \
	'--build-arg GO_VERSION=' '--build-arg GOLANG_SHA256=' '--build-arg DISTROLESS_SHA256='; do
	calls '^docker buildx build '
	for l in "${CALLS[@]}"; do [[ $l == *"$a"* ]] || bad "a build lacks $a: $l"; done
done
want_count 0 '^docker buildx build .*--push' "a build that pushes"
want_count 1 '^smoke ' "smoke runs"
[[ ${CALLS[0]-} == 'smoke docker-images/tailscale/smoke.sh tailscale:smoke' ]] || bad "smoke.sh runs on the amd64 tag: ${CALLS[0]-}"
for f in ids.txt:tailscale=$id_amd arm64.txt:tailscale=$id_arm tailscale.tar:tailscale:smoke tailscale.arm64.tar:tailscale:smoke-arm64; do
	got=""
	[[ -f $W/images/${f%%:*} ]] && got=$(<"$W/images/${f%%:*}")
	[[ $got == "${f#*:}" ]] || bad "artifact ${f%%:*} holds '$got', want '${f#*:}'"
done

case_name="022-AC-001 arm64 image of exactly 22,000,000 bytes passes"
reset
SIM_ARM_BYTES=22000000
build
built 0 1
case_name="022-AC-001 arm64 image one byte over fails"
reset
SIM_ARM_BYTES=22000001
build
built 1 0
case_name="022-AC-007 arm64 build fails"
reset
SIM_BUILD_FAIL=tailscale:smoke-arm64
build
built 1 0
case_name="022-AC-007 amd64 build fails: the next image is still built"
reset
SIM_IMAGES="tailscale gh-runner" SIM_BUILD_FAIL=tailscale:smoke
build
built 1 1
want_count 1 '^docker buildx build .*-t gh-runner:smoke ' "gh-runner build"
case_name="022-AC-020 smoke fails: nothing passes"
reset
SIM_SMOKE_FAIL=tailscale:smoke
build
built 1 0

# --- publish -------------------------------------------------------------------------------------------------
pub_text=""
steps_of publish
for s in "${S_RUN[@]}"; do pub_text+=$s; done
if [[ $pub_text == *jq* ]] && ! command -v jq >/dev/null; then
	echo "skip image-workflow publish rows: publish calls jq and there is none here"
else
	reset
	case_name="022-AC-007 publish joins two platforms under the manifest tags"
	build
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 2 '^docker push ' "pushes"
	want_count 1 "^docker push .*$repo:sha-$short-amd64\$" "the amd64 push"
	want_count 1 "^docker push .*$repo:sha-$short-arm64\$" "the arm64 push"
	want_count 1 "^docker tag $id_arm $repo:sha-$short-arm64\$" "the arm64 image is pushed by the verified ID"
	want_count 1 "imagetools create .*-t $repo:sha-$short " "the sha manifest"
	l=${CALLS[0]-}
	[[ $l == *"$repo@$d_amd"* && $l == *"$repo@$d_arm"* ]] || bad "the manifest must be joined from both digests: $l"
	want_count 1 "imagetools create .*-t $repo:$ver " "the version tag"
	[[ ${CALLS[0]-} == *"$repo@$d_list"* ]] || bad "the version tag must be created from the manifest digest: ${CALLS[0]-}"
	count 'imagetools inspect .*--raw'
	((REPLY >= 1)) || bad "the manifest children were not read with --raw"
	record
	[[ $REPLY == "$ver $d_list $sha" ]] || bad "record is '$REPLY', want '$ver $d_list $sha' (path: ${record_path:-none})"
	[[ $(<"$W/summary") == *"$d_list"* ]] || bad "the step summary lacks the manifest digest"

	for row in "arm64 image ID differs:tailscale:smoke-arm64" "amd64 image ID differs:tailscale:smoke"; do
		reset
		case_name="022-AC-007 ${row%%:*}: nothing is pushed"
		build
		SIM_WRONG_ID=${row#*:}
		publish
		nothing_published "${row%%:*}"
		want_count 0 "^docker push .*$repo" "pushes of the rejected image"
	done

	for row in "amd64 push fails:*:sha-*-amd64" "arm64 push fails:*:sha-*-arm64"; do
		reset
		case_name="022-AC-007 ${row%%:*}: no manifest"
		build
		SIM_PUSH_FAIL=${row#*:}
		publish
		want_count 0 'imagetools create ' "manifests"
		nothing_published "${row%%:*}"
	done

	for row in three one twice foreign; do
		reset
		case_name="022-AC-007 manifest with wrong children ($row)"
		build
		SIM_RAW=$row
		publish
		nothing_published "$row"
	done

	# the registry itself fails: publish ends red and nothing claims more than was pushed
	reset
	case_name="022-AC-007 the sha manifest cannot be created: no version tag"
	build
	SIM_CREATE_FAIL="$repo:sha-$short"
	publish
	nothing_published "create failed"

	reset
	case_name="022-AC-007 the version tag cannot be created: publish ends red"
	build
	SIM_CREATE_FAIL="$repo:$ver"
	publish
	((pub_rc != 0)) || bad "publish must end red"
	[[ $(<"$W/summary") != *"$repo:$ver@"* ]] || bad "the summary lists a version tag that was not created"

	reset
	case_name="022-AC-007 not readable without login: red, no digest record"
	build
	SIM_PRIVATE=1
	publish
	((pub_rc != 0)) || bad "publish must end red"
	record
	[[ -z $REPLY ]] || bad "a digest record was written for an unreadable image: $REPLY"
	want_count 1 '^docker logout ' "logout before the anonymous read"

	reset
	case_name="022-AC-007 buildx JSON on one line with an arm64 variant is accepted"
	build
	SIM_RAW=variant
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 1 "imagetools create .*-t $repo:$ver " "the version tag"

	reset
	case_name="022-AC-007 not the head of main: no version tag"
	build
	SIM_HEAD=$(printf '9%.0s' {1..40})
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 0 "imagetools create .*-t $repo:$ver " "the version tag"
	want_count 0 "^docker push .*$repo:$ver\$" "a pushed version tag"

	reset
	case_name="022 S2 gh-runner and feiyi publish as before"
	SIM_IMAGES="feiyi gh-runner"
	build
	built 0 2
	want_count 2 '^docker buildx build ' "one build each"
	want_count 0 '^docker (buildx build .*--platform|create|export) ' "arm64 work"
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	for t in "gh-runner:sha-$short" "feiyi:sha-$short" feiyi:latest; do
		want_count 1 "^docker push .*docker.io/sudtanj/$t\$" "push of $t"
	done
	want_count 0 'imagetools create ' "manifests"
	record
	[[ -z $REPLY ]] || bad "a digest record was written without tailscale: $REPLY"

	reset
	case_name="022-AC-007 a rejected tailscale does not stop feiyi"
	SIM_IMAGES="feiyi tailscale"
	build
	SIM_WRONG_ID=tailscale:smoke-arm64
	publish
	want_count 1 "^docker push .*docker.io/sudtanj/feiyi:sha-$short\$" "feiyi push"
	nothing_published "rejected tailscale"
fi

reset
((fail)) || echo "ok image-workflow"
exit "$fail"
