//! 011 T030 and T033 (test-first). `ci --step NAME` through `ci::run` with stub `bws`, `docker`, `git` and
//! `bw-list` scripts and one `tiny_http` server that plays Loki and the GitHub API (repo, rules). FR-005,
//! FR-044 to FR-047, FR-082, FR-083, FR-086, SC-012; `data-model.md` `Step.schedule`, `Step.vault`; I15.
//! Also `job::local_with` with a step. Remove each `#[ignore]` as its test passes.
//!
//! Assumed: `Seams.bw_list` is the `bw-list` script a manual run calls directly; the five vault rows are
//! in the secret store as `<repo>/FACTORY_CI_VAULT_*`; the repo's `private` flag comes from `GET /repos/<repo>`.

use crate::ci::{run, Limits, Seams};
use crate::log::tests::Buf;
use crate::util::random_id;
use std::io::Read;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const ACCESS: &str = "0.access-AAAA-bbbb.cccc";
const TOK: &str = "ghp_CLONE_tok_9A";
const LUSER: &str = "usr-77Q1";
const LTOK: &str = "glc_LOGTOK_5B";
const SHA: &str = "0123456789abcdef0123456789abcdef01234567";
const RUN: &str = "0123456789abcdef";
const SCHEDULE_TOKEN: &str = "ghp_SCHEDULE_canary_44Z";
const V_USER: &str = "alice-vault-user";
const V_PASS: &str = "hunter2-vault-pass";
const V_CLIENT: &str = "vault-client-id-0001";
const V_SECRET: &str = "vault-client-secret-0002";
const V_MASTER: &str = "vault-master-password-0003";
const V_ORG: &str = "vault-org-id-0004";
const V_COL: &str = "vault-collection-id-0005";
const NOISE: &str = "plain-noise-line";
const MAIN_ONLY: &str = "secret_branches = [\"main\"]";

const PROTECTED: &str =
    "[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\
    \"require_code_owner_review\":true,\"dismiss_stale_reviews_on_push\":true,\"require_last_push_approval\":true},\"ruleset_id\":1},\
    {\"type\":\"non_fast_forward\",\"ruleset_id\":1},{\"type\":\"deletion\",\"ruleset_id\":1}]";

// ---- the fake Loki and GitHub ----

struct Seen {
    method: String,
    url: String,
    body: String,
}

struct Hub {
    url: String,
    server: Arc<tiny_http::Server>,
    seen: Arc<Mutex<Vec<Seen>>>,
    rules: Arc<Mutex<(u16, String)>>,
    private: Arc<AtomicBool>,
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.server.unblock();
    }
}

fn hub() -> Hub {
    let server = Arc::new(tiny_http::Server::http("127.0.0.1:0").unwrap());
    let port = server.server_addr().to_ip().unwrap().port();
    let seen: Arc<Mutex<Vec<Seen>>> = Arc::default();
    let rules = Arc::new(Mutex::new((200u16, PROTECTED.to_string())));
    let private = Arc::new(AtomicBool::new(true));
    let (srv, log, rl, pr) = (server.clone(), seen.clone(), rules.clone(), private.clone());
    std::thread::spawn(move || {
        for mut rq in srv.incoming_requests() {
            let mut body = String::new();
            let _ = rq.as_reader().read_to_string(&mut body);
            let url = rq.url().to_string();
            log.lock().unwrap().push(Seen {
                method: rq.method().to_string(),
                url: url.clone(),
                body,
            });
            let (code, text) = if url.ends_with("/loki/api/v1/push") {
                (204, String::new())
            } else if url == "/repos/o/r" {
                let p = pr.load(Ordering::SeqCst);
                (
                    200,
                    format!("{{\"id\":42,\"default_branch\":\"main\",\"private\":{p}}}"),
                )
            } else if url.starts_with("/repos/o/r/rules/branches/") {
                rl.lock().unwrap().clone()
            } else {
                (404, "{}".to_string())
            };
            let _ = rq.respond(tiny_http::Response::from_string(text).with_status_code(code));
        }
    });
    Hub {
        url: format!("http://127.0.0.1:{port}"),
        server,
        seen,
        rules,
        private,
    }
}

impl Hub {
    fn urls(&self) -> Vec<(String, String)> {
        let seen = self.seen.lock().unwrap();
        seen.iter()
            .map(|s| (s.method.clone(), s.url.clone()))
            .collect()
    }

