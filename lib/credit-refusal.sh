#!/usr/bin/env bash
# shellcheck disable=SC2154,SC2034  # this file's functions read the cycle's own globals (crash_loop_repo, enabler_assignee, enabler_escalation_label, cycle_dir, cycle_id, node_name) — assigned by agent-cycle.sh, which sources every lib/*.sh file into one process (#771), never locally.
#
# lib/credit-refusal.sh — telling a model-scoped usage-credit refusal apart
# from an ordinary account-wide rate limit (issue #3034).
#
# The API refuses a request two different ways that a live stream's
# `rate_limit_event` reports identically at the `status: "rejected"` level
# `lib/substrate-claude-code.sh`'s `substrate_claude_code_rejected_rate_limit`
# already recognises: an ordinary rate limit (the account's own window is
# exhausted, and clears on a timer every account shares) and a credits
# refusal (`rate_limit_info.errorCode: "credits_required"` — this specific
# *model* needs purchased usage credits on a subscription plan that does not
# include it, and nothing about it clears on a timer). Confusing the second
# for the first is what let the critical-tier Approver and Enabler retry a
# credit-refused model every cycle for two weeks (300+ attempts) while nine
# ready pull requests sat with no Approver review and the restale sweep and
# the adjudication escalation both guessed at an unrelated cause.
#
# This file is the model-scoped half of that fix: a record of which (model,
# lane) pairs the account has refused for credits, read back from the fleet's
# own union log — no new fleet-wide flag, because the record `lib/stage-
# run.sh` already writes via `metering_fields` (`model`, `lane`, scoped by
# `kill_reason: "credits-required"` on its `stage-end` event) is already
# everything a reader here needs; `credit_refusal_union_record` below is the
# one place that reduces it into an answer. The *detection* itself — telling
# `credits_required` apart from an ordinary rejection in the live stream —
# stays in `lib/stage-run.sh`'s own hot loop, since that is the one place that
# can see the stream while the stage is still running; this file never reads
# a stream directly.
#
# `credit_refusal_should_skip` and `credit_refusal_on_detect` are the two
# hooks `run_model_stage` calls — the first before every launch, the second
# the instant a live kill is classified `credits-required` — self-sourced by
# `lib/stage-run.sh` exactly as it already self-sources `lib/substrate-
# claude-code.sh` and `lib/lane.sh`, so a caller of that file alone (every
# test in test/stage-run.test.sh and test/stage-watchdog.test.sh included,
# and review-cycle.sh/monitor-cycle.sh, which run no Enabler and claim no
# `crash_loop_repo`) still resolves both names. Both degrade safely on their
# own where the surrounding cycle has nothing more to offer them: an unset
# or unreadable `$union_log` reads as "nothing stands this model down" (the
# same fail-open reading every other stand-down check in this codebase gives
# an unreadable union — lib/standdown.sh's own header), and a missing
# `create_escalation_issue`/`crash_loop_repo`/`enabler_assignee` makes
# `credit_refusal_on_detect` a no-op rather than a failure.

