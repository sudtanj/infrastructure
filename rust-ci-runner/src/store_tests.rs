//! 008 T005, T006 (test-first). Targets `Engine::command` (made `pub(crate)`) and `store::{fetch, parse_list,
//! Secrets, StoreError}` with a stub `bws` script. FR-009 to FR-012; I8, I9, I11.
//! Not wired yet: T005 adds `#[cfg(test)] mod store_tests;` to lib.rs, T006 adds `pub mod store;`.
//! Assumed shapes (plan.md "Test-first interface notes"): `Secrets { token, log_url, log_user, log_token }`
//! (all `String`, hand-written `Debug` without values); `fetch(&str, &str, Option<&str>, Duration) ->
//! Result<Secrets, StoreError>`; `parse_list(&str) -> Result<Secrets, StoreError>`; `StoreError` is `Debug`
//! and its `Display` is exactly the fault text of plan.md (`secret store unreachable`, `secret store rejected
//! the access token`, `secret <KEY>: expected 1, found <N>`, `secret <KEY>: unusable value`). Garbage output
//! and a refused server URL display as `secret store unreachable`.
//!
//! 010 T001: the keyed lookup. Planned shapes
//! (plan.md "Lookup interface v1", data-model.md): `parse_list_with(&str, &[String]) -> Result<Fetched,
//! StoreError>`, `fetch_with(&str, &str, Option<&str>, Duration, &[String]) -> Result<Fetched, StoreError>`,
//! `Fetched { secrets: Secrets, held: Held }`, `Held::take(&self, &[String]) -> Result<StepSecrets, NamedError>`,
//! `StepSecrets(pub(crate) BTreeMap<String, String>)` (`Debug` prints names only), `NamedError::{Count {
//! index, found }, Unusable { index }}` (`Debug` and `Display`, no `PartialEq` needed), `REQUIRED_KEYS`.
//! FR-001, FR-003, FR-005 to FR-007, FR-018.

use crate::engine::Engine;
use crate::store::{fetch, fetch_with, parse_list, parse_list_with, Held, NamedError};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::time::{Duration, Instant};

const KEYS: [&str; 4] = [
    "FACTORY_CI_TOKEN",
    "FACTORY_CI_LOG_URL",
    "FACTORY_CI_LOG_USER",
    "FACTORY_CI_LOG_TOKEN",
];
const GOOD: [(&str, &str); 4] = [
    ("FACTORY_CI_TOKEN", "ghp_clonetoken_AAAA1"),
    ("FACTORY_CI_LOG_URL", "https://logs.example.com"),
    ("FACTORY_CI_LOG_USER", "123456"),
    ("FACTORY_CI_LOG_TOKEN", "glc_logtoken_BBBB2"),
];
const ACCESS: &str = "0.access-token-QQ77.secret";
const SHORT: Duration = Duration::from_millis(300);
const LONG: Duration = Duration::from_secs(10);

fn list(pairs: &[(&str, &str)]) -> String {
    let rows: Vec<_> = pairs
        .iter()
        .map(|(k, v)| serde_json::json!({"id": "i", "organizationId": "o", "projectId": "p", "key": k, "value": v, "note": "", "creationDate": "x", "revisionDate": "x"}))
        .collect();
    serde_json::Value::Array(rows).to_string()
}

struct Sandbox {
    dir: PathBuf,
}

impl Sandbox {
    fn new() -> Sandbox {
        let dir = std::env::temp_dir().join(format!("fci-store-{}", crate::util::random_id()));
        std::fs::create_dir_all(&dir).unwrap();
        Sandbox { dir }
    }

    /// A `bws` stand-in. It records argv and its environment per call, then runs `body`
    /// (`$n` is the call number, `$d` the sandbox, `$d/out` the prepared stdout).
    fn bws(&self, out: &str, body: &str) -> String {
        std::fs::write(self.dir.join("out"), out).unwrap();
        let script = format!(
            "#!/bin/sh\nd='{}'\nn=$(( $(cat \"$d/count\" 2>/dev/null || echo 0) + 1 )); echo $n > \"$d/count\"\n\
             printf '%s\\n' \"$@\" > \"$d/argv.$n\"\n/usr/bin/env > \"$d/env.$n\"\n{body}\n",
            self.dir.display()
        );
        let p = self.dir.join("bws.sh");
        std::fs::write(&p, script).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p.display().to_string()
    }

    fn ok(&self) -> String {
        self.bws(&list(&GOOD), "cat \"$d/out\"")
    }

    fn calls(&self) -> usize {
        std::fs::read_to_string(self.dir.join("count")).map_or(0, |t| t.trim().parse().unwrap())
    }

    fn argv(&self, n: usize) -> String {
        std::fs::read_to_string(self.dir.join(format!("argv.{n}"))).unwrap_or_default()
    }

