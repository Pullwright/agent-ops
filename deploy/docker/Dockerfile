# syntax=docker/dockerfile:1
#
# The agent-ops node image: the whole pipeline toolchain, plus this repository
# at /app. One image serves every role a node plays — the scheduler runs
# supercronic against deploy/docker/crontab, the dashboard runs
# scripts/serve-dashboard.sh — because they are the same code reading the same
# state, and two images would be two things to keep in step.
#
# Build (from the repository root):
#   docker build -f deploy/docker/Dockerfile -t agent-ops .
#
# The image is built from the repository at CI time, so /app *is* the deployed
# version of agent-ops: a node updates by pulling a new image, never by pulling
# a git branch. Nothing here is host-specific and nothing is secret — tokens
# and Claude credentials arrive at run time (see entrypoint.sh).
#
# The base image and the OS packages installed from it below (jq, curl,
# python3, perl, git, ...) are left floating on Ubuntu's own apt repository
# rather than pinned to a digest: CI rebuilds this image on every merge, so a
# security update lands within a cycle rather than sitting stale behind a pin
# someone has to remember to bump, and the OS layer carries none of
# supercronic/shellcheck's risk (a binary with no package-manager-provided
# integrity check). `claude-code` below is pinned instead, since a bad
# release there reaches every subsequently-built node with no local fallback.
FROM ubuntu:24.04

# TARGETARCH is one of buildx's predefined build args (amd64, arm64, ...) for
# whichever platform in --platform is currently building; it must be declared
# with ARG in the stage that reads it, predefined or not. The supercronic
# download below is the only place this image cares which architecture that
# is — everything else here (apt packages, NodeSource, the GitHub CLI repo)
# already resolves per-architecture on its own.
ARG TARGETARCH

# The node major deliberately matches the laptop's, so a cycle that works
# there works here. Supercronic is pinned to a release and verified against
# its SHA-1, one pin per architecture: it is the one binary not coming from a
# signed apt repository.
ARG NODE_MAJOR=26
ARG SUPERCRONIC_VERSION=v0.2.51
ARG SUPERCRONIC_SHA1SUM_AMD64=1692066e350a88ff4d7d6474fe3c7a6c41ec5e89
ARG SUPERCRONIC_SHA1SUM_ARM64=9d4c2000493215a1898502b2fc2dada3e8ea8c7a
# shellcheck, pinned to the same release .github/workflows/shellcheck.yml
# installs on the CI runner, so a cycle running scripts/lint-shell.sh inside
# this image sees exactly what CI will see. The amd64 checksum is
# byte-identical to that workflow's; CI only ever runs on amd64, so the arm64
# checksum is this image's own pin of the same release.
ARG SHELLCHECK_VERSION=v0.11.0
ARG SHELLCHECK_SHA256_AMD64=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198
ARG SHELLCHECK_SHA256_ARM64=12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588
# Pinned, like supercronic/shellcheck above: it is the dependency with the
# deepest reach on a node (the same tool/token access the pipeline itself
# has), so a bad release must not reach every subsequently-built node with no
# local pin to fall back to. Bump deliberately, in its own PR.
ARG CLAUDE_CODE_VERSION=2.1.322
# Grok Build (issue #2134), pinned under the same policy and for the same
# reason: docs/reviews/2026-10-06-grok-build-evaluation.md evaluated 1.0.46,
# the npm `latest` dist-tag on 2026-10-06.
ARG GROK_BUILD_VERSION=1.0.77
# The container user's ids. They matter because the state, workspace and
# Claude-config volumes outlive the container: mounting a host directory owned
# by a different uid is the classic way to make a persistent volume read-only
# by accident.
ARG PUID=1000
ARG PGID=1000
# The stage user's ids (requirement 45e): every model stage runs as this
# second user, which shares the workspaces and the Claude configuration with
# `agent` through its group and nothing else.
ARG STAGE_UID=1001
ARG STAGE_GID=1001

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    TZ=Etc/UTC

