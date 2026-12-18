#!/usr/bin/env bash
#
# test/stage-attempt-usage-limit-block.test.sh — agent-ops#2993: a stage
# refused by the API *before it ran* (`stage_reached_a_head == 0`) for a
# usage/quota limit must not become an ordinary Enabler-only block —
# `handle_stage_failure` (lib/stage-attempt.sh) instead records the parsed
# reset time as a distinct `resume_at` field alongside `kind:
# "usage-limit-expiring"`, which `blocked_items`/`enabler_eligible_items`
# (lib/cycle-state.sh) then read to let the block expire on its own.
#
# This file covers `handle_stage_failure`'s own half: that the marker is
# recorded, with no variable/timestamp content in `detail` (requirement 2.7's
# crash-loop grouping reads that field), and only when the refusal both never
# reached a head and was actually classified a usage limit by
# `detect_and_log_limit_hit`. lib/cycle-state.sh's own eligibility half —
# ineligible before `resume_at`, eligible again after, with no Enabler
# engagement — is covered by test/cycle-state.test.sh's
# "usage-limit-expiring" section.
#
# Run directly: ./test/stage-attempt-usage-limit-block.test.sh — exit 0 iff
# all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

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
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:              %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:                  %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

STAGE_BOUNDARY_GROUP="agent-ops-no-such-group"
export STAGE_BOUNDARY_GROUP
# shellcheck source=lib/stage-run.sh
. "$SCRIPT_DIR/lib/stage-run.sh"
# shellcheck source=lib/stage-attempt.sh
. "$SCRIPT_DIR/lib/stage-attempt.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"

node_name="test-node"
cycle_id="test-cycle"
stage_pr_head_sha_at_start=""
stage_kill_reason=""

# log_attempt_failed — captures its own <detail> and <extra-json> instead of
# discarding them, the one collaborator this file actually exercises.
last_detail_file="$tmp_dir/last-detail"
last_extra_file="$tmp_dir/last-extra"
log_attempt_failed() {
  printf '%s' "$2" > "$last_detail_file"
  printf '%s' "${3:-{\}}" > "$last_extra_file"
}
release_claim() { :; }

# gh — no pull request is ever passed in these cases (an API refusal before
# selection has nothing to comment on), but handle_stage_failure still calls
# it for a wedge-SHA lookup when a pr_url is given; stubbed the same way
# test/stage-attempt-wedge-sha.test.sh does, capturing the comment body.
comment_body_file="$tmp_dir/comment-body"
gh() {
  if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
    return 1
  fi
  if [[ "${1:-}" == "pr" && "${2:-}" == "comment" ]]; then
    rm -f "$comment_body_file"
    local arg prev=""
    for arg in "$@"; do
      [[ "$prev" == "--body" ]] && printf '%s' "$arg" > "$comment_body_file"
      prev="$arg"
    done
    return 0
  fi
  return 1
}

out_file="$tmp_dir/implementer.out"

# --- A usage-limit refusal before the stage ever ran gets the self-expiring --
#     marker, and `detail` carries no part of the reset time ------------------
printf '{"is_error":true,"terminal_reason":"api_error","api_error_status":429,"result":"You'"'"'ve hit your 5-hour limit \xc2\xb7 resets 10:10am (UTC)"}\n' > "$out_file"
: > "$out_file.stderr"
resume_at="2026-11-21T10:10:00Z"
detect_and_log_limit_hit() { limit_hit_resume_at="$resume_at"; return 0; }
pr_url="https://github.com/acme/widgets/pull/42"

handle_stage_failure implementer 1 "$out_file" "$pr_url"

detail="$(cat "$last_detail_file" 2>/dev/null || true)"
extra="$(cat "$last_extra_file" 2>/dev/null || true)"
assert_eq "detail names the refusal, nothing more" \
  "implementer was refused by the API before it could run: api_error_429" "$detail"
assert_not_contains "detail carries no part of the resume_at timestamp" "2026-11-21" "$detail"
assert_eq "the attempt-failed event carries kind: usage-limit-expiring" \
  "usage-limit-expiring" "$(jq -r '.kind // ""' <<<"$extra")"
assert_eq "the attempt-failed event carries the parsed resume_at" \
  "$resume_at" "$(jq -r '.resume_at // ""' <<<"$extra")"
assert_eq "api_refusal_class is still recorded as refused" \
  "refused" "$(jq -r '.api_refusal_class // ""' <<<"$extra")"

comment="$(cat "$comment_body_file" 2>/dev/null || true)"
assert_contains "the PR comment names the reset time" "$resume_at" "$comment"
assert_contains "the PR comment says no Enabler engagement is needed" \
  "with no Enabler engagement needed" "$comment"
assert_not_contains "the PR comment drops the ordinary Enabler-will-re-examine wording" \
  "the pipeline's Enabler will re-examine it" "$comment"

# --- A refusal that is not a usage limit (detect_and_log_limit_hit finds -----
#     nothing) stays an ordinary block, with the ordinary wording -------------
printf '{"is_error":true,"terminal_reason":"invalid_request_error","api_error_status":400,"result":"prompt is malformed"}\n' > "$out_file"
: > "$out_file.stderr"
detect_and_log_limit_hit() { return 1; }

handle_stage_failure implementer 1 "$out_file" "$pr_url"

extra="$(cat "$last_extra_file" 2>/dev/null || true)"
assert_eq "a non-limit refusal carries no kind field" "" "$(jq -r '.kind // ""' <<<"$extra")"
assert_eq "a non-limit refusal carries no resume_at field" "" "$(jq -r '.resume_at // ""' <<<"$extra")"
comment="$(cat "$comment_body_file" 2>/dev/null || true)"
assert_contains "the ordinary comment keeps the Enabler-will-re-examine wording" \
  "the pipeline's Enabler will re-examine it" "$comment"

# --- A limit phrase in a MID-RUN kill (stage_reached_a_head != 0) is ---------
#     untouched by this change — out of scope per #2974 ----------------------
: > "$out_file"
: > "$out_file.stderr"
detect_and_log_limit_hit() { limit_hit_resume_at="2026-11-21T10:10:00Z"; return 0; }
stage_kill_reason="rate-limit"

handle_stage_failure implementer 124 "$out_file" "$pr_url"

extra="$(cat "$last_extra_file" 2>/dev/null || true)"
assert_eq "a mid-run rate-limit kill is never tagged usage-limit-expiring" \
  "" "$(jq -r '.kind // ""' <<<"$extra")"
stage_kill_reason=""

echo
if (( failures == 0 )); then
  echo "All stage-attempt usage-limit-block assertions passed."
  exit 0
else
  echo "$failures stage-attempt usage-limit-block assertion(s) FAILED."
  exit 1
fi
