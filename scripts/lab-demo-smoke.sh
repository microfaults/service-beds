#!/usr/bin/env bash
# LAN smoke of manteion's public demo routes, driven from the Mac with curl
# through one ssh tunnel to the k3s box:
#   127.0.0.1:18090 -> Service faults-lab/manteion port 8090 (the demo routes)
#   127.0.0.1:18080 -> Service faults-lab/manteion port 8080 (the operator API)
#
#   scripts/lab-demo-smoke.sh [full|enqueue|show RUN_ID|rules] [--out FILE]
#   scripts/lab-demo-smoke.sh gate [--repeat N] [--scenario ID] [--out FILE]
#
# See usage() below for the modes, the environment and the exit codes.
#
# Safety: the script changes nothing on the server except the runs it queues.
# Those end by themselves (the demo API has no cancel route); when the script
# stops early it names the runs it queued (gate: those it has not seen end).
# In the default tunnel mode nothing runs or listens on the box; gate also
# reads the namespace's pods and pod metrics over ssh (read-only, never a
# Secret). The edge secret (enqueue, full and gate) is read over ssh straight
# into a mode-600 header file in a private work directory and handed to curl
# as -H @file: it is never printed, never in a variable and never on a command
# line. In those modes it rides on every request to the demo port, as the
# public edge sends it, and on nothing else. It goes only to a port this
# script's own ssh holds: the script refuses to start when anything already
# listens on 18090 or 18080, and attaches the secret only after lsof has shown
# its ssh listening on both, checking just before each such request that the
# ssh still runs. curl runs with -q and --noproxy '*', so neither a curl config
# file nor a proxy variable can log or divert it. Every exit path stops the
# event stream, closes the tunnel and removes the work directory.
# Unlike lab-smoke.sh the tunnel does not outlive a signal: no cleanup step
# needs to reach manteion.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/lab-demo-smoke.sh [full|enqueue|show RUN_ID|rules] [--out FILE]
       scripts/lab-demo-smoke.sh gate [--repeat N] [--scenario ID] [--out FILE]

Exercises manteion's public demo routes (Service port 8090) from the LAN.
Each run opens one ssh tunnel to the k3s box and closes it on exit:
  127.0.0.1:18090 -> manteion:8090 (demo routes)
  127.0.0.1:18080 -> manteion:8080 (operator API)

Modes:
  full (default)  touches all seven demo routes; in order, stopping at the
                  first failure:
                    1. GET /api/v1/demo/health is 200
                    2. reads need no secret: GET /api/v1/demo/state without
                       the edge secret (as client smoke-no-secret) is 200;
                       and a POST /api/v1/demo/runs with a wrong secret (64
                       hex characters made here, not the real one) is 403
                       forbidden
                    3. GET /api/v1/rules on the demo port is 404
                       {"error":"not_found"}
                    4. the operator API's GET /readyz is 200
                    5. GET /api/v1/demo/scenarios is 200 with at least 4
                       scenarios and exactly one default; the ids are
                       unique, and each scenario has the phases baseline
                       (no fault), memory and cpu (fault memory and cpu,
                       each naming a target service and an intensity);
                       every id and target is letters, digits, _ and -
                       only
                    6. a POST naming a made-up scenario id (as client
                       smoke-bad-scenario) is 400 bad_request
                    7. POST /api/v1/demo/runs as client smoke-a with no body
                       is 201 with status queued at position 0 (the queue
                       was empty), and GET /api/v1/demo/runs/{id} shows the
                       run is the default scenario
                    8. the same POST as smoke-a again is 429
                       (client_has_run or rate_limited)
                    9. POST as smoke-b with body {"scenario": <the first
                       scenario that is not the default>} and as smoke-c
                       with body {} are 201 (status queued, a whole-number
                       position), and each run reads back as that scenario
                       (smoke-c's as the default); as smoke-d 429 queue_full
                       (SMOKE_FILL_QUEUE=0 skips step 9)
                    Every 429 must carry Retry-After: <positive whole number>.
                   10. smoke-a's event stream reaches its end event
                  then, all checked and reported together:
                   11. the run is the default scenario and completed: status
                       completed, reason and position null, scenario the
                       default's id; phases baseline, memory, cpu in that
                       order, each completed with duration_s 40 and
                       result.requests > 0; baseline without a fault, memory
                       and cpu with fault memory and cpu on the target and at
                       the intensity the catalog gives; fault_observed true on
                       both fault phases (null, false or a missing field is a
                       failure naming the phase); ended_at later
                       than started_at by at most SMOKE_MAX_RUN_S; and the
                       stream carried at least 20 sample events with a
                       non-null rps
                   12. GET /api/v1/demo/runs/{id} is 200 with the same status
                   13. GET /api/v1/demo/state shows an empty queue and no
                       running run on two polls in a row
                   14. GET /api/v1/demo/runs/recent lists the run
                   15. the operator API's GET /api/v1/rules is a JSON array
                       of rules and none named demo-run-* is enabled
                  The stream is opened as soon as step 7's POST returns, so
                  no event is missed. With the queue filled, full waits for
                  three runs back to back (about 7 minutes on the lab). A
                  client may enqueue once per 5 minutes: wait that long
                  before running full again.
  enqueue         POST one run (no body: the default scenario) as client
                  $SMOKE_CLIENT; prints run_id=<id>
  show RUN_ID     prints the Run JSON of RUN_ID as manteion returns it
  rules           prints enabled_demo_rules=<n>: the rules in the operator
                  API's GET /api/v1/rules named demo-run-* with enabled true
  gate            proves scenarios before release. It starts only when GET
                  /api/v1/demo/health is 200 and GET /api/v1/demo/scenarios
                  is a usable catalog (checked as in full's step 5, with at
                  least one scenario). For each scenario in the catalog's
                  order (or only --scenario ID), N runs (--repeat N, default
                  1, at most 100) one after another, each POSTed with body
                  {"scenario": ID} as a new client
                  gate-<scenario>-<n>-<8 random hex characters> and followed
                  on its event stream to its end event. A 429 is waited out
                  as its Retry-After asks (then the same POST again; at most
                  SMOKE_QUEUE_TIMEOUT_S in all); with a new client per run
                  that is not expected. It prints each run's queue
                  position; a run queued at position P > 0 waits behind P
                  others, so its event stream may take P + 1 times
                  SMOKE_STREAM_MAX_S. The run's reads and its stream go as
                  its client, with the edge secret, like full's.
                  Before the first run, after each run, and once more
                  SMOKE_GATE_SETTLE_S after each scenario's last run (the
                  settle read: memory peaks after its phase, so an OOM kill
                  can come after a run's end; it is also the next
                  scenario's "before"), ONE ssh call reads every pod of
                  namespace faults-lab, read-only: name, UID and, per
                  container, the restart count and the last termination's
                  reason and time; and, best effort, kubectl top pod. A pod
                  that is gone or has a new UID, or a container whose
                  restart count rose, is a restart; a last termination
                  reason OOMKilled that is new since the read before is an
                  OOM kill; either counts for the scenario whose run or
                  settle read saw it. A target pod whose working set
                  (kubectl top) after a run or at the settle read is over
                  SMOKE_GATE_MEM_MAX_MI fails the scenario, with the figure;
                  a target kubectl top gives no figure for is reported as
                  n/a and fails nothing. After the settle read, when GET
                  /api/v1/demo/state shows no run queued or running, the
                  operator API's rules are read as in mode rules, and each
                  enabled demo-run-* rule fails the scenario, named (with a
                  run queued or running the check is skipped, and gate says
                  so). Then the scenario's proof is judged: in each fault
                  phase fault_observed must be true in at least N - A of
                  the N runs, A being SMOKE_GATE_NULL_ALLOWED, so a null is
                  allowed A times and a false or missing one never. Right
                  after that, gate logs the scenario's line (below), now
                  judged, on stderr as: gate: ID judged: LINE.
                  After a restart or an OOM kill, and after a POST that is
                  not 201 or a pod read that fails, no new run is started
                  and no further settle read made (the current run is
                  always followed to its end first). At the end, also after
                  a failure or an interrupt (the settle wait included), it
                  prints one line per scenario on stdout:
                    scenario=ID runs=N completed=N memory_observed=T/F/N
                    cpu_observed=T/F/N null_allowed=A proof=PROOF
                    restarts=N oom_kills=N demo_rules=RULES
                    target_memory=SERVICE:BEFORE->AFTER[,...]
                    target_memory_max=SERVICE:MAX[,...] result=RESULT
                  runs counts the runs gate tried (a refused POST included);
                  completed those that ended completed as the scenario they
                  asked for (its id; phases baseline, memory, cpu, all
                  completed, the fault phases on the catalog's target and
                  intensity); memory_observed and cpu_observed count that
                  phase's fault_observed true/false/null; proof is ok,
                  failed:PHASES (the fault phases with too few true, or
                  with a false or missing fault_observed) or unjudged (the
                  gate stopped before the scenario's settle read, and no
                  run had a false or missing one); restarts and oom_kills
                  include the settle read; demo_rules is the number of
                  enabled demo-run-* rules, skipped, failed (a read failed)
                  or n/a (not reached); target_memory is kubectl top's
                  memory of the scenario's target pods before its first
                  run and at its settle read, target_memory_max the highest
                  after a run or at the settle read (n/a when the metrics
                  are unavailable); result is the scenario's own verdict:
                  fail:REASONS, with the reasons that apply in this order:
                  runs (a run did not complete as asked), proof (failed),
                  restarts, oom_kills, demo_rules (an enabled demo-run-*
                  rule, or the check failed) and memory (a target over
                  SMOKE_GATE_MEM_MAX_MI; n/a never counts); else pass, or
                  unjudged when the gate stopped before the scenario's
                  settle read or that read failed. gate fails (exit 1)
                  when any run did not complete, any fault_observed was
                  false or missing, a fault phase had fewer than N - A
                  true, any pod restarted or was OOM-killed, a target was
                  over SMOKE_GATE_MEM_MAX_MI, or a demo-run-* rule was
                  enabled with no run queued or running. A run takes about
                  2.5 minutes on the lab, and each scenario adds its settle
                  wait. A scenario is released after ten clean runs:
                    scripts/lab-demo-smoke.sh gate --repeat 10

Like the public edge, full, enqueue and gate send the edge secret and a
client id (X-Demo-Client: smoke-a in full, $SMOKE_CLIENT in enqueue, the
run's client in gate) on every request to the demo port, reads and the
event stream included, so manteion counts them per client. Only full's
step 2 leaves it out on purpose, on two requests. show and rules send
neither and so are manteion's one shared client "local"; they need no
Secret read. Requests to the operator port never carry the secret.

Every mode refuses to start while anything listens on 127.0.0.1:18090 or
127.0.0.1:18080 (a tunnel left by lab-smoke.sh holds 18080), and sends no
request until lsof shows its own ssh holding both ports. Each request that
carries the edge secret checks just before it is sent that this ssh process
is still running; the first request is also checked after its answer.
Without lsof that ownership cannot be proven: the script says so in one
warning line, and sends nothing until both ports accept a connection (they
were free before ssh started, so normally it is ssh that now holds them).
Every curl runs with -q (no ~/.curlrc or other curl config) and
--noproxy '*' (no proxy from http_proxy, ALL_PROXY or the like), so each
request goes straight to the local tunnel port.

Options:
  --out FILE      also write JSON to FILE. full: a summary written on pass and
                  fail, {verdict, failures, warnings, runs:[{client, run_id}],
                  run, duration_s, samples:{total, with_rps, with_target},
                  other_runs, enabled_demo_rules}; enqueue: the 201 body; show:
                  the Run JSON; rules: {enabled_demo_rules, names}; gate: a
                  summary written on every exit after its first pod read,
                  {verdict, repeat, null_allowed, settle_s, mem_max_mi,
                  scenarios:[{id, runs, completed, fault_observed:{memory,
                  cpu: each {true, false, null}}, null_allowed, proof,
                  proof_failed, restarts, oom_kills, demo_rules:{check,
                  enabled}, target_memory:{SERVICE:{before, after, max}},
                  run_ids, result, reasons}], failures}; result is pass,
                  fail or unjudged, and reasons ([] unless fail) are the
                  line's REASONS
  --repeat N      gate only: runs per scenario (1 to 100; default 1)
  --scenario ID   gate only: just this scenario (an id the catalog lists)
  -h, --help      show this text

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
               Every ssh call adds -o ControlMaster=no -o ControlPath=none,
               so a multiplexing ssh config cannot keep a master (and the
               forwards) alive after the script exits.
  SMOKE_FILL_QUEUE         1 (default) or 0: 0 skips step 9 of full
  SMOKE_CLIENT             X-Demo-Client of enqueue (default smoke-enqueue;
                           letters, digits, '.', '_' and '-', at most 200)
  SMOKE_MAX_RUN_S          step 11's bound on the run's duration (default 210)
  SMOKE_STREAM_MAX_S       curl --max-time of an event stream (default 330,
                           a little above manteion's 5 min run cap); in
                           gate, a run queued at position P gets (P + 1)
                           times this
  SMOKE_QUEUE_TIMEOUT_S    step 13's wait for the drain; in gate, the most a
                           run's POST waits out 429s (default 900)
  SMOKE_CONNECT_TIMEOUT_S  wait for the tunnel to answer (default 30)
  SMOKE_POLL_S             step 13's poll interval (default 5)
  SMOKE_GATE_SETTLE_S      gate: the wait after each scenario's last run
                           before its settle read (default 120)
  SMOKE_GATE_MEM_MAX_MI    gate: the most a target pod's working set may be,
                           in Mi, after a run or at a settle read (default
                           96, of the targets' 128Mi limit)
  SMOKE_GATE_NULL_ALLOWED  gate: A, how many of a fault phase's N runs may
                           lack a true fault_observed (default 0 when N < 10,
                           1 when N >= 10); 0 or more, and less than N
  The numeric settings take whole numbers of at least 1 (but
  SMOKE_GATE_NULL_ALLOWED, which may be 0).

The edge secret, needed by enqueue, full and gate, comes from Secret
faults-lab/manteion-demo-edge (key EDGE_SECRET), read over ssh.

Output: progress and errors go to stderr. full and gate print
run_id=<id> client=<client> on stdout for each run they queue as soon as
the run exists; then full prints a per-phase table of smoke-a's run and
enabled_demo_rules=<n>, and gate its scenario lines.

Exit status: 0 full or gate passed, or another mode did its job (rules exits
0 whatever the count); 1 a check failed, or a route, the tunnel or ssh
failed; 2 bad usage, including a bad setting, a missing LAB_SSH, and a
--scenario that the catalog does not list (found once the catalog is read,
before any run); 129/130/143 interrupted by HUP/INT/TERM. Requires ssh, curl
and jq.
EOF
}

log() { echo "lab-demo-smoke: $*" >&2 || true; }
usage_error() { log "$*"; usage >&2; exit 2; }
env_error() { log "$*"; exit 2; }

# Run ids are id.New("demo"): demo-<uuid>. Anything else is refused before it
# becomes part of a URL path. Scenario ids (from --scenario or the catalog)
# and the catalog's targets pass the same test (read_catalog checks every one)
# before they go into a body, a client id or a list of words.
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
GATE_REPEAT=""
GATE_SCENARIO=""
GATE_OPTS=""      # non-empty when a gate option was given
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --out)
      [ $# -ge 2 ] && [ -n "$2" ] || usage_error "--out needs a file"
      OUT="$2"; shift 2 ;;
    --out=*) OUT="${1#--out=}"; [ -n "$OUT" ] || usage_error "--out needs a file"; shift ;;
    --repeat)
      [ $# -ge 2 ] && [ -n "$2" ] || usage_error "--repeat needs a number"
      GATE_REPEAT="$2"; GATE_OPTS="$GATE_OPTS --repeat"; shift 2 ;;
    --repeat=*) GATE_REPEAT="${1#--repeat=}"; GATE_OPTS="$GATE_OPTS --repeat"; shift ;;
    --scenario)
      [ $# -ge 2 ] && [ -n "$2" ] || usage_error "--scenario needs a scenario id"
      GATE_SCENARIO="$2"; GATE_OPTS="$GATE_OPTS --scenario"; shift 2 ;;
    --scenario=*) GATE_SCENARIO="${1#--scenario=}"; GATE_OPTS="$GATE_OPTS --scenario"; shift ;;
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
  full | enqueue | rules | gate) ;;
  show)
    [ -n "$RUN_ARG" ] || usage_error "show needs a RUN_ID"
    valid_id "$RUN_ARG" || usage_error "RUN_ID must be a run id such as demo-<uuid> (letters, digits, '_' and '-')" ;;
  *) usage_error "unknown mode: $MODE" ;;
