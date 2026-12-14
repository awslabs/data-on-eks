#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE=spark-team-a
TF_DIR="${SCRIPT_DIR}/../terraform/spark-k8s-operator"

# ---------- Inputs ----------------------------------------------------

if [[ -z "${S3TABLE_ARN:-}" ]]; then
  echo "ERROR: S3TABLE_ARN is not set."
  echo "       Run the Spark S3 Tables example first (see"
  echo "       analytics/terraform/spark-k8s-operator/examples/s3-tables/)"
  echo "       or create a table bucket with:"
  echo "         aws s3tables create-table-bucket --name <bucket> --region <region>"
  echo "       then export S3TABLE_ARN=\"arn:aws:s3tables:...:bucket/<name>\"."
  exit 1
fi

NAMESPACE_IN_CATALOG="${NAMESPACE_IN_CATALOG:-doeks_namespace}"
TABLE_IN_CATALOG="${TABLE_IN_CATALOG:-employee_s3_table}"

if [[ -z "${AWS_REGION:-}" ]]; then
  AWS_REGION="$(aws configure get region 2>/dev/null || true)"
  AWS_REGION="${AWS_REGION:-us-west-2}"
fi

if [[ -z "${WORKSHOP_BUCKET:-}" ]]; then
  WORKSHOP_BUCKET="$(terraform -chdir="${TF_DIR}" output -raw s3_bucket_id_spark_history_server 2>/dev/null || true)"
fi

if [[ -z "${WORKSHOP_BUCKET}" ]]; then
  echo "ERROR: WORKSHOP_BUCKET is not set and 'terraform output' did not"
  echo "       return a value. Export WORKSHOP_BUCKET=<bucket> or run this"
  echo "       script from a machine where the workshop's Terraform state"
  echo "       is accessible."
  exit 1
fi

# ---------- Preflight -------------------------------------------------

echo "Preflight: verifying the workshop namespace, ServiceAccount, and tools..."
if ! command -v aws >/dev/null 2>&1; then
  echo "ERROR: the aws CLI is required for the Parquet seed step."
  exit 1
fi

if ! kubectl get ns "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: namespace '${NAMESPACE}' not found."
  echo "       Deploy the Spark workshop first:"
  echo "         terraform -chdir=${TF_DIR} apply"
  exit 1
fi

if ! kubectl -n "${NAMESPACE}" get sa "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: ServiceAccount '${NAMESPACE}/${NAMESPACE}' not found."
  echo "       The IRSA-annotated SA is created by analytics/terraform/spark-k8s-operator/spark-team.tf."
  exit 1
fi

echo "  Namespace:        ${NAMESPACE}"
echo "  ServiceAccount:   ${NAMESPACE}"
echo "  S3TABLE_ARN:      ${S3TABLE_ARN}"
echo "  Catalog target:   ${NAMESPACE_IN_CATALOG}.${TABLE_IN_CATALOG}"
echo "  AWS_REGION:       ${AWS_REGION}"
echo "  WORKSHOP_BUCKET:  ${WORKSHOP_BUCKET}"

# ---------- Render + apply the pod + ConfigMap ------------------------

echo ""
echo "Rendering duckdb-pod.yaml and applying to the cluster..."
sed \
  -e "s|__S3TABLE_ARN__|${S3TABLE_ARN}|g" \
  -e "s|__NAMESPACE__|${NAMESPACE_IN_CATALOG}|g" \
  -e "s|__TABLE__|${TABLE_IN_CATALOG}|g" \
  -e "s|__WORKSHOP_BUCKET__|${WORKSHOP_BUCKET}|g" \
  -e "s|__AWS_REGION__|${AWS_REGION}|g" \
  "${SCRIPT_DIR}/duckdb-pod.yaml" \
  | kubectl apply -f -

echo ""
echo "Waiting for the duckdb pod to become Ready (image pull + extension install)..."
kubectl -n "${NAMESPACE}" wait --for=condition=Ready pod/duckdb --timeout=180s

# ---------- Seed the Parquet lookup table (idempotent) ----------------

SEED_KEY="duckdb-lab/level_ratings.parquet"
echo ""
if aws s3api head-object --bucket "${WORKSHOP_BUCKET}" --key "${SEED_KEY}" >/dev/null 2>&1; then
  echo "Parquet seed already present at s3://${WORKSHOP_BUCKET}/${SEED_KEY} — skipping."
else
  echo "Seeding Parquet lookup table at s3://${WORKSHOP_BUCKET}/${SEED_KEY}..."
  kubectl -n "${NAMESPACE}" exec -i duckdb -- /duckdb -c "
    INSTALL httpfs; INSTALL aws;
    LOAD httpfs; LOAD aws;
    CREATE OR REPLACE SECRET aws_creds (
        TYPE s3,
        PROVIDER credential_chain
    );
    COPY (
      SELECT * FROM (VALUES
        ('Junior', 'Entry',         50000, 80000),
        ('Mid',    'Intermediate',  80000, 130000),
        ('Senior', 'Advanced',     130000, 180000),
        ('Exec',   'Leadership',   180000, 250000)
      ) AS t(level, tier_name, min_expected_salary, max_expected_salary)
    ) TO 's3://${WORKSHOP_BUCKET}/${SEED_KEY}' (FORMAT PARQUET);
  "
fi

# ---------- Access instructions ---------------------------------------

echo ""
kubectl -n "${NAMESPACE}" get pod duckdb -o wide

echo ""
echo "DuckDB is ready. Three ways to interact with the pod:"
echo ""
echo "  1. Attach to the pre-initialised REPL (fastest path to a prompt):"
echo "       kubectl attach -n ${NAMESPACE} -it duckdb"
echo ""
echo "  2. Run a workshop query file non-interactively (in-pod path):"
echo "       kubectl exec -n ${NAMESPACE} -i duckdb -- /duckdb -init /etc/duckdb/init.sql \\"
echo "         -c \".read /etc/duckdb/queries/01_count.sql\""
echo ""
echo "  3. Ad-hoc interactive session with the init SQL preloaded:"
echo "       kubectl exec -n ${NAMESPACE} -it duckdb -- /duckdb -init /etc/duckdb/init.sql"
