---
title: Spark Executors in AWS Nitro Sandboxes
sidebar_label: Nitro Sandbox Isolation
sidebar_position: 14
---

# Spark Executors in AWS Nitro Sandboxes

This example runs Spark jobs from two teams on the same nodes, with every executor in its own lightweight virtual machine.

## Why

On a shared EKS cluster, executors from different teams can land on the same node. Every pod on that node shares one Linux kernel. Namespaces, cgroups, seccomp and network policies all depend on that kernel, so one kernel bug or a misconfigured pod can let code in one executor reach the memory, shuffle files and credentials of another.

The usual answer is a node pool or a cluster per team. That works, but it costs idle capacity and isolates per team, not per executor.

[AWS Nitro Sandboxes for Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html) run each pod in its own VM on the AWS Nitro System. A pod opts in with one field, `runtimeClassName: isolated-sandbox`. The pod then gets its own kernel, network stack and disk. Your container image runs unchanged.

## What changes for Spark

Only the executor pod template changes:

| Setting | Why |
| --- | --- |
| `runtimeClassName: isolated-sandbox` | Runs the executor in a sandbox. |
| `automountServiceAccountToken: false` | Keeps the Kubernetes service account token out of the executor. Executors don't need it. |
| `ephemeral-storage` requests and limits | Sizes the VM's writable disk, where shuffle and spill files live. |
| `sandbox.amazonaws.com/*` annotations | Turn off the default per-sandbox network and disk limits, which are far too low for Spark. |

The driver stays a plain pod. It needs the service account token to create executor pods; the executors do not, so the token is turned off for them. A sandbox does not hide the token from the code inside it: if it is mounted, code in the executor can use it against the Kubernetes API with the service account's permissions. For AWS credentials in executors, use EKS Pod Identity, which works in a sandbox and does not need the service account token. The Spark on EKS stack already uses Pod Identity for the team service accounts.

## Prerequisites

