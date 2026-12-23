---
name: codery-ops
description: Operate and troubleshoot the netcup Codery VPS (rancidgrandmas.online). REV3 Dockhand-era playbook (codery-ci DISABLED). Use when the user reports the server/codery/tailnet/vhost being down, asks for a health check, deploy, or service change, or after any reboot/maintenance.
---

# Codery VPS operations (REV3 — Dockhand era)

## Constants (verified 2026-12-02)

- Public SSH (works even when Tailscale is dead): `ssh -o BatchMode=yes root@202.61.247.50`
- Tailnet: `100.89.78.41` (`netcup` in iSH ~/.ssh/config — MagicDNS does NOT reach iSH). Cloudflare wildcard `*.rancidgrandmas.online` → tailnet IP.
- The repo IS the playbook: `github.com/CoderyOSS/Codery` (public). Read `RUNBOOK.md` (procedures) + `AGENTS.md` (contract/rules) before acting. Clone: `git clone --depth 50 https://github.com/CoderyOSS/Codery /var/minis/workspace/Codery`. Server mirror: `/opt/codery/projects/Codery`.
- SSH paths: paseo `ssh -J root@202.61.247.50 -p 2222 paseo@100.89.78.41` (agent host); apps `ssh -p 3333 gem@100.89.78.41` (operator terminal, mosh via :61000/udp); paseo→apps `ssh gem@apps` (codery-net alias). The old `:2022` apps mapping is GONE.
- **paseo :2222 sshd is an IN-CONTAINER STOPGAP (2026-12-17)**: the paseo image ships NO sshd and its entrypoint never starts one (compose port map + authorized_keys were orphaned; host_keys volume was empty). Fix installed: openssh-server via apt inside the running container, config `/etc/ssh/sshd_config.d/paseo.conf` (Port 2023, pubkey-only, AuthorizedKeysFile /run/secrets/authorized_keys, no root login), ED25519 host key generated INTO the `codery-paseo-ssh-host-keys` volume (persists across recreates — clients see a stable key), logging to /var/log/sshd.log. **After any paseo container restart/recreate re-run**: `docker exec -d paseo /usr/sbin/sshd -E /var/log/sshd.log`. Proper fix (openssh-server in images/paseo + entrypoint hook) is a repo task for the coding agent. iSH access = jump via host (`-J root@202.61.247.50`); stale pre-sandbox known_hosts line for [100.89.78.41]:2222 was removed from iSH 2026-12-17.
- SSH host keys persist via `codery-paseo-ssh-host-keys` / `codery-apps-ssh-host-keys` volumes. apps ED25519 `SHA256:fUkbFiJO/KgR4tPxOYaIwyekn4X3T1mgaATSBGVzEuI` (verified 2026-11-13; re-verify after any volume loss, not after recreates).
- iSH extras: mongo tunnel `/root/mongo-keeper.sh` (`mongo-tunnel start|stop|status`; -L 127.0.0.1:27017 via :3333 gem@; autostart profile.d). REMI mongo publishes host loopback :27017.

## REV3 layout (what exists now)

