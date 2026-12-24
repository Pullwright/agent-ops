#!/usr/bin/env bash
#
# scripts/sweep-human-visibility.sh — the periodic, deterministic half of
# agent-ops#242 (requirement 38): for every open, ready pull request this
# system raised, make sure a human whose turn it is has actually been asked,
# and nudge one who has been waiting too long without an answer.
#
# `lib/handoff.sh`'s `confirm_review_requested` and `ensure_human_reviewer`
# already run at the moment a Reviewer or an Enabler hands a pull request off
# (agent-cycle.sh, requirement 38a) — but that only fires on the cycle that
# performs the handoff. A pull request already sitting ready from an earlier
# cycle, or one this feature did not exist for yet, gets no such check unless
# something asks again later. This script is that later ask: run once per
# cycle, fleet-wide, over every such pull request regardless of what stage (if
# any) touched it this cycle — which *is* the periodic audit agent-ops#242
# asks for, made self-healing rather than merely reported: a violation this
# script can fix (a missing review request) it fixes in the same pass, so
# there is never a gap between "detected" and "corrected" for a human to fall
# through. The one exception is a pull request idle well past the point a live
# review request alone is working (requirement 38c) — that gets a nudge
# comment as well, because the poetic-fiddle #170 case (approved, green, and
# ignored for 6.8 days) shows a live request is necessary but was not always
# sufficient.
#
# For one repository, this lists every open, non-draft pull request carrying
# `pr_label` and, for each:
#   1. Ensures a live review request exists where nothing is
#      CHANGES_REQUESTED-blocking it (`ensure_human_reviewer`) — requirement
#      38a's guarantee, kept continuously rather than only at the moment of
#      handoff — or, where the pull request's only legal candidate is its own
#      author, logs a `warning` naming that (tech-debt/TD-PPagop-26081001.md):
#      nothing else will ever ask this human, so this is the one `skip`
#      reason worth surfacing rather than passing over in silence.
#   2. Where something *is* CHANGES_REQUESTED-blocking it, the round has
#      already been answered by a marked Implementer reply, and the pull
#      request's checks are green, repeats requirement 31b's re-request
#      (`confirm_review_requested`) — the crash recovery this section
#      explains. An answered round whose checks are not green is a silent
#      no-op (agent-ops#338): the Reviewer's own `ready` verdict this call
#      stands in for carries the same green precondition (requirement 31c),
#      and re-requesting on its strength alone would ask a human to look at
#      something whose next actor is still the pipeline. Once that standing
#      review's own `submitted_at` is older than `human_review_escalate_
#      after_hours`, `_sweep_human_review_escalate` additionally files one
#      escalation (issue #3138 rule 4) — the cycle-to-cycle re-request above
#      is not itself a second-window signal, and agent-ops#2975 stood
#      unanswered for two days on the strength of it alone, with the
#      Co-Ordinator meanwhile reselecting the issue the pull request fixes
#      at full model cost (agent-ops#3088).
#   3. Where the pull request is approved, mergeable and green, and has been
#      since before `human_nudge_idle_hours` ago, posts one nudge comment
#      naming `enabler_assignee` — requirement 38c — unless one is there
#      already (a marker comment makes this idempotent, not time-windowed).
#      Never fires while the pull request is currently in GitHub's merge
#      queue (requirement 38f, D17): a queued pull request reads `APPROVED`/
#      `MERGEABLE`/green exactly like one nobody has acted on yet, and the
#      human has already clicked merge.
#   4. Where the pull request was recently removed from the merge queue
#      without merging, for a reason the pipeline should surface to a human
#      (a checks-failure dequeue, requirement 38f; gated on
#      `merge_queue_dequeue_actionable`, agent-ops#394 — a "manual" removal,
#      the maintainer taking their own entry back, gets no notice, since they
#      already know) — a state GitHub marks nowhere but the timeline, since a
#      dequeued pull request otherwise looks like an ordinary open one —
#      posts one notice comment naming `enabler_assignee`, unconditional on
#      `human_nudge_idle_hours` (this is new information, not the "forgot to
#      click merge" case that threshold exists for), idempotent per removal
#      event rather than per pull request, so a second dequeue gets its own
#      notice. Also bounded by `merge_queue_dequeue_notice_max_age_hours`, so
#      a removal event that predates this feature is not read as new
#      information merely because this is the first sweep to see it. `0`
#      disables the notice outright, guarded explicitly rather than left to
#      fall out of the age arithmetic (agent-ops#429).
#   5. Where a pull request otherwise due the idle nudge above is one gate 4
#      (`lib/landing.sh`'s `_landing_stage_attempt`) most recently refused to
#      arm over an unreconciled comment or an unreadable comment-
#      reconciliation read (requirement 53, issue #979), the nudge names that
#      real reason instead of "waiting on a merge click" — the misleading text
#      every other approved/green/mergeable pull request gets, which is simply
#      false of one the pipeline is actively refusing to land over a human's
#      own comment. Read from UNION_LOG (below), the fleet-wide log —
#      `landing-refused` is a fact only this pipeline's own log carries, and
#      the refusal a peer node's own cycle logged is not visible any other
#      way — and re-confirmed live via `lib/reconciliation-gate.sh`'s
#      `reconciliation_unreconciled_comments` before the substitution is
#      trusted, the same "the logged refusal never disappears once answered"
#      reasoning `scripts/gather-landing-refusals.sh`'s own header explains:
#      once the Implementer's marked reply clears it, the stale log line must
#      not still be read as standing. Idempotent per pull request via the
#      identical `<!-- agent-ops:human-nudge -->` marker the ordinary nudge
#      already uses — this changes the nudge's wording, never how often it
#      fires.
#
# ## Why the sweep may call `confirm_review_requested`, and only narrowly
#
# `confirm_review_requested` (requirement 31b) exists for the round *after*
# the Implementer answers a review, and its ordinary call site is
# agent-cycle.sh, on the Reviewer's `ready` verdict — the one place the
# judgement "these changes answer the review" is made. If the cycle dies
# between the Implementer's push and that call, or the call itself reports
# `failed`, the pull request is left answered, green, and in nobody's review
# queue: `reviewDecision` stays `CHANGES_REQUESTED` (the author can never
# clear it) with no live request against it, and nothing before this
# self-heal existed to notice.
#
# The sweep cannot simply re-request on every `CHANGES_REQUESTED` pull
# request the way `ensure_human_reviewer` does for the unblocked case above:
# re-requesting an *unanswered* round inverts the queue (the human is asked
# to re-look at a pull request whose next actor is the pipeline), and does
# something quieter and worse — requirement 3c's candidate rule reads a
# review-requested timeline event as the round having been *answered*
# (scripts/gather-review-feedback.sh — the events-not-timestamps fix), so a
# blind re-request would drop the pull request out of the Implementer's own
# review-feedback selection while the human's `CHANGES_REQUESTED` sat
# unanswered — PR #205's silent-starvation failure, reintroduced cycle
# after cycle and fleet-wide.
#
# The discriminating judgement is `lib/handoff.sh`'s `handoff_round_answered`
# (requirement 34a, tech-debt/TD-PPagop-26080804.md): the same predicate
# requirement 3c's candidate rule uses, called here with the timeline signal
# omitted — only a marked reply from the Implementer counts as `answered`,
# never a `review_requested` event, because this call's *own* re-request
# would otherwise read back next cycle as the round having answered itself.
# `unanswered` and `unknown` (a read this script could not make) are both
# left entirely alone: only `answered` repeats the re-request.
#
# Fails safe throughout: any answer this script cannot get (a listing that
# errors, a pull request whose state cannot be read) is skipped with a
# `warning` action rather than guessed at. Two nodes sweeping the same
# repository at once is safe for the same reason lib/handoff.sh's own
# functions are: a review request or a comment either lands or it does not,
# and re-attempting a already-live one is a no-op both sides read the same way.
#
# Output: one JSON object per action on stdout —
#   {"action":"human-review-requested","pr_url":…,"reviewers":[…]}
#   {"action":"human-review-escalated","pr_url":…,"issue_number":…,"issue_url":…}
#   {"action":"nudged","pr_url":…,"reviewer":…}
#   {"action":"dequeue-notice","pr_url":…,"reviewer":…}
#   {"action":"warning","pr_url":…,"detail":…}
# `nudged` and `dequeue-notice` are deliberately distinct actions — see
# requirement 38e and lib/human-visibility-hygiene.sh's header for why a
# posted dequeue notice must not read back as clearing an unrelated,
# still-outstanding review-request or nudge warning for the same pull
# request (agent-ops#393).
# The caller logs them; this script logs nothing itself. Exit 0 unless the
# arguments are unusable.
#
# Usage: sweep-human-visibility.sh <owner/repo> [cycle-id] [node-name] [union-log]
# cycle-id and node-name stamp the nudge comment's header (requirement 9d,
# lib/pipeline-marker.sh) the same way every other pipeline-authored comment
# is stamped; both default to a placeholder a test or a manual run can ignore.
# union-log (requirement 53) is the fleet-wide union log `lib/landing.sh`'s
# `landing_latest_refusal_reason` reads; omitted or unreadable, item 5 above
# simply never fires and the nudge reads exactly as it did before this
# requirement existed.
# Environment: SWEEP_GH overrides `gh` (tests stub it); AGENT_OPS_CONFIG
# overrides the config path, as agent-cycle.sh accepts it.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Rate-limit-aware `gh`: sourcing this wraps every `gh` call below so a
# refusal GitHub will lift in seconds is waited out rather than degrading
# this source to nothing. See lib/github-limit.sh.
# shellcheck source=lib/github-limit.sh
. "$SCRIPT_DIR/lib/github-limit.sh"
CONFIG_FILE="${AGENT_OPS_CONFIG:-$SCRIPT_DIR/config.json}"
SCHEMA_FILE="$SCRIPT_DIR/config.schema.json"
GH="${SWEEP_GH:-gh}"
HANDOFF_GH="$GH"
export HANDOFF_GH
MERGE_QUEUE_GH="$GH"
export MERGE_QUEUE_GH

