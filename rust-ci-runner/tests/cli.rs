//! Built-binary tests, no real Docker. T012 (plan --check) and T038 (local run).
//! Feature 013: the watch list parser prints `entry N` and never list text; `GITHUB_REPOSITORY_OWNER` is
//! set, cleared or changed in the CHILD process by each test and the ambient value is never relied on
//! (the sandbox clears the environment); an empty list is refused; `secrets` and `allow_docker` need an id.

mod common;
use common::*;
use std::os::unix::fs::PermissionsExt;

const OWNER_VAR: &str = "GITHUB_REPOSITORY_OWNER";

fn run_ok(sb: &Sandbox, args: &[&str]) -> std::process::Output {
    sb.cmd(args).output().unwrap()
}

// ---- T012: plan --repos FILE --check (FR-004, FR-005, FR-029; AS 9.3) ----

#[test]
fn check_accepts_a_valid_list_without_token_or_network() {
    let sb = Sandbox::new();
    let f = sb.write(
        "list.toml",
        "[[watch]]\nrepo = \"o/r\"\nbranches = [\"main\"]\n",
    );
    let mut c = sb.cmd(&["plan", "--repos", dir_str(&f), "--check"]);
    c.env("GITHUB_API_URL", "http://127.0.0.1:1");
    let o = c.output().unwrap();
    assert!(o.status.success(), "{}", out_text(&o));
    assert_eq!(stdout(&o), "1 entries ok\n");
    assert!(sb.calls().is_empty());
}

#[test]
fn check_refuses_an_empty_list() {
    // 013, FR-006: zero entries is an error, for a comment-only file too
    let sb = Sandbox::new();
    for text in ["", "# only a comment\n"] {
        let f = sb.write("list.toml", text);
        let o = run_ok(&sb, &["plan", "--repos", dir_str(&f), "--check"]);
        assert_eq!(o.status.code(), Some(1), "{text:?}");
        assert_eq!(stderr(&o), "file: no entries\n");
        assert_eq!(stdout(&o), "");
    }
}

#[test]
fn check_names_every_problem_by_number_and_exits_1() {
    let sb = Sandbox::new();
    let bad = "[[watch]]\nrepo = \"a/b/c\"\n[[watch]]\nrepo = \"x/y\"\nsecrets = [\"GITHUB_X\"]\nunknown = 1\n";
    let f = sb.write("bad.toml", bad);
    let o = run_ok(&sb, &["plan", "--repos", dir_str(&f), "--check"]);
    assert_eq!(o.status.code(), Some(1));
    let e = stderr(&o);
    for want in [
        "entry 1: repo is not owner/name",
        "entry 2: unknown key",
        "entry 2: secret is reserved or malformed",
        "entry 2: id is required with allow_docker or secrets",
    ] {
        assert!(e.lines().any(|l| l == want), "stderr lacks {want}: {e}");
    }
    for leak in ["a/b/c", "x/y", "GITHUB_X", "unknown = 1"] {
        assert!(!e.contains(leak), "stderr leaks {leak}: {e}");
    }
}

#[test]
fn check_fails_on_a_missing_file() {
    let sb = Sandbox::new();
    let o = run_ok(
        &sb,
        &["plan", "--repos", "/nonexistent/list.toml", "--check"],
    );
    assert_eq!(o.status.code(), Some(1));
    assert!(!stderr(&o).is_empty());
}

#[test]
fn check_with_a_partial_log_environment_names_the_missing_variables() {
    // FR-029
    let sb = Sandbox::new();
    let f = sb.write("list.toml", "[[watch]]\nrepo = \"o/r\"\n");
    let mut c = sb.cmd(&["plan", "--repos", dir_str(&f), "--check"]);
    c.env("FACTORY_CI_LOG_URL", "http://127.0.0.1:1");
    let o = c.output().unwrap();
    assert_eq!(o.status.code(), Some(1));
    let e = stderr(&o);
    assert!(
        e.contains("FACTORY_CI_LOG_USER") && e.contains("FACTORY_CI_LOG_TOKEN"),
        "{e}"
    );
    assert!(!e.contains("127.0.0.1"), "the URL must not be echoed: {e}");
}

#[test]
fn check_with_a_complete_log_environment_passes() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", "[[watch]]\nrepo = \"o/r\"\n");
    let mut c = sb.cmd(&["plan", "--repos", dir_str(&f), "--check"]);
    log_env(&mut c, "http://127.0.0.1:1");
    assert!(c.output().unwrap().status.success());
}

// ---- T038: local `run` with a stub docker first on PATH (FR-025; AS 8.1 to 8.3) ----

fn local(sb: &Sandbox, toml: &str, extra: &[&str]) -> std::process::Output {
    let d = sb.dir.join("proj");
    std::fs::create_dir_all(&d).unwrap();
    std::fs::write(d.join(".factory-ci.toml"), toml).unwrap();
    let mut args = vec!["run", "--dir", dir_str(&d)];
    args.extend_from_slice(extra);
    sb.cmd(&args).output().unwrap()
}

