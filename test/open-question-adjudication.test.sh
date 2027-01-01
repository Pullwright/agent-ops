#!/usr/bin/env bash
#
# test/open-question-adjudication.test.sh — regression test for the
# escalation/adjudication ladder behind requirement 8f's own landing gate
# (D18, agent-ops#668): `_landing_open_question_resolve`,
# `open_question_pass_available`, `open_question_adjudicated_before`,
# `open_question_escalate` and `run_open_question_adjudication`, all in
# lib/landing.sh.
#
# `test/landing-wiring.test.sh` covers the gate itself (`_landing_stage_
# attempt`'s own dispatch on a hit/clear/unknown label read), with `_landing_
# open_question_resolve` stubbed as a black box — the same relationship that
# file already has with `landing_eligible`. This file is the other half: what
# `_landing_open_question_resolve` itself actually does once called, with
# `run_open_question_adjudication` stubbed as its own black box, mirroring
# exactly how test/enabler-verdicts.test.sh treats `run_enabler_adjudication`
# (a live nested Claude launch has no place in a wiring test) — and, in its
# own section below, `run_open_question_adjudication`'s own internals tested
# directly, with `run_model_stage` stubbed instead.
#
# Every function here is lifted verbatim out of lib/landing.sh, so the
# assertions are about the shipped code rather than a copy of its logic.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/open-question-adjudication.test.sh
#
# Exit status is 0 iff every assertion passed.
#
# shellcheck disable=SC2016
# This file assembles a harness script whose `$`-expressions must reach the
# assembled file unexpanded; the single-quoted here-doc and `printf` lines
# below are deliberate.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CYCLE="$SCRIPT_DIR/lib/landing.sh"
ESCALATION_AUTONOMY="$SCRIPT_DIR/lib/escalation-autonomy.sh"
ESCALATION_LOOKUP="$SCRIPT_DIR/lib/escalation-lookup.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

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

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:             %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:                 %s\n' \
      "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

extract() {  # <function name> [source file, default $CYCLE]
  awk -v fn="^$1\\\\(\\\\) \\\\{" '$0 ~ fn { on = 1 } on { print } on && /^\}$/ { exit }' "${2:-$CYCLE}"
}

resolve_block="$(extract _landing_open_question_resolve)"
refuse_block="$(extract _landing_refuse)"
# `_landing_refuse` (TD-PPagop-26082823) reads this plain variable, never a
# function `extract` above can pull out — grepped for directly and pasted
# ahead of `$refuse_block` in the harness below, the same "lift verbatim"
# discipline every extracted block here already follows.
refusal_classes_line="$(grep -E '^_LANDING_REFUSAL_CLASSES=' "$CYCLE")"
pass_available_block="$(extract open_question_pass_available)"
adjudicated_before_block="$(extract open_question_adjudicated_before)"
escalate_block="$(extract open_question_escalate)"
adjudicate_block="$(extract run_open_question_adjudication)"
# Part E below exercises this one for real too (never stubbed, unlike every
# other harness in this file), alongside the real `escalate_block` — the
# question text these two hand each other is exactly what agent-ops#3143
# found dropped.
latest_block="$(extract landing_open_question_latest)"
# Part F/G/H below (agent-ops#2872) exercise these three for real: the live
# read for a Reviewer's own pipeline-marked PR comments, what `open_question_
# escalate` renders when the log join above comes back empty, and the
# backfill a later round posts once replication catches up to a question an
# earlier round's own filing could not recover.
reviewer_comment_urls_block="$(extract landing_open_question_reviewer_comment_urls)"
unrecorded_text_block="$(extract _landing_open_question_unrecorded_text)"
backfilled_block="$(extract landing_open_question_backfilled)"
backfill_block="$(extract landing_open_question_backfill)"
# The requirement 8f re-filing guard (agent-ops#779) reuses these two pure
# comparators verbatim from lib/escalation-autonomy.sh (they are `approver_
# escalate`'s own guard too — see test/approver.test.sh) rather than
# reimplementing the window/owed logic here.
refile_suppressed_block="$(extract escalation_refile_suppressed "$ESCALATION_AUTONOMY")"
event_logged_since_block="$(extract escalation_event_logged_since "$ESCALATION_AUTONOMY")"
# `open_question_pass_available` now reads through `escalation_issue_lookup`
# (lib/escalation-lookup.sh, agent-ops#2670) rather than its own inlined
# `gh issue list`/`jq` pair — lifted verbatim into harness_b below, the same
# "real implementation, never restated" discipline the two comparators above
# already follow.
escalation_lookup_block="$(extract escalation_issue_lookup "$ESCALATION_LOOKUP")"

for pair in "resolve_block:_landing_open_question_resolve" "refuse_block:_landing_refuse" \
            "refusal_classes_line:_LANDING_REFUSAL_CLASSES" \
            "pass_available_block:open_question_pass_available" \
            "adjudicated_before_block:open_question_adjudicated_before" \
            "escalate_block:open_question_escalate" \
            "adjudicate_block:run_open_question_adjudication" \
            "latest_block:landing_open_question_latest" \
            "reviewer_comment_urls_block:landing_open_question_reviewer_comment_urls" \
            "unrecorded_text_block:_landing_open_question_unrecorded_text" \
            "backfilled_block:landing_open_question_backfilled" \
            "backfill_block:landing_open_question_backfill"; do
  var="${pair%%:*}" name="${pair#*:}"
  if [[ -z "${!var}" ]]; then
    echo "FAIL - could not extract $name from lib/landing.sh — has it moved?" >&2
    exit 1
  fi
done
for pair in "refile_suppressed_block:escalation_refile_suppressed" \
            "event_logged_since_block:escalation_event_logged_since"; do
  var="${pair%%:*}" name="${pair#*:}"
  if [[ -z "${!var}" ]]; then
    echo "FAIL - could not extract $name from lib/escalation-autonomy.sh — has it moved?" >&2
    exit 1
  fi
done
if [[ -z "$escalation_lookup_block" ]]; then
  echo "FAIL - could not extract escalation_issue_lookup from lib/escalation-lookup.sh — has it moved?" >&2
  exit 1
fi

# ============================================================================
# Part A: `_landing_open_question_resolve`, `open_question_pass_available`,
# `open_question_adjudicated_before` and `open_question_escalate` — the
# ladder, with `run_open_question_adjudication` stubbed as a black box.
# ============================================================================

cat >"$tmp_dir/harness_a.sh" <<'HARNESS'
set -euo pipefail

selected_repo="Poetic-Poems/agent-ops"
enabler_escalation_label="agent-escalation"
enabler_assignee="warwickallen"
node_name="test-node"
cycle_id="20260825T000000Z-test-1"
cycle_dir="$T/cycle"
union_log="$T/union.jsonl"
log_file="$T/log.jsonl"
LANDING_OPEN_QUESTION_LABEL="open-question"
DEFAULTED_CONFIG="{\"escalation_autonomy\":\"$LEVEL\"}"
mkdir -p "$cycle_dir"
: >"$union_log"
: >"$log_file"

log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }

escalation_autonomy_configured_level() { printf '%s\n' "$*" >>"$T/level_args"; printf '%s' "$LEVEL"; }

open_question_pass_available() {
  printf '%s\n' "$*" >>"$T/pass_available_args"
  return "${PASS_AVAILABLE_RC:-0}"
}

run_open_question_adjudication() {
  printf '%s\n' "$*" >>"$T/adjudicate_args"
  printf '%s' "$ADJUDICATION_JSON"
}

