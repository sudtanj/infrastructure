//! 011 T003 (test-first). Targets `pipeline::{parse, Pipeline::{for_push, for_schedule, vault_pairs,
//! scheduled_secret_names}, Step::{schedule, vault, results}}` and `Pipeline.schedule`.
//! FR-001, FR-042, FR-080, FR-081, FR-087; `data-model.md` `Step.schedule`, `Step.vault`,
//! `Step.results`, `Schedule.every`; I5. Remove each `#[ignore]` as its test passes.

use crate::pipeline::{parse, Pipeline};
use crate::schedule::Schedule;

const HEAD: &str = "[schedule]\nevery = \"1d\"\noffset = \"15m\"\n\n";
const USER: &str = "{ domain = \"honeygain.com\", field = \"username\", env = \"HG_USER\" }";
const PASS: &str = "{ domain = \"honeygain.com\", field = \"password\", env = \"HG_PASS\" }";

fn step(name: &str, extra: &str) -> String {
    format!("[steps.{name}]\nimage = \"alpine\"\ncommands = [\"./{name}.sh\"]\n{extra}\n")
}

/// The fixture of contracts/factory-ci-toml.md: unmarked `check` and `install`, marked `claim`
/// that needs `install` and holds `vault`, `secrets` and `results`.
fn fixture() -> String {
    format!(
        "{HEAD}{}{}{}",
        step("check", ""),
        step("install", ""),
        step(
            "claim",
            &format!(
                "schedule = true\ndepends_on = [\"install\"]\nsecrets = [\"HG_API\"]\n\
                 vault = [{USER}, {PASS}]\nresults = [\"claimed\", \"not ready\"]"
            )
        )
    )
}

fn names(p: &Pipeline) -> Vec<String> {
    p.steps.keys().cloned().collect()
}

fn good(text: &str) -> Pipeline {
    parse(text).unwrap_or_else(|e| panic!("refused: {e:?}\n{text}"))
}

fn refused(text: &str) -> Vec<String> {
    match parse(text) {
        Ok(_) => panic!("accepted:\n{text}"),
        Err(v) => v,
    }
}

/// One marked step `claim` with `extra` lines, under a `[schedule]` table.
fn marked(extra: &str) -> String {
    format!(
        "{HEAD}{}",
        step("claim", &format!("schedule = true\n{extra}"))
    )
}

// ---- the schedule table ----

#[test]
#[ignore = "test-first"]
fn the_schedule_table_is_read_into_the_pipeline() {
    // FR-001
    let p = good(&fixture());
    assert_eq!(
        p.schedule,
        Some(Schedule {
            every: 86_400,
            offset: 900
        })
    );
    let no_offset = marked("").replace("offset = \"15m\"\n", "");
    assert_eq!(good(&no_offset).schedule.map(|s| s.offset), Some(0));
}

#[test]
#[ignore = "test-first"]
fn a_bad_schedule_table_refuses_the_file() {
    // FR-001: every refusal of contracts/factory-ci-toml.md "[schedule]"
    let cases = [
        ("no every", "[schedule]\noffset = \"15m\"\n"),
        ("empty table", "[schedule]\n"),
        ("bad unit", "[schedule]\nevery = \"1w\"\n"),
        ("below the floor", "[schedule]\nevery = \"14m\"\n"),
        ("above the range", "[schedule]\nevery = \"32d\"\n"),
        ("not a string", "[schedule]\nevery = 86400\n"),
        (
            "offset equals every",
            "[schedule]\nevery = \"1d\"\noffset = \"24h\"\n",
        ),
        (
            "offset above every",
            "[schedule]\nevery = \"1h\"\noffset = \"2h\"\n",
        ),
        (
            "bad offset",
            "[schedule]\nevery = \"1d\"\noffset = \"15\"\n",
        ),
        (
            "unknown key",
            "[schedule]\nevery = \"1d\"\ncron = \"0 0 * * *\"\n",
        ),
        (
            "two tables",
            "[schedule]\nevery = \"1d\"\n[schedule]\nevery = \"2d\"\n",
        ),
        ("an array", "schedule = [\"1d\"]\n"),
    ];
    for (label, head) in cases {
        let text = format!("{head}\n{}", step("claim", "schedule = true"));
        assert!(parse(&text).is_err(), "{label}");
    }
}