esac
if [ "$MODE" = gate ]; then
  GATE_REPEAT="${GATE_REPEAT:-1}"
  case "$GATE_REPEAT" in '' | *[!0-9]*) usage_error "--repeat must be a whole number from 1 to 100" ;; esac
  [ "${#GATE_REPEAT}" -le 3 ] || usage_error "--repeat must be a whole number from 1 to 100"
  GATE_REPEAT=$((10#$GATE_REPEAT))
  [ "$GATE_REPEAT" -ge 1 ] && [ "$GATE_REPEAT" -le 100 ] || usage_error "--repeat must be a whole number from 1 to 100"
  if [ -n "$GATE_SCENARIO" ]; then
    valid_id "$GATE_SCENARIO" || usage_error "--scenario must be a scenario id (letters, digits, '_' and '-', at most 128)"
  fi
elif [ -n "$GATE_OPTS" ]; then
  usage_error "--repeat and --scenario go only with mode gate"
fi

: "${SMOKE_TUNNEL:=clusterip}" "${SMOKE_FILL_QUEUE:=1}" "${SMOKE_CLIENT:=smoke-enqueue}"
: "${SMOKE_MAX_RUN_S:=210}" "${SMOKE_STREAM_MAX_S:=330}" "${SMOKE_QUEUE_TIMEOUT_S:=900}"
: "${SMOKE_CONNECT_TIMEOUT_S:=30}" "${SMOKE_POLL_S:=5}"
: "${SMOKE_GATE_SETTLE_S:=120}" "${SMOKE_GATE_MEM_MAX_MI:=96}"
for v in SMOKE_MAX_RUN_S SMOKE_STREAM_MAX_S SMOKE_QUEUE_TIMEOUT_S SMOKE_CONNECT_TIMEOUT_S SMOKE_POLL_S \
  SMOKE_GATE_SETTLE_S SMOKE_GATE_MEM_MAX_MI; do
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
# gate's null allowance A: in each fault phase of a scenario, fault_observed
# must be true in at least N - A of its N runs (N = --repeat). Default 0 when
# N < 10, 1 when N >= 10; it must be less than N, or the gate could pass
# without one true fault_observed.
GATE_ALLOW=""
case "${SMOKE_GATE_NULL_ALLOWED:-}" in
  '') ;;
  *[!0-9]*) env_error "SMOKE_GATE_NULL_ALLOWED must be a whole number of 0 or more" ;;
  *) if [ "${#SMOKE_GATE_NULL_ALLOWED}" -le 3 ]; then GATE_ALLOW=$((10#$SMOKE_GATE_NULL_ALLOWED)); else GATE_ALLOW=1000; fi ;;
esac
if [ "$MODE" = gate ]; then
  if [ -z "$GATE_ALLOW" ]; then
    GATE_ALLOW=0
    [ "$GATE_REPEAT" -lt 10 ] || GATE_ALLOW=1
  elif [ "$GATE_ALLOW" -ge "$GATE_REPEAT" ]; then
    env_error "SMOKE_GATE_NULL_ALLOWED=$SMOKE_GATE_NULL_ALLOWED must be less than --repeat ($GATE_REPEAT): with that allowance gate could pass without one true fault_observed"
  fi
fi
# One event stream's curl --max-time: SMOKE_STREAM_MAX_S, which gate extends
# for a run queued behind others.
STREAM_MAX="$SMOKE_STREAM_MAX_S"
[ -n "${LAB_SSH:-}" ] || env_error "set LAB_SSH to the ssh destination of the k3s box (user@host); the script opens its own tunnel through it"

die() {
  log "$*"
  if [ -n "${WORK:-}" ] && [ -d "$WORK" ]; then printf '%s\n' "$*" >> "$WORK/failures" || true; fi
  exit 1
}

for tool in ssh curl jq; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not on PATH"
done
# gate: a random part for its client ids, so that two gates within the
# per-client enqueue interval never share a client.
GATE_SUFFIX=""
if [ "$MODE" = gate ]; then
  GATE_SUFFIX="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  [ "${#GATE_SUFFIX}" -eq 8 ] || die "could not make a random client id suffix from /dev/urandom"
fi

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
ENQUEUED=""       # "client=run_id ..." for every 201 this run received (gate: those not seen to end)
RULES_N=""
TUNNEL_HELD=0     # 1 once lsof showed this script's ssh holding both ports
GATE_STARTED=0    # 1 once gate has read the catalog and the pods: it then always prints its summary
GATE_STOP=0       # 1 when gate must start no new run
# full, enqueue and gate talk to the demo port as the public edge does: the
# edge secret and a client id on every request (see demo_api). gate sets
# READ_CLIENT to each run's own client while it follows that run.
EDGE=0
READ_CLIENT=""
case "$MODE" in
  full) EDGE=1; READ_CLIENT=smoke-a ;;
  enqueue) EDGE=1; READ_CLIENT="$SMOKE_CLIENT" ;;
  gate) EDGE=1; READ_CLIENT="gate-$GATE_SUFFIX" ;;
esac
# WORK is created at the bottom of the file, after the traps below are set
# and every function cleanup may call exists.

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
    log "runs this script queued; any still queued or running ends by itself within a few minutes (the demo API has no cancel route):"
    local r
    for r in $ENQUEUED; do log "  client ${r%%=*}: run ${r#*=}"; done
  fi
  if [ -n "$UNSURE" ]; then
    log "a POST as client(s) $UNSURE got no answer: it may have queued a run whose id this script never saw (see GET /api/v1/demo/state)"
  fi
  if [ "$rc" -ne 0 ] && { [ -n "$ENQUEUED" ] || [ -n "$UNSURE" ]; }; then
    log "once they have ended, run 'scripts/lab-demo-smoke.sh rules' to confirm no demo-run-* rule is enabled; each client can queue again five minutes after its last enqueue"
  fi
  if [ "$MODE" = full ] && [ -n "$OUT" ]; then
    write_summary "$rc" || log "warning: could not write the summary to $OUT"
  fi
  if [ "$MODE" = gate ] && [ "$GATE_STARTED" = 1 ]; then
    gate_summary "$rc" || log "warning: could not print the gate's summary"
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

# Both curl call sites (api and start_stream) start with  curl -q --noproxy '*'
#   -q must be the very first argument: it stops curl from reading a config
#     file (.curlrc, found through CURL_HOME, XDG_CONFIG_HOME or HOME), so a
#     user's "verbose", "trace", "proxy" or "header" setting cannot copy the
#     edge secret into curl.err (which messages quote) or send it elsewhere.
#   --noproxy '*' sends every request straight to 127.0.0.1, whatever
#     http_proxy, https_proxy, ALL_PROXY/all_proxy, NO_PROXY or any other
#     *_PROXY variable says (curl ignores HTTP_PROXY in upper case anyway).
# The requests are plain http to 127.0.0.1, so curl's TLS variables
# (CURL_CA_BUNDLE, SSL_CERT_FILE, SSL_CERT_DIR, SSLKEYLOGFILE,
# CURL_SSL_BACKEND) and HTTP/3's QLOGDIR have nothing to act on; COLUMNS,
# SHELL, APPDATA and USERPROFILE do not touch a request. The caller's
# environment itself is left alone; ssh still sees all of it.
#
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
  run_bg "$WORK/code" "$WORK/curl.err" curl -q --noproxy '*' -sS -o "$WORK/resp" -D "$WORK/hdrs" -w '%{http_code}' \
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
# No connection sharing: a ControlMaster from the user's ssh config would
# otherwise hold the forwards after this script's ssh has gone. Every call puts
# -- before "$LAB_SSH", so a value starting with - is never read as an option.
SSH_ONCE="-o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none"
SSH_KEEP="$SSH_ONCE -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

# port_busy PORT: whether anything accepts a TCP connection on 127.0.0.1:PORT.
# The probe connects and closes without sending a byte. One that has not
# finished after 2 s counts as busy: the script never guesses "free".
port_busy() {
  (exec 3<> "/dev/tcp/127.0.0.1/$1") > /dev/null 2>&1 &
  INFLIGHT=$!
  local i=0 rc=0
  while kill -0 "$INFLIGHT" 2> /dev/null && [ "$i" -lt 20 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$INFLIGHT" 2> /dev/null; then
    kill -KILL "$INFLIGHT" 2> /dev/null || true
    wait "$INFLIGHT" 2> /dev/null || true
    INFLIGHT=""
    return 0
  fi
  wait "$INFLIGHT" 2> /dev/null || rc=$?
  INFLIGHT=""
  [ "$rc" -eq 0 ]
}
# listeners PORT: the pids listening on PORT (lsof), space-separated, or "".
listeners() {
  command -v lsof > /dev/null 2>&1 || return 0
  # shellcheck disable=SC2046 # word splitting joins the lines
  echo $(lsof -nP -t -iTCP:"$1" -sTCP:LISTEN 2> /dev/null || true)
}
# listener_desc PORT: who holds PORT, for messages. Names a tunnel this script
# or lab-smoke.sh would open from its -L argument, but never prints a command
# line (it holds the ssh destination).
listener_desc() {
  local pid comm args
  pid="$(listeners "$1")"
  pid="${pid%% *}"
  if [ -z "$pid" ]; then
    printf 'another process'
    return 0
  fi
  comm="$(ps -o comm= -p "$pid" 2> /dev/null || true)"
  comm="${comm##*/}"
  args="$(ps -o args= -p "$pid" 2> /dev/null || true)"
  case "$args" in
    *"-L 127.0.0.1:$DEMO_PORT:"*) printf '%s (pid %s), a tunnel left by an earlier run of this script' "${comm:-?}" "$pid" ;;
    *"-L 127.0.0.1:$OPS_PORT:"*) printf '%s (pid %s), a tunnel left by scripts/lab-smoke.sh' "${comm:-?}" "$pid" ;;
    *) printf '%s (pid %s)' "${comm:-?}" "$pid" ;;
  esac
}
# check_ports_free: the tunnel's local ports must be free before ssh starts;
# whatever already listens there would receive the requests and the secret.
check_ports_free() {
  local port desc pid
  command -v lsof > /dev/null 2>&1 ||
    log "warning: lsof is not installed, so this machine cannot prove that 127.0.0.1:$DEMO_PORT and :$OPS_PORT belong to this script's ssh; relying on the ports being free before ssh starts, on waiting until they accept a connection, and on ssh still running before each request that carries the edge secret"
  for port in "$DEMO_PORT" "$OPS_PORT"; do
    port_busy "$port" || continue
    desc="$(listener_desc "$port")"
    pid="$(listeners "$port")"
    pid="${pid%% *}"
    case "$desc" in
      *lab-smoke.sh*)
        die "127.0.0.1:$port is already in use by $desc; stop it (kill $pid) once no lab-smoke.sh run needs it, then retry. Nothing was sent." ;;
      *"this script"*)
        die "127.0.0.1:$port is already in use by $desc; stop it (kill $pid), then retry. Nothing was sent." ;;
      *)
        die "127.0.0.1:$port is already in use by $desc; this script will not send requests or the edge secret to a port its own tunnel does not hold. Free the port and retry. Nothing was sent." ;;
    esac
  done
}

