#!/usr/bin/env bash
# shellcheck disable=SC2154,SC2034  # this file's functions read and write the cycle's own globals — assigned by agent-cycle.sh, which sources every lib/*.sh file into one process (#771) — never locally; each function's own header names which ones.
#
# lib/eligibility.sh — what this cycle is allowed to act on, once the
# gatherers have finished and before anything is offered to a model: which
# pre-fetched bands survive the blocked/void skip-lists (requirements 3t/3u),
# which repositories' issues the Enabler may be judged against (35a/35b), the
# Refiner's own two extra pre-fetched sources (3y), and the Refiner's
# candidate set (39a).
#
# Split out of agent-cycle.sh (#771). One seam rather than four files because
# the four blocks answer one question between them — who is eligible for what
# this cycle — over the same inputs (`ordered_repos_json`,
# `source_states_json`, `blocked_json`/`void_json`, `claimed_json`,
# `repo_slug_aliases_json`, `latest_issues_excluded_json`/
# `degraded_issues_excluded_json`), in an order that matters: the Enabler's eligible
# set and the Refiner's candidate set are both computed from the extracts the
# band pass has just settled, so an Enabler engagement and a Refiner
# engagement in the same cycle can never disagree about what is already
# spoken for.
#
# A sixth function, `refresh_after_decision_veto_sweep` (requirement 36e,
# agent-ops#1198), re-runs the two of these answers a same-cycle decision-veto
# re-block can otherwise outrun — `blocked_json`'s own band exclusions
# (`apply_blocked_void_band_exclusions`, the pass `compute_band_eligibility`
# itself calls, factored out so both can call it without duplicating the
# loop) and the Enabler/Refiner sets built on top of it — called separately,
# from `lib/gather-phase.sh`, after `run_decision_veto_sweep`
# (`lib/decision-veto.sh`) has run; see its own header for why it is not
# simply folded into `compute_band_eligibility`.
#
# Sourced by agent-cycle.sh only, and its functions called once each, in
# place, from where this text used to sit. Like `run_standdown_checks`
# (lib/standdown.sh) they declare nothing `local` and read and write the
# cycle's own globals directly — `blocked_json`, `refinements_json`,
# `decisions_json`, `enabler_eligible_json`, `enabler_allowed`,
# `refiner_prefetch_source_json`, `refiner_repos_json`,
# `refiner_candidates_json`, `refiner_allowed`, `open_issues_json`,
# `live_pr_refs_json`, `live_td_refs_json`, `stale_enabler_refs_json`/`_n`,
# `pr_ref_gather_ok_json`, `live_pr_refs_raw_json`,
# `blocked_pr_ref_superseded_json`/`_n`, `still_blocked_by_json`,
# `open_blocked_by_json`/`_n` — plus, for
# `refresh_after_decision_veto_sweep` alone, a read of
# `decision_veto_blocks_recorded` (`lib/decision-veto.sh`'s own global) —
# so each call is
# indistinguishable, to the
# rest of the cycle, from the inline block it replaces. Their bodies keep the
# original top-level indentation for the same reason `lib/candidate-gather.sh`
# does: these were never functions, and reformatting them would bury the move
# in whitespace.

# The SHA-scoped merge-conflicts/superseded/dequeued/red-heads/abandoned-
# drafts ref shape, shared by `stale_enabler_refs_json` and
# `blocked_pr_ref_superseded_json` (both inside `compute_enabler_eligible_set`
# below, the latter added by issue #2853): a ref this shape names is stale
# once it is absent from this cycle's own fresh gather for that band.
# Defined at file scope, like `lib/void-liveness.sh`'s own
# `VOID_LIVENESS_MERGE_CONFLICT_RE` and siblings, rather than inside either
# call site: `test/pr-claim-exclusion.test.sh` lifts `stale_enabler_refs_json`'s
# own block out of `compute_enabler_eligible_set` and evals it standalone,
# never calling the function itself (which needs inputs that test has no
# reason to assemble) — a function-body assignment would simply not exist yet
# by the time that lifted text runs, whereas sourcing this file alone is
# enough for a file-scope one.
PR_REF_LIVENESS_RE='^pr-[0-9]+-(conflict|superseded|dequeued|redhead|abandoned)-[0-9a-f]+$'

# apply_blocked_void_band_exclusions — the second pass of requirements 3t/3u
# (issues #310, #320): drop any entry `blocked_json`/`void_json`/
# `void_refusal_escalated_json` names from every pre-fetched band of
# `ordered_repos_json`, `issues` included (its own narrower pass via
# `exclude_blocked_or_void_issues`). Factored out of `compute_band_eligibility`
# (agent-ops#1198) so `refresh_after_decision_veto_sweep` below can re-run
# exactly this pass, against a `blocked_json` the veto sweep has just
# updated, without duplicating either loop. Pure jq over `ordered_repos_json`;
# no GitHub read, so re-running it costs nothing beyond what it already cost
# once this cycle.
apply_blocked_void_band_exclusions() {
for eligibility_band in findings review_feedback abandoned_drafts merge_conflicts dequeued red_heads landing_refusals human_visibility tech_debt; do
  while IFS= read -r eb_slug; do
    [[ -n "$eb_slug" ]] || continue
    eb_current="$(jq -c --arg s "$eb_slug" --arg f "$eligibility_band" \
      'map(select(.slug == $s)) | .[0][$f] // []' <<<"$ordered_repos_json" 2>&1)" \
      || { guard_warn "eb_current:$eb_slug:$eligibility_band" "$eb_current"; eb_current='[]'; }
    # shellcheck disable=SC2154  # blocked_json/void_json are assigned by
    # compute_skip_lists (lib/candidate-gather.sh, #771), called above.
    eb_filtered="$(exclude_blocked_or_void_items "$eb_current" "$eb_slug" "$blocked_json" "$void_json" "$void_refusal_escalated_json")"
    # $eb_filtered is bound on stdin, never via --argjson (requirement 4g,
    # issue #2876): agent-ops's own tech_debt/issues bands routinely exceed
    # MAX_ARG_STRLEN (131072 bytes), and an argv-bound value past that cap
    # fails execve silently ("Argument list too long") — the exact failure
    # TD-PPagop-26081406 names for this write-back. `lib/candidate-gather.sh`'s
    # `expensive_gather_cache_docs` already binds its own oversized band this
    # way: `printf '%s\n' doc1 doc2 … | jq -n '... input as $x ...'`.
    eb_write="$(jq -nc --arg r "$eb_slug" --arg f "$eligibility_band" \
      'input as $repos | input as $v | $repos | map(if .slug == $r then .[$f] = $v else . end)' \
      <<<"$(printf '%s\n' "$ordered_repos_json" "$eb_filtered")" 2>&1)" \
      || { guard_warn "eb_write:$eb_slug:$eligibility_band" "$eb_write"; eb_write=""; }
    # TD-PPagop-26081407: passes test 2 -- a write-back failure logs via
    # guard_warn above (naming the repo and band) and falls back to the
    # unchanged prior aggregate, not a fabricated empty. An `if`, not
    # `[[ ]] && …`: this loop sits at a function tail in the sibling
    # iss_write/db_write loops below, and under `set -euo pipefail` a false
    # `&&` there would propagate out of the function itself, not just the
    # statement (agent-ops#2985 review).
    if [[ -n "$eb_write" ]]; then
      ordered_repos_json="$eb_write"
    fi
  done < <(jq -r --arg f "$eligibility_band" \
           '[.[] | select(((.[$f] // []) | length) > 0) | .slug] | unique[]' \
           <<<"$ordered_repos_json" 2>/dev/null || true)
done

while IFS= read -r iss_slug; do
  [[ -n "$iss_slug" ]] || continue
  iss_current="$(jq -c --arg s "$iss_slug" 'map(select(.slug == $s)) | .[0].issues // []' \
    <<<"$ordered_repos_json" 2>&1)" \
    || { guard_warn "iss_current:$iss_slug" "$iss_current"; iss_current='[]'; }
  iss_filtered="$(exclude_blocked_or_void_issues "$iss_current" "$iss_slug" "$blocked_json" "$void_json" "$void_refusal_escalated_json")"
  # $iss_filtered on stdin, not --argjson, for the identical reason as the
  # eligibility_band write-back above (requirement 4g, issue #2876): this is
  # the write-back the issue's own #1792/#2668 history traces its cost to.
  iss_write="$(jq -nc --arg r "$iss_slug" \
    'input as $repos | input as $iss | $repos | map(if .slug == $r then .issues = $iss else . end)' \
    <<<"$(printf '%s\n' "$ordered_repos_json" "$iss_filtered")" 2>&1)" \
    || { guard_warn "iss_write:$iss_slug" "$iss_write"; iss_write=""; }
  # TD-PPagop-26081407: passes test 2 -- a write-back failure logs via
  # guard_warn above (naming the repo) and falls back to the unchanged prior
  # aggregate, not a fabricated empty. An `if`, not `[[ ]] && …`: this loop
  # is the final statement of apply_blocked_void_band_exclusions, so under
  # `set -euo pipefail` a false `&&` here would return 1 from the function
  # itself and abort the cycle (agent-ops#2985 review).
  if [[ -n "$iss_write" ]]; then
    ordered_repos_json="$iss_write"
  fi
done < <(jq -r '[.[] | select(((.issues // []) | length) > 0) | .slug] | unique[]' \
         <<<"$ordered_repos_json" 2>/dev/null || true)
}

