#!/usr/bin/env bash
#
# lib/host-facts.sh — the driver-independent half of the host-facts record
# (docs/reference/host-facts-schema.md): the envelope, `host`, `updater` and
# `viewer_probe`. `lib/host-facts-compose.sh` and
# `lib/host-facts-kubernetes.sh` each add their own vantage-specific section
# on top of what this file builds; `scripts/collect-host-facts.sh` is the
# only caller of either.
#
# Every function here holds the same contract `lib/compose-drift.sh` and
# `lib/image-drift.sh` already do: one compact JSON object (or `null` for a
# whole section that does not apply), never a non-zero return, never a
# fabricated value for a fact that could not be read. This runs from a
# collector's own periodic tick, not from inside a heartbeat push, but the
# same discipline applies for the same reason — a degraded fact must not
# abort the record it would otherwise ride along in.

# host_facts_node_name — this node's own identity, the same fallback
# `state-sync.sh` already uses (`NODE_NAME`, or a bare `hostname`), so a
# record and the heartbeat beside it never disagree about whose node they
# describe. Sanitized with the same character class
# `scripts/publish-dashboard.sh` applies to its own `self_node` before
# building a host-facts path, so the collector's write and the dashboard's
# reads always derive the filename from one rule (issue #1344) — a
# `NODE_NAME` containing any other character no longer orphans the self
# card's `host` field.
host_facts_node_name() {
  local raw="${NODE_NAME:-$(hostname 2>/dev/null || echo unknown)}"
  printf '%s' "${raw//[^A-Za-z0-9._-]/-}"
}

# host_facts_mem_available_bytes — `MemAvailable` from /proc/meminfo, in
# bytes, or empty when the file is missing or carries no such field (a
# non-Linux dev box, a heavily sandboxed container).
host_facts_mem_available_bytes() {
  local kb=""
  kb="$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 0
  printf '%s' $(( kb * 1024 ))
}

# host_facts_mem_total_bytes — `MemTotal` from /proc/meminfo, in bytes, or
# empty when unreadable. Not namespaced (the same property
# `host_facts_mem_available_bytes` and lib/memory.sh's own `memory_total_kb`
# already rest on, verified on the ockham node 2026-09-04) — a container
# reads the real host's total, which is what lib/host-budget.sh needs to
# judge the sum of every container's declared ceiling against, not this
# container's own cgroup limit.
host_facts_mem_total_bytes() {
  local kb=""
  kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 0
  printf '%s' $(( kb * 1024 ))
}

# host_facts_cpu_count — the host's own CPU count, from the number of
# `processor` lines in /proc/cpuinfo, or empty when unreadable. Read from
# /proc rather than `nproc` for the same D20 reason
# lib/host-facts-compose.sh's header gives for reading the Docker API over
# `curl` rather than the `docker` CLI: no new base-image package for a
# control-plane question still open at Phase 2. /proc/cpuinfo carries the
# same not-namespaced property /proc/meminfo does — a container sees the
# host's own CPUs, not a cpuset-restricted subset, absent an explicit
# `--cpuset-cpus` this stack never sets.
host_facts_cpu_count() {
  local n=""
  n="$(grep -c '^processor[[:space:]]*:' /proc/cpuinfo 2>/dev/null)"
  [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )) || return 0
  printf '%s' "$n"
}

# host_facts_load_json — {"1m","5m","15m"} from /proc/loadavg, or the JSON
# literal `null` when it cannot be read.
host_facts_load_json() {
  local one="" five="" fifteen=""
  read -r one five fifteen _ < /proc/loadavg 2>/dev/null || { printf 'null'; return 0; }
  [[ -n "$one" && -n "$five" && -n "$fifteen" ]] || { printf 'null'; return 0; }
  jq -nc --argjson a "$one" --argjson b "$five" --argjson c "$fifteen" \
    '{"1m":$a,"5m":$b,"15m":$c}' 2>/dev/null || printf 'null'
}