start_tunnel() {
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    # shellcheck disable=SC2086 # SSH_KEEP is a list of options
    ssh -N $SSH_KEEP -L "127.0.0.1:$DEMO_PORT:$CLUSTER_IP:8090" -L "127.0.0.1:$OPS_PORT:$CLUSTER_IP:8080" -- "$LAB_SSH" \
      < /dev/null >> "$WORK/tunnel.log" 2>&1 &
  else
    # -tt: the remote kubectl gets SIGHUP when this ssh ends, so it does not linger.
    # shellcheck disable=SC2086
    ssh -tt $SSH_KEEP -L "127.0.0.1:$DEMO_PORT:127.0.0.1:$DEMO_PORT" -L "127.0.0.1:$OPS_PORT:127.0.0.1:$OPS_PORT" -- "$LAB_SSH" \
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
# tunnel_holds PORT: lsof shows this script's ssh listening on PORT. Without
# lsof that cannot be told: the port then counts as held once it accepts a
# connection (the no-bytes /dev/tcp probe of port_busy), so nothing is sent
# before ssh has bound it; the port check before ssh started and the liveness
# check before each secret-bearing request do the rest.
tunnel_holds() {
  if ! command -v lsof > /dev/null 2>&1; then
    port_busy "$1"
    return
  fi
  case " $(listeners "$1") " in *" $TUNNEL_PID "*) return 0 ;; esac
  return 1
}

# edge_ready: the edge secret may go out only through a tunnel lsof has shown
# to be this script's (TUNNEL_HELD) and whose ssh is still alive.
edge_ready() {
  [ "$TUNNEL_HELD" = 1 ] || die "internal error: the edge secret was about to be sent before the tunnel's ports were shown to be this script's; nothing was sent"
  tunnel_check
}
# demo_api METHOD PATH MAX_TIME CLIENT [CURL_ARGS...]: one request to the demo
# port. In full, enqueue and gate it carries the edge secret (-H @file) and
# X-Demo-Client (CLIENT, or READ_CLIENT when CLIENT is ""), as the public edge
# sends every request; in show and rules neither (manteion's shared client
# "local"). Requests to the operator port go through api and never carry them.
demo_api() {
  local method="$1" path="$2" max="$3" client="${4:-$READ_CLIENT}"
  shift 4
  if [ "$EDGE" = 1 ]; then
    edge_ready
    api "$method" "$DEMO$path" "$max" -H "@$WORK/edge.hdr" -H "X-Demo-Client: $client" "$@"
  else
    api "$method" "$DEMO$path" "$max" "$@"
  fi
}

# wait_reachable demo|ops PATH: wait until this script's ssh holds both local
# ports, then GET PATH on that port until manteion answers at all (any HTTP
# status), all within SMOKE_CONNECT_TIMEOUT_S. An answer counts only if the ssh
# is alive before and after it. A demo-port GET goes through demo_api, so in
# full, enqueue and gate it is the first request to carry the edge secret, and
# only after the ports were shown to be this script's. Leaves that answer in
# CODE and $WORK/resp. GETs only: a POST is never retried here (gate repeats a
# POST only after a 429, an answer that queued nothing).
wait_reachable() {
  local port="$1" path="$2" deadline=$((SECONDS + SMOKE_CONNECT_TIMEOUT_S)) held=0
  while :; do
    tunnel_check
    if [ "$held" = 0 ] && tunnel_holds "$DEMO_PORT" && tunnel_holds "$OPS_PORT"; then
      held=1
      TUNNEL_HELD=1
    fi
    if [ "$held" = 1 ]; then
      if [ "$port" = demo ]; then demo_api GET "$path" 10 ""; else api GET "$OPS$path" 10; fi
      tunnel_check
      [ "$CODE" = 000 ] || return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
    nap 1
  done
  if [ "$held" = 0 ]; then
    die "after ${SMOKE_CONNECT_TIMEOUT_S}s this script's ssh (pid $TUNNEL_PID) does not hold 127.0.0.1:$DEMO_PORT and :$OPS_PORT ($DEMO_PORT: $(listener_desc "$DEMO_PORT"); $OPS_PORT: $(listener_desc "$OPS_PORT")); nothing was sent"
  fi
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
  ssh $SSH_ONCE -- "$LAB_SSH" \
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
  check_ports_free
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    # shellcheck disable=SC2086
    run_bg "$WORK/cip" "$WORK/cip.err" ssh $SSH_ONCE -- "$LAB_SSH" \
      kubectl -n "$NS" get svc "$SVC" --request-timeout=20s -o "'jsonpath={.spec.clusterIP}'" ||
      die "could not read the cluster IP of $NS/svc/$SVC over ssh: $(snippet "$WORK/cip.err")"
    CLUSTER_IP="$(tr -d ' \r\n' < "$WORK/cip")"
    printf '%s\n' "$CLUSTER_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' ||
      die "the cluster IP of $NS/svc/$SVC is not an IPv4 address: '$(printf '%s' "$CLUSTER_IP" | cut -c1-80)'; retry with SMOKE_TUNNEL=port-forward"
  fi
  if [ "$EDGE" = 1 ]; then read_edge_secret; fi
  if [ "$SMOKE_TUNNEL" = clusterip ]; then
    log "opening tunnel 127.0.0.1:$DEMO_PORT and :$OPS_PORT -> $NS/svc/$SVC at $CLUSTER_IP:8090 and :8080 through \$LAB_SSH"
  else
    log "opening tunnel 127.0.0.1:$DEMO_PORT and :$OPS_PORT -> kubectl port-forward $NS/svc/$SVC 8090 and 8080 through \$LAB_SSH"
  fi
  start_tunnel
}

# --- enqueue ----------------------------------------------------------------
# post_run CLIENT [BODY_FILE]: one POST /api/v1/demo/runs as CLIENT with the
# edge secret, with no body or with the JSON in BODY_FILE (made here with jq,
# never from a server's text). Sets CODE, and for a 201 POSTED_ID (the run id,
# else ""), POSTED_STATUS and POSTED_POS (the position if it is a whole number
# >= 0, else ""); records every 201.
POSTED_ID=""
POSTED_STATUS=""
POSTED_POS=""
post_run() {
  local client="$1" body="${2:-}"
  POSTED_ID=""
  POSTED_STATUS=""
  POSTED_POS=""
  # demo_api attaches the secret only through a tunnel shown to be this
  # script's and whose ssh is still alive.
  POSTING="$client"
  if [ -n "$body" ]; then
    demo_api POST /api/v1/demo/runs 30 "$client" -H 'Content-Type: application/json' --data-binary "@$body"
  else
    demo_api POST /api/v1/demo/runs 30 "$client" -H 'Content-Length: 0'
  fi
  POSTING=""
  if [ "$CODE" = 000 ]; then
    UNSURE="${UNSURE:+$UNSURE }$client"
    return 0
  fi
  [ "$CODE" = 201 ] || return 0
  POSTED_ID="$(jq -r 'if type == "object" and (.run_id | type) == "string" then .run_id else "" end' "$WORK/resp" 2> /dev/null || true)"
  POSTED_STATUS="$(jq -r 'if type == "object" then (.status | tojson) else "" end' "$WORK/resp" 2> /dev/null || true)"
  POSTED_POS="$(jq -r 'if type == "object" and (.position | type) == "number" and .position >= 0
    and .position == (.position | floor) then (.position | tostring) else "" end' "$WORK/resp" 2> /dev/null || true)"
  if valid_id "$POSTED_ID"; then
    ENQUEUED="${ENQUEUED:+$ENQUEUED }$client=$POSTED_ID"
    case "$MODE" in full | gate) echo "run_id=$POSTED_ID client=$client" ;; esac
  else
    ENQUEUED="${ENQUEUED:+$ENQUEUED }$client=(unreadable-id)"
    POSTED_ID=""
  fi
}
# wrong_secret_header: $WORK/wrong.hdr, an X-Demo-Edge-Secret header with 64
# hex characters made here from /dev/urandom, for step 2's refused POST. It is
# compared with the real header file (by cmp, which prints nothing) and made
# again in the 2^-256 case that it matches; nothing new is read from the box.
wrong_secret_header() {
  local w
  while :; do
    w="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
    [ "${#w}" -eq 64 ] || die "could not make a wrong secret for step 2 from /dev/urandom"
    (umask 077 && printf 'X-Demo-Edge-Secret: %s\n' "$w" > "$WORK/wrong.hdr")
    cmp -s "$WORK/wrong.hdr" "$WORK/edge.hdr" || return 0
  done
}
# check_201 PREFIX CLIENT: the last post_run's 201 body is
# {"run_id": str, "status": "queued", "position": int}; dies otherwise.
check_201() {
  local p="$1" client="$2"
  [ -n "$POSTED_ID" ] || die "${p}POST /api/v1/demo/runs as $client answered 201 without a usable run_id: $(snippet "$WORK/resp")"
  [ "$POSTED_STATUS" = '"queued"' ] ||
    die "${p}POST /api/v1/demo/runs as $client answered 201 with status ${POSTED_STATUS:-missing}; expected \"queued\""
  [ -n "$POSTED_POS" ] ||
    die "${p}POST /api/v1/demo/runs as $client answered 201 with position $(jq -c '.position' "$WORK/resp" 2> /dev/null || echo '?'); expected a whole number"
  return 0
}
# check_retry_after WHAT: the last answer (a 429) carries Retry-After with a
# positive whole number of seconds; dies otherwise.
check_retry_after() {
  local r
  r="$(retry_after)"
  case "$r" in
    '' | 0* | *[!0-9]*)
      die "$1 answered HTTP $CODE $(err_code) with Retry-After '${r:-absent}'; a 429 must carry a positive whole number of seconds" ;;
  esac
}

# --- operator rules -----------------------------------------------------------
# read_rules: sets RULES_N, RULES_NAMES and $WORK/demo-rules.json, or returns 1
# with RULES_ERR set. manteion's handler returns every rule as one JSON array
# (RuleRepo.List has no limit or paging), so one GET sees them all. Anything
# but an array of objects with a string name and a boolean enabled is an
# error, never "no rules"; the message says what came back by type only.
RULES_NAMES=""
RULES_ERR=""
read_rules() {
  local t bad
  api GET "$OPS/api/v1/rules" 30
  if [ "$CODE" = 000 ]; then
    RULES_ERR="the operator API's GET /api/v1/rules got $(answer)"
    return 1
  elif [ "$CODE" != 200 ]; then
    RULES_ERR="the operator API's GET /api/v1/rules answered HTTP $CODE $(err_code)"
    return 1
  fi
  t="$(jq -rs 'if length == 1 then (.[0] | type) else "\(length) JSON values" end' "$WORK/resp" 2> /dev/null || true)"
  case "$t" in
    array) ;;
    '') RULES_ERR="the operator API's GET /api/v1/rules returned a body that is not JSON, not an array of rules"; return 1 ;;
    *" JSON values") RULES_ERR="the operator API's GET /api/v1/rules returned $t, not one array of rules"; return 1 ;;
    *) RULES_ERR="the operator API's GET /api/v1/rules returned a JSON $t, not an array of rules"; return 1 ;;
  esac
  bad="$(jq '[.[] | select(type != "object" or (.name | type) != "string" or (.enabled | type) != "boolean")] | length' "$WORK/resp")"
  if [ "$bad" != 0 ]; then
    RULES_ERR="the operator API's GET /api/v1/rules returned an array in which $bad of $(jq length "$WORK/resp") entries are not rules with a string name and a boolean enabled"
    return 1
  fi
  jq '[.[] | select((.name | startswith("demo-run-")) and .enabled == true)]' "$WORK/resp" > "$WORK/demo-rules.json"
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

# start_stream RUN_ID: follow the run's events in the background; in full and
# gate the stream carries the edge secret and client id like every demo
# request.
start_stream() {
  local id="$1"
  : > "$WORK/events.raw"
  : > "$WORK/stream.code"
  : > "$WORK/stream.err"
  if [ "$EDGE" = 1 ]; then
    edge_ready
    set -- -H "@$WORK/edge.hdr" -H "X-Demo-Client: $READ_CLIENT"
  else
    set --
  fi
  # -q first and --noproxy '*': see the note above api.
  curl -q --noproxy '*' -sS -N --connect-timeout 5 --max-time "$STREAM_MAX" -H 'Accept: text/event-stream' "$@" \
    -o "$WORK/events.raw" -w '%{http_code} %{content_type}' "$DEMO/api/v1/demo/runs/$id/events" \
    < /dev/null > "$WORK/stream.code" 2> "$WORK/stream.err" &
  STREAM_PID=$!
}
parse_frames() {
  jq -nR "$SSE_JQ" "$WORK/events.raw" > "$WORK/frames.json" 2> /dev/null || echo '[]' > "$WORK/frames.json"
}
frame_count() { jq length "$WORK/frames.json" 2> /dev/null || echo 0; }
has_end() { jq -e 'any(.[]; .event == "end")' "$WORK/frames.json" > /dev/null 2>&1; }
show_progress() { jq -r --argjson from "$1" "$PROGRESS_JQ" "$WORK/frames.json" >&2 2> /dev/null || true; }

