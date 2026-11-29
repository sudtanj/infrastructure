//! 011 T002 (test-first). Targets `schedule::{parse, Schedule::due, stamp}`. FR-001; `data-model.md`
//! `Schedule.every`, `Schedule.offset`; I1. Remove each `#[ignore]` as its test passes.
//! NOW is 2026-11-26T00:00:00Z, a Thursday: the epoch was a Thursday and 20783 days is 2969 weeks.

use crate::schedule::{parse, stamp, Schedule};

const NOW: i64 = 1_795_651_200;
const H: i64 = 3600;
const D: i64 = 86_400;

fn ok(every: &str, offset: Option<&str>) -> Schedule {
    parse(every, offset).unwrap_or_else(|e| panic!("{every} {offset:?} refused: {e}"))
}

#[test]
#[ignore = "test-first"]
fn every_accepts_the_regex_and_the_range_edges() {
    // FR-001 `Schedule.every`
    for (text, secs) in [
        ("15m", 900),
        ("16m", 960),
        ("1h", H),
        ("90m", 5400),
        ("24h", D),
        ("1d", D),
        ("7d", 7 * D),
        ("31d", 31 * D),
        ("44640m", 31 * D),
        ("744h", 31 * D),
    ] {
        assert_eq!(ok(text, None).every, secs, "{text}");
    }
}

#[test]
#[ignore = "test-first"]
fn every_refuses_below_the_15_minute_floor_and_above_31_days() {
    // FR-001: 14m and 44641m are the first values outside the range
    for text in [
        "14m", "1m", "0m", "0h", "0d", "44641m", "745h", "32d", "99999d",
    ] {
        assert!(parse(text, None).is_err(), "{text}");
    }
}

#[test]
#[ignore = "test-first"]
fn every_refuses_text_that_is_not_the_regex() {
    // FR-001: no cron, no zone, no spaces, no leading zero, no second unit, 5 digits at most
    for text in [
        "",
        " 1d",
        "1d ",
        "1d\n",
        "\n1d",
        "01d",
        "1D",
        "1H",
        "1w",
        "1s",
        "1",
        "d",
        "-1d",
        "+1d",
        "1.5h",
        "1d2h",
        "1 d",
        "100000m",
        "*/15 * * * *",
        "1d\0",
        "１d",
    ] {
        assert!(parse(text, None).is_err(), "{text:?}");
    }
}

#[test]
#[ignore = "test-first"]
fn offset_defaults_to_zero_and_accepts_the_regex() {
    // FR-001 `Schedule.offset`
    assert_eq!(ok("1d", None).offset, 0);
    assert_eq!(ok("1d", Some("0")).offset, 0);
    assert_eq!(ok("1d", Some("15m")).offset, 900);
    assert_eq!(ok("1d", Some("23h")).offset, 23 * H);
    assert_eq!(ok("7d", Some("105h")).offset, 105 * H);
    assert_eq!(ok("31d", Some("30d")).offset, 30 * D);
}

#[test]
#[ignore = "test-first"]
fn offset_must_be_smaller_than_every() {
    // FR-001: equal is refused, one second less is not
    for (every, offset) in [
        ("1d", "1d"),
        ("1d", "24h"),
        ("1d", "1441m"),
        ("1d", "2d"),
        ("15m", "15m"),
        ("15m", "1h"),
    ] {
        assert!(parse(every, Some(offset)).is_err(), "{every} {offset}");
    }
    assert!(parse("1d", Some("1439m")).is_ok());
    assert!(parse("15m", Some("14m")).is_ok());
}

#[test]
#[ignore = "test-first"]
fn offset_refuses_text_that_is_not_the_regex() {
    for text in [
        "", "00", "0m", "0d", "01m", "-1m", "1", "15M", "15 m", " 15m", "15m ", "4d9h", "1.5h",
        "100000m",
    ] {
        assert!(parse("31d", Some(text)).is_err(), "{text:?}");
    }
}

#[test]
#[ignore = "test-first"]
fn one_day_with_15_minutes_is_00_15_utc() {
    // contracts/factory-ci-toml.md: the Lucky Pot schedule
    let s = ok("1d", Some("15m"));
    let slot = NOW + 900;
    assert_eq!(stamp(slot), "20261126T001500Z");
    assert_eq!(s.due(slot), slot);
    assert_eq!(s.due(slot + D - 1), slot);
    assert_eq!(s.due(slot + D), slot + D);
}

