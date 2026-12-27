#!/usr/bin/env bash
#
# test/stage-attempt-credential-reopen.test.sh — regression test for
# agent-ops#2943: a subscription login that lapses mid-container-lifetime
# must be caught within one further cycle, not left until the next container
# restart.
#
# Before this fix, requirement 2.0h's own credential preflight
# (`_standdown_model_credential_check`, lib/standdown.sh) only re-probed on
# the first cycle after a container start, or after its own last probe was
# itself refused or inconclusive. A login that expires while a container is
# already running is first met by a stage's own attempt (the Co-Ordinator,
# the Implementer, the Reviewer), not by that probe — so the probe's last
# verdict for this boot stays a stale "ok" and its gate never reopens until
# the next restart. This incident is recorded in the issue: on 2026-11-13/14
# both VM nodes ran a full gather and were refused by the Co-Ordinator,
# repeatedly, for hours.
#
# `credential_preflight_reopen` (lib/standdown.sh) is what closes the gap:
# `handle_stage_failure` (lib/stage-attempt.sh) calls it the moment any
# stage's own attempt is refused `authentication_failed`, writing
# `.credential-preflight.json` to the same "refused" shape a probe-detected
# refusal already writes — which is exactly the state
# test/standdown-credential-preflight.test.sh already proves forces the next
# cycle's gate to re-probe rather than skip.
#
# Part 1 exercises `handle_stage_failure` directly (the same technique
# test/stage-attempt-wedge-sha.test.sh uses) and checks the state file it
# leaves behind. Part 2 feeds that exact state file into the real 0h gate
# condition (lifted out of lib/standdown.sh, the same technique
# test/standdown-credential-preflight.test.sh uses) and checks that the next
# cycle actually re-probes — the acceptance criterion this issue states in
# its own words: "assert the next cycle re-probes credentials rather than
# waiting for a restart."
#
# Run directly: ./test/stage-attempt-credential-reopen.test.sh — exit 0 iff
# all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STANDDOWN="$SCRIPT_DIR/lib/standdown.sh"

failures=0
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

state_verdict() {
  jq -r '.verdict // ""' "$1/.credential-preflight.json" 2>/dev/null
}
state_container_started() {
  jq -r '.container_started // ""' "$1/.credential-preflight.json" 2>/dev/null
}

# --- Part 1: handle_stage_failure itself writes the reopen state ---

STAGE_BOUNDARY_GROUP="agent-ops-no-such-group"
export STAGE_BOUNDARY_GROUP
# shellcheck source=lib/stage-run.sh
. "$SCRIPT_DIR/lib/stage-run.sh"
# shellcheck source=lib/stage-attempt.sh
. "$SCRIPT_DIR/lib/stage-attempt.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
# shellcheck source=lib/standdown.sh
. "$SCRIPT_DIR/lib/standdown.sh"

node_name="test-node"
cycle_id="test-cycle"

log_attempt_failed() { :; }
detect_and_log_limit_hit() { return 1; }
release_claim() { :; }
gh() { return 1; }
# shellcheck disable=SC2317,SC2329  # called from handle_stage_failure via credential_preflight_reopen
_updater_health_own_started() { printf '%s\n' "boot-1"; }

state_dir="$tmp_dir/state-auth-failure"
mkdir -p "$state_dir"
out_file="$tmp_dir/coordinator.out"
stage_kill_reason=""
stage_pr_head_sha_at_start=""

# The initial preflight's own probe, earlier this boot, already settled at
# "ok" — the exact stale state the issue describes.
jq -nc '{container_started: "boot-1", verdict: "ok"}' > "$state_dir/.credential-preflight.json"

# shellcheck disable=SC2016  # the backticks are literal content inside the API's own JSON message, not an expansion
printf '{"is_error":true,"terminal_reason":"api_error","result":"Failed to authenticate: this login reached its time limit and cannot be renewed. Run `claude auth login` to sign in again."}\n' \
  > "$out_file"
handle_stage_failure coordinator 1 "$out_file" "" >/dev/null 2>&1

assert_eq "an authentication_failed refusal reopens the preflight gate (verdict: refused)" \
  "refused" "$(state_verdict "$state_dir")"
assert_eq "…against this same boot" \
  "boot-1" "$(state_container_started "$state_dir")"

# A different refusal class/token must not touch the state file at all —
# scoped to authentication_failed alone, per the Refiner's own item 2.
state_dir_ws="$tmp_dir/state-workspace-scope"
mkdir -p "$state_dir_ws"
jq -nc '{container_started: "boot-1", verdict: "ok"}' > "$state_dir_ws/.credential-preflight.json"
out_file_ws="$tmp_dir/coordinator-ws.out"
printf '{"is_error":true,"terminal_reason":"api_error","api_error_status":400,"result":"This API key is not scoped to a workspace, so this request must include the anthropic-workspace-id header."}\n' \
  > "$out_file_ws"
state_dir="$state_dir_ws" handle_stage_failure coordinator 1 "$out_file_ws" "" >/dev/null 2>&1
assert_eq "a workspace_scope_refused refusal leaves the preflight state untouched" \
  "ok" "$(state_verdict "$state_dir_ws")"

