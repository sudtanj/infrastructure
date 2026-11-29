//! T010. Targets `watch::parse`, `watch::glob_match`, `WatchEntry::matches_branch`
//! (contracts/watch-list.md, data-model.md WatchEntry). FR-004, FR-005; AS 9.1 to 9.3.

use crate::watch::{glob_match, parse};

// Feature 013 (T004, T009a): messages carry `entry N` and never list text; `id` is required with
// `allow_docker` or `secrets`, so `one` carries `id = 1`; `bare` has no id.
fn one(body: &str) -> String {
    format!("[[watch]]\nrepo = \"o/r\"\nid = 1\n{body}\n")
}

fn bare(body: &str) -> String {
    format!("[[watch]]\nrepo = \"o/r\"\n{body}\n")
}

fn problems(text: &str) -> Vec<String> {
    parse(text).expect_err("expected the list to be refused")
}

fn mentions(p: &[String], needle: &str) -> bool {
    p.iter().any(|l| l.contains(needle))
}

#[test]
fn defaults_are_all_branches_no_secrets_no_docker() {
    // AS 9.1
    let v = parse(&bare("")).unwrap();
    assert_eq!(v.len(), 1);
    let e = &v[0];
    assert_eq!(e.repo, "o/r");
    assert_eq!(e.id, None);
    assert!(e.secrets.is_empty());
    assert!(!e.allow_docker);
    assert!(e.matches_branch("main") && e.matches_branch("feat/x/y"));
}

#[test]
fn zero_entries_are_refused() {
    // FR-006: 013 turns 008's "zero entries is valid" around
    assert_eq!(problems(""), ["file: no entries"]);
    assert_eq!(problems("# only a comment\n"), ["file: no entries"]);
    assert_eq!(problems("watch = []\n"), ["file: no entries"]);
}

#[test]
fn unknown_keys_are_errors_at_root_and_in_an_entry() {
    // FR-004
    assert_eq!(
        problems(&format!("bogus = 1\n{}", one(""))),
        ["file: unknown top-level key"]
    );
    assert_eq!(
        problems(&one("branch = [\"main\"]")),
        ["entry 1: unknown key"]
    );
}

#[test]
fn bitwarden_project_is_an_unknown_key() {
    // T048 / FR-040: there are no per-repo projects
    let p = problems(&one("bitwarden_project = \"x\""));
    assert_eq!(p, ["entry 1: unknown key"]);
}

#[test]
fn malformed_repo_names_are_refused() {
    // FR-004, data-model.md WatchEntry.repo
    let owner40 = format!("{}/x", "a".repeat(40));
    let bad = [
        "a/b/c",
        "a",
        "../x",
        "x/..",
        "é/x",
        "a\\nb/c",
        "ab-/x",
        "-ab/x",
        owner40.as_str(),
        "*",
        "[a-z]",
        "a b/c",
        "a/b c",
        "a/b..c",
        "",
    ];
    for repo in bad {
        let text = format!("[[watch]]\nrepo = \"{repo}\"\n");
        let p = problems(&text);
        assert!(!p.is_empty(), "{repo:?} was accepted");
    }
    for repo in ["a/b", "Some-Owner/some.repo_1", "a/.github"] {
        let text = format!("[[watch]]\nrepo = \"{repo}\"\n");
        assert!(parse(&text).is_ok(), "{repo:?} was refused");
    }
}

#[test]
fn missing_repo_is_a_problem() {
    assert!(mentions(
        &problems("[[watch]]\nid = 1\nallow_docker = true\n"),
        "entry 1: missing repo"
    ));
}

#[test]
fn duplicates_compare_case_insensitively() {
    let t = "[[watch]]\nrepo = \"Foo/Bar\"\n[[watch]]\nrepo = \"foo/bar\"\n";
    assert_eq!(problems(t), ["entry 2: duplicate of entry 1"]);
}

#[test]
fn malformed_globs_are_refused() {
    // data-model.md WatchEntry.branches
    let long = "a".repeat(101);
    for g in [
        "",
        "feat[",
        "a]b",
        "{a,b}",
        "a b",
        "a..b",
        "a\\\\b",
        "!x",
        "^x",
        "~x",
        "a:b",
        long.as_str(),
    ] {
        let p = problems(&one(&format!("branches = [{g:?}]")));
        assert!(!p.is_empty(), "glob {g:?} accepted");
    }
    let many: Vec<String> = (0..21).map(|i| format!("\"b{i}\"")).collect();
    assert!(!problems(&one(&format!("branches = [{}]", many.join(",")))).is_empty());
    assert!(parse(&one("branches = [\"main\", \"release/*\", \"v?.0\"]")).is_ok());
}