    /// `(step, stream, line)` of every pushed Loki value.
    fn lines(&self) -> Vec<(String, String, String)> {
        let mut out = vec![];
        for s in self.seen.lock().unwrap().iter() {
            if !s.url.ends_with("/loki/api/v1/push") {
                continue;
            }
            let v: serde_json::Value = serde_json::from_str(&s.body).unwrap();
            for st in v["streams"].as_array().unwrap() {
                for val in st["values"].as_array().unwrap() {
                    out.push((
                        st["stream"]["step"].as_str().unwrap_or("").to_string(),
                        st["stream"]["stream"].as_str().unwrap_or("").to_string(),
                        val[1]
                            .as_str()
                            .unwrap()
                            .splitn(4, ' ')
                            .nth(3)
                            .unwrap_or("")
                            .to_string(),
                    ));
                }
            }
        }
        out
    }

    fn bodies(&self) -> String {
        let seen = self.seen.lock().unwrap();
        seen.iter()
            .map(|s| s.body.clone())
            .collect::<Vec<_>>()
            .join("\n")
    }
}

// ---- the world ----

struct M {
    root: PathBuf,
    hub: Hub,
    pipeline: String,
    watch_extra: String,
    step_out: String,
    bwl_code: i32,
    store_vault_keys: bool,
    bw_list_path: Option<String>,
    out: Buf,
    err: Buf,
    env_reads: Arc<Mutex<Vec<String>>>,
}

const USER: &str = "{ domain = \"honeygain.com\", field = \"username\", env = \"HG_USER\" }";
const PASS: &str = "{ domain = \"honeygain.com\", field = \"password\", env = \"HG_PASS\" }";

fn fixture(table: bool, claim_extra: &str) -> String {
    let head = if table {
        "[schedule]\nevery = \"1d\"\noffset = \"15m\"\n\n"
    } else {
        ""
    };
    let step = |n: &str, x: &str| {
        format!("[steps.{n}]\nimage = \"alpine\"\ncommands = [\"./{n}.sh\"]\n{x}\n")
    };
    format!(
        "{head}{}{}{}",
        step("check", ""),
        step("install", ""),
        step(
            "claim",
            &format!("schedule = true\ndepends_on = [\"install\"]\n{claim_extra}")
        )
    )
}

fn vault_claim() -> String {
    fixture(
        false,
        &format!("vault = [{USER}, {PASS}]\nresults = [\"claimed\"]"),
    )
}

impl M {
    fn new(pipeline: &str) -> M {
        let root = std::env::temp_dir().join(format!("fci-manual-{}", random_id()));
        std::fs::create_dir_all(root.join("work")).unwrap();
        std::fs::create_dir_all(root.join("fixture")).unwrap();
        let root = std::fs::canonicalize(&root).unwrap();
        M {
            hub: hub(),
            root,
            pipeline: pipeline.to_string(),
            watch_extra: MAIN_ONLY.to_string(),
            step_out: format!("claimed\n{NOISE}\n{V_USER}\n"),
            bwl_code: 0,
            store_vault_keys: true,
            bw_list_path: None,
            out: Buf::default(),
            err: Buf::default(),
            env_reads: Arc::default(),
        }
    }

    fn p(&self, name: &str) -> String {
        self.root.join(name).display().to_string()
    }

    fn script(&self, name: &str, text: &str) {
        crate::fake::write_exec(&self.root.join(name), text);
    }

