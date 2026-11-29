use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::path::Path;

pub const MAX_BYTES: usize = 256 * 1024;
pub const MAX_STEPS: usize = 100;
/// 011: why `for_schedule` refuses a name; `ci --step` turns it into `step not allowed`.
pub const NO_SUCH_STEP: &str = "no such step with schedule = true";

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Step {
    #[serde(default)]
    pub image: String,
    #[serde(default)]
    pub commands: Vec<String>,
    #[serde(default)]
    pub depends_on: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub secrets: Vec<String>,
    /// Seconds.
    pub timeout: Option<u64>,
    #[serde(default)]
    pub docker: bool,
    /// 011 FR-080: the step runs only on scheduled rows and `ci --step`.
    #[serde(default)]
    pub schedule: bool,
    #[serde(default)]
    pub vault: Vec<VaultEntry>,
    #[serde(default)]
    pub results: Vec<String>,
    /// Set by the tick job, never by a file: the step ships no output but `results` lines.
    #[serde(skip)]
    pub dark: bool,
}

/// One `vault = [{ domain, field, env }]` entry (011 FR-042).
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VaultEntry {
    pub domain: String,
    pub field: String,
    pub env: String,
}

/// The `[schedule]` table as written; `schedule::parse` checks the values.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ScheduleTable {
    every: String,
    offset: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    #[serde(default)]
    steps: BTreeMap<String, Step>,
    /// `parse_export` reads the table; a pipeline run ignores it.
    #[serde(default, rename = "export")]
    _export: Option<toml::Value>,
    schedule: Option<ScheduleTable>,
}

/// The file as `parse_export` reads it: the steps are not looked at.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ExportFile {
    #[serde(default, rename = "steps")]
    _steps: Option<toml::Value>,
    #[serde(default, rename = "schedule")]
    _schedule: Option<toml::Value>,
    export: Option<toml::Value>,
}

/// Slots `EXPORT_01`..`EXPORT_50`.
pub const MAX_EXPORT: usize = 50;

#[derive(Debug, Clone)]
pub struct Pipeline {
    pub steps: BTreeMap<String, Step>,
    /// 011 FR-001: the `[schedule]` table, if the file has one.
    pub schedule: Option<crate::schedule::Schedule>,
}

pub fn valid_name(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Secret names become environment variable names of the engine client, so names that
/// the client or the runner use themselves are refused.
pub fn valid_secret_name(s: &str) -> bool {
    let shape = s
        .bytes()
        .enumerate()
        .all(|(i, b)| b == b'_' || b.is_ascii_alphabetic() || (i > 0 && b.is_ascii_digit()));
    let u = s.to_ascii_uppercase();
    let exact = [
        "PATH",
        "HOME",
        "USER",
        "HOSTNAME",
        "TMPDIR",
        "SHELL",
        "FACTORY_CI_TOKEN",
        "ENV",
        "ALL_SECRETS",
        "NODE_OPTIONS",
    ];
    let prefixes = [
        "DOCKER_",
        "CONTAINER",
        "XDG_",
        "REGISTRY_",
        "FCI_",
        "FACTORY_CI",
        "GH_",
        "GITHUB_",
        "ACTIONS_",
        "RUNNER_",
        "BWS_",
        "BW_",
        "BITWARDEN",
        "BASH_",
        "ITEM_",
        "LD_",
        "GIT_",
        "SSL_",
    ];
    let reserved = exact.contains(&u.as_str())
        || prefixes.iter().any(|p| u.starts_with(p))
        || u.ends_with("_PROXY");
    !s.is_empty() && shape && !reserved
}

/// Most `vault` entries of one step and of one pipeline (011 FR-042).
const MAX_VAULT_STEP: usize = 20;
const MAX_VAULT: usize = 50;
/// Most `results` strings of a step, and the longest one (011 FR-087).
const MAX_RESULTS: usize = 8;
const MAX_RESULT_LEN: usize = 80;

/// A lower-case DNS name with a dot: labels `[a-z0-9]([a-z0-9-]*[a-z0-9])?`, 253 bytes at most.
fn valid_domain(d: &str) -> bool {
    d.len() <= 253
        && d.contains('.')
        && d.split('.').all(|l| {
            let b = l.as_bytes();
            !b.is_empty()
                && b.iter()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
                && b[0] != b'-'
                && b[b.len() - 1] != b'-'
        })
}

/// `username`, `password` or a custom field name: 1 to 128 bytes, no NUL, no newline, never `uri`.
fn valid_field(f: &str) -> bool {
    (1..=128).contains(&f.len()) && !f.contains(['\0', '\n']) && f != "uri"
}

impl Step {
    /// The rules of `schedule`, `vault` and `results` that look at one step (011 FR-042, FR-080, FR-087).
    fn schedule_problems(&self, name: &str) -> Vec<String> {
        let mut bad = Vec::new();
        if !self.schedule {
            if !self.vault.is_empty() {
                bad.push(format!("step {name}: vault needs schedule = true"));
            }
            if !self.results.is_empty() {
                bad.push(format!("step {name}: results needs schedule = true"));
            }
        } else if self.docker && !(self.vault.is_empty() && self.secrets.is_empty()) {
            bad.push(format!(
                "step {name}: a docker step cannot hold vault or secrets with schedule = true"
            ));
        }
        if self.vault.len() > MAX_VAULT_STEP {
            bad.push(format!(
                "step {name}: {} vault entries, the limit is {MAX_VAULT_STEP}",
                self.vault.len()
            ));
        }
        for (i, v) in self.vault.iter().enumerate() {
            if !valid_domain(&v.domain) {
                bad.push(format!("step {name}: vault entry {i} has a bad domain"));
            }
            if !valid_field(&v.field) {
                bad.push(format!("step {name}: vault entry {i} has a bad field"));
            }
            if !valid_secret_name(&v.env) {
                bad.push(format!("step {name}: vault entry {i} has a bad env name"));
            }
            if self.vault[..i].iter().any(|o| o.env == v.env) {
                bad.push(format!("step {name}: vault entry {i} repeats an env name"));
            }
        }
        if self.results.len() > MAX_RESULTS {
            bad.push(format!(
                "step {name}: {} results, the limit is {MAX_RESULTS}",
                self.results.len()
            ));
        }
        for (i, r) in self.results.iter().enumerate() {
            let printable = r.bytes().all(|b| (0x20..=0x7e).contains(&b));
            if !(1..=MAX_RESULT_LEN).contains(&r.len()) || !printable {
                bad.push(format!("step {name}: result {i} is not 1 to {MAX_RESULT_LEN} printable ASCII characters"));
            } else if self.results[..i].contains(r) {
                bad.push(format!("step {name}: result {i} repeats an earlier one"));
            }
        }
        bad
    }
}

/// Reads `.factory-ci.toml` from the root of a checkout. A symlink is refused: the checkout
/// is untrusted and a link could point at a file on the host.
pub fn read_file(dir: &Path) -> Result<String, String> {
    let path = dir.join(".factory-ci.toml");
    match std::fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err("no .factory-ci.toml".to_string())
        }
        Err(e) => return Err(format!("cannot read .factory-ci.toml: {e}")),
        Ok(m) if !m.is_file() => {
            return Err(".factory-ci.toml must be a regular file, not a symlink".to_string())
        }
        Ok(_) => {}
    }
    let mut buf = Vec::new();
    std::fs::File::open(&path)
        .and_then(|f| f.take(MAX_BYTES as u64 + 1).read_to_end(&mut buf))
        .map_err(|e| format!("cannot read .factory-ci.toml: {e}"))?;
    String::from_utf8(buf).map_err(|_| ".factory-ci.toml is not valid UTF-8".to_string())
}

