#!/usr/bin/env bash
# Three-phase acceptance run of the faults-lab stack, driven through
# manteion's HTTP API with curl: one experiment, phases
#   plain                  demo-browse load, no fault
#   catalog-latency-50ms   the same load, +50 ms inline latency on productcatalogservice
#   plain-end              the same load, no fault
# and a check that all three phases ran and produced results.
#
#   scripts/lab-smoke.sh [--out FILE]
#
# See usage() below for the environment it reads and its exit codes.
#
# Safety: the fault rule is created disabled. Once the script starts enabling
# it, an EXIT trap puts it back to disabled on every exit (success included),
# and on failure or Ctrl-C/TERM it also cancels the experiment while that is
# not terminal, so no fault stays served after the script ends.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/lab-smoke.sh [--out FILE]

Runs one three-phase experiment (plain, +50 ms latency on
productcatalogservice, plain) against the Go bed through manteion's API and
checks that every phase completed with requests.

Options:
  --out FILE   also write a JSON summary to FILE:
               {experiment_id, rule_id, dataset_id, status,
                phases:[{name, status, request_count, error_count,
                         http_failures, p50_ms, p95_ms, p99_ms}]}
  -h, --help   show this text

Environment:
  MANTEION     base URL of manteion's API (for example http://127.0.0.1:18080).
  LAB_SSH      ssh destination of the k3s box (user@host). Used only when
               MANTEION is unset: the script then opens its own tunnel
                 ssh -L 18080:127.0.0.1:18080 $LAB_SSH \
                   kubectl -n faults-lab port-forward --address 127.0.0.1 \
                   svc/manteion 18080:8080
               and closes it on exit. One of MANTEION and LAB_SSH is required.
  SMOKE_READY_TIMEOUT_S      wait for /readyz and alive bed instances (default 300)
  SMOKE_BOOTSTRAP_TIMEOUT_S  wait for dataset demo-products and workflow
                             demo-browse (default 120)
  SMOKE_RUN_TIMEOUT_S        wait for the experiment to end (default 900)
  SMOKE_POLL_S               experiment poll interval (default 5)

Output: rule_id=<id> and experiment_id=<id> on stdout as soon as they exist,
then a per-phase result table. Progress and errors go to stderr.

Exit status: 0 the run succeeded; 1 it failed (not ready, an API refusal,
a timeout, or a phase without results); 2 bad usage; 130/143 interrupted.
Requires curl and jq (and ssh for the tunnel).
EOF
}

OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --out)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "lab-smoke: --out needs a file" >&2; usage >&2; exit 2; }
      OUT="$2"; shift 2 ;;
    --out=*) OUT="${1#--out=}"; [ -n "$OUT" ] || { usage >&2; exit 2; }; shift ;;
    *) echo "lab-smoke: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

NS=faults-lab
TUNNEL_PORT=18080
DATASET_NAME=demo-products
WORKFLOW_ID=demo-browse
FAULT_SERVICE=productcatalogservice
BED_SERVICES="frontend productcatalogservice currencyservice cartservice recommendationservice adservice"
READY_TIMEOUT="${SMOKE_READY_TIMEOUT_S:-300}"
BOOT_TIMEOUT="${SMOKE_BOOTSTRAP_TIMEOUT_S:-120}"
RUN_TIMEOUT="${SMOKE_RUN_TIMEOUT_S:-900}"
POLL_S="${SMOKE_POLL_S:-5}"

for v in READY_TIMEOUT BOOT_TIMEOUT RUN_TIMEOUT POLL_S; do
  case "${!v}" in '' | *[!0-9]*) echo "lab-smoke: $v must be a whole number of seconds" >&2; exit 2 ;; esac
done

log() { echo "lab-smoke: $*" >&2; }
die() { log "$*"; exit 1; }

for tool in curl jq; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not on PATH"
done

# State the EXIT trap acts on.
WORK=""
TUNNEL_PID=""
RULE_ID=""
EXP_ID=""
ARMED=0        # 1 once the script has started enabling the rule
INTERRUPTED=0

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lab-smoke.XXXXXX")"