#[test]
fn run_exits_0_when_every_step_succeeds() {
    // AS 8.1
    let sb = Sandbox::new();
    let o = local(
        &sb,
        &pipeline(&[("a", ""), ("b", "depends_on = [\"a\"]")]),
        &[],
    );
    assert!(o.status.success(), "{}", out_text(&o));
    assert!(sb.step_runs().len() >= 2);
}

#[test]
fn run_exits_non_zero_when_a_step_fails() {
    // AS 8.1
    let sb = Sandbox::new();
    let mut c = sb.cmd(&[]);
    let d = sb.dir.join("proj");
    std::fs::create_dir_all(&d).unwrap();
    std::fs::write(
        d.join(".factory-ci.toml"),
        pipeline(&[("ok", ""), ("bad", "")]),
    )
    .unwrap();
    c.args(["run", "--dir", dir_str(&d)])
        .env("STUB_FAIL", "-bad");
    let o = c.output().unwrap();
    assert!(!o.status.success(), "{}", out_text(&o));
    assert!(out_text(&o).contains("bad"));
}

#[test]
fn run_with_a_missing_secret_stops_before_any_engine_call_and_names_it() {
    // AS 8.2
    let sb = Sandbox::new();
    let toml = pipeline(&[("deploy", "secrets = [\"MISSING_TOKEN\"]")]);
    let o = local(&sb, &toml, &[]);
    assert!(!o.status.success());
    assert!(out_text(&o).contains("MISSING_TOKEN"), "{}", out_text(&o));
    assert!(sb.calls().is_empty(), "engine was called: {:?}", sb.calls());
}

#[test]
fn run_passes_a_listed_secret_by_name_only() {
    let sb = Sandbox::new();
    let d = sb.dir.join("proj");
    std::fs::create_dir_all(&d).unwrap();
    std::fs::write(
        d.join(".factory-ci.toml"),
        pipeline(&[("deploy", "secrets = [\"NPM_TOKEN\"]")]),
    )
    .unwrap();
    let mut c = sb.cmd(&["run", "--dir", dir_str(&d)]);
    c.env("NPM_TOKEN", "npm-value-9999");
    let o = c.output().unwrap();
    assert!(o.status.success(), "{}", out_text(&o));
    let runs = sb.step_runs();
    assert!(runs
        .iter()
        .all(|r| !r.join("\n").contains("npm-value-9999")));
    assert!(runs.iter().any(|r| r.iter().any(|a| a == "NPM_TOKEN")));
}

#[test]
fn run_with_a_step_name_runs_only_that_step_and_its_dependencies() {
    // AS 8.3
    let sb = Sandbox::new();
    let toml = pipeline(&[("a", ""), ("b", "depends_on = [\"a\"]"), ("c", "")]);
    let o = local(&sb, &toml, &["b"]);
    assert!(o.status.success(), "{}", out_text(&o));
    let names: Vec<String> = sb
        .step_runs()
        .iter()
        .flat_map(|r| r.iter().filter(|a| a.starts_with("factory-ci-")).cloned())
        .collect();
    assert!(names.iter().any(|n| n.ends_with("-a")), "{names:?}");
    assert!(names.iter().any(|n| n.ends_with("-b")), "{names:?}");
    assert!(!names.iter().any(|n| n.ends_with("-c")), "{names:?}");
}

#[test]
fn run_needs_no_token_and_makes_no_network_call() {
    // FR-025, FR-046: empty environment, no GITHUB_API_URL, nothing listens.
    let sb = Sandbox::new();
    let o = local(&sb, &pipeline(&[("a", "")]), &[]);
    assert!(o.status.success(), "{}", out_text(&o));
}

// ---- T068: an allow_docker entry without FACTORY_CI_TOKEN_DOCKER (FR-047, R3) ----

#[test]
fn a_docker_entry_without_the_docker_token_is_a_problem_and_never_uses_the_plain_token() {
    let sb = Sandbox::new();
    // Only the docker entry: the fake answers `{}`, so any plain-token fallback shows up as a request.
    let list = "[[watch]]\nrepo = \"o/d\"\nid = 5\nallow_docker = true\n";
    let f = sb.write("list.toml", list);
    let out = sb.dir.join("cand.json");
    let fake = Fake::start();
    let mut c = sb.cmd(&["plan", "--repos", dir_str(&f), "--rows-out", dir_str(&out)]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env(OWNER_VAR, "o")
        .env("GITHUB_API_URL", &fake.url);
    let o = c.output().unwrap();
    assert!(o.status.success(), "{}", out_text(&o));
    let cand: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&out).unwrap()).unwrap();
    let problems = cand["problems"].to_string();
    assert!(
        problems.contains("entry 1: FACTORY_CI_TOKEN_DOCKER is not set")
            && !problems.contains("o/d"),
        "{problems}"
    );
    assert!(cand["rows"].as_array().unwrap().is_empty());
    let urls: Vec<String> = fake.requests().iter().map(|r| r.url.clone()).collect();
    assert!(
        urls.is_empty(),
        "the plain token was used for the docker entry: {urls:?}"
    );
}

