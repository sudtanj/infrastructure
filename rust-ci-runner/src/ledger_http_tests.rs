//! 011 T004 (test-first), the HTTP half: `ledger::HttpClaims` against a `tiny_http` server. Own process
//! group in `.factory-ci.toml` (T017). FR-003, FR-063, FR-078, FR-079, FR-089; contracts/ledger.md
//! "Calls" and "Rules". Remove each `#[ignore]` as its test passes.

use crate::github::Release;
use crate::ledger::{base, Claims, Created, HttpClaims, LedgerError, API};
use std::io::Read;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const TOKEN: &str = "ghp_SCHEDULE0123456789abcdefTOKEN";
const NOW: i64 = 1_795_651_200;
const DATE: &str = "Thu, 26 Nov 2026 00:00:00 GMT";
const TAG: &str = "factory-ci-schedule/p/20261126T000000Z-0";
const SHA: &str = "0123456789abcdef0123456789abcdef01234567";
const BODY: &str = "r.1795651300.0123456789abcdef";

#[derive(Clone, Debug)]
struct Req {
    method: String,
    url: String,
    headers: Vec<(String, String)>,
    body: String,
    at: Instant,
}

impl Req {
    fn header(&self, name: &str) -> String {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.clone())
            .unwrap_or_default()
    }
}

struct Reply {
    code: u16,
    headers: Vec<(String, String)>,
    body: String,
}

fn reply(code: u16, body: &str) -> Reply {
    Reply {
        code,
        headers: vec![("Date".into(), DATE.into())],
        body: body.to_string(),
    }
}

impl Reply {
    fn with(mut self, k: &str, v: &str) -> Reply {
        self.headers.push((k.to_string(), v.to_string()));
        self
    }
}

struct Mock {
    url: String,
    server: Arc<tiny_http::Server>,
    seen: Arc<Mutex<Vec<Req>>>,
}

impl Drop for Mock {
    fn drop(&mut self) {
        self.server.unblock();
    }
}

impl Mock {
    fn seen(&self) -> Vec<Req> {
        self.seen.lock().unwrap().clone()
    }
}

fn mock(handler: impl Fn(&Req) -> Reply + Send + 'static) -> Mock {
    let server = Arc::new(tiny_http::Server::http("127.0.0.1:0").unwrap());
    let port = server.server_addr().to_ip().unwrap().port();
    let seen: Arc<Mutex<Vec<Req>>> = Arc::default();
    let (srv, log) = (server.clone(), seen.clone());
    std::thread::spawn(move || {
        for mut rq in srv.incoming_requests() {
            let mut body = String::new();
            let _ = rq.as_reader().read_to_string(&mut body);
            let r = Req {
                method: rq.method().to_string(),
                url: rq.url().to_string(),
                headers: rq
                    .headers()
                    .iter()
                    .map(|h| (h.field.to_string(), h.value.to_string()))
                    .collect(),
                body,
                at: Instant::now(),
            };
            let out = handler(&r);
            log.lock().unwrap().push(r);
            let mut resp = tiny_http::Response::from_string(out.body).with_status_code(out.code);
            for (k, v) in out.headers {
                resp = resp.with_header(
                    tiny_http::Header::from_bytes(k.as_bytes(), v.as_bytes()).unwrap(),
                );
            }
            let _ = rq.respond(resp);
        }
    });
    Mock {
        url: format!("http://127.0.0.1:{port}"),
        server,
        seen,
    }
}

fn client(m: &Mock) -> HttpClaims {
    HttpClaims::new(&m.url, "o/r", TOKEN).with_timing(Duration::ZERO, Duration::ZERO)
}

