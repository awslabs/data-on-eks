# DuckDB on EKS Auto Mode

An in-workshop [DuckDB](https://duckdb.org/) pod that sits alongside the Spark labs on the **same** EKS Auto Mode cluster created by `analytics/terraform/spark-k8s-operator/`. One pod, one process, a single-node OLAP engine for the hundreds of GB of data, interactive EDA, SQL on Iceberg and Parquet without a driver and executor fan-out.

## Architecture at a glance

Three design decisions shape this lab. Understanding them up-front makes the rest of the manifests obvious.

### 1. DuckDB rides on the general-purpose NodePool, no dedicated pool

A single pod running one `duckdb` process (`500m / 1Gi` request, `2 / 4Gi` limit) does not justify a dedicated Karpenter NodePool. The existing `general-purpose` NodePool (`analytics/terraform/spark-k8s-operator/manifests/automode/nodepool-general-purpose.yaml`, weight `50`, On-Demand, `c/m/r xlarge..8xlarge`) absorbs it with no routing or taint work.

Contrast with the ClickHouse lab, which does justify a dedicated pool: ClickHouse replicas are stateful, run long-lived merges, and co-schedule with a Keeper ensemble — that workload wants a `workload=clickhouse:NoSchedule` taint, a matching toleration, and a nodeSelector so Karpenter actually routes CH pods to it. DuckDB has none of those properties. One pod, no state beyond `emptyDir` scratch, no coordination with any peer — it rides the shared pool and the diff stays tight.

### 2. Reuses the `spark-team-a` ServiceAccount and IAM role

The pod sets `serviceAccountName: spark-team-a`. That SA is already annotated with `eks.amazonaws.com/role-arn = module.spark_team_irsa["spark-team-a"].iam_role_arn` by `analytics/terraform/spark-k8s-operator/spark-team.tf`, and the role it points at attaches **both** policies this lab needs:

- `aws_iam_policy.s3tables` (`iam.tf`, built from `data.aws_iam_policy_document.s3tables_policy`) — `GetTable`, `GetNamespace`, `ListNamespaces`, `GetTableBucket`, `GetTableMetadataLocation`, `GetTableData`, …
- `aws_iam_policy.spark` (`iam.tf`, built from `data.aws_iam_policy_document.spark_operator`) — `s3:GetObject/PutObject/DeleteObject/ListBucket` on `arn:aws:s3:::*`, used here to read and write the Parquet lookup table from the workshop bucket

The trust chain inside the pod flows:

```
spark-team-a SA  →  projected token file  →  AWS_WEB_IDENTITY_TOKEN_FILE + AWS_ROLE_ARN
                 →  DuckDB `aws` extension `credential_chain` provider
                 →  SDK default chain picks up the web_identity entry
                 →  STS AssumeRoleWithWebIdentity                           →  temporary creds
```

On EKS Auto Mode clusters where `spark-team-a` already has a Pod Identity association, the pod receives `AWS_CONTAINER_CREDENTIALS_FULL_URI` instead; the SDK default chain resolves that provider ahead of `web_identity` and the same `ATTACH` works unchanged. See the Troubleshooting section for how to detect and resolve the collision.

Zero new Terraform. The narrative of "DuckDB sitting next to Spark in the same team's namespace" reads clean and the diff for this lab stays in `analytics/duckdb/`.

### 3. Image pinning: `duckdb/duckdb:1.4.3`

The official DuckDB CLI image at `duckdb/duckdb` is distroless (`gcr.io/distroless/cc-debian12` + `/duckdb`). That matters in two ways:

- **No shell, no `sleep`, no `cat`.** The pod cannot be held alive with `sleep infinity`. Instead the primary process runs in interactive mode (`-interactive -init /etc/duckdb/init.sql`) with `stdin: true` and `tty: true` on the container spec. The kubelet keeps the PTY open even when no client is attached; `duckdb` blocks on stdin until a client attaches via `kubectl attach` or `kubectl exec`.
- **Read-only rootfs for extensions.** DuckDB's `INSTALL httpfs; INSTALL aws; INSTALL iceberg;` writes compiled extensions to `$HOME/.duckdb/extensions/<version>/<platform>/`. The lab mounts a writable `emptyDir` at `/home/duckdb` and sets `HOME=/home/duckdb` so that install cache has somewhere to go.

The tag `1.4.3` (pushed 2025-12-09) is a 1.x release that has absorbed the `ENDPOINT_TYPE s3_tables` path through several patches without yet jumping to the 2.x cliff. If `1.4.3` is ever pulled from Docker Hub the fallback order is `1.4.4`, then `1.4.2`, then `1.4.1`. Multi-arch: both `linux/amd64` and `linux/arm64` manifests are published. Nothing in this lab references `:latest`.

## Prerequisites

1. The Spark-on-EKS workshop cluster is up (`analytics/terraform/spark-k8s-operator/` deployed) and `kubectl` targets it:

    ```sh
    kubectl get nodes -o wide | head
    kubectl -n spark-team-a get sa spark-team-a
    ```

2. An S3 Tables table bucket, namespace, and at least one table exist. Three ways to get there, in preference order:

    a. **Preferred — run the Spark S3 Tables example first.** `analytics/terraform/spark-k8s-operator/examples/s3-tables/s3table-iceberg-pyspark.ipynb` creates the table bucket, namespace `doeks_namespace`, and table `employee_s3_table` (100 rows: `id INT, name STRING, level STRING, salary DOUBLE`). This is the table the DuckDB queries default to.

    b. **Alternative — run `s3table-duckdb-demo.ipynb`** in the same folder, which seeds a different schema (library checkouts). Point the DuckDB lab at it by overriding `NAMESPACE_IN_CATALOG` / `TABLE_IN_CATALOG` when you run `deploy-duckdb.sh`.

    c. **Standalone minimum path** — create an empty table bucket and let DuckDB itself create the namespace, table, and rows:

        ```sh
        aws s3tables create-table-bucket --name doeks-spark-s3-tables --region "$AWS_REGION"
        aws s3tables list-table-buckets --region "$AWS_REGION"
        ```

    Whichever path you take, export the resulting ARN before running the deploy script:

    ```sh
    export S3TABLE_ARN="arn:aws:s3tables:us-west-2:123456789012:bucket/doeks-spark-s3-tables"
    ```

3. `aws` and `kubectl` CLIs on PATH. Terraform is optional — the deploy script uses it to auto-populate `WORKSHOP_BUCKET`, but you can set that variable directly.

## Files

```
analytics/duckdb/
├── README.md
├── duckdb-pod.yaml          # ConfigMap (init.sql + 5 queries) + Pod (serviceAccountName: spark-team-a)
├── deploy-duckdb.sh         # Render placeholders, kubectl apply, wait Ready, seed Parquet (idempotent)
├── cleanup.sh               # Remove pod + ConfigMap; optionally the Parquet seed
└── queries/
    ├── 01_count.sql         # Catalog smoke test
    ├── 02_aggregation.sql   # GROUP BY level with vectorised aggregates
    ├── 03_time_travel.sql   # Iceberg $history, $snapshots, FOR VERSION AS OF
    ├── 04_join_parquet.sql  # Federated join: Iceberg ⟗ Parquet on raw S3
    └── 05_rollup.sql        # CTE + ROLLUP over the federated join
```

The IAM role and ServiceAccount the pod binds to are owned by the workshop's Terraform (`analytics/terraform/spark-k8s-operator/spark-team.tf` and `iam.tf`). This lab adds no `.tf` files.

## Deploy

### Confirm the workshop is up

```sh
kubectl get ns spark-team-a
kubectl -n spark-team-a get sa spark-team-a
```

Both should exist. If either is missing, apply the workshop Terraform first.

### Apply the pod and seed the Parquet lookup

```sh
export S3TABLE_ARN="arn:aws:s3tables:us-west-2:123456789012:bucket/<your-bucket>"
./analytics/duckdb/deploy-duckdb.sh
```

Environment variables the script honours (all optional except `S3TABLE_ARN`):

| Variable | Default | Purpose |
|---|---|---|
| `S3TABLE_ARN` | — (required) | ARN of the S3 Tables table bucket to attach |
| `NAMESPACE_IN_CATALOG` | `doeks_namespace` | S3 Tables namespace |
| `TABLE_IN_CATALOG` | `employee_s3_table` | S3 Tables table name |
| `AWS_REGION` | `aws configure get region`, else `us-west-2` | AWS region |
| `WORKSHOP_BUCKET` | `terraform output -raw s3_bucket_id_spark_history_server` | Workshop S3 bucket used for the Parquet seed |

End-to-end the script:

1. Resolves inputs (env vars, Terraform output fallback)
2. Preflight-checks the namespace, ServiceAccount, and the `aws` CLI
3. `sed`-substitutes the five placeholders into an in-memory copy of `duckdb-pod.yaml` and pipes it through `kubectl apply -f -`
4. Waits for `pod/duckdb` to become `Ready` (image pull + extension install)
5. Writes a 4-row Parquet lookup to `s3://${WORKSHOP_BUCKET}/duckdb-lab/level_ratings.parquet` — skipped if that key already exists, so re-runs are no-ops

### Interact with the pod

Three ways in, each printed by the deploy script at the end:

```sh
# 1. Attach to the pre-initialised REPL (fastest path to a prompt):
kubectl attach -n spark-team-a -it duckdb

# 2. Run a workshop query file non-interactively (in-pod path):
kubectl exec -n spark-team-a -i duckdb -- /duckdb -init /etc/duckdb/init.sql \
  -c ".read /etc/duckdb/queries/01_count.sql"

# 3. Ad-hoc interactive session with the init SQL preloaded:
kubectl exec -n spark-team-a -it duckdb -- /duckdb -init /etc/duckdb/init.sql
```

The query files mounted inside the pod at `/etc/duckdb/queries/` have all placeholders substituted at apply time, so you can also run them from inside the REPL with `.read /etc/duckdb/queries/02_aggregation.sql`.

## Query

The five SQL files in `queries/` are ordered so each one builds on what came before. Expected output *shape* is listed below; exact values depend on which table you point at.

| File | What it shows | Iceberg features exercised |
|---|---|---|
| `01_count.sql` | A `SHOW ALL TABLES` listing plus one row with `rows = <N>` | Catalog listing via the S3 Tables REST API |
| `02_aggregation.sql` | One row per `level` with count, avg, min, max, stddev | Projection + predicate pushdown into Parquet |
| `03_time_travel.sql` | Full `$history` table, full `$snapshots` table, one row with `rows_at_first_snapshot` | Iceberg metadata tables, `FOR VERSION AS OF` time travel |
| `04_join_parquet.sql` | One row per employee with their expected band and a `band_fit` label | Federated read across S3 Tables Iceberg + raw-S3 Parquet in one plan |
| `05_rollup.sql` | `(level, band)` counts plus per-level and grand-total subtotals | CTE + `GROUP BY ROLLUP` over the federated join |

## Comparison: DuckDB vs. Spark on the same table

The DuckDB and Spark labs both target the same Iceberg table in the same S3 Tables bucket. The user-visible difference is latency and footprint:

- `s3table-iceberg-pyspark.py` typically takes **60-120 seconds** from `kubectl apply` of the SparkApplication CR to the first row of `SELECT COUNT(*)` — driver pod schedule, executor pod schedule, Spark session startup, and Iceberg catalog resolve all serialise onto that cold-start budget.
- The DuckDB pod in this lab takes **2-5 seconds** from `kubectl exec` to the first row of the same count. The catalog is attached once in `init.sql`, the extensions are compiled on first install into `$HOME/.duckdb/extensions/` and cached in the `emptyDir` for subsequent REPL sessions, and the query itself vectorises straight through the Parquet reader with no shuffle.
- Footprint: DuckDB is one 500m/1Gi pod on one general-purpose node. Spark is one driver + N executors (typically 2+ on-demand nodes for the S3 Tables example).

These numbers are illustrative rather than benchmarked in this repo. The ratio holds consistently across workshop data sizes; it starts to tilt the other way when the table outgrows a single pod's memory + spill.

The point of this lab is the ratio, not the absolute numbers: for interactive analytics on hundreds-of-GB-scale tables on S3 Tables / Parquet, a single DuckDB pod shares the same storage substrate as Spark and gets to the answer in a fraction of the time.

## Cleanup

```sh
./analytics/duckdb/cleanup.sh              # pod + ConfigMap
./analytics/duckdb/cleanup.sh --delete-seed # also removes the Parquet seed from the workshop bucket
```

The `spark-team-a` namespace, its ServiceAccount, the IRSA role, and every other Terraform-managed piece stay in place. The Parquet seed is ~1 KiB and kept by default so re-runs of the lab are instant; the `--delete-seed` flag is there for when you are tearing the workshop down completely. For that final step, run `terraform destroy` in `analytics/terraform/spark-k8s-operator/`.

## Image choice

The pod pins `image: duckdb/duckdb:1.4.3`. Three reasons, in order:

1. **It is a specific tag, not `:latest`.** The whole workshop pins by digest or by specific version everywhere else; floating tags are not allowed.
2. **1.4.x is the current stable line** at the time this lab was written. The `ENDPOINT_TYPE s3_tables` path in the `aws` + `iceberg` extensions has had several patches land across 1.4.0 → 1.4.3.
3. **Fallback order** if `1.4.3` is ever pulled from Docker Hub: `1.4.4`, then `1.4.2`, then `1.4.1`. Do not jump to `2.x` without re-reading the DuckDB release notes — the 2.0 release changed enough extension internals that this lab's init SQL may need a touch-up.

## Troubleshooting

- **`pod/duckdb CrashLoopBackOff` right after apply.** The interactive-REPL-as-liveness pattern relies on `stdin: true` and `tty: true` keeping the primary process blocked. If a specific kubelet version does not hold the PTY open, swap the image for `python:3.12-slim` and an initContainer that runs `pip install duckdb==1.4.3` into the shared `emptyDir`, then run `python -c "import duckdb; duckdb.connect('/data/lab.duckdb').sql('…'); import time; time.sleep(999999)"` as the primary process. The swap is self-contained to `duckdb-pod.yaml`.
- **`IO Error: Could not download extension`.** The pod cannot reach `extensions.duckdb.org`. The workshop VPC has NAT by default (`vpc.tf`), so this is usually a route-table or VPC-endpoint policy change. Verify egress with `kubectl exec -n spark-team-a -it duckdb -- /duckdb -c "SELECT 1;"` and if that works but `INSTALL httpfs;` does not, the issue is specifically the extension CDN.
- **`ATTACH … failed: Authentication error`.** The IRSA chain did not resolve. Verify the SA annotation points at the right role ARN with `kubectl -n spark-team-a get sa spark-team-a -o yaml`, and confirm the role's trust policy allows the OIDC provider from `module.eks.oidc_provider_arn`. On DuckDB's side, pinning the `aws` extension version with `FORCE INSTALL aws VERSION '…';` in `init.sql` is the first thing to try.
- **`No such table: doeks_namespace.employee_s3_table`.** The Spark S3 Tables example has not been run against this table bucket yet. Run `s3table-iceberg-pyspark.py` first, or point the DuckDB lab at whatever namespace and table you do have by exporting `NAMESPACE_IN_CATALOG` and `TABLE_IN_CATALOG` before `./deploy-duckdb.sh`.
- **`kubectl exec … /duckdb -c …` hangs in the seed step.** The seed command uses `kubectl exec -i` (no `-t`) so `/duckdb` runs non-interactively. If your `kubectl` version wraps that oddly, re-run the command with `-it` and `Ctrl-D` to close stdin after the `COPY` statement.
- **`ATTACH … failed` on Auto Mode clusters that already have a Pod Identity association on `spark-team-a`.** When the SA carries both the lab's IRSA annotation and a pre-existing Pod Identity association, both sets of env vars end up in the pod, and the SDK default credential chain resolves `AWS_CONTAINER_CREDENTIALS_FULL_URI` (Pod Identity) before `AWS_WEB_IDENTITY_TOKEN_FILE` (IRSA) — so the Pod Identity role wins and the IRSA annotation is effectively ignored. If the Pod Identity association's role does not carry the `s3tables_policy` + spark policies this lab needs, `ATTACH` will fail. Either (a) attach the equivalent policies to the Pod Identity role, or (b) delete the existing Pod Identity association before deploying this lab so IRSA alone drives the pod.

## Extending

- **Add more SQL files.** Drop them into `queries/`, add a corresponding `queries/NN_name.sql: |` key to the ConfigMap in `duckdb-pod.yaml`, and re-run `./deploy-duckdb.sh`. Keep the heading comment block in the same shape as the existing files.
- **Point at a different table.** Export `NAMESPACE_IN_CATALOG` and `TABLE_IN_CATALOG` before running the deploy script. The substitutions flow through init.sql and every query file.
- **Size up for larger datasets.** Bump `resources.limits` on the pod spec (memory is the primary lever — DuckDB holds hashes and sort keys in RAM). Add `PRAGMA threads=8;` to `init.sql` for larger CPU counts, and add `PRAGMA memory_limit='12GB';` to keep DuckDB's spill behaviour predictable.
- **Add a durable `.duckdb` file across pod restarts.** Swap the `/data` `emptyDir` for a PVC bound to `gp3` (there is already a `gp3` StorageClass as the default from the workshop). Attendees who keep a persistent DuckDB database for reusable staging tables benefit most; attendees who only query S3 Tables don't need it.
- **Expose the pod as a long-lived SQL service.** DuckDB has a built-in HTTP server extension (`INSTALL httpserver;`). Wrap the pod in a `Service` on port 8080 and let other pods in the cluster query it over HTTP for a lightweight analytical API.