pub fn parse(text: &str) -> Result<Pipeline, Vec<String>> {
    if text.len() > MAX_BYTES {
        return Err(vec![format!(
            "pipeline file is larger than {} KB",
            MAX_BYTES / 1024
        )]);
    }
    let file: File = toml::from_str(text).map_err(|e| vec![format!("invalid TOML: {e}")])?;
    let schedule = match file.schedule {
        None => None,
        Some(t) => {
            Some(crate::schedule::parse(&t.every, t.offset.as_deref()).map_err(|e| vec![e])?)
        }
    };
    let p = Pipeline {
        steps: file.steps,
        schedule,
    };
    let bad = p.validate();
    if bad.is_empty() {
        Ok(p)
    } else {
        Err(bad)
    }
}

/// A secret name the exporter may write: the step rule, upper case, at most 128 characters.
pub fn valid_export_name(s: &str) -> bool {
    s.len() <= 128
        && valid_secret_name(s)
        && s.bytes()
            .all(|b| b == b'_' || b.is_ascii_uppercase() || b.is_ascii_digit())
}

/// `EXPORT_01`..`EXPORT_50` to the slot number; two ASCII digits, nothing else.
fn export_slot(key: &str) -> Option<usize> {
    let n = key
        .strip_prefix("EXPORT_")
        .filter(|n| n.len() == 2 && n.bytes().all(|b| b.is_ascii_digit()))?;
    let n: usize = n.parse().ok()?;
    (1..=MAX_EXPORT).contains(&n).then_some(n)
}

/// The `[export]` table of a file: slot and name pairs sorted by slot. The steps are not checked. The lines of
/// `Err` hold a slot number and a reason at most, never a key, a name or file text.
pub fn parse_export(text: &str) -> Result<Vec<(usize, String)>, Vec<String>> {
    let one = |m: &str| Err(vec![m.to_string()]);
    if text.len() > MAX_BYTES {
        return one("file too large");
    }
    let Ok(file) = toml::from_str::<ExportFile>(text) else {
        return one("invalid TOML");
    };
    let Some(table) = file.export else {
        return one("no export table");
    };
    let toml::Value::Table(table) = table else {
        return one("export is not a table");
    };
    if table.is_empty() {
        return one("export list is empty");
    }
    let (mut pairs, mut bad) = (Vec::new(), Vec::new());
    for (key, value) in &table {
        let Some(slot) = export_slot(key) else {
            bad.push("a key is not a slot".to_string());
            continue;
        };
        match value.as_str() {
            Some(name) if !valid_export_name(name) => bad.push(format!("slot {slot:02}: bad name")),
            Some(name) if pairs.iter().any(|(_, n)| n == name) => {
                bad.push(format!("slot {slot:02}: repeated name"))
            }
            Some(name) => pairs.push((slot, name.to_string())),
            None => bad.push(format!("slot {slot:02}: bad name")),
        }
    }
    if !bad.is_empty() {
        return Err(bad);
    }
    pairs.sort();
    Ok(pairs)
}

impl Pipeline {
    fn validate(&self) -> Vec<String> {
        let mut bad = Vec::new();
        if self.steps.is_empty() {
            bad.push("no steps defined".to_string());
        }
        if self.steps.len() > MAX_STEPS {
            bad.push(format!(
                "{} steps, the limit is {MAX_STEPS}",
                self.steps.len()
            ));
        }
        for (name, s) in &self.steps {
            if !valid_name(name) {
                bad.push(format!(
                    "step name '{name}' must be 1 to 64 letters, digits, '-' or '_'"
                ));
            }
            // The runner's own containers are called factory-ci-<run>-clone and -dind; `runner` names its public lines and `ci` its log-store detail.
            if ["clone", "dind", "runner", "ci"].contains(&name.as_str()) {
                bad.push(format!("step name '{name}' is reserved"));
            }
            if s.image.trim().is_empty() {
                bad.push(format!("step {name} has no image"));
            } else if s.image.starts_with('-') {
                bad.push(format!("step {name}: image must not start with '-'"));
            }
            if s.commands.is_empty() {
                bad.push(format!("step {name} has no commands"));
            }
            for d in &s.depends_on {
                match self.steps.get(d) {
                    None => bad.push(format!("step {name} depends on unknown step {d}")),
                    Some(dep) if dep.schedule && !s.schedule => {
                        bad.push(format!("step {name} depends on the scheduled step {d}"))
                    }
                    Some(_) => {}
                }
            }
            bad.extend(s.schedule_problems(name));
            for k in s.env.keys() {
                if k.is_empty() || k.contains(['=', '\0']) {
                    bad.push(format!("step {name}: invalid env name '{k}'"));
                }
            }
            for sec in &s.secrets {
                if !valid_secret_name(sec) {
                    bad.push(format!("step {name}: invalid secret name '{sec}'"));
                }
            }
            if s.timeout.is_some_and(|t| t == 0 || t > 86400) {
                bad.push(format!("step {name}: timeout must be 1 to 86400 seconds"));
            }
        }
        bad.extend(self.vault_problems());
        if self.schedule.is_some() && !self.steps.values().any(|s| s.schedule) {
            bad.push("[schedule] needs a step with schedule = true".to_string());
        }
        let cycle = self.cycle();
        if !cycle.is_empty() {
            bad.push(format!(
                "dependency cycle among steps: {}",
                cycle.join(", ")
            ));
        }
        bad
    }

