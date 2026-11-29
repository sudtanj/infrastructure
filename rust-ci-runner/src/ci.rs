//! `rust-ci-runner ci`: the whole manual CI job (FR-006 to FR-024). Checks the target against the
//! watch list, reads four settings from Bitwarden, probes the log store, checks the repo identity,
//! fetches one branch with `git`, refuses docker steps and runs the pipeline. Output is a closed set
//! of lines (`Log` in public mode); every detail goes to the log store only.

use crate::engine::{run_capped, Engine};
use crate::github::HttpApi;
use crate::image;
use crate::job::{
    dind_image, load_pipeline, pipeline_deadline, project_dir, remove_ws, run_env, run_pipeline,
    with_shipper, MAX_LOG_BYTES,
};
use crate::log::{Log, LOG_STORE_HINT};
use crate::pipeline::valid_name;
use crate::projects::folder_name_ok;
use crate::protection;
use crate::redact::Redactor;
use crate::ship::{self, Labels, LogConfig, Meta, Shipper, FLUSH_WINDOW};
use crate::store::{self, Held, NamedError, StoreError};
use crate::util::{base64, random_id};
use crate::vault;
use crate::watch;
use std::collections::BTreeMap;
use std::io::Write;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Time limits of the outside calls; each is per attempt where the call is retried.
#[derive(Clone)]
pub struct Limits {
    pub bws: Duration,
    pub probe: Duration,
    pub fetch: Duration,
    pub identity: Duration,
}

/// What `run` talks to. Production values come from `Seams::production`; tests point them at stubs.
pub struct Seams {
    pub bws: String,
    /// 011: the `bw-list` script a manual `--step` run calls directly.
    pub bw_list: String,
    pub engine: String,
    pub git: String,
    /// Where `<owner>/<name>.git` is fetched from.
    pub clone_base: String,
    /// The value of `GIT_ALLOW_PROTOCOL`.
    pub protocol: String,
    /// Where `GET /repos/<repo>` goes.
    pub api_base: String,
    pub limits: Limits,
    /// Delete the checkout directory after the run. Tests that read the checkout afterwards turn it off.
    pub remove_work: bool,
}

impl Seams {
    /// The secret store client and its per-call limit, for `export.rs`, which holds no vendor word.
    pub(crate) fn store(&self) -> (&str, Duration) {
        (&self.bws, self.limits.bws)
    }

    /// Fixed values: nothing in the environment can point the runner at another `bws` or engine.
    pub fn production() -> Seams {
        Seams {
            bws: "/usr/local/bin/bws".to_string(),
            bw_list: "/usr/local/bin/bw-list".to_string(),
            engine: "docker".to_string(),
            git: "git".to_string(),
            clone_base: "https://github.com".to_string(),
            protocol: "https".to_string(),
            api_base: "https://api.github.com".to_string(),
            remove_work: true,
            limits: Limits {
                bws: Duration::from_secs(60),
                probe: Duration::from_secs(15),
                fetch: Duration::from_secs(300),
                identity: Duration::from_secs(15),
            },
        }
    }
}

struct Args {
    /// A development list file; without it the list comes from the secret store.
    repos: Option<String>,
    /// `--repo`, or the repo of entry `entry` once `job` has resolved it.
    repo: String,
    /// `--entry`: the 1-based position in the list, 0 with `--repo`.
    entry: usize,
    git_ref: String,
    project: String,
    work: String,
    allow_docker: bool,
    /// The repository id, the secret allowlist, the allowlisted store rows and whether the ref may
    /// hold secrets: filled by `job` from the watch entry and the store, empty after `parse_args`.
    id: u64,
    allowed: Vec<String>,
    held: Held,
    ref_may_hold_secrets: bool,
    /// `--step NAME`: run one marked step (011 D9); `None` for no flag or an empty value.
    step: Option<String>,
    /// The entry's `accept_unprotected_main = true`, filled by `job`.
    accept_unprotected: bool,
}