#[test]
#[ignore = "test-first"]
fn a_schedule_without_a_marked_step_is_refused() {
    // FR-080, contracts "[schedule] with no marked step"
    let text = format!("{HEAD}{}{}", step("a", ""), step("b", "schedule = false"));
    refused(&text);
}

#[test]
#[ignore = "test-first"]
fn a_marked_step_without_a_schedule_table_is_accepted() {
    // D2, owner decision: `ci --step` can run it, `plan` never schedules it
    let p = good(&format!(
        "{}{}",
        step("a", ""),
        step("claim", "schedule = true")
    ));
    assert!(p.schedule.is_none());
    assert!(p.steps["claim"].schedule && !p.steps["a"].schedule);
}

#[test]
#[ignore = "test-first"]
fn an_unmarked_step_may_not_need_a_marked_one() {
    // FR-080
    let text = format!(
        "{HEAD}{}{}",
        step("claim", "schedule = true"),
        step("after", "depends_on = [\"claim\"]")
    );
    refused(&text);
    // the other direction is fine
    good(&format!(
        "{HEAD}{}{}",
        step("claim", "schedule = true\ndepends_on = [\"pre\"]"),
        step("pre", "")
    ));
}

// ---- the selection table ----

#[test]
#[ignore = "test-first"]
fn push_keeps_only_unmarked_steps_and_never_sees_vault_or_secrets() {
    // FR-080, selection table rows: push on main, feature branch, pull-request style, `ci`, `local`
    let push = good(&fixture()).for_push();
    assert_eq!(names(&push), ["check", "install"]);
    assert!(push.secret_names().is_empty());
    assert!(push
        .steps
        .values()
        .all(|s| s.vault.is_empty() && !s.schedule));
}

#[test]
#[ignore = "test-first"]
fn schedule_keeps_the_marked_steps_and_what_they_need() {
    // FR-080: `install` rides along, `check` does not
    let p = good(&fixture());
    assert_eq!(names(&p.for_schedule(None).unwrap()), ["claim", "install"]);
    assert_eq!(
        names(&p.for_schedule(Some("claim")).unwrap()),
        ["claim", "install"]
    );
}

#[test]
#[ignore = "test-first"]
fn schedule_follows_depends_on_transitively_and_skips_the_unrelated() {
    let text = format!(
        "{}{}{}{}{}",
        step("a", ""),
        step("b", "depends_on = [\"a\"]"),
        step("c", "depends_on = [\"b\"]"),
        step("claim", "schedule = true\ndepends_on = [\"c\"]"),
        step("lint", "")
    );
    let p = good(&text).for_schedule(None).unwrap();
    assert_eq!(names(&p), ["a", "b", "c", "claim"]);
}

#[test]
#[ignore = "test-first"]
fn a_named_run_refuses_an_unmarked_or_unknown_step() {
    // FR-082: never run without the mark
    let p = good(&fixture());
    for bad in ["check", "install", "nope", "", "CLAIM", "claim ", "claim\n"] {
        assert!(p.for_schedule(Some(bad)).is_err(), "{bad:?}");
    }
}

#[test]
#[ignore = "test-first"]
fn a_named_run_takes_only_that_marked_step() {
    let text = format!(
        "{}{}{}",
        step("one", "schedule = true"),
        step("two", "schedule = true"),
        step("plain", "")
    );
    let p = good(&text);
    assert_eq!(names(&p.for_schedule(Some("two")).unwrap()), ["two"]);
    assert_eq!(names(&p.for_schedule(None).unwrap()), ["one", "two"]);
}

#[test]
#[ignore = "test-first"]
fn push_and_schedule_never_share_a_marked_step_and_schedule_is_closed() {
    // I5
    let texts = [
        fixture(),
        format!("{}{}", step("x", ""), step("y", "schedule = true")),
        format!(
            "{}{}{}",
            step("p", ""),
            step("q", "depends_on = [\"p\"]"),
            step("r", "schedule = true\ndepends_on = [\"q\", \"p\"]")
        ),
    ];
    for t in &texts {
        let p = good(t);
        assert!(p.for_push().steps.values().all(|s| !s.schedule), "{t}");
        let s = p.for_schedule(None).unwrap();
        for st in s.steps.values() {
            for d in &st.depends_on {
                assert!(
                    s.steps.contains_key(d),
                    "{d} missing from the schedule set\n{t}"
                );
            }
        }
        assert!(s.steps.values().any(|st| st.schedule), "{t}");
    }
}

