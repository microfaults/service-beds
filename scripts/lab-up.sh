#!/usr/bin/env bash
# Build, render and apply the faults-lab stack (manteion + Postgres, zeus, the
# lean Go bed, Prometheus, the OTel collector) on the k3s box. This machine
# only prepares sources and renders manifests; the images are built on the
# box, in a transient pod. Docker is not needed here.
#
#   scripts/lab-up.sh STAGE [STAGE...]
#
# Stages, run in the order given:
#   build   the linux/amd64 images the box lacks, out of 13: the 11 bed
#           images (each service's source directory with its vendor/ tree),
#           manteion and zeus (each from a `git archive` staging copy of the
#           commit captured at start, modules vendored from the file GOPROXY).
#           An image whose tag is on the box is not built again. For the
#           others it scales every Deployment to 0 (the lab is down while it
#           builds; Postgres and the collector stay up), starts pod
#           lab-builder (scripts/lab-builder.yaml: rootless BuildKit plus a
#           ctr container), streams each build context to it, imports each
#           image into k3s's containerd, deletes the pod and scales the
#           Deployments back. No sudo, no registry
#   tags    print the 13 image references this run would build and deploy
#   render  the whole stack as one YAML stream on stdout, retagged and checked
#           by scripts/lab_manifests.py (its report goes to stderr)
#   apply   namespace; refuse unless every image is on the box (looked up
#           through the transient image-loader pod,
#           scripts/lab-image-loader.yaml); Postgres Secret
#           (scripts/lab-pg-secret.sh); demo edge Secret manteion-demo-edge,
#           created once and never printed (scripts/lab-demo-secret.sh); the
#           stack; restart workloads whose image was rebuilt under an
#           unchanged tag; wait for every rollout, then for the zeus bootstrap
#           (dataset demo-products in zeus, workflow demo-browse in manteion)
#   status  pods, services, PVCs, quota usage, whether the demo edge Secret
#           exists (by name) and the two bootstrap facts
#   restore scale back the Deployments a build stopped and delete its pod;
#           only needed after a build that was killed before it could
#   all     build apply (the Deployments come back with the new images)
#
# Environment:
#   LAB_SSH          ssh destination of the box (user@host); build/apply/
#                    status/restore
#   MANTEION_GO      manteion-go tree   (default $REPO/../manteion-go)
#   ZEUS_GO          zeus-go tree       (default $REPO/../zeus-go)
#   LAB_GOPROXY_DIR  file GOPROXY       (default $HOME/.cache/faults-lab/goproxy)
#   REBUILD=1        build all 13 images, also those already on the box
#   ALLOW_DIRTY=1    allow uncommitted changes in a bed service's source
#                    directory (built from the working tree) and in the
#                    manteion-go/zeus-go kubernetes-manifests (rendered from
#                    the working tree)
#   BOOTSTRAP_TIMEOUT, BOOTSTRAP_POLL  seconds for the bootstrap wait (600, 10)
#
# Tags name the content, not just a commit, which is why a tag on the box is
# taken as that image:
#   bed       <src7>-v<vendor8>[-dirty-<diff8>]: the last commit (at or before
#             the captured service-beds commit) that touched the service's
#             source directory, so a commit elsewhere in the repo re-tags
#             nothing; a hash of the service's gitignored vendor/ tree; and for
#             a dirty source directory a hash of `git diff HEAD` plus untracked
#             files there
#   manteion  <mg7>-a<atropos>: the manteion-go commit and the atropos-go
#             version its go.mod requires (a release as written, v0.2.0; a
#             pseudo-version as its commit cut to 7)
#   zeus      <zg7>
# The commits are captured once at start; every archive, label and tag uses them.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BED="$REPO/microservices-demo-go"
MANTEION_GO="${MANTEION_GO:-$REPO/../manteion-go}"
ZEUS_GO="${ZEUS_GO:-$REPO/../zeus-go}"
LAB_GOPROXY_DIR="${LAB_GOPROXY_DIR:-$HOME/.cache/faults-lab/goproxy}"
ALLOW_DIRTY="${ALLOW_DIRTY:-0}"
REBUILD="${REBUILD:-0}"
BOOTSTRAP_TIMEOUT="${BOOTSTRAP_TIMEOUT:-600}"
BOOTSTRAP_POLL="${BOOTSTRAP_POLL:-10}"
NS=faults-lab
PY=/usr/bin/python3
MANIFESTS="$REPO/scripts/lab_manifests.py"
ATROPOS_MODULE=github.com/microfaults/atropos-go
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
# Bed services: image name and source directory (the build context) under
# microservices-demo-go/src.
BED_NAMES=(adservice cartservice checkoutservice currencyservice emailservice frontend
           paymentservice productcatalogservice recommendationservice shippingservice
           shoppingassistantservice)
