# Service Mesh Study

A configurable benchmarking framework for evaluating the performance and resource overhead introduced by a service mesh in a Kubernetes-based microservice application.

The framework deploys the application with Istio sidecar injection disabled (**Baseline**) or enabled (**Istio**), runs repeatable k6 load tests, collects application- and pod-level metrics from Prometheus, and generates CSV and Excel reports for performance and repeatability analysis.

## Overview

The benchmark compares two deployment modes under equivalent workloads:

- **Baseline:** Istio sidecar injection is disabled in the application namespace.
- **Istio:** Istio sidecar injection is enabled. The deployment script verifies that each application pod contains an `istio-proxy` container.

The application contains four workloads:

| Workload      | Role                                           |
| ------------- | ---------------------------------------------- |
| `api-service` | Public entry point for the benchmark scenarios |
| `cpu-service` | CPU-intensive workload                         |
| `db-service`  | Database-related application workload          |
| `postgres`    | PostgreSQL database                            |

The k6 scenarios cover individual services and chained requests:

| Scenario    | Description                                                                                                        |
| ----------- | ------------------------------------------------------------------------------------------------------------------ |
| `cpu`       | API request targeting the CPU workload                                                                             |
| `db`        | API request targeting the database workload                                                                        |
| `chain-cpu` | Chained API request: API → CPU → DB → PostgreSQL                                                                   |
| `chain-db`  | Chained API request: API → DB → CPU                                                                                |
| `health`    | Short health-check scenario for smoke testing; it is run separately and is not part of the default benchmark batch |

The load generator uses k6's `ramping-vus` executor. Each virtual user sends another request after its previous request completes. This is a **closed workload model**, not a fixed requests-per-second arrival-rate model.

## Repository structure

```text
.
├── api-service/                       # API service source and Dockerfile
├── cpu-service/                       # CPU service source and Dockerfile
├── db-service/                        # Database service source and Dockerfile
├── kubernetes/                        # Application Kubernetes manifests
│   ├── api-service.yaml
│   ├── cpu-service.yaml
│   ├── db-service.yaml
│   ├── postgres.yaml
│   └── postgres-secret.env.example
├── load-testing/
│   ├── scenarios/                     # k6 scenarios
│   ├── benchmark.config.json          # Main benchmark configuration
│   ├── benchmark-validation.ps1       # Shared benchmark configuration validation
│   ├── config.js                      # Shared k6 configuration
│   ├── run-test.ps1                   # Executes one measurement
│   ├── run-benchmarks.ps1              # Executes a configured Baseline or Istio batch
│   ├── aggregate-results.ps1          # Creates run and condition summaries
│   ├── analyze-repeatability.ps1      # Calculates repeatability and Baseline/Istio statistics
│   ├── create-repeatability-workbook.ps1  # Creates the repeatability Excel report
│   ├── create-comparison-workbook.ps1     # Creates the Baseline/Istio comparison Excel report
│   └── publish-generated-file.ps1     # Safely replaces generated files
├── monitoring/
│   ├── dashboards/                    # Grafana dashboards and Kustomize configuration
│   ├── values.yaml                    # kube-prometheus-stack Helm values
│   └── grafana-admin.env.example
├── scripts/
│   ├── build-and-push.ps1
│   ├── deploy-environment.ps1
│   ├── deploy-environment.sh
│   ├── deploy-monitoring.ps1
│   ├── deploy-monitoring.sh
│   └── format-powershell.ps1
├── tests/
│   └── regression.ps1                 # Isolated PowerShell regression tests
├── .gitignore
├── .prettierignore
├── .prettierrc.json
├── package.json
├── package-lock.json
└── README.md
```

Measurement data and generated reports are written under `results/`. This directory is intentionally excluded from Git.

## Prerequisites

### Local tools

Install the tools needed for the operations you plan to run:

- Docker Engine or Docker Desktop, and access to the container registry used by the image build script.
- `kubectl`, configured with a context that can access the target Kubernetes cluster.
- Windows PowerShell for the PowerShell benchmark and deployment scripts. The Bash deployment scripts can be run in WSL or another compatible Bash environment.
- k6 on the machine that executes the benchmark scripts.
- Helm for monitoring deployment.
- `jq` for the Bash deployment scripts.
- Microsoft Excel on Windows for generating either `.xlsx` report. Both workbook generators use Excel COM automation.

For formatting and formatting checks, also install Node.js/npm, the PowerShell `PSScriptAnalyzer` module, and `shfmt`. Prettier is installed through the project's npm dependencies.