landing_open_question_latest() {
  printf '%s\n' "$*" >>"$T/latest_args"
  printf '%s' "${LATEST_JSON:-[]}"
}

landing_open_question_label_release() {
  printf '%s\n' "$*" >>"$T/release_args"
  return "${RELEASE_RC:-0}"
}

open_question_escalate() {
  printf '%s\n' "$*" >>"$T/escalate_calls"
}

gh() {
  printf '%s\n' "$*" >>"$T/gh_calls"
  return 1
}

# Issue #1979, requirement 62: `_landing_refuse` (pasted below) now dispatches
# every refusal through these three — not extracted here, since this file's
# axis is the open-question ladder, never the notice comment's own content
# (test/landing.test.sh and test/landing-wiring.test.sh cover that directly).
# Stubbed as plain no-ops so a reference to any of the three never aborts
# this harness the way an undefined top-level command would under `errexit`.
_landing_refusal_persistent() { return 1; }
_landing_notice_upsert() { :; }
_landing_notice_clear() { :; }

HARNESS

URL="https://github.com/Poetic-Poems/agent-ops/pull/512"

{
  printf '%s\n' "$refusal_classes_line"
  printf '%s\n' "$refuse_block"
  printf '%s\n' "$resolve_block"
  printf '_landing_open_question_resolve "Poetic-Poems/agent-ops" "%s" "512" ""\n' "$URL"
} >>"$tmp_dir/harness_a.sh"

# run_case_a [KEY=VALUE ...]
run_case_a() {
  : >"$tmp_dir/events"; : >"$tmp_dir/level_args"; : >"$tmp_dir/pass_available_args"
  : >"$tmp_dir/adjudicate_args"; : >"$tmp_dir/latest_args"; : >"$tmp_dir/release_args"
  : >"$tmp_dir/escalate_calls"; : >"$tmp_dir/gh_calls"
  env -i PATH="$PATH" HOME="$HOME" \
    T="$tmp_dir" URL="$URL" \
    LEVEL="always-escalate" PASS_AVAILABLE_RC="0" ADJUDICATION_JSON='{}' \
    LATEST_JSON='[]' RELEASE_RC="0" \
    "$@" \
    bash "$tmp_dir/harness_a.sh" >"$tmp_dir/stdout_a" 2>"$tmp_dir/stderr_a"
  printf '%s' "$?"
}

events_a() { cat "$tmp_dir/events"; }
event_of_a() { awk -F'\t' -v e="$1" '$1==e{print $2}' "$tmp_dir/events" | tail -1; }

# --- always-escalate: never adjudicates, always escalates and refuses ------

rc="$(run_case_a LEVEL="always-escalate")"
assert_eq "always-escalate refuses" "1" "$rc"
assert_eq "always-escalate never asks open_question_pass_available" "" "$(cat "$tmp_dir/pass_available_args")"
assert_eq "always-escalate never runs an adjudication pass" "" "$(cat "$tmp_dir/adjudicate_args")"
assert_eq "always-escalate escalates exactly once" "1" "$(wc -l <"$tmp_dir/escalate_calls" | tr -d ' ')"
assert_contains "always-escalate's landing-refused names the item" \
  "open-question:$URL carries an unresolved open question" "$(event_of_a landing-refused)"

# --- adjudicate-first, no pass available: escalates without adjudicating ---

rc="$(run_case_a LEVEL="adjudicate-first" PASS_AVAILABLE_RC="1")"
assert_eq "adjudicate-first with no pass available refuses" "1" "$rc"
assert_eq "... having asked open_question_pass_available" \
  "1" "$(wc -l <"$tmp_dir/pass_available_args" | tr -d ' ')"
assert_eq "... but run no adjudication pass" "" "$(cat "$tmp_dir/adjudicate_args")"
assert_eq "... and still escalates exactly once" "1" "$(wc -l <"$tmp_dir/escalate_calls" | tr -d ' ')"

# --- adjudicate-first, settled: releases the label, posts nothing (no gh
#     stub configured to succeed — see gh() above), and passes ------------

rc="$(run_case_a LEVEL="adjudicate-first" PASS_AVAILABLE_RC="0" \
  ADJUDICATION_JSON='{"verdict":"settled","evidence":"the diff already answers it","answer":"Yes, CODEOWNERS is in scope."}')"
assert_eq "adjudicate-first settled falls through (does not refuse)" "0" "$rc"
assert_contains "... logs open-question-adjudication with verdict settled" \
  '"verdict":"settled"' "$(event_of_a open-question-adjudication)"
assert_contains "... carrying adjudication:true" '"adjudication":true' "$(event_of_a open-question-adjudication)"
assert_eq "... releases the label" "1" "$(wc -l <"$tmp_dir/release_args" | tr -d ' ')"
assert_eq "... escalates nothing" "" "$(cat "$tmp_dir/escalate_calls")"
assert_contains "... attempts to post the answer as a PR comment" \
  "pr comment $URL" "$(cat "$tmp_dir/gh_calls")"

# --- adjudicate-first, settled, but the label could not be released: still
#     falls through (not the pull request's fault) and warns -------------

rc="$(run_case_a LEVEL="adjudicate-first" PASS_AVAILABLE_RC="0" RELEASE_RC="1" \
  ADJUDICATION_JSON='{"verdict":"settled","evidence":"e","answer":""}')"
assert_eq "a settled verdict whose label release failed still falls through" "0" "$rc"
assert_contains "... and logs a warning naming the label" \
  "could not be removed" "$(event_of_a warning)"
assert_contains "... naming the true next-round outcome (escalates on the still-present label, never re-settles silently — agent-ops#984)" \
  "escalate on the still-present label" "$(event_of_a warning)"

# --- adjudicate-first, escalate: escalates with the adjudication's own
#     evidence and refuses ---------------------------------------------

rc="$(run_case_a LEVEL="adjudicate-first" PASS_AVAILABLE_RC="0" \
  ADJUDICATION_JSON='{"verdict":"escalate","evidence":"a human decision is needed"}')"
assert_eq "adjudicate-first escalate refuses" "1" "$rc"
assert_contains "... logs open-question-adjudication with verdict escalate" \
  '"verdict":"escalate"' "$(event_of_a open-question-adjudication)"
assert_eq "... escalates exactly once" "1" "$(wc -l <"$tmp_dir/escalate_calls" | tr -d ' ')"
assert_contains "... naming the adjudication pass could not settle it" \
  "the adjudication pass could not settle" "$(event_of_a landing-refused)"

# --- an unrecognised verdict from the adjudication pass reads as escalate,
#     never as settled — "cannot settle" is not "nothing wrong" ----------

rc="$(run_case_a LEVEL="adjudicate-first" PASS_AVAILABLE_RC="0" \
  ADJUDICATION_JSON='{"verdict":"something-else","evidence":"e"}')"
assert_eq "an unrecognised verdict refuses" "1" "$rc"
assert_contains "... logged as escalate, never settled" \
  '"verdict":"escalate"' "$(event_of_a open-question-adjudication)"

echo

# ============================================================================
# Part B: `open_question_pass_available` and
# `open_question_adjudicated_before`, on their own (a real `gh` stub and a
# real synthetic log, no `_landing_open_question_resolve` wrapper).
# ============================================================================