# The pipelines' hard requirements (bash, git, jq, curl, python3, perl,
# coreutils, and rsync for scripts/state-sync.sh) plus the small comforts an
# operator needs when they exec into a node to work out what went wrong.
# util-linux is already in the base image and carries `flock`, which the
# dashboard heartbeat relies on. xz-utils unpacks the shellcheck release
# tarball below; nothing else here needs it. openssl is lib/approver-token.sh's
# (agent-ops#407) — RS256-signing the Pullwright Approver's App JWT — pulled in
# explicitly rather than trusted to arrive transitively via libssl3, since a
# missing binary there would only surface as a mint failure at run time.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        coreutils \
        curl \
        git \
        gnupg \
        jq \
        less \
        openssl \
        perl \
        python3 \
        rsync \
        squid \
        sudo \
        tzdata \
        vim-tiny \
        xz-utils \
    && rm -rf /var/lib/apt/lists/*

# squid (installed above) is the egress-proxy service's fence (D24;
# deploy/docker/egress-proxy.conf) — same image, different entrypoint. Its
# config is parsed here so a typo fails the build, not a node: the conf
# references the merged allowlist at /tmp/egress-allowlist, so the parse
# check stages the shipped baked list there first, exactly as
# egress-proxy-start.sh will at run time. COPY of deploy/ happens later, so
# the check lives beside it below — see "egress fence config" after the
# /app COPY.

# gh from GitHub's own apt repository: the distro package is years behind, and
# the pipelines use flags it does not have.
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && printf 'deb [arch=%s signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\n' \
        "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

# lib/review-gate.sh tells "this pull request has no required checks" apart
# from "gh could not answer" by these two stderr diagnoses (cli/cli,
# pkg/cmd/pr/checks/checks.go). gh is installed unpinned above, so guard the
# dependency here: if a future gh rewords them, fail the image build rather
# than silently demoting every conflicting pull request to a node-level
# `unknown`. Keep these substrings in step with review_gate_required_checks.
RUN grep -qaF "no required checks reported on the" "$(command -v gh)" \
    && grep -qaF "no checks reported on the" "$(command -v gh)"

# The Docker CLI and the Compose v2 plugin, from Docker's own apt repository.
# One service uses them — `reconciler` (deploy/docker/compose.yaml), which
# applies a merged `compose.yaml` to this node the way watchtower applies a
# merged image — and it is the only container in the stack that is handed a
# Docker socket to point them at. The client only: this image runs no daemon
# and wants none.
#
# The size is real and is the price of the feature: ~78 MB installed — 46 MB
# of `docker-ce-cli` and 32 MB of `docker-compose-plugin`, read from this
# repository's own `Installed-Size` fields for the newest noble/stable
# packages on 2026-09-11, and a figure that moves with them — against an
# image already measured in gigabytes for Node and the Claude CLI. The
# alternative considered and rejected was a static `docker` binary plus the
# compose plugin binary fetched by hand: the same order of size, one more
# pair of pinned checksums to maintain, and no apt repository to deliver a
# security fix on the next CI rebuild. Left floating on Docker's repository
# for the same reason the base image's own packages are (see the FROM
# above): CI rebuilds on every merge, so a fix lands within a cycle.
#
# The `grep` first is not decoration. Docker's apt suite is the base image's
# release codename, and this line names it literally rather than deriving it,
# because deriving it inside a Dockerfile `RUN` means writing `$VERSION_CODENAME`
# where the *builder* expands variables before the shell ever sees them. So
# the assumption is asserted instead: move the FROM off noble and the build
# fails here, loudly, rather than quietly adding an apt source for the wrong
# release.
RUN grep -q '^VERSION_CODENAME=noble$' /etc/os-release \
    && install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable\n' \
        "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends docker-ce-cli docker-compose-plugin \
    && rm -rf /var/lib/apt/lists/*

# Node.js from NodeSource, for the `claude` CLI and for any target repo whose
# checks are npm-driven.
RUN curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
        | gpg --dearmor -o /usr/share/keyrings/nodesource.gpg \
    && printf 'deb [signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_%s.x nodistro main\n' \
        "$NODE_MAJOR" > /etc/apt/sources.list.d/nodesource.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* \
    && npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force

# Grok Build (issue #2134, D28/D14 — one image, every substrate in it), in
# the same root-run block that installs Claude Code, before ENV HOME, pinned
# the same way: an installation-time pin against a dependency with the same
# reach as the pipeline itself, bumped deliberately in its own PR.
#
# The npm package's own `postinstall` copies its 171 MB native binary a
# second time into `$GROK_HOME/bin` (default `~/.grok/bin`) and writes
# `$GROK_HOME/config.toml` — run as root here, that would leave a root-owned
# `/home/agent/.grok` that `agent` cannot write, breaking every later
# credential and session write. That copy is never used at run time (the
# `grok` command itself resolves through the npm-installed binary, not
# through $GROK_HOME), so GROK_HOME is pointed at a scratch directory for
# this install and removed in the same layer — the recipe
# docs/reviews/2026-10-06-grok-build-evaluation.md §1 verified adds 211 MB
# and nothing under any home directory.
#
# The root-owned policy file narrows what a checkout's own folder trust can
# make Grok run at start-up (requirement 4k's Grok counterpart; see
# lib/stage-run.sh's own `stage_project_settings_refusal` for the two vectors
# this cannot pin and must refuse at launch instead):
#   allow_managed_hooks_only   skips every hook outside managed policy —
#                              `.grok/hooks/*.json` and `.claude/settings.json`
#                              hooks alike, which Grok also reads under its
#                              own Claude-compatibility layer.
#   allowed_mcp_servers = []   blocks every MCP server a checkout configures,
#                              `.grok/config.toml` and `.mcp.json` alike.
#   session.load_envrc = false stops Grok running a checkout's own `.envrc`
#                              through bash at start-up.
# No configuration layer below this file can release any of the three.
RUN GROK_HOME=/tmp/grok-install npm install -g "@xai-official/grok@${GROK_BUILD_VERSION}" \
    && rm -rf /tmp/grok-install \
    && npm cache clean --force \
    && mkdir -p /etc/grok \
    && printf '%s\n' \
         'allow_managed_hooks_only = true' \
         'allowed_mcp_servers = []' \
         '[session]' \
         'load_envrc = false' \
         > /etc/grok/requirements.toml \
    && chown root:root /etc/grok/requirements.toml \
    && chmod 0644 /etc/grok/requirements.toml \
    && grep -qxF 'allow_managed_hooks_only = true' /etc/grok/requirements.toml \
    && grep -qxF 'allowed_mcp_servers = []' /etc/grok/requirements.toml \
    && grep -qxF 'load_envrc = false' /etc/grok/requirements.toml

# supercronic: a cron implementation that runs as pid 1 in a container without
# a system cron daemon, logs to stdout, and needs no root. The crontab it runs
# is deploy/docker/crontab. The release asset name and its pinned checksum
# both key off TARGETARCH, so an arm64 build verifies the arm64 binary against
# the arm64 pin rather than failing a checksum mismatch against the amd64 one.
RUN case "$TARGETARCH" in \
        amd64) supercronic_sha1sum="$SUPERCRONIC_SHA1SUM_AMD64" ;; \
        arm64) supercronic_sha1sum="$SUPERCRONIC_SHA1SUM_ARM64" ;; \
        *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /usr/local/bin/supercronic \
        "https://github.com/aptible/supercronic/releases/download/${SUPERCRONIC_VERSION}/supercronic-linux-${TARGETARCH}" \
    && echo "${supercronic_sha1sum}  /usr/local/bin/supercronic" | sha1sum -c - \
    && chmod +x /usr/local/bin/supercronic

# shellcheck: an Implementer working inside this image needs to run
# scripts/lint-shell.sh — the gate its own pull request is judged by — before
# pushing, and cannot without a shellcheck on PATH. Release asset name and
# checksum key off TARGETARCH, the same pattern as supercronic above.
RUN case "$TARGETARCH" in \
        amd64) shellcheck_sha256="$SHELLCHECK_SHA256_AMD64"; shellcheck_arch=x86_64 ;; \
        arm64) shellcheck_sha256="$SHELLCHECK_SHA256_ARM64"; shellcheck_arch=aarch64 ;; \
        *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o /tmp/shellcheck.tar.xz \
        "https://github.com/koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.linux.${shellcheck_arch}.tar.xz" \
    && echo "${shellcheck_sha256}  /tmp/shellcheck.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/shellcheck.tar.xz -C /tmp \
    && install -m 0755 "/tmp/shellcheck-${SHELLCHECK_VERSION}/shellcheck" /usr/local/bin/shellcheck \
    && rm -rf /tmp/shellcheck.tar.xz "/tmp/shellcheck-${SHELLCHECK_VERSION}"

# A non-root user with a real home, because config.json's paths are ~-relative
# and Claude's credentials live under it. ubuntu:24.04 ships a stock `ubuntu`
# user already holding uid/gid 1000, so it goes first.
#
# HOME is set only after this point, and the home directory is chowned
# unconditionally: the root-run steps above must not be tempted to write into
# it (an npm cache built as root leaves a directory `agent` cannot write, and
# ~/.claude then cannot be created at all — a failure that shows up only at
# run time, as a container that starts and can never authenticate).
#
# The second user, `stage`, is what every model stage runs as (requirement
# 45e; deploy/docker/stage-exec.sh). `agent` is a member of its group, which
# is how the two share a workspace and the Claude configuration, and
# `/home/agent` is 0711 so that `stage` can reach those two by path without
# being able to list, or read, anything else `agent` keeps at home.
RUN userdel -r ubuntu 2>/dev/null || true \
    && groupdel ubuntu 2>/dev/null || true \
    && groupadd -g "$PGID" agent \
    && useradd -m -u "$PUID" -g "$PGID" -s /bin/bash agent \
    && groupadd -g "$STAGE_GID" stage \
    && useradd -m -u "$STAGE_UID" -g "$STAGE_GID" -s /bin/bash stage \
    && usermod -a -G stage agent \
    && chown -R "$PUID:$PGID" /home/agent \
    && chmod 0711 /home/agent

ENV HOME=/home/agent

# Claude Code keeps two things: a config *directory* (`~/.claude` by default —
# credentials, settings, projects, sessions) and a global config *file*, which
# by default is `~/.claude.json`, a sibling of that directory rather than a
# member of it. Only the directory is a volume, so the file lived in the
# container's writable layer and every watchtower roll destroyed it. Each new
# container then greeted every `claude` invocation with "Claude configuration
# file not found at: /home/agent/.claude.json" on stderr and rebuilt the file
# from nothing, over and over.
#
# `CLAUDE_CONFIG_DIR` moves the file inside the directory, which is already the
# `claude-config` volume, so it now survives a roll like everything else there.
# Pointing it at the default directory makes this a no-op for every other path:
# credentials, settings.json, projects/ and sessions/ resolve exactly where
# they already do. `.claude.json` is the only thing that moves, and it had no
# state worth migrating — it was being discarded on every roll anyway.
#
# Set in the image, not in each node's compose `environment:`, so watchtower
# delivers it with no `docker compose up -d` anywhere — a manual `up -d` kills
# a cycle in flight, which is a silly price for a stderr line.
#
# And set *here* rather than only defaulted in entrypoint.sh, because the two
# reach different processes. `docker compose exec scheduler claude` — the
# once-per-node interactive login — starts a process from the image's
# environment and never runs the entrypoint. With the default alone, that login
# would write its config to the ephemeral `~/.claude.json` while the cron
# cycles read the volume: an operator who authenticated successfully would
# watch the node fail to authenticate. The entrypoint keeps its default anyway,
# for any context that overrides the environment wholesale.
#
# One caveat, recorded because it is the kind of thing that rots quietly:
# `CLAUDE_CONFIG_DIR` is honoured by the CLI (verified against 2.1.215, and it
# appears in the binary's environment-variable tables) but is not in the public
# settings documentation. If a future CLI drops it, the symptom is the return
# of that same warning — harmless, and the CI check below fails first.
ENV CLAUDE_CONFIG_DIR=/home/agent/.claude

# Where Grok Build keeps its own sessions, logs, seeded config.toml and —
# once a device-code login completes (issue #2139) — the session in
# `auth.json`, which refreshes itself and cannot be regenerated from the
# image, same reasoning as CLAUDE_CONFIG_DIR above. The default `~/.grok`
# would otherwise sit inside `agent`'s home directory, which `chmod 0711`
# above keeps the stage user from listing, so this names a path of its own
# instead — mounted as the `grok-config` volume (deploy/docker/compose.yaml),
# mirroring `claude-config`.
ENV GROK_HOME=/home/agent/.grok-run

COPY --chown=agent:agent . /app

# The mount points for the persistent volumes, created here and owned by
# `agent`. This is not tidiness: Docker seeds a new named volume from whatever
# is at its mount point in the image, ownership included, and creates the
# directory as root when there is nothing there. Without these lines the very
# first `docker compose up` gives the container four root-owned volumes it
# cannot write, and every service restart-loops on its first mkdir.
#
# The Claude and Grok Build configuration mount points are the two exceptions
# to "owned by `agent`": both are group `stage` and setgid, because their own
# CLIs only ever run as the stage user (deploy/docker/claude-shim.sh,
# deploy/docker/grok-shim.sh) while the entrypoint, as `agent`, still seeds
# Claude's settings (and, on the Grok side, config.toml). A claude-config
# volume created before this line existed is brought to the same shape by the
# entrypoint; grok-config carries no such older-image lineage, since this is
# the first image to mount it as a volume at all.
#
# `.grok-run` alone also carries the sticky bit (3770, issue #2351): once
# #2139 put it on a volume that outlives the container, the stage user's
# write permission on the directory was enough, on its own, to unlink the
# `agent`-owned config.toml the entrypoint seeds and leave a replacement in
# its place — persisting across every later start, since the entrypoint seeds
# only when the file is absent. The sticky bit keeps a non-owner from
# unlinking or renaming a file it does not own, while leaving the stage user
# free to create and remove its own files there (its sessions, its prompt
# file) exactly as before. `.claude` needs no such change: its own
# user-level settings.json is already vetted per run (requirement 4k) with
# no sticky bit alongside it, and changing that is a separate judgement.
#
# `state_dir`/`workspace_root` are read out of the `config.json` just copied
# in above, rather than written here as literals: this installation's
# `config.json` names `~/.local/state/poetic-agents`/
# `~/.cache/poetic-agents/workspaces`, but the two are otherwise independent —
# an installation whose own `config.json` names different paths gets them
# pre-created and owned correctly by the same ordinary image build, with no
# build ARG and no edit to this file. `~` is expanded against `$HOME` by hand,
# the same substitution every script that reads these two keys applies,
# since `jq -r` does not expand paths — written with `case`/`#`, not bash's
# `${var/pattern/replacement}`, because a Dockerfile `RUN` executes under the
# image's default shell (`/bin/sh`, dash on this base image), not bash. A
# missing or non-string key reads back as the literal string "null" from
# `jq -r`, so both are rejected outright (the build fails loudly) rather than
# silently mkdir'ing a `/null` tree while the real mount points go
# un-created — the same strictness `render-crontab.sh` already applies to
# `state_dir` for the same reason. The final `chown` covers `$state_dir` and
# `$workspace_root` explicitly, not just `/home/agent`: either key can name a
# path outside it (this installation's own values do not, but the schema
# allows any non-empty string), and a fresh named volume seeds root-owned
# from whatever the image left un-chowned at its mount point, which is
# exactly the restart-loop this whole block exists to prevent.
RUN state_dir="$(jq -r '.state_dir' /app/config.json)" \
    && workspace_root="$(jq -r '.workspace_root' /app/config.json)" \
    && if [ -z "$state_dir" ] || [ "$state_dir" = "null" ]; then \
         echo "config.json's state_dir is missing or not a string" >&2; exit 1; \
       fi \
    && if [ -z "$workspace_root" ] || [ "$workspace_root" = "null" ]; then \
         echo "config.json's workspace_root is missing or not a string" >&2; exit 1; \
       fi \
    && case "$state_dir" in "~"*) state_dir="$HOME${state_dir#\~}" ;; esac \
    && case "$workspace_root" in "~"*) workspace_root="$HOME${workspace_root#\~}" ;; esac \
    && mkdir -p /home/agent/.claude \
                /home/agent/.grok-run \
                "$state_dir/cycles" \
                "$state_dir/reviews" \
                "$workspace_root" \
    && chown -R "$PUID:$PGID" /home/agent "$state_dir" "$workspace_root" \
    && chown "$PUID:$STAGE_GID" /home/agent/.claude /home/agent/.grok-run \
    && chmod 2770 /home/agent/.claude \
    && chmod 3770 /home/agent/.grok-run

# The `gh` transport shim (requirement 2.0e, agent-ops#1084): a symlink ahead
# of apt's own /usr/bin/gh on PATH, so every `gh` call this image ever makes —
# this repository's own scripts and a model-driven stage's bare `gh …` alike —
# resolves to it first. PW_GH_REAL_BIN names the binary it calls through to;
# it must never be the shim's own path, which is why this points at the
# apt-installed binary by its fixed location rather than by another PATH
# search. scripts/gh-shim.sh needs no build step of its own — it is plain
# bash — so this is a symlink to the copy already staged under /app, not a
# second copy to keep in step.
RUN ln -sf /app/scripts/gh-shim.sh /usr/local/bin/gh
ENV PW_GH_REAL_BIN=/usr/bin/gh

# The boundary between the Script and its stages (requirement 45e). Every
# piece is installed root-owned and outside /app, so neither user can change
# what the two sudoers rules let the other run:
#
#   /usr/local/bin/claude                    stands in front of the real CLI
#                                            on PATH, as the gh shim does, and
#                                            runs every `claude` as `stage`
#   /usr/local/bin/grok                      the same boundary, for Grok
#                                            Build (issue #2134)
#   /usr/local/libexec/agent-ops/stage-exec  what `agent` may run as `stage`
#   /usr/local/libexec/agent-ops/forge-token what `stage` may run as `agent`:
#                                            the authoring token, nothing else
#   /usr/local/libexec/agent-ops/forge-token-request
#                                            the stage side of that request
#   /usr/local/libexec/agent-ops/grok-subreaper
#                                            contains a killed Grok Build run
#                                            (issue #2134) — needs no
#                                            privilege of its own, installed
#                                            here anyway so a checkout cannot
#                                            change what the stage user runs
#   /etc/agent-ops/stage-gitconfig           the stage's global git config
#   /etc/sudoers.d/agent-ops                 the two rules
#
# `visudo -c` fails the build on a rule sudo would not parse, and the real
# CLI must be where the shim expects it, or every stage would fail at launch
# rather than here.
RUN install -d -o root -g root -m 0755 /usr/local/libexec/agent-ops /etc/agent-ops \
    && install -o root -g root -m 0755 /app/deploy/docker/stage-exec.sh /usr/local/libexec/agent-ops/stage-exec \
    && install -o root -g root -m 0755 /app/deploy/docker/forge-token.sh /usr/local/libexec/agent-ops/forge-token \
    && install -o root -g root -m 0755 /app/deploy/docker/forge-token-request.sh /usr/local/libexec/agent-ops/forge-token-request \
    && install -o root -g root -m 0755 /app/deploy/docker/grok-subreaper.py /usr/local/libexec/agent-ops/grok-subreaper \
    && install -o root -g root -m 0755 /app/deploy/docker/claude-shim.sh /usr/local/bin/claude \
    && install -o root -g root -m 0755 /app/deploy/docker/grok-shim.sh /usr/local/bin/grok \
    && install -o root -g root -m 0644 /app/deploy/docker/stage-gitconfig /etc/agent-ops/stage-gitconfig \
    && install -o root -g root -m 0440 /app/deploy/docker/sudoers-agent-ops /etc/sudoers.d/agent-ops \
    && visudo -c -q \
    && test -x /usr/bin/claude \
    && test -x /usr/bin/grok

# The egress fence config (D24), parsed at build so a typo fails here, not on
# a node. The conf reads its allowlist from /tmp/egress-allowlist, so stage
# the baked list there exactly as egress-proxy-start.sh does at run time —
# and require the baked list non-empty, because a fence that would refuse
# everything is a config error, not a policy. Deliberately shaped like the
# `gh` diagnosis guard above: the guard must be seen to bite (a deleted
# domain or a misspelled directive must fail this step) or it guards nothing.
RUN grep -vE '^[[:space:]]*(#|$)' /app/deploy/docker/egress-allowlist.txt > /tmp/egress-allowlist \
    && test -s /tmp/egress-allowlist \
    && squid -k parse -f /app/deploy/docker/egress-proxy.conf \
    && rm -f /tmp/egress-allowlist

# Claude Code's managed policy (requirement 4k). Headless `claude -p` treats
# its working directory as trusted, and a stage's working directory is often a
# checkout of a pull-request head, so without this a head could ship a hook, an
# MCP server or an inline-shell skill or command that runs at start-up with the
# stage's credentials. The managed file outranks every user, project and local
# settings file, and it is installed root-owned outside /app (which `agent`
# owns), so nothing a stage runs can rewrite it. The pins are checked here so a
# bad edit fails the build rather than a node; the image's own acceptance step
# in build-image.yml checks that `claude` honours them.
#
# The policy's own hooks.PreToolUse entry (requirement 4m) names an
# executable to run, so that executable — and the lib file it sources — is
# installed root-owned alongside the policy here too, under the same
# scripts/-sources-lib/ layout the repository itself uses, so
# background-wait-guard.sh's own SCRIPT_DIR lookup needs no change. Without
# this, the policy would still be tamper-proof but the hook it points at
# would sit under /app, which `agent` owns — a stage could disarm the
# backgrounded-wait guard by editing its own checkout even though it could
# never touch the policy that invokes it (issue #2801).
RUN install -D -m 0644 -o root -g root /app/deploy/docker/claude-managed-settings.json \
        /etc/claude-code/managed-settings.json \
    && install -D -m 0755 -o root -g root /app/scripts/background-wait-guard.sh \
        /etc/claude-code/background-wait-guard/scripts/background-wait-guard.sh \
    && install -D -m 0755 -o root -g root /app/lib/background-wait-guard.sh \
        /etc/claude-code/background-wait-guard/lib/background-wait-guard.sh \
    && jq -e '.allowManagedHooksOnly == true and .allowedMcpServers == [] and .disableSkillShellExecution == true and .hooks.PreToolUse[0].hooks[0].command == "/etc/claude-code/background-wait-guard/scripts/background-wait-guard.sh"' \
        /etc/claude-code/managed-settings.json >/dev/null \
    && test -x /etc/claude-code/background-wait-guard/scripts/background-wait-guard.sh \
    && test -x /etc/claude-code/background-wait-guard/lib/background-wait-guard.sh

USER agent
WORKDIR /app

# The version stamp. `.dockerignore` keeps `.git` out of the image — rightly,
# since the image is a deployment of this repository and not a copy of a
# working tree — which leaves the running code with no way to say which
# revision it is. That matters once several nodes update independently: a roll
# waits for the cycle it would otherwise kill (watchtower-pre-update.sh), so a
# fleet is routinely mid-update, and "which of these containers has the fix?"
# is a question the dashboard has to be able to answer.
#
# So CI passes what the image cannot work out for itself. The pull request
# number is the useful half: a SHA names the bytes, `#89` names the change, and
# the dashboard renders it as a link to the record. Empty by default, which is
# what a local `docker build` produces and what lib/version.sh treats as "no
# stamp" — it then falls back to git, so a developer's checkout still reports a
# version.
ARG AGENT_OPS_COMMIT=""
ARG AGENT_OPS_PR=""
ARG AGENT_OPS_BUILT_AT=""
ARG AGENT_OPS_REPO=""
RUN printf '{"commit":"%s","pr":"%s","built_at":"%s","repo":"%s"}\n' \
      "$AGENT_OPS_COMMIT" "$AGENT_OPS_PR" "$AGENT_OPS_BUILT_AT" "$AGENT_OPS_REPO" \
      > /app/build-info.json

# No CMD: each service in compose.yaml says what it is (supercronic, the
# dashboard server, a one-off cycle). A default here would only ever be the
# wrong one of those.
ENTRYPOINT ["/app/deploy/docker/entrypoint.sh"]
