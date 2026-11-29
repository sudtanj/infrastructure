#!/usr/bin/env bash
# Plain grep checks of .github/workflows/factory-monorepo-ci.yml (008 T020; FR-001 to FR-005, FR-024, SC-001, SC-005; I10).
# Test-first: written before the trimmed workflow (T019) exists, so it fails against the old file.
# The checks only read the workflow; nothing is edited and there is no self-test mode.
# Usage: test-factory-monorepo-ci.sh [WORKFLOW]   (default: ../workflows/factory-monorepo-ci.yml beside this script)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../workflows/factory-monorepo-ci.yml}
total=0
failed=0

fail() { total=$((total + 1)); failed=$((failed + 1)); printf 'FAIL: %s\n' "$1"; }
pass() { total=$((total + 1)); }
eq() { if [ "$2" = "$3" ]; then pass; else fail "$1: want [$2] got [$3]"; fi; }
ok() { if "${@:2}"; then pass; else fail "$1"; fi; }

[ -f "$wf" ] || { echo "no such workflow: $wf" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Lines of the file without comment lines.
grep -v '^[[:space:]]*#' "$wf" > "$tmp/code.yml"

# Every `run:` block, one after the other; a line `#--block--` ends each block.
awk '
  function indent(s) { match(s, /^ */); return RLENGTH }
  {
    if (in_run) {
      if ($0 ~ /^[[:space:]]*$/ || indent($0) > run_indent) { print; next }
      print "#--block--"; in_run = 0
    }
    if ($0 ~ /^[[:space:]]*(- )?run:[[:space:]]*[|>][-+]?[[:space:]]*$/) {
      run_indent = indent($0) + ($0 ~ /^[[:space:]]*- run:/ ? 2 : 0); in_run = 1; next
    }
    if ($0 ~ /^[[:space:]]*(- )?run:[[:space:]]*[^|>[:space:]]/) { sub(/^[[:space:]]*(- )?run:[[:space:]]*/, ""); print; print "#--block--" }
  }
  END { if (in_run) print "#--block--" }
' "$tmp/code.yml" > "$tmp/runs.sh"

# Logical lines of the run blocks: a trailing backslash joins the next line.
sed -e ':a' -e '/\\$/{N;s/\\\n[[:space:]]*/ /;ba' -e '}' "$tmp/runs.sh" > "$tmp/logical.sh"
grep 'docker run' "$tmp/logical.sh" > "$tmp/dockerrun.txt"

# FR-001: one trigger step, exactly one `docker run`
eq "exactly one docker run line" 1 "$(grep -c 'docker run' "$tmp/logical.sh")"
eq "docker run is quiet (-q)" 1 "$(grep -c 'docker run -q ' "$tmp/dockerrun.txt")"

# FR-001: none of the old shell logic stays in the workflow
for word in bws jq curl cargo unzip; do
  ok "no $word in the workflow" test "$(grep -cw "$word" "$tmp/code.yml")" = 0
done
for pat in 'git clone' 'grep -E' 'grep -qE' 'sha256sum' 'docker cp' 'docker pull' 'GITHUB_STEP_SUMMARY'; do
  ok "no '$pat' in the workflow" test "$(grep -c -- "$pat" "$tmp/code.yml")" = 0
done

# FR-003: the only secrets are the access token and the job token
eq "secrets used" "BWS_ACCESS_TOKEN
GITHUB_TOKEN" "$(grep -o 'secrets\.[A-Za-z_]*' "$tmp/code.yml" | sed 's/^secrets\.//' | sort -u)"
ok "no id-token or pull_request_target" test "$(grep -cE 'id-token|pull_request_target' "$tmp/code.yml")" = 0

# FR-002, FR-004: no expression inside a run block, values reach the script through env:
ok "no \${{ in a run block" test "$(grep -c '\${{' "$tmp/runs.sh")" = 0
ok "the secret goes through env:" grep -qE '^[[:space:]]+BWS_ACCESS_TOKEN: \$\{\{ secrets\.BWS_ACCESS_TOKEN \}\}' "$tmp/code.yml"
for v in ENTRY REF PROJECT; do
  ok "$v reaches the script through env:" grep -qE "^[[:space:]]+$v: \\$\\{\\{ (inputs|github\\.event\\.inputs)\\.[a-z]+ \\}\\}" "$tmp/code.yml"
done

# FR-002: dispatch inputs, main guard, Environment, limits
for i in entry ref project; do
  ok "input $i" grep -qE "^      $i:" "$tmp/code.yml"
done
ok "workflow_dispatch trigger" grep -q 'workflow_dispatch:' "$tmp/code.yml"
ok "main guard" grep -qF "github.ref == 'refs/heads/main'" "$tmp/code.yml"
ok "environment: factory-ci" grep -qE '^[[:space:]]+environment: factory-ci[[:space:]]*$' "$tmp/code.yml"
ok "timeout-minutes: 45" grep -qE '^[[:space:]]+timeout-minutes: 45[[:space:]]*$' "$tmp/code.yml"
grp=$(grep 'group:' "$tmp/code.yml")
case $grp in *inputs.entry*inputs.ref*inputs.project*) pass ;; *) fail "concurrency group does not name entry, ref and project" ;; esac
ok "cancel-in-progress is false" grep -qE 'cancel-in-progress: false' "$tmp/code.yml"
ok "top-level permissions are empty" grep -qE '^permissions: \{\}' "$tmp/code.yml"
ok "no write permission" test "$(grep -c ': write' "$tmp/code.yml")" = 0