#[test]
fn secret_branches_follow_the_glob_rules() {
    // T048
    assert!(parse(&one("secret_branches = [\"main\", \"rel/*\"]")).is_ok());
    assert!(!problems(&one("secret_branches = [\"a[b\"]")).is_empty());
    assert!(!problems(&one("secret_branches = [\"\"]")).is_empty());
}

#[test]
fn glob_matching_star_crosses_slash_and_question_matches_one() {
    assert!(glob_match("main", "main"));
    assert!(!glob_match("main", "main2"));
    assert!(glob_match("release/*", "release/1.0/rc"));
    assert!(glob_match("*", "a/b/c"));
    assert!(glob_match("v?.0", "v1.0"));
    assert!(!glob_match("v?.0", "v10.0"));
    assert!(glob_match("*x*y*", "aaxbbyccc"));
    assert!(!glob_match("*x*y*", "aaybbxcc"));
    assert!(glob_match("", ""));
    // a hostile pattern must not take exponential time
    let pat = "*a".repeat(30) + "b";
    assert!(!glob_match(&pat, &"a".repeat(200)));
}

#[test]
fn matches_branch_uses_any_of_the_globs() {
    let v = parse(&one("branches = [\"main\", \"release/*\"]")).unwrap();
    assert!(v[0].matches_branch("main") && v[0].matches_branch("release/9"));
    assert!(!v[0].matches_branch("feature"));
}

#[test]
fn an_entry_listing_both_dockerhub_names_parses() {
    // 012 T024; I7, I8
    let body = "secrets = [\"DOCKERHUB_USERNAME\", \"DOCKERHUB_TOKEN\"]\nallow_docker = true";
    let v = parse(&one(body)).unwrap_or_else(|p| panic!("{p:?}"));
    assert_eq!(v[0].secrets, ["DOCKERHUB_USERNAME", "DOCKERHUB_TOKEN"]);
}

#[test]
fn reserved_secret_names_are_refused() {
    // FR-005 / FR-019, T048: BWS_ACCESS_TOKEN
    for n in [
        "FACTORY_CI_LOG_URL",
        "FACTORY_CI_LOG_USER",
        "FACTORY_CI_LOG_TOKEN",
        "GITHUB_X",
        "DOCKER_HOST",
        "BWS_ACCESS_TOKEN",
        "PATH",
        "1BAD",
        "A-B",
    ] {
        let p = problems(&one(&format!("secrets = [{n:?}]")));
        assert_eq!(p, ["entry 1: secret is reserved or malformed"], "{n}");
    }
    assert!(parse(&one("secrets = [\"NPM_TOKEN\"]")).is_ok());
}

#[test]
fn duplicate_secret_and_too_many_secrets_are_refused() {
    assert!(!problems(&one("secrets = [\"A\", \"A\"]")).is_empty());
    let many: Vec<String> = (0..21).map(|i| format!("\"S{i}\"")).collect();
    assert!(!problems(&one(&format!("secrets = [{}]", many.join(",")))).is_empty());
    let twenty: Vec<String> = (0..20).map(|i| format!("\"S{i}\"")).collect();
    assert!(parse(&one(&format!("secrets = [{}]", twenty.join(",")))).is_ok());
}

#[test]
fn id_must_be_a_number() {
    // data-model.md WatchEntry.id; contract line `id "abc" is not a number`
    let p = problems(&bare("id = \"abc\""));
    assert_eq!(p, ["entry 1: id is not a number"]);
    assert_eq!(
        parse(&bare("id = 123456789")).unwrap()[0].id,
        Some(123_456_789)
    );
}

#[test]
fn limits_on_entries_and_file_size() {
    // data-model.md: 100 entries, 64 KB
    let n = |k: usize| {
        (0..k)
            .map(|i| format!("[[watch]]\nrepo = \"o/r{i}\"\n"))
            .collect::<String>()
    };
    assert_eq!(parse(&n(100)).unwrap().len(), 100);
    assert_eq!(problems(&n(101)), ["file: more than 100 entries"]);
    let big = format!("{}\n{}", "# pad".repeat(14_000), n(1));
    assert!(big.len() > 64 * 1024);
    assert_eq!(problems(&big), ["file: larger than 64 KB"]);
}

#[test]
fn every_problem_is_reported_at_once_one_per_line() {
    // AS 9.3, contracts/watch-list.md format
    let t = "[[watch]]\nrepo = \"a/b/c\"\n[[watch]]\nrepo = \"x/y\"\nsecrets = [\"GITHUB_X\"]\nbranches = [\"a[\"]\n[[watch]]\nrepo = \"x/z\"\n[[watch]]\nrepo = \"x/z\"\n";
    let p = problems(t);
    assert!(p.len() >= 4, "{p:?}");
    assert!(p.iter().all(|l| !l.contains('\n')), "{p:?}");
    assert!(
        p.iter().any(|l| l == "entry 1: repo is not owner/name"),
        "{p:?}"
    );
    assert!(
        p.iter()
            .any(|l| l == "entry 2: secret is reserved or malformed"),
        "{p:?}"
    );
    assert!(
        p.iter().any(|l| l == "entry 4: duplicate of entry 3"),
        "{p:?}"
    );
    assert!(
        p.iter()
            .all(|l| l.starts_with("entry ") && !l.contains("x/y") && !l.contains("GITHUB_X")),
        "{p:?}"
    );
}