# follow_stream RUN_ID PREFIX: wait for the stream started by start_stream to
# close (or for 5 s after its end event), logging its events. Returns 0 when it
# was a 200 that carried an end event, whose Run it leaves in $WORK/end.json;
# otherwise sets STREAM_FAIL (prefixed with PREFIX, such as "10. ") and
# returns 1. A dead tunnel still ends the script. Leaves the events in
# $WORK/frames.json.
STREAM_FAIL=""
follow_stream() {
  local id="$1" p="$2" seen=0 n end_at="" rc=0 code="" ctype="" why last
  STREAM_FAIL=""
  log "${p}following the event stream of run $id (at most ${STREAM_MAX}s)"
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
    STREAM_FAIL="${p}GET /api/v1/demo/runs/$id/events answered $(answer); expected 200 text/event-stream"
    return 1
  fi
  case "$ctype" in text/event-stream*) ;; *) log "warning: the event stream's Content-Type is '${ctype:-none}', not text/event-stream" ;; esac
  if ! has_end; then
    tunnel_check # a dead tunnel is the cause to report, not the stream it cut
    case "$rc" in
      0) why="the server closed it" ;;
      28)
        if [ "$STREAM_MAX" = "$SMOKE_STREAM_MAX_S" ]; then
          why="no end event within SMOKE_STREAM_MAX_S=${SMOKE_STREAM_MAX_S}s"
        else
          why="no end event within ${STREAM_MAX}s (SMOKE_STREAM_MAX_S=${SMOKE_STREAM_MAX_S}, extended for its queue position)"
        fi ;;
      *) why="curl exit $rc: $(snippet "$WORK/stream.err")" ;;
    esac
    last="$(jq -r 'if length == 0 then "none"
      else last | "\(.event)" + (if (.data | type) != "object" then ""
                                 elif .event == "phase" then " \(.data.phase) \(.data.status)"
                                 elif .data.phase != null then " in phase \(.data.phase)"
                                 else "" end) end' "$WORK/frames.json" 2> /dev/null || echo unknown)"
    STREAM_FAIL="${p}the event stream of run $id ended before its end event ($why) after $n events; the last: $last"
    return 1
  fi
  jq '[.[] | select(.event == "end")] | last | .data' "$WORK/frames.json" > "$WORK/end.json"
  log "${p}end event received after $n events"
}

# --- the scenario catalog -------------------------------------------------------
# CATALOG_JQ (jq -s, with $min): what is wrong with a GET /api/v1/demo/scenarios
# body, as an array of messages (empty when it is usable): one JSON object
# whose "scenarios" array has at least $min entries; ids unique, letters,
# digits, '_' and '-' (at most 128, not starting with '-'); exactly one
# default; and each scenario's phases baseline (no fault), memory and cpu
# (fault memory and cpu, each on a service name, with an intensity). Only the
# phase names and fault kinds are fixed here; ids, targets and intensities come
# from the catalog. jq's test() lets a value with a trailing newline through
# ($ also matches before one), so read_catalog checks every id and target
# again, exactly, with valid_id.
# shellcheck disable=SC2016
CATALOG_JQ='
def okid: type == "string" and test("^[A-Za-z0-9_][A-Za-z0-9_-]{0,127}$");
def oktarget: type == "string" and test("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$");
def names: [.phases[]? | if type == "object" then .name else null end];
if length != 1 then ["is \(length) JSON values, not one object"]
else .[0]
  | if type != "object" or (.scenarios | type) != "array" then ["is not an object with a scenarios array"]
    else .scenarios as $s
    | [ (if ($s | length) < $min then "lists \($s | length) scenario(s); expected at least \($min)" else empty end),
        ($s | to_entries[] | .key as $i | .value
         | if type != "object" then "has entry \($i) that is not an object"
           elif (.id | okid | not) then "has entry \($i) with id \(.id | tojson | .[:80]); expected letters, digits, _ and -"
           else . as $e
           | (if (.default | type) != "boolean"
              then "has scenario \($e.id) with default \(.default | tojson | .[:40]); expected true or false" else empty end),
             (if (.phases | type) != "array" or names != ["baseline", "memory", "cpu"]
              then "has scenario \($e.id) with phases \(.phases | tojson | .[:160]); expected baseline, memory, cpu"
              elif .phases[0].fault != null
              then "has scenario \($e.id) whose phase baseline has fault \(.phases[0].fault | tojson | .[:40]); expected null"
              else (.phases[1:][]
                    | select(.fault != .name or (.target | oktarget | not) or (.intensity | type) != "string" or (.intensity | length) == 0)
                    | "has scenario \($e.id) whose phase \(.name) has fault \(.fault | tojson | .[:40]), target \(.target | tojson | .[:80]), intensity \(.intensity | tojson | .[:40]); expected fault \(.name) on a service name, with an intensity")
              end)
           end),
        ([$s[] | select(type == "object") | .id] | if length != (unique | length) then "lists an id more than once" else empty end),
        ([$s[] | select(type == "object" and .default == true)] | length
         | if . != 1 then "has \(.) default scenarios; expected exactly one" else empty end) ]
    end
end'

# read_catalog PREFIX MIN: GET /api/v1/demo/scenarios (a read through
# demo_api, so in full and gate it carries the edge secret and the client id)
# into $WORK/catalog.json; dies unless CATALOG_JQ finds nothing wrong and every
# id and every target (a string on any phase) passes valid_id. Sets
# DEFAULT_ID, OTHER_ID (the first scenario that is not the default, or "")
# and CATALOG_IDS (every id in the catalog's order, space-separated).
DEFAULT_ID=""
OTHER_ID=""
CATALOG_IDS=""
read_catalog() {
  local p="$1" min="$2" probs w v
  demo_api GET /api/v1/demo/scenarios 20 ""
  [ "$CODE" = 200 ] || die "${p}GET /api/v1/demo/scenarios answered $(answer); expected 200"
  probs="$(jq -rs --argjson min "$min" "$CATALOG_JQ"' | .[:5] | join("; ")' "$WORK/resp" 2> /dev/null)" ||
    die "${p}GET /api/v1/demo/scenarios returned a body that is not JSON"
  [ -z "$probs" ] || die "${p}the scenario catalog from GET /api/v1/demo/scenarios $probs"
  cp "$WORK/resp" "$WORK/catalog.json"
  # Each value comes as one line of JSON, so a newline or any other escaped
  # character shows as a backslash, which valid_id refuses.
  jq -r '.scenarios[] | .id, (.phases[] | .target | select(type == "string")) | tojson' \
    "$WORK/catalog.json" > "$WORK/catalog.words"
  while IFS= read -r w; do
    v="${w#\"}"
    v="${v%\"}"
    valid_id "$v" ||
      die "${p}the scenario catalog from GET /api/v1/demo/scenarios has the id or target $(printf '%s' "$w" | cut -c1-80); expected letters, digits, _ and - (at most 128, not starting with -)"
  done < "$WORK/catalog.words"
  DEFAULT_ID="$(jq -r '.scenarios[] | select(.default == true) | .id' "$WORK/catalog.json")"
  OTHER_ID="$(jq -r '[.scenarios[] | select(.default != true) | .id] | .[0] // ""' "$WORK/catalog.json")"
  CATALOG_IDS="$(jq -r '[.scenarios[].id] | join(" ")' "$WORK/catalog.json")"
}

# check_run_scenario PREFIX CLIENT RUN_ID WANT WHY: GET /api/v1/demo/runs/RUN_ID
# is 200 and the run's scenario is WANT; dies otherwise (WHY says where WANT
# comes from).
check_run_scenario() {
  local p="$1" client="$2" id="$3" want="$4" why="$5" got
  demo_api GET "/api/v1/demo/runs/$id" 20 ""
  [ "$CODE" = 200 ] || die "${p}GET /api/v1/demo/runs/$id ($client's run) answered $(answer); expected 200"
  got="$(jq -r 'if type == "object" and has("scenario")
    then (.scenario | if type == "string" then . else tojson end | .[:120]) else "(no scenario field)" end' "$WORK/resp" 2> /dev/null || echo '?')"
  [ "$got" = "$want" ] || die "${p}$client's run $id reads back as scenario '$got'; expected $want ($why)"
  log "${p}$client's run $id reads back as scenario $want"
}

# --- a phase's measure, for messages ---------------------------------------------
# JQ_RISE defines rise: a fault phase's measure as "+6.8 MiB over 70.7 MiB" or
# "+0.162 cores over 0.021", or "-" without one.
# shellcheck disable=SC2016
JQ_RISE='
def signed: if . >= 0 then "+\(.)" else "\(.)" end;
def rise:
  if (.measure | type) != "object" then "-"
  elif (.measure.value | type) != "number" or (.measure.baseline | type) != "number"
  then "\(.measure.metric // "?") \(.measure.value | tojson) over \(.measure.baseline | tojson)"
  elif .measure.metric == "target_memory_bytes"
  then "\((.measure.value - .measure.baseline) / 1048576 * 10 | round / 10 | signed) MiB over \(.measure.baseline / 1048576 * 10 | round / 10) MiB"
  elif .measure.metric == "target_cpu_cores"
  then "\((.measure.value - .measure.baseline) * 1000 | round / 1000 | signed) cores over \(.measure.baseline * 1000 | round / 1000)"
  else "\(.measure.metric | tojson) \(.measure.value) over \(.measure.baseline)" end;
'

# --- full: the run's result (step 11) ------------------------------------------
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
def phs: if (.phases | type) == "array" then [.phases[] | if type == "object" then . else {} end] else [] end;
. as $r
| ([$cat[0].scenarios[] | select(.id == $sc)] | .[0] // {phases: []}) as $e
| [$frames[0][] | select(.event == "sample" and (.data | type) == "object" and .data.run_id == $id)] as $s
| ([$s[] | select(.data.rps != null)] | length) as $rps
| ([$s[] | select(.data.target_cpu_cores != null or .data.target_memory_bytes != null)] | length) as $tgt
| (try ([(.ended_at | ts) - (.started_at | ts)] | .[0]) catch null) as $d
| {duration_s: (if $d == null then null else ($d * 10 | round) / 10 end),
   samples: ($s | length), samples_with_rps: $rps, samples_with_target: $tgt,
   warnings: [],
   failures: (
     if type != "object" then ["11. the end event of run \($id) does not carry a Run"]
     else [
       (if .run_id != $id then "11. the end event names run \(.run_id), not \($id)" else empty end),
       (if .status != "completed"
        then "11. run \($id) ended \(.status)" + (if .reason != null then " (reason \(.reason))" else "" end) + ", not completed"
        elif .reason != null then "11. run \($id) completed with reason \(.reason | tojson); expected null"
        else empty end),
       (if .position != null then "11. run \($id) ended with position \(.position | tojson); expected null" else empty end),
       (if .scenario != $sc
        then "11. run \($id) ran scenario \(.scenario | tojson); expected the default, \($sc) (its POST had no body)"
        else empty end),
       (if (phs | map(.name)) != ["baseline", "memory", "cpu"]
        then "11. run \($id) has phases \(phs | map(.name | tojson) | join(", ") | if . == "" then "none" else . end); expected baseline, memory, cpu in that order"
        else empty end),
       (phs[] | select(.status != "completed") | "11. phase \(.name) is \(.status | tojson); expected completed"),
       (phs[] | select(.duration_s != 40) | "11. phase \(.name) has duration_s \(.duration_s | tojson); expected 40"),
       (phs[] | select((req | type) != "number" or req <= 0)
        | "11. phase \(.name): result.requests is \(req // "missing"); expected more than 0"),
       (if (phs | map(.name)) == ["baseline", "memory", "cpu"] then
          (phs[0] | select(.fault != null) | "11. phase baseline has fault \(.fault | tojson); expected null"),
          (phs[1:][] | . as $p | ([$e.phases[] | select(.name == $p.name)] | .[0] // {}) as $c
           | select($p.fault != $p.name or $p.target != $c.target or $p.intensity != $c.intensity)
           | "11. phase \($p.name) has fault \($p.fault | tojson) on \($p.target | tojson) at intensity \($p.intensity | tojson); the catalog says \($p.name | tojson) on \($c.target | tojson) at \($c.intensity | tojson)"),
          (phs[1:][] | select(has("fault_observed") | not) | "11. phase \(.name) has no fault_observed; expected true"),
          (phs[1:][] | select(has("fault_observed") and .fault_observed != true)
           | "11. phase \(.name): fault_observed is \(.fault_observed | tojson); expected true"
             + (if .fault_observed == false
                then " (false: the rise of \(.target // "its target") over the baseline phase stayed under the threshold)"
                elif .fault_observed == null
                then " (null: manteion could not measure \(.target // "its target") in this phase or in the baseline phase)"
                else "" end))
        else empty end),
       (if $d == null then "11. run \($id) has no usable started_at and ended_at (\(.started_at), \(.ended_at))"
        elif $d <= 0 then "11. run \($id) ended_at \(.ended_at) is not later than started_at \(.started_at)"
        elif $d > $max then "11. run \($id) took \(($d * 10 | round) / 10) s from started_at to ended_at, more than SMOKE_MAX_RUN_S=\($max)"
        else empty end),
       (if $rps < $min
        then "11. the stream carried \($rps) sample events with a non-null rps (of \($s | length) samples); expected at least \($min)"
        else empty end)
     ] end)}'

print_table() {
  {
    printf '%-9s %-10s %9s %11s %9s %9s %9s %-8s %s\n' phase status requests http_errors p50_ms p95_ms p99_ms observed measure
    jq -r "$JQ_RISE"' if type == "object" and (.phases | type) == "array" then .phases[] else empty end
      | (if type == "object" then . else {} end)
      | (if (.result | type) == "object" then .result else {} end) as $x
      | [(.name // "?"), (.status // "?"), ($x.requests // "-"), ($x.http_errors // "-"), ($x.p50_ms // "-"),
         ($x.p95_ms // "-"), ($x.p99_ms // "-"),
         (if .fault == null then "-" elif has("fault_observed") then .fault_observed else "missing" end),
         rise] | map(tostring) | @tsv' "$WORK/end.json" 2> /dev/null |
      while IFS="$(printf '\t')" read -r n s rq he p50 p95 p99 ob me; do
        printf '%-9s %-10s %9s %11s %9s %9s %9s %-8s %s\n' "$n" "$s" "$rq" "$he" "$p50" "$p95" "$p99" "$ob" "$me"
      done
  } || true
}

fail() {
  printf '%s\n' "$*" >> "$WORK/failures"
  log "FAIL $*"
}
warn() {
  printf '%s\n' "$*" >> "$WORK/warnings"
  log "warning: $*"
}

write_summary() {
  local verdict=fail
  case "$1" in 0) verdict=pass ;; 129 | 130 | 143) verdict=interrupted ;; esac
  [ -s "$WORK/end.json" ] || echo null > "$WORK/end.json"
  [ -s "$WORK/check.json" ] || echo '{}' > "$WORK/check.json"
  touch "$WORK/failures" "$WORK/warnings" "$WORK/others.jsonl"
  jq -n --arg verdict "$verdict" --arg enq "$ENQUEUED" --arg rules "$RULES_N" \
    --rawfile failures "$WORK/failures" --rawfile warnings "$WORK/warnings" --slurpfile end "$WORK/end.json" \
    --slurpfile check "$WORK/check.json" --slurpfile others "$WORK/others.jsonl" '
    {verdict: $verdict,
     failures: ($failures | split("\n") | map(select(length > 0))),
     warnings: ($warnings | split("\n") | map(select(length > 0))),
     runs: ($enq | split(" ") | map(select(length > 0) | capture("^(?<client>[^=]+)=(?<run_id>.*)$"))),
     run: $end[0],
     duration_s: $check[0].duration_s,
     samples: {total: $check[0].samples, with_rps: $check[0].samples_with_rps,
               with_target: $check[0].samples_with_target},
     other_runs: $others,
     enabled_demo_rules: (if $rules == "" then null else ($rules | tonumber) end)}' > "$OUT"
  log "summary written to $OUT"
}

# --- modes ------------------------------------------------------------------------
# fill_one CLIENT BODY_FILE WANT WHY: step 9's POST as CLIENT with BODY_FILE is
# 201 and the run reads back as scenario WANT.
fill_one() {
  local client="$1" body="$2" want="$3" why="$4"
  post_run "$client" "$body"
  case "$CODE" in
    201) check_201 "9. " "$client" ;;
    *) die "9. POST /api/v1/demo/runs as $client with body $(jq -c . "$body" 2> /dev/null) answered $(answer); expected 201" ;;
  esac
  log "9. $client: 201, run $POSTED_ID, status queued, position $POSTED_POS"
  check_run_scenario "9. " "$client" "$POSTED_ID" "$want" "$why"
}