    /// Steps on a dependency cycle: peel steps nothing depends on and steps with no
    /// dependencies until no step can be peeled.
    fn cycle(&self) -> Vec<&str> {
        let mut left: BTreeSet<&str> = self.steps.keys().map(String::as_str).collect();
        loop {
            let snap = left.clone();
            left.retain(|n| {
                let has_dep = self.steps[*n]
                    .depends_on
                    .iter()
                    .any(|d| snap.contains(d.as_str()));
                let has_dependent = snap
                    .iter()
                    .any(|m| self.steps[*m].depends_on.iter().any(|d| d.as_str() == *n));
                has_dep && has_dependent
            });
            if left.len() == snap.len() {
                return left.into_iter().collect();
            }
        }
    }

    /// The named step and everything it depends on.
    pub fn only(&self, name: &str) -> Result<Pipeline, String> {
        if !self.steps.contains_key(name) {
            return Err(format!("unknown step {name}"));
        }
        Ok(self.closure(vec![name.to_string()]))
    }

    /// 011 D2: the unmarked steps only.
    pub fn for_push(&self) -> Pipeline {
        Pipeline {
            steps: self
                .steps
                .iter()
                .filter(|(_, s)| !s.schedule)
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
            schedule: self.schedule,
        }
    }

    /// 011 D2: the marked steps (all, or just `name`) and what they need, transitively. An unknown or
    /// unmarked `name` is an error.
    pub fn for_schedule(&self, name: Option<&str>) -> Result<Pipeline, String> {
        let roots: Vec<String> = match name {
            Some(n) if self.steps.get(n).is_some_and(|s| s.schedule) => vec![n.to_string()],
            Some(_) => return Err(NO_SUCH_STEP.to_string()),
            None => self
                .steps
                .iter()
                .filter(|(_, s)| s.schedule)
                .map(|(k, _)| k.clone())
                .collect(),
        };
        if roots.is_empty() {
            return Err("no step with schedule = true".to_string());
        }
        Ok(self.closure(roots))
    }

    /// The steps of `roots` and everything they depend on.
    fn closure(&self, roots: Vec<String>) -> Pipeline {
        let mut keep = BTreeSet::new();
        let mut todo = roots;
        while let Some(n) = todo.pop() {
            if keep.insert(n.clone()) {
                todo.extend(self.steps[&n].depends_on.iter().cloned());
            }
        }
        Pipeline {
            steps: self
                .steps
                .iter()
                .filter(|(k, _)| keep.contains(*k))
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
            schedule: self.schedule,
        }
    }

    /// The pipeline-wide rules of `vault` (011 FR-042): 50 entries, no clash with a step `env` key or a
    /// listed name anywhere, one `(domain, field)` per name.
    fn vault_problems(&self) -> Vec<String> {
        let mut bad = Vec::new();
        let entries: Vec<&VaultEntry> = self.steps.values().flat_map(|s| &s.vault).collect();
        if entries.len() > MAX_VAULT {
            bad.push(format!(
                "{} vault entries, the limit is {MAX_VAULT}",
                entries.len()
            ));
        }
        let mut taken: BTreeSet<&str> = BTreeSet::new();
        for s in self.steps.values() {
            taken.extend(s.env.keys().map(String::as_str));
            taken.extend(s.secrets.iter().map(String::as_str));
        }
        let mut pairs: BTreeMap<&str, (&str, &str)> = BTreeMap::new();
        for v in entries {
            if taken.contains(v.env.as_str()) {
                bad.push("a vault env name is also used by an env or secrets entry".to_string());
            }
            let pair = (v.domain.as_str(), v.field.as_str());
            if *pairs.entry(v.env.as_str()).or_insert(pair) != pair {
                bad.push("a vault env name maps to two different entries".to_string());
            }
        }
        bad
    }

    /// 011: the distinct `(domain, field)` pairs of the marked steps, sorted.
    pub fn vault_pairs(&self) -> Vec<(String, String)> {
        let pairs: BTreeSet<(String, String)> = self
            .steps
            .values()
            .filter(|s| s.schedule)
            .flat_map(|s| &s.vault)
            .map(|v| (v.domain.clone(), v.field.clone()))
            .collect();
        pairs.into_iter().collect()
    }

    /// 011: the `secrets` names of the marked steps, sorted, once each.
    pub fn scheduled_secret_names(&self) -> Vec<String> {
        let names: BTreeSet<&String> = self
            .steps
            .values()
            .filter(|s| s.schedule)
            .flat_map(|s| &s.secrets)
            .collect();
        names.into_iter().cloned().collect()
    }

    /// 011 FR-087: true when a declared `results` string of any step contains, or is contained in, a value,
    /// its base64 form or a line of 4 or more characters of it.
    pub fn results_clash(&self, values: &[String]) -> bool {
        let mut needles: Vec<String> = Vec::new();
        for v in values.iter().filter(|v| !v.is_empty()) {
            needles.push(v.clone());
            needles.push(crate::util::base64(v.as_bytes()));
            needles.extend(v.lines().filter(|l| l.len() >= 4).map(String::from));
        }
        self.steps.values().flat_map(|s| &s.results).any(|r| {
            needles
                .iter()
                .any(|n| r.contains(n.as_str()) || n.contains(r.as_str()))
        })
    }

    pub fn needs_docker(&self) -> bool {
        self.steps.values().any(|s| s.docker)
    }

