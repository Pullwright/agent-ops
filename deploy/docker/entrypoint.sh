#!/usr/bin/env bash
#
# entrypoint.sh — prepare a node's mutable state, then exec the service.
#
# Runs as `agent` on every container start, for every service, and must be
# idempotent: the volumes it prepares outlive the container, and a restart must
# never undo the work of the last one — least of all the Claude credentials,
# which refresh themselves and are the one thing here that cannot be
# regenerated from the image.

set -euo pipefail

say() { printf 'entrypoint: %s\n' "$*"; }

# Overridable so test/entrypoint.test.sh can point this script at a fixture
# without touching a real /app; every real container leaves both unset, so
# the resolved values are unchanged.
: "${APP_DIR:=/app}"
: "${CONFIG_FILE:=$APP_DIR/config.json}"

expand_home() {
  local p="$1"
  [[ "$p" == "~"* ]] && p="$HOME${p:1}"
  printf '%s\n' "$p"
}

# Every path below is a mount point for a volume that outlives the container,
# and the way that goes wrong is ownership: a volume created before the image
# knew to seed it, or a host directory bind-mounted from another uid, leaves a
# directory this user cannot write. Say so once, plainly, rather than letting
# the first write fail and the service restart-loop on a bare "Permission
# denied" with no clue as to which volume or which uid.
require_writable() {
  local dir="$1" what="$2"
  if [[ ! -w "$dir" ]]; then
    say "ERROR: $dir ($what) is not writable by $(id -un) (uid $(id -u))"
    say "       it is owned by uid $(stat -c %u "$dir" 2>/dev/null || echo '?'); the volume was"
    say "       probably created by an older image or bind-mounted from another user."
    say "       Recreate it (docker compose down -v, if losing it is acceptable) or"
    say "       rebuild with --build-arg PUID=<owner> --build-arg PGID=<group>."
    exit 1
  fi
}

# --- Claude configuration ---
# Seeded only when absent. ~/.claude is a persistent volume holding
# .credentials.json, whose OAuth tokens refresh and write back; overwriting
# settings.json on every start would also throw away anything an operator set
# by hand while logging in. The seed is deliberately minimal — no plugins and
# no marketplaces, least of all the laptop's local-directory marketplace,
# which does not exist here and would break every headless `claude -p`.
#
# The image points CLAUDE_CONFIG_DIR at this same directory (see the
# Dockerfile), so the global config file lands inside the volume rather than
# beside it as `~/.claude.json`, where a watchtower roll would take it.
# Defaulted rather than assumed: this script also runs in contexts that set
# their own environment, and the paths below must not silently disagree with
# whatever the CLI is actually reading.
: "${CLAUDE_CONFIG_DIR:=$HOME/.claude}"
export CLAUDE_CONFIG_DIR
mkdir -p "$CLAUDE_CONFIG_DIR"
require_writable "$CLAUDE_CONFIG_DIR" "the Claude configuration volume"
# Every `claude` runs as the stage user (requirement 45e,
# deploy/docker/claude-shim.sh), so the configuration must be that user's to
# read: group `stage`, group-writable, and setgid on every directory so that
# whatever is created later stays in the group. The image creates a new
# volume in that shape; this brings a volume an older image created, whose
# files are all this user's own, to the same shape. Only this user's own
# regular files and directories are touched — never a symbolic link, and
# nothing the stage user has written since — so after the first start it
# finds nothing to do. Not fatal: a configuration it could not fix fails the
# first stage loudly, which is where the cause will be looked for.
#
# `settings.json` is the one file excluded from this reshaping (requirement
# 4k/45e, issue #2251): `env` and `apiKeyHelper` run as whoever starts
# `claude`, with that run's own credentials, so a copy the stage user could
# write would let one stage run persist onto a volume that outlives it and
# reach every later run on this node, including the Script's own limit probe
# and `doctor.sh`. The seed below is `agent`'s alone to write *in place*; the
# directory around it stays group `stage` and group-writable, so a stage can
# still unlink the file and leave its own, which is why what this start seeds
# or quarantines is only half the control and `run_model_stage`'s own content
# check (requirement 4k) is the half that holds until the next start brings
# the entrypoint back here (agent-ops#2275).
if getent group stage >/dev/null 2>&1; then
  if ! find "$CLAUDE_CONFIG_DIR" -user "$(id -u)" ! -group stage \
        ! -path "$CLAUDE_CONFIG_DIR/settings.json" \
        \( -type f -o -type d \) \
        -exec chgrp stage {} + -exec chmod g+rwX {} + 2>/dev/null \
     || ! find "$CLAUDE_CONFIG_DIR" -user "$(id -u)" -type d ! -perm -2000 \
        -exec chmod g+s {} + 2>/dev/null; then
    say "WARNING: could not give the stage user the Claude configuration in $CLAUDE_CONFIG_DIR"
  fi
