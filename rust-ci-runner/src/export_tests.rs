//! 014 T008, T009, T011, T017. Tests `export` with stub `bws`, `git` and one tiny_http server that plays the
//! GitHub API. FR-004 to FR-008, FR-013 to FR-030; I1 to I9, I11 to I13, SC-002, SC-003.
//! `run` takes the two store tokens as one tuple (read, write): eight arguments trip clippy::too_many_arguments.
//!
//! Shapes:
//! - `Reason { TooShort, TooLong, Refused }` (`Debug`, `PartialEq`, `Clone`, `Copy`).
//! - `Outcome { Skip, Value(String), Bad(Reason) }` (no `Debug`).
//! - `Unreadable` (unit struct, `Debug`, `PartialEq`).
//! - `Action { Create, Edit(String), Same, Ambiguous }` (`Debug`, `PartialEq`); `Edit` holds the row id.
//! - `Counts { created, updated, unchanged, skipped, failed: usize }` (`Debug`, `Default`, `PartialEq`) with
//!   `total(&self) -> usize` and `line(&self, dry_run: bool) -> String` (the text after `[export] `).
//! - `parse_entry(&str) -> Option<usize>`; `value_problem(&str) -> Option<Reason>` (not called for an empty value);
//!   `pick_values(&[(usize, String)], &str) -> Result<Vec<(usize, Outcome)>, Unreadable>` (mapped slots in map
//!   order, the JSON text is the whole stdin; empty value is `Skip`, a `value_problem` is `Bad`);
//!   `decide(&[Row], name: &str, value: &str) -> Action`; `check_listed(&[(usize, String)], &[String]) ->
//!   Result<(), Vec<usize>>` (the slots whose name is not listed); `target_project(allow_docker: bool, env: &dyn
//!   Fn(&str) -> Option<String>) -> Option<String>`.
//! - `run(args: &[String], tokens: (&str, &str), env: &dyn Fn(&str) -> Option<String>, stdin:
//!   Box<dyn Read + Send>, seams: &Seams, out: Box<dyn Write + Send>, err: Box<dyn Write + Send>) -> i32`, with
//!   `ci::Seams` (the `bws`, `git`, `clone_base`, `protocol`, `api_base` and `limits` fields).
//! - The environment closure answers `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_DOCKER`,
//!   `GITHUB_REPOSITORY_OWNER`, optionally `FACTORY_CI_BWS_SERVER_URL`. The tokens are arguments.
//! - The runner reads the watch list and the clone token from the read-token `secret list` answer, so the stub
//!   answers it with `FACTORY_CI_REPOS`, `FACTORY_CI_TOKEN` and the three log keys of `ci`.
//!
//! Fake values only: `SECRETMARK_*` markers, `owner/name`, `NAME_ONE`, `valueone1`.

use crate::ci::{Limits, Seams};
use crate::export::{
    check_listed, decide, parse_entry, pick_values, run, target_project, value_problem, Action,
    Counts, Outcome, Reason,
};
use crate::log::{public_form, tests::Buf, FAULTS};
use crate::store::{usable_secret, Row};
use crate::util::{base64, random_id};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const READ: &str = "0.read-token-AAAA1111.fakefake";
const WRITE: &str = "0.write-token-BBBB2222.fakefake";
const CLONE: &str = "ghp_CLONE_tok_9A";
const SHA: &str = "0123456789abcdef0123456789abcdef01234567";
const DEFAULT_PROJ: &str = "0b2a39c1-5d4e-4f6a-8b7c-123456789abc";
const DOCKER_PROJ: &str = "7c9e6679-7425-40de-944b-e07fc1f90ae7";
const NAMES: [&str; 7] = [
    "NAME_ONE",
    "NAME_TWO",
    "NAME_THREE",
    "NAME_FOUR",
    "NAME_FIVE",
    "NAME_SIX",
    "NAME_SEVEN",
];
const LOG_ROWS: [(&str, &str); 3] = [
    ("FACTORY_CI_LOG_URL", "https://logs.example.com"),
    ("FACTORY_CI_LOG_USER", "123456"),
    ("FACTORY_CI_LOG_TOKEN", "glc_logtoken_BBBB2"),
];

fn pairs(items: &[(usize, &str)]) -> Vec<(usize, String)> {
    items.iter().map(|(s, n)| (*s, n.to_string())).collect()
}