#[test]
#[ignore = "test-first"]
fn due_at_the_slot_boundary_flips_on_the_exact_second() {
    let s = ok("1d", Some("15m"));
    let before = s.due(NOW + 899);
    let at = s.due(NOW + 900);
    assert_eq!(before, NOW - D + 900);
    assert_eq!(at, NOW + 900);
    assert_eq!(at - before, D);
    // midnight is not a slot for this schedule
    assert_eq!(s.due(NOW), NOW - D + 900);
}

#[test]
#[ignore = "test-first"]
fn six_hours_gives_00_06_12_18() {
    let s = ok("6h", None);
    for (now, want) in [
        (NOW, NOW),
        (NOW + 5 * H + 3599, NOW),
        (NOW + 6 * H, NOW + 6 * H),
        (NOW + 17 * H, NOW + 12 * H),
        (NOW + 18 * H + 1, NOW + 18 * H),
        (NOW + 24 * H - 1, NOW + 18 * H),
    ] {
        assert_eq!(s.due(now), want, "now = NOW + {}", now - NOW);
    }
}

#[test]
#[ignore = "test-first"]
fn seven_days_lands_on_thursday_00_00_utc() {
    let s = ok("7d", None);
    assert_eq!(s.due(NOW), NOW);
    assert_eq!(s.due(NOW + 7 * D - 1), NOW);
    assert_eq!(s.due(NOW + 7 * D), NOW + 7 * D);
    assert_eq!(
        (s.due(NOW + 3 * D) / D) % 7,
        0,
        "days since the epoch divide by 7"
    );
    assert_eq!(stamp(s.due(NOW + 3 * D)), "20261126T000000Z");
}

#[test]
#[ignore = "test-first"]
fn weekly_monday_09_00_is_every_7d_with_offset_105h() {
    // 4d9h written as one unit, because `offset` takes one unit
    let s = ok("7d", Some("105h"));
    let monday = NOW + 4 * D + 9 * H;
    assert_eq!(stamp(monday), "20261130T090000Z");
    assert_eq!(s.due(monday), monday);
    assert_eq!(s.due(monday + 7 * D - 1), monday);
}

#[test]
#[ignore = "test-first"]
fn stamp_has_the_fixed_shape_and_sorts_like_time() {
    assert_eq!(stamp(0), "19700101T000000Z");
    assert_eq!(stamp(NOW), "20261126T000000Z");
    assert_eq!(stamp(NOW - D + 900), "20261125T001500Z");
    assert_eq!(stamp(951_868_799), "20000229T235959Z");
    assert_eq!(stamp(951_868_800), "20000301T000000Z");
    assert_eq!(stamp(4_102_444_799), "20991231T235959Z");
    let mut last = String::new();
    for i in 0..50 {
        let t = stamp(NOW + i * 7919 * 13);
        assert_eq!(t.len(), 16);
        assert!(t.as_bytes()[8] == b'T' && t.ends_with('Z'), "{t}");
        assert!(t > last, "{t} after {last}");
        last = t;
    }
}

#[test]
#[ignore = "test-first"]
fn due_invariants_hold_over_a_spread_of_inputs() {
    // I1: due <= now, now - due < every, due = offset (mod every)
    let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut next = || {
        x = x.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
        (x >> 33) as i64
    };
    let units = [("m", 60), ("h", H), ("d", D)];
    let mut checked = 0;
    for _ in 0..1500 {
        let (u, mult) = units[(next() % 3) as usize];
        let every_n = 1 + next() % 99_999;
        let every_text = format!("{every_n}{u}");
        let Ok(base) = parse(&every_text, None) else {
            continue;
        };
        let off_n = next() % (base.every / mult).max(1);
        let off_text = if off_n == 0 {
            "0".to_string()
        } else {
            format!("{off_n}{u}")
        };
        let s = ok(&every_text, Some(&off_text));
        let now = NOW + next() % (400 * D);
        let due = s.due(now);
        assert!(due <= now, "{every_text} {off_text}");
        assert!(now - due < s.every, "{every_text} {off_text}");
        assert_eq!(
            (due - s.offset).rem_euclid(s.every),
            0,
            "{every_text} {off_text}"
        );
        checked += 1;
    }
    assert!(checked > 50, "only {checked} cases were valid");
}
