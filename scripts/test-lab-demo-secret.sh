#!/usr/bin/env bash
# Tests scripts/lab-demo-secret.sh against a stub kubectl; needs no cluster.
#
#   bash scripts/test-lab-demo-secret.sh
#
# The script is fed to `SHELL -s` through a pipe, as lab-up.sh feeds it over
# ssh, and every case runs under each of sh, dash and bash that is installed.
#
# The stub kubectl goes first on PATH. It appends its argv to $STUB_DIR/calls
# and its environment to $STUB_DIR/env, saves the stdin of a `create` call to
# $STUB_DIR/create.stdin, and keeps the Secret's state in $STUB_DIR/state:
#   absent | present (has key EDGE_SECRET) | nokey (exists, other keys only)
#   | down (every call fails: the API server cannot be reached)
# STUB_KEYS=down makes only the key listing fail. STUB_CREATE says what
# `create` does:
#   ok           creates it (state becomes present)
#   exists       another run created it first: state becomes present, and the
#                create fails with AlreadyExists
#   exists-gone  AlreadyExists, yet the Secret is still absent
#   fail         fails with an unrelated error
#   fail-present fails with an unrelated error (a timeout), yet the Secret
#                exists afterwards
#   fail-echo    fails with an error that quotes the stdin it was given
#   fail-part    fails with an error that quotes 24 characters of the value
#   fail-upper   fails with an error that quotes the value in upper case
# A failing create exits STUB_CREATE_RC (default 1).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/lab-demo-secret.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

fail() { echo "FAIL $1: $2" >&2; exit 1; }

[ -f "$SCRIPT" ] || fail setup "missing $SCRIPT"

cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/calls"
env >> "$STUB_DIR/env"
state="$(cat "$STUB_DIR/state")"
notfound() {
  echo 'Error from server (NotFound): secrets "manteion-demo-edge" not found' >&2
  exit 1
}
if [ "$state" = down ]; then
  echo 'The connection to the server 127.0.0.1:6443 was refused - did you specify the right host or port?' >&2
  exit 1
fi
case " $* " in
  *" get secret manteion-demo-edge "*"-o name "*)
    case "$state" in
      present | nokey) echo secret/manteion-demo-edge; exit 0 ;;
    esac
    case " $* " in *" --ignore-not-found "*) exit 0 ;; esac
    notfound ;;
  *" get secret manteion-demo-edge "*"-o go-template="*)
    if [ "${STUB_KEYS:-up}" = down ]; then
      echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2
      exit 1
    fi
    case "$state" in
      present) printf 'EDGE_SECRET\n'; exit 0 ;;
      nokey) printf 'OTHER_KEY\n'; exit 0 ;;
    esac
    notfound ;;
  *" create secret generic "*)
    cat >> "$STUB_DIR/create.stdin"
    case "${STUB_CREATE:-ok}" in
      ok)
        echo present > "$STUB_DIR/state"
        echo "secret/manteion-demo-edge created"
        exit 0 ;;
      exists)
        echo present > "$STUB_DIR/state"
        echo 'error: failed to create secret secrets "manteion-demo-edge" already exists' >&2
        exit 1 ;;
      exists-gone)
        echo 'error: failed to create secret secrets "manteion-demo-edge" already exists' >&2
        exit 1 ;;
      fail)
        echo 'error: failed to create secret Unauthorized' >&2
        exit "${STUB_CREATE_RC:-1}" ;;
      fail-present)
        echo present > "$STUB_DIR/state"
        echo 'error: failed to create secret the server was unable to return a response in the time allotted' >&2
        exit "${STUB_CREATE_RC:-1}" ;;
      fail-echo)
        echo "error: failed to create secret: admission webhook denied the request: $(cat "$STUB_DIR/create.stdin")" >&2
        exit "${STUB_CREATE_RC:-1}" ;;
      fail-part)
        echo "error: failed to create secret: value ...$(cut -c 20-43 "$STUB_DIR/create.stdin")... rejected" >&2
        exit "${STUB_CREATE_RC:-1}" ;;
      fail-upper)
        echo "error: failed to create secret: bad value $(sed 's/^EDGE_SECRET=//' "$STUB_DIR/create.stdin" | tr a-f A-F)" >&2
        exit "${STUB_CREATE_RC:-1}" ;;
    esac ;;
