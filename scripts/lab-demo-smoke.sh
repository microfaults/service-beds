#!/usr/bin/env bash
# LAN smoke of manteion's public demo routes, driven from the Mac with curl
# through one ssh tunnel to the k3s box:
#   127.0.0.1:18090 -> Service faults-lab/manteion port 8090 (the demo routes)
#   127.0.0.1:18080 -> Service faults-lab/manteion port 8080 (the operator API)
#
#   scripts/lab-demo-smoke.sh [full|enqueue|show RUN_ID|rules] [--out FILE]
#
# See usage() below for the modes, the environment and the exit codes.
#
# Safety: the script changes nothing on the server except the runs it queues.
# Those end by themselves (the demo API has no cancel route); when the script
# stops early it names every run it queued. In the default tunnel mode nothing
# runs or listens on the box. The edge secret (enqueue and full only) is read
# over ssh straight into a mode-600 header file in a private work directory
# and handed to curl as -H @file: it is never printed, never in a variable and
# never on a command line. Every exit path stops the event stream, closes the
# tunnel and removes the work directory. Unlike lab-smoke.sh the tunnel does
# not outlive a signal: no cleanup step needs to reach manteion.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/lab-demo-smoke.sh [full|enqueue|show RUN_ID|rules] [--out FILE]

Exercises manteion's public demo routes (Service port 8090) from the LAN.
Each run opens one ssh tunnel to the k3s box and closes it on exit:
  127.0.0.1:18090 -> manteion:8090 (demo routes)
  127.0.0.1:18080 -> manteion:8080 (operator API)

Modes:
  full (default)  in order, stopping at the first failure:
                    1. GET /api/v1/demo/health is 200
                    2. GET /api/v1/rules on the demo port is 404
                    3. the operator API's GET /readyz is 200
                    4. POST /api/v1/demo/runs as client smoke-a is 201
                    5. the same POST as smoke-a again is 429
                       (client_has_run or rate_limited)
                    6. POST as smoke-b and as smoke-c is 201, as smoke-d
                       429 queue_full (SMOKE_FILL_QUEUE=0 skips step 6)
                    7. smoke-a's event stream reaches its end event
                  then, all checked and reported together:
                    8. the run is completed, has 3 phases each with
                       result.requests > 0, took at most SMOKE_MAX_RUN_S from
                       started_at to ended_at, and the stream carried at
                       least 20 sample events with a non-null rps
                    9. GET /api/v1/demo/runs/{id} is 200 with the same status
                   10. GET /api/v1/demo/state's queue empties
                   11. GET /api/v1/demo/runs/recent lists the run
                   12. no rule named demo-run-* is enabled (operator API)
                  The stream is opened as soon as step 4 returns, so no
                  event is missed. With the queue filled, full waits for
                  three runs back to back (about 7 minutes on the lab). A
                  client may enqueue once per 5 minutes: wait that long
                  before running full again.
  enqueue         POST one run as client $SMOKE_CLIENT; prints run_id=<id>
  show RUN_ID     prints the Run JSON of RUN_ID as manteion returns it
  rules           prints enabled_demo_rules=<n>: the rules in the operator
                  API's GET /api/v1/rules named demo-run-* with enabled true

Options:
  --out FILE   also write JSON to FILE. full: a summary written on pass and
               fail, {verdict, failures, runs:[{client, run_id}], run,
               duration_s, samples:{total, with_rps}, other_runs,
               enabled_demo_rules}; enqueue: the 201 body; show: the Run
               JSON; rules: {enabled_demo_rules, names}
  -h, --help   show this text

Environment:
  LAB_SSH      ssh destination of the k3s box (user@host); required. Never
               printed: ssh's own messages show it as $LAB_SSH.
  SMOKE_TUNNEL clusterip (default): read the cluster IP of Service
                 faults-lab/manteion once over ssh, then forward with
                   ssh -N -L 127.0.0.1:18090:<cluster IP>:8090
                          -L 127.0.0.1:18080:<cluster IP>:8080 $LAB_SSH
                 so nothing runs or listens on the box;
               port-forward: ssh -tt $LAB_SSH kubectl -n faults-lab
                 port-forward svc/manteion 18090:8090 18080:8080 (for a box
                 that does not route to cluster IPs). kubectl then listens on
                 the box's loopback while the tunnel is open and ends with it.
  SMOKE_FILL_QUEUE         1 (default) or 0: 0 skips step 6 of full
  SMOKE_CLIENT             X-Demo-Client of enqueue (default smoke-enqueue;
                           letters, digits, '.', '_' and '-', at most 200)
  SMOKE_MAX_RUN_S          step 8's bound on started_at..ended_at (default 210)
  SMOKE_STREAM_MAX_S       curl --max-time of the event stream (default 330,
                           a little above manteion's 5 min run cap)
  SMOKE_QUEUE_TIMEOUT_S    step 10's wait for an empty queue (default 900)
  SMOKE_CONNECT_TIMEOUT_S  wait for the tunnel to answer (default 30)
  SMOKE_POLL_S             step 10's poll interval (default 5)
  The numeric settings take whole numbers of at least 1.

The edge secret, needed by enqueue and full, comes from Secret
faults-lab/manteion-demo-edge (key EDGE_SECRET), read over ssh.

Output: progress and errors go to stderr. full prints
run_id=<id> client=<client> on stdout for each run it queues as soon as the
run exists, then a per-phase table of smoke-a's run and enabled_demo_rules=<n>.

Exit status: 0 full passed, or another mode did its job (rules exits 0
whatever the count); 1 a check failed, or a route, the tunnel or ssh failed;
2 bad usage, including a missing LAB_SSH; 129/130/143 interrupted by
HUP/INT/TERM. Requires ssh, curl and jq.
EOF
}

