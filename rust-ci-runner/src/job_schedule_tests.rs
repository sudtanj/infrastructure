//! 011 T006 (test-first). The scheduled `job` through `job::job(args, env)` and `job::status`, with a stub
//! engine script (clone, pull, `bw-list`, steps), one `tiny_http` server that plays GitHub (statuses and the
//! claim ledger) and Loki, and a prepare-mode run (`--names-file`). Own process group in `.factory-ci.toml`
//! (T017). FR-003, FR-004, FR-034, FR-035, FR-061, FR-066, FR-067, FR-069, FR-070, FR-072 to FR-074,
//! FR-087 to FR-089; `data-model.md` `Runner keys`, `Scheduled row`; I10, I14. Remove each `#[ignore]` as its
//! test passes.
//!
//! Assumed interface (from plan.md D5, D6 and contracts/factory-ci-toml.md):
//! - A scheduled row is `--prev` equal to `--sha` on `--branch main`.
//! - The six keys arrive as the variables `FACTORY_CI_SCHEDULE_TOKEN` and `FACTORY_CI_VAULT_CLIENTID`,
//!   `_CLIENTSECRET`, `_PASSWORD`, `_ORGID`, `_COLLECTIONID`; `FACTORY_CI_RUNNER_IMAGE` is the pinned image
//!   the tick starts `bw-list` in; the step images are pulled with `<engine> pull <image>`.
//! - Debug-build seams, like `FACTORY_CI_HUB_URL`: `FACTORY_CI_LEDGER_URL` (the ledger host, release builds
//!   use `api.github.com` only) and `FACTORY_CI_SCHEDULE_CAP_SECS` (the 10 minute cap).

use crate::ledger;
use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Arc, Mutex};

const NOW: i64 = 1_795_651_200;
const S0: i64 = NOW - 86_400 + 900;
const SHA: &str = "0123456789abcdef0123456789abcdef01234567";
const PREV: &str = "fedcba9876543210fedcba9876543210fedcba98";
const RUN: &str = "0123456789abcdef";
const PIN: &str = "r/i@sha256:0000000000000000000000000000000000000000000000000000000000000000";
const TOKEN: &str = "tok-JOB-SCHED-1";
const DATE: &str = "Thu, 26 Nov 2026 00:00:00 GMT";
const SCHED: &str = "factory-ci-schedule";
const NOISE: &str = "plain-noise-line";

const K_TOKEN: &str = "ghp_SCHEDULE_canary_0001";
const K_CLIENT: &str = "vault-client-id-canary-02";
const K_SECRET: &str = "vault-client-secret-canary-03";
const K_MASTER: &str = "vault-master-password-canary-04";
const K_ORG: &str = "vault-org-id-canary-05";
const K_COL: &str = "vault-collection-id-canary-06";
const SIX: [(&str, &str); 6] = [
    ("FACTORY_CI_SCHEDULE_TOKEN", K_TOKEN),
    ("FACTORY_CI_VAULT_CLIENTID", K_CLIENT),
    ("FACTORY_CI_VAULT_CLIENTSECRET", K_SECRET),
    ("FACTORY_CI_VAULT_PASSWORD", K_MASTER),
    ("FACTORY_CI_VAULT_ORGID", K_ORG),
    ("FACTORY_CI_VAULT_COLLECTIONID", K_COL),
];
const V_USER: &str = "alice-vault-user";
const V_PASS: &str = "hunter2-vault-pass";
const FIRST_USER: &str = "first-vault-user";

/// A shipped line without the `run=.. sha=.. branch=.. ` prefix every line carries.
fn unprefixed(line: &str) -> String {
    line.splitn(4, ' ').nth(3).unwrap_or(line).to_string()
}

// ---- the fake GitHub, ledger and Loki ----

#[derive(Clone, Debug)]
struct Rq {
    method: String,
    url: String,
    auth: String,
    body: String,
}

struct St {
    reqs: Mutex<Vec<Rq>>,
    rel: Mutex<BTreeMap<String, (u64, String)>>,
    preset: Mutex<Vec<(String, String)>>,
    create_code: AtomicU16,
    /// A body a racing run left at the tag when a forced create answers 422.
    raced: Mutex<Option<String>>,
    list_code: AtomicU16,
    status_get_code: AtomicU16,
    expiry: Mutex<Option<String>>,
    seq: PathBuf,
}

impl St {
    fn mark(&self, what: &str) {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.seq)
            .unwrap();
        writeln!(f, "{what}").unwrap();
    }
}

struct Gh {
    url: String,
    st: Arc<St>,
    server: Arc<tiny_http::Server>,
}

impl Drop for Gh {
    fn drop(&mut self) {
        self.server.unblock();
    }
}

