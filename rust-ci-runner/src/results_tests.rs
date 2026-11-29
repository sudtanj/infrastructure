//! 011 T038 (test-first). The `results` vocabulary: the line filter on the step stdout path of
//! `engine::execute` and `Pipeline::results_clash`. FR-087; `data-model.md` `Step.results`; I12. The
//! limits of the key itself (8 and 9 entries, 80 and 81 characters, tab, non-ASCII, unmarked step) are in
//! `pipeline_schedule_tests.rs`. Remove each `#[ignore]` as its test passes.

use crate::engine::{execute, Engine, RunCtx};
use crate::log::{Log, Sink};
use crate::pipeline::parse;
use crate::redact::Redactor;
use crate::util::base64;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const VALUE: &str = "hunter2-VAULT-value";

#[derive(Default)]
struct Rec(Mutex<Vec<(String, String, String)>>);

impl Sink for Rec {
    fn push(&self, who: &str, stream: &str, text: &str) {
        self.0
            .lock()
            .unwrap()
            .push((who.to_string(), stream.to_string(), text.to_string()));
    }
}

struct Dir(PathBuf);

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn marked(extra: &str) -> String {
    format!(
        "[steps.claim]\nschedule = true\nimage = \"alpine\"\ncommands = [\"./claim.sh\"]\n\
         secrets = [\"HG_API\"]\n{extra}\n"
    )
}

/// Runs one step whose stdout is `out` and stderr `err` under a stub engine; the step holds the secret
/// `HG_API = VALUE`. Returns what reached the log sink besides the runner's own start and end events.
fn shipped(toml: &str, out: &str, err: &str) -> Vec<String> {
    let dir = std::env::temp_dir().join(format!("fci-results-{}", crate::util::random_id()));
    std::fs::create_dir_all(&dir).unwrap();
    let guard = Dir(dir.clone());
    std::fs::write(dir.join("out"), out).unwrap();
    std::fs::write(dir.join("err"), err).unwrap();
    let d = dir.display();
    let script =
        format!("#!/bin/sh\ncase \"$1\" in run) cat '{d}/out'; cat '{d}/err' >&2;; esac\nexit 0\n");
    let bin = dir.join("engine.sh");
    crate::fake::write_exec(&bin, &script);
    let engine = Engine::new(bin.to_str().unwrap());
    let rec = Arc::new(Rec::default());
    let log = Log::new(
        Box::new(std::io::sink()),
        Redactor::new([VALUE.to_string()]),
        u64::MAX,
    )
    .with_sink(rec.clone());
    let p = parse(toml).unwrap_or_else(|e| panic!("{e:?}"));
    let secrets: BTreeMap<String, String> = [("HG_API".to_string(), VALUE.to_string())]
        .into_iter()
        .collect();
    let ctx = RunCtx {
        engine: &engine,
        run_id: "0123456789abcdef",
        workspace: &dir,
        env: vec![],
        secrets,
        max_parallel: 1,
        deadline: Instant::now() + Duration::from_secs(60),
        log: &log,
        dind_image: "",
    };
    let outcome = execute(&ctx, &p).expect("the stub engine runs");
    assert!(outcome.ok(), "{:?}", outcome.failed);
    drop(guard);
    let seen = rec.0.lock().unwrap().clone();
    seen.into_iter()
        .map(|(_, _, t)| t)
        .filter(|t| !(t == "started" || t.starts_with("success in") || t.starts_with("failed in")))
        .collect()
}

#[test]
#[ignore = "test-first"]
fn a_declared_line_is_shipped_as_a_result_line() {
    // contracts "Step key results": declared line shipped to Loki as `result <string>`
    let got = shipped(
        &marked("results = [\"claimed\", \"not ready\"]"),
        "claimed\nnoise\n",
        "",
    );
    assert_eq!(got, ["result claimed"]);
}

#[test]
#[ignore = "test-first"]
fn each_matching_line_is_shipped_in_order_and_a_repeat_is_shipped_again() {
    let got = shipped(
        &marked("results = [\"claimed\", \"not ready\"]"),
        "not ready\nclaimed\nnoise\nclaimed\n",
        "",
    );
    assert_eq!(
        got,
        ["result not ready", "result claimed", "result claimed"]
    );
}