log() { echo "lab-demo-smoke: $*" >&2 || true; }
usage_error() { log "$*"; usage >&2; exit 2; }
env_error() { log "$*"; exit 2; }

# Run ids are id.New("demo"): demo-<uuid>. Anything else is refused before it
# becomes part of a URL path.
valid_id() {
  case "$1" in '' | -* | *[!A-Za-z0-9_-]*) return 1 ;; esac
  [ "${#1}" -le 128 ]
}
valid_client() {
  case "$1" in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#1}" -le 200 ]
}

MODE=""
RUN_ARG=""
OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --out)
      [ $# -ge 2 ] && [ -n "$2" ] || usage_error "--out needs a file"
      OUT="$2"; shift 2 ;;
    --out=*) OUT="${1#--out=}"; [ -n "$OUT" ] || usage_error "--out needs a file"; shift ;;
    -*) usage_error "unknown option: $1" ;;
    *)
      if [ -z "$MODE" ]; then
        MODE="$1"
      elif [ "$MODE" = show ] && [ -z "$RUN_ARG" ]; then
        RUN_ARG="$1"
      else
        usage_error "unexpected argument: $1"
      fi
      shift ;;
  esac
done
MODE="${MODE:-full}"
case "$MODE" in
  full | enqueue | rules) ;;
  show)
    [ -n "$RUN_ARG" ] || usage_error "show needs a RUN_ID"
    valid_id "$RUN_ARG" || usage_error "RUN_ID must be a run id such as demo-<uuid> (letters, digits, '_' and '-')" ;;
  *) usage_error "unknown mode: $MODE" ;;
esac

: "${SMOKE_TUNNEL:=clusterip}" "${SMOKE_FILL_QUEUE:=1}" "${SMOKE_CLIENT:=smoke-enqueue}"
: "${SMOKE_MAX_RUN_S:=210}" "${SMOKE_STREAM_MAX_S:=330}" "${SMOKE_QUEUE_TIMEOUT_S:=900}"
: "${SMOKE_CONNECT_TIMEOUT_S:=30}" "${SMOKE_POLL_S:=5}"
for v in SMOKE_MAX_RUN_S SMOKE_STREAM_MAX_S SMOKE_QUEUE_TIMEOUT_S SMOKE_CONNECT_TIMEOUT_S SMOKE_POLL_S; do
  case "${!v}" in '' | *[!0-9]*) env_error "$v must be a whole number of at least 1" ;; esac
  # Base 10 drops leading zeros, which jq (--argjson) and bash arithmetic
  # (octal) would otherwise reject.
  printf -v "$v" '%d' "$((10#${!v}))"
  [ "${!v}" -ge 1 ] || env_error "$v must be a whole number of at least 1"
done
case "$SMOKE_TUNNEL" in
  clusterip | port-forward) ;;
  *) env_error "SMOKE_TUNNEL must be clusterip or port-forward" ;;
esac
case "$SMOKE_FILL_QUEUE" in 0 | 1) ;; *) env_error "SMOKE_FILL_QUEUE must be 0 or 1" ;; esac
valid_client "$SMOKE_CLIENT" || env_error "SMOKE_CLIENT must be 1 to 200 letters, digits, '.', '_' or '-'"
[ -n "${LAB_SSH:-}" ] || env_error "set LAB_SSH to the ssh destination of the k3s box (user@host); the script opens its own tunnel through it"

die() {
  log "$*"
  if [ -n "${WORK:-}" ] && [ -d "$WORK" ]; then printf '%s\n' "$*" >> "$WORK/failures" || true; fi
  exit 1
}

for tool in ssh curl jq; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not on PATH"
done

NS=faults-lab
SVC=manteion
EDGE_SECRET_NAME=manteion-demo-edge
DEMO_PORT=18090
OPS_PORT=18080
DEMO="http://127.0.0.1:$DEMO_PORT"
OPS="http://127.0.0.1:$OPS_PORT"
MIN_SAMPLES=20

# State the traps act on.
WORK=""
TUNNEL_PID=""
STREAM_PID=""     # the curl following an event stream
CLUSTER_IP=""
INFLIGHT=""       # pid of the curl, ssh or sleep the script is waiting on
POSTING=""        # client of a POST without an answer yet
UNSURE=""         # clients whose POST got no HTTP answer: a run may exist
ENQUEUED=""       # "client=run_id ..." for every 201 this run received
RULES_N=""

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lab-demo-smoke.XXXXXX")"

