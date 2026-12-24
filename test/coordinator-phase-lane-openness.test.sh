#!/usr/bin/env bash
# shellcheck disable=SC2034  # this file's fixtures are read by the span it lifts out of lib/coordinator-phase.sh and runs through `eval`, which no static reader can follow — the same reason test/standdown-lane-openness.test.sh carries this directive itself
#
# test/coordinator-phase-lane-openness.test.sh — regression test for issue
# #3141: lib/coordinator-phase.sh's 5d pre-flight usage-limit re-check read a
# lane-scoped stand-down (most often `agent-cycle.sh --close-lane`) as the
# whole provider standing down, deferring every Implementer item of that
# provider — including the ones that would have drawn the sibling lane,
# which `run_model_stage`'s own launch (`stage_lane_draw`) would still have
# fallen through to successfully.
#
# 5d now composes the same two predicates lib/standdown.sh's own 2.1 gate and
# `stage_lane_draw` already use for a lane's own openness test —
# `limit_lane_configured_open` (lib/standdown.sh) and `stage_lane_frozen`
# (lib/stage-run.sh) — and defers an item only when neither lane of its
# provider is both open and unfrozen.
#
# The span under test is lifted verbatim out of lib/coordinator-phase.sh via
# `eval`, the same technique test/standdown-lane-openness.test.sh already
# uses for the sibling 2.1 gate, so this test is about the shipped code
# rather than a copy of its logic.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/coordinator-phase-lane-openness.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COORDINATOR_PHASE="$SCRIPT_DIR/lib/coordinator-phase.sh"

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

# The 5d span, lifted whole: from its first assignment to the top-level `fi`
# that closes its own outermost `if` (indented `fi`s close the two nested
# ifs inside it, so the bare, unindented one is the span's own end).
span_src="$(awk '
  /^impl_model="\$\(jq -r '"'"'\.model'"'"' <<<"\$work_order_json"\)"$/ { on = 1 }
  on           { print }
  on && /^fi$/ { exit }
' "$COORDINATOR_PHASE")"
if [[ "$span_src" != *'limit_lane_configured_open'* ]] || [[ "$span_src" != *'stage_lane_frozen'* ]]; then
  echo "FAIL - could not extract the 5d usage-limit span from lib/coordinator-phase.sh (moved or reworded?)" >&2
  exit 1
fi

declare -gA MODEL_PROVIDER=([claude-sonnet-5]=anthropic)

# Stand in for lib/standdown.sh's and lib/stage-run.sh's own predicates: this
# test is about which lane the deferral reads, not about how a lane's
# openness or freeze state is itself computed — both are exercised directly
# by test/standdown-lane-openness.test.sh and their own production callers.
stub_api_open=0; stub_api_frozen=0
stub_sub_open=0; stub_sub_frozen=0
stub_resume_at=""
# shellcheck disable=SC2317,SC2329  # called from $span_src via eval, invisible to a static reader
limit_lane_configured_open() {
  case "$2" in
    api) (( stub_api_open )) ;;
    subscription) (( stub_sub_open )) ;;
    *) return 1 ;;
  esac
}
# shellcheck disable=SC2317,SC2329
stage_lane_frozen() {
  case "$2" in
    api) (( stub_api_frozen )) ;;
    subscription) (( stub_sub_frozen )) ;;
    *) return 1 ;;
  esac
}
# shellcheck disable=SC2317,SC2329
fleet_limit_resume_at_for() { printf '%s' "$stub_resume_at"; }
# shellcheck disable=SC2317,SC2329
guard_warn() { :; }
# shellcheck disable=SC2317,SC2329
log_event() { :; }
# shellcheck disable=SC2317,SC2329
release_claim() { :; }

# run_case <api_open> <api_frozen> <sub_open> <sub_frozen> <resume_at>
# Runs the extracted span in a subshell — it `exit`s outright on the deferral
# path, which must only end the subshell, never this test script — and prints
# `deferred` or `not-deferred` depending on whether that exit fired before the
# subshell's own trailing `printf` ran.
run_case() {
  local out
  out="$(
    stub_api_open="$1"; stub_api_frozen="$2"
    stub_sub_open="$3"; stub_sub_frozen="$4"
    stub_resume_at="$5"
    work_order_json='{"model":"claude-sonnet-5"}'
    state_repo="org/repo"; state_dir="/tmp/agent-ops-test-state"
    selected_repo="org/repo"; selected_item="42"
    eval "$span_src"
    printf 'not-deferred'
  )"
  [[ -n "$out" ]] && printf '%s' "$out" || printf 'deferred'
}

# --- The regression itself: one lane closed, the other open and unfrozen ---

assert_eq "api closed by a lane-scoped record, subscription open and unfrozen: not deferred" \
  'not-deferred' "$(run_case 1 1 1 0 '2099-01-01T00:00:00Z')"
assert_eq "…in the other direction too" \
  'not-deferred' "$(run_case 1 0 1 1 '2099-01-01T00:00:00Z')"
assert_eq "api not configured open at all, subscription open and unfrozen: not deferred" \
  'not-deferred' "$(run_case 0 0 1 0 '')"

# --- What must not change: both lanes genuinely down still defers ----------

assert_eq "both lanes closed (frozen): deferred exactly as today" \
  'deferred' "$(run_case 1 1 1 1 '2099-01-01T00:00:00Z')"
assert_eq "one lane frozen, the sibling not configured open at all: deferred" \
  'deferred' "$(run_case 1 1 0 0 '2099-01-01T00:00:00Z')"

# --- Guard rails already present before this issue, still honoured ---------

assert_eq "neither lane frozen at all: not deferred, whatever is open" \
  'not-deferred' "$(run_case 1 0 0 0 '')"
assert_eq "both lanes closed by config alone (never frozen) invents no stand-down" \
  'not-deferred' "$(run_case 0 0 0 0 '')"
assert_eq "an expired resume_at does not defer even with both lanes otherwise closed" \
  'not-deferred' "$(run_case 1 1 0 0 '2000-01-01T00:00:00Z')"

if (( failures > 0 )); then
  printf '\n%s assertion(s) failed\n' "$failures"
  exit 1
fi
printf '\nAll assertions passed\n'
