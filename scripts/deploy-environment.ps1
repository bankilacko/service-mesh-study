param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("baseline", "istio")]
    [string]$Mode,

    [string]$ConfigPath,

    [string]$SecretFile,

    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

# --------------------------------------------------
# Paths and configuration
# --------------------------------------------------

$ProjectRoot = Split-Path -Parent $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ProjectRoot "load-testing/benchmark.config.json"
}

if ([string]::IsNullOrWhiteSpace($SecretFile)) {
    $SecretFile = Join-Path $ProjectRoot "kubernetes/postgres-secret.env"
}

$KubernetesDir = Join-Path $ProjectRoot "kubernetes"

$ManifestFiles = @(
    "postgres.yaml",
    "cpu-service.yaml",
    "db-service.yaml",
    "api-service.yaml"
)

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Benchmark configuration not found: $ConfigPath"
}

if (-not (Test-Path -LiteralPath $SecretFile)) {
    throw "PostgreSQL Secret file not found: $SecretFile"
}

$Config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 |
    ConvertFrom-Json -ErrorAction Stop

$Namespace = [string]$Config.namespace

if (
    [string]::IsNullOrWhiteSpace($Namespace) -or
    $Namespace.Length -gt 63 -or
    $Namespace -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
) {
    throw "Invalid namespace in benchmark configuration: $Namespace"
}

foreach ($Manifest in $ManifestFiles) {
    $ManifestPath = Join-Path $KubernetesDir $Manifest

    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        throw "Kubernetes manifest not found: $ManifestPath"
    }
}

# --------------------------------------------------
# Validate PostgreSQL environment file
# --------------------------------------------------

$SecretContent = Get-Content -Path $SecretFile -Encoding UTF8

$RequiredKeys = @(
    "POSTGRES_USER",
    "POSTGRES_PASSWORD",
    "POSTGRES_DB"
)

$SecretValues = @{}

foreach ($Line in $SecretContent) {
    if (
        [string]::IsNullOrWhiteSpace($Line) -or
        $Line.TrimStart().StartsWith("#")
    ) {
        continue
    }

    if ($Line -match '^([A-Z_][A-Z0-9_]*)=(.*)$') {
        $SecretValues[$Matches[1]] = $Matches[2]
    }
}

foreach ($Key in $RequiredKeys) {
    if (
        -not $SecretValues.ContainsKey($Key) -or
        [string]::IsNullOrWhiteSpace($SecretValues[$Key])
    ) {
        throw "Missing or empty value in PostgreSQL Secret file: $Key"
    }
}

# --------------------------------------------------
# Deployment mode
# --------------------------------------------------

switch ($Mode) {
    "baseline" {
        $MeshLabel = "disabled"
        $ModeDescription = "Baseline (Istio injection disabled)"
    }

    "istio" {
        $MeshLabel = "enabled"
        $ModeDescription = "Istio (sidecar injection enabled)"
    }
}

# --------------------------------------------------
# Dry run
# --------------------------------------------------

Write-Host ""
Write-Host "========================================"
Write-Host "Service Mesh Study deployment"
Write-Host "========================================"
Write-Host "Mode:       $ModeDescription"
Write-Host "Namespace:  $Namespace"
Write-Host "Config:     $ConfigPath"
Write-Host "Secret:     $SecretFile"
Write-Host ""

Write-Host "Manifests:"
foreach ($Manifest in $ManifestFiles) {
    Write-Host "  - $Manifest"
}

Write-Host ""

if ($DryRun) {
    Write-Host "DRY RUN: no Kubernetes changes were made."
    return
}

# --------------------------------------------------
# Kubernetes helpers
# --------------------------------------------------

if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
    throw "kubectl was not found on PATH."
}

function Invoke-Kubectl {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$KubectlArguments
    )

    & kubectl @KubectlArguments

    if ($LASTEXITCODE -ne 0) {
        throw "kubectl command failed: kubectl $($KubectlArguments -join ' ')"
    }
}

# --------------------------------------------------
# Cluster checks
# --------------------------------------------------

$CurrentContext = & kubectl config current-context

if ($LASTEXITCODE -ne 0) {
    throw "Failed to get the Kubernetes context."
}

Write-Host "Active Kubernetes context: $CurrentContext"

Invoke-Kubectl -KubectlArguments @("cluster-info")

# Istio mode requires a running Istiod deployment.
if ($Mode -eq "istio") {
    Invoke-Kubectl -KubectlArguments @(
        "get",
        "deployment",
        "istiod",
        "-n",
        "istio-system"
    )

    Invoke-Kubectl -KubectlArguments @(
        "rollout",
        "status",
        "deployment/istiod",
        "-n",
        "istio-system",
        "--timeout=120s"
    )
}

# --------------------------------------------------
# Check NodePort availability
# --------------------------------------------------

# The API Service currently uses NodePort 30000.
# NodePorts are cluster-wide, not namespace-specific.

$ApiNodePort = 30000

$ServiceJson = & kubectl get services --all-namespaces -o json

if ($LASTEXITCODE -ne 0) {
    throw "Failed to get Kubernetes Service resources."
}

$Services = ($ServiceJson -join "`n") | ConvertFrom-Json

foreach ($Service in $Services.items) {
    if ($Service.metadata.namespace -eq $Namespace -and
        $Service.metadata.name -eq "api-service") {
        continue
    }

    foreach ($Port in $Service.spec.ports) {
        if (
            $null -ne $Port.nodePort -and
            [int]$Port.nodePort -eq $ApiNodePort
        ) {
            throw (
                "NodePort $ApiNodePort is already in use: " +
                "$($Service.metadata.namespace)/$($Service.metadata.name). " +
                "A NodePort is unique across the cluster. " +
                "This Service must be handled before deployment."
            )
        }
    }
}

