#!/usr/bin/env bash
#
# test/candidate-select-limit-hit.test.sh — regression test for agent-ops#3023:
# a `limit-hit` event's `resume_at` was found computed in the past (reading as
# already elapsed the moment it was recorded), which drove the Approver's
# rate-limit kill loop (#3019) — a stand-down that gates every retry on
# `resume_at > now` never actually holds back a retry whose cooldown already
# read as elapsed.
#
# The Refiner's own triage of this issue additionally found that
# `detect_and_log_limit_hit`/`log_shared_limit_hit` looked, from a plain
# `grep -c … agent-cycle.sh`, like a dead call site in the implementation
# pipeline: the function is not defined in agent-cycle.sh itself. It is
# defined in lib/candidate-select.sh instead — moved there whole by #771's
# split of the claim loop out of agent-cycle.sh — and agent-cycle.sh sources
# that file (line ~142, after lib/stage-attempt.sh's own call sites at
# line ~138), so it is live and reachable by the time any stage can call it.
# This test exercises the real function exactly as agent-ops#3023 found it —
# sourced from lib/candidate-select.sh, the way agent-cycle.sh does — rather
# than a stub, so a future regression that actually breaks reachability
# would fail here.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/candidate-select-limit-hit.test.sh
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
    printf 'FAIL - %s (expected %q, got %q)\n' "$desc" "$expected" "$actual"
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

# shellcheck source=lib/union-stream.sh
. "$SCRIPT_DIR/lib/union-stream.sh"
# shellcheck source=lib/limit-detect.sh
. "$SCRIPT_DIR/lib/limit-detect.sh"
# shellcheck source=lib/log-event.sh
. "$SCRIPT_DIR/lib/log-event.sh"
# shellcheck source=lib/candidate-select.sh
. "$SCRIPT_DIR/lib/candidate-select.sh"

# detect_and_log_limit_hit's two ambient-global dependencies that write
# somewhere other than the cycle's own log — stubbed, the same technique
# every other test that sources lib/candidate-select.sh whole uses for the
# functions it is not exercising.
fleet_limit_publish_calls=0
fleet_limit_publish() { fleet_limit_publish_calls=$(( fleet_limit_publish_calls + 1 )); return 0; }
log_node_state_transition_calls=0
log_node_state_transition() { log_node_state_transition_calls=$(( log_node_state_transition_calls + 1 )); }

# agent-cycle.sh's own log_event wrapper (agent-cycle.sh:1316), reproduced
# verbatim rather than paraphrased: detect_and_log_limit_hit calls log_event,
# never log_event_append directly.
log_file="$(mktemp)"
cycle_id="test-cycle"
node_name="poetic-test"
log_event() { log_event_append "$log_file" cycle "$cycle_id" "$node_name" "$@"; }

limit_cooldown_default_hours=3
limit_hit_this_cycle=0
state_repo="owner/repo"
state_dir="/tmp"

last_limit_hit_event() {
  jq -c 'select(.event == "limit-hit")' "$log_file" | tail -n1
}
last_warning_event() {
  jq -c 'select(.event == "warning")' "$log_file" | tail -n1
}

# --- An ordinary phrase match logs a sane limit-hit event -----------------
work_dir="$(mktemp -d)"
printf 'rate limit hit, please retry\n' > "$work_dir/out"
: > "$work_dir/out.stderr"

unset stage_rate_limit_json stage_provider
detect_and_log_limit_hit "$work_dir/out"
rc=$?
assert_eq "an ordinary phrase match reports success" "0" "$rc"

event="$(last_limit_hit_event)"
assert_eq "a limit-hit event was actually logged — detect_and_log_limit_hit is reachable from lib/candidate-select.sh" \
  "limit-hit" "$(jq -r '.event' <<<"$event")"
assert_eq "the logged event names the default anthropic provider" \
  "anthropic" "$(jq -r '.provider' <<<"$event")"
assert_eq "limit_hit_this_cycle is set as the fleet-wide guard this cycle" \
  "1" "$limit_hit_this_cycle"
event_resume_epoch="$(date -u -d "$(jq -r '.resume_at' <<<"$event")" +%s 2>/dev/null || echo 0)"
now_epoch="$(date +%s)"
assert_true "the logged resume_at is in the future" \
  bash -c "(( $event_resume_epoch > $now_epoch ))"