// ---- the secrets lift and docker ----

#[test]
#[ignore = "test-first"]
fn only_marked_steps_may_list_secrets_for_a_scheduled_row() {
    // FR-081: the helper names exactly the marked steps' secrets, sorted, once each
    let text = format!(
        "{HEAD}{}{}{}",
        step("plain", "secrets = [\"PLAIN_KEY\"]"),
        step("one", "schedule = true\nsecrets = [\"B_KEY\", \"A_KEY\"]"),
        step("two", "schedule = true\nsecrets = [\"A_KEY\"]")
    );
    let p = good(&text);
    assert_eq!(p.scheduled_secret_names(), ["A_KEY", "B_KEY"]);
    // an unmarked step with secrets still shows in `secret_names` of the push set (010 refuses it there)
    assert_eq!(p.for_push().secret_names(), ["PLAIN_KEY"]);
}

#[test]
#[ignore = "test-first"]
fn scheduled_secret_names_is_empty_without_marked_secrets() {
    let p = good(&format!(
        "{}{}",
        step("a", "secrets = [\"A_KEY\"]"),
        step("m", "schedule = true")
    ));
    assert!(p.scheduled_secret_names().is_empty());
}

#[test]
#[ignore = "test-first"]
fn a_marked_docker_step_may_not_hold_vault_or_secrets() {
    // FR-080 `docker = true` combinations
    refused(&marked(&format!("docker = true\nvault = [{USER}]")));
    refused(&marked("docker = true\nsecrets = [\"HG_API\"]"));
    good(&marked("docker = true"));
    good(&marked("docker = false"));
    // a docker step elsewhere does not touch a marked vault step
    good(&format!(
        "{HEAD}{}{}",
        step("dock", "docker = true"),
        step("claim", &format!("schedule = true\nvault = [{USER}]"))
    ));
}

// ---- vault ----

#[test]
#[ignore = "test-first"]
fn vault_is_allowed_only_on_a_marked_step() {
    // FR-042
    refused(&format!(
        "{HEAD}{}{}",
        step("claim", "schedule = true"),
        step("x", &format!("vault = [{USER}]"))
    ));
    good(&marked(&format!("vault = [{USER}]")));
    refused(&step("x", &format!("vault = [{USER}]")));
}

#[test]
#[ignore = "test-first"]
fn vault_entries_have_exactly_three_string_keys() {
    let cases = [
        "{ domain = \"a.com\", field = \"username\" }",
        "{ domain = \"a.com\", env = \"X_A\" }",
        "{ field = \"username\", env = \"X_A\" }",
        "{ domain = \"a.com\", field = \"username\", env = \"X_A\", note = \"x\" }",
        "{ domain = 1, field = \"username\", env = \"X_A\" }",
        "{ domain = \"a.com\", field = 2, env = \"X_A\" }",
        "{ domain = \"a.com\", field = \"username\", env = [\"X_A\"] }",
        "{}",
        "\"a.com\"",
    ];
    for c in cases {
        refused(&marked(&format!("vault = [{c}]")));
    }
    refused(&marked("vault = \"a.com\""));
    good(&marked("vault = []"));
}

#[test]
#[ignore = "test-first"]
fn vault_domain_is_a_lower_case_dns_name_with_a_dot() {
    // `VaultEntry.domain`
    let entry =
        |d: &str| format!("vault = [{{ domain = \"{d}\", field = \"username\", env = \"X_A\" }}]");
    for d in [
        "honeygain.com",
        "a.b",
        "a-b.example.co.uk",
        "x1.y2",
        "xn--bcher-kva.example",
    ] {
        good(&marked(&entry(d)));
    }
    let long_label = "a".repeat(63);
    let max = format!("{long_label}.{long_label}.{long_label}.{}", "b".repeat(61));
    assert_eq!(max.len(), 253);
    good(&marked(&entry(&max)));
    let over = format!("{max}c");
    for d in [
        "",
        "localhost",
        "HoneyGain.com",
        "honeygain.com.",
        ".honeygain.com",
        "honey..gain.com",
        "https://honeygain.com",
        "honeygain.com/path",
        "honeygain.com:8443",
        "*.honeygain.com",
        "-a.com",
        "a-.com",
        "a_b.com",
        "a b.com",
        "a@b.com",
        "bücher.example",
        "a.com\\n",
        over.as_str(),
    ] {
        refused(&marked(&entry(d)));
    }
}

