param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("baseline", "istio")]
    [string]$Mode,

    [switch]$DryRun,

    [string]$ConfigPath
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "benchmark-validation.ps1")

# Core paths
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$ResultsRoot = Join-Path $ProjectRoot "results"
$RunTestScript = Join-Path $PSScriptRoot "run-test.ps1"

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot "benchmark.config.json"
}

# Load configuration
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Benchmark configuration not found: $ConfigPath"
}

$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path

try {
    $Config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 |
        ConvertFrom-Json -ErrorAction Stop
}
catch {
    throw "Unable to read benchmark configuration: $($_.Exception.Message)"
}

if (-not (Test-Path $RunTestScript)) {
    throw "Runner script not found: $RunTestScript"
}

# Validate configuration values
$ExperimentName = [string]$Config.experimentName
$Namespace = [string]$Config.namespace
$BaseUrl = [string]$Config.baseUrl
$PrometheusUrl = [string]$Config.prometheusUrl

if ([string]::IsNullOrWhiteSpace($ExperimentName)) {
    throw "The experimentName is not set in benchmark.config.json."
}

if (
    $ExperimentName.Length -gt 63 -or
    $ExperimentName -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
) {
    throw "Invalid experiment name: $ExperimentName"
}

if ([string]::IsNullOrWhiteSpace($Namespace)) {
    throw "The namespace is not set in benchmark.config.json."
}

if ($Namespace -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' -or
    $Namespace.Length -gt 63) {
    throw "Invalid Kubernetes namespace: $Namespace"
}

if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
    throw "baseUrl is not set in the configuration."
}

if ([string]::IsNullOrWhiteSpace($PrometheusUrl)) {
    throw "prometheusUrl is not set in the configuration."
}

$Scenarios = @(Get-ConfiguredScenarios -Values @($Config.scenarios))
$LoadLevels = @(ConvertTo-ConfiguredIntegers -Values @($Config.vus) -Name "VU levels" -Maximum 2147483647)
$Repeats = @(ConvertTo-ConfiguredIntegers -Values @($Config.repeats) -Name "Repetitions" -Maximum 10000)

