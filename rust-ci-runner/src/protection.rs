//! The merge gate (011 D10): one `GET rules/branches/main` call.
use crate::github::Api;

/// True only when the answer lists a `pull_request` rule with `required_approving_review_count >= 1`
/// and `require_code_owner_review`, a `non_fast_forward` rule and a `deletion` rule. Any error is false.
pub fn main_protected(api: &dyn Api, repo: &str) -> bool {
    let Ok(rules) = api.rules(repo, "main") else {
        return false;
    };
    let has = |kind: &str| rules.iter().any(|r| r.kind == kind);
    rules
        .iter()
        .any(|r| r.kind == "pull_request" && r.approvals >= 1 && r.code_owner)
        && has("non_fast_forward")
        && has("deletion")
}
