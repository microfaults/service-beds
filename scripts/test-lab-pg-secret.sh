#!/usr/bin/env bash
# Tests scripts/lab-pg-secret.sh against a stub kubectl; needs no cluster.
#
#   bash scripts/test-lab-pg-secret.sh
#
# The stub kubectl goes first on PATH. It appends its argv to $STUB_DIR/calls,
# saves the stdin of a `create` call to $STUB_DIR/create.stdin, and answers
# `get secret` / `get pvc` from STUB_SECRET / STUB_PVC (present|absent).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/lab-pg-secret.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/calls"
answer() { # answer present|absent NAME
  if [ "$1" = present ]; then
    echo "$2"
    exit 0
  fi
  for a in "${ARGS[@]}"; do [ "$a" = --ignore-not-found ] && exit 0; done
  echo "Error from server (NotFound): $2 not found" >&2
  exit 1
}
ARGS=("$@")
case " $* " in
  *" get secret manteion-postgres "*) answer "$STUB_SECRET" secret/manteion-postgres ;;
  *" get pvc pgdata-manteion-postgres-0 "*) answer "$STUB_PVC" persistentvolumeclaim/pgdata-manteion-postgres-0 ;;
  *" create secret "*)
    cat > "$STUB_DIR/create.stdin"
    echo "secret/manteion-postgres created"
    exit 0 ;;
  *) echo "stub kubectl: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$T/bin/kubectl"

fail() { echo "FAIL $1: $2" >&2; exit 1; }

# run CASE SECRET PVC: runs the script, leaves $T/CASE/{calls,out,rc,create.stdin}.
run() {
  local c=$1 dir="$T/$1"
  mkdir "$dir"
  : > "$dir/calls"
  set +e
  STUB_DIR="$dir" STUB_SECRET="$2" STUB_PVC="$3" PATH="$T/bin:$PATH" \
    sh "$SCRIPT" < /dev/null > "$dir/out" 2>&1
  echo $? > "$dir/rc"
  set -e
  [ -f "$SCRIPT" ] || fail "$c" "missing $SCRIPT"
}

# a: Secret present -> exit 0, nothing created.
run a present absent
[ "$(cat "$T/a/rc")" = 0 ] || fail a "exit $(cat "$T/a/rc"), want 0: $(cat "$T/a/out")"
! grep -q 'create' "$T/a/calls" || fail a "unexpected create call"
echo "PASS a"

# b: Secret absent, PVC present -> exit 3, PVC named on stderr, nothing created.
run b absent present
[ "$(cat "$T/b/rc")" = 3 ] || fail b "exit $(cat "$T/b/rc"), want 3: $(cat "$T/b/out")"
grep -q 'pgdata-manteion-postgres-0' "$T/b/out" || fail b "output does not name the PVC: $(cat "$T/b/out")"
! grep -q 'create' "$T/b/calls" || fail b "unexpected create call"
echo "PASS b"

# c: both absent -> one create with the four keys; the password never printed.
run c absent absent
[ "$(cat "$T/c/rc")" = 0 ] || fail c "exit $(cat "$T/c/rc"), want 0: $(cat "$T/c/out")"
n="$(grep -c 'create' "$T/c/calls" || true)"
[ "$n" = 1 ] || fail c "$n create calls, want 1"
grep -q -- 'create secret generic manteion-postgres --from-env-file=/dev/stdin' "$T/c/calls" \
  || fail c "create call has the wrong arguments: $(grep create "$T/c/calls")"
grep -q -- '-n faults-lab' "$T/c/calls" || fail c "create call is not in namespace faults-lab"
S="$T/c/create.stdin"
grep -qx 'POSTGRES_USER=manteion' "$S" || fail c "POSTGRES_USER is not manteion"
grep -qx 'POSTGRES_DB=manteion' "$S" || fail c "POSTGRES_DB is not manteion"
pw="$(sed -n 's/^POSTGRES_PASSWORD=//p' "$S")"
printf '%s' "$pw" | grep -Eqx '[0-9a-f]{48}' || fail c "POSTGRES_PASSWORD is not 48 hex chars"
grep -qxF "DATABASE_URL=postgres://manteion:$pw@manteion-postgres:5432/manteion?sslmode=disable" "$S" \
  || fail c "DATABASE_URL does not carry the same password"
[ "$(grep -c '=' "$S")" = 4 ] || fail c "want exactly four keys"
! grep -qF "$pw" "$T/c/out" || fail c "the script printed the password"
echo "PASS c"
