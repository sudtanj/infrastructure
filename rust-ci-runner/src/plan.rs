//! The plan in two phases (contracts/plan-output.md, data-model.md Item and PlanResult).
//! Phase A (`candidates`) only reads. Phase C (`finish`) refuses, caps, posts, and returns the rows.
//! No network here: everything goes through `Api`.
use crate::github::{Api, ApiError, Branch, Repo};
use crate::projects::{self, Found, Project};
use crate::redact::Redactor;
use crate::util::{random_id, short_sha};
use crate::walk::{self, Decision};
use crate::watch::WatchEntry;
use crate::{ledger, pipeline, protection};
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;

const MAX_BRANCHES: usize = 100;
/// Pipeline files a tick reads to look for `[schedule]` (011 D7); over it the repo is unchecked.
const MAX_BLOBS: usize = 40;
/// A rate-limited write waits this long once; the answer carries no `retry-after` seconds.
const LIMIT_WAIT: Duration = Duration::from_secs(30);
/// A tick that starts in the first 10 minutes of a UTC hour may fail (A12).
const FAIL_WINDOW: i64 = 600;

/// Sends one line to the log store; phase C ignores its error.
pub type Heartbeat = Arc<dyn Fn(&str) -> Result<(), String> + Send + Sync>;

pub struct Apis<'a> {
    pub plain: &'a dyn Api,
    /// The token of the `allow_docker` entries (FR-047).
    pub docker: &'a dyn Api,
}

impl<'a> Apis<'a> {
    pub fn same(api: &'a dyn Api) -> Apis<'a> {
        Apis {
            plain: api,
            docker: api,
        }
    }

    fn pick(&self, docker: bool) -> &'a dyn Api {
        if docker {
            self.docker
        } else {
            self.plain
        }
    }
}

pub struct Opts {
    pub cap: usize,
    pub write_cap: usize,
    pub pace_ms: u64,
    pub now: i64,
    pub b_private: bool,
    pub log_store: bool,
    /// Values the redactor removes from every problem and summary line.
    pub secrets: Vec<String>,
    pub sleep: fn(Duration),
    /// Called once from phase C when `log_store` is set.
    pub heartbeat: Option<Heartbeat>,
    /// The Actions run id, for the heartbeat line.
    pub run_id: String,
}

impl Default for Opts {
    fn default() -> Opts {
        Opts {
            cap: 20,
            write_cap: 60,
            pace_ms: 750,
            now: crate::util::now() as i64,
            b_private: true,
            log_store: false,
            secrets: Vec::new(),
            sleep: std::thread::sleep,
            heartbeat: None,
            run_id: String::new(),
        }
    }
}

/// The matrix row (data-model.md Item). `run_id` and `n` are set by phase C.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Item {
    /// The list entry number the row came from; the only name a message may use for it.
    pub entry: usize,
    pub repo: String,
    pub repo_id: String,
    pub sha: String,
    pub branch: String,
    pub project: String,
    pub context: String,
    pub prev_sha: String,
    pub allow_docker: bool,
    pub fail_closed: bool,
    pub retry: bool,
    pub secrets_ok: bool,
    pub secrets: String,
    pub run_id: String,
    pub n: usize,
    /// Committer date of the tip, the sort key; never in the final rows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub date: Option<i64>,
}

/// A status post phase C still has to make.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Status {
    pub entry: usize,
    pub repo: String,
    pub sha: String,
    pub context: String,
    pub state: String,
    pub description: String,
    /// The repo is an `allow_docker` entry: post with the docker token.
    #[serde(default)]
    pub docker: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Candidates {
    pub rows: Vec<Item>,
    pub unchanged: Vec<Status>,
    /// Folder-name errors and closing errors.
    pub invalid: Vec<Status>,
    pub problems: Vec<String>,
    pub unchecked: Vec<String>,
    /// Repos reached, whether or not they gave a problem.
    pub checked: usize,
    #[serde(default)]
    pub sched: SchedStats,
}

/// Counts for the heartbeat of the scheduled side; no name in them.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct SchedStats {
    /// Repos whose ledger or pipeline file could not be read.
    pub unreadable: usize,
    /// Projects skipped by the error backoff.
    pub backoff: usize,
    pub refused: usize,
    pub accepted: usize,
    /// Entries with `secret_branches` that cannot schedule (other branches, docker, public repo); a count, no name.
    pub ignored: usize,
}

