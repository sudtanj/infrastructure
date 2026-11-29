//! T009: the in-memory `Api`, test-only. Unlike `HttpApi` it does not check sha shapes (tests use
//! short names like `c0`). A post replaces the status of the same context on that sha.
//!
//! Semantics the tests rely on:
//! - `branches` fails like `HttpApi` for a repo with more than `MAX_LISTED_BRANCHES` branches.
//! - Every `Api` call appends one string to `calls()`: `user`, `repo <r>`, `branches <r>`,
//!   `tree <r> <sha>`, `status <r> <sha>`, `commits <r> <tip>`, `compare <r> <base> <head>`,
//!   `post <r> <sha> <context> <state>`. `fail(prefix, err)` makes every later call whose string
//!   starts with `prefix` return `err` (it is still recorded in `calls()`, but not in `posts()`).
//! - `reads()` counts every call except `post`; `writes()` counts successful posts.
//! - A successful post is appended to the statuses of that sha (creator = the fake's user,
//!   `updated_at` = the fake's `now`), so a second plan sees it.
//! - `set_status*` ages are seconds before `now`; `set_commits` dates are ages the same way.
//! - Unset answers: `repo` gives id 1, not private, default branch `main`; `branches`, `status`,
//!   `commits` give empty lists; `tree` gives an empty tree; `compare` gives no files.
//! - `set_tree_truncated`: the recursive call answers `truncated: true` with no entries; the
//!   non-recursive call on `commit_sha` answers `root` as `(name, kind, object sha)`; a call on an
//!   object sha in `sub` answers that folder's `(path, kind)` entries.
use crate::github::{
    Api, ApiError, Branch, ChangedFile, Commit, Release, Repo, Rule, StatusEntry, Tree, TreeEntry,
    MAX_LISTED_BRANCHES,
};
use std::collections::HashMap;
use std::sync::{Mutex, MutexGuard};

#[derive(Clone, Debug, PartialEq)]
pub struct Post {
    pub repo: String,
    pub sha: String,
    pub context: String,
    pub state: String,
    pub description: String,
}

type Key = (String, String);

struct State {
    user: String,
    now: i64,
    repos: HashMap<String, Repo>,
    branches: HashMap<String, Vec<Branch>>,
    trees: HashMap<Key, Tree>,
    roots: HashMap<Key, Tree>,
    subs: HashMap<Key, Tree>,
    statuses: HashMap<Key, Vec<StatusEntry>>,
    commits: HashMap<Key, Vec<Commit>>,
    changed: HashMap<(String, String, String), Option<Vec<ChangedFile>>>,
    fails: Vec<(String, ApiError)>,
    calls: Vec<String>,
    reads: usize,
    writes: usize,
    posts: Vec<Post>,
    files: HashMap<(String, String, String), String>,
    releases: HashMap<(String, String), Release>,
    rules: HashMap<String, Vec<Rule>>,
}

pub struct FakeApi(Mutex<State>);

fn key(r: &str, s: &str) -> Key {
    (r.to_string(), s.to_string())
}

/// Unix seconds to `YYYY-MM-DDTHH:MM:SSZ` (civil from days, Hinnant).
fn rfc3339(t: i64) -> String {
    let (days, rem) = (t.div_euclid(86_400), t.rem_euclid(86_400));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60
    )
}

fn tree_of(entries: &[(&str, &str)]) -> Tree {
    let entries = entries
        .iter()
        .map(|(p, k)| TreeEntry {
            path: p.to_string(),
            kind: k.to_string(),
        })
        .collect();
    Tree {
        entries,
        ..Tree::default()
    }
}

impl FakeApi {
    pub fn new(user: &str, now: i64) -> FakeApi {
        FakeApi(Mutex::new(State {
            user: user.to_string(),
            now,
            repos: HashMap::new(),
            branches: HashMap::new(),
            trees: HashMap::new(),
            roots: HashMap::new(),
            subs: HashMap::new(),
            statuses: HashMap::new(),
            commits: HashMap::new(),
            changed: HashMap::new(),
            fails: Vec::new(),
            calls: Vec::new(),
            reads: 0,
            writes: 0,
            posts: Vec::new(),
            files: HashMap::new(),
            releases: HashMap::new(),
            rules: HashMap::new(),
        }))
    }