fn gh(seq: PathBuf) -> Gh {
    let server = Arc::new(tiny_http::Server::http("127.0.0.1:0").unwrap());
    let port = server.server_addr().to_ip().unwrap().port();
    let st = Arc::new(St {
        reqs: Mutex::default(),
        rel: Mutex::default(),
        preset: Mutex::default(),
        create_code: AtomicU16::new(0),
        raced: Mutex::default(),
        list_code: AtomicU16::new(0),
        status_get_code: AtomicU16::new(200),
        expiry: Mutex::default(),
        seq,
    });
    let (srv, s) = (server.clone(), st.clone());
    std::thread::spawn(move || {
        let mut next = 500u64;
        for mut rq in srv.incoming_requests() {
            let mut body = String::new();
            let _ = rq.as_reader().read_to_string(&mut body);
            let method = rq.method().to_string();
            let url = rq.url().to_string();
            let auth = rq
                .headers()
                .iter()
                .find(|h| h.field.equiv("Authorization"))
                .map(|h| h.value.to_string())
                .unwrap_or_default();
            s.reqs.lock().unwrap().push(Rq {
                method: method.clone(),
                url: url.clone(),
                auth,
                body: body.clone(),
            });
            let mut extra: Vec<(&str, String)> = vec![("Date", DATE.to_string())];
            let path = url.split('?').next().unwrap_or("").to_string();
            let (code, text) = match (method.as_str(), path.as_str()) {
                (_, p) if p.ends_with("/loki/api/v1/push") => (204, String::new()),
                ("GET", p) if p.contains("/releases/tags/") => {
                    s.mark("lookup");
                    let tag = p.split("/releases/tags/").nth(1).unwrap_or("").to_string();
                    match s.rel.lock().unwrap().get(&tag) {
                        Some((id, b)) => (200, format!("{{\"id\":{id},\"body\":\"{b}\"}}")),
                        None => (404, "{\"message\":\"Not Found\"}".to_string()),
                    }
                }
                ("POST", p) if p.ends_with("/releases") => {
                    s.mark("create");
                    let v: serde_json::Value = serde_json::from_str(&body).unwrap_or_default();
                    let tag = v["tag_name"].as_str().unwrap_or("").to_string();
                    let forced = s.create_code.load(Ordering::SeqCst);
                    let mut rel = s.rel.lock().unwrap();
                    if forced != 0 {
                        if let Some(b) = s.raced.lock().unwrap().take() {
                            rel.insert(tag, (900, b));
                        }
                        (forced, "{}".to_string())
                    } else if rel.contains_key(&tag) {
                        (422, "{\"message\":\"Validation Failed\"}".to_string())
                    } else {
                        next += 1;
                        rel.insert(tag, (next, v["body"].as_str().unwrap_or("").to_string()));
                        if let Some(e) = s.expiry.lock().unwrap().clone() {
                            extra.push(("github-authentication-token-expiration", e));
                        }
                        (201, format!("{{\"id\":{next}}}"))
                    }
                }
                ("PATCH", p) if p.contains("/releases/") => {
                    s.mark("patch");
                    let id: u64 = p.rsplit('/').next().unwrap_or("0").parse().unwrap_or(0);
                    let v: serde_json::Value = serde_json::from_str(&body).unwrap_or_default();
                    for (i, b) in s.rel.lock().unwrap().values_mut() {
                        if *i == id {
                            *b = v["body"].as_str().unwrap_or("").to_string();
                        }
                    }
                    (200, "{}".to_string())
                }
                ("GET", p) if p.contains("/git/matching-refs/") => {
                    let refs: Vec<_> = s
                        .rel
                        .lock()
                        .unwrap()
                        .keys()
                        .map(|t| serde_json::json!({"ref": format!("refs/tags/{t}")}))
                        .collect();
                    match s.list_code.load(Ordering::SeqCst) {
                        0 => (200, serde_json::Value::Array(refs).to_string()),
                        forced => (forced, "{}".to_string()),
                    }
                }
                ("DELETE", _) => (204, String::new()),
                ("POST", p) if p.contains("/statuses/") => {
                    s.mark("status-post");
                    (201, "{}".to_string())
                }
                ("GET", p) if p.contains("/commits/") && p.ends_with("/status") => {
                    let list: Vec<_> = s
                        .preset
                        .lock()
                        .unwrap()
                        .iter()
                        .map(|(c, st)| serde_json::json!({"context": c, "state": st, "updated_at": "2026-11-26T00:00:00Z", "description": "x", "creator": {"login": "ci-bot"}}))
                        .collect();
                    let n = list.len();
                    (
                        s.status_get_code.load(Ordering::SeqCst),
                        serde_json::json!({"total_count": n, "statuses": list}).to_string(),
                    )
                }
                _ => (404, "{}".to_string()),
            };
            let mut resp = tiny_http::Response::from_string(text).with_status_code(code);
            for (k, v) in extra {
                resp = resp.with_header(
                    tiny_http::Header::from_bytes(k.as_bytes(), v.as_bytes()).unwrap(),
                );
            }
            let _ = rq.respond(resp);
        }
    });
    Gh {
        url: format!("http://127.0.0.1:{port}"),
        st,
        server,
    }
}

impl Gh {
    fn reqs(&self) -> Vec<Rq> {
        self.st.reqs.lock().unwrap().clone()
    }

    /// Status posts as `(context, state, description)`.
    fn posts(&self) -> Vec<(String, String, String)> {
        self.reqs()
            .iter()
            .filter(|r| r.method == "POST" && r.url.contains("/statuses/"))
            .map(|r| {
                let v: serde_json::Value = serde_json::from_str(&r.body).unwrap_or_default();
                let g = |k: &str| v[k].as_str().unwrap_or("").to_string();
                (g("context"), g("state"), g("description"))
            })
            .collect()
    }

    fn creates(&self) -> Vec<Rq> {
        self.reqs()
            .into_iter()
            .filter(|r| r.method == "POST" && r.url.ends_with("/releases"))
            .collect()
    }

    fn ledger_calls(&self) -> usize {
        self.reqs()
            .iter()
            .filter(|r| r.url.contains("/releases") || r.url.contains("/git/"))
            .count()
    }

    /// Every Loki line pushed to step `ci`.
    fn ci_lines(&self) -> Vec<String> {
        let mut out = vec![];
        for r in self.reqs() {
            if !r.url.ends_with("/loki/api/v1/push") {
                continue;
            }
            let v: serde_json::Value = serde_json::from_str(&r.body).unwrap();
            for s in v["streams"].as_array().unwrap() {
                if s["stream"]["step"] != "ci" {
                    continue;
                }
                for val in s["values"].as_array().unwrap() {
                    out.push(unprefixed(val[1].as_str().unwrap()));
                }
            }
        }
        out
    }

    fn loki_text(&self) -> String {
        self.reqs()
            .iter()
            .filter(|r| r.url.ends_with("/loki/api/v1/push"))
            .map(|r| r.body.clone())
            .collect::<Vec<_>>()
            .join("\n")
    }

    fn rel_body(&self, tag: &str) -> Option<String> {
        self.st.rel.lock().unwrap().get(tag).map(|(_, b)| b.clone())
    }

    fn set_release(&self, tag: &str, body: &str) {
        self.st
            .rel
            .lock()
            .unwrap()
            .insert(tag.to_string(), (77, body.to_string()));
    }
}

// ---- the world ----

struct W {
    dir: PathBuf,
    gh: Gh,
    toml: String,
    step_out: String,
    bwl_code: i32,
    pull_code: i32,
    step_sleep: Option<u32>,
    fail: Option<&'static str>,
    two_items: bool,
    reads: Arc<Mutex<Vec<String>>>,
}

fn step(name: &str, extra: &str) -> String {
    format!("[steps.{name}]\nimage = \"alpine\"\ncommands = [\"./{name}.sh\"]\n{extra}\n")
}

const U: &str = "{ domain = \"honeygain.com\", field = \"username\", env = \"HG_USER\" }";
const P: &str = "{ domain = \"honeygain.com\", field = \"password\", env = \"HG_PASS\" }";

/// Unmarked `check` and `install`; marked `claim` needing `install`, with vault and results.
fn sched_toml(claim_extra: &str) -> String {
    format!(
        "[schedule]\nevery = \"1d\"\noffset = \"15m\"\n\n{}{}{}",
        step("check", ""),
        step("install", ""),
        step(
            "claim",
            &format!("schedule = true\ndepends_on = [\"install\"]\n{claim_extra}")
        )
    )
}

fn vault_toml() -> String {
    sched_toml(&format!(
        "vault = [{U}, {P}]\nresults = [\"claimed\", \"not ready\"]"
    ))
}

impl W {
    fn new(toml: &str) -> W {
        let dir = std::env::temp_dir().join(format!("fci-jobsched-{}", crate::util::random_id()));
        std::fs::create_dir_all(dir.join("tmp")).unwrap();
        std::fs::create_dir_all(dir.join("fixture")).unwrap();
        let gh = gh(dir.join("seq"));
        W {
            dir,
            gh,
            toml: toml.to_string(),
            step_out: format!("claimed\n{NOISE}\n{V_USER}\n"),
            bwl_code: 0,
            pull_code: 0,
            step_sleep: None,
            fail: None,
            two_items: false,
            reads: Arc::default(),
        }
    }

