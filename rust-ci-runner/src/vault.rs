//! The vault read by domain (011 D3). The one source file that may name the vendor.
use crate::engine::{read_capped, Engine};
use crate::util::{base64, random_id};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::process::Stdio;
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// Closed list of failure reasons; `Display` is the word and nothing else.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    Key,
    Bw,
    Login,
    Unlock,
    List,
    Parse,
    NoMatch,
    Field,
    Short,
    Wipe,
}

impl fmt::Display for Reason {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(match self {
            Reason::Key => "key",
            Reason::Bw => "bw",
            Reason::Login => "login",
            Reason::Unlock => "unlock",
            Reason::List => "list",
            Reason::Parse => "parse",
            Reason::NoMatch => "no match",
            Reason::Field => "field",
            Reason::Short => "short",
            Reason::Wipe => "wipe",
        })
    }
}

/// The five values; handed to `bw-list` in the child environment as `BW_CLIENTID`,
/// `BW_CLIENTSECRET`, `BW_PASSWORD`, and as the two arguments (org, collection).
pub struct Creds {
    pub client_id: String,
    pub client_secret: String,
    pub password: String,
    pub org: String,
    pub collection: String,
}

pub enum Launch {
    /// Manual `ci`: the script itself.
    Direct { script: String },
    /// Tick: `<engine> run ... <image> <org> <collection>` of a pinned image.
    Container { engine: String, image: String },
}

/// The longest `bw-list` output read: a collection of items.
const MAX_LIST: u64 = 16 << 20;

/// Runs `bw-list`; exit 11..15 map to login, unlock, list, bw, wipe; stdout is the item list.
/// The script's stderr goes nowhere and nothing it prints reaches a reason.
pub fn fetch(launch: &Launch, creds: &Creds, limit: Duration) -> Result<String, Reason> {
    let mut name = None;
    let (bin, mut args) = match launch {
        Launch::Direct { script } => (script.as_str(), Vec::new()),
        Launch::Container { engine, image } => {
            let flags = [
                "run",
                "--rm",
                "--init",
                "--read-only",
                "--cap-drop",
                "ALL",
                "--security-opt",
                "no-new-privileges",
                "--tmpfs",
                "/tmp:rw,size=64m",
                "-e",
                "HOME=/tmp",
                "-e",
                "BW_CLIENTID",
                "-e",
                "BW_CLIENTSECRET",
                "-e",
                "BW_PASSWORD",
                "--entrypoint",
                "/usr/local/bin/bw-list",
            ];
            let mut a: Vec<String> = flags.iter().map(|s| s.to_string()).collect();
            // A name lets a timeout remove the container: killing the client leaves it running.
            let n = format!("factory-ci-vault-{}", random_id());
            a.extend(["--name".to_string(), n.clone()]);
            name = Some(n);
            a.push(image.clone());
            (engine.as_str(), a)
        }
    };
    args.push(creds.org.clone());
    args.push(creds.collection.clone());
    // Values travel in the child environment by name, never in argv.
    let env = [
        ("BW_CLIENTID".to_string(), creds.client_id.clone()),
        ("BW_CLIENTSECRET".to_string(), creds.client_secret.clone()),
        ("BW_PASSWORD".to_string(), creds.password.clone()),
    ];
    let engine = Engine::new(bin);
    let mut c = engine.command(&args, &env);
    c.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = c.spawn().map_err(|_| Reason::Bw)?;
    let out = child.stdout.take();
    // A plain thread, not a scope: a grandchild that keeps the pipe open must not block the return.
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(out.map(|r| read_capped(r, MAX_LIST)).unwrap_or_default());
    });
    let end = Instant::now() + limit;
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) if Instant::now() < end => std::thread::sleep(Duration::from_millis(25)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                if let Some(n) = &name {
                    engine.kill(n);
                }
                return Err(Reason::Bw);
            }
        }
    };
    match status.code() {
        Some(0) => rx
            .recv_timeout(Duration::from_secs(2))
            .map_err(|_| Reason::Bw),
        Some(11) => Err(Reason::Login),
        Some(12) => Err(Reason::Unlock),
        Some(13) => Err(Reason::List),
        Some(15) => Err(Reason::Wipe),
        _ => Err(Reason::Bw),
    }
}

/// FR-043: `https` scheme (any case), host equals `domain` or ends with `.domain`, no userinfo,
/// no control character, no `%` in the host, not empty.
pub fn uri_matches(domain: &str, uri: &str) -> bool {
    let Some((scheme, rest)) = uri.split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let end = rest.find(['/', '?', '#', '\\']).unwrap_or(rest.len());
    let auth = &rest[..end];
    if auth.contains(['@', '%']) || auth.chars().any(char::is_control) {
        return false;
    }
    // A port is ignored.
    let host = match auth.rsplit_once(':') {
        Some((h, p)) if p.bytes().all(|b| b.is_ascii_digit()) => h,
        _ => auth,
    };
    let host = host.to_ascii_lowercase();
    let host = host.strip_suffix('.').unwrap_or(&host);
    !host.is_empty()
        && !host.starts_with('.')
        && (host == domain || host.ends_with(&format!(".{domain}")))
}