#[test]
fn phase_c_drops_a_docker_row_without_the_docker_token_and_keeps_the_plain_row() {
    // FR-047, T082: a candidates file with a docker row, no FACTORY_CI_TOKEN_DOCKER.
    let sb = Sandbox::new();
    let row = |repo: &str, docker: bool, entry: u32| {
        serde_json::json!({
            "repo": repo, "repo_id": "1", "sha": "0123456789abcdef0123456789abcdef01234567",
            "branch": "main", "project": "", "context": "factory-ci", "prev_sha": "", "allow_docker": docker,
            "fail_closed": false, "retry": false, "secrets_ok": false, "secrets": "", "run_id": "", "n": 0,
            "entry": entry
        })
    };
    let cand = serde_json::json!({
        "rows": [row("o/d", true, 1), row("o/p", false, 2)], "unchanged": [], "invalid": [],
        "problems": [], "unchecked": [], "checked": 2
    });
    let input = sb.write("cand.json", &cand.to_string());
    let (rows, summary) = (sb.dir.join("rows.json"), sb.dir.join("summary.md"));
    let fake = Fake::start();
    let mut c = sb.cmd(&[
        "plan",
        "--rows-in",
        dir_str(&input),
        "--rows-out",
        dir_str(&rows),
        "--summary",
        dir_str(&summary),
    ]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env("GITHUB_API_URL", &fake.url);
    let o = c.output().unwrap();
    assert!(o.status.success(), "{}", out_text(&o));
    let out: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&rows).unwrap()).unwrap();
    let repos: Vec<&str> = out
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["repo"].as_str().unwrap())
        .collect();
    assert_eq!(repos, ["o/p"]);
    let text = std::fs::read_to_string(&summary).unwrap();
    assert!(
        text.contains("entry 1: FACTORY_CI_TOKEN_DOCKER is not set") && !text.contains("o/d"),
        "{text}"
    );
    let urls: Vec<String> = fake.requests().iter().map(|r| r.url.clone()).collect();
    assert!(urls.iter().any(|u| u.contains("o/p")), "{urls:?}");
    assert!(urls.iter().all(|u| !u.contains("o/d")), "{urls:?}");
}

#[test]
fn phase_c_posts_nothing_for_docker_unchanged_and_invalid_entries_without_the_docker_token() {
    // FR-047, A27, T087: Docker entries in `unchanged` and `invalid` are dropped, the plain repo's are posted.
    let sb = Sandbox::new();
    let sha = "0123456789abcdef0123456789abcdef01234567";
    let status = |repo: &str, state: &str, docker: bool, entry: u32| {
        serde_json::json!({
            "repo": repo, "sha": sha, "context": "factory-ci", "state": state, "description": "x", "docker": docker, "entry": entry
        })
    };
    let cand = serde_json::json!({
        "rows": [],
        "unchanged": [status("o/d", "success", true, 1), status("o/p", "success", false, 2)],
        "invalid": [status("o/d", "error", true, 1), status("o/p", "error", false, 2)],
        "problems": [], "unchecked": [], "checked": 2
    });
    let input = sb.write("cand.json", &cand.to_string());
    let (rows, summary) = (sb.dir.join("rows.json"), sb.dir.join("summary.md"));
    let fake = Fake::start();
    let mut c = sb.cmd(&[
        "plan",
        "--rows-in",
        dir_str(&input),
        "--rows-out",
        dir_str(&rows),
        "--summary",
        dir_str(&summary),
    ]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env("GITHUB_API_URL", &fake.url);
    let o = c.output().unwrap();
    assert!(o.status.success(), "{}", out_text(&o));
    let urls: Vec<String> = fake.requests().iter().map(|r| r.url.clone()).collect();
    assert_eq!(
        urls.iter().filter(|u| u.contains("o/p")).count(),
        2,
        "{urls:?}"
    );
    assert!(urls.iter().all(|u| !u.contains("o/d")), "{urls:?}");
}

// ---- 013 T008 (CLI half): stdin, `--owner`, the owner rule, zero entries, `B_PRIVATE`, hostile lists ----
// FEATURE 011 IS BOUND BY THESE TESTS (and by `src/plan_hostile_tests.rs`): no list text, repo, owner,
// branch, glob, secret name, id, unknown key or provider value reaches stdout, stderr, a summary, the
// problem and unchecked fields of the candidates, or a status text. The candidates and the rows hold repo
// names on purpose: the jobs need them, and they are private files.

const ENTRY: &str = "[[watch]]\nrepo = \"o/r\"\n";

/// A valid list of exactly `len` bytes: comment padding, then one entry.
fn exact(len: usize) -> String {
    let pad = len - ENTRY.len();
    let text = format!("{}\n{ENTRY}", "#".repeat(pad - 1));
    assert_eq!(text.len(), len);
    text
}

fn check_stdin(sb: &Sandbox, args: &[&str], input: &[u8]) -> std::process::Output {
    let mut a = vec!["plan", "--repos", "-", "--check"];
    a.extend_from_slice(args);
    with_stdin(sb.cmd(&a), input)
}

#[test]
fn check_reads_a_valid_list_from_stdin() {
    let sb = Sandbox::new();
    let two = "[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"o/b\"\n";
    let o = check_stdin(&sb, &[], two.as_bytes());
    assert!(o.status.success(), "{}", out_text(&o));
    assert_eq!(stdout(&o), "2 entries ok\n");
    assert_eq!(stderr(&o), "");
    assert!(sb.calls().is_empty());
}

#[test]
fn check_from_stdin_refuses_an_invalid_empty_or_zero_entry_list() {
    let sb = Sandbox::new();
    let o = check_stdin(&sb, &[], b"[[watch]]\nrepo = \"nope\"\n");
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        stderr(&o),
        "entry 1: repo is not owner/name\nfile: no usable entries\n"
    );
    assert_eq!(stdout(&o), "");
    for text in [&b""[..], b"# nothing\n", b"\n"] {
        let o = check_stdin(&sb, &[], text);
        assert_eq!(o.status.code(), Some(1), "{text:?}");
        assert_eq!(stderr(&o), "file: no entries\n", "{text:?}");
    }
}

