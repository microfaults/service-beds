#!/usr/bin/env bash
# Build, render, load and apply the faults-lab stack (manteion + Postgres,
# zeus, the lean Go bed, Prometheus, the OTel collector) on the k3s box.
# Everything is built on this machine; the box only runs kubectl.
#
#   scripts/lab-up.sh STAGE [STAGE...]
#
# Stages, run in the order given:
#   build   13 linux/amd64 images: the 11 bed images (scripts/lab-images.sh),
#           manteion and zeus (each from a `git archive HEAD` staging copy,
#           modules vendored from the file GOPROXY in $LAB_GOPROXY_DIR)
#   render  the whole stack as one YAML stream on stdout, retagged and checked
#           by scripts/lab_manifests.py (its report goes to stderr)
#   load    send the images the box lacks through the transient image-loader
#           pod (scripts/lab-image-loader.yaml) into k3s's containerd; no sudo
#   apply   namespace, Postgres Secret (scripts/lab-pg-secret.sh), the stack,
#           then wait for Postgres, every Deployment and the collector
#   status  pods, services, PVCs and quota usage in faults-lab
#   all     build load apply
#
# Environment:
#   LAB_SSH          ssh destination of the box (user@host); load/apply/status
#   MANTEION_GO      manteion-go tree   (default $REPO/../manteion-go)
#   ZEUS_GO          zeus-go tree       (default $REPO/../zeus-go)
#   ATROPOS_GO       atropos-go tree    (default $REPO/../atropos-go)
#   LAB_GOPROXY_DIR  file GOPROXY       (default $HOME/.cache/faults-lab/goproxy)
#   ALLOW_DIRTY=1    allow building/deploying the bed from a tree with
#                    uncommitted changes; its images are then tagged <sha>-dirty
#
# Tags: the bed images carry this repo's short HEAD (they build from the
# working tree, hence the -dirty rule); manteion and zeus carry the short HEAD
# of their trees (they build from HEAD, so uncommitted edits there are left out
# with a warning).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BED="$REPO/microservices-demo-go"
MANTEION_GO="${MANTEION_GO:-$REPO/../manteion-go}"
ZEUS_GO="${ZEUS_GO:-$REPO/../zeus-go}"
ATROPOS_GO="${ATROPOS_GO:-$REPO/../atropos-go}"
LAB_GOPROXY_DIR="${LAB_GOPROXY_DIR:-$HOME/.cache/faults-lab/goproxy}"
ALLOW_DIRTY="${ALLOW_DIRTY:-0}"
NS=faults-lab
PY=/usr/bin/python3
MANIFESTS="$REPO/scripts/lab_manifests.py"
SOCK=/run/k3s/containerd/containerd.sock
NATIVE="linux/$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')"
BED_NAMES=(adservice cartservice checkoutservice currencyservice emailservice frontend
           paymentservice productcatalogservice recommendationservice shippingservice
           shoppingassistantservice)

log() { echo "==> $*" >&2; }
warn() { echo "lab-up: warning: $*" >&2; }
die() { echo "lab-up: $*" >&2; exit 1; }

usage() {
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0" >&2
  exit "${1:-2}"
}

# ---- cleanup: staging directories and the loader pod ------------------------

WORK=""
LOADER=0

delete_loader() {
  ssh "$LAB_SSH" kubectl -n "$NS" delete pod image-loader --wait=false --ignore-not-found < /dev/null >&2
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ "$LOADER" = 1 ]; then
    delete_loader || warn "could not delete pod image-loader; delete it by hand: kubectl -n $NS delete pod image-loader"
    LOADER=0
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    chmod -R u+w "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
WORK="$(mktemp -d)"

# ---- helpers ----------------------------------------------------------------

remote() { ssh "$LAB_SSH" "$@" < /dev/null; }  # box command, no stdin
remote_in() { ssh "$LAB_SSH" "$@"; }            # box command fed from our stdin

require_ssh() {
  [ -n "${LAB_SSH:-}" ] || die "LAB_SSH is not set: export LAB_SSH=<user>@<box> (the ssh destination of the k3s box)"
}