fn strs(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

/// `{"EXPORT_01": "...", ...}`
fn slots(items: &[(usize, &str)]) -> String {
    let mut m = serde_json::Map::new();
    for (s, v) in items {
        m.insert(
            format!("EXPORT_{s:02}"),
            serde_json::Value::String(v.to_string()),
        );
    }
    serde_json::Value::Object(m).to_string()
}

/// Shape of an outcome, so a test can compare without `Debug` on the value.
fn shape(o: &Outcome) -> String {
    match o {
        Outcome::Skip => "skip".to_string(),
        Outcome::Value(v) => format!("value:{v}"),
        Outcome::Bad(r) => format!("bad:{r:?}"),
    }
}

fn shapes(r: Result<Vec<(usize, Outcome)>, crate::export::Unreadable>) -> Vec<(usize, String)> {
    match r {
        Ok(v) => v.iter().map(|(s, o)| (*s, shape(o))).collect(),
        Err(_) => panic!("the input was refused"),
    }
}

fn row(id: &str, key: &str, value: &str) -> Row {
    Row {
        id: id.to_string(),
        key: key.to_string(),
        value: value.to_string(),
    }
}

// ---- T008: entry number (FR-004) ----

#[test]
fn entry_numbers_follow_the_boundaries() {
    for (s, n) in [
        ("1", 1),
        ("2", 2),
        ("9", 9),
        ("10", 10),
        ("99", 99),
        ("100", 100),
    ] {
        assert_eq!(parse_entry(s), Some(n), "{s}");
    }
    let long141 = "1".repeat(141);
    for s in [
        "",
        "0",
        "00",
        "01",
        "001",
        "101",
        "1000",
        "-1",
        "+1",
        " 1",
        "1 ",
        "1\n",
        "\n1",
        "1.0",
        "0x10",
        "x",
        "NAME_ONE",
        "owner/name",
        "https://example.com/1",
        "\u{661}",
        "\u{ff11}",
        "1\u{0}",
        "1\u{e9}",
        long141.as_str(),
    ] {
        assert_eq!(parse_entry(s), None, "{s:?}");
    }
}

// ---- T008: value rule (FR-017, I8) ----

#[test]
fn a_line_needs_eight_characters_trimmed() {
    assert!(value_problem("abcdefgh").is_none());
    assert_eq!(value_problem("abcdefg"), Some(Reason::TooShort));
    assert!(value_problem("abcdefgh\nabcdefgh").is_none());
    assert_eq!(value_problem("abcdefgh\nabcdefg"), Some(Reason::TooShort));
    assert_eq!(value_problem("abcdefg\nabcdefgh"), Some(Reason::TooShort));
    // a blank line is not a short line
    assert!(value_problem("abcdefgh\n\nabcdefgh").is_none());
    assert!(value_problem("abcdefgh\r\nabcdefgh").is_none());
    // the line is measured trimmed and in characters, not bytes
    assert_eq!(
        value_problem("abcdefgh\n   abcdefg  \nabcdefgh"),
        Some(Reason::TooShort)
    );
    assert_eq!(
        value_problem("\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}"),
        Some(Reason::TooShort)
    );
    assert!(value_problem("\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}").is_none());
    assert!(value_problem("abcd efgh").is_none());
}

#[test]
fn a_single_line_with_a_trailing_newline_or_surrounding_space_is_refused() {
    for v in [
        "abcdefgh\n",
        "abcdefgh\r\n",
        " abcdefgh",
        "abcdefgh ",
        "\tabcdefgh",
        "\nabcdefgh",
        "        ",
    ] {
        assert_eq!(value_problem(v), Some(Reason::Refused), "{v:?}");
    }
}

#[test]
fn a_trailing_newline_is_refused_even_where_the_reader_accepts_it() {
    // FR-017: `usable_secret` takes a multi-line value that ends in a newline; the exporter does not
    for v in [
        "abcdefgh\nabcdefgh\n",
        "abcdefgh\nabcdefgh\r\n",
        "abcdefgh\n\n",
    ] {
        assert_eq!(value_problem(v), Some(Reason::Refused), "{v:?}");
    }
    assert!(usable_secret("abcdefgh\nabcdefgh\n"));
}

#[test]
fn a_tab_a_control_character_or_a_separator_is_refused() {
    for v in [
        "abcdefgh\tx",
        "abcd\tefgh",
        "abcdefgh\u{7}",
        "abcdefgh\u{1b}[0m",
        "abcdefgh\rabcdefgh",
        "abcdefgh\u{2028}abcdefgh",
        "abcdefgh\u{2029}abcdefgh",
        "abcdefgh\u{85}",
    ] {
        assert_eq!(value_problem(v), Some(Reason::Refused), "{v:?}");
    }
}

#[test]
fn a_nul_is_refused_before_any_other_reason() {
    for v in [
        "abcdefgh\0",
        "a\0",
        "\0",
        "abcdefgh\0abcdefgh",
        "\0abcdefgh",
    ] {
        assert_eq!(value_problem(v), Some(Reason::Refused), "{v:?}");
    }
    // NUL in a value that is also too long: still refused, not too long
    let mut long = "a".repeat(25_001);
    long.push('\0');
    assert_eq!(value_problem(&long), Some(Reason::Refused));
}

#[test]
fn length_caps_are_25000_characters_and_32768_bytes() {
    assert!(value_problem(&"a".repeat(25_000)).is_none());
    assert_eq!(value_problem(&"a".repeat(25_001)), Some(Reason::TooLong));
    assert_eq!(value_problem(&"a".repeat(32_768)), Some(Reason::TooLong));
    // 16,384 two-byte characters are exactly 32,768 bytes
    assert!(value_problem(&"\u{e9}".repeat(16_384)).is_none());
    let mut over = "\u{e9}".repeat(16_384);
    over.push('a');
    assert_eq!(value_problem(&over), Some(Reason::TooLong));
    // 25,000 two-byte characters: under the character cap, over the byte cap
    assert_eq!(
        value_problem(&"\u{e9}".repeat(25_000)),
        Some(Reason::TooLong)
    );
    // a long value made of short lines is too long, not too short
    let lines = vec!["abcdefgh"; 4000].join("\n");
    assert!(lines.chars().count() > 25_000);
    assert_eq!(value_problem(&lines), Some(Reason::TooLong));
}

#[test]
fn the_exporter_and_the_reader_share_one_rule() {
    // I8: a value passes only when `usable_secret` accepts it, it holds no NUL and fits the caps; and the
    // other way round. A deterministic sweep stands in for a property test (no property library here).
    let alphabet: Vec<char> = "abcdefgh0123 _-\t\n\r\0\u{7}\u{e9}\u{2028}\u{85}XYZ"
        .chars()
        .collect();
    let mut seed: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let mut accepted = 0;
    for i in 0..4000 {
        let len = (next() % 40) as usize + usize::from(i % 3 == 0) * 8;
        let v: String = (0..len)
            .map(|_| alphabet[(next() % alphabet.len() as u64) as usize])
            .collect();
        if v.is_empty() {
            continue;
        }
        let fits = v.chars().count() <= 25_000
            && v.len() <= 32_768
            && !v.contains('\0')
            && !v.ends_with('\n');
        let none = value_problem(&v).is_none();
        assert_eq!(none, usable_secret(&v) && fits, "{v:?}");
        accepted += usize::from(none);
    }
    assert!(
        accepted > 30,
        "the sweep never produced a usable value: {accepted}"
    );
}

// ---- T008: stdin pick (FR-014 to FR-016) ----

#[test]
fn pick_values_keeps_mapped_slots_in_map_order() {
    let map = pairs(&[(1, "NAME_ONE"), (3, "NAME_THREE"), (50, "NAME_LAST")]);
    let json = slots(&[
        (50, "valuefifty"),
        (1, "valueone1"),
        (3, "valuethree3"),
        (2, "valuetwo22"),
    ]);
    assert_eq!(
        shapes(pick_values(&map, &json)),
        [
            (1, "value:valueone1".to_string()),
            (3, "value:valuethree3".to_string()),
            (50, "value:valuefifty".to_string()),
        ]
    );
}

#[test]
fn pick_values_classifies_each_slot() {
    let long = "a".repeat(25_001);
    let map = pairs(&[(1, "A"), (2, "B"), (3, "C"), (4, "D"), (5, "E"), (6, "F")]);
    let json = slots(&[
        (1, ""),
        (3, "short77"),
        (4, "valuefour4\n"),
        (5, long.as_str()),
        (6, "valuesix66"),
    ]);
    assert_eq!(
        shapes(pick_values(&map, &json)),
        [
            (1, "skip".to_string()),
            (2, "skip".to_string()),
            (3, "bad:TooShort".to_string()),
            (4, "bad:Refused".to_string()),
            (5, "bad:TooLong".to_string()),
            (6, "value:valuesix66".to_string()),
        ]
    );
}

#[test]
fn an_unmapped_slot_and_other_keys_are_never_read() {
    let map = pairs(&[(1, "NAME_ONE")]);
    // slot 9 holds a value that `value_problem` would refuse; no key but a slot is looked at
    let json = "{\"EXPORT_01\":\"valueone1\",\"EXPORT_09\":\"bad\\u0000\",\"github_token\":\"ghp_FAKE_value_1\",\"export_01\":\"lower-case-1\",\"OTHER\":\"othervalue1\"}";
    assert_eq!(
        shapes(pick_values(&map, json)),
        [(1, "value:valueone1".to_string())]
    );
    // a mapped slot without a key is skipped even when a look-alike key holds a value
    let json = "{\"export_01\":\"lower-case-1\",\"EXPORT_1\":\"short-key-1\",\"github_token\":\"ghp_FAKE_value_1\"}";
    assert_eq!(shapes(pick_values(&map, json)), [(1, "skip".to_string())]);
    // `{}` is a readable input
    assert_eq!(shapes(pick_values(&map, "{}")), [(1, "skip".to_string())]);
}

#[test]
fn stdin_that_is_not_one_object_of_strings_is_unreadable() {
    let map = pairs(&[(1, "NAME_ONE")]);
    let over = format!("{{\"EXPORT_01\":\"{}\"}}", "a".repeat(1_048_576));
    for bad in [
        "",
        " ",
        "\n",
        "null",
        "[]",
        "[\"EXPORT_01\"]",
        "\"x\"",
        "5",
        "not json",
        "{",
        "{\"EXPORT_01\":}",
        "{\"EXPORT_01\":5}",
        "{\"EXPORT_01\":null}",
        "{\"EXPORT_01\":[\"valueone1\"]}",
        "{\"EXPORT_01\":{\"a\":\"valueone1\"}}",
        "{\"EXPORT_01\":true}",
        // a repeated key, mapped or not
        "{\"EXPORT_01\":\"valueone1\",\"EXPORT_01\":\"valueone2\"}",
        "{\"EXPORT_09\":\"valueone1\",\"EXPORT_09\":\"valueone1\"}",
        // a non-string value in a slot nobody maps
        "{\"EXPORT_01\":\"valueone1\",\"EXPORT_09\":7}",
        over.as_str(),
    ] {
        assert!(
            pick_values(&map, bad).is_err(),
            "accepted {:?}",
            &bad[..bad.len().min(60)]
        );
    }
    // exactly the cap in total is readable
    let pad = 1_048_576 - "{\"EXPORT_01\":\"\"}".len();
    let just = format!("{{\"EXPORT_01\":\"{}\"}}", "a".repeat(pad));
    assert_eq!(just.len(), 1_048_576);
    assert!(pick_values(&map, &just).is_ok());
}

// ---- T008: decide (FR-020, FR-021) ----

#[test]
fn decide_creates_edits_keeps_or_refuses() {
    assert_eq!(decide(&[], "NAME_ONE", "valueone1"), Action::Create);
    let other = [row("i1", "OTHER_KEY", "valueone1")];
    assert_eq!(decide(&other, "NAME_ONE", "valueone1"), Action::Create);
    let same = [row("i1", "NAME_ONE", "valueone1")];
    assert_eq!(decide(&same, "NAME_ONE", "valueone1"), Action::Same);
    let differs = [row("i1", "NAME_ONE", "valueone0")];
    assert_eq!(
        decide(&differs, "NAME_ONE", "valueone1"),
        Action::Edit("i1".to_string())
    );
    // the one match among other rows
    let mixed = [
        row("i0", "OTHER_KEY", "valueone1"),
        row("i2", "NAME_ONE", "old-value-1"),
        row("i3", "NAME_TWO", "valueone1"),
    ];
    assert_eq!(
        decide(&mixed, "NAME_ONE", "valueone1"),
        Action::Edit("i2".to_string())
    );
}

#[test]
fn decide_matches_the_whole_key_exactly_and_the_value_byte_for_byte() {
    for key in [
        "name_one",
        "NAME_ONE ",
        " NAME_ONE",
        "NAME_ONE2",
        "NAME_ON",
        "owner/name/NAME_ONE",
    ] {
        let rows = [row("i1", key, "valueone1")];
        assert_eq!(
            decide(&rows, "NAME_ONE", "valueone1"),
            Action::Create,
            "{key:?}"
        );
    }
    for stored in [
        "valueone1 ",
        " valueone1",
        "valueone1\n",
        "VALUEONE1",
        "valueone",
    ] {
        let rows = [row("i1", "NAME_ONE", stored)];
        assert_eq!(
            decide(&rows, "NAME_ONE", "valueone1"),
            Action::Edit("i1".to_string()),
            "{stored:?}"
        );
    }
}

#[test]
fn two_rows_with_the_name_are_ambiguous_whatever_their_values() {
    let equal = [
        row("i1", "NAME_ONE", "valueone1"),
        row("i2", "NAME_ONE", "valueone1"),
    ];
    assert_eq!(decide(&equal, "NAME_ONE", "valueone1"), Action::Ambiguous);
    let differ = [
        row("i1", "NAME_ONE", "a-value-11"),
        row("i2", "NAME_ONE", "b-value-22"),
    ];
    assert_eq!(decide(&differ, "NAME_ONE", "valueone1"), Action::Ambiguous);
    let three = [
        row("i1", "NAME_ONE", "a"),
        row("i2", "NAME_TWO", "b"),
        row("i3", "NAME_ONE", "c"),
        row("i4", "NAME_ONE", "d"),
    ];
    assert_eq!(decide(&three, "NAME_ONE", "valueone1"), Action::Ambiguous);
    // the other name has one row
    assert_eq!(decide(&three, "NAME_TWO", "b"), Action::Same);
}

// ---- T008: the entry's `secrets` (FR-013, I5) ----

#[test]
fn every_mapped_name_must_be_listed_by_the_entry() {
    let map = pairs(&[(1, "NAME_ONE"), (2, "NAME_TWO")]);
    assert_eq!(
        check_listed(&map, &strs(&["NAME_ONE", "NAME_TWO", "NAME_X"])),
        Ok(())
    );
    assert_eq!(check_listed(&map, &strs(&["NAME_ONE"])), Err(vec![2]));
    assert_eq!(check_listed(&map, &[]), Err(vec![1, 2]));
    // the whole name, byte for byte
    assert_eq!(
        check_listed(&map, &strs(&["name_one", "NAME_TWO"])),
        Err(vec![1])
    );
    assert_eq!(
        check_listed(&map, &strs(&["NAME_ONE ", "NAME_TWO"])),
        Err(vec![1])
    );
    assert_eq!(check_listed(&[], &[]), Ok(()));
    let many = pairs(&[(5, "A"), (9, "B"), (50, "C")]);
    assert_eq!(check_listed(&many, &strs(&["B"])), Err(vec![5, 50]));
}

// ---- T008: target project (FR-018, I15) ----

fn project_env(default: Option<&str>, docker: Option<&str>) -> impl Fn(&str) -> Option<String> {
    let (d, k) = (default.map(String::from), docker.map(String::from));
    move |name: &str| match name {
        "FACTORY_CI_BWS_PROJECT" => d.clone(),
        "FACTORY_CI_BWS_PROJECT_DOCKER" => k.clone(),
        _ => None,
    }
}

#[test]
fn the_target_is_the_pipeline_project_of_the_entry() {
    let env = project_env(Some(DEFAULT_PROJ), Some(DOCKER_PROJ));
    assert_eq!(target_project(false, &env), Some(DEFAULT_PROJ.to_string()));
    assert_eq!(target_project(true, &env), Some(DOCKER_PROJ.to_string()));
    // a missing or bad id for the chosen one is no project, whatever the other holds
    let no_docker = project_env(Some(DEFAULT_PROJ), None);
    assert_eq!(target_project(true, &no_docker), None);
    assert_eq!(
        target_project(false, &no_docker),
        Some(DEFAULT_PROJ.to_string())
    );
    let no_default = project_env(None, Some(DOCKER_PROJ));
    assert_eq!(target_project(false, &no_default), None);
    assert_eq!(
        target_project(true, &no_default),
        Some(DOCKER_PROJ.to_string())
    );
    let long65 = "a".repeat(65);
    for bad in [
        "",
        "-x",
        "--all",
        "a b",
        "a;b",
        "a/b",
        "a\nb",
        long65.as_str(),
    ] {
        let env = project_env(Some(bad), Some(bad));
        assert_eq!(target_project(false, &env), None, "{bad:?}");
        assert_eq!(target_project(true, &env), None, "{bad:?}");
    }
    // the unused variable is not judged
    let env = project_env(Some(DEFAULT_PROJ), Some("-bad"));
    assert_eq!(target_project(false, &env), Some(DEFAULT_PROJ.to_string()));
}

// ---- T008: counts (FR-025, I1) ----

#[test]
fn the_count_lines_have_the_exact_text() {
    let c = Counts {
        created: 1,
        updated: 2,
        unchanged: 3,
        skipped: 4,
        failed: 5,
    };
    assert_eq!(
        c.line(false),
        "created 1, updated 2, unchanged 3, skipped 4, failed 5"
    );
    assert_eq!(
        c.line(true),
        "dry run: would create 1, would update 2, unchanged 3, skipped 4, failed 5"
    );
    assert_eq!(c.total(), 15);
    let z = Counts::default();
    assert_eq!(
        z.line(false),
        "created 0, updated 0, unchanged 0, skipped 0, failed 0"
    );
    assert_eq!(z.total(), 0);
    // the log grammar prints exactly these lines
    for dry in [false, true] {
        let t = c.line(dry);
        assert_eq!(public_form("export", &t), Some(format!("[export] {t}")));
    }
}

// ---- the world: work dir, fixture checkout, stub `bws` and `git`, a fake GitHub API ----

/// The GitHub API: one answer for every request, the requests kept.
struct Api {
    url: String,
    server: Arc<tiny_http::Server>,
    seen: Arc<Mutex<Vec<(String, String)>>>,
    answer: Arc<Mutex<(u16, String)>>,
}

impl Drop for Api {
    fn drop(&mut self) {
        self.server.unblock();
    }
}

fn api() -> Api {
    let server = Arc::new(tiny_http::Server::http("127.0.0.1:0").unwrap());
    let port = server.server_addr().to_ip().unwrap().port();
    let seen: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let answer = Arc::new(Mutex::new((
        200u16,
        "{\"id\":42,\"default_branch\":\"main\"}".to_string(),
    )));
    let (srv, log, ans) = (server.clone(), seen.clone(), answer.clone());
    std::thread::spawn(move || {
        for rq in srv.incoming_requests() {
            let auth = rq
                .headers()
                .iter()
                .find(|h| h.field.to_string().eq_ignore_ascii_case("Authorization"))
                .map(|h| h.value.to_string())
                .unwrap_or_default();
            log.lock().unwrap().push((rq.url().to_string(), auth));
            let (code, body) = ans.lock().unwrap().clone();
            let _ = rq.respond(tiny_http::Response::from_string(body).with_status_code(code));
        }
    });
    Api {
        url: format!("http://127.0.0.1:{port}"),
        server,
        seen,
        answer,
    }
}

impl Api {
    fn set(&self, code: u16, body: &str) {
        *self.answer.lock().unwrap() = (code, body.to_string());
    }

    fn calls(&self) -> Vec<(String, String)> {
        self.seen.lock().unwrap().clone()
    }
}

/// The reader of standard input: it records that it was touched.
struct Stdin {
    data: Vec<u8>,
    pos: usize,
    touched: Arc<AtomicBool>,
    boom: bool,
}

impl Read for Stdin {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        self.touched.store(true, Ordering::SeqCst);
        assert!(!self.boom, "boom-panic-stdin");
        let n = (self.data.len() - self.pos).min(buf.len());
        buf[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
        self.pos += n;
        Ok(n)
    }
}

struct Call {
    token: String,
    args: Vec<String>,
}

impl Call {
    fn verb(&self) -> &str {
        self.args.get(1).map_or("", String::as_str)
    }
}

fn watch_text(repo: &str, owner: &str, listed: &[String]) -> String {
    let names: Vec<String> = listed.iter().map(|n| format!("\"{n}\"")).collect();
    let secrets = format!("[{}]", names.join(", "));
    format!(
        "[[watch]]\nrepo = \"{repo}\"\nid = 42\nbranches = [\"main\"]\nsecret_branches = [\"main\"]\nsecrets = {secrets}\n\n\
         [[watch]]\nrepo = \"{owner}/noid\"\nbranches = [\"main\"]\n\n\
         [[watch]]\nrepo = \"{owner}/docker\"\nid = 43\nbranches = [\"main\"]\nsecret_branches = [\"main\"]\nallow_docker = true\nsecrets = {secrets}\n\n\
         [[watch]]\nrepo = \"other/owned\"\nid = 44\nbranches = [\"main\"]\n"
    )
}

/// `[export]` text for slot, name pairs.
fn table(items: &[(usize, &str)]) -> String {
    let mut t = String::from("# a comment\n[export]\n");
    for (s, n) in items {
        t.push_str(&format!("EXPORT_{s:02} = \"{n}\"\n"));
    }
    t
}

/// Expected stdout lines, each with the `[export] ` prefix.
fn out(lines: &[&str]) -> String {
    lines.iter().map(|l| format!("[export] {l}\n")).collect()
}

struct X {
    root: PathBuf,
    work: PathBuf,
    fixture: PathBuf,
    api: Api,
    repo: String,
    owner: String,
    listed: Vec<String>,
    /// The text of `.factory-ci.toml` at the root and in `proj`.
    file: String,
    /// Rows of the target project: id, key, value.
    rows: Vec<(String, String, String)>,
    target_raw: Option<String>,
    /// Replaces the whole answer of the read-token list.
    read_raw: Option<String>,
    target_fail: Option<String>,
    read_fail: Option<String>,
    watch: Option<String>,
    /// A substring of the argv of a create or edit that must fail.
    write_fail: Option<String>,
    /// A pattern over `verb token args` of a `bws` call that hangs (the call is replaced by `sleep 5`).
    hang: Option<String>,
    /// The cap on one `bws` call, in milliseconds.
    bws_ms: u64,
    /// A git verb that must fail.
    git_fail: Option<String>,
    stdin: Vec<u8>,
    boom: bool,
    env: Vec<(String, String)>,
    touched: Arc<AtomicBool>,
    out: Buf,
    err: Buf,
}

impl X {
    fn new() -> X {
        let root = std::env::temp_dir().join(format!("fci-export-{}", random_id()));
        for d in ["work", "fixture/proj", "fixture/SECRETMARK_FOLDER"] {
            std::fs::create_dir_all(root.join(d)).unwrap();
        }
        let root = std::fs::canonicalize(&root).unwrap();
        let mut listed: Vec<String> = NAMES.iter().map(|n| n.to_string()).collect();
        listed
            .extend(["SECRETMARK_NAME1", "SECRETMARK_NAME2", "SECRETMARK_NAME3"].map(String::from));
        X {
            work: root.join("work"),
            fixture: root.join("fixture"),
            root,
            api: api(),
            repo: "owner/name".to_string(),
            owner: "owner".to_string(),
            listed,
            file: table(&[(1, "NAME_ONE"), (2, "NAME_TWO")]),
            rows: Vec::new(),
            target_raw: None,
            read_raw: None,
            target_fail: None,
            read_fail: None,
            watch: None,
            write_fail: None,
            hang: None,
            bws_ms: 5000,
            git_fail: None,
            stdin: slots(&[(1, "valueone1"), (2, "valuetwo2")]).into_bytes(),
            boom: false,
            env: Vec::new(),
            touched: Arc::default(),
            out: Buf::default(),
            err: Buf::default(),
        }
    }

    fn p(&self, name: &str) -> String {
        self.root.join(name).display().to_string()
    }

    fn json(&mut self, items: &[(usize, &str)]) {
        self.stdin = slots(items).into_bytes();
    }

    fn set_rows(&mut self, items: &[(&str, &str, &str)]) {
        self.rows = items
            .iter()
            .map(|(a, b, c)| (a.to_string(), b.to_string(), c.to_string()))
            .collect();
    }

    fn args(&self, entry: &str, extra: &[&str]) -> Vec<String> {
        let work = self.work.display().to_string();
        let mut a: Vec<String> = ["--entry", entry, "--work", work.as_str()]
            .iter()
            .map(|s| s.to_string())
            .collect();
        a.extend(extra.iter().map(|s| s.to_string()));
        a
    }

    fn script(&self, name: &str, text: &str) {
        let p = self.root.join(name);
        crate::fake::write_exec(&p, text);
    }

    fn scripts(&self) {
        let d = self.root.display().to_string();
        // the fixture is written once: a test may change it between two calls
        let made = self.root.join("fixture-made");
        if !made.exists() {
            for dir in ["", "proj/", "SECRETMARK_FOLDER/"] {
                std::fs::write(
                    self.fixture.join(format!("{dir}.factory-ci.toml")),
                    &self.file,
                )
                .unwrap();
            }
            std::fs::write(&made, "").unwrap();
        }
        let watch = self
            .watch
            .clone()
            .unwrap_or_else(|| watch_text(&self.repo, &self.owner, &self.listed));
        let mut read = vec![
            serde_json::json!({"id": "r1", "organizationId": "o", "projectId": "p", "key": "FACTORY_CI_REPOS", "value": watch, "note": "", "creationDate": "x", "revisionDate": "x"}),
            serde_json::json!({"id": "r2", "organizationId": "o", "projectId": "p", "key": "FACTORY_CI_TOKEN", "value": CLONE, "note": "", "creationDate": "x", "revisionDate": "x"}),
        ];
        for (k, v) in LOG_ROWS {
            read.push(serde_json::json!({"id": "r3", "organizationId": "o", "projectId": "p", "key": k, "value": v, "note": "", "creationDate": "x", "revisionDate": "x"}));
        }
        std::fs::write(
            self.root.join("read.out"),
            self.read_raw
                .clone()
                .unwrap_or_else(|| serde_json::Value::Array(read).to_string()),
        )
        .unwrap();
        let target: Vec<_> = self
            .rows
            .iter()
            .map(|(id, k, v)| serde_json::json!({"id": id, "organizationId": "o", "projectId": "p", "key": k, "value": v, "note": "", "creationDate": "x", "revisionDate": "x"}))
            .collect();
        let target = self
            .target_raw
            .clone()
            .unwrap_or_else(|| serde_json::Value::Array(target).to_string());
        std::fs::write(self.root.join("target.out"), target).unwrap();
        for (name, text) in [
            ("read.fail", &self.read_fail),
            ("target.fail", &self.target_fail),
            ("write.fail", &self.write_fail),
            ("git.fail", &self.git_fail),
            ("hang", &self.hang),
        ] {
            if let Some(t) = text {
                std::fs::write(self.root.join(name), t).unwrap();
            }
        }
        let bws = "#!/bin/sh\nd='@D@'\nprintf '%s\\n' \"$BWS_ACCESS_TOKEN\" \"$@\" '=====' >> \"$d/bws.calls\"\n\
            e=$(/usr/bin/env); printf '%s\\n=====\\n' \"$e\" >> \"$d/bws.envs\"\n\
            if [ -f \"$d/hang\" ]; then case \"$2 $BWS_ACCESS_TOKEN $*\" in *\"$(cat \"$d/hang\")\"*) exec sleep 5;; esac; fi\n\
            case \"$2\" in\n  list)\n    if [ \"$BWS_ACCESS_TOKEN\" = '@READ@' ]; then f=read; else f=target; fi\n\
            \x20   if [ -f \"$d/$f.fail\" ]; then cat \"$d/$f.fail\" >&2; exit 1; fi\n    cat \"$d/$f.out\";;\n\
            \x20 create|edit)\n    echo \"SECRETMARK-BWSOUT $*\"\n    echo \"SECRETMARK-BWSERR $*\" >&2\n\
            \x20   if [ -f \"$d/write.fail\" ]; then case \"$*\" in *\"$(cat \"$d/write.fail\")\"*) exit 1;; esac; fi;;\nesac\nexit 0\n"
            .replace("@D@", &d)
            .replace("@READ@", READ);
        self.script("bws.sh", &bws);
        let git = "#!/bin/sh\nd='@D@'\nprintf '%s\\n' \"$@\" '=====' >> \"$d/git.calls\"\n\
            e=$(/usr/bin/env); printf '%s\\n=====\\n' \"$e\" >> \"$d/git.envs\"\necho 'SECRETMARK-GITERR' >&2\n\
            if [ -f \"$d/git.fail\" ]; then case \" $* \" in *\" $(cat \"$d/git.fail\") \"*) echo 'SECRETMARK-GITFAIL' >&2; exit 1;; esac; fi\n\
            dir=\"\"; prev=\"\"; last=\"\"\nfor a in \"$@\"; do [ \"$prev\" = -C ] && dir=\"$a\"; prev=\"$a\"; last=\"$a\"; done\n\
            case \" $* \" in\n  *\" init \"*) mkdir -p \"$last\"; exit 0;;\n  *\" rev-parse \"*) echo @SHA@; exit 0;;\n  *\" checkout \"*) cp -a '@FIX@'/. \"$dir\"/; exit 0;;\nesac\nexit 0\n"
            .replace("@D@", &d)
            .replace("@SHA@", SHA)
            .replace("@FIX@", &self.fixture.display().to_string());
        self.script("git.sh", &git);
    }

    fn seams(&self) -> Seams {
        Seams {
            bws: self.p("bws.sh"),
            bw_list: "/nonexistent/bw-list".to_string(),
            engine: "/nonexistent/docker".to_string(),
            git: self.p("git.sh"),
            clone_base: "file:///nonexistent/base".to_string(),
            protocol: "file".to_string(),
            api_base: self.api.url.clone(),
            remove_work: true,
            limits: Limits {
                bws: Duration::from_millis(self.bws_ms),
                probe: Duration::from_secs(2),
                fetch: Duration::from_secs(20),
                identity: Duration::from_secs(3),
            },
        }
    }

    fn go(&self, args: &[String]) -> i32 {
        self.scripts();
        let mut pairs: Vec<(String, String)> = vec![
            ("GITHUB_REPOSITORY_OWNER".to_string(), self.owner.clone()),
            (
                "FACTORY_CI_BWS_PROJECT".to_string(),
                DEFAULT_PROJ.to_string(),
            ),
            (
                "FACTORY_CI_BWS_PROJECT_DOCKER".to_string(),
                DOCKER_PROJ.to_string(),
            ),
        ];
        for (k, v) in &self.env {
            pairs.retain(|(n, _)| n != k);
            pairs.push((k.clone(), v.clone()));
        }
        let env = move |k: &str| {
            pairs
                .iter()
                .find(|(n, v)| n == k && !v.is_empty())
                .map(|(_, v)| v.clone())
        };
        let stdin = Stdin {
            data: self.stdin.clone(),
            pos: 0,
            touched: self.touched.clone(),
            boom: self.boom,
        };
        run(
            args,
            (READ, WRITE),
            &env,
            Box::new(stdin),
            &self.seams(),
            Box::new(self.out.clone()),
            Box::new(self.err.clone()),
        )
    }

    fn ok(&self) -> i32 {
        self.go(&self.args("1", &[]))
    }

    fn blocks(&self, file: &str) -> Vec<Vec<String>> {
        let text = std::fs::read_to_string(self.root.join(file)).unwrap_or_default();
        text.split("=====\n")
            .map(|c| c.lines().map(String::from).collect::<Vec<_>>())
            .filter(|c: &Vec<String>| !c.is_empty())
            .collect()
    }

    fn text(&self, file: &str) -> String {
        std::fs::read_to_string(self.root.join(file)).unwrap_or_default()
    }

    fn calls(&self) -> Vec<Call> {
        self.blocks("bws.calls")
            .into_iter()
            .map(|mut b| Call {
                token: b.remove(0),
                args: b,
            })
            .collect()
    }

    fn envs(&self) -> Vec<String> {
        self.blocks("bws.envs")
            .into_iter()
            .map(|b| b.join("\n"))
            .collect()
    }

    fn writes(&self) -> Vec<Call> {
        self.calls()
            .into_iter()
            .filter(|c| matches!(c.verb(), "create" | "edit"))
            .collect()
    }

    fn target_lists(&self) -> Vec<Call> {
        self.calls()
            .into_iter()
            .filter(|c| c.token == WRITE && c.verb() == "list")
            .collect()
    }

    fn gits(&self) -> usize {
        self.blocks("git.calls").len()
    }

    /// Every outside call: `bws`, `git` and the API.
    fn outside(&self) -> usize {
        self.calls().len() + self.gits() + self.api.calls().len()
    }

    fn stdout(&self) -> String {
        self.out.text()
    }

    fn stderr(&self) -> String {
        self.err.text()
    }

    fn touched(&self) -> bool {
        self.touched.load(Ordering::SeqCst)
    }

    fn work_entries(&self) -> usize {
        std::fs::read_dir(&self.work).map_or(0, |d| d.count())
    }

    /// Stdout lines that are not the `entry N` line.
    fn detail(&self) -> String {
        self.stdout()
            .lines()
            .filter(|l| !l.starts_with("[export] entry "))
            .map(|l| format!("{l}\n"))
            .collect()
    }
}

impl Drop for X {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// Every line is in the closed grammar: stdout lines are `[export]` lines `public_form` accepts, stderr lines
/// are fixed faults.
fn assert_public(x: &X) {
    for l in x.stdout().lines() {
        let rest = l
            .strip_prefix("[export] ")
            .unwrap_or_else(|| panic!("stdout: {l:?}"));
        assert!(
            public_form("export", rest).is_some(),
            "stdout line outside the grammar: {l:?}"
        );
    }
    for l in x.stderr().lines() {
        let rest = l
            .strip_prefix("[runner] ")
            .unwrap_or_else(|| panic!("stderr: {l:?}"));
        assert!(
            FAULTS.contains(&rest),
            "stderr line outside the fixed list: {l:?}"
        );
    }
}

fn fault(x: &X, code: i32, text: &str) {
    assert_eq!(code, 1, "{}", x.stderr());
    assert_eq!(x.stderr(), format!("[runner] {text}\n"));
    assert!(
        !x.stdout().contains("created ") && !x.stdout().contains("dry run"),
        "a count line after a fault: {}",
        x.stdout()
    );
    assert!(x.writes().is_empty(), "a write after `{text}`");
    assert_eq!(
        x.work_entries(),
        0,
        "the checkout was left behind after `{text}`"
    );
    assert_public(x);
}

// ---- T009: US1, SC-002 (FR-019 to FR-025) ----

#[test]
fn two_new_names_are_created_in_the_pipeline_project() {
    let x = X::new();
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "created 2, updated 0, unchanged 0, skipped 0, failed 0"
        ])
    );
    assert_eq!(x.stderr(), "");
    let w = x.writes();
    assert_eq!(w.len(), 2);
    assert_eq!(
        w[0].args,
        [
            "secret",
            "create",
            "-o",
            "none",
            "--",
            "NAME_ONE",
            "valueone1",
            DEFAULT_PROJ
        ]
    );
    assert_eq!(
        w[1].args,
        [
            "secret",
            "create",
            "-o",
            "none",
            "--",
            "NAME_TWO",
            "valuetwo2",
            DEFAULT_PROJ
        ]
    );
    assert!(w.iter().all(|c| c.token == WRITE));
    let l = x.target_lists();
    assert_eq!(l.len(), 1);
    assert_eq!(l[0].args, ["secret", "list", DEFAULT_PROJ, "-o", "json"]);
    let all = x.calls();
    let listed = all
        .iter()
        .position(|c| c.token == WRITE && c.verb() == "list")
        .unwrap();
    let first_write = all.iter().position(|c| c.verb() == "create").unwrap();
    assert!(listed < first_write, "a write before the target list");
    assert!(x.touched());
    assert_eq!(x.work_entries(), 0);
    assert_public(&x);
}

