param(
    [string]$SecretFile,
    [string]$ValuesFile,
    [string]$DashboardDir,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

# --------------------------------------------------
# Configuration
# --------------------------------------------------

$ProjectRoot = Split-Path -Parent $PSScriptRoot

$MonitoringNamespace = "monitoring"
$ReleaseName = "prometheus"
$ChartRepository = "https://prometheus-community.github.io/helm-charts"
$ChartReference = "prometheus-community/kube-prometheus-stack"
$ChartVersion = "79.7.1"

if ([string]::IsNullOrWhiteSpace($SecretFile)) {
    $SecretFile = Join-Path $ProjectRoot "monitoring/grafana-admin.env"
}

if ([string]::IsNullOrWhiteSpace($ValuesFile)) {
    $ValuesFile = Join-Path $ProjectRoot "monitoring/values.yaml"
}

if ([string]::IsNullOrWhiteSpace($DashboardDir)) {
    $DashboardDir = Join-Path $ProjectRoot "monitoring/dashboards"
}

# --------------------------------------------------
# Validation
# --------------------------------------------------

foreach ($File in @($SecretFile, $ValuesFile)) {
    if (-not (Test-Path -LiteralPath $File)) {
        throw "Required file not found: $File"
    }
}

$KustomizationFile = Join-Path $DashboardDir "kustomization.yaml"

if (-not (Test-Path -LiteralPath $KustomizationFile)) {
    throw "Dashboard Kustomization file not found: $KustomizationFile"
}

$SecretValues = @{}

foreach ($Line in Get-Content -Path $SecretFile -Encoding UTF8) {
    if (
        [string]::IsNullOrWhiteSpace($Line) -or
        $Line.TrimStart().StartsWith("#")
    ) {
        continue
    }

    if ($Line -match '^(GRAFANA_ADMIN_USER|GRAFANA_ADMIN_PASSWORD)=(.*)$') {
        $SecretValues[$Matches[1]] = $Matches[2]
    }
}

foreach ($Key in @("GRAFANA_ADMIN_USER", "GRAFANA_ADMIN_PASSWORD")) {
    if (
        -not $SecretValues.ContainsKey($Key) -or
        [string]::IsNullOrWhiteSpace($SecretValues[$Key])
    ) {
        throw "Missing or empty value in the Grafana Secret file: $Key"
    }
}

foreach ($Command in @("kubectl", "helm")) {
    if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) {
        throw "Required command not found: $Command"
    }
}

# --------------------------------------------------
# Helper
# --------------------------------------------------