# --- cleanup ----------------------------------------------------------------
# end_process PID: TERM, up to 2 s to exit, then KILL; reaps it.
end_process() {
  local pid="$1" i=0
  kill -TERM "$pid" 2> /dev/null
  while kill -0 "$pid" 2> /dev/null && [ "$i" -lt 20 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  kill -KILL "$pid" 2> /dev/null
  wait "$pid" 2> /dev/null
  return 0
}
stop_stream() {
  if [ -n "$STREAM_PID" ]; then end_process "$STREAM_PID"; STREAM_PID=""; fi
}
stop_tunnel() {
  if [ -n "$TUNNEL_PID" ]; then end_process "$TUNNEL_PID"; TUNNEL_PID=""; fi
}

cleanup() {
  local rc=$?
  trap '' INT TERM HUP
  set +e
  if [ -n "$INFLIGHT" ]; then kill "$INFLIGHT" 2> /dev/null; wait "$INFLIGHT" 2> /dev/null; INFLIGHT=""; fi
  stop_stream
  if [ -n "$POSTING" ]; then
    UNSURE="${UNSURE:+$UNSURE }$POSTING"
    POSTING=""
  fi
  if [ "$rc" -ne 0 ] && [ -n "$ENQUEUED" ]; then
    log "runs this script queued (one still queued or running ends by itself; the demo API has no cancel route):"
    local r
    for r in $ENQUEUED; do log "  client ${r%%=*}: run ${r#*=}"; done
  fi
  if [ -n "$UNSURE" ]; then
    log "a POST as client(s) $UNSURE got no answer: it may have queued a run whose id this script never saw (see GET /api/v1/demo/state)"
  fi
  if [ "$MODE" = full ] && [ -n "$OUT" ]; then
    write_summary "$rc" || log "warning: could not write the summary to $OUT"
  fi
  stop_tunnel
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -rf -- "$WORK"
  fi
  exit "$rc"
}
on_signal() {
  if [ -n "$INFLIGHT" ]; then kill "$INFLIGHT" 2> /dev/null || true; fi
  log "interrupted by SIG$2"
  exit "$1"
}
trap cleanup EXIT
trap 'on_signal 129 HUP' HUP
trap 'on_signal 130 INT' INT
trap 'on_signal 143 TERM' TERM

# --- helpers ----------------------------------------------------------------
# redact TEXT: ssh's own messages can name the destination; show it as $LAB_SSH
# (and a user@host destination's host as <lab host>).
redact() {
  local s="$1" host="${LAB_SSH#*@}"
  s="${s//"$LAB_SSH"/\$LAB_SSH}"
  if [ "$host" != "$LAB_SSH" ] && [ -n "$host" ]; then s="${s//"$host"/<lab host>}"; fi
  printf '%s' "$s"
}
# snippet FILE: the file on one line, at most 300 characters, redacted.
snippet() { redact "$(tr '\n\r' '  ' < "$1" 2> /dev/null | cut -c1-300)"; }

# run_bg OUT ERR CMD...: run CMD in the background (stdin /dev/null, stdout
# to OUT, stderr to ERR) and wait for it, so a trapped signal interrupts the
# wait at once instead of after CMD ends; the signal handler kills $INFLIGHT.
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

# api METHOD URL MAX_TIME [CURL_ARGS...]: one request. Sets CODE (000 when
# curl itself failed) and leaves the body in $WORK/resp and the response
# headers in $WORK/hdrs. Never fails, so the caller decides what a status means.
CODE=000
api() {
  local method="$1" url="$2" max="$3"
  shift 3
  : > "$WORK/resp"
  : > "$WORK/hdrs"
  : > "$WORK/code"
  : > "$WORK/curl.err"
  run_bg "$WORK/code" "$WORK/curl.err" curl -sS -o "$WORK/resp" -D "$WORK/hdrs" -w '%{http_code}' \
    --connect-timeout 5 --max-time "$max" -X "$method" -H 'Accept: application/json' "$@" "$url" || true
  CODE="$(cat "$WORK/code" 2> /dev/null || true)"
  case "$CODE" in [1-5][0-9][0-9]) ;; *) CODE=000 ;; esac
}

# The error code of the last answer ({"error": Code}), or "".
err_code() {
  jq -r 'if type == "object" and (.error | type) == "string" then .error else "" end' "$WORK/resp" 2> /dev/null || true
}
retry_after() {
  tr -d '\r' < "$WORK/hdrs" 2> /dev/null | awk 'tolower($1) == "retry-after:" { v = $2 } END { print v }' || true
}
# What the last answer was, for messages: "HTTP 429 queue_full, Retry-After 60 s".
answer() {
  if [ "$CODE" = 000 ]; then
    if [ -s "$WORK/curl.err" ]; then printf 'no answer: %s' "$(snippet "$WORK/curl.err")"; else printf 'no answer'; fi
    return 0
  fi
  local e r
  e="$(err_code)"
  r="$(retry_after)"
  printf 'HTTP %s' "$CODE"
  if [ -n "$e" ]; then printf ' %s' "$e"; elif [ -s "$WORK/resp" ]; then printf ': %s' "$(snippet "$WORK/resp")"; fi
  if [ -n "$r" ]; then printf ', Retry-After %s s' "$r"; fi
  return 0
}

# --- tunnel -----------------------------------------------------------------
SSH_ONCE="-o BatchMode=yes -o ConnectTimeout=10"
SSH_KEEP="-o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

start_tunnel() {
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    # shellcheck disable=SC2086 # SSH_KEEP is a list of options
    ssh -N $SSH_KEEP -L "127.0.0.1:$DEMO_PORT:$CLUSTER_IP:8090" -L "127.0.0.1:$OPS_PORT:$CLUSTER_IP:8080" "$LAB_SSH" \
      < /dev/null >> "$WORK/tunnel.log" 2>&1 &
  else
    # -tt: the remote kubectl gets SIGHUP when this ssh ends, so it does not linger.
    # shellcheck disable=SC2086
    ssh -tt $SSH_KEEP -L "127.0.0.1:$DEMO_PORT:127.0.0.1:$DEMO_PORT" -L "127.0.0.1:$OPS_PORT:127.0.0.1:$OPS_PORT" "$LAB_SSH" \
      kubectl -n "$NS" port-forward --address 127.0.0.1 "svc/$SVC" "$DEMO_PORT:8090" "$OPS_PORT:8080" \
      < /dev/null >> "$WORK/tunnel.log" 2>&1 &
  fi
  TUNNEL_PID=$!
}
tunnel_check() {
  kill -0 "$TUNNEL_PID" 2> /dev/null && return 0
  local said
  said="$(snippet "$WORK/tunnel.log")"
  die "the ssh tunnel exited${said:+: $said}"
}

# wait_reachable URL: GET URL until manteion answers at all (any HTTP status),
# for at most SMOKE_CONNECT_TIMEOUT_S. Leaves that answer in CODE and $WORK/resp.
# Used for GETs only: a POST is never retried.
wait_reachable() {
  local url="$1" deadline=$((SECONDS + SMOKE_CONNECT_TIMEOUT_S))
  while :; do
    tunnel_check
    api GET "$url" 10
    [ "$CODE" = 000 ] || return 0
    [ "$SECONDS" -lt "$deadline" ] || break
    nap 1
  done
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    die "manteion is unreachable through the cluster-IP tunnel (127.0.0.1:$DEMO_PORT -> $CLUSTER_IP:8090, 127.0.0.1:$OPS_PORT -> $CLUSTER_IP:8080) after ${SMOKE_CONNECT_TIMEOUT_S}s ($(answer)); if the box does not route to Service cluster IPs, retry with SMOKE_TUNNEL=port-forward"
  fi
  die "manteion is unreachable through the port-forward tunnel after ${SMOKE_CONNECT_TIMEOUT_S}s ($(answer))"
}