fi
claude_settings_file="$CLAUDE_CONFIG_DIR/settings.json"
# A file an older image's entrypoint (or, before this fix, the stage user
# itself) left group-writable, that the stage user somehow came to own, or
# that is a symbolic link at all, is never reused: nothing but the image seeds
# this file, so anything else on an existing volume is either an operator's own
# hand edit — recoverable from the quarantined copy — or exactly the
# persistence this check exists to stop.
#
# The link case is tested first and alone, because neither other test can see
# it: `stat` resolves the link and reports its *target's* owner, and `find
# -perm` on a link given as a start point reads the link's own mode, which
# Linux fixes at 0777 — so a link to an `agent`-owned file trips
# `group-writable` by accident, while a link to a path that does not exist
# trips neither test. That dangling link is also why the gate below is not
# `-e` alone, and why the seeding `cp` is guarded: a dangling link is not
# `-e`, and GNU `cp` refuses to write through one ("not writing through
# dangling symlink") — which under this script's own `set -e` would take the
# whole entrypoint down before `exec "$@"`, a restart loop the stage user
# could arm with one `ln -s`, since the directory is group `stage` and
# group-writable (requirement 45e) whatever this file's own mode is. Seeding
# is not worth a failed start: an absent settings.json is a `claude` on its
# own defaults, which every stage still launches under.
if [[ -e "$claude_settings_file" || -L "$claude_settings_file" ]]; then
  suspect=""
  [[ -L "$claude_settings_file" ]] && suspect="a symbolic link"
  [[ -z "$suspect" && "$(stat -c %u "$claude_settings_file" 2>/dev/null)" != "$(id -u)" ]] \
    && suspect="not owned by $(id -un)"
  [[ -z "$suspect" && -n "$(find "$claude_settings_file" -perm -g+w 2>/dev/null)" ]] \
    && suspect="group-writable"
  if [[ -n "$suspect" ]]; then
    quarantined="$claude_settings_file.quarantined-$(date -u +%Y%m%dT%H%M%SZ)"
    if mv "$claude_settings_file" "$quarantined" 2>/dev/null; then
      say "WARNING: $claude_settings_file was $suspect; moved aside to $quarantined and restoring the seed"
    else
      say "WARNING: could not quarantine $claude_settings_file, which was $suspect"
    fi
  fi
fi
if [[ ! -e "$claude_settings_file" && ! -L "$claude_settings_file" ]]; then
  if cp "$APP_DIR/deploy/docker/claude-settings.json" "$claude_settings_file" 2>/dev/null; then
    chmod 0640 "$claude_settings_file" 2>/dev/null || true
    say "seeded $claude_settings_file"
  else
    say "WARNING: could not seed $claude_settings_file"
  fi