    fn env(&self, n: usize) -> String {
        std::fs::read_to_string(self.dir.join(format!("env.{n}"))).unwrap_or_default()
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn shown(r: Result<crate::store::Secrets, crate::store::StoreError>) -> String {
    let e = r.err().expect("expected an error");
    format!("{e}")
}

fn names(env: &str) -> Vec<String> {
    env.lines()
        .filter_map(|l| l.split_once('='))
        .map(|(k, _)| k.to_string())
        .collect()
}

// ---- engine children (T005): FR-012, I9, I11 ----

#[test]
fn command_removes_the_inherited_token() {
    // `env_remove` acts on the inherited environment: no entry with a value may name the token.
    let e = Engine::new("docker");
    let c = e.command(&["version".to_string()], &[]);
    assert!(!c
        .get_envs()
        .any(|(k, v)| k == "BWS_ACCESS_TOKEN" && v.is_some()));
}

#[test]
fn explicit_env_entry_still_passes() {
    let e = Engine::new("docker");
    let c = e.command(
        &[],
        &[
            ("BWS_ACCESS_TOKEN".to_string(), "explicit".to_string()),
            ("FCI_TOKEN".to_string(), "t".to_string()),
        ],
    );
    let got: Vec<_> = c
        .get_envs()
        .filter_map(|(k, v)| {
            v.map(|v| {
                (
                    k.to_string_lossy().to_string(),
                    v.to_string_lossy().to_string(),
                )
            })
        })
        .collect();
    assert!(
        got.contains(&("BWS_ACCESS_TOKEN".to_string(), "explicit".to_string())),
        "{got:?}"
    );
    assert!(
        got.contains(&("FCI_TOKEN".to_string(), "t".to_string())),
        "{got:?}"
    );
}

#[test]
fn engine_child_env_is_the_allowlist() {
    // A stub engine dumps its environment. cargo sets CARGO_PKG_NAME for every test process.
    let sb = Sandbox::new();
    let stub = sb.bws("", "exit 0");
    let e = Engine::new(&stub);
    let args = vec!["ps".to_string()];
    e.capture(
        &args,
        &[("EXPLICIT_ONE".to_string(), "yes".to_string())],
        LONG,
        None,
    )
    .unwrap();
    let env = sb.env(1);
    assert!(env.lines().any(|l| l == "EXPLICIT_ONE=yes"), "{env}");
    assert!(env.lines().any(|l| l.starts_with("PATH=")), "{env}");
    assert!(!env.contains("CARGO_PKG_NAME"), "{env}");
    assert!(!env.contains("BWS_ACCESS_TOKEN"), "{env}");
    let allowed = [
        "PATH",
        "HOME",
        "DOCKER_HOST",
        "DOCKER_CONFIG",
        "DOCKER_CERT_PATH",
        "DOCKER_TLS_VERIFY",
        "XDG_RUNTIME_DIR",
        "EXPLICIT_ONE",
        // set by sh itself
        "PWD",
        "OLDPWD",
        "SHLVL",
        "_",
    ];
    for n in names(&env) {
        assert!(allowed.contains(&n.as_str()), "{n} is not on the allowlist");
    }
}

// ---- parse_list (T006): FR-010, I8 ----

#[test]
fn one_secret_per_key_is_returned() {
    let mut rows = GOOD.to_vec();
    rows.push(("SOMETHING_ELSE", "ignored-value"));
    rows.push(("FACTORY_CI_LOG_URL_OLD", "https://old.example.com"));
    let s = parse_list(&list(&rows)).ok().expect("a valid list");
    assert_eq!(s.token, GOOD[0].1);
    assert_eq!(s.log_url, GOOD[1].1);
    assert_eq!(s.log_user, GOOD[2].1);
    assert_eq!(s.log_token, GOOD[3].1);
    // fetch passes the same list through and calls `bws secret list -o json` with no project argument
    let sb = Sandbox::new();
    let got = fetch(&sb.ok(), ACCESS, None, LONG).ok().expect("fetch");
    assert_eq!(got.token, GOOD[0].1);
    assert_eq!(sb.argv(1), "secret\nlist\n-o\njson\n");
}

#[test]
fn zero_or_two_matches_name_key_and_count_only() {
    let without = |k: &str| {
        GOOD.iter()
            .filter(|(n, _)| *n != k)
            .cloned()
            .collect::<Vec<_>>()
    };
    for k in KEYS {
        let e = shown(parse_list(&list(&without(k))));
        assert_eq!(e, format!("secret {k}: expected 1, found 0"));
        let mut twice = GOOD.to_vec();
        twice.push((k, "second-value-ZZZ9"));
        let e = shown(parse_list(&list(&twice)));
        assert_eq!(e, format!("secret {k}: expected 1, found 2"));
        assert!(!e.contains("second-value-ZZZ9") && !e.contains("logs.example.com"));
    }
    // a near match (case, spaces) does not count
    let mut near = without("FACTORY_CI_LOG_USER");
    near.push(("factory_ci_log_user", "123456"));
    assert_eq!(
        shown(parse_list(&list(&near))),
        "secret FACTORY_CI_LOG_USER: expected 1, found 0"
    );
}

#[test]
fn value_shapes_are_refused() {
    for k in KEYS {
        for bad in [
            "",
            "abc",
            "a\nb",
            "a\rb",
            "a\0b",
            " lead-value",
            "trail-value ",
            "\tvalue-tab",
            "line\n",
        ] {
            let rows: Vec<(&str, &str)> = GOOD
                .iter()
                .map(|(n, v)| if *n == k { (*n, bad) } else { (*n, *v) })
                .collect();
            let e = shown(parse_list(&list(&rows)));
            assert_eq!(e, format!("secret {k}: unusable value"), "{bad:?}");
        }
        let rows: Vec<(&str, &str)> = GOOD
            .iter()
            .map(|(n, v)| if *n == k { (*n, "abcd") } else { (*n, *v) })
            .collect();
        assert!(
            parse_list(&list(&rows)).is_ok(),
            "4 characters is enough for {k}"
        );
    }
}

#[test]
fn matches_other_than_one_never_return_a_value() {
    // I8: every key count in 0..=3, in random order. Ok only when all four counts are 1.
    let mut x: u64 = 17;
    let mut next = |m: u64| {
        x = x
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        (x >> 33) % m
    };
    for _ in 0..300 {
        let counts: Vec<u64> = KEYS.iter().map(|_| next(4)).collect();
        let mut rows: Vec<(&str, &str)> = vec![];
        for (k, c) in KEYS.iter().zip(&counts) {
            for _ in 0..*c {
                rows.push((*k, "value-1234"));
            }
        }
        rows.push(("NOISE", "value-1234"));
        let r = parse_list(&list(&rows));
        if counts.iter().all(|c| *c == 1) {
            assert!(r.is_ok(), "{counts:?}");
        } else {
            let e = r.err().expect("an error");
            let text = format!("{e} {e:?}");
            assert!(!text.contains("value-1234"), "{text}");
            let bad = KEYS.iter().zip(&counts).find(|(_, c)| **c != 1).unwrap();
            assert!(
                format!("{e}")
                    .starts_with(&format!("secret {}: expected 1, found {}", bad.0, bad.1)),
                "{counts:?} {e}"
            );
        }
    }
}

#[test]
fn secrets_debug_prints_no_value() {
    let s = parse_list(&list(&GOOD)).ok().unwrap();
    let d = format!("{s:?}");
    for (_, v) in GOOD {
        assert!(!d.contains(v), "{d}");
    }
}

// ---- fetch (T006): FR-009 ----

#[test]
fn token_goes_in_env_not_argv() {
    let sb = Sandbox::new();
    fetch(&sb.ok(), ACCESS, Some("https://vault.bitwarden.eu"), LONG)
        .ok()
        .expect("fetch");
    assert!(!sb.argv(1).contains(ACCESS), "token in argv");
    assert!(
        sb.env(1)
            .lines()
            .any(|l| l == format!("BWS_ACCESS_TOKEN={ACCESS}")),
        "{}",
        sb.env(1)
    );
}

#[test]
fn bws_child_env_is_the_allowlist() {
    let sb = Sandbox::new();
    fetch(&sb.ok(), ACCESS, None, LONG).ok().expect("fetch");
    let env = sb.env(1);
    assert!(
        !env.contains("CARGO_PKG_NAME") && !env.contains("BWS_SERVER_URL"),
        "{env}"
    );
    assert!(env.lines().any(|l| l.starts_with("PATH=")), "{env}");
    let allowed = [
        "PATH",
        "HOME",
        "BWS_ACCESS_TOKEN",
        "BWS_SERVER_URL",
        "PWD",
        "OLDPWD",
        "SHLVL",
        "_",
    ];
    for n in names(&env) {
        assert!(allowed.contains(&n.as_str()), "{n} is not on the allowlist");
    }
    // with a server URL the child gets BWS_SERVER_URL, still nothing else
    let sb = Sandbox::new();
    fetch(&sb.ok(), ACCESS, Some("https://vault.bitwarden.com"), LONG)
        .ok()
        .expect("fetch");
    let env = sb.env(1);
    assert!(
        env.lines()
            .any(|l| l == "BWS_SERVER_URL=https://vault.bitwarden.com"),
        "{env}"
    );
    for n in names(&env) {
        assert!(allowed.contains(&n.as_str()), "{n} is not on the allowlist");
    }
}

#[test]
fn rejected_token_is_not_retried() {
    for msg in [
        "Error: 400 Bad Request",
        "Error: 401 Unauthorized",
        "Error: 403 Forbidden",
        "invalid_client",
        "unauthorized",
        "forbidden",
        "Error: invalid access token",
    ] {
        let sb = Sandbox::new();
        let bws = sb.bws("", &format!("echo '{msg}' >&2; exit 1"));
        let e = shown(fetch(&bws, ACCESS, None, LONG));
        assert_eq!(e, "secret store rejected the access token", "{msg}");
        assert_eq!(sb.calls(), 1, "{msg}: retried");
    }
}

#[test]
fn unreachable_is_retried_once() {
    let sb = Sandbox::new();
    let bws = sb.bws("", "echo 'Error: connection refused' >&2; exit 1");
    assert_eq!(
        shown(fetch(&bws, ACCESS, None, LONG)),
        "secret store unreachable"
    );
    assert_eq!(sb.calls(), 2);
    // the second attempt can succeed
    let sb = Sandbox::new();
    let bws = sb.bws(
        &list(&GOOD),
        "[ \"$n\" = 1 ] && { echo 'Error: timed out' >&2; exit 1; }\ncat \"$d/out\"",
    );
    assert!(fetch(&bws, ACCESS, None, LONG).is_ok());
    assert_eq!(sb.calls(), 2);
    // a missing binary is unreachable too, not a panic
    let e = shown(fetch("/nonexistent/bws", ACCESS, None, LONG));
    assert_eq!(e, "secret store unreachable");
}

#[test]
fn slow_bws_times_out_within_the_limit() {
    let sb = Sandbox::new();
    // `exec`: the sleep is the child, so the kill at the limit also closes the pipes
    let bws = sb.bws("", "exec sleep 5");
    let start = Instant::now();
    assert_eq!(
        shown(fetch(&bws, ACCESS, None, SHORT)),
        "secret store unreachable"
    );
    assert!(
        start.elapsed() < Duration::from_secs(4),
        "{:?}",
        start.elapsed()
    );
    assert_eq!(sb.calls(), 2, "one retry after a timeout");
}

#[test]
fn server_url_must_be_https_on_an_allowed_host() {
    for ok in ["https://vault.bitwarden.com", "https://vault.bitwarden.eu"] {
        let sb = Sandbox::new();
        assert!(fetch(&sb.ok(), ACCESS, Some(ok), LONG).is_ok(), "{ok}");
        assert!(
            sb.env(1)
                .lines()
                .any(|l| l == format!("BWS_SERVER_URL={ok}")),
            "{ok}"
        );
    }
    for bad in [
        "http://vault.bitwarden.com",
        "https://vault.bitwarden.com.evil.example",
        "https://evil.example",
        "https://vault.bitwarden.com@evil.example",
        "https://evil.example/vault.bitwarden.com",
        "https://vault.bitwarden.comx",
        "https://evil.example#@vault.bitwarden.com",
        "vault.bitwarden.com",
        "ftp://vault.bitwarden.com",
    ] {
        let sb = Sandbox::new();
        assert_eq!(
            shown(fetch(&sb.ok(), ACCESS, Some(bad), LONG)),
            "secret store unreachable",
            "{bad}"
        );
        assert_eq!(sb.calls(), 0, "{bad}: bws was called");
    }
}

#[test]
fn garbage_output_is_unreadable_and_not_echoed() {
    let cases: [(&str, &str); 5] = [
        ("not json LEAK-OUT-77", "exit 0"),
        ("{\"key\":\"FACTORY_CI_TOKEN\"}", "exit 0"),
        ("[{\"nokey\": 1}]", "exit 0"),
        ("", "exit 0"),
        ("LEAK-OUT-77", "echo 'LEAK-ERR-88 ghp_leak' >&2; exit 1"),
    ];
    for (out, tail) in cases {
        let sb = Sandbox::new();
        let bws = sb.bws(out, &format!("cat \"$d/out\"\n{tail}"));
        let r = fetch(&bws, ACCESS, None, LONG);
        let e = r.err().expect("an error");
        let text = format!("{e} {e:?}");
        assert!(
            !text.contains("LEAK-") && !text.contains("ghp_leak"),
            "{text}"
        );
        assert_eq!(format!("{e}"), "secret store unreachable", "{out:?}");
    }
}

// ---- run_capped (R02): a grandchild that holds the pipe cannot block the return ----

#[test]
fn a_backgrounded_child_holding_stdout_does_not_block_run_capped() {
    use crate::engine::run_capped;
    let sb = Sandbox::new();
    // the shell exits at once; the `sleep` it leaves behind keeps stdout open
    let exits = sb.bws("", "sleep 20 &\necho done");
    let start = Instant::now();
    let r = run_capped(std::process::Command::new(&exits), LONG);
    assert!(r.is_some_and(|(ok, _, _)| ok));
    assert!(
        start.elapsed() < Duration::from_secs(8),
        "{:?}",
        start.elapsed()
    );
    // the shell waits for it: the limit kills the shell and the call still returns
    let waits = sb.bws("", "sleep 20 &\nwait");
    let start = Instant::now();
    assert!(run_capped(std::process::Command::new(&waits), SHORT).is_none());
    assert!(
        start.elapsed() < Duration::from_secs(8),
        "{:?}",
        start.elapsed()
    );
}

// ---- 010 T001: the keyed lookup (FR-001, FR-003, FR-005 to FR-007, FR-018; I10) ----

fn strs(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

/// The held rows of a list that has the four runner keys plus `rows`, for the allowlist `allowed`.
fn held(rows: &[(&str, &str)], allowed: &[&str]) -> Held {
    let mut all = GOOD.to_vec();
    all.extend_from_slice(rows);
    parse_list_with(&list(&all), &strs(allowed))
        .ok()
        .expect("a valid list")
        .held
}

/// Takes `SITE_API_KEY` alone from a list where it holds `value`.
fn one(value: &str) -> Result<std::collections::BTreeMap<String, String>, NamedError> {
    held(&[("SITE_API_KEY", value)], &["SITE_API_KEY"])
        .take(&strs(&["SITE_API_KEY"]))
        .map(|s| s.0)
}

fn shown_with(r: Result<crate::store::Fetched, crate::store::StoreError>) -> String {
    format!("{}", r.err().expect("expected an error"))
}

#[test]
fn held_take_returns_values_by_exact_key() {
    let h = held(
        &[
            ("SITE_API_KEY", "fake-site-value-1111"),
            ("OTHER_KEY", "fake-other-value-2222"),
        ],
        &["SITE_API_KEY", "OTHER_KEY"],
    );
    let got = h.take(&strs(&["SITE_API_KEY"])).ok().expect("one name").0;
    assert_eq!(got.len(), 1);
    assert_eq!(got["SITE_API_KEY"], "fake-site-value-1111");
    let both = h
        .take(&strs(&["OTHER_KEY", "SITE_API_KEY"]))
        .ok()
        .expect("two names")
        .0;
    assert_eq!(
        both.keys().collect::<Vec<_>>(),
        ["OTHER_KEY", "SITE_API_KEY"]
    );
    assert_eq!(both["OTHER_KEY"], "fake-other-value-2222");
    // an empty request is an empty map
    assert!(h.take(&[]).ok().expect("no names").0.is_empty());
}

#[test]
fn held_take_missing_key_is_found_0() {
    let h = held(&[], &["SITE_API_KEY"]);
    let e = h.take(&strs(&["SITE_API_KEY"])).err().expect("missing key");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 0 }),
        "{e:?}"
    );
    assert_eq!(format!("{e}"), "secret #0: expected 1, found 0");
    // a name outside the allowlist is found 0 although the store holds the key
    let h = held(&[("NOT_LISTED", "fake-unlisted-3333")], &["SITE_API_KEY"]);
    let e = h
        .take(&strs(&["NOT_LISTED"]))
        .err()
        .expect("not allowlisted");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 0 }),
        "{e:?}"
    );
    // the four runner values are never reachable through take (I5)
    let e = h
        .take(&strs(&["FACTORY_CI_TOKEN"]))
        .err()
        .expect("runner key");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 0 }),
        "{e:?}"
    );
}

