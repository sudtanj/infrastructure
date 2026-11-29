//! 011 T036 (test-first). Targets `protection::main_protected`, `WatchEntry.accept_unprotected_main` and the
//! gate inside `plan`. FR-086; `data-model.md` `WatchEntry.accept_unprotected_main`; I11. The gate of
//! `ci --step` (`main not protected` before any `bw-list` call) is in `ci_manual_tests.rs`, which owns the
//! harness. Remove each `#[ignore]` as its test passes.

use crate::fake::FakeApi;
use crate::github::{ApiError, Rule};
use crate::plan_schedule_tests::{
    count, done, heartbeat_opts, protected, rule, sched_entry, scheduled, toml, world, world_with,
    R,
};
use crate::plan_tests::{entries, fake, opts, plan_all, rows};
use crate::protection::main_protected;
use crate::watch::parse;

fn pr(approvals: u64, code_owner: bool) -> Rule {
    Rule {
        kind: "pull_request".into(),
        approvals,
        code_owner,
        dismiss_stale: true,
        last_push: true,
    }
}

fn gate(rules: Vec<Rule>) -> bool {
    let api = fake();
    api.set_rules(R, rules);
    main_protected(&api, R)
}

// ---- main_protected ----

#[test]
fn all_three_rules_pass_with_one_call_and_no_other() {
    // D10: one `GET rules/branches/main`
    let api = fake();
    api.set_rules(R, protected());
    assert!(main_protected(&api, R));
    assert_eq!(api.calls(), [format!("rules {R} main")]);
}

#[test]
fn each_missing_rule_fails_the_gate() {
    assert!(gate(protected()));
    for (label, rules) in [
        (
            "no pull_request",
            vec![rule("non_fast_forward"), rule("deletion")],
        ),
        ("no non_fast_forward", vec![pr(1, true), rule("deletion")]),
        ("no deletion", vec![pr(1, true), rule("non_fast_forward")]),
        ("nothing", vec![]),
        (
            "other kinds only",
            vec![
                rule("creation"),
                rule("update"),
                rule("required_signatures"),
            ],
        ),
    ] {
        assert!(!gate(rules), "{label}");
    }
}

#[test]
fn the_pull_request_rule_needs_one_approval_and_a_code_owner_review() {
    for (label, a, owner, want) in [
        ("0 approvals", 0, true, false),
        ("no code owner", 1, false, false),
        ("neither", 0, false, false),
        ("1 and owner", 1, true, true),
        ("2 and owner", 2, true, true),
    ] {
        let rules = vec![pr(a, owner), rule("non_fast_forward"), rule("deletion")];
        assert_eq!(gate(rules), want, "{label}");
    }
}

#[test]
fn the_pull_request_rule_also_needs_stale_dismissal_and_last_push_approval() {
    // security F1: an approval must not survive a later push, nor come from the pusher
    for (label, stale, last, want) in [
        ("neither", false, false, false),
        ("no stale dismissal", false, true, false),
        ("no last push approval", true, false, false),
        ("both", true, true, true),
    ] {
        let mut r = pr(1, true);
        r.dismiss_stale = stale;
        r.last_push = last;
        let rules = vec![r, rule("non_fast_forward"), rule("deletion")];
        assert_eq!(gate(rules), want, "{label}");
    }
}

#[test]
fn extra_rules_and_duplicates_do_not_change_the_answer() {
    let mut rules = protected();
    rules.push(rule("creation"));
    rules.push(rule("deletion"));
    rules.push(rule("required_linear_history"));
    assert!(gate(rules));
}

#[test]
fn any_error_is_not_protected() {
    // FR-086: a 403, a 404 or an unreadable answer
    for e in [
        ApiError::Http(403, "x".into()),
        ApiError::Http(404, "x".into()),
        ApiError::Http(500, "x".into()),
        ApiError::Net("unreadable answer".into()),
        ApiError::RateLimited("x: rate limited".into()),
    ] {
        let api = fake();
        api.set_rules(R, protected());
        api.fail("rules ", e.clone());
        assert!(!main_protected(&api, R), "{e:?}");
    }
}

#[test]
fn the_gate_is_true_only_when_all_three_are_present() {
    // I11 over every subset, strong and weak review rules
    for mask in 0u8..8 {
        for weak in [false, true] {
            let mut rules = Vec::new();
            if mask & 1 != 0 {
                rules.push(if weak { pr(0, false) } else { pr(1, true) });
            }
            if mask & 2 != 0 {
                rules.push(rule("non_fast_forward"));
            }
            if mask & 4 != 0 {
                rules.push(rule("deletion"));
            }
            let want = mask == 7 && !weak;
            assert_eq!(gate(rules), want, "mask {mask} weak {weak}");
        }
    }
}

// ---- the watch key ----

fn entry(extra: &str) -> String {
    format!("[[watch]]\nrepo = \"{R}\"\nid = 7\n{extra}\n")
}

#[test]
fn accept_unprotected_main_is_the_literal_true_or_absent() {
    // data-model.md `WatchEntry.accept_unprotected_main`
    let on = parse(&entry("accept_unprotected_main = true")).unwrap();
    assert_eq!(on[0].accept_unprotected_main, Some(true));
    let off = parse(&entry("")).unwrap();
    assert_eq!(off[0].accept_unprotected_main, None);
}

