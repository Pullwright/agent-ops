#!/usr/bin/env bash
#
# gather-red-heads.sh — pre-fetch a repo's pull requests this system raised
# whose own head checks are red after their last review round was already
# answered (issue #3048).
#
# PR #2924 sat red on a required check for 17 days with nothing noticing: no
# existing source reads this state. `scripts/gather-review-feedback.sh` only
# asks whether a *human's* review round is answered, never whether the
# Implementer's own answering commit then passed CI; `scripts/gather-
# dequeued.sh` is scoped to a merge-group checks failure GitHub's merge queue
# itself reports (a head that never reached the queue at all has nothing for
# it to read); `scripts/gather-merge-conflicts.sh` reads `mergeable`, not
# check state. This script is the missing one: it reads the pull request's
# own required checks directly, the same way a human scanning the PR list
# would.
#
# Given a repo slug, print a JSON array of candidates: open, *non-draft* PRs
# carrying <pr-label> whose head branch is ours (<branch-prefix>), not
# already conflicting against their base, whose current head SHA's required
# checks have all reached a terminal state with at least one reporting a
# failure, whose head is old enough that a just-finished run is not mistaken
# for settled, and which have not already been answered since.
#
# Usage: gather-red-heads.sh <owner/repo> <pr-label> <branch-prefix> [tech-debt-branch-prefix]
#
# Candidate shape:
#   {
#     "source": "red-heads",
#     "ref": "pr-57-redhead-1a2b3c4d5e6f", // scoped to THIS head, same
#                                             // reasoning as gather-dequeued.sh's
#                                             // own refs — a fresh push mints a
#                                             // fresh ref that no old
#                                             // block/void covers
#     "number": 57,
#     "pr_number": 57,
#     "url": "https://github.com/…/pull/57",
#     "pr_url": "https://github.com/…/pull/57",
#     "title": "fix(cache): …",
#     "branch": "agent/td26072001-…",
#     "base": "main",
#     "item": "TD26072001",               // the originating item, if inferable
#     "head_sha": "1a2b3c4d5e6f…",
#     "updated_at": "2026-07-24T03:00:00Z",
#     "body": "…the PR's own description, verbatim…",
#     "red_since": "2026-12-05T01:23:45Z", // latest completedAt among this
#                                             // head's required checks — the
#                                             // moment the current, red state
#                                             // settled
#     "failing_checks": [{"name": "Build and test (linux_amd64)",
#                          "link": "https://github.com/…/actions/runs/123…"}]
#   }
#
# ## The candidate rule
#
# A PR is a candidate iff it is open, **not** a draft, carries <pr-label>,
# its head branch starts with <branch-prefix> — i.e. this system raised it,
# the same "ours" test gather-dequeued.sh/gather-merge-conflicts.sh apply —
# and:
#
#   - `mergeable` does **not** read `CONFLICTING` — that state is requirement
#     3g's own candidate (a rebase is the fix it needs), not this script's,
#     and the two rules must stay partitioned the same way gather-dequeued.sh
#     partitions against it (see "Why this source and merge-conflicts never
#     overlap" below); and
#   - `gh pr checks --required --json name,bucket,link,completedAt` against
#     the pull request's *current* head reports at least one entry and every
#     entry's `bucket` has reached a terminal state — anything but `pending`
#     (`gh`'s own four other buckets — `pass`, `fail`, `skipping`, `cancel` —
#     are all terminal) — **and** at least one entry's `bucket` is `fail` or
#     `cancel`, covering the failed/timed-out/cancelled conclusions this
#     item was filed against. A repository with no required checks at all, or
#     a read `gh` cannot answer, yields no entry at all — the same "unknown
#     decides nothing" direction every other finishing source in this
#     codebase takes, never read as "head is green"; and
#   - the current head commit's own `committer.date` is at least ten minutes
#     old — the settle delay the item's own decision record fixes, so a run
#     that has only just reported is never mistaken for a settled state
#     before GitHub has finished posting every required context; and
#   - **the red state is still unanswered** — no marked `actor=implementer`
#     reply, in a review body or a general comment, is newer than
#     `red_since` (the latest `completedAt` among this head's required
#     checks). See "Why the red state must still be unanswered" below.
#
# ## Why this source and merge-conflicts never overlap
#
# Requiring `mergeable != "CONFLICTING"` is what keeps the two candidate
# rules from ever admitting the same PR head at once: a PR that is both
# red-headed *and* now conflicting against a base that moved further since is
# requirement 3g's candidate (a rebase is the fix it needs), not this one's —
# gather-merge-conflicts.sh's own candidate rule already excludes anything
# not `CONFLICTING`, so the two partition on `mergeable`. Unlike
# gather-dequeued.sh, the transient `UNKNOWN` mergeable reading is accepted
# here rather than excluded: a head whose base just moved and whose
# mergeability GitHub has not yet recomputed can still be genuinely
# red-checked, and nothing about this script's own candidate rule depends on
# knowing which side of `MERGEABLE`/`CONFLICTING` it will resolve to.
#
# ## Why this source and dequeued never overlap
#
# A merge-group checks failure is reported by GitHub's merge queue against a
# pull request whose own head was green — it never reached the queue at all
# otherwise. This script's candidate rule, the current head's own required
# checks, and gather-dequeued.sh's, a live `merge_queue_probe` read, are
# therefore mutually exclusive by construction: a head this script admits has
# at least one failing required check, which disqualifies it from ever
# reaching the queue, and a PR gather-dequeued.sh admits had a green head by
# the time it queued. Kept as two scripts, two source tokens and two ref
# words rather than folded into one (the tactical decision on issue #3048):
# the two conditions differ (a required-check failure that never reached the
# queue, versus a merge-group's own speculative-merge failure after queuing),
# and collapsing them would leave this script's own token, ref shape and
# documented contract describing a merge-queue event that never happened.
#
# ## Why the settle delay is ten minutes
#
# Mirrors gather-dequeued.sh's own treatment of GitHub's transient `UNKNOWN`
# mergeable reading as not yet a fact: a required context can post its
# `completedAt` moments before a sibling context still has not, so a read
# taken immediately after the first terminal bucket appears can see a
# momentarily-consistent-looking rollup that is not actually this head's
# final word. Ten minutes — the tactical decision's own fixed reading of the
# item's "short settle delay" — is comfortably longer than the gap between
# two required contexts on the same commit finishing.
#
# ## Why the red state must still be unanswered
#
# Every sibling finishing source stops yielding a candidate once the pipeline
# has acted, because the condition it keys on clears by itself: a fix push
# changes the head SHA, which mints a *fresh* ref (below) whose own required
# checks start again from `pending` — excluded outright until they resettle.
# So, unlike gather-dequeued.sh's own permanent `RemovedFromMergeQueueEvent`,
# a fix push here does clear the condition for the new head on its own. The
# clause still matters for the state a push does not change: an Implementer
# that replies without resolving the failure (a flaky rerun requested instead
# of a fix, a comment saying "could not reproduce") leaves the *same* head,
# the *same* ref and — once the rerun's own completedAt lands — a *later*
# `red_since` than the reply. Requiring the reply to be newer than
# `red_since`, never the reverse, is what stops that exact replay from
# reading as a fresh red state at the same ref: `handoff_round_answered`
# (requirement 34a's one definition, shared with gather-review-feedback.sh and
# gather-dequeued.sh) answers exactly this, called the same way: the round
# starts at `red_since`, never at the PR's birth, so a later rerun that
# settles red again after an answered one correctly reopens candidacy;
# `REREQUESTS_JSON` is deliberately not passed, for the identical reason
# gather-dequeued.sh's own header gives; and a read this cannot make — an
# unreadable reviews or comments response — yields no candidate at all,
# never `unanswered`.
#
# ## Why the ref is scoped to the head SHA
#
# Same reasoning as gather-dequeued.sh's own `pr-<n>-dequeued-<head-sha>` (see
# that script's header): an item recorded blocked stays blocked until
# something clears it, so a bare `pr-<n>-redhead` that an Implementer once
# failed to resolve would still read blocked after a fresh push changed the
# very state the item names. Scoping to the head SHA means a block recorded
# against one red state does not swallow a later, possibly-resolvable one,
# while a red state re-detected at the *same* head keeps the same ref and
# stays correctly blocked.
#
# Fails safe: always prints a valid JSON array and exits 0. A repo with no
# actionable red heads contributes `[]`; an API that will not answer
# contributes `[]` too (the source simply does not fire this cycle).
#
# Environment: RED_HEADS_GH overrides `gh` (tests stub it).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The marker before handoff: `handoff_answer_events` reads
# `PIPELINE_COMMENT_MARKER_PREFIX` from this file, the same order
# gather-dequeued.sh sources them in.
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
# Rate-limit-aware `gh`: sourcing this wraps every `gh` call below so a
# refusal GitHub will lift in seconds is waited out rather than degrading
# this source to nothing. See lib/github-limit.sh.
# shellcheck source=lib/github-limit.sh
. "$SCRIPT_DIR/lib/github-limit.sh"
GH="${RED_HEADS_GH:-gh}"
# `handoff_round_answered`, the answered clause's one definition (requirement
# 34a) — see "Why the red state must still be unanswered" above.
# shellcheck source=lib/handoff.sh
. "$SCRIPT_DIR/lib/handoff.sh"

