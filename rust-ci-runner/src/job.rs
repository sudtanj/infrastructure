use crate::engine::{execute, Engine, Outcome, RunCtx, State, DIND_IMAGE, SPAWN_FAIL};
use crate::github::{compose_description, Api, ApiError, HttpApi};
use crate::image;
use crate::ledger::{self, Claimed, Claims, HttpClaims, LedgerError, Slot};
use crate::log::{Log, Sink};
use crate::pipeline::{self, Pipeline};
use crate::projects;
use crate::publish;
use crate::redact::Redactor;
use crate::ship::{self, Labels, LogConfig, Meta, Shipper, FLUSH_WINDOW};
use crate::store;
use crate::text;
use crate::util::{base64, random_id};
use crate::vault;
use std::collections::{BTreeMap, HashMap};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Answers the variables a command reads; `main` passes the process environment.
pub type Env<'a> = &'a dyn Fn(&str) -> Option<String>;

const RETRY: &str = " (retry)";
/// The longest the clone runs, from now.
const CLONE_LIMIT: Duration = Duration::from_secs(10 * 60);
const LOG_VARS: [&str; 3] = [
    "FACTORY_CI_LOG_URL",
    "FACTORY_CI_LOG_USER",
    "FACTORY_CI_LOG_TOKEN",
];
/// Output of one run, printed and shipped (data-model.md limits).
pub(crate) const MAX_LOG_BYTES: u64 = 10 << 20;

/// What every step sees about the run: commit, previous commit, branch, event.
pub fn run_env(
    id: &str,
    sha: &str,
    prev: Option<&str>,
    branch: &str,
    event: &str,
) -> Vec<(String, String)> {
    let mut v = vec![
        ("CI".to_string(), "true".to_string()),
        ("FACTORY_CI".to_string(), "true".to_string()),
        ("FACTORY_CI_RUN_ID".to_string(), id.to_string()),
        ("FACTORY_CI_SHA".to_string(), sha.to_string()),
        ("FACTORY_CI_BRANCH".to_string(), branch.to_string()),
        ("FACTORY_CI_EVENT".to_string(), event.to_string()),
    ];
    if let Some(p) = prev {
        v.push(("FACTORY_CI_PREV_SHA".to_string(), p.to_string()));
    }
    v
}

/// `scheduled` picks the marked steps (`for_schedule`, `step` names one of them); otherwise the unmarked ones
/// (`for_push`, `step` as `only`). 011 D2.
pub(crate) fn load_pipeline(
    dir: &Path,
    step: Option<&str>,
    scheduled: bool,
) -> Result<Pipeline, Vec<String>> {
    let text = pipeline::read_file(dir).map_err(|e| vec![e])?;
    let p = pipeline::parse(&text)?;
    if scheduled {
        // 011 FR-081: the tick lifts the secrets refusal for marked steps only.
        if step.is_none()
            && p.steps
                .values()
                .any(|s| !s.schedule && !s.secrets.is_empty())
        {
            return Err(vec![NO_JOB_SECRETS.to_string()]);
        }
        return p.for_schedule(step).map_err(|e| vec![e]);
    }
    let p = p.for_push();
    match step {
        Some(s) => p.only(s).map_err(|e| vec![e]),
        None => Ok(p),
    }
}

/// The reason the tick's job gives for a pipeline that lists a secret. Fixed text: it is a public
/// commit status. Secrets run through the manual `ci` command only (feature 010).
pub(crate) const NO_JOB_SECRETS: &str =
    "steps with secrets are not run by this job: use the ci command";

/// Reads the pipeline in `dir`, then checks docker steps and looks up the listed secrets, so
/// that nothing starts on a bad file. Every problem is returned. `allow_secrets` false refuses a
/// pipeline that lists any, with `NO_JOB_SECRETS` and no name.
pub(crate) fn prepare(
    dir: &Path,
    step: Option<&str>,
    scheduled: bool,
    lookup: impl Fn(&str) -> Option<String>,
    allow_docker: bool,
    allow_secrets: bool,
) -> Result<(Pipeline, BTreeMap<String, String>), Vec<String>> {
    let p = load_pipeline(dir, step, scheduled)?;
    if !allow_secrets && !p.secret_names().is_empty() {
        return Err(vec![NO_JOB_SECRETS.to_string()]);
    }
    let secrets = p.resolve_secrets(lookup);
    let mut bad = p.docker_problems(allow_docker);
    if let Err(e) = &secrets {
        bad.extend(e.iter().cloned());
    }
    match secrets {
        Ok(s) if bad.is_empty() => Ok((p, s)),
        _ => Err(bad),
    }
}

/// The longest one pipeline runs, from now.
pub(crate) fn pipeline_deadline() -> Instant {
    Instant::now() + Duration::from_secs(30 * 60)
}

/// Runs the graph in `dir`: the one executor behind both `run` and `job`. The caller cleans up.
#[allow(clippy::too_many_arguments)]
pub(crate) fn run_pipeline(
    engine: &Engine,
    id: &str,
    dir: &Path,
    p: &Pipeline,
    env: Vec<(String, String)>,
    secrets: BTreeMap<String, String>,
    log: &Log,
    dind_image: &str,
    deadline: Instant,
) -> Result<Outcome, String> {
    let ctx = RunCtx {
        engine,
        run_id: id,
        workspace: dir,
        env,
        secrets,
        // shortcut: fixed limits; the server's config file does not apply here.
        max_parallel: 4,
        deadline,
        log,
        dind_image,
    };
    execute(&ctx, p)
}