# every uses: pinned to a 40-hex commit
unpinned=$(grep -E '^[[:space:]]*(- )?uses:' "$tmp/code.yml" | grep -vE '@[0-9a-f]{40}([[:space:]]|$)' || true)
eq "unpinned uses:" "" "$unpinned"
ok "at least one uses: (the checkout)" grep -qE '^[[:space:]]*(- )?uses: actions/checkout@' "$tmp/code.yml"

# the image: built from the repository owner; `latest` unless a valid RUNNER_IMAGE_DIGEST pins it
ok "image owner is the repository owner" grep -qF 'RUNNER_IMAGE=ghcr.io/$owner/rust-ci-runner:latest' "$tmp/code.yml"
ok "no hard-coded image owner" test "$(grep -cE 'ghcr\.io/[a-z0-9-]+/rust-ci-runner' "$tmp/code.yml")" = 0
ok "a set digest builds an @digest ref" grep -qF 'RUNNER_IMAGE=ghcr.io/$owner/rust-ci-runner@$RUNNER_IMAGE_DIGEST' "$tmp/code.yml"
ok "RUNNER_IMAGE_DIGEST reaches the step through env:" grep -qE '^[[:space:]]+RUNNER_IMAGE_DIGEST: \$\{\{ vars\.RUNNER_IMAGE_DIGEST \}\}' "$tmp/code.yml"
ok "the digest is checked with a bash regex" grep -qF '[[ $RUNNER_IMAGE_DIGEST =~ $re ]]' "$tmp/code.yml"
ok "the digest regex is anchored sha256 and 64 hex" grep -qF "re='^sha256:[0-9a-f]{64}\$'" "$tmp/code.yml"
ok "no grep -x digest check" test "$(grep -c 'grep -Eqx' "$tmp/code.yml")" = 0

# FR-005 and I10: what the docker run line holds
dr=$(cat "$tmp/dockerrun.txt")
case $dr in *'-e BWS_ACCESS_TOKEN '* | *'-e BWS_ACCESS_TOKEN') pass ;; *) fail "-e BWS_ACCESS_TOKEN (no value) missing on the docker run line" ;; esac
case $dr in *'BWS_ACCESS_TOKEN='*) fail "BWS_ACCESS_TOKEN= on the docker run line" ;; *) pass ;; esac
case $dr in *'--allow-docker'*) fail "--allow-docker on the docker run line" ;; *) pass ;; esac
case $dr in *DOCKER_CONFIG*) fail "DOCKER_CONFIG on the docker run line (-e or mount)" ;; *) pass ;; esac
for flag in '--rm' '--init' '--cap-drop ALL' '--security-opt no-new-privileges' '--read-only' '--tmpfs /tmp:rw,size=64m' '-e HOME=/tmp' \
  '-v /var/run/docker.sock:/var/run/docker.sock' 'ci --entry' '-e FACTORY_CI_BWS_PROJECT' '-e GITHUB_REPOSITORY_OWNER'; do
  case $dr in *"$flag"*) pass ;; *) fail "docker run line lacks: $flag" ;; esac
done
for flag in '--user "$(id -u):$(id -g)"' '--group-add "$(stat -c %g /var/run/docker.sock)"' '--entry "$ENTRY"' '--ref "$REF"' '--project "$PROJECT"' '--work "$RUNNER_TEMP/ci"' '"$RUNNER_IMAGE"'; do
  case $dr in *"$flag"*) pass ;; *) fail "docker run line lacks: $flag" ;; esac
done
case $dr in *'--privileged'* | *'--network host'* | *'--pid'* | *'--cap-add'*) fail "docker run line has a forbidden flag" ;; *) pass ;; esac
ok "the work dir is mounted at the identical path" grep -qF -- '-v "$RUNNER_TEMP/ci:$RUNNER_TEMP/ci"' "$tmp/dockerrun.txt"
eq "mounts on the docker run line (socket, work dir)" 2 "$(grep -o -- " -v " "$tmp/dockerrun.txt" | wc -l | tr -d " ")"