$ThresholdValues = @{}
foreach ($ThresholdName in @("maxHttpFailureRate", "minCheckPassRate")) {
    $Threshold = 0.0
    $Property = $Config.PSObject.Properties[$ThresholdName]
    if ($null -eq $Property -or
        -not [double]::TryParse([Convert]::ToString($Property.Value, [Globalization.CultureInfo]::InvariantCulture), [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$Threshold) -or
        [double]::IsNaN($Threshold) -or [double]::IsInfinity($Threshold) -or
        $Threshold -lt 0 -or $Threshold -gt 1) {
        throw "$ThresholdName must be a number between 0 and 1."
    }
    $ThresholdValues[$ThresholdName] = $Threshold.ToString("R", [Globalization.CultureInfo]::InvariantCulture)
}

$RampUpDuration = [string]$Config.loadProfile.rampUp
$HoldDuration = [string]$Config.loadProfile.hold
$RampDownDuration = [string]$Config.loadProfile.rampDown
$PauseSeconds = 0
if (-not [int]::TryParse([string]$Config.pauseSeconds, [ref]$PauseSeconds) -or $PauseSeconds -lt 0) {
    throw "pauseSeconds must be a non-negative integer."
}

# Convert duration to seconds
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
$HoldSeconds = Convert-K6DurationToSeconds $HoldDuration
$RampDownSeconds = Convert-K6DurationToSeconds $RampDownDuration
if ($HoldSeconds -le 0) {
    throw "The hold duration must be positive."
}

# Select mode
switch ($Mode) {
    "baseline" {
        $Mesh = "disabled"
        $ModeDisplayName = "Baseline"
    }

    "istio" {
        $Mesh = "enabled"
        $ModeDisplayName = "Istio"
    }
}

# Budapest time zone
$BudapestTimeZone = [TimeZoneInfo]::FindSystemTimeZoneById(
    "Central Europe Standard Time"
)

function Get-BudapestTimestamp {
    return [TimeZoneInfo]::ConvertTime(
        [DateTimeOffset]::UtcNow,
        $BudapestTimeZone
    ).ToString("o")
}

# Validate scenario files
foreach ($Scenario in $Scenarios) {
    $ScenarioPath = Join-Path $PSScriptRoot "scenarios/$Scenario.js"

    if (-not (Test-Path $ScenarioPath)) {
        throw "Scenario not found: $ScenarioPath"
    }
}

# Build the run plan
$Plan = @()

foreach ($Scenario in $Scenarios) {
    foreach ($VUs in $LoadLevels) {
        foreach ($Repeat in $Repeats) {
            $Plan += [pscustomobject]@{
                scenario = $Scenario
                vus      = $VUs
                repeat   = $Repeat
            }
        }
    }
}

$ExpectedRuns = $Scenarios.Count * $LoadLevels.Count * $Repeats.Count

if ($Plan.Count -ne $ExpectedRuns) {
    throw "Invalid run plan: planned and actual run counts do not match."
}

# Estimate duration
$ExpectedSeconds = (
    $Plan.Count * (
        $RampUpSeconds + $HoldSeconds + $RampDownSeconds
    )
) + (($Plan.Count - 1) * $PauseSeconds)

# Display the run plan
Write-Host ""
Write-Host "========================================"
Write-Host "$ModeDisplayName benchmark run plan"
Write-Host "========================================"
Write-Host "Mode:         $Mode"
Write-Host "Experiment:   $ExperimentName"
Write-Host "Mesh:         $Mesh"
Write-Host "Namespace:    $Namespace"
Write-Host "Scenarios:    $($Scenarios -join ', ')"
Write-Host "VUs:          $($LoadLevels -join ', ')"
Write-Host "Repetitions:  $($Repeats.Count)"
Write-Host "Total runs:   $ExpectedRuns"
Write-Host "Load profile: $RampUpDuration / $HoldDuration / $RampDownDuration"
Write-Host "Pause between runs: $PauseSeconds seconds"
Write-Host (
    "Estimated duration: approx. {0:N0} minutes, including pauses" -f (
        $ExpectedSeconds / 60
    )
)
Write-Host "Configuration: $ConfigPath"
Write-Host ""

$Plan |
    Format-Table scenario, vus, repeat -AutoSize

# Dry run
if ($DryRun) {
    Write-Host "DRY RUN: no measurements were started."
    return
}

# Confirmation
$Confirmation = Read-Host (
    "Type RUN exactly to start $ExpectedRuns measurements."
)

if ($Confirmation -cne "RUN") {
    Write-Host "Cancelled. No measurements were started."
    return
}

# run-test.ps1 runs in a separate PowerShell process, so its exit code 1
# does not stop this orchestrator.
$PowerShellExe = (Get-Process -Id $PID).Path

# Create the batch directory
$BatchTimestamp = [TimeZoneInfo]::ConvertTime(
    [DateTimeOffset]::UtcNow,
    $BudapestTimeZone
).ToString("yyyy-MM-dd_HHmmss")

$ExperimentResultsRoot = Join-Path $ResultsRoot $ExperimentName
$RunsRoot = Join-Path $ExperimentResultsRoot "runs"
$BatchRoot = Join-Path $ExperimentResultsRoot "batches/$Mode"
$BatchDir = Join-Path $BatchRoot ($BatchTimestamp + "-" + [guid]::NewGuid().ToString("N"))

New-Item -ItemType Directory -Path $RunsRoot -Force |
    Out-Null

New-Item -ItemType Directory -Path $BatchDir -ErrorAction Stop |
    Out-Null

# Save the configuration used for the run.
$ConfigSnapshotPath = Join-Path $BatchDir "benchmark.config.json"

Copy-Item `
    -LiteralPath $ConfigPath `
    -Destination $ConfigSnapshotPath

$ManifestPath = Join-Path $BatchDir "$Mode-runs.csv"
$BatchLogPath = Join-Path $BatchDir "$Mode.log"

$RunLogRows = @()

Set-Content -Path $BatchLogPath -Encoding UTF8 -Value (
    "$ModeDisplayName batch started: $(Get-BudapestTimestamp)"
)

# Execute measurements
for ($i = 0; $i -lt $Plan.Count; $i++) {

    $Item = $Plan[$i]
    $RunNumber = $i + 1

    $StdOutPath = Join-Path $BatchDir (
        "run-{0:D3}.stdout.txt" -f $RunNumber
    )

    $StdErrPath = Join-Path $BatchDir (
        "run-{0:D3}.stderr.txt" -f $RunNumber
    )

    $RunId = [guid]::NewGuid().ToString("N")

    $StartedUtc = [DateTimeOffset]::UtcNow
    $StartedHu = Get-BudapestTimestamp

    $RunMessage = (
        "START {0}/{1}: mode={2}, scenario={3}, VUs={4}, repeat={5}, time={6}" -f
        $RunNumber,
        $Plan.Count,
        $Mode,
        $Item.scenario,
        $Item.vus,
        $Item.repeat,
        $StartedHu
    )

    Write-Host ""
    Write-Host $RunMessage

    Add-Content `
        -Path $BatchLogPath `
        -Encoding UTF8 `
        -Value $RunMessage

    $ExitCode = -1
    $LaunchError = $null

    # Pass arguments to run-test.ps1.
    $Arguments = (
        '-NoProfile -ExecutionPolicy Bypass -File "{0}" ' +
        '-Scenario "{1}" -VUs {2} -Duration "{3}" ' +
        '-RampUpDuration "{4}" -RampDownDuration "{5}" ' +
        '-Mesh "{6}" -BaseUrl "{7}" -PrometheusUrl "{8}" ' +
        '-Namespace "{9}" -ExperimentName "{10}" -Repeat {11} -RunId "{12}" ' +
        '-MaxHttpFailureRate {13} -MinCheckPassRate {14} -ConfigPath "{15}"'
    ) -f (
        $RunTestScript,
        $Item.scenario,
        $Item.vus,
        $HoldDuration,
        $RampUpDuration,
        $RampDownDuration,
        $Mesh,
        $BaseUrl,
        $PrometheusUrl,
        $Namespace,
        $ExperimentName,
        $Item.repeat,
        $RunId,
        $ThresholdValues.maxHttpFailureRate,
        $ThresholdValues.minCheckPassRate,
        $ConfigPath
    )

    try {
        $Process = Start-Process `
            -FilePath $PowerShellExe `
            -ArgumentList $Arguments `
            -Wait `
            -PassThru `
            -NoNewWindow `
            -RedirectStandardOutput $StdOutPath `
            -RedirectStandardError $StdErrPath

        $ExitCode = $Process.ExitCode
    }
    catch {
        $LaunchError = $_.Exception.Message

        Add-Content `
            -Path $BatchLogPath `
            -Encoding UTF8 `
            -Value "PROCESS ERROR: $LaunchError"
    }

    $FinishedUtc = [DateTimeOffset]::UtcNow
    $FinishedHu = Get-BudapestTimestamp

    $ResultDirectory = $null
    $ExpectedResultPath = Join-Path $RunsRoot $RunId
    if (Test-Path -LiteralPath (Join-Path $ExpectedResultPath "metadata.json") -PathType Leaf) {
        $ResultDirectory = Get-Item -LiteralPath $ExpectedResultPath
    }

    $K6Status = "unknown"
    $PrometheusStatus = "unknown"

    # Validate the measurement metadata.
    if ($null -ne $ResultDirectory) {
        $ResultMetadataPath = Join-Path `
            $ResultDirectory.FullName `
            "metadata.json"

        try {
            $ResultMetadata = Get-Content `
                -Path $ResultMetadataPath `
                -Raw `
                -Encoding UTF8 |
                ConvertFrom-Json

            $K6Status = [string]$ResultMetadata.status
            $PrometheusStatus = [string]$ResultMetadata.prometheus_status
            if (
                $ResultMetadata.test_id -ne $RunId -or
                $ResultMetadata.experiment_name -ne $ExperimentName -or
                $ResultMetadata.namespace -ne $Namespace -or
                $ResultMetadata.scenario -ne $Item.scenario -or
                $ResultMetadata.vus -ne $Item.vus -or
                $ResultMetadata.repeat -ne $Item.repeat -or
                $ResultMetadata.service_mesh -ne $Mesh
            ) {
                throw "Run metadata does not match the planned measurement."
            }
        }
        catch {
            $LaunchError = "Invalid run metadata: $($_.Exception.Message)"
            $K6Status = "invalid"
        }
    }

    # Determine run status.
    $RunStatus = "completed"

    if (
        $ExitCode -ne 0 -or
        $null -eq $ResultDirectory -or
        $K6Status -ne "completed" -or
        $PrometheusStatus -ne "completed"
    ) {
        $RunStatus = "failed"
    }

    # Build the manifest row.
    $RunLogRows += [pscustomobject]@{
        run_number        = $RunNumber
        mode              = $Mode
        experiment_name   = $ExperimentName
        namespace         = $Namespace
        scenario          = $Item.scenario
        vus               = $Item.vus
        repeat            = $Item.repeat
        status            = $RunStatus
        exit_code         = $ExitCode
        k6_status         = $K6Status
        prometheus_status = $PrometheusStatus
        result_directory  = if ($null -ne $ResultDirectory) {
            $ResultDirectory.Name
        }
        else {
            ""
        }
        started_at_hu     = $StartedHu
        started_at_utc    = $StartedUtc.ToString("o")
        finished_at_hu    = $FinishedHu
        finished_at_utc   = $FinishedUtc.ToString("o")
        error             = $LaunchError
    }

    # Update the manifest after every run.
    $RunLogRows |
        Export-Csv `
            -Path $ManifestPath `
            -NoTypeInformation `
            -Delimiter ';' `
            -Encoding UTF8

    $EndMessage = (
        "END {0}/{1}: status={2}, exit={3}, result={4}, time={5}" -f
        $RunNumber,
        $Plan.Count,
        $RunStatus,
        $ExitCode,
        $(if ($null -ne $ResultDirectory) {
                $ResultDirectory.Name
            }
            else {
                "missing"
            }),
        $FinishedHu
    )

    Write-Host $EndMessage

    Add-Content `
        -Path $BatchLogPath `
        -Encoding UTF8 `
        -Value $EndMessage

    # Stop the batch if a measurement fails.
    if ($RunStatus -ne "completed") {
        Write-Warning (
            "The $ModeDisplayName run failed. " +
            "Stopping the orchestration so the failure can be investigated."
        )

        Write-Host "Stdout:    $StdOutPath"
        Write-Host "Stderr:    $StdErrPath"
        Write-Host "Manifest:  $ManifestPath"
        Write-Host "Batch log: $BatchLogPath"

        throw "Run $RunNumber failed; subsequent runs were not started."
    }

    # Pause between runs.
    if ($RunNumber -lt $Plan.Count -and $PauseSeconds -gt 0) {
        Start-Sleep -Seconds $PauseSeconds
    }
}

# Complete the successful batch
$CompletionMessage = (
    "$ModeDisplayName batch completed: $(Get-BudapestTimestamp)"
)

Add-Content `
    -Path $BatchLogPath `
    -Encoding UTF8 `
    -Value $CompletionMessage

Write-Host ""
Write-Host "All $ExpectedRuns runs completed successfully."
Write-Host "Mode:          $Mode"
Write-Host "Experiment:    $ExperimentName"
Write-Host "Namespace:     $Namespace"
Write-Host "Manifest:      $ManifestPath"
Write-Host "Log:           $BatchLogPath"
Write-Host "Configuration: $ConfigSnapshotPath"
Write-Host "Output directory: $BatchDir"
Write-Host ""
Write-Host "Next step: aggregate the results."
Write-Host ".\load-testing\aggregate-results.ps1"