param(
    [string]$ExperimentName,
    [string]$ConfigPath,
    [string[]]$RunIds,
    [string]$RunsPath,
    [string]$OutputDir,
    [switch]$IncludeHealth
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "publish-generated-file.ps1")
. (Join-Path $PSScriptRoot "benchmark-validation.ps1")

# Project paths
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$ResultsRoot = Join-Path $ProjectRoot "results"

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot "benchmark.config.json"
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Benchmark configuration not found: $ConfigPath"
}

$Config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 |
    ConvertFrom-Json -ErrorAction Stop
$ConfiguredScenarios = @(Get-ConfiguredScenarios -Values @($Config.scenarios))
$ConfiguredVus = @(ConvertTo-ConfiguredIntegers -Values @($Config.vus) -Name "VU levels" -Maximum 2147483647)
$ConfiguredRepeats = @(ConvertTo-ConfiguredIntegers -Values @($Config.repeats) -Name "Repeat numbers" -Maximum 10000)

$Namespace = [string]$Config.namespace

if ([string]::IsNullOrWhiteSpace($Namespace)) {
    throw "Namespace is missing from benchmark.config.json."
}

if ([string]::IsNullOrWhiteSpace($ExperimentName)) {
    $ExperimentName = [string]$Config.experimentName
}

if (
    [string]::IsNullOrWhiteSpace($ExperimentName) -or
    $ExperimentName.Length -gt 63 -or
    $ExperimentName -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
) {
    throw "Invalid or missing experiment name: $ExperimentName"
}

$ExperimentResultsRoot = Join-Path $ResultsRoot $ExperimentName
$RunsRoot = if ([string]::IsNullOrWhiteSpace($RunsPath)) {
    Join-Path $ExperimentResultsRoot "runs"
}
else {
    $RunsPath
}
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $ExperimentResultsRoot "aggregated"
}

if (-not (Test-Path -LiteralPath $RunsRoot)) {
    throw "No runs directory found for experiment: $ExperimentName"
}

$RunDirectories = @(
    Get-ChildItem -LiteralPath $RunsRoot -Directory |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "metadata.json") -PathType Leaf } |
        Sort-Object Name
)
if ($RunIds.Count -gt 0) {
    if (@($RunIds | Select-Object -Unique).Count -ne $RunIds.Count) {
        throw "RunIds must not contain duplicate IDs."
    }
    foreach ($RunId in $RunIds) {
        if (@($RunDirectories | Where-Object { $_.Name -ceq $RunId }).Count -ne 1) {
            throw "Selected run not found: $RunId"
        }
    }
    $RunDirectories = @($RunDirectories | Where-Object { $_.Name -cin $RunIds })
}

