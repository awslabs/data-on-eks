# Spark Operator benchmark load generator

`locustfile.py` creates TPC-DS SparkApplications at a fixed rate. The applications are the load
for the EKS scale test (`EKS-SCALE-TEST.md` at the stack root). Section 3 of that document tells
how to run a test.

| File | Contents |
| --- | --- |
| `locustfile.py` | Locust users. Each user creates applications at `--jobs-per-min` |
| `config.yaml` | Application profiles and the default mix |
| `tpcds-sf30-template.yaml` | SparkApplication template. Locust changes it for each application |
| `k8s_client.py` | Kubernetes API client |

## Application profiles

A profile sets three values of an application:

| Key | Template field | Effect |
| --- | --- | --- |
| `iterations` | `arguments[5]` | Number of times the application runs the query list |
| `queries` | `arguments[7]` | TPC-DS queries, for example `q4-v4.0` |
| `executors` | `executor.instances` | Executor pods. Each executor has 1 core |

`--app-mix` sets the share of each profile, for example:

```bash
uv run locust ... --app-mix short:50,medium:30,long:20
```

Without `--app-mix`, Locust uses `default_app_mix` from `config.yaml` (`medium:100`).

Locust gives the profiles in a fixed, interleaved sequence. With `short:50,medium:30,long:20`, each
block of 10 applications has 5 `short`, 3 `medium` and 2 `long` applications, in the same order in
each run. Each application has the label `scaletest/profile=<name>`. The monitor
(`scripts/load-test-monitor.py`) shows the final states and the runtime of each profile in the
field `profiles`.

To add a profile, add an entry to `profiles` in `config.yaml`. Locust stops at start if a profile
or an `--app-mix` entry is not valid.

## Measured runtimes

Runtime is the time from the creation of the application to its end. Each application ran alone on
fresh r6g.4xlarge nodes (16 vCPU, 15 pod slots for each node).

| Profile | Iterations | Queries | Executors | Runtime | Query time |
| --- | --- | --- | --- | --- | --- |
| `long` | 3 | q4, q24a, q24b, q67 | 30 | 10.3 min | about 415 s |
| `medium` | 1 | q4, q24a, q24b, q67 | 30 | 5.9 min (5.2 min p50 in a 1,000-node run) | 159 s |
| `short` | 1 | q42, q52, q55, q96 | 30 | 2.8 min | 33 s |
| `small` | 1 | q42, q52, q55, q96 | 5 | 1.9 min | 33 s |

- An application with 30 executors needs about 2.5 to 3.4 minutes to start and stop. A shorter
  query list does not decrease this time.
- An application with fewer executors starts faster, because Spark starts the executors in batches.
- Each iteration after the first adds about 2.2 minutes. Iterations 2 and 3 are about 20% faster
  than iteration 1.
- The first query of each application includes about 15 seconds of warm-up.

Query times from a calibration application (1 iteration, 30 executors, in this order):

| Query | q3 | q7 | q19 | q42 | q52 | q55 | q96 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Time (s) | 19.7 (first, with warm-up) | 11.3 | 6.7 | 3.2 | 2.9 | 3.0 | 3.1 |

Measure a profile again after you change its queries, its executors or the instance types.

## Pod churn

The pod slots limit the number of running pods. Thus a shorter runtime gives more pod creates for
each second:

```
pod creates/s = pod slots x fill / runtime (s)
apps/s        = pod creates/s / (1 + executors)
```

Values for 5,000 r6g.4xlarge nodes at 80% fill (60,000 pod slots):

| Profile | Pod creates/s | Applications/s | Limit |
| --- | --- | --- | --- |
| `long` | about 97 | about 3 | |
| `medium` | about 170 | about 5.5 | |
| `short` | about 360 | about 12 | Near the EKS 8XL scheduler limit (about 400 pods/s) |
| `small` | about 525 | about 88 | More than the scheduler limit and the submitter capacity (about 29 submissions/s with 4 replicas) |

For a mix, use the weighted mean of the pod-slot time (`(1 + executors) x runtime`) of the profiles
to calculate the rate.