#[test]
fn a_second_run_with_the_same_values_writes_nothing() {
    // SC-002, I4
    let mut x = X::new();
    x.set_rows(&[
        ("id1", "NAME_ONE", "valueone1"),
        ("id2", "NAME_TWO", "valuetwo2"),
    ]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "created 0, updated 0, unchanged 2, skipped 0, failed 0"
        ])
    );
    assert!(x.writes().is_empty());
    assert_public(&x);
}

#[test]
fn one_changed_value_is_an_edit_and_needs_no_flag() {
    let mut x = X::new();
    x.set_rows(&[
        ("id1", "NAME_ONE", "valueone1"),
        ("id2", "NAME_TWO", "old-value-2"),
    ]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "created 0, updated 1, unchanged 1, skipped 0, failed 0"
        ])
    );
    let w = x.writes();
    assert_eq!(w.len(), 1);
    assert_eq!(
        w[0].args,
        [
            "secret",
            "edit",
            "--value=valuetwo2",
            "-o",
            "none",
            "--",
            "id2"
        ]
    );
    assert_eq!(w[0].token, WRITE);
}

#[test]
fn a_key_no_slot_maps_to_is_untouched_and_nothing_is_deleted() {
    // US1.4, I2
    let mut x = X::new();
    x.set_rows(&[
        ("id9", "UNMAPPED_KEY", "valueunmapped"),
        ("id1", "NAME_ONE", "valueone1"),
    ]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    for c in x.calls() {
        assert!(
            !c.args
                .iter()
                .any(|a| a.contains("UNMAPPED_KEY") || a == "id9"),
            "{:?}",
            c.args
        );
        assert!(
            matches!(c.verb(), "list" | "create" | "edit"),
            "a call that is not a list, create or edit: {:?}",
            c.args
        );
        assert!(!c.args.iter().any(|a| a == "delete"));
    }
}

#[test]
fn two_names_that_differ_only_in_case_are_two_keys() {
    let mut x = X::new();
    x.set_rows(&[("id1", "name_one", "valueone1")]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    assert_eq!(x.writes().len(), 2, "a lower case key is not the name");
    assert!(x.writes().iter().all(|c| c.verb() == "create"));
}

#[test]
fn the_target_list_is_read_with_the_write_token_after_the_watch_list() {
    let x = X::new();
    x.ok();
    let all = x.calls();
    assert_eq!(all[0].token, READ);
    assert_eq!(all[0].args[..2], ["secret", "list"]);
    assert_eq!(all[0].args[2], DEFAULT_PROJ);
}

#[test]
fn twenty_slots_all_mapped_are_created() {
    // 50 slots pass `parse_export`; an entry lists at most 20 secrets (`watch.rs` MAX_LIST), so 20 is the largest run
    let mut x = X::new();
    x.listed = (1..=20).map(|i| format!("SLOT_NAME_{i:02}")).collect();
    let names: Vec<String> = x.listed.clone();
    let map: Vec<(usize, &str)> = names
        .iter()
        .enumerate()
        .map(|(i, n)| (i + 1, n.as_str()))
        .collect();
    x.file = table(&map);
    let values: Vec<String> = (1..=20).map(|i| format!("slotvalue-{i:02}")).collect();
    let json: Vec<(usize, &str)> = values
        .iter()
        .enumerate()
        .map(|(i, v)| (i + 1, v.as_str()))
        .collect();
    x.json(&json);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "created 20, updated 0, unchanged 0, skipped 0, failed 0"
        ])
    );
    assert_eq!(x.writes().len(), 20);
}

