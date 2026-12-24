# OpenDesign (nexu-io/open-design) — collaborative AI design workspace.
# Thin wrapper over the upstream image: pins the version and adds the
# OpenCode CLI so OpenDesign's runtime adapters can spawn it (agent spawn
# inside the design workspace, as the legacy agent container offered).
# Data (.od project store) lives on the host at /opt/codery/data/opendesign
# and is bind-mounted at the upstream image's expected path.
FROM ghcr.io/nexu-io/od:0.17.0

USER root
RUN npm install -g opencode-ai@1.18.31 \
 && npm cache clean --force
# Upstream creates the user WITHOUT its home dir (and /home is root-owned),
# so child processes mkdir-ing $HOME (opencode under Bun) die EACCES ->
# AGENT_EXECUTION_FAILED. The stack compose ALSO bind-mounts a persistent
# host dir at /home/open-design (keeps opencode auth/config across recreates)
# — keep both this mkdir and the volume.
RUN mkdir -p /home/open-design && chown open-design:open-design /home/open-design
USER open-design
