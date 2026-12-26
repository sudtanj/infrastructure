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
re_unquoted_gcp='(^|[[:space:]=])\$\{?GCP_'

add() { msgs+=("FAIL $1: [$2] $3"); }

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
				job=${BASH_REMATCH[1]}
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
				((steps_n++))
				f_steps[$job]=$steps_n
				[[ $steps_n == 1 && $line =~ $re_checkout_step ]] && f_step1_checkout[$job]=1
			fi
		fi
		((cur_shell)) && f_dilu_step[$job]=$steps_n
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

	local j
	for j in "${!seen[@]}"; do
		v=${image[$j]:-}
		if [[ -n ${runs[$j]:-} && -z $v ]]; then
			add "$name" pin "job $j has no pinned dilu-runner image"
		elif [[ -n $v && $v =~ $re_dilu ]]; then
			dilu_digests+=("${v##*@}")
		elif [[ -n $v ]]; then
			add "$name" pin "job $j image is not a digest-pinned dilu-runner"
		fi
		[[ $j == vm-setup ]] || continue
		((vm_jobs++))
		v=${f_env[$j]:-}
		[[ $v == vm ]] || add "$name" vm-env "vm-setup needs environment: vm"
		v=${f_if[$j]:-}
		v=${v//\"/\'}
		v=${v%%[[:space:]]#*}
		v=${v%"${v##*[![:space:]]}"}
		if [[ $v != "github.event_name == 'push' && github.ref == 'refs/heads/main'" ]]; then
			add "$name" vm-if "vm-setup needs exactly: if: github.event_name == 'push' && github.ref == 'refs/heads/main'"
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
((vm_jobs == 1)) || msgs+=("FAIL workflows: [vm-job] expected exactly one job named vm-setup, found $vm_jobs")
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
  workflow_dispatch:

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
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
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
          DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME"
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
drop_line "vm-setup without main guard" vm-if "    if: github.event_name == 'push' && github.ref == 'refs/heads/main'"
mutate "vm-setup guard on another branch" vm-if "refs/heads/main'" "refs/heads/dev'"
mutate "vm-setup guard lets pull requests in" vm-if "github.event_name == 'push' && " ""
mutate "vm-setup guard weakened with || true" vm-if "refs/heads/main'" "refs/heads/main' || true"
mutate "vm-setup guard widened to pull requests" vm-if "github.event_name == 'push'" "github.event_name != 'pull_request'"
mutate "vm-setup guard with an extra clause" vm-if "&& github.ref ==" "&& github.actor == 'x' && github.ref =="
must_pass "vm-setup guard in double quotes with a comment" "${base/"if: github.event_name == 'push' && github.ref == 'refs/heads/main'"/'if: github.event_name == "push" && github.ref == "refs/heads/main" # main only'}"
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

((st_fail)) && fail=1
if ((!fail)); then
	echo "ok repo: $jobs jobs pinned to dilu-runner, only BWS_ACCESS_TOKEN used, fixtures passed"
fi
exit "$fail"