#[derive(Debug)]
pub struct Final {
    pub matrix: Vec<Item>,
    pub matrix_docker: Vec<Item>,
    pub problems: Vec<String>,
    pub unchecked: Vec<String>,
    pub waiting: usize,
    pub deferred_writes: usize,
    pub summary: String,
    pub fail_tick: bool,
}

enum Stop {
    Limit,
    Problem(String),
}

impl From<ApiError> for Stop {
    fn from(e: ApiError) -> Stop {
        match e {
            ApiError::RateLimited(_) => Stop::Limit,
            e => Stop::Problem(reason(&e)),
        }
    }
}

/// Status code or the last clause of the message: the path in front may hold a sha.
fn reason(e: &ApiError) -> String {
    match e {
        ApiError::Http(c, _) => format!("HTTP {c}"),
        ApiError::Net(m) | ApiError::RateLimited(m) => {
            m.rsplit(": ").next().unwrap_or(m).to_string()
        }
    }
}

fn problem(red: &Redactor, label: &str, why: &str) -> String {
    let s = red.apply(&format!("{label}: {why}"));
    s.chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect()
}

/// Phase A: reads only. Per-repo results are atomic; a rate limit stops all reads.
pub fn candidates(apis: &Apis, list: &[WatchEntry], o: &Opts) -> Candidates {
    let red = Redactor::new(o.secrets.clone());
    let mut c = Candidates::default();
    let names = |from: usize| {
        list[from..]
            .iter()
            .map(|e| format!("entry {}", e.number))
            .collect::<Vec<_>>()
    };
    // One cache and one `GET /user` per token, made at the first entry that uses it (FR-050).
    let mut caches: [Option<walk::Cache>; 2] = [None, None];
    let mut failed = [false; 2];
    let mut reads = 0;
    for (i, e) in list.iter().enumerate() {
        let k = usize::from(e.allow_docker);
        let api = apis.pick(e.allow_docker);
        if caches[k].is_none() && !failed[k] {
            match api.user() {
                Ok(u) => caches[k] = Some(walk::Cache::new(&u)),
                Err(ApiError::RateLimited(_)) => {
                    c.unchecked = names(i);
                    break;
                }
                Err(err) => {
                    failed[k] = true;
                    c.problems.push(problem(
                        &red,
                        "list",
                        &format!("cannot read the token's user ({})", reason(&err)),
                    ));
                }
            }
        }
        let Some(cache) = caches[k].as_mut() else {
            continue;
        };
        match read_repo(api, e, o, cache, &mut reads) {
            Ok(p) => {
                c.rows.extend(p.rows);
                c.unchanged.extend(p.unchanged);
                c.invalid.extend(p.invalid);
                c.problems.extend(p.problems);
                c.unchecked.extend(p.unchecked);
                c.sched.unreadable += p.sched.unreadable;
                c.sched.backoff += p.sched.backoff;
                c.sched.refused += p.sched.refused;
                c.sched.accepted += p.sched.accepted;
                c.sched.ignored += p.sched.ignored;
            }
            Err(Stop::Problem(why)) => {
                c.problems
                    .push(problem(&red, &format!("entry {}", e.number), &why))
            }
            Err(Stop::Limit) => {
                c.unchecked = names(i);
                break;
            }
        }
    }
    c.checked = list.len() - c.unchecked.len();
    c
}

