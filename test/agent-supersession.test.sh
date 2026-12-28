#!/usr/bin/env bash
#
# test/agent-supersession.test.sh — regression test for the atomic checks in
# lib/agent-supersession.sh (issue #2939): a conflicting agent pull request
# superseded by a different, already-merged pull request that closed its own
# tracking issue and already addresses the same files, with nobody mid-review
# on it. Each function is exercised against a dedicated stub `gh`; the
# higher-level composition — how `scripts/gather-merge-conflicts.sh` and
# `lib/void-guard.sh`'s `void_finishing_pr_reason` each sequence these calls
# for their own purpose — is exercised in test/merge-conflicts.test.sh and
# test/void-guard.test.sh respectively.
#
# Run directly:
#
#   ./test/agent-supersession.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=lib/agent-supersession.sh
. "$SCRIPT_DIR/lib/agent-supersession.sh"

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

# --- agent_pr_tracking_issue: the bare-issue-number claim shape alone -------

assert_eq "a bare agent/<n> branch names its issue" \
  "541" "$(agent_pr_tracking_issue "agent/541")"
assert_eq "a branch with trailing text after the number is not recognised" \
  "" "$(agent_pr_tracking_issue "agent/541-fix" 2>/dev/null)"
assert_eq "a branch minted for a non-issue source is not recognised" \
  "" "$(agent_pr_tracking_issue "agent/dependabot-alert-42" 2>/dev/null)"
assert_eq "a review-ref branch is not recognised" \
  "" "$(agent_pr_tracking_issue "agent/review-2026-07-20-R03" 2>/dev/null)"
assert_eq "a Dependabot branch is not recognised" \
  "" "$(agent_pr_tracking_issue "dependabot/npm_and_yarn/eslint-10.8.0" 2>/dev/null)"
assert_eq "a human's own branch is not recognised" \
  "" "$(agent_pr_tracking_issue "feature/a-humans-branch" 2>/dev/null)"
assert_eq "agent_pr_tracking_issue fails (not merely empty) on no match" \
  "1" "$(agent_pr_tracking_issue "main" >/dev/null 2>&1; echo $?)"

# --- the shared stub ---------------------------------------------------------

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

cat >"$tmp_dir/gh" <<'STUB'
#!/usr/bin/env bash
d="$(dirname "$0")"
printf '%s\n' "$*" >> "$d/calls.log"

if [[ "$1 $2" == "api graphql" ]]; then
  query=""
  jqfilter="" prev=""
  for a in "$@"; do
    [[ "$a" == query=* ]] && query="${a#query=}"
    [[ "$prev" == "--jq" ]] && jqfilter="$a"
    prev="$a"
  done
  if [[ "$query" == *closedByPullRequestsReferences* ]]; then
    [[ -f "$d/closing-pr.json" ]] || exit 1
    jq -c "$jqfilter" "$d/closing-pr.json" 2>/dev/null
    exit 0
  fi
  if [[ "$query" == *"reviews(last:100)"* ]]; then
    [[ -f "$d/reviews-response.json" ]] || exit 1
    jq -c "$jqfilter" "$d/reviews-response.json" 2>/dev/null
    exit 0
  fi
  exit 1
fi