    fn prepare(&self) {
        let d = self.root.display();
        std::fs::write(self.root.join("fixture/.factory-ci.toml"), &self.pipeline).unwrap();
        std::fs::write(self.root.join("step.out"), &self.step_out).unwrap();
        std::fs::write(self.root.join("bwl.code"), self.bwl_code.to_string()).unwrap();
        let item = serde_json::json!([{
            "id": "item-1", "type": 1, "name": "x", "organizationId": "o",
            "login": {"username": V_USER, "password": V_PASS,
                      "uris": [{"match": null, "uri": "https://www.honeygain.com/"}]},
            "fields": []
        }]);
        std::fs::write(self.root.join("bwl.list"), item.to_string()).unwrap();
        std::fs::write(
            self.root.join("watch.toml"),
            format!(
                "[[watch]]\nrepo = \"o/r\"\nid = 42\nbranches = [\"*\"]\n{}\n",
                self.watch_extra
            ),
        )
        .unwrap();
        let mut rows = vec![
            ("FACTORY_CI_TOKEN", TOK.to_string()),
            ("FACTORY_CI_LOG_URL", self.hub.url.clone()),
            ("FACTORY_CI_LOG_USER", LUSER.to_string()),
            ("FACTORY_CI_LOG_TOKEN", LTOK.to_string()),
            ("o/r/FACTORY_CI_SCHEDULE_TOKEN", SCHEDULE_TOKEN.to_string()),
        ];
        if self.store_vault_keys {
            rows.extend([
                ("o/r/FACTORY_CI_VAULT_CLIENTID", V_CLIENT.to_string()),
                ("o/r/FACTORY_CI_VAULT_CLIENTSECRET", V_SECRET.to_string()),
                ("o/r/FACTORY_CI_VAULT_PASSWORD", V_MASTER.to_string()),
                ("o/r/FACTORY_CI_VAULT_ORGID", V_ORG.to_string()),
                ("o/r/FACTORY_CI_VAULT_COLLECTIONID", V_COL.to_string()),
            ]);
        }
        let list: Vec<_> = rows
            .iter()
            .map(|(k, v)| serde_json::json!({"id": "i", "organizationId": "o", "projectId": "p", "key": k, "value": v, "note": "", "creationDate": "x", "revisionDate": "x"}))
            .collect();
        std::fs::write(
            self.root.join("bws.out"),
            serde_json::Value::Array(list).to_string(),
        )
        .unwrap();
        let rec = |tool: &str| {
            format!(
                "d='{d}'\nprintf '%s\\n' \"$@\" '=====' >> \"$d/{tool}.calls\"\n/usr/bin/env >> \"$d/{tool}.envs\"\necho '=====' >> \"$d/{tool}.envs\"\n"
            )
        };
        self.script(
            "bws.sh",
            &format!("#!/bin/sh\n{}cat \"$d/bws.out\"\n", rec("bws")),
        );
        self.script(
            "docker.sh",
            &format!(
                "#!/bin/sh\n{}case \"$1\" in run) cat \"$d/step.out\";; esac\nexit 0\n",
                rec("docker")
            ),
        );
        self.script(
            "bwl.sh",
            &format!(
                "#!/bin/sh\n{}code=$(cat \"$d/bwl.code\")\n[ \"$code\" != 0 ] && exit \"$code\"\ncat \"$d/bwl.list\"\n",
                rec("bwl")
            ),
        );
        let fix = self.root.join("fixture").display().to_string();
        self.script(
            "git.sh",
            &format!(
                "#!/bin/sh\n{}dir=\"\"; prev=\"\"; last=\"\"\nfor a in \"$@\"; do [ \"$prev\" = -C ] && dir=\"$a\"; prev=\"$a\"; last=\"$a\"; done\n\
                 case \" $* \" in\n  *\" init \"*) mkdir -p \"$last\"; exit 0;;\n  *\" rev-parse \"*) echo {SHA}; exit 0;;\n  *\" checkout \"*) cp -a '{fix}'/. \"$dir\"/; exit 0;;\nesac\nexit 0\n",
                rec("git")
            ),
        );
    }

