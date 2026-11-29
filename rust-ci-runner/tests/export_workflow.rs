//! 014 T012. The seven checks of `contracts/export-workflow.md` on `.github/workflows/factory-ci-export.yml`:
//! FR-001 to FR-003, FR-031, FR-032, FR-034, SC-005. The checks read text, case-insensitively, like the contract says; the
//! file is not parsed as YAML (no YAML crate here). The container flags (FR-033) are reviewed, not linted, and there is no
//! mutation self-test (plan D17).
//! These tests read `../.github`, so they need the whole repository checkout (the selftest `list` job has it).

use std::path::PathBuf;

fn root() -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("the project has a parent directory")
        .to_path_buf();
    assert!(
        dir.join(".github").is_dir(),
        "export_workflow needs the full repository checkout: {} has no .github",
        dir.display()
    );
    dir
}

fn read(rel: &str) -> String {
    std::fs::read_to_string(root().join(rel)).unwrap_or_else(|e| panic!("cannot read {rel}: {e}"))
}

const FILE: &str = ".github/workflows/factory-ci-export.yml";

const TOKENS: [&str; 2] = ["bws_access_token", "bws_access_token_export"];

/// Every name the file may take from the `secrets` context, lower case: two tokens and the 50 slots.
fn allowed() -> Vec<String> {
    let mut v: Vec<String> = TOKENS.iter().map(|s| s.to_string()).collect();
    v.extend((1..=50).map(|i| format!("export_{i:02}")));
    v
}

// ---- reading helpers ----

fn indent(l: &str) -> usize {
    l.len() - l.trim_start_matches(' ').len()
}

fn blank(l: &str) -> bool {
    l.trim().is_empty()
}

/// The lines without full-line comments.
fn code(text: &str) -> Vec<&str> {
    text.lines()
        .filter(|l| !l.trim_start().starts_with('#'))
        .collect()
}

/// The lines under line `at`, up to the first non-blank line indented no deeper than `at`.
fn under<'a>(lines: &[&'a str], at: usize) -> Vec<&'a str> {
    let base = indent(lines[at]);
    let mut out = Vec::new();
    for l in &lines[at + 1..] {
        if !blank(l) && indent(l) <= base {
            break;
        }
        out.push(*l);
    }
    out
}

/// The keys of the shallowest non-blank lines of a block.
fn child_keys(body: &[&str]) -> Vec<String> {
    let Some(base) = body.iter().filter(|l| !blank(l)).map(|l| indent(l)).min() else {
        return Vec::new();
    };
    body.iter()
        .filter(|l| !blank(l) && indent(l) == base)
        .map(|l| l.trim().split(':').next().unwrap_or("").to_string())
        .collect()
}

fn find(lines: &[&str], trimmed: &str) -> Option<usize> {
    lines.iter().position(|l| l.trim() == trimmed)
}

/// The text of every `run:` block or inline value, one entry each. A block ends at the first non-blank line indented
/// no deeper than its `run:` key (the key is at the column of `run`, after any `- `).
fn run_blocks(text: &str) -> Vec<String> {
    let lines: Vec<&str> = text.lines().collect();
    let mut out = Vec::new();
    for (i, l) in lines.iter().enumerate() {
        let t = l.trim_start();
        let t = t.strip_prefix("- ").unwrap_or(t);
        let Some(value) = t.strip_prefix("run:") else {
            continue;
        };
        let key_col = l.find("run:").unwrap_or(0);
        let mut body = value.trim().to_string();
        for next in &lines[i + 1..] {
            if !blank(next) && indent(next) <= key_col {
                break;
            }
            body.push('\n');
            body.push_str(next);
        }
        out.push(body);
    }
    out
}

