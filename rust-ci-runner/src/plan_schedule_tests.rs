//! 011 T005 (test-first). Targets `plan::{candidates, finish}` with scheduled rows: `Item.prev_sha == sha`,
//! `secrets_ok = store_allowed || image rule`, the ledger read, the merge gate call, backoff and the
//! heartbeat counts. FR-002, FR-064, FR-065, FR-068, FR-086; `data-model.md` `Scheduled row`; I6.
//! Fakes: `FakeApi` with files, releases, rules and a settable clock. Helpers here are shared with
//! `protection_tests`. Remove each `#[ignore]` as its test passes.
//!
//! The world: `o/r` is private with id 7; the entry is `id = 7`, `secret_branches = ["main"]`; every tip's
//! `.factory-ci.toml` is `toml()` (`[schedule] every = "1d" offset = "15m"`, a marked step). NOW is midnight,
//! so the slot due at NOW is S0, 2026-11-25 00:15 UTC, and the next one is S1 = NOW + 900.

use crate::fake::FakeApi;
use crate::github::{ApiError, Rule};
use crate::ledger;
use crate::plan::{Final, Item, Opts};
use crate::plan_tests::{add_repo, entries, fake, opts, plan_all, rows, sha, NOW};
use crate::projects;
use crate::watch::WatchEntry;
use std::sync::{Arc, Mutex};

pub(crate) const R: &str = "o/r";
pub(crate) const D: i64 = 86_400;
pub(crate) const S0: i64 = NOW - D + 900;
pub(crate) const S1: i64 = NOW + 900;
pub(crate) const SCHED: &str = "factory-ci-schedule";
const RUN: &str = "0123456789abcdef";

pub(crate) fn toml() -> String {
    "[schedule]\nevery = \"1d\"\noffset = \"15m\"\n\n\
     [steps.check]\nimage = \"alpine\"\ncommands = [\"./lint.sh\"]\n\n\
     [steps.claim]\nschedule = true\nimage = \"alpine\"\ncommands = [\"./claim.sh\"]\n"
        .to_string()
}

pub(crate) fn plain_toml() -> String {
    "[steps.check]\nimage = \"alpine\"\ncommands = [\"./lint.sh\"]\n\n\
     [steps.claim]\nschedule = true\nimage = \"alpine\"\ncommands = [\"./claim.sh\"]\n"
        .to_string()
}

pub(crate) fn rule(kind: &str) -> Rule {
    Rule {
        kind: kind.to_string(),
        approvals: 0,
        code_owner: false,
        dismiss_stale: false,
        last_push: false,
    }
}

pub(crate) fn protected() -> Vec<Rule> {
    vec![
        Rule {
            kind: "pull_request".into(),
            approvals: 1,
            code_owner: true,
            dismiss_stale: true,
            last_push: true,
        },
        rule("non_fast_forward"),
        rule("deletion"),
    ]
}

/// Registers `o/r` as private (id 7) with `tips`, a project folder per `projects` (`"."` is the root), the
/// pipeline text `file` at every tip, and a protected `main`.
pub(crate) fn world_with(api: &FakeApi, tips: &[(&str, u32, i64)], projects: &[&str], file: &str) {
    api.set_repo(R, 7, true, "main");
    add_repo(api, R, tips, projects);
    api.set_rules(R, protected());
    for (_, n, _) in tips {
        for p in projects {
            let path = if *p == "." {
                ".factory-ci.toml".to_string()
            } else {
                format!("{p}/.factory-ci.toml")
            };
            api.set_file(R, &sha(*n), &path, file);
        }
    }
}

/// One `main` tip (sha 1), root project, `toml()`, protected, and its push status already done.
pub(crate) fn world(api: &FakeApi) {
    world_with(api, &[("main", 1, 100)], &["."], &toml());
    done(api, 1, ".");
}

pub(crate) fn done(api: &FakeApi, n: u32, project: &str) {
    api.set_status(
        R,
        &sha(n),
        &projects::context(project),
        "success",
        10,
        "all steps passed",
    );
}

pub(crate) fn sched_entry() -> Vec<WatchEntry> {
    entries(&[(R, "id = 7\nsecret_branches = [\"main\"]")])
}

pub(crate) fn tag_of(slot: i64, n: u8) -> String {
    ledger::tag(".", slot, n).expect("root tag")
}

