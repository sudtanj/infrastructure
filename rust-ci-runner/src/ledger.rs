//! The claim ledger: one GitHub release per claimed slot (011 D1, contracts/ledger.md).
use crate::github::Release;
use crate::schedule::stamp;
use crate::util::{days_until, parse_http_date};
use serde::Deserialize;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Retention: the newest claims of a project that stay.
pub const KEEP: usize = 4;

/// Deletions per run (contracts/ledger.md).
const MAX_SWEEP: usize = 5;

/// No text from a server or a socket: a variant only.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LedgerError {
    Rate,
    Http(u16),
    Net,
}

#[derive(Debug, PartialEq)]
pub enum Created {
    Made {
        id: u64,
        days_left: Option<i64>,
    },
    /// 422 already_exists.
    Taken,
}

/// The calls of contracts/ledger.md with the schedule token.
pub trait Claims {
    /// `GET releases/tags/<tag>`: the release (404 is `None`) and the server `Date` as epoch.
    fn lookup(&self, tag: &str) -> Result<(Option<Release>, i64), LedgerError>;
    fn create(&self, tag: &str, sha: &str, body: &str) -> Result<Created, LedgerError>;
    /// `PATCH releases/<id>`; the token expiry in days from the response header, if any.
    fn patch(&self, id: u64, body: &str) -> Result<Option<i64>, LedgerError>;
    /// `GET git/matching-refs/tags/factory-ci-schedule/<project>/?per_page=100`: tag names, nested projects included.
    fn list(&self, project: &str) -> Result<Vec<String>, LedgerError>;
    /// Release by id then the tag ref; 404 counts as gone.
    fn delete(&self, tag: &str) -> Result<(), LedgerError>;
}

const PREFIX: &str = "factory-ci-schedule/";

/// `YYYYMMDDTHHMMSSZ`.
fn stamp_shape(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 16
        && b[..8].iter().all(u8::is_ascii_digit)
        && b[8] == b'T'
        && b[9..15].iter().all(u8::is_ascii_digit)
        && b[15] == b'Z'
}

/// A slot name: the stamp, `-` and an attempt digit 0 or 1.
fn slot_name(s: &str) -> bool {
    s.is_ascii() && s.len() == 18 && stamp_shape(&s[..16]) && matches!(&s[16..], "-0" | "-1")
}

/// The project as it stands in a tag: `.` is `-`; every component follows the grammar and never looks like a slot.
fn tag_project(project: &str) -> Option<String> {
    if project == "." {
        return Some("-".to_string());
    }
    let ok = |c: &str| {
        let b = c.as_bytes();
        b.first()
            .is_some_and(|f| f.is_ascii_alphanumeric() || *f == b'_')
            && b.iter()
                .all(|x| x.is_ascii_alphanumeric() || matches!(x, b'.' | b'_' | b'-'))
            && !c.ends_with('.')
            && !c.ends_with(".lock")
            && !c.contains("..")
            && !(c.is_ascii() && (stamp_shape(c) || slot_name(c)))
    };
    project.split('/').all(ok).then(|| project.to_string())
}

/// `factory-ci-schedule/<project>/<slot>-<n>`; project `.` is written `-`. `None` for an invalid
/// project, `n` above 1 or a tag over 200 bytes. Never echoes the input.
pub fn tag(project: &str, slot: i64, n: u8) -> Option<String> {
    let t = format!("{PREFIX}{}/{}-{n}", tag_project(project)?, stamp(slot));
    (n <= 1 && t.len() <= 200).then_some(t)
}

/// `<state>.<epoch>.<run id>`, state `r`, `p` or `f`.
pub fn body(state: char, epoch: i64, run_id: &str) -> String {
    format!("{state}.{epoch}.{run_id}")
}

pub fn parse_body(body: &str) -> Option<(char, i64, String)> {
    let mut parts = body.split('.');
    let (state, epoch, run) = (parts.next()?, parts.next()?, parts.next()?);
    if parts.next().is_some() {
        return None;
    }
    let state = match state {
        "r" => 'r',
        "p" => 'p',
        "f" => 'f',
        _ => return None,
    };
    let digits = !epoch.is_empty() && epoch.bytes().all(|b| b.is_ascii_digit());
    let run_ok = run.len() == 16
        && run
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    if !digits || !run_ok {
        return None;
    }
    Some((state, epoch.parse().ok()?, run.to_string()))
}

