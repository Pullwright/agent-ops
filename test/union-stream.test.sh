#!/usr/bin/env bash
#
# test/union-stream.test.sh — regression test for lib/union-stream.sh and the
# event-type declarations of every reader that folds the fleet union from a
# stream (agent-ops#1649).
#
# What matters here:
#
#   declarations    a reader gathers only the event types it declares, so a
#                   program that reads a type its declaration lacks sees none
#                   of them and reports a quiet zero. Every reader's program
#                   is checked against its declaration: the Publisher's own
#                   (between `# union-reader:` markers in
#                   scripts/publish-dashboard.sh, declared by
#                   `union_reader_events`), the library folds' (each
#                   `<NAME>_JQ` against its `<NAME>_EVENTS`), the pager's
#                   built-in invariants (each `pager_eval_*` function's own
#                   body against `PAGER_EVAL_EVENTS[key]`, agent-ops#2429)
#                   and `crash_loop_verdict`'s (against
#                   `CRASH_LOOP_VERDICT_EVENTS`).
#   union_stream    the kept-events-then-span protocol: the two timestamp
#                   rules, the SINCE gate, `--objects`, `--raw`, and the
#                   abort on a record that is not an object, which must leave
#                   no span line and a non-zero status.
#   union_partition one pass, one file per reader, each closed by the span;
#                   an event two readers declare reaches both; a failed pass
#                   leaves no file behind.
#   union_prefilter the byte-level reduction a declared reader is handed:
#                   every line of a declared type is kept, a decoy carrying
#                   the substring nested passes it and is dropped by the
#                   reader's own `select`, other types are dropped, and no
#                   match (or no events) prints nothing and exits 0.
#
# No test framework is used (none exists elsewhere in this repo). Run
# directly:
#
#   ./test/union-stream.test.sh
#
# Exit status is 0 iff every assertion passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUBLISH="$SCRIPT_DIR/scripts/publish-dashboard.sh"

# shellcheck source=lib/cycle-state.sh
. "$SCRIPT_DIR/lib/cycle-state.sh"
# shellcheck source=lib/union-stream.sh
. "$SCRIPT_DIR/lib/union-stream.sh"
# shellcheck source=lib/rework-panel.sh
. "$SCRIPT_DIR/lib/rework-panel.sh"
# shellcheck source=lib/node-time-state.sh
. "$SCRIPT_DIR/lib/node-time-state.sh"
# shellcheck source=lib/stage-budget.sh
. "$SCRIPT_DIR/lib/stage-budget.sh"
# shellcheck source=lib/fleet-sizing.sh
. "$SCRIPT_DIR/lib/fleet-sizing.sh"
# shellcheck source=lib/limit-detect.sh
. "$SCRIPT_DIR/lib/limit-detect.sh"
# shellcheck source=lib/crash-loop.sh
. "$SCRIPT_DIR/lib/crash-loop.sh"
# The pager's built-in invariants, whose declarations are checked below
# against their programs; lib/refinement.sh for the two helpers
# blocked-label-orphaned reads through, whose bodies are traced too.
# shellcheck source=lib/pager.sh
. "$SCRIPT_DIR/lib/pager.sh"
# shellcheck source=lib/pager-invariants.sh
. "$SCRIPT_DIR/lib/pager-invariants.sh"
# shellcheck source=lib/refinement.sh
. "$SCRIPT_DIR/lib/refinement.sh"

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

# event_reads PROGRAM — the event types a jq program reads, one per line,
# sorted: `.event == "x"` in any spacing, `.event | IN("x", …)`, the
# set/clear pair a `latest_unresolved("x"; "y")` call folds, and the two
# forms the pager's programs and lib/refinement.sh's use — the defaulted
# `(.event // "") == "x"` and the per-group `map(.event) | index("x")`.
event_reads() {
  local text="$1"
  {
    grep -oE '\.event *== *"[A-Za-z0-9_-]+"' <<<"$text" | grep -oE '"[^"]+"'
    grep -oE '\.event *\| *IN\([^)]*\)' <<<"$text" | grep -oE '"[^"]+"'
    grep -oE 'latest_unresolved\("[^"]+"; *"[^"]+"\)' <<<"$text" | grep -oE '"[^"]+"'
    grep -oE '\(\.event *// *""\) *== *"[A-Za-z0-9_-]+"' <<<"$text" | grep -oE '== *"[^"]+"' | grep -oE '"[^"]+"'
    grep -oE 'map\(\.event\) *\| *index\("[A-Za-z0-9_-]+"\)' <<<"$text" | grep -oE '"[^"]+"'
  } | tr -d '"' | LC_ALL=C sort -u
}