#[test]
#[ignore = "test-first"]
fn vault_field_is_username_password_or_a_custom_name_but_never_uri() {
    let entry =
        |f: &str| format!("vault = [{{ domain = \"a.com\", field = \"{f}\", env = \"X_A\" }}]");
    let long = "f".repeat(128);
    for f in ["username", "password", "api key", "Pin", long.as_str()] {
        good(&marked(&entry(f)));
    }
    let too_long = "f".repeat(129);
    for f in ["", "uri", too_long.as_str(), "a\\u0000b", "a\\nb"] {
        refused(&marked(&entry(f)));
    }
}

#[test]
#[ignore = "test-first"]
fn vault_env_follows_the_secret_name_rule_and_is_not_reserved() {
    let entry = |e: &str| {
        format!("vault = [{{ domain = \"a.com\", field = \"username\", env = \"{e}\" }}]")
    };
    for e in ["HG_USER", "_x", "lower_case", "A1"] {
        good(&marked(&entry(e)));
    }
    for e in [
        "",
        "1A",
        "A-B",
        "A B",
        "A.B",
        "FACTORY_CI_X",
        "factory_ci_x",
        "BW_PASSWORD",
        "BWS_X",
        "BITWARDENCLI_X",
        "DOCKER_HOST",
        "GITHUB_TOKEN",
        "RUNNER_TEMP",
        "PATH",
        "path",
        "HOME",
        "GIT_DIR",
        "LD_PRELOAD",
        "HTTP_PROXY",
    ] {
        refused(&marked(&entry(e)));
    }
}

#[test]
#[ignore = "test-first"]
fn vault_env_collisions_are_refused() {
    let e = |d: &str, f: &str, env: &str| {
        format!("{{ domain = \"{d}\", field = \"{f}\", env = \"{env}\" }}")
    };
    // repeated in one step
    refused(&marked(&format!(
        "vault = [{}, {}]",
        e("a.com", "username", "X_A"),
        e("a.com", "password", "X_A")
    )));
    // across the step's env, secrets and vault
    refused(&marked(&format!(
        "env = {{ X_A = \"1\" }}\nvault = [{}]",
        e("a.com", "username", "X_A")
    )));
    refused(&marked(&format!(
        "secrets = [\"X_A\"]\nvault = [{}]",
        e("a.com", "username", "X_A")
    )));
    // a name used in any secrets list or env map anywhere in the pipeline
    refused(&format!(
        "{HEAD}{}{}",
        step("other", "secrets = [\"X_A\"]"),
        step(
            "claim",
            &format!(
                "schedule = true\nvault = [{}]",
                e("a.com", "username", "X_A")
            )
        )
    ));
    refused(&format!(
        "{HEAD}{}{}",
        step("other", "env = { X_A = \"1\" }"),
        step(
            "claim",
            &format!(
                "schedule = true\nvault = [{}]",
                e("a.com", "username", "X_A")
            )
        )
    ));
    // one name for two different pairs, in one step and across steps
    refused(&marked(&format!(
        "vault = [{}, {}]",
        e("a.com", "username", "X_A"),
        e("b.com", "username", "X_A")
    )));
    refused(&format!(
        "{HEAD}{}{}",
        step(
            "one",
            &format!(
                "schedule = true\nvault = [{}]",
                e("a.com", "username", "X_A")
            )
        ),
        step(
            "two",
            &format!(
                "schedule = true\nvault = [{}]",
                e("a.com", "password", "X_A")
            )
        )
    ));
    // the same name for the same pair in two steps is fine
    good(&format!(
        "{HEAD}{}{}",
        step(
            "one",
            &format!(
                "schedule = true\nvault = [{}]",
                e("a.com", "username", "X_A")
            )
        ),
        step(
            "two",
            &format!(
                "schedule = true\nvault = [{}]",
                e("a.com", "username", "X_A")
            )
        )
    ));
}