# A transient 5xx must not touch it either.
state_dir_t="$tmp_dir/state-transient"
mkdir -p "$state_dir_t"
jq -nc '{container_started: "boot-1", verdict: "ok"}' > "$state_dir_t/.credential-preflight.json"
out_file_t="$tmp_dir/coordinator-transient.out"
printf '{"is_error":true,"terminal_reason":"api_error","api_error_status":503,"result":"This is a server-side issue, usually temporary"}\n' \
  > "$out_file_t"
state_dir="$state_dir_t" handle_stage_failure coordinator 1 "$out_file_t" "" >/dev/null 2>&1
assert_eq "a transient 5xx leaves the preflight state untouched" \
  "ok" "$(state_verdict "$state_dir_t")"

# A plain wedge/timeout (no API refusal at all) must not touch it either.
state_dir_wedge="$tmp_dir/state-wedge"
mkdir -p "$state_dir_wedge"
jq -nc '{container_started: "boot-1", verdict: "ok"}' > "$state_dir_wedge/.credential-preflight.json"
out_file_wedge="$tmp_dir/coordinator-wedge.out"
: > "$out_file_wedge"
stage_kill_reason="inactivity"
state_dir="$state_dir_wedge" handle_stage_failure coordinator 124 "$out_file_wedge" "" >/dev/null 2>&1
assert_eq "a wedged stage with no API refusal leaves the preflight state untouched" \
  "ok" "$(state_verdict "$state_dir_wedge")"

# --- Part 2: the reopened state actually forces the next cycle to re-probe
# (lifted verbatim from lib/standdown.sh, the same technique
# test/standdown-credential-preflight.test.sh uses) ---

extract() {  # <function name>
  awk -v fn="^$1\\(\\) \\{" '$0 ~ fn { on = 1 } on { print } on && /^\}$/ { exit }' "$STANDDOWN"
}
cred_block="$(extract _standdown_model_credential_check | sed '1d;$d')"
if [[ -z "$cred_block" ]]; then
  echo "FAIL - could not extract _standdown_model_credential_check from lib/standdown.sh — has it moved?" >&2
  exit 1
fi

run_gate() {  # <state_dir> <probe_count_file>
  local gate_state_dir="$1" probe_count_file="$2"
  (
    set -euo pipefail
    # shellcheck disable=SC2034  # consumed by $cred_block below, invisible to a static reader
    DRY_RUN=0
    # shellcheck disable=SC2034
    crash_loop_repo="acme/agent-ops"
    # shellcheck disable=SC2034
    enabler_assignee="ops-bot"
    # shellcheck disable=SC2034
    enabler_escalation_label="autonomous-agent-escalation"
    # shellcheck disable=SC2034
    cycle_dir="$tmp_dir"
    # shellcheck disable=SC2034
    node_name="test-node"
    # shellcheck disable=SC2034
    cycle_id="20261115T000000Z-test-node-1"
    state_dir="$gate_state_dir"
    # shellcheck disable=SC2034
    implementer_model_trivial="claude-haiku-4-5-20251001"

    # shellcheck disable=SC2317,SC2329  # called from $cred_block via eval
    _updater_health_own_started() { printf '%s\n' "boot-1"; }

    # shellcheck disable=SC2317,SC2329  # called from $cred_block via eval
    run_model_stage() {
      echo "call" >> "$PROBE_COUNT_FILE"
      local out_file="$5"
      echo '{"is_error":false,"terminal_reason":"completed","result":"ok"}' > "$out_file"
      # shellcheck disable=SC2034
      stage_gaps_json="null"
      # shellcheck disable=SC2034
      stage_lane_json='"subscription"'
      # shellcheck disable=SC2034
      stage_kill_reason=""
      return 0
    }
    export PROBE_COUNT_FILE="$probe_count_file"

    # shellcheck disable=SC2317,SC2329  # called from $cred_block via eval
    create_escalation_issue() { printf '99\thttps://github.com/acme/agent-ops/issues/99'; }
    # shellcheck disable=SC2317,SC2329  # called from $cred_block via eval
    log_event() { :; }
    # shellcheck disable=SC2317,SC2329  # called from $cred_block via eval
    set_node_state_terminal() { :; }
    # shellcheck disable=SC2317,SC2329  # called from $cred_block via eval; #2414's retirement path, a clean sign-in closing the open escalation
    credential_refused_retire_resolved() { return 0; }

    eval "$cred_block"
  )
}

probe_count_before="$tmp_dir/reopened-probe-count"
: > "$probe_count_before"
run_gate "$state_dir_wedge" "$probe_count_before" >/dev/null 2>&1 || true
assert_eq "sanity: an untouched 'ok' verdict for the same boot is NOT re-probed" \
  "0" "$(wc -l < "$probe_count_before" | tr -d ' ')"

probe_count_after="$tmp_dir/reopened-probe-count-2"
: > "$probe_count_after"
run_gate "$tmp_dir/state-auth-failure" "$probe_count_after" >/dev/null 2>&1 || true
assert_eq "the next cycle re-probes credentials once the stage's own refusal reopened the gate" \
  "1" "$(wc -l < "$probe_count_after" | tr -d ' ')"
assert_eq "…and the probe's own clean reply settles the state back to ok" \
  "ok" "$(state_verdict "$tmp_dir/state-auth-failure")"

echo
if (( failures == 0 )); then
  echo "All stage-attempt-credential-reopen assertions passed."
  exit 0
else
  echo "$failures stage-attempt-credential-reopen assertion(s) FAILED."
  exit 1
fi
