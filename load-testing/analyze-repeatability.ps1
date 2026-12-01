param(
    [string]$ExperimentName,
    [string]$ConfigPath,
    [string]$InputPath,
    [string]$OutputDir
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "benchmark-validation.ps1")
. (Join-Path $PSScriptRoot "publish-generated-file.ps1")

# ------------------------------------------------------------
# Paths and configuration
# ------------------------------------------------------------

$ProjectRoot = Split-Path -Parent $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot "benchmark.config.json"
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Configuration file not found: $ConfigPath"
}

$Config = Get-Content -LiteralPath $ConfigPath -Raw |
    ConvertFrom-Json
$ConfiguredScenarios = @(Get-ConfiguredScenarios -Values @($Config.scenarios))
$ConfiguredVus = @(ConvertTo-ConfiguredIntegers -Values @($Config.vus) -Name "VU levels" -Maximum 2147483647)
$ConfiguredRepeats = @(ConvertTo-ConfiguredIntegers -Values @($Config.repeats) -Name "Repeat numbers" -Maximum 10000)

if ([string]::IsNullOrWhiteSpace($ExperimentName)) {
    $ExperimentName = [string]$Config.experimentName
}

if (
    [string]::IsNullOrWhiteSpace($ExperimentName) -or
    $ExperimentName.Length -gt 63 -or
    $ExperimentName -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
) {
    throw "Invalid experiment name: $ExperimentName"
}

$Namespace = [string]$Config.namespace

if ([string]::IsNullOrWhiteSpace($Namespace)) {
    throw "Namespace is missing from benchmark.config.json."
}

$ExperimentResultsRoot = Join-Path `
(Join-Path $ProjectRoot "results") `
    $ExperimentName