#[test]
fn every_other_value_is_a_watch_file_error() {
    for bad in [
        "false",
        "\"true\"",
        "\"yes\"",
        "\"TRUE\"",
        "1",
        "0",
        "[true]",
        "{ v = true }",
        "\"\"",
    ] {
        let e = parse(&entry(&format!("accept_unprotected_main = {bad}"))).unwrap_err();
        assert_eq!(e.len(), 1, "{bad}: {e:?}");
        assert!(e[0].starts_with("entry 1:"), "{bad}: {}", e[0]);
    }
}

// ---- the gate inside plan ----

#[test]
fn an_unprotected_main_plans_no_scheduled_row_and_adds_one_problem_line() {
    // FR-086, failure-mode table: `entry N: main not protected`
    let api = fake();
    world(&api);
    api.set_rules(R, vec![]);
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(scheduled(&fin).is_empty());
    assert_eq!(fin.problems, ["entry 1: main not protected"]);
    assert_eq!(
        count(&api, "release "),
        0,
        "no ledger read for a refused schedule"
    );
}

#[test]
fn each_missing_rule_in_the_plan_gives_the_same_problem_line() {
    for rules in [
        vec![rule("non_fast_forward"), rule("deletion")],
        vec![pr(1, true), rule("deletion")],
        vec![pr(1, true), rule("non_fast_forward")],
        vec![pr(0, true), rule("non_fast_forward"), rule("deletion")],
        vec![pr(1, false), rule("non_fast_forward"), rule("deletion")],
    ] {
        let api = fake();
        world(&api);
        api.set_rules(R, rules);
        let (_, fin) = plan_all(&api, &sched_entry(), &opts());
        assert!(scheduled(&fin).is_empty());
        assert_eq!(fin.problems, ["entry 1: main not protected"]);
    }
}

#[test]
fn a_403_a_404_or_an_unreadable_answer_is_not_protected_in_the_plan() {
    for e in [
        ApiError::Http(403, "x".into()),
        ApiError::Http(404, "x".into()),
        ApiError::Net("unreadable answer".into()),
    ] {
        let api = fake();
        world(&api);
        api.fail("rules ", e.clone());
        let (_, fin) = plan_all(&api, &sched_entry(), &opts());
        assert!(scheduled(&fin).is_empty(), "{e:?}");
        assert_eq!(fin.problems, ["entry 1: main not protected"], "{e:?}");
    }
}

#[test]
fn a_refused_gate_keeps_the_push_rows() {
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &toml());
    api.set_rules(R, vec![]);
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let all = rows(&fin);
    assert_eq!(all.len(), 1, "{fin:?}");
    assert_eq!(all[0].context, "factory-ci");
    assert_eq!(fin.problems, ["entry 1: main not protected"]);
}

#[test]
fn the_override_runs_the_row_makes_no_rules_call_and_counts_the_acceptance() {
    // FR-086: `main unprotected accepted`; the plan counts it in the heartbeat
    let api = fake();
    world(&api);
    api.set_rules(R, vec![]);
    let list = entries(&[(
        R,
        "id = 7\nsecret_branches = [\"main\"]\naccept_unprotected_main = true",
    )]);
    let (o, lines) = heartbeat_opts(crate::plan_tests::NOW);
    let (_, fin) = plan_all(&api, &list, &o);
    assert_eq!(scheduled(&fin).len(), 1, "{fin:?}");
    assert!(fin.problems.is_empty(), "{:?}", fin.problems);
    assert_eq!(count(&api, "rules "), 0);
    let all = lines.lock().unwrap().join("\n");
    assert!(all.contains("schedule unprotected accepted 1"), "{all}");
}

#[test]
fn the_heartbeat_counts_refused_gates_without_names() {
    let api = fake();
    world(&api);
    api.set_rules(R, vec![]);
    let (o, lines) = heartbeat_opts(crate::plan_tests::NOW);
    plan_all(&api, &sched_entry(), &o);
    let all = lines.lock().unwrap().join("\n");
    assert!(all.contains("schedule gate refused 1"), "{all}");
    for needle in ["o/r", "entry 1", "factory-ci-schedule"] {
        assert!(!all.contains(needle), "{needle}: {all}");
    }
}

#[test]
fn a_protected_main_makes_exactly_one_rules_call_per_repo_per_tick() {
    let api: FakeApi = fake();
    world(&api);
    plan_all(&api, &sched_entry(), &opts());
    assert_eq!(count(&api, "rules "), 1);
    assert!(api.calls().iter().any(|c| c == &format!("rules {R} main")));
}

#[test]
fn a_done_push_still_gets_the_gate_before_the_scheduled_row() {
    // the gate is checked for scheduled rows even when the push side has nothing to do
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &toml());
    done(&api, 1, ".");
    api.set_rules(R, vec![rule("deletion")]);
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(rows(&fin).is_empty());
    assert_eq!(fin.problems, ["entry 1: main not protected"]);
}