/// A branch name the runner passes to `git fetch`: 1 to 200 characters of `[A-Za-z0-9._/-]`, no leading `-`, no `..`.
fn ref_ok(git_ref: &str) -> bool {
    (1..=200).contains(&git_ref.len())
        && !git_ref.starts_with('-')
        && !git_ref.contains("..")
        && git_ref
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'/' | b'-'))
}

/// The path must equal its canonical form: the runner builds every mount path under it unchanged.
pub(crate) fn work_ok(work: &str) -> bool {
    work.starts_with('/')
        && !work.contains(':')
        && std::fs::metadata(work).is_ok_and(|m| m.is_dir())
        && std::fs::canonicalize(work).is_ok_and(|c| c.to_str() == Some(work))
}

/// Strict: no unknown flag, no repeated flag, no value that starts with `--`, no stray word.
fn parse_args(args: &[String]) -> Option<Args> {
    let (mut repos, mut repo, mut entry) = (None, None, None);
    let (mut git_ref, mut project, mut work) = (None, None, None);
    let mut step = None;
    let mut allow_docker = false;
    let mut it = args.iter();
    while let Some(flag) = it.next() {
        if flag == "--allow-docker" {
            if std::mem::replace(&mut allow_docker, true) {
                return None;
            }
            continue;
        }
        let slot = match flag.as_str() {
            "--repos" => &mut repos,
            "--repo" => &mut repo,
            "--entry" => &mut entry,
            "--ref" => &mut git_ref,
            "--project" => &mut project,
            "--work" => &mut work,
            "--step" => &mut step,
            _ => return None,
        };
        let v = it.next().filter(|v| !v.starts_with("--"))?;
        if slot.replace(v.clone()).is_some() {
            return None;
        }
    }
    let (git_ref, work): (String, String) = (git_ref?, work?);
    // Exactly one of `--repo` and `--entry`; an entry is digits only, no leading zero, 1 to 100.
    let (repo, entry) = match (repo, entry) {
        (Some(r), None) => (r, 0),
        (None, Some(n)) if !n.starts_with('0') && n.bytes().all(|b| b.is_ascii_digit()) => (
            String::new(),
            n.parse::<usize>().ok().filter(|n| (1..=100).contains(n))?,
        ),
        _ => return None,
    };
    let step = match step {
        Some(s) if s.is_empty() => None,
        Some(s) if valid_name(&s) => Some(s),
        Some(_) => return None,
        None => None,
    };
    let project = project.unwrap_or_else(|| ".".to_string());
    if !(ref_ok(&git_ref) && work_ok(&work) && (project == "." || folder_name_ok(&project))) {
        return None;
    }
    Some(Args {
        repos,
        repo,
        entry,
        git_ref,
        project,
        work,
        allow_docker,
        id: 0,
        allowed: Vec::new(),
        held: Held::default(),
        ref_may_hold_secrets: false,
        step,
        accept_unprotected: false,
    })
}

/// A writer both logs share: the first log has no redactor yet, the second has no sink yet.
#[derive(Clone)]
pub(crate) struct Shared(pub(crate) Arc<Mutex<Box<dyn Write + Send>>>);

impl Write for Shared {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).write(b)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).flush()
    }
}

pub(crate) struct Streams {
    pub(crate) out: Shared,
    pub(crate) err: Shared,
}

impl Streams {
    pub(crate) fn log(&self, red: Redactor, shipper: &Option<Arc<Shipper>>) -> Log {
        let log = Log::new(Box::new(self.out.clone()), red, MAX_LOG_BYTES)
            .public_events(true)
            .with_err(Box::new(self.err.clone()));
        with_shipper(log, shipper)
    }
}

/// Runs the job and returns the exit code: 0 only when the pipeline passed and every log line was
/// delivered, 1 for anything else. `token` is the Bitwarden access token; `args` follow `ci`.
pub fn run(
    args: &[String],
    token: &str,
    env: &dyn Fn(&str) -> Option<String>,
    seams: &Seams,
    out: Box<dyn Write + Send>,
    err: Box<dyn Write + Send>,
) -> i32 {
    let streams = Streams {
        out: Shared(Arc::new(Mutex::new(out))),
        err: Shared(Arc::new(Mutex::new(err))),
    };
    match catch_unwind(AssertUnwindSafe(|| job(args, token, env, seams, &streams))) {
        Ok(code) => code,
        Err(_) => {
            streams
                .log(Redactor::new([]), &None)
                .fault("internal error");
            1
        }
    }
}