// ---- T009: US2, values (FR-015, FR-017, FR-021, FR-023) ----

#[test]
fn an_empty_or_missing_slot_is_skipped_and_the_exit_stays_0() {
    for json in [
        slots(&[(1, "valueone1"), (2, "")]),
        slots(&[(1, "valueone1")]),
        "{\"EXPORT_01\":\"valueone1\"}".to_string(),
    ] {
        let mut x = X::new();
        x.stdin = json.into_bytes();
        assert_eq!(x.ok(), 0, "{}", x.stderr());
        assert_eq!(
            x.stdout(),
            out(&[
                "entry 1",
                "slot 02: empty",
                "created 1, updated 0, unchanged 0, skipped 1, failed 0"
            ])
        );
        assert_eq!(x.writes().len(), 1);
        assert_public(&x);
    }
}

#[test]
fn a_bad_value_fails_its_slot_and_the_others_go_on() {
    // US2.4: seven slots, five bad values, two good
    let mut x = X::new();
    x.file = table(&[
        (1, "NAME_ONE"),
        (2, "NAME_TWO"),
        (3, "NAME_THREE"),
        (4, "NAME_FOUR"),
        (5, "NAME_FIVE"),
        (6, "NAME_SIX"),
        (7, "NAME_SEVEN"),
    ]);
    let long = "a".repeat(25_001);
    x.json(&[
        (1, "valueone1"),
        (2, "short77"),
        (3, "valuethree3\n"),
        (4, "valuefour\t4"),
        (5, long.as_str()),
        (6, "valuesix\u{0}6"),
        (7, "valueseven7"),
    ]);
    assert_eq!(x.ok(), 1, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "slot 02: too short",
            "slot 03: refused",
            "slot 04: refused",
            "slot 05: too long",
            "slot 06: refused",
            "created 2, updated 0, unchanged 0, skipped 0, failed 5"
        ])
    );
    let keys: Vec<String> = x.writes().iter().map(|c| c.args[5].clone()).collect();
    assert_eq!(keys, ["NAME_ONE", "NAME_SEVEN"]);
    assert_public(&x);
}

