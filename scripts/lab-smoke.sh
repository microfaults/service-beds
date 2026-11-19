#!/usr/bin/env bash
# Three-phase acceptance run of the faults-lab stack, driven through
# manteion's HTTP API with curl: one experiment, phases
#   plain                  demo-browse load, no fault
#   catalog-latency-50ms   the same load, +50 ms inline latency on productcatalogservice
#   plain-end              the same load, no fault
# and a check that all three phases ran, produced results, that the fault
# raised p50 latency during its phase and that it went away afterwards.
#
#   scripts/lab-smoke.sh [--out FILE]
#
# See usage() below for the environment it reads and its exit codes.
#
# Safety: the fault rule is created disabled. Once the script starts enabling
# it, an EXIT trap puts it back to disabled on every exit (success included),
# and on failure or INT/TERM/HUP it also cancels the experiment while that is
# not terminal. The tunnel ignores INT, TERM and HUP so those cleanup calls
# still reach manteion; if the tunnel died anyway, cleanup reconnects once,
# and if that fails it prints the commands to finish the cleanup by hand.
# After a PASS, once the rule is confirmed disabled, cleanup also deletes the
# rule and then the fault spec the run created (a refused delete is a warning,
# not a failure); the experiment is kept as evidence.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/lab-smoke.sh [--out FILE]

Runs one three-phase experiment (plain, +50 ms latency on
productcatalogservice, plain) against the Go bed through manteion's API and
checks that every phase completed with requests, that the latency phase's
p50 rose and that the last plain phase came back down.

Options:
  --out FILE   also write a JSON summary to FILE:
               {experiment_id, rule_id, dataset_id, status,
                latency_delta_ms, residual_ms, min_delta_ms, max_residual_ms,
                verdict, failures,
                phases:[{name, status, request_count, error_count,
                         http_failures, p50_ms, p95_ms, p99_ms}]}
  -h, --help   show this text

Environment:
  MANTEION     base URL of manteion's API (for example http://127.0.0.1:18080).
  LAB_SSH      ssh destination of the k3s box (user@host). Used only when
               MANTEION is unset: the script then opens its own tunnel to
               http://127.0.0.1:18080 and closes it on exit. One of MANTEION
               and LAB_SSH is required.
  SMOKE_TUNNEL clusterip (default): read the cluster IP of Service
                 faults-lab/manteion once over ssh, then forward with
                   ssh -N -L 127.0.0.1:18080:<cluster IP>:8080 $LAB_SSH
                 so nothing runs on the box;
               port-forward: ssh -tt $LAB_SSH kubectl -n faults-lab
                 port-forward svc/manteion 18080:8080 (for a box that does
                 not route to cluster IPs).
  SMOKE_READY_TIMEOUT_S      wait for /readyz and alive bed instances (default 300)
  SMOKE_BOOTSTRAP_TIMEOUT_S  wait for dataset demo-products and workflow
                             demo-browse (default 120)
  SMOKE_RUN_TIMEOUT_S        wait for the experiment to end (default 900)
  SMOKE_POLL_S               experiment poll interval (default 5)
  SMOKE_MIN_DELTA_MS         the latency phase's p50 must exceed the larger
                             plain p50 by at least this (default 25; 0 skips)
  SMOKE_MAX_RESIDUAL_MS      plain-end's p50 may exceed plain's by at most
                             this (default 25)
  The numeric settings take whole numbers; leading zeros are dropped.

The dataset used is the first demo-products dataset with rows in zeus's list
order, the same one the zeus bootstrap keeps. After a PASS the run deletes the
rule and the fault spec it created (a refused delete is only a warning) and
keeps the experiment.

Output: rule_id=<id> and experiment_id=<id> on stdout as soon as they exist,
then a per-phase result table. Progress and errors go to stderr.

