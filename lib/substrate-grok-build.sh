#!/usr/bin/env bash
#
# lib/substrate-grok-build.sh — the `grok-build` substrate adapter (issue
# #2134, docs/reviews/2026-10-06-grok-build-evaluation.md's adapter
# specification), the second sibling of lib/substrate-claude-code.sh behind
# the seam issue #2133 cut. Supplies the same five operations, plus one more
# this substrate alone needs:
#
#   substrate_grok_build_binary               the executable's name on PATH
#   substrate_grok_build_version               its own reported version
#   substrate_grok_build_exec                  build the argv, choose the
#                                               prompt-delivery method, and
#                                               become the process
#   substrate_grok_build_result_line           find the terminal `result`
#                                               event in a finished stream,
#                                               normalised onto Claude Code's
#                                               own envelope vocabulary
#   substrate_grok_build_rejected_rate_limit    recognise a structured
#                                               rate-limit refusal in a live
#                                               stream — Grok emits none, so
#                                               this always returns nothing
#   substrate_grok_build_verdict_rc            fold a run's own `is_error`
#                                               into its exit status, since
#                                               Grok's exit code is not
#                                               always a verdict (below)
#
#   substrate_grok_build_lane_of                read the credential lane a
#                                                run actually used off its
#                                                own `init` event
#   substrate_grok_build_lane_present            whether a named lane's
#                                                credential is present on
#                                                this node at all (issue
#                                                #2246, D30)
#
# This file is sourced by lib/stage-run.sh alongside lib/substrate-claude-code.sh.

# substrate_grok_build_binary
# The executable `run_model_stage` looks for on PATH — resolved through the
# `grok` shim (deploy/docker/grok-shim.sh), the same boundary
# deploy/docker/claude-shim.sh gives Claude Code (requirement 45e).
substrate_grok_build_binary() {
  printf 'grok\n'
}

# substrate_grok_build_version
# This substrate's own reported version. Prints nothing and returns 1 when
# the binary itself is not on PATH.
substrate_grok_build_version() {
  command -v grok >/dev/null 2>&1 || return 1
  grok --version 2>/dev/null | head -1
}

# The child-subreaper wrapper (below). An absolute path, installed root-owned
# outside /app, exactly like the stage-exec/claude-shim boundary pieces it
# sits beside — overridable only for test/substrate-grok-build.test.sh, which
# has no root and points this at a fixture script instead.
: "${SUBSTRATE_GROK_BUILD_SUBREAPER:=/usr/local/libexec/agent-ops/grok-subreaper}"