/// `(names, problems)` of every `secrets` word inside a `${{ }}` expression: each must be `secrets.NAME`.
fn secret_refs(text: &str) -> (Vec<String>, Vec<String>) {
    let (mut names, mut bad) = (Vec::new(), Vec::new());
    let mut rest = text;
    while let Some(i) = rest.find("${{") {
        let after = &rest[i + 3..];
        let Some(j) = after.find("}}") else {
            bad.push("a `${{` is never closed".to_string());
            break;
        };
        let mut expr = &after[..j];
        while let Some(k) = expr.find("secrets") {
            let word_start = expr[..k]
                .chars()
                .next_back()
                .is_none_or(|c| !(c.is_alphanumeric() || c == '_'));
            let tail = &expr[k + "secrets".len()..];
            if word_start {
                match tail.strip_prefix('.') {
                    Some(r) => {
                        let name: String = r
                            .chars()
                            .take_while(|c| c.is_alphanumeric() || *c == '_')
                            .collect();
                        if name.is_empty() {
                            bad.push("`secrets.` with no name".to_string());
                        }
                        names.push(name);
                    }
                    None => bad.push("`secrets` used other than as `secrets.NAME`".to_string()),
                }
            }
            expr = tail;
        }
        rest = &after[j + 2..];
    }
    (names, bad)
}

// ---- the seven checks, each returns its problems ----

/// 1. One trigger, three inputs.
fn check_trigger(text: &str) -> Vec<String> {
    let lines = code(text);
    let mut bad = Vec::new();
    let Some(on) = lines.iter().position(|l| l.trim_end() == "on:") else {
        return vec!["no `on:` block".to_string()];
    };
    let body = under(&lines, on);
    let kids = child_keys(&body);
    if kids != ["workflow_dispatch"] {
        bad.push(format!("the triggers are {kids:?}"));
    }
    for f in [
        "schedule",
        "pull_request",
        "pull_request_target",
        "push",
        "workflow_run",
    ] {
        let present = lines.iter().any(|l| {
            let t = l.trim().trim_start_matches("- ");
            t.strip_prefix(f).is_some_and(|r| r.starts_with(':'))
        });
        if present {
            bad.push(format!("`{f}` is in the file"));
        }
    }
    let Some(wd) = find(&body, "workflow_dispatch:") else {
        bad.push("no `workflow_dispatch:` key".to_string());
        return bad;
    };
    let wd_body = under(&body, wd);
    let Some(inp) = find(&wd_body, "inputs:") else {
        bad.push("no `inputs:`".to_string());
        return bad;
    };
    let inputs = under(&wd_body, inp);
    let mut keys = child_keys(&inputs);
    keys.sort();
    if keys != ["dry_run", "folder", "source"] {
        bad.push(format!("the inputs are {keys:?}"));
    }
    let block = |name: &str| -> Vec<String> {
        find(&inputs, &format!("{name}:"))
            .map(|at| {
                under(&inputs, at)
                    .iter()
                    .map(|l| l.trim().to_string())
                    .collect()
            })
            .unwrap_or_default()
    };
    let source = block("source");
    if !source.iter().any(|l| l == "required: true") {
        bad.push("`source` is not required".to_string());
    }
    if source.iter().any(|l| l.starts_with("default:")) {
        bad.push("`source` has a default".to_string());
    }
    let folder_default = block("folder")
        .iter()
        .find_map(|l| l.strip_prefix("default:").map(|v| v.trim().to_string()));
    let unquoted = folder_default
        .as_deref()
        .map(|v| v.trim_matches(|c| c == '"' || c == '\'').to_string());
    if unquoted.as_deref() != Some(".") {
        bad.push(format!("`folder` default is {folder_default:?}"));
    }
    let dry = block("dry_run");
    if !dry.iter().any(|l| l == "type: boolean") || !dry.iter().any(|l| l == "default: false") {
        bad.push("`dry_run` is not a boolean that defaults to false".to_string());
    }
    bad
}

/// 2. The `secrets` context only as the 52 named ones, each once; no `toJSON(secrets` in any workflow.
fn check_secrets(text: &str, all: &[(String, String)]) -> Vec<String> {
    let (names, mut bad) = secret_refs(text);
    let allowed = allowed();
    for n in &names {
        if !allowed.contains(n) {
            bad.push(format!("secrets.{n} is not an allowed name"));
        }
    }
    for want in &allowed {
        let n = names.iter().filter(|x| *x == want).count();
        if n != 1 {
            bad.push(format!("secrets.{want} appears {n} times, not once"));
        }
    }
    for (file, t) in all {
        if t.to_lowercase().contains("tojson(secrets") {
            bad.push(format!("{file} has toJSON(secrets"));
        }
    }
    bad
}