fn job(
    args: &[String],
    token: &str,
    env: &dyn Fn(&str) -> Option<String>,
    s: &Seams,
    w: &Streams,
) -> i32 {
    let early = w.log(Redactor::new([]), &None);
    let fail = |text: &str| -> i32 {
        early.fault(text);
        1
    };
    let Some(mut a) = parse_args(args) else {
        return fail("bad arguments");
    };
    // Without a token nothing can be read, listed or not: the smoke test relies on this line.
    if token.is_empty() {
        return fail("repository or ref not in the watch list");
    }
    let server = env("FACTORY_CI_BWS_SERVER_URL").filter(|v| !v.is_empty());
    let project = env("FACTORY_CI_BWS_PROJECT").filter(|v| !v.is_empty());
    let fetch = || {
        store::fetch_json(
            &s.bws,
            token,
            server.as_deref(),
            s.limits.bws,
            project.as_deref(),
        )
    };
    // One `bws` call per run: it brings the four runner values and, from the store source, the list.
    let mut json = None;
    let list = match a.repos.as_deref() {
        Some(path) => watch::read_lenient(Path::new(path)).ok(),
        None => {
            let j = match fetch() {
                Ok(j) => j,
                Err(e) => return fail(&e.to_string()),
            };
            // Not an array: the store answered, but not like a store (same as `parse_list_with` before).
            if serde_json::from_str::<Vec<serde_json::Value>>(&j).is_err() {
                return fail(&StoreError::Unreachable.to_string());
            }
            let owner = env("GITHUB_REPOSITORY_OWNER").unwrap_or_default();
            let list = store::watch_text(&j)
                .ok()
                .and_then(|text| watch::parse_lenient(&text).ok())
                .and_then(|l| watch::keep_owner(l, &owner).ok());
            json = Some(j);
            match list {
                Some(l) => Some(l),
                None => return fail("watch list unusable"),
            }
        }
    };
    let listed = list
        .as_ref()
        .and_then(|l| {
            l.entries.iter().find(|e| {
                (if a.entry > 0 {
                    e.number == a.entry
                } else {
                    e.repo == a.repo
                }) && e.id.is_some()
                    && e.matches_branch(&a.git_ref)
                    && (!a.allow_docker || e.allow_docker)
            })
        })
        .cloned();
    let Some(entry) = listed else {
        // One bad entry never takes the others down; the caller asked for this one, so name it.
        let head = format!("entry {}:", a.entry);
        if a.entry > 0 && list.is_some_and(|l| l.problems.iter().any(|p| p.starts_with(&head))) {
            return fail(&format!("{head} unusable"));
        }
        return fail("repository or ref not in the watch list");
    };
    a.id = entry.id.unwrap_or_default(); // `listed` only holds entries with an id
                                         // 011 D9, I15: the runner is the one place that refuses every ref but `main` and a literal `secret_branches`.
    if a.step.is_some() && !(a.git_ref == "main" && entry.store_allowed("main", true)) {
        return fail("step not allowed");
    }
    a.accept_unprotected = entry.accept_unprotected_main == Some(true);
    a.ref_may_hold_secrets = entry.secrets_allowed_on(&a.git_ref);
    a.repo = entry.repo;
    a.allowed = entry.secrets;
    // A ref that may not hold secrets keeps no step-secret row from the answer.
    // The Docker Hub names are for the tick's publish step only: a manual run never fetches them.
    let hub = [image::TOKEN_NAME, image::USERNAME_NAME];
    let may = a.ref_may_hold_secrets;
    let mut keep: Vec<String> = a
        .allowed
        .iter()
        .filter(|n| may && !hub.contains(&n.as_str()))
        .cloned()
        .collect();
    // 011 FR-044: a `--step` run past the gate above may read the five vault rows of its own repo.
    if a.step.is_some() {
        keep.extend(store::VAULT_KEYS.iter().map(|k| format!("{}/{k}", a.repo)));
    }
    let fetched = match json
        .map_or_else(fetch, Ok)
        .and_then(|j| store::parse_list_with(&j, &keep))
    {
        Ok(v) => v,
        Err(e) => return fail(&e.to_string()),
    };
    let sec = fetched.secrets;
    a.held = fetched.held;
    let settings = |k: &str| -> Option<String> {
        match k {
            "FACTORY_CI_LOG_URL" => Some(sec.log_url.clone()),
            "FACTORY_CI_LOG_USER" => Some(sec.log_user.clone()),
            "FACTORY_CI_LOG_TOKEN" => Some(sec.log_token.clone()),
            _ => None,
        }
    };
    let Ok(Some(cfg)) = LogConfig::from_env(&settings) else {
        return fail(LOG_STORE_HINT);
    };
    let run_id = env("GITHUB_RUN_ID")
        .filter(|v| valid_name(v))
        .unwrap_or_else(random_id);
    let probed = ship::probe(&cfg, &run_id, s.limits.probe);
    let (Ok(code) | Err(code)) = probed;
    early.event("runner", &format!("log store answered HTTP {code:03}"));
    if probed.is_err() {
        return fail(if code == 401 || code == 403 {
            LOG_STORE_HINT
        } else {
            "log store check failed"
        });
    }
    let labels = Labels {
        repo: a.repo.clone(),
        project: a.project.clone(),
    };
    let meta = Meta {
        run_id: run_id.clone(),
        sha: String::new(),
        branch: a.git_ref.clone(),
    };
    let shipper = Shipper::start(cfg, labels, meta);
    let red = Redactor::new([
        token.to_string(),
        sec.token.clone(),
        sec.log_url.clone(),
        sec.log_user.clone(),
        sec.log_token.clone(),
    ]);
    let log = w.log(red, &Some(shipper.clone()));
    let passed = steps(&a, &sec.token, &run_id, env, s, &log, w);
    let delivered = shipper.finish(FLUSH_WINDOW);
    if passed && !delivered {
        log.event("runner", "log lines were dropped");
    }
    i32::from(!(passed && delivered))
}