cat >"$tmp_dir/harness_b.sh" <<'HARNESS'
set -euo pipefail
enabler_escalation_label="agent-escalation"
union_log="$LOG"
log_file="$LOG"
log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }
gh() {
  if [[ "$1" == "issue" && "$2" == "list" ]]; then
    printf '%s' "$CLOSED_ISSUES_JSON"
    return 0
  fi
  return 1
}
HARNESS

{
  printf '%s\n' "$adjudicated_before_block"
  printf '%s\n' "$escalation_lookup_block"
  printf '%s\n' "$pass_available_block"
  printf 'open_question_pass_available "%s" "%s" "%s"\n' \
    'Poetic-Poems/agent-ops' "$URL" 'pr-512-open-question'
} >>"$tmp_dir/harness_b.sh"

run_case_b() {
  : >"$tmp_dir/events"
  env -i PATH="$PATH" HOME="$HOME" \
    T="$tmp_dir" URL="$URL" LOG="$tmp_dir/log.jsonl" \
    CLOSED_ISSUES_JSON="[]" \
    "$@" \
    bash "$tmp_dir/harness_b.sh" >"$tmp_dir/stdout_b" 2>"$tmp_dir/stderr_b"
  printf '%s' "$?"
}

: >"$tmp_dir/log.jsonl"
rc="$(run_case_b)"
assert_eq "no prior adjudication, no closed issue: a pass is available" "0" "$rc"

cat >"$tmp_dir/log.jsonl" <<EOF
{"ts":"2026-08-20T00:00:00Z","event":"open-question-raised","pr_url":"$URL"}
{"ts":"2026-08-20T01:00:00Z","event":"open-question-adjudication","pr_url":"$URL","verdict":"escalate"}
EOF
rc="$(run_case_b)"
assert_eq "an adjudication already on the log since the last raise: no pass" "1" "$rc"
assert_contains "... logs why" "already spent its one adjudication pass" "$(awk -F'\t' '$1=="warning"{print $2}' "$tmp_dir/events" | tail -1)"

rc="$(run_case_b CLOSED_ISSUES_JSON='[{"body":"Item: `pr-512-open-question` · pull request '"$URL"'"}]')"
assert_eq "a closed escalation issue for this item: a pass is available again" "0" "$rc"

cat >"$tmp_dir/log.jsonl" <<EOF
{"ts":"2026-08-20T00:00:00Z","event":"open-question-adjudication","pr_url":"$URL","verdict":"escalate"}
{"ts":"2026-08-21T00:00:00Z","event":"open-question-raised","pr_url":"$URL"}
EOF
rc="$(run_case_b)"
assert_eq "an adjudication event that predates the latest raise does not count" "0" "$rc"

echo

# ============================================================================
# Part C: `run_open_question_adjudication` itself — the prompt launch, model
# choice and verdict parsing — with `run_model_stage` stubbed instead of the
# whole ladder above it.
# ============================================================================

cat >"$tmp_dir/harness_c.sh" <<'HARNESS'
set -euo pipefail
PROMPTS_DIR="${PROMPTS_DIR_OVERRIDE:-$SCRIPT_DIR/prompts}"
state_dir="$T/state"
cycle_dir="$T/cycle"
union_log="$T/union.jsonl"
log_file="$T/log.jsonl"
stage_backstop_min=30
stage_inactivity_min=10
stage_kill_reason=""
stage_gaps_json='[]'
stage_lane_json='null'
approver_model_critical="${MODEL_CRITICAL-claude-fable-5}"
mkdir -p "$state_dir" "$cycle_dir"
: >"$union_log"; : >"$log_file"

log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }
# docs/reference/flow-schema.md, requirement 47, issue #596: run_open_question_
# adjudication's own stage-end site calls lib/rework.sh's rework_stage_
# rerun_maybe — out of this file's own scope (test/rework-record.test.sh
# covers it directly). Stubbed to a no-op, the same "does not fire" shape
# the real function takes whenever stage_kill_reason (set above) is empty.
rework_stage_rerun_maybe() { :; }
# docs/reference/flow-schema.md, requirement 50, issue #597: the same stage-end site
# also calls lib/node-time-state.sh's log_node_state_transition — out of
# this file's own scope (test/node-time-state.test.sh covers it directly).
log_node_state_transition() { :; }
landing_open_question_latest() { printf '%s' '[{"question":"is CODEOWNERS in scope?"}]'; }
stage_prompt_text() { printf '%s\n' "$3" >>"$T/prompt_actor_args"; printf 'THE PROMPT'; }
stage_budget_apply() { :; }
# Issue #2247: the launch draws a concrete member before the lane, through
# lib/stage-run.sh — out of this file's own scope (test/stage-run.test.sh
# covers the draw itself). Stubbed to the never-a-set pass-through, which is
# what the real function does for the plain model id this harness configures.
stage_model_resolve_into() { STAGE_MODEL_SET_EXTRA_JSON='{}'; printf -v "$1" '%s' "$2"; }
metering_fields() { printf '{}'; }
extract_json_result() { [[ -n "${1// /}" ]] || return 1; jq -c . <<<"$1"; }

run_model_stage() {
  printf '%s\n' "$3" >>"$T/launches"
  if [[ "${STAGE_RC:-0}" != "0" ]]; then
    return "$STAGE_RC"
  fi
  if [[ -n "${RESULT_JSON:-}" ]]; then
    jq -nc --arg r "$RESULT_JSON" '{result: $r}' >"$5"
  else
    : >"$5"
  fi
  return 0
}

HARNESS

{
  printf '%s\n' "$adjudicate_block"
  printf 'run_open_question_adjudication "%s" "%s" "%s"\n' 'Poetic-Poems/agent-ops' "$URL" '512'
} >>"$tmp_dir/harness_c.sh"

run_case_c() {
  : >"$tmp_dir/events"; : >"$tmp_dir/launches"; : >"$tmp_dir/prompt_actor_args"
  env -i PATH="$PATH" HOME="$HOME" \
    T="$tmp_dir" URL="$URL" SCRIPT_DIR="$SCRIPT_DIR" \
    STAGE_RC="0" RESULT_JSON='{"verdict":"settled","evidence":"e","answer":"a"}' \
    "$@" \
    bash "$tmp_dir/harness_c.sh" 2>"$tmp_dir/stderr_c"
}

out="$(run_case_c)"
assert_eq "builds its prompt as its own distinct actor, never approver or enabler-adjudicate" \
  "approver-adjudicate-open-question" "$(cat "$tmp_dir/prompt_actor_args")"
assert_eq "launches at approver_model_critical, never enabler_model or a Standard tier" \
  "claude-fable-5" "$(cat "$tmp_dir/launches")"
assert_eq "a settled verdict passes through with its answer" \
  '{"verdict":"settled","evidence":"e","answer":"a"}' "$out"

out="$(run_case_c MODEL_CRITICAL="")"
assert_eq "no approver_model_critical configured escalates without launching anything" \
  '{"verdict":"escalate","evidence":"no approver_model_critical is configured to adjudicate this question"}' "$out"
assert_eq "... and launches nothing" "" "$(cat "$tmp_dir/launches")"

out="$(run_case_c PROMPTS_DIR_OVERRIDE="$tmp_dir/no-prompts-here")"
assert_eq "a missing prompt file escalates without launching anything" \
  '{"verdict":"escalate","evidence":"no prompts/approver-adjudicate-open-question.md in this installation"}' "$out"
assert_eq "... and launches nothing" "" "$(cat "$tmp_dir/launches")"

