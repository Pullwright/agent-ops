#!/usr/bin/env bash
#
# test/substrate-grok-build.test.sh — lib/substrate-grok-build.sh's own
# operations (issue #2134), on their own terms, with no real `grok` and no
# real stage boundary.
#
# What this guards, above everything else: `substrate_grok_build_exec`
# must never pass `/dev/stdin` as Grok's `--prompt-file` — a real failure
# this issue's own CI run caught (`Error: Failed to read '/dev/stdin':
# Permission denied`), because Grok opens that path by name, and re-opening
# a process's own stdin by path is a fresh `open()` the kernel checks
# against the *original* file's permission bits, which fail once `grok`
# crosses into the stage user a different one opened it as. The fix writes
# the prompt to a real file instead, group-readable by `stage`, and leans
# on the subreaper wrapper's `--cleanup` to remove it once Grok is done
# (`_exec` itself never returns to do that, since its last act is `exec`).
#
# The file's own mode is only half of that, and the other half is checked
# here too: the stage user has to traverse every directory on the path to
# reach the file at all, which the Script's own scratch directory (0700,
# `lib/scratch.sh`) refuses outright. So the prompt file belongs in
# `$GROK_HOME`, the one directory the image shares between the two users,
# and falls back to `$TMPDIR` only where there is no boundary — which is
# the case in this file, so the two destinations are asserted directly
# rather than through a real uid change.
#
# Run directly: ./test/substrate-grok-build.test.sh — exit 0 iff all passed.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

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

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok   - %s\n' "$desc"
  else
    printf 'FAIL - %s\n     expected NOT to contain: %s\n     actual:   %s\n' "$desc" "$needle" "$haystack"
    failures=$(( failures + 1 ))
  fi
}

# shellcheck source=lib/substrate-grok-build.sh
. "$SCRIPT_DIR/lib/substrate-grok-build.sh"

