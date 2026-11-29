//! T008 (feature 013): the permanent hostile-list test, library half. The CLI half is in
//! `tests/cli.rs` (`hostile_*`). FEATURE 011 IS BOUND BY THIS TEST: its tasks name it as a gate, and any
//! change to the plan, the walk, the parser or a fault line must keep it green.
//!
//! Every field of the list is a unique `SECRETMARK_*` marker. No parse error, owner error, problem line,
//! summary line, unchecked entry or status text may carry one, and none may carry a numeric id either.
//! The candidates and the rows hold repo names on purpose (the jobs need them); they are private files
//! and are not part of the public text checked here.

use crate::fake::FakeApi;
use crate::github::ApiError;
use crate::plan::{candidates, finish, Apis, Opts};
use crate::plan_tests::{add_repo, fake, opts, rows};
use crate::watch::{check_owner, parse};

const OWN: &str = "SECRETMARK-OWN";

fn repo(n: u32) -> String {
    format!("{OWN}/SECRETMARK_REPO{n}")
}

/// Eight entries, each wrong or special in its own way.
fn invalid_list() -> String {
    format!(
        "[[watch]]\nrepo = \"{}\"\nid = 424242\nbranches = [\"main\", \"SECRETMARK_BRANCH*\"]\n\n\
         [[watch]]\nrepo = \"{}\"\nbranches = [\"SECRETMARK_GLOB x\"]\n\n\
         [[watch]]\nrepo = \"{}\"\nid = 424243\nsecrets = [\"SECRETMARK_NAME-\"]\n\n\
         [[watch]]\nrepo = \"{}\"\nSECRETMARK_KEY = 1\n\n\
         [[watch]]\nrepo = \"{}\"\nprovider = \"SECRETMARK_PROV\"\n\n\
         [[watch]]\nrepo = \"{}\"\nid = \"SECRETMARK_ID\"\n\n\
         [[watch]]\nrepo = \"{}\"\nid = 424244\nallow_docker = true\n\n\
         [[watch]]\nrepo = \"SECRETMARK_BADREPO\"\n",
        repo(1),
        repo(2),
        repo(3),
        repo(4),
        repo(5),
        repo(6),
        repo(7),
    )
}

fn no_marker(text: &str) {
    for needle in ["SECRETMARK", "424242", "424243", "424244", "313131"] {
        assert!(!text.contains(needle), "{needle} in {text}");
    }
}

#[test]
fn parse_reports_each_bad_entry_by_number_and_echoes_nothing() {
    let p = parse(&invalid_list()).unwrap_err();
    assert_eq!(
        p,
        [
            "entry 2: malformed glob (unsupported character)",
            "entry 3: secret is reserved or malformed",
            "entry 4: unknown key",
            "entry 5: unsupported provider",
            "entry 6: id is not a number",
            "entry 8: repo is not owner/name",
        ]
    );
    no_marker(&p.join("\n"));
}

#[test]
fn a_toml_syntax_error_in_a_hostile_list_gives_a_line_number_only() {
    let t = format!(
        "# SECRETMARK_C\n[[watch]]\nrepo = \"{}\" SECRETMARK_JUNK\n",
        repo(1)
    );
    let p = parse(&t).unwrap_err();
    assert_eq!(p, ["line 3: invalid TOML"]);
}

fn valid_list() -> String {
    format!(
        "[[watch]]\nrepo = \"{}\"\nid = 424242\nbranches = [\"main\", \"SECRETMARK_BRANCH*\"]\n\n\
         [[watch]]\nrepo = \"{}\"\nid = 424243\n\n\
         [[watch]]\nrepo = \"{}\"\nid = 424244\nallow_docker = true\nsecrets = [\"SECRETMARK_NAME\"]\n\n\
         [[watch]]\nrepo = \"{}\"\nid = 313131\n",
        repo(1),
        repo(2),
        repo(3),
        repo(4),
    )
}

#[test]
fn check_owner_lines_for_a_hostile_list_carry_numbers_only() {
    let list = parse(&valid_list()).unwrap();
    let wrong = check_owner(&list, "SECRETMARK-OTHER");
    assert_eq!(wrong.len(), 4);
    no_marker(&wrong.join("\n"));
    assert!(check_owner(&list, OWN).is_empty());
    let unknown = check_owner(&list, "");
    assert_eq!(unknown, ["file: repository owner is not known"]);
}

/// Seeds as `main.rs` builds them (D6): every repo and every owner.
fn seeds(list: &[crate::watch::WatchEntry]) -> Vec<String> {
    let mut s: Vec<String> = list.iter().map(|e| e.repo.clone()).collect();
    s.push(OWN.to_string());
    s
}