fn read_repo(
    api: &dyn Api,
    e: &WatchEntry,
    o: &Opts,
    cache: &mut walk::Cache,
    reads: &mut usize,
) -> Result<Candidates, Stop> {
    let repo = api.repo(&e.repo)?;
    if e.id.is_some_and(|id| id != repo.id) {
        return Err(Stop::Problem("id differs from the list".to_string()));
    }
    let mut tips = api.branches(&e.repo)?;
    tips.retain(|b| e.matches_branch(&b.name));
    if tips.len() > MAX_BRANCHES {
        return Err(Stop::Problem(format!(
            "more than {MAX_BRANCHES} matching branches"
        )));
    }
    let main_sha = tips
        .iter()
        .find(|b| b.name == "main")
        .map(|b| b.sha.clone());
    // Branches sharing a sha plan once (FR-012, R2): under the default branch if it is among
    // them, else the alphabetically first name. The tick passes no secrets (feature 010, T017b).
    tips.sort_by(|a, b| a.name.cmp(&b.name));
    let mut groups: Vec<Branch> = Vec::new();
    for b in tips {
        match groups.iter_mut().find(|g| g.sha == b.sha) {
            Some(g) if b.name == repo.default_branch => g.name = b.name,
            Some(_) => {}
            None => groups.push(b),
        }
    }
    let mut out = Candidates::default();
    let mut main_tip: Option<Tip> = None;
    for b in &groups {
        let found = projects::discover(api, &e.repo, &b.sha)?;
        let projs: Vec<Project> = found
            .iter()
            .map(|f| Project {
                path: f.path.clone(),
                context: projects::context(&f.path),
            })
            .collect();
        if projs.is_empty() {
            continue;
        }
        let d = walk::decide(api, &e.repo, &b.sha, &projs, o.now, cache)?;
        if main_sha.as_deref() == Some(b.sha.as_str()) {
            main_tip = Some(Tip {
                sha: b.sha.clone(),
                found: found.clone(),
                date: d.tip_date,
            });
        }
        for (f, p) in found.iter().zip(&projs) {
            let Some(dec) = d.by_context.get(&p.context) else {
                continue;
            };
            let post = |state: &str, description: String| Status {
                entry: e.number,
                repo: e.repo.clone(),
                sha: b.sha.clone(),
                context: p.context.clone(),
                state: state.to_string(),
                description,
                docker: e.allow_docker,
            };
            match dec {
                Decision::Done => {}
                Decision::Close => out
                    .invalid
                    .push(post("error", "job did not finish (retry)".into())),
                Decision::Unchanged { since } => out.unchanged.push(post(
                    "success",
                    format!("unchanged since {}", short_sha(since)),
                )),
                // The retry mark keeps a bad folder from being posted again every tick.
                Decision::Run { retry, .. } if !f.valid => {
                    let mark = if *retry { " (retry)" } else { "" };
                    out.invalid
                        .push(post("error", format!("invalid project folder name{mark}")))
                }
                // A row here would end `error` and be retried every tick; a `failure` status ends it.
                Decision::Run { .. }
                    if repo.private
                        && e.allow_docker
                        && crate::image::publishes(&p.path, &b.name) =>
                {
                    out.invalid
                        .push(post("failure", crate::publish::PRIVATE_SOURCE.into()))
                }
                Decision::Run { prev, retry } => out.rows.push(Item {
                    entry: e.number,
                    repo: e.repo.clone(),
                    repo_id: if e.id == Some(repo.id) {
                        repo.id.to_string()
                    } else {
                        String::new()
                    },
                    sha: b.sha.clone(),
                    branch: b.name.clone(),
                    project: p.path.clone(),
                    context: p.context.clone(),
                    prev_sha: prev.clone().unwrap_or_default(),
                    allow_docker: e.allow_docker && crate::image::publishes(&p.path, &b.name),
                    fail_closed: repo.private && !o.b_private,
                    retry: *retry,
                    secrets_ok: e.store_allowed(&b.name, repo.private)
                        || (e.allow_docker && crate::image::publishes(&p.path, &b.name)),
                    secrets: e.secrets.join(" "),
                    run_id: String::new(),
                    n: 0,
                    date: d.tip_date,
                }),
            }
        }
    }
    if let Some(tip) = main_tip {
        if e.store_allowed("main", repo.private) && !e.allow_docker {
            scheduled(api, e, o, cache, (&repo, &tip), reads, &mut out)?;
        } else if e.secret_branches.is_some() {
            out.sched.ignored += 1;
        }
    }
    Ok(out)
}

/// The tip of `main`: its sha and projects, kept from the walk (011 D7).
struct Tip {
    sha: String,
    found: Vec<Found>,
    date: Option<i64>,
}

/// Age in seconds of an own `error` status on `ctx` at `sha`; `None` when there is none.
fn error_age(
    api: &dyn Api,
    repo: &str,
    sha: &str,
    ctx: &str,
    now: i64,
    cache: &mut walk::Cache,
) -> Result<Option<i64>, Stop> {
    Ok(match walk::own(api, repo, sha, ctx, cache) {
        Ok(s) => s
            .filter(|s| s.state == "error")
            .and_then(|s| crate::util::parse_rfc3339(&s.updated_at))
            .map(|t| now - t),
        Err(ApiError::RateLimited(_)) => return Err(Stop::Limit),
        Err(_) => None,
    })
}