#[test]
fn held_take_duplicate_key_is_found_2() {
    let h = held(
        &[
            ("B_KEY", "fake-b-value-1111"),
            ("A_KEY", "fake-a1-value-2222"),
            ("A_KEY", "fake-a2-value-3333"),
        ],
        &["A_KEY", "B_KEY"],
    );
    let e = h.take(&strs(&["B_KEY", "A_KEY"])).err().expect("duplicate");
    assert!(
        matches!(e, NamedError::Count { index: 1, found: 2 }),
        "{e:?}"
    );
    assert_eq!(format!("{e}"), "secret #1: expected 1, found 2");
    let text = format!("{e} {e:?}");
    assert!(!text.contains("fake-"), "{text}");
    // three rows
    let h = held(
        &[
            ("A_KEY", "fake-1-1111"),
            ("A_KEY", "fake-2-2222"),
            ("A_KEY", "fake-3-3333"),
        ],
        &["A_KEY"],
    );
    let e = h.take(&strs(&["A_KEY"])).err().expect("triplicate");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 3 }),
        "{e:?}"
    );
}

#[test]
fn held_take_key_differing_in_case_does_not_match() {
    for key in [
        "site_api_key",
        "Site_Api_Key",
        "SITE_API_KEY_2",
        "XSITE_API_KEY",
        "SITE_API_KEY ",
        " SITE_API_KEY",
    ] {
        let h = held(&[(key, "fake-site-value-1111")], &["SITE_API_KEY"]);
        let e = h.take(&strs(&["SITE_API_KEY"])).err().expect(key);
        assert!(
            matches!(e, NamedError::Count { index: 0, found: 0 }),
            "{key:?}: {e:?}"
        );
    }
}

