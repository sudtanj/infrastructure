//! The watch list file (`contracts/watch-list.md`, `data-model.md WatchEntry`): parsed and
//! validated completely, every problem reported at once. A file-level problem is fatal; a problem in
//! one entry drops that entry only (`parse_lenient`), the strict `parse` refuses the whole list.

use crate::pipeline::valid_secret_name;
use std::io::Read;
use std::path::Path;
use toml::{Table, Value};

pub const MAX_BYTES: usize = 64 * 1024;
const MAX_ENTRIES: usize = 100;
const MAX_LIST: usize = 20;
const ENTRY_KEYS: [&str; 8] = [
    "repo",
    "provider",
    "id",
    "branches",
    "secret_branches",
    "secrets",
    "allow_docker",
    "accept_unprotected_main",
];

#[derive(Debug, Clone, PartialEq)]
pub struct WatchEntry {
    /// 1-based position of the table in the text; every message names an entry by it.
    pub number: usize,
    pub repo: String,
    pub id: Option<u64>,
    pub branches: Vec<String>,
    /// `None`: the repo's default branch, known only after the repo lookup.
    pub secret_branches: Option<Vec<String>>,
    pub secrets: Vec<String>,
    pub allow_docker: bool,
    /// 011 FR-086: the literal `true` only; `None` when the key is absent.
    pub accept_unprotected_main: Option<bool>,
}

impl WatchEntry {
    /// 011 D4: a private repo, branch `main`, and `secret_branches` exactly `["main"]`.
    pub fn store_allowed(&self, branch: &str, private: bool) -> bool {
        private
            && branch == "main"
            && self.secret_branches.as_deref() == Some(&["main".to_string()][..])
    }

    pub fn matches_branch(&self, name: &str) -> bool {
        self.branches.iter().any(|g| glob_match(g, name))
    }

    /// Only `secret_branches` names the refs that get secrets; without it no ref does. `branches` plays
    /// no part: it defaults to `["*"]`, and a ref the run watches is not a ref that may hold secrets.
    pub fn secrets_allowed_on(&self, git_ref: &str) -> bool {
        self.secret_branches
            .as_ref()
            .is_some_and(|b| b.iter().any(|g| glob_match(g, git_ref)))
    }
}

/// `*` matches any run of bytes including `/`, `?` one byte. Two-pointer with one backtrack
/// point, so a hostile pattern costs at most pattern length times name length.
pub fn glob_match(glob: &str, name: &str) -> bool {
    let (g, n) = (glob.as_bytes(), name.as_bytes());
    let (mut gi, mut ni) = (0, 0);
    let mut star: Option<(usize, usize)> = None;
    while ni < n.len() {
        if gi < g.len() && g[gi] == b'*' {
            star = Some((gi, ni));
            gi += 1;
        } else if gi < g.len() && (g[gi] == b'?' || g[gi] == n[ni]) {
            gi += 1;
            ni += 1;
        } else if let Some((sg, sn)) = star {
            gi = sg + 1;
            ni = sn + 1;
            star = Some((sg, sn + 1));
        } else {
            return false;
        }
    }
    g[gi..].iter().all(|&b| b == b'*')
}

fn valid_repo(r: &str) -> bool {
    let Some((owner, name)) = r.split_once('/') else {
        return false;
    };
    let owner_ok = (1..=39).contains(&owner.len())
        && owner
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        && !owner.starts_with('-')
        && !owner.ends_with('-');
    let name_ok = (1..=100).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'_' || b == b'-')
        && name != "."
        && !name.contains("..");
    owner_ok && name_ok
}

fn glob_problem(g: &str) -> Option<&'static str> {
    if g.is_empty() || g.len() > 100 {
        return Some("length");
    }
    if g.contains("..") {
        return Some("unsupported sequence");
    }
    g.chars()
        .any(|c| !c.is_ascii_graphic() || "\\[]{}!^~:".contains(c))
        .then_some("unsupported character")
}

fn strings(v: &Value, key: &str, label: &str, bad: &mut Vec<String>) -> Vec<String> {
    let Some(a) = v.as_array() else {
        bad.push(format!("{label}: {key} must be a list of strings"));
        return Vec::new();
    };
    if a.len() > MAX_LIST {
        bad.push(format!("{label}: {key} has more than {MAX_LIST} items"));
    }
    a.iter()
        .filter_map(|x| {
            let s = x.as_str().map(str::to_string);
            if s.is_none() {
                bad.push(format!("{label}: {key} must be a list of strings"));
            }
            s
        })
        .collect()
}

fn globs(v: &Value, key: &str, label: &str, bad: &mut Vec<String>) -> Vec<String> {
    let list = strings(v, key, label, bad);
    for g in &list {
        if let Some(why) = glob_problem(g) {
            bad.push(format!("{label}: malformed glob ({why})"));
        }
    }
    list
}