# undeclared PROGRAM DECLARED — the types PROGRAM reads that DECLARED (a word
# list) does not name, space-separated; empty when every read is declared.
undeclared() {
  local reads declared
  reads="$(event_reads "$1")"
  # shellcheck disable=SC2086  # a word list by design.
  declared="$(printf '%s\n' $2 | LC_ALL=C sort -u)"
  LC_ALL=C comm -23 <(printf '%s\n' "$reads" | sed '/^$/d') <(printf '%s\n' "$declared") \
    | tr '\n' ' ' | sed 's/ $//'
}

# reader_text NAME — the Publisher's own program for union reader NAME: every
# line between its `# union-reader: NAME` and `# union-reader-end: NAME`.
reader_text() {
  awk -v r="$1" '$0 == "# union-reader-end: " r { on = 0 } on { print } $0 == "# union-reader: " r { on = 1 }' \
    "$PUBLISH"
}

# --- The checker itself catches an undeclared read --------------------------------
# Without this, a checker that silently matched nothing would pass every
# reader below.
assert_eq "the checker finds every form of read" "a b c d e f g" \
  "$(event_reads 'select(.event == "a") | select(.event=="b") | (.event | IN("c", "d")) | latest_unresolved("e"; "a") | select((.event // "") == "f") | (map(.event) | index("g"))' \
     | tr '\n' ' ' | sed 's/ $//')"
assert_eq "an undeclared read is reported" "zzz-undeclared" \
  "$(undeclared 'select(.event == "stage-end" or .event == "zzz-undeclared")' "stage-end")"
assert_eq "a fully declared program reports nothing" "" \
  "$(undeclared 'select(.event == "stage-end")' "stage-end selection")"