    fn st(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    /// Records the call; returns the state, or the injected error for the first matching prefix.
    fn begin(&self, call: String, read: bool) -> Result<MutexGuard<'_, State>, ApiError> {
        let mut s = self.st();
        if read {
            s.reads += 1;
        }
        let err = s
            .fails
            .iter()
            .find(|(p, _)| call.starts_with(p.as_str()))
            .map(|(_, e)| e.clone());
        s.calls.push(call);
        match err {
            Some(e) => Err(e),
            None => Ok(s),
        }
    }

    pub fn set_repo(&self, repo: &str, id: u64, private: bool, default_branch: &str) {
        let r = Repo {
            id,
            private,
            default_branch: default_branch.to_string(),
        };
        self.st().repos.insert(repo.to_string(), r);
    }
    pub fn set_branch(&self, repo: &str, name: &str, sha: &str) {
        let b = Branch {
            name: name.to_string(),
            sha: sha.to_string(),
        };
        self.st()
            .branches
            .entry(repo.to_string())
            .or_default()
            .push(b);
    }
    pub fn set_tree(&self, repo: &str, commit_sha: &str, entries: &[(&str, &str)]) {
        self.st()
            .trees
            .insert(key(repo, commit_sha), tree_of(entries));
    }
    pub fn set_tree_truncated(
        &self,
        repo: &str,
        commit_sha: &str,
        root: &[(&str, &str, &str)],
        sub: &[(&str, &[(&str, &str)])],
    ) {
        let mut s = self.st();
        let pairs: Vec<(&str, &str)> = root.iter().map(|(n, k, _)| (*n, *k)).collect();
        let mut t = tree_of(&pairs);
        t.shas = root
            .iter()
            .map(|(n, _, o)| (n.to_string(), o.to_string()))
            .collect();
        s.roots.insert(key(repo, commit_sha), t);
        for (obj, entries) in sub {
            s.subs.insert(key(repo, obj), tree_of(entries));
        }
    }
    pub fn set_status(
        &self,
        repo: &str,
        sha: &str,
        context: &str,
        state: &str,
        age_secs: i64,
        description: &str,
    ) {
        let user = self.st().user.clone();
        self.set_status_by(repo, sha, context, state, age_secs, description, &user);
    }
    pub fn set_status_raw(
        &self,
        repo: &str,
        sha: &str,
        context: &str,
        state: &str,
        updated_at: &str,
        description: &str,
    ) {
        let mut s = self.st();
        let e = StatusEntry {
            context: context.to_string(),
            state: state.to_string(),
            updated_at: updated_at.to_string(),
            description: description.to_string(),
            creator_login: s.user.clone(),
        };
        s.statuses.entry(key(repo, sha)).or_default().push(e);
    }
    #[allow(clippy::too_many_arguments)]
    pub fn set_status_by(
        &self,
        repo: &str,
        sha: &str,
        context: &str,
        state: &str,
        age_secs: i64,
        description: &str,
        creator: &str,
    ) {
        let mut s = self.st();
        let e = StatusEntry {
            context: context.to_string(),
            state: state.to_string(),
            updated_at: rfc3339(s.now - age_secs),
            description: description.to_string(),
            creator_login: creator.to_string(),
        };
        s.statuses.entry(key(repo, sha)).or_default().push(e);
    }
    pub fn set_commits(&self, repo: &str, tip: &str, list: Vec<(String, Vec<String>, i64)>) {
        let mut s = self.st();
        let now = s.now;
        let v = list
            .into_iter()
            .map(|(sha, parents, age)| Commit {
                sha,
                parents,
                date: rfc3339(now - age),
            })
            .collect();
        s.commits.insert(key(repo, tip), v);
    }
    pub fn set_changed(&self, repo: &str, base: &str, head: &str, files: &[(&str, Option<&str>)]) {
        let v = files
            .iter()
            .map(|(f, p)| ChangedFile {
                filename: f.to_string(),
                previous_filename: p.map(str::to_string),
            })
            .collect();
        self.st()
            .changed
            .insert((repo.into(), base.into(), head.into()), Some(v));
    }
    pub fn set_changed_unknown(&self, repo: &str, base: &str, head: &str) {
        self.st()
            .changed
            .insert((repo.into(), base.into(), head.into()), None);
    }
    /// 011: the text `file` answers for `path` at commit `sha`; unset answers `Ok(None)`.
    pub fn set_file(&self, repo: &str, sha: &str, path: &str, text: &str) {
        let k = (repo.into(), sha.into(), path.into());
        self.st().files.insert(k, text.to_string());
    }
    /// 011: a claim release; `release` answers it with the fake's clock as the `Date`.
    pub fn set_release(&self, repo: &str, tag: &str, id: u64, body: &str) {
        let r = Release {
            id,
            body: body.to_string(),
        };
        self.st().releases.insert((repo.into(), tag.into()), r);
    }
    /// 011: what `rules` answers for `repo` on any branch; unset answers an empty list (no rule).
    pub fn set_rules(&self, repo: &str, rules: Vec<Rule>) {
        self.st().rules.insert(repo.to_string(), rules);
    }
    /// 011: moves the clock the next calls see (statuses posted, the release `Date`).
    pub fn set_now(&self, now: i64) {
        self.st().now = now;
    }
    pub fn fail(&self, prefix: &str, err: ApiError) {
        self.st().fails.push((prefix.to_string(), err));
    }
    pub fn calls(&self) -> Vec<String> {
        self.st().calls.clone()
    }
    pub fn reads(&self) -> usize {
        self.st().reads
    }
    pub fn writes(&self) -> usize {
        self.st().writes
    }
    pub fn posts(&self) -> Vec<Post> {
        self.st().posts.clone()
    }
}