The target Kubernetes cluster must have a working CNI and a usable default or explicitly configured StorageClass if the Prometheus persistent volume claim is expected to bind.

### Cluster components

- A Kubernetes cluster with permission to create namespaces, Secrets, Deployments, Services, and monitoring resources.
- Istio installed and `istiod` ready before deploying the application in `istio` mode.
- A reachable API endpoint and Prometheus endpoint from the machine running k6.

The monitoring deployment installs `kube-prometheus-stack` version `79.7.1` from the Prometheus Community Helm repository.

## Configuration

### Benchmark configuration

Edit `load-testing/benchmark.config.json` before running measurements:

```json
{
  "namespace": "service-mesh-study",
  "experimentName": "benchmark-v1",
  "baseUrl": "http://YOUR_API_HOST:YOUR_API_PORT",
  "prometheusUrl": "http://YOUR_PROMETHEUS_HOST:YOUR_PROMETHEUS_PORT",
  "scenarios": ["cpu", "db", "chain-cpu", "chain-db"],
  "vus": [1, 5, 10],
  "repeats": [1, 2, 3],
  "maxHttpFailureRate": 0,
  "minCheckPassRate": 1,
  "loadProfile": {
    "rampUp": "15s",
    "hold": "3m",
    "rampDown": "15s"
  },
  "pauseSeconds": 10
}
```

The example above uses placeholder URLs; the repository configuration contains environment-specific endpoint values. Replace the API and Prometheus URLs with endpoints reachable from the benchmark host. The `namespace` must match the application namespace used by the deployment script.

`maxHttpFailureRate` and `minCheckPassRate` are k6 thresholds between 0 and 1, applied over the entire run. The defaults reject any HTTP failure or failed check. A threshold violation makes the run fail and stops the batch. The direct `run-test.ps1` command also reads its endpoint, namespace, experiment and threshold defaults from this configuration; explicit parameters take precedence.

The total number of measurements in one mode is:

```text
number of scenarios × number of VU levels × number of repeat values
```

With the example configuration, this is `4 × 3 × 3 = 36` measurements per mode. Baseline and Istio together therefore require 72 measurements.

The orchestrator supports duration values expressed in seconds (`s`), minutes (`m`), or hours (`h`), for example `15s`, `3m`, or `1h`.

### PostgreSQL credentials

Create the local PostgreSQL environment file from the example:

```powershell
Copy-Item .\kubernetes\postgres-secret.env.example .\kubernetes\postgres-secret.env
```

Set non-empty values for:

```dotenv
POSTGRES_USER=postgres
POSTGRES_PASSWORD=replace-with-a-strong-password
POSTGRES_DB=service_db
```

The deployment script creates or updates the `postgres-secret` Kubernetes Secret from this file. The real file is ignored by Git and must not be committed.

### Grafana credentials

Create the local Grafana environment file:

```powershell
Copy-Item .\monitoring\grafana-admin.env.example .\monitoring\grafana-admin.env
```

Set non-empty values for:

```dotenv
GRAFANA_ADMIN_USER=admin
GRAFANA_ADMIN_PASSWORD=replace-with-a-strong-password
```

The monitoring deployment creates or updates the `grafana-admin` Kubernetes Secret. The real file is ignored by Git and must not be committed.

## Deployment

Run commands from the repository root unless stated otherwise. Check the active Kubernetes context before making cluster changes:

```powershell
kubectl config current-context
kubectl cluster-info
```

### 1. Build and push application images

The build script builds and pushes the API, CPU, and DB service images using the image names configured in `scripts/build-and-push.ps1`.

```powershell
docker login
.\scripts\build-and-push.ps1
```

The script requires registry permissions to push all configured images. Update the image names in the script and the Kubernetes manifests when using a different registry or namespace.

### 2. Deploy monitoring

PowerShell:

```powershell
.\scripts\deploy-monitoring.ps1 -DryRun
.\scripts\deploy-monitoring.ps1
```

Bash:

```bash
bash ./scripts/deploy-monitoring.sh --dry-run
bash ./scripts/deploy-monitoring.sh
```

The monitoring deployment:

- creates the `monitoring` namespace if necessary;
- creates or updates the `grafana-admin` Secret;
- installs or upgrades `kube-prometheus-stack` version `79.7.1`;
- applies the Grafana dashboard ConfigMaps from `monitoring/dashboards`;
- waits for the Grafana Deployment and checks the dashboard ConfigMaps.

