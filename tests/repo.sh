#!/usr/bin/bash
# Enforces constitution Principles I and II on .github/workflows, plus the rules the vm-setup job
# lives under (specs/001-ci-vm-iap): every job runs in one pinned dilu-runner digest; the only CI
# secret a workflow reads is BWS_ACCESS_TOKEN; no id-token, no vars., no weakened host key checking.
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
re_secret='secrets\.([A-Za-z0-9_]+)'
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
want_publish_if="!cancelled() && github.ref == 'refs/heads/main' && needs.build.outputs.passed != '' && needs.build.outputs.passed != '0'"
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

# image_publish_rules NAME ENVIRONMENT NEEDS IF DILU_RUNNER_COUNT TOKEN_COUNT; the steps are in PUB_STEPS.
# Publish runs from main only, holds the token in one step, and runs no repository code but the login script
# (AC-003, 006, 007, 009, 011, 027, 028; FR-009 to FR-012).
image_publish_rules() {
	local name=$1 text="" s l needle rest ind env_ind in_env n_tok=0 login_ok=0 lo=-1 lg
	for s in "${PUB_STEPS[@]}"; do text+=$s; done
	[[ $2 == docker-hub ]] || add "$name" image-publish-env "publish needs environment: docker-hub"
	[[ $3 == build || $3 == "[build]" ]] || add "$name" image-publish-needs "publish needs: build"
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
	for needle in 'smoke.sh' ':latest'; do
		[[ $text == *"$needle"* ]] && add "$name" image-publish-code "publish must not contain: $needle"
	done
	any_line '(^|[^A-Za-z0-9_-])docker[[:space:]]+build([[:space:]]|$)' "$text" && add "$name" image-publish-code "publish must not run docker build"
	any_line '(^|[^A-Za-z0-9_-])buildx[[:space:]]+build([[:space:]]|$)' "$text" && add "$name" image-publish-code "publish must not run buildx build"
	rest=$text
	while [[ $rest =~ scripts/[A-Za-z0-9_./-]+ ]]; do
		[[ ${BASH_REMATCH[0]} == "$login_script" ]] || add "$name" image-publish-code "publish may run no repository script but $login_script, found ${BASH_REMATCH[0]}"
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
		'DOCKERHUB_TOKEN' 'DOCKER_CONFIG' 'GITHUB_ENV' 'BWS_ACCESS_TOKEN' 'docker login docker.io -u sudtanj'; do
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
	local step_uses="" cron
	[[ $name == "$image_workflow" ]] && is_img=1
	# ck_flush: closes the checkout step being read; one without persist-credentials: false is bad.
	ck_flush() {
		((in_ck && !ck_ok)) && f_ckbad[$job]=1
		in_ck=0
	}

	while IFS= read -r line || [[ -n $line ]]; do
		((n++))
		line=${line%$'\r'}
		[[ $line =~ ^[[:space:]]*$ ]] && continue
		lead=${line%%[! ]*}
		indent=${#lead}
		in_blk=0
		if ((blk >= 0)); then
			if ((indent > blk)); then in_blk=1; else blk=-1; blk_run=0; fi
		fi
		[[ $line =~ ^[[:space:]]*# ]] && continue

		# text rules, inside block scalars too
		[[ $line == *id-token* ]] && add "$name:$n" id-token "no id-token permission is allowed"
		[[ $line =~ (^|[^A-Za-z0-9_.])vars\. ]] && add "$name:$n" vars "vars. is not allowed; settings live in Bitwarden"
		[[ $line == *pull_request_target* ]] && add "$name:$n" pull-request-target "pull_request_target is not allowed"
		shopt -s nocasematch
		if [[ $line =~ $re_strict ]]; then add "$name:$n" host-key "host key checking must stay on"; fi
		shopt -u nocasematch
		rest=$line
		while [[ $rest =~ $re_secret ]]; do
			if [[ ${BASH_REMATCH[1]} != BWS_ACCESS_TOKEN ]]; then
				add "$name:$n" secrets "reads secrets.${BASH_REMATCH[1]}; only BWS_ACCESS_TOKEN may live on CI"
			fi
			rest=${rest#*"${BASH_REMATCH[0]}"}
		done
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
		if ((in_blk)); then
			[[ -n $job ]] && f_stext[$job:$steps_n]+=$line$'\n'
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
		if ((indent == jkey)); then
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
		if [[ $line =~ ^[[:space:]]*image:[[:space:]]+(.*)$ ]]; then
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
			if ((is_img)) && [[ $j == build || $j == publish ]]; then
				img_job=1
			elif ((is_img)); then
				add "$name" image-job-name "job $j has no container; only build and publish may lack one"
			elif [[ $j == build || $j == publish ]]; then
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
		((wf_dispatch)) && add "$name" dispatch "a workflow holding vm-setup must not have workflow_dispatch"
		v=${f_env[$j]:-}
		[[ $v == vm ]] || add "$name" vm-env "vm-setup needs environment: vm"
		v=${f_if[$j]:-}
		v=${v//\"/\'}
		v=${v%%[[:space:]]#*}
		v=${v%"${v##*[![:space:]]}"}
		if [[ $v != "$want_vm_if" ]]; then
			add "$name" vm-if "vm-setup needs exactly: if: $want_vm_if"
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
for f in .github/workflows/*.yml .github/workflows/*.yaml; do
	scan_workflow "$f" <"$f"
done
cross_check
[[ -f $image_workflow ]] || msgs+=("FAIL $image_workflow: [image-workflow] the image workflow does not exist yet (spec 006 T008)")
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
# A workflow that runs a repo script by path (not via bash or <) needs its exec bit, or the step exits 126.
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
          DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO"
        run: dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "\$(cat)"' < scripts/vm/setup.sh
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
mutate "strict host key no" host-key "< scripts/vm/setup.sh" "-o StrictHostKeyChecking=no < scripts/vm/setup.sh"
mutate "strict host key no (spaced)" host-key "< scripts/vm/setup.sh" "-o 'StrictHostKeyChecking no' < scripts/vm/setup.sh"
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
mutate "workflow_dispatch next to vm-setup" dispatch "  schedule:" "  workflow_dispatch:
  schedule:"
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
mutate "vm-setup writes GITHUB_PATH in the run line" vm-github-file "< scripts/vm/setup.sh" "< scripts/vm/setup.sh >> \$GITHUB_PATH"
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
mutate "unquoted Bitwarden value" vm-quote "< scripts/vm/setup.sh" '--zone=$GCP_ZONE < scripts/vm/setup.sh'
mutate "unquoted runner repository value" vm-quote "< scripts/vm/setup.sh" '--repo=$GH_RUNNER_REPO < scripts/vm/setup.sh'
mutate "unquoted braced runner repository value" vm-quote "< scripts/vm/setup.sh" '${GH_RUNNER_REPO} < scripts/vm/setup.sh'
must_pass "quoted runner repository value" "${base/'< scripts/vm/setup.sh'/'--repo="$GH_RUNNER_REPO" < scripts/vm/setup.sh'}"
mutate "unquoted braced Bitwarden value" vm-quote "< scripts/vm/setup.sh" '${GCP_VM_NAME} < scripts/vm/setup.sh'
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
    paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh', 'scripts/ci/dockerhub-login.sh']
  pull_request:
    paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh', 'scripts/ci/dockerhub-login.sh']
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
            if ! docker buildx build --load --provenance=false --build-arg "GIT_REVISION=$GITHUB_SHA" -t "$name:smoke" "docker-images/$name" </dev/null; then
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

  publish:
    needs: build
    if: ${{ !cancelled() && github.ref == 'refs/heads/main' && needs.build.outputs.passed != '' && needs.build.outputs.passed != '0' }}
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
        with:
          name: images
          path: ${{ runner.temp }}/images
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
      - name: Log out and inspect anonymously
        if: always()
        run: |
          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG
          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"
          echo done >>"$GITHUB_STEP_SUMMARY"
EOF
img_base=${img_base//@SHA@/$sha}
img_base=${img_base//@D1@/$d1}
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
img_pass "publish if guard without the expression wrapper, in double quotes, with a comment" "${img_base/'if: ${{ !cancelled() && github.ref == '"'refs/heads/main'"' && needs.build.outputs.passed != '"''"' && needs.build.outputs.passed != '"'0'"' }}'/'if: !cancelled() && github.ref == "refs/heads/main" && needs.build.outputs.passed != "" && needs.build.outputs.passed != "0" # main only'}"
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
imutate "publish without needs" image-publish-needs "    needs: build
" ""
imutate "publish needs another job" image-publish-needs "needs: build" "needs: lint"
idrop "publish without environment" image-publish-env "    environment: docker-hub"
imutate "publish in the vm environment" image-publish-env "environment: docker-hub" "environment: vm"
idrop "publish without the if guard" publish-guard "    if: \${{ !cancelled() && github.ref == 'refs/heads/main' && needs.build.outputs.passed != '' && needs.build.outputs.passed != '0' }}"
imutate "publish guard on another branch" publish-guard "github.ref == 'refs/heads/main' && needs" "github.ref == 'refs/heads/dev' && needs"
imutate "publish guard without the ref test" publish-guard " && github.ref == 'refs/heads/main'" ""
imutate "publish guard weakened with || true" publish-guard "needs.build.outputs.passed != '0' }}" "needs.build.outputs.passed != '0' || true }}"
imutate "publish guard without the passed test" publish-guard " && needs.build.outputs.passed != '' && needs.build.outputs.passed != '0'" ""
imutate "publish guard without !cancelled()" publish-guard "!cancelled() && " ""
imutate "publish runs smoke.sh" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: bash docker-images/x/smoke.sh x'
imutate "publish runs docker build" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: docker build -t x .'
imutate "publish runs buildx build" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: docker buildx build -t x .'
imutate "publish runs another repository script" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: bash scripts/ci/detect-images.sh'
imutate "publish runs a script from scripts/vm" image-publish-code "      - name: Log in to Docker Hub" '      - name: Log in to Docker Hub
        run: bash scripts/vm/runner.sh'
imutate "publish pushes latest" image-publish-code "            docker push \"\$ref\"" "            docker push \"\$ref\"
            docker push docker.io/sudtanj/\$name:latest"
imutate "push trigger without branches" publish-push "    branches: [main]
" ""
imutate "push trigger on two branches" publish-push "branches: [main]" "branches: [main, dev]"
imutate "push trigger on every branch" publish-push "branches: [main]" "branches: ['**']"
imutate "push trigger with branches-ignore" publish-push "    branches: [main]" "    branches-ignore: [dev]"
imutate "push trigger as a block list with another branch" publish-push "    branches: [main]" $'    branches:\n      - main\n      - dev'
imutate "no pull_request trigger" image-trigger "  pull_request:
    paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh', 'scripts/ci/dockerhub-login.sh']
" ""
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
            if ! docker buildx build" "          if true; then
            if ! docker buildx build"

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
imutate "publish does not re-validate names" image-publish-text '[[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || continue' 'true'
imutate "publish pushes with a wrong tag" image-publish-text 'sha-${GITHUB_SHA::12}' 'sha-${GITHUB_SHA}'
imutate "publish does not read the digest back" image-publish-text "Manifest.Digest" "Manifest.Size"
imutate "publish writes no summary" image-publish-text 'echo done >>"$GITHUB_STEP_SUMMARY"' "echo done"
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
imutate "no anonymous inspect after logout" image-order '          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"
' ""
imutate "anonymous inspect before logout" image-order '          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG
          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"' '          docker buildx imagetools inspect "docker.io/sudtanj/gh-runner@sha256:0"
          docker logout docker.io
          rm -rf "$DOCKER_CONFIG"
          unset DOCKER_CONFIG'
imutate "digest check before the push" image-order '            docker push "$ref"
            docker buildx imagetools inspect "$ref" --format '"'{{.Manifest.Digest}}'" '            docker buildx imagetools inspect "$ref" --format '"'{{.Manifest.Digest}}'"'
            docker push "$ref"'

# the login script's text (AC-003, 006, 007, 027, 028)
read -r -d '' login_base <<'EOF'
#!/usr/bin/bash
set -euo pipefail
umask 077
out=$(docker run --rm --cap-drop ALL --security-opt no-new-privileges -e BWS_ACCESS_TOKEN --entrypoint /usr/local/bin/bws "$1" secret list -o json)
token=$(printf '%s' "$out" | jq -r '.[0].value')
echo "::add-mask::$token"
[[ $(printf '%s' "$out" | jq -r '.[0].key') == DOCKERHUB_TOKEN ]] || exit 1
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

must_fail "checkout without persist-credentials in ci.yml-style job" persist-credentials "${base/$'        with:\n          persist-credentials: false\n      - name: Tests'/$'      - name: Tests'}"
# --- spec 008: rules for .github/workflows/vm-run.yml (self-contained; marker lines are used by the quick harness) ---
# vm-run BEGIN
# These are text checks on one frozen workflow shape (specs/008-vm-run/plan.md "Interfaces"): fixed
# indents 2/4/6/8, no flow maps, no anchors. They fail closed on anything they cannot read.
vr_file=.github/workflows/vm-run.yml
re_vr_script='scripts/vm/([A-Za-z0-9_-]+)\.sh(.*)'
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
				[[ $t == *scripts/vm/setup.sh* ]] || CI_RUN+=("$t")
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
	VR_FIND=() VR_ON=() VR_INPUTS=() VR_JOBS=() VR_ENVS=() VR_STT=() VR_STR=() VR_STSH=() VR_STNAME=()
	VR_IFS=() VR_TERMS=() VR_RUNLINES=()
	unset VR_TYPE VR_DEF VR_DESC VR_BLKNAMED
	declare -gA VR_TYPE=() VR_DEF=() VR_DESC=() VR_BLKNAMED=()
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
		if [[ $l == *'inputs.'* ]] && ! [[ $top == jobs && $jobk == env && $ind == 6 ]]; then
			vr_note vmrun-expr "$n" 'inputs. may only appear on a job-level RUN_ line'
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
			case $f in setup | boot) vr_note vmrun-script "$n" "names scripts/vm/$f.sh, which is never allowed" ;; esac
			[[ -f scripts/vm/$f.sh ]] || vr_note vmrun-script "$n" "scripts/vm/$f.sh is not a regular file"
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

# check_vm_drift NAME CI_TEXT VR_TEXT: the vm-setup run lines (trimmed, without the setup.sh line) must
# appear in order and contiguously in the run step of vm-run.yml; so must DILU_KEYS and the dilu-env shell
# line. This catches accidental drift only (someone fixes vm-setup and forgets the copy). It does not stop
# a person who edits the copy and this test together: review and the main ruleset are the real control.
check_vm_drift() {
	local name=$1 i j=-1 s act step3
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
	step3=${VR_STT[3]:-}
	s=""
	while IFS= read -r act; do
		vr_trim "$act"
		[[ $REPLY == 'DILU_KEYS: '* ]] && s=$REPLY
	done <<<"$step3"
	[[ $s == "$CI_KEYS" ]] || add "$name" vmrun-drift "DILU_KEYS differs from vm-setup: want '$CI_KEYS' got '$s'"
	[[ "shell: ${VR_STSH[3]:-}" == "$CI_SHELL" ]] || add "$name" vmrun-drift "dilu-env shell line differs from vm-setup: want '$CI_SHELL' got 'shell: ${VR_STSH[3]:-}'"
}

# check_vm_run NAME TEXT CI_TEXT: the structural rules for vm-run.yml (tags vmrun-*). CI_TEXT is ci.yml.
check_vm_run() {
	local name=$1 text=$2 cit=$3 f rest ln x e v i s unq
	local ins="" envl="" terms="" ifs="" want_check sep
	local -a want=()
	vr_parse "$text"
	for f in "${VR_FIND[@]}"; do
		rest=${f#*|}
		add "$name:${rest%%|*}" "${f%%|*}" "${rest#*|}"
	done
	vr_ci_read "$cit"

	# vmrun-trigger (AC-001)
	if ((${#VR_ON[@]} != 1)) || [[ ${VR_ON[0]:-} != workflow_dispatch ]]; then
		add "$name" vmrun-trigger "the only trigger must be workflow_dispatch, found: ${VR_ON[*]:-none}"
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

	# vmrun-block (AC-004, AC-009): input, RUN_ env line, step-2 term and step-3 if line agree, in order
	for e in "${VR_ENVS[@]}"; do
		if [[ $e =~ ^RUN_([A-Z]+):[[:space:]]*(.*)$ ]]; then
			x=${BASH_REMATCH[1],,}
			unwrap_expr "${BASH_REMATCH[2]}"
			[[ $REPLY == "inputs.$x" ]] || add "$name" vmrun-block "env line RUN_${x^^} must be \${{ inputs.$x }}"
			envl+="${envl:+ }$x"
		else
			add "$name" vmrun-block "job env may hold only RUN_<INPUT> lines, found: $e"
		fi
	done
	for x in "${VR_TERMS[@]}"; do terms+="${terms:+ }$x"; done
	for x in "${VR_IFS[@]}"; do ifs+="${ifs:+ }$x"; done
	vr_lists "$name" "env line" "$ins" "$envl"
	vr_lists "$name" "step-2 term" "$ins" "$terms"
	vr_lists "$name" "if block" "$ins" "$ifs"

	# vmrun-script (AC-009): the block for input X names scripts/vm/X.sh (other scripts are checked per line)
	for x in "${VR_INPUTS[@]}"; do
		[[ -n ${VR_BLKNAMED[$x/$x]:-} ]] || add "$name" vmrun-script "the block for input $x does not name scripts/vm/$x.sh"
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
	[[ ${VR_JOBS[*]:-} == vm-run ]] || add "$name" vmrun-steps "the only job must be vm-run, found: ${VR_JOBS[*]:-none}"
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
	want_check+=' ]] || { echo "vm-run: tick at least one script"; exit 1; }'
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

	# vmrun-runblock (AC-007, AC-012): the run step holds only the if line, the shared lines and fi
	want=()
	for x in "${VR_INPUTS[@]}"; do
		want+=("if [[ \$RUN_${x^^} == true ]]; then")
		for e in "${CI_RUN[@]}"; do want+=("${e//scripts\/vm\/runner.sh/scripts/vm/$x.sh}"); done
		want+=(fi)
	done
	for ((i = 0; i < ${#want[@]} || i < ${#VR_RUNLINES[@]}; i++)); do
		if [[ ${want[i]:-<end of block>} != "${VR_RUNLINES[i]:-<end of block>}" ]]; then
			add "$name" vmrun-runblock "run line $((i + 1)) differs: want '${want[i]:-<end of block>}' got '${VR_RUNLINES[i]:-<end of block>}'"
			break
		fi
	done

	check_vm_drift "$name" "$cit" "$text"
}

vr_ci_file=.github/workflows/ci.yml
ci_text=$(<"$vr_ci_file")
if [[ -f $vr_file ]]; then
	vr=$(<"$vr_file")
	clear_state
	check_vm_run "$vr_file" "$vr" "$ci_text"
else
	vr=""
	msgs=("FAIL $vr_file: [vm-run-workflow] the workflow does not exist yet (spec 008 T003)")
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

# The fixtures need the real file; until T003 lands the real-file rule above is the failing one.
if [[ -n $vr ]]; then
	vr_pass "vm-run.yml, the real file" "$vr"
	vr_pass "vm-run.yml, CRLF line endings" "${vr//$'\n'/$'\r\n'}"
	vr_pass "vm-run.yml, blank lines in the run step are ignored (spec 008 T002)" "${vr/"unset GH_RUNNER_PAT"/"unset GH_RUNNER_PAT"$'\n\n          \n'}"

	# 1. trigger (AC-001)
	for vr_k in push pull_request schedule workflow_call; do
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
	vr_mut "scripts/ path in the input description" vmrun-input "description: runner.sh (" "description: scripts/vm/runner.sh ("
	# 3. input without env line or if block
	vr_foo=$'\n      foo:\n        description: foo.sh (an extra script)\n        type: boolean\n        default: false'
	vr_mut "input with no env line, term or if block" vmrun-block "        default: false" "        default: false$vr_foo"
	vr_mut "env line without an input" vmrun-block "      RUN_RUNNER: \${{ inputs.runner }}" $'      RUN_RUNNER: ${{ inputs.runner }}\n      RUN_FOO: ${{ inputs.runner }}'
	vr_mut "env line for another input" vmrun-block 'RUN_RUNNER: ${{ inputs.runner }}' 'RUN_RUNNER: ${{ inputs.other }}'
	vr_mut "if block without a step-2 term" vmrun-block '[[ $RUN_RUNNER == true ]] || {' '[[ $RUN_OTHER == true ]] || {'
	vr_mut "if block for the wrong input" vmrun-block 'if [[ $RUN_RUNNER == true ]]; then' 'if [[ $RUN_OTHER == true ]]; then'
	# 4. job guard (AC-003)
	vr_mut "job if weakened with || true" vmrun-if "if: github.ref == 'refs/heads/main'" "if: github.ref == 'refs/heads/main' || true"
	vr_mut "job if on another branch" vmrun-if "refs/heads/main'" "refs/heads/dev'"
	vr_mut "job if removed" vmrun-if $'    if: github.ref == \'refs/heads/main\'\n' ""
	# 5, perms, timeout, checkout, concurrency (AC-008, AC-014)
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
	# steps (AC-002, AC-007)
	vr_mut "step 2 calls dilu-gcp-ssh" vmrun-steps 'exit 1; }' $'exit 1; }\n          dilu-gcp-ssh --help'
	vr_mut "step 2 check no longer exits" vmrun-steps "== true ]] || {" "== true ]] && {"
	vr_mut "step 2 shell loses -euo pipefail" vmrun-steps "shell: bash --noprofile --norc -euo pipefail {0}" "shell: bash --noprofile --norc {0}"
	vr_mut "step 3 shell loses -euo pipefail" vmrun-steps "shell: dilu-env bash --noprofile --norc -euo pipefail {0}" "shell: dilu-env bash --noprofile --norc {0}"
	vr_mut "extra job" vmrun-steps $'\n    steps:\n' $'\n  other:\n    runs-on: ubuntu-24.04\n    steps: []\n\n  vm-run2:\n    steps:\n'
	vr_mut "step 2 continue-on-error" vmrun-steps $'      - name: Select scripts\n' $'      - name: Select scripts\n        continue-on-error: true\n'
	vr_mut "step 3 continue-on-error" vmrun-steps $'      - name: Run the VM scripts\n' $'      - name: Run the VM scripts\n        continue-on-error: true\n'
	vr_mut "step 3 if: false" vmrun-steps $'      - name: Run the VM scripts\n' $'      - name: Run the VM scripts\n        if: false\n'
	vr_mut "job continue-on-error" vmrun-steps $'    timeout-minutes: 20\n' $'    timeout-minutes: 20\n    continue-on-error: true\n'
	vr_mut "step 2 check ORed with true" vmrun-steps '[[ $RUN_RUNNER == true ]] || {' '[[ $RUN_RUNNER == true || true == true ]] || {'
	vr_mut "step 2 check led by true" vmrun-steps '[[ $RUN_RUNNER == true ]] || {' 'true || [[ $RUN_RUNNER == true ]] || {'
	vr_mut "container runs as another user" vmrun-container "options: --user 1001" "options: --user 0"
	# token, expr, github files (AC-010)
	vr_mut "second BWS_ACCESS_TOKEN use" vmrun-token $'    env:\n      RUN_RUNNER' $'    env:\n      BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}\n      RUN_RUNNER'
	# 7. input expression inside a run block
	vr_mut "inputs expression inside a run block" vmrun-expr 'exit 1; }' $'exit 1; }\n          echo "${{ inputs.runner }}"'
	vr_mut "inputs expression on a step env line" vmrun-expr 'BWS_ACCESS_TOKEN: ${{' 'RUN_X: ${{ inputs.runner }}'$'\n          BWS_ACCESS_TOKEN: ${{'
	vr_mut "GITHUB_ENV write" vmrun-github-file 'exit 1; }' $'exit 1; }\n          echo x >>"$GITHUB_ENV"'
	vr_mut "set -x" vmrun-github-file 'exit 1; }' $'exit 1; }\n          set -x'
	vr_mut "artifact upload" vmrun-github-file "      - name: Select scripts" $'      - uses: actions/upload-artifact@v4\n      - name: Select scripts'
	# 6. scripts (AC-009)
	vr_mut "setup.sh named in the run step" vmrun-script '$(<scripts/vm/runner.sh)' '$(<scripts/vm/setup.sh)'
	vr_mut "boot.sh named in the run step" vmrun-script '$(<scripts/vm/runner.sh)' '$(<scripts/vm/boot.sh)'
	vr_mut "a script that is not a file" vmrun-script '$(<scripts/vm/runner.sh)' '$(<scripts/vm/nothere.sh)'
	# 10. extra lines in the run block (AC-007, AC-012)
	vr_mut "extra echo of a secret inside the if block" vmrun-runblock "unset GH_RUNNER_PAT" $'unset GH_RUNNER_PAT\n            echo "$GCP_SA_KEY"'
	vr_mut "comment line inside the if block" vmrun-runblock "unset GH_RUNNER_PAT" $'unset GH_RUNNER_PAT\n            # harmless'
	vr_mut "set +e inside the if block" vmrun-runblock "unset GH_RUNNER_PAT" $'unset GH_RUNNER_PAT\n            set +e'
	vr_mut "|| true on the online line" vmrun-runblock "gh-runner-api.sh online" "gh-runner-api.sh online || true"
	vr_mut "line after the if block" vmrun-runblock "          fi" $'          fi\n          echo done'

	# vmrun-drift (AC-012, AC-013, AC-015): fixture 9 and the keys, shell and ci.yml-side cases
	vr_mut "drift: one word changed in a shared line" vmrun-drift "gh-runner-api.sh online" "gh-runner-api.sh offline"
	vr_mut "drift: mask line changed" vmrun-drift 'echo "::add-mask::$tok"' 'echo "::mask::$tok"'
	vr_mut "drift: one shared line removed" vmrun-drift 'exit "$vrc"' ""
	vr_mut "drift: DILU_KEYS differs" vmrun-drift 'GH_RUNNER_REPO"' 'GH_RUNNER_REPO EXTRA_KEY"'
	vr_fail "drift: ci.yml copy changed, vm-run.yml not" vmrun-drift "$vr" "${ci_text/"gh-runner-api.sh online"/"gh-runner-api.sh status"}"
	vr_fail "drift: ci.yml holds no vm-setup" vmrun-drift "$vr" "name: ci"
	vr_fail "concurrency: ci.yml group changed" vmrun-concurrency "$vr" "${ci_text/"group: vm-setup"/"group: vm-moved"}"
	# the mask must precede the printf that sends the value over SSH (AC-013)
	vr_mask='[[ -z $tok ]] || echo "::add-mask::$tok"'
	vr_on='GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online'
	vr_swap=${vr/"$vr_mask"/}
	vr_swap=${vr_swap/"$vr_on"/"$vr_mask"$'\n            '"$vr_on"}
	vr_fail "drift: mask moved after the printf line" vmrun-drift "$vr_swap"
	[[ $vr_swap != "$vr" ]] || { echo "FAIL self-test: mask fixture did not change the file (bad test)"; st_fail=1; }

	# Properties: dropping any one shared line fails both the exact-lines and the drift rule (I3, I4).
	vr_lines=()
	while IFS= read -r vr_l; do vr_lines+=("$vr_l"); done <<<"$vr"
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
		((vr_hit)) || { echo "FAIL self-test: shared line not found in vm-run.yml: $vr_s"; st_fail=1; continue; }
		vr_fail "dropped shared line ($vr_s) fails vmrun-runblock" vmrun-runblock "$vr_cut"
		vr_fail "dropped shared line ($vr_s) fails vmrun-drift" vmrun-drift "$vr_cut"
	done
fi
# vm-run END

((st_fail)) && fail=1
if ((!fail)); then
	echo "ok repo: $jobs jobs pinned to dilu-runner, only BWS_ACCESS_TOKEN used, fixtures passed"
fi
exit "$fail"