    fn engine(&self) -> String {
        let d = self.dir.display().to_string();
        let fix = self.dir.join("fixture").display().to_string();
        std::fs::write(self.dir.join("fixture/.factory-ci.toml"), &self.toml).unwrap();
        std::fs::write(self.dir.join("step.out"), &self.step_out).unwrap();
        std::fs::write(self.dir.join("bwl.code"), self.bwl_code.to_string()).unwrap();
        std::fs::write(self.dir.join("pull.code"), self.pull_code.to_string()).unwrap();
        let item = |id: &str, user: &str| {
            serde_json::json!({
                "id": id, "type": 1, "name": "x", "organizationId": "o",
                "login": {"username": user, "password": V_PASS,
                          "uris": [{"match": null, "uri": "https://www.honeygain.com/"}]},
                "fields": []
            })
        };
        let mut items = vec![item("item-1", V_USER)];
        if self.two_items {
            items.push(item("item-0", FIRST_USER));
        }
        let list = serde_json::Value::Array(items);
        std::fs::write(self.dir.join("bwl.list"), list.to_string()).unwrap();
        match self.fail {
            Some(f) => std::fs::write(self.dir.join("fail.step"), f).unwrap(),
            None => {
                let _ = std::fs::remove_file(self.dir.join("fail.step"));
            }
        }
        match self.step_sleep {
            Some(s) => std::fs::write(self.dir.join("step.sleep"), s.to_string()).unwrap(),
            None => {
                let _ = std::fs::remove_file(self.dir.join("step.sleep"));
            }
        }
        let script = r#"#!/bin/sh
d='@D@'; FIX='@FIX@'
out=$(printf '%s\n' "$@"; echo --); printf '%s\n' "$out" >> "$d/calls"
out=$(/usr/bin/env; echo --); printf '%s\n' "$out" >> "$d/envs"
case "$*" in
  *bw-list*) echo bw-list >> "$d/seq"; code=$(cat "$d/bwl.code"); [ "$code" != 0 ] && exit "$code"; cat "$d/bwl.list"; exit 0;;
  *-clone*) prev=""; for a in "$@"; do [ "$prev" = "-v" ] && ws="${a%%:/workspace}"; prev="$a"; done; cp -a "$FIX"/. "$ws/"; exit 0;;
esac
case "$1" in
  pull) echo pull >> "$d/seq"; exit "$(cat "$d/pull.code")";;
  run) [ -f "$d/fail.step" ] && case "$*" in *"$(cat "$d/fail.step")"*) exit 1;; esac; echo run >> "$d/seq"; cat "$d/step.out"; [ -f "$d/step.sleep" ] && sleep "$(cat "$d/step.sleep")"; exit 0;;
esac
exit 0
"#
        .replace("@D@", &d)
        .replace("@FIX@", &fix);
        let p = self.dir.join("engine.sh");
        crate::fake::write_exec(&p, &script);
        p.display().to_string()
    }

    fn args(&self, extra: &[&str]) -> Vec<String> {
        let mut a: Vec<String> = [
            "--repo",
            "o/r",
            "--sha",
            SHA,
            "--project",
            ".",
            "--branch",
            "main",
            "--run-id",
            RUN,
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        a.extend(extra.iter().map(|s| s.to_string()));
        a
    }

    /// The scheduled row's flags: `--prev` equal to `--sha`.
    fn sched(&self) -> Vec<String> {
        self.args(&["--prev", SHA, "--private"])
    }

    fn env_fn(&self, vars: &[(&str, &str)], with_six: bool) -> impl Fn(&str) -> Option<String> {
        let engine = self.engine();
        let mut all: Vec<(String, String)> = vec![
            ("FACTORY_CI_TOKEN".into(), TOKEN.into()),
            ("GITHUB_API_URL".into(), self.gh.url.clone()),
            ("FACTORY_CI_LEDGER_URL".into(), self.gh.url.clone()),
            ("FACTORY_CI_ENGINE".into(), engine),
            ("FACTORY_CI_CLONE_IMAGE".into(), PIN.into()),
            ("FACTORY_CI_RUNNER_IMAGE".into(), PIN.into()),
            (
                "RUNNER_TEMP".into(),
                self.dir.join("tmp").display().to_string(),
            ),
            ("FACTORY_CI_LOG_URL".into(), self.gh.url.clone()),
            ("FACTORY_CI_LOG_USER".into(), "loki-user".into()),
            ("FACTORY_CI_LOG_TOKEN".into(), "loki-pass-77".into()),
        ];
        if with_six {
            all.extend(SIX.iter().map(|(k, v)| (k.to_string(), v.to_string())));
        }
        for (k, v) in vars {
            all.retain(|(n, _)| n != k);
            all.push((k.to_string(), v.to_string()));
        }
        let reads = self.reads.clone();
        move |k: &str| {
            reads.lock().unwrap().push(k.to_string());
            all.iter().find(|(n, _)| n == k).map(|(_, v)| v.clone())
        }
    }

    fn run(&self, args: &[String], vars: &[(&str, &str)]) -> i32 {
        let env = self.env_fn(vars, true);
        crate::job::job(args, &env)
    }

    fn calls(&self) -> Vec<Vec<String>> {
        let text = std::fs::read_to_string(self.dir.join("calls")).unwrap_or_default();
        text.split("--\n")
            .map(|c| c.lines().map(String::from).collect::<Vec<_>>())
            .filter(|c: &Vec<String>| !c.is_empty())
            .collect()
    }

    fn envs(&self) -> Vec<String> {
        let text = std::fs::read_to_string(self.dir.join("envs")).unwrap_or_default();
        text.split("--\n").map(String::from).collect()
    }

    /// The step names of every step container that started.
    fn ran(&self) -> Vec<String> {
        let prefix = format!("factory-ci-{RUN}-");
        let mut v: Vec<String> = self
            .calls()
            .iter()
            .filter(|c| {
                c[0] == "run"
                    && !c
                        .iter()
                        .any(|a| a.contains("bw-list") || a.ends_with("-clone"))
            })
            .filter_map(|c| {
                let i = c.iter().position(|a| a == "--name")?;
                c.get(i + 1)?.strip_prefix(&prefix).map(String::from)
            })
            .collect();
        v.sort();
        v
    }

    fn count(&self, word: &str) -> usize {
        self.calls()
            .iter()
            .filter(|c| c.iter().any(|a| a.contains(word)) || c[0] == word)
            .count()
    }

    fn seq(&self) -> Vec<String> {
        std::fs::read_to_string(self.dir.join("seq"))
            .unwrap_or_default()
            .lines()
            .map(String::from)
            .collect()
    }

    fn tag0() -> String {
        ledger::tag(".", S0, 0).unwrap()
    }
}

impl Drop for W {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn last(g: &Gh) -> (String, String, String) {
    g.posts().last().cloned().unwrap_or_default()
}

// ---- prepare mode ----

struct Prep {
    names: PathBuf,
    reason: PathBuf,
}

fn prepare(w: &W, branch: &str, prev: Option<&str>, extra_env: &[(&str, &str)]) -> (i32, Prep) {
    let p = Prep {
        names: w.dir.join("names.txt"),
        reason: w.dir.join("reason.txt"),
    };
    let mut args = w.args(&[
        "--names-file",
        p.names.to_str().unwrap(),
        "--reason-file",
        p.reason.to_str().unwrap(),
    ]);
    let i = args.iter().position(|a| a == "main").unwrap();
    args[i] = branch.to_string();
    if let Some(prev) = prev {
        args.extend(["--prev".to_string(), prev.to_string()]);
    }
    let env = w.env_fn(extra_env, false);
    (crate::job::job(&args, &env), p)
}

fn names(p: &Prep) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_to_string(&p.names)
        .unwrap_or_default()
        .lines()
        .map(String::from)
        .collect();
    v.sort();
    v
}