esac
echo "stub kubectl: unexpected call: $*" >&2
exit 99
STUB
chmod +x "$T/bin/kubectl"

SHELLS=()
for s in sh dash bash; do
  if command -v "$s" > /dev/null 2>&1; then
    SHELLS+=("$s")
  else
    echo "SKIP $s: not installed"
  fi
done
[ "${#SHELLS[@]}" -gt 0 ] || fail setup "none of sh, dash, bash is installed"

# run SHELL CASE STATE [VAR=VALUE...]: pipes the script into `SHELL -s` with the
# stub first on PATH; leaves $T/<SHELL>-<CASE>/{calls,env,out,err,rc,create.stdin}.
# SHELL may carry options ("dash -x"). edge_value is the script's own variable
# for the value; it is exported here first, so the script must drop that
# export or the value would reach kubectl's environment.
D=""
run() {
  local -a sh
  read -ra sh <<< "$1"
  D="$T/${sh[0]}${sh[1]:-}-$2"
  mkdir "$D"
  : > "$D/calls"
  : > "$D/env"
  echo "$3" > "$D/state"
  shift 3
  set +e
  cat "$SCRIPT" | env "$@" STUB_DIR="$D" PATH="$T/bin:$PATH" edge_value=inherited-sentinel \
    "${sh[@]}" -s > "$D/out" 2> "$D/err"
  echo "${PIPESTATUS[1]}" > "$D/rc"
  set -e
}

rc() { cat "$D/rc"; }
ctx() { printf 'rc=%s stdout=[%s] stderr=[%s] calls=[%s]' "$(rc)" "$(cat "$D/out")" "$(cat "$D/err")" "$(tr '\n' ';' < "$D/calls")"; }
creates() { grep -c ' create ' "$D/calls" || true; }

# Checks every case shares: only get and create calls (nothing deleted,
# replaced or patched), no literal on a command line, never the content asked
# for, nothing on stdout.
common() { # common LABEL
  local verbs
  verbs="$(awk '{ print $3 }' "$D/calls" | sort -u | tr '\n' ' ')"
  case "$verbs" in "" | "get " | "create get " | "get create ") ;; *) fail "$1" "unexpected kubectl verbs: $verbs; $(ctx)" ;; esac
  ! grep -q -- '--from-literal' "$D/calls" || fail "$1" "--from-literal used"
  ! grep -Eq -- '-o (yaml|json|jsonpath)|describe|\{\{ *\$v *\}\}|index ' "$D/calls" \
    || fail "$1" "asked kubectl for the Secret's content: $(cat "$D/calls")"
  [ ! -s "$D/out" ] || fail "$1" "wrote to stdout: $(cat "$D/out")"
}

# value_ok LABEL: one create with the right arguments, its stdin exactly
# "EDGE_SECRET=<64 hex>\n", the value nowhere but that stdin; prints the value.
value_ok() {
  local v
  [ "$(creates)" = 1 ] || fail "$1" "$(creates) create calls, want 1; $(ctx)"
  grep -qx -- '-n faults-lab create secret generic manteion-demo-edge --from-env-file=/dev/stdin' "$D/calls" \
    || fail "$1" "create call has the wrong arguments: $(grep ' create ' "$D/calls")"
  grep -Eqx 'EDGE_SECRET=[0-9a-f]{64}' "$D/create.stdin" || fail "$1" "create stdin is not EDGE_SECRET=<64 hex>"
  [ "$(wc -l < "$D/create.stdin" | tr -d ' ')" = 1 ] || fail "$1" "create stdin is not one line"
  # 12 (EDGE_SECRET=) + 64 + 1 (\n): no \r, no trailing space, nothing else.
  [ "$(wc -c < "$D/create.stdin" | tr -d ' ')" = 77 ] || fail "$1" "create stdin is not exactly 77 bytes"
  v="$(sed -n 's/^EDGE_SECRET=//p' "$D/create.stdin")"
  ! grep -qF "$v" "$D/out" || fail "$1" "the value is on stdout"
  ! grep -qF "$v" "$D/err" || fail "$1" "the value is on stderr"
  ! grep -qF "$v" "$D/calls" || fail "$1" "the value is in kubectl's arguments"
  ! grep -qF "$v" "$D/env" || fail "$1" "the value is in kubectl's environment"
  printf '%s' "$v"
}