fi
# The warning below is scoped to the OAuth path: a node with ANTHROPIC_API_KEY
# set (D4's primary path, agent-ops#684/#856) needs no .credentials.json and
# runs cycles fine without it, so warning here would be false on that path.
if [[ ! -e "$CLAUDE_CONFIG_DIR/.credentials.json" && -z "${ANTHROPIC_API_KEY:-}" ]]; then
  say "WARNING: $CLAUDE_CONFIG_DIR/.credentials.json is absent — no cycle can run until this node is"
  say "         authenticated once: docker compose exec scheduler claude"
fi

# --- Grok Build (xAI) files (issues #2134, #2139) ---
# GROK_HOME is the grok-config volume (deploy/docker/compose.yaml),
# persisting a device-code login's $GROK_HOME/auth.json across a container
# being replaced — the same reason CLAUDE_CONFIG_DIR is the claude-config
# volume above. `agent` owns the mount point already (the image build chowns
# it — see the Dockerfile's own comment on its two exceptions to "owned by
# agent" — and this volume is new as of #2139, so no older image ever
# created it in some other shape for this entrypoint to fix up, the way the
# Claude config directory's own reshaping above exists for).
: "${GROK_HOME:=$HOME/.grok-run}"
export GROK_HOME
mkdir -p "$GROK_HOME"
require_writable "$GROK_HOME" "the Grok Build configuration volume"
# Best-effort, for a volume an older image created before the Dockerfile
# gave this directory the sticky bit (issue #2351); a fresh one already
# carries it from the image. Unlike the Claude reshaping below, there is
# nothing else to fix up here: every file under $GROK_HOME is stage-owned by
# design (sessions/, the prompt file), so only the directory's own mode
# needs bringing forward, never a `find` over its contents.
chmod 3770 "$GROK_HOME" 2>/dev/null || true
grok_config_file="$GROK_HOME/config.toml"
# config.toml is the one file here that is not stage-owned by design — it is
# `agent`'s seed, read on every `grok` invocation, including `run_model_stage`
# itself, the limit probe and doctor.sh's checks — so it gets the same
# quarantine-and-reseed treatment as $claude_settings_file above, for the
# same reason (issue #2351): before the sticky bit existed, write permission
# on the directory was enough for the stage user to unlink this file and
# leave its own, persisting across every later start. The three suspect
# tests, the link case first and alone, and the dangling-link reasoning all
# carry over unchanged — see the Claude block's own comment for why.
if [[ -e "$grok_config_file" || -L "$grok_config_file" ]]; then
  suspect=""
  [[ -L "$grok_config_file" ]] && suspect="a symbolic link"
  [[ -z "$suspect" && "$(stat -c %u "$grok_config_file" 2>/dev/null)" != "$(id -u)" ]] \
    && suspect="not owned by $(id -un)"
  [[ -z "$suspect" && -n "$(find "$grok_config_file" -perm -g+w 2>/dev/null)" ]] \
    && suspect="group-writable"
  if [[ -n "$suspect" ]]; then
    quarantined="$grok_config_file.quarantined-$(date -u +%Y%m%dT%H%M%SZ)"
    if mv "$grok_config_file" "$quarantined" 2>/dev/null; then
      say "WARNING: $grok_config_file was $suspect; moved aside to $quarantined and restoring the seed"
    else
      say "WARNING: could not quarantine $grok_config_file, which was $suspect"
    fi
  fi
fi
# Seeded only when absent, same reasoning as the Claude settings.json seed
# above: a device-code login (an interactive operator step — `docker compose
# exec scheduler grok login --device-auth` — never run by this entrypoint,
# a stage, or any check) may have written auth.json and sessions/ here since
# this volume was created, and this seed carries no auth content of its own
# to lose by being skipped. `[auth] preferred_method = "oidc"` (issue #2246,
# D30) pins this home to the stored session with no fallthrough to a key
# that might also be present on the node — the half of the dual-lane adapter
# this file alone can set, since the pin lives in `config.toml`, not an
# environment variable (`lib/substrate-grok-build.sh`'s own `_exec`).
if [[ -w "$GROK_HOME" && ! -e "$grok_config_file" && ! -L "$grok_config_file" ]]; then
  printf '%s\n' '[storage]' 'cleanup_ttl_days = 1' '[models]' 'max_retries = 6' \
    '[auth]' 'preferred_method = "oidc"' \
    > "$grok_config_file"
  chmod 0644 "$grok_config_file" 2>/dev/null || true
  say "seeded $grok_config_file"