#[test]
fn prepare_for_a_scheduled_row_lists_the_vault_names_and_the_marked_secrets() {
    // FR-066, `Runner keys`: `--prev` equal to `--sha` on main
    let w = W::new(&sched_toml(&format!(
        "vault = [{U}]\nsecrets = [\"ZED_KEY\", \"ALPHA_KEY\"]"
    )));
    let (code, p) = prepare(&w, "main", Some(SHA), &[]);
    assert_eq!(code, 0);
    let mut want = vec![
        "ALPHA_KEY",
        "FACTORY_CI_VAULT_CLIENTID",
        "FACTORY_CI_VAULT_CLIENTSECRET",
        "FACTORY_CI_VAULT_COLLECTIONID",
        "FACTORY_CI_VAULT_ORGID",
        "FACTORY_CI_VAULT_PASSWORD",
        "ZED_KEY",
    ];
    want.sort();
    assert_eq!(names(&p), want);
    assert_eq!(w.gh.ledger_calls(), 0, "prepare makes no ledger call");
    assert!(w.gh.posts().is_empty(), "prepare posts nothing");
    assert!(w.ran().is_empty());
}

#[test]
fn prepare_lists_no_vault_names_without_a_vault_declaration() {
    let w = W::new(&sched_toml("secrets = [\"ALPHA_KEY\"]"));
    let (code, p) = prepare(&w, "main", Some(SHA), &[]);
    assert_eq!(code, 0);
    assert_eq!(names(&p), ["ALPHA_KEY"]);
    let w = W::new(&sched_toml(""));
    let (_, p) = prepare(&w, "main", Some(SHA), &[]);
    assert!(names(&p).is_empty());
}

#[test]
fn prepare_with_prev_equal_to_sha_lists_names_and_without_it_lists_none() {
    // devops-assessment: `--prev` is passed to the prepare call (factory-ci-job.sh:53); the marker is the sha pair
    let toml = vault_toml();
    let w = W::new(&toml);
    let (c1, scheduled) = prepare(&w, "main", Some(SHA), &[]);
    assert_eq!(c1, 0);
    assert!(!names(&scheduled).contains(&"FACTORY_CI_SCHEDULE_TOKEN".to_string()));
    for prev in [None, Some(PREV)] {
        let w = W::new(&toml);
        let (code, p) = prepare(&w, "main", prev, &[]);
        assert_eq!(code, 0, "{prev:?}");
        assert_eq!(std::fs::read_to_string(&p.names).unwrap(), "", "{prev:?}");
    }
}

#[test]
fn prepare_lists_nothing_off_main_even_with_prev_equal_to_sha() {
    // D4: names only when `branch == main` and the row is scheduled
    for branch in ["dev", "release/1", "main2"] {
        let w = W::new(&vault_toml());
        let (code, p) = prepare(&w, branch, Some(SHA), &[]);
        assert_eq!(code, 0, "{branch}");
        assert_eq!(
            std::fs::read_to_string(&p.names).unwrap_or_default(),
            "",
            "{branch}"
        );
    }
}

#[test]
fn prepare_still_refuses_an_unmarked_step_with_secrets_with_the_fixed_reason() {
    // FR-081: the lift is for marked steps only
    let toml = format!(
        "[schedule]\nevery = \"1d\"\n\n{}{}",
        step("plain", "secrets = [\"PLAIN_KEY\"]"),
        step("claim", "schedule = true")
    );
    let w = W::new(&toml);
    let (code, p) = prepare(&w, "main", Some(SHA), &[]);
    assert_eq!(code, 1);
    let why = std::fs::read_to_string(&p.reason).unwrap();
    assert!(
        why.contains("steps with secrets are not run by this job"),
        "{why}"
    );
    assert!(!why.contains("PLAIN_KEY"));
}

// ---- the scheduled run ----

#[test]
fn a_scheduled_run_claims_runs_the_marked_steps_and_finishes_the_claim() {
    // FR-003, FR-004: create, run claim and install only, PATCH to `p`, one status on the schedule context
    let w = W::new(&vault_toml());
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert_eq!(w.ran(), ["claim", "install"]);
    let tag = W::tag0();
    let body = w.gh.rel_body(&tag).expect("the claim exists");
    let (state, epoch, run) = ledger::parse_body(&body).unwrap();
    assert_eq!((state, epoch, run.as_str()), ('p', NOW, RUN));
    let posts = w.gh.posts();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(
        (posts[0].0.as_str(), posts[0].1.as_str()),
        (SCHED, "success")
    );
    assert!(
        posts.iter().all(|p| p.0 != "factory-ci"),
        "the push context is never written"
    );
    let create = &w.gh.creates()[0];
    let v: serde_json::Value = serde_json::from_str(&create.body).unwrap();
    assert_eq!(
        (v["tag_name"].as_str(), v["target_commitish"].as_str()),
        (Some(tag.as_str()), Some(SHA))
    );
    let lines = w.gh.ci_lines();
    assert!(
        lines.contains(&"claim created slot 20261125T001500Z attempt 0".to_string()),
        "{lines:?}"
    );
    assert!(lines.contains(&"claim passed".to_string()), "{lines:?}");
}

#[test]
fn a_failing_step_sets_the_claim_to_f_and_posts_failure() {
    let mut w = W::new(&vault_toml());
    w.fail = Some("-claim");
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let body = w.gh.rel_body(&W::tag0()).unwrap();
    assert_eq!(ledger::parse_body(&body).unwrap().0, 'f');
    let (ctx, state, desc) = last(&w.gh);
    assert_eq!((ctx.as_str(), state.as_str()), (SCHED, "failure"));
    assert!(desc.starts_with("step claim failed"), "{desc}");
    assert!(w.gh.ci_lines().contains(&"claim failed".to_string()));
}

#[test]
fn a_declared_result_is_the_description_of_a_pass_and_the_last_match_wins() {
    // FR-087, FR-004
    let mut w = W::new(&vault_toml());
    w.step_out = format!("not ready\n{NOISE}\nclaimed\n{V_USER}\n");
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let (ctx, state, desc) = last(&w.gh);
    assert_eq!(
        (ctx.as_str(), state.as_str(), desc.as_str()),
        (SCHED, "success", "claimed")
    );
    let lines = w.gh.ci_lines();
    assert!(
        lines.contains(&"result not ready".to_string())
            && lines.contains(&"result claimed".to_string()),
        "{lines:?}"
    );
    assert!(!w.gh.loki_text().contains(NOISE));
}

#[test]
fn without_a_declared_line_the_pass_says_all_steps_passed() {
    let mut w = W::new(&vault_toml());
    w.step_out = format!("{NOISE}\n");
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert_eq!(last(&w.gh).2, "all steps passed");
}

// ---- before the claim ----