# credit_refusal_union_record MODEL [LANE]
# Print `{model, lane, first_seen, last_seen, count, stages}` folded from
# every `stage-end` event in `$union_log` this fleet has logged with
# `kill_reason: "credits-required"` for MODEL — scoped to LANE
# ("api"/"subscription"/"" for a run that launched unmanaged) when given,
# every lane this model was ever refused on otherwise — or nothing (and
# return 1) when there is none, `$union_log` is unset or unreadable, or the
# log carries no hint of this kill reason at all.
#
# The `grep` feeds the slurp; it does not merely gate it (agent-ops#2341). A
# bare `grep -qF` existence probe only ever answers "has this fleet ever
# recorded this kill reason at all" — true forever after the first refusal,
# since nothing rotates the union (lib/union-stream.sh's own header) and the
# stand-down record this same refusal later writes (`credits-required-
# standdown`) matches the identical substring — so a probe like that stops
# protecting `run_model_stage`'s every-launch hot path the moment it first
# finds anything, and every later launch of a once-refused model pays the
# full `jq -s` parse again regardless. Piping the matching *lines* into the
# slurp instead (the `union_prefilter` idiom, lib/union-stream.sh) keeps that
# cost proportional to how many lines actually match, on every call, not just
# the first; `jq`'s own `select` below is unchanged and still the one place
# that tells a real `credits-required` kill apart from a same-substring
# stand-down record, so precision is exactly as before — only the number of
# bytes reaching it shrinks. `-a`: a stray NUL must not turn the whole union
# into one "binary file matches" line that `jq` then fails to parse, the same
# reason `union_prefilter` carries it; `LC_ALL=C`, as `union_prefilter` also
# reads. Its stderr is discarded for the same reason the probe it replaces
# discarded it: this function's contract already answers an unreadable union
# with "nothing stands this model down", and a `grep:` diagnostic on every
# one of `run_model_stage`'s launches is noise the caller cannot act on.
# A failed read is still distinguishable from an empty one under the
# `pipefail` every cycle sets — only grep's own 1 ("nothing matched") is
# masked, so exit 2 still reaches the `|| return 1` below.
#
# A plain `jq -s` over the matches, not the tolerant `union_stream` pipeline:
# this mirrors lib/approver.sh's own `approver_unreviewed_prior_engagement`
# and `crash_loop_escalated_since` (lib/crash-loop.sh), the established
# shape for a reader this narrow in this codebase, rather than the heavier
# two-pass protocol `lib/fleet-sizing.sh`'s own fleet-wide aggregates need.
credit_refusal_union_record() {
  local model="$1" lane="${2:-}" union="${union_log:-}" out
  [[ -n "$model" && -s "$union" ]] || return 1
  out="$({ LC_ALL=C grep -a -F 'credits-required' -- "$union" 2>/dev/null || [[ $? -eq 1 ]]; } \
    | jq -s -c --arg m "$model" --arg lane "$lane" '
    [.[] | select((.event // "") == "stage-end"
                  and (.kill_reason // "") == "credits-required"
                  and (.model // "") == $m
                  and ($lane == "" or ((.lane // "") == $lane)))]
    | sort_by(.ts // "")
    | if length == 0 then empty
      else {
        model: $m,
        lane: (.[-1].lane // null),
        first_seen: (.[0].ts // ""),
        last_seen: (.[-1].ts // ""),
        count: length,
        stages: ([.[].stage] | unique)
      } end
  ' 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s' "$out"
}

# credit_refusal_should_skip MODEL LANE
# True (0) when MODEL is still within its retry-suppression window on LANE: a
# credits-required kill was recorded for this exact (model, lane) pair and
# `credit_refusal_retry_interval_hours` (default 6) has not yet elapsed since
# the most recent one. False (1) the first time this pair is ever seen, once
# the interval has passed, or when no record can be read at all.
#
# The interval gate *is* the "cheap probe" the issue's own acceptance
# criterion asks for, rather than a second mechanism beside it: once it has
# elapsed, the very next ordinary launch is let straight through — no
# separate trivial-prompt probe, because a credits refusal already answers
# in under a second at zero marginal cost over a real attempt (the issue's
# own evidence: 300 refusals, each inside a second), so there is nothing a
# dedicated probe would buy that the real attempt itself does not already
# buy more cheaply. A launch let through that is refused again simply
# extends the window from its own fresh `last_seen`; one that succeeds
# leaves no fresh record, and the next launch finds the window already
# expired.
credit_refusal_should_skip() {
  local model="$1" lane="$2" record last_seen last_epoch now_epoch interval
  record="$(credit_refusal_union_record "$model" "$lane")" || return 1
  [[ -n "$record" ]] || return 1
  last_seen="$(jq -r '.last_seen // empty' <<<"$record" 2>/dev/null)"
  [[ -n "$last_seen" ]] || return 1
  last_epoch="$(date -u -d "$last_seen" +%s 2>/dev/null)" || return 1
  now_epoch="$(date +%s)"
  interval="${credit_refusal_retry_interval_hours:-6}"
  [[ "$interval" =~ ^[0-9]+([.][0-9]+)?$ ]] || interval=6
  awk -v l="$last_epoch" -v n="$now_epoch" -v h="$interval" \
    'BEGIN { exit (n - l < h * 3600) ? 0 : 1 }'
}

# credit_refusal_on_detect MODEL LANE STAGE
# Best-effort: files (or finds, via `create_escalation_issue`'s own open-
# issue dedup) the one escalation for this (MODEL, LANE) pair, the moment a
# live attempt is refused for usage credits. Never more than one issue per
# pair: a second call — this cycle's own post-interval retry, a peer node, a
# later cycle — finds whatever an earlier call already filed in
# `crash_loop_repo` rather than filing again, the same guarantee every other
# `create_escalation_issue` caller in this codebase already relies on.
#
# A no-op wherever `crash_loop_repo`/`enabler_assignee` are unset, or
# `create_escalation_issue` itself is not a function in this process — every
# context other than a live agent-cycle.sh cycle, which alone sources
# lib/enabler.sh (the one file that defines it) ahead of any stage launch.
credit_refusal_on_detect() {
  local model="$1" lane="$2" stage="$3"
  [[ -n "${crash_loop_repo:-}" && -n "${enabler_assignee:-}" ]] || return 0
  declare -F create_escalation_issue >/dev/null 2>&1 || return 0
  declare -F log_event >/dev/null 2>&1 || return 0

  local lane_label="${lane:-unmanaged}"
  local item_ref="credit-refusal:$model:$lane_label"
  local record first_seen
  record="$(credit_refusal_union_record "$model" "$lane")" || true
  first_seen="$(jq -r '.first_seen // empty' <<<"${record:-}" 2>/dev/null)"
  [[ -n "$first_seen" ]] || first_seen="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  local -a used_by=()
  [[ "${approver_model_critical:-}" == "$model" ]] \
    && used_by+=("the Approver's own critical tier (\`approver_model_critical\`), including its adjudication round")
  [[ "${enabler_model_critical:-}" == "$model" ]] \
    && used_by+=("the Enabler's own critical tier (\`enabler_model_critical\`), both its adjudication and decide rounds")
  local used_by_text
  if (( ${#used_by[@]} > 0 )); then
    used_by_text="$(printf -- '- %s\n' "${used_by[@]}")"
  else
    used_by_text="- the stage that hit this refusal: \`$stage\`"
  fi

  local body_file="${cycle_dir:-${TMPDIR:-/tmp}}/credit-refusal-${model//[^A-Za-z0-9._-]/-}-${lane_label}.md"
  {
    printf '## This account has no usage credits left for one model\n\n'
    # shellcheck disable=SC2016  # the backticks are literal Markdown, not command substitution.
    printf -- '- model: `%s`\n- lane: `%s`\n- first refused: `%s`\n\n' \
      "$model" "$lane_label" "$first_seen"
    # shellcheck disable=SC2016  # the backticks are literal Markdown, not command substitution.
    printf 'The API refuses every request against this model with `credits_required`/`model_requires_usage_credits` — the current subscription plan needs purchased usage credits to run it, and they are exhausted. Every other model on this account keeps working; this is scoped to the one model named above, not the whole account.\n\n'
    printf '## What uses this model\n\n%s\n\n' "$used_by_text"
    # shellcheck disable=SC2016  # the backtick around credit_refusal_retry_interval_hours is literal Markdown, not command substitution.
    printf '## What to do\n\nEither buy usage credits for this account, or reconfigure the stage(s) above onto a model the current plan already covers. Either answer retires this escalation; until then the pipeline keeps retrying this model only once every `credit_refusal_retry_interval_hours`, not every cycle.\n\n'
    # shellcheck disable=SC2016  # the backtick around %s is literal Markdown, and $cycle_id/$node_name are interpolated by the outer double quotes below, not this printf's own single-quoted format string.
    printf -- '---\nItem: `%s` · raised by the Script (issue #3034)%s%s\n' \
      "$item_ref" \
      "${cycle_id:+ · cycle \`$cycle_id\`}" \
      "${node_name:+ · node \`$node_name\`}"
  } > "$body_file" 2>/dev/null || return 0

  local created
  if created="$(create_escalation_issue "$crash_loop_repo" "$item_ref" \
        "$enabler_escalation_label" \
        "$model is refused for usage credits ($lane_label lane) — not retried every cycle" \
        "$body_file")" && [[ -n "$created" ]]; then
    log_event "credit-refusal-escalated" "$(jq -nc --arg m "$model" --arg l "$lane" \
      --argjson n "${created%%$'\t'*}" --arg u "${created#*$'\t'}" \
      '{model: $m, lane: (if $l == "" then null else $l end), issue_number: $n, issue_url: $u}')"
  fi
  return 0
}