Exit status: 0 the run passed; 1 it failed (not ready, an API refusal, a
timeout, a phase without results, a latency check, or a cleanup that could
not disable the rule); 2 bad usage; 129/130/143 interrupted by HUP/INT/TERM.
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
TUNNEL_MODE="${SMOKE_TUNNEL:-clusterip}"
READY_TIMEOUT="${SMOKE_READY_TIMEOUT_S:-300}"
BOOT_TIMEOUT="${SMOKE_BOOTSTRAP_TIMEOUT_S:-120}"
RUN_TIMEOUT="${SMOKE_RUN_TIMEOUT_S:-900}"
POLL_S="${SMOKE_POLL_S:-5}"
MIN_DELTA="${SMOKE_MIN_DELTA_MS:-25}"
MAX_RESIDUAL="${SMOKE_MAX_RESIDUAL_MS:-25}"

for v in READY_TIMEOUT BOOT_TIMEOUT RUN_TIMEOUT POLL_S MIN_DELTA MAX_RESIDUAL; do
  case "${!v}" in '' | *[!0-9]*) echo "lab-smoke: $v must be a whole number" >&2; exit 2 ;; esac
  # Base 10 drops leading zeros, which jq (--argjson) and bash arithmetic
  # (octal) would otherwise reject.
  printf -v "$v" '%d' "$((10#${!v}))"
done
case "$TUNNEL_MODE" in
  clusterip | port-forward) ;;
  *) echo "lab-smoke: SMOKE_TUNNEL must be clusterip or port-forward" >&2; exit 2 ;;
esac

log() { echo "lab-smoke: $*" >&2 || true; }
die() { log "$*"; exit 1; }

for tool in curl jq; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not on PATH"
done

# State the traps act on.
WORK=""
TUNNEL_PID=""
TUNNEL_STARTED=0  # 1 when this run opened a tunnel
RECONNECTED=0     # cleanup reconnects at most once
CLUSTER_IP=""
RULE_ID=""
SPEC_ID=""
EXP_ID=""
ARMED=0           # 1 once the script has started enabling the rule
PASSED=0          # 1 once the verdict is pass; cleanup then deletes rule and spec
INTERRUPTED=0
INFLIGHT=""       # pid of the curl, ssh or sleep the script is waiting on

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lab-smoke.XXXXXX")"

# run_bg OUT ERR CMD...: run CMD in the background (stdin /dev/null, stdout
# to OUT, stderr to ERR) and wait for it, so a trapped signal interrupts the
# wait at once instead of after CMD ends; the signal handler kills $INFLIGHT.
# The redirections sit on CMD alone: on the call they would also capture the
# trap handler's own messages.
run_bg() {
  local out="$1" err="$2"
  shift 2
  "$@" < /dev/null > "$out" 2> "$err" &
  INFLIGHT=$!
  local rc=0
  wait "$INFLIGHT" || rc=$?
  INFLIGHT=""
  return "$rc"
}
nap() { run_bg /dev/null /dev/null sleep "$1" || true; }

# api METHOD PATH [BODY_FILE] [MAX_TIME_S]: sets CODE (000 when curl itself
# failed) and leaves the response body in $WORK/resp. Never fails, so the
# caller decides what a status means.
CODE=000
api() {
  local method="$1" path="$2" body="${3:-}" max="${4:-30}"
  : > "$WORK/resp"
  : > "$WORK/code"
  : > "$WORK/curl.err"
  if [ -n "$body" ]; then
    run_bg "$WORK/code" "$WORK/curl.err" curl -sS -o "$WORK/resp" -w '%{http_code}' \
      --connect-timeout 5 --max-time "$max" \
      -X "$method" -H 'Accept: application/json' -H 'Content-Type: application/json' \
      --data-binary "@$body" "$MANTEION$path" || true
  else
    run_bg "$WORK/code" "$WORK/curl.err" curl -sS -o "$WORK/resp" -w '%{http_code}' \
      --connect-timeout 5 --max-time "$max" \
      -X "$method" -H 'Accept: application/json' \
      "$MANTEION$path" || true
  fi
  CODE="$(cat "$WORK/code" 2> /dev/null || true)"
  case "$CODE" in [1-5][0-9][0-9]) ;; *) CODE=000 ;; esac
}