# read_edge_secret: the remote output goes straight into a mode-600 header
# file; the secret is checked by jq reading that file and never printed.
read_edge_secret() {
  (umask 077 && printf 'X-Demo-Edge-Secret: ' > "$WORK/edge.hdr")
  chmod 600 "$WORK/edge.hdr"
  : > "$WORK/edge.err"
  # shellcheck disable=SC2086
  ssh $SSH_ONCE "$LAB_SSH" \
    "kubectl -n $NS get secret $EDGE_SECRET_NAME --request-timeout=20s -o 'jsonpath={.data.EDGE_SECRET}' | base64 -d" \
    < /dev/null >> "$WORK/edge.hdr" 2> "$WORK/edge.err" &
  INFLIGHT=$!
  local rc=0 verdict
  wait "$INFLIGHT" || rc=$?
  INFLIGHT=""
  [ "$rc" -eq 0 ] || die "could not read the edge secret (Secret $NS/$EDGE_SECRET_NAME, key EDGE_SECRET) over ssh: $(snippet "$WORK/edge.err")"
  verdict="$(jq -Rsr 'ltrimstr("X-Demo-Edge-Secret: ") | (if endswith("\n") then .[:-1] else . end)
    | if length == 0 then "empty"
      elif length > 1024 then "longer than 1024 characters"
      elif (explode | all(. >= 33 and . <= 126)) then "ok"
      else "not one line of printable characters without spaces" end' "$WORK/edge.hdr" 2> /dev/null || echo unreadable)"
  if [ "$verdict" != ok ]; then
    local said=""
    [ -s "$WORK/edge.err" ] && said=" (the box said: $(snippet "$WORK/edge.err"))"
    die "the edge secret from Secret $NS/$EDGE_SECRET_NAME, key EDGE_SECRET, is $verdict$said"
  fi
  # curl reads the header file line by line; end the line.
  [ "$(tail -c 1 "$WORK/edge.hdr" | od -An -tx1 | tr -d ' \n')" = 0a ] || printf '\n' >> "$WORK/edge.hdr"
}

open_tunnel() {
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    # shellcheck disable=SC2086
    run_bg "$WORK/cip" "$WORK/cip.err" ssh $SSH_ONCE "$LAB_SSH" \
      kubectl -n "$NS" get svc "$SVC" --request-timeout=20s -o "'jsonpath={.spec.clusterIP}'" ||
      die "could not read the cluster IP of $NS/svc/$SVC over ssh: $(snippet "$WORK/cip.err")"
    CLUSTER_IP="$(tr -d ' \r\n' < "$WORK/cip")"
    printf '%s\n' "$CLUSTER_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' ||
      die "the cluster IP of $NS/svc/$SVC is not an IPv4 address: '$(printf '%s' "$CLUSTER_IP" | cut -c1-80)'; retry with SMOKE_TUNNEL=port-forward"
  fi
  case "$MODE" in full | enqueue) read_edge_secret ;; esac
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    log "opening tunnel 127.0.0.1:$DEMO_PORT and :$OPS_PORT -> $NS/svc/$SVC at $CLUSTER_IP:8090 and :8080 through \$LAB_SSH"
  else
    log "opening tunnel 127.0.0.1:$DEMO_PORT and :$OPS_PORT -> kubectl port-forward $NS/svc/$SVC 8090 and 8080 through \$LAB_SSH"
  fi
  start_tunnel
}

# --- enqueue ----------------------------------------------------------------
# post_run CLIENT: one POST /api/v1/demo/runs as CLIENT with the edge secret.
# Sets CODE and POSTED_ID (the run id of a 201, else ""); records every 201.
POSTED_ID=""
post_run() {
  local client="$1"
  POSTED_ID=""
  POSTING="$client"
  api POST "$DEMO/api/v1/demo/runs" 30 -H "@$WORK/edge.hdr" -H "X-Demo-Client: $client" -H 'Content-Length: 0'
  POSTING=""
  if [ "$CODE" = 000 ]; then
    UNSURE="${UNSURE:+$UNSURE }$client"
    return 0
  fi
  [ "$CODE" = 201 ] || return 0
  POSTED_ID="$(jq -r 'if type == "object" and (.run_id | type) == "string" then .run_id else "" end' "$WORK/resp" 2> /dev/null || true)"
  if valid_id "$POSTED_ID"; then
    ENQUEUED="${ENQUEUED:+$ENQUEUED }$client=$POSTED_ID"
    [ "$MODE" != full ] || echo "run_id=$POSTED_ID client=$client"
  else
    ENQUEUED="${ENQUEUED:+$ENQUEUED }$client=(unreadable-id)"
    POSTED_ID=""
  fi
}

# --- operator rules -----------------------------------------------------------
# read_rules: sets RULES_N, RULES_NAMES and $WORK/demo-rules.json, or returns 1
# with RULES_ERR set.
RULES_NAMES=""
RULES_ERR=""
read_rules() {
  api GET "$OPS/api/v1/rules" 30
  if [ "$CODE" != 200 ]; then
    RULES_ERR="the operator API's GET /api/v1/rules answered $(answer)"
    return 1
  fi
  if ! jq '[.[] | select(type == "object" and (.name | type) == "string"
                         and (.name | startswith("demo-run-")) and .enabled == true)]' \
    "$WORK/resp" > "$WORK/demo-rules.json" 2> /dev/null; then
    RULES_ERR="the operator API's GET /api/v1/rules did not return a JSON array: $(snippet "$WORK/resp")"
    return 1
  fi
  RULES_N="$(jq length "$WORK/demo-rules.json")"
  RULES_NAMES="$(jq -r 'map(.name) | join(", ")' "$WORK/demo-rules.json")"
}

