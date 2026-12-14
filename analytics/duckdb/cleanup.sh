#!/usr/bin/env bash
set -euo pipefail

# Tears down the in-lab DuckDB pod and ConfigMap.
# The spark-team-a namespace, its ServiceAccount, and the IRSA role are
# all managed by Terraform (analytics/terraform/spark-k8s-operator) and
# are removed by `terraform destroy`. This script does NOT touch them.
#
# The Parquet seed written by deploy-duckdb.sh stays in the workshop
# bucket by default (it is ~1 KiB and useful for re-runs). Pass
# --delete-seed to remove it; WORKSHOP_BUCKET must be exported so the
# script knows where to look.

NAMESPACE=spark-team-a
DELETE_SEED=false

for arg in "$@"; do
  case "${arg}" in
    --delete-seed) DELETE_SEED=true ;;
    *)
      echo "Unknown argument: ${arg}"
      echo "Usage: $0 [--delete-seed]"
      exit 1
      ;;
  esac
done

echo "Deleting the duckdb pod..."
kubectl -n "${NAMESPACE}" delete pod duckdb --ignore-not-found

echo ""
echo "Deleting the duckdb-init ConfigMap..."
kubectl -n "${NAMESPACE}" delete configmap duckdb-init --ignore-not-found

if [[ "${DELETE_SEED}" == "true" ]]; then
  if [[ -z "${WORKSHOP_BUCKET:-}" ]]; then
    echo ""
    echo "WARN: --delete-seed requested but WORKSHOP_BUCKET is unset — skipping."
  else
    echo ""
    echo "Deleting the Parquet seed at s3://${WORKSHOP_BUCKET}/duckdb-lab/level_ratings.parquet..."
    aws s3 rm "s3://${WORKSHOP_BUCKET}/duckdb-lab/level_ratings.parquet" || true
  fi
fi

echo ""
echo "DuckDB lab resources removed. The spark-team-a namespace,"
echo "ServiceAccount, and IRSA role remain (Terraform-managed). Run"
echo "'terraform destroy' in analytics/terraform/spark-k8s-operator/"
echo "to tear down the whole workshop."
