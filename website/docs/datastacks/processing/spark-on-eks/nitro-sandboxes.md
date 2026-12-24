---
title: Spark on EKS with AWS Nitro Sandboxes
hide_title: true
sidebar_label: AWS Nitro Sandboxes
sidebar_position: 0.5
---

import ThemedImage from '@theme/ThemedImage';
import useBaseUrl from '@docusaurus/useBaseUrl';
import NitroSandboxAudience from '@site/src/components/NitroSandboxAudience/NitroSandboxAudience';

<h1>Spark on EKS with AWS Nitro Sandboxes</h1>

When teams share an EKS cluster, their Spark jobs often share nodes, and every pod on a node shares one Linux kernel. If a compromised job exploits a bug in that kernel, it can reach another team's data.

**AWS Nitro Sandboxes close that gap.** Each Spark executor runs in its own lightweight virtual machine with its own kernel, so teams can keep sharing nodes without sharing a kernel. You turn it on in the executor's pod template, and your container image stays the same.

This page explains who needs this and how it works, then walks you through running Spark jobs from two teams side by side on the same nodes.

## Who needs this

Nitro Sandboxes are for clusters where Spark jobs share nodes but don't fully trust each other.

<NitroSandboxAudience />

## The problem: one kernel for every pod

On a shared EKS cluster, executors from different teams can land on the same node. Every pod on that node shares one Linux kernel. Namespaces, cgroups, seccomp and network policies all depend on that kernel, so one kernel bug or a misconfigured pod can let code in one executor reach the memory, shuffle files and credentials of another.

<ThemedImage
  alt="An Amazon EC2 instance in an EKS cluster runs Spark executors from team A and team B on one shared Linux kernel. A compromised team A job uses a kernel bug or container escape to reach the memory, shuffle files and credentials of team B."
  sources={{
    light: useBaseUrl('/img/architecture/nitro-sandbox-problem-light.svg'),
    dark: useBaseUrl('/img/architecture/nitro-sandbox-problem-dark.svg'),
  }}
/>

The usual answer is a node pool or a cluster per team. That works, but it costs idle capacity and isolates per team, not per executor.

## How Nitro Sandboxes solve it

[AWS Nitro Sandboxes for Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html) run each pod in its own VM on the AWS Nitro System. A pod opts in with one field, `runtimeClassName: isolated-sandbox`. The pod then gets its own kernel, network stack and disk. Your container image runs unchanged.

<ThemedImage
  alt="Two EC2 nodes, each running one executor from team A and one from team B. Every executor is in its own Nitro Sandbox with its own Linux kernel, network, disk and memory. The AWS Nitro Hypervisor sits below the node kernel and the sandboxes and isolates them. The drivers run as regular pods on another node."
  sources={{
    light: useBaseUrl('/img/architecture/nitro-sandbox-architecture-light.svg'),
    dark: useBaseUrl('/img/architecture/nitro-sandbox-architecture-dark.svg'),
  }}
/>

In the diagram, each row is a node and each color is a team:

- **Both teams run on both nodes.** Kubernetes schedules sandboxed executors like any other pods. The diagram spreads them over two nodes; in a small test, all four can fit on one.
- **No kernel is shared.** Each executor has its own kernel, and the node has another. If code breaks out of its container, it is still inside its own sandbox.
- **The boundary is below Linux.** The AWS Nitro Hypervisor isolates memory and CPU between sandboxes, so the boundary doesn't depend on the node's kernel.
- **Drivers stay regular pods.** They start the executors and run on any other node in the cluster.

## What a sandbox does and doesn't protect

A sandbox closes the shared-kernel gap. It doesn't replace the other controls that a shared cluster needs:

| Risk | Does the sandbox stop it? | What else you need |
| --- | --- | --- |
| Code escapes its container to reach the node or another team's executor | Yes | |
| A pod uses the Kubernetes API to reach another team's resources | No | RBAC limited to each team's namespace |
| A pod connects to another team's pods over the network | No | Network policies |
| A job reads another team's data in Amazon S3 | No | A separate, least-privilege Pod Identity role for each team |
| Someone submits a pod without a sandbox, or with unsafe settings | No | Limits on who can create pods, and an admission policy that requires the RuntimeClass |
| A node administrator reads a job's data | No, not in the isolated mode used here | [Confidential mode](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-confidential-setup.html) with AWS KMS attestation, which this example doesn't cover |