# shellcheck source=lib/config-schema.sh
. "$SCRIPT_DIR/lib/config-schema.sh"
# shellcheck source=lib/merge-queue.sh
. "$SCRIPT_DIR/lib/merge-queue.sh"
# shellcheck source=lib/handoff.sh
. "$SCRIPT_DIR/lib/handoff.sh"
# shellcheck source=lib/pipeline-marker.sh
. "$SCRIPT_DIR/lib/pipeline-marker.sh"
RECONCILIATION_GATE_GH="$GH"
export RECONCILIATION_GATE_GH
# shellcheck source=lib/reconciliation-gate.sh
. "$SCRIPT_DIR/lib/reconciliation-gate.sh"
# shellcheck source=lib/landing.sh
. "$SCRIPT_DIR/lib/landing.sh"
# Issue #3138 rule 4's own escalation filer below needs a duplicate guard
# (an already-open escalation) and a re-filing guard (a recently-closed
# one) — both pure (`gh`/`jq` only, no `cycle_dir`/`enabler_assignee`), the
# same reason lib/merge-budget.sh sources lib/escalation-dedup.sh for its
# own standalone freeze escalation rather than reaching for
# lib/enabler.sh's cycle-scoped `create_escalation_issue`. This file reads
# through `escalation_issue_lookup` directly rather than that file's own
# `escalation_dedup_match` (see `_sweep_human_review_escalate`'s own header
# for why: a GH_BIN override this script's own SWEEP_GH needs to reach).
# shellcheck source=lib/escalation-lookup.sh
. "$SCRIPT_DIR/lib/escalation-lookup.sh"
# shellcheck source=lib/escalation-autonomy.sh
. "$SCRIPT_DIR/lib/escalation-autonomy.sh"

slug="${1:-}"
cycle_id="${2:-sweep}"
node_name="${3:-unknown}"
union_log="${4:-}"
if [[ -z "$slug" ]]; then
  echo "usage: sweep-human-visibility.sh <owner/repo> [cycle-id] [node-name] [union-log]" >&2
  exit 64
fi