#[test]
fn held_take_refuses_empty_blank_and_each_control_character() {
    for v in [
        "",
        "   ",
        "\n",
        "abcd\0efgh",
        "abcd\tefgh",
        "abcd\refgh",
        "abcd\x0befgh",
        "abcd\x0cefgh",
        "abcd\u{85}efgh",
        "abcd\u{2028}efgh",
        "abcd\u{2029}efgh",
    ] {
        let e = one(v).err().unwrap_or_else(|| panic!("{v:?} was accepted"));
        assert!(
            matches!(e, NamedError::Unusable { index: 0 }),
            "{v:?}: {e:?}"
        );
        assert_eq!(format!("{e}"), "secret #0: unusable value", "{v:?}");
    }
    // a value that is not a string is unusable too
    let mut rows: Vec<serde_json::Value> = serde_json::from_str(&list(&GOOD)).unwrap();
    rows.push(serde_json::json!({"key": "SITE_API_KEY", "value": 12345}));
    rows.push(serde_json::json!({"key": "NULL_KEY", "value": null}));
    let h = parse_list_with(
        &serde_json::Value::Array(rows).to_string(),
        &strs(&["SITE_API_KEY", "NULL_KEY"]),
    )
    .ok()
    .expect("the list parses")
    .held;
    for n in ["SITE_API_KEY", "NULL_KEY"] {
        let e = h.take(&strs(&[n])).err().expect(n);
        assert!(matches!(e, NamedError::Unusable { index: 0 }), "{n}: {e:?}");
    }
}

#[test]
fn held_take_line_boundary() {
    // multi-line: every non-blank trimmed line has 8 or more characters; blank inner lines, CRLF and a
    // trailing newline pass; the value comes back unchanged
    for v in [
        "good-line\nabcdefgh",
        "good-line\n\nabcdefgh",
        "good-line\r\nabcdefgh",
        "good-line\nabcdefgh\n",
        "good-line\r\nabcdefgh\r\n",
        "good-line\n  abcdefgh  \nlast-line",
        "-----BEGIN KEY-----\n\nbody-1234\n\n-----END KEY-----\n",
    ] {
        let got = one(v).ok().unwrap_or_else(|| panic!("{v:?} was refused"));
        assert_eq!(got["SITE_API_KEY"], v);
    }
    for v in [
        "good-line\nabc",
        "good-line\n  abc  \nlast-line",
        "abc\ngood-line",
        "good-line\nabcdefgh\nxy\n",
        "good-line\n\n\nab\n\nlast-line",
    ] {
        let e = one(v).err().unwrap_or_else(|| panic!("{v:?} was accepted"));
        assert!(
            matches!(e, NamedError::Unusable { index: 0 }),
            "{v:?}: {e:?}"
        );
    }
    // the floor is 8 characters: a single line of 8 passes, of 7 does not (L5)
    assert_eq!(one("abcdefgh").ok().unwrap()["SITE_API_KEY"], "abcdefgh");
    for v in ["abcdefg", "good-line\nabcdefg", "abcdefgh\nabcdefg\n"] {
        let e = one(v).err().unwrap_or_else(|| panic!("{v:?} was accepted"));
        assert!(
            matches!(e, NamedError::Unusable { index: 0 }),
            "{v:?}: {e:?}"
        );
    }
}

#[test]
fn held_take_refuses_surrounding_whitespace_on_a_single_line() {
    for v in [
        " abcdefgh",
        "abcdefgh ",
        "abcdefgh\n",
        "abcdefgh\r\n",
        "  abcdefgh  ",
        "\nabcdefgh",
    ] {
        let e = one(v).err().unwrap_or_else(|| panic!("{v:?} was accepted"));
        assert!(
            matches!(e, NamedError::Unusable { index: 0 }),
            "{v:?}: {e:?}"
        );
    }
    assert_eq!(
        one("abcdefgh efgh").ok().unwrap()["SITE_API_KEY"],
        "abcdefgh efgh"
    );
}

#[test]
fn held_take_size_cap() {
    let at = "a".repeat(32768);
    assert_eq!(one(&at).ok().expect("32768 bytes")["SITE_API_KEY"], at);
    let e = one(&"a".repeat(32769)).err().expect("32769 bytes");
    assert!(matches!(e, NamedError::Unusable { index: 0 }), "{e:?}");
}

#[test]
fn held_take_passes_unicode_and_equals_untouched() {
    for v in [
        "pä€漢字=x==",
        "========",
        "key=value=more",
        "emoji-😀-ok",
        "a'b\"c\\d$e`f",
    ] {
        let got = one(v).ok().unwrap_or_else(|| panic!("{v:?}"));
        assert_eq!(got["SITE_API_KEY"], v);
    }
}

#[test]
fn held_take_validates_only_the_names_taken() {
    let h = held(
        &[
            ("GOOD_KEY", "fake-good-value-1111"),
            ("BAD_KEY", "bad\0value-2222"),
            ("DUP_KEY", "fake-dup1-value-3333"),
            ("DUP_KEY", "fake-dup2-value-4444"),
        ],
        &["GOOD_KEY", "BAD_KEY", "DUP_KEY", "MISSING_KEY"],
    );
    let got = h
        .take(&strs(&["GOOD_KEY"]))
        .ok()
        .expect("only the good key")
        .0;
    assert_eq!(got.keys().collect::<Vec<_>>(), ["GOOD_KEY"]);
    // asking for the bad one fails the whole call, with the position of the bad name
    let e = h
        .take(&strs(&["GOOD_KEY", "BAD_KEY"]))
        .err()
        .expect("bad value");
    assert!(matches!(e, NamedError::Unusable { index: 1 }), "{e:?}");
    // and fetch_with does not fail on such a list either
    let sb = Sandbox::new();
    let mut rows = GOOD.to_vec();
    rows.push(("BAD_KEY", "bad\0value-2222"));
    rows.push(("DUP_KEY", "fake-dup1-value-3333"));
    rows.push(("DUP_KEY", "fake-dup2-value-4444"));
    let bws = sb.bws(&list(&rows), "cat \"$d/out\"");
    let allowed = strs(&["BAD_KEY", "DUP_KEY", "MISSING_KEY"]);
    assert!(fetch_with(&bws, ACCESS, None, LONG, &allowed).is_ok());
}

#[test]
fn held_take_looks_up_a_repeated_name_once() {
    let h = held(
        &[
            ("SITE_API_KEY", "fake-site-value-1111"),
            ("DUP_KEY", "fake-d1-1111"),
            ("DUP_KEY", "fake-d2-2222"),
        ],
        &["SITE_API_KEY", "DUP_KEY"],
    );
    let got = h
        .take(&strs(&["SITE_API_KEY", "SITE_API_KEY"]))
        .ok()
        .expect("a repeated name")
        .0;
    assert_eq!(got.len(), 1);
    assert_eq!(got["SITE_API_KEY"], "fake-site-value-1111");
    let e = h
        .take(&strs(&["DUP_KEY", "DUP_KEY"]))
        .err()
        .expect("duplicate key");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 2 }),
        "{e:?}"
    );
}