pub(crate) fn scheduled(f: &Final) -> Vec<&Item> {
    rows(f)
        .into_iter()
        .filter(|r| r.prev_sha == r.sha)
        .collect()
}

pub(crate) fn heartbeat_opts(now: i64) -> (Opts, Arc<Mutex<Vec<String>>>) {
    let lines: Arc<Mutex<Vec<String>>> = Arc::default();
    let sink = lines.clone();
    let hb: crate::plan::Heartbeat = Arc::new(move |s: &str| {
        sink.lock().unwrap().push(s.to_string());
        Ok(())
    });
    let o = Opts {
        now,
        log_store: true,
        heartbeat: Some(hb),
        ..opts()
    };
    (o, lines)
}

pub(crate) fn count(api: &FakeApi, prefix: &str) -> usize {
    api.calls().iter().filter(|c| c.starts_with(prefix)).count()
}

// ---- the row ----

#[test]
fn a_never_ran_schedule_plans_one_scheduled_row_with_the_marker_fields() {
    // FR-002, `Scheduled row`: prev_sha == sha, secrets_ok, no retry, no pending
    let api = fake();
    world(&api);
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let r = scheduled(&fin);
    assert_eq!(r.len(), 1, "{fin:?}");
    let r = r[0];
    assert_eq!(r.sha, sha(1));
    assert_eq!(r.prev_sha, sha(1));
    assert_eq!((r.branch.as_str(), r.project.as_str()), ("main", "."));
    assert_eq!(r.context, SCHED);
    assert!(r.secrets_ok && !r.retry && !r.allow_docker && !r.fail_closed);
    assert_eq!(r.repo_id, "7");
    assert_eq!(r.n, 0);
    assert_eq!(r.run_id.len(), 16);
    assert!(
        api.posts().is_empty(),
        "no pending for a scheduled row: {:?}",
        api.posts()
    );
    assert_eq!(api.writes(), 0);
}

#[test]
fn the_context_of_a_folder_project_is_the_schedule_context_with_its_path() {
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["svc"], &toml());
    done(&api, 1, "svc");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let r = scheduled(&fin);
    assert_eq!(r.len(), 1);
    assert_eq!(
        (r[0].project.as_str(), r[0].context.as_str()),
        ("svc", "factory-ci-schedule/svc")
    );
    let tag = ledger::tag("svc", S0, 0).unwrap();
    assert!(
        api.calls()
            .iter()
            .any(|c| c == &format!("release {R} {tag}")),
        "{:?}",
        api.calls()
    );
}

#[test]
fn an_unchanged_sha_still_gets_the_scheduled_row_when_the_slot_is_due() {
    // push says done for this sha, the slot has no claim
    let api = fake();
    world(&api);
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert_eq!(scheduled(&fin).len(), 1);
    assert_eq!(rows(&fin).len(), 1, "no push row for a done sha");
}

#[test]
fn a_new_commit_gives_a_push_row_and_the_scheduled_row_is_dropped() {
    // D7: push wins; no push row has equal shas (I6)
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &toml());
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let all = rows(&fin);
    assert_eq!(all.len(), 1, "{fin:?}");
    assert_eq!(all[0].context, "factory-ci");
    assert_eq!(all[0].prev_sha, "");
    assert!(scheduled(&fin).is_empty());
    assert_eq!(api.posts().len(), 1, "one pending for the push row");
}

#[test]
fn a_012_retry_row_is_never_scheduled_and_has_no_equal_shas() {
    // I6: a stale pending is a retry with prev empty; the scheduled row yields to it
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &toml());
    api.set_status(R, &sha(1), "factory-ci", "pending", 7300, "queued");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let all = rows(&fin);
    assert_eq!(all.len(), 1, "{fin:?}");
    assert!(all[0].retry);
    assert_ne!(all[0].prev_sha, all[0].sha);
    assert!(scheduled(&fin).is_empty());
}

#[test]
fn no_push_row_ever_has_prev_equal_to_sha() {
    // I6 over a spread of worlds
    for (status, age) in [
        (None, 0),
        (Some("pending"), 7300),
        (Some("error"), 50_000),
        (Some("success"), 10),
    ] {
        let api = fake();
        world_with(&api, &[("main", 1, 100), ("dev", 2, 50)], &["."], &toml());
        if let Some(s) = status {
            api.set_status(R, &sha(1), "factory-ci", s, age, "x");
        }
        let (_, fin) = plan_all(&api, &entries(&[(R, "id = 7")]), &opts());
        for r in rows(&fin) {
            assert_ne!(r.prev_sha, r.sha, "{status:?}: {r:?}");
        }
    }
}