# --- event stream -------------------------------------------------------------
# SSE_JQ turns the raw text/event-stream bytes (jq -nR, one input per line)
# into an array of {event, data}; data is the parsed JSON or null. A frame is
# dispatched only at the blank line that ends it, so a frame cut off at the
# end of the file (still arriving, or a dropped stream) is never counted.
# Comment lines (": hb") and unknown fields are ignored; CRLF is accepted;
# several data lines join with "\n" as the SSE format says.
# shellcheck disable=SC2016 # jq variables, not shell ones
SSE_JQ='
def field:
  if startswith(":") then null
  elif index(":") != null then index(":") as $i
    | {k: .[:$i], v: (.[$i + 1:] | if startswith(" ") then .[1:] else . end)}
  else {k: ., v: ""} end;
[ foreach (inputs | sub("\r$"; "")) as $l (
    {ev: "", data: null, out: null};
    if $l == "" then
      .out = (if .data == null then null
              else {event: (if .ev == "" then "message" else .ev end), raw: .data} end)
      | .ev = "" | .data = null
    else
      .out = null
      | ($l | field) as $f
      | if $f == null then .
        elif $f.k == "event" then .ev = $f.v
        elif $f.k == "data" then .data = (if .data == null then $f.v else .data + "\n" + $f.v end)
        else . end
    end;
    .out // empty)
  | {event: .event, data: (try (.raw | fromjson) catch null)} ]'

# shellcheck disable=SC2016
PROGRESS_JQ='.[$from:][]
  | (if (.data | type) == "object" then .data else {} end) as $d
  | if .event == "sample" then empty
    elif .event == "state" then "run \($d.run_id): \($d.status)"
      + (if $d.position != null then ", position \($d.position)" else "" end)
    elif .event == "queue" then "run \($d.run_id): position \($d.position)"
    elif .event == "phase" then "phase \($d.phase_index) \($d.phase): \($d.status)"
    elif .event == "end" then "end: run \($d.run_id) \($d.status)"
      + (if $d.reason != null then " (\($d.reason))" else "" end)
    else "event \(.event)" end
  | "lab-demo-smoke:   " + .'

start_stream() {
  : > "$WORK/events.raw"
  : > "$WORK/stream.code"
  : > "$WORK/stream.err"
  curl -sS -N --connect-timeout 5 --max-time "$SMOKE_STREAM_MAX_S" -H 'Accept: text/event-stream' \
    -o "$WORK/events.raw" -w '%{http_code} %{content_type}' "$DEMO/api/v1/demo/runs/$1/events" \
    < /dev/null > "$WORK/stream.code" 2> "$WORK/stream.err" &
  STREAM_PID=$!
}
parse_frames() {
  jq -nR "$SSE_JQ" "$WORK/events.raw" > "$WORK/frames.json" 2> /dev/null || echo '[]' > "$WORK/frames.json"
}
frame_count() { jq length "$WORK/frames.json" 2> /dev/null || echo 0; }
has_end() { jq -e 'any(.[]; .event == "end")' "$WORK/frames.json" > /dev/null 2>&1; }
show_progress() { jq -r --argjson from "$1" "$PROGRESS_JQ" "$WORK/frames.json" >&2 2> /dev/null || true; }

# follow_stream RUN_ID: wait for the stream started by start_stream to close
# (or for 5 s after its end event), logging its events; dies unless it was a
# 200 that carried an end event. Leaves the events in $WORK/frames.json.
follow_stream() {
  local id="$1" seen=0 n end_at="" rc=0 code="" ctype="" why last
  log "7. following the event stream of run $id (at most ${SMOKE_STREAM_MAX_S}s)"
  while kill -0 "$STREAM_PID" 2> /dev/null; do
    tunnel_check
    nap 1
    parse_frames
    n="$(frame_count)"
    if [ "$n" -gt "$seen" ]; then show_progress "$seen"; seen="$n"; fi
    if [ -z "$end_at" ] && has_end; then end_at=$SECONDS; fi
    if [ -n "$end_at" ] && [ $((SECONDS - end_at)) -ge 5 ]; then
      log "warning: the event stream stayed open 5 s after its end event; closing it"
      kill "$STREAM_PID" 2> /dev/null || true
      break
    fi
  done
  wait "$STREAM_PID" 2> /dev/null || rc=$?
  STREAM_PID=""
  parse_frames
  n="$(frame_count)"
  if [ "$n" -gt "$seen" ]; then show_progress "$seen"; fi
  read -r code ctype < "$WORK/stream.code" || true
  if [ "$code" != 200 ]; then
    cp "$WORK/events.raw" "$WORK/resp"
    if [ -n "$code" ] && [ "$code" != 000 ]; then CODE="$code"; else CODE=000; cp "$WORK/stream.err" "$WORK/curl.err"; fi
    : > "$WORK/hdrs"
    die "7. GET /api/v1/demo/runs/$id/events answered $(answer); expected 200 text/event-stream"
  fi
  case "$ctype" in text/event-stream*) ;; *) log "warning: the event stream's Content-Type is '${ctype:-none}', not text/event-stream" ;; esac
  if ! has_end; then
    tunnel_check # a dead tunnel is the cause to report, not the stream it cut
    case "$rc" in
      0) why="the server closed it" ;;
      28) why="no end event within SMOKE_STREAM_MAX_S=${SMOKE_STREAM_MAX_S}s" ;;
      *) why="curl exit $rc: $(snippet "$WORK/stream.err")" ;;
    esac
    last="$(jq -r 'if length == 0 then "none"
      else last | "\(.event)" + (if (.data | type) != "object" then ""
                                 elif .event == "phase" then " \(.data.phase) \(.data.status)"
                                 elif .data.phase != null then " in phase \(.data.phase)"
                                 else "" end) end' "$WORK/frames.json" 2> /dev/null || echo unknown)"
    die "7. the event stream of run $id ended before its end event ($why) after $n events; the last: $last"
  fi
  jq '[.[] | select(.event == "end")] | last | .data' "$WORK/frames.json" > "$WORK/end.json"
  log "7. end event received after $n events"
}