# 013 T024 (FR-009, FR-014): the list comes from Bitwarden inside the image; no repo name enters the dispatch
ok "no --repo or --repos flag on the docker run line" test "$(grep -cE -- '--repos?([[:space:]=]|$)' "$tmp/dockerrun.txt")" = 0
ok "no REPO env mapping" test "$(grep -cE '^[[:space:]]+REPO:' "$tmp/code.yml")" = 0
ok "no repo-file string anywhere in the workflow" test "$(grep -c 'factory-ci-repos' "$wf")" = 0
ok "no /etc/factory-ci mount or path" test "$(grep -c '/etc/factory-ci' "$wf")" = 0
ok "no repo input" test "$(grep -cE '^      repo:' "$tmp/code.yml")" = 0
entry_block=$(sed -n '/^      entry:/,/^      ref:/p' "$tmp/code.yml")
eq "the entry input exists" 1 "$(grep -cE '^      entry:' <<< "$entry_block")"
eq "the entry input is required" 1 "$(grep -cE 'required: true' <<< "$entry_block")"
eq "the entry input has no default" 0 "$(grep -cE 'default:' <<< "$entry_block")"
eq "the entry input is a string" 1 "$(grep -cE 'type: string' <<< "$entry_block")"
ok "the entry description" grep -qF 'number of the entry in the watch list, from 1' "$tmp/code.yml"
ok "no input default looks like owner/name" test "$(sed -n '/^on:/,/^concurrency:/p' "$tmp/code.yml" | grep -E 'default:' | grep -cE '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+')" = 0
ok "no owner/name word in the whole file, comments included" test "$(grep -cE 'sudtanj/factory-monorepo' "$wf")" = 0
ok "FACTORY_CI_BWS_PROJECT reaches the step through env:" grep -qE '^[[:space:]]+FACTORY_CI_BWS_PROJECT: \$\{\{ vars\.FACTORY_CI_BWS_PROJECT \}\}' "$tmp/code.yml"
ok "GITHUB_REPOSITORY_OWNER reaches the step through env:" grep -qE '^[[:space:]]+GITHUB_REPOSITORY_OWNER: \$\{\{ github\.repository_owner \}\}' "$tmp/code.yml"
ok "no ENTRY, REF or PROJECT value is spliced into a run block" test "$(grep -cE 'inputs\.' "$tmp/runs.sh")" = 0

# the release smoke runs `ci --repo x/y` with no `--repos` and no mount (an empty token prints the unlisted line)
rel=$here/../workflows/rust-ci-runner-release.yml
if [ -f "$rel" ]; then
  grep -v '^[[:space:]]*#' "$rel" > "$tmp/rel.yml"
  ok "release smoke: no --repos flag" test "$(grep -cE -- '--repos([[:space:]=]|$)' "$tmp/rel.yml")" = 0
  ok "release smoke: no watch list mount" test "$(grep -c 'factory-ci-repos' "$tmp/rel.yml")" = 0
  ok "release smoke: ci --repo x/y still runs" grep -qE 'ci --repo x/y --ref main --work' "$tmp/rel.yml"
fi


# FR-005: every `$` on the docker run line sits inside double quotes (single quotes are literal)
unquoted=$(awk '
  { q = 0; s = 0
    for (i = 1; i <= length($0); i++) {
      c = substr($0, i, 1)
      if (c == "\\" && !s) { i++; continue }
      if (c == "\047" && !q) { s = !s; continue }
      if (c == "\"" && !s) { q = !q; continue }
      if (c == "$" && !q && !s) { print substr($0, i, 20); exit }
    } }
' "$tmp/dockerrun.txt")
eq "unquoted \$ on the docker run line" "" "$unquoted"

# the login: stdin, quiet, temporary DOCKER_CONFIG removed by a trap
ok "docker login reads the password on stdin" grep -q 'docker login ghcr.io .*--password-stdin' "$tmp/logical.sh"
ok "login output is silenced" grep -qE 'docker login .*(>/dev/null|> /dev/null)' "$tmp/logical.sh"
ok "temporary DOCKER_CONFIG from mktemp -d" grep -qE 'DOCKER_CONFIG=\$\(mktemp -d\)' "$tmp/runs.sh"
ok "trap removes it" grep -qE "trap 'rm -rf \"\\\$DOCKER_CONFIG\"' EXIT" "$tmp/runs.sh"
ok "no exec before the trap can fire" test "$(grep -cE '^[[:space:]]*exec ' "$tmp/runs.sh")" = 0
ok "mkdir -p of the work dir" grep -qF 'mkdir -p "$RUNNER_TEMP/ci"' "$tmp/runs.sh"

# the run: blocks stay short (at most 25 lines each)
longest=$(awk '/^#--block--$/ { if (n > m) m = n; n = 0; next } { n++ } END { print m + 0 }' "$tmp/runs.sh")
ok "a run: block longer than 25 lines ($longest)" test "$longest" -le 25

# header: the owner exception, the superseded specs, never self-hosted
head=$(grep '^#' "$wf")
for w in self-hosted 005 006 007; do
  case $head in *"$w"*) pass ;; *) fail "header comment does not mention $w" ;; esac
done

if [ "$failed" -ne 0 ]; then
  printf '%s of %s checks failed\n' "$failed" "$total"
  exit 1
fi
printf 'all %s checks passed\n' "$total"