# nc the box's ssh port, resolving LAB_SSH through ssh's own config.
reach() {
  local cfg host port
  cfg="$(ssh -G "$LAB_SSH" 2>/dev/null || true)"
  host="$(printf '%s\n' "$cfg" | awk '$1 == "hostname" { print $2; exit }')"
  port="$(printf '%s\n' "$cfg" | awk '$1 == "port" { print $2; exit }')"
  [ -n "$host" ] || host="${LAB_SSH##*@}"
  [ -n "$port" ] || port=22
  nc -z -G 5 "$host" "$port" \
    || die "cannot reach $host:$port (from LAB_SSH); the box is only reachable from its LAN"
}

git_tree() { # git_tree DIR LABEL
  git -C "$1" rev-parse --git-dir > /dev/null 2>&1 \
    || die "$2 tree not found at $1 (set ${3:-the matching env var})"
}

dirty() { # prints the porcelain status of tracked files
  git -C "$1" status --porcelain --untracked-files=no
}

BED_TAG="" MANTEION_TAG="" ZEUS_TAG=""
IMAGES=()
RETAG=()

# compute_tags STRICT: STRICT=1 refuses a dirty bed tree without ALLOW_DIRTY.
compute_tags() {
  local strict=$1 s
  git_tree "$REPO" service-beds
  git_tree "$MANTEION_GO" manteion-go MANTEION_GO
  git_tree "$ZEUS_GO" zeus-go ZEUS_GO
  BED_TAG="$(git -C "$REPO" rev-parse --short=7 HEAD)"
  MANTEION_TAG="$(git -C "$MANTEION_GO" rev-parse --short=7 HEAD)"
  ZEUS_TAG="$(git -C "$ZEUS_GO" rev-parse --short=7 HEAD)"

  s="$(dirty "$REPO")"
  if [ -n "$s" ]; then
    if [ "$ALLOW_DIRTY" = 1 ]; then
      warn "service-beds tree $REPO has uncommitted changes; bed images are tagged $BED_TAG-dirty"
    elif [ "$strict" = 1 ]; then
      printf '%s\n' "$s" >&2
      die "the service-beds tree $REPO has uncommitted changes to tracked files (above), and the bed images build from the working tree. Commit them, or set ALLOW_DIRTY=1 to use tag $BED_TAG-dirty."
    else
      warn "service-beds tree $REPO has uncommitted changes; rendering with tag $BED_TAG-dirty"
    fi
    BED_TAG="$BED_TAG-dirty"
  fi
  s="$(dirty "$MANTEION_GO")"
  [ -z "$s" ] || warn "manteion-go tree $MANTEION_GO has uncommitted changes; manteion:$MANTEION_TAG builds from HEAD and leaves them out"
  s="$(dirty "$ZEUS_GO")"
  [ -z "$s" ] || warn "zeus-go tree $ZEUS_GO has uncommitted changes; zeus:$ZEUS_TAG builds from HEAD and leaves them out"

  IMAGES=()
  RETAG=("manteion=$MANTEION_TAG" "zeus=$ZEUS_TAG")
  local n
  for n in "${BED_NAMES[@]}"; do
    IMAGES+=("$n:$BED_TAG")
    RETAG+=("$n=$BED_TAG")
  done
  IMAGES+=("manteion:$MANTEION_TAG" "zeus:$ZEUS_TAG")
}

assert_images() { # every image exists locally and is linux/amd64
  local img p
  for img in "${IMAGES[@]}"; do
    p="$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$img" 2> /dev/null)" \
      || die "image $img is not in the local Docker store; run: scripts/lab-up.sh build"
    [ "$p" = linux/amd64 ] || die "image $img is $p, want linux/amd64"
  done
}

# ---- build ------------------------------------------------------------------

go_vendor() { # go mod vendor in DIR against the file GOPROXY only
  (cd "$1" && GOPROXY="file://$LAB_GOPROXY_DIR" GOSUMDB=off GOWORK=off GOTOOLCHAIN=local GOFLAGS=-mod=mod \
    go mod vendor)
}