#[test]
fn a_scheduled_row_uses_no_write_cap() {
    // D7: no pending, no write-cap use
    let api = fake();
    world(&api);
    let o = Opts {
        write_cap: 0,
        ..opts()
    };
    let (_, fin) = plan_all(&api, &sched_entry(), &o);
    assert_eq!(scheduled(&fin).len(), 1);
    assert_eq!(fin.deferred_writes, 0);
}

#[test]
fn scheduled_rows_come_after_push_rows() {
    // D7 order: a push row for `.`, a scheduled row for `svc`
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &[".", "svc"], &toml());
    done(&api, 1, "svc");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let all = rows(&fin);
    assert_eq!(all.len(), 2, "{fin:?}");
    assert_ne!(all[0].prev_sha, all[0].sha, "push row first");
    assert_eq!(all[1].prev_sha, all[1].sha, "scheduled row last");
    assert_eq!(all[1].project, "svc");
}

#[test]
fn the_summary_names_items_and_counts_only() {
    // FR-058 style: no repo, project, tag or context in the public summary
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["svc"], &toml());
    done(&api, 1, "svc");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(fin.summary.contains("item 0"));
    for needle in ["o/r", "svc", "factory-ci-schedule", "20261125"] {
        assert!(!fin.summary.contains(needle), "{needle}: {}", fin.summary);
    }
}

// ---- the ledger read ----

#[test]
fn the_plan_looks_up_the_tag_of_the_due_slot_only() {
    // contracts/ledger.md "Calls": one GET for -0 when nothing is claimed
    let api = fake();
    world(&api);
    plan_all(&api, &sched_entry(), &opts());
    let releases: Vec<String> = api
        .calls()
        .into_iter()
        .filter(|c| c.starts_with("release "))
        .collect();
    assert_eq!(releases, [format!("release {R} {}", tag_of(S0, 0))]);
}

#[test]
fn a_live_or_finished_claim_means_no_row() {
    for body in [
        ledger::body('r', NOW - 100, RUN),
        ledger::body('p', S0 + 10, RUN),
        ledger::body('f', S0 + 10, RUN),
    ] {
        let api = fake();
        world(&api);
        api.set_release(R, &tag_of(S0, 0), 5, &body);
        let (_, fin) = plan_all(&api, &sched_entry(), &opts());
        assert!(scheduled(&fin).is_empty(), "{body}");
        assert_eq!(count(&api, "release "), 1, "{body}: -1 is not asked");
    }
}

#[test]
fn a_404_for_the_tag_is_no_claim() {
    // the fake answers `None` for an unknown tag, like a 404
    let api = fake();
    world(&api);
    api.set_release(R, &tag_of(S0 + D, 0), 5, &ledger::body('p', S0 + D, RUN));
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert_eq!(scheduled(&fin).len(), 1);
}

#[test]
fn a_stale_first_claim_gives_a_row_and_asks_for_the_second_tag() {
    // FR-064: stale -0 then -1
    let api = fake();
    world(&api);
    api.set_release(R, &tag_of(S0, 0), 5, &ledger::body('r', S0 + 10, RUN));
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert_eq!(scheduled(&fin).len(), 1);
    assert!(api
        .calls()
        .iter()
        .any(|c| c == &format!("release {R} {}", tag_of(S0, 1))));
}

#[test]
fn a_stale_first_claim_with_a_live_second_claim_means_no_row() {
    let api = fake();
    world(&api);
    api.set_release(R, &tag_of(S0, 0), 5, &ledger::body('r', S0 + 10, RUN));
    api.set_release(R, &tag_of(S0, 1), 6, &ledger::body('r', NOW - 50, RUN));
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(scheduled(&fin).is_empty());
}