/// `Debug` prints no value.
pub struct Resolved {
    /// `(domain, field)` to value.
    pub values: BTreeMap<(String, String), String>,
    /// One count per domain that matched more than one item.
    pub multi: Vec<usize>,
}

impl fmt::Debug for Resolved {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.debug_struct("Resolved").finish_non_exhaustive()
    }
}

/// The text of `field` of a login item: `username`, `password` or a custom field by exact name.
fn field_of<'a>(item: &'a serde_json::Value, field: &str) -> Option<&'a str> {
    match field {
        "username" | "password" => item.get("login")?.get(field)?.as_str(),
        _ => item
            .get("fields")?
            .as_array()?
            .iter()
            .find(|f| f.get("name").and_then(|n| n.as_str()) == Some(field))?
            .get("value")?
            .as_str(),
    }
}

/// Picks per domain the lowest item id among matching login items and reads each wanted field.
pub fn resolve(list: &str, wants: &[(String, String)]) -> Result<Resolved, Reason> {
    // Not `serde_json`'s error: its text can quote the input.
    let all: serde_json::Value = serde_json::from_str(list).map_err(|_| Reason::Parse)?;
    let items = all.as_array().ok_or(Reason::Parse)?;
    let domains: BTreeSet<&str> = wants.iter().map(|(d, _)| d.as_str()).collect();
    let (mut chosen, mut multi) = (BTreeMap::new(), Vec::new());
    for domain in domains {
        let mut hits: Vec<(&str, &serde_json::Value)> = items
            .iter()
            .filter(|i| i.get("type").and_then(|t| t.as_i64()) == Some(1))
            .filter_map(|i| Some((i.get("id")?.as_str()?, i)))
            .filter(|(_, i)| {
                i.get("login")
                    .and_then(|l| l.get("uris"))
                    .and_then(|u| u.as_array())
                    .is_some_and(|u| {
                        u.iter()
                            .filter_map(|x| x.get("uri")?.as_str())
                            .any(|x| uri_matches(domain, x))
                    })
            })
            .collect();
        hits.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
        let first = hits.first().ok_or(Reason::NoMatch)?;
        if hits.len() > 1 {
            multi.push(hits.len());
        }
        chosen.insert(domain, first.1);
    }
    let mut values = BTreeMap::new();
    for (domain, field) in wants {
        let v = field_of(chosen[domain.as_str()], field)
            .filter(|v| !v.is_empty() && !v.contains('\0'))
            .ok_or(Reason::Field)?;
        if v.lines().any(|l| l.trim().chars().count() < 4) {
            return Err(Reason::Short);
        }
        values.insert((domain.clone(), field.clone()), v.to_string());
    }
    Ok(Resolved { values, multi })
}

/// `fetch` then `resolve`. A list failure is tried once more, a login or unlock failure never (the
/// login throttle).
pub fn read(
    launch: &Launch,
    creds: &Creds,
    wants: &[(String, String)],
    limit: Duration,
) -> Result<Resolved, Reason> {
    let out = match fetch(launch, creds, limit) {
        Err(Reason::List | Reason::Bw) => fetch(launch, creds, limit)?,
        other => other?,
    };
    resolve(&out, wants)
}

/// `::add-mask::` lines for the value, its base64 form and each line of 4 or more characters;
/// `%`, CR and LF escaped as `%25`, `%0D`, `%0A`.
pub fn mask_lines(value: &str) -> Vec<String> {
    let escape = |s: &str| {
        s.replace('%', "%25")
            .replace('\r', "%0D")
            .replace('\n', "%0A")
    };
    let mut texts = vec![value.to_string(), base64(value.as_bytes())];
    texts.extend(
        value
            .lines()
            .map(str::trim)
            .filter(|l| l.chars().count() >= 4)
            .map(String::from),
    );
    let mut lines: Vec<String> = Vec::new();
    for t in texts {
        let l = format!("::add-mask::{}", escape(&t));
        if !lines.contains(&l) {
            lines.push(l);
        }
    }
    lines
}

/// `FACTORY_CI_RUNNER_IMAGE` when set and pinned (`@sha256:<64 hex>`); a missing or unpinned image is `Reason::Bw`.
pub fn runner_image(env: &dyn Fn(&str) -> Option<String>) -> Result<String, Reason> {
    let image = env("FACTORY_CI_RUNNER_IMAGE").ok_or(Reason::Bw)?;
    let pinned = image.split_once("@sha256:").is_some_and(|(repo, hex)| {
        !repo.is_empty()
            && !repo.starts_with('-')
            && repo.bytes().all(|b| b.is_ascii_graphic())
            && hex.len() == 64
            && hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    });
    if pinned {
        Ok(image)
    } else {
        Err(Reason::Bw)
    }
}