#[test]
fn malformed_toml_is_one_problem_not_a_panic() {
    assert!(!problems("[[watch]\nrepo = ").is_empty());
}

// I10: generator from valid parts validates; an unknown key anywhere makes it fail.
struct Lcg(u64);
impl Lcg {
    fn next(&mut self, m: u64) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        (self.0 >> 33) % m
    }
}

fn generated(rng: &mut Lcg) -> (String, usize) {
    let n = 1 + rng.next(8) as usize;
    let mut text = String::new();
    for i in 0..n {
        text += &format!("[[watch]]\nrepo = \"owner{}/repo{i}\"\n", rng.next(5));
        // 013: `secrets` and `allow_docker` need an id, so every generated entry has one
        text += &format!("id = {}\n", 1 + rng.next(1 << 40));
        if rng.next(2) == 0 {
            text += "branches = [\"main\", \"rel/*\"]\n";
        }
        if rng.next(2) == 0 {
            text += "secret_branches = [\"main\"]\n";
        }
        if rng.next(2) == 0 {
            text += "secrets = [\"NPM_TOKEN\", \"DEPLOY_KEY\"]\n";
        }
        if rng.next(2) == 0 {
            text += &format!("allow_docker = {}\n", rng.next(2) == 0);
        }
    }
    (text, n)
}

#[test]
fn generated_lists_validate_and_an_unknown_key_breaks_them() {
    let mut rng = Lcg(0x5eed);
    for _ in 0..200 {
        let (text, n) = generated(&mut rng);
        let ok = parse(&text).unwrap();
        assert_eq!(ok.len(), n, "{text}");
        // I5: the number is the 1-based position
        assert!(
            ok.iter().enumerate().all(|(i, e)| e.number == i + 1),
            "{text}"
        );
        // append an unknown key to the last table
        let bad = format!("{text}zzz_unknown = 1\n");
        assert_eq!(problems(&bad), [format!("entry {n}: unknown key")], "{bad}");
    }
}

// ---- 008 T007 (test-first): `watch::read(&Path) -> Result<Vec<WatchEntry>, String>`. FR-007 shared ----

fn temp_file(bytes: &[u8]) -> std::path::PathBuf {
    let p = std::env::temp_dir().join(format!("fci-watch-{}.toml", crate::util::random_id()));
    std::fs::write(&p, bytes).unwrap();
    p
}

#[test]
fn read_helper_parses_and_caps_like_the_old_load_list() {
    let p = temp_file(b"[[watch]]\nrepo = \"o/r\"\nid = 7\nbranches = [\"main\"]\n");
    let v = crate::watch::read(&p).unwrap();
    assert_eq!((v.len(), v[0].id), (1, Some(7)));
    // a parse problem comes back joined, one per line
    let q = temp_file(b"[[watch]]\nrepo = \"bad\"\nbogus = 1\n");
    let e = crate::watch::read(&q).unwrap_err();
    assert!(
        e.lines().count() >= 2 && e.contains("entry 1: unknown key"),
        "{e}"
    );
    assert!(!e.contains("bogus") && !e.contains("bad"), "{e}");
    // missing file
    let gone = std::env::temp_dir().join(format!("fci-watch-none-{}", crate::util::random_id()));
    let e = crate::watch::read(&gone).unwrap_err();
    assert!(e.starts_with("cannot read "), "{e}");
    // not UTF-8
    let u = temp_file(&[b'#', 0xff, 0xfe, b'\n']);
    assert_eq!(
        crate::watch::read(&u).unwrap_err(),
        "watch list is not valid UTF-8"
    );
    // one byte over the cap is refused, at the cap it is read
    let big = temp_file(&vec![b'#'; crate::watch::MAX_BYTES + 1]);
    let e = crate::watch::read(&big).unwrap_err();
    assert!(e.contains("larger than"), "{e}");
    let edge = temp_file(exact(crate::watch::MAX_BYTES).as_bytes());
    assert_eq!(crate::watch::read(&edge).unwrap().len(), 1);
    for f in [p, q, u, big, edge] {
        let _ = std::fs::remove_file(f);
    }
}