/// The entries that have no problem, and one `entry N: ...` line per problem of the others (numbers are
/// original positions). `Err` holds every line when a file-level problem leaves nothing readable.
type Scanned = Result<(Vec<WatchEntry>, Vec<String>), Vec<String>>;

fn scan(text: &str) -> Scanned {
    if text.len() > MAX_BYTES {
        return Err(vec![format!("file: larger than {} KB", MAX_BYTES / 1024)]);
    }
    let root: Table = text.parse().map_err(|e: toml::de::Error| {
        let at = e.span().map_or(0, |s| s.start).min(text.len());
        let before = &text.as_bytes()[..at];
        let line = before.iter().filter(|&&b| b == b'\n').count() + 1;
        vec![format!("line {line}: invalid TOML")]
    })?;
    let mut bad = Vec::new();
    if root.keys().any(|k| k != "watch") {
        bad.push("file: unknown top-level key".to_string());
    }
    let tables = match root.get("watch") {
        None => &[][..],
        Some(Value::Array(a)) => a.as_slice(),
        Some(_) => {
            return Err(vec![
                "file: watch must be a list of [[watch]] tables".to_string()
            ])
        }
    };
    if tables.is_empty() {
        bad.push("file: no entries".to_string());
    }
    if tables.len() > MAX_ENTRIES {
        bad.push(format!("file: more than {MAX_ENTRIES} entries"));
    }
    let fatal = !bad.is_empty();
    let mut out: Vec<WatchEntry> = Vec::new();
    let mut seen: Vec<(String, usize)> = Vec::new();
    for (i, t) in tables.iter().enumerate() {
        let n = i + 1;
        let before = bad.len();
        let label = format!("entry {n}");
        let Some(t) = t.as_table() else {
            bad.push(format!("{label}: must be a table"));
            continue;
        };
        let repo = t.get("repo").and_then(Value::as_str).unwrap_or("");
        if t.keys().any(|k| !ENTRY_KEYS.contains(&k.as_str())) {
            bad.push(format!("{label}: unknown key"));
        }
        if matches!(t.get("provider"), Some(v) if v.as_str() != Some("github")) {
            bad.push(format!("{label}: unsupported provider"));
        }
        match t.get("repo") {
            None => bad.push(format!("{label}: missing repo")),
            Some(v) if v.as_str().is_none() => bad.push(format!("{label}: repo must be a string")),
            Some(_) if !valid_repo(repo) => bad.push(format!("{label}: repo is not owner/name")),
            Some(_) => {}
        }
        if valid_repo(repo) {
            if let Some((_, first)) = seen.iter().find(|(r, _)| r.eq_ignore_ascii_case(repo)) {
                bad.push(format!("{label}: duplicate of entry {first}"));
            }
        }
        let id = match t.get("id") {
            None => None,
            Some(Value::Integer(v)) if *v >= 0 => Some(*v as u64),
            Some(_) => {
                bad.push(format!("{label}: id is not a number"));
                None
            }
        };
        let branches = match t.get("branches") {
            Some(v) => globs(v, "branches", &label, &mut bad),
            None => vec!["*".to_string()],
        };
        let secret_branches = t
            .get("secret_branches")
            .map(|v| globs(v, "secret_branches", &label, &mut bad));
        // `*` matches `/`, so `*/*` opens every slash branch the way `*` opens all.
        if secret_branches
            .iter()
            .flatten()
            .any(|g| g.contains('*') && g.bytes().all(|b| matches!(b, b'*' | b'?' | b'/')))
        {
            bad.push(format!("{label}: secret_branches must not be * or **"));
        }
        let secrets = t
            .get("secrets")
            .map_or_else(Vec::new, |v| strings(v, "secrets", &label, &mut bad));
        for (j, s) in secrets.iter().enumerate() {
            if !valid_secret_name(s) {
                bad.push(format!("{label}: secret is reserved or malformed"));
            } else if secrets[..j].contains(s) {
                bad.push(format!("{label}: secret is listed twice"));
            }
        }
        let allow_docker = match t.get("allow_docker") {
            None => false,
            Some(Value::Boolean(b)) => *b,
            Some(_) => {
                bad.push(format!("{label}: allow_docker must be true or false"));
                false
            }
        };
        let accept_unprotected_main = match t.get("accept_unprotected_main") {
            None => None,
            Some(Value::Boolean(true)) => Some(true),
            Some(_) => {
                bad.push(format!("{label}: accept_unprotected_main must be true"));
                None
            }
        };
        if t.get("id").is_none() && (allow_docker || !secrets.is_empty()) {
            bad.push(format!(
                "{label}: id is required with allow_docker or secrets"
            ));
        }
        if bad.len() == before {
            seen.push((repo.to_string(), n));
            out.push(WatchEntry {
                number: n,
                repo: repo.to_string(),
                id,
                branches,
                secret_branches,
                secrets,
                allow_docker,
                accept_unprotected_main,
            });
        }
    }
    if fatal {
        Err(bad)
    } else {
        Ok((out, bad))
    }
}

