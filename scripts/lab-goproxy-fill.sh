#!/usr/bin/env bash
# Fill a file-based GOPROXY tree from one or more go.sum files, using curl.
#
#   scripts/lab-goproxy-fill.sh DIR GO_SUM [GO_SUM...]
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

if [ "$#" -lt 2 ]; then
  echo "usage: $0 DIR GO_SUM [GO_SUM...]" >&2
  exit 2
fi

DIR=$1
shift
PROXY=https://proxy.golang.org

for sum in "$@"; do
  [ -f "$sum" ] || { echo "goproxy: no such go.sum: $sum" >&2; exit 2; }
done

esc() { printf '%s' "$1" | perl -pe 's/([A-Z])/"!".lc($1)/ge'; }

fetched=0
cached=0

# fetch REL: download $PROXY/REL to $DIR/REL unless it is already there.
fetch() {
  local rel=$1 dest="$DIR/$1" tmp
  if [ -s "$dest" ]; then
    cached=$((cached + 1))
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  tmp=$(mktemp "$dest.tmp.XXXXXX")
  if ! curl -fsSL --retry 3 -o "$tmp" "$PROXY/$rel"; then
    rm -f "$tmp"
    echo "goproxy: fetch failed: $PROXY/$rel" >&2
    exit 1
  fi
  mv "$tmp" "$dest"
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
