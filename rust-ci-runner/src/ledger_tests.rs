//! 011 T004 (test-first), the pure and in-memory half. Targets `ledger::{tag, body, parse_body, stale,
//! decide, claim, finish, sweep}` over `fake::FakeReleases`, and `util::{parse_http_date, days_until}`.
//! FR-003, FR-063, FR-064, FR-078, FR-079, FR-089, SC-004, SC-011; `data-model.md` `Claim.tag`,
//! `Claim.body`; I2, I3, I4, I7. The HTTP half is `ledger_http_tests.rs`. Remove each `#[ignore]` as
//! its test passes.

use crate::fake::{CreateFault, FakeReleases};
use crate::ledger::{
    body, claim, decide, finish, parse_body, stale, sweep, tag, Attempt, Claimed, LedgerError, Slot,
};
use crate::util::{days_until, parse_http_date};

const NOW: i64 = 1_795_651_200;
const D: i64 = 86_400;
const RUN: &str = "0123456789abcdef";
const OTHER: &str = "fedcba9876543210";
const SHA: &str = "0123456789abcdef0123456789abcdef01234567";

/// The grammar of contracts/factory-ci-toml.md "The claim tag", checked by hand.
fn grammar_ok(t: &str) -> bool {
    let Some(rest) = t.strip_prefix("factory-ci-schedule/") else {
        return false;
    };
    let Some((proj, last)) = rest.rsplit_once('/') else {
        return false;
    };
    let b = last.as_bytes();
    let slot_ok = b.len() == 18
        && b[..8].iter().all(u8::is_ascii_digit)
        && b[8] == b'T'
        && b[9..15].iter().all(u8::is_ascii_digit)
        && b[15] == b'Z'
        && b[16] == b'-'
        && matches!(b[17], b'0' | b'1');
    let comp_ok = |c: &str| {
        let f = c.as_bytes().first().copied().unwrap_or(b'-');
        (f.is_ascii_alphanumeric() || f == b'_')
            && c.bytes()
                .all(|x| x.is_ascii_alphanumeric() || matches!(x, b'.' | b'_' | b'-'))
            && !c.ends_with('.')
            && !c.ends_with(".lock")
            && !c.contains("..")
    };
    slot_ok && t.len() <= 200 && (proj == "-" || proj.split('/').all(comp_ok))
}

fn t(project: &str, slot: i64, n: u8) -> String {
    tag(project, slot, n).unwrap_or_else(|| panic!("no tag for {project:?}"))
}

fn slot<'a>(project: &'a str, at: i64, run: &'a str) -> Slot<'a> {
    Slot {
        project,
        slot: at,
        sha: SHA,
        run_id: run,
    }
}

fn won(c: &Claimed) -> bool {
    matches!(c, Claimed::Won { .. })
}

// ---- tag ----

#[test]
#[ignore = "test-first"]
fn the_tag_has_the_fixed_shape() {
    // FR-063 `Claim.tag`
    assert_eq!(
        t(".", NOW + 900, 0),
        "factory-ci-schedule/-/20261126T001500Z-0"
    );
    assert_eq!(
        t("honeygain-lucky-pot", NOW + 900, 0),
        "factory-ci-schedule/honeygain-lucky-pot/20261126T001500Z-0"
    );
    assert_eq!(
        t("a/b", NOW, 1),
        "factory-ci-schedule/a/b/20261126T000000Z-1"
    );
    assert!(tag("x", NOW, 2).is_none(), "n is 0 or 1");
    assert!(tag("x", NOW, 255).is_none());
}

#[test]
#[ignore = "test-first"]
fn tag_names_sort_in_time_order_and_the_retry_follows_the_first_try() {
    let a = t("p", NOW, 0);
    let b = t("p", NOW, 1);
    let c = t("p", NOW + 900, 0);
    assert!(a < b && b < c);
}