# compute_band_eligibility — requirement 3t (issue #310), extended to every
# other pre-fetched band by requirement 3u (issue #320). Called once from
# `agent-cycle.sh`, after `compute_skip_lists` and before anything reads a
# band (#771).
compute_band_eligibility() {
# --- 35e's snapshot, taken before this function's own subtraction below ---
# (requirement 35e, issue #1119). `compute_enabler_eligible_set` needs this
# cycle's actual fresh `merge_conflicts`/`dequeued`/`abandoned_drafts` gather
# to test a blocked SHA-scoped PR ref for staleness — but every entry in those
# three bands that is itself blocked is exactly what the subtraction loop
# below (`exclude_blocked_or_void_items`) is about to remove from
# `ordered_repos_json`, and the Enabler is only ever eligible for items that
# are blocked. Deriving the staleness test's live set from `ordered_repos_json`
# after that loop runs, as requirement 35e once read, would therefore always
# find the ref missing and mark it stale — forever, for every blocked ref,
# since the one array it could ever appear in has already had it removed.
# Taking this snapshot first, from the untouched gather, is what lets a
# blocked ref that is still at its live head SHA reach the Enabler at all.
live_pr_refs_json="$(jq -c \
  '[.[] | .slug as $s | ((.merge_conflicts // []) + (.dequeued // []) + (.red_heads // []) + (.abandoned_drafts // []))[] | ($s + "#" + .ref)]' \
  <<<"$ordered_repos_json" 2>/dev/null || true)"

# Same snapshot, for the one other ref shape a blocked marker can be keyed to
# that has its own re-detectable "current" state: a retired pre-migration
# tech-debt register ref, `TD-<scope>-<id>` (issue #1699). Unlike the PR-ref
# family above, this test can never find a match — `gather_tech_debt`
# (lib/candidate-select.sh) has emitted only bare issue numbers as `.ref`
# since D15 as revised (#875) moved the band onto `pw::type:tech-debt`
# issues, and TECH-DEBT.md declares `tech-debt/` a frozen archive nothing
# gathers any more, so a `TD-<scope>-<id>` ref is provably absent from every
# cycle's own `tech_debt` gather, forever. Framed as a live-set membership
# test, the same shape as `live_pr_refs_json` above, rather than a hardcoded
# "always stale" rule, so a future change to `gather_tech_debt`'s own ref
# shape would not need this filter rewritten to notice it.
live_td_refs_json="$(jq -c \
  '[.[] | .slug as $s | (.tech_debt // [])[] | ($s + "#" + .ref)]' \
  <<<"$ordered_repos_json" 2>/dev/null || true)"

# --- Requirement 34p's circuit breaker (issue #2789) ---
# Computed once, here, and reused below in this same function and in
# `compute_enabler_eligible_set`: which repo+items have a void-refusal run
# (`void_refusal_streaks`, lib/cycle-state.sh) that has already reached its
# own escalation threshold. An item in this set gets no further re-check from
# either stage — the whole point of the circuit breaker is that the re-check
# itself is what was costing a wasted engagement every time, so computing
# this before the band-eligibility pass below, rather than after, is what
# lets that same pass drop it from every band in one place instead of a
# second, later subtraction. `2` is requirement 34p's own fixed trigger
# ("before paying for a 3rd wasted engagement" — a run of one is still the
# ordinary case every other block already handles); this is not a tunable,
# unlike `crash_loop_after`'s sibling knob, because the cost this bounds is
# not a false-positive rate to trade off, it is "how many times must the
# identical refusal repeat before a human's one-time look is cheaper than a
# third attempt" — a question with one honest answer, not an installation
# preference.
# shellcheck disable=SC2154  # union_log is assigned by agent-cycle.sh before
# this function is called (#771); enabler_assignee likewise, but read with a
# `:-` fallback since a fixture exercising this function in isolation may
# never set it. The same gate 1b-v's escalation filer uses, so exclusion and
# the escalation issue stay paired: with no enabler_assignee configured
# there is nowhere for the escalation to land, so a twice-refused item is
# offered for the ordinary re-check instead of being excluded with no human
# ever asked about it (issue #2806).
if [[ -n "${enabler_assignee:-}" && -s "$union_log" ]]; then
  void_refusal_escalated_json="$(void_refusal_escalation_candidates 2 "$union_log" "$repo_slug_aliases_json")"
  [[ -n "$void_refusal_escalated_json" ]] || void_refusal_escalated_json='[]'
else
  void_refusal_escalated_json='[]'
fi

# --- 3c/3u. Pre-fetched-band eligibility, decided (requirement 3t, issue ---
# --- #310; extended to every other pre-fetched band by requirement 3u, ---
# --- issue #320) ---
# Deferred from step 3 for the same reason 2.2a's back-pressure decision and
# 3b's no-op fingerprint are deferred from their own numbers: the repo loop
# (section 3) attached each repo's pre-fetched bands, claim-filtered, before
# `blocked_json`/`void_json` existed to filter them further. Now that both
# are final — void_json has had every reconciliation pass and its own
# retirement applied — finish the job for every band the Script hands the
# Co-Ordinator whole: drop any entry this repo's own blocked or void record
# names, exactly as exclude_claimed_items already dropped claimed ones.
# `findings`, `review_feedback`, `abandoned_drafts`, `merge_conflicts`,
# `dequeued`, `red_heads`, `landing_refusals`, `human_visibility` and `tech_debt` all get the identical
# second pass `exclude_blocked_or_void_items` first gave `tech_debt` alone
# (issue #310) — there is nothing about that exclusion tech-debt-specific,
# only tech-debt was the band it was first proven on. Every band the repo
# entry carries is in this list but `issues`; a band added to that entry and
# not to this list would keep handing the Co-Ordinator blocked and void
# candidates it has no list left to check them against, which is why
# `test/cycle-state.test.sh` pins the list itself.
#
# `issues` gets its own, narrower pass
# below instead, via `exclude_blocked_or_void_issues`: unlike every other
# band, a blocked issue can carry fresh evidence requirement 18a obliges the
# Co-Ordinator to re-read live, so dropping it here — before that re-read can
# ever happen — would silently retire the mandatory re-check rather than
# apply it (see that function's own comment).
#
# What remains in each band after this block is the Script's own answer to
# "what could the Co-Ordinator actually select from this band" — open,
# unclaimed, unblocked (or, for `issues`, blocked-but-due-a-re-read), not
# void — with no per-item judgement left for it to apply, and no room for a
# verdict like "requires per-item evaluation against blocked/void/claimed
# records" to be true of any of them.
apply_blocked_void_band_exclusions

# The third extract (requirement 3h): what a previous Enabler engagement
# specified for an item nobody had specified well enough to work on. For an
# issue the refinement is a comment and travels in the thread the Co-Ordinator
# already pastes; for every other item type this map is the only place it
# exists, and without it the refinement would be written, the item unblocked,
# and the next work order composed as if nothing had been settled.
refinements_json="$(refinements_map "$union_log" "$repo_slug_aliases_json")"

# A fourth, sibling extract (agent-ops#936, requirement 36d): a tactical
# decision a `decide-tactical` pass took in place of escalating, beside — not
# folded into — `refinements_json` above, since a decision settles a policy
# question rather than supplying a specification; the Refiner is what turns
# one into the other, the same way it would turn a human's own answer on a
# closed escalation into one.
decisions_json="$(decisions_map "$union_log" "$repo_slug_aliases_json")"

