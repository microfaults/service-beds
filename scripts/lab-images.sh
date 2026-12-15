#!/usr/bin/env bash
# Cross-build the bed images and the atropos daemon images with Docker on this
# machine. The lab box does not use it: scripts/lab-up.sh builds the lab's
# images on the box itself. What is left here is a local build of the bed
# images and the only build of the atroposd, atropos-init and atropos-agent
# images.
#
#   scripts/lab-images.sh                                   # build only (default)
#   ONLY_BED=1 scripts/lab-images.sh                        # the 11 bed images only (skip atroposd/atropos-init/atropos-agent)
#   IMPORT=1 K3S_SSH=<user>@<host> scripts/lab-images.sh    # LEGACY (retired VMs): build, then import with sudo on the target
#   TAG_<service>=<tag> ...                                 # per-service tag
#   PLATFORM=linux/arm64 ...                                # if `uname -m` on the host is aarch64
#
# Builder stages run natively: the bed Dockerfiles declare
# `ARG BUILDPLATFORM=linux/amd64`, which would force an emulated builder (and
# Docker Desktop's amd64 emulation segfaults the Go compiler), so every bed
# build passes `--build-arg BUILDPLATFORM=linux/<native arch>`; the atropos
# Dockerfiles use buildx's automatic BUILDPLATFORM. The images are still
# $PLATFORM.
#
# Requires the vendor trees (python3 manage_replace.py add|sync) and the
# worktrees/atropos-go symlink (or ATROPOS_GO) pointing at the SDK checkout.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BED="$REPO/microservices-demo-go"
ATROPOS_GO="${ATROPOS_GO:-$REPO/../atropos-go}"
TAG="${TAG:-lab}"
PLATFORM="${PLATFORM:-linux/amd64}"
IMPORT="${IMPORT:-0}"
ONLY_BED="${ONLY_BED:-0}"
NATIVE="linux/$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')"
# Fail before the 10+ minute build, not after it.
if [ "$IMPORT" = "1" ]; then
  : "${K3S_SSH:?set K3S_SSH=<user>@<host> for IMPORT=1, or leave IMPORT unset to build only}"
  echo "lab-images: warning: IMPORT=1 is the legacy import path from the retired VMs and runs sudo on $K3S_SSH; deploy to the lab box with scripts/lab-up.sh (no sudo)" >&2
fi

# Same list as microservices-demo-go/run_vendor.sh.
SERVICES=(adservice cartservice/src checkoutservice currencyservice emailservice frontend
          paymentservice productcatalogservice recommendationservice shippingservice shoppingassistantservice)

images=()
for svc in "${SERVICES[@]}"; do
  name="${svc%%/*}"
  tag_var="TAG_$name"          # per-service override, else $TAG
  tag="${!tag_var:-$TAG}"
  echo "==> $name:$tag ($PLATFORM, builder $NATIVE)"
  docker buildx build --platform "$PLATFORM" --provenance=false --build-arg BUILDPLATFORM="$NATIVE" --load -t "$name:$tag" "$BED/src/$svc"
  images+=("$name:$tag")
done

if [ "$ONLY_BED" != "1" ]; then
  pin="$(readlink "$ATROPOS_GO" 2>/dev/null || echo "$ATROPOS_GO")"
  echo "==> atroposd / atropos-init / atropos-agent from $ATROPOS_GO -> $pin @ $(git -C "$ATROPOS_GO" rev-parse --short HEAD)"
  docker buildx build --platform "$PLATFORM" --provenance=false --load -f "$ATROPOS_GO/deploy/sidecar/Dockerfile"      -t "atroposd:$TAG"      "$ATROPOS_GO"
  docker buildx build --platform "$PLATFORM" --provenance=false --load -f "$ATROPOS_GO/deploy/sidecar/Dockerfile.init" -t "atropos-init:$TAG"  "$ATROPOS_GO/deploy/sidecar"
  docker buildx build --platform "$PLATFORM" --provenance=false --load -f "$ATROPOS_GO/deploy/agent/Dockerfile"        -t "atropos-agent:$TAG" "$ATROPOS_GO"
  images+=("atroposd:$TAG" "atropos-init:$TAG" "atropos-agent:$TAG")
fi

echo "==> built: ${images[*]}"
if [ "$IMPORT" = "1" ]; then
  echo "lab-images: warning: legacy import, running sudo k3s ctr on $K3S_SSH" >&2
  echo "==> importing into k3s containerd on $K3S_SSH"
  docker save "${images[@]}" | ssh "$K3S_SSH" 'sudo k3s ctr images import -'
  ssh "$K3S_SSH" 'sudo k3s ctr images ls -q' | grep -E ":$TAG$" | sort
fi