fn world() -> (FakeApi, FakeApi) {
    let (plain, docker) = (fake(), fake());
    for (n, api) in [(1, &plain), (2, &plain), (4, &plain), (3, &docker)] {
        add_repo(api, &repo(n), &[("main", n, 10)], &["."]);
        api.set_repo(&repo(n), 424_241 + n as u64, false, "main");
    }
    // entry 4 lists id 313131: the API disagrees
    plain.set_repo(&repo(4), 7, false, "main");
    plain.fail(
        &format!("branches {}", repo(2)),
        ApiError::Net(format!("GET /x: {} exploded under {OWN}", repo(2))),
    );
    docker.fail(
        &format!("repo {}", repo(3)),
        ApiError::Net(format!("GET /y: {} refused", repo(3))),
    );
    (plain, docker)
}

#[test]
fn candidates_and_finish_print_no_marker_and_no_id() {
    let list = parse(&valid_list()).unwrap();
    let (plain, docker) = world();
    let o = Opts {
        secrets: seeds(&list),
        ..opts()
    };
    let apis = Apis {
        plain: &plain,
        docker: &docker,
    };
    let cand = candidates(&apis, &list, &o);
    let fin = finish(&apis, cand.clone(), &o);
    // the failing entries are named by number
    for want in [
        "entry 2: ",
        "entry 3: ",
        "entry 4: id differs from the list",
    ] {
        assert!(
            cand.problems.iter().any(|p| p.starts_with(want)),
            "{want}: {:?}",
            cand.problems
        );
    }
    let mut public = format!(
        "{:?}\n{:?}\n{:?}\n{:?}\n{}\n",
        cand.problems, cand.unchecked, fin.problems, fin.unchecked, fin.summary
    );
    for api in [&plain, &docker] {
        for p in api.posts() {
            public.push_str(&format!("{} {} {}\n", p.context, p.state, p.description));
        }
    }
    no_marker(&public);
    // entry 1 still planned: the hostile entries did not stop the good one
    assert_eq!(rows(&fin).len(), 1, "{public}");
    assert!(fin.summary.contains("- item 0"), "{}", fin.summary);
}

#[test]
fn a_docker_entry_without_the_docker_token_is_named_by_number() {
    // the `main.rs` partition drops the docker entry; its line is `entry N: FACTORY_CI_TOKEN_DOCKER is not set`.
    // At the library, an entry whose lookup fails keeps `entry N` and no marker.
    let list = parse(&valid_list()).unwrap();
    let (plain, docker) = world();
    let apis = Apis {
        plain: &plain,
        docker: &docker,
    };
    let o = Opts {
        secrets: seeds(&list),
        ..opts()
    };
    let cand = candidates(&apis, &list[2..3], &o);
    assert_eq!(cand.problems.len(), 1);
    assert!(
        cand.problems[0].starts_with("entry 3: "),
        "{:?}",
        cand.problems
    );
    no_marker(&cand.problems.join("\n"));
}

struct Lcg(u64);
impl Lcg {
    fn next(&mut self, m: u64) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        (self.0 >> 33) % m
    }
}

#[test]
fn no_generated_hostile_list_leaks_a_marker_through_parse() {
    // I1 as a property: every field takes a marker or a valid value at random
    let mut rng = Lcg(0x0013);
    for round in 0..300 {
        let mut text = String::new();
        for i in 0..1 + rng.next(6) {
            let pick = |rng: &mut Lcg, good: &str, bad: String| {
                if rng.next(2) == 0 {
                    good.to_string()
                } else {
                    bad
                }
            };
            let r = pick(
                &mut rng,
                &format!("o/r{i}"),
                format!("SECRETMARK_R{round}x{i}"),
            );
            text += &format!("[[watch]]\nrepo = \"{r}\"\n");
            if rng.next(2) == 0 {
                text += &format!(
                    "id = {}\n",
                    pick(&mut rng, "7", format!("\"SECRETMARK_I{i}\""))
                );
            }
            if rng.next(2) == 0 {
                let g = pick(&mut rng, "main", format!("SECRETMARK_G{i} x"));
                text += &format!("branches = [\"{g}\"]\n");
            }
            if rng.next(2) == 0 {
                let g = pick(&mut rng, "main", format!("SECRETMARK_S{i}["));
                text += &format!("secret_branches = [\"{g}\"]\n");
            }
            if rng.next(2) == 0 {
                let s = pick(&mut rng, "OK_NAME", format!("SECRETMARK_N{i}-"));
                text += &format!("secrets = [\"{s}\"]\n");
            }
            if rng.next(3) == 0 {
                text += &format!("SECRETMARK_K{i} = 1\n");
            }
            if rng.next(3) == 0 {
                let v = pick(&mut rng, "github", format!("SECRETMARK_P{i}"));
                text += &format!("provider = \"{v}\"\n");
            }
        }
        if let Err(p) = parse(&text) {
            let all = p.join("\n");
            assert!(!all.contains("SECRETMARK"), "{all} for {text}");
            assert!(
                p.iter().all(|l| l.starts_with("entry ")
                    || l.starts_with("file: ")
                    || l.starts_with("line ")),
                "{p:?}"
            );
        }
    }
}