#[test]
#[ignore = "test-first"]
fn a_near_miss_is_not_shipped() {
    // trailing space, other case, a prefix, a suffix, a leading space, a longer line, a tab
    let out = "claimed \nClaimed\nCLAIMED\n claimed\nclaimed!\nxclaimed\nclaimed claimed\nclaimed\tx\n\tclaimed\ncla imed\nclaime\nclaimed\n";
    let got = shipped(&marked("results = [\"claimed\"]"), out, "");
    assert_eq!(got, ["result claimed"], "only the exact line ships");
}

#[test]
#[ignore = "test-first"]
fn a_line_holding_the_secret_is_not_shipped_and_never_in_clear() {
    // I12: the canary line is dark; and nothing that ships holds the value
    let out = format!("{VALUE}\nprefix {VALUE} suffix\nclaimed\n");
    let got = shipped(&marked("results = [\"claimed\"]"), &out, "");
    assert_eq!(got, ["result claimed"]);
    assert!(got.iter().all(|l| !l.contains(VALUE)));
}

#[test]
#[ignore = "test-first"]
fn only_stdout_lines_count() {
    // contracts: "a stdout line"; the same text on stderr stays dark
    let got = shipped(
        &marked("results = [\"claimed\"]"),
        "claimed\n",
        "claimed\nclaimed\n",
    );
    assert_eq!(got, ["result claimed"], "the stderr copies stay dark");
}

#[test]
fn a_step_that_declares_no_results_ships_nothing_when_it_holds_secrets() {
    // regression of the 010 rule, kept: output is dark for a step with secrets
    let got = shipped(&marked(""), "claimed\nanything\n", "oops\n");
    assert!(got.is_empty(), "{got:?}");
}

#[test]
#[ignore = "test-first"]
fn a_result_of_80_characters_matches_byte_for_byte() {
    let long = "a".repeat(80);
    let got = shipped(
        &marked(&format!("results = [\"{long}\"]")),
        &format!("{long}\n{long}x\n{}\n", &long[1..]),
        "",
    );
    assert_eq!(got, [format!("result {long}")]);
}

#[test]
#[ignore = "test-first"]
fn a_result_with_inner_spaces_and_punctuation_matches() {
    let got = shipped(
        &marked("results = [\"not ready: retry in 5 min\"]"),
        "not ready: retry in 5 min\nnot ready: retry in 5  min\n",
        "",
    );
    assert_eq!(got, ["result not ready: retry in 5 min"]);
}

// ---- the overlap refusal ----

fn clash(declared: &[&str], values: &[&str]) -> bool {
    let list: Vec<String> = declared.iter().map(|d| format!("\"{d}\"")).collect();
    let p = parse(&marked(&format!("results = [{}]", list.join(", ")))).unwrap();
    let vals: Vec<String> = values.iter().map(|v| v.to_string()).collect();
    p.results_clash(&vals)
}

#[test]
#[ignore = "test-first"]
fn a_declared_string_equal_to_a_value_is_refused() {
    // FR-087: `pipeline file refused` before the claim
    assert!(clash(&["claimed"], &["claimed"]));
    assert!(clash(&["not ready", "claimed"], &["claimed"]));
}

#[test]
#[ignore = "test-first"]
fn a_declared_string_that_contains_or_is_contained_in_a_value_is_refused() {
    assert!(clash(&["token is claimed-now"], &["claimed-now"]));
    assert!(clash(&["claimed"], &["xx-claimed-yy"]));
    assert!(clash(&["not ready now"], &["ready"]));
}

#[test]
#[ignore = "test-first"]
fn a_declared_string_that_overlaps_the_base64_form_or_a_line_is_refused() {
    let v = "line-one-secret\nline-two-secret";
    assert!(clash(&[&base64(v.as_bytes())], &[v]));
    assert!(clash(&["line-one-secret"], &[v]));
    assert!(clash(&["a line-two-secret b"], &[v]));
    let single = "sup3rSecret";
    assert!(clash(&[&base64(single.as_bytes())], &[single]));
}

#[test]
#[ignore = "test-first"]
fn declared_strings_that_share_nothing_with_any_value_pass() {
    assert!(!clash(
        &["claimed", "not ready"],
        &["hunter2-VAULT-value", "other-secret-9"]
    ));
    assert!(!clash(&["claimed"], &[]));
    assert!(!clash(&["claimed"], &["claimex-nothing"]));
}

#[test]
#[ignore = "test-first"]
fn a_step_without_results_never_clashes() {
    let p = parse(&marked("")).unwrap();
    assert!(!p.results_clash(&["anything-at-all".to_string()]));
}