#[test]
fn stdin_of_65_536_bytes_passes_and_65_537_is_refused() {
    let sb = Sandbox::new();
    let o = check_stdin(&sb, &[], exact(65_536).as_bytes());
    assert!(o.status.success(), "{}", out_text(&o));
    assert_eq!(stdout(&o), "1 entries ok\n");
    let o = check_stdin(&sb, &[], exact(65_537).as_bytes());
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(stderr(&o), "file: larger than 64 KB\n");
}

#[test]
fn a_huge_stdin_is_cut_at_the_cap_and_does_not_hang() {
    // the runner reads at most 64 KiB + 1 byte, then refuses
    let sb = Sandbox::new();
    let big = vec![b'#'; 8 * 1024 * 1024];
    let o = check_stdin(&sb, &[], &big);
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(stderr(&o), "file: larger than 64 KB\n");
}

#[test]
fn stdin_that_is_not_utf8_is_refused_without_echo() {
    let sb = Sandbox::new();
    let o = check_stdin(&sb, &[], &[b'#', 0xff, 0xfe, b'\n']);
    assert_eq!(o.status.code(), Some(1));
    assert!(!stderr(&o).is_empty() && !stderr(&o).contains('\u{fffd}'));
}

#[test]
fn repos_dash_is_only_for_check() {
    let sb = Sandbox::new();
    let out = sb.dir.join("cand.json");
    let fake = Fake::start();
    let mut c = sb.cmd(&["plan", "--repos", "-", "--rows-out", dir_str(&out)]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env(OWNER_VAR, "o")
        .env("GITHUB_API_URL", &fake.url);
    let o = with_stdin(c, ENTRY.as_bytes());
    assert_eq!(o.status.code(), Some(1));
    assert!(stderr(&o).starts_with("usage:"), "{}", stderr(&o));
    assert!(!out.exists());
    assert!(fake.requests().is_empty());
}

#[test]
fn check_with_owner_applies_the_owner_rule_and_only_then() {
    let sb = Sandbox::new();
    let f = sb.write(
        "list.toml",
        "[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"x/b\"\n",
    );
    let l = dir_str(&f);
    let o = run_ok(&sb, &["plan", "--repos", l, "--check", "--owner", "o"]);
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        stderr(&o),
        "entry 2: repo owner differs from the repository owner\n"
    );
    let o = run_ok(&sb, &["plan", "--repos", l, "--check", "--owner", "O"]);
    assert_eq!(o.status.code(), Some(1), "case folds, x/b still differs");
    let g = sb.write("one.toml", ENTRY);
    for owner in ["o", "O"] {
        let o = run_ok(
            &sb,
            &["plan", "--repos", dir_str(&g), "--check", "--owner", owner],
        );
        assert!(o.status.success(), "{owner}: {}", out_text(&o));
        assert_eq!(stdout(&o), "1 entries ok\n");
    }
    let o = run_ok(
        &sb,
        &["plan", "--repos", dir_str(&g), "--check", "--owner", ""],
    );
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(stderr(&o), "file: repository owner is not known\n");
    // stdin takes `--owner` too
    let o = check_stdin(&sb, &["--owner", "z"], ENTRY.as_bytes());
    assert_eq!(
        stderr(&o),
        "entry 1: repo owner differs from the repository owner\nfile: no usable entries\n"
    );
}

#[test]
fn check_never_reads_the_ambient_owner_variable() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", ENTRY);
    let l = dir_str(&f);
    // a different value in the child, no `--owner`: the rule does not run
    let mut c = sb.cmd(&["plan", "--repos", l, "--check"]);
    c.env(OWNER_VAR, "somebody-else");
    assert!(c.output().unwrap().status.success());
    // the matching value in the child and `--owner z`: only the flag counts
    let mut c = sb.cmd(&["plan", "--repos", l, "--check", "--owner", "z"]);
    c.env(OWNER_VAR, "o");
    let o = c.output().unwrap();
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        stderr(&o),
        "entry 1: repo owner differs from the repository owner\nfile: no usable entries\n"
    );
}