# A snapshot for `prefetch_refiner_sources` below, taken before the fifth
# pass's own subtraction — the same reason 35e's `live_pr_refs_json` snapshot
# above is taken before `exclude_blocked_or_void_items`'s (agent-ops#1057,
# confirmed by the Reviewer on PR #2047 after the first attempt skipped this
# snapshot entirely). The Refiner must still see an item `decisions_json`
# names a pending decision for: `compute_refiner_candidates` reaching it is
# the only path that can ever write the unmarked `item-refined` that
# supersedes the decision in `decisions_map`. `prefetch_refiner_sources`
# itself cannot derive `refiner_repos_json` from `ordered_repos_json` after
# the fifth pass below runs — that would withhold the item from the Refiner
# as well as the Co-Ordinator, and with no actor left able to produce the
# `item-refined` that frees it, the item would stay invisible to both
# forever, reopening the "decision reaches no actor at all" hole agent-ops#1049
# closed. Taken here, after the eligibility_band loop above but before this
# pass's own subtraction, so a blocked/void entry is excluded from the
# Refiner's own bands exactly as it already is from the Co-Ordinator's — only
# the decision-pending exclusion itself must not reach this copy.
refiner_prefetch_source_json="$ordered_repos_json"

# A fifth pass, over what the eligibility_band loop above has already settled
# (agent-ops#1057): decisions_json reaches the Refiner only (requirement
# 36d) — the Co-Ordinator is never shown it — so without this, the
# Co-Ordinator can still rank and dispatch an item whose decide-tactical
# decision the Refiner has not yet turned into a specification, for the one
# cycle between compute_refiner_candidates' own early snapshot of
# decisions_json (below) and the Enabler/Refiner cleanup pass that acts on a
# fresh decision. Every band but `issues` gets this: an issue's decision
# travels in the thread the Co-Ordinator already re-reads live (requirement
# 18a), so it can never dispatch a superseded specification the way a
# non-issue item can. A different loop variable than eligibility_band above
# — test/cycle-state.test.sh pins each loop's own band list by a `sed`
# pattern keyed on the loop variable's name, and two loops sharing one name
# would give that pattern two matches.
#
# Gated on `refiner_model` being set at all (the Reviewer's and Enabler's
# finding on PR #2047, after a first version of this pass ran unconditionally):
# only the Refiner ever writes the unmarked `item-refined` that supersedes a
# decision in `decisions_map`, so with no Refiner configured nothing could
# ever lift a withholding this pass applied — permanently, not for one cycle.
# `exclude_decision_pending_items` itself applies the matching per-entry gate
# on the source's own `refinement_policy` (an `exempt` source is never a
# Refiner candidate either, `select(exempt($source) | not)` in
# `refiner_candidate_items`, lib/refinement.sh), so between the two gates this
# pass only ever withholds an entry some actor can later restore — mirroring
# the same two facts `prefetch_refiner_sources`' own Refiner-only pre-fetch
# below already gates its reads on, in this same function.
if [[ -n "${refiner_model:-}" ]]; then
for decision_band in findings review_feedback abandoned_drafts merge_conflicts dequeued red_heads landing_refusals human_visibility tech_debt; do
  while IFS= read -r db_slug; do
    [[ -n "$db_slug" ]] || continue
    db_current="$(jq -c --arg s "$db_slug" --arg f "$decision_band" \
      'map(select(.slug == $s)) | .[0][$f] // []' <<<"$ordered_repos_json" 2>&1)" \
      || { guard_warn "db_current:$db_slug:$decision_band" "$db_current"; db_current='[]'; }
    db_filtered="$(exclude_decision_pending_items "$db_current" "$db_slug" "$decisions_json" "$refinement_policy_json")"
    # $db_filtered on stdin, not --argjson, for the identical reason as the
    # eligibility_band write-back above (requirement 4g, issue #2876).
    db_write="$(jq -nc --arg r "$db_slug" --arg f "$decision_band" \
      'input as $repos | input as $v | $repos | map(if .slug == $r then .[$f] = $v else . end)' \
      <<<"$(printf '%s\n' "$ordered_repos_json" "$db_filtered")" 2>&1)" \
      || { guard_warn "db_write:$db_slug:$decision_band" "$db_write"; db_write=""; }
    # TD-PPagop-26081407: passes test 2 -- a write-back failure logs via
    # guard_warn above (naming the repo and band) and falls back to the
    # unchanged prior aggregate, not a fabricated empty. An `if`, not
    # `[[ ]] && …`: this loop is the final statement of
    # compute_band_eligibility's `refiner_model` branch, so under
    # `set -euo pipefail` a false `&&` here would return 1 from the function
    # itself and abort the cycle (agent-ops#2985 review).
    if [[ -n "$db_write" ]]; then
      ordered_repos_json="$db_write"
    fi
  done < <(jq -r --arg f "$decision_band" \
           '[.[] | select(((.[$f] // []) | length) > 0) | .slug] | unique[]' \
           <<<"$ordered_repos_json" 2>/dev/null || true)
done
fi
}

# refresh_after_decision_veto_sweep — requirement 36e (agent-ops#937,
# agent-ops#1198). Called once from `lib/gather-phase.sh`, immediately after
# `run_decision_veto_sweep` (`lib/decision-veto.sh`) — never reordered ahead
# of it: `record_needs_refinement_block`'s own already-blocked dedup needs
# `blocked_json` current at the moment the sweep runs, which is why the sweep
# itself still runs after `compute_skip_lists`/`compute_band_eligibility`
# rather than before (see that function's own header). What this function
# closes is the gap that ordering otherwise leaves: a veto the sweep re-blocks
# this cycle updates the log, but every set this cycle's own selection reads —
# `blocked_json`, the pre-fetched bands, `decisions_json`, the Enabler's and
# Refiner's own candidate sets — was already computed before the sweep ran,
# so without this refresh the item stays selectable by this same cycle's own
# Co-Ordinator, and the vetoed decision stays handed to this same cycle's own
# Refiner, until the *next* cycle rebuilds them from scratch.
#
# Returns at once, doing no jq work and no GitHub read, unless the sweep
# recorded a *fresh* block this cycle (`decision_veto_blocks_recorded`,
# `lib/decision-veto.sh`, set only on a successful fresh
# `record_needs_refinement_block` call — never on the ordinary
# already-blocked case, which needs no refresh since `blocked_json` already
# carries it). A veto is rare, so every ordinary cycle pays nothing here.
#
# Deliberately narrow: `prefetch_refiner_sources` is not re-run — its two
# reads (`gather_project_review_candidates`, `gather_implementation_plan_candidates`)
# are GitHub reads nothing the sweep did could have changed. Re-running
# `compute_band_eligibility` whole is avoided too, on purpose: its own first
# act snapshots `live_pr_refs_json` off `ordered_repos_json` *before* its
# subtraction loop runs (requirement 35e, issue #1119), and re-snapshotting it
# here, after that loop has already removed every blocked entry, would mark
# every blocked SHA-scoped PR ref stale, permanently — the exact trap
# `apply_blocked_void_band_exclusions` exists to let this function avoid, by
# re-running only the subtraction itself.
refresh_after_decision_veto_sweep() {
  (( ${decision_veto_blocks_recorded:-0} )) || return 0

  blocked_json="$(blocked_items "$union_log" "$repo_slug_aliases_json")"
  apply_blocked_void_band_exclusions
  decisions_json="$(decisions_map "$union_log" "$repo_slug_aliases_json")"
  compute_enabler_eligible_set
  compute_refiner_candidates
}

