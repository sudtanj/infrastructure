#!/usr/bin/bash
# Enforces constitution Principles I and II on .github/workflows, plus the rules the vm-setup job
# lives under (specs/001-ci-vm-iap): every job runs in one pinned dilu-runner digest; the only CI
# secret a workflow reads is BWS_ACCESS_TOKEN;
# no id-token, no vars., no weakened host key checking, no other way onto the tailnet (spec 021).
# These rules guard against mistakes in the merged file, not against a malicious PR that edits
# this test.
# ponytail: line-based YAML matching by job name; switch to a real parser if workflows outgrow one
# job style. These are text checks. They prove a file says the right thing, not how the job
# behaves on GitHub, and they fail closed on YAML forms the line parser cannot read (anchors,
# aliases, merge keys, flow-style maps, quoted job names).
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

declare -a msgs=() dilu_digests=()
vm_jobs=0

hex64='[0-9a-f]{64}'
re_dilu="^docker\\.io/sudtanj/dilu-runner@sha256:$hex64\$"
re_block='^[[:space:]]*(-[[:space:]]+)?([A-Za-z0-9_.-]+):[[:space:]]*[|>][-+0-9]*[[:space:]]*(#.*)?$'
re_secrets_word='(^|[^a-z0-9_])secrets($|[^a-z0-9_])'
re_inherit='^[[:space:]]*secrets:[[:space:]]+inherit[[:space:]]*$'
re_job_uses='^[[:space:]]*["'\'']?uses["'\'']?[[:space:]]*:[[:space:]]*(.*)$'
# a uses key must be one of two plain forms: a SHA-pinned action, or the one reusable workflow call
re_uses_key='(^|[^A-Za-z0-9_-])uses["'\'']?[[:space:]]*:'
re_uses_pinned='^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]+[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_./-]+@[0-9a-f]{40}([[:space:]]+#.*)?[[:space:]]*$'
re_uses_call='^[[:space:]]*uses:[[:space:]]+\./\.github/workflows/gcp-vm-run\.yml([[:space:]]+#.*)?[[:space:]]*$'
re_explicit_key='(^|[{[,])[[:space:]]*(-[[:space:]]+)*\?([[:space:]]|$)'
re_yaml_escape='\\[xuU]|\\[[:space:]]*$'
opi_wf_path=.github/workflows/opi-health.yml
opi_golden=tests/golden/opi-health.yml
ots_wf_path=.github/workflows/opi-tailscale.yml
ohg_wf_path=.github/workflows/opi-honeygain.yml
ops_wf_path=.github/workflows/opi-packetstream.yml
# dilu-runner releases without the OAuth pass-through that opi-tailscale.yml, opi-honeygain.yml and opi-packetstream.yml need
re_ots_old='(cd825a668a96|71ed007517a8)'
tsu_path=.github/workflows/gcp-vm-tailscale-update.yml
re_token_line='^[[:space:]]+BWS_ACCESS_TOKEN:[[:space:]]+\$\{\{[[:space:]]*secrets\.BWS_ACCESS_TOKEN[[:space:]]*\}\}[[:space:]]*(#.*)?$'
re_checkout_step='^[[:space:]]*-[[:space:]]+uses:[[:space:]]+actions/checkout@[0-9a-f]{40}([[:space:]]|$)'
re_dilu_shell='^[[:space:]]*(-[[:space:]]+)?shell:[[:space:]]+dilu-env[[:space:]]'
re_strict='strict-?host-?key-?checking[=[:space:]]+(no|off|false)([^a-z0-9]|$)'
re_run_inline='^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*[^|>[:space:]]'
re_merge='^[[:space:]]*(-[[:space:]]+)?[<][<]:'
re_anchor='(^|[[:space:]])&[A-Za-z0-9_]'
re_alias='(^|[[:space:]:,[-])\*[A-Za-z0-9_]'
re_unquoted_gcp='(^|[[:space:]=])\$\{?(GCP_|GH_RUNNER_REPO)'
image_workflow=.github/workflows/docker-images.yml
ci_workflow=.github/workflows/ci.yml
feiyi_workflow=.github/workflows/feiyi-versions.yml
feiyi_dir=docker-images/feiyi
tailscale_workflow=.github/workflows/tailscale-versions.yml
honeygain_versions_workflow=.github/workflows/honeygain-versions.yml
packetstream_versions_workflow=.github/workflows/packetstream-versions.yml
login_script=scripts/ci/dockerhub-login.sh
api_script=scripts/ci/gh-runner-api.sh
re_dr='^[[:space:]]*DILU_RUNNER:[[:space:]]+(.*)$'
re_loop_open='^[[:space:]]*(for|while|until)[[:space:]].*;[[:space:]]*do([[:space:]]|$)'
re_loop_done='^[[:space:]]*done([[:space:]]|$)'
re_errexit='(^|[[:space:];&|])set[[:space:]]+(-[A-Za-z]*e|-o[[:space:]]+errexit)'
re_xtrace='(^|[[:space:];&|])set[[:space:]]+(-[A-Za-z]*x|-o[[:space:]]+xtrace)'
re_on_pr='(^|[^A-Za-z0-9_])pull_request([^A-Za-z0-9_]|$)'
re_on_dispatch='(^|[^A-Za-z0-9_])workflow_dispatch([^A-Za-z0-9_]|$)'
re_cron='cron:[[:space:]]*["'\'']?([^"'\''#]*[^"'\''#[:space:]])'
re_cron_dow='^([0-7]|sun|mon|tue|wed|thu|fri|sat)$'
want_vm_if="(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'"
want_publish_if="!cancelled() && github.ref == 'refs/heads/main' && ((needs.build.outputs.passed != '' && needs.build.outputs.passed != '0') || (needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0') || (needs.build-packetstream.outputs.passed != '' && needs.build-packetstream.outputs.passed != '0'))"
want_cancel="github.event_name == 'pull_request'"

add() { msgs+=("FAIL $1: [$2] $3"); }

# cron_is_weekly EXPR: five fields, a fixed minute off the hour, a fixed hour, every day of the
# month, every month, one day of the week (spec 002 FR-021, invariant I21).
cron_is_weekly() {
	local m h dom mon dow extra
	read -r m h dom mon dow extra <<<"$1"
	[[ -z $extra && $m =~ ^([1-9]|[1-5][0-9])$ && $h =~ ^([0-9]|1[0-9]|2[0-3])$ && $dom == '*' && $mon == '*' ]] || return 1
	shopt -s nocasematch
	[[ $dow =~ $re_cron_dow ]]
	local rc=$?
	shopt -u nocasematch
	return $rc
}

# pos_of PATTERN TEXT: REPLY is the offset of the first PATTERN in TEXT, or -1. pos_last: the last one.
pos_of() {
	local p=${2%%"$1"*}
	if [[ $p == "$2" ]]; then REPLY=-1; else REPLY=${#p}; fi
}
pos_last() {
	local p=${2%"$1"*}
	if [[ $p == "$2" ]]; then REPLY=-1; else REPLY=${#p}; fi
}
# any_line REGEX TEXT: succeeds when one line of TEXT matches REGEX.
any_line() {
	local l
	while IFS= read -r l; do [[ $l =~ $1 ]] && return 0; done <<<"$2"
	return 1
}
# build_loop TEXT: LOOP is the text of the first for/while loop that holds "buildx build" (the per-image
# loop; spec 006 AC-005). The loop must open with "for ...; do" or "while ...; do" on one line.
build_loop() {
	local l depth=0 cur=""
	LOOP=""
	while IFS= read -r l; do
		if ((depth == 0)); then
			[[ $l =~ $re_loop_open ]] && { depth=1; cur=$l$'\n'; }
			continue
		fi
		cur+=$l$'\n'
		[[ $l =~ $re_loop_open ]] && ((depth++))
		[[ $l =~ $re_loop_done ]] && ((depth--))
		if ((depth == 0)); then
			[[ -z $LOOP && $cur == *"buildx build"* ]] && LOOP=$cur
			cur=""
		fi
	done <<<"$1"
}
# step_blocks TEXT: STEPS is one string per step of a job text whose steps start with "      - " (six spaces).
step_blocks() {
	local l cur="" started=0
	STEPS=()
	while IFS= read -r l; do
		if [[ $l =~ ^\ \ \ \ \ \ -\  ]]; then
			((started)) && STEPS+=("$cur")
			started=1
			cur=""
		fi
		((started)) && cur+=$l$'\n'
	done <<<"$1"
	((started)) && STEPS+=("$cur")
	return 0
}
# unwrap_expr VALUE: drops a trailing comment, quotes and a ${{ }} wrapper, so both spellings compare equal.
unwrap_expr() {
	local v=$1
	v=${v//\"/\'}
	v=${v%%[[:space:]]#*}
	v=${v%"${v##*[![:space:]]}"}
	if [[ $v == '${{ '*' }}' ]]; then
		v=${v#'${{ '}
		v=${v%' }}'}
	fi
	REPLY=$v
}

# image_build_rules NAME TEXT ENVIRONMENT IF: the build job holds no secret and no registry access (AC-009,
# FR-008), runs on every event, and its loop records failures without stopping (AC-005, AC-010).
image_build_rules() {
	local name=$1 text=$2 needle l
	[[ -z $3 ]] || add "$name" image-build-env "build must use no environment:"
	[[ -z $4 ]] || add "$name" image-build-if "build runs on every event; it takes no job-level if:"
	[[ $text == *secrets.* ]] && add "$name" image-build-secrets "build must read no secrets. context"
	for needle in 'docker login' 'docker push' 'login-action' 'dockerhub-login' 'BWS_ACCESS_TOKEN'; do
		[[ $text == *"$needle"* ]] && add "$name" image-build-publish "build must not log in or push ($needle)"
	done
	for needle in 'scripts/ci/detect-images.sh' 'setup-buildx-action@' 'fetch-depth: 2' 'buildx build --load --provenance=false' \
		'GIT_REVISION=$GITHUB_SHA' 'GITHUB_OUTPUT' 'docker save' 'ids.txt' \
		'upload-artifact@' 'retention-days: 1' 'if-no-files-found: error' 'overwrite: true' 'outputs:' 'passed:'; do
		[[ $text == *"$needle"* ]] || add "$name" image-build-text "build is missing: $needle"
	done
	any_line '(^|[^A-Za-z_])failed=[^(]' "$text" || add "$name" image-build-text "build must write failed=<n> to GITHUB_OUTPUT"
	any_line '(^|[^A-Za-z_])passed=[^(]' "$text" || add "$name" image-build-text "build must write passed=<n> to GITHUB_OUTPUT"
	# 007: the build arguments and tags come from image-inputs.sh; tags.txt is written on main only; df -h goes to the summary
	[[ $text == *'bash scripts/ci/image-inputs.sh'* ]] || add "$name" image-build-inputs "build must call scripts/ci/image-inputs.sh per image (FR-002, FR-004)"
	[[ $text == *'--build-arg'* && $text == *'${args[@]}'* ]] || add "$name" image-build-inputs 'build must pass the validated arguments as --build-arg "${args[@]}"'
	[[ $text == *'tags.txt'* ]] || add "$name" image-build-inputs "build must write tags.txt into the artifact"
	[[ $text == *'df -h'* && $text == *GITHUB_STEP_SUMMARY* ]] || add "$name" image-build-df "build must write a df -h line to the step summary (FR-011)"
	step_blocks "$text"
	local sb
	for sb in "${STEPS[@]}"; do
		[[ $sb == *tags.txt* ]] || continue
		[[ $sb == *"github.ref == 'refs/heads/main'"* ]] || add "$name" image-build-tags "tags.txt may be written only in a step guarded by github.ref == 'refs/heads/main'"
	done
	if any_line "$re_errexit" "$text"; then add "$name" image-loop "build must not use set -e: one failing image would stop the others"; fi
	build_loop "$text"
	if [[ -z $LOOP ]]; then
		add "$name" image-loop "build needs a for/while loop around buildx build"
		return
	fi
	[[ $LOOP == *smoke.sh* ]] || add "$name" image-build-text "the build loop must run smoke.sh when the image has one"
	local stdin_cut=${LOOP//"</dev/null"/}
	(((${#LOOP} - ${#stdin_cut}) / 10 >= 3)) || add "$name" image-loop "buildx build, smoke.sh and docker image inspect in the build loop must each read </dev/null, or they can swallow the image names"
	[[ $LOOP == *"docker image inspect"* ]] || add "$name" image-build-text "the build loop must run docker image inspect when there is no smoke.sh"
	[[ $LOOP == *'failed+='* ]] || add "$name" image-loop "the build loop must append a failed image to a failed list (failed+=)"
	any_line '(^|[^A-Za-z0-9_])exit([^A-Za-z0-9_]|$)' "$LOOP" && add "$name" image-loop "the build loop must not exit: record the failure and go on"
	any_line '(^|[^A-Za-z0-9_])return([^A-Za-z0-9_]|$)' "$LOOP" && add "$name" image-loop "the build loop must not return"
	any_line '(^|[^A-Za-z0-9_])break([^A-Za-z0-9_]|$)' "$LOOP" && add "$name" image-loop "the build loop must not break"
}


# --- 022 S2: a two-platform image in the image workflow ----------------------------------------------------------
# build tags the platforms apart and pushes nothing; publish joins two pushed digests and no tag ever names one
# platform. tests/image-workflow.sh runs the same steps; these rows keep the shape.
# ma_code TEXT: REPLY is TEXT with comment lines dropped and continuation lines joined.
ma_code() {
	local l cur=""
	REPLY=""
	while IFS= read -r l; do
		l=${l%$'\r'}
		[[ $l =~ ^[[:space:]]*# ]] && continue
		if [[ $l == *'\' ]]; then
			cur+="${l%\\} "
			continue
		fi
		REPLY+=$cur$l$'\n'
		cur=""
	done <<<"$1"
}
image_multiarch_rules() {
	local name=$1 code b p l w s a_amd=0 a_arm=0 creates=0 version_create=0 ids_reads=0 record=0
	ma_code "$2"
	code=$REPLY
	job_text "$code" build
	b=$REPLY
	job_text "$code" publish
	p=$REPLY

	while IFS= read -r l; do
		[[ $l == *'buildx build'* ]] || continue
		for w in '--load' '--provenance=false' '</dev/null' '${args[@]}' 'GIT_REVISION=$GITHUB_SHA'; do
			[[ $l == *"$w"* ]] || add "$name" ma-build "every buildx build needs $w"
		done
		if [[ $l == *'"$name:smoke-arm64"'* && $l == *--platform* ]]; then
			((a_arm++))
		elif [[ $l == *'"$name:smoke"'* && $l != *arm64* ]]; then
			((a_amd++))
		else
			add "$name" ma-tags 'a build is tagged "$name:smoke" (amd64) or "$name:smoke-arm64" with --platform'
		fi
	done <<<"$b"
	((a_amd == 1 && a_arm == 1)) || add "$name" ma-tags "build needs one amd64 and one arm64 buildx build"
	[[ $b == *'--push'* || $b == *'type=registry'* ]] && add "$name" ma-push-build "build must not push"
	[[ $b == *'"platform "'* ]] || add "$name" ma-platform "build must read the platform lines of image-inputs.sh"
	build_loop "$b"
	for w in 'docker create' 'docker export' 'wc -c' '22000000'; do
		[[ $LOOP == *"$w"* ]] || add "$name" ma-size "the build loop must check the arm64 size: $w"
	done
	while IFS= read -r l; do
		[[ $l =~ docker\ (create|export|rm)\  && $l != *'</dev/null'* ]] &&
			add "$name" image-loop "docker create, export and rm in the build loop read </dev/null"
	done <<<"$LOOP"
	[[ $b == *'.arm64.tar'* && $b == *'arm64.txt'* ]] || add "$name" ma-artifact "the artifact needs <name>.arm64.tar and arm64.txt"

	for w in '.arm64.tar' 'arm64.txt' 'rejected.txt'; do
		[[ $p == *"$w"* ]] || add "$name" ma-id "publish must load and check the arm64 image: $w"
	done
	s=0
	while IFS= read -r l; do
		[[ $l == *'image inspect'* && $l == *'{{.Id}}'* && $l == *'smoke-arm64'* ]] && s=1
		[[ $l == *'imagetools create'* ]] || continue
		((creates++))
		[[ $l == *'$tag'* ]] && version_create=1
		local skip=0 srcs=0
		local -a words
		read -r -a words <<<"${l#*imagetools create}"
		for w in "${words[@]}"; do
			((skip)) && { skip=0; continue; }
			case $w in
			-t | --tag) skip=1 ;;
			-*) ;;
			'||' | '&&' | '|' | '>'* | '2>'* | \;*) break ;;
			*)
				((srcs++))
				[[ $w == *@* ]] || add "$name" ma-manifest "imagetools create takes digests (name@sha256:...), found $w"
				;;
			esac
		done
		((srcs)) || add "$name" ma-manifest "imagetools create needs a source"
	done <<<"$p"
	((s)) || add "$name" ma-id 'publish must compare the {{.Id}} of "$name:smoke-arm64"'
	# the step that merges the two artifacts comes before the load step and may read both; from the load step on,
	# ids.txt of neither directory (nor the merged one) is read a second time
	local loaded=0
	step_blocks "$p"
	for s in "${STEPS[@]}"; do
		[[ $s == *'docker load'* ]] && loaded=1
		((loaded)) || continue
		while IFS= read -r l; do
			[[ $l =~ done[[:space:]]*\<.*[/\"]ids\.txt ]] && ((ids_reads++))
		done <<<"$s"
	done
	((ids_reads <= 1)) || add "$name" ma-rejected "only the load step reads ids.txt: a rejected image must not be pushed"
	[[ $p == *'-amd64'* && $p == *'-arm64'* ]] || add "$name" ma-push-platform "publish pushes sha-<12>-amd64 and sha-<12>-arm64"
	((creates)) || add "$name" ma-manifest "publish must join the digests with imagetools create"
	[[ $p == *'imagetools inspect --raw'* ]] || add "$name" ma-raw "publish must read the manifest children with imagetools inspect --raw"
	((version_create)) || add "$name" ma-version-tag "the extra tags of a two-platform image come from imagetools create, never a push"
	step_blocks "$p"
	for s in "${STEPS[@]}"; do
		[[ $s == *'upload-artifact@'* && $s == *'name: tailscale-digest'* && $s == *'retention-days: 30'* ]] && record=1
	done
	((record)) || add "$name" ma-record "publish uploads the artifact tailscale-digest, kept 30 days"
}

# job_text CODE JOB: REPLY is the lines of that job.
job_text() {
	local l on=0
	REPLY=""
	while IFS= read -r l; do
		if [[ $l =~ ^\ \ [A-Za-z0-9_-]+:[[:space:]]*$ ]]; then
			on=0
			[[ $l == "  $2:" ]] && on=1
		fi
		((on)) && REPLY+=$l$'\n'
	done <<<"$1"
}

# --- 024 P1: the PacketStream image job ---------------------------------------------------------------------
# image_packetstream_rules NAME TEXT: the second closed-binary job and what publish does with it.
# docker-images/packetstream/test.sh holds the only signature, hash and catalog cases (ACs 001, 041), so the job must
# run it before it resolves. tests/image-workflow.sh runs the same steps.
image_packetstream_rules() {
	local name=$1 code b h p s l n_qemu=0 t r f record=0
	ma_code "$2"
	code=$REPLY
	job_text "$code" build
	b=$REPLY
	job_text "$code" build-packetstream
	h=$REPLY
	job_text "$code" publish
	p=$REPLY
	[[ -n $h ]] || { add "$name" ps-job "the image workflow needs job build-packetstream"; return; }

	t=-1 r=-1 f=-1
	pos_of 'bash docker-images/packetstream/test.sh' "$h" && t=$REPLY
	pos_of 'bash docker-images/packetstream/upstream.sh' "$h" && r=$REPLY
	pos_of 'bash docker-images/packetstream/fetch.sh' "$h" && f=$REPLY
	((t >= 0 && r > t)) || add "$name" ps-test "build-packetstream runs docker-images/packetstream/test.sh before upstream.sh"
	pos_of 'buildx build' "$h" || REPLY=-1
	((r >= 0 && f > r && REPLY > f)) || add "$name" ps-fetch "build-packetstream resolves, then fetches, then builds"

	build_loop "$b"
	[[ $LOOP =~ (==|!=)[[:space:]]*\"?packetstream|(^|[[:space:]\|\(])packetstream\) ]] || add "$name" ps-skip "the build loop must skip the image named packetstream"
	[[ $b == *'docker-images/packetstream'* || $b == *'packetstream:'* ]] && add "$name" ps-skip "job build never builds or runs packetstream"

	[[ $h == *secrets.* ]] && add "$name" ps-secrets "build-packetstream reads no secrets. context"
	for s in 'docker login' 'docker push' 'login-action' 'dockerhub-login' 'BWS_ACCESS_TOKEN'; do
		[[ $h == *"$s"* ]] && add "$name" ps-publish "build-packetstream must not log in or push ($s)"
	done
	step_blocks "$h"
	for s in "${STEPS[@]}"; do
		[[ $s == *setup-qemu-action* ]] || continue
		((n_qemu++))
		any_line 'uses:[[:space:]]+docker/setup-qemu-action@[0-9a-f]{40}([[:space:]]|$)' "$s" &&
			any_line "^[[:space:]]+image:[[:space:]]+[^[:space:]]+@sha256:$hex64([[:space:]]+#.*)?[[:space:]]*\$" "$s" &&
			any_line '^[[:space:]]+platforms:[[:space:]]+arm64[[:space:]]*$' "$s" &&
			any_line '^[[:space:]]+cache-image:[[:space:]]+false[[:space:]]*$' "$s" ||
			add "$name" ps-qemu "QEMU is pinned by SHA and image digest, arm64 only, no image cache"
	done
	((n_qemu == 1)) || add "$name" ps-qemu "build-packetstream needs exactly one setup-qemu-action step"

	[[ $p == *'needs: [build, build-honeygain, build-packetstream]'* ]] || add "$name" ps-needs "publish needs the three build jobs"
	[[ $p =~ artifact-ids:[[:space:]]+\$\{\{\ needs\.build-packetstream\.outputs\. && $p == *'runner.temp }}/images-packetstream'* ]] ||
		add "$name" ps-download "publish downloads the packetstream artifact by artifact-ids into its own folder"
	r=-1 t=-1
	pos_of 'docker-images/packetstream/upstream.sh' "$p" && r=$REPLY
	pos_of 'dockerhub-login.sh' "$p" && t=$REPLY
	((r >= 0 && t > r)) || add "$name" ps-resolve "publish resolves PacketStream itself, before the login"
	step_blocks "$p"
	for s in "${STEPS[@]}"; do
		[[ $s == *'upload-artifact@'* && $s == *'name: packetstream-digest'* && $s == *'retention-days: 30'* ]] && record=1
	done
	((record)) || add "$name" ps-record "publish uploads the artifact packetstream-digest, kept 30 days"
}

# --- 023 S1: the Honeygain image jobs ----------------------------------------------------------------------------
# The closed binary is built and run only in build-honeygain, which holds no secret and has its own artifact; QEMU
# is pinned four ways and lives only there; publish downloads only what a job produced and checks the names.
# tests/image-workflow.sh runs the same steps.
re_hg_name='(==|!=)[[:space:]]*"?honeygain|(^|[[:space:]|(])honeygain\)'
image_honeygain_rules() {
	local name=$1 code b h p k w s l job cond want n_qemu=0 qemu_at=-1 buildx_at=-1 i=0 d_own=0 d_hg=0 record=0
	local all rest
	ma_code "$2"
	code=$REPLY
	job_text "$code" build
	b=$REPLY
	job_text "$code" build-honeygain
	h=$REPLY
	job_text "$code" build-packetstream
	k=$REPLY
	job_text "$code" publish
	p=$REPLY
	[[ -n $h ]] || add "$name" hg-job "the image workflow needs job build-honeygain"

	build_loop "$b"
	[[ $LOOP =~ $re_hg_name ]] || add "$name" hg-skip "the build loop must skip the image named honeygain"
	[[ $b == *'docker-images/honeygain'* || $b == *'honeygain:'* ]] && add "$name" hg-skip "job build never builds or runs honeygain"

	[[ $h == *secrets.* ]] && add "$name" hg-secrets "build-honeygain reads no secrets. context"
	for w in 'docker login' 'docker push' 'login-action' 'dockerhub-login' 'BWS_ACCESS_TOKEN'; do
		[[ $h == *"$w"* ]] && add "$name" hg-publish "build-honeygain must not log in or push ($w)"
	done
	for w in 'scripts/ci/detect-images.sh' 'fetch-depth: 2' 'setup-buildx-action@' 'scripts/ci/image-inputs.sh' 'smoke.sh' \
		'GITHUB_OUTPUT' 'docker save' 'ids.txt' 'upload-artifact@' 'name: images-honeygain' 'retention-days: 1' \
		'if-no-files-found: error' 'overwrite: true' 'outputs:' 'passed:'; do
		[[ $h == *"$w"* ]] || add "$name" hg-text "build-honeygain is missing: $w"
	done
	any_line '(^|[^A-Za-z_])failed=[^(]' "$h" || add "$name" hg-text "build-honeygain must write failed=<n> to GITHUB_OUTPUT"
	any_line '(^|[^A-Za-z_])passed=[^(]' "$h" || add "$name" hg-text "build-honeygain must write passed=<n> to GITHUB_OUTPUT"
	while IFS= read -r l; do
		[[ $l == *'buildx build'* ]] || continue
		for w in '--load' '--provenance=false' '${args[@]}' 'GIT_REVISION=$GITHUB_SHA'; do
			[[ $l == *"$w"* ]] || add "$name" hg-build "every buildx build of build-honeygain needs $w"
		done
		[[ $l == *--push* || $l == *type=registry* ]] && add "$name" hg-publish "build-honeygain must not push"
	done <<<"$h"
	for w in 'docker create' 'docker export' 'wc -c' 'maxsize '; do
		[[ $h == *"$w"* ]] || add "$name" hg-size "build-honeygain must check the arm64 size against the image's maxsize: $w"
	done

	local sb jn
	for jn in "$b" "$h"; do
		step_blocks "$jn"
		for sb in "${STEPS[@]}"; do
			[[ $sb == *'setup-buildx-action@'* ]] || continue
			any_line "^[[:space:]]+driver-opts:[[:space:]]+image=(docker\\.io/)?moby/buildkit(:[A-Za-z0-9._-]+)?@sha256:$hex64([[:space:]]+#.*)?[[:space:]]*\$" "$sb" ||
				add "$name" buildkit-pin "every setup-buildx-action step needs driver-opts: image=moby/buildkit@sha256:<digest>"
		done
	done

	step_blocks "$h"
	for s in "${STEPS[@]}"; do
		((i++))
		[[ $s == *'setup-buildx-action@'* ]] && ((buildx_at < 0)) && buildx_at=$i
		if [[ $s == *'upload-artifact@'* ]]; then
			[[ $s == *"github.ref == 'refs/heads/main'"* ]] || add "$name" hg-text "build-honeygain uploads only on main"
		fi
		[[ $s == *setup-qemu-action* ]] || continue
		((n_qemu++))
		qemu_at=$i
		any_line 'uses:[[:space:]]+docker/setup-qemu-action@[0-9a-f]{40}([[:space:]]|$)' "$s" ||
			add "$name" qemu-pin "setup-qemu-action must be pinned by commit SHA"
		any_line "^[[:space:]]+image:[[:space:]]+[^[:space:]]+@sha256:$hex64([[:space:]]+#.*)?[[:space:]]*\$" "$s" ||
			add "$name" qemu-image "setup-qemu-action needs image: pinned by digest"
		any_line '^[[:space:]]+platforms:[[:space:]]+arm64[[:space:]]*$' "$s" || add "$name" qemu-platforms "setup-qemu-action needs platforms: arm64"
		any_line '^[[:space:]]+cache-image:[[:space:]]+false[[:space:]]*$' "$s" || add "$name" qemu-cache "setup-qemu-action needs cache-image: false"
	done
	((n_qemu == 1)) || add "$name" qemu-job "build-honeygain needs exactly one setup-qemu-action step"
	((qemu_at >= 0 && buildx_at > qemu_at)) || add "$name" qemu-order "QEMU must be set up before buildx"
	# image_packetstream_rules holds the QEMU step of build-packetstream to the same pins
	all=${code//setup-qemu-action/}
	rest=${h//setup-qemu-action/}
	local ps_rest=${k//setup-qemu-action/}
	((${#code} - ${#all} == ${#h} - ${#rest} + ${#k} - ${#ps_rest})) ||
		add "$name" qemu-job "only jobs build-honeygain and build-packetstream may set up QEMU"

	[[ $p =~ $re_hg_name ]] || add "$name" hg-names "publish must keep the name honeygain from images-honeygain only, and drop it from images"
	local key id js push_id="" tag_step=""
	[[ $b == *'failed: ${{ steps.'*'.outputs.failed }}'* ]] || add "$name" hg-failed "job build exposes the output failed"
	step_blocks "$p"
	for s in "${STEPS[@]}"; do
		[[ $s != *'sha-${GITHUB_SHA::12}'* ]] || { [[ $s =~ [[:space:]]id:[[:space:]]+([A-Za-z0-9_-]+) ]] && push_id=${BASH_REMATCH[1]}; }
		[[ $s != *ls-remote* ]] || tag_step=$s
		if [[ $s == *'upload-artifact@'* && $s == *'name: honeygain-digest'* ]]; then
			[[ $s == *'retention-days: 30'* && $s == *'runner.temp }}/honeygain-digest'* ]] && record=1
		fi
		[[ $s == *'download-artifact@'* ]] || continue
		job="" want="" key=""
		if [[ $s =~ artifact-ids:[[:space:]]+\$\{\{\ needs\.(build|build-honeygain|build-packetstream)\.outputs\.([A-Za-z0-9_-]+)\ \}\} ]]; then
			job=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]}
		fi
		[[ $job != build ]] || { want=images; ((d_own++)); }
		[[ $job != build-honeygain ]] || { want=images-honeygain; ((d_hg++)); }
		[[ $job != build-packetstream ]] || want=images-packetstream
		if [[ -z $job || $s == *pattern:* || $s == *merge-multiple:* ]] || any_line '^          name:' "$s"; then
			add "$name" hg-download "every download in publish takes artifact-ids from a build job output, never a name or pattern"
			continue
		fi
		js=$b
		[[ $job != build-honeygain ]] || js=$h
		[[ $job != build-packetstream ]] || js=$k
		id=""
		[[ $js =~ $'\n'"      $key: \${{ steps."([A-Za-z0-9_-]+)".outputs.artifact-id }}" ]] && id=${BASH_REMATCH[1]}
		local ub up=0
		step_blocks "$js"
		for ub in "${STEPS[@]}"; do
			[[ -n $id && $ub == *'upload-artifact@'* && $ub == *"id: $id"$'\n'* && $ub == *"name: $want"$'\n'* ]] && up=1
		done
		((up)) ||
			add "$name" hg-artifact-id "job $job output $key must be the artifact-id of the upload step of $want"
		any_line "^[[:space:]]+path:[[:space:]]+\\\$\\{\\{ runner.temp \\}\\}/$want[[:space:]]*\$" "$s" ||
			add "$name" hg-download "artifact $want goes into \$RUNNER_TEMP/$want"
		cond=""
		while IFS= read -r l; do
			[[ $l =~ ^[[:space:]]*(-[[:space:]]+)?if:[[:space:]]+(.*)$ ]] && cond=${BASH_REMATCH[2]}
		done <<<"$s"
		unwrap_expr "$cond"
		[[ $REPLY == *"needs.$job.outputs.passed != ''"* && $REPLY == *"needs.$job.outputs.passed != '0'"* ]] ||
			add "$name" hg-download-if "the download of $want runs only when job $job passed something"
		if [[ $job != build ]]; then
			any_line '^[[:space:]]+continue-on-error:[[:space:]]+true[[:space:]]*$' "$s" ||
				add "$name" hg-download-continue "the download of $want needs continue-on-error: true"
		else
			[[ $s != *continue-on-error* ]] || add "$name" hg-download-continue "the images download must fail the job"
		fi
	done
	[[ -n $push_id && $tag_step == *"if: \${{ !cancelled() && steps.$push_id.outcome != 'skipped' }}"* ]] ||
		add "$name" hg-tag-if "the extra-tags step needs if: \${{ !cancelled() && steps.<push step id>.outcome != 'skipped' }}"
	# 023 S2b: no tags file is committed, so the version reaches publish as a job output, never from the artifact
	local rest_p=$p out_ok=0
	local re_out='needs\.build-honeygain\.outputs\.([A-Za-z0-9_-]+)'
	while [[ $rest_p =~ $re_out ]]; do
		key=${BASH_REMATCH[1]}
		rest_p=${rest_p#*"${BASH_REMATCH[0]}"}
		[[ $key != @(passed|failed) && $h == *$'\n'"      $key: \${{ steps."* && $h != *$'\n'"      $key: \${{ steps."+([A-Za-z0-9_-])".outputs.artifact-id }}"* ]] && out_ok=1
	done
	((out_ok)) || add "$name" hg-tags "publish takes the version of honeygain from a job output of build-honeygain"
	((d_own == 1 && d_hg == 1)) || add "$name" hg-download "publish downloads images and images-honeygain once each"
	((record)) || add "$name" hg-record "publish uploads the artifact honeygain-digest, kept 30 days"
	[[ $p == *'$RUNNER_TEMP/honeygain-digest'* ]] || add "$name" hg-record "publish writes the record to \$RUNNER_TEMP/honeygain-digest"
}

# constitution_rules NAME TEXT: the constitution carries the amendments up to 2.7.0.
constitution_rules() {
	local name=$1 text=$2 f two
	[[ $text == *'opi-apply'* ]] ||
		msgs+=("FAIL $name: [constitution] must name the container-less exception for job opi-apply (022 FR-023)")
	for f in 'tailscale-versions.yml' 'feiyi-versions.yml' 'scope' 'FR-021' 'bot/feiyi-versions' '### II. CI Secrets' \
		'.github/workflows/opi-health.yml' 'tests/golden/opi-health.yml' 'Loki' '.github/workflows/opi-tailscale.yml' \
		'tests/golden/opi-tailscale.yml'; do
		[[ $text == *"$f"* ]] || msgs+=("FAIL $name: [constitution] the 2.4.0 amendment must mention: $f (021 FR-013, FR-014; 022 S3, S5, S6)")
	done
	for f in '**Version**: 2.8.0' 'scripts/opi/earn-net.sh' 'tests/golden/earn-net.sh' 'build-honeygain' 'setup-qemu-action' 'binfmt' 'opi-honeygain.yml' 'tests/golden/opi-honeygain.yml' \
		'scripts/opi/honeygain.sh' 'tests/golden/honeygain.sh' 'honeygain-versions.yml' 'honeygain-apply'; do
		[[ $text == *"$f"* ]] || msgs+=("FAIL $name: [constitution] the constitution must mention: $f (023 FR-020)")
	done
	two=${text#*'### II. '}
	two=${two%%'### III. '*}
	for f in 'build-packetstream' 'opi-packetstream.yml' 'tests/golden/opi-packetstream.yml' 'scripts/opi/packetstream.sh' \
		'packetstream-versions.yml' 'packetstream-apply'; do
		[[ $text == *"$f"* ]] || msgs+=("FAIL $name: [constitution] the 2.8.0 constitution must mention: $f (024 P1)")
	done
	[[ $two == *PacketStream* ]] || msgs+=("FAIL $name: [constitution] Principle II needs the sentence about the PacketStream CID (024 P1)")
	[[ $two == *Honeygain* ]] || msgs+=("FAIL $name: [constitution] Principle II needs the sentence about the Honeygain password (023 FR-020)")
}

# image_publish_rules NAME ENVIRONMENT NEEDS IF DILU_RUNNER_COUNT TOKEN_COUNT; the steps are in PUB_STEPS.
# Publish runs from main only, holds the token in one step, and runs no repository code but the login script
# (AC-003, 006, 007, 009, 011, 027, 028; FR-009 to FR-012).
image_publish_rules() {
	local name=$1 text="" s l needle rest ind env_ind in_env n_tok=0 login_ok=0 lo=-1 lg
	for s in "${PUB_STEPS[@]}"; do text+=$s; done
	[[ $2 == docker-hub ]] || add "$name" image-publish-env "publish needs environment: docker-hub"
	[[ $3 == "[build, build-honeygain, build-packetstream]" ]] || add "$name" image-publish-needs "publish needs: [build, build-honeygain, build-packetstream]"
	unwrap_expr "$4"
	[[ $REPLY == "$want_publish_if" ]] || add "$name" publish-guard "publish needs exactly: if: $want_publish_if"
	[[ $REPLY == *"github.ref == 'refs/heads/main'"* ]] || add "$name" publish-guard "publish must run only from refs/heads/main"
	(($5 == 1)) || add "$name" dilu-runner-pin "publish needs one DILU_RUNNER value in its job env"
	(($6 == 1)) || add "$name" image-token "BWS_ACCESS_TOKEN must appear once in publish, in the env: of the login step"
	for s in "${PUB_STEPS[@]}"; do
		in_env=0 env_ind=-1
		while IFS= read -r l; do
			[[ $l =~ ^[[:space:]]*$ ]] && continue
			ind=${l%%[! ]*}
			if [[ $l =~ ^([[:space:]]*)env:[[:space:]]*$ ]]; then
				in_env=1
				env_ind=${#BASH_REMATCH[1]}
				continue
			fi
			((${#ind} <= env_ind)) && in_env=0
			if [[ $l == *BWS_ACCESS_TOKEN* ]]; then
				((n_tok++))
				[[ $l =~ $re_token_line && $in_env == 1 && $s == *"$login_script"* ]] && login_ok=1
			fi
		done <<<"$s"
	done
	((n_tok == 1 && login_ok)) || add "$name" image-token "BWS_ACCESS_TOKEN may appear only as the env: entry of the step that runs $login_script"
	for needle in 'smoke.sh' 'latest'; do
		[[ $text == *"$needle"* ]] && add "$name" image-publish-code "publish must not contain: $needle (FR-004: the tags come from tags.txt, never a literal)"
	done
	# 007 D5: extra tags come from tags.txt, are re-validated, and are pushed after the sha- push and the head-of-main check
	for needle in 'tags.txt' 'IFS== read -r name tag' '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' 'git ls-remote "https://github.com/$GITHUB_REPOSITORY" refs/heads/main' '"$GITHUB_SHA"'; do
		[[ $text == *"$needle"* ]] || add "$name" image-publish-tags "publish is missing: $needle"
	done
	local p_ls p_first_push p_last_push p_dig p_logout
	pos_of 'ls-remote' "$text" && p_ls=$REPLY
	pos_of 'docker push' "$text" && p_first_push=$REPLY
	pos_last 'docker push' "$text" && p_last_push=$REPLY
	pos_last 'Manifest.Digest' "$text" && p_dig=$REPLY
	pos_of 'docker logout' "$text" && p_logout=$REPLY
	((p_ls > p_first_push && p_first_push >= 0)) || add "$name" image-publish-tags "the head-of-main check (ls-remote) must come after the sha- push"
	((p_last_push > p_ls && p_ls >= 0)) || add "$name" image-publish-tags "the extra-tag push must come after the ls-remote check"
	((p_dig > p_ls && p_ls >= 0)) || add "$name" image-publish-tags "each extra tag must be digest-compared after the ls-remote check"
	local tail_after=${text#*docker logout}
	[[ $tail_after == *tags.txt* && $tail_after == *'imagetools inspect "docker.io/sudtanj/$name:$tag"'* ]] || add "$name" image-publish-tags "the anonymous inspect after docker logout must cover the extra tags (tags.txt)"
	[[ $p_logout == -1 ]] || ((p_logout > p_ls)) || add "$name" image-publish-tags "the extra tags are pushed before docker logout"
	any_line '(^|[^A-Za-z0-9_-])docker[[:space:]]+build([[:space:]]|$)' "$text" && add "$name" image-publish-code "publish must not run docker build"
	any_line '(^|[^A-Za-z0-9_-])buildx[[:space:]]+build([[:space:]]|$)' "$text" && add "$name" image-publish-code "publish must not run buildx build"
	rest=$text
	while [[ $rest =~ scripts/[A-Za-z0-9_./-]+ ]]; do
		[[ ${BASH_REMATCH[0]} == "$login_script" || ${BASH_REMATCH[0]} == scripts/ci/image-inputs.sh ]] ||
			add "$name" image-publish-code "publish may run no repository script but $login_script and image-inputs.sh (parses files only), found ${BASH_REMATCH[0]}"
		rest=${rest#*"${BASH_REMATCH[0]}"}
	done
	for needle in 'actions/download-artifact@' 'ids.txt' 'docker load' '^[a-z0-9]+([_-][a-z0-9]+)*$' "$login_script \"\$DILU_RUNNER\"" \
		'docker tag "$id" "$ref"' 'docker push' 'sha-${GITHUB_SHA::12}' 'imagetools inspect' 'Manifest.Digest' 'docker logout docker.io' \
		'DOCKER_CONFIG' 'GITHUB_STEP_SUMMARY'; do
		[[ $text == *"$needle"* ]] || add "$name" image-publish-text "publish is missing: $needle"
	done
	# order: the ID check, then the login, then the push; logout after the push; the anonymous inspect last
	local p_load p_login p_push p_first p_out p_last
	pos_of 'docker load' "$text" && p_load=$REPLY
	pos_of "$login_script" "$text" && p_login=$REPLY
	pos_of 'docker push' "$text" && p_push=$REPLY
	pos_of 'imagetools inspect' "$text" && p_first=$REPLY
	pos_of 'docker logout' "$text" && p_out=$REPLY
	pos_last 'imagetools inspect' "$text" && p_last=$REPLY
	((p_load >= 0 && p_login > p_load)) || add "$name" image-order "the login step must come after the image ID check (docker load)"
	((p_push > p_login && p_login >= 0)) || add "$name" image-order "the login step must come before the first docker push"
	((p_first > p_push && p_push >= 0)) || add "$name" image-order "the digest check (imagetools inspect) must come after the push"
	((p_out > p_push && p_push >= 0)) || add "$name" image-order "docker logout must come after the push"
	((p_last > p_out && p_out >= 0)) || add "$name" image-order "the anonymous inspect must come after docker logout"
	for s in "${PUB_STEPS[@]}"; do
		[[ $s == *'docker logout'* ]] || continue
		lo=1
		any_line '^[[:space:]]*if:[[:space:]]+(\$\{\{[[:space:]]*)?always\(\)([[:space:]]*\}\})?[[:space:]]*(#.*)?$' "$s" && lo=0
		((lo == 0)) || add "$name" image-logout "the docker logout step needs if: always()"
	done
}

# check_login_script NAME TEXT: the text rules that guard the Docker Hub login (AC-003, 006, 007, 027, 028).
check_login_script() {
	local name=$1 text=$2 needle
	for needle in '--password-stdin' '::add-mask::' '--cap-drop ALL' 'no-new-privileges' '/usr/local/bin/bws' 'umask 077' \
		'select(.key == "DOCKERHUB_TOKEN")' 'DOCKER_CONFIG' 'GITHUB_ENV' 'BWS_ACCESS_TOKEN' 'docker login docker.io -u sudtanj'; do
		[[ $text == *"$needle"* ]] || add "$name" login-text "the login script must contain: $needle"
	done
	any_line "$re_xtrace" "$text" && add "$name" login-text "the login script must not turn on set -x"
	local p_mask p_login
	pos_of '::add-mask::' "$text" && p_mask=$REPLY
	pos_of 'docker login' "$text" && p_login=$REPLY
	((p_mask >= 0 && p_login > p_mask)) || add "$name" login-order "the token must be masked before docker login"
	pos_of 'umask 077' "$text" && p_mask=$REPLY
	pos_of 'DOCKER_CONFIG=' "$text" && p_login=$REPLY
	((p_mask >= 0 && p_login > p_mask)) || add "$name" login-order "umask 077 must come before the Docker config is created"
}

# check_api_default NAME TEXT: the default GH_RUNNER_DOCKERFILE path names an existing file (AC-019).
check_api_default() {
	local name=$1 text=$2
	local re='GH_RUNNER_DOCKERFILE:-([^}]+)\}'
	if [[ $text =~ $re ]]; then
		[[ -f ${BASH_REMATCH[1]} ]] || add "$name" api-default "the default GH_RUNNER_DOCKERFILE path ${BASH_REMATCH[1]} is not a file"
	else
		add "$name" api-default "no GH_RUNNER_DOCKERFILE default found"
	fi
}

# --- 007 rules: the scope job, the checker workflow, curl hardening, the feiyi image folder ---------------------

# df_lines TEXT: LINES is one string per Dockerfile or shell instruction, continuation lines joined, comments dropped.
df_lines() {
	local line cur="" t
	LINES=()
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		t=${line#"${line%%[![:space:]]*}"}
		[[ $t == '#'* ]] && continue
		if [[ $line == *'\' ]]; then
			cur+="${line%\\} "
			continue
		fi
		cur+=$line
		[[ -n ${cur//[[:space:]]/} ]] && LINES+=("$cur")
		cur=""
	done <<<"$1"
	[[ -n ${cur//[[:space:]]/} ]] && LINES+=("$cur")
	return 0
}

# scope_rules NAME JOBTEXT ENV PERM_READ PERM_OTHER IMAGE IF: the job scope of ci.yml (FR-009, D9, AC-020). It runs on a
# bare hosted runner with contents: read, no container, no environment, no secret and no GH_TOKEN, and keeps its
# diff command and file list inline.
scope_rules() {
	local name=$1 text=$2 needle
	[[ -z $3 ]] || add "$name" scope-env "the scope job uses no environment:"
	[[ -n $4 && -z $5 ]] || add "$name" scope-perms "the scope job needs permissions: contents: read and nothing else"
	[[ -z $6 && $text != *container:* ]] || add "$name" scope-container "the scope job runs on the bare hosted runner with no container: (dilu-runner has no git)"
	[[ -z $7 ]] || add "$name" scope-if "the scope job has no job-level if:, it must report on every pull request"
	[[ $text == *'runs-on: ubuntu-24.04'* ]] || add "$name" scope-runner "the scope job needs runs-on: ubuntu-24.04"
	[[ $text == *environment:* ]] && add "$name" scope-env "the scope job uses no environment:"
	[[ $text == *secrets.* ]] && add "$name" scope-secrets "the scope job reads no secrets. context"
	[[ $text == *GH_TOKEN* ]] && add "$name" scope-token "the scope job has no GH_TOKEN"
	[[ $text == *id-token* ]] && add "$name" id-token "no id-token permission is allowed"
	[[ $text == *tailscale* ]] && add "$name" scope-text "Tailscale opens no bump pull request: the scope job names none of it (023 S2a)"
	[[ $text == *scripts/* ]] && add "$name" scope-script "the scope job runs no repository script: the diff command and the allowed files stay inline"
	for needle in 'fetch-depth: 0' 'persist-credentials: false' 'HEAD_REF: ${{ github.head_ref || github.ref_name }}' 'bot/feiyi-versions' \
		'git diff --name-only --no-renames origin/main...HEAD' 'docker-images/feiyi/tags' 'docker-images/feiyi/versions.env'; do
		[[ $text == *"$needle"* ]] || add "$name" scope-text "the scope job is missing: $needle"
	done
}

# cron_is_daily EXPR: five fields, a fixed minute that is not round (not 0, not a multiple of 5), a fixed hour, then * * *.
cron_is_daily() {
	local m h dom mon dow extra
	read -r m h dom mon dow extra <<<"$1"
	[[ -z $extra && $m =~ ^([1-9]|[1-5][0-9])$ && $h =~ ^([0-9]|1[0-9]|2[0-3])$ && $dom == '*' && $mon == '*' && $dow == '*' ]] || return 1
	((10#$m % 5 != 0))
}

# feiyi_wf_rules NAME TEXT: the checker workflow (FR-006, D1, invariant 7). TEXT is the whole file.
feiyi_wf_rules() {
	local name=$1 text=$2 l ind n_cron=0 in_sched=0 in_perm=0 n_top=0 top="" perms="" pre="" in_pre=1 step="" has_step=0 want
	local -a steps=()
	local jif="" jto="" pos_b pos_r pos_p
	while IFS= read -r l; do
		[[ $l =~ ^[[:space:]]*# ]] && continue
		[[ $l =~ ^[[:space:]]*$ ]] && continue
		ind=${l%%[! ]*}
		if ((${#ind} == 0)); then
			in_sched=0
			in_perm=0
			if [[ $l =~ ^permissions:[[:space:]]*(.*)$ ]]; then
				((n_top++))
				top=${BASH_REMATCH[1]}
				top=${top%"${top##*[![:space:]]}"}
				[[ $top == '{}' ]] || add "$name" fv-perms "workflow-level permissions must be exactly: permissions: {} (the write scopes sit on the job)"
			fi
		elif ((${#ind} == 4)); then
			in_perm=0
			if [[ $l =~ ^\ \ \ \ permissions:[[:space:]]*(.*)$ ]]; then
				if [[ -z ${BASH_REMATCH[1]} ]]; then in_perm=1; else add "$name" fv-perms "job permissions must be a block of exactly contents, pull-requests and actions write"; fi
			fi
		elif ((in_perm && ${#ind} == 6)); then
			l=${l#"$ind"}
			perms+=$l$'\n'
		fi
		[[ $l =~ ^[[:space:]]*schedule:[[:space:]]*$ ]] && in_sched=1
		if ((in_sched)) && [[ $l =~ $re_cron ]]; then
			((n_cron++))
			cron_is_daily "${BASH_REMATCH[1]}" || add "$name" fv-cron "the cron must be daily, at a fixed hour and a minute that is not round (not 0 and not a multiple of 5)"
		fi
		[[ $l =~ ^\ \ \ \ if:[[:space:]]+(.*)$ ]] && jif=${BASH_REMATCH[1]}
		[[ $l =~ ^\ \ \ \ timeout-minutes:[[:space:]]*(.*)$ ]] && jto=${BASH_REMATCH[1]%%[[:space:]]#*}
		[[ $l =~ (^|[^A-Za-z0-9_-])pull_request[A-Za-z_]*([^A-Za-z0-9_]|$) ]] && add "$name" fv-trigger "the checker has no pull_request trigger"
		[[ $l =~ ^[[:space:]]*environment: ]] && add "$name" fv-env "the checker uses no environment:"
		[[ $l =~ ^[[:space:]]*container: ]] && add "$name" fv-container "job check runs without a container (it needs curl, gh, git, gpg, jq)"
		[[ $l =~ ^\ \ \ \ \ \ \ \ permissions: ]] && add "$name" fv-perms "permissions are set on the job, not on a step"
		if [[ $l =~ ^\ \ \ \ \ \ -\  ]]; then
			((has_step)) && steps+=("$step")
			has_step=1
			in_pre=0
			step=""
		fi
		if ((in_pre)); then pre+=$l$'\n'; else step+=$l$'\n'; fi
	done <<<"$text"
	((has_step)) && steps+=("$step")
	((n_cron == 1)) || add "$name" fv-cron "the workflow needs exactly one cron under schedule:"
	((n_top == 1)) || add "$name" fv-perms "the workflow needs one top-level permissions: {}"
	any_line '^[[:space:]]+workflow_dispatch:' "$text" || add "$name" fv-trigger "the checker needs a workflow_dispatch trigger (AC-022)"
	for l in "contents: write" "pull-requests: write" "actions: write"; do
		[[ $'\n'${perms%%$'\n'}$'\n' == *$'\n'"$l"$'\n'* ]] || add "$name" fv-perms "permissions must include $l"
	done
	local n_perm=0 p
	while IFS= read -r p; do [[ -n $p ]] && ((n_perm++)); done <<<"$perms"
	((n_perm == 3)) || add "$name" fv-perms "permissions must be exactly the three write scopes, found $n_perm entries"
	unwrap_expr "$jif"
	[[ $REPLY == "github.ref == 'refs/heads/main'" ]] || add "$name" fv-if "job check needs exactly: if: github.ref == 'refs/heads/main'"
	if [[ ! $jto =~ ^[0-9]+$ ]] || ((10#$jto < 1 || 10#$jto > 20)); then
		add "$name" fv-timeout "job check needs timeout-minutes between 1 and 20"
	fi
	[[ $text == *'runs-on: ubuntu-24.04'* ]] || add "$name" fv-runner "job check needs runs-on: ubuntu-24.04"
	any_line '^[[:space:]]+check:[[:space:]]*$' "$text" || add "$name" fv-job "the workflow needs a job named check"
	[[ $text == *'fetch-depth: 1'* ]] || add "$name" fv-checkout "the checkout needs fetch-depth: 1"
	[[ $text == *'group: feiyi-versions'* && $text == *'cancel-in-progress: false'* ]] || add "$name" fv-concurrency "concurrency group feiyi-versions with cancel-in-progress: false"
	[[ $text == *'AUTOMERGE: ${{ vars.FEIYI_AUTOMERGE }}'* ]] || add "$name" fv-automerge "AUTOMERGE must come from vars.FEIYI_AUTOMERGE"
	[[ $pre == *GH_TOKEN* ]] && add "$name" fv-gh-token "GH_TOKEN is set on steps only, never on the workflow or the job"
	local s calls_gh
	for s in "${steps[@]}"; do
		calls_gh=0
		[[ $s == *'gh '* || $s == *scripts/ci/feiyi-backstop.sh* || $s == *scripts/ci/feiyi-resolve.sh* || $s == *scripts/ci/feiyi-propose.sh* ]] && calls_gh=1
		if [[ $s == *GH_TOKEN* ]]; then
			((calls_gh)) || add "$name" fv-gh-token "GH_TOKEN appears on a step that does not call gh"
			[[ $s =~ GH_TOKEN:[[:space:]]+\$\{\{[[:space:]]*github\.token[[:space:]]*\}\} ]] || add "$name" fv-gh-token "GH_TOKEN must be \${{ github.token }}"
		elif ((calls_gh)) && [[ $s == *scripts/ci/feiyi-* || $s == *'gh auth'* ]]; then
			add "$name" fv-gh-token "a step that calls gh or a checker script needs GH_TOKEN: \${{ github.token }} in its env:"
		fi
	done
	pos_of 'scripts/ci/feiyi-backstop.sh' "$text" && pos_b=$REPLY
	pos_of 'scripts/ci/feiyi-resolve.sh' "$text" && pos_r=$REPLY
	pos_of 'scripts/ci/feiyi-propose.sh' "$text" && pos_p=$REPLY
	((pos_b >= 0 && pos_r > pos_b && pos_p > pos_r)) || add "$name" fv-steps "the steps run feiyi-backstop.sh, then feiyi-resolve.sh, then feiyi-propose.sh, in that order"
}

# tv_wf_rules NAME TEXT: a daily update check, <image>-versions.yml (022 S3, 023 S2b, 024 P2). TEXT is the whole file.
tv_wf_rules() {
	local name=$1 l code="" on="" in_on=0 in_perm=0 perms="" p n n_perm_key=0 n_top=0 n_jobs=0 in_jobs=0 jif="" jto=""
	local img=${1##*/} at="43 4 * * *"
	img=${img%-versions.yml}
	[[ $img != honeygain ]] || at="29 5 * * *"
	[[ $img != packetstream ]] || at="11 5 * * *"
	while IFS= read -r l; do
		l=${l%$'\r'}
		[[ $l =~ ^[[:space:]]*(#.*)?$ ]] && continue
		code+=$l$'\n'
		if [[ $l != ' '* ]]; then
			in_on=0 in_jobs=0
			[[ $l == on: ]] && { in_on=1; continue; }
			[[ $l == jobs: ]] && in_jobs=1
		fi
		((in_on)) && on+=$l$'\n'
		((in_jobs)) && [[ $l =~ ^\ \ [^\ ] ]] && ((n_jobs++))
		if ((in_perm)); then
			if [[ $l == '      '* ]]; then perms+=${l#'      '}$'\n'; else in_perm=0; fi
		fi
		[[ $l == *permissions* ]] && ((n_perm_key++))
		[[ $l == 'permissions: {}' ]] && ((n_top++))
		[[ $l == '    permissions:' ]] && in_perm=1
		[[ $l =~ ^\ \ \ \ if:[[:space:]]+(.*)$ ]] && jif=${BASH_REMATCH[1]}
		[[ $l =~ ^\ \ \ \ timeout-minutes:[[:space:]]*(.*)$ ]] && jto=${BASH_REMATCH[1]}
		[[ $l =~ ^[[:space:]]*environment: ]] && add "$name" tv-env "no environment:"
		[[ $l =~ ^[[:space:]]*(container|services): ]] && add "$name" tv-container "job check runs on the bare hosted runner"
		[[ $l == *continue-on-error* ]] && add "$name" tv-continue "a failed bump must turn the run red"
	done <<<"$2"
	local cron="  schedule:"$'\n'"    - cron: '$at'"$'\n' disp="  workflow_dispatch:"$'\n'
	[[ $on == "$cron$disp" || $on == "$disp$cron" ]] || add "$name" tv-trigger "on: is exactly the cron '$at' and workflow_dispatch"
	((n_top == 1 && n_perm_key == 2)) || add "$name" tv-perms "permissions: {} on the workflow and one permissions: block on the job"
	n=0
	while IFS= read -r p; do
		[[ -n $p ]] || continue
		((n++))
		[[ $p == 'contents: read' || $p == 'actions: write' ]] || add "$name" tv-perms "unexpected job permission: $p"
	done <<<"$perms"
	for p in 'contents: read' 'actions: write'; do
		[[ $'\n'$perms == *$'\n'"$p"$'\n'* ]] || add "$name" tv-perms "job permissions must include $p"
	done
	((n == 2)) || add "$name" tv-perms "exactly two job permissions, found $n"
	((n_jobs == 1)) && [[ $code == *$'\n  check:\n'* ]] || add "$name" tv-job "one job, named check"
	unwrap_expr "$jif"
	[[ $REPLY == "github.ref == 'refs/heads/main'" ]] || add "$name" tv-if "job check needs exactly: if: github.ref == 'refs/heads/main'"
	[[ $jto == 20 ]] || add "$name" tv-timeout "job check needs timeout-minutes: 20"
	[[ $code == *$'\n    runs-on: ubuntu-24.04\n'* ]] || add "$name" tv-runner "job check needs runs-on: ubuntu-24.04"
	[[ $code == *"group: $img-versions"$'\n'* && $code == *'cancel-in-progress: false'* ]] ||
		add "$name" tv-concurrency "concurrency group $img-versions with cancel-in-progress: false"
	[[ $code == *secrets* ]] && add "$name" tv-secrets "the workflow holds no secret; the token is github.token"
	# what the script gets in production
	[[ $code == *'GH_TOKEN: ${{ github.token }}'* ]] || add "$name" tv-env-vars "the script step needs GH_TOKEN: \${{ github.token }}"
	[[ $code == *'REPO: ${{ github.repository }}'* ]] || add "$name" tv-env-vars "the script step needs REPO: \${{ github.repository }}"
	for p in 'git push' 'git commit' 'pr create' 'auth setup-git' tailscale-bump; do
		[[ $code != *"$p"* ]] || add "$name" tv-git-write "the daily check writes nothing to git: $p"
	done
	[[ $code == *"scripts/ci/image-update.sh $img"$'\n'* ]] || add "$name" tv-script "the job must run scripts/ci/image-update.sh $img"
	# 024 AC-046: only the PacketStream check turns red for a failed last build
	if [[ $img == packetstream ]]; then
		any_line "^          FAIL_ON_FAILED_BUILD: [\"']?1[\"']?\$" "$code" ||
			add "$name" tv-opt-in "the script step needs FAIL_ON_FAILED_BUILD: '1'"
	else
		[[ $code != *FAIL_ON_FAILED_BUILD* ]] || add "$name" tv-opt-in "only packetstream-versions.yml opts into FAIL_ON_FAILED_BUILD"
	fi
	for p in 'pr merge' '--auto' '/merge' mergePullRequest enablePullRequestAutoMerge io_gh_pr_merge_auto 'git merge'; do
		[[ $2 != *"$p"* ]] || add "$name" tv-merge "the bump workflow never merges: $p"
	done
}

# curl_rules NAME TEXT STRICT: every curl in a script carries the six hardening flags (FR-007, L-1, invariant 10). STRICT=1
# (the feiyi scripts) also limits an Authorization header to the anonymous registry pull token. A curl command is
# one that starts a command (line start, after | ; & $( or a backtick, optionally behind "command ").
curl_rules() {
	local name=$1 text=$2 strict=${3:-0} l f n=0
	local re_cmd='(^|[|;&`{]|\$\(|[[:space:]](then|do|else))[[:space:]]*(command[[:space:]]+)?curl[[:space:]]'
	df_lines "$text"
	for l in "${LINES[@]}"; do
		[[ $l =~ $re_cmd ]] || {
			if ((strict)) && [[ $l == *Authorization* && $l != *registry-1.docker.io* ]]; then
				add "$name" curl-auth "an Authorization header may only travel to registry-1.docker.io (the anonymous pull token); GitHub goes through gh"
			fi
			continue
		}
		((n++))
		l=${l//\'/}
		l=${l//\"/}
		for f in '--proto =https' '--proto-redir =https' '--max-redirs ' '--fail' '--max-time ' '--max-filesize '; do
			[[ $l == *"$f"* ]] || add "$name" curl-flags "a curl command lacks ${f% }"
		done
		[[ $l =~ (^|[[:space:]])(-k|--insecure)([[:space:]]|$) ]] && add "$name" curl-flags "curl must not use -k or --insecure"
		if ((strict)) && [[ $l == *Authorization* && $l != *registry-1.docker.io* ]]; then
			add "$name" curl-auth "an Authorization header may only travel to registry-1.docker.io (the anonymous pull token); GitHub goes through gh"
		fi
		[[ $l =~ \|[[:space:]]*(ba|z)?sh([[:space:]]|$) ]] && add "$name" curl-flags "curl output must not be piped to a shell"
	done
	return 0
}

# feiyi_pins_rules NAME ENVTEXT TAGSTEXT: FR-002 and FR-004 for the real files (the checker re-checks them with feiyi-pins.sh).
feiyi_pins_rules() {
	local name=$1 envt=$2 tagt=$3 l i=0 key val
	local -a keys=(CLAUDE_CODE_VERSION CLAUDE_CODE_SHA256 CODEX_VERSION CODEX_SHA256 FEIYI_SHA256)
	local -A got=()
	[[ $envt == *$'\r'* ]] && add "$name" feiyi-pins "versions.env must use LF line ends"
	[[ -n $envt && $envt == *$'\n' ]] || add "$name" feiyi-pins "versions.env needs a final newline"
	while IFS= read -r l; do
		[[ -z $l ]] && continue
		if ((i >= 5)); then
			add "$name" feiyi-pins "versions.env holds more than the five keys"
			break
		fi
		key=${l%%=*}
		val=${l#*=}
		[[ $key == "${keys[$i]}" ]] || add "$name" feiyi-pins "line $((i + 1)) of versions.env must be ${keys[$i]}"
		case $key in
		*_VERSION) [[ $val =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || add "$name" feiyi-pins "$key must be x.y.z" ;;
		*) [[ $val =~ ^[0-9a-f]{64}$ ]] || add "$name" feiyi-pins "$key must be 64 lowercase hex digits" ;;
		esac
		[[ -z ${got[$key]:-} ]] || add "$name" feiyi-pins "duplicate key $key"
		got[$key]=1
		((i++))
	done <<<"$envt"
	((i == 5)) || add "$name" feiyi-pins "versions.env must hold exactly five keys, found $i"
	[[ $tagt == *$'\r'* ]] && add "$name" feiyi-tags "tags must use LF line ends"
	[[ -n $tagt && $tagt == *$'\n' ]] || add "$name" feiyi-tags "tags needs a final newline"
	local -a seen_t=()
	local n_t=0 t2
	while IFS= read -r l; do
		((n_t++))
		[[ $l =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || add "$name" feiyi-tags "tags line $n_t is not a valid tag"
		shopt -s nocasematch
		[[ $l == sha-* || $l == smoke ]] && add "$name" feiyi-tags "tags line $n_t is reserved (sha- prefix or smoke)"
		shopt -u nocasematch
		for t2 in "${seen_t[@]}"; do [[ $t2 == "$l" ]] && add "$name" feiyi-tags "tags line $n_t is a duplicate"; done
		seen_t+=("$l")
	done <<<"${tagt%$'\n'}"
	((n_t >= 1 && n_t <= 5)) || add "$name" feiyi-tags "tags holds 1 to 5 lines, found $n_t"
}

# feiyi_dockerfile_rules NAME TEXT: FR-003, D6, AC-001, AC-005.
feiyi_dockerfile_rules() {
	local name=$1 text=$2 l k n_add=0 first url host
	local -a keys=(CLAUDE_CODE_VERSION CLAUDE_CODE_SHA256 CODEX_VERSION CODEX_SHA256 FEIYI_SHA256)
	first=${text%%$'\n'*}
	[[ $first == '# syntax='* ]] && add "$name" feiyi-df-syntax "no # syntax= line: the runner's BuildKit decides"
	[[ $text == *versions.env* ]] && add "$name" feiyi-df-source "the Dockerfile must not read versions.env: the pins arrive as build arguments"
	df_lines "$text"
	local has_from=0 has_disable=0
	for l in "${LINES[@]}"; do
		if [[ $l =~ ^[Ff][Rr][Oo][Mm][[:space:]]+(.*)$ ]]; then
			has_from=1
			[[ ${BASH_REMATCH[1]} =~ ^alpine:3\.[0-9]+([[:space:]]|$) ]] || add "$name" feiyi-df-from "FROM must be alpine:3.<n> written out (Dependabot bumps it), no variable in a FROM line"
		fi
		if [[ $l =~ (curl|wget)[^|]*\|[[:space:]]*(ba|z|da)?sh([[:space:]]|$) ]]; then
			add "$name" feiyi-df-pipe "a remote script must not be piped to a shell"
		fi
		if [[ $l =~ ^[Aa][Dd][Dd][[:space:]] ]]; then
			((n_add++))
			if [[ $l == *http* ]]; then
				[[ $l =~ --checksum=sha256:[^[:space:]]+ ]] || add "$name" feiyi-df-checksum "every downloaded ADD needs --checksum=sha256:"
				url=${l##*[[:space:]]https://}
				[[ $l == *' https://'* ]] || add "$name" feiyi-df-https "downloads use https:// only"
				host=${url%%/*}
				[[ $host != *'$'* && -n $host ]] || add "$name" feiyi-df-host "the download host must be written out, no variable in it"
				[[ $l == *claude* || $l == *feiyi* ]] && { [[ $l == *--chmod=755* ]] || add "$name" feiyi-df-chmod "the feiyi and Claude ADD lines need --chmod=755"; }
			fi
		fi
		[[ $l =~ ^[Ee][Nn][Vv][[:space:]]+DISABLE_UPDATES=1([[:space:]]|$) ]] && has_disable=1
		if [[ $l =~ ^[Rr][Uu][Nn][[:space:]] ]]; then
			local rest=$l pre q
			while [[ $rest =~ \$\{[A-Za-z_] ]]; do
				pre=${rest%%'${'*}
				q=${pre//[^\"]/}
				((${#q} % 2 == 1)) || add "$name" feiyi-df-quote 'every ${X} in a RUN line must sit inside double quotes'
				rest=${rest#*'${'}
			done
		fi
		for k in "${keys[@]}"; do
			[[ $l =~ ^[Aa][Rr][Gg][[:space:]]+$k= ]] && add "$name" feiyi-df-default "ARG $k must have no default (an unset pin makes the build fail)"
		done
	done
	((has_from)) || add "$name" feiyi-df-from "the Dockerfile needs a FROM line"
	((has_disable)) || add "$name" feiyi-df-env "the Dockerfile needs ENV DISABLE_UPDATES=1"
	for k in "${keys[@]}"; do
		any_line "^[Aa][Rr][Gg][[:space:]]+$k\$" "$text" || add "$name" feiyi-df-arg "the Dockerfile needs a bare ARG $k"
		[[ $text == *'${'$k'}'* || $text == *'$'$k* ]] || add "$name" feiyi-df-arg "the Dockerfile never uses $k"
	done
	((n_add >= 3)) || add "$name" feiyi-df-checksum "expected the downloads of Codex, the feiyi binary and Claude Code as ADD lines"
}

# feiyi_smoke_rules NAME TEXT: FR-005, D7, AC-002.
feiyi_smoke_rules() {
	local name=$1 text=$2 l n_run=0
	df_lines "$text"
	for l in "${LINES[@]}"; do
		if [[ $l =~ (^|[^A-Za-z0-9_-])docker[[:space:]]+run([[:space:]]|$) ]]; then
			((n_run++))
			[[ $l == *'--network none'* ]] || add "$name" feiyi-smoke-net "every docker run needs --network none"
			[[ $l == *'--entrypoint'* ]] || add "$name" feiyi-smoke-entry "every docker run needs --entrypoint (the entrypoint is bypassed)"
			[[ $l == *'--rm'* && $l == *'--read-only'* ]] || add "$name" feiyi-smoke-run "every docker run needs --rm and --read-only"
			[[ $l =~ (^|[[:space:]])(-e|--env|--env-file|-v|--volume|--privileged)([[:space:]=]|$) || $l == *docker.sock* ]] &&
				add "$name" feiyi-smoke-cred "smoke runs with no credential, no mount and no extra privilege"
		fi
		if [[ $l == *bin/feiyi* && $l != *--help* && $l != *sha256sum* && $l != *'test -x'* ]]; then
			add "$name" feiyi-smoke-run "feiyi may be run with --help only (it would start a daemon)"
		fi
	done
	((n_run >= 1)) || add "$name" feiyi-smoke-run "smoke.sh must docker run the image"
	[[ $text == *'test -x'* && $text == *claude* ]] || add "$name" feiyi-smoke-claude "smoke must test -x the claude binary"
	[[ $text == *'--version'* && $text == *sha256sum* && $text == *'--help'* && $text == *'sh -n'* ]] || add "$name" feiyi-smoke-text "smoke checks both --version outputs, the feiyi sha256sum, feiyi --help and sh -n of the scripts"
}

# --- the apply jobs of ci.yml (022 S5, 023 S3), bare hosted jobs -------------------------------------------
# opi_apply_rules NAME JOBTEXT PERM_READ PERM_OTHER IMAGE IF TIMEOUT JOB: the real apply of a scripts/opi script
# (022 AC-031, 023 AC-036). It needs systemd and a Docker daemon, so it has no container; it holds no secret.
opi_apply_rules() {
	local name=$1 text=$2 j=$8
	[[ -n $3 && -z $4 ]] || add "$name" opi-perms "the $j job needs permissions: contents: read and nothing else"
	[[ -z $5 && $text != *container:* ]] || add "$name" opi-container "the $j job runs on the bare hosted runner with no container:"
	[[ -z $6 ]] || add "$name" opi-if "the $j job has no job-level if:, tests never skip"
	[[ $7 == 20 ]] || add "$name" opi-timeout "the $j job needs timeout-minutes: 20"
	any_line '^    runs-on: ubuntu-24\.04[[:space:]]*$' "$text" || add "$name" opi-runner "the $j job needs runs-on: ubuntu-24.04"
	[[ $text == *environment:* ]] && add "$name" opi-env "the $j job uses no environment:"
	[[ $text == *GH_TOKEN* || $text == *github.token* ]] && add "$name" opi-token "the $j job holds no token"
	[[ $text == *continue-on-error* ]] && add "$name" opi-continue "a failed scenario must fail the job"
	any_line '^ +(- )?(run: )?sudo --preserve-env=GITHUB_ACTIONS bash tests/integration/'"$j"'\.sh[[:space:]]*$' "$text" ||
		add "$name" opi-run "the $j job must run: sudo --preserve-env=GITHUB_ACTIONS bash tests/integration/$j.sh"
}

# --- 022 S6: the dispatch-only workflow opi-tailscale.yml, which deploys to the Orange Pi ---------------------
# ots_rules NAME TEXT: who can start it, and what the step that reaches the Pi is launched with (022 AC-017,
# AC-023, AC-030; 023 AC-028). opi-honeygain.yml is held to the same rules under the tag ohg, with its own keys and
# time limit, and opi-packetstream.yml under ops, which also takes the digest input. What the run: blocks do is
# tested in tests/opi-tailscale.sh, tests/opi-honeygain.sh and tests/opi-packetstream.sh.
ots_rules() {
	local name=$1 text=$2 l on="" first="" v want_on want_if keys
	local in_on=0 in_steps=0 items=0 jobs_seen=0 in_jobs=0 p=ots minutes=45
	want_on=$'on:\n  workflow_dispatch:\n    inputs:\n      mode:\n        type: choice\n        default: check\n        options:\n          - check\n          - apply\n'
	want_if="    if: github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && github.actor == github.repository_owner && github.triggering_actor == github.repository_owner"
	keys='          DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP? OPI_TS_ROUTES? OPI_TS_HOSTNAME? OPI_TS_TAILSCALED_EXTRA_ARGS? OPI_TS_EXIT_NODE? OPI_TS_PORT? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"'
	if [[ $name == "$ohg_wf_path" ]]; then
		p=ohg minutes=20
		want_on+=$'          - rollback\n'
		keys='          DILU_KEYS: "HONEYGAIN_EMAIL HONEYGAIN_PASSWORD HONEYGAIN_DEVICE? TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_HOSTNAME? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_PORT? OPI_SSH_HOST_KEY?"'
	fi
	if [[ $name == "$ops_wf_path" ]]; then
		p=ops minutes=20
		want_on+=$'      digest:\n        type: string\n'
		keys='          DILU_KEYS: "PACKETSTREAM_CID PACKETSTREAM_DEVICE? TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_HOSTNAME? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_PORT? OPI_SSH_HOST_KEY?"'
		[[ $'\n'$text == *$'\n          OPI_DIGEST: ${{ inputs.digest }}\n'* ]] ||
			add "$name" ops-launch "the digest input reaches the script as OPI_DIGEST, through env:"
	fi
	while IFS= read -r l; do
		[[ ! $l =~ ^[[:space:]]*(#.*)?$ ]] || continue
		if [[ $l != ' '* ]]; then
			in_on=0 in_jobs=0 in_steps=0
			[[ ! $l =~ ^[\"\']?(on|true)[\"\']?[[:space:]]*: ]] || in_on=1
			[[ $l != 'jobs:' ]] || in_jobs=1
		fi
		((!in_on)) || [[ $l == '        description:'* ]] || on+=$l$'\n'
		((!in_jobs)) || [[ ! $l =~ ^\ \ [^\ ] ]] || ((++jobs_seen))
		if [[ $l == '    steps:' ]]; then
			in_steps=1
			continue
		fi
		((in_steps)) && [[ $l == '      - '* ]] && ((++items))
		((in_steps && items == 1)) && first+=$l$'\n'
	done <<<"$text"
	[[ $on == "$want_on" ]] ||
		add "$name" "$p-trigger" "the only trigger is workflow_dispatch with the one choice input mode: check (default), apply and, for ohg, rollback"
	((jobs_seen == 1)) || add "$name" "$p-job" "one job only"
	[[ $'\n'$text == *$'\n'"$want_if"$'\n'* ]] ||
		add "$name" "$p-if" "the job needs exactly: ${want_if#    }"
	v=$'\n'$text
	v=${v/$'\n'"$want_if"$'\n'/$'\n'}
	[[ $v != *$'\n    if:'* ]] || add "$name" "$p-if" "one job-level if: only"
	for v in github.ref github.event_name github.actor github.triggering_actor github.repository_owner; do
		[[ $first == *": \${{ $v }}"$'\n'* ]] || add "$name" "$p-guard" "the first step tests $v from its env:"
	done
	[[ $first == *'refs/heads/main'* && $first == *'workflow_dispatch'* && $first == *'run: '* && $first == *'shell: bash '* &&
		$first != *'uses:'* ]] ||
		add "$name" "$p-guard" "the first step is a bash run: that tests the ref and the event (the image has no sh)"
	[[ $'\n'$first != *$'\n      - if:'* && $'\n'$first != *$'\n        if:'* && $first != *continue-on-error* ]] ||
		add "$name" "$p-guard" "the first step has no if: and no continue-on-error:"
	[[ $text != *continue-on-error* ]] || add "$name" "$p-continue" "no step may fail and go on"
	for v in "    timeout-minutes: $minutes" '      group: opi-health' '      cancel-in-progress: false' \
		'      options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun' \
		'        shell: dilu-env bash --noprofile --norc -euo pipefail {0}' '          DILU_TAILNET: "1"' \
		'          DILU_TAILNET_PASS_KEY: "1"' "$keys" '          OPI_MODE: ${{ inputs.mode }}' '        if: always()'; do
		[[ $'\n'$text == *$'\n'"$v"$'\n'* ]] || add "$name" "$p-launch" "missing the line: $v"
	done
}

# ohg_resolve_rules NAME TEXT: the image is what current names at run time, so no version or digest of it is
# written into the workflow (023 AC-034, S2a).
ohg_resolve_rules() {
	[[ $2 == *sudtanj/honeygain* && $2 == */manifests/current* ]] ||
		add "$1" ohg-resolve "the step must read the manifest of sudtanj/honeygain:current"
	[[ ! $2 =~ sudtanj/honeygain(:[0-9]|@sha256:[0-9a-f]) && $2 != *honeygain.image* ]] ||
		add "$1" ohg-resolve "no pinned Honeygain version, digest or pin file in the workflow"
}

# ops_resolve_rules NAME TEXT: current or the digest input, read at run time from sudtanj/packetstream only.
ops_resolve_rules() {
	[[ $2 == *sudtanj/packetstream* && $2 == */manifests/* && $2 == *current* ]] ||
		add "$1" ops-resolve "the step must read a manifest of sudtanj/packetstream, current by default"
	[[ ! $2 =~ sudtanj/packetstream(:[0-9]|@sha256:[0-9a-f]) && $2 != *packetstream.image* &&
		! $2 =~ sudtanj/(honeygain|tailscale) ]] ||
		add "$1" ops-resolve "no pinned version, digest, pin file or other image in the workflow"
}

# --- spec 021: only the reviewed opi-health workflow may join the tailnet ------------------------------------
# check_tailnet_name PATH TEXT: no other file may name the tailnet switch or its token, in any case.
check_tailnet_name() {
	[[ $1 == "$opi_wf_path" || $1 == "$ots_wf_path" || $1 == "$ohg_wf_path" || $1 == "$ops_wf_path" ]] && return
	local text=${2,,} w
	for w in dilu_tailnet tailnet_bws_access_token; do
		[[ $text == *"$w"* ]] && add "$1" tailnet-name "only $opi_wf_path, $ots_wf_path, $ohg_wf_path and $ops_wf_path may name ${w^^}"
	done
}
# check_yaml_escapes PATH TEXT: on every line, no \x, \u or \U escape and no trailing \ continuation,
# either of which can spell a banned name the text checks do not see; no character YAML reads as a line break
# but this script does not; no explicit ? key. Block scalars and comment lines are read too: a line parser
# cannot tell a real block header or comment from the inside of a multi-line quoted scalar.
check_yaml_escapes() {
	local l n=0
	while IFS= read -r l || [[ -n $l ]]; do
		((n++))
		l=${l%$'\r'}
		[[ $l == *$'\r'* || $l == *$'\xc2\x85'* || $l == *$'\xe2\x80\xa8'* || $l == *$'\xe2\x80\xa9'* ]] &&
			add "$1:$n" yaml "no CR inside a line and no U+0085, U+2028 or U+2029"
		[[ $l =~ $re_explicit_key ]] && add "$1:$n" yaml "explicit ? keys are not readable by this check"
		[[ $l =~ $re_yaml_escape ]] && add "$1:$n" yaml-escape "write it out: no \\x, \\u or \\U escape and no trailing \\"
	done <<<"$2"
}
# walk_tailnet DIR...: check_tailnet_name on every file below each DIR, hidden ones included, and
# check_yaml_escapes on the YAML ones. A symlink fails: what it points to is not walked.
walk_tailnet() {
	local d p
	for d; do
		for p in "$d" "$d"/* "$d"/.[!.]* "$d"/..?*; do
			if [[ -L $p ]]; then
				add "$p" tailnet-symlink "no symlinks under .github, scripts or actions"
			elif [[ $p == "$d" ]]; then
				continue
			elif [[ -d $p ]]; then
				walk_tailnet "$p"
			elif [[ -f $p ]]; then
				read_exact "$p"
				check_tailnet_name "$p" "$REPLY"
				[[ $p != *.yml && $p != *.yaml ]] || check_yaml_escapes "$p" "$REPLY"
			fi
		done
	done
}
# read_exact PATH: REPLY is the whole file; $(<file) would drop its trailing newlines.
read_exact() {
	local -a parts=()
	mapfile -d '' parts <"$1"
	printf -v REPLY '%s' "${parts[@]}"
}
# check_golden WORKFLOW GOLDEN HAVE_WORKFLOW HAVE_GOLDEN: the two texts must match, except for the SHA and
# version of the first checkout, which Dependabot bumps in the workflow only. The fifth and sixth arguments name
# the two files in the message.
check_golden() {
	local wfp=${5:-$opi_wf_path} goldp=${6:-$opi_golden}
	local wf=$1 gold=$2 re='actions/checkout@[0-9a-f]{40} # v[0-9]+(\.[0-9]+)*'
	(($3)) || return 0
	if ((!$4)); then
		add "$wfp" golden "$goldp does not exist"
		return
	fi
	[[ $wf =~ $re ]] && wf=${wf/"${BASH_REMATCH[0]}"/CHECKOUT}
	[[ $gold =~ $re ]] && gold=${gold/"${BASH_REMATCH[0]}"/CHECKOUT}
	[[ $wf == "$gold" ]] || add "$wfp" golden "differs from $goldp; change both in one reviewed pull request"
}
# check_golden_files WORKFLOW_PATH GOLDEN_PATH
check_golden_files() {
	local wf="" gold="" have_wf=0 have_gold=0
	if [[ -f $1 ]]; then
		read_exact "$1"
		wf=$REPLY have_wf=1
	fi
	if [[ -f $2 ]]; then
		read_exact "$2"
		gold=$REPLY have_gold=1
	fi
	check_golden "$wf" "$gold" "$have_wf" "$have_gold" "$1" "$2"
}
# check_golden_script SCRIPT GOLDEN: the script sent to the device matches its golden copy byte for byte.
check_golden_script() {
	local script
	[[ -f $1 ]] || return 0
	if [[ ! -f $2 ]]; then
		add "$1" golden-script "$2 does not exist"
		return
	fi
	# read_exact drops NUL bytes; read -d '' succeeds only when it finds one
	for script in "$1" "$2"; do
		IFS= read -r -d '' <"$script" && add "$1" golden-script "$script holds a NUL byte"
	done
	read_exact "$1"
	script=$REPLY
	read_exact "$2"
	[[ $script == "$REPLY" ]] || add "$1" golden-script "differs from $2; change both in one reviewed pull request"
}

# scan_workflow NAME: reads a workflow on stdin and appends findings to msgs and dilu digests to
# dilu_digests.
scan_workflow() {
	local name=$1 line n=0 lead indent rest key v
	local in_jobs=0 job_ind=-1 job="" jkey=-1
	local blk=-1 in_blk=0 blk_run=0
	local cur_shell=0 in_perm=0 in_steps=0 step_ind=-1 steps_n=0
	local -A runs=() image=() seen=()
	local -A f_env=() f_if=() f_needs=() f_timeout=() f_conc=() f_cancel_false=() f_cancel_true=()
	local -A f_tokens=() f_group=() f_line=() f_perm_read=() f_perm_other=()
	local -A f_steps=() f_step1_checkout=() f_dilu_step=()
	local -A f_self=() f_ckbad=() f_stext=() f_dr=()
	local top_key="" conc_group="" conc_cancel=""
	local is_img=0 in_on=0 on_ind=-1 on_key="" in_branches=0 wf_pr=0 wf_dispatch=0
	local push_main=0 push_other=0 n_cron=0 cron_bad=0 in_ck=0 ck_ok=0 in_runs_on=0
	local step_uses="" cron skip
	local secret_re='secrets\.(BWS_ACCESS_TOKEN)([^A-Za-z0-9_]|$)'
	# 007: is_fv is the checker workflow, is_ci the ci workflow, pr_paths and push_paths the paths: filters
	local is_tv=0 is_fv=0 is_ci=0 pr_paths=0 push_paths=0 push_inputs=0 vline fulltext=""
	[[ $name == "$image_workflow" ]] && is_img=1
	[[ $name == "$feiyi_workflow" ]] && is_fv=1
	[[ $name == @("$tailscale_workflow"|"$honeygain_versions_workflow"|"$packetstream_versions_workflow") ]] && is_tv=1
	[[ $name == "$ci_workflow" ]] && is_ci=1
	# ck_flush: closes the checkout step being read; one without persist-credentials: false is bad.
	ck_flush() {
		((in_ck && !ck_ok)) && f_ckbad[$job]=1
		in_ck=0
	}

	while IFS= read -r line || [[ -n $line ]]; do
		((n++))
		line=${line%$'\r'}
		fulltext+=$line$'\n'
		[[ $line =~ ^[[:space:]]*$ ]] && continue
		lead=${line%%[! ]*}
		indent=${#lead}
		in_blk=0
		if ((blk >= 0)); then
			if ((indent > blk)); then in_blk=1; else blk=-1; blk_run=0; fi
		fi
		[[ $name == "$opi_wf_path" && $line == *cd825a668a96* ]] &&
			add "$name:$n" old-image "this dilu-runner digest predates the tailnet join"
		[[ $name == @("$ots_wf_path"|"$ohg_wf_path"|"$ops_wf_path") && $line =~ $re_ots_old ]] &&
			add "$name:$n" old-image "this dilu-runner digest predates the OAuth pass-through"
		# a # line is content inside a block scalar, and may be the tail of a multi-line quoted string
		skip=0
		if [[ $line =~ ^[[:space:]]*# ]] && ((!in_blk)); then
			[[ $line == *[\"\']* && ${line,,} =~ (environment|secrets|uses) ]] || skip=1
		fi

		# GitHub expands ${{ }} on a # line of a quoted string too, so this runs before the skip
		if ((!skip)) || [[ $line == *'${{'* ]]; then
			rest=$line
			while [[ $rest =~ $secret_re ]]; do
				rest=${rest/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[2]}"}
			done
			# check_tsu requires inherit in the weekly caller
			[[ $name == "$tsu_path" && $rest =~ $re_inherit ]] && rest=""
			[[ ${rest,,} =~ $re_secrets_word ]] &&
				add "$name:$n" secrets "only secrets.BWS_ACCESS_TOKEN may be read"
		fi
		((skip)) && continue

		# text rules, inside block scalars too
		# 023: QEMU runs only where the closed Honeygain binary is built
		[[ $line == *setup-qemu-action* ]] && ((!is_img)) &&
			add "$name:$n" qemu-job "only jobs build-honeygain and build-packetstream of $image_workflow may set up QEMU"
		# the deploy script runs as root on the Pi: only the deploy workflow and its CI test may name it
		if [[ $line == *scripts/opi/tailscale.sh* && $name != "$ots_wf_path" ]] && ! { ((is_ci)) && [[ $job == opi-apply ]]; }; then
			add "$name:$n" ots-script "only $ots_wf_path and the opi-apply job may name scripts/opi/tailscale.sh"
		fi
		if [[ $line == *scripts/opi/@(honeygain|earn-net).sh* && $name != "$ohg_wf_path" && $name != "$ops_wf_path" ]] &&
			! { ((is_ci)) && [[ $job == @(honeygain-apply|packetstream-apply) ]]; }; then
			add "$name:$n" ohg-script "only the two earn-app workflows and apply jobs may name scripts/opi/honeygain.sh and earn-net.sh"
		fi
		if [[ $line == *scripts/opi/packetstream.sh* && $name != "$ops_wf_path" ]] && ! { ((is_ci)) && [[ $job == packetstream-apply ]]; }; then
			add "$name:$n" ops-script "only $ops_wf_path and the packetstream-apply job may name scripts/opi/packetstream.sh"
		fi
		if [[ $name == "$ots_wf_path" ]] && { ((in_blk && blk_run)) || [[ $line =~ $re_run_inline ]]; }; then
			[[ $line == *'${{'* ]] && add "$name:$n" ots-run-expr "no \${{ }} inside a run: block; inputs.mode comes through env:"
		fi
		if [[ $name == "$ohg_wf_path" ]] && { ((in_blk && blk_run)) || [[ $line =~ $re_run_inline ]]; }; then
			[[ $line == *'${{'* ]] && add "$name:$n" ohg-run-expr "no \${{ }} inside a run: block; inputs.mode comes through env:"
		fi
		[[ $line == *id-token* ]] && add "$name:$n" id-token "no id-token permission is allowed"
		# 007 amendment: the checker workflow, and only it, reads the one repository variable FEIYI_AUTOMERGE
		vline=$line
		((is_fv)) && vline=${line//vars.FEIYI_AUTOMERGE/}
		[[ $vline =~ (^|[^A-Za-z0-9_.])vars\. ]] && add "$name:$n" vars "vars. is not allowed; settings live in Bitwarden (only $feiyi_workflow may read vars.FEIYI_AUTOMERGE)"
		if ((is_fv)) && [[ $line == *secrets.* ]]; then
			add "$name:$n" fv-secrets "$feiyi_workflow holds no secret at all; the token is github.token"
		fi
		if ((is_ci)) && [[ $job == scope ]]; then
			[[ $line == *secrets.* ]] && add "$name:$n" scope-secrets "the scope job reads no secrets. context"
			[[ $line == *GH_TOKEN* ]] && add "$name:$n" scope-token "the scope job has no GH_TOKEN"
		fi
		if [[ $name == "$ops_wf_path" ]] && { ((in_blk && blk_run)) || [[ $line =~ $re_run_inline ]]; }; then
			[[ $line == *'${{'* ]] && add "$name:$n" ops-run-expr "no \${{ }} inside a run: block; the inputs come through env:"
		fi
		if ((is_ci)) && [[ $job == @(opi-apply|honeygain-apply|packetstream-apply) ]]; then
			[[ ${line,,} =~ $re_secrets_word ]] && add "$name:$n" opi-secrets "the $job job reads no secret"
		fi
		[[ $line == *pull_request_target* ]] && add "$name:$n" pull-request-target "pull_request_target is not allowed"
		[[ $line == *pull_request_target* || $line == *workflow_run* ]] && add "$name:$n" wf-triggers "pull_request_target and workflow_run are not allowed in any workflow"
		shopt -s nocasematch
		if [[ $line =~ $re_strict ]]; then add "$name:$n" host-key "host key checking must stay on"; fi
		shopt -u nocasematch
		if ((is_img)); then
			[[ $line == *cache-from* || $line == *cache-to* || $line == *type=gha* ]] &&
				add "$name:$n" cache "image jobs use no build cache"
			[[ $line == *dilu-env* || $line == *DILU_KEYS* ]] &&
				add "$name:$n" image-bitwarden "image jobs load no Bitwarden value through dilu-env; only the login script reads one"
		fi
		if [[ $line == *secrets.BWS_ACCESS_TOKEN* && -n $job ]]; then
			f_tokens[$job]=$((${f_tokens[$job]:-0} + 1))
			if [[ $job == vm-setup ]]; then
				if [[ ! $line =~ $re_token_line || $cur_shell != 1 ]]; then
					add "$name:$n" vm-token "in vm-setup BWS_ACCESS_TOKEN may only be an env: entry of the step whose shell: starts with dilu-env"
				fi
			fi
		fi
		if [[ $job == vm-setup ]]; then
			[[ $line == *upload-artifact* ]] && add "$name:$n" vm-artifact "vm-setup must not upload artifacts"
			[[ $line == *GITHUB_ENV* || $line == *GITHUB_PATH* || $line == *GITHUB_OUTPUT* ]] &&
				add "$name:$n" vm-github-file "vm-setup must not touch GITHUB_ENV, GITHUB_PATH or GITHUB_OUTPUT"
			if ((in_blk && blk_run)) || [[ $line =~ $re_run_inline ]]; then
				[[ $line == *'${{'* ]] && add "$name:$n" vm-run-expr "no \${{ }} inside a run: block of vm-setup"
				[[ $line =~ $re_unquoted_gcp ]] && add "$name:$n" vm-quote "Bitwarden values must reach the shell quoted"
			fi
		fi

		if ((is_img)) && { ((in_blk && blk_run)) || [[ $line =~ $re_run_inline ]]; }; then
			[[ $line == *'${{'* ]] && add "$name:$n" image-run-expr "no \${{ }} inside a run: block of the image workflow (FR-013)"
		fi
		if { ((in_blk && blk_run)) || [[ $line =~ $re_run_inline ]]; } && [[ $line == *'${{'* ]]; then
			((is_tv)) && add "$name:$n" tv-run-expr "no \${{ }} inside a run: block of the bump workflow"
			((is_fv)) && add "$name:$n" fv-run-expr "no \${{ }} inside a run: block of the checker workflow (FR-006)"
			((is_ci)) && [[ $job == scope ]] && add "$name:$n" scope-run-expr "no \${{ }} inside a run: block of the scope job"
		fi
		# environment: and uses: run before the block skip: a block header can be faked inside a quoted scalar
		# environment: only these exact forms, so no spelling can name another environment
		if [[ ${line,,} == *environment* ]]; then
			v=${line#"$lead"}
			v=${v%%[[:space:]]#*}
			v=${v%"${v##*[![:space:]]}"}
			[[ $v == 'environment: vm' || $v == 'environment: docker-hub' ]] ||
				add "$name:$n" tailnet-env "write environment: vm or docker-hub"
		fi

		# a local action is code no rule here reads, and a value on another line is not read either
		if [[ $line =~ $re_uses_key && ! $line =~ $re_uses_pinned && ! $line =~ $re_uses_call ]]; then
			add "$name:$n" local-uses "write uses: owner/repo@<40 hex> on one line; no local action (uses: ./)"
		fi

		if ((in_blk)); then
			[[ -n $job && ! $line =~ ^[[:space:]]*# ]] && f_stext[$job:$steps_n]+=$line$'\n'
			continue
		fi

		# YAML forms the parser cannot read: fail closed
		[[ $line =~ $re_merge ]] && add "$name:$n" yaml "merge key <<: is not readable by this check"
		[[ $line =~ $re_anchor ]] && add "$name:$n" yaml "YAML anchors are not readable by this check"
		[[ $line =~ $re_alias ]] && add "$name:$n" yaml "YAML aliases are not readable by this check"

		if [[ $line =~ $re_block ]]; then
			key=${BASH_REMATCH[2]}
			blk=$indent
			[[ ${BASH_REMATCH[1]} == -* ]] && blk=$((indent + 2))
			blk_run=0
			[[ $key == run ]] && blk_run=1
		fi

		# uses: pins
		if [[ $line =~ ^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]+(.*)$ ]]; then
			v=${BASH_REMATCH[2]}
			v=${v%%[[:space:]]#*}
			v=${v%"${v##*[![:space:]]}"}
			v=${v//[\"\']/}
			if [[ $v != ./* && ! $v =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$ ]]; then
				add "$name:$n" sha-pin "action ref must be pinned to a 40 character commit SHA"
			fi
		fi

		# the on: block: triggers, the push branches and the schedule
		if ((indent == 0)); then
			if [[ $line =~ ^(on|\"on\"|\'on\'|true): ]]; then
				in_on=1
				on_ind=-1
				on_key=""
			else
				in_on=0
			fi
		fi
		if ((in_on)); then
			[[ $line =~ $re_on_pr ]] && wf_pr=1
			[[ $line =~ $re_on_dispatch ]] && wf_dispatch=1
			if ((indent > 0)); then
				((on_ind < 0)) && on_ind=$indent
				if ((indent == on_ind)) && [[ $line =~ ^[[:space:]]*([a-z_]+):[[:space:]]*(.*)$ ]]; then
					on_key=${BASH_REMATCH[1]}
					in_branches=0
				elif [[ $on_key == push ]]; then
					if [[ $line =~ ^[[:space:]]*branches:[[:space:]]*(.*)$ ]]; then
						v=${BASH_REMATCH[1]}
						v=${v%%[[:space:]]#*}
						if [[ -z $v ]]; then
							in_branches=1
						elif [[ $v =~ ^\[[[:space:]]*main[[:space:]]*\]$ ]]; then
							push_main=1
						else
							push_other=1
						fi
					elif ((in_branches)) && [[ $line =~ ^[[:space:]]*-[[:space:]]+(.*)$ ]]; then
						v=${BASH_REMATCH[1]}
						v=${v%%[[:space:]]#*}
						[[ $v == main ]] && push_main=1 || push_other=1
					elif [[ $line =~ ^[[:space:]]*branches-ignore: ]]; then
						push_other=1
					else
						in_branches=0
					fi
				elif [[ $on_key == schedule && $line =~ $re_cron ]]; then
					((n_cron++))
					cron_is_weekly "${BASH_REMATCH[1]}" || cron_bad=1
				fi
				if ((indent > on_ind)) && [[ $line =~ ^[[:space:]]*paths(-ignore)?:(.*)$ ]]; then
					[[ $on_key == pull_request ]] && pr_paths=1
					if [[ $on_key == push ]]; then
						push_paths=1
						[[ ${BASH_REMATCH[2]} == *scripts/ci/image-inputs.sh* ]] && push_inputs=1
					fi
				fi
			fi
		fi

		# top-level keys
		if ((indent == 0)); then
			[[ $line =~ ^([A-Za-z_-]+): ]] && top_key=${BASH_REMATCH[1]}
			job=""
			in_jobs=0
			if [[ $line =~ ^jobs:[[:space:]]*(#.*)?$ ]]; then
				in_jobs=1
				job_ind=-1
			elif [[ $line =~ ^jobs: ]]; then
				add "$name:$n" yaml "jobs must be a block map; flow style is not readable by this check"
			fi
			continue
		fi
		if ((is_img)) && [[ $top_key == concurrency ]]; then
			[[ $line =~ ^[[:space:]]+group:[[:space:]]+(.*)$ ]] && conc_group=${BASH_REMATCH[1]}
			[[ $line =~ ^[[:space:]]+cancel-in-progress:[[:space:]]+(.*)$ ]] && conc_cancel=${BASH_REMATCH[1]}
		fi
		((in_jobs)) || continue

		if ((job_ind < 0)); then
			job_ind=$indent
		fi
		if ((indent == job_ind)); then
			if [[ $line =~ ^[[:space:]]*([A-Za-z0-9_-]+):[[:space:]]*(#.*)?$ ]]; then
				ck_flush
				job=${BASH_REMATCH[1]}
				in_runs_on=0
				step_uses=""
				jkey=-1
				cur_shell=0
				in_perm=0
				in_steps=0
				step_ind=-1
				steps_n=0
				if [[ -n ${seen[$job]:-} ]]; then add "$name:$n" yaml "job $job is defined twice"; fi
				seen[$job]=1
				f_line[$job]=$n
			else
				job=""
				add "$name:$n" yaml "job header is not a plain name: block; flow style and quoted names are not readable by this check"
			fi
			continue
		fi
		[[ -n $job ]] || continue
		((jkey < 0)) && jkey=$indent

		[[ $line =~ ^[[:space:]]*-[[:space:]] ]] && cur_shell=0
		[[ $line =~ $re_dilu_shell ]] && cur_shell=1
		if ((indent == jkey)); then
			in_steps=0
			[[ $line =~ ^[[:space:]]*steps:[[:space:]]*(#.*)?$ ]] && in_steps=1
		fi
		if ((in_steps && indent > jkey)) && [[ $line =~ ^[[:space:]]*-[[:space:]] ]]; then
			((step_ind < 0)) && step_ind=$indent
			if ((indent == step_ind)); then
				ck_flush
				step_uses=""
				((steps_n++))
				f_steps[$job]=$steps_n
				[[ $steps_n == 1 && $line =~ $re_checkout_step ]] && f_step1_checkout[$job]=1
			fi
		fi
		((cur_shell)) && f_dilu_step[$job]=$steps_n
		f_stext[$job:$steps_n]+=$line$'\n'
		if ((is_img)) && [[ $line =~ $re_dr ]]; then
			v=${BASH_REMATCH[1]}
			v=${v%%[[:space:]]#*}
			v=${v%"${v##*[![:space:]]}"}
			v=${v//[\"\']/}
			f_dr[$job]=$((${f_dr[$job]:-0} + 1))
			if [[ $v =~ $re_dilu ]]; then dilu_digests+=("${v##*@}"); else add "$name:$n" dilu-runner-pin "DILU_RUNNER must be a digest-pinned dilu-runner"; fi
		fi
		if [[ $line =~ ^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]+([^[:space:]]+) ]]; then
			step_uses=${BASH_REMATCH[2]}
			[[ $step_uses == actions/checkout@* ]] && { in_ck=1; ck_ok=0; }
		fi
		[[ $line =~ ^[[:space:]]*persist-credentials:[[:space:]]+false[[:space:]]*(#.*)?$ ]] && ((in_ck)) && ck_ok=1
		if ((in_runs_on)); then
			if ((indent > jkey)); then
				[[ $line == *self-hosted* ]] && f_self[$job]=1
			else
				in_runs_on=0
			fi
		fi
		if ((in_perm)); then
			if ((indent > jkey)); then
				if [[ $line =~ ^[[:space:]]*contents:[[:space:]]+read[[:space:]]*(#.*)?$ ]]; then
					f_perm_read[$job]=1
				else
					f_perm_other[$job]=1
				fi
			else
				in_perm=0
			fi
		fi
		# the reusable workflow call is a job key, never a step's
		if ((indent != jkey)) && [[ $line =~ $re_uses_call ]]; then
			add "$name:$n" local-uses "no step may use a local action (uses: ./)"
		fi
		if ((indent == jkey)); then
			if [[ $line =~ $re_job_uses ]]; then
				v=${BASH_REMATCH[1]}
				v=${v%%[[:space:]]#*}
				v=${v%"${v##*[![:space:]]}"}
				[[ $v == ./.github/workflows/gcp-vm-run.yml ]] ||
					add "$name:$n" job-uses "a job may call only ./.github/workflows/gcp-vm-run.yml"
			fi
			if [[ $line =~ ^[[:space:]]*permissions:[[:space:]]*(#.*)?$ ]]; then
				in_perm=1
			elif [[ $line =~ ^[[:space:]]*permissions: ]]; then
				f_perm_other[$job]=1
			fi
			case $line in
			*runs-on:*) runs[$job]=1 ;;
			esac
			if [[ $line =~ ^[[:space:]]*runs-on: ]]; then
				[[ $line == *self-hosted* ]] && f_self[$job]=1
				[[ $line =~ ^[[:space:]]*runs-on:[[:space:]]*(#.*)?$ ]] && in_runs_on=1
			fi
			[[ $line =~ ^[[:space:]]*environment:[[:space:]]+(.*)$ ]] && {
				v=${BASH_REMATCH[1]}
				v=${v%%[[:space:]]#*}
				v=${v%"${v##*[![:space:]]}"}
				f_env[$job]=$v
			}
			[[ $line =~ ^[[:space:]]*if:[[:space:]]+(.*)$ ]] && f_if[$job]=${BASH_REMATCH[1]}
			[[ $line =~ ^[[:space:]]*needs:[[:space:]]+(.*)$ ]] && f_needs[$job]=${BASH_REMATCH[1]}
			[[ $line =~ ^[[:space:]]*timeout-minutes:[[:space:]]*(.*)$ ]] && {
				v=${BASH_REMATCH[1]}
				v=${v%%[[:space:]]#*}
				f_timeout[$job]=$v
			}
			[[ $line =~ ^[[:space:]]*concurrency: ]] && f_conc[$job]=1
		fi
		[[ $line =~ ^[[:space:]]*group:[[:space:]]+[^[:space:]#] ]] && f_group[$job]=1
		if [[ $line =~ ^[[:space:]]*cancel-in-progress:[[:space:]]*(.*)$ ]]; then
			v=${BASH_REMATCH[1]}
			v=${v%%[[:space:]]#*}
			if [[ $v == false ]]; then f_cancel_false[$job]=1; else f_cancel_true[$job]=1; fi
		fi
		if ((!in_steps)) && [[ $line =~ ^[[:space:]]*image:[[:space:]]+(.*)$ ]]; then
			v=${BASH_REMATCH[1]}
			v=${v%%[[:space:]]#*}
			v=${v%"${v##*[![:space:]]}"}
			v=${v//[\"\']/}
			image[$job]=$v
		fi
	done

	ck_flush
	local j img_job jt k want_to
	for j in "${!seen[@]}"; do
		v=${image[$j]:-}
		img_job=0
		if [[ -n ${runs[$j]:-} && -z $v ]]; then
			if ((is_ci)) && [[ $j == scope ]]; then
				# 007 amendment D10: the job scope of ci.yml, and only it, runs on a bare hosted runner
				:
			elif ((is_ci)) && [[ $j == @(opi-apply|honeygain-apply|packetstream-apply) ]]; then
				# constitution amendments of 022 and 023: the apply jobs of ci.yml need systemd and Docker
				:
			elif ((is_fv)) && [[ $j == check ]]; then
				# 007 constitution amendment: job check of feiyi-versions.yml has no container (it needs curl, gh, git, gpg)
				:
			elif ((is_tv)) && [[ $j == check ]]; then
				# 022 and 023 amendments: job check of a daily image check has no container (it needs docker, gh, jq)
				:
			elif ((is_img)) && [[ $j == build || $j == build-honeygain || $j == build-packetstream || $j == publish ]]; then
				# 023 and 024 constitution amendments: one image job per closed binary
				img_job=1
			elif ((is_img)); then
				add "$name" image-job-name "job $j has no container; only build, build-honeygain, build-packetstream and publish may lack one"
			elif [[ $j == build || $j == build-honeygain || $j == build-packetstream || $j == publish ]]; then
				add "$name" image-job-file "a job without a container is allowed only in $image_workflow"
			else
				add "$name" pin "job $j has no pinned dilu-runner image"
			fi
		elif [[ -n $v && $v =~ $re_dilu ]]; then
			dilu_digests+=("${v##*@}")
		elif [[ -n $v ]]; then
			add "$name" pin "job $j image is not a digest-pinned dilu-runner"
		fi
		[[ -n ${f_ckbad[$j]:-} ]] && add "$name" persist-credentials "every checkout in job $j needs persist-credentials: false"
		if ((is_ci)) && [[ $j == scope ]]; then
			jt=""
			for ((k = 0; k <= ${f_steps[$j]:-0}; k++)); do jt+=${f_stext[$j:$k]:-}; done
			scope_rules "$name" "$jt" "${f_env[$j]:-}" "${f_perm_read[$j]:-}" "${f_perm_other[$j]:-}" "$v" "${f_if[$j]:-}"
		fi
		if ((is_ci)) && [[ $j == @(opi-apply|honeygain-apply|packetstream-apply) ]]; then
			jt=""
			for ((k = 0; k <= ${f_steps[$j]:-0}; k++)); do jt+=${f_stext[$j:$k]:-}; done
			opi_apply_rules "$name" "$jt" "${f_perm_read[$j]:-}" "${f_perm_other[$j]:-}" "$v" "${f_if[$j]:-}" "${f_timeout[$j]:-}" "$j"
		fi
		if [[ -n ${f_self[$j]:-} ]]; then
			v=${f_timeout[$j]:-}
			if [[ ! $v =~ ^[0-9]+$ ]] || ((10#$v < 1 || 10#$v > 20)); then
				add "$name" self-hosted-timeout "self-hosted job $j needs timeout-minutes between 1 and 20"
			fi
			((wf_pr)) && add "$name" self-hosted-pr "self-hosted job $j sits in a workflow with a pull_request trigger"
		fi
		if ((img_job)); then
			if [[ -z ${f_perm_read[$j]:-} || -n ${f_perm_other[$j]:-} ]]; then
				add "$name" image-perms "image job $j needs permissions: contents: read and nothing else"
			fi
			want_to=30
			[[ $j == publish ]] && want_to=15
			[[ ${f_timeout[$j]:-} == "$want_to" ]] || add "$name" image-timeout "image job $j needs timeout-minutes: $want_to"
			jt=""
			for ((k = 0; k <= ${f_steps[$j]:-0}; k++)); do jt+=${f_stext[$j:$k]:-}; done
			if [[ $j == build ]]; then
				image_build_rules "$name" "$jt" "${f_env[$j]:-}" "${f_if[$j]:-}"
			elif [[ $j == @(build-honeygain|build-packetstream) ]]; then
				[[ -z ${f_env[$j]:-} ]] || add "$name" image-build-env "$j must use no environment:"
				[[ -z ${f_if[$j]:-} ]] || add "$name" image-build-if "$j takes no job-level if:"
			else
				PUB_STEPS=()
				for ((k = 1; k <= ${f_steps[$j]:-0}; k++)); do PUB_STEPS+=("${f_stext[$j:$k]:-}"); done
				image_publish_rules "$name" "${f_env[$j]:-}" "${f_needs[$j]:-}" "${f_if[$j]:-}" "${f_dr[$j]:-0}" "${f_tokens[$j]:-0}"
				((push_main && !push_other)) || add "$name" publish-push "publish needs the workflow trigger push: branches: [main] and no other push branch"
			fi
		fi
		[[ $j == vm-setup ]] || continue
		((vm_jobs++))
		((n_cron == 1 && !cron_bad)) || add "$name" schedule "the workflow needs exactly one weekly cron under schedule: (fixed minute off the hour, fixed hour, * * day-of-week)"
		v=${f_env[$j]:-}
		[[ $v == vm ]] || add "$name" vm-env "vm-setup needs environment: vm"
		v=${f_if[$j]:-}
		v=${v//\"/\'}
		v=${v%%[[:space:]]#*}
		v=${v%"${v##*[![:space:]]}"}
		if [[ $v != "$want_vm_if" ]]; then
			add "$name" vm-if "vm-setup needs exactly: if: $want_vm_if"
		fi
		# 002 FR-021, amended by 007 D10: workflow_dispatch may sit next to vm-setup only while the vm-setup if:
		# excludes dispatch events. The exact guard above is the one that excludes them, so any other text with a
		# dispatch trigger present is refused under this tag as well.
		if ((wf_dispatch)) && [[ $v != "$want_vm_if" ]]; then
			add "$name" dispatch "workflow_dispatch is allowed next to vm-setup only when the vm-setup if: excludes dispatch events (002 FR-021 as amended by 007)"
		fi
		if [[ ${f_steps[$j]:-0} != 2 || -z ${f_step1_checkout[$j]:-} || ${f_dilu_step[$j]:-0} != 2 ]]; then
			add "$name" vm-steps "vm-setup needs exactly two steps: the SHA-pinned checkout, then the dilu-env step"
		fi
		v=${f_needs[$j]:-}
		[[ $v == test || $v == "[test]" ]] || add "$name" vm-needs "vm-setup needs: test"
		if [[ -z ${f_conc[$j]:-} || -z ${f_group[$j]:-} || -z ${f_cancel_false[$j]:-} || -n ${f_cancel_true[$j]:-} ]]; then
			add "$name" vm-concurrency "vm-setup needs a concurrency group with cancel-in-progress: false"
		fi
		v=${f_timeout[$j]:-}
		if [[ ! $v =~ ^[0-9]+$ ]] || ((10#$v < 1 || 10#$v > 20)); then
			add "$name" vm-timeout "vm-setup needs timeout-minutes between 1 and 20"
		fi
		if [[ -z ${f_perm_read[$j]:-} || -n ${f_perm_other[$j]:-} ]]; then
			add "$name" vm-permissions "vm-setup needs a permissions: block with contents: read and nothing else"
		fi
		if [[ ${f_tokens[$j]:-0} != 1 ]]; then
			add "$name" vm-token "BWS_ACCESS_TOKEN must appear exactly once in vm-setup, in the env: of the dilu-env step"
		fi
	done
	if ((is_img)); then
		# AC-026: a dispatch and a push on one commit never replace each other; only pull requests cancel
		unwrap_expr "$conc_group"
		if [[ $REPLY != *"github.run_id"* || $REPLY != *"github.event_name == 'pull_request'"* || $REPLY != *github.ref* ]]; then
			add "$name" image-concurrency "the concurrency group must use github.run_id for every event but pull_request"
		fi
		unwrap_expr "$conc_cancel"
		[[ $REPLY == "$want_cancel" ]] || add "$name" image-concurrency "cancel-in-progress must be \${{ $want_cancel }}, found: ${conc_cancel:-nothing}"
		((wf_pr && wf_dispatch && push_main)) || add "$name" image-trigger "the image workflow needs push on main, pull_request and workflow_dispatch"
		# 007 FR-009: build must report on every pull request; the push filter stays and names image-inputs.sh
		((pr_paths)) && add "$name" image-pr-paths "pull_request must have no paths: filter, so build reports on every pull request (FR-009)"
		((push_paths)) || add "$name" image-push-paths "the push trigger keeps its paths: filter"
		((push_inputs)) || add "$name" image-push-paths "the push paths: filter must name scripts/ci/image-inputs.sh"
	fi
	if ((is_ci)); then
		[[ -n ${seen[scope]:-} ]] || add "$name" scope-job "ci.yml needs a job named scope (FR-009)"
		[[ -n ${seen[opi-apply]:-} ]] || add "$name" opi-job "ci.yml needs a job named opi-apply (022 FR-027)"
		[[ -n ${seen[honeygain-apply]:-} ]] || add "$name" opi-job "ci.yml needs a job named honeygain-apply (023 AC-036)"
		[[ -n ${seen[packetstream-apply]:-} ]] || add "$name" opi-job "ci.yml needs a job named packetstream-apply (024 AC-043)"
		((wf_dispatch)) || add "$name" ci-dispatch "ci.yml needs a workflow_dispatch trigger (FR-009, AC-022)"
	fi
	if ((is_fv)); then
		feiyi_wf_rules "$name" "$fulltext"
	fi
	if ((is_tv)); then
		tv_wf_rules "$name" "$fulltext"
	fi
	if [[ $name == "$ots_wf_path" ]]; then
		ots_rules "$name" "$fulltext"
	fi
	if [[ $name == "$ohg_wf_path" ]]; then
		ots_rules "$name" "$fulltext"
		ohg_resolve_rules "$name" "$fulltext"
	fi
	if [[ $name == "$ops_wf_path" ]]; then
		ots_rules "$name" "$fulltext"
		ops_resolve_rules "$name" "$fulltext"
	fi
}

# cross_check: rules that span files.
cross_check() {
	local d
	for d in "${dilu_digests[@]}"; do
		if [[ $d != "${dilu_digests[0]}" ]]; then
			msgs+=("FAIL workflows: [digest] workflows pin different dilu-runner digests: ${dilu_digests[0]} and $d")
			break
		fi
	done
}

clear_state() {
	msgs=()
	dilu_digests=()
}

fail=0
jobs=0
# dotglob: GitHub runs a dot-named workflow too
shopt -s dotglob
for f in .github/workflows/*.yml .github/workflows/*.yaml; do
	scan_workflow "$f" <"$f"
done
shopt -u dotglob
cross_check
[[ -f $image_workflow ]] || msgs+=("FAIL $image_workflow: [image-workflow] the image workflow does not exist yet (spec 006 T008)")
[[ ! -f $image_workflow ]] || image_multiarch_rules "$image_workflow" "$(<"$image_workflow")"
[[ ! -f $image_workflow ]] || image_honeygain_rules "$image_workflow" "$(<"$image_workflow")"
[[ ! -f $image_workflow ]] || image_packetstream_rules "$image_workflow" "$(<"$image_workflow")"
if [[ -f $login_script ]]; then
	check_login_script "$login_script" "$(<"$login_script")"
else
	msgs+=("FAIL $login_script: [login-script] the login script does not exist yet (spec 006 T007)")
fi
for f in $login_script scripts/ci/detect-images.sh; do
	[[ ! -f $f || -x $f ]] || msgs+=("FAIL $f: [exec-bit] the script must have mode 755")
done
[[ -f scripts/ci/detect-images.sh ]] || msgs+=("FAIL scripts/ci/detect-images.sh: [detect-script] the selection script does not exist yet (spec 006 T006)")
if [[ -f $api_script ]]; then
	check_api_default "$api_script" "$(<"$api_script")"
else
	msgs+=("FAIL $api_script: [api-default] the helper does not exist")
fi
((vm_jobs == 1)) || msgs+=("FAIL workflows: [vm-job] expected exactly one job named vm-setup, found $vm_jobs")

# --- 007: the feiyi image, its checker and the rules over scripts/ci -----------------------------------------
[[ -f $feiyi_workflow ]] || msgs+=("FAIL $feiyi_workflow: [fv-workflow] the checker workflow does not exist yet (007 T015)")
for f in image-inputs feiyi-resolve feiyi-propose feiyi-backstop; do
	if [[ ! -f scripts/ci/$f.sh ]]; then
		msgs+=("FAIL scripts/ci/$f.sh: [feiyi-script] the script does not exist yet (007 T010 to T012)")
	elif [[ ! -x scripts/ci/$f.sh ]]; then
		msgs+=("FAIL scripts/ci/$f.sh: [exec-bit] the script must have mode 755")
	fi
done
for f in feiyi-pins feiyi-io; do
	[[ -f scripts/ci/$f.sh ]] || msgs+=("FAIL scripts/ci/$f.sh: [feiyi-script] the sourced helper does not exist yet (007 T010)")
done
for f in scripts/ci/*.sh; do
	strict=0
	[[ $f == scripts/ci/feiyi-*.sh || $f == scripts/ci/image-inputs.sh ]] && strict=1
	curl_rules "$f" "$(<"$f")" "$strict"
done
for f in Dockerfile entrypoint.sh configure-codex-provider.sh README.md versions.env tags smoke.sh .dockerignore; do
	[[ -f $feiyi_dir/$f ]] || msgs+=("FAIL $feiyi_dir/$f: [feiyi-files] FR-001 needs this file (007 T003 to T006)")
done
if [[ -f $feiyi_dir/versions.env && -f $feiyi_dir/tags ]]; then
	IFS= read -r -d '' fe_env <"$feiyi_dir/versions.env" || true
	IFS= read -r -d '' fe_tags <"$feiyi_dir/tags" || true
	feiyi_pins_rules "$feiyi_dir" "$fe_env" "$fe_tags"
fi
[[ ! -f $feiyi_dir/Dockerfile ]] || feiyi_dockerfile_rules "$feiyi_dir/Dockerfile" "$(<"$feiyi_dir/Dockerfile")"
[[ ! -f $feiyi_dir/smoke.sh ]] || feiyi_smoke_rules "$feiyi_dir/smoke.sh" "$(<"$feiyi_dir/smoke.sh")"
if [[ -f $feiyi_dir/.dockerignore ]]; then
	for f in README.md smoke.sh versions.env tags; do
		any_line "^$f\$" "$(<"$feiyi_dir/.dockerignore")" || msgs+=("FAIL $feiyi_dir/.dockerignore: [feiyi-files] must list $f")
	done
fi
# --- 022 S3: the daily tailscale bump ------------------------------------------------------------------------
[[ -f $tailscale_workflow ]] || msgs+=("FAIL $tailscale_workflow: [tv-workflow] the bump workflow does not exist yet (022 S3)")
for f in scripts/ci/image-update.sh docker-images/tailscale/upstream.sh; do
	if [[ ! -f $f ]]; then
		msgs+=("FAIL $f: [tailscale-script] the script does not exist yet (023 S2a)")
	elif [[ ! -x $f ]]; then
		msgs+=("FAIL $f: [exec-bit] the script must have mode 755")
	fi
done
[[ -f scripts/ci/upstream-lib.sh ]] || msgs+=("FAIL scripts/ci/upstream-lib.sh: [tailscale-script] the script does not exist yet (023 S2a)")
[[ ! -e scripts/ci/tailscale-bump.sh ]] || msgs+=("FAIL scripts/ci/tailscale-bump.sh: [tailscale-script] the bump script is deleted (023 S2a)")
# --- 023 S2b: the daily Honeygain check ---------------------------------------------------------------------
[[ -f $honeygain_versions_workflow ]] || msgs+=("FAIL $honeygain_versions_workflow: [hv-workflow] the daily Honeygain check does not exist yet (023 S2b)")
f=docker-images/honeygain/upstream.sh
if [[ ! -f $f ]]; then
	msgs+=("FAIL $f: [honeygain-script] the script does not exist yet (023 S2b)")
elif [[ ! -x $f ]]; then
	msgs+=("FAIL $f: [exec-bit] the script must have mode 755")
fi
for f in docker-images/honeygain/versions.env docker-images/honeygain/tags; do
	[[ ! -e $f ]] || msgs+=("FAIL $f: [honeygain-pins] resolved at build time, never committed (023 S2b)")
done
# --- 024 P2: the daily PacketStream check ------------------------------------------------------------------
[[ -f $packetstream_versions_workflow ]] || msgs+=("FAIL $packetstream_versions_workflow: [pv-workflow] the daily PacketStream check does not exist yet (024 P2)")
[[ $(<scripts/ci/image-update.sh) == *FAIL_ON_FAILED_BUILD* ]] ||
	msgs+=("FAIL scripts/ci/image-update.sh: [pv-script] it does not know FAIL_ON_FAILED_BUILD (024 AC-046)")
[[ $(<README.md) == *packetstream-versions.yml* ]] || msgs+=("FAIL README.md: [docs] must name the daily check packetstream-versions.yml (024 P2)")
# FR-012 and spec 021 FR-013, FR-014, FR-017: the constitution and the docs carry the amendments
constitution=.specify/memory/constitution.md
[[ ! -f $constitution ]] || constitution_rules "$constitution" "$(<"$constitution")"
[[ $(<.specify/templates/plan-template.md) == *'Only the CI secrets Principle II names'* ]] ||
	msgs+=("FAIL .specify/templates/plan-template.md: [constitution] gate II must read: Only the CI secrets Principle II names (021 step 1)")
for f in README.md CLAUDE.md; do
	[[ -f $f && $(<"$f") == *feiyi* ]] || msgs+=("FAIL $f: [docs] must describe the feiyi image and its checker (007 T018)")
	[[ -f $f && $(<"$f") == *build-honeygain* ]] || msgs+=("FAIL $f: [docs] must describe the honeygain image and job build-honeygain (023 FR-020)")
	[[ -f $f && $(<"$f") == *build-packetstream* ]] || msgs+=("FAIL $f: [docs] must describe the packetstream image and job build-packetstream (024 P1)")
done
[[ $(<CLAUDE.md) == *scripts/opi/* ]] || msgs+=("FAIL CLAUDE.md: [docs] must name scripts/opi/ (021 step 1)")
for f in README.md CLAUDE.md .specify/templates/plan-template.md; do
	[[ $(<"$f") == *opi-tailscale.yml* ]] || msgs+=("FAIL $f: [docs] must name the second joined workflow, opi-tailscale.yml (022 S6)")
	[[ $(<"$f") == *opi-honeygain.yml* ]] || msgs+=("FAIL $f: [docs] must name the third joined workflow, opi-honeygain.yml (023 S4)")
	[[ $(<"$f") == *opi-packetstream.yml* ]] || msgs+=("FAIL $f: [docs] must name the fourth joined workflow, opi-packetstream.yml (024 P5)")
done
[[ $(<"$ci_workflow") == */usr/local/libexec/dilu/curl* ]] ||
	msgs+=("FAIL $ci_workflow: [ots-curl] the test job must check that the image holds /usr/local/libexec/dilu/curl (022 S6)")
# A workflow that runs a repo script by path (not via bash or <) needs its exec bit, or the step exits 126.
shopt -s dotglob
for f in .github/workflows/*.yml .github/workflows/*.yaml; do
	while IFS= read -r line; do
		while [[ $line =~ (^|.)(scripts/[A-Za-z0-9_./-]+\.sh)(.*) ]]; do
			case ${line%%"${BASH_REMATCH[2]}"*} in
			*'<' | *'< ' | *'<(' | *'bash ' | *'"$(<') ;;
			*) [[ -x ${BASH_REMATCH[2]} ]] || msgs+=("FAIL $f: [exec-bit] ${BASH_REMATCH[2]} is run by path but is not executable") ;;
			esac
			line=${BASH_REMATCH[3]}
		done
	done <"$f"
done
shopt -u dotglob
# spec 021: nothing but the reviewed workflow names the tailnet, and it equals its golden copy
walk_tailnet .github scripts actions
check_golden_files .github/workflows/opi-health.yml tests/golden/opi-health.yml
check_golden_script scripts/opi/health.sh tests/golden/health.sh
# 022 S6: the deploy workflow and the script it sends
[[ -f $ots_wf_path ]] || msgs+=("FAIL $ots_wf_path: [ots-workflow] the deploy workflow does not exist yet (022 S6)")
check_golden_files .github/workflows/opi-tailscale.yml tests/golden/opi-tailscale.yml
check_golden_script scripts/opi/tailscale.sh tests/golden/tailscale.sh
# 023 S3: the Honeygain script and the shared network script sent ahead of it
check_golden_script scripts/opi/honeygain.sh tests/golden/honeygain.sh
check_golden_script scripts/opi/earn-net.sh tests/golden/earn-net.sh
# 023 S4: the workflow that deploys them
[[ -f $ohg_wf_path ]] || msgs+=("FAIL $ohg_wf_path: [ohg-workflow] the deploy workflow does not exist yet (023 S4)")
check_golden_files .github/workflows/opi-honeygain.yml tests/golden/opi-honeygain.yml
[[ ! -e scripts/opi/honeygain.image ]] || msgs+=("FAIL scripts/opi/honeygain.image: [ohg-pin] no pin file: the workflow deploys current by digest (023 S4)")
# 024 P4 and P5: the PacketStream script and its workflow
check_golden_script scripts/opi/packetstream.sh tests/golden/packetstream.sh
[[ -f scripts/opi/packetstream.sh ]] || msgs+=("FAIL scripts/opi/packetstream.sh: [ops-file] the PacketStream script does not exist yet (024 P4)")
[[ -f tests/integration/packetstream-apply.sh ]] || msgs+=("FAIL tests/integration/packetstream-apply.sh: [ops-file] the real apply test is gone (024 AC-043)")
[[ -f $ops_wf_path ]] || msgs+=("FAIL $ops_wf_path: [ops-workflow] the deploy workflow does not exist yet (024 P5)")
check_golden_files .github/workflows/opi-packetstream.yml tests/golden/opi-packetstream.yml
[[ ! -e scripts/opi/packetstream.image ]] || msgs+=("FAIL scripts/opi/packetstream.image: [ops-pin] no pin file: the workflow deploys current by digest (024 P5)")
[[ ! -e scripts/opi/tailscale.image ]] || msgs+=("FAIL scripts/opi/tailscale.image: [ots-pin] no pin file: the workflow deploys current by digest (023 S2a)")
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi
jobs=${#dilu_digests[@]}

# --- fixtures: the checks must pass a good workflow and name each violation ---
d1=$(printf 'a%.0s' {1..64})
d2=$(printf 'b%.0s' {1..64})
sha=$(printf '1%.0s' {1..40})

read -r -d '' base <<EOF
name: ci

on:
  push:
    branches: [main]
  pull_request:
  schedule:
    - cron: '17 4 * * 1'

permissions:
  contents: read

jobs:
  test:
    runs-on: ubuntu-24.04
    timeout-minutes: 10
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1
      options: --user 1001
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Tests
        run: |
          for t in tests/*.sh; do bash "\$t"; done

  vm-setup:
    needs: test
    if: (github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    environment: vm
    concurrency:
      group: vm-setup
      cancel-in-progress: false
    permissions:
      contents: read
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1
      options: --user 1001
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Run the VM script
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: \${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_TOKEN GH_RUNNER_REPO"
        run: dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "\$(cat)"' < scripts/gcp-vm/setup.sh
EOF
base+=$'\n'

job_dilu() { printf '\n  %s:\n    runs-on: ubuntu-24.04\n    container:\n      image: docker.io/sudtanj/dilu-runner@sha256:%s\n    steps: []\n' "$1" "$2"; }

st_fail=0
run_fixture() { # text
	clear_state
	scan_workflow fixture <<<"$1"
	cross_check
}
joined() { printf '%s\n' "${msgs[@]}"; }
must_pass() { # name text
	run_fixture "$2"
	if ((${#msgs[@]})); then
		echo "FAIL self-test: $1 should pass but got:"
		joined
		st_fail=1
	fi
}
must_fail() { # name tag text
	run_fixture "$3"
	if [[ "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
mutate() { # name tag old new  (replaces the first match in base)
	local t=${base/"$3"/"$4"}
	if [[ $t == "$base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	must_fail "$1" "$2" "$t"
}
drop_line() { # name tag text-of-line
	local t=${base/"$3"$'\n'/}
	if [[ $t == "$base" ]]; then
		echo "FAIL self-test: $1 line not found in fixture (bad test)"
		st_fail=1
		return
	fi
	must_fail "$1" "$2" "$t"
}

must_pass "good workflow with vm-setup" "$base"
no_vm=${base%%$'\n'"  vm-setup:"*}
must_pass "workflow without vm-setup (job count is checked on the real files)" "$no_vm"
must_pass "second dilu job on the same digest" "$no_vm$(job_dilu lint "$d1")"
must_pass "good workflow, CRLF line endings" "${base//$'\n'/$'\r\n'}"

vm_img="      image: docker.io/sudtanj/dilu-runner@sha256:$d1
      options: --user 1001
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Run the VM script"
must_fail "dilu digests differ" digest "$no_vm$(job_dilu lint "$d2")"
must_fail "vm-setup digest differs from test" digest "${base/"$vm_img"/${vm_img//"$d1"/"$d2"}}"
must_fail "vm-setup image by tag" pin "${base/"$vm_img"/${vm_img//"@sha256:$d1"/:latest}}"
must_fail "vm-setup in another image" pin "${base/"$vm_img"/${vm_img//"docker.io/sudtanj/dilu-runner"/docker.io/library/ubuntu}}"
must_fail "job without image" pin "$no_vm"$'\n  bare:\n    runs-on: ubuntu-24.04\n    steps: []\n'
mutate "dilu image by tag" pin "dilu-runner@sha256:$d1" "dilu-runner:latest"
mutate "dilu digest too short" pin "sha256:$d1" "sha256:${d1:0:63}"
mutate "dilu digest is a placeholder" pin "sha256:$d1" "sha256:PENDING_DILU_DIGEST"
mutate "unknown image in test job" pin "docker.io/sudtanj/dilu-runner@sha256:$d1" "docker.io/library/ubuntu@sha256:$d1"

mutate "yaml anchor" yaml "timeout-minutes: 10" "timeout-minutes: &t 10"
mutate "yaml alias" yaml "timeout-minutes: 10" "timeout-minutes: *t"
mutate "yaml merge key" yaml "    runs-on: ubuntu-24.04
    timeout-minutes: 10" "    <<: *defaults
    timeout-minutes: 10"
mutate "yaml merge key alone" yaml "    timeout-minutes: 10" "    <<: base
    timeout-minutes: 10"
must_fail "flow-style job map" yaml "$base"$'\n  quick: {runs-on: ubuntu-24.04}\n'
must_fail "flow-style jobs" yaml "name: ci"$'\njobs: {test: {runs-on: x}}\n'
must_fail "quoted job name hides a job" yaml "$base"$'\n  "other":\n    runs-on: ubuntu-24.04\n'
must_fail "duplicate job" yaml "$base"$'\n  test:\n    runs-on: ubuntu-24.04\n'
must_pass "shell glob and && in run block are not anchors" "${base/'bash "$t"; done'/'bash "$t" && ls *.sh & wait; done'}"

mutate "id-token write" id-token "contents: read" "id-token: write"
mutate "id-token none" id-token "  contents: read
" "  id-token: none
"
mutate "vars context" vars "persist-credentials: false" 'token: ${{ vars.TOKEN }}'
mutate "pull_request_target" pull-request-target "  pull_request:" "  pull_request_target:"
mutate "workflow_run trigger" wf-triggers "  pull_request:" "  workflow_run:"
mutate "strict host key no" host-key "< scripts/gcp-vm/setup.sh" "-o StrictHostKeyChecking=no < scripts/gcp-vm/setup.sh"
mutate "strict host key no (spaced)" host-key "< scripts/gcp-vm/setup.sh" "-o 'StrictHostKeyChecking no' < scripts/gcp-vm/setup.sh"
mutate "secrets.GITHUB_TOKEN" secrets "persist-credentials: false" 'token: ${{ secrets.GITHUB_TOKEN }}'
mutate "secrets.GCP_SA_KEY" secrets "secrets.BWS_ACCESS_TOKEN }}" "secrets.GCP_SA_KEY }}"
mutate "action pinned to a tag" sha-pin "actions/checkout@$sha # v7.0.1" "actions/checkout@v4"
mutate "action pinned to a branch" sha-pin "actions/checkout@$sha" "actions/checkout@main"
mutate "action pinned to 39 chars" sha-pin "actions/checkout@$sha" "actions/checkout@${sha:0:39}"
mutate "action pinned to uppercase sha" sha-pin "actions/checkout@$sha" "actions/checkout@${sha//1/A}"

drop_line "vm-setup without environment" vm-env "    environment: vm"
mutate "vm-setup in another environment" vm-env "environment: vm" "environment: prod"
vm_if_line="    if: (github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'"
drop_line "vm-setup without main guard" vm-if "$vm_if_line"
mutate "vm-setup guard on another branch" vm-if "refs/heads/main'" "refs/heads/dev'"
mutate "vm-setup guard lets pull requests in" vm-if "(github.event_name == 'push' || github.event_name == 'schedule') && " ""
mutate "vm-setup guard weakened with || true" vm-if "refs/heads/main'" "refs/heads/main' || true"
mutate "vm-setup guard widened to pull requests" vm-if "github.event_name == 'push'" "github.event_name != 'pull_request'"
mutate "vm-setup guard with an extra clause" vm-if "&& github.ref ==" "&& github.actor == 'x' && github.ref =="
mutate "vm-setup guard still push only" vm-if "(github.event_name == 'push' || github.event_name == 'schedule') &&" "github.event_name == 'push' &&"
mutate "vm-setup guard schedule only" vm-if "github.event_name == 'push' || " ""
# Key asserted: vm-if only. The base fixture has no workflow_dispatch trigger, so only the guard text is wrong here;
# the D10 rows below (a dispatch trigger plus this same mutation) assert dispatch and vm-if both.
mutate "vm-setup guard lets workflow_dispatch in" vm-if "github.event_name == 'schedule'" "github.event_name == 'workflow_dispatch'"
mutate "vm-setup guard without the parentheses" vm-if "(github.event_name == 'push' || github.event_name == 'schedule')" "github.event_name == 'push' || github.event_name == 'schedule'"
must_pass "vm-setup guard in double quotes with a comment" "${base/"$vm_if_line"/'    if: (github.event_name == "push" || github.event_name == "schedule") && github.ref == "refs/heads/main" # main only'}"

# 002 FR-021, I21: one weekly cron, no workflow_dispatch, a pull_request trigger stays out of reach
drop_line "no schedule cron" schedule "    - cron: '17 4 * * 1'"
mutate "two cron entries" schedule "    - cron: '17 4 * * 1'" "    - cron: '17 4 * * 1'
    - cron: '17 5 * * 2'"
mutate "cron every day" schedule "'17 4 * * 1'" "'17 4 * * *'"
mutate "cron on the hour" schedule "'17 4 * * 1'" "'0 4 * * 1'"
mutate "cron every hour" schedule "'17 4 * * 1'" "'17 * * * 1'"
mutate "cron twice a week" schedule "'17 4 * * 1'" "'17 4 * * 1,4'"
mutate "cron monthly" schedule "'17 4 * * 1'" "'17 4 1 * 1'"
mutate "cron with six fields" schedule "'17 4 * * 1'" "'17 4 * * 1 x'"
mutate "cron every minute step" schedule "'17 4 * * 1'" "'*/5 4 * * 1'"
mutate "cron minute out of range" schedule "'17 4 * * 1'" "'61 4 * * 1'"
mutate "cron hour out of range" schedule "'17 4 * * 1'" "'17 24 * * 1'"
must_pass "cron by weekday name in double quotes" "${base/"'17 4 * * 1'"/'"17 4 * * Mon" # weekly'}"
must_pass "cron on Sunday as 0" "${base/"'17 4 * * 1'"/"'17 4 * * 0'"}"
must_pass "cron on Sunday as 7" "${base/"'17 4 * * 1'"/"'17 4 * * 7'"}"
# 007 D10 amends 002 FR-021 here: the row that said "workflow_dispatch next to vm-setup must fail" now passes while the
# vm-setup if: still excludes dispatch events, and fails once the guard admits them. Both rows are explicit.
must_pass "workflow_dispatch next to vm-setup passes while the vm-setup if: excludes dispatch (FR-021 as amended by D10)" "${base/"  schedule:"/"  workflow_dispatch:
  schedule:"}"
disp_base=${base/"  schedule:"/"  workflow_dispatch:
  schedule:"}
# The next row is the :834 mutation (the guard admits workflow_dispatch) with the dispatch trigger present. It
# asserts BOTH keys: vm-if (the guard text changed) and dispatch (the amended FR-021 rule). The plain :834 row above
# stays and asserts vm-if alone, because without a dispatch trigger only the guard text is wrong.
disp_bad=${disp_base/"github.event_name == 'schedule'"/"github.event_name == 'workflow_dispatch'"}
[[ $disp_bad != "$disp_base" ]] || { echo "FAIL self-test: the D10 guard mutation did not change the fixture (bad test)"; st_fail=1; }
must_fail "dispatch trigger plus a guard that admits workflow_dispatch: dispatch key" dispatch "$disp_bad"
must_fail "dispatch trigger plus a guard that admits workflow_dispatch: vm-if key" vm-if "$disp_bad"
must_fail "dispatch trigger and a vm-setup with no if: at all" dispatch "${disp_base/"$vm_if_line"$'\n'/}"
must_fail "dispatch trigger and a guard that lets pull requests in" dispatch "${disp_base/"(github.event_name == 'push' || github.event_name == 'schedule') && "/}"
must_fail "dispatch trigger and a guard widened with || true" dispatch "${disp_base/"refs/heads/main'"/"refs/heads/main' || true"}"
must_pass "a cron-like word in a job is not a schedule" "${base/'bash "$t"; done'/'bash "$t"; done # cron: x'}"

# 002 FR-029, I19: a self-hosted job has a short timeout and no pull_request trigger in its workflow
self_job=$'\n  heavy:\n    runs-on: [self-hosted, e2micro]\n    timeout-minutes: 20\n    container:\n      image: docker.io/sudtanj/dilu-runner@sha256:'"$d1"$'\n    steps: []\n'
no_pr=${base/$'  pull_request:\n'/}
must_pass "self-hosted job, timeout 20, no pull_request trigger" "$no_pr$self_job"
must_pass "self-hosted job, timeout 1" "$no_pr${self_job/timeout-minutes: 20/timeout-minutes: 1}"
must_fail "self-hosted job without timeout" self-hosted-timeout "$no_pr${self_job/    timeout-minutes: 20$'\n'/}"
must_fail "self-hosted job timeout 21" self-hosted-timeout "$no_pr${self_job/timeout-minutes: 20/timeout-minutes: 21}"
must_fail "self-hosted job timeout 360" self-hosted-timeout "$no_pr${self_job/timeout-minutes: 20/timeout-minutes: 360}"
must_fail "self-hosted job timeout 0" self-hosted-timeout "$no_pr${self_job/timeout-minutes: 20/timeout-minutes: 0}"
expr_t='timeout-minutes: ${{ inputs.t }}'
must_fail "self-hosted job timeout from an expression" self-hosted-timeout "$no_pr${self_job/timeout-minutes: 20/"$expr_t"}"
must_fail "self-hosted job in a pull_request workflow" self-hosted-pr "$base$self_job"
must_fail "self-hosted job, pull_request in an on: list" self-hosted-pr "${no_pr/$'on:\n'/$'on: [push, pull_request]\nx-ignored:\n'}$self_job"
slow_job=${self_job/timeout-minutes: 20/timeout-minutes: 30}
must_fail "self-hosted as a plain string" self-hosted-timeout "$no_pr${slow_job/'[self-hosted, e2micro]'/self-hosted}"
must_fail "self-hosted in a block list" self-hosted-timeout "$no_pr${slow_job/'runs-on: [self-hosted, e2micro]'/$'runs-on:\n      - self-hosted\n      - e2micro'}"
must_pass "a block-list runs-on without self-hosted is not self-hosted" "$no_pr${slow_job/'runs-on: [self-hosted, e2micro]'/$'runs-on:\n      - ubuntu-24.04'}"
mutate "vm-setup with a third step" vm-steps "      - name: Run the VM script" "      - run: echo hi
      - name: Run the VM script"
mutate "vm-setup without the checkout step" vm-steps "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Run the VM script" "      - name: Run the VM script"
mutate "vm-setup checkout not pinned to a sha" vm-steps "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Run the VM script" "      - uses: actions/checkout@v4
        with:
          persist-credentials: false
      - name: Run the VM script"
mutate "vm-setup writes GITHUB_ENV" vm-github-file "      - name: Run the VM script" "      - run: echo x >> \"\$GITHUB_ENV\"
      - name: Run the VM script"
mutate "vm-setup writes GITHUB_PATH in the run line" vm-github-file "< scripts/gcp-vm/setup.sh" "< scripts/gcp-vm/setup.sh >> \$GITHUB_PATH"
mutate "vm-setup writes GITHUB_OUTPUT" vm-github-file "persist-credentials: false
      - name: Run the VM script" "persist-credentials: false
      - run: echo a=b >> \$GITHUB_OUTPUT
      - name: Run the VM script"
must_pass "GITHUB_OUTPUT in the test job is fine" "${base/'bash "$t"; done'/'bash "$t"; done; echo a=b >> $GITHUB_OUTPUT'}"
drop_line "vm-setup without needs" vm-needs "    needs: test"
mutate "vm-setup needs another job" vm-needs "needs: test" "needs: lint"
drop_line "vm-setup without concurrency group" vm-concurrency "      group: vm-setup"
mutate "vm-setup cancels in progress" vm-concurrency "cancel-in-progress: false" "cancel-in-progress: true"
drop_line "vm-setup without timeout" vm-timeout "    timeout-minutes: 20"
mutate "vm-setup timeout 21" vm-timeout "timeout-minutes: 20" "timeout-minutes: 21"
mutate "vm-setup timeout 60" vm-timeout "timeout-minutes: 20" "timeout-minutes: 60"
mutate "vm-setup timeout 0" vm-timeout "timeout-minutes: 20" "timeout-minutes: 0"
mutate "vm-setup timeout from an expression" vm-timeout "timeout-minutes: 20" 'timeout-minutes: ${{ inputs.t }}'
must_pass "vm-setup timeout 1" "${base/'timeout-minutes: 20'/'timeout-minutes: 1'}"
must_pass "vm-setup timeout 15" "${base/'timeout-minutes: 20'/'timeout-minutes: 15'}"
must_pass "vm-setup timeout 20 with comment" "${base/'timeout-minutes: 20'/'timeout-minutes: 20 # limit'}"
mutate "vm-setup without permissions" vm-permissions "    permissions:
      contents: read
" ""
mutate "vm-setup permissions contents write" vm-permissions "      contents: read" "      contents: write"
mutate "vm-setup permissions with an extra scope" vm-permissions "      contents: read" "      contents: read
      packages: read"
mutate "vm-setup permissions inline" vm-permissions "    permissions:
      contents: read" "    permissions: read-all"
mutate "vm-setup uploads an artifact" vm-artifact "      - name: Run the VM script" "      - uses: actions/upload-artifact@$sha
      - name: Run the VM script"
mutate "expression in run" vm-run-expr "840 bash" '${{ env.T }} bash'
mutate "expression in one-line run" vm-run-expr "      - name: Run the VM script" '      - run: echo ${{ github.sha }}
      - name: Run the VM script'
mutate "unquoted Bitwarden value" vm-quote "< scripts/gcp-vm/setup.sh" '--zone=$GCP_ZONE < scripts/gcp-vm/setup.sh'
mutate "unquoted runner repository value" vm-quote "< scripts/gcp-vm/setup.sh" '--repo=$GH_RUNNER_REPO < scripts/gcp-vm/setup.sh'
mutate "unquoted braced runner repository value" vm-quote "< scripts/gcp-vm/setup.sh" '${GH_RUNNER_REPO} < scripts/gcp-vm/setup.sh'
must_pass "quoted runner repository value" "${base/'< scripts/gcp-vm/setup.sh'/'--repo="$GH_RUNNER_REPO" < scripts/gcp-vm/setup.sh'}"
mutate "unquoted braced Bitwarden value" vm-quote "< scripts/gcp-vm/setup.sh" '${GCP_VM_NAME} < scripts/gcp-vm/setup.sh'
mutate "second token use in vm-setup" vm-token '          DILU_KEYS:' '          T: ${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_KEYS:'
mutate "token on a step whose shell is plain bash" vm-token "shell: dilu-env bash" "shell: bash"
mutate "token on a step with no shell" vm-token "        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
" ""
mutate "token passed through with:" vm-token '          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}' '          token: ${{ secrets.BWS_ACCESS_TOKEN }}'
mutate "token in the checkout step" vm-token "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Run the VM script" "      - uses: actions/checkout@$sha # v7.0.1
        env:
          BWS_ACCESS_TOKEN: \${{ secrets.BWS_ACCESS_TOKEN }}
      - name: Run the VM script"
drop_line "vm-setup without the token line" vm-token '          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}'
must_pass "token in the test job is fine" "${base/'run: |
          for t'/'env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: |
          for t'}"


# 006: the image workflow. Jobs build and publish may lack a container, in this file only, under strict rules.
# The fixture is the plan's workflow shape in miniature. build holds no secret; publish holds the token in the
# env: of the login step only.
read -r -d '' img_base <<'EOF'
name: docker images

on:
  push:
    branches: [main]
    paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh', 'scripts/ci/image-inputs.sh', 'scripts/ci/dockerhub-login.sh']
  pull_request:
  workflow_dispatch:
    inputs:
      image:
        description: image folder name, empty for all
        required: false
        type: string

permissions:
  contents: read

concurrency:
  group: docker-images-${{ github.event_name == 'pull_request' && format('pr-{0}', github.ref) || github.run_id }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  build:
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    permissions:
      contents: read
    outputs:
      passed: ${{ steps.loop.outputs.passed }}
    steps:
      - uses: actions/checkout@@SHA@ # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 2
      - uses: docker/setup-buildx-action@@SHA@ # v4
      - name: Build and test the selected images
        id: loop
        env:
          EVENT: ${{ github.event_name }}
          BASE: ${{ github.event.before }}
          INPUT_IMAGE: ${{ inputs.image }}
        run: |
          failed=()
          passed=()
          while IFS= read -r name; do
            mapfile -t inputs < <(bash scripts/ci/image-inputs.sh "$name") || { failed+=("$name"); continue; }
            args=()
            for l in "${inputs[@]}"; do
              [[ $l == "arg "* ]] && args+=(--build-arg "${l#arg }")
            done
            if ! docker buildx build --load --provenance=false --build-arg "GIT_REVISION=$GITHUB_SHA" "${args[@]}" -t "$name:smoke" "docker-images/$name" </dev/null; then
              failed+=("$name")
              continue
            fi
            if [[ -f docker-images/$name/smoke.sh ]]; then
              bash "docker-images/$name/smoke.sh" "$name:smoke" </dev/null || { failed+=("$name"); continue; }
            else
              docker image inspect "$name:smoke" </dev/null >/dev/null || { failed+=("$name"); continue; }
            fi
            passed+=("$name")
          done < <(bash scripts/ci/detect-images.sh)
          df -h / >>"$GITHUB_STEP_SUMMARY"
          printf '%s\n' "${passed[@]}" >"$RUNNER_TEMP/passed.txt"
          echo "failed=${#failed[@]}" >>"$GITHUB_OUTPUT"
          echo "passed=${#passed[@]}" >>"$GITHUB_OUTPUT"
      - name: Save the passed images
        if: ${{ github.ref == 'refs/heads/main' && steps.loop.outputs.passed != '0' }}
        run: |
          dir=$RUNNER_TEMP/images
          mkdir -p "$dir"
          while IFS= read -r name; do
            docker save -o "$dir/$name.tar" "$name:smoke"
            echo "$name=$(docker image inspect --format '{{.Id}}' "$name:smoke")" >>"$dir/ids.txt"
            mapfile -t inputs < <(bash scripts/ci/image-inputs.sh "$name")
            for l in "${inputs[@]}"; do
              [[ $l == "tag "* ]] && echo "$name=${l#tag }" >>"$dir/tags.txt"
            done
          done <"$RUNNER_TEMP/passed.txt"
      - uses: actions/upload-artifact@@SHA@ # v4
        if: ${{ github.ref == 'refs/heads/main' && steps.loop.outputs.passed != '0' }}
        with:
          name: images
          path: ${{ runner.temp }}/images
          retention-days: 1
          if-no-files-found: error
          overwrite: true
      - name: Fail when an image failed
        if: ${{ steps.loop.outputs.failed != '0' }}
        run: exit 1

  build-honeygain:
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    permissions:
      contents: read
    outputs:
      passed: ${{ steps.loop.outputs.passed }}
      failed: ${{ steps.loop.outputs.failed }}
    steps:
      - uses: actions/checkout@@SHA@ # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 2
      - uses: docker/setup-qemu-action@@SHA@ # v3
        with:
          image: docker.io/tonistiigi/binfmt@sha256:@QD@
          platforms: arm64
          cache-image: false
      - uses: docker/setup-buildx-action@@SHA@ # v4
      - name: Build and test Honeygain when it is selected
        id: loop
        env:
          EVENT: ${{ github.event_name }}
        run: |
          images=$(bash scripts/ci/detect-images.sh)
          [[ $images == *honeygain* ]] || { echo "passed=0" >>"$GITHUB_OUTPUT"; echo "failed=0" >>"$GITHUB_OUTPUT"; exit 0; }
          args=()
          max=22000000
          while IFS= read -r l; do
            [[ $l == "maxsize "* ]] && max=${l#maxsize }
          done < <(bash scripts/ci/image-inputs.sh honeygain)
          docker buildx build --load --provenance=false --build-arg "GIT_REVISION=$GITHUB_SHA" "${args[@]}" -t honeygain:smoke docker-images/honeygain
          docker buildx build --load --provenance=false --platform linux/arm64 --build-arg "GIT_REVISION=$GITHUB_SHA" "${args[@]}" -t honeygain:smoke-arm64 docker-images/honeygain
          cid=$(docker create honeygain:smoke-arm64)
          size=$(docker export "$cid" | wc -c)
          ((size <= max)) || { echo "failed=1" >>"$GITHUB_OUTPUT"; echo "passed=0" >>"$GITHUB_OUTPUT"; exit 0; }
          bash docker-images/honeygain/smoke.sh honeygain:smoke
          echo "failed=0" >>"$GITHUB_OUTPUT"
          echo "passed=1" >>"$GITHUB_OUTPUT"
      - name: Save the image
        if: ${{ github.ref == 'refs/heads/main' && steps.loop.outputs.passed != '0' }}
        run: |
          docker save -o "$RUNNER_TEMP/images-honeygain/honeygain.tar" honeygain:smoke
          echo "honeygain=x" >>"$RUNNER_TEMP/images-honeygain/ids.txt"
      - uses: actions/upload-artifact@@SHA@ # v4
        if: ${{ github.ref == 'refs/heads/main' && steps.loop.outputs.passed != '0' }}
        with:
          name: images-honeygain
          path: ${{ runner.temp }}/images-honeygain
          retention-days: 1
          if-no-files-found: error
          overwrite: true

  publish:
    needs: [build, build-honeygain, build-packetstream]
    if: ${{ !cancelled() && github.ref == 'refs/heads/main' && ((needs.build.outputs.passed != '' && needs.build.outputs.passed != '0') || (needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0') || (needs.build-packetstream.outputs.passed != '' && needs.build-packetstream.outputs.passed != '0')) }}
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    environment: docker-hub
    permissions:
      contents: read
    env:
      DILU_RUNNER: docker.io/sudtanj/dilu-runner@sha256:@D1@
    steps:
      - uses: actions/checkout@@SHA@ # v7.0.1
        with:
          persist-credentials: false
      - uses: actions/download-artifact@@SHA@ # v4
        if: ${{ needs.build.outputs.passed != '' && needs.build.outputs.passed != '0' }}
        with:
          name: images
          path: ${{ runner.temp }}/images
      - uses: actions/download-artifact@@SHA@ # v4
        if: ${{ needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0' }}
        with:
          name: images-honeygain
          path: ${{ runner.temp }}/images-honeygain
      - name: Merge the two artifacts by name
        run: |
          : >"$RUNNER_TEMP/ids.txt"
          while IFS== read -r name id; do
            [[ $name != honeygain ]] && echo "$name=$id" >>"$RUNNER_TEMP/ids.txt"
          done <"$RUNNER_TEMP/images/ids.txt"
          while IFS== read -r name id; do
            [[ $name == honeygain ]] && echo "$name=$id" >>"$RUNNER_TEMP/ids.txt"
          done <"$RUNNER_TEMP/images-honeygain/ids.txt"
      - name: Load the images and check their IDs
        run: |
          while IFS== read -r name id; do
            [[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || continue
            docker load -i "$RUNNER_TEMP/images/$name.tar"
          done <"$RUNNER_TEMP/images/ids.txt"
      - name: Log in to Docker Hub
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - name: Push and verify
        run: |
          while IFS== read -r name id; do
            ref=docker.io/sudtanj/$name:sha-${GITHUB_SHA::12}
            docker tag "$id" "$ref"
            docker push "$ref"
            docker buildx imagetools inspect "$ref" --format '{{.Manifest.Digest}}'
          done <"$RUNNER_TEMP/images/ids.txt"
      - name: Push the extra tags
        run: |
          head=$(git ls-remote "https://github.com/$GITHUB_REPOSITORY" refs/heads/main) || head=""
          if [[ ${head%%[[:space:]]*} != "$GITHUB_SHA" ]]; then
            echo "extra tags skipped: GITHUB_SHA is not the head of main" >>"$GITHUB_STEP_SUMMARY"
            exit 0
          fi
          while IFS== read -r name tag; do
            [[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || continue
            [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || continue
            docker tag "$name:smoke" "docker.io/sudtanj/$name:$tag"
            docker push "docker.io/sudtanj/$name:$tag"
            docker buildx imagetools inspect "docker.io/sudtanj/$name:$tag" --format '{{.Manifest.Digest}}'
          done <"$RUNNER_TEMP/images/tags.txt"
      - name: Log out and inspect anonymously
        if: always()
        run: |
          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG
          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"
          echo done >>"$GITHUB_STEP_SUMMARY"
          while IFS== read -r name tag; do
            docker buildx imagetools inspect "docker.io/sudtanj/$name:$tag" >/dev/null
          done <"$RUNNER_TEMP/images/tags.txt"
EOF
img_base=${img_base//@SHA@/$sha}
img_base=${img_base//@D1@/$d1}
img_base=${img_base//@QD@/$(printf 'c%.0s' {1..64})}
img_base+=$'\n'

img_run() { # text
	clear_state
	scan_workflow "$image_workflow" <<<"$1"
	cross_check
}
img_pass() { # name text
	img_run "$2"
	if ((${#msgs[@]})); then
		echo "FAIL self-test: $1 should pass but got:"
		joined
		st_fail=1
	fi
}
img_fail() { # name tag text
	img_run "$3"
	if [[ "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
imutate() { # name tag old new
	local t=${img_base/"$3"/"$4"}
	if [[ $t == "$img_base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	img_fail "$1" "$2" "$t"
}
iall() { # name tag old new: replaces every match
	local t=${img_base//"$3"/"$4"}
	if [[ $t == "$img_base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	img_fail "$1" "$2" "$t"
}
idrop() { # name tag line
	local t=${img_base/"$3"$'\n'/}
	if [[ $t == "$img_base" ]]; then
		echo "FAIL self-test: $1 line not found in fixture (bad test)"
		st_fail=1
		return
	fi
	img_fail "$1" "$2" "$t"
}
build_part=${img_base%%$'\n'"  publish:"*}
publish_part=${img_base#*$'\n'"  publish:"}

img_pass "good image workflow" "$img_base"
img_pass "good image workflow, CRLF" "${img_base//$'\n'/$'\r\n'}"
guard="!cancelled() && github.ref == 'refs/heads/main' && ((needs.build.outputs.passed != '' && needs.build.outputs.passed != '0') || (needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0') || (needs.build-packetstream.outputs.passed != '' && needs.build-packetstream.outputs.passed != '0'))"
img_pass "publish if guard without the expression wrapper, in double quotes, with a comment" "${img_base/"if: \${{ $guard }}"/"if: ${guard//\'/\"} # main only"}"
img_pass "push branches as a block list" "${img_base/'    branches: [main]'/$'    branches:\n      - main'}"

# AC-014 and AC-025 of spec 002, invariant I1: the jobs may lack a container only in this file, under these names
must_fail "image workflow text under another file name" image-job-file "$img_base"
must_fail "build job in ci.yml-style file without a container" image-job-file "$no_vm"$'\n  build:\n    runs-on: ubuntu-24.04\n    steps: []\n'
must_fail "publish job in another file without a container" image-job-file "$no_vm"$'\n  publish:\n    runs-on: ubuntu-24.04\n    steps: []\n'
imutate "job named other than build or publish" image-job-name "  build:" "  compile:"
imutate "extra job without a container" image-job-name "  publish:" "  extra:
    runs-on: ubuntu-24.04
    steps: []

  publish:"

# permissions, checkout, pins (FR-013)
imutate "build with packages: write" image-perms "    permissions:
      contents: read
    outputs:" "    permissions:
      contents: read
      packages: write
    outputs:"
imutate "publish with packages: write" image-perms "    environment: docker-hub
    permissions:
      contents: read" "    environment: docker-hub
    permissions:
      contents: read
      packages: write"
imutate "publish with contents: write" image-perms "    permissions:
      contents: read
    env:" "    permissions:
      contents: write
    env:"
imutate "publish with an extra scope" image-perms "    permissions:
      contents: read
    env:" "    permissions:
      contents: read
      id-tok: write
    env:"
imutate "build without a permissions block" image-perms "    permissions:
      contents: read
    outputs:" "    outputs:"
imutate "publish without a permissions block" image-perms "    permissions:
      contents: read
    env:" "    env:"
imutate "id-token in an image job" id-token "      contents: read
    env:" "      contents: read
      id-token: write
    env:"
imutate "build timeout 15" image-timeout "timeout-minutes: 30" "timeout-minutes: 15"
imutate "publish timeout 30" image-timeout "timeout-minutes: 15" "timeout-minutes: 30"
idrop "publish without a timeout" image-timeout "    timeout-minutes: 15"
imutate "action pinned to a tag" sha-pin "actions/download-artifact@$sha # v4" "actions/download-artifact@v4"
imutate "buildx pinned to a branch" sha-pin "docker/setup-buildx-action@$sha # v4" "docker/setup-buildx-action@main"
imutate "upload-artifact pinned to a tag" sha-pin "actions/upload-artifact@$sha # v4" "actions/upload-artifact@v4"
imutate "build checkout without persist-credentials false" persist-credentials "          persist-credentials: false
          fetch-depth: 2" "          fetch-depth: 2"
imutate "publish checkout with persist-credentials true" persist-credentials "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: actions/download-artifact" "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: true
      - uses: actions/download-artifact"
imutate "build checkout without fetch-depth 2" image-build-text "          fetch-depth: 2
" ""
imutate "cache-from" cache "      - uses: docker/setup-buildx-action@$sha # v4" "      - uses: docker/setup-buildx-action@$sha # v4
        with:
          cache-from: x"
imutate "type=gha" cache "          failed=()" "          docker buildx build --cache type=gha .
          failed=()"
imutate "dilu-env shell in an image job" image-bitwarden "      - name: Save the passed images" "      - name: Save the passed images
        shell: dilu-env bash {0}"
imutate "DILU_KEYS in an image job" image-bitwarden "      - name: Save the passed images" "      - name: Save the passed images
        env:
          DILU_KEYS: X"
imutate "pull_request_target in the image workflow" pull-request-target "  pull_request:" "  pull_request_target:"
imutate "vars context in the image workflow" vars "          path: \${{ runner.temp }}/images
          retention-days: 1" "          path: \${{ vars.DIR }}
          retention-days: 1"

# rule 1 (AC-009, AC-011): BWS_ACCESS_TOKEN once, in publish, as the env: of the login step
imutate "token passed through with:" image-token '          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}' '          token: ${{ secrets.BWS_ACCESS_TOKEN }}'
imutate "token on the push step instead of the login step" image-token '      - name: Log in to Docker Hub
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - name: Push and verify' '      - name: Log in to Docker Hub
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - name: Push and verify
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}'
imutate "token in a second publish step" image-token '      - name: Load the images and check their IDs' '      - name: Load the images and check their IDs
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}'
imutate "token at job level of publish" image-token "    env:
      DILU_RUNNER:" '    env:
      BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
      DILU_RUNNER:'
imutate "token named in a run line" image-token '        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"' '        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER" "$BWS_ACCESS_TOKEN"'
imutate "no token at all" image-token '          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}' '          X: 1'
imutate "another secret in publish" secrets '          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}' '          BWS_ACCESS_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}'
imutate "GITHUB_TOKEN secret in publish" secrets "      - name: Push and verify" '      - name: Push and verify
        env:
          T: ${{ secrets.GITHUB_TOKEN }}'
imutate "token in the login step but a different script" image-token '        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"' '        run: echo login'

# rule 2 (AC-009): build has no environment and no secrets; no login, no push
imutate "build with an environment" image-build-env "    runs-on: ubuntu-24.04
    timeout-minutes: 30" "    runs-on: ubuntu-24.04
    timeout-minutes: 30
    environment: docker-hub"
imutate "build reads the token" image-build-secrets "          INPUT_IMAGE: \${{ inputs.image }}" '          INPUT_IMAGE: ${{ inputs.image }}
          T: ${{ secrets.BWS_ACCESS_TOKEN }}'
imutate "build reads another secret" image-build-secrets "          INPUT_IMAGE: \${{ inputs.image }}" '          INPUT_IMAGE: ${{ inputs.image }}
          T: ${{ secrets.OTHER }}'
imutate "build runs the login script" image-build-publish "      - name: Save the passed images" '      - name: Save the passed images
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"'
imutate "build runs docker login" image-build-publish "      - name: Save the passed images" "      - name: Save the passed images
        run: docker login docker.io -u x"
imutate "build pushes" image-build-publish "      - name: Save the passed images" "      - name: Save the passed images
        run: docker push x"
imutate "build with a job-level if" image-build-if "    runs-on: ubuntu-24.04
    timeout-minutes: 30" "    if: github.event_name == 'pull_request'
    runs-on: ubuntu-24.04
    timeout-minutes: 30"

# rule 3 (AC-011): publish runs from main, in docker-hub, after build, and runs no repository code but the login
imutate "publish without needs" image-publish-needs "    needs: [build, build-honeygain, build-packetstream]
" ""
imutate "publish needs another job" image-publish-needs "needs: [build, build-honeygain, build-packetstream]" "needs: [lint, build-honeygain, build-packetstream]"
imutate "publish needs only build" image-publish-needs "needs: [build, build-honeygain, build-packetstream]" "needs: build"
idrop "publish without environment" image-publish-env "    environment: docker-hub"
imutate "publish in the vm environment" image-publish-env "environment: docker-hub" "environment: vm"
idrop "publish without the if guard" publish-guard "    if: \${{ $guard }}"
imutate "publish guard on another branch" publish-guard "github.ref == 'refs/heads/main' && ((needs" "github.ref == 'refs/heads/dev' && ((needs"
imutate "publish guard without the ref test" publish-guard " && github.ref == 'refs/heads/main'" ""
imutate "publish guard weakened with || true" publish-guard "needs.build-packetstream.outputs.passed != '0')) }}" "needs.build-packetstream.outputs.passed != '0')) || true }}"
imutate "publish guard without the passed test" publish-guard " && ((needs.build.outputs.passed != '' && needs.build.outputs.passed != '0') || (needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0') || (needs.build-packetstream.outputs.passed != '' && needs.build-packetstream.outputs.passed != '0'))" ""
imutate "publish guard that forgets build-honeygain" publish-guard " || (needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0')" ""
imutate "publish guard without !cancelled()" publish-guard "!cancelled() && " ""
imutate "publish runs smoke.sh" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: bash docker-images/x/smoke.sh x'
imutate "publish runs docker build" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: docker build -t x .'
imutate "publish runs buildx build" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: docker buildx build -t x .'
imutate "publish runs another repository script" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: bash scripts/ci/detect-images.sh'
imutate "publish runs a script from scripts/gcp-vm" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: bash scripts/gcp-vm/runner.sh'
imutate "publish pushes latest" image-publish-code "            docker push \"\$ref\"" "            docker push \"\$ref\"
            docker push docker.io/sudtanj/\$name:latest"
imutate "push trigger without branches" publish-push "    branches: [main]
" ""
imutate "push trigger on two branches" publish-push "branches: [main]" "branches: [main, dev]"
imutate "push trigger on every branch" publish-push "branches: [main]" "branches: ['**']"
imutate "push trigger with branches-ignore" publish-push "    branches: [main]" "    branches-ignore: [dev]"
imutate "push trigger as a block list with another branch" publish-push "    branches: [main]" $'    branches:\n      - main\n      - dev'
imutate "no pull_request trigger" image-trigger "  pull_request:
" ""
# 007 FR-009: build reports on every pull request, so pull_request has no paths: filter; push keeps its filter
imutate "paths: back on pull_request" image-pr-paths "  pull_request:
" "  pull_request:
    paths: ['docker-images/**']
"
imutate "paths-ignore on pull_request" image-pr-paths "  pull_request:
" "  pull_request:
    paths-ignore: ['docs/**']
"
imutate "push without a paths filter" image-push-paths "    paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh', 'scripts/ci/image-inputs.sh', 'scripts/ci/dockerhub-login.sh']
" ""
imutate "push filter without image-inputs.sh" image-push-paths "'scripts/ci/image-inputs.sh', " ""
imutate "no workflow_dispatch trigger" image-trigger "  workflow_dispatch:" "  workflow_call:"

# rule 4 (FR-013): no ${{ inside a run: block
imutate "expression in a run block" image-run-expr "            docker tag \"\$id\" \"\$ref\"" '            docker tag "$name:smoke" "${{ github.sha }}"'
imutate "expression in a one-line run" image-run-expr '        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"' '        run: scripts/ci/dockerhub-login.sh "${{ env.X }}"'
imutate "expression in the build loop" image-run-expr '          failed=()' '          failed=("${{ inputs.image }}")'
img_pass "an expression in env: and with: is fine" "$img_base"

# rule 5: DILU_RUNNER is one digest-pinned dilu-runner and joins the one-digest check
imutate "DILU_RUNNER by tag" dilu-runner-pin "dilu-runner@sha256:$d1" "dilu-runner:latest"
imutate "DILU_RUNNER digest too short" dilu-runner-pin "sha256:$d1" "sha256:${d1:0:63}"
imutate "DILU_RUNNER another image" dilu-runner-pin "docker.io/sudtanj/dilu-runner@" "docker.io/library/ubuntu@"
imutate "DILU_RUNNER missing" dilu-runner-pin "      DILU_RUNNER: docker.io/sudtanj/dilu-runner@sha256:$d1
" ""
imutate "DILU_RUNNER twice in publish" dilu-runner-pin "      DILU_RUNNER:" "      DILU_RUNNER: docker.io/sudtanj/dilu-runner@sha256:$d1
      DILU_RUNNER:"
imutate "login step does not pass DILU_RUNNER" image-publish-text "scripts/ci/dockerhub-login.sh \"\$DILU_RUNNER\"" "scripts/ci/dockerhub-login.sh"
clear_state
scan_workflow fixture <<<"$no_vm"
scan_workflow "$image_workflow" <<<"${img_base//"$d1"/"$d2"}"
cross_check
if [[ "$(joined)" != *"[digest]"* ]]; then
	echo "FAIL self-test: DILU_RUNNER on another digest than ci.yml should fail with [digest], got: ${msgs[*]:-nothing}"
	st_fail=1
fi
clear_state
scan_workflow fixture <<<"$no_vm"
scan_workflow "$image_workflow" <<<"$img_base"
cross_check
if ((${#msgs[@]})); then
	echo "FAIL self-test: DILU_RUNNER on the same digest as ci.yml should pass, got: ${msgs[*]}"
	st_fail=1
fi

# rule 6 (AC-019): the default GH_RUNNER_DOCKERFILE path is a file
api_good='dockerfile=${GH_RUNNER_DOCKERFILE:-tests/repo.sh}'
api_msgs() { # text
	clear_state
	check_api_default fixture "$1"
	joined
}
[[ -z $(api_msgs "$api_good") ]] || { echo "FAIL self-test: an existing default path should pass"; st_fail=1; }
[[ $(api_msgs 'dockerfile=${GH_RUNNER_DOCKERFILE:-images/gh-runner/Dockerfile}') == *"[api-default]"* ]] ||
	{ echo "FAIL self-test: the old images/ default must fail"; st_fail=1; }
[[ $(api_msgs 'dockerfile=${GH_RUNNER_DOCKERFILE:-docker-images/no-such/Dockerfile}') == *"[api-default]"* ]] ||
	{ echo "FAIL self-test: a missing default path must fail"; st_fail=1; }
[[ $(api_msgs 'dockerfile=x') == *"[api-default]"* ]] || { echo "FAIL self-test: no default must fail"; st_fail=1; }

# rule 7 (AC-026): the concurrency group uses run_id outside pull requests; only pull requests cancel
imutate "group without run_id" image-concurrency "|| github.run_id }}" "|| github.ref }}"
imutate "group by ref only" image-concurrency "group: docker-images-\${{ github.event_name == 'pull_request' && format('pr-{0}', github.ref) || github.run_id }}" 'group: docker-images-${{ github.ref }}'
imutate "group ignores the event name" image-concurrency "github.event_name == 'pull_request' && format('pr-{0}', github.ref) || github.run_id" "github.run_id"
imutate "cancel-in-progress always" image-concurrency 'cancel-in-progress: ${{ github.event_name == '"'pull_request'"' }}' "cancel-in-progress: true"
imutate "cancel-in-progress never" image-concurrency 'cancel-in-progress: ${{ github.event_name == '"'pull_request'"' }}' "cancel-in-progress: false"
imutate "cancel-in-progress on push" image-concurrency "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" "cancel-in-progress: \${{ github.event_name == 'push' }}"
imutate "no concurrency block" image-concurrency "concurrency:" "x-concurrency:"

# rule 8 (AC-005): the build loop records a failure and goes on; no set -e, exit, break or return in it
imutate "build loop with set -e" image-loop "          failed=()
          passed=()" "          set -e
          failed=()
          passed=()"
imutate "build with set -eu" image-loop "          failed=()
          passed=()" "          set -eu
          failed=()
          passed=()"
imutate "build with set -o errexit" image-loop "          failed=()
          passed=()" "          set -o errexit
          failed=()
          passed=()"
imutate "build loop exits on a failed build" image-loop "              failed+=(\"\$name\")
              continue
            fi
            if [[ -f" "              failed+=(\"\$name\")
              exit 1
            fi
            if [[ -f"
imutate "build loop exits after a failed smoke test" image-loop '              bash "docker-images/$name/smoke.sh" "$name:smoke" </dev/null || { failed+=("$name"); continue; }' '              bash "docker-images/$name/smoke.sh" "$name:smoke" || exit 1'
imutate "build loop breaks" image-loop '              docker image inspect "$name:smoke" </dev/null >/dev/null || { failed+=("$name"); continue; }' '              docker image inspect "$name:smoke" >/dev/null || break'
iall "build loop never fills the failed list" image-loop 'failed+=' 'seen+='
imutate "no loop around buildx build" image-loop "          while IFS= read -r name; do
            mapfile -t inputs" "          if true; then
            mapfile -t inputs"

# AC-010: smoke.sh if present, else docker image inspect; the artifact is one day, and empty is an error
iall "no smoke.sh in build" image-build-text "smoke.sh" "check.sh"
imutate "no docker image inspect fallback" image-build-text '              docker image inspect "$name:smoke" </dev/null >/dev/null || { failed+=("$name"); continue; }' '              true'
imutate "artifact kept for 5 days" image-build-text "retention-days: 1" "retention-days: 5"
imutate "artifact upload may find nothing" image-build-text "          if-no-files-found: error
" ""
imutate "build does not write passed" image-build-text '          echo "passed=${#passed[@]}" >>"$GITHUB_OUTPUT"
' ""
imutate "build has no job outputs" image-build-text "    outputs:
      passed: \${{ steps.loop.outputs.passed }}
" ""
imutate "build does not call the detect script" image-build-text "bash scripts/ci/detect-images.sh" "ls docker-images"
imutate "build drops the GIT_REVISION argument" image-build-text '--build-arg "GIT_REVISION=$GITHUB_SHA" ' ""
imutate "artifact upload may conflict on re-run" image-build-text "          overwrite: true
" ""
imutate "buildx build may read the name list" image-loop ' "docker-images/$name" </dev/null; then' ' "docker-images/$name"; then'

# step order and live-behaviour text checks in publish (AC-003, 006, 007, 027)
imutate "no image ID check" image-publish-text "docker load" "docker import"
iall "publish does not re-validate names" image-publish-text '[[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || continue' 'true'
imutate "publish pushes with a wrong tag" image-publish-text 'sha-${GITHUB_SHA::12}' 'sha-${GITHUB_SHA}'
iall "publish does not read the digest back" image-publish-text "Manifest.Digest" "Manifest.Size"
iall "publish writes no summary" image-publish-text '>>"$GITHUB_STEP_SUMMARY"' '>>/dev/null'
imutate "publish never logs out" image-publish-text "          docker logout docker.io
" ""
imutate "publish keeps the Docker config" image-publish-text '          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG
' ""
imutate "login step after the push" image-order '      - name: Log in to Docker Hub
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - name: Push and verify
        run: |
          while IFS== read -r name id; do
            ref=docker.io/sudtanj/$name:sha-${GITHUB_SHA::12}
            docker tag "$id" "$ref"
            docker push "$ref"
            docker buildx imagetools inspect "$ref" --format '"'{{.Manifest.Digest}}'"'
          done <"$RUNNER_TEMP/images/ids.txt"' '      - name: Push and verify
        run: |
          while IFS== read -r name id; do
            ref=docker.io/sudtanj/$name:sha-${GITHUB_SHA::12}
            docker tag "$id" "$ref"
            docker push "$ref"
            docker buildx imagetools inspect "$ref" --format '"'{{.Manifest.Digest}}'"'
          done <"$RUNNER_TEMP/images/ids.txt"
      - name: Log in to Docker Hub
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"'
imutate "ID check moved after the login" image-order '      - name: Load the images and check their IDs
        run: |
          while IFS== read -r name id; do
            [[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || continue
            docker load -i "$RUNNER_TEMP/images/$name.tar"
          done <"$RUNNER_TEMP/images/ids.txt"
      - name: Log in to Docker Hub
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"' '      - name: Log in to Docker Hub
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
        run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - name: Load the images and check their IDs
        run: |
          while IFS== read -r name id; do
            [[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || continue
            docker load -i "$RUNNER_TEMP/images/$name.tar"
          done <"$RUNNER_TEMP/images/ids.txt"'
imutate "logout step without if: always()" image-logout "        if: always()
" ""
imutate "logout step only on success" image-logout "        if: always()" "        if: success()"
img_pass "logout step with always() in an expression is fine" "${img_base/"        if: always()"/'        if: ${{ always() }}'}"
imutate "logout removed" image-order '          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"' '          rm -rf "$DOCKER_CONFIG"'
# 007: the extra-tag loop after logout also inspects; these two rows drop it so they still test the sha- inspect alone
tag_inspect='            docker buildx imagetools inspect "docker.io/sudtanj/$name:$tag" >/dev/null'
tmp_t=${img_base/"$tag_inspect"/'            true'}
tmp_t=${tmp_t/'          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"
'/}
img_fail "no anonymous inspect after logout" image-order "$tmp_t"
tmp_t=${img_base/"$tag_inspect"/'            true'}
tmp_t=${tmp_t/'          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG
          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"'/'          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"
          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG'}
img_fail "anonymous inspect before logout" image-order "$tmp_t"
imutate "digest check before the push" image-order '            docker push "$ref"
            docker buildx imagetools inspect "$ref" --format '"'{{.Manifest.Digest}}'" '            docker buildx imagetools inspect "$ref" --format '"'{{.Manifest.Digest}}'"'
            docker push "$ref"'

# 022 S2: img_base with a second platform, the plan's shape in miniature
ma_base=$img_base
ma_add() { # old new
	local t=${ma_base/"$1"/"$2"}
	if [[ $t == "$ma_base" ]]; then
		echo "FAIL self-test: the multi-arch fixture lost the line: $1"
		st_fail=1
	fi
	ma_base=$t
}
ma_add '              [[ $l == "arg "* ]] && args+=(--build-arg "${l#arg }")
' '              [[ $l == "arg "* ]] && args+=(--build-arg "${l#arg }")
              [[ $l == "platform "* ]] && platform=${l#platform }
'
ma_add '          while IFS= read -r name; do
            mapfile' '          while IFS= read -r name; do
            [[ $name == honeygain ]] && continue
            mapfile'
ma_add '            passed+=("$name")
' '            if [[ -n $platform ]]; then
              docker buildx build --load --provenance=false --platform "$platform" --build-arg "GIT_REVISION=$GITHUB_SHA" "${args[@]}" -t "$name:smoke-arm64" "docker-images/$name" </dev/null || { failed+=("$name"); continue; }
              cid=$(docker create "$name:smoke-arm64" </dev/null) || { failed+=("$name"); continue; }
              size=$(docker export "$cid" </dev/null | wc -c)
              docker rm "$cid" </dev/null >/dev/null
              ((size <= 22000000)) || { failed+=("$name"); continue; }
            fi
            passed+=("$name")
'
ma_add '            docker save -o "$dir/$name.tar" "$name:smoke"
' '            docker save -o "$dir/$name.tar" "$name:smoke"
            docker save -o "$dir/$name.arm64.tar" "$name:smoke-arm64"
            echo "$name=$(docker image inspect --format '"'{{.Id}}'"' "$name:smoke-arm64")" >>"$dir/arm64.txt"
'
ma_add '            docker load -i "$RUNNER_TEMP/images/$name.tar"
' '            docker load -i "$RUNNER_TEMP/images/$name.tar"
            docker load -i "$RUNNER_TEMP/images/$name.arm64.tar"
            got=$(docker image inspect --format '"'{{.Id}}'"' "$name:smoke-arm64")
            grep_ids "$RUNNER_TEMP/images/arm64.txt" "$name=$got" || echo "$name" >>"$RUNNER_TEMP/rejected.txt"
'
ma_add '            docker push "$ref"
            docker buildx imagetools inspect "$ref" --format' '            docker push "$ref"
            docker push "$ref-amd64"
            docker push "$ref-arm64"
            docker buildx imagetools create -t "$ref" "docker.io/sudtanj/$name@$amd" \
              "docker.io/sudtanj/$name@$arm"
            docker buildx imagetools inspect --raw "$ref"
            docker buildx imagetools inspect "$ref" --format'
ma_add '{{.Manifest.Digest}}'"'"'
          done <"$RUNNER_TEMP/images/ids.txt"' '{{.Manifest.Digest}}'"'"'
          done <"$RUNNER_TEMP/ok.txt"'
ma_add '            docker tag "$name:smoke" "docker.io/sudtanj/$name:$tag"
' '            docker buildx imagetools create -t "docker.io/sudtanj/$name:$tag" "docker.io/sudtanj/$name@$manifest"
            docker tag "$name:smoke" "docker.io/sudtanj/$name:$tag"
'
ma_add '      - name: Log out and inspect anonymously' '      - name: Keep the Honeygain record
        run: echo x >"$RUNNER_TEMP/honeygain-digest"
      - uses: actions/upload-artifact@'"$sha"' # v7
        with:
          name: honeygain-digest
          path: ${{ runner.temp }}/honeygain-digest
          retention-days: 30
      - uses: actions/upload-artifact@'"$sha"' # v7
        with:
          name: tailscale-digest
          path: ${{ runner.temp }}/tailscale-digest
          retention-days: 30
      - name: Log out and inspect anonymously'

ma_add '      passed: ${{ steps.loop.outputs.passed }}
    steps:' '      passed: ${{ steps.loop.outputs.passed }}
      failed: ${{ steps.loop.outputs.failed }}
      artifact: ${{ steps.upload.outputs.artifact-id }}
    steps:'
ma_add '      - uses: actions/upload-artifact@'"$sha"' # v4
        if: ${{ github.ref == '\''refs/heads/main'\'' && steps.loop.outputs.passed != '\''0'\'' }}
        with:
          name: images
' '      - uses: actions/upload-artifact@'"$sha"' # v4
        id: upload
        if: ${{ github.ref == '\''refs/heads/main'\'' && steps.loop.outputs.passed != '\''0'\'' }}
        with:
          name: images
'
ma_add '      failed: ${{ steps.loop.outputs.failed }}
    steps:
      - uses: actions/checkout@'"$sha"' # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 2
      - uses: docker/setup-qemu' '      failed: ${{ steps.loop.outputs.failed }}
      version: ${{ steps.loop.outputs.version }}
      artifact: ${{ steps.upload-hg.outputs.artifact-id }}
    steps:
      - uses: actions/checkout@'"$sha"' # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 2
      - uses: docker/setup-qemu'
ma_add '      - uses: actions/upload-artifact@'"$sha"' # v4
        if: ${{ github.ref == '\''refs/heads/main'\'' && steps.loop.outputs.passed != '\''0'\'' }}
        with:
          name: images-honeygain
' '      - uses: actions/upload-artifact@'"$sha"' # v4
        id: upload-hg
        if: ${{ github.ref == '\''refs/heads/main'\'' && steps.loop.outputs.passed != '\''0'\'' }}
        with:
          name: images-honeygain
'
bk="      - uses: docker/setup-buildx-action@$sha # v4
        with:
          driver-opts: image=moby/buildkit:v0.1.0@sha256:$d1
"
ma_base=${ma_base//"      - uses: docker/setup-buildx-action@$sha # v4"$'\n'/"$bk"}
ma_add '          name: images
          path: ${{ runner.temp }}/images
      - uses: actions/download-artifact' '          artifact-ids: ${{ needs.build.outputs.artifact }}
          path: ${{ runner.temp }}/images
      - uses: actions/download-artifact'
ma_add '          name: images-honeygain
          path: ${{ runner.temp }}/images-honeygain
      - name: Merge' '          artifact-ids: ${{ needs.build-honeygain.outputs.artifact }}
          path: ${{ runner.temp }}/images-honeygain
        continue-on-error: true
      - name: Merge'
ma_add '      - name: Push and verify
        run: |
' '      - name: Push and verify
        id: push
        env:
          HG_VERSION: ${{ needs.build-honeygain.outputs.version }}
        run: |
          echo "honeygain=$HG_VERSION" >>"$RUNNER_TEMP/hg-tags.txt"
'
ma_add '      - name: Push the extra tags
        run: |' '      - name: Push the extra tags
        if: ${{ !cancelled() && steps.push.outcome != '\''skipped'\'' }}
        run: |'

ma_run() { # text
	img_run "$1"
	image_multiarch_rules "$image_workflow" "$1"
	image_honeygain_rules "$image_workflow" "$1"
}
ma_run "$ma_base"
if ((${#msgs[@]})); then
	echo "FAIL self-test: the two-platform workflow should pass but got:"
	joined
	st_fail=1
fi
mm() { # name tag old new [all]
	local t
	if [[ ${5-} == all ]]; then t=${ma_base//"$3"/"$4"}; else t=${ma_base/"$3"/"$4"}; fi
	if [[ $t == "$ma_base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	ma_run "$t"
	if [[ "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
mm "arm64 build line dropped" ma-tags 'docker buildx build --load --provenance=false --platform' 'true'
mm "both builds tagged :smoke" ma-tags '-t "$name:smoke-arm64"' '-t "$name:smoke"'
mm "arm64 build without --platform" ma-tags '--platform "$platform" ' ''
mm "arm64 build without the build args" ma-build '"${args[@]}" -t "$name:smoke-arm64"' '-t "$name:smoke-arm64"'
mm "arm64 build reads the name list" ma-build '"docker-images/$name" </dev/null || {' '"docker-images/$name" || {'
mm "platform lines ignored" ma-platform '"platform "' '"arch "'
mm "arm64 size unchecked" ma-size '22000000' '99000000'
mm "docker export reads the name list" image-loop 'docker export "$cid" </dev/null' 'docker export "$cid"'
mm "docker create reads the name list" image-loop '"$name:smoke-arm64" </dev/null) ||' '"$name:smoke-arm64") ||'
mm "arm64 failure breaks the loop" image-loop '((size <= 22000000)) || { failed+=("$name"); continue; }' '((size <= 22000000)) || break'
mm "arm64 failure returns" image-loop '((size <= 22000000)) || { failed+=("$name"); continue; }' '((size <= 22000000)) || return 1'
mm "arm64 failure exits" image-loop '((size <= 22000000)) || { failed+=("$name"); continue; }' '((size <= 22000000)) || exit 1'
mm "--push in build" ma-push-build '--load --provenance=false --platform' '--load --push --provenance=false --platform'
mm "registry output in build" ma-push-build '--load --provenance=false --platform' '--output type=registry --load --provenance=false --platform'
mm "arm64 ID unchecked" ma-id '--format '"'{{.Id}}'"' "$name:smoke-arm64")
            grep_ids' '--format '"'{{.Size}}'"' "$name:smoke-arm64")
            grep_ids'
mm "rejected entry still pushed" ma-rejected 'done <"$RUNNER_TEMP/ok.txt"' 'done <"$RUNNER_TEMP/images/ids.txt"'
mm "single-platform push of the version tag" ma-version-tag '            docker buildx imagetools create -t "docker.io/sudtanj/$name:$tag" "docker.io/sudtanj/$name@$manifest"
' ''
mm "manifest created from tags" ma-manifest '"docker.io/sudtanj/$name@$amd"' '"$ref-amd64"'
mm "version tag created from a tag" ma-manifest '"docker.io/sudtanj/$name@$manifest"' '"$ref"'
mm "--raw check dropped" ma-raw 'imagetools inspect --raw' 'imagetools inspect'
mm "no per-platform push" ma-push-platform '-amd64"' '-x86"'
mm "digest record missing" ma-record 'name: tailscale-digest' 'name: other'
mm "digest record kept one day" ma-record "/tailscale-digest
          retention-days: 30" "/tailscale-digest
          retention-days: 1"

# 023 S1 (AC-003, 005, 006): the Honeygain job, QEMU, the two downloads, the names and the record, one mutation each
mm "rejected entry pushed from the honeygain directory" ma-rejected 'done <"$RUNNER_TEMP/ok.txt"' 'done <"$RUNNER_TEMP/images-honeygain/ids.txt"'
mm "no build-honeygain job" hg-job "  build-honeygain:" "  build-other:"
mm "build builds honeygain" hg-skip '[[ $name == honeygain ]] && continue' true
mm "build names the honeygain folder" hg-skip '            passed+=("$name")' '            bash docker-images/honeygain/smoke.sh x </dev/null
            passed+=("$name")'
mm "QEMU pinned to a tag" qemu-pin "docker/setup-qemu-action@$sha # v3" "docker/setup-qemu-action@v3"
mm "QEMU image by tag" qemu-image "binfmt@sha256:" "binfmt:latest-"
mm "QEMU without an image" qemu-image "          image: docker.io/tonistiigi" "          other: docker.io/tonistiigi"
mm "QEMU for every platform" qemu-platforms "platforms: arm64" "platforms: all"
mm "QEMU image cache left on" qemu-cache "          cache-image: false
" ""
mm "QEMU image cache true" qemu-cache "cache-image: false" "cache-image: true"
mm "QEMU after buildx" qemu-order "      - uses: docker/setup-qemu-action@$sha # v3" "      - uses: docker/setup-buildx-action@$sha # v4
      - uses: docker/setup-qemu-action@$sha # v3"
mm "QEMU also in build" qemu-job "      - uses: docker/setup-buildx-action@$sha # v4" "      - uses: docker/setup-qemu-action@$sha # v3
      - uses: docker/setup-buildx-action@$sha # v4"
must_fail "QEMU in another workflow" qemu-job "$no_vm"$'\n  other:\n    runs-on: ubuntu-24.04\n    steps:\n      - uses: docker/setup-qemu-action@'"$sha"$'\n'
mm "build-honeygain reads a secret" hg-secrets "          images=\$(" '          echo ${{ secrets.BWS_ACCESS_TOKEN }}
          images=$('
mm "build-honeygain pushes" hg-publish '          cid=$(docker create honeygain:smoke-arm64)' '          docker push honeygain:smoke
          cid=$(docker create honeygain:smoke-arm64)'
mm "build-honeygain with the wrong artifact name" hg-text "name: images-honeygain
          path" "name: images2
          path"
mm "build-honeygain without the build args" hg-build '"${args[@]}" -t honeygain:smoke-arm64' "-t honeygain:smoke-arm64"
mm "build-honeygain ignores maxsize" hg-size "maxsize" "size" all
mm "publish merges without a name check" hg-names '= honeygain ]] && echo' '= x ]] && echo' all
mm "publish downloads every artifact" hg-download "          artifact-ids: \${{ needs.build-honeygain.outputs.artifact }}" "          pattern: images*"
mm "download by name" hg-download "artifact-ids: \${{ needs.build.outputs.artifact }}" "name: images"
mm "artifact id of another step" hg-artifact-id "steps.upload.outputs.artifact-id" "steps.loop.outputs.artifact-id"
mm "honeygain downloaded over the other images" hg-download "path: \${{ runner.temp }}/images-honeygain
        continue" "path: \${{ runner.temp }}/images
        continue"
mm "unconditional download" hg-download-if "        if: \${{ needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0' }}
        with:" "        with:"
mm "download guarded by the other job" hg-download-if "        if: \${{ needs.build.outputs.passed != '' && needs.build.outputs.passed != '0' }}" "        if: \${{ needs.build-honeygain.outputs.passed != '' && needs.build-honeygain.outputs.passed != '0' }}"
mm "honeygain download may not fail" hg-download-continue "
        continue-on-error: true" ""
mm "build without the failed output" hg-failed "      failed: \${{ steps.loop.outputs.failed }}
      artifact: \${{ steps.upload.outputs" "      artifact: \${{ steps.upload.outputs"
mm "buildkit unpinned" buildkit-pin "          driver-opts: image=moby/buildkit:v0.1.0@sha256:$d1
" ""
mm "buildkit by tag" buildkit-pin "moby/buildkit:v0.1.0@sha256:$d1" "moby/buildkit:v0.1.0"
mm "tag step skipped after a failed push" hg-tag-if "        if: \${{ !cancelled() && steps.push.outcome != 'skipped' }}
" ""
mm "tag step runs without a push" hg-tag-if "steps.push.outcome != 'skipped'" "steps.push.outcome != 'x'"
mm "honeygain version not from a job output" hg-tags "needs.build-honeygain.outputs.version" "needs.build-honeygain.outputs.passed"
mm "honeygain version from the artifact id" hg-tags "needs.build-honeygain.outputs.version" "needs.build-honeygain.outputs.artifact"
mm "honeygain version output not declared" hg-tags "      version: \${{ steps.loop.outputs.version }}
" ""
mm "no honeygain record" hg-record "name: honeygain-digest" "name: other-digest"
mm "honeygain record kept one day" hg-record "          path: \${{ runner.temp }}/honeygain-digest
          retention-days: 30" "          path: \${{ runner.temp }}/honeygain-digest
          retention-days: 1"
# 023 FR-020: the constitution text rules
con_good='### II. CI Secrets Come From Bitwarden Only
The Honeygain password.
The PacketStream CID.
### III. Next
opi-apply tailscale-versions.yml feiyi-versions.yml scope FR-021 bot/feiyi-versions Loki .github/workflows/opi-health.yml
tests/golden/opi-health.yml .github/workflows/opi-tailscale.yml tests/golden/opi-tailscale.yml build-honeygain
setup-qemu-action binfmt opi-honeygain.yml tests/golden/opi-honeygain.yml scripts/opi/honeygain.sh
tests/golden/honeygain.sh scripts/opi/earn-net.sh tests/golden/earn-net.sh honeygain-versions.yml honeygain-apply
build-packetstream opi-packetstream.yml tests/golden/opi-packetstream.yml scripts/opi/packetstream.sh
packetstream-versions.yml packetstream-apply
**Version**: 2.8.0'
con_bad() { # old new
	local t=${con_good/"$1"/"$2"}
	clear_state
	constitution_rules fixture "$t"
	[[ $t != "$con_good" && "$(joined)" == *"[constitution]"* ]] || { echo "FAIL self-test: a constitution without $1 should fail"; st_fail=1; }
}
clear_state
constitution_rules fixture "$con_good"
((${#msgs[@]} == 0)) || { echo "FAIL self-test: the good constitution should pass: ${msgs[*]}"; st_fail=1; }
for w in 2.8.0 build-packetstream packetstream-versions.yml "The PacketStream CID." scripts/opi/earn-net.sh tests/golden/earn-net.sh build-honeygain setup-qemu-action binfmt tests/golden/opi-honeygain.yml scripts/opi/honeygain.sh tests/golden/honeygain.sh \
	honeygain-versions.yml honeygain-apply "The Honeygain password."; do
	con_bad "$w" x
done

# 024 P1: the PacketStream job rules, one mutation each
ps_good='jobs:
  build:
    steps:
      - run: |
          while read -r name; do
            [[ $name == packetstream ]] && continue
            docker buildx build --load "docker-images/$name"
          done
  build-packetstream:
    steps:
      - uses: docker/setup-qemu-action@@SHA@ # v4
        with:
          image: docker.io/tonistiigi/binfmt@sha256:@D@
          platforms: arm64
          cache-image: false
      - run: |
          bash docker-images/packetstream/test.sh
          bash docker-images/packetstream/upstream.sh
          bash docker-images/packetstream/fetch.sh
          docker buildx build --load docker-images/packetstream
  publish:
    needs: [build, build-honeygain, build-packetstream]
    steps:
      - uses: actions/download-artifact@@SHA@ # v8
        with:
          artifact-ids: ${{ needs.build-packetstream.outputs.artifact }}
          path: ${{ runner.temp }}/images-packetstream
      - run: bash docker-images/packetstream/upstream.sh
      - run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - uses: actions/upload-artifact@@SHA@ # v7
        with:
          name: packetstream-digest
          retention-days: 30
'
printf -v t '%040d' 0
ps_good=${ps_good//@SHA@/$t}
printf -v t '%064d' 0
ps_good=${ps_good//@D@/$t}
clear_state
image_packetstream_rules fixture "$ps_good"
((${#msgs[@]} == 0)) || { echo "FAIL self-test: the good packetstream workflow should pass: ${msgs[*]}"; st_fail=1; }
psm() { # tag old new
	local t=${ps_good/"$2"/"$3"}
	clear_state
	image_packetstream_rules fixture "$t"
	[[ $t != "$ps_good" && "$(joined)" == *"[$1]"* ]] || { echo "FAIL self-test: replacing '$2' should fail with [$1], got: ${msgs[*]:-nothing}"; st_fail=1; }
}
psm ps-job '  build-packetstream:' '  build-other:'
psm ps-test '          bash docker-images/packetstream/test.sh
' ''
psm ps-test 'bash docker-images/packetstream/test.sh
          bash docker-images/packetstream/upstream.sh' 'bash docker-images/packetstream/upstream.sh
          bash docker-images/packetstream/test.sh'
psm ps-fetch '          bash docker-images/packetstream/fetch.sh
' ''
psm ps-skip '[[ $name == packetstream ]] && continue' 'true'
psm ps-skip '          done
' '          done
          bash docker-images/packetstream/smoke.sh x
'
psm ps-secrets 'bash docker-images/packetstream/test.sh' 'echo ${{ secrets.X }}; bash docker-images/packetstream/test.sh'
psm ps-publish 'bash docker-images/packetstream/fetch.sh' 'bash docker-images/packetstream/fetch.sh; docker push x'
psm ps-qemu 'binfmt@sha256:' 'binfmt:'
psm ps-qemu 'platforms: arm64' 'platforms: all'
psm ps-qemu 'cache-image: false' 'cache-image: true'
psm ps-needs 'needs: [build, build-honeygain, build-packetstream]' 'needs: [build, build-honeygain]'
psm ps-download 'needs.build-packetstream.outputs.artifact' 'needs.build.outputs.artifact'
psm ps-resolve '      - run: bash docker-images/packetstream/upstream.sh
      - run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
' '      - run: scripts/ci/dockerhub-login.sh "$DILU_RUNNER"
      - run: bash docker-images/packetstream/upstream.sh
'
psm ps-record 'retention-days: 30' 'retention-days: 1'

# the login script's text (AC-003, 006, 007, 027, 028)
read -r -d '' login_base <<'EOF'
#!/usr/bin/bash
set -euo pipefail
umask 077
out=$(docker run --rm --cap-drop ALL --security-opt no-new-privileges -e BWS_ACCESS_TOKEN --entrypoint /usr/local/bin/bws "$1" secret list -o json)
token=$(printf '%s' "$out" | jq -r '.[] | select(.key == "DOCKERHUB_TOKEN") | .value')
echo "::add-mask::$token"
cfg=$RUNNER_TEMP/docker-cfg
DOCKER_CONFIG=$cfg
echo "DOCKER_CONFIG=$cfg" >>"$GITHUB_ENV"
printf '%s' "$token" | docker login docker.io -u sudtanj --password-stdin
EOF
login_msgs() { # text
	clear_state
	check_login_script fixture "$1"
	joined
}
login_bad() { # name tag text
	[[ $(login_msgs "$3") == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2]"; st_fail=1; }
}
[[ -z $(login_msgs "$login_base") ]] || { echo "FAIL self-test: the good login script should pass: $(login_msgs "$login_base")"; st_fail=1; }
login_bad "no --password-stdin" login-text "${login_base/--password-stdin/-p x}"
login_bad "no ::add-mask::" login-text "${login_base/::add-mask::/mask }"
login_bad "no --cap-drop ALL" login-text "${login_base/--cap-drop ALL/}"
login_bad "no-new-privileges missing" login-text "${login_base/--security-opt no-new-privileges/}"
login_bad "bws path missing" login-text "${login_base//\/usr\/local\/bin\/bws/bws}"
login_bad "no umask 077" login-text "${login_base/umask 077/umask 022}"
login_bad "no DOCKERHUB_TOKEN key check" login-text "${login_base//DOCKERHUB_TOKEN/OTHER}"
login_bad "no DOCKER_CONFIG" login-text "${login_base//DOCKER_CONFIG/CFG}"
login_bad "no GITHUB_ENV" login-text "${login_base/GITHUB_ENV/GITHUB_OUT}"
login_bad "wrong user" login-text "${login_base/-u sudtanj/-u root}"
login_bad "set -x" login-text "${login_base/set -euo pipefail/set -euxo pipefail}"
login_bad "set -x on its own line" login-text "${login_base/umask 077/umask 077$'\n'set -x}"
login_bad "set -o xtrace" login-text "${login_base/umask 077/umask 077$'\n'set -o xtrace}"
login_bad "mask after the login" login-order "${login_base/echo \"::add-mask::\$token\"/}"$'\n''echo "::add-mask::$token"'
login_bad "umask after the Docker config" login-order "${login_base/umask 077$'\n'/}"$'\numask 077'


# =============================================================================================================
# 007 (specs/007-feiyi-image, plan Tests and D10): build, publish, scope, checker workflow, curl, feiyi folder
# =============================================================================================================

# --- docker-images.yml: build calls image-inputs.sh, tags.txt on main only, df -h; publish pushes the extra tags ---
iall "build never calls image-inputs.sh" image-build-inputs "bash scripts/ci/image-inputs.sh" "ls docker-images"
imutate "build drops the validated arguments" image-build-inputs '"${args[@]}" ' ""
iall "build never writes tags.txt" image-build-inputs "tags.txt" "tag.txt"
imutate "tags.txt written in a step that runs on every ref" image-build-tags '          df -h / >>"$GITHUB_STEP_SUMMARY"' '          df -h / >>"$GITHUB_STEP_SUMMARY"
          echo x >>"$RUNNER_TEMP/tags.txt"'
imutate "build without the df -h line" image-build-df '          df -h / >>"$GITHUB_STEP_SUMMARY"' "          true"
imutate "publish names latest literally" image-publish-code 'echo done >>"$GITHUB_STEP_SUMMARY"' 'echo latest >>"$GITHUB_STEP_SUMMARY"'
iall "publish ignores tags.txt" image-publish-tags 'images/tags.txt' 'images/ids.txt'
imutate "publish has no head-of-main check" image-publish-tags 'head=$(git ls-remote "https://github.com/$GITHUB_REPOSITORY" refs/heads/main) || head=""' 'head=$GITHUB_SHA'
imutate "publish compares nothing with GITHUB_SHA" image-publish-tags 'if [[ ${head%%[[:space:]]*} != "$GITHUB_SHA" ]]; then' 'if false; then'
imutate "publish does not re-validate the extra tags" image-publish-tags '            [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || continue
' ""
imutate "extra tags are not digest-compared" image-publish-tags "            docker buildx imagetools inspect \"docker.io/sudtanj/\$name:\$tag\" --format '{{.Manifest.Digest}}'" "            true"
imutate "the anonymous inspect skips the extra tags" image-publish-tags '            docker buildx imagetools inspect "docker.io/sudtanj/$name:$tag" >/dev/null' "            true"
xt=${img_base#*$'      - name: Push the extra tags\n'}
xt=${xt%%'      - name: Log out and inspect anonymously'*}
xt=$'      - name: Push the extra tags\n'$xt
tmp_t=${img_base/"$xt"/}
tmp_t=${tmp_t/'      - name: Push and verify'/"$xt"'      - name: Push and verify'}
[[ $tmp_t != "$img_base" ]] || { echo "FAIL self-test: the reordered publish fixture did not change (bad test)"; st_fail=1; }
img_fail "extra tags pushed before the sha- tag" image-publish-tags "$tmp_t"
img_pass "a publish step whose tag loop sits in the same step as the check passes" "$img_base"

# --- D10: the job scope of ci.yml may lack a dilu-runner container, and only it ------------------------------
IFS= read -r -d '' scope_job <<EOF

  scope:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false
      - name: Only the two feiyi files may change on the bump branch
        env:
          HEAD_REF: \${{ github.head_ref || github.ref_name }}
        run: |
          [[ \$HEAD_REF == bot/feiyi-versions ]] || exit 0
          changed=\$(git diff --name-only --no-renames origin/main...HEAD)
          [[ \$changed == \$'docker-images/feiyi/tags\ndocker-images/feiyi/versions.env' ]]
EOF
scope_job+=$'\n'
# 022 S5: the job opi-apply, a job of ci.yml without a container
IFS= read -r -d '' opi_job <<EOF

  opi-apply:
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Run the real apply against a throwaway control server
        run: sudo --preserve-env=GITHUB_ACTIONS bash tests/integration/opi-apply.sh
EOF
opi_job+=$'\n'
# 023 S3: the same job for the Honeygain script
hg_job=${opi_job//opi-apply/honeygain-apply}
ps_job=${opi_job//opi-apply/packetstream-apply}
ci_base=${base/"  schedule:"/"  workflow_dispatch:
  schedule:"}$scope_job$opi_job$hg_job$ps_job
ci_run() {
	clear_state
	scan_workflow "$ci_workflow" <<<"$1"
	cross_check
}
ci_pass() {
	ci_run "$2"
	if ((${#msgs[@]})); then
		echo "FAIL self-test: $1 should pass but got:"
		joined
		st_fail=1
	fi
}
ci_fail() { # name tag text
	ci_run "$3"
	if [[ "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
cmut() { # name tag old new
	local t=${ci_base/"$3"/"$4"}
	if [[ $t == "$ci_base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	ci_fail "$1" "$2" "$t"
}
ci_pass "good ci.yml with workflow_dispatch and a scope job without a container" "$ci_base"
ci_pass "good ci.yml, CRLF" "${ci_base//$'\n'/$'\r\n'}"
ci_fail "ci.yml without a scope job" scope-job "${base/"  schedule:"/"  workflow_dispatch:
  schedule:"}"
ci_fail "ci.yml with a scope job but no workflow_dispatch" ci-dispatch "${base}${scope_job}"
ci_fail "ci.yml with another job without a container" pin "$ci_base"$'\n  lint:\n    runs-on: ubuntu-24.04\n    steps: []\n'
ci_fail "a second no-container job in ci.yml (scope2)" pin "$ci_base"$'\n  scope2:\n    runs-on: ubuntu-24.04\n    steps: []\n'
ci_fail "build in ci.yml without a container" image-job-file "$ci_base"$'\n  build:\n    runs-on: ubuntu-24.04\n    steps: []\n'
cmut "the test job loses its container" pin "    timeout-minutes: 10
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1
      options: --user 1001" "    timeout-minutes: 10"
ci_fail "scope is defined twice" yaml "$ci_base$scope_job"
must_fail "scope without a container in another workflow file" pin "$no_vm$scope_job"
clear_state
scan_workflow .github/workflows/other.yml <<<"$no_vm$scope_job"
if [[ "$(joined)" != *"[pin]"* ]]; then
	echo "FAIL self-test: scope in .github/workflows/other.yml should fail with [pin], got: ${msgs[*]:-nothing}"
	st_fail=1
fi
clear_state
scan_workflow "$image_workflow" <<<"${img_base%$'\n'}$scope_job"
if [[ "$(joined)" != *"[image-job-name]"* ]]; then
	echo "FAIL self-test: scope in the image workflow should fail with [image-job-name], got: ${msgs[*]:-nothing}"
	st_fail=1
fi
# the opi-apply job's own rules (022 FR-023, FR-027)
omut() { # name tag old new (in the opi-apply job only)
	local t=${opi_job/"$3"/"$4"}
	if [[ $t == "$opi_job" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	ci_fail "$1" "$2" "${ci_base/"$opi_job"/"$t"}"
}
ci_fail "ci.yml without an opi-apply job" opi-job "${ci_base/"$opi_job"/}"
ci_fail "another name for the opi-apply job" pin "${ci_base/  opi-apply:/  opi-apply2:}"
ci_fail "opi-apply is defined twice" yaml "$ci_base$opi_job"
must_fail "opi-apply without a container in another workflow file" pin "$no_vm$opi_job"
omut "opi-apply on ubuntu-latest" opi-runner "runs-on: ubuntu-24.04" "runs-on: ubuntu-latest"
omut "opi-apply self-hosted" opi-runner "runs-on: ubuntu-24.04" "runs-on: self-hosted"
omut "opi-apply with contents: write" opi-perms "contents: read" "contents: write"
omut "opi-apply with an extra permission" opi-perms "contents: read" $'contents: read\n      packages: write'
omut "opi-apply without permissions" opi-perms $'    permissions:\n      contents: read\n' ""
omut "opi-apply reads the Bitwarden token" opi-secrets "    steps:" $'    env:\n      T: ${{ secrets.BWS_ACCESS_TOKEN }}\n    steps:'
omut "opi-apply reads all secrets" opi-secrets "    steps:" $'    env:\n      T: ${{ toJSON(secrets) }}\n    steps:'
omut "opi-apply with the workflow token" opi-token "    steps:" $'    env:\n      GH_TOKEN: ${{ github.token }}\n    steps:'
omut "opi-apply without a timeout" opi-timeout $'    timeout-minutes: 20\n' ""
omut "opi-apply timeout 30" opi-timeout "timeout-minutes: 20" "timeout-minutes: 30"
omut "opi-apply in a container" opi-container "    steps:" $'    container:\n      image: docker.io/sudtanj/dilu-runner@sha256:'"$d1"$'\n    steps:'
omut "opi-apply in an environment" opi-env "    steps:" $'    environment: vm\n    steps:'
omut "opi-apply with a job-level if:" opi-if "    steps:" $'    if: github.event_name == \'push\'\n    steps:'
omut "opi-apply that cannot fail" opi-continue "    steps:" $'    continue-on-error: true\n    steps:'
omut "opi-apply runs something else" opi-run "tests/integration/opi-apply.sh" "tests/opi-tailscale.sh"
omut "opi-apply ignores the harness result" opi-run "tests/integration/opi-apply.sh" "tests/integration/opi-apply.sh || true"
# the scope job's own rules (AC-020, D9)
cmut "scope runs on ubuntu-latest" scope-runner "    runs-on: ubuntu-24.04
    timeout-minutes: 5" "    runs-on: ubuntu-latest
    timeout-minutes: 5"
cmut "scope with permissions contents: write" scope-perms "    timeout-minutes: 5
    permissions:
      contents: read" "    timeout-minutes: 5
    permissions:
      contents: write"
cmut "scope with an extra permission" scope-perms "    timeout-minutes: 5
    permissions:
      contents: read" "    timeout-minutes: 5
    permissions:
      contents: read
      pull-requests: write"
cmut "scope without a permissions block" scope-perms "    timeout-minutes: 5
    permissions:
      contents: read
" "    timeout-minutes: 5
"
cmut "scope with a dilu-runner container" scope-container "    timeout-minutes: 5
    permissions:
      contents: read" "    timeout-minutes: 5
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1
    permissions:
      contents: read"
cmut "scope with a container in another form" scope-container "    timeout-minutes: 5
    permissions:
      contents: read" "    timeout-minutes: 5
    container: ubuntu:24.04
    permissions:
      contents: read"
# critic nit (b): the scope job has no secrets., no environment: and no GH_TOKEN
cmut "scope reads secrets.BWS_ACCESS_TOKEN" scope-secrets "          HEAD_REF: \${{ github.head_ref || github.ref_name }}" "          HEAD_REF: \${{ github.head_ref || github.ref_name }}
          T: \${{ secrets.BWS_ACCESS_TOKEN }}"
cmut "scope reads secrets.GITHUB_TOKEN" scope-secrets "          HEAD_REF: \${{ github.head_ref || github.ref_name }}" "          HEAD_REF: \${{ github.head_ref || github.ref_name }}
          T: \${{ secrets.GITHUB_TOKEN }}"
cmut "scope reads another secret in a with: block" scope-secrets "          fetch-depth: 0" "          fetch-depth: 0
          token: \${{ secrets.PAT }}"
cmut "scope uses an environment" scope-env "    timeout-minutes: 5
    permissions:" "    timeout-minutes: 5
    environment: vm
    permissions:"
cmut "scope uses an environment (docker-hub)" scope-env "    timeout-minutes: 5
    permissions:" "    timeout-minutes: 5
    environment: docker-hub
    permissions:"
cmut "scope sets GH_TOKEN in a step env" scope-token "          HEAD_REF: \${{ github.head_ref || github.ref_name }}" "          HEAD_REF: \${{ github.head_ref || github.ref_name }}
          GH_TOKEN: \${{ github.token }}"
cmut "scope sets GH_TOKEN at job level" scope-token "    timeout-minutes: 5
    permissions:" "    timeout-minutes: 5
    env:
      GH_TOKEN: \${{ github.token }}
    permissions:"
cmut "scope runs gh with GH_TOKEN named in the script" scope-token "[[ \$HEAD_REF == bot/feiyi-versions ]] || exit 0" "[[ \$HEAD_REF == bot/feiyi-versions ]] || exit 0
          export GH_TOKEN=x"
cmut "scope with a job-level if" scope-if "    runs-on: ubuntu-24.04
    timeout-minutes: 5" "    if: github.event_name == 'pull_request'
    runs-on: ubuntu-24.04
    timeout-minutes: 5"
cmut "scope with an expression in the run block" scope-run-expr "[[ \$HEAD_REF == bot/feiyi-versions ]] || exit 0" "[[ \${{ github.head_ref }} == bot/feiyi-versions ]] || exit 0"
cmut "scope runs a repository script" scope-script "          changed=\$(git diff --name-only --no-renames origin/main...HEAD)" "          bash scripts/ci/scope.sh
          changed=\$(git diff --name-only --no-renames origin/main...HEAD)"
cmut "scope without a full history" scope-text "          fetch-depth: 0
" ""
cmut "scope checkout without persist-credentials false" persist-credentials "          fetch-depth: 0
          persist-credentials: false" "          fetch-depth: 0"
cmut "scope that does not read HEAD_REF the safe way" scope-text "          HEAD_REF: \${{ github.head_ref || github.ref_name }}" "          X: 1"
cmut "scope without the bot branch name" scope-text "bot/feiyi-versions" "bot/other"
cmut "scope without the diff command" scope-text "git diff --name-only --no-renames origin/main...HEAD" "git diff --name-only --no-renames HEAD"
cmut "scope without the tags path" scope-text "docker-images/feiyi/tags" "docker-images/feiyi/tagz"
cmut "scope without the versions.env path" scope-text "docker-images/feiyi/versions.env" "docker-images/feiyi/versions.txt"
cmut "scope with id-token" id-token "    permissions:
      contents: read
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          fetch-depth: 0" "    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          fetch-depth: 0"
cmut "ci.yml reads vars.FEIYI_AUTOMERGE (only the checker may)" vars "          HEAD_REF: \${{ github.head_ref || github.ref_name }}" "          HEAD_REF: \${{ vars.FEIYI_AUTOMERGE }}"

# 023 S2a: no tailscale branch comes back, and no script runs
cmut "scope knows a tailscale branch again" scope-text "bot/feiyi-versions ]] ||" "bot/feiyi-versions || \$HEAD_REF == bot/tailscale-version ]] ||"
cmut "scope runs a script" scope-script "          [[ \$HEAD_REF == bot/feiyi-versions" "          bash scripts/opi/tailscale.sh
          [[ \$HEAD_REF == bot/feiyi-versions"

# --- 022 S3: the daily tailscale bump workflow ----------------------------------------------------------------
IFS= read -r -d '' tv_base <<EOT
name: tailscale versions

on:
  schedule:
    - cron: '43 4 * * *'
  workflow_dispatch:

permissions: {}

concurrency:
  group: tailscale-versions
  cancel-in-progress: false

jobs:
  check:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    permissions:
      contents: read
      actions: write
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Dispatch a build when upstream changed
        env:
          GH_TOKEN: \${{ github.token }}
          REPO: \${{ github.repository }}
        run: |
          scripts/ci/image-update.sh tailscale
EOT
tv_run() {
	clear_state
	scan_workflow "$tailscale_workflow" <<<"$1"
	cross_check
}
tv_pass() {
	tv_run "$2"
	if ((${#msgs[@]})); then
		echo "FAIL self-test: $1 should pass but got:"
		joined
		st_fail=1
	fi
}
tvm() { # name tag old new
	local t=${tv_base/"$3"/"$4"}
	if [[ $t == "$tv_base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	tv_run "$t"
	if [[ "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
tv_pass "good bump workflow" "$tv_base"
tv_pass "good bump workflow, CRLF" "${tv_base//$'\n'/$'\r\n'}"
tvm "another cron" tv-trigger "'43 4 * * *'" "'43 5 * * *'"
tvm "a second cron" tv-trigger "    - cron: '43 4 * * *'" "    - cron: '43 4 * * *'
    - cron: '13 9 * * *'"
tvm "no dispatch" tv-trigger "  workflow_dispatch:
" ""
tvm "a pull_request trigger" tv-trigger "  workflow_dispatch:" "  workflow_dispatch:
  pull_request:"
tvm "a push trigger" tv-trigger "  workflow_dispatch:" "  workflow_dispatch:
  push:"
tvm "workflow permissions with a scope" tv-perms "permissions: {}" "permissions:
  contents: read"
tvm "an extra job permission" tv-perms "      actions: write" "      actions: write
      packages: write"
tvm "no actions permission" tv-perms "      actions: write
" ""
tvm "contents write" tv-perms "contents: read" "contents: write"
tvm "pull requests" tv-perms "      actions: write" "      actions: write
      pull-requests: write"
tvm "a secret" tv-secrets "          REPO: \${{ github.repository }}" "          REPO: \${{ github.repository }}
          T: \${{ secrets.BWS_ACCESS_TOKEN }}"
tvm "a container" tv-container "    timeout-minutes: 20" "    timeout-minutes: 20
    container: ubuntu:24.04"
tvm "an environment" tv-env "    timeout-minutes: 20" "    timeout-minutes: 20
    environment: vm"
tvm "no main guard" tv-if "    if: github.ref == 'refs/heads/main'
" ""
tvm "a weakened guard" tv-if "refs/heads/main'" "refs/heads/main' || true"
tvm "timeout 30" tv-timeout "timeout-minutes: 20" "timeout-minutes: 30"
tvm "no concurrency group" tv-concurrency "group: tailscale-versions" "group: other"
tvm "cancel in progress" tv-concurrency "cancel-in-progress: false" "cancel-in-progress: true"
tvm "a second job" tv-job "  check:" "  other:
    runs-on: ubuntu-24.04
  check:"
tvm "another job name without a container" pin "  check:" "  bump:"
tvm "no GH_TOKEN" tv-env-vars "          GH_TOKEN: \${{ github.token }}
" ""
tvm "no REPO" tv-env-vars "          REPO: \${{ github.repository }}
" ""
tvm "a git push" tv-git-write "          scripts/ci/image-update.sh tailscale" "          scripts/ci/image-update.sh tailscale
          git push"
tvm "git auth" tv-git-write "          scripts/ci/image-update.sh tailscale" "          gh auth setup-git
          scripts/ci/image-update.sh tailscale"
tvm "another script" tv-script "image-update.sh tailscale" "image-update.sh honeygain"
tvm "an expression in run" tv-run-expr 'image-update.sh tailscale' 'image-update.sh tailscale ${{ github.sha }}'
tvm "continue-on-error" tv-continue "        run: |" "        continue-on-error: true
        run: |"
tvm "a merge step" tv-merge "          scripts/ci/image-update.sh tailscale" "          scripts/ci/image-update.sh tailscale
          gh pr merge 1 --auto"

# 023 S2b: the same rules on honeygain-versions.yml, with its own cron, group and script
hv_base=${tv_base//tailscale/honeygain}
hv_base=${hv_base/"43 4 * * *"/"29 5 * * *"}
hvm() { # name tag old new
	local t=${hv_base/"$3"/"$4"}
	clear_state
	scan_workflow "$honeygain_versions_workflow" <<<"$t"
	cross_check
	if [[ -z $2 ]]; then
		((${#msgs[@]} == 0)) || { echo "FAIL self-test: $1 should pass but got: ${msgs[*]}"; st_fail=1; }
	elif [[ $t == "$hv_base" || "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
hvm "good honeygain check" "" x x
hvm "honeygain: the tailscale cron" tv-trigger "29 5 * * *" "43 4 * * *"
hvm "honeygain: a push trigger" tv-trigger "  workflow_dispatch:" "  workflow_dispatch:
  push:"
hvm "honeygain: contents write" tv-perms "contents: read" "contents: write"
hvm "honeygain: pull requests" tv-perms "      actions: write" "      actions: write
      pull-requests: write"
hvm "honeygain: a secret" tv-secrets "          REPO: \${{ github.repository }}" "          REPO: \${{ github.repository }}
          T: \${{ secrets.BWS_ACCESS_TOKEN }}"
hvm "honeygain: no main guard" tv-if "    if: github.ref == 'refs/heads/main'
" ""
hvm "honeygain: the tailscale group" tv-concurrency "group: honeygain-versions" "group: tailscale-versions"
hvm "honeygain: checks tailscale" tv-script "image-update.sh honeygain" "image-update.sh tailscale"
hvm "honeygain: an unpinned action" sha-pin "actions/checkout@$sha # v7.0.1" "actions/checkout@v7"
hvm "honeygain: a git push" tv-git-write "          scripts/ci/image-update.sh honeygain" "          scripts/ci/image-update.sh honeygain
          git push"
hvm "honeygain: opts into the failed-build exit" tv-opt-in "          REPO: \${{ github.repository }}" "          REPO: \${{ github.repository }}
          FAIL_ON_FAILED_BUILD: '1'"

# 024 P2: packetstream-versions.yml, with its own cron, group, script and the opt-in
pv_base=${tv_base//tailscale/packetstream}
pv_base=${pv_base/"43 4 * * *"/"11 5 * * *"}
pv_repo="          REPO: \${{ github.repository }}"
pv_opt="          FAIL_ON_FAILED_BUILD: '1'"
pv_base=${pv_base/"$pv_repo"/"$pv_repo"$'\n'"$pv_opt"}
pvm() { # name tag old new
	local t=${pv_base/"$3"/"$4"}
	clear_state
	scan_workflow "$packetstream_versions_workflow" <<<"$t"
	cross_check
	if [[ -z $2 ]]; then
		((${#msgs[@]} == 0)) || { echo "FAIL self-test: $1 should pass but got: ${msgs[*]}"; st_fail=1; }
	elif [[ $t == "$pv_base" || "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
pvm "good packetstream check" "" x x
pvm "packetstream: the honeygain cron" tv-trigger "11 5 * * *" "29 5 * * *"
pvm "packetstream: a pull_request trigger" tv-trigger "  workflow_dispatch:" "  workflow_dispatch:
  pull_request:"
pvm "packetstream: contents write" tv-perms "contents: read" "contents: write"
pvm "packetstream: pull requests" tv-perms "      actions: write" "      actions: write
      pull-requests: write"
pvm "packetstream: a secret" tv-secrets "$pv_repo" "$pv_repo
          T: \${{ secrets.BWS_ACCESS_TOKEN }}"
pvm "packetstream: no main guard" tv-if "    if: github.ref == 'refs/heads/main'
" ""
pvm "packetstream: the honeygain group" tv-concurrency "group: packetstream-versions" "group: honeygain-versions"
pvm "packetstream: checks honeygain" tv-script "image-update.sh packetstream" "image-update.sh honeygain"
pvm "packetstream: a git push" tv-git-write "image-update.sh packetstream" "image-update.sh packetstream
          git push"
pvm "packetstream: no opt-in" tv-opt-in "$pv_opt
" ""
pvm "packetstream: the opt-in off" tv-opt-in "FAIL_ON_FAILED_BUILD: '1'" "FAIL_ON_FAILED_BUILD: '0'"

# --- the checker workflow (FR-006, D1) -------------------------------------------------------------------------
read -r -d '' fv_base <<EOF
name: feiyi versions

on:
  schedule:
    - cron: '37 3 * * *'
  workflow_dispatch:

permissions: {}

concurrency:
  group: feiyi-versions
  cancel-in-progress: false

jobs:
  check:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    permissions:
      contents: write
      pull-requests: write
      actions: write
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 1
      - name: Let git push with the workflow token
        env:
          GH_TOKEN: \${{ github.token }}
        run: gh auth setup-git
      - name: Publish what main has no image for
        env:
          GH_TOKEN: \${{ github.token }}
          REPO: \${{ github.repository }}
        run: bash scripts/ci/feiyi-backstop.sh
      - name: Resolve the newest eligible pins
        id: resolve
        env:
          GH_TOKEN: \${{ github.token }}
        run: bash scripts/ci/feiyi-resolve.sh
      - name: Open or update the bump pull request
        if: steps.resolve.outputs.changed == 'true'
        env:
          GH_TOKEN: \${{ github.token }}
          REPO: \${{ github.repository }}
          OWNER: \${{ github.repository_owner }}
          AUTOMERGE: \${{ vars.FEIYI_AUTOMERGE }}
        run: bash scripts/ci/feiyi-propose.sh
EOF
fv_base+=$'\n'
fv_run() {
	clear_state
	scan_workflow "$feiyi_workflow" <<<"$1"
	cross_check
}
fv_pass() {
	fv_run "$2"
	if ((${#msgs[@]})); then
		echo "FAIL self-test: $1 should pass but got:"
		joined
		st_fail=1
	fi
}
fv_fail() { # name tag text
	fv_run "$3"
	if [[ "$(joined)" != *"[$2]"* ]]; then
		echo "FAIL self-test: $1 should fail with [$2], got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
fvm() { # name tag old new
	local t=${fv_base/"$3"/"$4"}
	if [[ $t == "$fv_base" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	fv_fail "$1" "$2" "$t"
}
fvdrop() { # name tag line
	local t=${fv_base/"$3"$'\n'/}
	if [[ $t == "$fv_base" ]]; then
		echo "FAIL self-test: $1 line not found in fixture (bad test)"
		st_fail=1
		return
	fi
	fv_fail "$1" "$2" "$t"
}
fv_pass "good checker workflow: no container, vars.FEIYI_AUTOMERGE is allowed here" "$fv_base"
fv_pass "good checker workflow, CRLF" "${fv_base//$'\n'/$'\r\n'}"
fv_pass "cron at another non-round minute and hour" "${fv_base/"'37 3 * * *'"/"'41 22 * * *'"}"
# triggers (FR-006)
fvm "pull_request trigger" fv-trigger "  workflow_dispatch:" "  workflow_dispatch:
  pull_request:"
fvm "pull_request_target trigger" pull-request-target "  workflow_dispatch:" "  workflow_dispatch:
  pull_request_target:"
fvm "pull_request in a flow-style on:" fv-trigger "on:
  schedule:" "on: [pull_request]
x-ignored:
  schedule:"
fvdrop "no workflow_dispatch" fv-trigger "  workflow_dispatch:"
fvdrop "no cron" fv-cron "    - cron: '37 3 * * *'"
fvm "two crons" fv-cron "    - cron: '37 3 * * *'" "    - cron: '37 3 * * *'
    - cron: '41 4 * * *'"
fvm "cron on the hour" fv-cron "'37 3 * * *'" "'0 3 * * *'"
fvm "cron at a minute that is a multiple of five" fv-cron "'37 3 * * *'" "'35 3 * * *'"
fvm "cron at minute 30" fv-cron "'37 3 * * *'" "'30 3 * * *'"
fvm "cron every hour" fv-cron "'37 3 * * *'" "'37 * * * *'"
fvm "cron weekly" fv-cron "'37 3 * * *'" "'37 3 * * 1'"
fvm "cron twice a day" fv-cron "'37 3 * * *'" "'37 3,15 * * *'"
fvm "cron with six fields" fv-cron "'37 3 * * *'" "'37 3 * * * x'"
# permissions: {} on the workflow, exactly the three write scopes on the job
fvm "job permissions with an extra scope" fv-perms "      actions: write
" "      actions: write
      packages: write
"
fvdrop "job permissions without actions" fv-perms "      actions: write"
fvdrop "job permissions without pull-requests" fv-perms "      pull-requests: write"
fvm "job permissions contents read" fv-perms "      contents: write" "      contents: read"
fvm "job permissions write-all" fv-perms "    permissions:
      contents: write
      pull-requests: write
      actions: write" "    permissions: write-all"
fvm "workflow permissions with a write scope" fv-perms "permissions: {}" "permissions:
  contents: write"
fvm "workflow permissions write-all" fv-perms "permissions: {}" "permissions: write-all"
fvdrop "no workflow-level permissions" fv-perms "permissions: {}"
fvm "permissions on a step" fv-perms "        run: gh auth setup-git" "        permissions:
          contents: write
        run: gh auth setup-git"
fvm "id-token permission" id-token "  actions: write
" "  actions: write
  id-token: write
"
# no secret, no environment, no container (invariant 7)
fvm "secrets.GITHUB_TOKEN" fv-secrets "          REPO: \${{ github.repository }}
        run: bash scripts/ci/feiyi-backstop.sh" "          REPO: \${{ github.repository }}
          T: \${{ secrets.GITHUB_TOKEN }}
        run: bash scripts/ci/feiyi-backstop.sh"
fvm "secrets.BWS_ACCESS_TOKEN" fv-secrets "          REPO: \${{ github.repository }}
        run: bash scripts/ci/feiyi-backstop.sh" "          REPO: \${{ github.repository }}
          T: \${{ secrets.BWS_ACCESS_TOKEN }}
        run: bash scripts/ci/feiyi-backstop.sh"
fvm "GH_TOKEN from a secret" fv-secrets "          GH_TOKEN: \${{ github.token }}
        run: bash scripts/ci/feiyi-resolve.sh" "          GH_TOKEN: \${{ secrets.GH_PAT }}
        run: bash scripts/ci/feiyi-resolve.sh"
fvm "GH_TOKEN from a secret (also not github.token)" fv-gh-token "          GH_TOKEN: \${{ github.token }}
        run: bash scripts/ci/feiyi-resolve.sh" "          GH_TOKEN: \${{ secrets.GH_PAT }}
        run: bash scripts/ci/feiyi-resolve.sh"
fvm "an environment on the job" fv-env "    timeout-minutes: 20" "    timeout-minutes: 20
    environment: vm"
fvm "a container on the job" fv-container "    timeout-minutes: 20" "    timeout-minutes: 20
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1"
fvm "vars.OTHER" vars "          AUTOMERGE: \${{ vars.FEIYI_AUTOMERGE }}" "          AUTOMERGE: \${{ vars.FEIYI_AUTOMERGE }}
          X: \${{ vars.OTHER }}"
fvm "vars.FEIYI_AUTOMERGE_X look-alike" vars "vars.FEIYI_AUTOMERGE }}" "vars.FEIYI_AUTOMERGE }}
          Y: \${{ vars.OWNER_X }}"
fvm "AUTOMERGE not from vars.FEIYI_AUTOMERGE" fv-automerge "AUTOMERGE: \${{ vars.FEIYI_AUTOMERGE }}" "AUTOMERGE: true"
# the job guard, timeout, checkout
fvdrop "job without the main guard" fv-if "    if: github.ref == 'refs/heads/main'"
fvm "guard on another branch" fv-if "refs/heads/main'" "refs/heads/dev'"
fvm "guard weakened with || true" fv-if "refs/heads/main'" "refs/heads/main' || true"
fvm "guard that lets a pull request ref in" fv-if "github.ref == 'refs/heads/main'" "github.ref != 'refs/tags/x'"
fvm "guard with an extra clause" fv-if "github.ref == 'refs/heads/main'" "github.ref == 'refs/heads/main' && github.actor == 'x'"
must_pass_fv_guard="${fv_base/"    if: github.ref == 'refs/heads/main'"/"    if: \${{ github.ref == 'refs/heads/main' }} # main only"}"
fv_pass "guard in the expression wrapper with a comment" "$must_pass_fv_guard"
fvdrop "no timeout" fv-timeout "    timeout-minutes: 20"
fvm "timeout 21" fv-timeout "timeout-minutes: 20" "timeout-minutes: 21"
fvm "timeout 0" fv-timeout "timeout-minutes: 20" "timeout-minutes: 0"
fvm "timeout from an expression" fv-timeout "timeout-minutes: 20" 'timeout-minutes: ${{ inputs.t }}'
fvm "runner is ubuntu-latest" fv-runner "runs-on: ubuntu-24.04" "runs-on: ubuntu-latest"
fvm "job renamed" fv-job "  check:" "  verify:"
fvm "checkout without persist-credentials" persist-credentials "          persist-credentials: false
          fetch-depth: 1" "          fetch-depth: 1"
fvm "checkout with persist-credentials true" persist-credentials "persist-credentials: false" "persist-credentials: true"
fvm "checkout without fetch-depth 1" fv-checkout "          fetch-depth: 1
" ""
fvm "action pinned to a tag" sha-pin "actions/checkout@$sha # v7.0.1" "actions/checkout@v4"
fvm "concurrency cancels in progress" fv-concurrency "cancel-in-progress: false" "cancel-in-progress: true"
fvm "another concurrency group" fv-concurrency "group: feiyi-versions" "group: other"
# no expression inside run:
fvm "expression in a one-line run" fv-run-expr "run: gh auth setup-git" 'run: gh auth setup-git ${{ github.sha }}'
fvm "expression in a block run" fv-run-expr "        run: bash scripts/ci/feiyi-backstop.sh" '        run: |
          echo ${{ github.event_name }}
          bash scripts/ci/feiyi-backstop.sh'
fv_pass "an expression in env: and if: is fine" "$fv_base"
# GH_TOKEN only on steps that call gh
fvm "GH_TOKEN on a step that calls no gh" fv-gh-token "      - name: Let git push with the workflow token" "      - name: Show the date
        env:
          GH_TOKEN: \${{ github.token }}
        run: echo hi
      - name: Let git push with the workflow token"
fvm "GH_TOKEN on the checkout step" fv-gh-token "        with:
          persist-credentials: false
          fetch-depth: 1" "        env:
          GH_TOKEN: \${{ github.token }}
        with:
          persist-credentials: false
          fetch-depth: 1"
fvm "GH_TOKEN at job level" fv-gh-token "    timeout-minutes: 20" "    timeout-minutes: 20
    env:
      GH_TOKEN: \${{ github.token }}"
fvm "GH_TOKEN at workflow level" fv-gh-token "concurrency:" "env:
  GH_TOKEN: \${{ github.token }}

concurrency:"
fvm "the propose step lacks GH_TOKEN" fv-gh-token "          GH_TOKEN: \${{ github.token }}
          REPO: \${{ github.repository }}
          OWNER:" "          REPO: \${{ github.repository }}
          OWNER:"
fvm "the backstop step lacks GH_TOKEN" fv-gh-token "          GH_TOKEN: \${{ github.token }}
          REPO: \${{ github.repository }}
        run: bash scripts/ci/feiyi-backstop.sh" "          REPO: \${{ github.repository }}
        run: bash scripts/ci/feiyi-backstop.sh"
fvm "GH_TOKEN is a literal" fv-gh-token "          GH_TOKEN: \${{ github.token }}
        run: gh auth setup-git" "          GH_TOKEN: abc
        run: gh auth setup-git"
# the order of the scripts
fvm "propose before resolve" fv-steps "bash scripts/ci/feiyi-resolve.sh" "bash scripts/ci/feiyi-propose.sh"
fvm "no backstop step" fv-steps "bash scripts/ci/feiyi-backstop.sh" "echo skipped"

# --- every curl in a script carries the six flags (FR-007, L-1, invariant 10) -----------------------------------
curl_good='io_x() {
	curl --proto '"'=https'"' --proto-redir '"'=https'"' --max-redirs 5 --fail --max-time 30 --max-filesize 1048576 -sS "$1"
}'
curl_msgs() { # text strict
	clear_state
	curl_rules fixture "$1" "${2:-0}"
	joined
}
curl_ok() { # name text strict
	[[ -z $(curl_msgs "$2" "${3:-0}") ]] || { echo "FAIL self-test: $1 should pass but got: $(curl_msgs "$2" "${3:-0}")"; st_fail=1; }
}
curl_bad() { # name tag text strict
	[[ $(curl_msgs "$3" "${4:-0}") == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2]"; st_fail=1; }
}
auth_h="-H 'Authorization: Bearer x'"
curl_ok "a fully hardened curl" "$curl_good"
curl_ok "a fully hardened curl over continuation lines" 'f() {
	curl --proto "=https" \
		--proto-redir "=https" \
		--max-redirs 5 --fail \
		--max-time 30 --max-filesize 1M "$1"
}'
curl_ok "no curl at all" 'echo hi'
curl_ok "a comment about curl" '# curl is not used here, no flags needed'
curl_ok "a message that mentions curl" 'die 22 "GitHub did not answer (curl $rc)"'
curl_ok "a variable named curl" 'resp=$("$curl" "${args[@]}" "$url")'
for flag in "--proto '=https' " "--proto-redir '=https' " "--max-redirs 5 " "--fail " "--max-time 30 " "--max-filesize 1048576 "; do
	curl_bad "curl without ${flag% }" curl-flags "${curl_good/"$flag"/}"
done
curl_bad "curl with only --proto-redir (no --proto)" curl-flags "${curl_good/"--proto '=https' "/}"
curl_bad "curl with --proto =http" curl-flags "${curl_good/"--proto '=https'"/"--proto '=http'"}"
curl_bad "curl with -k" curl-flags "${curl_good/--fail/--fail -k}"
curl_bad "curl with --insecure" curl-flags "${curl_good/--fail/--fail --insecure}"
curl_bad "curl in a command substitution without flags" curl-flags 'x=$(curl -sS "$u")'
curl_bad "curl after a pipe without flags" curl-flags 'echo x | curl -sS -d @- "$u"'
curl_bad "curl after command without flags" curl-flags 'command curl -sS "$u"'
curl_bad "curl after then without flags" curl-flags 'if true; then curl -sS "$u"; fi'
curl_bad "curl after && without flags" curl-flags 'true && curl -sS "$u"'
curl_bad "curl output piped to a shell" curl-flags "${curl_good/'"$1"'/'"$1" | bash'}"
curl_bad "an unhardened curl on a continuation line" curl-flags 'f() {
	curl --fail \
		"$1"
}'
curl_fl="--proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time 30 --max-filesize 1048576"
curl_ok "an Authorization header outside the feiyi scripts (the older helper) is not judged" "f() { curl $curl_fl $auth_h https://api.github.com/x; }" 0
curl_bad "an Authorization header to api.github.com in a feiyi script" curl-auth "f() { curl $curl_fl $auth_h https://api.github.com/x; }" 1
curl_bad "an Authorization header with no host named" curl-auth "f() { curl $curl_fl $auth_h \"\$1\"; }" 1
curl_ok "the anonymous pull token to registry-1.docker.io (decided here, the plan forgot it)" "f() { curl $curl_fl $auth_h https://registry-1.docker.io/v2/x; }" 1
curl_bad "an Authorization header on its own line in a feiyi script" curl-auth 'h="Authorization: Bearer $x"' 1
curl_ok "gh api is not curl" 'gh api repos/x/y/releases'

# --- the feiyi folder: versions.env, tags, Dockerfile, smoke.sh -------------------------------------------------
pins_msgs() { # env tags
	clear_state
	feiyi_pins_rules fixture "$1" "$2"
	joined
}
pe_ok() { # name env tags
	[[ -z $(pins_msgs "$2" "$3") ]] || { echo "FAIL self-test: $1 should pass but got: $(pins_msgs "$2" "$3")"; st_fail=1; }
}
pe_bad() { # name tag env tags
	[[ $(pins_msgs "$3" "$4") == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2]"; st_fail=1; }
}
hexa=$(printf 'a%.0s' {1..64})
good_env=$'CLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_SHA256='$hexa$'\nCODEX_VERSION=0.180.0\nCODEX_SHA256='$hexa$'\nFEIYI_SHA256='$hexa$'\n'
good_tags=$'latest\nclaude-2.1.358-codex-0.180.0\nfeiyi-aaaaaaaaaaaa\n'
pe_ok "good versions.env and tags" "$good_env" "$good_tags"
pe_bad "versions.env with four keys" feiyi-pins "${good_env%FEIYI_SHA256=*}" "$good_tags"
pe_bad "versions.env with six keys" feiyi-pins "${good_env}EXTRA=1"$'\n' "$good_tags"
pe_bad "versions.env keys out of order" feiyi-pins $'CODEX_VERSION=0.180.0\nCLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_SHA256='$hexa$'\nCODEX_SHA256='$hexa$'\nFEIYI_SHA256='$hexa$'\n' "$good_tags"
pe_bad "versions.env duplicate key" feiyi-pins $'CLAUDE_CODE_VERSION=2.1.358\nCLAUDE_CODE_VERSION=2.1.358\nCODEX_VERSION=0.180.0\nCODEX_SHA256='$hexa$'\nFEIYI_SHA256='$hexa$'\n' "$good_tags"
pe_bad "versions.env version with two parts" feiyi-pins "${good_env/2.1.358/2.1}" "$good_tags"
pe_bad "versions.env upper-case hash" feiyi-pins "${good_env/CODEX_SHA256=$hexa/CODEX_SHA256=${hexa^^}}" "$good_tags"
pe_bad "versions.env short hash" feiyi-pins "${good_env/FEIYI_SHA256=$hexa/FEIYI_SHA256=${hexa:0:63}}" "$good_tags"
pe_bad "versions.env without a final newline" feiyi-pins "${good_env%$'\n'}" "$good_tags"
pe_bad "versions.env with CRLF" feiyi-pins "${good_env//$'\n'/$'\r\n'}" "$good_tags"
pe_bad "tags with a sha- line" feiyi-tags "$good_env" $'latest\nsha-abc\nx\n'
pe_bad "tags with SHA- in capitals" feiyi-tags "$good_env" $'latest\nSHA-abc\n'
pe_bad "tags with smoke" feiyi-tags "$good_env" $'latest\nsmoke\n'
pe_bad "tags with a duplicate" feiyi-tags "$good_env" $'latest\nlatest\n'
pe_bad "tags with six lines" feiyi-tags "$good_env" $'a\nb\nc\nd\ne\nf\n'
pe_bad "tags with a bad character" feiyi-tags "$good_env" $'latest\na/b\n'
pe_bad "tags without a final newline" feiyi-tags "$good_env" "latest"
pe_bad "tags with CRLF" feiyi-tags "$good_env" $'latest\r\n'
pe_bad "tags that are empty" feiyi-tags "$good_env" ""

read -r -d '' fdf_base <<'EOF'
FROM alpine:3.23 AS codex
ARG CODEX_VERSION
ARG CODEX_SHA256
ADD --checksum=sha256:${CODEX_SHA256} https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/codex-x86_64-unknown-linux-musl.tar.gz /tmp/codex.tgz
RUN tar -xzf /tmp/codex.tgz -C /tmp && install -m 755 /tmp/codex-x86_64-unknown-linux-musl /usr/local/bin/codex

FROM alpine:3.23
ARG CLAUDE_CODE_VERSION
ARG CLAUDE_CODE_SHA256
ARG CODEX_VERSION
ARG CODEX_SHA256
ARG FEIYI_SHA256
ENV DISABLE_UPDATES=1
RUN apk add --no-cache git
COPY --from=codex /usr/local/bin/codex /usr/local/bin/codex
ADD --checksum=sha256:${FEIYI_SHA256} --chmod=755 https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl /usr/local/bin/feiyi
ADD --checksum=sha256:${CLAUDE_CODE_SHA256} --chmod=755 https://downloads.claude.ai/claude-code-releases/${CLAUDE_CODE_VERSION}/linux-x64-musl/claude /usr/local/bin/claude
RUN test -x /usr/local/bin/claude && echo "${CLAUDE_CODE_VERSION}" >/etc/claude-version
EOF
fdf_base+=$'\n'
fdf_msgs() {
	clear_state
	feiyi_dockerfile_rules fixture "$1"
	joined
}
fdf_ok() { [[ -z $(fdf_msgs "$2") ]] || { echo "FAIL self-test: $1 should pass but got: $(fdf_msgs "$2")"; st_fail=1; }; }
fdf_bad() { # name tag text
	[[ $(fdf_msgs "$3") == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2], got: $(fdf_msgs "$3")"; st_fail=1; }
}
fdfm() { # name tag old new
	local t=${fdf_base/"$3"/"$4"}
	[[ $t != "$fdf_base" ]] || { echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"; st_fail=1; return; }
	fdf_bad "$1" "$2" "$t"
}
fdf_ok "good feiyi Dockerfile" "$fdf_base"
fdf_ok "a comment that names a pipe to a shell is not code" "# never curl x | bash"$'\n'"$fdf_base"
fdfm "no checksum on the Claude ADD" feiyi-df-checksum "--checksum=sha256:\${CLAUDE_CODE_SHA256} " ""
fdfm "no checksum on the feiyi ADD" feiyi-df-checksum "--checksum=sha256:\${FEIYI_SHA256} " ""
fdfm "no checksum on the Codex ADD" feiyi-df-checksum "--checksum=sha256:\${CODEX_SHA256} " ""
fdfm "plain http download" feiyi-df-https "https://downloads.claude.ai" "http://downloads.claude.ai"
fdfm "download host from a variable" feiyi-df-host "https://downloads.claude.ai" "https://\${HOST}"
fdfm "a remote script piped to a shell" feiyi-df-pipe "RUN apk add --no-cache git" "RUN curl -fsSL https://example.org/i.sh | bash"
fdfm "a remote script piped to sh" feiyi-df-pipe "RUN apk add --no-cache git" "RUN wget -qO- https://example.org/i.sh | sh"
fdfm "FROM with a variable" feiyi-df-from "FROM alpine:3.23 AS codex" 'FROM alpine:${ALPINE} AS codex'
fdfm "FROM from another distribution" feiyi-df-from "FROM alpine:3.23 AS codex" "FROM ubuntu:24.04 AS codex"
fdfm "FROM without a version" feiyi-df-from "FROM alpine:3.23 AS codex" "FROM alpine AS codex"
fdfm "a default on CLAUDE_CODE_VERSION" feiyi-df-default "ARG CLAUDE_CODE_VERSION" "ARG CLAUDE_CODE_VERSION=2.1.358"
fdfm "a default on CODEX_SHA256" feiyi-df-default "ARG CODEX_SHA256
ADD" "ARG CODEX_SHA256=$hexa
ADD"
fdfm "a default on FEIYI_SHA256" feiyi-df-default "ARG FEIYI_SHA256" "ARG FEIYI_SHA256=$hexa"
fdfm "a pin never declared as an ARG" feiyi-df-arg "ARG FEIYI_SHA256
" ""
fdfm "a pin declared but never used" feiyi-df-arg "--checksum=sha256:\${FEIYI_SHA256} --chmod=755" "--chmod=755"
fdfm "no --chmod=755 on the feiyi ADD" feiyi-df-chmod "--checksum=sha256:\${FEIYI_SHA256} --chmod=755" "--checksum=sha256:\${FEIYI_SHA256}"
fdfm "no --chmod=755 on the Claude ADD" feiyi-df-chmod "--checksum=sha256:\${CLAUDE_CODE_SHA256} --chmod=755" "--checksum=sha256:\${CLAUDE_CODE_SHA256}"
fdfm "no DISABLE_UPDATES" feiyi-df-env "ENV DISABLE_UPDATES=1
" ""
fdfm "DISABLE_UPDATES set to 0" feiyi-df-env "DISABLE_UPDATES=1" "DISABLE_UPDATES=0"
fdfm "an unquoted \${X} in a RUN line" feiyi-df-quote 'echo "${CLAUDE_CODE_VERSION}" >/etc/claude-version' 'echo ${CLAUDE_CODE_VERSION} >/etc/claude-version'
fdfm "a RUN line with \${X} after a closed quote" feiyi-df-quote 'echo "${CLAUDE_CODE_VERSION}" >/etc/claude-version' 'echo "x" ${CLAUDE_CODE_VERSION} >/etc/claude-version'
fdf_bad "a # syntax= first line" feiyi-df-syntax "# syntax=docker/dockerfile:1"$'\n'"$fdf_base"
fdf_bad "the Dockerfile reads versions.env" feiyi-df-source "$fdf_base"$'RUN . /versions.env\n'
fdf_bad "the Dockerfile copies versions.env" feiyi-df-source "$fdf_base"$'COPY versions.env /\n'

read -r -d '' fsm_base <<'EOF'
#!/usr/bin/bash
set -uo pipefail
image=$1
declare -A pin
while IFS== read -r k v; do pin[$k]=$v; done <"${0%/*}/versions.env"
run() { docker run --rm --network none --read-only --tmpfs /tmp --tmpfs /home/paseo --entrypoint "$1" "$image" "${@:2}"; }
run /bin/sh -c 'test -x /usr/local/bin/claude' || echo "smoke: claude is not executable"
[[ $(run /usr/local/bin/claude --version) == "${pin[CLAUDE_CODE_VERSION]}"* ]] || echo "smoke: claude version"
[[ $(run /usr/local/bin/codex --version) == *"${pin[CODEX_VERSION]}" ]] || echo "smoke: codex version"
run /bin/sh -c 'sha256sum /usr/local/bin/feiyi'
run /usr/local/bin/feiyi --help
run /bin/sh -c 'sh -n /entrypoint.sh && sh -n /configure-codex-provider.sh'
EOF
fsm_base+=$'\n'
fsm_msgs() {
	clear_state
	feiyi_smoke_rules fixture "$1"
	joined
}
fsm_bad() { # name tag text
	[[ $(fsm_msgs "$3") == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2], got: $(fsm_msgs "$3")"; st_fail=1; }
}
fsmm() { # name tag old new
	local t=${fsm_base/"$3"/"$4"}
	[[ $t != "$fsm_base" ]] || { echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"; st_fail=1; return; }
	fsm_bad "$1" "$2" "$t"
}
[[ -z $(fsm_msgs "$fsm_base") ]] || { echo "FAIL self-test: the good smoke.sh should pass but got: $(fsm_msgs "$fsm_base")"; st_fail=1; }
fsmm "docker run without --network none" feiyi-smoke-net "--network none " ""
fsmm "docker run with --network host" feiyi-smoke-net "--network none" "--network host"
fsmm "docker run without --entrypoint" feiyi-smoke-entry '--entrypoint "$1" ' ""
fsmm "docker run without --read-only" feiyi-smoke-run "--read-only " ""
fsmm "docker run without --rm" feiyi-smoke-run "--rm " ""
fsmm "a credential passed with -e" feiyi-smoke-cred "--tmpfs /tmp " "--tmpfs /tmp -e X=1 "
fsmm "a credential passed with --env-file" feiyi-smoke-cred "--tmpfs /tmp " "--tmpfs /tmp --env-file /x "
fsmm "a host mount" feiyi-smoke-cred "--tmpfs /tmp " "--tmpfs /tmp -v /:/host "
fsmm "the Docker socket" feiyi-smoke-cred "--tmpfs /tmp " "--tmpfs /tmp -v /var/run/docker.sock:/s "
fsmm "privileged" feiyi-smoke-cred "--tmpfs /tmp " "--tmpfs /tmp --privileged "
fsmm "feiyi started without --help" feiyi-smoke-run "run /usr/local/bin/feiyi --help" "run /usr/local/bin/feiyi"
fsmm "feiyi started with another argument" feiyi-smoke-run "run /usr/local/bin/feiyi --help" "run /usr/local/bin/feiyi serve"
fsmm "no test -x on claude" feiyi-smoke-claude "test -x /usr/local/bin/claude" "ls /usr/local/bin/claude"
fsmm "no feiyi --help check" feiyi-smoke-text "run /usr/local/bin/feiyi --help" "true"
fsmm "no hash check of the feiyi binary" feiyi-smoke-text "sha256sum /usr/local/bin/feiyi" "ls /usr/local/bin/feiyi"
fsmm "no sh -n of the scripts" feiyi-smoke-text "sh -n /entrypoint.sh && sh -n /configure-codex-provider.sh" "true"
fsm_bad "a second docker run without --network none" feiyi-smoke-net "$fsm_base"$'docker run --rm --read-only --entrypoint /bin/sh "$image" -c true\n'
fsm_bad "no docker run at all" feiyi-smoke-run "#!/usr/bin/bash"$'\ntest -x claude --version sha256sum --help sh -n\n'

must_fail "checkout without persist-credentials in ci.yml-style job" persist-credentials "${base/$'        with:\n          persist-credentials: false\n      - name: Tests'/$'      - name: Tests'}"
# --- specs 008 and 009: rules for .github/workflows/gcp-vm-run.yml (self-contained; marker lines are used by the quick harness) ---
# vm-run BEGIN
# These are text checks on one frozen workflow shape (specs/009-gcp-vm-init/plan.md "Interfaces"): fixed
# indents 2/4/6/8, no flow maps, no anchors. They fail closed on anything they cannot read. The exact-lines
# rule catches accidental drift only: a person who edits the workflow and this test together is stopped by
# review and the main ruleset, not by this file.
# Tests written first (spec 009 T005): every rule and fixture below fails until T008 lands the workflow.
vr_file=.github/workflows/gcp-vm-run.yml
re_vr_script='scripts/gcp-vm/([A-Za-z0-9_-]+)\.sh(.*)'
re_vr_for='^for k in ([A-Z][A-Z0-9_ ]*); do$'
# the keys of the 009 contract (FR-010): the six vm-setup keys come from ci.yml, these follow in this order
vr_keys_tailscale="TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS"
vr_keys_feiyi="CODEX_BASE_URL CODEX_API_KEY CODEX_MODEL GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE"
# the same list as it appears in DILU_KEYS: the 14 non-essential keys end in ?, the three the script needs do not
vr_keys_feiyi_dilu="CODEX_BASE_URL? CODEX_API_KEY CODEX_MODEL? GH_TOKEN GH_USERNAME? GH_EMAIL? ANTHROPIC_API_KEY? ANTHROPIC_AUTH_TOKEN? ANTHROPIC_BASE_URL? ANTHROPIC_MODEL? CLAUDE_CODE_OAUTH_TOKEN? PASEO_PASSWORD PASEO_APP_BASE_URL? PASEO_ZILONG_MCP_URL? FEIYI_BACKUP_TURSO_URL? FEIYI_BACKUP_TURSO_TOKEN? FEIYI_BACKUP_PASSPHRASE?"
vr_keys_runner="GH_TOKEN GH_RUNNER_REPO"
# DILU_KEYS of gcp-vm-run.yml: the four GCP keys, then one group per script gated on its own input, in input order
re_vr_keys='^"(GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME)'
for vr_x in tailscale feiyi runner; do
	re_vr_keys+='\$\{\{ inputs\.'$vr_x" && ' ([A-Z0-9_? ]+)' "'\|\| '"''"' \}\}'
done
re_vr_keys+='"$'
re_vr_if='^if \[\[ \$RUN_([A-Z]+) == true \]\]; then$'
re_vr_term='\$RUN_([A-Z]+) == true(.*)'

vr_trim() { REPLY=${1#"${1%%[![:space:]]*}"}; REPLY=${REPLY%"${REPLY##*[![:space:]]}"}; }
vr_note() { VR_FIND+=("$1|$2|$3"); } # tag line message

# vr_ci_read CI_TEXT: the vm-setup job of ci.yml. CI_RUN holds its trimmed non-blank run lines without
# the setup.sh line; CI_GROUP, CI_KEYS and CI_SHELL hold its trimmed group, DILU_KEYS and shell lines.
vr_ci_read() {
	local l t ind in_job=0 in_run=0
	CI_RUN=() CI_GROUP="" CI_KEYS="" CI_SHELL=""
	while IFS= read -r l || [[ -n $l ]]; do
		l=${l%$'\r'}
		[[ $l =~ ^[[:space:]]*$ ]] && continue
		ind=${l%%[! ]*}
		ind=${#ind}
		if ((ind <= 2)); then
			in_job=0
			in_run=0
			[[ $l == '  vm-setup:'* ]] && in_job=1
			continue
		fi
		((in_job)) || continue
		vr_trim "$l"
		t=$REPLY
		if ((in_run)); then
			if ((ind > 8)); then
				[[ $t == *scripts/gcp-vm/setup.sh* ]] || CI_RUN+=("$t")
				continue
			fi
			in_run=0
		fi
		case $t in
		'group: '*) CI_GROUP=$t ;;
		'DILU_KEYS: '*) CI_KEYS=$t ;;
		'shell: '*) CI_SHELL=$t ;;
		'run: |'*) in_run=1 ;;
		esac
	done <<<"$1"
}

# vr_parse TEXT: reads vm-run.yml line by line into VR_* globals and VR_FIND findings.
vr_parse() {
	local l t ind n=0 top="" jobk="" cur_on="" cur_in="" in_run=0 is_run kv v k rest f blk="" x
	VR_FIND=() VR_ON=() VR_INPUTS=() VR_CINPUTS=() VR_JOBS=() VR_ENVS=() VR_STT=() VR_STR=() VR_STSH=() VR_STNAME=()
	VR_IFS=() VR_TERMS=() VR_RUNLINES=()
	unset VR_TYPE VR_DEF VR_DESC VR_BLKNAMED VR_FORKEYS VR_CTYPE VR_CDEF
	declare -gA VR_TYPE=() VR_DEF=() VR_DESC=() VR_BLKNAMED=() VR_FORKEYS=() VR_CTYPE=() VR_CDEF=()
	VR_OPTS="" VR_IF="" VR_ENV="" VR_TIMEOUT="" VR_GROUP="" VR_CANCEL="" VR_WPERM="" VR_JPERM="" VR_STEPS=0
	VR_TOKN=0 VR_TOKSTEP=0 VR_TOKLINE=""
	while IFS= read -r l || [[ -n $l ]]; do
		((n++))
		l=${l%$'\r'}
		[[ $l =~ ^[[:space:]]*$ ]] && continue
		ind=${l%%[! ]*}
		ind=${#ind}
		vr_trim "$l"
		t=$REPLY
		((in_run && ind <= 8)) && in_run=0
		is_run=$in_run

		# rules that read every line
		for f in GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT xtrace upload-artifact; do
			[[ $l == *"$f"* ]] && vr_note vmrun-github-file "$n" "names $f"
		done
		[[ $l =~ $re_xtrace ]] && vr_note vmrun-github-file "$n" "turns on xtrace"
		[[ $t == continue-on-error* || $t == '- continue-on-error'* ]] && vr_note vmrun-steps "$n" "continue-on-error is not allowed (it would hide a failed step)"
		if ((is_run)) && [[ $l == *'${{'* ]]; then vr_note vmrun-expr "$n" 'no ${{ }} inside a run: block'; fi
		if [[ $l == *'inputs.'* ]] && ! [[ $top == jobs && $jobk == env && $ind == 6 ]] && ! [[ $VR_STEPS == 3 && $t == 'DILU_KEYS: '* ]]; then
			vr_note vmrun-expr "$n" 'inputs. may only appear on a job-level RUN_ line or the DILU_KEYS line of step 3'
		fi
		if [[ $l == *secrets.BWS_ACCESS_TOKEN* ]]; then
			((VR_TOKN++))
			VR_TOKSTEP=$VR_STEPS
			VR_TOKLINE=$l
		fi
		rest=$l
		while [[ $rest =~ $re_vr_script ]]; do
			f=${BASH_REMATCH[1]}
			rest=${BASH_REMATCH[2]}
			case $f in setup | boot) vr_note vmrun-script "$n" "names scripts/gcp-vm/$f.sh, which is never allowed" ;; esac
			[[ -f scripts/gcp-vm/$f.sh ]] || vr_note vmrun-script "$n" "scripts/gcp-vm/$f.sh is not a regular file"
			((is_run)) && [[ -n $blk ]] && VR_BLKNAMED[$blk/$f]=1
		done

		if ((is_run)); then
			VR_STR[VR_STEPS]+=$t$'\n'
			VR_STT[VR_STEPS]+=$l$'\n'
			if ((VR_STEPS == 3)); then
				VR_RUNLINES+=("$t")
				if [[ $t =~ $re_vr_if ]]; then
					blk=${BASH_REMATCH[1],,}
					VR_IFS+=("$blk")
				fi
				[[ $t == fi ]] && blk=""
				[[ -n $blk && -z ${VR_FORKEYS[$blk]:-} && $t =~ $re_vr_for ]] && VR_FORKEYS[$blk]=${BASH_REMATCH[1]}
			fi
			if ((VR_STEPS == 2)); then
				rest=$t
				while [[ $rest =~ $re_vr_term ]]; do
					VR_TERMS+=("${BASH_REMATCH[1],,}")
					rest=${BASH_REMATCH[2]}
				done
			fi
			continue
		fi
		[[ $t == '#'* ]] && continue

		if ((ind == 0)); then
			top=${t%%:*}
			jobk="" cur_on="" cur_in=""
			vr_trim "${t#*:}"
			[[ $top == on && -n $REPLY ]] && VR_ON+=("inline:$REPLY")
			continue
		fi
		case $top in
		on)
			if ((ind == 2)); then
				cur_on=${t%%:*}
				cur_in=""
				VR_ON+=("$cur_on")
			elif ((ind == 6)) && [[ $cur_on == workflow_dispatch && $t =~ ^([A-Za-z0-9_-]+):$ ]]; then
				cur_in=${BASH_REMATCH[1]}
				VR_INPUTS+=("$cur_in")
			elif ((ind == 6)) && [[ $cur_on == workflow_call && $t =~ ^([A-Za-z0-9_-]+):$ ]]; then
				cur_in=${BASH_REMATCH[1]}
				VR_CINPUTS+=("$cur_in")
			elif ((ind == 8)) && [[ $cur_on == workflow_call && -n $cur_in && $t =~ ^(type|default):[[:space:]]*(.*)$ ]]; then
				if [[ ${BASH_REMATCH[1]} == type ]]; then VR_CTYPE[$cur_in]=${BASH_REMATCH[2]}; else VR_CDEF[$cur_in]=${BASH_REMATCH[2]}; fi
			elif ((ind == 8)) && [[ -n $cur_in && $t =~ ^(type|default|description):[[:space:]]*(.*)$ ]]; then
				k=${BASH_REMATCH[1]}
				v=${BASH_REMATCH[2]}
				case $k in
				type) VR_TYPE[$cur_in]=$v ;;
				default) VR_DEF[$cur_in]=$v ;;
				description) VR_DESC[$cur_in]=$v ;;
				esac
			fi
			;;
		permissions)
			((ind == 2)) && VR_WPERM+=$t'|'
			;;
		jobs)
			kv=""
			if ((ind == 2)); then
				VR_JOBS+=("${t%:}")
			elif ((ind == 4)); then
				jobk=${t%%:*}
				vr_trim "${t#*:}"
				v=$REPLY
				case $jobk in
				if) VR_IF=$v ;;
				timeout-minutes) VR_TIMEOUT=$v ;;
				environment) VR_ENV=$v ;;
				esac
			elif ((ind == 6)); then
				case $jobk in
				env) VR_ENVS+=("$t") ;;
				permissions) VR_JPERM+=$t'|' ;;
				container) [[ $t == options:* ]] && VR_OPTS=${t#options: } ;;
				concurrency)
					[[ $t == 'group: '* ]] && VR_GROUP=${t#group: }
					[[ $t == 'cancel-in-progress: '* ]] && VR_CANCEL=${t#cancel-in-progress: }
					;;
				steps)
					if [[ $t == '- '* ]]; then
						((VR_STEPS++))
						VR_STT[VR_STEPS]=$l$'\n'
						kv=${t#- }
					fi
					;;
				esac
			elif ((ind >= 8)) && [[ $jobk == steps ]] && ((VR_STEPS > 0)); then
				VR_STT[VR_STEPS]+=$l$'\n'
				((ind == 8)) && kv=$t
			fi
			if [[ -n $kv ]]; then
				vr_trim "${kv#*:}"
				v=$REPLY
				case $kv in
				name:*) VR_STNAME[VR_STEPS]=${v//[\"\']/} ;;
				if:*) vr_note vmrun-steps "$n" "a step-level if: is not allowed (it could skip a step)" ;;
				shell:*) VR_STSH[VR_STEPS]=$v ;;
				run:*)
					if [[ $v =~ ^[\|\>][-+0-9]*$ ]]; then
						in_run=1
					else
						VR_STR[VR_STEPS]+=$v$'\n'
						[[ $v == *'${{'* ]] && vr_note vmrun-expr "$n" 'no ${{ }} inside a run: block'
					fi
					;;
				esac
			fi
			;;
		esac
	done <<<"$1"
}

# vr_lists NAME LABEL WANT GOT: the two space-joined input name lists must match one to one.
vr_lists() {
	local x bad=0
	[[ $3 == "$4" ]] && return
	for x in $3; do [[ " $4 " == *" $x "* ]] || { add "$1" vmrun-block "input $x has no $2"; bad=1; }; done
	for x in $4; do [[ " $3 " == *" $x "* ]] || { add "$1" vmrun-block "$2 for $x has no input"; bad=1; }; done
	((bad)) || add "$1" vmrun-block "$2 differ from the inputs in order or count: want [$3] got [$4]"
}

# vr_keys_line: sets VR_KEYSLINE to the trimmed DILU_KEYS line of step 3 (empty when there is none).
vr_keys_line() {
	local act
	VR_KEYSLINE=""
	while IFS= read -r act; do
		vr_trim "$act"
		[[ $REPLY == 'DILU_KEYS: '* ]] && VR_KEYSLINE=$REPLY
	done <<<"${VR_STT[3]:-}"
}

# vr_key_groups: splits VR_KEYSLINE into VR_KBASE (the four GCP keys) and VR_KG[tailscale|feiyi|runner], the
# names each input adds. Fails when the line is not the four keys plus the three gated terms in order.
vr_key_groups() {
	local s=${VR_KEYSLINE#DILU_KEYS: }
	declare -gA VR_KG=()
	VR_KBASE=""
	[[ $s =~ $re_vr_keys ]] || return 1
	VR_KBASE=${BASH_REMATCH[1]}
	VR_KG[tailscale]=${BASH_REMATCH[2]}
	VR_KG[feiyi]=${BASH_REMATCH[3]}
	VR_KG[runner]=${BASH_REMATCH[4]}
}

# check_vm_drift NAME CI_TEXT VR_TEXT: the vm-setup run lines (trimmed, without the setup.sh line) must
# appear in order and contiguously as the runner block of gcp-vm-run.yml, and DILU_KEYS must name each of
# vm-setup's keys (the four GCP keys always, the runner keys when ticked; the dilu-env shell line is equal).
# This catches accidental drift only (someone fixes vm-setup and forgets the copy). It does not stop
# a person who edits the copy and this test together: review and the main ruleset are the real control.
check_vm_drift() {
	local name=$1 i j=-1 s act w
	vr_ci_read "$2"
	vr_parse "$3"
	if ((${#CI_RUN[@]} == 0)); then
		add "$name" vmrun-drift "no vm-setup run block found in ci.yml"
		return
	fi
	for ((i = 0; i < ${#VR_RUNLINES[@]}; i++)); do
		[[ ${VR_RUNLINES[i]} == "${CI_RUN[0]}" ]] && { j=$i; break; }
	done
	if ((j < 0)); then
		add "$name" vmrun-drift "first shared line is missing from the run step: ${CI_RUN[0]}"
	else
		for ((i = 0; i < ${#CI_RUN[@]}; i++)); do
			act=${VR_RUNLINES[j + i]:-<end of block>}
			[[ $act == "${CI_RUN[i]}" ]] || {
				add "$name" vmrun-drift "shared line ${i} differs: want '${CI_RUN[i]}' got '$act'"
				break
			}
		done
	fi
	vr_keys_line
	vr_key_groups || VR_KBASE=""
	s=${CI_KEYS#DILU_KEYS: }
	s=${s//\"/}
	[[ -n $s ]] || add "$name" vmrun-drift "ci.yml holds no vm-setup DILU_KEYS"
	for w in $s; do
		[[ " $VR_KBASE ${VR_KG[runner]:-} " == *" $w "* ]] || add "$name" vmrun-drift "DILU_KEYS must name vm-setup's key $w ($CI_KEYS), got '$VR_KEYSLINE'"
	done
	[[ "shell: ${VR_STSH[3]:-}" == "$CI_SHELL" ]] || add "$name" vmrun-drift "dilu-env shell line differs from vm-setup: want '$CI_SHELL' got 'shell: ${VR_STSH[3]:-}'"
}

# check_vm_run NAME TEXT CI_TEXT: the structural rules for vm-run.yml (tags vmrun-*). CI_TEXT is ci.yml.
check_vm_run() {
	local name=$1 text=$2 cit=$3 f rest ln x e v i s unq
	local ins="" envl="" terms="" ifs="" want_check sep
	local cmode cenv cins
	local -a want=()
	vr_parse "$text"
	for f in "${VR_FIND[@]}"; do
		rest=${f#*|}
		add "$name:${rest%%|*}" "${f%%|*}" "${rest#*|}"
	done
	vr_ci_read "$cit"

	# vmrun-trigger (AC-001)
	if [[ ${VR_ON[*]:-} != "workflow_dispatch workflow_call" ]]; then
		add "$name" vmrun-trigger "the triggers must be exactly workflow_dispatch then workflow_call, found: ${VR_ON[*]:-none}"
	fi

	# vmrun-input (AC-009, AC-010)
	((${#VR_INPUTS[@]})) || add "$name" vmrun-input "no inputs: one boolean input per script is required"
	for x in "${VR_INPUTS[@]}"; do
		ins+="${ins:+ }$x"
		[[ $x =~ ^[a-z]+$ ]] || add "$name" vmrun-input "input $x: the name must match ^[a-z]+\$"
		v=${VR_TYPE[$x]:-}
		[[ ${v//[\"\']/} == boolean ]] || add "$name" vmrun-input "input $x must be type: boolean, found '$v'"
		v=${VR_DEF[$x]:-}
		[[ ${v//[\"\']/} == false ]] || add "$name" vmrun-input "input $x must default to false, found '$v'"
		[[ ${VR_DESC[$x]:-} != *scripts/* ]] || add "$name" vmrun-input "input $x: the description must name the script by file name only, no scripts/ path"
	done
	# AC-004: the inputs are exactly these three, in this order (the run order is the textual order)
	[[ $ins == "tailscale feiyi runner" ]] || add "$name" vmrun-input "the inputs must be exactly tailscale feiyi runner, in that order, found [$ins]"

	# vmrun-call (AC-006): the workflow_call inputs repeat the dispatch inputs, boolean and default false
	# tailscale_update_only is a mode flag of the tailscale block, not a script: it is a workflow_call input only,
	# pinned here and by its RUN_ env line below, and the other rules read the inputs without it.
	cmode=0
	cins=()
	for x in "${VR_CINPUTS[@]}"; do
		if [[ $x == tailscale_update_only ]]; then ((++cmode)); else cins+=("$x"); fi
	done
	((cmode == 1)) || add "$name" vmrun-call "workflow_call must hold the input tailscale_update_only once, found $cmode"
	[[ ${VR_CTYPE[tailscale_update_only]:-} == boolean ]] || add "$name" vmrun-call "workflow_call input tailscale_update_only must be type: boolean, found '${VR_CTYPE[tailscale_update_only]:-}'"
	[[ ${VR_CDEF[tailscale_update_only]:-} == false ]] || add "$name" vmrun-call "workflow_call input tailscale_update_only must default to false, found '${VR_CDEF[tailscale_update_only]:-}'"
	VR_CINPUTS=("${cins[@]}")
	[[ ${VR_CINPUTS[*]:-} == "$ins" ]] || add "$name" vmrun-call "the workflow_call inputs must be [$ins] in that order, found [${VR_CINPUTS[*]:-}]"
	for x in "${VR_CINPUTS[@]}"; do
		[[ ${VR_CTYPE[$x]:-} == boolean ]] || add "$name" vmrun-call "workflow_call input $x must be type: boolean, found '${VR_CTYPE[$x]:-}'"
		[[ ${VR_CDEF[$x]:-} == false ]] || add "$name" vmrun-call "workflow_call input $x must default to false, found '${VR_CDEF[$x]:-}'"
	done

	# vmrun-block (AC-004, AC-009): input, RUN_ env line, step-2 term and step-3 if line agree, in order
	cenv=0
	for e in "${VR_ENVS[@]}"; do
		if [[ $e =~ ^RUN_TAILSCALE_UPDATE_ONLY:[[:space:]]*(.*)$ ]]; then
			((++cenv))
			unwrap_expr "${BASH_REMATCH[1]}"
			[[ $REPLY == inputs.tailscale_update_only ]] || add "$name" vmrun-block 'env line RUN_TAILSCALE_UPDATE_ONLY must be ${{ inputs.tailscale_update_only }}'
		elif [[ $e =~ ^RUN_([A-Z]+):[[:space:]]*(.*)$ ]]; then
			x=${BASH_REMATCH[1],,}
			unwrap_expr "${BASH_REMATCH[2]}"
			[[ $REPLY == "inputs.$x" ]] || add "$name" vmrun-block "env line RUN_${x^^} must be \${{ inputs.$x }}"
			envl+="${envl:+ }$x"
		else
			add "$name" vmrun-block "job env may hold only RUN_<INPUT> lines, found: $e"
		fi
	done
	((cenv == 1)) || add "$name" vmrun-block "job env must hold one RUN_TAILSCALE_UPDATE_ONLY line, found $cenv"
	for x in "${VR_TERMS[@]}"; do terms+="${terms:+ }$x"; done
	for x in "${VR_IFS[@]}"; do ifs+="${ifs:+ }$x"; done
	vr_lists "$name" "env line" "$ins" "$envl"
	vr_lists "$name" "step-2 term" "$ins" "$terms"
	vr_lists "$name" "if block" "$ins" "$ifs"
	# vmrun-order (AC-006): the blocks of the run step follow the input order, so they run tailscale, feiyi, runner
	[[ $ifs == "$ins" ]] || add "$name" vmrun-order "the if blocks of the run step must follow the input order: want [$ins] got [$ifs]"

	# vmrun-script (AC-009): the block for input X names scripts/gcp-vm/X.sh (other scripts are checked per line)
	for x in "${VR_INPUTS[@]}"; do
		[[ -n ${VR_BLKNAMED[$x/$x]:-} ]] || add "$name" vmrun-script "the block for input $x does not name scripts/gcp-vm/$x.sh"
	done

	# vmrun-if (AC-003)
	unwrap_expr "$VR_IF"
	[[ $REPLY == "github.ref == 'refs/heads/main'" ]] || add "$name" vmrun-if "the job if: must be exactly github.ref == 'refs/heads/main', found: '$VR_IF'"

	# vmrun-env, vmrun-perms, vmrun-timeout (AC-014)
	[[ $VR_ENV == vm ]] || add "$name" vmrun-env "the job must use environment: vm, found '$VR_ENV'"
	[[ $VR_WPERM == 'contents: read|' ]] || add "$name" vmrun-perms "workflow permissions must be contents: read only, found '$VR_WPERM'"
	[[ $VR_JPERM == 'contents: read|' ]] || add "$name" vmrun-perms "job permissions must be contents: read only, found '$VR_JPERM'"
	if [[ $VR_TIMEOUT =~ ^[0-9]+$ ]] && ((10#$VR_TIMEOUT >= 1 && 10#$VR_TIMEOUT <= 20)); then :; else
		add "$name" vmrun-timeout "timeout-minutes must be an integer from 1 to 20, found '$VR_TIMEOUT'"
	fi

	# vmrun-steps (AC-002, AC-007): three steps, step 2 holds no secret and no VM access
	[[ ${VR_JOBS[*]:-} == gcp-vm-run ]] || add "$name" vmrun-steps "the only job must be gcp-vm-run, found: ${VR_JOBS[*]:-none}"
	((VR_STEPS == 3)) || add "$name" vmrun-steps "expected 3 steps (checkout, Select scripts, Run the VM scripts), found $VR_STEPS"
	[[ ${VR_STNAME[2]:-} == 'Select scripts' ]] || add "$name" vmrun-steps "step 2 must be named Select scripts"
	[[ ${VR_STNAME[3]:-} == 'Run the VM scripts' ]] || add "$name" vmrun-steps "step 3 must be named Run the VM scripts"
	[[ ${VR_STSH[2]:-} == 'bash --noprofile --norc -euo pipefail {0}' ]] || add "$name" vmrun-steps "step 2 shell must be bash --noprofile --norc -euo pipefail {0}"
	[[ ${VR_STSH[3]:-} == 'dilu-env bash --noprofile --norc -euo pipefail {0}' ]] || add "$name" vmrun-steps "step 3 shell must be dilu-env bash --noprofile --norc -euo pipefail {0}"
	for f in BWS_ACCESS_TOKEN dilu-env dilu-gcp-ssh gh-runner-api; do
		[[ ${VR_STT[2]:-} != *"$f"* ]] || add "$name" vmrun-steps "step 2 must not mention $f"
	done
	want_check='[['
	sep=""
	for x in "${VR_INPUTS[@]}"; do
		want_check+="$sep \$RUN_${x^^} == true"
		sep=" ||"
	done
	want_check+=' ]] || { echo "gcp-vm-run: tick at least one script"; exit 1; }'
	[[ ${VR_STR[2]:-} == "$want_check"$'\n' ]] || add "$name" vmrun-steps "step 2 run must be exactly one line: $want_check"
	[[ $VR_OPTS == '--user 1001' ]] || add "$name" vmrun-container "container options must be exactly --user 1001, found '$VR_OPTS'"

	# vmrun-checkout (AC-014): first step is the SHA-pinned checkout without persisted credentials
	[[ ${VR_STT[1]:-} =~ ^[[:space:]]*-[[:space:]]+uses:[[:space:]]+actions/checkout@[0-9a-f]{40}([[:space:]]|$) ]] ||
		add "$name" vmrun-checkout "the first step must be actions/checkout pinned to a 40 character SHA"
	[[ ${VR_STT[1]:-} == *'persist-credentials: false'* ]] || add "$name" vmrun-checkout "the checkout must set persist-credentials: false"

	# vmrun-concurrency (AC-008): the vm-setup group, never cancelled
	[[ -n $CI_GROUP && "group: $VR_GROUP" == "$CI_GROUP" ]] || add "$name" vmrun-concurrency "concurrency group must equal vm-setup's ('$CI_GROUP'), found 'group: $VR_GROUP'"
	[[ $VR_CANCEL == false ]] || add "$name" vmrun-concurrency "cancel-in-progress must be false, found '$VR_CANCEL'"

	# vmrun-token (AC-010): the one secret sits in the env: of the dilu-env step
	if ((VR_TOKN != 1)) || ((VR_TOKSTEP != 3)) || [[ ! $VR_TOKLINE =~ $re_token_line ]]; then
		add "$name" vmrun-token "secrets.BWS_ACCESS_TOKEN must appear once, as the env: entry of the dilu-env step (found $VR_TOKN, in step $VR_TOKSTEP)"
	fi

	# vmrun-runblock (AC-007, AC-012, AC-014): the run step holds only the template lines of each input. The
	# template table is keyed by input name, so a new script is a test edit by design (plan "tests/repo.sh changes").
	#   runner:            vm-setup's runner lines (CI_RUN), as in 008
	#   tailscale, feiyi:  the header-over-stdin block of plan.md, key list from the block's own `for` line,
	#                      script file from the input name, remote timeout from the table below
	want=()
	for x in "${VR_INPUTS[@]}"; do
		want+=("if [[ \$RUN_${x^^} == true ]]; then")
		case $x in
		runner) for e in "${CI_RUN[@]}"; do want+=("$e"); done ;;
		tailscale | feiyi)
			case $x in tailscale) v=180 ;; *) v=480 ;; esac
			want+=('hdr=""' "for k in ${VR_FORKEYS[$x]:-}; do" 'v=${!k:-}')
			want+=('[[ $v != *[[:cntrl:]]* && ${#v} -le 4096 ]] || { echo "gcp-vm-run: $k holds a control character or is over 4096 characters"; exit 1; }')
			want+=("[[ -z \$v ]] || hdr+=\$k=\$v\$'\\n'" done)
			[[ $x == tailscale ]] && want+=("[[ \$RUN_TAILSCALE_UPDATE_ONLY != true ]] || hdr+=\$'TAILSCALE_UPDATE_ONLY=1\\n'")
			want+=("printf '%s\\n%s\\n' \"\$hdr\" \"\$(<scripts/gcp-vm/$x.sh)\" |")
			want+=("dilu-gcp-ssh --command 'sudo timeout -k 45 $v bash -c '\\''set +x; exec 2>/dev/null; while IFS= read -r l && [[ -n \$l ]]; do export \"GCPVM_IN_\$l\"; done; s=\$(cat); [[ -n \$s ]] || exit 66; exec bash -c \"\$s\"'\\'''")
			;;
		*) add "$name" vmrun-runblock "input $x has no run block template: a new script needs a test edit" ;;
		esac
		want+=(fi)
	done
	for ((i = 0; i < ${#want[@]} || i < ${#VR_RUNLINES[@]}; i++)); do
		if [[ ${want[i]:-<end of block>} != "${VR_RUNLINES[i]:-<end of block>}" ]]; then
			add "$name" vmrun-runblock "run line $((i + 1)) differs: want '${want[i]:-<end of block>}' got '${VR_RUNLINES[i]:-<end of block>}'"
			break
		fi
	done

	check_vm_drift "$name" "$cit" "$text"
	check_vm_keys "$name"
}

# vr_script_reads: fills VR_READS[<script>] once with the space-joined names that scripts/gcp-vm/<script>.sh
# reads as GCPVM_IN_<NAME> (spec 009 FR-011). A script that is not there yet reads nothing (vmrun-script and
# T003/T004 report it).
declare -gA VR_READS=()
declare -g VR_READS_DONE=0
vr_script_reads() {
	local s x rest names
	((VR_READS_DONE)) && return
	VR_READS_DONE=1
	for x in tailscale feiyi; do
		names=""
		if [[ -f scripts/gcp-vm/$x.sh ]]; then
			rest=$(<"scripts/gcp-vm/$x.sh")
			while [[ $rest =~ GCPVM_IN_([A-Z][A-Z0-9_]*)(.*) ]]; do
				[[ " $names " == *" ${BASH_REMATCH[1]} "* ]] || names+="${names:+ }${BASH_REMATCH[1]}"
				rest=${BASH_REMATCH[2]}
			done
		fi
		VR_READS[$x]=$names
	done
}

# check_vm_keys NAME: the key rules of spec 009 (AC-008, AC-009, FR-010, FR-011). Needs vr_parse and vr_ci_read
# to have run on the same text.
check_vm_keys() {
	local name=$1 w x k want dup seen l all
	vr_keys_line
	if ! vr_key_groups; then
		add "$name" vmrun-keys "DILU_KEYS must be the four GCP keys, then one \${{ inputs.X && ' KEYS' || '' }} term each for tailscale, feiyi and runner, in that order: got '$VR_KEYSLINE'"
		return
	fi
	# vmrun-keys: the four GCP keys come first, unconditionally (the regex pins them), then one group per script,
	# gated on its own input, in input order. Each group is exactly its contract list and holds no duplicate.
	# A tailscale-only run loads the GCP four and the two tailscale keys, nothing else: the group is pinned exactly.
	for x in tailscale feiyi runner; do
		want=vr_keys_$x; [[ $x != feiyi ]] || want=vr_keys_feiyi_dilu
		seen=" "
		dup=""
		for w in ${VR_KG[$x]//\?/}; do
			[[ $seen == *" $w "* ]] && dup+=" $w"
			seen+="$w "
		done
		[[ -z $dup ]] || add "$name" vmrun-keys "the $x group of DILU_KEYS holds a duplicate:$dup"
		[[ ${VR_KG[$x]} == "${!want}" ]] || add "$name" vmrun-keys "the $x group of DILU_KEYS must be exactly [${!want}] in order: got [${VR_KG[$x]}]"
	done
	# every forwarded key is in its own script's group
	for x in tailscale feiyi; do
		[[ -n ${VR_FORKEYS[$x]:-} ]] || { add "$name" vmrun-keys "the $x block has no 'for k in <keys>; do' line"; continue; }
		for k in ${VR_FORKEYS[$x]}; do
			[[ " ${VR_KG[$x]//\?/} " == *" $k "* ]] || add "$name" vmrun-keys "the $x block forwards $k, which is not in the $x group of DILU_KEYS"
		done
	done
	[[ ${VR_FORKEYS[tailscale]:-} == "$vr_keys_tailscale" ]] || add "$name" vmrun-keys "the tailscale block must forward exactly: $vr_keys_tailscale (got: ${VR_FORKEYS[tailscale]:-none})"
	[[ ${VR_FORKEYS[feiyi]:-} == "$vr_keys_feiyi" ]] || add "$name" vmrun-keys "the feiyi block must forward exactly the 17 feiyi keys of FR-010, in order (got: ${VR_FORKEYS[feiyi]:-none})"
	# each script reads only names in its block's list (FR-011: no second allowlist on the VM, so this is the pin)
	vr_script_reads
	for x in tailscale feiyi; do
		# TAILSCALE_UPDATE_ONLY is a mode flag the tailscale block adds itself, not a key from DILU_KEYS
		for k in ${VR_READS[$x]:-}; do
			[[ $k == TAILSCALE_UPDATE_ONLY || " ${VR_FORKEYS[$x]:-} " == *" $k "* ]] || add "$name" vmrun-keys "scripts/gcp-vm/$x.sh reads GCPVM_IN_$k, which the $x block does not forward"
		done
	done
	# no --command string holds a key name (AC-009)
	all="$VR_KBASE ${VR_KG[tailscale]} ${VR_KG[feiyi]} ${VR_KG[runner]}"
	for l in "${VR_RUNLINES[@]}"; do
		[[ $l == *--command* ]] || continue
		for k in $all; do
			[[ $l != *"$k"* ]] || add "$name" vmrun-keys "a --command string names the key $k"
		done
	done
}

# check_runner_caps NAME TEXT: AC-010, FR-005, FR-006 on scripts/gcp-vm/runner.sh text.
check_runner_caps() {
	local name=$1 text=$2 f n=0 rest
	for f in '--memory 160m --memory-swap 512m' '--cpu-shares 128 --oom-score-adj 1000'; do
		[[ $text == *"$f"* ]] || add "$name" runner-caps "runner.sh lacks the runner container flags: $f"
	done
	[[ $text =~ CONFIG_REV=7([^0-9]|$) ]] || add "$name" runner-caps "runner.sh must set CONFIG_REV=7 (a flag changed, so the revision moves)"
	rest=$text
	while [[ $rest == *'--memory 256m'* ]]; do
		((n++))
		rest=${rest#*'--memory 256m'}
	done
	((n == 1)) || add "$name" runner-caps "--memory 256m must stay on the registration container only, found $n times"
	[[ $text == *'640 + 160 + 80 = 880 MB of caps on a 1 GB VM'* ]] || add "$name" runner-caps "runner.sh must name the budget: 640 + 160 + 80 = 880 MB of caps on a 1 GB VM"
}

vr_ci_file=.github/workflows/ci.yml
ci_text=$(<"$vr_ci_file")
vr_runner=""
[[ -f scripts/gcp-vm/runner.sh ]] && vr_runner=$(<scripts/gcp-vm/runner.sh)
clear_state
if [[ -f $vr_file ]]; then
	vr=$(<"$vr_file")
	check_vm_run "$vr_file" "$vr" "$ci_text"
else
	vr=""
	msgs=("FAIL $vr_file: [vm-run-workflow] the workflow does not exist yet (spec 009 T001 renames vm-run.yml, T008 edits it)")
fi
if [[ -n $vr_runner ]]; then
	check_runner_caps scripts/gcp-vm/runner.sh "$vr_runner"
else
	msgs+=("FAIL scripts/gcp-vm/runner.sh: [runner-caps] the script does not exist yet (spec 009 T001 renames scripts/vm, T002 sets the caps)")
fi
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi

vr_msgs() { # text ci_text
	clear_state
	check_vm_run fixture "$1" "$2"
	joined
}
vr_pass() { # name text [ci_text]
	local out
	out=$(vr_msgs "$2" "${3:-$ci_text}")
	[[ -z ${out//$'\n'/} ]] || { echo "FAIL self-test: $1 should pass but got: $out"; st_fail=1; }
}
vr_fail() { # name tag text [ci_text]
	local out
	out=$(vr_msgs "$3" "${4:-$ci_text}")
	[[ $out == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2], got: ${out:-nothing}"; st_fail=1; }
}
vr_mut() { # name tag old new  (replaces the first match in vr)
	local t=${vr/"$3"/"$4"}
	[[ $t != "$vr" ]] || { echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"; st_fail=1; return; }
	vr_fail "$1" "$2" "$t"
}

# The fixtures need the real file; until T008 lands the workflow the real-file rule above is the failing one.
if [[ -n $vr ]]; then
	vr_pass "gcp-vm-run.yml, the real file" "$vr"
	vr_pass "gcp-vm-run.yml, CRLF line endings" "${vr//$'\n'/$'\r\n'}"
	vr_pass "gcp-vm-run.yml, blank lines in the run step are ignored (spec 008 T002)" "${vr/"unset GH_TOKEN"/"unset GH_TOKEN"$'\n\n          \n'}"

	# 1. trigger (AC-001)
	for vr_k in push pull_request schedule; do
		vr_mut "$vr_k trigger added" vmrun-trigger $'\non:\n' $'\non:\n'"  $vr_k:"$'\n'
	done
	vr_mut "inline on: with a second trigger" vmrun-trigger $'\non:\n' $'\non: [workflow_dispatch, push]\n'
	# 2. input type, default, name (AC-009)
	vr_mut "string input" vmrun-input "type: boolean" "type: string"
	vr_mut "input defaults to true" vmrun-input "default: false" "default: true"
	for vr_k in Runner run_x a1; do
		vr_mut "input name $vr_k" vmrun-input $'      runner:\n' "      $vr_k:"$'\n'
	done
	# 8. a path in the description (critic B1)
	vr_mut "scripts/ path in the input description" vmrun-input "description: runner.sh (" "description: scripts/gcp-vm/runner.sh ("
	# 3. input without env line or if block
	vr_foo=$'\n      foo:\n        description: foo.sh (an extra script)\n        type: boolean\n        default: false'
	vr_mut "input with no env line, term or if block" vmrun-block "        default: false" "        default: false$vr_foo"
	vr_mut "env line without an input" vmrun-block "      RUN_RUNNER: \${{ inputs.runner }}" $'      RUN_RUNNER: ${{ inputs.runner }}\n      RUN_FOO: ${{ inputs.runner }}'
	vr_mut "env line for another input" vmrun-block 'RUN_RUNNER: ${{ inputs.runner }}' 'RUN_RUNNER: ${{ inputs.other }}'
	vr_mut "if block without a step-2 term" vmrun-block '$RUN_RUNNER == true ]] || {' '$RUN_OTHER == true ]] || {'
	vr_mut "if block for the wrong input" vmrun-block 'if [[ $RUN_RUNNER == true ]]; then' 'if [[ $RUN_OTHER == true ]]; then'
	# 4. job guard (AC-003)
	vr_mut "job if weakened with || true" vmrun-if "if: github.ref == 'refs/heads/main'" "if: github.ref == 'refs/heads/main' || true"
	vr_mut "job if on another branch" vmrun-if "refs/heads/main'" "refs/heads/dev'"
	vr_mut "job if removed" vmrun-if $'    if: github.ref == \'refs/heads/main\'\n' ""
	# 5, perms, timeout, checkout, concurrency (AC-007, AC-008, AC-014)
	vr_mut "environment prod" vmrun-env "environment: vm" "environment: prod"
	vr_mut "workflow permissions write" vmrun-perms "  contents: read" "  contents: write"
	vr_mut "job permissions with an extra scope" vmrun-perms "      contents: read" $'      contents: read\n      issues: write'
	vr_mut "timeout above the cap" vmrun-timeout "timeout-minutes: 20" "timeout-minutes: 21"
	vr_mut "timeout zero" vmrun-timeout "timeout-minutes: 20" "timeout-minutes: 0"
	vr_mut "timeout not a number" vmrun-timeout "timeout-minutes: 20" "timeout-minutes: soon"
	vr_mut "checkout persists credentials" vmrun-checkout "persist-credentials: false" "persist-credentials: true"
	vr_mut "checkout by tag" vmrun-checkout "actions/checkout@" "actions/checkout@v4 #"
	vr_mut "another concurrency group" vmrun-concurrency "group: vm-setup" "group: vm-other"
	vr_mut "cancel-in-progress true" vmrun-concurrency "cancel-in-progress: false" "cancel-in-progress: true"
	# steps (AC-005, AC-007)
	vr_mut "step 2 calls dilu-gcp-ssh" vmrun-steps 'exit 1; }' $'exit 1; }\n          dilu-gcp-ssh --help'
	vr_mut "step 2 check no longer exits" vmrun-steps "== true ]] || {" "== true ]] && {"
	vr_mut "step 2 shell loses -euo pipefail" vmrun-steps "shell: bash --noprofile --norc -euo pipefail {0}" "shell: bash --noprofile --norc {0}"
	vr_mut "step 3 shell loses -euo pipefail" vmrun-steps "shell: dilu-env bash --noprofile --norc -euo pipefail {0}" "shell: dilu-env bash --noprofile --norc {0}"
	vr_mut "extra job" vmrun-steps $'\n    steps:\n' $'\n  other:\n    runs-on: ubuntu-24.04\n    steps: []\n\n  vm-run2:\n    steps:\n'
	vr_mut "step 2 continue-on-error" vmrun-steps $'      - name: Select scripts\n' $'      - name: Select scripts\n        continue-on-error: true\n'
	vr_mut "step 3 continue-on-error" vmrun-steps $'      - name: Run the VM scripts\n' $'      - name: Run the VM scripts\n        continue-on-error: true\n'
	vr_mut "step 3 if: false" vmrun-steps $'      - name: Run the VM scripts\n' $'      - name: Run the VM scripts\n        if: false\n'
	vr_mut "job continue-on-error" vmrun-steps $'    timeout-minutes: 20\n' $'    timeout-minutes: 20\n    continue-on-error: true\n'
	vr_mut "step 2 check ORed with true" vmrun-steps '$RUN_RUNNER == true ]] || {' '$RUN_RUNNER == true || true == true ]] || {'
	vr_mut "step 2 check led by true" vmrun-steps '[[ $RUN_TAILSCALE == true ||' 'true || [[ $RUN_TAILSCALE == true ||'
	vr_mut "container runs as another user" vmrun-container "options: --user 1001" "options: --user 0"
	# token, expr, github files (AC-009)
	vr_mut "second BWS_ACCESS_TOKEN use" vmrun-token $'    env:\n      RUN_TAILSCALE' $'    env:\n      BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}\n      RUN_TAILSCALE'
	# 7. input expression inside a run block
	vr_mut "inputs expression inside a run block" vmrun-expr 'exit 1; }' $'exit 1; }\n          echo "${{ inputs.runner }}"'
	vr_mut "inputs expression on a step env line" vmrun-expr 'BWS_ACCESS_TOKEN: ${{' 'RUN_X: ${{ inputs.runner }}'$'\n          BWS_ACCESS_TOKEN: ${{'
	vr_mut "GITHUB_ENV write" vmrun-github-file 'exit 1; }' $'exit 1; }\n          echo x >>"$GITHUB_ENV"'
	vr_mut "set -x" vmrun-github-file 'exit 1; }' $'exit 1; }\n          set -x'
	vr_mut "artifact upload" vmrun-github-file "      - name: Select scripts" $'      - uses: actions/upload-artifact@v4\n      - name: Select scripts'
	# 6. scripts (AC-009, FR-013)
	vr_mut "setup.sh named in the run step" vmrun-script '$(<scripts/gcp-vm/runner.sh)' '$(<scripts/gcp-vm/setup.sh)'
	vr_mut "boot.sh named in the run step" vmrun-script '$(<scripts/gcp-vm/runner.sh)' '$(<scripts/gcp-vm/boot.sh)'
	vr_mut "a script that is not a file" vmrun-script '$(<scripts/gcp-vm/runner.sh)' '$(<scripts/gcp-vm/nothere.sh)'
	# 10. extra lines in the run block (AC-007, AC-012)
	vr_mut "extra echo of a secret inside the if block" vmrun-runblock "unset GH_TOKEN" $'unset GH_TOKEN\n            echo "$GCP_SA_KEY"'
	vr_mut "comment line inside the if block" vmrun-runblock "unset GH_TOKEN" $'unset GH_TOKEN\n            # harmless'
	vr_mut "set +e inside the if block" vmrun-runblock "unset GH_TOKEN" $'unset GH_TOKEN\n            set +e'
	vr_mut "|| true on the online line" vmrun-runblock "gh-runner-api.sh online" "gh-runner-api.sh online || true"
	vr_mut "line after the first if block" vmrun-runblock "          fi" $'          fi\n          echo done'

	# --- spec 009 fixtures 1 to 12 (plan "Test plan"); the numbers are the plan's -----------------------
	# 1 (AC-004): inputs in the order feiyi, tailscale, runner
	vr_t=${vr/$'      tailscale:\n'/$'      @swap:\n'}
	vr_t=${vr_t/$'      feiyi:\n'/$'      tailscale:\n'}
	vr_t=${vr_t/$'      @swap:\n'/$'      feiyi:\n'}
	[[ $vr_t != "$vr" ]] || { echo "FAIL self-test: fixture 1 did not change the file (bad test)"; st_fail=1; }
	vr_fail "fixture 1: inputs in the wrong order" vmrun-input "$vr_t"
	# 2 (AC-004): the RUN_FEIYI env line is missing
	vr_mut "fixture 2: RUN_FEIYI env line missing" vmrun-block $'      RUN_FEIYI: ${{ inputs.feiyi }}\n' ""
	# 3 (AC-006): the tailscale and feiyi if blocks swapped
	vr_t=${vr/'$RUN_TAILSCALE == true ]]; then'/'$RUN_@SWAP == true ]]; then'}
	vr_t=${vr_t/'$RUN_FEIYI == true ]]; then'/'$RUN_TAILSCALE == true ]]; then'}
	vr_t=${vr_t/'$RUN_@SWAP == true ]]; then'/'$RUN_FEIYI == true ]]; then'}
	[[ $vr_t != "$vr" ]] || { echo "FAIL self-test: fixture 3 did not change the file (bad test)"; st_fail=1; }
	vr_fail "fixture 3: the feiyi block runs before the tailscale block" vmrun-order "$vr_t"
	# 4 (AC-009): an extra echo of the value in the tailscale block
	vr_mut "fixture 4: echo \"\$v\" in the tailscale block" vmrun-runblock 'v=${!k:-}' $'v=${!k:-}\n          echo "$v"'
	# 5 (AC-008): a forwarded key that is not in DILU_KEYS
	vr_mut "fixture 5: a for-list key not in DILU_KEYS" vmrun-keys 'for k in TAILSCALE_OAUTH_CLIENT_SECRET' 'for k in TAILSCALE_OAUTH_CLIENT_SECRET TS_UNLISTED'
	# 6 (AC-008): the six leading keys reordered
	vr_mut "fixture 6: the six vm-setup keys reordered" vmrun-keys 'DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID' 'DILU_KEYS: "GCP_PROJECT_ID GCP_SA_KEY'
	# 7 (AC-008): a duplicate in DILU_KEYS
	vr_mut "fixture 7: a duplicate key in the feiyi group" vmrun-keys "FEIYI_BACKUP_PASSPHRASE?' ||" "FEIYI_BACKUP_PASSPHRASE? CODEX_MODEL' ||"
	# the feiyi group gated on the tailscale input, and a GCP key gated on an input
	vr_mut "the feiyi group gated on the wrong input" vmrun-keys 'inputs.feiyi && ' 'inputs.tailscale && '
	vr_mut "the four GCP keys gated on an input" vmrun-keys 'DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME' "DILU_KEYS: \"\${{ inputs.runner && 'GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME' || '' }}"
	vr_mut "CODEX_BASE_URL in the tailscale group" vmrun-keys "TAILSCALE_TAGS' ||" "TAILSCALE_TAGS CODEX_BASE_URL' ||"
	vr_mut "a forwarded key missing from its group" vmrun-keys "TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS' ||" "TAILSCALE_OAUTH_CLIENT_SECRET' ||"
	# 8 (AC-009): a key name inside a --command string
	vr_mut "fixture 8: a key name in --command" vmrun-keys 'exit 66;' 'exit 66; : TAILSCALE_TAGS;'
	# 9 (FR-012): the feiyi remote timeout changed
	vr_mut "fixture 9: feiyi timeout -k 45 480 changed" vmrun-runblock 'timeout -k 45 480' 'timeout -k 45 900'
	# 10 (AC-014): the control-character and size check removed from the tailscale block
	vr_chk='[[ $v != *[[:cntrl:]]* && ${#v} -le 4096 ]] || { echo "gcp-vm-run: $k holds a control character or is over 4096 characters"; exit 1; }'
	vr_mut "fixture 10: the control-character check removed" vmrun-runblock "$vr_chk" "true"
	# 11 (AC-007): a renamed environment
	vr_mut "fixture 11: environment: gcp-vm" vmrun-env "environment: vm" "environment: gcp-vm"
	# 12 (FR-001): the guard message still says vm-run
	vr_mut "fixture 12: guard message still vm-run:" vmrun-steps 'echo "gcp-vm-run: tick at least one script"' 'echo "vm-run: tick at least one script"'
	# extra: the other inputs in the order, the hard-coded key lists, the timeout of the tailscale block
	vr_mut "tailscale timeout changed" vmrun-runblock 'timeout -k 45 180' 'timeout -k 45 300'
	vr_mut "the tailscale block drops -k 45" vmrun-runblock 'timeout -k 45 180' 'timeout 180'
	vr_mut "DILU_KEYS loses a feiyi key" vmrun-keys ' FEIYI_BACKUP_TURSO_URL? FEIYI_BACKUP_TURSO_TOKEN?' ' FEIYI_BACKUP_TURSO_TOKEN?'
	vr_mut "the empty-script guard is dropped" vmrun-runblock '[[ -n $s ]] || exit 66; ' ''

	# the update-only mode flag: a workflow_call input, one RUN_ env line, one header line in the tailscale block
	vr_uo='[[ $RUN_TAILSCALE_UPDATE_ONLY != true ]] || hdr+=$'\''TAILSCALE_UPDATE_ONLY=1\n'\'
	vr_ui=$'      tailscale_update_only:\n        type: boolean\n        default: false'
	vr_mut "update-only input removed" vmrun-call "$vr_ui" ""
	vr_mut "update-only input defaults to true" vmrun-call "$vr_ui" $'      tailscale_update_only:\n        type: boolean\n        default: true'
	vr_mut "update-only input is a string" vmrun-call "$vr_ui" $'      tailscale_update_only:\n        type: string\n        default: false'
	vr_mut "update-only env line removed" vmrun-block $'      RUN_TAILSCALE_UPDATE_ONLY: ${{ inputs.tailscale_update_only }}\n' ""
	vr_mut "update-only env line reads another input" vmrun-block 'RUN_TAILSCALE_UPDATE_ONLY: ${{ inputs.tailscale_update_only }}' 'RUN_TAILSCALE_UPDATE_ONLY: ${{ inputs.runner }}'
	vr_mut "update-only header line dropped" vmrun-runblock "$vr_uo" "true"
	vr_mut "update-only header always sent" vmrun-runblock '$RUN_TAILSCALE_UPDATE_ONLY != true ]] || ' ""
	vr_mut "update-only header sent as a key" vmrun-runblock "TAILSCALE_UPDATE_ONLY=1" "TAILSCALE_UPDATE_ONLY=true"

	# vmrun-drift (AC-012, AC-013, AC-015): the runner block against vm-setup, and the DILU_KEYS prefix
	vr_mut "drift: one word changed in a shared line" vmrun-drift "gh-runner-api.sh online" "gh-runner-api.sh offline"
	vr_mut "drift: mask line changed" vmrun-drift 'echo "::add-mask::$tok"' 'echo "::mask::$tok"'
	vr_mut "drift: one shared line removed" vmrun-drift 'exit "$vrc"' ""
	vr_mut "drift: one of the six leading keys changed" vmrun-drift 'GCP_ZONE GCP_VM_NAME' 'GCP_ZONE GCP_VM_NOME'
	vr_mut "keys: the runner group without GH_TOKEN, which the feiyi group also holds" vmrun-keys "' GH_TOKEN GH_RUNNER_REPO'" "' GH_RUNNER_REPO'"
	vr_mut "keys: an extra key in the runner group" vmrun-keys "GH_RUNNER_REPO' ||" "GH_RUNNER_REPO EXTRA_KEY' ||"
	vr_fail "drift: ci.yml copy changed, gcp-vm-run.yml not" vmrun-drift "$vr" "${ci_text/"gh-runner-api.sh online"/"gh-runner-api.sh status"}"
	vr_fail "drift: ci.yml keys changed, gcp-vm-run.yml not" vmrun-drift "$vr" "${ci_text/'GH_RUNNER_REPO"'/'GH_RUNNER_REPO EXTRA_KEY"'}"
	[[ ${ci_text/'GH_RUNNER_REPO"'/'GH_RUNNER_REPO EXTRA_KEY"'} != "$ci_text" ]] || { echo "FAIL self-test: the ci.yml keys fixture did not change the file (bad test)"; st_fail=1; }
	vr_fail "drift: ci.yml holds no vm-setup" vmrun-drift "$vr" "name: ci"
	vr_fail "concurrency: ci.yml group changed" vmrun-concurrency "$vr" "${ci_text/"group: vm-setup"/"group: vm-moved"}"
	# the mask must precede the printf that sends the value over SSH (AC-013)
	vr_mask='[[ -z $tok ]] || echo "::add-mask::$tok"'
	vr_on='GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online'
	vr_swap=${vr/"$vr_mask"/}
	vr_swap=${vr_swap/"$vr_on"/"$vr_mask"$'\n            '"$vr_on"}
	vr_fail "drift: mask moved after the printf line" vmrun-drift "$vr_swap"
	[[ $vr_swap != "$vr" ]] || { echo "FAIL self-test: mask fixture did not change the file (bad test)"; st_fail=1; }

	# Properties over the real text.
	vr_lines=()
	while IFS= read -r vr_l; do vr_lines+=("$vr_l"); done <<<"$vr"

	# I3, I4: dropping any one shared (runner) line fails both the exact-lines and the drift rule.
	vr_ci_read "$ci_text"
	for vr_s in "${CI_RUN[@]}"; do
		vr_cut=""
		vr_hit=0
		for vr_l in "${vr_lines[@]}"; do
			vr_trim "$vr_l"
			if ((!vr_hit)) && [[ $REPLY == "$vr_s" ]]; then
				vr_hit=1
				continue
			fi
			vr_cut+=$vr_l$'\n'
		done
		((vr_hit)) || { echo "FAIL self-test: shared line not found in gcp-vm-run.yml: $vr_s"; st_fail=1; continue; }
		vr_fail "dropped shared line ($vr_s) fails vmrun-runblock" vmrun-runblock "$vr_cut"
		vr_fail "dropped shared line ($vr_s) fails vmrun-drift" vmrun-drift "$vr_cut"
	done

	# I4 over every block: dropping any one line of the run step (tailscale, feiyi or runner) fails vmrun-runblock.
	vr_parse "$vr"
	vr_runlines=("${VR_RUNLINES[@]}")
	((${#vr_runlines[@]} >= 24)) || { echo "FAIL self-test: the run step has only ${#vr_runlines[@]} lines, want the three blocks"; st_fail=1; }
	for vr_s in "${vr_runlines[@]}"; do
		vr_cut=""
		vr_hit=0
		for vr_l in "${vr_lines[@]}"; do
			vr_trim "$vr_l"
			if ((!vr_hit)) && [[ $REPLY == "$vr_s" ]]; then
				vr_hit=1
				continue
			fi
			vr_cut+=$vr_l$'\n'
		done
		((vr_hit)) || { echo "FAIL self-test: run line not found in gcp-vm-run.yml: $vr_s"; st_fail=1; continue; }
		vr_fail "dropped run line (${vr_s:0:40}) fails vmrun-runblock" vmrun-runblock "$vr_cut"
	done

	# I5: dropping any one name from DILU_KEYS fails vmrun-keys.
	vr_parse "$vr"
	vr_keys_line
	vr_kl=$VR_KEYSLINE
	vr_key_groups || { echo "FAIL self-test: DILU_KEYS of gcp-vm-run.yml does not parse"; st_fail=1; }
	vr_w=() vr_raw=()
	# read -ra, not an unquoted expansion: nullglob would expand the ? of a marked key away
	read -ra vr_all <<<"$VR_KBASE ${VR_KG[tailscale]:-} ${VR_KG[feiyi]:-} ${VR_KG[runner]:-}"
	for vr_k in "${vr_all[@]}"; do
		vr_raw+=("$vr_k"); vr_k=${vr_k//\?/}
		[[ " ${vr_w[*]:-} " == *" $vr_k "* ]] || vr_w+=("$vr_k")
	done
	((${#vr_w[@]} == 24)) || { echo "FAIL self-test: DILU_KEYS of gcp-vm-run.yml has ${#vr_w[@]} distinct names, want 24"; st_fail=1; }
	for vr_k in "${vr_raw[@]}"; do
		vr_nk=${vr_kl/" $vr_k"/}
		[[ $vr_nk != "$vr_kl" ]] || vr_nk=${vr_kl/"$vr_k"/}
		vr_t=${vr/"$vr_kl"/"$vr_nk"}
		[[ $vr_t != "$vr" ]] || { echo "FAIL self-test: DILU_KEYS fixture did not change the file (bad test)"; st_fail=1; continue; }
		vr_fail "dropping $vr_k from DILU_KEYS fails vmrun-keys" vmrun-keys "$vr_t"
	done

	# feiyi keys: exactly CODEX_API_KEY, GH_TOKEN and PASEO_PASSWORD are required; flipping any one fails vmrun-keys
	vr_opt=() vr_req=()
	read -ra vr_fk <<<"${VR_KG[feiyi]:-}"
	for vr_k in "${vr_fk[@]}"; do
		if [[ $vr_k == *'?' ]]; then vr_opt+=("${vr_k%'?'}"); else vr_req+=("$vr_k"); fi
	done
	[[ ${vr_req[*]:-} == "CODEX_API_KEY GH_TOKEN PASEO_PASSWORD" ]] || { echo "FAIL self-test: the required feiyi keys must be exactly CODEX_API_KEY GH_TOKEN PASEO_PASSWORD, got: ${vr_req[*]:-none}"; st_fail=1; }
	((${#vr_opt[@]} == 14)) || { echo "FAIL self-test: ${#vr_opt[@]} optional feiyi keys, want 14"; st_fail=1; }
	for vr_k in "${vr_opt[@]}" "${vr_req[@]}"; do
		if [[ " ${vr_opt[*]} " == *" $vr_k "* ]]; then vr_nk=${vr_kl/" $vr_k?"/" $vr_k"}; vr_how="loses its ?"; else vr_nk=${vr_kl/" $vr_k "/" $vr_k? "}; vr_how="gains a ?"; fi
		vr_t=${vr/"$vr_kl"/"$vr_nk"}
		[[ $vr_t != "$vr" ]] || { echo "FAIL self-test: the ? fixture for $vr_k did not change the file (bad test)"; st_fail=1; continue; }
		vr_fail "$vr_k $vr_how in DILU_KEYS fails vmrun-keys" vmrun-keys "$vr_t"
	done
	vr_mut "? on a tailscale key" vmrun-keys " TAILSCALE_TAGS'" " TAILSCALE_TAGS?'"
	vr_mut "? on a GCP key" vmrun-keys " GCP_ZONE " " GCP_ZONE? "
	vr_mut "? on a runner key" vmrun-keys " GH_RUNNER_REPO'" " GH_RUNNER_REPO?'"
	vr_mut "? in the feiyi for-loop" vmrun-keys "for k in CODEX_BASE_URL CODEX_API_KEY" "for k in CODEX_BASE_URL? CODEX_API_KEY"
fi

# runner caps (AC-010, FR-005, FR-006): the real file passes; one mutation each fails with [runner-caps]
rc_msgs() { # text
	clear_state
	check_runner_caps fixture "$1"
	joined
}
rc_fail() { # name old new
	local t=${vr_runner/"$2"/"$3"} out
	[[ $t != "$vr_runner" ]] || { echo "FAIL self-test: $1 mutation did not change runner.sh (bad test)"; st_fail=1; return; }
	out=$(rc_msgs "$t")
	[[ $out == *"[runner-caps]"* ]] || { echo "FAIL self-test: $1 should fail with [runner-caps], got: ${out:-nothing}"; st_fail=1; }
}
if [[ -n $vr_runner ]]; then
	# fixture 13 and 14 of the plan live in tests/vm-runner.sh as well (argv and revision); here they pin the text
	rc_fail "fixture 13: --memory 256m back on the runner" '--memory 160m' '--memory 256m'
	rc_fail "fixture 14: CONFIG_REV=6" 'CONFIG_REV=7' 'CONFIG_REV=6'
	rc_fail "runner oom score lowered" '--oom-score-adj 1000' '--oom-score-adj 500'
	rc_fail "runner cpu shares raised" '--cpu-shares 128' '--cpu-shares 1024'
	rc_fail "runner container swap ceiling changed" '--memory-swap 512m' '--memory-swap 1g'
	rc_fail "registration container also at 160m" '--memory 256m' '--memory 160m'
fi
# vm-run END

# --- spec 010: rules for .github/workflows/gcp-vm-tailscale-update.yml ---
# tsu BEGIN
# Text checks on the frozen caller of specs/010-tailscale-auto-update/plan.md "Interfaces": indents 2/4/6,
# no flow maps, no anchors. They catch accidental drift, like the vm-run rules above.
tsu_file=.github/workflows/gcp-vm-tailscale-update.yml
tsu_cron='17 20 * * 6'
tsu_uses=./.github/workflows/gcp-vm-run.yml
tsu_with='tailscale: true|feiyi: false|runner: false|tailscale_update_only: true|'

# check_tsu NAME TEXT: the tags are tsu-shape, tsu-trigger, tsu-cron, tsu-call and tsu-perms.
check_tsu() {
	local name=$1 l t ind top="" tops="" on_keys="" on_extra="" n_cron=0 cron="" wperm="" jperm=""
	local njobs=0 jobk="" uses="" with="" secrets="" jother=""
	while IFS= read -r l || [[ -n $l ]]; do
		l=${l%$'\r'}
		[[ $l =~ ^[[:space:]]*(#.*)?$ ]] && continue
		ind=${l%%[! ]*}
		ind=${#ind}
		vr_trim "$l"
		t=$REPLY
		if ((ind == 0)); then
			top=${t%%:*}
			tops+=" $top"
			continue
		fi
		case $top in
		on)
			if ((ind == 2)); then
				on_keys+=" ${t%%:*}"
			elif [[ $t =~ $re_cron ]]; then
				((n_cron++))
				cron=${BASH_REMATCH[1]}
			else
				on_extra+=" [$t]"
			fi
			;;
		permissions) ((ind == 2)) && wperm+=$t'|' ;;
		jobs)
			if ((ind == 2)); then
				((njobs++))
			elif ((ind == 4)); then
				jobk=${t%%:*}
				vr_trim "${t#*:}"
				case $jobk in
				uses) uses=$REPLY ;;
				secrets) secrets=$REPLY ;;
				permissions | with) ;;
				*) jother+=" $jobk" ;;
				esac
			elif ((ind == 6)); then
				case $jobk in
				permissions) jperm+=$t'|' ;;
				with) with+=$t'|' ;;
				esac
			fi
			;;
		esac
	done <<<"$2"
	[[ $tops == " name on permissions jobs" ]] || add "$name" tsu-shape "the top-level keys must be name, on, permissions, jobs, found:$tops"
	[[ $on_keys == " schedule workflow_dispatch" && -z $on_extra ]] || add "$name" tsu-trigger "on: must hold schedule and workflow_dispatch only, with no inputs, found:$on_keys$on_extra"
	[[ $n_cron == 1 && $cron == "$tsu_cron" ]] || add "$name" tsu-cron "the one cron must be '$tsu_cron', found $n_cron: '$cron'"
	((njobs == 1)) || add "$name" tsu-call "the workflow needs exactly one job, found $njobs"
	[[ $uses == "$tsu_uses" ]] || add "$name" tsu-call "the job must use $tsu_uses, found '$uses'"
	[[ $with == "$tsu_with" ]] || add "$name" tsu-call "with: must be exactly tailscale: true, feiyi: false, runner: false, tailscale_update_only: true, found '$with'"
	[[ $secrets == inherit ]] || add "$name" tsu-call "the job must set secrets: inherit (the caller passes the environment secret), found '$secrets'"
	[[ -z $jother ]] || add "$name" tsu-call "the job may hold only permissions, uses, with and secrets, found:$jother"
	[[ $wperm == 'contents: read|' ]] || add "$name" tsu-perms "workflow permissions must be contents: read only, found '$wperm'"
	[[ $jperm == 'contents: read|' ]] || add "$name" tsu-perms "job permissions must be contents: read only, found '$jperm'"
}

clear_state
if [[ -f $tsu_file ]]; then
	tsu=$(<"$tsu_file")
	check_tsu "$tsu_file" "$tsu"
else
	tsu=""
	msgs=("FAIL $tsu_file: [tsu-file] the workflow does not exist yet (spec 010 T003)")
fi
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi

tsu_msgs() { # text
	clear_state
	check_tsu fixture "$1"
	joined
}
tsu_mut() { # name tag old new  (replaces the first match in tsu)
	local t=${tsu/"$3"/"$4"} out
	[[ $t != "$tsu" ]] || { echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"; st_fail=1; return; }
	out=$(tsu_msgs "$t")
	[[ $out == *"[$2]"* ]] || { echo "FAIL self-test: $1 should fail with [$2], got: ${out:-nothing}"; st_fail=1; }
}
tsu_pass() { # name text
	local out
	out=$(tsu_msgs "$2")
	[[ -z ${out//$'\n'/} ]] || { echo "FAIL self-test: $1 should pass but got: $out"; st_fail=1; }
}
if [[ -n $tsu ]]; then
	tsu_pass "gcp-vm-tailscale-update.yml, the real file" "$tsu"
	tsu_pass "gcp-vm-tailscale-update.yml, CRLF line endings" "${tsu//$'\n'/$'\r\n'}"
	tsu_pass "gcp-vm-tailscale-update.yml, a comment line is ignored" "${tsu/"  workflow_dispatch:"/"  # manual start
  workflow_dispatch:"}"
	# triggers (AC-001)
	tsu_mut "push trigger added" tsu-trigger "  workflow_dispatch:" $'  push:\n  workflow_dispatch:'
	tsu_mut "pull_request trigger added" tsu-trigger "  workflow_dispatch:" $'  pull_request:\n  workflow_dispatch:'
	tsu_mut "workflow_dispatch removed" tsu-trigger $'  workflow_dispatch:\n' ""
	tsu_mut "workflow_dispatch with an input" tsu-trigger "  workflow_dispatch:" $'  workflow_dispatch:\n    inputs:\n      feiyi:\n        type: boolean'
	tsu_mut "schedule removed" tsu-trigger $'  schedule:\n    - cron: \'17 20 * * 6\'\n' ""
	# cron (AC-002)
	tsu_mut "second cron" tsu-cron "    - cron: '17 20 * * 6'" $'    - cron: \'17 20 * * 6\'\n    - cron: \'17 21 * * 0\''
	tsu_mut "cron without a line" tsu-cron $'    - cron: \'17 20 * * 6\'\n' ""
	tsu_mut "cron on another weekday" tsu-cron "'17 20 * * 6'" "'17 20 * * 0'"
	tsu_mut "cron at another hour" tsu-cron "'17 20 * * 6'" "'17 21 * * 6'"
	tsu_mut "cron at another minute" tsu-cron "'17 20 * * 6'" "'18 20 * * 6'"
	tsu_mut "cron every day" tsu-cron "'17 20 * * 6'" "'17 20 * * *'"
	# the call (AC-003, AC-004)
	tsu_mut "tailscale off" tsu-call "tailscale: true" "tailscale: false"
	tsu_mut "feiyi on" tsu-call "feiyi: false" "feiyi: true"
	tsu_mut "runner on" tsu-call "runner: false" "runner: true"
	tsu_mut "update-only off" tsu-call "tailscale_update_only: true" "tailscale_update_only: false"
	tsu_mut "update-only line dropped" tsu-call $'      tailscale_update_only: true\n' ""
	tsu_mut "a fourth with key" tsu-call "      runner: false" $'      runner: false\n      extra: true'
	tsu_mut "feiyi line dropped" tsu-call $'      feiyi: false\n' ""
	tsu_mut "another reusable workflow" tsu-call "uses: ./.github/workflows/gcp-vm-run.yml" "uses: ./.github/workflows/ci.yml"
	tsu_mut "secrets dropped" tsu-call $'\n    secrets: inherit' ""
	tsu_mut "secrets passed by name" tsu-call "    secrets: inherit" $'    secrets:\n      BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}'
	tsu_mut "environment on the calling job" tsu-call "    uses:" $'    environment: vm\n    uses:'
	tsu_mut "a second job" tsu-call "    secrets: inherit" $'    secrets: inherit\n  other:\n    uses: ./.github/workflows/gcp-vm-run.yml'
	tsu_mut "top-level env" tsu-shape $'\njobs:' $'\nenv:\n  A: b\n\njobs:'
	tsu_mut "workflow permissions removed" tsu-shape $'permissions:\n  contents: read\n\n' ""
	# permissions (AC-005)
	tsu_mut "workflow permissions write" tsu-perms "  contents: read" "  contents: write"
	tsu_mut "workflow permissions with an extra scope" tsu-perms "  contents: read" $'  contents: read\n  issues: write'
	tsu_mut "job permissions write" tsu-perms "      contents: read" "      contents: write"
	tsu_mut "job permissions with an extra scope" tsu-perms "      contents: read" $'      contents: read\n      issues: write'
	tsu_mut "job permissions removed" tsu-perms $'    permissions:\n      contents: read\n' ""

	# the called workflow (AC-006, AC-007)
	if [[ -n $vr ]]; then
		vr_mut "workflow_call removed" vmrun-trigger $'  workflow_call:\n    inputs:\n      tailscale:\n        type: boolean\n        default: false\n      feiyi:\n        type: boolean\n        default: false\n      runner:\n        type: boolean\n        default: false\n' ""
		vr_mut "call input runner missing" vmrun-call $'      runner:\n        type: boolean\n        default: false\n' ""
		vr_mut "call input with an extra name" vmrun-call $'      runner:\n        type: boolean\n        default: false\n' $'      runner:\n        type: boolean\n        default: false\n      foo:\n        type: boolean\n        default: false\n'
		vr_mut "call inputs in another order" vmrun-call $'      tailscale:\n        type: boolean\n        default: false\n      feiyi:\n' $'      feiyi:\n        type: boolean\n        default: false\n      tailscale:\n'
		vr_mut "call input defaults to true" vmrun-call $'      feiyi:\n        type: boolean\n        default: false' $'      feiyi:\n        type: boolean\n        default: true'
		vr_mut "call input is a string" vmrun-call $'      tailscale:\n        type: boolean\n' $'      tailscale:\n        type: string\n'
		# a tailscale-only call loads exactly the six keys of the brief (AC-007)
		vr_parse "$vr"
		vr_keys_line
		if vr_key_groups; then
			[[ "$VR_KBASE ${VR_KG[tailscale]}" == "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS" ]] ||
				{ echo "FAIL self-test: a tailscale-only run must load exactly six keys, got: $VR_KBASE ${VR_KG[tailscale]}"; st_fail=1; }
		else
			echo "FAIL self-test: DILU_KEYS of gcp-vm-run.yml does not parse"
			st_fail=1
		fi
	fi
fi
# tsu END

# --- spec 021: the tailnet consumer guard (FR-015, FR-016; AC-013, AC-014; plan step 1) ---
# opi BEGIN
opi_fail() { echo "FAIL self-test: $*"; st_fail=1; }
# opi_expect NAME TAG: msgs must hold [TAG]; an empty TAG means no message at all.
opi_expect() {
	if [[ -z $2 ]]; then
		((${#msgs[@]} == 0)) || opi_fail "$1 should pass but got: ${msgs[*]}"
	else
		[[ "$(joined)" == *"[$2]"* ]] || opi_fail "$1 should fail with [$2], got: ${msgs[*]:-nothing}"
	fi
}
# scan_as NAME FILE TAG TEXT
scan_as() {
	clear_state
	scan_workflow "$2" <<<"$4"
	opi_expect "$1" "$3"
}
# swap NAME FILE TAG TEXT OLD NEW: scan_as on TEXT with the first OLD replaced.
swap() {
	local t=${4/"$5"/"$6"}
	[[ $t != "$4" ]] || { opi_fail "$1 mutation did not change the fixture (bad test)"; return; }
	scan_as "$1" "$2" "$3" "$t"
}

IFS= read -r -d '' opi_wf <<EOF
name: opi-health

on:
  workflow_dispatch:

permissions:
  contents: read

jobs:
  opi-health:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1
      options: --user 0
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Check the Orange Pi
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: \${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_TAILNET: "1"
        run: |
          echo "opi-health: checking the Pi"
EOF
scan_as "the joined workflow" "$opi_wf_path" "" "$opi_wf"

# [tailnet-env]: the base fixture's vm-setup line is rewritten in each form.
env_line="    environment: vm"
for v in 'environment: tailnet' 'environment: "tailnet"' "environment: 'tailnet'" $'environment:\n      name: tailnet' \
	'environment: {name: tailnet}' "environment: \${{ 'tailnet' }}" 'environment: Tailnet' 'ENVIRONMENT: tailnet' \
	'"environment": tailnet' 'environment : tailnet' 'environment: production' $'environment:\n      name: vm' \
	'environment: "vm"' 'environment: VM' 'environment: vm-2' 'environment: docker-hub2' 'environment: ${{ inputs.env }}'; do
	swap "[tailnet-env] $v in another workflow" fixture tailnet-env "$base" "$env_line" "    $v"
done
swap "environment: vm with a comment" fixture "" "$base" "$env_line" "$env_line # the VM"
swap "environment: docker-hub passes [tailnet-env]" fixture vm-env "$base" "$env_line" "    environment: docker-hub"
[[ "$(joined)" != *"[tailnet-env]"* ]] || opi_fail "environment: docker-hub must not raise [tailnet-env]"
swap "the word environment in a comment" fixture "" "$base" "$env_line" "    # environment: tailnet"$'\n'"$env_line"
swap "the word environment in a block scalar" fixture tailnet-env "$base" 'for t in tests/*.sh; do' 'echo "environment: tailnet"; for t in tests/*.sh; do'
for v in 'environment: tailnet' 'environment: "tailnet"' $'environment:\n      name: tailnet' 'environment: {name: tailnet}' \
	"environment: \${{ 'tailnet' }}" 'environment: prod'; do
	swap "[tailnet-env] $v in the joined workflow" "$opi_wf_path" tailnet-env "$opi_wf" "    timeout-minutes: 5" "    $v"$'\n'"    timeout-minutes: 5"
done

# [secrets] (AC-014)
allowed='secrets.BWS_ACCESS_TOKEN }}'
for v in 'secrets.OTHER }}' 'SECRETS.OTHER }}' "secrets['X'] }}" 'Secrets.BWS_ACCESS_TOKEN }}' 'secrets.bws_access_token }}' \
	'secrets.BWS_ACCESS_TOKEN_2 }}' 'secrets.BWS_ACCESS_TOKENX }}' 'secrets.TAILNET_BWS_ACCESS_TOKEN }}' \
	'secrets.BWS_ACCESS_TOKEN }}${{ secrets.OTHER }}' 'toJSON(secrets) }}' 'toJson( SECRETS ) }}' "secrets[format('{0}', 'X')] }}"; do
	swap "[secrets] $v" fixture secrets "$base" "$allowed" "$v"
done
swap "allowed token without spaces" fixture "" "$base" '${{ secrets.BWS_ACCESS_TOKEN }}' '${{secrets.BWS_ACCESS_TOKEN}}'
swap "toJSON(secrets) in a block scalar" fixture secrets "$base" 'for t in tests/*.sh; do' 'echo "${{ toJSON(secrets) }}"; for t in tests/*.sh; do'
swap "secrets[] in a block scalar" fixture secrets "$base" 'for t in tests/*.sh; do' "echo \"\${{ secrets['X'] }}\"; for t in tests/*.sh; do"
swap "secrets in a comment" fixture "" "$base" "$env_line" "$env_line"$'\n'"    # secrets: inherit, toJSON(secrets)"
for v in 'secrets.OTHER }}' "secrets['X'] }}" 'toJSON(secrets) }}' 'secrets.TAILNET_BWS_ACCESS_TOKEN }}'; do
	swap "[secrets] $v in the joined workflow" "$opi_wf_path" secrets "$opi_wf" 'secrets.BWS_ACCESS_TOKEN }}' "$v"
done
swap "secrets: inherit in the joined workflow" "$opi_wf_path" secrets "$opi_wf" "    timeout-minutes: 5" $'    timeout-minutes: 5\n    secrets: inherit'

IFS= read -r -d '' call_wf <<'EOF'
name: caller

on:
  workflow_dispatch:

jobs:
  update:
    uses: ./.github/workflows/gcp-vm-run.yml
    secrets: inherit
EOF
scan_as "secrets: inherit in the update caller" "$tsu_path" "" "$call_wf"
scan_as "secrets: inherit in another file" .github/workflows/other.yml secrets "$call_wf"
scan_as "secrets: inherit in a near-miss name" .github/workflows/x-gcp-vm-tailscale-update.yml secrets "$call_wf"
swap "another secret in the update caller" "$tsu_path" secrets "$call_wf" "secrets: inherit" 'secrets:
      X: ${{ secrets.OTHER }}'
swap "the tailnet token in the update caller" "$tsu_path" secrets "$call_wf" "secrets: inherit" 'secrets:
      X: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}'
swap "inherit with more on the line" "$tsu_path" secrets "$call_wf" "secrets: inherit" "secrets: inherit-all"

# [job-uses]
call_uses=./.github/workflows/gcp-vm-run.yml
swap "job-level uses with a comment" "$tsu_path" "" "$call_wf" "$call_uses" "$call_uses # the VM"
for v in ./.github/workflows/ci.yml "$opi_wf_path" "./$opi_wf_path" ./.github/workflows/gcp-vm-run.yaml \
	"octo/repo/.github/workflows/gcp-vm-run.yml@$sha" "$call_uses@main"; do
	swap "[job-uses] $v" "$tsu_path" job-uses "$call_wf" "$call_uses" "$v"
done

# [old-image]: the pre-join digest is banned in the joined workflow only; the others still pin it until PR B.
old=cd825a668a96$(printf 'a%.0s' {1..52})
scan_as "old digest in the joined workflow" "$opi_wf_path" old-image "${opi_wf/"$d1"/"$old"}"
scan_as "old digest elsewhere" fixture "" "${base//"$d1"/"$old"}"

# [tailnet-name]: each name in three cases, in a workflow, a script and an action file, bare and in a comment
for word in DILU_TAILNET TAILNET_BWS_ACCESS_TOKEN; do
	mixed=${word,,}
	mixed=${mixed^}
	for v in "$word" "${word,,}" "$mixed"; do
		for f in .github/workflows/other.yml scripts/gcp-vm/x.sh actions/x/action.yml; do
			for text in "x: $v" $'a\n# uses '"$v"$' here\nb'; do
				clear_state
				check_tailnet_name "$f" "$text"
				opi_expect "$v in $f" tailnet-name
				[[ "$(joined)" == *"$f"* ]] || opi_fail "[tailnet-name] must name the file $f"
			done
		done
	done
done
for f in .github/workflows/opi-health.yaml .github/workflows/x-opi-health.yml scripts/opi-health.yml scripts/opi/health.sh; do
	clear_state
	check_tailnet_name "$f" "DILU_TAILNET=1"
	opi_expect "the switch in $f" tailnet-name
done
clear_state
check_tailnet_name "$opi_wf_path" "$opi_wf"
opi_expect "the joined workflow may name the switch" ""
clear_state
check_tailnet_name scripts/x.sh $'environment: tailnet\nTAILSCALE_OAUTH_CLIENT_SECRET TAILNET_BWS DILU_TAIL_NET'
opi_expect "near-miss names" ""
clear_state
check_tailnet_name scripts/x.sh ""
opi_expect "an empty file" ""

# the walk: recursion, shown on the spec folder, which names the switch; absent roots are skipped
clear_state
walk_tailnet specs
[[ "$(joined)" == *"specs/021-opi-tailnet-test/plan.md"* ]] || opi_fail "walk_tailnet must reach nested files, got: ${msgs[*]:-nothing}"
clear_state
walk_tailnet no-such-dir scripts/ci
opi_expect "a missing root and a clean one" ""

read_exact <(printf 'a\n\n')
[[ $REPLY == $'a\n\n' ]] || opi_fail "read_exact must keep trailing newlines"
read_exact <(printf 'a')
[[ $REPLY == a ]] || opi_fail "read_exact must not add a newline"

# [golden]
golden() { # name tag workflow golden have_wf have_golden
	clear_state
	check_golden "$3" "$4" "$5" "$6"
	opi_expect "$1" "$2"
}
ref="actions/checkout@$sha # v7.0.1"
sha2=$(printf '2%.0s' {1..40})
with_ref() { REPLY=${opi_wf/"$ref"/"$1"}; }
golden "equal texts" "" "$opi_wf" "$opi_wf" 1 1
for v in "actions/checkout@$sha2 # v7.0.1" "actions/checkout@$sha # v8" "actions/checkout@$sha2 # v8.1.0"; do
	with_ref "$v"
	golden "checkout bumped to ${v##*# }" "" "$REPLY" "$opi_wf" 1 1
done
for v in "actions/checkout@v7 # v7.0.1" "actions/checkout@v7.0.1" "actions/checkout@${sha:0:39} # v7.0.1" \
	"actions/checkout@$sha" "actions/checkout@$sha # main" "actions/other@$sha # v7.0.1" "$ref extra"; do
	with_ref "$v"
	golden "checkout line: $v" golden "$REPLY" "$opi_wf" 1 1
done
golden "one byte changed elsewhere" golden "${opi_wf/timeout-minutes: 5/timeout-minutes: 6}" "$opi_wf" 1 1
golden "extra trailing newline" golden "$opi_wf"$'\n' "$opi_wf" 1 1
golden "missing trailing newline" golden "${opi_wf%$'\n'}" "$opi_wf" 1 1
golden "CRLF endings" golden "${opi_wf//$'\n'/$'\r\n'}" "$opi_wf" 1 1
two="$opi_wf      - uses: $ref"$'\n'
golden "only the first checkout may differ" golden "${two%"$ref"*}actions/checkout@$sha2 # v7.0.1"$'\n' "$two" 1 1
golden "golden file missing" golden "$opi_wf" "" 1 0
golden "golden file missing, both texts empty" golden "" "" 1 0
golden "workflow absent, golden present" "" "" "$opi_wf" 0 1
golden "workflow and golden absent" "" "" "" 0 0

# plan invariant 7: no one-byte change outside the checkout ref survives
head=${opi_wf%%"$ref"*}
for ((i = 0; i < ${#opi_wf}; i++)); do
	((i >= ${#head} && i < ${#head} + ${#ref})) && continue
	for t in "${opi_wf:0:i}${opi_wf:i+1}" "${opi_wf:0:i}~${opi_wf:i+1}"; do
		clear_state
		check_golden "$t" "$opi_wf" 1 1
		((${#msgs[@]})) || { opi_fail "[golden] missed a one-byte change at offset $i"; break 2; }
	done
done

clear_state
check_golden_files README.md README.md
opi_expect "two equal files" ""
clear_state
check_golden_files README.md CLAUDE.md
opi_expect "two different files" golden
clear_state
check_golden_files README.md no-such-file
opi_expect "workflow present, golden path absent" golden
clear_state
check_golden_files no-such-file README.md
opi_expect "workflow path absent" ""

# [golden-script]
for v in "README.md README.md:" "README.md CLAUDE.md:golden-script" "README.md no-such-file:golden-script" \
	"no-such-file README.md:"; do
	clear_state
	read -r a b <<<"${v%:*}"
	check_golden_script "$a" "$b"
	opi_expect "golden script $a against $b" "${v##*:}"
done

# [local-uses]
for v in '- uses: ./actions/x' "- uses: './actions/x'" '- "uses": "./actions/x"' "- uses: $call_uses" '- {uses: ./actions/x}' \
	$'- name: x\n        uses: ./actions/x' $'- uses:\n          ./actions/x'; do
	swap "[local-uses] $v" fixture local-uses "$base" "      - name: Tests" "      $v"$'\n'"      - name: Tests"
done

# [yaml-escape]: in a workflow and an action file
for f in .github/workflows/other.yml actions/x/action.yml; do
	for v in 'a: "DILU_TAIL\x4eET"' 'a: "\u0044"' 'a: "\U00000044"' $'a: "DILU_\\\n  TAILNET"' $'a: "x\n  # \\x44"' \
		$'run: |\n  x\nb: "\\x44"' $'  - run: |\n      x\n    name: "\\x44"'; do
		clear_state
		check_yaml_escapes "$f" "$v"
		opi_expect "$v in $f" yaml-escape
	done
	clear_state
	check_yaml_escapes "$f" $'  - run: |\n      printf "\\x44" \\\n\n        x\n  - name: y'
	opi_expect "escapes inside a block scalar in $f" yaml-escape
done
clear_state
walk_tailnet tests/fixtures/opi-escape
opi_expect "walk_tailnet reads YAML escapes" yaml-escape

# [tailnet-symlink]: a link below a root, and a root that is a link
for v in tests/fixtures/opi-symlink tests/fixtures/opi-symlink/link; do
	clear_state
	walk_tailnet "$v"
	opi_expect "symlink $v" tailnet-symlink
done

# line breaks only YAML sees, which would hide a key behind a comment
for v in $'# x\r    environment: tailnet' $'# x\xc2\x85    environment: tailnet' $'# x\xe2\x80\xa8    environment: tailnet' \
	$'# x\xe2\x80\xa9    environment: tailnet'; do
	clear_state
	check_yaml_escapes x.yml "$v"
	opi_expect "a hidden line break ${v@Q}" yaml
done
clear_state
check_yaml_escapes x.yml $'a: 1\r\nb: 2\r'
opi_expect "CRLF endings in YAML" ""

# a uses key whose value or colon the line checks cannot read
for v in $'- uses : >-\n          ./tools/x' $'- "uses": >-\n          ./tools/x' $'- \'uses\' : |-\n          ./tools/x' \
	'- uses: "actions/checkout@'"$sha"'"' "- uses: ./x@$sha"; do
	swap "[local-uses] $v" fixture local-uses "$base" "      - name: Tests" "      $v"$'\n'"      - name: Tests"
done
for v in $'  - ? uses\n    : ./actions/x' $'? a\n: b' $'  -\t?\n' $'  - {? uses\n    : ./tools/x}' \
	$'  a:\n    {? uses\n    : o/r/.github/workflows/w.yml@'"$sha}" '[a, ? b]'; do
	clear_state
	check_yaml_escapes x.yml "$v"
	opi_expect "explicit key ${v@Q}" yaml
done

# a block header faked inside a quoted scalar
fake=$'    env:\n      A: "\n   y: |\n      "\n'
swap "environment: after a fake block header" fixture tailnet-env "$base" "$env_line" "$fake    environment: tailnet"
swap "uses: after a fake block header" fixture local-uses "$base" "$env_line" "$env_line"$'\n'"$fake      - uses : ./tools/x"
clear_state
check_yaml_escapes x.yml $'env:\n  A: "\n   y: |\n      "\n    B: "DILU_TAIL\\x4eET"'
opi_expect "an escape after a fake block header" yaml-escape

# GitHub expands ${{ }} on a # line of a run: block
swap "secrets in a comment inside a run block" fixture secrets "$base" 'for t in tests/*.sh; do' \
	'# ${{ secrets.OTHER }}'$'\n''          for t in tests/*.sh; do'

swap "secrets on a # line of a quoted string" fixture secrets "$base" "$env_line" \
	"$env_line"$'\n''    env:'$'\n''      A: "x'$'\n''      # ${{ toJSON(secrets) }}'$'\n''      "'

# a # line that closes a quoted string is not a comment: the keys after the quote are read
IFS= read -r -d '' tail_wf <<'EOF'
name: x

on:
  workflow_dispatch:

jobs:
  a:
    { name: "x
      #", environment: tailnet,
      runs-on: ubuntu-24.04, steps: [ { run: env, env: { A: "y
      #", B: "${{ toJSON(secrets) }}" } } ] }
EOF
for tag in tailnet-env secrets; do
	scan_as "keys after a quote closed on a # line" fixture "$tag" "$tail_wf"
done

clear_state
check_golden_script tests/fixtures/opi-nul/script tests/fixtures/opi-nul/golden
opi_expect "a script with an appended NUL" golden-script
clear_state
check_golden_script tests/fixtures/opi-nul/golden tests/fixtures/opi-nul/golden
opi_expect "a script without NUL" ""

# dot-named files are walked
for v in .github/workflows/.x.yml scripts/.hidden; do
	clear_state
	walk_tailnet "tests/fixtures/opi-dot/${v%%/*}"
	opi_expect "a hidden file $v" tailnet-name
	[[ "$(joined)" == *"tests/fixtures/opi-dot/$v"* ]] || opi_fail "walk_tailnet must read $v"
done

# the guard must run on the real files, before the messages are printed
opi_self=$(<tests/repo.sh)
opi_real=${opi_self%%$'\n''jobs=${#dilu_digests[@]}'*}
for l in 'walk_tailnet .github scripts actions' 'check_golden_files .github/workflows/opi-health.yml tests/golden/opi-health.yml' \
	'check_golden_script scripts/opi/health.sh tests/golden/health.sh' \
	'check_golden_files .github/workflows/opi-tailscale.yml tests/golden/opi-tailscale.yml' \
	'check_golden_script scripts/opi/tailscale.sh tests/golden/tailscale.sh' \
	'check_golden_script scripts/opi/honeygain.sh tests/golden/honeygain.sh' \
	'check_golden_script scripts/opi/earn-net.sh tests/golden/earn-net.sh' \
	'check_golden_files .github/workflows/opi-honeygain.yml tests/golden/opi-honeygain.yml' \
	'check_golden_script scripts/opi/packetstream.sh tests/golden/packetstream.sh' \
	'check_golden_files .github/workflows/opi-packetstream.yml tests/golden/opi-packetstream.yml'; do
	[[ $opi_real == *$'\n'"$l"$'\n'* ]] || opi_fail "[guard] the real run is missing the line: $l"
done

# --- 022 S6: opi-tailscale.yml (AC-017, AC-023, AC-030) -------------------------------------------------------
IFS= read -r -d '' ots_wf <<EOF
name: opi-tailscale

on:
  workflow_dispatch:
    inputs:
      mode:
        description: check changes nothing, apply deploys
        type: choice
        default: check
        options:
          - check
          - apply

permissions:
  contents: read

jobs:
  opi-tailscale:
    if: github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && github.actor == github.repository_owner && github.triggering_actor == github.repository_owner
    runs-on: ubuntu-24.04
    timeout-minutes: 45
    concurrency:
      group: opi-health
      cancel-in-progress: false
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:$d1
      options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun
    steps:
      - name: Only the owner may start this, from main
        shell: bash --noprofile --norc -euo pipefail {0}
        env:
          REF: \${{ github.ref }}
          EVENT: \${{ github.event_name }}
          ACTOR: \${{ github.actor }}
          TRIGGERING: \${{ github.triggering_actor }}
          OWNER: \${{ github.repository_owner }}
        run: |
          [[ \$REF == refs/heads/main && \$EVENT == workflow_dispatch ]] || exit 1
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Deploy Tailscale to the Orange Pi
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: \${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_TAILNET: "1"
          DILU_TAILNET_PASS_KEY: "1"
          DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP? OPI_TS_ROUTES? OPI_TS_HOSTNAME? OPI_TS_TAILSCALED_EXTRA_ARGS? OPI_TS_EXIT_NODE? OPI_TS_PORT? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"
          OPI_MODE: \${{ inputs.mode }}
        run: |
          dilu-ssh < scripts/opi/tailscale.sh
      - name: End a cancelled join
        if: always()
        shell: bash --noprofile --norc {0}
        run: |
          true
EOF
scan_as "the deploy workflow" "$ots_wf_path" "" "$ots_wf"
# otsm NAME TAG OLD NEW
otsm() { swap "$1" "$ots_wf_path" "$2" "$ots_wf" "$3" "$4"; }

# the only trigger
for v in 'push:' 'schedule:' 'pull_request:' 'workflow_call:' 'repository_dispatch:' 'issue_comment:'; do
	otsm "a second trigger $v" ots-trigger "  workflow_dispatch:" "  $v"$'\n'"  workflow_dispatch:"
done
otsm "another trigger instead" ots-trigger "  workflow_dispatch:" "  push:"
otsm "a list of triggers" ots-trigger $'on:\n' $'on: [workflow_dispatch, push]\nx:\n'
otsm "another default mode" ots-trigger "default: check" "default: apply"
otsm "a free text mode" ots-trigger "type: choice" "type: string"
otsm "a third mode" ots-trigger "          - apply" $'          - apply\n          - ip'
otsm "a second input" ots-trigger "      mode:" $'      host:\n        type: string\n      mode:'

# the four-part if:
four="github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && github.actor == github.repository_owner && github.triggering_actor == github.repository_owner"
otsm "if: without the ref" ots-if "$four" "${four#*&& }"
otsm "if: without the event" ots-if "github.event_name == 'workflow_dispatch' && " ""
otsm "if: without the actor" ots-if "github.actor == github.repository_owner && " ""
otsm "if: without the triggering actor" ots-if " && github.triggering_actor == github.repository_owner" ""
otsm "if: with an or" ots-if "$four" "$four || always()"
otsm "a second if:" ots-if "    timeout-minutes: 45" $'    if: always()\n    timeout-minutes: 45'
otsm "a second job" ots-job $'jobs:\n' $'jobs:\n  other:\n    runs-on: ubuntu-24.04\n'

# the first step
for v in ref event_name actor triggering_actor repository_owner; do
	otsm "guard without github.$v" ots-guard ": \${{ github.$v }}"$'\n' ": x"$'\n'
done
otsm "guard with an if:" ots-guard "      - name: Only the owner may start this, from main" $'      - name: Only the owner may start this, from main\n        if: false'
otsm "guard that may fail" ots-guard "      - name: Only the owner may start this, from main" $'      - name: Only the owner may start this, from main\n        continue-on-error: true'
otsm "guard without a ref test" ots-guard "\$REF == refs/heads/main && " ""
otsm "guard without an event test" ots-guard " && \$EVENT == workflow_dispatch" ""
otsm "guard in the default shell" ots-guard $'        shell: bash --noprofile --norc -euo pipefail {0}\n        env:\n          REF' $'        env:\n          REF'
otsm "a step before the guard" ots-guard "    steps:" $'    steps:\n      - uses: actions/checkout@'"$sha"$' # v7.0.1\n        with:\n          persist-credentials: false'

# inputs never reach a shell as text
otsm "inputs in a run block" ots-run-expr "dilu-ssh < scripts" 'echo ${{ inputs.mode }}; dilu-ssh < scripts'
otsm "inputs in an inline run" ots-run-expr $'        run: |\n          true' '        run: echo ${{inputs.mode}}'
otsm "github.event.inputs in a run block" ots-run-expr "dilu-ssh < scripts" 'echo ${{ github.event.inputs.mode }}; dilu-ssh < scripts'

# launch: what dilu-env and the runner get
otsm "no key pass-through" ots-launch $'          DILU_TAILNET_PASS_KEY: "1"\n' ""
otsm "no tailnet join" ots-launch $'          DILU_TAILNET: "1"\n' ""
otsm "a key added to DILU_KEYS" ots-launch 'OPI_SSH_PORT?"' 'OPI_SSH_PORT? OPI_OTHER?"'
otsm "an optional key made required" ots-launch "OPI_TS_IP?" "OPI_TS_IP"
otsm "another concurrency group" ots-launch "group: opi-health" "group: opi-tailscale"
otsm "a running deploy gets cancelled" ots-launch "cancel-in-progress: false" "cancel-in-progress: true"
otsm "no tun device" ots-launch " --device=/dev/net/tun" ""
otsm "a shorter timeout" ots-launch "timeout-minutes: 45" "timeout-minutes: 5"
otsm "no dilu-env" ots-launch "dilu-env bash" "bash"
otsm "mode not from the input" ots-launch 'OPI_MODE: ${{ inputs.mode }}' 'OPI_MODE: apply'
otsm "cleanup only on success" ots-launch $'        if: always()\n' ""

# digests
for v in cd825a668a96 71ed007517a8; do
	o=$v$(printf 'a%.0s' {1..52})
	scan_as "old digest $v in the deploy workflow" "$ots_wf_path" old-image "${ots_wf/"$d1"/"$o"}"
done

# the script's name
for f in .github/workflows/other.yml "$opi_wf_path" .github/workflows/x-opi-tailscale.yml; do
	scan_as "the deploy script named in $f" "$f" ots-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/tailscale.sh; for t in tests/*.sh; do'}"
done
scan_as "the deploy script named in another job of ci.yml" "$ci_workflow" ots-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/tailscale.sh; for t in tests/*.sh; do'}"
clear_state
scan_workflow "$ci_workflow" <<<"$base"$'\n''  opi-apply:'$'\n''    runs-on: ubuntu-24.04'$'\n''    steps:'$'\n''      - run: bash -n scripts/opi/tailscale.sh'
[[ "$(joined)" != *"[ots-script]"* ]] || opi_fail "the opi-apply job may name the deploy script"
clear_state
scan_workflow fixture <<<"${base/'for t in tests/*.sh; do'/'bash scripts/gcp-vm/tailscale.sh; for t in tests/*.sh; do'}"
[[ "$(joined)" != *"[ots-script]"* ]] || opi_fail "another script of that name is not the deploy script"
# the honeygain-apply job is held to the same rules (023 S3)
hmut() { # name tag old new
	local t=${hg_job/"$3"/"$4"}
	if [[ $t == "$hg_job" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	ci_fail "$1" "$2" "${ci_base/"$hg_job"/"$t"}"
}
ci_fail "ci.yml without a honeygain-apply job" opi-job "${ci_base/"$hg_job"/}"
ci_fail "another name for the honeygain-apply job" pin "${ci_base/  honeygain-apply:/  honeygain-apply2:}"
must_fail "honeygain-apply without a container in another workflow file" pin "$no_vm$hg_job"
hmut "honeygain-apply on ubuntu-latest" opi-runner "runs-on: ubuntu-24.04" "runs-on: ubuntu-latest"
hmut "honeygain-apply with contents: write" opi-perms "contents: read" "contents: write"
hmut "honeygain-apply reads the Bitwarden token" opi-secrets "    steps:" $'    env:\n      T: ${{ secrets.BWS_ACCESS_TOKEN }}\n    steps:'
hmut "honeygain-apply with the workflow token" opi-token "    steps:" $'    env:\n      GH_TOKEN: ${{ github.token }}\n    steps:'
hmut "honeygain-apply without a timeout" opi-timeout $'    timeout-minutes: 20\n' ""
hmut "honeygain-apply with a job-level if:" opi-if "    steps:" $'    if: github.event_name == \'push\'\n    steps:'
hmut "honeygain-apply runs the other harness" opi-run "tests/integration/honeygain-apply.sh" "tests/integration/opi-apply.sh"
hmut "honeygain-apply ignores the harness result" opi-run "tests/integration/honeygain-apply.sh" "tests/integration/honeygain-apply.sh || true"
scan_as "the honeygain script named in another job of ci.yml" "$ci_workflow" ohg-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/honeygain.sh; for t in tests/*.sh; do'}"
scan_as "the honeygain script named in another workflow" .github/workflows/other.yml ohg-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/honeygain.sh; for t in tests/*.sh; do'}"
scan_as "the network script named in another job of ci.yml" "$ci_workflow" ohg-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/earn-net.sh; for t in tests/*.sh; do'}"
scan_as "the network script named in another workflow" .github/workflows/other.yml ohg-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/earn-net.sh; for t in tests/*.sh; do'}"

# the packetstream-apply job is held to the same rules (024 P4)
psjm() { # name tag old new
	local t=${ps_job/"$3"/"$4"}
	if [[ $t == "$ps_job" ]]; then
		echo "FAIL self-test: $1 mutation did not change the fixture (bad test)"
		st_fail=1
		return
	fi
	ci_fail "$1" "$2" "${ci_base/"$ps_job"/"$t"}"
}
ci_fail "ci.yml without a packetstream-apply job" opi-job "${ci_base/"$ps_job"/}"
ci_fail "another name for the packetstream-apply job" pin "${ci_base/  packetstream-apply:/  packetstream-apply2:}"
must_fail "packetstream-apply without a container in another workflow file" pin "$no_vm$ps_job"
psjm "packetstream-apply on ubuntu-latest" opi-runner "runs-on: ubuntu-24.04" "runs-on: ubuntu-latest"
psjm "packetstream-apply with contents: write" opi-perms "contents: read" "contents: write"
psjm "packetstream-apply reads the Bitwarden token" opi-secrets "    steps:" $'    env:\n      T: ${{ secrets.BWS_ACCESS_TOKEN }}\n    steps:'
psjm "packetstream-apply with the workflow token" opi-token "    steps:" $'    env:\n      GH_TOKEN: ${{ github.token }}\n    steps:'
psjm "packetstream-apply without a timeout" opi-timeout $'    timeout-minutes: 20\n' ""
psjm "packetstream-apply with a job-level if:" opi-if "    steps:" $'    if: github.event_name == \'push\'\n    steps:'
psjm "packetstream-apply runs the other harness" opi-run "tests/integration/packetstream-apply.sh" "tests/integration/honeygain-apply.sh"
psjm "packetstream-apply ignores the harness result" opi-run "tests/integration/packetstream-apply.sh" "tests/integration/packetstream-apply.sh || true"
for v in packetstream earn-net honeygain; do
	t=${ci_base/"$ps_job"/"${ps_job/"bash tests/integration"/"bash -n scripts/opi/$v.sh; sudo bash tests/integration"}"}
	ci_run "$t"
	[[ "$(joined)" != *-script\]* ]] || opi_fail "the packetstream-apply job may name scripts/opi/$v.sh: ${msgs[*]}"
done
for v in "$ci_workflow" .github/workflows/other.yml "$ohg_wf_path"; do
	scan_as "the PacketStream script named in $v" "$v" ops-script "${base/'for t in tests/*.sh; do'/'bash scripts/opi/packetstream.sh; for t in tests/*.sh; do'}"
done

# --- 023 S4: opi-honeygain.yml (AC-028, AC-029, AC-034) -------------------------------------------------------
ohg_wf=${ots_wf//opi-tailscale/opi-honeygain}
ohg_wf=${ohg_wf/'timeout-minutes: 45'/'timeout-minutes: 20'}
ohg_wf=${ohg_wf/'Deploy Tailscale to'/'Deploy Honeygain to'}
ohg_wf=${ohg_wf/'          - apply'/$'          - apply\n          - rollback'}
ohg_wf=${ohg_wf/'TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP? OPI_TS_ROUTES? OPI_TS_HOSTNAME? OPI_TS_TAILSCALED_EXTRA_ARGS? OPI_TS_EXIT_NODE? OPI_TS_PORT? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?'/'HONEYGAIN_EMAIL HONEYGAIN_PASSWORD HONEYGAIN_DEVICE? TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_HOSTNAME? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_PORT? OPI_SSH_HOST_KEY?'}
ohg_wf=${ohg_wf/'          dilu-ssh < scripts/opi/tailscale.sh'/'          api https://registry-1.docker.io/v2/sudtanj/honeygain/manifests/current
          dilu-ssh < <(printf %s "$(<scripts/opi/earn-net.sh)$(<scripts/opi/honeygain.sh)")'}
scan_as "the honeygain deploy workflow" "$ohg_wf_path" "" "$ohg_wf"
# ohgm NAME TAG OLD NEW
ohgm() { swap "honeygain: $1" "$ohg_wf_path" "$2" "$ohg_wf" "$3" "$4"; }

for v in 'push:' 'schedule:' 'pull_request:' 'workflow_call:' 'repository_dispatch:' 'issue_comment:'; do
	ohgm "a second trigger $v" ohg-trigger "  workflow_dispatch:" "  $v"$'\n'"  workflow_dispatch:"
done
ohgm "another trigger instead" ohg-trigger "  workflow_dispatch:" "  push:"
ohgm "another default mode" ohg-trigger "default: check" "default: apply"
ohgm "a free text mode" ohg-trigger "type: choice" "type: string"
ohgm "a fourth mode" ohg-trigger "          - rollback" $'          - rollback\n          - confirm'
ohgm "no rollback mode" ohg-trigger $'\n          - rollback' ""
ohgm "a second input" ohg-trigger "      mode:" $'      image:\n        type: string\n      mode:'
ohgm "if: without the ref" ohg-if "$four" "${four#*&& }"
ohgm "if: without the event" ohg-if "github.event_name == 'workflow_dispatch' && " ""
ohgm "if: without the actor" ohg-if "github.actor == github.repository_owner && " ""
ohgm "if: without the triggering actor" ohg-if " && github.triggering_actor == github.repository_owner" ""
ohgm "if: with an or" ohg-if "$four" "$four || always()"
ohgm "a second if:" ohg-if "    timeout-minutes: 20" $'    if: always()\n    timeout-minutes: 20'
ohgm "a second job" ohg-job $'jobs:\n' $'jobs:\n  other:\n    runs-on: ubuntu-24.04\n'
for v in ref event_name actor triggering_actor repository_owner; do
	ohgm "guard without github.$v" ohg-guard ": \${{ github.$v }}"$'\n' ": x"$'\n'
done
ohgm "guard with an if:" ohg-guard "      - name: Only the owner may start this, from main" $'      - name: Only the owner may start this, from main\n        if: false'
ohgm "guard that may fail" ohg-guard "      - name: Only the owner may start this, from main" $'      - name: Only the owner may start this, from main\n        continue-on-error: true'
ohgm "guard without a ref test" ohg-guard "\$REF == refs/heads/main && " ""
ohgm "a step before the guard" ohg-guard "    steps:" $'    steps:\n      - uses: actions/checkout@'"$sha"$' # v7.0.1\n        with:\n          persist-credentials: false'
ohgm "inputs in a run block" ohg-run-expr "api https" 'echo ${{ inputs.mode }}; api https'
ohgm "inputs in an inline run" ohg-run-expr $'        run: |\n          true' '        run: echo ${{inputs.mode}}'
ohgm "no key pass-through" ohg-launch $'          DILU_TAILNET_PASS_KEY: "1"\n' ""
ohgm "no tailnet join" ohg-launch $'          DILU_TAILNET: "1"\n' ""
ohgm "a key added to DILU_KEYS" ohg-launch 'OPI_SSH_HOST_KEY?"' 'OPI_SSH_HOST_KEY? HONEYGAIN_TOKEN?"'
ohgm "another secret name" ohg-launch "HONEYGAIN_EMAIL " "HONEYGAIN_USER "
ohgm "the email made optional" ohg-launch "HONEYGAIN_EMAIL " "HONEYGAIN_EMAIL? "
ohgm "the device name made required" ohg-launch "HONEYGAIN_DEVICE?" "HONEYGAIN_DEVICE"
ohgm "another concurrency group" ohg-launch "group: opi-health" "group: opi-honeygain"
ohgm "a running deploy gets cancelled" ohg-launch "cancel-in-progress: false" "cancel-in-progress: true"
ohgm "no tun device" ohg-launch " --device=/dev/net/tun" ""
ohgm "the tailscale time limit" ohg-launch "timeout-minutes: 20" "timeout-minutes: 45"
ohgm "no dilu-env" ohg-launch "dilu-env bash" "bash"
ohgm "mode not from the input" ohg-launch 'OPI_MODE: ${{ inputs.mode }}' 'OPI_MODE: apply'
ohgm "cleanup only on success" ohg-launch $'        if: always()\n' ""
ohgm "another image" ohg-resolve "v2/sudtanj/honeygain/" "v2/sudtanj/tailscale/"
ohgm "a tag other than current" ohg-resolve "/manifests/current" "/manifests/latest"
ohgm "a pinned digest" ohg-resolve "api https" "x=sudtanj/honeygain@sha256:$d1; api https"
ohgm "a pinned version" ohg-resolve "api https" "x=sudtanj/honeygain:0.9.0; api https"
ohgm "a pin file" ohg-resolve "api https" "x=\$(<scripts/opi/honeygain.image); api https"
for v in cd825a668a96 71ed007517a8; do
	o=$v$(printf 'a%.0s' {1..52})
	scan_as "old digest $v in the honeygain deploy workflow" "$ohg_wf_path" old-image "${ohg_wf/"$d1"/"$o"}"
done
clear_state
check_tailnet_name "$ohg_wf_path" "$ohg_wf"
opi_expect "the honeygain deploy workflow may name the switch" ""
for f in .github/workflows/opi-honeygain.yaml .github/workflows/x-opi-honeygain.yml scripts/opi/honeygain.sh; do
	clear_state
	check_tailnet_name "$f" "DILU_TAILNET_PASS_KEY=1"
	opi_expect "the switch in $f" tailnet-name
done

# --- 024 P5: opi-packetstream.yml (AC-036, AC-037, AC-039) ----------------------------------------------------
ops_wf=${ots_wf//opi-tailscale/opi-packetstream}
ops_wf=${ops_wf/'timeout-minutes: 45'/'timeout-minutes: 20'}
ops_wf=${ops_wf/'          - apply'/$'          - apply\n      digest:\n        description: an earlier image\n        type: string'}
ops_wf=${ops_wf/'TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP? OPI_TS_ROUTES? OPI_TS_HOSTNAME? OPI_TS_TAILSCALED_EXTRA_ARGS? OPI_TS_EXIT_NODE? OPI_TS_PORT? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?'/'PACKETSTREAM_CID PACKETSTREAM_DEVICE? TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_HOSTNAME? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_PORT? OPI_SSH_HOST_KEY?'}
ops_wf=${ops_wf/'          OPI_MODE: ${{ inputs.mode }}'/$'          OPI_MODE: ${{ inputs.mode }}\n          OPI_DIGEST: ${{ inputs.digest }}'}
ops_wf=${ops_wf/'          dilu-ssh < scripts/opi/tailscale.sh'/'          api "https://registry-1.docker.io/v2/sudtanj/packetstream/manifests/${OPI_DIGEST:-current}"
          dilu-ssh < <(printf %s "$(<scripts/opi/earn-net.sh)$(<scripts/opi/honeygain.sh)$(<scripts/opi/packetstream.sh)")'}
scan_as "the packetstream deploy workflow" "$ops_wf_path" "" "$ops_wf"
opsm() { swap "packetstream: $1" "$ops_wf_path" "$2" "$ops_wf" "$3" "$4"; }
for v in 'push:' 'schedule:' 'pull_request:' 'workflow_call:'; do
	opsm "a second trigger $v" ops-trigger "  workflow_dispatch:" "  $v"$'\n'"  workflow_dispatch:"
done
opsm "another default mode" ops-trigger "default: check" "default: apply"
opsm "no digest input" ops-trigger $'      digest:\n        description: an earlier image\n        type: string\n' ""
opsm "a default digest" ops-trigger "        type: string" $'        type: string\n        default: current'
opsm "a third input" ops-trigger "      digest:" $'      image:\n        type: string\n      digest:'
opsm "digest not through env:" ops-launch $'          OPI_DIGEST: ${{ inputs.digest }}\n' ""
opsm "inputs in a run block" ops-run-expr "api \"https" 'echo ${{ inputs.digest }}; api "https'
opsm "if: without the actor" ops-if "github.actor == github.repository_owner && " ""
opsm "if: without the triggering actor" ops-if " && github.triggering_actor == github.repository_owner" ""
opsm "if: with an or" ops-if "github.ref == 'refs/heads/main'" "always() || github.ref == 'refs/heads/main'"
opsm "a second job" ops-job $'jobs:\n' $'jobs:\n  other:\n    runs-on: ubuntu-24.04\n'
opsm "guard without github.actor" ops-guard ': ${{ github.actor }}'$'\n' ": x"$'\n'
opsm "no key pass-through" ops-launch $'          DILU_TAILNET_PASS_KEY: "1"\n' ""
opsm "a key added to DILU_KEYS" ops-launch 'OPI_SSH_HOST_KEY?"' 'OPI_SSH_HOST_KEY? PACKETSTREAM_TOKEN?"'
opsm "the CID made optional" ops-launch "PACKETSTREAM_CID " "PACKETSTREAM_CID? "
opsm "another concurrency group" ops-launch "group: opi-health" "group: opi-packetstream"
opsm "a running deploy gets cancelled" ops-launch "cancel-in-progress: false" "cancel-in-progress: true"
opsm "no tun device" ops-launch " --device=/dev/net/tun" ""
opsm "a longer timeout" ops-launch "timeout-minutes: 20" "timeout-minutes: 45"
opsm "cleanup only on success" ops-launch $'        if: always()\n' ""
opsm "another image" ops-resolve "v2/sudtanj/packetstream/" "v2/sudtanj/honeygain/"
opsm "a pinned digest" ops-resolve 'api "https' "x=sudtanj/packetstream@sha256:$d1; api \"https"
opsm "a pinned version" ops-resolve 'api "https' 'x=sudtanj/packetstream:2.5.2; api "https'
for v in cd825a668a96 71ed007517a8; do
	o=$v$(printf 'a%.0s' {1..52})
	scan_as "old digest $v in the packetstream deploy workflow" "$ops_wf_path" old-image "${ops_wf/"$d1"/"$o"}"
done
clear_state
check_tailnet_name "$ops_wf_path" "$ops_wf"
opi_expect "the packetstream deploy workflow may name the switch" ""
for f in .github/workflows/opi-packetstream.yaml .github/workflows/x-opi-packetstream.yml scripts/opi/packetstream.sh; do
	clear_state
	check_tailnet_name "$f" "DILU_TAILNET_PASS_KEY=1"
	opi_expect "the switch in $f" tailnet-name
done

# only the four reviewed workflows may name the tailnet switch
clear_state
check_tailnet_name "$ots_wf_path" "$ots_wf"
opi_expect "the deploy workflow may name the switch" ""
for f in .github/workflows/opi-tailscale.yaml .github/workflows/x-opi-tailscale.yml .github/workflows/third.yml scripts/opi/tailscale.sh; do
	clear_state
	check_tailnet_name "$f" "DILU_TAILNET_PASS_KEY=1"
	opi_expect "the switch in $f" tailnet-name
done

golden "another golden pair differs" golden "a" "b" 1 1
clear_state
check_golden_files README.md CLAUDE.md
[[ "$(joined)" == *README.md*CLAUDE.md* ]] || opi_fail "[golden] must name the two files compared"


# opi END

((st_fail)) && fail=1
if ((!fail)); then
	echo "ok repo: $jobs jobs pinned to dilu-runner, only BWS_ACCESS_TOKEN allowed, fixtures passed"
fi
exit "$fail"
