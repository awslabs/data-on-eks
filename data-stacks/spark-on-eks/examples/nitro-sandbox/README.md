# Spark executors in AWS Nitro Sandboxes

Runs SparkPi for `spark-team-a` and `spark-team-b` on the same nodes, with every executor in its own Nitro Sandbox VM.

| File | What it does |
| --- | --- |
| `nodepool-sandbox.yaml` | EKS Auto Mode NodePool on the `spark-auto-mode` NodeClass, capped at three `m7g.2xlarge` nodes |
| `spark-team-a-sandbox.yaml`, `spark-team-b-sandbox.yaml` | SparkApplications whose executor pod template sets `runtimeClassName: isolated-sandbox` |
| `verify-isolation.sh` | Shows that executors on the same node each have their own kernel |

Prerequisite: deploy the Spark on EKS stack with `enable_eks_auto_mode = true` in `terraform/data-stack.tfvars`, and check that `kubectl get runtimeclass isolated-sandbox` finds the RuntimeClass.

** Please see [our website](https://awslabs.github.io/data-on-eks/docs/datastacks/processing/spark-on-eks/nitro-sandboxes) for details on how to use this example **