# compute_enabler_eligible_set — requirements 35a and 35b. Called once from
# `agent-cycle.sh`, immediately after `compute_band_eligibility` (#771).
# Ends by setting `enabler_allowed`, the flag the cleanup trap reads: before
# this point an early exit could not have engaged the Enabler at all.
compute_enabler_eligible_set() {
# --- The Enabler's eligible set (requirements 35a, 35b) ---
# Which repos' open issues this cycle can see, taken from the source-state
# digests of the repos that sampled cleanly. It is how "is that escalation issue
# still open?" gets answered without a `gh` call per escalation — the digest was
# fetched for the fingerprint anyway. A repo absent from it is one this cycle did
# not read cleanly, or did not look at (`--repo`), and its escalations are
# treated as possibly still open.
# shellcheck disable=SC2154  # source_states_json is assigned by
# gather_ordered_repos (lib/candidate-gather.sh, #771), called above.
open_issues_json="$(jq -c '[.[] | select(.ok == true)
                            | {key: .slug, value: [(.issues // [])[] | .n]}]
                           | from_entries' <<<"$source_states_json" 2>/dev/null || true)"
[[ -n "$open_issues_json" ]] || open_issues_json='{}'

enabler_eligible_json="$(enabler_eligible_items "$union_log" \
  "$enabler_after_coordinator_cycles" "$enabler_recheck_hours" "$open_issues_json" \
  "" "$refinement_after_coordinator_cycles" "$repo_slug_aliases_json")"

# Issue #238's third acceptance: a blocked `merge-conflicts`/`dequeued`/
# `red-heads`/`abandoned-drafts` item's ref is scoped to the head SHA it was
# detected at (requirements 3e, 3g, 3z, 3aa) precisely so a later push mints
# a fresh ref that
# no old block covers — but the old ref itself is never cleared, only
# superseded, so without this filter it would sit `enabler_eligible` forever,
# costing a full engagement every time its recheck clock came round only to be
# voided as stale (as happened to `pr-205-conflict-305ca060016d`, claimed and
# voided three minutes later). This cycle's own fresh
# `merge_conflicts`/`dequeued`/`red_heads`/`abandoned_drafts` arrays —
# snapshotted into
# `live_pr_refs_json` by `compute_band_eligibility` above, before its own
# subtraction loop removes every blocked entry from those same bands in
# `ordered_repos_json` (requirement 35e, issue #1119) — are the current truth
# for every PR still in any of those states; a SHA-scoped ref absent from them
# has been superseded (a newer push), resolved, or requeued, either way stale.
# Only refs shaped `pr-<n>-conflict-<sha>`/`pr-<n>-superseded-<sha>`/
# `pr-<n>-dequeued-<sha>`/`pr-<n>-redhead-<sha>`/`pr-<n>-abandoned-<sha>` are
# tested — the
# merge-conflicts gather mints the first two (requirement 3g), both scoped to
# the same head SHA, so both go stale the same way, and a refused supersession
# void is recorded blocked under the second (requirement 32a) exactly as a
# refused conflict void is under the first. `pr-<n>-dequeued-<sha>` (the
# gather-dequeued.sh gather, requirement 3z) and `pr-<n>-redhead-<sha>` (the
# gather-red-heads.sh gather, requirement 3aa) both go stale the identical
# way: a
# fresh push (a fix, or anyone else's) or a re-queue/resettle mints no *new*
# ref this
# script would test — it simply stops appearing in `dequeued`/`red_heads`,
# which is what
# "absent from the live set" already means. Every other blocked item kind (a
# tech-debt id, an issue number, a review-feedback round) has no such
# re-detectable "current" state to compare against, and
# `test` on a plain id or number simply never matches the pattern. A jq
# failure leaves the set unfiltered: this is a cost saving, never the
# correctness gate (the Enabler still voids a stale item it does reach).
# An *empty* live set and a *failed* derivation of one are opposite facts, and
# only the guard below keeps them apart. Empty-on-success is meaningful — no PR
# is in either state this cycle, so every SHA-scoped ref really is superseded or
# resolved — but a jq failure knows nothing about any PR, and feeding its result
# in as an empty set would mark every eligible conflict/abandoned ref stale and
# drop the lot: maximal filtering, the exact opposite of the unfiltered
# degradation the comment above and requirement 35e both promise. Failure alone
# yields the empty *string* (jq prints nothing to stdout on error, and prints
# `[]` at minimum on success), so testing for it skips the filter outright.
#
# `as $repo`/`as $item` before piping into `$live`: `|` rebinds `.` to its
# right-hand side for everything downstream, `$live` included, so reading
# `.repo`/`.item` *after* `$live |` would read them off the live-refs array
# instead of off the eligible entry — jq has no other way to hold onto the
# outer `.` across a nested pipe.
#
# `landing-refusal` (requirement 53) has no arm in the pattern below: its ref
# is scoped to the unreconciled comment ids, not a head SHA, so it cannot
# reuse this SHA-shaped test as written and would need its own live-set
# comparison against `landing_refusals` if extended here. This is the cost
# saving above, never the correctness gate, so the omission only means a
# stale landing-refusal ref pays for a full Enabler re-check rather than
# being pre-filtered; tracked alongside this source's other deferred parity
# questions (issue #1481).
#
# A `TD-<scope>-<id>` ref is tested the identical way, against
# `live_td_refs_json` above (issue #1699): a *live* tech-debt id — an ordinary
# issue number, gathered fresh into the `tech_debt` band every cycle — is not
# this shape at all and so never matches the pattern below, and stays exempt
# for the same reason an issue number or a review-feedback round does, below.
# A *retired pre-migration register ref* is this shape, and unlike those, it
# does have a re-detectable "current" state to compare against: "absent from
# every live band", the fact `live_td_refs_json`'s own comment establishes.
# That is the whole distinction — a live tech-debt id's ref shape simply never
# reaches this filter, while a retired ref's shape always does and always
# resolves the same way, forever, until a human clears the marker itself.
#
# Every other blocked item kind — a plain issue number, a review-feedback
# round — still has no such re-detectable "current" state to compare against,
# and `test` on either simply never matches either pattern below.
stale_enabler_refs_json='[]'
[[ -z "$live_pr_refs_json" || -z "$live_td_refs_json" ]] || { stale_enabler_refs_json="$(jq -c \
  --argjson live_pr "$live_pr_refs_json" --argjson live_td "$live_td_refs_json" \
  --arg pr_re "$PR_REF_LIVENESS_RE" '
  [ .[] | (.repo // "") as $repo | (.item // "") as $item
        | select(
            (($item | test($pr_re))
             and (($live_pr | index($repo + "#" + $item)) == null))
            or
            (($item | test("^TD-[A-Za-z0-9]+-[0-9]+$"))
             and (($live_td | index($repo + "#" + $item)) == null))
          ) ]
  ' <<<"$enabler_eligible_json" 2>&1)" \
  || { guard_warn "stale_enabler_refs_json" "$stale_enabler_refs_json"; stale_enabler_refs_json='[]'; }; }
stale_enabler_refs_n="$(jq 'length' <<<"$stale_enabler_refs_json" 2>&1)" \
  || { guard_warn "stale_enabler_refs_n" "$stale_enabler_refs_n"; stale_enabler_refs_n=0; }
if [[ "$stale_enabler_refs_n" != "0" ]]; then
  # An *object* payload ({skipped: [...]}), never the bare array: log_event's
  # envelope merge can only add objects, and the bare-array form of this exact
  # line is what crash-looped the fleet on 2026-08-13 (issue #361).
  log_event "enabler-stale-refs-skipped" "$(jq -c '{skipped: [.[] | {repo, item}]}' <<<"$stale_enabler_refs_json")"
  enabler_eligible_json="$(jq -c --argjson stale "$stale_enabler_refs_json" '
    ($stale | map((.repo // "") + "#" + (.item // ""))) as $staleset
    | [ .[] | (.repo // "") as $repo | (.item // "") as $item
            | select(($staleset | index($repo + "#" + $item)) == null) ]
    ' <<<"$enabler_eligible_json" 2>/dev/null || printf '%s' "$enabler_eligible_json")" # TD-PPagop-26081407: passes test 2 -- falls back to the unchanged prior aggregate, not a fabricated empty
fi

# --- Which repo+shape pairs this cycle's gathers can actually speak for, ---
# --- and what they actually saw (issue #2853; corrected by its own review ---
# --- round, PR #3312) -------------------------------------------------------
# `live_pr_refs_json` (used by requirement 35e's filter above) is a flat read
# of `ordered_repos_json`'s four PR bands, which by the time this function
# runs have already been through `exclude_claimed_prs` (lib/candidate-
# gather.sh) — a ref another node holds the PR-keyed claim on is absent from
# those bands even though the gather itself saw it alive. Requirement 35e's
# filter can afford that: mistaking a claimed-but-live ref for a stale one
# costs it one cycle of Enabler eligibility, and the next cycle re-decides
# from nothing. The retirement below writes a durable `unblocked`, so reading
# the same post-exclusion snapshot there would durably clear a block on a ref
# that is neither superseded nor stale, merely claimed — exactly what PR
# #2437 (this issue's own evidence) would hit on every cycle a peer node held
# its claim. So the retirement reads a second, separate snapshot,
# `live_pr_refs_raw_json`, built below from each gather's own pre-exclusion
# output file — never from `ordered_repos_json` — so a claim taken elsewhere
# cannot be mistaken for the PR going away.
#
# Both snapshots key off the same per-gather `$cycle_dir/<source>-<safe>.ok`
# marker, the same evidence `void_liveness_actioned` (lib/void-liveness.sh)
# gates the void side of these same shapes on, and under the same rule: a
# repo+shape with no marker **decides nothing**. Each marker is written only
# where that gather produced a valid array *and* said nothing on stderr,
# which is what distinguishes "empty because there is nothing" from "empty
# because it could not look" — and each marker's sibling `$cycle_dir/<source>-
# <safe>.json` file (written by the same `gather_*` function in lib/
# candidate-select.sh, before `exclude_claimed_prs` ever runs) is exactly the
# raw array `live_pr_refs_raw_json` reads its refs from.
#
# Read independently here rather than by reusing `void_liveness_gather_json`'s
# own `{ok, ids}` map, which is the right shape but is built inside
# `if (( void_retire_after_days > 0 ))` (lib/candidate-gather.sh) — an
# installation that has switched void retirement off, as this one has
# (agent-cycle.sh defaults it to `0`), never populates it, and a retirement
# gating on it would silently never fire. Hoisting that build out of its guard
# would also disturb `test/void-retire-wiring.test.sh`'s own lifted snippet of
# it; this map reads the identical marker files, so the two stay one source of
# truth in substance.
#
# `conflict` and `superseded` are both minted by
# scripts/gather-merge-conflicts.sh, so its one marker (and its one raw
# `merge-conflicts-<safe>.json`) licenses the pair — exactly as
# `VOID_LIVENESS_MERGE_CONFLICT_RE` already pairs them.
pr_ref_gather_ok_json='[]'
live_pr_refs_raw_json='[]'
while IFS= read -r prg_slug; do
  [[ -n "$prg_slug" ]] || continue
  prg_safe="${prg_slug//\//_}"
  prg_pairs=()
  for prg_entry in "merge-conflicts:conflict,superseded" "dequeued:dequeued" \
                   "red-heads:redhead" "abandoned-drafts:abandoned"; do
    prg_source="${prg_entry%%:*}"
    [[ -f "$cycle_dir/$prg_source-$prg_safe.ok" ]] || continue
    IFS=',' read -r -a prg_shapes <<<"${prg_entry#*:}"
    for prg_shape in "${prg_shapes[@]}"; do
      prg_pairs+=("$prg_slug|$prg_shape")
    done
    [[ -f "$cycle_dir/$prg_source-$prg_safe.json" ]] || continue
    live_pr_refs_raw_json="$(jq -c --arg s "$prg_slug" --argjson acc "$live_pr_refs_raw_json" \
      '$acc + [.[] | $s + "#" + .ref]' "$cycle_dir/$prg_source-$prg_safe.json" 2>/dev/null \
      || printf '%s' "$live_pr_refs_raw_json")"
  done
  (( ${#prg_pairs[@]} )) || continue
  pr_ref_gather_ok_json="$(printf '%s\n' "${prg_pairs[@]}" \
    | jq -Rc --argjson acc "$pr_ref_gather_ok_json" -s '$acc + (split("\n") | map(select(length > 0)))' \
      2>/dev/null || printf '%s' "$pr_ref_gather_ok_json")"
done < <(jq -r '.[].slug' <<<"$ordered_repos_json" 2>/dev/null || true)

# --- Superseded SHA-scoped PR-ref blocks retire outright (issue #2853) ---
# The filter above only ever narrows *this cycle's* Enabler-eligible set, and
# only for a ref old enough to have reached eligibility at all
# (`enabler_eligible_items`'s own threshold/recheck gate) — a block that is
# superseded the moment it is minted stays sitting in `open_blocked_items`
# (the Co-Ordinator's skip list, the dashboard's Blocked table) until some
# later cycle happens to re-check it, which for a merge-conflict/abandoned-
# draft/dequeued/red-head/supersession block that keeps getting re-pushed may
# never come: PR #2437 alone had accumulated 7+ such refs with no path back
# out of the blocked set.
#
# This is the durable half that filter has no mechanism for: every blocked
# item of the same five SHA-scoped shapes, tested the same liveness way as
# requirement 35e's filter but against `live_pr_refs_raw_json` rather than
# `live_pr_refs_json` (see the comment above `pr_ref_gather_ok_json`'s own
# loop for why those two snapshots must differ here), and read off
# `blocked_json` (the raw, unthresholded open-blocked set requirement 34
# defines) rather than off `enabler_eligible_json`, so a ref superseded a
# moment after it was recorded retires just as readily as one the Enabler had
# already queued to re-examine. Retiring a block wrongly is *not* cheap the
# way requirement 35e's own misjudgement is, which is why the liveness test
# is gated on `pr_ref_gather_ok_json` above rather than taken at face value:
# the next fresh gather re-mints a still-current ref into its band, but
# nothing re-mints the *block*, which only reappears once another engagement
# has failed again. So a wrong clearance is paid for with a full rediscovery
# engagement on the very item the block existed to stop being selected, plus
# the loss of requirement 35a's clock and any `void_refusal_streaks` run the
# item had accumulated — not with "one rediscovered block".
#
# The `unblocked` event is logged (never `item-void` — see `lib/work-gone.sh`'s
# header for why a reversible clearance is not a void) and, like every other
# same-cycle clearance `lib/candidate-gather.sh`'s sibling sweeps already make,
# appended onto `$union_log` itself rather than left in `$log_file` alone to
# fold back in next cycle: `refresh_after_decision_veto_sweep` above re-derives
# `blocked_json` straight off `$union_log` later this same cycle, and without
# the append that re-derivation would resurrect every block just retired here.
# The retirement does not reach this cycle's own readers otherwise — both
# `enabler_eligible_json` above and the `blocked_json` that
# `coordinator_blocked_view` (lib/gather-phase.sh) hands the Co-Ordinator were
# settled before this point and are not recomputed — so a block retired here
# leaves the Co-Ordinator's skip list from the next cycle on. That is the whole
# of the intended effect: the durability is the fix, not the timing, since what
# #2853 reports is refs that never leave the blocked set at all.
# Skipped on --dry-run, the same as every other durable log write a dry run
# must not leave behind.
#
# Gated per repo *and* per shape on `pr_ref_gather_ok_json` above: absence
# from `live_pr_refs_raw_json` is evidence of supersession only for a
# repo+shape whose own gather succeeded this cycle, and is no evidence at all
# otherwise. A blocked ref whose gather did not report in is simply left
# standing until a cycle whose gather does — the retirement is a durability
# fix, never a promptness one, so deciding nothing for a cycle costs nothing
# #2853 was about, whereas deciding wrongly costs a whole rediscovery
# engagement.
# The shape is read off the ref itself (`pr-<n>-<shape>-<sha>`, so the
# second-to-last `-`-separated field) rather than re-listing the five
# alternatives a second time; `test($pr_re)` has already proved it is one of
# them before the lookup runs.
if ! (( DRY_RUN )); then
  blocked_pr_ref_superseded_json='[]'
  [[ -z "$live_pr_refs_raw_json" ]] || { blocked_pr_ref_superseded_json="$(jq -c \
    --argjson live_pr "$live_pr_refs_raw_json" --argjson gather_ok "$pr_ref_gather_ok_json" \
    --arg pr_re "$PR_REF_LIVENESS_RE" '
    [ .[] | (.repo // "") as $repo | (.item // "") as $item
          | select(($item | test($pr_re))
                   and (($gather_ok
                         | index($repo + "|" + (($item | split("-"))[-2]))) != null)
                   and (($live_pr | index($repo + "#" + $item)) == null))
          | {repo: $repo, item: $item} ]
    ' <<<"$blocked_json" 2>&1)" \
    || { guard_warn "blocked_pr_ref_superseded_json" "$blocked_pr_ref_superseded_json"; blocked_pr_ref_superseded_json='[]'; }; }
  blocked_pr_ref_superseded_n="$(jq 'length' <<<"$blocked_pr_ref_superseded_json" 2>&1)" \
    || { guard_warn "blocked_pr_ref_superseded_n" "$blocked_pr_ref_superseded_n"; blocked_pr_ref_superseded_n=0; }
  if [[ "$blocked_pr_ref_superseded_n" != "0" ]]; then
    bprs_log_lines_before="$(wc -l < "$log_file" 2>&1)" \
      || { guard_warn "bprs_log_lines_before" "$bprs_log_lines_before"; bprs_log_lines_before=0; }
    while IFS= read -r bprs_cleared; do
      [[ -n "$bprs_cleared" ]] || continue
      # `by: "superseded"` distinguishes this from every other `unblocked`
      # reason this pipeline already writes (`label-removed`, `refined`,
      # `work-gone`, `dependency-resolved`, the Co-Ordinator's and Enabler's
      # own).
      log_event "unblocked" "$(jq -c '{item: .item, repo: .repo, by: "superseded"}' <<<"$bprs_cleared")"
    done < <(jq -c '.[]' <<<"$blocked_pr_ref_superseded_json" 2>/dev/null || true)
    tail -n "+$(( bprs_log_lines_before + 1 ))" "$log_file" >> "$union_log" 2>/dev/null || true
  fi
fi

# --- Open-`Blocked-by:`-reference exclusion (requirement 34j's own ---
# --- convention, applied to Enabler eligibility; issue #2593, #2603) ---
# A blocked candidate whose own GitHub thread (body or any comment) named a
# `Blocked-by: #N` reference that is still open is dropped from this cycle's
# eligible set: requirement 34j's `dependency_clearances`
# (lib/candidate-gather.sh) already clears the block itself, mechanically,
# the instant every reference the thread names closes, so an Enabler
# engagement reaching such a candidate first can only re-derive the same
# `still-blocked` verdict the thread already states — a full engagement of
# the most expensive model in the system spent re-deriving a conclusion the
# dependency gate already tracks (observed on item `2581`, blocked on the
# still-open `#2565`, issue #2593).
#
# The first version of this filter (issue #2593) re-derived that verdict
# itself: it read each eligible candidate's own thread out of a pre-
# subtraction snapshot of `ordered_repos_json`'s `issues`/`tech_debt` bands,
# re-parsed it for a `Blocked-by:` line with `dependency_refs`
# (lib/dependency-gate.sh), and tested each reference against
# `open_issues_json` itself. That could never fire on its own target class
# (agent-ops#2603): scripts/gather-issues.sh and scripts/gather-tech-debt.sh
# already drop a candidate naming a still-open `Blocked-by:` reference at
# gather time (requirement 34j, `issue_blocked_by_ref`,
# lib/issue-prefetch.sh), live, right there — so a candidate in exactly the
# shape this filter exists to catch was never present in either band for the
# snapshot to carry forward. Both gathers report the drop and its reason —
# `{number, reason: "blocked-by: <ref>"}` — in their own `excluded` sidecar
# array (`issues_excluded`, and, since #2603, `tech_debt_excluded`), neither
# of which the blocked/void subtraction below ever touches (it only ever
# rewrites the `issues`/`tech_debt` bands themselves, never their `_excluded`
# siblings) — so reading them needs no pre-subtraction snapshot the way
# requirement 35e's own `live_pr_refs_json`/`live_td_refs_json` do, and,
# because the live check that produced them already resolved every reference
# against its own actual repo directly (a plain `gh api` read, not a local
# digest lookup), this reuse also drops the first version's own cross-repo
# fail-safe trap: a reference naming a repo absent from `open_issues_json`
# used to read as still-open forever, even once closed, purely because that
# digest never carried the repo at all. No fresh `gh` call is made by this
# filter either way.
# A repo whose `issues` gather degraded this cycle (`gather_issues_excluded`
# returned `null`) folds to the identical `issues_excluded: []` a repo that
# gathered cleanly with nothing excluded gets (requirement 33's own
# "Co-Ordinator's own runtime input is unaffected either way" contract) — so
# `ordered_repos_json`'s own `.issues_excluded` cannot tell "nothing excluded"
# apart from "unknown" (issue #2678). `degraded_issues_excluded_json`
# (lib/candidate-gather.sh) is the side channel that can: the list of repo
# slugs whose issues gather degraded this very cycle. For exactly those
# repos, the still-open `Blocked-by:` reading falls back to
# `latest_issues_excluded_json`'s own carried-forward reading (the most
# recent `issues-excluded` event logged for that repo, requirement 33) rather
# than a blank slate — stale in the safe direction only: if the dependency
# has since closed, `dependency_clearances` clears the block mechanically on
# the next healthy cycle, so the only cost of a stale reading is one cycle's
# delay engaging the Enabler, against a whole engagement of the most
# expensive model otherwise. A repo this cycle's gather never walked at all,
# or one whose issues gather never degraded, is untouched: `.issues_excluded`
# off `ordered_repos_json` decides exactly as before. `tech_debt_excluded`
# has no equivalent carried-forward reading yet (no `tech-debt-excluded`
# event is logged, issue #2606) and keeps the existing "unknown is never
# gone" behaviour on a degraded tech-debt gather.
still_blocked_by_json='[]'
[[ -z "$ordered_repos_json" ]] || still_blocked_by_json="$(jq -c \
  --argjson degraded "${degraded_issues_excluded_json:-[]}" \
  --argjson latest "${latest_issues_excluded_json:-{\}}" '
  [.[] | .slug as $s
       | ( (if ($degraded | index($s)) != null
            then ($latest[$s] // [])
            else (.issues_excluded // [])
            end)
           + (.tech_debt_excluded // []) )[]
       | select((.reason // "") | startswith("blocked-by: "))
       | {repo: $s, item: (.number | tostring)}]
  ' <<<"$ordered_repos_json" 2>/dev/null || true)"
[[ -n "$still_blocked_by_json" ]] || still_blocked_by_json='[]'

# A candidate whose repo this cycle's own gather did not walk fresh — so
# neither `_excluded` array carries anything for it at all — decides nothing
# and is left eligible, the same "unknown is never gone" rule
# `dependency_clearances` itself observes: it simply has no entry in
# `still_blocked_by_json` to match.
open_blocked_by_json='[]'
while IFS=$'\t' read -r obd_orig_repo obd_item; do
  [[ -n "$obd_orig_repo" && -n "$obd_item" ]] || continue
  # The candidate's own repo is resolved through the alias map before the
  # lookup, exactly as requirement 35a's own escalation-issue lookup resolves
  # its repo (agent-ops#2064): `still_blocked_by_json` is keyed by
  # `ordered_repos_json`'s own `.slug`, always a repo's *current* configured
  # slug, while a block can be logged under whichever slug the repo had at
  # the time.
  obd_repo="$(jq -rn --arg r "$obd_orig_repo" --argjson a "$repo_slug_aliases_json" '$a[$r] // $r' \
    2>/dev/null || printf '%s' "$obd_orig_repo")"
  if jq -e --arg r "$obd_repo" --arg i "$obd_item" \
       'any(.[]; .repo == $r and .item == $i)' <<<"$still_blocked_by_json" >/dev/null 2>&1; then
    # The candidate's *original* repo string, not the canonicalised one used
    # for the lookup above: the final subtraction below matches against
    # `enabler_eligible_json`'s own `.repo` field verbatim, which is recorded
    # under whichever slug the block itself was logged under.
    open_blocked_by_json="$(jq -c --arg r "$obd_orig_repo" --arg i "$obd_item" '. + [{repo: $r, item: $i}]' \
      <<<"$open_blocked_by_json" 2>/dev/null || printf '%s' "$open_blocked_by_json")"
  fi
done < <(jq -r '.[] | [(.repo // ""), (.item // "")] | @tsv' <<<"$enabler_eligible_json" 2>/dev/null || true)
open_blocked_by_n="$(jq 'length' <<<"$open_blocked_by_json" 2>/dev/null || printf 0)"
[[ "$open_blocked_by_n" =~ ^[0-9]+$ ]] || open_blocked_by_n=0
if (( open_blocked_by_n > 0 )); then
  # An *object* payload, for the same reason the stale-ref skip above is one
  # (issue #361): log_event's envelope merge can only add objects.
  log_event "enabler-open-blocked-by-skipped" "$(jq -c '{skipped: [.[] | {repo, item}]}' <<<"$open_blocked_by_json")"
  enabler_eligible_json="$(jq -c --argjson skip "$open_blocked_by_json" '
    ($skip | map((.repo // "") + "#" + (.item // ""))) as $skipset
    | [ .[] | (.repo // "") as $repo | (.item // "") as $item
            | select(($skipset | index($repo + "#" + $item)) == null) ]
    ' <<<"$enabler_eligible_json" 2>/dev/null || printf '%s' "$enabler_eligible_json")" # TD-PPagop-26081407: passes test 2 -- falls back to the unchanged prior aggregate, not a fabricated empty
fi

# --- Requirement 34p's circuit breaker, applied to the Enabler's own ---
# --- eligible set (issue #2789) ---
# `void_refusal_escalated_json` (computed once, above in
# `compute_band_eligibility`, before this function's own loops run) is the
# same set the Co-Ordinator's own bands already dropped. The Enabler needs
# its own subtraction here, separate from that one: requirement 35a's whole
# premise is that the Enabler re-examines blocked items the Co-Ordinator
# cannot touch, so an item excluded from every Co-Ordinator band is exactly
# the kind of thing that would otherwise still reach the Enabler on its own
# schedule — and a fresh Enabler engagement re-deriving "this is already
# done" and being refused by the same corroboration bar is the identical
# wasted engagement requirement 34p exists to stop paying for, just paid by
# the more expensive stage instead of the cheaper one.
void_refusal_escalated_n="$(jq 'length' <<<"${void_refusal_escalated_json:-[]}" 2>/dev/null || printf 0)"
[[ "$void_refusal_escalated_n" =~ ^[0-9]+$ ]] || void_refusal_escalated_n=0
if (( void_refusal_escalated_n > 0 )); then
  log_event "enabler-void-refusal-escalated-skipped" "$(jq -c '{skipped: [.[] | {repo, item}]}' <<<"$void_refusal_escalated_json")"
  enabler_eligible_json="$(jq -c --argjson skip "$void_refusal_escalated_json" '
    ($skip | map((.repo // "") + "#" + ((.item // "") | tostring))) as $skipset
    | [ .[] | (.repo // "") as $repo | ((.item // "") | tostring) as $item
            | select(($skipset | index($repo + "#" + $item)) == null) ]
    ' <<<"$enabler_eligible_json" 2>/dev/null || printf '%s' "$enabler_eligible_json")" # TD-PPagop-26081407: passes test 2 -- falls back to the unchanged prior aggregate, not a fabricated empty
fi

# --- Stale-expensive-gather-cache live re-check (issue #2709) --------------
# `still_blocked_by_json` above answers "did the cached issues_excluded/
# tech_debt_excluded sidecar report this candidate as naming a still-open
# Blocked-by: reference" — sound only when that sidecar was built from a
# gather run *this* cycle. On every cycle where the candidate's repo is not
# `expensive_gather_slug` (lib/candidate-gather.sh, requirement 48), both
# sidecars are instead replayed from `expensive_gather_cache_load`, so a
# `Blocked-by:` line posted to the candidate's own thread after that cache's
# own `gathered_at` is invisible to the filter above for the whole gather
# rotation — exactly the window during which the marker crosses the Enabler
# threshold (observed on item `2693`: blocked and commented `Blocked-by:
# #2684` at 11:00Z, five minutes after a 10:53Z cache write, reaching the
# Enabler across four subsequent cycles before the repo's own next fresh
# gather).
#
# Falling back to `latest_issues_excluded_json` (requirement 33's own
# carried-forward reading, already consulted above for a repo whose gather
# merely *degraded*) would still miss this: that reading is only ever as
# fresh as the last logged `issues-excluded` event, which can itself predate
# the comment. Instead, this narrows to the one class of candidate that can
# actually flip the verdict: an eligible candidate whose repo's
# `ordered_repos_json` entry reports `expensive_gather.fresh == false` with
# a non-empty `expensive_gather.gathered_at` to compare against — the
# thread may have moved since that cache was written, and neither sidecar
# could ever have seen it either way. An entry with no `expensive_gather`
# stamp at all reads as fresh, the same convention `issues_by_repo_json`
# (lib/candidate-gather.sh) already observes, so it is left alone here too.
#
# For just that narrow repo-stale set — never every eligible candidate,
# which is exactly what issue #2603 removed for cost and must not come
# back — the candidate's own `updated_at` is read live (one `gh` call per
# candidate) and compared against the repo's own `gathered_at`: `updated_at`
# moves on any body edit or new comment, so this is an exact test of "the
# thread changed after the cache was written", not a proxy for it. The
# narrow set's own live thread (body plus comments) is re-read directly and
# tested with the identical `dependency_refs`/`issue_blocked_by_ref`
# (lib/dependency-gate.sh, lib/issue-prefetch.sh) the gathers themselves use
# at gather time, but only for the subset `updated_at` says has actually
# moved — paying the one cheap call per repo-stale candidate to avoid the
# heavier body+comments read on the rest. An earlier version of this gate
# compared the candidate's own `blocked_ts` (`ENABLER_ELIGIBLE_JQ`,
# lib/cycle-state.sh) to `gathered_at` instead — sound only when a
# `Blocked-by:` line is posted at the moment of blocking, and blind to one
# added to an already-blocked item's thread afterwards (a human edit, a
# later stage's recheck): issue #2720.
#
# Narrowed once more, to an `.item` that is a bare issue number: that is the
# only shape either sidecar ever reports on (both are keyed by `.number`, off
# the `issues` and `tech_debt` bands), and it is the only shape
# `repos/<slug>/issues/<item>` can resolve. A surviving `pr-<n>-conflict-<sha>`
# claim, a `review-feedback` round or a `review-<date>-R-NN` finding would
# otherwise spend two unconditional 404s apiece here for a question that has
# no answer either way — live API spend in the one place this design is
# explicitly rationed. (A `TD-<scope>-<id>` ref never reaches this far:
# requirement 35e's own stale-ref pass always drops it first.)
stale_gather_candidates_json='[]'
[[ -z "$ordered_repos_json" ]] || stale_gather_candidates_json="$(jq -c \
  --argjson eligible "$enabler_eligible_json" \
  --argjson aliases "$repo_slug_aliases_json" '
  def canon_repo($r): ($aliases[$r] // $r);
  ([ .[] | {key: .slug,
            value: {fresh: (if .expensive_gather.fresh == null then true else .expensive_gather.fresh end),
                    gathered_at: (.expensive_gather.gathered_at // "")}} ]
   | from_entries) as $repomap
  | [ $eligible[]
      | . as $e
      | (canon_repo($e.repo // "")) as $crepo
      | ($repomap[$crepo]) as $r
      | select($r != null and $r.fresh == false and $r.gathered_at != ""
               and (($e.item // "") | test("^[0-9]+$")))
      | {repo: ($e.repo // ""), canon_repo: $crepo, item: ($e.item // ""), gathered_at: $r.gathered_at} ]
  ' <<<"$ordered_repos_json" 2>/dev/null || true)"
[[ -n "$stale_gather_candidates_json" ]] || stale_gather_candidates_json='[]'

stale_gather_live_checked_json='[]'
while IFS=$'\t' read -r sglr_orig_repo sglr_canon_repo sglr_item sglr_gathered_at; do
  [[ -n "$sglr_orig_repo" && -n "$sglr_canon_repo" && -n "$sglr_item" ]] || continue
  # One cheap live read per candidate in the repo-stale set above, to test
  # the exact fact requirement 35g needs (has this thread moved since the
  # cache was written) before paying for the heavier body+comments read
  # below. A read that fails or returns nothing is treated the same as an
  # unreadable thread elsewhere in this block: left alone, never excluded.
  sglr_updated_at="$(gh api "repos/$sglr_canon_repo/issues/$sglr_item" --jq '.updated_at // ""' 2>/dev/null || true)"
  [[ -n "$sglr_updated_at" && "$sglr_updated_at" > "$sglr_gathered_at" ]] || continue
  sglr_thread="$(gh api "repos/$sglr_canon_repo/issues/$sglr_item" --jq '.body // ""' 2>/dev/null || true)"
  # `per_page=100` *and* `--paginate`, never the bare path: REST's own default
  # is the *first* 30 comments ascending by `created_at`, and a `Blocked-by:`
  # line sits at the end of a thread, not its start — the pipeline posts it at
  # the moment it records the block, which is the very thing the `updated_at >
  # gathered_at` gate above selects for. A bare read of this repository's own
  # PR #2437 (35 comments) returns 30 and drops the four newest days of it, so
  # on any thread past 30 comments the filter would be searching a window that
  # cannot contain the line it exists to find. This is the identical direction
  # `lib/issue-prefetch.sh`'s own header rules out for the gather walk
  # (`comments(last:100)`, "clarifications and corrected requirements
  # accumulate at the end of a thread, not its start"); reading the whole
  # thread settles the direction question rather than reversing it, and stays
  # one call for any thread of 100 or fewer. `--jq` runs per page under
  # `--paginate`, so each page contributes its own joined block to the text
  # `dependency_refs` then scans — concatenation is all this needs.
  sglr_thread="$sglr_thread"$'\n'"$(gh api "repos/$sglr_canon_repo/issues/$sglr_item/comments?per_page=100" \
    --paginate --jq '[.[].body // ""] | join("\n")' 2>/dev/null || true)"
  sglr_ref="$(issue_blocked_by_ref "$sglr_canon_repo" "$sglr_item" "$sglr_thread")"
  [[ -n "$sglr_ref" ]] || continue
  stale_gather_live_checked_json="$(jq -c --arg r "$sglr_orig_repo" --arg i "$sglr_item" \
    '. + [{repo: $r, item: $i}]' <<<"$stale_gather_live_checked_json" 2>/dev/null \
    || printf '%s' "$stale_gather_live_checked_json")"
done < <(jq -r '.[] | [(.repo // ""), (.canon_repo // ""), (.item // ""), (.gathered_at // "")] | @tsv' \
  <<<"$stale_gather_candidates_json" 2>/dev/null || true)
stale_gather_live_checked_n="$(jq 'length' <<<"$stale_gather_live_checked_json" 2>/dev/null || printf 0)"
[[ "$stale_gather_live_checked_n" =~ ^[0-9]+$ ]] || stale_gather_live_checked_n=0
if (( stale_gather_live_checked_n > 0 )); then
  # The identical `enabler-stale-refs-skipped` event the sibling
  # `stale_enabler_refs_json` mechanism above already logs under (issue
  # #2709's own "Logging" instruction): same `{skipped: [{repo, item}, ...]}`
  # shape, not a new event name.
  log_event "enabler-stale-refs-skipped" "$(jq -c '{skipped: [.[] | {repo, item}]}' <<<"$stale_gather_live_checked_json")"
  enabler_eligible_json="$(jq -c --argjson skip "$stale_gather_live_checked_json" '
    ($skip | map((.repo // "") + "#" + (.item // ""))) as $skipset
    | [ .[] | (.repo // "") as $repo | (.item // "") as $item
            | select(($skipset | index($repo + "#" + $item)) == null) ]
    ' <<<"$enabler_eligible_json" 2>/dev/null || printf '%s' "$enabler_eligible_json")" # TD-PPagop-26081407: passes test 2 -- falls back to the unchanged prior aggregate, not a fabricated empty
fi

# Past this line the exit trap may engage the Enabler: every input it needs now
# exists, so `maybe_run_enabler`'s own guards are all that stand between this
# cycle and an engagement. Before it, an early exit could not have one.
enabler_allowed=1
}

# prefetch_refiner_sources — requirement 3y (TD-PPagop-26081307). Called once
# from `agent-cycle.sh`, after the Enabler set and before the Refiner's own
# candidate set (#771).
prefetch_refiner_sources() {
# --- Refiner-only pre-fetch: project-review and implementation-plan
# (requirement 3y; TD-PPagop-26081307) ---
# `ordered_repos_json` — the Co-Ordinator's own input — never gains these two
# arrays: the Co-Ordinator keeps reading `reviews/…` and the plan document
# live (prompts/coordinator.md's "Project-review recommendations" and
# "implementation-plan" bullets). `refiner_repos_json` is a separate copy,
# augmented per repo only where the read is worth paying for: this installation
# has a Refiner at all (`refiner_model` — `maybe_run_refiner`'s own first guard,
# so with it empty every read here buys an array no engagement can ever spend),
# the repo's own `sources` lists the source *and* `refinement_policy` for it is
# not exempt (nothing would ever read an exempt source's candidates), and for
# `implementation-plan`, only where `implementation_plan_path` is configured
# (the same startup guard that requires it already refused to run otherwise).
#
# Seeded from `refiner_prefetch_source_json` (`compute_band_eligibility`
# above), never from `ordered_repos_json` directly: by the time this function
# runs, `ordered_repos_json` has already had `compute_band_eligibility`'s own
# fifth pass applied, withholding every item `decisions_json` names a pending
# decision for (agent-ops#1057) — exactly the items `compute_refiner_candidates`
# below must still be able to see, since reaching the Refiner is the only way
# such an item's decision is ever superseded. Reading `ordered_repos_json`
# here would withhold the item from the Refiner too, the defect the Reviewer
# confirmed on PR #2047.
refiner_repos_json="$refiner_prefetch_source_json"
if [[ -n "$refiner_model" ]]; then
  # This repository's own resolved report_directory (its override in
  # repository_review.repos, or repository_review.defaults' otherwise,
  # issue #342) — or, absent from repository_review entirely (this repo
  # may not even be one review-cycle.sh reviews), the same ultimate fallback
  # review-cycle.sh itself falls back to (issue #761). Computed once, outside
  # the loop: every repository's own resolved value is a lookup against this,
  # not a fresh derivation.
  refiner_repository_review_repos_json="$(config_repository_review_repos "$DEFAULTED_CONFIG")"
  while IFS=$'\t' read -r rp_slug rp_branch; do
    [[ -n "$rp_slug" ]] || continue
    rp_entry="$(jq -c --arg s "$rp_slug" 'map(select(.slug == $s)) | .[0] // {}' \
      <<<"$ordered_repos_json" 2>&1)" || { guard_warn "refiner:rp_entry" "$rp_entry"; rp_entry='{}'; }
    rp_sources="$(jq -c '.sources // []' <<<"$rp_entry" 2>&1)" \
      || { guard_warn "refiner:rp_sources" "$rp_sources"; rp_sources='[]'; }
    rp_pr='[]'
    if jq -e 'any(.[]; . == "project-review")' <<<"$rp_sources" >/dev/null 2>&1 \
       && [[ "$(refiner_policy_value "project-review" "$refinement_policy_json")" != "exempt" ]]; then
      rp_report_directory="$(jq -r --arg s "$rp_slug" \
        'map(select(.slug == $s)) | .[0].report_directory // ""' \
        <<<"$refiner_repository_review_repos_json" 2>/dev/null || true)"
      [[ -n "$rp_report_directory" ]] || rp_report_directory="$REPORT_DIRECTORY_DEFAULT"
      rp_pr="$(gather_project_review_candidates "$rp_slug" "$rp_branch" "$rp_report_directory")"
    fi
    rp_ip='[]'
    rp_path="$(jq -r '.implementation_plan_path // ""' <<<"$rp_entry" 2>/dev/null || true)"
    if jq -e 'any(.[]; . == "implementation-plan")' <<<"$rp_sources" >/dev/null 2>&1 \
       && [[ -n "$rp_path" ]] \
       && [[ "$(refiner_policy_value "implementation-plan" "$refinement_policy_json")" != "exempt" ]]; then
      rp_ip="$(gather_implementation_plan_candidates "$rp_slug" "$rp_branch" "$rp_path")"
    fi
    if [[ "$rp_pr" != "[]" || "$rp_ip" != "[]" ]]; then
      refiner_repos_json="$(jq -c --arg s "$rp_slug" --argjson pr "$rp_pr" --argjson ip "$rp_ip" \
        'map(if .slug == $s then . + {project_review: $pr, implementation_plan: $ip} else . end)' \
        <<<"$refiner_repos_json" 2>/dev/null || printf '%s' "$refiner_repos_json")" # TD-PPagop-26081407: passes test 2 -- falls back to the unchanged prior aggregate, not a fabricated empty
    fi
  done < <(jq -r '.[] | .slug + "\t" + .default_branch' <<<"$ordered_repos_json" 2>/dev/null || true)
fi
}

# compute_refiner_candidates — requirement 39a. Called once from
# `agent-cycle.sh`, last of the four (#771), and like the Enabler set it ends
# by setting the flag (`refiner_allowed`) the cleanup trap reads.
compute_refiner_candidates() {
# --- The Refiner's candidate set (requirement 39a) ---
# Every pre-fetched item this cycle's `refiner_repos_json` carries whose source
# is not `refinement_policy`-exempt, is not already refined, blocked, void, or
# claimed. Computed from the same extracts the Enabler's eligible set just
# used, so a Refiner engagement and an Enabler engagement in the same cycle
# never disagree about what is already spoken for. `refiner_repos_json`
# rather than `ordered_repos_json` only because it carries the two arrays
# above the Co-Ordinator's own input never gains — every other field is the
# same, so nothing else about the candidate rule below needs to know a
# separate array exists.
refiner_candidates_json="$(refiner_candidate_items "$refiner_repos_json" \
  "$refinement_policy_json" "$refinements_json" "$blocked_json" "$void_json" "$claimed_json" \
  "$decisions_json")"
# issue #511, extended by issue #542: drop this cycle's `triage_only`
# candidates from any repository whose `Priority` field this token cannot
# resolve at all, or which resolves carrying none of the four band names,
# before the engagement cap or any claim — a pre-flight, not a post-hoc
# latch, so field visibility, or a renamed option set, recovering needs no
# operator action. Run unconditionally whenever this installation has a
# Refiner (`refiner_model` set), including under --dry-run, so the
# fingerprint input below never differs between a dry-run and a live cycle
# for no reason. Skipped outright when `refiner_model` is empty — with no
# Refiner to spend an engagement on a triage-only candidate either way, the
# GraphQL read this performs, and any `refiner:` warning it can log, would
# cost every cycle for a stage that never runs (issue #567).
if [[ -n "$refiner_model" ]]; then
  refiner_candidates_json="$(refiner_filter_unbandable_triage "$refiner_candidates_json")"
fi
# Same reasoning as `enabler_allowed` above, for the same kind of exit-trap
# engagement.
refiner_allowed=1
}