slug="${1:-}"
pr_label="${2:-autonomous-agent}"
branch_prefix="${3:-agent/}"
if [[ -z "$slug" ]]; then
  echo "usage: gather-red-heads.sh <owner/repo> [pr-label] [branch-prefix]" >&2
  exit 64
fi

# Same idiom as gather-dequeued.sh's own `warn`: say it, then carry on — one
# candidate this gather could not assemble is far smaller than every other
# red-headed PR in the repo alongside it.
warn() {
  echo "gather-red-heads: $slug: $*" >&2
}

# The ten-minute settle delay (see the header): a head commit younger than
# this is never a candidate, whatever its checks currently read.
settle_cutoff="$(date -u -d '10 minutes ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
if [[ -z "$settle_cutoff" ]]; then
  printf '[]'
  exit 0
fi

# The open, agent-raised, non-draft PRs, fetched raw — the mergeable filter
# runs afterwards, so the truncation check below counts what GitHub returned
# rather than what the filter kept. Same field set gather-dequeued.sh reads
# its own "ours" listing with.
ours_all="$("$GH" pr list -R "$slug" --state open --label "$pr_label" \
        --limit "$GITHUB_PR_LIST_LIMIT" \
        --json number,title,headRefName,headRefOid,baseRefName,isDraft,mergeable,updatedAt,url,body \
        || true)"