BED_DIRS=(adservice cartservice/src checkoutservice currencyservice emailservice frontend
          paymentservice productcatalogservice recommendationservice shippingservice
          shoppingassistantservice)

log() { echo "==> $*" >&2; }
warn() { echo "lab-up: warning: $*" >&2; }
die() { echo "lab-up: $*" >&2; exit 1; }

usage() {
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0" >&2
  exit "${1:-2}"
}

# ---- cleanup: staging directories, the transient pods, the stopped lab ------

WORK=""
LOADER=0   # pod image-loader may exist
BUILDER=0  # pod lab-builder may exist
SCALED=0   # this run scaled the Deployments down and has not restored them

delete_pod() { # delete_pod NAME
  ssh "${SSH_OPTS[@]}" "$LAB_SSH" kubectl -n "$NS" delete pod "$1" --wait=false --ignore-not-found < /dev/null >&2
}

cleanup() {
  local rc=$?
  set +e
  trap - EXIT INT TERM
  if [ "$LOADER" = 1 ]; then
    delete_pod image-loader || warn "could not delete pod image-loader; delete it by hand: kubectl -n $NS delete pod image-loader"
    LOADER=0
  fi
  if [ "$BUILDER" = 1 ]; then
    delete_pod lab-builder || warn "could not delete pod lab-builder; run: scripts/lab-up.sh restore"
    BUILDER=0
  fi
  if [ "$SCALED" = 1 ]; then
    restore_scale || warn "could not scale the Deployments back; the lab is DOWN until this succeeds: scripts/lab-up.sh restore"
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    chmod -R u+w "$WORK" 2> /dev/null
    rm -rf "$WORK"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
WORK="$(mktemp -d)"

# ---- helpers ----------------------------------------------------------------

remote() { ssh "${SSH_OPTS[@]}" "$LAB_SSH" "$@" < /dev/null; }  # box command, no stdin
remote_in() { ssh "${SSH_OPTS[@]}" "$LAB_SSH" "$@"; }            # box command fed from our stdin

require_ssh() {
  [ -n "${LAB_SSH:-}" ] || die "LAB_SSH is not set: export LAB_SSH=<user>@<box> (the ssh destination of the k3s box)"
}

# nc the box's ssh port, resolving LAB_SSH through ssh's own config.
reach() {
  local cfg host port
  cfg="$(ssh "${SSH_OPTS[@]}" -G "$LAB_SSH" 2> /dev/null || true)"
  host="$(printf '%s\n' "$cfg" | awk '$1 == "hostname" { print $2; exit }')"
  port="$(printf '%s\n' "$cfg" | awk '$1 == "port" { print $2; exit }')"
  [ -n "$host" ] || host="${LAB_SSH##*@}"
  [ -n "$port" ] || port=22
  nc -z -G 5 "$host" "$port" \
    || die "cannot reach $host:$port (from LAB_SSH); the box is only reachable from its LAN"
}

git_tree() { # git_tree DIR LABEL VAR
  git -C "$1" rev-parse --git-dir > /dev/null 2>&1 \
    || die "$2 tree not found at $1 (set $3)"
}

sha256() { shasum -a 256 | cut -c1-"${1:-64}"; }

# Hash of every file under DIR (names and contents).
tree_hash() {
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256) | sha256 8
}

