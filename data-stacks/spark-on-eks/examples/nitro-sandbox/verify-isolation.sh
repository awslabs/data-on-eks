#!/usr/bin/env bash
# Show that executors from spark-team-a and spark-team-b share a node but not a kernel.
# Run while both jobs are running.
#
# Each pod prints its kernel boot ID. Pods that share a kernel report the same boot ID.
# A sandboxed executor reports its own boot ID, different from the node and from every
# other executor, and sees virtio disks (vda, vdb, ...) instead of the node's NVMe devices.
# The node debug pod is a plain pod, so it reports the node's boot ID and can count the
# Firecracker processes, one per sandbox.
set -euo pipefail

NAMESPACES=(spark-team-a spark-team-b)
CHECK='echo "  kernel:   $(uname -r)"; echo "  boot_id:  $(cat /proc/sys/kernel/random/boot_id)"; echo "  cpus:     $(nproc)"; echo "  disks:    $(ls /sys/block | tr "\n" " ")"'

nodes=()
for ns in "${NAMESPACES[@]}"; do
  for pod in $(kubectl -n "$ns" get pods -l spark-role=executor --field-selector=status.phase=Running -o name); do
    node=$(kubectl -n "$ns" get "$pod" -o jsonpath='{.spec.nodeName}')
    rc=$(kubectl -n "$ns" get "$pod" -o jsonpath='{.spec.runtimeClassName}')
    echo "$ns/${pod#pod/}  node=$node  runtimeClass=${rc:-none}"
    kubectl -n "$ns" exec "$pod" -- sh -c "$CHECK"
    nodes+=("$node")
  done
done

if [ ${#nodes[@]} -eq 0 ]; then
  echo "No running executors found. Submit both jobs and run this again." >&2
  exit 1
fi

for node in $(printf '%s\n' "${nodes[@]}" | sort -u); do
  echo "node/$node (plain debug pod)"
  pod=$(kubectl debug "node/$node" --profile=sysadmin --image=public.ecr.aws/docker/library/busybox:1.36 -- \
    sh -c "$CHECK; echo \"  sandboxes: \$(cat /host/proc/[0-9]*/comm 2>/dev/null | grep -c '^firecracker\$') Firecracker processes\"" \
    | sed -n 's/^Creating debugging pod \([^ ]*\) .*/\1/p')
  kubectl wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=120s >/dev/null
  kubectl logs "pod/$pod"
  kubectl delete "pod/$pod" --wait=false >/dev/null
done
