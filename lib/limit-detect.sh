#!/usr/bin/env bash
#
# lib/limit-detect.sh — shared usage-limit / spend-cap detection.
#
# Sourced by agent-cycle.sh, review-cycle.sh, monitor-cycle.sh,
# scripts/node-health.sh and scripts/publish-dashboard.sh so the phrase
# pattern, the reset-time parsing and the union's limit reduction live in
# exactly one place and the detectors can't drift apart again (see
# TD26071401). The union readers below fold UNION_STREAM_JQ's tolerant event
# stream, so this file sources lib/union-stream.sh itself, as
# lib/fleet-sizing.sh does: a test or script that sources this file alone
# still gets readers that work.
#
# Claude emits (at least) two distinct "you've hit a limit" messages, and they
# need different downstream handling:
#   - Weekly/rolling usage limit — "You've hit your weekly limit · resets Jul
#     17, 4am (Pacific/Auckland)". Carries a parseable reset time: stand down
#     until exactly then.
#   - Monthly spend cap — "You've hit your monthly spend limit · raise it at
#     claude.ai/settings/usage". Carries no reset time; clears only when a
#     human raises the cap (or the billing month rolls over) — auto-retry
#     cannot fix it.
# Both share the stem "You've hit your ... limit", so a single case-insensitive
# `hit your .* limit` term catches every observed variant, alongside the
# original terms this project has looked for from the start.

# The tolerant raw-line event stream the union readers fold (#2037).
# shellcheck source=lib/union-stream.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/union-stream.sh"

# Case-insensitive ERE fed to `grep -E`. This is the one place either script's
# limit-phrase pattern comes from — do not inline a copy elsewhere. Anthropic's
# own phrasing only: `rate limit` already matches xAI's transient 429 text
# ("Too many requests: Rate limit exceeded …"), which is `stage_api_refusal`'s
# business (a short retry), not a weekly/monthly stand-down — issue #2135's own
# xAI phrases below are deliberately a disjoint set for exactly this reason.
#
# `credit balance is too low` (issue #2243) is the account-wide exhaustion
# refusal's own wording — "Your credit balance is too low to access the
# Anthropic API." — a 400 `invalid_request_error`, distinct from either limit
# above: it names no window and no plan rollover, and clears only on a top-up,
# which `limit_class_of` below grades `exhausted` rather than `other`. The
# Console's own monthly workspace-limit refusal ("You have reached your
# specified workspace API usage limits …", agent-ops#2243's 2026-10-16/17
# comments) needs no phrase of its own here: "usage limits" already matches
# `usage limit` above, which is what let it mis-fire as a bare `other`-class
# hit before this issue — `limit_class_of` and `limit_parse_console_reset`
# below are what fix that reading, not a new phrase.
LIMIT_PHRASE_REGEX='hit your .* limit|usage limit|rate limit|usage cap|quota exceeded|credit balance is too low'

# xAI's own "you've hit a limit" phrasing (issue #2135, from #2132's record
# and the review of #2132, PR #2195): a weekly/monthly usage limit ("too many
# requests", observed on the subscription lane) and a spend/credit cap
# ("resource has been exhausted", "used all available credits", "spending
# limit"), on the Grok Build substrate.
#
# "too many requests" also opens xAI's own transient 429 text ("Too many
# requests: Rate limit exceeded"), and `detect_and_log_limit_hit` below reads
# raw output text regardless of any refusal classification already applied to
# the same attempt — so a transient rate limit can still match this phrase
# and open an *estimated* stand-down for the xai provider alone. That
# mis-fire is bounded, not open-ended: neither this phrase nor xAI's 429 text
# contains "weekly"/"monthly", so `limit_class_of` grades it "other" and
# `limit_decide` falls back to `limit_cooldown_default_hours` (a few hours,
# not `LIMIT_LONG_COOLDOWN_HOURS`'s 24), and 2.1b's own probe — now run
# against xAI's own adapter (`limit_probe_model_for`) — retires it the moment
# the account next answers. Narrowing the phrase further would need telling
# xAI's two "too many requests" messages apart by more than substring
# matching, which this system has no evidence to do today.
XAI_LIMIT_PHRASE_REGEX='too many requests|resource has been exhausted|used all available credits|spending limit'

# limit_phrase_regex_for PROVIDER
# The phrase pattern `limit_phrase_in`/`limit_probe_verdict` should apply for
# PROVIDER: Anthropic's own `LIMIT_PHRASE_REGEX` for `anthropic` (and anything
# unrecognised, so a future provider with no table of its own here fails
# closed onto the one pattern this system has always used rather than
# matching nothing at all), `XAI_LIMIT_PHRASE_REGEX` for `xai`.
limit_phrase_regex_for() {
  case "$1" in
    xai) printf '%s' "$XAI_LIMIT_PHRASE_REGEX" ;;
    *)   printf '%s' "$LIMIT_PHRASE_REGEX" ;;
  esac
}

# limit_phrase_in FILE...
# True if any of the given files (missing files are silently ignored) contain
# a limit/quota phrase for $limit_phrase_provider (the caller's own
# `stage_provider`, or unset/empty) — `limit_phrase_regex_for` above's table.
# A variable rather than an argument, like `detect_and_log_limit_hit`'s own
# `stage_provider`/`stage_rate_limit_json` reads: every one of this
# function's three production callers (lib/candidate-select.sh,
# review-cycle.sh, monitor-cycle.sh) and every existing test call it with
# FILE... alone, so threading a new positional through all of them to carry
# one more piece of ambient per-stage context would touch far more call sites
# than it saves.
limit_phrase_in() {
  grep -qihE "$(limit_phrase_regex_for "${limit_phrase_provider:-anthropic}")" "$@" 2>/dev/null
}

# limit_narrow_to_phrase FILE...
# Prints only the line(s) of FILE... (missing files silently ignored) that
# carry $limit_phrase_provider's own limit/quota phrase — what `limit_decide`
# must be fed instead of the whole concatenated blob (agent-ops#3023): that
# blob is a stage's entire stdout+stderr, which can carry an ISO-8601-shaped
# timestamp with nothing to do with any reset clause — a node-health digest
# quoted into the stage's own prompt, a "last failed" note — and
# `limit_decide`'s own timestamp scan takes the *first* one it finds,
# unanchored to where the limit phrase actually sits. Confining it to the
# matched line(s) first means a resume_at can only ever come from text that
# is, in fact, part of the limit message. Same `limit_phrase_provider`
# variable-not-argument reasoning as `limit_phrase_in` just above.
limit_narrow_to_phrase() {
  grep -ihE "$(limit_phrase_regex_for "${limit_phrase_provider:-anthropic}")" "$@" 2>/dev/null || true
}