#[test]
#[ignore = "test-first"]
fn an_invalid_project_forms_no_tag() {
    // FR-063: a plan problem, no schedule
    let long = format!("{}/{}", "a".repeat(80), "b".repeat(81));
    for p in [
        "",
        "-",
        " ",
        "a b",
        "a\nb",
        "a\0b",
        "a..b",
        "x.",
        "x.lock",
        "x.lock/y",
        "y/x.lock",
        ".hidden",
        "-a",
        "a//b",
        "/a",
        "a/",
        "a\\b",
        "a:b",
        "a@b",
        "a~b",
        "a^b",
        "a?b",
        "a*b",
        "a[b",
        "caf\u{e9}",
        "20261126T001500Z-0",
        "a/20261126T001500Z-1",
        "ghp_CANARY0123456789@evil",
        long.as_str(),
    ] {
        assert!(tag(p, NOW, 0).is_none(), "{p:?}");
    }
}

#[test]
#[ignore = "test-first"]
fn the_tag_is_at_most_200_bytes() {
    // FR-063: 39 bytes are fixed, so a 161-byte project is the longest
    let at = format!("{}/{}", "a".repeat(80), "b".repeat(80));
    assert_eq!(at.len(), 161);
    assert_eq!(t(&at, NOW, 0).len(), 200);
    let over = format!("{at}c");
    assert!(tag(&over, NOW, 0).is_none());
}

#[test]
#[ignore = "test-first"]
fn a_tag_that_forms_always_matches_the_grammar_and_never_echoes_a_canary() {
    // I2: a spread of hostile strings; whatever forms is in grammar, and a canary never lands in it
    let canary = "ghp_CANARY9A8B7C";
    let alphabet: Vec<char> = "ab_-./:@ \n.lock0129ZT\u{e9}".chars().collect();
    let mut x: u64 = 42;
    let mut formed = 0;
    for _ in 0..3000 {
        let mut s = String::new();
        x = x
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1442695040888963407);
        let len = (x >> 60) as usize + 1;
        for _ in 0..len {
            x = x
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1442695040888963407);
            s.push(alphabet[(x >> 40) as usize % alphabet.len()]);
        }
        for input in [s.clone(), format!("{s}{canary}"), format!("{canary}@{s}")] {
            if let Some(tg) = tag(&input, NOW, 0) {
                formed += 1;
                assert!(grammar_ok(&tg), "{input:?} -> {tg}");
            }
        }
    }
    assert!(formed > 100, "only {formed} inputs formed a tag");
    let tg = t("proj", NOW, 0);
    assert!(!tg.contains(canary));
    assert!(tag(&format!("a:{canary}"), NOW, 0).is_none());
}

// ---- body ----

#[test]
#[ignore = "test-first"]
fn the_body_round_trips() {
    // `Claim.body`: `^[rpf]\.[0-9]+\.[0-9a-f]{16}$`
    assert_eq!(body('r', NOW, RUN), "r.1795651200.0123456789abcdef");
    for st in ['r', 'p', 'f'] {
        assert_eq!(
            parse_body(&body(st, NOW, RUN)),
            Some((st, NOW, RUN.to_string()))
        );
    }
}

#[test]
#[ignore = "test-first"]
fn a_body_that_is_not_the_grammar_does_not_parse() {
    for b in [
        "",
        "p.",
        "f.",
        "r",
        "x.1.0123456789abcdef",
        "R.1.0123456789abcdef",
        "r..0123456789abcdef",
        "r.-1.0123456789abcdef",
        "r.1a.0123456789abcdef",
        "r.1.abc",
        "r.1.0123456789abcde",
        "r.1.0123456789abcdef0",
        "r.1.0123456789ABCDEF",
        "r.1.0123456789abcdeg",
        "r.1.0123456789abcdef\n",
        " r.1.0123456789abcdef",
        "r.1.0123456789abcdef ",
        "r.1.2.0123456789abcdef",
        "r.99999999999999999999999.0123456789abcdef",
    ] {
        assert!(parse_body(b).is_none(), "{b:?}");
    }
}

// ---- stale ----

#[test]
#[ignore = "test-first"]
fn a_missing_or_malformed_body_is_stale() {
    // FR-064
    assert!(stale(None, NOW, NOW + 10));
    for b in ["", "junk", "r.1.abc", "p.", "r.x.0123456789abcdef"] {
        assert!(stale(Some(b), NOW, NOW + 10), "{b:?}");
    }
}

