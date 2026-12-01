param(
    [string]$Scenario = "health",
    [ValidateRange(1, 2147483647)]
    [int]$VUs = 1,
    [string]$Duration = "10s",
    [string]$RampUpDuration = "15s",
    [string]$RampDownDuration = "15s",
    [string]$BaseUrl = "http://152.66.245.139:22290",
    [ValidateSet("enabled", "disabled", "unknown", "not-applicable")]
    [string]$Mesh = "unknown",
    [string]$PrometheusUrl = "http://152.66.245.139:22293",
    [ValidateLength(1, 63)]
    [ValidatePattern('^[a-z0-9]([-a-z0-9]*[a-z0-9])?$')]
    [string]$Namespace = "service-mesh-study",
    [ValidateLength(1, 63)]
    [ValidatePattern('^[a-z0-9]([-a-z0-9]*[a-z0-9])?$')]
    [string]$ExperimentName = "benchmark-v1",
    [ValidateRange(1, 10000)]
    [int]$Repeat = 1,
    [ValidatePattern('^[0-9a-f]{32}$')]
    [string]$RunId = ([guid]::NewGuid().ToString("N")),
    [ValidateRange(0.0, 1.0)]
    [double]$MaxHttpFailureRate = 0.0,
    [ValidateRange(0.0, 1.0)]
    [double]$MinCheckPassRate = 1.0,
    [string]$ConfigPath
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot "benchmark.config.json"
}
if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    throw "Benchmark configuration not found: $ConfigPath"
}
$Config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
foreach ($Setting in @(
        @{ Parameter = "BaseUrl"; Property = "baseUrl" },
        @{ Parameter = "PrometheusUrl"; Property = "prometheusUrl" },
        @{ Parameter = "Namespace"; Property = "namespace" },
        @{ Parameter = "ExperimentName"; Property = "experimentName" },
        @{ Parameter = "MaxHttpFailureRate"; Property = "maxHttpFailureRate" },
        @{ Parameter = "MinCheckPassRate"; Property = "minCheckPassRate" }
    )) {
    if (-not $PSBoundParameters.ContainsKey($Setting.Parameter)) {
        $Value = $Config.($Setting.Property)
        if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
            throw "Missing configuration value: $($Setting.Property)"
        }
        Set-Variable -Name $Setting.Parameter -Value $Value -ErrorAction Stop
    }
}

$BudapestTimeZone = [TimeZoneInfo]::FindSystemTimeZoneById(
    "Central Europe Standard Time"
)

function Get-BudapestTimestamp {
    return [TimeZoneInfo]::ConvertTime(
        [DateTimeOffset]::UtcNow,
        $BudapestTimeZone
    ).ToString("o")
}

function Convert-K6DurationToSeconds {
    param(
        [Parameter(Mandatory)]
        [string]$Value
    )

    if ($Value -notmatch '^(\d+)(s|m|h)$') {
        throw "Unsupported duration: $Value. Examples: 15s, 3m, 1h."
    }

    $Amount = [int]$Matches[1]
    $Unit = $Matches[2]

    switch ($Unit) {
        "s" { return $Amount }
        "m" { return $Amount * 60 }
        "h" { return $Amount * 3600 }
    }
}

$RampUpSeconds = Convert-K6DurationToSeconds $RampUpDuration
$HoldSeconds = Convert-K6DurationToSeconds $Duration
$RampDownSeconds = Convert-K6DurationToSeconds $RampDownDuration
if ($HoldSeconds -le 0) {
    throw "The hold duration must be positive."
}

# Project root
$ProjectRoot = Split-Path -Parent $PSScriptRoot

# k6 scenario
$ScenarioFile = Join-Path $PSScriptRoot "scenarios/$Scenario.js"

if (-not (Test-Path $ScenarioFile)) {
    throw "k6 scenario not found: $ScenarioFile"
}

# Create the results directory
$ResultDir = Join-Path $ProjectRoot "results/$ExperimentName/runs/$RunId"

New-Item -ItemType Directory -Path $ResultDir -ErrorAction Stop |
    Out-Null