# requirement 53: true (exit 0) iff PR_URL's most recent `landing-refused`
# event reads `reconciliation-unanswered:`/`reconciliation-unreadable:` *and*
# a fresh, live check still finds at least one unreconciled human comment —
# the same "the logged refusal never disappears once answered" reasoning
# scripts/gather-landing-refusals.sh's own header explains. Prints the
# refusal's own reason string on success. A missing/unreadable union_log, or
# a refusal of any other class, is simply "no" — the ordinary idle-nudge text
# applies unchanged.
_sweep_landing_refusal_reason() {
  local pr_url="$1" refusal reason unreconciled_json
  [[ -n "$union_log" ]] || return 1
  refusal="$(landing_latest_refusal_reason "$pr_url" "$union_log")"
  [[ -n "$refusal" ]] || return 1
  reason="${refusal#*$'\t'}"
  case "$reason" in
    reconciliation-unanswered:* | reconciliation-unreadable:*) ;;
    *) return 1 ;;
  esac
  unreconciled_json="$(reconciliation_unreconciled_comments "$pr_url" 2>/dev/null)" || return 1
  jq -e 'type == "array" and length > 0' <<<"$unreconciled_json" >/dev/null 2>&1 || return 1
  printf '%s' "$reason"
}

# config_defaults (issue #197) is the only place a default is written; see
# scripts/sweep-orphan-branches.sh for the same pattern and why.
DEFAULTED_CONFIG="$(config_defaults "$CONFIG_FILE" "$SCHEMA_FILE" 2>/dev/null)"
cfg() { jq -r "$1" <<<"$DEFAULTED_CONFIG" 2>/dev/null; }

pr_label="$(cfg '.pr_label')"
assignee="$(cfg '.enabler_assignee')"
idle_hours="$(cfg '.human_nudge_idle_hours')"
[[ "$idle_hours" =~ ^[0-9]+(\.[0-9]+)?$ ]] || idle_hours=24
dequeue_max_age_hours="$(cfg '.merge_queue_dequeue_notice_max_age_hours')"
[[ "$dequeue_max_age_hours" =~ ^[0-9]+(\.[0-9]+)?$ ]] || dequeue_max_age_hours=24
# Issue #3138 rule 4's own threshold. `enabler_escalation_label`'s exact
# name matters: `escalation_issue_lookup` (lib/escalation-lookup.sh, read
# directly below rather than through lib/enabler.sh's cycle-scoped
# `escalation_recent_close`) reads it as a bare global, the same way every
# cycle-scoped caller already leaves it for that function to find.
enabler_escalation_label="$(cfg '.enabler_escalation_label')"
human_review_escalate_after_hours="$(cfg '.human_review_escalate_after_hours')"
[[ "$human_review_escalate_after_hours" =~ ^[0-9]+(\.[0-9]+)?$ ]] || human_review_escalate_after_hours=48
escalation_refile_after_hours="$(cfg '.escalation_refile_after_hours')"
[[ "$escalation_refile_after_hours" =~ ^[0-9]+(\.[0-9]+)?$ ]] || escalation_refile_after_hours=24

warn() { jq -nc --arg u "$1" --arg d "$2" '{action: "warning", pr_url: $u, detail: $d}'; }

# _sweep_reviews_read_kind SLUG NUMBER
# Print `primary`, `secondary` or `none` for why the idle-nudge check's own
# `/reviews` read (via `_handoff_pr_approved`, lib/handoff.sh) just failed —
# agent-ops#1082: that function's own contract prints nothing on failure
# (test/handoff.test.sh depends on it), so nothing about the cause survives
# its call. This makes one further, diagnostic-only read of the same
# endpoint — cheap next to the warning it lets a human act on — purely to
# classify the failure already established via `lib/github-limit.sh`'s
# `github_limit_kind`, reused rather than reclassified by a second detector.
# Always prints something (falling back to `none` when the classifier itself
# is unavailable), and never itself fails the caller.
_sweep_reviews_read_kind() {
  local slug="$1" number="$2" gh_bin="${HANDOFF_GH:-gh}" diag
  diag="$("$gh_bin" api "repos/$slug/pulls/$number/reviews" 2>&1 1>/dev/null)" || true
  declare -F github_limit_kind >/dev/null 2>&1 && github_limit_kind "$diag" || printf 'none'
}