out="$(run_case_c STAGE_RC="1" RESULT_JSON="")"
assert_eq "a stage failure escalates" \
  '{"verdict":"escalate","evidence":"the adjudication engagement returned no parseable verdict"}' "$out"

out="$(run_case_c STAGE_RC="124" RESULT_JSON="")"
assert_eq "a timeout escalates with its own evidence" \
  '{"verdict":"escalate","evidence":"the adjudication engagement timed out"}' "$out"

out="$(run_case_c RESULT_JSON='not json at all')"
assert_eq "an unparseable result escalates" \
  '{"verdict":"escalate","evidence":"the adjudication engagement returned no parseable verdict"}' "$out"

out="$(run_case_c RESULT_JSON='{"verdict":"land","evidence":"e"}')"
assert_eq "requirement 8c's own land/refuse/escalate vocabulary is not read as settled" \
  '{"verdict":"escalate","evidence":"e"}' "$out"

echo

# ============================================================================
# Part D: `open_question_escalate` itself — the issue body it composes and
# `create_escalation_issue`'s dedup key.
# ============================================================================

cat >"$tmp_dir/harness_d.sh" <<'HARNESS'
set -euo pipefail
enabler_escalation_label="agent-escalation"
# lib/landing.sh's own fixed label, which the issue body names so the human
# is told what actually releases the gate (only removing it, or a `settled`
# adjudication, does — closing the issue does not).
LANDING_OPEN_QUESTION_LABEL="open-question"
cycle_id="20260825T000000Z-test-1"
node_name="test-node"
cycle_dir="$T/cycle"
union_log="$T/union.jsonl"
log_file="$T/log.jsonl"
escalation_refile_after_hours="${WINDOW_HOURS:-24}"
mkdir -p "$cycle_dir"
: >"$union_log"
: >"$log_file"
[[ -n "${UNION_LOG_SEED:-}" ]] && printf '%s\n' "$UNION_LOG_SEED" >>"$union_log"

log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }

# escalation_open_existing (lib/enabler.sh) is a live GitHub read — stubbed
# here as a black box, the same relationship this harness already has with
# create_escalation_issue. OPEN_EXISTING, when set, is "<number>\t<url>";
# unset/empty means no open issue already carries this escalation.
escalation_open_existing() {
  printf '%s\n' "$*" >>"$T/open_existing_args"
  [[ -n "${OPEN_EXISTING:-}" ]] && printf '%s' "$OPEN_EXISTING"
  return 0
}

# escalation_recent_close (lib/enabler.sh) is a live GitHub read — stubbed
# here as a black box, the same relationship this harness already has with
# create_escalation_issue. RECENT_CLOSE, when set, is
# "<number>\t<url>\t<closedAt>"; unset/empty means no recent close.
escalation_recent_close() {
  printf '%s\n' "$*" >>"$T/recent_close_args"
  [[ -n "${RECENT_CLOSE:-}" ]] && printf '%s' "$RECENT_CLOSE"
  return 0
}

create_escalation_issue() {
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"$T/create_args"
  cat "$5" >"$T/body.md"
  [[ "${CREATE_RC:-0}" == "0" ]] || return 1
  printf '42\thttps://github.com/Poetic-Poems/agent-ops/issues/42'
}

# landing_open_question_backfill (agent-ops#2872) is this file's own
# concern, exercised for real in Part G/H below — stubbed here as a black
# box, the same relationship this harness already has with create_
# escalation_issue, so the open-existing short-circuit case below (which
# now calls it) has something to call without reaching a live `gh`.
landing_open_question_backfill() {
  printf '%s\n' "$*" >>"$T/backfill_args"
}
HARNESS

{
  printf '%s\n' "$refile_suppressed_block"
  printf '%s\n' "$event_logged_since_block"
  printf '%s\n' "$escalate_block"
  printf 'open_question_escalate "Poetic-Poems/agent-ops" "%s" "pr-512-open-question" "$QUESTIONS_JSON" "${ADJUDICATION_JSON:-}"\n' \
    'https://github.com/Poetic-Poems/agent-ops/pull/512'
} >>"$tmp_dir/harness_d.sh"

run_case_d() {
  : >"$tmp_dir/events"; : >"$tmp_dir/create_args"; : >"$tmp_dir/recent_close_args"
  : >"$tmp_dir/open_existing_args"; : >"$tmp_dir/backfill_args"; rm -f "$tmp_dir/body.md"
  env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" \
    CREATE_RC="0" \
    "$@" \
    bash "$tmp_dir/harness_d.sh" >/dev/null 2>"$tmp_dir/stderr_d"
}

QUESTIONS='[{"question":"Is CODEOWNERS in scope?","why_this_actor_cannot_settle_it":"scope judgement call","comment_url":"https://github.com/x/y/pull/1#issuecomment-1"}]'

run_case_d QUESTIONS_JSON="$QUESTIONS"
assert_contains "escalates against the item's own repo, item ref and label" \
  $'Poetic-Poems/agent-ops\tpr-512-open-question\tagent-escalation' "$(cat "$tmp_dir/create_args")"
assert_contains "the issue body names the question" \
  "Is CODEOWNERS in scope?" "$(cat "$tmp_dir/body.md")"
assert_contains "... and why the Reviewer could not settle it" \
  "scope judgement call" "$(cat "$tmp_dir/body.md")"
assert_contains "... and the pull request's own footer, distinct from pr-<n>-approver-adjudication" \
  "pr-512-open-question" "$(cat "$tmp_dir/body.md")"
assert_contains "... and tells the human that removing the label is what releases the gate" \
  "remove the \`open-question\` label" "$(cat "$tmp_dir/body.md")"
assert_contains "... never that closing the issue alone clears it" \
  "Closing this issue alone does not clear it" "$(cat "$tmp_dir/body.md")"
assert_contains "logs open-question-escalated with the issue number and url" \
  '"issue_number":42' "$(awk -F'\t' '$1=="open-question-escalated"{print $2}' "$tmp_dir/events")"

run_case_d QUESTIONS_JSON="$QUESTIONS" ADJUDICATION_JSON='{"verdict":"escalate","evidence":"could not settle it"}'
assert_contains "an adjudication attempt is quoted in the issue body" \
  "Adjudication attempted" "$(cat "$tmp_dir/body.md")"
assert_contains "... including its own evidence" \
  "could not settle it" "$(cat "$tmp_dir/body.md")"

run_case_d QUESTIONS_JSON="$QUESTIONS" CREATE_RC="1"
assert_eq "a failed filing logs a warning, never open-question-escalated" \
  "" "$(awk -F'\t' '$1=="open-question-escalated"{print $2}' "$tmp_dir/events")"
assert_contains "... naming the pull request" \
  "the escalation issue could not be filed" \
  "$(awk -F'\t' '$1=="warning"{print $2}' "$tmp_dir/events")"

# --- the open-escalation short-circuit (agent-ops#2620) --------------------

OPEN_ISSUE=$'43\thttps://github.com/Poetic-Poems/agent-ops/issues/43'

run_case_d QUESTIONS_JSON="$QUESTIONS" OPEN_EXISTING="$OPEN_ISSUE"
assert_eq "an already-open escalation issue short-circuits before any recent-close read" \
  "" "$(cat "$tmp_dir/recent_close_args")"
assert_eq "... files nothing" "" "$(cat "$tmp_dir/create_args")"
assert_eq "... logs no open-question-escalated" "" \
  "$(awk -F'\t' '$1=="open-question-escalated"{print $2}' "$tmp_dir/events")"