$MetadataPath = Join-Path $ResultDir "metadata.json"
$SummaryPath = Join-Path $ResultDir "k6-summary.json"
$MetricsPath = Join-Path $ResultDir "prometheus-metrics.json"
$HtmlReportPath = Join-Path $ResultDir "k6-report.html"
$K6TimeseriesPath = Join-Path $ResultDir "k6-timeseries.json"

# Measurement metadata
$Metadata = [ordered]@{
    test_id                  = $RunId
    repeat                   = $Repeat
    experiment_name          = $ExperimentName
    scenario                 = $Scenario
    base_url                 = $BaseUrl
    prometheus_url           = $PrometheusUrl
    namespace                = $Namespace
    vus                      = $VUs
    hold_duration            = $Duration
    load_profile             = "ramping-vus"
    ramp_up_duration         = $RampUpDuration
    ramp_down_duration       = $RampDownDuration
    service_mesh             = $Mesh
    workload_model           = "closed_concurrency"
    max_http_failure_rate    = $MaxHttpFailureRate
    min_check_pass_rate      = $MinCheckPassRate
    cpu_rate_window_seconds  = 60
    prometheus_step_seconds  = 15
    prometheus_empty_metrics = @()
    started_at               = (Get-BudapestTimestamp)
    started_at_utc           = [DateTimeOffset]::UtcNow.ToString("o")
    test_started_at          = $null
    test_started_at_utc      = $null
    test_finished_at         = $null
    test_finished_at_utc     = $null
    finished_at              = $null
    finished_at_utc          = $null
    status                   = "running"
    prometheus_status        = "pending"
    ramp_up_seconds          = $RampUpSeconds
    hold_duration_seconds    = $HoldSeconds
    ramp_down_seconds        = $RampDownSeconds
    stable_window_start_unix = $null
    stable_window_end_unix   = $null
    stable_window_start_utc  = $null
    stable_window_end_utc    = $null
    stable_window_start_hu   = $null
    stable_window_end_hu     = $null
}

$Metadata |
    ConvertTo-Json -Depth 10 |
    Set-Content -Path $MetadataPath -Encoding utf8

Write-Host ""
Write-Host "Scenario:   $Scenario"
Write-Host "VUs:        $VUs"
Write-Host "Hold duration: $Duration"
Write-Host "Mesh:       $Mesh"
Write-Host "Namespace:  $Namespace"
Write-Host "Results:    $ResultDir"
Write-Host ""

# Prometheus time series to query.
# app_* measures the application container only.
# pod_* aggregates all non-empty, non-POD containers in the pod.
$Queries = [ordered]@{
    api_app_cpu_mcpu        = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"api-service-.*",container="api-service"}[1m])) * 1000'
    api_pod_cpu_mcpu        = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"api-service-.*",container!="",container!="POD"}[1m])) * 1000'
    api_app_memory_mib      = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"api-service-.*",container="api-service"}) / 1024 / 1024'
    api_pod_memory_mib      = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"api-service-.*",container!="",container!="POD"}) / 1024 / 1024'

    cpu_app_cpu_mcpu        = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"cpu-service-.*",container="cpu-service"}[1m])) * 1000'
    cpu_pod_cpu_mcpu        = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"cpu-service-.*",container!="",container!="POD"}[1m])) * 1000'
    cpu_app_memory_mib      = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"cpu-service-.*",container="cpu-service"}) / 1024 / 1024'
    cpu_pod_memory_mib      = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"cpu-service-.*",container!="",container!="POD"}) / 1024 / 1024'

    db_app_cpu_mcpu         = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"db-service-.*",container="db-service"}[1m])) * 1000'
    db_pod_cpu_mcpu         = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"db-service-.*",container!="",container!="POD"}[1m])) * 1000'
    db_app_memory_mib       = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"db-service-.*",container="db-service"}) / 1024 / 1024'
    db_pod_memory_mib       = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"db-service-.*",container!="",container!="POD"}) / 1024 / 1024'

    postgres_app_cpu_mcpu   = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"postgres-.*",container="postgres"}[1m])) * 1000'
    postgres_pod_cpu_mcpu   = 'sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",pod=~"postgres-.*",container!="",container!="POD"}[1m])) * 1000'
    postgres_app_memory_mib = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"postgres-.*",container="postgres"}) / 1024 / 1024'
    postgres_pod_memory_mib = 'sum(container_memory_working_set_bytes{namespace="__NAMESPACE__",pod=~"postgres-.*",container!="",container!="POD"}) / 1024 / 1024'
}