Three layers — never cross them (management/routing→core, dev-facing→tools, apps→project stacks):
- **core**: dockhand (127.0.0.1:23000, management plane, host-side compose ONLY), zoraxy (tailnet IP :443/:80, mgmt :8000, wildcard TLS via Cloudflare DNS-01, proxies by container name on `codery-net`), tailscale (systemd, NOT supervisor), host layer.
- **tools** = devtools stack (`/opt/codery/stacks/devtools/`): paseo, apps, openhands always on; playwright/opendesign/dbgate/gate/ntfy opt-in via `COMPOSE_PROFILES` in stack `.env`. `gate` publishes 127.0.0.1:23080; opendesign 127.0.0.1:7456; openhands 127.0.0.1:8100; ntfy behind proxy. **openhands joined the stack 2026-12-23** (moved from `/opt/codery/projects/openhands` — that compose is SUPERSEDED/rollback-only, container_name collides): pinned `agent-canvas:1.58.0` + `pull_policy: never` + **`pids_limit: 40000`** (default is 19,129 = 15% × kernel.threads-max via systemd DefaultTasksMax; 4-way agent concurrency breached it → "can't start new thread") + RO github-auth/PEM mounts + `GIT_CONFIG_SYSTEM`/`GITHUB_APP_ID` env + PATH prepend; secrets via `stacks/devtools/openhands.env` (Dockhand mounts stacks/, NOT data/); state volume `codery-openhands-data` external; PEM readable by uid 10001 via host ACL `u:10001:r--` on `/opt/codery/github-app.pem`. `apply-openhands-stopgap.sh` is mode-aware (durable = verify-only). Repo twin at `projects/Codery/stacks/tools/devtools/compose.yml` — reconciled to runtime 2026-12-23 (runtime wins; hermes stripped from the record).
- **projects**: one Dockhand stack per repo in `/opt/codery/projects/<name>/` (compose at repo root; paseo sees it at `/workspace`, apps at `/home/gem/projects`). `/root/projects/` is a legacy mirror — prefer /opt/codery/projects.
- **codery-ci is DISABLED (revert path only)**: supervisor programs `codery-ci`, `codery-ci-mcp`, `caddy` stopped + autostart=false; state in `/opt/codery/state/`. NEVER use codery-ci (recreate/deploy/diagnose/preflight) as a repair tool — Dockhand/Zoraxy replaced it. Only touch it as full-revert break-glass.
- Old names gone: `codery-apps-blue`, `codery-sandbox-green`, `:2022` sandbox, MCP `:4040/sse`. Replacement MCP: `dockhand.*` tools inside paseo (`dockhand_list_stacks`, `stack_ps`, `stack_logs`, `POST /api/stacks/<name>/deploy`).

## Triage — always start here

```bash
ssh -o BatchMode=yes root@202.61.247.50 /usr/local/bin/codery-triage
```

The script is STALE relative to REV3: it still probes retired names (`codery-apps-blue`, `codery-sandbox-green`) and disabled supervisor units. Interpret `problems[]` against the KNOWN-BENIGN list:

- `codery-apps-blue` / `codery-sandbox-green` anything (not running, zero bindings, not on codery-net, upstream 0) → retired container names; real tools are `apps`/`paseo` in the devtools stack.
- supervisor `caddy=FATAL`, `codery-ci-daemon=STOPPED`, `tailscale=STOPPED`, `tailscale-up=STOPPED` → disabled-by-design legacy units (zoraxy replaced caddy; tailscaled runs via systemd).
- `ci_daemon_ui=0`, `sandbox_*` HTTP probes → same legacy noise.

**If ALL problems are known-benign → verdict is effectively OK** regardless of the DEGRADED label. Then verify what actually matters:

- `tailscale:` section online=True + `ip addr show tailscale0` has the IP
- `docker ps` — paseo/apps/dockhand/zoraxy Up (healthy); bindings match: paseo `127.0.0.1:6767`+`tailnet:2222`, apps `tailnet:3333`+`:61000/udp`, dockhand `127.0.0.1:23000`, zoraxy `tailnet:443/:80/:8000`
- `free -m` + disk % (grower: `/opt/codery/backups/`); OOM counter before big builds
- vhost spot-check: `curl -sk -o /dev/null -w '%{http_code}' --resolve dockhand.rancidgrandmas.online:443:100.89.78.41 https://dockhand.rancidgrandmas.online/` (307 = dockhand alive behind login; 401 = auth-gated vhost = healthy; 404 on bare :80 = normal)