if [[ "$2" == */issues/*/comments ]]; then
  [[ -f "$d/comments.json" ]] || exit 1
  cat "$d/comments.json"
  exit 0
fi

if [[ "$2" == */pulls/*/files ]]; then
  n="${2%/files}"; n="${n##*/pulls/}"
  [[ -f "$d/files-$n" ]] || exit 1
  cat "$d/files-$n"
  exit 0
fi

exit 1
STUB
chmod +x "$tmp_dir/gh"

# --- agent_pr_closing_merged_pr ---------------------------------------------
#
# GraphQL's own `closedByPullRequestsReferences` for the tracking issue,
# filtered to the one *merged* entry that is not the pull request being asked
# about — the losing pull request can never be its own supersession.
graphql_closing() {  # <node...> each "number:merged:headRefName"
  local spec num merged ref nodes_file
  nodes_file="$(mktemp)"
  printf '[]\n' > "$nodes_file"
  for spec in "$@"; do
    IFS=':' read -r num merged ref <<<"$spec"
    jq -c --argjson num "$num" --argjson m "$merged" --arg r "$ref" \
      '. + [{number: $num, merged: $m, headRefName: $r}]' "$nodes_file" > "$nodes_file.tmp" \
      && mv "$nodes_file.tmp" "$nodes_file"
  done
  jq -nc --slurpfile nodes "$nodes_file" \
    '{data: {repository: {issue: {closedByPullRequestsReferences: {nodes: $nodes[0]}}}}}' \
    > "$tmp_dir/closing-pr.json"
  rm -f "$nodes_file"
}

graphql_closing "546:false:agent/541" "545:true:agent/544"
assert_eq "the first merged, non-self entry is returned as <num>TAB<branch>" \
  "$(printf '545\tagent/544')" \
  "$(VOID_GUARD_GH="$tmp_dir/gh" agent_pr_closing_merged_pr "o/r" "541" "546" "$tmp_dir/gh")"

graphql_closing "546:true:agent/541"
assert_eq "the pull request being asked about is excluded even when it is itself merged" \
  "" "$(agent_pr_closing_merged_pr "o/r" "541" "546" "$tmp_dir/gh" 2>/dev/null)"
assert_eq "  ... and the call fails rather than printing nothing by accident" \
  "1" "$(agent_pr_closing_merged_pr "o/r" "541" "546" "$tmp_dir/gh" >/dev/null 2>&1; echo $?)"

graphql_closing "545:false:agent/544"
assert_eq "an unmerged closer does not corroborate" \
  "" "$(agent_pr_closing_merged_pr "o/r" "541" "546" "$tmp_dir/gh" 2>/dev/null)"

rm -f "$tmp_dir/closing-pr.json"
assert_eq "an issue with no closing pull request on record corroborates nothing" \
  "" "$(agent_pr_closing_merged_pr "o/r" "541" "546" "$tmp_dir/gh" 2>/dev/null)"

# --- agent_pr_has_human_activity ---------------------------------------------

no_reviews() { jq -nc '{data: {repository: {pullRequest: {author: {login: ""}, reviews: {nodes: []}, reviewRequests: {nodes: []}}}}}' > "$tmp_dir/reviews-response.json"; }
one_human_review() { jq -nc '{data: {repository: {pullRequest: {author: {login: ""}, reviews: {nodes: [{author: {login: "someone", __typename: "User"}, state: "APPROVED", submittedAt: "2026-10-27T00:00:00Z"}]}, reviewRequests: {nodes: []}}}}}' > "$tmp_dir/reviews-response.json"; }
one_bot_review() { jq -nc '{data: {repository: {pullRequest: {author: {login: ""}, reviews: {nodes: [{author: {login: "pullwright-approver[bot]", __typename: "Bot"}, state: "APPROVED", submittedAt: "2026-10-27T00:00:00Z"}]}, reviewRequests: {nodes: []}}}}}' > "$tmp_dir/reviews-response.json"; }

no_reviews
printf '[[]]' > "$tmp_dir/comments.json"
assert_eq "no reviews and no comments: no human activity" \
  "false" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

one_human_review
assert_eq "a human (non-bot) review of any standing counts, even APPROVED" \
  "true" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

one_bot_review
printf '[[]]' > "$tmp_dir/comments.json"
assert_eq "a bot-authored review (the Approver) does not count" \
  "false" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

no_reviews
printf '[[{"body": "looks fine to me"}]]' > "$tmp_dir/comments.json"
assert_eq "a plain human comment counts" \
  "true" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

# shellcheck disable=SC2016  # the backticks are literal Markdown, not command substitution
printf '[[{"body": "**Script** · autonomous pipeline · node `n1`\n\nsome note\n\n<!-- agent-ops:pipeline-comment cycle=c1 actor=script -->"}]]' \
  > "$tmp_dir/comments.json"
assert_eq "the pipeline's own marked comment does not count" \
  "false" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

rm -f "$tmp_dir/comments.json"
assert_eq "an unreadable comments fetch fails safe (true, never false)" \
  "true" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

rm -f "$tmp_dir/reviews-response.json"
printf '[[]]' > "$tmp_dir/comments.json"
assert_eq "an unreadable reviews fetch fails safe too" \
  "true" "$(agent_pr_has_human_activity "o/r" "546" "$tmp_dir/gh")"

# --- agent_pr_files_subset ----------------------------------------------------

printf 'a.txt\nb.txt\n' > "$tmp_dir/files-546"
printf 'a.txt\nb.txt\nc.txt\n' > "$tmp_dir/files-545"
assert_eq "every losing file present in the winning PR's files: addressed" \
  "true" "$(agent_pr_files_subset "o/r" "546" "545" "$tmp_dir/gh")"

printf 'a.txt\nb.txt\nd.txt\n' > "$tmp_dir/files-546"
assert_eq "a losing file the winning PR does not touch: not addressed" \
  "false" "$(agent_pr_files_subset "o/r" "546" "545" "$tmp_dir/gh")"

rm -f "$tmp_dir/files-546"
assert_eq "an unreadable losing-PR diff is never read as addressed" \
  "false" "$(agent_pr_files_subset "o/r" "546" "545" "$tmp_dir/gh")"

printf 'a.txt\n' > "$tmp_dir/files-546"
rm -f "$tmp_dir/files-545"
assert_eq "an unreadable winning-PR diff is never read as addressed" \
  "false" "$(agent_pr_files_subset "o/r" "546" "545" "$tmp_dir/gh")"

if (( failures > 0 )); then
  echo "FAILED: $failures assertion(s)"
  exit 1
fi
echo "All agent-supersession assertions passed."
