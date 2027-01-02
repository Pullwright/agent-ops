#!/usr/bin/env bash
#
# test/approver-restale-sweep.test.sh — regression test for
# `_approver_restale_sweep_repo`, the requirement-46 sweep (agent-ops#682)
# that keeps a fixed pull request from sitting silently behind the Approver's
# own stale `CHANGES_REQUESTED` — the gap PR #621 fell into for 13.5 hours.
#
# `_approver_restale_review`, `_approver_restale_dismiss` and
# `_approver_restale_escalate` are stubbed here — this file is about which of
# them the sweep reaches for and with what arguments, never about what any of
# them does with the call, the same split test/landing-retry-sweep.test.sh
# already draws around `_landing_stage_attempt`. `_approver_restale_sweep_repo`
# is lifted verbatim out of lib/approver.sh, the same technique that file and
# its siblings use, so the assertions are about the shipped code rather than a
# copy of its logic.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/approver-restale-sweep.test.sh
#
# Exit status is 0 iff every assertion passed.
#
# shellcheck disable=SC2016
# This file assembles a harness script whose `$`-expressions must reach the
# assembled file unexpanded; the single-quoted here-doc and `printf` lines
# below are deliberate.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CYCLE="$SCRIPT_DIR/lib/approver.sh"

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

extract() {  # <function name>
  awk -v fn="^$1\\\\(\\\\) \\\\{" '$0 ~ fn { on = 1 } on { print } on && /^\}$/ { exit }' "$CYCLE"
}

sweep_block="$(extract _approver_restale_sweep_repo)"
if [[ -z "$sweep_block" || "$sweep_block" != *"approver_review_stale"* ]]; then
  echo "FAIL - could not extract _approver_restale_sweep_repo from lib/approver.sh — has it moved?" >&2
  exit 1
fi

# --- Timestamps, real ones, computed against the actual clock ------------------
# `_approver_restale_sweep_repo` computes its own escalation cutoff with the
# real `date` command — nothing here fakes "now", so a "recent" fixture and an
# "old" one are built relative to it instead.
recent_at="$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)"
old_at="$(date -u -d '-30 hours' +%Y-%m-%dT%H:%M:%SZ)"
older_at="$(date -u -d '-35 hours' +%Y-%m-%dT%H:%M:%SZ)"
progressed_at="$(date -u -d '-30 minutes' +%Y-%m-%dT%H:%M:%SZ)"
# The unreviewed trigger's own clocks (agent-ops#890): `created_old` is past
# the 2 h default engage bound, `created_recent` inside it; `engaged_old` is
# past the 24 h default escalation bound, `engaged_recent` inside it.
created_old="$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)"
created_recent="$(date -u -d '-10 minutes' +%Y-%m-%dT%H:%M:%SZ)"
engaged_old="$old_at"
engaged_recent="$recent_at"

# --- Assembly -----------------------------------------------------------------

cat >"$tmp_dir/harness.sh" <<'HARNESS'
set -euo pipefail

# shellcheck source=lib/github-limit.sh
source "$SCRIPT_DIR/lib/github-limit.sh"

pr_label="autonomous-agent"
DEFAULTED_CONFIG='{}'
state_repo="acme/widgets"
state_dir="$T/state"
approver_restale_escalate_after_hours="${APPROVER_RESTALE_ESCALATE_AFTER_HOURS:-24}"
approver_unreviewed_engage_after_hours="${APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS:-2}"
mkdir -p "$state_dir"

# The unreviewed trigger's own union-log memory (agent-ops#890): a real file,
# because `approver_unreviewed_prior_engagement` is lifted verbatim below and
# reads one — steered per case through UNION_JSON.
union_log="$T/union.jsonl"
: >"$union_log"
[[ -z "${UNION_JSON:-}" ]] || printf '%s\n' "$UNION_JSON" >"$union_log"

log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/events"; }

merge_autonomy_effective_level() { printf '%s' "${LEVEL:-agent-merges-routine}"; }

if [[ "${FORCE_TRUNCATED:-0}" == "1" ]]; then
  github_pr_list_truncated() { return 0; }
fi

gh() {
  if [[ "$1 $2" == "pr list" ]]; then
    printf '%s' "$PR_LIST_JSON"
    return 0
  fi
  if [[ "$1" == "api" ]]; then
    local path="$2" number var
    number="$(sed -E 's#.*/pulls/([0-9]+)/reviews#\1#' <<<"$path")"
    var="REVIEWS_$number"
    [[ -n "${!var:-}" ]] || { printf '[]' | jq -c '.[]?'; return 0; }
    printf '%s' "${!var}" | jq -c '.[]?'
    return 0
  fi
  return 1
}

landing_approver_standing_review_at() {
  local number="$2" svar avar cvar
  svar="STANDING_STATE_$number"; avar="STANDING_AT_$number"; cvar="STANDING_COMMIT_$number"
  [[ "${!svar:-}" != "RC1" ]] || return 1
  printf '%s\t%s\t%s' "${!svar:-}" "${!avar:-}" "${!cvar:-}"
}

approver_review_stale() {
  local state="${1:-}" commit="${2:-}" head="${3:-}"
  [[ "$state" == "CHANGES_REQUESTED" && -n "$commit" && -n "$head" && "$commit" != "$head" ]]
}

approver_newest_commit_authored_at() {
  local url="${1:-}" number var
  number="${url##*/}"
  var="NEWEST_$number"
  [[ -n "${!var:-}" ]] || return 1
  printf '%s' "${!var}"
}

# Requirement 46a (agent-ops#1806): stubbed as a recorder, steered per pull
# request via DIFF_UNCHANGED_<number> — "1" reports the diff unchanged (the
# rebase-only shape a conflict-resolution commit can still produce), unset or
# anything else reports it changed (genuine progress, the pre-#1806 default
# every other case in this file already exercises).
_approver_restale_diff_unchanged() {
  printf 'slug=%s\tnumber=%s\tbase=%s\told_commit=%s\tbranch=%s\n' "$1" "$2" "$3" "$4" "$5" >>"$T/diff-unchanged-calls"
  local var
  var="DIFF_UNCHANGED_$2"
  [[ "${!var:-}" == "1" ]]
}

_approver_restale_review() {
  printf 'slug=%s\tpr_url=%s\tnumber=%s\tbranch=%s\tcomplexity=%s\ttitle=%s\tmode=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$6" "${7:-restale}" >>"$T/review-calls"
  local num="$3" var
  var="REVIEW_ACTION_$num"
  # The real function's own contract: the outcome comes back in a global, not
  # on stdout — see its header, and the second harness at the foot of this
  # file, which pins that the shipped one really does set it.
  _approver_restale_review_result="${!var:-unavailable}"
}

_approver_sweep_claimed_pr_numbers() {
  printf '.' >>"$T/claimed-pr-calls"
  printf '%s' "${CLAIMED_PRS:-[]}"
}

_approver_unreviewed_escalate() {
  printf 'slug=%s\tpr_url=%s\tnumber=%s\titem_ref=%s\tfirst_engaged_at=%s\n' \
    "$1" "$2" "$3" "$4" "$5" >>"$T/unreviewed-escalate-calls"
}

_approver_restale_dismiss() {
  printf 'slug=%s\tpr_url=%s\treview_id=%s\treason=%s\n' "$1" "$2" "$3" "$4" >>"$T/dismiss-calls"
  return 0
}

_approver_restale_escalate() {
  # `cause` (agent-ops#988) decides which of the two bounded branches the
  # escalation issue's own "why" describes, so which one the sweep passes is
  # this harness's business exactly as the item ref already is.
  printf 'slug=%s\tpr_url=%s\tnumber=%s\titem_ref=%s\treview_at=%s\tcause=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "${6:-rebase-only}" >>"$T/escalate-calls"
}