#[test]
fn two_stored_keys_of_one_name_fail_the_slot_and_nothing_is_written_for_it() {
    let mut x = X::new();
    x.set_rows(&[
        ("id1", "NAME_ONE", "a-value-11"),
        ("id2", "NAME_ONE", "valueone1"),
    ]);
    assert_eq!(x.ok(), 1, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "slot 01: ambiguous",
            "created 1, updated 0, unchanged 0, skipped 0, failed 1"
        ])
    );
    let w = x.writes();
    assert_eq!(w.len(), 1);
    assert!(w[0].args.iter().any(|a| a == "NAME_TWO"));
    assert!(!x.text("bws.calls").contains("id1") && !x.text("bws.calls").contains("id2"));
}

#[test]
fn a_failed_write_counts_failed_the_rest_go_on_and_it_is_not_retried() {
    for verb in ["create", "edit"] {
        let mut x = X::new();
        if verb == "edit" {
            x.set_rows(&[
                ("id1", "NAME_ONE", "old-value-1"),
                ("id2", "NAME_TWO", "old-value-2"),
            ]);
            x.write_fail = Some("--value=valueone1".to_string());
        } else {
            x.write_fail = Some("NAME_ONE".to_string());
        }
        assert_eq!(x.ok(), 1, "{verb}: {}", x.stderr());
        assert_eq!(
            x.stdout(),
            out(&[
                "entry 1",
                "slot 01: write failed",
                if verb == "edit" {
                    "created 0, updated 1, unchanged 0, skipped 0, failed 1"
                } else {
                    "created 1, updated 0, unchanged 0, skipped 0, failed 1"
                }
            ]),
            "{verb}"
        );
        let first: Vec<_> = x
            .writes()
            .into_iter()
            .filter(|c| c.args.iter().any(|a| a.contains("valueone1")))
            .collect();
        assert_eq!(first.len(), 1, "{verb}: the failed write was repeated");
        assert_eq!(x.writes().len(), 2, "{verb}: the second slot did not go on");
        assert_public(&x);
    }
}

// ---- T009: US3, dry run (FR-024, I7) ----

#[test]
fn a_dry_run_lists_once_and_writes_nothing() {
    let mut x = X::new();
    x.file = table(&[(1, "NAME_ONE"), (2, "NAME_TWO"), (3, "NAME_THREE")]);
    x.json(&[(1, "valueone1"), (2, "valuetwo2"), (3, "valuethree3")]);
    x.set_rows(&[
        ("id2", "NAME_TWO", "old-value-2"),
        ("id3", "NAME_THREE", "valuethree3"),
    ]);
    let code = x.go(&x.args("1", &["--dry-run"]));
    assert_eq!(code, 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "dry run: would create 1, would update 1, unchanged 1, skipped 0, failed 0"
        ])
    );
    assert!(x.writes().is_empty());
    assert_eq!(x.target_lists().len(), 1);
    assert_public(&x);
    // the flag works in any position
    let x = X::new();
    let work = x.work.display().to_string();
    let a = ["--dry-run", "--entry", "1", "--work", work.as_str()].map(String::from);
    assert_eq!(x.go(&a), 0, "{}", x.stderr());
    assert!(x.stdout().contains("dry run: would create 2"));
    assert!(x.writes().is_empty());
}

#[test]
fn a_dry_run_with_a_failed_slot_exits_1() {
    let mut x = X::new();
    x.json(&[(1, "valueone1"), (2, "short77")]);
    let code = x.go(&x.args("1", &["--dry-run"]));
    assert_eq!(code, 1);
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "slot 02: too short",
            "dry run: would create 1, would update 0, unchanged 0, skipped 0, failed 1"
        ])
    );
    assert!(x.writes().is_empty());
}

// ---- T009: target project (FR-018, I15) ----

#[test]
fn an_allow_docker_entry_writes_to_the_docker_project() {
    // US1.5
    let x = X::new();
    x.api.set(200, "{\"id\":43,\"default_branch\":\"main\"}");
    assert_eq!(x.go(&x.args("3", &[])), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 3",
            "created 2, updated 0, unchanged 0, skipped 0, failed 0"
        ])
    );
    let l = x.target_lists();
    assert_eq!(l.len(), 1);
    assert_eq!(l[0].args[2], DOCKER_PROJ);
    for c in x.writes() {
        assert_eq!(c.args.last().map(String::as_str), Some(DOCKER_PROJ));
        assert_eq!(c.token, WRITE);
    }
    // the watch list and the clone token still come from the default project
    for c in x.calls().iter().filter(|c| c.token == READ) {
        assert_eq!(c.args[2], DEFAULT_PROJ, "{:?}", c.args);
    }
    // the default entry never touches the docker project
    let x = X::new();
    assert_eq!(x.ok(), 0);
    assert!(!x.text("bws.calls").contains(DOCKER_PROJ));
}

#[test]
fn a_missing_or_bad_project_for_the_chosen_target_stops_before_any_write() {
    let cases: Vec<(&str, Vec<(&str, &str)>, &str)> = vec![
        (
            "3",
            vec![("FACTORY_CI_BWS_PROJECT_DOCKER", "")],
            "docker unset",
        ),
        (
            "3",
            vec![("FACTORY_CI_BWS_PROJECT_DOCKER", "-x")],
            "docker bad",
        ),
        (
            "3",
            vec![("FACTORY_CI_BWS_PROJECT_DOCKER", "a b")],
            "docker space",
        ),
        ("1", vec![("FACTORY_CI_BWS_PROJECT", "")], "default unset"),
    ];
    for (entry, env, why) in cases {
        let mut x = X::new();
        x.api.set(
            200,
            if entry == "3" {
                "{\"id\":43,\"default_branch\":\"main\"}"
            } else {
                "{\"id\":42,\"default_branch\":\"main\"}"
            },
        );
        x.env = env
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        let code = x.go(&x.args(entry, &[]));
        fault(&x, code, "export project unusable");
        assert!(x.target_lists().is_empty(), "{why}");
    }
}

// ---- T009: token per call (FR-019, I12) ----

#[test]
fn no_bws_call_carries_both_tokens_and_each_group_uses_its_own() {
    let mut x = X::new();
    x.set_rows(&[("id2", "NAME_TWO", "old-value-2")]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    let (calls, envs) = (x.calls(), x.envs());
    assert!(calls.len() >= 4, "{}", calls.len());
    assert_eq!(calls.len(), envs.len());
    for (c, env) in calls.iter().zip(&envs) {
        assert!(
            env.lines()
                .any(|l| l == format!("BWS_ACCESS_TOKEN={}", c.token)),
            "{env}"
        );
        let other = if c.token == READ { WRITE } else { READ };
        assert!(!env.contains(other), "a call carries both tokens: {env}");
        assert!(!env.contains("BWS_ACCESS_TOKEN_EXPORT"), "{env}");
        assert!(
            !c.args.iter().any(|a| a.contains(READ) || a.contains(WRITE)),
            "token in argv"
        );
        match c.token.as_str() {
            READ => assert_eq!(c.verb(), "list", "{:?}", c.args),
            WRITE => {}
            other => panic!("a token that is neither: {other}"),
        }
    }
    assert_eq!(calls[0].token, READ);
    assert!(calls
        .iter()
        .filter(|c| c.token == READ)
        .all(|c| c.verb() == "list"));
    assert!(calls
        .iter()
        .filter(|c| matches!(c.verb(), "create" | "edit"))
        .all(|c| c.token == WRITE));
    // nothing else in the process tree holds a store token
    let genv = x.text("git.envs");
    assert!(
        !genv.contains(READ) && !genv.contains(WRITE),
        "a token in the git environment"
    );
    assert!(!x.text("git.calls").contains(READ) && !x.text("git.calls").contains(WRITE));
}

// ---- T009: US2.1, US2.2: entry resolution (FR-004, FR-006, FR-007, I11) ----

#[test]
fn an_entry_that_is_not_usable_stops_before_git_the_api_and_any_write() {
    // entry 9 is past the end, entry 2 has no id, entry 4 belongs to another owner
    for entry in ["9", "2", "4", "100"] {
        let x = X::new();
        let code = x.go(&x.args(entry, &[]));
        fault(&x, code, "repository not in the watch list");
        assert_eq!(x.gits(), 0, "{entry}: git was called");
        assert!(x.api.calls().is_empty(), "{entry}: the API was called");
        assert!(!x.touched(), "{entry}: stdin was read");
        assert!(
            x.calls().iter().all(|c| c.token == READ),
            "{entry}: a write-token call"
        );
    }
}

#[test]
fn the_owner_rule_uses_the_owner_variable() {
    let mut x = X::new();
    x.env = vec![(
        "GITHUB_REPOSITORY_OWNER".to_string(),
        "someoneelse".to_string(),
    )];
    let code = x.go(&x.args("1", &[]));
    assert_eq!(code, 1);
    assert_eq!(x.gits(), 0);
    assert!(x.writes().is_empty());
    assert_public(&x);
    assert_eq!(x.work_entries(), 0);
}

#[test]
fn a_read_list_without_the_clone_token_is_a_fixed_line_and_nothing_runs() {
    // `parse_list` fails with a count or unusable-value error: one fixed fault, never empty output
    let rows = |drop: &str, value: &str| {
        let mut v = vec![("FACTORY_CI_REPOS", "x"), ("FACTORY_CI_TOKEN", CLONE)];
        v.extend(LOG_ROWS);
        v.retain(|(k, _)| *k != drop);
        let list: Vec<_> = v
            .iter()
            .map(|(k, val)| {
                let shown = if *k == "FACTORY_CI_TOKEN" && drop.is_empty() {
                    value
                } else {
                    *val
                };
                serde_json::json!({"id": "r", "key": k, "value": shown})
            })
            .collect();
        serde_json::Value::Array(list).to_string()
    };
    for raw in [rows("FACTORY_CI_TOKEN", ""), rows("", "abc")] {
        let mut x = X::new();
        x.read_raw = Some(raw);
        let code = x.go(&x.args("1", &[]));
        fault(&x, code, "secret store unreachable");
        assert_eq!(x.gits(), 0);
        assert!(!x.touched());
    }
}

#[test]
fn the_watch_list_faults_are_fixed_lines_and_stop_everything() {
    // no list row, a list that is not TOML, the store refusing the token, the store down
    let mut x = X::new();
    x.watch = Some("not = = toml".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "watch list unusable");
    assert_eq!(x.gits(), 0);
    let mut x = X::new();
    x.read_fail = Some("Error: 401 Unauthorized".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "secret store rejected the access token");
    assert_eq!(x.gits(), 0);
    assert_eq!(x.calls().len(), 1);
    let mut x = X::new();
    x.read_fail = Some("Error: connection refused".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "secret store unreachable");
    assert_eq!(x.gits(), 0);
    assert!(!x.touched());
}

// ---- T009: identity, clone, file (FR-008, FR-011) ----

#[test]
fn the_default_branch_is_fetched_with_the_clone_token() {
    let x = X::new();
    x.api.set(200, "{\"id\":42,\"default_branch\":\"trunk\"}");
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    let calls = x.api.calls();
    assert_eq!(calls.len(), 1);
    assert_eq!(
        calls[0],
        ("/repos/owner/name".to_string(), format!("Bearer {CLONE}"))
    );
    let fetch = x
        .blocks("git.calls")
        .into_iter()
        .find(|c| c.iter().any(|a| a == "fetch"))
        .expect("git fetch");
    assert!(fetch.iter().any(|a| a == "refs/heads/trunk"), "{fetch:?}");
    assert!(!fetch.iter().any(|a| a == "refs/heads/main"));
    assert!(
        fetch.iter().any(|a| a.ends_with("/owner/name.git")),
        "{fetch:?}"
    );
    assert!(
        !fetch.iter().any(|a| a.contains(CLONE)),
        "the token is in argv"
    );
    let want = format!(
        "GIT_CONFIG_VALUE_0=Authorization: basic {}",
        base64(format!("x-access-token:{CLONE}").as_bytes())
    );
    assert!(x.text("git.envs").lines().any(|l| l == want));
}

#[test]
fn an_identity_or_clone_fault_is_a_fixed_line_and_leaves_nothing() {
    for body in [
        "{\"id\":99,\"default_branch\":\"main\"}",
        "{\"id\":42,\"default_branch\":\"\"}",
        "{\"id\":42,\"default_branch\":\"../x\"}",
        "{\"id\":42}",
        "not json",
    ] {
        let x = X::new();
        x.api.set(200, body);
        let code = x.go(&x.args("1", &[]));
        fault(&x, code, "repository identity check failed");
        assert!(!x.touched(), "{body}");
        assert_eq!(x.gits(), 0, "{body}: git ran after a bad identity");
    }
    let x = X::new();
    x.api.set(404, "{}");
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "repository identity check failed");
    for verb in ["fetch", "init", "checkout"] {
        let mut x = X::new();
        x.git_fail = Some(verb.to_string());
        let code = x.go(&x.args("1", &[]));
        fault(&x, code, "clone failed");
        assert!(!x.touched(), "{verb}");
    }
}