# Hash of a dirty source directory: diff against HEAD plus untracked files.
dirty_hash() { # dirty_hash RELDIR
  local f
  {
    git -C "$REPO" diff --binary HEAD -- "$1"
    git -C "$REPO" ls-files -z --others --exclude-standard -- "$1" > "$WORK/untracked"
    while IFS= read -r -d '' f; do
      printf 'untracked %s\n' "$f"
      shasum -a 256 < "$REPO/$f"
    done < "$WORK/untracked"
  } | sha256 8
}

# atropos_tag VERSION: the part of manteion's tag that names atropos-go. A
# pseudo-version (v0.1.1-0.20261214211503-6a1013e31ba5) gives its commit cut
# to 7, anything else the version itself.
atropos_tag() {
  if [[ "$1" =~ [.-][0-9]{14}-([0-9a-f]{12})$ ]]; then
    echo "${BASH_REMATCH[1]:0:7}"
  else
    echo "$1"
  fi
}

SB_SHA="" MG_SHA="" ZG_SHA="" ATROPOS_VER=""
IMAGES=()   # name:tag, 11 bed images then manteion and zeus
RETAG=()    # name=tag for lab_manifests.py retag
BED_TAGS=() # parallel to BED_NAMES

# compute_tags STRICT: STRICT=1 refuses dirty bed source without ALLOW_DIRTY.
compute_tags() {
  local strict=$1 i rel st vend src tag dirty_list=""
  git_tree "$REPO" service-beds REPO
  git_tree "$MANTEION_GO" manteion-go MANTEION_GO
  git_tree "$ZEUS_GO" zeus-go ZEUS_GO
  SB_SHA="$(git -C "$REPO" rev-parse --verify 'HEAD^{commit}')"
  MG_SHA="$(git -C "$MANTEION_GO" rev-parse --verify 'HEAD^{commit}')"
  ZG_SHA="$(git -C "$ZEUS_GO" rev-parse --verify 'HEAD^{commit}')"
  ATROPOS_VER="$(git -C "$MANTEION_GO" show "$MG_SHA:go.mod" \
    | awk -v m="$ATROPOS_MODULE" '{ for (i = 1; i < NF; i++) if ($i == m) { print $(i + 1); exit } }')"
  [ -n "$ATROPOS_VER" ] \
    || die "manteion-go ${MG_SHA:0:7} ($MANTEION_GO) does not require $ATROPOS_MODULE in go.mod. Older manteion trees built against a sibling atropos-go checkout; this script builds manteion from its own tree alone, so use a commit that requires the module"

  IMAGES=() RETAG=() BED_TAGS=()
  for i in "${!BED_NAMES[@]}"; do
    rel="microservices-demo-go/src/${BED_DIRS[$i]}"
    [ -f "$REPO/$rel/vendor/modules.txt" ] \
      || die "$rel/vendor is missing; run: (cd microservices-demo-go && python3 manage_replace.py sync)"
    vend="$(tree_hash "$REPO/$rel/vendor")"
    # Full hash cut to 7, so the tag does not grow when abbreviations would.
    src="$(git -C "$REPO" log -1 --format=%H "$SB_SHA" -- "$rel")"
    [ -n "$src" ] || die "no commit at ${SB_SHA:0:7} touches $rel"
    tag="${src:0:7}-v$vend"
    st="$(git -C "$REPO" status --porcelain --untracked-files=all -- "$rel")"
    if [ -n "$st" ]; then
      dirty_list="$dirty_list$st"$'\n'
      tag="$tag-dirty-$(dirty_hash "$rel")"
    fi
    BED_TAGS+=("$tag")
    IMAGES+=("${BED_NAMES[$i]}:$tag")
    RETAG+=("${BED_NAMES[$i]}=$tag")
  done
  if [ -n "$dirty_list" ]; then
    printf '%s' "$dirty_list" >&2
    if [ "$ALLOW_DIRTY" = 1 ]; then
      warn "bed source directories have uncommitted changes (above); their images are tagged -dirty-<hash>"
    elif [ "$strict" = 1 ]; then
      die "the service-beds tree $REPO has uncommitted changes in bed source directories (above), and those images build from the working tree. Commit them, or set ALLOW_DIRTY=1."
    else
      warn "bed source directories have uncommitted changes (above); rendering their -dirty-<hash> tags"
    fi
  fi

  local s
  s="$(git -C "$MANTEION_GO" status --porcelain --untracked-files=no)"
  [ -z "$s" ] || warn "manteion-go tree $MANTEION_GO has uncommitted changes; the image builds from ${MG_SHA:0:7} and leaves them out"
  s="$(git -C "$ZEUS_GO" status --porcelain --untracked-files=no)"
  [ -z "$s" ] || warn "zeus-go tree $ZEUS_GO has uncommitted changes; the image builds from ${ZG_SHA:0:7} and leaves them out"

  local mtag ztag="${ZG_SHA:0:7}"
  mtag="${MG_SHA:0:7}-a$(atropos_tag "$ATROPOS_VER")"
  IMAGES+=("manteion:$mtag" "zeus:$ztag")
  RETAG+=("manteion=$mtag" "zeus=$ztag")
}