HARNESS

prior_block="$(extract approver_unreviewed_prior_engagement)"
if [[ -z "$prior_block" || "$prior_block" != *"approver-unreviewed-engaged"* ]]; then
  echo "FAIL - could not extract approver_unreviewed_prior_engagement from lib/approver.sh — has it moved?" >&2
  exit 1
fi

# Issue #3138 rule 1: the escalation clock's own verdict-gated anchor,
# lifted verbatim for the same reason the reduction above is — the sweep
# body now calls it ahead of the escalate-cutoff check.
verdict_prior_block="$(extract approver_unreviewed_verdict_prior_engagement)"
if [[ -z "$verdict_prior_block" || "$verdict_prior_block" != *"approver-unreviewed-engaged"* ]]; then
  echo "FAIL - could not extract approver_unreviewed_verdict_prior_engagement from lib/approver.sh — has it moved?" >&2
  exit 1
fi

unposted_prior_block="$(extract approver_restale_unposted_prior_engagement)"
if [[ -z "$unposted_prior_block" || "$unposted_prior_block" != *"approver-restale-unposted-engaged"* ]]; then
  echo "FAIL - could not extract approver_restale_unposted_prior_engagement from lib/approver.sh — has it moved?" >&2
  exit 1
fi

# Agent-ops#3019 acceptance criterion 2: the sweep's own standdown-backoff
# memory, lifted verbatim for the same reason the two reductions above are —
# the sweep body now calls it directly, ahead of each `_approver_restale_
# review` call site.
standdown_block="$(extract approver_restale_standdown_resume_at)"
if [[ -z "$standdown_block" || "$standdown_block" != *"approver-restale-unavailable"* ]]; then
  echo "FAIL - could not extract approver_restale_standdown_resume_at from lib/approver.sh — has it moved?" >&2
  exit 1
fi

{
  # The union-log reductions are lifted verbatim too — both bounds are only
  # as good as their own reduction, so each runs against a real fixture file
  # rather than a stub.
  printf '%s\n' "$prior_block"
  printf '%s\n' "$verdict_prior_block"
  printf '%s\n' "$unposted_prior_block"
  printf '%s\n' "$standdown_block"
  printf '%s\n' "$sweep_block"
  printf '_approver_restale_sweep_repo "acme/widgets" "pullwright-approver[bot]"\n'
} >>"$tmp_dir/harness.sh"

# --- Fixtures -----------------------------------------------------------------

pr_row() {  # number url branch head draft reviewDecision title complexity_label [createdAt]
  jq -nc --argjson n "$1" --arg u "$2" --arg b "$3" --arg h "$4" --argjson d "$5" \
    --arg rd "$6" --arg t "$7" --arg c "$8" --arg ca "${9:-}" \
    '{number: $n, url: $u, headRefName: $b, headRefOid: $h, baseRefName: "main", isDraft: $d,
      reviewDecision: $rd, title: $t, labels: (if $c == "" then [] else [{name: $c}] end)}
     + (if $ca == "" then {} else {createdAt: $ca} end)'
}

review_row() {  # id login at
  jq -nc --argjson id "$1" --arg l "$2" --arg a "$3" '{id: $id, login: $l, at: $a}'
}

run_case() {  # PR_LIST_JSON=... plus any stub-steering env
  : >"$tmp_dir/events"; : >"$tmp_dir/review-calls"; : >"$tmp_dir/dismiss-calls"; : >"$tmp_dir/escalate-calls"
  : >"$tmp_dir/unreviewed-escalate-calls"; : >"$tmp_dir/claimed-pr-calls"; : >"$tmp_dir/diff-unchanged-calls"
  env -i PATH="$PATH" HOME="$HOME" \
    T="$tmp_dir" SCRIPT_DIR="$SCRIPT_DIR" \
    LEVEL="agent-merges-routine" \
    "$@" \
    bash "$tmp_dir/harness.sh" >"$tmp_dir/stdout" 2>"$tmp_dir/stderr"
  printf '%s' "$?"
}

review_calls() { cat "$tmp_dir/review-calls" 2>/dev/null || true; }
diff_unchanged_calls() { cat "$tmp_dir/diff-unchanged-calls" 2>/dev/null || true; }
dismiss_calls() { cat "$tmp_dir/dismiss-calls" 2>/dev/null || true; }
escalate_calls() { cat "$tmp_dir/escalate-calls" 2>/dev/null || true; }
unreviewed_escalate_calls() { cat "$tmp_dir/unreviewed-escalate-calls" 2>/dev/null || true; }
events() { cat "$tmp_dir/events" 2>/dev/null || true; }
count() { [[ -s "$1" ]] && wc -l <"$1" | tr -d ' ' || printf '0'; }
claimed_pr_call_count() { [[ -s "$tmp_dir/claimed-pr-calls" ]] && wc -c <"$tmp_dir/claimed-pr-calls" | tr -d ' ' || printf '0'; }

# --- The happy path: a stale, progressed review reaches a real re-review -----

stale_progressed_list="$(jq -sc '.' <(
  pr_row 7 "https://github.com/acme/widgets/pull/7" "agent/td-7" "newsha7" false "CHANGES_REQUESTED" "fix: thing" "complexity:medium"
))"

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" \
  REVIEW_ACTION_7="posted")"
assert_eq "a well-formed sweep returns 0" "0" "$rc"
assert_eq "a stale, progressed review reaches _approver_restale_review exactly once" \
  "1" "$(count "$tmp_dir/review-calls")"
assert_contains "  ... with its own slug" "slug=acme/widgets" "$(review_calls)"
assert_contains "  ... its own pull request url" "pr_url=https://github.com/acme/widgets/pull/7" "$(review_calls)"
assert_contains "  ... its own branch" "branch=agent/td-7" "$(review_calls)"
assert_contains "  ... the complexity read off its own label" "complexity=medium" "$(review_calls)"
assert_eq "a review that posts never falls back to dismissal" "0" "$(count "$tmp_dir/dismiss-calls")"
assert_eq "  ... nor to escalation" "0" "$(count "$tmp_dir/escalate-calls")"

# --- A re-review that could not be attempted falls back to dismissal ----------

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" \
  REVIEW_ACTION_7="unavailable")"
assert_eq "an unavailable re-review falls back to dismissal" "1" "$(count "$tmp_dir/dismiss-calls")"
assert_contains "  ... naming the review id resolved from the reviews list" "review_id=555" "$(dismiss_calls)"
assert_eq "  ... and never escalates on the same pass" "0" "$(count "$tmp_dir/escalate-calls")"

# --- agent-ops#3019 acceptance criterion 2: a live rate-limit standdown
#     blocks a fresh engagement, rather than retrying into it on the sweep's
#     ordinary cadence ------------------------------------------------------

killed_standdown_future="$(jq -nc --arg ts "$recent_at" --arg r "acme/widgets" --argjson n 7 \
  --arg resume "$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)" \
  '{ts: $ts, event: "approver-restale-unavailable", repo: $r, number: $n,
    result: "unavailable-killed", kill_reason: "rate-limit", resume_at: $resume}')"
rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$killed_standdown_future" REVIEW_ACTION_7="posted")"
assert_eq "a standdown still in force skips the engagement entirely" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... never dismissal either — the standdown, not an exhausted re-review, is why nothing happened" \
  "0" "$(count "$tmp_dir/dismiss-calls")"
assert_eq "  ... nor escalation" "0" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... and the skip itself is logged, naming the resume_at it is honouring" \
  "standing down until" "$(events)"