The configured NodePorts are:

| Component  | NodePort |
| ---------- | -------: |
| Grafana    |  `30900` |
| Prometheus |  `30901` |

The cluster must be able to provision the Prometheus storage request configured in `monitoring/values.yaml` (20 GiB, 15-day retention).

### 3. Deploy the application

Choose the deployment mode explicitly. The script applies the application manifests to the namespace configured in `benchmark.config.json`, creates or updates the PostgreSQL Secret, restarts the application Deployments, waits for their rollouts, and verifies sidecar injection.

PowerShell — Baseline:

```powershell
.\scripts\deploy-environment.ps1 -Mode baseline -DryRun
.\scripts\deploy-environment.ps1 -Mode baseline
```

PowerShell — Istio:

```powershell
.\scripts\deploy-environment.ps1 -Mode istio -DryRun
.\scripts\deploy-environment.ps1 -Mode istio
```

Bash equivalents:

```bash
bash ./scripts/deploy-environment.sh --mode baseline --dry-run
bash ./scripts/deploy-environment.sh --mode baseline

bash ./scripts/deploy-environment.sh --mode istio --dry-run
bash ./scripts/deploy-environment.sh --mode istio
```

For `istio` mode, `istiod` must already be deployed and ready in `istio-system`.

**NodePort conflict:** the API Service uses NodePort `30000`. NodePorts are cluster-wide, not namespace-specific. The deployment scripts check all Services for a conflict, except the target namespace's own `api-service`, and stop if one is detected. Resolve any existing conflicting Service deliberately before deploying; the scripts do not delete resources from the `default` namespace. Check the current allocation with:

```powershell
kubectl get services --all-namespaces -o wide
```

The API endpoint configured in `benchmark.config.json` must route to the API Service on NodePort `30000` (or to an external port forwarded to it).

### 4. Verify the deployment

```powershell
kubectl get pods -n service-mesh-study -o wide
kubectl get services -n service-mesh-study
kubectl get pods -n monitoring -o wide
```

Use the namespace from `benchmark.config.json` if it differs from `service-mesh-study`.

Before a full batch, run a short health scenario against the configured endpoint:

```powershell
.\load-testing\run-test.ps1 -Scenario health -VUs 1 -Duration 10s -RampUpDuration 1s -RampDownDuration 1s -Mesh disabled
```

For an Istio smoke test, use `-Mesh enabled` after deploying in Istio mode. Confirm that the run completes and that Prometheus metrics are collected before starting a full benchmark.

## Running benchmarks

The orchestrator reads `load-testing/benchmark.config.json`, creates the run plan, estimates the execution time, requests explicit confirmation, and records a manifest and log for the batch. It stops the batch if an individual measurement fails.

### Baseline batch

First deploy the application in Baseline mode, then run:

```powershell
.\load-testing\run-benchmarks.ps1 -Mode baseline -DryRun
.\load-testing\run-benchmarks.ps1 -Mode baseline
```

### Istio batch

Switch the application namespace to Istio mode, then run:

```powershell
.\scripts\deploy-environment.ps1 -Mode istio
.\load-testing\run-benchmarks.ps1 -Mode istio -DryRun
.\load-testing\run-benchmarks.ps1 -Mode istio
```

Type `RUN` when prompted to start the measurements. The dry-run option displays the planned runs without starting them.

Each batch stores a copy of the configuration used, a CSV manifest, a batch log, and per-run standard output/error logs under:

```text
results/<experimentName>/batches/<mode>/<timestamp>-<unique-id>/
```

Individual measurement files are stored under:

```text
results/<experimentName>/runs/<run-id>/
```

Each run contains metadata, k6 summary and time-series data, Prometheus query results, and the generated k6 HTML report when available.

Run IDs are unique. Batch manifests record the exact result directory. Repeated successful runs with the same mode, scenario, VU and repetition are not automatically chosen: select the intended run IDs explicitly when aggregating.

## Result processing and reports

Run the processing scripts in the following order after collecting both Baseline and Istio measurements for the same experiment configuration.

### 1. Aggregate raw results

```powershell
.\load-testing\aggregate-results.ps1
```

If successful reruns overlap, provide all run IDs to include, across both modes:

```powershell
.\load-testing\aggregate-results.ps1 -RunIds 'baseline-run-id','istio-run-id'
```