/// Missing or malformed, epoch more than 120 s ahead of `date`, epoch earlier than `slot`, or
/// state `r` with the epoch 3600 s or more behind `date`.
pub fn stale(body: Option<&str>, slot: i64, date: i64) -> bool {
    let Some((state, epoch, _)) = body.and_then(parse_body) else {
        return true;
    };
    epoch - date > 120 || epoch < slot || (state == 'r' && date - epoch >= 3600)
}

#[derive(Debug, PartialEq, Eq)]
pub enum Attempt {
    Create(u8),
    Lost,
    /// `-0` and `-1` both stale: the slot is closed; the plan posts one `error`.
    Dead,
}

pub fn decide(zero: Option<&str>, one: Option<&str>, slot: i64, date: i64) -> Attempt {
    match zero {
        None => Attempt::Create(0),
        Some(z) if !stale(Some(z), slot, date) => Attempt::Lost,
        Some(_) => match one {
            None => Attempt::Create(1),
            Some(o) if !stale(Some(o), slot, date) => Attempt::Lost,
            Some(_) => Attempt::Dead,
        },
    }
}

pub struct Slot<'a> {
    pub project: &'a str,
    pub slot: i64,
    pub sha: &'a str,
    pub run_id: &'a str,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Claimed {
    Won {
        id: u64,
        tag: String,
        attempt: u8,
        days_left: Option<i64>,
    },
    Lost,
}

/// Lookup, `decide`, create; a 422 or a timeout is resolved by one lookup (a body with this run id is ours).
pub fn claim(c: &dyn Claims, s: &Slot) -> Result<Claimed, LedgerError> {
    let tag_of = |n: u8| tag(s.project, s.slot, n).ok_or(LedgerError::Http(0));
    let (zero, mut date) = c.lookup(&tag_of(0)?)?;
    let zero = zero.map(|r| r.body);
    let mut one = None;
    if zero
        .as_deref()
        .is_some_and(|b| stale(Some(b), s.slot, date))
    {
        let (r, d) = c.lookup(&tag_of(1)?)?;
        one = r.map(|r| r.body);
        date = d;
    }
    let n = match decide(zero.as_deref(), one.as_deref(), s.slot, date) {
        Attempt::Create(n) => n,
        Attempt::Lost | Attempt::Dead => return Ok(Claimed::Lost),
    };
    let tag = tag_of(n)?;
    let want = body('r', date, s.run_id);
    // Ours when the tag holds a body with this run's id (the create answered late or twice).
    let ours = |found: Option<Release>| match found {
        Some(r) if parse_body(&r.body).is_some_and(|(_, _, run)| run == s.run_id) => Some(r.id),
        _ => None,
    };
    let mut retried = false;
    loop {
        match c.create(&tag, s.sha, &want) {
            Ok(Created::Made { id, days_left }) => {
                return Ok(Claimed::Won {
                    id,
                    tag,
                    attempt: n,
                    days_left,
                })
            }
            Ok(Created::Taken) => {
                // A 422 with no tag behind it is a validation error, not a lost race.
                let Some(found) = c.lookup(&tag)?.0 else {
                    return Err(LedgerError::Http(422));
                };
                return Ok(match ours(Some(found)) {
                    Some(id) => Claimed::Won {
                        id,
                        tag,
                        attempt: n,
                        days_left: None,
                    },
                    None => Claimed::Lost,
                });
            }
            Err(e @ (LedgerError::Net | LedgerError::Http(500..))) => {
                let (found, _) = c.lookup(&tag)?;
                if found.is_some() {
                    return Ok(match ours(found) {
                        Some(id) => Claimed::Won {
                            id,
                            tag,
                            attempt: n,
                            days_left: None,
                        },
                        None => Claimed::Lost,
                    });
                }
                if retried {
                    return Err(e);
                }
                retried = true;
            }
            Err(e) => return Err(e),
        }
    }
}

/// Sets the body to `p` or `f`, 3 tries. True when one try went through.
pub fn finish(c: &dyn Claims, id: u64, passed: bool, epoch: i64, run_id: &str) -> bool {
    let b = body(if passed { 'p' } else { 'f' }, epoch, run_id);
    (0..3).any(|_| c.patch(id, &b).is_ok())
}

/// Keeps the `KEEP` newest tags of exactly `project` and never `current`; at most 5 deletions.
/// Returns how many it deleted; a failed list or delete ends it with that error.
pub fn sweep(c: &dyn Claims, project: &str, current: &str) -> Result<usize, LedgerError> {
    let Some(p) = tag_project(project) else {
        return Ok(0);
    };
    let listed = c.list(&p)?;
    let head = format!("{PREFIX}{p}/");
    let mut names: Vec<String> = listed
        .into_iter()
        .filter(|t| t.strip_prefix(&head).is_some_and(slot_name))
        .collect();
    names.sort();
    let old = names.len().saturating_sub(KEEP);
    let mut deleted = 0;
    for t in names
        .iter()
        .take(old)
        .filter(|t| *t != current)
        .take(MAX_SWEEP)
    {
        c.delete(t)?;
        deleted += 1;
    }
    Ok(deleted)
}