# --- full: the run's result (step 8) ------------------------------------------
# shellcheck disable=SC2016
CHECK_JQ='
def ts:
  ascii_upcase
  | capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?<f>\\.[0-9]+)?(?<z>Z|[+-][0-9]{2}:[0-9]{2})$")
  | ((.d + "Z") | fromdateiso8601)
    + (if .f == null then 0 else ("0" + .f | tonumber) end)
    - (if .z == "Z" then 0
       else (if .z[0:1] == "-" then -1 else 1 end) * ((.z[1:3] | tonumber) * 3600 + (.z[4:6] | tonumber) * 60) end);
def req: if (.result | type) == "object" then .result.requests else null end;
. as $r
| [$frames[0][] | select(.event == "sample" and (.data | type) == "object" and .data.run_id == $id)] as $s
| ([$s[] | select(.data.rps != null)] | length) as $rps
| (try ([(.ended_at | ts) - (.started_at | ts)] | .[0]) catch null) as $d
| {duration_s: (if $d == null then null else ($d * 10 | round) / 10 end),
   samples: ($s | length), samples_with_rps: $rps,
   failures: (
     if type != "object" then ["8. the end event of run \($id) does not carry a Run"]
     else [
       (if .run_id != $id then "8. the end event names run \(.run_id), not \($id)" else empty end),
       (if .status != "completed"
        then "8. run \($id) ended \(.status)" + (if .reason != null then " (reason \(.reason))" else "" end) + ", not completed"
        else empty end),
       (if (.phases | type) != "array" or (.phases | length) != 3
        then "8. run \($id) has \(if (.phases | type) == "array" then (.phases | length) else 0 end) phases, not 3"
        else empty end),
       (if (.phases | type) == "array" then .phases[] else empty end
        | select((req | type) != "number" or req <= 0)
        | "8. phase \(.name) (\(.status)): result.requests is \(req // "missing"); expected more than 0"),
       (if $d == null then "8. run \($id) has no usable started_at and ended_at (\(.started_at), \(.ended_at))"
        elif $d > $max then "8. run \($id) took \(($d * 10 | round) / 10) s from started_at to ended_at, more than SMOKE_MAX_RUN_S=\($max)"
        else empty end),
       (if $rps < $min
        then "8. the stream carried \($rps) sample events with a non-null rps (of \($s | length) samples); expected at least \($min)"
        else empty end)
     ] end)}'