#[test]
fn two_stale_claims_post_one_error_and_plan_no_row() {
    // FR-064: no third run, one `error` on the schedule context of the tip
    let api = fake();
    world(&api);
    api.set_release(R, &tag_of(S0, 0), 5, &ledger::body('r', S0 + 10, RUN));
    api.set_release(R, &tag_of(S0, 1), 6, &ledger::body('r', S0 + 20, RUN));
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(scheduled(&fin).is_empty());
    let posts = api.posts();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(
        (
            posts[0].state.as_str(),
            posts[0].context.as_str(),
            posts[0].sha.as_str()
        ),
        ("error", SCHED, sha(1).as_str())
    );
    for needle in ["o/r", "factory-ci-schedule/", "20261125"] {
        assert!(
            !posts[0].description.contains(needle),
            "{}",
            posts[0].description
        );
    }
}

#[test]
fn a_closed_slot_with_an_own_error_on_the_sha_posts_no_second_error() {
    // reviewer 1: the error is one per sha and context, even when it is older than the backoff
    for age in [100, 50_000] {
        let api = fake();
        world(&api);
        api.set_release(R, &tag_of(S0, 0), 5, &ledger::body('r', S0 + 10, RUN));
        api.set_release(R, &tag_of(S0, 1), 6, &ledger::body('r', S0 + 20, RUN));
        api.set_status(R, &sha(1), SCHED, "error", age, "schedule claim failed");
        let (_, fin) = plan_all(&api, &sched_entry(), &opts());
        assert!(scheduled(&fin).is_empty());
        assert!(api.posts().is_empty(), "age {age}: {:?}", api.posts());
    }
}

#[test]
fn ten_ticks_across_a_slot_boundary_plan_the_slot_once() {
    // FR-002, SC-001: ticks every 5 minutes from 10 minutes before S1; the job claims after the first row
    let api = fake();
    world(&api);
    api.set_release(R, &tag_of(S0, 0), 4, &ledger::body('p', S0 + 10, RUN));
    let mut planned = Vec::new();
    for i in 0..10 {
        let t = NOW + 300 + 300 * i;
        api.set_now(t);
        let o = Opts { now: t, ..opts() };
        let (_, fin) = plan_all(&api, &sched_entry(), &o);
        let n = scheduled(&fin).len();
        if n == 1 {
            api.set_release(R, &tag_of(S1, 0), 5, &ledger::body('r', t, RUN));
        }
        planned.push(n);
    }
    assert_eq!(planned, [0, 0, 1, 0, 0, 0, 0, 0, 0, 0]);
}

#[test]
fn a_claim_that_goes_stale_is_planned_again_once_then_closed() {
    // FR-064 across ticks: r at S1 stales after 3600 s, attempt 1 is planned, then it is live
    let api = fake();
    world(&api);
    api.set_release(R, &tag_of(S0, 0), 4, &ledger::body('p', S0 + 10, RUN));
    api.set_release(R, &tag_of(S1, 0), 5, &ledger::body('r', S1 + 5, RUN));
    let at = |api: &FakeApi, t: i64| {
        api.set_now(t);
        let o = Opts { now: t, ..opts() };
        scheduled(&plan_all(api, &sched_entry(), &o).1).len()
    };
    assert_eq!(at(&api, S1 + 5 + 3599), 0);
    assert_eq!(at(&api, S1 + 5 + 3600), 1);
    api.set_release(R, &tag_of(S1, 1), 6, &ledger::body('r', S1 + 3700, RUN));
    assert_eq!(at(&api, S1 + 3800), 0);
}

// ---- when no row is planned ----

#[test]
fn a_file_without_a_schedule_table_is_never_scheduled_and_never_asks_the_ledger() {
    // FR-002, D2
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &plain_toml());
    done(&api, 1, ".");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(rows(&fin).is_empty());
    assert_eq!(count(&api, "release "), 0);
    assert_eq!(
        count(&api, "rules "),
        0,
        "the gate call is for scheduled repos only"
    );
}

#[test]
fn only_main_of_the_entry_is_scheduled() {
    // data-model.md Schedule: `main`; another branch carries the table but gets no row
    let api = fake();
    world_with(&api, &[("dev", 2, 100)], &["."], &toml());
    done(&api, 2, ".");
    let (_, fin) = plan_all(
        &api,
        &entries(&[(R, "id = 7\nsecret_branches = [\"main\"]")]),
        &opts(),
    );
    assert!(rows(&fin).is_empty(), "{fin:?}");
}