if ([string]::IsNullOrWhiteSpace($InputPath)) {
    $InputPath = Join-Path $ExperimentResultsRoot `
        "aggregated\run-summary.csv"
}

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $ExperimentResultsRoot "analysis"
}

# ------------------------------------------------------------
# Metrics to analyze
# ------------------------------------------------------------

$MetricFields = @(
    "k6_requests_stable",
    "k6_throughput_rps_stable",
    "k6_http_req_avg_ms_stable",
    "k6_http_req_p50_ms_stable",
    "k6_http_req_p95_ms_stable",
    "k6_http_failure_rate_stable",
    "k6_checks_pass_rate_stable",

    "api_app_cpu_mcpu_analysis_avg",
    "api_pod_cpu_mcpu_analysis_avg",
    "api_app_memory_mib_analysis_avg",
    "api_pod_memory_mib_analysis_avg",

    "cpu_app_cpu_mcpu_analysis_avg",
    "cpu_pod_cpu_mcpu_analysis_avg",
    "cpu_app_memory_mib_analysis_avg",
    "cpu_pod_memory_mib_analysis_avg",

    "db_app_cpu_mcpu_analysis_avg",
    "db_pod_cpu_mcpu_analysis_avg",
    "db_app_memory_mib_analysis_avg",
    "db_pod_memory_mib_analysis_avg",

    "postgres_app_cpu_mcpu_analysis_avg",
    "postgres_pod_cpu_mcpu_analysis_avg",
    "postgres_app_memory_mib_analysis_avg",
    "postgres_pod_memory_mib_analysis_avg"
)

# ------------------------------------------------------------
# Convert CSV numeric values
# Supports both invariant and Hungarian decimal formats.
# ------------------------------------------------------------

function Convert-CsvNumber {
    param(
        [AllowNull()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    $Number = 0.0

    $InvariantCulture = [Globalization.CultureInfo]::InvariantCulture
    $HungarianCulture = [Globalization.CultureInfo]::GetCultureInfo("hu-HU")

    $Valid = [double]::TryParse(
        $Value.Trim(),
        [Globalization.NumberStyles]::Float,
        $InvariantCulture,
        [ref]$Number
    )

    if (-not $Valid) {
        $Valid = [double]::TryParse(
            $Value.Trim(),
            [Globalization.NumberStyles]::Float,
            $HungarianCulture,
            [ref]$Number
        )
    }

    if (-not $Valid -or [double]::IsNaN($Number) -or [double]::IsInfinity($Number)) {
        throw "Invalid numeric value in CSV: $Value"
    }

    return $Number
}

# ------------------------------------------------------------
# Statistics
# ------------------------------------------------------------

function Get-Stats {
    param(
        [double[]]$Values
    )

    $Count = $Values.Count

    if ($Count -eq 0) {
        return $null
    }

    $Sorted = [double[]]@($Values | Sort-Object)

    $Sum = 0.0

    foreach ($Value in $Values) {
        $Sum += $Value
    }

    $Mean = $Sum / $Count

    if ($Count % 2 -eq 0) {
        $Middle = [int]($Count / 2)
        $Median = (
            $Sorted[$Middle - 1] + $Sorted[$Middle]
        ) / 2
    }
    else {
        $Middle = [int][Math]::Floor($Count / 2)
        $Median = $Sorted[$Middle]
    }

    $SumSquared = 0.0

    foreach ($Value in $Values) {
        $SumSquared += [Math]::Pow($Value - $Mean, 2)
    }

    $StdDev = if ($Count -gt 1) {
        [Math]::Sqrt($SumSquared / ($Count - 1))
    }
    else {
        $null
    }

    $CV = if ($null -ne $StdDev -and $Mean -ne 0) {
        ($StdDev / [Math]::Abs($Mean)) * 100
    }
    else {
        $null
    }

    return [PSCustomObject]@{
        Count  = $Count
        Mean   = $Mean
        Median = $Median
        Min    = $Sorted[0]
        Max    = $Sorted[-1]
        Range  = $Sorted[-1] - $Sorted[0]
        StdDev = $StdDev
        CVPct  = $CV
    }
}

# ------------------------------------------------------------
# Import aggregated results
# ------------------------------------------------------------

Write-Host "`n=== IMPORTING DATA ==="

if (-not (Test-Path -LiteralPath $InputPath)) {
    throw "Input CSV not found: $InputPath"
}

$Rows = @(Import-Csv -LiteralPath $InputPath -Delimiter ";")

if ($Rows.Count -eq 0) {
    throw "Input CSV contains no rows: $InputPath"
}

$RequiredColumns = @(
    "experiment_name",
    "namespace",
    "test_id",
    "scenario",
    "vus",
    "repeat",
    "service_mesh",
    "base_url",
    "prometheus_url",
    "workload_model",
    "load_profile",
    "ramp_up_duration",
    "hold_duration",
    "ramp_down_duration",
    "cpu_rate_window_seconds",
    "prometheus_step_seconds",
    "max_http_failure_rate",
    "min_check_pass_rate",
    "started_at_utc",
    "started_at_hu",
    "status",
    "prometheus_status",
    "prometheus_data_valid",
    "k6_data_valid",
    "k6_points_read",
    "k6_parse_errors"
) + $MetricFields

$AvailableColumns = @($Rows[0].PSObject.Properties.Name)

foreach ($Column in $RequiredColumns) {
    if ($AvailableColumns -notcontains $Column) {
        throw "Required column '$Column' is missing from $InputPath"
    }
}

$ExperimentMismatches = @(
    $Rows | Where-Object {
        $_.experiment_name -ne $ExperimentName
    }
)

if ($ExperimentMismatches.Count -gt 0) {
    throw "Input CSV contains rows from a different experiment."
}

$NamespaceMismatches = @(
    $Rows | Where-Object {
        $_.namespace -ne $Namespace
    }
)

if ($NamespaceMismatches.Count -gt 0) {
    throw "Input CSV contains rows from a different namespace."
}

Write-Host "Experiment: $ExperimentName"
Write-Host "Namespace:  $Namespace"
Write-Host "Input rows: $($Rows.Count)"

# ------------------------------------------------------------
# Process runs
# ------------------------------------------------------------

$AllRuns = [System.Collections.Generic.List[object]]::new()
$SkippedRuns = [System.Collections.Generic.List[object]]::new()

foreach ($Row in $Rows) {

    $SkipReason = $null

    if (
        $Row.status -ne "completed" -or
        $Row.prometheus_status -ne "completed"
    ) {
        $SkipReason = "Run or Prometheus collection did not complete."
    }
    elseif (
        $Row.k6_data_valid -ne "True" -or
        $Row.k6_points_read -notmatch '^\d+$' -or
        [long]$Row.k6_points_read -le 0 -or
        $Row.k6_parse_errors -ne "0"
    ) {
        $SkipReason = "k6 data is missing, malformed, or incomplete."
    }
    elseif ($Row.prometheus_data_valid -ne "True") {
        $SkipReason = "Prometheus data is missing or incomplete."
    }

    $Mode = switch ([string]$Row.service_mesh) {
        "disabled" { "Baseline" }
        "enabled" { "Istio" }
        default { $null }
    }

    if ($null -eq $Mode -and $null -eq $SkipReason) {
        $SkipReason = "Unsupported service_mesh value: $($Row.service_mesh)"
    }

    if ($null -ne $SkipReason) {
        $SkippedRuns.Add([PSCustomObject]@{
                TestId           = $Row.test_id
                Scenario         = $Row.scenario
                VUs              = $Row.vus
                Repeat           = $Row.repeat
                ServiceMesh      = $Row.service_mesh
                TestStatus       = $Row.status
                PrometheusStatus = $Row.prometheus_status
                Reason           = $SkipReason
            })

        continue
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
        if ([string]::IsNullOrWhiteSpace([string]$Row.$Field) -or
            [string]$Row.$Field -cne $ExpectedProfile[$Field]) {
            throw "Incompatible or missing $Field for test $($Row.test_id)."
        }
    }
    foreach ($Threshold in @(
            @{ Field = "max_http_failure_rate"; ConfigName = "maxHttpFailureRate" },
            @{ Field = "min_check_pass_rate"; ConfigName = "minCheckPassRate" }
        )) {
        $Actual = Convert-CsvNumber $Row.($Threshold.Field)
        $Expected = Convert-CsvNumber ([string]$Config.($Threshold.ConfigName))
        if ($null -eq $Actual -or $null -eq $Expected -or $Actual -ne $Expected) {
            throw "Incompatible or missing $($Threshold.Field) for test $($Row.test_id)."
        }
    }

    $VUs = 0
    if (-not [int]::TryParse([string]$Row.vus, [ref]$VUs) -or $VUs -lt 1) {
        throw "Invalid VUs value for test $($Row.test_id): $($Row.vus)"
    }

    $Repeat = 0
    if (-not [int]::TryParse([string]$Row.repeat, [ref]$Repeat) -or $Repeat -lt 1) {
        throw "Invalid repeat value for test $($Row.test_id): $($Row.repeat)"
    }

    if ([string]::IsNullOrWhiteSpace([string]$Row.scenario)) {
        throw "Missing scenario for test $($Row.test_id)"
    }
    if ($Row.scenario -notin $ConfiguredScenarios -or
        $VUs -notin $ConfiguredVus -or
        $Repeat -notin $ConfiguredRepeats) {
        throw "Unconfigured scenario, VU or repeat for test $($Row.test_id)."
    }

    $Run = [ordered]@{
        ExperimentName   = $ExperimentName
        Namespace        = $Namespace
        Mode             = $Mode
        Scenario         = [string]$Row.scenario
        VUs              = $VUs
        Repeat           = $Repeat
        TestId           = [string]$Row.test_id
        StartedAtUtc     = [string]$Row.started_at_utc
        StartedAt        = [string]$Row.started_at_hu
        TestStatus       = [string]$Row.status
        PrometheusStatus = [string]$Row.prometheus_status
    }

    foreach ($Metric in $MetricFields) {
        $Run[$Metric] = Convert-CsvNumber `
            -Value ([string]$Row.PSObject.Properties[$Metric].Value)
    }

    $AllRuns.Add([PSCustomObject]$Run)
}

if ($AllRuns.Count -eq 0) {
    throw "No completed Baseline or Istio runs are available for analysis."
}

# Ensure that each repeat identifier is unique within its condition and mode.

$DuplicateRepeats = @(
    $AllRuns |
        Group-Object {
            "$($_.Mode)|$($_.Scenario)|$($_.VUs)|$($_.Repeat)"
        } |
        Where-Object { $_.Count -gt 1 }
)

if ($DuplicateRepeats.Count -gt 0) {
    throw "Duplicate repeat identifiers found within one or more conditions."
}

Write-Host "Completed runs: $($AllRuns.Count)"
Write-Host "Skipped runs:   $($SkippedRuns.Count)"

# ------------------------------------------------------------
# Repeatability statistics
# ------------------------------------------------------------

Write-Host "`n=== CALCULATING REPEATABILITY ==="

$Repeatability = [System.Collections.Generic.List[object]]::new()

$Groups = $AllRuns | Group-Object Mode, Scenario, VUs

foreach ($Group in $Groups) {

    $Runs = @($Group.Group)

    foreach ($Metric in $MetricFields) {

        $Values = @(
            foreach ($Run in $Runs) {
                if ($null -ne $Run.$Metric) {
                    [double]$Run.$Metric
                }
            }
        )

        $Stats = Get-Stats -Values ([double[]]$Values)

        if ($null -eq $Stats) {
            continue
        }

        $Repeatability.Add([PSCustomObject]@{
                ExperimentName = $ExperimentName
                Namespace      = $Namespace
                Mode           = $Runs[0].Mode
                Scenario       = $Runs[0].Scenario
                VUs            = $Runs[0].VUs
                Metric         = $Metric
                RunCount       = $Stats.Count
                Mean           = $Stats.Mean
                Median         = $Stats.Median
                Min            = $Stats.Min
                Max            = $Stats.Max
                Range          = $Stats.Range
                StdDev         = $Stats.StdDev
                CVPct          = $Stats.CVPct
            })
    }
}

# ------------------------------------------------------------
# Baseline vs Istio comparison
# ------------------------------------------------------------

Write-Host "`n=== BASELINE VS ISTIO ==="

$Comparisons = [System.Collections.Generic.List[object]]::new()

$ComparisonGroups = $Repeatability |
    Group-Object Scenario, VUs, Metric

foreach ($Group in $ComparisonGroups) {

    $Baseline = @(
        $Group.Group |
            Where-Object { $_.Mode -eq "Baseline" }
    )

    $Istio = @(
        $Group.Group |
            Where-Object { $_.Mode -eq "Istio" }
    )

    if ($Baseline.Count -ne 1 -or $Istio.Count -ne 1) {
        continue
    }

    $B = $Baseline[0]
    $I = $Istio[0]

    $Delta = $I.Mean - $B.Mean

    $DeltaPct = if ($B.Mean -ne 0) {
        $Delta / [Math]::Abs($B.Mean) * 100
    }
    else {
        $null
    }

    $Comparisons.Add([PSCustomObject]@{
            Scenario         = $B.Scenario
            VUs              = $B.VUs
            Metric           = $B.Metric

            BaselineRunCount = $B.RunCount
            BaselineMean     = $B.Mean
            BaselineMedian   = $B.Median
            BaselineMin      = $B.Min
            BaselineMax      = $B.Max
            BaselineStdDev   = $B.StdDev
            BaselineCVPct    = $B.CVPct

            IstioRunCount    = $I.RunCount
            IstioMean        = $I.Mean
            IstioMedian      = $I.Median
            IstioMin         = $I.Min
            IstioMax         = $I.Max
            IstioStdDev      = $I.StdDev
            IstioCVPct       = $I.CVPct

            AbsoluteDelta    = $Delta
            PercentDelta     = $DeltaPct
        })
}

# ------------------------------------------------------------
# Export
# ------------------------------------------------------------

New-Item -ItemType Directory -Path $OutputDir -Force |
    Out-Null

$StageDir = Join-Path $OutputDir (".analysis-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $StageDir -ErrorAction Stop | Out-Null
$PreserveStage = $false
try {
    $AllRuns |
        Sort-Object Mode, Scenario, VUs, Repeat |
        Export-Csv `
            -LiteralPath (Join-Path $StageDir "run-details.csv") `
            -Delimiter ";" -NoTypeInformation -Encoding UTF8

    $Repeatability |
        Sort-Object Mode, Scenario, VUs, Metric |
        Export-Csv `
            -LiteralPath (Join-Path $StageDir "repeatability-stats.csv") `
            -Delimiter ";" -NoTypeInformation -Encoding UTF8

    $ComparisonPath = Join-Path $StageDir "baseline-istio-comparison.csv"

    if ($Comparisons.Count -gt 0) {
        $Comparisons |
            Sort-Object Scenario, VUs, Metric |
            Export-Csv `
                -LiteralPath $ComparisonPath `
                -Delimiter ";" -NoTypeInformation -Encoding UTF8
    }
    else {
        Set-Content -LiteralPath $ComparisonPath -Encoding UTF8 -Value (
            "Scenario;VUs;Metric;BaselineRunCount;BaselineMean;BaselineMedian;BaselineMin;BaselineMax;BaselineStdDev;BaselineCVPct;IstioRunCount;IstioMean;IstioMedian;IstioMin;IstioMax;IstioStdDev;IstioCVPct;AbsoluteDelta;PercentDelta"
        )
    }

    $SkippedPath = Join-Path $StageDir "skipped-runs.csv"

    if ($SkippedRuns.Count -gt 0) {
        $SkippedRuns |
            Export-Csv `
                -LiteralPath $SkippedPath `
                -Delimiter ";" -NoTypeInformation -Encoding UTF8
    }
    else {
        Set-Content -LiteralPath $SkippedPath -Encoding UTF8 -Value (
            "TestId;Scenario;VUs;Repeat;ServiceMesh;TestStatus;PrometheusStatus;Reason"
        )
    }

    Publish-GeneratedFiles -StageDir $StageDir -OutputDir $OutputDir `
        -Names @("run-details.csv", "repeatability-stats.csv", "baseline-istio-comparison.csv", "skipped-runs.csv") `
        -PreserveStage ([ref]$PreserveStage)
}
finally {
    if (-not $PreserveStage -and (Test-Path -LiteralPath $StageDir -PathType Container)) {
        Remove-Item -LiteralPath $StageDir -Recurse -Force -ErrorAction Stop
    }
}

# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------

Write-Host "`n========================================"
Write-Host "ANALYSIS COMPLETED"
Write-Host "========================================"

Write-Host "Experiment:            $ExperimentName"
Write-Host "Runs processed:        $($AllRuns.Count)"
Write-Host "Runs skipped:          $($SkippedRuns.Count)"
Write-Host "Repeatability records: $($Repeatability.Count)"
Write-Host "Comparison records:    $($Comparisons.Count)"

Write-Host "`nOutput directory:"
Write-Host $OutputDir

Get-ChildItem -LiteralPath $OutputDir -File |
    Select-Object Name, Length |
    Format-Table -AutoSize