do_full() {
  local a st q line last_line="" deadline r client id u
  : > "$WORK/failures"
  : > "$WORK/warnings"

  # 1. health
  wait_reachable demo /api/v1/demo/health
  line="$(jq -r 'if type == "object" then "ok=\(.ok) accepting=\(.accepting)"
    + ([(.checks // {}) | to_entries[] | select(.value != true) | .key] as $f
       | if ($f | length) > 0 then ", failing checks: " + ($f | join(", ")) else "" end)
    else empty end' "$WORK/resp" 2> /dev/null || true)"
  if [ "$CODE" != 200 ]; then
    [ -z "$line" ] || die "1. GET /api/v1/demo/health answered HTTP $CODE ($line); expected 200"
    die "1. GET /api/v1/demo/health answered $(answer); expected 200"
  fi
  log "1. health 200 ($line)"

  # 2. the client rule: a read without the edge secret still works (as the
  # shared client local, whatever X-Demo-Client says), and a POST with a wrong
  # secret is refused. These two requests leave the real secret out on purpose.
  tunnel_check
  api GET "$DEMO/api/v1/demo/state" 10 -H "X-Demo-Client: smoke-no-secret"
  [ "$CODE" = 200 ] ||
    die "2. GET /api/v1/demo/state without the edge secret (as client smoke-no-secret) answered $(answer); expected 200: reads must not need the secret"
  wrong_secret_header
  tunnel_check
  POSTING=smoke-wrong-secret
  api POST "$DEMO/api/v1/demo/runs" 30 -H "@$WORK/wrong.hdr" -H "X-Demo-Client: smoke-wrong-secret" -H 'Content-Length: 0'
  POSTING=""
  case "$CODE:$(err_code)" in
    403:forbidden) ;;
    201:*)
      id="$(jq -r 'if type == "object" and (.run_id | type) == "string" then .run_id else "" end' "$WORK/resp" 2> /dev/null || true)"
      valid_id "$id" || id="(unreadable-id)"
      ENQUEUED="${ENQUEUED:+$ENQUEUED }smoke-wrong-secret=$id"
      die "2. a POST /api/v1/demo/runs with a wrong edge secret was accepted (201, run $id); expected 403 forbidden" ;;
    000:*)
      UNSURE="${UNSURE:+$UNSURE }smoke-wrong-secret"
      die "2. a POST /api/v1/demo/runs with a wrong edge secret got $(answer); expected 403 forbidden" ;;
    *) die "2. a POST /api/v1/demo/runs with a wrong edge secret answered $(answer); expected 403 forbidden" ;;
  esac
  log "2. without the secret: GET /api/v1/demo/state 200, POST with a wrong secret 403 forbidden"

  # 3. the operator API is not on the demo port
  demo_api GET /api/v1/rules 10 ""
  case "$CODE" in
    404)
      jq -e '. == {"error": "not_found"}' "$WORK/resp" > /dev/null 2>&1 ||
        die "3. GET /api/v1/rules on the demo port answered 404 with body '$(snippet "$WORK/resp" | cut -c1-120)'; expected {\"error\":\"not_found\"}" ;;
    2??) die "3. GET /api/v1/rules on the demo port answered HTTP $CODE; expected 404 (the operator API must not be reachable on port 8090)" ;;
    *) die "3. GET /api/v1/rules on the demo port answered $(answer); expected 404" ;;
  esac
  log "3. GET /api/v1/rules on the demo port: 404 not_found"

  # 4. the operator API still works on its own port
  api GET "$OPS/readyz" 10
  [ "$CODE" = 200 ] || die "4. the operator API's GET /readyz (port 8080) answered $(answer); expected 200"
  log "4. operator /readyz: 200"

  # 5. the scenario catalog
  read_catalog "5. " 4
  log "5. GET /api/v1/demo/scenarios: $(jq -r '[.scenarios[] | .id + (if .default then " (default)" else "" end)] | join(", ")' "$WORK/catalog.json")"

  # 6. a made-up scenario id is refused (and, being refused, queues nothing)
  while :; do
    u="smoke-no-such-scenario-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    case " $CATALOG_IDS " in *" $u "*) ;; *) break ;; esac
  done
  jq -cn --arg s "$u" '{scenario: $s}' > "$WORK/body-unknown.json"
  post_run smoke-bad-scenario "$WORK/body-unknown.json"
  case "$CODE:$(err_code)" in
    400:bad_request) ;;
    201:*) die "6. a POST naming the made-up scenario $u was accepted (201, run ${POSTED_ID:-?}); expected 400 bad_request" ;;
    *) die "6. a POST naming the made-up scenario $u answered $(answer); expected 400 bad_request" ;;
  esac
  log "6. a POST naming the made-up scenario $u: 400 bad_request"

  # 7. first enqueue, with no body: the default scenario
  post_run smoke-a
  case "$CODE" in
    201) check_201 "7. " smoke-a ;;
    429)
      r=""
      [ "$(err_code)" = rate_limited ] && r="; each client may enqueue once per 5 minutes, so wait before running full again"
      [ "$(err_code)" = queue_full ] && r="; the queue was full before the smoke started (see GET /api/v1/demo/state)"
      die "7. POST /api/v1/demo/runs as smoke-a answered $(answer); expected 201$r" ;;
    403) die "7. POST /api/v1/demo/runs as smoke-a answered $(answer); expected 201: manteion refused the edge secret from Secret $NS/$EDGE_SECRET_NAME" ;;
    *) die "7. POST /api/v1/demo/runs as smoke-a answered $(answer); expected 201" ;;
  esac
  a="$POSTED_ID"
  [ "$POSTED_POS" = 0 ] ||
    die "7. the queue was not empty when the smoke started: smoke-a's run $a is at position $POSTED_POS, not 0. Wait until GET /api/v1/demo/state shows an empty queue (runs end within a few minutes) and smoke-a's five-minute enqueue limit has passed, then run full again"
  log "7. smoke-a: 201, run $a, status queued, position 0"
  start_stream "$a"
  check_run_scenario "7. " smoke-a "$a" "$DEFAULT_ID" "the default: its POST had no body"

  # 8. a second enqueue by the same client
  post_run smoke-a
  case "$CODE:$(err_code)" in
    429:client_has_run | 429:rate_limited)
      check_retry_after "8. the second POST as smoke-a"
      log "8. smoke-a again: $(answer)" ;;
    201:*) die "8. a second POST as smoke-a was accepted (201, run ${POSTED_ID:-?}); expected 429 client_has_run or rate_limited" ;;
    *) die "8. a second POST as smoke-a answered $(answer); expected 429 client_has_run or rate_limited" ;;
  esac

  # 9. fill the queue (smoke-b names a scenario, smoke-c sends {}), then one more
  if [ "$SMOKE_FILL_QUEUE" = 1 ]; then
    jq -cn --arg s "$OTHER_ID" '{scenario: $s}' > "$WORK/body-other.json"
    printf '{}' > "$WORK/body-empty.json"
    fill_one smoke-b "$WORK/body-other.json" "$OTHER_ID" "the scenario its POST named"
    fill_one smoke-c "$WORK/body-empty.json" "$DEFAULT_ID" "the default: its POST's body was {}"
    post_run smoke-d
    case "$CODE:$(err_code)" in
      429:queue_full)
        check_retry_after "9. the fourth POST (smoke-d)"
        log "9. smoke-d: $(answer)" ;;
      201:*) die "9. a fourth POST (smoke-d) was accepted with three runs queued (201, run ${POSTED_ID:-?}); expected 429 queue_full" ;;
      *) die "9. a fourth POST (smoke-d) answered $(answer); expected 429 queue_full" ;;
    esac
  else
    log "9. skipped (SMOKE_FILL_QUEUE=0): the queue limits and a POST naming a scenario are not checked"
  fi

  # 10. smoke-a's events to the end
  follow_stream "$a" "10. " || die "$STREAM_FAIL"

  # 11. the run's result
  if jq --arg id "$a" --arg sc "$DEFAULT_ID" --argjson max "$SMOKE_MAX_RUN_S" --argjson min "$MIN_SAMPLES" \
    --slurpfile frames "$WORK/frames.json" --slurpfile cat "$WORK/catalog.json" \
    "$CHECK_JQ" "$WORK/end.json" > "$WORK/check.json" 2> "$WORK/check.err"; then
    jq -r '.failures[]' "$WORK/check.json" > "$WORK/check.failures"
    while IFS= read -r line; do fail "$line"; done < "$WORK/check.failures"
    jq -r '.warnings[]' "$WORK/check.json" > "$WORK/check.warnings"
    while IFS= read -r line; do warn "$line"; done < "$WORK/check.warnings"
    log "11. run $a: $(jq -r '"\(.status // "?"), scenario \(.scenario // "?")"' "$WORK/end.json" 2> /dev/null), $(jq -r '"\(.duration_s // "?") s from start to end, \(.samples) sample events, \(.samples_with_rps) with a non-null rps, \(.samples_with_target) with a target series"' "$WORK/check.json")"
  else
    echo '{}' > "$WORK/check.json"
    fail "11. could not evaluate the end event of run $a: $(snippet "$WORK/check.err")"
  fi
  print_table

  # 12. the run as GET /runs/{id} returns it
  demo_api GET "/api/v1/demo/runs/$a" 20 ""
  st="$(jq -r 'if type == "object" then (.status | tostring) else "" end' "$WORK/resp" 2> /dev/null || true)"
  r="$(jq -r '.status | tostring' "$WORK/end.json" 2> /dev/null || true)"
  if [ "$CODE" != 200 ]; then
    fail "12. GET /api/v1/demo/runs/$a answered $(answer); expected 200"
  elif [ "$st" != "$r" ]; then
    fail "12. GET /api/v1/demo/runs/$a says status '$st', the end event said '$r'"
  else
    log "12. GET /api/v1/demo/runs/$a: 200, $st"
  fi

  # 13. the queue drains: queue empty and nothing running, on two polls in a
  # row (one poll could fall between a run leaving the queue and its teardown).
  # A non-empty queue with running null (position 0 not picked up yet) is
  # valid and is not drained; running is never assumed set when the queue is
  # not empty.
  log "13. waiting up to ${SMOKE_QUEUE_TIMEOUT_S}s for the queue to drain"
  deadline=$((SECONDS + SMOKE_QUEUE_TIMEOUT_S))
  drained=0
  while :; do
    demo_api GET /api/v1/demo/state 10 ""
    q=""
    if [ "$CODE" = 200 ]; then
      q="$(jq -r 'if (.queue | type) != "array" then ""
        elif (.queue | length) == 0 and .running == null then "drained"
        else "busy" end' "$WORK/resp" 2> /dev/null || true)"
      line="$(jq -r '"queue: " + (if (.queue | length) == 0 then "empty"
        else [.queue[] | "\(.run_id) \(.status) at \(.position)"] | join(", ") end)
        + (if (.running | type) == "object" then "; running \(.running.run_id) phase \(.running.phase)"
           elif .running != null then "; running \(.running | tojson)"
           elif (.queue | length) > 0 then "; nothing running yet (position 0 not picked up)"
           else "; nothing running" end)' \
        "$WORK/resp" 2> /dev/null || true)"
      if [ -n "$line" ] && [ "$line" != "$last_line" ]; then log "13. $line"; last_line="$line"; fi
      [ -n "$q" ] || log "13. GET /api/v1/demo/state has no queue array"
    else
      log "13. GET /api/v1/demo/state: $(answer)"
    fi
    if [ "$q" = drained ]; then drained=$((drained + 1)); else drained=0; fi
    [ "$drained" -lt 2 ] || break
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "13. the queue had not drained (empty queue and nothing running on two polls in a row) after ${SMOKE_QUEUE_TIMEOUT_S}s (${last_line:-no readable state})"
      break
    fi
    nap "$SMOKE_POLL_S"
  done
  [ "$drained" -lt 2 ] || log "13. drained: empty queue and nothing running on two polls in a row"

  # 14. recent lists the run
  demo_api GET /api/v1/demo/runs/recent 20 ""
  if [ "$CODE" != 200 ]; then
    fail "14. GET /api/v1/demo/runs/recent answered $(answer); expected 200"
  elif jq -e --arg id "$a" '(.runs | type) == "array" and any(.runs[]; .run_id == $id)' "$WORK/resp" > /dev/null 2>&1; then
    log "14. GET /api/v1/demo/runs/recent lists run $a"
  else
    fail "14. GET /api/v1/demo/runs/recent does not list run $a: $(snippet "$WORK/resp")"
  fi

  # The other runs this smoke queued, for the record (not a check).
  : > "$WORK/others.jsonl"
  for r in $ENQUEUED; do
    client="${r%%=*}"
    id="${r#*=}"
    [ "$id" != "$a" ] && valid_id "$id" || continue
    demo_api GET "/api/v1/demo/runs/$id" 20 ""
    if [ "$CODE" = 200 ]; then
      jq -c --arg c "$client" '{client: $c, run_id, status, reason, scenario,
        fault_observed: ([.phases[]? | select(type == "object" and .fault != null) | {key: (.name | tostring), value: .fault_observed}] | from_entries)}' \
        "$WORK/resp" >> "$WORK/others.jsonl" 2> /dev/null || true
      log "$client's run $id: $(jq -r '"scenario \(.scenario // "?"), \(.status)" + (if .reason != null then " (\(.reason))" else "" end)
        + "; fault_observed " + ([.phases[]? | select(type == "object" and .fault != null) | "\(.name) \(.fault_observed)"] | join(", "))' "$WORK/resp" 2> /dev/null || echo '?')"
    else
      log "$client's run $id: GET answered $(answer)"
    fi
  done

  # 15. no demo rule left enabled
  if read_rules; then
    echo "enabled_demo_rules=$RULES_N"
    if [ "$RULES_N" = 0 ]; then
      log "15. no demo-run-* rule is enabled"
    else
      fail "15. $RULES_N demo-run-* rule(s) still enabled: $RULES_NAMES"
    fi
  else
    fail "15. $RULES_ERR"
  fi

  if [ -s "$WORK/failures" ]; then
    log "FAIL: $(wc -l < "$WORK/failures" | tr -d ' ') check(s) failed:"
    while IFS= read -r line; do log "  $line"; done < "$WORK/failures"
    exit 1
  fi
  log "PASS: run $a (the default scenario, $DEFAULT_ID) completed its three phases in $(jq -r '.duration_s' "$WORK/check.json") s with $(jq -r '.samples_with_rps' "$WORK/check.json") samples, fault_observed $(jq -r '[.phases[] | select(.fault != null) | "\(.name) \(.fault_observed)"] | join(", ")' "$WORK/end.json" 2> /dev/null || echo '?'); the catalog, the scenario choice and the queue limits held, the operator API stayed off the demo port and no demo rule is enabled$([ ! -s "$WORK/warnings" ] || printf ' (%s warning(s) above)' "$(wc -l < "$WORK/warnings" | tr -d ' ')")"
}