impl Api for FakeApi {
    fn file(&self, r: &str, sha: &str, path: &str) -> Result<Option<String>, ApiError> {
        let s = self.begin(format!("file {r} {sha} {path}"), true)?;
        let k = (r.to_string(), sha.to_string(), path.to_string());
        Ok(s.files.get(&k).cloned())
    }

    fn release(&self, r: &str, tag: &str) -> Result<(Option<Release>, i64), ApiError> {
        let s = self.begin(format!("release {r} {tag}"), true)?;
        let k = (r.to_string(), tag.to_string());
        Ok((s.releases.get(&k).cloned(), s.now))
    }

    fn rules(&self, r: &str, branch: &str) -> Result<Vec<Rule>, ApiError> {
        let s = self.begin(format!("rules {r} {branch}"), true)?;
        Ok(s.rules.get(r).cloned().unwrap_or_default())
    }

    fn user(&self) -> Result<String, ApiError> {
        Ok(self.begin("user".into(), true)?.user.clone())
    }

    fn repo(&self, r: &str) -> Result<Repo, ApiError> {
        let s = self.begin(format!("repo {r}"), true)?;
        let default = Repo {
            id: 1,
            private: false,
            default_branch: "main".into(),
        };
        Ok(s.repos.get(r).cloned().unwrap_or(default))
    }

    fn branches(&self, r: &str) -> Result<Vec<Branch>, ApiError> {
        let list = self
            .begin(format!("branches {r}"), true)?
            .branches
            .get(r)
            .cloned()
            .unwrap_or_default();
        if list.len() > MAX_LISTED_BRANCHES {
            return Err(ApiError::Net(format!(
                "{r}: more than {MAX_LISTED_BRANCHES} branches"
            )));
        }
        Ok(list)
    }