/// Strict: any problem refuses the whole list.
pub fn parse(text: &str) -> Result<Vec<WatchEntry>, Vec<String>> {
    match scan(text)? {
        (out, bad) if bad.is_empty() => Ok(out),
        (_, bad) => Err(bad),
    }
}

/// The valid entries and the problems of the dropped ones.
#[derive(Debug, Clone, PartialEq)]
pub struct Listed {
    pub entries: Vec<WatchEntry>,
    pub problems: Vec<String>,
}

impl Listed {
    /// How many entries were dropped: the distinct `entry N` prefixes of the problems.
    pub fn skipped(&self) -> usize {
        let mut seen: Vec<&str> = self
            .problems
            .iter()
            .filter_map(|p| p.split_once(':').map(|(head, _)| head))
            .filter(|head| head.starts_with("entry "))
            .collect();
        seen.sort_unstable();
        seen.dedup();
        seen.len()
    }
}

/// One bad entry never takes the others down: it is dropped and reported. A file-level problem, or no
/// valid entry left, is an `Err` with every line.
pub fn parse_lenient(text: &str) -> Result<Listed, Vec<String>> {
    let (entries, mut problems) = scan(text)?;
    if entries.is_empty() {
        problems.push("file: no usable entries".to_string());
        return Err(problems);
    }
    Ok(Listed { entries, problems })
}

/// Reads and parses the watch list at `path`.
pub fn read(path: &Path) -> Result<Vec<WatchEntry>, String> {
    read_from(open(path)?)
}

/// `read`, dropping each bad entry instead of refusing the list.
pub fn read_lenient(path: &Path) -> Result<Listed, String> {
    read_from_lenient(open(path)?)
}

fn open(path: &Path) -> Result<std::fs::File, String> {
    std::fs::File::open(path).map_err(|e| format!("cannot read {}: {e}", path.display()))
}

/// Reads and parses a watch list from `input` (a file or stdin).
pub fn read_from(input: impl Read) -> Result<Vec<WatchEntry>, String> {
    parse(&read_text(input)?).map_err(|p| p.join("\n"))
}

/// `read_from`, dropping each bad entry instead of refusing the list.
pub fn read_from_lenient(input: impl Read) -> Result<Listed, String> {
    parse_lenient(&read_text(input)?).map_err(|p| p.join("\n"))
}

fn read_text(input: impl Read) -> Result<String, String> {
    // One byte over the limit is enough for parse to refuse the list without reading all of it.
    let mut buf = Vec::new();
    if let Err(e) = input.take(MAX_BYTES as u64 + 1).read_to_end(&mut buf) {
        return Err(format!("cannot read the watch list: {e}"));
    }
    String::from_utf8(buf).map_err(|_| "watch list is not valid UTF-8".to_string())
}

fn owner_matches(e: &WatchEntry, owner: &str) -> bool {
    e.repo
        .split_once('/')
        .is_some_and(|(o, _)| o.eq_ignore_ascii_case(owner))
}

/// One `entry N: repo owner differs from the repository owner` line per entry whose owner differs
/// from `owner`, case-insensitive; an empty `owner` gives `file: repository owner is not known`.
/// Pure: it never reads the environment.
pub fn check_owner(entries: &[WatchEntry], owner: &str) -> Vec<String> {
    if owner.is_empty() {
        return vec!["file: repository owner is not known".to_string()];
    }
    entries
        .iter()
        .filter(|e| !owner_matches(e, owner))
        .map(|e| {
            format!(
                "entry {}: repo owner differs from the repository owner",
                e.number
            )
        })
        .collect()
}

/// The owner rule for one entry at a time: entries of another owner are dropped and reported. An
/// unknown owner, or no entry left, is an `Err` with every line.
pub fn keep_owner(list: Listed, owner: &str) -> Result<Listed, String> {
    if owner.is_empty() {
        return Err(check_owner(&[], owner).join("\n"));
    }
    let mut problems = list.problems;
    problems.extend(check_owner(&list.entries, owner));
    let entries: Vec<WatchEntry> = list
        .entries
        .into_iter()
        .filter(|e| owner_matches(e, owner))
        .collect();
    if entries.is_empty() {
        problems.push("file: no usable entries".to_string());
        return Err(problems.join("\n"));
    }
    Ok(Listed { entries, problems })
}