# --- gate ---------------------------------------------------------------------------
# PODS_REMOTE: the one remote command of gate's pod read. Fixed text: nothing
# from a server, the catalog or the command line reaches it. Read-only, and it
# reads Pods and pod metrics only, never a Secret. It prints, per pod, its
# name and UID and per container " NAME=RESTARTS=REASON=FINISHED_AT" (the last
# termination's reason and time; kubectl prints a missing field as nothing),
# then the line @@top and, best effort, kubectl top pod (nothing when the
# metrics are unavailable). It exits 3 when the pod list fails.
PODS_REMOTE="kubectl -n $NS get pods --request-timeout=20s -o 'jsonpath={range .items[*]}{.metadata.name}{\" \"}{.metadata.uid}{range .status.containerStatuses[*]}{\" \"}{.name}{\"=\"}{.restartCount}{\"=\"}{.lastState.terminated.reason}{\"=\"}{.lastState.terminated.finishedAt}{end}{\"\\n\"}{end}' || exit 3; echo @@top; kubectl -n $NS top pod --no-headers --request-timeout=20s 2> /dev/null; exit 0"

# LAB_JQ (jq -Rs): a pod read's text as {pods: [{name, uid, containers:
# [{name, restarts, reason, finished}]}], top: {POD: MEMORY}}, or {error}.
# shellcheck disable=SC2016
LAB_JQ='
def okname: test("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$");
[splits("\n") | sub("\r$"; "")] as $l
| ($l | index("@@top")) as $i
| if $i == null then {error: "it printed no @@top line"}
  else ($l[:$i] | map(select(length > 0) | split(" "))) as $pl
  | ([$pl[] | select(length < 2 or (.[0] | okname | not) or (.[1] | test("^[0-9a-f-]{8,64}$") | not)
       or any(.[2:][]; split("=") | length != 4 or (.[0] | length) == 0 or (.[1] | test("^[0-9]+$") | not)))]
     | length) as $bad
  | if ($pl | length) == 0 then {error: "it listed no pod"}
    elif $bad > 0 then {error: "\($bad) of its \($pl | length) pod lines are not NAME UID CONTAINER=RESTARTS=REASON=FINISHED_AT"}
    else {pods: [$pl[] | {name: .[0], uid: .[1],
                          containers: [.[2:][] | split("=")
                                       | {name: .[0], restarts: (.[1] | tonumber), reason: .[2], finished: .[3]}]}],
          top: ([$l[$i + 1:][] | [splits(" +")] | map(select(length > 0))
                 | select(length >= 3 and (.[0] | okname)) | {key: .[0], value: .[2]}] | from_entries)}
    end
  end'

# read_lab FILE: one pod read over ssh (one connection), parsed by LAB_JQ into
# FILE. Returns 1 with LAB_ERR set when ssh, kubectl or the parse fails.
LAB_ERR=""
read_lab() {
  local f="$1" e
  LAB_ERR=""
  # shellcheck disable=SC2086 # SSH_ONCE is a list of options
  if ! run_bg "$WORK/lab.raw" "$WORK/lab.err" ssh $SSH_ONCE -- "$LAB_SSH" "$PODS_REMOTE"; then
    LAB_ERR="could not read the pods of namespace $NS over ssh: $(snippet "$WORK/lab.err")"
    return 1
  fi
  if ! jq -Rs "$LAB_JQ" "$WORK/lab.raw" > "$f" 2> /dev/null; then
    LAB_ERR="the pod read over ssh printed text that could not be parsed"
    return 1
  fi
  e="$(jq -r '.error // empty' "$f" 2> /dev/null || echo unreadable)"
  if [ -n "$e" ]; then
    LAB_ERR="the pod read over ssh is not usable: $e"
    return 1
  fi
}

# COMPARE_JQ ($b, $a: the reads before and after a run): {restarts, oom_kills,
# notes}. A pod of $b whose name and UID are not both in $a is gone (replaced,
# recreated or removed): one restart. A container whose restart count rose
# adds the rise (a pod new in $a adds all its restarts). An OOM kill is a last
# termination reason OOMKilled that $b did not have for that pod and
# container with the same time.
# shellcheck disable=SC2016
COMPARE_JQ='
def key: .name + " " + .uid;
($b[0].pods | map({key: key, value: .}) | from_entries) as $B
| ($a[0].pods | map({key: key, value: .}) | from_entries) as $A
| [$b[0].pods[] | select($A[key] == null) | "pod \(.name) (UID \(.uid[0:8])...) is gone: replaced, recreated or removed"] as $gone
| [$a[0].pods[] | . as $p | $B[key] as $old
   | .containers[] | . as $c
   | (if $old == null then null else ([$old.containers[] | select(.name == $c.name)] | .[0]) end) as $oc
   | {pod: $p.name, new: ($old == null), container: $c.name, reason: $c.reason,
      rise: ($c.restarts - (if $oc == null then 0 else $oc.restarts end)),
      oom: ($c.reason == "OOMKilled" and ($oc == null or $oc.reason != "OOMKilled" or $oc.finished != $c.finished))}] as $cs