jq -e 'type == "array"' <<<"$ours_all" >/dev/null 2>&1 || ours_all='[]'

if github_pr_list_truncated "$(jq 'length' <<<"$ours_all")"; then
  echo "gather-red-heads: $slug: the pull-request listing came back at its ${GITHUB_PR_LIST_LIMIT}-item cap; a red-headed PR beyond it is not offered this cycle" >&2
fi

# `mergeable` selected against `!= "CONFLICTING"` — that state belongs to
# gather-merge-conflicts.sh alone (see the header); `UNKNOWN` is accepted
# here, unlike gather-dequeued.sh's own stricter test, for the reason the
# header's "Why this source and merge-conflicts never overlap" section gives.
ours="$(jq -c --arg bp "$branch_prefix" '[.[] | select(.isDraft | not)
                    | select(.mergeable != "CONFLICTING")
                    | select(.headRefName | startswith($bp))]' \
        <<<"$ours_all" 2>/dev/null || echo '[]')"
jq -e 'type == "array"' <<<"$ours" >/dev/null 2>&1 || ours='[]'

out='[]'

emit() {  # <pr-json>
  local pr="$1" number head_sha item cand docs
  local checks_raw committed_at reviews issue_comments answered red_since failing_checks
  number="$(jq -r '.number' <<<"$pr")"
  head_sha="$(jq -r '.headRefOid // ""' <<<"$pr")"
  [[ -n "$head_sha" ]] || return 0

  committed_at="$("$GH" api "repos/$slug/commits/$head_sha" \
                  --jq '.commit.committer.date // empty' 2>/dev/null || true)"
  [[ -n "$committed_at" ]] || { warn "could not read pr #$number's head commit date; not offering it this cycle"; return 0; }
  [[ "$committed_at" < "$settle_cutoff" ]] \
    || return 0

  checks_raw="$("$GH" pr checks "$number" -R "$slug" --required \
                --json name,bucket,link,completedAt 2>/dev/null)" || return 0
  jq -e 'type == "array" and length > 0' <<<"$checks_raw" >/dev/null 2>&1 || return 0
  jq -e 'all(.[]; .bucket != "pending")' <<<"$checks_raw" >/dev/null 2>&1 || return 0
  jq -e 'any(.[]; .bucket == "fail" or .bucket == "cancel")' <<<"$checks_raw" >/dev/null 2>&1 || return 0

  red_since="$(jq -r '[.[].completedAt // empty] | max // empty' <<<"$checks_raw" 2>/dev/null || true)"
  [[ -n "$red_since" ]] || return 0

  # The answered clause (see "Why the red state must still be unanswered").
  # Read last, so it costs nothing for the PRs the checks read already
  # rejected. Streamed and slurped exactly as gather-dequeued.sh's own reads
  # are, for the identical reasons given in that script's header.
  reviews="$("$GH" api "repos/$slug/pulls/$number/reviews" --paginate \
              --jq '.[] | select(.submitted_at != null)
                        | {at: .submitted_at, body: (.body // "")}' \
              2>/dev/null)" \
    || { warn "could not read pr #$number's reviews; not offering it this cycle"; return 0; }
  reviews="$(jq -s -c '.' <<<"$reviews" 2>/dev/null)" \
    || { warn "could not assemble pr #$number's reviews; not offering it this cycle"; return 0; }
  issue_comments="$("$GH" api "repos/$slug/issues/$number/comments" --paginate \
                      --jq '.[] | {at: .created_at, body: (.body // "")}' \
                      2>/dev/null)" \
    || { warn "could not read pr #$number's comments; not offering it this cycle"; return 0; }
  issue_comments="$(jq -s -c '.' <<<"$issue_comments" 2>/dev/null)" \
    || { warn "could not assemble pr #$number's comments; not offering it this cycle"; return 0; }

  answered="$(handoff_round_answered "$red_since" "$reviews" "$issue_comments")"
  [[ "$answered" == "unanswered" ]] || {
    [[ "$answered" == "answered" ]] \
      || warn "could not judge whether pr #$number's red state was answered; not offering it this cycle"
    return 0
  }

  failing_checks="$(jq -c '[.[] | select(.bucket == "fail" or .bucket == "cancel")
                              | {name: (.name // ""), link: (.link // "")}]' \
                     <<<"$checks_raw" 2>/dev/null || echo '[]')"

  # The originating item, so the Implementer can find the tech-debt entry or
  # issue this PR came from — best-effort, absence is normal. Same regex
  # gather-dequeued.sh reads its own "ours" candidates with.
  item="$(jq -r '(.headRefName + " " + (.body // ""))' <<<"$pr" \
          | grep -oiE '\b(TD[0-9]{8}|dependabot-alert-[0-9]+|code-scanning-alert-[0-9]+|review-[0-9]{4}-[0-9]{2}-[0-9]{2}-R-?[0-9]+)\b' \
          | head -n1 || true)"

  # requirement 4g: $pr carries a whole pull-request body, unbounded by
  # anything in this system, so it travels to jq on stdin — a here-string,
  # not a pipe, so a producer's SIGPIPE under `pipefail` cannot become this
  # call's status.
  cand="$(jq -nc \
    --arg ref "pr-${number}-redhead-${head_sha:0:12}" \
    --arg item "$item" \
    --arg head_sha "$head_sha" \
    --arg red_since "$red_since" \
    --argjson failing_checks "$failing_checks" \
    'input as $pr | {source: "red-heads",
      ref: $ref,
      number: $pr.number,
      pr_number: $pr.number,
      url: $pr.url,
      pr_url: $pr.url,
      title: $pr.title,
      branch: $pr.headRefName,
      base: $pr.baseRefName,
      item: (if $item == "" then null else $item end),
      head_sha: $head_sha,
      updated_at: $pr.updatedAt,
      body: ($pr.body // ""),
      red_since: $red_since,
      failing_checks: $failing_checks}' <<<"$pr")" \
    || { warn "candidate assembly failed for pr #$number"; return 0; }

  # Same stdin-doc accumulator gather-dequeued.sh uses, for the same
  # MAX_ARG_STRLEN reason (requirement 4g).
  docs="$(printf '%s\n' "$out" "$cand")"
  out="$(jq -nc '
    input as $out | input as $c
    | $out + [$c]
  ' <<<"$docs" || { warn "array assembly failed at pr #$number"; printf '%s' "$out"; })"
}

while IFS= read -r pr; do
  [[ -n "$pr" ]] || continue
  emit "$pr"
done < <(jq -c '.[]' <<<"$ours" 2>/dev/null || true)

# Longest-red first: the PR whose required checks settled red longest ago
# goes first. `red_since` is each entry's own settle moment; `updated_at`
# breaks ties, keeping the order total for two heads settling red at the
# same instant.
jq -c 'sort_by(.red_since, .updated_at)' <<<"$out"