/// The only host the schedule token is sent to.
pub const API: &str = "https://api.github.com";

/// `API`; a debug build (tests) lets `FACTORY_CI_LEDGER_URL` point at a fake, a release build never reads it.
pub fn base(env: &dyn Fn(&str) -> Option<String>) -> String {
    #[cfg(debug_assertions)]
    if let Some(u) = env("FACTORY_CI_LEDGER_URL").filter(|u| !u.is_empty()) {
        return u;
    }
    #[cfg(not(debug_assertions))]
    let _ = env;
    API.to_string()
}

/// What one call came back with: no body text is kept beyond what the caller parses.
struct Answer {
    code: u16,
    date: Option<i64>,
    expiry: Option<String>,
    body: String,
}

/// `Claims` over HTTP with the schedule token: `Authorization` header only, redirects off, 30 s per
/// call, one retry on no answer or 5xx, a pause on 403, 429 or an empty rate limit (at most 120 s),
/// mutations at least 1 s apart.
pub struct HttpClaims {
    base: String,
    repo: String,
    token: String,
    agent: ureq::Agent,
    gap: Duration,
    pause_cap: Duration,
    last_mutation: Mutex<Option<Instant>>,
}

impl HttpClaims {
    pub fn new(base: &str, repo: &str, token: &str) -> HttpClaims {
        HttpClaims {
            base: base.trim_end_matches('/').to_string(),
            repo: repo.to_string(),
            token: token.to_string(),
            // No redirects: the token must not follow a Location header.
            agent: ureq::AgentBuilder::new()
                .timeout(Duration::from_secs(30))
                .redirects(0)
                .build(),
            gap: Duration::from_secs(1),
            pause_cap: Duration::from_secs(120),
            last_mutation: Mutex::new(None),
        }
    }

    /// Shortens the gap between mutations and the longest rate-limit pause, for tests.
    pub fn with_timing(mut self, gap: Duration, pause_cap: Duration) -> HttpClaims {
        self.gap = gap;
        self.pause_cap = pause_cap;
        self
    }

    /// One call. A 5xx or no answer is tried twice, a rate limit is paused and tried twice; any other
    /// answer is returned for the caller to read.
    fn call(&self, method: &str, path: &str, body: Option<&str>) -> Result<Answer, LedgerError> {
        let mutation = method != "GET";
        let url = format!("{}/repos/{}{path}", self.base, self.repo);
        let (mut net_tries, mut rate_tries) = (2, 2);
        loop {
            if mutation {
                let last = *self.last_mutation.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(wait) = last.and_then(|t| self.gap.checked_sub(t.elapsed())) {
                    std::thread::sleep(wait);
                }
            }
            let req = self
                .agent
                .request(method, &url)
                .set("Authorization", &format!("Bearer {}", self.token))
                .set("Accept", "application/vnd.github+json")
                .set("X-GitHub-Api-Version", "2022-11-28")
                .set("User-Agent", "rust-ci-runner");
            let sent = match body {
                Some(b) => req.set("Content-Type", "application/json").send_string(b),
                None => req.call(),
            };
            if mutation {
                *self.last_mutation.lock().unwrap_or_else(|e| e.into_inner()) =
                    Some(Instant::now());
            }
            let r = match sent {
                Ok(r) | Err(ureq::Error::Status(_, r)) => r,
                Err(ureq::Error::Transport(_)) => {
                    net_tries -= 1;
                    if net_tries == 0 {
                        return Err(LedgerError::Net);
                    }
                    std::thread::sleep(self.gap);
                    continue;
                }
            };
            let code = r.status();
            let header = |k: &str| r.header(k).map(|v| v.trim().to_string());
            let (date, expiry) = (
                header("date").and_then(|d| parse_http_date(&d)),
                header("github-authentication-token-expiration"),
            );
            let (retry, reset) = (header("retry-after"), header("x-ratelimit-reset"));
            let empty = header("x-ratelimit-remaining").as_deref() == Some("0");
            let text = r.into_string().unwrap_or_default();
            let limited = code == 429
                || (code == 403
                    && (empty || retry.is_some() || text.to_lowercase().contains("rate limit")));
            if limited {
                rate_tries -= 1;
                if rate_tries == 0 {
                    return Err(LedgerError::Rate);
                }
                let secs = retry
                    .and_then(|v| v.parse::<u64>().ok())
                    .or_else(|| {
                        let at: i64 = reset?.parse().ok()?;
                        u64::try_from(at - date?).ok()
                    })
                    .unwrap_or(60);
                std::thread::sleep(Duration::from_secs(secs).min(self.pause_cap));
                continue;
            }
            if code >= 500 {
                net_tries -= 1;
                if net_tries == 0 {
                    return Err(LedgerError::Http(code));
                }
                std::thread::sleep(self.gap);
                continue;
            }
            return Ok(Answer {
                code,
                date,
                expiry,
                body: text,
            });
        }
    }
}