- The [Spark on EKS stack](./infra.md) on Kubernetes 1.36 or later, deployed with `enable_eks_auto_mode = true`. Check that `kubectl get runtimeclass isolated-sandbox` finds the RuntimeClass before you submit the jobs.
- The [Kubeflow Spark Operator](https://github.com/kubeflow/spark-operator) (tested with chart 2.4.0), watching the `spark-team-a` and `spark-team-b` namespaces. The stack installs it.
- The `spark-team-a` and `spark-team-b` namespaces and service accounts. The stack creates these.

:::note EKS Auto Mode and Karpenter
With `enable_eks_auto_mode = true`, the sandbox NodePool in this example runs on EKS Auto Mode, which provides the sandbox-capable nodes and the RuntimeClasses. The rest of the stack stays on self-managed Karpenter, and drivers can run on Karpenter nodes. You don't need a custom AMI.
:::

## Deploy

All files are in `data-stacks/spark-on-eks/examples/nitro-sandbox/`.

### 1. Create a NodePool for sandboxed executors

```bash
cd data-stacks/spark-on-eks/examples/nitro-sandbox
kubectl apply -f nodepool-sandbox.yaml
```

The NodePool uses the `spark-auto-mode` NodeClass that the stack creates, which shares the node security group with the Karpenter nodes, so executors can reach a driver on either kind of node. The NodePool is tainted, so only executors that tolerate it land there. Its CPU limit caps it at three `m7g.2xlarge` nodes, so executors from both teams share the same few nodes. Pick single-NUMA instance sizes. Graviton has one thread per core, which suits sandboxes: on instance types with two threads per core, a sandboxed pod gets about half the advertised vCPUs.

### 2. Submit a job for each team

```bash
kubectl apply -f spark-team-a-sandbox.yaml
kubectl apply -f spark-team-b-sandbox.yaml
```

Each file is a SparkPi `SparkApplication` that uses the public `apache/spark:3.5.3-scala2.12-java17-python3-ubuntu` image. The executor section adds a pod template:

```yaml
  executor:
    cores: 1
    instances: 2
    memory: "2g"
    serviceAccount: spark-team-a
    template:
      metadata:
        annotations:
          sandbox.amazonaws.com/ingress-bandwidth: "disabled"
          sandbox.amazonaws.com/egress-bandwidth: "disabled"
          sandbox.amazonaws.com/ingress-packets-per-second: "disabled"
          sandbox.amazonaws.com/egress-packets-per-second: "disabled"
          sandbox.amazonaws.com/overlay-disk-bandwidth: "disabled"
          sandbox.amazonaws.com/overlay-disk-iops: "disabled"
      spec:
        automountServiceAccountToken: false
        runtimeClassName: isolated-sandbox
        nodeSelector:
          NodeGroupType: spark-sandbox
        tolerations:
          - key: spark-sandbox
            operator: Exists
            effect: NoSchedule
        containers:
          - name: spark-kubernetes-executor
            resources:
              requests:
                ephemeral-storage: 10Gi
              limits:
                ephemeral-storage: 10Gi
```

Check that both teams' executors run on the same node:

```bash
kubectl get pods -n spark-team-a -l spark-role=executor -o wide
kubectl get pods -n spark-team-b -l spark-role=executor -o wide
```

### 3. Show the isolation

Run this while both jobs are running:

```bash
./verify-isolation.sh
```

The script prints each executor's kernel boot ID, CPU count and block devices, then starts a plain debug pod on the node and prints the same for the node. Pods that share a kernel report the same boot ID. Output from our test, shortened:

```text
spark-team-a/pythonpi-...-exec-1  node=i-005d04c8ab95c1f2f  runtimeClass=isolated-sandbox
  boot_id:  55e0d503-7c32-4e4f-988a-3252572f2878
  cpus:     1
  disks:    ... vda vdb vdc
spark-team-a/pythonpi-...-exec-2  node=i-005d04c8ab95c1f2f  runtimeClass=isolated-sandbox
  boot_id:  ccade50d-1d7b-40e7-af5a-8e77d9b0dbd9
spark-team-b/pythonpi-...-exec-1  node=i-005d04c8ab95c1f2f  runtimeClass=isolated-sandbox
  boot_id:  34bb2e18-f13a-482e-bfe0-b80d74192690
spark-team-b/pythonpi-...-exec-2  node=i-005d04c8ab95c1f2f  runtimeClass=isolated-sandbox
  boot_id:  289ac2d6-79e7-4bd6-9bbd-fc1609b393dd
node/i-005d04c8ab95c1f2f (plain debug pod)
  boot_id:  50bd80f2-d376-42b6-8545-ca3581263f50
  cpus:     8
  disks:    ... nvme0n1 nvme1n1 zram0
  sandboxes: 4 Firecracker processes
```

All four executors run on one node, but each has its own kernel (five different boot IDs), its own virtual disks instead of the node's NVMe devices, and its own VM, which shows up as one Firecracker process per executor on the node. The kernel version string can be the same inside and outside a sandbox, so compare boot IDs, not `uname -r`.

When both applications show `COMPLETED`, the driver logs show the result:

```bash
kubectl -n spark-team-a logs pyspark-pi-sandbox-driver | grep "Pi is roughly"
```

## Settings that matter

- **Turn off the default sandbox limits.** Each sandbox defaults to 100 Mbps and 1,500 packets per second of network in each direction, and 50 MB/s and 1,500 IOPS on its writable disk. Shuffle-heavy jobs run many times slower with those defaults. The annotations above turn them off.
- **Set `ephemeral-storage`.** It sizes the sandbox's writable disk, where shuffle and spill files live. Without it, the disk has a fixed default size (9.9 GB in our tests), however much the job writes. Sandbox pods also report zero ephemeral storage use to the kubelet, so the kubelet can't evict a pod that fills its disk. Size the limit to your shuffle and spill.
- **Keep the driver plain, and turn off the token for executors.** The driver needs the service account token to create executors. Set `automountServiceAccountToken: false` in the executor template.
- **Use Pod Identity, not IRSA**, for executors that read from Amazon S3.
- **Use single-NUMA instance sizes.** See the [Amazon EKS considerations for Nitro Sandboxes](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html).
- **Leave room for sandbox overhead.** Each sandbox pod uses its memory request plus a fixed overhead from the RuntimeClass, so fewer executors fit on a node than with plain pods.

## Clean up

```bash
kubectl delete -f spark-team-a-sandbox.yaml -f spark-team-b-sandbox.yaml
kubectl delete -f nodepool-sandbox.yaml
```

The NodePool removes its empty nodes after two minutes.
