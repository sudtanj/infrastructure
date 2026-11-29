//! T048. Watch entry `id` and `secret_branches`, and the row fields they feed. FR-040, FR-041,
//! FR-052, FR-060; AS 12.2, 12.11. Nothing here mentions a vendor
//! (FR-038, tests/no_vendor.rs skips `*_tests.rs`). Helpers come from `plan_tests`.

use crate::plan_tests::{add_repo, entries, fake, opts, plan_all, rows};
use crate::watch::parse;

const R: &str = "o/r";

fn entry(extra: &str) -> String {
    format!("[[watch]]\nrepo = \"{R}\"\n{extra}\n")
}

/// With an id: 013 requires one next to `secrets` and `allow_docker`.
fn entry_id(extra: &str) -> String {
    format!("[[watch]]\nrepo = \"{R}\"\nid = 1\n{extra}\n")
}

#[test]
fn id_parses_as_a_number_and_a_string_is_refused() {
    assert_eq!(parse(&entry("id = 42")).unwrap()[0].id, Some(42));
    assert!(parse(&entry("id = \"42\"")).is_err());
    assert!(parse(&entry("id = -1")).is_err());
}

#[test]
fn secret_branches_parse_and_follow_the_glob_rules_of_branches() {
    let v = parse(&entry("secret_branches = [\"main\", \"release/*\"]")).unwrap();
    assert_eq!(
        v[0].secret_branches,
        Some(vec!["main".to_string(), "release/*".to_string()])
    );
    for bad in ["\"\"", "\"a[b\"", "\"a b\"", "\"a..b\""] {
        assert!(
            parse(&entry(&format!("secret_branches = [{bad}]"))).is_err(),
            "{bad}"
        );
    }
}

#[test]
fn bitwarden_project_is_an_unknown_key() {
    // FR-040: no per-repo projects
    let p = parse(&entry("bitwarden_project = \"x\"")).unwrap_err();
    assert_eq!(p, ["entry 1: unknown key"]);
}

#[test]
fn the_store_token_name_in_secrets_is_a_problem() {
    let p = parse(&entry_id("secrets = [\"BWS_ACCESS_TOKEN\"]")).unwrap_err();
    assert_eq!(p, ["entry 1: secret is reserved or malformed"]);
}

#[test]
fn rows_carry_repo_id_only_when_the_api_id_matches() {
    let api = fake();
    api.set_repo(R, 7, false, "main");
    add_repo(&api, R, &[("main", 1, 10)], &["."]);
    let (_, ok) = plan_all(&api, &entries(&[(R, "id = 7")]), &opts());
    assert_eq!(rows(&ok)[0].repo_id, "7");
    let (_, none) = plan_all(&fake_with(7), &entries(&[(R, "")]), &opts());
    assert_eq!(rows(&none)[0].repo_id, "");
    let bad = fake_with(8);
    let (_, fin) = plan_all(&bad, &entries(&[(R, "id = 7")]), &opts());
    assert!(rows(&fin).is_empty());
    assert_eq!(fin.problems.len(), 1);
}

fn fake_with(id: u64) -> crate::fake::FakeApi {
    let api = fake();
    api.set_repo(R, id, false, "main");
    add_repo(&api, R, &[("main", 1, 10)], &["."]);
    api
}

#[test]
fn rows_carry_the_entry_shared_names_space_separated() {
    let api = fake_with(1);
    let (_, fin) = plan_all(
        &api,
        &entries(&[(R, "id = 1\nsecrets = [\"NPM_TOKEN\", \"DEPLOY_KEY\"]")]),
        &opts(),
    );
    assert_eq!(rows(&fin)[0].secrets, "NPM_TOKEN DEPLOY_KEY");
    let (_, none) = plan_all(&fake_with(1), &entries(&[(R, "")]), &opts());
    assert_eq!(rows(&none)[0].secrets, "");
}

#[test]
fn the_tick_gives_no_row_secrets_whatever_secret_branches_says() {
    // FR-060, AS 12.11, I29
    let api = fake();
    api.set_repo(R, 1, false, "main");
    add_repo(
        &api,
        R,
        &[("main", 1, 30), ("dev", 2, 20), ("release/1", 3, 10)],
        &["."],
    );
    let (_, d) = plan_all(&api, &entries(&[(R, "")]), &opts());
    for r in rows(&d) {
        assert!(!r.secrets_ok, "{}", r.branch);
    }
    let api = fake();
    api.set_repo(R, 1, false, "main");
    add_repo(
        &api,
        R,
        &[("main", 1, 30), ("dev", 2, 20), ("release/1", 3, 10)],
        &["."],
    );
    let (_, e) = plan_all(
        &api,
        &entries(&[(R, "secret_branches = [\"release/*\", \"dev\"]")]),
        &opts(),
    );
    for r in rows(&e) {
        assert!(!r.secrets_ok, "{}", r.branch);
    }
}

