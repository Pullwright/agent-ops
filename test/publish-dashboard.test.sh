#!/usr/bin/env bash
#
# test/publish-dashboard.test.sh — regression tests for
# scripts/publish-dashboard.sh and scripts/publish-dashboard-launcher.sh.
#
# Four behaviours here have already failed in production, one is a scaling
# property, and one is an invariant the detail window's jq port could silently
# break, so they get tests rather than a careful reading:
#
#   the launcher's exit   a healthy window must end 0 — its status once came
#                         from the final tick's lock bookkeeping, so
#                         supercronic reported every successful window as a
#                         failure, every five minutes
#   the GitHub cadence    exactly one tick per window may spend API calls, and
#                         one must — the gate was once a wall-clock modulo that
#                         a cron-fired window could never satisfy, so the PR
#                         panels aged for half an hour at a time while the page
#                         around them said "data 3s ago"
#   the holed log         a container killed mid-append leaves NULs, and one NUL
#                         makes grep go quiet over the whole file — the damage
#                         is to every later read, not to the lines that were
#                         lost, so the launcher strips them and says so
#   the cost scan         batching must preserve the per-file semantics: the
#                         day cut-off, the model roll-up, tolerance of a torn
#                         envelope mid-write, and unconditional redaction
#   the process budget    a long history must not translate into thousands of
#                         jq forks per publish (tens of seconds under WSL2)
#   the transcript cap    TRANSCRIPT_CAP is a byte budget; jq's own string
#                         slicing counts codepoints, so a multi-byte-heavy
#                         transcript could blow well past the cap and grow
#                         data.js — exactly the size concern this budget exists
#                         for
#   the argv cap          the void extract grows with the log and once rode
#                         into the assemble as an --argjson, so at 132539 bytes
#                         `execve` refused it and every dashboard on the fleet
#                         froze at once (requirement 4g)
#   the failed assemble   whatever kills that jq, an empty payload must not be
#                         written over a good data.js and reported as a write
#   the cycle-less event  the union carries records no cycle produced, and
#                         grouping them by .cycle is a fatal jq error rather
#                         than a null row — one such record blanked Recent
#                         cycles fleet-wide for ten days, and the page read the
#                         empty list as an idle fleet and said so
#   the failed render     that same window is one jq program, so a fault in it
#                         empties every row at once; the publish must still
#                         complete, but must say what happened rather than
#                         serving the wreckage as a fleet that ran nothing
#
# No network and no GitHub: every publish runs --no-github against a
# synthesised state dir (a throwaway HOME, since config.json's state_dir is
# ~-relative). No test framework is used (none exists elsewhere in this
# repo). Run directly:
#
#   ./test/publish-dashboard.test.sh
#
# Exit status is 0 iff every assertion passed.

# As in test/model-id.test.sh: version 0.10 of the linter reads two helpers here
# as unreachable, because the only calls to them are inside command
# substitutions.
# shellcheck disable=SC2317

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUBLISH="$SCRIPT_DIR/scripts/publish-dashboard.sh"
LAUNCHER="$SCRIPT_DIR/scripts/publish-dashboard-launcher.sh"
# shellcheck source=lib/scratch.sh
. "$SCRIPT_DIR/lib/scratch.sh"
# `node_time_state_fold` alone: the constraint-account assertion folds the
# fixture log itself, unreduced, as the expected value (agent-ops#2429).
# shellcheck source=lib/node-time-state.sh
. "$SCRIPT_DIR/lib/node-time-state.sh"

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
    printf 'FAIL - %s\n     expected to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

assert_lacks() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n' "$desc" "$needle"
    failures=$(( failures + 1 ))
  fi
}

# The Publisher resolves CONFIG_FILE from its own location and iterates every
# configured repository, so a count like "15 calls across 3 repos" below is a
# function of config.json rather than a constant: read it back, never write it
# down. Adding or removing a repository is a configuration change, and must not
# oblige anyone to re-derive an assertion here.
REPO_COUNT="$(jq '.repos | length' "$SCRIPT_DIR/config.json")"

# Two of those repositories are named by fixtures further down — the GitHub
# stubs answer per-repository paths for them, and the `.github.inputs[<slug>]`
# assertions key on them. Counts are derived above, so adding or removing a
# repository needs nothing here; *renaming* one of these two still does, and
# this says so in one line rather than as a scattering of missing-key failures
# 900 lines apart (TD-PPagop-26090610).
PUB_REPO_ISSUES="Poetic-Poems/poetic"
PUB_REPO_TECH_DEBT="Pullwright/agent-ops"
for pub_repo in "$PUB_REPO_ISSUES" "$PUB_REPO_TECH_DEBT"; do
  if jq -e --arg r "$pub_repo" 'any(.repos[]; .slug == $r)' "$SCRIPT_DIR/config.json" >/dev/null; then
    continue
  fi
  printf 'FAIL - the repositories this suite'"'"'s fixtures name are configured\n     %s is not among config.json'"'"'s repos, and the fixtures below name it\n' \
    "$pub_repo"
  failures=$(( failures + 1 ))
done

# --- A node --------------------------------------------------------------------
# Each node is a HOME: config.json's state_dir is ~-relative, so a throwaway
# home is a throwaway state dir.
new_home() {  # new_home <name> -> prints its HOME
  local home="$tmp_dir/$1"
  mkdir -p "$home/.local/state/poetic-agents/cycles"
  printf '%s' "$home"
}

# A pid nothing holds, in *this* namespace — the point of the lock-liveness
# tests below is that a foreign-host lock must not be judged by `kill -0`
# even when it would (wrongly) say "dead" here.
dead_pid() {
  local p
  for (( p = $(cat /proc/sys/kernel/pid_max 2>/dev/null || echo 32768) - 1; p > 300; p-- )); do
    kill -0 "$p" 2>/dev/null || { printf '%s' "$p"; return 0; }
  done
  printf '4194303'
}

# One stage envelope, the shape `claude -p --output-format json` writes: a
# single line of compact JSON. Costs are chosen float-exact (quarters) so jq's
# additions compare cleanly. `modelUsage`'s one entry carries `costUSD` equal
# to the whole `total_cost_usd`, matching a real single-model envelope, so
# `by_model`/`cost_rows` (issue #536) attribute the cost to `model` exactly as
# the older assertions, written before the per-model split existed, expect.
make_cycle() {  # make_cycle <home> <cid> <cost> <model> [result-text]
  local home="$1" cid="$2" cost="$3" model="$4" result="${5:-ok}"
  local d="$home/.local/state/poetic-agents/cycles/$cid"
  mkdir -p "$d"
  printf '{"type":"result","subtype":"success","total_cost_usd":%s,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"%s":{"costUSD":%s}},"result":"%s"}' \
    "$cost" "$model" "$cost" "$result" > "$d/coordinator.out"
}

# One stage of one cycle, for the cost roll-ups. `make_cycle` above is the
# single-stage shorthand the older assertions are written against; this is the
# same envelope with the actor named, since which agent spent it is now a
# dimension of its own.
make_stage() {  # make_stage <home> <cid> <stage> <cost> <model>
  local d="$1/.local/state/poetic-agents/cycles/$2"
  mkdir -p "$d"
  printf '{"type":"result","subtype":"success","total_cost_usd":%s,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"%s":{"costUSD":%s}},"result":"ok"}' \
    "$4" "$5" "$4" > "$d/$3.out"
}

# The repository-review pipeline's record: same envelope, a sibling
# directory, and one transcript per repository reviewed.
make_review() {  # make_review <home> <review-id> <repo-slug> <cost> <model>
  local d="$1/.local/state/poetic-agents/reviews/$2"
  mkdir -p "$d"
  printf '{"type":"result","subtype":"success","total_cost_usd":%s,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"%s":{"costUSD":%s}},"result":"ok"}' \
    "$4" "$5" "$4" > "$d/reviewer-${3//\//_}.out"
}

run_publish() {  # run_publish <home> [env assignments…]
  local home="$1"; shift
  env HOME="$home" "$@" "$PUBLISH" --no-github >/dev/null 2>&1
}

run_publish_now() {  # run_publish_now <home> <now-iso8601> [env assignments…]
  local home="$1" now="$2"; shift 2
  env HOME="$home" "$@" "$PUBLISH" --no-github --now "$now" >/dev/null 2>&1
}

data_of() {  # the JSON inside data.js, wrapper stripped
  local home="$1"
  tail -n +2 "$home/.local/state/poetic-agents/dashboard/data.js" \
    | sed -e '1s/^window\.DASHBOARD_DATA = //' -e '$ s/;$//'
}

stamp_of() {  # the JSON inside stamp.js, wrapper stripped
  local home="$1"
  sed -e '1s/^window\.DASHBOARD_STAMP = //' -e '$ s/;$//' \
    "$home/.local/state/poetic-agents/dashboard/stamp.js"
}

today="$(date -u +%Y%m%dT%H%M%SZ)"
today_day="${today:0:8}"
export DASHBOARD_TODAY="$today_day"

# --- The scan's semantics -------------------------------------------------------
a="$(new_home nodeA)"
# Three cycles today: 0.25 + 0.50 on model-a, 0.25 on model-b; the first
# carries a token and a /home path in its transcript for the redaction check.
make_cycle "$a" "${today_day}T010000Z-11" 0.25 model-a \
  "token ghp_0123456789abcdefXYZ0123 in /home/fixtureuser/secret"
make_cycle "$a" "${today_day}T020000Z-12" 0.50 model-a
make_cycle "$a" "${today_day}T030000Z-13" 0.25 model-b
# One cycle far outside COST_SCAN_DAYS: must not count.
make_cycle "$a" "20200101T000000Z-1" 99 model-old
# One torn envelope (a stage mid-write), named to sort after everything else
# so only itself is at stake in the final batch.
mkdir -p "$a/.local/state/poetic-agents/cycles/${today_day}T235959Z-99"
printf '{"partial":' > "$a/.local/state/poetic-agents/cycles/${today_day}T235959Z-99/coordinator.out"
# The newest *parseable* cycle gets an event stream entry carrying the node
# field the pipelines stamp; the publisher must surface it per cycle. (The
# torn cycle above is skipped from the detail list — its stages don't parse —
# so it cannot anchor this assertion.)
printf '{"ts":"2026-01-01T00:00:00Z","cycle":"%sT030000Z-13","node":"nodeA-test","event":"cycle-start"}\n' \
  "$today_day" > "$a/.local/state/poetic-agents/log.jsonl"

run_publish "$a"
assert_eq "publish exits 0" "0" "$?"

data="$(data_of "$a")"
jq -e . <<<"$data" >/dev/null 2>&1
assert_eq "data.js payload is valid JSON" "0" "$?"

assert_eq "spend total honours the day cut-off and survives the torn envelope" \
  "1" "$(jq -r '.counts.spend_total_usd' <<<"$data")"
assert_eq "spend today matches" \
  "1" "$(jq -r '.counts.spend_today_usd' <<<"$data")"
assert_eq "by_model rolls up per model" \
  "0.75" "$(jq -r '.counts.by_model[] | select(.model=="model-a") | .usd' <<<"$data")"
assert_eq "by_day buckets by the cycle directory's day" \
  "1" "$(jq -r --arg d "$today_day" '.counts.by_day[] | select(.day==$d) | .usd' <<<"$data")"
assert_eq "a cycle surfaces the node that produced it" "nodeA-test" \
  "$(jq -r '.cycles[0].node' <<<"$data")"
assert_eq "a torn envelope still drops its whole cycle" "0" \
  "$(jq -r --arg d "$today_day" '[.cycles[] | select(.id == ($d + "T235959Z-99"))] | length' <<<"$data")"

# recent_costs backs the dashboard's "today (local)"/"last 24h" toggle (#186):
# each row needs the cycle's own instant, not just its GMT day.
assert_eq "recent_costs carries one row per today cycle" \
  "3" "$(jq -r '.counts.recent_costs | length' <<<"$data")"
assert_eq "recent_costs sums to the same total as the GMT day it came from" \
  "1" "$(jq -r '[.counts.recent_costs[].cost] | add' <<<"$data")"
assert_eq "every recent_costs row carries a real ISO instant" "3" \
  "$(jq -r '[.counts.recent_costs[].ts | select(test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))] | length' <<<"$data")"
assert_eq "the cycle far outside COST_SCAN_DAYS is excluded from recent_costs too" \
  "0" "$(jq -r '[.counts.recent_costs[].ts | select(startswith("2020"))] | length' <<<"$data")"

# cost_rows backs the model/actor charts' own time-frame selector (issue
# #334): the same window as by_day/by_model/by_actor, but un-summed, so the
# page can re-aggregate over whatever span the reader picks.
assert_eq "cost_rows carries one row per in-window cycle" \
  "3" "$(jq -r '.counts.cost_rows | length' <<<"$data")"
assert_eq "cost_rows sums to the same total as spend_total_usd" \
  "1" "$(jq -r '[.counts.cost_rows[].usd] | add' <<<"$data")"
assert_eq "each cost_rows entry carries day, model and actor" "3" \
  "$(jq -r '[.counts.cost_rows[] | select(.day != null and .model != null and .actor != null)] | length' <<<"$data")"
assert_eq "and each carries the transcript's own cycle id too" "3" \
  "$(jq -r '[.counts.cost_rows[] | select(.cycle != null)] | length' <<<"$data")"
assert_eq "the cycle far outside COST_SCAN_DAYS is excluded from cost_rows too" \
  "0" "$(jq -r '[.counts.cost_rows[] | select(.model=="model-old")] | length' <<<"$data")"

# --- The model dimension is exact, not approximate (issue #536) ------------
# `scripts/publish-dashboard.sh` used to attribute a transcript's whole
# `total_cost_usd` to `(.modelUsage | keys)[0]` — jq's `keys` sorts, so a
# transcript that spent on two models credited all of it to whichever sorted
# first (systematically Haiku, ahead of Opus and Sonnet). The fix reads each
# `modelUsage` entry's own `costUSD` and sums them independently per model.
m="$(new_home nodeM)"
mcid="${today_day}T060000Z-61"
mkdir -p "$m/.local/state/poetic-agents/cycles/$mcid"
printf '{"type":"result","subtype":"success","total_cost_usd":0.7,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"claude-haiku-4-5-20251001":{"costUSD":0.1},"claude-sonnet-5":{"costUSD":0.6}},"result":"ok"}' \
  > "$m/.local/state/poetic-agents/cycles/$mcid/coordinator.out"
# A transcript with no readable modelUsage (empty map here; an absent or
# malformed one degrades the same way) must still contribute its whole cost
# to the day and actor totals, and must not vanish from by_model — it lands
# under "unknown" instead of being dropped, since the cost is real even
# though its model attribution is not.
ucid="${today_day}T060100Z-62"
mkdir -p "$m/.local/state/poetic-agents/cycles/$ucid"
printf '{"type":"result","subtype":"success","total_cost_usd":0.05,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{},"result":"ok"}' \
  > "$m/.local/state/poetic-agents/cycles/$ucid/coordinator.out"

run_publish "$m"
mdata="$(data_of "$m")"

assert_eq "a two-model transcript credits Sonnet only its own costUSD" \
  "0.6" "$(jq -r '.counts.by_model[] | select(.model=="claude-sonnet-5") | .usd' <<<"$mdata")"
assert_eq "and credits Haiku only its own costUSD, not the whole transcript" \
  "0.1" "$(jq -r '.counts.by_model[] | select(.model=="claude-haiku-4-5-20251001") | .usd' <<<"$mdata")"
assert_eq "summing every by_model row reproduces both transcripts total_cost_usd to the cent" \
  "0.75" "$(jq -r '[.counts.by_model[].usd] | add' <<<"$mdata")"
assert_eq "a transcript with no readable modelUsage lands under unknown rather than being dropped" \
  "0.05" "$(jq -r '.counts.by_model[] | select(.model=="unknown") | .usd' <<<"$mdata")"
assert_eq "cost_rows carries one row per (transcript × model): two for the split cycle, one for unknown" \
  "3" "$(jq -r '.counts.cost_rows | length' <<<"$mdata")"
# The two rows a single transcript split into (issue #536) must carry that
# transcript's one `cycle` id, not two — the model/actor time-frame
# selector's client-side re-aggregation dedupes windowed `by_actor.n` on it,
# and a mismatch here would silently double-count this transcript's one
# stage run the moment a reader narrowed the window off "Lifetime".
assert_eq "the split cycle's two rows share one cycle id" "1" \
  "$(jq -r --arg cid "$mcid" '[.counts.cost_rows[] | select(.model=="claude-sonnet-5" or .model=="claude-haiku-4-5-20251001") | .cycle] | unique | map(select(. == $cid)) | length' <<<"$mdata")"
assert_eq "by_day still counts transcripts, not model touches: two transcripts, not three" \
  "2" "$(jq -r --arg d "$today_day" '.counts.by_day[] | select(.day==$d) | .n' <<<"$mdata")"
assert_eq "and by_day sums the same total_cost_usd either way" \
  "0.75" "$(jq -r --arg d "$today_day" '.counts.by_day[] | select(.day==$d) | .usd' <<<"$mdata")"
assert_eq "by_actor is not inflated by the per-model split either: two transcripts, not three" \
  "2" "$(jq -r '.counts.by_actor[] | select(.actor=="coordinator") | .n' <<<"$mdata")"
assert_eq "and by_actor sums the same total regardless of how many models a transcript touched" \
  "0.75" "$(jq -r '.counts.by_actor[] | select(.actor=="coordinator") | .usd' <<<"$mdata")"

# --- The lane dimension (issue #2239, D30) ----------------------------------
# One transcript per lane — api, subscription — each with a sibling
# `<stage>.stream.jsonl` carrying the first `system`/`init` event the lane is
# read off, plus one transcript with no stream at all (pruned, or a peer's
# own non-replicated copy): it must roll up as "unknown" rather than being
# dropped or guessed.
l="$(new_home nodeL)"
lcid_api="${today_day}T070000Z-71"
lcid_sub="${today_day}T070100Z-72"
lcid_unknown="${today_day}T070200Z-73"
ld="$l/.local/state/poetic-agents/cycles"
mkdir -p "$ld/$lcid_api" "$ld/$lcid_sub" "$ld/$lcid_unknown"
printf '{"type":"result","subtype":"success","total_cost_usd":0.3,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"model-a":{"costUSD":0.3}},"result":"ok"}' \
  > "$ld/$lcid_api/coordinator.out"
printf '{"type":"system","subtype":"init","apiKeySource":"ANTHROPIC_API_KEY"}\n' \
  > "$ld/$lcid_api/coordinator.stream.jsonl"
printf '{"type":"result","subtype":"success","total_cost_usd":0.2,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"model-a":{"costUSD":0.2}},"result":"ok"}' \
  > "$ld/$lcid_sub/coordinator.out"
printf '{"type":"system","subtype":"init","apiKeySource":"none"}\n' \
  > "$ld/$lcid_sub/coordinator.stream.jsonl"
printf '{"type":"result","subtype":"success","total_cost_usd":0.1,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"model-a":{"costUSD":0.1}},"result":"ok"}' \
  > "$ld/$lcid_unknown/coordinator.out"
# No stream file at all for this one.

run_publish "$l"
ldata="$(data_of "$l")"

assert_eq "by_lane has exactly the three rows: api, subscription, unknown" \
  '["api","subscription","unknown"]' \
  "$(jq -cS '.counts.by_lane | map(.lane) | sort' <<<"$ldata")"
assert_eq "the api-lane transcript's cost lands under by_lane's api row" \
  "0.3" "$(jq -r '.counts.by_lane[] | select(.lane=="api") | .usd' <<<"$ldata")"
assert_eq "the subscription-lane transcript's cost lands under by_lane's subscription row" \
  "0.2" "$(jq -r '.counts.by_lane[] | select(.lane=="subscription") | .usd' <<<"$ldata")"
assert_eq "the streamless transcript's cost lands under by_lane's unknown row, not dropped" \
  "0.1" "$(jq -r '.counts.by_lane[] | select(.lane=="unknown") | .usd' <<<"$ldata")"
assert_eq "by_lane's three rows sum to spend_total_usd" \
  "true" "$(jq -r '(([.counts.by_lane[].usd] | add) == .counts.spend_total_usd)' <<<"$ldata")"
assert_eq "cost_rows carries lane per row too, matching by_lane's own reading" \
  "true" "$(jq -r --arg cid "$lcid_api" \
    '.counts.cost_rows[] | select(.cycle==$cid) | (.lane=="api")' <<<"$ldata")"

# --- A torn stream must not cost its neighbours their lane (issue #2239) ----
# A stage killed on `inactivity`/`backstop` tears its stream's final line by
# construction, and jq abandons a whole invocation at its first parse error.
# Read in one batch, a single torn stream would report every readable stream
# behind it in that batch as `unknown`; read one file per invocation, it costs
# nothing beyond its own torn tail — and not even that, since the `init` it
# recorded before the tear has already been emitted by the time jq gives up.
# The torn cycle's id sorts first, so it really is ahead of the readable one
# in the scan's own `sort -z` order rather than incidentally behind it.
t="$(new_home nodeT)"
tcid_torn="${today_day}T065900Z-70"
tcid_good="${today_day}T070000Z-71"
td="$t/.local/state/poetic-agents/cycles"
mkdir -p "$td/$tcid_torn" "$td/$tcid_good"
printf '{"type":"result","subtype":"success","total_cost_usd":0.4,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"model-a":{"costUSD":0.4}},"result":"ok"}' \
  > "$td/$tcid_torn/coordinator.out"
# A good `init`, then a final line torn mid-write — no trailing newline.
printf '{"type":"system","subtype":"init","apiKeySource":"none"}\n{"type":"assistant","message":{"con' \
  > "$td/$tcid_torn/coordinator.stream.jsonl"
printf '{"type":"result","subtype":"success","total_cost_usd":0.3,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"model-a":{"costUSD":0.3}},"result":"ok"}' \
  > "$td/$tcid_good/coordinator.out"
printf '{"type":"system","subtype":"init","apiKeySource":"ANTHROPIC_API_KEY"}\n' \
  > "$td/$tcid_good/coordinator.stream.jsonl"

run_publish "$t"
tdata="$(data_of "$t")"

assert_eq "the readable stream scanned behind a torn one still reports its real lane" \
  "0.3" "$(jq -r '.counts.by_lane[] | select(.lane=="api") | .usd' <<<"$tdata")"
assert_eq "and the torn stream still yields the lane it recorded before the tear" \
  "0.4" "$(jq -r '.counts.by_lane[] | select(.lane=="subscription") | .usd' <<<"$tdata")"
assert_eq "so nothing in this fixture falls to unknown at all" \
  "[]" "$(jq -cS '.counts.by_lane | map(select(.lane=="unknown"))' <<<"$tdata")"
assert_eq "cost_rows agrees per row for the stream behind the torn one" \
  "true" "$(jq -r --arg cid "$tcid_good" \
    '.counts.cost_rows[] | select(.cycle==$cid) | (.lane=="api")' <<<"$tdata")"

# --- A stream carrying two init events takes the first, as the adapter does -
# `lib/substrate-claude-code.sh`'s `substrate_claude_code_lane_of` reads the
# *first* `system`/`init` event (its own `head -n 1`); this roll-up must not
# disagree with the authoritative per-stage record by picking an arbitrary one.
printf '{"type":"system","subtype":"init","apiKeySource":"none"}\n{"type":"system","subtype":"init","apiKeySource":"ANTHROPIC_API_KEY"}\n' \
  > "$td/$tcid_good/coordinator.stream.jsonl"
run_publish "$t"
tdata2="$(data_of "$t")"
assert_eq "the first init event decides the lane, not the last" \
  "0.7" "$(jq -r '.counts.by_lane[] | select(.lane=="subscription") | .usd' <<<"$tdata2")"
assert_eq "and no api row survives, since neither stream's first init names one" \
  "[]" "$(jq -cS '.counts.by_lane | map(select(.lane=="api"))' <<<"$tdata2")"

# --- cost_rows carries what the money bought (issue #593, D21) -------------
# The join is against the fleet-wide event union (log.jsonl), not
# cycles.json — this fixture never runs a real cycle, so the union is just
# the hand-written lines below. Five attribution cases:
#   coordinator/implementer/reviewer, same cycle as a real selection+outcome:
#     attributed:true, carrying that cycle's repo/item/source/outcome
#   enabler, sharing that same cycle's directory (and so its cycle id):
#     attributed:false — the Enabler spent on a different item than the one
#     the cycle itself selected, so inheriting the cycle's facts would lie
#   project-reviewer, from reviews/ rather than cycles/: attributed:false —
#     the review pipeline logs to review-log.jsonl, never log.jsonl, so its
#     cycle id is never in the union at all
#   coordinator whose own cycle never logged anything (rotated out, or never
#     written): attributed:false, same as the two cases above
w="$(new_home nodeW)"
wcid="${today_day}T070000Z-71"
make_stage "$w" "$wcid" coordinator 0.10 model-a
make_stage "$w" "$wcid" implementer 0.20 model-a
make_stage "$w" "$wcid" reviewer 0.05 model-a
make_stage "$w" "$wcid" enabler 0.03 model-a
{
  printf '{"ts":"2026-01-01T00:00:00Z","cycle":"%s","node":"nodeW","event":"selection","repo":"Poetic-Poems/poetic","item":"42","source":"tech-debt","model":"model-a","title":"a title"}\n' "$wcid"
  printf '{"ts":"2026-01-01T00:05:00Z","cycle":"%s","node":"nodeW","event":"pr-ready","repo":"Poetic-Poems/poetic","pr_url":"https://github.com/Poetic-Poems/poetic/pull/1"}\n' "$wcid"
} > "$w/.local/state/poetic-agents/log.jsonl"
# A cycle that never logged anything at all — no events in the union — but
# still has a real transcript, so its cost must still surface, unattributed.
wcid2="${today_day}T070100Z-72"
make_stage "$w" "$wcid2" coordinator 0.15 model-b
make_review "$w" "${today_day}T070200Z-73" "Pullwright/agent-ops" 0.07 model-a

run_publish "$w"
wdata="$(data_of "$w")"

assert_eq "cost_rows carries one row per (transcript × model): three attributable, one same-cycle enabler, one no-events, one review" \
  "6" "$(jq -r '.counts.cost_rows | length' <<<"$wdata")"
assert_eq "coordinator/implementer/reviewer rows on the selected cycle all attribute true" \
  "3" "$(jq -r --arg cid "$wcid" '[.counts.cost_rows[] | select(.cycle==$cid and (.actor=="coordinator" or .actor=="implementer" or .actor=="reviewer") and .attributed==true)] | length' <<<"$wdata")"
assert_eq "and each carries the cycle own repo/item/source/outcome" "3" \
  "$(jq -r --arg cid "$wcid" '[.counts.cost_rows[] | select(.cycle==$cid and (.actor=="coordinator" or .actor=="implementer" or .actor=="reviewer") and .repo=="Poetic-Poems/poetic" and .item=="42" and .source=="tech-debt" and .outcome=="pr-ready")] | length' <<<"$wdata")"
assert_eq "an enabler row sharing that same cycle id attributes false" "false" \
  "$(jq -r --arg cid "$wcid" '.counts.cost_rows[] | select(.cycle==$cid and .actor=="enabler") | .attributed' <<<"$wdata")"
assert_eq "and carries nulls rather than the cycle own facts" "true" \
  "$(jq -r --arg cid "$wcid" '.counts.cost_rows[] | select(.cycle==$cid and .actor=="enabler") | (.repo==null and .item==null and .source==null and .outcome==null)' <<<"$wdata")"
assert_eq "a coordinator row whose own cycle logged no events attributes false" "false" \
  "$(jq -r --arg cid "$wcid2" '.counts.cost_rows[] | select(.cycle==$cid) | .attributed' <<<"$wdata")"
assert_eq "and carries nulls too" "true" \
  "$(jq -r --arg cid "$wcid2" '.counts.cost_rows[] | select(.cycle==$cid) | (.repo==null and .item==null and .source==null and .outcome==null)' <<<"$wdata")"
assert_eq "a project-reviewer row attributes false — its pipeline never logs to log.jsonl" "false" \
  "$(jq -r '.counts.cost_rows[] | select(.actor=="project-reviewer") | .attributed' <<<"$wdata")"
assert_eq "and carries nulls too" "true" \
  "$(jq -r '.counts.cost_rows[] | select(.actor=="project-reviewer") | (.repo==null and .item==null and .source==null and .outcome==null)' <<<"$wdata")"
assert_eq "the sum property (issue #536) still holds with the join in place" \
  "true" "$(jq -r '([.counts.cost_rows[].usd] | add) == .counts.spend_total_usd' <<<"$wdata")"

# The actor-scorecards aggregate (issue #610) ships even when the log holds
# no stage-end for any of the five actors, zeroed rather than absent: the
# page distinguishes "nothing recorded in this window" from "this Publisher
# never recorded any of this", and it can only draw that line if an empty
# window still carries a real card per actor.
assert_eq "the scorecards aggregate is present on a log with no actor stage-ends" \
  "object" "$(jq -r '.counts.actor_scorecards | type' <<<"$data")"
assert_eq "all five D12 actors ship a card, even with nothing to report" \
  '["coordinator","implementer","reviewer","enabler","refiner"]' \
  "$(jq -c '[.counts.actor_scorecards.actors[].actor]' <<<"$data")"
assert_eq "and each card reads as a real empty array rather than a missing key" "true" \
  "$(jq -r '[.counts.actor_scorecards.actors[].rows] | all(. == [])' <<<"$data")"
assert_eq "the stated minimum sample rides alongside" "5" \
  "$(jq -r '.counts.actor_scorecards.min_sample' <<<"$data")"

# --- cost_rows carries the token dimension too (issue #594, D21) -----------
# Same derivation site as the model split above (issue #536): each
# modelUsage entry's own token counts ride alongside its costUSD, with no
# second scan over the transcripts.
t="$(new_home nodeT)"
tcid="${today_day}T080000Z-81"
mkdir -p "$t/.local/state/poetic-agents/cycles/$tcid"
printf '{"type":"result","subtype":"success","total_cost_usd":0.6,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"claude-sonnet-5":{"costUSD":0.6,"inputTokens":1000,"outputTokens":200,"cacheCreationInputTokens":50,"cacheReadInputTokens":900}},"result":"ok"}' \
  > "$t/.local/state/poetic-agents/cycles/$tcid/coordinator.out"
# A transcript with no readable modelUsage must carry null tokens on its
# unknown-model row, never zero — a zero would corrupt a prompt-cache ratio
# computed over it, exactly as a genuinely-zero figure elsewhere in this
# schema must not be confused with "not measured".
ucid2="${today_day}T080100Z-82"
mkdir -p "$t/.local/state/poetic-agents/cycles/$ucid2"
printf '{"type":"result","subtype":"success","total_cost_usd":0.05,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{},"result":"ok"}' \
  > "$t/.local/state/poetic-agents/cycles/$ucid2/coordinator.out"

run_publish "$t"
tdata="$(data_of "$t")"

assert_eq "a cost_rows entry carries that model's own token counts" "true" \
  "$(jq -r --arg cid "$tcid" '.counts.cost_rows[] | select(.cycle==$cid) | (.tokens_input==1000 and .tokens_output==200 and .tokens_cache_creation==50 and .tokens_cache_read==900)' <<<"$tdata")"
assert_eq "an unknown-model row carries null tokens, never zero" "true" \
  "$(jq -r --arg cid "$ucid2" '.counts.cost_rows[] | select(.cycle==$cid) | (.tokens_input==null and .tokens_output==null and .tokens_cache_creation==null and .tokens_cache_read==null)' <<<"$tdata")"

# --- counts.stage_gaps: the stall profile (issue #594, D21) ----------------
# Read straight off the gaps object on stage-end/review-stage-end events —
# never re-derived from an envelope, since gaps is what lib/stage-run.sh
# observed of the run while it happened, not a fact the envelope records.
# review-stage-end carries no .stage of its own, so it rolls up under the
# literal "project-reviewer" rather than colliding with the implementation
# pipeline's own "reviewer" stage — a different actor under the same word.
g="$(new_home nodeG)"
{
  printf '{"ts":"2026-01-01T00:00:00Z","node":"nodeG","event":"stage-end","stage":"implementer","gaps":{"n":5,"p50":10,"p95":30,"p99":40,"max":50}}\n'
  printf '{"ts":"2026-01-01T00:10:00Z","node":"nodeG","event":"stage-end","stage":"implementer","gaps":{"n":3,"p50":20,"p95":25,"p99":26,"max":26}}\n'
  printf '{"ts":"2026-01-01T00:20:00Z","node":"nodeG","event":"stage-end","stage":"reviewer","gaps":null}\n'
} > "$g/.local/state/poetic-agents/log.jsonl"
printf '{"ts":"2026-01-01T00:30:00Z","node":"nodeG","event":"review-stage-end","gaps":{"n":2,"p50":5,"p95":5,"p99":5,"max":5}}\n' \
  > "$g/.local/state/poetic-agents/review-log.jsonl"

run_publish "$g"
gdata="$(data_of "$g")"

assert_eq "stage_gaps rolls up runs per stage, excluding a null-gaps stage-end" "2" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="implementer") | .runs' <<<"$gdata")"
assert_eq "median_of_run_p50 is a nearest-rank median over each run's own p50, never a pooled percentile" "10" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="implementer") | .median_of_run_p50' <<<"$gdata")"
assert_eq "worst_run_p95 is the largest single run's own p95" "30" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="implementer") | .worst_run_p95' <<<"$gdata")"
assert_eq "worst_run_max is the longest single silence any run saw" "50" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="implementer") | .worst_run_max' <<<"$gdata")"
assert_eq "a stage-end whose gaps is null means not measured, and is excluded from the stall profile entirely" "0" \
  "$(jq -r '[.counts.stage_gaps.by_stage[] | select(.stage=="reviewer")] | length' <<<"$gdata")"
assert_eq "a review-stage-end (carrying no .stage of its own) rolls up under project-reviewer" "1" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="project-reviewer") | .runs' <<<"$gdata")"
assert_eq "and its own figures come through unpooled, exactly like any other single-run stage" "5" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="project-reviewer") | .worst_run_max' <<<"$gdata")"
assert_eq "window_from is the earliest ts among every event read, across both log unions" "2026-01-01T00:00:00Z" \
  "$(jq -r '.counts.stage_gaps.window_from' <<<"$gdata")"
assert_eq "window_to is the latest ts, reaching into review-log.jsonl's own union" "2026-01-01T00:30:00Z" \
  "$(jq -r '.counts.stage_gaps.window_to' <<<"$gdata")"

# review-log.jsonl reaches the stage-gaps slurp via fleet_logs, not
# read_events, so — unlike log.jsonl — it arrived here unsanitised: one
# malformed line used to abort the `jq -s` slurp outright (agent-ops#794),
# discarding even the already-clean log.jsonl half of the union. Sanitised
# with read_events' own `fromjson? // empty` idiom before the slurp now.
gm="$(new_home nodeGMalformed)"
printf '{"ts":"2026-01-01T00:00:00Z","node":"nodeGMalformed","event":"stage-end","stage":"implementer","gaps":{"n":5,"p50":10,"p95":30,"p99":40,"max":50}}\n' \
  > "$gm/.local/state/poetic-agents/log.jsonl"
{
  printf 'not valid json at all\n'
  printf '{"ts":"2026-01-01T00:30:00Z","node":"nodeGMalformed","event":"review-stage-end","gaps":{"n":2,"p50":5,"p95":5,"p99":5,"max":5}}\n'
} > "$gm/.local/state/poetic-agents/review-log.jsonl"

run_publish "$gm"
gmdata="$(data_of "$gm")"
assert_eq "a malformed review-log.jsonl line does not abort the stage_gaps slurp" "1" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="implementer") | .runs' <<<"$gmdata")"
assert_eq "...and the clean review-log.jsonl event still reaches it too" "1" \
  "$(jq -r '.counts.stage_gaps.by_stage[] | select(.stage=="project-reviewer") | .runs' <<<"$gmdata")"

# --- The classifier-escape audit roll-up (requirement 8e, agent-ops#572) ----
# Real bash/jq aggregation over classifier-escape/landing-audit events,
# distinct from test/dashboard-render.test.sh's own coverage — that file
# only proves the page renders a hand-built fixture correctly, never that
# this Publisher's own jq actually produces one. Three audited pull
# requests, one of each outcome, plus a landing-armed event for the escaped
# one so its join into landings.armed can be checked directly; a stale
# earlier landing-audit for the clean pull request, superseded by a newer
# one, to pin the "newest event per pr_url wins" rule the join relies on;
# and a landing-audit-skip event for a fourth pull request merged by someone
# other than the Approver identity — not an audit finding, so it must never
# inflate checked/clean/escapes/unverifiable.
es="$(new_home nodeEscape)"
now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
{
  printf '{"ts":"%s","cycle":"c1","node":"nodeEscape","event":"landing-armed","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/1","source":"tech-debt","complexity":"low","method":"auto-merge"}\n' "$now_iso"
  printf '{"ts":"2026-01-01T00:05:00Z","cycle":"c1","node":"nodeEscape","event":"classifier-escape","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/1","reason":"touched protected path(s): lib/landing.sh"}\n'
  printf '{"ts":"2026-01-01T00:01:00Z","cycle":"c1","node":"nodeEscape","event":"landing-audit","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/2","outcome":"clean","reason":"stale — superseded below"}\n'
  printf '{"ts":"2026-01-01T00:06:00Z","cycle":"c1","node":"nodeEscape","event":"landing-audit","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/2","outcome":"clean","reason":"recomputed eligibility agrees"}\n'
  printf '{"ts":"2026-01-01T00:05:00Z","cycle":"c1","node":"nodeEscape","event":"landing-audit","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/3","outcome":"unverifiable","reason":"the merge commit'"'"'s own file list could not be read"}\n'
  printf '{"ts":"2026-01-01T00:05:00Z","cycle":"c1","node":"nodeEscape","event":"landing-audit-skip","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/4","outcome":"not-approver","reason":"merged by a-human, not the Approver identity"}\n'
} > "$es/.local/state/poetic-agents/log.jsonl"
run_publish "$es"
edata="$(data_of "$es")"

assert_eq "checked counts every distinct audited pull request, never a landing-audit-skip" \
  "3" "$(jq -r '.counts.escape_audits.checked' <<<"$edata")"
assert_eq "clean counts the clean outcome" \
  "1" "$(jq -r '.counts.escape_audits.clean' <<<"$edata")"
assert_eq "escapes counts the classifier-escape event" \
  "1" "$(jq -r '.counts.escape_audits.escapes' <<<"$edata")"
assert_eq "unverifiable counts the unverifiable outcome" \
  "1" "$(jq -r '.counts.escape_audits.unverifiable' <<<"$edata")"
assert_eq "the escape list names the escaped pull request" \
  "https://github.com/acme/widgets/pull/1" \
  "$(jq -r '.counts.escape_audits.escape_list[0].pr_url' <<<"$edata")"
assert_eq "the unverifiable list names its own pull request" \
  "https://github.com/acme/widgets/pull/3" \
  "$(jq -r '.counts.escape_audits.unverifiable_list[0].pr_url' <<<"$edata")"

assert_eq "the landed digest row for the escaped pull request joins audit: escape" \
  "escape" "$(jq -r '.landings.armed[] | select(.pr_url == "https://github.com/acme/widgets/pull/1") | .audit' <<<"$edata")"
assert_eq "  ... carrying the escape's own reason" \
  "touched protected path(s): lib/landing.sh" \
  "$(jq -r '.landings.armed[] | select(.pr_url == "https://github.com/acme/widgets/pull/1") | .audit_reason' <<<"$edata")"

# --- The Decisions panel (agent-ops#937) -------------------------------------
# Two decision-taken events in the 7-day window, one followed by a
# decision-vetoed event naming the same log issue number — the fixture the
# acceptance check asks for. A third decision-taken event outside the window
# is included to prove it is excluded rather than merely never having tested
# the window at all.
dec="$(new_home nodeDecisions)"
dec_now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
dec_recent_iso="$(date -u -d '-1 day' +%Y-%m-%dT%H:%M:%SZ)"
dec_stale_iso="$(date -u -d '-30 days' +%Y-%m-%dT%H:%M:%SZ)"
{
  printf '{"ts":"%s","cycle":"c1","node":"nodeDecisions","event":"decision-taken","repo":"acme/widgets","item":"41","decision":"use option A","rationale":"cheaper","issue_number":901,"issue_url":"https://github.com/acme/widgets/issues/901"}\n' "$dec_now_iso"
  printf '{"ts":"%s","cycle":"c1","node":"nodeDecisions","event":"decision-vetoed","repo":"acme/widgets","item":"41","issue_number":901,"issue_url":"https://github.com/acme/widgets/issues/901","by":"warwickallen"}\n' "$dec_recent_iso"
  printf '{"ts":"%s","cycle":"c1","node":"nodeDecisions","event":"decision-taken","repo":"acme/widgets","item":"55","decision":"use option B","rationale":"reversible","issue_number":902,"issue_url":"https://github.com/acme/widgets/issues/902"}\n' "$dec_now_iso"
  printf '{"ts":"%s","cycle":"c1","node":"nodeDecisions","event":"decision-taken","repo":"acme/widgets","item":"12","decision":"a decision outside the window","issue_number":800,"issue_url":"https://github.com/acme/widgets/issues/800"}\n' "$dec_stale_iso"
} > "$dec/.local/state/poetic-agents/log.jsonl"
run_publish "$dec"
ddata="$(data_of "$dec")"

assert_eq "the window defaults to 7 days" "7" "$(jq -r '.decisions.window_days' <<<"$ddata")"
assert_eq "exactly the two in-window decisions are reported" "2" \
  "$(jq '.decisions.decisions | length' <<<"$ddata")"
assert_eq "the stale decision outside the window is excluded" "0" \
  "$(jq '[.decisions.decisions[] | select(.item == "12")] | length' <<<"$ddata")"
assert_eq "the vetoed decision is marked vetoed" "true" \
  "$(jq -r '.decisions.decisions[] | select(.item == "41") | .vetoed' <<<"$ddata")"
assert_eq "  ... naming its own decision text" "use option A" \
  "$(jq -r '.decisions.decisions[] | select(.item == "41") | .decision' <<<"$ddata")"
assert_eq "  ... and its log issue" "https://github.com/acme/widgets/issues/901" \
  "$(jq -r '.decisions.decisions[] | select(.item == "41") | .issue_url' <<<"$ddata")"
assert_eq "the un-vetoed decision is not marked vetoed" "false" \
  "$(jq -r '.decisions.decisions[] | select(.item == "55") | .vetoed' <<<"$ddata")"

# --- The GitHub API budget card (issue #1090) --------------------------------
# Real bash/jq aggregation over `github-budget`/`guard-degraded`/`stand-down`
# events, the same source scripts/github-budget-report.sh sums — no new `gh`
# call, no test double needed. This repo's own config.json sets
# schedule.cycle_interval_minutes to 15 (so "two cycle intervals" is 30
# minutes) and leaves github_min_core_budget/github_min_graphql_budget at
# their schema defaults, 300 and 100.
gb_fresh="$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ)"
gb_stale="$(date -u -d '-40 minutes' +%Y-%m-%dT%H:%M:%SZ)"

# A log with no github-budget events at all: the card's own empty state,
# never a blank card or an error.
gbe="$(new_home nodeGBEmpty)"
: > "$gbe/.local/state/poetic-agents/log.jsonl"
run_publish "$gbe"
gbedata="$(data_of "$gbe")"
assert_eq "no github-budget events reads as the empty state (readings: 0)" \
  "0" "$(jq -r '.github_budget.readings' <<<"$gbedata")"
assert_eq "never as a failed assemble" "false" \
  "$(jq -r '.github_budget.readings == null' <<<"$gbedata")"
assert_eq "with no latest reading" "null" "$(jq -c '.github_budget.latest' <<<"$gbedata")"
assert_eq "and no bind/quiet judgement to make" "true" \
  "$(jq -r '.github_budget.about_to_bind == null and .github_budget.quiet == null' <<<"$gbedata")"

# A log with readings: two readable readings (an hour or so apart), a
# guard-degraded refusal whose detail matches the report's own is_refusal
# predicate, and a requirement-2.0 stand-down — all inside the trailing 24h
# window the per-hour roll-up covers.
gbr="$(new_home nodeGBReadings)"
{
  printf '{"ts":"%s","cycle":"c1","node":"nodeGBReadings","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":100,"remaining":4900,"reset":9999999999},"graphql":{"limit":5000,"used":10,"remaining":4990,"reset":9999999999}}\n' "$(date -u -d '-70 minutes' +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"ts":"%s","cycle":"c1","node":"nodeGBReadings","event":"github-budget","phase":"cycle-end","readable":true,"core":{"limit":5000,"used":650,"remaining":4350,"reset":9999999999},"graphql":{"limit":5000,"used":15,"remaining":4985,"reset":9999999999}}\n' "$gb_fresh"
  printf '{"ts":"%s","cycle":"c1","node":"nodeGBReadings","event":"guard-degraded","source":"gh","detail":"rate limit already exceeded for user ID 1"}\n' "$gb_fresh"
  printf '{"ts":"%s","cycle":"c1","node":"nodeGBReadings","event":"stand-down","github_resource":"core","reason":"budget"}\n' "$gb_fresh"
  # Outside the 24h window and not the newest — must not move `latest` or
  # inflate the per-hour totals below.
  printf '{"ts":"2020-01-01T00:00:00Z","cycle":"c0","node":"nodeGBReadings","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":1,"remaining":4999,"reset":1},"graphql":{"limit":5000,"used":1,"remaining":4999,"reset":1}}\n'
} > "$gbr/.local/state/poetic-agents/log.jsonl"
run_publish "$gbr"
gbrdata="$(data_of "$gbr")"
assert_eq "readings counts every github-budget event, fleet-wide" \
  "3" "$(jq -r '.github_budget.readings' <<<"$gbrdata")"
assert_eq "latest is the newest readable reading's own core figures" \
  "4350" "$(jq -r '.github_budget.latest.core.remaining' <<<"$gbrdata")"
assert_eq "  ... never the stale 2020 reading despite it also being readable" \
  "true" "$(jq -r '.github_budget.latest.ts != "2020-01-01T00:00:00Z"' <<<"$gbrdata")"
assert_eq "per-hour totals sum to the readings inside the trailing 24h window" \
  "2" "$(jq -r '[.github_budget.per_hour[].readings] | add' <<<"$gbrdata")"
assert_eq "  ... the refusal is counted" \
  "1" "$(jq -r '[.github_budget.per_hour[].refusals] | add' <<<"$gbrdata")"
assert_eq "  ... and so is the stand-down" \
  "1" "$(jq -r '[.github_budget.per_hour[].budget_standdowns] | add' <<<"$gbrdata")"
assert_eq "  ... and the peak core.used across the window's readings is the newer one's" \
  "650" "$(jq -r '[.github_budget.per_hour[].core_peak_used] | max' <<<"$gbrdata")"

# A reading below the core floor (300): the binding badge.
gbb="$(new_home nodeGBBind)"
printf '{"ts":"%s","cycle":"c1","node":"nodeGBBind","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":4800,"remaining":200,"reset":9999999999},"graphql":{"limit":5000,"used":10,"remaining":4990,"reset":9999999999}}\n' "$gb_fresh" \
  > "$gbb/.local/state/poetic-agents/log.jsonl"
run_publish "$gbb"
assert_eq "core.remaining below its configured floor trips about_to_bind" \
  "true" "$(jq -r '.github_budget.about_to_bind' <<<"$(data_of "$gbb")")"

# A reading below the graphql floor (100), core comfortably clear: "either
# floor" trips the same badge, not just core's.
gbg="$(new_home nodeGBBindGraphql)"
printf '{"ts":"%s","cycle":"c1","node":"nodeGBBindGraphql","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":100,"remaining":4900,"reset":9999999999},"graphql":{"limit":5000,"used":950,"remaining":50,"reset":9999999999}}\n' "$gb_fresh" \
  > "$gbg/.local/state/poetic-agents/log.jsonl"
run_publish "$gbg"
assert_eq "graphql.remaining below its configured floor also trips about_to_bind" \
  "true" "$(jq -r '.github_budget.about_to_bind' <<<"$(data_of "$gbg")")"

# The identical reading, but both pools comfortably above their floors: no badge.
gbo="$(new_home nodeGBOk)"
printf '{"ts":"%s","cycle":"c1","node":"nodeGBOk","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":100,"remaining":4900,"reset":9999999999},"graphql":{"limit":5000,"used":10,"remaining":4990,"reset":9999999999}}\n' "$gb_fresh" \
  > "$gbo/.local/state/poetic-agents/log.jsonl"
run_publish "$gbo"
assert_eq "both pools above their floors never trips about_to_bind" \
  "false" "$(jq -r '.github_budget.about_to_bind' <<<"$(data_of "$gbo")")"

# A reading older than two cycle intervals (30 min at this repo's 15-minute
# cadence): the quiet badge.
gbq="$(new_home nodeGBQuiet)"
printf '{"ts":"%s","cycle":"c1","node":"nodeGBQuiet","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":100,"remaining":4900,"reset":9999999999},"graphql":{"limit":5000,"used":10,"remaining":4990,"reset":9999999999}}\n' "$gb_stale" \
  > "$gbq/.local/state/poetic-agents/log.jsonl"
run_publish "$gbq"
assert_eq "a reading older than two cycle intervals trips the quiet badge" \
  "true" "$(jq -r '.github_budget.quiet' <<<"$(data_of "$gbq")")"

# The identical stale-timing case but with a fresh reading instead: no badge.
gbn="$(new_home nodeGBNotQuiet)"
printf '{"ts":"%s","cycle":"c1","node":"nodeGBNotQuiet","event":"github-budget","phase":"cycle-start","readable":true,"core":{"limit":5000,"used":100,"remaining":4900,"reset":9999999999},"graphql":{"limit":5000,"used":10,"remaining":4990,"reset":9999999999}}\n' "$gb_fresh" \
  > "$gbn/.local/state/poetic-agents/log.jsonl"
run_publish "$gbn"
assert_eq "a reading inside two cycle intervals never trips the quiet badge" \
  "false" "$(jq -r '.github_budget.quiet' <<<"$(data_of "$gbn")")"

raw="$(cat "$a/.local/state/poetic-agents/dashboard/data.js")"
assert_contains "token shapes are redacted" "[REDACTED-TOKEN]" "$raw"
assert_lacks "no raw token survives"        "ghp_0123456789abcdefXYZ0123" "$raw"
assert_lacks "no /home path survives"       "/home/fixtureuser" "$raw"

# A cycle directory that doesn't parse as a `YYYYMMDDTHHMMSSZ-…` id (a
# hand-placed or future-format one) must not corrupt or invent a timestamp —
# it still counts toward the totals `day` already covered, and drops out of
# `recent_costs` on `ts == null` rather than a guess.
j="$(new_home nodeJ)"
make_cycle "$j" "manual-import-1" 0.3 model-a
run_publish "$j"
jdata="$(data_of "$j")"
assert_eq "a non-timestamp cycle directory still counts toward the total" \
  "0.3" "$(jq -r '.counts.spend_total_usd' <<<"$jdata")"
assert_eq "but is excluded from recent_costs rather than guessed at" \
  "0" "$(jq -r '.counts.recent_costs | length' <<<"$jdata")"

# --- The transcript cap is bytes, not codepoints ----------------------------------
# TRANSCRIPT_CAP (40000) is a byte budget. 20000 repeats of a 3-byte codepoint
# is 60000 bytes — comfortably over the cap either way a slice could count —
# and floor(40000/3) = 13333 whole codepoints (39999 bytes) is what a
# byte-honouring truncation keeps; a codepoint-counting slice (jq's own
# `.[0:$cap]`, used naively) would instead keep 40000 codepoints, 120000 bytes,
# three times the budget.
t="$(new_home nodeT)"
multibyte_result="$(printf '\xe2\x82\xac%.0s' $(seq 1 20000))"
make_cycle "$t" "${today_day}T090000Z-41" 0.25 model-a "$multibyte_result"
run_publish "$t"
tdata="$(data_of "$t")"
result_field="$(jq -j '.cycles[0].stages.coordinator.result' <<<"$tdata")"
assert_eq "a multi-byte-heavy result is truncated to the byte cap" \
  "39999" "$(printf '%s' "$result_field" | wc -c)"
assert_eq "and to the whole-codepoint count that implies" \
  "13333" "$(printf '%s' "$result_field" | wc -m)"

# --- A well-formed empty result does not drop its cycle (TD26072802) --------------
# A stage that ran and reported a genuinely empty `result` is not a torn
# envelope: the envelope itself parses fine, only the text inside it is
# blank. That must render like any other unparseable-text stage — status
# null — rather than vanishing the whole cycle the way a torn envelope does
# (asserted against node "a" above).
e="$(new_home nodeE)"
make_cycle "$e" "${today_day}T100000Z-51" 0.25 model-a ""
run_publish "$e"
edata="$(data_of "$e")"
assert_eq "a well-formed envelope with an empty result still renders its cycle" \
  "1" "$(jq -r '.cycles | length' <<<"$edata")"
assert_eq "the empty stage renders with a null status, not a dropped row" \
  "null" "$(jq -r '.cycles[0].stages.coordinator.status' <<<"$edata")"

# --- Only cycles are cycles ------------------------------------------------------
# A record no cycle produced — the hand-appended kind, which uses the
# `cycle: "manual"` sentinel of implementation spec 33 — must not become a row
# in Recent cycles. It has no `cycle-start`, no `cycle-end` and no transcript
# directory, so it renders as a cycle that started whenever the first hand-edit
# was made and can never end; and because the id sort is lexical, "manual"
# outranks every digit, so the phantom pins itself to the top of the table and
# holds a MAX_CYCLES slot for good. Two hand-appended records a fortnight
# apart, so a regression that groups them shows up as one row rather than two.
# The events themselves must survive in the log tail — dropping the row is a
# statement about what a cycle is, not about which records are worth keeping.
c="$(new_home nodeC)"
make_cycle "$c" "${today_day}T080000Z-31" 0.25 model-a
{
  printf '{"ts":"2026-07-12T02:40:00Z","cycle":"manual","node":"nodeC-self","event":"unvoided","item":"review-2026-07-11-R-02"}\n'
  printf '{"ts":"2026-07-26T02:29:36Z","cycle":"manual","node":"nodeC-peer","event":"limit-hit","resume_at":"1970-01-01T00:00:00Z","class":"monthly","reset_known":true}\n'
  printf '{"ts":"2026-07-26T08:00:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-07-26T08:10:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"cycle-end","exit_code":0}\n' "$today_day"
} > "$c/.local/state/poetic-agents/log.jsonl"

run_publish "$c" NODE_NAME=nodeC-self
cdata="$(data_of "$c")"
assert_eq "a hand-appended record raises no cycle row" "0" \
  "$(jq '[.cycles[] | select(.id == "manual")] | length' <<<"$cdata")"
assert_eq "the real cycle is the only one, and is at the top" \
  "${today_day}T080000Z-31" "$(jq -r '.cycles[0].id' <<<"$cdata")"
assert_eq "and the phantom takes none of the MAX_CYCLES budget" "1" \
  "$(jq -r '.counts.cycles_shown' <<<"$cdata")"
assert_eq "while both hand-appended events stay in the log tail" "2" \
  "$(jq '[.log_tail[] | select(.cycle == "manual")] | length' <<<"$cdata")"

# --- Machine bookkeeping stays out of the log tail --------------------------------
# `review-gate-checks-read` (implementation spec requirement 31c,
# TD-PPagop-26081404) fires once per ready-gate evaluation and carries nothing
# an operator can act on — it exists for `review_gate_unknown_streak_verdict`
# to read — so the Publisher keeps it out of the log tail rather than letting
# a degraded run displace rows that have something to say. The escalation it
# feeds, `review-gate-checks-degraded`, is exactly what the tail is for and
# stays. `first-seen` (requirement 33, TD-PPagop-26081405) gets the same
# treatment: one per item a gather first reports, read only by
# scripts/pickup-metrics.sh. `rework` (requirement 47, TD-PPagop-26082920)
# gets it too, pending the Phase 2 rework panel (#611): no `detail` for the
# generic renderer to show and no reader yet. `issues-excluded` (requirement
# 3j) is the counter-example — every row reports a transition an operator can
# act on — and stays.
{
  printf '{"ts":"2026-07-26T08:20:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"review-gate-checks-read","ok":false}\n' "$today_day"
  printf '{"ts":"2026-07-26T08:21:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"review-gate-checks-degraded","gate":"required-checks","count":3,"first_ts":"2026-07-26T06:20:00Z","last_ts":"2026-07-26T08:20:00Z"}\n' "$today_day"
  printf '{"ts":"2026-07-26T08:22:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"first-seen","repo":"o/r","item":"1","source":"tech-debt","basis":"poll","bootstrap":false}\n' "$today_day"
  printf '{"ts":"2026-07-26T08:23:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"rework","class":"claim-race-duplicate","detector":"x","evidence":{},"repo":"o/r","item":"1"}\n' "$today_day"
  printf '{"ts":"2026-07-26T08:24:00Z","cycle":"%sT080000Z-31","node":"nodeC-self","event":"issues-excluded","repo":"o/r","count":1,"excluded":[{"number":1,"reason":"assigned"}],"detail":"1 issue(s) excluded: #1 (assigned)"}\n' "$today_day"
} >> "$c/.local/state/poetic-agents/log.jsonl"
run_publish "$c" NODE_NAME=nodeC-self
cdata="$(data_of "$c")"
assert_eq "the review-gate bookkeeping event is kept out of the log tail" "0" \
  "$(jq '[.log_tail[] | select(.event == "review-gate-checks-read")] | length' <<<"$cdata")"
assert_eq "while the escalation it feeds stays in it" "1" \
  "$(jq '[.log_tail[] | select(.event == "review-gate-checks-degraded")] | length' <<<"$cdata")"
assert_eq "first-seen is kept out of the log tail too" "0" \
  "$(jq '[.log_tail[] | select(.event == "first-seen")] | length' <<<"$cdata")"
assert_eq "rework is kept out of the log tail too" "0" \
  "$(jq '[.log_tail[] | select(.event == "rework")] | length' <<<"$cdata")"
assert_eq "while issues-excluded, which reports a transition, stays in it" "1" \
  "$(jq '[.log_tail[] | select(.event == "issues-excluded")] | length' <<<"$cdata")"

# --- A cycle-less event does not blank the window (the 2026-08-29 blackout) -------
# Not every record in the union belongs to a cycle. `publish-revert-rate.sh`
# writes its post-merge-revert `rework` rows with `cycle: null` on purpose —
# they are mined outside any cycle, and a null there is honest where an invented
# id would not be — and `log-repaired` does the same. The detail window groups
# the union by `.cycle` to hand each cycle its own events; a null group makes
# that grouping build `{(null): …}`, which is a hard jq error, and one such row
# anywhere in the fleet's history therefore rendered *every* cycle as nothing.
# It ran for ten days: the panel said "No substantive cycles in the fleet
# window" while all four nodes were working, because an empty list and an idle
# fleet look identical from the page. Both shapes are asserted — an explicit
# `"cycle": null` and the field absent altogether — since only the first is what
# the emitter writes and the second is what a hand-edit or an older node yields.
# The `rework` row here is filtered out of the log tail regardless of its
# cycle (TD-PPagop-26082920, above) — a `cycle: null` row is not exempt from
# that exclusion — so only `log-repaired` is expected to survive into it.
n="$(new_home nodeNullCycle)"
make_cycle "$n" "${today_day}T090000Z-61" 0.25 model-a
{
  printf '{"ts":"2026-07-26T09:00:00Z","cycle":"%sT090000Z-61","node":"nodeNC","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-07-26T09:10:00Z","cycle":"%sT090000Z-61","node":"nodeNC","event":"cycle-end","exit_code":0}\n' "$today_day"
  printf '{"ts":"2026-07-26T09:20:00Z","cycle":null,"node":"nodeNC","event":"rework","class":"post-merge-revert","repo":"o/r","item":"1"}\n'
  printf '{"ts":"2026-07-26T09:21:00Z","node":"nodeNC","event":"log-repaired","dropped":1}\n'
} > "$n/.local/state/poetic-agents/log.jsonl"

run_publish "$n" NODE_NAME=nodeNC
ndata="$(data_of "$n")"
assert_eq "a cycle-less event does not empty the cycle window" "1" \
  "$(jq -r '.cycles | length' <<<"$ndata")"
assert_eq "and the real cycle renders in full, not as a bare id" \
  "${today_day}T090000Z-61" "$(jq -r '.cycles[0].id' <<<"$ndata")"
assert_eq "  ... with its stage still attached" "true" \
  "$(jq -r '.cycles[0].stages.coordinator != null' <<<"$ndata")"
assert_eq "  ... and its events, which the null group must not have stolen" "true" \
  "$(jq -r '[.cycles[0].events[]?.event] | contains(["cycle-end"])' <<<"$ndata")"
assert_eq "the window reports itself rendered, not failed" "true" \
  "$(jq -r '.cycle_render.ok' <<<"$ndata")"
assert_eq "  ... with no error to report" "null" \
  "$(jq -r '.cycle_render.error' <<<"$ndata")"
assert_eq "and the cycle-less log-repaired event stays in the log tail" "1" \
  "$(jq '[.log_tail[] | select(.cycle == null)] | length' <<<"$ndata")"
assert_eq "  ... while the cycle-less rework event does not" "true" \
  "$(jq -r '[.log_tail[] | select(.cycle == null)][0].event == "log-repaired"' <<<"$ndata")"

# --- A window that failed to render says so, rather than reading as an idle fleet -
# The whole window is one jq program, so whatever kills it empties `cycles[]`
# outright — and the cache then drains as the window slides over cycles that
# were never rendered, which makes a transient fault indistinguishable from a
# permanent one. Discarding that jq's stderr and publishing the empty list as a
# success is what turned the blackout above into ten silent days. The publish
# still completes (a broken panel must not cost the other twenty), but it says
# why on stderr and carries the verdict in the payload, which is the only thing
# that lets the page tell "rendered nothing" from "ran nothing".
# The render fails on this node's *first* publish, which is the production
# shape: nothing is cached, so every cycle in the window is one this tick had
# to render, and a failure leaves `cycles[]` genuinely empty rather than
# holding yesterday's rows. (A later failure is the milder case — the cache
# still answers for whatever it already held — and both carry the same
# verdict, which is the point of carrying one at all.)
nf="$(new_home nodeRenderFail)"
make_cycle "$nf" "${today_day}T093000Z-62" 0.25 model-a

# Fail the detail render and nothing else: it is the one jq call handed the
# union as `--rawfile events_raw`. The same exported-function seam the failed
# assemble below uses, for the same reason — the publisher hardens its own PATH.
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() {
    # `_arg`, not `a`: the node homes above are held in `a`..`g`, and a loop
    # variable of the same name inside this subshell reads to shellcheck as a
    # modification of the outer one (SC2030/SC2031) even though `local` keeps
    # them apart.
    local _arg
    for _arg in "$@"; do [[ "$_arg" == "events_raw" ]] && return 126; done
    command jq "$@"
  }
  export -f jq
  env HOME="$nf" NODE_NAME=nodeRF "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/render.err"
)
nfdata="$(data_of "$nf")"
assert_contains "a window that will not render says so on stderr" \
  "the cycle detail window failed to render" "$(cat "$tmp_dir/render.err")"
assert_eq "and the payload carries the verdict, not a bare empty list" "false" \
  "$(jq -r '.cycle_render.ok' <<<"$nfdata")"
assert_eq "  ... with jq's own reason attached" "true" \
  "$(jq -r '.cycle_render.error != null and (.cycle_render.error | length) > 0' <<<"$nfdata")"
assert_eq "  ... over the empty window that verdict is about" "0" \
  "$(jq -r '.cycles | length' <<<"$nfdata")"
assert_eq "while the rest of the page still publishes" "nodeRF" \
  "$(jq -r '.node' <<<"$nfdata")"

# And it recovers on the very next tick, with nothing else having changed.
# That is not automatic: a publish normally stamps the state it rendered from
# and the following tick skips while that state holds (#787), which after a
# failed render would leave the broken window standing until something
# unrelated moved. The failed render drops that stamp instead, so this second
# publish rebuilds rather than skipping — assert the recovery without touching
# the state, since a test that appended an event first would pass either way.
run_publish "$nf" NODE_NAME=nodeRF
nfdata2="$(data_of "$nf")"
assert_eq "the next healthy tick clears the verdict" "true" \
  "$(jq -r '.cycle_render.ok' <<<"$nfdata2")"
assert_eq "  ... and the window it could not render before is back" "1" \
  "$(jq -r '.cycles | length' <<<"$nfdata2")"

# A line that is not an object never reaches the readers (#2037). `read_events`
# keeps any parseable line, `7` included, and every whole-array reader failed
# on one (agent-ops#1649), so the streamed readers were held to failing on it
# too rather than rendering the cycle beside it hollow. `fleet_logs` now takes
# every line that does not open an object apart before its sort and keeps only
# the objects it holds — none, for a bare `7` — so the window renders whole,
# with the cycle's repo, item and outcome read from its own events, and the
# dropped line is counted in `log_repair` rather than lost without a trace.
# The readers' own abort on a non-object stays covered where it can still be
# fed one, by `test/union-stream.test.sh`.
no="$(new_home nodeNonObject)"
no_cid="${today_day}T094500Z-nodeNO-71"
make_cycle "$no" "$no_cid" 0.25 model-a
{
  printf '{"ts":"2026-01-01T09:45:00Z","cycle":"%s","node":"nodeNO","event":"cycle-start"}\n' "$no_cid"
  printf '{"ts":"2026-01-01T09:45:01Z","cycle":"%s","node":"nodeNO","event":"selection","repo":"Poetic-Poems/poetic","item":"TD26071401","source":"tech-debt","title":"t"}\n' "$no_cid"
  printf '7\n'
  printf '{"ts":"2026-01-01T09:46:00Z","cycle":"%s","node":"nodeNO","event":"pr-raised","repo":"Poetic-Poems/poetic","item":"TD26071401","pr_url":"https://github.com/Poetic-Poems/poetic/pull/1"}\n' "$no_cid"
} > "$no/.local/state/poetic-agents/log.jsonl"
env HOME="$no" NODE_NAME=nodeNO "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/nonobject.err"
assert_eq "a publish over a log holding a non-object line still exits 0" "0" "$?"
nodata="$(data_of "$no")"
assert_eq "a non-object line no longer reaches the detail render, which renders whole" "true" \
  "$(jq -r '.cycle_render.ok' <<<"$nodata")"
assert_eq "  ... the cycle beside it rendered, read from its own events, not hollow" \
  "Poetic-Poems/poetic TD26071401" \
  "$(jq -r --arg c "$no_cid" '.cycles[] | select(.id == $c) | "\(.repo) \(.item)"' <<<"$nodata")"
assert_eq "  ... and the line is counted as dropped, not lost without a trace" "1" \
  "$(jq -r '.log_repair.dropped_log_lines' <<<"$nodata")"
assert_eq "the actor scorecards fold the whole stream: they have a window" "true" \
  "$(jq -r '.counts.actor_scorecards.window_from != null' <<<"$nodata")"

# The per-node latest-cycle pass is guarded like the cycle summary: a first
# pass that produced nothing (here, failed outright) is replaced by the empty
# map and said plainly, rather than leaving the second pass to die on a null
# map with an error that names the program instead of the missing input.
nl="$(new_home nodeLatestGuard)"
nl_cid="${today_day}T095000Z-nodeNL-72"
make_cycle "$nl" "$nl_cid" 0.25 model-a
printf '{"ts":"2026-01-01T09:50:00Z","cycle":"%s","node":"nodeNL","event":"cycle-start"}\n' "$nl_cid" \
  > "$nl/.local/state/poetic-agents/log.jsonl"
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() {
    local _arg
    # shellcheck disable=SC2016  # the jq text the stub matches, not a shell expansion.
    for _arg in "$@"; do [[ "$_arg" == *'.[$e.node] |= . end'* ]] && return 5; done
    command jq "$@"
  }
  export -f jq
  env HOME="$nl" NODE_NAME=nodeNL "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/node-latest.err"
)
assert_eq "a publish whose node-latest pass fails still exits 0" "0" "$?"
assert_contains "the failed node-latest pass is reported plainly" \
  "the per-node latest-cycle pass produced no result" "$(cat "$tmp_dir/node-latest.err")"
assert_lacks "  ... not as the second pass dying on a null map" \
  "has no keys" "$(cat "$tmp_dir/node-latest.err")"
assert_eq "  ... and the page still publishes" "nodeNL" "$(jq -r '.node' <<<"$(data_of "$nl")")"

# An empty item-lifecycle result — the fold cut short, or its file gone under
# a sweep — falls back to the empty record set, as a non-object one does, so
# the readers of it compute over no records rather than reporting an outage.
# `jq` prints nothing and succeeds on an empty file, which the guard has to
# catch on its own. Seen through turns-per-landed-item, which reports its
# outage shape (`n_landed_total: null`) for an empty file and a real zero for
# the empty record set.
le_app="$tmp_dir/lifecycle-empty-app"
mkdir -p "$le_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$le_app" -xf -
printf '\nitem_lifecycle_fold() { return 0; }\n' >> "$le_app/lib/item-lifecycle.sh"
le="$(new_home nodeLifecycleEmpty)"
make_cycle "$le" "${today_day}T095500Z-nodeLE-73" 0.25 model-a
printf '{"ts":"2026-01-01T09:55:00Z","cycle":"%sT095500Z-nodeLE-73","node":"nodeLE","event":"cycle-start"}\n' "$today_day" \
  > "$le/.local/state/poetic-agents/log.jsonl"
env HOME="$le" NODE_NAME=nodeLE "$le_app/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
assert_eq "an empty lifecycle result falls back to the empty record set" "0" \
  "$(jq -r '.turns_per_landed_item.n_landed_total' <<<"$(data_of "$le")")"

# --- No-op ticks are counted, not listed (issue #271) -----------------------------
# Under the */15 cadence most firings are the stand-down short-circuit
# (`cycle-start` → `stand-down` → `cycle-end`) or the lock-held skip
# (`cycle-start` → `cycle-skipped` → `cycle-end`), and at one MAX_CYCLES slot
# each they pushed the substantive history off the page. More no-op ticks
# than the whole window holds, every one newer than the real work, must leave
# the substantive cycles listed and surface only the O(1) `noop_ticks`
# aggregate — total, split by kind, the newest tick's timestamp. The match is
# the exact event shape, so a stand-down carrying more than the shape stays a
# row: here, one that never logged `cycle-end` (a killed node, not a tick).
n="$(new_home nodeN)"
n_worked="${today_day}T010000Z-nodeN-1"
n_none="${today_day}T020000Z-nodeN-2"
n_kill="${today_day}T023000Z-nodeN-3"
{
  printf '{"ts":"2026-08-01T01:00:00Z","cycle":"%s","node":"nodeN","event":"cycle-start"}\n' "$n_worked"
  printf '{"ts":"2026-08-01T01:00:01Z","cycle":"%s","node":"nodeN","event":"selection","repo":"o/a","item":"1","source":"tech-debt","title":"t"}\n' "$n_worked"
  printf '{"ts":"2026-08-01T01:00:02Z","cycle":"%s","node":"nodeN","event":"pr-raised","repo":"o/a","pr_url":"https://github.com/o/a/pull/7"}\n' "$n_worked"
  printf '{"ts":"2026-08-01T01:00:03Z","cycle":"%s","node":"nodeN","event":"cycle-end","exit_code":0}\n' "$n_worked"
  printf '{"ts":"2026-08-01T02:00:00Z","cycle":"%s","node":"nodeN","event":"cycle-start"}\n' "$n_none"
  printf '{"ts":"2026-08-01T02:00:01Z","cycle":"%s","node":"nodeN","event":"none-selected","reason":"nothing to do"}\n' "$n_none"
  printf '{"ts":"2026-08-01T02:00:02Z","cycle":"%s","node":"nodeN","event":"cycle-end","exit_code":0}\n' "$n_none"
  printf '{"ts":"2026-08-01T02:30:00Z","cycle":"%s","node":"nodeN","event":"cycle-start"}\n' "$n_kill"
  printf '{"ts":"2026-08-01T02:30:01Z","cycle":"%s","node":"nodeN","event":"stand-down","reason":"disabled: maintenance"}\n' "$n_kill"
  i=0
  while (( i < 42 )); do
    if (( i % 2 == 0 )); then noop_ev="stand-down"; else noop_ev="cycle-skipped"; fi
    printf '{"ts":"2026-08-01T12:%02d:00Z","cycle":"%sT12%02d00Z-nodeN-t%d","node":"nodeN","event":"cycle-start"}\n' "$i" "$today_day" "$i" "$i"
    printf '{"ts":"2026-08-01T12:%02d:01Z","cycle":"%sT12%02d00Z-nodeN-t%d","node":"nodeN","event":"%s","reason":"r"}\n' "$i" "$today_day" "$i" "$i" "$noop_ev"
    printf '{"ts":"2026-08-01T12:%02d:02Z","cycle":"%sT12%02d00Z-nodeN-t%d","node":"nodeN","event":"cycle-end","exit_code":0}\n' "$i" "$today_day" "$i" "$i"
    i=$(( i + 1 ))
  done
} > "$n/.local/state/poetic-agents/log.jsonl"
run_publish "$n" NODE_NAME=nodeN
ndata="$(data_of "$n")"
assert_eq "42 newer no-op ticks leave every substantive cycle listed" "3" \
  "$(jq '.cycles | length' <<<"$ndata")"
assert_eq "no lock-held skip holds a detail row" "0" \
  "$(jq '[.cycles[] | select(.outcome == "skipped")] | length' <<<"$ndata")"
assert_eq "the one stand-down row left is the unfinished one" "$n_kill" \
  "$(jq -r '[.cycles[] | select(.outcome == "stand-down")] | .[0].id' <<<"$ndata")"
assert_eq "which never logged cycle-end, so it is not a tick" "null" \
  "$(jq -r '[.cycles[] | select(.outcome == "stand-down")] | .[0].ended_at' <<<"$ndata")"
assert_eq "the worked cycle keeps its slot under the flood" "1" \
  "$(jq --arg c "$n_worked" '[.cycles[] | select(.id == $c)] | length' <<<"$ndata")"
assert_eq "and so does the none-selected one — a Co-Ordinator verdict, not a no-op" "1" \
  "$(jq --arg c "$n_none" '[.cycles[] | select(.id == $c)] | length' <<<"$ndata")"
assert_eq "the aggregate counts every filtered tick" "42" \
  "$(jq -r '.noop_ticks.total' <<<"$ndata")"
assert_eq "split by kind: the stand-down short-circuits" "21" \
  "$(jq -r '.noop_ticks.standdown' <<<"$ndata")"
assert_eq "and the lock-held skips" "21" \
  "$(jq -r '.noop_ticks.skipped' <<<"$ndata")"
assert_eq "carrying the newest tick's own timestamp" "2026-08-01T12:41:02Z" \
  "$(jq -r '.noop_ticks.last_ts' <<<"$ndata")"
assert_eq "and zero overlap-dropped firings when none of these ticks carry one" "0" \
  "$(jq -r '.noop_ticks.overlap' <<<"$ndata")"

# --- Overrun-slot skips are counted alongside, never folded into total
# (requirement 11a, agent-ops#1287) --------------------------------------------
# Unlike the stand-down/lock-held pair above, a `cycle-skipped
# {reason:"overlap"}` event is logged by a cycle that ran real stages of its
# own — the opposite of a no-op tick — so it must keep its ordinary row
# (never counted in `.noop_ticks.total`, which counts only ticks *held out*
# of the list) while still being counted, since it is what a human scanning
# the fleet needs to see: how many firings this node's own overlap dropped.
no="$(new_home nodeO)"
no_worked="${today_day}T030000Z-nodeO-1"
{
  printf '{"ts":"2026-08-01T03:00:00Z","cycle":"%s","node":"nodeO","event":"cycle-start"}\n' "$no_worked"
  printf '{"ts":"2026-08-01T03:00:01Z","cycle":"%s","node":"nodeO","event":"selection","repo":"o/a","item":"1","source":"tech-debt","title":"t"}\n' "$no_worked"
  printf '{"ts":"2026-08-01T03:40:00Z","cycle":"%s","node":"nodeO","event":"cycle-skipped","reason":"overlap","slot_ts":"2026-08-01T03:15:00Z","held_by":"%s","elapsed_s":900}\n' "$no_worked" "$no_worked"
  printf '{"ts":"2026-08-01T03:40:01Z","cycle":"%s","node":"nodeO","event":"cycle-skipped","reason":"overlap","slot_ts":"2026-08-01T03:30:00Z","held_by":"%s","elapsed_s":1800}\n' "$no_worked" "$no_worked"
  printf '{"ts":"2026-08-01T03:40:02Z","cycle":"%s","node":"nodeO","event":"cycle-end","exit_code":0}\n' "$no_worked"
} > "$no/.local/state/poetic-agents/log.jsonl"
run_publish "$no" NODE_NAME=nodeO
nodata="$(data_of "$no")"
assert_eq "the working cycle that logged two overlap drops keeps its own row" "1" \
  "$(jq --arg c "$no_worked" '[.cycles[] | select(.id == $c)] | length' <<<"$nodata")"
assert_eq "its two overlap-dropped firings are counted in the aggregate" "2" \
  "$(jq -r '.noop_ticks.overlap' <<<"$nodata")"
assert_eq "  ... never folded into the no-op total, which counts ticks held out of the list" "0" \
  "$(jq -r '.noop_ticks.total' <<<"$nodata")"

# --- Actor and model scorecards: the Co-Ordinator's own measure (issue #610,
# D22; supersedes issue #319's verdict-quality aggregate) --------------------
# The rate the Script rejects a Co-Ordinator verdict at (implementation spec
# 3t/3v), by the model that produced it, now folded into the Co-Ordinator
# card's own `measure` rather than a panel of its own. Both terms are counted,
# not just the rejections: the incident this came from (#310) was one node
# standing the whole fleet down for a day, and the operator question it left
# behind — is `coordinator_model` the wrong model — is a ratio, so a numerator
# with no denominator answers nothing.
#
# The unit is the verdict, not the cycle, because requirement 3v made a cycle
# able to produce two. The fixture holds one of each shape the aggregate must
# tell apart:
#
#   V1  rejected, then a retry that selected — and that pick later lands
#   V2  accepted over a non-empty eligible set    denominator only — and its
#                                                 `none-selected` must not be
#                                                 counted as a second verdict
#   V3  a `none-selected` from before 3v          1 rejected, attributed by
#                                                 its cycle's own stage-end
#   V4  an empty eligible set                     neither term
#   V5  rejected twice, then the Script picked — and that pick never lands
v="$(new_home nodeV)"
v_today="$(date -u +%Y-%m-%d)"
v_yest="$(date -u -d '-1 day' +%Y-%m-%d 2>/dev/null || echo "$v_today")"
v_today_day="${v_today//-/}"
v_yest_day="${v_yest//-/}"
haiku="claude-haiku-4-5-20251001"
# One coordinator engagement: the `stage-end` requirement 33a writes for it.
# `$5` is `,"retry":true` for the retry of a rejected verdict, empty otherwise.
v_run() {  # v_run <iso-date> <hh:mm:ss> <cycle> <model> [retry-suffix]
  printf '{"ts":"%sT%sZ","cycle":"%s","node":"nodeV","event":"stage-end","stage":"coordinator","exit_code":0,"model":"%s"%s}\n' \
    "$1" "$2" "$3" "$4" "${5:-}"
}
{
  # V1 — rejected, retried, and the retry selected; the pick later lands.
  v_run "$v_yest" "02:00:00" "${v_yest_day}T020000Z-nodeV-1" "$haiku"
  printf '{"ts":"%sT02:00:01Z","cycle":"%sT020000Z-nodeV-1","node":"nodeV","event":"warning","detail":"tech-debt verdict contradiction: the Script found 33 eligible open tech-debt item(s)","eligible_total":33,"unaccounted":[{"repo":"o/a","item":"TD-1"}]}\n' "$v_yest" "$v_yest_day"
  printf '{"ts":"%sT02:00:02Z","cycle":"%sT020000Z-nodeV-1","node":"nodeV","event":"corroboration","attempt":1,"verdict":"rejected","eligible_total":33,"unaccounted_total":1,"unaccounted":[{"repo":"o/a","item":"TD-1"}],"reason":"all recorded void","coordinator_model":"%s","bands":{"tech-debt":1}}\n' "$v_yest" "$v_yest_day" "$haiku"
  v_run "$v_yest" "02:05:00" "${v_yest_day}T020000Z-nodeV-1" "$haiku" ',"retry":true'
  printf '{"ts":"%sT02:05:02Z","cycle":"%sT020000Z-nodeV-1","node":"nodeV","event":"corroboration","attempt":2,"verdict":"accepted-by-selection","eligible_total":33,"coordinator_model":"%s"}\n' "$v_yest" "$v_yest_day" "$haiku"
  printf '{"ts":"%sT02:05:03Z","cycle":"%sT020000Z-nodeV-1","node":"nodeV","event":"selection","repo":"o/a","item":"TD-1","source":"tech-debt","model":"claude-opus-5","title":"t"}\n' "$v_yest" "$v_yest_day"
  printf '{"ts":"%sT03:00:00Z","node":"nodeV","cycle":"%sT020000Z-nodeV-1","event":"merge-observed","repo":"o/a","item":"TD-1"}\n' "$v_yest" "$v_yest_day"
  # V2 — accepted over a non-empty eligible set: the denominator, once.
  v_run "$v_yest" "03:00:00" "${v_yest_day}T030000Z-nodeV-2" "$haiku"
  printf '{"ts":"%sT03:00:02Z","cycle":"%sT030000Z-nodeV-2","node":"nodeV","event":"corroboration","attempt":1,"verdict":"accepted","eligible_total":4,"unaccounted_total":0,"coordinator_model":"%s"}\n' "$v_yest" "$v_yest_day" "$haiku"
  printf '{"ts":"%sT03:00:03Z","cycle":"%sT030000Z-nodeV-2","node":"nodeV","event":"none-selected","reason":"every item is claimed","fingerprint":"abc","eligible_total":4,"coordinator_model":"%s"}\n' "$v_yest" "$v_yest_day" "$haiku"
  # V3 — a rejection recorded before 3v: no corroboration event, no fields.
  v_run "$v_yest" "04:00:00" "${v_yest_day}T040000Z-nodeV-3" "$haiku"
  printf '{"ts":"%sT04:00:01Z","cycle":"%sT040000Z-nodeV-3","node":"nodeV","event":"warning","detail":"tech-debt verdict contradiction: the Script found 7 eligible open tech-debt item(s)","eligible_total":7,"unaccounted":[{"repo":"o/c","item":"TD-7"}]}\n' "$v_yest" "$v_yest_day"
  printf '{"ts":"%sT04:00:02Z","cycle":"%sT040000Z-nodeV-3","node":"nodeV","event":"none-selected","reason":"legacy event","td_verdict_rejected":true}\n' "$v_yest" "$v_yest_day"
  # V4 — nothing was eligible, so there was nothing to corroborate.
  v_run "$v_today" "05:00:00" "${v_today_day}T050000Z-nodeV-4" "$haiku"
  printf '{"ts":"%sT05:00:02Z","cycle":"%sT050000Z-nodeV-4","node":"nodeV","event":"none-selected","reason":"nothing eligible","fingerprint":"def","eligible_total":0,"coordinator_model":"%s"}\n' "$v_today" "$v_today_day" "$haiku"
  # V5 — rejected twice on the other model, and the Script picked for it; that
  # pick never lands.
  v_run "$v_today" "06:00:00" "${v_today_day}T060000Z-nodeV-5" "claude-sonnet-5"
  printf '{"ts":"%sT06:00:02Z","cycle":"%sT060000Z-nodeV-5","node":"nodeV","event":"corroboration","attempt":1,"verdict":"rejected","eligible_total":9,"unaccounted_total":9,"unaccounted":[{"repo":"o/b","item":"TD-9"}],"reason":"nothing to do","coordinator_model":"claude-sonnet-5","bands":{"issues":1}}\n' "$v_today" "$v_today_day"
  v_run "$v_today" "06:05:00" "${v_today_day}T060000Z-nodeV-5" "claude-sonnet-5" ',"retry":true'
  printf '{"ts":"%sT06:05:02Z","cycle":"%sT060000Z-nodeV-5","node":"nodeV","event":"corroboration","attempt":2,"verdict":"rejected","eligible_total":9,"unaccounted_total":3,"unaccounted":[{"repo":"o/b","item":"TD-9"},{"repo":"o/b","item":"TD-10"}],"reason":"still nothing to do","coordinator_model":"claude-sonnet-5","bands":{"issues":1,"tech-debt":2}}\n' "$v_today" "$v_today_day"
  printf '{"ts":"%sT06:05:03Z","cycle":"%sT060000Z-nodeV-5","node":"nodeV","event":"selection","repo":"o/b","item":"TD-9","source":"tech-debt","model":"claude-opus-5","title":"t","selected_by":"script-fallback"}\n' "$v_today" "$v_today_day"
} > "$v/.local/state/poetic-agents/log.jsonl"
run_publish "$v" NODE_NAME=nodeV
vdata="$(jq -c '.counts.actor_scorecards.actors[] | select(.actor=="coordinator")' <<<"$(data_of "$v")")"

assert_eq "the Co-Ordinator card carries one row per model" "2" \
  "$(jq -r '.rows | length' <<<"$vdata")"
assert_eq "the model rejected twice carries its own corroborated/rejected counts" "2" \
  "$(jq -r '.rows[] | select(.model == "claude-sonnet-5") | .measure.corroborated' <<<"$vdata")"
assert_eq "and its rejected count" "2" \
  "$(jq -r '.rows[] | select(.model == "claude-sonnet-5") | .measure.rejected' <<<"$vdata")"
assert_eq "at its own rate" "1" \
  "$(jq -r '.rows[] | select(.model == "claude-sonnet-5") | .measure.rate' <<<"$vdata")"
assert_eq "and its pick never landed" "0" \
  "$(jq -r '.rows[] | select(.model == "claude-sonnet-5") | .measure.picks_landed' <<<"$vdata")"
assert_eq "of its one pick" "1" \
  "$(jq -r '.rows[] | select(.model == "claude-sonnet-5") | .measure.picks_total' <<<"$vdata")"
# The denominator (V1's two attempts + V2 + V3) is 4 corroborated with 2
# rejected (V1's first attempt, V3) — V4's empty eligible set enters neither
# term, and V2's sibling `none-selected` for the same verdict is not counted
# again (it is one verdict, not two).
assert_eq "and the other model is counted apart from it, over its own four verdicts" "4" \
  "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.corroborated' <<<"$vdata")"
assert_eq "with two of them rejected" "2" \
  "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.rejected' <<<"$vdata")"
assert_eq "at its own rate" "0.5" \
  "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.rate' <<<"$vdata")"
assert_eq "a selection is attributed to the Co-Ordinator model, never the Implementer one" "0" \
  "$(jq -r '[.rows[] | select(.model == "claude-opus-5")] | length' <<<"$vdata")"
assert_eq "and the model whose retry landed the item it picked shows so" "1" \
  "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.picks_landed' <<<"$vdata")"
assert_eq "of its one pick" "1" \
  "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.picks_total' <<<"$vdata")"
# Below the stated minimum sample, the measure's own status says so — the same
# gate every other row's outcome figures carry.
assert_eq "a model's corroboration measure below the minimum sample reads insufficient" \
  "insufficient-sample" "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.status' <<<"$vdata")"
assert_eq "the Co-Ordinator's own base outcome columns are always insufficient — it never joins to one item" \
  "insufficient-sample" "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .status' <<<"$vdata")"
# The picks-landed rate is a second rate over a *different* population (items
# picked, not verdicts corroborated), so it carries its own gate rather than
# riding on the corroboration rate's: one pick landing out of one is not
# evidence that this model picks well, whatever its verdict sample.
assert_eq "the picks-landed rate is gated on its own sample, not the corroboration rate's" \
  "insufficient-sample" "$(jq -r --arg m "$haiku" '.rows[] | select(.model == $m) | .measure.picks_status' <<<"$vdata")"

# --- Actor and model scorecards: outcome joins across the other four actors
# (issue #610, D22) -----------------------------------------------------------
# One implementer item killed once (a `stage-rerun` rework record attributed
# to it) and landed on a rerun; one landed unchanged on a different, trivial-
# tier model. The Reviewer of the first item earns a human-change-request and
# a post-merge-revert (the latter keyed only by the pull request's own
# number, re-keyed onto the work item via `pr_url`), and a second reviewed
# item earns a post-merge-revert and nothing else, so the re-key is what
# decides whether it counts at all. One Enabler adjudication lands, one is
# voided. The Refiner refines two items, one bounced back.
o="$(new_home nodeO)"
o_today="$(date -u +%Y-%m-%d)"
sonnet="claude-sonnet-5"
haiku="claude-haiku-4-5-20251001"
fable="claude-fable-5"
o_repo="Pullwright/agent-ops"
{
  printf '{"ts":"%sT01:00:00Z","cycle":"c501a","node":"nodeO","event":"stage-end","stage":"implementer","exit_code":1,"kill_reason":"inactivity","model":"%s","cost_usd":1.0,"duration_ms":100000,"repo":"%s","item":"501"}\n' "$o_today" "$sonnet" "$o_repo"
  printf '{"ts":"%sT01:00:01Z","cycle":"c501a","node":"nodeO","event":"rework","class":"stage-rerun","detector":"x","evidence":{"kill_reason":"inactivity"},"attributed_stage":"implementer","repo":"%s","item":"501"}\n' "$o_today" "$o_repo"
  printf '{"ts":"%sT02:00:00Z","cycle":"c501b","node":"nodeO","event":"stage-end","stage":"implementer","exit_code":0,"model":"%s","cost_usd":2.0,"duration_ms":500000,"repo":"%s","item":"501"}\n' "$o_today" "$sonnet" "$o_repo"
  printf '{"ts":"%sT02:05:00Z","cycle":"c501b","node":"nodeO","event":"pr-raised","pr_url":"https://github.com/%s/pull/201","repo":"%s","item":"501"}\n' "$o_today" "$o_repo" "$o_repo"

  printf '{"ts":"%sT01:00:00Z","cycle":"c502","node":"nodeO","event":"stage-end","stage":"implementer","exit_code":0,"model":"%s","cost_usd":0.2,"duration_ms":50000,"repo":"%s","item":"502"}\n' "$o_today" "$haiku" "$o_repo"
  printf '{"ts":"%sT01:05:00Z","cycle":"c502","node":"nodeO","event":"pr-raised","pr_url":"https://github.com/%s/pull/202","repo":"%s","item":"502"}\n' "$o_today" "$o_repo" "$o_repo"
  printf '{"ts":"%sT02:00:00Z","cycle":"c502","node":"nodeO","event":"merge-observed","repo":"%s","item":"502","pr_url":"https://github.com/%s/pull/202"}\n' "$o_today" "$o_repo" "$o_repo"

  printf '{"ts":"%sT03:00:00Z","cycle":"c501b","node":"nodeO","event":"stage-end","stage":"reviewer","exit_code":0,"model":"%s","cost_usd":0.5,"duration_ms":200000,"repo":"%s","item":"501"}\n' "$o_today" "$sonnet" "$o_repo"
  printf '{"ts":"%sT03:00:01Z","cycle":"c501b","node":"nodeO","event":"rework","class":"human-change-request","detector":"x","evidence":{},"attributed_stage":"reviewer","repo":"%s","item":"501"}\n' "$o_today" "$o_repo"
  printf '{"ts":"%sT03:05:00Z","cycle":"c501b","node":"nodeO","event":"pr-ready","pr_url":"https://github.com/%s/pull/201","repo":"%s","item":"501","handoff":"reviewer"}\n' "$o_today" "$o_repo" "$o_repo"
  printf '{"ts":"%sT04:00:00Z","cycle":"c501b","node":"nodeO","event":"merge-observed","repo":"%s","item":"501","pr_url":"https://github.com/%s/pull/201"}\n' "$o_today" "$o_repo" "$o_repo"
  printf '{"ts":"%sT05:00:00Z","node":"nodeO","cycle":null,"event":"rework","class":"post-merge-revert","detector":"y","evidence":{"kind":"revert","by":9},"repo":"%s","item":"201","pr_url":"https://github.com/%s/pull/201"}\n' "$o_today" "$o_repo" "$o_repo"

  # A second reviewed item whose *only* escape record is a post-merge-revert,
  # keyed by the pull request's own number (507's PR is 207) and joinable to
  # the work item through `pr_url` alone. Item 501 above cannot prove the
  # re-key on its own: it already carries a `human-change-request` keyed
  # directly to the work item, so it reads as escaped whether or not the
  # revert ever joins.
  printf '{"ts":"%sT03:30:00Z","cycle":"c507","node":"nodeO","event":"stage-end","stage":"reviewer","exit_code":0,"model":"%s","cost_usd":0.5,"duration_ms":200000,"repo":"%s","item":"507"}\n' "$o_today" "$sonnet" "$o_repo"
  printf '{"ts":"%sT03:35:00Z","cycle":"c507","node":"nodeO","event":"pr-raised","pr_url":"https://github.com/%s/pull/207","repo":"%s","item":"507"}\n' "$o_today" "$o_repo" "$o_repo"
  printf '{"ts":"%sT04:30:00Z","cycle":"c507","node":"nodeO","event":"merge-observed","repo":"%s","item":"507","pr_url":"https://github.com/%s/pull/207"}\n' "$o_today" "$o_repo" "$o_repo"
  printf '{"ts":"%sT05:30:00Z","node":"nodeO","cycle":null,"event":"rework","class":"post-merge-revert","detector":"y","evidence":{"kind":"revert","by":11},"repo":"%s","item":"207","pr_url":"https://github.com/%s/pull/207"}\n' "$o_today" "$o_repo" "$o_repo"

  printf '{"ts":"%sT06:00:00Z","cycle":"c503","node":"nodeO","event":"stage-end","stage":"enabler-adjudicate","exit_code":0,"model":"%s","cost_usd":3.0,"duration_ms":900000,"repo":"%s","item":"503"}\n' "$o_today" "$fable" "$o_repo"
  printf '{"ts":"%sT07:00:00Z","cycle":"c503","node":"nodeO","event":"merge-observed","repo":"%s","item":"503"}\n' "$o_today" "$o_repo"
  printf '{"ts":"%sT08:00:00Z","cycle":"c504","node":"nodeO","event":"stage-end","stage":"enabler-decide","exit_code":0,"model":"%s","cost_usd":1.0,"duration_ms":100000,"repo":"%s","item":"504"}\n' "$o_today" "$fable" "$o_repo"
  printf '{"ts":"%sT09:00:00Z","cycle":"c504","node":"nodeO","event":"item-void","repo":"%s","item":"504"}\n' "$o_today" "$o_repo"
  # A third item met by *both* critical stages, in two cycles — the shape the
  # row-level (not stage-level) item dedup exists for: 508 is one examined
  # item, not one per stage name feeding the row.
  printf '{"ts":"%sT09:10:00Z","cycle":"c508a","node":"nodeO","event":"stage-end","stage":"enabler-adjudicate","exit_code":0,"model":"%s","cost_usd":0.4,"duration_ms":40000,"repo":"%s","item":"508"}\n' "$o_today" "$fable" "$o_repo"
  printf '{"ts":"%sT09:20:00Z","cycle":"c508b","node":"nodeO","event":"stage-end","stage":"enabler-decide","exit_code":0,"model":"%s","cost_usd":0.6,"duration_ms":60000,"repo":"%s","item":"508"}\n' "$o_today" "$fable" "$o_repo"
  printf '{"ts":"%sT09:30:00Z","cycle":"c508b","node":"nodeO","event":"item-void","repo":"%s","item":"508"}\n' "$o_today" "$o_repo"

  printf '{"ts":"%sT10:00:00Z","cycle":"c505","node":"nodeO","event":"stage-end","stage":"refiner","exit_code":0,"model":"%s"}\n' "$o_today" "$sonnet"
  printf '{"ts":"%sT10:05:00Z","cycle":"c505","node":"nodeO","event":"item-refined","repo":"%s","item":"505","by":"refiner"}\n' "$o_today" "$o_repo"
  printf '{"ts":"%sT10:10:00Z","cycle":"c505","node":"nodeO","event":"rework","class":"refinement-bounce-back","detector":"z","evidence":{},"repo":"%s","item":"505"}\n' "$o_today" "$o_repo"
  printf '{"ts":"%sT10:15:00Z","cycle":"c505","node":"nodeO","event":"item-refined","repo":"%s","item":"506","by":"refiner"}\n' "$o_today" "$o_repo"
  printf '{"ts":"%sT11:00:00Z","node":"nodeO","cycle":"c506","event":"merge-observed","repo":"%s","item":"506"}\n' "$o_today" "$o_repo"
} > "$o/.local/state/poetic-agents/log.jsonl"
run_publish "$o" NODE_NAME=nodeO
odata="$(data_of "$o")"

idata="$(jq -c '.counts.actor_scorecards.actors[] | select(.actor=="implementer")' <<<"$odata")"
assert_eq "the Implementer stratifies by tier, not just model" "2" \
  "$(jq -r '.rows | length' <<<"$idata")"
assert_eq "the default-tier row counts both the killed attempt and its clean rerun" "2" \
  "$(jq -r '.rows[] | select(.tier=="default") | .attempts' <<<"$idata")"
assert_eq "but only the rerun as clean" "1" \
  "$(jq -r '.rows[] | select(.tier=="default") | .clean' <<<"$idata")"
assert_eq "the item still landed, on the strength of the successful rerun" "1" \
  "$(jq -r '.rows[] | select(.tier=="default") | .landed' <<<"$idata")"
assert_eq "but attributed as landed-after-rework, never landed-unchanged" "1" \
  "$(jq -r '.rows[] | select(.tier=="default") | .landed_with_rework' <<<"$idata")"
assert_eq "cost per landed item sums every attempt that landed item made, not just the last" \
  "3" "$(jq -r '.rows[] | select(.tier=="default") | .cost_per_landed_usd' <<<"$idata")"
assert_eq "and so does wall-clock" "600000" \
  "$(jq -r '.rows[] | select(.tier=="default") | .wallclock_per_landed_ms' <<<"$idata")"
assert_eq "a different, trivial-tier model gets its own row, landed unchanged" "1" \
  "$(jq -r '.rows[] | select(.tier=="trivial") | .landed_unchanged' <<<"$idata")"

rdata="$(jq -c '.counts.actor_scorecards.actors[] | select(.actor=="reviewer")' <<<"$odata")"
assert_eq "the Reviewer's own row also reads the rework attributed to it as landed-with-rework" "1" \
  "$(jq -r '.rows[0].landed_with_rework' <<<"$rdata")"
# Three escape records over two reviewed items — 501 carries both a
# human-change-request and a post-merge-revert, 507 carries a post-merge-revert
# alone — and the measure counts *items*, so the answer is 2, not 3. It is also
# 2, not 1, only because both reverts are keyed by their pull request's own
# number and re-keyed onto the work item through `pr_url`: 507 has nothing else
# to make it read as escaped.
assert_eq "escaped items are counted once each, and a revert keyed by PR number joins via pr_url" \
  "2" "$(jq -r '.rows[0].measure.escapes' <<<"$rdata")"
assert_eq "over both items this row reviewed" "2" \
  "$(jq -r '.rows[0].measure.of' <<<"$rdata")"

edata="$(jq -c '.counts.actor_scorecards.actors[] | select(.actor=="enabler")' <<<"$odata")"
assert_eq "enabler-adjudicate and enabler-decide share the critical tier" \
  "critical" "$(jq -r '.rows[0].tier' <<<"$edata")"
assert_eq "one item landed, two were voided" "1" \
  "$(jq -r '.rows[0].landed' <<<"$edata")"
assert_eq "...voided" "2" "$(jq -r '.rows[0].voided' <<<"$edata")"
# 508 was met by both critical stages and is still one examined item: the item
# dedup is per row, not per stage name feeding it. Were it per stage, this
# would read 4 — and cost-per-landed would halve on the next item that landed
# the same way.
assert_eq "an item met by both critical stages is examined once, not once per stage" "3" \
  "$(jq -r '.rows[0].items_examined' <<<"$edata")"
assert_eq "cost per landed item counts only the landed one's own spend" "3" \
  "$(jq -r '.rows[0].cost_per_landed_usd' <<<"$edata")"
assert_eq "its own measure is unblock success — landed over examined" "0.3333333333333333" \
  "$(jq -r '.rows[0].measure.rate' <<<"$edata")"

fdata="$(jq -c '.counts.actor_scorecards.actors[] | select(.actor=="refiner")' <<<"$odata")"
assert_eq "the Refiner's own measure counts items refined, not stage-end attempts" "2" \
  "$(jq -r '.rows[0].measure.refined' <<<"$fdata")"
assert_eq "one of which bounced back" "1" \
  "$(jq -r '.rows[0].measure.bounced_back' <<<"$fdata")"
assert_eq "and one of which landed" "1" \
  "$(jq -r '.rows[0].measure.landed' <<<"$fdata")"

# --- A provider-qualified tier model resolves, not just the bare config value
# (issue #2131) --------------------------------------------------------------
# tier_of compares each stage-end's own recorded model (the bare id the
# launcher actually passed to `claude --model`) against impl_tier_default,
# which this script derives by calling resolve_model_id on the configured
# implementer_model_default. Without providers_load run first, a
# provider-qualified implementer_model_default (e.g. "acme/grok-4.3") fails
# to resolve and falls through to the raw qualified string, so no stage-end's
# bare model id can ever equal it and every row misclassifies as "unmapped" —
# caught in review (PR #2158) alongside the equivalent monitor-cycle.sh gap
# test/monitor-cycle.test.sh covers directly. CONFIG_FILE resolves relative to
# publish-dashboard.sh's own location with no override flag, so — as with the
# lock_stale_after override test above — this runs a full copy of the
# checkout against a config.json this test controls, rather than mutating the
# repository's own shared config.json.
p_app="$tmp_dir/providers-app"
mkdir -p "$p_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$p_app" -xf -
jq '.providers = {acme: {substrate: "claude-code"}}
    | .implementer_model_default = "acme/grok-4.3"' \
  "$SCRIPT_DIR/config.json" > "$p_app/config.json"

p="$(new_home nodeP)"
p_today="$(date -u +%Y-%m-%d)"
printf '{"ts":"%sT01:00:00Z","cycle":"c509","node":"nodeP","event":"stage-end","stage":"implementer","exit_code":0,"model":"grok-4.3","cost_usd":1.0,"duration_ms":100000,"repo":"%s","item":"509"}\n' \
  "$p_today" "$o_repo" > "$p/.local/state/poetic-agents/log.jsonl"
printf '{"ts":"%sT01:05:00Z","cycle":"c509","node":"nodeP","event":"pr-raised","pr_url":"https://github.com/%s/pull/209","repo":"%s","item":"509"}\n' \
  "$p_today" "$o_repo" "$o_repo" >> "$p/.local/state/poetic-agents/log.jsonl"
printf '{"ts":"%sT02:00:00Z","cycle":"c509","node":"nodeP","event":"merge-observed","repo":"%s","item":"509","pr_url":"https://github.com/%s/pull/209"}\n' \
  "$p_today" "$o_repo" "$o_repo" >> "$p/.local/state/poetic-agents/log.jsonl"
env HOME="$p" "$p_app/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
assert_eq "a publish against a configured provider still exits 0" "0" "$?"
pdata="$(tail -n +2 "$p/.local/state/poetic-agents/dashboard/data.js" \
  | sed -e '1s/^window\.DASHBOARD_DATA = //' -e '$ s/;$//')"
pidata="$(jq -c '.counts.actor_scorecards.actors[] | select(.actor=="implementer")' <<<"$pdata")"
assert_eq "a provider-qualified implementer_model_default resolves to its bare id, not left unmapped" \
  "default" "$(jq -r '.rows[0].tier' <<<"$pidata")"
assert_eq "...so the item attributed to that tier is counted" "1" \
  "$(jq -r '.rows[] | select(.tier=="default") | .attempts' <<<"$pidata")"

# --- The process budget on a long history ---------------------------------------
# 300 single-stage cycles ≈ months of history. The per-file scan forked two jq
# per envelope plus one re-parse per row (~900 forks before the detail loop
# even starts); batched, the scan is ~13 forks and the whole publish sits
# around 500 — the bound below is halfway to the old behaviour, generous to
# incidental change but far below a per-file regression.
b="$(new_home nodeB)"
i=0
while (( i < 300 )); do
  make_cycle "$b" "${today_day}T$(printf '%06d' "$i")Z-$i" 1 model-bulk
  i=$(( i + 1 ))
done

# The publisher hardens its own PATH for cron, so a shim directory would be
# bypassed. An exported function wins over any PATH lookup in the child bash
# and is inherited through env — defined inside a subshell so this script's
# own jq calls stay uninstrumented. Calls made by xargs (the batched scan)
# exec jq directly and are not counted, which only makes the bound stricter
# about what it measures: the bash-forked calls the per-file scan multiplied.
count_file="$tmp_dir/jq-count"; : > "$count_file"

start_s=$SECONDS
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() { printf 'x\n' >> "${JQ_COUNT_FILE:?}"; command jq "$@"; }
  export -f jq
  env HOME="$b" JQ_COUNT_FILE="$count_file" "$PUBLISH" --no-github >/dev/null 2>&1
)
assert_eq "bulk publish exits 0" "0" "$?"
elapsed=$(( SECONDS - start_s ))
jq_calls="$(wc -l < "$count_file")"
printf '# bulk publish: 300 cycles, %s jq invocations, %ss\n' "$jq_calls" "$elapsed"
assert_eq "bulk publish stays within its process budget (<1000 jq calls)" \
  "1" "$(( jq_calls < 1000 ))"

datb="$(data_of "$b")"
assert_eq "detail loop stays capped at MAX_CYCLES" \
  "40" "$(jq -r '.counts.cycles_shown' <<<"$datb")"
assert_eq "bulk spend total counts every envelope" \
  "300" "$(jq -r '.counts.spend_total_usd' <<<"$datb")"

# --- The launcher's exit status --------------------------------------------------
# A shortened window (LAUNCHER_WINDOW) runs one real tick and stops; five
# minutes of wall clock is the one thing a test may not spend. Both ticks
# below are genuine: the real launcher wraps the real publish-dashboard.sh,
# unstubbed — what is asserted is the launcher's own exit code and its
# lock-skip logging, neither of which depends on what a GitHub fetch answers,
# so `DASHBOARD_GH_CMD` points at a stand-in that fails every call at once
# rather than reaching the network. Without it, "$a"'s real config.json (this
# repo's own, real repos and a real state_repo) sends the real publish on a
# real fetch — several seconds to many minutes depending on the host's GitHub
# reachability and rate limits — to answer a question this section never asks.
launcher_gh_stub="$tmp_dir/launcher-gh-stub.sh"
cat > "$launcher_gh_stub" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$launcher_gh_stub"

env HOME="$a" LAUNCHER_WINDOW=15 DASHBOARD_GH_CMD="$launcher_gh_stub" "$LAUNCHER" >/dev/null 2>&1
assert_eq "launcher exits 0 on a healthy window" "0" "$?"

# Windows in this file run back to back, where cron's are five minutes apart,
# so the backoff a window persists for the one after it — the third field of
# `.dashboard-tick-cost`, which "A backoff that outlasts its window" below is
# about (#2429) — would reach into the window the next assertion runs, and
# idle it: the real publish above cost seconds, and owes nine times that.
# Expiring the debt by hand between windows is the trick `touch -d` plays on
# the GitHub stamp, standing in for the time cron would have let pass. The two
# costs are kept, because the tail reserve reads them.
expire_backoff() {  # expire_backoff <home>
  local f="$1/.local/state/poetic-agents/.dashboard-tick-cost" gh lc
  [[ -r "$f" ]] || return 0
  read -r gh lc _ < "$f" || true
  printf '%s %s 0\n' "${gh:-0}" "${lc:-0}" > "$f"
}

# And with the lock already held: every tick skips (exit 111 inside), which
# must still be a healthy window, logged as skipped.
lck="$a/.local/state/poetic-agents/dashboard.lck"
log="$a/.local/state/poetic-agents/dashboard.log"
: > "$log"
expire_backoff "$a"
flock "$lck" sleep 30 &
holder=$!
env HOME="$a" LAUNCHER_WINDOW=15 DASHBOARD_GH_CMD="$launcher_gh_stub" "$LAUNCHER" >/dev/null 2>&1
rc=$?
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
assert_eq "launcher exits 0 while another publish holds the lock" "0" "$rc"
assert_contains "skipped ticks are logged" "skipped: publish already running" "$(cat "$log")"

# --- The window-start sweep (agent-ops#1827) -------------------------------------------
# Every window starts by removing the scratch directories at the top of
# $TMPDIR whose owning pid is gone — a Publisher's working set a KILL ended, a
# cycle's scratch from a stale-lock takeover — and leaves a live process's
# alone (lib/scratch.sh). The launcher is the sweep that reaches a standby
# node, whose agent-cycle.sh exits at its role guard before its own.
sw_tmp="$tmp_dir/launcher-sweep-tmp"; mkdir -p "$sw_tmp"
sw_dead="$(dead_pid)"
mkdir -p "$sw_tmp/agent-ops.publish-dashboard.$sw_dead.AbC123" \
         "$sw_tmp/agent-ops.agent-cycle.$sw_dead.DeF456" \
         "$sw_tmp/agent-ops.publish-dashboard.$$.LiVe01"
: > "$log"
env HOME="$a" TMPDIR="$sw_tmp" LAUNCHER_WINDOW=15 DASHBOARD_GH_CMD="$launcher_gh_stub" "$LAUNCHER" >/dev/null 2>&1
sw_left=""
for sw_e in "$sw_tmp"/*."$sw_dead".*; do [[ -e "$sw_e" ]] && sw_left+="${sw_e##*/} "; done
assert_eq "a window removes the scratch directories whose owning pid is dead" "" "$sw_left"
assert_eq "…keeps a live process's" \
  "yes" "$([[ -d "$sw_tmp/agent-ops.publish-dashboard.$$.LiVe01" ]] && echo yes || echo no)"
assert_contains "…and logs what it removed" \
  "swept: removed 2 scratch director(ies) left by dead processes in $sw_tmp" "$(cat "$log")"

# --- The heartbeat's GitHub cadence -----------------------------------------------
# The gate deciding which tick fetches from GitHub is the one thing on this page
# that leaves no evidence when it breaks: a skipped fetch is designed to render
# exactly like a fresh one (it carries the last fetch forward), so a gate that
# never fires shows up only as a PR list that is quietly half an hour old. Its
# predecessor, `EPOCHSECONDS % 300 < 5`, could not fire at all under a `*/5` cron
# entry, and nothing noticed for as long as it was deployed. Hence a test of the
# cadence itself, driven through a stub Publisher (LAUNCHER_PUBLISH_CMD) so that
# asserting on a GitHub tick costs no network call.
l="$(new_home nodeL)"
gh_stamp="$l/.local/state/poetic-agents/.dashboard-github.json"
tick_log="$tmp_dir/ticks"
stub="$tmp_dir/stub-publish.sh"
cat > "$stub" <<'STUB'
#!/usr/bin/env bash
# Stands in for the Publisher: records this tick's mode and, on a GitHub tick,
# writes the fetch stamp where publish-dashboard.sh writes it.
if [[ "${1:-}" == "--no-github" ]]; then
  printf 'local\n' >> "$TICK_LOG"
else
  printf 'github\n' >> "$TICK_LOG"
  printf '{}' > "$GH_STAMP"
fi
STUB
chmod +x "$stub"

run_window() {  # run_window <window-seconds> -> "<github-ticks> <total-ticks>"
  : > "$tick_log"
  env HOME="$l" LAUNCHER_WINDOW="$1" LAUNCHER_PUBLISH_CMD="$stub" \
      TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
  printf '%s %s' "$(grep -c '^github$' "$tick_log")" "$(grep -c . "$tick_log")"
}

# Cold — no stamp at all. A 20-second window runs at least two ticks whatever
# second it starts on, which pins down both halves of the gate: it fires, and
# having fired it stops.
read -r gh_ticks all_ticks <<<"$(run_window 20)"
assert_eq "a cold window fetches from GitHub exactly once" "1" "$gh_ticks"
assert_eq "and keeps publishing locally after that fetch" "1" "$(( all_ticks >= 2 ))"
assert_contains "the GitHub tick is logged" "github: refreshing" \
  "$(cat "$l/.local/state/poetic-agents/dashboard.log")"

# Warm — the stamp the run above left behind is seconds old, so no tick in the
# window that follows may spend an API call.
read -r gh_ticks all_ticks <<<"$(run_window 15)"
assert_eq "a window following a fresh fetch makes no GitHub call" "0" "$gh_ticks"
assert_eq "and still publishes locally" "1" "$(( all_ticks >= 1 ))"

# Aged — once the stamp passes LAUNCHER_GITHUB_MAX_AGE the next tick fetches,
# wherever in the five-minute window that tick happens to fall. This is the
# property the modulo gate could not provide: it needed the window to contain a
# 300-second boundary, and a window opened by cron never does.
touch -d '10 minutes ago' "$gh_stamp"
read -r gh_ticks all_ticks <<<"$(run_window 15)"
assert_eq "a stale stamp is refetched on the next tick" "1" "$gh_ticks"

# A publish that dies before it can stamp the file must not put every following
# tick back into GitHub mode: the launcher stamps the attempt itself.
touch -d '10 minutes ago' "$gh_stamp"
crash_stub="$tmp_dir/crash-publish.sh"
cat > "$crash_stub" <<'STUB'
#!/usr/bin/env bash
# A Publisher that dies before it reaches its own stamp write.
if [[ "${1:-}" == "--no-github" ]]; then printf 'local\n' >> "$TICK_LOG"
else printf 'github\n' >> "$TICK_LOG"; fi
exit 1
STUB
chmod +x "$crash_stub"
: > "$tick_log"
env HOME="$l" LAUNCHER_WINDOW=20 LAUNCHER_PUBLISH_CMD="$crash_stub" \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_eq "a publish that never stamps still only gets one GitHub tick a window" \
  "1" "$(grep -c '^github$' "$tick_log")"

# --- A log holed by an unclean stop --------------------------------------------
# A container killed mid-append leaves NULs where the last writes should be.
# One NUL makes the whole file binary to grep, which then stops
# printing matches for everything around it — so the damage is not the lost
# lines but every later read of the 8 MB that survived.
launcher_log="$l/.local/state/poetic-agents/dashboard.log"
{ printf 'before the hole\n'; printf '\0\0\0\0\0\0\0\0'; printf 'after the hole\n'; } > "$launcher_log"
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
repaired="$(cat "$launcher_log")"
assert_eq "the hole is gone" "0" "$(tr -cd '\0' < "$launcher_log" | wc -c)"
assert_contains "the lines around it survive (before)" "before the hole" "$repaired"
assert_contains "and after"                            "after the hole"  "$repaired"
assert_contains "the loss is recorded, not closed over" "dropped 8 NUL byte(s)" "$repaired"

# An intact log must be left exactly as it is — no rewrite, no marker.
printf 'nothing wrong here\n' > "$launcher_log"
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_lacks "an intact log gets no repair marker" "repaired: dropped" "$(cat "$launcher_log")"
assert_contains "and keeps what it had" "nothing wrong here" "$(cat "$launcher_log")"

# --- The same repair, generalised to state_dir's three JSONL logs (#794) ------
# `dashboard.log` is plain text; these are `.jsonl`, so a repair record there
# must itself be a JSON line — the same NUL run appended as a plain sentence
# would be exactly what every `fromjson? // empty` reader silently drops,
# reproducing the failure this exists to close.
jsonl_dir="$l/.local/state/poetic-agents"
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  target="$jsonl_dir/$name"
  { printf '{"ts":"2026-08-08T16:36:00Z","event":"before"}\n'; printf '\0\0\0\0\0'; \
    printf '{"ts":"2026-08-08T16:37:00Z","event":"after"}\n'; } > "$target"
done
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  target="$jsonl_dir/$name"
  assert_eq "$name: the hole is gone" "0" "$(tr -cd '\0' < "$target" | wc -c)"
  assert_eq "$name: every line, including the repair record, is valid JSON" \
    "3" "$(jq -s 'length' < "$target" 2>/dev/null)"
  record="$(tail -n1 "$target")"
  assert_eq "$name: the repair record is a JSON log-repaired event" "log-repaired" \
    "$(jq -r '.event' <<<"$record")"
  assert_eq "$name: the repair record counts the dropped bytes" "5" \
    "$(jq -r '.dropped_nul_bytes' <<<"$record")"
  assert_eq "$name: the repair record names this node" "launcher-test-node" \
    "$(jq -r '.node' <<<"$record")"
  assert_contains "$name: the lines around the hole survive" '"event":"before"' "$(cat "$target")"
  assert_contains "$name: and after" '"event":"after"' "$(cat "$target")"
done

# An intact JSONL log is left exactly as it is too.
: > "$tick_log"
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  printf '{"ts":"2026-08-08T16:36:00Z","event":"fine"}\n' > "$jsonl_dir/$name"
done
env HOME="$l" LAUNCHER_WINDOW=15 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
for name in log.jsonl review-log.jsonl revert-rate.jsonl; do
  assert_eq "$name: an intact JSONL log gets no repair record appended" "1" \
    "$(jq -s 'length' < "$jsonl_dir/$name")"
done

# --- log.jsonl waits while the implementation cycle holds its lock (#2037) ----
# A running cycle copies its own new events into its union snapshot by line
# number — `tail -n "+$(( log_lines_before + 1 ))"`, with `log_lines_before`
# from `wc -l` — so a repair that dropped K damaged lines under it and appended
# one record would move every later line up by K-1, and the snapshot would
# silently lose that many of the cycle's events. While `lock.json` names a live
# pid in this container, the launcher leaves `log.jsonl` for a later window;
# `review-log.jsonl`, which nothing reads by offset, is repaired as usual.
for name in log.jsonl review-log.jsonl; do
  printf '%s\n' '{"ts":"2026-09-16T20:30:00Z","event":"before"}' \
    '{"ts":"2026-09-16T20:31:00Z","event":"x","core":{"limit":5000,{"ts":"2026-09-16T20:32:00Z","event":"y"}' \
    '{"ts":"2026-09-16T20:33:00Z","event":"z","core":{"limit":5000,{"ts":"2026-09-16T20:34:00Z","event":"w","d":{' \
    > "$jsonl_dir/$name"
done
offset_log_before="$(cat "$jsonl_dir/log.jsonl")"
sleep 300 &
cycle_pid=$!
jq -nc --argjson pid "$cycle_pid" --arg host "$HOSTNAME" \
  '{pid: $pid, started_at: "2026-09-16T20:00:00Z", host: $host}' > "$jsonl_dir/lock.json"
env HOME="$l" LAUNCHER_WINDOW=1 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_eq "log.jsonl is not rewritten while the cycle holds its lock" \
  "$offset_log_before" "$(cat "$jsonl_dir/log.jsonl")"
assert_eq "  ... while review-log.jsonl, which nothing reads by offset, is repaired" "1" \
  "$(grep -c '"event":"log-repaired"' "$jsonl_dir/review-log.jsonl")"
kill "$cycle_pid" 2>/dev/null
wait "$cycle_pid" 2>/dev/null
env HOME="$l" LAUNCHER_WINDOW=1 LAUNCHER_PUBLISH_CMD="$stub" NODE_NAME=launcher-test-node \
    TICK_LOG="$tick_log" GH_STAMP="$gh_stamp" "$LAUNCHER" >/dev/null 2>&1
assert_eq "once the lock's pid has gone, log.jsonl is repaired too" "1" \
  "$(grep -c '"event":"log-repaired"' "$jsonl_dir/log.jsonl")"
rm -f "$jsonl_dir/lock.json"

# --- The loop paces itself off what a tick actually costs (#799) ----------------
# The loop used to sleep to the next 5-second boundary and no further, whatever
# the tick before it had cost, on the assumption a tick fits in five seconds.
# Nothing measured a tick, so nothing noticed when that stopped being true: a
# publish reached 20-22s on every node and the window ran rebuilds back to back,
# ~11 per window and roughly 78% of a core, with the page byte-identical each
# time on an idle node. The three assertions below are the three halves of the
# fix that can each break on their own — the backoff exists, it does *not* cost
# an idle node its cadence, and the window stops rather than starting a tick it
# cannot fit.
#
# A stub Publisher of known cost (LAUNCHER_PUBLISH_CMD) drives all three, and
# each asserts on the *gaps between ticks* rather than on a tick count, so a
# slow or loaded CI box shifts every timestamp together and changes nothing.
pace_home="$(new_home nodeP)"
pace_log="$tmp_dir/pace-ticks"
pace_stub="$tmp_dir/pace-publish.sh"
cat > "$pace_stub" <<'STUB'
#!/usr/bin/env bash
# Records when this tick started, then costs exactly what it is told to.
printf '%s\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
sleep "${STUB_COST:-0}"
STUB
chmod +x "$pace_stub"

run_paced() {  # run_paced <window> <cost-seconds> <divisor>
  : > "$pace_log"
  # Each call is a window on its own: what the previous call's last tick still
  # owed past its window (#2429) is expired, as cron's five-minute gap would.
  expire_backoff "$pace_home"
  env HOME="$pace_home" LAUNCHER_WINDOW="$1" STUB_COST="$2" LAUNCHER_DUTY_DIVISOR="$3" \
      LAUNCHER_PUBLISH_CMD="$pace_stub" TICK_LOG="$pace_log" "$LAUNCHER" >/dev/null 2>&1
}
# The smallest gap between consecutive ticks, in whole seconds, or -1 for a run
# that produced fewer than two ticks (which every caller below asserts on
# separately, so "no gaps" can never masquerade as "a big gap").
min_gap() {
  awk 'NR > 1 { d = $1 - p; if (m == "" || d < m) m = d } { p = $1 }
       END { print (m == "" ? -1 : int(m)) }' "$pace_log"
}

# Cheap ticks must keep the cadence they had. This is the half of the fix that a
# plain "sleep longer" would break: the hand-applied mitigation this replaces
# (LAUNCHER_WINDOW=15 on all four production nodes) bought its CPU back by
# making the page five minutes stale even when a tick cost 0.4s.
#
# 40 seconds, not 20, for the same reason the next block below is 40 rather
# than 30: every iteration pays a mandatory alignment sleep of up to 5s (the
# loop's own `sleep $(( 5 - EPOCHSECONDS % 5 ))`, landing each tick on a
# 5-second boundary) *before* the reserve that guards the second tick is
# checked. Two of those in a row — one for tick one, one for tick two — can
# cost 10s of wall clock on their own, worst case, before either tick's
# measured cost or its backoff enters into it at all. Against a 20-second
# window that collapses straight into the 10s `tick_margin` reserve
# `lib`/`scripts/publish-dashboard-launcher.sh` holds back for a tick that
# might not fit, and the second tick is deferred rather than started — this
# raced and lost on CI's arm64 leg (agent-ops#1750) the same way the block
# below did on #1383. Widening the window leaves the pair's own worst case
# with room to spare while still measuring the same near-zero cost and
# near-zero backoff.
run_paced 40 0 9
assert_eq "a window of cheap ticks still runs several" "1" "$(( $(grep -c . "$pace_log") >= 2 ))"
assert_eq "and they stay on the 5-second cadence" "1" "$(( $(min_gap) <= 6 ))"

# An expensive tick earns a backoff proportional to what it cost: 1s at 1:9 owes
# at least 9 seconds of idle before the next tick may start.
#
# 40 seconds, not 30, because a 30-second window cannot always fit the second
# tick this asserts on — it raced, and lost on CI's arm64 leg during the review
# of agent-ops#1383. The arithmetic: the loop admits a tick only while
# `EPOCHSECONDS < endat - tick_margin` and re-checks `endat - reserve_s` (both
# `startat + 20` at this window size, `tick_margin` and the unmeasured
# `local_cost_s` floor being 10 apiece). Tick one starts on the first 5-second
# boundary, so anywhere in `startat + 1..5`; it costs ~1.05s and earns
# ~9.45s of backoff; and the boundary alignment at the top of iteration two
# adds another 1..5s. That puts tick two's start anywhere in
# `startat + 12.5..20.5` — and the top of that range is past the bound, for no
# reason to do with how loaded the box is. Widening the window moves the bound
# to `startat + 30` and leaves the same range 10 seconds of headroom, without
# touching the backoff being measured: `min_gap` below still reads the ~10.5s
# gap the 1:9 duty ratio produces, because the clamp that could shorten it
# (`max_next_tick_ms`) is looser here, not tighter.
run_paced 40 1 9
assert_eq "an expensive tick is followed by a real backoff" "1" "$(( $(grep -c . "$pace_log") >= 2 ))"
assert_eq "and the backoff is proportional to its cost" "1" "$(( $(min_gap) >= 9 ))"
assert_contains "the cost and the backoff are logged, not left to top" "pacing: tick cost" \
  "$(cat "$pace_home/.local/state/poetic-agents/dashboard.log")"

# The window's tail is reserved for a tick the size of the last one, not for the
# 5-second tick this loop was written around. With a 6s publish and 10s of
# margin, a 20-second window has room for exactly one: the bare loop would have
# started a second at t=14 and handed a 6-second overrun to the next cron firing.
run_paced 20 6 1
assert_eq "a tick the window cannot fit is not started" "1" "$(grep -c . "$pace_log")"

# The computed backoff itself is capped to what the window has left, never to
# whatever last_cost_ms * duty_divisor comes to unclamped (agent-ops#1305). A
# node livelocked by a memory cgroup's throttling measured a 4,511,835 ms
# tick, which this loop turned into a logged "next tick in 40606s" (11.3
# hours) — harmless there only because the window's own `endat` guard broke
# the loop first, and worth clamping regardless, since that guard is a
# coincidence of this incident's numbers, not a property the backoff itself
# ever had to respect before. A one-second tick at a deliberately inflated
# 1:50 duty divisor reproduces the same shape without waiting for the real
# defect or a five-minute window.
run_paced 20 1 50
assert_eq "a hugely inflated backoff still starts only the one tick the window can fit" \
  "1" "$(grep -c . "$pace_log")"
logged_backoff_s="$(grep -oE 'next tick in [0-9]+s' "$pace_home/.local/state/poetic-agents/dashboard.log" | \
  tail -n1 | grep -oE '[0-9]+')"
assert_eq "…and the logged backoff never claims more seconds than the window itself has" \
  "1" "$(( logged_backoff_s <= 20 ))"

# --- ...and the reserve is per tick kind, across windows (#807) ---------------
# The reserve above was taken against `last_cost_ms` — the previous tick, of
# whichever kind. That held only while every tick was expensive. #804 made the
# no-op path fire, so the previous tick became a sub-second skip, the reserve
# collapsed to the bare tick_margin, and a 45s GitHub tick starting in the last
# half-minute overran the window. supercronic runs no overlapping instance of a
# job, so it dropped the entire next window and the page went ten minutes
# without an update.
#
# The cost therefore has to be remembered per kind, and it has to survive the
# process: cron starts a fresh launcher every window, and the reserve is needed
# on a window's *first* tick. An in-process counter would be reset exactly when
# it is wanted — inert in production while passing any single-window test,
# which is how #793 shipped and stayed shipped for a day and a half. So the
# first window here measures a real GitHub tick, and the second reads what the
# first persisted.
tail_home="$(new_home nodeT)"
tail_state="$tail_home/.local/state/poetic-agents"
tail_log="$tmp_dir/tail-ticks"
tail_stub="$tmp_dir/tail-publish.sh"
cat > "$tail_stub" <<'STUB'
#!/usr/bin/env bash
# The launcher passes --no-github for a local tick and nothing at all for a
# GitHub one, so the stub can cost what that kind is told to cost.
if [[ "${1:-}" == "--no-github" ]]; then
  printf '%s local\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
  sleep "${STUB_LOCAL_COST:-0}"
else
  printf '%s github\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
  sleep "${STUB_GH_COST:-0}"
fi
STUB
chmod +x "$tail_stub"

run_tail() {  # run_tail <window> <gh-max-age> <local-cost> <gh-cost>
  env HOME="$tail_home" LAUNCHER_WINDOW="$1" LAUNCHER_GITHUB_MAX_AGE="$2" \
      STUB_LOCAL_COST="$3" STUB_GH_COST="$4" LAUNCHER_DUTY_DIVISOR=1 \
      LAUNCHER_PUBLISH_CMD="$tail_stub" TICK_LOG="$tail_log" "$LAUNCHER" >/dev/null 2>&1
}
tail_kinds() { awk '{print $2}' "$tail_log" | sort -u | tr '\n' ' '; }

# Window one: the stamp has aged out (max age 0), so the first tick is a GitHub
# tick, and it costs 15s — longer than tick_margin, which is what makes the
# reserve bite at all. Nothing else fits, which is the point: one measured
# GitHub tick is all the next window needs.
: > "$tail_log"
run_tail 20 0 0 15
assert_contains "a GitHub tick runs when the stamp has aged out" "github" "$(tail_kinds)"
assert_eq "and what it cost outlives the window that measured it" "1" \
  "$(( $(awk '{print $1+0}' "$tail_state/.dashboard-tick-cost" 2>/dev/null || echo 0) >= 15 ))"

# Window two: cheap local ticks every 5s, and a GitHub tick coming due 18s into
# a 30s window — so it would start around t=20 and run to t=35, five seconds
# past the window and into the next cron firing. The bare loop reserved against
# the last *local* tick (~0s) and started it. The kind-aware reserve reads the
# 15s window one persisted and stops instead.
touch "$tail_state/.dashboard-github.json"
# The 15s GitHub tick leaves window two nothing to idle through: a refresh's
# pacing is its due age, never a persisted backoff (#2429, the section after
# the next), so the reserve this section is about is all window two sees.
assert_eq "a refresh leaves no backoff for the next window to honour" "0" \
  "$(awk '{print $3+0}' "$tail_state/.dashboard-tick-cost" 2>/dev/null)"
: > "$tail_log"
run_tail 30 18 0 15
assert_eq "a GitHub tick that cannot fit the tail is not started" "local " "$(tail_kinds)"
assert_contains "and the window says why, rather than just going quiet" \
  "deferred: a github tick needs" "$(cat "$tail_state/dashboard.log")"

# The reserve must not cost an idle window its cheap ticks: a local tick's own
# cost is what gates a local tick, not the expensive kind's.
assert_eq "cheap local ticks still run several to a window" "1" \
  "$(( $(grep -c . "$tail_log") >= 2 ))"

# --- The GitHub refresh is due by its own cost, not a fixed age (#2429) --------
# The stamp's age gated a refresh at a fixed 285s however long the refresh
# took. On 2026-10-16 a refresh cost 500–1,100s on every node, so it was due
# again 285s after it finished, every window's first tick was one, and the 1:9
# the section above holds every tick to never reached the one kind that cost
# the most. The due age is the larger of LAUNCHER_GITHUB_MAX_AGE and
# duty_divisor times what the last refresh cost; with the floor at 0 and a 3s
# refresh at 1:9 it is 27s, which a 15-second window started at once cannot
# reach however loaded the box: its last tick starts no later than 10s after
# it opened (`endat - tick_margin`, then one 5-second alignment), and it opened
# in the refresh's own tail, so the stamp — which the launcher touches as the
# refresh ends — is at most about 13s old at any tick it runs.
#
# The stub sleeps 2.5s rather than 3: the launcher rounds a cost up to whole
# seconds, so 2.5s plus the stub's own start-up measures as 3s on any box with
# under half a second of overhead per process, and as 4s on one with more —
# the due age the assertions expect is built from the cost the launcher
# persisted, whichever it was, so a loaded box shifts both together. 15-second windows
# for the reason the cadence section above uses them: the loop admits a first
# tick only in the window's first `LAUNCHER_WINDOW - 10` seconds, and five of
# those cover the launcher's own start-up on a loaded box.
due_home="$(new_home nodeD)"
due_state="$due_home/.local/state/poetic-agents"
due_log="$tmp_dir/due-ticks"
run_due() {  # run_due <window> <pace-cap>
  : > "$due_log"
  env HOME="$due_home" LAUNCHER_WINDOW="$1" LAUNCHER_PACE_CAP="$2" \
      LAUNCHER_GITHUB_MAX_AGE=0 LAUNCHER_DUTY_DIVISOR=9 \
      STUB_LOCAL_COST=0 STUB_GH_COST=2.5 \
      LAUNCHER_PUBLISH_CMD="$tail_stub" TICK_LOG="$due_log" "$LAUNCHER" >/dev/null 2>&1
}
due_kinds() { awk '{print $2}' "$due_log" | sort -u | tr '\n' ' '; }
due_dashboard_log="$due_state/dashboard.log"

# Window one: nothing measured yet, so the due age is the bare floor and the
# cold stamp is refetched at once — and the line says which age it was gated
# on, because once that age follows the cost a reader of the log cannot tell
# a slow refresh paying for itself from a gate that failed to fire.
run_due 15 3600
assert_contains "a refresh runs when nothing has been measured" "github" "$(due_kinds)"
assert_contains "and the log states the due age it was gated on" \
  "github: refreshing (last fetch never, due after 0s)" "$(cat "$due_dashboard_log")"
due_cost="$(awk '{print $1+0}' "$due_state/.dashboard-tick-cost" 2>/dev/null)"
assert_eq "the refresh's cost is persisted, rounded up to 3s or 4s" "1" \
  "$(( due_cost >= 3 && due_cost <= 4 ))"
# A refresh persists no backoff of its own: its due age is its pacing. A
# backoff honoured as well would end exactly as the due age fell, so the first
# tick after every refresh would be another refresh and no local tick would
# run while a refresh cost more than a ninth of LAUNCHER_GITHUB_MAX_AGE.
assert_eq "and persists no backoff: a refresh's due age is its pacing" "0" \
  "$(awk '{print $3+0}' "$due_state/.dashboard-tick-cost" 2>/dev/null)"

# Window two, at once, with nothing owed: the stamp is seconds old and the
# refresh is not due for 27s (36s on a box that measured 4s), so every tick in
# a 15s window is local. Under the fixed floor alone, every one of them was a
# refresh.
run_due 15 3600
assert_eq "a window inside the cost-derived due age makes no GitHub call" "local " "$(due_kinds)"

# Window three: once the stamp passes the due age, the next tick fetches.
touch -d '2 minutes ago' "$due_state/.dashboard-github.json"
expire_backoff "$due_home"
run_due 15 3600
assert_contains "a stamp older than the due age is refetched" "github" "$(due_kinds)"
assert_eq "and the line names the cost-derived due age" "1" \
  "$(( $(grep -cE "github: refreshing \\(last fetch [0-9]+s ago, due after $(( due_cost * 9 ))s\\)" "$due_dashboard_log") >= 1 ))"

# The cap bounds the due age too: with LAUNCHER_PACE_CAP=5 a stamp 10s old is
# past due although the 27s have not passed.
touch -d '10 seconds ago' "$due_state/.dashboard-github.json"
expire_backoff "$due_home"
run_due 15 5
assert_contains "the due age is capped at LAUNCHER_PACE_CAP" "github" "$(due_kinds)"
assert_eq "and the line says so" "1" \
  "$(( $(grep -cE 'github: refreshing \(last fetch [0-9]+s ago, due after 5s\)' "$due_dashboard_log") >= 1 ))"

# --- A backoff that outlasts its window is honoured by the next one (#2429) ----
# The pacing section above proves the loop idles nine times a tick's cost —
# inside its window. The backoff lived in the launcher's own process, so a
# tick whose backoff ran past the window's end was followed, five minutes
# later, by a fresh launcher that ran its first tick at once: the 1:9 held for
# exactly as long as nine times a tick fitted in 295s, and on 2026-10-16 no
# tick on any node did. The instant the backoff ends is therefore persisted as
# the third field of `.dashboard-tick-cost`, and a window that opens before it
# either idles until it (when a tick can still fit after it) or exits with no
# tick at all.
#
# A 2s local tick at 1:9 owes 18s. Window one is 15s, so the tick's backoff
# runs past its end by at least 5s and must be persisted; window two, also 15s
# and started at once, opens inside the debt with no room for a tick past it,
# and must run none; window three, 45s, has room, and its first tick must
# start no sooner than 18s after window one's tick ended. The gap is measured
# from the stub's own timestamps, so a loaded box that shifts every instant
# together changes nothing. 45s rather than 40 for window three because the
# debt can end up to 25s after window one opened and the window must still
# have the loop's 10s margin past that, with room to spare for the arm64 leg
# (agent-ops#1750).
carry_home="$(new_home nodeC)"
carry_state="$carry_home/.local/state/poetic-agents"
carry_log="$tmp_dir/carry-ticks"
carry_stub="$tmp_dir/carry-publish.sh"
cat > "$carry_stub" <<'STUB'
#!/usr/bin/env bash
# Records when this tick started and when it ended, on its own clock, so the
# gap the next window keeps is measured from the tick's end rather than from
# anything the launcher logged.
printf '%s start\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
sleep "${STUB_COST:-0}"
printf '%s end\n' "${EPOCHREALTIME/,/.}" >> "$TICK_LOG"
STUB
chmod +x "$carry_stub"
run_carry() {  # run_carry <window> <pace-cap>
  env HOME="$carry_home" LAUNCHER_WINDOW="$1" LAUNCHER_PACE_CAP="$2" \
      STUB_COST=2 LAUNCHER_DUTY_DIVISOR=9 \
      LAUNCHER_PUBLISH_CMD="$carry_stub" TICK_LOG="$carry_log" "$LAUNCHER" >/dev/null 2>&1
}
# The third field, or 0 when there is none: a launcher without the field
# must read as owing nothing, and so must this.
carry_owed() { awk '{print $3+0}' "$carry_state/.dashboard-tick-cost" 2>/dev/null || echo 0; }
carry_dashboard_log="$carry_state/dashboard.log"
# A fresh stamp keeps every tick local; the refresh cadence is the section
# above's concern.
touch "$carry_state/.dashboard-github.json"

: > "$carry_log"
run_carry 15 3600
carry_t1_end="$(awk '$2 == "end" {print $1; exit}' "$carry_log")"
assert_eq "window one runs its one tick" "1" "$(grep -c ' end$' "$carry_log")"
assert_eq "and persists the instant the tick's backoff ends, in the future" "1" \
  "$(( $(carry_owed) > EPOCHSECONDS ))"
assert_eq "…at least 18s past the tick's end" "1" \
  "$(awk -v f="$(carry_owed)" -v e="$carry_t1_end" 'BEGIN { print (f - e >= 18) ? 1 : 0 }')"

# Window two: inside the debt, with no room for a tick past it.
run_carry 15 3600
assert_eq "a window that opens inside the debt exits 0" "0" "$?"
assert_eq "and runs no tick" "1" "$(grep -c ' end$' "$carry_log")"
assert_contains "and says why, rather than just going quiet" \
  "pacing: window idle — the last tick's backoff runs to" "$(cat "$carry_dashboard_log")"

# Window three: room for a tick once the debt is paid.
run_carry 45 3600
carry_t3_start="$(awk '$2 == "start" { n++; if (n == 2) { print $1; exit } }' "$carry_log")"
assert_eq "a window with room past the debt runs a tick" "1" \
  "$(( $(grep -c ' end$' "$carry_log") >= 2 ))"
assert_eq "…no sooner than 18s after window one's tick ended" "1" \
  "$(awk -v s="${carry_t3_start:-0}" -v e="$carry_t1_end" 'BEGIN { print (s - e >= 18) ? 1 : 0 }')"
assert_contains "and logs the idle it took first" \
  "pacing: idle until" "$(cat "$carry_dashboard_log")"

# --- …and the persisted backoff is capped (#2429, after #1305) ----------------
# A persisted backoff scales with the tick's cost, and nothing upstream bounds
# what wedges a tick: #1305's 4,511,835 ms tick is 11.3 hours at 1:9, and a
# page eleven hours behind is not an outage an operator can read, where one
# an hour behind is. LAUNCHER_PACE_CAP bounds it: 10s here, against the 18s
# the same tick would otherwise owe, in a 12s window so that the capped backoff
# still ends past the window's end — a backoff ending inside its window is
# owed to no window that opens after it, and is not persisted. The persisted
# instant is rounded up to a whole second from the launcher's own clock, which
# reads the tick's end only once the stub has exited and `flock` has returned;
# so it may sit up to one second of rounding plus that exit latency past the
# cap. Measured from the stub's own end stamp that is 12s, not 11: a stamp
# whose fraction lies within the latency of the next whole second crosses it
# before the launcher reads the end, and the ceiling then adds most of another.
expire_backoff "$carry_home"
touch "$carry_state/.dashboard-github.json"
: > "$carry_log"
run_carry 12 10
carry_cap_end="$(awk '$2 == "end" {print $1; exit}' "$carry_log")"
assert_eq "a capped backoff is still persisted as an instant past the tick's end" "1" \
  "$(awk -v f="$(carry_owed)" -v e="${carry_cap_end:-0}" 'BEGIN { print (f > e) ? 1 : 0 }')"
assert_eq "…and no more than the cap, plus the rounding and the tick's exit latency, past it" "1" \
  "$(awk -v f="$(carry_owed)" -v e="${carry_cap_end:-0}" 'BEGIN { print (f - e <= 12) ? 1 : 0 }')"

# --- …and an instant the launcher could not have written reads as nothing owed
# The window-idle path exits without a tick and persists nothing, so a third
# field far enough ahead — a hand edit, a clock stepped back after the write,
# another machine's file — would otherwise keep every window idle until
# someone noticed the file. The launcher never writes an instant more than the
# cap, rounded up, past a tick's end, and that end precedes any window that
# reads it; so an instant further ahead than that is bounded on read the way a
# non-number is, as 0, and the window runs its tick. 15s and the same 2s stub,
# for the reasons the sections above give.
printf '1 1 99999999999\n' > "$carry_state/.dashboard-tick-cost"
: > "$carry_log"
run_carry 15 3600
assert_eq "an instant beyond the cap reads as nothing owed, and the window runs its tick" "1" \
  "$(grep -c ' end$' "$carry_log")"

# --- The cron panel survives a rotation (TD26072501, spec requirement 2.6) ------
# scripts/rotate-logs.sh renames cron.log to cron.log.1 once it grows past
# log_retained_bytes, leaving a fresh, short cron.log behind. The panel must
# not go blank for the tick that lands between rotation and the log
# regaining 40 lines of its own — it reads cron.log.1 too, oldest first.
p="$(new_home nodeP)"
cron_log="$p/.local/state/poetic-agents/cron.log"
printf 'old-line-%d\n' 1 2 3 > "$cron_log.1"
printf 'new-line-%d\n' 1 2 > "$cron_log"
run_publish "$p"
pdata="$(data_of "$p")"
assert_eq "the panel carries every line, old and new" "5" \
  "$(jq '.cron_tail | length' <<<"$pdata")"
assert_eq "the oldest rotated line comes first" "old-line-1" \
  "$(jq -r '.cron_tail[0]' <<<"$pdata")"
assert_eq "the newest live line comes last" "new-line-2" \
  "$(jq -r '.cron_tail[-1]' <<<"$pdata")"

# A live file that already fills the 40-line window on its own needs nothing
# from .1 — the rotated generation must not leak into a panel that doesn't
# need it.
q="$(new_home nodeQ)"
cron_log_q="$q/.local/state/poetic-agents/cron.log"
printf 'stale-rotated-line\n' > "$cron_log_q.1"
for i in $(seq 1 45); do printf 'live-line-%d\n' "$i"; done > "$cron_log_q"
run_publish "$q"
qdata="$(data_of "$q")"
assert_eq "the panel stays capped at 40" "40" "$(jq '.cron_tail | length' <<<"$qdata")"
assert_lacks "and a rotated line the live file doesn't need is left out" \
  "stale-rotated-line" "$(jq -c '.cron_tail' <<<"$qdata")"

# --- The fleet view (DASHBOARD-SPEC "one fleet view from every node") -----------
# A synthetic peer materialised the way state-sync fetch would: its own state
# tree under the peers directory, with a heartbeat, a log and one cycle whose
# transcript carries a cost, a foreign path and a token — the peer's records
# must merge into every roll-up AND pass through the same redaction as our own.
f="$(new_home nodeF)"
peer="$f/.cache/poetic-agents/workspaces/.agent-ops-peers/peer1"
peer2="$f/.cache/poetic-agents/workspaces/.agent-ops-peers/peer2"
mkdir -p "$peer/cycles/${today_day}T040000Z-peer1-77" "$peer2" "$f/.local/state/poetic-agents/fleet-cache"
printf '{"node":"peer1","role":"active","ts":"%s","last_cycle":"%sT040000Z-peer1-77"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$today_day" > "$peer/heartbeat.json"
# peer1 is mid-cycle: a `cycle-start` with no `cycle-end`, a coordinator stage
# that finished, an implementer stage that has not, and the selection between
# them. That is the whole of what a peer publishes about what it is doing —
# it publishes no lock — so it is the whole of what its card can be built from.
{
  printf '{"ts":"2026-01-01T04:00:00Z","cycle":"%sT040000Z-peer1-77","node":"peer1","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-01-01T04:00:01Z","cycle":"%sT040000Z-peer1-77","node":"peer1","event":"stage-start","stage":"coordinator"}\n' "$today_day"
  printf '{"ts":"2026-01-01T04:00:02Z","cycle":"%sT040000Z-peer1-77","node":"peer1","event":"stage-end","stage":"coordinator","exit_code":0}\n' "$today_day"
  printf '{"ts":"2026-01-01T04:00:03Z","cycle":"%sT040000Z-peer1-77","node":"peer1","event":"selection","repo":"Poetic-Poems/poetic","item":"TD26071401","source":"tech-debt","title":"share the limit detector"}\n' "$today_day"
  printf '{"ts":"2026-01-01T04:00:04Z","cycle":"%sT040000Z-peer1-77","node":"peer1","event":"stage-start","stage":"implementer"}\n' "$today_day"
} > "$peer/log.jsonl"
printf '{"type":"result","subtype":"success","total_cost_usd":0.25,"duration_ms":5,"num_turns":1,"is_error":false,"modelUsage":{"model-p":{"costUSD":0.25}},"result":"peer secret ghp_9876543210abcdefXYZ9876 in /home/peeruser/thing"}' \
  > "$peer/cycles/${today_day}T040000Z-peer1-77/coordinator.out"
# peer2 is between cycles: its last one ran to `cycle-end`.
printf '{"node":"peer2","role":"active","ts":"%s","last_cycle":"%sT033000Z-peer2-88"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$today_day" > "$peer2/heartbeat.json"
{
  printf '{"ts":"2026-01-01T03:30:00Z","cycle":"%sT033000Z-peer2-88","node":"peer2","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-01-01T03:30:01Z","cycle":"%sT033000Z-peer2-88","node":"peer2","event":"selection","repo":"Poetic-Poems/poetic-fiddle","item":"issue-9","source":"issues","title":"an issue"}\n' "$today_day"
  printf '{"ts":"2026-01-01T03:40:00Z","cycle":"%sT033000Z-peer2-88","node":"peer2","event":"cycle-end","exit_code":0}\n' "$today_day"
} > "$peer2/log.jsonl"
# This node holds a live lock (this test process is the pid), so its own row is
# read from the lock rather than derived. The `-skipped` cycle after it is the
# case that makes the distinction load-bearing: a tick that starts, finds the
# lock held and ends is the newest `cycle-start` on this node while the cycle
# actually holding the lock is still running.
self_cid="${today_day}T050000Z-nodeF-self-$$"
make_cycle "$f" "$self_cid" 0.50 model-a
{
  printf '{"ts":"2026-01-01T05:00:00Z","cycle":"%s","node":"nodeF-self","event":"cycle-start"}\n' "$self_cid"
  printf '{"ts":"2026-01-01T05:00:01Z","cycle":"%s","node":"nodeF-self","event":"stage-start","stage":"coordinator"}\n' "$self_cid"
  printf '{"ts":"2026-01-01T05:00:02Z","cycle":"%s","node":"nodeF-self","event":"stage-end","stage":"coordinator","exit_code":0}\n' "$self_cid"
  printf '{"ts":"2026-01-01T05:00:03Z","cycle":"%s","node":"nodeF-self","event":"selection","repo":"Poetic-Poems/poetic","item":"TD26072004","source":"tech-debt","title":"bound the local history"}\n' "$self_cid"
  printf '{"ts":"2026-01-01T05:00:04Z","cycle":"%s","node":"nodeF-self","event":"stage-start","stage":"implementer"}\n' "$self_cid"
  printf '{"ts":"2026-01-01T05:10:00Z","cycle":"%sT051000Z-nodeF-self-skipped","node":"nodeF-self","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-01-01T05:10:01Z","cycle":"%sT051000Z-nodeF-self-skipped","node":"nodeF-self","event":"cycle-skipped","detail":"lock held"}\n' "$today_day"
  printf '{"ts":"2026-01-01T05:10:02Z","cycle":"%sT051000Z-nodeF-self-skipped","node":"nodeF-self","event":"cycle-end","exit_code":0}\n' "$today_day"
} > "$f/.local/state/poetic-agents/log.jsonl"
printf '{"pid":%s,"started_at":"2026-01-01T05:00:00Z"}' "$$" > "$f/.local/state/poetic-agents/lock.json"
# A cached fleet limit flag (requirement 2.1): shown without any GitHub call.
# Deliberately in the pre-`reset_known` shape, carrying the superseded
# `needs_human`: a node upgrades before its peers do, and a flag written by
# one still on the previous release must render rather than break.
printf '{"resume_at":"2031-01-01T00:00:00Z","class":"monthly-spend","needs_human":true,"node":"peer1","ts":"2026-01-01T04:01:00Z"}' \
  > "$f/.local/state/poetic-agents/fleet-cache/limit.json"
# A `review-stage-end` in review-log.jsonl, never log.jsonl — the review
# pipeline's own stream (issue #1586). `stage_budget_observations` already
# maps this event to actor `project-reviewer`; this fixture is what proves
# the Publisher actually feeds it that stream. Dated against real "now"
# (unlike this block's other, fixed 2026-01-01 events, which the stage-budget
# fold never reads) because `stage_budget_table`'s own window_days bounds how
# far back it looks, and `run_publish` below pins no `--now` of its own.
printf '{"ts":"%s","node":"nodeF-self","event":"review-stage-end","repo":"Poetic-Poems/poetic","model":"model-a","exit_code":0,"duration_ms":600000}\n' \
  "$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$f/.local/state/poetic-agents/review-log.jsonl"
# The peers directory's own freshness marker (implementation spec 2.5/#990):
# a real failure in force, with an older last-successful-fetch time carried
# forward, so the payload's own peers.stale/ok/ts/last_ok_ts are exercised end
# to end, not just at the shell-function level test/state-sync.test.sh covers.
printf '{"ok":false,"ts":"%s","last_ok_ts":"%s"}' \
  "$(date -u -d '-10 minutes' +%Y-%m-%dT%H:%M:%SZ)" "$(date -u -d '-90 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$f/.cache/poetic-agents/workspaces/.agent-ops-peers/.last-fetch.json"

run_publish "$f" NODE_NAME=nodeF-self
assert_eq "a fleet publish exits 0" "0" "$?"
fdata="$(data_of "$f")"
node_live() { jq -r --arg n "$1" --arg k "$2" '.fleet.nodes[] | select(.node==$n) | .live[$k]' <<<"$fdata"; }

assert_eq "the page names its own node" "nodeF-self" "$(jq -r '.node' <<<"$fdata")"
assert_eq "fleet.nodes carries self and both peers" "3" "$(jq '.fleet.nodes | length' <<<"$fdata")"
assert_eq "self is listed first and marked" "true" "$(jq -r '.fleet.nodes[0].self' <<<"$fdata")"
assert_eq "the peer's role comes from its heartbeat" "active" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peer1") | .role' <<<"$fdata")"
# The self row's role is evidence a peer acts on, not this process's answer
# to "may I spend?": lib/pager-invariants.sh's firing-missed exempts a node
# whose published role is a standby's, so a hand run of this script — which
# has no AGENT_OPS_ROLE in scope, Compose handing it only to the scheduled
# ones — must not claim the node is standing by (agent-ops#1686). It says
# `unknown`, the same word a peer's row carries when its heartbeat has no
# role, and the invariants read that as no evidence either way.
assert_eq "a publisher handed no role publishes unknown, never a standby it made up" "unknown" \
  "$(jq -r '.fleet.nodes[0].role' <<<"$fdata")"
# …and one handed a capitalised, padded role publishes the normalised one,
# since requirement 2.4's guard would cycle on that value. In a home of its
# own: a second publish over the same state is the no-op short-circuit's own
# case (the fingerprint covers the state, not this process's environment),
# and what is being proved here is what the row says, not when it is rebuilt.
role_home="$(new_home nodeRole)"
run_publish "$role_home" NODE_NAME=nodeRole-self AGENT_OPS_ROLE="  Active
"
assert_eq "a declared role is published normalised, as requirement 2.4 reads it" "active" \
  "$(jq -r '.fleet.nodes[0].role' <<<"$(data_of "$role_home")")"
assert_eq "a fresh heartbeat is not stale" "false" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peer1") | .stale' <<<"$fdata")"
assert_eq "the peer's cycle merges into the fleet list" "1" \
  "$(jq '[.cycles[] | select(.node=="peer1")] | length' <<<"$fdata")"
assert_eq "and renders with its transcript's cost, from the peer's own directory" "0.25" \
  "$(jq -r '.cycles[] | select(.node=="peer1") | .stages.coordinator.cost_usd' <<<"$fdata")"
assert_eq "spend roll-ups are fleet-wide (one shared account)" "0.75" \
  "$(jq -r '.counts.spend_today_usd' <<<"$fdata")"
assert_eq "the cached fleet limit flag is surfaced" "2031-01-01T00:00:00Z" \
  "$(jq -r '.fleet.flags.limit.resume_at' <<<"$fdata")"
# …and folded into `status.limits` (issue #2135), which is the array the Site
# renders banners from — `fleet.flags.limit` itself is never rendered
# directly. This home's flag is deliberately the pre-#2133 shape with no
# `provider` field at all, so it is the union's *wildcard* case: such a record
# governs every provider by requirement 2.1's "a record without one applies to
# every provider" rule, so it must stay the empty string — which the Site
# renders "every provider", as `lib/monitor-digest.sh` names the same bucket —
# rather than being folded onto `anthropic`. Folding it would tell an operator
# one provider was frozen and imply every other was healthy, while in fact the
# whole fleet was down: the mirror of the disagreement requirement 34a exists
# to prevent.
assert_eq "the flag's own record is one status.limits entry" "1" \
  "$(jq '.status.limits | length' <<<"$fdata")"
assert_eq "  ... a provider-less (wildcard) record stays the empty provider, never anthropic's" "" \
  "$(jq -r '.status.limits[0].provider' <<<"$fdata")"
assert_eq "  ... carrying the flag's own resume_at" "2031-01-01T00:00:00Z" \
  "$(jq -r '.status.limits[0].resume_at' <<<"$fdata")"
# The superseded `needs_human: true` inverts to reset_known: false, through
# the same `limit_reset_known` the stand-down check reads it with — the
# estimate-versus-deadline distinction the banner's wording turns on.
assert_eq "  ... with needs_human inverted into reset_known" "false" \
  "$(jq -r '.status.limits[0].reset_known' <<<"$fdata")"
assert_eq "  ... and the writing node as its actor" "peer1" \
  "$(jq -r '.status.limits[0].actor' <<<"$fdata")"
assert_eq "claims default to empty without a GitHub tick" "[]" \
  "$(jq -c '.fleet.claims' <<<"$fdata")"
assert_eq "the peers directory's own freshness marker surfaces as fleet.peers.ok" "false" \
  "$(jq -r '.fleet.peers.ok' <<<"$fdata")"
assert_eq "  ... reading stale (fleet_peers_stale) when ok:false" "true" \
  "$(jq -r '.fleet.peers.stale' <<<"$fdata")"
assert_eq "  ... and carrying last_ok_ts through" "1" \
  "$([[ "$(jq -r '.fleet.peers.last_ok_ts' <<<"$fdata")" != "null" ]] && echo 1 || echo 0)"
raw_fleet="$(cat "$f/.local/state/poetic-agents/dashboard/data.js")"
assert_lacks "a peer's token is redacted like our own" "ghp_9876543210abcdefXYZ9876" "$raw_fleet"
assert_lacks "a peer's home path is redacted like our own" "/home/peeruser" "$raw_fleet"

# --- What each node is doing (DASHBOARD-SPEC "the live state is per node") -------
# The header's old single live readout is now one per node, so every node needs
# its own answer — and a peer's has to come from its published log, since a peer
# publishes no lock.
assert_eq "a peer mid-cycle is reported running" "true" "$(node_live peer1 running)"
assert_eq "from its own cycle, not the fleet's newest" "${today_day}T040000Z-peer1-77" \
  "$(node_live peer1 cycle)"
assert_eq "its live stage is the stage-start with no stage-end" "implementer" \
  "$(node_live peer1 stage)"
# The clock the page holds that stage against its own timeout: the *live*
# stage's start, not the cycle's and not the finished coordinator's. Getting
# this wrong in either direction defeats the rule — the cycle's start would
# flag a healthy stage that followed a long one, and a finished stage's would
# never flag anything.
assert_eq "and it is dated by that stage-start, not by the cycle's" "2026-01-01T04:00:04Z" \
  "$(node_live peer1 stage_since)"
assert_eq "its work carries the item the Co-Ordinator selected" "TD26071401" \
  "$(node_live peer1 item)"
assert_eq "and the source, so the card can tag it like the cycles column" "tech-debt" \
  "$(node_live peer1 source)"
assert_eq "and the repo it is working in" "Poetic-Poems/poetic" "$(node_live peer1 repo)"
assert_eq "a peer whose cycle ended is idle" "false" "$(node_live peer2 running)"
assert_eq "and reports when it ended" "2026-01-01T03:40:00Z" "$(node_live peer2 ended_at)"
assert_eq "each node answers for itself, not for the fleet" "issue-9" "$(node_live peer2 item)"

assert_eq "a live lock makes this node running" "true" "$(jq -r '.status.running' <<<"$fdata")"
assert_eq "and its row says so too" "true" "$(node_live nodeF-self running)"
assert_eq "our own row is the lock's cycle, not the newest cycle-start" "$self_cid" \
  "$(node_live nodeF-self cycle)"
assert_eq "so a skipped tick cannot masquerade as what we are doing" "implementer" \
  "$(node_live nodeF-self stage)"
assert_eq "our own row is dated by its live stage too" "2026-01-01T05:00:04Z" \
  "$(node_live nodeF-self stage_since)"
assert_eq "and the lock's own reading of it agrees" "2026-01-01T05:00:04Z" \
  "$(jq -r '.status.current.stage_since' <<<"$fdata")"
# The cap the page measures a live stage against has to reach it, or the rule
# is inert however good the timestamps are. Since requirement 4f every stage
# has its own, announced on its `stage-start`, so what must arrive is that
# number on the live row — and, for a row whose event predates the
# announcement, the fleet-wide fallback beside it.
assert_eq "the live row carries the cap its stage was actually given" "true" \
  "$(jq -r '(.status.current | has("stage_backstop_min"))' <<<"$fdata")"
assert_eq "a peer row carries it too, which is the only clock its card has" "true" \
  "$(jq -r '[.fleet.nodes[] | select(.live != null) | (.live | has("stage_backstop_min"))] | all' <<<"$fdata")"
assert_eq "and the fleet-wide fallback per actor reaches the page" "object" \
  "$(jq -r '.config.stage_backstops | type' <<<"$fdata")"
# The review pipeline logs its own `review-stage-end` to review-log.jsonl,
# never log.jsonl (issue #1586) — this is what proves the stage-budget fold
# actually reads that stream too, not just $ALL_EVENTS.
assert_eq "a review-stage-end reaches config.stage_backstops as project-reviewer" "true" \
  "$(jq -r '(.config.stage_backstops["project-reviewer"] // 0) > 0' <<<"$fdata")"
# `lock_stale_after` is no longer a configured constant but a derivation over
# the backstops in force; the page still reads it under that name, so it has
# to arrive as a number whether or not the configuration mentions it.
assert_eq "the derived lock threshold reaches the page" "true" \
  "$(jq -r '(.config.lock_stale_after // 0) > 0' <<<"$fdata")"
assert_eq "and the work is the one the lock's cycle selected" "TD26072004" \
  "$(node_live nodeF-self item)"
# peer2's, not nodeF-self's own newer `-skipped` tick: a no-op tick holds no
# detail slot (#271), so it cannot be the fleet's last cycle either.
assert_eq "the fleet's newest cycle names the node that ran it" "peer2" \
  "$(jq -r '.status.last_cycle.node' <<<"$fdata")"

# With the lock gone, our own row falls back to the same derivation the peers
# use — and must then report the cycle as over rather than eternally running.
rm -f "$f/.local/state/poetic-agents/lock.json"
run_publish "$f" NODE_NAME=nodeF-self
fdata="$(data_of "$f")"
assert_eq "no lock, no running claim" "false" "$(jq -r '.status.running' <<<"$fdata")"
assert_eq "and the node's own row agrees" "false" "$(node_live nodeF-self running)"
assert_eq "falling back to its newest cycle" "${today_day}T051000Z-nodeF-self-skipped" \
  "$(node_live nodeF-self cycle)"

# `status.last_cycle` is the newest cycle that FINISHED, not the newest that
# started. Both readers want a completed one — the headers date it by
# `ended_at` and the node cards badge it by `outcome` — so a cycle-start with
# no end must not take the slot: it would date the fleet's last activity with a
# null (rendered "—") and label it with the outcome ladder's floor. Here the
# newest cycle in the union is peer1's, which is mid-flight, so the field must
# skip past it — and past the `-skipped` no-op tick, which holds no detail row
# since #271 — to the newest substantive one that logged `cycle-end`.
printf '{"ts":"2026-01-01T06:00:00Z","cycle":"%sT060000Z-peer1-99","node":"peer1","event":"cycle-start"}\n' \
  "$today_day" >> "$peer/log.jsonl"
run_publish "$f" NODE_NAME=nodeF-self
fdata="$(data_of "$f")"
assert_eq "the newest cycle overall is the unfinished one" "${today_day}T060000Z-peer1-99" \
  "$(jq -r '.cycles[0].id' <<<"$fdata")"
assert_eq "but last_cycle skips it for the newest substantive one that ended" \
  "${today_day}T033000Z-peer2-88" "$(jq -r '.status.last_cycle.id' <<<"$fdata")"
assert_eq "so the field it is dated by is never null" "2026-01-01T03:40:00Z" \
  "$(jq -r '.status.last_cycle.ended_at' <<<"$fdata")"
assert_eq "and the outcome is a real verdict, not the ladder's floor" "selected" \
  "$(jq -r '.status.last_cycle.outcome' <<<"$fdata")"
assert_eq "while the skipped tick itself is counted, not listed (#271)" "1" \
  "$(jq -r '.noop_ticks.skipped' <<<"$fdata")"

# A node that has never run a cycle has no live state at all — null, not a
# fabricated idle record. (`live` is absent from the page's reading of it.)
g="$(new_home nodeG)"
run_publish "$g" NODE_NAME=nodeG-self
assert_eq "a node with no history reports no live state" "null" \
  "$(jq -r '.fleet.nodes[0].live' <<<"$(data_of "$g")")"

# --- Publication freshness: self obeys the same rule a peer does (agent-ops#602) --
# Self's row used to be built from `date` and a hardcoded `false`; both read
# fresh for four days on 2026-08-08 while state-sync push silently failed.
# Now self's `heartbeat_ts`/`heartbeat_age_s`/`stale` come from
# `.state-sync-published.json` (state-sync.sh's own read-back of the shared
# state), through the identical `fleet_publication_status` a peer's row uses —
# this repo's own config.json carries a real `state_repo`, so every publish
# below is judged against the shared state, not the single-node exemption.
i="$(new_home nodeI)"
i_state="$i/.local/state/poetic-agents"

# No publication ever confirmed yet (the bootstrap case: a fetch has never
# read this node's own branch back) — "unknown", not a green "fresh".
run_publish "$i" NODE_NAME=nodeI-self
idata="$(data_of "$i")"
assert_eq "with no publication cache at all, self reads stale (unknown, not fresh)" "true" \
  "$(jq -r '.fleet.nodes[0].stale' <<<"$idata")"
assert_eq "…and carries no timestamp to have been unknown about" "null" \
  "$(jq -r '.fleet.nodes[0].heartbeat_ts' <<<"$idata")"
assert_eq "…nor an age" "null" \
  "$(jq -r '.fleet.nodes[0].heartbeat_age_s' <<<"$idata")"

# A publication confirmed minutes ago is fresh — the genuinely idle case
# (acceptance criterion 3, agent-ops#602): no cycle has ever run on this node
# (new_home starts empty), yet a current publication keeps it healthy.
printf '{"ts":"%s"}' "$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$i_state/.state-sync-published.json"
run_publish "$i" NODE_NAME=nodeI-self
idata="$(data_of "$i")"
assert_eq "an idle node with a fresh publication is not stale" "false" \
  "$(jq -r '.fleet.nodes[0].stale' <<<"$idata")"
assert_eq "…with an age in the right ballpark" "true" \
  "$(jq -r '(.fleet.nodes[0].heartbeat_age_s | . >= 250 and . <= 400)' <<<"$idata")"

# A publication confirmed well past node_stale_after_minutes (30 by default)
# is stale — a push that has stopped working (acceptance criterion 4),
# distinguished from the idle-but-fresh case above by age alone.
printf '{"ts":"%s"}' "$(date -u -d '-40 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$i_state/.state-sync-published.json"
run_publish "$i" NODE_NAME=nodeI-self
idata="$(data_of "$i")"
assert_eq "a publication older than the threshold makes the node stale" "true" \
  "$(jq -r '.fleet.nodes[0].stale' <<<"$idata")"

# state_repo unset is single-node operation (requirement 2.5): the check is
# wholly inert and self stays definitionally fresh, whatever the cache says —
# there is no shared state to have gone stale against.
i_solo="$tmp_dir/nodeI-solo-app"
mkdir -p "$i_solo"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$i_solo" -xf -
jq '.state_repo = ""' "$SCRIPT_DIR/config.json" > "$i_solo/config.json"
env HOME="$i" NODE_NAME=nodeI-self "$i_solo/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
idata="$(data_of "$i")"
assert_eq "with state_repo unset, self stays fresh regardless of a stale cache" "false" \
  "$(jq -r '.fleet.nodes[0].stale' <<<"$idata")"

# The threshold is genuinely configuration, not a literal — a peer's own
# heartbeat is judged against node_stale_after_minutes exactly as self is.
j="$(new_home nodeJ)"
j_peer="$j/.cache/poetic-agents/workspaces/.agent-ops-peers/peerJ"
mkdir -p "$j_peer"
printf '{"node":"peerJ","role":"active","ts":"%s"}' "$(date -u -d '-90 seconds' +%Y-%m-%dT%H:%M:%SZ)" \
  > "$j_peer/heartbeat.json"
j_app="$tmp_dir/nodeJ-tight-threshold-app"
mkdir -p "$j_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$j_app" -xf -
jq '.node_stale_after_minutes = 1' "$SCRIPT_DIR/config.json" > "$j_app/config.json"
env HOME="$j" NODE_NAME=nodeJ-self "$j_app/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
jdata="$(data_of "$j")"
assert_eq "a 90s-old peer heartbeat reads stale under a configured 1-minute threshold — the default 30-minute one would call it fresh" \
  "true" "$(jq -r '.fleet.nodes[] | select(.node=="peerJ") | .stale' <<<"$jdata")"

# --- Lock-liveness is host-aware (TD-PPagop-26080101) -----------------------------
# The dashboard shares the scheduler's state volume but never its PID
# namespace (deploy/docker/compose.yaml: dashboard and scheduler are separate
# containers), so a bare `kill -0` against `lock.json`'s pid answers a
# question about an *unrelated* process in the dashboard's own namespace, in
# both directions — the same confusion #130 fixed in the watchtower
# pre-update hook and TD-PPagop-26072901 fixed in both cycle scripts'
# `acquire_lock`. `host` names the container that wrote the lock: only when
# it matches ours (or is absent, predating the stamp) can `kill -0` answer for
# it; any other lock is unanswerable from here and must read as not alive,
# never falling back to `kill -0` regardless of what it would say.
h="$(new_home nodeH)"
lock_of_h="$h/.local/state/poetic-agents/lock.json"
write_lock() {  # write_lock FILE PID HOST
  local f="$1" pid="$2" host="$3"
  jq -n --argjson pid "$pid" \
        --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg host "$host" \
        '{pid: $pid, started_at: $started_at, host: $host}' > "$f"
}

# Our own container's lock: a pid is answerable by `kill -0` exactly here.
write_lock "$lock_of_h" "$$" "containerA"
run_publish "$h" NODE_NAME=nodeH-self HOSTNAME=containerA
assert_eq "our own container's live pid is read as running" "true" \
  "$(jq -r '.status.running' <<<"$(data_of "$h")")"

write_lock "$lock_of_h" "$(dead_pid)" "containerA"
run_publish "$h" NODE_NAME=nodeH-self HOSTNAME=containerA
assert_eq "and a dead one in our own container is not" "false" \
  "$(jq -r '.status.running' <<<"$(data_of "$h")")"

# The regression itself: a lock written by another container, naming a pid
# that happens to be alive in *this* namespace too ($$, this test process).
# A bare `kill -0` would say "running" — coincidence, not evidence, since the
# pid is meaningless outside the namespace that minted it — and that false
# positive is exactly what the host check must prevent.
write_lock "$lock_of_h" "$$" "containerB"
run_publish "$h" NODE_NAME=nodeH-self HOSTNAME=containerA
assert_eq "a foreign lock is not running, however alive its pid looks here" "false" \
  "$(jq -r '.status.running' <<<"$(data_of "$h")")"

# The reverse hazard (pid 55423 on 2026-07-28): a foreign lock whose pid
# reads as dead here must not be trusted either — the writer's namespace is
# simply unanswerable from this one, in both directions.
write_lock "$lock_of_h" "$(dead_pid)" "containerB"
run_publish "$h" NODE_NAME=nodeH-self HOSTNAME=containerA
assert_eq "and a foreign lock with a locally-dead pid reads the same way" "false" \
  "$(jq -r '.status.running' <<<"$(data_of "$h")")"

# An unstamped lock (written before `host` existed) cannot name a foreign
# container, so it falls back to `kill -0` like our own.
jq -n --argjson pid "$$" --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{pid: $pid, started_at: $started_at}' > "$lock_of_h"
run_publish "$h" NODE_NAME=nodeH-self HOSTNAME=containerA
assert_eq "an unstamped lock's live pid still reads as running" "true" \
  "$(jq -r '.status.running' <<<"$(data_of "$h")")"
rm -f "$lock_of_h"

# --- Cost by actor, and the review pipeline's share of it ------------------------
# Which agent the money went on is the cut an operator can act on — the model
# and the day are not things anyone chooses. It is derived from the transcript's
# own filename, which is also why the repository review had to join the scan
# to make it: its records live in `reviews/`, so while that directory went
# unread the Project Reviewer was both the most expensive actor per run and the
# only one invisible, and every total on the page was quietly partial.
k="$(new_home nodeK)"
make_stage "$k" "${today_day}T060000Z-21" coordinator 0.25 model-a
make_stage "$k" "${today_day}T060000Z-21" implementer 2.00 model-b
make_stage "$k" "${today_day}T060000Z-21" reviewer    0.75 model-b
make_stage "$k" "${today_day}T070000Z-22" enabler     0.50 model-a
make_review "$k" "${today_day}T080000Z-nodeK-31" Poetic-Poems/poetic 4.00 model-b
run_publish "$k"
kdata="$(data_of "$k")"
# `+ 0` is not decoration: jq 1.7 round-trips a number it never operates on as
# the literal it read, so a single-transcript group prints "2.00" where 1.6
# prints "2" — and the suite runs under both (the laptop's jq and the image's).
# Forcing the arithmetic canonicalises it, so the assertion compares values
# rather than the two jqs' formatting.
actor_usd() { jq -r --arg a "$1" '.counts.by_actor[] | select(.actor==$a) | .usd + 0' <<<"$kdata"; }

assert_eq "each stage's cost is attributed to its own actor" "2" "$(actor_usd implementer)"
assert_eq "including the Enabler, which no cycle total counts" "0.5" "$(actor_usd enabler)"
# The one attribution that is not the filename verbatim: a review's transcript
# is `reviewer-<repo>.out`, and reading it as a second Reviewer would merge two
# different agents on two different schedules into one bar.
assert_eq "a review is the Project Reviewer, not a second Reviewer" "4" "$(actor_usd project-reviewer)"
assert_eq "and the cycle Reviewer keeps its own figure" "0.75" "$(actor_usd reviewer)"
assert_eq "the actors sum to the total, so the chart accounts for every dollar" \
  "7.5" "$(jq -r '.counts.spend_total_usd + 0' <<<"$kdata")"
assert_eq "and the review's spend reaches the by-model roll-up too" "6.75" \
  "$(jq -r '.counts.by_model[] | select(.model=="model-b") | .usd + 0' <<<"$kdata")"
assert_eq "the chart is ordered by spend, largest first" "true" \
  "$(jq -r '[.counts.by_actor[].usd] | . == (sort | reverse)' <<<"$kdata")"

# --- What each node is running ---------------------------------------------------
# A peer publishes no container, so its version is knowable only because its
# heartbeat carries one. A peer that predates that (or a node whose image has no
# stamp and no checkout) must read as *unknown* rather than inherit ours — the
# fleet's "behind" marker compares these, and a wrong answer here would either
# invent a skew or hide one.
vh="$(new_home nodeV)"
vpeer="$vh/.cache/poetic-agents/workspaces/.agent-ops-peers/peerV"
vold="$vh/.cache/poetic-agents/workspaces/.agent-ops-peers/peerOld"
mkdir -p "$vpeer" "$vold"
printf '{"node":"peerV","role":"active","ts":"%s","last_cycle":"","version":{"pr":88,"commit":"aa53d62f1b0c4e9a7d2839fbc5104e6a8d7b3f21","short":"aa53d62","built_at":"2026-07-26T11:21:00Z","repo":"Pullwright/agent-ops","source":"image","dirty":false},"compose":{"status":"drifted","diff_lines":3},"image":{"status":"behind","registry_commit":"bb64d73a2c1d","registry_created_at":"2026-07-26T12:00:00Z","checked_at":"2026-07-26T12:05:00Z"},"stage_health":{"computed_at":"2026-07-26T12:00:00Z","threshold":3,"idle_after_hours":48,"stages":{"coordinator":{"verdict":"failing","consecutive_failures":4,"last_success":null,"last_detail":"coordinator exited 1"}}},"review_stage_health":{"computed_at":"2026-07-26T12:00:00Z","threshold":3,"idle_after_hours":48,"stages":{"project-reviewer":{"verdict":"failing","consecutive_failures":5,"last_success":null,"last_detail":"reviewer exited 1"}}},"mirror":{"status":"rebuilt","count":3,"last_rebuilt_at":"2026-07-26T10:00:00Z"},"updater":{"status":"stuck","at":"2026-07-26T11:30:00Z","seconds":1800}}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$vpeer/heartbeat.json"
printf '{"node":"peerOld","role":"standby","ts":"%s","last_cycle":""}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$vold/heartbeat.json"
run_publish "$vh" NODE_NAME=nodeV-self
vdata="$(data_of "$vh")"
node_version() { jq -r --arg n "$1" --arg k "$2" '.fleet.nodes[] | select(.node==$n) | .version[$k]' <<<"$vdata"; }

assert_eq "a peer's version comes from its heartbeat" "88" "$(node_version peerV pr)"
assert_eq "with the commit that was built" "aa53d62" "$(node_version peerV short)"
assert_eq "a peer that publishes none reports none, not ours" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .version' <<<"$vdata")"
assert_eq "and this node answers for itself" "1" \
  "$(jq '[.fleet.nodes[] | select(.self) | has("version")] | length' <<<"$vdata")"

# The compose-drift verdict rides the same rules (#131): only the node itself
# can read its own host's compose.yaml, so a peer's verdict comes from its
# heartbeat or not at all, and this node computes its own.
assert_eq "a peer's compose verdict comes from its heartbeat" "drifted" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .compose.status' <<<"$vdata")"
assert_eq "a peer that publishes none reads null, never a locally computed one" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .compose' <<<"$vdata")"
assert_eq "and this node answers for its own compose file too" "[true]" \
  "$(jq -c '[.fleet.nodes[] | select(.self) | has("compose")]' <<<"$vdata")"

# The image-drift verdict (#155) rides the same rules once more: only the
# node itself can query the registry on its own behalf, so a peer's verdict
# comes from its heartbeat or not at all. This node's own verdict is asserted
# only to exist (has), not for its content — lib/image-drift.sh's own suite
# covers what the verdict says, and this suite runs from a plain checkout
# (agent_ops_version's source is "checkout" here, not "image"), for which the
# verdict is null by lib/image-drift.sh's own rule.
assert_eq "a peer's image verdict comes from its heartbeat" "behind" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .image.status' <<<"$vdata")"
assert_eq "with the registry commit it named" "bb64d73a2c1d" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .image.registry_commit' <<<"$vdata")"
assert_eq "a peer that publishes none reads null, never a locally computed one" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .image' <<<"$vdata")"
assert_eq "and this node answers for its own image too" "[true]" \
  "$(jq -c '[.fleet.nodes[] | select(.self) | has("image")]' <<<"$vdata")"

# The per-stage health verdict (lib/stage-health.sh, agent-ops#662) rides the
# same rules once more: only the node that computed it — over its own
# log.jsonl, at its own cycle's cleanup — can answer for it, so a peer's
# verdict comes from its heartbeat or not at all, and this node answers for
# itself from its own .stage-health.json (null here: this suite runs a
# publish with no cycle having completed, so no such file exists yet).
assert_eq "a peer's stage-health verdict comes from its heartbeat" "failing" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .stage_health.stages.coordinator.verdict' <<<"$vdata")"
assert_eq "with its consecutive-failure count intact" "4" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .stage_health.stages.coordinator.consecutive_failures' <<<"$vdata")"
assert_eq "a peer that publishes none reads null, never a locally computed one" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .stage_health' <<<"$vdata")"
assert_eq "and this node answers for its own stage-health too" "[true]" \
  "$(jq -c '[.fleet.nodes[] | select(.self) | has("stage_health")]' <<<"$vdata")"

# The review pipeline's own symmetric verdict (agent-ops#996) rides the same
# rules once more, as a field of its own alongside stage_health rather than
# merged into it: only the node that computed it — over its own
# review-log.jsonl, at review-cycle.sh's own cleanup — can answer for it.
assert_eq "a peer's review-stage-health verdict comes from its heartbeat" "failing" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .review_stage_health.stages["project-reviewer"].verdict' <<<"$vdata")"
assert_eq "with its consecutive-failure count intact" "5" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .review_stage_health.stages["project-reviewer"].consecutive_failures' <<<"$vdata")"
assert_eq "a peer that publishes none reads null, never a locally computed one" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .review_stage_health' <<<"$vdata")"
assert_eq "and this node answers for its own review-stage-health too" "[true]" \
  "$(jq -c '[.fleet.nodes[] | select(.self) | has("review_stage_health")]' <<<"$vdata")"
assert_eq "  ... and it stays a separate field, never merged into stage_health" "false" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .stage_health.stages | has("project-reviewer")' <<<"$vdata")"

# The mirror-rebuild verdict (lib/mirror-integrity.sh, agent-ops#604/#997)
# rides the same rules once more: only the node whose state-sync push
# actually discarded and rebuilt its mirror can answer for it, so a peer's
# verdict comes from its heartbeat or not at all, and this node answers for
# itself from its own .mirror-rebuild-state.json (null here: this suite
# never triggers a mirror rebuild, so no such file exists).
assert_eq "a peer's mirror-rebuild verdict comes from its heartbeat" "rebuilt" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .mirror.status' <<<"$vdata")"
assert_eq "carrying its rebuild count" "3" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .mirror.count' <<<"$vdata")"
assert_eq "a peer that publishes none reads null, never a locally computed one" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .mirror' <<<"$vdata")"
assert_eq "and this node answers for its own mirror status too" "[true]" \
  "$(jq -c '[.fleet.nodes[] | select(.self) | has("mirror")]' <<<"$vdata")"

# This node's own record (state-sync.sh's mirror_record_rebuild) is read
# rather than recomputed, on the identical precedent doctor/stage-health
# already set: it holds `{count, last_rebuilt_at}`, and this Publisher must
# reshape it into the same `{status, count, last_rebuilt_at}` a peer's
# heartbeat already carries, so the two can never disagree about what a
# rebuild verdict looks like.
cat > "$vh/.local/state/poetic-agents/.mirror-rebuild-state.json" <<'JSON'
{"count":5,"last_rebuilt_at":"2026-08-01T04:00:00Z"}
JSON
run_publish "$vh" NODE_NAME=nodeV-self
vdata="$(data_of "$vh")"
assert_eq "a written mirror-rebuild-state file reads as status rebuilt" "rebuilt" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .mirror.status' <<<"$vdata")"
assert_eq "carrying its own count" "5" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .mirror.count' <<<"$vdata")"
assert_eq "and its own last_rebuilt_at" "2026-08-01T04:00:00Z" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .mirror.last_rebuilt_at' <<<"$vdata")"

# The updater verdict (lib/updater-health.sh, agent-ops#603) rides the same
# rules once more: only the node that can read its own ledger can answer for
# it, so a peer's verdict comes from its heartbeat or not at all, and this
# node answers for itself from its own updater-ledger/ (null here: this
# suite runs from a plain checkout with no ledger ever written).
assert_eq "a peer's updater verdict comes from its heartbeat" "stuck" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .updater.status' <<<"$vdata")"
assert_eq "carrying when it was allowed" "2026-07-26T11:30:00Z" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerV") | .updater.at' <<<"$vdata")"
assert_eq "a peer that publishes none reads null, never a locally computed one" "null" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerOld") | .updater' <<<"$vdata")"
assert_eq "and this node answers for its own updater status too" "[true]" \
  "$(jq -c '[.fleet.nodes[] | select(.self) | has("updater")]' <<<"$vdata")"

# --- provider_unreachable: a sustained run of Co-Ordinator failures the
#     Script classified `transient` — the API unreachable, not refusing a
#     considered request (issue #1073) — surfaces on the node card instead of
#     as a crash-loop escalation issue. Unlike version/compose/image/updater
#     above, this is not a peer reporting on itself: it is read straight from
#     the fleet-wide union log, the same file `agent-cycle.sh`'s own
#     `crash_loop_verdict` reads, and applied to every node the run names.
puh="$(new_home nodePU)"
pu_peer="$puh/.cache/poetic-agents/workspaces/.agent-ops-peers/peerPU"
mkdir -p "$pu_peer"
printf '{"node":"peerPU","role":"active","ts":"%s","last_cycle":""}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$pu_peer/heartbeat.json"
# config.json's own crash_loop_after is 4 — four identical-detail,
# no-intervening-success Co-Ordinator failures, alternating nodes the way the
# 2026-08-29/30 Ockham outage actually did, every one carrying
# `api_refusal_class: "transient"` the way `handle_stage_failure` now writes
# it for a 5xx (lib/stage-attempt.sh's `stage_api_refusal_class`).
{
  printf '{"ts":"2026-08-29T22:00:00Z","node":"nodePU-self","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
  printf '{"ts":"2026-08-29T22:15:00Z","node":"peerPU","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
  printf '{"ts":"2026-08-29T22:30:00Z","node":"nodePU-self","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
  printf '{"ts":"2026-08-29T22:45:00Z","node":"peerPU","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
} >> "$puh/.local/state/poetic-agents/log.jsonl"
run_publish "$puh" NODE_NAME=nodePU-self
pudata="$(data_of "$puh")"

assert_eq "a sustained transient run reaches this node's own card" "api_error" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .provider_unreachable.detail' <<<"$pudata")"
assert_eq "carrying the run's own count" "4" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .provider_unreachable.count' <<<"$pudata")"
assert_eq "and reaches the peer the same run also named" "api_error" \
  "$(jq -r '.fleet.nodes[] | select(.node=="peerPU") | .provider_unreachable.detail' <<<"$pudata")"

# Below `crash_loop_after` (3 of the 4 failures), no run has fired at all.
puh2="$(new_home nodePU2)"
{
  printf '{"ts":"2026-08-29T22:00:00Z","node":"nodePU2-self","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
  printf '{"ts":"2026-08-29T22:15:00Z","node":"nodePU2-self","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
  printf '{"ts":"2026-08-29T22:30:00Z","node":"nodePU2-self","event":"attempt-failed","stage":"coordinator","detail":"api_error","api_refusal_class":"transient"}\n'
} >> "$puh2/.local/state/poetic-agents/log.jsonl"
run_publish "$puh2" NODE_NAME=nodePU2-self
assert_eq "short of the threshold, no card is badged" "null" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .provider_unreachable' <<<"$(data_of "$puh2")")"

# A run classified `refused` (the deterministic class requirement 2.7's
# escalation was built for) never sets this field: that class still escalates
# through the ordinary crash-loop issue, not the node card.
puh3="$(new_home nodePU3)"
{
  printf '{"ts":"2026-08-21T10:00:00Z","node":"nodePU3-self","event":"attempt-failed","stage":"coordinator","detail":"prompt_too_long","api_refusal_class":"refused"}\n'
  printf '{"ts":"2026-08-21T10:15:00Z","node":"nodePU3-self","event":"attempt-failed","stage":"coordinator","detail":"prompt_too_long","api_refusal_class":"refused"}\n'
  printf '{"ts":"2026-08-21T10:30:00Z","node":"nodePU3-self","event":"attempt-failed","stage":"coordinator","detail":"prompt_too_long","api_refusal_class":"refused"}\n'
  printf '{"ts":"2026-08-21T10:45:00Z","node":"nodePU3-self","event":"attempt-failed","stage":"coordinator","detail":"prompt_too_long","api_refusal_class":"refused"}\n'
} >> "$puh3/.local/state/poetic-agents/log.jsonl"
run_publish "$puh3" NODE_NAME=nodePU3-self
assert_eq "a deterministic (refused) run never badges the node card" "null" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .provider_unreachable' <<<"$(data_of "$puh3")")"

# --- The constraint panel's node time-state account is unchanged by the
#     prefilter (agent-ops#2429). `node_time_state_fold` is handed the review
#     union reduced by `union_prefilter` to its one declared type,
#     `node-state`, and the account it folds — which rides the payload as
#     `constraint.account` — must be the one the whole union gives. The
#     fixture is this node's own three transitions with a `cycle-start`, a
#     `merge-observed` and a record of another type carrying
#     `"event":"node-state"` in a nested object (the one shape that passes
#     the byte-level prefilter) between them; the expected account is the
#     fold over the same log, unreduced.
nsh="$(new_home nodeNS)"
ns_log="$nsh/.local/state/poetic-agents/log.jsonl"
{
  printf '{"ts":"2026-08-01T00:00:00Z","node":"nodeNS-self","cycle":"c1","event":"cycle-start"}\n'
  printf '{"ts":"2026-08-01T00:00:01Z","node":"nodeNS-self","cycle":"c1","event":"node-state","state":"overhead","prev_state":"down","cause":null}\n'
  printf '{"ts":"2026-08-01T00:05:00Z","node":"nodeNS-self","cycle":"c1","event":"merge-observed","repo":"o/r","item":"1"}\n'
  printf '{"ts":"2026-08-01T00:10:01Z","node":"nodeNS-self","cycle":"c1","event":"node-state","state":"producing","prev_state":"overhead","cause":null}\n'
  printf '{"ts":"2026-08-01T00:15:00Z","node":"nodeNS-self","cycle":"c1","event":"log-repaired","nested":{"event":"node-state","state":"down"}}\n'
  printf '{"ts":"2026-08-01T00:20:01Z","node":"nodeNS-self","cycle":"c1","event":"node-state","state":"idle-with-demand","prev_state":"producing","cause":"awaiting-tick"}\n'
  printf '{"ts":"2026-08-01T00:20:02Z","node":"nodeNS-self","cycle":"c1","event":"cycle-end","exit_code":0}\n'
} >> "$ns_log"
run_publish "$nsh" NODE_NAME=nodeNS-self
ns_account="$(jq -cS '.constraint.account' <<<"$(data_of "$nsh")")"
assert_eq "the constraint panel's node time-state account is the whole union's own fold" \
  "$(node_time_state_fold "$ns_log" | jq -cS '.')" "$ns_account"
assert_eq "  ... this node's two accounted stretches, over the window its node-state events span" \
  "600 600 1200 true" \
  "$(jq -r '"\(.totals.overhead) \(.totals.producing) \(.window.seconds) \(.balanced)"' <<<"$ns_account")"

# --- The pull-request index ------------------------------------------------------
# Every `#number` on the page resolves to a record here. Two properties are what
# make that affordable at the heartbeat's cadence, and neither leaves a trace
# when it breaks — a re-fetched entry renders exactly like a cached one, so the
# only symptom of losing either is an API bill and a publish that overruns its
# window. Driven through DASHBOARD_GH_CMD, so asserting on a GitHub tick costs
# no network call.
x="$(new_home nodeX)"
gh_calls="$tmp_dir/gh-calls"
gh_stub="$tmp_dir/stub-gh.sh"
cat > "$gh_stub" <<'STUB'
#!/usr/bin/env bash
# Stands in for `gh`: records the call, then answers the Publisher's queries.
printf '%s\n' "$*" >> "$GH_CALL_LOG"
# `api <path> [--jq <prog>]`. The register answers below hand back the payload
# shape GitHub really returns and let jq apply the filter, so what is under
# test is the Publisher's own selector and not a rehearsal of it here.
gh_jq() { if [[ "$3" == "--jq" ]]; then jq -r "$4"; else cat; fi; }
case "$1 $2" in
  "pr list")   printf '[]' ;;
  "issue list") printf '[]' ;;
  "run list")  printf '[]' ;;
  "pr view")
    # `pr view <n> -R <slug> --json …`; every fixture PR is merged, so the
    # Publisher must never ask for one of them twice.
    printf '{"number":%s,"title":"a merged change","url":"https://github.com/%s/pull/%s","state":"MERGED","isDraft":false,"createdAt":"2026-07-20T00:00:00Z","mergedAt":"2026-07-21T00:00:00Z","closedAt":"2026-07-21T00:00:00Z","mergeCommit":{"oid":"1234567890abcdef"},"author":{"login":"someone"},"labels":[{"name":"autonomous-agent"}],"reviewDecision":"APPROVED","baseRefName":"main"}' \
      "$3" "$5" "$3" ;;
  "api --paginate")
    # gather-findings.sh's own shape: `api --paginate <path>`, no `--jq` — the
    # path is $3 here, not $2. A healthy fleet with neither alert type open
    # answers both with an ordinary empty list (TD-PPagop-26080201's failing
    # cases, below, are what exercise the other side of this).
    case "$3" in
      "repos/"*"/dependabot/alerts"*)     printf '[]' ;;
      "repos/"*"/code-scanning/alerts"*)  printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      # An ordinary, healthy answer: no open issues. TD-PPagop-26080201's own
      # cases below are what exercise a failed listing.
      "repos/"*"/issues?"*) printf '[]' ;;
      # One repo has open tech-debt issues; the others' label search comes back
      # empty, an ordinary `answered` zero rather than a failure — a stub that
      # only ever printed nothing here would make every repo with no debt look
      # exactly like a failed read.
      "search/issues?q=repo:Pullwright/agent-ops+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":2,"items":[
          {"number":101,"title":"An open thing","html_url":"https://github.com/Pullwright/agent-ops/issues/101"},
          {"number":102,"title":"Another open thing","html_url":"https://github.com/Pullwright/agent-ops/issues/102"}
        ]}' | gh_jq "$@" ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":0,"items":[]}' | gh_jq "$@" ;;
      *)
        # `api repos/<slug> --jq .default_branch`: the lookup's own filter
        # program is $4, not $3 (`--jq` itself) — matching $3 here would never
        # fire, silently defaulting every repo to the `${db:-main}` fallback
        # rather than actually exercising this answer.
        case "$4" in
          *default_branch*) printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$gh_stub"

# Three cycles whose PRs are recorded the way the pipeline records them (a log
# event carrying pr_url), and a peer running a fourth. The peer's is the case
# the open-PR query can never cover: the version a container runs is a merged
# pull request by construction.
xlog="$x/.local/state/poetic-agents/log.jsonl"
: > "$xlog"
for n in 201 202 203; do
  cid="${today_day}T0${n:2:1}0000Z-nodeX-$n"
  make_stage "$x" "$cid" coordinator 0.1 model-a
  printf '{"ts":"2026-07-26T0%s:00:00Z","cycle":"%s","node":"nodeX-self","event":"pr-raised","repo":"Poetic-Poems/poetic","pr_url":"https://github.com/Poetic-Poems/poetic/pull/%s"}\n' \
    "${n:2:1}" "$cid" "$n" >> "$xlog"
done
xpeer="$x/.cache/poetic-agents/workspaces/.agent-ops-peers/peerX"
mkdir -p "$xpeer"
printf '{"node":"peerX","role":"active","ts":"%s","last_cycle":"","version":{"pr":88,"commit":"aa53d62f1b0c4e9a7d2839fbc5104e6a8d7b3f21","short":"aa53d62","built_at":"2026-07-26T11:21:00Z","repo":"Pullwright/agent-ops","source":"image","dirty":false}}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$xpeer/heartbeat.json"

run_gh_publish() {  # a full (stubbed) GitHub tick
  env HOME="$x" NODE_NAME=nodeX-self GH_CALL_LOG="$gh_calls" \
      DASHBOARD_GH_CMD="$gh_stub" "$PUBLISH" >/dev/null 2>&1
}

: > "$gh_calls"
run_gh_publish
assert_eq "a GitHub publish exits 0 against the stub" "0" "$?"
xdata="$(data_of "$x")"
assert_eq "a cycle's pull request is indexed" "a merged change" \
  "$(jq -r '.github.pr_index["Poetic-Poems/poetic#201"].title' <<<"$xdata")"
assert_eq "with the merge commit, abbreviated for reading" "1234567" \
  "$(jq -r '.github.pr_index["Poetic-Poems/poetic#201"].merge_commit' <<<"$xdata")"
assert_eq "and its labels, for the card" "autonomous-agent" \
  "$(jq -r '.github.pr_index["Poetic-Poems/poetic#201"].labels[0]' <<<"$xdata")"
assert_eq "the version a node runs is indexed too, though no open-PR query names it" \
  "MERGED" "$(jq -r '.github.pr_index["Pullwright/agent-ops#88"].state' <<<"$xdata")"
# Asserted by membership, not by count: this node's own version contributes a
# reference too (whatever pull request the checkout under test last merged), and
# a count would then be a test of this repository's git history.
assert_eq "every reference on the page resolves" "true" \
  "$(jq -r '.github.pr_index
            | has("Poetic-Poems/poetic#201") and has("Poetic-Poems/poetic#202")
              and has("Poetic-Poems/poetic#203") and has("Pullwright/agent-ops#88")' <<<"$xdata")"
idx_n="$(jq '.github.pr_index | length' <<<"$xdata")"

# The property that keeps this free: a merged pull request never changes, so a
# warm index spends nothing. Without it, every tick re-reads every number on the
# page — invisibly, because the result is identical.
assert_eq "a cold index reads each referenced pull request once, never twice" \
  "$(grep -c '^pr view' "$gh_calls")" "$(grep '^pr view' "$gh_calls" | sort -u | wc -l)"
: > "$gh_calls"
run_gh_publish
assert_eq "and a warm one re-reads none of them" "0" "$(grep -c '^pr view' "$gh_calls")"
assert_eq "while still serving them all" "$idx_n" \
  "$(jq '.github.pr_index | length' <<<"$(data_of "$x")")"

# A `pager-fired` event in this node's own log.jsonl reaches the payload's
# `pager` array, which a GitHub tick reads from the tick's own union snapshot
# plus whatever this node's own log gained during `pager_evaluate`, reduced to
# the pager's own events by `pager_events_extract` (agent-ops#2429) — never
# from a second `fleet_logs`. The event is appended before the tick rather
# than by it: the stub answers `lib/claim.sh`'s `api -X PUT` with exit 1, so
# every invariant's claim fails closed and `pager_evaluate` appends nothing
# here, which leaves the "appended by this very tick" half of that read to
# lib/pager.sh's own test of the extract.
printf '{"ts":"2026-07-26T12:00:00Z","cycle":"publisher-nodeX-self-0","node":"nodeX-self","event":"pager-fired","key":"dashboard-unreadable","first_seen":"2026-07-26T00:00:00Z","evidence":"data.js unreadable","issue_number":null,"issue_url":null,"remedy_class":"owner-only","nodes":["nodeX-self"]}\n' \
  >> "$xlog"
run_gh_publish
assert_eq "a fired invariant in this node's own log reaches the payload's pager array" \
  "dashboard-unreadable" "$(jq -r '.pager[0].key' <<<"$(data_of "$x")")"
assert_eq "  ... carrying its evidence and the node it names" "data.js unreadable nodeX-self" \
  "$(jq -r '.pager[0] | "\(.evidence) \(.nodes[0])"' <<<"$(data_of "$x")")"
assert_eq "  ... and only that one, of the twenty registered keys" "1" \
  "$(jq '.pager | length' <<<"$(data_of "$x")")"

# --- pager_evaluate's own PEERS_STALE/PEERS_LAST_OK_TS wiring (agent-ops#2266/#2549) ---
# fleet_peers_stale_flag/fleet_peers_last_ok_ts are hand-counted onto this
# call's 27th/28th positional arguments; nothing else asserts the count stays
# right under a later parameter insertion, and the failure mode is quiet — the
# pager simply stops skipping on a stale peer view, with no signal
# (agent-ops#2507's own incident). A tar copy of the tree with
# `pager_evaluate`'s own definition overridden by a recorder — appended after
# the real definition in the same sourced file, so it wins, the same trick
# `$le_app`'s `item_lifecycle_fold` override above already uses — is what
# lets the call's own argv be inspected without re-deriving `pager_evaluate`'s
# own behaviour.
pw_app="$tmp_dir/pager-wiring-app"
mkdir -p "$pw_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$pw_app" -xf -
pw_argv="$tmp_dir/pager-wiring-argv"
cat >> "$pw_app/lib/pager.sh" <<OVERRIDE

pager_evaluate() {
  printf '%s\n' "\$@" > "$pw_argv"
  return 0
}
OVERRIDE

pw="$(new_home nodePW)"
pw_peers="$pw/.cache/poetic-agents/workspaces/.agent-ops-peers"
mkdir -p "$pw_peers"
printf '{"ok":false,"ts":"2026-07-26T11:00:00Z","last_ok_ts":"2026-07-26T09:30:00Z"}\n' \
  > "$pw_peers/.last-fetch.json"
pw_calls="$tmp_dir/pager-wiring-gh-calls"
: > "$pw_calls"
env HOME="$pw" NODE_NAME=nodePW-self GH_CALL_LOG="$pw_calls" DASHBOARD_GH_CMD="$gh_stub" \
  "$pw_app/scripts/publish-dashboard.sh" >/dev/null 2>&1
assert_eq "pager_evaluate's PEERS_STALE/PEERS_LAST_OK_TS land at positions 27/28" \
  "true 2026-07-26T09:30:00Z" \
  "$(sed -n '27p;28p' "$pw_argv" | paste -sd' ' -)"
# VOID_RETIREMENT_STALL_HOURS (agent-ops#3047) is appended after those two,
# and `_pager_evaluate_one` reads it as its own `${30:-}` — one past these,
# since `pager_evaluate` prepends the key to `"$@"`. Pinned here for the same
# reason the two above are, and with the same quiet failure mode: an
# off-by-one leaves the threshold empty, which every PAGER_EVAL_* reader
# treats as "nothing configured — never fire", so `void-retirement-stalled`
# would simply never fire again and nothing would say so.
assert_eq "…and VOID_RETIREMENT_STALL_HOURS lands at position 29, the config's own default" \
  "48" "$(sed -n '29p' "$pw_argv")"
assert_eq "…with nothing after it, so _pager_evaluate_one's own \${30} is that same value" \
  "29" "$(wc -l < "$pw_argv" | tr -d ' ')"

# `pager-eval-frozen` is driven directly rather than through `PAGER_KEYS`
# (lib/pager.sh's own `PAGER_DIRECT_KEYS`), so it is never one of the
# "twenty registered keys" the assertion above counts. Without walking
# `pager_direct_keys` too, a fired `pager-eval-frozen` never reaches this
# payload's `pager` array at all, for the whole duration of the freeze
# incident it exists to surface (agent-ops#2918, caught in review on #2924).
#
# A separate, fresh home is what this needs: `pager_evaluate`'s own
# peer-view-stale early return (the branch the frozen key is actually fired
# from) is also the branch that never closes a `fired` key again — that is
# its ordinary, non-skipped path's own job (`_pager_evaluate_frozen_guard`'s
# header) — so a home whose peers marker is stale is what keeps both keys
# seeded below `fired` through the tick. `$x` above has no peers marker at
# all, so it takes that ordinary path instead, which is precisely what
# closes `pager-eval-frozen` there before this payload is ever built.
fz="$(new_home nodeFZ)"
fz_peers="$fz/.cache/poetic-agents/workspaces/.agent-ops-peers"
mkdir -p "$fz_peers"
printf '{"ok":false,"ts":"2026-07-26T11:00:00Z","last_ok_ts":"2026-07-26T09:30:00Z"}\n' \
  > "$fz_peers/.last-fetch.json"
fzlog="$fz/.local/state/poetic-agents/log.jsonl"
: > "$fzlog"
printf '{"ts":"2026-07-26T12:00:00Z","cycle":"publisher-nodeFZ-self-0","node":"nodeFZ-self","event":"pager-fired","key":"dashboard-unreadable","first_seen":"2026-07-26T00:00:00Z","evidence":"data.js unreadable","issue_number":null,"issue_url":null,"remedy_class":"owner-only","nodes":["nodeFZ-self"]}\n' \
  >> "$fzlog"
printf '{"ts":"2026-07-26T12:05:00Z","cycle":"publisher-nodeFZ-self-0","node":"nodeFZ-self","event":"pager-fired","key":"pager-eval-frozen","first_seen":"2026-07-26T00:00:00Z","evidence":"the peers view has not advanced in 90m","issue_number":null,"issue_url":null,"remedy_class":"owner-only","nodes":[]}\n' \
  >> "$fzlog"
fz_calls="$tmp_dir/pager-frozen-gh-calls"
: > "$fz_calls"
env HOME="$fz" NODE_NAME=nodeFZ-self GH_CALL_LOG="$fz_calls" DASHBOARD_GH_CMD="$gh_stub" \
  "$PUBLISH" >/dev/null 2>&1
fzdata="$(data_of "$fz")"
assert_eq "a fired pager-eval-frozen reaches the payload's pager array too, though it is never a registered key" \
  "true" "$(jq '[.pager[].key] | index("pager-eval-frozen") != null' <<<"$fzdata")"
assert_eq "  ... alongside the registered key already firing" "2" \
  "$(jq '.pager | length' <<<"$fzdata")"
assert_eq "  ... carrying its own evidence and first_seen, not just its key" \
  "the peers view has not advanced in 90m 2026-07-26T00:00:00Z" \
  "$(jq -r '.pager[] | select(.key == "pager-eval-frozen") | "\(.evidence) \(.first_seen)"' <<<"$fzdata")"

# A --no-github tick carries the index forward like every other GitHub-sourced
# panel; blanking it would empty every hover card on the page between fetches.
run_publish "$x" NODE_NAME=nodeX-self
assert_eq "a local-only tick carries the index forward" "$idx_n" \
  "$(jq '.github.pr_index | length' <<<"$(data_of "$x")")"

# And the cold-start bound: forty references at up to GH_TIMEOUT each would not
# fit in the heartbeat's window, so a tick fills a few and the rest wait.
y="$(new_home nodeY)"
ylog="$y/.local/state/poetic-agents/log.jsonl"
: > "$ylog"
i=0
while (( i < 12 )); do
  cid="${today_day}T09$(printf '%04d' "$i")Z-nodeY-$i"
  make_stage "$y" "$cid" coordinator 0.1 model-a
  printf '{"ts":"2026-07-26T09:00:00Z","cycle":"%s","node":"nodeY-self","event":"pr-raised","repo":"Poetic-Poems/poetic","pr_url":"https://github.com/Poetic-Poems/poetic/pull/3%02d"}\n' \
    "$cid" "$i" >> "$ylog"
  i=$(( i + 1 ))
done
: > "$gh_calls"
env HOME="$y" NODE_NAME=nodeY-self GH_CALL_LOG="$gh_calls" \
    DASHBOARD_GH_CMD="$gh_stub" "$PUBLISH" >/dev/null 2>&1
y_views="$(grep -c '^pr view' "$gh_calls")"
assert_eq "a cold index is filled a few references a tick, not all at once" \
  "1" "$(( y_views <= 8 ))"
assert_eq "and it does make progress" "1" "$(( y_views > 0 ))"

# --- The tech-debt ledger's rows (issue #881) ------------------------------------
# The panel is headed "what the Co-Ordinator sees", so a row has to say what the
# work *is*: a bare issue number named nothing on its own. The ledger source is
# one label search per repo for open `pw::type:tech-debt` issues (the same band
# the Co-Ordinator itself reads, scripts/gather-tech-debt.sh), so every row it
# can return already carries its own title and is already open — there is
# nothing left to read a second time, unlike the frozen register's per-item
# blob fetch this replaced.
w="$(new_home nodeW)"
run_w_publish() {
  env HOME="$w" NODE_NAME=nodeW-self GH_CALL_LOG="$gh_calls" \
      DASHBOARD_GH_CMD="$gh_stub" "$PUBLISH" >/dev/null 2>&1
}
td_of() {  # td_of <data> <jq-suffix>
  jq -r '.github.inputs["Pullwright/agent-ops"].tech_debt'"$2" <<<"$1"
}
: > "$gh_calls"
run_w_publish
wdata="$(data_of "$w")"
assert_eq "an item's row carries the title the search returned" "An open thing" \
  "$(td_of "$wdata" '[] | select(.id == "#101") | .title')"
assert_eq "and a status of open, since the search only ever returns open issues" "open" \
  "$(td_of "$wdata" '[] | select(.id == "#101") | .status')"
assert_eq "and a link to the issue itself" \
  "https://github.com/Pullwright/agent-ops/issues/101" \
  "$(td_of "$wdata" '[] | select(.id == "#101") | .url')"
assert_eq "the search's one call answers every returned row, not just a few" "2" \
  "$(td_of "$wdata" ' | length')"
assert_eq "the true count comes back in the same call, as the Search API's own total" "2" \
  "$(jq -r '.github.inputs["Pullwright/agent-ops"].tech_debt_total' <<<"$wdata")"

run_w_publish   # a second GitHub tick, log not cleared in between
assert_eq "each GitHub tick re-issues the search — no cache persists between ticks" "2" \
  "$(grep -c 'search/issues?q=repo:Pullwright/agent-ops+label:pw::type:tech-debt' "$gh_calls")"

# A --no-github tick carries the rows forward like every other GitHub-sourced
# panel, rather than blanking the ledger between fetches.
run_publish "$w" NODE_NAME=nodeW-self
assert_eq "a local-only tick carries the ledger forward" "2" \
  "$(td_of "$(data_of "$w")" ' | length')"

# --- The tech-debt ledger's true size, past the panel's own top-40 cap -----------
# The panel shows at most 40 rows; a repo past that has to say so, via the
# Search API's own `.total_count` returned in the same call as the rows —
# free, unlike the open-issues total below, which needs a second call.
td_big_stub="$tmp_dir/stub-gh-td-big.sh"
cat > "$td_big_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
gh_jq() { if [[ "$3" == "--jq" ]]; then jq -r "$4"; else cat; fi; }
case "$1 $2" in
  "pr list")  printf '[]' ;;
  "run list") printf '[]' ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*|"repos/"*"/code-scanning/alerts"*) printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*) printf '[]' ;;
      "search/issues?q=repo:Pullwright/agent-ops+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        { printf '{"total_count":45,"items":['
          for n in $(seq -w 1 40); do
            [[ "$n" == "01" ]] || printf ','
            printf '{"number":8%s,"title":"A big-ledger item","html_url":"https://github.com/Pullwright/agent-ops/issues/8%s"}' "$n" "$n"
          done
          printf ']}'
        } | gh_jq "$@" ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":0,"items":[]}' | gh_jq "$@" ;;
      *)
        case "$4" in
          *default_branch*) printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$td_big_stub"

tb="$(new_home nodeTDBig)"
env HOME="$tb" NODE_NAME=nodeTDBig-self GH_CALL_LOG="$gh_calls" \
    DASHBOARD_GH_CMD="$td_big_stub" "$PUBLISH" >/dev/null 2>&1
tbdata="$(data_of "$tb")"
assert_eq "the panel still shows at most 40 tech-debt rows" "40" \
  "$(jq '.github.inputs["Pullwright/agent-ops"].tech_debt | length' <<<"$tbdata")"
assert_eq "but the total says the true size behind that cap" "45" \
  "$(jq -r '.github.inputs["Pullwright/agent-ops"].tech_debt_total' <<<"$tbdata")"

# --- The open-issues total, behind the panel's own one-page cap (agent-ops#1171) --
# The 30-row `per_page` fetch cannot itself say whether it saw every open
# issue; a separate, cheap Search API call (`.total_count`) can. It is its own
# endpoint with its own rate limit, so it is read as best-effort: a repo whose
# total call fails simply leaves `issues_total` unknown (`null`), exactly as a
# `data.js` from before the field existed reads, rather than joining
# `gh_fail_msgs` and failing the issues source — or the whole repo — over a
# figure the main listing never needed.
gh_issues_total_stub="$tmp_dir/stub-gh-issues-total.sh"
cat > "$gh_issues_total_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
gh_jq() { if [[ "$3" == "--jq" ]]; then jq -r "$4"; else cat; fi; }
case "$1 $2" in
  "pr list")  printf '[]' ;;
  "run list") printf '[]' ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*|"repos/"*"/code-scanning/alerts"*) printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*) printf '[]' ;;
      "search/issues?q=repo:Pullwright/agent-ops+type:issue+state:open")
        printf '{"total_count": 47}' | gh_jq "$@" ;;
      "search/issues?q=repo:"*"+type:issue+state:open")
        exit 1 ;;   # every other repo's total is unavailable this tick
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":0,"items":[]}' ;;
      *)
        case "$4" in
          *default_branch*) printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$gh_issues_total_stub"

it="$(new_home nodeIssuesTotal)"
env HOME="$it" NODE_NAME=nodeIssuesTotal-self GH_CALL_LOG="$gh_calls" \
    DASHBOARD_GH_CMD="$gh_issues_total_stub" "$PUBLISH" >/dev/null 2>&1
itdata="$(data_of "$it")"
assert_eq "the Search API's total_count reaches the page as issues_total" "47" \
  "$(jq -r '.github.inputs["Pullwright/agent-ops"].issues_total' <<<"$itdata")"
assert_eq "a repo whose total call fails leaves issues_total unknown, not zero" "null" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].issues_total' <<<"$itdata")"
assert_eq "  ... and never marks the issues source itself failed over it" "answered" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.issues' <<<"$itdata")"
assert_eq "  ... nor the page-wide alarm" "true" "$(jq -r '.github.ok' <<<"$itdata")"

# --- Per-source, per-repo read state (TD-PPagop-26080201) -----------------------
# `github.inputs[<slug>]`'s four state-carrying sources — `issues`,
# `failed_runs`, `tech_debt` and `findings` — used to conflate "answered
# emptily" with "did not answer at all": each degraded a failed call to the
# same `[]` a genuinely empty one produces, indistinguishable on the page.
# Each now carries a `state` alongside its data — "answered" or "failed" —
# and `github.ok`/`error` reflect a failure from any of them, not only `pr
# list`'s.
#
# The healthy fleet against `xdata` (the PR-index run above, same stub) is the
# ordinary case: every source for every repo answered, including a repo with
# no open tech-debt issues, which is an ordinary empty `answered`, not a
# distinct state.
assert_eq "a healthy repo's issues read as answered" "answered" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.issues' <<<"$xdata")"
assert_eq "and its failing-runs listing too" "answered" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.failed_runs' <<<"$xdata")"
assert_eq "and its findings gathering too" "answered" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.findings' <<<"$xdata")"
assert_eq "a repo with no open tech-debt issues answers with an ordinary empty ledger" \
  "answered" "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.tech_debt' <<<"$xdata")"
assert_eq "the repo with open tech-debt issues reads them as answered too" "answered" \
  "$(jq -r '.github.inputs["Pullwright/agent-ops"].state.tech_debt' <<<"$xdata")"

# A second stub, parameterised by $GH_STUB_FAIL, answers every source
# healthily except the one under test, which it fails for a reason that is
# a genuine failure (a rate limit, `status: "403"`) — the case the fix
# exists for.
gh_fail_stub="$tmp_dir/stub-gh-fail.sh"
cat > "$gh_fail_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
rate_limited() {
  printf '{"message":"API rate limit exceeded for user ID 1.","status":"403"}'
  echo "gh: API rate limit exceeded (HTTP 403)" >&2
  exit 1
}
case "$1 $2" in
  "pr list")
    [[ "$GH_STUB_FAIL" == "prs" ]] && rate_limited
    printf '[]' ;;
  "run list")
    [[ "$GH_STUB_FAIL" == "runs" ]] && rate_limited
    printf '[]' ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*|"repos/"*"/code-scanning/alerts"*)
        [[ "$GH_STUB_FAIL" == "findings" ]] && rate_limited
        printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*)
        [[ "$GH_STUB_FAIL" == "issues" ]] && rate_limited
        printf '[]' ;;
      "search/issues?q=repo:Poetic-Poems/poetic+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        [[ "$GH_STUB_FAIL" == "tech_debt" ]] && rate_limited
        printf '{"total_count":0,"items":[]}' ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        # Every other repo still answers healthily, whichever source this run
        # is failing, so this scenario proves the failure is told apart
        # per-repo, not just per-source.
        printf '{"total_count":0,"items":[]}' ;;
      *)
        # See the healthy stub above: the filter program is $4, not $3. A
        # failed lookup here (issue #692) used to hand `gh`'s own JSON error
        # body to the run-list query as its `--branch` value; `rate_limited`
        # prints exactly that body, so a poisoned branch parameter would show
        # up verbatim in the recorded `run list` call below if the fallback
        # ever stopped firing.
        case "$4" in
          *default_branch*)
            [[ "$GH_STUB_FAIL" == "default_branch" ]] && rate_limited
            printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$gh_fail_stub"

run_fail_publish() {  # run_fail_publish <home> <which-source-fails>
  env HOME="$1" NODE_NAME=nodeFail-self GH_CALL_LOG="$gh_calls" GH_STUB_FAIL="$2" \
      DASHBOARD_GH_CMD="$gh_fail_stub" "$PUBLISH" >/dev/null 2>&1
}

f="$(new_home nodeFail)"
run_fail_publish "$f" issues
fdata="$(data_of "$f")"
assert_eq "a failed issues listing is marked failed, not answered emptily" "failed" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.issues' <<<"$fdata")"
assert_eq "and the page-wide alarm fires for it" "false" "$(jq -r '.github.ok' <<<"$fdata")"
# github.error is the classified cause (#695), not the raw per-source
# message: "issues listing failed for …" concatenated across repos gave a
# reader nothing to act on, where "rate limit hit" does.
assert_contains "naming the classified cause, not the raw per-source message" \
  "GitHub rate limit hit (HTTP 403)" "$(jq -r '.github.error' <<<"$fdata")"
assert_contains "with a call/repo count (every configured repo fails this one source)" \
  "$REPO_COUNT calls across $REPO_COUNT repos" "$(jq -r '.github.error' <<<"$fdata")"
assert_contains "pointing at dashboard.log rather than inlining every message" \
  "dashboard.log" "$(jq -r '.github.error' <<<"$fdata")"

f="$(new_home nodeFail2)"
run_fail_publish "$f" runs
assert_eq "a failed workflow-run listing is marked failed" "failed" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.failed_runs' <<<"$(data_of "$f")")"

f="$(new_home nodeFail3)"
run_fail_publish "$f" findings
assert_eq "a failed findings gathering is marked failed" "failed" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.findings' <<<"$(data_of "$f")")"

f="$(new_home nodeFail4)"
run_fail_publish "$f" tech_debt
fdata="$(data_of "$f")"
assert_eq "a real tech-debt-listing failure is marked failed" \
  "failed" "$(jq -r '.github.inputs["Poetic-Poems/poetic"].state.tech_debt' <<<"$fdata")"
assert_eq "while an unrelated repo's healthy search still reads answered" "answered" \
  "$(jq -r '.github.inputs["Poetic-Poems/poetic-fiddle"].state.tech_debt' <<<"$fdata")"

f="$(new_home nodeFail5)"
run_fail_publish "$f" prs
fdata="$(data_of "$f")"
assert_eq "a failed pr list still raises the page-wide alarm" "false" "$(jq -r '.github.ok' <<<"$fdata")"
assert_contains "classified here too, not naming pr list specifically" \
  "GitHub rate limit hit (HTTP 403)" "$(jq -r '.github.error' <<<"$fdata")"

# --- The unavailable banner classifies and collapses gh_fail_msgs (#695) --------
# Before this, the banner concatenated every raw gh_fail_msgs entry verbatim —
# during the 2026-08-22 token expiry that was fifteen semicolon-joined "Bad
# credentials" bodies, one per source per repo, with the one fact that
# mattered (the token is dead) nowhere in the text. These three stubs
# reproduce that shape and its siblings: every source failing the same way,
# a genuine mix, and the raw list still reaching dashboard.log.
gh_401_stub="$tmp_dir/stub-gh-401.sh"
cat > "$gh_401_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
auth_failed() {
  printf '{"message":"Bad credentials","documentation_url":"https://docs.github.com/rest","status":"401"}'
  echo "gh: HTTP 401: Bad credentials (https://docs.github.com/rest)" >&2
  exit 1
}
case "$1 $2" in
  "pr list")  auth_failed ;;
  "run list") auth_failed ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*|"repos/"*"/code-scanning/alerts"*) auth_failed ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*)         auth_failed ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        auth_failed ;;
      *)
        # The filter program is $4, not $3 (--jq itself) — see the healthy
        # stub above. Deliberately not one of #695's five sources: this
        # default-branch lookup succeeds so the 15-call, all-auth shape below
        # stays exactly the five sources it names.
        case "$4" in
          *default_branch*) printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$gh_401_stub"

# Every one of the five sources fails, for every configured repo: the exact
# five-sources-by-every-repo shape #695 was filed against (three repositories
# when it was filed; whatever config.json says now).
n="$(new_home node401)"
n_log="$n/.local/state/poetic-agents/dashboard.log"
env HOME="$n" NODE_NAME=node401-self GH_CALL_LOG="$gh_calls" \
    DASHBOARD_GH_CMD="$gh_401_stub" "$PUBLISH" >/dev/null 2>"$n_log"
ndata="$(data_of "$n")"
assert_eq "an all-401 tick still raises the page-wide alarm" "false" "$(jq -r '.github.ok' <<<"$ndata")"
assert_contains "collapses to one auth line, not one raw message per call" \
  "GitHub authentication failed (HTTP 401) — GH_TOKEN is invalid or expired · $(( REPO_COUNT * 5 )) calls across $REPO_COUNT repos" \
  "$(jq -r '.github.error' <<<"$ndata")"
assert_eq "github.error carries exactly one line — every failure shared one cause" "1" \
  "$(jq -r '.github.error' <<<"$ndata" | tr ';' '\n' | grep -c 'GitHub ')"
assert_eq "every raw failure still reaches dashboard.log" "$(( REPO_COUNT * 5 ))" \
  "$(grep -c 'publish-dashboard: gh failure:' "$n_log")"
assert_contains "including the raw 401 body, for anyone debugging from the log" \
  "Bad credentials" "$(cat "$n_log")"

# A genuine mix: pr list fails 401, issues fails 403 — one line per cause,
# each with its own count, in a fixed order (auth, then rate-limit).
gh_mixed_stub="$tmp_dir/stub-gh-mixed.sh"
cat > "$gh_mixed_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
case "$1 $2" in
  "pr list")
    printf '{"message":"Bad credentials","documentation_url":"https://docs.github.com/rest","status":"401"}'
    echo "gh: HTTP 401: Bad credentials (https://docs.github.com/rest)" >&2
    exit 1 ;;
  "run list") printf '[]' ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*|"repos/"*"/code-scanning/alerts"*) printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*)
        printf '{"message":"API rate limit exceeded for user ID 1.","status":"403"}'
        echo "gh: API rate limit exceeded (HTTP 403)" >&2
        exit 1 ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":0,"items":[]}' ;;
      *)
        # The filter program is $4, not $3 (--jq itself) — see the healthy
        # stub above.
        case "$4" in
          *default_branch*) printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$gh_mixed_stub"

m="$(new_home nodeMixed)"
env HOME="$m" NODE_NAME=nodeMixed-self GH_CALL_LOG="$gh_calls" \
    DASHBOARD_GH_CMD="$gh_mixed_stub" "$PUBLISH" >/dev/null 2>&1
mdata="$(data_of "$m")"
merr="$(jq -r '.github.error' <<<"$mdata")"
assert_contains "the auth line" \
  "GitHub authentication failed (HTTP 401) — GH_TOKEN is invalid or expired · $REPO_COUNT calls across $REPO_COUNT repos" "$merr"
assert_contains "the rate-limit line" \
  "GitHub rate limit hit (HTTP 403) — wait for it to reset · $REPO_COUNT calls across $REPO_COUNT repos" "$merr"
assert_eq "auth is named ahead of rate-limit, a stable order across ticks" "true" \
  "$([[ "$merr" == "GitHub authentication failed"* ]] && echo true || echo false)"
assert_eq "github.error carries exactly two lines — the two distinct causes, no more" "2" \
  "$(tr ';' '\n' <<<"$merr" | grep -c 'GitHub ')"

# A failed default-branch lookup (issue #692) used to hand gh's own JSON error
# body through as the run-list query's `--branch` parameter, since `gh_json`
# discards both stderr and the exit status; `gh_call` (used since the fix)
# lets the caller check the exit status and fall back to `main` itself, the
# same shape every other source in this file already uses.
f="$(new_home nodeFail6)"
: > "$gh_calls"
run_fail_publish "$f" default_branch
fdata="$(data_of "$f")"
assert_eq "a failed default-branch lookup raises the page-wide alarm" "false" \
  "$(jq -r '.github.ok' <<<"$fdata")"
# github.error is the classified cause (#695), not the raw per-source
# message — see the "issues"/"prs" cases above; the raw "default branch
# lookup failed for …" text still reaches dashboard.log via gh_fail_summary.
assert_contains "classified here too, not naming the default-branch lookup specifically" \
  "GitHub rate limit hit (HTTP 403)" "$(jq -r '.github.error' <<<"$fdata")"
assert_lacks "the run-list query never receives gh's own error body as its branch" \
  "rate limit exceeded" "$(cat "$gh_calls")"
assert_eq "it falls back to main instead" \
  "true" "$(grep -q '^run list .*--branch main' "$gh_calls" && echo true || echo false)"

# --- Blocked rows carry `kind` for a refinement block (TD26072603) --------------
# A refinement block (`kind: "needs-refinement"`, lib/refinement.sh) is one
# `attempt-failed` event among ordinary ones; the extract must not drop the
# marker on its way into data.js, since the page's badge and filter both key
# on it.
z="$(new_home nodeZ)"
zlog="$z/.local/state/poetic-agents/log.jsonl"
{
  printf '{"ts":"2026-07-26T00:00:00Z","event":"attempt-failed","repo":"Pullwright/agent-ops","item":"TD26072610","stage":"coordinator","detail":"a red check on the base branch"}\n'
  printf '{"ts":"2026-07-26T00:00:00Z","event":"attempt-failed","repo":"Pullwright/agent-ops","item":"TD26072611","stage":"coordinator","detail":"never specified what done means","kind":"needs-refinement","unblock_condition":"a human decision","source":"tech-debt"}\n'
  # A third item, blocked and then voided: `item-void` clears no block, so this
  # is the shape every Enabler `void` verdict leaves behind, and the page must
  # show it under one heading, not two (requirement 34h).
  printf '{"ts":"2026-07-26T00:00:00Z","event":"attempt-failed","repo":"Pullwright/agent-ops","item":"TD26072612","stage":"implementer","detail":"waiting on an upstream release"}\n'
  printf '{"ts":"2026-07-27T00:00:00Z","event":"item-void","repo":"Pullwright/agent-ops","item":"TD26072612","detail":"already on main","evidence":"merged in #144"}\n'
} > "$zlog"
run_publish "$z"
zdata="$(data_of "$z")"
assert_eq "an ordinary block's kind is the empty string" "" \
  "$(jq -r '.blocked[] | select(.item=="TD26072610") | .kind' <<<"$zdata")"
assert_eq "a refinement block's kind survives into data.js" "needs-refinement" \
  "$(jq -r '.blocked[] | select(.item=="TD26072611") | .kind' <<<"$zdata")"
assert_eq "a blocked item that has since been voided is not listed as blocked" "0" \
  "$(jq '[.blocked[] | select(.item=="TD26072612")] | length' <<<"$zdata")"
assert_eq "it is listed as void instead, with its evidence" "merged in #144" \
  "$(jq -r '.void[] | select(.item=="TD26072612") | .evidence' <<<"$zdata")"
assert_eq "and the blocks either side of it are untouched" "2" \
  "$(jq '.blocked | length' <<<"$zdata")"

# --- Recovered and pure race losses are distinguished (issue #245) ---------------
# A cycle that loses its first candidate to a peer but wins the next one must
# not look like an ordinary first-try selection, and a cycle that loses every
# candidate must say whether that was contention or a GitHub outage — both
# read from the claim-lost/stand-down events alone, no new stage envelope
# needed.
w="$(new_home nodeW)"
wlog="$w/.local/state/poetic-agents/log.jsonl"
w_recovered="${today_day}T040000Z-recovered"
w_raced="${today_day}T050000Z-raced"
w_unreachable="${today_day}T060000Z-unreachable"
w_preclaimed="${today_day}T070000Z-preclaimed"
{
  # Recovered: one held loss, then a selection that names it, then real work.
  printf '{"ts":"2026-07-28T00:00:00Z","cycle":"%s","node":"nodeW","event":"cycle-start"}\n' "$w_recovered"
  printf '{"ts":"2026-07-28T00:00:01Z","cycle":"%s","node":"nodeW","event":"claim-lost","repo":"o/a","item":"1","branch":"td/1","rc":3,"cause":"held"}\n' "$w_recovered"
  printf '{"ts":"2026-07-28T00:00:02Z","cycle":"%s","node":"nodeW","event":"selection","repo":"o/a","item":"2","source":"tech-debt","model":"m","title":"t","branch":"td/2","race_losses":1}\n' "$w_recovered"
  printf '{"ts":"2026-07-28T00:00:03Z","cycle":"%s","node":"nodeW","event":"pr-raised","repo":"o/a","pr_url":"https://github.com/o/a/pull/9"}\n' "$w_recovered"
  printf '{"ts":"2026-07-28T00:00:04Z","cycle":"%s","node":"nodeW","event":"cycle-end"}\n' "$w_recovered"
  # Stood down after every candidate raced away.
  printf '{"ts":"2026-07-28T01:00:00Z","cycle":"%s","node":"nodeW","event":"cycle-start"}\n' "$w_raced"
  printf '{"ts":"2026-07-28T01:00:01Z","cycle":"%s","node":"nodeW","event":"claim-lost","repo":"o/a","item":"3","branch":"td/3","rc":3,"cause":"held"}\n' "$w_raced"
  printf '{"ts":"2026-07-28T01:00:02Z","cycle":"%s","node":"nodeW","event":"stand-down","reason":"every candidate is already claimed elsewhere","candidates":1,"cause":"raced"}\n' "$w_raced"
  printf '{"ts":"2026-07-28T01:00:03Z","cycle":"%s","node":"nodeW","event":"cycle-end"}\n' "$w_raced"
  # Stood down over a GitHub outage — no contention to report.
  printf '{"ts":"2026-07-28T02:00:00Z","cycle":"%s","node":"nodeW","event":"cycle-start"}\n' "$w_unreachable"
  printf '{"ts":"2026-07-28T02:00:01Z","cycle":"%s","node":"nodeW","event":"claim-lost","repo":"o/a","item":"4","branch":"td/4","rc":1,"cause":"unreachable"}\n' "$w_unreachable"
  printf '{"ts":"2026-07-28T02:00:02Z","cycle":"%s","node":"nodeW","event":"stand-down","reason":"GitHub could not be reached for any candidate — this is an outage, not contention","candidates":1,"cause":"unreachable"}\n' "$w_unreachable"
  printf '{"ts":"2026-07-28T02:00:03Z","cycle":"%s","node":"nodeW","event":"cycle-end"}\n' "$w_unreachable"
  # Stood down without a single attempt: every candidate was one the cycle's
  # own gather had already seen claimed (spec 17a's claim-skipped, 3q's
  # residue) — a selection defect, never contention.
  printf '{"ts":"2026-07-28T03:00:00Z","cycle":"%s","node":"nodeW","event":"cycle-start"}\n' "$w_preclaimed"
  printf '{"ts":"2026-07-28T03:00:01Z","cycle":"%s","node":"nodeW","event":"claim-skipped","repo":"o/a","item":"5","source":"tech-debt","cause":"pre-claimed"}\n' "$w_preclaimed"
  printf '{"ts":"2026-07-28T03:00:02Z","cycle":"%s","node":"nodeW","event":"stand-down","reason":"every candidate was already claimed before this cycle'"'"'s Co-Ordinator ran — skipped without an attempt","candidates":1,"cause":"pre-claimed","race_losses":0,"claim_skips":1}\n' "$w_preclaimed"
  printf '{"ts":"2026-07-28T03:00:03Z","cycle":"%s","node":"nodeW","event":"cycle-end"}\n' "$w_preclaimed"
} > "$wlog"
run_publish "$w"
wdata="$(data_of "$w")"
cycle_field() {  # cycle_field <data> <cid> <field>
  jq -r --arg c "$2" --arg f "$3" '.cycles[] | select(.id==$c) | .[$f]' <<<"$1"
}
assert_eq "a recovered race is marked raced" "true" "$(cycle_field "$wdata" "$w_recovered" raced)"
assert_eq "carrying the loss count that recovered" "1" "$(cycle_field "$wdata" "$w_recovered" race_losses)"
assert_eq "and its outcome still reads as real work, not a stand-down" "pr-raised" \
  "$(cycle_field "$wdata" "$w_recovered" outcome)"
assert_eq "a pure race loss stands down raced" "raced" "$(cycle_field "$wdata" "$w_raced" standdown_cause)"
assert_eq "and is marked raced too" "true" "$(cycle_field "$wdata" "$w_raced" raced)"
assert_eq "an outage stands down unreachable, not raced" "unreachable" \
  "$(cycle_field "$wdata" "$w_unreachable" standdown_cause)"
assert_eq "and is not marked raced — no peer held anything" "false" \
  "$(cycle_field "$wdata" "$w_unreachable" raced)"
assert_eq "a cycle whose every candidate was skipped stands down pre-claimed" "pre-claimed" \
  "$(cycle_field "$wdata" "$w_preclaimed" standdown_cause)"
assert_eq "and is not marked raced — a skip is a selection defect, not contention" "false" \
  "$(cycle_field "$wdata" "$w_preclaimed" raced)"
assert_eq "nor does a skip count as a race loss" "0" \
  "$(cycle_field "$wdata" "$w_preclaimed" race_losses)"
# All four cycles carry a `claim-lost` or `claim-skipped` beyond the bare
# no-op shape, so #271's filter must leave every one of them its detail row
# and count none of them.
assert_eq "a stand-down that carries more than the no-op shape is never aggregated" "0" \
  "$(jq -r '.noop_ticks.total' <<<"$wdata")"

# --- A past-the-cap void extract still publishes (requirement 4g) ----------------
# On 2026-08-14 the void extract reached 132539 bytes and the assemble's
# `--argjson void` died at `execve` with `Argument list too long` — on every node
# at once, because the extract is a property of the shared log, not of a node.
# jq never ran, so the write that followed emitted `window.DASHBOARD_DATA = ;`:
# a JavaScript syntax error, which froze every dashboard on the fleet while each
# tick went on logging a successful write.
#
# The pin is the input rather than the plumbing, and the assertion beside it
# proves the input is genuinely past MAX_ARG_STRLEN — otherwise a reintroduced
# `--argjson` would pass here and fail on the fleet.
v="$(new_home nodeV)"
vlog="$v/.local/state/poetic-agents/log.jsonl"
: > "$vlog"
vpad="$(printf 'x%.0s' {1..220})"
i=0
while (( i < 600 )); do
  printf '{"ts":"2026-07-26T00:00:00Z","event":"item-void","repo":"Pullwright/agent-ops","item":"TD-BULK-%03d","stage":"coordinator","detail":"%s","evidence":"merged in #1"}\n' \
    "$i" "$vpad" >> "$vlog"
  i=$(( i + 1 ))
done

run_publish "$v"
assert_eq "a publish whose void extract is past the cap exits 0" "0" "$?"
vdata="$(data_of "$v")"
jq -e . <<<"$vdata" >/dev/null 2>&1
assert_eq "its data.js payload is valid JSON, not an empty assignment" "0" "$?"
assert_eq "the void extract really is past MAX_ARG_STRLEN (131072 bytes)" "1" \
  "$(( $(jq -c '.void' <<<"$vdata" | wc -c) > 131072 ))"
assert_eq "and every voided item survives into data.js" "600" \
  "$(jq '.void | length' <<<"$vdata")"

# --- The github_json build's own argv cap (requirement 4g, TD-PPagop-26081503) --
# `$prs` and `$claims` are the whole cross-repo PR index and claims cache, both
# of which grow with the fleet, and used to ride into this build as two more
# `--argjson` values.
#
# Not reached by driving the real script over its own CLI: two earlier,
# unconverted folds (`prs_json`'s own per-repo accumulation and its
# queue-answers merge, both outside TD-PPagop-26081503's four enumerated
# sites) take the same accumulator as their own `--argjson` first, so an
# accumulated `$prs_json` large enough to reach this build past the cap would
# already have died at one of those two calls before ever getting here — the
# same "cannot be driven end-to-end" situation
# test/gather-human-visibility-hygiene.test.sh documents for its own
# survivors-accumulator append. So the build is lifted by its own literal
# lines instead, the same extract_block technique, and driven directly with
# an oversized $prs_json.
extract_block() {  # extract_block <start-literal> <end-literal>
  awk -v s="$1" -v e="$2" \
    'index($0, s) == 1 { on = 1 } on { print } on && index($0, e) > 0 { exit }' \
    "$SCRIPT_DIR/scripts/publish-dashboard.sh"
}

# shellcheck disable=SC2016  # both single-quoted args are literal source text to match, not meant to expand
github_json_block="$(extract_block '  github_json="$(jq -n' 'claims_json")"')"
# shellcheck disable=SC2016  # literal source text, not meant to expand
if [[ "$github_json_block" != *'input as $prs | input as $claims'* ]]; then
  printf 'FAIL - could not extract the github_json build from scripts/publish-dashboard.sh (moved or reworded?)\n'
  failures=$(( failures + 1 ))
fi
run_github_json_block() {  # run_github_json_block <prs-json> <claims-json>
  # prs_json/claims_json/gh_ok/gh_err/now_iso/inputs_json/pr_index_file are
  # consumed only by the eval'd github_json_block, invisible to shellcheck.
  # shellcheck disable=SC2034
  ( prs_json="$1" claims_json="$2" gh_ok=true gh_err="" now_iso="2026-08-15T00:00:00Z" \
    inputs_json='{}' pr_index_file="$tmp_dir/empty-pr-index.json"
    printf '{}' > "$pr_index_file"
    eval "$github_json_block"
    # shellcheck disable=SC2154  # set by the eval'd github_json_block
    printf '%s' "$github_json" )
}
big_prs_json="$(jq -nc '[range(1300) | {repo: "o/a", number: ., title: ("pad " + ("x" * 100))}]')"
assert_eq "the oversized prs fixture really is past MAX_ARG_STRLEN" "1" \
  "$(( $(printf '%s' "$big_prs_json" | wc -c) > 131072 ))"
built_github_json="$(run_github_json_block "$big_prs_json" '[]')"
jq -e . <<<"$built_github_json" >/dev/null 2>&1
assert_eq "a prs array past the argv cap still builds valid github_json" "0" "$?"
assert_eq "  ... carrying every one of the 1300 pull requests" \
  "1300" "$(jq '.prs | length' <<<"$built_github_json")"

big_claims_json="$(jq -nc '[range(1300) | {repo: "o/a", ts: "2026-08-15T00:00:00Z", detail: ("pad " + ("x" * 100))}]')"
assert_eq "the oversized claims fixture really is past MAX_ARG_STRLEN" "1" \
  "$(( $(printf '%s' "$big_claims_json" | wc -c) > 131072 ))"
built_github_json="$(run_github_json_block '[]' "$big_claims_json")"
assert_eq "a claims array past the argv cap still builds valid github_json" "1300" \
  "$(jq '.claims | length' <<<"$built_github_json")"
assert_eq "  ... with ok/error/fetched_at and inputs still intact" "true  2026-08-15T00:00:00Z" \
  "$(jq -r '"\(.ok) \(.error) \(.fetched_at)"' <<<"$built_github_json")"

# --- The per-repo prs_json fold's own argv cap (requirement 4g, TD-PPagop-26081506) --
# `$prs_json` here is the running fleet-wide accumulator this same per-repo
# loop has already folded every earlier repo's page into, and `$prs` is the
# page just fetched for one more repo; both used to ride into this fold as
# `--argjson` values.
#
# Not reached by driving the real script over its own CLI: an accumulated
# `$prs_json` big enough to reach here past the cap would already have died at
# this very call, one repo earlier in the same per-repo loop — there is no
# separate downstream site to observe the death at, unlike `github_json`
# above. So the fold is lifted by its own literal lines, the same
# extract_block technique, and driven directly with an oversized `$prs_json`.
#
# The fold's own filter calls `checks_of`, which lives in `$PR_JQ` — lifted
# the same way, by its own start/end markers, so the extracted fold runs with
# the exact function the real script prepends to it.
extract_var_block() {  # extract_var_block <start-literal> <end-literal>
  awk -v s="$1" -v e="$2" '
    index($0, s) == 1 { on = 1; print; next }
    on { print }
    on && index($0, e) > 0 { exit }
  ' "$SCRIPT_DIR/scripts/publish-dashboard.sh"
}
pr_jq_start="PR_JQ='"
pr_jq_end="'"
pr_jq_def="$(extract_var_block "$pr_jq_start" "$pr_jq_end")"
if [[ "$pr_jq_def" != *'def checks_of:'* ]]; then
  printf 'FAIL - could not extract PR_JQ from scripts/publish-dashboard.sh (moved or reworded?)\n'
  failures=$(( failures + 1 ))
fi
# The fold's own opening/closing lines, as literal source text — the closing
# line's `\n` is doubled (`\\n`) so awk's own `-v` escape processing collapses
# it back to a single backslash before the substring match runs, rather than
# turning it into a real newline that can never match.
prs_fold_start="    prs_json=\"\$(jq -nc --arg slug \"\$slug\" \"\$PR_JQ\"'"
prs_fold_end="<<<\"\$prs_json\"\$'\\\\n'\"\$prs\")\""
prs_fold_block="$(extract_block "$prs_fold_start" "$prs_fold_end")"
# shellcheck disable=SC2016  # literal source text, not meant to expand
if [[ "$prs_fold_block" != *'input as $cur | input as $add'* ]]; then
  printf 'FAIL - could not extract the per-repo prs_json fold from scripts/publish-dashboard.sh (moved or reworded?)\n'
  failures=$(( failures + 1 ))
fi
run_prs_fold_block() {  # run_prs_fold_block <prs_json-accumulator> <prs-page>
  # PR_JQ/prs_json/prs/slug are consumed only by the eval'd definitions,
  # invisible to shellcheck.
  # shellcheck disable=SC2034
  ( eval "$pr_jq_def"
    prs_json="$1" prs="$2" slug="o/new"
    eval "$prs_fold_block"
    printf '%s' "$prs_json" )
}
big_prs_accum="$(jq -nc '[range(1300) | {repo: "o/a", number: ., title: ("pad " + ("x" * 100))}]')"
assert_eq "the oversized prs_json accumulator fixture really is past MAX_ARG_STRLEN" "1" \
  "$(( $(printf '%s' "$big_prs_accum" | wc -c) > 131072 ))"
new_repo_page='[{"number":9001,"title":"new","url":"u","isDraft":false,"state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"h","createdAt":"2026-08-15T00:00:00Z","reviewDecision":"","statusCheckRollup":[]}]'
folded_prs_json="$(run_prs_fold_block "$big_prs_accum" "$new_repo_page")"
jq -e . <<<"$folded_prs_json" >/dev/null 2>&1
assert_eq "an accumulator past the argv cap still folds a new repo's page" "0" "$?"
assert_eq "  ... carrying every one of the 1300 prior pull requests" \
  "1301" "$(jq 'length' <<<"$folded_prs_json")"
assert_eq "  ... plus the newly folded one, under the folding repo's own slug" \
  "o/new" "$(jq -r '.[-1].repo' <<<"$folded_prs_json")"

# --- The queue-answers merge's own argv cap (requirement 4g, TD-PPagop-26081506) --
# By this point in the tick `$prs_json` is the whole cross-repo PR index —
# the per-repo loop above has finished folding every repo in — and it used to
# ride into this merge as another `--argjson` value. `$queue_answers` is
# already a filename the real script builds (the merge-queue probe's own tsv
# scratch file), so it travels as `--rawfile`, a file jq reads itself rather
# than an argv element, and is unaffected by this conversion.
#
# Not reached by driving the real script over its own CLI, for the same
# reason as the fold above: an oversized `$prs_json` would already have died
# at that earlier call. So this merge, too, is lifted by its own literal
# lines and driven directly.
queue_merge_start="  prs_json=\"\$(jq -nc --rawfile qa \"\$queue_answers\" '"
queue_merge_end="<<<\"\$prs_json\" 2>/dev/null)\""
queue_merge_block="$(extract_block "$queue_merge_start" "$queue_merge_end")"
# shellcheck disable=SC2016  # literal source text, not meant to expand
if [[ "$queue_merge_block" != *'input as $prs'* ]]; then
  printf 'FAIL - could not extract the queue-answers merge from scripts/publish-dashboard.sh (moved or reworded?)\n'
  failures=$(( failures + 1 ))
fi
run_queue_merge_block() {  # run_queue_merge_block <prs-json> <queue-answers-file>
  # prs_json/queue_answers are consumed only by the eval'd queue_merge_block,
  # invisible to shellcheck.
  # shellcheck disable=SC2034
  ( prs_json="$1" queue_answers="$2"
    eval "$queue_merge_block"
    printf '%s' "$prs_json" )
}
big_prs_index="$(jq -nc '[range(1300) | {repo: "o/a", number: ., isDraft: false, title: ("pad " + ("x" * 100))}]')"
assert_eq "the oversized cross-repo prs index fixture really is past MAX_ARG_STRLEN" "1" \
  "$(( $(printf '%s' "$big_prs_index" | wc -c) > 131072 ))"
qa_file="$tmp_dir/queue-answers-oversized.tsv"
printf 'o/a#0\ttrue\tfalse\ttrue\tfalse\n' > "$qa_file"
merged_prs_json="$(run_queue_merge_block "$big_prs_index" "$qa_file")"
jq -e . <<<"$merged_prs_json" >/dev/null 2>&1
assert_eq "a cross-repo index past the argv cap still merges valid queue answers" "0" "$?"
assert_eq "  ... carrying every one of the 1300 pull requests" \
  "1300" "$(jq 'length' <<<"$merged_prs_json")"
assert_eq "  ... with the one queued answer applied to the pull request it names" \
  "true" "$(jq -r '.[0].queued' <<<"$merged_prs_json")"
assert_eq "  ... and every other pull request left unqueued, not defaulted queued" \
  "null" "$(jq -r '.[1].queued' <<<"$merged_prs_json")"

# --- An assemble that failed is not published (the 2026-08-14 outage) ------------
# The cap was the cause; publishing the wreckage is what hid it for 75 minutes.
# Whatever kills the assemble — the cap, a malformed input, the OOM killer —
# `set -e` is off here, so jq's death leaves an empty `$data_json` behind rather
# than stopping the script. Writing that out replaces a working page with an
# unparseable one; keeping the last good data.js lets the page age visibly
# against its own `generated_at` instead, and the non-zero exit puts the reason
# in cron.log.
g="$(new_home nodeG)"
make_cycle "$g" "${today_day}T040000Z-21" 0.25 model-a
run_publish "$g"
g_data_js="$g/.local/state/poetic-agents/dashboard/data.js"
g_good="$(cat "$g_data_js")"

# A changed input first, so this tick actually reaches the assemble: since #787
# a tick over state that has not moved skips before building anything, which is
# the whole point of that rule and would make the failure below unobservable
# here. It costs the scenario nothing — an assemble dies on the input it was
# given (the argv cap, a malformed record, the OOM killer), so the tick it dies
# on is by construction one that had something new to assemble.
printf '{"ts":"%s","cycle":"%sT040000Z-21","node":"nodeG","event":"note"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$today_day" >> "$g/.local/state/poetic-agents/log.jsonl"

# Fail the assemble and nothing else: it is the one jq call bound to
# `generated_at`. As in the process-budget pin above, an exported function is
# the only way to reach a jq the publisher looks up on a PATH it hardens for
# cron itself.
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() {
    local a
    for a in "$@"; do [[ "$a" == "generated_at" ]] && return 126; done
    command jq "$@"
  }
  export -f jq
  env HOME="$g" "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/assemble.err"
)
assert_eq "a publish that cannot assemble its payload exits non-zero" "1" "$(( $? != 0 ))"
assert_contains "and says why" "could not assemble" "$(cat "$tmp_dir/assemble.err")"
assert_eq "and leaves the last good data.js untouched" "$g_good" "$(cat "$g_data_js")"
assert_lacks "so no page is ever served an empty assignment" \
  "window.DASHBOARD_DATA = ;" "$(cat "$g_data_js")"

# --- lock_stale_after agrees with the lock a running cycle actually holds (#357) -
# scripts/publish-dashboard.sh derives config.lock_stale_after by calling
# stage_budget_lock_seconds itself — the same function agent-cycle.sh calls to
# size the cycle lock and scripts/doctor.sh calls to report it — but it once
# passed a literal '{}' for OVERRIDES_JSON instead of stage_budget_all_overrides,
# so it silently ignored every timeout_<actor> / stage_timeouts config override
# the other two callers honour (the drift #326 / #348 already fixed for
# doctor.sh). CONFIG_FILE resolves relative to publish-dashboard.sh's own
# location with no override flag, so this exercises the override path by
# running a full copy of the checkout against a config.json this test controls,
# rather than hand-listing the libs the script sources (which would silently
# stop covering a real dependency the moment the script gained one).
h_app="$tmp_dir/overrides-app"
mkdir -p "$h_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$h_app" -xf -
jq '.timeout_implementer = 500
    | .repos[0].stage_timeouts = ((.repos[0].stage_timeouts // {}) + {reviewer: 740})' \
  "$SCRIPT_DIR/config.json" > "$h_app/config.json"

h="$(new_home nodeH)"
env HOME="$h" "$h_app/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
assert_eq "a publish against a config with overrides still exits 0" "0" "$?"
hdata="$(data_of "$h")"
# coordinator 20 + implementer 500 (plain timeout_ override, wider than its
# 150 min prior) + reviewer 740 (per-repo stage_timeouts override, wider than
# its 90 min prior) + approver 30 + enabler 30 + refiner 30 + 30 min slack =
# 1380 min, an exact number of hours so the assertion needs no float
# rounding — the same sum scripts/doctor.sh reports and agent-cycle.sh
# actually locks for, given the same overrides (test/stage-budget.test.sh's
# 9a covers the shared derivation itself; this covers that the dashboard
# script actually calls it).
assert_eq "the dashboard's derived lock threshold honours a plain timeout_<actor> override and a wider per-repo one" \
  "$(( (20 + 500 + 740 + 30 + 30 + 30 + 30) / 60 ))" \
  "$(jq -r '.config.lock_stale_after' <<<"$hdata")"

# --- Merge-queue awareness: queued badge, sticky dequeued warning (agent-ops#375) -
# lib/merge-queue.sh's own probe is unit-tested elsewhere (test/merge-queue.test.sh);
# this is the Publisher's integration of it — the queued/dequeued fields
# `.github.prs[]` carries, and that the dequeued warning persists across ticks
# until the pull request is queued again or merges/closes, not just the one tick
# it started on. Driven through DASHBOARD_GH_CMD like the GitHub-tick suite
# above, with a stub that answers `gh api graphql` (merge_queue_probe's own
# call) as well as the ordinary `pr list`/`issue list`/`run list`/`api` shapes.
q="$(new_home nodeQ)"
q_calls="$tmp_dir/gh-calls-q"
q_stub="$tmp_dir/stub-gh-queue.sh"
cat > "$q_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
case "$1 $2" in
  "pr list")
    case "$4" in
      "Pullwright/agent-ops")
        printf '[{"number":300,"title":"land it via the queue","url":"https://github.com/Pullwright/agent-ops/pull/300","state":"OPEN","isDraft":false,"createdAt":"2026-08-14T00:00:00Z","mergedAt":null,"closedAt":null,"mergeCommit":null,"author":{"login":"agent-ops-bot"},"labels":[{"name":"autonomous-agent"}],"reviewDecision":"APPROVED","baseRefName":"main","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"agent/300","statusCheckRollup":[]},{"number":301,"title":"still a draft","url":"https://github.com/Pullwright/agent-ops/pull/301","state":"OPEN","isDraft":true,"createdAt":"2026-08-14T00:00:00Z","mergedAt":null,"closedAt":null,"mergeCommit":null,"author":{"login":"agent-ops-bot"},"labels":[{"name":"autonomous-agent"}],"reviewDecision":"","baseRefName":"main","mergeable":"","mergeStateStatus":"","headRefName":"agent/301","statusCheckRollup":[]}]'
        ;;
      *) printf '[]' ;;
    esac ;;
  "issue list") printf '[]' ;;
  "run list")  printf '[]' ;;
  "api graphql")
    case "$*" in
      *"number=300"*)
        case "${QMQ_STATE:-queued}" in
          queued)   printf '{"queued":true,"dequeued_at":null,"dequeue_reason":null}' ;;
          unqueued) printf '{"queued":false,"dequeued_at":"2026-08-14T01:00:00Z","dequeue_reason":"checks failed"}' ;;
          fail)     echo "gh: something went wrong" >&2; exit 1 ;;
        esac ;;
      *) echo "unexpected merge-queue probe: $*" >&2; exit 1 ;;
    esac ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*)     printf '[]' ;;
      "repos/"*"/code-scanning/alerts"*)  printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*) printf '[]' ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":0,"items":[]}' ;;
      *)
        # The default-branch lookup (`api repos/<slug> --jq .default_branch`):
        # this suite is about the merge-queue probe, not this source, so it
        # must answer healthily rather than falling into the catch-all `exit
        # 1` below and spuriously tripping `gh_ok` for an unrelated reason.
        case "$4" in
          *default_branch*) printf 'main' ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$q_stub"

run_q_publish() {  # run_q_publish <QMQ_STATE>
  : > "$q_calls"
  env HOME="$q" NODE_NAME=nodeQ-self GH_CALL_LOG="$q_calls" QMQ_STATE="$1" \
      DASHBOARD_GH_CMD="$q_stub" "$PUBLISH" >/dev/null 2>&1
}

run_q_publish queued
assert_eq "a GitHub publish exits 0 against the queue stub" "0" "$?"
qdata="$(data_of "$q")"
assert_eq "a currently-queued pull request is badged queued" "true" \
  "$(jq -r '.github.prs[] | select(.number==300) | .queued' <<<"$qdata")"
assert_eq "and carries no dequeued warning" "false" \
  "$(jq -r '.github.prs[] | select(.number==300) | .dequeued' <<<"$qdata")"
assert_eq "a draft pull request is never probed for queue state" "0" \
  "$(grep -c 'number=301' "$q_calls")"
assert_eq "and reads not-queued by construction — a draft can never be enqueued" "false" \
  "$(jq -r '.github.prs[] | select(.number==301) | .queued' <<<"$qdata")"

run_q_publish unqueued
qdata="$(data_of "$q")"
assert_eq "removed from the queue without merging reads not-queued" "false" \
  "$(jq -r '.github.prs[] | select(.number==300) | .queued' <<<"$qdata")"
assert_eq "and raises the dequeued warning the tick it happens" "true" \
  "$(jq -r '.github.prs[] | select(.number==300) | .dequeued' <<<"$qdata")"

run_q_publish unqueued
qdata="$(data_of "$q")"
assert_eq "the warning is sticky: still unqueued a tick later still warns" "true" \
  "$(jq -r '.github.prs[] | select(.number==300) | .dequeued' <<<"$qdata")"

run_q_publish queued
qdata="$(data_of "$q")"
assert_eq "queued again clears the warning" "false" \
  "$(jq -r '.github.prs[] | select(.number==300) | .dequeued' <<<"$qdata")"
assert_eq "and the state badge reads queued once more" "true" \
  "$(jq -r '.github.prs[] | select(.number==300) | .queued' <<<"$qdata")"

# A probe that cannot answer must never be read as "definitely not queued" —
# the one direction that could wrongly clear or wrongly raise the warning — so
# it carries the prior tick's answer forward, badge and cache alike, and it
# never trips the page-wide "GitHub unavailable" alarm on its own: this one
# probe is best-effort, the same treatment sweep-human-visibility.sh gives it.
run_q_publish fail
qdata="$(data_of "$q")"
assert_eq "an unreadable probe carries the prior queued answer forward" "true" \
  "$(jq -r '.github.prs[] | select(.number==300) | .queued' <<<"$qdata")"
assert_eq "and never sets gh_ok false purely for a merge-queue read failing" "true" \
  "$(jq -r '.github.ok' <<<"$qdata")"

# --- Repositories without a merge queue render exactly as before -----------------
# isInMergeQueue is always false and no RemovedFromMergeQueueEvent ever fires for
# a repository with no queue, so the probe alone is enough: no repo-level
# detection is needed, and an ordinary open pull request never carries a queued
# or dequeued badge.
r="$(new_home nodeR)"
r_calls="$tmp_dir/gh-calls-r"
r_stub="$tmp_dir/stub-gh-noqueue.sh"
cat > "$r_stub" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALL_LOG"
case "$1 $2" in
  "pr list")
    case "$4" in
      "Pullwright/agent-ops")
        printf '[{"number":400,"title":"an ordinary open pull request","url":"https://github.com/Pullwright/agent-ops/pull/400","state":"OPEN","isDraft":false,"createdAt":"2026-08-14T00:00:00Z","mergedAt":null,"closedAt":null,"mergeCommit":null,"author":{"login":"agent-ops-bot"},"labels":[{"name":"autonomous-agent"}],"reviewDecision":"","baseRefName":"main","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"agent/400","statusCheckRollup":[]}]'
        ;;
      *) printf '[]' ;;
    esac ;;
  "issue list") printf '[]' ;;
  "run list")  printf '[]' ;;
  "api graphql") printf '{"queued":false,"dequeued_at":null,"dequeue_reason":null}' ;;
  "api --paginate")
    case "$3" in
      "repos/"*"/dependabot/alerts"*)     printf '[]' ;;
      "repos/"*"/code-scanning/alerts"*)  printf '[]' ;;
      *) exit 1 ;;
    esac ;;
  "api "*)
    case "$2" in
      "repos/"*"/issues?"*) printf '[]' ;;
      "search/issues?q=repo:"*"+label:pw::type:tech-debt+type:issue+state:open&per_page=40&sort=created&order=asc")
        printf '{"total_count":0,"items":[]}' ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$r_stub"
: > "$r_calls"
env HOME="$r" NODE_NAME=nodeR-self GH_CALL_LOG="$r_calls" DASHBOARD_GH_CMD="$r_stub" "$PUBLISH" >/dev/null 2>&1
assert_eq "a publish against a repo with no merge queue exits 0" "0" "$?"
rdata="$(data_of "$r")"
assert_eq "its open pull request reads not-queued" "false" \
  "$(jq -r '.github.prs[] | select(.number==400) | .queued' <<<"$rdata")"
assert_eq "and never dequeued" "false" \
  "$(jq -r '.github.prs[] | select(.number==400) | .dequeued' <<<"$rdata")"

# --- The unattended doctor pass's own status (agent-ops#543) ----------------
# scripts/doctor.sh --unattended writes state_dir/.doctor-status.json once an
# hour; this Publisher reads it rather than recomputing it (its GitHub
# section is too expensive to repeat on a 5-minute heartbeat) and surfaces it
# as status.doctor.
d="$(new_home nodeDoctor)"
run_publish "$d" NODE_NAME=nodeDoctor
ddata="$(data_of "$d")"
assert_eq "with no doctor status file yet, status.doctor is null" "null" \
  "$(jq -c '.status.doctor' <<<"$ddata")"
assert_eq "...and the fleet self-row's doctor projection is null too" "null" \
  "$(jq -c '.fleet.nodes[] | select(.self) | .doctor' <<<"$ddata")"

cat > "$d/.local/state/poetic-agents/.doctor-status.json" <<'JSON'
{"timestamp":"2026-08-18T09:00:00Z","verdict":"warn","fails":[],"warns":["acme-org/target-repo has no \"autonomous-agent\" label"],"skips":2}
JSON
run_publish "$d" NODE_NAME=nodeDoctor
ddata="$(data_of "$d")"
assert_eq "a written status file is read verbatim into status.doctor" "warn" \
  "$(jq -r '.status.doctor.verdict' <<<"$ddata")"
assert_eq "its warns array reaches the page" "1" \
  "$(jq '.status.doctor.warns | length' <<<"$ddata")"
assert_eq "and its timestamp" "2026-08-18T09:00:00Z" \
  "$(jq -r '.status.doctor.timestamp' <<<"$ddata")"

# The fleet self-row's doctor projection (doctor_heartbeat_json,
# scripts/publish-dashboard.sh:398) is a narrower, peer-comparable subset of
# the same file: timestamp, verdict, memory_cgroup and memory_cgroup_accepted
# only — never warns/fails/skips, which stay local to status.doctor above
# (agent-ops#2705). memory_cgroup_accepted joined the projection in
# agent-ops#2885, alongside memory_cgroup, for lib/pager-invariants.sh's
# memory-cgroup invariant to read fleet-wide.
assert_eq "the fleet self-row's doctor object carries exactly timestamp/verdict/memory_cgroup/memory_cgroup_accepted" \
  '["memory_cgroup","memory_cgroup_accepted","timestamp","verdict"]' \
  "$(jq -c '.fleet.nodes[] | select(.self) | .doctor | keys' <<<"$ddata")"
assert_eq "...with the same verdict as status.doctor" "warn" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .doctor.verdict' <<<"$ddata")"
assert_eq "...the same timestamp" "2026-08-18T09:00:00Z" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .doctor.timestamp' <<<"$ddata")"
assert_eq "...and memory_cgroup defaulted to null when the status file has none" "null" \
  "$(jq -c '.fleet.nodes[] | select(.self) | .doctor.memory_cgroup' <<<"$ddata")"
assert_eq "...and memory_cgroup_accepted defaulted to false when the status file has none" "false" \
  "$(jq -c '.fleet.nodes[] | select(.self) | .doctor.memory_cgroup_accepted' <<<"$ddata")"

cat > "$d/.local/state/poetic-agents/.doctor-status.json" <<'JSON'
{"timestamp":"2026-08-19T09:00:00Z","verdict":"fail","fails":[],"warns":[],"skips":0,"memory_cgroup":"fail"}
JSON
run_publish "$d" NODE_NAME=nodeDoctor
ddata="$(data_of "$d")"
assert_eq "a populated memory_cgroup reaches the fleet self-row's doctor projection too" "fail" \
  "$(jq -r '.fleet.nodes[] | select(.self) | .doctor.memory_cgroup' <<<"$ddata")"

cat > "$d/.local/state/poetic-agents/.doctor-status.json" <<'JSON'
{"timestamp":"2026-08-19T09:05:00Z","verdict":"warn","fails":[],"warns":[],"skips":0,"memory_cgroup":"unbounded","memory_cgroup_accepted":true}
JSON
run_publish "$d" NODE_NAME=nodeDoctor
ddata="$(data_of "$d")"
assert_eq "a populated memory_cgroup_accepted reaches the fleet self-row's doctor projection too" "true" \
  "$(jq -c '.fleet.nodes[] | select(.self) | .doctor.memory_cgroup_accepted' <<<"$ddata")"

# token_expiry (agent-ops#694) rides through the same verbatim read as
# verdict/warns/timestamp above — no field-level plumbing of its own in
# this script, since the whole object is threaded through opaquely.
cat > "$d/.local/state/poetic-agents/.doctor-status.json" <<'JSON'
{"timestamp":"2026-08-18T09:00:00Z","verdict":"warn","fails":[],"warns":[],"skips":2,"token_expiry":{"expires_at":"2026-08-22T09:35:00Z","days_remaining":3}}
JSON
run_publish "$d" NODE_NAME=nodeDoctor
ddata="$(data_of "$d")"
assert_eq "token_expiry reaches the page verbatim too" "3" \
  "$(jq -r '.status.doctor.token_expiry.days_remaining' <<<"$ddata")"
assert_eq "  ... including its expiry timestamp" "2026-08-22T09:35:00Z" \
  "$(jq -r '.status.doctor.token_expiry.expires_at' <<<"$ddata")"

# --- The per-stage health verdict (agent-ops#662) ---------------------------
# lib/stage-health.sh's stage_health_write_status writes
# state_dir/.stage-health.json at the end of every cycle; this Publisher
# reads it rather than recomputing it, on the identical precedent just
# exercised above for status.doctor, and surfaces it as status.stage_health.
sh_home="$(new_home nodeStageHealth)"
run_publish "$sh_home" NODE_NAME=nodeStageHealth
shdata="$(data_of "$sh_home")"
assert_eq "with no stage-health file yet, status.stage_health is null" "null" \
  "$(jq -c '.status.stage_health' <<<"$shdata")"

cat > "$sh_home/.local/state/poetic-agents/.stage-health.json" <<'JSON'
{"computed_at":"2026-08-21T09:00:00Z","threshold":3,"idle_after_hours":48,"stages":{"coordinator":{"verdict":"failing","consecutive_failures":11,"last_success":"2026-08-21T01:00:00Z","last_detail":"coordinator was refused by the API before it could run"}}}
JSON
run_publish "$sh_home" NODE_NAME=nodeStageHealth
shdata="$(data_of "$sh_home")"
assert_eq "a written status file is read verbatim into status.stage_health" "failing" \
  "$(jq -r '.status.stage_health.stages.coordinator.verdict' <<<"$shdata")"
assert_eq "its consecutive-failure count reaches the page" "11" \
  "$(jq -r '.status.stage_health.stages.coordinator.consecutive_failures' <<<"$shdata")"
assert_eq "and its last_detail" "coordinator was refused by the API before it could run" \
  "$(jq -r '.status.stage_health.stages.coordinator.last_detail' <<<"$shdata")"

# --- The review pipeline's own symmetric verdict (agent-ops#996) -----------
# review-cycle.sh's own cleanup writes state_dir/.review-stage-health.json,
# on the identical shape and precedent as .stage-health.json above; this
# Publisher reads it rather than recomputing it and surfaces it as its own
# status.review_stage_health field — never merged into status.stage_health,
# so a node running only one of the two pipelines reports null for the
# other truthfully.
assert_eq "with no review-stage-health file yet, status.review_stage_health is null" "null" \
  "$(jq -c '.status.review_stage_health' <<<"$shdata")"

cat > "$sh_home/.local/state/poetic-agents/.review-stage-health.json" <<'JSON'
{"computed_at":"2026-08-21T09:00:00Z","threshold":3,"idle_after_hours":48,"stages":{"project-reviewer":{"verdict":"failing","consecutive_failures":4,"last_success":"2026-08-20T09:00:00Z","last_detail":"reviewer exited 1"}}}
JSON
run_publish "$sh_home" NODE_NAME=nodeStageHealth
shdata="$(data_of "$sh_home")"
assert_eq "a written review-stage-health file is read verbatim into status.review_stage_health" "failing" \
  "$(jq -r '.status.review_stage_health.stages."project-reviewer".verdict' <<<"$shdata")"
assert_eq "its consecutive-failure count reaches the page" "4" \
  "$(jq -r '.status.review_stage_health.stages."project-reviewer".consecutive_failures' <<<"$shdata")"
assert_eq "and its last_detail" "reviewer exited 1" \
  "$(jq -r '.status.review_stage_health.stages."project-reviewer".last_detail' <<<"$shdata")"
assert_eq "  ... never conflated with status.stage_health, still present alongside it" "failing" \
  "$(jq -r '.status.stage_health.stages.coordinator.verdict' <<<"$shdata")"

# --- The merge-budget row (D18 issue #574, PR #671 review) ------------------
# landings.budget is sourced from the event log's own landing-armed/
# merge-budget-hold/merge-budget-frozen entries, never recomputed, so its
# correctness lives entirely in the digest's own jq — exercised here against
# real timestamps rather than the hand-built fixtures test/dashboard-render.
# test.sh renders, which only ever prove index.html draws whatever budget
# array it is handed.
mb="$(new_home nodeBudget)"
mb_now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
mb_fresh="$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%SZ)"
mb_stale="$(date -u -d '-30 hours' +%Y-%m-%dT%H:%M:%SZ)"
mb_ancient="$(date -u -d '-48 hours' +%Y-%m-%dT%H:%M:%SZ)"
{
  # An unlimited (cap 0) repository: merge_budget_decide never counts a zero
  # cap, so both landing-armed events carry count:null. consumed must still
  # read 2, the plain count of landings this window, not 0.
  printf '{"ts":"%s","event":"landing-armed","repo":"acme/unlimited","cap":0,"count":null,"pr_url":"https://github.com/acme/unlimited/pull/1"}\n' "$mb_fresh"
  printf '{"ts":"%s","event":"landing-armed","repo":"acme/unlimited","cap":0,"count":null,"pr_url":"https://github.com/acme/unlimited/pull/2"}\n' "$mb_now"
  # An ok row whose own landing-armed event has aged out of the digest
  # window: the count it read has already rolled off the governor's rolling
  # 24h clock exactly like a stale hold's, so it must reset to unmeasured
  # rather than carrying a 5-day-old count forward as though it were current.
  printf '{"ts":"%s","event":"landing-armed","repo":"acme/okstale","cap":8,"count":7,"pr_url":"https://github.com/acme/okstale/pull/3"}\n' "$mb_stale"
  # A hold whose own event has aged out of the digest window: the count it
  # read has already rolled off the governor's rolling 24h clock, so it must
  # read back as ok with nothing measured, not as a still-currently-held
  # repository sitting at its old cap.
  printf '{"ts":"%s","event":"merge-budget-hold","repo":"acme/heldstale","cap":8,"count":8,"waiting_backlog":{"number":99,"url":"https://github.com/acme/heldstale/pull/99","created_at":"%s"}}\n' "$mb_stale" "$mb_stale"
  # A hold whose own event is still inside the window: stays held, and
  # carries as_of for the page to render its age.
  printf '{"ts":"%s","event":"merge-budget-hold","repo":"acme/heldfresh","cap":8,"count":8,"waiting_backlog":null}\n' "$mb_fresh"
  # A freeze twice the window's own age: a freeze is never aged back by time
  # alone, only by a human clearing the fleet flag, so it must still read
  # frozen.
  printf '{"ts":"%s","event":"merge-budget-frozen","repo":"acme/frozenold","cap":1,"count":3,"reason":"counting anomaly: 3 landed > 1 cap","waiting_backlog":null}\n' "$mb_ancient"
} > "$mb/.local/state/poetic-agents/log.jsonl"

run_publish "$mb"
mbdata="$(data_of "$mb")"
budget_row() { jq -c --arg r "$1" '.landings.budget[] | select(.repo == $r)' <<<"$mbdata"; }

assert_eq "an unlimited repository's consumed counts this window's own landing-armed events, not merge_budget_decide's null count" \
  "2" "$(budget_row acme/unlimited | jq -r '.consumed')"
assert_eq "  ... and still reads unlimited" "true" \
  "$(budget_row acme/unlimited | jq -r '.unlimited')"

assert_eq "an ok row whose event has aged out of the digest window stays ok" \
  "ok" "$(budget_row acme/okstale | jq -r '.status')"
assert_eq "  ... with its stale count reset to unmeasured, not carried forward" \
  "0" "$(budget_row acme/okstale | jq -r '.consumed')"
assert_eq "  ... and remaining reset to the full cap" \
  "8" "$(budget_row acme/okstale | jq -r '.remaining')"
assert_eq "  ... and no as_of, since it now reads like gate 5 was never reached" \
  "null" "$(budget_row acme/okstale | jq -r '.as_of')"

assert_eq "a hold whose event has aged out of the digest window reads back as ok" \
  "ok" "$(budget_row acme/heldstale | jq -r '.status')"
assert_eq "  ... with its stale count reset to unmeasured, not carried forward" \
  "0" "$(budget_row acme/heldstale | jq -r '.consumed')"
assert_eq "  ... and remaining reset to the full cap" \
  "8" "$(budget_row acme/heldstale | jq -r '.remaining')"

assert_eq "a hold whose event is still inside the digest window stays held" \
  "held" "$(budget_row acme/heldfresh | jq -r '.status')"
assert_eq "  ... and carries as_of so the page can render its own age" \
  "$mb_fresh" "$(budget_row acme/heldfresh | jq -r '.as_of')"

assert_eq "a freeze twice the digest window's own age is never aged back" \
  "frozen" "$(budget_row acme/frozenold | jq -r '.status')"
assert_eq "  ... carrying as_of even well outside the window" \
  "$mb_ancient" "$(budget_row acme/frozenold | jq -r '.as_of')"

# --- Revert rate by repository (D18 issue #579) -----------------------------
# revert_rate is a fleet-wide union over revert-rate.jsonl (never rotated,
# replicated exactly like log.jsonl — lib/fleet.sh's fleet_logs), reduced to
# the newest row per repository across every node, and joined against
# config.repos so a repository with no publish yet still gets a bare
# `{repo}` row rather than vanishing, so the row count is config.json's own
# repository count (REPO_COUNT, read back at the head of this file) rather
# than a number written down here.
rr="$(new_home nodeRevertRate)"
rr_old="$(date -u -d '-2 days' +%Y-%m-%dT%H:%M:%SZ)"
rr_new="$(date -u -d '-1 hours' +%Y-%m-%dT%H:%M:%SZ)"
{
  printf '{"ts":"%s","node":"node-a","event":"revert-rate","repo":"Pullwright/agent-ops","window_days":14,"rolling":{"n":5,"reverts":1,"follow_up_fixes":0,"rate":null,"insufficient_samples":true,"min_samples":10},"cumulative":{"n":10,"reverts":1,"follow_up_fixes":0,"rate":0.1},"baseline":{"n":120,"reverts":0,"follow_up_fixes":106,"rate":0.883},"above_baseline":false}\n' "$rr_old"
  printf '{"ts":"%s","node":"node-b","event":"revert-rate","repo":"Pullwright/agent-ops","window_days":14,"rolling":{"n":12,"reverts":0,"follow_up_fixes":3,"rate":0.25,"insufficient_samples":false,"min_samples":10},"cumulative":{"n":40,"reverts":0,"follow_up_fixes":15,"rate":0.375},"baseline":{"n":120,"reverts":0,"follow_up_fixes":106,"rate":0.883},"above_baseline":false}\n' "$rr_new"
} > "$rr/.local/state/poetic-agents/revert-rate.jsonl"

run_publish "$rr"
rrdata="$(data_of "$rr")"
rr_row() { jq -c --arg r "$1" '.revert_rate[] | select(.repo == $r)' <<<"$rrdata"; }

assert_eq "one row per configured repository" "$REPO_COUNT" "$(jq '.revert_rate | length' <<<"$rrdata")"
assert_eq "the newest row per repository wins, across nodes, by its own ts" \
  "node-b" "$(rr_row "Pullwright/agent-ops" | jq -r '.node')"
assert_eq "  ... carrying that row's own rolling n" \
  "12" "$(rr_row "Pullwright/agent-ops" | jq -r '.rolling.n')"
assert_eq "  ... not the older row's" \
  "5" "$(jq -r --arg r "Pullwright/agent-ops" 'select(.repo == $r and .node == "node-a") | .rolling.n' "$rr/.local/state/poetic-agents/revert-rate.jsonl")"
assert_eq "a repository with no revert-rate row yet still appears" \
  "1" "$(jq -c '[.revert_rate[] | select(.repo == "Poetic-Poems/poetic")] | length' <<<"$rrdata")"
assert_eq "  ... with nothing but its own slug" \
  "true" "$(rr_row "Poetic-Poems/poetic" | jq 'keys == ["repo"]')"

# --- Counting what fromjson? // empty silently drops (agent-ops#794) ----------
# A NUL run the launcher hasn't reached yet (a peer not yet upgraded, or a race
# between its repair and this read), or any other line malformed for some other
# reason, is dropped by `fromjson? // empty` without a trace — until now. Both
# reads that union a never-rotated log (log.jsonl via read_events, revert-
# rate.jsonl below it) count what they drop and carry it as `log_repair` so a
# human reading the page can tell "the log is short" from "nothing happened".
dlg="$(new_home nodeDroppedLog)"
{
  printf '{"ts":"2026-08-08T16:36:00Z","node":"node-a","event":"cycle-start","cycle":"20260808T163600Z-node-a"}\n'
  printf 'not valid json at all\n'
  printf '{"ts":"2026-08-08T16:37:00Z","node":"node-a","event":"cycle-end","cycle":"20260808T163600Z-node-a"}\n'
} > "$dlg/.local/state/poetic-agents/log.jsonl"
run_publish "$dlg"
dlgdata="$(data_of "$dlg")"
assert_eq "one unparseable log.jsonl line is counted, not silently dropped" \
  "1" "$(jq -r '.log_repair.dropped_log_lines' <<<"$dlgdata")"
assert_eq "the valid events around it still reach the log tail (start)" \
  "1" "$(jq -c '[.log_tail[] | select(.event == "cycle-start")] | length' <<<"$dlgdata")"
assert_eq "  ... and (end)" \
  "1" "$(jq -c '[.log_tail[] | select(.event == "cycle-end")] | length' <<<"$dlgdata")"
assert_eq "revert-rate.jsonl's own count is independent and reads zero here" \
  "0" "$(jq -r '.log_repair.dropped_revert_rate_lines' <<<"$dlgdata")"

drr="$(new_home nodeDroppedRevertRate)"
{
  printf '{"ts":"%s","node":"node-a","event":"revert-rate","repo":"Pullwright/agent-ops","window_days":14,"rolling":{"n":1,"reverts":0,"follow_up_fixes":0,"rate":null,"insufficient_samples":true,"min_samples":10},"cumulative":{"n":1,"reverts":0,"follow_up_fixes":0,"rate":0},"baseline":{"n":1,"reverts":0,"follow_up_fixes":1,"rate":1},"above_baseline":false}\n' "$rr_new"
  printf 'garbage, not a revert-rate row\n'
} > "$drr/.local/state/poetic-agents/revert-rate.jsonl"
run_publish "$drr"
drrdata="$(data_of "$drr")"
assert_eq "one unparseable revert-rate.jsonl line is counted" \
  "1" "$(jq -r '.log_repair.dropped_revert_rate_lines' <<<"$drrdata")"
assert_eq "log.jsonl's own count is independent and reads zero here" \
  "0" "$(jq -r '.log_repair.dropped_log_lines' <<<"$drrdata")"
assert_eq "the valid revert-rate row still reaches the page" \
  "1" "$(jq -c '[.revert_rate[] | select(.repo == "Pullwright/agent-ops" and .node == "node-a")] | length' <<<"$drrdata")"

# A clean window on both reads shows zero, not merely nothing.
assert_eq "a clean log.jsonl reads zero dropped lines" \
  "0" "$(jq -r '.log_repair.dropped_log_lines' <<<"$rrdata")"
assert_eq "a clean revert-rate.jsonl reads zero dropped lines" \
  "0" "$(jq -r '.log_repair.dropped_revert_rate_lines' <<<"$rrdata")"

# --- The no-op short-circuit (#787) ----------------------------------------------
# The heartbeat asks for a publish every five seconds. Before this, every one of
# those rebuilt the whole payload from cold — 18.1s per tick against a 5-second
# budget, ~14 byte-identical 1.45 MB writes per window, a core per idle node.
# What follows is the rule that makes an idle tick free, and the two properties
# that keep it from becoming the stale-page failure lib/noop-skip.sh warns about.
np="$(new_home nodeNoop)"
np_state="$np/.local/state/poetic-agents"
np_data="$np_state/dashboard/data.js"
make_cycle "$np" "${today_day}T090000Z-nodeNoop-1" 1 model-a

np_publish() { env HOME="$np" NODE_NAME=nodeNoop "$PUBLISH" --no-github 2>&1; }

out="$(np_publish)"
assert_eq "the first publish writes the page" "1" \
  "$(grep -c 'publish-dashboard: wrote' <<<"$out")"

# The page's own mtime is the assertion that matters: "skipped" has to mean the
# file was not rewritten, not merely that the same bytes were written again.
before_mtime="$(stat -c %Y "$np_data")"
before_bytes="$(wc -c < "$np_data")"
out="$(np_publish)"
assert_eq "a second tick over unchanged state prints nothing" "" "$out"
assert_eq "  ... and leaves the page untouched" \
  "$before_mtime" "$(stat -c %Y "$np_data")"
assert_eq "  ... byte for byte" "$before_bytes" "$(wc -c < "$np_data")"

np_publish >/dev/null
np_publish >/dev/null

# A new event is a changed input, so the next tick must rebuild — and say how
# many ticks it skipped on the way, which is the only place that number shows.
printf '{"ts":"%s","cycle":"%sT090000Z-nodeNoop-1","node":"nodeNoop","event":"pr-raised","repo":"Poetic-Poems/poetic","pr_url":"https://github.com/Poetic-Poems/poetic/pull/9"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$today_day" >> "$np_state/log.jsonl"
out="$(np_publish)"
assert_eq "a new event rebuilds" "1" "$(grep -c 'publish-dashboard: wrote' <<<"$out")"
assert_eq "  ... reporting the ticks it skipped first" "1" \
  "$(grep -c 'after 3 no-op tick(s)' <<<"$out")"
out="$(np_publish)"
assert_eq "  ... and the count resets, so the next rebuild is not cumulative" "" "$out"

# --- The fingerprint must not count what the Publisher itself writes -----------
# The short-circuit above shipped inert and stayed that way, because the state
# dir it was tested against never held `.image-drift-cache.json`. On a real node
# every publish rewrites that file — normally with byte-identical content, since
# it is a TTL cache — and the fingerprint keyed on size and mtime, so every tick
# saw a changed input and rebuilt. Nothing skipped, on any node, ever.
#
# It went unseen because the *symptom* was the old behaviour: a page that is
# always fresh and a Publisher that always runs. It only became visible once
# #799 paced the launcher off the measured cost of a tick, at which point the
# permanent 20s ticks turned into 178-445s backoffs and the dashboard went 12
# minutes stale.
#
# So these four assertions are about provenance, not about drift: an input that
# the Publisher writes as a side effect of publishing cannot be allowed to
# invalidate its own fingerprint, and a directory mtime — which moves whenever
# any file inside it is replaced — is the same hazard one level up.
np_drift="$np_state/.image-drift-cache.json"
printf '{"ok":true,"commit":"deadbee","created":"%s"}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$np_drift"
np_publish >/dev/null   # a rebuild that takes the drift cache into the fingerprint

touch "$np_drift"
out="$(np_publish)"
assert_eq "a cache rewrite that moves only its mtime still skips" "" "$out"

touch "$np_state/cycles" "$np_state"
out="$(np_publish)"
assert_eq "a directory mtime moved by replacing a file inside it still skips" "" "$out"

# The other half: pruning it outright would also make these pass, and would be
# wrong. A node that has drifted off its image must still be able to say so.
printf '{"ok":false,"commit":"deadbee","created":"%s"}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$np_drift"
out="$(np_publish)"
assert_eq "but a drift verdict that actually changed rebuilds" "1" \
  "$(grep -c 'publish-dashboard: wrote' <<<"$out")"
out="$(np_publish)"
assert_eq "  ... and settles back to skipping" "" "$out"

# --- ... and the same for every other thing that behaves that way (#803) -------
# The four assertions above passed while the short-circuit was still completely
# inert on every real node, because they fixed the one file caught in the act.
# `.image-drift-cache.json` was not special: `fleet-cache/*.json` is rewritten
# on a ~90-second timer with byte-identical content, which on its own meant no
# tick could ever skip, and `state-sync.log`, `doctor.log` and
# `tech-debt-archive.log` grow continuously while the Publisher never reads
# any of them.
#
# So this asserts the *class* rather than another instance: nothing the
# Publisher does not read may move the fingerprint, and nothing it does read may
# move it by being rewritten with the content it already had.
np_fc="$np_state/fleet-cache"
mkdir -p "$np_fc"
printf '{"disabled":false}'  > "$np_fc/disabled.json"
printf '{"limit":null}'      > "$np_fc/limit.json"
printf 'stale error text'    > "$np_fc/limit.json.err"
printf 'sync log line\n'     > "$np_state/state-sync.log"
printf 'doctor log line\n'   > "$np_state/doctor.log"
printf 'archive log line\n'  > "$np_state/tech-debt-archive.log"
printf '{"ok":true}'         > "$np_state/.doctor-status.json"
np_publish >/dev/null   # a rebuild that takes them all into the fingerprint

# Rewritten with exactly what they already said — the 90-second timer.
for f in "$np_fc"/*.json "$np_state/.doctor-status.json"; do
  cp -p "$f" "$f.same" && cat "$f.same" > "$f" && rm -f "$f.same"
  touch "$f"
done
out="$(np_publish)"
assert_eq "caches rewritten with identical content do not move the fingerprint" "" "$out"

# Logs the Publisher never reads, growing as their own cron entries append.
printf 'more sync\n'  >> "$np_state/state-sync.log"
printf 'more doctor\n' >> "$np_state/doctor.log"
printf 'more archive\n' >> "$np_state/tech-debt-archive.log"
printf 'more error'    >> "$np_fc/limit.json.err"
out="$(np_publish)"
assert_eq "logs and error sidecars the Publisher never reads do not move it" "" "$out"

# The other direction, again: these are inputs, not noise. What they *say*
# still has to rebuild, or this has traded a wasted rebuild for a stale page.
printf '{"limit":{"per_hour":3}}' > "$np_fc/limit.json"
out="$(np_publish)"
assert_eq "but a fleet-cache verdict that actually changed rebuilds" "1" \
  "$(grep -c 'publish-dashboard: wrote' <<<"$out")"
out="$(np_publish)"
assert_eq "  ... and settles back to skipping" "" "$out"

# A fingerprint match is not on its own a reason to skip: with no page on disk
# there is nothing to leave standing. This is the first-run case and the
# deliberately-failed-assemble case, which leaves the previous data.js in place.
rm -f "$np_data"
out="$(np_publish)"
assert_eq "a missing page rebuilds even when the fingerprint matches" "1" \
  "$(grep -c 'publish-dashboard: wrote' <<<"$out")"

# The safety net. lib/noop-skip.sh's warning is that a fingerprint missing an
# input stalls the pipeline silently; here a GitHub tick rebuilds unconditionally,
# so the worst a wrong fingerprint can do is hold a stale page until the next one
# — at least about five minutes (LAUNCHER_GITHUB_MAX_AGE, the floor on the
# launcher's due age), which is the cadence the dashboard published at before
# the sub-minute heartbeat existed (#26).
np_publish >/dev/null
np_fail_gh="$tmp_dir/np-gh-stub"; printf '#!/usr/bin/env bash\nexit 1\n' > "$np_fail_gh"; chmod +x "$np_fail_gh"
before_mtime="$(stat -c %Y "$np_data")"
out="$(env HOME="$np" NODE_NAME=nodeNoop DASHBOARD_GH_CMD="$np_fail_gh" "$PUBLISH" 2>&1)"
assert_eq "a GitHub tick never skips, whatever the fingerprint says" "1" \
  "$(grep -c 'publish-dashboard: wrote' <<<"$out")"
assert_eq "  ... and it does rewrite the page" "1" \
  "$(( $(stat -c %Y "$np_data") >= before_mtime ))"

# ... and the tick after it skips again, which is the proof that the caches a
# GitHub tick writes under the state dir are inside the fingerprint rather than
# a permanent reason to rebuild.
out="$(np_publish)"
assert_eq "the tick after a GitHub tick skips again" "" "$out"

# --- The tiered publish (#798) -------------------------------------------------
# A publish rebuilt the fleet's whole history every tick — every roll-up and
# every cycle in the window — to produce a page whose only moving part was the
# cycle actually running. At 15.8s a tick, against the launcher's 1:9 duty
# cycle, that left the page two and a half minutes behind the pipeline it
# exists to show.
#
# So a tick now comes in two kinds. A *full* build is what it always was, and is
# what every GitHub tick runs. A *fast* build recomputes only what moves —
# status, the cycle window, the log tail, the fleet — and carries the history
# roll-ups forward from the last full payload. What follows checks that the
# carry-forward is real, that the volatile half is genuinely fresh, that a
# missing cache degrades to a full build rather than to a blank page, and that
# the per-cycle cache is both used and invalidated.
f798="$(new_home nodeF)"
f798_state="$f798/.local/state/poetic-agents"
for _n in 1 2 3 4 5; do
  make_cycle "$f798" "${today_day}T10000${_n}Z-$_n" "0.1$_n" model-t
done

run_publish_fast() {  # run_publish_fast <home> [env assignments…]
  local home="$1"; shift
  env HOME="$home" "$@" "$PUBLISH" --no-github --fast >/dev/null 2>&1
}
# Every publish below is about what a *build* produces, so each one drops the
# fingerprint first. Without that the no-op short-circuit (#787) quite correctly
# skips — the fixture stops moving between assertions — and every one of these
# would read the page the previous assertion left behind, passing or failing on
# a build that never ran.
b798()      { rm -f "$f798_state/.dashboard-fingerprint"; run_publish      "$f798"; }
b798_fast() { rm -f "$f798_state/.dashboard-fingerprint"; run_publish_fast "$f798"; }

b798
full798="$(data_of "$f798")"
assert_eq "a full build leaves a payload for the fast builds to carry forward" "1" \
  "$(( $(wc -c < "$f798_state/.dashboard-payload" 2>/dev/null || echo 0) > 0 ))"
assert_eq "and the cycle window is cached per cycle" "1" \
  "$(( $(find "$f798_state/.dashboard-cycle-cache" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l) >= 5 ))"

# The carried-forward half. `counts` alone is about a third of a full publish,
# and a fast build must neither pay for it nor lose it.
sleep 1   # generated_at has one-second resolution and must be seen to move
b798_fast
fast798="$(data_of "$f798")"
# `constraint` (D21, issue #609) is in this set for a second reason besides
# its cost: it is the only roll-up needing a second fleet-wide log union
# (review-log.jsonl), so a fast build that recomputed it would pay that read
# twice per tick for a value it does not even publish.
for _k in counts blocked void landings decisions config github_budget constraint \
          fleet_sizing spend_fate turns_per_landed_item; do
  assert_eq "a fast build carries .$_k forward unchanged" \
    "$(jq -Sc ".$_k" <<<"$full798")" "$(jq -Sc ".$_k" <<<"$fast798")"
done
assert_eq "  ... and the carried-forward constraint is a real statement, not a null placeholder" \
  "true" "$(jq -r '.constraint | type == "object" and has("sentence") and has("candidates")' <<<"$fast798")"
# fleet_sizing/spend_fate/turns_per_landed_item (D21/D14, issue #612): the
# same FULL-only, carry-forward-on-a-fast-tick treatment as constraint above,
# for the identical reason — each needs a full-history fold this fixture's
# full build already paid for once.
assert_eq "  ... fleet_sizing is a real statement too, not a null placeholder" \
  "true" "$(jq -r '.fleet_sizing | type == "object" and has("sentence") and has("by_node")' <<<"$fast798")"
assert_eq "  ... spend_fate is a real account too, not a null placeholder" \
  "true" "$(jq -r '.spend_fate | type == "object" and has("by_fate") and has("reconciled")' <<<"$fast798")"
assert_eq "  ... turns_per_landed_item is a real report too, not a null placeholder" \
  "true" "$(jq -r '.turns_per_landed_item | type == "object" and has("by_stage_model")' <<<"$fast798")"
assert_eq "and is not merely the old page: generated_at moves" "1" \
  "$([[ "$(jq -r .generated_at <<<"$fast798")" > "$(jq -r .generated_at <<<"$full798")" ]] && echo 1 || echo 0)"

# The point of the whole exercise: a cycle advancing has to reach the page on a
# fast tick. This is #798's acceptance bullet, and the thing a cheaper publish
# could most easily lose.
make_cycle "$f798" "${today_day}T100099Z-99" 0.99 model-t
b798_fast
assert_contains "a cycle that advanced shows up on a fast build" \
  "${today_day}T100099Z-99" "$(jq -r '[.cycles[].id] | join(" ")' <<<"$(data_of "$f798")")"

# The per-cycle cache is genuinely read, not merely written: a sentinel planted
# in one unchanged cycle's entry survives the next build, and nothing else could
# put it on the page.
_sent="${today_day}T100001Z-1"
printf '{"id":"%s","sentinel":true}' "$_sent" > "$f798_state/.dashboard-cycle-cache/$_sent.json"
b798_fast
assert_eq "an unchanged cycle is served from the cache, not rebuilt" "true" \
  "$(jq -r --arg id "$_sent" '.cycles[] | select(.id == $id) | .sentinel // false' <<<"$(data_of "$f798")")"

# ...and is invalidated the moment that cycle's own transcript moves, or the
# cache would be a way to pin a stale cycle on the page for ever.
make_cycle "$f798" "$_sent" 0.42 model-t "moved along"
b798_fast
assert_eq "a cycle whose transcript moved is rebuilt, sentinel gone" "false" \
  "$(jq -r --arg id "$_sent" '.cycles[] | select(.id == $id) | .sentinel // false' <<<"$(data_of "$f798")")"

# A fast build with nothing to carry forward is a full build, not a blank one.
# The failure this guards is silent: merging over a missing cache would publish
# a page with every history panel empty and nothing to say so.
rm -f "$f798_state/.dashboard-payload"
b798_fast
assert_eq "a fast build with no payload cache degrades to a full build" "object" \
  "$(jq -r '.counts | type' <<<"$(data_of "$f798")")"
assert_eq "and writes the cache back for the next one" "1" \
  "$(( $(wc -c < "$f798_state/.dashboard-payload" 2>/dev/null || echo 0) > 0 ))"

# The bound #798 asks for. Counted in jq invocations rather than seconds, which
# is what keeps it meaningful on a loaded CI box.
#
# The threshold is deliberately well short of the production ratio. This fixture
# has six cycles, no peers and no GitHub, so the roll-ups a fast build skips are
# nearly free here; on a real node the same skip is 15.8s against 4.4s. What
# this can still catch — and the only regression that matters — is one of the
# gated regions being taken back out of `if (( FULL ))`, which would pull the
# fast count straight back up to the full one.
_c_full="$tmp_dir/jq-full-798"; _c_fast="$tmp_dir/jq-fast-798"
: > "$_c_full"; : > "$_c_fast"
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() { printf 'x\n' >> "${JQ_COUNT_FILE:?}"; command jq "$@"; }
  export -f jq
  rm -f "$f798_state/.dashboard-fingerprint"
  env HOME="$f798" JQ_COUNT_FILE="$_c_full" "$PUBLISH" --no-github >/dev/null 2>&1
)
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() { printf 'x\n' >> "${JQ_COUNT_FILE:?}"; command jq "$@"; }
  export -f jq
  rm -f "$f798_state/.dashboard-fingerprint"
  env HOME="$f798" JQ_COUNT_FILE="$_c_fast" "$PUBLISH" --no-github --fast >/dev/null 2>&1
)
_n_full="$(wc -l < "$_c_full")"; _n_fast="$(wc -l < "$_c_fast")"
printf '# tiered publish: full %s jq invocations, fast %s\n' "$_n_full" "$_n_fast"
assert_eq "a fast build costs materially less than a full one" "1" \
  "$(( _n_fast * 3 < _n_full * 2 ))"

# --- The cycle-id window itself is cached too (#993) ------------------------
# #798's per-cycle cache above still has to be told *which* ids belong in the
# window before it renders anything; building that list used to cost a full
# re-glob of cycles_dir (and every peer's) on every tick regardless of
# whether anything in it had moved. `.dashboard-cyclerows-cache/` fixes that,
# keyed on the local and each peer's `cycles/` directory mtime plus the union
# log's own size and mtime.
cr="$(new_home nodeCR)"
cr_state="$cr/.local/state/poetic-agents"
cr_rows="$cr_state/.dashboard-cyclerows-cache/rows"
for _n in 1 2 3 4 5; do
  make_cycle "$cr" "${today_day}T12000${_n}Z-cr$_n" "0.0$_n" model-cr
done

b_cr()      { rm -f "$cr_state/.dashboard-fingerprint"; run_publish      "$cr"; }
b_cr_fast() { rm -f "$cr_state/.dashboard-fingerprint"; run_publish_fast "$cr"; }

b_cr
assert_eq "a full build leaves the row window cached" "1" \
  "$(( $(wc -c < "$cr_rows" 2>/dev/null || echo 0) > 0 ))"
assert_eq "and every cycle is in it" "5" \
  "$(jq -r '.cycles | length' <<<"$(data_of "$cr")")"

# Genuinely read, not merely written: drop one real cycle's row from the
# cache by hand — nothing a fresh glob could ever produce, since that
# cycle's directory is still on disk — and confirm an unchanged tick serves
# the doctored list rather than rebuilding it from scratch.
_cr3="${today_day}T120003Z-cr3"
grep -v "^$_cr3"$'\t' "$cr_rows" > "$tmp_dir/cr-rows-trimmed"
cp "$tmp_dir/cr-rows-trimmed" "$cr_rows"
b_cr_fast
assert_eq "an unchanged tick serves the row window from cache, not a fresh glob" "4" \
  "$(jq -r '.cycles | length' <<<"$(data_of "$cr")")"

# ...and a new local cycle directory invalidates it (acceptance criterion 2):
# creating it moves cycles_dir's own mtime, which is exactly the signal the
# cache key reads.
make_cycle "$cr" "${today_day}T120009Z-cr9" 0.09 model-cr
b_cr_fast
assert_eq "a new local cycle directory invalidates the row cache" "1" \
  "$(jq -r --arg id "$_cr3" '[.cycles[] | select(.id == $id)] | length' <<<"$(data_of "$cr")")"

# ...and so does a peer's `cycles/` directory gaining an entry (acceptance
# criterion 2's other half) — the same materialised-peer shape the fleet
# view fixture above uses.
b_cr >/dev/null   # re-prime the cache cleanly with today's six cycles
_cr1="${today_day}T120001Z-cr1"
grep -v "^$_cr1"$'\t' "$cr_rows" > "$tmp_dir/cr-rows-trimmed2"
cp "$tmp_dir/cr-rows-trimmed2" "$cr_rows"
cr_peer="$cr/.cache/poetic-agents/workspaces/.agent-ops-peers/peerCR"
mkdir -p "$cr_peer/cycles/${today_day}T120099Z-peercr"
printf '{"node":"peerCR","role":"active","ts":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  > "$cr_peer/heartbeat.json"
: > "$cr_peer/log.jsonl"
b_cr_fast
assert_eq "a new peer cycle directory invalidates the row cache" "1" \
  "$(jq -r --arg id "$_cr1" '[.cycles[] | select(.id == $id)] | length' <<<"$(data_of "$cr")")"

# ...and so does the union log alone (acceptance criterion 3): a cycle id
# known only from an event, with no cycles/ directory of its own, still has
# to reach the window on the next tick.
b_cr >/dev/null   # re-prime again, now with the peer's cycle counted too
_cr2="${today_day}T120002Z-cr2"
grep -v "^$_cr2"$'\t' "$cr_rows" > "$tmp_dir/cr-rows-trimmed3"
cp "$tmp_dir/cr-rows-trimmed3" "$cr_rows"
_cr_evonly="${today_day}T120098Z-evonly-cr"
printf '{"ts":"%s","cycle":"%s","node":"nodeCR","event":"cycle-start"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_cr_evonly" >> "$cr_state/log.jsonl"
b_cr_fast
cr_data="$(data_of "$cr")"
assert_eq "a union-log-only cycle id reaches the window" "1" \
  "$(jq -r --arg id "$_cr_evonly" '[.cycles[] | select(.id == $id)] | length' <<<"$cr_data")"
assert_eq "  ... which also proves the log-only change invalidated the cache" "1" \
  "$(jq -r --arg id "$_cr2" '[.cycles[] | select(.id == $id)] | length' <<<"$cr_data")"

# --- A failed rows copy removes both cache files rather than leaving a key
# that vouches for stale/partial rows (agent-ops#1760) ----------------------
crf="$(new_home nodeCRFail)"
crf_state="$crf/.local/state/poetic-agents"
crf_rows="$crf_state/.dashboard-cyclerows-cache/rows"
crf_key="$crf_state/.dashboard-cyclerows-cache/key"
make_cycle "$crf" "${today_day}T140001Z-crf1" 0.11 model-crf

rm -f "$crf_state/.dashboard-fingerprint"; run_publish "$crf" >/dev/null
assert_eq "a full build leaves the row window cached (crf)" "1" \
  "$(( $(wc -c < "$crf_rows" 2>/dev/null || echo 0) > 0 ))"

# Make the rows file itself unwritable — its containing directory stays
# writable, so the cleanup this forces still has permission to remove it —
# and add a new cycle to move the key, so this tick's miss branch actually
# runs and its own `cp` fails.
chmod 000 "$crf_rows"
make_cycle "$crf" "${today_day}T140002Z-crf2" 0.12 model-crf
rm -f "$crf_state/.dashboard-fingerprint"; run_publish_fast "$crf" >/dev/null 2>&1

assert_eq "a failed rows copy leaves no rows cache file behind" "0" \
  "$( [[ -e "$crf_rows" ]] && echo 1 || echo 0 )"
assert_eq "...nor a key file vouching for it" "0" \
  "$( [[ -e "$crf_key" ]] && echo 1 || echo 0 )"

# The following tick must rebuild from a fresh glob rather than ever serving
# what was left behind — proven by both cycles reaching the window, which a
# stale/partial cache (from before the fix, `crf1` alone) would have hidden.
rm -f "$crf_state/.dashboard-fingerprint"; run_publish_fast "$crf" >/dev/null 2>&1
assert_eq "the following tick rebuilds from a fresh glob" "2" \
  "$(jq -r '.cycles | length' <<<"$(data_of "$crf")")"

# --- --now pins every rolling window to a caller-chosen instant (agent-ops#957) --
# Without it, day_cut/today/recent_cut and the landing digest's in_window/
# stale() all read the real wall clock, so a test asserting against them has
# no way to say *when* it is running and must instead compute fixture
# timestamps as offsets from `date` at run time — precisely what let PR #685's
# fixed-calendar-date fixture pass its own checks and then fail, over 24h
# later, once the real clock carried its rolling window past them.
_now_bad_rc=0
env HOME="$tmp_dir/nodeNowBad" "$PUBLISH" --no-github --now "not-a-date" >/dev/null 2>&1 || _now_bad_rc=$?
assert_eq "an invalid --now exits non-zero rather than silently using it" "1" \
  "$(( _now_bad_rc != 0 ))"

now_n="$(new_home nodeNowCost)"
# One cycle on 2026-08-22, read back at three different pinned instants: 5
# days later (inside both the 60-day cost scan and "today" only at the
# earlier date), on its own calendar day (so today == the cycle's day), and
# 61 days later (outside COST_SCAN_DAYS entirely). None of this depends on
# when the test actually runs.
make_cycle "$now_n" "20260822T010000Z-nowcost" 1.5 model-now

run_publish_now "$now_n" "2026-08-27T00:00:00Z"
ndata="$(data_of "$now_n")"
assert_eq "--now pins day_cut: a cycle 5 days before it is inside the 60-day scan" \
  "1.5" "$(jq -r '.counts.by_day[] | select(.day=="20260822") | .usd' <<<"$ndata")"
assert_eq "--now pins today: 5 days later, spend_today_usd excludes the earlier cycle" \
  "0" "$(jq -r '.counts.spend_today_usd' <<<"$ndata")"

run_publish_now "$now_n" "2026-08-22T23:00:00Z"
ndata="$(data_of "$now_n")"
assert_eq "--now pins today: on the cycle's own calendar day, spend_today_usd includes it" \
  "1.5" "$(jq -r '.counts.spend_today_usd' <<<"$ndata")"

run_publish_now "$now_n" "2026-10-23T00:00:00Z"
ndata="$(data_of "$now_n")"
assert_eq "--now pins day_cut: 61 days later, the cycle has aged out of the 60-day scan" \
  "0" "$(jq -r '[.counts.by_day[] | select(.day=="20260822")] | length' <<<"$ndata")"

now_l="$(new_home nodeNowLanding)"
printf '{"ts":"2026-08-22T01:00:00Z","cycle":"c1","node":"nodeNowLanding","event":"landing-armed","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/1","source":"tech-debt","complexity":"low","method":"auto-merge"}\n' \
  > "$now_l/.local/state/poetic-agents/log.jsonl"

run_publish_now "$now_l" "2026-08-22T05:00:00Z"
ldata="$(data_of "$now_l")"
assert_eq "--now pins the landing digest: 4h after the arm, it is inside the 24h window" \
  "1" "$(jq -r '.landings.armed | length' <<<"$ldata")"

# Same unchanged fixture, only --now differs: this is the case the no-op
# short-circuit (#787) would defeat if --now were not part of its fingerprint
# — a page built for one pinned "now" quietly served forever after, however
# many later ticks pinned a different one.
run_publish_now "$now_l" "2026-08-24T05:00:00Z"
ldata="$(data_of "$now_l")"
assert_eq "changing only --now still rebuilds, even though nothing on disk moved" \
  "2026-08-24T05:00:00Z" "$(jq -r '.landings.generated_at' <<<"$ldata")"
assert_eq "--now pins the landing digest: 2 days after the arm, it has aged out of the 24h window" \
  "0" "$(jq -r '.landings.armed | length' <<<"$ldata")"

# --- The landing-refused digest carries the class field through (TD-PPagop-
#     26082823, issue #1017) ------------------------------------------------
# `dashboard/index.html`'s `byReason` groups on `.class`, but only if this
# script's own `refused` projection actually forwards the field from the raw
# `landing-refused` event into the digest — dropped silently here, the field
# would never reach the page no matter how correctly lib/landing.sh logs it.
now_lr="$(new_home nodeNowLandingRefused)"
printf '{"ts":"2026-08-22T01:00:00Z","cycle":"c1","node":"nodeNowLandingRefused","event":"landing-refused","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/2","class":"merge-queue-occupied","reason":"already in the merge queue"}\n{"ts":"2026-08-22T01:05:00Z","cycle":"c1","node":"nodeNowLandingRefused","event":"landing-refused","repo":"acme/widgets","pr_url":"https://github.com/acme/widgets/pull/3","reason":"kill-switch:merge_autonomy kill switch is engaged fleet-wide"}\n' \
  > "$now_lr/.local/state/poetic-agents/log.jsonl"

run_publish_now "$now_lr" "2026-08-22T05:00:00Z"
lrdata="$(data_of "$now_lr")"
assert_eq "the digest's own refused projection carries the class field through" \
  '"merge-queue-occupied"' \
  "$(jq -c '.landings.refused[] | select(.pr_url == "https://github.com/acme/widgets/pull/2") | .class' <<<"$lrdata")"
assert_eq "  ... and reads null, never omitted, for a refusal logged before the field existed" \
  "null" \
  "$(jq -c '.landings.refused[] | select(.pr_url == "https://github.com/acme/widgets/pull/3") | .class' <<<"$lrdata")"

# --- stamp.js: the client-visible fingerprint dashboard tabs poll (#1288) ------
# Before this, every open tab re-downloaded the whole multi-MB data.js on
# every refresh tick, unconditionally — roughly 45 GB/day per tab left open.
# stamp.js is the fix's entire client-visible surface: a few dozen bytes a tab
# can compare to know whether data.js is worth fetching at all. Checked
# directly here, rather than only through the SPA logic that reads it.
sp="$(new_home nodeStamp)"
sp_state="$sp/.local/state/poetic-agents"
sp_stamp="$sp_state/dashboard/stamp.js"
sp_fp_file="$sp_state/.dashboard-fingerprint"
make_cycle "$sp" "${today_day}T110000Z-1" 1 model-a

sp_publish() { env HOME="$sp" NODE_NAME=nodeStamp "$PUBLISH" --no-github >/dev/null 2>&1; }

sp_publish
assert_eq "the first publish writes a stamp beside data.js" "1" \
  "$(( $(wc -c < "$sp_stamp" 2>/dev/null || echo 0) > 0 ))"
sdata="$(stamp_of "$sp")"
assert_eq "the stamp carries a non-empty generated_at" "true" \
  "$(jq -r '.generated_at | (type == "string" and length > 0)' <<<"$sdata")"
assert_eq "  ... and a 64-hex-character fingerprint" "true" \
  "$(jq -r '.fingerprint | test("^[0-9a-f]{64}$")' <<<"$sdata")"
assert_eq "  ... which is exactly the no-op skip's own fingerprint" \
  "$(cat "$sp_fp_file")" "$(jq -r '.fingerprint' <<<"$sdata")"
assert_eq "  ... and agrees with data.js's own generated_at" \
  "$(jq -r '.generated_at' <<<"$(data_of "$sp")")" "$(jq -r '.generated_at' <<<"$sdata")"
# data.js carries its own copy of the same fingerprint (agent-ops#1300's
# review): index.html's first load reads its starting comparison value back
# out of data.js, not out of stamp.js, so the two must never disagree — see
# below for why a separate HTTP request for each could otherwise race.
assert_eq "  ... and data.js embeds that identical fingerprint too" \
  "$(jq -r '.fingerprint' <<<"$sdata")" "$(jq -r '.fingerprint' <<<"$(data_of "$sp")")"

# A no-op tick must leave the stamp exactly as it found it — the same proof
# the no-op skip's own test (above) holds data.js to: "skipped" means
# untouched, not "rewritten with the same bytes". A stale stamp a tab could
# poll forever without ever refetching would be a worse bug than the one this
# whole feature exists to fix.
before_mtime="$(stat -c %Y "$sp_stamp")"
before_stamp="$(cat "$sp_stamp")"
sp_publish
assert_eq "a no-op tick leaves the stamp untouched" \
  "$before_mtime" "$(stat -c %Y "$sp_stamp")"
assert_eq "  ... byte for byte" "$before_stamp" "$(cat "$sp_stamp")"

# A real change must move the fingerprint — the one field a tab actually
# compares before deciding whether to pay for data.js.
before_fp="$(jq -r '.fingerprint' <<<"$(stamp_of "$sp")")"
printf '{"ts":"%s","cycle":"%sT110000Z-1","node":"nodeStamp","event":"pr-raised","repo":"Poetic-Poems/poetic","pr_url":"https://github.com/Poetic-Poems/poetic/pull/1"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$today_day" >> "$sp_state/log.jsonl"
sp_publish
after_fp="$(jq -r '.fingerprint' <<<"$(stamp_of "$sp")")"
assert_eq "a real change moves the stamp's fingerprint" "1" \
  "$([[ "$before_fp" != "$after_fp" ]] && echo 1 || echo 0)"

# The page template itself must actually load the new sibling, or a tab would
# never poll it in the first place.
assert_contains "the copied page references stamp.js" \
  "stamp.js" "$(cat "$sp_state/dashboard/index.html")"

# --- a failed render's stamp must not read as "unchanged" (agent-ops#1300 review) --
# The no-op skip's own $fingerprint_file is already dropped on a failed
# render (tested above, "A window that failed to render..."), so the *next*
# tick always rebuilds. But between that drop and the next tick, an open tab
# is polling stamp.js against whatever *this* tick just published — and
# before this fix, that was still the real state hash. Unchanged state
# (the ordinary case: nothing about the fleet moved, only the render itself
# broke) means the same hash a healthy publish would have written, so a tab
# already holding that fingerprint would keep reading "unchanged" and never
# re-fetch the repaired page once the render started working again. The fix
# is a fallback to `$now_iso` — unique to the tick — whenever
# cycle_render_ok != true, mirroring the $fingerprint_file drop; distinguished
# here from a real hash by shape alone (a 64-hex digest vs. an ISO-8601
# instant), which needs no second publish and so cannot be timing-flaky.
sr="$(new_home nodeStampRenderFail)"
make_cycle "$sr" "${today_day}T113000Z-1" 1 model-a
(
  # shellcheck disable=SC2329  # invoked only via export -f, inherited by the $PUBLISH subprocess env execs — invisible to any static reader
  jq() {
    local _arg
    for _arg in "$@"; do [[ "$_arg" == "events_raw" ]] && return 126; done
    command jq "$@"
  }
  export -f jq
  env HOME="$sr" NODE_NAME=nodeSRF "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/stamp-render.err"
)
srdata="$(data_of "$sr")"
assert_eq "the render failure is confirmed (same mechanism as the render-fail test above)" \
  "false" "$(jq -r '.cycle_render.ok' <<<"$srdata")"
srsdata="$(stamp_of "$sr")"
assert_eq "a failed render's stamp fingerprint is not the real state hash" "false" \
  "$(jq -r '.fingerprint | test("^[0-9a-f]{64}$")' <<<"$srsdata")"
assert_eq "  ... it is this tick's own timestamp instead, so a polling tab sees it move" \
  "true" "$(jq -r '.fingerprint | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' <<<"$srsdata")"
assert_eq "  ... and data.js's own embedded fingerprint matches it, not a real hash either" \
  "$(jq -r '.fingerprint' <<<"$srsdata")" "$(jq -r '.fingerprint' <<<"$srdata")"

# --- a configured notify-webhook URL is masked in the dashboard payload too
# (agent-ops#1721) — the same defensive redact_add_literal registration
# state-sync.test.sh exercises for scripts/state-sync.sh's own call site,
# extended here to scripts/publish-dashboard.sh's. `notify_webhook_url` is
# not overridable via env the way $PUBLISH's other fixtures are (CONFIG_FILE
# resolves relative to publish-dashboard.sh's own location), so this runs
# against a full copy of the checkout whose own config.json this test
# controls — the same pattern test/state-sync.test.sh's own app-copy cases
# use for the same reason.
wd_app="$tmp_dir/webhook-dashboard-app"
mkdir -p "$wd_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$wd_app" -xf -
jq '.notify_webhook_url = "https://hooks.slack.com/services/T555/B555/xxxxxxxxxxxxxxxxxxxxxxxx"' \
  "$SCRIPT_DIR/config.json" > "$wd_app/config.json"

wd="$(new_home nodeWebhook)"
make_cycle "$wd" "${today_day}T140000Z-1" 0.25 model-a \
  "posting to https://hooks.slack.com/services/T555/B555/xxxxxxxxxxxxxxxxxxxxxxxx failed: 403"
env HOME="$wd" "$wd_app/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
assert_eq "a publish with a configured notify_webhook_url still succeeds" "0" "$?"
wd_raw="$(cat "$wd/.local/state/poetic-agents/dashboard/data.js")"
assert_contains "the configured webhook URL is masked in the dashboard payload too" \
  "[REDACTED-WEBHOOK]" "$wd_raw"
assert_lacks "no raw webhook URL survives" \
  "hooks.slack.com/services/T555/B555/xxxxxxxxxxxxxxxxxxxxxxxx" "$wd_raw"

# A newline embedded in the configured value: redact_add_literal silently
# refuses to register it (a single sed rule cannot span one), which agent-
# ops#1730 makes operator-visible with a stderr warning from this call site
# — mirroring the equivalent state-sync.test.sh case for scripts/state-
# sync.sh.
wdn_app="$tmp_dir/webhook-dashboard-newline-app"
mkdir -p "$wdn_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$wdn_app" -xf -
jq --arg url "$(printf 'https://hooks.slack.com/services/T666/B666/aaa\nbbb')" \
  '.notify_webhook_url = $url' "$SCRIPT_DIR/config.json" > "$wdn_app/config.json"

wdn="$(new_home nodeWebhookNewline)"
make_cycle "$wdn" "${today_day}T150000Z-1" 0.25 model-a \
  "posting to https://hooks.slack.com/services/T666/B666/aaa failed too"
wdn_out="$(env HOME="$wdn" "$wdn_app/scripts/publish-dashboard.sh" --no-github 2>&1 >/dev/null)"
assert_eq "a publish with a newline-embedded notify_webhook_url still succeeds" "0" "$?"
assert_contains "…and it says so on stderr (agent-ops#1730)" \
  "publish-dashboard: notify_webhook_url contains a newline" "$wdn_out"
wdn_raw="$(cat "$wdn/.local/state/poetic-agents/dashboard/data.js")"
assert_contains "…while the refused value itself is left unmasked in the dashboard payload" \
  "https://hooks.slack.com/services/T666/B666/aaa" "$wdn_raw"
assert_lacks "…never registering a [REDACTED-WEBHOOK] rule for it" \
  "[REDACTED-WEBHOOK]" "$wdn_raw"

# --- The rework-panel outage passthrough has its own coverage (issue #1748) ------
# PR #1746 (issue #1691) made the publisher spool rework_json's own
# .rework_cycles verbatim (null included) into fleet_pricing_spend_fate,
# rather than coalescing with `// []` — but only fleet-pricing.test.sh's
# own boundary test covered that join; the two publisher lines that changed
# (the degrade literal's rework_cycles:null key, and the coalesce-free spool
# line itself) had no test of their own. rework_panel_build degrades a
# missing/unreadable events log to its own all-zero *success* shape by
# design (a real, reportable zero), so there is no legitimate input through
# publish-dashboard.sh's ordinary events_jsonl argument that reaches the
# outage branch (invalid JSON / missing escape_ladder) instead — only
# overriding rework_panel_build itself does, the same app-copy pattern the
# webhook cases above use for their own reason. Bash keeps the last
# definition sourced from a file, so appending an override to the copy's own
# lib/rework-panel.sh (never the real one) is enough: publish-dashboard.sh's
# `. "$SCRIPT_DIR/lib/rework-panel.sh"` resolves to the copy's own
# $SCRIPT_DIR.
oa_app="$tmp_dir/nodeOutage-rework-app"
mkdir -p "$oa_app"
tar -C "$SCRIPT_DIR" --exclude=.git -cf - . | tar -C "$oa_app" -xf -
cat >> "$oa_app/lib/rework-panel.sh" <<'EOF'
rework_panel_build() { printf 'null'; }
EOF

oa="$(new_home nodeOutageRework)"
make_cycle "$oa" "${today_day}T160000Z-1" 0.10 model-a
env HOME="$oa" NODE_NAME=nodeOutageRework-self "$oa_app/scripts/publish-dashboard.sh" --no-github >/dev/null 2>&1
assert_eq "a publish still succeeds when rework_panel_build itself reports the outage shape" \
  "0" "$?"
oadata="$(data_of "$oa")"
assert_eq "the degrade literal's rework_cycles key stays null, never coalesced to []" \
  "null" "$(jq -r '.rework.rework_cycles' <<<"$oadata")"
assert_eq "…and the verbatim spool carries that outage into every spend_fate field — a future '// []' regression there would instead compute a confident, reconciled account" \
  "$(jq -Sc -n '{"total_usd":null,"row_count":null,"by_fate":null,"reconciled":null,"lever":null}')" \
  "$(jq -Sc '.spend_fate' <<<"$oadata")"

# --- Nothing a publish spools lies outside its working set (agent-ops#1827) --------
# The Publisher's working set is its scratch directory (lib/scratch.sh), and
# TMPDIR points inside it for the publish's lifetime, so a library's `mktemp`
# — the union files of lib/item-lifecycle.sh and lib/node-time-state.sh live
# a few milliseconds each — lands where the working set's own removal covers
# it, never beside it, where nothing of this process would. That is a
# property of where files go, not of how the publish ends, so it is watched
# rather than provoked: a loop reads the top of $TMPDIR every few
# milliseconds for the whole of a publish and records every name it ever
# sees there. Two names are the publish's own: the working set, and the
# tombstone its release renames the set to before removing it (same pid).
# Against a Publisher whose libraries spool into $TMPDIR itself, the census
# catches `tmp.*` entries on the first burst.
cn="$(new_home nodeScratchCensus)"
for (( cn_i = 1; cn_i <= 40; cn_i++ )); do
  make_cycle "$cn" "$(printf '%sT%02d%02d00Z-%d' "$today_day" $(( cn_i % 24 )) $(( cn_i % 60 )) "$cn_i")" 0.10 model-a
done
cn_tmp="$tmp_dir/scratch-census-tmp"; mkdir -p "$cn_tmp"
env HOME="$cn" TMPDIR="$cn_tmp" "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/scratch-census.err" &
cn_pid=$!
declare -A cn_seen=()
while kill -0 "$cn_pid" 2>/dev/null; do
  for cn_e in "$cn_tmp"/* "$cn_tmp"/.[!.]*; do
    [[ -e "$cn_e" ]] && cn_seen["${cn_e##*/}"]=1
  done
  sleep 0.002
done
wait "$cn_pid"
cn_rc=$?
cn_sets=0; cn_outside=""
for cn_e in "${!cn_seen[@]}"; do
  case "$cn_e" in
    agent-ops.publish-dashboard.*.*) cn_sets=$(( cn_sets + 1 )) ;;
    .agent-ops-sweep.*.agent-ops.publish-dashboard.*.*) ;;    # the set's own tombstone, on its way out
    *) cn_outside+="$cn_e " ;;
  esac
done
assert_eq "the watched publish ran to completion (exit $cn_rc; stderr: $(tail -n 2 "$tmp_dir/scratch-census.err" | tr '\n' ' ' | cut -c1-200))" \
  "0" "$cn_rc"
assert_eq "…its working set, agent-ops.publish-dashboard.<pid>.XXXXXX, was seen at the top of \$TMPDIR (the census watched something)" \
  "1" "$cn_sets"
assert_eq "…and nothing else ever appeared there but the set's own tombstone: every file the publish or its libraries spooled lay inside the working set" \
  "" "$cn_outside"
assert_eq "…and nothing is left when it ends" "" "$(ls -A "$cn_tmp")"

# --- The working set under the hook's TERM (agent-ops#1827) ------------------------
# The end-of-cycle hook runs the Publisher under `timeout -k 10 120`, and a
# publish that overruns is ended by the TERM `timeout` sends to the process
# and to its process group; bash handles an untrapped fatal signal by running
# the EXIT trap and exiting, and this case holds that trap to what it must
# leave behind: nothing, once the trap fires where it can and the sweep
# below reclaims what it cannot. (It exercises a Publisher with no signal
# traps — bash's own behaviour is the mechanism that runs the EXIT trap on
# an untrapped fatal signal — but the assertion no longer isolates the
# trap's own scope on its own, since the sweep added below would also clean
# up a working set the trap never touched.) The Publisher rebuilds its own
# PATH at startup, so no stub on PATH can stall it from outside; instead a
# publish is started under `timeout` itself over a fixture wide enough to
# take a while, a file inside its working set is waited for — one the
# publish writes only once the directory is made, the trap armed and the
# name assigned — and `timeout` is sent the TERM, which it forwards to the
# publish exactly as its own expiry would. The publish must not have
# finished on its own.
#
# A TERM can land in a signal-delivery window the trap's own arming does not
# cover — scripts/publish-dashboard.sh documents one, the process and its
# process group each being signalled a moment apart — leaving the working
# set real on disk with the trap never having reached its removal. That is
# not left forever: it is what scratch_sweep_dead_owners (called at the top
# of every launcher window and every cycle, never by a bare publish-dashboard.sh
# invocation like this one) reclaims from a dead pid. So this case runs that
# same sweep once the publish is confirmed dead, exactly as the next launcher
# window would, before asserting nothing is left.
sk="$(new_home nodeScratchKill)"
for (( sk_i = 1; sk_i <= 40; sk_i++ )); do
  make_cycle "$sk" "$(printf '%sT%02d%02d00Z-%d' "$today_day" $(( sk_i % 24 )) $(( sk_i % 60 )) "$sk_i")" 0.10 model-a
done
sk_tmp="$tmp_dir/scratch-kill-tmp"; mkdir -p "$sk_tmp"
env HOME="$sk" TMPDIR="$sk_tmp" timeout 600 "$PUBLISH" --no-github >/dev/null 2>"$tmp_dir/scratch-kill.err" &
sk_pid=$!
sk_seen=no
for (( sk_i = 0; sk_i < 6000; sk_i++ )); do    # up to 60 s for a file inside the working set
  if compgen -G "$sk_tmp/agent-ops.publish-dashboard.*/*" >/dev/null; then sk_seen=yes; break; fi
  kill -0 "$sk_pid" 2>/dev/null || break
  sleep 0.01
done
kill -TERM "$sk_pid" 2>/dev/null
wait "$sk_pid"
sk_rc=$?
assert_eq "a file appeared inside the publish's working set before it was ended (the case is exercised)" \
  "yes" "$sk_seen"
# `timeout` reports the publish's own end: 143 for a TERM, or 1 where the
# arm64 CI job's QEMU emulation has the assemble fail first. Either way the
# publish did not run to completion, which is what matters here, and a
# finished publish would have written the page.
assert_eq "…and the TERM ended the publish rather than the publish finishing first (exit $sk_rc; stderr: $(tail -n 2 "$tmp_dir/scratch-kill.err" | tr '\n' ' ' | cut -c1-200))" \
  "ended early" "$([[ "$sk_rc" -ne 0 && ! -e "$sk/.local/state/poetic-agents/dashboard/data.js" ]] && echo "ended early" || echo "ran to completion")"
# The publish (and `timeout`, which waits for its child) is confirmed dead by
# `wait` above, so the sweep a real launcher window would run next is safe to
# run here too — it reclaims only a dead pid's own directory, never a live one.
scratch_sweep_dead_owners "$sk_tmp" >/dev/null
assert_eq "a publish ended by TERM leaves nothing at all under \$TMPDIR once the next sweep runs — its working set, and every file the libraries spooled inside it" \
  "" "$(ls -A "$sk_tmp")"

# --- The fast tick's full rebuild (agent-ops#1827) ------------------------------------
# A fast tick whose assemble fails runs a full build in its place — as a
# child process, inside its own working set, so that its own EXIT trap removes
# both when the child returns; an `exec` would run no EXIT trap and leave one
# working set per rebuild. A payload cache that is not JSON is what makes a
# fast assemble fail. The payload is checked for content as well as shape:
# `jq -e .` on empty input exits 0 under jq 1.6, so a page holding
# `window.DASHBOARD_DATA = ;` would otherwise pass here on such a host.
fx="$(new_home nodeFastExec)"
make_cycle "$fx" "${today_day}T180000Z-1" 0.10 model-a
fx_tmp="$tmp_dir/fast-exec-tmp"; mkdir -p "$fx_tmp"
run_publish "$fx" TMPDIR="$fx_tmp"
assert_eq "a full build first, to write the payload cache a fast tick reads" \
  "yes" "$([[ -s "$fx/.local/state/poetic-agents/.dashboard-payload" ]] && echo yes || echo no)"
printf '{' > "$fx/.local/state/poetic-agents/.dashboard-payload"
# The cache is the Publisher's own output and so outside its no-op fingerprint
# (#787): an input has to move, or the fast tick short-circuits before it
# ever assembles. A second cycle is that input.
make_cycle "$fx" "${today_day}T181500Z-2" 0.10 model-a
env HOME="$fx" TMPDIR="$fx_tmp" "$PUBLISH" --no-github --fast >/dev/null 2>"$tmp_dir/fast-exec.err"
fx_rc=$?
assert_contains "a fast tick whose assemble fails says it is rebuilding in full" \
  "fast assemble failed; rebuilding in full" "$(cat "$tmp_dir/fast-exec.err")"
assert_eq "…and the rebuild exits 0" "0" "$fx_rc"
fx_payload="$(data_of "$fx")"
assert_eq "…with a payload that is there at all" "yes" "$([[ -n "$fx_payload" ]] && echo yes || echo no)"
assert_eq "…and that the page can parse" "0" "$(jq -e . >/dev/null 2>&1 <<<"$fx_payload"; echo $?)"
assert_eq "…and leaves nothing under \$TMPDIR — neither the fast tick's working set nor the rebuild's, which lay inside it" \
  "" "$(ls -A "$fx_tmp")"

# --- Streamed union readers keep what the whole-log readers computed -------------
# (agent-ops#1649.) Each case below is one a fixture of ordinary size never
# reaches: the expected value is computed here the way the whole-array reader
# computed it, over the same log.

# The log tail keeps a buffer trimmed back to the newest MAX_LOG_TAIL (300)
# events whenever it passes 2×300+1, so only a log of more than 601 kept
# events exercises the trim; this one keeps 984, which trims it twice.
# Timestamps repeat (each one twice) and arrive out of order, so the order
# among equal timestamps — log position, newest first — is tested as well as
# the cut; the excluded event types are interleaved and must never displace
# a kept one.
lt="$(new_home nodeLogTail)"
lt_log="$lt/.local/state/poetic-agents/log.jsonl"
for (( i = 0; i < 1200; i++ )); do
  m=$(( (i * 37) % 600 ))
  ts="$(printf '2026-01-01T%02d:%02d:%02dZ' $(( m / 3600 )) $(( (m / 60) % 60 )) $(( m % 60 )))"
  ev="wake-poll"
  (( i % 9 == 0 )) && ev="first-seen"
  (( i % 13 == 0 )) && ev="review-gate-checks-read"
  printf '{"ts":"%s","node":"nodeLT","event":"%s","seq":%d}\n' "$ts" "$ev" "$i"
done > "$lt_log"
run_publish "$lt" NODE_NAME=nodeLT
# The expected tail is the whole-array reader's, over the union exactly as the
# Publisher reads it: `fleet_logs` hands over the union sorted line by line, so
# that order — not the file's — is the log position ties fall back on.
assert_eq "the log tail past the trim threshold is the newest 300, newest first, ties by log position" \
  "$(sort "$lt_log" | jq -sc 'map(select(.event != "review-gate-checks-read" and .event != "first-seen" and .event != "rework"))
                             | sort_by(.ts) | reverse | .[0:300] | map(.seq)')" \
  "$(jq -c '[.log_tail[].seq]' <<<"$(data_of "$lt")")"
assert_eq "  ... which is 300 rows" "300" "$(jq -r '.log_tail | length' <<<"$(data_of "$lt")")"

# The per-cycle summary keeps a cycle's latest `repo`/`item`/selection `source`
# by `ts`, the later record winning a tie — what `sort_by(.ts) | last` picked.
# Two selections share a timestamp here, and a record with an earlier one is
# logged after both: the second selection must win, and the late record must
# not. Seen through the cost join, which reads the summary.
tie="$(new_home nodeTie)"
tie_cid="${today_day}T100000Z-nodeTie-81"
make_cycle "$tie" "$tie_cid" 0.40 model-a
{
  printf '{"ts":"2026-01-01T10:00:00Z","cycle":"%s","node":"nodeTie","event":"cycle-start"}\n' "$tie_cid"
  printf '{"ts":"2026-01-01T10:00:05Z","cycle":"%s","node":"nodeTie","event":"selection","repo":"Poetic-Poems/poetic","item":"TIE-FIRST","source":"issues"}\n' "$tie_cid"
  printf '{"ts":"2026-01-01T10:00:05Z","cycle":"%s","node":"nodeTie","event":"selection","repo":"Pullwright/agent-ops","item":"TIE-SECOND","source":"tech-debt"}\n' "$tie_cid"
  printf '{"ts":"2026-01-01T10:00:01Z","cycle":"%s","node":"nodeTie","event":"stage-start","stage":"coordinator","repo":"Poetic-Poems/poetic-fiddle","item":"TIE-EARLIER"}\n' "$tie_cid"
} > "$tie/.local/state/poetic-agents/log.jsonl"
# A peer with two `cycle-start`s at one timestamp, and a third, logged last,
# carrying an earlier one: the node-latest pass must take the second.
tie_peer="$tie/.cache/poetic-agents/workspaces/.agent-ops-peers/peerTie"
mkdir -p "$tie_peer"
printf '{"node":"peerTie","role":"active","ts":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$tie_peer/heartbeat.json"
{
  printf '{"ts":"2026-01-01T11:00:00Z","cycle":"%sT110000Z-peerTie-1","node":"peerTie","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-01-01T11:00:00Z","cycle":"%sT110000Z-peerTie-2","node":"peerTie","event":"cycle-start"}\n' "$today_day"
  printf '{"ts":"2026-01-01T11:00:01Z","cycle":"%sT110000Z-peerTie-2","node":"peerTie","event":"selection","repo":"Poetic-Poems/poetic","item":"PEER-TIE","source":"issues"}\n' "$today_day"
  printf '{"ts":"2026-01-01T10:59:00Z","cycle":"%sT105900Z-peerTie-3","node":"peerTie","event":"cycle-start"}\n' "$today_day"
} > "$tie_peer/log.jsonl"
run_publish "$tie" NODE_NAME=nodeTie
tiedata="$(data_of "$tie")"
tie_row() { jq -r --arg c "$tie_cid" --arg k "$1" '[.counts.cost_rows[] | select(.cycle == $c)][0][$k]' <<<"$tiedata"; }
assert_eq "the cycle summary's latest repo by ts takes the later of two tied records" \
  "Pullwright/agent-ops" "$(tie_row repo)"
assert_eq "  ... and its item" "TIE-SECOND" "$(tie_row item)"
assert_eq "  ... and its selection source" "tech-debt" "$(tie_row source)"
assert_eq "the node-latest pass takes the later of two tied cycle-starts" \
  "${today_day}T110000Z-peerTie-2" \
  "$(jq -r '.fleet.nodes[] | select(.node == "peerTie") | .live.cycle' <<<"$tiedata")"
assert_eq "  ... and reads that cycle's own events" "PEER-TIE" \
  "$(jq -r '.fleet.nodes[] | select(.node == "peerTie") | .live.item' <<<"$tiedata")"

# ---------------------------------------------------------------------------------
if (( failures > 0 )); then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf '\nall assertions passed\n'
