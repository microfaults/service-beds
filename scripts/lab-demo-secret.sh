#!/bin/sh
# Create Secret manteion-demo-edge (key EDGE_SECRET) in namespace faults-lab
# once, on the box. manteion's public demo routes require its value in the
# X-Demo-Edge-Secret header; the edge proxy holds a copy, so it is never
# regenerated. POSIX sh; run from the Mac (lab-up.sh apply does this, right
# after the Postgres Secret and before the stack):
#
#   ssh "$LAB_SSH" sh -s < scripts/lab-demo-secret.sh
#
# - Secret present with key EDGE_SECRET: leave it alone, exit 0. Its value is
#   never read, printed or checked.
# - Secret present without that key: refuse, exit 3, change nothing.
# - Secret absent: generate 64 lowercase hex chars (32 random bytes; manteion
#   wants 32 to 512 printable ASCII chars without whitespace) and create it.
#   If another run created it first (AlreadyExists) and it now exists with its
#   key, exit 0; nothing is overwritten.
# - kubectl cannot answer, or the create fails otherwise: exit 1. A failed
#   read never counts as "absent".
#
# The value never reaches stdout, stderr, a command line, a file or the
# environment: it goes from a shell variable (unexported) through the printf
# builtin into kubectl's stdin. Tracing is switched off first. kubectl's own
# message on a failed create is never printed (it could quote the value, in
# part or transformed): it only decides AlreadyExists, and the script says
# instead which Secret, which namespace and kubectl's exit status.
#
# The body is one function called on the last line, so the whole script is
# read before anything runs (it arrives on stdin), and kubectl reads are given
# /dev/null so they cannot swallow the rest of it.
set -eu
set +x +a

# printf, not echo: dash's echo interprets backslashes.
say() { printf '%s\n' "lab-demo-secret: $*" >&2; }

# exists: true when the Secret exists, false when it does not; exits 1 when
# kubectl cannot tell (--ignore-not-found: empty output means absent).
exists() {
  if ! found=$(kubectl -n "$ns" get secret "$secret" --ignore-not-found -o name < /dev/null); then
    say "could not read Secret $secret in namespace $ns (kubectl failed, above); nothing changed"
    exit 1
  fi
  [ -n "$found" ]
}

# keep_existing: the Secret exists; leave it alone if it has the key, else
# refuse. Only the key names are listed, never the data.
keep_existing() {
  if ! keys=$(kubectl -n "$ns" get secret "$secret" \
      -o 'go-template={{range $k, $_ := .data}}{{$k}}{{"\n"}}{{end}}' < /dev/null); then
    say "could not list the keys of Secret $secret in namespace $ns (kubectl failed, above); nothing changed"
    exit 1
  fi
  if printf '%s\n' "$keys" | grep -qx "$key"; then
    say "Secret $secret exists; left unchanged"
    return 0
  fi
  say "Secret $secret exists in namespace $ns but has no key $key, so manteion's demo routes cannot start."
  say "nothing was changed. Add key $key to it (32 to 512 printable ASCII chars, no whitespace), or delete it"
  say "(kubectl -n $ns delete secret $secret) and re-run to generate a new one; a new value must also be given to the edge proxy."
  exit 3
}

main() {
  ns=faults-lab
  secret=manteion-demo-edge
  key=EDGE_SECRET

  if exists; then
    keep_existing
    return 0
  fi

  # The value lives only in this variable: drop any inherited export first.
  unset edge_value
  case $(command -V printf 2> /dev/null) in
    *builtin*) ;;
    *) say "printf is not a shell builtin here, so the value would appear on a command line; refusing"; exit 1 ;;
  esac
  edge_value=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
  case $edge_value in
    *[!0-9a-f]*) say "generated value is not lowercase hex"; exit 1 ;;
  esac
  if [ "${#edge_value}" -ne 64 ]; then
    say "generated value has ${#edge_value} chars, want 64"
    exit 1
  fi

  # --from-env-file stores what follows "KEY=" up to the line end, without
  # the newline. stdout ("secret/... created") is dropped; stderr is kept in
  # err, only to tell AlreadyExists apart, and never printed.
  err=$(printf '%s=%s\n' "$key" "$edge_value" \
      | kubectl -n "$ns" create secret generic "$secret" --from-env-file=/dev/stdin 2>&1 > /dev/null) \
    && rc=0 || rc=$?
  unset edge_value
  if [ "$rc" -eq 0 ]; then
    say "created Secret $secret (key $key)"
    return 0
  fi

  case $err in
    *AlreadyExists* | *"already exists"*) already=yes ;;
    *) already=no ;;
  esac
  err=
  if [ "$already" = yes ]; then
    if exists; then
      say "Secret $secret was created by another run meanwhile"
      keep_existing
      return 0
    fi
    say "kubectl said Secret $secret already exists in namespace $ns (exit status $rc), but it cannot be found; nothing changed"
    exit 1
  fi
  say "could not create Secret $secret in namespace $ns: kubectl exited with status $rc (its message is not shown: it could quote the value)"
  exit 1
}

main "$@"
