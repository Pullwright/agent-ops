#!/usr/bin/env bash
#
# lib/agent-supersession.sh — the agent-PR classification rule shared by
# scripts/gather-merge-conflicts.sh (which reports it on a merge-conflicts
# candidate, exactly as lib/dependabot-bump.sh's rule is for a Dependabot one)
# and lib/void-guard.sh (which re-derives it live to corroborate a
# `pr-<n>-superseded-…` void whose pull request is not Dependabot's own):
# one definition per atomic check, per requirement 34a, so gather time and
# void time can never silently disagree about what "superseded" means for a
# non-Dependabot agent pull request (issue #2939).
#
# A conflicting pull request of ours can lose the race to a sibling raised for
# the same underlying work — two nodes picking up overlapping issues, or a
# refined item that narrows after a parallel attempt already landed — and the
# loser then sits open, approved, conflicting and unwanted, with no
# mechanical route to a close: `pr-<n>-conflict-<head-sha>` (requirement 3g)
# only ever claims the *conflict* resolved, never that the pull request itself
# is moot, and requirement 34k deliberately never closes on that shape
# (TD-PPagop-26080901). This is the agent-authored half of the
# `pr-<n>-superseded-<head-sha>` shape's claim — "the pull request itself is
# moot" — alongside the Dependabot half `lib/dependabot-bump.sh` already
# covers: a different, already-merged pull request closed this one's own
# tracking issue and already touches every file this one still conflicts on,
# and nobody is mid-review on it.
#
# Each check below is deliberately narrow and re-derived fresh every call —
# none of them trust a caller's own prior read, the same discipline
# `dependabot_newer_open_pr` already holds, because a void is only ever
# allowed to close something it just re-confirmed live, never something it
# remembers.
#
# Sourced, never executed: it sets no shell options, because every caller
# already runs under `set -uo pipefail` (or stricter) of its own.

AGENT_SUPERSESSION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# `_handoff_known_reviewers` — every non-bot account that has ever reviewed a
# pull request — is lib/handoff.sh's; sourced here rather than re-derived
# (requirement 34a), so "nobody is mid-review" means the same thing here as
# everywhere else in this codebase that asks it.
# shellcheck source=lib/handoff.sh
. "$AGENT_SUPERSESSION_DIR/lib/handoff.sh"
# `PIPELINE_COMMENT_MARKER_PREFIX` — every pipeline write lands under the same
# GitHub account a human also comments as (lib/pipeline-marker.sh's own
# header), so a PR comment is only ever "human" when it carries no such
# marker.
# shellcheck source=lib/pipeline-marker.sh
. "$AGENT_SUPERSESSION_DIR/lib/pipeline-marker.sh"