# substrate_grok_build_exec MODEL RESUME_SESSION_ID [LANE]
# Becomes the contained Grok Build process — via `exec`, so the backgrounded
# subshell `run_model_stage` launches this inside keeps its own pid and
# process group (requirement 9c), same as lib/substrate-claude-code.sh's own
# copy. Always passes `-m`: the default model differs by credential path
# (docs/reviews/2026-10-06-grok-build-evaluation.md §9), so a caller that
# left it off would get whichever model Grok defaults to on the day, not the
# one `run_model_stage` was asked for.
#
# `--permission-mode bypassPermissions` is Grok's `--dangerously-skip-permissions`
# (§5 of the same record: `--yolo` is an alias 1.0.46's own `--help` does not
# list, so this is the explicit form). `--include-partial-messages` keeps one
# silence to one command rather than one whole message ("Stream timing" in
# the adapter specification) — without it the liveness watchdog could kill a
# stage still working through a message that ran several commands in a row.
#
# The prompt is read off this function's own inherited stdin — the split
# between "that the prompt arrives on stdin" and "which file descriptor
# stdin already is" is lib/substrate-claude-code.sh's own, unchanged here —
# but, unlike Claude Code, never handed to Grok as `/dev/stdin` itself.
# Measured directly against the image: Grok's `--prompt-file` always opens
# the path it is given by name, even when that name is `/dev/stdin`, and
# re-opening a process's own stdin by path is a fresh `open()` the kernel
# checks against the *original* file's permission bits — which this
# launcher's here-string sets restrictively, readable only by the process
# that created it. Every `grok` this image runs crosses exactly that
# boundary (requirement 45e: `grok`, like `claude`, runs as the `stage`
# user, a different one from the Script's own that opened the here-string),
# so this never works, the one respect in which Grok's "read stdin" claim
# (docs/reviews/2026-10-06-grok-build-evaluation.md §2) does not carry over
# unchanged — only tested there as the same user throughout. The adapter
# instead drains its own stdin into a real file this invocation owns,
# group-readable by `stage` (`chgrp`+`chmod`, the same group `claude-config`
# already shares between `agent` and `stage`), and passes that path instead;
# the subreaper wrapper removes it once Grok has exited, since this
# function's own `exec` below never returns to do so itself.
#
# *Where* that file goes is the same permission question one directory up,
# and the file's own mode cannot answer it: `stage` must be able to traverse
# every component of the path to reach the file at all. $TMPDIR is this
# process's own scratch directory (lib/scratch.sh), which `mktemp -d`
# creates mode 0700 owned by the Script's user, and `stage` is in no group
# of the Script's (deploy/docker/Dockerfile adds `agent` to group `stage`,
# never the reverse) — so a prompt file there is unreachable however
# permissively its own bits read. $GROK_HOME is the directory the image
# already shares between the two users for exactly this reason: group
# `stage`, 3770 — setgid and sticky — under a `/home/agent` that is 0711 so
# `stage` can reach it by path. So the prompt file goes there whenever it is
# a writable directory, and falls back to $TMPDIR only where there is no
# boundary at all — a developer's checkout, this file's own tests — in
# which case both are the same user anyway. The setgid bit also means
# `mktemp` already creates the file in group `stage`; the `chgrp` below
# stays for the fallback, where it is a no-op or harmlessly fails. The
# sticky bit (issue #2351) does not reach this file's own lifecycle: it
# restricts only unlinking or renaming a file one does not own, and the
# prompt file is created, and swept by the subreaper's `--cleanup`, as the
# same user throughout.
#
# Launched under the child-subreaper wrapper, not directly: Grok starts every
# `run_terminal_command` in its own session, so `run_model_stage`'s own
# process-group kill (`kill -TERM -$pid`) ends Grok but leaves its last
# command running, reparented to PID 1 ("Beyond the ten questions" section,
# "Containing them", in the record). The wrapper calls
# `prctl(PR_SET_CHILD_SUBREAPER)` before forking Grok, so anything Grok
# leaves behind reparents to the wrapper instead and is swept — see
# deploy/docker/grok-subreaper.py's own header for the mechanism. `exec`
# still applies to the *wrapper*, so it, not a shell, is what keeps this
# backgrounded job's pid and process group; the wrapper's own fork for Grok
# is one level the group-kill does not need to see, because the wrapper
# itself forwards the signal and waits for the sweep.
#
# LANE (issue #2246, D30), when non-empty, forces the credential path by
# switching `GROK_HOME` to one of two directories *before* the prompt-file
# logic below ever reads it — the mirror image of
# `substrate_claude_code_exec`'s own env-var switch, because Grok's own
# precedence is the mirror image of Claude Code's (a stored session beats a
# key) and, unlike Claude Code, the pin that forces either path
# (`[auth] preferred_method` in `config.toml`) lives in a *file*, not an
# environment variable — so forcing either lane means pointing `GROK_HOME` at
# the directory whose seeded `config.toml` pins it, never merely clearing an
# environment variable. `subscription` points at the same directory this
# adapter has always used (whatever `GROK_HOME` already named, unchanged —
# the directory a device-code login writes `auth.json` into, and whose
# `config.toml` `entrypoint.sh` seeds pinned `oidc`) and clears `XAI_API_KEY`
# and its legacy name `GROK_CODE_XAI_API_KEY`, so a key present on the node
# can never be read once this lane is forced. `api` switches to the sibling
# key-only directory `entrypoint.sh` seeds pinned `api_key` and never writes
# a login into — `GROK_HOME_API`, defaulting to a subdirectory of the
# subscription one so no second volume is needed (both live "on the
# grok-config volume", not a new one). Empty LANE (a caller that never drew
# a lane at all — `run_model_stage` only forces one when at least one
# credential is present, D30's own "Presence" rule) leaves `GROK_HOME`
# exactly as it already is, same as Claude Code's own unmanaged case.
substrate_grok_build_exec() {
  local model="$1" resume_session_id="$2" lane="${3:-}" prompt_file prompt_dir
  local sub_home="${GROK_HOME:-$HOME/.grok-run}"
  case "$lane" in
    subscription)
      export GROK_HOME="$sub_home"
      unset XAI_API_KEY GROK_CODE_XAI_API_KEY
      ;;
    api)
      export GROK_HOME="${GROK_HOME_API:-$sub_home/api-only}"
      ;;
  esac
  prompt_dir="${TMPDIR:-/tmp}"
  if [[ -n "${GROK_HOME:-}" && -d "$GROK_HOME" && -w "$GROK_HOME" ]]; then
    prompt_dir="$GROK_HOME"
  fi
  prompt_file="$(mktemp "$prompt_dir/grok-prompt.XXXXXX")"
  cat >"$prompt_file"
  chgrp stage "$prompt_file" 2>/dev/null || true
  chmod 640 "$prompt_file"
  local -a args=(-m "$model" --permission-mode bypassPermissions \
    --output-format streaming-messages-json --include-partial-messages \
    --prompt-file "$prompt_file")
  [[ -n "$resume_session_id" ]] && args+=(-r "$resume_session_id")
  exec "$SUBSTRATE_GROK_BUILD_SUBREAPER" --cleanup "$prompt_file" -- grok "${args[@]}"
}

