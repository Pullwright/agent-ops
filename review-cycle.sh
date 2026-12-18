#!/usr/bin/env bash
#
# review-cycle.sh — orchestrates one repository-review run across the
# configured target repositories. For each repo not skipped by the idempotency
# guard, it clones the repo fresh, stages the vendored project-review skill into
# the clone, runs the Reviewer-Agent (which produces the review reports, files
# the debt it surfaces as pw::type:tech-debt-labelled issues, and raises one
# ready-for-review PR), then cleans up.
#
# Full specification: docs/spec/review/README.md. Config: config.json
# (.repository_review).
# This is a sibling of agent-cycle.sh and deliberately reuses its machinery
# (PATH bootstrap, lock discipline, run_model_stage, result parsing,
# usage-limit detection). Where this script is silent, agent-cycle.sh /
# docs/spec/implementation/README.md govern.

set -euo pipefail

# Marks this process tree as the scheduler, which is what lib/claim.sh's and
# scripts/state-sync.sh's own fallback-name refusal keys on rather than on
# NODE_NAME: a `docker exec` into a live node container inherits NODE_NAME
# from compose.yaml, but inherits neither a variable a script exports
# transiently in its own process tree nor supercronic's crontab environment
# (deploy/docker/crontab.tmpl, which sets the same marker for the scheduled
# jobs that reach a write through none of these entry points)
# (agent-ops#2449). Exported before anything below can reach a claim or a
# push.
export AGENT_OPS_SCHEDULER_RUN=1

# --- PATH: cron's environment is minimal; make sure claude, gh, git, jq resolve. ---
# Appended, not prepended: an already-resolvable PATH entry — a caller's own
# shim, e.g. test/toggle.test.sh's offline-e2e stub_bin — must win over these
# fallbacks, or a subprocess of this script silently reaches a real
# `claude`/`gh` instead of the stub standing in for them (TD-PPagop-26080701).
# Nothing under `~/.claude` belongs here: in the node image the Claude
# configuration is the stage user's to write (requirement 45e), so a directory
# under it on this PATH would run whatever a stage left there as the Script.
# The CLI resolves from /usr/local/bin, where the image puts its stage shim.
nvm_bin=""
if [[ -s "$HOME/.nvm/nvm.sh" ]]; then
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh" --no-use
  nvm_bin="$(nvm which current 2>/dev/null | xargs -r dirname 2>/dev/null || true)"
fi
path_dirs=(/usr/local/bin /usr/bin /bin "$HOME/.local/bin")
[[ -n "$nvm_bin" ]] && path_dirs+=("$nvm_bin")
PATH="$PATH:$(IFS=:; echo "${path_dirs[*]}")"
export PATH

for bin in claude gh git jq; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "review-cycle: required binary not found on PATH: $bin" >&2
    exit 1
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# AGENT_OPS_CONFIG is for tests, as the positional argument is in
# watchtower-pre-update.sh; cron and the container invoke this bare and get the
# config beside the script. A test that drives the real script needs to vary one
# key without editing the shipped file — and without that, adding any key here
# silently reaches into every such test: `repository_review.defaults.not_before`
# stood test/review-claim.test.sh down before it reached the claim it was
# asserting on.
CONFIG_FILE="${AGENT_OPS_CONFIG:-$SCRIPT_DIR/config.json}"
PROMPTS_DIR="$SCRIPT_DIR/prompts"
SKILL_SRC="$SCRIPT_DIR/.claude/skills/project-review"

# shellcheck source=lib/scratch.sh
. "$SCRIPT_DIR/lib/scratch.sh"
# This run's scratch directory (lib/scratch.sh, implementation-pipeline-spec
# requirement 2.5), entered before any other library is sourced so that
# everything this process or a library it calls spools through `mktemp` lies
# inside it, and released by `cleanup` at the very end. The trap is armed
# first, on an empty name, so that an exit before `cleanup` is installed
# releases it too, and a signal landing during the mktemp itself finds
# nothing to release and leaves the directory to the sweep.
SCRATCH_DIR=""
trap scratch_release EXIT
scratch_enter review-cycle || exit 1

# The tolerant raw-line event stream the fleet-union readers fold
# (`union_events`, #2037); lib/limit-detect.sh sources it too.
# shellcheck source=lib/union-stream.sh
. "$SCRIPT_DIR/lib/union-stream.sh"
# shellcheck source=lib/limit-detect.sh
. "$SCRIPT_DIR/lib/limit-detect.sh"
# Rate-limit-aware `gh`: sourcing this wraps every `gh` call below so a refusal
# GitHub will lift in seconds is waited out rather than failing the call. A
# different system from the Claude usage limits above; see lib/github-limit.sh.
# shellcheck source=lib/github-limit.sh
. "$SCRIPT_DIR/lib/github-limit.sh"
# shellcheck source=lib/repo-clone.sh
. "$SCRIPT_DIR/lib/repo-clone.sh"
# disk_space_clone_footprint_bytes — logging each clone's footprint against
# its repository's slug (agent-ops#904), the same helper agent-cycle.sh uses,
# so the two pipelines' clones feed one shared measurement rather than two.
# shellcheck source=lib/disk-space.sh
. "$SCRIPT_DIR/lib/disk-space.sh"
# shellcheck source=lib/model-id.sh
. "$SCRIPT_DIR/lib/model-id.sh"
# shellcheck source=lib/config-schema.sh
. "$SCRIPT_DIR/lib/config-schema.sh"
# expand_home, cfg, cfg_json — shared with agent-cycle.sh so the two copies
# can never drift (issue #967).
# shellcheck source=lib/config-access.sh
. "$SCRIPT_DIR/lib/config-access.sh"
# log_event_append — the envelope logic behind this file's own log_event,
# shared with agent-cycle.sh's (issue #967); each cycle's own id field, id
# value and log file are the one genuine difference, and stay local to each
# script's own log_event wrapper below.
# shellcheck source=lib/log-event.sh
. "$SCRIPT_DIR/lib/log-event.sh"
# shellcheck source=lib/review-context.sh
. "$SCRIPT_DIR/lib/review-context.sh"
# shellcheck source=lib/metering.sh
. "$SCRIPT_DIR/lib/metering.sh"
# shellcheck source=lib/stage-health.sh
. "$SCRIPT_DIR/lib/stage-health.sh"
# shellcheck source=lib/node-time-state.sh
. "$SCRIPT_DIR/lib/node-time-state.sh"
# shellcheck source=lib/stage-run.sh
. "$SCRIPT_DIR/lib/stage-run.sh"
# shellcheck source=lib/stage-budget.sh
. "$SCRIPT_DIR/lib/stage-budget.sh"
# shellcheck source=lib/toggle.sh
. "$SCRIPT_DIR/lib/toggle.sh"
# shellcheck source=lib/mix.sh
# After model-id.sh and toggle.sh, both sourced above.
. "$SCRIPT_DIR/lib/mix.sh"
# shellcheck source=lib/role.sh
. "$SCRIPT_DIR/lib/role.sh"
# shellcheck source=lib/git-identity.sh
. "$SCRIPT_DIR/lib/git-identity.sh"
# shellcheck source=lib/fleet.sh
. "$SCRIPT_DIR/lib/fleet.sh"
# shellcheck source=lib/workspace.sh
. "$SCRIPT_DIR/lib/workspace.sh"
# shellcheck source=lib/labels.sh
. "$SCRIPT_DIR/lib/labels.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
# shellcheck source=lib/report-directory.sh
# REPORT_DIRECTORY_DEFAULT (the ultimate report_directory fallback, issue
# #761) is defined here — shared with agent-cycle.sh's own use through
# lib/eligibility.sh, so the two pipelines cannot fall back to two different
# layouts.
. "$SCRIPT_DIR/lib/report-directory.sh"

# --- Flags ---
usage() {
  cat <<'EOF'
usage: review-cycle.sh [--dry-run] [--once] [--repo <slug>]

Run one repository-review cycle across the configured target repositories.
Full specification: docs/spec/review/README.md.

  --dry-run      Select the repos due for review and print the work list;
                 clone, stage and run nothing.
  --once         One verbose run in the foreground.
  --repo <slug>  Restrict selection to one configured review repo (testing).

The stand-down switch (--disable/--drain/--enable/--status) is shared with
agent-cycle.sh and managed there, not here.
EOF
}

DRY_RUN=0
ONCE=0
REPO_FILTER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --once) ONCE=1; shift ;;
    --repo) REPO_FILTER="${2:-}"; shift 2 ;;
    --disable|--enable|--status|--for|--until|--this-node)
      # One switch, one place to set it. Duplicating the management commands
      # here would mean two ways to write the same file and two implementations
      # to keep honest; this pipeline only *honours* the switch.
      echo "review-cycle: the switch is shared and managed by agent-cycle.sh — use: agent-cycle.sh $1" >&2
      exit 64
      ;;
    *) echo "review-cycle: unknown argument: $1" >&2; exit 64 ;;
  esac
done

# --- Role guard (R2b) ---
# The implementation pipeline's requirement 2.4, applied here for the same
# reasons and through the same shared definition: only a node whose
# AGENT_OPS_ROLE is `active` runs an unattended review, and a standby tick
# leaves nothing behind but the cron-log line. Checked before the config is
# read; --dry-run and --once bypass it.
if ! (( DRY_RUN || ONCE )) && ! role_is_active; then
  # The trailing newline is added here because command substitution eats the
  # one role_skip_message prints, and a cron log wants whole lines.
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(role_skip_message review-cycle)"
  exit 0
fi

# --- Config ---
SCHEMA_FILE="$SCRIPT_DIR/config.schema.json"

# The schema gate (requirement 1b), shared with agent-cycle.sh: config.json is
# validated against config.schema.json before any individual key is read from
# it, and before the lock — a config-shape fault is refused here rather than
# reaching a stage on a default nobody chose.
schema_errors="$(config_schema_errors "$CONFIG_FILE" "$SCHEMA_FILE")" && schema_status=0 || schema_status=$?
if ((schema_status == 2)); then
  echo "review-cycle: $schema_errors" >&2
  exit 1
elif ((schema_status == 1)); then
  echo "review-cycle: config.json does not match config.schema.json:" >&2
  while IFS= read -r line; do echo "review-cycle:   $line" >&2; done <<<"$schema_errors"
  exit 1
fi

# Read against the raw file, deliberately: config_defaults (below) would
# synthesise a `.repository_review` object from `not_before`'s own default even
# when the key is entirely absent from config.json, and this is the one check
# that must not be fooled by that (docs/spec/review/README.md — the review
# pipeline is optional, and absence must mean absence). Either spelling
# counts: `project_review` is still accepted as a deprecated alias
# (agent-ops#592, D7; config_defaults folds it into `.repository_review`
# below), so an installation that has not yet renamed its own config.json is
# not treated as having no review pipeline configured at all.
if [[ "$(jq -r '(has("repository_review") or has("project_review"))' "$CONFIG_FILE")" != "true" ]]; then
  echo "review-cycle: config.json has no .repository_review block (see docs/spec/review/README.md)" >&2
  exit 1