/// The log store settings, or `None` when shipping is off. `required` (`--quiet-logs`,
/// `--private`) turns "off" into an error, before anything runs.
pub(crate) fn log_config(env: Env, required: bool) -> Result<Option<LogConfig>, String> {
    let cfg = LogConfig::from_env(&|k| var(env, k)).map_err(|v| v.join(". "))?;
    if cfg.is_none() && required {
        return Err(format!("log store required: set {}", LOG_VARS.join(", ")));
    }
    Ok(cfg)
}

/// `rust-ci-runner run`: the same graph and executor as `job`, on one directory.
/// Secrets come from environment variables of the same name. Returns whether it passed.
/// With a log store configured it ships, and prints too unless `quiet`. A pass that dropped
/// log lines is an error (FR-017).
pub fn local(dir: &Path, step: Option<&str>, engine: &str, quiet: bool) -> Result<bool, String> {
    local_with(
        dir,
        step,
        engine,
        quiet,
        &|k| std::env::var(k).ok(),
        ship::Timing::default(),
    )
}

/// `local` with the environment and the shipper timing passed in, so a test can shorten them.
pub fn local_with(
    dir: &Path,
    step: Option<&str>,
    engine: &str,
    quiet: bool,
    env: Env,
    timing: ship::Timing,
) -> Result<bool, String> {
    let cfg = log_config(env, quiet)?;
    let ws =
        std::fs::canonicalize(dir).map_err(|e| format!("cannot use {}: {e}", dir.display()))?;
    // 011: `local` never reads the vault, so a marked step that declares it cannot run here.
    let vault_step = step.is_some_and(|n| {
        let text = pipeline::read_file(&ws).ok();
        let p = text.and_then(|t| pipeline::parse(&t).ok());
        p.is_some_and(|p| {
            p.steps
                .get(n)
                .is_some_and(|s| s.schedule && !s.vault.is_empty())
        })
    });
    if vault_step {
        return Err("vault unavailable".to_string());
    }
    // When FACTORY_CI_SECRETS is set (a comma-separated list), only those names are
    // looked up: a CI system can expose a short list instead of its whole environment.
    let allow: Option<Vec<String>> =
        env("FACTORY_CI_SECRETS").map(|v| v.split(',').map(|n| n.trim().to_string()).collect());
    let lookup = |n: &str| {
        let listed = allow.as_ref().is_none_or(|a| a.iter().any(|x| x == n));
        listed.then(|| var(env, n)).flatten()
    };
    // A local run needs no opt-in for docker steps.
    let (p, secrets) = prepare(&ws, step, false, lookup, true, true).map_err(|v| v.join("\n"))?;
    let id = random_id();
    let shipper = cfg.map(|c| {
        let labels = Labels {
            repo: var(env, "GITHUB_REPOSITORY").unwrap_or_else(|| "local".to_string()),
            project: ".".to_string(),
        };
        let meta = Meta {
            run_id: id.clone(),
            sha: var(env, "FACTORY_CI_SHA").unwrap_or_default(),
            branch: var(env, "FACTORY_CI_BRANCH").unwrap_or_default(),
        };
        Shipper::start_with(c, labels, meta, timing)
    });
    let log = Log::new(
        Box::new(std::io::stdout()),
        Redactor::new(secrets.values().cloned()),
        u64::MAX,
    )
    .quiet(quiet);
    let log = with_shipper(log, &shipper);
    let engine = Engine::new(engine);
    // A CI system that calls this command can pass the same variables the server sets.
    let run = run_env(
        &id,
        &var(env, "FACTORY_CI_SHA").unwrap_or_default(),
        var(env, "FACTORY_CI_PREV_SHA").as_deref(),
        &var(env, "FACTORY_CI_BRANCH").unwrap_or_default(),
        &var(env, "FACTORY_CI_EVENT").unwrap_or_else(|| "local".to_string()),
    )
    .into_iter()
    .filter(|(_, v)| !v.is_empty())
    .collect();
    let end = pipeline_deadline();
    let out = run_pipeline(&engine, &id, &ws, &p, run, secrets, &log, DIND_IMAGE, end);
    engine.cleanup_run(&id);
    let res = out.map(|out| {
        log.event(
            "runner",
            if out.ok() {
                "pipeline passed"
            } else {
                "pipeline failed"
            },
        );
        out.ok()
    });
    let delivered = shipper.is_none_or(|s| s.finish(FLUSH_WINDOW));
    match res {
        Ok(true) if !delivered => Err("log shipping dropped lines".to_string()),
        other => other,
    }
}

pub(crate) fn with_shipper(log: Log, shipper: &Option<Arc<Shipper>>) -> Log {
    match shipper {
        Some(s) => log.with_sink(s.clone()),
        None => log,
    }
}

pub(crate) fn var(env: Env, k: &str) -> Option<String> {
    env(k).filter(|v| !v.is_empty())
}

/// `--name value` pairs and bare `--switch` flags. Unknown flags and missing values are errors.
fn flags(
    args: &[String],
    valued: &[&str],
    switches: &[&str],
) -> Result<HashMap<String, String>, String> {
    let mut out = HashMap::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let name = a.strip_prefix("--").unwrap_or("");
        if switches.contains(&name) {
            out.insert(name.to_string(), String::new());
        } else if valued.contains(&name) {
            let v = it.next().ok_or_else(|| format!("--{name} needs a value"))?;
            out.insert(name.to_string(), v.clone());
        } else {
            return Err(format!("unknown argument {a}"));
        }
    }
    Ok(out)
}

/// What names one status: the repo, the commit, the project and the run.
pub(crate) struct Target {
    pub(crate) repo: String,
    pub(crate) sha: String,
    pub(crate) project: String,
    pub(crate) run_id: String,
    retry: bool,
    /// The status context the final status goes to: the push context, or the schedule context.
    pub(crate) context: String,
}