# api METHOD PATH [BODY_FILE] [MAX_TIME_S]: sets CODE (000 when curl itself
# failed) and leaves the response body in $WORK/resp. Never fails, so the
# caller decides what a status means.
CODE=000
api() {
  local method="$1" path="$2" body="${3:-}" max="${4:-30}"
  : > "$WORK/resp"
  if [ -n "$body" ]; then
    CODE="$(curl -sS -o "$WORK/resp" -w '%{http_code}' --connect-timeout 5 --max-time "$max" \
      -X "$method" -H 'Accept: application/json' -H 'Content-Type: application/json' \
      --data-binary "@$body" "$MANTEION$path" 2> "$WORK/curl.err")" || CODE=000
  else
    CODE="$(curl -sS -o "$WORK/resp" -w '%{http_code}' --connect-timeout 5 --max-time "$max" \
      -X "$method" -H 'Accept: application/json' \
      "$MANTEION$path" 2> "$WORK/curl.err")" || CODE=000
  fi
  [ -n "$CODE" ] || CODE=000
}

# What went wrong with the last call, for error messages.
last_error() {
  if [ "$CODE" = 000 ]; then
    tr '\n' ' ' < "$WORK/curl.err" | cut -c1-300
  else
    printf 'HTTP %s: ' "$CODE"
    tr '\n' ' ' < "$WORK/resp" | cut -c1-300
  fi
}

# expect CODE... : die unless the last call returned one of the codes.
expect() {
  local what="$1"; shift
  local c
  for c in "$@"; do [ "$CODE" = "$c" ] && return 0; done
  die "$what failed ($(last_error))"
}

