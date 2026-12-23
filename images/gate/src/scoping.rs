//! Per-project agent scoping (item 002): the owner mandate that each
//! project's credential is limited to its own repos. An agent token with
//! at least one `agent_grants` row is *scoped* — its pushes are denied for
//! every repo except its granted ones, before classification, policy, or
//! approval can forward anything. Agents without rows are unscoped and
//! keep the pre-002 machine-wide behavior (back-compat).

use crate::state::State;

/// Whether a push by `agent` on `repo` must be denied for scoping: true
/// iff the agent is scoped (has at least one grant row) and `repo` is not
/// among its granted repos. A state error fails closed (deny) — an
/// unreadable scope table must never widen access.
pub fn scope_denies(state: &State, agent: &str, repo: &str) -> bool {
    match state.agent_grants_for(agent) {
        Ok(rows) => !rows.is_empty() && !rows.iter().any(|granted| granted == repo),
        Err(_) => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unscoped_agent_is_never_denied() {
        let s = State::open(":memory:").unwrap();
        assert!(!scope_denies(&s, "free-agent", "octo/hello"));
        assert!(!scope_denies(&s, "free-agent", "anything/else"));
    }

    #[test]
    fn scoped_agent_is_denied_outside_granted_repos() {
        let s = State::open(":memory:").unwrap();
        s.agent_grant_upsert("scoped", "octo/hello").unwrap();
        assert!(!scope_denies(&s, "scoped", "octo/hello"));
        assert!(scope_denies(&s, "scoped", "octo/other"));
        assert!(scope_denies(&s, "scoped", "acme/api"));
    }

    #[test]
    fn scoping_is_per_agent() {
        let s = State::open(":memory:").unwrap();
        s.agent_grant_upsert("scoped", "octo/hello").unwrap();
        assert!(
            !scope_denies(&s, "other-agent", "octo/other"),
            "a different agent without rows is unscoped"
        );
    }

    #[test]
    fn revoking_the_only_grant_unscopes_the_agent() {
        let s = State::open(":memory:").unwrap();
        s.agent_grant_upsert("scoped", "octo/hello").unwrap();
        assert!(s.agent_grant_delete("scoped", "octo/hello").unwrap());
        assert!(
            !scope_denies(&s, "scoped", "octo/other"),
            "no rows left ⇒ unscoped (the fail-open-to-unscoped direction is \
             the registry's job to catch, not the scope table's)"
        );
    }

    #[test]
    fn grants_are_idempotent_and_listed_ordered() {
        let s = State::open(":memory:").unwrap();
        s.agent_grant_upsert("scoped", "octo/zebra").unwrap();
        s.agent_grant_upsert("scoped", "octo/hello").unwrap();
        s.agent_grant_upsert("scoped", "octo/hello").unwrap();
        assert_eq!(
            s.agent_grants_for("scoped").unwrap(),
            vec!["octo/hello".to_string(), "octo/zebra".to_string()]
        );
    }
}