fn target(f: &HashMap<String, String>) -> Result<Target, String> {
    let get = |k: &str| {
        f.get(k)
            .cloned()
            .ok_or_else(|| format!("--{k} is required"))
    };
    let t = Target {
        repo: get("repo")?,
        sha: get("sha")?,
        project: get("project")?,
        run_id: get("run-id")?,
        retry: f.contains_key("retry"),
        context: String::new(),
    };
    let repo_ok = t.repo.split_once('/').is_some_and(|(o, n)| {
        let part = |s: &str| {
            !s.is_empty()
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        };
        part(o) && part(n)
    });
    if !repo_ok {
        return Err("--repo must be OWNER/NAME".to_string());
    }
    if !crate::github::is_sha(&t.sha) {
        return Err("--sha must be 40 lowercase hex characters".to_string());
    }
    if !projects::project_path_ok(&t.project) {
        return Err("--project must be ., a top-level folder name or docker/<name>".to_string());
    }
    if !pipeline::valid_name(&t.run_id) {
        return Err("--run-id must be 1 to 64 letters, digits, '-' or '_'".to_string());
    }
    Ok(Target {
        context: projects::context(&t.project),
        ..t
    })
}

/// At most 140 characters; the retry marker always survives a long reason.
fn describe(reason: &str, delivered: bool, retry: bool) -> String {
    let tail = if retry { RETRY } else { "" };
    let room = 140 - tail.len() - compose_description("", delivered).chars().count();
    let cut: String = reason.chars().take(room).collect();
    format!("{}{tail}", compose_description(&cut, delivered))
}

/// The status link of FR-031: the log template when shipping is configured (none without one),
/// else the Actions run.
fn link(env: Env, run_id: &str) -> Option<String> {
    match LogConfig::from_env(&|k| var(env, k)) {
        Ok(Some(c)) => c.link.map(|t| ship::link(&t, run_id)),
        _ => ship::actions_url(&|k| var(env, k)),
    }
}

fn api(env: Env) -> Result<HttpApi, String> {
    let token = var(env, "FACTORY_CI_TOKEN").ok_or("FACTORY_CI_TOKEN is not set")?;
    let base = var(env, "GITHUB_API_URL").unwrap_or_else(|| "https://api.github.com".to_string());
    Ok(HttpApi::new(&base, &token))
}

/// Posts the final status. 0 when it was delivered. `secrets` are masked in the reason.
fn post(
    env: Env,
    api: &HttpApi,
    t: &Target,
    state: &str,
    reason: &str,
    secrets: Vec<String>,
    delivered: bool,
) -> i32 {
    let reason = text::sanitize(&Redactor::new(secrets).apply(reason), 140);
    let text = describe(&reason, delivered, t.retry);
    let url = link(env, &t.run_id);
    match api.post_status(&t.repo, &t.sha, &t.context, state, &text, url.as_deref()) {
        Ok(()) => 0,
        Err(e) => {
            // The path holds repo and sha (FR-024): print the code only.
            let why = match e {
                ApiError::Http(c, _) => format!("HTTP {c}"),
                ApiError::RateLimited(_) => "rate limited".to_string(),
                ApiError::Net(_) => "network error".to_string(),
            };
            eprintln!("final status not delivered ({why})");
            1
        }
    }
}

/// `rust-ci-runner status`: one status, nothing run.
pub fn status(args: &[String], env: Env) -> i32 {
    let go = || -> Result<(Target, String, String, HttpApi), String> {
        let f = flags(
            args,
            &["repo", "sha", "project", "run-id", "state", "description"],
            &["retry"],
        )?;
        let t = target(&f)?;
        let state = f
            .get("state")
            .filter(|s| ["error", "failure", "success"].contains(&s.as_str()));
        let state = state
            .ok_or("--state must be error, failure or success")?
            .clone();
        let text = f
            .get("description")
            .cloned()
            .ok_or("--description is required")?;
        let api = api(env)?;
        // D6: a `pending` push context means a push row; anything else is a scheduled row.
        let list = api
            .status(&t.repo, &t.sha)
            .map_err(|_| "cannot read the push status".to_string())?;
        let push = list.iter().rev().find(|s| s.context == t.context);
        let t = if push.is_some_and(|s| s.state == "pending") {
            t
        } else {
            Target {
                context: projects::schedule_context(&t.project),
                ..t
            }
        };
        Ok((t, state, text, api))
    };
    match go() {
        Ok((t, state, text, api)) => post(env, &api, &t, &state, &text, token_values(env), true),
        Err(e) => {
            eprintln!("{e}");
            1
        }
    }
}

/// The tokens and the log credentials: never printed, never posted. The Docker Hub token comes with
/// the base64 of `<namespace>:<token>`, the form a docker config holds; the login name is no secret.
fn token_values(env: Env) -> Vec<String> {
    let mut v: Vec<String> = ["FACTORY_CI_TOKEN"]
        .iter()
        .chain(&LOG_VARS)
        .filter_map(|k| var(env, k))
        .collect();
    if let Some(t) = var(env, image::TOKEN_NAME) {
        v.push(base64(format!("{}:{t}", image::NAMESPACE).as_bytes()));
        v.push(t);
    }
    v
}

struct Opts {
    t: Target,
    branch: String,
    prev: Option<String>,
    allow_docker: bool,
    quiet: bool,
    private: bool,
    /// Prepare mode: the names file and the reason file.
    prepare: Option<(PathBuf, PathBuf)>,
}