cleanup() {
  local rc=$?
  trap '' INT TERM
  set +e
  # Rule first: disabling it stops the fault at once, whatever cancel then takes.
  if [ "$ARMED" = 1 ] && [ -n "$RULE_ID" ]; then
    local disabled=0
    if jq '.enabled = false' "$WORK/rule.json" > "$WORK/rule-off.json" 2> /dev/null; then
      api PUT "/api/v1/rules/$RULE_ID" "$WORK/rule-off.json"
      [ "$CODE" = 200 ] && [ "$(jq -r '.enabled' "$WORK/resp" 2> /dev/null)" = false ] && disabled=1
    fi
    if [ "$disabled" = 1 ]; then
      log "rule $RULE_ID disabled"
    else
      log "WARNING: could not disable rule $RULE_ID ($(last_error)); disable it by hand: GET $MANTEION/api/v1/rules/$RULE_ID, then PUT it back with \"enabled\": false"
      [ "$rc" -ne 0 ] || rc=1
    fi
  fi
  if [ -n "$EXP_ID" ] && { [ "$rc" -ne 0 ] || [ "$INTERRUPTED" = 1 ]; }; then
    local st=""
    api GET "/api/v1/experiments/$EXP_ID"
    [ "$CODE" = 200 ] && st="$(jq -r '.status // ""' "$WORK/resp" 2> /dev/null)"
    case "$st" in
      completed | failed | cancelled) ;;
      *)
        log "cancelling experiment $EXP_ID (status ${st:-unknown})"
        api POST "/api/v1/experiments/$EXP_ID/cancel" "" 180
        if [ "$CODE" = 200 ]; then
          log "experiment $EXP_ID cancelled"
        else
          log "WARNING: cancel of experiment $EXP_ID failed ($(last_error)); cancel it by hand: POST $MANTEION/api/v1/experiments/$EXP_ID/cancel"
        fi ;;
    esac
  fi
  if [ -n "$TUNNEL_PID" ]; then
    kill "$TUNNEL_PID" 2> /dev/null
    wait "$TUNNEL_PID" 2> /dev/null
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -rf -- "$WORK"
  fi
  exit "$rc"
}
on_signal() {
  INTERRUPTED=1
  log "interrupted"
  exit "$1"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# --- where manteion is ------------------------------------------------------
if [ -z "${MANTEION:-}" ]; then
  [ -n "${LAB_SSH:-}" ] || die "set MANTEION (manteion's base URL) or LAB_SSH (ssh destination of the k3s box, user@host) so the script can open its own tunnel"
  command -v ssh > /dev/null 2>&1 || die "ssh is required for the LAB_SSH tunnel"
  log "opening tunnel 127.0.0.1:$TUNNEL_PORT -> $NS/svc/manteion:8080 through $LAB_SSH"
  # A background job of this non-interactive shell ignores SIGINT, so Ctrl-C
  # leaves the tunnel up for the cleanup calls; the EXIT trap kills it.
  ssh -o BatchMode=yes -o ExitOnForwardFailure=yes \
    -L "$TUNNEL_PORT:127.0.0.1:$TUNNEL_PORT" "$LAB_SSH" \
    kubectl -n "$NS" port-forward --address 127.0.0.1 svc/manteion "$TUNNEL_PORT:8080" \
    < /dev/null > "$WORK/tunnel.log" 2>&1 &
  TUNNEL_PID=$!
  MANTEION="http://127.0.0.1:$TUNNEL_PORT"
fi
MANTEION="${MANTEION%/}"

tunnel_check() {
  if [ -n "$TUNNEL_PID" ] && ! kill -0 "$TUNNEL_PID" 2> /dev/null; then
    TUNNEL_PID=""
    die "the ssh tunnel exited: $(tr '\n' ' ' < "$WORK/tunnel.log" | cut -c1-300)"
  fi
}

# --- 1. readiness -----------------------------------------------------------
log "waiting up to ${READY_TIMEOUT}s for manteion at $MANTEION and the bed's instances"
deadline=$((SECONDS + READY_TIMEOUT))
ready=0
missing="$BED_SERVICES"
while :; do
  tunnel_check
  api GET /readyz "" 5
  if [ "$CODE" = 200 ]; then
    ready=1
    api GET /api/v1/sdk/instances "" 10
    if [ "$CODE" = 200 ]; then
      missing=""
      for svc in $BED_SERVICES; do
        if ! jq -e --arg s "$svc" 'any(.[]; .service == $s and .status == "alive")' "$WORK/resp" > /dev/null 2>&1; then
          missing="$missing $svc"
        fi
      done
      [ -z "$missing" ] && break
    fi
  else
    ready=0
  fi
  [ "$SECONDS" -lt "$deadline" ] || break
  sleep 3
done
[ "$ready" = 1 ] || die "manteion not ready at $MANTEION after ${READY_TIMEOUT}s ($(last_error))"
[ -z "$missing" ] || die "bed not ready after ${READY_TIMEOUT}s: no alive atropos instance for:$missing"
log "manteion ready; alive: $BED_SERVICES"

log "waiting up to ${BOOT_TIMEOUT}s for dataset $DATASET_NAME and workflow $WORKFLOW_ID (zeus bootstrap)"
deadline=$((SECONDS + BOOT_TIMEOUT))
DATASET_ID=""
have_wf=0
while :; do
  tunnel_check
  if [ -z "$DATASET_ID" ]; then
    api GET /api/v1/zeus/datasets "" 10
    if [ "$CODE" = 200 ]; then
      DATASET_ID="$(jq -r --arg n "$DATASET_NAME" \
        '[.datasets[]? | select(.name == $n and (.size_bytes // 0) > 0)] | sort_by(.created_at) | last | .id // empty' \
        "$WORK/resp" 2> /dev/null || true)"
    fi
  fi
  if [ "$have_wf" = 0 ]; then
    api GET "/api/v1/workflows/$WORKFLOW_ID" "" 10
    [ "$CODE" = 200 ] && have_wf=1
  fi
  [ -n "$DATASET_ID" ] && [ "$have_wf" = 1 ] && break
  [ "$SECONDS" -lt "$deadline" ] || break
  sleep 3
done
[ -n "$DATASET_ID" ] || die "dataset $DATASET_NAME (size_bytes > 0) not in zeus after ${BOOT_TIMEOUT}s; has the zeus bootstrap container finished?"
[ "$have_wf" = 1 ] || die "workflow $WORKFLOW_ID not registered in manteion after ${BOOT_TIMEOUT}s; has the zeus bootstrap container finished?"
log "dataset $DATASET_NAME = $DATASET_ID; workflow $WORKFLOW_ID registered"

# --- 2. fault spec and rule (created disabled) ------------------------------
TS="$(date +%Y%m%d%H%M%S)"
jq -n --arg name "smoke-lat50-$TS" \
  '{name: $name, category: "inline", fault_type: "latency", params: {delay: "50ms"}, duration_ms: 60000}' \
  > "$WORK/spec.json"
api POST /api/v1/faults/specs "$WORK/spec.json"
expect "creating the fault spec" 201
SPEC_ID="$(jq -r '.id' "$WORK/resp")"

jq -n --arg name "smoke-lat50-catalog-$TS" --arg svc "$FAULT_SERVICE" --arg spec "$SPEC_ID" \
  '{name: $name, service: $svc, enabled: false, priority: 100, match: {}, mode: "inline",
    action: {type: "fault_spec", fault_spec_id: $spec}}' > "$WORK/rule-new.json"