$SeenConditions = @{}
foreach ($RunDirectory in $RunDirectories) {
    $Metadata = Get-Content -LiteralPath (Join-Path $RunDirectory.FullName "metadata.json") -Raw -Encoding UTF8 |
        ConvertFrom-Json -ErrorAction Stop
    if ($Metadata.experiment_name -ne $ExperimentName -or $Metadata.namespace -ne $Namespace) {
        throw "Experiment or namespace mismatch in run: $($RunDirectory.Name)"
    }
    if ($Metadata.test_id -cne $RunDirectory.Name) {
        throw "Run ID does not match its directory: $($RunDirectory.Name)"
    }
    $RepeatNumber = 0
    if (-not [int]::TryParse([string]$Metadata.repeat, [ref]$RepeatNumber) -or $RepeatNumber -lt 1) {
        throw "Invalid repeat number in run: $($RunDirectory.Name)"
    }
    if ($Metadata.scenario -eq "health" -and -not $IncludeHealth) {
        continue
    }
    if ($Metadata.status -eq "completed" -and $Metadata.prometheus_status -eq "completed") {
        if ($Metadata.scenario -ne "health") {
            if ($Metadata.scenario -notin $ConfiguredScenarios -or
                $Metadata.vus -notin $ConfiguredVus -or
                $RepeatNumber -notin $ConfiguredRepeats) {
                throw "Unconfigured scenario, VU or repeat in run: $($RunDirectory.Name)"
            }
            $ExpectedProfile = @{
                base_url                = [string]$Config.baseUrl
                prometheus_url          = [string]$Config.prometheusUrl
                workload_model          = "closed_concurrency"
                load_profile            = "ramping-vus"
                ramp_up_duration        = [string]$Config.loadProfile.rampUp
                hold_duration           = [string]$Config.loadProfile.hold
                ramp_down_duration      = [string]$Config.loadProfile.rampDown
                cpu_rate_window_seconds = "60"
                prometheus_step_seconds = "15"
            }
            foreach ($Field in $ExpectedProfile.Keys) {
                if ([string]::IsNullOrWhiteSpace([string]$Metadata.$Field) -or
                    [string]$Metadata.$Field -cne $ExpectedProfile[$Field]) {
                    throw "Incompatible or missing $Field in run: $($RunDirectory.Name)"
                }
            }
            foreach ($Threshold in @(
                    @{ Field = "max_http_failure_rate"; ConfigName = "maxHttpFailureRate" },
                    @{ Field = "min_check_pass_rate"; ConfigName = "minCheckPassRate" }
                )) {
                if ($null -eq $Metadata.($Threshold.Field) -or
                    $null -eq $Config.($Threshold.ConfigName) -or
                    [double]$Metadata.($Threshold.Field) -ne [double]$Config.($Threshold.ConfigName)) {
                    throw "Incompatible or missing $($Threshold.Field) in run: $($RunDirectory.Name)"
                }
            }
        }
        $Key = "$($Metadata.service_mesh)|$($Metadata.scenario)|$($Metadata.vus)|$RepeatNumber"
        if ($SeenConditions.ContainsKey($Key)) {
            throw "Duplicate completed run for $Key. Select explicit run IDs using -RunIds."
        }
        $SeenConditions[$Key] = $Metadata.test_id
    }
}

New-Item -ItemType Directory -Path $OutputDir -Force |
    Out-Null
$OutputDir = (Resolve-Path -LiteralPath $OutputDir).Path

$BudapestTimeZone = [TimeZoneInfo]::FindSystemTimeZoneById(
    "Central Europe Standard Time"
)