# What went wrong with the last api call, for error messages.
last_error() {
  if [ "$CODE" = 000 ]; then
    printf '%s' "$(tr '\n' ' ' < "$WORK/curl.err" | cut -c1-300)"
    [ -s "$WORK/curl.err" ] || printf 'no response'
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

# --- tunnel -----------------------------------------------------------------
SSH_KEEP="-o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

# start_tunnel: background ssh that ignores HUP, TERM and INT (ignored
# dispositions survive exec), so a closed terminal, Ctrl-C or a group-wide
# TERM leaves it up for the cleanup calls. Only KILL ends it.
start_tunnel() {
  if [ "$TUNNEL_MODE" = clusterip ]; then
    # shellcheck disable=SC2086 # SSH_KEEP is a list of options
    ( trap '' HUP TERM INT; exec ssh -N $SSH_KEEP -L "127.0.0.1:$TUNNEL_PORT:$CLUSTER_IP:8080" "$LAB_SSH" ) \
      < /dev/null >> "$WORK/tunnel.log" 2>&1 &
  else
    # -tt: the remote kubectl gets SIGHUP when this ssh ends, so it does not linger.
    # shellcheck disable=SC2086
    ( trap '' HUP TERM INT; exec ssh -tt $SSH_KEEP -L "127.0.0.1:$TUNNEL_PORT:127.0.0.1:$TUNNEL_PORT" "$LAB_SSH" \
      kubectl -n "$NS" port-forward --address 127.0.0.1 svc/manteion "$TUNNEL_PORT:8080" ) \
      < /dev/null >> "$WORK/tunnel.log" 2>&1 &
  fi
  TUNNEL_PID=$!
  TUNNEL_STARTED=1
}
tunnel_alive() { [ -n "$TUNNEL_PID" ] && kill -0 "$TUNNEL_PID" 2> /dev/null; }
stop_tunnel() {
  if [ -n "$TUNNEL_PID" ]; then
    kill -KILL "$TUNNEL_PID" 2> /dev/null
    wait "$TUNNEL_PID" 2> /dev/null
    TUNNEL_PID=""
  fi
}
tunnel_log() { tr '\n' ' ' < "$WORK/tunnel.log" | cut -c1-300; }
tunnel_check() {
  [ "$TUNNEL_STARTED" = 1 ] || return 0
  tunnel_alive || die "the ssh tunnel exited: $(tunnel_log)"
}
# The command a person runs to reopen the tunnel; $LAB_SSH stays a variable name.
tunnel_command() {
  if [ "$TUNNEL_MODE" = clusterip ]; then
    echo "ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:$TUNNEL_PORT:$CLUSTER_IP:8080 \"\$LAB_SSH\""
  else
    echo "ssh -tt -o ExitOnForwardFailure=yes -L 127.0.0.1:$TUNNEL_PORT:127.0.0.1:$TUNNEL_PORT \"\$LAB_SSH\" kubectl -n $NS port-forward --address 127.0.0.1 svc/manteion $TUNNEL_PORT:8080"
  fi
}

# ensure_tunnel (cleanup only): reopen a tunnel this run started, once.
ensure_tunnel() {
  [ "$TUNNEL_STARTED" = 1 ] || return 0
  tunnel_alive && return 0
  [ "$RECONNECTED" = 0 ] || return 0
  RECONNECTED=1
  log "the tunnel is down; reconnecting once for cleanup"
  start_tunnel
  local i=0
  while [ "$i" -lt 8 ]; do
    sleep 1
    tunnel_alive || break
    api GET /readyz "" 3
    [ "$CODE" = 200 ] && { log "tunnel reconnected"; return 0; }
    i=$((i + 1))
  done
  log "reconnecting the tunnel failed: $(tunnel_log)"
}

# api_retry: api, retried up to 3 times on 000 or 5xx (cleanup only).
api_retry() {
  local i=1
  while :; do
    ensure_tunnel
    api "$@"
    case "$CODE" in 000 | 5??) ;; *) return 0 ;; esac
    [ "$i" -lt 3 ] || return 0
    i=$((i + 1))
    sleep 2
  done
}