# --- Every Publisher reader reads only what it declares ---------------------------
mapfile -t publisher_readers < <(sed -n 's/^# union-reader: //p' "$PUBLISH")
assert_eq "the Publisher marks its declared readers" "yes" \
  "$( (( ${#publisher_readers[@]} >= 7 )) && echo yes || echo "no (${#publisher_readers[@]})")"
for r in "${publisher_readers[@]}"; do
  declared="$(union_reader_events "$r" 2>/dev/null | tr '\n' ' ')"
  assert_eq "publisher reader '$r' has a declaration" "yes" "$([[ -n "$declared" ]] && echo yes || echo no)"
  text="$(reader_text "$r")"
  assert_eq "publisher reader '$r' has a program between its markers" "yes" \
    "$([[ -n "$(event_reads "$text")" ]] && echo yes || echo no)"
  assert_eq "publisher reader '$r' reads only the event types it declares" "" \
    "$(undeclared "$text" "$declared")"
done
for r in "${publisher_readers[@]}"; do
  assert_eq "publisher reader '$r' closes its markers" "1" \
    "$(grep -cx "# union-reader-end: $r" "$PUBLISH")"
done

# --- Every library fold reads only what it declares -------------------------------
lib_check() {  # lib_check NAME PROGRAM DECLARED
  assert_eq "$1 reads at least one event type (the checker sees its program)" "yes" \
    "$([[ -n "$(event_reads "$2")" ]] && echo yes || echo no)"
  assert_eq "$1 reads only the event types it declares" "" "$(undeclared "$2" "$3")"
}
lib_check BLOCKED_ITEMS_JQ "$BLOCKED_ITEMS_JQ" "$BLOCKED_ITEMS_EVENTS"
lib_check OPEN_BLOCKED_JQ "$OPEN_BLOCKED_JQ" "$OPEN_BLOCKED_EVENTS"
lib_check DRAFT_OBSOLETE_FLAGS_JQ "$DRAFT_OBSOLETE_FLAGS_JQ" "$DRAFT_OBSOLETE_FLAGS_EVENTS"
lib_check REWORK_PANEL_JQ "$REWORK_PANEL_JQ" "$REWORK_PANEL_EVENTS"
lib_check NODE_TIME_STATE_FOLD_JQ "$NODE_TIME_STATE_FOLD_JQ" "$NODE_TIME_STATE_EVENTS"
lib_check STAGE_BUDGET_OBSERVATIONS_JQ "$STAGE_BUDGET_OBSERVATIONS_JQ" "$STAGE_BUDGET_OBSERVATIONS_EVENTS"
lib_check FLEET_SIZING_CONTENTION_BY_NODE_JQ "$FLEET_SIZING_CONTENTION_BY_NODE_JQ" "$FLEET_SIZING_CONTENTION_EVENTS"
lib_check LIMIT_UNION_JQ "$LIMIT_UNION_JQ" "$LIMIT_UNION_EVENTS"
assert_eq "void_items declares exactly its set/clear pair" "item-void unvoided" "$VOID_ITEMS_EVENTS"
# shellcheck disable=SC2086  # a word list by design.
assert_eq "the partition's open-blocked declaration is cycle-state's own" \
  "$(printf '%s\n' $OPEN_BLOCKED_EVENTS | tr '\n' ' ')" "$(union_reader_events open-blocked | tr '\n' ' ')"
assert_eq "crash_loop_verdict declares the event types it reads (agent-ops#2429)" "yes" \
  "$([[ -n "${CRASH_LOOP_VERDICT_EVENTS:-}" ]] && echo yes || echo no)"
lib_check crash_loop_verdict "$(declare -f crash_loop_verdict)" "${CRASH_LOOP_VERDICT_EVENTS:-}"

# --- Every built-in pager invariant reads only what it declares (agent-ops#2429)
# `_pager_evaluate_one` hands each EVAL_FN the union reduced to the types
# `pager_register_builtin_invariants` declares for its key, so a type an
# EVAL_FN's own program reads that its declaration lacks is a type it never
# sees. Each function's body (`declare -f`) is checked against the
# declaration. Two keys read through helpers the body check cannot see into
# — `blocked-label-orphaned` through `blocked_items`,
# `_pager_blocked_label_candidate_repos`, `refinement_blocked_label_stale`
# and `refinement_blocked_label_orphaned` (whose `latest_attempt_failed` is
# `_REFINEMENT_LEGACY_JQ_DEF`'s), and `pr-unreviewed` through
# `_pager_pr_unreviewed_candidates` — so `pager_program_of` appends those
# bodies to the program checked (a helper added to an invariant later must
# be added there too), and test/pager-invariants.test.sh compares each
# invariant's verdict over the reduction with its verdict over the whole
# fixture besides. `review-pipeline-failing` is the one body that reads
# event types and declares none: it reads them from the review union, through
# PAGER_EVAL_REVIEW_UNION_LOG_FILE, and ignores its UNION_LOG_FILE argument,
# so its declaration is empty by design and its reads are pinned here
# instead, so that a later read of the implementation union cannot hide
# behind the exception. Its four types (agent-ops#3035) are the
# `review-attempt-failed`/`review-stage-end` pair its per-cycle streak joins
# on, plus `limit-hit`/`limit-cleared`, which it folds into the usage-limit
# stand-down windows a rate-limited failure is excluded against.
pager_register_builtin_invariants 180 15 >/dev/null 2>&1
assert_eq "the built-in registry is the twenty-two keys this test expects" "22" "${#PAGER_KEYS[@]}"
pager_program_of() {  # pager_program_of KEY -> the EVAL_FN's body plus the bodies it reads through
  local key="$1"
  declare -f "${PAGER_EVAL_FN[$key]}"
  case "$key" in
    blocked-label-orphaned)
      declare -f _pager_blocked_label_candidates _pager_blocked_label_candidate_repos \
        refinement_blocked_label_stale refinement_blocked_label_orphaned
      printf '%s\n%s\n' "$BLOCKED_ITEMS_JQ" "$_REFINEMENT_LEGACY_JQ_DEF" ;;
    pr-unreviewed)
      declare -f _pager_pr_unreviewed_candidates ;;
  esac
}
for key in "${PAGER_KEYS[@]}"; do
  assert_eq "built-in invariant '$key' has a declaration" "yes" \
    "$([[ -v "PAGER_EVAL_EVENTS[$key]" ]] && echo yes || echo no)"
  [[ -v "PAGER_EVAL_EVENTS[$key]" ]] || continue
  program="$(pager_program_of "$key")"
  if [[ "$key" == "review-pipeline-failing" ]]; then
    assert_eq "built-in invariant '$key' declares nothing of the implementation union" "" \
      "${PAGER_EVAL_EVENTS[$key]}"
    assert_eq "  ... and reads exactly the review union's four types, through PAGER_EVAL_REVIEW_UNION_LOG_FILE" \
      "limit-cleared limit-hit review-attempt-failed review-stage-end" "$(event_reads "$program" | tr '\n' ' ' | sed 's/ $//')"
  elif [[ -z "${PAGER_EVAL_EVENTS[$key]}" ]]; then
    assert_eq "built-in invariant '$key' declares no types, and its program reads none" "" \
      "$(event_reads "$program" | tr '\n' ' ' | sed 's/ $//')"
  else
    assert_eq "built-in invariant '$key' reads at least one event type (the checker sees its program)" \
      "yes" "$([[ -n "$(event_reads "$program")" ]] && echo yes || echo no)"
    assert_eq "built-in invariant '$key' reads only the event types it declares" "" \
      "$(undeclared "$program" "${PAGER_EVAL_EVENTS[$key]}")"
  fi