#[test]
fn entries_without_branches_match_every_ref() {
    let v = parse(&one("")).unwrap();
    let long = "z".repeat(200);
    for r in ["main", "feat/x/y", "v1.2.3", "a", long.as_str()] {
        assert!(v[0].matches_branch(r), "{r}");
    }
    let v = parse(&one("branches = [\"main\"]")).unwrap();
    assert!(
        v[0].matches_branch("main")
            && !v[0].matches_branch("main2")
            && !v[0].matches_branch("feat/main")
    );
}

// ---- 010 T003: FR-004, FR-010 ----
// `WatchEntry::secrets_allowed_on(&self, git_ref: &str) -> bool`: the ref matches one of `secret_branches`. Without
// `secret_branches` no ref does (M3), whatever `branches` says.

fn gate(body: &str, git_ref: &str) -> bool {
    parse(&one(body)).unwrap()[0].secrets_allowed_on(git_ref)
}

#[test]
fn each_runner_setting_in_secrets_refuses_the_file() {
    for n in [
        "FACTORY_CI_TOKEN",
        "FACTORY_CI_LOG_URL",
        "FACTORY_CI_LOG_USER",
        "FACTORY_CI_LOG_TOKEN",
        "BW_X",
        "bw_x",
        "BITWARDEN",
        "bitwarden_x",
    ] {
        let p = problems(&one(&format!("branches = [\"main\"]\nsecrets = [{n:?}]")));
        assert_eq!(p, ["entry 1: secret is reserved or malformed"], "{n}");
    }
    // one such name refuses the whole file, valid names next to it do not save it
    let p = problems(&one("secrets = [\"SITE_API_KEY\", \"BW_X\"]"));
    assert_eq!(p, ["entry 1: secret is reserved or malformed"]);
    assert!(parse(&one("secrets = [\"SITE_API_KEY\"]")).is_ok());
}

#[test]
fn secrets_allowed_on_refuses_branches_omitted() {
    for r in ["main", "dev", "release/1", "feat/x/y"] {
        assert!(!gate("", r), "{r}");
        assert!(!gate("secrets = [\"SITE_API_KEY\"]", r), "{r}");
    }
}

#[test]
fn an_absent_secret_branches_allows_no_ref_whatever_branches_says() {
    for r in ["main", "dev", "release/1", "feat/x/y"] {
        for absent in [
            "",
            "branches = [\"*\"]",
            "branches = [\"?*\"]",
            "branches = [\"main\"]",
        ] {
            assert!(!gate(absent, r), "{absent:?} {r}");
        }
    }
    // `?*` is refused now (T014b); a prefix star still allows its refs
    assert!(gate("secret_branches = [\"main*\"]", "main"));
}

#[test]
fn secrets_allowed_on_refuses_every_ref_without_secret_branches() {
    for b in [
        "branches = [\"main\"]",
        "branches = [\"release/*\"]",
        "branches = [\"main\", \"release/*\", \"v?.0\"]",
    ] {
        for r in ["main", "release/1.0", "release/1.0/rc", "v1.0", "dev"] {
            assert!(!gate(b, r), "{b} {r}");
        }
    }
}

#[test]
fn secrets_allowed_on_follows_secret_branches_when_set() {
    // matching and not matching, with `branches` left at its default
    assert!(gate("secret_branches = [\"main\"]", "main"));
    assert!(!gate("secret_branches = [\"main\"]", "dev"));
    assert!(gate(
        "secret_branches = [\"main\", \"release/*\"]",
        "release/2"
    ));
    assert!(!gate(
        "secret_branches = [\"main\", \"release/*\"]",
        "feature"
    ));
    // set but empty matches nothing
    assert!(!gate("secret_branches = []", "main"));
    // with `branches` explicit too, the two lists agree on `main` and differ on `dev`
    let b = "branches = [\"main\", \"dev\"]\nsecret_branches = [\"main\"]";
    assert!(gate(b, "main"));
    assert!(!gate(b, "dev"));
}

#[test]
fn secret_branches_star_and_double_star_are_refused() {
    // 010's "star opens it on purpose" tests become refusals (FR-006)
    for g in ["*", "**", "***", "?*", "*?", "*/*", "?/*"] {
        let p = problems(&one(&format!("secret_branches = [{g:?}]")));
        assert_eq!(p, ["entry 1: secret_branches must not be * or **"], "{g}");
        let p = problems(&one(&format!(
            "branches = [\"main\"]\nsecret_branches = [\"main\", {g:?}]"
        )));
        assert_eq!(p, ["entry 1: secret_branches must not be * or **"], "{g}");
    }
    // `branches` may still be `*`
    assert!(parse(&one("branches = [\"*\"]")).is_ok());
    for g in ["main*", "*/x", "a**", "?", "main", "release/*"] {
        assert!(
            parse(&one(&format!("secret_branches = [{g:?}]"))).is_ok(),
            "{g}"
        );
    }
}