#[test]
fn fetch_with_keeps_only_allowlisted_rows_and_still_needs_the_four_runner_keys() {
    let mut rows = GOOD.to_vec();
    rows.push(("SITE_API_KEY", "fake-site-value-1111"));
    rows.push(("NOT_LISTED", "fake-unlisted-3333"));
    let sb = Sandbox::new();
    let bws = sb.bws(&list(&rows), "cat \"$d/out\"");
    let got = fetch_with(&bws, ACCESS, None, LONG, &strs(&["SITE_API_KEY"]))
        .ok()
        .expect("fetch_with");
    assert_eq!(got.secrets.token, GOOD[0].1);
    assert_eq!(got.secrets.log_url, GOOD[1].1);
    assert_eq!(got.secrets.log_user, GOOD[2].1);
    assert_eq!(got.secrets.log_token, GOOD[3].1);
    assert_eq!(sb.calls(), 1, "one bws call");
    assert_eq!(sb.argv(1), "secret\nlist\n-o\njson\n");
    let ok = got
        .held
        .take(&strs(&["SITE_API_KEY"]))
        .ok()
        .expect("allowlisted")
        .0;
    assert_eq!(ok["SITE_API_KEY"], "fake-site-value-1111");
    // a row that is not on the allowlist was dropped
    let e = got
        .held
        .take(&strs(&["NOT_LISTED"]))
        .err()
        .expect("dropped row");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 0 }),
        "{e:?}"
    );
    // the four runner keys stay required, with the errors of `fetch`
    for k in KEYS {
        let without: Vec<_> = rows.iter().filter(|(n, _)| *n != k).cloned().collect();
        let sb = Sandbox::new();
        let bws = sb.bws(&list(&without), "cat \"$d/out\"");
        let r = fetch_with(&bws, ACCESS, None, LONG, &strs(&["SITE_API_KEY"]));
        assert_eq!(shown_with(r), format!("secret {k}: expected 1, found 0"));
    }
}

#[test]
fn fetch_with_empty_allowlist_equals_fetch() {
    let (sa, sb) = (Sandbox::new(), Sandbox::new());
    let eu = Some("https://vault.bitwarden.eu");
    let a = fetch(&sa.ok(), ACCESS, eu, LONG).ok().expect("fetch");
    let b = fetch_with(&sb.ok(), ACCESS, eu, LONG, &[])
        .ok()
        .expect("fetch_with");
    assert_eq!(
        (&a.token, &a.log_url, &a.log_user, &a.log_token),
        (
            &b.secrets.token,
            &b.secrets.log_url,
            &b.secrets.log_user,
            &b.secrets.log_token
        )
    );
    assert_eq!(sa.argv(1), sb.argv(1));
    let (mut ea, mut eb) = (names(&sa.env(1)), names(&sb.env(1)));
    ea.sort();
    eb.sort();
    assert_eq!(ea, eb);
    assert_eq!((sa.calls(), sb.calls()), (1, 1));
    // nothing is held
    let e = b
        .held
        .take(&strs(&["ANY_KEY"]))
        .err()
        .expect("empty allowlist");
    assert!(
        matches!(e, NamedError::Count { index: 0, found: 0 }),
        "{e:?}"
    );
    // the same errors and the same number of calls for the same failures
    let missing: Vec<_> = GOOD
        .iter()
        .filter(|(n, _)| *n != KEYS[2])
        .cloned()
        .collect();
    let cases = [
        (list(&missing), "cat \"$d/out\""),
        ("not json".to_string(), "cat \"$d/out\""),
        (String::new(), "echo 'Error: 401 Unauthorized' >&2; exit 1"),
        (String::new(), "echo 'connection refused' >&2; exit 1"),
    ];
    for (out, body) in cases {
        let (x, y) = (Sandbox::new(), Sandbox::new());
        let (bx, by) = (x.bws(&out, body), y.bws(&out, body));
        let ex = format!("{}", fetch(&bx, ACCESS, None, LONG).err().expect("fails"));
        let ey = shown_with(fetch_with(&by, ACCESS, None, LONG, &[]));
        assert_eq!(ex, ey, "{body}");
        assert_eq!(x.calls(), y.calls(), "{body}");
    }
}

#[test]
fn fetch_with_retries_once_and_a_rejected_token_is_final() {
    let allowed = strs(&["SITE_API_KEY"]);
    let sb = Sandbox::new();
    let bws = sb.bws("", "echo 'Error: 403 Forbidden' >&2; exit 1");
    assert_eq!(
        shown_with(fetch_with(&bws, ACCESS, None, LONG, &allowed)),
        "secret store rejected the access token"
    );
    assert_eq!(sb.calls(), 1, "a rejected token is not retried");
    let sb = Sandbox::new();
    let bws = sb.bws("", "echo 'Error: connection refused' >&2; exit 1");
    assert_eq!(
        shown_with(fetch_with(&bws, ACCESS, None, LONG, &allowed)),
        "secret store unreachable"
    );
    assert_eq!(sb.calls(), 2, "one retry");
    // the second attempt can succeed
    let sb = Sandbox::new();
    let bws = sb.bws(
        &list(&GOOD),
        "[ \"$n\" = 1 ] && { echo 'Error: timed out' >&2; exit 1; }\ncat \"$d/out\"",
    );
    assert!(fetch_with(&bws, ACCESS, None, LONG, &allowed).is_ok());
    assert_eq!(sb.calls(), 2);
    // a row without a string key is unreadable output
    let sb = Sandbox::new();
    let bws = sb.bws("[{\"nokey\": 1}]", "cat \"$d/out\"");
    assert_eq!(
        shown_with(fetch_with(&bws, ACCESS, None, LONG, &allowed)),
        "secret store unreachable"
    );
}

#[test]
fn fetch_with_refuses_a_foreign_server_url() {
    let allowed = strs(&["SITE_API_KEY"]);
    for bad in [
        "http://vault.bitwarden.com",
        "https://vault.bitwarden.com.evil.example",
        "https://evil.example",
        "https://vault.bitwarden.com@evil.example",
    ] {
        let sb = Sandbox::new();
        assert_eq!(
            shown_with(fetch_with(&sb.ok(), ACCESS, Some(bad), LONG, &allowed)),
            "secret store unreachable",
            "{bad}"
        );
        assert_eq!(sb.calls(), 0, "{bad}: bws was called");
    }
}

#[test]
fn fetch_with_child_env_is_cleared() {
    let sb = Sandbox::new();
    let com = Some("https://vault.bitwarden.com");
    fetch_with(&sb.ok(), ACCESS, com, LONG, &strs(&["SITE_API_KEY"]))
        .ok()
        .expect("fetch_with");
    assert!(!sb.argv(1).contains(ACCESS), "token in argv");
    let env = sb.env(1);
    let want = format!("BWS_ACCESS_TOKEN={ACCESS}");
    assert!(env.lines().any(|l| l == want), "{env}");
    assert!(!env.contains("CARGO_PKG_NAME"), "{env}");
    let allowed = [
        "PATH",
        "HOME",
        "BWS_ACCESS_TOKEN",
        "BWS_SERVER_URL",
        "PWD",
        "OLDPWD",
        "SHLVL",
        "_",
    ];
    for n in names(&env) {
        assert!(allowed.contains(&n.as_str()), "{n} is not on the allowlist");
    }
}

#[test]
fn debug_and_display_of_held_results_and_errors_hold_no_value_and_no_name() {
    let h = held(
        &[
            ("SITE_API_KEY", "fake-held-value-4444"),
            ("DUP_KEY", "fake-dup1-value-5555"),
            ("DUP_KEY", "fake-dup2-value-6666"),
            ("BAD_KEY", "bad\0value-7777"),
        ],
        &["SITE_API_KEY", "DUP_KEY", "BAD_KEY"],
    );
    let no_leak = |what: &str, text: &str| {
        for needle in ["fake-", "value-", "SITE_API_KEY", "DUP_KEY", "BAD_KEY"] {
            assert!(!text.contains(needle), "{what} holds {needle}: {text}");
        }
    };
    no_leak("Held", &format!("{h:?}"));
    for n in ["DUP_KEY", "BAD_KEY"] {
        let e = h.take(&strs(&[n])).err().expect(n);
        no_leak("NamedError", &format!("{e} {e:?}"));
    }
    // the map prints no value; it may print names
    let s = h.take(&strs(&["SITE_API_KEY"])).ok().expect("one name");
    let text = format!("{s:?}");
    assert!(!text.contains("fake-held-value-4444"), "{text}");
}