#[test]
fn a_file_problem_is_a_fixed_line_before_stdin_is_read() {
    // the third column is the slot lines the contract names; None leaves the lines to `assert_public`
    let cases: Vec<(&str, &str, Option<Vec<&str>>)> = vec![
        (
            "no export table",
            "[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\n",
            Some(vec![]),
        ),
        ("no export table", "", Some(vec![])),
        ("export list is empty", "[export]\n", Some(vec![])),
        (
            "export list refused",
            "[export]\nOTHER = \"NAME_ONE\"\n",
            Some(vec![]),
        ),
        (
            "export list refused",
            "[export]\nEXPORT_51 = \"NAME_ONE\"\n",
            Some(vec![]),
        ),
        ("export list refused", "[export]\nEXPORT_01 = 5\n", None),
        (
            "export list refused",
            "[export]\nEXPORT_01 = \"BWS_X\"\n",
            Some(vec!["slot 01: bad name"]),
        ),
        (
            "export list refused",
            "[export]\nEXPORT_01 = \"name_one\"\n",
            Some(vec!["slot 01: bad name"]),
        ),
        (
            "export list refused",
            "extra = 1\n[export]\nEXPORT_01 = \"NAME_ONE\"\n",
            None,
        ),
        (
            "export list refused",
            "[export]\nEXPORT_01 = \"NAME_ONE\"\nEXPORT_01 = \"NAME_TWO\"\n",
            None,
        ),
    ];
    for (text, file, slot_lines) in cases {
        let mut x = X::new();
        x.file = file.to_string();
        let code = x.go(&x.args("1", &[]));
        fault(&x, code, text);
        assert!(!x.touched(), "{file:?}: stdin was read");
        if let Some(lines) = slot_lines {
            let want: String = lines.iter().map(|l| format!("[export] {l}\n")).collect();
            assert_eq!(x.detail(), want, "{file:?}");
        }
    }
    // repeated name: a slot line for the repeat, no name
    let mut x = X::new();
    x.file = table(&[(1, "NAME_ONE"), (2, "NAME_ONE")]);
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "export list refused");
    assert!(x.detail().contains(": repeated name\n"), "{}", x.detail());
    assert!(!x.touched());
}

#[test]
fn a_missing_file_a_symlink_and_a_bad_encoding_are_fixed_lines_without_the_os_text() {
    let x = X::new();
    // the stub checkout copies the fixture, so remove the file from it
    x.scripts();
    std::fs::remove_file(x.fixture.join(".factory-ci.toml")).unwrap();
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "no .factory-ci.toml");
    assert!(!x.touched());
    let x = X::new();
    x.scripts();
    std::fs::remove_file(x.fixture.join(".factory-ci.toml")).unwrap();
    std::os::unix::fs::symlink("/etc/passwd", x.fixture.join(".factory-ci.toml")).unwrap();
    let code = x.go(&x.args("1", &[]));
    assert_eq!(code, 1);
    assert_eq!(x.stderr().lines().count(), 1, "{}", x.stderr());
    assert!(
        !x.stderr().contains("passwd") && !x.stderr().contains("symlink"),
        "{}",
        x.stderr()
    );
    assert!(!x.touched());
    assert_public(&x);
    assert_eq!(x.work_entries(), 0);
    let x = X::new();
    x.scripts();
    std::fs::write(x.fixture.join(".factory-ci.toml"), [b'[', b'e', 0xff, 0xfe]).unwrap();
    let code = x.go(&x.args("1", &[]));
    assert_eq!(code, 1);
    assert_eq!(x.stderr().lines().count(), 1);
    assert!(!x.touched());
    assert_public(&x);
    assert_eq!(x.work_entries(), 0);
    // over 256 KiB
    let x = X::new();
    x.scripts();
    let big = format!(
        "{}\n# {}\n",
        table(&[(1, "NAME_ONE")]),
        "x".repeat(300 * 1024)
    );
    std::fs::write(x.fixture.join(".factory-ci.toml"), big).unwrap();
    let code = x.go(&x.args("1", &[]));
    assert_eq!(code, 1);
    assert!(!x.touched());
    assert_public(&x);
}

#[test]
fn a_file_with_only_an_export_table_is_enough() {
    // FR-012: no `no steps defined`
    let mut x = X::new();
    x.file = "[export]\nEXPORT_01 = \"NAME_ONE\"\n".to_string();
    x.json(&[(1, "valueone1")]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "created 1, updated 0, unchanged 0, skipped 0, failed 0"
        ])
    );
    // and a file with steps and a table reads the same
    let mut x = X::new();
    x.file = format!(
        "[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\n\n{}",
        table(&[(1, "NAME_ONE")])
    );
    x.json(&[(1, "valueone1")]);
    assert_eq!(x.ok(), 0, "{}", x.stderr());
}

// ---- T009: the entry's `secrets` gate (FR-013, I5) ----

#[test]
fn a_name_the_entry_does_not_list_refuses_the_whole_list_before_stdin() {
    let mut x = X::new();
    x.file = table(&[
        (1, "NAME_ONE"),
        (2, "NAME_NOT_LISTED"),
        (3, "NAME_TWO"),
        (4, "NAME_ALSO_NOT"),
    ]);
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "export list refused");
    assert_eq!(
        x.detail(),
        out(&["slot 02: not allowed", "slot 04: not allowed"])
    );
    assert!(!x.touched(), "stdin was read before the list was accepted");
    assert!(
        x.calls().iter().all(|c| c.token == READ),
        "a write-token call"
    );
    // an entry that lists nothing refuses every name
    let mut y = X::new();
    y.listed = Vec::new();
    let code = y.go(&y.args("1", &[]));
    fault(&y, code, "export list refused");
    assert_eq!(
        y.detail(),
        out(&["slot 01: not allowed", "slot 02: not allowed"])
    );
    assert!(!y.touched());
}

// ---- T009: stdin (FR-014) ----

#[test]
fn stdin_that_cannot_be_read_gives_one_fixed_line_and_writes_nothing() {
    let over = format!("{{\"EXPORT_01\":\"{}\"}}", "a".repeat(1_048_577));
    for bad in [
        "",
        "not json",
        "[]",
        "null",
        "{\"EXPORT_01\":5}",
        "{\"EXPORT_01\":[\"valueone1\"]}",
        "{\"EXPORT_01\":\"valueone1\",\"EXPORT_01\":\"valueone2\"}",
        over.as_str(),
    ] {
        let mut x = X::new();
        x.stdin = bad.as_bytes().to_vec();
        let code = x.go(&x.args("1", &[]));
        fault(&x, code, "export secrets unreadable");
        assert!(x.touched());
        assert_eq!(x.detail(), "", "{:?}", &bad[..bad.len().min(40)]);
    }
}

#[test]
fn an_unmapped_slot_and_github_token_never_reach_a_call_or_the_output() {
    // FR-016
    let mut x = X::new();
    x.stdin = "{\"EXPORT_01\":\"valueone1\",\"EXPORT_02\":\"valuetwo2\",\"EXPORT_09\":\"valuenine9\",\"github_token\":\"ghp_FAKE_unmapped_1\"}".as_bytes().to_vec();
    assert_eq!(x.ok(), 0, "{}", x.stderr());
    let all = format!("{}{}{}", x.text("bws.calls"), x.stdout(), x.stderr());
    assert!(!all.contains("valuenine9") && !all.contains("ghp_FAKE_unmapped_1"));
    assert!(!x.text("bws.envs").contains("valuenine9"));
    assert_eq!(x.writes().len(), 2);
}

// ---- T009: the store (FR-026) ----

#[test]
fn the_target_list_faults_are_fixed_lines_and_nothing_is_written() {
    let mut x = X::new();
    x.target_fail = Some("Error: 401 Unauthorized".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "secret store rejected the access token");
    let mut x = X::new();
    x.target_fail = Some("Error: 403 Forbidden".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "secret store rejected the access token");
    let mut x = X::new();
    x.target_raw = Some("{\"not\":\"a list\"}".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "secret store unreachable");
    let mut x = X::new();
    x.target_fail = Some("Error: connection refused".to_string());
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "secret store unreachable");
}

// ---- T009: I1, I9 ----