#[test]
fn phase_a_makes_no_write_and_never_names_a_store() {
    let api = fake_with(1);
    let apis = crate::plan::Apis::same(&api);
    let cand = crate::plan::candidates(&apis, &entries(&[(R, "")]), &opts());
    assert_eq!(cand.rows.len(), 1);
    assert_eq!(api.writes(), 0);
}

// ---- 010 T003: FR-004. `BW_` and `BITWARDEN` are reserved. ----

#[test]
fn bw_and_bitwarden_names_are_refused_in_an_entry_and_a_pipeline() {
    for n in [
        "BW_X",
        "BW_",
        "bw_x",
        "BITWARDEN",
        "bitwarden_x",
        "Bitwarden",
        "BITWARDENX",
    ] {
        let p = parse(&entry_id(&format!("secrets = [{n:?}]"))).unwrap_err();
        assert_eq!(p, ["entry 1: secret is reserved or malformed"], "{n}");
        let t = format!("[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\nsecrets = [{n:?}]\n");
        let v = crate::pipeline::parse(&t).unwrap_err();
        assert!(v.iter().any(|l| l.contains(n)), "{n} in a pipeline: {v:?}");
        assert!(!crate::pipeline::valid_secret_name(n), "{n}");
    }
    for n in ["BWX", "MY_BW_KEY", "SITE_API_KEY"] {
        assert!(
            parse(&entry_id(&format!("secrets = [{n:?}]"))).is_ok(),
            "{n}"
        );
        assert!(crate::pipeline::valid_secret_name(n), "{n}");
    }
}

// ---- 011 T007: the six runner keys, FR-034, FR-037 ----

const SIX_KEYS: [&str; 6] = [
    "FACTORY_CI_SCHEDULE_TOKEN",
    "FACTORY_CI_VAULT_CLIENTID",
    "FACTORY_CI_VAULT_CLIENTSECRET",
    "FACTORY_CI_VAULT_PASSWORD",
    "FACTORY_CI_VAULT_ORGID",
    "FACTORY_CI_VAULT_COLLECTIONID",
];

#[test]
fn each_runner_key_is_refused_in_a_watch_list_and_a_pipeline_whatever_the_case() {
    // FR-034, `Runner keys`: the existing `FACTORY_CI` prefix already covers them; this pins it
    for k in SIX_KEYS {
        for n in [k.to_string(), k.to_lowercase(), format!("{k}X")] {
            let p = parse(&entry_id(&format!("secrets = [{n:?}]"))).unwrap_err();
            assert_eq!(p, ["entry 1: secret is reserved or malformed"], "{n}");
            let t = format!("[steps.a]\nimage = \"x\"\ncommands = [\"y\"]\nsecrets = [{n:?}]\n");
            assert!(crate::pipeline::parse(&t).is_err(), "{n} in a pipeline");
            assert!(!crate::pipeline::valid_secret_name(&n), "{n}");
        }
    }
}

#[test]
#[ignore = "test-first"]
fn each_runner_key_is_refused_as_a_vault_env_name() {
    // FR-034, contracts "Step vault": `env` follows the secret name rule
    for k in SIX_KEYS {
        for n in [k.to_string(), k.to_lowercase()] {
            let t = format!(
                "[steps.a]\nschedule = true\nimage = \"x\"\ncommands = [\"y\"]\n\
                 vault = [{{ domain = \"a.com\", field = \"username\", env = {n:?} }}]\n"
            );
            assert!(crate::pipeline::parse(&t).is_err(), "{n}");
        }
    }
}

#[test]
fn a_name_that_merely_resembles_a_runner_key_is_still_the_secret_name_rule() {
    // not over-broad: a plain name next to the keys stays valid
    for n in ["SCHEDULE_TOKEN", "VAULT_PASSWORD", "MY_VAULT_ORGID"] {
        assert!(crate::pipeline::valid_secret_name(n), "{n}");
    }
}

fn fault_text(text: &str) -> String {
    use crate::log::{tests::Buf, Log};
    let err = Buf::default();
    let log = Log::new(
        Box::new(Buf::default()),
        crate::redact::Redactor::new([]),
        u64::MAX,
    )
    .with_err(Box::new(err.clone()));
    log.fault(text);
    err.text()
}

#[test]
#[ignore = "test-first"]
fn faults_holds_the_three_new_public_lines() {
    // FR-037: membership, never a count
    for line in [
        "vault unavailable",
        "step not allowed",
        "main not protected",
    ] {
        assert!(crate::log::FAULTS.contains(&line), "{line}");
        assert_eq!(fault_text(line), format!("[runner] {line}\n"), "{line}");
    }
}

#[test]
#[ignore = "test-first"]
fn the_new_fault_lines_are_closed_a_near_miss_prints_nothing() {
    for near in [
        "vault unavailable: no match",
        "vault unavailable key",
        "Vault unavailable",
        "vault unavailable ",
        "step not allowed: claim",
        "step not allowed.",
        "main not protected\n",
        "main not protected (o/r)",
        "schedule token not configured",
    ] {
        assert_eq!(fault_text(near), "", "{near:?}");
    }
}