    fn args(&self, git_ref: &str, step: Option<&str>) -> Vec<String> {
        let mut a: Vec<String> = [
            "--repos",
            &self.p("watch.toml"),
            "--repo",
            "o/r",
            "--ref",
            git_ref,
            "--project",
            ".",
            "--work",
            &self.p("work"),
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        if let Some(s) = step {
            a.push("--step".into());
            a.push(s.into());
        }
        a
    }

    fn go(&self, args: &[String]) -> i32 {
        self.prepare();
        let reads = self.env_reads.clone();
        let env = move |k: &str| {
            reads.lock().unwrap().push(k.to_string());
            (k == "GITHUB_RUN_ID").then(|| RUN.to_string())
        };
        let seams = Seams {
            bws: self.p("bws.sh"),
            bw_list: self
                .bw_list_path
                .clone()
                .unwrap_or_else(|| self.p("bwl.sh")),
            engine: self.p("docker.sh"),
            git: self.p("git.sh"),
            clone_base: "file:///nonexistent/base".to_string(),
            protocol: "file".to_string(),
            api_base: self.hub.url.clone(),
            remove_work: false,
            limits: Limits {
                bws: Duration::from_secs(5),
                probe: Duration::from_secs(2),
                fetch: Duration::from_secs(20),
                identity: Duration::from_secs(3),
            },
        };
        run(
            args,
            ACCESS,
            &env,
            &seams,
            Box::new(self.out.clone()),
            Box::new(self.err.clone()),
        )
    }

    /// `ci --step claim` on `main`.
    fn step(&self, name: &str) -> i32 {
        self.go(&self.args("main", Some(name)))
    }

    fn blocks(&self, file: &str) -> Vec<Vec<String>> {
        let text = std::fs::read_to_string(self.root.join(file)).unwrap_or_default();
        text.split("=====\n")
            .map(|c| c.lines().map(String::from).collect::<Vec<_>>())
            .filter(|c: &Vec<String>| !c.is_empty())
            .collect()
    }

    fn text(&self, file: &str) -> String {
        std::fs::read_to_string(self.root.join(file)).unwrap_or_default()
    }

    fn bwl_runs(&self) -> usize {
        self.blocks("bwl.calls").len()
    }

    /// The step names of every `docker run` that started a step container.
    fn ran(&self) -> Vec<String> {
        let prefix = format!("factory-ci-{RUN}-");
        self.blocks("docker.calls")
            .iter()
            .filter(|c| c[0] == "run")
            .filter_map(|c| {
                let i = c.iter().position(|a| a == "--name")?;
                c.get(i + 1)?.strip_prefix(&prefix).map(String::from)
            })
            .collect()
    }

    fn containers(&self) -> usize {
        self.blocks("docker.calls")
            .iter()
            .filter(|c| ["run", "network", "volume"].contains(&c[0].as_str()))
            .count()
    }

    fn refused(&self, code: i32, fault: &str) {
        assert_eq!(
            code,
            1,
            "stdout {:?} stderr {:?}",
            self.out.text(),
            self.err.text()
        );
        assert_eq!(self.err.text(), format!("[runner] {fault}\n"));
        assert_eq!(self.bwl_runs(), 0, "a bw-list call before the refusal");
        assert_eq!(self.containers(), 0, "a container started");
    }

    /// The no-leak rule: no vault value, no vault key, no schedule token in any sink or argument list.
    fn assert_no_leak(&self) {
        let out: String = self
            .out
            .text()
            .lines()
            .filter(|l| !l.starts_with("::add-mask::"))
            .collect::<Vec<_>>()
            .join("\n");
        let sinks = [
            out.clone(),
            self.err.text(),
            self.hub.bodies(),
            self.text("docker.calls"),
            self.text("git.calls"),
            self.text("bws.calls"),
            self.text("bwl.calls"),
        ]
        .join("\n");
        for v in [
            V_USER,
            V_PASS,
            V_CLIENT,
            V_SECRET,
            V_MASTER,
            V_ORG,
            V_COL,
            SCHEDULE_TOKEN,
        ] {
            // the org and collection ids are the two arguments of bw-list, and nothing else's
            if v == V_ORG || v == V_COL {
                let others = [
                    out.clone(),
                    self.err.text(),
                    self.hub.bodies(),
                    self.text("docker.calls"),
                ]
                .join("\n");
                assert!(!others.contains(v), "{v} leaked");
                continue;
            }
            assert!(!sinks.contains(v), "{v} leaked");
        }
    }
}

impl Drop for M {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

// ---- the happy path ----

#[test]
fn a_marked_step_runs_with_its_needs_and_not_the_rest() {
    // FR-082: run set is the step and its needs; `check` is unmarked and not in it
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{} {}", m.out.text(), m.err.text());
    let mut ran = m.ran();
    ran.sort();
    assert_eq!(ran, ["claim", "install"]);
}

#[test]
fn a_marked_step_runs_in_a_project_with_no_schedule_table() {
    // D9: `plan` never schedules the file, `ci --step` runs it
    for table in [false, true] {
        let m = M::new(&fixture(
            table,
            &format!("vault = [{USER}, {PASS}]\nresults = [\"claimed\"]"),
        ));
        assert_eq!(m.step("claim"), 0, "table {table}: {}", m.err.text());
        assert!(m.ran().contains(&"claim".to_string()), "table {table}");
    }
}

#[test]
fn a_marked_step_without_vault_runs_and_never_calls_bw_list() {
    let m = M::new(&fixture(false, ""));
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    assert_eq!(m.bwl_runs(), 0);
    assert!(m.ran().contains(&"claim".to_string()));
}

#[test]
fn the_vault_is_read_through_bw_list_directly_with_the_five_store_values() {
    // FR-044 to FR-047 manual path: org and collection as arguments, the credentials in the child environment
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    assert_eq!(m.bwl_runs(), 1);
    assert_eq!(m.blocks("bwl.calls")[0], [V_ORG, V_COL]);
    let env = m.text("bwl.envs");
    for l in [
        format!("BW_CLIENTID={V_CLIENT}"),
        format!("BW_CLIENTSECRET={V_SECRET}"),
        format!("BW_PASSWORD={V_MASTER}"),
    ] {
        assert!(
            env.lines().any(|x| x == l),
            "{l} missing from the bw-list environment"
        );
    }
    // the step containers get the declared names only, by name in argv and by value in the child environment
    let steps: Vec<Vec<String>> = m
        .blocks("docker.calls")
        .into_iter()
        .filter(|c| c[0] == "run" && c.iter().any(|a| a.ends_with("-claim")))
        .collect();
    assert_eq!(steps.len(), 1);
    let argv = steps[0].join(" ");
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
        assert!(!argv.contains(banned), "{banned} in the step argv");
    }
}

#[test]
fn the_step_environment_holds_the_declared_names_and_no_runner_key() {
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    let envs = m.text("docker.envs");
    assert!(
        envs.contains(&format!("HG_USER={V_USER}")) && envs.contains(&format!("HG_PASS={V_PASS}"))
    );
    for banned in [
        "BW_CLIENTID",
        "BW_PASSWORD",
        "FACTORY_CI_VAULT",
        "FACTORY_CI_SCHEDULE_TOKEN",
    ] {
        assert!(!envs.contains(banned), "{banned} reached an engine child");
    }
}

#[test]
fn the_values_are_masked_with_add_mask_lines_on_stdout() {
    // FR-046
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    let out = m.out.text();
    for v in [V_USER, V_PASS] {
        assert!(
            out.lines().any(|l| l == format!("::add-mask::{v}")),
            "no mask line for a vault value: {out:?}"
        );
    }
    assert!(!m.err.text().contains("::add-mask::"));
}

#[test]
fn the_five_vault_credentials_are_redacted_in_what_the_manual_run_ships() {
    // reviewer 3: a declared result equal to a credential still reaches Loki only redacted
    let results = format!("results = [\"claimed\", \"{V_MASTER}\", \"{V_CLIENT}\"]");
    let toml = fixture(false, &format!("vault = [{USER}, {PASS}]\n{results}"));
    let mut m = M::new(&toml);
    m.step_out = format!("claimed\n{V_MASTER}\n{V_CLIENT}\n");
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    let blob = m.hub.bodies();
    assert!(blob.contains("claimed"), "{blob}");
    for v in [V_MASTER, V_CLIENT] {
        assert!(!blob.contains(v), "{v} shipped");
    }
}

#[test]
fn the_output_is_dark_except_the_results_line() {
    // contracts "Manual run": matching lines go to Loki, nothing else of the step's output
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    let lines = m.hub.lines();
    assert!(
        lines.iter().any(|(_, _, l)| l == "result claimed"),
        "{lines:?}"
    );
    let blob = m.hub.bodies();
    assert!(!blob.contains(NOISE), "a dark line was shipped");
    assert!(!m.out.text().contains(NOISE));
    m.assert_no_leak();
}

#[test]
fn one_manual_run_line_with_no_names_and_nothing_else_about_the_run() {
    // loki-lines.md: `manual run`, no repo, project or step name; step `ci`
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    let ci: Vec<String> = m
        .hub
        .lines()
        .into_iter()
        .filter(|(s, _, l)| s == "ci" && l.starts_with("manual run"))
        .map(|(_, _, l)| l)
        .collect();
    assert_eq!(ci, ["manual run"]);
}

#[test]
fn no_claim_no_status_no_schedule_token() {
    // FR-082: no ledger or status call, and the schedule token is never read
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    for (method, url) in m.hub.urls() {
        assert!(
            !url.contains("/releases")
                && !url.contains("/statuses")
                && !url.contains("matching-refs")
                && !url.contains("/git/"),
            "{method} {url}"
        );
        assert!(
            method == "GET" || url.ends_with("/loki/api/v1/push"),
            "{method} {url}"
        );
    }
    let reads = m.env_reads.lock().unwrap().clone();
    assert!(
        !reads
            .iter()
            .any(|k| k.contains("SCHEDULE_TOKEN") || k.contains("FACTORY_CI_VAULT")),
        "{reads:?}"
    );
    assert!(
        !m.text("bws.calls").contains("FACTORY_CI_SCHEDULE_TOKEN"),
        "the schedule token is not an allowed name"
    );
}

#[test]
fn the_rules_call_is_made_once_by_the_run_itself() {
    let m = M::new(&vault_claim());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    let calls: Vec<_> = m
        .hub
        .urls()
        .into_iter()
        .filter(|(_, u)| u.contains("/rules/"))
        .collect();
    assert_eq!(
        calls,
        [(
            "GET".to_string(),
            "/repos/o/r/rules/branches/main".to_string()
        )]
    );
}

// ---- plain ci and an empty step ----

#[test]
fn plain_ci_and_an_empty_step_skip_marked_steps_and_touch_no_vault() {
    // FR-005, selection table: `ci` without `--step`, and `--step ""` means none
    for step in [None, Some("")] {
        let m = M::new(&vault_claim());
        let code = m.go(&m.args("main", step));
        assert_eq!(code, 0, "{step:?}: {}", m.err.text());
        let mut ran = m.ran();
        ran.sort();
        assert_eq!(ran, ["check", "install"], "{step:?}");
        assert_eq!(m.bwl_runs(), 0);
        assert!(!m.text("bws.calls").contains("FACTORY_CI_VAULT"));
        assert!(
            m.hub.urls().iter().all(|(_, u)| !u.contains("/rules/")),
            "plain ci makes no gate call"
        );
        assert!(!m.hub.lines().iter().any(|(_, _, l)| l == "manual run"));
    }
}

#[test]
fn a_step_that_is_not_a_valid_name_is_a_bad_argument() {
    // FR-082: 64 characters at most, the step name alphabet; a repeat or a missing value is bad too
    let long = "a".repeat(65);
    for bad in ["a b", "a;b", "a/b", "../x", "--x", "a\nb", long.as_str()] {
        let m = M::new(&vault_claim());
        let code = m.go(&m.args("main", Some(bad)));
        m.refused(code, "bad arguments");
    }
    let m = M::new(&vault_claim());
    let mut a = m.args("main", Some("claim"));
    a.extend(["--step".to_string(), "claim".to_string()]);
    let code = m.go(&a);
    m.refused(code, "bad arguments");
    let m = M::new(&vault_claim());
    let mut a = m.args("main", None);
    a.push("--step".to_string());
    let code = m.go(&a);
    m.refused(code, "bad arguments");
    let ok = "a".repeat(64);
    let m = M::new(&fixture(false, "").replace("[steps.claim]", &format!("[steps.{ok}]")));
    assert_eq!(m.go(&m.args("main", Some(&ok))), 0, "{}", m.err.text());
}

// ---- the gate table: every refusal before any bw-list call ----

#[test]
fn every_ref_except_main_is_refused_when_a_step_is_set() {
    // I15, D9: the runner is the single enforcement point for the ref
    for r in [
        "dev",
        "main2",
        "Main",
        "release/1.0",
        "feature/x",
        "pull/12/merge",
        "refs/heads/main",
        "refs/pull/1/head",
        "fork/main",
        "main.",
        "main-old",
        "m",
    ] {
        let m = M::new(&vault_claim());
        let code = m.go(&m.args(r, Some("claim")));
        m.refused(code, "step not allowed");
    }
}

#[test]
fn a_pull_request_or_fork_style_ref_is_not_a_way_around_the_gate() {
    // refs the arg parser rejects stay `bad arguments`, and none reaches a vault call
    for r in ["someone:main", "refs/pull/1/merge:x", "main..dev", "-x", ""] {
        let m = M::new(&vault_claim());
        let code = m.go(&m.args(r, Some("claim")));
        assert_eq!(code, 1, "{r:?}");
        assert_eq!(m.bwl_runs(), 0, "{r:?}");
        assert_eq!(m.containers(), 0, "{r:?}");
    }
}

#[test]
fn an_unmarked_or_unknown_name_is_refused_not_run_without_secrets() {
    for name in [
        "check", "install", "nope", "CLAIM", "claim2", "clai", "ci", "runner",
    ] {
        let m = M::new(&vault_claim());
        let code = m.step(name);
        m.refused(code, "step not allowed");
    }
}

#[test]
fn a_repo_that_is_not_private_is_refused() {
    let m = M::new(&vault_claim());
    m.hub.private.store(false, Ordering::SeqCst);
    let code = m.step("claim");
    m.refused(code, "step not allowed");
}

#[test]
fn secret_branches_must_be_exactly_main() {
    for extra in [
        "secret_branches = [\"main\", \"dev\"]",
        "secret_branches = [\"ma*\"]",
        "secret_branches = [\"dev\"]",
        "secret_branches = [\"main\", \"main\"]",
        "secret_branches = [\"release/*\"]",
        "",
    ] {
        let mut m = M::new(&vault_claim());
        m.watch_extra = extra.to_string();
        let code = m.step("claim");
        m.refused(code, "step not allowed");
    }
    let mut m = M::new(&vault_claim());
    m.watch_extra = MAIN_ONLY.to_string();
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
}

#[test]
fn an_unprotected_main_ends_main_not_protected_before_any_bw_list_call() {
    // FR-086, T036: `ci --step` ends `[runner] main not protected`
    let cases: [(&str, u16, &str); 10] = [
        ("no rules", 200, "[]"),
        ("no pull request", 200, "[{\"type\":\"non_fast_forward\"},{\"type\":\"deletion\"}]"),
        ("no deletion", 200, "[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"require_code_owner_review\":true}},{\"type\":\"non_fast_forward\"}]"),
        ("no code owner", 200, "[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"require_code_owner_review\":false}},{\"type\":\"non_fast_forward\"},{\"type\":\"deletion\"}]"),
        ("zero approvals", 200, "[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":0,\"require_code_owner_review\":true}},{\"type\":\"non_fast_forward\"},{\"type\":\"deletion\"}]"),
        ("no stale dismissal", 200, "[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"require_code_owner_review\":true,\"dismiss_stale_reviews_on_push\":false,\"require_last_push_approval\":true}},{\"type\":\"non_fast_forward\"},{\"type\":\"deletion\"}]"),
        ("no last push approval", 200, "[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"require_code_owner_review\":true,\"dismiss_stale_reviews_on_push\":true,\"require_last_push_approval\":false}},{\"type\":\"non_fast_forward\"},{\"type\":\"deletion\"}]"),
        ("403", 403, "{\"message\":\"forbidden\"}"),
        ("404", 404, "{\"message\":\"Not Found\"}"),
        ("unreadable", 200, "this is not json"),
    ];
    for (label, status, body) in cases {
        let m = M::new(&vault_claim());
        *m.hub.rules.lock().unwrap() = (status, body.to_string());
        let code = m.step("claim");
        m.refused(code, "main not protected");
        assert_eq!(code, 1, "{label}");
    }
}

#[test]
fn the_override_runs_the_step_writes_the_warning_and_skips_the_rules_call() {
    // FR-086: `main unprotected accepted`
    let mut m = M::new(&vault_claim());
    m.watch_extra = format!("{MAIN_ONLY}\naccept_unprotected_main = true");
    *m.hub.rules.lock().unwrap() = (200, "[]".to_string());
    assert_eq!(m.step("claim"), 0, "{}", m.err.text());
    assert!(m
        .hub
        .lines()
        .iter()
        .any(|(s, _, l)| s == "ci" && l == "main unprotected accepted"));
    assert!(m.hub.urls().iter().all(|(_, u)| !u.contains("/rules/")));
}

#[test]
fn the_override_does_not_lift_the_other_checks() {
    let mut m = M::new(&vault_claim());
    m.watch_extra = format!("{MAIN_ONLY}\naccept_unprotected_main = true");
    let code = m.go(&m.args("dev", Some("claim")));
    m.refused(code, "step not allowed");
    let m = {
        let mut m = M::new(&vault_claim());
        m.watch_extra = format!("{MAIN_ONLY}\naccept_unprotected_main = true");
        m
    };
    let code = m.step("check");
    m.refused(code, "step not allowed");
}

// ---- the vault read inside a manual run ----

#[test]
fn a_failing_bw_list_ends_vault_unavailable_with_no_container_and_no_leak() {
    // FR-076, FR-045: every exit 11 to 15 and a missing script end the same fixed line
    for code in [11, 12, 13, 14, 15, 1] {
        let mut m = M::new(&vault_claim());
        m.bwl_code = code;
        let c = m.step("claim");
        assert_eq!(c, 1);
        assert_eq!(m.err.text(), "[runner] vault unavailable\n", "exit {code}");
        assert_eq!(m.containers(), 0, "exit {code}");
        m.assert_no_leak();
    }
    let mut m = M::new(&vault_claim());
    m.bw_list_path = Some("/nonexistent/bw-list".to_string());
    assert_eq!(m.step("claim"), 1);
    assert_eq!(m.err.text(), "[runner] vault unavailable\n");
}

#[test]
fn a_missing_vault_key_in_the_store_ends_vault_unavailable_before_bw_list() {
    // FR-045: reason `key`
    let mut m = M::new(&vault_claim());
    m.store_vault_keys = false;
    assert_eq!(m.step("claim"), 1);
    assert_eq!(m.err.text(), "[runner] vault unavailable\n");
    assert_eq!(m.bwl_runs(), 0);
    assert_eq!(m.containers(), 0);
}

#[test]
fn a_results_string_equal_to_a_vault_value_refuses_the_pipeline_after_the_read() {
    // FR-087: overlap, no container
    let toml = fixture(
        false,
        &format!("vault = [{USER}, {PASS}]\nresults = [\"{V_USER}\"]"),
    );
    let m = M::new(&toml);
    assert_eq!(m.step("claim"), 1);
    assert_eq!(m.err.text(), "[runner] pipeline file refused\n");
    assert_eq!(m.containers(), 0);
    m.assert_no_leak();
}

#[test]
fn the_four_other_keys_stay_the_only_ones_a_plain_run_reads() {
    // the allowed names of the one bws call grow only for a `--step` run of a vault step
    let m = M::new(&vault_claim());
    assert_eq!(m.go(&m.args("main", None)), 0, "{}", m.err.text());
    assert_eq!(m.blocks("bws.calls").len(), 1);
}

// ---- local ----

fn local_dir(toml: &str) -> (PathBuf, PathBuf) {
    let root = std::env::temp_dir().join(format!("fci-manual-local-{}", random_id()));
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join(".factory-ci.toml"), toml).unwrap();
    let d = root.display();
    let engine = root.join("engine.sh");
    crate::fake::write_exec(
        &engine,
        &format!("#!/bin/sh\nprintf '%s\\n' \"$@\" '=====' >> '{d}/calls'\nexit 0\n"),
    );
    (root, engine)
}