api POST /api/v1/rules "$WORK/rule-new.json"
expect "creating the rule" 201
RULE_ID="$(jq -r '.id' "$WORK/resp")"
echo "rule_id=$RULE_ID"

# --- 3. experiment ----------------------------------------------------------
jq -n --arg name "lab-foundation-smoke-$TS" --arg rule "$RULE_ID" --arg ds "$DATASET_ID" --arg wf "$WORKFLOW_ID" '
  def phase($n; $pos; $rules):
    {name: $n, position: $pos, frozen_services: [], persist_cache: false, rule_ids: $rules,
     workflows: [{workflow_id: $wf, vus: 30, rate_rps: 3, duration_sec: 40, dataset_id: $ds}]};
  {name: $name, created_by: "lab-smoke",
   phases: [phase("plain"; 0; []), phase("catalog-latency-50ms"; 1; [$rule]), phase("plain-end"; 2; [])]}
' > "$WORK/experiment.json"
api POST /api/v1/experiments "$WORK/experiment.json" 60
expect "creating the experiment" 201
EXP_ID="$(jq -r '.id' "$WORK/resp")"
echo "experiment_id=$EXP_ID"

# --- 4. enable the rule; the EXIT trap disables it from here on --------------
api GET "/api/v1/rules/$RULE_ID"
expect "reading rule $RULE_ID" 200
cp "$WORK/resp" "$WORK/rule.json"
jq '.enabled = true' "$WORK/rule.json" > "$WORK/rule-on.json"
ARMED=1
api PUT "/api/v1/rules/$RULE_ID" "$WORK/rule-on.json"
expect "enabling rule $RULE_ID" 200
[ "$(jq -r '.enabled' "$WORK/resp")" = true ] || die "rule $RULE_ID did not come back enabled"
log "rule $RULE_ID enabled (served only while phase catalog-latency-50ms runs)"

# --- 5. start and wait ------------------------------------------------------
# Starting waits for the first phase's fleet to converge (MANTEION_CONVERGE_TIMEOUT).
api POST "/api/v1/experiments/$EXP_ID/start" "" 300
expect "starting experiment $EXP_ID" 202
log "experiment started; polling every ${POLL_S}s for up to ${RUN_TIMEOUT}s"