/// 3. Environment, permissions, the main guard, timeout, concurrency.
fn check_settings(text: &str) -> Vec<String> {
    let lines = code(text);
    let trimmed: Vec<&str> = lines.iter().map(|l| l.trim()).collect();
    let mut bad = Vec::new();
    for want in [
        "environment: factory-ci-export",
        "if: github.ref == 'refs/heads/main'",
        "timeout-minutes: 10",
    ] {
        if !trimmed.contains(&want) {
            bad.push(format!("no line `{want}`"));
        }
    }
    let perms: Vec<usize> = lines
        .iter()
        .filter(|l| l.trim() == "permissions: {}")
        .map(|l| indent(l))
        .collect();
    if perms.len() != 2 || !perms.contains(&0) || perms.iter().all(|i| *i == 0) {
        bad.push(format!(
            "`permissions: {{}}` must sit at the top level and in the job, found at {perms:?}"
        ));
    }
    match lines.iter().position(|l| l.trim_end() == "concurrency:") {
        None => bad.push("no top-level `concurrency:`".to_string()),
        Some(at) => {
            let body: Vec<&str> = under(&lines, at).iter().map(|l| l.trim()).collect();
            for want in ["group: factory-ci-export", "cancel-in-progress: false"] {
                if !body.contains(&want) {
                    bad.push(format!("concurrency lacks `{want}`"));
                }
            }
        }
    }
    bad
}

/// 4. Words that must not appear anywhere in the file, comments included.
fn check_forbidden(text: &str) -> Vec<String> {
    [
        "upload-artifact",
        "actions/cache",
        "set -x",
        "github_step_summary",
        "/var/run/docker.sock",
    ]
    .iter()
    .filter(|w| text.contains(**w))
    .map(|w| format!("the file contains `{w}`"))
    .collect()
}

/// 5. Two steps; `secrets.` only in the second; the first runs the `export-secrets` check.
fn check_steps(text: &str) -> Vec<String> {
    let lines = code(text);
    let mut bad = Vec::new();
    let Some(at) = lines.iter().position(|l| l.trim() == "steps:") else {
        return vec!["no `steps:`".to_string()];
    };
    let body = under(&lines, at);
    let Some(base) = body.iter().filter(|l| !blank(l)).map(|l| indent(l)).min() else {
        return vec!["`steps:` is empty".to_string()];
    };
    let starts: Vec<usize> = body
        .iter()
        .enumerate()
        .filter(|(_, l)| indent(l) == base && l.trim_start().starts_with("- "))
        .map(|(i, _)| i)
        .collect();
    if starts.len() != 2 {
        bad.push(format!("{} steps, not 2", starts.len()));
        return bad;
    }
    let first = body[starts[0]..starts[1]].join("\n");
    let second = body[starts[1]..].join("\n");
    if first.contains("secrets.") {
        bad.push("the first step uses `secrets.`".to_string());
    }
    if !first.contains("export-secrets") {
        bad.push("the first step does not check for `export-secrets`".to_string());
    }
    let (all, _) = secret_refs(text);
    let (in_second, _) = secret_refs(&second);
    if all.len() != in_second.len() {
        bad.push("a `secrets.` reference sits outside the second step".to_string());
    }
    bad
}

/// 6. No `${{` inside a `run:` block.
fn check_run_blocks(text: &str) -> Vec<String> {
    let comment_free = code(text).join("\n");
    run_blocks(&comment_free)
        .iter()
        .filter(|b| b.contains("${{"))
        .map(|_| "a `run:` block holds `${{`".to_string())
        .collect()
}

/// 7. Every `uses:` is pinned to a 40-character SHA.
fn check_uses(text: &str) -> Vec<String> {
    let mut bad = Vec::new();
    for l in code(text) {
        let t = l.trim().trim_start_matches("- ");
        let Some(v) = t.strip_prefix("uses:") else {
            continue;
        };
        let v = v.split('#').next().unwrap_or("").trim();
        let pinned = v.rsplit_once('@').is_some_and(|(_, sha)| {
            sha.len() == 40 && sha.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        });
        if !pinned {
            bad.push(format!("`uses: {v}` is not pinned to a 40 character SHA"));
        }
    }
    bad
}