# --------------------------------------------------
# Create namespace
# --------------------------------------------------

$null = & kubectl get namespace $Namespace 2>$null
$NamespaceExists = ($LASTEXITCODE -eq 0)

if (-not $NamespaceExists) {
    Write-Host "Creating namespace: $Namespace"

    Invoke-Kubectl -KubectlArguments @(
        "create",
        "namespace",
        $Namespace
    )
}
else {
    Write-Host "Namespace already exists: $Namespace"
}

# --------------------------------------------------
# Configure Istio injection
# --------------------------------------------------

if ($Mode -eq "istio") {
    Write-Host "Enabling Istio injection..."

    Invoke-Kubectl -KubectlArguments @(
        "label",
        "namespace",
        $Namespace,
        "istio-injection=enabled",
        "--overwrite"
    )
}
else {
    $CurrentInjectionLabel = & kubectl get namespace $Namespace `
        -o "jsonpath={.metadata.labels.istio-injection}"

    if ($LASTEXITCODE -ne 0) {
        throw "Failed to get the namespace's Istio label."
    }

    if ($CurrentInjectionLabel -eq "enabled") {
        Write-Host "Removing the Istio injection label..."

        Invoke-Kubectl -KubectlArguments @(
            "label",
            "namespace",
            $Namespace,
            "istio-injection-"
        )
    }
    else {
        Write-Host "Istio injection is already disabled."
    }
}

# --------------------------------------------------
# Create or update PostgreSQL Secret
# --------------------------------------------------

Write-Host ""
Write-Host "Creating/updating PostgreSQL Secret..."

$SecretYaml = & kubectl create secret generic postgres-secret `
    --namespace $Namespace `
    "--from-env-file=$SecretFile" `
    --dry-run=client `
    -o yaml

if ($LASTEXITCODE -ne 0) {
    throw "Failed to generate the PostgreSQL Secret."
}

$SecretYaml | & kubectl apply -f -

if ($LASTEXITCODE -ne 0) {
    throw "Failed to apply the PostgreSQL Secret."
}

# --------------------------------------------------
# Apply application manifests
# --------------------------------------------------

foreach ($Manifest in $ManifestFiles) {
    $ManifestPath = Join-Path $KubernetesDir $Manifest

    Write-Host ""
    Write-Host "Applying manifest: $Manifest"

    Invoke-Kubectl -KubectlArguments @(
        "apply",
        "--namespace",
        $Namespace,
        "-f",
        $ManifestPath
    )
}

# --------------------------------------------------
# Restart deployments
# --------------------------------------------------

# This guarantees that every pod uses the selected
# Istio injection mode, including PostgreSQL.

$Deployments = @(
    "api-service",
    "cpu-service",
    "db-service",
    "postgres"
)

Write-Host ""
Write-Host "Restarting deployments..."

$RestartArguments = @(
    "rollout",
    "restart"
) + @(
    $Deployments | ForEach-Object {
        "deployment/$_"
    }
) + @(
    "-n",
    $Namespace
)

Invoke-Kubectl -KubectlArguments $RestartArguments

# --------------------------------------------------
# Wait for rollouts
# --------------------------------------------------

foreach ($Deployment in $Deployments) {
    Write-Host ""
    Write-Host "Checking rollout: $Deployment"

    Invoke-Kubectl -KubectlArguments @(
        "rollout",
        "status",
        "deployment/$Deployment",
        "-n",
        $Namespace,
        "--timeout=180s"
    )
}

# --------------------------------------------------
# Verify Istio sidecar injection
# --------------------------------------------------

Write-Host ""
Write-Host "Checking Istio sidecar injection..."

$PodsJson = & kubectl get pods -n $Namespace -o json

if ($LASTEXITCODE -ne 0) {
    throw "Failed to retrieve application pods."
}

$Pods = ($PodsJson -join "`n") | ConvertFrom-Json

foreach ($Deployment in $Deployments) {

    $AppPods = @(
        $Pods.items | Where-Object {
            $_.metadata.labels.app -eq $Deployment
        }
    )

    if ($AppPods.Count -eq 0) {
        throw "No pod found for this application: $Deployment"
    }

    $ProxyPodCount = 0

    foreach ($Pod in $AppPods) {
        $ProxyContainers = @(
            $Pod.spec.containers | Where-Object {
                $_.name -eq "istio-proxy"
            }
        )

        if ($ProxyContainers.Count -gt 0) {
            $ProxyPodCount++
        }
    }

    if ($Mode -eq "istio" -and $ProxyPodCount -ne $AppPods.Count) {
        throw "Not all $Deployment pods have an Istio sidecar."
    }

    if ($Mode -eq "baseline" -and $ProxyPodCount -gt 0) {
        throw "Unexpected Istio sidecar found in baseline mode: $Deployment"
    }

    Write-Host "$Deployment : $($AppPods.Count) pod, $ProxyPodCount Istio proxy"
}

# --------------------------------------------------
# Final status
# --------------------------------------------------

Write-Host ""
Write-Host "========================================"
Write-Host "Deployment successful"
Write-Host "========================================"
Write-Host "Mode:      $Mode"
Write-Host "Namespace: $Namespace"
Write-Host "NodePort:  $ApiNodePort"
Write-Host ""

Invoke-Kubectl -KubectlArguments @(
    "get",
    "pods",
    "-n",
    $Namespace,
    "-o",
    "wide"
)

Write-Host ""
Write-Host "API endpoint: $($Config.baseUrl)"
Write-Host ""