# limit_class_of TEXT
# Echoes "exhausted", "weekly", "monthly", or "other" depending on which class
# of limit the text describes. The class decides both which reset-time parse
# applies and how long the fallback cooldown should be when no reset time can
# be parsed.
#
# `exhausted` (issue #2243) covers both of Anthropic's own account-wide
# exhaustion refusals: the credit-balance-too-low `invalid_request_error`
# (no window, no rollover — clears only on a top-up, so 2.1b's probe is its
# only automatic exit) and the Console's own monthly workspace-limit refusal
# ("You have reached your specified workspace API usage limits …" — a stated
# reset date, parsed by `limit_parse_console_reset` below, so this one case
# carries `reset_known: true` where the first never can). Checked ahead of
# `monthly` so the Console message — which never says "monthly" itself, but
# would otherwise fall to `other` the way the 2026-10-17 incident observed —
# is graded by what it actually is rather than by the word it happens to omit.
#
# xAI's own three exhaustion texts ("resource has been exhausted", "used all
# available credits", "spending limit" — `XAI_LIMIT_PHRASE_REGEX` above,
# issue #2135) grade `exhausted` for the same reason, which issue #2243's own
# Exhaustion clause names alongside the Anthropic pair: each is a drained
# account rather than a window that rolls, so the short default cooldown
# would retry a lane that cannot answer until someone acts. xAI's fourth
# phrase, "too many requests", is deliberately absent — it also opens xAI's
# transient 429 text, so grading it `exhausted` would turn an ordinary retry
# into a long stand-down and a page.
#
# Unscoped by provider, like the rest of this function, and safe to be: the
# prose path reaches it only through `limit_phrase_in`, whose tables *are*
# provider-scoped and deliberately disjoint, so an Anthropic stage's text is
# never graded against xAI's phrases (nor the reverse). `monthly` is not
# shadowed either — "hit your monthly spend limit" does not contain
# "spending limit".
limit_class_of() {
  local text="$1"
  if grep -qiE 'credit balance is too low|reached your specified workspace .* usage limits|resource has been exhausted|used all available credits|spending limit' <<<"$text"; then
    echo exhausted
  elif grep -qiE 'weekly' <<<"$text"; then
    echo weekly
  elif grep -qiE 'monthly' <<<"$text"; then
    echo monthly
  else
    echo other
  fi
}