killed_standdown_past="$(jq -nc --arg ts "$recent_at" --arg r "acme/widgets" --argjson n 7 \
  --arg resume "$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%SZ)" \
  '{ts: $ts, event: "approver-restale-unavailable", repo: $r, number: $n,
    result: "unavailable-killed", kill_reason: "rate-limit", resume_at: $resume}')"
rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$killed_standdown_past" REVIEW_ACTION_7="posted")"
assert_eq "a standdown whose own resume_at has already passed no longer blocks engagement" \
  "1" "$(count "$tmp_dir/review-calls")"

# agent-ops#3055 review: the union log is fleet-wide across every repo this
# installation sweeps, and PR numbers collide across them — a standdown
# recorded against a different repo's pull request #7 must never suppress
# this repo's own #7.
killed_standdown_other_repo="$(jq -nc --arg ts "$recent_at" --arg r "other/repo" --argjson n 7 \
  --arg resume "$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)" \
  '{ts: $ts, event: "approver-restale-unavailable", repo: $r, number: $n,
    result: "unavailable-killed", kill_reason: "rate-limit", resume_at: $resume}')"
rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$killed_standdown_other_repo" REVIEW_ACTION_7="posted")"
assert_eq "a standdown recorded for a same-numbered pull request in a different repo does not suppress this one" \
  "1" "$(count "$tmp_dir/review-calls")"

# --- agent-ops#988: a re-review that reaches a verdict but posts nothing to
#     GitHub (an adjudication escalate) is neither dismissed nor re-engaged
#     every cycle — bounded the same way the rebase-only branch below is ----

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" \
  REVIEW_ACTION_7="unposted")"
assert_eq "an unposted re-review is neither dismissed..." "0" "$(count "$tmp_dir/dismiss-calls")"
assert_eq "  ... nor escalated on the first such engagement" "0" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... and the engagement is recorded for the union log" \
  "approver-restale-unposted-engaged" "$(events)"
assert_contains "  ... naming the standing review's own id" '"review_id":555' "$(events)"

unposted_prior_recent="$(jq -nc --arg ts "$recent_at" --argjson id 555 \
  '{ts: $ts, event: "approver-restale-unposted-engaged", review_id: $id}')"
rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$unposted_prior_recent")"
assert_eq "a prior unposted engagement still inside the threshold reaches no fresh re-review" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... nor dismissal" "0" "$(count "$tmp_dir/dismiss-calls")"
assert_eq "  ... nor escalation" "0" "$(count "$tmp_dir/escalate-calls")"

unposted_prior_old="$(jq -nc --arg ts "$old_at" --argjson id 555 \
  '{ts: $ts, event: "approver-restale-unposted-engaged", review_id: $id}')"
rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$unposted_prior_old")"
assert_eq "a prior unposted engagement past the threshold escalates instead" \
  "1" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... naming the same review-scoped item ref the no-progress branch uses" \
  "item_ref=pr-7-approver-restale-555" "$(escalate_calls)"
assert_contains "  ... and the standing review's own submitted_at" "review_at=$recent_at" "$(escalate_calls)"
assert_contains "  ... under its own cause, so the issue does not claim every push was a rebase" \
  "cause=unposted" "$(escalate_calls)"
assert_eq "  ... never a fresh re-review" "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... never a dismissal" "0" "$(count "$tmp_dir/dismiss-calls")"

unposted_prior_other_review="$(jq -nc --arg ts "$old_at" --argjson id 999 \
  '{ts: $ts, event: "approver-restale-unposted-engaged", review_id: $id}')"
rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$unposted_prior_other_review" REVIEW_ACTION_7="posted")"
assert_eq "an unposted engagement recorded against a different review id neither blocks nor escalates this one" \
  "1" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and does not escalate" "0" "$(count "$tmp_dir/escalate-calls")"

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" UNION_JSON="$unposted_prior_old" APPROVER_RESTALE_ESCALATE_AFTER_HOURS="2h")"
assert_eq "a schema-illegal escalate threshold at the unposted-bound check also fails safe: no escalation" \
  "0" "$(count "$tmp_dir/escalate-calls")"
assert_eq "  ... and never falls through to a fresh re-review either" "0" "$(count "$tmp_dir/review-calls")"
assert_contains "  ... and logs its own warning naming the config key" \
  '"key":"approver_restale_escalate_after_hours"' "$(events)"
assert_contains "  ... and the raw value that failed to produce a cutoff" \
  '"value":"2h"' "$(events)"

# --- A stale but rebase-only review (no commit authored since) is left alone
#     under the escalation threshold, and escalated once past it -------------

rebase_only_list="$(jq -sc '.' <(
  pr_row 8 "https://github.com/acme/widgets/pull/8" "agent/td-8" "newsha8" false "CHANGES_REQUESTED" "fix: other thing" "complexity:low"
))"

rc="$(run_case PR_LIST_JSON="$rebase_only_list" \
  STANDING_STATE_8="CHANGES_REQUESTED" STANDING_AT_8="$recent_at" STANDING_COMMIT_8="oldsha8" \
  REVIEWS_8="[$(review_row 556 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_8="$old_at")"
assert_eq "no commit authored since the review means no re-review is attempted" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and, under the threshold, no escalation either" "0" "$(count "$tmp_dir/escalate-calls")"
assert_eq "  ... and no dismissal — nothing has actually changed to judge" "0" "$(count "$tmp_dir/dismiss-calls")"

rc="$(run_case PR_LIST_JSON="$rebase_only_list" \
  STANDING_STATE_8="CHANGES_REQUESTED" STANDING_AT_8="$old_at" STANDING_COMMIT_8="oldsha8" \
  REVIEWS_8="[$(review_row 556 "pullwright-approver[bot]" "$old_at")]" \
  NEWEST_8="$older_at")"
assert_eq "a rebase-only review past the threshold escalates" "1" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... naming a review-scoped item ref" "item_ref=pr-8-approver-restale-556" "$(escalate_calls)"
assert_contains "  ... and the review's own submitted_at" "review_at=$old_at" "$(escalate_calls)"
assert_contains "  ... under the rebase-only cause, not the unposted one" \
  "cause=rebase-only" "$(escalate_calls)"
assert_eq "  ... never a re-review" "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... never a dismissal" "0" "$(count "$tmp_dir/dismiss-calls")"

rc="$(run_case PR_LIST_JSON="$rebase_only_list" \
  STANDING_STATE_8="CHANGES_REQUESTED" STANDING_AT_8="$old_at" STANDING_COMMIT_8="oldsha8" \
  REVIEWS_8="[$(review_row 556 "pullwright-approver[bot]" "$old_at")]" \
  NEWEST_8="$older_at" APPROVER_RESTALE_ESCALATE_AFTER_HOURS="1000")"
assert_eq "a configured-longer threshold holds the same review back from escalation" \
  "0" "$(count "$tmp_dir/escalate-calls")"

# --- issue #1353: a fractional hours value must not silently disable the
#     cutoff (GNU date's relative parser rejects "1.5 hours ago" outright,
#     which used to leave $cutoff empty and the whole branch a silent no-op)

rc="$(run_case PR_LIST_JSON="$rebase_only_list" \
  STANDING_STATE_8="CHANGES_REQUESTED" STANDING_AT_8="$old_at" STANDING_COMMIT_8="oldsha8" \
  REVIEWS_8="[$(review_row 556 "pullwright-approver[bot]" "$old_at")]" \
  NEWEST_8="$older_at" APPROVER_RESTALE_ESCALATE_AFTER_HOURS="1.5")"
assert_eq "a fractional escalation threshold (1.5h) still escalates a review 30h stale" \
  "1" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... naming the same review-scoped item ref as the integer-hours case" \
  "item_ref=pr-8-approver-restale-556" "$(escalate_calls)"

# --- Requirement 46a (agent-ops#1806): a newer authored commit is not
#     genuine progress when its diff is unchanged — a merge-conflicts
#     resolution that reproduces the pre-conflict diff on the moved base
#     takes the same no-progress path a bare rebase already does, rather
#     than spending a real re-review on content nobody actually changed. ----

diff_unchanged_list="$(jq -sc '.' <(
  pr_row 9 "https://github.com/acme/widgets/pull/9" "agent/td-9" "newsha9" false "CHANGES_REQUESTED" "fix: conflict resolution" "complexity:low"
))"

