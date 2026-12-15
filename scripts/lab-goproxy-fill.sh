#!/usr/bin/env bash
# Fill a file-based GOPROXY tree from one or more go.sum files, using curl.
#
#   scripts/lab-goproxy-fill.sh DIR GO_SUM [GO_SUM...]
#
# DIR must be an absolute path (it becomes a file:// GOPROXY URL).
#
# Exists because the Go toolchain's own HTTPS fetches can fail with TLS
# handshake timeouts on some machines while curl works. For every go.sum line
# `<module> <version>[/go.mod] h1:...` it downloads
#   https://proxy.golang.org/<esc module>/@v/<esc version>.{info,mod}
# and, for lines without `/go.mod`, also `.zip`, into DIR/<esc module>/@v/.
# Module and version are escaped per the module proxy protocol (each uppercase
# letter becomes `!` plus its lowercase). Files that already exist and are
# non-empty are skipped. Exits non-zero naming the first URL that failed.
#
# Then run Go against the tree offline; go.sum still verifies every hash:
#
#   GOPROXY=file://$DIR GOSUMDB=off GOWORK=off GOTOOLCHAIN=local GOFLAGS=-mod=mod go mod vendor
set -euo pipefail

for tool in perl curl; do
  command -v "$tool" > /dev/null 2>&1 || { echo "goproxy: $tool is required but not on PATH" >&2; exit 2; }
done

if [ "$#" -lt 2 ]; then
  echo "usage: $0 DIR GO_SUM [GO_SUM...]  (DIR absolute)" >&2
  exit 2
fi

DIR=$1
shift
case "$DIR" in
  "") echo "goproxy: DIR is empty; give an absolute path" >&2; exit 2 ;;
  /*) ;;
  *) echo "goproxy: DIR must be an absolute path, got: $DIR" >&2; exit 2 ;;
esac
PROXY=https://proxy.golang.org

for sum in "$@"; do
  [ -f "$sum" ] || { echo "goproxy: no such go.sum: $sum" >&2; exit 2; }
done

esc() { printf '%s' "$1" | perl -pe 's/([A-Z])/"!".lc($1)/ge'; }

fetched=0
cached=0

# The download in flight, removed if the script stops before the mv.
TMP=""
cleanup() {
  if [ -n "$TMP" ]; then rm -f -- "$TMP"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# fetch REL: download $PROXY/REL to $DIR/REL unless it is already there.
fetch() {
  local rel=$1 dest="$DIR/$1"
  if [ -s "$dest" ]; then
    cached=$((cached + 1))
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  TMP=$(mktemp "$dest.tmp.XXXXXX")
  if ! curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 \
    --proto '=https' --proto-redir '=https' -o "$TMP" "$PROXY/$rel"; then
    echo "goproxy: fetch failed: $PROXY/$rel" >&2
    exit 1
  fi
  chmod 644 "$TMP"
  mv "$TMP" "$dest"
  TMP=""
  fetched=$((fetched + 1))
}

# One line per module version: kind is "zip" if any go.sum has a line without
# /go.mod for it (the module's source is needed), else "mod".
entries=$(awk 'NF >= 3 {
  v = $2; k = "zip"
  if (v ~ /\/go\.mod$/) { sub(/\/go\.mod$/, "", v); k = "mod" }
  key = $1 " " v
  if (!(key in kind) || k == "zip") kind[key] = k
} END { for (key in kind) print key, kind[key] }' "$@" | sort)

while read -r mod ver kind; do
  [ -n "$mod" ] || continue
  base="$(esc "$mod")/@v/$(esc "$ver")"
  fetch "$base.info"
  fetch "$base.mod"
  if [ "$kind" = zip ]; then
    fetch "$base.zip"
  fi
done <<EOF
$entries
EOF

echo "goproxy: $fetched fetched, $cached cached"