# Over a Grok failure envelope — `is_error: true`, no `result`, its text in
# an `errors` array instead (docs/reviews/2026-10-06-grok-build-evaluation.md
# §8) — rewrites it onto the fields lib/stage-attempt.sh's `stage_api_refusal`/
# `stage_api_refusal_class` read, so a Grok refusal classifies exactly as a
# Claude Code one does, with zero changes to either classifier. Left as given
# whenever the envelope does not match that shape (a success, or anything
# this image's own readers have never seen Grok produce), so this is safe to
# run over every terminal line unconditionally.
#
#   result            the `errors` entries, joined — the API's own words,
#                      same as `terminal_reason`/`result` already carry for
#                      Claude Code.
#   api_error_status   the status Grok prints in parentheses (`(401)`) or as
#                      `"http_status": NNN`, or 429 for the two 429 texts
#                      that carry no status of their own.
#   terminal_reason    `"api_error"` for an authentication failure (so that
#                      `stage_api_refusal`'s existing `$auth` test names it
#                      `authentication_failed`), `"credit_exhausted"` for
#                      xAI's credit/spending-limit text, otherwise unset —
#                      `stage_api_refusal` falls back to `api_error_<status>`
#                      only when the reason is empty or `completed`, so
#                      setting `"api_error"` for every failure would hide the
#                      status underneath it.
#
# Run verbatim from the record's own jq program (its own §"Normalising
# failures"), checked there against all eleven captured failure envelopes.
# shellcheck disable=SC2016  # jq's own $t/$s, not the shell's.
SUBSTRATE_GROK_BUILD_NORMALIZE_JQ='
  def grok_status($t):
    first(
      ($t | match("\\(([1-5][0-9]{2})\\)|\"http_status\": *([1-5][0-9]{2})")
          | .captures[] | select(.string != null) | .string | tonumber),
      (if ($t | test("too many requests|some resource has been exhausted"; "i")) then 429 else empty end),
      null);
  if (.is_error == true) and (.result == null) and ((.errors // []) | length > 0) then
    (.errors | map(tostring) | join("\n")) as $t
    | grok_status($t) as $s
    | .result = $t
    | if ($t | test("not signed in|unauthori[sz]ed|\\(401\\)"; "i")) then
        .terminal_reason = "api_error" | (if $s == null then . else .api_error_status = $s end)
      elif ($t | test("used all available credits|spending limit"; "i")) then
        .terminal_reason = "credit_exhausted" | .api_error_status = $s
      elif $s != null then .api_error_status = $s
      else . end
  else . end
'

# Over a *successful* envelope on the subscription lane only (issue #2246,
# D21): xAI's `streaming-messages-json` format reports an unknown cost as the
# literal `0` rather than omitting the field (verified against the adapter
# specification's §"Output Formats" — there is no `cost_is_partial`/
# `usage_is_incomplete` field in this output format to tell a withheld cost
# apart from a genuinely free run the way the richer `json`/`streaming-json`
# formats can), and a subscription run's cost is always unknown, never
# genuinely free — so a `0` on this lane is read as "not measured" and nulled,
# the same degradation `metering_fields` already gives an envelope that never
# carried the field at all. Applied only when the stream's own `init` event
# reports `oauth` (`substrate_grok_build_init_api_key_source` below): a `0` on
# the `api`/key lane is a real, measured zero-cost call and stays exactly as
# given — this is the one thing the acceptance criteria call out by name, and
# why this is a second, separately-gated jq pass rather than folded into
# `SUBSTRATE_GROK_BUILD_NORMALIZE_JQ` above, which runs over every envelope
# regardless of lane.
# shellcheck disable=SC2016  # no shell interpolation in this jq program
SUBSTRATE_GROK_BUILD_NULL_SUBSCRIPTION_COST_JQ='
  (if (.total_cost_usd? // null) == 0 then .total_cost_usd = null else . end)
  | if (.modelUsage? | type) == "object" then
      .modelUsage |= with_entries(
        if (.value? | type) == "object" and (.value.costUSD? // null) == 0
        then .value.costUSD = null else . end)
    else . end
'

# substrate_grok_build_init_api_key_source STREAM_FILE
# Print the stream's own first `system`/`init` event's `apiKeySource`, raw —
# or nothing (returning 1) when the stream carries no readable answer — the
# Grok Build counterpart of lib/substrate-claude-code.sh's own copy, read off
# the identical field name but xAI's own vocabulary (`user`/`oauth`, not
# Claude Code's `ANTHROPIC_API_KEY`/`apiKeyHelper`/`none`/managed-key string).
# Shared by `substrate_grok_build_lane_of` below (the post-run, mapped-to-a-
# lane reading) and `substrate_grok_build_result_line`'s own cost-nulling
# pass above, which needs the raw string rather than the mapped lane since it
# runs ahead of, and independently of, any metering read.
substrate_grok_build_init_api_key_source() {
  local stream_file="$1" source
  [[ -s "$stream_file" ]] || return 1
  source="$(jq -r 'select(type == "object" and .type == "system" and .subtype == "init")
                    | .apiKeySource // empty' "$stream_file" 2>/dev/null | head -n 1)" || true
  [[ -n "$source" ]] || return 1
  printf '%s\n' "$source"
}

# substrate_grok_build_result_line STREAM_FILE
# Print the run's final `result` event, normalised (above), or nothing
# (returning 1) when the stream carries none — otherwise identical to
# lib/substrate-claude-code.sh's own copy: the shape itself (a killed run's
# torn tail; `tail -n 1` over the first match) is unchanged, since Grok's
# `streaming-messages-json` writes the same one-terminal-line-at-the-end
# shape (docs/reviews/2026-10-06-grok-build-evaluation.md §3).
substrate_grok_build_result_line() {
  local stream_file="$1" line source normalized
  [[ -s "$stream_file" ]] || return 1
  line="$(jq -c 'select(type == "object" and .type == "result")' "$stream_file" 2>/dev/null | tail -n 1)" || true
  [[ -n "$line" ]] || return 1
  if normalized="$(jq -c "$SUBSTRATE_GROK_BUILD_NORMALIZE_JQ" <<<"$line" 2>/dev/null)" && [[ -n "$normalized" ]]; then
    line="$normalized"
  fi
  source="$(substrate_grok_build_init_api_key_source "$stream_file" 2>/dev/null)" || source=""
  if [[ "$source" == "oauth" ]] \
     && normalized="$(jq -c "$SUBSTRATE_GROK_BUILD_NULL_SUBSCRIPTION_COST_JQ" <<<"$line" 2>/dev/null)" \
     && [[ -n "$normalized" ]]; then
    line="$normalized"
  fi
  printf '%s\n' "$line"
}

# substrate_grok_build_rejected_rate_limit STREAM_FILE
# Always returns 1: Grok emits no structured rate-limit event equivalent to
# Claude Code's `rate_limit_event` (the record's §8 confirms the documented
# absence). A Grok rate limit still reaches the record — through
# `stage_api_refusal`'s normalised `api_error_429`/`credit_exhausted`, not
# this early-stop path — but only once the run has ended; see
# lib/candidate-select.sh's `detect_and_log_limit_hit` for why the phrase
# matcher is also kept off a Grok stage's output before issue #2135.
substrate_grok_build_rejected_rate_limit() {
  return 1
}

# substrate_grok_build_verdict_rc RC OUT_FILE
# Grok's own exit status is not a verdict (the record's "Beyond the ten
# questions: Exit status"): a run whose tool call is cancelled exits 0 with
# `is_error: true`, and a run that wrote nothing at all also exits 0. Twelve
# of lib/stage-run.sh's thirteen callers branch on what `run_model_stage`
# returns, so an uncorrected 0 would take every one of their success
# branches and parse a refusal as a verdict. Returns 1 in either case, and
# RC unchanged otherwise — including when RC is already non-zero, which
# needs no correction at all.
substrate_grok_build_verdict_rc() {
  local rc="$1" out_file="$2"
  if (( rc == 0 )); then
    if [[ ! -s "$out_file" ]] \
       || jq -e '(.is_error // false) == true' "$out_file" >/dev/null 2>&1; then
      printf '1\n'
      return 0
    fi
  fi
  printf '%s\n' "$rc"
}

# substrate_grok_build_lane_of STREAM_FILE
# Print the credential lane this run actually used — `api` or `subscription`
# — or nothing (returning 1) when the stream carries no readable answer
# (issue #2246, D30). Observed, off `substrate_grok_build_init_api_key_source`
# above, exactly as `substrate_claude_code_lane_of` observes its own: `user`
# bills the key, `oauth` bills whichever session was active (a device-code
# login, since the key-only home never holds one) — xAI's own vocabulary,
# verified against the adapter specification's §"Output Formats". Anything
# else — a vocabulary this adapter does not recognise — is left to the
# caller's own `null` degradation, same as every other envelope-derived field
# this pipeline cannot read.
substrate_grok_build_lane_of() {
  local stream_file="$1" source
  source="$(substrate_grok_build_init_api_key_source "$stream_file")" || return 1
  case "$source" in
    user) printf 'api\n' ;;
    oauth) printf 'subscription\n' ;;
    *) return 1 ;;
  esac
}

# substrate_grok_build_lane_present LANE
# Whether LANE's credential is present on this node right now (issue #2246,
# D30) — asked of this adapter because only it knows its own credential
# vocabulary, the same reasoning `substrate_claude_code_lane_present`'s own
# header gives.
#
# `api`: present when `XAI_API_KEY` or its legacy name `GROK_CODE_XAI_API_KEY`
# is non-empty — the same two names `substrate_grok_build_exec` above clears
# when forcing `subscription`, so presence and forcing never drift apart on
# which names count as "the key".
#
# `subscription`: present iff the subscription home's `auth.json` is
# non-empty — a file-existence check, not a live call, the same reasoning
# `substrate_claude_code_lane_present`'s own copy gives; `-s` rather than
# `-e`, matching `scripts/doctor.sh`'s own presence check for this same file
# (a device-code login writes it in one shot, so a zero-byte file mid-write
# is the one state worth telling apart from "present and readable"). Read
# off `GROK_HOME` as it stands *before* `substrate_grok_build_exec` would
# switch it for a forced `api` launch — this function is asked ahead of any
# launch, to decide whether there is anything to force in the first place,
# so it must see the ambient, unmanaged directory a device-code login
# actually wrote into.
substrate_grok_build_lane_present() {
  local lane="$1"
  case "$lane" in
    api)
      [[ -n "${XAI_API_KEY:-}" || -n "${GROK_CODE_XAI_API_KEY:-}" ]]
      ;;
    subscription)
      [[ -s "${GROK_HOME:-$HOME/.grok-run}/auth.json" ]]
      ;;
    *) return 1 ;;
  esac
}