/// Engine check, identity check, fetch, pipeline. Faults print their fixed line; the detail goes
/// to the log store as step `ci`. True when the pipeline passed.
fn steps(
    a: &Args,
    token: &str,
    run_id: &str,
    env: &dyn Fn(&str) -> Option<String>,
    s: &Seams,
    log: &Log,
    w: &Streams,
) -> bool {
    let detail = |text: &str| log.out("ci", "stderr", text);
    let engine = Engine::new(&s.engine);
    if let Err(e) = engine.capture(&["version".to_string()], &[], Duration::from_secs(60), None) {
        detail(&e);
        log.fault("cannot reach the container engine");
        return false;
    }
    let private = match repo_info(&a.repo, a.id, token, s) {
        Ok((_, private)) => private,
        Err(e) => {
            detail(&format!("identity check: {e}"));
            log.fault("repository identity check failed");
            return false;
        }
    };
    if a.step.is_some() {
        // The rest of the gate is in `job` (ref, literal `secret_branches`) and below (the marked step).
        if !private {
            log.fault("step not allowed");
            return false;
        }
        if a.accept_unprotected {
            log.out("ci", "stdout", "main unprotected accepted");
        } else if !protection::main_protected(&HttpApi::new(&s.api_base, token), &a.repo) {
            log.fault("main not protected");
            return false;
        }
    }
    let (src, sha) = match fetch_ref(&a.repo, &a.git_ref, run_id, &a.work, token, s) {
        Ok(v) => v,
        Err(e) => {
            detail(&e);
            log.fault("clone failed");
            return false;
        }
    };
    log.out("ci", "stdout", &format!("checked out {sha}"));
    let (passed, image) = run_checkout(a, &src, &sha, run_id, env, &engine, (log, w, s));
    if s.remove_work {
        // Steps run as root, so what they wrote needs root to go: remove it through the container.
        if let Some(root) = src.parent() {
            remove_ws(&engine, image.as_deref().unwrap_or(""), root);
        }
    }
    passed
}