// ---- 013 T004: the fixed message table of contracts/runner-cli.md ----
// Every message is `entry N: ...`, `file: ...` or `line K: invalid TOML`; none holds list text.

/// A valid list of exactly `len` bytes: comment padding, then one entry.
fn exact(len: usize) -> String {
    let entry = "[[watch]]\nrepo = \"o/r\"\n";
    let pad = len - entry.len();
    let text = format!("{}\n{entry}", "#".repeat(pad - 1));
    assert_eq!(text.len(), len);
    text
}

#[test]
fn every_message_of_the_table_is_exact() {
    let many = |key: &str, extra: &str| {
        let items: Vec<String> = (0..21).map(|i| format!("\"S{i}\"")).collect();
        one(&format!("{extra}{key} = [{}]", items.join(",")))
    };
    let cases: Vec<(String, &str)> = vec![
        ("# a\n# b\nrepo = = 1\n".to_string(), "line 3: invalid TOML"),
        (
            format!("bogus = 1\n{}", one("")),
            "file: unknown top-level key",
        ),
        (
            "watch = 1\n".to_string(),
            "file: watch must be a list of [[watch]] tables",
        ),
        ("watch = [1]\n".to_string(), "entry 1: must be a table"),
        ("[[watch]]\nid = 1\n".to_string(), "entry 1: missing repo"),
        (
            "[[watch]]\nrepo = 5\n".to_string(),
            "entry 1: repo must be a string",
        ),
        (
            "[[watch]]\nrepo = \"nope\"\n".to_string(),
            "entry 1: repo is not owner/name",
        ),
        (one("zzz = 1"), "entry 1: unknown key"),
        (bare("id = \"x\""), "entry 1: id is not a number"),
        (bare("id = -1"), "entry 1: id is not a number"),
        (
            bare("allow_docker = true"),
            "entry 1: id is required with allow_docker or secrets",
        ),
        (
            bare("secrets = [\"A_B\"]"),
            "entry 1: id is required with allow_docker or secrets",
        ),
        (
            one("branches = \"main\""),
            "entry 1: branches must be a list of strings",
        ),
        (
            one("branches = [1]"),
            "entry 1: branches must be a list of strings",
        ),
        (
            one("secret_branches = \"main\""),
            "entry 1: secret_branches must be a list of strings",
        ),
        (
            one("secrets = \"A_B\""),
            "entry 1: secrets must be a list of strings",
        ),
        (
            many("branches", ""),
            "entry 1: branches has more than 20 items",
        ),
        (
            many("secret_branches", ""),
            "entry 1: secret_branches has more than 20 items",
        ),
        (
            many("secrets", ""),
            "entry 1: secrets has more than 20 items",
        ),
        (one("branches = [\"\"]"), "entry 1: malformed glob (length)"),
        (
            one("branches = [\"a..b\"]"),
            "entry 1: malformed glob (unsupported sequence)",
        ),
        (
            one("branches = [\"a b\"]"),
            "entry 1: malformed glob (unsupported character)",
        ),
        (
            one("secret_branches = [\"a[\"]"),
            "entry 1: malformed glob (unsupported character)",
        ),
        (
            one("secret_branches = [\"*\"]"),
            "entry 1: secret_branches must not be * or **",
        ),
        (
            one("secrets = [\"PATH\"]"),
            "entry 1: secret is reserved or malformed",
        ),
        (
            one("secrets = [\"A_B\", \"A_B\"]"),
            "entry 1: secret is listed twice",
        ),
        (
            one("allow_docker = \"yes\""),
            "entry 1: allow_docker must be true or false",
        ),
    ];
    for (text, want) in cases {
        let p = problems(&text);
        assert!(
            p.iter().any(|l| l == want),
            "want {want:?} in {p:?} for {text:?}"
        );
        assert!(
            p.iter().all(|l| l.starts_with("entry ")
                || l.starts_with("file: ")
                || l.starts_with("line ")),
            "{p:?}"
        );
    }
}

#[test]
fn file_level_messages_are_exact() {
    let n = |k: usize| {
        (0..k)
            .map(|i| format!("[[watch]]\nrepo = \"o/r{i}\"\n"))
            .collect::<String>()
    };
    assert_eq!(problems(&n(101)), ["file: more than 100 entries"]);
    assert_eq!(problems(""), ["file: no entries"]);
    assert_eq!(
        problems(&format!("{}x", exact(65_536))),
        ["file: larger than 64 KB"]
    );
}

#[test]
fn a_list_of_65_536_bytes_parses_and_65_537_does_not() {
    // the script's limit and the parser's limit are the same number (script-changes.md)
    assert_eq!(parse(&exact(65_536)).unwrap().len(), 1);
    assert_eq!(problems(&exact(65_537)), ["file: larger than 64 KB"]);
    assert_eq!(parse(&exact(65_535)).unwrap().len(), 1);
}