| {restarts: (($gone | length) + ([$cs[] | select(.rise > 0) | .rise] | add // 0)),
   oom_kills: ([$cs[] | select(.oom)] | length),
   notes: ($gone
     + [$cs[] | select(.rise > 0)
        | "container \(.container) of \(if .new then "new " else "" end)pod \(.pod) restarted \(.rise) time(s)"
          + (if .reason != "" then ", last reason \(.reason)" else "" end)]
     + [$cs[] | select(.oom) | "container \(.container) of pod \(.pod) was OOM-killed (a new last termination reason OOMKilled)"])}'

# TOPS_JQ ($t: the scenario's target services, space-separated): kubectl
# top's memory of each target's pods in a read, {SERVICE: "76Mi" | null}; a pod
# counts for SERVICE when its name starts with SERVICE-.
# shellcheck disable=SC2016
TOPS_JQ='.top as $top
| [($t | split(" ") | map(select(length > 0)))[] as $s
   | {key: $s, value: ([$top | to_entries[] | select(.key | startswith($s + "-")) | .value]
                       | if length == 0 then null else join("+") end)}] | from_entries'

# JQ_MIB defines mib: a TOPS_JQ figure ("76Mi", or a service's pods joined by
# "+") as MiB, its largest pod's, or null when kubectl top gave none that can
# be read; and mitext, MiB back as text ("76Mi").
# shellcheck disable=SC2016
JQ_MIB='
def mib1: (capture("^(?<n>[0-9]+)(?<u>Ki|Mi|Gi)?$")
           | (.n | tonumber)
             * (if .u == "Ki" then 1 / 1024 elif .u == "Mi" then 1 elif .u == "Gi" then 1024 else 1 / 1048576 end))
          // null;
def mib: if type != "string" then null
         else [split("+")[] | mib1 | select(. != null)] | if length == 0 then null else max end end;
def mitext: if . == null then null else "\(. * 10 | round / 10)Mi" end;
'
# MEMCHECK_JQ ($max): a TOPS_JQ read as {over: ["SERVICE at FIGURE"] (each
# target whose largest pod is over $max Mi), na: [SERVICE] (no figure)}.
# shellcheck disable=SC2016
MEMCHECK_JQ="$JQ_MIB"'to_entries
| {over: [.[] | (.value | mib) as $m | select($m != null and $m > $max) | "\(.key) at \(.value)"],
   na: [.[] | select((.value | mib) == null) | .key]}'

# gate_targets SCENARIO: the scenario's target services, space-separated.
gate_targets() {
  jq -r --arg s "$1" '[.scenarios[] | select(.id == $s) | .phases[] | .target | select(type == "string")]
    | unique | join(" ")' "$WORK/catalog.json"
}

# gate_memcheck TAG FILE: fails TAG for each target in FILE (a TOPS_JQ read)
# whose working set is over SMOKE_GATE_MEM_MAX_MI, naming the figure. A
# target kubectl top gives no figure for is reported, not a failure.
gate_memcheck() {
  local tag="$1" f="$2" line
  jq --argjson max "$SMOKE_GATE_MEM_MAX_MI" "$MEMCHECK_JQ" "$f" > "$WORK/mem.json"
  jq -r '.over[]' "$WORK/mem.json" > "$WORK/mem.lines"
  while IFS= read -r line; do
    fail "$tag: target $line is over SMOKE_GATE_MEM_MAX_MI=${SMOKE_GATE_MEM_MAX_MI} (Mi, kubectl top's working set)"
  done < "$WORK/mem.lines"
  line="$(jq -r '.na | join(", ")' "$WORK/mem.json")"
  [ -z "$line" ] || log "gate: $tag: kubectl top gave no working set for $line (n/a), so it was not checked against SMOKE_GATE_MEM_MAX_MI"
}

# GATE_EVAL_JQ ($sc, $cat): a gate run's end Run as {completed, status, memory,
# cpu, memory_rise, cpu_rise, problems}. completed: it ended completed as the
# scenario it asked for (its id; phases baseline, memory, cpu, all completed,
# the fault phases on the catalog's target and intensity).
# memory and cpu: that phase's fault_observed as "true", "false", "null" or
# "missing". problems: why it did not complete, and a false or missing
# fault_observed.
# shellcheck disable=SC2016
GATE_EVAL_JQ="$JQ_RISE"'
def phs: if (.phases | type) == "array" then [.phases[] | if type == "object" then . else {} end] else [] end;
def ph($n): [phs[] | select(.name == $n)] | .[0];
def obs($n): ph($n) as $p
  | if $p == null or ($p | has("fault_observed") | not) then "missing"
    elif $p.fault_observed == true then "true" elif $p.fault_observed == false then "false"
    elif $p.fault_observed == null then "null" else "invalid" end;
if type != "object" then
  {completed: false, status: "?", memory: "missing", cpu: "missing", memory_rise: "-", cpu_rise: "-",
   problems: ["its end event does not carry a Run"]}
else
  ([$cat[0].scenarios[] | select(.id == $sc)] | .[0] // {phases: []}) as $e
  | {status: (.status | tostring), memory: obs("memory"), cpu: obs("cpu"),
   memory_rise: (ph("memory") // {} | rise), cpu_rise: (ph("cpu") // {} | rise),
   problems: [
     (if .status != "completed" then "ended \(.status)" + (if .reason != null then " (reason \(.reason))" else "" end) else empty end),
     (if .scenario != $sc then "ran scenario \(.scenario | tojson | .[:120]), not \($sc)" else empty end),
     (if (phs | map(.name)) != ["baseline", "memory", "cpu"]
      then "has phases \(phs | map(.name | tojson) | join(", ") | .[:160]); expected baseline, memory, cpu"
      else (phs[1:][] | . as $p | ([$e.phases[] | select(.name == $p.name)] | .[0] // {}) as $c
            | select($p.fault != $p.name or $p.target != $c.target or $p.intensity != $c.intensity)
            | "phase \($p.name) has fault \($p.fault | tojson) on \($p.target | tojson) at intensity \($p.intensity | tojson); the catalog says \($p.name | tojson) on \($c.target | tojson) at \($c.intensity | tojson)")
      end),
     (phs[] | select(.status != "completed") | "phase \(.name) is \(.status | tojson)")]}
  | .completed = ((.problems | length) == 0)
  | .problems += [("memory", "cpu") as $k | .[$k] as $o
      | if $o == "false" then "phase \($k): fault_observed false (the rise of its target over the baseline phase stayed under the threshold)"
        elif $o == "missing" or $o == "invalid" then "phase \($k): fault_observed is \($o); expected true, false or null"
        else empty end]
end'

# GATE_SUM_JQ ($allow, $memmax): one entry per scenario gate chose ($ids, in
# order) from the records ($runs: kind "run", one per run, and kind "settle",
# one per settle read), with the targets from the catalog ($cat). proof is the
# settle read's judgment; without a settle record it is "failed" when a run
# already had a false or missing fault_observed, else "unjudged" (the gate
# stopped before it). result is the scenario's own verdict: "fail" with
# reasons, in this order, each only when it applies: runs (a run did not
# complete as asked, a refused POST included), proof (failed), restarts,
# oom_kills, demo_rules (an enabled demo-run-* rule, or the check failed) and
# memory (a target's highest working set over $memmax Mi); with no reason,
# "pass" once the scenario's settle read was made, and "unjudged" when the gate
# stopped before that read or the read failed.
# shellcheck disable=SC2016
GATE_SUM_JQ="$JQ_MIB"'
def cnt($r; $k): {"true": ([$r[] | select(.[$k] == "true")] | length),
                  "false": ([$r[] | select(.[$k] == "false")] | length),
                  "null": ([$r[] | select(.[$k] == "null")] | length)};
[ ($ids | split(" ") | map(select(length > 0)))[] as $id
  | [$runs[] | select(.kind == "run" and .scenario == $id)] as $r
  | ([$runs[] | select(.kind == "settle" and .scenario == $id)] | .[0]) as $st
  | ([$cat[0].scenarios[] | select(.id == $id) | .phases[] | .target | select(type == "string")] | unique) as $ts
  | [("memory", "cpu") as $k | select(any($r[]; .[$k] == "false" or .[$k] == "missing" or .[$k] == "invalid"))
     | $k] as $neg
  | ([$ts[] as $t
      | {key: $t, value: ([($r[] | select(.after_read == true)), ($st | select(. != null))
                           | .top_after | select(type == "object") | .[$t] | mib | select(. != null)] | max)}]
     | from_entries) as $peak
  | {id: $id, runs: ($r | length), completed: ([$r[] | select(.completed == true)] | length),
     fault_observed: {memory: cnt($r; "memory"), cpu: cnt($r; "cpu")},
     null_allowed: $allow,
     proof: (if $st != null then $st.proof elif ($neg | length) > 0 then "failed" else "unjudged" end),
     proof_failed: (if $st != null then $st.proof_failed elif ($neg | length) > 0 then $neg else null end),
     restarts: ([$r[], $st | select(. != null) | .restarts // 0] | add // 0),
     oom_kills: ([$r[], $st | select(. != null) | .oom_kills // 0] | add // 0),
     demo_rules: (if $st == null then {check: "not reached", enabled: []}
                  else {check: $st.rules_check, enabled: $st.rules_enabled} end),
     target_memory: ([$ts[] as $t
       | {key: $t, value: {
           before: (if ($r | length) > 0 then $r[0].top_before[$t] else null end),
           after: (if $st != null and $st.top_after != null then $st.top_after[$t]
                   elif ($r | length) > 0 then $r[-1].top_after[$t] else null end),
           max: ($peak[$t] | mitext)}}]
       | from_entries),
     run_ids: [$r[] | .run_id | select(. != null)]}
  | [(select(.runs > .completed) | "runs"),
     (select(.proof == "failed") | "proof"),
     (select(.restarts > 0) | "restarts"),
     (select(.oom_kills > 0) | "oom_kills"),
     (select(.demo_rules.check == "failed" or (.demo_rules.check == "done" and (.demo_rules.enabled | length) > 0))
      | "demo_rules"),
     (select(any($peak[]; . != null and . > $memmax)) | "memory")] as $why
  | . + {result: (if ($why | length) > 0 then "fail" elif $st != null and $st.restarts != null then "pass"
                  else "unjudged" end),
         reasons: $why} ]'
# shellcheck disable=SC2016
GATE_LINES_JQ='.[] | "scenario=\(.id) runs=\(.runs) completed=\(.completed)"
  + " memory_observed=\(.fault_observed.memory | "\(.["true"])/\(.["false"])/\(.["null"])")"
  + " cpu_observed=\(.fault_observed.cpu | "\(.["true"])/\(.["false"])/\(.["null"])")"
  + " null_allowed=\(.null_allowed) proof=\(.proof)"
  + (if .proof == "failed" then ":" + (.proof_failed | join(",")) else "" end)
  + " restarts=\(.restarts) oom_kills=\(.oom_kills)"
  + " demo_rules=\(.demo_rules | if .check == "done" then (.enabled | length | tostring)
      elif .check == "not reached" then "n/a" else .check end)"
  + " target_memory=\(.target_memory | to_entries
      | map("\(.key):\(.value.before // "n/a")->\(.value.after // "n/a")") | join(",") | if . == "" then "n/a" else . end)"
  + " target_memory_max=\(.target_memory | to_entries
      | map("\(.key):\(.value.max // "n/a")") | join(",") | if . == "" then "n/a" else . end)"
  + " result=\(.result)" + (if .result == "fail" then ":" + (.reasons | join(",")) else "" end)'

# PROOF_JQ ($sc, $need): the fault phases of scenario $sc that fail its proof,
# with counts: those whose fault_observed was true in fewer than $need of its
# runs ($runs: the records), and those with a false or a missing (or invalid)
# one, which the gate never allows. other_n counts runs never evaluated.
# shellcheck disable=SC2016
PROOF_JQ='[$runs[] | select(.kind == "run" and .scenario == $sc)] as $r
| [("memory", "cpu") as $k
   | {phase: $k, runs: ($r | length),
      true_n: ([$r[] | select(.[$k] == "true")] | length),
      false_n: ([$r[] | select(.[$k] == "false")] | length),
      null_n: ([$r[] | select(.[$k] == "null")] | length),
      missing_n: ([$r[] | select(.[$k] == "missing" or .[$k] == "invalid")] | length)}
   | .other_n = .runs - .true_n - .false_n - .null_n - .missing_n
   | select(.true_n < $need or .false_n > 0 or .missing_n > 0)]'

# gate_proof SCENARIO: judges the scenario's proof once its runs are made: in
# each fault phase fault_observed must be true in at least N - GATE_ALLOW of
# its N runs, and never false or missing. Fails each phase that breaks either
# rule, saying which; sets PROOF (ok or failed) and PROOF_FAILED (those
# phases, comma-separated).
PROOF=""
PROOF_FAILED=""
gate_proof() {
  local scen="$1" need line
  need=$((GATE_REPEAT - GATE_ALLOW))
  jq -n --slurpfile runs "$WORK/gate-runs.jsonl" --arg sc "$scen" --argjson need "$need" "$PROOF_JQ" > "$WORK/proof.json"
  PROOF_FAILED="$(jq -r 'map(.phase) | join(",")' "$WORK/proof.json")"
  jq -r --arg sc "$scen" --argjson need "$need" --argjson allow "$GATE_ALLOW" '.[]
    | "\($sc): phase \(.phase): fault_observed true in \(.true_n) of \(.runs) runs (false \(.false_n), null \(.null_n)"
      + (if .missing_n > 0 then ", missing or invalid \(.missing_n)" else "" end)
      + (if .other_n > 0 then ", unknown \(.other_n)" else "" end) + "); "
      + (if .true_n < $need then "the gate needs at least \($need) (SMOKE_GATE_NULL_ALLOWED=\($allow))"
         else "the gate allows no false or missing fault_observed" end)' "$WORK/proof.json" > "$WORK/proof.lines"
  while IFS= read -r line; do fail "$line"; done < "$WORK/proof.lines"
  if [ -n "$PROOF_FAILED" ]; then PROOF=failed; else PROOF=ok; fi
}

# gate_rules SCENARIO: after the scenario's settle read, and only when GET
# /api/v1/demo/state shows no run queued or running (a run's rules are on
# while it runs), reads the operator API's rules as mode rules does and fails
# the scenario on each enabled demo-run-* rule, naming it. With a run queued
# or running the check is skipped. Sets RULES_CHECK (done, skipped or failed)
# and leaves the enabled demo rules in $WORK/demo-rules.json ([] unless done).
RULES_CHECK=""
gate_rules() {
  local scen="$1" q
  RULES_CHECK=failed
  echo '[]' > "$WORK/demo-rules.json"
  demo_api GET /api/v1/demo/state 10 ""
  if [ "$CODE" != 200 ]; then
    fail "$scen: GET /api/v1/demo/state answered $(answer); expected 200, so the demo-run-* rules could not be checked"
    return 0
  fi
  q="$(jq -r 'if type != "object" or (.queue | type) != "array" then "unreadable"
    elif (.queue | length) == 0 and .running == null then "idle"
    else "queue \(.queue | length), running "
      + (if .running == null then "nothing" elif (.running | type) == "object" then (.running.run_id // "?" | tostring) else "?" end)
    end' "$WORK/resp" 2> /dev/null || echo unreadable)"
  case "$q" in
    idle) ;;
    unreadable)
      fail "$scen: GET /api/v1/demo/state has no queue array, so the demo-run-* rules could not be checked"
      return 0 ;;
    *)
      RULES_CHECK=skipped
      log "gate: $scen: the demo-run-* rule check is skipped: GET /api/v1/demo/state shows a run queued or running ($q), and a run's rules are on while it runs"
      return 0 ;;
  esac
  if ! read_rules; then
    fail "$scen: $RULES_ERR, so the demo-run-* rules could not be checked"
    return 0
  fi
  RULES_CHECK=done
  if [ "$RULES_N" = 0 ]; then
    log "gate: $scen: no demo-run-* rule is enabled, and no run is queued or running"
  else
    fail "$scen: $RULES_N demo-run-* rule(s) enabled with no run queued or running: $RULES_NAMES"
  fi
}

GATE_IDS=""
# gate_sum IDS FILE: GATE_SUM_JQ over the records so far, for the scenarios IDS
# (space-separated), into FILE.
gate_sum() {
  jq -n --slurpfile runs "$WORK/gate-runs.jsonl" --slurpfile cat "$WORK/catalog.json" --arg ids "$1" \
    --argjson allow "$GATE_ALLOW" --argjson memmax "$SMOKE_GATE_MEM_MAX_MI" "$GATE_SUM_JQ" > "$2"
}

# gate_summary RC: the scenario lines on stdout, the verdict on stderr, and
# --out. Runs from cleanup on every exit once gate has started.
gate_summary() {
  local verdict=fail made planned nulls skipped line
  case "$1" in 0) verdict=pass ;; 129 | 130 | 143) verdict=interrupted ;; esac
  touch "$WORK/gate-runs.jsonl" "$WORK/failures"
  gate_sum "$GATE_IDS" "$WORK/gate-sum.json" || return 1
  jq -r "$GATE_LINES_JQ" "$WORK/gate-sum.json" || return 1
  made="$(jq -s '[.[] | select(.kind == "run")] | length' "$WORK/gate-runs.jsonl")"
  # shellcheck disable=SC2086 # the ids, validated by read_catalog, as words
  set -- $GATE_IDS
  planned=$(($# * GATE_REPEAT))
  nulls="$(jq '[.[] | .fault_observed[] | .["null"]] | add // 0' "$WORK/gate-sum.json")"
  skipped="$(jq '[.[] | select(.demo_rules.check == "skipped")] | length' "$WORK/gate-sum.json")"
  if [ "$verdict" = pass ]; then
    log "gate PASS: $made run(s) of $# scenario(s), each completed as asked; in each fault phase fault_observed never false and true in at least $((GATE_REPEAT - GATE_ALLOW)) of $GATE_REPEAT runs (null $nulls time(s) in all; SMOKE_GATE_NULL_ALLOWED=$GATE_ALLOW); no pod restarted or was OOM-killed up to each scenario's settle read ${SMOKE_GATE_SETTLE_S}s after its last run; no target's working set over ${SMOKE_GATE_MEM_MAX_MI}Mi where kubectl top gave one; no demo-run-* rule enabled with no run queued or running$([ "$skipped" = 0 ] || printf ' (that check was skipped after %s scenario(s): a run was queued or running)' "$skipped")"
  else
    [ "$made" -ge "$planned" ] || log "gate: $made of the $planned planned run(s) were made"
    if [ -s "$WORK/failures" ]; then
      log "gate FAIL: $(wc -l < "$WORK/failures" | tr -d ' ') problem(s):"
      while IFS= read -r line; do log "  $line"; done < "$WORK/failures"
    else
      log "gate $verdict"
    fi
  fi
  if [ -n "$OUT" ]; then
    jq -n --arg verdict "$verdict" --argjson repeat "$GATE_REPEAT" --argjson allow "$GATE_ALLOW" \
      --argjson settle "$SMOKE_GATE_SETTLE_S" --argjson memmax "$SMOKE_GATE_MEM_MAX_MI" \
      --slurpfile sum "$WORK/gate-sum.json" --rawfile failures "$WORK/failures" \
      '{verdict: $verdict, repeat: $repeat, null_allowed: $allow, settle_s: $settle, mem_max_mi: $memmax,
        scenarios: $sum[0], failures: ($failures | split("\n") | map(select(length > 0)))}' > "$OUT" || return 1
    log "summary written to $OUT"
  fi
}

# gate_post CLIENT BODY_FILE: post_run, waiting out each 429 for its
# Retry-After and then sending the same POST again, for at most
# SMOKE_QUEUE_TIMEOUT_S in all. A 429 is an answer, so nothing was queued and
# repeating the POST is safe; a POST without an answer is never repeated.
# Leaves the last answer in CODE.
gate_post() {
  local client="$1" body="$2" deadline=$((SECONDS + SMOKE_QUEUE_TIMEOUT_S)) w
  while :; do
    post_run "$client" "$body"
    [ "$CODE" = 429 ] || return 0
    w="$(retry_after)"
    case "$w" in
      '' | 0* | *[!0-9]*)
        log "warning: $client: $(answer) with Retry-After '${w:-absent}', not a positive whole number of seconds; waiting 30 s"
        w=30 ;;
    esac
    [ "${#w}" -le 5 ] || w=99999
    if [ $((SECONDS + w)) -gt "$deadline" ]; then
      log "gate: $client: $(answer); waiting $w s more would pass SMOKE_QUEUE_TIMEOUT_S=${SMOKE_QUEUE_TIMEOUT_S}s"
      return 0
    fi
    log "gate: $client: $(answer); waiting $w s as Retry-After asks, then the same POST again"
    nap "$w"
  done
}

# gate_run SCENARIO N: one run of SCENARIO as a new client: POST, follow its
# stream to the end (a run queued behind P others gets P + 1 times
# SMOKE_STREAM_MAX_S), read the pods again and compare, check the targets'
# memory, record.
gate_run() {
  local scen="$1" n="$2" client tag tgt id="" line pos after=false
  client="gate-$scen-$n-$GATE_SUFFIX"
  tag="$scen run $n"
  READ_CLIENT="$client"
  tgt="$(gate_targets "$scen")"
  jq --arg t "$tgt" "$TOPS_JQ" "$WORK/lab-before.json" > "$WORK/top-before.json"
  cp "$WORK/top-before.json" "$WORK/top-after.json"
  echo '{"completed": false, "status": "not run", "memory": "unknown", "cpu": "unknown", "memory_rise": "-", "cpu_rise": "-", "problems": []}' > "$WORK/eval.json"
  echo '{"restarts": 0, "oom_kills": 0, "notes": []}' > "$WORK/cmp.json"
  rm -f "$WORK/end.json"
  jq -cn --arg s "$scen" '{scenario: $s}' > "$WORK/body.json"
  log "gate: $scen run $n of $GATE_REPEAT, as client $client"
  gate_post "$client" "$WORK/body.json"
  case "$CODE" in
    201)
      check_201 "gate: " "$client"
      id="$POSTED_ID"
      tag="$scen run $n (run $id)"
      # The stream's limit covers the runs ahead of this one too (check_201
      # made POSTED_POS a whole number; a two-digit cap keeps it sane).
      pos="$POSTED_POS"
      [ "${#pos}" -le 2 ] || pos=99
      pos=$((10#$pos))
      STREAM_MAX="$SMOKE_STREAM_MAX_S"
      if [ "$pos" -gt 0 ]; then
        STREAM_MAX=$((SMOKE_STREAM_MAX_S * (pos + 1)))
        log "gate: run $id queued at position $POSTED_POS: $POSTED_POS run(s) ahead of it, so its event stream may take up to ${STREAM_MAX}s (SMOKE_STREAM_MAX_S=$SMOKE_STREAM_MAX_S for it and each run ahead)"
      else
        log "gate: run $id queued at position 0"
      fi
      start_stream "$id"
      if follow_stream "$id" "gate: "; then
        ENQUEUED="" # seen to end; its id stays in the run records
        jq --arg sc "$scen" --slurpfile cat "$WORK/catalog.json" "$GATE_EVAL_JQ" "$WORK/end.json" > "$WORK/eval.json" 2> /dev/null ||
          echo '{"completed": false, "status": "?", "memory": "missing", "cpu": "missing", "memory_rise": "-", "cpu_rise": "-", "problems": ["its end event could not be evaluated"]}' > "$WORK/eval.json"
      else
        echo '{"completed": false, "status": "unknown (event stream lost)", "memory": "unknown", "cpu": "unknown", "memory_rise": "-", "cpu_rise": "-", "problems": []}' > "$WORK/eval.json"
        fail "$tag: ${STREAM_FAIL#gate: }"
      fi
      if read_lab "$WORK/lab-after.json"; then
        jq -n --slurpfile b "$WORK/lab-before.json" --slurpfile a "$WORK/lab-after.json" "$COMPARE_JQ" > "$WORK/cmp.json"
        jq --arg t "$tgt" "$TOPS_JQ" "$WORK/lab-after.json" > "$WORK/top-after.json"
        mv "$WORK/lab-after.json" "$WORK/lab-before.json"
        after=true
      else
        echo '{"restarts": null, "oom_kills": null, "notes": []}' > "$WORK/cmp.json"
        fail "$tag: $LAB_ERR; so the gate cannot tell whether a pod restarted, and starts no new run"
        GATE_STOP=1
      fi ;;
    000) die "gate: POST /api/v1/demo/runs as $client got $(answer); it may have queued a run, so the gate stops here" ;;
    *)
      fail "$tag: POST /api/v1/demo/runs as $client answered $(answer); expected 201, so the gate starts no new run"
      GATE_STOP=1 ;;
  esac
  jq -r '.problems[]' "$WORK/eval.json" > "$WORK/eval.lines"
  while IFS= read -r line; do fail "$tag: $line"; done < "$WORK/eval.lines"
  jq -r '.notes[]' "$WORK/cmp.json" > "$WORK/cmp.lines"
  while IFS= read -r line; do fail "$tag: $line"; done < "$WORK/cmp.lines"
  [ "$after" = false ] || gate_memcheck "$tag" "$WORK/top-after.json"
  jq -cn --arg sc "$scen" --argjson n "$n" --arg client "$client" --arg id "$id" --argjson after "$after" \
    --slurpfile ev "$WORK/eval.json" --slurpfile cmp "$WORK/cmp.json" \
    --slurpfile tb "$WORK/top-before.json" --slurpfile ta "$WORK/top-after.json" \
    '{kind: "run", scenario: $sc, n: $n, client: $client, run_id: (if $id == "" then null else $id end),
      completed: $ev[0].completed, memory: $ev[0].memory, cpu: $ev[0].cpu,
      restarts: $cmp[0].restarts, oom_kills: $cmp[0].oom_kills, top_before: $tb[0], top_after: $ta[0],
      after_read: $after}' \
    >> "$WORK/gate-runs.jsonl"
  log "gate: $tag: $(jq -r '(if .completed then "completed" else "not completed (\(.status))" end)
    + "; fault_observed memory \(.memory) (\(.memory_rise)), cpu \(.cpu) (\(.cpu_rise))"' "$WORK/eval.json"); restarts $(jq -r '.restarts // "unknown"' "$WORK/cmp.json"), OOM kills $(jq -r '.oom_kills // "unknown"' "$WORK/cmp.json"); target memory $(jq -r 'to_entries | map("\(.key) \(.value // "n/a")") | join(", ") | if . == "" then "n/a" else . end' "$WORK/top-after.json")"
  if [ "$(jq '(.restarts // 0) + (.oom_kills // 0)' "$WORK/cmp.json")" != 0 ]; then
    GATE_STOP=1
    log "gate: a pod restarted or was OOM-killed, so no new run is started: look at the lab first (bash scripts/lab-up.sh status)"
  fi
}

# gate_settle SCENARIO: after the scenario's last run, wait SMOKE_GATE_SETTLE_S
# (memory peaks after its phase, so an OOM kill can come after a run's end),
# then the settle read: one more pod read, compared with the read after the
# last run, and kept as the next scenario's "before". Then the targets'
# memory, the demo-run-* rules and the scenario's proof; record it all, and
# log the scenario's line, now judged, before the next scenario starts.
gate_settle() {
  local scen="$1" tag tgt line
  tag="$scen settle read"
  READ_CLIENT="gate-$GATE_SUFFIX"
  tgt="$(gate_targets "$scen")"
  log "gate: $scen: waiting ${SMOKE_GATE_SETTLE_S}s after its last run (memory peaks after its phase, so an OOM kill can come after a run's end), then reading the pods once more"
  nap "$SMOKE_GATE_SETTLE_S"
  echo '{"restarts": 0, "oom_kills": 0, "notes": []}' > "$WORK/cmp.json"
  echo null > "$WORK/top-after.json"
  if read_lab "$WORK/lab-after.json"; then
    jq -n --slurpfile b "$WORK/lab-before.json" --slurpfile a "$WORK/lab-after.json" "$COMPARE_JQ" > "$WORK/cmp.json"
    jq --arg t "$tgt" "$TOPS_JQ" "$WORK/lab-after.json" > "$WORK/top-after.json"
    mv "$WORK/lab-after.json" "$WORK/lab-before.json"
  else
    echo '{"restarts": null, "oom_kills": null, "notes": []}' > "$WORK/cmp.json"
    fail "$tag: $LAB_ERR; so the gate cannot tell whether a pod restarted after the scenario's last run, and starts no new run"
    GATE_STOP=1
  fi
  jq -r '.notes[]' "$WORK/cmp.json" > "$WORK/cmp.lines"
  while IFS= read -r line; do fail "$tag: $line"; done < "$WORK/cmp.lines"
  [ "$(cat "$WORK/top-after.json")" = null ] || gate_memcheck "$tag" "$WORK/top-after.json"
  gate_rules "$scen"
  gate_proof "$scen"
  jq -cn --arg sc "$scen" --slurpfile cmp "$WORK/cmp.json" --slurpfile ta "$WORK/top-after.json" \
    --arg rc "$RULES_CHECK" --slurpfile rules "$WORK/demo-rules.json" --arg proof "$PROOF" --arg pf "$PROOF_FAILED" \
    '{kind: "settle", scenario: $sc, restarts: $cmp[0].restarts, oom_kills: $cmp[0].oom_kills, top_after: $ta[0],
      rules_check: $rc, rules_enabled: [$rules[0][] | .name], proof: $proof,
      proof_failed: ($pf | split(",") | map(select(length > 0)))}' >> "$WORK/gate-runs.jsonl"
  log "gate: $tag: restarts $(jq -r '.restarts // "unknown"' "$WORK/cmp.json"), OOM kills $(jq -r '.oom_kills // "unknown"' "$WORK/cmp.json"); target memory $(jq -r 'if type != "object" then "unknown" else (to_entries | map("\(.key) \(.value // "n/a")") | join(", ") | if . == "" then "n/a" else . end) end' "$WORK/top-after.json"); demo-run-* rule check $RULES_CHECK; proof $PROOF${PROOF_FAILED:+ ($PROOF_FAILED)}"
  if gate_sum "$scen" "$WORK/judged.json" && line="$(jq -r "$GATE_LINES_JQ" "$WORK/judged.json")"; then
    log "gate: $scen judged: $line"
  else
    log "warning: could not print the judged line of $scen"
  fi
  if [ "$(jq '(.restarts // 0) + (.oom_kills // 0)' "$WORK/cmp.json")" != 0 ]; then
    GATE_STOP=1
    log "gate: a pod restarted or was OOM-killed, so no new run is started: look at the lab first (bash scripts/lab-up.sh status)"
  fi
}

do_gate() {
  local scen n
  : > "$WORK/failures"
  : > "$WORK/gate-runs.jsonl"
  wait_reachable demo /api/v1/demo/health
  [ "$CODE" = 200 ] || die "GET /api/v1/demo/health answered $(answer); the gate starts no run on a lab that is not healthy"
  read_catalog "" 1
  GATE_IDS="$CATALOG_IDS"
  if [ -n "$GATE_SCENARIO" ]; then
    case " $CATALOG_IDS " in
      *" $GATE_SCENARIO "*) GATE_IDS="$GATE_SCENARIO" ;;
      *) log "--scenario $GATE_SCENARIO is not in manteion's catalog, which lists: $CATALOG_IDS. Nothing was run."; exit 2 ;;
    esac
  fi
  read_lab "$WORK/lab-before.json" || die "$LAB_ERR; the gate starts no run without a first pod read to compare with"
  GATE_STARTED=1
  log "gate: $GATE_REPEAT run(s) of each of: $GATE_IDS (one after another, about 2.5 minutes per run on the lab, and a settle read ${SMOKE_GATE_SETTLE_S}s after each scenario's last run); each fault phase needs fault_observed true in at least $((GATE_REPEAT - GATE_ALLOW)) of its $GATE_REPEAT runs (SMOKE_GATE_NULL_ALLOWED=$GATE_ALLOW)"
  for scen in $GATE_IDS; do
    n=1
    while [ "$n" -le "$GATE_REPEAT" ] && [ "$GATE_STOP" = 0 ]; do
      gate_run "$scen" "$n"
      n=$((n + 1))
    done
    [ "$GATE_STOP" = 0 ] || break
    gate_settle "$scen"
    [ "$GATE_STOP" = 0 ] || break
  done
  [ ! -s "$WORK/failures" ] || exit 1
}