/// 011 D7: the scheduled rows of one entry at the tip of `main`: one per project whose file has
/// `[schedule]`, whose slot has no live claim, that the merge gate and the error backoff allow, and that
/// has no push row or `pending` status. A fault gives one problem line and no scheduled row for the repo;
/// push rows are not touched.
fn scheduled(
    api: &dyn Api,
    e: &WatchEntry,
    o: &Opts,
    cache: &mut walk::Cache,
    (repo, tip): (&Repo, &Tip),
    reads: &mut usize,
    out: &mut Candidates,
) -> Result<(), Stop> {
    let red = Redactor::new(o.secrets.clone());
    let label = format!("entry {}", e.number);
    let mut rows = Vec::new();
    let mut gate: Option<bool> = None;
    for f in tip
        .found
        .iter()
        .filter(|f| f.valid && !f.path.starts_with("docker/"))
    {
        if *reads >= MAX_BLOBS {
            out.unchecked.push(label);
            return Ok(());
        }
        *reads += 1;
        let file = if f.path == "." {
            ".factory-ci.toml".to_string()
        } else {
            format!("{}/.factory-ci.toml", f.path)
        };
        let text = match api.file(&e.repo, &tip.sha, &file) {
            Ok(Some(t)) => t,
            Ok(None) => continue,
            Err(ApiError::RateLimited(_)) => return Err(Stop::Limit),
            Err(err) => {
                out.sched.unreadable += 1;
                let why = format!("schedule file unreadable ({})", reason(&err));
                out.problems.push(problem(&red, &label, &why));
                return Ok(());
            }
        };
        // The push path reports a refused file of a project that never asked for a schedule.
        if !text.contains("[schedule]") {
            continue;
        }
        let ctx = projects::schedule_context(&f.path);
        let backed_off = |age: Option<i64>, wait: i64| age.is_some_and(|a| a < wait);
        let Ok(parsed) = pipeline::parse(&text) else {
            out.problems
                .push(problem(&red, &label, "pipeline file refused"));
            let age = error_age(api, &e.repo, &tip.sha, &ctx, o.now, cache)?;
            if !backed_off(age, 3600) {
                out.invalid.push(Status {
                    entry: e.number,
                    repo: e.repo.clone(),
                    sha: tip.sha.clone(),
                    context: ctx,
                    state: "error".into(),
                    description: "pipeline file refused".into(),
                    docker: false,
                });
            }
            continue;
        };
        let Some(sch) = parsed.schedule else {
            continue;
        };
        if e.id.is_none() {
            out.problems
                .push(problem(&red, &label, "scheduling needs an id"));
            return Ok(());
        }
        if gate.is_none() {
            gate = Some(if e.accept_unprotected_main == Some(true) {
                out.sched.accepted += 1;
                true
            } else if protection::main_protected(api, &e.repo) {
                true
            } else {
                out.sched.refused += 1;
                out.problems
                    .push(problem(&red, &label, "main not protected"));
                false
            });
        }
        if gate == Some(false) {
            return Ok(());
        }
        let age = error_age(api, &e.repo, &tip.sha, &ctx, o.now, cache)?;
        if backed_off(age, sch.every.min(3600)) {
            out.sched.backoff += 1;
            continue;
        }
        let push = projects::context(&f.path);
        if walk::own(api, &e.repo, &tip.sha, &push, cache)
            .ok()
            .flatten()
            .is_some_and(|s| s.state == "pending")
        {
            continue;
        }
        let slot = sch.due(o.now);
        let Some(tag0) = ledger::tag(&f.path, slot, 0) else {
            continue;
        };
        let look = |tag: &str| match api.release(&e.repo, tag) {
            Ok((r, date)) => Ok((r.map(|r| r.body), date)),
            Err(ApiError::RateLimited(_)) => Err(Stop::Limit),
            Err(err) => Err(Stop::Problem(format!(
                "schedule ledger unreadable ({})",
                reason(&err)
            ))),
        };
        let looked = look(&tag0).and_then(|(zero, date)| {
            let stale = |b: &Option<String>, d| ledger::stale(b.as_deref(), slot, d);
            if zero.is_some() && stale(&zero, date) {
                let tag1 = ledger::tag(&f.path, slot, 1).ok_or(Stop::Problem(String::new()))?;
                let (one, date) = look(&tag1)?;
                Ok((zero, one, date))
            } else {
                Ok((zero, None, date))
            }
        });
        let (zero, one, date) = match looked {
            Ok(t) => t,
            Err(Stop::Problem(why)) => {
                out.sched.unreadable += 1;
                out.problems.push(problem(&red, &label, &why));
                return Ok(());
            }
            Err(limit) => return Err(limit),
        };
        match ledger::decide(zero.as_deref(), one.as_deref(), slot, date) {
            ledger::Attempt::Create(_) => {}
            ledger::Attempt::Lost => continue,
            ledger::Attempt::Dead => {
                // One `error` per sha and context: an own one already there means the slot was reported.
                if age.is_none() {
                    out.invalid.push(Status {
                        entry: e.number,
                        repo: e.repo.clone(),
                        sha: tip.sha.clone(),
                        context: ctx,
                        state: "error".into(),
                        description: "schedule claim failed".into(),
                        docker: false,
                    });
                }
                continue;
            }
        }
        rows.push(Item {
            entry: e.number,
            repo: e.repo.clone(),
            repo_id: repo.id.to_string(),
            sha: tip.sha.clone(),
            branch: "main".into(),
            project: f.path.clone(),
            context: ctx,
            prev_sha: tip.sha.clone(),
            allow_docker: false,
            fail_closed: repo.private && !o.b_private,
            retry: false,
            secrets_ok: true,
            secrets: e.secrets.join(" "),
            run_id: String::new(),
            n: 0,
            date: tip.date,
        });
    }
    // A push row for the same commit and project wins (I6).
    rows.retain(|r| {
        !out.rows
            .iter()
            .any(|p| p.sha == r.sha && p.project == r.project)
    });
    out.rows.extend(rows);
    Ok(())
}