    fn tree(&self, r: &str, sha: &str, recursive: bool) -> Result<Tree, ApiError> {
        let s = self.begin(format!("tree {r} {sha}"), true)?;
        let k = key(r, sha);
        if s.roots.contains_key(&k) {
            // truncated repo: the recursive call is cut off, the plain call answers the root
            return Ok(if recursive {
                Tree {
                    truncated: true,
                    ..Tree::default()
                }
            } else {
                s.roots[&k].clone()
            });
        }
        let t = s.subs.get(&k).or_else(|| s.trees.get(&k));
        Ok(t.cloned().unwrap_or_default())
    }

    fn status(&self, r: &str, sha: &str) -> Result<Vec<StatusEntry>, ApiError> {
        let s = self.begin(format!("status {r} {sha}"), true)?;
        Ok(s.statuses.get(&key(r, sha)).cloned().unwrap_or_default())
    }

    fn commits(&self, r: &str, tip: &str) -> Result<Vec<Commit>, ApiError> {
        let s = self.begin(format!("commits {r} {tip}"), true)?;
        Ok(s.commits.get(&key(r, tip)).cloned().unwrap_or_default())
    }

    fn compare(
        &self,
        r: &str,
        base: &str,
        head: &str,
    ) -> Result<Option<Vec<ChangedFile>>, ApiError> {
        let s = self.begin(format!("compare {r} {base} {head}"), true)?;
        let k = (r.to_string(), base.to_string(), head.to_string());
        Ok(s.changed.get(&k).cloned().unwrap_or(Some(Vec::new())))
    }

    fn post_status(
        &self,
        r: &str,
        sha: &str,
        context: &str,
        state: &str,
        description: &str,
        _url: Option<&str>,
    ) -> Result<(), ApiError> {
        let mut s = self.begin(format!("post {r} {sha} {context} {state}"), false)?;
        s.writes += 1;
        s.posts.push(Post {
            repo: r.into(),
            sha: sha.into(),
            context: context.into(),
            state: state.into(),
            description: description.into(),
        });
        let e = StatusEntry {
            context: context.into(),
            state: state.into(),
            updated_at: rfc3339(s.now),
            description: description.into(),
            creator_login: s.user.clone(),
        };
        let list = s.statuses.entry(key(r, sha)).or_default();
        list.retain(|x| x.context != context);
        list.push(e);
        Ok(())
    }
}

/// Writes an executable test stub. A child writes it, so this process holds no write descriptor: another
/// thread that forks while one is open leaks it into its child and the exec of the stub fails with ETXTBSY.
pub(crate) fn write_exec(path: &std::path::Path, text: &str) {
    use std::os::unix::fs::PermissionsExt;
    let done = std::process::Command::new("/bin/sh")
        .args(["-c", "printf '%s' \"$0\" > \"$1\"", text])
        .arg(path)
        .status()
        .expect("sh starts");
    assert!(done.success(), "cannot write {}", path.display());
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// How the next `create` of `FakeReleases` misbehaves.
#[derive(Clone, Debug, PartialEq)]
pub enum CreateFault {
    /// The release is made, the answer is lost (a timeout after the server acted).
    NetAfter,
    /// Nothing is made, no answer.
    NetBefore,
    Http(u16),
}

struct Rel {
    now: i64,
    next: u64,
    rel: std::collections::BTreeMap<String, (u64, String)>,
    calls: Vec<String>,
    faults: std::collections::VecDeque<CreateFault>,
    patch_fails: usize,
    list_fails: bool,
    delete_fails: bool,
    days: Option<i64>,
}

/// 011 T004: the in-memory `Claims`. A create of a tag that exists answers `Taken`; the lock makes
/// two racing creates serial, like GitHub. `calls()` holds `lookup <tag>`, `create <tag> <sha> <body>`,
/// `patch <id> <body>`, `list <project>`, `delete <tag>`.
pub struct FakeReleases(Mutex<Rel>);

impl FakeReleases {
    pub fn new(now: i64) -> FakeReleases {
        FakeReleases(Mutex::new(Rel {
            now,
            next: 100,
            rel: Default::default(),
            calls: Vec::new(),
            faults: Default::default(),
            patch_fails: 0,
            list_fails: false,
            delete_fails: false,
            days: None,
        }))
    }

    fn rs(&self) -> MutexGuard<'_, Rel> {
        self.0.lock().unwrap()
    }

    pub fn set_now(&self, now: i64) {
        self.rs().now = now;
    }
    /// A release that exists before the code under test runs.
    pub fn set(&self, tag: &str, body: &str) {
        let mut s = self.rs();
        s.next += 1;
        let id = s.next;
        s.rel.insert(tag.to_string(), (id, body.to_string()));
    }
    pub fn body_of(&self, tag: &str) -> Option<String> {
        self.rs().rel.get(tag).map(|(_, b)| b.clone())
    }
    pub fn tags(&self) -> Vec<String> {
        self.rs().rel.keys().cloned().collect()
    }
    pub fn calls(&self) -> Vec<String> {
        self.rs().calls.clone()
    }
    pub fn fault_next_create(&self, f: CreateFault) {
        self.rs().faults.push_back(f);
    }
    /// The next `n` patches answer `Net`.
    pub fn fail_patches(&self, n: usize) {
        self.rs().patch_fails = n;
    }
    pub fn fail_list(&self) {
        self.rs().list_fails = true;
    }
    pub fn fail_deletes(&self) {
        self.rs().delete_fails = true;
    }
    /// The token expiry (days left) that create and patch report.
    pub fn set_days_left(&self, d: Option<i64>) {
        self.rs().days = d;
    }
}