print_table() {
  {
    printf '%-22s %-10s %9s %11s %9s %9s %9s\n' phase status requests http_errors p50_ms p95_ms p99_ms
    jq -r 'if type == "object" and (.phases | type) == "array" then .phases[] else empty end
      | (if (.result | type) == "object" then .result else {} end) as $x
      | [.name, .status, ($x.requests // "-"), ($x.http_errors // "-"), ($x.p50_ms // "-"),
         ($x.p95_ms // "-"), ($x.p99_ms // "-")] | map(tostring) | @tsv' "$WORK/end.json" 2> /dev/null |
      while IFS="$(printf '\t')" read -r n s rq he p50 p95 p99; do
        printf '%-22s %-10s %9s %11s %9s %9s %9s\n' "$n" "$s" "$rq" "$he" "$p50" "$p95" "$p99"
      done
  } || true
}

fail() {
  printf '%s\n' "$*" >> "$WORK/failures"
  log "FAIL $*"
}

write_summary() {
  local verdict=fail
  case "$1" in 0) verdict=pass ;; 129 | 130 | 143) verdict=interrupted ;; esac
  [ -s "$WORK/end.json" ] || echo null > "$WORK/end.json"
  [ -s "$WORK/check.json" ] || echo '{}' > "$WORK/check.json"
  touch "$WORK/failures" "$WORK/others.jsonl"
  jq -n --arg verdict "$verdict" --arg enq "$ENQUEUED" --arg rules "$RULES_N" \
    --rawfile failures "$WORK/failures" --slurpfile end "$WORK/end.json" \
    --slurpfile check "$WORK/check.json" --slurpfile others "$WORK/others.jsonl" '
    {verdict: $verdict,
     failures: ($failures | split("\n") | map(select(length > 0))),
     runs: ($enq | split(" ") | map(select(length > 0) | capture("^(?<client>[^=]+)=(?<run_id>.*)$"))),
     run: $end[0],
     duration_s: $check[0].duration_s,
     samples: {total: $check[0].samples, with_rps: $check[0].samples_with_rps},
     other_runs: $others,
     enabled_demo_rules: (if $rules == "" then null else ($rules | tonumber) end)}' > "$OUT"
  log "summary written to $OUT"
}

# --- modes ------------------------------------------------------------------------
do_full() {
  local a st q line last_line="" deadline r client id
  : > "$WORK/failures"

  # 1. health
  wait_reachable "$DEMO/api/v1/demo/health"
  line="$(jq -r 'if type == "object" then "ok=\(.ok) accepting=\(.accepting)"
    + ([(.checks // {}) | to_entries[] | select(.value != true) | .key] as $f
       | if ($f | length) > 0 then ", failing checks: " + ($f | join(", ")) else "" end)
    else empty end' "$WORK/resp" 2> /dev/null || true)"
  if [ "$CODE" != 200 ]; then
    [ -z "$line" ] || die "1. GET /api/v1/demo/health answered HTTP $CODE ($line); expected 200"
    die "1. GET /api/v1/demo/health answered $(answer); expected 200"
  fi
  log "1. health 200 ($line)"

  # 2. the operator API is not on the demo port
  api GET "$DEMO/api/v1/rules" 10
  case "$CODE" in
    404) ;;
    2??) die "2. GET /api/v1/rules on the demo port answered HTTP $CODE; expected 404 (the operator API must not be reachable on port 8090)" ;;
    *) die "2. GET /api/v1/rules on the demo port answered $(answer); expected 404" ;;
  esac
  log "2. GET /api/v1/rules on the demo port: 404"

  # 3. the operator API still works on its own port
  api GET "$OPS/readyz" 10
  [ "$CODE" = 200 ] || die "3. the operator API's GET /readyz (port 8080) answered $(answer); expected 200"
  log "3. operator /readyz: 200"

  # 4. first enqueue
  post_run smoke-a
  case "$CODE" in
    201) [ -n "$POSTED_ID" ] || die "4. POST /api/v1/demo/runs as smoke-a answered 201 without a usable run_id: $(snippet "$WORK/resp")" ;;
    429)
      r=""
      [ "$(err_code)" = rate_limited ] && r="; each client may enqueue once per 5 minutes, so wait before running full again"
      [ "$(err_code)" = queue_full ] && r="; the queue was full before the smoke started (see GET /api/v1/demo/state)"
      die "4. POST /api/v1/demo/runs as smoke-a answered $(answer); expected 201$r" ;;
    403) die "4. POST /api/v1/demo/runs as smoke-a answered $(answer); expected 201: manteion refused the edge secret from Secret $NS/$EDGE_SECRET_NAME" ;;
    *) die "4. POST /api/v1/demo/runs as smoke-a answered $(answer); expected 201" ;;
  esac
  a="$POSTED_ID"
  log "4. smoke-a: 201, run $a, position $(jq -r '.position' "$WORK/resp" 2> /dev/null || echo '?')"
  start_stream "$a"

  # 5. a second enqueue by the same client
  post_run smoke-a
  case "$CODE:$(err_code)" in
    429:client_has_run | 429:rate_limited) log "5. smoke-a again: $(answer)" ;;
    201:*) die "5. a second POST as smoke-a was accepted (201, run ${POSTED_ID:-?}); expected 429 client_has_run or rate_limited" ;;
    *) die "5. a second POST as smoke-a answered $(answer); expected 429 client_has_run or rate_limited" ;;
  esac

  # 6. fill the queue, then one more
  if [ "$SMOKE_FILL_QUEUE" = 1 ]; then
    for client in smoke-b smoke-c; do
      post_run "$client"
      case "$CODE" in
        201) [ -n "$POSTED_ID" ] || die "6. POST as $client answered 201 without a usable run_id: $(snippet "$WORK/resp")" ;;
        *) die "6. POST /api/v1/demo/runs as $client answered $(answer); expected 201" ;;
      esac
      log "6. $client: 201, run $POSTED_ID, position $(jq -r '.position' "$WORK/resp" 2> /dev/null || echo '?')"
    done
    post_run smoke-d
    case "$CODE:$(err_code)" in
      429:queue_full) log "6. smoke-d: $(answer)" ;;
      201:*) die "6. a fourth POST (smoke-d) was accepted with three runs queued (201, run ${POSTED_ID:-?}); expected 429 queue_full" ;;
      *) die "6. a fourth POST (smoke-d) answered $(answer); expected 429 queue_full" ;;
    esac
  else
    log "6. skipped (SMOKE_FILL_QUEUE=0)"
  fi

  # 7. smoke-a's events to the end
  follow_stream "$a"

  # 8. the run's result
  if jq --arg id "$a" --argjson max "$SMOKE_MAX_RUN_S" --argjson min "$MIN_SAMPLES" \
    --slurpfile frames "$WORK/frames.json" "$CHECK_JQ" "$WORK/end.json" > "$WORK/check.json" 2> "$WORK/check.err"; then
    jq -r '.failures[]' "$WORK/check.json" > "$WORK/check.failures"
    while IFS= read -r line; do fail "$line"; done < "$WORK/check.failures"
    log "8. run $a: $(jq -r '.status // "?"' "$WORK/end.json" 2> /dev/null), $(jq -r '"\(.duration_s // "?") s from start to end, \(.samples) sample events, \(.samples_with_rps) with a non-null rps"' "$WORK/check.json")"
  else
    echo '{}' > "$WORK/check.json"
    fail "8. could not evaluate the end event of run $a: $(snippet "$WORK/check.err")"
  fi
  print_table

  # 9. the run as GET /runs/{id} returns it
  api GET "$DEMO/api/v1/demo/runs/$a" 20
  st="$(jq -r 'if type == "object" then (.status | tostring) else "" end' "$WORK/resp" 2> /dev/null || true)"
  r="$(jq -r '.status | tostring' "$WORK/end.json" 2> /dev/null || true)"
  if [ "$CODE" != 200 ]; then
    fail "9. GET /api/v1/demo/runs/$a answered $(answer); expected 200"
  elif [ "$st" != "$r" ]; then
    fail "9. GET /api/v1/demo/runs/$a says status '$st', the end event said '$r'"
  else
    log "9. GET /api/v1/demo/runs/$a: 200, $st"
  fi

  # 10. the queue empties
  log "10. waiting up to ${SMOKE_QUEUE_TIMEOUT_S}s for the queue to empty"
  deadline=$((SECONDS + SMOKE_QUEUE_TIMEOUT_S))
  while :; do
    tunnel_check
    api GET "$DEMO/api/v1/demo/state" 10
    q=""
    if [ "$CODE" = 200 ]; then
      q="$(jq -r 'if (.queue | type) == "array" then (.queue | length) else "" end' "$WORK/resp" 2> /dev/null || true)"
      line="$(jq -r '"queue: " + (if (.queue | length) == 0 then "empty"
        else [.queue[] | "\(.run_id) \(.status) at \(.position)"] | join(", ") end)
        + (if .running != null then "; running phase \(.running.phase)" else "" end)' "$WORK/resp" 2> /dev/null || true)"
      if [ -n "$line" ] && [ "$line" != "$last_line" ]; then log "10. $line"; last_line="$line"; fi
      [ -n "$q" ] || log "10. GET /api/v1/demo/state has no queue array: $(snippet "$WORK/resp")"
      [ "$q" != 0 ] || break
    else
      log "10. GET /api/v1/demo/state: $(answer)"
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "10. the queue was not empty after ${SMOKE_QUEUE_TIMEOUT_S}s (${last_line:-no readable state})"
      break
    fi
    nap "$SMOKE_POLL_S"
  done

  # 11. recent lists the run
  api GET "$DEMO/api/v1/demo/runs/recent" 20
  if [ "$CODE" != 200 ]; then
    fail "11. GET /api/v1/demo/runs/recent answered $(answer); expected 200"
  elif jq -e --arg id "$a" '(.runs | type) == "array" and any(.runs[]; .run_id == $id)' "$WORK/resp" > /dev/null 2>&1; then
    log "11. GET /api/v1/demo/runs/recent lists run $a"
  else
    fail "11. GET /api/v1/demo/runs/recent does not list run $a: $(snippet "$WORK/resp")"
  fi

  # The other runs this smoke queued, for the record (not a check).
  : > "$WORK/others.jsonl"
  for r in $ENQUEUED; do
    client="${r%%=*}"
    id="${r#*=}"
    [ "$id" != "$a" ] && valid_id "$id" || continue
    api GET "$DEMO/api/v1/demo/runs/$id" 20
    if [ "$CODE" = 200 ]; then
      jq -c --arg c "$client" '{client: $c, run_id, status, reason}' "$WORK/resp" >> "$WORK/others.jsonl" 2> /dev/null || true
      log "$client's run $id: $(jq -r '.status + (if .reason != null then " (\(.reason))" else "" end)' "$WORK/resp" 2> /dev/null || echo '?')"
    else
      log "$client's run $id: GET answered $(answer)"
    fi
  done

  # 12. no demo rule left enabled
  if read_rules; then
    echo "enabled_demo_rules=$RULES_N"
    if [ "$RULES_N" = 0 ]; then
      log "12. no demo-run-* rule is enabled"
    else
      fail "12. $RULES_N demo-run-* rule(s) still enabled: $RULES_NAMES"
    fi
  else
    fail "12. $RULES_ERR"
  fi

  if [ -s "$WORK/failures" ]; then
    log "FAIL: $(wc -l < "$WORK/failures" | tr -d ' ') check(s) failed:"
    while IFS= read -r line; do log "  $line"; done < "$WORK/failures"
    exit 1
  fi
  log "PASS: run $a completed its three phases in $(jq -r '.duration_s' "$WORK/check.json") s with $(jq -r '.samples_with_rps' "$WORK/check.json") samples; the queue limits held, the operator API stayed off the demo port and no demo rule is enabled"
}