// -- phase A: the owner is read once from the child's environment --

fn phase_a(
    sb: &Sandbox,
    list: &std::path::Path,
    api: &str,
    owner: Option<&str>,
) -> (std::process::Output, std::path::PathBuf) {
    let out = sb.dir.join("cand.json");
    let _ = std::fs::remove_file(&out);
    let mut c = sb.cmd(&[
        "plan",
        "--repos",
        dir_str(list),
        "--rows-out",
        dir_str(&out),
    ]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env("GITHUB_API_URL", api);
    if let Some(o) = owner {
        c.env(OWNER_VAR, o);
    }
    (c.output().unwrap(), out)
}

#[test]
fn phase_a_refuses_an_unknown_or_empty_owner_before_any_request() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", ENTRY);
    for owner in [None, Some("")] {
        let gh = Gh::start(1, false);
        let (o, out) = phase_a(&sb, &f, &gh.url, owner);
        assert_eq!(o.status.code(), Some(1), "{owner:?}: {}", out_text(&o));
        assert_eq!(
            stderr(&o),
            "file: repository owner is not known\n",
            "{owner:?}"
        );
        assert!(!out.exists(), "{owner:?}: no candidates file");
        assert!(gh.requests().is_empty(), "{owner:?}");
    }
}

#[test]
fn phase_a_refuses_a_different_owner_and_accepts_the_fixture_owner_in_any_case() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", ENTRY);
    let gh = Gh::start(1, false);
    let (o, out) = phase_a(&sb, &f, &gh.url, Some("somebody-else"));
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        stderr(&o),
        "entry 1: repo owner differs from the repository owner\nfile: no usable entries\n"
    );
    assert!(!out.exists() && gh.requests().is_empty());
    for owner in ["o", "O"] {
        let (o, out) = phase_a(&sb, &f, &gh.url, Some(owner));
        assert!(o.status.success(), "{owner}: {}", out_text(&o));
        assert!(out.exists(), "{owner}");
    }
}

#[test]
fn phase_a_with_zero_entries_exits_1_and_writes_no_candidates() {
    let sb = Sandbox::new();
    let gh = Gh::start(1, false);
    for text in ["", "# comment only\n"] {
        let f = sb.write("list.toml", text);
        let (o, out) = phase_a(&sb, &f, &gh.url, Some("o"));
        assert_eq!(o.status.code(), Some(1), "{text:?}");
        assert_eq!(stderr(&o), "file: no entries\n");
        assert!(!out.exists());
    }
    assert!(gh.requests().is_empty());
}

#[test]
fn phase_a_prints_entry_n_for_a_list_problem_and_no_repo() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", "[[watch]]\nrepo = \"o/a\"\nbogus = 1\n");
    let gh = Gh::start(1, false);
    let (o, out) = phase_a(&sb, &f, &gh.url, Some("o"));
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        stderr(&o),
        "entry 1: unknown key\nfile: no usable entries\n"
    );
    assert!(!out.exists());
}

// -- B_PRIVATE: private only when it equals `true` --

#[test]
fn b_private_is_true_only_for_the_exact_value_true() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", ENTRY);
    // the runner repo is public: a private watched repo must fail closed unless B_PRIVATE is `true`
    for (value, fails_closed) in [
        (None, true),
        (Some(""), true),
        (Some("false"), true),
        (Some("garbage"), true),
        (Some("TRUE"), true),
        (Some(" true"), true),
        (Some("true"), false),
    ] {
        let gh = Gh::start(1, true);
        let out = sb.dir.join("cand.json");
        let _ = std::fs::remove_file(&out);
        let mut c = sb.cmd(&["plan", "--repos", dir_str(&f), "--rows-out", dir_str(&out)]);
        c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
            .env(OWNER_VAR, "o")
            .env("GITHUB_API_URL", &gh.url);
        if let Some(v) = value {
            c.env("B_PRIVATE", v);
        }
        let o = c.output().unwrap();
        assert!(o.status.success(), "{value:?}: {}", out_text(&o));
        let cand: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&out).unwrap()).unwrap();
        let rows = cand["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 1, "{value:?}: {}", cand["problems"]);
        assert_eq!(rows[0]["fail_closed"], fails_closed, "B_PRIVATE={value:?}");
    }
}

#[test]
fn a_public_repo_is_never_fail_closed() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", ENTRY);
    let gh = Gh::start(1, false);
    let out = sb.dir.join("cand.json");
    let mut c = sb.cmd(&["plan", "--repos", dir_str(&f), "--rows-out", dir_str(&out)]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env(OWNER_VAR, "o")
        .env("GITHUB_API_URL", &gh.url);
    assert!(c.output().unwrap().status.success());
    let cand: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&out).unwrap()).unwrap();
    assert_eq!(cand["rows"][0]["fail_closed"], false);
}

// -- hostile lists --

const OWN: &str = "SECRETMARK-OWN";

fn marker_free(text: &str) {
    for needle in ["SECRETMARK", "424242", "313131", "424243"] {
        assert!(!text.contains(needle), "{needle} in {text}");
    }
}

