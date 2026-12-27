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
image_workflow=.github/workflows/runner-image.yml
re_gh_password='^[[:space:]]*password:[[:space:]]+\$\{\{[[:space:]]*github\.token[[:space:]]*\}\}[[:space:]]*(#.*)?$'
re_on_pr='(^|[^A-Za-z0-9_])pull_request([^A-Za-z0-9_]|$)'
re_on_dispatch='(^|[^A-Za-z0-9_])workflow_dispatch([^A-Za-z0-9_]|$)'
re_cron='cron:[[:space:]]*["'\'']?([^"'\''#]*[^"'\''#[:space:]])'
re_cron_dow='^([0-7]|sun|mon|tue|wed|thu|fri|sat)$'
want_vm_if="(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'"
want_publish_if="github.event_name != 'pull_request' && github.ref == 'refs/heads/main'"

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
	local -A f_self=() f_ckbad=() f_perm_pkg=()
	local is_img=0 in_on=0 on_ind=-1 on_key="" in_branches=0 wf_pr=0 wf_dispatch=0
	local push_main=0 push_other=0 n_cron=0 cron_bad=0 in_ck=0 ck_ok=0 in_runs_on=0
	local step_uses="" gh_token_n=0 cron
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
			[[ $line == *secrets.* ]] && add "$name:$n" image-secrets "image jobs read no secrets. context"
			[[ $line == *cache-from* || $line == *cache-to* || $line == *type=gha* ]] &&
				add "$name:$n" cache "image jobs use no build cache"
			[[ $line == *dilu-env* || $line == *DILU_KEYS* || $line == *BWS_ACCESS_TOKEN* ]] &&
				add "$name:$n" image-bitwarden "image jobs use no Bitwarden value"
		fi
		if [[ $line =~ (^|[^A-Za-z0-9_.])github\.token ]]; then
			if ((!is_img)) || [[ $job != publish || ! $line =~ $re_gh_password || $step_uses != docker/login-action@* ]] || ((++gh_token_n > 1)); then
				add "$name:$n" github-token "github.token may appear once, on the password: line of docker/login-action in the publish job of runner-image.yml"
			fi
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

		((in_blk)) && continue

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
				elif [[ $line =~ ^[[:space:]]*packages:[[:space:]]+write[[:space:]]*(#.*)?$ ]]; then
					f_perm_pkg[$job]=1
					((is_img)) && [[ $job == publish ]] || f_perm_other[$job]=1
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
	local j img_job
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
				add "$name" image-perms "image job $j needs permissions: contents: read (and for publish only, packages: write)"
			fi
			if [[ $j == build && -n ${f_perm_pkg[$j]:-} ]]; then
				add "$name" image-perms "build must not have packages: write"
			fi
			if [[ $j == publish ]]; then
				[[ -n ${f_perm_pkg[$j]:-} ]] || add "$name" image-perms "publish needs packages: write"
				v=${f_if[$j]:-}
				v=${v//\"/\'}
				v=${v%%[[:space:]]#*}
				v=${v%"${v##*[![:space:]]}"}
				[[ $v == "$want_publish_if" ]] || add "$name" publish-guard "publish needs exactly: if: $want_publish_if"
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
[[ -f $image_workflow ]] || msgs+=("FAIL $image_workflow: [image-workflow] the image workflow does not exist yet (spec 002 S3)")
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


# 002 S1: the image workflow. Jobs build and publish may lack a container, in this file only, under strict rules.
read -r -d '' img_base <<EOF
name: runner image

on:
  push:
    branches: [main]
    paths: ['images/gh-runner/**']
  pull_request:
    paths: ['images/gh-runner/**']
  workflow_dispatch:

permissions:
  contents: read

jobs:
  build:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner

  publish:
    if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    permissions:
      contents: read
      packages: write
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action@$sha # v3
        with:
          registry: ghcr.io
          username: \${{ github.actor }}
          password: \${{ github.token }}
      - name: Push
        run: docker push ghcr.io/example/gh-runner:test
EOF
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
idrop() { # name tag line
	local t=${img_base/"$3"$'\n'/}
	if [[ $t == "$img_base" ]]; then
		echo "FAIL self-test: $1 line not found in fixture (bad test)"
		st_fail=1
		return
	fi
	img_fail "$1" "$2" "$t"
}

img_pass "good image workflow" "$img_base"
img_pass "good image workflow, CRLF" "${img_base//$'\n'/$'\r\n'}"
img_pass "publish if guard in double quotes with a comment" "${img_base/"if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'"/'if: github.event_name != "pull_request" && github.ref == "refs/heads/main" # main only'}"
img_pass "push branches as a block list" "${img_base/'    branches: [main]'/$'    branches:\n      - main'}"
# AC-014 and AC-025, invariant I1: the jobs may lack a container only in this file, under these names
must_fail "image workflow text under another file name" image-job-file "$img_base"
must_fail "build job in ci.yml-style file without a container" image-job-file "$no_vm"$'\n  build:\n    runs-on: ubuntu-24.04\n    steps: []\n'
must_fail "publish job in another file without a container" image-job-file "$no_vm"$'\n  publish:\n    runs-on: ubuntu-24.04\n    steps: []\n'
imutate "job named other than build or publish" image-job-name "  build:" "  compile:"
imutate "extra job without a container" image-job-name "  publish:" "  extra:
    runs-on: ubuntu-24.04
    steps: []

  publish:"
imutate "build with packages: write" image-perms "    permissions:
      contents: read
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner

  publish:" "    permissions:
      contents: read
      packages: write
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner

  publish:"
imutate "publish without packages: write" image-perms "      packages: write" ""
imutate "publish with contents: write" image-perms "      contents: read
      packages: write" "      contents: write
      packages: write"
imutate "publish with an extra scope" image-perms "      packages: write" "      packages: write
      id-tok: write"
imutate "build without a permissions block" image-perms "    permissions:
      contents: read
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke" "    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke"
imutate "any secrets. reference" image-secrets "registry: ghcr.io" 'registry: ${{ secrets.REGISTRY }}'
imutate "secrets.BWS_ACCESS_TOKEN in an image job" image-secrets "registry: ghcr.io" 'registry: ${{ secrets.BWS_ACCESS_TOKEN }}'
imutate "secrets.GITHUB_TOKEN as the password" secrets 'password: ${{ github.token }}' 'password: ${{ secrets.GITHUB_TOKEN }}'
imutate "dilu-env in an image job" image-bitwarden "      - name: Push" "      - name: Push
        shell: dilu-env bash {0}"
imutate "DILU_KEYS in an image job" image-bitwarden "      - name: Push" "      - name: Push
        env:
          DILU_KEYS: X"
imutate "action pinned to a tag" sha-pin "docker/login-action@$sha # v3" "docker/login-action@v3"
imutate "buildx pinned to a branch" sha-pin "docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action" "docker/setup-buildx-action@main
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action"
imutate "build checkout without persist-credentials false" persist-credentials "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner

  publish:" "      - uses: actions/checkout@$sha # v7.0.1
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner

  publish:"
imutate "publish checkout with persist-credentials true" persist-credentials "          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action" "          persist-credentials: true
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action"
imutate "persist-credentials false on the wrong step" persist-credentials "      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@$sha # v3
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action" "      - uses: actions/checkout@$sha # v7.0.1
      - uses: docker/setup-buildx-action@$sha # v3
        with:
          persist-credentials: false
      - name: Build and smoke
        run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action"
idrop "publish without the if guard" publish-guard "    if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'"
imutate "publish guard on another branch" publish-guard "github.ref == 'refs/heads/main'" "github.ref == 'refs/heads/dev'"
imutate "publish guard without the ref test" publish-guard " && github.ref == 'refs/heads/main'" ""
imutate "publish guard weakened with || true" publish-guard "github.ref == 'refs/heads/main'
    runs-on" "github.ref == 'refs/heads/main' || true
    runs-on"
imutate "publish guard allows pull_request_target" publish-guard "github.event_name != 'pull_request' &&" "github.event_name != 'x' &&"
imutate "push trigger without branches" publish-push "    branches: [main]
" ""
imutate "push trigger on two branches" publish-push "branches: [main]" "branches: [main, dev]"
imutate "push trigger on every branch" publish-push "branches: [main]" "branches: ['**']"
imutate "push trigger with branches-ignore" publish-push "    branches: [main]" "    branches-ignore: [dev]"
imutate "push trigger as a block list with another branch" publish-push "    branches: [main]" $'    branches:\n      - main\n      - dev'
imutate "github.token outside the password line" github-token 'username: ${{ github.actor }}' 'username: ${{ github.token }}'
imutate "github.token in a run block" github-token "run: docker push ghcr.io/example/gh-runner:test" 'run: echo ${{ github.token }}'
imutate "github.token twice" github-token 'password: ${{ github.token }}' 'password: ${{ github.token }}
          other: ${{ github.token }}'
imutate "github.token passed to the build step" github-token '        run: docker build --load -t gh-runner:test images/gh-runner

  publish:' '        env:
          T: ${{ github.token }}
        run: docker build --load -t gh-runner:test images/gh-runner

  publish:'
imutate "github.token on a password line of another action" github-token "      - uses: docker/login-action@$sha # v3" "      - uses: other/login-action@$sha # v3"
imutate "cache-from" cache "run: docker build --load -t gh-runner:test images/gh-runner
      - uses: docker/login-action" "run: docker build --cache-from type=registry,ref=x images/gh-runner
      - uses: docker/login-action"
imutate "cache-to" cache "      - name: Push" "      - name: Push
        with:
          cache-to: x"
imutate "type=gha" cache "      - name: Push" "      - name: Push
        run: docker buildx build --cache type=gha ."
imutate "id-token in an image job" id-token "      packages: write" "      packages: write
      id-token: write"
imutate "pull_request_target in the image workflow" pull-request-target "  pull_request:" "  pull_request_target:"
github_token_elsewhere="${base/'persist-credentials: false'/'token: ${{ github.token }}'}"
must_fail "github.token in ci.yml" github-token "$github_token_elsewhere"
must_fail "github.token in an image-named job of ci.yml" github-token "${base/'persist-credentials: false'/'password: ${{ github.token }}'}"
must_fail "checkout without persist-credentials in ci.yml-style job" persist-credentials "${base/$'        with:\n          persist-credentials: false\n      - name: Tests'/$'      - name: Tests'}"
((st_fail)) && fail=1
if ((!fail)); then
	echo "ok repo: $jobs jobs pinned to dilu-runner, only BWS_ACCESS_TOKEN used, fixtures passed"
fi
exit "$fail"