#[test]
#[ignore = "test-first"]
fn lookup_reads_the_release_by_tag_with_the_slash_as_is_and_the_server_date() {
    // contracts/ledger.md: GET releases/tags/{tag}; `Date` is the server time
    let m = mock(|_| reply(200, &format!("{{\"id\":7,\"body\":\"{BODY}\"}}")));
    let (rel, date) = client(&m).lookup(TAG).unwrap();
    assert_eq!(
        rel,
        Some(Release {
            id: 7,
            body: BODY.into()
        })
    );
    assert_eq!(date, NOW);
    let s = m.seen();
    assert_eq!(s.len(), 1);
    assert_eq!(
        (s[0].method.as_str(), s[0].url.as_str()),
        ("GET", format!("/repos/o/r/releases/tags/{TAG}").as_str())
    );
}

#[test]
#[ignore = "test-first"]
fn a_404_for_the_tag_is_no_claim_and_still_gives_the_date() {
    let m = mock(|_| reply(404, "{\"message\":\"Not Found\"}"));
    let (rel, date) = client(&m).lookup(TAG).unwrap();
    assert_eq!((rel, date), (None, NOW));
}

#[test]
#[ignore = "test-first"]
fn create_posts_the_documented_body_and_reads_the_expiry_header() {
    // contracts/ledger.md "claim"; FR-089: Date NOW, expiry 7 days 10 hours later gives 7
    let m = mock(|_| {
        reply(201, "{\"id\":9}").with(
            "github-authentication-token-expiration",
            "2026-12-03 10:00:00 UTC",
        )
    });
    let got = client(&m).create(TAG, SHA, BODY).unwrap();
    assert_eq!(
        got,
        Created::Made {
            id: 9,
            days_left: Some(7)
        }
    );
    let s = m.seen();
    assert_eq!(
        (s[0].method.as_str(), s[0].url.as_str()),
        ("POST", "/repos/o/r/releases")
    );
    let sent: serde_json::Value = serde_json::from_str(&s[0].body).unwrap();
    assert_eq!(
        sent,
        serde_json::json!({
            "tag_name": TAG,
            "target_commitish": SHA,
            "name": TAG,
            "body": BODY,
            "draft": false,
            "prerelease": true,
            "make_latest": "false"
        })
    );
}

#[test]
#[ignore = "test-first"]
fn create_without_the_expiry_header_reports_none() {
    let m = mock(|_| reply(201, "{\"id\":9}"));
    assert_eq!(
        client(&m).create(TAG, SHA, BODY).unwrap(),
        Created::Made {
            id: 9,
            days_left: None
        }
    );
}

#[test]
#[ignore = "test-first"]
fn a_422_is_taken_and_every_other_4xx_is_a_failure_with_its_code() {
    let m = mock(|_| reply(422, "{\"message\":\"Validation Failed\"}"));
    assert_eq!(client(&m).create(TAG, SHA, BODY).unwrap(), Created::Taken);
    for code in [400, 401, 404, 409, 410] {
        let m = mock(move |_| reply(code, "{}"));
        assert_eq!(
            client(&m).create(TAG, SHA, BODY).unwrap_err(),
            LedgerError::Http(code),
            "{code}"
        );
        assert_eq!(m.seen().len(), 1, "{code}: no retry");
    }
}

#[test]
#[ignore = "test-first"]
fn a_rate_limit_answer_is_a_rate_error_not_a_claim_failure() {
    // contracts/ledger.md: 403, 429 or `x-ratelimit-remaining: 0` pauses calls
    for r in [
        reply(429, "{}").with("retry-after", "0"),
        reply(403, "{}").with("x-ratelimit-remaining", "0"),
        reply(
            403,
            "{\"message\":\"You have exceeded a secondary rate limit\"}",
        )
        .with("retry-after", "0"),
    ] {
        let (code, headers, body) = (r.code, r.headers.clone(), r.body.clone());
        let m = mock(move |_| Reply {
            code,
            headers: headers.clone(),
            body: body.clone(),
        });
        assert_eq!(
            client(&m).lookup(TAG).unwrap_err(),
            LedgerError::Rate,
            "{code}"
        );
    }
}