#[test]
fn the_schedule_is_ignored_unless_the_entry_passes_the_gate() {
    // data-model.md Schedule: private, numeric id, allow_docker false, secret_branches exactly ["main"]
    let entries_table = [
        ("no id", "secret_branches = [\"main\"]"),
        ("no secret_branches", "id = 7"),
        (
            "two branches",
            "id = 7\nsecret_branches = [\"main\", \"dev\"]",
        ),
        ("glob", "id = 7\nsecret_branches = [\"ma*\"]"),
        ("dev only", "id = 7\nsecret_branches = [\"dev\"]"),
        (
            "docker",
            "id = 7\nsecret_branches = [\"main\"]\nallow_docker = true",
        ),
    ];
    for (label, extra) in entries_table {
        let api = fake();
        world(&api);
        let (_, fin) = plan_all(&api, &entries(&[(R, extra)]), &opts());
        assert!(scheduled(&fin).is_empty(), "{label}: {fin:?}");
    }
    let api = fake();
    world(&api);
    api.set_repo(R, 7, false, "main");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(scheduled(&fin).is_empty(), "public repo");
}

#[test]
fn an_entry_without_an_id_and_no_schedule_file_plans_as_before() {
    // regression: the new check reads a file only when it can matter
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &plain_toml());
    let (_, fin) = plan_all(&api, &entries(&[(R, "")]), &opts());
    assert_eq!(rows(&fin).len(), 1);
    assert!(fin.problems.is_empty(), "{:?}", fin.problems);
}

#[test]
fn a_schedule_file_under_an_entry_without_an_id_is_one_problem_line() {
    // D4: the frozen script cannot resolve `<repo>/<NAME>` without an id; the line names the entry by number
    let api = fake();
    world(&api);
    let (_, fin) = plan_all(
        &api,
        &entries(&[(R, "secret_branches = [\"main\"]")]),
        &opts(),
    );
    assert!(scheduled(&fin).is_empty());
    assert_eq!(fin.problems.len(), 1, "{:?}", fin.problems);
    assert_eq!(fin.problems[0], "entry 1: scheduling needs an id");
    assert!(!fin.problems[0].contains("o/r"));
}

#[test]
fn a_refused_pipeline_file_is_a_problem_and_no_row() {
    // failure-mode table: `pipeline::parse` fails
    let api = fake();
    world_with(
        &api,
        &[("main", 1, 100)],
        &["."],
        "[schedule]\nevery = \"1w\"\n[steps.a\n",
    );
    done(&api, 1, ".");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert!(rows(&fin).is_empty());
    assert!(
        fin.problems.iter().any(|p| p.starts_with("entry 1:")),
        "{:?}",
        fin.problems
    );
    assert!(
        fin.problems
            .iter()
            .all(|p| !p.contains("every") && !p.contains("o/r")),
        "{:?}",
        fin.problems
    );
    assert_eq!(count(&api, "release "), 0);
    let posts = api.posts();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(
        (posts[0].state.as_str(), posts[0].context.as_str()),
        ("error", SCHED)
    );
}

#[test]
fn a_ledger_fault_keeps_the_push_rows_and_plans_no_scheduled_row() {
    // D7, pre-mortem 5: one problem line, push rows still plan
    for fault in [
        ApiError::Http(500, "x".into()),
        ApiError::Http(403, "x".into()),
        ApiError::Net("x: boom".into()),
    ] {
        let api = fake();
        world_with(&api, &[("main", 1, 100), ("dev", 2, 90)], &["."], &toml());
        done(&api, 1, ".");
        api.fail("release ", fault.clone());
        let (_, fin) = plan_all(&api, &sched_entry(), &Opts { cap: 20, ..opts() });
        let all = rows(&fin);
        assert!(scheduled(&fin).is_empty(), "{fault:?}");
        assert_eq!(all.len(), 1, "{fault:?}: only the dev push row: {all:?}");
        assert_eq!(all[0].branch, "dev");
    }
}

#[test]
fn a_ledger_fault_still_plans_the_push_row_of_the_same_repo() {
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &toml());
    api.fail("release ", ApiError::Http(500, "x".into()));
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    let all = rows(&fin);
    assert_eq!(all.len(), 1, "{fin:?}");
    assert_eq!(all[0].context, "factory-ci");
    assert_eq!(fin.problems.len(), 1, "{:?}", fin.problems);
    assert!(fin.problems[0].starts_with("entry 1:") && !fin.problems[0].contains("o/r"));
}

