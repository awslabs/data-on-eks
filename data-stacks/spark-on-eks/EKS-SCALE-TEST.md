# EKS scale test with Spark workloads

This document tells you how to run the EKS scale test on the cluster of this stack, what to
monitor during a run, and what the tests have shown so far.

## 1. Goal and method

The test measures how the EKS control plane and the cluster add-ons behave under a high pod
churn rate and a high node count. The target is about 10,000 nodes in one Availability Zone.

Spark applications create the load. Each application is a fixed unit of load:

| Unit | Value |
| --- | --- |
| Pods | 31 (1 driver, 30 executors, 1 core and 4 GiB + 1 GiB each) |
| CPU | 31 vCPU. The pods of one application can run on more than one node |
| Runtime | about 3.5 minutes on r8g.8xlarge, about 5.2 minutes on r6g.4xlarge (TPC-DS SF30, queries `q4`, `q24a`, `q24b`, `q67`, 1 iteration) |

The submission rate sets the load:

```
pod creates/s    = rate (apps/min) x 31 / 60
concurrent pods  = rate (apps/min) x runtime (min) x 31
```

The load generator has these parts. They are not the system under test, but they must stay
healthy, or the load is not what you expect:

| Part | Setting |
| --- | --- |
| Locust (`benchmarks/spark-operator-benchmarks/locustfile.py`) | Creates SparkApplications at a fixed rate. Each application has `timeToLiveSeconds: 300` |
| Spark Operator (chart 2.6.0) | 1 controller, 8 CPU, 16 GiB, 100 workers, API client 2,000 QPS (burst 4,000), work queue rate limiter 1,000 QPS (bucket 10,000), on NodePool `spark-operator`. Feature gate `RestSubmitter` |
| REST submitter (namespace `spark-submitter`) | 3 replicas, 24 submission slots each, on NodePool `spark-operator`. Runs `spark-submit` for the operator |
| Static NodePool `tpcds-static` | r6g, r7g and r8g in 4xlarge, 8xlarge and 12xlarge, and r8gd.8xlarge. On-demand, one zone (`topology.k8s.aws/zone-id`), 40 GiB gp3 root volume |
| TPC-DS data | S3, prefixes `c01` to `c50` (section 2.3) |
| Monitor scripts | `scripts/load-test-monitor.py`, `scripts/load-test-scale-down.py` |

## 2. One-time preparation

### 2.1 Set the results bucket

The bucket name changes on each deployment. Set it in each shell that you use:

```bash
B=$(terraform -chdir=terraform output -raw s3_bucket_id_spark_history_server); echo "B=$B"
DATA=<tpcds-data-bucket>
```

Locust stops at startup if `--results-bucket` is empty.

### 2.2 Prepare the TPC-DS data

The application reads `s3a://$DATA/cNN/tpcds/sf30/`, with `cNN` from `c01` to `c50`. Locust
spreads the applications over these prefixes, so that the S3 request load is spread too.

Turn on S3 request metrics on the data bucket, so that you can see throttling (section 4.4):

```bash
aws s3api put-bucket-metrics-configuration --bucket "$DATA" \
  --id EntireBucket --metrics-configuration '{"Id":"EntireBucket"}'
```

Before a run with thousands of applications, ask AWS Support to pre-partition the data bucket on
the `cNN/` prefixes, and the logs bucket on the results and log prefixes. Section 6.4 gives the
request rates.

### 2.3 Check the quotas

Each static node has a 40 GiB gp3 root volume, and the gp3 storage quota is for each Region.

| Static nodes | gp3 for the static nodes | vCPU (all 4xlarge to all 12xlarge) |
| --- | --- | --- |
| 1,000 | about 39 TiB | 16,000 to 48,000 |
| 10,000 | about 391 TiB | 160,000 to 480,000 |

Add the volumes and the vCPU of the other nodes of the cluster. If a quota is too low, Karpenter
cannot launch all nodes (section 6.2).

In this account, Service Quotas shows 640 for the On-Demand Standard vCPU quota (`L-1216C47A`),
but EC2 ran 16,369 vCPU in the run of section 6.3. Thus the Service Quotas value is not the limit
that EC2 enforces. Ask the account owner or AWS Support for the real limit. To see the vCPU in
use, read the CloudWatch metric `AWS/Usage` `ResourceCount` (`Resource=vCPU`,
`Class=Standard/OnDemand`).