#[test]
fn a_taken_slot_ends_silently_before_any_pull_or_vault_call() {
    // FR-003, I14: read-only lookup first; exit 0, no status, no create, no bw-list
    let w = W::new(&vault_toml());
    w.gh.set_release(&W::tag0(), &ledger::body('r', NOW - 100, RUN));
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert_eq!(
        w.count("bw-list"),
        0,
        "a master-password login before the lookup found the slot free"
    );
    assert_eq!(w.count("pull"), 0);
    assert!(w.ran().is_empty());
    assert!(w.gh.creates().is_empty());
    assert!(w.gh.posts().is_empty());
    assert!(
        w.gh.ci_lines()
            .contains(&"schedule silent exit claim lost".to_string()),
        "{:?}",
        w.gh.ci_lines()
    );
}

#[test]
fn a_finished_claim_also_ends_silently() {
    for state in ['p', 'f'] {
        let w = W::new(&vault_toml());
        w.gh.set_release(&W::tag0(), &ledger::body(state, S0 + 10, RUN));
        assert_eq!(w.run(&w.sched(), &[]), 0);
        assert!(w.gh.creates().is_empty() && w.gh.posts().is_empty() && w.ran().is_empty());
    }
}

#[test]
fn a_422_on_create_is_lost_and_silent() {
    // contracts/ledger.md: the lookup said free, the create said taken, the body is not ours
    let w = W::new(&vault_toml());
    w.gh.st.create_code.store(422, Ordering::SeqCst);
    *w.gh.st.raced.lock().unwrap() = Some(ledger::body('r', S0 + 10, "aaaaaaaaaaaaaaaa"));
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert!(
        w.ran().is_empty(),
        "no container may start after losing the claim"
    );
    assert!(w.gh.posts().is_empty());
    let lines = w.gh.ci_lines();
    for want in ["claim exists", "schedule silent exit claim lost"] {
        assert!(lines.contains(&want.to_string()), "{want}: {lines:?}");
    }
}

#[test]
fn a_422_on_create_with_no_tag_behind_it_is_schedule_claim_failed() {
    // reviewer 2: a validation error, not a lost race; the slot stays due
    let w = W::new(&vault_toml());
    w.gh.st.create_code.store(422, Ordering::SeqCst);
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let (ctx, state, desc) = last(&w.gh);
    assert_eq!(
        (ctx.as_str(), state.as_str(), desc.as_str()),
        (SCHED, "error", "schedule claim failed")
    );
    assert!(w.ran().is_empty());
}

#[test]
fn a_closed_slot_ends_silently_with_nothing_due() {
    // both claims stale: the slot is closed, the plan posts the one `error`, the job does nothing
    let w = W::new(&vault_toml());
    let tag1 = ledger::tag(".", S0, 1).unwrap();
    w.gh.set_release(&W::tag0(), &ledger::body('r', S0 + 10, "aaaaaaaaaaaaaaaa"));
    w.gh.set_release(&tag1, &ledger::body('r', S0 + 20, "bbbbbbbbbbbbbbbb"));
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert!(w.gh.creates().is_empty() && w.gh.posts().is_empty() && w.ran().is_empty());
    let lines = w.gh.ci_lines();
    assert!(
        lines.contains(&"schedule silent exit nothing due".to_string()),
        "{lines:?}"
    );
}

#[test]
fn a_stale_first_claim_leads_to_attempt_1() {
    // FR-064
    let w = W::new(&vault_toml());
    w.gh.set_release(&W::tag0(), &ledger::body('r', S0 + 10, "aaaaaaaaaaaaaaaa"));
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let tag1 = ledger::tag(".", S0, 1).unwrap();
    assert_eq!(
        ledger::parse_body(&w.gh.rel_body(&tag1).unwrap())
            .unwrap()
            .0,
        'p'
    );
    let lines = w.gh.ci_lines();
    assert!(
        lines.contains(&"claim stale break".to_string()),
        "{lines:?}"
    );
    assert!(
        lines.contains(&"claim created slot 20261125T001500Z attempt 1".to_string()),
        "{lines:?}"
    );
}

#[test]
fn the_d5_order_is_lookup_pull_vault_create_steps_patch() {
    // plan.md D5: read-only lookup, pre-pull, vault, create, run, patch
    let w = W::new(&vault_toml());
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let seq = w.seq();
    let first = |what: &str| seq.iter().position(|s| s == what).unwrap_or(usize::MAX);
    assert!(first("lookup") < first("pull"), "{seq:?}");
    assert!(first("pull") < first("bw-list"), "{seq:?}");
    assert!(first("bw-list") < first("create"), "{seq:?}");
    assert!(first("create") < first("run"), "{seq:?}");
    assert!(
        seq.iter().rposition(|s| s == "run").unwrap() < first("patch"),
        "{seq:?}"
    );
    assert_eq!(seq.iter().filter(|s| *s == "bw-list").count(), 1);
}

#[test]
fn with_neither_token_nothing_is_claimed_and_nothing_runs() {
    // FR-066: job() needs FACTORY_CI_TOKEN for its status API, so it ends before any claim
    let w = W::new(&vault_toml());
    let env = w.env_fn(
        &[("FACTORY_CI_SCHEDULE_TOKEN", ""), ("FACTORY_CI_TOKEN", "")],
        true,
    );
    assert_eq!(crate::job::job(&w.sched(), &env), 1);
    assert_eq!(w.gh.ledger_calls(), 0);
    assert!(w.ran().is_empty());
}

/// A scheduled run with the schedule token empty: the clone token carries the ledger (T056).
fn clone_token_run(w: &W) -> i32 {
    let env = w.env_fn(&[("FACTORY_CI_SCHEDULE_TOKEN", "")], true);
    crate::job::job(&w.sched(), &env)
}

#[test]
fn without_a_schedule_token_the_clone_token_carries_the_ledger_and_the_run_proceeds() {
    let w = W::new(&vault_toml());
    seed_old_claims(&w, 6);
    assert_eq!(clone_token_run(&w), 0);
    let reqs = w.gh.reqs();
    assert!(!w.gh.creates().is_empty());
    assert!(reqs.iter().any(|r| r.method == "DELETE"), "a sweep ran");
    let mine = |r: &&Rq| !r.url.ends_with("/loki/api/v1/push");
    for r in reqs.iter().filter(mine) {
        assert_eq!(r.auth, format!("Bearer {TOKEN}"), "{} {}", r.method, r.url);
    }
    let (ctx, state, desc) = last(&w.gh);
    assert_eq!(state, "success", "{ctx} {desc}");
    assert_eq!(ctx, SCHED);
    let lines = w.gh.ci_lines();
    assert!(!lines.iter().any(|l| l.contains("pre-claim error")));
}

#[test]
fn the_expiry_line_is_written_for_the_clone_token_too() {
    let w = W::new(&vault_toml());
    *w.gh.st.expiry.lock().unwrap() = Some("2026-12-03 10:00:00 UTC".into());
    assert_eq!(clone_token_run(&w), 0);
    assert!(
        w.gh.ci_lines()
            .contains(&"schedule token expires in 7 days".to_string()),
        "{:?}",
        w.gh.ci_lines()
    );
}