# create_failed LABEL VALUE STATUS: a create that failed for a reason other
# than AlreadyExists is reported by the fixed message, naming the Secret, the
# namespace and kubectl's exit status; kubectl's own message is not printed.
create_failed() {
  grep -qF "could not create Secret manteion-demo-edge in namespace faults-lab: kubectl exited with status $3" "$D/err" \
    || fail "$1" "not the fixed message with exit status $3; $(ctx)"
  ! grep -q 'error: failed to create secret' "$D/err" || fail "$1" "kubectl's message is printed; $(ctx)"
  no_value_bits "$1" "$2"
}

# no_value_bits LABEL VALUE: neither the value nor any 8 characters of it in a
# row, in either case, is on stdout or stderr.
no_value_bits() {
  local i
  for ((i = 0; i + 8 <= ${#2}; i++)); do
    ! grep -qiF -- "${2:i:8}" "$D/out" "$D/err" || fail "$1" "stdout or stderr holds ${2:i:8}, 8 characters of the value; $(ctx)"
  done
}

for SH in "${SHELLS[@]}"; do
  # a: Secret present with its key -> exit 0, nothing created.
  run "$SH" a present
  [ "$(rc)" = 0 ] || fail "$SH a" "want exit 0; $(ctx)"
  [ "$(creates)" = 0 ] || fail "$SH a" "unexpected create call; $(ctx)"
  grep -q 'left unchanged' "$D/err" || fail "$SH a" "does not say it left the Secret alone; $(ctx)"
  common "$SH a"
  echo "PASS $SH a: present -> left unchanged"

  # b: absent -> one create, stdin EDGE_SECRET=<64 hex>, value never printed.
  run "$SH" b absent
  [ "$(rc)" = 0 ] || fail "$SH b" "want exit 0; $(ctx)"
  common "$SH b"
  v1="$(value_ok "$SH b")"
  grep -q 'created Secret manteion-demo-edge' "$D/err" || fail "$SH b" "does not report the creation; $(ctx)"
  echo "PASS $SH b: absent -> created, value only on kubectl's stdin"

  # b2: a second creation draws a different value.
  run "$SH" b2 absent
  [ "$(rc)" = 0 ] || fail "$SH b2" "want exit 0; $(ctx)"
  v2="$(value_ok "$SH b2")"
  [ "$v1" != "$v2" ] || fail "$SH b2" "two runs generated the same value"
  echo "PASS $SH b2: a second creation generates a different value"

  # c: kubectl cannot reach the API on the existence check -> error, no create.
  run "$SH" c down
  [ "$(rc)" != 0 ] || fail "$SH c" "want a non-zero exit; $(ctx)"
  [ "$(creates)" = 0 ] || fail "$SH c" "created after a failed read; $(ctx)"
  grep -q 'manteion-demo-edge' "$D/err" || fail "$SH c" "message does not name the Secret; $(ctx)"
  common "$SH c"
  echo "PASS $SH c: failed existence check -> exit $(rc), nothing created"

  # d: another run creates it between our check and our create -> AlreadyExists,
  # the Secret now exists with its key -> exit 0, nothing overwritten.
  run "$SH" d absent STUB_CREATE=exists
  [ "$(rc)" = 0 ] || fail "$SH d" "want exit 0; $(ctx)"
  common "$SH d"
  value_ok "$SH d" > /dev/null
  [ "$(tail -n 1 "$D/calls" | awk '{ print $3 }')" = get ] || fail "$SH d" "did not read the Secret back after AlreadyExists; $(ctx)"
  grep -q 'left unchanged' "$D/err" || fail "$SH d" "does not say it left the other run's Secret alone; $(ctx)"
  echo "PASS $SH d: AlreadyExists and the Secret now exists -> exit 0"

  # e: AlreadyExists, yet the Secret cannot be found -> error with the fixed
  # message (Secret, namespace, exit status), no claim that another run
  # created it, and kubectl's own message not printed.
  run "$SH" e absent STUB_CREATE=exists-gone
  [ "$(rc)" != 0 ] || fail "$SH e" "want a non-zero exit; $(ctx)"
  common "$SH e"
  v="$(value_ok "$SH e")"
  grep -qF 'kubectl said Secret manteion-demo-edge already exists in namespace faults-lab (exit status 1)' "$D/err" \
    || fail "$SH e" "message does not report the AlreadyExists with the Secret, namespace and exit status; $(ctx)"
  ! grep -q 'another run' "$D/err" || fail "$SH e" "claims another run created it; $(ctx)"
  ! grep -q 'error: failed to create secret' "$D/err" || fail "$SH e" "kubectl's message is printed; $(ctx)"
  no_value_bits "$SH e" "$v"
  echo "PASS $SH e: AlreadyExists but still absent -> exit $(rc), fixed message"

  # f: create fails for another reason -> error with the fixed message and
  # kubectl's exit status, not kubectl's message.
  run "$SH" f absent STUB_CREATE=fail STUB_CREATE_RC=7
  [ "$(rc)" != 0 ] || fail "$SH f" "want a non-zero exit; $(ctx)"
  common "$SH f"
  v="$(value_ok "$SH f")"
  create_failed "$SH f" "$v" 7
  ! grep -q 'Unauthorized' "$D/err" || fail "$SH f" "kubectl's message is printed; $(ctx)"
  ! grep -q 'already exists' "$D/err" || fail "$SH f" "reports an AlreadyExists kubectl did not give; $(ctx)"
  echo "PASS $SH f: create fails -> exit $(rc), fixed message with kubectl's status"

  # f2: create fails for another reason but the Secret exists afterwards ->
  # still an error: only AlreadyExists counts as someone else's creation.
  run "$SH" f2 absent STUB_CREATE=fail-present
  [ "$(rc)" != 0 ] || fail "$SH f2" "want a non-zero exit; $(ctx)"
  common "$SH f2"
  v="$(value_ok "$SH f2")"
  create_failed "$SH f2" "$v" 1
  echo "PASS $SH f2: non-AlreadyExists failure, Secret present afterwards -> exit $(rc)"

  # g, g2, g3: create fails with a message that quotes the value, a part of
  # it, or the value in upper case -> error, nothing of the value printed.
  for g in g:fail-echo g2:fail-part g3:fail-upper; do
    run "$SH" "${g%%:*}" absent STUB_CREATE="${g#*:}"
    [ "$(rc)" != 0 ] || fail "$SH ${g%%:*}" "want a non-zero exit; $(ctx)"
    common "$SH ${g%%:*}"
    v="$(value_ok "$SH ${g%%:*}")"
    create_failed "$SH ${g%%:*}" "$v" 1
    echo "PASS $SH ${g%%:*}: create error quoting the value (${g#*:}) -> exit $(rc), nothing of it printed"
  done

  # h: Secret present without the key -> exit 3 naming Secret and key; only reads.
  run "$SH" h nokey
  [ "$(rc)" = 3 ] || fail "$SH h" "want exit 3; $(ctx)"
  [ "$(creates)" = 0 ] || fail "$SH h" "unexpected create call; $(ctx)"
  grep -q 'manteion-demo-edge' "$D/err" && grep -q 'EDGE_SECRET' "$D/err" \
    || fail "$SH h" "message does not name the Secret and the key; $(ctx)"
  common "$SH h"
  echo "PASS $SH h: present without the key -> exit 3, nothing changed"

  # i: Secret present but its keys cannot be read -> error, no create.
  run "$SH" i present STUB_KEYS=down
  [ "$(rc)" != 0 ] || fail "$SH i" "want a non-zero exit; $(ctx)"
  [ "$(creates)" = 0 ] || fail "$SH i" "unexpected create call; $(ctx)"
  common "$SH i"
  echo "PASS $SH i: key listing fails -> exit $(rc), nothing created"

  # j: run with tracing on -> the script turns it off; the value is not traced.
  run "$SH -x" j absent
  [ "$(rc)" = 0 ] || fail "$SH -x j" "want exit 0; $(ctx)"
  common "$SH -x j"
  value_ok "$SH -x j" > /dev/null
  echo "PASS $SH -x j: started with -x -> value not traced"
done
echo PASS