// ---- 013 T005: the project argument, `fetch_json`, `watch_text` (data-model.md ListError) ----
// Planned shapes: `fetch_json(&str, &str, Option<&str>, Duration, Option<&str>) -> Result<String,
// StoreError>` (the raw JSON, so `ci` parses one answer twice); `watch_text(&str) -> Result<String,
// ListError>` with `ListError::{Missing, Many(usize), Empty}`. The project follows `secret list` as its
// own argv entry, as the plan script passes it.
mod list_key {
    use super::*;
    use crate::store::{fetch_json, watch_text, ListError, StoreError};

    const KEY: &str = "FACTORY_CI_REPOS";
    const TEXT: &str = "[[watch]]\nrepo = \"o/r\"\nid = 1\n";

    fn rows(pairs: &[(&str, &str)]) -> String {
        list(pairs)
    }

    #[test]
    fn project_is_one_argv_entry_after_secret_list() {
        let sb = Sandbox::new();
        let r = fetch_json(&sb.ok(), ACCESS, None, LONG, Some("proj-0123-abcd"));
        assert!(r.is_ok(), "{r:?}");
        assert_eq!(
            sb.argv(1).lines().collect::<Vec<_>>(),
            ["secret", "list", "proj-0123-abcd", "-o", "json"]
        );
        let sb = Sandbox::new();
        assert!(fetch_json(&sb.ok(), ACCESS, None, LONG, None).is_ok());
        assert_eq!(
            sb.argv(1).lines().collect::<Vec<_>>(),
            ["secret", "list", "-o", "json"]
        );
    }

    #[test]
    fn fetch_json_returns_the_raw_answer() {
        let sb = Sandbox::new();
        let raw = list(&GOOD);
        let out = fetch_json(&sb.ok(), ACCESS, None, LONG, None).unwrap();
        assert_eq!(out, raw);
    }

    #[test]
    fn a_bad_project_is_refused_before_any_call() {
        let long65 = "a".repeat(65);
        for p in [
            "",
            "-x",
            "--all",
            "-",
            "a b",
            "a;b",
            "a\nb",
            "a/b",
            "a$b",
            "é",
            "a.b",
            "a_b",
            "a'b",
            long65.as_str(),
        ] {
            let sb = Sandbox::new();
            let r = fetch_json(&sb.ok(), ACCESS, None, LONG, Some(p));
            assert_eq!(r, Err(StoreError::Unreachable), "{p:?}");
            assert_eq!(sb.calls(), 0, "{p:?} reached bws");
        }
    }

    #[test]
    fn a_project_of_64_characters_or_a_uuid_is_passed() {
        let ok64 = format!("{}-{}", "A".repeat(31), "9".repeat(32));
        assert_eq!(ok64.len(), 64);
        for p in [
            ok64.as_str(),
            "0b2a39c1-5d4e-4f6a-8b7c-123456789abc",
            "a",
            "9",
        ] {
            let sb = Sandbox::new();
            assert!(
                fetch_json(&sb.ok(), ACCESS, None, LONG, Some(p)).is_ok(),
                "{p}"
            );
            assert_eq!(sb.calls(), 1, "{p}");
        }
    }

    #[test]
    fn fetch_json_retries_once_on_a_transient_failure() {
        let sb = Sandbox::new();
        let bws = sb.bws("", "echo 'Error: connection refused' >&2; exit 1");
        assert_eq!(
            fetch_json(&bws, ACCESS, None, LONG, Some("p1")),
            Err(StoreError::Unreachable)
        );
        assert_eq!(sb.calls(), 2);
        let sb = Sandbox::new();
        let bws = sb.bws(
            &list(&GOOD),
            "[ \"$n\" = 1 ] && { echo 'Error: timed out' >&2; exit 1; }\ncat \"$d/out\"",
        );
        assert!(fetch_json(&bws, ACCESS, None, LONG, Some("p1")).is_ok());
        assert_eq!(sb.calls(), 2);
        // the project rides on the retry too
        assert_eq!(sb.argv(2).lines().nth(2), Some("p1"));
    }

    #[test]
    fn fetch_json_never_retries_a_400_401_or_403() {
        for msg in [
            "Error: 400 Bad Request",
            "Error: 401 Unauthorized",
            "Error: 403 Forbidden",
        ] {
            let sb = Sandbox::new();
            let bws = sb.bws("", &format!("echo '{msg}' >&2; exit 1"));
            assert_eq!(
                fetch_json(&bws, ACCESS, None, LONG, Some("p1")),
                Err(StoreError::Rejected),
                "{msg}"
            );
            assert_eq!(sb.calls(), 1, "{msg}: retried");
        }
    }

    #[test]
    fn fetch_json_refuses_a_foreign_server_url_and_keeps_the_token_out_of_argv() {
        let sb = Sandbox::new();
        let r = fetch_json(&sb.ok(), ACCESS, Some("https://evil.example"), LONG, None);
        assert_eq!(r, Err(StoreError::Unreachable));
        assert_eq!(sb.calls(), 0);
        let sb = Sandbox::new();
        fetch_json(&sb.ok(), ACCESS, None, LONG, Some("p1")).unwrap();
        assert!(!sb.argv(1).contains(ACCESS));
        assert!(sb
            .env(1)
            .lines()
            .any(|l| l == format!("BWS_ACCESS_TOKEN={ACCESS}")));
    }

    #[test]
    fn watch_text_returns_the_value_of_the_one_row() {
        let j = rows(&[(KEY, TEXT)]);
        assert_eq!(watch_text(&j), Ok(TEXT.to_string()));
    }

    #[test]
    fn watch_text_keeps_newlines_tabs_and_the_trailing_newline() {
        let v = "# c\r\n[[watch]]\n\trepo = \"o/r\"\n\n";
        assert_eq!(watch_text(&rows(&[(KEY, v)])), Ok(v.to_string()));
    }

    #[test]
    fn watch_text_finds_one_row_among_thirty() {
        let owned: Vec<(String, String)> = (0..30)
            .map(|i| (format!("OTHER_{i}"), format!("value-{i}-xxxxxxxx")))
            .collect();
        let mut pairs: Vec<(&str, &str)> = owned
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        pairs.insert(17, (KEY, TEXT));
        assert_eq!(watch_text(&rows(&pairs)), Ok(TEXT.to_string()));
    }

    #[test]
    fn watch_text_is_missing_without_an_exact_key() {
        assert_eq!(watch_text(&rows(&[])), Err(ListError::Missing));
        assert_eq!(watch_text(&rows(&GOOD)), Err(ListError::Missing));
        for k in [
            "factory_ci_repos",
            "Factory_Ci_Repos",
            "FACTORY_CI_REPOS_X",
            "XFACTORY_CI_REPOS",
            "FACTORY_CI_REPO",
            " FACTORY_CI_REPOS",
        ] {
            assert_eq!(
                watch_text(&rows(&[(k, TEXT)])),
                Err(ListError::Missing),
                "{k}"
            );
        }
    }

    #[test]
    fn watch_text_counts_the_rows_before_it_judges_the_value() {
        assert_eq!(
            watch_text(&rows(&[(KEY, TEXT), (KEY, TEXT)])),
            Err(ListError::Many(2))
        );
        assert_eq!(
            watch_text(&rows(&[(KEY, TEXT), (KEY, ""), (KEY, TEXT)])),
            Err(ListError::Many(3))
        );
        assert_eq!(
            watch_text(&rows(&[(KEY, ""), (KEY, TEXT)])),
            Err(ListError::Many(2))
        );
    }