#[derive(Deserialize)]
struct WRelease {
    id: u64,
    body: Option<String>,
}

#[derive(Deserialize)]
struct WRef {
    r#ref: String,
}

fn ok_or_http(a: Answer) -> Result<Answer, LedgerError> {
    if (200..300).contains(&a.code) {
        Ok(a)
    } else {
        Err(LedgerError::Http(a.code))
    }
}

/// Days left on the token from the expiry header, against the server time.
fn days_left(a: &Answer) -> Option<i64> {
    days_until(a.expiry.as_deref()?, a.date?)
}

impl Claims for HttpClaims {
    fn lookup(&self, tag: &str) -> Result<(Option<Release>, i64), LedgerError> {
        let a = self.call("GET", &format!("/releases/tags/{tag}"), None)?;
        // The server time is the clock of the ledger: an answer without it is no answer.
        let date = a.date.ok_or(LedgerError::Net)?;
        if a.code == 404 {
            return Ok((None, date));
        }
        let a = ok_or_http(a)?;
        let w: WRelease = serde_json::from_str(&a.body).map_err(|_| LedgerError::Http(0))?;
        let release = Release {
            id: w.id,
            body: w.body.unwrap_or_default(),
        };
        Ok((Some(release), date))
    }

    fn create(&self, tag: &str, sha: &str, body: &str) -> Result<Created, LedgerError> {
        let payload = serde_json::json!({
            "tag_name": tag,
            "target_commitish": sha,
            "name": tag,
            "body": body,
            "draft": false,
            "prerelease": true,
            "make_latest": "false",
        })
        .to_string();
        let a = self.call("POST", "/releases", Some(&payload))?;
        if a.code == 422 {
            return Ok(Created::Taken);
        }
        let a = ok_or_http(a)?;
        let w: WRelease = serde_json::from_str(&a.body).map_err(|_| LedgerError::Http(0))?;
        Ok(Created::Made {
            id: w.id,
            days_left: days_left(&a),
        })
    }

    fn patch(&self, id: u64, body: &str) -> Result<Option<i64>, LedgerError> {
        let payload = serde_json::json!({ "body": body }).to_string();
        let a = ok_or_http(self.call("PATCH", &format!("/releases/{id}"), Some(&payload))?)?;
        Ok(days_left(&a))
    }

    fn list(&self, project: &str) -> Result<Vec<String>, LedgerError> {
        let path = format!("/git/matching-refs/tags/{PREFIX}{project}/?per_page=100");
        let a = ok_or_http(self.call("GET", &path, None)?)?;
        let refs: Vec<WRef> = serde_json::from_str(&a.body).map_err(|_| LedgerError::Http(0))?;
        Ok(refs
            .into_iter()
            .filter_map(|r| r.r#ref.strip_prefix("refs/tags/").map(str::to_string))
            .collect())
    }

    fn delete(&self, tag: &str) -> Result<(), LedgerError> {
        let gone = |a: &Answer| (200..300).contains(&a.code) || a.code == 404;
        let found = self.call("GET", &format!("/releases/tags/{tag}"), None)?;
        if found.code != 404 {
            let id = serde_json::from_str::<WRelease>(&ok_or_http(found)?.body)
                .map_err(|_| LedgerError::Http(0))?
                .id;
            let a = self.call("DELETE", &format!("/releases/{id}"), None)?;
            if !gone(&a) {
                return Err(LedgerError::Http(a.code));
            }
        }
        let a = self.call("DELETE", &format!("/git/refs/tags/{tag}"), None)?;
        // GitHub answers 422 for a ref that does not exist.
        if gone(&a) || a.code == 422 {
            Ok(())
        } else {
            Err(LedgerError::Http(a.code))
        }
    }
}
