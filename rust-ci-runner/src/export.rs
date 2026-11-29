//! `rust-ci-runner export-secrets`: copies the mapped slots of standard input into the secret store project
//! the pipelines read (FR-004 to FR-030). Output is a closed set of lines: slot numbers and counts only. This
//! file names no vendor; `store.rs` owns every call to the secret store.

use crate::ci::{self, Seams, Shared, Streams};
use crate::job::project_dir;
use crate::log::Log;
use crate::pipeline::{self, valid_name};
use crate::projects::folder_name_ok;
use crate::redact::Redactor;
use crate::store::{self, Row};
use crate::util::random_id;
use crate::watch;
use serde::de::{Deserialize, Deserializer, MapAccess, Visitor};
use std::io::{Read, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex};

/// Standard input holds at most this many bytes.
const MAX_STDIN: u64 = 1_048_576;
const MAX_CHARS: usize = 25_000;
const MAX_BYTES: usize = 32_768;

#[derive(Debug, PartialEq, Clone, Copy)]
pub(crate) enum Reason {
    TooShort,
    TooLong,
    Refused,
}

impl Reason {
    fn text(self) -> &'static str {
        match self {
            Reason::TooShort => "too short",
            Reason::TooLong => "too long",
            Reason::Refused => "refused",
        }
    }
}

/// What one mapped slot holds. No `Debug`: `Value` is a secret.
pub(crate) enum Outcome {
    Skip,
    Value(String),
    Bad(Reason),
}

#[derive(Debug, PartialEq)]
pub(crate) struct Unreadable;

#[derive(Debug, PartialEq)]
pub(crate) enum Action {
    Create,
    /// The id of the one stored row to change.
    Edit(String),
    Same,
    Ambiguous,
}

#[derive(Debug, Default, PartialEq)]
pub(crate) struct Counts {
    pub created: usize,
    pub updated: usize,
    pub unchanged: usize,
    pub skipped: usize,
    pub failed: usize,
}

impl Counts {
    pub(crate) fn total(&self) -> usize {
        self.created + self.updated + self.unchanged + self.skipped + self.failed
    }

    /// The text after `[export] `.
    pub(crate) fn line(&self, dry_run: bool) -> String {
        let (c, u) = if dry_run {
            ("dry run: would create", "would update")
        } else {
            ("created", "updated")
        };
        format!(
            "{c} {}, {u} {}, unchanged {}, skipped {}, failed {}",
            self.created, self.updated, self.unchanged, self.skipped, self.failed
        )
    }
}

/// `1` to `100`, digits only, no leading zero.
pub(crate) fn parse_entry(s: &str) -> Option<usize> {
    if s.starts_with('0') || s.len() > 3 || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok().filter(|n| (1..=100).contains(n))
}

/// Why a value may not be written, or `None`. Not called for an empty value. A trailing newline is refused
/// on top of `usable_secret` (FR-017): a value read from the web form ends in one by mistake.
pub(crate) fn value_problem(v: &str) -> Option<Reason> {
    if v.contains('\0') {
        return Some(Reason::Refused);
    }
    if v.chars().count() > MAX_CHARS || v.len() > MAX_BYTES {
        return Some(Reason::TooLong);
    }
    if v.lines()
        .map(str::trim)
        .any(|l| !l.is_empty() && l.chars().count() < 8)
    {
        return Some(Reason::TooShort);
    }
    (!store::usable_secret(v) || v.ends_with('\n')).then_some(Reason::Refused)
}

/// The object of slot values: a repeated key or a non-string value fails the whole input.
struct Slots(Vec<(String, String)>);

impl<'de> Deserialize<'de> for Slots {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Pairs;
        impl<'de> Visitor<'de> for Pairs {
            type Value = Slots;

            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("an object of strings")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut m: A) -> Result<Slots, A::Error> {
                let mut pairs = Vec::new();
                while let Some(kv) = m.next_entry::<String, String>()? {
                    pairs.push(kv);
                }
                Ok(Slots(pairs))
            }
        }
        d.deserialize_map(Pairs)
    }
}

/// The value of each mapped slot, in map order. Only mapped keys are looked up; the rest is dropped unread
/// (but the whole text must be one object of strings with no repeated key).
pub(crate) fn pick_values(
    map: &[(usize, String)],
    json: &str,
) -> Result<Vec<(usize, Outcome)>, Unreadable> {
    if json.len() as u64 > MAX_STDIN {
        return Err(Unreadable);
    }
    let Slots(pairs) = serde_json::from_str(json).map_err(|_| Unreadable)?;
    let mut seen = std::collections::HashSet::new();
    if !pairs.iter().all(|(k, _)| seen.insert(k)) {
        return Err(Unreadable);
    }
    Ok(map
        .iter()
        .map(|(slot, _)| {
            let key = format!("EXPORT_{slot:02}");
            let outcome = match pairs.iter().find(|(k, _)| *k == key) {
                Some((_, v)) if !v.is_empty() => match value_problem(v) {
                    Some(r) => Outcome::Bad(r),
                    None => Outcome::Value(v.clone()),
                },
                _ => Outcome::Skip,
            };
            (*slot, outcome)
        })
        .collect())
}