    /// Looks up every listed secret. Reports every problem.
    pub fn resolve_secrets(
        &self,
        lookup: impl Fn(&str) -> Option<String>,
    ) -> Result<BTreeMap<String, String>, Vec<String>> {
        let mut out = BTreeMap::new();
        let mut bad = Vec::new();
        for (name, s) in &self.steps {
            for sec in &s.secrets {
                if let Some(v) = lookup(sec) {
                    out.insert(sec.clone(), v);
                } else {
                    bad.push(format!(
                        "step {name} requests secret {sec}, which is not defined"
                    ));
                }
            }
        }
        if bad.is_empty() {
            Ok(out)
        } else {
            Err(bad)
        }
    }

    /// Docker access needs the repository's opt-in.
    pub fn docker_problems(&self, allowed: bool) -> Vec<String> {
        self.steps
            .iter()
            .filter(|(_, s)| s.docker && !allowed)
            .map(|(name, _)| format!("step {name} needs docker but repo does not allow it"))
            .collect()
    }

    /// Every requested secret name, sorted, once each.
    pub fn secret_names(&self) -> Vec<String> {
        let names: BTreeSet<_> = self.steps.values().flat_map(|s| &s.secrets).collect();
        names.into_iter().cloned().collect()
    }

    /// `(step, name)` of every requested name that is not byte-equal to an entry of `allowed`.
    pub fn unlisted(&self, allowed: &[String]) -> Vec<(String, String)> {
        let mut out = Vec::new();
        for (step, s) in &self.steps {
            for name in s.secrets.iter().filter(|n| !allowed.contains(n)) {
                out.push((step.clone(), name.clone()));
            }
        }
        out
    }