# _sweep_round_answered SLUG NUMBER
# Print `answered`, `unanswered` or `unknown` for the review round currently
# blocking pull request NUMBER's `reviewDecision` — the judgement requirement
# 38c's self-heal needs (see the header's design note) — followed by a tab and
# the blocking review's own `submitted_at` whenever the verdict itself is
# `answered` or `unanswered`; a bare `unknown`, with no tab, on any read
# failure, including one reached after that timestamp was already resolved.
# Issue #3138 rule 4's own re-review escalation clock below reads the
# timestamp back rather than re-deriving it with a second call to the same
# endpoint.
#
# Computes the blocking review the same "latest CHANGES_REQUESTED per
# reviewer" way scripts/gather-review-feedback.sh does, through the same
# shared definition: `handoff_latest_positions` (lib/handoff.sh), keyed on
# `who` for this script's own REST review shape and deliberately called
# without a bot filter, exactly as that script and `preflight_review_feedback_
# reason` call it (requirement 34a, issue #1373). `_handoff_blocking_
# reviewers` cannot serve this caller directly — it returns only logins, not
# the timestamp this needs (the same trade-off lib/review-gate.sh's
# `_review_gate_pr_parts` documents) — but the rule underneath it is shared
# rather than copied, because `handoff_latest_positions` keeps every field its
# input carried, `.at` included. Then asks `handoff_round_answered`
# (lib/handoff.sh) with REREQUESTS_JSON omitted: this script's own
# `confirm_review_requested`, once it fires below, would otherwise read back
# next cycle as the round having answered itself.
_sweep_round_answered() {
  local slug="$1" number="$2" gh_bin="${SWEEP_GH:-gh}"
  local reviews issue_comments latest_per_reviewer blocking blocking_at

  # One JSON object per line, slurped into an array here rather than wrapped
  # inside `--jq`: `--paginate` concatenates a separate document per page, so
  # an aggregate written in the filter is computed per page and disagrees with
  # itself past the endpoint's thirty-item default — the hazard
  # `_handoff_blocking_reviewers` (lib/handoff.sh) documents, and the reason
  # both reads below are streamed. It matters more here than there: two
  # documents pass a `type == "array"` check and then fail `--argjson` inside
  # `handoff_round_answered`, and a round that cannot be computed must never
  # reach the `answered` branch that re-requests a human's review.
  reviews="$("$gh_bin" api "repos/$slug/pulls/$number/reviews" --paginate \
              --jq '.[] | select(.submitted_at != null)
                        | {state, at: .submitted_at, who: .user.login, body: (.body // "")}' \
              2>/dev/null)" || { printf 'unknown'; return; }
  reviews="$(jq -s -c '.' <<<"$reviews" 2>/dev/null)" || { printf 'unknown'; return; }

  latest_per_reviewer="$(handoff_latest_positions "$reviews" "who")" \
    || { printf 'unknown'; return; }
  blocking="$(jq -c '
    (map(select(.state == "CHANGES_REQUESTED")) | sort_by(.at) | last) // null
  ' <<<"$latest_per_reviewer" 2>/dev/null)" || { printf 'unknown'; return; }
  if [[ "$blocking" == "null" || -z "$blocking" ]]; then
    printf 'unknown'
    return
  fi
  blocking_at="$(jq -r '.at // ""' <<<"$blocking" 2>/dev/null)" || { printf 'unknown'; return; }

  issue_comments="$("$gh_bin" api "repos/$slug/issues/$number/comments" --paginate \
                      --jq '.[] | {at: .created_at, body: (.body // "")}' \
                      2>/dev/null)" || { printf 'unknown'; return; }
  issue_comments="$(jq -s -c '.' <<<"$issue_comments" 2>/dev/null)" || { printf 'unknown'; return; }

  # Issue #3138 rule 4: printed as a second TSV field (the same shape
  # `confirm_review_requested`'s own `<word><TAB><logins>` already uses)
  # rather than a second return value, so the one real call site below can
  # anchor its own re-review escalation clock on the standing review's own
  # `submitted_at` without a second read of it.
  printf '%s\t%s' "$(handoff_round_answered "$blocking_at" "$reviews" "$issue_comments")" "$blocking_at"
}

# _sweep_human_review_escalate PR_URL SLUG NUMBER BLOCKING_AT
# Issue #3138 rule 4's own second window: once an answered, green round's
# standing human `CHANGES_REQUESTED` (BLOCKING_AT, its own `submitted_at`)
# is older than `human_review_escalate_after_hours`, file one escalation
# saying the rework is done and asking for a re-review or a dismissal,
# rather than let the self-heal's own cycle-to-cycle re-request stand in for
# a second-window signal it was never meant to be (agent-ops#2975/#3088).
#
# `item_ref` is scoped to the pull request alone
# (`pr-<n>-human-changes-requested`), never a specific review round — the
# same choice `approver_escalate`'s own `pr-<n>-approver-adjudication`
# makes for an ongoing disagreement, since every round this fires for is the
# same "a human needs to look" condition for this pull request, whichever
# review happens to be standing when it ages out. A fresh human
# `CHANGES_REQUESTED` after this closes, answered and aged out again in its
# own right, is the same condition recurring, not a new one — exactly what
# the re-filing guard below is for.
#
# `human_review_escalate_after_hours: 0` disables this escalation outright —
# guarded explicitly, the same way `merge_queue_dequeue_notice_max_age_hours`
# and `human_nudge_idle_hours` guard their own `0` rather than leaving it to
# the arithmetic they bound. Left to the arithmetic alone a `0` computes a
# cutoff of exactly now, which every standing review's own `submitted_at` is
# already older than, so the key's documented off switch would instead fire
# this escalation on the very first sweep that saw the round answered. The
# sweep's own unconditional re-request (requirement 38c) keeps running
# regardless, exactly as the schema says.
#
# Prints nothing when it is disabled, too soon, already escalated (an open
# issue already matches ITEM_REF), or suppressed under the close-refiling guard
# (`escalation_recent_close`/`escalation_refile_suppressed`/`escalation_
# event_logged_since` — the identical requirement 8c guard `approver_
# escalate` and the restale sweep's own escalation routes already apply, so
# a human closing this issue without reviewing and merging does not get a
# fresh one every cycle the condition is still true); a JSON `{"action":
# "human-review-escalated", ...}` line on a fresh filing; a `warning`
# action if filing failed outright.
_sweep_human_review_escalate() {
  local pr_url="$1" slug="$2" number="$3" blocking_at="$4" gh_bin="${SWEEP_GH:-gh}"
  local item_ref cutoff existing_open recent_close prev_url prev_closed_at owed=0

  [[ -n "$blocking_at" ]] || return 0
  awk -v h="$human_review_escalate_after_hours" 'BEGIN{exit !(h>0)}' || return 0
  cutoff="$(date -u -d "-${human_review_escalate_after_hours} hours" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" \
    || return 0
  [[ "$blocking_at" < "$cutoff" ]] || return 0

  # Both checks below read through `escalation_issue_lookup`
  # (lib/escalation-lookup.sh) directly, passing GH_BIN explicitly, rather
  # than `escalation_dedup_match`/`escalation_recent_close` (lib/escalation-
  # dedup.sh, lib/enabler.sh): neither takes a `gh` override at all, so a
  # call through either would bypass this script's own SWEEP_GH (the same
  # override `HANDOFF_GH`/`MERGE_QUEUE_GH`/`RECONCILIATION_GATE_GH` already
  # thread into every other library this file calls into), hitting the real
  # `gh` CLI underneath whatever a test stubs. `escalation_issue_lookup`
  # already returns the exact matched-issue array both of those functions
  # derive their own answer from — this reduces it the same two ways inline
  # rather than reimplementing the lookup itself.
  item_ref="pr-${number}-human-changes-requested"
  existing_open="$(escalation_issue_lookup "$slug" open "$item_ref" number,url,body "$gh_bin" 2>/dev/null \
    | jq -r 'first | if . == null then empty else "\(.number)\t\(.url)" end' 2>/dev/null || true)"
  [[ -z "$existing_open" ]] || return 0

  recent_close="$(escalation_issue_lookup "$slug" closed "$item_ref" number,url,body,closedAt "$gh_bin" 2>/dev/null \
    | jq -r 'sort_by(.closedAt) | last
             | if . == null then empty else "\(.number)\t\(.url)\t\(.closedAt)" end' 2>/dev/null || true)"
  if [[ -n "$recent_close" ]]; then
    IFS=$'\t' read -r _ prev_url prev_closed_at <<<"$recent_close"
    if ! escalation_event_logged_since "$pr_url" "human-review-escalated" "$prev_closed_at" \
         < "${union_log:-/dev/null}"; then
      owed=1
    fi
    if (( ! owed )) \
       && escalation_refile_suppressed "$prev_closed_at" "$(date -u +%s)" "$escalation_refile_after_hours"; then
      return 0
    fi
  fi

  local body_file raw url issue_number reopen_section=""
  if [[ -n "$recent_close" ]]; then
    reopen_section="

## Why this is back

The pipeline already escalated this exact pull request once, in $prev_url,
closed $prev_closed_at. Closing that issue did not release the hold — a
human review is still standing despite an answered, green round; your own
re-review or dismissal is the releasing act."
  fi
  body_file="$(mktemp)"
  {
    printf '## What the autonomous pipeline needs from you\n\n'
    printf "Review %s yourself and either re-review or dismiss the standing \`CHANGES_REQUESTED\` — the pipeline has answered it (a marked reply is on the pull request) and every check is green, but the review itself is still standing.\n\n" "$pr_url"
    printf '## Why the pipeline is blocked\n\n'
    printf "The standing \`CHANGES_REQUESTED\` review (submitted %s) has had its rework pushed and answered, and the pull request's checks are green, but nothing has re-reviewed or dismissed it since — \`human_review_escalate_after_hours\` (%s h) has now passed. The pipeline has been re-requesting your review every cycle since the round was answered; this escalation exists because a live request alone was not enough.%s\n\n" \
      "$blocking_at" "$human_review_escalate_after_hours" "$reopen_section"
    cat <<HUMAN_REVIEW_ESC_BODY
## When you're done: close this issue

Close this issue once you have looked at the pull request yourself —
re-review it, dismiss the standing review, or merge or close the pull
request.

---
Item: \`$item_ref\` · pull request $pr_url
HUMAN_REVIEW_ESC_BODY
  } > "$body_file"

  raw="$("$gh_bin" issue create -R "$slug" \
           --title "A human review on $pr_url has stood unanswered since an answered, green round" \
           --body-file "$body_file" --assignee "$assignee" --label "$enabler_escalation_label" \
           2>/dev/null || true)"
  if [[ -z "$raw" ]]; then
    raw="$("$gh_bin" issue create -R "$slug" \
             --title "A human review on $pr_url has stood unanswered since an answered, green round" \
             --body-file "$body_file" --assignee "$assignee" \
             2>/dev/null || true)"
  fi
  rm -f "$body_file"
  url="$(grep -oE 'https://github\.com/[A-Za-z0-9_./-]+/issues/[0-9]+' <<<"$raw" | tail -n1 || true)"
  if [[ -z "$url" ]]; then
    warn "$pr_url" "a standing human review past the escalation threshold could not be escalated — will retry next cycle"
    return 0
  fi
  issue_number="${url##*/}"
  jq -nc --arg u "$pr_url" --argjson n "$issue_number" --arg iu "$url" \
    '{action: "human-review-escalated", pr_url: $u, issue_number: $n, issue_url: $iu}'
}

# _sweep_checks_green PR_JSON
# True (exit 0) iff PR_JSON's statusCheckRollup is genuinely green — the same
# test the idle nudge has always applied (requirement 38c), extracted so the
# self-heal below can share it exactly rather than drift from it (agent-ops#338).
#
# Vacuously "green" on an empty rollup is exactly the wrong answer — that is
# CI not having run at all, not CI having passed — so an empty rollup is
# excluded explicitly rather than trusted through `all`. A `SKIPPED`
# `CheckRun` (a job gated off by a `paths:` filter or an `if:`) is not a
# failure either — every target repository carries at least one on every
# pull request (agent-ops#384) — so it is accepted alongside `SUCCESS` and
# `NEUTRAL`. `CheckRun` has no `.state` field, so the `.state == "SUCCESS"`
# arm is `StatusContext`'s alone; `CheckRun` is judged by `.conclusion` only.
_sweep_checks_green() {
  local pr_json="$1"
  jq -e '(.statusCheckRollup // []) as $c
         | ($c | length) > 0
         and ($c | all(.conclusion == "SUCCESS" or .conclusion == "NEUTRAL"
                       or .conclusion == "SKIPPED" or .state == "SUCCESS"))' \
    <<<"$pr_json" >/dev/null 2>&1
}

# Nothing to request or nudge without someone to name — the same guard
# config_enabler_assignee_ok already enforces at startup when enabler_model is
# set, and the same silent no-op an Enabler disabled outright already is.
[[ -n "$assignee" ]] || exit 0

if ! prs="$("$GH" pr list -R "$slug" --state open --label "$pr_label" \
        --json url,isDraft --jq '.[] | select(.isDraft | not) | .url' 2>/dev/null)"; then
  warn "" "could not list $slug's open pull requests — sweeping nothing"
  exit 0
fi

while IFS= read -r pr_url; do
  [[ -n "$pr_url" ]] || continue

  # `ensure_human_reviewer` carries its own guard for the blocked case: a pull
  # request something is still CHANGES_REQUESTED-blocking answers `skip`, and
  # this leaves it to the self-heal check below, which carries the judgement
  # this call does not. A draft or a blocked pull request is a bare `skip` —
  # each has its own actor and its own clock, so nothing further is logged.
  # The no-candidate case (tech-debt/TD-PPagop-26081001.md) is different: its
  # own `skip\tno-candidate` shape says nothing will ever ask this human, so
  # it gets its own `warning`, distinguishable from every other reason
  # `ensure_human_reviewer` skips (requirement 38e reads this back).
  human_state="$(ensure_human_reviewer "$pr_url" "$assignee")" || true
  human_who=""
  IFS=$'\t' read -r human_state human_who <<<"$human_state" || true
  case "$human_state" in
    requested)
      jq -nc --arg u "$pr_url" --arg w "$human_who" \
        '{action: "human-review-requested", pr_url: $u, reviewers: ($w | split(","))}'
      ;;
    failed | failed-rate-limited)
      # agent-ops#1082: `ensure_human_reviewer` distinguishes a rate-limit
      # refusal from any other read failure, so both shapes are matched here
      # — a `failed` arm alone would drop the warning entirely for exactly
      # the case that distinction exists to surface. The detail's prefix is
      # unchanged either way: requirement 38e's own classification
      # (`scripts/gather-human-visibility-hygiene.sh`'s `_warning_class`,
      # `lib/human-visibility-hygiene.sh`'s `warning_family`) matches on it.
      rate_note=""
      [[ "$human_state" == "failed-rate-limited" ]] \
        && rate_note=" — GitHub's REST rate limit refused the read"
      warn "$pr_url" "could not request review from ${human_who:-$assignee}$rate_note"
      ;;
    skip)
      if [[ "$human_who" == "no-candidate" ]]; then
        warn "$pr_url" "no legal review-request candidate — known reviewers are empty or only the author; enabler_assignee=$assignee"
      fi
      ;;
  esac

  # One read serves both checks below: the self-heal (unconditional) and the
  # idle nudge (gated on `idle_hours`).
  if ! pr_json="$("$GH" pr view "$pr_url" \
        --json reviewDecision,mergeable,mergeStateStatus,statusCheckRollup,reviews 2>/dev/null)" \
      || [[ -z "$pr_json" ]]; then
    warn "$pr_url" "could not read the pull request's state — skipping its review-state checks"
    continue
  fi
  review_decision="$(jq -r '.reviewDecision // ""' <<<"$pr_json")"

  # owner/repo/number, parsed once and reused by both the merge-queue probe
  # below and the self-heal block after it.
  mq_owner="" mq_repo="" mq_number=""
  if [[ "$pr_url" =~ ^https?://[^/]+/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
    mq_owner="${BASH_REMATCH[1]}" mq_repo="${BASH_REMATCH[2]}" mq_number="${BASH_REMATCH[3]}"
  fi

  # The idempotency checks below (the merge-queue-dequeued marker and the
  # human-nudge marker) used to read `.comments` off the `pr view` call
  # above, but that GraphQL field fetches only the first ~100 comments and
  # does not paginate — past that ceiling a marker posted later in the
  # thread would be invisible, and a duplicate notice would follow
  # (agent-ops#1858). Fetched instead via the paginated REST endpoint,
  # following the idiom `_sweep_round_answered` above and
  # `lib/reconciliation-gate.sh`'s `_reconciliation_gate_comments` already
  # use: `--paginate` re-runs `--jq` once per page and prints each page's own
  # filtered elements one per line, so the combining `jq -s` slurps rather
  # than aggregating inside the filter itself (a `gh api --jq` aggregate would
  # disagree with itself past one page). Only `body` is needed here, unlike
  # `_sweep_round_answered`'s `at`-keyed read. Empty (never trusted absent) on
  # a read failure or an unparsed pull request URL — the same fail-safe
  # default `mq_number`'s other dependents already fall back to.
  pr_comments_json='[]'
  if [[ -n "$mq_owner" && -n "$mq_number" ]]; then
    pr_comments_lines="$("$GH" api "repos/$mq_owner/$mq_repo/issues/$mq_number/comments" --paginate \
                            --jq '.[] | {body: (.body // "")}' 2>/dev/null)" || true
    if [[ -n "$pr_comments_lines" ]]; then
      pr_comments_json="$(jq -s -c '.' <<<"$pr_comments_lines" 2>/dev/null)" || pr_comments_json='[]'
    fi
  fi

  # Merge-queue awareness (requirement 38f, D17, agent-ops#374): one
  # best-effort read, since neither `isInMergeQueue` nor a dequeue event
  # rides the `pr view` call above (lib/merge-queue.sh — no such `--json`
  # field exists). A probe that fails leaves both variables empty, and the
  # two checks below that depend on them then behave exactly as they did
  # before this feature existed — a currently-queued pull request is not
  # specially skipped, a dequeue produces no notice this cycle — which is
  # the safe direction: `mq_queued` must never be trusted as "definitely not
  # queued" merely because the probe could not answer.
  mq_queued="" mq_dequeued_at="" mq_dequeue_reason=""
  if [[ -n "$mq_owner" && -n "$mq_number" ]]; then
    mq_probe="$(merge_queue_probe "$mq_owner/$mq_repo" "$mq_number" 2>/dev/null || true)"
    if [[ -n "$mq_probe" ]]; then
      mq_queued="$(jq -r '.queued' <<<"$mq_probe" 2>/dev/null)"
      mq_dequeued_at="$(jq -r '.dequeued_at // ""' <<<"$mq_probe" 2>/dev/null)"
      mq_dequeue_reason="$(jq -r '.dequeue_reason // ""' <<<"$mq_probe" 2>/dev/null)"
    fi
  fi

  # A checks-failure dequeue (requirement 38f's other half): GitHub reverts a
  # dequeued pull request to an ordinary open one with no field saying "this
  # used to be queued" — only a timeline event — so this is the one signal
  # there is. Unconditional, like the self-heal below: this is new
  # information a human has not seen, not the "forgot to click merge" case
  # `idle_hours` exists for, so it does not wait on that threshold.
  # `mq_queued == "false"` (not merely "not true") deliberately excludes both
  # an unreadable probe and a pull request re-queued since at the same head —
  # either way there is nothing fresh to say. Idempotent per removal event
  # (the marker is scoped to `dequeued_at`), so a second dequeue after a
  # re-queue gets its own notice rather than being suppressed by the first.
  #
  # Two further gates (agent-ops#394, tech-debt/TD-PPagop-26081409.md):
  # `merge_queue_dequeue_actionable` (lib/merge-queue.sh) excludes a "manual"
  # removal — the maintainer taking their own entry back is not a defect the
  # notice should tell them "needs a fresh look" for, and they were the one
  # who caused it, so they already know — while any other reason, including
  # one this never learned to recognise, stays actionable: withholding the
  # one notice a human gets for a defect they did not cause is the worse
  # mistake. And `mq_recent` bounds the event to
  # `merge_queue_dequeue_notice_max_age_hours`: without it, the very first
  # sweep run after this feature (or this gate) lands would read every
  # already-old removal event on every open, labelled pull request as fresh
  # news. `dequeue_max_age_hours: 0` disables the notice altogether
  # (agent-ops#429) — an explicit guard rather than relying on the threshold
  # arithmetic alone, which a same-second dequeue (age 0 <= threshold 0)
  # would otherwise still let through. This guard skips only the dequeue
  # notice's own `mq_recent` computation; requirement 38a/38c's review
  # request and idle-nudge checks below are untouched by it.
  mq_recent=0
  if awk -v h="$dequeue_max_age_hours" 'BEGIN{exit !(h>0)}'; then
    mq_dequeued_epoch="$(date -d "$mq_dequeued_at" +%s 2>/dev/null || echo 0)"
    if (( mq_dequeued_epoch > 0 )); then
      mq_age_threshold_seconds="$(awk -v h="$dequeue_max_age_hours" 'BEGIN{printf "%d", h*3600}')"
      (( $(date +%s) - mq_dequeued_epoch <= mq_age_threshold_seconds )) && mq_recent=1
    fi
  fi
  if [[ "$mq_queued" == "false" && -n "$mq_dequeued_at" ]] \
      && merge_queue_dequeue_actionable "$mq_dequeue_reason" \
      && (( mq_recent )); then
    mq_marker="<!-- agent-ops:merge-queue-dequeued:${mq_dequeued_at} -->"
    if ! jq -e --arg m "$mq_marker" 'any(.[]; (.body // "") | contains($m))' \
        <<<"$pr_comments_json" >/dev/null 2>&1; then
      mq_reason_clause=""
      [[ -n "$mq_dequeue_reason" ]] && mq_reason_clause=" (reason: ${mq_dequeue_reason})"
      mq_body="$(pipeline_comment_header script "$node_name")

This pull request was removed from the merge queue at ${mq_dequeued_at}${mq_reason_clause} without merging — @${assignee}, it needs a fresh look before it can be re-queued.

$(pipeline_comment_marker "$cycle_id" script)
$mq_marker"
      if "$GH" pr comment "$pr_url" --body "$mq_body" >/dev/null 2>&1; then
        jq -nc --arg u "$pr_url" --arg a "$assignee" '{action: "dequeue-notice", pr_url: $u, reviewer: $a}'
      else
        warn "$pr_url" "could not post the merge-queue-dequeued notice"
      fi
    fi
  fi

  # Requirement 38c's self-heal (see the header's design note;
  # tech-debt/TD-PPagop-26080804.md): a pull request still
  # CHANGES_REQUESTED-blocked whose round the Implementer has already
  # answered gets requirement 31b's re-request repeated here — the one call
  # `agent-cycle.sh` makes on the Reviewer's `ready` verdict, which a crash
  # between the Implementer's push and that verdict can lose. Unconditional,
  # like `ensure_human_reviewer` above — not gated on `idle_hours`, which
  # governs the nudge alone.
  #
  # Gated on `_sweep_checks_green` too (agent-ops#338): the self-heal replays
  # only half of `agent-cycle.sh`'s own `confirm_review_requested` call, whose
  # ordinary call site is the Reviewer's `ready` verdict — a verdict that
  # itself carries a hard green precondition (requirement 31c). Re-requesting
  # a human's review on a round that is answered but red asks them to look at
  # something whose next actor is still the pipeline, not them; a not-green
  # pull request is therefore a silent no-op here, exactly as `_sweep_round_answered`
  # is never even asked in that case.
  if [[ "$review_decision" == "CHANGES_REQUESTED" ]] && [[ -n "$mq_number" ]] \
      && _sweep_checks_green "$pr_json"; then
    round_answered="" round_blocking_at=""
    IFS=$'\t' read -r round_answered round_blocking_at \
      <<<"$(_sweep_round_answered "$mq_owner/$mq_repo" "$mq_number")" || true
    case "$round_answered" in
      answered)
        rerequest_state="$(confirm_review_requested "$pr_url")" || true
        rerequest_who=""
        IFS=$'\t' read -r rerequest_state rerequest_who <<<"$rerequest_state" || true
        case "$rerequest_state" in
          requested)
            jq -nc --arg u "$pr_url" --arg w "$rerequest_who" \
              '{action: "human-review-requested", pr_url: $u, reviewers: ($w | split(","))}'
            ;;
          failed)
            warn "$pr_url" "could not re-request review after an answered round"
            ;;
        esac
        # Issue #3138 rule 4: the re-request above repeats every cycle
        # (requirement 38c's own self-heal), but nothing before this bounded
        # it — a human CHANGES_REQUESTED that genuinely stands unanswered
        # despite the answered, green round sits only as deep as this
        # script's own cycle-to-cycle re-request, with no second-window
        # signal the way requirement 46's own restale sweep already has for
        # the Approver's own review (agent-ops#2975/#3088: the rework was
        # pushed 2026-12-17, nothing further happened, and the Co-Ordinator
        # kept reselecting the issue this pull request fixes at full cost
        # until a human sweep checked by hand on 2026-12-19). Anchored on
        # `round_blocking_at` — the standing review's own `submitted_at`,
        # read back from `_sweep_round_answered` rather than a second call
        # to the same endpoint — the identical "the review itself, never
        # when the rework was pushed" anchor the Approver's own stale
        # trigger already uses, since a further rebase-only push after the
        # rework must not restart this clock.
        _sweep_human_review_escalate "$pr_url" "$mq_owner/$mq_repo" "$mq_number" "$round_blocking_at"
        ;;
      unknown)
        warn "$pr_url" "could not tell whether the blocking review round was answered — skipping the self-heal"
        ;;
    esac
  fi

  # The idle nudge stands on its own facts, read below: being approved — not
  # `CHANGES_REQUESTED` — is what keeps it off a pull request whose round the
  # Implementer still has to answer; that state has its own actor and its
  # own clock, not this one's. Approval is derived from the reviews list
  # itself (`_handoff_pr_approved`, lib/handoff.sh) rather than read off
  # `reviewDecision`: that field never becomes `APPROVED` on a repository
  # whose branch ruleset requires zero approving reviews — this one's own —
  # however many humans approve (agent-ops#391), so a gate on the field
  # directly could never fire here.
  awk -v h="$idle_hours" 'BEGIN{exit !(h>0)}' || continue

  if [[ -z "$mq_number" ]]; then
    warn "$pr_url" "could not parse the pull request's owner/repo/number from its URL — skipping the idle-nudge check"
    continue
  fi
  if ! approved="$(_handoff_pr_approved "$mq_owner/$mq_repo" "$mq_number")"; then
    kind="$(_sweep_reviews_read_kind "$mq_owner/$mq_repo" "$mq_number")"
    if [[ "$kind" != "none" ]]; then
      warn "$pr_url" "could not read the pull request's reviews — skipping the idle-nudge check (GitHub's $kind rate limit refused the read)"
    else
      warn "$pr_url" "could not read the pull request's reviews — skipping the idle-nudge check"
    fi
    continue
  fi
  [[ "$approved" == "true" ]] || continue
  [[ "$(jq -r '.mergeable // ""' <<<"$pr_json")" == "MERGEABLE" ]] || continue
  # `mergeable` answers the merge-*conflict* question alone
  # (`MERGEABLE`/`CONFLICTING`); it says nothing about whether GitHub would
  # actually let the merge happen. That is `mergeStateStatus`, and `BLOCKED`
  # is the state that matters here: `_handoff_pr_approved` above reports
  # "approved" on the *first* standing approval, so on a base branch whose
  # ruleset requires two or more, the nudge would otherwise tell a human
  # "this is only waiting on your merge click" while GitHub is in fact still
  # waiting on a second approval. No configured repository requires more than
  # one today — this is latent, not live — and it costs nothing where the
  # required count is `0`: an approved, green, up-to-date pull request there
  # reads `CLEAN`, as does an unapproved one, while a one-required repository
  # short of its approval reads `MERGEABLE`/`BLOCKED`, which is exactly the
  # case being excluded. A required merge queue does not read `BLOCKED`
  # either — all three target repositories carry a `merge_queue` rule today
  # and their open pull requests read `CLEAN` — so requirement 38f's own
  # states stay reachable. Anything other than `BLOCKED`, including an
  # `UNKNOWN` GitHub has not finished computing, falls through: the same
  # fail-open default the merge-queue probe above uses, since suppressing a
  # legitimate nudge is the worse of the two mistakes.
  [[ "$(jq -r '.mergeStateStatus // ""' <<<"$pr_json")" != "BLOCKED" ]] || continue
  # Currently queued: the human has already clicked merge, and a queued pull
  # request reads APPROVED/MERGEABLE/green exactly like one nobody has acted
  # on yet — see requirement 38f. An unreadable probe (`mq_queued` empty)
  # falls through here unchanged, the same fail-open default the rest of
  # this file uses.
  [[ "$mq_queued" != "true" ]] || continue
  # See `_sweep_checks_green`'s own doc comment above for why an empty rollup
  # and a `SKIPPED` `CheckRun` are treated as they are — the self-heal above
  # shares this exact test rather than a copy of it (agent-ops#338).
  _sweep_checks_green "$pr_json" || continue
  # An unanchored substring test here would fire on any comment merely
  # *discussing* the marker — a Reviewer summarising a change to this very
  # file would quote the gate and thereby disable the nudge on that pull
  # request for its whole life (agent-ops#390). Requiring the exact
  # HTML-comment form rules out prose that only mentions the bare token, but
  # not a fenced code block quoting the literal string; requiring
  # `PIPELINE_COMMENT_MARKER_PREFIX` on the *same* comment additionally rules
  # out a human (or a non-pipeline write) reproducing that string verbatim.
  # Neither condition alone is enough — the prefix is stamped on every
  # pipeline comment, including an ordinary Reviewer summary — so both must
  # hold on the one comment that is the real nudge.
  jq -e --arg mark "$PIPELINE_COMMENT_MARKER_PREFIX" \
    'any(.[]; ((.body // "") | contains("<!-- agent-ops:human-nudge -->"))
                and ((.body // "") | contains($mark)))' \
    <<<"$pr_comments_json" >/dev/null 2>&1 && continue

  approved_at="$(jq -r '[(.reviews // [])[] | select(.state == "APPROVED") | .submittedAt] | max // empty' \
    <<<"$pr_json" 2>/dev/null)"
  [[ -n "$approved_at" ]] || continue
  approved_epoch="$(date -d "$approved_at" +%s 2>/dev/null || echo 0)"
  (( approved_epoch > 0 )) || continue
  now_epoch="$(date +%s)"
  threshold_seconds="$(awk -v h="$idle_hours" 'BEGIN{printf "%d", h*3600}')"
  (( now_epoch - approved_epoch >= threshold_seconds )) || continue

  # requirement 53: an approved/mergeable/green pull request reads exactly
  # the same to every check above whether it is genuinely waiting on a human
  # merge click or the pipeline's own gate 4 is refusing to arm it over an
  # unreconciled comment — GitHub has no field for the latter. Substitute the
  # real reason where one currently stands, rather than tell the assignee to
  # do something (click merge) that will not do anything.
  landing_refusal_reason="$(_sweep_landing_refusal_reason "$pr_url")" || landing_refusal_reason=""
  if [[ -n "$landing_refusal_reason" ]]; then
    nudge_text="This pull request has been approved, mergeable and green for over ${idle_hours}h, but the pipeline is refusing to land it: ${landing_refusal_reason} — @${assignee}, it needs your reply before it can be armed, not a merge click."
  else
    nudge_text="This pull request has been approved, mergeable and green for over ${idle_hours}h with nothing further for the pipeline to do — @${assignee}, it is waiting on a merge click."
  fi

  body="$(pipeline_comment_header script "$node_name")

$nudge_text

$(pipeline_comment_marker "$cycle_id" script)
<!-- agent-ops:human-nudge -->"

  if "$GH" pr comment "$pr_url" --body "$body" >/dev/null 2>&1; then
    jq -nc --arg u "$pr_url" --arg a "$assignee" '{action: "nudged", pr_url: $u, reviewer: $a}'
  else
    warn "$pr_url" "could not post the idle nudge comment"
  fi
done <<<"$prs"

exit 0