rc="$(run_case PR_LIST_JSON="$diff_unchanged_list" \
  STANDING_STATE_9="CHANGES_REQUESTED" STANDING_AT_9="$recent_at" STANDING_COMMIT_9="oldsha9" \
  REVIEWS_9="[$(review_row 557 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_9="$progressed_at" DIFF_UNCHANGED_9="1")"
assert_eq "a newer authored commit whose diff is unchanged reaches no re-review" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and, under the threshold, no escalation either" "0" "$(count "$tmp_dir/escalate-calls")"
assert_eq "  ... and no dismissal — nothing has actually changed to judge" "0" "$(count "$tmp_dir/dismiss-calls")"
assert_contains "  ... having actually asked whether the diff changed, naming this pull request's own base" \
  "base=main" "$(diff_unchanged_calls)"
assert_contains "  ... and the standing review's own pinned commit" \
  "old_commit=oldsha9" "$(diff_unchanged_calls)"

rc="$(run_case PR_LIST_JSON="$diff_unchanged_list" \
  STANDING_STATE_9="CHANGES_REQUESTED" STANDING_AT_9="$old_at" STANDING_COMMIT_9="oldsha9" \
  REVIEWS_9="[$(review_row 557 "pullwright-approver[bot]" "$old_at")]" \
  NEWEST_9="$older_at" DIFF_UNCHANGED_9="1")"
assert_eq "…and past the escalation threshold it escalates exactly like a bare rebase" \
  "1" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... under the rebase-only cause" "cause=rebase-only" "$(escalate_calls)"
assert_eq "  ... never a re-review" "0" "$(count "$tmp_dir/review-calls")"

# The control: the identical setup, but the diff genuinely changed — this
# must still reach a real re-review, exactly as every case above #1806 did,
# so the new gate narrows nothing it should not.
rc="$(run_case PR_LIST_JSON="$diff_unchanged_list" \
  STANDING_STATE_9="CHANGES_REQUESTED" STANDING_AT_9="$recent_at" STANDING_COMMIT_9="oldsha9" \
  REVIEWS_9="[$(review_row 557 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_9="$progressed_at" REVIEW_ACTION_9="posted")"
assert_eq "a newer authored commit whose diff genuinely changed still reaches a real re-review" \
  "1" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... never escalated" "0" "$(count "$tmp_dir/escalate-calls")"
assert_eq "  ... never dismissed" "0" "$(count "$tmp_dir/dismiss-calls")"

# --- Non-stale and non-candidate pull requests are skipped up front -----------

fresh_list="$(jq -sc '.' <(
  pr_row 20 "https://github.com/acme/widgets/pull/20" "agent/td-20" "samesha" false "CHANGES_REQUESTED" "x" "complexity:low"
  pr_row 21 "https://github.com/acme/widgets/pull/21" "agent/td-21" "sha21" true "CHANGES_REQUESTED" "x" "complexity:low"
  pr_row 22 "https://github.com/acme/widgets/pull/22" "agent/td-22" "sha22" false "APPROVED" "x" "complexity:low"
  pr_row 23 "https://github.com/acme/widgets/pull/23" "agent/td-23" "" false "CHANGES_REQUESTED" "x" "complexity:low"
))"

rc="$(run_case PR_LIST_JSON="$fresh_list" \
  STANDING_STATE_20="CHANGES_REQUESTED" STANDING_AT_20="$recent_at" STANDING_COMMIT_20="samesha" \
  STANDING_STATE_21="CHANGES_REQUESTED" STANDING_AT_21="$recent_at" STANDING_COMMIT_21="oldsha21" \
  REVIEWS_21="[$(review_row 1 "pullwright-approver[bot]" "$recent_at")]" NEWEST_21="$progressed_at" \
  STANDING_STATE_22="APPROVED" STANDING_AT_22="$recent_at" STANDING_COMMIT_22="sha22" \
  STANDING_STATE_23="CHANGES_REQUESTED" STANDING_AT_23="$recent_at" STANDING_COMMIT_23="oldsha23")"
assert_eq "a review whose commit still matches head (#20) is not stale, never offered" \
  "" "$(grep 'pull/20' <(review_calls) <(dismiss_calls) || true)"
assert_eq "a draft pull request (#21) is skipped before any staleness read" \
  "" "$(grep 'pull/21' <(review_calls) <(dismiss_calls) <(escalate_calls) || true)"
assert_eq "a currently-approved pull request (#22) is not a CHANGES_REQUESTED candidate at all" \
  "" "$(grep 'pull/22' <(review_calls) <(dismiss_calls) <(escalate_calls) || true)"
assert_eq "a pull request with no readable head sha (#23) is skipped" \
  "" "$(grep 'pull/23' <(review_calls) <(dismiss_calls) <(escalate_calls) || true)"

# --- issue #987: a pull request under a live fleet claim is a peer's, ---------
#     never touched by the stale trigger either

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" REVIEW_ACTION_7="posted" CLAIMED_PRS='[7]')"
assert_eq "a claimed pull request never reaches _approver_restale_review" "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... nor dismissal" "0" "$(count "$tmp_dir/dismiss-calls")"
assert_eq "  ... nor escalation" "0" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... and the skip is logged, visibly (unlike the other skip causes above)" \
  "approver-restale-sweep-skipped-claimed" "$(events)"
assert_contains "  ... naming the claimed pull request" "pull/7" "$(events)"

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" REVIEW_ACTION_7="posted" CLAIMED_PRS='[999]')"
assert_eq "…while a candidate whose number the claim listing does not name is still offered" \
  "1" "$(count "$tmp_dir/review-calls")"

# --- issue #987: the claim listing is fetched once per pass, never once per
#     trigger — a repository with a candidate in both the stale and the
#     unreviewed trigger still asks the registry only once.

combined_list="$(jq -sc '.' <(
  pr_row 7 "https://github.com/acme/widgets/pull/7" "agent/td-7" "newsha7" false "CHANGES_REQUESTED" "fix: thing" "complexity:medium"
  pr_row 30 "https://github.com/acme/widgets/pull/30" "agent/890-30" "sha30" false "REVIEW_REQUIRED" "fix: stranded" "complexity:low" "$created_old"
))"
rc="$(run_case PR_LIST_JSON="$combined_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" REVIEW_ACTION_7="posted" REVIEW_ACTION_30="posted")"
assert_eq "both triggers reach their own candidate in the one pass" \
  "2" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... yet the claim listing was fetched exactly once for the whole pass" \
  "1" "$(claimed_pr_call_count)"

# --- The standing-review read itself ------------------------------------------

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="RC1" STANDING_AT_7="" STANDING_COMMIT_7="")"
assert_eq "an unreadable standing-review read is skipped, never guessed at" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and nothing is logged for it (ordinary in-flight work, not a stall)" "" "$(events)"

# --- The review id resolved must match this login and this exact timestamp --

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 900 "a-human" "$recent_at"), $(review_row 901 "pullwright-approver[bot]" "$old_at")]" \
  NEWEST_7="$progressed_at")"
assert_eq "no review by this login at this exact timestamp means no id resolves, so nothing runs" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... nor dismissal" "0" "$(count "$tmp_dir/dismiss-calls")"

