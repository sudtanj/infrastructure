#!/usr/bin/bash
# Enforces constitution Principles I and II on .github/workflows, plus the rules the vm-setup job
# lives under (specs/001-ci-vm-iap): every job runs in one pinned dilu-runner digest, except a job
# named vm-setup, which runs in one digest-pinned Google Cloud CLI image; the only CI secret a
# workflow reads is BWS_ACCESS_TOKEN; no id-token, no vars., no weakened host key checking.
# ponytail: line-based YAML matching by job name; switch to a real parser if workflows outgrow one
# job style. These are text checks. They prove a file says the right thing, not how the job
# behaves on GitHub, and they fail closed on YAML forms the line parser cannot read (anchors,
# aliases, merge keys, flow-style maps, quoted job names).
# The vm-setup rules apply only when a job of that name exists. Fixtures below cover them before
# that job lands.
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

declare -a msgs=() dilu_digests=() gcloud_images=()

hex64='[0-9a-f]{64}'
re_dilu="^docker\\.io/sudtanj/dilu-runner@sha256:$hex64\$"
re_gcloud="^[A-Za-z0-9._/-]*(google-cloud-cli|cloud-sdk)[A-Za-z0-9._:-]*@sha256:$hex64\$"
re_block='^[[:space:]]*(-[[:space:]]+)?([A-Za-z0-9_.-]+):[[:space:]]*[|>][-+0-9]*[[:space:]]*(#.*)?$'
re_secret='secrets\.([A-Za-z0-9_]+)'
re_token_line='^[[:space:]]+access_token:[[:space:]]+\$\{\{[[:space:]]*secrets\.BWS_ACCESS_TOKEN[[:space:]]*\}\}[[:space:]]*(#.*)?$'
re_creds='^[[:space:]]*credentials_json:[[:space:]]+\$\{\{[[:space:]]*env\.GCP_SA_KEY[[:space:]]*\}\}[[:space:]]*(#.*)?$'
re_strict='strict-?host-?key-?checking[=[:space:]]+(no|off|false)([^a-z0-9]|$)'
re_run_inline='^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*[^|>[:space:]]'
re_merge='^[[:space:]]*(-[[:space:]]+)?[<][<]:'
re_anchor='(^|[[:space:]])&[A-Za-z0-9_]'
re_alias='(^|[[:space:]:,[-])\*[A-Za-z0-9_]'
re_unquoted_gcp='(^|[[:space:]=])\$\{?GCP_'

add() { msgs+=("FAIL $1: [$2] $3"); }