/// Pipeline checks and the run, on a checkout. Returns whether it passed and a step image that can
/// remove the directory. Faults print their fixed line; the detail goes to the log store.
fn run_checkout(
    a: &Args,
    src: &Path,
    sha: &str,
    run_id: &str,
    env: &dyn Fn(&str) -> Option<String>,
    engine: &Engine,
    (log, w, s): (&Log, &Streams, &Seams),
) -> (bool, Option<String>) {
    let detail = |text: &str| log.out("ci", "stderr", text);
    let loaded = project_dir(src, &a.project).and_then(|dir| {
        load_pipeline(&dir, a.step.as_deref(), a.step.is_some())
            .map(|p| (dir, p))
            .map_err(|bad| bad.join("\n"))
    });
    let (dir, mut p) = match loaded {
        Ok(v) => v,
        // An unmarked or unknown name is refused before any vault call.
        Err(e) if a.step.is_some() && e == crate::pipeline::NO_SUCH_STEP => {
            log.fault("step not allowed");
            return (false, None);
        }
        Err(e) => {
            detail(&e);
            log.fault("pipeline file refused");
            return (false, None);
        }
    };
    if a.step.is_some() {
        log.out("ci", "stdout", "manual run");
    }
    let image = p.steps.values().next().map(|st| st.image.clone());
    let mut bad = p.docker_problems(a.allow_docker);
    bad.extend(p.docker_secret_problems());
    let dind = match dind_image(env, &p) {
        Ok(dind) if bad.is_empty() => dind,
        dind => {
            detail(
                &bad.into_iter()
                    .chain(dind.err())
                    .collect::<Vec<_>>()
                    .join(". "),
            );
            log.fault("docker steps are refused");
            return (false, image);
        }
    };
    let unlisted = p.unlisted(&a.allowed);
    if !unlisted.is_empty() {
        for (step, name) in unlisted {
            detail(&format!(
                "step {step} requests secret {name}, which the watch entry does not allow"
            ));
        }
        log.fault("step secret not allowed");
        return (false, image);
    }
    let names = p.secret_names();
    let mut secrets = if names.is_empty() {
        BTreeMap::new()
    } else if !a.ref_may_hold_secrets {
        detail("secrets need secret_branches in the watch entry, and the ref must match it");
        log.fault("repository or ref not in the watch list");
        return (false, image);
    } else {
        match a.held.take(&names) {
            Ok(held) => held.0,
            Err(e) => {
                detail(&match e {
                    NamedError::Count { index, found } => {
                        format!("secret {}: expected 1, found {found}", names[index])
                    }
                    NamedError::Unusable { index } => {
                        format!("secret {}: unusable value", names[index])
                    }
                });
                log.fault("step secret unavailable");
                return (false, image);
            }
        }
    };
    if a.step.is_some() {
        if !p.vault_pairs().is_empty() {
            match manual_vault(a, &p, s, &log) {
                Ok((vals, multi, declared)) => {
                    log.out(
                        "ci",
                        "stdout",
                        &format!("vault read {} of {declared} entries", vals.len()),
                    );
                    for n in multi {
                        log.out("ci", "stdout", &format!("vault domain matched {n} items"));
                    }
                    log.add_secrets(vals.values().cloned().collect());
                    // The Actions runner masks these in its own log.
                    let mut out = w.out.clone();
                    for m in vals.values().flat_map(|v| vault::mask_lines(v)) {
                        let _ = writeln!(out, "{m}");
                    }
                    secrets.extend(vals);
                }
                Err(why) => {
                    detail(&format!("vault unavailable {why}"));
                    log.fault("vault unavailable");
                    return (false, image);
                }
            }
        }
        if p.results_clash(&secrets.values().cloned().collect::<Vec<_>>()) {
            log.fault("pipeline file refused");
            return (false, image);
        }
        // Output stays dark but for declared results; the vault names ride the step-secret route.
        for st in p.steps.values_mut() {
            st.dark = true;
            st.secrets.extend(st.vault.iter().map(|v| v.env.clone()));
        }
    }
    log.add_secrets(secrets.values().cloned().collect());
    let mut step_env = run_env(run_id, sha, None, &a.git_ref, "manual");
    // The checkout belongs to the runner's user, not to root in the step: let git use it.
    let safe = [
        ("GIT_CONFIG_COUNT", "1"),
        ("GIT_CONFIG_KEY_0", "safe.directory"),
        ("GIT_CONFIG_VALUE_0", "/workspace"),
    ];
    step_env.extend(safe.map(|(k, v)| (k.to_string(), v.to_string())));
    let end = pipeline_deadline();
    let out = run_pipeline(engine, run_id, &dir, &p, step_env, secrets, log, &dind, end);
    engine.cleanup_run(run_id);
    let passed = match out {
        Ok(o) => {
            log.event(
                "runner",
                if o.ok() {
                    "pipeline passed"
                } else {
                    "pipeline failed"
                },
            );
            o.ok()
        }
        Err(e) => {
            detail(&e);
            log.fault("runner fault");
            false
        }
    };
    (passed, image)
}

