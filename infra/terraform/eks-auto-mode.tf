#---------------------------------------------------------------
# EKS Auto Mode (optional, runs alongside self-managed Karpenter)
#
# The cluster setting itself is compute_config in eks.tf. The built-in node pools stay off, so
# only pods that select and tolerate the spark-auto-mode NodePool use Auto Mode nodes.
#---------------------------------------------------------------

# Lets nodes launched with the custom NodeClass join the cluster
resource "aws_eks_access_entry" "auto_mode_node" {
  count = var.enable_eks_auto_mode ? 1 : 0

  cluster_name  = module.eks.cluster_name
  principal_arn = module.eks.node_iam_role_arn
  type          = "EC2"
}

resource "aws_eks_access_policy_association" "auto_mode_node" {
  count = var.enable_eks_auto_mode ? 1 : 0

  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.auto_mode_node[0].principal_arn
  policy_arn    = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSAutoNodePolicy"

  access_scope {
    type = "cluster"
  }
}

resource "kubectl_manifest" "auto_mode_nodeclass" {
  count = var.enable_eks_auto_mode ? 1 : 0

  yaml_body = templatefile("${path.module}/manifests/eks-auto-mode/nodeclass.yaml", {
    CLUSTER_NAME                 = local.name
    AUTO_MODE_NODE_IAM_ROLE_NAME = module.eks.node_iam_role_name
  })
  wait = true

  depends_on = [aws_eks_access_policy_association.auto_mode_node]
}

resource "kubectl_manifest" "auto_mode_nodepool" {
  count = var.enable_eks_auto_mode ? 1 : 0

  yaml_body = file("${path.module}/manifests/eks-auto-mode/nodepool.yaml")
  wait      = true

  depends_on = [kubectl_manifest.auto_mode_nodeclass]
}