assert_contains "... logs the lightweight skip event naming the existing issue" \
  '"issue_url":"https://github.com/Poetic-Poems/agent-ops/issues/43"' \
  "$(awk -F'\t' '$1=="open-question-escalation-skipped-open"{print $2}' "$tmp_dir/events")"
assert_contains "... and the pull request" \
  '"pr_url":"https://github.com/Poetic-Poems/agent-ops/pull/512"' \
  "$(awk -F'\t' '$1=="open-question-escalation-skipped-open"{print $2}' "$tmp_dir/events")"
assert_contains "... and the item ref" \
  '"item":"pr-512-open-question"' \
  "$(awk -F'\t' '$1=="open-question-escalation-skipped-open"{print $2}' "$tmp_dir/events")"
# agent-ops#3268 review: this stub's own args were captured but never
# asserted on, so even this much of the wiring (that the short-circuit
# really does hand off to the backfill function, naming the open issue, the
# pull request and the recovered-question JSON) went unverified.
assert_contains "... and hands off to the backfill stub naming the open issue and the pull request" \
  "Poetic-Poems/agent-ops 43 https://github.com/Poetic-Poems/agent-ops/issues/43 https://github.com/Poetic-Poems/agent-ops/pull/512" \
  "$(cat "$tmp_dir/backfill_args")"
assert_contains "... including the question text itself" \
  "Is CODEOWNERS in scope?" "$(cat "$tmp_dir/backfill_args")"

run_case_d QUESTIONS_JSON="$QUESTIONS"
assert_contains "no open issue: the open-existing check still ran, against the item's own repo and ref" \
  "Poetic-Poems/agent-ops pr-512-open-question" "$(cat "$tmp_dir/open_existing_args")"
assert_contains "... and filing proceeds exactly as before this short-circuit existed" \
  $'Poetic-Poems/agent-ops\tpr-512-open-question\tagent-escalation' "$(cat "$tmp_dir/create_args")"
assert_contains "... logging open-question-escalated" \
  '"issue_number":42' "$(awk -F'\t' '$1=="open-question-escalated"{print $2}' "$tmp_dir/events")"

# --- the requirement 8f re-filing guard (agent-ops#779, decided on #784) ----

recent_1h_ago="$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)"
recent_25h_ago="$(date -u -d '-25 hours' +%Y-%m-%dT%H:%M:%SZ)"
PRIOR_ISSUE=$'41\thttps://github.com/Poetic-Poems/agent-ops/issues/41\t'"$recent_1h_ago"
PRIOR_ISSUE_LAPSED=$'41\thttps://github.com/Poetic-Poems/agent-ops/issues/41\t'"$recent_25h_ago"

# closed 1h ago, 24h window, no adjudication pass this round: suppressed —
# no create call, no open-question-escalated, a warning naming the prior issue.
run_case_d QUESTIONS_JSON="$QUESTIONS" RECENT_CLOSE="$PRIOR_ISSUE"
assert_eq "within the window, no owed re-escalation: files nothing" "" "$(cat "$tmp_dir/create_args")"
assert_eq "... and logs no open-question-escalated" "" \
  "$(awk -F'\t' '$1=="open-question-escalated"{print $2}' "$tmp_dir/events")"
assert_contains "... its warning names the prior issue" \
  "https://github.com/Poetic-Poems/agent-ops/issues/41" \
  "$(awk -F'\t' '$1=="warning"{print $2}' "$tmp_dir/events")"

# closed 1h ago, an adjudication pass ran this round, and no
# open-question-escalated logged for this pull request since that close: the
# one owed re-escalation always files, window or not, and the body says why
# it's back.
run_case_d QUESTIONS_JSON="$QUESTIONS" RECENT_CLOSE="$PRIOR_ISSUE" \
  ADJUDICATION_JSON='{"verdict":"escalate","evidence":"could not settle it"}'
assert_contains "the owed re-escalation still files" \
  $'Poetic-Poems/agent-ops\tpr-512-open-question\tagent-escalation' "$(cat "$tmp_dir/create_args")"
assert_contains "... naming the prior issue" \
  "https://github.com/Poetic-Poems/agent-ops/issues/41" "$(cat "$tmp_dir/body.md")"
assert_contains "... under a \"Why this is back\" section" \
  "Why this is back" "$(cat "$tmp_dir/body.md")"
assert_contains "... naming removing the label as the releasing act, not the closed issue" \
  "is what releases it" "$(cat "$tmp_dir/body.md")"

# same as above, but this close's one owed re-escalation was already spent
# earlier the same round (an open-question-escalated event already on the
# log at or after the close): back under the ordinary window, suppressed.
seeded_event="$(jq -nc --arg u 'https://github.com/Poetic-Poems/agent-ops/pull/512' --arg t "$recent_1h_ago" \
  '{ts: $t, event: "open-question-escalated", pr_url: $u, issue_number: 41,
    issue_url: "https://github.com/Poetic-Poems/agent-ops/issues/41"}')"
run_case_d QUESTIONS_JSON="$QUESTIONS" RECENT_CLOSE="$PRIOR_ISSUE" \
  ADJUDICATION_JSON='{"verdict":"escalate","evidence":"could not settle it"}' \
  UNION_LOG_SEED="$seeded_event"
assert_eq "the owed re-escalation, once already spent, is suppressed like any other" \
  "" "$(cat "$tmp_dir/create_args")"

# the most recent close is older than the window: no owed re-escalation is
# even needed — it just files normally, with the same "why it's back" body.
run_case_d QUESTIONS_JSON="$QUESTIONS" RECENT_CLOSE="$PRIOR_ISSUE_LAPSED"
assert_contains "a close older than the window files normally" \
  $'Poetic-Poems/agent-ops\tpr-512-open-question\tagent-escalation' "$(cat "$tmp_dir/create_args")"
assert_contains "... and still explains why it's back" \
  "Why this is back" "$(cat "$tmp_dir/body.md")"

# escalation_refile_after_hours: 0 is the explicit off switch — every
# refusing round files, exactly as before this guard existed, however recent
# the close and however many were already filed this round.
run_case_d QUESTIONS_JSON="$QUESTIONS" RECENT_CLOSE="$PRIOR_ISSUE" WINDOW_HOURS="0"
assert_contains "a window of 0 always files" \
  $'Poetic-Poems/agent-ops\tpr-512-open-question\tagent-escalation' "$(cat "$tmp_dir/create_args")"

# no recent close at all: unchanged from before this guard existed — no
# "why it's back" section, ordinary filing.
run_case_d QUESTIONS_JSON="$QUESTIONS"
assert_not_contains "no recent close: no 'why it's back' section" \
  "Why this is back" "$(cat "$tmp_dir/body.md")"

echo

# ============================================================================
# Part E (agent-ops#3143): `landing_open_question_latest` feeding
# `open_question_escalate` for real, both lifted verbatim — unlike every
# harness above, which stubs one or the other. Poetic-Poems/poetic-fiddle#607
# shipped with its "## The question" section reading literally "(no question
# text recorded)" because `$union_log` — a fleet snapshot taken once at cycle
# start — was read alone, unioned with nothing, while the very question it
# was missing had just been appended to this same process's own `$log_file`
# moments earlier in that same cycle. This reproduces exactly that ordering:
# `$union_log` is sealed (written, then never touched again) before
# `$log_file` ever learns of the question, and the escalation path runs only
# after both exist — the same "raise, then immediately escalate" sequence
# agent-ops#3143's own evidence traced in production.
# ============================================================================