#[test]
#[ignore = "test-first"]
fn a_5xx_is_retried_once() {
    // contracts/ledger.md: 30 s limit, one retry on no answer or 5xx
    let n = Arc::new(Mutex::new(0));
    let n2 = n.clone();
    let m = mock(move |_| {
        let mut k = n2.lock().unwrap();
        *k += 1;
        if *k == 1 {
            reply(502, "{}")
        } else {
            reply(200, &format!("{{\"id\":7,\"body\":\"{BODY}\"}}"))
        }
    });
    assert!(client(&m).lookup(TAG).unwrap().0.is_some());
    assert_eq!(m.seen().len(), 2);
    let m = mock(|_| reply(500, "{}"));
    assert!(client(&m).lookup(TAG).is_err());
    assert_eq!(m.seen().len(), 2, "one retry, not more");
}

#[test]
#[ignore = "test-first"]
fn no_answer_is_a_net_error() {
    // nothing listens on port 1
    let c = HttpClaims::new("http://127.0.0.1:1", "o/r", TOKEN)
        .with_timing(Duration::ZERO, Duration::ZERO);
    assert_eq!(c.lookup(TAG).unwrap_err(), LedgerError::Net);
    assert_eq!(c.create(TAG, SHA, BODY).unwrap_err(), LedgerError::Net);
}

#[test]
#[ignore = "test-first"]
fn patch_sends_only_the_body_and_reads_the_expiry_header() {
    let m = mock(|_| {
        reply(200, "{}").with(
            "github-authentication-token-expiration",
            "2026-12-10 00:00:00 UTC",
        )
    });
    let got = client(&m)
        .patch(9, "p.1795651300.0123456789abcdef")
        .unwrap();
    assert_eq!(got, Some(14));
    let s = m.seen();
    assert_eq!(
        (s[0].method.as_str(), s[0].url.as_str()),
        ("PATCH", "/repos/o/r/releases/9")
    );
    let sent: serde_json::Value = serde_json::from_str(&s[0].body).unwrap();
    assert_eq!(
        sent,
        serde_json::json!({"body": "p.1795651300.0123456789abcdef"})
    );
}

#[test]
#[ignore = "test-first"]
fn list_asks_for_the_project_prefix_with_per_page_100_and_returns_tag_names() {
    // contracts/ledger.md "list for retention"; nested projects come back and the caller filters
    let m = mock(|_| {
        reply(
            200,
            "[{\"ref\":\"refs/tags/factory-ci-schedule/p/20261126T000000Z-0\"},\
             {\"ref\":\"refs/tags/factory-ci-schedule/p/q/20261126T000000Z-0\"}]",
        )
    });
    let tags = client(&m).list("p").unwrap();
    assert_eq!(
        tags,
        [
            "factory-ci-schedule/p/20261126T000000Z-0",
            "factory-ci-schedule/p/q/20261126T000000Z-0"
        ]
    );
    let s = m.seen();
    assert_eq!(
        s[0].url,
        "/repos/o/r/git/matching-refs/tags/factory-ci-schedule/p/?per_page=100"
    );
}

#[test]
#[ignore = "test-first"]
fn delete_removes_the_release_by_id_then_the_tag_and_a_404_counts_as_gone() {
    let m = mock(|r| match (r.method.as_str(), r.url.as_str()) {
        ("GET", u) if u.contains("/releases/tags/") => reply(200, "{\"id\":7,\"body\":\"x\"}"),
        _ => reply(204, ""),
    });
    client(&m).delete(TAG).unwrap();
    let urls: Vec<(String, String)> = m
        .seen()
        .iter()
        .map(|r| (r.method.clone(), r.url.clone()))
        .collect();
    assert_eq!(
        urls,
        [
            ("GET".to_string(), format!("/repos/o/r/releases/tags/{TAG}")),
            ("DELETE".to_string(), "/repos/o/r/releases/7".to_string()),
            (
                "DELETE".to_string(),
                format!("/repos/o/r/git/refs/tags/{TAG}")
            ),
        ]
    );
    let gone = mock(|_| reply(404, "{}"));
    client(&gone).delete(TAG).unwrap();
}