stage_tags() {
  printf '%s\n' "${IMAGES[@]}"
}

# ---- render -----------------------------------------------------------------

ensure_lab_env() {
  local env="$BED/kubernetes-manifests/lab.env"
  if [ ! -f "$env" ]; then
    cp "$BED/kubernetes-manifests/lab.env.example" "$env"
    warn "created $env from lab.env.example"
  fi
}

# The sibling manifests are rendered from the working tree while their images
# come from the captured commit, so uncommitted manifest edits are refused.
manifests_clean() { # manifests_clean TREE LABEL
  local s
  s="$(git -C "$1" status --porcelain --untracked-files=all -- kubernetes-manifests)"
  [ -n "$s" ] || return 0
  printf '%s\n' "$s" >&2
  if [ "$ALLOW_DIRTY" = 1 ]; then
    warn "$2 kubernetes-manifests has uncommitted changes (above); rendering them anyway (ALLOW_DIRTY=1)"
  else
    die "$2 tree $1 has uncommitted changes under kubernetes-manifests (above); commit them or set ALLOW_DIRTY=1"
  fi
}

# check FILE: the manifest gate; its report goes to stderr.
# CPU budget 3900m = quota 4000m minus the 100m image-loader, which must fit
# beside the running stack; build 3's cloudflared needs 150m of what is left
# (the stack renders at cpu_lim=3600m).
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
  manifests_clean "$MANTEION_GO" manteion-go
  manifests_clean "$ZEUS_GO" zeus-go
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

# ---- the image-loader pod: what is in k3s's containerd ----------------------

apply_namespace() {
  render_namespace "$WORK/namespace.yaml"
  remote_in kubectl apply -f - < "$WORK/namespace.yaml" >&2
}

loader_start() {
  log "starting pod image-loader"
  LOADER=1
  remote kubectl -n "$NS" delete pod image-loader --ignore-not-found --wait=true >&2
  remote_in kubectl apply -f - < "$REPO/scripts/lab-image-loader.yaml" >&2
  remote kubectl -n "$NS" wait --for=condition=Ready pod/image-loader --timeout=180s >&2
}

loader_stop() {
  delete_pod image-loader
  LOADER=0
}

# Runs in a ctr container with the image refs as arguments; prints
# "<ref> <config digest>" per ref, "-" when absent or not resolvable.
BOX_IDS_SH=$(cat << 'EOF'
s=/run/k3s/containerd/containerd.sock
c() { ctr -a "$s" -n k8s.io "$@"; }
flat() { c content get "$1" 2>/dev/null | tr -d ' \t\r\n'; }
list=$(c images ls 2>/dev/null)
for ref in "$@"; do
  cfg=-
  t=$(printf '%s\n' "$list" | awk -v r="$ref" '$1 == r { print $3; exit }')
  if [ -n "$t" ]; then
    j=$(flat "$t")
    case $j in
      *'"manifests":'*)
        if [ "$(printf '%s' "$j" | grep -o '"digest":"sha256:' | wc -l)" -eq 1 ]; then
          j=$(flat "$(printf '%s' "$j" | grep -o 'sha256:[0-9a-f]\{64\}' | head -n 1)")
        else
          j=
        fi ;;
    esac
    d=$(printf '%s' "$j" | sed -n 's/.*"config":{[^}]*"digest":"\(sha256:[0-9a-f]\{64\}\)".*/\1/p')
    [ -z "$d" ] || cfg=$d
  fi
  echo "$ref $cfg"
done
EOF
)