fn opts(args: &[String]) -> Result<Opts, String> {
    let valued = [
        "repo",
        "sha",
        "project",
        "branch",
        "run-id",
        "prev",
        "names-file",
        "reason-file",
    ];
    let f = flags(
        args,
        &valued,
        &["allow-docker", "quiet-logs", "private", "retry"],
    )?;
    let prev = f.get("prev").cloned();
    if prev.as_deref().is_some_and(|p| !crate::github::is_sha(p)) {
        return Err("--prev must be 40 lowercase hex characters".to_string());
    }
    let branch = f
        .get("branch")
        .cloned()
        .filter(|b| !b.is_empty())
        .ok_or("--branch is required")?;
    let prepare = match (f.get("names-file"), f.get("reason-file")) {
        (Some(n), Some(r)) => Some((PathBuf::from(n), PathBuf::from(r))),
        (None, None) => None,
        _ => return Err("--names-file and --reason-file go together".to_string()),
    };
    Ok(Opts {
        t: target(&f)?,
        branch,
        prev,
        allow_docker: f.contains_key("allow-docker"),
        quiet: f.contains_key("quiet-logs") || f.contains_key("private"),
        private: f.contains_key("private"),
        prepare,
    })
}

/// How a run ended: the state, a one-line reason and the secret values it learned (to mask).
pub(crate) struct Done {
    pub(crate) state: &'static str,
    pub(crate) reason: String,
    pub(crate) secrets: Vec<String>,
}

pub(crate) fn done(state: &'static str, reason: impl Into<String>) -> Done {
    Done {
        state,
        reason: reason.into(),
        secrets: vec![],
    }
}

/// Fixed status text of a scheduled row whose file the tick refuses.
const PIPELINE_REFUSED: &str = "pipeline file refused";

/// 011 D4: a scheduled row is `--prev` equal to `--sha` on `main`.
fn is_scheduled(o: &Opts) -> bool {
    o.branch == "main" && o.prev.as_deref() == Some(o.t.sha.as_str())
}

/// FR-057: an image reference is pinned by digest, `...@sha256:<64 hex>`.
fn require_pinned(env: Env, name: &str) -> Result<String, String> {
    let pinned = |i: &str| {
        i.rsplit_once("@sha256:").is_some_and(|(n, h)| {
            !n.is_empty() && h.len() == 64 && h.bytes().all(|b| b.is_ascii_hexdigit())
        })
    };
    var(env, name)
        .filter(|i| pinned(i))
        .ok_or_else(|| format!("{name}: image is not pinned"))
}

/// The project directory inside the checkout `ws`: a real directory, not a link, whose canonical
/// path stays inside `ws`. The checkout is untrusted.
pub(crate) fn project_dir(ws: &Path, project: &str) -> Result<PathBuf, String> {
    let dir = ws.join(project);
    let real = std::fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir());
    // Equal to `<canonical ws>/<project>`: a link in an intermediate component (`docker`) moves it.
    let dir = std::fs::canonicalize(&dir)
        .ok()
        .filter(|d| real && std::fs::canonicalize(ws).is_ok_and(|w| *d == w.join(project)));
    dir.ok_or_else(|| "project directory is missing or not a plain directory".to_string())
}

/// Clones into `ws`, giving up at `end`, and returns the project directory.
fn checkout(
    o: &Opts,
    env: Env,
    engine: &Engine,
    ws: &Path,
    log: &Log,
    image: &str,
    end: Instant,
) -> Result<PathBuf, Done> {
    // The clone header is scoped to https://github.com/, so this assumes GITHUB_SERVER_URL is https://github.com.
    let server = var(env, "GITHUB_SERVER_URL").unwrap_or_else(|| "https://github.com".to_string());
    let url = format!("{}/{}.git", server.trim_end_matches('/'), o.t.repo);
    let token = var(env, "FACTORY_CI_TOKEN").unwrap_or_default();
    let st = engine.clone_repo(
        image,
        &o.t.run_id,
        ws,
        &url,
        &token,
        &o.t.sha,
        &[],
        log,
        end,
    );
    if let State::Failed(m) = st {
        return Err(done("error", format!("clone failed: {m}")));
    }
    project_dir(ws, &o.t.project).map_err(|e| done("error", e))
}

/// How long after the job starts the publish step may run. Debug builds can shorten it for a test; the
/// clone and the pipeline keep the whole `JOB_DEADLINE`, so a short value cannot cut them.
fn job_len(env: Env) -> Duration {
    let secs = if cfg!(debug_assertions) {
        var(env, "FACTORY_CI_JOB_DEADLINE_SECS")
    } else {
        None
    };
    let cap = image::JOB_DEADLINE;
    let secs = secs.and_then(|s| s.parse::<u64>().ok());
    secs.map_or(cap, |s| Duration::from_secs(s).min(cap))
}

/// The Docker Hub base. Debug builds let a test point it at a fake; a release build never reads it.
fn hub_base(env: Env) -> String {
    let over = if cfg!(debug_assertions) {
        var(env, "FACTORY_CI_HUB_URL")
    } else {
        None
    };
    over.unwrap_or_else(|| image::HUB_BASE.to_string())
}