function Invoke-CheckedCommand {
    param(
        [Parameter(Mandatory)]
        [string]$Command,

        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    & $Command @Arguments

    if ($LASTEXITCODE -ne 0) {
        throw "Command failed: $Command $($Arguments -join ' ')"
    }
}

# --------------------------------------------------
# Deployment plan
# --------------------------------------------------

Write-Host ""
Write-Host "========================================"
Write-Host "Service Mesh Study monitoring"
Write-Host "========================================"
Write-Host "Helm release:  $ReleaseName"
Write-Host "Chart:         $ChartReference"
Write-Host "Chart version: $ChartVersion"
Write-Host "Namespace:     $MonitoringNamespace"
Write-Host "Values:        $ValuesFile"
Write-Host "Dashboards:    $DashboardDir"
Write-Host "Grafana Secret: $SecretFile"
Write-Host ""

$DashboardNames = @(
    "api-service",
    "cpu-service",
    "db-service",
    "overview",
    "performance",
    "postgresql"
)

Write-Host "Dashboards:"
foreach ($Name in $DashboardNames) {
    Write-Host "  - $Name"
}

if ($DryRun) {
    Write-Host ""
    Write-Host "DRY RUN: no Kubernetes or Helm changes were made."
    return
}

# --------------------------------------------------
# Cluster connection
# --------------------------------------------------

$CurrentContext = & kubectl config current-context

if ($LASTEXITCODE -ne 0) {
    throw "Failed to get the Kubernetes context."
}

Write-Host ""
Write-Host "Active Kubernetes context: $CurrentContext"

Invoke-CheckedCommand -Command "kubectl" -Arguments @("cluster-info")

# --------------------------------------------------
# Namespace
# --------------------------------------------------

$null = & kubectl get namespace $MonitoringNamespace 2>$null

if ($LASTEXITCODE -ne 0) {
    Write-Host "Creating monitoring namespace..."

    Invoke-CheckedCommand -Command "kubectl" -Arguments @(
        "create",
        "namespace",
        $MonitoringNamespace
    )
}
else {
    Write-Host "The monitoring namespace already exists."
}

# --------------------------------------------------
# Helm repository
# --------------------------------------------------

Write-Host ""
Write-Host "Configuring the Prometheus Community Helm repository..."

Invoke-CheckedCommand -Command "helm" -Arguments @(
    "repo",
    "add",
    "prometheus-community",
    $ChartRepository,
    "--force-update"
)

Invoke-CheckedCommand -Command "helm" -Arguments @(
    "repo",
    "update",
    "prometheus-community"
)

# --------------------------------------------------
# Grafana Secret
# --------------------------------------------------

Write-Host ""
Write-Host "Creating or updating the Grafana admin Secret..."

$SecretYaml = & kubectl create secret generic grafana-admin `
    --namespace $MonitoringNamespace `
    "--from-env-file=$SecretFile" `
    --dry-run=client `
    -o yaml

if ($LASTEXITCODE -ne 0) {
    throw "Failed to generate the Grafana Secret."
}

$SecretYaml | & kubectl apply -f -

if ($LASTEXITCODE -ne 0) {
    throw "Failed to apply the Grafana Secret."
}

# --------------------------------------------------
# Helm deployment
# --------------------------------------------------

Write-Host ""
Write-Host "Installing or upgrading kube-prometheus-stack..."

$HelmArguments = @(
    "upgrade",
    "--install",
    $ReleaseName,
    $ChartReference,
    "--version",
    $ChartVersion,
    "--namespace",
    $MonitoringNamespace,
    "--values",
    $ValuesFile,
    "--wait",
    "--timeout",
    "10m"
)

Invoke-CheckedCommand -Command "helm" -Arguments $HelmArguments

# --------------------------------------------------
# Grafana dashboard ConfigMaps
# --------------------------------------------------

Write-Host ""
Write-Host "Applying Grafana dashboard ConfigMaps..."

Invoke-CheckedCommand -Command "kubectl" -Arguments @(
    "apply",
    "-k",
    $DashboardDir
)

# --------------------------------------------------
# Verification
# --------------------------------------------------

Write-Host ""
Write-Host "Checking the Grafana rollout..."

Invoke-CheckedCommand -Command "kubectl" -Arguments @(
    "rollout",
    "status",
    "deployment/prometheus-grafana",
    "-n",
    $MonitoringNamespace,
    "--timeout=180s"
)

Write-Host ""
Write-Host "Checking dashboard ConfigMaps..."

foreach ($Name in $DashboardNames) {
    $ConfigMapName = "grafana-dashboard-$Name"

    Invoke-CheckedCommand -Command "kubectl" -Arguments @(
        "get",
        "configmap",
        $ConfigMapName,
        "-n",
        $MonitoringNamespace
    )
}

# --------------------------------------------------
# Final status
# --------------------------------------------------

Write-Host ""
Write-Host "========================================"
Write-Host "Monitoring deployment successful"
Write-Host "========================================"

Invoke-CheckedCommand -Command "helm" -Arguments @(
    "status",
    $ReleaseName,
    "-n",
    $MonitoringNamespace
)

Write-Host ""
Write-Host "Grafana:    NodePort 30900"
Write-Host "Prometheus: NodePort 30901"
Write-Host "Dashboards: $($DashboardNames.Count)"
Write-Host ""