box_ids() { # box_ids OUT POD: "<ref> <config digest>" for the 13 images, read in POD's ctr container
  local img refs=()
  for img in "${IMAGES[@]}"; do refs+=("docker.io/library/$img"); done
  remote_in kubectl -n "$NS" exec -i "$2" -c ctr -- sh -s "${refs[@]}" <<< "$BOX_IDS_SH" > "$1"
}

# on_box IDS IMAGE: true when the box holds IMAGE's tag with a readable image
# config. The tag names the content, so that is the image.
on_box() {
  local box
  box="$(awk -v r="docker.io/library/$2" '$1 == r { print $2; exit }' "$1")"
  [ -n "$box" ] && [ "$box" != - ]
}

# ---- stopping and restoring the lab around a build --------------------------

# Runs on the box as `sh -s down|up`. down: every Deployment with replicas is
# scaled to 0 and its count kept in an annotation (an interrupted build leaves
# the annotations, so a later run can still restore). up: every annotated
# Deployment still at 0 gets its count back; one that an apply has scaled
# already keeps what the apply set. kubectl never reads this script's stdin.
SCALE_SH=$(cat << 'EOF'
set -eu
ns=faults-lab
a=lab-up-replicas-before-build
list=$(kubectl -n "$ns" get deployment -o jsonpath='{range .items[*]}{.metadata.name} {.spec.replicas} {.metadata.annotations.lab-up-replicas-before-build}{"\n"}{end}' < /dev/null)
printf '%s\n' "$list" | while read -r name n saved; do
  [ -n "$name" ] || continue
  case "$1" in
    down)
      [ "${n:-0}" -gt 0 ] || continue
      [ -n "$saved" ] || kubectl -n "$ns" annotate deployment "$name" "$a=$n" < /dev/null > /dev/null
      kubectl -n "$ns" scale deployment "$name" --replicas=0 < /dev/null ;;
    up)
      [ -n "$saved" ] || continue
      [ "${n:-0}" -gt 0 ] || kubectl -n "$ns" scale deployment "$name" --replicas="$saved" < /dev/null
      kubectl -n "$ns" annotate deployment "$name" "$a-" < /dev/null > /dev/null ;;
  esac
done
EOF
)

scale_down() {
  log "scaling every Deployment in $NS to 0; the lab is down until the build ends"
  SCALED=1
  remote_in sh -s down <<< "$SCALE_SH" >&2
}

restore_scale() {
  log "scaling the Deployments back"
  remote_in sh -s up <<< "$SCALE_SH" >&2 || return 1
  SCALED=0
}

# ---- build ------------------------------------------------------------------

BUILT=()          # images built in this invocation
CHECKED=0         # build saw every image on the box in this invocation
DEFER_RESTORE=0   # apply follows build: it scales the Deployments back, with the new images
TAR_FLAGS=(--format gnutar)
if tar --version 2> /dev/null | grep -q bsdtar; then
  TAR_FLAGS+=(--no-xattrs --no-mac-metadata)   # macOS: no AppleDouble or xattr entries
fi

go_vendor() { # go mod vendor in DIR against the file GOPROXY only
  (cd "$1" && GOPROXY="file://$LAB_GOPROXY_DIR" GOSUMDB=off GOWORK=off GOTOOLCHAIN=local GOFLAGS=-mod=mod \
    go mod vendor)
}

# stage_source DIR TREE SHA: DIR becomes TREE's commit SHA with its modules vendored.
stage_source() {
  mkdir -p "$1"
  git -C "$2" archive "$3" | tar -x -C "$1"
  "$REPO/scripts/lab-goproxy-fill.sh" "$LAB_GOPROXY_DIR" "$1/go.sum"
  go_vendor "$1"
}