/// Clone, check, run, publish. Every way out is a `Done`; nothing here posts or cleans up.
#[allow(clippy::too_many_arguments)]
fn attempt(
    o: &Opts,
    env: Env,
    engine: &Engine,
    ws: &Path,
    creds: &[String],
    shipper: &Option<Arc<Shipper>>,
    image: &str,
    api: &HttpApi,
) -> Done {
    let start = Instant::now();
    let deadline = start + image::JOB_DEADLINE;
    let mk_log = |vals: Vec<String>| {
        let out: Box<dyn std::io::Write + Send> = if o.private {
            Box::new(std::io::sink())
        } else {
            Box::new(std::io::stdout())
        };
        with_shipper(
            Log::new(out, Redactor::new(vals), MAX_LOG_BYTES).quiet(o.quiet),
            shipper,
        )
    };
    let clone_end = (Instant::now() + CLONE_LIMIT).min(deadline);
    let log = mk_log(creds.to_vec());
    let dir = match checkout(o, env, engine, ws, &log, image, clone_end) {
        Ok(d) => d,
        Err(d) => return d,
    };
    let publishes = image::publishes(&o.t.project, &o.branch) && o.allow_docker;
    if let Some(d) = publishes
        .then(|| publish::check_failed(&dir, false))
        .flatten()
    {
        return d;
    }
    let (p, secrets) = match prepare(&dir, None, false, |n| var(env, n), o.allow_docker, false) {
        Ok(v) => v,
        Err(bad) => return done("error", bad.join(". ")),
    };
    let dind = match dind_image(env, &p) {
        Ok(i) => i,
        Err(e) => return done("error", e),
    };
    let vals: Vec<String> = secrets.values().cloned().collect();
    let log = mk_log(creds.iter().cloned().chain(vals.clone()).collect());
    let run = run_env(&o.t.run_id, &o.t.sha, o.prev.as_deref(), &o.branch, "push");
    let end = pipeline_deadline().min(deadline);
    let out = run_pipeline(
        engine,
        &o.t.run_id,
        &dir,
        &p,
        run,
        secrets,
        &log,
        &dind,
        end,
    );
    // A failed step of an image row is `error`, so the next tick retries it (FR-007).
    let fail = if image::image_project(&o.t.project) {
        "error"
    } else {
        "failure"
    };
    let (state, reason) = outcome(out, fail);
    let finished = Done {
        state,
        reason,
        secrets: vals,
    };
    if publishes && state == "success" {
        let hub = hub_base(env);
        return Done {
            secrets: finished.secrets,
            ..publish::publish(engine, env, api, &o.t, &dir, start + job_len(env), &hub)
        };
    }
    finished
}

/// The longest a scheduled pipeline runs (011 FR-070). Debug builds let a test shorten it.
fn schedule_cap(env: Env) -> Duration {
    let cap = Duration::from_secs(10 * 60);
    let secs = if cfg!(debug_assertions) {
        var(env, "FACTORY_CI_SCHEDULE_CAP_SECS").and_then(|s| s.parse::<u64>().ok())
    } else {
        None
    };
    secs.map_or(cap, |s| Duration::from_secs(s).min(cap))
}

const CLAIM_FAILED: &str = "schedule claim failed";
const PULL_LIMIT: Duration = Duration::from_secs(5 * 60);
const VAULT_LIMIT: Duration = Duration::from_secs(60);

/// The runner-only keys, taken once and removed from the process (011 D4), and the clone token that carries the ledger.
struct Keys {
    token: String,
    vault: Option<vault::Creds>,
    /// Every value that was set, plus the clone-header form of the token: for the redactor.
    values: Vec<String>,
}

fn intake(env: Env) -> Keys {
    let names = [
        store::VAULT_CLIENTID,
        store::VAULT_CLIENTSECRET,
        store::VAULT_PASSWORD,
        store::VAULT_ORGID,
        store::VAULT_COLLECTIONID,
    ];
    let got: Vec<Option<String>> = names.iter().map(|k| var(env, k)).collect();
    for k in names {
        std::env::remove_var(k);
    }
    let mut values: Vec<String> = got.iter().flatten().cloned().collect();
    // FACTORY_CI_TOKEN stays in the process env: the status API and the clone read it too. A missing
    // token already ended the run in `api()`, so the empty default is never used.
    let token = var(env, "FACTORY_CI_TOKEN").unwrap_or_default();
    if !token.is_empty() {
        values.push(base64(format!("x-access-token:{token}").as_bytes()));
    }
    let vault = match &got[..] {
        [Some(a), Some(b), Some(c), Some(d), Some(e)] => Some(vault::Creds {
            client_id: a.clone(),
            client_secret: b.clone(),
            password: c.clone(),
            org: d.clone(),
            collection: e.clone(),
        }),
        _ => None,
    };
    Keys {
        token,
        vault,
        values,
    }
}

/// Forwards every line to the shipper and keeps the last `result` line the engine shipped (011 D11).
struct Tee {
    ship: Option<Arc<Shipper>>,
    last: Mutex<Option<String>>,
}

impl Sink for Tee {
    fn push(&self, who: &str, stream: &str, text: &str) {
        if let Some(r) = text.strip_prefix("result ").filter(|_| who == "ci") {
            *self.last.lock().unwrap_or_else(|e| e.into_inner()) = Some(r.to_string());
        }
        if let Some(s) = &self.ship {
            s.push(who, stream, text);
        }
    }
}

/// How a scheduled run ends: no status at all, or one to post.
enum Sched {
    Silent,
    Post(Done),
}