/// Oldest commit first within a repo, then branch, then project; repos round-robin, the repo with
/// the oldest row first. Returns the capped list and how many rows were left out.
fn order(mut rows: Vec<Item>, cap: usize) -> (Vec<Item>, usize) {
    let total = rows.len();
    rows.sort_by(|a, b| {
        (a.date.unwrap_or(i64::MAX), &a.branch, &a.project).cmp(&(
            b.date.unwrap_or(i64::MAX),
            &b.branch,
            &b.project,
        ))
    });
    // After the global sort a repo's first appearance is its oldest row.
    let mut queues: Vec<VecDeque<Item>> = Vec::new();
    for r in rows {
        match queues.iter_mut().find(|q| q[0].repo == r.repo) {
            Some(q) => q.push_back(r),
            None => queues.push(VecDeque::from([r])),
        }
    }
    let mut out = Vec::new();
    loop {
        let before = out.len();
        for q in &mut queues {
            if out.len() < cap {
                out.extend(q.pop_front());
            }
        }
        if out.len() == before || out.len() >= cap {
            break;
        }
    }
    let waiting = total - out.len();
    (out, waiting)
}

/// Paced, capped status writes. A rate limit waits once, then defers everything that is left.
struct Writer<'a> {
    apis: &'a Apis<'a>,
    o: &'a Opts,
    red: &'a Redactor,
    used: usize,
    waited: bool,
    stopped: bool,
    deferred: usize,
    problems: Vec<String>,
}

impl Writer<'_> {
    /// True when the post went through; a failure is recorded, a deferral counted.
    fn send(&mut self, s: &Status) -> bool {
        if self.stopped || self.used >= self.o.write_cap {
            self.deferred += 1;
            return false;
        }
        if self.used > 0 {
            (self.o.sleep)(Duration::from_millis(self.o.pace_ms));
        }
        self.used += 1;
        loop {
            match self.apis.pick(s.docker).post_status(
                &s.repo,
                &s.sha,
                &s.context,
                &s.state,
                &s.description,
                None,
            ) {
                Ok(()) => return true,
                Err(ApiError::RateLimited(_)) if !self.waited => {
                    self.waited = true;
                    (self.o.sleep)(LIMIT_WAIT);
                }
                Err(ApiError::RateLimited(_)) => {
                    self.stopped = true;
                    self.deferred += 1;
                    return false;
                }
                Err(e) => {
                    self.problems.push(problem(
                        self.red,
                        &format!("entry {}", s.entry),
                        &format!("status post failed ({})", reason(&e)),
                    ));
                    return false;
                }
            }
        }
    }
}