#[test]
#[ignore = "test-first"]
fn vault_limits_are_20_per_step_and_50_per_pipeline() {
    let list = |from: usize, n: usize| -> String {
        let items: Vec<String> = (from..from + n)
            .map(|i| {
                format!("{{ domain = \"d{i}.example.com\", field = \"username\", env = \"V{i}\" }}")
            })
            .collect();
        format!("vault = [{}]", items.join(", "))
    };
    good(&marked(&list(0, 20)));
    refused(&marked(&list(0, 21)));
    // 3 steps of 17 and 16 and 17 is 50; one more is 51
    let steps = |a: usize, b: usize, c: usize| {
        format!(
            "{HEAD}{}{}{}",
            step("s1", &format!("schedule = true\n{}", list(0, a))),
            step("s2", &format!("schedule = true\n{}", list(100, b))),
            step("s3", &format!("schedule = true\n{}", list(200, c)))
        )
    };
    good(&steps(17, 16, 17));
    refused(&steps(17, 17, 17));
}

#[test]
#[ignore = "test-first"]
fn vault_pairs_are_the_distinct_domain_field_pairs_sorted() {
    let text = format!(
        "{HEAD}{}{}",
        step(
            "one",
            "schedule = true\nvault = [\
             { domain = \"b.com\", field = \"password\", env = \"B_P\" }, \
             { domain = \"a.com\", field = \"username\", env = \"A_U\" }]"
        ),
        step(
            "two",
            "schedule = true\nvault = [\
             { domain = \"a.com\", field = \"username\", env = \"A_U\" }, \
             { domain = \"a.com\", field = \"password\", env = \"A_P\" }]"
        )
    );
    let pairs: Vec<(String, String)> = good(&text).vault_pairs();
    let want: Vec<(String, String)> = [
        ("a.com", "password"),
        ("a.com", "username"),
        ("b.com", "password"),
    ]
    .iter()
    .map(|(d, f)| (d.to_string(), f.to_string()))
    .collect();
    assert_eq!(pairs, want);
}

// ---- results ----

fn results(list: &str) -> String {
    marked(&format!("results = [{list}]"))
}

#[test]
#[ignore = "test-first"]
fn results_take_8_strings_of_1_to_80_printable_ascii() {
    // FR-087 `Step.results`
    let eight: Vec<String> = (0..8).map(|i| format!("\"r{i}\"")).collect();
    let nine: Vec<String> = (0..9).map(|i| format!("\"r{i}\"")).collect();
    good(&results(&eight.join(", ")));
    refused(&results(&nine.join(", ")));
    good(&results(&format!("\"{}\"", "a".repeat(80))));
    refused(&results(&format!("\"{}\"", "a".repeat(81))));
    good(&results("\"x\""));
    good(&results("\" ~ \""));
    good(&results(""));
}

#[test]
#[ignore = "test-first"]
fn results_refuse_empty_duplicates_and_anything_outside_0x20_to_0x7e() {
    for bad in [
        "\"\"",
        "\"a\", \"a\"",
        "\"a\\tb\"",
        "\"a\\nb\"",
        "\"a\\u0001\"",
        "\"a\\u007f\"",
        "\"caf\u{e9}\"",
        "\"\u{1f600}\"",
        "\"a\\u0000\"",
        "1",
        "[\"a\"]",
    ] {
        refused(&results(bad));
    }
    refused(&marked("results = \"claimed\""));
}

#[test]
#[ignore = "test-first"]
fn results_on_an_unmarked_step_refuse_the_file() {
    refused(&format!(
        "{HEAD}{}{}",
        step("claim", "schedule = true"),
        step("x", "results = [\"a\"]")
    ));
    refused(&step("x", "results = [\"a\"]"));
}

#[test]
#[ignore = "test-first"]
fn results_are_kept_in_the_declared_order() {
    let p = good(&results("\"claimed\", \"not ready\""));
    assert_eq!(p.steps["claim"].results, ["claimed", "not ready"]);
}