$StageDir = Join-Path $OutputDir (".aggregation-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $StageDir -ErrorAction Stop | Out-Null
$RunSummaryPath = Join-Path $StageDir "run-summary.csv"
$ConditionSummaryPath = Join-Path $StageDir "condition-summary.csv"
$TimeSeriesPath = Join-Path $StageDir "timeseries.csv"

$PromMetricNames = @(
    "api_app_cpu_mcpu",
    "api_pod_cpu_mcpu",
    "api_app_memory_mib",
    "api_pod_memory_mib",
    "cpu_app_cpu_mcpu",
    "cpu_pod_cpu_mcpu",
    "cpu_app_memory_mib",
    "cpu_pod_memory_mib",
    "db_app_cpu_mcpu",
    "db_pod_cpu_mcpu",
    "db_app_memory_mib",
    "db_pod_memory_mib",
    "postgres_app_cpu_mcpu",
    "postgres_pod_cpu_mcpu",
    "postgres_app_memory_mib",
    "postgres_pod_memory_mib"
)

function Get-PropertyValue {
    param(
        [object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $Property = $Object.PSObject.Properties[$Name]

    if ($null -ne $Property) {
        return $Property.Value
    }

    return $null
}

function Convert-UnixToTimestamp {
    param(
        [double]$UnixSeconds,
        [switch]$Utc
    )

    $Milliseconds = [long][Math]::Round($UnixSeconds * 1000)

    $Timestamp = [DateTimeOffset]::FromUnixTimeMilliseconds(
        $Milliseconds
    )

    if ($Utc) {
        return $Timestamp.ToUniversalTime().ToString("o")
    }

    return [TimeZoneInfo]::ConvertTime(
        $Timestamp,
        $BudapestTimeZone
    ).ToString("o")
}

function ConvertTo-CsvField {
    param([object]$Value)

    if ($null -eq $Value) {
        return ""
    }

    if ($Value -is [bool]) {
        $Text = $Value.ToString().ToLowerInvariant()
    }
    elseif (
        $Value -is [double] -or
        $Value -is [single] -or
        $Value -is [decimal]
    ) {
        $Text = ([double]$Value).ToString(
            "R",
            [Globalization.CultureInfo]::InvariantCulture
        )
    }
    else {
        $Text = [string]$Value
    }

    if (
        $Text.Contains('"') -or
        $Text.Contains(";") -or
        $Text.Contains(",") -or
        $Text.Contains("`r") -or
        $Text.Contains("`n")
    ) {
        return '"' + $Text.Replace('"', '""') + '"'
    }

    return $Text
}

function Write-CsvRecord {
    param(
        [System.IO.TextWriter]$Writer,
        [object[]]$Values
    )

    $Fields = foreach ($Value in $Values) {
        ConvertTo-CsvField $Value
    }

    $Writer.WriteLine(($Fields -join ";"))
}

function Get-Average {
    param([object]$Values)

    $Count = 0
    $Total = 0.0

    foreach ($Value in $Values) {
        if ($null -ne $Value) {
            $Total += [double]$Value
            $Count++
        }
    }

    if ($Count -eq 0) {
        return $null
    }

    return $Total / $Count
}

function Get-Percentile {
    param(
        [object]$Values,
        [double]$Percentile
    )

    $SortedValues = @(
        $Values |
            Where-Object { $null -ne $_ } |
            ForEach-Object { [double]$_ } |
            Sort-Object
    )

    if ($SortedValues.Count -eq 0) {
        return $null
    }

    $Index = [Math]::Ceiling(
        $Percentile * $SortedValues.Count
    ) - 1

    $Index = [Math]::Max(
        0,
        [Math]::Min($Index, $SortedValues.Count - 1)
    )

    return [double]$SortedValues[$Index]
}

function Get-MetricUnit {
    param([string]$MetricName)

    if ($MetricName -match "_cpu_mcpu$") {
        return "mCPU"
    }

    if ($MetricName -match "_memory_mib$") {
        return "MiB"
    }

    switch ($MetricName) {
        "http_req_duration" { return "ms" }
        "http_req_blocked" { return "ms" }
        "http_req_connecting" { return "ms" }
        "http_req_tls_handshaking" { return "ms" }
        "http_req_sending" { return "ms" }
        "http_req_waiting" { return "ms" }
        "http_req_receiving" { return "ms" }
        "iteration_duration" { return "ms" }
        "data_received" { return "bytes" }
        "data_sent" { return "bytes" }
        "http_req_failed" { return "ratio" }
        "checks" { return "ratio" }
        "vus" { return "count" }
        "vus_max" { return "count" }
        "http_reqs" { return "count" }
        "iterations" { return "count" }
        default { return "value" }
    }
}

$PreserveStage = $false
try {
    $RunRows = [System.Collections.Generic.List[object]]::new()

    $TimeSeriesEncoding = New-Object System.Text.UTF8Encoding($true)
    $TimeSeriesWriter = New-Object System.IO.StreamWriter(
        $TimeSeriesPath,
        $false,
        $TimeSeriesEncoding
    )

    $TimeSeriesColumns = @(
        "test_id",
        "experiment_name",
        "repeat",
        "namespace",
        "scenario",
        "vus",
        "service_mesh",
        "source",
        "metric",
        "timestamp_unix",
        "timestamp_utc",
        "timestamp_hu",
        "value",
        "unit",
        "tags",
        "stable_window",
        "analysis_window"
    )

    Write-CsvRecord -Writer $TimeSeriesWriter -Values $TimeSeriesColumns

    try {
        foreach ($RunDirectory in $RunDirectories) {
            $MetadataPath = Join-Path $RunDirectory.FullName "metadata.json"

            $Metadata = Get-Content -Path $MetadataPath -Raw -Encoding UTF8 |
                ConvertFrom-Json

            if ($Metadata.experiment_name -ne $ExperimentName) {
                throw "Experiment mismatch in run: $($RunDirectory.Name)"
            }

            if ($Metadata.namespace -ne $Namespace) {
                throw "Namespace mismatch in run: $($RunDirectory.Name)"
            }

            $RepeatNumber = 0

            if (
                -not [int]::TryParse([string]$Metadata.repeat, [ref]$RepeatNumber) -or
                $RepeatNumber -lt 1
            ) {
                throw "Invalid repeat number in run: $($RunDirectory.Name)"
            }

            $Scenario = [string]$Metadata.scenario

            if (
                $null -eq $Metadata.stable_window_start_unix -or
                $null -eq $Metadata.stable_window_end_unix
            ) {
                Write-Host "Skipping (no stable window): $($RunDirectory.Name)"
                continue
            }

            if ($Scenario -eq "health" -and -not $IncludeHealth) {
                continue
            }

            Write-Host "Processing: $($RunDirectory.Name) [$Scenario]"

            $SummaryPath = Join-Path $RunDirectory.FullName "k6-summary.json"
            $K6TimeSeriesPath = Join-Path $RunDirectory.FullName "k6-timeseries.json"
            $PrometheusPath = Join-Path $RunDirectory.FullName "prometheus-metrics.json"

            $Summary = $null
            $Prometheus = $null

            if (Test-Path $SummaryPath) {
                $Summary = Get-Content -Path $SummaryPath -Raw -Encoding UTF8 |
                    ConvertFrom-Json
            }

            if (Test-Path $PrometheusPath) {
                $Prometheus = Get-Content -Path $PrometheusPath -Raw -Encoding UTF8 |
                    ConvertFrom-Json
            }
            $PrometheusDataValid = (
                $Metadata.prometheus_status -eq "completed" -and
                $null -ne $Prometheus -and
                $Prometheus.collection_status -eq "completed" -and
                $null -ne $Prometheus.metrics
            )
            if ($PrometheusDataValid) {
                foreach ($RequiredMetric in $PromMetricNames) {
                    $MetricProperty = $Prometheus.metrics.PSObject.Properties[$RequiredMetric]
                    if ($null -eq $MetricProperty -or @($MetricProperty.Value.result).Count -eq 0) {
                        $PrometheusDataValid = $false
                        break
                    }
                    $HasSamples = $false
                    foreach ($Series in $MetricProperty.Value.result) {
                        if ($null -ne $Series -and $null -ne $Series.values) {
                            foreach ($Pair in $Series.values) {
                                if ($null -ne $Pair -and $Pair.Count -eq 2) {
                                    $HasSamples = $true
                                }
                            }
                        }
                    }
                    if (-not $HasSamples) {
                        $PrometheusDataValid = $false
                        break
                    }
                }
            }

            $StableStart = $Metadata.stable_window_start_unix
            $StableEnd = $Metadata.stable_window_end_unix
            $HoldSeconds = [double]$Metadata.hold_duration_seconds

            $HasStableWindow = (
                $null -ne $StableStart -and
                $null -ne $StableEnd -and
                [double]$StableEnd -gt [double]$StableStart
            )

            if ($HasStableWindow) {
                $StableStart = [double]$StableStart
                $StableEnd = [double]$StableEnd
            }

            $CpuWindowSeconds = 60

            if ($null -ne $Metadata.cpu_rate_window_seconds) {
                $CpuWindowSeconds = [double]$Metadata.cpu_rate_window_seconds
            }

            $StableDurations = [System.Collections.Generic.List[double]]::new()
            $StableFailures = [System.Collections.Generic.List[double]]::new()
            $StableChecks = [System.Collections.Generic.List[double]]::new()

            $K6ParseErrors = 0
            $K6PointCount = 0

            # Process the k6 JSONL file line by line.
            if (Test-Path $K6TimeSeriesPath) {
                foreach ($Line in [System.IO.File]::ReadLines($K6TimeSeriesPath)) {
                    if ([string]::IsNullOrWhiteSpace($Line)) {
                        continue
                    }

                    try {
                        $Record = ConvertFrom-Json -InputObject $Line -ErrorAction Stop
                    }
                    catch {
                        $K6ParseErrors++
                        continue
                    }

                    if ($Record.type -ne "Point") {
                        continue
                    }

                    if ([string]::IsNullOrWhiteSpace([string]$Record.data.time)) {
                        $K6ParseErrors++
                        continue
                    }

                    $Timestamp = [DateTimeOffset]::Parse(
                        [string]$Record.data.time,
                        [Globalization.CultureInfo]::InvariantCulture
                    )

                    $UnixSeconds = $Timestamp.ToUnixTimeMilliseconds() / 1000.0

                    $MetricName = [string]$Record.metric

                    if ([string]::IsNullOrWhiteSpace($MetricName)) {
                        $MetricName = [string]$Record.data.name
                    }

                    # Use the base name for metrics that may include tags.
                    if ($MetricName -match "^(.*?)\{") {
                        $MetricName = $Matches[1]
                    }

                    $RawValue = $Record.data.value
                    $NumericValue = 0.0

                    $IsNumeric = [double]::TryParse(
                        [string]$RawValue,
                        [Globalization.NumberStyles]::Float,
                        [Globalization.CultureInfo]::InvariantCulture,
                        [ref]$NumericValue
                    )

                    if ($MetricName -in @("http_req_duration", "http_req_failed", "checks") -and
                        (-not $IsNumeric -or [double]::IsNaN($NumericValue) -or [double]::IsInfinity($NumericValue) -or
                        ($MetricName -eq "http_req_duration" -and $NumericValue -lt 0) -or
                        ($MetricName -in @("http_req_failed", "checks") -and $NumericValue -notin @(0, 1)))) {
                        $K6ParseErrors++
                        continue
                    }

                    $Value = $RawValue

                    if ($IsNumeric) {
                        $Value = $NumericValue
                    }

                    $Tags = "{}"

                    if ($null -ne $Record.data.tags) {
                        $Tags = ConvertTo-Json `
                            -InputObject $Record.data.tags `
                            -Depth 10 `
                            -Compress
                    }

                    $IsStable = $false

                    if (
                        $HasStableWindow -and
                        $UnixSeconds -ge $StableStart -and
                        $UnixSeconds -le $StableEnd
                    ) {
                        $IsStable = $true
                    }

                    $IsAnalysis = $IsStable

                    Write-CsvRecord -Writer $TimeSeriesWriter -Values @(
                        $Metadata.test_id
                        $ExperimentName
                        $Metadata.repeat
                        $Metadata.namespace
                        $Scenario
                        $Metadata.vus
                        $Metadata.service_mesh
                        "k6"
                        $MetricName
                        $UnixSeconds
                        (Convert-UnixToTimestamp $UnixSeconds -Utc)
                        (Convert-UnixToTimestamp $UnixSeconds)
                        $Value
                        (Get-MetricUnit $MetricName)
                        $Tags
                        $IsStable
                        $IsAnalysis
                    )

                    $K6PointCount++

                    if ($IsStable -and $IsNumeric) {
                        switch ($MetricName) {
                            "http_req_duration" {
                                $StableDurations.Add($NumericValue)
                            }
                            "http_req_failed" {
                                $StableFailures.Add($NumericValue)
                            }
                            "checks" {
                                $StableChecks.Add($NumericValue)
                            }
                        }
                    }
                }
            }

            if ($K6ParseErrors -gt 0) {
                Write-Warning (
                    "$($RunDirectory.Name): skipped $K6ParseErrors invalid k6 JSON line(s)."
                )
            }

            # Prometheus time series and averages over the stable interval.
            $ResourceAverages = [ordered]@{}

            foreach ($MetricName in $PromMetricNames) {
                $AverageColumn = "${MetricName}_analysis_avg"
                $ResourceAverages[$AverageColumn] = $null
            }

            if ($null -ne $Prometheus -and $null -ne $Prometheus.metrics) {
                foreach ($MetricProperty in $Prometheus.metrics.PSObject.Properties) {
                    $MetricName = $MetricProperty.Name
                    $MetricData = $MetricProperty.Value
                    $Samples = [System.Collections.Generic.List[double]]::new()

                    $AnalysisStart = $null

                    if ($HasStableWindow) {
                        $AnalysisStart = $StableStart

                        # The CPU rate uses a 60-second rolling window, so
                        # skip the first minute of the stable interval.
                        if ($MetricName -match "_cpu_mcpu$") {
                            $AnalysisStart += $CpuWindowSeconds
                        }
                    }

                    foreach ($Series in $MetricData.result) {
                        if ($null -eq $Series) {
                            continue
                        }

                        $Labels = "{}"

                        if ($null -ne $Series.metric) {
                            $Labels = ConvertTo-Json `
                                -InputObject $Series.metric `
                                -Depth 10 `
                                -Compress
                        }

                        foreach ($Pair in $Series.values) {
                            if ($null -eq $Pair -or $Pair.Count -lt 2) {
                                continue
                            }

                            $UnixSeconds = [double]::Parse(
                                [string]$Pair[0],
                                [Globalization.CultureInfo]::InvariantCulture
                            )

                            $NumericValue = [double]::Parse(
                                [string]$Pair[1],
                                [Globalization.CultureInfo]::InvariantCulture
                            )
                            if ([double]::IsNaN($NumericValue) -or [double]::IsInfinity($NumericValue)) {
                                throw "Non-finite Prometheus sample in $($RunDirectory.Name): $MetricName"
                            }

                            $IsStable = (
                                $HasStableWindow -and
                                $UnixSeconds -ge $StableStart -and
                                $UnixSeconds -le $StableEnd
                            )

                            $IsAnalysis = (
                                $HasStableWindow -and
                                $null -ne $AnalysisStart -and
                                $UnixSeconds -ge $AnalysisStart -and
                                $UnixSeconds -le $StableEnd
                            )

                            if ($IsAnalysis) {
                                $Samples.Add($NumericValue)
                            }

                            Write-CsvRecord -Writer $TimeSeriesWriter -Values @(
                                $Metadata.test_id
                                $ExperimentName
                                $Metadata.repeat
                                $Metadata.namespace
                                $Scenario
                                $Metadata.vus
                                $Metadata.service_mesh
                                "prometheus"
                                $MetricName
                                $UnixSeconds
                                (Convert-UnixToTimestamp $UnixSeconds -Utc)
                                (Convert-UnixToTimestamp $UnixSeconds)
                                $NumericValue
                                (Get-MetricUnit $MetricName)
                                $Labels
                                $IsStable
                                $IsAnalysis
                            )
                        }
                    }

                    $AverageColumn = "${MetricName}_analysis_avg"
                    $ResourceAverages[$AverageColumn] = Get-Average $Samples
                }
            }

            # Aggregate k6 data for the entire run.
            $SummaryMetrics = Get-PropertyValue $Summary "metrics"
            $SummaryHttpDuration = Get-PropertyValue $SummaryMetrics "http_req_duration"
            $SummaryHttpRequests = Get-PropertyValue $SummaryMetrics "http_reqs"
            $SummaryHttpFailed = Get-PropertyValue $SummaryMetrics "http_req_failed"

            $HttpDurationValues = @($StableDurations.ToArray())

            $StableRequestCount = $StableDurations.Count
            $StableThroughput = $null

            if ($HoldSeconds -gt 0 -and $StableRequestCount -gt 0) {
                $StableThroughput = $StableRequestCount / $HoldSeconds
            }

            $StableHttpAverage = Get-Average $HttpDurationValues
            $StableHttpMedian = Get-Percentile $HttpDurationValues 0.50
            $StableHttpP95 = Get-Percentile $HttpDurationValues 0.95
            $StableHttpFailureRate = Get-Average $StableFailures
            $StableCheckPassRate = Get-Average $StableChecks
            $K6DataValid = (
                $Metadata.status -eq "completed" -and
                $K6ParseErrors -eq 0 -and
                $K6PointCount -gt 0 -and
                $StableRequestCount -gt 0 -and
                $StableFailures.Count -gt 0 -and
                $StableChecks.Count -gt 0 -and
                $HoldSeconds -gt 0
            )

            $RunRow = [ordered]@{
                test_id                     = $Metadata.test_id
                experiment_name             = $ExperimentName
                repeat                      = $Metadata.repeat
                namespace                   = $Metadata.namespace
                result_directory            = $RunDirectory.Name
                scenario                    = $Scenario
                vus                         = $Metadata.vus
                service_mesh                = $Metadata.service_mesh
                base_url                    = $Metadata.base_url
                prometheus_url              = $Metadata.prometheus_url
                workload_model              = $Metadata.workload_model
                cpu_rate_window_seconds     = $Metadata.cpu_rate_window_seconds
                prometheus_step_seconds     = $Metadata.prometheus_step_seconds
                max_http_failure_rate       = $Metadata.max_http_failure_rate
                min_check_pass_rate         = $Metadata.min_check_pass_rate
                load_profile                = $Metadata.load_profile
                ramp_up_duration            = $Metadata.ramp_up_duration
                hold_duration               = $Metadata.hold_duration
                ramp_down_duration          = $Metadata.ramp_down_duration
                status                      = $Metadata.status
                prometheus_status           = $Metadata.prometheus_status
                prometheus_data_valid       = $PrometheusDataValid
                started_at_hu               = $Metadata.started_at
                started_at_utc              = $Metadata.started_at_utc
                test_started_at_hu          = $Metadata.test_started_at
                test_started_at_utc         = $Metadata.test_started_at_utc
                test_finished_at_hu         = $Metadata.test_finished_at
                test_finished_at_utc        = $Metadata.test_finished_at_utc
                finished_at_hu              = $Metadata.finished_at
                finished_at_utc             = $Metadata.finished_at_utc
                stable_window_start_hu      = $Metadata.stable_window_start_hu
                stable_window_end_hu        = $Metadata.stable_window_end_hu
                stable_window_start_unix    = $Metadata.stable_window_start_unix
                stable_window_end_unix      = $Metadata.stable_window_end_unix
                k6_points_read              = $K6PointCount
                k6_parse_errors             = $K6ParseErrors
                k6_data_valid               = $K6DataValid
                k6_requests_stable          = $StableRequestCount
                k6_throughput_rps_stable    = $StableThroughput
                k6_http_req_avg_ms_stable   = $StableHttpAverage
                k6_http_req_p50_ms_stable   = $StableHttpMedian
                k6_http_req_p95_ms_stable   = $StableHttpP95
                k6_http_failure_rate_stable = $StableHttpFailureRate
                k6_checks_pass_rate_stable  = $StableCheckPassRate
                k6_full_run_requests        = Get-PropertyValue $SummaryHttpRequests "count"
                k6_full_run_throughput_rps  = Get-PropertyValue $SummaryHttpRequests "rate"
                k6_full_run_http_req_avg_ms = Get-PropertyValue $SummaryHttpDuration "avg"
                k6_full_run_http_req_p95_ms = Get-PropertyValue $SummaryHttpDuration "p(95)"
                k6_full_run_failure_rate    = Get-PropertyValue $SummaryHttpFailed "value"
            }

            foreach ($ColumnName in $ResourceAverages.Keys) {
                $RunRow[$ColumnName] = $ResourceAverages[$ColumnName]
            }

            $RunRows.Add([pscustomobject]$RunRow)
        }
    }
    finally {
        $TimeSeriesWriter.Flush()
        $TimeSeriesWriter.Dispose()
    }

    if ($RunRows.Count -eq 0) {
        throw (
            "No processable measurements found. " +
            "If you only have health smoke tests, run with -IncludeHealth."
        )
    }

    $RunObjects = $RunRows.ToArray()

    $RunObjects |
        Export-Csv -Path $RunSummaryPath -NoTypeInformation -Delimiter ';' -Encoding UTF8

    # Aggregate repetitions by scenario, load, mesh, and profile.
    $NumericColumns = @(
        "k6_requests_stable",
        "k6_throughput_rps_stable",
        "k6_http_req_avg_ms_stable",
        "k6_http_req_p50_ms_stable",
        "k6_http_req_p95_ms_stable",
        "k6_http_failure_rate_stable",
        "k6_checks_pass_rate_stable"
    )

    foreach ($MetricName in $PromMetricNames) {
        $NumericColumns += "${MetricName}_analysis_avg"
    }

    $ConditionRows = [System.Collections.Generic.List[object]]::new()

    $Groups = $RunObjects | Group-Object -Property {
        "$($_.scenario)|$($_.vus)|$($_.service_mesh)|$($_.ramp_up_duration)|$($_.hold_duration)|$($_.ramp_down_duration)"
    }

    foreach ($Group in $Groups) {
        $First = $Group.Group[0]

        $CompletedRuns = @(
            $Group.Group |
                Where-Object { $_.k6_data_valid }
        ).Count

        $CompletedPrometheusRuns = @(
            $Group.Group |
                Where-Object { $_.prometheus_data_valid }
        ).Count

        $ConditionRow = [ordered]@{
            scenario                  = $First.scenario
            experiment_name           = $ExperimentName
            namespace                 = $Namespace
            vus                       = $First.vus
            service_mesh              = $First.service_mesh
            ramp_up_duration          = $First.ramp_up_duration
            hold_duration             = $First.hold_duration
            ramp_down_duration        = $First.ramp_down_duration
            repeat_count              = $Group.Count
            completed_runs            = $CompletedRuns
            completed_prometheus_runs = $CompletedPrometheusRuns
        }

        foreach ($ColumnName in $NumericColumns) {
            $Values = @(
                foreach ($Run in $Group.Group) {
                    if (-not $Run.k6_data_valid -or -not $Run.prometheus_data_valid) {
                        continue
                    }
                    $Property = $Run.PSObject.Properties[$ColumnName]

                    if (
                        $null -ne $Property -and
                        $null -ne $Property.Value -and
                        "$($Property.Value)" -ne ""
                    ) {
                        [double]$Property.Value
                    }
                }
            )

            $ConditionRow["${ColumnName}_median"] = Get-Percentile $Values 0.50

            if ($Values.Count -gt 0) {
                $ConditionRow["${ColumnName}_min"] = (
                    $Values | Measure-Object -Minimum
                ).Minimum

                $ConditionRow["${ColumnName}_max"] = (
                    $Values | Measure-Object -Maximum
                ).Maximum
            }
            else {
                $ConditionRow["${ColumnName}_min"] = $null
                $ConditionRow["${ColumnName}_max"] = $null
            }
        }

        $ConditionRows.Add([pscustomobject]$ConditionRow)
    }

    $ConditionRows.ToArray() |
        Export-Csv -Path $ConditionSummaryPath -NoTypeInformation -Delimiter ';' -Encoding UTF8

    Publish-GeneratedFiles -StageDir $StageDir -OutputDir $OutputDir `
        -Names @("run-summary.csv", "condition-summary.csv", "timeseries.csv") -PreserveStage ([ref]$PreserveStage)

    $RunSummaryPath = Join-Path $OutputDir "run-summary.csv"
    $ConditionSummaryPath = Join-Path $OutputDir "condition-summary.csv"
    $TimeSeriesPath = Join-Path $OutputDir "timeseries.csv"
    Write-Host ""
    Write-Host "Aggregation complete."
    Write-Host "Experiment: $ExperimentName"
    Write-Host "Runs processed: $($RunRows.Count)"
    Write-Host "Run summary:          $RunSummaryPath"
    Write-Host "Condition summary:    $ConditionSummaryPath"
    Write-Host "Time series:          $TimeSeriesPath"
}
finally {
    if (-not $PreserveStage -and (Test-Path -LiteralPath $StageDir -PathType Container)) {
        Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction Stop
    }
}