/// Read only: the slot due at the server's `Date` and that `Date`, when the slot has no live claim;
/// otherwise the `schedule silent exit` reason: `claim lost` (a live claim) or `nothing due` (the slot is closed).
fn free_slot(
    c: &dyn Claims,
    project: &str,
    sch: &crate::schedule::Schedule,
    local_now: i64,
) -> Result<Result<(i64, i64), &'static str>, LedgerError> {
    let tag_of = |slot: i64, n: u8| ledger::tag(project, slot, n).ok_or(LedgerError::Http(0));
    let probe = sch.due(local_now);
    let (mut zero, mut date) = c.lookup(&tag_of(probe, 0)?)?;
    let slot = sch.due(date);
    if slot != probe {
        (zero, date) = c.lookup(&tag_of(slot, 0)?)?;
    }
    let zero = zero.map(|r| r.body);
    let mut one = None;
    if zero
        .as_deref()
        .is_some_and(|b| ledger::stale(Some(b), slot, date))
    {
        let (r, d) = c.lookup(&tag_of(slot, 1)?)?;
        one = r.map(|r| r.body);
        date = d;
    }
    Ok(
        match ledger::decide(zero.as_deref(), one.as_deref(), slot, date) {
            ledger::Attempt::Create(_) => Ok((slot, date)),
            ledger::Attempt::Lost => Err("claim lost"),
            ledger::Attempt::Dead => Err("nothing due"),
        },
    )
}

/// FR-004: a `success` or `failure` posts only when it differs from the latest status of the context and that
/// one is 3600 s old or more. The reason of a skip, or `None` to post.
fn flip_skip(api: &HttpApi, t: &Target, state: &str, now: i64) -> Option<&'static str> {
    let list = api.status(&t.repo, &t.sha).ok()?;
    let last = list.iter().rev().find(|s| s.context == t.context)?;
    if last.state == state {
        return Some("no flip");
    }
    let age = now - crate::util::parse_rfc3339(&last.updated_at)?;
    (age < 3600).then_some("under one hour")
}

/// 011 D5: the scheduled row. Everything before the claim is read only or a pre-claim error that leaves the
/// slot due; the claim is created once the images are pulled and the vault is read.
#[allow(clippy::too_many_arguments)]
fn scheduled_attempt(
    o: &Opts,
    env: Env,
    engine: &Engine,
    ws: &Path,
    creds: &[String],
    keys: &Keys,
    tee: &Arc<Tee>,
    image: &str,
    api: &HttpApi,
) -> Sched {
    let deadline = Instant::now() + image::JOB_DEADLINE;
    let log = Log::new(
        Box::new(std::io::sink()),
        Redactor::new(creds.to_vec()),
        MAX_LOG_BYTES,
    )
    .quiet(true)
    .with_sink(tee.clone());
    let line = |t: &str| log.out("ci", "stdout", t);
    let pre = |word: &str, reason: &str| {
        line(&format!("schedule pre-claim error {word}"));
        Sched::Post(done("error", reason))
    };
    let token = keys.token.clone();
    let clone_end = (Instant::now() + CLONE_LIMIT).min(deadline);
    let dir = match checkout(o, env, engine, ws, &log, image, clone_end) {
        Ok(d) => d,
        Err(d) => return Sched::Post(d),
    };
    let (mut p, mut secrets) = match prepare(&dir, None, true, |n| var(env, n), false, true) {
        Ok(v) => v,
        Err(bad) => {
            // The detail may name a secret: Loki only, never the public status.
            for b in &bad {
                line(b);
            }
            return pre("pipeline", PIPELINE_REFUSED);
        }
    };
    log.add_secrets(secrets.values().cloned().collect());
    let Some(sch) = p.schedule else {
        return pre("pipeline", PIPELINE_REFUSED);
    };
    let dind = match dind_image(env, &p) {
        Ok(i) => i,
        Err(e) => {
            line(&e);
            return pre("pipeline", PIPELINE_REFUSED);
        }
    };
    // The body of a claim carries the run id as 16 hex characters.
    if ledger::parse_body(&ledger::body('r', 0, &o.t.run_id)).is_none() {
        return pre("claim", CLAIM_FAILED);
    }
    let claims = HttpClaims::new(&ledger::base(env), &o.t.repo, &token);
    let local = crate::util::now() as i64;
    let (slot, date) = match free_slot(&claims, &o.t.project, &sch, local) {
        Ok(Ok(v)) => v,
        Ok(Err(why)) => {
            line(&format!("schedule silent exit {why}"));
            return Sched::Silent;
        }
        Err(_) => return pre("claim", CLAIM_FAILED),
    };
    let mut images: Vec<&str> = p.steps.values().map(|s| s.image.as_str()).collect();
    images.sort_unstable();
    images.dedup();
    if images.iter().any(|i| engine.pull(i, PULL_LIMIT).is_err()) {
        return pre("pipeline", "image pull failed");
    }
    let wants = p.vault_pairs();
    if !wants.is_empty() {
        let read = keys.vault.as_ref().ok_or(vault::Reason::Key).and_then(|c| {
            let launch = vault::Launch::Container {
                engine: engine.bin.clone(),
                image: vault::runner_image(env)?,
            };
            vault::read(&launch, c, &wants, VAULT_LIMIT)
        });
        let res = match read {
            Ok(r) => r,
            Err(why) => {
                line(&format!("vault unavailable {why}"));
                return pre("vault", "vault unavailable");
            }
        };
        let declared: usize = p.steps.values().map(|s| s.vault.len()).sum();
        line(&format!(
            "vault read {} of {declared} entries",
            res.values.len()
        ));
        for n in &res.multi {
            line(&format!("vault domain matched {n} items"));
        }
        let mut vals = BTreeMap::new();
        for v in p.steps.values().flat_map(|s| &s.vault) {
            if let Some(x) = res.values.get(&(v.domain.clone(), v.field.clone())) {
                vals.insert(v.env.clone(), x.clone());
            }
        }
        log.add_secrets(vals.values().cloned().collect());
        // The Actions runner masks these in its own log.
        for m in vals.values().flat_map(|v| vault::mask_lines(v)) {
            println!("{m}");
        }
        secrets.extend(vals);
    }
    let held: Vec<String> = secrets.values().cloned().collect();
    if p.results_clash(&held) {
        return pre("pipeline", PIPELINE_REFUSED);
    }
    let slot_of = Slot {
        project: &o.t.project,
        slot,
        sha: &o.t.sha,
        run_id: &o.t.run_id,
    };
    let (id, tag, days_left) = match ledger::claim(&claims, &slot_of) {
        Ok(Claimed::Won {
            id,
            tag,
            attempt,
            days_left,
        }) => {
            if attempt == 1 {
                line("claim stale break");
            }
            line(&format!(
                "claim created slot {} attempt {attempt}",
                crate::schedule::stamp(slot)
            ));
            (id, tag, days_left)
        }
        Ok(Claimed::Lost) => {
            line("claim exists");
            line("schedule silent exit claim lost");
            return Sched::Silent;
        }
        Err(_) => return pre("claim", CLAIM_FAILED),
    };
    if let Some(d) = days_left.filter(|d| *d <= 14) {
        line(&format!("schedule token expires in {d} days"));
    }
    for s in p.steps.values_mut() {
        s.dark = true;
        s.secrets.extend(s.vault.iter().map(|v| v.env.clone()));
    }
    let run = run_env(
        &o.t.run_id,
        &o.t.sha,
        o.prev.as_deref(),
        &o.branch,
        "schedule",
    );
    let end = (Instant::now() + schedule_cap(env)).min(deadline);
    let out = run_pipeline(
        engine,
        &o.t.run_id,
        &dir,
        &p,
        run,
        secrets,
        &log,
        &dind,
        end,
    );
    let passed = out.as_ref().is_ok_and(Outcome::ok);
    let (state, reason) = outcome(out, "failure");
    if ledger::finish(&claims, id, passed, date, &o.t.run_id) {
        line(if passed {
            "claim passed"
        } else {
            "claim failed"
        });
    } else {
        line("claim finish failed");
    }
    match ledger::sweep(&claims, &o.t.project, &tag) {
        Ok(0) => {}
        Ok(swept) => line(&format!("claim swept {swept}")),
        Err(_) => line("claim sweep failed"),
    }
    let last = tee.last.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let reason = last.filter(|_| state == "success").unwrap_or(reason);
    if state != "error" {
        if let Some(why) = flip_skip(api, &o.t, state, date) {
            line(&format!("schedule status skipped {why}"));
            return Sched::Silent;
        }
    }
    Sched::Post(Done {
        state,
        reason,
        secrets: held,
    })
}