fi

# --- Grok Build (xAI) key-only home (issue #2246, D30) ---
# The sibling of $GROK_HOME above, on the same grok-config volume rather
# than a second one: `substrate_grok_build_exec` points `GROK_HOME` here for
# a forced `api` launch, so this directory's own `config.toml` pins
# `preferred_method = "api_key"` and never receives a device-code login —
# `grok login --device-auth` is always run against the plain `GROK_HOME`
# above, never this one. Defaulted to a subdirectory of it, the same default
# the adapter itself falls back to when `GROK_HOME_API` names nothing, so
# the two never drift apart on where a forced `api` launch actually looks.
#
# Group `stage`, group-writable, setgid — the shape `$GROK_HOME` carries
# apart from the sticky bit, which the image gives `/home/agent/.grok-run`
# alone (`chmod 3770`, issue #2351) and which this sibling does not get:
# extending that bit, and `config.toml`'s own quarantine-and-reseed, to this
# directory is issue #3224's scope, not this change's. Not left to `mkdir`
# either: Grok runs as the stage user (deploy/docker/grok-shim.sh) and keeps
# its own sessions and logs inside whichever home it is pointed at, so a
# forced `api` launch needs this directory writable by *that* user, not
# merely by `agent`. A bare `mkdir` under the setgid parent inherits the
# group and the setgid bit but not the group-write bit, which this
# script's own umask clears, leaving a directory
# the stage user can read and traverse but never write. `require_writable`
# below cannot catch that: it asks whether `agent`, which owns the directory,
# can write it. Not fatal, same stance as the Claude configuration's own
# reshaping above — a directory this could not fix fails the first forced
# `api` launch loudly, which is where the cause will be looked for.
#
# The seeded `config.toml` itself stays `agent`'s to write (mode 0644,
# readable by the group and no more), so the pin that forces this lane is
# not a file the stage user can rewrite in place.
: "${GROK_HOME_API:=$GROK_HOME/api-only}"
export GROK_HOME_API
mkdir -p "$GROK_HOME_API"
if getent group stage >/dev/null 2>&1; then
  if ! chgrp stage "$GROK_HOME_API" 2>/dev/null \
     || ! chmod 2770 "$GROK_HOME_API" 2>/dev/null; then
    say "WARNING: could not give the stage user the Grok Build key-only home in $GROK_HOME_API"
  fi
fi
require_writable "$GROK_HOME_API" "the Grok Build key-only configuration directory"
if [[ -w "$GROK_HOME_API" && ! -e "$GROK_HOME_API/config.toml" ]]; then
  printf '%s\n' '[storage]' 'cleanup_ttl_days = 1' '[models]' 'max_retries = 6' \
    '[auth]' 'preferred_method = "api_key"' \
    > "$GROK_HOME_API/config.toml"
  say "seeded $GROK_HOME_API/config.toml"
fi