#[test]
fn the_five_counts_sum_to_the_mapped_slots_for_any_mix() {
    // I1: one slot of each kind
    let mut x = X::new();
    x.file = table(&[
        (1, "NAME_ONE"),
        (2, "NAME_TWO"),
        (3, "NAME_THREE"),
        (4, "NAME_FOUR"),
        (5, "NAME_FIVE"),
        (6, "NAME_SIX"),
        (7, "NAME_SEVEN"),
    ]);
    x.json(&[
        (2, "short77"),
        (3, "valuethree3"),
        (4, "valuefour4"),
        (5, "valuefive5"),
        (6, "valuesix66"),
        (7, "valueseven7"),
    ]);
    x.set_rows(&[
        ("i4", "NAME_FOUR", "valuefour4"),
        ("i5", "NAME_FIVE", "old-value-5"),
        ("i6a", "NAME_SIX", "a-value-66"),
        ("i6b", "NAME_SIX", "b-value-66"),
    ]);
    x.write_fail = Some("NAME_SEVEN".to_string());
    let code = x.go(&x.args("1", &[]));
    assert_eq!(code, 1);
    let line = "created 1, updated 1, unchanged 1, skipped 1, failed 3";
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "slot 01: empty",
            "slot 02: too short",
            "slot 06: ambiguous",
            "slot 07: write failed",
            line
        ])
    );
    let n: Vec<usize> = line
        .split(", ")
        .map(|p| p.rsplit(' ').next().unwrap().parse().unwrap())
        .collect();
    assert_eq!(n.iter().sum::<usize>(), 7);
    // the dry run of the same state: same kinds, nothing written
    let before = x.writes().len();
    let x2 = {
        let mut y = X::new();
        y.file = x.file.clone();
        y.stdin = x.stdin.clone();
        y.rows = x.rows.clone();
        y
    };
    let code = x2.go(&x2.args("1", &["--dry-run"]));
    assert_eq!(code, 1);
    assert!(
        x2.stdout().ends_with(&format!(
            "{}\n",
            "[export] dry run: would create 2, would update 1, unchanged 1, skipped 1, failed 2"
        )),
        "{}",
        x2.stdout()
    );
    assert!(x2.writes().is_empty());
    assert_eq!(before, 3, "creates for slots 3 and 7 and one edit");
}

#[test]
fn the_checkout_is_gone_on_every_path() {
    // I9
    let mut dry = X::new();
    dry.json(&[(1, "valueone1")]);
    let mut w = X::new();
    w.write_fail = Some("NAME_ONE".to_string());
    let mut f = X::new();
    f.file = "[export]\n".to_string();
    let mut u = X::new();
    u.listed = strs(&["NAME_TWO"]);
    let mut s = X::new();
    s.stdin = b"nope".to_vec();
    let mut t = X::new();
    t.target_fail = Some("Error: 401".to_string());
    let runs = vec![X::new(), dry, w, f, u, s, t];
    for (i, x) in runs.iter().enumerate() {
        let args = if i == 1 {
            x.args("1", &["--dry-run"])
        } else {
            x.args("1", &[])
        };
        x.go(&args);
        assert!(x.gits() > 0, "run {i} never checked out");
        assert_eq!(x.work_entries(), 0, "run {i} left the checkout behind");
    }
}

#[test]
fn a_panic_after_the_checkout_gives_the_fixed_line_and_removes_it() {
    // the stdin reader panics once the checkout exists
    let mut x = X::new();
    x.boom = true;
    let code = x.go(&x.args("1", &[]));
    assert_eq!(code, 1);
    assert_eq!(x.stderr(), "[runner] internal error\n");
    assert!(!x.stderr().contains("boom-panic-stdin"));
    assert!(!x.stdout().contains("boom-panic-stdin"));
    assert!(x.gits() > 0);
    assert_eq!(x.work_entries(), 0);
    assert!(x.writes().is_empty());
}

// ---- T009: arguments (FR-004, FR-005; US2.1) ----

/// A refused argument list: one fixed line, no call of any kind, nothing read, nothing left behind.
fn bad_args(x: &X, args: &[String], why: &str) {
    assert_eq!(x.go(args), 1, "{why}");
    assert_eq!(x.stderr(), "[runner] bad arguments\n", "{why}");
    assert_eq!(x.stdout(), "", "{why}");
    assert_eq!(x.outside(), 0, "{why}: a bws, git or API call was made");
    assert!(!x.touched(), "{why}: stdin was read");
    assert_eq!(x.work_entries(), 0, "{why}");
}

#[test]
fn a_wrong_flag_set_is_refused_before_any_call() {
    let cases: Vec<Vec<&str>> = vec![
        vec![],
        vec!["--entry", "1"],
        vec!["--work", "WORK"],
        vec!["--entry", "1", "--entry", "1", "--work", "WORK"],
        vec!["--entry", "1", "--work", "WORK", "--work", "WORK"],
        vec!["--entry", "0", "--work", "WORK"],
        vec!["--entry", "101", "--work", "WORK"],
        vec!["--entry", "01", "--work", "WORK"],
        vec!["--entry", "x", "--work", "WORK"],
        vec!["--entry", "-1", "--work", "WORK"],
        vec!["--entry", "1.0", "--work", "WORK"],
        vec!["--entry", "", "--work", "WORK"],
        vec!["--entry", "1 ", "--work", "WORK"],
        vec!["--entry", "99999999999999999999999", "--work", "WORK"],
        vec!["--entry", "owner/name", "--work", "WORK"],
        vec!["--entry"],
        vec!["--entry", "1", "--work"],
        vec!["--entry", "--work", "WORK"],
        vec!["--entry", "1", "--work", "WORK", "--repo", "owner/name"],
        vec!["--repo", "owner/name", "--work", "WORK"],
        vec!["--entry", "1", "--work", "WORK", "--bogus"],
        vec!["--entry", "1", "--work", "WORK", "stray"],
        vec!["--entry", "1", "--work", "WORK", "-x"],
        vec!["--entry", "1", "--work", "WORK", "--dry-run", "--dry-run"],
        vec!["--entry", "1", "--work", "WORK", "--dry-run=true"],
        vec!["--entry", "1", "--work", "WORK", "--overwrite"],
        vec![
            "--entry", "1", "--work", "WORK", "--folder", "proj", "--folder", "proj",
        ],
        vec!["--entry", "1", "--work", "WORK", "--folder", "--x"],
        vec!["--entry", "1", "--work", "work"],
        vec!["--entry", "1", "--work", "/nonexistent-dir-014"],
        vec!["--entry", "1", "--work", "WORK/"],
        vec!["--entry", "1", "--work", "WORK/../work"],
    ];
    for case in cases {
        let x = X::new();
        let work = x.work.display().to_string();
        let args: Vec<String> = case.iter().map(|a| a.replace("WORK", &work)).collect();
        bad_args(&x, &args, &format!("{case:?}"));
    }
}

#[test]
fn a_bad_folder_stops_before_any_bws_git_or_api_call() {
    // T017, FR-005
    let long101 = "a".repeat(101);
    for folder in [
        "..",
        "/abs",
        "a/b",
        "",
        "a\nb",
        "-x",
        "../x",
        "a/..",
        "a b",
        "a;b",
        "$(x)",
        "\u{e9}",
        long101.as_str(),
    ] {
        let x = X::new();
        let args = x.args("1", &["--folder", folder]);
        bad_args(&x, &args, &format!("{folder:?}"));
    }
}

#[test]
fn dot_and_a_plain_folder_name_pass_the_folder_check() {
    for extra in [vec![], vec!["--folder", "."], vec!["--folder", "proj"]] {
        let x = X::new();
        assert_eq!(x.go(&x.args("1", &extra)), 0, "{extra:?}: {}", x.stderr());
        assert_eq!(x.writes().len(), 2, "{extra:?}");
        assert_eq!(x.work_entries(), 0);
    }
    // a name that passes the check but has no folder in the repo is a fixed line, not a path error
    let x = X::new();
    let code = x.go(&x.args("1", &["--folder", "nodir"]));
    assert_eq!(code, 1);
    assert_eq!(x.stderr().lines().count(), 1, "{}", x.stderr());
    assert!(!x.stderr().contains("nodir"));
    assert!(x.writes().is_empty());
    assert_eq!(x.work_entries(), 0);
    assert_public(&x);
}

// ---- T011: the hostile marker test (SC-003, I3, I13) ----

const VALUES: [&str; 8] = [
    "SECRETMARK_VALUE_ONE",
    "SECRETMARK_VALUE_TWO",
    "SECRETMARK_VALUE_NEW",
    "SECRETMARK_UNMAPPED",
    "SECRETMARK_NAME1",
    "SECRETMARK_NAME2",
    "SECRETMARK_NAME3",
    "SECRETMARK-OWN/SECRETMARK-REPO",
];

/// A world where every input holds a marker and the run goes to the end: markers in the repo name, the folder,
/// the file text (a comment and three Bitwarden names), the mapped and unmapped slot values, the stored values,
/// the API answer, and the `bws` and `git` output (the stub prints its argv, values included).
fn hostile() -> X {
    let mut x = X::new();
    x.repo = "SECRETMARK-OWN/SECRETMARK-REPO".to_string();
    x.owner = "SECRETMARK-OWN".to_string();
    x.file = "# SECRETMARK-COMMENT\n[export]\nEXPORT_01 = \"SECRETMARK_NAME1\"\nEXPORT_02 = \"SECRETMARK_NAME2\"\nEXPORT_03 = \"SECRETMARK_NAME3\"\n".to_string();
    x.api.set(
        200,
        "{\"id\":42,\"default_branch\":\"main\",\"full_name\":\"SECRETMARK-OWN/SECRETMARK-REPO\",\"description\":\"SECRETMARK-API\"}",
    );
    x.set_rows(&[
        ("idsm2", "SECRETMARK_NAME2", "SECRETMARK_VALUE_TWO"),
        ("idsm3", "SECRETMARK_NAME3", "SECRETMARK_OLD_THREE"),
    ]);
    x.json(&[
        (1, "SECRETMARK_VALUE_ONE"),
        (2, "SECRETMARK_VALUE_TWO"),
        (3, "SECRETMARK_VALUE_NEW"),
        (9, "SECRETMARK_UNMAPPED"),
    ]);
    x
}

/// What of `extra`, the tokens and the project ids shows in stdout or stderr, in any form: the text, its base64,
/// the base64 of a clone header, a marker in any case.
fn leaks(x: &X, extra: &[&str]) -> Vec<String> {
    let text = format!("{}\n{}", x.stdout(), x.stderr());
    let mut found = Vec::new();
    if text.to_lowercase().contains("secretmark") {
        found.push("a marker".to_string());
    }
    let mut forms: Vec<String> = Vec::new();
    for v in [READ, WRITE, CLONE, DEFAULT_PROJ, DOCKER_PROJ, "owner/name"]
        .iter()
        .chain(extra)
    {
        forms.push(v.to_string());
        forms.push(base64(v.as_bytes()));
        forms.push(base64(format!("{v}\n").as_bytes()));
    }
    forms.push(base64(format!("x-access-token:{CLONE}").as_bytes()));
    for f in forms {
        if text.contains(&f) {
            found.push(f);
        }
    }
    found
}

/// The names and contents of everything under `dir`.
fn walk(dir: &Path, into: &mut String) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return;
    };
    for e in rd.flatten() {
        let p = e.path();
        into.push_str(&p.display().to_string());
        if p.is_dir() {
            walk(&p, into);
        } else {
            into.push_str(&String::from_utf8_lossy(
                &std::fs::read(&p).unwrap_or_default(),
            ));
        }
    }
}