# scan_workflow NAME: reads a workflow on stdin and appends findings to msgs, dilu digests to
# dilu_digests and gcloud images to gcloud_images.
scan_workflow() {
	local name=$1 line n=0 lead indent rest key v
	local in_jobs=0 job_ind=-1 job="" jkey=-1
	local blk=-1 in_blk=0 blk_run=0
	local cur_uses=""
	local -A runs=() image=() seen=()
	local -A f_env=() f_if=() f_needs=() f_timeout=() f_conc=() f_cancel_false=() f_cancel_true=()
	local -A f_tokens=() f_group=() f_line=()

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
		if [[ $line == *credentials_json* && ! $line =~ $re_creds ]]; then
			add "$name:$n" credentials-json "credentials_json must be exactly \${{ env.GCP_SA_KEY }}"
		fi
		if [[ $line == *secrets.BWS_ACCESS_TOKEN* && -n $job ]]; then
			f_tokens[$job]=$((${f_tokens[$job]:-0} + 1))
			if [[ $job == vm-setup ]]; then
				if [[ ! $line =~ $re_token_line || $cur_uses != bitwarden/sm-action@* ]]; then
					add "$name:$n" vm-token "in vm-setup BWS_ACCESS_TOKEN may only be the access_token: line of the sm-action step"
				fi
			fi
		fi
		if [[ $job == vm-setup ]]; then
			[[ $line == *upload-artifact* ]] && add "$name:$n" vm-artifact "vm-setup must not upload artifacts"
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
				cur_uses=""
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

		[[ $line =~ ^[[:space:]]*-[[:space:]] ]] && cur_uses=""
		if [[ $line =~ ^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]+([^[:space:]#\"\']+) ]]; then
			cur_uses=${BASH_REMATCH[2]}
		fi
		if ((indent == jkey)); then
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
	# The vm-setup rules below apply only when that job exists; T019 adds the job and makes them
	# unconditional, so tests never skip (Principle VII).
	for j in "${!seen[@]}"; do
		v=${image[$j]:-}
		if [[ $j == vm-setup ]]; then
			if [[ -z $v ]]; then
				add "$name" gcloud-pin "vm-setup has no container image; it must use the digest-pinned gcloud image"
			elif [[ $v =~ $re_gcloud ]]; then
				gcloud_images+=("$v")
			elif [[ $v == *google-cloud-cli* || $v == *cloud-sdk* ]]; then
				add "$name" gcloud-pin "vm-setup image must end in @sha256:<64 hex>"
			else
				add "$name" vm-image "vm-setup must run in the pinned gcloud image, not $v"
			fi
			v=${f_env[$j]:-}
			[[ $v == vm ]] || add "$name" vm-env "vm-setup needs environment: vm"
			v=${f_if[$j]:-}
			v=${v//\"/\'}
			if [[ $v != *"github.event_name != 'pull_request'"* || $v != *"github.ref == 'refs/heads/main'"* ]]; then
				add "$name" vm-if "vm-setup needs the main-only if: guard (not a pull request, ref is refs/heads/main)"
			fi
			v=${f_needs[$j]:-}
			[[ $v == test || $v == "[test]" ]] || add "$name" vm-needs "vm-setup needs: test"
			if [[ -z ${f_conc[$j]:-} || -z ${f_group[$j]:-} || -z ${f_cancel_false[$j]:-} || -n ${f_cancel_true[$j]:-} ]]; then
				add "$name" vm-concurrency "vm-setup needs a concurrency group with cancel-in-progress: false"
			fi
			v=${f_timeout[$j]:-}
			if [[ ! $v =~ ^[0-9]+$ ]] || ((10#$v < 1 || 10#$v > 15)); then
				add "$name" vm-timeout "vm-setup needs timeout-minutes between 1 and 15"
			fi
			if [[ ${f_tokens[$j]:-0} != 1 ]]; then
				add "$name" vm-token "BWS_ACCESS_TOKEN must appear exactly once in vm-setup, on the access_token: line"
			fi
		else
			if [[ -n ${runs[$j]:-} && -z $v ]]; then
				add "$name" pin "job $j has no pinned dilu-runner image"
			elif [[ -n $v && $v =~ $re_dilu ]]; then
				dilu_digests+=("${v##*@}")
			elif [[ -n $v && $v =~ $re_gcloud ]]; then
				add "$name" gcloud-job "the gcloud image is allowed only in the job named vm-setup, not $j"
				gcloud_images+=("$v")
			elif [[ -n $v ]]; then
				add "$name" pin "job $j image is not a digest-pinned dilu-runner or the vm-setup gcloud image"
			fi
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
	if ((${#gcloud_images[@]} > 1)); then
		msgs+=("FAIL workflows: [gcloud-once] the gcloud image appears ${#gcloud_images[@]} times; it must appear once")
	fi
}

clear_state() {
	msgs=()
	dilu_digests=()
	gcloud_images=()
}

fail=0
jobs=0
for f in .github/workflows/*.yml .github/workflows/*.yaml; do
	scan_workflow "$f" <"$f"
done
cross_check
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi
jobs=${#dilu_digests[@]}

# --- fixtures: the checks must pass a good workflow and name each violation ---
d1=$(printf 'a%.0s' {1..64})
d2=$(printf 'b%.0s' {1..64})
g1=$(printf 'c%.0s' {1..64})
g2=$(printf 'd%.0s' {1..64})
sha=$(printf '1%.0s' {1..40})
sha2=$(printf '2%.0s' {1..40})
sha3=$(printf '3%.0s' {1..40})
gimg="gcr.io/google.com/cloudsdktool/google-cloud-cli:slim@sha256:$g1"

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
    if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    environment: vm
    concurrency:
      group: vm-setup
      cancel-in-progress: false
    permissions:
      contents: read
    container:
      image: $gimg
      options: --user root
    env:
      HOME: /root
    steps:
      - uses: actions/checkout@$sha # v7.0.1
        with:
          persist-credentials: false
      - name: Load Bitwarden secrets
        uses: bitwarden/sm-action@$sha2 # v2
        with:
          access_token: \${{ secrets.BWS_ACCESS_TOKEN }}
          secrets: |
            <id> > GCP_SA_KEY
            <id> > GCP_PROJECT_ID
      - uses: google-github-actions/auth@$sha3 # v3
        with:
          credentials_json: \${{ env.GCP_SA_KEY }}
      - name: Run the VM script
        shell: bash
        run: |
          gcloud compute ssh "\$GCP_VM_NAME" --project="\$GCP_PROJECT_ID" --zone="\$GCP_ZONE" \\
            --tunnel-through-iap --strict-host-key-checking=yes < scripts/vm/setup.sh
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
must_pass "workflow without vm-setup (vm-setup rules skipped)" "$no_vm"
must_pass "second dilu job on the same digest" "$no_vm$(job_dilu lint "$d1")"
must_pass "good workflow, CRLF line endings" "${base//$'\n'/$'\r\n'}"

must_fail "dilu digests differ" digest "$no_vm$(job_dilu lint "$d2")"
must_fail "job without image" pin "$no_vm"$'\n  bare:\n    runs-on: ubuntu-24.04\n    steps: []\n'
mutate "dilu image by tag" pin "dilu-runner@sha256:$d1" "dilu-runner:latest"
mutate "dilu digest too short" pin "sha256:$d1" "sha256:${d1:0:63}"
mutate "unknown image in test job" pin "docker.io/sudtanj/dilu-runner@sha256:$d1" "docker.io/library/ubuntu@sha256:$d1"
mutate "gcloud image by tag" gcloud-pin "@sha256:$g1" ""
mutate "vm-setup in dilu image" vm-image "$gimg" "docker.io/sudtanj/dilu-runner@sha256:$d1"
mutate "vm-setup in another image" vm-image "$gimg" "docker.io/library/ubuntu@sha256:$g1"
drop_line "vm-setup without container image" gcloud-pin "      image: $gimg"
must_fail "gcloud image in another job" gcloud-job "$base"$'\n  other:\n    runs-on: ubuntu-24.04\n    container:\n      image: '"$gimg"$'\n    steps: []\n'
must_fail "gcloud image twice" gcloud-once "$base"$'\n  other:\n    runs-on: ubuntu-24.04\n    container:\n      image: '"gcr.io/google.com/cloudsdktool/google-cloud-cli:slim@sha256:$g2"$'\n    steps: []\n'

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
mutate "vars context" vars "HOME: /root" 'HOME: ${{ vars.HOME_DIR }}'
mutate "pull_request_target" pull-request-target "  pull_request:" "  pull_request_target:"
mutate "strict host key no (flag)" host-key "--strict-host-key-checking=yes" "--strict-host-key-checking=no"
mutate "strict host key no (ssh option)" host-key "--strict-host-key-checking=yes" "--ssh-flag='-o StrictHostKeyChecking=no'"
mutate "strict host key no (spaced)" host-key "--strict-host-key-checking=yes" "--ssh-flag='-o StrictHostKeyChecking no'"
mutate "secrets.GITHUB_TOKEN" secrets "persist-credentials: false" 'token: ${{ secrets.GITHUB_TOKEN }}'
mutate "secrets.GCP_SA_KEY" secrets "secrets.BWS_ACCESS_TOKEN }}
          secrets" "secrets.GCP_SA_KEY }}
          secrets"
mutate "credentials_json literal" credentials-json 'credentials_json: ${{ env.GCP_SA_KEY }}' "credentials_json: literal"
mutate "credentials_json from secrets" credentials-json 'credentials_json: ${{ env.GCP_SA_KEY }}' 'credentials_json: ${{ secrets.BWS_ACCESS_TOKEN }}'
mutate "credentials_json from another env" credentials-json 'credentials_json: ${{ env.GCP_SA_KEY }}' 'credentials_json: ${{ env.OTHER }}'
mutate "action pinned to a tag" sha-pin "actions/checkout@$sha # v7.0.1" "actions/checkout@v4"
mutate "action pinned to a branch" sha-pin "bitwarden/sm-action@$sha2" "bitwarden/sm-action@main"
mutate "action pinned to 39 chars" sha-pin "google-github-actions/auth@$sha3" "google-github-actions/auth@${sha3:0:39}"
mutate "action pinned to uppercase sha" sha-pin "google-github-actions/auth@$sha3" "google-github-actions/auth@${sha3//3/A}"

drop_line "vm-setup without environment" vm-env "    environment: vm"
mutate "vm-setup in another environment" vm-env "environment: vm" "environment: prod"
drop_line "vm-setup without main guard" vm-if "    if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'"
mutate "vm-setup guard on another branch" vm-if "refs/heads/main'" "refs/heads/dev'"
mutate "vm-setup guard lets pull requests in" vm-if "github.event_name != 'pull_request' && " ""
drop_line "vm-setup without needs" vm-needs "    needs: test"
mutate "vm-setup needs another job" vm-needs "needs: test" "needs: lint"
drop_line "vm-setup without concurrency group" vm-concurrency "      group: vm-setup"
mutate "vm-setup cancels in progress" vm-concurrency "cancel-in-progress: false" "cancel-in-progress: true"
drop_line "vm-setup without timeout" vm-timeout "    timeout-minutes: 15"
mutate "vm-setup timeout 16" vm-timeout "timeout-minutes: 15" "timeout-minutes: 16"
mutate "vm-setup timeout 60" vm-timeout "timeout-minutes: 15" "timeout-minutes: 60"
mutate "vm-setup timeout 0" vm-timeout "timeout-minutes: 15" "timeout-minutes: 0"
mutate "vm-setup timeout from an expression" vm-timeout "timeout-minutes: 15" 'timeout-minutes: ${{ inputs.t }}'
must_pass "vm-setup timeout 1" "${base/'timeout-minutes: 15'/'timeout-minutes: 1'}"
must_pass "vm-setup timeout 15 with comment" "${base/'timeout-minutes: 15'/'timeout-minutes: 15 # limit'}"
mutate "vm-setup uploads an artifact" vm-artifact "      - name: Run the VM script" "      - uses: actions/upload-artifact@$sha
      - name: Run the VM script"
mutate "expression in run block" vm-run-expr '--zone="$GCP_ZONE"' '--zone="${{ env.GCP_ZONE }}"'
mutate "expression in one-line run" vm-run-expr "      - name: Run the VM script" '      - run: echo ${{ github.sha }}
      - name: Run the VM script'
mutate "unquoted Bitwarden value" vm-quote '--zone="$GCP_ZONE"' '--zone=$GCP_ZONE'
mutate "unquoted braced Bitwarden value" vm-quote '"$GCP_VM_NAME"' '${GCP_VM_NAME}'
mutate "second token use in vm-setup" vm-token "      HOME: /root" '      HOME: /root
      T: ${{ secrets.BWS_ACCESS_TOKEN }}'
mutate "token on another line of the sm-action step" vm-token 'access_token: ${{ secrets.BWS_ACCESS_TOKEN }}' 'access_token: x
          other: ${{ secrets.BWS_ACCESS_TOKEN }}'
mutate "token read by a step that is not sm-action" vm-token "bitwarden/sm-action@$sha2 # v2" "actions/checkout@$sha"
drop_line "vm-setup without the token line" vm-token '          access_token: ${{ secrets.BWS_ACCESS_TOKEN }}'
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