# --- Level pre-check: nothing runs at merge_autonomy: human --------------------
# The Approver itself never engages at `human` (run_approver_stage's own
# `[[ "$level" != "human" ]] || return 0`) — every level above it is fair game
# for this sweep, so `human` is the one level worth pinning here.

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" LEVEL="human")"
assert_eq "at human nothing is offered" "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... returning 0" "0" "$rc"

# --- The truncated-listing warning ---------------------------------------------

rc="$(run_case PR_LIST_JSON="$stale_progressed_list" \
  STANDING_STATE_7="CHANGES_REQUESTED" STANDING_AT_7="$recent_at" STANDING_COMMIT_7="oldsha7" \
  REVIEWS_7="[$(review_row 555 "pullwright-approver[bot]" "$recent_at")]" \
  NEWEST_7="$progressed_at" FORCE_TRUNCATED="1")"
assert_contains "a truncated pull-request listing logs a warning naming the repo" \
  "acme/widgets" "$(events)"
assert_contains "  ... and says a stale review beyond it is not swept this cycle" \
  "not swept this cycle" "$(events)"

# --- The unreviewed trigger (requirement 46, agent-ops#890) -------------------
# The constructed case #890's acceptance criterion 6 asks for: handed off
# (ready, non-draft, `pr_label`), green, zero Approver reviews, past the
# engage bound.

unreviewed_list="$(jq -sc '.' <(
  pr_row 30 "https://github.com/acme/widgets/pull/30" "agent/890-30" "sha30" false "REVIEW_REQUIRED" "fix: stranded" "complexity:low" "$created_old"
))"

rc="$(run_case PR_LIST_JSON="$unreviewed_list" REVIEW_ACTION_30="posted")"
assert_eq "a ready, unreviewed pull request past the engage bound is engaged exactly once" \
  "1" "$(count "$tmp_dir/review-calls")"
assert_contains "  ... in unreviewed mode" "mode=unreviewed" "$(review_calls)"
assert_contains "  ... with its own url" "pr_url=https://github.com/acme/widgets/pull/30" "$(review_calls)"
assert_contains "  ... and its own complexity" "complexity=low" "$(review_calls)"
assert_contains "the engagement is recorded for the union log" "approver-unreviewed-engaged" "$(events)"
assert_contains "  ... keyed on the exact head" '"head":"sha30"' "$(events)"
assert_contains "  ... carrying the outcome" '"result":"posted"' "$(events)"
assert_eq "  ... and never escalates on the same pass" "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"

rc="$(run_case PR_LIST_JSON="$(jq -sc '.' <(
  pr_row 31 "https://github.com/acme/widgets/pull/31" "agent/890-31" "sha31" true "REVIEW_REQUIRED" "x" "complexity:low" "$created_old"
))")"
assert_eq "a draft — the Implementer's own claim marker, never handed off — is not engaged" \
  "0" "$(count "$tmp_dir/review-calls")"

rc="$(run_case PR_LIST_JSON="$(jq -sc '.' <(
  pr_row 32 "https://github.com/acme/widgets/pull/32" "agent/890-32" "sha32" false "REVIEW_REQUIRED" "x" "complexity:low" "$created_recent"
))")"
assert_eq "a ready pull request inside the engage bound is ordinary in-flight work, not engaged" \
  "0" "$(count "$tmp_dir/review-calls")"

# --- issue #1353: a fractional engage threshold must not silently disable
#     the whole trigger (a broken cutoff here returns 0 before the loop
#     even starts, so it would otherwise be indistinguishable from "nothing
#     to engage")

rc="$(run_case PR_LIST_JSON="$unreviewed_list" REVIEW_ACTION_30="posted" \
  APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS="2.5")"
assert_eq "a fractional engage threshold (2.5h) still engages a pull request 3h old" \
  "1" "$(count "$tmp_dir/review-calls")"
assert_contains "  ... in unreviewed mode" "mode=unreviewed" "$(review_calls)"

rc="$(run_case PR_LIST_JSON="$unreviewed_list" CLAIMED_PRS='[30]')"
assert_eq "a pull request under a live fleet claim is a peer's, never engaged" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and nothing is logged for it" "" "$(events)"

rc="$(run_case PR_LIST_JSON="$(jq -sc '.' <(
  pr_row 33 "https://github.com/acme/widgets/pull/33" "agent/890-33" "sha33" false "APPROVED" "x" "complexity:low" "$created_old"
))" STANDING_STATE_33="APPROVED" STANDING_AT_33="$recent_at" STANDING_COMMIT_33="sha33")"
assert_eq "a standing APPROVED review means acceptance check 8u's business, not this trigger's" \
  "0" "$(count "$tmp_dir/review-calls")"

rc="$(run_case PR_LIST_JSON="$unreviewed_list" STANDING_STATE_30="RC1")"
assert_eq "an unreadable standing-review read is skipped, never read as unreviewed" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and nothing is logged for it" "" "$(events)"

rc="$(run_case PR_LIST_JSON="$(jq -sc '.' <(
  pr_row 34 "https://github.com/acme/widgets/pull/34" "agent/890-34" "sha34" false "CHANGES_REQUESTED" "x" "complexity:low" "$created_old"
))")"
assert_eq "a CHANGES_REQUESTED pull request belongs to the stale trigger and review-feedback, never this one" \
  "0" "$(count "$tmp_dir/review-calls")"

prior_posted="$(jq -nc --arg ts "$engaged_recent" \
  '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "posted"}')"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_posted")"
assert_eq "a head whose engagement already posted a verdict is never re-engaged" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... nor escalated inside the escalation bound" "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"

# agent-ops#988 split `unposted` out of `posted` for the *stale* trigger's own
# bound. This trigger's bound is "a verdict was reached at all", so both must
# hold it — reading `unposted` as retry-worthy here would re-engage a full
# critical-tier round every cycle, the very thing that issue removed next door.
prior_unposted="$(jq -nc --arg ts "$engaged_recent" \
  '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unposted"}')"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_unposted")"
assert_eq "a head whose engagement reached a verdict it never wrote is never re-engaged either" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... nor escalated inside the escalation bound" "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"

prior_unavailable="$(jq -nc --arg ts "$engaged_recent" \
  '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unavailable"}')"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_unavailable" REVIEW_ACTION_30="posted")"
assert_eq "an engagement that could not even be attempted is retried" \
  "1" "$(count "$tmp_dir/review-calls")"

# --- agent-ops#3019 acceptance criterion 2: the unreviewed trigger honours
#     the same shared standdown memory the restale trigger does -------------
killed_standdown_unreviewed="$(jq -nc --arg ts "$recent_at" --arg r "acme/widgets" --argjson n 30 \
  --arg resume "$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)" \
  '{ts: $ts, event: "approver-restale-unavailable", repo: $r, number: $n, mode: "unreviewed",
    result: "unavailable-killed", kill_reason: "rate-limit", resume_at: $resume}')"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$killed_standdown_unreviewed" REVIEW_ACTION_30="posted")"
assert_eq "a standdown still in force skips the unreviewed trigger's engagement too" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and never escalates on the strength of the skip alone" \
  "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"
assert_contains "  ... logging the skip and the resume_at it is honouring" \
  "standing down until" "$(events)"

prior_stuck="$(jq -nc --arg ts "$engaged_old" \
  '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "posted"}')"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_stuck")"
assert_eq "still no standing review once the first engagement is past the bound escalates" \
  "1" "$(count "$tmp_dir/unreviewed-escalate-calls")"