/// The state and reason a finished run is posted with; `fail` is the state of a failed step.
fn outcome(out: Result<Outcome, String>, fail: &'static str) -> (&'static str, String) {
    match out {
        Err(e) => ("error", format!("runner fault: {e}")),
        // 125 and a failed spawn are the engine's own failure (FR-017); 126 and 127 are the step's.
        Ok(Outcome {
            failed: Some((n, r)),
            ..
        }) if r == "exit code 125" || r.starts_with(SPAWN_FAIL) => {
            ("error", format!("step {n} could not start: {r}"))
        }
        Ok(Outcome {
            failed: Some((n, r)),
            ..
        }) => (fail, format!("step {n} failed: {r}")),
        Ok(Outcome {
            timed_out: true, ..
        }) => (fail, "run timed out".to_string()),
        Ok(_) => ("success", "all steps passed".to_string()),
    }
}

pub(crate) fn remove_ws(engine: &Engine, image: &str, ws: &Path) {
    if std::fs::remove_dir_all(ws).is_ok() {
        return;
    }
    // Files a step created as root: remove them as root, in a container.
    if let (Some(parent), Some(name)) = (ws.parent(), ws.file_name().and_then(|n| n.to_str())) {
        let _ = engine.remove_dir(image, parent, name);
    }
    let _ = std::fs::remove_dir_all(ws);
}

/// The docker-in-docker image, only when a step needs it.
pub(crate) fn dind_image(env: Env, p: &Pipeline) -> Result<String, String> {
    if p.needs_docker() {
        require_pinned(env, "FACTORY_CI_DIND_IMAGE")
    } else {
        Ok(String::new())
    }
}

/// Where the runner puts what it creates: `RUNNER_TEMP`, else the system temp directory.
pub(crate) fn temp_base(env: Env) -> PathBuf {
    var(env, "RUNNER_TEMP").map_or_else(std::env::temp_dir, PathBuf::from)
}

fn workspace(o: &Opts, env: Env) -> PathBuf {
    let base = temp_base(env);
    base.join(format!("fci-job-{}-{}", o.t.run_id, random_id()))
}

/// The names file content (the two Docker Hub names for a passing image row on `main`, else empty) or the
/// reason it is refused.
/// Every pre-container check of a real run happens here; no step container starts.
fn secret_names(
    o: &Opts,
    env: Env,
    engine: &Engine,
    ws: &Path,
    image: &str,
) -> Result<String, String> {
    let token = var(env, "FACTORY_CI_TOKEN").unwrap_or_default();
    let log = Log::new(
        Box::new(std::io::sink()),
        Redactor::new([token]),
        MAX_LOG_BYTES,
    )
    .quiet(true);
    let end = Instant::now() + CLONE_LIMIT;
    let dir = checkout(o, env, engine, ws, &log, image, end).map_err(|d| d.reason)?;
    let sched = is_scheduled(o);
    let p = load_pipeline(&dir, None, sched).map_err(|v| v.join(". "))?;
    if sched {
        if p.schedule.is_none() {
            return Err(PIPELINE_REFUSED.to_string());
        }
    } else if !p.secret_names().is_empty() {
        return Err(NO_JOB_SECRETS.to_string());
    }
    let bad = p.docker_problems(o.allow_docker);
    if !bad.is_empty() {
        return Err(bad.join(". "));
    }
    dind_image(env, &p)?;
    if sched {
        // 011 FR-066: the vault keys when a marked step reads the vault, the marked steps' secrets.
        let mut names = Vec::new();
        if !p.vault_pairs().is_empty() {
            names.extend(store::VAULT_KEYS.iter().map(|k| k.to_string()));
        }
        names.extend(p.scheduled_secret_names());
        return Ok(names.iter().map(|n| format!("{n}\n")).collect());
    }
    let publishes = image::publishes(&o.t.project, &o.branch) && o.allow_docker;
    let clean = publishes && image::check(&dir, false).is_empty();
    Ok(if clean {
        format!("{}\n{}\n", image::USERNAME_NAME, image::TOKEN_NAME)
    } else {
        String::new()
    })
}