:::caution[Before you share a cluster between teams]
To keep the examples simple, the Spark on EKS stack gives each team's service account permissions across the whole cluster, and gives every Spark team the same Amazon S3 access. Before you rely on this setup to separate teams, limit each team to its own namespace and its own data.
:::

:::info[Regulated workloads]
Nitro Sandboxes are one security control, not a compliance certification. AWS guidance says that [separate clusters may still be necessary](https://docs.aws.amazon.com/eks/latest/best-practices/tenant-isolation.html) in highly regulated industries. Review the design with your security and compliance teams, and read the [Nitro Sandboxes security model](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-security-model.html).
:::

## How to use it

1. **Turn on EKS Auto Mode** in the Spark on EKS stack. It provides the sandbox-capable nodes. See [Prerequisites](#prerequisites).
2. **Add the sandbox settings** to the executor in your SparkApplication. See [What changes for Spark](#what-changes-for-spark).
3. **Run the jobs and check the isolation.** The [example](#deploy) does this for two teams.

## What changes for Spark

Only the executor pod template changes:

| Setting | Why |
| --- | --- |
| `runtimeClassName: isolated-sandbox` | Runs the executor in a sandbox. |
| `automountServiceAccountToken: false` | Keeps the Kubernetes service account token out of the executor. Executors don't need it. |
| `ephemeral-storage` requests and limits | Sizes the VM's writable disk, where shuffle and spill files live. |
| `sandbox.amazonaws.com/*` annotations | Turn off the default per-sandbox network and disk limits, which are far too low for Spark. |

The driver stays a plain pod. It needs the service account token to create executor pods; the executors do not, so the token is turned off for them. A sandbox does not hide the token from the code inside it: if it is mounted, code in the executor can use it against the Kubernetes API with the service account's permissions. For AWS credentials in executors, use EKS Pod Identity, which works in a sandbox and does not need the service account token. The Spark on EKS stack already uses Pod Identity for the team service accounts.

## Shuffle storage

Pods on a node can still share one EBS volume for shuffle, even when they belong to different teams. Each sandbox gets its own virtual disk on that volume, so an executor sees only its own shuffle files. The volume's IOPS, throughput and capacity are still shared, so a heavy shuffle in one job can slow down the others.

| Option | Use it when | How to set it up |
| --- | --- | --- |
| **Shared EBS volume** (this example) | Cost matters more than steady shuffle speed | Nothing extra. Size each pod's share with `ephemeral-storage`. |
| **Local NVMe SSD** | Jobs shuffle heavily | Use instance types with NVMe, such as `m7gd.2xlarge`, in the NodePool. EKS Auto Mode [uses the NVMe disks for scratch space](https://docs.aws.amazon.com/eks/latest/userguide/automode-learn-instances.html) when they are at least as large as `ephemeralStorage.size` in the NodeClass (200Gi in this stack). Pods on the node share the disks. |
| **One EBS volume per executor** | Each executor needs its own disk performance | Use [dynamic PVCs](./ebs-pvc-storage.md) with a StorageClass for the EKS Auto Mode provisioner, [`ebs.csi.eks.amazonaws.com`](https://docs.aws.amazon.com/eks/latest/userguide/create-storage-class.html). The stack's `gp3` StorageClass uses a different provisioner. |

Two setups from regular nodes don't carry over. The [EC2 Instance Store CSI driver](https://docs.aws.amazon.com/eks/latest/userguide/lis-csi.html), which creates an NVMe volume for each pod, doesn't work with EKS Auto Mode. A `hostPath` volume, as used in the [EBS node storage](./ebs-node-storage.md) and [NVMe storage](./nvme-storage.md) examples, [points to the sandbox's own filesystem](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-limitations.html) and not the node's.

## Prerequisites

- The [Spark on EKS stack](./infra.md) on Kubernetes 1.36 or later, deployed with [`enable_eks_auto_mode = true`](./infra.md#eks-auto-mode-optional). Check that `kubectl get runtimeclass isolated-sandbox` finds the RuntimeClass before you submit the jobs.
- The [Kubeflow Spark Operator](https://github.com/kubeflow/spark-operator) (tested with chart 2.4.0), watching the `spark-team-a` and `spark-team-b` namespaces. The stack installs it.
- The `spark-team-a` and `spark-team-b` namespaces and service accounts. The stack creates these.

:::note[EKS Auto Mode and Karpenter]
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

Run this while both jobs are running. They finish about five minutes after you submit them, including the time to start a node:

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
kubectl get sparkapplications -A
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