do_enqueue() {
  wait_reachable "$DEMO/api/v1/demo/health" # reachability only: the POST is never retried
  post_run "$SMOKE_CLIENT"
  case "$CODE" in
    201)
      [ -n "$POSTED_ID" ] || die "POST /api/v1/demo/runs answered 201 without a usable run_id: $(snippet "$WORK/resp")"
      echo "run_id=$POSTED_ID"
      log "queued as client $SMOKE_CLIENT at position $(jq -r '.position' "$WORK/resp" 2> /dev/null || echo '?')"
      if [ -n "$OUT" ]; then cp "$WORK/resp" "$OUT"; log "201 body written to $OUT"; fi ;;
    403) die "POST /api/v1/demo/runs answered $(answer): manteion refused the edge secret from Secret $NS/$EDGE_SECRET_NAME" ;;
    *) die "POST /api/v1/demo/runs as client $SMOKE_CLIENT answered $(answer); expected 201" ;;
  esac
}

do_show() {
  wait_reachable "$DEMO/api/v1/demo/runs/$RUN_ARG"
  case "$CODE" in
    200) ;;
    404) die "run $RUN_ARG: $(answer)" ;;
    *) die "GET /api/v1/demo/runs/$RUN_ARG answered $(answer); expected 200" ;;
  esac
  jq -e --arg id "$RUN_ARG" 'type == "object" and .run_id == $id' "$WORK/resp" > /dev/null 2>&1 ||
    die "GET /api/v1/demo/runs/$RUN_ARG did not return that run's Run JSON: $(snippet "$WORK/resp")"
  cat "$WORK/resp"
  [ "$(tail -c 1 "$WORK/resp" | od -An -tx1 | tr -d ' \n')" = 0a ] || echo
  if [ -n "$OUT" ]; then cp "$WORK/resp" "$OUT"; log "Run JSON written to $OUT"; fi
}

do_rules() {
  wait_reachable "$OPS/readyz"
  read_rules || die "$RULES_ERR"
  echo "enabled_demo_rules=$RULES_N"
  [ "$RULES_N" = 0 ] || log "enabled: $RULES_NAMES"
  if [ -n "$OUT" ]; then
    jq '{enabled_demo_rules: length, names: map(.name)}' "$WORK/demo-rules.json" > "$OUT"
    log "count written to $OUT"
  fi
}

open_tunnel
case "$MODE" in
  full) do_full ;;
  enqueue) do_enqueue ;;
  show) do_show ;;
  rules) do_rules ;;
esac
exit 0