done

# --- union_prefilter: the reduction a declared reader is handed --------------------
# Recall is exact: every record is written compact, so a record of type T
# carries `"event":"T"`. Precision is the reader's: a record of another type
# carrying the substring in a nested object passes the prefilter and is
# dropped by the reader's own `select`.
pre="$tmp_dir/prefilter.jsonl"
cat > "$pre" <<'EOF'
{"ts":"1","event":"cycle-start","n":1}
{"ts":"2","event":"merge-observed","n":2}
{"ts":"3","event":"cycle-end","n":3}
{"ts":"4","event":"log-repaired","nested":{"event":"cycle-start"},"n":4}
{"ts":"5","event":"cycle-start","n":5}
garbage line
EOF
out="$(union_prefilter "$pre" cycle-start cycle-end)"; rc=$?
assert_eq "union_prefilter exits 0 when it kept something" "0" "$rc"
assert_eq "it keeps every line of a declared type, in file order, and the nested decoy" \
  "1 3 4 5" "$(jq -r '.n' <<<"$out" | tr '\n' ' ' | sed 's/ $//')"
assert_eq "  ... and drops the other types" "0" "$(grep -c 'merge-observed' <<<"$out")"
assert_eq "  ... a reader's own select then drops the decoy, so what it keeps is unchanged" \
  "1 3 5" "$(jq -r 'select(.event == "cycle-start" or .event == "cycle-end") | .n' <<<"$out" | tr '\n' ' ' | sed 's/ $//')"
assert_eq "  ... byte for byte: the reduction is the declared lines of the file" \
  "$(grep -F -e '"event":"cycle-start"' -e '"event":"cycle-end"' "$pre")" "$out"
out="$(union_prefilter "$pre" no-such-type)"; rc=$?
assert_eq "no match prints nothing and exits 0 (grep's 1 is not a failure)" "0 0" "$rc ${#out}"
out="$(union_prefilter "$pre")"; rc=$?
assert_eq "no events at all prints nothing and exits 0" "0 0" "$rc ${#out}"
out="$(union_prefilter "$pre" "" "")"; rc=$?
assert_eq "an empty event is skipped, never an empty pattern that matches every line" "0 0" "$rc ${#out}"
out="$(union_prefilter "$tmp_dir/no-such-file.jsonl" cycle-start 2>/dev/null)"; rc=$?
assert_eq "a file that cannot be read fails, so a caller can fall back to the whole union" \
  "nonzero" "$( (( rc != 0 )) && echo nonzero || echo zero)"