assert_contains "  ... naming a head-scoped item ref" "item_ref=pr-30-approver-unreviewed-sha30" "$(unreviewed_escalate_calls)"
assert_contains "  ... and the first engagement's own timestamp" "first_engaged_at=$engaged_old" "$(unreviewed_escalate_calls)"
assert_eq "  ... never a fresh engagement" "0" "$(count "$tmp_dir/review-calls")"

# --- Issue #3138 rule 1: an all-transient history never starts the clock,
#     no matter how old the first attempt was — it stays in the retry path
#     instead of escalating every cycle from a pre-outage timestamp
#     (agent-ops#3137/#3034's actual two-week bug). This is the test the
#     issue itself calls for: seed only transient outcomes past the
#     escalation threshold and assert a retry, not an escalation — it fails
#     on `main` before this fix, which escalates on `first_engaged_at`
#     regardless of outcome. ------------------------------------------------
prior_all_unavailable="$(printf '%s\n%s\n' \
  "$(jq -nc --arg ts "$engaged_old" \
     '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unavailable-no-engage"}')" \
  "$(jq -nc --arg ts "$recent_at" \
     '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unavailable-killed"}')")"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_all_unavailable" REVIEW_ACTION_30="posted")"
assert_eq "an all-transient history past the escalation threshold never escalates" \
  "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"
assert_eq "  ... it stays in the retry path instead" \
  "1" "$(count "$tmp_dir/review-calls")"

# Once a verdict-reaching engagement does happen, the clock anchors on *it*
# — not on the still-older first (transient) attempt, and not yet if that
# verdict-reaching engagement is itself still recent.
prior_unavailable_then_recent_unposted="$(printf '%s\n%s\n' \
  "$(jq -nc --arg ts "$engaged_old" \
     '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unavailable-killed"}')" \
  "$(jq -nc --arg ts "$engaged_recent" \
     '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unposted"}')")"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_unavailable_then_recent_unposted")"
assert_eq "a recent verdict after an old transient attempt does not escalate yet" \
  "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"
assert_eq "  ... nor does it retry — the verdict it just reached owns it now" \
  "0" "$(count "$tmp_dir/review-calls")"

# And once that verdict-reaching engagement itself ages past the threshold,
# it escalates — anchored on the verdict's own timestamp, never the earlier
# transient attempt's.
prior_unavailable_then_old_unposted="$(printf '%s\n%s\n' \
  "$(jq -nc --arg ts "$older_at" \
     '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unavailable-killed"}')" \
  "$(jq -nc --arg ts "$engaged_old" \
     '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "sha30", result: "unposted"}')")"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_unavailable_then_old_unposted")"
assert_eq "an old verdict-reaching engagement behind an even older transient one still escalates" \
  "1" "$(count "$tmp_dir/unreviewed-escalate-calls")"
assert_contains "  ... anchored on the verdict's own timestamp" "first_engaged_at=$engaged_old" \
  "$(unreviewed_escalate_calls)"
assert_eq "  ... never the earlier transient attempt's" "no" \
  "$([[ "$(unreviewed_escalate_calls)" == *"first_engaged_at=$older_at"* ]] && printf 'yes' || printf 'no')"

prior_other_head="$(jq -nc --arg ts "$engaged_old" \
  '{ts: $ts, event: "approver-unreviewed-engaged", pr_url: "https://github.com/acme/widgets/pull/30", head: "oldsha30", result: "posted"}')"
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_other_head" REVIEW_ACTION_30="posted")"
assert_eq "a push resets the memory: an engagement at an older head neither blocks nor escalates the new one" \
  "1" "$(count "$tmp_dir/review-calls")"
assert_eq "  ... and does not escalate" "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"

# --- `_approver_restale_review` itself, lifted verbatim -----------------------
# The sweep harness above stubs it out, which is the right split for asking
# *which* helper the sweep reaches for — and is exactly why the function's own
# two hazards need their own harness here. Both are about the context it runs
# in rather than anything it does:
#
#   - It runs from the sweep, which runs before the cycle has selected any work
#     of its own, so `work_order_json`, `impl_status_json` and `rev_status_json`
#     — the globals it saves and restores around `run_approver_stage` — are
#     genuinely unset at that point. Under `set -euo pipefail` (agent-cycle.sh
#     line 6) reading one bare is fatal, and a fatal read here looks exactly
#     like "the re-review could not be attempted", which routes a pull request
#     with a real fix straight into the dismissal fallback instead of the
#     re-review requirement 46 exists to give it. So this harness deliberately
#     defines none of the five.
#   - `run_approver_stage` writes to stdout itself under `--once`
#     (`dump_stage_output`), so the outcome travels in a global rather than in
#     what the function printed. The stub below prints, and the assertion is
#     that the outcome survives it.

cat >"$tmp_dir/review-harness.sh" <<'RHARNESS'
set -euo pipefail

workspace_root="$T/ws"
cycle_id="cyc1"
cycle_dir="$T/cycdir"
mkdir -p "$workspace_root" "$cycle_dir"