#[test]
fn a_full_run_over_hostile_input_prints_no_marker_and_leaves_no_file() {
    let x = hostile();
    let args = x.args("1", &["--folder", "SECRETMARK_FOLDER"]);
    assert_eq!(x.go(&args), 0, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "created 1, updated 1, unchanged 1, skipped 0, failed 0"
        ])
    );
    assert_eq!(x.stderr(), "");
    assert_eq!(leaks(&x, &VALUES), Vec::<String>::new());
    let mut files = String::new();
    walk(&x.work, &mut files);
    assert_eq!(files, "", "something is left in the work directory");
    assert_public(&x);
    // the unchanged value never reached argv; the written ones did, and only there
    let argv = x.text("bws.calls");
    assert!(
        argv.contains("SECRETMARK_VALUE_ONE"),
        "the create lost its value"
    );
    assert!(
        argv.contains("SECRETMARK_VALUE_NEW"),
        "the edit lost its value"
    );
    assert!(
        !argv.contains("SECRETMARK_VALUE_TWO"),
        "an unchanged value reached argv"
    );
    assert!(
        !argv.contains("SECRETMARK_UNMAPPED"),
        "an unmapped value reached argv"
    );
    for file in ["bws.envs", "git.envs", "git.calls"] {
        let t = x.text(file);
        assert!(
            !t.contains("SECRETMARK_VALUE") && !t.contains("SECRETMARK_UNMAPPED"),
            "{file}"
        );
    }
}

/// One hostile change per call; the name says what it is. An empty name ends the list.
fn tweak(i: usize, x: &mut X) -> &'static str {
    match i {
        0 => {
            x.watch = Some("SECRETMARK = = [".to_string());
            "garbage watch list"
        }
        1 => {
            x.read_fail = Some("Error: 401 SECRETMARK-READ".to_string());
            "read 401"
        }
        2 => {
            x.read_fail = Some("SECRETMARK-DOWN connection refused".to_string());
            "read unreachable"
        }
        3 => {
            x.api
                .set(200, "{\"id\":99,\"default_branch\":\"SECRETMARK-BR\"}");
            "identity mismatch"
        }
        4 => {
            x.api
                .set(200, "{\"id\":42,\"default_branch\":\"../SECRETMARK-BR\"}");
            "bad branch"
        }
        5 => {
            x.api.set(500, "SECRETMARK-500");
            "api 500"
        }
        6 => {
            x.git_fail = Some("fetch".to_string());
            "clone fails"
        }
        7 => {
            x.file = "[export]\nSECRETMARK_KEY = \"SECRETMARK_NAME1\"\n".to_string();
            "non slot key"
        }
        8 => {
            x.listed = strs(&["NAME_ONE"]);
            "name not listed"
        }
        9 => {
            x.file = "[export]\nEXPORT_01 = \"secretmark_lower\"\n".to_string();
            "bad name"
        }
        10 => {
            x.file =
                "[export]\nEXPORT_01 = \"SECRETMARK_NAME1\"\nEXPORT_02 = \"SECRETMARK_NAME1\"\n"
                    .to_string();
            "repeated name"
        }
        11 => {
            x.file = "SECRETMARK = = [export".to_string();
            "toml garbage"
        }
        12 => {
            x.stdin = b"SECRETMARK not json".to_vec();
            "stdin text"
        }
        13 => {
            x.stdin = b"{\"EXPORT_01\":[\"SECRETMARK\"]}".to_vec();
            "stdin list"
        }
        14 => {
            x.stdin =
                b"{\"EXPORT_01\":\"SECRETMARK_A1234\",\"EXPORT_01\":\"SECRETMARK_B1234\"}".to_vec();
            "stdin repeated key"
        }
        15 => {
            x.target_fail = Some("Error: 403 SECRETMARK-T".to_string());
            "target 403"
        }
        16 => {
            x.target_raw = Some("SECRETMARK-RAW".to_string());
            "target not a list"
        }
        17 => {
            x.write_fail = Some("SECRETMARK_NAME1".to_string());
            "write fails"
        }
        18 => {
            x.json(&[
                (1, "SECRETMARK1"),
                (2, "SECRETMARK_TWO\n"),
                (3, "SECRETMARK\u{0}3x"),
            ]);
            "short, newline and NUL values"
        }
        19 => {
            x.set_rows(&[
                ("idsm1a", "SECRETMARK_NAME1", "SECRETMARK_OLD_A"),
                ("idsm1b", "SECRETMARK_NAME1", "SECRETMARK_OLD_B"),
            ]);
            "ambiguous"
        }
        20 => {
            x.file = "[export]\nEXPORT_01 = \"SECRETMARK_NAME1\"\n".to_string();
            x.env = vec![(
                "FACTORY_CI_BWS_PROJECT_DOCKER".to_string(),
                "SECRETMARK".to_string(),
            )];
            x.api.set(200, "{\"id\":43,\"default_branch\":\"main\"}");
            "docker project marker"
        }
        _ => "",
    }
}

#[test]
fn every_hostile_input_gives_only_fixed_lines_and_no_marker() {
    let mut i = 0;
    loop {
        let mut x = hostile();
        let name = tweak(i, &mut x);
        if name.is_empty() {
            break;
        }
        i += 1;
        // the docker case asks for entry 3, all the others for entry 1
        let args = if name == "docker project marker" {
            x.args("3", &["--folder", "SECRETMARK_FOLDER"])
        } else {
            x.args("1", &["--folder", "SECRETMARK_FOLDER"])
        };
        x.go(&args);
        assert_eq!(leaks(&x, &VALUES), Vec::<String>::new(), "{name}");
        assert_public(&x);
        let mut files = String::new();
        walk(&x.work, &mut files);
        assert_eq!(files, "", "{name}: left in the work directory");
        assert!(
            !x.text("git.envs").contains("SECRETMARK_VALUE"),
            "{name}: a value in the git environment"
        );
    }
    assert!(i >= 20, "the list of hostile changes shrank: {i}");
}

#[test]
fn hostile_arguments_give_the_fixed_line_and_no_marker() {
    for extra in [
        vec!["--entry", "SECRETMARK_ENTRY"],
        vec!["--repo", "SECRETMARK-OWN/SECRETMARK-REPO"],
        vec!["--folder", "SECRETMARK/../x"],
        vec!["--folder", "SECRETMARK\nSECRETMARK"],
        vec!["--bogus", "SECRETMARK"],
        vec!["SECRETMARK"],
    ] {
        let x = hostile();
        let work = x.work.display().to_string();
        let mut args: Vec<String> = ["--entry", "1", "--work", work.as_str()]
            .map(String::from)
            .to_vec();
        if extra[0] == "--entry" {
            args = vec![
                "--entry".to_string(),
                extra[1].to_string(),
                "--work".to_string(),
                work.clone(),
            ];
        } else {
            args.extend(extra.iter().map(|s| s.to_string()));
        }
        bad_args(&x, &args, &format!("{extra:?}"));
        assert_eq!(leaks(&x, &VALUES), Vec::<String>::new());
    }
}

// ---- QA: a hung `bws` call at the cap (FR-026, FR-027, FR-023) ----

#[test]
fn a_hung_list_call_is_unreachable_and_nothing_else_runs() {
    for (pattern, git_calls) in [("list 0.read", 0), ("list 0.write", 1)] {
        let mut x = X::new();
        x.bws_ms = 500;
        x.hang = Some(pattern.to_string());
        let start = std::time::Instant::now();
        let code = x.go(&x.args("1", &[]));
        fault(&x, code, "secret store unreachable");
        assert!(
            start.elapsed() < Duration::from_secs(4),
            "{pattern}: {:?}",
            start.elapsed()
        );
        assert_eq!(x.gits() > 0, git_calls > 0, "{pattern}");
        assert_eq!(
            x.calls().iter().filter(|c| c.verb() == "list").count(),
            if git_calls == 0 { 2 } else { 3 }, // a list is tried once more (store.rs), never a third time
            "{pattern}: wrong number of list calls"
        );
    }
}

#[test]
fn a_hung_write_counts_failed_once_and_the_rest_go_on() {
    for verb in ["create", "edit"] {
        let mut x = X::new();
        x.bws_ms = 500;
        if verb == "edit" {
            x.set_rows(&[
                ("id1", "NAME_ONE", "old-value-1"),
                ("id2", "NAME_TWO", "old-value-2"),
            ]);
            x.hang = Some("--value=valueone1".to_string());
        } else {
            x.hang = Some("NAME_ONE".to_string());
        }
        let start = std::time::Instant::now();
        assert_eq!(x.ok(), 1, "{verb}: {}", x.stderr());
        assert!(start.elapsed() < Duration::from_secs(4), "{verb}");
        let line = if verb == "edit" {
            "created 0, updated 1, unchanged 0, skipped 0, failed 1"
        } else {
            "created 1, updated 0, unchanged 0, skipped 0, failed 1"
        };
        assert_eq!(
            x.stdout(),
            out(&["entry 1", "slot 01: write failed", line]),
            "{verb}"
        );
        let hung: Vec<_> = x
            .writes()
            .into_iter()
            .filter(|c| {
                c.args
                    .iter()
                    .any(|a| a.contains("valueone1") || a == "NAME_ONE")
            })
            .collect();
        assert_eq!(hung.len(), 1, "{verb}: the timed out write was repeated");
        assert_eq!(x.writes().len(), 2, "{verb}: the second slot did not go on");
        assert_public(&x);
    }
}

// ---- QA: one slot of each kind plus a failure, then the rerun converges (FR-027, FR-028) ----

#[test]
fn a_rerun_after_a_partial_failure_writes_only_what_is_left() {
    let mut x = X::new();
    x.write_fail = Some("NAME_TWO".to_string());
    assert_eq!(x.ok(), 1, "{}", x.stderr());
    assert_eq!(
        x.stdout(),
        out(&[
            "entry 1",
            "slot 02: write failed",
            "created 1, updated 0, unchanged 0, skipped 0, failed 1"
        ])
    );
    // the store now holds what the first run wrote; the failed slot is still missing
    let mut y = X::new();
    y.set_rows(&[("id1", "NAME_ONE", "valueone1")]);
    assert_eq!(y.ok(), 0, "{}", y.stderr());
    assert_eq!(
        y.stdout(),
        out(&[
            "entry 1",
            "created 1, updated 0, unchanged 1, skipped 0, failed 0"
        ])
    );
    let w = y.writes();
    assert_eq!(w.len(), 1);
    assert!(w[0].args.iter().any(|a| a == "NAME_TWO"), "{:?}", w[0].args);
}

// ---- QA: the largest run an entry allows (watch.rs MAX_LIST = 20 names) ----

#[test]
fn more_slots_than_the_entry_lists_names_for_refuses_the_whole_list() {
    let mut x = X::new();
    let names: Vec<String> = (1..=21).map(|i| format!("NAME_{i:02}")).collect();
    let listed: Vec<String> = names.iter().take(20).cloned().collect();
    x.listed = listed;
    let items: Vec<(usize, &str)> = names
        .iter()
        .enumerate()
        .map(|(i, n)| (i + 1, n.as_str()))
        .collect();
    x.file = table(&items);
    let code = x.go(&x.args("1", &[]));
    fault(&x, code, "export list refused");
    assert_eq!(x.detail(), out(&["slot 21: not allowed"]));
    assert!(!x.touched(), "stdin was read before the list was accepted");
    assert_public(&x);
}