cat >"$tmp_dir/harness_e.sh" <<'HARNESS'
set -euo pipefail
enabler_escalation_label="agent-escalation"
LANDING_OPEN_QUESTION_LABEL="open-question"
cycle_id="20260825T000000Z-test-1"
node_name="test-node"
cycle_dir="$T/cycle"
union_log="$T/union.jsonl"
log_file="$T/log.jsonl"
escalation_refile_after_hours="24"
mkdir -p "$cycle_dir"

log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }

escalation_open_existing() { return 0; }
escalation_recent_close() { return 0; }
create_escalation_issue() {
  cat "$5" >"$T/body.md"
  printf '42\thttps://github.com/Poetic-Poems/agent-ops/issues/42'
}
HARNESS

{
  printf '%s\n' "$latest_block"
  printf '%s\n' "$refile_suppressed_block"
  printf '%s\n' "$event_logged_since_block"
  printf '%s\n' "$escalate_block"
  printf 'QUESTIONS_JSON="$(landing_open_question_latest "%s" "$union_log" "$log_file")"\n' \
    'https://github.com/Poetic-Poems/agent-ops/pull/512'
  printf 'open_question_escalate "Poetic-Poems/agent-ops" "%s" "pr-512-open-question" "$QUESTIONS_JSON"\n' \
    'https://github.com/Poetic-Poems/agent-ops/pull/512'
} >>"$tmp_dir/harness_e.sh"

# $union_log is written, and only then $log_file — the same-process,
# same-cycle race: the snapshot predates the write it was supposed to see.
: >"$tmp_dir/union.jsonl"
cat >"$tmp_dir/log.jsonl" <<EOF
{"ts":"2026-12-11T04:51:28Z","event":"open-question-raised","repo":"Poetic-Poems/agent-ops","pr_url":"https://github.com/Poetic-Poems/agent-ops/pull/512","questions":[{"question":"Should this documentation-accuracy fix also bump the Privacy Policy's lastUpdated date?","why_this_actor_cannot_settle_it":"scope judgement call","comment_url":"https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-1"}]}
EOF

env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" \
  bash "$tmp_dir/harness_e.sh" >/dev/null 2>"$tmp_dir/stderr_e"

assert_contains "a question raised to \$log_file after \$union_log was snapshotted still reaches the escalation body" \
  "Should this documentation-accuracy fix also bump the Privacy Policy's lastUpdated date?" \
  "$(cat "$tmp_dir/body.md")"
assert_not_contains "... never the placeholder that shipped on poetic-fiddle#607" \
  "(no question text recorded)" "$(cat "$tmp_dir/body.md")"

# Same race, the other way round: a peer node's own question reached only
# the fleet-wide $union_log (this node's own $log_file never saw it) — the
# cross-node case the original single-source convention already handled,
# and which the union above must keep handling.
: >"$tmp_dir/log.jsonl"
cat >"$tmp_dir/union.jsonl" <<EOF
{"ts":"2026-12-11T04:51:28Z","event":"open-question-raised","repo":"Poetic-Poems/agent-ops","pr_url":"https://github.com/Poetic-Poems/agent-ops/pull/512","questions":[{"question":"A peer node's own question, logged only to the fleet log","why_this_actor_cannot_settle_it":"scope judgement call","comment_url":"https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-2"}]}
EOF

env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" \
  bash "$tmp_dir/harness_e.sh" >/dev/null 2>"$tmp_dir/stderr_e"

assert_contains "a peer node's question on \$union_log alone still reaches the escalation body" \
  "A peer node's own question, logged only to the fleet log" "$(cat "$tmp_dir/body.md")"

echo

# ============================================================================
# A fake `gh`, shared by Parts F-H below (agent-ops#2872): `landing_open_
# question_reviewer_comment_urls`, `landing_open_question_backfilled` and
# `landing_open_question_backfill` are live GitHub reads/writes by design —
# the whole point is to reach past a log source's own replication lag — so
# they cannot be exercised for real without one. `FAKE_GH_API_OUT` stands in
# for `gh api .../comments --paginate --slurp`'s own raw output — a JSON
# array of pages, each page itself an array of comment objects — since both
# callers now pipe that through a real `jq` of their own (agent-ops#3268
# review) rather than `gh`'s `--jq`, which only ever filtered one page at a
# time; defaults to `[]` (no pages) when unset. `FAKE_GH_ISSUE_BODY` stands
# in for `gh issue view --json body --jq .body`; `gh issue comment
# --body-file <path>` appends that file's own content to $T/comment_log and
# always succeeds.
# ============================================================================

cat >"$tmp_dir/fake_gh.sh" <<'FAKE_GH'
#!/usr/bin/env bash
case "$1" in
  api)
    [[ -z "${FAKE_GH_API_FAIL:-}" ]] || exit 1
    printf '%s' "${FAKE_GH_API_OUT:-[]}"
    ;;
  issue)
    case "$2" in
      view) printf '%s' "${FAKE_GH_ISSUE_BODY:-}" ;;
      comment)
        body_file="${*: -1}"
        cat "$body_file" >>"$FAKE_GH_COMMENT_LOG"
        printf 'https://github.com/x/y/issues/1#issuecomment-99\n'
        ;;
    esac
    ;;
esac
FAKE_GH
chmod +x "$tmp_dir/fake_gh.sh"

# ============================================================================
# Part F (agent-ops#2872): `landing_open_question_reviewer_comment_urls` and
# `_landing_open_question_unrecorded_text`, exercised directly.
# ============================================================================

cat >"$tmp_dir/harness_f.sh" <<'HARNESS'
set -euo pipefail
LANDING_GH="$T/fake_gh.sh"
HARNESS
{
  printf '%s\n' "$reviewer_comment_urls_block"
  printf '%s\n' "$unrecorded_text_block"
} >>"$tmp_dir/harness_f.sh"

run_case_f() {  # <call> [env assignments...]
  local call="$1"; shift
  env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" "$@" \
    bash -c "source \"\$T/harness_f.sh\"; $call" 2>"$tmp_dir/stderr_f"
}

single_page_hit='[[{"html_url":"https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-1","body":"<!-- agent-ops:pipeline-comment cycle=c actor=reviewer -->"}]]'

out="$(run_case_f 'landing_open_question_reviewer_comment_urls "https://github.com/Poetic-Poems/agent-ops/pull/512" "Poetic-Poems/agent-ops"' \
  FAKE_GH_API_OUT="$single_page_hit")"
assert_eq "reviewer_comment_urls prints the reviewer-marked comment's own url" \
  "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-1" "$out"

out="$(run_case_f 'landing_open_question_reviewer_comment_urls "https://github.com/Poetic-Poems/agent-ops/pull/512" "Poetic-Poems/agent-ops"' \
  FAKE_GH_API_OUT='[]')"
assert_eq "... nothing when gh's own pages carried no reviewer-marked comment" "" "$out"

out="$(run_case_f 'landing_open_question_reviewer_comment_urls "not-a-pr-url" "Poetic-Poems/agent-ops"')"
assert_eq "... nothing for a PR_URL with no /pull/<n> to parse, never invoking gh at all" "" "$out"

