#!/usr/bin/env bash
# Tests the Secret steps of scripts/lab-up.sh without ssh or a cluster:
# stage_apply runs lab-pg-secret.sh, then lab-demo-secret.sh, then applies the
# stack, and stops with a Secret script's exit code when it fails;
# stage_status shows the demo edge Secret by name only.
#
#   bash scripts/test-lab-up-secrets.sh
#
# lab-up.sh runs its stages when executed, so this test does not execute it:
# it copies the stage_apply and stage_status functions out of it and runs them
# with every helper they call (reach, render_to, remote, remote_in, ...)
# replaced by a stub that appends a line to a log. The remote_in stub tells
# the two Secret scripts apart by comparing its stdin with the files, and
# exits with PG_RC or DEMO_RC; the remote stub answers the Secret lookup from
# EDGE (present|absent|down).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LAB_UP="$HERE/lab-up.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }

# extract NAME: function NAME's definition in lab-up.sh, from its "NAME() {"
# line to the first line that is just "}".
extract() {
  awk -v open="$1() {" '$0 == open { on = 1 } on { print } on && $0 == "}" { exit }' "$LAB_UP"
}

{
  cat << 'EOF'
set -euo pipefail
NS=faults-lab
BUILT=()
SCALED=0
PY=fake_py
WORKLOADS_PY=unused
RESTART_PY=unused
note() { printf '%s\n' "$*" >> "$WORK/log"; }
log() { note "log $*"; }
die() { echo "lab-up: $*" >&2; exit 1; }
reach() { note reach; }
render_to() { note render_to; : > "$1"; }
apply_namespace() { note apply_namespace; }
images_on_box() { note images_on_box; }
wait_bootstrap() { note wait_bootstrap; }
bootstrap_facts() { note bootstrap_facts; echo "bootstrap facts (stub)"; }
fake_py() { echo deployment/manteion; }
remote() {
  note "remote $*"
  case "$*" in
    *" get secret "*)
      case "${EDGE:-present}" in
        present) echo secret/manteion-demo-edge ;;
        absent) ;;
        *) echo "stub: connection refused" >&2; return 1 ;;
      esac ;;
    *" -o json") echo '{"items":[]}' ;;
  esac
}
remote_in() {
  cat > "$WORK/stdin"
  if [ "$*" = "sh -s" ]; then
    if cmp -s "$WORK/stdin" "$REPO/scripts/lab-pg-secret.sh"; then
      note "box script lab-pg-secret.sh"; return "${PG_RC:-0}"
    elif cmp -s "$WORK/stdin" "$REPO/scripts/lab-demo-secret.sh"; then
      note "box script lab-demo-secret.sh"; return "${DEMO_RC:-0}"
    fi
    note "box script unknown"; return 0
  fi
  note "remote_in $*"
}
EOF
  extract stage_apply
  extract stage_status
  echo '"$1"'
} > "$T/harness.sh"
grep -q '^stage_apply() {' "$T/harness.sh" && grep -q '^stage_status() {' "$T/harness.sh" \
  || fail setup "stage_apply or stage_status not found in $LAB_UP"

# run CASE STAGE [VAR=VALUE...]: runs stage_STAGE in the harness; leaves
# $T/CASE/{log,out,err,rc}.
D=""
run() {
  D="$T/$1"
  local stage=$2
  shift 2
  mkdir "$D"
  : > "$D/log"
  set +e
  env "$@" REPO="$REPO" WORK="$D" bash "$T/harness.sh" "stage_$stage" < /dev/null > "$D/out" 2> "$D/err"
  echo $? > "$D/rc"
  set -e
}
rc() { cat "$D/rc"; }
ctx() { printf 'rc=%s stderr=[%s] log=[%s]' "$(rc)" "$(cat "$D/err")" "$(tr '\n' ';' < "$D/log")"; }
at() { { grep -n -x -F -- "$1" "$D/log" || true; } | head -n 1 | cut -d: -f1; }   # first log line equal to $1
has() { grep -q -x -F -- "$1" "$D/log"; }

PG="box script lab-pg-secret.sh"
DEMO="box script lab-demo-secret.sh"
STACK="remote_in kubectl apply -f -"

# a: both Secret scripts succeed -> images checked, Postgres Secret, demo
# Secret, stack, bootstrap wait, in that order.
run a apply
[ "$(rc)" = 0 ] || fail a "want exit 0; $(ctx)"
prev=0
for step in images_on_box "$PG" "$DEMO" "$STACK" wait_bootstrap; do
  n="$(at "$step")"
  [ -n "$n" ] || fail a "step not run: $step; $(ctx)"
  [ "$n" -gt "$prev" ] || fail a "step out of order: $step; $(ctx)"
  prev=$n
done
[ "$(grep -c -x -F "$DEMO" "$D/log")" = 1 ] || fail a "demo Secret script not run exactly once; $(ctx)"
echo "PASS a: apply runs the Postgres Secret, then the demo Secret, then the stack"

# b, c: the demo Secret script fails (its refusal, an ssh failure) -> apply
# stops with that exit code before reading or applying the stack.
for x in "b 3" "c 255"; do
  set -- $x
  run "$1" apply DEMO_RC="$2"
  [ "$(rc)" = "$2" ] || fail "$1" "want exit $2; $(ctx)"
  has "$PG" && has "$DEMO" || fail "$1" "Secret scripts not run; $(ctx)"
  ! has "$STACK" || fail "$1" "applied the stack after the demo Secret failed; $(ctx)"
  ! grep -q 'get deployment,statefulset' "$D/log" || fail "$1" "went on past the demo Secret; $(ctx)"
  ! has wait_bootstrap || fail "$1" "waited for the bootstrap; $(ctx)"
  grep -q "lab-demo-secret.sh failed with exit $2" "$D/err" || fail "$1" "message does not name the script and code; $(ctx)"
  echo "PASS $1: demo Secret script exits $2 -> apply exits $2, stack not applied"
done

# d: the Postgres Secret script fails -> the demo Secret script does not run.
run d apply PG_RC=3
[ "$(rc)" = 3 ] || fail d "want exit 3; $(ctx)"
! has "$DEMO" || fail d "ran the demo Secret script after the Postgres one failed; $(ctx)"
! has "$STACK" || fail d "applied the stack; $(ctx)"
echo "PASS d: Postgres Secret script fails -> demo Secret script not run"

# e, f, g: status names the demo Secret (present, absent, unreadable) and asks
# for its name only; it goes on to the bootstrap facts in every case.
for x in "e present secret/manteion-demo-edge" "f absent absent" "g down unknown"; do
  set -- $x
  run "$1" status EDGE="$2"
  [ "$(rc)" = 0 ] || fail "$1" "want exit 0; $(ctx)"
  grep -q "^demo edge Secret: $3" "$D/out" || fail "$1" "status line missing or wrong: $(cat "$D/out")"
  grep -q 'bootstrap facts (stub)' "$D/out" || fail "$1" "status stopped before the bootstrap facts; $(ctx)"
  [ "$(grep -c 'secret' "$D/log")" = 1 ] || fail "$1" "want exactly one Secret lookup; $(ctx)"
  has "remote kubectl -n faults-lab get secret manteion-demo-edge --ignore-not-found -o name" \
    || fail "$1" "the Secret lookup is not by name only; $(ctx)"
  echo "PASS $1: status shows the demo edge Secret as '$3', by name only"
done
echo PASS
