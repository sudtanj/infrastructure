//! 011 T008 (test-first). Targets `vault::{fetch, read, resolve, uri_matches, mask_lines, runner_image,
//! Reason, Creds, Launch}` with a fake `bw-list` script (a list on stdout, or exit 11 to 15) and, for the
//! tick path, a fake container engine. No real `bw`, no network. FR-042 to FR-047, FR-056, FR-076, SC-007;
//! `data-model.md` `Vault read`; I8, I9, I13. Remove each `#[ignore]` as its test passes.

use crate::util::base64;
use crate::vault::{
    fetch, mask_lines, read, resolve, runner_image, uri_matches, Creds, Launch, Reason,
};
use std::path::PathBuf;
use std::time::{Duration, Instant};

const CANARY: &str = "CANARY-vault-7Q2x";
const PIN: &str = "ghcr.io/o/rust-ci-runner@sha256:0000000000000000000000000000000000000000000000000000000000000000";
const LIMIT: Duration = Duration::from_secs(10);

struct Fx {
    dir: PathBuf,
}

impl Fx {
    fn new() -> Fx {
        let dir = std::env::temp_dir().join(format!("fci-vault-{}", crate::util::random_id()));
        std::fs::create_dir_all(&dir).unwrap();
        Fx { dir }
    }

    /// A stand-in for `bw-list` or for the container engine: records its arguments, its environment and
    /// how often it ran, prints `out` and `err`, then exits `code`.
    fn script(&self, code: i32, out: &str, err: &str, pre: &str) -> String {
        std::fs::write(self.dir.join("out"), out).unwrap();
        std::fs::write(self.dir.join("err"), err).unwrap();
        let d = self.dir.display();
        let text = format!(
            "#!/bin/sh\nd='{d}'\nn=0; [ -f \"$d/count\" ] && n=$(cat \"$d/count\")\necho $((n+1)) > \"$d/count\"\n\
             printf '%s\\n' \"$@\" > \"$d/argv\"\n/usr/bin/env > \"$d/env\"\n{pre}\ncat \"$d/out\"\ncat \"$d/err\" >&2\nexit {code}\n"
        );
        let p = self.dir.join(format!("s-{}.sh", crate::util::random_id()));
        crate::fake::write_exec(&p, &text);
        p.display().to_string()
    }

    fn get(&self, name: &str) -> String {
        std::fs::read_to_string(self.dir.join(name)).unwrap_or_default()
    }

    fn runs(&self) -> usize {
        self.get("count").trim().parse().unwrap_or(0)
    }

    fn argv(&self) -> Vec<String> {
        self.get("argv").lines().map(String::from).collect()
    }
}