# --- cleanup ----------------------------------------------------------------
cleanup() {
  local rc=$?
  trap '' INT TERM HUP
  set +e
  if [ -n "$INFLIGHT" ]; then kill "$INFLIGHT" 2> /dev/null; INFLIGHT=""; fi
  local disable_failed=0 cancel_failed=0 disabled=0 st=""
  # Rule first: disabling it stops the fault at once, whatever cancel then takes.
  if [ "$ARMED" = 1 ] && [ -n "$RULE_ID" ]; then
    jq -c '.enabled = false' "$WORK/rule.json" > "$WORK/rule-off.json" 2> /dev/null
    api_retry PUT "/api/v1/rules/$RULE_ID" "$WORK/rule-off.json"
    if [ "$CODE" = 200 ] && [ "$(jq -r '.enabled' "$WORK/resp" 2> /dev/null)" = false ]; then
      log "rule $RULE_ID disabled"
      disabled=1
    else
      disable_failed=1
      log "WARNING: could not disable rule $RULE_ID ($(last_error))"
    fi
  fi
  if [ -n "$EXP_ID" ] && { [ "$rc" -ne 0 ] || [ "$INTERRUPTED" = 1 ]; }; then
    api_retry GET "/api/v1/experiments/$EXP_ID"
    [ "$CODE" = 200 ] && st="$(jq -r '.status // ""' "$WORK/resp" 2> /dev/null)"
    case "$st" in
      completed | failed | cancelled) ;;
      *)
        log "cancelling experiment $EXP_ID (status ${st:-unknown})"
        api_retry POST "/api/v1/experiments/$EXP_ID/cancel" "" 180
        case "$CODE" in
          200) log "experiment $EXP_ID cancelled" ;;
          409) log "experiment $EXP_ID had already ended ($(last_error))" ;;
          *)
            cancel_failed=1
            log "WARNING: could not cancel experiment $EXP_ID ($(last_error))" ;;
        esac ;;
    esac
  fi
  # After a PASS, with the rule confirmed disabled: delete the rule, then the
  # fault spec it pointed at. A refusal is a warning; the run still passes.
  if [ "$rc" -eq 0 ] && [ "$PASSED" = 1 ] && [ "$disabled" = 1 ]; then
    local rule_gone=0
    api_retry DELETE "/api/v1/rules/$RULE_ID"
    case "$CODE" in
      204 | 404) rule_gone=1; log "rule $RULE_ID deleted" ;;
      *) log "warning: manteion refused to delete rule $RULE_ID ($(last_error)); it stays, disabled" ;;
    esac
    if [ -n "$SPEC_ID" ]; then
      if [ "$rule_gone" = 1 ]; then
        api_retry DELETE "/api/v1/faults/specs/$SPEC_ID"
        case "$CODE" in
          204 | 404) log "fault spec $SPEC_ID deleted" ;;
          *) log "warning: manteion refused to delete fault spec $SPEC_ID ($(last_error)); it stays" ;;
        esac
      else
        log "warning: fault spec $SPEC_ID stays: rule $RULE_ID still refers to it"
      fi
    fi
    log "experiment $EXP_ID kept"
  fi
  if [ "$disable_failed" = 1 ] || [ "$cancel_failed" = 1 ]; then
    [ "$rc" -ne 0 ] || rc=1
    log "RECOVERY: run these by hand so no fault stays served:"
    if [ "$TUNNEL_STARTED" = 1 ]; then
      log "  # in another terminal, and keep it open:"
      log "  $(tunnel_command)"
    fi
    if [ "$disable_failed" = 1 ]; then
      local body
      body="$(jq -c '.enabled = false' "$WORK/rule.json" 2> /dev/null | sed "s/'/'\\\\''/g")"
      log "  curl -sS -X PUT -H 'Content-Type: application/json' --data '$body' $MANTEION/api/v1/rules/$RULE_ID"
    fi
    if [ "$cancel_failed" = 1 ]; then
      log "  curl -sS -X POST $MANTEION/api/v1/experiments/$EXP_ID/cancel"
    fi
  fi
  stop_tunnel
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -rf -- "$WORK"
  fi
  exit "$rc"
}
on_signal() {
  INTERRUPTED=1
  if [ -n "$INFLIGHT" ]; then kill "$INFLIGHT" 2> /dev/null || true; INFLIGHT=""; fi
  log "interrupted by SIG$2"
  exit "$1"
}
trap cleanup EXIT
trap 'on_signal 129 HUP' HUP
trap 'on_signal 130 INT' INT
trap 'on_signal 143 TERM' TERM