The aggregator rejects duplicate completed conditions, stages output before publishing it, and retains prior CSVs when processing fails. Each CSV is replaced individually; concurrent readers or an interrupted process can still observe a mixture of generations. Do not read the output while aggregation is running. Input and output directories can be overridden with `-RunsPath` and `-OutputDir`. Complete measurements must match the configured experiment, namespace, endpoint, workload profile and thresholds. Runs with incomplete k6 or Prometheus data are excluded from condition statistics and analysis; malformed Prometheus JSON aborts aggregation. Older runs without the required profile and threshold metadata must be rerun or explicitly migrated before aggregation; older summary CSVs require reaggregation.

Run isolated regression tests on Windows PowerShell 5.1 without accessing the experiment results:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\regression.ps1
```

The aggregator reads the experiment configured in `benchmark.config.json` and creates:

```text
results/<experimentName>/aggregated/
├── run-summary.csv
├── condition-summary.csv
└── timeseries.csv
```

`run-summary.csv` contains one row per measurement. `condition-summary.csv` groups results by scenario, VU level, mesh mode, and load profile. `timeseries.csv` contains the exported k6 and Prometheus time-series samples with stable-window indicators.

### 2. Analyze repeatability and compare modes

```powershell
.\load-testing\analyze-repeatability.ps1
```

The analyzer uses the aggregated run summary and produces:

```text
results/<experimentName>/analysis/
├── run-details.csv
├── repeatability-stats.csv
├── baseline-istio-comparison.csv
└── skipped-runs.csv
```

The analyzer also stages all CSVs before publication and rolls back replacements if publication fails. Like aggregation, publication is atomic per file, not across the entire set; do not read these outputs while analysis is running.

The analysis calculates mean, median, minimum, maximum, range, sample standard deviation, and coefficient of variation (CV) for each configured metric, mode, scenario, and VU level. It also creates Baseline-versus-Istio comparisons for scenario/VU/metric combinations that have valid results in both modes. Runs that cannot be included are recorded in `skipped-runs.csv` with their skip reasons.

The analysis covers seven k6 metrics and sixteen Prometheus resource metrics:

- k6: stable request count, throughput, average response time, P50 response time, P95 response time, HTTP failure rate, and check pass rate;
- resource metrics: application-container and pod-level CPU and memory averages for API, CPU, DB, and PostgreSQL.

### 3. Generate the repeatability workbook

```powershell
.\load-testing\create-repeatability-workbook.ps1
```

Output:

```text
results/<experimentName>/analysis/repeatability-analysis.xlsx
```

The repeatability workbook uses `run-details.csv` and creates four metric tables: P95 latency, throughput (RPS), application CPU, and application memory. It adapts the tables to the configured VU levels and available repetitions, shows the individual runs, and highlights potential outliers. The CSV analysis files remain the source for the full set of calculated repeatability statistics. Run the workbook generator on Windows with desktop Microsoft Excel installed.

### 4. Generate the Baseline-versus-Istio comparison workbook

```powershell
.\load-testing\create-comparison-workbook.ps1
```

By default, the comparison workbook reads:

```text
results/<experimentName>/analysis/baseline-istio-comparison.csv
results/<experimentName>/analysis/run-details.csv
```

and writes:

```text
results/<experimentName>/analysis/service-mesh-comparison.xlsx
```

The script accepts optional parameters:

```powershell
# Select another experiment name from the configured results directory.
.\load-testing\create-comparison-workbook.ps1 -ExperimentName benchmark-v1

# Override the config, input CSVs, or output workbook path.
.\load-testing\create-comparison-workbook.ps1 `
    -ConfigPath .\load-testing\benchmark.config.json `
    -InputPath .\results\benchmark-v1\analysis\baseline-istio-comparison.csv `
    -RunDetailsPath .\results\benchmark-v1\analysis\run-details.csv `
    -OutputPath .\results\benchmark-v1\analysis\service-mesh-comparison.xlsx
```

Relative `ConfigPath`, `InputPath`, `RunDetailsPath`, and `OutputPath` values are resolved from the repository root. By default, `run-details.csv` is read beside the comparison CSV. The two inputs must come from the same analysis. The workbook contains three worksheets:

| Worksheet     | Contents                                                                                                                                                                                                       |
| ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Performance` | Average, P50 and P95 response times; completed requests; throughput; HTTP failure rate; check pass rate. Includes Baseline and Istio means, differences, relative changes, medians, CV values, and run counts. |
| `CPU`         | Per-service Baseline and Istio application CPU, application change, estimated proxy CPU, total pod CPU, and pod overhead.                                                                                      |
| `Memory`      | Per-service Baseline and Istio application memory, application change, estimated proxy memory, total pod memory, and pod overhead.                                                                             |