build_manteion() {
  local s="$WORK/manteion-stage"
  log "manteion:$MANTEION_TAG from $MANTEION_GO @ HEAD with atropos-go $ATROPOS_GO @ HEAD"
  mkdir -p "$s/manteion-go" "$s/atropos-go"
  git -C "$MANTEION_GO" archive HEAD | tar -x -C "$s/manteion-go"
  git -C "$ATROPOS_GO" archive HEAD | tar -x -C "$s/atropos-go"
  "$REPO/scripts/lab-goproxy-fill.sh" "$LAB_GOPROXY_DIR" "$s/manteion-go/go.sum" "$s/atropos-go/go.sum"
  go_vendor "$s/manteion-go"
  docker buildx build --platform linux/amd64 --build-arg BUILDPLATFORM="$NATIVE" --provenance=false \
    --label "org.opencontainers.image.revision=$(git -C "$MANTEION_GO" rev-parse HEAD)" \
    --label "org.faults-lab.atropos-revision=$(git -C "$ATROPOS_GO" rev-parse HEAD)" \
    --load -t "manteion:$MANTEION_TAG" -f "$s/manteion-go/Dockerfile" "$s"
}

build_zeus() {
  local s="$WORK/zeus-stage"
  log "zeus:$ZEUS_TAG from $ZEUS_GO @ HEAD"
  mkdir -p "$s"
  git -C "$ZEUS_GO" archive HEAD | tar -x -C "$s"
  "$REPO/scripts/lab-goproxy-fill.sh" "$LAB_GOPROXY_DIR" "$s/go.sum"
  go_vendor "$s"
  docker buildx build --platform linux/amd64 --provenance=false \
    --label "org.opencontainers.image.revision=$(git -C "$ZEUS_GO" rev-parse HEAD)" \
    --load -t "zeus:$ZEUS_TAG" "$s"
}

