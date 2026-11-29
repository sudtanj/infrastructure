//! The claim ledger: one GitHub release per claimed slot (011 D1, contracts/ledger.md).
use crate::github::Release;

/// Retention: the newest claims of a project that stay.
pub const KEEP: usize = 4;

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

/// `factory-ci-schedule/<project>/<slot>-<n>`; project `.` is written `-`. `None` for an invalid
/// project, `n` above 1 or a tag over 200 bytes. Never echoes the input.
pub fn tag(_project: &str, _slot: i64, _n: u8) -> Option<String> {
    todo!("011 T013")
}

/// `<state>.<epoch>.<run id>`, state `r`, `p` or `f`.
pub fn body(_state: char, _epoch: i64, _run_id: &str) -> String {
    todo!("011 T013")
}

pub fn parse_body(_body: &str) -> Option<(char, i64, String)> {
    todo!("011 T013")
}

/// Missing or malformed, epoch more than 120 s ahead of `date`, epoch earlier than `slot`, or
/// state `r` with the epoch 3600 s or more behind `date`.
pub fn stale(_body: Option<&str>, _slot: i64, _date: i64) -> bool {
    todo!("011 T013")
}

#[derive(Debug, PartialEq, Eq)]
pub enum Attempt {
    Create(u8),
    Lost,
    /// `-0` and `-1` both stale: the slot is closed; the plan posts one `error`.
    Dead,
}

pub fn decide(_zero: Option<&str>, _one: Option<&str>, _slot: i64, _date: i64) -> Attempt {
    todo!("011 T013")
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
pub fn claim(_c: &dyn Claims, _s: &Slot) -> Result<Claimed, LedgerError> {
    todo!("011 T013")
}

/// Sets the body to `p` or `f`, 3 tries. True when one try went through.
pub fn finish(_c: &dyn Claims, _id: u64, _passed: bool, _epoch: i64, _run_id: &str) -> bool {
    todo!("011 T013")
}

/// Keeps the `KEEP` newest tags of exactly `project` and never `current`; at most 5 deletions.
/// Returns how many it deleted; a failure ends it quietly.
pub fn sweep(_c: &dyn Claims, _project: &str, _current: &str) -> usize {
    todo!("011 T013")
}

/// The only host the schedule token is sent to.
pub const API: &str = "https://api.github.com";

/// `API`; a debug build (tests) lets `FACTORY_CI_LEDGER_URL` point at a fake, a release build never reads it.
pub fn base(_env: &dyn Fn(&str) -> Option<String>) -> String {
    todo!("011 T013")
}

/// `Claims` over HTTP with the schedule token: `Authorization` header only, redirects off, 30 s per
/// call, one retry on no answer or 5xx, a pause on 403, 429 or an empty rate limit (at most 120 s),
/// mutations at least 1 s apart.
#[allow(dead_code)]
pub struct HttpClaims {
    base: String,
    repo: String,
    token: String,
}

impl HttpClaims {
    pub fn new(base: &str, repo: &str, token: &str) -> HttpClaims {
        HttpClaims {
            base: base.to_string(),
            repo: repo.to_string(),
            token: token.to_string(),
        }
    }

    /// Shortens the gap between mutations and the longest rate-limit pause, for tests.
    pub fn with_timing(
        self,
        _gap: std::time::Duration,
        _pause_cap: std::time::Duration,
    ) -> HttpClaims {
        self
    }
}

impl Claims for HttpClaims {
    fn lookup(&self, _tag: &str) -> Result<(Option<Release>, i64), LedgerError> {
        todo!("011 T013")
    }
    fn create(&self, _tag: &str, _sha: &str, _body: &str) -> Result<Created, LedgerError> {
        todo!("011 T013")
    }
    fn patch(&self, _id: u64, _body: &str) -> Result<Option<i64>, LedgerError> {
        todo!("011 T013")
    }
    fn list(&self, _project: &str) -> Result<Vec<String>, LedgerError> {
        todo!("011 T013")
    }
    fn delete(&self, _tag: &str) -> Result<(), LedgerError> {
        todo!("011 T013")
    }
}