impl Drop for Fx {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn creds() -> Creds {
    Creds {
        client_id: "id-CANARY-01".into(),
        client_secret: "sec-CANARY-02".into(),
        password: "pw-CANARY-03".into(),
        org: "org-0000".into(),
        collection: "col-1111".into(),
    }
}

fn direct(script: &str) -> Launch {
    Launch::Direct {
        script: script.to_string(),
    }
}

fn wants(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs
        .iter()
        .map(|(d, f)| (d.to_string(), f.to_string()))
        .collect()
}

/// A login item. `uris` are the URI strings; `fields` are custom `(name, value)` pairs.
fn item(
    id: &str,
    uris: &[&str],
    user: &str,
    pass: &str,
    fields: &[(&str, &str)],
) -> serde_json::Value {
    let u: Vec<_> = uris
        .iter()
        .map(|x| serde_json::json!({"match": null, "uri": x}))
        .collect();
    let f: Vec<_> = fields
        .iter()
        .map(|(n, v)| serde_json::json!({"name": n, "value": v, "type": 0}))
        .collect();
    serde_json::json!({
        "id": id, "type": 1, "name": "item", "organizationId": "org-0000",
        "login": {"username": user, "password": pass, "uris": u},
        "fields": f
    })
}

fn list(items: &[serde_json::Value]) -> String {
    serde_json::Value::Array(items.to_vec()).to_string()
}

fn value(r: &crate::vault::Resolved, d: &str, f: &str) -> String {
    r.values[&(d.to_string(), f.to_string())].clone()
}

// ---- the call: arguments, environment, launch ----

#[test]
fn org_and_collection_are_arguments_and_the_credentials_are_child_environment_only() {
    // FR-044 contract: argv holds org and collection, never a credential
    let fx = Fx::new();
    let s = fx.script(0, "[]", "", "");
    let out = fetch(&direct(&s), &creds(), LIMIT).unwrap();
    assert_eq!(out, "[]");
    assert_eq!(fx.argv(), ["org-0000", "col-1111"]);
    let argv = fx.get("argv");
    for v in ["id-CANARY-01", "sec-CANARY-02", "pw-CANARY-03"] {
        assert!(!argv.contains(v), "{v} is in argv");
    }
    let env = fx.get("env");
    for l in [
        "BW_CLIENTID=id-CANARY-01",
        "BW_CLIENTSECRET=sec-CANARY-02",
        "BW_PASSWORD=pw-CANARY-03",
    ] {
        assert!(
            env.lines().any(|x| x == l),
            "{l} missing from the child environment"
        );
    }
}

#[test]
fn the_tick_path_runs_the_pinned_image_in_a_locked_down_container() {
    // D3: the exact `docker run` of plan.md; values by name (`-e NAME`), so they travel in the child environment
    let fx = Fx::new();
    let engine = fx.script(0, "[]", "", "");
    let l = Launch::Container {
        engine,
        image: PIN.to_string(),
    };
    fetch(&l, &creds(), LIMIT).unwrap();
    let mut got = fx.argv();
    let at = got.iter().position(|a| a == "--name").unwrap();
    assert!(got[at + 1].starts_with("factory-ci-vault-"), "{got:?}");
    got.drain(at..at + 2);
    let want = [
        "run",
        "--rm",
        "--init",
        "--read-only",
        "--cap-drop",
        "ALL",
        "--security-opt",
        "no-new-privileges",
        "--tmpfs",
        "/tmp:rw,size=64m",
        "-e",
        "HOME=/tmp",
        "-e",
        "BW_CLIENTID",
        "-e",
        "BW_CLIENTSECRET",
        "-e",
        "BW_PASSWORD",
        "--entrypoint",
        "/usr/local/bin/bw-list",
        PIN,
        "org-0000",
        "col-1111",
    ];
    assert_eq!(got, want);
    let env = fx.get("env");
    assert!(env.lines().any(|x| x == "BW_PASSWORD=pw-CANARY-03"));
    assert!(!fx.get("argv").contains("CANARY-0"));
}

#[test]
fn a_missing_empty_or_unpinned_runner_image_is_refused() {
    // FR-075: ends `vault unavailable`, no container
    assert_eq!(
        runner_image(&|k| (k == "FACTORY_CI_RUNNER_IMAGE").then(|| PIN.to_string())),
        Ok(PIN.to_string())
    );
    for v in [
        None,
        Some(""),
        Some("ghcr.io/o/rust-ci-runner:latest"),
        Some("ghcr.io/o/rust-ci-runner"),
        Some("ghcr.io/o/rust-ci-runner@sha256:abc"),
        Some("ghcr.io/o/rust-ci-runner@sha256:ZZZZ000000000000000000000000000000000000000000000000000000000000"),
        Some("@sha256:0000000000000000000000000000000000000000000000000000000000000000"),
    ] {
        let got = runner_image(&|k| {
            (k == "FACTORY_CI_RUNNER_IMAGE")
                .then(|| v.map(String::from))
                .flatten()
        });
        assert!(got.is_err(), "{v:?}");
    }
}

#[test]
fn each_exit_code_maps_to_its_reason() {
    // contracts "Failures map to a closed list": 11 login, 12 unlock, 13 list, 14 bw, 15 wipe
    for (code, want) in [
        (11, Reason::Login),
        (12, Reason::Unlock),
        (13, Reason::List),
        (14, Reason::Bw),
        (15, Reason::Wipe),
        (1, Reason::Bw),
        (127, Reason::Bw),
        (255, Reason::Bw),
    ] {
        let fx = Fx::new();
        let s = fx.script(code, "", "", "");
        assert_eq!(
            fetch(&direct(&s), &creds(), LIMIT).unwrap_err(),
            want,
            "exit {code}"
        );
    }
}

#[test]
fn a_script_that_does_not_start_or_does_not_finish_is_a_reason_not_a_hang() {
    let missing = direct("/nonexistent/bw-list");
    assert_eq!(fetch(&missing, &creds(), LIMIT).unwrap_err(), Reason::Bw);
    let fx = Fx::new();
    let s = fx.script(0, "[]", "", "sleep 30");
    let t = Instant::now();
    assert!(fetch(&direct(&s), &creds(), Duration::from_secs(1)).is_err());
    assert!(t.elapsed() < Duration::from_secs(10), "{:?}", t.elapsed());
}

#[test]
fn a_container_that_outlives_the_limit_is_killed_and_removed_by_name() {
    // security F5: killing the engine client leaves the container running
    let fx = Fx::new();
    let pre = "echo \"$@\" >> \"$d/all\"; [ \"$1\" = run ] && sleep 30";
    let engine = fx.script(0, "[]", "", pre);
    let l = Launch::Container {
        engine,
        image: PIN.to_string(),
    };
    assert_eq!(
        fetch(&l, &creds(), Duration::from_secs(1)).unwrap_err(),
        Reason::Bw
    );
    let all = fx.get("all");
    let calls: Vec<&str> = all.lines().collect();
    let name = calls[0]
        .split(' ')
        .skip_while(|a| *a != "--name")
        .nth(1)
        .unwrap();
    assert_eq!(
        calls[1..],
        [format!("kill {name}"), format!("rm -f {name}")]
    );
}

#[test]
fn display_is_the_closed_reason_word_and_nothing_else() {
    // FR-076, loki-lines.md
    for (r, w) in [
        (Reason::Key, "key"),
        (Reason::Bw, "bw"),
        (Reason::Login, "login"),
        (Reason::Unlock, "unlock"),
        (Reason::List, "list"),
        (Reason::Parse, "parse"),
        (Reason::NoMatch, "no match"),
        (Reason::Field, "field"),
        (Reason::Short, "short"),
        (Reason::Wipe, "wipe"),
    ] {
        assert_eq!(r.to_string(), w);
    }
}

#[test]
fn read_retries_a_list_failure_once_and_never_a_login_or_unlock_failure() {
    // D3: one retry in the runner, never after 11 or 12 (the login throttle)
    for (code, runs) in [(11, 1), (12, 1), (13, 2)] {
        let fx = Fx::new();
        let s = fx.script(code, "", "", "");
        let r = read(
            &direct(&s),
            &creds(),
            &wants(&[("a.com", "username")]),
            LIMIT,
        );
        assert!(r.is_err(), "exit {code}");
        assert_eq!(fx.runs(), runs, "exit {code}");
    }
}

#[test]
fn read_returns_the_values_of_the_wanted_pairs() {
    let fx = Fx::new();
    let items = [item(
        "id-1",
        &["https://www.honeygain.com/"],
        "alice",
        "hunter2hunter2",
        &[],
    )];
    let s = fx.script(0, &list(&items), "", "");
    let r = read(
        &direct(&s),
        &creds(),
        &wants(&[("honeygain.com", "username"), ("honeygain.com", "password")]),
        LIMIT,
    )
    .unwrap();
    assert_eq!(value(&r, "honeygain.com", "username"), "alice");
    assert_eq!(value(&r, "honeygain.com", "password"), "hunter2hunter2");
    assert!(r.multi.is_empty());
    assert_eq!(fx.runs(), 1);
}

// ---- the match ----

#[test]
fn uris_that_match_the_domain() {
    // contracts "Match:" plus the allowed shapes
    for u in [
        "https://www.honeygain.com/",
        "https://honeygain.com:8443/x",
        "HTTPS://honeygain.com/",
        "https://HoneyGain.COM/path",
        "https://honeygain.com",
        "https://honeygain.com?x=1",
        "https://honeygain.com#frag",
        "https://honeygain.com./",
        "https://honeygain.com.",
        "https://a.b.honeygain.com/",
        "https://admin.honeygain.com/login",
        "https://honeygain.com:443",
    ] {
        assert!(uri_matches("honeygain.com", u), "{u}");
    }
}

#[test]
fn the_hostile_uri_table_never_matches() {
    // contracts "No match:", each one a unit test
    for u in [
        "http://honeygain.com",
        "https://evilhoneygain.com",
        "https://honeygain.com.evil.test",
        "https://honeygain.com@evil.test",
        "https://evil.test#.honeygain.com",
        "https://evil.test?.honeygain.com",
        "https://evil.test\\.honeygain.com",
        "https://honeygain.com%2eevil.test",
        "https://.honeygain.com",
        "https:///honeygain.com",
        "",
        "honeygain.com",
        "//honeygain.com",
        "ftp://honeygain.com",
        "https:/honeygain.com",
        "https:honeygain.com",
        "https://user:pw@honeygain.com/",
        "https://honeygain.com:8443@evil.test/",
        "https://honeygain.com\t.evil.test",
        "https://honeygain.com\n.evil.test",
        "https://honeygain.com\0",
        "https://honey\u{7}gain.com",
        "https://%68oneygain.com",
        "https://evil.test/honeygain.com",
        "https://evil.test/https://honeygain.com",
        "https://[::1]/",
        "javascript://honeygain.com",
    ] {
        assert!(!uri_matches("honeygain.com", u), "{u:?}");
    }
}

#[test]
fn a_uri_match_implies_https_no_userinfo_and_a_host_on_the_domain() {
    // I8, over concatenations of hostile pieces
    let oracle = |domain: &str, uri: &str| -> bool {
        let Some((scheme, rest)) = uri.split_once("://") else {
            return false;
        };
        if !scheme.eq_ignore_ascii_case("https") {
            return false;
        }
        let end = rest.find(['/', '?', '#', '\\']).unwrap_or(rest.len());
        let auth = &rest[..end];
        if auth.contains('@') || auth.contains('%') || auth.chars().any(char::is_control) {
            return false;
        }
        let host = match auth.rsplit_once(':') {
            Some((h, p)) if p.bytes().all(|b| b.is_ascii_digit()) => h,
            _ => auth,
        };
        let host = host.to_ascii_lowercase();
        let host = host.strip_suffix('.').unwrap_or(&host).to_string();
        !host.is_empty()
            && !host.starts_with('.')
            && (host == domain || host.ends_with(&format!(".{domain}")))
    };
    let schemes = ["https://", "http://", "HTTPS://", "https://", "", "ftp://"];
    let hosts = [
        "www.",
        "evil.",
        "a.",
        "honeygain.com",
        ".com",
        "@",
        "%2e",
        "u:p@",
        ".",
        "x",
        "honeygain",
        "honeygain.com",
        "honeygain.com",
    ];
    let tails = [
        "",
        "",
        "/",
        "?",
        "#",
        "\\",
        ":8443",
        "\t",
        "@evil.test/",
        "/x",
        "/https://honeygain.com",
    ];
    let mut x: u64 = 7;
    let (mut hits, mut total) = (0, 0);
    for _ in 0..6000 {
        let mut pick = |len: usize| {
            x = x.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            (x >> 33) as usize % len
        };
        let mut s = String::from(schemes[pick(schemes.len())]);
        for _ in 0..1 + pick(3) {
            s.push_str(hosts[pick(hosts.len())]);
        }
        s.push_str(tails[pick(tails.len())]);
        total += 1;
        if uri_matches("honeygain.com", &s) {
            hits += 1;
            assert!(oracle("honeygain.com", &s), "matched but should not: {s:?}");
        }
    }
    assert!(hits > 20 && hits < total, "hits {hits} of {total}");
}

#[test]
fn only_login_items_with_a_matching_https_uri_are_candidates() {
    // FR-043
    let mut note = item(
        "id-0",
        &["https://honeygain.com/"],
        "note-user",
        "note-passw0rd",
        &[],
    );
    note["type"] = serde_json::json!(2);
    let items = [
        note,
        item(
            "id-1",
            &["http://honeygain.com/"],
            "plain-http",
            "plain-passw0rd",
            &[],
        ),
        item("id-2", &[], "no-uri", "no-uri-passw0rd", &[]),
        item(
            "id-3",
            &["https://other.com/", "https://www.honeygain.com/"],
            "right-user",
            "right-passw0rd",
            &[],
        ),
    ];
    let r = resolve(&list(&items), &wants(&[("honeygain.com", "username")])).unwrap();
    assert_eq!(value(&r, "honeygain.com", "username"), "right-user");
    assert!(r.multi.is_empty());
}

#[test]
fn two_matches_take_the_lowest_id_in_any_input_order_and_report_the_count() {
    // FR-043, I9: `vault domain matched 2 items`
    let a = item(
        "0000-aaaa",
        &["https://honeygain.com/"],
        "first-user",
        "first-passw0rd",
        &[],
    );
    let b = item(
        "0000-bbbb",
        &["https://www.honeygain.com/"],
        "second-user",
        "second-passw0rd",
        &[],
    );
    let c = item(
        "0000-cccc",
        &["https://honeygain.com/x"],
        "third-user",
        "third-passw0rd",
        &[],
    );
    let orders = [
        [&a, &b, &c],
        [&a, &c, &b],
        [&b, &a, &c],
        [&b, &c, &a],
        [&c, &a, &b],
        [&c, &b, &a],
    ];
    for o in orders {
        let items: Vec<serde_json::Value> = o.iter().map(|v| (*v).clone()).collect();
        let r = resolve(
            &list(&items),
            &wants(&[("honeygain.com", "username"), ("honeygain.com", "password")]),
        )
        .unwrap();
        assert_eq!(value(&r, "honeygain.com", "username"), "first-user");
        assert_eq!(value(&r, "honeygain.com", "password"), "first-passw0rd");
        assert_eq!(r.multi, [3]);
    }
}

#[test]
fn ids_sort_bytewise_not_by_creation_or_case() {
    let items = [
        item(
            "a-lower",
            &["https://x.com/"],
            "lower-user",
            "lower-passw0rd",
            &[],
        ),
        item(
            "Z-upper",
            &["https://x.com/"],
            "upper-user",
            "upper-passw0rd",
            &[],
        ),
    ];
    let r = resolve(&list(&items), &wants(&[("x.com", "username")])).unwrap();
    assert_eq!(value(&r, "x.com", "username"), "upper-user");
    assert_eq!(r.multi, [2]);
}

#[test]
fn a_subdomain_item_with_a_lower_id_wins_over_the_apex_item() {
    // contracts: by the owner's rule
    let items = [
        item(
            "2",
            &["https://honeygain.com/"],
            "apex-user",
            "apex-passw0rd",
            &[],
        ),
        item(
            "1",
            &["https://admin.honeygain.com/"],
            "admin-user",
            "admin-passw0rd",
            &[],
        ),
    ];
    let r = resolve(&list(&items), &wants(&[("honeygain.com", "username")])).unwrap();
    assert_eq!(value(&r, "honeygain.com", "username"), "admin-user");
}

#[test]
fn each_domain_picks_its_own_item_and_both_fields_come_from_one_item() {
    let items = [
        item(
            "1",
            &["https://a.com/"],
            "a-user-1",
            "a-passw0rd-1",
            &[("pin", "1234-a1")],
        ),
        item(
            "2",
            &["https://a.com/", "https://b.com/"],
            "ab-user-2",
            "ab-passw0rd-2",
            &[("pin", "1234-b2")],
        ),
    ];
    let r = resolve(
        &list(&items),
        &wants(&[
            ("a.com", "username"),
            ("a.com", "pin"),
            ("b.com", "password"),
        ]),
    )
    .unwrap();
    assert_eq!(value(&r, "a.com", "username"), "a-user-1");
    assert_eq!(value(&r, "a.com", "pin"), "1234-a1");
    assert_eq!(value(&r, "b.com", "password"), "ab-passw0rd-2");
    assert_eq!(r.multi, [2]);
    assert_eq!(r.values.len(), 3);
}

#[test]
fn a_custom_field_is_read_by_its_exact_name() {
    let items = [item(
        "1",
        &["https://a.com/"],
        "some-user",
        "some-passw0rd",
        &[("API Key", "k-12345678"), ("api key", "wrong-case")],
    )];
    let r = resolve(&list(&items), &wants(&[("a.com", "api key")])).unwrap();
    assert_eq!(value(&r, "a.com", "api key"), "wrong-case");
    assert_eq!(
        resolve(&list(&items), &wants(&[("a.com", "API KEY")])).unwrap_err(),
        Reason::Field
    );
}

#[test]
fn no_matching_item_is_no_match() {
    let items = [item(
        "1",
        &["https://other.com/"],
        "other-user",
        "other-passw0rd",
        &[],
    )];
    assert_eq!(
        resolve(&list(&items), &wants(&[("a.com", "username")])).unwrap_err(),
        Reason::NoMatch
    );
    assert_eq!(
        resolve("[]", &wants(&[("a.com", "username")])).unwrap_err(),
        Reason::NoMatch
    );
}

#[test]
fn a_missing_or_empty_field_is_field() {
    // FR-045
    let missing = item("1", &["https://a.com/"], "some-user", "some-passw0rd", &[]);
    let mut empty = item(
        "1",
        &["https://a.com/"],
        "",
        "some-passw0rd",
        &[("pin", "")],
    );
    let mut nulled = item("1", &["https://a.com/"], "x", "some-passw0rd", &[]);
    nulled["login"]["username"] = serde_json::Value::Null;
    empty["login"]["username"] = serde_json::json!("");
    let w = |f: &str| wants(&[("a.com", f)]);
    assert_eq!(
        resolve(&list(&[missing]), &w("pin")).unwrap_err(),
        Reason::Field
    );
    assert_eq!(
        resolve(&list(&[empty.clone()]), &w("username")).unwrap_err(),
        Reason::Field
    );
    assert_eq!(
        resolve(&list(&[empty]), &w("pin")).unwrap_err(),
        Reason::Field
    );
    assert_eq!(
        resolve(&list(&[nulled]), &w("username")).unwrap_err(),
        Reason::Field
    );
}

#[test]
fn a_value_with_a_nul_is_field() {
    let items = [item(
        "1",
        &["https://a.com/"],
        "some\u{0}user",
        "some-passw0rd",
        &[],
    )];
    assert_eq!(
        resolve(&list(&items), &wants(&[("a.com", "username")])).unwrap_err(),
        Reason::Field
    );
}

#[test]
fn a_value_with_a_trimmed_line_under_4_characters_is_short() {
    // FR-045: single-line and multi-line values
    for v in ["abc", "  abc  ", "good-line\nabc\nanother-line", "x"] {
        let items = [item("1", &["https://a.com/"], v, "some-passw0rd", &[])];
        assert_eq!(
            resolve(&list(&items), &wants(&[("a.com", "username")])).unwrap_err(),
            Reason::Short,
            "{v:?}"
        );
    }
    let items = [item("1", &["https://a.com/"], "abcd", "some-passw0rd", &[])];
    assert!(resolve(&list(&items), &wants(&[("a.com", "username")])).is_ok());
}

#[test]
fn items_that_do_not_match_are_dropped_unread() {
    // contracts rule 1: a broken item that does not match cannot fail the read
    let good = item("1", &["https://a.com/"], "some-user", "some-passw0rd", &[]);
    let broken = serde_json::json!({"id": "0", "type": 1, "login": 5, "fields": "x"});
    let odd = serde_json::json!({"id": 7, "type": "1"});
    let r = resolve(
        &list(&[broken, odd, serde_json::json!(null), good]),
        &wants(&[("a.com", "username")]),
    )
    .unwrap();
    assert_eq!(value(&r, "a.com", "username"), "some-user");
}

// ---- no trace (FR-076, SC-007, I13) ----

fn assert_clean(r: Reason) {
    for text in [r.to_string(), format!("{r:?}")] {
        assert!(
            !text.contains(CANARY) && !text.contains("serde") && !text.contains("expected"),
            "{text}"
        );
    }
}

#[test]
fn malformed_json_holding_a_canary_leaves_no_trace() {
    // serde's own message would quote the value; the reason must be the one word
    let cases = [
        format!("[{{\"id\":\"1\",\"login\":{{\"username\":\"{CANARY}\""),
        format!("\"{CANARY}\""),
        format!("{{\"{CANARY}\":1}}"),
        format!("[\"{CANARY}\"{CANARY}]"),
        format!("not json {CANARY}"),
        String::new(),
        format!("[{{\"id\":\"1\",\"type\":1,\"login\":{{\"username\":\"{CANARY}\",\"uris\":\"https://a.com\"}}}}]"),
    ];
    for c in cases {
        match resolve(&c, &wants(&[("a.com", "username")])) {
            Ok(_) => panic!("accepted {c}"),
            Err(r) => {
                assert_clean(r);
                assert!(
                    [Reason::Parse, Reason::NoMatch].contains(&r),
                    "{r:?} for {c}"
                );
            }
        }
    }
    let top = resolve(&format!("\"{CANARY}\""), &wants(&[("a.com", "username")]));
    assert_eq!(top.err(), Some(Reason::Parse));
}

#[test]
fn bw_list_stderr_and_stdout_on_failure_never_reach_the_reason() {
    // FR-076: no text derived from the script's output
    for code in [1, 11, 12, 13, 14, 15] {
        let fx = Fx::new();
        let s = fx.script(code, CANARY, CANARY, "");
        let r = fetch(&direct(&s), &creds(), LIMIT).unwrap_err();
        assert_clean(r);
    }
    let fx = Fx::new();
    let s = fx.script(0, &format!("{CANARY} not json"), CANARY, "");
    let r = read(
        &direct(&s),
        &creds(),
        &wants(&[("a.com", "username")]),
        LIMIT,
    )
    .unwrap_err();
    assert_clean(r);
    assert_eq!(r, Reason::Parse);
}

// ---- masks ----

#[test]
fn mask_lines_cover_the_value_its_base64_form_and_each_long_line() {
    // FR-046
    let lines = mask_lines("sup3rSecret");
    assert!(
        lines.contains(&"::add-mask::sup3rSecret".to_string()),
        "{lines:?}"
    );
    let b64 = format!("::add-mask::{}", base64(b"sup3rSecret"));
    assert!(lines.contains(&b64), "{lines:?}");
    let multi = "line-one\nline-two\nabc";
    let lines = mask_lines(multi);
    assert!(
        lines.contains(&"::add-mask::line-one".to_string()),
        "{lines:?}"
    );
    assert!(
        lines.contains(&"::add-mask::line-two".to_string()),
        "{lines:?}"
    );
    assert!(
        !lines.contains(&"::add-mask::abc".to_string()),
        "a 3 character line is not masked alone"
    );
    assert!(lines.contains(&format!("::add-mask::{}", base64(multi.as_bytes()))));
}

#[test]
fn mask_lines_escape_percent_cr_and_lf() {
    // FR-046: a raw newline would end the command and expose the rest
    let lines = mask_lines("50%off-now\r\nsecond-line");
    for l in &lines {
        assert!(l.starts_with("::add-mask::"), "{l:?}");
        assert!(!l.contains('\n') && !l.contains('\r'), "{l:?}");
        let body = &l["::add-mask::".len()..];
        for (i, _) in body.match_indices('%') {
            let tail = &body[i + 1..];
            assert!(
                tail.starts_with("25") || tail.starts_with("0A") || tail.starts_with("0D"),
                "{l:?}"
            );
        }
    }
    assert!(
        lines.contains(&"::add-mask::50%25off-now%0D%0Asecond-line".to_string()),
        "{lines:?}"
    );
    assert!(
        lines.contains(&"::add-mask::second-line".to_string()),
        "{lines:?}"
    );
}