/// Phase C: refuse, cap, post `pending` for each row first, then the other posts; a row exists
/// only when its `pending` went through.
pub fn finish(apis: &Apis, cand: Candidates, o: &Opts) -> Final {
    let red = Redactor::new(o.secrets.clone());
    let mut problems = cand.problems.clone();
    let mut refused: Vec<usize> = Vec::new();
    let mut rows = Vec::new();
    for r in cand.rows {
        if r.fail_closed && !o.log_store {
            if !refused.contains(&r.entry) {
                refused.push(r.entry);
            }
        } else {
            rows.push(r);
        }
    }
    for entry in &refused {
        problems.push(problem(
            &red,
            &format!("entry {entry}"),
            "private repository, public runner repo and no log store",
        ));
    }
    let (sched, rows): (Vec<Item>, Vec<Item>) = rows.into_iter().partition(|r| r.prev_sha == r.sha);
    let (capped, mut waiting) = order(rows, o.cap);
    let (sched, left) = order(sched, o.cap.saturating_sub(capped.len()));
    waiting += left;
    let mut w = Writer {
        apis,
        o,
        red: &red,
        used: 0,
        waited: false,
        stopped: false,
        deferred: 0,
        problems: Vec::new(),
    };
    let mut kept = Vec::new();
    for r in capped {
        let description = if r.retry { "queued (retry)" } else { "queued" };
        let s = Status {
            entry: r.entry,
            repo: r.repo.clone(),
            sha: r.sha.clone(),
            context: r.context.clone(),
            state: "pending".into(),
            description: description.into(),
            docker: r.allow_docker,
        };
        if w.send(&s) {
            kept.push(r);
        }
    }
    // A scheduled row posts no `pending` and uses no write cap (D7).
    kept.extend(sched);
    let unchanged = cand.unchanged.iter().filter(|s| w.send(s)).count();
    for s in &cand.invalid {
        w.send(s);
    }
    problems.append(&mut w.problems);
    let deferred_writes = w.deferred;
    for (n, r) in kept.iter_mut().enumerate() {
        r.n = n;
        r.run_id = random_id()[..16].to_string();
        r.date = None;
    }
    // FR-056: a delivery failure is ignored; the line only marks a tick that had candidate rows.
    if let Some(hb) = o.heartbeat.as_ref().filter(|_| o.log_store) {
        let _ = hb(&format!(
            "run={} tick items={} problems={}",
            o.run_id,
            kept.len(),
            problems.len()
        ));
        let due = kept.iter().filter(|r| r.prev_sha == r.sha).count();
        let s = &cand.sched;
        let lines = [
            (due, format!("schedule due {due} rows")),
            (s.unreadable, "schedule ledger unreadable".to_string()),
            (s.backoff, format!("schedule backoff {}", s.backoff)),
            (s.ignored, format!("schedule ignored {}", s.ignored)),
            (s.refused, format!("schedule gate refused {}", s.refused)),
            (
                s.accepted,
                format!("schedule unprotected accepted {}", s.accepted),
            ),
        ];
        for (_, line) in lines.iter().filter(|(n, _)| *n > 0) {
            let _ = hb(&format!("run={} {line}", o.run_id));
        }
    }
    let summary = summary(
        &kept,
        &cand.unchecked,
        &problems,
        [cand.checked, unchanged, waiting, deferred_writes],
    );
    let fail_tick = (!problems.is_empty() || !cand.unchecked.is_empty())
        && o.now.rem_euclid(3600) < FAIL_WINDOW;
    let (matrix_docker, matrix): (Vec<Item>, Vec<Item>) =
        kept.into_iter().partition(|r| r.allow_docker);
    Final {
        matrix,
        matrix_docker,
        problems,
        unchecked: cand.unchecked,
        waiting,
        deferred_writes,
        summary,
        fail_tick,
    }
}

/// Markdown with item and entry numbers only (FR-058): no repo, branch, sha, project path or secret name.
fn summary(kept: &[Item], unchecked: &[String], problems: &[String], counts: [usize; 4]) -> String {
    let [checked, unchanged, waiting, deferred] = counts;
    let mut s = String::from("## factory-ci tick\n\n");
    for r in kept {
        s.push_str(&format!("- item {}\n", r.n));
    }
    s.push_str(&format!(
        "\nchecked repos: {checked}, planned: {}, unchanged: {unchanged}, waiting: {waiting}, writes deferred: {deferred}\n",
        kept.len()
    ));
    if !problems.is_empty() {
        s.push_str("\nproblems:\n");
        problems
            .iter()
            .for_each(|p| s.push_str(&format!("- {p}\n")));
    }
    if !unchecked.is_empty() {
        s.push_str("\nnot checked (rate limit):\n");
        unchecked
            .iter()
            .for_each(|r| s.push_str(&format!("- {r}\n")));
    }
    s
}