#[test]
fn a_ledger_fault_in_one_repo_leaves_the_next_repo_alone() {
    let api = fake();
    world(&api);
    api.set_repo("o/other", 8, true, "main");
    add_repo(&api, "o/other", &[("main", 3, 100)], &["."]);
    api.set_file("o/other", &sha(3), ".factory-ci.toml", &toml());
    api.set_rules("o/other", protected());
    api.set_status("o/other", &sha(3), "factory-ci", "success", 10, "ok");
    api.fail(&format!("release {R} "), ApiError::Http(500, "x".into()));
    let list = entries(&[
        (R, "id = 7\nsecret_branches = [\"main\"]"),
        ("o/other", "id = 8\nsecret_branches = [\"main\"]"),
    ]);
    let (_, fin) = plan_all(&api, &list, &opts());
    let s = scheduled(&fin);
    assert_eq!(s.len(), 1, "{fin:?}");
    assert_eq!(s[0].repo, "o/other");
}

#[test]
fn the_blob_cap_is_40_reads_a_tick_and_over_it_the_repo_is_unchecked() {
    // D7: 40 reads per tick, then `unchecked`
    let names: Vec<String> = (0..41).map(|i| format!("p{i:02}")).collect();
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &refs[..40], &toml());
    for p in &refs[..40] {
        done(&api, 1, p);
    }
    let o = Opts { cap: 100, ..opts() };
    let (_, fin) = plan_all(&api, &sched_entry(), &o);
    assert!(fin.unchecked.is_empty(), "{:?}", fin.unchecked);
    assert_eq!(count(&api, "file "), 40);
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &refs, &toml());
    for p in &refs {
        done(&api, 1, p);
    }
    let (_, fin) = plan_all(&api, &sched_entry(), &o);
    assert!(count(&api, "file ") <= 40, "{}", count(&api, "file "));
    assert!(
        scheduled(&fin).is_empty(),
        "an unchecked repo plans no scheduled row"
    );
}

#[test]
fn one_gate_call_per_repo_per_tick_however_many_projects() {
    // contracts/factory-ci-toml.md: once per repo per tick
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["a", "b", "c"], &toml());
    for p in ["a", "b", "c"] {
        done(&api, 1, p);
    }
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert_eq!(scheduled(&fin).len(), 3);
    assert_eq!(count(&api, "rules "), 1);
}

// ---- backoff ----

#[test]
fn a_recent_error_on_the_schedule_context_backs_the_project_off() {
    // D5: after a pre-claim error the plan waits min(every, 3600 s); every = 1d, so 3600
    for (age, planned) in [(100, 0), (3599, 0), (3601, 1), (50_000, 1)] {
        let api = fake();
        world(&api);
        api.set_status(R, &sha(1), SCHED, "error", age, "vault unavailable");
        let (_, fin) = plan_all(&api, &sched_entry(), &opts());
        assert_eq!(scheduled(&fin).len(), planned, "age {age}");
    }
}

#[test]
fn the_backoff_is_capped_by_every_when_every_is_shorter_than_an_hour() {
    // every = 15m: 899 s is inside the backoff, 901 s is not
    let file = toml().replace("every = \"1d\"\noffset = \"15m\"", "every = \"15m\"");
    for (age, planned) in [(899, 0), (901, 1)] {
        let api = fake();
        world_with(&api, &[("main", 1, 100)], &["."], &file);
        done(&api, 1, ".");
        api.set_status(R, &sha(1), SCHED, "error", age, "vault unavailable");
        let (_, fin) = plan_all(&api, &sched_entry(), &opts());
        assert_eq!(scheduled(&fin).len(), planned, "age {age}");
    }
}

#[test]
fn a_success_on_the_schedule_context_does_not_back_off() {
    let api = fake();
    world(&api);
    api.set_status(R, &sha(1), SCHED, "success", 100, "claimed");
    let (_, fin) = plan_all(&api, &sched_entry(), &opts());
    assert_eq!(scheduled(&fin).len(), 1);
}

// ---- secrets_ok on every row ----