assert_in_workspace() { case "$1" in "$workspace_root"/*) return 0 ;; *) exit 1 ;; esac; }
clone_repo() { [[ "${CLONE_FAILS:-0}" == "1" ]] && return 1; mkdir -p "$2"; return 0; }
git() { return 0; }
log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/review-events"; }
limit_cooldown_default_hours=3

approver_stage_verdict=""
approver_stage_posted="false"
run_approver_stage() {
  # Records what the swapped-in globals looked like from inside the call, and
  # writes to stdout exactly as a `--once` run's own `dump_stage_output` does.
  printf 'repo=%s\tclone=%s\two_item=%s\timpl_status=%s\trev_status=%s\n' \
    "$selected_repo" "$clone_dir" \
    "$(jq -r '.item' <<<"$work_order_json")" \
    "$(jq -r '.status' <<<"$impl_status_json")" \
    "$(jq -r '.status' <<<"$rev_status_json")" >>"$T/stage-calls"
  printf 'the whole stage transcript, as --once dumps it\n'
  # `${…-…}`, not `${…:-…}`: an explicitly empty VERDICT is the case being
  # steered — a stage that ran and reached no verdict of its own.
  approver_stage_verdict="${VERDICT-approve}"
  # agent-ops#988: POSTED steers whether the reached verdict actually wrote
  # to GitHub — an adjudication `escalate` reaches a verdict but posts
  # nothing, which is exactly the case `approver_stage_posted` (the real
  # function's own fourth global) exists to distinguish from `posted`.
  approver_stage_posted="${POSTED-true}"
}
RHARNESS
{
  printf '%s\n' "$(extract _approver_restale_review)"
  cat <<'RTAIL'
_approver_restale_review "acme/widgets" "https://github.com/acme/widgets/pull/7" 7 "agent/682" "high" "feat: thing"
printf 'result=%s\n' "$_approver_restale_review_result"
printf 'restored_wo=[%s] restored_impl=[%s] restored_rev=[%s] restored_repo=[%s] restored_clone=[%s]\n' \
  "$work_order_json" "$impl_status_json" "$rev_status_json" "$selected_repo" "$clone_dir"
printf 'clone_left=%s\n' "$([[ -d "$workspace_root/cyc1-restale-7" ]] && printf 'yes' || printf 'no')"
_approver_restale_review "acme/widgets" "https://github.com/acme/widgets/pull/7" 7 "agent/682" "high" "feat: thing" unreviewed
printf 'unreviewed_result=%s\n' "$_approver_restale_review_result"
RTAIL
} >>"$tmp_dir/review-harness.sh"

run_review_case() {
  : >"$tmp_dir/stage-calls"
  env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" "$@" \
    bash "$tmp_dir/review-harness.sh" >"$tmp_dir/review-stdout" 2>"$tmp_dir/review-stderr"
  printf '%s' "$?"
}

rc="$(run_review_case)"
review_out="$(cat "$tmp_dir/review-stdout")"
assert_eq "the function survives the globals it saves being unset — the sweep's own context" "0" "$rc"
assert_eq "  ... with no unbound-variable death on the way" "" "$(cat "$tmp_dir/review-stderr")"
assert_contains "a verdict reached is reported as posted" "result=posted" "$review_out"
assert_contains "  ... even though the stage wrote its own transcript to stdout (--once)" \
  "result=posted" "$review_out"
assert_contains "the stage really was engaged, under the pull request's own repo" \
  "repo=acme/widgets" "$(cat "$tmp_dir/stage-calls")"
assert_contains "  ... its own fresh clone" "clone=$tmp_dir/ws/cyc1-restale-7" "$(cat "$tmp_dir/stage-calls")"
assert_contains "  ... and a synthetic work order naming the pull request" \
  "wo_item=pr-7-approver-restale" "$(cat "$tmp_dir/stage-calls")"
assert_contains "in unreviewed mode the synthetic work order names the unreviewed item instead" \
  "wo_item=pr-7-approver-unreviewed" "$(cat "$tmp_dir/stage-calls")"
assert_contains "  ... and its outcome reports the same way" "unreviewed_result=posted" "$review_out"
assert_contains "  ... a complete Implementer summary" "impl_status=complete" "$(cat "$tmp_dir/stage-calls")"
assert_contains "  ... and a ready Reviewer summary" "rev_status=ready" "$(cat "$tmp_dir/stage-calls")"
assert_contains "the borrowed globals are restored, never left mutated" \
  "restored_wo=[] restored_impl=[] restored_rev=[] restored_repo=[] restored_clone=[]" "$review_out"
assert_contains "the recovery clone is torn down" "clone_left=no" "$review_out"

rc="$(run_review_case VERDICT="")"
assert_contains "a stage that reached no verdict at all, without being killed, is unavailable-no-engage" \
  "result=unavailable-no-engage" "$(cat "$tmp_dir/review-stdout")"

rc="$(run_review_case VERDICT="escalate" POSTED="false")"
assert_contains "a verdict reached but not written to GitHub (e.g. an adjudication escalate) is unposted" \
  "result=unposted" "$(cat "$tmp_dir/review-stdout")"
assert_contains "  ... and reports the same way in unreviewed mode" \
  "unreviewed_result=unposted" "$(cat "$tmp_dir/review-stdout")"

rc="$(run_review_case CLONE_FAILS=1)"
assert_eq "a failed clone is not a failed cycle" "0" "$rc"
assert_contains "  ... it is reported as unavailable-clone, for the dismissal fallback" \
  "result=unavailable-clone" "$(cat "$tmp_dir/review-stdout")"
assert_eq "  ... and the stage is never engaged" "" "$(cat "$tmp_dir/stage-calls")"

# --- agent-ops#3019: a real rate-limit kill, told apart from "never engaged" ---
# The two harnesses above stub `run_approver_stage` outright, which is the
# right split for "does `_approver_restale_review` classify what
# `run_approver_stage` reports back" — but agent-ops#3019 was filed over
# exactly the one case those stubs cannot produce: a real
# `run_model_stage` launch that starts spending the account and is then cut
# off mid-run. This harness's own `run_approver_stage` is the thinnest
# wrapper that still exercises the real mechanism — it calls the real
# `run_model_stage` (lib/stage-run.sh, unmodified) against a stub `claude`
# that refuses with the same `rate_limit_event` shape
# test/stage-watchdog.test.sh's own "rejected" mode uses, and leaves
# `approver_stage_verdict` unset on the way out — exactly what the real
# `run_approver_stage` does once `run_model_stage` returns a non-zero exit
# with no parseable `.out` (see its own `(( rc != 0 )) || [[ -z
# "$status_json" ]]` branch above).
#
# The three identical calls below are #3019's own observed shape — "three
# consecutive kills against the same PR, ten-plus hours apart" — reproduced
# in miniature: calling the same lifted `_approver_restale_review` three
# times running must log three *distinguishable* `approver-restale-
# unavailable` events (this harness's own `log_event` stub appends each to
# "$T/review-events"), never the one undiagnosable `unavailable` the issue's
# own ten hours of identical results were.
mkdir -p "$tmp_dir/kill-bin"
cat >"$tmp_dir/kill-bin/claude" <<'KILLSTUB'
#!/usr/bin/env bash
cat > /dev/null
printf '%s\n' '{"type":"system","subtype":"init","session_id":"s1","apiKeySource":"ANTHROPIC_API_KEY"}'
printf '%s\n' '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":9999999999,"rateLimitType":"five_hour"}}'
sleep 60
KILLSTUB
chmod +x "$tmp_dir/kill-bin/claude"

cat >"$tmp_dir/kill-harness.sh" <<'KHARNESS'
set -euo pipefail

workspace_root="$T/ws"
cycle_id="cyc-kill"
cycle_dir="$T/cycdir-kill"
mkdir -p "$workspace_root" "$cycle_dir"

# shellcheck source=lib/stage-run.sh
. "$SCRIPT_DIR/lib/stage-run.sh"
# shellcheck source=lib/limit-detect.sh
. "$SCRIPT_DIR/lib/limit-detect.sh"

# Read by the signal handler lib/stage-run.sh assumes exists; unused here.
# shellcheck disable=SC2034
stage_pid=""
# shellcheck disable=SC2034
stage_name=""

limit_cooldown_default_hours=3
export ANTHROPIC_API_KEY="sk-ant-test-placeholder"
export CLAUDE_CONFIG_DIR="$T/no-such-claude-config"

assert_in_workspace() { case "$1" in "$workspace_root"/*) return 0 ;; *) exit 1 ;; esac; }
clone_repo() { mkdir -p "$2"; return 0; }
git() { return 0; }
log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/review-events"; }

approver_stage_verdict=""
approver_stage_posted="false"
run_approver_stage() {
  local pr_url="$1" complexity="$2" out="$cycle_dir/approver.out"
  approver_stage_posted="false"
  approver_stage_verdict=""
  run_model_stage approver 30 test-model "irrelevant" "$out" "$clone_dir" 20 || true
  # A killed run never reaches a parseable `.out` — `approver_stage_verdict`
  # stays empty, exactly as the real function leaves it on this path.
}
KHARNESS
{
  printf '%s\n' "$(extract _approver_restale_review)"
  cat <<'KTAIL'
_approver_restale_review "acme/widgets" "https://github.com/acme/widgets/pull/9" 9 "agent/3019" "high" "feat: thing"
printf 'result_1=%s\n' "$_approver_restale_review_result"
_approver_restale_review "acme/widgets" "https://github.com/acme/widgets/pull/9" 9 "agent/3019" "high" "feat: thing"
printf 'result_2=%s\n' "$_approver_restale_review_result"
_approver_restale_review "acme/widgets" "https://github.com/acme/widgets/pull/9" 9 "agent/3019" "high" "feat: thing"
printf 'result_3=%s\n' "$_approver_restale_review_result"
KTAIL
} >>"$tmp_dir/kill-harness.sh"

: >"$tmp_dir/review-events"
env -i PATH="$tmp_dir/kill-bin:$PATH" HOME="$HOME" T="$tmp_dir" SCRIPT_DIR="$SCRIPT_DIR" \
  bash "$tmp_dir/kill-harness.sh" >"$tmp_dir/kill-stdout" 2>"$tmp_dir/kill-stderr"
kill_rc=$?
kill_out="$(cat "$tmp_dir/kill-stdout")"
kill_events="$(cat "$tmp_dir/review-events")"

assert_eq "a real rate-limit kill mid-recovery is still a survived cycle" "0" "$kill_rc"
assert_eq "...with no unbound-variable death on the way" "" "$(cat "$tmp_dir/kill-stderr")"
assert_contains "a model process actually killed for rate-limit is unavailable-killed, not the generic unavailable #3019 observed" \
  "result_1=unavailable-killed" "$kill_out"
assert_contains "  ... every one of three repeated kills reports the same diagnosable value" \
  "result_2=unavailable-killed" "$kill_out"
assert_contains "  ... all three, not just the first" \
  "result_3=unavailable-killed" "$kill_out"
assert_eq "...and each of the three kills logs its own approver-restale-unavailable event (never collapsed into one)" \
  "3" "$(grep -c 'approver-restale-unavailable' <<<"$kill_events" || true)"
assert_contains "each logged event names the kill reason, never leaving it to archaeology" \
  '"kill_reason":"rate-limit"' "$kill_events"
assert_contains "  ... and the provider the kill happened against" \
  '"provider":"anthropic"' "$kill_events"
assert_contains "  ... and the resume_at this kill's own refusal computed, so a future cycle can back off" \
  '"resume_at":"2286-11-20T17:46:39Z"' "$kill_events"

# --- agent-ops#3119 review (issue #3034): a pre-launch usage-credit standdown
#     is "never engaged", not "killed mid-run" --------------------------------
# `run_model_stage`'s own pre-launch refusal while a (model, lane) pair is
# still inside its retry-suppression window (`credit_refusal_should_skip`,
# lib/credit-refusal.sh) sets `stage_kill_reason` to `credits-required-
# standdown` without ever starting the model process — nothing is spent.
# Before this, `_approver_restale_review` excluded only `no-open-lane` from
# its "killed mid-run" classification, so this pre-launch refusal was
# bucketed as `unavailable-killed` exactly like a real kill that did spend
# tokens before being stopped. This harness stubs `run_approver_stage`
# directly (the same split the lightweight harness above draws) rather than
# re-running the real `run_model_stage`/`credit_refusal_should_skip`
# machinery test/credit-refusal.test.sh already covers on its own terms —
# what is under test here is only `_approver_restale_review`'s own
# classification of the kill reason it is handed back.
cat >"$tmp_dir/standdown-harness.sh" <<'SHARNESS'
set -euo pipefail

workspace_root="$T/ws"
cycle_id="cyc-standdown"
cycle_dir="$T/cycdir-standdown"
mkdir -p "$workspace_root" "$cycle_dir"

assert_in_workspace() { case "$1" in "$workspace_root"/*) return 0 ;; *) exit 1 ;; esac; }
clone_repo() { mkdir -p "$2"; return 0; }
git() { return 0; }
log_event() { printf '%s\t%s\n' "$1" "$2" >>"$T/review-events"; }
limit_cooldown_default_hours=3

approver_stage_verdict=""
approver_stage_posted="false"
run_approver_stage() {
  stage_kill_reason="credits-required-standdown"
  approver_stage_verdict=""
}
SHARNESS
{
  printf '%s\n' "$(extract _approver_restale_review)"
  cat <<'STAIL'
_approver_restale_review "acme/widgets" "https://github.com/acme/widgets/pull/11" 11 "agent/3034" "high" "feat: thing"
printf 'result=%s\n' "$_approver_restale_review_result"
STAIL
} >>"$tmp_dir/standdown-harness.sh"

: >"$tmp_dir/review-events"
env -i PATH="$PATH" HOME="$HOME" T="$tmp_dir" \
  bash "$tmp_dir/standdown-harness.sh" >"$tmp_dir/standdown-stdout" 2>"$tmp_dir/standdown-stderr"
standdown_rc=$?
standdown_out="$(cat "$tmp_dir/standdown-stdout")"
standdown_events="$(cat "$tmp_dir/review-events")"

assert_eq "a pre-launch usage-credit standdown survives the sweep's own context" "0" "$standdown_rc"
assert_eq "  ... with no unbound-variable death on the way" "" "$(cat "$tmp_dir/standdown-stderr")"
assert_contains "a standdown that never launched is grouped with 'never engaged', not 'killed mid-run'" \
  "result=unavailable-no-engage" "$standdown_out"
assert_eq "  ... never misclassified as unavailable-killed, which would claim money was spent when nothing was" \
  "0" "$(grep -c 'unavailable-killed' <<<"$standdown_events" || true)"
assert_eq "  ... and the logged event carries no kill_reason — the no-engage branch never adds one" \
  "0" "$(grep -c 'kill_reason' <<<"$standdown_events" || true)"

# --- issue #1366: a schema-illegal cutoff-hours value (reaching jq's `tonumber`
#     and erroring, e.g. "2h") still fails safe at each of the three sweep
#     sites that guard on it, but now logs a warning naming the config key and
#     its raw value instead of vanishing indistinguishably from "nothing to
#     do" ------------------------------------------------------------------

# Site 1: the stale-review escalate check (~line 1535).
rc="$(run_case PR_LIST_JSON="$rebase_only_list" \
  STANDING_STATE_8="CHANGES_REQUESTED" STANDING_AT_8="$old_at" STANDING_COMMIT_8="oldsha8" \
  REVIEWS_8="[$(review_row 556 "pullwright-approver[bot]" "$old_at")]" \
  NEWEST_8="$older_at" APPROVER_RESTALE_ESCALATE_AFTER_HOURS="2h")"
assert_eq "a schema-illegal escalate threshold (\"2h\") still fails safe: no escalation" \
  "0" "$(count "$tmp_dir/escalate-calls")"
assert_contains "  ... but now logs a warning naming the config key" \
  '"key":"approver_restale_escalate_after_hours"' "$(events)"
assert_contains "  ... and the raw value that failed to produce a cutoff" \
  '"value":"2h"' "$(events)"
assert_contains "  ... and the function it fired from" \
  '"fn":"_approver_restale_sweep_repo"' "$(events)"

# Site 2: the whole-repo unreviewed-engage cutoff (~line 1544) — an empty
# cutoff here disables the entire second half of the sweep for this repo.
rc="$(run_case PR_LIST_JSON="$unreviewed_list" REVIEW_ACTION_30="posted" \
  APPROVER_UNREVIEWED_ENGAGE_AFTER_HOURS="2h")"
assert_eq "a schema-illegal engage threshold (\"2h\") still fails safe: no engagement" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_contains "  ... but now logs a warning naming the config key" \
  '"key":"approver_unreviewed_engage_after_hours"' "$(events)"
assert_contains "  ... and the raw value that failed to produce a cutoff" \
  '"value":"2h"' "$(events)"

# Site 3: the per-candidate unreviewed-escalate cutoff (~line 1598), reached
# only once a prior engagement exists — reusing the same fixture the "still no
# standing review once the first engagement is past the bound escalates" case
# above already exercises, with a healthy engage cutoff so the sweep reaches
# this second check at all.
rc="$(run_case PR_LIST_JSON="$unreviewed_list" UNION_JSON="$prior_stuck" \
  APPROVER_RESTALE_ESCALATE_AFTER_HOURS="2h")"
assert_eq "the same illegal value also fails the unreviewed-escalate check safe: no escalation" \
  "0" "$(count "$tmp_dir/unreviewed-escalate-calls")"
assert_eq "  ... and never falls through to a fresh engagement either" \
  "0" "$(count "$tmp_dir/review-calls")"
assert_contains "  ... and logs its own warning naming the config key" \
  '"key":"approver_restale_escalate_after_hours"' "$(events)"
assert_contains "  ... and the raw value that failed to produce a cutoff" \
  '"value":"2h"' "$(events)"

# --- Result -------------------------------------------------------------------

if (( failures )); then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi
echo
echo "all assertions passed"