fn workflows() -> Vec<(String, String)> {
    let dir = root().join(".github/workflows");
    let mut out = Vec::new();
    for e in std::fs::read_dir(&dir).expect("the workflows directory") {
        let p = e.expect("a directory entry").path();
        if p.extension().is_some_and(|x| x == "yml" || x == "yaml") {
            let name = p.file_name().unwrap().to_string_lossy().to_string();
            out.push((name, std::fs::read_to_string(&p).expect("a workflow file")));
        }
    }
    out
}

fn export_text() -> String {
    read(FILE).to_lowercase()
}

fn none(what: &str, bad: Vec<String>) {
    assert!(bad.is_empty(), "{what}: {bad:#?}");
}

// ---- the tests on the real file (until T013 adds it) ----

#[test]
fn check_1_one_trigger_and_the_three_inputs() {
    none("trigger", check_trigger(&export_text()));
}

#[test]
fn check_2_the_secrets_context_is_the_52_named_secrets_each_once() {
    none("secrets", check_secrets(&export_text(), &workflows()));
}

#[test]
fn check_2_each_slot_is_one_named_env_entry_of_its_own_secret() {
    // `EXPORT_NN: ${{ secrets.EXPORT_NN }}`, the same NN on both sides; the two tokens likewise
    let text = export_text();
    let lines: Vec<String> = code(&text)
        .iter()
        .map(|l| l.split_whitespace().collect::<Vec<_>>().join(" "))
        .collect();
    let mut wanted: Vec<String> = TOKENS.iter().map(|s| s.to_string()).collect();
    wanted.extend((1..=50).map(|i| format!("export_{i:02}")));
    for n in wanted {
        let line = format!("{n}: ${{{{ secrets.{n} }}}}");
        assert_eq!(
            lines.iter().filter(|l| **l == line).count(),
            1,
            "no single line `{line}`"
        );
    }
}

#[test]
fn check_3_environment_permissions_guard_timeout_and_concurrency() {
    none("settings", check_settings(&export_text()));
}

#[test]
fn check_4_no_artifact_cache_trace_summary_or_docker_socket() {
    none("forbidden", check_forbidden(&export_text()));
}

#[test]
fn check_5_two_steps_and_secrets_only_in_the_second() {
    none("steps", check_steps(&export_text()));
}

#[test]
fn check_6_no_expression_inside_a_run_block() {
    let text = export_text();
    assert!(
        !run_blocks(&text).is_empty(),
        "the file has no `run:` block to check"
    );
    none("run blocks", check_run_blocks(&text));
}

#[test]
fn check_7_every_uses_is_pinned_to_a_sha() {
    none("uses", check_uses(&export_text()));
}

// ---- tests that hold today ----

#[test]
fn no_workflow_in_the_repository_has_tojson_of_the_secrets_context() {
    // SC-005: the public step header would list every secret name. The selftest writes its own pattern as `[s]ecrets`.
    let all = workflows();
    assert!(all.len() >= 5, "found {} workflows", all.len());
    for (name, t) in &all {
        assert!(
            !t.to_lowercase().contains("tojson(secrets"),
            "{name} has toJSON(secrets"
        );
    }
}

#[test]
fn the_secret_reference_reader_sees_only_dotted_names_inside_expressions() {
    // the reader the checks rely on, on text written here (not a mutation of the real file)
    let (names, bad) = secret_refs(
        "a: ${{ secrets.ONE_X }}\nb: ${{ inputs.x }}\nc: secrets.NOT_IN_AN_EXPRESSION\n",
    );
    assert_eq!(names, ["ONE_X"]);
    assert!(bad.is_empty());
    let (names, bad) = secret_refs(
        "a: ${{ toJSON(secrets) }}\nb: ${{ secrets['X'] }}\nc: ${{ secrets.Y_Z && secrets.W }}\n",
    );
    assert_eq!(names, ["Y_Z", "W"]);
    assert_eq!(bad.len(), 2);
    let (_, bad) = secret_refs("a: ${{ secrets.X");
    assert_eq!(bad.len(), 1);
}