#[test]
fn number_counts_from_1_and_counts_invalid_entries() {
    let t = "[[watch]]\nrepo = \"a/one\"\n\
             [[watch]]\nrepo = \"bad\"\n\
             [[watch]]\nrepo = \"a/three\"\n\
             [[watch]]\nrepo = \"a/four\"\nzzz = 1\n";
    assert_eq!(
        problems(t),
        ["entry 2: repo is not owner/name", "entry 4: unknown key"]
    );
    let ok = parse(
        "[[watch]]\nrepo = \"a/one\"\n[[watch]]\nrepo = \"a/two\"\n[[watch]]\nrepo = \"a/three\"\n",
    )
    .unwrap();
    assert_eq!(ok.iter().map(|e| e.number).collect::<Vec<_>>(), [1, 2, 3]);
}

#[test]
fn id_is_required_with_allow_docker_or_secrets_but_not_without() {
    assert!(parse(&bare("")).is_ok());
    assert!(parse(&bare("secrets = []")).is_ok());
    assert!(parse(&bare("allow_docker = false")).is_ok());
    assert!(parse(&one("allow_docker = true")).is_ok());
    assert!(parse(&one("secrets = [\"A_B\"]")).is_ok());
}

#[test]
fn no_message_holds_list_text() {
    // Each bad input holds a unique marker; no error line may carry any marker, or its first 6 chars.
    let m = |k: &str| format!("SECRETMARK_{k}");
    let (repo, glob, name, key, prov) = (m("REPO"), m("GLOB"), m("NAME"), m("KEY"), m("PROV"));
    let inputs: Vec<String> = vec![
        format!("[[watch]]\nrepo = \"{repo}\"\n"),
        format!("[[watch]]\nrepo = \"{repo}/x\"\n"),
        format!("[[watch]]\nrepo = \"{repo}/{repo}\"\nbranches = [\"{repo}\"]\n"),
        format!("[[watch]]\nrepo = 5\nid = \"{name}\"\n"),
        one(&format!("branches = [\"{glob} x\"]")),
        one(&format!("secret_branches = [\"{glob}[\"]")),
        one(&format!("secrets = [\"{name}-\"]")),
        one(&format!("secrets = [\"GITHUB_{name}\"]")),
        one(&format!("secrets = [\"{name}\", \"{name}\"]")),
        one(&format!("{key} = 1")),
        format!("{key} = 1\n{}", one("")),
        one(&format!("id = \"{name}\"")),
        one(&format!("provider = \"{prov}\"")),
        one(&format!("provider = [\"{prov}\"]")),
        format!("[[watch]]\nrepo = \"o/r\"\n{key}\n"),
        format!("# {name}\n[[watch\nrepo = \"{repo}\"\n"),
        format!("[[watch]]\nrepo = \"o/r\"\nid = 1\nallow_docker = \"{name}\"\n"),
        format!("watch = \"{name}\"\n"),
        format!("watch = [\"{name}\"]\n"),
        one(&format!("branches = \"{glob}\"")),
        // values under 4 characters leak just as well
        "[[watch]]\nrepo = \"ab\"\n".to_string(),
        one("secrets = [\"Q-\"]"),
    ];
    for t in &inputs {
        let p = problems(t);
        let all = p.join("\n");
        for needle in [
            repo.as_str(),
            glob.as_str(),
            name.as_str(),
            key.as_str(),
            prov.as_str(),
            "SECRET",
        ] {
            assert!(!all.contains(needle), "{needle} in {p:?} for {t:?}");
        }
        for tiny in ["\"ab\"", "ab", "Q"] {
            assert!(
                !all.split_whitespace().any(|w| w == tiny),
                "{tiny} in {p:?} for {t:?}"
            );
        }
        assert!(
            p.iter().all(|l| l.starts_with("entry ")
                || l.starts_with("file: ")
                || l.starts_with("line ")),
            "{p:?}"
        );
    }
}

#[test]
fn a_toml_syntax_error_prints_the_line_number_and_no_snippet() {
    let p = problems("# one\n# two\n# three\nrepo = \"SECRETMARK_SNIP\" junk\n");
    assert_eq!(p, ["line 4: invalid TOML"]);
}

// ---- 013 T004: check_owner is a pure function of its arguments ----

fn three() -> Vec<crate::watch::WatchEntry> {
    parse("[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"O/b\"\n[[watch]]\nrepo = \"x/c\"\n")
        .unwrap()
}