CPU values are displayed in mCPU and memory values in MiB. Resource comparisons pair Baseline and Istio by scenario, VU, and repeat number; each run supplies both its application and pod value. Missing values or unmatched repetitions cause an error rather than a partial average. Proxy estimates are averaged per-run Istio pod-minus-application differences, and pod overhead is the average of paired Istio-minus-Baseline pod differences. Repeat numbers provide an explicit matching key, not proof that the measurements were taken simultaneously or under identical external conditions.

Both Excel generators require the Microsoft Excel desktop application on Windows because they use Excel COM automation.

## Measurement and interpretation notes

- Baseline and Istio batches should use the same scenarios, VU levels, repetition numbers, and load profile when they are compared.
- The orchestrator stores a configuration snapshot with each batch. Keep that snapshot with the results when interpreting or reproducing measurements.
- Performance summaries are calculated over the stable measurement window rather than treating ramp-up and ramp-down as steady-state load.
- The window is anchored to the UTC time immediately before launching k6, plus the configured ramp-up. Process startup delay can make this differ from the executor's actual start; the first emitted sample does not change the window.
- CPU rate metrics use a rolling Prometheus rate window; the aggregation script skips the first 60 seconds of the stable interval for these CPU averages.
- The PostgreSQL manifest uses `emptyDir` storage. Database contents are therefore not persistent across pod recreation. The benchmark environment should be initialized consistently before each measurement series.
- Istio sidecars add their own CPU and memory usage. The dashboards and exported Prometheus metrics include application- and pod-level measurements so that these can be inspected separately.
- The estimated proxy CPU and memory values in the comparison workbook are averages of per-run pod-minus-application differences. Treat them as estimates, not direct per-proxy measurements.
- A successful k6 run does not by itself guarantee that Prometheus returned usable metrics. Check both statuses in the run metadata and in the batch manifest.
- The performance comparison reports descriptive statistics. Differences between Baseline and Istio do not by themselves establish statistical significance or exclusive causality.

## Grafana dashboards

The monitoring stack provisions the following dashboards:

- `overview`
- `performance`
- `api-service`
- `cpu-service`
- `db-service`
- `postgresql`

Dashboard JSON files are managed through `monitoring/dashboards/kustomization.yaml` and loaded by the Grafana dashboard sidecar using the `grafana_dashboard: "1"` label.

Select the application namespace using the `Namespace` variable at the top of each dashboard.

## Formatting and validation

Install the npm dependencies first:

```powershell
npm ci
```

Format the supported project files:

```powershell
npm run format
```

Check formatting without modifying files:

```powershell
npm run format:check
```

The formatting commands use Prettier for supported text/configuration files, `PSScriptAnalyzer`'s formatter for PowerShell scripts, and `shfmt` for the Bash deployment scripts. The `results/` directory and generated data are excluded from formatting.

If `shfmt` is unavailable, the full formatting check is incomplete; Bash syntax can still be checked separately with `bash -n`. Helm deployment validation must be performed in the environment where Helm and cluster access are available; a local Kustomize check does not validate the Helm release.

Before deploying or running benchmarks, use the deployment and benchmark `-DryRun` options to inspect the intended operations and planned measurements. A dry run does not replace a real deployment or a completed benchmark validation.

## Security and generated data

Do not commit real credentials or generated measurement data.

The repository `.gitignore` excludes:

- `results/` and generated reports;
- local environment files and the two real Kubernetes/Grafana credential files;
- common Python/Node.js caches, temporary files, logs, and Excel lock files.

Only the `.env.example` credential templates should be committed. Replace all example passwords before deployment. Never commit `kubernetes/postgres-secret.env` or `monitoring/grafana-admin.env`.

## Typical end-to-end workflow

```text
Configure benchmark.config.json and local Secret files
                    ↓
              Build and push images
                    ↓
               Deploy monitoring
                    ↓
        Deploy application in Baseline mode
                    ↓
              Run Baseline batch
                    ↓
          Deploy application in Istio mode
                    ↓
               Run Istio batch
                    ↓
              Aggregate results
                    ↓
       Analyze repeatability and compare modes
                    ↓
      Generate repeatability Excel workbook
                    ↓
     Generate Baseline/Istio comparison workbook
```