/// Create, change or leave one name, from the rows of the target project. Two rows with the name are never
/// touched. Nothing here removes a row.
pub(crate) fn decide(rows: &[Row], name: &str, value: &str) -> Action {
    let mut hits = rows.iter().filter(|r| r.key == name);
    match (hits.next(), hits.next()) {
        (None, _) => Action::Create,
        (Some(r), None) if r.value == value => Action::Same,
        (Some(r), None) => Action::Edit(r.id.clone()),
        (Some(_), Some(_)) => Action::Ambiguous,
    }
}

/// The slots whose name the watch entry does not list.
pub(crate) fn check_listed(map: &[(usize, String)], listed: &[String]) -> Result<(), Vec<usize>> {
    let unlisted: Vec<usize> = map
        .iter()
        .filter(|(_, n)| !listed.contains(n))
        .map(|(s, _)| *s)
        .collect();
    if unlisted.is_empty() {
        Ok(())
    } else {
        Err(unlisted)
    }
}

/// The project the pipelines of the entry read: the docker one for an `allow_docker` entry.
pub(crate) fn target_project(
    allow_docker: bool,
    env: &dyn Fn(&str) -> Option<String>,
) -> Option<String> {
    let var = if allow_docker {
        store::DOCKER_PROJECT_VAR
    } else {
        store::PROJECT_VAR
    };
    env(var).filter(|p| store::valid_project(p))
}

struct Args {
    entry: usize,
    folder: String,
    dry_run: bool,
    work: String,
}

/// Strict: no unknown flag, no repeated flag, no value that starts with `--`, no stray word.
fn parse_args(args: &[String]) -> Option<Args> {
    let (mut entry, mut folder, mut work) = (None, None, None);
    let mut dry_run = false;
    let mut it = args.iter();
    while let Some(flag) = it.next() {
        if flag == "--dry-run" {
            if std::mem::replace(&mut dry_run, true) {
                return None;
            }
            continue;
        }
        let slot = match flag.as_str() {
            "--entry" => &mut entry,
            "--folder" => &mut folder,
            "--work" => &mut work,
            _ => return None,
        };
        let v = it.next().filter(|v| !v.starts_with("--"))?;
        if slot.replace(v.clone()).is_some() {
            return None;
        }
    }
    let folder = folder.unwrap_or_else(|| ".".to_string());
    let work = work.filter(|w| ci::work_ok(w))?;
    if folder != "." && !folder_name_ok(&folder) {
        return None;
    }
    Some(Args {
        entry: parse_entry(&entry?)?,
        folder,
        dry_run,
        work,
    })
}

/// Removes what this run checked out under `--work`, on every path out of `export`, a panic included.
struct Cleanup {
    work: String,
    prefix: String,
}

impl Drop for Cleanup {
    fn drop(&mut self) {
        let Ok(dir) = std::fs::read_dir(&self.work) else {
            return;
        };
        for e in dir.flatten() {
            if e.file_name().to_string_lossy().starts_with(&self.prefix) {
                let _ = std::fs::remove_dir_all(e.path());
            }
        }
    }
}

fn read_stdin(r: &mut dyn Read) -> Result<String, Unreadable> {
    let mut buf = Vec::new();
    r.take(MAX_STDIN + 1)
        .read_to_end(&mut buf)
        .map_err(|_| Unreadable)?;
    String::from_utf8(buf).map_err(|_| Unreadable)
}

/// Runs the export and returns the exit code: 0 when no slot failed, 1 for anything else. `tokens` is
/// (read, write): the read token fetches the watch list and the clone token, the write token touches the
/// target project only.
pub fn run(
    args: &[String],
    tokens: (&str, &str),
    env: &dyn Fn(&str) -> Option<String>,
    mut stdin: Box<dyn Read + Send>,
    seams: &Seams,
    out: Box<dyn Write + Send>,
    err: Box<dyn Write + Send>,
) -> i32 {
    let streams = Streams {
        out: Shared(Arc::new(Mutex::new(out))),
        err: Shared(Arc::new(Mutex::new(err))),
    };
    let log = streams.log(
        Redactor::new([tokens.0.to_string(), tokens.1.to_string()]),
        &None,
    );
    match catch_unwind(AssertUnwindSafe(|| {
        export(args, tokens, env, &mut *stdin, seams, &log)
    })) {
        Ok(code) => code,
        Err(_) => {
            log.fault("internal error");
            1
        }
    }
}