fi

# config_defaults (issue #197) is the only place a default is written: every
# key config.schema.json declares a `default` for reads as fully populated
# below, with no `// literal` of its own to drift from the schema's.
DEFAULTED_CONFIG="$(config_defaults "$CONFIG_FILE" "$SCHEMA_FILE")"

# The provider seam (requirement 1a, issue #2131): config's own `providers`
# block is loaded into lib/model-id.sh's PROVIDER_SUBSTRATE before the
# model-id sweep below needs to see a provider beyond the implicit
# `anthropic`, the same startup position agent-cycle.sh loads it at. Shared
# with scripts/doctor.sh's own `fail` through the same lib/config-schema.sh
# function, so the two scripts cannot disagree on what counts as a bad
# `providers` block.
providers_load "$(cfg_json '.providers')"
provider_errors="$(config_provider_errors "$(cfg_json '.providers')")"
if [[ -n "$provider_errors" ]]; then
  echo "review-cycle: providers block is invalid:" >&2
  while IFS= read -r line; do echo "review-cycle:   $line" >&2; done <<<"$provider_errors"
  exit 1
fi

# The model-tier override seam (issue #2465): config's own `model_tiers`
# merges over lib/model-id.sh's shipped MODEL_TIER_RANK, the same startup
# position agent-cycle.sh loads it at, once `providers` above is known
# valid.
model_tiers_load "$(cfg_json '.model_tiers')"

state_dir="$(expand_home "$(cfg '.state_dir')")"
workspace_root="$(expand_home "$(cfg '.workspace_root')")"
# Exported so the `gh` transport shim (requirement 2.0e, agent-ops#1084),
# reached from anywhere this cycle's subprocesses run `gh …` — this
# repository's own scripts and the reviewer stage's own model-driven calls
# alike — finds this node's real state_dir/gh-shim/ rather than its default.
export PW_GH_STATE_DIR="$state_dir"
# Every per-repository tunable (model, pr_label, branch_prefix,
# min_days_between_reviews, min_prs_between_reviews, not_before,
# report_directory, timeout_review, inactivity_review) is resolved once
# here, against repository_review.defaults
# and each repository's
# own override in repository_review.repos — lib/config-schema.sh's
# config_repository_review_repos is the one implementation, shared with
# scripts/doctor.sh, so the two scripts cannot resolve the same repository two
# different ways (issue #342).
repository_review_repos_json="$(config_repository_review_repos "$DEFAULTED_CONFIG")"
# Issue #342's resolution rule assumes exactly one entry per repository;
# two entries for the same slug leave no way to say which one's overrides
# apply, so this refuses to start rather than silently letting the later
# entry win (lib/config-schema.sh's config_duplicate_repository_review_slugs,
# shared with scripts/doctor.sh's own `fail` so the two can never drift,
# docs/spec/review/requirements.md requirement R1b).
duplicate_review_slugs="$(config_duplicate_repository_review_slugs "$repository_review_repos_json")"
if [[ -n "$duplicate_review_slugs" ]]; then
  echo "review-cycle: repository_review.repos lists [$duplicate_review_slugs] more than once — refusing to start rather than guess which entry's overrides apply" >&2
  exit 1
fi
# Every configured repository's own resolved model is validated up front, at
# the same fail-fast position the single installation-wide value used to
# occupy (D12, requirement 1a) — a bad model on any one repository must not be
# discovered only after other repositories have already been reviewed. Each
# is validated against its own `model_key` (`repository_review.repos[i].model`,
# or `repository_review.defaults.model` when the repository does not override
# it), not a generic `repository_review.model`, so a resolution error names the
# exact key to fix.
while IFS=$'\t' read -r configured_model_key configured_model; do
  [[ -n "$configured_model" ]] || continue
  # The assigning form into a throwaway, not the printing one: this sweep is
  # here to validate, but it is also the parent-shell call that records each
  # repository's provider (and, for a weighted set, every member's — issue
  # #2247) in MODEL_PROVIDER for requirement 4d's substrate dispatch to read
  # back — a command substitution would discard it (see lib/model-id.sh's
  # `model_key_load_into`, the set-aware form of `resolve_model_id_into`).
  model_key_load_into _validated_model "$configured_model_key" "$configured_model"
done < <(jq -r '[.[] | [.model_key, (.model | if type == "object" then tojson else . end)]]
                | unique | .[] | @tsv' <<<"$repository_review_repos_json")
# Every configured review_instructions/review_context path is validated up
# front too, at the same fail-fast position and for the same reason as the
# model sweep above (R1c, issue #589/D7): unlike a `prompt_overrides` path,
# which a stage silently runs without, this text changes how strictly a
# review judges, so a typo here must stop the cycle rather than quietly
# review every configured repository against less than the operator asked
# for. `scripts/doctor.sh` runs the identical check, through the same
# lib/review-context.sh function, so the two can never disagree about what
# counts as broken. `repo_context_file` is deliberately absent from this
# sweep: it names a file inside the repository under review, which legitimately
# comes and goes with that repository's own history (D7).
missing_review_context_paths="$(review_context_missing_configured "$state_dir" "$repository_review_repos_json")"
if [[ -n "$missing_review_context_paths" ]]; then
  echo "review-cycle: configured review instructions/context paths do not resolve to a readable file — refusing to start:" >&2
  while IFS=$'\t' read -r mrc_slug mrc_field mrc_configured mrc_resolved; do
    [[ -n "$mrc_slug" ]] || continue
    echo "review-cycle:   $mrc_slug: $mrc_field \"$mrc_configured\" → $mrc_resolved" >&2
  done <<<"$missing_review_context_paths"
  exit 1
fi
# A stand-down with a date on it (R3.3), read from repository_review.defaults
# directly rather than from repository_review_repos_json above: this is the
# installation-wide gate, checked once before the lock is even taken, exactly
# as a single value always has been. A repository's own `not_before` override
# — already folded into repository_review_repos_json — is checked again per
# repository inside skip_reason (R4) once the cycle is under way, so an
# override can hold one repository off *longer* than this value, but cannot
# escape it while it is in force.
review_not_before="$(cfg '.repository_review.defaults.not_before')"
# Both of this stage's caps are derived per (actor, repository, model) from
# the fleet's own record of itself (requirement 4f, shared with the
# implementation pipeline through lib/stage-budget.sh). What is read here is
# only what this installation has explicitly overridden — absent, the
# derivation answers, and with no history the shipped prior does.
lock_stale_configured_hours="$(cfg '.repository_review.lock_stale_after // 0')"
# Initialised before anything can exit through a trap, for the reason
# agent-cycle.sh gives at its copy: an unset variable read under `set -u` from
# inside a trap abandons the trap part-way. An empty table resolves to the
# shipped priors.
stage_budget_json='{"cells":{},"actors":{}}'
# Likewise: `acquire_lock` reads this, and is called immediately after the
# derivation sets it, but a function that reads an unset global under `set -u`
# fails at the reader rather than at the writer. Four hours, the value this
# used to be configured to, until the derivation replaces it.
lock_stale_after_sec=14400
limit_cooldown_default_hours="$(cfg '.limit_cooldown_default')"
state_repo="$(cfg '.state_repo')"
# The credit mix's live lever (issue #2244, D30): overlays fleet/mix.json onto
# PROVIDER_LANES in place, so the launcher below draws from the same
# effective lanes agent-cycle.sh's own stages do (lib/mix.sh, requirement
# 34a). A flag too mangled to parse leaves PROVIDER_LANES exactly as
# config.json resolved it; this run's own log carries no equivalent warning
# event for it — agent-cycle.sh's does, and it runs far more often.
providers_apply_mix "$state_repo" "$state_dir" || true

mkdir -p "$state_dir" "$state_dir/reviews" "$workspace_root"
log_file="$state_dir/log.jsonl"                 # shared stream (limit-hit lives here)
review_log_file="$state_dir/review-log.jsonl"   # this pipeline's own operational stream
lock_file="$state_dir/review-lock.json"         # our own lock, not the cycle's lock.json
impl_lock_file="$state_dir/lock.json"           # the implementation pipeline's lock

# impl_cycle_running — is `agent-cycle.sh` holding this node right now?
#
# One definition, read by two callers with different jobs. The stand-down at
# "an implementation cycle is running" below uses it to decide whether to run
# at all; every stand-down *above* it uses it to decide whether this tick owns
# a node-second worth logging a `node-state` transition for
# (docs/reference/flow-schema.md, "A tick that owns no node-second emits
# nothing"). Those earlier
# ones exit before that check is ever reached, and each records a terminal
# state, so without this they would write the competing idle/`down` transition
# the same section calls actively wrong — over a timeline `agent-cycle.sh` is
# writing `producing` onto. `repository_review.defaults.not_before` in force is a
# steady state, not a race: on an installation using it, every review tick
# would do this, including the ones landing inside a live Implementer stage.
#
# Deliberately no staleness test, matching the check below it was lifted from:
# a lock whose pid is gone fails `kill -0` and reads as not-running, which is
# the only direction that matters here — over-reporting "running" would lose a
# transition permanently, under-reporting it merely restores today's behaviour.
impl_cycle_running() {
  local pid
  [[ -f "$impl_lock_file" ]] || return 1
  pid="$(jq -r '.pid // empty' "$impl_lock_file" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

# review_cycle_running — is a peer `review-cycle.sh` holding this node right
# now? The same question as `impl_cycle_running` above, asked of our own
# lock file instead of the implementation pipeline's.
#
# `"$pid" != "$$"` is what makes it *peer* detection rather than "is this
# lock held at all". Five of this function's six callers below run before
# `acquire_lock` (R2) ever writes `review-lock.json`, where any live pid is a
# peer by construction; the sixth — the usage-limit cooldown stand-down (3.1)
# — runs *after* it, over a lock file this process has just written its own
# pid into. Without the self-exclusion that site would suppress its
# `externally-blocked`/`usage-limit` transition on every tick, against
# nothing but itself.
#
# Same "err toward not-running" reasoning as `impl_cycle_running`, and for
# the same reason: over-reporting "running" loses a transition permanently,
# under-reporting merely restores today's behaviour. The self-exclusion errs
# that same safe way — a foreign-host lock whose pid happens to collide with
# ours reads as not-running rather than as a peer.
review_cycle_running() {
  local pid
  [[ -f "$lock_file" ]] || return 1
  pid="$(jq -r '.pid // empty' "$lock_file" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$pid" != "$$" ]] && kill -0 "$pid" 2>/dev/null
}

# suppress_node_state_if_peer_owns_node — the one line every stand-down that
# exits before the implementation-cycle check runs beside its own
# `set_node_state_terminal`. Cheap enough to call unconditionally: it opens
# one or two files that are usually absent. Suppresses against either peer —
# a live `agent-cycle.sh` or a live peer `review-cycle.sh` — since both write
# node-state onto the same shared per-node timeline this tick would otherwise
# clobber.
suppress_node_state_if_peer_owns_node() {
  if impl_cycle_running || review_cycle_running; then
    suppress_node_state_transitions
  fi
}