# --- Grok Build (xAI) credential (issue #2134) ---
# Unlike ANTHROPIC_API_KEY above, this has no "every node runs it" default to
# warn against missing: XAI_API_KEY is only ever needed once this
# installation's own config.json configures a provider whose substrate is
# grok-build, and warning on every other node — every node that configures
# none — would be a permanent false positive. $CONFIG_FILE is read directly
# here, ahead of the "State and workspace" section's own stricter read of it,
# because this check needs nothing from that section. Like the Claude
# warning above, this is a two-lane check: a completed device-code login
# ($GROK_HOME/auth.json, the subscription lane) runs grok fine with no key,
# so the warning is scoped to a node holding neither credential — mirroring
# doctor.sh's own `-s` presence check (never a parse: the login runs as the
# stage user, so this entrypoint's user may be unable to read a file it can
# still stat).
if [[ -z "${XAI_API_KEY:-}" ]] && [[ ! -s "$GROK_HOME/auth.json" ]] && [[ -r "$CONFIG_FILE" ]] \
   && jq -e '(.providers // {}) | to_entries[] | select(.value.substrate == "grok-build")' \
        "$CONFIG_FILE" >/dev/null 2>&1; then
  say "WARNING: XAI_API_KEY is unset, but $CONFIG_FILE configures a provider with substrate"
  say "         grok-build — every stage that resolves to it will fail at the first invocation"
fi

# --- gh / git authentication (D18 decision 1, agent-ops#607; the on-demand
#     credential seam, agent-ops#1021) ---
# The commit identity (GIT_USER_NAME/GIT_USER_EMAIL) is deliberately not set
# here: this entrypoint gates every container this image runs — the dashboard
# services and every CI smoke-test invocation included — and neither touches
# git. Requiring it here would refuse a dashboard-only node, and every one of
# those invocations, over an identity they never use. agent-cycle.sh and
# review-cycle.sh require and configure it themselves, right before a cycle
# that might actually commit — see lib/git-identity.sh.
#
# Nothing here mints a token any more. Every `git`/`gh` authoring act on this
# node resolves its own credential on demand, per call, through the seam
# (lib/gh-shim.sh's `gh` transport shim, installed ahead of the real binary
# on PATH by the Dockerfile) — which is what lets a cycle outlive a forge
# authoring App installation token's ~1 h lifetime without presenting a stale
# one to whichever call needed it. This block's only job is to make the App
# the *default* identity, and to wire git into the same seam gh already
# reaches.
# shellcheck source=lib/author-token.sh
. "$APP_DIR/lib/author-token.sh"
# The token cache's private directory, made now, before any stage can run in
# this container and claim its name (lib/github-app-token.sh).
_github_app_token_cache_dir_private "$(github_app_token_default_cache_dir)" \
  || say "WARNING: $(github_app_token_default_cache_dir) is not this user's own; App tokens will not be cached"
# shellcheck disable=SC2119 # "is this identity configured at all", deliberately no owner
if author_token_credential_present; then
  # Stash the ambient PAT (if any) as the seam's fallback — lib/forge-auth.sh
  # owns this variable's name — and leave GH_TOKEN explicitly empty
  # (exported, not merely unset), so every process this entrypoint execs —
  # cycles, cron entry points, `docker compose exec` — inherits an empty
  # GH_TOKEN and resolves through the seam rather than a token that may be
  # hours from expiry by the time it authenticates anything. The seam falls
  # back to this variable when a mint fails.
  export PW_GH_DEGRADE_TOKEN="${GH_TOKEN:-}"
  export GH_TOKEN=""
  say "the forge authoring App is configured — GH_TOKEN resolves per call through the credential seam"
elif [[ -n "${GH_TOKEN:-}" ]]; then
  say "no forge authoring App configured — GH_TOKEN authenticates every git/gh call"
else
  say "WARNING: neither GH_TOKEN nor the forge authoring App's credentials (PULLWRIGHT_AUTHOR_APP_ID, PULLWRIGHT_AUTHOR_INSTALLATION_ID or _INSTALLATION_IDS, PULLWRIGHT_AUTHOR_PRIVATE_KEY_PATH) are set — this node can read nothing from GitHub and push nothing to it"
fi