do_enqueue() {
  wait_reachable demo /api/v1/demo/health # reachability only: the POST is never retried
  post_run "$SMOKE_CLIENT"
  case "$CODE" in
    201)
      check_201 "" "$SMOKE_CLIENT"
      echo "run_id=$POSTED_ID"
      log "queued as client $SMOKE_CLIENT at position $POSTED_POS"
      if [ -n "$OUT" ]; then cp "$WORK/resp" "$OUT"; log "201 body written to $OUT"; fi ;;
    403) die "POST /api/v1/demo/runs answered $(answer): manteion refused the edge secret from Secret $NS/$EDGE_SECRET_NAME" ;;
    *) die "POST /api/v1/demo/runs as client $SMOKE_CLIENT answered $(answer); expected 201" ;;
  esac
}

do_show() {
  wait_reachable demo "/api/v1/demo/runs/$RUN_ARG"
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
  wait_reachable ops /readyz
  read_rules || die "$RULES_ERR"
  echo "enabled_demo_rules=$RULES_N"
  [ "$RULES_N" = 0 ] || log "enabled: $RULES_NAMES"
  if [ -n "$OUT" ]; then
    jq '{enabled_demo_rules: length, names: map(.name)}' "$WORK/demo-rules.json" > "$OUT"
    log "count written to $OUT"
  fi
}

# Every function exists and the traps are set: from here on any exit,
# a signal included, removes the work directory.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lab-demo-smoke.XXXXXX")"
open_tunnel
case "$MODE" in
  full) do_full ;;
  enqueue) do_enqueue ;;
  show) do_show ;;
  rules) do_rules ;;
  gate) do_gate ;;
esac
exit 0