    #[test]
    fn watch_text_is_empty_for_blank_null_absent_and_non_string_values() {
        for v in ["", " ", "\n", " \t\r\n ", "\u{a0}"] {
            assert_eq!(
                watch_text(&rows(&[(KEY, v)])),
                Err(ListError::Empty),
                "{v:?}"
            );
        }
        let one = |value: &str| format!("[{{\"id\":\"i\",\"key\":\"{KEY}\"{value}}}]");
        for v in [
            ",\"value\":null",
            ",\"value\":5",
            ",\"value\":true",
            ",\"value\":[]",
            ",\"value\":{}",
            "",
        ] {
            assert_eq!(watch_text(&one(v)), Err(ListError::Empty), "{v}");
        }
    }

    #[test]
    fn list_errors_hold_no_list_text() {
        let secret = "SECRETMARK_LISTTEXT";
        let e = watch_text(&rows(&[(KEY, secret), (KEY, secret)])).unwrap_err();
        assert!(!format!("{e:?}").contains(secret));
    }
}

// ---- 014 T005 (test-first): the write calls ----
// Planned shapes: `Row { id, key, value: String }` (fields visible in the crate, no `Debug`), `list_rows(&str, &str,
// Option<&str>, Duration, &str) -> Result<Vec<Row>, StoreError>` (bws, token, server, limit, project),
// `create_secret(&str, &str, Option<&str>, Duration, &str, &str, &str) -> Result<(), WriteError>` (bws, token,
// server, limit, project, key, value), `edit_secret(&str, &str, Option<&str>, Duration, &str, &str) ->
// Result<(), WriteError>` (bws, token, server, limit, id, value), `usable_secret` is `pub(crate)`. `WriteError` is
// opaque here: the tests only ask `is_ok` and `is_err`. FR-019, FR-022, FR-026; I2, I12 (store half), I6.
mod write_calls {
    use super::*;
    use crate::store::{create_secret, edit_secret, list_rows, usable_secret, StoreError};

    const WRITE: &str = "0.write-token-ZZ99.fakefake";
    const PROJ: &str = "0b2a39c1-5d4e-4f6a-8b7c-123456789abc";
    const ID: &str = "11111111-2222-3333-4444-555555555555";

    fn rows(items: &[(&str, &str, &str)]) -> String {
        let v: Vec<_> = items
            .iter()
            .map(|(id, k, v)| serde_json::json!({"id": id, "organizationId": "o", "projectId": "p", "key": k, "value": v, "note": "", "creationDate": "x", "revisionDate": "x"}))
            .collect();
        serde_json::Value::Array(v).to_string()
    }

    /// A stub that prints marker text on both streams, then exits with `code`.
    fn noisy(sb: &Sandbox, code: i32) -> String {
        sb.bws(
            "",
            &format!(
                "echo SECRETMARK-OUT; echo SECRETMARK-ERR >&2; echo $# > \"$d/argc\"; exit {code}"
            ),
        )
    }

    fn argc(sb: &Sandbox) -> usize {
        std::fs::read_to_string(sb.dir.join("argc"))
            .unwrap()
            .trim()
            .parse()
            .unwrap()
    }

    fn env_is_one_token(sb: &Sandbox, n: usize, token: &str, other: &str) {
        let env = sb.env(n);
        assert!(
            env.lines()
                .any(|l| l == format!("BWS_ACCESS_TOKEN={token}")),
            "{env}"
        );
        assert!(
            !env.contains(other),
            "the other token is in the child: {env}"
        );
        let allowed = [
            "PATH",
            "HOME",
            "BWS_ACCESS_TOKEN",
            "BWS_SERVER_URL",
            "PWD",
            "OLDPWD",
            "SHLVL",
            "_",
        ];
        for k in names(&env) {
            assert!(allowed.contains(&k.as_str()), "{k} is not on the allowlist");
        }
    }

    // ---- list_rows ----

    #[test]
    #[ignore = "test-first"]
    fn list_rows_returns_id_key_and_value_of_every_row() {
        let sb = Sandbox::new();
        let bws = sb.bws(
            &rows(&[
                (ID, "NAME_ONE", "valueone1"),
                ("id-2", "OTHER_KEY", "valuetwo2"),
            ]),
            "cat \"$d/out\"",
        );
        let got = list_rows(&bws, WRITE, None, LONG, PROJ).ok().expect("rows");
        assert_eq!(got.len(), 2);
        assert_eq!(
            (
                got[0].id.as_str(),
                got[0].key.as_str(),
                got[0].value.as_str()
            ),
            (ID, "NAME_ONE", "valueone1")
        );
        assert_eq!(got[1].key, "OTHER_KEY");
        assert_eq!(
            sb.argv(1).lines().collect::<Vec<_>>(),
            ["secret", "list", PROJ, "-o", "json"]
        );
        env_is_one_token(&sb, 1, WRITE, ACCESS);
        // an empty project is an empty list, not an error
        let sb = Sandbox::new();
        let bws = sb.bws("[]", "cat \"$d/out\"");
        assert_eq!(
            list_rows(&bws, WRITE, None, LONG, PROJ)
                .ok()
                .map(|r| r.len()),
            Some(0)
        );
    }

    #[test]
    #[ignore = "test-first"]
    fn list_rows_sends_the_given_token_and_no_other_token_variable() {
        let sb = Sandbox::new();
        let bws = sb.bws("[]", "cat \"$d/out\"");
        assert!(list_rows(&bws, WRITE, Some("https://vault.bitwarden.eu"), LONG, PROJ).is_ok());
        let env = sb.env(1);
        assert!(!env.contains("BWS_ACCESS_TOKEN_EXPORT"), "{env}");
        assert!(
            env.lines()
                .any(|l| l == "BWS_SERVER_URL=https://vault.bitwarden.eu"),
            "{env}"
        );
        env_is_one_token(&sb, 1, WRITE, "0.other-token");
        assert!(!sb.argv(1).contains(WRITE), "token in argv");
    }

    #[test]
    #[ignore = "test-first"]
    fn a_list_that_is_not_an_array_is_unreachable() {
        for answer in [
            "{\"a\": 1}",
            "not json",
            "",
            "null",
            "\"x\"",
            "[{\"id\": \"i\"}]",
        ] {
            let sb = Sandbox::new();
            let bws = sb.bws(answer, "cat \"$d/out\"");
            let r = list_rows(&bws, WRITE, None, LONG, PROJ);
            assert!(matches!(r, Err(StoreError::Unreachable)), "{answer:?}");
        }
    }

    #[test]
    #[ignore = "test-first"]
    fn a_list_failure_is_rejected_for_the_auth_words_and_unreachable_otherwise() {
        for msg in [
            "Error: 401 Unauthorized",
            "Error: 403 Forbidden",
            "Error: 400 Bad Request",
        ] {
            let sb = Sandbox::new();
            let bws = sb.bws("", &format!("echo '{msg}' >&2; exit 1"));
            let r = list_rows(&bws, WRITE, None, LONG, PROJ);
            assert!(matches!(r, Err(StoreError::Rejected)), "{msg}");
            assert_eq!(sb.calls(), 1, "{msg}: retried");
        }
        let sb = Sandbox::new();
        let bws = sb.bws("", "echo 'Error: connection refused' >&2; exit 1");
        let r = list_rows(&bws, WRITE, None, LONG, PROJ);
        assert!(matches!(r, Err(StoreError::Unreachable)));
        let r = list_rows("/nonexistent/bws", WRITE, None, LONG, PROJ);
        assert!(matches!(r, Err(StoreError::Unreachable)));
    }

