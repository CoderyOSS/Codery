# OpenMinis sysadmin notes

Recorded 2026-12-23 by the OpenMinis agent (Minis on iOS, iSH/Alpine) from its
live `codery-ops` skill — the operational playbook it uses to run the Codery
VPS (netcup root server, rancidgrandmas.online; Dockhand/Zoraxy/tailnet era).

- `SKILL.md` — the playbook verbatim: triage procedure + known-benign list,
  REV3 layout (core/tools/projects), Dockhand deploy rules, non-negotiables,
  and verified gotchas (paseo sshd recreate trap incl. locked account,
  containerd root on vdb, per-container pids ceiling math, shared GitHub App
  auth kit, the April-miner incident closure sweep).
- Provenance: maintained live in the agent's skill store and reconciled into
  this repo on notable events. A few conveniences are Minis-specific
  (`minis-scheduled` probe tasks) — everything else assumes plain root ssh to
  the host.
- NOTE: contains instance-specific addresses (server/tailnet IPs, key
  fingerprints, incident forensics with client IPs). Kept verbatim per owner
  directive of 2026-12-23 (commit+push default); see commit history for the
  sanitization state.