/// Prepare mode: writes the names file, or one reason line to the reason file. Prints nothing,
/// ships nothing, posts nothing. 0 on success, 1 otherwise.
fn prepare_job(
    o: &Opts,
    env: Env,
    image: Result<String, String>,
    names: &Path,
    reason: &Path,
) -> i32 {
    let engine =
        Engine::new(&var(env, "FACTORY_CI_ENGINE").unwrap_or_else(|| "docker".to_string()));
    let ws = workspace(o, env);
    let res = image.and_then(|image| {
        let res = std::fs::create_dir_all(&ws)
            .map_err(|e| format!("cannot create the workspace: {e}"))
            .and_then(|()| {
                // A panic must still leave a reason.
                catch_unwind(AssertUnwindSafe(|| {
                    secret_names(o, env, &engine, &ws, &image)
                }))
                .unwrap_or_else(|_| Err("internal error".to_string()))
            });
        engine.cleanup_run(&o.t.run_id);
        remove_ws(&engine, &image, &ws);
        res
    });
    match res.and_then(|text| {
        std::fs::write(names, text).map_err(|e| format!("cannot write the names file: {e}"))
    }) {
        Ok(()) => 0,
        Err(why) => {
            let why = text::sanitize(&Redactor::new(token_values(env)).apply(&why), 200);
            let _ = std::fs::write(reason, format!("{why}\n"));
            1
        }
    }
}

/// `rust-ci-runner job`: clone, run, post the final status. 0 when the status was delivered,
/// whatever its state; 1 when it was not or the flags are wrong.
pub fn job(args: &[String], env: Env) -> i32 {
    let o = match opts(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("{e}");
            return 1;
        }
    };
    let image = require_pinned(env, "FACTORY_CI_CLONE_IMAGE");
    if let Some((names, reason)) = &o.prepare {
        return prepare_job(&o, env, image, names, reason);
    }
    // The vault keys are taken once and removed before any thread or child exists; a push row never reads
    // them. FACTORY_CI_TOKEN is not removed: the status API and the clone read it too.
    let keys = is_scheduled(&o).then(|| intake(env));
    #[allow(clippy::type_complexity)]
    let setup = || -> Result<(Opts, HttpApi, Vec<String>, Option<LogConfig>, String), String> {
        let mut o = o;
        let image = image?;
        // A scheduled row is always private: its log goes to the store only.
        o.quiet |= keys.is_some();
        let cfg = log_config(env, o.quiet)?;
        // With a log store the step output goes there only (FR-030).
        o.quiet |= cfg.is_some();
        if keys.is_some() {
            o.t.context = projects::schedule_context(&o.t.project);
        }
        let api = api(env)?;
        let creds = token_values(env)
            .into_iter()
            .chain(keys.iter().flat_map(|k| k.values.clone()))
            .collect();
        Ok((o, api, creds, cfg, image))
    };
    let (o, api, creds, cfg, image) = match setup() {
        Ok(v) => v,
        Err(e) => {
            eprintln!("{e}");
            return 1;
        }
    };
    let shipper = cfg.map(|c| {
        let labels = Labels {
            repo: o.t.repo.clone(),
            project: o.t.project.clone(),
        };
        let meta = Meta {
            run_id: o.t.run_id.clone(),
            sha: o.t.sha.clone(),
            branch: o.branch.clone(),
        };
        Shipper::start(c, labels, meta)
    });
    let tee = Arc::new(Tee {
        ship: shipper.clone(),
        last: Mutex::default(),
    });
    let engine =
        Engine::new(&var(env, "FACTORY_CI_ENGINE").unwrap_or_else(|| "docker".to_string()));
    let ws = workspace(&o, env);
    let res = match std::fs::create_dir_all(&ws) {
        Err(e) => Sched::Post(done("error", format!("cannot create the workspace: {e}"))),
        // A panic must not leave the item without a final status.
        Ok(()) => catch_unwind(AssertUnwindSafe(|| match &keys {
            Some(k) => scheduled_attempt(&o, env, &engine, &ws, &creds, k, &tee, &image, &api),
            None => Sched::Post(attempt(
                &o, env, &engine, &ws, &creds, &shipper, &image, &api,
            )),
        }))
        .unwrap_or_else(|_| Sched::Post(done("error", "internal error"))),
    };
    engine.cleanup_run(&o.t.run_id);
    remove_ws(&engine, &image, &ws);
    let delivered = shipper.is_none_or(|s| s.finish(FLUSH_WINDOW));
    let Sched::Post(res) = res else {
        return 0;
    };
    post(
        env,
        &api,
        &o.t,
        res.state,
        &res.reason,
        creds.into_iter().chain(res.secrets).collect(),
        delivered,
    )
}