/// 011 D3, manual path: the five vault values from the store call of this run, `bw-list` called directly.
/// Returns env name to value, the counts of domains that matched several items, and the declared entries.
#[allow(clippy::type_complexity)]
fn manual_vault(
    a: &Args,
    p: &crate::pipeline::Pipeline,
    s: &Seams,
    log: &Log,
) -> Result<(BTreeMap<String, String>, Vec<usize>, usize), vault::Reason> {
    let name = |k: &str| format!("{}/{k}", a.repo);
    let keys: Vec<String> = store::VAULT_KEYS.iter().map(|k| name(k)).collect();
    let held = a.held.take(&keys).map_err(|_| vault::Reason::Key)?.0;
    let get = |k: &str| held.get(&name(k)).cloned().ok_or(vault::Reason::Key);
    let creds = vault::Creds {
        client_id: get(store::VAULT_CLIENTID)?,
        client_secret: get(store::VAULT_CLIENTSECRET)?,
        password: get(store::VAULT_PASSWORD)?,
        org: get(store::VAULT_ORGID)?,
        collection: get(store::VAULT_COLLECTIONID)?,
    };
    log.add_secrets(vec![
        creds.client_id.clone(),
        creds.client_secret.clone(),
        creds.password.clone(),
        creds.org.clone(),
        creds.collection.clone(),
    ]);
    let launch = vault::Launch::Direct {
        script: s.bw_list.clone(),
    };
    let res = vault::read(&launch, &creds, &p.vault_pairs(), Duration::from_secs(60))?;
    let mut vals = BTreeMap::new();
    for v in p.steps.values().flat_map(|st| &st.vault) {
        if let Some(x) = res.values.get(&(v.domain.clone(), v.field.clone())) {
            vals.insert(v.env.clone(), x.clone());
        }
    }
    let declared = p.steps.values().map(|st| st.vault.len()).sum();
    Ok((vals, res.multi, declared))
}

/// `GET <api>/repos/<repo>`: the numeric id must be the one in the watch entry. Returns the default branch as the
/// API gave it, if any, unchecked. Errors are fixed text.
pub(crate) fn check_id(
    repo: &str,
    want: u64,
    token: &str,
    s: &Seams,
) -> Result<Option<String>, String> {
    repo_info(repo, want, token, s).map(|(branch, _)| branch)
}