stage_build() {
  git_tree "$ATROPOS_GO" atropos-go ATROPOS_GO
  case "$LAB_GOPROXY_DIR" in /*) ;; *) LAB_GOPROXY_DIR="$PWD/$LAB_GOPROXY_DIR" ;; esac
  log "bed images :$BED_TAG"
  TAG="$BED_TAG" IMPORT=0 ONLY_BED=1 "$REPO/scripts/lab-images.sh"
  build_manteion
  build_zeus
  assert_images
  echo "built: ${IMAGES[*]}"
}

# ---- render -----------------------------------------------------------------

ensure_lab_env() {
  local env="$BED/kubernetes-manifests/lab.env"
  if [ ! -f "$env" ]; then
    cp "$BED/kubernetes-manifests/lab.env.example" "$env"
    warn "created $env from lab.env.example"
  fi
}

# check FILE: the manifest gate; its report goes to stderr.
check() {
  "$PY" "$MANIFESTS" check --namespace "$NS" --budget-cpu 3900m --budget-memory 7680Mi < "$1" >&2 \
    || die "manifest check failed for $1 (see above); nothing applied"
}

render_namespace() { # render_namespace OUT
  kubectl kustomize "$BED/overlays/demo-namespace" > "$1"
  # Same gate, without the (empty) workload report.
  "$PY" "$MANIFESTS" check --namespace "$NS" < "$1" > /dev/null \
    || die "manifest check failed for the namespace render (see above); nothing applied"
}

render_to() { # render_to OUT: retagged, checked stack
  local raw="$WORK/raw.yaml"
  ensure_lab_env
  {
    kubectl kustomize "$BED/overlays/demo-namespace"
    echo "---"
    kubectl kustomize "$MANTEION_GO/kubernetes-manifests"
    echo "---"
    kubectl kustomize "$ZEUS_GO/kubernetes-manifests"
    echo "---"
    kubectl kustomize "$BED/overlays/demo"
  } > "$raw"
  "$PY" "$MANIFESTS" retag "${RETAG[@]}" < "$raw" > "$1" || die "retag failed (see above)"
  check "$1"
}

stage_render() {
  render_to "$WORK/render.yaml"
  cat "$WORK/render.yaml"
}

# ---- load -------------------------------------------------------------------

apply_namespace() {
  render_namespace "$WORK/namespace.yaml"
  remote_in kubectl apply -f - < "$WORK/namespace.yaml" >&2
}

ctr_ls() { # ctr_ls OUT: image refs present in k3s's containerd
  remote kubectl -n "$NS" exec image-loader -- ctr -a "$SOCK" -n k8s.io images ls -q > "$1"
}

stage_load() {
  local img ref present=0
  local send=()
  reach
  assert_images
  apply_namespace
  log "starting pod image-loader"
  LOADER=1
  remote kubectl -n "$NS" delete pod image-loader --ignore-not-found --wait=true >&2
  remote_in kubectl apply -f - < "$REPO/scripts/lab-image-loader.yaml" >&2
  remote kubectl -n "$NS" wait --for=condition=Ready pod/image-loader --timeout=180s >&2
  ctr_ls "$WORK/present.txt"
  for img in "${IMAGES[@]}"; do
    ref="docker.io/library/$img"
    if [[ "$img" == *-dirty ]] || ! grep -qxF "$ref" "$WORK/present.txt"; then
      send+=("$img")
    else
      present=$((present + 1))
    fi
  done
  if [ "${#send[@]}" -gt 0 ]; then
    log "sending ${send[*]}"
    docker save "${send[@]}" \
      | remote_in kubectl -n "$NS" exec -i image-loader -- ctr -a "$SOCK" -n k8s.io images import - >&2
    ctr_ls "$WORK/present.txt"
    for img in "${send[@]}"; do
      grep -qxF "docker.io/library/$img" "$WORK/present.txt" \
        || die "docker.io/library/$img is not in k3s's containerd after the import"
    done
  fi
  delete_loader
  LOADER=0
  echo "load: ${#send[@]} sent, $present already present"
}

# ---- apply ------------------------------------------------------------------

stage_apply() {
  local rc
  reach
  apply_namespace
  log "Postgres Secret"
  remote_in sh -s < "$REPO/scripts/lab-pg-secret.sh" || {
    rc=$?
    echo "lab-up: lab-pg-secret.sh failed with exit $rc on the box; nothing else applied" >&2
    exit "$rc"
  }
  render_to "$WORK/stack.yaml"
  log "applying the stack"
  remote_in kubectl apply -f - < "$WORK/stack.yaml"
  remote kubectl -n "$NS" rollout status statefulset/manteion-postgres --timeout=600s
  remote kubectl -n "$NS" wait --for=condition=Available deployment --all --timeout=600s
  remote kubectl -n "$NS" rollout status daemonset/otel-collector --timeout=300s
}

# ---- status -----------------------------------------------------------------

stage_status() {
  reach
  remote kubectl -n "$NS" get pods,svc,pvc -o wide
  remote kubectl -n "$NS" describe resourcequota faults-lab-quota
}

# ---- main -------------------------------------------------------------------

[ "$#" -ge 1 ] || usage
STAGES=()
for a in "$@"; do
  case "$a" in
    build | render | load | apply | status) STAGES+=("$a") ;;
    all) STAGES+=(build load apply) ;;
    -h | --help) usage 0 ;;
    *) echo "lab-up: unknown stage: $a" >&2; usage ;;
  esac
done

need_tags=0 strict=0 need_ssh=0
for s in "${STAGES[@]}"; do
  case "$s" in
    build) need_tags=1 strict=1 ;;
    render) need_tags=1 ;;
    load | apply) need_tags=1 strict=1 need_ssh=1 ;;
    status) need_ssh=1 ;;
  esac
done
# Fail before a long build, not after it.
[ "$need_ssh" = 0 ] || require_ssh
[ "$need_tags" = 0 ] || compute_tags "$strict"

for s in "${STAGES[@]}"; do
  "stage_$s"
done