/// Each entry wrong in its own way, plus a provider marker and an `allow_docker` entry.
fn hostile_invalid() -> String {
    format!(
        "[[watch]]\nrepo = \"{OWN}/SECRETMARK_R1\"\nid = 424242\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R2\"\nbranches = [\"SECRETMARK_GLOB x\"]\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R3\"\nid = 424243\nsecrets = [\"SECRETMARK_NAME-\"]\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R4\"\nSECRETMARK_KEY = 1\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R5\"\nprovider = \"SECRETMARK_PROV\"\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R6\"\nid = \"SECRETMARK_ID\"\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R7\"\nid = 424242\nallow_docker = true\n"
    )
}

fn hostile_valid() -> String {
    format!(
        "[[watch]]\nrepo = \"{OWN}/SECRETMARK_R1\"\nid = 424242\nbranches = [\"main\", \"SECRETMARK_B*\"]\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R2\"\nid = 424242\nsecrets = [\"SECRETMARK_NAME\"]\nsecret_branches = [\"SECRETMARK_SB\"]\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R3\"\nid = 424242\nallow_docker = true\n\n\
         [[watch]]\nrepo = \"{OWN}/SECRETMARK_R4\"\nid = 313131\n"
    )
}

const EXPECTED_INVALID: [&str; 5] = [
    "entry 2: malformed glob (unsupported character)",
    "entry 3: secret is reserved or malformed",
    "entry 4: unknown key",
    "entry 5: unsupported provider",
    "entry 6: id is not a number",
];

#[test]
fn hostile_check_prints_numbers_only_from_a_file_and_from_stdin() {
    let sb = Sandbox::new();
    let f = sb.write("hostile.toml", &hostile_invalid());
    let o = run_ok(&sb, &["plan", "--repos", dir_str(&f), "--check"]);
    assert_eq!(o.status.code(), Some(1));
    let e = stderr(&o);
    for want in EXPECTED_INVALID {
        assert!(e.lines().any(|l| l == want), "{want}: {e}");
    }
    marker_free(&format!("{}{e}", stdout(&o)));
    let o = check_stdin(
        &sb,
        &["--owner", "SECRETMARK-OTHER"],
        hostile_invalid().as_bytes(),
    );
    assert_eq!(o.status.code(), Some(1));
    marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
    // a valid hostile list with a wrong owner: numbers only
    let v = sb.write("valid.toml", &hostile_valid());
    let o = run_ok(
        &sb,
        &[
            "plan",
            "--repos",
            dir_str(&v),
            "--check",
            "--owner",
            "somebody",
        ],
    );
    assert_eq!(o.status.code(), Some(1));
    marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
    let o = run_ok(
        &sb,
        &["plan", "--repos", dir_str(&v), "--check", "--owner", OWN],
    );
    assert!(o.status.success(), "{}", out_text(&o));
    assert_eq!(stdout(&o), "4 entries ok\n");
}

#[test]
fn hostile_phase_a_refuses_the_invalid_list_for_every_owner_value() {
    // 013 T036: with the right owner the valid entries (1 and 7) are planned and the five bad ones are
    // numbered problems; with a missing or wrong owner no entry is usable, so nothing is planned
    let sb = Sandbox::new();
    let f = sb.write("hostile.toml", &hostile_invalid());
    for owner in [None, Some("somebody-else"), Some("")] {
        let gh = Gh::start(424_242, false);
        let (o, out) = phase_a(&sb, &f, &gh.url, owner);
        assert_eq!(o.status.code(), Some(1), "{owner:?}");
        marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
        assert!(!out.exists(), "{owner:?}");
        assert!(gh.requests().is_empty(), "{owner:?}");
    }
    let gh = Gh::start(424_242, false);
    let (o, out) = phase_a(&sb, &f, &gh.url, Some(OWN));
    assert!(o.status.success(), "{}", out_text(&o));
    marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
    let cand: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&out).unwrap()).unwrap();
    let problems: Vec<String> = cand["problems"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p.as_str().unwrap().to_string())
        .collect();
    for want in EXPECTED_INVALID {
        assert!(problems.iter().any(|p| p == want), "{want}: {problems:?}");
    }
    marker_free(&format!("{problems:?}{}", cand["unchecked"]));
}