Real failures and fixes:
- **tailscale down** (`unit_active:False` or `/run/tailscale.ip` missing): `systemctl enable --now tailscaled && supervisorctl start dns-update` (dns-update EXITED is healthy after it writes the IP file).
- **Actual tool container down / crash-loop** → Dockhand (`dockhand.*` MCP or UI): `stack_ps` → `stack_logs` (tail 100) → restart/redeploy that stack. One change at a time; if three fixes fail, question the diagnosis.
- **Tool container lost bindings/codery-net** → redeploy the devtools stack via Dockhand (restart alone may not heal; verify bindings after).
- **Zoraxy vhost 502** → upstream container running? proxy-host target matches container name on codery-net (renames break routes — alias must move with the name).
- **Zoraxy state lost** (vhosts/certs gone) → `/opt/codery/stacks/zoraxy/bootstrap-state.sh` (restores admin, ACME, wildcard cert, vhost list).
- **Dockhand unreachable** → it binds loopback only; tunnel: `ssh -L 23000:127.0.0.1:23000 root@202.61.247.50` → localhost:23000.
- **Dockhand deploy fails "env file … not found"** → compose env_file path not visible to dockhand container (only stacks/ + projects/ mounted); inline values or mount it.
- **REMI frontend down** → Dockhand stack deploy; if astro crash-loops "Another astro dev server", delete `frontend/.astro/dev.json` (stale PID) and redeploy.

## Deploy / change rules (Dockhand era)

- Stack change: edit compose in BOTH the repo copy and `/opt/codery/stacks/<name>/compose.yml` (never diverge) → Dockhand **Deploy**. Config-hash based: unchanged services don't recreate.
- **Never recreate paseo from within paseo**; recreate only with agent sessions idle.
- **Never deploy dockhand via Dockhand itself** — host-side only: `docker compose -f /opt/codery/stacks/dockhand/compose.yml --env-file /opt/codery/stacks/dockhand/.env up -d`.
- `codery-dockhand-data` volume never renamed (holds every `dh_` token).
- Apps image update: `docker build -t codery-apps:$(date +%Y%m%d) /opt/codery/projects/Codery/images/apps` → run `/opt/codery/projects/Codery/host/scripts/nix-store-sync.sh codery-apps:<tag> codery-apps-nix` **MANDATORY before** pointing APPS_IMAGE at the tag → Deploy → verify `ssh gem@apps 'echo $PATH'` has nix profile dirs. Skipping the sync = bare-sshd-PATH failure class (2026-11-12 incident). Images build locally on host; no GHCR pipeline (removed 2026-11-12).
- Install a dev tool: `ssh gem@apps tooladd <nixpkgs-pkg>` — or in `~/projects/Codery/images/apps-v2`: `devbox add <pkg> && devbox install` (`install` refreshes the live profile; commit devbox.json+devbox.lock).
- Update Codery: `git pull` repo → review diff → update stacks one at a time via Deploy; paseo LAST. Apps home dotfiles live in the image (home-manager gen must exist in the nix volume after image deploys — the sync script handles this).
- Route changes (Zoraxy vhosts) are OPERATOR actions — request them from Rob, never edit routing yourself.

## Non-negotiables (AGENTS.md contract)

- Secrets live in `/opt/codery/.env` (0600). NEVER read/print it — check with `test -f`. Same for `/run/secrets/*` (GitHub App PEM), `~/.ssh/*`, `/opt/codery/ssh/agent-to-apps`, `auth.json`, any `*.pem`/`*.key`.
- Project secrets stay in the project repo — never move into `/opt/codery/.env`.
- paseo agents never run `opencode` as root (root-owned state breaks every later session).
- Every browser/agent-reachable service joins external `codery-net`; Zoraxy proxies by container name — no host port publishes for HTTP.
- Repo = record, `/opt/codery/stacks/` = runtime truth. Keep repo pushes on `CoderyOSS/Codery` only; instance-specific stuff goes in a private overlay, not the public repo.

## Maintenance & verify-after-fix