#[test]
fn local_with_a_marked_vault_step_ends_vault_unavailable_and_starts_nothing() {
    // contracts "Manual run": `local` never reads the vault
    let (root, engine) = local_dir(&vault_claim());
    let r = crate::job::local_with(
        &root,
        Some("claim"),
        engine.to_str().unwrap(),
        false,
        &|_| None,
        crate::ship::Timing::default(),
    );
    let err = r.unwrap_err();
    assert!(err.contains("vault unavailable"), "{err}");
    assert!(!root.join("calls").exists(), "the engine was called");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn plain_local_skips_marked_steps_and_reads_neither_vault_nor_secrets() {
    let (root, engine) = local_dir(&fixture(
        false,
        &format!("secrets = [\"HG_API\"]\nvault = [{USER}]"),
    ));
    let reads: Arc<Mutex<Vec<String>>> = Arc::default();
    let seen = reads.clone();
    let env = move |k: &str| {
        seen.lock().unwrap().push(k.to_string());
        None
    };
    let r = crate::job::local_with(
        &root,
        None,
        engine.to_str().unwrap(),
        false,
        &env,
        crate::ship::Timing::default(),
    );
    assert_eq!(r, Ok(true));
    let calls = std::fs::read_to_string(root.join("calls")).unwrap_or_default();
    assert!(
        calls.contains("-install") && calls.contains("-check"),
        "{calls}"
    );
    assert!(!calls.contains("-claim"), "{calls}");
    assert!(!reads.lock().unwrap().iter().any(|k| k == "HG_API"));
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_manual_vault_failure_ships_its_closed_reason_and_prints_only_the_fixed_line() {
    // loki-lines.md: `vault unavailable <reason>` from the closed list; the terminal never gets the reason
    for (code, reason) in [
        (11, "login"),
        (12, "unlock"),
        (13, "list"),
        (14, "bw"),
        (15, "wipe"),
    ] {
        let mut m = M::new(&vault_claim());
        m.bwl_code = code;
        assert_eq!(m.step("claim"), 1, "exit {code}");
        let ci: Vec<String> = m
            .hub
            .lines()
            .into_iter()
            .filter(|(s, _, _)| s == "ci")
            .map(|(_, _, l)| l)
            .collect();
        assert!(
            ci.contains(&format!("vault unavailable {reason}")),
            "exit {code}: {ci:?}"
        );
        assert_eq!(m.err.text(), "[runner] vault unavailable\n", "exit {code}");
        assert_eq!(m.containers(), 0, "exit {code}");
    }
    let mut m = M::new(&vault_claim());
    m.store_vault_keys = false;
    assert_eq!(m.step("claim"), 1);
    let ci: Vec<String> = m.hub.lines().into_iter().map(|(_, _, l)| l).collect();
    assert!(ci.contains(&"vault unavailable key".to_string()), "{ci:?}");
}