#[test]
fn secrets_ok_is_the_store_gate_on_every_row() {
    // D4: `store_allowed(branch, private)`: private, branch main, secret_branches exactly ["main"]
    let cases = [
        (
            "private, id, [main], main",
            true,
            "id = 7\nsecret_branches = [\"main\"]",
            true,
        ),
        (
            "two branches",
            true,
            "id = 7\nsecret_branches = [\"main\", \"dev\"]",
            false,
        ),
        ("no secret_branches", true, "id = 7", false),
        ("glob", true, "id = 7\nsecret_branches = [\"*/x\"]", false),
        (
            "public",
            false,
            "id = 7\nsecret_branches = [\"main\"]",
            false,
        ),
        (
            "dev only",
            true,
            "id = 7\nsecret_branches = [\"dev\"]",
            false,
        ),
    ];
    for (label, private, extra, main_ok) in cases {
        let api = fake();
        world_with(
            &api,
            &[("main", 1, 100), ("feat", 2, 50)],
            &["."],
            &plain_toml(),
        );
        api.set_repo(R, 7, private, "main");
        let (_, fin) = plan_all(&api, &entries(&[(R, extra)]), &opts());
        for r in rows(&fin) {
            let want = r.branch == "main" && main_ok;
            assert_eq!(r.secrets_ok, want, "{label}: {} row", r.branch);
        }
        assert_eq!(rows(&fin).len(), 2, "{label}");
    }
}

// ---- heartbeat counts ----

#[test]
fn the_heartbeat_reports_counts_only() {
    // loki-lines.md: `schedule due <n> rows`
    let api = fake();
    world(&api);
    let (o, lines) = heartbeat_opts(NOW);
    plan_all(&api, &sched_entry(), &o);
    let all = lines.lock().unwrap().join("\n");
    assert!(all.contains("schedule due 1 rows"), "{all}");
    for needle in ["o/r", "factory-ci-schedule", "20261125", "svc"] {
        assert!(!all.contains(needle), "{needle}: {all}");
    }
}

#[test]
fn the_heartbeat_counts_ledger_faults_and_backoffs() {
    let api = fake();
    world(&api);
    api.fail("release ", ApiError::Http(500, "x".into()));
    let (o, lines) = heartbeat_opts(NOW);
    plan_all(&api, &sched_entry(), &o);
    assert!(lines
        .lock()
        .unwrap()
        .join("\n")
        .contains("schedule ledger unreadable"));
    let api = fake();
    world(&api);
    api.set_status(R, &sha(1), SCHED, "error", 100, "vault unavailable");
    let (o, lines) = heartbeat_opts(NOW);
    plan_all(&api, &sched_entry(), &o);
    assert!(lines
        .lock()
        .unwrap()
        .join("\n")
        .contains("schedule backoff 1"));
}

#[test]
fn the_heartbeat_counts_schedules_ignored_by_the_entry_gate() {
    let api = fake();
    world(&api);
    let list = entries(&[(R, "id = 7\nsecret_branches = [\"main\", \"dev\"]")]);
    let (o, lines) = heartbeat_opts(NOW);
    let (_, fin) = plan_all(&api, &list, &o);
    assert!(scheduled(&fin).is_empty());
    let all = lines.lock().unwrap().join("\n");
    assert!(all.contains("schedule ignored 1"), "{all}");
    for needle in ["o/r", "entry 1", "factory-ci-schedule"] {
        assert!(!all.contains(needle), "{needle}: {all}");
    }
    let api = fake();
    world(&api);
    let (o, lines) = heartbeat_opts(NOW);
    plan_all(&api, &sched_entry(), &o);
    let all = lines.lock().unwrap().join("\n");
    assert!(!all.contains("schedule ignored"), "{all}");
}

#[test]
fn a_gate_refused_entry_adds_no_scheduled_row_no_status_and_no_ledger_call() {
    // AS 4.2 side effects: the push rows of the repo are unaffected, nothing is written for the schedule
    let api = fake();
    world_with(&api, &[("main", 1, 100)], &["."], &toml());
    let list = entries(&[(R, "id = 7\nsecret_branches = [\"main\", \"dev\"]")]);
    let (_, fin) = plan_all(&api, &list, &opts());
    assert!(scheduled(&fin).is_empty());
    assert_eq!(rows(&fin).len(), 1, "the push row still runs");
    assert_eq!(
        count(&api, "release "),
        0,
        "no ledger read: {:?}",
        api.calls()
    );
    assert_eq!(count(&api, "rules "), 0);
    assert!(api.posts().iter().all(|p| !p.context.starts_with(SCHED)));
}