#[test]
fn the_clone_token_never_reaches_a_sink_on_the_fallback_path() {
    let banned = [
        crate::util::base64(TOKEN.as_bytes()),
        crate::util::base64(format!("x-access-token:{TOKEN}").as_bytes()),
    ];
    for fail in [false, true] {
        let mut w = W::new(&vault_toml());
        if fail {
            w.bwl_code = 13;
        }
        assert_eq!(clone_token_run(&w), 0);
        let mut text = w.gh.loki_text();
        for r in w.gh.reqs() {
            if !r.url.ends_with("/loki/api/v1/push") {
                text.push_str(&format!("\n{} {} {}", r.method, r.url, r.body));
            }
        }
        text.push_str(&std::fs::read_to_string(w.dir.join("calls")).unwrap_or_default());
        assert!(!text.contains(TOKEN), "fail={fail}: token in a sink");
        for b in &banned {
            assert!(!text.contains(b.as_str()), "fail={fail}: {b} in a sink");
        }
    }
}

#[test]
fn a_missing_vault_key_is_vault_unavailable_before_any_claim() {
    // FR-074 word `vault`, reason `key`
    for missing in [
        "FACTORY_CI_VAULT_CLIENTID",
        "FACTORY_CI_VAULT_CLIENTSECRET",
        "FACTORY_CI_VAULT_PASSWORD",
        "FACTORY_CI_VAULT_ORGID",
        "FACTORY_CI_VAULT_COLLECTIONID",
    ] {
        let w = W::new(&vault_toml());
        let env = w.env_fn(&[(missing, "")], true);
        assert_eq!(crate::job::job(&w.sched(), &env), 0, "{missing}");
        let (ctx, state, desc) = last(&w.gh);
        assert_eq!(
            (ctx.as_str(), state.as_str(), desc.as_str()),
            (SCHED, "error", "vault unavailable"),
            "{missing}"
        );
        let lines = w.gh.ci_lines();
        assert!(
            lines.contains(&"schedule pre-claim error vault".to_string()),
            "{missing}: {lines:?}"
        );
        assert!(
            lines.contains(&"vault unavailable key".to_string()),
            "{missing}: {lines:?}"
        );
        assert!(w.gh.creates().is_empty() && w.ran().is_empty(), "{missing}");
        assert_eq!(w.count("bw-list"), 0, "{missing}");
    }
}

#[test]
fn a_failing_bw_list_leaves_the_slot_due_with_a_closed_reason() {
    // FR-045, FR-074: no claim, error status, reason word only
    for (code, reason) in [
        (11, "login"),
        (12, "unlock"),
        (13, "list"),
        (14, "bw"),
        (15, "wipe"),
    ] {
        let mut w = W::new(&vault_toml());
        w.bwl_code = code;
        assert_eq!(w.run(&w.sched(), &[]), 0, "exit {code}");
        assert_eq!(last(&w.gh).1, "error", "exit {code}");
        assert_eq!(last(&w.gh).2, "vault unavailable", "exit {code}");
        let lines = w.gh.ci_lines();
        assert!(
            lines.contains(&"schedule pre-claim error vault".to_string()),
            "exit {code}: {lines:?}"
        );
        assert!(
            lines.contains(&format!("vault unavailable {reason}")),
            "exit {code}: {lines:?}"
        );
        assert!(
            w.gh.creates().is_empty() && w.ran().is_empty(),
            "exit {code}"
        );
    }
}

#[test]
fn a_missing_or_unpinned_runner_image_is_vault_unavailable() {
    // FR-075
    for image in ["", "ghcr.io/o/rust-ci-runner:latest"] {
        let w = W::new(&vault_toml());
        let env = w.env_fn(&[("FACTORY_CI_RUNNER_IMAGE", image)], true);
        assert_eq!(crate::job::job(&w.sched(), &env), 0, "{image:?}");
        assert_eq!(last(&w.gh).2, "vault unavailable", "{image:?}");
        assert!(w.gh.creates().is_empty() && w.ran().is_empty());
        assert_eq!(w.count("bw-list"), 0);
    }
}

#[test]
fn a_pre_pull_failure_is_a_pipeline_error_and_the_slot_stays_due() {
    // FR-088: before the claim, nothing created, nothing run
    let mut w = W::new(&vault_toml());
    w.pull_code = 1;
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert_eq!(last(&w.gh).1, "error");
    assert_eq!(last(&w.gh).0, SCHED);
    assert!(
        w.gh.ci_lines()
            .contains(&"schedule pre-claim error pipeline".to_string()),
        "{:?}",
        w.gh.ci_lines()
    );
    assert!(w.gh.creates().is_empty(), "the slot must stay due");
    assert!(w.gh.rel_body(&W::tag0()).is_none());
    assert!(w.ran().is_empty());
    assert_eq!(w.count("bw-list"), 0, "no vault read when the pull failed");
}

#[test]
fn a_prepare_error_posts_the_fixed_text_and_keeps_the_detail_for_loki() {
    // FR-072: the public status never holds a secret name
    let w = W::new(&sched_toml("secrets = [\"ALPHA_KEY\"]"));
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let (ctx, state, desc) = last(&w.gh);
    assert_eq!(
        (ctx.as_str(), state.as_str(), desc.as_str()),
        (SCHED, "error", "pipeline file refused")
    );
    let lines = w.gh.ci_lines();
    assert!(
        lines.iter().any(|l| l.contains("ALPHA_KEY")),
        "the detail goes to Loki: {lines:?}"
    );
    assert!(
        lines.contains(&"schedule pre-claim error pipeline".to_string()),
        "{lines:?}"
    );
    assert!(w.gh.creates().is_empty() && w.ran().is_empty());
}

#[test]
fn a_results_string_equal_to_a_vault_value_ends_the_row_before_the_claim() {
    // FR-087
    let w = W::new(&sched_toml(&format!(
        "vault = [{U}]\nresults = [\"{V_USER}\"]"
    )));
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert_eq!(last(&w.gh).1, "error");
    assert!(
        w.gh.ci_lines()
            .contains(&"schedule pre-claim error pipeline".to_string()),
        "{:?}",
        w.gh.ci_lines()
    );
    assert!(w.gh.creates().is_empty() && w.ran().is_empty());
    assert!(!w.gh.loki_text().contains(V_USER));
}

#[test]
fn a_failed_create_other_than_422_is_schedule_claim_failed_and_the_slot_stays_due() {
    // contracts/ledger.md: other 4xx
    let w = W::new(&vault_toml());
    w.gh.st.create_code.store(400, Ordering::SeqCst);
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let (ctx, state, desc) = last(&w.gh);
    assert_eq!(
        (ctx.as_str(), state.as_str(), desc.as_str()),
        (SCHED, "error", "schedule claim failed")
    );
    assert!(
        w.gh.ci_lines()
            .contains(&"schedule pre-claim error claim".to_string()),
        "{:?}",
        w.gh.ci_lines()
    );
    assert!(w.ran().is_empty());
}

// ---- after the claim ----

#[test]
fn the_token_expiry_line_is_written_at_14_days_or_less() {
    // FR-089: count only, no status
    for (header, want) in [
        (Some("2026-12-10 00:00:00 UTC"), Some(14)),
        (Some("2026-12-03 10:00:00 UTC"), Some(7)),
        (Some("2026-12-11 00:00:00 UTC"), None),
        (Some("2027-02-01 00:00:00 UTC"), None),
        (None, None),
    ] {
        let w = W::new(&vault_toml());
        *w.gh.st.expiry.lock().unwrap() = header.map(String::from);
        assert_eq!(w.run(&w.sched(), &[]), 0);
        let lines = w.gh.ci_lines();
        let found: Vec<&String> = lines
            .iter()
            .filter(|l| l.starts_with("schedule token expires in"))
            .collect();
        match want {
            Some(n) => assert_eq!(
                found,
                [&format!("schedule token expires in {n} days")],
                "{header:?}"
            ),
            None => assert!(found.is_empty(), "{header:?}: {found:?}"),
        }
        assert_eq!(w.gh.posts().len(), 1, "the expiry line is not a status");
    }
}