fn export(
    args: &[String],
    (read_token, write_token): (&str, &str),
    env: &dyn Fn(&str) -> Option<String>,
    stdin: &mut dyn Read,
    s: &Seams,
    log: &Log,
) -> i32 {
    let fail = |text: &str| -> i32 {
        log.fault(text);
        1
    };
    let Some(a) = parse_args(args) else {
        return fail("bad arguments");
    };
    if read_token.is_empty() || write_token.is_empty() {
        return fail("secret store rejected the access token");
    }
    let (bin, limit) = s.store();
    let server = env(store::SERVER_URL_VAR).filter(|v| !v.is_empty());
    let server = server.as_deref();
    let project = env(store::PROJECT_VAR).filter(|v| !v.is_empty());
    // The watch list and the clone token come from one list of the read token.
    let json = match store::fetch_json(bin, read_token, server, limit, project.as_deref()) {
        Ok(j) => j,
        Err(e) => return fail(&e.to_string()),
    };
    let sec = match store::parse_list(&json) {
        Ok(v) => v,
        // a missing or unusable key has no fixed fault text of its own
        Err(_) => return fail("secret store unreachable"),
    };
    let owner = env("GITHUB_REPOSITORY_OWNER").unwrap_or_default();
    let list = store::watch_text(&json)
        .ok()
        .and_then(|text| watch::parse_lenient(&text).ok())
        .and_then(|l| watch::keep_owner(l, &owner).ok());
    let Some(list) = list else {
        return fail("watch list unusable");
    };
    let found = list.entries.into_iter().find(|e| e.number == a.entry);
    let Some((entry, id)) = found.and_then(|e| e.id.map(|id| (e, id))) else {
        return fail("repository not in the watch list");
    };
    log.event("export", &format!("entry {}", a.entry));
    log.add_secrets(vec![sec.token.clone()]);
    let run_id = env("GITHUB_RUN_ID")
        .filter(|v| valid_name(v))
        .unwrap_or_else(random_id);
    let _cleanup = Cleanup {
        work: a.work.clone(),
        prefix: format!("ci-{run_id}-"),
    };
    let Ok(branch) = ci::identity(&entry.repo, id, &sec.token, s) else {
        return fail("repository identity check failed");
    };
    let Ok((src, _)) = ci::fetch_ref(&entry.repo, &branch, &run_id, &a.work, &sec.token, s) else {
        return fail("clone failed");
    };
    // Any read problem is one fixed line: the error text of the system may name a path.
    let Ok(text) = project_dir(&src, &a.folder).and_then(|dir| pipeline::read_file(&dir)) else {
        return fail("no .factory-ci.toml");
    };
    let map = match pipeline::parse_export(&text) {
        Ok(m) => m,
        Err(lines) => {
            if lines == ["no export table"] || lines == ["export list is empty"] {
                return fail(&lines[0]);
            }
            for line in &lines {
                log.event("export", line);
            }
            return fail("export list refused");
        }
    };
    if let Err(slots) = check_listed(&map, &entry.secrets) {
        for n in slots {
            log.event("export", &format!("slot {n:02}: not allowed"));
        }
        return fail("export list refused");
    }
    let Some(target) = target_project(entry.allow_docker, env) else {
        return fail("export project unusable");
    };
    let Ok(picked) = read_stdin(stdin).and_then(|t| pick_values(&map, &t)) else {
        return fail("export secrets unreadable");
    };
    let rows = match store::list_rows(bin, write_token, server, limit, &target) {
        Ok(r) => r,
        Err(e) => return fail(&e.to_string()),
    };
    let mut counts = Counts::default();
    for ((slot, name), (_, outcome)) in map.iter().zip(picked) {
        let say = |reason: &str| log.event("export", &format!("slot {slot:02}: {reason}"));
        let value = match outcome {
            Outcome::Skip => {
                counts.skipped += 1;
                say("empty");
                continue;
            }
            Outcome::Bad(r) => {
                counts.failed += 1;
                say(r.text());
                continue;
            }
            Outcome::Value(v) => v,
        };
        let action = decide(&rows, name, &value);
        let result = match (&action, a.dry_run) {
            (Action::Same, _) => {
                counts.unchanged += 1;
                continue;
            }
            (Action::Ambiguous, _) => {
                counts.failed += 1;
                say("ambiguous");
                continue;
            }
            (_, true) => Ok(()),
            (Action::Create, false) => {
                store::create_secret(bin, write_token, server, limit, &target, name, &value)
            }
            (Action::Edit(row), false) => {
                store::edit_secret(bin, write_token, server, limit, row, &value)
            }
        };
        match (result, action) {
            (Err(_), _) => {
                counts.failed += 1;
                say("write failed");
            }
            (Ok(()), Action::Create) => counts.created += 1,
            (Ok(()), _) => counts.updated += 1,
        }
    }
    debug_assert_eq!(counts.total(), map.len());
    log.event("export", &counts.line(a.dry_run));
    i32::from(counts.failed > 0)
}