- Backup: **BROKEN as of 2026-12-21** — `/usr/local/bin/codery-backup.sh` is MISSING (only `codery-ci` + `codery-triage` remain in /usr/local/bin) and no cron backup jobs exist; backups are NOT running. Rob to restore or reimplement. Historical: `sudo /usr/local/bin/codery-backup.sh` → `/opt/codery/backups/` (weekly; restore spot-check monthly). Weekly `docker system df`; prune build cache/dangling images only after checking Dockhand pinned digests.
- Verify after any fix: codery-triage (known-benign-filtered) → `docker ps` bindings → vhost curl spot-check → `ssh -p 3333 gem@100.89.78.41` and `ssh -p 2222 paseo@100.89.78.41` logins.
- Kernel reboot: 6.12.117 installed but NOT running (pending Rob's convenience — bundles docker fixes; a reboot also re-runs boot restore).
- Instance extras: `carta` stack exists at `/opt/codery/stacks/carta/` (not in public repo — instance-specific). **openhands** (replaced retired hermes; **in the devtools stack since 2026-12-23** — see tools roster line above; secrets `stacks/devtools/openhands.env`, handoff `/projects/.github-auth-HANDOFF.md`, GitHub App tokens minted per-op — NO PAT anywhere), pinned `ghcr.io/openhands/agent-canvas:<tag>` (OSS product renamed "Agent Canvas"; single container, no docker.sock), loopback `127.0.0.1:8100`, state volume `codery-openhands-data` external; projects tree carries `u:10001:rwX` + default ACLs (re-apply after restores). **GitHub push for OH (2026-12-23 STOPGAP)**: shared github-auth kit docker-cp'd into the RUNNING container — `/opt/github-auth`, PEM `/run/secrets/github-app.pem` (0440 root:10001), `/etc/gitconfig` = kit `gitconfig-openhands` (safe.directory `/projects/*`, identity `Codery Bot (openhands)`), PATH wrappers in `/usr/local/bin`; NO PAT anywhere — GitHub App 3214221 mints ~1h installation tokens (verified end-to-end incl. a real push). **EPHEMERAL — lost on recreate; re-apply with `bash /opt/codery/data/github-auth/apply-openhands-stopgap.sh`** (idempotent, no restart). Durable = compose volumes `/opt/codery/data/github-auth:/opt/github-auth:ro` + PEM :ro + GIT_CONFIG_SYSTEM/GITHUB_APP_ID/PEM env (handoff minis://workspace/openhands-github-auth-20261223.md). Kit lessons: env file now uses `export` (latent bug — hermes was masked by compose env); NEVER `cat >` onto a symlink path (wrapper install wrote through `/usr/local/bin/github-app-token` and clobbered the real script → infinite exec loop, 100% CPU spin that mimics fork starvation). Per-container pids cap = **19,129** (= 15% × kernel.threads-max 127,531, docker default; Dockhand unaffected — separate cgroup); OH self-limits to max-2 heavy children after pthread_create failures at 4-way concurrency. hermes retired 2026-12-21: containers removed, data/image/compose kept under `/opt/codery/{projects,data}/hermes` for rollback (its SE receiver :8787 is gone with it). **containerd root migrated to vdb 2026-12-21** (`/etc/containerd/config.toml` root=`/mnt/codery-docker/containerd`): the 12-17 docker data-root move missed the containerd image/snapshot store, which stayed at the default `/var/lib/containerd` on the OS disk (85G); stale pre-move `/var/lib/docker` (41G) deleted same day → root 85%→43%, vdb ~31%. Boot order: tailscale → docker → stacks; sysctl `ip_nonlocal_bind=1` lets tailnet binds precede tailscale0.

## Recurring watch (optional)

iOS Shortcuts automation (runs with Minis closed): `ssh root@202.61.247.50 /usr/local/bin/codery-triage --json` every 15–30 min; alert only when `problems[]` contains something OUTSIDE the known-benign list above (retired-name probes / disabled supervisor units), `tailscale.online != true`, or disk > 85%.
In-app alternative: `minis-scheduled create --label codery-probe --interval 30m --command "ssh -o BatchMode=yes root@202.61.247.50 /usr/local/bin/codery-triage --json" --prompt "Filter known-benign problems per codery-ops skill; alert+fix only real issues, else reply ok."`