#[test]
#[ignore = "test-first"]
fn a_running_claim_goes_stale_at_exactly_3600_seconds() {
    // FR-064: 3599 is live, 3600 is stale
    let slot_at = NOW;
    let epoch = NOW + 100;
    let b = body('r', epoch, RUN);
    assert!(!stale(Some(b.as_str()), slot_at, epoch + 3599));
    assert!(stale(Some(b.as_str()), slot_at, epoch + 3600));
    assert!(stale(Some(b.as_str()), slot_at, epoch + 3601));
    assert!(!stale(Some(b.as_str()), slot_at, epoch));
}

#[test]
#[ignore = "test-first"]
fn a_claim_from_the_future_is_stale_past_120_seconds() {
    // FR-064: 120 is live, 121 is stale
    let epoch = NOW + 500;
    let b = body('r', epoch, RUN);
    assert!(!stale(Some(b.as_str()), NOW, epoch - 120));
    assert!(stale(Some(b.as_str()), NOW, epoch - 121));
    let p = body('p', epoch, RUN);
    assert!(stale(Some(p.as_str()), NOW, epoch - 121));
}

#[test]
#[ignore = "test-first"]
fn an_epoch_earlier_than_the_slot_is_a_forgery_and_stale() {
    // FR-064: a real claim is made at or after its slot
    let at = NOW + 900;
    for st in ['r', 'p', 'f'] {
        assert!(
            stale(Some(body(st, at - 1, RUN).as_str()), at, at + 5),
            "{st}"
        );
        assert!(!stale(Some(body(st, at, RUN).as_str()), at, at + 5), "{st}");
    }
}

#[test]
#[ignore = "test-first"]
fn a_finished_claim_is_never_stale_by_age() {
    let b = body('p', NOW + 10, RUN);
    assert!(!stale(Some(b.as_str()), NOW, NOW + 10 + 40 * D));
    let f = body('f', NOW + 10, RUN);
    assert!(!stale(Some(f.as_str()), NOW, NOW + 10 + 40 * D));
}

#[test]
#[ignore = "test-first"]
fn stale_is_monotonic_in_the_date() {
    // I4
    let epoch = NOW + 50;
    for st in ['r', 'p', 'f'] {
        let b = body(st, epoch, RUN);
        let mut went = false;
        let mut date = epoch - 400;
        while date < epoch + 9000 {
            let now = stale(Some(b.as_str()), NOW, date);
            assert!(!went || now, "{st}: live again at {date}");
            went |= now;
            date += 37;
        }
    }
}

// ---- decide ----

#[test]
#[ignore = "test-first"]
fn decide_follows_the_attempt_table() {
    // contracts/ledger.md "Attempt"
    let at = NOW;
    let date = at + 8000;
    let live = body('r', date - 10, RUN);
    let old = body('r', at + 10, RUN);
    let done = body('p', at + 10, RUN);
    assert_eq!(decide(None, None, at, date), Attempt::Create(0));
    assert_eq!(decide(Some(live.as_str()), None, at, date), Attempt::Lost);
    assert_eq!(decide(Some(done.as_str()), None, at, date), Attempt::Lost);
    assert_eq!(
        decide(Some(old.as_str()), None, at, date),
        Attempt::Create(1)
    );
    assert_eq!(decide(Some("junk"), None, at, date), Attempt::Create(1));
    assert_eq!(
        decide(Some(old.as_str()), Some(live.as_str()), at, date),
        Attempt::Lost
    );
    assert_eq!(
        decide(Some(old.as_str()), Some(done.as_str()), at, date),
        Attempt::Lost
    );
    assert_eq!(
        decide(Some(old.as_str()), Some(old.as_str()), at, date),
        Attempt::Dead
    );
    assert_eq!(
        decide(Some(old.as_str()), Some("junk"), at, date),
        Attempt::Dead
    );
}

// ---- claim over FakeReleases ----