builder_start() {
  local n=0 err="$WORK/builder.err"
  log "starting pod lab-builder"
  BUILDER=1
  remote kubectl -n "$NS" delete pod lab-builder --ignore-not-found --wait=true >&2
  # The stopped pods hold their share of the quota until they are gone.
  until remote_in kubectl apply -f - < "$REPO/scripts/lab-builder.yaml" >&2 2> "$err"; do
    grep -q 'exceeded quota' "$err" || { cat "$err" >&2; die "could not create pod lab-builder (see above)"; }
    n=$((n + 1))
    [ "$n" -lt 36 ] || { cat "$err" >&2; die "pod lab-builder still does not fit the quota after 3 minutes (see above)"; }
    sleep 5
  done
  remote kubectl -n "$NS" wait --for=condition=Ready pod/lab-builder --timeout=300s >&2
  remote_in kubectl -n "$NS" exec -i lab-builder -c buildkitd -- tee /work/lab-builder.sh \
    < "$REPO/scripts/lab-builder.sh" > /dev/null
}

builder_stop() {
  delete_pod lab-builder
  BUILDER=0
}

# build_one NAME IMAGE CONTEXT [LABEL=VALUE...]: build IMAGE in the pod from
# the directory CONTEXT (Dockerfile at its top) and import it into containerd.
build_one() {
  local name=$1 img=$2 ctx=$3
  shift 3
  log "building $img"
  COPYFILE_DISABLE=1 tar "${TAR_FLAGS[@]}" -c -C "$ctx" . \
    | remote_in kubectl -n "$NS" exec -i lab-builder -c buildkitd -- \
      sh /work/lab-builder.sh build "$name" "docker.io/library/$img" "$@" >&2
  remote kubectl -n "$NS" exec lab-builder -c ctr -- sh /work/lab-builder.sh import "$name" >&2
  BUILT+=("$img")
}

