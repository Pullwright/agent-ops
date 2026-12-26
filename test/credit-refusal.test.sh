#!/usr/bin/env bash
#
# test/credit-refusal.test.sh — self-contained regression test for
# lib/credit-refusal.sh (issue #3034): a model refused for usage credits is
# remembered, not retried every cycle, and escalated at most once.
#
# No test framework is used (none exists elsewhere in this repo); this is a
# plain bash script with hand-rolled assertions. Run it directly:
#
#   ./test/credit-refusal.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

failures=0

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected: %s\n     actual:   %s\n' "$desc" "$expected" "$actual"
    failures=$(( failures + 1 ))
  fi
}

assert_true() {
  local desc="$1"; shift
  if "$@"; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n' "$desc"
    failures=$(( failures + 1 ))
  fi
}

assert_false() {
  local desc="$1"; shift
  if "$@"; then
    printf 'FAIL - %s\n' "$desc"
    failures=$(( failures + 1 ))
  else
    printf 'ok   - %s\n' "$desc"
  fi
}

# shellcheck source=lib/credit-refusal.sh
. "$SCRIPT_DIR/lib/credit-refusal.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

stage_end() {  # stage_end TS MODEL LANE KILL_REASON
  jq -nc --arg ts "$1" --arg m "$2" --arg l "$3" --arg kr "$4" \
    '{ts: $ts, event: "stage-end", stage: "approver", model: $m, lane: $l, kill_reason: $kr}'
}

# =============================================================================
# 1. credit_refusal_union_record: reading the fleet union back
# =============================================================================

union_log="$tmp_dir/union-empty.jsonl"
: > "$union_log"
assert_false "no union log at all: nothing to read" \
  credit_refusal_union_record claude-fable-5 subscription

unset union_log
assert_false "union_log unset entirely: fails open, never an unbound-variable error" \
  credit_refusal_union_record claude-fable-5 subscription

union_log="$tmp_dir/union-unrelated.jsonl"
{
  stage_end "2026-12-01T00:00:00Z" claude-sonnet-5 subscription rate-limit
  stage_end "2026-12-01T00:05:00Z" claude-fable-5 subscription inactivity
} > "$union_log"
assert_false "a union with no matching kill_reason at all" \
  credit_refusal_union_record claude-fable-5 subscription

union_log="$tmp_dir/union-matching.jsonl"
{
  stage_end "2026-12-01T00:00:00Z" claude-sonnet-5 subscription rate-limit
  stage_end "2026-11-20T10:00:00Z" claude-fable-5 subscription credits-required
  stage_end "2026-11-25T11:22:00Z" claude-fable-5 subscription credits-required
  stage_end "2026-11-22T09:00:00Z" claude-fable-5 api credits-required
  stage_end "2026-11-30T08:00:00Z" claude-opus-5 subscription credits-required
} > "$union_log"

record="$(credit_refusal_union_record claude-fable-5 subscription)"
assert_eq "scoped to (model, lane): first_seen is the earliest match" \
  "2026-11-20T10:00:00Z" "$(jq -r '.first_seen' <<<"$record")"
assert_eq "...last_seen is the latest match" \
  "2026-11-25T11:22:00Z" "$(jq -r '.last_seen' <<<"$record")"
assert_eq "...count excludes the other lane and the other model" \
  "2" "$(jq -r '.count' <<<"$record")"
assert_eq "...lane carried through" \
  "subscription" "$(jq -r '.lane' <<<"$record")"
assert_eq "...stages name the real stage field" \
  '["approver"]' "$(jq -c '.stages' <<<"$record")"

record_api="$(credit_refusal_union_record claude-fable-5 api)"
assert_eq "a different lane for the same model reads its own record" \
  "2026-11-22T09:00:00Z" "$(jq -r '.first_seen' <<<"$record_api")"

record_any_lane="$(credit_refusal_union_record claude-fable-5)"
assert_eq "an empty LANE matches every lane this model was ever refused on" \
  "3" "$(jq -r '.count' <<<"$record_any_lane")"

assert_false "an unrefused model finds no record" \
  credit_refusal_union_record claude-sonnet-5 subscription
assert_false "an empty MODEL is refused outright" \
  credit_refusal_union_record "" subscription

union_log="$tmp_dir/union-standdown-only.jsonl"
{
  stage_end "2026-12-01T00:00:00Z" claude-fable-5 subscription credits-required-standdown
} > "$union_log"
assert_false "a stand-down record shares the 'credits-required' substring the line prefilter matches on, but not the exact kill_reason jq selects on: still no record" \
  credit_refusal_union_record claude-fable-5 subscription

# =============================================================================
# 2. credit_refusal_should_skip: the retry-suppression window
# =============================================================================