#[test]
#[ignore = "test-first"]
fn a_failed_delete_is_an_error() {
    let m = mock(|r| match r.method.as_str() {
        "GET" => reply(200, "{\"id\":7,\"body\":\"x\"}"),
        _ => reply(500, "{}"),
    });
    assert!(client(&m).delete(TAG).is_err());
}

#[test]
#[ignore = "test-first"]
fn the_token_is_only_ever_in_the_authorization_header() {
    // I10, FR-063: no path, body or other header holds it
    let m = mock(|r| match (r.method.as_str(), r.url.as_str()) {
        ("POST", _) => reply(201, "{\"id\":9}"),
        ("GET", u) if u.contains("matching-refs") => reply(200, "[]"),
        ("GET", _) => reply(200, "{\"id\":9,\"body\":\"x\"}"),
        _ => reply(200, "{}"),
    });
    let c = client(&m);
    let _ = c.lookup(TAG);
    let _ = c.create(TAG, SHA, BODY);
    let _ = c.patch(9, BODY);
    let _ = c.list("p");
    let _ = c.delete(TAG);
    let seen = m.seen();
    assert!(seen.len() >= 8, "{seen:?}");
    for r in &seen {
        assert_eq!(
            r.header("authorization"),
            format!("Bearer {TOKEN}"),
            "{} {}",
            r.method,
            r.url
        );
        assert!(!r.url.contains(TOKEN) && !r.body.contains(TOKEN));
        for (k, v) in &r.headers {
            assert!(
                k.eq_ignore_ascii_case("authorization") || !v.contains(TOKEN),
                "{k}"
            );
        }
    }
}

#[test]
#[ignore = "test-first"]
fn a_redirect_is_not_followed_so_the_token_never_leaves() {
    // contracts/ledger.md: redirects off
    let other = mock(|_| reply(200, "{\"id\":1,\"body\":\"x\"}"));
    let target = format!("{}/stolen", other.url);
    let m = mock(move |_| reply(302, "").with("Location", &target));
    assert!(client(&m).lookup(TAG).is_err());
    assert!(client(&m).create(TAG, SHA, BODY).is_err());
    assert!(
        other.seen().is_empty(),
        "the redirect was followed: {:?}",
        other.seen()
    );
}

#[test]
#[ignore = "test-first"]
fn mutations_are_at_least_one_second_apart() {
    // contracts/ledger.md: default timing, no `with_timing`
    let m = mock(|r| match r.method.as_str() {
        "POST" => reply(201, "{\"id\":9}"),
        _ => reply(200, "{}"),
    });
    let c = HttpClaims::new(&m.url, "o/r", TOKEN);
    c.create(TAG, SHA, BODY).unwrap();
    c.patch(9, BODY).unwrap();
    let s = m.seen();
    assert_eq!(s.len(), 2);
    assert!(
        s[1].at.duration_since(s[0].at) >= Duration::from_millis(950),
        "{:?}",
        s[1].at.duration_since(s[0].at)
    );
}

#[test]
#[ignore = "test-first"]
fn the_host_is_fixed_to_the_api_unless_a_debug_build_is_told_otherwise() {
    // the schedule token goes to `api.github.com` only; the override is the test seam (hub_base style)
    assert_eq!(API, "https://api.github.com");
    assert_eq!(base(&|_| None), API);
    assert_eq!(
        base(&|k| (k == "GITHUB_API_URL").then(|| "http://evil.test".to_string())),
        API
    );
    assert_eq!(base(&|_| Some(String::new())), API);
    assert_eq!(
        base(&|k| (k == "FACTORY_CI_LEDGER_URL").then(|| "http://127.0.0.1:9".to_string())),
        "http://127.0.0.1:9"
    );
}