#[test]
fn the_pipeline_is_capped_at_the_schedule_cap() {
    // FR-070: the 10 minute cap, shortened by the debug seam to 1 s against a 4 s step
    let mut w = W::new(&vault_toml());
    w.step_sleep = Some(4);
    let t = std::time::Instant::now();
    let env = w.env_fn(&[("FACTORY_CI_SCHEDULE_CAP_SECS", "1")], true);
    assert_eq!(crate::job::job(&w.sched(), &env), 0);
    assert!(t.elapsed() < std::time::Duration::from_secs(60));
    let (_, state, desc) = last(&w.gh);
    assert_eq!(state, "failure", "{desc}");
    assert!(desc.contains("timed out"), "{desc}");
    assert_eq!(
        ledger::parse_body(&w.gh.rel_body(&W::tag0()).unwrap())
            .unwrap()
            .0,
        'f'
    );
}

#[test]
fn a_sweep_keeps_four_claims_after_a_run() {
    // FR-079: the 6 older claims of the project shrink to the 4 newest with the new one among them
    let w = W::new(&vault_toml());
    for i in 1..=6 {
        let t = ledger::tag(".", S0 - i * 86_400, 0).unwrap();
        w.gh.set_release(&t, &ledger::body('p', S0 - i * 86_400 + 10, RUN));
    }
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let del = w.gh.reqs().iter().filter(|r| r.method == "DELETE").count();
    assert!(del >= 2 && del <= 10, "{del}");
    assert!(
        w.gh.ci_lines()
            .iter()
            .any(|l| l.starts_with("claim swept ")),
        "{:?}",
        w.gh.ci_lines()
    );
}

// ---- keys never leak (FR-034, FR-035, I10) ----

#[test]
fn none_of_the_six_values_reaches_a_sink_on_a_pass_or_a_failure() {
    // I10: Loki, status posts, GitHub requests, engine argv and every engine child except the one `bw-list`
    let forms = |v: &str| vec![v.to_string(), crate::util::base64(v.as_bytes())];
    let mut banned: Vec<String> = SIX.iter().flat_map(|(_, v)| forms(v)).collect();
    banned.push(crate::util::base64(
        format!("x-access-token:{K_TOKEN}").as_bytes(),
    ));
    for fail in [false, true] {
        let mut w = W::new(&vault_toml());
        if fail {
            w.bwl_code = 13;
        }
        assert_eq!(w.run(&w.sched(), &[]), 0);
        let mut text = w.gh.loki_text();
        for r in w.gh.reqs() {
            if r.url.ends_with("/loki/api/v1/push") {
                continue;
            }
            text.push_str(&format!("\n{} {} {}", r.method, r.url, r.body));
        }
        // the org and collection ids are the two arguments of `bw-list` by contract; nothing else is
        let argv = std::fs::read_to_string(w.dir.join("calls")).unwrap_or_default();
        text.push_str(&argv.replace(K_ORG, "").replace(K_COL, ""));
        for env_block in w.envs() {
            if !env_block.contains("BW_CLIENTID") && !env_block.is_empty() {
                text.push_str(&env_block);
            }
        }
        for b in &banned {
            assert!(
                !text.contains(b.as_str()),
                "fail={fail}: {b} reached a sink"
            );
        }
        for v in [V_USER, V_PASS] {
            assert!(
                !w.gh.loki_text().contains(v) && !text.contains(&format!("-e {v}")),
                "{v}"
            );
        }
    }
}

#[test]
fn the_schedule_token_goes_to_the_ledger_and_the_clone_token_to_statuses() {
    // FR-063: each token in its own Authorization header and nowhere else
    let w = W::new(&vault_toml());
    assert_eq!(w.run(&w.sched(), &[]), 0);
    for r in w.gh.reqs() {
        if r.url.ends_with("/loki/api/v1/push") {
            continue;
        }
        let ledger_call = r.url.contains("/releases") || r.url.contains("/git/");
        let want = if ledger_call { K_TOKEN } else { TOKEN };
        assert_eq!(r.auth, format!("Bearer {want}"), "{} {}", r.method, r.url);
    }
}

#[test]
fn the_step_containers_get_the_declared_names_only() {
    // FR-047: HG_USER and HG_PASS by name, no runner key, no BW_ name
    let w = W::new(&vault_toml());
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let claim: Vec<Vec<String>> = w
        .calls()
        .into_iter()
        .filter(|c| c[0] == "run" && c.iter().any(|a| a.ends_with("-claim")))
        .collect();
    assert_eq!(claim.len(), 1);
    let argv = claim[0].join(" ");
    assert!(
        argv.contains("-e HG_USER") && argv.contains("-e HG_PASS"),
        "{argv}"
    );
    for banned in [
        "BW_",
        "FACTORY_CI_VAULT",
        "FACTORY_CI_SCHEDULE_TOKEN",
        V_USER,
        V_PASS,
    ] {
        assert!(!argv.contains(banned), "{banned} in a step's argv");
    }
}

#[test]
fn intake_removes_the_six_variables_from_the_process_environment() {
    // plan.md D4: taken once, removed before any thread or child exists. This is the one test that sets the
    // real variables; no other test in this group reads them from the process.
    let w = W::new(&vault_toml());
    for (k, v) in SIX {
        std::env::set_var(k, v);
    }
    let env = w.env_fn(&[], false);
    // Only the six keys come from the process: the runner sets GITHUB_API_URL and the like itself.
    let real = move |k: &str| match SIX.iter().any(|(n, _)| *n == k) {
        true => std::env::var(k).ok(),
        false => env(k),
    };
    let code = crate::job::job(&w.sched(), &real);
    assert_eq!(code, 0);
    for (k, _) in SIX {
        assert!(
            std::env::var(k).is_err(),
            "{k} is still in the process environment"
        );
    }
}

// ---- push rows and other kinds ----

#[test]
fn a_push_row_never_touches_the_ledger_the_vault_or_the_six_keys() {
    // selection table: the marked step is skipped, the push context is written, the keys are not read
    for prev in [None, Some(PREV)] {
        let w = W::new(&vault_toml());
        let mut args = w.args(&["--private"]);
        if let Some(p) = prev {
            args.extend(["--prev".to_string(), p.to_string()]);
        }
        assert_eq!(w.run(&args, &[]), 0, "{prev:?}");
        assert_eq!(w.ran(), ["check", "install"], "{prev:?}");
        assert_eq!(w.gh.ledger_calls(), 0);
        assert_eq!(w.count("bw-list"), 0);
        let (ctx, state, _) = last(&w.gh);
        assert_eq!((ctx.as_str(), state.as_str()), ("factory-ci", "success"));
        let reads = w.reads.lock().unwrap().clone();
        assert!(
            !reads
                .iter()
                .any(|k| k.contains("SCHEDULE_TOKEN") || k.contains("FACTORY_CI_VAULT")),
            "{reads:?}"
        );
    }
}