deadline=$((SECONDS + RUN_TIMEOUT))
STATUS=""
last_line=""
while :; do
  tunnel_check
  api GET "/api/v1/experiments/$EXP_ID"
  if [ "$CODE" = 200 ]; then
    cp "$WORK/resp" "$WORK/exp.json"
    STATUS="$(jq -r '.status' "$WORK/exp.json")"
    line="$(jq -r '"\(.status): " + ([.phases | sort_by(.position)[] | "\(.name)=\(.status)"] | join(" "))' "$WORK/exp.json")"
    [ "$line" = "$last_line" ] || { log "$line"; last_line="$line"; }
    case "$STATUS" in completed | failed | cancelled) break ;; esac
  else
    log "polling experiment: $(last_error)"
  fi
  [ "$SECONDS" -lt "$deadline" ] || die "experiment $EXP_ID still ${STATUS:-unknown} after ${RUN_TIMEOUT}s"
  sleep "$POLL_S"
done

# --- 6. results --------------------------------------------------------------
echo '[]' > "$WORK/phases.json"
for pid in $(jq -r '.phases | sort_by(.position)[] | .id' "$WORK/exp.json"); do
  api GET "/api/v1/experiments/$EXP_ID/phases/$pid/results"
  if [ "$CODE" = 200 ]; then
    cp "$WORK/resp" "$WORK/res.json"
  else
    log "results of phase $pid: $(last_error)"
    echo '{}' > "$WORK/res.json"
  fi
  jq --slurpfile exp "$WORK/exp.json" --slurpfile res "$WORK/res.json" --arg pid "$pid" --arg wf "$WORKFLOW_ID" '
    ($exp[0].phases[] | select(.id == $pid)) as $p
    | ([$res[0].workflow_results[]? | select(.workflow_id == $wf)] | first) as $r
    | def ms($us): if $us == null then null else ($us / 1000) end;
      . + [{
        name: $p.name, status: $p.status, failure_reason: ($p.failure_reason // null),
        request_count: ($r.request_count // null), error_count: ($r.error_count // null),
        http_failures: (if ($r.raw_metrics.requests_sent? != null) and ($r.raw_metrics.requests_ok? != null)
                        then $r.raw_metrics.requests_sent - $r.raw_metrics.requests_ok else null end),
        p50_ms: ms($r.latency_p50_us), p95_ms: ms($r.latency_p95_us), p99_ms: ms($r.latency_p99_us)
      }]' "$WORK/phases.json" > "$WORK/phases.next"
  mv "$WORK/phases.next" "$WORK/phases.json"
done

{
  printf '%-22s %-10s %9s %7s %9s %9s %9s %9s\n' phase status requests errors http_fail p50_ms p95_ms p99_ms
  jq -r '.[] | [.name, .status, (.request_count // "-"), (.error_count // "-"), (.http_failures // "-"),
                (.p50_ms // "-"), (.p95_ms // "-"), (.p99_ms // "-")] | @tsv' "$WORK/phases.json" |
    while IFS="$(printf '\t')" read -r n s rc ec hf p50 p95 p99; do
      printf '%-22s %-10s %9s %7s %9s %9s %9s %9s\n' "$n" "$s" "$rc" "$ec" "$hf" "$p50" "$p95" "$p99"
    done
}

if [ -n "$OUT" ]; then
  jq --arg e "$EXP_ID" --arg r "$RULE_ID" --arg d "$DATASET_ID" --arg s "$STATUS" \
    '{experiment_id: $e, rule_id: $r, dataset_id: $d, status: $s,
      phases: [.[] | {name, status, request_count, error_count, http_failures, p50_ms, p95_ms, p99_ms}]}' \
    "$WORK/phases.json" > "$OUT"
  log "summary written to $OUT"
fi

ok="$(jq --arg s "$STATUS" '$s == "completed" and length == 3
  and all(.[]; .status == "completed" and (.request_count // 0) > 0)' "$WORK/phases.json")"
if [ "$ok" = true ]; then
  log "PASS: experiment $EXP_ID completed; all three phases completed with requests"
  exit 0
fi

log "FAIL: experiment $EXP_ID is $STATUS$(jq -r '.failure_reason // "" | if . == "" then "" else " (" + . + ")" end' "$WORK/exp.json")"
jq -r '.[] | "  \(.name): status=\(.status) requests=\(.request_count // "none") failure_reason=\(.failure_reason // "-")"' \
  "$WORK/phases.json" >&2
exit 1