impl crate::ledger::Claims for FakeReleases {
    fn lookup(&self, tag: &str) -> Result<(Option<Release>, i64), crate::ledger::LedgerError> {
        let mut s = self.rs();
        s.calls.push(format!("lookup {tag}"));
        let r = s.rel.get(tag).map(|(id, b)| Release {
            id: *id,
            body: b.clone(),
        });
        Ok((r, s.now))
    }

    fn create(
        &self,
        tag: &str,
        sha: &str,
        body: &str,
    ) -> Result<crate::ledger::Created, crate::ledger::LedgerError> {
        use crate::ledger::{Created, LedgerError};
        let mut s = self.rs();
        s.calls.push(format!("create {tag} {sha} {body}"));
        let fault = s.faults.pop_front();
        match fault {
            Some(CreateFault::NetBefore) => return Err(LedgerError::Net),
            Some(CreateFault::Http(c)) => return Err(LedgerError::Http(c)),
            _ => {}
        }
        if s.rel.contains_key(tag) {
            return Ok(Created::Taken);
        }
        s.next += 1;
        let id = s.next;
        s.rel.insert(tag.to_string(), (id, body.to_string()));
        if fault == Some(CreateFault::NetAfter) {
            return Err(LedgerError::Net);
        }
        Ok(Created::Made {
            id,
            days_left: s.days,
        })
    }

    fn patch(&self, id: u64, body: &str) -> Result<Option<i64>, crate::ledger::LedgerError> {
        let mut s = self.rs();
        s.calls.push(format!("patch {id} {body}"));
        if s.patch_fails > 0 {
            s.patch_fails -= 1;
            return Err(crate::ledger::LedgerError::Net);
        }
        let days = s.days;
        for (i, b) in s.rel.values_mut() {
            if *i == id {
                *b = body.to_string();
            }
        }
        Ok(days)
    }

    fn list(&self, project: &str) -> Result<Vec<String>, crate::ledger::LedgerError> {
        let mut s = self.rs();
        s.calls.push(format!("list {project}"));
        if s.list_fails {
            return Err(crate::ledger::LedgerError::Net);
        }
        let prefix = format!("factory-ci-schedule/{project}/");
        Ok(s.rel
            .keys()
            .filter(|t| t.starts_with(&prefix))
            .cloned()
            .collect())
    }

    fn delete(&self, tag: &str) -> Result<(), crate::ledger::LedgerError> {
        let mut s = self.rs();
        s.calls.push(format!("delete {tag}"));
        if s.delete_fails {
            return Err(crate::ledger::LedgerError::Net);
        }
        s.rel.remove(tag);
        Ok(())
    }
}
