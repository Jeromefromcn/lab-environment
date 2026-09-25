#!/bin/bash
# Imports local ops-lab images into vps-oracle2's k3s containerd (the lab's
# node). Usage: scripts/push-to-k3s.sh ops-lab/customers-service:<tag> ...
# Uses `k3s ctr`, not plain `ctr` — on oracle2 plain ctr is docker's
# containerd, a different store.
set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: $0 <image:tag>..." >&2
  exit 1
fi

for image in "$@"; do
  case "$image" in
    *:dev|*:latest) echo "error: refusing mutable tag '$image'" >&2; exit 1 ;;
  esac
  echo "Importing $image"
  docker save "$image" | ssh vps-oracle2 'sudo k3s ctr -n k8s.io images import -'
done

ssh vps-oracle2 'sudo k3s ctr -n k8s.io images ls -q' | grep -F -f <(printf '%s\n' "$@")
