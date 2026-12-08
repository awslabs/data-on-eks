locals {
  # Each job namespace must belong to exactly one release, or two controllers reconcile the same
  # apps. One controller reads each namespace through one pod watch, which falls behind at about
  # 4,500 pod events/s (EKS-SCALE-TEST.md section 6.4).
  spark_operator_job_namespaces = {
    spark-operator   = ["spark-team-a", "spark-team-b", "spark-team-c"]
    spark-operator-2 = ["spark-team-d", "spark-team-e", "spark-team-f"]
  }

  spark_operator_values = {
    for release, namespaces in local.spark_operator_job_namespaces : release => yamldecode(templatefile("${path.module}/helm-values/spark-operator.yaml", {
      enable_ipv6    = var.enable_ipv6
      job_namespaces = namespaces
    }))
  }
}

resource "kubectl_manifest" "spark_operator" {
  yaml_body = templatefile("${path.module}/argocd-applications/spark-operator.yaml", {
    name             = "spark-operator"
    skip_crds        = false
    user_values_yaml = indent(8, yamlencode(local.spark_operator_values["spark-operator"]))
  })

  depends_on = [
    helm_release.argocd,
    module.spark_history_server_irsa,
    # The controller stops if the submitter is not ready within submitter.startupTimeout (5m).
    kubectl_manifest.spark_submitter,
  ]
}

resource "kubectl_manifest" "spark_operator_2" {
  yaml_body = templatefile("${path.module}/argocd-applications/spark-operator.yaml", {
    name             = "spark-operator-2"
    skip_crds        = true
    user_values_yaml = indent(8, yamlencode(local.spark_operator_values["spark-operator-2"]))
  })

  depends_on = [kubectl_manifest.spark_operator]
}