#[test]
fn hostile_phase_a_and_c_print_no_marker_in_any_public_text() {
    let sb = Sandbox::new();
    let f = sb.write("hostile.toml", &hostile_valid());
    let gh = Gh::start(424_242, false);
    let (o, cand_path) = phase_a(&sb, &f, &gh.url, Some(OWN));
    assert!(o.status.success(), "{}", out_text(&o));
    marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
    let cand: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&cand_path).unwrap()).unwrap();
    // the docker entry has no docker token, the last entry has the wrong id
    let problems: Vec<String> = cand["problems"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p.as_str().unwrap().to_string())
        .collect();
    for want in [
        "entry 3: FACTORY_CI_TOKEN_DOCKER is not set",
        "entry 4: id differs from the list",
    ] {
        assert!(problems.iter().any(|p| p == want), "{want}: {problems:?}");
    }
    marker_free(&format!("{problems:?}{}", cand["unchecked"]));
    // phase C over those candidates
    let (rows, summary) = (sb.dir.join("rows.json"), sb.dir.join("summary.md"));
    let mut c = sb.cmd(&[
        "plan",
        "--rows-in",
        dir_str(&cand_path),
        "--rows-out",
        dir_str(&rows),
        "--summary",
        dir_str(&summary),
    ]);
    c.env("FACTORY_CI_TOKEN", JOB_TOKEN)
        .env(OWNER_VAR, OWN)
        .env("GITHUB_API_URL", &gh.url);
    let o = c.output().unwrap();
    assert!(o.status.success(), "{}", out_text(&o));
    marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
    let text = std::fs::read_to_string(&summary).unwrap();
    marker_free(&text);
    assert!(text.contains("- item 0"), "{text}");
    for s in gh.statuses() {
        marker_free(&format!(
            "{}{}{}",
            s["description"], s["context"], s["state"]
        ));
    }
}

#[test]
fn hostile_ci_prints_only_the_fixed_lines() {
    // file source, `--entry`: the unlisted line; the store source cannot be reached from the binary
    // (its `bws` path is fixed), so the unit test `list_store` covers it
    let sb = Sandbox::new();
    let work = sb.dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let f = sb.write("hostile.toml", &hostile_invalid());
    for entry in ["1", "2", "8", "0", "x"] {
        let o = run_ok(
            &sb,
            &[
                "ci",
                "--repos",
                dir_str(&f),
                "--entry",
                entry,
                "--ref",
                "main",
                "--work",
                dir_str(&work),
            ],
        );
        assert_eq!(o.status.code(), Some(1), "{entry}");
        marker_free(&format!("{}{}", stdout(&o), stderr(&o)));
        assert!(
            stderr(&o).lines().all(|l| l.starts_with("[runner] ")),
            "{}",
            stderr(&o)
        );
    }
}

#[test]
fn ci_without_a_token_or_a_repos_file_prints_the_unlisted_line() {
    // the release smoke: no `--repos`, no mount, no token
    let sb = Sandbox::new();
    let work = sb.dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let o = run_ok(
        &sb,
        &[
            "ci",
            "--repo",
            "x/y",
            "--ref",
            "main",
            "--work",
            dir_str(&work),
        ],
    );
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(
        stderr(&o),
        "[runner] repository or ref not in the watch list\n"
    );
    assert_eq!(stdout(&o), "");
}

#[test]
fn usage_text_names_the_new_flags() {
    let sb = Sandbox::new();
    let o = run_ok(&sb, &["help"]);
    let u = stdout(&o);
    for want in ["--owner", "--entry", "--repos FILE|-"] {
        assert!(u.contains(want), "usage lacks {want}: {u}");
    }
}

#[test]
fn a_corrupted_candidates_file_prints_only_the_fixed_line() {
    let sb = Sandbox::new();
    // serde would echo the unexpected character of this text
    let cand = sb.write("cand.json", "{\"rows\": SECRETMARK-BAD");
    let (rows, summary) = (sb.dir.join("rows.json"), sb.dir.join("summary.md"));
    let o = sb
        .cmd(&[
            "plan",
            "--rows-in",
            dir_str(&cand),
            "--rows-out",
            dir_str(&rows),
            "--summary",
            dir_str(&summary),
        ])
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(stderr(&o), "bad candidates file\n");
    assert_eq!(stdout(&o), "");
    assert!(!rows.exists());
}

// ---- 013 T036: one bad entry never takes the tick down ----

const GOOD_BAD_GOOD: &str =
    "[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"o/b\"\nzzz = 1\n[[watch]]\nrepo = \"o/c\"\n";

#[test]
fn check_reports_a_bad_entry_between_good_ones_and_exits_1() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", GOOD_BAD_GOOD);
    let o = run_ok(&sb, &["plan", "--repos", dir_str(&f), "--check"]);
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(stderr(&o), "entry 2: unknown key\n");
    assert_eq!(stdout(&o), "2 entries ok, 1 skipped\n");
}

#[test]
fn phase_a_plans_the_good_entries_and_reports_the_bad_one_as_a_problem() {
    let sb = Sandbox::new();
    let f = sb.write("list.toml", GOOD_BAD_GOOD);
    let gh = Gh::start(1, false);
    let (o, out) = phase_a(&sb, &f, &gh.url, Some("o"));
    assert!(o.status.success(), "{}", out_text(&o));
    let cand: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&out).unwrap()).unwrap();
    let problems = cand["problems"].to_string();
    assert!(problems.contains("entry 2: unknown key"), "{problems}");
    assert!(!problems.contains("o/b"), "{problems}");
    assert!(
        !gh.requests().is_empty(),
        "the good entries were still looked up"
    );
}

// ---- 013 T036: a broken folder file never spoils a sibling folder ----