# --- where manteion is ------------------------------------------------------
if [ -z "${MANTEION:-}" ]; then
  [ -n "${LAB_SSH:-}" ] || die "set MANTEION (manteion's base URL) or LAB_SSH (ssh destination of the k3s box, user@host) so the script can open its own tunnel"
  command -v ssh > /dev/null 2>&1 || die "ssh is required for the LAB_SSH tunnel"
  if [ "$TUNNEL_MODE" = clusterip ]; then
    run_bg "$WORK/cip" "$WORK/cip.err" ssh -o BatchMode=yes -o ConnectTimeout=10 "$LAB_SSH" \
      kubectl -n "$NS" get svc manteion --request-timeout=20s -o "'jsonpath={.spec.clusterIP}'" ||
      die "could not read the cluster IP of $NS/svc/manteion over ssh: $(tr '\n' ' ' < "$WORK/cip.err" | cut -c1-300)"
    CLUSTER_IP="$(tr -d ' \r\n' < "$WORK/cip")"
    printf '%s\n' "$CLUSTER_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' ||
      die "the cluster IP of $NS/svc/manteion is not an IPv4 address: '$(printf '%s' "$CLUSTER_IP" | cut -c1-80)'; retry with SMOKE_TUNNEL=port-forward"
    log "opening tunnel 127.0.0.1:$TUNNEL_PORT -> $NS/svc/manteion at $CLUSTER_IP:8080 through \$LAB_SSH"
  else
    log "opening tunnel 127.0.0.1:$TUNNEL_PORT -> kubectl port-forward $NS/svc/manteion through \$LAB_SSH"
  fi
  start_tunnel
  MANTEION="http://127.0.0.1:$TUNNEL_PORT"
fi
MANTEION="${MANTEION%/}"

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
  nap 3
done
if [ "$ready" = 0 ]; then
  if [ "$TUNNEL_STARTED" = 1 ] && [ "$TUNNEL_MODE" = clusterip ] && [ "$CODE" = 000 ]; then
    die "manteion not ready: unreachable through the cluster-IP tunnel (127.0.0.1:$TUNNEL_PORT -> $CLUSTER_IP:8080) after ${READY_TIMEOUT}s ($(last_error)); if the box does not route to Service cluster IPs, retry with SMOKE_TUNNEL=port-forward"
  fi
  die "manteion not ready at $MANTEION after ${READY_TIMEOUT}s ($(last_error))"