credit_refusal_retry_interval_hours=6

recent_ts="$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)"
stale_ts="$(date -u -d '-7 hours' +%Y-%m-%dT%H:%M:%SZ)"

union_log="$tmp_dir/union-skip-recent.jsonl"
stage_end "$recent_ts" claude-fable-5 subscription credits-required > "$union_log"
assert_true "a refusal inside the interval is still standing down" \
  credit_refusal_should_skip claude-fable-5 subscription

union_log="$tmp_dir/union-skip-stale.jsonl"
stage_end "$stale_ts" claude-fable-5 subscription credits-required > "$union_log"
assert_false "a refusal past the interval is let through again" \
  credit_refusal_should_skip claude-fable-5 subscription

union_log="$tmp_dir/union-skip-recent.jsonl"
assert_false "a different model on the same union is never gated by another model's refusal" \
  credit_refusal_should_skip claude-sonnet-5 subscription
assert_false "the same model on a different lane is never gated by the other lane's refusal" \
  credit_refusal_should_skip claude-fable-5 api

unset union_log
assert_false "no union at all: never skip (fail open, same as every other stand-down check)" \
  credit_refusal_should_skip claude-fable-5 subscription

# A custom interval is honoured, not just the default.
union_log="$tmp_dir/union-skip-recent.jsonl"
credit_refusal_retry_interval_hours=0.5
assert_false "a one-hour-old refusal is past a 30-minute interval" \
  credit_refusal_should_skip claude-fable-5 subscription
credit_refusal_retry_interval_hours=6

# =============================================================================
# 3. credit_refusal_on_detect: files (or skips filing) the one escalation
# =============================================================================

calls_dir="$tmp_dir/calls"
mkdir -p "$calls_dir"
# Both hooks below are invoked through a command substitution inside
# credit_refusal_on_detect (`created="$(create_escalation_issue ...)"`), so a
# bash variable a stub assigns there is a subshell's own copy, discarded the
# moment the substitution returns — the same trap this codebase's own
# comments on `resolve_model_id`/`resolve_model_id_into` warn about. A file
# survives the subshell; a shell variable would not.
create_escalation_issue_calls_file="$calls_dir/create-escalation-issue.count"
: > "$create_escalation_issue_calls_file"
create_escalation_issue() {
  printf 'x' >> "$create_escalation_issue_calls_file"
  printf '%s\n' "$2" > "$calls_dir/create-escalation-issue.item-ref"
  printf '%s\n' "$3" > "$calls_dir/create-escalation-issue.label"
  printf '%s\n' "$4" > "$calls_dir/create-escalation-issue.title"
  printf '7\thttps://github.com/acme/widgets/issues/7'
}
create_escalation_issue_calls() {
  wc -c < "$create_escalation_issue_calls_file" 2>/dev/null | tr -d ' '
}
log_event_last_name=""
log_event_last_payload=""
log_event() {
  log_event_last_name="$1"
  log_event_last_payload="${2:-}"
}

union_log="$tmp_dir/union-detect.jsonl"
: > "$union_log"
cycle_dir="$tmp_dir/cycle"
mkdir -p "$cycle_dir"
cycle_id="test-cycle"
node_name="test-node"
enabler_escalation_label="escalation"

# 3a. No crash_loop_repo/enabler_assignee configured: a documented no-op,
# never a failure (the same context a bare test, review-cycle.sh or
# monitor-cycle.sh runs in).
unset crash_loop_repo enabler_assignee
credit_refusal_on_detect claude-fable-5 subscription approver
assert_eq "with no crash_loop_repo/enabler_assignee, no escalation is attempted" \
  "0" "$(create_escalation_issue_calls)"

# 3b. Both configured: escalation is filed, naming the (model, lane) item ref.
crash_loop_repo="Pullwright/agent-ops"
enabler_assignee="warwickallen"
approver_model_critical="claude-fable-5"
credit_refusal_on_detect claude-fable-5 subscription approver
assert_eq "with both configured, exactly one escalation is attempted" \
  "1" "$(create_escalation_issue_calls)"
assert_eq "...naming the (model, lane) item ref create_escalation_issue dedups on" \
  "credit-refusal:claude-fable-5:subscription" "$(cat "$calls_dir/create-escalation-issue.item-ref")"
assert_eq "...under the escalation label" \
  "escalation" "$(cat "$calls_dir/create-escalation-issue.label")"
# shellcheck disable=SC2016  # $1 is the child bash -c's own positional parameter, not this shell's.
assert_true "...naming the model and lane in the title" \
  bash -c '[[ "$1" == *"claude-fable-5"* && "$1" == *"subscription"* ]]' _ \
  "$(cat "$calls_dir/create-escalation-issue.title")"