#[test]
fn a_broken_pipeline_file_fails_only_its_own_folder() {
    let sb = Sandbox::new();
    let root = sb.dir.join("repo");
    for (name, text) in [
        (".", pipeline(&[("root", "")])),
        ("good", pipeline(&[("build", "")])),
        ("bad", "[steps.x\nimage = ".to_string()),
    ] {
        let d = if name == "." {
            root.clone()
        } else {
            root.join(name)
        };
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(".factory-ci.toml"), text).unwrap();
    }
    let run = |folder: &str| {
        sb.cmd(&["run", "--dir", dir_str(&root.join(folder))])
            .output()
            .unwrap()
    };
    // the broken folder fails with its own error and starts no container
    let o = run("bad");
    assert_eq!(o.status.code(), Some(1), "{}", out_text(&o));
    assert!(!stderr(&o).is_empty() && stdout(&o).is_empty());
    assert!(sb.calls().is_empty(), "{:?}", sb.calls());
    // the siblings run although the broken file is unreadable and sits next to them
    let bad = root.join("bad/.factory-ci.toml");
    std::fs::set_permissions(&bad, std::fs::Permissions::from_mode(0o000)).unwrap();
    for folder in [".", "good"] {
        let o = run(folder);
        assert!(o.status.success(), "{folder}: {}", out_text(&o));
    }
    std::fs::set_permissions(&bad, std::fs::Permissions::from_mode(0o644)).unwrap();
}

// ---- 014 T010 (test-first): `export-secrets`, black box ----

#[test]
#[ignore = "test-first"]
fn export_secrets_refuses_a_wrong_flag_set_with_one_fixed_line() {
    // FR-004: no flag, a repeated flag, an entry out of range, `--repo`; nothing else is printed and no
    // container engine, `bws` or `git` is started
    let sb = Sandbox::new();
    let work = sb.dir.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let w = dir_str(&work);
    let cases: Vec<Vec<&str>> = vec![
        vec!["export-secrets"],
        vec!["export-secrets", "--work", w],
        vec!["export-secrets", "--entry", "1"],
        vec![
            "export-secrets",
            "--entry",
            "1",
            "--entry",
            "1",
            "--work",
            w,
        ],
        vec!["export-secrets", "--entry", "0", "--work", w],
        vec!["export-secrets", "--entry", "101", "--work", w],
        vec!["export-secrets", "--entry", "01", "--work", w],
        vec!["export-secrets", "--entry", "x", "--work", w],
        vec!["export-secrets", "--repo", "x/y", "--work", w],
        vec![
            "export-secrets",
            "--entry",
            "1",
            "--repo",
            "x/y",
            "--work",
            w,
        ],
        vec![
            "export-secrets",
            "--entry",
            "1",
            "--work",
            w,
            "--folder",
            "..",
        ],
        vec![
            "export-secrets",
            "--entry",
            "1",
            "--work",
            w,
            "--folder",
            "a/b",
        ],
        vec!["export-secrets", "--entry", "1", "--work", w, "--bogus"],
        vec!["export-secrets", "--entry", "1", "--work", w, "stray"],
        vec!["export-secrets", "--entry", "1", "--work", "relative"],
    ];
    for args in cases {
        let o = run_ok(&sb, &args);
        assert_eq!(o.status.code(), Some(1), "{args:?}");
        assert_eq!(stderr(&o), "[runner] bad arguments\n", "{args:?}");
        assert_eq!(stdout(&o), "", "{args:?}");
    }
    assert!(sb.calls().is_empty(), "the container engine was called");
}

#[test]
#[ignore = "test-first"]
fn export_secrets_with_bad_arguments_never_reads_or_echoes_stdin() {
    use std::io::Write;
    use std::process::Stdio;
    let sb = Sandbox::new();
    let mut c = sb.cmd(&["export-secrets", "--entry", "0", "--work", "/tmp"]);
    c.env("BWS_ACCESS_TOKEN", "SECRETMARK-READ-TOKEN")
        .env("BWS_ACCESS_TOKEN_EXPORT", "SECRETMARK-WRITE-TOKEN")
        .env("EXPORT_01", "SECRETMARK-SLOT-VALUE")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = c.spawn().unwrap();
    // the child may exit before it reads: a closed pipe is fine
    let _ = child
        .stdin
        .take()
        .unwrap()
        .write_all(b"{\"EXPORT_01\":\"SECRETMARK-SLOT-VALUE\"}");
    let o = child.wait_with_output().unwrap();
    assert_eq!(o.status.code(), Some(1));
    assert_eq!(stderr(&o), "[runner] bad arguments\n");
    assert_eq!(stdout(&o), "");
    assert!(sb.calls().is_empty());
}

#[test]
#[ignore = "test-first"]
fn usage_text_lists_export_secrets_and_its_flags() {
    let sb = Sandbox::new();
    let u = stdout(&run_ok(&sb, &["help"]));
    for want in [
        "export-secrets",
        "--entry",
        "--folder",
        "--dry-run",
        "BWS_ACCESS_TOKEN_EXPORT",
    ] {
        assert!(u.contains(want), "usage lacks {want}: {u}");
    }
}
