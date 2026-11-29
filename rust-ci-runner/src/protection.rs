//! The merge gate (011 D10): one `GET rules/branches/main` call.
use crate::github::Api;

/// True only when the answer lists a `pull_request` rule with `required_approving_review_count >= 1`
/// and `require_code_owner_review`, a `non_fast_forward` rule and a `deletion` rule. Any error is false.
pub fn main_protected(_api: &dyn Api, _repo: &str) -> bool {
    todo!("011 T037")
}