/// `check_id` and the repo's `private` flag (011 D9: a manual step run is for private repos only).
fn repo_info(
    repo: &str,
    want: u64,
    token: &str,
    s: &Seams,
) -> Result<(Option<String>, bool), String> {
    let agent = ureq::AgentBuilder::new()
        .timeout(s.limits.identity)
        .redirects(0)
        .build();
    let res = agent
        .get(&format!(
            "{}/repos/{}",
            s.api_base.trim_end_matches('/'),
            repo
        ))
        .set("Authorization", &format!("Bearer {token}"))
        .set("Accept", "application/vnd.github+json")
        .call();
    let body = match res {
        Ok(r) => r
            .into_string()
            .map_err(|_| "unreadable answer".to_string())?,
        Err(ureq::Error::Status(c, _)) => return Err(format!("HTTP {c}")),
        Err(_) => return Err("no answer".to_string()),
    };
    let json = serde_json::from_str::<serde_json::Value>(&body).ok();
    if json.as_ref().and_then(|v| v["id"].as_u64()) != Some(want) {
        return Err("id differs from the watch entry".to_string());
    }
    let private = json
        .as_ref()
        .is_some_and(|v| v["private"].as_bool() == Some(true));
    Ok((
        json.and_then(|v| v["default_branch"].as_str().map(String::from)),
        private,
    ))
}

/// `check_id`, and the default branch must be ref-shaped: the export fetches it. `ci` takes its ref from the
/// caller and uses `check_id` alone.
pub(crate) fn identity(repo: &str, want: u64, token: &str, s: &Seams) -> Result<String, String> {
    check_id(repo, want, token, s)?
        .filter(|b| ref_ok(b))
        .ok_or_else(|| "default branch unusable".to_string())
}

/// A git child: cleared environment plus the allowlist. The clone header goes to the fetch only.
fn git(s: &Seams, header: Option<&str>) -> Command {
    let mut c = Command::new(&s.git);
    c.env_clear()
        .env("HOME", "/tmp")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_SYSTEM", "/dev/null")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_ALLOW_PROTOCOL", &s.protocol);
    if let Ok(path) = std::env::var("PATH") {
        c.env("PATH", path);
    }
    if let Some(h) = header {
        c.env("GIT_CONFIG_COUNT", "1")
            .env("GIT_CONFIG_KEY_0", "http.https://github.com/.extraHeader")
            .env("GIT_CONFIG_VALUE_0", h);
    }
    c
}

/// Runs git and returns its stdout. The error is git's stderr, for the log store only.
fn git_run(mut c: Command, args: &[&str], limit: Duration) -> Result<String, String> {
    c.args(args);
    match run_capped(c, limit) {
        Some((true, out, _)) => Ok(out),
        Some((false, _, err)) => Err(err),
        None => Err("git did not finish or could not start".to_string()),
    }
}

/// Fetches `refs/heads/<ref>` (a branch, never a tag) into a new directory under `--work`.
/// Returns the checkout and its full SHA.
pub(crate) fn fetch_ref(
    repo: &str,
    git_ref: &str,
    run_id: &str,
    work: &str,
    token: &str,
    s: &Seams,
) -> Result<(PathBuf, String), String> {
    let dir = format!("{work}/ci-{run_id}-{}/src", random_id());
    let url = format!("{}/{repo}.git", s.clone_base.trim_end_matches('/'));
    let refspec = format!("refs/heads/{git_ref}");
    let header = format!(
        "Authorization: basic {}",
        base64(format!("x-access-token:{token}").as_bytes())
    );
    let lim = s.limits.fetch;
    git_run(git(s, None), &["init", "-q", &dir], lim)?;
    git_run(
        git(s, Some(&header)),
        &[
            "-C",
            &dir,
            "fetch",
            "-q",
            "--depth",
            "1",
            "--no-tags",
            "--",
            &url,
            &refspec,
        ],
        lim,
    )?;
    git_run(
        git(s, None),
        &["-C", &dir, "checkout", "-q", "--detach", "FETCH_HEAD"],
        lim,
    )?;
    let sha = git_run(git(s, None), &["-C", &dir, "rev-parse", "HEAD"], lim)?
        .trim()
        .to_string();
    if !crate::github::is_sha(&sha) {
        return Err("git rev-parse did not print a commit id".to_string());
    }
    Ok((PathBuf::from(dir), sha))
}
