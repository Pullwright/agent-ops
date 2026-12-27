#!/usr/bin/env bash
#
# lib/crash-loop.sh — detect a fleet-wide crash loop in the union log, and
# decide whether it has already been escalated (requirement 2.7).
#
# The failure class this first existed for is the one the fleet has actually
# lived through: a deterministic Co-Ordinator failure that ships in the
# image, so a single roll breaks every node identically. On 2026-08-01 the
# assembled Co-Ordinator prompt crossed the kernel's argv cap and every node
# in the fleet exited 126 hourly for ~15 hours — and the record made it look
# like a healthy idle fleet, because a Co-Ordinator failure pins no repo/item
# (so nothing was blocked, and the Enabler had nothing to examine) and the
# cycle still ends 0. Item-scoped failures already have a whole recovery
# ladder (blocked → Enabler → escalation issue); the Co-Ordinator's own
# failures had no rung at all. This is that rung.
#
# `crash_loop_verdict`'s detection is deliberately narrow: *consecutive*
# Co-Ordinator `attempt-failed` events carrying *one identical* detail, with
# no Co-Ordinator success for that same repository anywhere in the fleet in
# between. Identical detail is what separates the deterministic class (every
# node says `coordinator exited 126`) from ordinary transient noise (one
# timeout here, one unparseable message there), and any same-repository
# Co-Ordinator success resets that repository's own count to zero — a
# repository that is mostly working is not in a crash loop, however many
# failures it accumulates over a week.
#
# A `stage-end exit_code: 0` is not treated as that resetting success when
# the same cycle also logged an `attempt-failed` for this stage carrying
# `stage_failure: true` (issue #3179): a stage can exit 0 while the attempt
# it made nonetheless failed — an empty or unparseable final message is the
# shape both the Co-Ordinator and the Approver (`run_approver_stage`) leave,
# logging their own `stage-end` before the matching `attempt-failed` — and a
# `stage-end` like that is not evidence the loop broke. The join is on the
# event's own `cycle` field (every event carries one via `log_event`), never
# on `stage` alone, copying the precedent `lib/stage-health.sh`'s
# `stage_health_verdicts` already set for the identical problem
# (TD-PPagop-26082504) — and it runs *within* each repository's own group
# (below), so the effective key is (repo, cycle): one cycle runs one
# Co-Ordinator engagement per configured repository and may run more than one
# Approver round, all under that single cycle id, and a failing engagement
# must not cancel a sibling engagement's own success in another repository.
# An event with no `cycle` at all — history that
# predates the field, or any caller that cannot supply one — cannot be
# joined either way, so its `stage-end` still resets the run exactly as
# before: this join can only *stop* a reset from firing, never cause one to
# fire where the old behaviour did not.
#
# Since issue #587 split Co-Ordinator selection into one engagement per
# configured repository, each engagement's own `attempt-failed`/`stage-end`
# events carry that repository's own `repo` field (the `{repo: <slug>}`
# `extra` merge `run_coordinator_stage_attempt` and `handle_stage_failure`
# both make, lib/stage-attempt.sh). `crash_loop_verdict` runs its reduction
# independently *per repository*, grouped by that field, so one repository's
# own deterministic failure accumulates its own consecutive count instead of
# being reset every cycle by a sibling repository's success (agent-ops#1630)
# — the gap left when issue #587 first split selection but deliberately left
# this detector fleet-wide (`run_coordinator_stage_attempt`'s own comment,
# "rather than splitting further in the same change that split selection
# itself"). An event carrying no `repo` at all — history from before #587, or
# any future Co-Ordinator caller that legitimately has none — falls back into
# its own group, reduced exactly as the whole stream used to be: fleet-wide,
# resetting on any repo-less success. That fallback group is independent of
# every real repository's own group; a repo-less success never resets a
# repository-scoped run, and a repository-scoped success never resets the
# fallback group.
#
# `crash_loop_preselection_verdict` (TD-PPagop-26081302) covers the class the
# first reader cannot see: a cycle that dies while assembling its own runtime
# input, before `stage-start` for any stage is ever logged, writes no
# `attempt-failed` at all — the 2026-08-12 void-extract outage took exactly
# this shape, crossing the same argv cap before requirement 4g's stdin fix
# landed. It groups consecutive cycle-start/cycle-end(non-zero)/no-stage-start
# runs by `exit_code`, the cheapest fingerprint this class leaves in place of
# a `detail` string.
#
# All functions are pure readers of an event stream on stdin — the same
# union the stand-down checks read, so a loop any node detects is one every
# node agrees about. Torn lines are skipped (`fromjson? // empty`), exactly
# as the dashboard's reader treats the same stream.