#[test]
fn check_owner_matches_case_insensitively_and_names_each_mismatch_by_number() {
    use crate::watch::check_owner;
    let list = three();
    assert_eq!(
        check_owner(&list, "o"),
        ["entry 3: repo owner differs from the repository owner"]
    );
    assert_eq!(check_owner(&list, "O"), check_owner(&list, "o"));
    assert_eq!(
        check_owner(&list, "z"),
        [
            "entry 1: repo owner differs from the repository owner",
            "entry 2: repo owner differs from the repository owner",
            "entry 3: repo owner differs from the repository owner",
        ]
    );
    let only_o = parse("[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"O/b\"\n").unwrap();
    assert!(check_owner(&only_o, "o").is_empty());
    assert!(check_owner(&only_o, "O").is_empty());
}

#[test]
fn check_owner_refuses_an_empty_owner() {
    assert_eq!(
        crate::watch::check_owner(&three(), ""),
        ["file: repository owner is not known"]
    );
}

#[test]
fn check_owner_does_not_treat_a_prefix_or_a_longer_owner_as_a_match() {
    let list = parse("[[watch]]\nrepo = \"oo/a\"\n").unwrap();
    assert_eq!(crate::watch::check_owner(&list, "o").len(), 1);
    let list = parse("[[watch]]\nrepo = \"o/a\"\n").unwrap();
    assert_eq!(crate::watch::check_owner(&list, "oo").len(), 1);
}

#[test]
fn check_owner_lines_hold_no_repo_and_no_owner() {
    let l = crate::watch::check_owner(&three(), "SECRETMARK_OWNER");
    assert_eq!(l.len(), 3);
    assert!(l
        .iter()
        .all(|x| !x.contains("o/") && !x.contains("SECRETMARK") && !x.contains("x/c")));
}

// ---- 013 T009a: the reserved `provider` key (FR-018) ----

#[test]
fn provider_missing_defaults_to_github() {
    let v = parse("[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"o/b\"\n").unwrap();
    assert_eq!(v.len(), 2);
}

#[test]
fn provider_github_is_accepted() {
    let t = "[[watch]]\nrepo = \"o/a\"\nprovider = \"github\"\n[[watch]]\nrepo = \"o/b\"\n";
    let v = parse(t).unwrap_or_else(|p| panic!("{p:?}"));
    assert_eq!(v.len(), 2);
    // the parsed entry is the same as one without the key: the parser keeps no field for it
    let plain = parse("[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"o/b\"\n").unwrap();
    assert_eq!(v, plain);
}

#[test]
fn provider_bitbucket_is_unsupported() {
    let t = "[[watch]]\nrepo = \"o/a\"\n[[watch]]\nrepo = \"o/b\"\nprovider = \"bitbucket\"\n";
    assert_eq!(problems(t), ["entry 2: unsupported provider"]);
}

#[test]
fn any_provider_other_than_the_string_github_is_unsupported_and_never_shown() {
    for v in [
        "\"GitHub\"",
        "\"GITHUB\"",
        "\"github \"",
        "\"\"",
        "5",
        "true",
        "[\"github\"]",
        "{ a = 1 }",
        "\"SECRETMARK_PROV\"",
    ] {
        let p = problems(&one(&format!("provider = {v}")));
        assert_eq!(p, ["entry 1: unsupported provider"], "{v}");
    }
}

// ---- 013 T036: one bad entry never takes the list down ----

fn table(repo: &str, body: &str) -> String {
    format!("[[watch]]\nrepo = \"{repo}\"\nid = 1\n{body}\n")
}

#[test]
fn one_bad_entry_between_two_good_ones_is_dropped_and_numbering_holds() {
    let text = format!(
        "{}{}{}",
        table("o/a", ""),
        table("o/b", "provider = \"bitbucket\""),
        table("o/c", "")
    );
    let l = crate::watch::parse_lenient(&text).unwrap();
    let numbers: Vec<usize> = l.entries.iter().map(|e| e.number).collect();
    assert_eq!(numbers, [1, 3]);
    assert_eq!(l.problems, ["entry 2: unsupported provider"]);
    assert_eq!(l.skipped(), 1);
    // the strict parser still refuses the same list as a whole
    assert_eq!(problems(&text), ["entry 2: unsupported provider"]);
}

#[test]
fn each_per_entry_problem_drops_only_that_entry() {
    for (body, want) in [
        ("provider = \"bitbucket\"", "unsupported provider"),
        (
            "secrets = [\"GITHUB_X\"]",
            "secret is reserved or malformed",
        ),
        ("branches = [\"a[b\"]", "malformed glob"),
        ("zzz = 1", "unknown key"),
        (
            "allow_docker = \"yes\"",
            "allow_docker must be true or false",
        ),
    ] {
        let text = format!(
            "{}{}{}",
            table("o/a", ""),
            table("o/b", body),
            table("o/c", "")
        );
        let l = crate::watch::parse_lenient(&text).unwrap_or_else(|e| panic!("{body}: {e:?}"));
        assert_eq!(l.entries.len(), 2, "{body}");
        assert!(
            l.problems.iter().all(|p| p.starts_with("entry 2: ")) && mentions(&l.problems, want),
            "{body}: {:?}",
            l.problems
        );
    }
}