    /// Secrets and docker access never share a pipeline, whatever the flags.
    pub fn docker_secret_problems(&self) -> Vec<String> {
        if self.needs_docker() && self.steps.values().any(|s| !s.secrets.is_empty()) {
            vec!["a pipeline with secrets cannot have docker steps".to_string()]
        } else {
            Vec::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bad(text: &str) -> Vec<String> {
        parse(text).unwrap_err()
    }

    fn has(v: &[String], needle: &str) -> bool {
        v.iter().any(|m| m.contains(needle))
    }

    const GOOD: &str = r#"
[steps.lint]
image = "alpine"
commands = ["echo lint"]

[steps.test]
image = "alpine"
commands = ["echo test"]
timeout = 60

[steps.build]
image = "alpine"
commands = ["echo build"]
depends_on = ["lint", "test"]
env = { A = "1" }
secrets = ["TOKEN"]
"#;

    #[test]
    fn parses_a_valid_file() {
        let p = parse(GOOD).unwrap();
        assert_eq!(p.steps.len(), 3);
        assert_eq!(p.steps["build"].depends_on, ["lint", "test"]);
        assert_eq!(p.steps["test"].timeout, Some(60));
        assert!(!p.needs_docker());
    }

    #[test]
    fn rejects_unknown_keys() {
        let v = bad("[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\nbogus = 1\n");
        assert!(has(&v, "bogus"));
        let v = bad("extra = 1\n[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\n");
        assert!(has(&v, "extra"));
    }

    #[test]
    fn rejects_duplicate_step_names() {
        let t = "[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\n[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\n";
        assert!(!bad(t).is_empty());
    }

    #[test]
    fn reports_every_problem() {
        let t = r#"
[steps.a]
commands = ["x"]
depends_on = ["ghost"]

[steps.b]
image = "alpine"

[steps.c]
image = "-evil"
commands = ["x"]
timeout = 0
secrets = ["PATH"]
"#;
        let v = bad(t);
        assert!(has(&v, "step a has no image"));
        assert!(has(&v, "step a depends on unknown step ghost"));
        assert!(has(&v, "step b has no commands"));
        assert!(has(&v, "step c: image must not start"));
        assert!(has(&v, "step c: timeout"));
        assert!(has(&v, "step c: invalid secret name 'PATH'"));
    }

    #[test]
    fn dockerhub_names_are_valid_secret_names() {
        // 012 T024: the two names the image publish step reads
        for name in ["DOCKERHUB_USERNAME", "DOCKERHUB_TOKEN"] {
            assert!(valid_secret_name(name), "{name}");
        }
    }

    #[test]
    fn reserved_step_and_secret_names_are_refused() {
        let t = "[steps.clone]\nimage = \"x\"\ncommands = [\"y\"]\n[steps.dind]\nimage = \"x\"\ncommands = [\"y\"]\n";
        let v = bad(t);
        assert!(has(&v, "step name 'clone' is reserved"));
        assert!(has(&v, "step name 'dind' is reserved"));
        let refused = [
            "GH_TOKEN",
            "GITHUB_TOKEN",
            "ACTIONS_X",
            "RUNNER_X",
            "FACTORY_CI_TOKEN",
            "path",
        ];
        for name in refused {
            assert!(!valid_secret_name(name), "{name}");
        }
        assert!(valid_secret_name("NPM_TOKEN"));
    }

    #[test]
    fn detects_cycles_and_names_only_cycle_members() {
        let t = r#"
[steps.a]
image = "x"
commands = ["x"]
depends_on = ["b"]
[steps.b]
image = "x"
commands = ["x"]
depends_on = ["a"]
[steps.c]
image = "x"
commands = ["x"]
depends_on = ["a"]
[steps.d]
image = "x"
commands = ["x"]
depends_on = ["d"]
[steps.e]
image = "x"
commands = ["x"]
"#;
        let v = bad(t);
        assert!(has(&v, "dependency cycle among steps: a, b, d"));
    }

    #[test]
    fn enforces_limits() {
        assert!(has(&bad(&" ".repeat(MAX_BYTES + 1)), "larger than"));
        let mut t = String::new();
        for i in 0..=MAX_STEPS {
            t.push_str(&format!(
                "[steps.s{i}]\nimage = \"x\"\ncommands = [\"y\"]\n"
            ));
        }
        assert!(has(&bad(&t), "the limit is 100"));
        assert!(has(&bad(""), "no steps"));
    }

    #[test]
    fn read_file_refuses_missing_links_and_big_files() {
        let dir = std::env::temp_dir().join(format!("fci-pipe-{}", crate::util::random_id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(read_file(&dir).unwrap_err(), "no .factory-ci.toml");
        let file = dir.join(".factory-ci.toml");
        std::fs::write(&file, GOOD).unwrap();
        assert_eq!(read_file(&dir).unwrap(), GOOD);
        std::fs::write(&file, " ".repeat(MAX_BYTES * 2)).unwrap();
        assert!(has(&bad(&read_file(&dir).unwrap()), "larger than"));
        std::fs::remove_file(&file).unwrap();
        std::os::unix::fs::symlink("/etc/passwd", &file).unwrap();
        assert!(read_file(&dir).unwrap_err().contains("regular file"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn only_selects_dependencies() {
        let p = parse(GOOD).unwrap();
        let q = p.only("build").unwrap();
        assert_eq!(q.steps.len(), 3);
        let q = p.only("lint").unwrap();
        assert_eq!(q.steps.keys().collect::<Vec<_>>(), ["lint"]);
        assert!(p.only("nope").is_err());
    }

    // T029 (FR-018, FR-019; AS 7.7, story 12): the API without the `fork` parameter.
    #[test]
    fn reserved_secret_names_are_refused_whatever_the_case() {
        for name in [
            "BWS_ACCESS_TOKEN",
            "BWS_X",
            "LD_PRELOAD",
            "GIT_DIR",
            "SSL_CERT_FILE",
            "BASH_ENV",
            "ENV",
            "HTTPS_PROXY",
            "http_proxy",
            "FACTORY_CI_LOG_URL",
            "FACTORY_CI_LOG_USER",
            "FACTORY_CI_LOG_TOKEN",
            "bws_x",
            "Github_Token",
        ] {
            assert!(!valid_secret_name(name), "{name} must be reserved");
        }
        for name in ["NPM_TOKEN", "DEPLOY_KEY", "_X", "a1"] {
            assert!(valid_secret_name(name), "{name}");
        }
    }

    #[test]
    fn a_bad_or_reserved_step_secret_name_fails_parse_naming_every_one() {
        let t = "[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\nsecrets = [\"1BAD\", \"A-B\"]\n\
                 [steps.b]\nimage = \"x\"\ncommands = [\"y\"]\nsecrets = [\"BWS_ACCESS_TOKEN\", \"GOOD\"]\n";
        let v = bad(t);
        for n in ["1BAD", "A-B", "BWS_ACCESS_TOKEN"] {
            assert!(has(&v, n), "{n} not named in {v:?}");
        }
        assert!(!has(&v, "GOOD"), "{v:?}");
    }

    #[test]
    fn resolve_secrets_without_fork_resolves_or_reports_not_defined() {
        let p = parse(GOOD).unwrap();
        let ok = p
            .resolve_secrets(|n| (n == "TOKEN").then(|| "v".to_string()))
            .unwrap();
        assert_eq!(ok["TOKEN"], "v");
        let e = p.resolve_secrets(|_| None).unwrap_err();
        assert_eq!(
            e,
            ["step build requests secret TOKEN, which is not defined"]
        );
    }

    #[test]
    fn docker_needs_the_repo_opt_in_and_nothing_else() {
        let p = parse("[steps.img]\nimage = \"x\"\ncommands = [\"y\"]\ndocker = true\n").unwrap();
        assert!(p.needs_docker());
        assert!(p.docker_problems(true).is_empty());
        assert_eq!(
            p.docker_problems(false),
            ["step img needs docker but repo does not allow it"]
        );
        assert!(parse(GOOD).unwrap().docker_problems(false).is_empty());
    }

    // 008 T004 (test-first): `runner` is reserved so a step cannot forge `[runner] pipeline passed`. FR-018.
    #[test]
    fn step_named_runner_is_refused() {
        let v = bad("[steps.runner]\nimage = \"x\"\ncommands = [\"y\"]\n");
        assert!(has(&v, "runner"), "{v:?}");
        assert!(parse("[steps.runner2]\nimage = \"x\"\ncommands = [\"y\"]\n").is_ok());
        assert!(parse("[steps.Runner]\nimage = \"x\"\ncommands = [\"y\"]\n").is_ok());
    }

    #[test]
    fn step_named_ci_is_refused() {
        // `ci` is the step name of the runner's own detail lines in the log store.
        let v = bad("[steps.ci]\nimage = \"x\"\ncommands = [\"y\"]\n");
        assert!(has(&v, "'ci' is reserved"), "{v:?}");
        assert!(parse("[steps.ci2]\nimage = \"x\"\ncommands = [\"y\"]\n").is_ok());
    }

    // 010 T002. FR-001 to FR-004, FR-007, FR-009; I4.
    // Planned: `Pipeline::secret_names(&self) -> Vec<String>` (sorted, each once),
    // `Pipeline::unlisted(&self, &[String]) -> Vec<(String, String)>` (`(step, name)` of every name not
    // byte-equal to an entry), `Pipeline::docker_secret_problems(&self) -> Vec<String>` (empty when fine).
    // Steps: `(name, secrets, docker)`.
    fn made(steps: &[(&str, Vec<&str>, bool)]) -> Pipeline {
        let mut t = String::new();
        for (name, secrets, docker) in steps {
            let list: Vec<String> = secrets.iter().map(|s| format!("{s:?}")).collect();
            t.push_str(&format!(
                "[steps.{name}]\nimage = \"x\"\ncommands = [\"y\"]\nsecrets = [{}]\ndocker = {docker}\n",
                list.join(", ")
            ));
        }
        parse(&t).unwrap()
    }

    fn allow(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    fn sorted(mut v: Vec<(String, String)>) -> Vec<(String, String)> {
        v.sort();
        v
    }

    fn pair(a: &str, b: &str) -> (String, String) {
        (a.to_string(), b.to_string())
    }

    #[test]
    fn secret_names_returns_each_name_once_sorted() {
        let p = made(&[
            ("b", vec!["ZED_KEY", "ALPHA_KEY"], false),
            ("a", vec!["ALPHA_KEY", "MID_KEY"], false),
            ("c", vec![], false),
        ]);
        assert_eq!(p.secret_names(), ["ALPHA_KEY", "MID_KEY", "ZED_KEY"]);
        assert!(made(&[("a", vec![], false)]).secret_names().is_empty());
        // a name repeated inside one step is still one name
        assert_eq!(
            made(&[("a", vec!["X_KEY", "X_KEY"], false)]).secret_names(),
            ["X_KEY"]
        );
    }

    #[test]
    fn unlisted_is_empty_when_every_name_is_allowed() {
        let p = made(&[
            ("a", vec!["ONE_KEY", "TWO_KEY"], false),
            ("b", vec!["ONE_KEY"], false),
        ]);
        assert!(p.unlisted(&allow(&["TWO_KEY", "ONE_KEY"])).is_empty());
        assert!(p
            .unlisted(&allow(&["ONE_KEY", "TWO_KEY", "EXTRA_KEY"]))
            .is_empty());
        assert!(made(&[("a", vec![], false)]).unlisted(&[]).is_empty());
    }

    #[test]
    fn unlisted_reports_each_miss_with_its_step() {
        let p = made(&[
            ("a", vec!["ONE_KEY", "TWO_KEY"], false),
            ("b", vec!["ONE_KEY"], false),
        ]);
        // one allowed, one listed
        assert_eq!(p.unlisted(&allow(&["ONE_KEY"])), [pair("a", "TWO_KEY")]);
        // empty allowlist: every (step, name) pair
        assert_eq!(
            sorted(p.unlisted(&[])),
            [
                pair("a", "ONE_KEY"),
                pair("a", "TWO_KEY"),
                pair("b", "ONE_KEY")
            ]
        );
        // each miss
        assert_eq!(
            sorted(p.unlisted(&allow(&["TWO_KEY"]))),
            [pair("a", "ONE_KEY"), pair("b", "ONE_KEY")]
        );
    }

    #[test]
    fn unlisted_compares_bytes_so_a_case_difference_is_a_miss() {
        let p = made(&[("a", vec!["SITE_API_KEY"], false)]);
        for near in [
            "site_api_key",
            "Site_Api_Key",
            "SITE_API_KEY_",
            "SITE_API_KE",
            "SITE_API_KEY ",
        ] {
            assert_eq!(
                p.unlisted(&allow(&[near])),
                [pair("a", "SITE_API_KEY")],
                "{near}"
            );
        }
        assert!(p.unlisted(&allow(&["SITE_API_KEY"])).is_empty());
    }

    // I4: empty if and only if the names are a subset; a bigger allowlist never adds a miss.
    #[test]
    fn unlisted_is_empty_iff_names_are_a_subset_and_growing_never_adds() {
        let p = made(&[
            ("a", vec!["ONE_KEY", "TWO_KEY"], false),
            ("b", vec!["THREE_KEY"], false),
        ]);
        let universe = ["ONE_KEY", "TWO_KEY", "THREE_KEY", "FOUR_KEY"];
        for mask in 0u32..16 {
            let sub: Vec<&str> = (0..4)
                .filter(|i| mask & (1u32 << *i) != 0)
                .map(|i| universe[i])
                .collect();
            let names = p.secret_names();
            let subset = names.iter().all(|n| sub.contains(&n.as_str()));
            let miss = p.unlisted(&allow(&sub));
            assert_eq!(miss.is_empty(), subset, "{sub:?}");
            for extra in universe {
                let mut bigger = sub.clone();
                bigger.push(extra);
                assert!(
                    p.unlisted(&allow(&bigger)).len() <= miss.len(),
                    "{sub:?} + {extra}"
                );
            }
        }
    }

    #[test]
    fn docker_secret_problems_flags_secrets_with_any_docker_step() {
        // one step that has both
        assert!(!made(&[("a", vec!["ONE_KEY"], true)])
            .docker_secret_problems()
            .is_empty());
        // two separate steps
        let two = made(&[("a", vec!["ONE_KEY"], false), ("b", vec![], true)]);
        assert!(!two.docker_secret_problems().is_empty());
        let two = made(&[("a", vec![], true), ("b", vec!["ONE_KEY"], false)]);
        assert!(!two.docker_secret_problems().is_empty());
        // docker alone, secrets alone, neither
        assert!(made(&[("a", vec![], true), ("b", vec![], false)])
            .docker_secret_problems()
            .is_empty());
        assert!(made(&[("a", vec!["ONE_KEY"], false)])
            .docker_secret_problems()
            .is_empty());
        assert!(made(&[("a", vec![], false)])
            .docker_secret_problems()
            .is_empty());
        // it takes no flag: the existing docker rule still has its own answer
        let p = made(&[("a", vec!["ONE_KEY"], true)]);
        assert!(p.docker_problems(true).is_empty());
        assert!(!p.docker_secret_problems().is_empty());
    }

    #[test]
    fn each_runner_setting_is_refused_in_a_step() {
        for name in [
            "FACTORY_CI_TOKEN",
            "FACTORY_CI_LOG_URL",
            "FACTORY_CI_LOG_USER",
            "FACTORY_CI_LOG_TOKEN",
            "BW_X",
            "bw_x",
            "BW_",
            "BITWARDEN",
            "bitwarden_x",
            "Bitwarden",
            "BITWARDENX",
        ] {
            assert!(!valid_secret_name(name), "{name} must be reserved");
            let t = format!("[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\nsecrets = [{name:?}]\n");
            let v = bad(&t);
            assert!(has(&v, name), "{name} not named in {v:?}");
        }
        // names that only look similar stay usable
        for name in ["BWX", "BITWARD", "MY_BW_KEY", "SITE_API_KEY"] {
            assert!(valid_secret_name(name), "{name}");
        }
    }
}

// 014 T004 (test-first). `[export]` slot map. Planned shapes (the engineer matches them):
// `MAX_EXPORT: usize = 50`, `valid_export_name(&str) -> bool` (`valid_secret_name` and `^[A-Z_][A-Z0-9_]{0,127}$`),
// `parse_export(&str) -> Result<Vec<(usize, String)>, Vec<String>>` (pairs sorted by slot, 1 to 50). The `Err`
// lines are exactly `no export table` and `export list is empty` for those two cases, and `slot NN: bad name`
// or `slot NN: repeated name` per problem slot (NN two digits); a key that is not a slot gets a line that never
// holds the key. No line holds a Bitwarden name or any file text. FR-009 to FR-012, I5, I10.
#[cfg(test)]
mod export_tests {
    use super::*;

    const STEPS: &str = "[steps.lint]\nimage = \"alpine\"\ncommands = [\"echo lint\"]\n\n\
        [steps.build]\nimage = \"alpine\"\ncommands = [\"echo build\"]\ndepends_on = [\"lint\"]\nsecrets = [\"NAME_ONE\"]\n";

    /// Raw TOML for each value, so a test can write a number or a list.
    fn raw(pairs: &[(&str, &str)]) -> String {
        let mut t = String::from("[export]\n");
        for (k, v) in pairs {
            t.push_str(&format!("{k} = {v}\n"));
        }
        t
    }

    fn quoted(pairs: &[(&str, &str)]) -> String {
        let q: Vec<(&str, String)> = pairs.iter().map(|(k, v)| (*k, format!("{v:?}"))).collect();
        let r: Vec<(&str, &str)> = q.iter().map(|(k, v)| (*k, v.as_str())).collect();
        raw(&r)
    }

    fn refused(t: &str) -> Vec<String> {
        match parse_export(t) {
            Err(v) => v,
            Ok(p) => panic!("accepted {p:?} for {t}"),
        }
    }

    fn slot_line(l: &str) -> bool {
        l.strip_prefix("slot ").is_some_and(|r| {
            r.len() > 4
                && r.as_bytes()[..2].iter().all(u8::is_ascii_digit)
                && r.as_bytes()[2] == b':'
        })
    }

    #[test]
    fn pairs_come_back_sorted_by_slot() {
        let t = quoted(&[
            ("EXPORT_03", "NAME_THREE"),
            ("EXPORT_01", "NAME_ONE"),
            ("EXPORT_50", "NAME_LAST"),
            ("EXPORT_02", "NAME_TWO"),
        ]);
        assert_eq!(
            parse_export(&t).unwrap(),
            vec![
                (1, "NAME_ONE".to_string()),
                (2, "NAME_TWO".to_string()),
                (3, "NAME_THREE".to_string()),
                (50, "NAME_LAST".to_string()),
            ]
        );
    }

    #[test]
    fn no_table_and_an_empty_table_have_their_own_line() {
        assert_eq!(refused(""), ["no export table"]);
        assert_eq!(refused(STEPS), ["no export table"]);
        assert_eq!(refused("[export]\n"), ["export list is empty"]);
        assert_eq!(
            refused(&format!("{STEPS}\n[export]\n")),
            ["export list is empty"]
        );
    }

    #[test]
    fn a_key_that_is_not_a_slot_refuses_the_whole_list_and_is_never_printed() {
        for key in [
            "EXPORT_00",
            "EXPORT_51",
            "EXPORT_99",
            "EXPORT_1",
            "EXPORT_001",
            "export_01",
            "Export_01",
            "OTHER",
            "SECRETMARK_KEY",
            "\"EXPORT_01 \"",
            "\" EXPORT_01\"",
            "\"EXPORT_0\u{0661}\"",
            "EXPORT_",
        ] {
            let t = quoted(&[("EXPORT_01", "NAME_ONE"), (key, "NAME_TWO")]);
            let bare = key.trim_matches('"');
            let lines = refused(&t);
            assert!(!lines.is_empty(), "{key}");
            for l in &lines {
                assert!(!l.contains(bare), "{key} printed in {l:?}");
                assert!(!l.contains("NAME_ONE") && !l.contains("NAME_TWO"), "{l}");
            }
        }
    }

    #[test]
    fn a_value_that_is_not_a_string_refuses_the_list() {
        for v in [
            "5",
            "true",
            "1.5",
            "[\"NAME_ONE\"]",
            "{ a = 1 }",
            "1979-05-27",
        ] {
            let t = raw(&[("EXPORT_01", v), ("EXPORT_02", "\"NAME_TWO\"")]);
            let lines = refused(&t);
            assert!(lines.iter().all(|l| !l.contains("NAME_TWO")), "{v}");
        }
        // an export table that is not a table
        for t in [
            "export = \"NAME_ONE\"\n",
            "export = 5\n",
            "[[export]]\nEXPORT_01 = \"NAME_ONE\"\n",
        ] {
            assert!(parse_export(t).is_err(), "{t}");
        }
    }

    #[test]
    fn each_bad_name_is_refused_with_its_slot_and_a_reason() {
        let long129 = "A".repeat(129);
        let cases: Vec<&str> = vec![
            "name_one",
            "Name_One",
            "",
            "1BAD",
            "NAME-ONE",
            "NAME ONE",
            "NAME.ONE",
            "NAME\\nTWO",
            "N\u{c4}ME",
            "BWS_X",
            "BW_X",
            "BITWARDEN_X",
            "PATH",
            "HOME",
            "FACTORY_CI_TOKEN",
            "FACTORY_CI_X",
            "GITHUB_X",
            "RUNNER_X",
            "DOCKER_X",
            "LD_PRELOAD",
            "HTTPS_PROXY",
            long129.as_str(),
        ];
        for name in cases {
            let t = quoted(&[("EXPORT_07", name)]);
            let lines = refused(&t);
            assert_eq!(lines, ["slot 07: bad name"], "{name:?}");
        }
    }

    #[test]
    fn a_name_of_128_characters_and_the_edge_shapes_pass() {
        let long128 = "A".repeat(128);
        for name in [
            long128.as_str(),
            "A",
            "_",
            "_LEADING",
            "NAME_1",
            "A1B2",
            "BWX",
            "MY_BW_KEY",
        ] {
            let t = quoted(&[("EXPORT_01", name)]);
            assert_eq!(
                parse_export(&t).unwrap(),
                vec![(1, name.to_string())],
                "{name}"
            );
        }
    }

    #[test]
    fn two_slots_with_one_name_refuse_the_list_without_the_name() {
        let t = quoted(&[
            ("EXPORT_01", "NAME_ONE"),
            ("EXPORT_02", "NAME_TWO"),
            ("EXPORT_03", "NAME_ONE"),
        ]);
        let lines = refused(&t);
        assert!(
            lines.iter().any(|l| l.ends_with(": repeated name")),
            "{lines:?}"
        );
        for l in &lines {
            assert!(slot_line(l), "{l}");
            assert!(!l.contains("NAME_"), "{l}");
        }
        // case differs: two names, not a repeat
        let t = quoted(&[("EXPORT_01", "NAME_ONE"), ("EXPORT_02", "NAME_ONE2")]);
        assert!(parse_export(&t).is_ok());
    }

    #[test]
    fn fifty_slots_pass_in_order() {
        let names: Vec<String> = (1..=50).map(|i| format!("NAME_{i:02}")).collect();
        let keys: Vec<String> = (1..=50).map(|i| format!("EXPORT_{i:02}")).collect();
        let pairs: Vec<(&str, &str)> = keys
            .iter()
            .zip(&names)
            .map(|(k, n)| (k.as_str(), n.as_str()))
            .collect();
        let got = parse_export(&quoted(&pairs)).unwrap();
        assert_eq!(got.len(), 50);
        assert_eq!(MAX_EXPORT, 50);
        for (i, (slot, name)) in got.iter().enumerate() {
            assert_eq!(*slot, i + 1);
            assert_eq!(name, &names[i]);
        }
    }

    #[test]
    fn a_top_level_key_other_than_steps_and_export_is_refused() {
        let t = format!("extra = 1\n{}", quoted(&[("EXPORT_01", "NAME_ONE")]));
        assert!(parse_export(&t).is_err());
        // `extra` must come first: after a table header it would be a key of that table
        let t = format!(
            "extra = 1\n{STEPS}\n{}",
            quoted(&[("EXPORT_01", "NAME_ONE")])
        );
        assert!(parse(&format!("{STEPS}\nextra = 1\n")).is_err());
        assert!(parse_export(&t).is_err());
        assert!(parse(&t).is_err());
    }

    #[test]
    fn an_export_only_file_passes_export_and_fails_parse_without_steps() {
        let t = quoted(&[("EXPORT_01", "NAME_ONE")]);
        assert!(parse_export(&t).is_ok());
        let e = parse(&t).unwrap_err();
        assert!(e.iter().any(|m| m == "no steps defined"), "{e:?}");
    }

    #[test]
    fn parse_export_skips_the_step_checks() {
        // the export reads the table only: a step that parse refuses does not matter
        let t = format!(
            "[steps.a]\ncommands = [\"x\"]\n\n{}",
            quoted(&[("EXPORT_01", "NAME_ONE")])
        );
        assert!(parse(&t).is_err());
        assert_eq!(parse_export(&t).unwrap(), vec![(1, "NAME_ONE".to_string())]);
    }

    #[test]
    fn parse_of_any_file_is_the_same_with_and_without_an_export_table() {
        let plain = parse(STEPS).unwrap();
        let tables = [
            quoted(&[("EXPORT_01", "NAME_ONE")]),
            quoted(&[("EXPORT_01", "NAME_ONE"), ("EXPORT_02", "NAME_TWO")]),
            // parse does not judge the table: a bad one has no effect on a pipeline run
            raw(&[("OTHER", "5")]),
            raw(&[("EXPORT_01", "[1]")]),
            "[export]\n".to_string(),
        ];
        for ex in tables {
            let with = parse(&format!("{STEPS}\n{ex}")).unwrap_or_else(|e| panic!("{ex}: {e:?}"));
            assert_eq!(
                format!("{:?}", with.steps),
                format!("{:?}", plain.steps),
                "{ex}"
            );
            let before = parse(&format!("{ex}\n{STEPS}")).unwrap();
            assert_eq!(format!("{:?}", before.steps), format!("{:?}", plain.steps));
        }
        // the steps of a file with an export table come back as written
        let p = parse(&format!(
            "{STEPS}\n{}",
            quoted(&[("EXPORT_01", "NAME_ONE")])
        ))
        .unwrap();
        assert_eq!(p.steps.len(), 2);
        assert_eq!(p.secret_names(), ["NAME_ONE"]);
    }

    #[test]
    fn a_file_with_steps_and_export_gives_the_pairs() {
        let t = format!("{STEPS}\n{}", quoted(&[("EXPORT_02", "NAME_TWO")]));
        assert_eq!(parse_export(&t).unwrap(), vec![(2, "NAME_TWO".to_string())]);
    }

    #[test]
    fn a_syntax_error_and_a_repeated_key_hold_no_file_text() {
        for t in [
            "[export]\nEXPORT_01 = SECRETMARK_RAW\n",
            "[export\nEXPORT_01 = \"SECRETMARK_NAME\"\n",
            "[export]\nEXPORT_01 = \"SECRETMARK_ONE\"\nEXPORT_01 = \"SECRETMARK_TWO\"\n",
            "SECRETMARK_BARE\n[export]\n",
        ] {
            let lines = refused(t);
            assert!(!lines.is_empty());
            for l in &lines {
                assert!(!l.contains("SECRETMARK"), "{t:?} leaked in {l:?}");
            }
        }
    }

    #[test]
    fn a_file_over_the_size_cap_is_refused() {
        let pad = "x".repeat(MAX_BYTES);
        let t = format!("[export]\nEXPORT_01 = \"NAME_ONE\"\n# {pad}\n");
        assert!(t.len() > MAX_BYTES);
        assert!(parse_export(&t).is_err());
    }

    #[test]
    fn export_names_follow_the_secret_name_rule_and_the_uppercase_rule() {
        let z128 = "Z".repeat(128);
        for ok in ["NAME_ONE", "A", "_X", "X9", z128.as_str()] {
            assert!(valid_export_name(ok), "{ok}");
        }
        let z129 = "Z".repeat(129);
        for bad in [
            "",
            "name",
            "Name",
            "1X",
            "A-B",
            "A B",
            "BWS_X",
            "PATH",
            "FACTORY_CI_X",
            z129.as_str(),
        ] {
            assert!(!valid_export_name(bad), "{bad}");
        }
        // anything the step rule refuses is refused here too
        for n in [
            "PATH",
            "HOME",
            "FACTORY_CI_TOKEN",
            "GITHUB_X",
            "BWS_X",
            "LD_X",
        ] {
            assert!(!valid_secret_name(n) && !valid_export_name(n), "{n}");
        }
    }
}