# --- The actual #3023 incident shape: an unrelated earlier timestamp sits --
#     ahead of the limit phrase in the same transcript ---------------------
rm -f "$log_file"; log_file="$(mktemp)"
printf 'node-health: last failed 2026-11-27T22:57:58Z\nrate limit hit, please retry\n' \
  > "$work_dir/out"
: > "$work_dir/out.stderr"

detect_and_log_limit_hit "$work_dir/out"
rc=$?
assert_eq "the noisy transcript still reports success" "0" "$rc"

event="$(last_limit_hit_event)"
noisy_resume="$(jq -r '.resume_at' <<<"$event")"
assert_true "resume_at from a noisy transcript is never the unrelated 2026-11-27 timestamp" \
  bash -c "[[ '$noisy_resume' != '2026-11-27T22:57:58Z' ]]"
noisy_resume_epoch="$(date -u -d "$noisy_resume" +%s 2>/dev/null || echo 0)"
assert_true "resume_at from a noisy transcript is strictly in the future" \
  bash -c "(( $noisy_resume_epoch > $now_epoch ))"

# --- The structured path's own resume_at is sanitized the same way --------
rm -f "$log_file"; log_file="$(mktemp)"
printf 'irrelevant\n' > "$work_dir/out"
: > "$work_dir/out.stderr"
past_reset_epoch=$(( $(date +%s) - 3600 ))
stage_rate_limit_json="$(jq -nc --argjson r "$past_reset_epoch" '{rateLimitType: "five_hour", resetsAt: $r}')"
stage_provider="anthropic"

detect_and_log_limit_hit "$work_dir/out"
rc=$?
assert_eq "a structured rate_limit_info with a past resetsAt still reports success" "0" "$rc"

event="$(last_limit_hit_event)"
structured_resume_epoch="$(date -u -d "$(jq -r '.resume_at' <<<"$event")" +%s 2>/dev/null || echo 0)"
assert_true "a structured resetsAt already in the past is sanitized to a future resume_at" \
  bash -c "(( $structured_resume_epoch > $now_epoch ))"
warning="$(last_warning_event)"
assert_true "the sanitization is itself logged as a warning" \
  bash -c "[[ -n '$warning' ]]"
# The replacement is this system's own guess, so the event must grade it as
# one: left `true`, requirement 2.1b would never probe the stand-down (a
# stated reset is deliberately never probed) and the fleet would sleep the
# whole fallback on an invented time.
assert_eq "a sanitized resume_at is recorded as an estimate, not a stated reset" \
  "false" "$(jq -r '.reset_known' <<<"$event")"

# --- …and a structured resetsAt that is genuinely in the future keeps ------
#     its stated-reset grading --------------------------------------------
rm -f "$log_file"; log_file="$(mktemp)"
future_reset_epoch=$(( $(date +%s) + 3600 ))
stage_rate_limit_json="$(jq -nc --argjson r "$future_reset_epoch" '{rateLimitType: "five_hour", resetsAt: $r}')"

detect_and_log_limit_hit "$work_dir/out"
event="$(last_limit_hit_event)"
assert_eq "a future structured resetsAt is still recorded as a stated reset" \
  "true" "$(jq -r '.reset_known' <<<"$event")"
assert_eq "a future structured resetsAt is passed through unchanged" \
  "$(date -u -d "@$future_reset_epoch" +%Y-%m-%dT%H:%M:%SZ)" "$(jq -r '.resume_at' <<<"$event")"
assert_eq "no warning accompanies an acceptable resume_at" "" "$(last_warning_event)"

# --- A credits-required kill never reaches the structured path (agent-ops#3034) --
# A model-scoped credits refusal carries its own `rate_limit_info` — often
# with a `resetsAt` of its own (the window's, not a credits deadline) — which
# would otherwise read as a legitimate account-wide stand-down and publish a
# fleet-wide freeze over a refusal that leaves every other model untouched.
rm -f "$log_file"; log_file="$(mktemp)"
fleet_limit_publish_calls=0
printf 'irrelevant\n' > "$work_dir/out"
: > "$work_dir/out.stderr"
future_credit_epoch=$(( $(date +%s) + 3600 ))
stage_rate_limit_json="$(jq -nc --argjson r "$future_credit_epoch" \
  '{status: "rejected", resetsAt: $r, errorCode: "credits_required", overageDisabledReason: "out_of_credits"}')"