#[test]
fn a_duplicate_drops_the_later_entry() {
    let text = format!(
        "{}{}{}",
        table("o/a", ""),
        table("o/b", ""),
        table("O/A", "")
    );
    let l = crate::watch::parse_lenient(&text).unwrap();
    let numbers: Vec<usize> = l.entries.iter().map(|e| e.number).collect();
    assert_eq!(numbers, [1, 2]);
    assert_eq!(l.problems, ["entry 3: duplicate of entry 1"]);
}

#[test]
fn a_bad_entry_does_not_make_a_later_valid_entry_a_duplicate() {
    let text = format!(
        "{}{}{}",
        table("o/a", "bogus = 1"),
        table("o/b", ""),
        table("o/a", "")
    );
    let l = crate::watch::parse_lenient(&text).unwrap();
    let numbers: Vec<usize> = l.entries.iter().map(|e| e.number).collect();
    assert_eq!(numbers, [2, 3]);
    assert_eq!(l.problems, ["entry 1: unknown key"]);
}
#[test]
fn file_level_problems_stay_fatal_in_the_lenient_parser() {
    let good = table("o/a", "");
    let many: String = (0..101).map(|i| table(&format!("o/r{i}"), "")).collect();
    let big = format!("{good}{}", "#".repeat(crate::watch::MAX_BYTES));
    for (text, want) in [
        ("[[watch\nrepo = ".to_string(), "line 1: invalid TOML"),
        (big, "file: larger than 64 KB"),
        ("watch = 1\n".to_string(), "file: watch must be a list"),
        (String::new(), "file: no entries"),
        (many, "file: more than 100 entries"),
        (format!("bogus = 1\n{good}"), "file: unknown top-level key"),
    ] {
        let e = crate::watch::parse_lenient(&text).expect_err(want);
        assert!(mentions(&e, want), "{want}: {e:?}");
    }
}

#[test]
fn no_valid_entry_left_is_fatal() {
    let text = format!("{}{}", table("o/a", "zzz = 1"), table("o/b", "zzz = 1"));
    let e = crate::watch::parse_lenient(&text).unwrap_err();
    assert_eq!(
        e,
        [
            "entry 1: unknown key",
            "entry 2: unknown key",
            "file: no usable entries"
        ]
    );
}

#[test]
fn the_owner_rule_drops_only_the_offending_entries() {
    use crate::watch::keep_owner;
    let text = format!(
        "{}{}{}",
        table("o/a", ""),
        table("x/b", ""),
        table("o/c", "")
    );
    let l = keep_owner(crate::watch::parse_lenient(&text).unwrap(), "O").unwrap();
    let numbers: Vec<usize> = l.entries.iter().map(|e| e.number).collect();
    assert_eq!(numbers, [1, 3]);
    assert_eq!(
        l.problems,
        ["entry 2: repo owner differs from the repository owner"]
    );
    // an unknown owner and an owner that matches nothing are fatal
    let again = crate::watch::parse_lenient(&text).unwrap();
    assert_eq!(
        keep_owner(again.clone(), "").unwrap_err(),
        "file: repository owner is not known"
    );
    let e = keep_owner(again, "z").unwrap_err();
    assert!(e.ends_with("file: no usable entries"), "{e}");
    assert_eq!(e.lines().count(), 4);
}

// ---- 011 T007: `store_allowed`, FR-037 ----

#[test]
#[ignore = "test-first"]
fn store_allowed_needs_private_main_and_secret_branches_exactly_main() {
    // plan.md D4
    let entry = |sb: &str| {
        let extra = if sb.is_empty() {
            String::new()
        } else {
            format!("secret_branches = {sb}\n")
        };
        parse(&format!("[[watch]]\nrepo = \"o/r\"\nid = 7\n{extra}"))
            .unwrap_or_else(|p| panic!("{sb}: {p:?}"))
    };
    let main_only = entry("[\"main\"]");
    assert!(main_only[0].store_allowed("main", true));
    assert!(!main_only[0].store_allowed("main", false), "a public repo");
    for branch in ["dev", "main2", "Main", "refs/heads/main", "", "release/1"] {
        assert!(!main_only[0].store_allowed(branch, true), "{branch:?}");
    }
    for sb in [
        "",
        "[]",
        "[\"main\", \"dev\"]",
        "[\"dev\", \"main\"]",
        "[\"main\", \"main\"]",
        "[\"ma*\"]",
        "[\"m?in\"]",
        "[\"dev\"]",
        "[\"Main\"]",
        "[\"release/*\"]",
    ] {
        let e = entry(sb);
        assert!(!e[0].store_allowed("main", true), "{sb}");
    }
}
