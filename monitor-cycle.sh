#!/usr/bin/env bash
# shellcheck disable=SC2016
# SC2016: every backtick inside a single-quoted `printf` format string below is
# literal — deliberate Markdown code-span syntax for the issue bodies and the
# report this script writes, never a shell expansion shellcheck's heuristic
# mistakes it for. The same blanket lib/pager.sh carries, for the same reason:
# the alternative is a per-line directive on every printf that formats
# Markdown.
#
# monitor-cycle.sh — the Pipeline Monitor: one scheduled reading of the
# pipeline's own state, producing a dated report and at most
# `monitor_max_filings_per_run` provenance-stamped filings.
#
# Full specification: docs/spec/monitor.md. Config: config.json
# (`monitor_*`, `schedule.monitor_hour`, `prompt_overrides.monitor`).
#
# This is a sibling of agent-cycle.sh and review-cycle.sh, and deliberately
# reuses their machinery (PATH bootstrap, lock discipline, the switch, the
# role guard, run_model_stage, result parsing, usage-limit detection). Where
# this script is silent, agent-cycle.sh / docs/spec/implementation/README.md
# govern.
#
# Three properties are load-bearing and easy to lose in an edit:
#
#   CronJob-shaped. No Docker, no ssh, no host path. Everything this script
#     knows about a host it learns from `host-facts/<node>.json`
#     (docs/reference/host-facts-schema.md), which is why a later move of this pipeline
#     into a control plane moves one prompt and one digest builder.
#   The model never reads a primary record. The Script assembles the digest
#     (lib/monitor-digest.sh) and bounds it; the stage reads that and nothing
#     else. A stage handed the 9 MB fleet log would spend a context window on
#     transport and still arrive truncated somewhere arbitrary.
#   The Script files, not the stage. Bounded count, search-first dedup, a
#     provenance line and the #937 veto are mechanical guarantees, and a
#     guarantee a prompt asks for politely is not one. The stage returns
#     findings; every GitHub write below is this script's own.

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
# Appended, not prepended, for the reason review-cycle.sh gives at its copy: a
# caller's own shim must win over these fallbacks, or a subprocess reaches a
# real `claude`/`gh` instead of the stub standing in for them
# (TD-PPagop-26080701). Nothing under `~/.claude` belongs here, for the reason
# it gives too.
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
    echo "monitor-cycle: required binary not found on PATH: $bin" >&2
    exit 1
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# AGENT_OPS_CONFIG is the test seam, exactly as it is for review-cycle.sh:
# cron and the container invoke this bare and get the config beside the
# script.
CONFIG_FILE="${AGENT_OPS_CONFIG:-$SCRIPT_DIR/config.json}"
SCHEMA_FILE="$SCRIPT_DIR/config.schema.json"
PROMPTS_DIR="$SCRIPT_DIR/prompts"

# shellcheck source=lib/scratch.sh
. "$SCRIPT_DIR/lib/scratch.sh"
# This tick's scratch directory (lib/scratch.sh, implementation-pipeline-spec
# requirement 2.5), entered before any other library is sourced so that
# everything this process or a library it calls spools through `mktemp` lies
# inside it, and released by `cleanup` at the very end. The trap is armed
# first, on an empty name, so that an exit before `cleanup` is installed
# releases it too, and a signal landing during the mktemp itself finds
# nothing to release and leaves the directory to the sweep.
SCRATCH_DIR=""
trap scratch_release EXIT
scratch_enter monitor-cycle || exit 1

# The tolerant raw-line event stream the fleet-union readers fold
# (`union_events`, #2037); lib/limit-detect.sh sources it too.
# shellcheck source=lib/union-stream.sh
. "$SCRIPT_DIR/lib/union-stream.sh"
# shellcheck source=lib/limit-detect.sh
. "$SCRIPT_DIR/lib/limit-detect.sh"
# shellcheck source=lib/github-limit.sh
. "$SCRIPT_DIR/lib/github-limit.sh"
# shellcheck source=lib/model-id.sh
. "$SCRIPT_DIR/lib/model-id.sh"
# shellcheck source=lib/config-schema.sh
. "$SCRIPT_DIR/lib/config-schema.sh"
# shellcheck source=lib/config-access.sh
. "$SCRIPT_DIR/lib/config-access.sh"
# shellcheck source=lib/log-event.sh
. "$SCRIPT_DIR/lib/log-event.sh"
# shellcheck source=lib/metering.sh
. "$SCRIPT_DIR/lib/metering.sh"
# shellcheck source=lib/stage-run.sh
. "$SCRIPT_DIR/lib/stage-run.sh"
# shellcheck source=lib/stage-attempt.sh
# Only for its two standalone classification helpers, stage_api_refusal and
# stage_api_refusal_message — both pure functions of out_file alone, with no
# dependency on the implementation pipeline's claim/PR/cycle globals this
# file otherwise reads and writes (agent-ops#2864).
. "$SCRIPT_DIR/lib/stage-attempt.sh"
# shellcheck source=lib/stage-budget.sh
. "$SCRIPT_DIR/lib/stage-budget.sh"
# shellcheck source=lib/stage-health.sh
. "$SCRIPT_DIR/lib/stage-health.sh"
# shellcheck source=lib/toggle.sh
. "$SCRIPT_DIR/lib/toggle.sh"
# shellcheck source=lib/mix.sh
# After model-id.sh and toggle.sh, both sourced above.
. "$SCRIPT_DIR/lib/mix.sh"
# shellcheck source=lib/role.sh
. "$SCRIPT_DIR/lib/role.sh"
# shellcheck source=lib/fleet.sh
. "$SCRIPT_DIR/lib/fleet.sh"
# shellcheck source=lib/labels.sh
. "$SCRIPT_DIR/lib/labels.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
# shellcheck source=lib/prompt-overrides.sh
. "$SCRIPT_DIR/lib/prompt-overrides.sh"
# shellcheck source=lib/monitor-digest.sh
. "$SCRIPT_DIR/lib/monitor-digest.sh"
# shellcheck source=lib/issue-file.sh
. "$SCRIPT_DIR/lib/issue-file.sh"
# shellcheck source=lib/pager.sh
. "$SCRIPT_DIR/lib/pager.sh"
# shellcheck source=lib/pager-invariants.sh
. "$SCRIPT_DIR/lib/pager-invariants.sh"

# --- Flags ---
DRY_RUN=0
ONCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --once) ONCE=1; shift ;;
    --disable|--enable|--status|--for|--until|--this-node)
      # One switch, one place to set it — review-cycle.sh's own refusal,
      # for the same reason: this pipeline honours the switch and never
      # writes it.
      echo "monitor-cycle: the switch is shared and managed by agent-cycle.sh — use: agent-cycle.sh $1" >&2
      exit 64
      ;;
    *) echo "monitor-cycle: unknown argument: $1" >&2; exit 64 ;;
  esac
done

# --- Role guard (M2b) ---
# Requirement 2.4 of the implementation spec, through the same shared
# definition: only a node whose AGENT_OPS_ROLE is `active` runs an unattended
# monitor pass. `--dry-run` and `--once` bypass it.
if ! (( DRY_RUN || ONCE )) && ! role_is_active; then
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(role_skip_message monitor-cycle)"
  # This tick exits before `trap cleanup EXIT` below is even installed, so
  # it never reaches the refresh `cleanup` now does unconditionally
  # (agent-ops#2945) — which left a standby's own `monitor` entry frozen at
  # whatever its last active run wrote, however long ago, since a tick that
  # never reinstalls the trap can never recompute it either. `state_dir` is
  # read straight out of `CONFIG_FILE` here — the same unvalidated-but-
  # defaulted read scripts/reconcile-compose.sh makes — rather than through
  # `config_defaults`/the schema gate further down: this tick is standing
  # down before either runs, and a malformed config.json is that gate's own
  # problem to report on the next active tick, not this one's to surface a
  # second time. This path *refreshes* an entry; it never creates one, which
  # is what keeps MON AC 10's "writes nothing under `state_dir`" true of a
  # standby that has none: `stage_health_write_status` only touches the file
  # when the recomputed verdict differs from what is already there, and the
  # `-f` test below is what stops a node with no `.stage-health.json` at all
  # from getting its first one minted by a tick that stood down. That second
  # rule cannot live in the library — `agent-cycle.sh` and `review-cycle.sh`
  # both depend on `stage_health_write_status` creating this file on a
  # node's first-ever write — so it lives here, at the one call site that
  # wants it.
  role_skip_state_dir="$(jq -r '.state_dir // empty' "$CONFIG_FILE" 2>/dev/null)" \
    || role_skip_state_dir=""
  if [[ -n "$role_skip_state_dir" ]]; then
    role_skip_state_dir="$(expand_home "$role_skip_state_dir")"
    if [[ -f "$role_skip_state_dir/.stage-health.json" ]]; then
      stage_health_write_status "$role_skip_state_dir" \
        "$role_skip_state_dir/monitor-log.jsonl" "" "" "" '["monitor"]' || true
    fi
  fi
  exit 0
fi

# --- Config ---
# The schema gate (requirement 1b), shared with both siblings: config.json is
# validated before any individual key is read from it, and before the lock.
schema_errors="$(config_schema_errors "$CONFIG_FILE" "$SCHEMA_FILE")" && schema_status=0 || schema_status=$?
if ((schema_status == 2)); then
  echo "monitor-cycle: $schema_errors" >&2
  exit 1
elif ((schema_status == 1)); then
  echo "monitor-cycle: config.json does not match config.schema.json:" >&2
  while IFS= read -r line; do echo "monitor-cycle:   $line" >&2; done <<<"$schema_errors"
  exit 1
fi

DEFAULTED_CONFIG="$(config_defaults "$CONFIG_FILE" "$SCHEMA_FILE")"

# The provider seam (requirement 1a, issue #2131): config's own `providers`
# block is loaded into lib/model-id.sh's PROVIDER_SUBSTRATE before
# `monitor_model` is resolved below (M9), the same startup position
# agent-cycle.sh, review-cycle.sh and scripts/doctor.sh all load it at.
providers_load "$(cfg_json '.providers')"