stage_kill_reason="credits-required"

rc=0
detect_and_log_limit_hit "$work_dir/out" || rc=$?
assert_eq "a credits-required kill reports failure rather than a handled hit" "1" "$rc"
assert_eq "...and logs no limit-hit event at all" "" "$(last_limit_hit_event)"
assert_eq "...nor publishes a fleet-wide stand-down" "0" "$fleet_limit_publish_calls"

# Same guard for the pre-launch standdown's own kill reason.
stage_kill_reason="credits-required-standdown"
rc=0
detect_and_log_limit_hit "$work_dir/out" || rc=$?
assert_eq "a credits-required-standdown kill is guarded the same way" "1" "$rc"
assert_eq "...and logs no limit-hit event either" "" "$(last_limit_hit_event)"

unset stage_kill_reason

# --- xAI's own lane scoping (issue #2246): the pool's exhaustion closes ----
#     xai/subscription, never the whole provider, and a credit-exhaustion
#     closes xai/api the same way — the opposite lane stays untouched ------
# Both phrases reach `detect_and_log_limit_hit` through the exact same
# `XAI_LIMIT_PHRASE_REGEX` (lib/limit-detect.sh) — what scopes the resulting
# stand-down to one lane rather than the other is `stage_lane`, which
# `run_model_stage` sets from whichever credential the stage that hit the
# limit was actually forced onto (issue #2246 gave Grok Build's own adapter
# a `substrate_grok_build_lane_present`, so a stage now always carries one),
# not anything this function parses out of the phrase text itself.
rm -f "$log_file"; log_file="$(mktemp)"
unset stage_rate_limit_json
stage_provider="xai"
stage_lane="subscription"
printf 'Error: too many requests, resource has been exhausted\n' > "$work_dir/out"
: > "$work_dir/out.stderr"
limit_phrase_provider=xai
detect_and_log_limit_hit "$work_dir/out"
rc=$?
assert_eq "an exhausted-pool message on the subscription lane reports success" "0" "$rc"
event="$(last_limit_hit_event)"
assert_eq "...names the xai provider" "xai" "$(jq -r '.provider' <<<"$event")"
assert_eq "...and scopes the hit to the subscription lane, never the whole provider" \
  "subscription" "$(jq -r '.lane' <<<"$event")"

rm -f "$log_file"; log_file="$(mktemp)"
stage_lane="api"
printf 'Error: you have used all available credits for this billing period\n' > "$work_dir/out"
: > "$work_dir/out.stderr"
detect_and_log_limit_hit "$work_dir/out"
rc=$?
assert_eq "a credit-exhaustion message on the api lane reports success" "0" "$rc"
event="$(last_limit_hit_event)"
assert_eq "...names the xai provider" "xai" "$(jq -r '.provider' <<<"$event")"
assert_eq "...and scopes the hit to the api lane, leaving subscription alone" \
  "api" "$(jq -r '.lane' <<<"$event")"

unset limit_phrase_provider stage_provider stage_lane

# --- All three copies of the function carry the same guard -------------------
# `detect_and_log_limit_hit` exists three times — here in
# lib/candidate-select.sh, and again in review-cycle.sh and monitor-cycle.sh,
# each near-verbatim and each publishing the *shared* stand-down through
# `log_shared_limit_hit`. The exercised assertions above reach only this
# copy, so a guard added to one and forgotten in the others would leave two
# pipelines freezing the whole provider over one model's exhausted credits
# with nothing failing. These read the other two structurally, the same way
# acceptance check 9's own `grep -c detect_and_log_limit_hit agent-cycle.sh`
# reads its single-definition invariant.
guard_in_copy() {  # <file>
  awk '/^detect_and_log_limit_hit\(\) \{/ { inside = 1 }
       inside { print }
       inside && /^\}/ { exit }' "$1" \
    | grep -c 'credits-required-standdown' || true
}
for copy in review-cycle.sh monitor-cycle.sh; do
  assert_eq "$copy's own copy of detect_and_log_limit_hit guards the credits-required kills" \
    "1" "$(guard_in_copy "$SCRIPT_DIR/$copy")"
done

rm -rf "$work_dir"
rm -f "$log_file"

echo
if (( failures == 0 )); then
  echo "All candidate-select limit-hit assertions passed."
  exit 0
else
  echo "$failures candidate-select limit-hit assertion(s) FAILED."
  exit 1
fi
