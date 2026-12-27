#!/usr/bin/env bash
#
# lib/subscription-login-expiry.sh — the Claude subscription login's own
# expiry warning (agent-ops#2943).
#
# A subscription login (the `subscription` lane, lib/substrate-claude-code.sh)
# lasts about four weeks from the sign-in that created it, whether the node is
# used or not: the CLI stores the deadline as `refreshTokenExpiresAt` in
# `$CLAUDE_CONFIG_DIR/.credentials.json` the moment the login completes, and a
# refresh never moves it later. On 2026-11-13/14 both VM nodes reached that
# deadline unannounced and lost every model stage for hours before an image
# roll happened to restart each container and its credential preflight
# re-probed.
#
# Mirrors the PAT-expiry split (lib/token-expiry.sh, agent-ops#694): one cheap
# read on `scripts/doctor.sh`'s own hourly `--unattended` cadence
# (`subscription_login_expiry_read`, `subscription_login_expiry_parse`), and
# the escalation in `agent-cycle.sh` — no credential access of its own —
# deduplicated per login (`subscription_login_expiry_escalated_for`).
#
# The credential file is mode 600, owned by the stage user (requirement 45e)
# — the Script's own user cannot open it. The read below crosses that
# boundary through lib/stage-boundary.sh's `stage_boundary_capture`, which
# already bounds an untrusted read in time and size; the command it runs as
# the stage user is `jq` itself, extracting only the one field, so the raw
# file — the two live tokens it also carries — never reaches this process. A
# caller must read "nothing extracted" (empty) the same "no evidence" way an
# unreadable `/rate_limit` snapshot already is in lib/token-expiry.sh, never
# as "expires now".

# How many days' notice is worth a human's attention — the same fixed-
# constant reasoning TOKEN_EXPIRY_WARN_DAYS (lib/token-expiry.sh) already
# gives: "a reasonable default, not a decision that needs a human", shared by
# doctor.sh's own warn/ok split and agent-cycle.sh's escalation decision, so
# the two can never drift apart.
# shellcheck disable=SC2034  # read by scripts/doctor.sh and agent-cycle.sh, which source this file
SUBSCRIPTION_LOGIN_WARN_DAYS=7

# subscription_login_expiry_read
# Prints the raw `refreshTokenExpiresAt` value from this node's own
# subscription credential file, or nothing if the file is absent, unreadable,
# or carries no such field. Depends on `stage_boundary_capture`
# (lib/stage-boundary.sh), sourced by this file's own callers.
#
# The `jq` filter runs as the stage user, inside `stage_boundary_capture`'s
# own bounded invocation — never in this process — so only the one extracted
# field ever crosses back; the file's `accessToken`/`refreshToken` secrets
# never do. Accepts the field at either `.claudeAiOauth.refreshTokenExpiresAt`
# (the shape every sign-in this issue's own body read actually wrote) or a
# bare top-level `.refreshTokenExpiresAt`, so a shape this function was never
# shown is still read rather than silently missed.
subscription_login_expiry_read() {
  local dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  stage_boundary_capture 10 64 jq -r -e \
    '(.claudeAiOauth.refreshTokenExpiresAt // .refreshTokenExpiresAt // empty) | tostring' \
    -- "$dir/.credentials.json"
}

# subscription_login_expiry_parse RAW [NOW_EPOCH]
# Prints "<expires_at ISO-8601 UTC>\t<days_remaining>" for RAW — a value from
# `subscription_login_expiry_read` — or nothing (and a non-zero exit) if RAW
# cannot be read as a date, the same "no evidence" rule
# `subscription_login_expiry_read` itself follows. `NOW_EPOCH` is exposed for
# tests to pin the clock; a real caller omits it and gets the wall clock.
#
# RAW's own unit is not nailed down by anything this file was shown (the
# issue that filed this feature read the deadline by hand, never the raw
# field's own unit), so a run of 12 or more digits is read as epoch
# milliseconds — the shape `expiresAt`'s sibling field already uses in every
# Claude Code credentials file this function has been shown — a shorter run
# of digits as epoch seconds, and anything else is given straight to `date
# -d`, which already accepts an ISO-8601 instant.
#
# `days_remaining` floors toward zero rather than going negative, the same
# rule `token_expiry_parse` (lib/token-expiry.sh) follows and for the same
# reason: a login already past its own deadline has stopped authenticating
# at all, which is the credential preflight's own territory
# (`credential_preflight_reopen`, lib/standdown.sh), not this file's — so a
# login with six hours left reads 0 days, never 1 and never -1.
subscription_login_expiry_parse() {
  local raw="${1:-}" now="${2:-}" epoch expires_at days
  [[ -n "$raw" ]] || return 1
  if [[ "$raw" =~ ^[0-9]+$ ]]; then
    if (( ${#raw} >= 12 )); then
      epoch=$(( raw / 1000 ))
    else
      epoch="$raw"
    fi
  else
    epoch="$(date -u -d "$raw" +%s 2>/dev/null)" || return 1
  fi
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  [[ -n "$now" ]] || now="$(date +%s)"
  expires_at="$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || return 1
  days=$(( (epoch - now) / 86400 ))
  (( days < 0 )) && days=0
  printf '%s\t%s\n' "$expires_at" "$days"
}

# subscription_login_expiry_escalated_for NODE EXPIRES_AT < union.jsonl
# Exit 0 when a `subscription-login-expiry-escalated` event for this NODE
# naming this exact EXPIRES_AT already exists in the log on stdin, 1
# otherwise — the same per-credential dedup `token_expiry_escalated_for`
# (lib/token-expiry.sh) uses and for the same reason: a human closing the
# escalation issue without actually signing in again must not reopen the
# gate — every cycle would then refile it until the login is renewed. The
# gate reopens only once the login actually is renewed, which is exactly
# when EXPIRES_AT changes.
subscription_login_expiry_escalated_for() {
  local node="$1" expires_at="$2" hits
  hits="$(jq -r -R -n --arg n "$node" --arg e "$expires_at" '
    [ inputs | select(length > 0) | (fromjson? // empty)
      | select(.event == "subscription-login-expiry-escalated"
               and (.node // "") == $n
               and (.expires_at // "") == $e) ]
    | length
  ' 2>/dev/null || echo 0)"
  [[ "$hits" =~ ^[0-9]+$ ]] && (( hits > 0 ))
}