fi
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
        '[.datasets[]? | select(.name == $n and (.size_bytes // 0) > 0)] | first | .id // empty' \
        "$WORK/resp" 2> /dev/null || true)"
    fi
  fi
  if [ "$have_wf" = 0 ]; then
    api GET "/api/v1/workflows/$WORKFLOW_ID" "" 10
    [ "$CODE" = 200 ] && have_wf=1
  fi
  [ -n "$DATASET_ID" ] && [ "$have_wf" = 1 ] && break
  [ "$SECONDS" -lt "$deadline" ] || break
  nap 3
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
  nap "$POLL_S"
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

# Verdict: every phase completed with requests, the fault raised p50 during
# its phase (delta = latency p50 - max(plain p50s)) and did not outlive it
# (residual = plain-end p50 - plain p50).
jq --arg s "$STATUS" --argjson min "$MIN_DELTA" --argjson maxr "$MAX_RESIDUAL" '
  def r3: if . == null then null else (. * 1000 | round) / 1000 end;
  def p50($n): (map(select(.name == $n)) | first | .p50_ms) // null;
  p50("plain") as $a | p50("catalog-latency-50ms") as $b | p50("plain-end") as $c
  | (if $a != null and $b != null and $c != null then ($b - ([$a, $c] | max)) | r3 else null end) as $d
  | (if $a != null and $c != null then ($c - $a) | r3 else null end) as $res
  | "p50 plain \($a // "n/a") ms, catalog-latency-50ms \($b // "n/a") ms, plain-end \($c // "n/a") ms" as $p
  | [ (if $s != "completed" then "experiment is \($s)" else empty end),
      (if length != 3 then "expected 3 phases, got \(length)" else empty end),
      (.[] | select(.status != "completed" or ((.request_count // 0) <= 0))
           | "phase \(.name): status \(.status), requests \(.request_count // "none")"),
      (if $min > 0 and ($d == null or $d < $min)
       then "the fault had too little effect: latency delta \($d // "n/a") ms < SMOKE_MIN_DELTA_MS=\($min) (\($p))"
       else empty end),
      (if $res != null and $res > $maxr
       then "the fault outlived its phase: residual \($res) ms > SMOKE_MAX_RESIDUAL_MS=\($maxr) (\($p))"
       else empty end)
    ] as $f
  | {latency_delta_ms: $d, residual_ms: $res, min_delta_ms: $min, max_residual_ms: $maxr,
     verdict: (if ($f | length) == 0 then "pass" else "fail" end), failures: $f}
' "$WORK/phases.json" > "$WORK/verdict.json"
log "$(jq -r '"latency delta \(.latency_delta_ms // "n/a") ms (min \(.min_delta_ms)), residual \(.residual_ms // "n/a") ms (max \(.max_residual_ms))"' "$WORK/verdict.json")"

if [ -n "$OUT" ]; then
  jq --arg e "$EXP_ID" --arg r "$RULE_ID" --arg d "$DATASET_ID" --arg s "$STATUS" --slurpfile v "$WORK/verdict.json" \
    '{experiment_id: $e, rule_id: $r, dataset_id: $d, status: $s} + $v[0]
     + {phases: [.[] | {name, status, request_count, error_count, http_failures, p50_ms, p95_ms, p99_ms}]}' \
    "$WORK/phases.json" > "$OUT"
  log "summary written to $OUT"
fi

if [ "$(jq -r '.verdict' "$WORK/verdict.json")" = pass ]; then
  PASSED=1
  log "PASS: experiment $EXP_ID completed; all three phases completed with requests; the fault took effect and went away"
  exit 0
fi

log "FAIL: experiment $EXP_ID is $STATUS$(jq -r '.failure_reason // "" | if . == "" then "" else " (" + . + ")" end' "$WORK/exp.json")"
jq -r '.failures[] | "  " + .' "$WORK/verdict.json" >&2
jq -r '.[] | select(.status != "completed") | "  \(.name): status=\(.status) failure_reason=\(.failure_reason // "-")"' \
  "$WORK/phases.json" >&2
exit 1
