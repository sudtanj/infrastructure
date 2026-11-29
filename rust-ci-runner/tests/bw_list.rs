//! 011 FR-084, FR-045: `bw-list.sh` run for real under `/bin/sh` with a stand-in `bw` first on PATH. The
//! stand-in records its arguments, its environment and each data directory, and fails on request. The
//! stand-in `rm` (wipe case) leaves the directory behind. No real Bitwarden call, no network.
//! Runs in the selftest (`--test '*'`); add `--test bw_list` to the integration command of
//! `.factory-ci.toml` to run it in the runner pipeline too.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};

const MASTER: &str = "master-pass-canary-0042";
const LIST: &str = "[{\"id\":\"item-1\"}]";
const SESSION: &str = "session-canary-7781";
const NOISE_ERR: &str = "STDERR-NOISE";
const NOISE_OUT: &str = "LOGIN-STDOUT-NOISE";

static N: AtomicUsize = AtomicUsize::new(0);

const FAKE_BW: &str = r#"#!/bin/sh
d='@D@'
echo "$*" >> "$d/calls"
echo "$BITWARDENCLI_APPDATA_DIR" >> "$d/dirs"
echo "STDERR-NOISE $BW_PASSWORD" >&2
f=$(cat "$d/fail")
case "$1" in
  --version) [ "$f" = version ] && exit 1; echo 2026.10.1; exit 0;;
  login) echo LOGIN-STDOUT-NOISE; [ "$f" = login ] && exit 1; exit 0;;
  unlock) [ "$f" = unlock ] && exit 1; cat "$d/session"; exit 0;;
  list) [ "$f" = list ] && exit 1; echo "$BW_SESSION" >> "$d/sessions"; cat "$d/list"; exit 0;;
  logout) exit 0;;
esac
exit 0
"#;

struct Sim {
    dir: PathBuf,
}

fn write_exec(path: &Path, text: &str) {
    use std::os::unix::fs::PermissionsExt;
    // Written by a child shell so no open write handle of this process is inherited by a parallel fork.
    let done = Command::new("/bin/sh")
        .args(["-c", "printf '%s' \"$0\" > \"$1\"", text])
        .arg(path)
        .status()
        .expect("sh starts");
    assert!(done.success(), "cannot write {}", path.display());
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

impl Sim {
    fn new() -> Sim {
        let id = N.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!("fci-bwlist-{}-{id}", std::process::id()));
        std::fs::create_dir_all(dir.join("bin")).unwrap();
        std::fs::write(dir.join("fail"), "").unwrap();
        std::fs::write(dir.join("session"), SESSION).unwrap();
        std::fs::write(dir.join("list"), LIST).unwrap();
        let text = FAKE_BW.replace("@D@", &dir.display().to_string());
        write_exec(&dir.join("bin/bw"), &text);
        Sim { dir }
    }

    fn set(&self, name: &str, text: &str) {
        std::fs::write(self.dir.join(name), text).unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("bw-list.sh");
        Command::new("/bin/sh")
            .arg(script)
            .args(args)
            .env_clear()
            .env(
                "PATH",
                format!("{}:/usr/bin:/bin", self.dir.join("bin").display()),
            )
            .env("BW_CLIENTID", "client-id-x")
            .env("BW_CLIENTSECRET", "client-secret-x")
            .env("BW_PASSWORD", MASTER)
            .output()
            .expect("sh starts")
    }

    fn lines(&self, name: &str) -> Vec<String> {
        std::fs::read_to_string(self.dir.join(name))
            .unwrap_or_default()
            .lines()
            .map(String::from)
            .collect()
    }

    /// The data directories `bw` saw, one each.
    fn data_dirs(&self) -> Vec<String> {
        let mut v: Vec<String> = self
            .lines("dirs")
            .into_iter()
            .filter(|d| !d.is_empty())
            .collect();
        v.dedup();
        v
    }
}