#[test]
fn a_scheduled_row_on_a_file_without_a_schedule_table_is_not_run() {
    // defence in depth: `--prev` equal to `--sha` and a file the plan would never schedule
    let toml = vault_toml().replace("[schedule]\nevery = \"1d\"\noffset = \"15m\"\n", "");
    let w = W::new(&toml);
    assert_eq!(w.run(&w.sched(), &[]), 0);
    assert!(w.gh.creates().is_empty());
    assert!(w.ran().is_empty());
}

// ---- status routing (FR-073, D6) ----

fn status_args(state: &str) -> Vec<String> {
    [
        "--repo",
        "o/r",
        "--sha",
        SHA,
        "--project",
        ".",
        "--run-id",
        RUN,
        "--state",
        state,
        "--description",
        "prepare failed",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect()
}

fn status_env(w: &W) -> impl Fn(&str) -> Option<String> {
    let url = w.gh.url.clone();
    move |k: &str| match k {
        "FACTORY_CI_TOKEN" => Some(TOKEN.to_string()),
        "GITHUB_API_URL" => Some(url.clone()),
        _ => None,
    }
}

#[test]
fn status_goes_to_the_push_context_when_the_push_context_is_pending() {
    // D6: `pending` means a push row
    let w = W::new(&vault_toml());
    w.gh.st
        .preset
        .lock()
        .unwrap()
        .push(("factory-ci".to_string(), "pending".to_string()));
    assert_eq!(
        crate::job::status(&status_args("error"), &status_env(&w)),
        0
    );
    let p = w.gh.posts();
    assert_eq!(p.len(), 1);
    assert_eq!((p[0].0.as_str(), p[0].1.as_str()), ("factory-ci", "error"));
}

#[test]
fn status_goes_to_the_schedule_context_for_a_scheduled_row() {
    // D6, FR-073: anything but `pending` on the push context
    for preset in [
        vec![],
        vec![("factory-ci".to_string(), "success".to_string())],
        vec![("factory-ci".to_string(), "failure".to_string())],
        vec![("other".to_string(), "pending".to_string())],
    ] {
        let w = W::new(&vault_toml());
        *w.gh.st.preset.lock().unwrap() = preset.clone();
        assert_eq!(
            crate::job::status(&status_args("error"), &status_env(&w)),
            0,
            "{preset:?}"
        );
        let p = w.gh.posts();
        assert_eq!(p.len(), 1, "{preset:?}");
        assert_eq!(
            (p[0].0.as_str(), p[0].1.as_str()),
            (SCHED, "error"),
            "{preset:?}"
        );
    }
}

#[test]
fn status_with_an_unreadable_push_context_posts_nothing_and_exits_1() {
    for code in [500, 404, 403] {
        let w = W::new(&vault_toml());
        w.gh.st.status_get_code.store(code, Ordering::SeqCst);
        assert_eq!(
            crate::job::status(&status_args("error"), &status_env(&w)),
            1,
            "{code}"
        );
        assert!(w.gh.posts().is_empty(), "{code}");
    }
}

#[test]
fn a_project_folder_gets_its_own_schedule_context() {
    let w = W::new(&vault_toml());
    let mut args = status_args("error");
    let i = args.iter().position(|a| a == ".").unwrap();
    args[i] = "svc".to_string();
    assert_eq!(crate::job::status(&args, &status_env(&w)), 0);
    assert_eq!(w.gh.posts()[0].0, "factory-ci-schedule/svc");
}

// ---- the vault counts ----

#[test]
fn the_vault_read_writes_a_count_line_and_two_matches_take_the_lowest_id() {
    // FR-043, loki-lines.md: `vault read <n> of <m> entries` and `vault domain matched <n> items`, counts only
    let mut w = W::new(&vault_toml());
    w.two_items = true;
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let lines = w.gh.ci_lines();
    assert!(
        lines.contains(&"vault domain matched 2 items".to_string()),
        "{lines:?}"
    );
    assert!(
        lines
            .iter()
            .any(|l| l.starts_with("vault read ") && l.ends_with(" entries")),
        "{lines:?}"
    );
    for l in lines.iter().filter(|l| l.starts_with("vault ")) {
        assert!(
            !l.contains("honeygain") && !l.contains(FIRST_USER) && !l.contains(V_USER),
            "{l}"
        );
    }
    let envs = w.envs().join("\n");
    assert!(
        envs.contains(&format!("HG_USER={FIRST_USER}")),
        "the lowest id item is item-0"
    );
    assert!(!envs.contains(&format!("HG_USER={V_USER}")));
}

fn seed_old_claims(w: &W, n: i64) {
    for i in 1..=n {
        let t = ledger::tag(".", S0 - i * 86_400, 0).unwrap();
        w.gh.set_release(&t, &ledger::body('p', S0 - i * 86_400 + 10, RUN));
    }
}

#[test]
fn a_sweep_list_that_fails_leaves_the_run_exit_status_and_claim_unchanged() {
    // FR-079: `never changes the run's outcome or exit code`; nothing is deleted when the list fails
    let w = W::new(&vault_toml());
    seed_old_claims(&w, 6);
    w.gh.st.list_code.store(500, Ordering::SeqCst);
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let posts = w.gh.posts();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(
        (posts[0].0.as_str(), posts[0].1.as_str()),
        (SCHED, "success")
    );
    let (state, _, _) = ledger::parse_body(&w.gh.rel_body(&W::tag0()).unwrap()).unwrap();
    assert_eq!(state, 'p');
    assert!(w.gh.reqs().iter().all(|r| r.method != "DELETE"));
    let lines = w.gh.ci_lines();
    assert!(lines.contains(&"claim passed".to_string()), "{lines:?}");
    assert!(
        !lines.iter().any(|l| l.starts_with("claim swept")),
        "{lines:?}"
    );
}

#[test]
fn a_sweep_list_that_fails_writes_claim_sweep_failed() {
    let w = W::new(&vault_toml());
    seed_old_claims(&w, 6);
    w.gh.st.list_code.store(500, Ordering::SeqCst);
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let lines = w.gh.ci_lines();
    assert!(
        lines.contains(&"claim sweep failed".to_string()),
        "{lines:?}"
    );
}

#[test]
fn a_sweep_never_deletes_the_claim_of_the_slot_it_just_ran() {
    // FR-079: even when the new claim is among the oldest names (a late retry of an old slot)
    let w = W::new(&vault_toml());
    for i in 1..=5 {
        let t = ledger::tag(".", S0 + i * 86_400, 0).unwrap();
        w.gh.set_release(&t, &ledger::body('p', S0 + i * 86_400 + 10, RUN));
    }
    assert_eq!(w.run(&w.sched(), &[]), 0);
    let deleted: Vec<String> =
        w.gh.reqs()
            .iter()
            .filter(|r| r.method == "DELETE")
            .map(|r| r.url.clone())
            .collect();
    assert!(
        !deleted.is_empty(),
        "the sweep did delete the newer surplus"
    );
    assert!(
        deleted
            .iter()
            .all(|u| !u.contains(&W::tag0()) && !u.ends_with("/releases/501")),
        "{deleted:?}"
    );
}