EC2 also limits the API request rate for each account and Region. Each API action has a token
bucket with a maximum size and a refill rate. When many nodes start at the same time, the VPC CNI
on each node calls `DescribeNetworkInterfaces` and `DescribeSubnets`. At 5,000 nodes, these calls
got `RequestLimitExceeded`, and the nodes became Ready slowly (section 6.4). To increase these
limits, open an AWS Support case. Service Quotas shows the current values ("... request bucket
refill rate" and "... request bucket maximum capacity"). See
[Request throttling for the Amazon EC2 API](https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-throttling.html).

## 3. Run the test

### 3.1 Scale up the static NodePool

`replicas` is 0 in the file, so no static nodes run between tests. Set the node count on the
cluster:

```bash
kubectl patch nodepool tpcds-static --type merge -p '{"spec":{"replicas":1000}}'
kubectl get nodeclaims -l karpenter.sh/nodepool=tpcds-static -L node.kubernetes.io/instance-type
```

The next `terraform apply` of `kubectl_manifest.karpenter_resources` sets `replicas` back to the
value in the file (0).

If some NodeClaims do not become Ready, read the Karpenter log. Set `replicas` to the number of
Ready nodes, so that Karpenter stops the launch attempts (section 6.2).

An SSM patch setup in this account reboots each new node one time. In the run of section 6.3, the
reboots continued until about 35 minutes after the launch. A reboot stops the pods on the node,
and the driver fails with exit code 143. Start Locust after the reboots stop: all static nodes
are Ready, and no node changed its Ready condition in the last few minutes.

### 3.2 Calculate the rate

The static NodePool can use 9 instance types. Karpenter usually selects the lowest-price type, so
the capacity of each node is different from run to run. Calculate the rate from the pod slots
after the nodes are up:

```
pod slots for each node = (allocatable CPU - DaemonSet CPU requests), rounded down
application capacity    = (static nodes x pod slots for each node) / 31
rate (apps/min)         = 0.8 x application capacity / runtime (min)
users (-u)              = rate / 5        (with --jobs-per-min 5)
```

The runtime depends on the application profile (section 3.4). For a mix of profiles, see
`benchmarks/spark-operator-benchmarks/README.md`.

The monitor field `static_vcpu_ready` gives the total vCPU of the Ready static nodes.

| Nodes | Instance type | Pod slots | Application capacity | Rate at 80% | Status |
| --- | --- | --- | --- | --- | --- |
| 100 | r8g.8xlarge | 31 for each node | 100 | 25/min | Tested (section 6.1) |
| 746 | r6g.4xlarge | 15 for each node | about 360 | 55/min (65/min was too high) | Tested (section 6.2) |
| 1,000 | r6g.4xlarge | 15 for each node | about 480 | 75/min | Tested (section 6.3) |

Above the capacity, drivers and executors wait for free slots, and the queue grows with no limit.

Increase the node count in steps (100, 1,000, then more). Before each step, check that the EKS
signals of the step before stayed in their normal range (section 4.1).

### 3.3 Start the monitor and the scale-down watcher

The scripts use the current kubeconfig context. They need `uv`, which installs the Kubernetes
Python client. To send the requests to an API endpoint that does its own authentication, set
`K8S_API_URL`.

```bash
START=$(date -u +%Y-%m-%dT%H:%M:%S+00:00)
uv run scripts/load-test-monitor.py run.jsonl "$START" &
# Sets replicas to 0 when all apps of the run are final, or at the deadline.
uv run scripts/load-test-scale-down.py "$START" "$(date -u -d '+75 min' +%Y-%m-%dT%H:%M:%S+00:00)" &
```

The monitor writes one JSON line every 15 seconds. It counts only `tpcds-*` applications in
`spark-team-a` to `spark-team-f` that were created after `START`. If you use other namespaces,
change `NAMESPACES` in both scripts. The TTL deletes final applications after 300
seconds, so the monitor keeps the final state of each application in memory. Its totals are for
the full run.

The watcher prints one status line every 30 seconds. If no line comes, the watcher cannot reach
the API server.

### 3.4 Start Locust

```bash
cd benchmarks/spark-operator-benchmarks
uv run locust --headless -u 15 -r 0.05 --jobs-per-min 5 --job-limit-per-user 200 \
  --app-mix medium:100 --prefix-count 50 --zone-id use1-az6 \
  --results-bucket "$B" --no-spark-cleanup \
  --spark-namespaces spark-team-a,spark-team-b,spark-team-c,spark-team-d,spark-team-e,spark-team-f
```

| Option | Meaning |
| --- | --- |
| `-u`, `--jobs-per-min` | Number of users, and rate for each user. Total rate = users x rate. The example gives 75/min |
| `-r` | Users added each second. `0.05` adds 1 user every 20 seconds, so the rate increases slowly |
| `--job-limit-per-user` | Applications for each user. Run time for each user = limit / rate. The example gives 40 minutes |
| `--app-mix` | Share of each application profile, for example `short:50,medium:30,long:20`. The profiles are in `config.yaml`: iterations, queries and executors. The default is `medium:100` (1 iteration, 30 executors, about 5.5 min). See `benchmarks/spark-operator-benchmarks/README.md` for the measured runtimes |
| `--prefix-count` | Number of `cNN` prefixes to use, from `c01`. Use only prefixes that are complete |
| `--zone-id` | Zone ID of the static nodes. Use the zone ID, not the zone name: zone names map to different zones in each AWS account |
| `--results-bucket` | Required. The bucket from section 2.1 |
| `--tpcds-bucket`, `--tpcds-data-path` | Data bucket and path under each prefix. The defaults match section 2.3 |
| `--spark-namespaces` | Comma-separated namespaces. The default is `spark-team-a`. Above about 400 concurrent applications, use more than one namespace (section 6.4). Each Spark Operator release watches 3 namespaces: `spark-team-a` to `-c` and `spark-team-d` to `-f` |
| `--no-spark-cleanup` | Keeps the applications after Locust stops, so they can complete. Without it, Locust deletes all applications when it stops, also the running ones |

To stop the run, press Ctrl+C. Applications that Locust already created continue to run.

### 3.5 After the run

1. Make sure that `replicas` is 0. The watcher sets it, or set it yourself:

   ```bash
   kubectl patch nodepool tpcds-static --type merge -p '{"spec":{"replicas":0}}'
   ```

2. The TTL deletes each application 300 seconds after it ends. To delete the applications at
   once, use this command. It deletes all SparkApplications in `spark-team-a`:

   ```bash
   kubectl -n spark-team-a delete sparkapplications --all
   ```

## 4. What to monitor

Show the last monitor sample:

```bash
tail -n 1 run.jsonl | python3 -m json.tool
```

### 4.1 EKS signals (field `eks`)

The monitor reads these values from Prometheus (namespace `monitoring`, service
`prometheus-prometheus`, port 9090).

| Field | Prometheus source | 100 nodes (section 6.1) | 746 nodes (section 6.2) | 1,000 nodes (section 6.3) | Problem sign |
| --- | --- | --- | --- | --- | --- |
| `api_req_s` | `apiserver_request_total` | about 590, peak 734 | about 1,200, peak 3,663 | about 1,450, peak 2,394 | Grows faster than the pod count |
| `api_429_s`, `api_5xx_s` | `apiserver_request_total` by `code` | 0 | 0, and one 504 in the run | 0 | Any value above 0 |
| `apf_inqueue`, `apf_rejected_s` | `apiserver_flowcontrol_*` | 0 | 0 rejected, at most 1 in queue | 0 rejected, at most 1 in queue | Requests wait or are rejected by API Priority and Fairness |
| `api_p99_mutating_s` | `apiserver_request_duration_seconds` (POST, PUT, PATCH, DELETE) | 0.025 s | at most 0.04 s | at most 0.045 s | Above about 1 s |
| `api_p99_list_s` | Same, verb LIST | 0.65 s | at most 0.89 s | at most 0.90 s | Increases during the run |
| `pod_create_s` | Pod POST requests | about 13 | about 28, peak 159 | about 31, peak 161 | Lower than rate x 31 / 60: the load generator is behind |
| `pod_bind_s` | Pod `binding` POST requests (scheduler placements) | about 13 | about 28, peak 115 | about 30, peak 60 | Lower than `pod_create_s` for a long time: the scheduler is behind |
| `etcd_mb` | `apiserver_storage_size_bytes` | about 1,900 MB | about 1,400 MB | about 6,500 MB | Near the etcd limit of the control plane tier. This value may not show the real etcd size |
| `coredns_p99_s` | `coredns_dns_request_duration_seconds` | 0.008 s | at most 0.031 s | at most 0.031 s | Above about 0.1 s |

The scheduler metrics (`scheduler_*`) come from the job `ksh-metrics`. They show data only for
pods that `default-scheduler` places. Use `pod_bind_s` for the scheduling throughput and
`pending_oldest_s` (section 4.2) for the scheduling delay.

### 4.2 Pods and nodes

| Field | Normal | Problem sign |
| --- | --- | --- |
| `pods` | Executor and driver Running counts stay flat | Pending counts increase |
| `pending_oldest_s` | Below about 60 | Increases from sample to sample |
| `unschedulable` | Not present, or small for a short time | Increases: no free pod slots, or a scheduling problem |
| `static_nodes_ready` | The `replicas` value | Lower: NodeClaims are not Ready or did not launch. Look at the Karpenter log |
| `static_vcpu_ready` | Constant during the run | Use it to calculate the rate (section 3.2) |

At 5,000 nodes, a LIST of all Node objects takes about 60 s and adds load to the API server. To
count Ready static nodes, LIST the NodeClaims with `resourceVersion=0` (from the watch cache).
This takes about 2 s. The monitor uses the NodeClaims.

### 4.3 Load generator health

If one of these values is not normal, the EKS numbers of the run do not show the planned load.

| Field | Normal | Problem sign, and what to do |
| --- | --- | --- |
| `apps` | `RUNNING` stays flat, `COMPLETED` increases. `NEW`, `SUBMITTED` and `SUCCEEDING` stay small | `NEW` or `SUCCEEDING` increases: the operator is behind (see below). `SUBMITTED` increases with Pending drivers: no free pod slots. Stop Locust or lower the rate |
| `submit_lag_s_p50_p99_max` | p99 below about 10 s | Increases: the operator submits late |
| `runtime_min_p50_p90_max` | Constant during the run | p50 increases: a shared resource limits the apps, usually S3 (section 4.4). The value is from creation to end, so an operator backlog also increases it |
| `new_failures` | Not present | Read the driver log of the failed application (see the table below) |
| `submitter` | `failure_count` does not increase | `SUBMITTER_OVERLOADED` (503): all slots are in use. Add replicas or slots |
| `operator` | `depth{sparkapplication}` near 0 | The depth increases: the controller cannot keep up |

The operator queue depth does not show items that wait in the work queue rate limiter. If `NEW`
and `SUCCEEDING` increase while the depth is 0 and the workers are idle, compare
`workqueue_retries_total` (calls to the rate limiter) with the rate limiter QPS. Each Spark pod
event causes one call. Section 6.2 shows this problem.

```bash
kubectl -n spark-team-a get sparkapplications | grep -v COMPLETED
kubectl -n spark-team-a logs <app>-driver | grep -E 'Exception|Caused by|Status Code' | head
```

| Message | Cause |
| --- | --- |
| `Status Code: 503`, "Please reduce your request rate" in the driver log | S3 throttling. See section 4.4 |
| `bucket is null/empty` in the driver log | `--results-bucket` was empty |
| `SUBMITTER_OVERLOADED` in the application status | All submitter slots were in use |

### 4.4 S3 metrics

The metrics arrive in CloudWatch a few minutes late. Set the run window, then read them:

```bash
FROM=2026-01-01T00:00:00Z; TO=2026-01-01T00:30:00Z
for m in 5xxErrors GetRequests ListRequests; do echo "== $m"
  aws cloudwatch get-metric-statistics --region us-east-1 --namespace AWS/S3 --metric-name $m \
    --dimensions Name=BucketName,Value=$DATA Name=FilterId,Value=EntireBucket \
    --start-time $FROM --end-time $TO --period 300 --statistics Sum \
    --query 'sort_by(Datapoints,&Timestamp)[].[Timestamp,Sum]' --output text
done
```

`5xxErrors` must stay near 0. In the run of section 6.1, `GetRequests` divided by the completed
applications was about 2,520.

### 4.5 Prometheus

Prometheus runs as 1 replica on a core node (CPU request 16, memory limit 96 GiB). Per-node and
per-pod series grow with the cluster, so the configuration limits them:

| Rule | Reason |
| --- | --- |
| No series from the Spark namespaces (cAdvisor and kube-state-metrics) | Per-pod series of the load generator: 11.6 million head series at 100 nodes |
| No series for the host side of pod interfaces (`eni*`, `veth*`) in node-exporter and cAdvisor | One set of series for each pod interface: about 12 million series at 746 nodes |
| Only 1 of every 20 `tpcds-static` nodes has full kubelet, cAdvisor, node-exporter and kube-proxy series (scrape class `sample-static-nodes`, `hashmod` on the node name) | All series from all static nodes need about 180 GB of memory at 10,000 nodes |
| The other static nodes have about 20 health series each, every 2 minutes (jobs `kubelet-static-light`, `node-exporter-static-light`, `kube-proxy-static-light`) | Each node still shows its health: running pods, pod start latency, PLEG, free disk, load, memory, ENA allowance counters, kube-proxy sync time |
| cAdvisor every 30 seconds (chart default 10 seconds) | cAdvisor was 77% of the parse work for each node |

To query all static nodes, include both jobs, for example
`job=~"kubelet|kubelet-static-light"`. Totals from the full jobs are for the sample only. For the
2-minute jobs, use a `rate()` window of 5 minutes or more.

| Signal | Value at 746 nodes (before these rules) | Estimate at 10,000 nodes (with these rules) |
| --- | --- | --- |
| Head series | 22.8 million (peak) | about 5 million |
| Memory | 58.7 GB (peak) | about 16 GB |
| CPU | 4.65 cores (peak) | about 6 to 8 cores |

Measured at 5,000 nodes (with these rules): 8.2 million head series, 40.7 GB of memory and about
6 to 7 cores at about 950 running applications. Most of this came from the nodes, not from the
applications: before Locust started, Prometheus already had 8.2 million series and 39.5 GB. So
the 10,000-node estimate above is too low. Expect about 16 million series and about 80 GB, which
is near the 96 GiB limit. Measure again before the 10,000-node run.

## 5. Logs and results

| Item | Location |
| --- | --- |
| Query results | `s3://$B/cNN/tpcds-results/<app name>/` |
| Spark pod logs | `s3://$B/spark-on-eks/spark-application-logs/<shard>/<namespace>/<pod>/` |
| Kubernetes events | ClickHouse event store (namespace `logging`), table `k8s_events.events` |
| Monitor samples | The file that you gave to `load-test-monitor.py` |

`<shard>` is the last character of the application name. It spreads the log uploads over up to 36
S3 prefixes. Fluent Bit uploads a pod log about 5 minutes after the last line, or when its buffer
is full.

Executors of all applications have the same `spark-app-name` label (from `spark.app.name`). To
group pods or metrics by application, use the `spark-app-selector` label.

## 6. Findings so far

### 6.1 EKS at 100 nodes, 25 apps/min

The run lasted 30 minutes: 750 applications, about 84 concurrent applications, about 2,600
concurrent Spark pods. Values are averages over 25 minutes of steady state, unless the table
gives a peak.

| Area | Result |
| --- | --- |
| API requests | 590 req/s average, 734 req/s peak (1-minute rate), 6 API server instances |
| Mutating requests by resource | events 172/s, pods 121/s, sparkapplications 78/s, serviceaccounts 26/s (pod tokens), leases 19/s |
| Errors | 0 responses with code 429, 0 with code 5xx. API Priority and Fairness: 0 queued, 0 rejected |
| API latency (p99) | mutating 25 ms (33 ms in the worst 5 minutes), GET 24 ms, LIST 651 ms |
| Pods | 13.0 creates/s and 13.2 bindings/s, binding p99 21 ms. Oldest Pending pod: 29 s or less |
| etcd | about 1.9 GB |
| CoreDNS | 256 req/s, p99 8 ms |
| Load generator | 750 of 750 applications completed. Runtime p50 3.4 min, p90 3.7 min. 0 submitter failures. Operator queue depth 0 |
| S3 data bucket | about 1,050 GET/s, about 2,520 GETs for each application, 1 error of type 5xx in about 1.9 million GETs |
| Node disk | about 2 GiB for each application at peak |

At this size, the control plane had no errors and low latency. The load was about 3% of the pod
scheduling rate of the control plane tier (400 pods/s for 8XL).

### 6.2 EKS at 746 nodes, 65 apps/min

The NodePool asked for 1,000 nodes, but only 746 launched, because the gp3 storage quota was
full. All 746 nodes were r6g.4xlarge (15 pod slots each, about 11,900 vCPU). The run lasted 50
minutes: 2,581 applications, at most 455 concurrent applications and 10,812 running executors
(97% of the pod slots). Values are averages over the run, unless the table gives a peak.

| Area | Result |
| --- | --- |
| API requests | 1,204 req/s average, 3,663 req/s peak, 6 API server instances |
| Mutating requests | 803/s average, 2,695/s peak |
| Writes by resource | events 203 POST/s and 46 PATCH/s, pods/status 178/s, sparkapplications/status 80/s, leases 80/s, serviceaccounts/token 58/s, pods 28 POST/s and 28 DELETE/s |
| Reads | GET 327/s, LIST 13/s, WATCH 59/s. At most 16,885 open watches |
| Errors | 0 responses with code 429, 0 with code 500, one 504. API Priority and Fairness: 0 rejected, at most 1 in queue |
| APF seats in use (peak) | system 86, workload-low 44, workload-high 22, global-default 11 |
| API latency (p99, worst 5 minutes) | mutating 40 ms, GET 20 ms, LIST 0.89 s. LIST of events reached 29.8 s. This is a histogram estimate from very few requests, and it is probably too high (section 6.3) |
| Pods | 28 creates/s and 28 bindings/s average, 159 creates/s and 115 bindings/s peak. 83,400 pods created |
| CoreDNS | 649 req/s, p99 31 ms or less, 0 SERVFAIL |
| Load generator | 2,569 applications completed, 12 failed. 1 failure was `SUBMITTER_OVERLOADED`. The other 11 were not caused by the load. Runtime from submission to end: p50 5.2 min, p90 5.8 min |

The control plane had no throttling and low latency at about 4 times the load of section 6.1.
These problems were outside the control plane:

- **Spark Operator rate limiter.** Each Spark pod event makes the operator add its application to
  the work queue through the rate limiter. With about 8,000 running pods, there were 118 calls/s.
  The limit was 100 QPS, so the delay before each reconcile grew by about 0.18 s every second.
  After 25 minutes, 160 applications waited in `NEW`, 145 in `SUCCEEDING`, and the submit lag p99
  was 143 s. The operator did only 5.8 reconciles/s, and its 100 workers were idle. The queue
  depth stayed 0. With the limit at 1,000 QPS (bucket 10,000), the backlog was gone in 2 minutes.
  When the operator released the backlog, the submitter rejected 1 application
  (`SUBMITTER_OVERLOADED`).
- **Rate too high.** At 65 apps/min the cluster used 97% of the pod slots, and about 2,000
  executors waited. On r6g.4xlarge, the capacity is about 69 apps/min at 100%. Use about 55
  apps/min (section 3.2).
- **gp3 quota.** Karpenter could not launch 254 nodes (`VolumeLimitExceeded`). It tried again and
  again: about 2,000 failed launches in 30 minutes. EC2 then throttled the account
  (`RequestLimitExceeded` on `CreateFleet`, `CreateTags` and `DescribeSubnets`). To stop this, set
  `replicas` to the number of Ready nodes.
- **Prometheus.** Head series reached 22.8 million and memory 58.7 GB (limit 96 GiB). Most series
  came from the host side of pod interfaces. Section 4.5 gives the rules that are now in place.
- **Event store.** Karpenter consolidation moved the ClickHouse pod twice. Each move stopped the
  event ingest for about 1 minute (EBS detach and attach). The NodePool of the event store now
  uses `consolidationPolicy: WhenEmpty` and on-demand capacity only.

### 6.3 EKS at 1,000 nodes, 75 apps/min

All 1,000 static nodes were r6g.4xlarge (15 pod slots each, 16,000 vCPU). The image was
`spark-scaletest-eks-tpcds:tcpds-4-spark-3.5.8-comet-1.0.0-iceberg` from private ECR, through
the dual-stack host `<account>.dkr-ecr.us-east-1.on.aws`. The runs of sections 6.1 and 6.2 used
the public comet-0.15.0 image. A first pull took 15 s for 1.24 GB (arm64). Locust ran from
00:28 to 01:10 UTC (`-u 15`, 75 apps/min, 3,000 applications). The last application ended at
01:18 UTC. Values are averages over the 50 minutes, unless the table gives a peak.

| Area | Result |
| --- | --- |
| API requests | 1,530 req/s average, 2,511 req/s peak (1-minute rate), 6 API server instances |
| Mutating requests | 1,043/s average, 1,975/s peak. About 1,200/s in steady state |
| Writes by resource | events 263 POST/s and 65 PATCH/s, pods/status 198/s, sparkapplications/status 170/s, leases 105/s, serviceaccounts/token 65/s, pods 63 POST/s and 32 DELETE/s, nodeclaims 23/s |
| Reads | pods GET 255/s, csinodes GET 101/s, pods LIST 11/s |
| Errors | 0 responses with code 429, 0 with code 5xx. API Priority and Fairness: 0 rejected, at most 1 in queue |
| APF seats in use (peak) | system 80 of 1,956, workload-low 58 of 6,510, workload-high 10, global-default 10 |
| In-flight requests (peak) | 247 mutating, 52 read-only |
| API latency (p99, worst 5 minutes) | mutating 45 ms, LIST 0.99 s (nodes, nodeclaims, sparkapplications). Cluster-scope LISTs of events took up to 10.8 s (EKS audit log). Prometheus showed 29.8 s, but that value is a histogram estimate from very few requests |
| Pods | about 38 creates/s, peak 45/s (1-minute rate). `default-scheduler` placed 94,443 pods, 0 unschedulable, attempt p99 13.5 ms. Oldest Pending pod: 30 s or less |
| CoreDNS | 950 req/s peak, p99 31 ms or less. 46% of the responses are NXDOMAIN (search path) |
| Load generator | 2,997 applications completed, 3 failed. The 3 drivers ended with exit code 143 because their nodes rebooted (section 3.1). Runtime p50 5.2 min, p90 5.4 min, max 6.9 min. At most 390 concurrent applications and 11,104 running executors. Operator queue depth 3 or less, work queue retries about 265/s (limit 1,000) |
| Add-on usage (peak) | Prometheus 17.5 GB and 4.4 cores, 4.0 million head series. Spark Operator 3.6 cores and 1.1 GB. Karpenter 8 cores |

Sizing changes after this run, for 5,000 nodes:

- **Karpenter.** It used 7.9 of its 8 CPUs (the limit). The controller now has 16 CPUs and
  64 GiB.
- **Spark Operator.** At about 390 running applications, it sent 482 API req/s, and the work
  queue rate limiter got 272 calls/s. At 5,000 nodes (about 5 times the running applications),
  these values are above the old limits (QPS 2,000, rate limiter 1,000/s). The operator now has
  `kubeAPIQPS` 5,000, `kubeAPIBurst` 10,000, `workqueueRateLimiter.bucketQPS` 3,000 and
  `bucketSize` 30,000.

The control plane had no errors and low latency. The rate-limiter backlog of section 6.2 did not
occur. These problems were outside the control plane:

- **metrics-server.** Its pods were OOMKilled 12 to 15 times each during the run (limit 400Mi).
  The log also shows kubelet scrape timeouts. The same restarts occurred in the run of section 6.2.
- **ClickHouse operator.** It was OOMKilled 9 times during the run (limit 128Mi). The live
  Deployment has no `WATCH_NAMESPACE`, so the operator watches all namespaces.
- **Strimzi operator.** The Deployment was left on the cluster after the component was removed
  from Terraform. It was in CrashLoopBackOff. It is now deleted, with its CRDs and RBAC.
- **Submitter balance.** Two of the three submitter pods received almost all requests. The third
  pod received 0.65 MB and used no CPU. The cause is not verified.
- **Late reboots.** Nodes rebooted until about 35 minutes after the launch, after Locust had
  started.
- **Event collector re-LIST.** Fluent Bit 4.2.3 (`kubernetes_events` input) does a full LIST of
  `/api/v1/events`, without paging, every 30 to 60 minutes. It does this without a restart, when
  the API server closes the watch. It then sends again all events that the API server holds. The
  LIST at 00:48 UTC took 10.8 s and sent about 146,000 events again. For events from 00:35 to
  00:50 UTC, 29% of the rows in ClickHouse are duplicates. At other times, about 6% are
  duplicates. With more nodes, the API server holds more events, and an unpaged LIST can time
  out (HTTP 504). Then the collector loses events.
- **Event LISTs from users.** A tool of a cluster user made cluster-scope LISTs of events with
  `fieldSelector=involvedObject.name=...`. Each LIST took 6 to 9 s, because the API server reads
  all events to apply a field selector (section 7).

### 6.4 EKS at 5,000 nodes

#### First attempt

All 5,000 static nodes were r6g.4xlarge. Locust used 2 iterations, `-u 50` (250 apps/min) and
the default namespace `spark-team-a`. The run was stopped after 8 minutes because of the
operator problem below.

**Scale-up: EC2 API throttling.** Karpenter launched all 5,000 instances in 23 s, with no launch
errors. But the nodes took about 30 minutes to become Ready. The VPC CNI daemon (`ipamd`) on each
new node calls `DescribeNetworkInterfaces` and `DescribeSubnets`. EC2 returned
`RequestLimitExceeded` for these calls. Until `ipamd` starts, the node stays NotReady with
"cni plugin not initialized". Up to about 850 `aws-node` pods were in CrashLoopBackOff at the
same time. The kubelet waits longer before each restart, so the ramp became slower. Karpenter
also got `RequestLimitExceeded` on `DescribeSubnets` and `CreateTags`. This throttling applies to
the full account, so other users of the account are also affected. Ask AWS Support to increase
the limits before the run (section 2.4).

**Control plane.** At about 950 running applications, the API server had 0 responses with code
429 or 5xx, 0 APF rejections and about 3,100 mutating requests/s. The API server sent about
22,000 pod watch events/s to all watchers (about 4,650 pod changes/s, about 12 KB each).

**Operator: one pod watch for each namespace.** After 6 minutes, each new application failed with
"driver pod not found". The driver pods existed and ran. The operator watches pods in each job
namespace with one watch, and one goroutine decodes each watch stream. All applications were in
one namespace, so one stream had about 30,000 pods. The operator read that stream too slowly, and
the API server closed the watch about every 4.5 s (EKS audit log: 114 WATCH requests in 8
minutes for that namespace, 4 to 6 for each other namespace). The operator opened the watch
again from the last resourceVersion, so it lost no events, but it received them late. The
operator marks an application as failed when it does not see the driver pod within
`--driver-pod-creation-grace-period` after the submit attempt. The default is 10 s. The
operator was not the limit in other ways: workqueue wait p99 0.57 s, 30 of 100 workers busy, Go
scheduler latency and GC pauses about 1 ms.

Changes for the next run:

- Spread the applications over 3 namespaces (`--spark-namespaces`), so the operator reads 3
  watch streams.
- Set `controller.driverPodCreationGracePeriod: 120s` in the operator Helm values.

At 10,000 nodes, each stream carries more events. A lasting fix is in the operator, for example
protobuf for pod watches.

**Argo CD.** The Argo CD application controller watches all resources of the cluster, also all
Spark pods. It could not read the pod watch fast enough, so the API server closed its watch. It
then did a paged LIST of all pods: 577 LIST pages in 18 minutes. Its CPU was not limited (2.5
cores in use, idle cores on the node). The limit is probably the single decode goroutine of the
watch. This load is realistic for clusters that run Argo CD, so the test keeps it. The
controller now has resource requests, so it keeps its CPU when other pods use the node.

#### Second run, 250 apps/min

All 5,000 static nodes were r6g.4xlarge (15 pod slots each). Locust ran from 19:27 to 20:19 UTC
with 2 iterations, `-u 50` (250 apps/min), 10,000 applications and 3 namespaces
(`spark-team-a`, `-b`, `-c`). The operator grace period was 120 s. The nodes again took about 25
minutes to become Ready, because of the EC2 API throttling. Steady state means 19:39 to 20:08.

| Area | Result |
| --- | --- |
| Applications | 10,000 completed, 0 failed. 247 completed/min in steady state (peak 272). Runtime 7.4 min on average. Submit latency 3.8 s average, 7.8 s p99. Start latency (creation to RUNNING) 6.6 s average, 29.7 s p99. About 1,800 running applications |
| Pods | Creates 128/s, deletes 131/s, bindings 128/s in steady state (peak 137, 141, 130). About 311,000 pods scheduled, 0 unschedulable. Executors: 299,336 succeeded, 407 failed (0.14%) |
| API requests | 4,900 req/s average, 10,300 req/s peak (1-minute rate). GET 1,360/s, POST 1,390/s, PUT 970/s, PATCH 890/s, LIST 60/s |
| Mutating requests | 3,400/s average, 8,300/s peak |
| Writes by resource | events 806 POST/s and 216 PATCH/s, pods/status 624/s, leases 497/s, sparkapplications/status 447/s, serviceaccounts/token 209/s, pods 100 POST/s and 103 DELETE/s |
| Errors | 0 responses with code 429, 0 with code 5xx. API Priority and Fairness: 0 rejected, at most 1 in queue |
| Responses with code 4xx | 404 PATCH events 239,000 and 409 POST events 105,000 (event recorders: the event expired, or it already exists). 409 PUT sparkapplications/status 233,000 (the operator wrote with an old resourceVersion and tried again). 404 DELETE endpoints 19,500, 404 GET pods 10,000. These codes do not show a problem, but they use API capacity |
| API latency (p99, worst 5 minutes) | GET 25 ms, PUT 33 ms, PATCH 75 ms, POST 87 ms, DELETE 90 ms. Cluster-scope LISTs of events took about 60 s (Fluent Bit, 3 LISTs, code 200) |
| APF seats in use (peak) | system 215 of 326, workload-low 138 of 1,085, workload-high 41 of 434. All seats of `system` were from the flow schema `system-nodes` (kubelets, 2,958 req/s, about 0.6 req/s for each node). Wait time p99 5 ms |
| In-flight requests (peak) | 301 mutating, 38 read-only |
| Watches | About 123,000 long-running WATCH requests. Watch events sent: pods 13,449/s, leases 5,964/s, sparkapplications 2,578/s. The API server closed 614 pod watchers because the clients read too slowly |
| etcd | Request p99: writes 38 ms, LIST 0.98 s. 0 errors. Database size: see below |
| Scheduler | Active queue 24 pods or less. Pod scheduling p99 40 ms |
| kube-proxy | Rule sync 0.22 s average, 0.51 s p99, 0.8 syncs/s for each node. Network programming 1.4 s average, 2.9 s p99 |
| kubelet | Pod start 3.7 s average, 31 s p99 (sampled nodes). PLEG relist 2 ms |
| CoreDNS | 4,019 req/s peak, p99 37 ms or less |
| Load generator | The operator waited 6 s or less for new driver pods. The submitter pods received 3,884, 3,806 and 4,055 submissions (within 3%). Average submit time 3.3 s |

The control plane had no errors. These items are important for 10,000 nodes:

- **etcd database size.** `apiserver_storage_size_bytes` increased from 0.06 GB before the first
  scale-up to 15.8 GB at the end of the second run. One API server showed 20.8 GB. The size did
  not decrease after the nodes were removed. The cluster has few objects (about 131,000 events,
  35,000 pods), so the size comes from the write churn. The 8XL tier has a 24 GB limit (16 GB
  before Nov 2026). At the limit, etcd stops all writes. Monitor the size in each run, and set a
  stop limit below the tier limit.
- **APF `system` level.** It used 66% of its seats, and the load increases with the node count.
  At 10,000 nodes, it needs about 430 seats, which is more than its 326.
- **Karpenter.** It used 15.4 to 15.7 of its 16 CPUs during the scale-up and during the full run,
  and 26.6 GB of memory. The CPU limit slowed it down.
- **metrics-server.** It used 3.1 GB of its 4 GiB limit.
- **Spark Operator.** It used 17.5 cores in steady state (peak 20). It shares its node with the
  submitter.
- **Node bandwidth.** `bw_in_allowance_exceeded` increased on 4,791 of 4,801 nodes, by about 4.2
  million packets for each node. The S3 reads and the shuffle went above the inbound bandwidth
  allowance of r6g.4xlarge. This limits the Spark runtime, not the control plane.
- **Event collector.** For the run, 15% of the rows in ClickHouse are duplicates, from a Fluent
  Bit re-LIST at about 20:05.
- **Event burst at 20:00.** For about 2 minutes, the operator created about 4.7 times more
  executor events (`SparkExecutorRunning`, `SparkExecutorPending`). Mutating requests increased
  to 6,950/s, and the 4xx responses to 1,597/s. The cause is not known.
- **kube-state-metrics.** It had about 2.4 million series, mostly from DaemonSet pods (about 6
  for each node in `kube-system`, and node-exporter).
- **API server balance.** Two of the six API servers received almost no kubelet requests
  (`system-nodes`) and about 3,000 watches. The other four received about 740 req/s and about
  29,000 watches each. This was the same in both runs. Thus the node load and the `system` APF
  seats are on four servers. All nodes are in one zone. The cause is not known.

Changes after this run, for 10,000 nodes:

- **Two Spark Operator releases.** `spark-operator` watches `spark-team-a` to `-c`, and
  `spark-operator-2` watches `spark-team-d` to `-f`. Each namespace belongs to one release only.
  Each release has its own leader election lock. Only the first release installs the CRDs. The
  two controllers run on different nodes (pod anti-affinity), with a CPU request of 20 each.
- **Submitter.** 4 replicas. It accepts the namespaces of both releases.
- **Karpenter.** CPU request 16, no CPU limit.
- **metrics-server.** Memory limit 12 GiB.
- **Application profiles.** Locust can mix applications with different runtimes (section 3.4).
- **Uneven API server load.** Four of the six API server instances received all kubelet
  traffic (flow schema `system-nodes`, about 740 req/s each). The other two received less than
  1 req/s of it, and about 3,100 long-running watches each, compared with about 29,000. The two
  instances are in the same subnet. They served mainly controller traffic (SparkApplication
  status 108 to 139 PUT/s, events, pod creates). At idle, the kubelet requests were small on all
  six instances. The split started at the first node registration wave of the first scale-up,
  and it did not change after that, also not when the API server closed pod watches. So the
  `system` peak of 215 seats was on one instance. With an even split, it would be about 44%. The
  cause is not known.
- **etcd size for each instance.** Five instances reported 15.8 GB. One of the two instances
  without kubelet traffic reported 20.8 GB.
- **Errors during the scale-up.** Both scale-ups had responses with code 5xx on pods: 68 with
  code 500 (GET pods) and 73 with code 504 (PATCH pods) in the first, and 202 and 161 in the
  second. There were also a few on events and nodes. During the run, there were 0.
- **Event bursts.** At 20:00 and at 20:12, the Spark Operator sent many events at the same time.
  At 20:00, this added about 4,500 writes/s, and the mutating requests increased to 8,495/s. At
  20:12, the total was 6,639/s. The work queue, the reconciles and the pod writes of the operator
  did not change. The probable cause is the event recorder of client-go: it scans its event cache
  every 6 and every 30 minutes, and it locks the cache during the scan. New events wait, and then
  they are sent together. Before the 20:12 burst, the event PATCH requests of the operator
  stopped for about 1 minute. The operator log does not show the scans, so this cause is not
  verified. The bursts did not slow the applications.
- **Large LIST responses.** The response size (p99) was about 973 MB for the cluster-scope LIST of
  events (Fluent Bit, without paging), and about 98 MB for NodeClaims and 97 MB for
  SparkApplications (monitor scripts and Karpenter). The API server read the events LIST from
  etcd, and the other two from the watch cache.
- **Slow deletes.** DELETE of ConfigMaps (p99 0.81 s) and PVCs (p99 0.57 s), and PATCH of events
  (p99 0.32 s), were the slowest writes. All other writes had p99 below 0.1 s. The slow deletes
  started when the application cleanup started. The etcd delete latency did not increase at the
  same time, so etcd was not the cause. The API server metrics do not show the namespace or the
  client, so the audit log is necessary to find the cause.
- **ConfigMap watches.** At peak, 44,907 ConfigMap watches were open. This is more than pods
  (16,854) and nodes (15,240). Before the run, there were about 3 for each node. In the steady
  state, there were about 9 for each node. Each kubelet watches the ConfigMaps that the pods on
  its node use. At 10,000 nodes, expect about 90,000.
- **Healthy.** kube-controller-manager work queues had a depth of 1 or less (wait p99 82 ms or
  less). Admission (46 webhooks) had p99 5 ms or less. Authentication had p99 1 ms. Lease writes
  had p99 below 24 ms. The watch cache did not initialize again. Scheduling p99 was 68 ms in the
  steady state, but 1.1 s during the first node registration wave. During the run, there were 0
  request terminations and 0 aborts.

### 6.5 Projection for 10,000 nodes (not tested)

These values assume that the load grows linearly with the number of concurrent applications.

**Pod scheduling limits the rate.** With 1 iteration (3.5 minutes on r8g.8xlarge), 10,000
r8g.8xlarge nodes need about 2,700 apps/min, which is about 1,400 pod creates/s. The 8XL tier
schedules about 400 pods/s. At 400 pods/s, the maximum rate is about 770 apps/min. To fill
10,000 nodes at that rate, each application must run at least about 13 minutes. Use more
iterations (a profile in `--app-mix`), and measure the runtime first. On smaller instance types,
fewer applications fill the same node count.

**API load.** Requests for each concurrent application:

| Run | Concurrent applications | API req/s | req/s for each application |
| --- | --- | --- | --- |
| 100 nodes | about 84 | about 590 | about 7 |
| 746 nodes | about 300 to 455 | about 1,200 | about 2.6 to 4 |
| 1,000 nodes | about 384 | about 1,700 | about 4.4 |

The node leases add 1 write every 10 seconds for each node (1,000/s at 10,000 nodes). A longer
runtime lowers the creates and the events for each second, but not the status writes for running
applications.

**Writes.** In section 6.3, the applications made about 2.8 writes/s for each running
application, and the nodes made about 135 writes/s for each 1,000 nodes. On 10,000 r6g.4xlarge
nodes at 80% (about 3,870 applications), this gives about 12,000 writes/s with 1 iteration. In
an earlier test with only events, etcd returned code 429 at about 10,000 writes/s. With 2
iterations, the pod churn goes down by half, and the writes are probably about 7,000/s. This
value is an estimate.

**Operator.** The operator rate limiter gets about 1 call for each pod event. At 10,000 nodes,
calculate the pod event rate and keep it below the rate limiter QPS (now 3,000).

**S3.** With about 12 GET/s for each running application, and 10,000 running applications:

| | Total GET/s | GET/s for each of 50 prefixes | Share of 5,500 GET/s per prefix |
| --- | --- | --- | --- |
| Average | about 124,000 | about 2,500 | about 45% |
| All applications in their busiest phase | about 230,000 | about 4,600 | about 84% |

S3 gives 5,500 GET/s for each prefix only after it has partitioned the bucket. A new or lightly
used bucket throttles at a much lower rate. Ask for pre-partitioning before the
run, and increase the rate in steps.

**etcd size.** In section 6.4, the database size increased to 15.8 GB in about 3 hours of
5,000-node runs, and it did not decrease. A 10,000-node run can get near the 24 GB limit.

**APF.** The `system` level needs about 430 of its 326 seats at 10,000 nodes (section 6.4). If
kubelets again connect to only four of the six API server instances, this limit is reached
sooner.

**etcd size estimate.** A 10,000-node scale-up and run of the same length gives about 27 GB
(linear estimate from section 6.4). This is more than the 24 GB limit.

**Event bursts.** At 5,000 nodes, an operator event burst added about 4,500 writes/s. At 10,000
nodes, a burst can add about 9,000 writes/s. In an earlier test, etcd returned code 429 at about
10,000 writes/s. To prevent this, the operator must send fewer events for each executor, or AWS
must confirm the burst write capacity.


**Prometheus.** See section 4.5.

## 7. Known items

- Static nodes do not follow the pod zone. The zone is set in
  `terraform/manifests/karpenter/nodepool-tpcds-static.yaml`. The Locust `--zone-id` value must
  be the same zone ID.
- The static NodePool needs the Karpenter feature gate `StaticCapacity=true`.
- During a run, do not LIST events and do not use `kubectl describe`. `kubectl describe` LISTs the
  events of the object. A field selector does not make the LIST faster, because the API server
  reads all events in the scope.
- Karpenter selects the lowest-price instance type for the static nodes. To get the same
  capacity in each run, limit the instance types in the NodePool.