assert_eq "...and the filing is logged" \
  "credit-refusal-escalated" "$log_event_last_name"
# shellcheck disable=SC2016  # $1 is the child bash -c's own positional parameter, not this shell's.
assert_true "...naming the model in the logged event" \
  bash -c '[[ "$1" == *"claude-fable-5"* ]]' _ "$log_event_last_payload"
body_file="$(find "$cycle_dir" -name 'credit-refusal-*.md' | head -n1)"
# shellcheck disable=SC2016  # $1 is the child bash -c's own positional parameter, not this shell's.
assert_true "...and the body file names both remedies" \
  bash -c '[[ -f "$1" ]] && grep -q "buy usage credits" "$1" && grep -q "reconfigure" "$1"' _ "$body_file"
# shellcheck disable=SC2016  # $1 is the child bash -c's own positional parameter, not this shell's.
assert_true "...and names the Approver's own critical tier as a user of this model" \
  bash -c '[[ -f "$1" ]] && grep -q "approver_model_critical" "$1"' _ "$body_file"

# 3c. A second detection calls through again — stubbed create_escalation_issue
# always "succeeds", but a real one would dedup via its own open-issue search;
# this just confirms the hook calls through on every detection rather than
# memoizing locally (dedup is create_escalation_issue's own job, exercised in
# test/approver.test.sh, not duplicated here).
: > "$create_escalation_issue_calls_file"
credit_refusal_on_detect claude-fable-5 subscription approver
assert_eq "a second detection still calls through — dedup is create_escalation_issue's own contract" \
  "1" "$(create_escalation_issue_calls)"

# =============================================================================
# 4. The hook end to end: run_model_stage actually refuses to launch
# =============================================================================
# shellcheck source=lib/stage-run.sh
. "$SCRIPT_DIR/lib/stage-run.sh"

claude_bin_dir="$tmp_dir/claude-bin"
mkdir -p "$claude_bin_dir"
claude_invocations_file="$tmp_dir/claude-invocations.count"
: > "$claude_invocations_file"
cat > "$claude_bin_dir/claude" <<STUB
#!/usr/bin/env bash
cat > /dev/null
printf 'x' >> "$claude_invocations_file"
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
STUB
chmod +x "$claude_bin_dir/claude"
export PATH="$claude_bin_dir:$PATH"

# Launched unmanaged (no lane forced, no credential env present): this
# section is about the standdown gate alone, already proven precise about
# (model, lane) in section 1/2 above, so every launch here keys on the
# unmanaged "" lane rather than standing up a fake credential directory.
union_log_unmanaged_recent="$tmp_dir/union-skip-recent-unmanaged.jsonl"
stage_end "$recent_ts" claude-fable-5 "" credits-required > "$union_log_unmanaged_recent"
union_log_unmanaged_stale="$tmp_dir/union-skip-stale-unmanaged.jsonl"
stage_end "$stale_ts" claude-fable-5 "" credits-required > "$union_log_unmanaged_stale"

run_dir="$tmp_dir/run-standing-down"
mkdir -p "$run_dir"
union_log="$union_log_unmanaged_recent"
run_model_stage approver 60 claude-fable-5 "irrelevant" "$run_dir/out" "$run_dir" 30
standdown_rc=$?
assert_eq "a model still inside its retry-suppression window is refused outright" \
  "1" "$standdown_rc"
assert_eq "...attributed to the standdown, not a cap" \
  "credits-required-standdown" "$stage_kill_reason"
assert_eq "...and the stub claude binary was never actually invoked" \
  "0" "$(wc -c < "$claude_invocations_file" | tr -d ' ')"

run_dir2="$tmp_dir/run-not-standing-down"
mkdir -p "$run_dir2"
union_log="$union_log_unmanaged_stale"
run_model_stage approver 60 claude-fable-5 "irrelevant" "$run_dir2/out" "$run_dir2" 30
past_interval_rc=$?
assert_eq "once the interval has passed, the launch goes through — it is itself the retry" \
  "0" "$past_interval_rc"
assert_eq "...and the stub was invoked exactly once" \
  "1" "$(wc -c < "$claude_invocations_file" | tr -d ' ')"

run_dir3="$tmp_dir/run-unrelated-model"
mkdir -p "$run_dir3"
union_log="$union_log_unmanaged_recent"
run_model_stage approver 60 claude-sonnet-5 "irrelevant" "$run_dir3/out" "$run_dir3" 30
unrelated_rc=$?
assert_eq "a model with no recorded refusal at all launches normally" \
  "0" "$unrelated_rc"

printf '\n'
if (( failures )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