# A NUL-holed line is kept as a line (`-a`), never collapsed with the rest
# into one "binary file matches" line; the NUL is stripped before `jq` here
# only because a raw NUL is not valid JSON, which is the reader's problem to
# tolerate, not the prefilter's.
printf '{"ts":"6","event":"cycle-start","nul":"\0here","n":6}\n' >> "$pre"
assert_eq "a NUL in a line does not turn the stream into one 'binary file matches' line" \
  "1 4 5 6" "$(union_prefilter "$pre" cycle-start | tr -d '\0' | jq -r '.n' | tr '\n' ' ' | sed 's/ $//')"
assert_eq "  ... and the kept lines are the file's own, NUL included" "1" \
  "$(union_prefilter "$pre" cycle-start | tr -cd '\0' | wc -c | tr -d ' ')"

# --- union_events: the tolerant raw-line event stream (#2037) ---------------------
# Every reader that must not go blind on a line that does not parse folds this
# one definition, so no two of them skip a different set of lines.
raw="$tmp_dir/raw.jsonl"
printf '%s\n' '{"ts":"1","event":"a","n":1}' '{"ts":"2","event":"b","n":2}' '5000' '"text"' \
  '{"ts":"3","event":"a","core":{"limit":5000,{"ts":"4","event":"a","n":3}' \
  '{"ts":"5","event":7,"n":4}' '{"ts":"6","event":"a","n":5}' > "$raw"
# shellcheck disable=SC2016  # jq's own program
assert_eq "union_events keeps the named events' objects, past every line that is not one" \
  '[1,5]' "$(jq -nRc "$UNION_STREAM_JQ"' [union_events(["a"]) | .n]' "$raw")"
# shellcheck disable=SC2016  # jq's own program
assert_eq "…and takes several names" \
  '[1,2,5]' "$(jq -nRc "$UNION_STREAM_JQ"' [union_events(["a", "b"]) | .n]' "$raw")"
# shellcheck disable=SC2016  # jq's own program
assert_eq "union_event_in answers false, not nothing, for an event that is not a string" \
  'false' "$(jq -nc "$UNION_STREAM_JQ"' {event: 7} | union_event_in(["a"])')"

# --- union_stream: the protocol, the two timestamp rules, the SINCE gate ----------
log="$tmp_dir/log.jsonl"
cat > "$log" <<'EOF'
{"ts":"2026-03-02T00:00:00Z","event":"stage-end","n":1}
{"ts":"2026-03-01T00:00:00Z","event":"github-budget","n":2}
{"ts":"","event":"noise","n":3}
{"event":"noise","n":4}
{"ts":"2026-03-03T00:00:00Z","event":"stage-end","n":5}
EOF
out="$(union_stream "$log" --events "stage-end")"; rc=$?
assert_eq "union_stream exits 0 on a clean log" "0" "$rc"
assert_eq "it keeps the declared events in log order, then the span" \
  '[1,5]' "$(jq -sc '.[:-1] | map(.n)' <<<"$out")"
assert_eq "the 'any' rule counts an empty-string ts, as [ .[] | .ts // empty ] | min did" \
  '{"lo":"","hi":"2026-03-03T00:00:00Z"}' "$(jq -sc '.[-1].span' <<<"$out")"
out="$(union_stream "$log" --events "stage-end" --ts nonempty)"
assert_eq "the 'nonempty' rule leaves the empty string out" \
  '{"lo":"2026-03-01T00:00:00Z","hi":"2026-03-03T00:00:00Z"}' "$(jq -sc '.[-1].span' <<<"$out")"