impl Drop for Sim {
    fn drop(&mut self) {
        for d in self.data_dirs() {
            if d.starts_with("/tmp/bw") {
                let _ = std::fs::remove_dir_all(d);
            }
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn text(o: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    )
}

fn no_leak(o: &Output) {
    let all = text(o);
    for needle in [NOISE_ERR, NOISE_OUT, MASTER, SESSION, "client-secret-x"] {
        assert!(!all.contains(needle), "{needle} leaked: {all}");
    }
}

#[test]
fn a_good_run_prints_only_the_list_and_logs_out_and_wipes() {
    let s = Sim::new();
    let o = s.run(&["org-1", "col-1"]);
    assert_eq!(o.status.code(), Some(0), "{}", text(&o));
    assert_eq!(String::from_utf8_lossy(&o.stdout), format!("{LIST}\n"));
    assert!(o.stderr.is_empty(), "{}", text(&o));
    assert_eq!(
        s.lines("calls"),
        [
            "--version",
            "login --apikey --nointeraction --quiet",
            "unlock --passwordenv BW_PASSWORD --raw --nointeraction",
            "list items --organizationid org-1 --collectionid col-1 --nointeraction",
            "logout",
        ]
    );
    assert_eq!(s.lines("sessions"), [SESSION]);
    let dirs = s.data_dirs();
    assert_eq!(dirs.len(), 1, "{dirs:?}");
    assert!(dirs[0].starts_with("/tmp/bw") && dirs[0].len() > "/tmp/bw".len());
    assert!(!Path::new(&dirs[0]).exists(), "the data directory is gone");
}

#[test]
fn the_master_password_never_reaches_an_argument() {
    let s = Sim::new();
    s.run(&["org-1", "col-1"]);
    for c in s.lines("calls") {
        assert!(!c.contains(MASTER) && !c.contains("client-secret-x"), "{c}");
    }
}

#[test]
fn every_failure_has_its_own_exit_code_prints_no_list_and_still_wipes() {
    // FR-084: 11 login, 12 unlock, 13 list, 14 bw unusable
    for (fail, code) in [("login", 11), ("unlock", 12), ("list", 13), ("version", 14)] {
        let s = Sim::new();
        s.set("fail", fail);
        let o = s.run(&["org-1", "col-1"]);
        assert_eq!(o.status.code(), Some(code), "{fail}: {}", text(&o));
        assert!(o.stdout.is_empty(), "{fail}: {}", text(&o));
        no_leak(&o);
        for d in s.data_dirs() {
            assert!(!Path::new(&d).exists(), "{fail}: {d} survived");
        }
        if fail != "version" {
            assert_eq!(
                s.lines("calls").last().map(String::as_str),
                Some("logout"),
                "{fail}"
            );
        }
    }
}

#[test]
fn an_empty_session_is_an_unlock_failure() {
    let s = Sim::new();
    s.set("session", "");
    let o = s.run(&["org-1", "col-1"]);
    assert_eq!(o.status.code(), Some(12), "{}", text(&o));
    assert!(o.stdout.is_empty());
}

#[test]
fn a_missing_bw_is_exit_14() {
    let s = Sim::new();
    std::fs::remove_file(s.dir.join("bin/bw")).unwrap();
    let o = s.run(&["org-1", "col-1"]);
    // A real `bw` on the host PATH would make this a different test; the image has it at /usr/local/bin.
    if Path::new("/usr/bin/bw").exists() || Path::new("/bin/bw").exists() {
        return;
    }
    assert_eq!(o.status.code(), Some(14), "{}", text(&o));
    assert!(o.stdout.is_empty());
}

#[test]
fn missing_arguments_end_13_without_calling_bw() {
    let cases: [&[&str]; 4] = [&[], &["org-1"], &["", "col-1"], &["org-1", ""]];
    for args in cases {
        let s = Sim::new();
        let o = s.run(args);
        assert_eq!(o.status.code(), Some(13), "{args:?}: {}", text(&o));
        assert!(s.lines("calls").is_empty(), "{args:?}");
        assert!(o.stdout.is_empty());
    }
}

#[test]
fn a_data_directory_that_survives_the_wipe_is_exit_15_and_no_list() {
    // The stand-in `rm` does nothing, so the directory stays: the list must not be printed.
    let s = Sim::new();
    write_exec(&s.dir.join("bin/rm"), "#!/bin/sh\nexit 0\n");
    let o = s.run(&["org-1", "col-1"]);
    assert_eq!(o.status.code(), Some(15), "{}", text(&o));
    assert!(o.stdout.is_empty(), "{}", text(&o));
    no_leak(&o);
}

#[test]
fn two_runs_use_two_data_directories() {
    // a fresh directory per run: no reuse of a session left by an earlier run
    let a = Sim::new();
    a.run(&["org-1", "col-1"]);
    let b = Sim::new();
    b.run(&["org-1", "col-1"]);
    assert_ne!(a.data_dirs(), b.data_dirs());
}

#[test]
fn a_hostile_list_is_printed_whole_and_only_on_stdout() {
    // the script does not parse the list: quotes, a dollar sign and a backtick pass through unchanged
    let s = Sim::new();
    let list = "[{\"name\":\"a $(echo x) `id` \\\"q\\\"\"}]";
    s.set("list", list);
    let o = s.run(&["org-1", "col-1"]);
    assert_eq!(o.status.code(), Some(0), "{}", text(&o));
    assert_eq!(String::from_utf8_lossy(&o.stdout), format!("{list}\n"));
}