stage_build() {
  local i img todo=() missing=()
  case "$LAB_GOPROXY_DIR" in /*) ;; *) LAB_GOPROXY_DIR="$PWD/$LAB_GOPROXY_DIR" ;; esac
  BUILT=()
  reach
  apply_namespace
  loader_start
  box_ids "$WORK/box-ids.txt" image-loader
  loader_stop
  for i in "${!IMAGES[@]}"; do
    if [ "$REBUILD" = 1 ] || ! on_box "$WORK/box-ids.txt" "${IMAGES[$i]}"; then todo+=("$i"); fi
  done
  if [ "${#todo[@]}" -eq 0 ]; then
    CHECKED=1
    echo "build: all ${#IMAGES[@]} images are already on the box, nothing built (REBUILD=1 builds them again)"
    return 0
  fi
  # Everything that can fail on this machine happens before the lab is stopped.
  for i in "${todo[@]}"; do
    case "$i" in
      11) log "staging manteion-go @ ${MG_SHA:0:7} (atropos-go $ATROPOS_VER)"
          stage_source "$WORK/manteion-stage" "$MANTEION_GO" "$MG_SHA" ;;
      12) log "staging zeus-go @ ${ZG_SHA:0:7}"
          stage_source "$WORK/zeus-stage" "$ZEUS_GO" "$ZG_SHA" ;;
    esac
  done
  scale_down
  builder_start
  for i in "${todo[@]}"; do
    img="${IMAGES[$i]}"
    case "$i" in
      11) build_one manteion "$img" "$WORK/manteion-stage" \
            "org.opencontainers.image.revision=$MG_SHA" "org.faults-lab.atropos-version=$ATROPOS_VER" ;;
      12) build_one zeus "$img" "$WORK/zeus-stage" "org.opencontainers.image.revision=$ZG_SHA" ;;
      *) build_one "${BED_NAMES[$i]}" "$img" "$BED/src/${BED_DIRS[$i]}" ;;
    esac
  done
  box_ids "$WORK/box-ids.txt" lab-builder
  for img in "${IMAGES[@]}"; do
    on_box "$WORK/box-ids.txt" "$img" || missing+=("$img")
  done
  [ "${#missing[@]}" -eq 0 ] || die "not in k3s's containerd after the build: ${missing[*]}"
  builder_stop
  [ "$DEFER_RESTORE" = 1 ] || restore_scale
  CHECKED=1
  echo "build: ${#BUILT[@]} built, $((${#IMAGES[@]} - ${#BUILT[@]})) already on the box"
}

# ---- apply ------------------------------------------------------------------

# With Recreate and no registry, applying a tag the box lacks takes a
# workload down, so apply refuses unless all 13 images are there.
images_on_box() {
  local img missing=()
  if [ "$CHECKED" = 1 ]; then return 0; fi
  loader_start
  box_ids "$WORK/box-ids.txt" image-loader
  loader_stop
  for img in "${IMAGES[@]}"; do
    on_box "$WORK/box-ids.txt" "$img" || missing+=("$img")
  done
  [ "${#missing[@]}" -eq 0 ] \
    || die "refusing to apply: not on the box: ${missing[*]}. Run: scripts/lab-up.sh build"
}

# Deployments and StatefulSets that use an image built in this invocation and
# whose pod template the apply did not change (same tag rebuilt): their pods
# would keep the old image.
RESTART_PY=$(cat << 'EOF'
import json, sys
before, after = (json.load(open(p)) for p in sys.argv[1:3])
sent = set(sys.argv[3:])
def key(o): return "%s/%s" % (o["kind"].lower(), o["metadata"]["name"])
def tmpl(o): return json.dumps(o["spec"]["template"], sort_keys=True)
old = {key(o): tmpl(o) for o in before.get("items", [])}
for o in after.get("items", []):
    spec = o["spec"]["template"]["spec"]
    images = {c.get("image", "") for c in spec.get("containers", []) + spec.get("initContainers", [])}
    if images & sent and old.get(key(o)) == tmpl(o):
        print(key(o))
EOF
)

# kind/name of every rollout to wait for: StatefulSets, Deployments, DaemonSets.
WORKLOADS_PY=$(cat << 'EOF'
import sys, yaml
order = {"StatefulSet": 0, "Deployment": 1, "DaemonSet": 2}
docs = [d for d in yaml.safe_load_all(sys.stdin) if isinstance(d, dict) and d.get("kind") in order]
for d in sorted(docs, key=lambda d: order[d["kind"]]):
    print("%s/%s" % (d["kind"].lower(), d["metadata"]["name"]))
EOF
)

# Runs in the zeus pod's bootstrap container (curl, jq); prints the two facts
# and exits 0 only when both hold.
FACTS_SH=$(cat << 'EOF'
z=http://127.0.0.1:8080
m=http://manteion:8080
ok=0
if ds=$(curl -fsS --connect-timeout 3 --max-time 10 "$z/api/v1/datasets" 2>/dev/null); then
  line=$(printf '%s' "$ds" | jq -r '[.datasets[]? | select(.name == "demo-products" and (.size_bytes // 0) > 0)] | if length > 0 then "ready id=\(.[0].id) size_bytes=\(.[0].size_bytes)" else "" end' 2>/dev/null) || line=
  if [ -n "$line" ]; then
    echo "dataset demo-products in zeus: $line"
  else
    echo "dataset demo-products in zeus: not ready (absent or empty)"; ok=1
  fi
else
  echo "dataset demo-products in zeus: not ready (zeus API unreachable)"; ok=1
fi
code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 10 "$m/api/v1/workflows/demo-browse" 2>/dev/null) || code=000
if [ "$code" = 200 ]; then
  echo "workflow demo-browse in manteion: ready"
else
  echo "workflow demo-browse in manteion: not ready (HTTP $code)"; ok=1
fi
exit $ok
EOF
)

bootstrap_facts() { # prints the facts; status 0 when both hold
  remote_in kubectl -n "$NS" exec -i deploy/zeus -c bootstrap -- sh -s <<< "$FACTS_SH" 2>&1
}

wait_bootstrap() {
  local deadline out
  deadline=$(($(date +%s) + BOOTSTRAP_TIMEOUT))
  log "waiting up to ${BOOTSTRAP_TIMEOUT}s for the zeus bootstrap"
  while :; do
    if out="$(bootstrap_facts)"; then
      printf '%s\n' "$out"
      echo "lab ready: all rollouts done, dataset demo-products and workflow demo-browse in place"
      return 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      printf '%s\n' "$out" >&2
      die "the zeus bootstrap did not finish within ${BOOTSTRAP_TIMEOUT}s (last check above); the lab is NOT ready. See: kubectl -n $NS logs deploy/zeus -c bootstrap"
    fi
    sleep "$BOOTSTRAP_POLL"
  done
}

stage_apply() {
  local rc w restart
  reach
  render_to "$WORK/stack.yaml"
  apply_namespace
  images_on_box
  log "Postgres Secret"
  remote_in sh -s < "$REPO/scripts/lab-pg-secret.sh" || {
    rc=$?
    echo "lab-up: lab-pg-secret.sh failed with exit $rc on the box; nothing else applied" >&2
    exit "$rc"
  }
  # Before the stack: manteion reads it at start-up.
  log "demo edge Secret"
  remote_in sh -s < "$REPO/scripts/lab-demo-secret.sh" || {
    rc=$?
    echo "lab-up: lab-demo-secret.sh failed with exit $rc on the box; the stack was not applied" >&2
    exit "$rc"
  }
  remote kubectl -n "$NS" get deployment,statefulset -o json > "$WORK/before.json"
  log "applying the stack"
  remote_in kubectl apply -f - < "$WORK/stack.yaml"
  # A build in this run left the Deployments at 0: the ones whose manifest
  # sets no replica count get theirs back here, now with the new images.
  if [ "$SCALED" = 1 ]; then restore_scale; fi
  if [ "${#BUILT[@]}" -gt 0 ]; then
    remote kubectl -n "$NS" get deployment,statefulset -o json > "$WORK/after.json"
    restart="$("$PY" -c "$RESTART_PY" "$WORK/before.json" "$WORK/after.json" "${BUILT[@]}")"
    for w in $restart; do
      log "restarting $w (its image was rebuilt under an unchanged tag)"
      remote kubectl -n "$NS" rollout restart "$w"
    done
  fi
  local workloads
  workloads="$("$PY" -c "$WORKLOADS_PY" < "$WORK/stack.yaml")"
  [ -n "$workloads" ] || die "no workloads found in the render"
  for w in $workloads; do
    case "$w" in
      daemonset/*) remote kubectl -n "$NS" rollout status "$w" --timeout=300s ;;
      *) remote kubectl -n "$NS" rollout status "$w" --timeout=600s ;;
    esac
  done
  wait_bootstrap
}

# ---- status -----------------------------------------------------------------

stage_status() {
  local edge
  reach
  remote kubectl -n "$NS" get pods,svc,pvc -o wide
  remote kubectl -n "$NS" describe resourcequota faults-lab-quota
  # By name only: never the Secret's content.
  edge="$(remote kubectl -n "$NS" get secret manteion-demo-edge --ignore-not-found -o name)" \
    || edge="unknown (kubectl failed, see above)"
  echo "demo edge Secret: ${edge:-absent (apply creates it)}"
  echo "bootstrap:"
  bootstrap_facts || echo "(the bootstrap facts above do not both hold; the lab is not ready)"
}

# ---- restore ----------------------------------------------------------------

stage_restore() {
  reach
  delete_pod lab-builder
  restore_scale
}

# ---- main -------------------------------------------------------------------

[ "$#" -ge 1 ] || usage
STAGES=()
for a in "$@"; do
  case "$a" in
    build | tags | render | apply | status | restore) STAGES+=("$a") ;;
    all) STAGES+=(build apply) ;;
    load) die "there is no load stage any more: build puts the images on the box itself" ;;
    -h | --help) usage 0 ;;
    *) echo "lab-up: unknown stage: $a" >&2; usage ;;
  esac
done

need_tags=0 strict=0 need_ssh=0 seen_build=0
for s in "${STAGES[@]}"; do
  case "$s" in
    build) need_tags=1 strict=1 need_ssh=1 seen_build=1 ;;
    tags | render) need_tags=1 ;;
    apply)
      need_tags=1 strict=1 need_ssh=1
      [ "$seen_build" = 0 ] || DEFER_RESTORE=1 ;;
    status | restore) need_ssh=1 ;;
  esac
done
# Fail before a long build, not after it.
[ "$need_ssh" = 0 ] || require_ssh
[ "$need_tags" = 0 ] || compute_tags "$strict"

for s in "${STAGES[@]}"; do
  "stage_$s"
done