# The cross-page ordering bug (agent-ops#3268 review): `gh api --paginate`
# applies `--jq` once per page, so filtering and reversing inline only
# reordered each page's own comments, never the pages relative to each
# other. Two pages of two comments each, oldest (#1) to newest (#4); the
# fix (`--slurp` plus a separate `jq`, reversing once over the flattened
# whole) must read "most recent first" across both pages, not just within
# one.
two_pages=$(cat <<'JSON'
[
  [
    {"html_url": "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-1", "body": "<!-- agent-ops:pipeline-comment cycle=c actor=reviewer -->"},
    {"html_url": "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-2", "body": "<!-- agent-ops:pipeline-comment cycle=c actor=reviewer -->"}
  ],
  [
    {"html_url": "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-3", "body": "<!-- agent-ops:pipeline-comment cycle=c actor=reviewer -->"},
    {"html_url": "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-4", "body": "<!-- agent-ops:pipeline-comment cycle=c actor=reviewer -->"}
  ]
]
JSON
)
out="$(run_case_f 'landing_open_question_reviewer_comment_urls "https://github.com/Poetic-Poems/agent-ops/pull/512" "Poetic-Poems/agent-ops"' \
  FAKE_GH_API_OUT="$two_pages")"
assert_eq "most recent first holds across pages, not only within one" \
  $'https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-4\nhttps://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-3\nhttps://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-2\nhttps://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-1' \
  "$out"

# `_landing_open_question_unrecorded_text`: a Reviewer comment standing on
# the pull request (agent-ops#2872's own recoverable-but-stale case) says so
# plainly and points at it, rather than the bare placeholder agent-ops#1525
# reserves for the one case with nothing to point at.
out="$(run_case_f '_landing_open_question_unrecorded_text "Poetic-Poems/agent-ops" "https://github.com/Poetic-Poems/agent-ops/pull/512"' \
  FAKE_GH_API_OUT="$single_page_hit")"
assert_contains "a standing Reviewer comment: says the text could not be recovered automatically" \
  "could not be recovered automatically" "$out"
assert_contains "... and points at the comment" \
  "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-1" "$out"
assert_not_contains "... never the bare placeholder" "(no question text recorded)" "$out"

out="$(run_case_f '_landing_open_question_unrecorded_text "Poetic-Poems/agent-ops" "https://github.com/Poetic-Poems/agent-ops/pull/512"' \
  FAKE_GH_API_OUT='[]')"
assert_eq "no Reviewer comment at all (agent-ops#1525's own genuinely unexplained case): the original wording, unchanged" \
  "(no question text recorded)" "$out"

echo

# ============================================================================
# Part G (agent-ops#2872): `landing_open_question_backfill`, exercised
# directly.
# ============================================================================

cat >"$tmp_dir/harness_g.sh" <<'HARNESS'
set -euo pipefail
LANDING_GH="$T/fake_gh.sh"
cycle_dir="$T/cycle"
mkdir -p "$cycle_dir"
log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }
HARNESS
{
  printf '%s\n' "$backfilled_block"
  printf '%s\n' "$backfill_block"
} >>"$tmp_dir/harness_g.sh"

QJSON='[{"question":"Is CODEOWNERS in scope?","why_this_actor_cannot_settle_it":"scope judgement call","comment_url":"https://github.com/x/y/pull/1#issuecomment-1"}]'

run_case_g() {  # env assignments..., then calls landing_open_question_backfill with fixed args
  : >"$tmp_dir/events"; : >"$tmp_dir/comment_log"
  env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" FAKE_GH_COMMENT_LOG="$tmp_dir/comment_log" "$@" \
    bash -c "source \"\$T/harness_g.sh\"; landing_open_question_backfill \
      'Poetic-Poems/agent-ops' '43' 'https://github.com/Poetic-Poems/agent-ops/issues/43' \
      'https://github.com/Poetic-Poems/agent-ops/pull/512' '$QJSON'" 2>"$tmp_dir/stderr_g"
}

run_case_g FAKE_GH_ISSUE_BODY='## The question

(no question text recorded)'
assert_contains "a recovered question backfills a comment naming it" \
  "Is CODEOWNERS in scope?" "$(cat "$tmp_dir/comment_log")"
assert_contains "... logs open-question-escalation-backfilled" \
  '"issue_number":43' "$(awk -F'\t' '$1=="open-question-escalation-backfilled"{print $2}' "$tmp_dir/events")"

run_case_g FAKE_GH_ISSUE_BODY='## The question

The question text could not be recovered automatically when this escalation was filed.'
assert_contains "... also backfills agent-ops#2872's own \"could not be recovered\" wording" \
  "Is CODEOWNERS in scope?" "$(cat "$tmp_dir/comment_log")"

run_case_g FAKE_GH_ISSUE_BODY='## The question

Is CODEOWNERS in scope?'
assert_eq "an issue whose body already carries the real question: nothing to backfill" \
  "" "$(cat "$tmp_dir/comment_log")"
assert_eq "... and no backfilled event logged" "" \
  "$(awk -F'\t' '$1=="open-question-escalation-backfilled"{print $2}' "$tmp_dir/events")"

env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" FAKE_GH_COMMENT_LOG="$tmp_dir/comment_log" \
  FAKE_GH_ISSUE_BODY='## The question

(no question text recorded)' \
  bash -c "source \"\$T/harness_g.sh\"; landing_open_question_backfill \
    'Poetic-Poems/agent-ops' '43' 'https://github.com/Poetic-Poems/agent-ops/issues/43' \
    'https://github.com/Poetic-Poems/agent-ops/pull/512' '[]'" \
  2>"$tmp_dir/stderr_g" || true
assert_eq "an empty QUESTIONS_JSON (still not recovered): nothing to backfill, no gh write at all" \
  "" "$(cat "$tmp_dir/comment_log" 2>/dev/null || true)"

# `landing_open_question_backfilled`, exercised directly: true (exit 0)
# whenever the issue's own comments already carry the backfill marker,
# false (exit 1) otherwise — including a `gh` read that fails outright,
# which must fail open to "not yet backfilled" the same way every other
# read in this file does, never silently claim the opposite.
run_case_g_backfilled() {  # env assignments...
  env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" "$@" \
    bash -c "source \"\$T/harness_g.sh\"; landing_open_question_backfilled '43' 'Poetic-Poems/agent-ops'" \
    2>"$tmp_dir/stderr_g"
}
run_case_g_backfilled FAKE_GH_API_OUT='[[{"html_url":"https://github.com/x/y/issues/43#issuecomment-99","body":"<!-- agent-ops:open-question-backfilled -->\n## The question (recovered)"}]]'
assert_eq "a comment carrying the backfill marker: already backfilled" "0" "$?"
run_case_g_backfilled FAKE_GH_API_OUT='[[{"html_url":"https://github.com/x/y/issues/43#issuecomment-1","body":"some other comment"}]]'
assert_eq "no comment carries the marker: not yet backfilled" "1" "$?"
run_case_g_backfilled FAKE_GH_API_FAIL=1
assert_eq "a failed gh read: not yet backfilled, never the opposite" "1" "$?"

# The repeat-round defect itself (agent-ops#3268 review): `landing_open_
# question_backfill`'s only guard used to be the issue's own *body*, which
# it deliberately never edits — so a later round's live read, landed after
# an earlier round's own backfill comment already posted (the body is still
# the unchanged placeholder either way), must still see that comment and
# post nothing a second time. Two separate invocations, exactly as two
# separate pipeline rounds would make them — never a single process calling
# the function twice, which this defect's own nature (a fresh `gh` read
# each round) would not exercise faithfully.
run_case_g FAKE_GH_ISSUE_BODY='## The question