#[test]
#[ignore = "test-first"]
fn the_first_claim_wins_attempt_0_and_writes_the_running_body() {
    let r = FakeReleases::new(NOW + 1000);
    let c = claim(&r, &slot("p", NOW, RUN)).unwrap();
    let tg = t("p", NOW, 0);
    match c {
        Claimed::Won {
            tag,
            attempt,
            days_left,
            ..
        } => {
            assert_eq!((tag.as_str(), attempt, days_left), (tg.as_str(), 0, None));
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(r.body_of(&tg), Some(body('r', NOW + 1000, RUN)));
    let calls = r.calls();
    assert!(calls[0].starts_with("lookup "), "{calls:?}");
    assert!(
        calls
            .iter()
            .any(|c| c == &format!("create {tg} {SHA} {}", body('r', NOW + 1000, RUN))),
        "{calls:?}"
    );
}

#[test]
#[ignore = "test-first"]
fn a_second_claim_for_the_same_slot_is_lost_and_changes_nothing() {
    let r = FakeReleases::new(NOW + 1000);
    assert!(won(&claim(&r, &slot("p", NOW, RUN)).unwrap()));
    let before = r.tags();
    assert_eq!(claim(&r, &slot("p", NOW, OTHER)).unwrap(), Claimed::Lost);
    assert_eq!(r.tags(), before);
    assert_eq!(r.body_of(&t("p", NOW, 0)), Some(body('r', NOW + 1000, RUN)));
    assert!(r.calls().iter().filter(|c| c.starts_with("create")).count() == 1);
}

#[test]
#[ignore = "test-first"]
fn a_live_claim_ends_before_any_create() {
    let r = FakeReleases::new(NOW + 1000);
    r.set(&t("p", NOW, 0), &body('r', NOW + 990, OTHER));
    assert_eq!(claim(&r, &slot("p", NOW, RUN)).unwrap(), Claimed::Lost);
    assert!(!r.calls().iter().any(|c| c.starts_with("create")));
}

#[test]
#[ignore = "test-first"]
fn a_stale_claim_leads_to_attempt_1() {
    // FR-064
    let r = FakeReleases::new(NOW + 4000);
    r.set(&t("p", NOW, 0), &body('r', NOW + 100, OTHER));
    match claim(&r, &slot("p", NOW, RUN)).unwrap() {
        Claimed::Won { tag, attempt, .. } => {
            assert_eq!(attempt, 1);
            assert_eq!(tag, t("p", NOW, 1));
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(r.body_of(&t("p", NOW, 1)), Some(body('r', NOW + 4000, RUN)));
}

#[test]
#[ignore = "test-first"]
fn a_stale_first_claim_with_a_live_second_one_is_lost() {
    let r = FakeReleases::new(NOW + 4000);
    r.set(&t("p", NOW, 0), &body('r', NOW + 100, OTHER));
    r.set(&t("p", NOW, 1), &body('r', NOW + 3990, OTHER));
    assert_eq!(claim(&r, &slot("p", NOW, RUN)).unwrap(), Claimed::Lost);
    assert!(!r.calls().iter().any(|c| c.starts_with("create")));
}

#[test]
#[ignore = "test-first"]
fn two_stale_claims_close_the_slot_with_no_third_run() {
    // FR-064
    let r = FakeReleases::new(NOW + 9000);
    r.set(&t("p", NOW, 0), &body('r', NOW + 100, OTHER));
    r.set(&t("p", NOW, 1), &body('r', NOW + 200, OTHER));
    assert_eq!(claim(&r, &slot("p", NOW, RUN)).unwrap(), Claimed::Lost);
    assert!(!r.calls().iter().any(|c| c.starts_with("create")));
    assert_eq!(r.tags().len(), 2);
}

#[test]
#[ignore = "test-first"]
fn two_racing_claims_give_exactly_one_winner() {
    // I3, SC-004: GitHub serialises the creates; the loser sees 422 and a body that is not its own
    for round in 0..40 {
        let r = FakeReleases::new(NOW + 1000 + round);
        let at = NOW + round * D;
        let (a, b) = std::thread::scope(|sc| {
            let ha = sc.spawn(|| claim(&r, &slot("p", at, RUN)).unwrap());
            let hb = sc.spawn(|| claim(&r, &slot("p", at, OTHER)).unwrap());
            (ha.join().unwrap(), hb.join().unwrap())
        });
        assert_eq!(
            [won(&a), won(&b)].iter().filter(|w| **w).count(),
            1,
            "round {round}: {a:?} {b:?}"
        );
        assert_eq!(r.tags().len(), 1);
    }
}

#[test]
#[ignore = "test-first"]
fn a_create_that_timed_out_after_the_server_acted_is_still_ours() {
    // contracts/ledger.md: look the tag up; a body with this run id means created
    let r = FakeReleases::new(NOW + 1000);
    r.fault_next_create(CreateFault::NetAfter);
    match claim(&r, &slot("p", NOW, RUN)).unwrap() {
        Claimed::Won { attempt, .. } => assert_eq!(attempt, 0),
        other => panic!("{other:?}"),
    }
    assert_eq!(
        r.calls().iter().filter(|c| c.starts_with("create")).count(),
        1
    );
}

#[test]
#[ignore = "test-first"]
fn a_create_that_never_reached_the_server_is_retried_once() {
    let r = FakeReleases::new(NOW + 1000);
    r.fault_next_create(CreateFault::NetBefore);
    assert!(won(&claim(&r, &slot("p", NOW, RUN)).unwrap()));
    assert_eq!(
        r.calls().iter().filter(|c| c.starts_with("create")).count(),
        2
    );
    // two failures in a row are not retried a second time
    let r = FakeReleases::new(NOW + 1000);
    r.fault_next_create(CreateFault::NetBefore);
    r.fault_next_create(CreateFault::NetBefore);
    assert!(claim(&r, &slot("p", NOW, RUN)).is_err());
    assert_eq!(
        r.calls().iter().filter(|c| c.starts_with("create")).count(),
        2
    );
    assert!(r.tags().is_empty());
}

#[test]
#[ignore = "test-first"]
fn another_4xx_is_a_failure_with_no_retry_and_no_lookup_after() {
    // contracts/ledger.md: `schedule claim failed`
    for code in [400, 401, 404, 410] {
        let r = FakeReleases::new(NOW + 1000);
        r.fault_next_create(CreateFault::Http(code));
        assert_eq!(
            claim(&r, &slot("p", NOW, RUN)).unwrap_err(),
            LedgerError::Http(code)
        );
        let calls = r.calls();
        assert_eq!(
            calls.iter().filter(|c| c.starts_with("create")).count(),
            1,
            "{code}"
        );
        assert!(
            calls.last().unwrap().starts_with("create"),
            "{code}: {calls:?}"
        );
    }
}

#[test]
#[ignore = "test-first"]
fn the_token_expiry_comes_back_with_the_claim() {
    // FR-089
    let r = FakeReleases::new(NOW + 1000);
    r.set_days_left(Some(13));
    match claim(&r, &slot("p", NOW, RUN)).unwrap() {
        Claimed::Won { days_left, .. } => assert_eq!(days_left, Some(13)),
        other => panic!("{other:?}"),
    }
}

// ---- finish ----

#[test]
#[ignore = "test-first"]
fn finish_sets_p_or_f_and_keeps_the_epoch_and_run_id() {
    for (passed, st) in [(true, 'p'), (false, 'f')] {
        let r = FakeReleases::new(NOW + 1000);
        let Claimed::Won { id, tag: tg, .. } = claim(&r, &slot("p", NOW, RUN)).unwrap() else {
            panic!("not won");
        };
        assert!(finish(&r, id, passed, NOW + 1000, RUN));
        assert_eq!(r.body_of(&tg), Some(body(st, NOW + 1000, RUN)));
    }
}

#[test]
#[ignore = "test-first"]
fn finish_tries_three_times() {
    // FR-078: the third try still counts, a fourth never happens
    for (fails, ok, patches) in [
        (0, true, 1),
        (1, true, 2),
        (2, true, 3),
        (3, false, 3),
        (9, false, 3),
    ] {
        let r = FakeReleases::new(NOW + 1000);
        let Claimed::Won { id, .. } = claim(&r, &slot("p", NOW, RUN)).unwrap() else {
            panic!("not won");
        };
        r.fail_patches(fails);
        assert_eq!(
            finish(&r, id, true, NOW + 1000, RUN),
            ok,
            "{fails} failures"
        );
        let n = r.calls().iter().filter(|c| c.starts_with("patch")).count();
        assert_eq!(n, patches, "{fails} failures");
    }
}

// ---- sweep ----

fn seed(r: &FakeReleases, project: &str, count: i64) -> Vec<String> {
    (0..count)
        .map(|i| {
            let tg = t(project, NOW + i * D, 0);
            r.set(&tg, &body('p', NOW + i * D + 10, RUN));
            tg
        })
        .collect()
}

#[test]
#[ignore = "test-first"]
fn sweep_keeps_the_four_newest_and_deletes_the_rest() {
    // FR-079, I7
    let r = FakeReleases::new(NOW + 9 * D);
    let tags = seed(&r, "p", 6);
    assert_eq!(sweep(&r, "p", &tags[5]), 2);
    assert_eq!(r.tags(), tags[2..].to_vec());
    assert!(r.calls().iter().any(|c| c.starts_with("list p")));
}

#[test]
#[ignore = "test-first"]
fn sweep_deletes_nothing_at_four_or_fewer() {
    let r = FakeReleases::new(NOW + 9 * D);
    let tags = seed(&r, "p", 4);
    assert_eq!(sweep(&r, "p", &tags[3]), 0);
    assert_eq!(r.tags().len(), 4);
    assert!(!r.calls().iter().any(|c| c.starts_with("delete")));
}

#[test]
#[ignore = "test-first"]
fn sweep_never_deletes_the_claim_just_run() {
    // I7: the current claim is among what stays, whatever the order
    let r = FakeReleases::new(NOW + 30 * D);
    let tags = seed(&r, "p", 8);
    sweep(&r, "p", &tags[7]);
    assert!(r.tags().contains(&tags[7]));
    let r = FakeReleases::new(NOW + 30 * D);
    let tags = seed(&r, "p", 8);
    sweep(&r, "p", &tags[0]);
    assert!(r.tags().contains(&tags[0]), "the current claim was deleted");
    assert!(r.tags().len() <= 5);
}

#[test]
#[ignore = "test-first"]
fn sweep_deletes_at_most_five_per_run() {
    // contracts/ledger.md
    let r = FakeReleases::new(NOW + 60 * D);
    let tags = seed(&r, "p", 20);
    assert_eq!(sweep(&r, "p", &tags[19]), 5);
    assert_eq!(r.tags().len(), 15);
    assert_eq!(
        r.calls().iter().filter(|c| c.starts_with("delete")).count(),
        5
    );
}

#[test]
#[ignore = "test-first"]
fn sweep_of_x_never_touches_x_slash_y() {
    // the prefix list of `x` also returns `x/y/...`; only exact-project names count
    let r = FakeReleases::new(NOW + 30 * D);
    let x = seed(&r, "x", 6);
    let xy = seed(&r, "x/y", 6);
    sweep(&r, "x", &x[5]);
    let left = r.tags();
    for tg in &xy {
        assert!(left.contains(tg), "{tg} was swept by x");
    }
    assert_eq!(
        left.iter()
            .filter(|g| g.starts_with("factory-ci-schedule/x/2"))
            .count(),
        4
    );
    // and the nested project sweeps only itself
    sweep(&r, "x/y", &xy[5]);
    assert_eq!(r.tags().iter().filter(|g| g.contains("/x/y/")).count(), 4);
    assert_eq!(r.tags().iter().filter(|g| g.contains("/x/2")).count(), 4);
}

#[test]
#[ignore = "test-first"]
fn sweep_ignores_names_that_are_not_the_grammar() {
    let r = FakeReleases::new(NOW + 30 * D);
    let tags = seed(&r, "p", 6);
    r.set("factory-ci-schedule/p/notaslot", "x");
    r.set("factory-ci-schedule/p/20261126T000000Z-2", "x");
    sweep(&r, "p", &tags[5]);
    let left = r.tags();
    assert!(left.contains(&"factory-ci-schedule/p/notaslot".to_string()));
    assert!(left.contains(&"factory-ci-schedule/p/20261126T000000Z-2".to_string()));
}

#[test]
#[ignore = "test-first"]
fn sweep_keeps_both_tries_of_a_slot_in_name_order() {
    let r = FakeReleases::new(NOW + 30 * D);
    let mut tags = seed(&r, "p", 3);
    let retry = t("p", NOW + 2 * D, 1);
    r.set(&retry, &body('p', NOW + 2 * D + 10, RUN));
    tags.push(retry);
    r.set(&t("p", NOW + 3 * D, 0), &body('p', NOW + 3 * D + 10, RUN));
    sweep(&r, "p", &t("p", NOW + 3 * D, 0));
    // five names, the oldest is gone
    assert!(!r.tags().contains(&tags[0]));
    assert_eq!(r.tags().len(), 4);
}

#[test]
#[ignore = "test-first"]
fn a_failed_list_or_delete_never_fails_the_run() {
    // FR-079: `claim sweep failed`, outcome unchanged
    let r = FakeReleases::new(NOW + 30 * D);
    let tags = seed(&r, "p", 6);
    r.fail_list();
    assert_eq!(sweep(&r, "p", &tags[5]), 0);
    assert_eq!(r.tags().len(), 6);
    let r = FakeReleases::new(NOW + 30 * D);
    let tags = seed(&r, "p", 6);
    r.fail_deletes();
    assert_eq!(sweep(&r, "p", &tags[5]), 0);
    assert_eq!(r.tags().len(), 6);
}

// ---- util parsers ----

#[test]
#[ignore = "test-first"]
fn the_date_header_parses_to_epoch_seconds() {
    // FR-003: the server time, not the runner clock
    assert_eq!(parse_http_date("Thu, 26 Nov 2026 00:00:00 GMT"), Some(NOW));
    assert_eq!(parse_http_date("Thu, 01 Jan 1970 00:00:00 GMT"), Some(0));
    assert_eq!(
        parse_http_date("Thu, 26 Nov 2026 01:02:03 GMT"),
        Some(NOW + 3723)
    );
    assert_eq!(
        parse_http_date("Tue, 29 Feb 2028 23:59:59 GMT"),
        Some(1_835_481_599)
    );
}

#[test]
#[ignore = "test-first"]
fn a_bad_date_header_is_none() {
    for s in [
        "",
        "Thu, 26 Nov 2026 00:00:00 UTC",
        "Thu, 26 Nov 2026 00:00:00",
        "26 Nov 2026 00:00:00 GMT",
        "Thu, 26 Foo 2026 00:00:00 GMT",
        "Thu, 32 Nov 2026 00:00:00 GMT",
        "Thu, 31 Nov 2026 00:00:00 GMT",
        "Thu, 29 Feb 2027 00:00:00 GMT",
        "Thu, 26 Nov 2026 24:00:00 GMT",
        "Thu, 26 Nov 2026 00:60:00 GMT",
        "Thu, 26 Nov 2026 00:00:60 GMT",
        "Thu, 26 Nov 2026 00:00:00 GMT\n",
        "2026-11-26T00:00:00Z",
    ] {
        assert_eq!(parse_http_date(s), None, "{s:?}");
    }
}

#[test]
#[ignore = "test-first"]
fn the_token_expiry_counts_whole_days_rounded_down() {
    // FR-089: 14 days or less warns
    assert_eq!(days_until("2026-12-03 10:00:00 UTC", NOW), Some(7));
    assert_eq!(days_until("2026-12-10 00:00:00 UTC", NOW), Some(14));
    assert_eq!(days_until("2026-12-10 00:00:00 UTC", NOW + 1), Some(13));
    assert_eq!(days_until("2026-12-10 00:00:00 UTC", NOW - 1), Some(14));
    assert_eq!(days_until("2026-12-10 00:00:00 UTC", NOW + 14 * D), Some(0));
    assert!(days_until("2026-11-01 00:00:00 UTC", NOW).unwrap() < 0);
}

#[test]
#[ignore = "test-first"]
fn a_bad_expiry_header_is_none() {
    for s in [
        "",
        "soon",
        "2026-12-03",
        "2026-12-03 10:00:00",
        "2026-12-03T10:00:00Z",
        "2026-13-03 10:00:00 UTC",
        "2026-12-32 10:00:00 UTC",
        "2026-12-03 25:00:00 UTC",
    ] {
        assert_eq!(days_until(s, NOW), None, "{s:?}");
    }
}