# host_facts_disk_entry PATH — {"path","free_bytes","total_bytes"}, either
# byte count `null` when `df` cannot read PATH. Free space reuses
# lib/disk-space.sh's own `disk_space_free_kb` so this and doctor.sh's
# existing disk warning can never disagree about what a path's free space
# is.
host_facts_disk_entry() {
  local path="${1:-}" free_kb="" total_kb=""
  free_kb="$(disk_space_free_kb "$path")"
  total_kb="$(df -Pk "$path" 2>/dev/null | awk 'NR == 2 {print $2}')"
  jq -nc --arg path "$path" \
    --argjson free "$( [[ "$free_kb" =~ ^[0-9]+$ ]] && printf '%s' $(( free_kb * 1024 )) || printf 'null' )" \
    --argjson total "$( [[ "$total_kb" =~ ^[0-9]+$ ]] && printf '%s' $(( total_kb * 1024 )) || printf 'null' )" \
    '{path:$path, free_bytes:$free, total_bytes:$total}'
}

# host_facts_default_route_iface — the network interface the kernel's
# default route (destination 0.0.0.0) uses, read straight from
# /proc/net/route so this needs no `ip`/`iproute2` binary this image does
# not carry. Empty when there is no default route, or the file cannot be
# read.
host_facts_default_route_iface() {
  awk '$2 == "00000000" {print $1; exit}' /proc/net/route 2>/dev/null
}

# host_facts_egress_mtu — the MTU of the interface the default route uses
# (/sys/class/net/<iface>/mtu), or empty when there is no default route or
# the sysfs file cannot be read.
host_facts_egress_mtu() {
  local iface="" mtu=""
  iface="$(host_facts_default_route_iface)"
  [[ -n "$iface" ]] || return 0
  mtu="$(cat "/sys/class/net/$iface/mtu" 2>/dev/null)"
  [[ "$mtu" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$mtu"
}

# host_facts_network_json — {"egress_mtu","docker_mtu_configured","mtu_match"}.
# `docker_mtu_configured` falls back to 1500, the same default
# deploy/docker/compose.yaml's own `driver_opts` uses when `DOCKER_MTU` is
# unset, so the two can never disagree about what "unset" means.
host_facts_network_json() {
  local egress_mtu="" configured="${DOCKER_MTU:-1500}"
  egress_mtu="$(host_facts_egress_mtu)"
  [[ "$configured" =~ ^[0-9]+$ ]] || configured=1500
  jq -nc \
    --argjson egress "$( [[ "$egress_mtu" =~ ^[0-9]+$ ]] && printf '%s' "$egress_mtu" || printf 'null' )" \
    --argjson configured "$configured" \
    '{egress_mtu:$egress, docker_mtu_configured:$configured,
      mtu_match:(if $egress == null then null else $egress == $configured end)}'
}

# host_facts_host_json STATE_DIR WORKSPACE_ROOT — the shared `host` section:
# memory (available and total), CPU count, load, disk on both named paths,
# and network. `mem_total_bytes`/`cpu_count` are what lib/host-budget.sh
# compares the compose driver's declared-ceiling sum against (issue #757) —
# carried here, not in the compose-only `budget` section, because they are
# facts about the host itself, true under either driver, unlike the sum
# they bound.
host_facts_host_json() {
  local state_dir="${1:-}" workspace_root="${2:-}" mem="" mem_total="" cpu_count=""
  mem="$(host_facts_mem_available_bytes)"
  mem_total="$(host_facts_mem_total_bytes)"
  cpu_count="$(host_facts_cpu_count)"
  jq -nc \
    --argjson mem "$( [[ "$mem" =~ ^[0-9]+$ ]] && printf '%s' "$mem" || printf 'null' )" \
    --argjson mem_total "$( [[ "$mem_total" =~ ^[0-9]+$ ]] && printf '%s' "$mem_total" || printf 'null' )" \
    --argjson cpu_count "$( [[ "$cpu_count" =~ ^[0-9]+$ ]] && printf '%s' "$cpu_count" || printf 'null' )" \
    --argjson load "$(host_facts_load_json)" \
    --argjson state_disk "$(host_facts_disk_entry "$state_dir")" \
    --argjson workspace_disk "$(host_facts_disk_entry "$workspace_root")" \
    --argjson network "$(host_facts_network_json)" \
    '{mem_available_bytes:$mem, mem_total_bytes:$mem_total, cpu_count:$cpu_count, load:$load,
      disk:{state_dir:$state_disk, workspace_root:$workspace_disk},
      network:$network}'
}