# shellcheck disable=SC2119 # as above — the helper is wired for either credential
if author_token_credential_present || [[ -n "${GH_TOKEN:-}" ]]; then
  # Wired directly, never via `gh auth setup-git`: that command bakes the
  # *absolute path* of whichever `gh` process ran it (`os.Executable()`) into
  # the config — and reached through the shim, which execs the real binary
  # directly by its own fixed path rather than via PATH, that path is the
  # real binary's, /usr/bin/gh, never the shim's own. A helper configured
  # that way would call the real binary straight, bypassing the seam above
  # on every future credential fill. The unqualified `gh` below instead
  # re-resolves through PATH — the shim, installed at /usr/local/bin/gh
  # ahead of it — on every single call.
  # `--replace-all`, not append: this runs on every container start and must
  # not stack a new helper entry on top of the last one.
  #
  # Guarded, because this file runs under `set -euo pipefail` and is PID 1's
  # entrypoint: an unwritable $HOME or a malformed ~/.gitconfig must degrade
  # to "pushes will not authenticate", exactly as the `gh auth setup-git`
  # call this replaced already did, never to a container that refuses to
  # start at all.
  if git config --global --replace-all credential.https://github.com.helper '!gh auth git-credential'; then
    say "git credential helper wired to the credential seam"
  else
    say "WARNING: could not configure the git credential helper — pushes will not authenticate"
  fi
  # Without this, git tells the helper only the protocol and the host, and
  # `gh_shim_target_owner` has nothing in the request that names the
  # repository — so every push and fetch would mint against the scalar
  # default installation whatever organisation it was for. `useHttpPath`
  # adds `path=<owner>/<repo>.git` to the credential request, which is the
  # one attribute that distinguishes them. It changes nothing else here:
  # the helper is `gh`, not a credential *store*, so the finer key this
  # setting normally affects has nothing to key.
  # Not fatal, for the same reason the helper itself is not: a node that
  # could not write it still authenticates, just always as the default
  # installation.
  # `--replace-all`, like the helper above: this runs on every container
  # start, and a key that somehow acquired two values would otherwise make
  # a plain `git config` set error out.
  if ! git config --global --replace-all credential.https://github.com.useHttpPath true; then
    say "WARNING: could not set credential.useHttpPath — git pushes will mint against the default installation whatever repository they target"
  fi
fi

# --- State and workspace ---
# Created here so a fresh volume is usable before the first cycle, and so the
# dashboard has somewhere to serve from on a node that has never run one.
#
# Checked by JSON type, not by the string jq -r would produce: a missing key
# and an explicit `null` both stringify to the literal "null", but a number
# or array key stringifies to its own value (e.g. "5", "[]") — a plain
# -z/"null" string check would silently accept either of those and mkdir a
# directory literally named after the number, exactly the failure mode this
# guard exists to catch.
require_string_config() {
  local key="$1"
  if ! jq -e --arg k "$key" '(.[$k] | type) == "string" and (.[$k] | length) > 0' \
        "$CONFIG_FILE" >/dev/null 2>&1; then
    say "ERROR: $CONFIG_FILE's $key is missing or not a string"
    exit 1
  fi
}
require_string_config state_dir
require_string_config workspace_root
state_dir="$(expand_home "$(jq -r '.state_dir' "$CONFIG_FILE")")"
workspace_root="$(expand_home "$(jq -r '.workspace_root' "$CONFIG_FILE")")"
mkdir -p "$state_dir" "$workspace_root"
require_writable "$state_dir" "the state volume"
require_writable "$workspace_root" "the workspaces volume"
mkdir -p "$state_dir/cycles" "$state_dir/reviews"

# --- The schedule (per-node cycle offsets) ---
# Rendered over the baked crontab so several active nodes spread across the
# hour instead of all firing together on one shared account. /app is this
# container's own copy of the image, owned by agent, so writing there
# affects nobody else. Failure is loud but never fatal: the baked crontab is
# a valid, working schedule.
if ! "$APP_DIR/deploy/docker/render-crontab.sh"; then
  say "WARNING: crontab render failed — running on the baked schedule"
fi

say "node ${NODE_NAME:-<unnamed>}, role ${AGENT_OPS_ROLE:-standby}, state $state_dir"

exec "$@"
