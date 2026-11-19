#!/bin/sh
# Create Secret manteion-postgres in namespace faults-lab once, on the box.
# POSIX sh; run from the Mac (lab-up.sh apply does this):
#
#   ssh "$LAB_SSH" sh -s < scripts/lab-pg-secret.sh
#
# - Secret present: leave it alone, exit 0.
# - Secret absent but PVC pgdata-manteion-postgres-0 present: refuse, exit 3.
#   The database in that volume was initialised with the old password, so a
#   new one would lock manteion out. Recreate the Secret with the old values,
#   or delete the PVC (losing the data), then re-run.
# - Both absent: generate a 48-hex-char password (URL-safe, so DATABASE_URL
#   needs no escaping) and create the Secret with POSTGRES_USER,
#   POSTGRES_PASSWORD, POSTGRES_DB and DATABASE_URL.
#
# The password never reaches stdout, stderr or a command line: it goes from a
# shell variable through the printf builtin into kubectl's stdin.
#
# The body is one function called on the last line, so the whole script is
# read before anything runs (it arrives on stdin), and kubectl reads are given
# /dev/null so they cannot swallow the rest of it.
set -eu

main() {
  ns=faults-lab
  secret=manteion-postgres
  pvc=pgdata-manteion-postgres-0

  # --ignore-not-found: empty output means absent; any other failure is fatal.
  found=$(kubectl -n "$ns" get secret "$secret" --ignore-not-found -o name < /dev/null)
  if [ -n "$found" ]; then
    echo "lab-pg-secret: Secret $secret exists; left unchanged" >&2
    return 0
  fi

  found=$(kubectl -n "$ns" get pvc "$pvc" --ignore-not-found -o name < /dev/null)
  if [ -n "$found" ]; then
    echo "lab-pg-secret: Secret $secret is missing but PVC $pvc exists." >&2
    echo "lab-pg-secret: its database was initialised with the old password; a new one would lock manteion out." >&2
    echo "lab-pg-secret: recreate the Secret with the old values, or delete PVC $pvc (destroys the data), then re-run." >&2
    exit 3
  fi

  pw=$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')
  case $pw in
    *[!0-9a-f]*) echo "lab-pg-secret: generated password is not hex" >&2; exit 1 ;;
  esac
  if [ "${#pw}" -ne 48 ]; then
    echo "lab-pg-secret: generated password has ${#pw} chars, want 48" >&2
    exit 1
  fi

  printf 'POSTGRES_USER=manteion\nPOSTGRES_PASSWORD=%s\nPOSTGRES_DB=manteion\nDATABASE_URL=postgres://manteion:%s@manteion-postgres:5432/manteion?sslmode=disable\n' "$pw" "$pw" \
    | kubectl -n "$ns" create secret generic "$secret" --from-env-file=/dev/stdin > /dev/null
  pw=
  echo "lab-pg-secret: created Secret $secret" >&2
}

main "$@"