# Node identity, exactly as agent-cycle.sh stamps it: the id carries the
# machine's name (sanitised — it is also a directory name) with the pid last,
# and every event names the node, so multi-node records stay combinable.
node_name="${NODE_NAME:-$(hostname)}"
node_name="${node_name//[^A-Za-z0-9._-]/-}"
review_id="$(date -u +%Y%m%dT%H%M%SZ)-$node_name-$$"
review_date="$(date -u +%Y-%m-%d)"
review_dir="$state_dir/reviews/$review_id"
mkdir -p "$review_dir"

# --- Logging ---
# Operational events go to our own review-log.jsonl (keyed by review id), so
# the dashboard's log.jsonl parser is unaffected and the two pipelines stay
# separable. The envelope logic itself (the FIELDS contract, issue #361/#458)
# lives in lib/log-event.sh's log_event_append, shared with agent-cycle.sh;
# `review` is this pipeline's own id field.
log_event() { log_event_append "$review_log_file" review "$review_id" "$node_name" "$@"; }

# The one shared signal: a usage-limit hit is written to log.jsonl in the exact
# shape agent-cycle.sh's stand-down and the dashboard already read, so a limit
# hit in either pipeline stands both down. A single-line O_APPEND write is
# atomic even if the implementation pipeline appends concurrently; the
# `flock` below is for a different writer — `fleet_repair_log` (lib/fleet.sh),
# which takes the same lock around its own rename of `log.jsonl`, so this
# append can never land on the copy a NUL repair is about to discard (#1196).
log_shared_limit_hit() {
  local resume_at="$1" class="$2" reset_known="$3" ts provider="${stage_provider:-anthropic}" sanitized lock
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # Sanity assertion (requirement 10a, agent-ops#3023): a resume_at that is
  # not strictly after this event's own ts never reaches the log as a
  # cooldown — every reader downstream gates a retry on `resume_at > now`,
  # so one that reads as already elapsed the moment it is recorded would
  # never actually hold the stage back.
  if ! sanitized="$(limit_sanitize_resume_at "$resume_at" "$ts" "$limit_cooldown_default_hours")"; then
    log_event "warning" "$(jq -nc --arg r "$resume_at" --arg t "$ts" \
      '{detail: ("limit-hit resume_at " + $r + " was not strictly after its own ts " + $t + " — replaced with a safe cooldown instead (agent-ops#3023)")}')"
    # The replacement is this system's own guess, never the message's
    # stated reset — see lib/candidate-select.sh's copy of this comment for
    # why leaving `reset_known` true would suppress requirement 2.1b's own
    # probe and sleep the whole fallback on it.
    reset_known=false
  fi
  resume_at="$sanitized"
  lock="${log_file%/*}"
  [[ "$lock" == "$log_file" ]] && lock="."
  lock="$lock/.${log_file##*/}.lock"
  ( flock -w "${FLEET_LOG_LOCK_WAIT_SECONDS:-5}" 200 || exit 0
    jq -nc --arg ts "$ts" --arg cycle "$review_id" --arg node "$node_name" --arg r "$resume_at" --arg c "$class" --argjson k "$reset_known" --arg p "$provider" \
      '{ts: $ts, cycle: $cycle, node: $node, event: "limit-hit", resume_at: $r, class: $c, reset_known: $k, provider: $p}' >> "$log_file"
  ) 200>"$lock"
  # And to the fleet flag (extend-only, best-effort), so peers stand down now
  # rather than at their next state-sync fetch — REVIEW-PIPELINE-SPEC R3.
  fleet_limit_publish "$state_repo" "$state_dir" "$resume_at" "$class" "$reset_known" "$node_name" "" "$provider" \
    || log_event "warning" "$(jq -nc \
         '{detail: "could not publish fleet/limit.json — peers will pick the cooldown up from the log union instead"}')"
}

# Returns 0 (and logs limit-hit to the shared log) if the stage transcript shows
# a usage-limit / spend-cap phrase; 1 otherwise.
detect_and_log_limit_hit() {
  local out_file="$1" text resume_at class reset_known
  # Issue #3034: a `credits-required`(-standdown) kill is a refusal of one
  # *model*, never of the account — see lib/candidate-select.sh's copy of
  # this guard for why it must come ahead of the structured branch below,
  # whose own `rate_limit_info` would otherwise freeze the whole provider
  # over a refusal every other model on the account is untouched by.
  [[ "${stage_kill_reason:-}" != "credits-required" && "${stage_kill_reason:-}" != "credits-required-standdown" ]] \
    || return 1
  # The structured record first, on the same reasoning agent-cycle.sh gives at
  # its copy of this: it states a real reset time, and it is the only source
  # that exists at all for a stage stopped the moment the account refused —
  # such a stage never wrote a final message for the phrase matcher to read.
  if [[ -n "${stage_rate_limit_json:-}" ]] \
     && IFS=$'\t' read -r resume_at class reset_known \
          < <(limit_decide_structured "$stage_rate_limit_json" "$limit_cooldown_default_hours"); then
    log_shared_limit_hit "$resume_at" "$class" "$reset_known"
    return 0
  fi
  # Scoped per provider (issue #2135) — see lib/candidate-select.sh's copy
  # of this comment for why. `limit_phrase_provider` is a local, visible to
  # `limit_phrase_in` below via bash's dynamic scope.
  local limit_phrase_provider="${stage_provider:-anthropic}"
  limit_phrase_in "$out_file" "$out_file.stderr" || return 1
  # Confined to the matched phrase's own line(s), never the whole
  # stdout+stderr blob (agent-ops#3023) — see lib/candidate-select.sh's copy
  # of this comment for why.
  text="$(limit_narrow_to_phrase "$out_file" "$out_file.stderr")"
  IFS=$'\t' read -r resume_at class reset_known < <(limit_decide "$text" "$limit_cooldown_default_hours")
  log_shared_limit_hit "$resume_at" "$class" "$reset_known"
  return 0
}

extract_pr_url() {
  grep -oihE 'https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+' "$1" "$1.stderr" 2>/dev/null | tail -n1 || true
}

# Fallback for a stage that dies before emitting a parseable final message: the
# Reviewer-Agent writes the PR URL to this breadcrumb the moment it opens the
# PR (.git/ is never part of the tracked tree, so it can't leak into the diff).
# The stage owns the file (requirement 45e), so it is read through
# lib/stage-boundary.sh's `stage_breadcrumb_pr_url`: never through a link, and
# nothing but a pull-request URL comes back.
read_pr_url_breadcrumb() {
  stage_breadcrumb_pr_url "$1/.git/agent-ops-review-pr-url"
}

# Straight-parse the final message, else the last fenced ``` block regardless
# of its info string, else the earliest brace-opening line whose suffix parses
# as exactly one JSON value (identical to agent-cycle.sh's parser, where the
# full design note lives: a model sometimes prepends prose, and the object it
# then leaves bare at the end — or fences without a `json` tag — must not be
# the one fatal shape). test/extract-json-result.test.sh holds the two copies
# and scripts/publish-dashboard.sh's jq port to the same algorithm.
extract_json_result() {
  local text="$1" block line_no suffix
  if jq empty <<<"$text" >/dev/null 2>&1; then
    jq -c '.' <<<"$text"
    return 0
  fi
  block="$(awk '
    /^```[A-Za-z0-9_-]*[[:space:]]*$/ {
      if (in_block) { last=capture; in_block=0 } else { capture=""; in_block=1 }
      next
    }
    in_block { capture = capture $0 "\n" }
    END { printf "%s", last }
  ' <<<"$text")"
  if [[ -n "$block" ]] && jq empty <<<"$block" >/dev/null 2>&1; then
    jq -c '.' <<<"$block"
    return 0
  fi
  while IFS=: read -r line_no _; do
    suffix="$(tail -n "+$line_no" <<<"$text")"
    if jq -es 'length == 1' <<<"$suffix" >/dev/null 2>&1; then
      jq -c '.' <<<"$suffix"
      return 0
    fi
  done < <(grep -n '^[[:space:]]*{' <<<"$text" || true)
  return 1
}

dump_stage_output() {
  local out_file="$1"
  cat "$out_file"
  [[ -s "$out_file.stderr" ]] && cat "$out_file.stderr" >&2
  # See agent-cycle.sh's dump_stage_output: an empty stderr file must not
  # become the return value that a `(( ONCE )) && …` call site hands set -e.
  return 0
}

# --- Cleanup (always runs on exit) ---
lock_acquired=0
clone_dir=""
cleanup() {
  local exit_code=$?
  # A signal landing mid-cleanup must not re-enter the handler over a run
  # that is already writing its record (R7a).
  trap '' TERM INT HUP
  # Through lib/stage-boundary.sh, as every removal of a clone a stage has
  # had is (requirement 45e).
  if [[ -n "$clone_dir" && -d "$clone_dir" ]]; then
    stage_workspace_remove "$clone_dir"
  fi
  # The fleet-log snapshot (`union_log`): scratch with this run's lifetime,
  # read by nothing past this point, and removed by the run that wrote it
  # rather than counted out later by `state_local_streams_retained` — see
  # agent-cycle.sh's own cleanup (agent-ops#1826). Guarded because a run can
  # end before the snapshot is taken.
  [[ -z "${union_log:-}" ]] || rm -f -- "$union_log" || true
  # node-state (docs/reference/flow-schema.md, D21): logged last, same reasoning as
  # agent-cycle.sh's own finalize_node_state_for_cycle — nothing in this
  # pipeline's own cleanup runs after this point, but the call is placed
  # here rather than at the exit sites for symmetry with that one.
  finalize_node_state_for_review
  log_event "review-end" "$(jq -nc --argjson rc "$exit_code" '{exit_code: $rc}')"
  if [[ "$lock_acquired" == "1" ]]; then
    rm -f "$lock_file"
  fi
  # Per-stage health snapshot for this pipeline's one real stage (agent-ops#996,
  # docs/spec/review/requirements.md R19; the implementation pipeline's own
  # equivalent is issue #662/lib/stage-health.sh, and agent-cycle.sh's own
  # call beside its own state-sync push is the direct precedent for this
  # one): recomputed from this run's own $review_log_file — which already
  # carries every `review-stage-end`/`review-attempt-failed` event this run
  # logged — into its own `.review-stage-health.json`, never the
  # implementation pipeline's `.stage-health.json` (see
  # stage_health_write_status's own STATUS_FILENAME comment for why). Written
  # before the state-sync push below, so that push's own heartbeat carries
  # this run's fresh verdict rather than the previous one's. Best-effort like
  # the dashboard refresh beside it: never affects this run's own exit code.
  stage_health_write_status "$state_dir" "$review_log_file" "" "" "" '["project-reviewer"]' \
    review-stage-end review-attempt-failed .review-stage-health.json || true
  # Publish this node's state to the fleet, once the review is fully recorded
  # (R2c) — its own `nodes/<NODE_NAME>` branch, so there is nothing another
  # node's push could overwrite and nothing to gate.
  timeout 300 "$SCRIPT_DIR/scripts/state-sync.sh" push || true
  # Refresh the local monitoring dashboard. Fully isolated and time-bounded: a
  # failure or slow gh call here must never affect this run's outcome.
  if [[ -x "$SCRIPT_DIR/scripts/publish-dashboard.sh" ]]; then
    timeout -k 10 120 "$SCRIPT_DIR/scripts/publish-dashboard.sh" >/dev/null 2>&1 || true
  fi
  # This run's scratch directory (lib/scratch.sh) goes last: the state-sync
  # push and the hook publish above made their own inside it.
  scratch_release
  exit "$exit_code"
}
trap cleanup EXIT

# --- Signals (R7a; the implementation spec's requirement 9c sets out the
#     rationale at length) ---
# A stale-lock takeover TERMs this run's whole process group, an operator
# stops a container, a `--once` run is interrupted at the terminal. Untrapped,
# any of them ends bash with no `review-attempt-failed`, no `review-end`, no
# claim release — and the Reviewer-Agent's own process group, which `set -m`
# detached from ours, reviewing on for a run that is already dead.
#
# Same order as agent-cycle.sh's handler, for the same reasons: stop the stage
# (KILL — the signaller's patience is unknown), land the event (a local file
# append), release the claim time-bounded, and exit through `exit` so
# `review-end` reports 128+n.
stage_pid=""
stage_name=""
signal_claim_slug=""
signal_claim_branch=""
signal_claim_safe=""
on_signal() {  # on_signal NAME NUM
  local name="$1" num="$2" actor
  trap '' TERM INT HUP
  if [[ -n "$stage_pid" ]] && kill -0 "$stage_pid" 2>/dev/null; then
    kill -KILL "-$stage_pid" 2>/dev/null || true
  fi
  actor="${stage_name:-cycle}"
  log_event "review-attempt-failed" "$(jq -nc \
    --arg r "$signal_claim_slug" --arg s "$actor" \
    --arg d "$actor terminated by SIG$name" \
    '(if $r == "" then {} else {repo: $r} end) + {stage: $s, detail: $d}')"
  if [[ -n "$signal_claim_branch" ]]; then
    # no-pr is safe even when the model had already raised its PR:
    # lib/claim.sh keeps the ref whenever it has moved or an open PR uses it.
    claim_release_timeout=8
    release_review_claim "$signal_claim_slug" "$signal_claim_branch" "$signal_claim_safe" no-pr
  fi
  exit "$(( 128 + num ))"
}
trap 'on_signal TERM 15' TERM
trap 'on_signal INT 2'  INT
trap 'on_signal HUP 1'  HUP

# --- Workspace safety assertion (requirement 6) ---
assert_in_workspace() {
  local dir="$1"
  case "$dir" in
    "$workspace_root"/*) return 0 ;;
    *)
      echo "review-cycle: refusing to launch a stage outside workspace_root: $dir" >&2
      exit 1
      ;;
  esac
}

# `run_model_stage` — the stage launcher, its wall-clock cap and its
# process-group kill — comes from lib/stage-run.sh, sourced at the top of this
# script. It used to be a second copy of agent-cycle.sh's, kept in step by
# hand; R7b is the requirement that there is now one of it. This pipeline's
# prompt is far short of the argv cap that copy existed to dodge, which is
# exactly why sharing matters: the smaller prompt is the one that would sit
# broken longest before anyone noticed.

log_event "review-start" "$(jq -nc --argjson once "$([[ $ONCE == 1 ]] && echo true || echo false)" \
  --argjson dry_run "$([[ $DRY_RUN == 1 ]] && echo true || echo false)" '{once: $once, dry_run: $dry_run}')"

# --- The switch (R2a) ---
# Shared with agent-cycle.sh via lib/toggle.sh and checked before the lock, for
# the same reasons given there. This pipeline honours the switch but never sets
# it: `agent-cycle.sh --disable` is the one way in, so there is one writer and
# one record.
#
# Why a *shared* switch rather than one per pipeline: the hazard the switch
# exists for is an agent editing the agent-ops working tree, and this script
# runs out of that same tree and sources that same lib/. An agent that disabled
# only the implementation pipeline and then started editing lib/limit-detect.sh
# would have left the review pipeline free to fire mid-edit and read half of it.
#
# The expired case is left for agent-cycle.sh to clear and log. This pipeline
# runs on its own configured cadence
# (`repository_review.defaults.min_days_between_reviews`); letting it clear a
# switch would mean the event that explains why cycles resumed could land
# days after they did.
#
# Stands down for `mode: "drain"` exactly as for a plain stop (requirement
# 2.9): a drain's whole point is finishing already-open pull requests, and
# this pipeline never opens one of its own — every review it starts is new
# work by construction, so there is nothing for it to finish and no reason to
# distinguish the two modes here the way agent-cycle.sh's own 2.2a-adjacent
# narrowing must. `.state == "disabled"` already reads true for a `mode:
# "drain"` record exactly as for a `mode: "stop"` one (mode is an orthogonal
# field on the same record, requirement 2.3d), so no extra check is needed —
# only the log line below names which mode it was, for a reader of the log
# wondering why a drain — nominally about letting existing work finish —
# also stood this pipeline down entirely.
review_switch_state="$(toggle_state "$state_dir")"
if [[ "$(jq -r '.state' <<<"$review_switch_state")" == "disabled" ]]; then
  review_switch_record="$(jq -c '.record' <<<"$review_switch_state")"
  log_event "review-stand-down" "$(jq -nc \
    --arg r "$(toggle_mode "$review_switch_record") mode: $(toggle_describe "$review_switch_record")" \
    '{reason: $r, cause: "disabled-node"}')"
  set_node_state_terminal down disabled-node
  suppress_node_state_if_peer_owns_node
  (( ONCE )) && echo "review-cycle: the pipeline is disabled or draining — agent-cycle.sh --status for detail" >&2
  exit 0
fi

# The fleet switch (requirement 2.3a), honoured on the same terms: this
# pipeline stands down for it but never sets or clears it — an expired fleet
# flag, like an expired local one, is agent-cycle.sh's to clear and log.
# Mode is unchecked here for the same reason as above: this pipeline stands
# down under either.
fleet_review_switch="$(fleet_disabled_state "$state_repo" "$state_dir")"
if [[ "$(jq -r '.state' <<<"$fleet_review_switch")" == "disabled" ]]; then
  fleet_review_switch_record="$(jq -c '.record' <<<"$fleet_review_switch")"
  log_event "review-stand-down" "$(jq -nc \
    --arg r "fleet switch, $(toggle_mode "$fleet_review_switch_record") mode: $(toggle_describe "$fleet_review_switch_record")" \
    '{reason: $r, cause: "disabled-fleet"}')"
  set_node_state_terminal down disabled-fleet
  suppress_node_state_if_peer_owns_node
  (( ONCE )) && echo "review-cycle: the fleet switch is set (disabled or draining) — agent-cycle.sh --enable clears it everywhere" >&2
  exit 0
fi

# --- The dated stand-down (R3.3) ---
# `repository_review.defaults.not_before` holds a timestamp before which no
# review may start. It exists for the case the switch above cannot express:
# the operator wants the review pipeline held off until a date, and wants the
# implementation pipeline to carry on meanwhile. The switch is deliberately
# shared between both pipelines (see its comment), so reaching for it here
# would stop the cycles too — a far bigger stand-down than "not this week's
# review".
#
# Checked before the lock, like the switches, and for the same reason: a review
# that must not start should not take a lock, however briefly, that a roll would
# then defer for. This is the installation-wide value only — a repository's own
# `not_before` override (issue #342) is resolved separately, per
# repository, into repository_review_repos_json above, and is checked again
# inside skip_reason (R4) once the cycle is under way; that lets an override
# hold one repository off *longer* than this value, but not escape it while it
# is in force.
#
# Self-expiring by construction, which is the whole point of a timestamp over a
# raised `min_days_between_reviews`: the latter has to be put back by hand, and
# a cadence quietly left throttled is the kind of thing nobody notices for
# weeks. An unparseable value stands the pipeline down rather than running
# through it — the operator plainly meant to hold reviews off, and guessing
# otherwise spends the quota they were protecting.
if [[ -n "$review_not_before" ]]; then
  not_before_epoch="$(date -d "$review_not_before" +%s 2>/dev/null || echo "")"
  now_epoch="$(date +%s)"
  if [[ -z "$not_before_epoch" ]]; then
    log_event "review-stand-down" "$(jq -nc --arg r \
      "repository_review.defaults.not_before is set to an unparseable value ($review_not_before) — standing down rather than guessing" \
      '{reason: $r, cause: "no-demand"}')"
    set_node_state_terminal idle-without-demand no-demand
    suppress_node_state_if_peer_owns_node
    (( ONCE )) && echo "review-cycle: repository_review.defaults.not_before ($review_not_before) is not a date this system can parse" >&2
    exit 0
  fi
  if (( now_epoch < not_before_epoch )); then
    log_event "review-stand-down" "$(jq -nc --arg r "repository_review.defaults.not_before: no review before $review_not_before" \
      --arg nb "$review_not_before" '{reason: $r, not_before: $nb, cause: "no-demand"}')"
    set_node_state_terminal idle-without-demand no-demand
    suppress_node_state_if_peer_owns_node
    (( ONCE )) && echo "review-cycle: standing down until $review_not_before (repository_review.defaults.not_before)" >&2
    exit 0
  fi
fi

# --- The dated stand-down, tier two: every configured repo held (R3.3) ---
# The check above reads only `repository_review.defaults.not_before` — the
# installation-wide gate a repository with no override inherits. A
# repository can also be held individually, on its own `not_before` override
# (issue #342), already resolved into repository_review_repos_json above.
# When `defaults.not_before` itself does not trip the check above — absent,
# or already past — but *every* configured repository is still individually
# held (each one's own resolved not_before, override or inherited default,
# is future or unparseable), there is nothing this run could review, and
# taking the lock only to have R4's skip-guard skip every repository once the
# cycle is under way would hold it for nothing. Vacuous only in the direction
# that cannot false-positive: no repository configured at all means nothing
# for this gate to ever hold back, not that everything is held, so it does
# not stand the run down on an empty repository_review.repos.
if [[ "$(jq 'length' <<<"$repository_review_repos_json")" != "0" ]]; then
  now_epoch="$(date +%s)"
  all_repos_held=1
  while IFS= read -r held_not_before; do
    if [[ -z "$held_not_before" ]]; then
      all_repos_held=0
      break
    fi
    held_epoch="$(date -d "$held_not_before" +%s 2>/dev/null || echo "")"
    if [[ -n "$held_epoch" ]] && (( now_epoch >= held_epoch )); then
      all_repos_held=0
      break
    fi
  done < <(jq -r '.[].not_before' <<<"$repository_review_repos_json")
  if (( all_repos_held )); then
    log_event "review-stand-down" "$(jq -nc --argjson repos \
      "$(jq -c '[.[] | {slug, not_before}]' <<<"$repository_review_repos_json")" \
      '{reason: "every configured repository'"'"'s own not_before holds it off (issue #342)", repos: $repos, cause: "no-demand"}')"
    set_node_state_terminal idle-without-demand no-demand
    suppress_node_state_if_peer_owns_node
    (( ONCE )) && echo "review-cycle: standing down — every configured repository's own not_before (issue #342) holds it off" >&2
    exit 0
  fi
fi

# --- Lock (R2) ---
acquire_lock() {
  if [[ -f "$lock_file" ]]; then
    local pid started_at host
    pid="$(jq -r '.pid // empty' "$lock_file" 2>/dev/null || true)"
    started_at="$(jq -r '.started_at // empty' "$lock_file" 2>/dev/null || true)"
    host="$(jq -r '.host // empty' "$lock_file" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      local started_epoch now_epoch age_sec pgid
      started_epoch="$(date -d "$started_at" +%s 2>/dev/null || echo 0)"
      now_epoch="$(date +%s)"
      age_sec=$(( now_epoch - started_epoch ))
      if [[ -n "$host" && "$host" != "${HOSTNAME:-}" ]]; then
        # A pid is only meaningful in the PID namespace that minted it. This
        # lock's `host` names a different container, so its incarnation is
        # gone by construction — take it over without asking `kill -0`,
        # which would be answering about an unrelated process in ours (#130
        # fixed the same confusion in the watchtower hook).
        log_event "warning" "$(jq -nc --arg d "foreign review lock from pid $pid on host $host (age ${age_sec}s) taken over" '{detail: $d}')"
      else
        local stale_after_sec
        stale_after_sec="$lock_stale_after_sec"
        if kill -0 "$pid" 2>/dev/null && (( age_sec < stale_after_sec )); then
          log_event "review-skipped" "$(jq -nc --arg d "review lock held by pid $pid, age ${age_sec}s" '{detail: $d}')"
          # node-state (docs/reference/flow-schema.md, D21): a skipped tick is not a
          # state — see agent-cycle.sh's own `cycle-skipped` site and
          # suppress_node_state_transitions' header.
          suppress_node_state_transitions
          # Nor a record: the directory holds only the snapshot taken above,
          # and it would take a `state_local_streams_retained` slot from a
          # run that did something — see agent-cycle.sh's own skip site
          # (agent-ops#1826).
          rm -rf -- "$review_dir"
          exit 0
        fi
        if kill -0 "$pid" 2>/dev/null; then
          pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
          if [[ -n "$pgid" ]]; then
            # TERM first, so the doomed run's own handler (R7a; implementation
            # spec requirement 9c) can log its record and release its claim;
            # KILL only after a grace sized to that handler's worst case.
            # Polled rather than slept: a run that records and exits in one
            # second costs one second.
            kill -TERM "-$pgid" 2>/dev/null || true
            local grace_waited=0
            while (( grace_waited < 20 )) && kill -0 "$pid" 2>/dev/null; do
              sleep 1
              grace_waited=$(( grace_waited + 1 ))
            done
            if kill -0 "$pid" 2>/dev/null; then
              kill -KILL "-$pgid" 2>/dev/null || true
            fi
          fi
        fi
        log_event "warning" "$(jq -nc --arg d "stale review lock from pid $pid (age ${age_sec}s) taken over" '{detail: $d}')"
      fi
    fi
  fi
  # `host` names the container (PID namespace) the pid is meaningful in — see
  # agent-cycle.sh's acquire_lock and issue #130.
  jq -n --argjson pid "$$" --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg host "${HOSTNAME:-}" \
    '{pid: $pid, started_at: $started_at, host: $host}' > "$lock_file"
  lock_acquired=1
}
# --- The fleet's memory (R2c) ---
# No lease: per-item claims (IMPLEMENTATION-PIPELINE-SPEC requirement 17a)
# keep nodes off each other's work. What the review shares with the fleet is
# the event stream — the union of every node's shared log, snapshotted once
# here so the usage-limit checks below see a limit *any* node hit (they all
# spend one Claude account).
#
# Taken before the lock, as agent-cycle.sh does and for the same reason: this
# pipeline's lock threshold is derived from the stage budgets, which are
# derived from this stream (requirement 4f).
peers_dir="$(fleet_peers_dir "$workspace_root")"
union_log="$review_dir/.fleet-log.jsonl"
# A peer that has not repaired its own log yet — or history replicated before
# it did — can still hand this node a NUL-holed or spliced line;
# `fleet_logs` takes it apart before its sort, so nothing below repairs the
# snapshot (agent-ops#794, #2037). A union that could not be built is logged
# as a `warning`, and the usage-limit read below treats it exactly as a read
# that failed: fleet/limit.json decides alone.
union_build_ok=1
union_build_err="$(fleet_logs "$state_dir" "$peers_dir" log.jsonl 2>&1 > "$union_log")" \
  || { log_event "warning" "$(jq -nc --arg d "the fleet log union could not be built; the usage-limit stand-down reads fleet/limit.json alone: ${union_build_err:0:500}" '{detail: $d}')"
       union_build_ok=0; }

# What the Reviewer-Agent is allowed this run (requirement 4f), and — derived
# from it — how long this pipeline's own lock may be held. The review lock has
# always been the longer of the two, because a full review is long; now it is
# longer *by derivation* rather than by a number someone chose.
stage_budget_settings_json="$(stage_budget_settings "$(cat "$CONFIG_FILE" 2>/dev/null || printf '{}')")"
stage_budget_json="$(stage_budget_table \
  "$(stage_budget_observations < "$union_log")" "$stage_budget_settings_json")"
# The lock is shared by every repository this run might touch, so its
# derivation takes the *widest* override configured across all of them — the
# per-repository override used for a single repository's own stage_budget_resolve
# call (inside review_one, below) is resolved separately, from that
# repository's own entry in repository_review_repos_json.
lock_budget_overrides="$(jq -nc --argjson repos "$repository_review_repos_json" '
  { backstop:    ([$repos[] | .timeout_review    | select(. != null)] | if length > 0 then max else null end),
    inactivity:  ([$repos[] | .inactivity_review | select(. != null)] | if length > 0 then max else null end) }')"
lock_stale_after_sec="$(jq -nr --argjson t "$stage_budget_json" \
  --argjson o "$lock_budget_overrides" --argjson priors "$STAGE_BUDGET_PRIORS" \
  --argjson configured "$lock_stale_configured_hours" \
  --argjson repos "$repository_review_repos_json" '
    ([ ($priors["project-reviewer"].backstop // 0),
       ($o.backstop // empty),
       ((($t.cells // {}) | to_entries[]
         | select(.value.actor == "project-reviewer") | .value.backstop_min) // empty) ]
     | map(select(type == "number")) | max) as $cap
    # Every configured repository could be reviewed back to back inside one
    # lock, which is why this multiplies the widest single cap by their count
    # rather than taking it as given — floored at one, so a single-repository
    # installation is unaffected.
    | ([($repos | length), 1] | max) as $repo_count
    | ((($cap * $repo_count) + 30) * 60) as $derived
    | ([$derived, ($configured * 3600)] | max | ceil)' 2>/dev/null || printf 21600)"

# Reclaim the workspaces of runs that never cleaned up (agent-ops#605), on the
# same terms and for the same reason as agent-cycle.sh's own call: the review
# cycle clones into the same `workspace_root` and loses its clones to a kill
# in exactly the same way. Its window is its own — the review lock is derived
# from the Reviewer's budget times the repository count, which is wider than a
# cycle's — and both are floored at 24 h, so whichever of the two pipelines
# runs first cannot reap a workspace the other is still working in.
workspace_reap_json="$(workspace_reap_summary "$workspace_root" \
  "$(workspace_reap_window "$lock_stale_after_sec")" || printf '{"reaped":0}')"
if [[ "$(jq -r '.reaped // 0' <<<"$workspace_reap_json" 2>/dev/null || printf 0)" != "0" ]]; then
  log_event "workspaces-reaped" "$workspace_reap_json"
fi

acquire_lock

# --- Stand-down checks (R3) ---
# 3.1 Usage-limit cooldown, exactly as agent-cycle.sh 2.1: the log union (as
# fresh as the last fetch) and fleet/limit.json (read live), later resume wins.
#
# Deliberately fleet-wide, not scoped to any one provider (issue #2135): no
# repo has been chosen yet, so there is no single model's provider to check
# here, and this pipeline's own `repository_review.repos[]` can each resolve
# to a different one. Fleet-wide is the conservative direction — it can only
# stand this run down when a narrower check would have let it proceed, never
# the reverse — and the R6 re-check inside the per-repo loop below is what
# actually scopes the stand-down per repo's own resolved provider, skipping
# just the repos whose provider is frozen rather than the whole run.
#
# The union read skips a line that does not parse and fails only when it
# could not read at all; that is logged as a `warning` and leaves the flag
# carrier to decide alone, rather than ending the run under `set -e` or
# passing for "no limit in force" unremarked (agent-ops#2037). A union that
# could not be built (`union_build_ok`, reported where it was built) is not
# read at all, for the same reason.
union_record=""
if (( union_build_ok )) && [[ -s "$union_log" ]]; then
  union_record="$(limit_union_record < "$union_log" 2>&1)" \
    || { log_event "warning" "$(jq -nc --arg d "the fleet log union could not be read for the usage-limit stand-down; fleet/limit.json decides alone: ${union_record:0:500}" '{detail: $d}')"
         union_record=""; }
fi
governing="$(limit_later_record "$union_record" "$(fleet_flag_fetch "$state_repo" "$state_dir" limit)")"
[[ -n "$governing" ]] || governing='{}'
resume_at="$(jq -r '.resume_at // empty' <<<"$governing" 2>/dev/null || true)"
resume_epoch=0
if [[ -n "$resume_at" ]]; then
  resume_epoch="$(date -d "$resume_at" +%s 2>/dev/null || echo 0)"
fi
now_epoch="$(date +%s)"
if (( resume_epoch > now_epoch )); then
  log_event "review-stand-down" "$(jq -nc --arg r "usage-limit cooldown $(limit_describe "$resume_at" \
    "$(jq -r '.class // "other"' <<<"$governing" 2>/dev/null || echo other)" \
    "$(limit_reset_known "$governing")")" '{reason: $r, cause: "usage-limit"}')"
  set_node_state_terminal externally-blocked usage-limit
  suppress_node_state_if_peer_owns_node
  exit 0
fi

# 3.2 Defer to a running implementation cycle: if lock.json is held by a LIVE
#     process, stand down (two heavy claude runs must not overlap on one quota).
if impl_cycle_running; then
  impl_pid="$(jq -r '.pid // empty' "$impl_lock_file" 2>/dev/null || true)"
  # No node-state transition here, deliberately (docs/reference/flow-schema.md,
  # "Node time-state record", "A tick that owns no node-second emits
  # nothing"): this node is not idle — agent-cycle.sh is actively running on
  # it right now, and that process's own node-state events are already the
  # authoritative record for this instant. Emitting a competing idle
  # transition from this pipeline would corrupt the shared per-node timeline
  # the fold reconstructs. Every stand-down above exits before reaching here
  # and calls `suppress_node_state_if_peer_owns_node` for the same reason.
  log_event "review-stand-down" "$(jq -nc --arg r "implementation cycle running (pid $impl_pid)" '{reason: $r, cause: "peer-pipeline-busy"}')"
  suppress_node_state_transitions
  # The same tick-that-did-nothing as the review-lock skip in `acquire_lock`,
  # and the same reason its directory goes (agent-ops#1826).
  rm -rf -- "$review_dir"
  exit 0
fi

# node-state (docs/reference/flow-schema.md, D21): here, past every ending that owns no
# node-second — see agent-cycle.sh's own comment beside `acquire_lock`, and
# the stand-down immediately above, which is silent for the same reason.
log_node_state_transition overhead

# --- Repo selection (--repo filter) ---
if [[ -n "$REPO_FILTER" ]]; then
  repos_json="$(jq -c --arg f "$REPO_FILTER" \
    '[.[] | select(.slug == $f or (.slug | endswith("/" + $f)))]' <<<"$repository_review_repos_json")"
  if [[ "$(jq 'length' <<<"$repos_json")" == "0" ]]; then
    echo "review-cycle: --repo '$REPO_FILTER' matches no configured review repo" >&2
    exit 64
  fi
else
  repos_json="$repository_review_repos_json"
fi

# --- Per-repo skip-guard (R4) ---
# Echoes the reason to skip (a non-empty string) or nothing (proceed). Every
# tunable this reads is that repository's own resolved value — its override in
# repository_review.repos, or repository_review.defaults otherwise (issue #342)
# — passed in rather than read off a global, since none of them is
# installation-wide any more.
skip_reason() {
  local slug="$1" default_branch="$2" pr_label="$3" min_days="$4" not_before="$5" report_directory="$6" \
        min_prs="$7" \
        open_prs recent_date days not_before_epoch now_epoch merged_prs
  # A repository's own `not_before` (its override, or repository_review.defaults'
  # own value — the same one already checked once, cycle-wide, before the lock
  # above) is checked again here so an override can hold this one repository
  # off for longer than the installation-wide value.
  if [[ -n "$not_before" ]]; then
    not_before_epoch="$(date -d "$not_before" +%s 2>/dev/null || echo "")"
    now_epoch="$(date +%s)"
    if [[ -z "$not_before_epoch" ]]; then
      printf 'not_before is set to an unparseable value (%s) — standing down rather than guessing' "$not_before"
      return 0
    fi
    if (( now_epoch < not_before_epoch )); then
      printf 'not_before: no review before %s' "$not_before"
      return 0
    fi
  fi
  # `--limit 1`, because the test below is "is there one?", not "how many?".
  # Left unstated, `gh` asks for 30 and GitHub bills for the slots requested
  # rather than the rows returned (lib/github-limit.sh). Truncation is not a
  # risk in either form here — a listing capped at any positive number still
  # answers this question correctly — so the smallest listing that can answer
  # it is the right one.
  open_prs="$(gh pr list -R "$slug" --state open --label "$pr_label" --limit 1 --json number --jq 'length' 2>/dev/null || echo 0)"
  if [[ "$open_prs" =~ ^[0-9]+$ ]] && (( open_prs > 0 )); then
    printf 'an open %s PR already exists' "$pr_label"
    return 0
  fi
  recent_date="$(most_recent_review_date "$slug" "$default_branch" "$report_directory")"
  if [[ -n "$recent_date" ]]; then
    days="$(days_since "$recent_date")"
    if [[ "$days" =~ ^[0-9]+$ ]] && (( days < min_days )); then
      printf 'last review (%s) is %s day(s) old (< %s)' "$recent_date" "$days" "$min_days"
      return 0
    fi
    merged_prs="$(merged_pr_count_since "$slug" "$default_branch" "$recent_date")"
    if [[ "$merged_prs" =~ ^[0-9]+$ ]] && (( merged_prs < min_prs )); then
      printf 'only %s PR(s) merged into %s since last review (%s) (< %s)' \
        "$merged_prs" "$default_branch" "$recent_date" "$min_prs"
      return 0
    fi
  fi
  return 0
}

# Most recent report directory's own date on the default branch, as a bare
# YYYY-MM-DD (or empty) — REPORT_DIRECTORY (this repository's own resolved
# report_directory, or REPORT_DIRECTORY_DEFAULT when neither it nor
# repository_review.defaults.report_directory is configured) is a GNU date(1)
# format string; lib/report-directory.sh resolves which of its past instances
# exist on the default branch. Degrades to empty on any discovery failure
# (no report directory ever written, an unreadable repository), the same as
# the fixed-layout lookup this generalises.
#
# This guard deliberately declines the degraded-read signal
# `report_directory_most_recent` offers (issue #1024): a listing that failed
# and one that found nothing both mean "no date to compare against", and the
# checks below already treat an empty date as "nothing known, proceed". The
# trailing `|| true` is what *declines* it rather than inheriting it — under
# `set -o pipefail` the walk's nonzero status would otherwise reach the
# pipeline and, through this function's own return value, whatever errexit
# context the caller is in. A caller that wants the distinction must ask
# report_directory_most_recent for it directly.
most_recent_review_date() {
  local slug="$1" default_branch="$2" report_directory="${3:-$REPORT_DIRECTORY_DEFAULT}"
  [[ -n "$report_directory" ]] || report_directory="$REPORT_DIRECTORY_DEFAULT"
  report_directory_most_recent "$slug" "$default_branch" "$report_directory" | cut -f1 || true
}

# Count of pull requests merged into default_branch on or after since_date —
# a single `search/issues` request, no pagination, mirroring why the
# open-PR check above uses `--limit 1`: the question is "how many", answered
# in one call, not "which ones". `-X GET` is required: `gh api` defaults to
# POST whenever `-f` parameters are given, and `/search/issues` only accepts
# GET, so without it every call 404s. Does not degrade to empty on failure:
# `gh` writes a non-2xx response's JSON error body to stdout (only its own
# summary line goes to stderr), which `--jq` leaves unfiltered on a non-2xx
# reply, so a failed call instead returns that multi-line JSON blob — it is
# skip_reason's own `^[0-9]+$` guard on the result, not this function, that
# keeps a failure from being misread as a PR count.
merged_pr_count_since() {
  local slug="$1" default_branch="$2" since_date="$3"
  gh api -X GET search/issues -f q="repo:$slug is:pr is:merged base:$default_branch merged:>=$since_date" \
    --jq '.total_count' 2>/dev/null || true
}

days_since() {
  local date_str="$1" then_epoch now_epoch
  then_epoch="$(date -d "$date_str" +%s 2>/dev/null || echo 0)"
  now_epoch="$(date +%s)"
  (( then_epoch == 0 )) && { echo 99999; return; }
  echo $(( (now_epoch - then_epoch) / 86400 ))
}

# Resolve default branch + skip decision for each repo up front. `entry`
# already carries this repository's own resolved model, pr_label,
# branch_prefix, min_days_between_reviews, min_prs_between_reviews,
# not_before, report_directory, timeout_review and inactivity_review
# (repository_review_repos_json above) — review_one reads them straight off
# `to_review_json` rather than re-deriving anything.
to_review_json="[]"
while IFS= read -r entry; do
  slug="$(jq -r '.slug' <<<"$entry")"
  entry_pr_label="$(jq -r '.pr_label' <<<"$entry")"
  entry_min_days="$(jq -r '.min_days_between_reviews' <<<"$entry")"
  entry_min_prs="$(jq -r '.min_prs_between_reviews' <<<"$entry")"
  entry_not_before="$(jq -r '.not_before // ""' <<<"$entry")"
  entry_report_directory="$(jq -r '.report_directory // ""' <<<"$entry")"
  [[ -n "$entry_report_directory" ]] || entry_report_directory="$REPORT_DIRECTORY_DEFAULT"
  default_branch="$(gh api "repos/$slug" --jq '.default_branch' 2>/dev/null || echo "main")"
  reason="$(skip_reason "$slug" "$default_branch" "$entry_pr_label" "$entry_min_days" "$entry_not_before" "$entry_report_directory" "$entry_min_prs")"
  if [[ -n "$reason" ]]; then
    log_event "review-skipped" "$(jq -nc --arg r "$slug" --arg d "$reason" '{repo: $r, detail: $d}')"
    (( ONCE || DRY_RUN )) && echo "skip $slug — $reason"
    continue
  fi
  full_entry="$(jq -c --arg db "$default_branch" --arg rd "$entry_report_directory" \
    '. + {default_branch: $db, report_directory: $rd}' <<<"$entry")"
  to_review_json="$(jq -c --argjson e "$full_entry" '. + [$e]' <<<"$to_review_json")"
  (( ONCE || DRY_RUN )) && echo "review $slug (base $default_branch)"
done < <(jq -c '.[]' <<<"$repos_json")

if (( DRY_RUN )); then
  jq . <<<"$to_review_json"
  exit 0
fi

# --- Per-repo review (R5), sequential ---

# release_review_claim <slug> <branch> <safe> no-pr|have-pr
# Mirrors agent-cycle.sh's release hooks (implementation spec 17a): "have-pr"
# drops only the registry entry — the PR supersedes the claim and the branch
# is its head; "no-pr" releases fully, and lib/claim.sh deletes the ref only
# if it still points where the claim left it AND no open PR uses it, so a
# review the model pushed before failing is never deleted.
#
# `claim_release_timeout` follows agent-cycle.sh's convention: 0 (unbounded)
# for every ordinary release, a small bound when the signal handler (R7a) is
# the caller and runs on borrowed time. Clearing the signal globals here, in
# the one funnel every release passes through, is what keeps the handler from
# releasing a claim this run had already let go.
claim_release_timeout=0
release_review_claim() {
  local slug="$1" branch="$2" safe="$3" mode="$4"
  if [[ "$mode" == "have-pr" ]]; then
    timeout "$claim_release_timeout" "$SCRIPT_DIR/lib/claim.sh" release file "$slug" "$branch" \
      >>"$review_dir/claim-$safe.log" 2>&1 || true
  else
    timeout "$claim_release_timeout" "$SCRIPT_DIR/lib/claim.sh" release branch "$slug" "$branch" \
      >>"$review_dir/claim-$safe.log" 2>&1 || true
  fi
  signal_claim_slug=""
  signal_claim_branch=""
  signal_claim_safe=""
}

review_one() {
  local entry="$1"
  local slug default_branch model pr_label branch_prefix report_directory_format report_dir
  slug="$(jq -r '.slug' <<<"$entry")"
  default_branch="$(jq -r '.default_branch' <<<"$entry")"
  # This repository's own resolved settings (issue #342) — its override
  # in repository_review.repos, or repository_review.defaults otherwise. Already
  # validated (the model-id sweep before the lock, above), so this is a
  # straight re-derivation rather than a fresh check.
  model_key_load_into model "$(jq -r '.model_key' <<<"$entry")" "$(jq -r '.model' <<<"$entry")"
  pr_label="$(jq -r '.pr_label' <<<"$entry")"
  branch_prefix="$(jq -r '.branch_prefix' <<<"$entry")"
  # `entry.report_directory` is already fallback-applied (the pre-loop
  # resolution above), so this is a straight read, not a re-derivation.
  report_directory_format="$(jq -r '.report_directory' <<<"$entry")"
  # Derived from review_date (pinned once at script start), never a fresh
  # `date -u` call here: repos are reviewed sequentially and a run can cross
  # midnight UTC, which would otherwise write a later repo's report set into
  # a folder dated a day after its own branch, claim and PR title.
  report_dir="$(date -u -d "$review_date" +"$report_directory_format")"

  local safe branch out_file result status_json pr_url rc claim_rc

  safe="${slug//\//_}"
  branch="${branch_prefix}${review_date}"

  # --- Claim the review branch first (R5c; implementation spec 17a) ---
  # `review/<date>` is a date-only name: with several nodes active, every one
  # of them computes the same name on the same day, and without a claim the
  # loser finds out only after spending a full model review — at push time.
  # One create-ref through lib/claim.sh makes the ref itself the lock (GitHub
  # 422s a second create even at the same SHA) and records the registry entry
  # that back-pressure, the dashboard and gc read. Losing the race and being
  # unable to reach GitHub both end this repo's review here, fail closed: a
  # node that could not claim could not have pushed a review either.
  claim_rc=0
  CLAIM_NODE="$node_name" CLAIM_CYCLE="$review_id" \
    CLAIM_ITEM="project-review-$review_date" CLAIM_SOURCE="project-review" \
    "$SCRIPT_DIR/lib/claim.sh" claim branch "$slug" "$branch" "$default_branch" \
    >>"$review_dir/claim-$safe.log" 2>&1 || claim_rc=$?
  if (( claim_rc == 3 )); then
    log_event "review-skipped" "$(jq -nc --arg r "$slug" --arg b "$branch" \
      '{repo: $r, detail: ("review branch " + $b + " is already claimed by another node")}')"
    return 0
  elif (( claim_rc != 0 )); then
    log_event "review-skipped" "$(jq -nc --arg r "$slug" --arg b "$branch" \
      '{repo: $r, detail: ("could not claim " + $b + " — standing this repo down, fail closed")}')"
    return 0
  fi

  # From here until this repo's release, the claim is what a signal must not
  # strand (R7a): the handler releases exactly what these name.
  signal_claim_slug="$slug"
  signal_claim_branch="$branch"
  signal_claim_safe="$safe"

  # The claim succeeded, so this repo is about to be cloned and reviewed —
  # the first point in this cycle that can actually commit. Every earlier
  # return above (role, switch, usage-limit, lost or failed claim) commits
  # nothing and must not be blocked on an identity it never uses. See
  # lib/git-identity.sh.
  require_git_identity review-cycle

  # The review pull request carries this repository's own resolved pr_label,
  # and `gh pr create --label` on a label that is not there fails the create —
  # after a review that costs up to timeout_review minutes. Ensured here, at
  # the same point as the identity above and for the same reason: this repo is
  # now certainly going to be worked (R4's skip-guard and the claim are both
  # behind us), so nothing is spent on a repo this cycle will not touch.
  # Unconditional and unstamped — the same shape as agent-cycle.sh's own
  # step 6a listing for its selected repository (requirement 6a,
  # agent-ops#687), and for the same reason: a repository is selected for
  # review at most once per min_days_between_reviews days, which in every
  # configuration this pipeline ships with is longer than
  # labels_ensure_interval_hours, so a rate-limited stamp here would always
  # have gone stale between one review and the next and never actually save a
  # listing — while opening a real gap in a configuration where it has not,
  # letting a pr_label deleted after the stamp cost a whole review before
  # `gh pr create --label` finally noticed. See lib/labels.sh; never fatal.
  local labels_report
  labels_report="$(labels_reconcile_role "$CONFIG_FILE" "$SCHEMA_FILE" \
    "$slug" review "$pr_label" 2>/dev/null || true)"
  if [[ -n "$labels_report" ]]; then
    log_event "labels-ensured" "$(jq -nc --arg repo "$slug" --arg report "$labels_report" '
      {repo: $repo, role: "review"}
      + ($report | split("\n") | map(select(length > 0) | split("\t"))
         | {created: [.[] | select(.[0] == "created") | .[1]],
            updated: [.[] | select(.[0] == "updated") | .[1]],
            deleted: [.[] | select(.[0] == "deleted") | .[1]],
            failed:  [.[] | select(.[0] == "failed")  | .[1]]})')"
  fi

  clone_dir="$workspace_root/${review_id}-${safe}"
  assert_in_workspace "$clone_dir"
  # `clone_repo` (lib/repo-clone.sh), shared with agent-cycle.sh's workspace
  # step: `git clone`, because `gh repo clone` resolves the repository through
  # a billed GraphQL query first and git's transport is not rate-limited.
  if ! clone_repo "$slug" "$clone_dir" 2>"$review_dir/clone-$safe.err"; then
    log_event "review-attempt-failed" "$(jq -nc --arg r "$slug" --arg d "$(cat "$review_dir/clone-$safe.err")" '{repo: $r, stage: "workspace", detail: $d}')"
    release_review_claim "$slug" "$branch" "$safe" no-pr
    rm -rf "$clone_dir"; clone_dir=""
    return 0
  fi
  # `du -sb` of the clone just made, logged against its own repository's slug
  # (agent-ops#904, the residual of #756): requirement 2.0c's own derivation,
  # in agent-cycle.sh, reads this back from the union log — this pipeline
  # runs no gate of its own, but its clones are the same repositories', so
  # they feed the one shared measurement too. Best-effort, the same "no
  # evidence, no event" convention agent-cycle.sh's own reading uses.
  #
  # Written to the *shared* `log.jsonl` (`$log_file`), not this pipeline's own
  # `review-log.jsonl` — the second of R16's two shared exceptions, for the
  # same reason `limit-hit` is the first: the reader is in the other pipeline.
  # `disk_space_largest_footprint` is fed `fleet_logs <state_dir> <peers>
  # log.jsonl` in both of its callers (lib/standdown.sh and scripts/doctor.sh),
  # so a footprint on `review-log.jsonl` would be a measurement nothing can
  # ever read.
  clone_footprint_bytes="$(disk_space_clone_footprint_bytes "$clone_dir")"
  if [[ -n "$clone_footprint_bytes" ]]; then
    log_event_append "$log_file" review "$review_id" "$node_name" "clone-footprint" \
      "$(jq -nc --arg repo "$slug" --argjson bytes "$clone_footprint_bytes" \
        '{repo: $repo, bytes: $bytes}')"
  fi

  # Stage the vendored skill into the clone, and git-exclude it so the agent can
  # never commit the injected tooling (R5b).
  mkdir -p "$clone_dir/.claude/skills"
  cp -r "$SKILL_SRC" "$clone_dir/.claude/skills/project-review"
  printf '/.claude/skills/project-review/\n' >> "$clone_dir/.git/info/exclude"

  # Per-repository instructions and context (issue #589, D7): every
  # configured review_instructions/review_context path was already validated
  # readable before the lock (R1c) — this is a straight read, not a fresh
  # check — plus repo_context_file, read from this clone if it resolves,
  # simply absent if it does not (never a fault, unlike the two configured
  # keys). review_context_sources digests it for the event below without
  # copying the text itself into the log.
  local review_context_json review_context_sources
  review_context_json="$(review_context_build_json "$state_dir" "$clone_dir" "$entry")"
  review_context_sources="$(review_context_sources_digest "$review_context_json")"

  local reviewer_input
  reviewer_input="$(jq -nc --arg repo "$slug" --arg db "$default_branch" --arg date "$review_date" \
    --arg branch "$branch" --arg label "$pr_label" --arg report_dir "$report_dir" \
    --argjson ctx "$review_context_json" \
    '{repo: $repo, default_branch: $db, review_date: $date, branch: $branch, pr_label: $label, report_dir: $report_dir}
     + {instructions: $ctx.instructions, context: $ctx.context}')"
  local reviewer_prompt
  reviewer_prompt="$(cat "$PROMPTS_DIR/project-reviewer.md")

## Runtime input for this review

\`\`\`json
$(jq . <<<"$reviewer_input")
\`\`\`
"
  out_file="$review_dir/reviewer-$safe.out"

  # Drawn once, before the lane (issue #2247), and before the budget
  # resolution and `review-stage-start` event below so both read the
  # concrete member actually launching rather than the set's own handle.
  # `"$review_id:$slug:reviewer"` rather than `"${cycle_id:-}:reviewer"`:
  # `cycle_id` is not assigned this launch's own value until immediately
  # ahead of `run_model_stage` below (the fix on review round PR #2385,
  # comment there), but its value at that point is already known to be
  # exactly this.
  stage_model_resolve_into model "$model" "$review_id:$slug:reviewer"

  # This repository's own timeout_review/inactivity_review override (its own,
  # or repository_review.defaults' — already folded into $entry) — distinct from
  # lock_budget_overrides above, which took the widest across every configured
  # repository purely to size the shared lock.
  local review_budget_overrides review_budget review_backstop_min review_inactivity_min
  review_budget_overrides="$(jq -c '{backstop: .timeout_review, inactivity: .inactivity_review}' <<<"$entry")"
  review_budget="$(stage_budget_resolve "$stage_budget_json" project-reviewer "$slug" \
    "$model" "$review_budget_overrides")"
  review_backstop_min="$(jq -r '.backstop_min' <<<"$review_budget" 2>/dev/null || printf '')"
  review_inactivity_min="$(jq -r '.inactivity_min' <<<"$review_budget" 2>/dev/null || printf '')"
  [[ "$review_backstop_min" =~ ^[0-9]+$ ]] \
    || review_backstop_min="$(jq -nr --argjson p "$STAGE_BUDGET_PRIORS" '$p["project-reviewer"].backstop')"
  [[ "$review_inactivity_min" =~ ^[0-9]+$ ]] \
    || review_inactivity_min="$(jq -nr --argjson p "$STAGE_BUDGET_PRIORS" '$p["project-reviewer"].inactivity')"
  # Announced on the event, not merely applied: a self-tuning number that
  # cannot be traced is a mystery number (requirement 4f). `review_context_sources`
  # (issue #589, D7) names every resolved instructions/context source and a
  # digest of its text, so this run's inputs are reconstructable without
  # copying the text itself into the log — the same discipline as `backstop_min`
  # /`inactivity_min` just above. `provider` (issue #2136) is read from the
  # same `MODEL_PROVIDER` map `lib/metering.sh`'s `metering_fields` reads for
  # `review-stage-end` below — `resolve_model_id_into` above already recorded
  # it for this `model`, so this is a lookup, never a fresh resolution.
  log_event "review-stage-start" "$(jq -nc --arg r "$slug" --arg m "$model" \
    --arg p "${MODEL_PROVIDER[$model]:-anthropic}" \
    --argjson b "$review_budget" --argjson s "$STAGE_MODEL_SET_EXTRA_JSON" \
    --argjson bs "$review_backstop_min" --argjson is "$review_inactivity_min" \
    --argjson rcs "$review_context_sources" --arg lane "$(metering_intended_lane)" \
    '{repo: $r, model: $m, provider: $p, lane: $lane}
     + (if ($b | type) == "object" then $b else {} end)
     + {backstop_min: $bs, inactivity_min: $is, review_context_sources: $rcs} + $s')"
  # Requirement 45e: the stage runs as the stage user, which can write the
  # clone only once it is shared, and from then on the clone is the stage's.
  if ! stage_workspace_share "$clone_dir"; then
    log_event "review-attempt-failed" "$(jq -nc --arg r "$slug" '{repo: $r, stage: "workspace", detail: "the workspace could not be shared with the stage user (requirement 45e)"}')"
    release_review_claim "$slug" "$branch" "$safe" no-pr
    stage_workspace_remove "$clone_dir"; clone_dir=""
    return 0
  fi
  log_node_state_transition producing
  # `run_model_stage`'s own credential-lane draw (issue #2241, D30) seeds on
  # the global `cycle_id`, which agent-cycle.sh sets once per cycle but this
  # script never did — leaving every reviewer launch on this node seeded on
  # the empty string forever, so the configured lane weights could never be
  # realised here (review round on PR #2385). `$review_id:$slug` is this
  # launch's own identifier, matching the synthetic `cyc` id `review-stage-end`
  # and `review-attempt-failed` already key on below, for the same reason:
  # one `review_id` can cover several repos in this while-loop, so the bare
  # id would seed every one of them identically.
  cycle_id="$review_id:$slug"
  if run_model_stage reviewer "$(( review_backstop_min * 60 ))" "$model" "$reviewer_prompt" "$out_file" "$clone_dir" "$(( review_inactivity_min * 60 ))"; then
    rc=0
  else
    rc=$?
  fi
  # `stage: "project-reviewer"` and `cycle` are for lib/stage-health.sh's
  # benefit alone (agent-ops#996) — nothing else reads either field on this
  # event. `cycle` is a synthetic `<review id>:<repo>` pair, not the bare
  # `review_id` every other event on this stream carries: a single
  # review-cycle.sh run can review several repos under one `review_id` (the
  # while-loop below), so the bare id would let one repo's genuine failure
  # get joined onto another repo's success by lib/stage-health.sh's own
  # cycle-keyed match — this pipeline's one stage, several attempts sharing
  # an id, is exactly the case that join was never built for.
  log_event "review-stage-end" "$(jq -nc --arg r "$slug" --argjson rc "$rc" --arg kr "$stage_kill_reason" \
    --arg cyc "$review_id:$slug" \
    --argjson m "$(metering_fields "$model" "$out_file" "$stage_gaps_json" "$stage_lane_json")" \
    '{repo: $r, exit_code: $rc, stage: "project-reviewer", cycle: $cyc}
     + (if $kr == "" then {} else {kill_reason: $kr} end) + $m')"
  log_node_state_transition overhead
  # `if`, not `&&`: an empty warning is the common case, and a trailing
  # `&&` whose test fails is a non-zero status at exactly the place
  # `set -e` acts on — the same trap that cost a --once cycle its
  # failure handling at dump_stage_output.
  watchdog_warning="$(stage_watchdog_warning reviewer || true)"
  if [[ -n "$watchdog_warning" ]]; then
    log_event "warning" "$watchdog_warning"
  fi
  stage_lane_mismatch_standdown "${state_dir:-}" reviewer || true
  (( ONCE )) && dump_stage_output "$out_file"

  detect_and_log_limit_hit "$out_file" || true

  result="$(jq -r '.result // empty' "$out_file" 2>/dev/null || true)"
  status_json="$(extract_json_result "$result" 2>/dev/null || true)"
  pr_url="$(jq -r '.pr_url // empty' <<<"$status_json" 2>/dev/null || true)"
  [[ -z "$pr_url" ]] && pr_url="$(extract_pr_url "$out_file")"
  [[ -z "$pr_url" ]] && pr_url="$(read_pr_url_breadcrumb "$clone_dir")"

  if (( rc != 0 )) || [[ -z "$status_json" ]] || [[ "$(jq -r '.status // empty' <<<"$status_json")" != "complete" ]]; then
    local detail
    if (( rc == 124 )); then detail="reviewer timed out"
    elif (( rc != 0 )); then detail="reviewer exited $rc"
    else detail="reviewer returned no usable completion"; fi
    # `stage_failure: true` and the same synthetic `cycle` as the matching
    # review-stage-end above (TD-PPagop-26082504's exit-0-can-still-fail
    # join, agent-ops#996): this call only ever runs when the reviewer's
    # attempt genuinely failed, never for a truthful item verdict the
    # reviewer reached by running to completion — the repository-review
    # pipeline raises no such verdict, it either raises a PR or it does not.
    log_event "review-attempt-failed" "$(jq -nc --arg r "$slug" --arg d "$detail" --arg cyc "$review_id:$slug" \
      '{repo: $r, stage: "project-reviewer", detail: $d, cycle: $cyc, stage_failure: true}')"
    if [[ -n "$pr_url" ]]; then
      gh pr comment "$pr_url" --body "$(pipeline_comment_header review-script "$node_name")

The review agent abandoned this PR: $detail. Left for human review.

$(pipeline_comment_marker "$review_id" review-script)" >/dev/null 2>&1 || true
    fi
    # no-pr is safe even when an abandoned PR exists: lib/claim.sh keeps the
    # ref whenever it has moved or an open PR uses it, and drops the registry
    # entry either way.
    release_review_claim "$slug" "$branch" "$safe" no-pr
    stage_workspace_remove "$clone_dir"; clone_dir=""
    return 0
  fi

  log_event "review-pr-raised" "$(jq -nc --arg r "$slug" --arg u "$pr_url" '{repo: $r, pr_url: $u}')"
  release_review_claim "$slug" "$branch" "$safe" have-pr
  [[ -n "$pr_url" ]] && echo "$pr_url"
  stage_workspace_remove "$clone_dir"; clone_dir=""
  return 0
}

while IFS= read -r entry; do
  # Re-check the shared usage-limit signal between repos: a limit hit while
  # reviewing the first repo must stop us before launching the second (R6).
  # The union is re-snapshotted here — this node's own hit lands in its log
  # immediately — and fleet/limit.json is re-read live, which is how a hit a
  # *peer* took during our first review reaches us before their branch does.
  #
  # Scoped to this entry's own resolved provider (issue #2135): each repo
  # under `repository_review.repos[]` can configure a different model, so a
  # limit against one provider must skip only the repos that resolve to it,
  # never the repos on a healthy provider too. The resolution is repeated
  # here and again inside review_one() below (line ~1188) — both idempotent
  # reads of the same (model_key, model) pair into MODEL_PROVIDER — rather
  # than restructuring review_one() to accept a pre-resolved model, since this
  # loop needs the provider before deciding whether to call it at all.
  entry_check_model_key="$(jq -r '.model_key' <<<"$entry")"
  entry_check_model_raw="$(jq -r '.model' <<<"$entry")"
  resolve_model_id_into entry_check_model "$entry_check_model_key" "$entry_check_model_raw"
  check_provider="${MODEL_PROVIDER[$entry_check_model]:-anthropic}"
  union_build_ok=1
  union_build_err="$(fleet_logs "$state_dir" "$peers_dir" log.jsonl 2>&1 > "$union_log")" \
    || { log_event "warning" "$(jq -nc --arg d "the fleet log union could not be built for the between-repository usage-limit re-check; fleet/limit.json decides alone: ${union_build_err:0:500}" '{detail: $d}')"
         union_build_ok=0; }
  union_record=""
  if (( union_build_ok )) && [[ -s "$union_log" ]]; then
    union_record="$(limit_union_record_for "$check_provider" < "$union_log" 2>&1)" \
      || { log_event "warning" "$(jq -nc --arg d "the fleet log union could not be read for the between-repository usage-limit re-check; fleet/limit.json decides alone: ${union_record:0:500}" '{detail: $d}')"
           union_record=""; }
  fi
  governing="$(limit_later_record "$union_record" "$(limit_flag_record_for \
    "$(fleet_flag_fetch "$state_repo" "$state_dir" limit)" "$check_provider")")"
  [[ -n "$governing" ]] || governing='{}'
  resume_at="$(jq -r '.resume_at // empty' <<<"$governing" 2>/dev/null || true)"
  resume_epoch=0
  if [[ -n "$resume_at" ]]; then
    resume_epoch="$(date -d "$resume_at" +%s 2>/dev/null || echo 0)"
  fi
  if (( resume_epoch > $(date +%s) )); then
    log_event "review-stand-down" "$(jq -nc --arg r "usage-limit cooldown ($check_provider) $(limit_describe "$resume_at" \
      "$(jq -r '.class // "other"' <<<"$governing" 2>/dev/null || echo other)" \
      "$(limit_reset_known "$governing")")" \
      --arg p "$check_provider" '{reason: $r, cause: "usage-limit", provider: $p}')"
    # Still ends the run here, not just this one repo (unlike
    # lib/coordinator-phase.sh's own per-item Implementer check, issue #2135):
    # `finalize_node_state_for_review`'s `_CYCLE_TERMINAL_STATE` latch
    # (lib/node-time-state.sh) is a one-shot set-once-per-run memory with no
    # way to un-set it for a later repo that *does* get reviewed, so
    # continuing past this entry on a provider that later clears would
    # mis-file the whole run as externally-blocked even though real review
    # work happened after. What this scoping buys over the fleet-wide check
    # it replaces is still real: a repo earlier in $to_review_json, on a
    # provider this freeze does not name, is reviewed before this break is
    # ever reached, where the fleet-wide form would have stopped the run at
    # the very first repo regardless of which provider it or any other
    # configured repo actually used.
    # node-state (docs/reference/flow-schema.md, D21): the same terminal state its
    # sibling at the top of this script records, for the same reason. Without
    # it this `break` falls through to finalize_node_state_for_review's
    # unconditional `idle-without-demand`/`no-demand`, filing a node a usage
    # limit stopped mid-sweep as the healthy zero — the one reading D21's own
    # question ("more nodes, or fix something?") most needs kept apart.
    set_node_state_terminal externally-blocked usage-limit
    break
  fi

  review_one "$entry"
done < <(jq -c '.[]' <<<"$to_review_json")