# host_facts_updater_ledger_tail LEDGER_DIR [N] — the last N (default 5)
# parsed entries across *every* `*.jsonl` in LEDGER_DIR, merged and ordered
# by each entry's own `ts`, oldest first, as a JSON array.
#
# Every file in the directory, not one named for the querying node. The
# ledger's only writer (`deploy/docker/watchtower-pre-update.sh`) keys each
# file by the *writing container's* own `$HOSTNAME`, which on this stack is
# a Docker-generated container ID; this collector knows only `NODE_NAME`
# ("poetic-1"). The two can never be equal, so reading a single
# `<NODE_NAME>.jsonl` published `ledger_tail: []` on every compose node
# while a populated ledger sat beside it in the same directory —
# indistinguishable from a genuinely empty ledger, and exactly the
# wrong-but-plausible fact `docs/reference/host-facts-schema.md`'s "null, never a
# fabricated number" contract exists to prevent. Reading the whole directory is
# also what `lib/updater-health.sh`'s own cross-generation scan already
# does for the same reason: a roll's replacement writes under a new
# container ID, so one node's updater history is spread across files by
# construction.
#
# The directory is this node's own `state_dir` — a peer's copy lands under
# `<peers_dir>/<peer>/`, never here — so every file in it is this node's
# own history. Sibling *services* do share it (the scheduler and dashboard
# containers hold the same state volume), which is why each entry keeps its
# own `service` field: that, not the filename, is what tells one service's
# line from another's now that they are read together.
#
# `tail -q -n "$n"` per file before the merge bounds the read without
# changing the answer: each file is append-ordered by `ts`, so the global
# newest N is always a subset of the per-file newest N. `-R` (raw input) so
# one malformed line is skipped rather than aborting the whole parse — the
# same discipline `lib/updater-health.sh`'s own line-at-a-time reads hold,
# and the reason this is not a plain `jq -cs .` slurp. Empty array when the
# directory is missing, holds no `.jsonl` file, or every line in it is
# malformed — never fatal to the caller.
host_facts_updater_ledger_tail() {
  local ledger_dir="${1:-}" n="${2:-5}" f="" found=0
  [[ -d "$ledger_dir" ]] || { printf '[]'; return 0; }
  for f in "$ledger_dir"/*.jsonl; do
    [[ -f "$f" ]] && { found=1; break; }
  done
  (( found )) || { printf '[]'; return 0; }
  tail -q -n "$n" "$ledger_dir"/*.jsonl 2>/dev/null \
    | jq -Rc '[try fromjson catch empty]' 2>/dev/null \
    | jq -sc --argjson n "$n" 'map(.[]) | sort_by(.ts // "") | .[-$n:]' 2>/dev/null \
    || printf '[]'
}

# host_facts_parse_last_session LOG-TEXT —
# {"ts","failed","scanned","updated","conflict_failed"} from the newest
# `Session done Failed=<n> Scanned=<n> Updated=<n>` line in LOG-TEXT (a
# watchtower container's own log), `null` when no such line is present.
# `ts` is whatever ISO-ish timestamp the log line itself leads with,
# verbatim, `null` when the line carries none this can recognise — never
# guessed from the collector's own clock, which describes when this ran,
# not when the session finished. `conflict_failed` is how many of that
# session's own `failed` are explained by a *different* compose project on
# the same shared host trying to recreate a container it does not own —
# counted from LOG-TEXT's `Conflict. The container name "..." is already in
# use` lines, watchtower's own wording for that case (see the "One
# disagreement no hook can close" comment in deploy/docker/compose.yaml and
# agent-ops#1099/#1944). `conflict_failed == failed` means the whole count
# is this known, non-paging noise; `conflict_failed < failed` leaves some
# unexplained and worth a closer look. Only counted when `failed>0`; `0`
# otherwise — never omitted, so a reader can always compare it to `failed`
# without first checking whether the field is present. Counted only across
# the newest session's own lines — from just after the *previous*
# `Session done` line (if any) through the newest one — never the whole of
# LOG-TEXT: a 200-line tail can span several polling cycles, and counting a
# prior session's own Conflict lines against this one's `failed` is exactly
# how `conflict_failed` ends up exceeding `failed`, which breaks the
# `conflict_failed <= failed` invariant this field exists to provide.
host_facts_parse_last_session() {
  local line=""
  line="$(grep -aF 'Session done' <<<"${1:-}" 2>/dev/null | tail -n 1)"
  [[ -n "$line" ]] || { printf 'null'; return 0; }
  local ts="" failed="" scanned="" updated="" conflict_failed=0
  # logrus's default text formatter fronts every line with `time="<ts>"
  # level=..."` — the timestamp watchtower itself stamped the session with,
  # never this collector's own clock.
  ts="$(grep -aoE 'time="[^"]+"' <<<"$line" | head -n 1 | sed -e 's/^time="//' -e 's/"$//')"
  failed="$(grep -aoE 'Failed=[0-9]+' <<<"$line" | head -n 1 | cut -d= -f2)"
  scanned="$(grep -aoE 'Scanned=[0-9]+' <<<"$line" | head -n 1 | cut -d= -f2)"
  updated="$(grep -aoE 'Updated=[0-9]+' <<<"$line" | head -n 1 | cut -d= -f2)"
  [[ "$failed" =~ ^[0-9]+$ && "$scanned" =~ ^[0-9]+$ && "$updated" =~ ^[0-9]+$ ]] || { printf 'null'; return 0; }
  if (( failed > 0 )); then
    local session_lines="" last_n="" prev_n=0
    last_n="$(grep -anF 'Session done' <<<"${1:-}" 2>/dev/null | tail -n 1 | cut -d: -f1)"
    prev_n="$(grep -anF 'Session done' <<<"${1:-}" 2>/dev/null | tail -n 2 | head -n 1 | cut -d: -f1)"
    [[ "$prev_n" =~ ^[0-9]+$ && "$prev_n" != "$last_n" ]] || prev_n=0
    session_lines="$(sed -n "$((prev_n + 1)),${last_n}p" <<<"${1:-}")"
    conflict_failed="$(grep -acF 'Conflict. The container name' <<<"$session_lines" 2>/dev/null)"
  fi
  jq -nc \
    --argjson ts "$( [[ -n "$ts" ]] && jq -nc --arg t "$ts" '$t' || printf 'null' )" \
    --argjson failed "$failed" --argjson scanned "$scanned" --argjson updated "$updated" \
    --argjson conflict_failed "$conflict_failed" \
    '{ts:$ts, failed:$failed, scanned:$scanned, updated:$updated, conflict_failed:$conflict_failed}'
}

# host_facts_updater_json STATE_DIR [LOG-TEXT] — the `updater` section: the
# ledger tail plus, when LOG-TEXT is given, the last session result parsed
# from it. `null` whole when neither the ledger directory nor any log text
# exists — no updater runs on this node at all. Takes no node name: the
# ledger is keyed by the writing container's hostname, never by
# `NODE_NAME`, so there is nothing here for one to select (see
# `host_facts_updater_ledger_tail`).
host_facts_updater_json() {
  local state_dir="${1:-}" log_text="${2:-}" ledger_dir=""
  ledger_dir="$state_dir/updater-ledger"
  if [[ ! -d "$ledger_dir" && -z "$log_text" ]]; then
    printf 'null'
    return 0
  fi
  jq -nc \
    --argjson tail "$(host_facts_updater_ledger_tail "$ledger_dir")" \
    --argjson last "$(host_facts_parse_last_session "$log_text")" \
    '{ledger_tail:$tail, last_session:$last}'
}

# host_facts_viewer_probe_reason RC HTTP-CODE STDERR-TEXT — the `reason`
# string for a failed fetch, diagnosable from the digest alone without a
# live login: a DNS/connect-level failure (curl exit 6/7) and a timeout
# (curl exit 28) read distinctly from a non-2xx HTTP response (curl exit 22,
# whose status `host_facts_viewer_probe_one` captures via `-w '%{http_code}'`
# since `-f` suppresses the body on that path), each tagged with curl's own
# exit code. STDERR-TEXT, when curl wrote one, is appended verbatim
# (collapsed to one line) for whatever further detail curl itself captured.
host_facts_viewer_probe_reason() {
  local rc="${1:-}" http_code="${2:-}" stderr_text="${3:-}" detail=""
  case "$rc" in
    6|7) detail="connection failed (curl exit $rc)" ;;
    28) detail="timed out (curl exit $rc)" ;;
    22)
      if [[ -n "$http_code" && "$http_code" != "000" ]]; then
        detail="http $http_code"
      else
        detail="http error (curl exit $rc)"
      fi
      ;;
    0) detail="empty response" ;;
    *) detail="curl exit $rc" ;;
  esac
  stderr_text="$(printf '%s' "$stderr_text" | tr '\n' ' ')"
  stderr_text="${stderr_text#"${stderr_text%%[![:space:]]*}"}"
  stderr_text="${stderr_text%"${stderr_text##*[![:space:]]}"}"
  if [[ -n "$stderr_text" ]]; then
    printf '%s: %s' "$detail" "$stderr_text"
  else
    printf '%s' "$detail"
  fi
}

# host_facts_viewer_probe_unwrap BODY — strips `scripts/publish-dashboard.sh`'s
# own data.js wrapper (a leading `// Generated by publish-dashboard.sh at …`
# comment line, then `window.DASHBOARD_DATA = `, then a trailing `;`) off
# BODY, so the JSON payload it wraps can be parsed on its own. Prints BODY
# unchanged when it does not look wrapped (no leading `//` comment), so a
# caller can tell "unwrapped, now try parsing that" apart from "already
# plain JSON" by comparing the result against its input.
#
# The trailing strip tests the last character (`${var: -1}`) and slices
# (`${var:0:-1}`) rather than matching a `%` suffix pattern. Bash removes a
# `%` pattern by scanning backward from the end of the string and stopping
# at the first match, so the cost is proportional to the distance from the
# end to the match — and to the whole string when nothing matches at all.
# Measured against a 1MB body (bash 5.2.21): a one-character literal
# pattern matching at the end costs ~39ms, the same pattern against a body
# not ending in that character ~42s — so minutes at data.js's real size.
# Whether the pattern ends in a wildcard makes no difference to this:
# `host_facts_viewer_probe_one`'s own `${raw%$'\n'*}` below is cheap only
# because curl's separator newline sits four bytes from the end, and that
# same expansion costs ~30s when the newline it matches is at the start.
#
# A real data.js body does end `};` + newline where this strips it, so both
# patterns would in fact match — and so be fast — against the shape the
# publisher emits: curl's own `-w '\n%{http_code}'` separator consumes only
# its own added newline, not data.js's, and `redact` (`lib/redact.sh`) is a
# `sed` filter, which preserves the payload's absent final newline rather
# than adding one. Slicing is what this uses anyway, because its cost does
# not depend on the tail at all: a body merely *close* to that shape — a
# truncated fetch, a publisher change, a redaction that rewrites the tail —
# cannot turn one probe into a multi-minute stall. `curl`'s `--max-time`
# bounds only the fetch, so such a stall would land in every collector tick
# rather than as a clean timeout.
host_facts_viewer_probe_unwrap() {
  local body="${1:-}" unwrapped="${1:-}"
  [[ "$unwrapped" == '//'* ]] || { printf '%s' "$body"; return 0; }
  unwrapped="${unwrapped#*$'\n'}"
  unwrapped="${unwrapped#window.DASHBOARD_DATA = }"
  [[ "${unwrapped: -1}" == $'\n' ]] && unwrapped="${unwrapped:0:-1}"
  [[ "${unwrapped: -1}" == ';' ]] && unwrapped="${unwrapped:0:-1}"
  printf '%s' "$unwrapped"
}

# host_facts_viewer_probe_one NODE URL [CURL-CMD] — one entry's own value:
# {"ok":true,"bytes":N,"seconds":N} on a fetch that both succeeds and parses
# as JSON, {"ok":false,"bytes":null,"seconds":null,"reason":"..."} otherwise,
# the reason built by `host_facts_viewer_probe_reason` above. CURL-CMD
# defaults to `curl`; the test suite points it at a fixture standing in for
# the network, the same override shape `IMAGE_DRIFT_CURL_CMD` already gives
# `lib/image-drift.sh`.
#
# A real dashboard's data.js (`scripts/publish-dashboard.sh`) is never bare
# JSON — it is JavaScript: a leading comment line, then
# `window.DASHBOARD_DATA = {...};`. A body that fails a direct parse is
# retried through `host_facts_viewer_probe_unwrap` before being called
# unparseable, so a real payload reaches ok:true the same as the plain-JSON
# fixtures the test suite serves always have (agent-ops#2934).
host_facts_viewer_probe_one() {
  local node="${1:-}" url="${2:-}" curl_cmd="${3:-${HOST_FACTS_CURL_CMD:-curl}}"
  local start="" end="" raw="" body="" http_code="" rc=0 seconds=""
  local stderr_file="" stderr_text="" unwrapped=""
  stderr_file="$(mktemp 2>/dev/null || printf '/dev/null')"
  start="$(date +%s.%N 2>/dev/null || date +%s)"
  raw="$($curl_cmd -g -fsS --max-time "${HOST_FACTS_VIEWER_PROBE_TIMEOUT:-20}" -w '\n%{http_code}' "$url" 2>"$stderr_file")"
  rc=$?
  end="$(date +%s.%N 2>/dev/null || date +%s)"
  if [[ "$stderr_file" != /dev/null ]]; then
    stderr_text="$(<"$stderr_file")"
    rm -f "$stderr_file"
  fi
  seconds="$(awk -v s="$start" -v e="$end" 'BEGIN{printf "%.3f", e - s}' 2>/dev/null || echo 0)"
  if [[ "$raw" == *$'\n'* ]]; then
    http_code="${raw##*$'\n'}"
    body="${raw%$'\n'*}"
  else
    body="$raw"
    http_code=""
  fi
  if (( rc != 0 )) || [[ -z "$body" ]]; then
    local reason=""
    reason="$(host_facts_viewer_probe_reason "$rc" "$http_code" "$stderr_text")"
    jq -nc --arg r "$reason" \
      '{ok:false, bytes:null, seconds:null, reason:$r}' 2>/dev/null \
      || printf '{"ok":false,"bytes":null,"seconds":null,"reason":"curl exit %s"}' "$rc"
    return 0
  fi
  if jq -e . >/dev/null 2>&1 <<<"$body"; then
    jq -nc --argjson bytes "${#body}" --argjson seconds "$seconds" \
      '{ok:true, bytes:$bytes, seconds:$seconds, reason:null}'
    return 0
  fi
  unwrapped="$(host_facts_viewer_probe_unwrap "$body")"
  if [[ "$unwrapped" != "$body" ]] && jq -e . >/dev/null 2>&1 <<<"$unwrapped"; then
    jq -nc --argjson bytes "${#body}" --argjson seconds "$seconds" \
      '{ok:true, bytes:$bytes, seconds:$seconds, reason:null}'
    return 0
  fi
  jq -nc --argjson bytes "${#body}" \
    '{ok:false, bytes:$bytes, seconds:null, reason:"body did not parse as JSON"}'
}

# host_facts_viewer_url_template — the viewer-probe URL template,
# AGENT_OPS_VIEWER_URL_TEMPLATE-overridable, scripts/collect-host-facts.sh's
# only caller. Kept as its own function, rather than inlined at the call
# site, because bash's `${VAR:-default}` expansion treats the first
# unescaped `}` inside the *default* text as closing the expansion — the
# embedded `{node}` placeholder's own `}` would otherwise close it early and
# silently mangle the default to `https://{node/data.js}` whenever the env
# var is unset or empty, which curl's own URL globbing then expands to the
# literal hostname `node` for every target (agent-ops#2779/#2528). The
# escaped `\}` below is what keeps the placeholder intact; do not "simplify"
# it back to a bare `}`.
host_facts_viewer_url_template() {
  printf '%s' "${AGENT_OPS_VIEWER_URL_TEMPLATE:-https://{node\}/data.js}"
}

# host_facts_viewer_probe_json NODE-LIST URL-TEMPLATE [CURL-CMD] — the whole
# `viewer_probe` object, one key per line of NODE-LIST (blank lines
# skipped). URL-TEMPLATE carries a literal `{node}` this substitutes each
# node's name into — the caller decides the scheme, host suffix and port
# (see scripts/collect-host-facts.sh), this file only runs the probe.
host_facts_viewer_probe_json() {
  local node_list="${1:-}" url_template="${2:-}" curl_cmd="${3:-}"
  local out="{}" node="" url="" entry=""
  [[ -n "$url_template" ]] || { printf '{}'; return 0; }
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    url="${url_template//\{node\}/$node}"
    entry="$(host_facts_viewer_probe_one "$node" "$url" "$curl_cmd")"
    out="$(jq -nc --argjson o "$out" --arg n "$node" --argjson e "$entry" '$o + {($n): $e}' 2>/dev/null || printf '%s' "$out")"
  done <<<"$node_list"
  printf '%s' "$out"
}

# host_facts_viewer_probe_fold_json FILE MAX_AGE_SECONDS [NOW_EPOCH] — the
# `viewer_probe` object folded in from a sibling process's own record, when
# FILE exists, parses, and its own `generated_at` is no older than
# MAX_AGE_SECONDS; prints nothing and returns 1 otherwise, which tells the
# caller to fall back to running `host_facts_viewer_probe_json` itself
# exactly as it did before this function existed.
#
# FILE is `deploy/docker/compose.yaml`'s `viewer-probe` sidecar's own
# output (owner decision #1358, agent-ops#2788): that service shares the
# `tailscale` sidecar's namespace, the route `scripts/collect-host-facts.sh`'s
# own container never has, and writes its result on the same interval this
# reads against. On a `local` or bare node — no sidecar, so no file — this
# always returns 1, and the caller's existing direct probe (which has no
# route either, and says so honestly) is the whole answer, exactly as #1358
# intended.
#
# NOW_EPOCH is overridable so the test suite can pin "now" without a live
# clock race; every real caller leaves it unset and gets the system clock.
host_facts_viewer_probe_fold_json() {
  local file="${1:-}" max_age="${2:-}" now="${3:-}"
  local generated_at="" gen_epoch="" age="" viewer_probe=""
  [[ -f "$file" ]] || return 1
  [[ "$max_age" =~ ^[0-9]+$ ]] || return 1
  generated_at="$(jq -r '.generated_at // empty' "$file" 2>/dev/null)"
  [[ -n "$generated_at" ]] || return 1
  gen_epoch="$(date -u -d "$generated_at" +%s 2>/dev/null)" || return 1
  now="${now:-$(date -u +%s)}"
  age=$(( now - gen_epoch ))
  (( age <= max_age )) || return 1
  viewer_probe="$(jq -c '.viewer_probe // empty' "$file" 2>/dev/null)"
  [[ -n "$viewer_probe" ]] || return 1
  printf '%s' "$viewer_probe"
}