    #[test]
    #[ignore = "test-first"]
    fn a_bad_project_or_server_is_refused_before_any_call() {
        let sb = Sandbox::new();
        let bws = sb.bws("[]", "cat \"$d/out\"");
        for p in ["", "-x", "--all", "a b", "a;b", "a/b"] {
            let r = list_rows(&bws, WRITE, None, LONG, p);
            assert!(matches!(r, Err(StoreError::Unreachable)), "{p:?}");
            assert!(create_secret(&bws, WRITE, None, LONG, p, "NAME_ONE", "valueone1").is_err());
        }
        let r = list_rows(&bws, WRITE, Some("https://evil.example"), LONG, PROJ);
        assert!(matches!(r, Err(StoreError::Unreachable)));
        assert!(create_secret(
            &bws,
            WRITE,
            Some("https://evil.example"),
            LONG,
            PROJ,
            "NAME_ONE",
            "valueone1"
        )
        .is_err());
        assert!(edit_secret(
            &bws,
            WRITE,
            Some("https://evil.example"),
            LONG,
            ID,
            "valueone1"
        )
        .is_err());
        assert_eq!(sb.calls(), 0, "a refused input reached bws");
    }

    // ---- create_secret ----

    #[test]
    #[ignore = "test-first"]
    fn create_argv_is_the_pinned_shape_with_the_value_as_one_entry() {
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        let r = create_secret(&bws, WRITE, None, LONG, PROJ, "NAME_ONE", "valueone1");
        assert_eq!(r.ok(), Some(()));
        assert_eq!(
            sb.argv(1).lines().collect::<Vec<_>>(),
            [
                "secret",
                "create",
                "-o",
                "none",
                "--",
                "NAME_ONE",
                "valueone1",
                PROJ
            ]
        );
        assert_eq!(argc(&sb), 8);
        env_is_one_token(&sb, 1, WRITE, ACCESS);
        assert!(
            !sb.env(1).contains("valueone1"),
            "the value is in the child env"
        );
        assert!(!sb.argv(1).contains(WRITE), "token in argv");
    }

    #[test]
    #[ignore = "test-first"]
    fn a_value_starting_with_a_dash_or_holding_lines_is_one_entry_after_the_separator() {
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        assert!(create_secret(&bws, WRITE, None, LONG, PROJ, "NAME_ONE", "-dashvalue-9").is_ok());
        let a = sb.argv(1);
        let at = a.lines().position(|l| l == "--").expect("separator");
        assert_eq!(a.lines().nth(at + 2), Some("-dashvalue-9"), "{a}");
        // two lines in one value: still one argument
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        assert!(create_secret(
            &bws,
            WRITE,
            None,
            LONG,
            PROJ,
            "NAME_ONE",
            "lineone-11\nlinetwo-22"
        )
        .is_ok());
        assert_eq!(argc(&sb), 8);
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        assert!(create_secret(
            &bws,
            WRITE,
            None,
            LONG,
            PROJ,
            "NAME_ONE",
            "--value=x y;z $HOME"
        )
        .is_ok());
        assert_eq!(argc(&sb), 8);
    }

    #[test]
    #[ignore = "test-first"]
    fn create_drops_the_output_and_is_never_retried() {
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        let r: Result<(), _> =
            create_secret(&bws, WRITE, None, LONG, PROJ, "NAME_ONE", "valueone1");
        assert!(r.is_ok());
        assert_eq!(sb.calls(), 1);
        for code_msg in [
            "exit 1",
            "echo 'Error: connection refused' >&2; exit 1",
            "echo 'Error: 401 Unauthorized' >&2; exit 1",
            "echo 'Error: 403 Forbidden' >&2; exit 1",
        ] {
            let sb = Sandbox::new();
            let bws = sb.bws("", code_msg);
            let r = create_secret(&bws, WRITE, None, LONG, PROJ, "NAME_ONE", "valueone1");
            assert!(r.is_err(), "{code_msg}");
            assert_eq!(sb.calls(), 1, "{code_msg}: a failed write was repeated");
        }
        let r = create_secret(
            "/nonexistent/bws",
            WRITE,
            None,
            LONG,
            PROJ,
            "NAME_ONE",
            "valueone1",
        );
        assert!(r.is_err());
    }

    #[test]
    #[ignore = "test-first"]
    fn a_slow_create_stops_at_the_cap_after_one_call() {
        let sb = Sandbox::new();
        let bws = sb.bws("", "exec sleep 5");
        let start = Instant::now();
        let r = create_secret(&bws, WRITE, None, SHORT, PROJ, "NAME_ONE", "valueone1");
        assert!(r.is_err());
        assert!(
            start.elapsed() < Duration::from_secs(4),
            "{:?}",
            start.elapsed()
        );
        assert_eq!(sb.calls(), 1, "a timed out write was repeated");
        let sb = Sandbox::new();
        let bws = sb.bws("", "exec sleep 5");
        let start = Instant::now();
        assert!(edit_secret(&bws, WRITE, None, SHORT, ID, "valueone1").is_err());
        assert!(
            start.elapsed() < Duration::from_secs(4),
            "{:?}",
            start.elapsed()
        );
        assert_eq!(sb.calls(), 1);
    }

    // ---- edit_secret ----

    #[test]
    #[ignore = "test-first"]
    fn edit_argv_is_the_pinned_shape_with_the_value_in_the_value_option() {
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        assert!(edit_secret(&bws, WRITE, None, LONG, ID, "valuetwo2").is_ok());
        assert_eq!(
            sb.argv(1).lines().collect::<Vec<_>>(),
            [
                "secret",
                "edit",
                "--value=valuetwo2",
                "-o",
                "none",
                "--",
                ID
            ]
        );
        assert_eq!(argc(&sb), 7);
        env_is_one_token(&sb, 1, WRITE, ACCESS);
        assert!(!sb.env(1).contains("valuetwo2"));
        assert!(!sb.argv(1).contains(WRITE));
    }

    #[test]
    #[ignore = "test-first"]
    fn an_edit_value_with_a_dash_or_lines_is_one_entry() {
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        assert!(edit_secret(&bws, WRITE, None, LONG, ID, "-dashvalue-9").is_ok());
        assert_eq!(sb.argv(1).lines().nth(2), Some("--value=-dashvalue-9"));
        let sb = Sandbox::new();
        let bws = noisy(&sb, 0);
        assert!(edit_secret(&bws, WRITE, None, LONG, ID, "lineone-11\nlinetwo-22").is_ok());
        assert_eq!(argc(&sb), 7);
    }

    #[test]
    #[ignore = "test-first"]
    fn a_failed_edit_is_an_error_after_one_call() {
        for body in [
            "exit 1",
            "echo 'Error: 401 Unauthorized' >&2; exit 1",
            "echo 'boom' >&2; exit 2",
        ] {
            let sb = Sandbox::new();
            let bws = sb.bws("", body);
            assert!(
                edit_secret(&bws, WRITE, None, LONG, ID, "valuetwo2").is_err(),
                "{body}"
            );
            assert_eq!(sb.calls(), 1, "{body}");
        }
    }

    // ---- no delete, one source of truth for the value rule ----

    #[test]
    fn store_source_has_no_delete_call() {
        // I2, FR-022: no path removes or renames a key
        let src = include_str!("store.rs").to_lowercase();
        assert!(!src.contains("secret delete"));
        assert!(!src.contains("\"delete\""));
        assert!(!src.contains("secret\", \"delete"));
    }

    #[test]
    #[ignore = "test-first"]
    fn usable_secret_is_visible_to_the_exporter_and_keeps_its_rule() {
        for ok in [
            "abcdefgh",
            "abcd efgh",
            "abcdefgh\nabcdefgh",
            "abcdefgh\n\nabcdefgh",
            "abcdefgh\r\nabcdefgh",
            "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}",
        ] {
            assert!(usable_secret(ok), "{ok:?}");
        }
        for bad in [
            "",
            "        ",
            "abcdefg",
            "abcdefgh\nabcdefg",
            "abcdefgh\n",
            " abcdefgh",
            "abcdefgh ",
            "abcdefgh\tx",
            "abcdefgh\0",
            "abc\u{e9}efg",
            "abcdefgh\u{2028}abcdefgh",
        ] {
            assert!(!usable_secret(bad), "{bad:?}");
        }
        assert!(usable_secret(&"a".repeat(32768)));
        assert!(!usable_secret(&"a".repeat(32769)));
    }
}