# limit_parse_console_reset TEXT
# Parses the Anthropic Console's own workspace-usage-limit reset clause —
# "You will regain access on 2026-11-01 at 00:00 UTC." (agent-ops#2243,
# reported against anthropics/claude-code#1047) — to the same concrete UTC
# ISO-8601 timestamp `limit_parse_human_reset` prints for the weekly clause.
# Returns 1 with no output when no such clause is present. The date and time
# are already UTC and already a fixed `YYYY-MM-DD`/`HH:MM` shape, so unlike
# the weekly clause this needs no year inference and no named-zone `TZ`
# resolution — straight substitution into the ISO-8601 shape this system
# writes everywhere else.
limit_parse_console_reset() {
  local text="$1"
  [[ "$text" =~ on[[:space:]]+([0-9]{4}-[0-9]{2}-[0-9]{2})[[:space:]]+at[[:space:]]+([0-9]{2}:[0-9]{2})[[:space:]]+UTC ]] \
    || return 1
  printf '%sT%s:00Z\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

# limit_parse_human_reset TEXT
# Parses a human-readable "resets <Month> <day>, <time> (<Named/Zone>)" clause
# (e.g. "resets Jul 17, 4am (Pacific/Auckland)") to a concrete UTC ISO-8601
# timestamp on stdout. Returns 1 with no output if no such clause is present.
#
# The message never states a year, so this assumes the next upcoming
# occurrence of that month/day, rolling forward a year if the naive parse
# would fall in the past.
#
# The named zone must be applied via TZ, not left in the string: `date -d`
# fed the whole "<time> (<Zone>)" text does not understand the parenthesised
# zone and silently ignores it. It must also NOT be combined with `date -u`
# in the same call — `-u` operates as though TZ were UTC0, which would
# override (not compose with) the named zone. So this parses in two steps:
# first resolve the local wall-clock time to an epoch under `TZ=<Zone>` with
# no `-u`, then format that epoch in UTC as a separate `date -u -d @<epoch>`
# call.
limit_parse_human_reset() {
  local text="$1" clause month day time tz year epoch now_epoch
  clause="$(grep -oiE "resets?[[:space:]]+[A-Za-z]+[[:space:]]+[0-9]{1,2},[[:space:]]*[0-9]{1,2}(:[0-9]{2})?[[:space:]]*[ap]m[[:space:]]*\([A-Za-z_/+-]+\)" <<<"$text" | head -n1 || true)"
  [[ -n "$clause" ]] || return 1

  shopt -s nocasematch
  if [[ "$clause" =~ ^resets?[[:space:]]+([A-Za-z]+)[[:space:]]+([0-9]{1,2}),[[:space:]]*([0-9]{1,2}(:[0-9]{2})?[[:space:]]*[ap]m)[[:space:]]*\(([A-Za-z_/+-]+)\)$ ]]; then
    month="${BASH_REMATCH[1]}"
    day="${BASH_REMATCH[2]}"
    time="${BASH_REMATCH[3]}"
    tz="${BASH_REMATCH[5]}"
  else
    shopt -u nocasematch
    return 1
  fi
  shopt -u nocasematch

  year="$(date -u +%Y)"
  epoch="$(TZ="$tz" date -d "$month $day $year $time" +%s 2>/dev/null)" || return 1
  now_epoch="$(date +%s)"
  if (( epoch < now_epoch )); then
    epoch="$(TZ="$tz" date -d "$month $day $((year + 1)) $time" +%s 2>/dev/null)" || return 1
  fi
  date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ
}

# LIMIT_LONG_COOLDOWN_HOURS: fallback stand-down for a weekly/monthly limit
# whose reset time couldn't be parsed at all (e.g. the spend-cap message,
# which never states one). `limit_cooldown_default` (a few hours) is sized
# for a transient rate limit, not a weekly or monthly one — at that cadence it
# would waste a retry roughly every 3 hours for days.
#
# It is an *upper bound*, not a prediction — and since the probe of
# requirement 2.1b, not the exit either. Every limit clears on its own at the
# plan's rollover, and this system has no way to learn when that is when the
# message does not say; so while an estimated stand-down is in force, every
# cycle asks the API directly (see `limit_probe_verdict` and the 2.1b
# block in agent-cycle.sh) and retires the stand-down the moment the account
# answers. What this constant bounds is how long the *record* can outlive the
# limit when every probe comes back inconclusive — a node whose probes cannot
# reach the API at all is a node whose cycles could not have run anyway. What
# it must never do is present the guess as a deadline — see `reset_known`
# below.
#
# Independent of `schedule.cycle_interval_minutes` (requirement 1d): bounded
# by the account provider's own weekly/monthly reset clock, not this
# installation's cadence.
LIMIT_LONG_COOLDOWN_HOURS=24

# limit_decide TEXT COOLDOWN_DEFAULT_HOURS
# Pure decision function (given a text blob, no file I/O): prints
# "<resume_at>\t<class>\t<reset_known>" — the exact fields
# detect_and_log_limit_hit() (lib/candidate-select.sh, sourced by
# agent-cycle.sh — #771) logs on a limit-hit event.
#   - resume_at:   parsed from an ISO-8601 timestamp if present, else from a
#                  human-readable weekly reset clause, else a fallback
#                  COOLDOWN_DEFAULT_HOURS (or LIMIT_LONG_COOLDOWN_HOURS for
#                  weekly/monthly phrasing) hours from now.
#   - class:       weekly | monthly | other (see limit_class_of).
#   - reset_known: true only when a reset time was actually stated in the
#                  message. False means `resume_at` is this system's own
#                  guess and carries no information about the real reset.
#
# `reset_known` replaced an earlier `needs_human` flag, which claimed the
# spend-cap case "clears only when a human raises the cap". That was wrong in
# a way that mattered: a hit limit has *two* exits — wait for the plan's
# rollover (no human involved) or raise the cap (a human, and only if they
# want it back sooner). Calling the first exit nonexistent turned an unknown
# reset time into an apparent dead end, and left the pipeline standing down on
# a fabricated deadline with no supported way to lift it. What the detector
# actually knows is narrower and is all this field now claims: whether the
# message stated a reset time.
limit_decide() {
  local text="$1" cooldown_default_hours="$2" resume_at="" class reset_known=true

  resume_at="$(grep -oihE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?Z' <<<"$text" | head -n1 || true)"
  if [[ -z "$resume_at" ]]; then
    # The Console's own "on <date> at <time> UTC" shape (issue #2243) is
    # tried before the weekly clause's named-zone parse: the two are
    # mutually exclusive shapes (one states "UTC" literally with no
    # parenthesised zone, the other always carries one), so trying either
    # first would do, but this order keeps the newer, narrower parse out of
    # the older one's way rather than the reverse.
    resume_at="$(limit_parse_console_reset "$text" 2>/dev/null || true)"
  fi
  if [[ -z "$resume_at" ]]; then
    resume_at="$(limit_parse_human_reset "$text" 2>/dev/null || true)"
  fi

  class="$(limit_class_of "$text")"

  if [[ -z "$resume_at" ]]; then
    reset_known=false
    # `exhausted` (issue #2243) joins `weekly`/`monthly` here for the same
    # reason: an account-wide credit exhaustion with no stated reset clears
    # only on a top-up, never on a timer this system could estimate from —
    # the short default below is sized for a transient rate limit, and would
    # waste a retry roughly every few hours against a limit that will not
    # lift until a human acts.
    if [[ "$class" == "weekly" || "$class" == "monthly" || "$class" == "exhausted" ]]; then
      resume_at="$(date -u -d "+${LIMIT_LONG_COOLDOWN_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)"
    else
      resume_at="$(date -u -d "+${cooldown_default_hours} hours" +%Y-%m-%dT%H:%M:%SZ)"
    fi
  fi

  printf '%s\t%s\t%s\n' "$resume_at" "$class" "$reset_known"
}

# limit_decide_structured INFO_JSON COOLDOWN_DEFAULT_HOURS
# The same `<resume_at>\t<class>\t<reset_known>` triple `limit_decide` prints,
# but read off the runner's own `rate_limit_info` object rather than parsed out
# of prose. Returns 1 with no output when the object says nothing usable.
#
# This is the better source wherever it exists, and worth saying why: the
# prose path exists because a limit used to be knowable only from the sentence
# the model printed, and a sentence has to be pattern-matched, may not state a
# reset time at all (the spend-cap message never does), and states it in a
# named zone that has to be resolved. `resetsAt` is an epoch. Where it is
# present the stand-down is a fact rather than an estimate, which is exactly
# the distinction `reset_known` was added to carry — and an estimated
# stand-down costs the fleet a probe every cycle until it clears.
#
# The class mapping follows what the fallback cooldown is for, not what the
# limit is called: a `seven_day*` limit is the long kind that
# `LIMIT_LONG_COOLDOWN_HOURS` exists for, and `five_hour` is not. It only
# matters when there is no `resetsAt` to use.
limit_decide_structured() {
  local info="${1:-}" cooldown_default_hours="${2:-3}" resets_at class reset_known resume_at
  [[ -n "$info" ]] || return 1
  jq -e 'type == "object"' <<<"$info" >/dev/null 2>&1 || return 1

  class="$(jq -r '
    (.rateLimitType // "" | tostring)
    | if startswith("seven_day") then "weekly" else "other" end' <<<"$info" 2>/dev/null)" || return 1

  resets_at="$(jq -r '.resetsAt // empty | tostring' <<<"$info" 2>/dev/null || true)"
  if [[ "$resets_at" =~ ^[0-9]+$ ]] && (( resets_at > 0 )); then
    resume_at="$(date -u -d "@$resets_at" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
  fi
  if [[ -n "${resume_at:-}" ]]; then
    reset_known=true
  else
    # No stated reset: fall back exactly as the prose path does, so the two
    # sources cannot produce differently-shaped stand-downs.
    reset_known=false
    if [[ "$class" == "weekly" ]]; then
      resume_at="$(date -u -d "+${LIMIT_LONG_COOLDOWN_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)"
    else
      resume_at="$(date -u -d "+${cooldown_default_hours} hours" +%Y-%m-%dT%H:%M:%SZ)"
    fi
  fi

  printf '%s\t%s\t%s\n' "$resume_at" "$class" "$reset_known"
}

# limit_sanitize_resume_at RESUME_AT TS COOLDOWN_DEFAULT_HOURS
# The sanity assertion agent-ops#3023 requires at the point a `limit-hit`
# event is written: prints RESUME_AT unchanged and returns 0 when it is
# strictly after TS (both ISO-8601 UTC) — the ordinary case, from either
# `limit_decide` or `limit_decide_structured`. Otherwise prints
# TS + COOLDOWN_DEFAULT_HOURS and returns 1, so the caller knows to log a
# warning naming the rejected value: a stand-down gates every retry on
# `resume_at > now`, so a `resume_at` that is not strictly after its own
# event's `ts` — sourced from something other than the message's own reset
# time, e.g. an unrelated earlier timestamp the extraction mistook for one —
# must never reach the log reading as already elapsed the moment it is
# recorded, which is exactly what let the approver's rate-limit kill loop
# (#3019) retry straight through a stand-down meant to hold it back.
limit_sanitize_resume_at() {
  local resume_at="$1" ts="$2" cooldown_default_hours="$3" r_epoch t_epoch hours
  r_epoch="$(date -u -d "$resume_at" +%s 2>/dev/null)" || r_epoch=0
  t_epoch="$(date -u -d "$ts" +%s 2>/dev/null)" || t_epoch="$(date +%s)"
  if (( r_epoch > t_epoch )); then
    printf '%s\n' "$resume_at"
    return 0
  fi
  # Truncated to whole hours, with a one-hour floor, because
  # `limit_cooldown_default` is schema-typed `number` (`exclusiveMinimum: 0`):
  # a fractional value like 0.5 is valid configuration and is not something
  # bash arithmetic can evaluate. Left unguarded that aborts this function
  # mid-rejection and prints nothing, so the caller assigns an *empty*
  # resume_at and the event is logged with one — which fails every downstream
  # `resume_at > now` comparison exactly as the stale value this function
  # exists to reject does. The floor matters for the same reason: a
  # sub-one-hour cooldown truncates to 0, and TS + 0 is not strictly after TS.
  hours="${cooldown_default_hours%%.*}"
  if [[ ! "$hours" =~ ^[0-9]+$ ]] || (( hours < 1 )); then hours=1; fi
  date -u -d "@$(( t_epoch + hours * 3600 ))" +%Y-%m-%dT%H:%M:%SZ
  return 1
}

# limit_probe_verdict OUT_TEXT [ERR_TEXT] [PROVIDER]
# Classify the transcript of one minimal probe invocation (requirement 2.1b:
# agent-cycle.sh spends it while an *estimated* stand-down is in force, asking
# the only authority on whether the limit is still real). OUT_TEXT is the
# probe's stdout — the headless JSON envelope — and ERR_TEXT its stderr; they
# arrive as two arguments because stray stderr diagnostics concatenated into
# the envelope would break the JSON parse (the same reason run_model_stage
# keeps the two files apart). PROVIDER (issue #2135) selects the phrase table
# `limit_phrase_regex_for` applies — the probe now runs against the frozen
# provider's own adapter, so its transcript carries that provider's own
# wording, not necessarily Anthropic's; empty/omitted defaults to `anthropic`,
# every call site before this issue. Prints exactly one of:
#   clear         the account answered — the limit behind the stand-down is
#                 gone, and the caller may retire it (both carriers)
#   limited       the transcript carries a limit phrase: still standing down
#   inconclusive  anything else — a timeout, a network failure, an empty or
#                 unparseable transcript. Says nothing about the limit, so
#                 the caller must change nothing on it.
#
# The phrase check runs first, over both streams, unconditionally: a limited
# probe's envelope is still well-formed JSON (the limit message arrives *in*
# `result`), and the one mistake this function must never make is reading
# "you've hit your … limit" as the account answering. Pure text-in,
# verdict-out — the `claude` invocation itself stays in agent-cycle.sh with
# every other one — so this can be regression-tested against canned
# transcripts.
limit_probe_verdict() {
  local out_text="$1" err_text="${2:-}" provider="${3:-anthropic}"
  if grep -qiE "$(limit_phrase_regex_for "$provider")" <<<"$out_text"$'\n'"$err_text"; then
    printf 'limited'
    return 0
  fi
  # The emptiness guard is not decoration: under jq 1.6, `jq -e` on empty
  # input exits 0 (fixed to exit 4 in 1.7), so without it an empty transcript
  # — the shape of every timeout — would read as the account answering.
  if [[ -n "${out_text//[[:space:]]/}" ]] \
     && jq -e 'type == "object" and (.is_error == false) and ((.result // "") != "")' \
       <<<"$out_text" >/dev/null 2>&1; then
    printf 'clear'
    return 0
  fi
  printf 'inconclusive'
}

# The usage-limit reduction of the fleet's event stream (requirement 2.1),
# defined once and read several ways below, so the stand-down check, its
# freeze escalation, `--status`, scripts/node-health.sh and the dashboard can
# never reduce the union differently.
#
# `limit_union_fold(NAMES)` folds UNION_STREAM_JQ's `union_events` over the
# events LIMIT_UNION_EVENTS declares, into one bucket per `provider` (issue
# #2135) *and then* per `lane` within it (issue #2242) —
# `.by["anthropic"]["api"]`, `.by["anthropic"]["subscription"]`, … — plus the
# empty-string bucket at each level for an event naming no provider (every
# `limit-hit` this system wrote before issue #2133) or no lane (every
# `limit-hit` written before this issue, and any `limit-cleared`/
# `limit-freeze-escalated` naming no lane, since "every lane" is still how
# `--clear-limit <provider>`/a freeze with no live hit behave with no lane
# named): "a record without one applies to every provider/lane" is the one
# rule, applied at both levels. A wildcard `limit-cleared`/
# `limit-freeze-escalated` resets or marks every bucket the fold has seen so
# far at the level(s) it names, not only the empty bucket — `limit_union_fold_for`/
# `limit_union_fold_for_lane` below are what re-widen a single
# provider's (or provider/lane's) answer to also honour the wildcard buckets,
# so a pre-#2133 or pre-#2242 record (or an explicit wildcard clear) still
# governs every provider or every lane, the same rule requirement 2.1's own
# `fleet/limit.json` carries (`limit_flag_record_for` below). Each leaf bucket
# answers three things, the same three `limit_union_state`/
# `limit_union_state_for` have always printed for the single-record fold this
# replaces:
#
#   record      the governing `limit-hit` for that bucket, or null.
#               Most-recent-wins within the bucket, so a `limit-cleared`
#               written after a `limit-hit` supersedes it. Without that, an
#               operator who resolved the limit had no way to say so: the
#               stand-down is checked before any stage runs, so no cycle
#               could ever succeed and clear it from the inside.
#   since       the `ts` of the earliest `limit-hit` in that bucket's current
#               uninterrupted window — everything after the bucket's last
#               `limit-cleared` — or null. This is how long that bucket has
#               been frozen, as distinct from when the freeze was last
#               *extended* (the governing record's own `ts`), and is what the
#               automatic-freeze escalation ages against (requirement 2;
#               #244): a freeze that keeps re-confirming itself must not keep
#               resetting the clock that decides when a human hears about it.
#   escalated   the `since` of every `limit-freeze-escalated` event that
#               named this bucket (or named none, and so named every bucket),
#               the escalation's once-per-freeze memory. There are few, so
#               all are kept.
#
# The stream is time-ordered by `fleet_logs`, which takes a damaged line apart
# before its sort, so each record the fold sees sits at its own timestamp's
# place. It is read as raw lines, each parsed on its own, never slurped: one
# line that does not parse made a slurp abort, so the reduction returned
# nothing and the fleet read "no limit in force" while one was (#2037). The
# stream also holds one record at a time, where the slurp held the whole
# union (#1649).
#
# A line that does not parse is skipped; a read that fails outright (jq
# killed, or its input unreadable) exits non-zero with jq's own error on
# stderr, so each caller can tell "no limit" from "could not read" and report
# the second (`guard_warn` in agent-cycle.sh, a `warning` event in the review
# and monitor cycles) rather than act on it silently.
LIMIT_UNION_EVENTS='limit-hit limit-cleared limit-freeze-escalated'
# shellcheck disable=SC2016  # jq's own $names/$e/$prov/$lane
LIMIT_UNION_JQ='
  def limit_union_bucket: {record: null, first: null, escalated: []};
  # The lane sub-buckets a provider bucket has already seen, plus the
  # lane-wildcard bucket itself — what a wildcard-lane clear/escalation
  # targets within one provider, mirroring limit_union_fold'\''s own
  # provider-wildcard targeting one level up.
  def limit_union_seen_lanes($prov_bucket):
    (($prov_bucket // {}) | keys_unsorted) + [""] | unique;
  def limit_union_fold($names):
    reduce union_events($names) as $e ({by: {}};
      ($e.provider // "") as $p |
      ($e.lane // "") as $l |
      if $e.event == "limit-hit" then
        .by[$p][$l] = ((.by[$p][$l]? // limit_union_bucket) | .record = $e | .first = (.first // $e))
      elif $e.event == "limit-cleared" then
        (if $p == "" then (.by | keys_unsorted) else [$p] end) as $pks |
        reduce $pks[] as $pk (.;
          (if $l == "" then limit_union_seen_lanes(.by[$pk]?) else [$l] end) as $lks |
          reduce $lks[] as $lk (.;
            .by[$pk][$lk] = ((.by[$pk][$lk]? // limit_union_bucket) | .record = null | .first = null)))
      elif $e.event == "limit-freeze-escalated" then
        (if $p == "" then (.by | keys_unsorted) else [$p] end) as $pks |
        reduce $pks[] as $pk (.;
          (if $l == "" then limit_union_seen_lanes(.by[$pk]?) else [$l] end) as $lks |
          reduce $lks[] as $lk (.;
            .by[$pk][$lk] = ((.by[$pk][$lk]? // limit_union_bucket) | .escalated += [$e.since | strings])))
      else . end)
    | .by |= map_values(map_values({record, since: (.first.ts // null), escalated}));
  def limit_union_bucket_or_empty($by; $prov; $lane):
    ($by[$prov][$lane]?) // {record: null, since: null, escalated: []};
  # The later of two buckets by resume_at, lexicographically — every
  # resume_at this system ever writes is the same fixed-width
  # `date -u ... +%Y-%m-%dT%H:%M:%SZ` shape, which sorts the same as text as
  # it does as time, the same assumption limit_later_record makes with
  # `date -d` instead.
  def limit_bucket_later($a; $b):
    if ($a.record != null) and (($b.record == null) or (($a.record.resume_at // "") > ($b.record.resume_at // "")))
    then $a else $b end;
  def limit_bucket_combine($buckets):
    ($buckets | reduce .[] as $c ({record: null, since: null, escalated: []}; limit_bucket_later(.; $c))) as $top |
    {record: $top.record, since: $top.since, escalated: ($buckets | map(.escalated) | add // [])};
  # limit_union_fold_for_lane: the exact (provider, lane) bucket, widened by
  # both wildcards — provider-wildcard/lane-wildcard, provider-wildcard/this
  # lane, this provider/lane-wildcard, this provider/this lane — "later
  # resume wins" applied across all four (issue #2242).
  def limit_union_fold_for_lane($names; $prov; $lane):
    limit_union_fold($names) as $u |
    limit_bucket_combine([
      limit_union_bucket_or_empty($u.by; ""; ""),
      limit_union_bucket_or_empty($u.by; ""; $lane),
      limit_union_bucket_or_empty($u.by; $prov; ""),
      limit_union_bucket_or_empty($u.by; $prov; $lane)
    ]);
  # limit_union_fold_for: PROV'\''s own answer collapsed across every lane
  # bucket the union has actually seen for it, plus the lane-wildcard
  # bucket — the answer every caller that does not distinguish lanes (the
  # dashboard, lib/enabler.sh, lib/refinement.sh, review-cycle.sh,
  # monitor-cycle.sh) has always read, now folded one level deeper without
  # changing what it means: a pre-#2242 record (no lane at all) lands in the
  # lane-wildcard bucket and is found here exactly as before. Dynamic over
  # whatever lanes $u.by[$prov] actually holds, like
  # limit_union_frozen_providers below, rather than two fixed names: a
  # record naming a lane other than "api"/"subscription" stays visible here
  # instead of silently reading as "not frozen" to every provider-level
  # reader.
  def limit_union_fold_for($names; $prov):
    limit_union_fold($names) as $u |
    limit_bucket_combine(
      [limit_union_bucket_or_empty($u.by; ""; "")] + (($u.by[$prov] // {}) | [.[]]));
  def limit_union_fold_collapsed($names):
    limit_union_fold($names) as $u |
    ([$u.by[] | .[]]) as $all |
    ($all | map(select(.record != null))) as $withrec |
    if ($withrec | length) == 0 then {record: null, since: null, escalated: ([$all[] | .escalated[]?])}
    else
      ($withrec | sort_by(.record.resume_at // "") | last) as $top |
      {record: $top.record, since: $top.since, escalated: ([$all[] | .escalated[]?])}
    end;
'

# limit_union_record  < JSONL on stdin
# The governing `limit-hit` record the stream implies, fleet-wide across every
# provider (the later of each bucket's own, by resume_at), or nothing when
# none is in force. Unchanged in name and shape since before issue #2135 — a
# caller that wants one provider's own answer takes `limit_union_record_for`
# instead. The reader for everything but the stand-down's own freeze
# escalation, which takes `limit_union_state` instead.
limit_union_record() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_collapsed($ARGS.positional) | .record | values' \
    --args $LIMIT_UNION_EVENTS
}

# limit_union_record_for PROVIDER  < JSONL on stdin
# limit_union_record, narrowed to PROVIDER: the later of its own bucket
# (collapsed across both lanes — issue #2242) and the wildcard bucket (every
# pre-#2133 event, and any fleet-wide limit-cleared/escalation) —
# requirement 2.1's "later resume wins", applied a second time inside the
# union itself. `limit_union_record_for_lane` below is the lane-scoped form.
limit_union_record_for() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_for($ARGS.positional; $prov) | .record | values' \
    --arg prov "${1:-}" --args $LIMIT_UNION_EVENTS
}

# limit_union_record_for_lane PROVIDER LANE  < JSONL on stdin
# limit_union_record_for, narrowed one level further to LANE (issue #2242):
# the later of the exact (PROVIDER, LANE) bucket and every bucket either
# field's own wildcard widens to — a record naming no lane applies to every
# lane of its provider, and a record naming no provider (every pre-#2133
# event) applies to every provider's every lane.
limit_union_record_for_lane() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_for_lane($ARGS.positional; $prov; $lane) | .record | values' \
    --arg prov "${1:-}" --arg lane "${2:-}" --args $LIMIT_UNION_EVENTS
}

# limit_standdown_since  < JSONL on stdin
# The `ts` of the earliest `limit-hit` in the current uninterrupted stand-down
# window, fleet-wide, or nothing when no live hit exists. Unchanged since
# before issue #2135; `limit_union_state_for` carries one provider's own
# `since` for a caller that needs it.
limit_standdown_since() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRr "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_collapsed($ARGS.positional) | .since | values' \
    --args $LIMIT_UNION_EVENTS
}

# limit_union_state  < JSONL on stdin
# All three fleet-wide answers in one pass, as one compact object —
# `{"record": {…}|null, "since": "…"|null, "escalated": ["…", …]}` — exactly
# as before issue #2135: the governing record across every provider (the
# later of each bucket's own, by resume_at), its own freeze start, and the
# union of every bucket's escalation memory. `--status`, scripts/node-health.sh
# and the dashboard's own fleet-wide badge read this unchanged;
# `limit_union_state_for` below is the per-provider form lib/standdown.sh,
# lib/enabler.sh, lib/refinement.sh, review-cycle.sh and monitor-cycle.sh read
# instead, now that a stand-down is scoped to the provider that hit it.
limit_union_state() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_collapsed($ARGS.positional)' \
    --args $LIMIT_UNION_EVENTS
}

# limit_union_state_for PROVIDER  < JSONL on stdin
# limit_union_state's own answer narrowed to one provider, collapsed across
# both of its lanes (issue #2242): the later of its wildcard bucket ("",
# every pre-#2133 record and every explicit fleet-wide
# --clear-limit/escalation), its lane-wildcard bucket (every pre-#2242
# record, naming this provider but no lane) and its two lane-named buckets,
# by resume_at — the same "later resume wins" limit_later_record applies
# across the union and the flag carrier, applied a second time inside the
# union itself. Prints the same `{"record":…,"since":…,"escalated":[…]}`
# shape limit_union_state has always printed, so a caller narrowing by
# provider alone — the dashboard, lib/enabler.sh, lib/refinement.sh,
# review-cycle.sh, monitor-cycle.sh — changes nothing about how it reads the
# answer. `limit_union_state_for_lane` below is the lane-scoped form
# lib/standdown.sh's own stand-down check uses instead.
limit_union_state_for() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_for($ARGS.positional; $prov)' \
    --arg prov "${1:-}" --args $LIMIT_UNION_EVENTS
}

# limit_union_state_for_lane PROVIDER LANE  < JSONL on stdin
# limit_union_state_for, narrowed one level further to LANE (issue #2242):
# the later of the exact (PROVIDER, LANE) bucket and every bucket either
# field's own wildcard widens to (see limit_union_record_for_lane above for
# the same widening, read for its own record alone). This is what
# lib/standdown.sh's stand-down check folds once per lane to decide whether
# *that* lane is open, and what its freeze escalation ages each lane's own
# `since` from.
limit_union_state_for_lane() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold_for_lane($ARGS.positional; $prov; $lane)' \
    --arg prov "${1:-}" --arg lane "${2:-}" --args $LIMIT_UNION_EVENTS
}

# limit_union_frozen_providers  < JSONL on stdin
# Every provider (the wildcard bucket included, printed as the empty string)
# the union currently names a live `limit-hit` for in *any* of its lanes —
# i.e. every provider bucket with at least one lane sub-bucket whose own
# `.record` is non-null — one per line, for a caller enumerating
# currently-frozen providers (the dashboard's badge, the Monitor's digest)
# rather than checking one at a time. Says nothing about whether that record
# has actually lapsed (`resume_at` in the past), about which of its lanes is
# the frozen one (`limit_union_frozen_lanes` below answers that), or about
# fleet/limit.json's own live flag — a caller wanting a provider's true
# current state still calls limit_governing_record_for for that provider.
limit_union_frozen_providers() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRr "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold($ARGS.positional) | .by
    | to_entries | map(select([.value[].record] | any(. != null)) | .key) | .[]' \
    --args $LIMIT_UNION_EVENTS
}

# limit_union_frozen_lanes  < JSONL on stdin
# Every (provider, lane) pair the union currently names a live `limit-hit`
# for, one compact `{"provider":…,"lane":…,"record":…}` object per line
# (issue #2242) — the lane-scoped counterpart of limit_union_frozen_providers
# above, for a caller that wants to name which lane is frozen rather than
# only which provider (scripts/node-health.sh's own `--ready`, requirement
# 58's `usage-limit-freeze` cause). The lane-wildcard bucket is printed with
# `lane: ""`, exactly as limit_union_frozen_providers prints a
# provider-wildcard record with
# `provider: ""` — a caller that cares to tell "every lane of this provider"
# apart from one specific lane reads that field.
limit_union_frozen_lanes() {
  # shellcheck disable=SC2086  # a word list by design
  jq -nRc "$UNION_STREAM_JQ $LIMIT_UNION_JQ"' limit_union_fold($ARGS.positional) | .by
    | to_entries[] | .key as $p | .value
    | to_entries[] | select(.value.record != null)
    | {provider: $p, lane: .key, record: .value.record}' \
    --args $LIMIT_UNION_EVENTS
}

# limit_later_record RECORD...
# Requirement 2.1's "later resume wins", over the records of both carriers —
# the log union and fleet/limit.json. Prints the governing record, or nothing
# when none of them names a resume time. Empty and unparseable arguments are
# skipped, so a caller can pass a carrier that is simply clear.
#
# Shared because three callers need the same answer — the stand-down check,
# `--status`, and `--clear-limit` — and a `--status` that disagreed with the
# check would be worse than no `--status` at all (requirement 34a).
limit_later_record() {
  local rec cand cand_epoch best="" best_epoch=0
  for rec in "$@"; do
    [[ -n "$rec" ]] || continue
    cand="$(jq -r '.resume_at // empty' <<<"$rec" 2>/dev/null || true)"
    [[ -n "$cand" ]] || continue
    cand_epoch="$(date -d "$cand" +%s 2>/dev/null || echo 0)"
    if (( cand_epoch > best_epoch )); then
      best_epoch="$cand_epoch"
      best="$rec"
    fi
  done
  if [[ -n "$best" ]]; then printf '%s' "$best"; fi
  return 0
}

# limit_flag_record_for RAW PROVIDER [LANE]
# fleet/limit.json's own record (RAW — fleet_flag_fetch's raw bytes, the one
# record the flag ever carries) narrowed to PROVIDER: itself when its own
# `provider` field is PROVIDER or is absent entirely (every record before
# issue #2133, and a hand-written or migrated fixture — "a record without one
# applies to every provider"), never otherwise, since the flag holds exactly
# one record and a different provider's own hit must not borrow it to stand a
# healthy provider down. With LANE given (issue #2242), additionally narrowed
# to LANE the same way one level down: the record's own `lane` field must be
# LANE or absent entirely (every record before this issue — "a record without
# one applies to every lane of its provider"). LANE omitted (every caller
# before this issue, and every caller that does not distinguish lanes) skips
# that second test outright, so a 2-argument call reads exactly as it always
# has — a record scoped to one lane of PROVIDER still answers it, the same
# "an old reader fails closed" direction #2135's own provider scoping chose.
# Prints nothing when RAW is empty, unparseable, or scoped to a different
# provider or (when LANE is given) a different lane.
#
# The flag therefore still carries only ever one (provider, lane) key's own
# fast, live-read stand-down at a time — writing a second provider's hit, or
# a second lane of the same provider's, overwrites it (`fleet_limit_publish`
# below), trading away the fast path's own speed advantage for whichever key
# is not the most recently hit, in favour of the slower (one fetch interval)
# but always-correct log union. Two keys frozen at once is the rare case; the
# common one is a single provider's single lane, for which the flag works
# exactly as it always has.
limit_flag_record_for() {
  local raw="$1" provider="$2" lane="${3:-}"
  [[ -n "$raw" ]] || return 0
  jq -c --arg p "$provider" --arg l "$lane" \
    'if (type == "object") and ((.provider // "") == "" or .provider == $p)
        and ($l == "" or (.lane // "") == "" or .lane == $l)
     then . else empty end' \
    <<<"$raw" 2>/dev/null || true
  return 0
}

# limit_governing_record_for STATE_REPO STATE_DIR PROVIDER [LANE]  < JSONL on stdin
# The one record requirement 2.1's "later resume wins" governs PROVIDER (or,
# with LANE given, that one lane of PROVIDER — issue #2242) by, combining the
# log union's own answer (limit_union_state_for, or limit_union_state_for_lane
# when LANE is given — both already folding in their own wildcard buckets)
# with the live flag, narrowed the same way by limit_flag_record_for above.
# Prints the governing record, or nothing when neither carrier names a live
# stand-down for the key asked about.
#
# The canonical statement of that resolution, for a caller that wants only
# the record and can afford a fresh flag fetch — and the one
# `docs/spec/dashboard/state.md` and `docs/spec/monitor.md` cite by name when
# they describe what their own readers compute. No production caller spends
# it today, for a different reason in each band, and each is deliberate
# rather than an oversight: the stand-down checks themselves
# (lib/standdown.sh, review-cycle.sh, monitor-cycle.sh) also need the union's
# own `since`/`escalated` for their freeze-escalation step, so they call
# limit_union_state_for/limit_union_state_for_lane directly rather than read
# the union twice; the live pre-launch re-checks (lib/enabler.sh,
# lib/refinement.sh, lib/coordinator-phase.sh) want the flag alone and take
# fleet_limit_resume_at_for; and scripts/publish-dashboard.sh must not fetch
# the flag at all, so it assembles the same two halves around its own cached
# copy. Kept, and regression-tested in test/toggle.test.sh, so those four
# spellings have one definition to agree with rather than four to drift from.
limit_governing_record_for() {
  local state_repo="$1" state_dir="$2" provider="$3" lane="${4:-}" union_record flag_record union_state
  if [[ -n "$lane" ]]; then
    union_state="$(limit_union_state_for_lane "$provider" "$lane")"
  else
    union_state="$(limit_union_state_for "$provider")"
  fi
  union_record="$(jq -c '.record // empty' <<<"$union_state" 2>/dev/null)"
  flag_record="$(limit_flag_record_for "$(fleet_flag_fetch "$state_repo" "$state_dir" limit)" "$provider" "$lane")"
  limit_later_record "$union_record" "$flag_record"
}

# limit_reset_known RECORD
# Whether a limit-hit event or fleet/limit.json record stated a real reset
# time. Reads the superseded `needs_human` when `reset_known` is absent, so a
# node running this code reports a peer's older event correctly during a
# rollout rather than silently calling every one of them authoritative.
#
# Left named `needs_human` deliberately (agent-ops#679): nothing ever writes
# it anymore, so renaming a wire-compatibility field read only for this
# cross-version fallback would buy a migration for nothing. It is also
# correct on its own merits regardless of `escalation_autonomy` — raising a
# spend cap is an owner-only act, so "needs a human" is what the old field
# actually meant.
limit_reset_known() {
  jq -r 'if has("reset_known") then .reset_known
         elif has("needs_human") then (.needs_human | not)
         else true end' <<<"${1:-{\}}" 2>/dev/null || printf 'true'
}

# limit_describe RESUME_AT CLASS RESET_KNOWN
# The one-line human explanation of a stand-down, shared by the dashboard
# banner and `--status` so they cannot describe the same state differently.
limit_describe() {
  local resume_at="$1" class="$2" reset_known="$3"
  if [[ "$reset_known" == "true" ]]; then
    printf 'until %s' "$resume_at"
    return 0
  fi
  printf 'with no stated reset; each cycle probes whether it has lifted — %s is only the estimated upper bound' "$resume_at"
  if [[ "$class" == "weekly" || "$class" == "monthly" ]]; then
    printf "%s" "; it clears at the plan's rollover — the next probe notices on its own — or sooner if you raise the cap; 'agent-cycle.sh --clear-limit' remains the manual override"
  elif [[ "$class" == "exhausted" ]]; then
    # Issue #2243: an exhausted account has no plan rollover to wait for —
    # the exit is an act on the account itself, a top-up or (for an xAI
    # spending limit) a raised limit, which the next probe (requirement
    # 2.1b) notices the moment it happens.
    printf "%s" "; it clears once the account's own credit is restored — topped up, or its spending limit raised — and the next probe notices on its own"
  fi
}

# limit_lane_cost_window PROVIDER LANE SINCE  < JSONL on stdin
# Issue #2243's own ledger reading: the sum of `cost_usd` on every `stage-end`
# event (requirement 33a, `lib/metering.sh`'s `metering_fields`) naming
# PROVIDER and LANE exactly, at or after SINCE (ISO-8601) — plus the earliest
# such event's own `ts`, which a spend-cap closure states its clearing time
# from (the window measured from when the spend in it actually began, not
# from the moment this node noticed the cap was reached). Prints
# "<sum>\t<earliest-ts-or-empty>". A null `cost_usd` (metering unavailable for
# that stage, e.g. a stage that never reached a billed call) contributes 0
# rather than aborting the sum.
#
# No wildcard folding, unlike every LIMIT_UNION_JQ reader above: a record
# naming no provider or no lane is never this lane's own spend, and folding
# it in would inflate a specific lane's figure with cost that may belong to
# the other lane, or predate lanes existing on this installation at all.
#
# Read as its own pass over the union, not reusing LIMIT_UNION_JQ's
# definitions — this reduction is over `stage-end`, never one of
# LIMIT_UNION_EVENTS, so sharing that macro's `$names` plumbing would buy
# nothing. `lane_closure` below is the one caller, and only ever when the
# lane's own config actually carries a threshold to measure against
# (requirement 2.6d's own retention window bounds how far back `balance_usd`
# may be trusted, not how far back this fold itself may read).
limit_lane_cost_window() {
  # -r (raw output), not -c: the result below is a bare tab-joined string,
  # and -c alone would print it JSON-quoted with a literal backslash-t
  # rather than an actual tab, breaking every `cut -f` caller downstream.
  jq -nRr "$UNION_STREAM_JQ"'
    [union_events(["stage-end"])
     | select((.provider // "") == $prov and (.lane // "") == $lane and (.ts // "") >= $since)] as $rows
    | (($rows | map(.cost_usd // 0) | add) // 0) as $sum
    | (($rows | map(.ts // "") | map(select(. != "")) | sort | first) // "") as $earliest
    | "\($sum)\t\($earliest)"' \
    --arg prov "$1" --arg lane "$2" --arg since "$3"
}

# LANE_CLOSURE_CACHE: lane_closure's own process-lifetime memo, keyed
# "<provider>/<lane>" — one cycle is one process, so this is "once per cycle"
# without a caller having to say so. Declared here rather than inside
# lane_closure itself so a test can inspect or reset it between cases.
declare -gA LANE_CLOSURE_CACHE=()

# lane_closure PROVIDER LANE STATE_REPO STATE_DIR UNION_LOG
# Issue #2243's one openness predicate for a credit-mix lane, superseding a
# bare `limit_governing_record_for` read wherever a caller must know not only
# whether a *usage-limit* stand-down governs LANE (issue #2242) but whether it
# is closed at all — the frozen-record check folded with the two ledger
# thresholds #2240 configured and this issue reads: `{"state":"open"}`, or
# `{"state":"closed","cause":"usage-limit"|"exhausted"|"spend-cap"|
# "balance-floor"|"balance-stale","resume_at":…,"reset_known":…}` (`resume_at`/
# `reset_known` present only for the three causes that ever carry a clearing
# time at all — `balance-floor`/`balance-stale` have none; they clear only
# when the operator restates the balance, which is a config write this
# process cannot see coming).
#
# UNION_LOG is a *path*, not stdin, deliberately (unlike every reader above):
# this function reads it twice over — once for the frozen-record check (via
# `limit_governing_record_for`), once more for the ledger's own cost fold —
# and a stream consumed once by the first read would leave the second with
# nothing. Every caller already holds the fleet union as a file on disk
# (`$union_log` in agent-cycle.sh, the same file `stage_lane_frozen` already
# reopens this way) rather than a live pipe, so this costs nothing new.
#
# Memoised in LANE_CLOSURE_CACHE above: the ledger half costs a full fold of
# the union's `stage-end` events, and a provider configuring a threshold at
# all is asked about by both this issue's own stand-down check (once, up
# front, so the fold never runs for the first time at a stage's own launch)
# and every later launch's lane draw within the same cycle — the second and
# further calls for the same (provider, lane) must answer instantly rather
# than re-paying that fold once per launch. One cache entry per key for the
# process's whole life is correct because nothing in a single cycle restates
# a lane's own ledger mid-flight: `fleet/mix.json` is read once, by
# `providers_apply_mix`, before any stage launches.
#
# Permissive (`open`) wherever a read cannot be trusted rather than guessed
# closed: STATE_REPO empty (no fleet to ask — the same "nothing to check"
# default `stage_lane_frozen` already takes), PROVIDER_LANES undeclared or
# carrying nothing for PROVIDER (an installation that configures no `lanes`
# block at all), or neither `spend_cap_usd` nor the balance trio set on LANE.
lane_closure() {
  local provider="$1" lane="$2" state_repo="${3:-}" state_dir="${4:-}" union_log="${5:-}"
  local key="$provider/$lane"
  if [[ -n "${LANE_CLOSURE_CACHE[$key]+set}" ]]; then
    printf '%s' "${LANE_CLOSURE_CACHE[$key]}"
    return 0
  fi

  local result='{"state":"open"}' now_epoch
  now_epoch="$(date +%s)"

  # 1. The frozen-record check (issue #2242): a live usage-limit or
  #    exhaustion stand-down, read exactly as `stage_lane_frozen` already
  #    does. `class: "exhausted"` (issue #2243) is reported as its own cause
  #    rather than folded into "usage-limit", so a caller can tell an
  #    account-wide credit exhaustion — which pages the owner at once,
  #    regardless of its sibling — from an ordinary weekly/monthly cooldown,
  #    which does not.
  if [[ -n "$state_repo" ]]; then
    local rec resume_at resume_epoch
    rec="$(limit_governing_record_for "$state_repo" "$state_dir" "$provider" "$lane" \
      < "${union_log:-/dev/null}" 2>/dev/null)"
    if [[ -n "$rec" ]]; then
      resume_at="$(jq -r '.resume_at // empty' <<<"$rec" 2>/dev/null)"
      if [[ -n "$resume_at" ]]; then
        resume_epoch="$(date -d "$resume_at" +%s 2>/dev/null || echo 0)"
        if (( resume_epoch > now_epoch )); then
          local rec_class cause reset_known
          rec_class="$(jq -r '.class // "other"' <<<"$rec" 2>/dev/null || echo other)"
          reset_known="$(limit_reset_known "$rec")"
          if [[ "$rec_class" == "exhausted" ]]; then cause=exhausted; else cause=usage-limit; fi
          result="$(jq -nc --arg c "$cause" --arg r "$resume_at" --argjson k "$reset_known" \
            '{state: "closed", cause: $c, resume_at: $r, reset_known: $k}' 2>/dev/null)"
          [[ -n "$result" ]] || result='{"state":"open"}'
        fi
      fi
    fi
  fi

  # 2. The ledger thresholds (issue #2243), only ever read when LANE's own
  #    config carries at least one — the common case, every installation
  #    that has not set a `lanes` block (or has, with no threshold inside
  #    it), pays nothing here at all.
  if [[ "$result" == '{"state":"open"}' ]] && declare -p PROVIDER_LANES >/dev/null 2>&1; then
    local lanes_json="${PROVIDER_LANES[$provider]:-}"
    if [[ -n "$lanes_json" && "$lanes_json" != "null" ]]; then
      local cap window bal as_of floor
      cap="$(jq -r --arg l "$lane" '.[$l].spend_cap_usd // 0' <<<"$lanes_json" 2>/dev/null)"
      [[ "$cap" =~ ^[0-9]+([.][0-9]+)?$ ]] || cap=0
      window="$(jq -r --arg l "$lane" '.[$l].spend_window_hours // 24' <<<"$lanes_json" 2>/dev/null)"
      [[ "$window" =~ ^[0-9]+$ ]] || window=24
      bal="$(jq -r --arg l "$lane" '.[$l].balance_usd // empty' <<<"$lanes_json" 2>/dev/null)"
      as_of="$(jq -r --arg l "$lane" '.[$l].balance_as_of // empty' <<<"$lanes_json" 2>/dev/null)"
      floor="$(jq -r --arg l "$lane" '.[$l].balance_floor_usd // empty' <<<"$lanes_json" 2>/dev/null)"

      # 2a. Balance floor / staleness — checked ahead of the spend cap: a
      #     stale balance is "unknown", not "open", and must not be
      #     overridden by a spend cap finding nothing wrong.
      if [[ -n "$floor" && -n "$bal" && -n "$as_of" ]]; then
        local as_of_epoch retained_days
        as_of_epoch="$(date -d "$as_of" +%s 2>/dev/null || echo 0)"
        retained_days="${analytics_retained_days:-0}"
        [[ "$retained_days" =~ ^[0-9]+$ ]] || retained_days=0
        if (( retained_days > 0 )) && (( as_of_epoch > 0 )) \
           && (( now_epoch - as_of_epoch > retained_days * 86400 )); then
          # Requirement 2.6d: a declared balance is trusted for at most
          # `analytics_retained_days` — older than that, the union this
          # node can read may no longer go back far enough to account for
          # every dollar spent since `balance_as_of`, so the subtraction
          # below would understate spend rather than merely omit it.
          # Closing is the safe direction to be wrong in; computing a
          # remaining figure that looks precise but may not be is not.
          result='{"state":"closed","cause":"balance-stale"}'
        else
          local spent remaining
          spent="$(limit_lane_cost_window "$provider" "$lane" "$as_of" \
            < "${union_log:-/dev/null}" 2>/dev/null | cut -f1)"
          [[ "$spent" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || spent=0
          remaining="$(jq -nc --argjson b "$bal" --argjson s "$spent" '$b - $s' 2>/dev/null)"
          [[ -n "$remaining" ]] || remaining=0
          if [[ "$(jq -nc --argjson r "$remaining" --argjson f "$floor" \
                   'if $r <= $f then "1" else "0" end' 2>/dev/null)" == '"1"' ]]; then
            result='{"state":"closed","cause":"balance-floor"}'
          fi
        fi
      fi

      # 2b. Spend cap — only once the balance check above has not already
      #     closed the lane, and only when a cap is actually set (0 means
      #     none, config.schema.json's own default).
      if [[ "$result" == '{"state":"open"}' ]] \
         && [[ "$(jq -nc --argjson c "$cap" 'if $c > 0 then "1" else "0" end' 2>/dev/null)" == '"1"' ]]; then
        local since spend earliest resume_at
        since="$(date -u -d "-${window} hours" +%Y-%m-%dT%H:%M:%SZ)"
        local window_reply
        window_reply="$(limit_lane_cost_window "$provider" "$lane" "$since" \
          < "${union_log:-/dev/null}" 2>/dev/null)"
        spend="$(cut -f1 <<<"$window_reply")"
        earliest="$(cut -f2 <<<"$window_reply")"
        [[ "$spend" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || spend=0
        if [[ "$(jq -nc --argjson s "$spend" --argjson c "$cap" \
                 'if $s >= $c then "1" else "0" end' 2>/dev/null)" == '"1"' ]]; then
          if [[ -n "$earliest" ]]; then
            resume_at="$(date -u -d "$earliest +${window} hours" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
          fi
          [[ -n "$resume_at" ]] || resume_at="$(date -u -d "+${window} hours" +%Y-%m-%dT%H:%M:%SZ)"
          result="$(jq -nc --arg r "$resume_at" \
            '{state: "closed", cause: "spend-cap", resume_at: $r, reset_known: true}' 2>/dev/null)"
          [[ -n "$result" ]] || result='{"state":"open"}'
        fi
      fi
    fi
  fi

  LANE_CLOSURE_CACHE["$key"]="$result"
  printf '%s' "$result"
}