#[test]
fn the_run_block_reader_ends_a_block_at_the_first_line_no_deeper_than_its_key() {
    let t = "steps:\n  - name: a\n    run: |\n      echo one\n      echo ${{ x }}\n    env:\n      Y: ${{ y }}\n  - run: echo inline\n  - name: b\n    run: echo ${{ z }}\n";
    let blocks = run_blocks(t);
    assert_eq!(blocks.len(), 3, "{blocks:?}");
    assert!(blocks[0].contains("echo one") && blocks[0].contains("${{ x }}"));
    assert!(
        !blocks[0].contains("${{ y }}"),
        "the block ran into env: {}",
        blocks[0]
    );
    assert!(blocks[1].contains("echo inline") && !blocks[1].contains("${{"));
    assert!(blocks[2].contains("${{ z }}"));
}

// ---- QA: the container flags (FR-033) and the image preflight (FR-035), read from the real file ----

/// The file without comments, line continuations joined and whitespace collapsed to single spaces.
fn flat() -> String {
    code(&read(FILE))
        .join("\n")
        .replace("\\\n", " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

#[test]
fn qa_the_container_runs_with_every_flag_of_fr_033() {
    let t = flat();
    for want in [
        "--user \"$(id -u):$(id -g)\"",
        "--cap-drop ALL",
        "--security-opt no-new-privileges",
        "--read-only",
        "--tmpfs /tmp:rw,size=256m",
        "--ulimit core=0",
        "--memory 1g",
        "--pids-limit 128",
        "--rm",
        "-i ",
    ] {
        assert!(t.contains(want), "the docker run lacks `{want}`");
    }
    for bad in [
        "--privileged",
        " -v ",
        "--volume",
        "--mount",
        "--network host",
        "--net=host",
        "--pid=host",
        "docker.sock",
    ] {
        assert!(!t.contains(bad), "the docker run has `{bad}`");
    }
}

#[test]
fn qa_only_named_variables_enter_the_container_and_never_a_slot() {
    let t = flat();
    let words: Vec<&str> = t.split(' ').collect();
    let mut named: Vec<String> = Vec::new();
    for (i, w) in words.iter().enumerate() {
        if *w == "-e" {
            named.push(words[i + 1].to_string());
        }
    }
    let mut want = vec![
        "HOME=/tmp",
        "BWS_ACCESS_TOKEN",
        "BWS_ACCESS_TOKEN_EXPORT",
        "FACTORY_CI_BWS_SERVER_URL",
        "FACTORY_CI_BWS_PROJECT",
        "FACTORY_CI_BWS_PROJECT_DOCKER",
        "GITHUB_REPOSITORY_OWNER",
    ];
    named.sort();
    want.sort();
    assert_eq!(named, want, "the `-e` list changed");
    assert!(!t.contains("--env-file") && !t.contains("GITHUB_TOKEN"));
}

#[test]
fn qa_the_preflight_pins_a_digest_and_the_export_step_runs_that_digest() {
    let t = flat();
    assert!(
        t.contains("runs-on: ubuntu-24.04"),
        "not the GitHub-hosted runner"
    );
    assert!(!t.contains("self-hosted"));
    assert!(t.contains("sha256:[0-9a-f]{64}"), "no 64 hex digest check");
    assert!(t.contains("docker run --rm \"$image\" help | grep -q export-secrets"));
    assert!(t.contains(
        "runner image has no export-secrets; wait for release 0.6.0 or clear RUNNER_IMAGE_DIGEST"
    ));
    assert!(t.contains("echo \"image=$image\" >> \"$GITHUB_OUTPUT\""));
    assert!(t.contains("RUNNER_IMAGE: ${{ steps.image.outputs.image }}"));
    assert!(t.contains("\"$RUNNER_IMAGE\" export-secrets"));
    // the second step never names the :latest tag: it runs the digest the first step checked
    let at = t.find("- name: export").expect("no export step");
    assert!(!t[at..].contains(":latest"), "step 2 runs a tag");
}