# A stand-in for deploy/docker/grok-subreaper.py: records its own argv, the
# content of whatever `--prompt-file` names, and whether that file could
# actually be read (the one thing the real bug broke), then exits 0. Never
# execs anything further — there is no real `grok` here.
stub="$tmp_dir/stub-subreaper.sh"
cat >"$stub" <<'EOF'
#!/usr/bin/env bash
{
  printf 'argv:'
  for a in "$@"; do printf ' [%s]' "$a"; done
  printf '\n'
  # The argument right after --prompt-file, wherever it falls.
  prompt_file=""
  for ((i = 1; i <= $#; i++)); do
    if [[ "${!i}" == --prompt-file ]]; then
      j=$(( i + 1 ))
      prompt_file="${!j}"
      break
    fi
  done
  if [[ -n "$prompt_file" && -r "$prompt_file" ]]; then
    printf 'prompt-file-readable: yes\n'
    printf 'prompt-file-content: %s\n' "$(cat "$prompt_file")"
  else
    printf 'prompt-file-readable: no\n'
  fi
  printf 'env: GROK_HOME=[%s] XAI_API_KEY=[%s] GROK_CODE_XAI_API_KEY=[%s]\n' \
    "${GROK_HOME:-}" "${XAI_API_KEY:-}" "${GROK_CODE_XAI_API_KEY:-}"
} > "$STUB_CAPTURE"
exit 0
EOF
chmod +x "$stub"

capture="$tmp_dir/capture.txt"
export SUBSTRATE_GROK_BUILD_SUBREAPER="$stub"
export STUB_CAPTURE="$capture"

( substrate_grok_build_exec grok-build-0.1 "" <<<"a test prompt" )
out="$(cat "$capture")"

assert_contains "never passes /dev/stdin as --prompt-file" \
  "--prompt-file" "$out"
assert_not_contains "…specifically, never /dev/stdin" "/dev/stdin" "$out"
assert_eq "the prompt file is readable by the stand-in (no permission failure)" \
  "yes" "$(grep -oE 'prompt-file-readable: (yes|no)' <<<"$out" | awk '{print $2}')"
assert_eq "…and carries exactly what was piped in" \
  "a test prompt" "$(sed -n 's/^prompt-file-content: //p' <<<"$out")"
assert_contains "the model is passed with -m" "[-m] [grok-build-0.1]" "$out"
assert_contains "bypassPermissions is always passed" \
  "[--permission-mode] [bypassPermissions]" "$out"
assert_contains "--include-partial-messages is always passed" \
  "[--include-partial-messages]" "$out"
assert_contains "the wrapper is told to clean the prompt file up" "--cleanup" "$out"
# The --cleanup argument and the --prompt-file argument name the same file —
# `_exec` has no later moment of its own to remove it, so if the two ever
# drifted apart the real file would leak forever.
# Each argv entry is printed `[word]`, so the pattern has to match the
# bracket around the flag too — without it both extractions come back empty
# and the comparison passes whatever the adapter did.
prompt_file_arg() {
  grep -oE -- "\[$1\] \[[^]]+\]" <<<"$2" | sed -E 's/.*\[(.*)\]$/\1/'
}
cleanup_arg="$(prompt_file_arg --cleanup "$out")"
prompt_arg="$(prompt_file_arg --prompt-file "$out")"
assert_eq "the two extractions found a path at all" \
  "yes" "$([[ -n "$prompt_arg" && -n "$cleanup_arg" ]] && echo yes || echo no)"
assert_eq "…and names the exact same path --prompt-file does" "$prompt_arg" "$cleanup_arg"

# Where the prompt file goes, which the file's own mode cannot settle: the
# stage user must be able to traverse to it, so $GROK_HOME (shared between
# the two users by the image: group `stage`, 3770, setgid and sticky) is
# where it goes whenever that is a writable directory.
#
# The directory is given the image's own mode here, sticky bit included
# (issue #2351), because that bit is what keeps a stage from unlinking the
# `agent`-owned config.toml beside this file — and the whole prompt-file
# lifecycle has to keep working under it. It does: the sticky bit restricts
# only unlinking or renaming a file one does not *own*, and this file is
# created, and swept by the subreaper's `--cleanup`, as the same user. The
# assertions below are that lifecycle end to end rather than an assumption
# about it: `mktemp` still creates the file in place under 3770, the
# contents still arrive, and the owner can still remove it afterwards the
# way `--cleanup` does.
grok_home="$tmp_dir/grok-home"
mkdir -p "$grok_home"
chmod 3770 "$grok_home"
assert_eq "the test's own \$GROK_HOME carries the image's mode, sticky bit included" \
  "3770" "$(stat -c %a "$grok_home" 2>/dev/null)"
( GROK_HOME="$grok_home" substrate_grok_build_exec grok-build-0.1 "" <<<"homed prompt" )
homed="$(prompt_file_arg --prompt-file "$(cat "$capture")")"
assert_eq "the prompt file is written inside \$GROK_HOME when there is one" \
  "$grok_home" "$(dirname "$homed")"
assert_eq "…and mktemp really created it there, under the sticky bit" \
  "true" "$([[ -f "$homed" ]] && echo true || echo false)"
assert_eq "…carrying what was piped in, so the sticky bit blocked no write" \
  "homed prompt" "$(cat "$homed" 2>/dev/null)"
# The other half of the lifecycle: `--cleanup`, which the stand-in above
# never performs, runs as the file's own owner, and the sticky bit leaves an
# owner free to unlink its own file in a directory it does not own.
rm -f "$homed"
assert_eq "…and its owner can still sweep it, as --cleanup does" \
  "false" "$([[ -e "$homed" ]] && echo true || echo false)"

( GROK_HOME="$tmp_dir/no-such-grok-home" TMPDIR="$tmp_dir" \
    substrate_grok_build_exec grok-build-0.1 "" <<<"fallback prompt" )
fallback="$(prompt_file_arg --prompt-file "$(cat "$capture")")"
assert_eq "…and in \$TMPDIR where \$GROK_HOME names nothing writable" \
  "$tmp_dir" "$(dirname "$fallback")"

# A resume session id is passed through as -r, and omitted when empty (the
# fresh-session case just exercised above already covers omission).
( substrate_grok_build_exec grok-build-0.1 "abc-123" <<<"another prompt" )
out2="$(cat "$capture")"
assert_contains "a resume session id is passed through as -r" "[-r] [abc-123]" "$out2"

# --- Lane forcing (issue #2246, D30) ----------------------------------------
# A forced `subscription` launch points GROK_HOME at the same directory it
# already named (unchanged) and clears XAI_API_KEY and its legacy name,
# so a key present on the node can never be read once this lane is forced.
lane_sub_home="$tmp_dir/lane-sub-home"
mkdir -p "$lane_sub_home"
( GROK_HOME="$lane_sub_home" XAI_API_KEY="xai-should-be-cleared" GROK_CODE_XAI_API_KEY="legacy-should-be-cleared" \
    substrate_grok_build_exec grok-build-0.1 "" subscription <<<"forced subscription" )
sub_out="$(cat "$capture")"
assert_contains "a forced subscription launch keeps GROK_HOME pointed at the subscription home" \
  "env: GROK_HOME=[$lane_sub_home]" "$sub_out"
assert_contains "...and clears XAI_API_KEY" "XAI_API_KEY=[]" "$sub_out"
assert_contains "...and clears the legacy GROK_CODE_XAI_API_KEY too" "GROK_CODE_XAI_API_KEY=[]" "$sub_out"

# A forced `api` launch switches GROK_HOME to the sibling key-only directory
# instead — never the subscription home a login may have written into — and
# leaves the key variable alone.
lane_key_home="$tmp_dir/lane-key-home"
mkdir -p "$lane_key_home"
( GROK_HOME="$lane_sub_home" GROK_HOME_API="$lane_key_home" XAI_API_KEY="xai-should-survive" \
    substrate_grok_build_exec grok-build-0.1 "" api <<<"forced api" )
api_out="$(cat "$capture")"
assert_contains "a forced api launch switches GROK_HOME to the key-only home" \
  "env: GROK_HOME=[$lane_key_home]" "$api_out"
assert_contains "...and leaves XAI_API_KEY untouched" "XAI_API_KEY=[xai-should-survive]" "$api_out"

# With no GROK_HOME_API override, the key-only home defaults to a
# subdirectory of the subscription one, the same default entrypoint.sh seeds.
# GROK_HOME_API is blanked explicitly, not merely left unset: inside the
# real image, the container's own entrypoint.sh has already exported it
# once at startup, and `${GROK_HOME_API:-...}`'s null check treats that
# ambient, already-non-empty value exactly like a real operator override —
# so running this file inside the image without blanking it here would
# still read the container's own `/home/agent/.grok-run/api-only`, never
# $lane_sub_home's, and the assertion below would pass for the wrong reason
# on a bare host shell (nothing ambient to inherit) while failing in CI.
( GROK_HOME="$lane_sub_home" GROK_HOME_API="" substrate_grok_build_exec grok-build-0.1 "" api <<<"default key home" )
default_key_out="$(cat "$capture")"
assert_contains "the key-only home defaults to a subdirectory of GROK_HOME" \
  "env: GROK_HOME=[$lane_sub_home/api-only]" "$default_key_out"

# An unforced (empty-lane) launch leaves GROK_HOME exactly as given — the
# unmanaged case, same as before this issue.
( GROK_HOME="$lane_sub_home" substrate_grok_build_exec grok-build-0.1 "" <<<"unmanaged" )
unmanaged_out="$(cat "$capture")"
assert_contains "an unforced launch leaves GROK_HOME untouched" \
  "env: GROK_HOME=[$lane_sub_home]" "$unmanaged_out"

# --- substrate_grok_build_lane_of (issue #2246, D30) ------------------------
# shellcheck source=lib/substrate-grok-build.sh
lane_of_stream="$tmp_dir/lane-of.stream.jsonl"
printf '{"type":"system","subtype":"init","apiKeySource":"user"}\n' > "$lane_of_stream"
assert_eq "apiKeySource \"user\" maps to the api lane" \
  "api" "$(substrate_grok_build_lane_of "$lane_of_stream")"
printf '{"type":"system","subtype":"init","apiKeySource":"oauth"}\n' > "$lane_of_stream"
assert_eq "apiKeySource \"oauth\" maps to the subscription lane" \
  "subscription" "$(substrate_grok_build_lane_of "$lane_of_stream")"
printf '{"type":"system","subtype":"init","apiKeySource":"something-unrecognised"}\n' > "$lane_of_stream"
assert_eq "an unrecognised apiKeySource reads as nothing, exit 1" \
  "1" "$(substrate_grok_build_lane_of "$lane_of_stream" >/dev/null 2>&1; echo $?)"
: > "$lane_of_stream"
assert_eq "an empty stream reads as nothing, exit 1" \
  "1" "$(substrate_grok_build_lane_of "$lane_of_stream" >/dev/null 2>&1; echo $?)"

# --- substrate_grok_build_lane_present (issue #2246, D30) -------------------
# Not run inside a subshell: assert_eq's own `failures` increment is a
# variable in this script's shell, which a subshell would take with it when
# it exits, silently dropping any failure here from the final tally.
lane_present_home="$tmp_dir/lane-present-home"
mkdir -p "$lane_present_home"
unset XAI_API_KEY GROK_CODE_XAI_API_KEY
export GROK_HOME="$lane_present_home"
assert_eq "api lane absent with neither key variable set" \
  "1" "$(substrate_grok_build_lane_present api >/dev/null 2>&1; echo $?)"
export XAI_API_KEY="xai-test-key"
assert_eq "api lane present once XAI_API_KEY is set" \
  "0" "$(substrate_grok_build_lane_present api >/dev/null 2>&1; echo $?)"
unset XAI_API_KEY
export GROK_CODE_XAI_API_KEY="legacy-test-key"
assert_eq "api lane present via the legacy GROK_CODE_XAI_API_KEY name too" \
  "0" "$(substrate_grok_build_lane_present api >/dev/null 2>&1; echo $?)"
unset GROK_CODE_XAI_API_KEY
assert_eq "subscription lane absent with no auth.json" \
  "1" "$(substrate_grok_build_lane_present subscription >/dev/null 2>&1; echo $?)"
printf '{"token":"test"}\n' > "$GROK_HOME/auth.json"
assert_eq "subscription lane present once auth.json is non-empty" \
  "0" "$(substrate_grok_build_lane_present subscription >/dev/null 2>&1; echo $?)"
unset GROK_HOME

# --- substrate_grok_build_result_line cost nulling (issue #2246, D21) -------
# On the subscription (oauth) lane, a reported total_cost_usd of exactly 0
# is nulled — xAI's wire format cannot tell a withheld cost apart from a
# genuinely free run on this lane, so "unknown" (null) is the honest reading.
oauth_zero_stream="$tmp_dir/oauth-zero.stream.jsonl"
printf '%s\n' \
  '{"type":"system","subtype":"init","apiKeySource":"oauth"}' \
  '{"type":"result","total_cost_usd":0,"modelUsage":{"grok-build-0.1":{"costUSD":0,"inputTokens":10}}}' \
  > "$oauth_zero_stream"
oauth_zero_line="$(substrate_grok_build_result_line "$oauth_zero_stream")"
assert_eq "oauth + total_cost_usd 0 nulls total_cost_usd" \
  "null" "$(jq -c '.total_cost_usd' <<<"$oauth_zero_line")"
assert_eq "...and nulls the per-model costUSD alongside it" \
  "null" "$(jq -c '.modelUsage["grok-build-0.1"].costUSD' <<<"$oauth_zero_line")"
assert_eq "...without touching the sibling inputTokens field" \
  "10" "$(jq -c '.modelUsage["grok-build-0.1"].inputTokens' <<<"$oauth_zero_line")"

# On the api (user) lane, a reported 0 is a real, measured zero-cost call
# and is left exactly as given.
user_zero_stream="$tmp_dir/user-zero.stream.jsonl"
printf '%s\n' \
  '{"type":"system","subtype":"init","apiKeySource":"user"}' \
  '{"type":"result","total_cost_usd":0,"modelUsage":{"grok-build-0.1":{"costUSD":0}}}' \
  > "$user_zero_stream"
user_zero_line="$(substrate_grok_build_result_line "$user_zero_stream")"
assert_eq "user + total_cost_usd 0 keeps total_cost_usd at 0" \
  "0" "$(jq -c '.total_cost_usd' <<<"$user_zero_line")"
assert_eq "...and keeps the per-model costUSD at 0 too" \
  "0" "$(jq -c '.modelUsage["grok-build-0.1"].costUSD' <<<"$user_zero_line")"

# A genuinely non-zero cost on the oauth lane (should the wire format ever
# report one) is left alone — only an exact 0 is ambiguous enough to null.
oauth_nonzero_stream="$tmp_dir/oauth-nonzero.stream.jsonl"
printf '%s\n' \
  '{"type":"system","subtype":"init","apiKeySource":"oauth"}' \
  '{"type":"result","total_cost_usd":0.5}' \
  > "$oauth_nonzero_stream"
assert_eq "oauth + a genuinely non-zero cost is left alone" \
  "0.5" "$(jq -c '.total_cost_usd' <<<"$(substrate_grok_build_result_line "$oauth_nonzero_stream")")"

printf '\n'
if (( failures )); then
  printf '%d assertion(s) failed\n' "$failures"
  exit 1
fi
printf 'all assertions passed\n'