# Configure the namespace filter for Prometheus queries.
foreach ($MetricName in @($Queries.Keys)) {
    $Queries[$MetricName] = $Queries[$MetricName].Replace(
        '__NAMESPACE__',
        $Namespace
    )
}

$PreviousBaseUrl = $env:BASE_URL
$PreviousVUS = $env:VUS
$PreviousHoldDuration = $env:HOLD_DURATION
$PreviousRampUpDuration = $env:RAMP_UP_DURATION
$PreviousRampDownDuration = $env:RAMP_DOWN_DURATION
$PreviousMaxHttpFailureRate = $env:MAX_HTTP_FAILURE_RATE
$PreviousMinCheckPassRate = $env:MIN_CHECK_PASS_RATE
$PreviousDashboard = $env:K6_WEB_DASHBOARD
$PreviousDashboardExport = $env:K6_WEB_DASHBOARD_EXPORT
$PreviousDashboardPeriod = $env:K6_WEB_DASHBOARD_PERIOD
$PreviousDashboardPort = $env:K6_WEB_DASHBOARD_PORT
$TestExitCode = 1
$TestStartUnix = $null
$TestEndUnix = $null
$MetricsStartUnix = $null

try {
    # config.js receives the URL through this environment variable.
    $env:BASE_URL = $BaseUrl
    $env:VUS = "$VUs"
    $env:HOLD_DURATION = $Duration
    $env:RAMP_UP_DURATION = $RampUpDuration
    $env:RAMP_DOWN_DURATION = $RampDownDuration
    $env:MAX_HTTP_FAILURE_RATE = $MaxHttpFailureRate.ToString("R", [Globalization.CultureInfo]::InvariantCulture)
    $env:MIN_CHECK_PASS_RATE = $MinCheckPassRate.ToString("R", [Globalization.CultureInfo]::InvariantCulture)

    $env:K6_WEB_DASHBOARD = "true"
    $env:K6_WEB_DASHBOARD_EXPORT = $HtmlReportPath
    $env:K6_WEB_DASHBOARD_PERIOD = "1s"
    $env:K6_WEB_DASHBOARD_PORT = "-1"

    $K6Start = [DateTimeOffset]::FromUnixTimeMilliseconds([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    try {
        & k6 run `
            --out "json=$K6TimeseriesPath" `
            --summary-export $SummaryPath `
            $ScenarioFile
    }
    finally {
        $TestStartUnix = $K6Start.ToUnixTimeMilliseconds() / 1000.0
        $MetricsStartUnix = $TestStartUnix - 60
        $StableStart = $K6Start.AddSeconds($RampUpSeconds)
        $StableEnd = $StableStart.AddSeconds($HoldSeconds)
        $StableStartUnix = $StableStart.ToUnixTimeMilliseconds() / 1000.0
        $StableEndUnix = $StableEnd.ToUnixTimeMilliseconds() / 1000.0
        $Metadata.test_started_at_utc = $K6Start.ToString("o")
        $Metadata.test_started_at = [TimeZoneInfo]::ConvertTime($K6Start, $BudapestTimeZone).ToString("o")
        $Metadata.stable_window_start_unix = $StableStartUnix
        $Metadata.stable_window_end_unix = $StableEndUnix
        $Metadata.stable_window_start_utc = $StableStart.ToString("o")
        $Metadata.stable_window_end_utc = $StableEnd.ToString("o")
        $Metadata.stable_window_start_hu = [TimeZoneInfo]::ConvertTime($StableStart, $BudapestTimeZone).ToString("o")
        $Metadata.stable_window_end_hu = [TimeZoneInfo]::ConvertTime($StableEnd, $BudapestTimeZone).ToString("o")
        Write-Host "Test started (UTC): $($Metadata.test_started_at_utc)"
        Write-Host "Stable window: $($Metadata.stable_window_start_utc) - $($Metadata.stable_window_end_utc)"
    }

    if ($null -ne $LASTEXITCODE) {
        $TestExitCode = [int]$LASTEXITCODE
    }

    if ($TestExitCode -eq 0) {
        $Metadata.status = "completed"
    }
    else {
        $Metadata.status = "failed"
        $Metadata.error = "k6 exit code: $TestExitCode"
        Write-Warning $Metadata.error
    }
}
catch {
    $TestExitCode = 1
    $Metadata.status = "failed"
    $Metadata.error = $_.Exception.Message

    Write-Warning "Failed to run k6: $($_.Exception.Message)"
}
finally {
    $Metadata.test_finished_at = Get-BudapestTimestamp
    $Metadata.test_finished_at_utc = [DateTimeOffset]::UtcNow.ToString("o")
    $TestEndUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    # Restore the original BASE_URL.
    if ($null -eq $PreviousBaseUrl) {
        Remove-Item Env:BASE_URL -ErrorAction SilentlyContinue
    }
    else {
        $env:BASE_URL = $PreviousBaseUrl
    }

    # Restore the k6 dashboard environment variables.
    if ($null -eq $PreviousDashboard) {
        Remove-Item Env:K6_WEB_DASHBOARD -ErrorAction SilentlyContinue
    }
    else {
        $env:K6_WEB_DASHBOARD = $PreviousDashboard
    }

    if ($null -eq $PreviousDashboardExport) {
        Remove-Item Env:K6_WEB_DASHBOARD_EXPORT -ErrorAction SilentlyContinue
    }
    else {
        $env:K6_WEB_DASHBOARD_EXPORT = $PreviousDashboardExport
    }

    if ($null -eq $PreviousDashboardPeriod) {
        Remove-Item Env:K6_WEB_DASHBOARD_PERIOD -ErrorAction SilentlyContinue
    }
    else {
        $env:K6_WEB_DASHBOARD_PERIOD = $PreviousDashboardPeriod
    }

    if ($null -eq $PreviousDashboardPort) {
        Remove-Item Env:K6_WEB_DASHBOARD_PORT -ErrorAction SilentlyContinue
    }
    else {
        $env:K6_WEB_DASHBOARD_PORT = $PreviousDashboardPort
    }

    if ($null -eq $PreviousVUS) {
        Remove-Item Env:VUS -ErrorAction SilentlyContinue
    }
    else {
        $env:VUS = $PreviousVUS
    }

    if ($null -eq $PreviousHoldDuration) {
        Remove-Item Env:HOLD_DURATION -ErrorAction SilentlyContinue
    }
    else {
        $env:HOLD_DURATION = $PreviousHoldDuration
    }

    if ($null -eq $PreviousRampUpDuration) {
        Remove-Item Env:RAMP_UP_DURATION -ErrorAction SilentlyContinue
    }
    else {
        $env:RAMP_UP_DURATION = $PreviousRampUpDuration
    }

    if ($null -eq $PreviousRampDownDuration) {
        Remove-Item Env:RAMP_DOWN_DURATION -ErrorAction SilentlyContinue
    }
    else {
        $env:RAMP_DOWN_DURATION = $PreviousRampDownDuration
    }

    if ($null -eq $PreviousMaxHttpFailureRate) {
        Remove-Item Env:MAX_HTTP_FAILURE_RATE -ErrorAction SilentlyContinue
    }
    else {
        $env:MAX_HTTP_FAILURE_RATE = $PreviousMaxHttpFailureRate
    }
    if ($null -eq $PreviousMinCheckPassRate) {
        Remove-Item Env:MIN_CHECK_PASS_RATE -ErrorAction SilentlyContinue
    }
    else {
        $env:MIN_CHECK_PASS_RATE = $PreviousMinCheckPassRate
    }
}


# Query Prometheus time series.
if ($null -ne $MetricsStartUnix) {
    $MetricsEndUnix = $TestEndUnix
    $MetricResults = [ordered]@{}

    $MetricsOutput = [ordered]@{
        collection_status            = "running"
        collected_at_utc             = $null
        collected_at_hu              = $null
        collection_window_start_unix = $MetricsStartUnix
        collection_window_end_unix   = $MetricsEndUnix
        test_start_unix              = $TestStartUnix
        test_end_unix                = $TestEndUnix
        step                         = "15s"
        metrics                      = $MetricResults
        empty_metrics                = @()
        stable_window_start_unix     = $StableStartUnix
        stable_window_end_unix       = $StableEndUnix
    }

    try {
        $EmptyMetricNames = @()

        foreach ($MetricName in $Queries.Keys) {
            Write-Host "Prometheus: $MetricName"

            $EncodedQuery = [uri]::EscapeDataString(
                $Queries[$MetricName]
            )

            $StartText = $MetricsStartUnix.ToString("R", [Globalization.CultureInfo]::InvariantCulture)
            $QueryUrl = "$($PrometheusUrl.TrimEnd('/'))/api/v1/query_range?query=$EncodedQuery&start=$StartText&end=$MetricsEndUnix&step=15s"

            $Response = Invoke-RestMethod `
                -Uri $QueryUrl `
                -Method Get `
                -TimeoutSec 30

            if ($Response.status -ne "success") {
                throw "Prometheus query failed: $MetricName"
            }

            $ResultCount = 0

            if ($null -ne $Response.data.result) {
                $ResultCount = @($Response.data.result).Count
            }

            if ($ResultCount -eq 0) {
                $EmptyMetricNames += $MetricName
            }

            $MetricResults[$MetricName] = [ordered]@{
                promql      = $Queries[$MetricName]
                result_type = $Response.data.resultType
                result      = $Response.data.result
            }
        }

        $MetricsOutput.empty_metrics = @($EmptyMetricNames)
        $Metadata.prometheus_empty_metrics = @($EmptyMetricNames)

        if ($EmptyMetricNames.Count -gt 0) {
            $MetricsOutput.collection_status = "completed_with_empty_results"
            $Metadata.prometheus_status = "completed_with_empty_results"

            Write-Warning (
                "Prometheus queries returned empty results: " +
                ($EmptyMetricNames -join ", ")
            )
        }
        else {
            $MetricsOutput.collection_status = "completed"
            $Metadata.prometheus_status = "completed"
        }
    }
    catch {
        $MetricsOutput.collection_status = "failed"
        $MetricsOutput.error = $_.Exception.Message
        $Metadata.prometheus_status = "failed"
        $Metadata.prometheus_error = $_.Exception.Message

        Write-Warning "Failed to save Prometheus data: $($_.Exception.Message)"
    }
    finally {
        $MetricsOutput.collected_at_utc = [DateTimeOffset]::UtcNow.ToString("o")
        $MetricsOutput.collected_at_hu = Get-BudapestTimestamp

        $MetricsOutput |
            ConvertTo-Json -Depth 20 |
            Set-Content -Path $MetricsPath -Encoding utf8
    }
}
else {
    $Metadata.prometheus_status = "skipped"
}

# Save the final metadata.
$Metadata.finished_at = Get-BudapestTimestamp
$Metadata.finished_at_utc = [DateTimeOffset]::UtcNow.ToString("o")

$Metadata |
    ConvertTo-Json -Depth 10 |
    Set-Content -Path $MetadataPath -Encoding utf8

Write-Host ""
Write-Host "k6 status:      $($Metadata.status)"
Write-Host "Prometheus:     $($Metadata.prometheus_status)"
Write-Host "Results:        $ResultDir"
Write-Host "Summary:        $SummaryPath"
Write-Host "Metadata:       $MetadataPath"
Write-Host "Prometheus data: $MetricsPath"
Write-Host "HTML report:    $HtmlReportPath"
Write-Host "k6 time series: $K6TimeseriesPath"
Write-Host "Target VUs:     $VUs"
Write-Host "Ramp up:        $RampUpDuration"
Write-Host "Hold:           $Duration"
Write-Host "Ramp down:      $RampDownDuration"
Write-Host "Namespace:      $Namespace"
Write-Host "Test finished (Budapest local time): $($Metadata.test_finished_at)"

if (
    $TestExitCode -ne 0 -or
    $Metadata.prometheus_status -eq "failed" -or
    $Metadata.prometheus_status -eq "completed_with_empty_results"
) {
    exit 1
}