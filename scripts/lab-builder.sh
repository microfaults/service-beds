#!/bin/sh
# Runs inside pod lab-builder (scripts/lab-builder.yaml); scripts/lab-up.sh
# copies it to /work/lab-builder.sh and calls it through kubectl exec.
#
#   build NAME REF [LABEL=VALUE...]   container buildkitd. The build context
#       is a tar on stdin, with its Dockerfile at the top. Writes the
#       linux/amd64 image REF as the OCI archive /work/NAME.tar.
#   import NAME                       container ctr. Imports /work/NAME.tar
#       into k3s's containerd (namespace k8s.io) and removes the archive.
#
# NAME, REF and the labels come from lab-up.sh and hold no spaces.
set -eu

cmd=${1:-}
[ "$#" -ge 2 ] || { echo "lab-builder: usage: build NAME REF [LABEL=VALUE...] | import NAME" >&2; exit 2; }
name=$2
shift 2

case "$cmd" in
  build)
    ref=$1
    shift
    opts=""
    for label in "$@"; do opts="$opts --opt label:$label"; done
    rm -rf /work/ctx "/work/$name.tar"
    mkdir /work/ctx
    tar -x -C /work/ctx
    # shellcheck disable=SC2086
    buildctl build --progress=plain --frontend dockerfile.v0 \
      --local context=/work/ctx --local dockerfile=/work/ctx \
      --opt platform=linux/amd64 $opts \
      --output "type=oci,dest=/work/$name.tar,name=$ref"
    rm -rf /work/ctx
    ;;
  import)
    ctr -a /run/k3s/containerd/containerd.sock -n k8s.io images import "/work/$name.tar"
    rm -f "/work/$name.tar"
    ;;
  *)
    echo "lab-builder: unknown command: $cmd" >&2
    exit 2
    ;;
esac