(no question text recorded)'
assert_contains "round 1: no backfill comment exists yet, so it posts one" \
  "Is CODEOWNERS in scope?" "$(cat "$tmp_dir/comment_log")"

run_case_g FAKE_GH_ISSUE_BODY='## The question

(no question text recorded)' \
  FAKE_GH_API_OUT='[[{"html_url":"https://github.com/x/y/issues/43#issuecomment-99","body":"<!-- agent-ops:open-question-backfilled -->\n## The question (recovered)\n\nIs CODEOWNERS in scope?"}]]'
assert_eq "round 2, same unchanged placeholder body: the standing backfill comment is found, so nothing posts again" \
  "" "$(cat "$tmp_dir/comment_log")"
assert_eq "... and logs no second open-question-escalation-backfilled either" "" \
  "$(awk -F'\t' '$1=="open-question-escalation-backfilled"{print $2}' "$tmp_dir/events")"

echo

# ============================================================================
# Part H (agent-ops#2872): `open_question_escalate` end to end, with the
# real `landing_open_question_backfill`/`landing_open_question_backfilled`/
# `landing_open_question_reviewer_comment_urls`/`_landing_open_question_
# unrecorded_text` lifted alongside it — the acceptance criteria's (b)
# cross-node case (a question raised on a peer node, escalated before
# replication catches up to either log source, still carries *something* a
# human can use), (c) agent-ops#1525's own untouched case, and (d) the
# open-issue short-circuit (agent-ops#2620) actually handing off to a real,
# live-gh-backed backfill rather than the black-box stub Part D exercises.
#
# `escalation_open_existing` honours OPEN_EXISTING the same way Part D's own
# stub does (`"<number>\t<url>"`, unset/empty meaning no open issue) — the
# agent-ops#3268 review's own finding: the prior version's `return 0` with no
# output always read as "no open issue" to the `[[ -n "$open_existing" ]]`
# check in `open_question_escalate`, so the open-issue short-circuit — the
# only path that reaches the backfill — was never actually taken here, and a
# repeat-round regression in that handoff could not have shown up in this
# file.
# ============================================================================

cat >"$tmp_dir/harness_h.sh" <<'HARNESS'
set -euo pipefail
enabler_escalation_label="agent-escalation"
LANDING_OPEN_QUESTION_LABEL="open-question"
LANDING_GH="$T/fake_gh.sh"
cycle_id="20260825T000000Z-test-1"
node_name="test-node"
cycle_dir="$T/cycle"
escalation_refile_after_hours="24"
mkdir -p "$cycle_dir"

log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }
escalation_open_existing() {
  [[ -n "${OPEN_EXISTING:-}" ]] && printf '%s' "$OPEN_EXISTING"
  return 0
}
escalation_recent_close() { return 0; }
create_escalation_issue() {
  cat "$5" >"$T/body.md"
  printf '42\thttps://github.com/Poetic-Poems/agent-ops/issues/42'
}
HARNESS
{
  printf '%s\n' "$refile_suppressed_block"
  printf '%s\n' "$event_logged_since_block"
  printf '%s\n' "$reviewer_comment_urls_block"
  printf '%s\n' "$unrecorded_text_block"
  printf '%s\n' "$backfilled_block"
  printf '%s\n' "$backfill_block"
  printf '%s\n' "$escalate_block"
  printf 'open_question_escalate "Poetic-Poems/agent-ops" "%s" "pr-512-open-question" "${QUESTIONS_JSON:-[]}"\n' \
    'https://github.com/Poetic-Poems/agent-ops/pull/512'
} >>"$tmp_dir/harness_h.sh"

run_case_h() {
  env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" FAKE_GH_COMMENT_LOG="$tmp_dir/comment_log" "$@" \
    bash "$tmp_dir/harness_h.sh" >/dev/null 2>"$tmp_dir/stderr_h"
}

single_page_hit='[[{"html_url":"https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-7","body":"<!-- agent-ops:pipeline-comment cycle=c actor=reviewer -->"}]]'

# (b) The cross-node shape: both log sources came back empty (hence the "[]"
# passed above, matching a real caller's own `landing_open_question_latest`
# read under the same replication-lag race), but the Reviewer's own
# pipeline-marked comment is standing on the pull request.
run_case_h FAKE_GH_API_OUT="$single_page_hit"
assert_contains "cross-node, replication not yet caught up: still points at the Reviewer's own comment" \
  "https://github.com/Poetic-Poems/agent-ops/pull/512#issuecomment-7" "$(cat "$tmp_dir/body.md")"
assert_not_contains "... never the bare placeholder" \
  "(no question text recorded)" "$(cat "$tmp_dir/body.md")"

# (c) agent-ops#1525's own genuinely-unexplained case: no Reviewer comment
# stands at all (a human applied the label by hand), so the wording this
# item must not touch stays exactly as it was.
run_case_h FAKE_GH_API_OUT='[]'
assert_contains "no Reviewer comment at all: the original placeholder, unchanged" \
  "(no question text recorded)" "$(cat "$tmp_dir/body.md")"

# (d) The open-issue short-circuit (agent-ops#2620) handing off to the real
# backfill, across two separate invocations — exactly the repeat-round shape
# agent-ops#3268's review found broken. `OPEN_EXISTING` makes `escalation_
# open_existing`'s stub behave like Part D's own (an open issue already
# carries this item's escalation), so `open_question_escalate` takes the
# short-circuit and calls the real `landing_open_question_backfill` instead
# of filing a second issue.
OPEN_ISSUE=$'43\thttps://github.com/Poetic-Poems/agent-ops/issues/43'
RECOVERED_QUESTIONS='[{"question":"Is CODEOWNERS in scope?","why_this_actor_cannot_settle_it":"scope judgement call","comment_url":"https://github.com/x/y/pull/1#issuecomment-1"}]'
placeholder_body='## The question

(no question text recorded)'

body_before="$(cat "$tmp_dir/body.md" 2>/dev/null || true)"
run_case_h OPEN_EXISTING="$OPEN_ISSUE" QUESTIONS_JSON="$RECOVERED_QUESTIONS" \
  FAKE_GH_ISSUE_BODY="$placeholder_body" FAKE_GH_API_OUT='[]'
assert_contains "round 1: the open-issue short-circuit backfills the now-recovered text" \
  "Is CODEOWNERS in scope?" "$(cat "$tmp_dir/comment_log")"
assert_eq "... never files a second issue (the escalation issue's body is untouched)" \
  "$body_before" "$(cat "$tmp_dir/body.md" 2>/dev/null || true)"

round1_comment_log="$(cat "$tmp_dir/comment_log")"
run_case_h OPEN_EXISTING="$OPEN_ISSUE" QUESTIONS_JSON="$RECOVERED_QUESTIONS" \
  FAKE_GH_ISSUE_BODY="$placeholder_body" \
  FAKE_GH_API_OUT='[[{"html_url":"https://github.com/x/y/issues/43#issuecomment-99","body":"<!-- agent-ops:open-question-backfilled -->\nIs CODEOWNERS in scope?"}]]'
assert_eq "round 2, same unchanged placeholder body: the short-circuit finds the standing backfill comment and posts nothing further" \
  "$round1_comment_log" "$(cat "$tmp_dir/comment_log")"

echo

if (( failures > 0 )); then
  echo "$failures assertion(s) failed"
  exit 1
fi
echo "all assertions passed"