out="$(union_stream "$log" --events "stage-end" --ts nonempty --since "2026-03-02T00:00:00Z")"
assert_eq "SINCE gates the span to records at or after it" \
  '{"lo":"2026-03-02T00:00:00Z","hi":"2026-03-03T00:00:00Z"}' "$(jq -sc '.[-1].span' <<<"$out")"
assert_eq "…but not the kept events, which a --keep filter gates itself" \
  '[1,5]' "$(jq -sc '.[:-1] | map(.n)' <<<"$out")"
assert_eq "union_split_span parts the slurped lines into events and span" \
  '{"events":[1,5],"span":{"lo":"2026-03-02T00:00:00Z","hi":"2026-03-03T00:00:00Z"}}' \
  "$(jq -sc "$UNION_STREAM_JQ"' union_split_span | .events |= map(.n)' <<<"$out")"
assert_eq "…and an empty stream into no events and an empty span" \
  '{"events":[],"span":{"lo":null,"hi":null}}' "$(jq -nc "$UNION_STREAM_JQ"' [] | union_split_span')"

# The abort: a record that is not an object stops the fold where the whole-
# array reader failed, so the stream exits non-zero and never writes its span
# line — the signal every consumer gates its slurp on.
printf '7\n' >> "$log"
out="$(union_stream "$log" --events "stage-end" 2>/dev/null)"; rc=$?
assert_eq "a record that is not an object aborts the stream (non-zero)" "nonzero" \
  "$( (( rc != 0 )) && echo nonzero || echo zero)"
assert_eq "…and leaves no span line behind" "0" \
  "$(printf '%s\n' "$out" | grep -c '"span"')"
out="$(union_stream "$log" --events "stage-end" --objects)"; rc=$?
assert_eq "--objects drops it instead, as the two readers that dropped non-objects did" "0" "$rc"
assert_eq "…keeping the span" '"2026-03-03T00:00:00Z"' "$(jq -sc '.[-1].span.hi' <<<"$out")"
printf '{"ts":"2026-03-04T00:00:00Z","event":"stage-e\n' >> "$log"
out="$(union_stream "$log" --raw --objects --events "stage-end")"; rc=$?
assert_eq "--raw drops a torn line rather than aborting at it" "0" "$rc"

# --- union_partition ---------------------------------------------------------------
cat > "$log" <<'EOF'
{"ts":"2026-03-01T00:00:00Z","event":"classifier-escape","n":1}
{"ts":"2026-03-02T00:00:00Z","event":"decision-taken","n":2}
{"ts":"2026-03-03T00:00:00Z","event":"wake-poll","n":3}
EOF
kept="$tmp_dir/kept"
union_partition "$log" "$kept" landings escape-audits decisions; rc=$?
assert_eq "union_partition exits 0 on a clean log" "0" "$rc"
assert_eq "an event two readers declare reaches both: landings" '[1]' \
  "$(jq -sc '.[:-1] | map(.n)' "$kept/landings.jsonl")"
assert_eq "…and escape-audits" '[1]' "$(jq -sc '.[:-1] | map(.n)' "$kept/escape-audits.jsonl")"
assert_eq "each file holds only its own declared types" '[2]' \
  "$(jq -sc '.[:-1] | map(.n)' "$kept/decisions.jsonl")"
assert_eq "each file closes with the whole log's span" \
  '{"lo":"2026-03-01T00:00:00Z","hi":"2026-03-03T00:00:00Z"}' "$(jq -sc '.[-1].span' "$kept/decisions.jsonl")"
printf '7\n' >> "$log"
kept2="$tmp_dir/kept2"
union_partition "$log" "$kept2" landings decisions 2>/dev/null; rc=$?
assert_eq "a pass that aborts returns non-zero" "nonzero" "$( (( rc != 0 )) && echo nonzero || echo zero)"
assert_eq "…and leaves no reader's file behind" "" "$(ls -A "$kept2" 2>/dev/null)"
union_partition "$log" "$tmp_dir/kept3" no-such-reader 2>/dev/null; rc=$?
assert_eq "an undeclared reader is refused" "nonzero" "$( (( rc != 0 )) && echo nonzero || echo zero)"

printf '\n'
if (( failures > 0 )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
