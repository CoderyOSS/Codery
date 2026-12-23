-- v2 (item 002): per-project agent scoping. Rows bind an agent-token name
-- to a repo it may push; an agent with at least one row is "scoped" and
-- every other repo is denied at the gate before policy or approval can
-- forward anything. Agents without rows keep the machine-wide behavior
-- (back-compat with pre-002 tokens).
CREATE TABLE IF NOT EXISTS agent_grants (
    agent TEXT NOT NULL,
    repo TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (agent, repo)
);