# crash_loop_verdict THRESHOLD [STAGE] < union.jsonl
# Print one JSON object per line (JSON Lines) — {stage, detail, count,
# first_ts, last_ts, nodes, escalate, repo?, api_message?} — one line for
# every repository (plus the repo-less fallback group) whose own tail
# independently shows THRESHOLD or more consecutive same-detail STAGE
# failures with no intervening same-repository STAGE success; print
# nothing when no group reaches THRESHOLD. A "success" that would reset the
# run excludes a `stage-end exit_code: 0` whose own `cycle` *and repository*
# also carry an `attempt-failed` with `stage_failure: true` for this STAGE
# (issue #3179): that engagement's attempt failed regardless of what its
# `stage-end` exited, so it counts toward the run like any other failure
# instead of ending it — while a sibling engagement of the same cycle in
# another repository keeps its own success.
# `repo` is present iff the group's
# own events carried one — the repo-less fallback group's object omits it,
# exactly as every verdict object did before repositories were grouped, so a
# caller that only ever fed this a repo-less stream sees byte-identical
# output. Multiple lines mean multiple repositories are independently
# crash-looping in the same cycle; each is a separate, independently-
# escalatable run. A THRESHOLD that is not a positive integer prints nothing:
# 0 (or an unset key upstream) is the feature's off switch.
#
# STAGE (issue #2994) defaults to `coordinator`, the class this function
# first existed for; the Approver's own repeated "no parseable verdict"
# rounds (`run_approver_stage`, lib/approver.sh) are the second caller,
# passing `approver` — the identical reduction applies unchanged, since both
# classes share the same shape: a per-repository stage attempt that either
# logs `attempt-failed` with a detail string or logs its own `stage-end`
# with `exit_code: 0`, and a repository that is mostly working must not be
# read as crash-looping merely because its failures and successes interleave.
# Grouping is still by `repo` alone, never by pull request — an Approver
# failure on one pull request and the next on a different one in the same
# repository, with nothing in between that reached GitHub, is exactly the
# same loop this was built to see for the Co-Ordinator, which has no pull
# request to key on at all.
#
# `api_message` (agent-ops#2308) is the newest counted event's own
# `api_message` field, carried forward through the run the same way `nodes`
# and `last_ts` already are, and omitted when the run's own events never
# carried one (a crash, a timeout — nothing `stage_api_refusal` ever
# classified). This is what lets `crash_loop_escalate` quote the API's own
# words in the issue body rather than pointing a human at a `.out` file
# inside a container they usually cannot reach.
#
# `escalate` (issue #1073) is `false` exactly when every failure counted in
# that group's own run carries `api_refusal_class: "transient"` on its own
# event — the API was unreachable, not refusing the request, and no amount of
# retrying inside this repository clears that. It is `true` otherwise: a run
# with no class at all (a crash, a timeout, an unparseable message — nothing
# `stage_api_refusal` ever classified) defaults to escalating exactly as it
# always has, and one `refused` failure anywhere in that group's own run is
# enough to call the whole run escalate-worthy, on the theory that a mixed
# run is evidence of *something* deterministic even if not every member
# proves it alone. The run is still counted and still resets on a
# same-repository success either way — `escalate` only changes what the
# caller does with a verdict that already fired, never whether one fires.
#
# The event types the program below reads, declared beside it so a caller
# that reads the whole union can hand this verdict only the lines of those
# types (`union_prefilter`, lib/union-stream.sh; the Publisher's
# transient-refusal verdict does, agent-ops#2429) rather than the 124 MB
# union, and so `test/union-stream.test.sh` can fail when the program reads
# a type this list lacks — which would otherwise be a quiet zero.
# shellcheck disable=SC2034  # read by scripts/publish-dashboard.sh and test/union-stream.test.sh, never here.
CRASH_LOOP_VERDICT_EVENTS="attempt-failed stage-end"
crash_loop_verdict() {
  local threshold="${1:-0}" stage="${2:-coordinator}"
  if ! [[ "$threshold" =~ ^[0-9]+$ ]] || (( threshold < 1 )); then
    return 0
  fi
  jq -c -R -n --argjson threshold "$threshold" --arg stage "$stage" '
    # Only the failures and successes of the named stage are gathered,
    # filtered as the stream passes rather than out of the whole parsed log
    # (agent-ops#1649): the same events, in the same order.
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(
          (.event == "attempt-failed" and (.stage // "") == $stage)
          or ((.event == "stage-end") and ((.stage // "") == $stage)
              and ((.exit_code // 1) == 0))
        ) ]
    # group_by sorts by key with a stable sort, so each group keeps the same
    # relative (time) order fleet_logs produced for that subsequence — the
    # property the reduction below depends on. Grouping by .repo // "" folds
    # every repo-less event (pre-#587 history, or a future caller with none)
    # into one shared fallback group, reduced exactly as the whole stream
    # used to be — independent of every real group of a named repository.
    | group_by(.repo // "")
    | map(
        (.[0].repo // "") as $repo
        # The cycles in *this group* whose own attempt at this stage failed
        # despite a `stage-end exit_code: 0` (issue #3179) — the join
        # `stage_health_verdicts` in lib/stage-health.sh already uses for the
        # identical problem (TD-PPagop-26082504).
        #
        # Computed inside the group, after `group_by(.repo // "")`, never once
        # up front over the whole stream: one cycle runs one Co-Ordinator
        # engagement per configured repository (issue #587) and can run more
        # than one Approver round, and every one of them carries that single
        # cycle id. A taint set gathered across repositories would therefore
        # let a failing engagement in one repository swallow the genuine
        # success a sibling engagement of the same cycle recorded in another
        # repository, which is exactly the independence requirement 2.7 keeps
        # by grouping on `repo`. Scoped here, the effective join key is
        # (repo, cycle), and every repository group stays as independent as
        # it was before this join existed.
        | ( [ .[] | select(.event == "attempt-failed" and .stage_failure == true)
              | (.cycle // "") | select(. != "") ] ) as $failed_cycles
        # Drop exactly the `stage-end` events tainted by that join — a
        # `stage-end` with no `cycle` at all can never be joined, so it is
        # never dropped here and still resets the run exactly as before this
        # filter existed.
        | map(select(
            .event != "stage-end"
            or ((.cycle // "") as $c | $c == "" or ($failed_cycles | index($c)) == null)
          ))
        # A success resets the run for this group. The "stage-end 0 then
        # attempt-failed: unparseable" sequence no longer resets-then-counts-
        # one: the `stage-end` above was already dropped when the matching
        # attempt-failed for that same cycle and repository carried
        # `stage_failure: true`, so the failure simply continues (or starts)
        # the run like any other.
        | reduce .[] as $e (
            {detail: "", count: 0, first_ts: null, last_ts: null, nodes: [],
             all_transient: true, last_api_message: ""};
            if $e.event == "stage-end" then
              {detail: "", count: 0, first_ts: null, last_ts: null, nodes: [],
               all_transient: true, last_api_message: ""}
            elif ($e.detail // "") == .detail and .count > 0 then
              {detail: .detail, count: (.count + 1), first_ts: .first_ts,
               last_ts: ($e.ts // .last_ts),
               nodes: ((.nodes + [$e.node // "?"]) | unique),
               all_transient: (.all_transient and (($e.api_refusal_class // "") == "transient")),
               last_api_message: ($e.api_message // .last_api_message)}
            else
              {detail: ($e.detail // ""), count: 1,
               first_ts: ($e.ts // null), last_ts: ($e.ts // null),
               nodes: [$e.node // "?"],
               all_transient: (($e.api_refusal_class // "") == "transient"),
               last_api_message: ($e.api_message // "")}
            end
          )
        | select(.count >= $threshold and .detail != "")
        | {stage: $stage, detail, count, first_ts, last_ts, nodes,
           escalate: (.all_transient | not)}
          + (if $repo == "" then {} else {repo: $repo} end)
          + (if .last_api_message == "" then {} else {api_message: .last_api_message} end)
      )
    | .[]
  ' 2>/dev/null || true
}

# crash_loop_preselection_verdict THRESHOLD < union.jsonl
# Print one JSON object — {stage, detail, exit_code, count, first_ts,
# last_ts, nodes} — when the stream's tail shows THRESHOLD or more
# consecutive cycles that each died before any stage started, with the same
# exit code and no intervening recovery; print nothing otherwise. Same
# THRESHOLD off switch as `crash_loop_verdict`.
#
# This covers the class `crash_loop_verdict` cannot see: a cycle that dies
# while assembling its own runtime input — before `stage-start` for any
# stage is ever logged — writes no `attempt-failed` for any stage, so the
# union shows only a `cycle-start` / `cycle-end(<nonzero>)` pair. Both the
# 2026-08-01 argv-cap outage and the 2026-08-12 void-extract one took this
# shape: `execve` failed before the Co-Ordinator process ever started, so
# nothing pinned `stage: coordinator` on anything.
#
# There is no `detail` string for this class the way an `attempt-failed`
# carries one, so cycles are grouped by `exit_code` instead — the cheapest
# fingerprint a pre-selection death leaves. A cycle is joined to a run by
# matching `cycle` id across its `cycle-start`, any `stage-start`s, and its
# `cycle-end`; cycles with no `cycle-end` at all (still running, or killed
# too abruptly to log one) are dropped rather than counted either way. A
# cycle resets the run — exactly like a Co-Ordinator success resets
# `crash_loop_verdict` — the moment it proves the systemic block is not
# reproducing right now: either it exits 0, or it starts a selection-path
# stage (`coordinator`, `implementer` or `reviewer`), regardless of how
# that stage then fares. What happens to an item once a stage is running
# already has its own recovery ladder; this reader's only job is the gap
# before that ladder can even see a failure.
#
# The stage list is deliberately a whitelist of the stages that can only
# start once the cycle's runtime input has been assembled — the phase whose
# death this reader exists to see. The Enabler and the Refiner start from
# `cleanup()`, *after* any pre-selection death has already happened and
# before `cycle-end` is logged, so a `stage-start` from either proves the
# post-mortem path ran, not that selection got anywhere. Today both decline
# on a non-zero cycle exit, but that guard is framed as a cost decision and
# may one day be relaxed — and this reader must not silently stop firing
# when it is. An unlisted future selection-path stage fails the other way,
# as a spurious verdict a human sees and corrects: the right failure mode
# for an alarm.
crash_loop_preselection_verdict() {
  local threshold="${1:-0}"
  if ! [[ "$threshold" =~ ^[0-9]+$ ]] || (( threshold < 1 )); then
    return 0
  fi
  jq -c -R -n --argjson threshold "$threshold" '
    [ inputs | select(length > 0) | (fromjson? // empty) ]
    | map(select(.event == "cycle-start" or .event == "cycle-end"
                 or .event == "stage-start"))
    | group_by(.cycle)
    | map(
        (map(select(.event == "cycle-end")) | first) as $end
        | select($end != null)
        | {
            node: ($end.node // "?"),
            ts: ($end.ts // null),
            exit_code: ($end.exit_code // 1),
            had_stage: (any(.[]; .event == "stage-start"
                            and ((.stage // "")
                                 | . == "coordinator" or . == "implementer"
                                   or . == "reviewer")))
          }
      )
    # `group_by` does not preserve input order; the run is only meaningful
    # walked in the order cycles actually concluded.
    | sort_by(.ts)
    | reduce .[] as $c (
        {exit_code: null, count: 0, first_ts: null, last_ts: null, nodes: []};
        if ($c.exit_code == 0) or $c.had_stage then
          {exit_code: null, count: 0, first_ts: null, last_ts: null, nodes: []}
        elif ($c.exit_code == .exit_code) and .count > 0 then
          {exit_code: .exit_code, count: (.count + 1), first_ts: .first_ts,
           last_ts: ($c.ts // .last_ts), nodes: ((.nodes + [$c.node]) | unique)}
        else
          {exit_code: $c.exit_code, count: 1, first_ts: ($c.ts // null),
           last_ts: ($c.ts // null), nodes: [$c.node]}
        end
      )
    | select(.count >= $threshold and .exit_code != null)
    | {stage: "pre-selection", detail: "cycle exited \(.exit_code) before any stage started"} + .
  ' 2>/dev/null || true
}

# crash_loop_escalated_since FIRST_TS DETAIL [REPO] < union.jsonl
# Exit 0 when a `crash-loop-escalated` event with the same detail (and, if
# REPO is given, the same `repo` — an event carrying none matches only
# REPO="") exists at or after FIRST_TS — the current run of failures has
# already been escalated, by this node or a peer — and 1 otherwise. Keying on
# the run's own first failure is what lets a *new* loop with the same detail,
# months after the old issue was closed, escalate afresh: its first_ts
# postdates every old event. REPO defaults to "" (matching only repo-less
# events), the pre-#1630 behaviour, for a caller that predates per-repository
# grouping. Without it, two repositories sharing a generic detail — e.g. both
# saying "coordinator exited 1" — would dedup against each other's escalation
# instead of each getting its own.
crash_loop_escalated_since() {
  local first_ts="$1" detail="$2" repo="${3:-}" hits
  hits="$(jq -r -R -n --arg ts "$first_ts" --arg detail "$detail" --arg repo "$repo" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "crash-loop-escalated"
               and (.detail // "") == $detail
               and ((.repo // "") == $repo)
               and (.ts // "") >= $ts) ]
    | length
  ' 2>/dev/null || echo 0)"
  [[ "$hits" =~ ^[0-9]+$ ]] && (( hits > 0 ))
}

# crash_loop_deferred_since FIRST_TS DETAIL [REPO] < union.jsonl
# Exit 0 when a `crash-loop-deferred` event with the same detail (and REPO,
# on the same terms as `crash_loop_escalated_since` above) exists at or after
# FIRST_TS — a previous cycle already tried and failed to file this exact
# run's escalation — and 1 otherwise (agent-ops#1074). This is what tells
# apart a *fresh* verdict (never yet attempted; safe to file the moment it is
# computed, exactly as `crash_loop_escalate` always has) from a *deferred
# retry* (already attempted and failed at least once; the verdict computed at
# this same early point in the cycle cannot see a recovery this cycle's own
# Co-Ordinator attempt has not run yet, so filing it here would repeat the
# 2026-08-29/30 Ockham false alarm, agent-ops#1070). Keyed the same way
# `crash_loop_escalated_since` is, for the same reason: a new run with an old
# detail must not inherit an old run's deferral, and a same-detail run in a
# different repository must not inherit either.
crash_loop_deferred_since() {
  local first_ts="$1" detail="$2" repo="${3:-}" hits
  hits="$(jq -r -R -n --arg ts "$first_ts" --arg detail "$detail" --arg repo "$repo" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "crash-loop-deferred"
               and (.detail // "") == $detail
               and ((.repo // "") == $repo)
               and (.ts // "") >= $ts) ]
    | length
  ' 2>/dev/null || echo 0)"
  [[ "$hits" =~ ^[0-9]+$ ]] && (( hits > 0 ))
}

# crash_loop_reverify VERDICT_JSON THRESHOLD < union.jsonl
# Re-run whichever detector produced VERDICT_JSON (`.stage`: "coordinator" or
# "approver" (issue #2994) both dispatch to `crash_loop_verdict`, passing
# `.stage` straight through so each re-runs its own reduction; "pre-selection"
# to `crash_loop_preselection_verdict`) against the CURRENT stdin, and print the
# fresh result iff it still names the exact same run — same `detail`, same
# `first_ts`, same `repo` (VERDICT_JSON carrying none matches only a fresh
# verdict that also carries none) — as VERDICT_JSON; print nothing otherwise
# (agent-ops#1074). The `repo` match matters once `crash_loop_verdict` can
# return more than one run in the same cycle (agent-ops#1630): without it, a
# retry queued for repository A could match a fresh line naming repository
# B's own run, if the two happened to share a detail and a first_ts down to
# the second — implausible, but the field is right there and free to check.
#
# "Prints nothing" covers two different facts on stdin, deliberately folded
# together: no verdict at all (a success, or for pre-selection a cycle
# reaching a selection stage, has reset the count to zero) and a verdict for
# a *different* run (the old run broke and a new one, coincidentally sharing
# the detail, has since started). Both mean the run this VERDICT_JSON
# describes has ended — which is exactly the question a deferred retry or an
# open escalation's retirement needs answered, and re-running the detector
# answers it from the same reduction every other reset already trusts,
# rather than a second, parallel notion of "recovered".
#
# Callers are responsible for telling "the log had nothing to say" apart from
# "the log could not be read at all" — an empty or missing union log must
# never reach here, since this function cannot distinguish a stream that is
# legitimately silent from one a read failure emptied (requirement 2.7's own
# "silence must never retire an alarm").
crash_loop_reverify() {
  local verdict_json="$1" threshold="$2"
  local stage detail first_ts repo fresh match
  stage="$(jq -r '.stage // ""' <<<"$verdict_json" 2>/dev/null)"
  detail="$(jq -r '.detail // ""' <<<"$verdict_json" 2>/dev/null)"
  first_ts="$(jq -r '.first_ts // ""' <<<"$verdict_json" 2>/dev/null)"
  repo="$(jq -r '.repo // ""' <<<"$verdict_json" 2>/dev/null)"
  case "$stage" in
    coordinator|approver) fresh="$(crash_loop_verdict "$threshold" "$stage")" ;;
    pre-selection) fresh="$(crash_loop_preselection_verdict "$threshold")" ;;
    *) return 0 ;;
  esac
  [[ -n "$fresh" ]] || return 0
  # `fresh` may now be more than one JSON-Lines object (crash_loop_verdict,
  # agent-ops#1630); pick the one line, if any, naming this exact run.
  match="$(jq -c -R -n --arg detail "$detail" --arg first_ts "$first_ts" --arg repo "$repo" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select((.detail // "") == $detail and (.first_ts // "") == $first_ts
               and ((.repo // "") == $repo)) ]
    | first // empty
  ' <<<"$fresh" 2>/dev/null)"
  [[ -n "$match" ]] && printf '%s' "$match"
}

# crash_loop_last_success_since STAGE FIRST_TS [REPO] < union.jsonl
# Print the timestamp of the earliest `stage-end` for STAGE with exit 0 at or
# after FIRST_TS — the success that would break a run starting there — or
# nothing if none exists. Named evidence for the retirement comment a broken
# run's open escalation is closed with (agent-ops#1074); only meaningful for
# `STAGE=coordinator`, the only class `crash_loop_reverify` can name a single
# resetting stage-end for (pre-selection resets on either a clean cycle exit
# or a selection-path stage-start, no single event answers "the" success).
#
# The *earliest* qualifying success, which is what makes this reader usable
# as `crash_loop_retire_resolved`'s own retirement clock: it is the instant
# the incident stopped, so it ages, and `crash_loop_min_clear_minutes`
# measured against it eventually elapses. The latest success would not
# (agent-ops#2311): a fleet that has recovered logs another Co-Ordinator
# success every cycle, so the latest one is for ever only minutes older than
# `union_log_horizon` and that window could never elapse at all. Which
# success is the earliest depends entirely on where FIRST_TS is placed, and
# that is the caller's job — `crash_loop_retire_resolved` clamps it forward
# to the incident's own last same-detail failure
# (`crash_loop_detail_last_failure_since` below) rather than passing the
# run's `first_ts` raw, so that a sibling node still failing under the same
# detail pushes the named success past its own failures instead of having
# them read as a recurrence for ever after. This reader stays a pure
# "earliest qualifying success at or after a given instant"; all of the
# judgement about which instant to ask about lives at the call site.
#
# A non-empty REPO restricts the match to that repository's own successes,
# once the run this is naming evidence for is itself repository-scoped
# (agent-ops#1630) — a sibling repository's Co-Ordinator succeeding is not
# evidence this run broke. An *empty* REPO means no repository constraint at
# all — any Co-Ordinator success counts, exactly as before #1630 — and not
# "repo-less successes only", which is the one reading that would have
# stranded every escalation filed before this grouping existed: those carry
# no `repo`, while every success logged since issue #587 carries one, so a
# repo-less-only lookup could never again name the success that broke such a
# run, and `crash_loop_retire_resolved`'s "positive evidence only" guard
# would leave the issue open forever. Safe in both directions, because
# `crash_loop_reverify` has already had to find the run broken before this
# is ever consulted: this names the evidence, it does not decide the fact.
crash_loop_last_success_since() {
  local stage="$1" first_ts="$2" repo="${3:-}"
  jq -r -R -n --arg stage "$stage" --arg ts "$first_ts" --arg repo "$repo" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "stage-end" and (.stage // "") == $stage
               and ((.exit_code // 1) == 0) and (.ts // "") >= $ts
               and ($repo == "" or (.repo // "") == $repo)) ]
    | sort_by(.ts) | first | .ts // empty
  ' 2>/dev/null || true
}

# crash_loop_detail_last_failure_since DETAIL SINCE_TS [REPO] < union.jsonl
# Print the timestamp of the *latest* Co-Ordinator `attempt-failed` carrying
# DETAIL (and, if REPO is non-empty, that same `repo`) with `ts` at or after
# SINCE_TS, or nothing if none exists. The matching terms are
# `crash_loop_detail_recurred_since`'s below, exactly; this answers "when did
# the incident last fail" where that one answers "has it failed since".
#
# `crash_loop_retire_resolved` clamps its success lookup forward to this
# (agent-ops#2311), which is what lets a fleet whose nodes recover at
# different times retire its escalation at all. Each node is administered
# separately — the remedy for the 2026-10-10 incident was an `.env` edit and
# a container recreate per host — so one node routinely clears while a
# sibling, failing under the very same detail, has not. Asking only for the
# earliest success at or after the run's own `first_ts` names the node that
# cleared first, and every later failure from the still-broken sibling then
# reads as a recurrence "at or after" that fixed point, for ever
# (agent-ops#2297/#2298/#2299). Asking instead for the earliest success at or
# after the incident's *last* same-detail failure names a success with no
# same-detail failure anywhere after it — the instant the whole fleet, not
# just its luckiest node, stopped failing — and that instant then ages
# normally under `crash_loop_min_clear_minutes`.
#
# An empty REPO means no repository constraint at all, on the same terms —
# and for the same reason — as `crash_loop_last_success_since` above. Both
# directions are conservative here: a failure this misses can only move the
# clamp earlier, which at worst leaves the retirement where #2311 found it,
# never closing an alarm the log in hand still contradicts.
crash_loop_detail_last_failure_since() {
  local detail="$1" since_ts="$2" repo="${3:-}"
  jq -r -R -n --arg d "$detail" --arg ts "$since_ts" --arg repo "$repo" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "attempt-failed" and (.stage // "") == "coordinator"
               and (.detail // "") == $d and (.ts // "") >= $ts
               and ($repo == "" or (.repo // "") == $repo)) ]
    | sort_by(.ts) | last | .ts // empty
  ' 2>/dev/null || true
}

# crash_loop_detail_recurred_since DETAIL SINCE_TS [REPO] < union.jsonl
# Exit 0 when a Co-Ordinator `attempt-failed` event carrying DETAIL (and, if
# REPO is given, that same `repo`) exists with `ts` at or after SINCE_TS —
# regardless of whether it ever reaches `crash_loop_after` many in a row —
# and 1 otherwise. The 2026-09-05 fleet flap (six escalations in four hours,
# every one the same detail, each retired within minutes of a lone clearing
# success before the very same failure resumed) is what this exists to
# catch: `crash_loop_retire_resolved`'s own `active_detail` guard only sees a
# *re-crossed* run, so a same-detail failure that has resumed but not yet
# reached threshold again looks identical, to that guard, to a clean
# recovery. This reads the failures themselves rather than waiting for
# another verdict to fire, so a resolving success is never treated as the
# end of the incident while its own detail is still visibly recurring in the
# very log the retirement decision is reading. A non-empty REPO keeps two
# repositories that happen to share a generic detail (agent-ops#1630) from
# reading each other's failures as this run's own recurrence; an empty REPO
# means no repository constraint at all, on the same terms — and for the same
# reason — as `crash_loop_last_success_since` above, so a pre-#1630 repo-less
# escalation still has its flap guard read the whole fleet's failures rather
# than the empty set of repo-less ones. Unfiltered is the conservative
# direction here: this guard only ever *blocks* a retirement.
crash_loop_detail_recurred_since() {
  local detail="$1" since_ts="$2" repo="${3:-}" hits
  hits="$(jq -r -R -n --arg d "$detail" --arg ts "$since_ts" --arg repo "$repo" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "attempt-failed" and (.stage // "") == "coordinator"
               and (.detail // "") == $d and (.ts // "") >= $ts
               and ($repo == "" or (.repo // "") == $repo)) ]
    | length
  ' 2>/dev/null || echo 0)"
  [[ "$hits" =~ ^[0-9]+$ ]] && (( hits > 0 ))
}

# crash_loop_open_escalations < union.jsonl
# Print one JSON object per line — {stage, detail, first_ts, issue_number,
# issue_url, repo?} — `repo` present iff the binding `crash-loop-escalated`
# event carried one (agent-ops#1630) — for each crash-loop escalation this
# fleet has filed (a `crash-loop-escalated` event carrying an `issue_number`)
# that no `crash-loop-retired` event has since named by that same `issue_number`
# (agent-ops#1074). One entry per `issue_number`, keeping the *newest* (by
# `ts`) `crash-loop-escalated` event bound to it (agent-ops#1140):
# `create_escalation_issue`'s own open-issue dedup keys on the item ref and
# label alone, never on `detail`/`first_ts`, so a run rebinding to a
# still-open issue (a same-detail flap reusing it before it would otherwise
# retire, or an unrelated coordinator-class run finding it via the coarser
# item-ref dedup) logs a second `crash-loop-escalated` for the same
# `issue_number` — new `detail`, new `first_ts`, same number. That second
# event is the binding actually in force; having an open escalation's
# retirement reverify against the *first* one instead would leave
# `crash_loop_retire_resolved` forever evaluating a stale run, able to
# retire the issue out from under whichever run is actually live (or, if
# that run itself broke, unable to name its own clearing success). This is
# only true *across* a rebind — a dedup'd re-attempt *within* one run never
# logs a second `crash-loop-escalated` for it in the first place, so there is
# nothing to prefer between there.
crash_loop_open_escalations() {
  # Filters before it collects (agent-ops#2312): `crash-loop-escalated` and
  # `crash-loop-retired` events together are a few hundred lines even in a
  # union running to the hundred-megabyte range, so selecting them inside the
  # same comprehension that builds `$events` — rather than slurping every
  # event and throwing away everything else afterwards — is what keeps this
  # reader's memory proportional to the escalations it actually holds, not
  # to the fleet's whole event history.
  jq -c -R -n '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "crash-loop-escalated" or .event == "crash-loop-retired") ] as $events
    | ($events | map(select(.event == "crash-loop-retired") | (.issue_number // empty))
                | map(select(. != ""))) as $retired
    | $events
    | map(select(.event == "crash-loop-escalated" and (.issue_number // empty) != ""))
    | sort_by(.ts // "")
    | group_by(.issue_number)
    | map(last)
    | map(select((.issue_number as $n | $retired | index($n)) == null))
    | .[]
    | {stage, detail, first_ts, issue_number, issue_url}
      + (if (.repo // "") == "" then {} else {repo} end)
  ' 2>/dev/null || true
}