# The model-tier override seam (issue #2465): config's own `model_tiers`
# merges over lib/model-id.sh's shipped MODEL_TIER_RANK, the same startup
# position providers_load is loaded at above.
model_tiers_load "$(cfg_json '.model_tiers')"

state_dir="$(expand_home "$(cfg '.state_dir')")"
workspace_root="$(expand_home "$(cfg '.workspace_root')")"
# Exported so the `gh` transport shim (requirement 2.0e) finds this node's
# real state_dir/gh-shim/ from every subprocess this run forks.
export PW_GH_STATE_DIR="$state_dir"
state_repo="$(cfg '.state_repo')"
# The credit mix's live lever (issue #2244, D30): overlays fleet/mix.json onto
# PROVIDER_LANES in place, so the launcher below draws from the same
# effective lanes agent-cycle.sh's own stages do (lib/mix.sh, requirement
# 34a). A flag too mangled to parse leaves PROVIDER_LANES exactly as
# config.json resolved it; this run's own log carries no equivalent warning
# event for it — agent-cycle.sh's does, and it runs far more often.
providers_apply_mix "$state_repo" "$state_dir" || true
monitor_model_raw="$(cfg '.monitor_model')"
monitor_max_input_bytes="$(cfg '.monitor_max_input_bytes')"
monitor_max_filings="$(cfg '.monitor_max_filings_per_run')"
monitor_tactical_keys_json="$(cfg_json '.monitor_tactical_keys')"
monitor_promote_after="$(cfg '.monitor_promote_after')"
[[ "$monitor_promote_after" =~ ^[0-9]+$ ]] || monitor_promote_after=2
monitor_stuck_pager_eval_after_hours="$(cfg '.monitor_stuck_pager_eval_after_hours')"
[[ "$monitor_stuck_pager_eval_after_hours" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || monitor_stuck_pager_eval_after_hours=24
monitor_hour="$(cfg '.schedule.monitor_hour')"
prompt_overrides_json="$(cfg_json '.prompt_overrides')"
limit_cooldown_default_hours="$(cfg '.limit_cooldown_default')"
enabler_assignee="$(cfg '.enabler_assignee')"
enabler_escalation_label="$(cfg '.enabler_escalation_label')"
crash_loop_repo="$(cfg '.crash_loop_repo')"
repos_json="$(cfg_json '.repos')"

# Where the pager's pages are. This *must* be resolved the same way the pager
# itself resolves it, and the pager's own resolution is the one in
# `scripts/publish-dashboard.sh` beside its `pager_evaluate` call: an empty
# `pager_repo` falls back to `crash_loop_repo`, because both name "the
# pipeline's own repository" and an installation that has set the one for
# crash-loop escalations wants the same repository for pages absent a reason
# to split them.
#
# Reading it bare here was a real defect, not a missing configuration: this
# installation leaves `pager_repo` unset and the pager files every `pw::pager`
# issue into `crash_loop_repo`, so a Monitor reading the bare key looked at
# nothing, found no pages, and reported M15's triage as vacuous while pages
# were actively being filed a repository away. The Monitor is the consumer of
# pages (M15); a consumer that reads a different repository from the one the
# producer writes to is not a consumer at all.
pager_repo="$(cfg '.pager_repo')"
[[ -n "$pager_repo" ]] || pager_repo="$(cfg '.crash_loop_repo')"

# Where an escalation or a decision record is filed. `crash_loop_repo` is the
# installation's declared escalation repository (lib/labels.sh's `escalation`
# role names it); the pager repository resolved above is the fallback for an
# installation that configured only that one. Both empty is
# not a fault — it is an installation that has nowhere to file, which the
# report says in as many words rather than this script failing over
# (lib/pager.sh's own empty-`pager_repo` reasoning, applied here).
escalation_repo="$crash_loop_repo"
[[ -n "$escalation_repo" ]] || escalation_repo="$pager_repo"

mkdir -p "$state_dir" "$state_dir/monitor" "$workspace_root"
log_file="$state_dir/log.jsonl"                   # shared stream (limit-hit lives here)
monitor_log_file="$state_dir/monitor-log.jsonl"   # this pipeline's own operational stream
lock_file="$state_dir/monitor-lock.json"          # our own lock
impl_lock_file="$state_dir/lock.json"             # the implementation pipeline's lock
review_lock_file="$state_dir/review-lock.json"    # the review pipeline's lock

node_name="${NODE_NAME:-$(hostname)}"
node_name="${node_name//[^A-Za-z0-9._-]/-}"
monitor_id="$(date -u +%Y%m%dT%H%M%SZ)-$node_name-$$"
monitor_date="$(date -u +%Y-%m-%d)"
monitor_hour_now="$(date -u +%H)"
now_epoch="$(date +%s)"
run_dir="$workspace_root/$monitor_id"
report_rel="monitor/$monitor_date/report.md"
report_file="$state_dir/$report_rel"

# --- Logging ---
# Operational events go to this pipeline's own monitor-log.jsonl, keyed by a
# `monitor` id — the third stream, on the same terms review-log.jsonl is the
# second (REVIEW-PIPELINE-SPEC R16): the dashboard's log.jsonl parser is
# unaffected and the three pipelines stay separable. The envelope itself is
# lib/log-event.sh's, shared.
log_event() { log_event_append "$monitor_log_file" monitor "$monitor_id" "$node_name" "$@"; }

# The one shared signal: a usage-limit hit is written to log.jsonl in the
# exact shape both siblings' stand-downs and the dashboard already read, so a
# limit hit in any pipeline stands all three down.
log_shared_limit_hit() {
  local resume_at="$1" class="$2" reset_known="$3" ts sanitized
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
  jq -nc --arg ts "$ts" --arg cycle "$monitor_id" --arg node "$node_name" \
    --arg r "$resume_at" --arg c "$class" --argjson k "$reset_known" --arg p "${stage_provider:-anthropic}" \
    '{ts: $ts, cycle: $cycle, node: $node, event: "limit-hit", resume_at: $r, class: $c, reset_known: $k, provider: $p}' \
    >> "$log_file"
  fleet_limit_publish "$state_repo" "$state_dir" "$resume_at" "$class" "$reset_known" "$node_name" "" "${stage_provider:-anthropic}" \
    || log_event "warning" "$(jq -nc \
         '{detail: "could not publish fleet/limit.json — peers will pick the cooldown up from the log union instead"}')"
}

detect_and_log_limit_hit() {
  local out_file="$1" text resume_at class reset_known
  # Issue #3034: a `credits-required`(-standdown) kill is a refusal of one
  # *model*, never of the account — see lib/candidate-select.sh's copy of
  # this guard for why it must come ahead of the structured branch below,
  # whose own `rate_limit_info` would otherwise freeze the whole provider
  # over a refusal every other model on the account is untouched by.
  [[ "${stage_kill_reason:-}" != "credits-required" && "${stage_kill_reason:-}" != "credits-required-standdown" ]] \
    || return 1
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

# Identical to review-cycle.sh's and agent-cycle.sh's parser; the full design
# note lives at agent-cycle.sh's copy and test/extract-json-result.test.sh
# holds all of them against each other.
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

# --- Peer-pipeline detection ------------------------------------------------
# Is agent-cycle.sh or review-cycle.sh holding this node right now? Same
# definition review-cycle.sh's `impl_cycle_running` carries, and the same
# "err toward not-running" reasoning: a lock whose pid is gone fails `kill -0`
# and reads as not-running, which is the only direction that matters.
peer_pipeline_running() {  # peer_pipeline_running <lock-file> -> prints the pid
  local f="$1" pid
  [[ -f "$f" ]] || return 1
  pid="$(jq -r '.pid // empty' "$f" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  printf '%s' "$pid"
}

# --- Cleanup (always runs on exit) ---
lock_acquired=0
cleanup() {
  local exit_code=$?
  trap '' TERM INT HUP
  [[ -d "$run_dir" ]] && rm -rf "$run_dir"
  # ISSUE_PRIORITY_CACHE_DIR (lib/issue-priority.sh) is this process's own to
  # remove, the same convention agent-cycle.sh's own cleanup() follows
  # (agent-ops#2422) — but lib/pager.sh, sourced above, only sources
  # lib/issue-priority.sh lazily, on the branch that actually applies a
  # Priority band, so `issue_priority_cache_cleanup` is often never defined
  # at all; call it only when it is.
  declare -F issue_priority_cache_cleanup >/dev/null 2>&1 && issue_priority_cache_cleanup
  # The stage-health verdict for this pipeline (M17), written from day one
  # rather than left for a later issue the way the review pipeline's was
  # (agent-ops#996). Merged into `.stage-health.json` rather than written over
  # it: `stage_health_write_status`'s own STAGE_NAMES parameter narrows the
  # computation to `monitor` and its merge leaves every implementation stage's
  # entry exactly as agent-cycle.sh last wrote it.
  #
  # Called on every tick, including one that stood down before the stage
  # ran, not only one that logged a fresh `stage-end` (agent-ops#2945): a
  # streak that has already crossed THRESHOLD keeps reading `failing` with
  # every passing hour unless something recomputes it against the clock, and
  # a tick that stood down has exactly as much standing to do that as one
  # that ran the stage. `stage_health_write_status` itself is what keeps
  # this from rewriting the file — and republishing the heartbeat it is
  # folded into — on a tick that changes nothing: it compares the freshly
  # computed verdict against what is already on disk and skips the write
  # when they match.
  stage_health_write_status "$state_dir" "$monitor_log_file" "" "" "" '["monitor"]' || true
  log_event "monitor-end" "$(jq -nc --argjson rc "$exit_code" '{exit_code: $rc}')"
  if [[ "$lock_acquired" == "1" ]]; then
    rm -f "$lock_file"
  fi
  # Publish this node's state once the run is fully recorded, on the same
  # terms review-cycle.sh's own cleanup does.
  timeout 300 "$SCRIPT_DIR/scripts/state-sync.sh" push || true
  # This tick's scratch directory (lib/scratch.sh) goes last: the push above
  # made its own inside it.
  scratch_release
  exit "$exit_code"
}
trap cleanup EXIT

# --- Signals (M8a; the implementation spec's requirement 9c reasons at length) ---
stage_pid=""
stage_name=""
on_signal() {  # on_signal NAME NUM
  local name="$1" num="$2" actor
  trap '' TERM INT HUP
  if [[ -n "$stage_pid" ]] && kill -0 "$stage_pid" 2>/dev/null; then
    kill -KILL "-$stage_pid" 2>/dev/null || true
  fi
  actor="${stage_name:-cycle}"
  # stage_failure: true — the monitor pipeline logs no item-verdict
  # attempt-failed (it selects and blocks nothing), so both of its writers
  # are unconditionally genuine failures for lib/stage-health.sh's join
  # (issue #1511).
  log_event "attempt-failed" "$(jq -nc --arg s "$actor" --arg d "$actor terminated by SIG$name" \
    '{stage: $s, detail: $d, stage_failure: true}')"
  exit "$(( 128 + num ))"
}
trap 'on_signal TERM 15' TERM
trap 'on_signal INT 2'  INT
trap 'on_signal HUP 1'  HUP

# --- Workspace safety assertion (requirement 6) ---
# The Monitor clones nothing, but its stage still needs a working directory,
# and the one rule that must hold of it is the same: never launch a stage
# outside workspace_root.
assert_in_workspace() {
  local dir="$1"
  case "$dir" in
    "$workspace_root"/*) return 0 ;;
    *)
      echo "monitor-cycle: refusing to launch a stage outside workspace_root: $dir" >&2
      exit 1
      ;;
  esac
}

log_event "monitor-start" "$(jq -nc \
  --argjson once "$([[ $ONCE == 1 ]] && echo true || echo false)" \
  --argjson dry_run "$([[ $DRY_RUN == 1 ]] && echo true || echo false)" \
  '{once: $once, dry_run: $dry_run}')"

# --- The switch (M2a) ---
# Shared with both siblings via lib/toggle.sh and checked before the lock, for
# the reasons review-cycle.sh gives at length: the hazard the switch exists
# for is an agent editing this working tree, and this script runs out of it.
# A `drain` stands this pipeline down exactly as a plain stop does — the
# Monitor opens no pull request, so it has nothing for a drain to finish.
monitor_switch_state="$(toggle_state "$state_dir")"
if [[ "$(jq -r '.state' <<<"$monitor_switch_state")" == "disabled" ]]; then
  monitor_switch_record="$(jq -c '.record' <<<"$monitor_switch_state")"
  log_event "monitor-stand-down" "$(jq -nc \
    --arg r "$(toggle_mode "$monitor_switch_record") mode: $(toggle_describe "$monitor_switch_record")" \
    '{reason: $r, cause: "disabled-node"}')"
  (( ONCE )) && echo "monitor-cycle: the pipeline is disabled or draining — agent-cycle.sh --status for detail" >&2
  exit 0
fi

fleet_monitor_switch="$(fleet_disabled_state "$state_repo" "$state_dir")"
if [[ "$(jq -r '.state' <<<"$fleet_monitor_switch")" == "disabled" ]]; then
  fleet_monitor_switch_record="$(jq -c '.record' <<<"$fleet_monitor_switch")"
  log_event "monitor-stand-down" "$(jq -nc \
    --arg r "fleet switch, $(toggle_mode "$fleet_monitor_switch_record") mode: $(toggle_describe "$fleet_monitor_switch_record")" \
    '{reason: $r, cause: "disabled-fleet"}')"
  (( ONCE )) && echo "monitor-cycle: the fleet switch is set (disabled or draining) — agent-cycle.sh --enable clears it everywhere" >&2
  exit 0
fi

# --- The off switch (M9) ---
# An empty `monitor_model` disables this pipeline outright, the same way an
# empty `enabler_model` disables that stage. Checked before the lock: a
# pipeline switched off must not take one, however briefly.
if [[ -z "$monitor_model_raw" ]]; then
  log_event "monitor-stand-down" "$(jq -nc \
    '{reason: "monitor_model is empty — the Pipeline Monitor is switched off", cause: "disabled-config"}')"
  (( ONCE )) && echo "monitor-cycle: monitor_model is empty — the Pipeline Monitor is switched off" >&2
  exit 0
fi
# The assigning form, never the printing one: a command substitution would
# discard the MODEL_PROVIDER recording requirement 4d's substrate dispatch
# reads back, leaving this stage launching on `claude-code` whatever
# `monitor_model` resolved to — see lib/model-id.sh's `model_key_load_into`
# (issue #2247's set-aware form of `resolve_model_id_into`).
monitor_model="$monitor_model_raw"
model_key_load_into monitor_model monitor_model "$monitor_model"

# --- The fleet's memory ---
# The union of every node's shared log, snapshotted once here: the usage-limit
# checks below need a limit *any* node hit (they all spend one Claude
# account), the digest is built from it, and the stage budgets are derived
# from it. Taken before the lock, as both siblings do and for the same reason.
#
# `fleet_logs` takes a peer's NUL-holed or spliced line apart before its sort,
# so neither snapshot needs repairing afterwards (agent-ops#794, #2037). A
# union that could not be built is logged as a `warning`; for the shared log,
# the usage-limit read below then treats it exactly as a read that failed.
peers_dir="$(fleet_peers_dir "$workspace_root")"
# This node's own peers-marker status (agent-ops#2266), the same shape and
# the same predicate (`fleet_peers_stale`) `scripts/publish-dashboard.sh`
# reads for the fleet-strip badge — handed to `monitor_digest_build` so a
# run whose own fetch is broken says so in the digest's opening line rather
# than reading a frozen peer view as genuine peer silence.
monitor_peers_marker_json="$(jq -c '.' "$(fleet_peers_marker "$peers_dir")" 2>/dev/null || echo null)"
monitor_peers_stale_flag="false"
fleet_peers_stale "$peers_dir" "$(cfg '.schedule.state_sync_fetch_minutes')" && monitor_peers_stale_flag="true"
monitor_peers_json="$(jq -nc --argjson m "$monitor_peers_marker_json" --argjson stale "$monitor_peers_stale_flag" \
  '{stale: $stale, ok: $m.ok, ts: $m.ts, last_ok_ts: $m.last_ok_ts}' 2>/dev/null)"
[[ -n "$monitor_peers_json" ]] || monitor_peers_json='{"stale":false,"ok":null,"ts":null,"last_ok_ts":null}'
mkdir -p "$run_dir"
union_log="$run_dir/.fleet-log.jsonl"
monitor_union_log="$run_dir/.fleet-monitor-log.jsonl"
union_build_ok=1
union_build_err="$(fleet_logs "$state_dir" "$peers_dir" log.jsonl 2>&1 > "$union_log")" \
  || { log_event "warning" "$(jq -nc --arg d "the fleet log union could not be built; the usage-limit stand-down reads fleet/limit.json alone: ${union_build_err:0:500}" '{detail: $d}')"
       union_build_ok=0; }
union_build_err="$(fleet_logs "$state_dir" "$peers_dir" monitor-log.jsonl 2>&1 > "$monitor_union_log")" \
  || log_event "warning" "$(jq -nc --arg d "the fleet monitor-log union could not be built; the stage budgets read what of it was written: ${union_build_err:0:500}" '{detail: $d}')"

# What the Monitor stage is allowed this run (requirement 4f), derived from
# the fleet's own record of itself exactly as both siblings' stages are. The
# monitor stream is concatenated onto the shared one before the observations
# are taken, because this pipeline's own `stage-end` events live there — a
# derivation reading only log.jsonl would see no monitor run ever and hold
# this stage at its shipped prior for ever.
stage_budget_json='{"cells":{},"actors":{}}'
stage_budget_settings_json="$(stage_budget_settings "$(cat "$CONFIG_FILE" 2>/dev/null || printf '{}')")"
stage_budget_json="$(stage_budget_table \
  "$(cat "$union_log" "$monitor_union_log" 2>/dev/null | stage_budget_observations)" \
  "$stage_budget_settings_json")"
# Drawn once, before the lane (issue #2247), and before the budget
# resolution and `monitor-stage-start` event below so both read the
# concrete member actually launching rather than the set's own handle.
# `"$monitor_id:monitor"` rather than `"${cycle_id:-}:monitor"`: `cycle_id`
# is not assigned this run's own value until immediately ahead of
# `run_model_stage` below, but its value at that point is already known to
# be exactly this.
monitor_model_launch="$monitor_model"
stage_model_resolve_into monitor_model_launch "$monitor_model" "$monitor_id:monitor"
monitor_model_set_extra_json="$STAGE_MODEL_SET_EXTRA_JSON"
monitor_budget="$(stage_budget_resolve "$stage_budget_json" monitor '*' "$monitor_model_launch" '{}')"
monitor_backstop_min="$(jq -r '.backstop_min' <<<"$monitor_budget" 2>/dev/null || printf '')"
monitor_inactivity_min="$(jq -r '.inactivity_min' <<<"$monitor_budget" 2>/dev/null || printf '')"
[[ "$monitor_backstop_min" =~ ^[0-9]+$ ]] \
  || monitor_backstop_min="$(jq -nr --argjson p "$STAGE_BUDGET_PRIORS" '$p["monitor"].backstop')"
[[ "$monitor_inactivity_min" =~ ^[0-9]+$ ]] \
  || monitor_inactivity_min="$(jq -nr --argjson p "$STAGE_BUDGET_PRIORS" '$p["monitor"].inactivity')"
# The lock is held for one stage plus its filings, so it is sized from that
# one stage's own backstop with the same half-hour of headroom review-cycle.sh
# allows its own derivation.
lock_stale_after_sec=$(( (monitor_backstop_min + 30) * 60 ))

# --- Lock (M2) ---
acquire_lock() {
  if [[ -f "$lock_file" ]]; then
    local pid started_at host
    pid="$(jq -r '.pid // empty' "$lock_file" 2>/dev/null || true)"
    started_at="$(jq -r '.started_at // empty' "$lock_file" 2>/dev/null || true)"
    host="$(jq -r '.host // empty' "$lock_file" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      local started_epoch lock_now_epoch age_sec pgid
      started_epoch="$(date -d "$started_at" +%s 2>/dev/null || echo 0)"
      lock_now_epoch="$(date +%s)"
      age_sec=$(( lock_now_epoch - started_epoch ))
      if [[ -n "$host" && "$host" != "${HOSTNAME:-}" ]]; then
        # A pid is only meaningful in the PID namespace that minted it (#130).
        log_event "warning" "$(jq -nc --arg d "foreign monitor lock from pid $pid on host $host (age ${age_sec}s) taken over" '{detail: $d}')"
      else
        if kill -0 "$pid" 2>/dev/null && (( age_sec < lock_stale_after_sec )); then
          log_event "monitor-skipped" "$(jq -nc --arg d "monitor lock held by pid $pid, age ${age_sec}s" '{detail: $d}')"
          exit 0
        fi
        if kill -0 "$pid" 2>/dev/null; then
          pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
          if [[ -n "$pgid" ]]; then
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
        log_event "warning" "$(jq -nc --arg d "stale monitor lock from pid $pid (age ${age_sec}s) taken over" '{detail: $d}')"
      fi
    fi
  fi
  jq -n --argjson pid "$$" --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg host "${HOSTNAME:-}" \
    '{pid: $pid, started_at: $started_at, host: $host}' > "$lock_file"
  lock_acquired=1
}
acquire_lock

# --- Stand-down checks (M3) ---
# 3.1 Usage-limit cooldown, exactly as agent-cycle.sh 2.1 and review-cycle.sh
#     R3.1, scoped to monitor_model's own provider (issue #2135) — this
#     pipeline has exactly one stage and one model, resolved just above, so
#     there is nothing else here to scope separately the way agent-cycle.sh's
#     Implementer/Reviewer launches are: the log union (as fresh as the last
#     fetch) and fleet/limit.json (read live), later resume wins.
#     The union read skips a line that does not parse and fails only when it
#     could not read at all; that is logged as a `warning`, leaving the flag
#     carrier to decide alone (agent-ops#2037). A union that could not be built
#     (`union_build_ok`, reported where it was built) is not read at all.
monitor_check_provider="${MODEL_PROVIDER[$monitor_model]:-anthropic}"
union_record=""
if (( union_build_ok )) && [[ -s "$union_log" ]]; then
  union_record="$(limit_union_record_for "$monitor_check_provider" < "$union_log" 2>&1)" \
    || { log_event "warning" "$(jq -nc --arg d "the fleet log union could not be read for the usage-limit stand-down; fleet/limit.json decides alone: ${union_record:0:500}" '{detail: $d}')"
         union_record=""; }
fi
governing="$(limit_later_record "$union_record" "$(limit_flag_record_for \
  "$(fleet_flag_fetch "$state_repo" "$state_dir" limit)" "$monitor_check_provider")")"
[[ -n "$governing" ]] || governing='{}'
resume_at="$(jq -r '.resume_at // empty' <<<"$governing" 2>/dev/null || true)"
resume_epoch=0
if [[ -n "$resume_at" ]]; then
  resume_epoch="$(date -d "$resume_at" +%s 2>/dev/null || echo 0)"
fi
if (( resume_epoch > $(date +%s) )); then
  log_event "monitor-stand-down" "$(jq -nc --arg r "usage-limit cooldown ($monitor_check_provider) $(limit_describe "$resume_at" \
    "$(jq -r '.class // "other"' <<<"$governing" 2>/dev/null || echo other)" \
    "$(limit_reset_known "$governing")")" --arg p "$monitor_check_provider" \
    '{reason: $r, cause: "usage-limit", provider: $p}')"
  exit 0
fi

# 3.2 Defer to a live implementation or review cycle (REVIEW-PIPELINE-SPEC
#     R3.2's pattern, widened by one lock). Three heavy `claude` runs must not
#     overlap on one quota, and the Monitor is the one of the three that can
#     always wait: its own trigger is an hourly tick, so deferring costs an
#     hour, while deferring a cycle costs the item it had already claimed.
#     Widened rather than copied, because the reason R3.2 gives — "two heavy
#     claude runs must not overlap" — applies to the review cycle identically,
#     and the review pipeline is the longer-running of the two.
peer_pid=""
peer_which=""
if peer_pid="$(peer_pipeline_running "$impl_lock_file")"; then
  peer_which="implementation cycle"
elif peer_pid="$(peer_pipeline_running "$review_lock_file")"; then
  peer_which="review cycle"
fi
if [[ -n "$peer_which" ]]; then
  log_event "monitor-stand-down" "$(jq -nc --arg r "$peer_which running (pid $peer_pid)" \
    '{reason: $r, cause: "peer-pipeline-busy"}')"
  exit 0
fi

# --- Is this tick due? (M4) ---
# The crontab line is hourly; this is what makes the cadence
# `schedule.monitor_hour` daily plus one run within the hour after a page
# fires. supercronic has no way to express "at 05:00, and also whenever X",
# and a second crontab line could not see X either — so the schedule is one
# hourly firing and the decision lives here, in the one place that can read
# the fleet's own log.
#
# Two independent triggers, whichever fires first:
#
#   daily   this tick's UTC hour is `schedule.monitor_hour` and no monitor
#           report has been written for today's UTC date anywhere in the
#           fleet. "Anywhere in the fleet" rather than "on this node" is what
#           makes the daily run one run rather than one per active node.
#   pager   the newest `pager-fired` in the union log is newer than the newest
#           monitor report. This is "within the hour after any pager-fired
#           event" as an hourly tick can express it — and it is self-limiting,
#           because writing the report advances the comparison past the event
#           that triggered it.
#
# `--once` bypasses both: an operator asking for a run now is the trigger.
last_report_ts="$(jq -r -R -n '
  [ inputs | select(length > 0) | (fromjson? // empty)
    | select(type == "object") | select(.event == "monitor-report-written")
    | .ts // empty ] | sort | last // ""' "$monitor_union_log" 2>/dev/null || true)"
report_written_today="$(jq -r -R -n --arg d "$monitor_date" '
  [ inputs | select(length > 0) | (fromjson? // empty)
    | select(type == "object") | select(.event == "monitor-report-written")
    | select((.date // "") == $d) ] | length' "$monitor_union_log" 2>/dev/null || printf 0)"
[[ "$report_written_today" =~ ^[0-9]+$ ]] || report_written_today=0
last_pager_fired_ts="$(jq -r -R -n '
  [ inputs | select(length > 0) | (fromjson? // empty)
    | select(type == "object") | select(.event == "pager-fired")
    | .ts // empty ] | sort | last // ""' "$union_log" 2>/dev/null || true)"

monitor_trigger=""
if (( ONCE || DRY_RUN )); then
  monitor_trigger="requested"
elif (( 10#$monitor_hour_now == monitor_hour )) && (( report_written_today == 0 )); then
  monitor_trigger="daily"
elif [[ -n "$last_pager_fired_ts" ]] && [[ "$last_pager_fired_ts" > "$last_report_ts" ]]; then
  monitor_trigger="pager"
fi

if [[ -z "$monitor_trigger" ]]; then
  log_event "monitor-stand-down" "$(jq -nc --arg h "$monitor_hour" --arg lr "$last_report_ts" \
    '{reason: ("not due — the daily slot is hour " + $h + " UTC and no pager has fired since the last report"),
      cause: "not-due", monitor_hour: $h, last_report_ts: $lr}')"
  exit 0
fi

# --- Claim this slot fleet-wide (M5) ---
# Several active nodes fire this hourly line, and every one of them reaches
# the same verdict about the same slot. Without a claim they would all run,
# all spend a model, and all file the same findings — the dedup below would
# keep the duplicates off GitHub, but only after the money was spent. One
# create-only file claim through lib/claim.sh settles it, on the same
# pseudo-slug pattern lib/pager.sh uses for its own per-window evaluation and
# the Enabler for its per-item engagement: the claims live under
# `claims/monitor/`, where no target repository's can collide with them.
#
# `state_repo` unset is single-node operation and a file claim is vacuously
# won (lib/claim.sh), which is exactly right: one node cannot race itself.
#
# The slot key carries the hour for a pager-triggered run and only the date
# for the daily one, so the day's scheduled run is claimed once however many
# ticks reach it, while two pages firing in two different hours each get their
# own run.
case "$monitor_trigger" in
  daily) slot_key="$monitor_date" ;;
  *)     slot_key="${monitor_date}T${monitor_hour_now}" ;;
esac
claim_rc=0
if ! (( DRY_RUN )); then
  CLAIM_NODE="$node_name" CLAIM_CYCLE="$monitor_id" \
    CLAIM_ITEM="monitor-$slot_key" CLAIM_SOURCE="monitor" \
    "$SCRIPT_DIR/lib/claim.sh" claim file monitor "$slot_key" \
    >>"$run_dir/claim.log" 2>&1 || claim_rc=$?
  if (( claim_rc == 3 )); then
    log_event "monitor-skipped" "$(jq -nc --arg s "$slot_key" \
      '{detail: ("slot " + $s + " is already claimed by another node"), slot: $s}')"
    exit 0
  elif (( claim_rc != 0 )); then
    # Fail closed, for lib/claim.sh's own reason: a node that could not claim
    # could not have filed the findings either.
    log_event "monitor-skipped" "$(jq -nc --arg s "$slot_key" \
      '{detail: ("could not claim slot " + $s + " — standing down, fail closed"), slot: $s}')"
    exit 0
  fi
fi

# --- Gather what only the forge can answer (M6) ---
# Four listings, once a day. Each degrades to `[]` rather than failing: a
# monitor run against an unreachable forge still has the whole of the fleet's
# own records to read, and a report that says "the forge was unreadable" is
# worth more than no report.
gh_json_or_empty() {  # gh_json_or_empty <gh args...>
  local out
  out="$(gh "$@" 2>/dev/null || true)"
  jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1 || out='[]'
  printf '%s' "$out"
}

since_iso="$(monitor_digest_since "$now_epoch" 24)"
open_pages_json='[]'
if [[ -n "$pager_repo" ]]; then
  open_pages_json="$(gh_json_or_empty issue list -R "$pager_repo" --label "pw::pager" \
    --state open --limit 100 --json number,url,title,body,createdAt,assignees,comments)"
fi
forge_prs_json='[]'
forge_issues_json='[]'
forge_escalations_json='[]'
if [[ -n "$escalation_repo" ]]; then
  forge_prs_json="$(gh_json_or_empty pr list -R "$escalation_repo" --state all --limit 100 \
    --search "created:>=$since_iso" --json number,url,title,state,createdAt,labels)"
  forge_issues_json="$(gh_json_or_empty issue list -R "$escalation_repo" --state all --limit 100 \
    --search "created:>=$since_iso" --json number,url,title,state,createdAt,labels)"
  forge_escalations_json="$(gh_json_or_empty issue list -R "$escalation_repo" \
    --label "$enabler_escalation_label" --state all --limit 100 \
    --search "created:>=$since_iso" --json number,url,title,state,createdAt,labels)"
fi

# Every repository this run may file into: the configured targets plus the
# escalation repository. A finding naming anything else is refused rather than
# filed — a monitor that could open an issue in an arbitrary repository is a
# monitor whose blast radius is the whole forge.
filing_repos_json="$(jq -nc --argjson r "$repos_json" --arg e "$escalation_repo" \
  '([ $r[]? | .slug ] + (if $e == "" then [] else [$e] end)) | unique')"

# What previous monitor runs already filed and nobody has closed: one listing
# per repository, matched on the `monitor-finding-key:` marker every filing
# carries in its body. This is the search-first half of M13 — the dedup is
# performed here, mechanically, not asked of the stage.
open_findings_json='[]'
while IFS= read -r filing_repo; do
  [[ -n "$filing_repo" ]] || continue
  repo_findings="$(gh_json_or_empty issue list -R "$filing_repo" --state open --limit 200 \
    --search "monitor-finding-key in:body" --json number,url,title,body)"
  open_findings_json="$(jq -nc --argjson a "$open_findings_json" --argjson b "$repo_findings" \
    --arg repo "$filing_repo" '
    $a + ([ $b[]
            | . as $issue
            | ([ (.body // "") | scan("monitor-finding-key: ([a-z0-9][a-z0-9-]*)") | .[0] ] | unique)[]
            | {key: ., repo: $repo, number: $issue.number, url: $issue.url, title: $issue.title} ])' \
    2>/dev/null || printf '%s' "$open_findings_json")"
done < <(jq -r '.[]' <<<"$filing_repos_json")

# --- Promoted findings (issue #1285, part 6 of #1126's findings) ------------
# A finding key that repeats across `monitor_promote_after` reports gets
# turned into a pager-invariant proposal by the Script, mechanically, rather
# than filed (or dedup-cited) by hand for ever. Two independent tracks:
#
#   PROMOTED   an issue already exists — a `monitor-promoted` event carries
#              this key. Read from the fleet's own monitor-log union, exactly
#              as M13's open-findings dedup is a search over the fleet's
#              record rather than a per-finding live search.
#   RETIRED    the invariant the promotion proposed now actually exists — a
#              `pager-fired`/`pager-cleared` transition for this key has been
#              logged (proof the key is registered and lib/pager.sh evaluated
#              it), or this checkout's own lib/pager-invariants.sh registers
#              it (a key that exists in code but has never yet fired or
#              cleared). Past this point the key needs no further mention
#              anywhere — not "promoted" in the digest, not in the report.
#
# lib/pager.sh and lib/pager-invariants.sh are sourced at the top of this
# script for exactly this membership check and nothing else: no evaluation,
# no filing, no fleet-wide claim — those are the Publisher's own, and stay
# there.
# The default (180) is the function's own; only the key names matter here,
# never node-stale's filing hysteresis, so the explicit argument is only to
# still pass one when this call is not the Publisher's own (which reads
# pager_stale_file_after_minutes for exactly that hysteresis).
pager_register_builtin_invariants 180 >/dev/null 2>&1 || true
registered_keys_json="$(pager_registered_keys | jq -R -s -c 'split("\n") | map(select(length > 0))')"

# monitor_key_retired KEY -> true (0) once its invariant exists, in either
# sense above; false (1) otherwise.
monitor_key_retired() {
  local key="$1"
  jq -e --arg k "$key" 'index($k) != null' <<<"$registered_keys_json" >/dev/null 2>&1 && return 0
  [[ -s "$union_log" ]] || return 1
  jq -e -R -n --arg k "$key" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "pager-fired" or .event == "pager-cleared")
      | select((.key // "") == $k) ] | length > 0
  ' "$union_log" >/dev/null 2>&1
}

# monitor_key_prior_reports KEY -> how many past monitor-report-written events
# (this run's own not yet written) already carried this key in their ledger,
# whatever the outcome was — a restatement is a restatement whether the
# earlier attempt was filed, already-open, deferred or proposed. This is what
# `monitor_promote_after` is measured against: "a previous report also
# carried it" (issue #1285), not "a previous *run*" — two pager-triggered runs
# inside one calendar day both append to the same day's report, so counting
# by monitor-report-written events rather than by date is the same thing for
# the ordinary daily cadence and simpler to reason about than a day boundary.
monitor_key_prior_reports() {
  local key="$1"
  jq -r -R -n --arg k "$key" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "monitor-report-written")
      | select([(.ledger // [])[] | select(.key == $k)] | length > 0) ] | length
  ' "$monitor_union_log" 2>/dev/null || printf 0
}

# monitor_key_prior_evidences KEY -> JSON array of past reports' own evidence
# text for this key (the `evidence` field every ledger row now carries — see
# monitor_ledger below), oldest first, so a promotion's own issue body can
# cite what each earlier report actually said rather than only this run's.
monitor_key_prior_evidences() {
  local key="$1"
  jq -c -R -n --arg k "$key" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "monitor-report-written")
      | (.ledger // [])[] | select(.key == $k) | (.evidence // "") | select(length > 0) ]
  ' "$monitor_union_log" 2>/dev/null || printf '[]'
}

# Every key promoted so far, latest event per key (a key is promoted at most
# once in the ordinary run of this script, but latest-wins if it were ever
# hand-edited — the same rule lib/pager.sh's own pager_register follows for a
# re-registered key).
promoted_all_json="$(jq -c -R -n '
  [ inputs | select(length > 0) | (fromjson? // empty)
    | select(.event == "monitor-promoted") | {key: (.key // ""), issue: (.issue // "")} ]
  | group_by(.key) | map(last)
  ' "$monitor_union_log" 2>/dev/null)" || promoted_all_json='[]'
[[ -n "$promoted_all_json" ]] || promoted_all_json='[]'

# Split into retired (drop from the digest and the report entirely) and
# open (still promoted, still worth telling the model not to restate).
retired_keys_json='[]'
promoted_open_json='[]'
while IFS= read -r promoted_row; do
  [[ -n "$promoted_row" ]] || continue
  promoted_key="$(jq -r '.key' <<<"$promoted_row" 2>/dev/null || true)"
  [[ -n "$promoted_key" ]] || continue
  if monitor_key_retired "$promoted_key"; then
    retired_keys_json="$(jq -c --arg k "$promoted_key" '. + [$k]' <<<"$retired_keys_json")"
  else
    promoted_open_json="$(jq -c --argjson r "$promoted_row" '. + [$r]' <<<"$promoted_open_json")"
  fi
done < <(jq -c '.[]' <<<"$promoted_all_json")

# --- Build the digest (M6/M7) ---
digest_json="$(monitor_digest_build \
  "$(jq -nc --arg f "$since_iso" --arg t "$(date -u -d "@$now_epoch" +%Y-%m-%dT%H:%M:%SZ)" \
     --arg n "$node_name" '{from: $f, to: $t, hours: 24, node: $n}')" \
  "$(monitor_digest_events "$union_log" "$since_iso" 3)" \
  "$(monitor_digest_pager "$union_log" "$since_iso" "$open_pages_json")" \
  "$(monitor_digest_nodes "$node_name" "$state_dir" "$peers_dir")" \
  "$(monitor_digest_work "$union_log" "$since_iso")" \
  "$(monitor_digest_forge "$forge_prs_json" "$forge_issues_json" "$forge_escalations_json")" \
  "$(monitor_digest_gotchas "$SCRIPT_DIR/docs/spec/implementation/gotchas.md" \
       "$SCRIPT_DIR/docs/spec/review/README.md" "$SCRIPT_DIR/docs/spec/monitor.md" \
       "$SCRIPT_DIR/docs/spec/dashboard/README.md")" \
  "$(monitor_digest_promoted "$promoted_open_json")" \
  "$monitor_peers_json" \
  "$(monitor_digest_limits "$union_log" "$now_epoch")" \
  "$(monitor_digest_stuck_evaluations "$union_log" "$since_iso" "$now_epoch" \
       "$monitor_stuck_pager_eval_after_hours")")"

digest_file="$run_dir/digest.md"
IFS=$'\t' read -r digest_rung digest_bytes \
  < <(monitor_digest_render "$digest_json" "$monitor_max_input_bytes" "$digest_file")
log_event "monitor-digest-built" "$(jq -nc --argjson rung "$digest_rung" --argjson bytes "$digest_bytes" \
  --arg trigger "$monitor_trigger" --arg since "$since_iso" \
  --argjson pages "$(jq 'length' <<<"$open_pages_json")" \
  --argjson open_findings "$(jq 'length' <<<"$open_findings_json")" \
  '{rung: $rung, bytes: $bytes, trigger: $trigger, since: $since,
    open_pages: $pages, open_findings: $open_findings}')"

if (( DRY_RUN )); then
  cat "$digest_file"
  exit 0
fi

# --- The Monitor stage (M10) ---
monitor_input_json="$(jq -nc \
  --arg date "$monitor_date" --arg node "$node_name" --arg id "$monitor_id" \
  --arg trigger "$monitor_trigger" --arg report "$report_rel" \
  --argjson budget "$monitor_max_filings" \
  --argjson tactical "$monitor_tactical_keys_json" \
  --argjson repos "$filing_repos_json" \
  --arg escalation_repo "$escalation_repo" \
  --arg pager_repo "$pager_repo" \
  --argjson open_findings "$open_findings_json" \
  '{monitor_date: $date, node: $node, monitor_id: $id, trigger: $trigger,
    report_path: $report, max_filings: $budget, tactical_keys: $tactical,
    filing_repositories: $repos, escalation_repository: $escalation_repo,
    pager_repository: $pager_repo, open_findings: $open_findings}')"

monitor_prompt="$(stage_prompt_text "$PROMPTS_DIR" "$state_dir" monitor "$prompt_overrides_json")

## Runtime input for this run

\`\`\`json
$(jq . <<<"$monitor_input_json")
\`\`\`

## The digest

$(cat "$digest_file")
"

out_file="$run_dir/monitor.out"
assert_in_workspace "$run_dir"
log_event "monitor-stage-start" "$(jq -nc --arg m "$monitor_model_launch" \
  --argjson b "$monitor_budget" --argjson s "$monitor_model_set_extra_json" \
  --argjson bs "$monitor_backstop_min" --argjson is "$monitor_inactivity_min" \
  --argjson digest_bytes "$digest_bytes" --argjson digest_rung "$digest_rung" \
  '{model: $m} + (if ($b | type) == "object" then $b else {} end)
   + {backstop_min: $bs, inactivity_min: $is, digest_bytes: $digest_bytes, digest_rung: $digest_rung} + $s')"
# `run_model_stage`'s own credential-lane draw (issue #2241, D30) seeds on
# the global `cycle_id`, which agent-cycle.sh sets once per cycle but this
# script never did — leaving every monitor launch on this node seeded on the
# empty string forever, so the configured lane weights could never be
# realised here (review round on PR #2385). `$monitor_id` is this launch's
# own identifier, already unique per run (date, node and pid).
cycle_id="$monitor_id"
if run_model_stage monitor "$(( monitor_backstop_min * 60 ))" "$monitor_model_launch" \
     "$monitor_prompt" "$out_file" "$run_dir" "$(( monitor_inactivity_min * 60 ))"; then
  monitor_rc=0
else
  monitor_rc=$?
fi
# `stage-end`, with `stage: "monitor"` — the event name and field
# `lib/stage-health.sh` already reads, so this pipeline's verdict needs no
# second reader (M17).
log_event "stage-end" "$(jq -nc --argjson rc "$monitor_rc" --arg kr "$stage_kill_reason" \
  --argjson m "$(metering_fields "$monitor_model_launch" "$out_file" "$stage_gaps_json" "$stage_lane_json")" \
  '{stage: "monitor", exit_code: $rc} + (if $kr == "" then {} else {kill_reason: $kr} end) + $m')"
watchdog_warning="$(stage_watchdog_warning monitor || true)"
if [[ -n "$watchdog_warning" ]]; then
  log_event "warning" "$watchdog_warning"
fi
stage_lane_mismatch_standdown "${state_dir:-}" monitor || true
if (( ONCE )); then
  cat "$out_file"
  # `if`, not a trailing `&&`: an empty stderr file is the common case, and a
  # trailing `&&` whose test fails leaves a non-zero status at exactly the
  # place `set -e` acts on — the trap review-cycle.sh's own dump_stage_output
  # comment records paying for once.
  if [[ -s "$out_file.stderr" ]]; then
    cat "$out_file.stderr" >&2
  fi
fi

detect_and_log_limit_hit "$out_file" || true

result_text="$(jq -r '.result // empty' "$out_file" 2>/dev/null || true)"
result_json="$(extract_json_result "$result_text" 2>/dev/null || true)"

if (( monitor_rc != 0 )) || [[ -z "$result_json" ]] \
   || [[ "$(jq -r '.status // empty' <<<"$result_json")" != "complete" ]]; then
  # A refused request (requirement 4i's own classification, shared with every
  # implementation-pipeline stage via lib/stage-attempt.sh) is not a crash:
  # "the Monitor exited 1" is a true but useless account of a lapsed login or
  # an unscoped key, the same gap #641/#1073 closed for the Co-Ordinator et
  # al. (agent-ops#2864). Checked ahead of the bare-exit-code branches below
  # so a refusal is never misreported as a generic non-zero exit.
  stage_refusal="$(stage_api_refusal "$out_file")"
  stderr_tail=""
  if [[ -n "$stage_refusal" ]]; then
    detail="the Monitor was refused by the API before it could run: $stage_refusal: $(stage_api_refusal_message "$out_file")"
  elif (( monitor_rc == 124 )); then
    detail="the Monitor timed out"
  elif (( monitor_rc != 0 )); then
    # `detail` itself stays exactly "the Monitor exited $monitor_rc" — it is
    # what crash-loop-style grouping counts consecutive failures on, and a
    # moving stderr snippet folded into it would break that grouping the same
    # way a moving token already did once (lib/stage-attempt.sh's own
    # comments). The diagnostic goes in the sibling field below instead.
    detail="the Monitor exited $monitor_rc"
    [[ -s "$out_file.stderr" ]] && stderr_tail="$(tail -c 600 "$out_file.stderr")"
  else
    detail="the Monitor returned no usable completion"
  fi
  log_event "attempt-failed" "$(jq -nc --arg d "$detail" --arg st "$stderr_tail" \
    '{stage: "monitor", detail: $d, stage_failure: true}
     + (if $st == "" then {} else {stderr_tail: $st} end)')"
  exit 0
fi

# --- Filing (M11-M14) --------------------------------------------------------
# Everything below is the Script's own write. The stage returned findings; it
# was told to write nothing, and it holds no instruction that would let it.

# The provenance line every filing carries, and the citation the report uses
# for the same finding — one form, spelled once (requirement 34a's rule
# applied to a two-writer string). `M-<nn>` numbers within the day rather than
# within the run, so a pager-triggered second run cannot reuse the morning's
# numbers on a different finding.
monitor_provenance() {  # monitor_provenance <index>
  printf 'Monitor: monitor/%s M-%02d' "$monitor_date" "$1"
}

# monitor_claim_index — take the next `M-<nn>` for this day.
#
# Called only where a number is about to be written into an issue body, never
# on every stated finding, so a citation and a filing are one-to-one: no
# `M-<nn>` ever names a row that no issue carries. A ledger row with no number
# renders `—` and is identified by its finding key instead, which is what the
# dedup and the next run both read anyway. The one gap this can leave is a
# number claimed for a create the forge then refused; that is a number spent
# on an attempt, and the row records it as `failed`.
monitor_claim_index() { finding_index=$(( finding_index + 1 )); }

# The highest M-<nn> the day's report already carries, so this run's first
# finding continues from it. A fresh day (no report file) starts at zero.
finding_index=0
if [[ -s "$report_file" ]]; then
  finding_index="$(grep -oE "Monitor: monitor/$monitor_date M-[0-9]+" "$report_file" 2>/dev/null \
    | grep -oE '[0-9]+$' | sort -n | tail -n1 || true)"
  [[ "$finding_index" =~ ^[0-9]+$ ]] || finding_index=0
  finding_index=$(( 10#$finding_index ))
fi

findings_json="$(jq -c '[.findings // [] | .[]]' <<<"$result_json" 2>/dev/null || printf '[]')"
# A retired key (M13b) is dropped before anything else touches it: no ledger
# row, no report row, nothing — the same as if the model had never stated it.
# The model was told not to restate it (the digest carries no promoted-key
# entry for a retired key at all); this is the mechanical backstop for the
# case where it does anyway.
if jq -e 'length > 0' <<<"$retired_keys_json" >/dev/null 2>&1; then
  findings_json="$(jq -c --argjson r "$retired_keys_json" \
    'map(select((.key // "") as $k | ($r | index($k)) == null))' \
    <<<"$findings_json" 2>/dev/null || printf '%s' "$findings_json")"
fi
triage_json="$(jq -c '[.page_triage // [] | .[]]' <<<"$result_json" 2>/dev/null || printf '[]')"
report_markdown="$(jq -r '.report_markdown // ""' <<<"$result_json" 2>/dev/null || true)"

filed_count=0
ledger_file="$run_dir/ledger.jsonl"
: > "$ledger_file"

# monitor_ledger OUTCOME FINDING_JSON INDEX NUMBER URL DETAIL
monitor_ledger() {
  jq -nc --arg outcome "$1" --argjson f "$2" --argjson idx "$3" \
    --arg number "$4" --arg url "$5" --arg detail "$6" \
    '{outcome: $outcome, index: $idx, key: ($f.key // ""), class: ($f.class // ""),
      title: ($f.title // ""), repo: ($f.repo // ""), config_key: ($f.config_key // ""),
      number: (if $number == "" then null else ($number | tonumber) end),
      url: (if $url == "" then null else $url end), detail: $detail,
      evidence: (($f.body // "") | .[0:4000])}' >> "$ledger_file"
}

# monitor_open_finding KEY -> "<number>\t<url>" for an already-open filing
# carrying KEY, or nothing. The search-first dedup of M13, answered from the
# listing taken before the stage ran rather than from a fresh call per
# finding: one read per repository, not one per finding.
monitor_open_finding() {
  jq -r --arg k "$1" 'map(select(.key == $k)) | first
                      | if . == null then empty else "\(.number)\t\(.url)" end' \
    <<<"$open_findings_json" 2>/dev/null || true
}

# monitor_create_issue REPO TITLE BODY_FILE LABEL ASSIGNEE [PRIORITY] ->
#   "<number>\t<url>"
# One create, with the retry-without-label every filer makes
# (`issue_create_with_retry`, lib/issue-file.sh) and for the same reason: a
# repository whose label catalogue has not been ensured yet must still get
# its issue. PRIORITY (agent-ops#2422), one of Urgent/High/Medium/Low,
# applies through `issue_priority_apply`'s own ratchet on a fresh create
# only — a dedup hit (M13's `monitor_open_finding`, above) never reaches
# this function at all, so there is no existing issue's band to touch here.
# `issue_priority_apply` (lib/issue-priority.sh) is sourced lazily, right
# before this uses it, the same pattern lib/pager.sh's `_pager_create_issue`,
# lib/merge-budget.sh and lib/tech-debt-file.sh's `_techdebt_apply_priority`
# use, and for the same reason: that file's source-time `mktemp -d` is a cost
# only the branch that actually bands an issue should pay. This file's own
# top-level sources do not include it — lib/pager.sh (line 137) is the only
# route to it and sources it lazily too — so without this guard the call
# below runs undefined, and its `>/dev/null 2>&1 || true` swallows the
# `command not found`: both of this script's banded filings (M14a's
# mechanical finding at `High`, M13a's promoted pager invariant at `Medium`)
# would file at the unset default with nothing saying so.
monitor_create_issue() {
  local repo="$1" title="$2" body_file="$3" label="$4" assignee="$5" priority="${6:-}"
  local result number
  result="$(issue_create_with_retry "$repo" "$title" "$body_file" "$label" "$assignee")" || return 1
  [[ -n "$result" ]] || return 1
  number="${result%%$'\t'*}"
  case "$priority" in
    Urgent | High | Medium | Low)
      if ! declare -F issue_priority_apply >/dev/null 2>&1; then
        # shellcheck source=lib/issue-priority.sh
        . "$SCRIPT_DIR/lib/issue-priority.sh"
      fi
      issue_priority_apply "$repo" "$number" "$priority" >/dev/null 2>&1 || true
      ;;
  esac
  printf '%s' "$result"
}

while IFS= read -r finding; do
  [[ -n "$finding" ]] || continue
  f_key="$(jq -r '.key // ""' <<<"$finding")"
  f_class="$(jq -r '.class // ""' <<<"$finding")"
  f_title="$(jq -r '.title // ""' <<<"$finding")"
  f_body="$(jq -r '.body // ""' <<<"$finding")"
  f_repo="$(jq -r '.repo // ""' <<<"$finding")"
  f_config_key="$(jq -r '.config_key // ""' <<<"$finding")"
  f_options="$(jq -r '.options // ""' <<<"$finding")"

  # A key is what the dedup and the provenance both hang on, so a malformed
  # one is refused rather than normalised: a run that quietly rewrote a key
  # would file a second issue against the first run's finding.
  if [[ ! "$f_key" =~ ^[a-z0-9][a-z0-9-]{2,63}$ ]] || [[ -z "$f_title" ]]; then
    monitor_ledger refused "$finding" 0 "" "" "the finding carries no usable finding_key or title"
    continue
  fi

  # --- Promotion (issue #1285, M13a/M13b) --------------------------------
  # Already promoted: nothing new to file, whatever class this run gave it —
  # the tracked pager-invariant proposal already covers it. Checked ahead of
  # M13's own already-open dedup below, since a mechanical finding this
  # promoted a while ago would otherwise reach that check first every time
  # and never reach this one again.
  already_promoted_issue="$(jq -r --arg k "$f_key" \
    'map(select(.key == $k)) | first | .issue // empty' <<<"$promoted_all_json" 2>/dev/null || true)"
  if [[ -n "$already_promoted_issue" ]]; then
    monitor_ledger already-promoted "$finding" 0 "" "$already_promoted_issue" \
      "this key was already promoted to a pager-invariant proposal"
    continue
  fi

  prior_reports="$(monitor_key_prior_reports "$f_key")"
  [[ "$prior_reports" =~ ^[0-9]+$ ]] || prior_reports=0
  promote_total=$(( prior_reports + 1 ))
  if (( monitor_promote_after > 0 )) && (( promote_total >= monitor_promote_after )); then
    if [[ -z "$pager_repo" ]]; then
      monitor_ledger promotion-proposed "$finding" 0 "" "" \
        "restated in $promote_total reports (monitor_promote_after=$monitor_promote_after) — no pager_repo or crash_loop_repo is configured, so there is nowhere to file the invariant proposal"
      continue
    fi
    # A promotion is a GitHub item like any other class's filing, so it is
    # counted against the same M12 budget rather than created on top of it —
    # `monitor_max_filings_per_run: 0` disables all filing, promotions
    # included, and a promotion past an already-spent budget is deferred and
    # re-offered next run exactly as a mechanical/strategic filing is
    # (`monitor_key_prior_reports` counts a `deferred` row the same as any
    # other outcome, so the repeat count is preserved across the defer).
    if (( monitor_max_filings == 0 )); then
      monitor_ledger deferred "$finding" 0 "" "" \
        "restated in $promote_total reports (monitor_promote_after=$monitor_promote_after) — monitor_max_filings_per_run is 0 — this run files nothing and reports everything"
      continue
    fi
    if (( filed_count >= monitor_max_filings )); then
      monitor_ledger deferred "$finding" 0 "" "" \
        "restated in $promote_total reports (monitor_promote_after=$monitor_promote_after) — the run's filing budget (monitor_max_filings_per_run=$monitor_max_filings) was already spent"
      continue
    fi
    monitor_claim_index
    body_file="$run_dir/finding-$finding_index.md"
    prior_evidence_json="$(monitor_key_prior_evidences "$f_key")"
    {
      printf 'The finding `%s` has now been restated across %d Monitor reports — the `monitor_promote_after` threshold for turning a repeat finding into a deterministic pager invariant rather than a recurring issue (agent-ops#1285).\n\n' \
        "$f_key" "$promote_total"
      printf '## %s\n\n' "$f_title"
      printf '### Detection rule and evidence, by report\n\n'
      evidence_n=0
      while IFS= read -r prior_evidence; do
        [[ -n "$prior_evidence" ]] || continue
        evidence_n=$(( evidence_n + 1 ))
        printf '#### Report %d\n\n%s\n\n' "$evidence_n" "$prior_evidence"
      done < <(jq -r '.[]' <<<"$prior_evidence_json" 2>/dev/null)
      evidence_n=$(( evidence_n + 1 ))
      printf '#### Report %d (this run)\n\n%s\n\n' "$evidence_n" "$f_body"
      printf '## What to build\n\nAdd a new invariant to `lib/pager-invariants.sh` for the fact described above, and register it in `pager_register_builtin_invariants`, so the fleet catches this automatically instead of depending on the Pipeline Monitor noticing it again.\n\n'
      printf -- '---\n%s\nmonitor-finding-key: %s\n' "$(monitor_provenance "$finding_index")" "$f_key"
    } > "$body_file"
    labels_reconcile_role "$CONFIG_FILE" "$SCHEMA_FILE" "$pager_repo" target >/dev/null 2>&1 || true
    # Medium (agent-ops#2422): proposing a new pager invariant is tooling
    # work, not a live defect — the finding it restates has already been
    # filed (or not) under its own class's own band.
    promoted_created="$(monitor_create_issue "$pager_repo" "pager: add invariant $f_key" \
      "$body_file" "pw::type:tech-debt" "" "Medium" || true)"
    if [[ -n "$promoted_created" ]]; then
      promoted_url="${promoted_created#*$'\t'}"
      log_event "monitor-promoted" "$(jq -nc --arg k "$f_key" --arg i "$promoted_url" '{key: $k, issue: $i}')"
      monitor_ledger promoted "$finding" "$finding_index" \
        "${promoted_created%%$'\t'*}" "$promoted_url" \
        "restated in $promote_total reports — promoted to a pager-invariant proposal"
      promoted_all_json="$(jq -c --arg k "$f_key" --arg i "$promoted_url" \
        '. + [{key: $k, issue: $i}]' <<<"$promoted_all_json")"
      filed_count=$(( filed_count + 1 ))
    else
      monitor_ledger promotion-failed "$finding" "$finding_index" "" "" \
        "restated in $promote_total reports — the pager-invariant proposal could not be filed; re-offered next run"
    fi
    continue
  fi

  # Already open from an earlier run: nothing is filed, and the report cites
  # the issue that is already carrying it (M13). No `M-<nn>` is spent on it —
  # see `monitor_claim_index` below.
  existing="$(monitor_open_finding "$f_key")"
  if [[ -n "$existing" ]]; then
    monitor_ledger already-open "$finding" 0 \
      "${existing%%$'\t'*}" "${existing#*$'\t'}" "an open issue already carries this finding key"
    continue
  fi

  case "$f_class" in
    tactical)
      # Always a proposal in the report; a filing only for a key the owner has
      # delegated (M14). The default is an empty list, so a fresh installation
      # proposes every lever and moves none.
      if [[ -z "$f_config_key" ]] \
         || ! jq -e --arg k "$f_config_key" 'index($k) != null' <<<"$monitor_tactical_keys_json" >/dev/null 2>&1; then
        monitor_ledger proposed "$finding" 0 "" "" \
          "tactical: $f_config_key is not in monitor_tactical_keys, so this is proposed in the report only"
        continue
      fi
      ;;
    mechanical|strategic) ;;
    *)
      monitor_ledger refused "$finding" 0 "" "" \
        "unknown finding class: $f_class"
      continue
      ;;
  esac

  if (( monitor_max_filings > 0 )) && (( filed_count >= monitor_max_filings )); then
    monitor_ledger deferred "$finding" 0 "" "" \
      "the run's filing budget (monitor_max_filings_per_run=$monitor_max_filings) was already spent"
    continue
  fi
  if (( monitor_max_filings == 0 )); then
    monitor_ledger deferred "$finding" 0 "" "" \
      "monitor_max_filings_per_run is 0 — this run files nothing and reports everything"
    continue
  fi

  created=""
  case "$f_class" in
    mechanical)
      if ! jq -e --arg r "$f_repo" 'index($r) != null' <<<"$filing_repos_json" >/dev/null 2>&1; then
        monitor_ledger refused "$finding" 0 "" "" \
          "mechanical: $f_repo is not a repository this installation configures"
        continue
      fi
      monitor_claim_index
      body_file="$run_dir/finding-$finding_index.md"
      {
        printf '%s\n\n' "$f_body"
        printf -- '---\n%s\nmonitor-finding-key: %s\n' "$(monitor_provenance "$finding_index")" "$f_key"
      } > "$body_file"
      labels_reconcile_role "$CONFIG_FILE" "$SCHEMA_FILE" "$f_repo" target >/dev/null 2>&1 || true
      # High (agent-ops#2422): a mechanical finding is a reasoning or logic
      # defect in the pipeline's own code, caught live — a correctness
      # issue, not wording or tidying.
      created="$(monitor_create_issue "$f_repo" "$f_title" "$body_file" "pw::type:tech-debt" "" "High" || true)"
      ;;
    tactical)
      if [[ -z "$escalation_repo" ]]; then
        monitor_ledger proposed "$finding" 0 "" "" \
          "tactical: no crash_loop_repo or pager_repo is configured, so there is nowhere to record the decision"
        continue
      fi
      monitor_claim_index
      body_file="$run_dir/finding-$finding_index.md"
      # The decide-tactical seam's own durable record: filed, then closed
      # immediately, exactly as lib/enabler.sh's `create_decision_log_issue`
      # and lib/pager.sh's `config-lever` class do. Reopening it is the veto
      # `scripts/sweep-decision-vetoes.sh` sweeps for (#937).
      {
        printf '## Tactical decision: `%s`\n\n%s\n\n' "$f_config_key" "$f_body"
        printf 'Reopening this issue vetoes the decision (#937).\n\n'
        printf 'This record states a decision; it changes no configuration. `config.json` reaches a\n'
        printf 'node only as a versioned change (ROADMAP D16), and the Pipeline Monitor never edits it.\n\n'
        printf -- '---\n%s\nmonitor-finding-key: %s\nreason_key=monitor-%s\n' \
          "$(monitor_provenance "$finding_index")" "$f_key" "$f_key"
      } > "$body_file"
      labels_reconcile_role "$CONFIG_FILE" "$SCHEMA_FILE" "$escalation_repo" escalation >/dev/null 2>&1 || true
      created="$(monitor_create_issue "$escalation_repo" "Monitor decision: $f_title" \
        "$body_file" "pw::decision" "" || true)"
      if [[ -n "$created" ]]; then
        gh issue close "${created%%$'\t'*}" -R "$escalation_repo" >/dev/null 2>&1 || true
      fi
      ;;
    strategic)
      if [[ -z "$escalation_repo" ]]; then
        monitor_ledger proposed "$finding" 0 "" "" \
          "strategic: no crash_loop_repo or pager_repo is configured, so there is nowhere to escalate to"
        continue
      fi
      monitor_claim_index
      body_file="$run_dir/finding-$finding_index.md"
      {
        printf '%s\n\n' "$f_body"
        printf '## Options\n\n%s\n\n' "${f_options:-_the Monitor stated no options; treat this as a question, not a proposal._}"
        printf -- '---\n%s\nmonitor-finding-key: %s\n' "$(monitor_provenance "$finding_index")" "$f_key"
      } > "$body_file"
      labels_reconcile_role "$CONFIG_FILE" "$SCHEMA_FILE" "$escalation_repo" escalation >/dev/null 2>&1 || true
      created="$(monitor_create_issue "$escalation_repo" "$f_title" "$body_file" \
        "$enabler_escalation_label" "$enabler_assignee" || true)"
      ;;
  esac

  if [[ -n "$created" ]]; then
    filed_count=$(( filed_count + 1 ))
    monitor_ledger filed "$finding" "$finding_index" \
      "${created%%$'\t'*}" "${created#*$'\t'}" "filed as a $f_class finding"
    # Kept in the run's own open-findings view so a second finding in the same
    # run carrying the same key dedups against this one rather than filing
    # twice.
    open_findings_json="$(jq -nc --argjson a "$open_findings_json" --arg k "$f_key" \
      --arg repo "${f_repo:-$escalation_repo}" --argjson n "${created%%$'\t'*}" \
      --arg u "${created#*$'\t'}" --arg t "$f_title" \
      '$a + [{key: $k, repo: $repo, number: $n, url: $u, title: $t}]')"
  else
    monitor_ledger failed "$finding" "$finding_index" "" "" \
      "the filing could not be created on the forge"
  fi
done < <(jq -c '.[]' <<<"$findings_json")

# --- Pages triage (M15) ------------------------------------------------------
# The Monitor is the consumer of pager pages: every open `pw::pager` issue in
# the digest gets a triage verdict in the report, and a mechanical one also
# gets one comment linking the issue that will fix it.
#
# The Monitor never closes a page. The pager's lifecycle is event-sourced and
# transition-only (lib/pager.sh): a key's state is derived from the
# `pager-candidate`/`pager-fired`/`pager-cleared` events by precedence rather
# than by recency alone, and the issue is a mirror of that log rather than
# the other way round. A close performed
# here would leave the log still saying `fired`, so the key could never clear
# and could never fire again — and `page-outlived-item`, the invariant that
# retires a page whose own linked item has gone, would have nothing left to
# do. Closing is `pager_close`'s, and only `pager_close`'s.
triage_ledger_file="$run_dir/triage.jsonl"
: > "$triage_ledger_file"
while IFS= read -r triage; do
  [[ -n "$triage" ]] || continue
  t_number="$(jq -r '.issue // .number // ""' <<<"$triage")"
  t_verdict="$(jq -r '.verdict // ""' <<<"$triage")"
  t_key="$(jq -r '.finding_key // ""' <<<"$triage")"
  t_note="$(jq -r '.note // ""' <<<"$triage")"
  t_commented=false
  if [[ "$t_verdict" == "mechanical" && -n "$t_key" && -n "$t_number" && -n "$pager_repo" ]]; then
    linked="$(monitor_open_finding "$t_key")"
    if [[ -n "$linked" ]]; then
      # One comment per page per finding, ever: the marker below is what a
      # later run matches on, read from the `comments` this run already
      # fetched with the page rather than from a fresh call.
      already="$(jq -r --argjson n "$t_number" --arg k "$t_key" '
        map(select((.number // 0) == $n))
        | [ .[] | (.comments // [])[] | select(((.body // "") | contains("monitor-finding-key: " + $k))) ]
        | length' <<<"$open_pages_json" 2>/dev/null || printf 0)"
      [[ "$already" =~ ^[0-9]+$ ]] || already=0
      if (( already == 0 )); then
        if gh issue comment "$t_number" -R "$pager_repo" --body "$(pipeline_comment_header monitor "$node_name")

Triaged as **mechanical**: ${t_note:-a defect with a knowable fix}. The fix is tracked at ${linked#*$'\t'}.

This page stays open. Its own lifecycle is the pager's — it retires when the fact behind it clears (\`pager-cleared\`), or when \`page-outlived-item\` finds the item it names gone.

Monitor: monitor/$monitor_date
monitor-finding-key: $t_key

$(pipeline_comment_marker "$monitor_id" monitor)" >/dev/null 2>&1; then
          t_commented=true
        fi
      fi
    fi
  fi
  jq -nc --arg n "$t_number" --arg v "$t_verdict" --arg k "$t_key" --arg note "$t_note" \
    --argjson c "$t_commented" \
    '{number: (if $n == "" then null else ($n | tonumber) end), verdict: $v,
      finding_key: $k, note: $note, commented: $c}' >> "$triage_ledger_file"
done < <(jq -c '.[]' <<<"$triage_json")

# --- The report (M16) --------------------------------------------------------
# The day's report is one file, appended to: a pager-triggered second run adds
# its own section rather than overwriting the morning's, and the finding
# numbers continue across both, which is what lets `Monitor: monitor/<date>
# M-<nn>` identify one finding uniquely inside a day.
mkdir -p "$(dirname "$report_file")"
if [[ ! -s "$report_file" ]]; then
  printf '# Monitor report — %s\n' "$monitor_date" > "$report_file"
fi
{
  printf '\n## Run `%s` — %s trigger, node `%s`\n\n' "$monitor_id" "$monitor_trigger" "$node_name"
  printf '%s\n' "$report_markdown"
  printf '\n### Filings this run\n\n'
  if [[ -s "$ledger_file" ]]; then
    # The first column is the whole provenance line, not a bare `M-nn`, for
    # two reasons that happen to be the same reason: it is the string a reader
    # greps issue bodies for, and it is the string `finding_index` above reads
    # back to continue the day's numbering across a second run. One form,
    # written once and read once (requirement 34a's rule applied to a string
    # with two consumers) — a short form here would need the derivation to
    # know about this table's own layout.
    printf '| Finding | Class | Key | Outcome | Where |\n|---|---|---|---|---|\n'
    # Index 0 is the one row with no citation to print: a finding refused
    # before it was numbered, because its key was unusable. `M-00` there would
    # read as a citation a reader could grep for and never find.
    jq -r --arg d "$monitor_date" '
      "| \(if .index == 0 then "—" else "`Monitor: monitor/\($d) M-\(.index | tostring | if length < 2 then "0" + . else . end)`" end) "
      + "| \(.class) | `\(.key)` | \(.outcome) — \(.detail) "
      + "| \(if .url then .url else "—" end) |"' "$ledger_file"
  else
    printf '_This run stated no findings._\n'
  fi
  printf '\n### Pages triaged this run\n\n'
  if [[ -s "$triage_ledger_file" ]]; then
    printf '| Page | Verdict | Finding | Commented |\n|---|---|---|---|\n'
    jq -r '"| #\(.number // "?") | \(.verdict) | `\(.finding_key)` | \(.commented) |"' \
      "$triage_ledger_file"
  else
    printf '_No open page was in this run'"'"'s digest._\n'
  fi
  printf '\n_Digest: %s bytes at drop rung %s, window from `%s`._\n' \
    "$digest_bytes" "$digest_rung" "$since_iso"
} >> "$report_file"

log_event "monitor-report-written" "$(jq -nc --arg d "$monitor_date" --arg p "$report_rel" \
  --arg trigger "$monitor_trigger" \
  --argjson filed "$filed_count" \
  --argjson stated "$(jq 'length' <<<"$findings_json")" \
  --argjson ledger "$(jq -sc '.' "$ledger_file" 2>/dev/null || printf '[]')" \
  --argjson triage "$(jq -sc '.' "$triage_ledger_file" 2>/dev/null || printf '[]')" \
  '{date: $d, path: $p, trigger: $trigger, findings_stated: $stated, findings_filed: $filed,
    ledger: $ledger, page_triage: $triage}')"

# No `exit 0` here, deliberately: the script ending is the same exit 0, and a
# trailing top-level `exit` makes shellcheck treat everything the EXIT and
# signal traps invoke as unreachable (28 × SC2317 on `cleanup` and
# `on_signal`), which is exactly backwards — those are the two functions most
# certain to run.
if (( ONCE )); then
  echo "monitor-cycle: wrote $report_file ($filed_count filed of $(jq 'length' <<<"$findings_json") stated)"
fi