# agent_pr_tracking_issue HEAD_REF
# Print the bare issue number a `agent/<n>` branch name claims, and return 0;
# print nothing and return 1 for anything else — a branch minted for a
# non-issue source (`agent/dependabot-alert-42`, `agent/review-2026-07-20-R03`,
# a takeover's own derived ref, a human's own branch this script never sees in
# the first place) names no issue to resolve a closing pull request against,
# so this is deliberately narrower than "starts with agent/": only the
# bare-issue-number claim shape AGENTS.md says an issue and a tech-debt item
# both use is ever checked against an issue at all.
agent_pr_tracking_issue() {
  local head_ref="$1"
  [[ "$head_ref" =~ ^agent/([0-9]+)$ ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

# agent_pr_closing_merged_pr SLUG ISSUE_NUM EXCLUDE_NUM [GH_BIN]
# Print `<number>\t<head-branch>` for the first *merged* pull request GitHub's
# own `closedByPullRequestsReferences` names as having closed ISSUE_NUM, other
# than EXCLUDE_NUM itself (the pull request being asked about can never be its
# own supersession), and return 0. Print nothing and return 1 when none
# exists, the issue carries none at all, or the API will not answer — an
# unreadable answer corroborates nothing, the same "uncorroborated is not
# innocent" reasoning every other live check in this codebase takes.
#
# `closedByPullRequestsReferences(includeClosedPrs:true)` rather than
# `timelineItems(itemTypes:[CLOSED_EVENT]){ closer }`: verified live
# (scripts/tech-debt-close-guard.sh's own header cites agent-ops#1226/#1227)
# that the timeline's own `closer` reads `null` for a squash-merged closing
# pull request GitHub does not always populate it for, while this field
# correctly names it. `includeClosedPrs:true` matters here in the opposite
# direction from that guard's own use of it: a merged pull request is by
# definition no longer `open`, so without it this would never see the very
# pull requests it exists to find.
agent_pr_closing_merged_pr() {
  local slug="$1" issue_num="$2" exclude_num="$3" gh_bin="${4:-${VOID_GUARD_GH:-gh}}"
  [[ "$slug" =~ ^[^/]+/[^/]+$ ]] || return 1
  local owner="${slug%%/*}" repo="${slug#*/}" out result
  # shellcheck disable=SC2016  # GraphQL's own $owner/$repo/$number, not the shell's.
  out="$("$gh_bin" api graphql \
    -f query='query($owner:String!,$repo:String!,$number:Int!){
      repository(owner:$owner,name:$repo){
        issue(number:$number){
          closedByPullRequestsReferences(first:10, includeClosedPrs:true){
            nodes{ number merged headRefName }
          }
        }
      }
    }' \
    -f owner="$owner" -f repo="$repo" -F number="$issue_num" \
    --jq '.data.repository.issue.closedByPullRequestsReferences.nodes // []' \
    2>/dev/null)" || return 1
  jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1 || return 1
  result="$(jq -r --argjson ex "$exclude_num" '
    [.[] | select(.merged == true) | select(.number != $ex)] | first
    | if . == null then empty else "\(.number)\t\(.headRefName // "")" end' \
    <<<"$out" 2>/dev/null)" || return 1
  [[ -n "$result" ]] || return 1
  printf '%s' "$result"
}

# agent_pr_has_human_activity SLUG NUM [GH_BIN]
# Print `true` when a human — never this pipeline itself, which writes under
# the same account (lib/pipeline-marker.sh) — has reviewed or commented on
# pull request NUM; `false` when neither has happened; and `true` (fail safe)
# when either read could not be completed, so an unreadable PR is never read
# as "nobody is watching this" the way an unreadable PR is never read as
# "already resolved" anywhere else in this file.
#
# A review of *any* standing — not only a blocking `CHANGES_REQUESTED`, the
# way `_handoff_blocking_reviewers` reads it — counts: the pull request this
# shape exists to close has already lost its race, so even an `APPROVED`
# review is a human's own attention this system must not act underneath,
# full stop. A PR comment is read the same way `gather-abandoned-drafts.sh`
# already discounts the pipeline's own activity: one that carries
# `PIPELINE_COMMENT_MARKER_PREFIX` is this system's own voice and never
# counts, whatever it says.
agent_pr_has_human_activity() {
  local slug="$1" num="$2" gh_bin="${3:-${VOID_GUARD_GH:-gh}}"
  local reviewers comments_raw status comments_json any_human
  reviewers="$(HANDOFF_GH="$gh_bin" _handoff_known_reviewers "$slug" "$num" 2>/dev/null)"
  status=$?
  if (( status != 0 )); then
    printf 'true'
    return 0
  fi
  if [[ -n "$reviewers" ]]; then
    printf 'true'
    return 0
  fi

  comments_raw="$("$gh_bin" api "repos/$slug/issues/$num/comments" --paginate --slurp 2>/dev/null)"
  status=$?
  if (( status != 0 )); then
    printf 'true'
    return 0
  fi
  comments_json="$(jq -c 'add // []' <<<"$comments_raw" 2>/dev/null)"
  [[ -n "$comments_json" ]] || comments_json='[]'
  any_human="$(jq --arg m "$PIPELINE_COMMENT_MARKER_PREFIX" \
    'any(.[]; ((.body // "") | contains($m)) | not)' <<<"$comments_json" 2>/dev/null)"
  if [[ "$any_human" == "true" ]]; then
    printf 'true'
  else
    printf 'false'
  fi
}

# agent_pr_files_subset SLUG LOSING_NUM WINNING_NUM [GH_BIN]
# Print `true` when every file LOSING_NUM's own diff touches is also among
# the files WINNING_NUM's diff touches — the mechanical reading of "the
# winning pull request already addresses the losing one's remaining diff" —
# and `false` otherwise, including when either file list could not be read
# (an unreadable diff corroborates nothing, so "cannot tell" reads the same
# as "does not hold" here, never as "holds").
agent_pr_files_subset() {
  local slug="$1" losing_num="$2" winning_num="$3" gh_bin="${4:-${VOID_GUARD_GH:-gh}}"
  local losing_files winning_files missing
  losing_files="$("$gh_bin" api "repos/$slug/pulls/$losing_num/files" --paginate --jq '.[].filename' 2>/dev/null)"
  if [[ -z "$losing_files" ]]; then
    printf 'false'
    return 0
  fi
  winning_files="$("$gh_bin" api "repos/$slug/pulls/$winning_num/files" --paginate --jq '.[].filename' 2>/dev/null)"
  if [[ -z "$winning_files" ]]; then
    printf 'false'
    return 0
  fi
  missing="$(comm -23 <(sort -u <<<"$losing_files") <(sort -u <<<"$winning_files"))"
  if [[ -z "$missing" ]]; then
    printf 'true'
  else
    printf 'false'
  fi
}
