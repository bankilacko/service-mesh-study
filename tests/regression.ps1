$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$load = Join-Path $root 'load-testing'
$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('mesh-regression-' + [guid]::NewGuid().ToString('N'))

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Expected)
    $caught = $false
    try { & $Action }
    catch {
        if ($_.Exception.Message -notlike "*$Expected*") { throw }
        $caught = $true
    }
    if (-not $caught) { throw "Expected error containing: $Expected" }
}

New-Item -ItemType Directory -Path $temporaryRoot | Out-Null
try {
    . (Join-Path $load 'benchmark-validation.ps1')
    foreach ($invalid in @('1.5', '0', '-1', 'abc', '10001')) {
        Assert-Throws { ConvertTo-ConfiguredIntegers -Values @($invalid) -Name 'Repeats' -Maximum 10000 } 'must contain integers'
    }
    Assert-Throws { ConvertTo-ConfiguredIntegers -Values @(1, 1) -Name 'VUs' -Maximum 10000 } 'duplicate'
    Assert-Throws { Get-ConfiguredScenarios -Values @('cpu', ' cpu ') } 'unique'
    Assert-Throws { Get-ConfiguredScenarios -Values @(' ') } 'non-empty'
    Assert-True (@(ConvertTo-ConfiguredIntegers -Values @(1) -Name 'Repeats' -Maximum 10000).Count -eq 1) 'Single configuration value was lost'

    $scriptPath = Join-Path $load 'run-test.ps1'
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) 'Runner parser errors'
    $assignment = $ast.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$Queries'
    }
    $loop = $ast.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.ForEachStatementAst] -and $_.Extent.Text -like '*$Queries.Keys*'
    } | Select-Object -First 1
    $Namespace = 'fixture-namespace'
    Invoke-Expression $assignment.Extent.Text
    Invoke-Expression $loop.Extent.Text
    Assert-True ($Queries.Count -eq 16 -and @($Queries.Values | Where-Object { $_ -notmatch 'fixture-namespace' }).Count -eq 0) 'Query substitution failed'

    $startAssignment = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$K6Start'
        }, $true)
    $launchTry = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.TryStatementAst] -and
            $null -ne $node.Finally -and $node.Finally.Extent.Text -like '*$StableStart =*'
        }, $true)
    $Metadata = [ordered]@{
        test_started_at_utc = $null; test_started_at = $null
        stable_window_start_unix = $null; stable_window_end_unix = $null
        stable_window_start_utc = $null; stable_window_end_utc = $null
        stable_window_start_hu = $null; stable_window_end_hu = $null
    }
    $BudapestTimeZone = [TimeZoneInfo]::FindSystemTimeZoneById('Central Europe Standard Time')
    $RampUpSeconds = 15; $HoldSeconds = 180
    $K6TimeseriesPath = Join-Path $temporaryRoot 'delayed.json'
    $SummaryPath = Join-Path $temporaryRoot 'summary.json'
    $ScenarioFile = 'fixture.js'
    function k6 {
        @{ type = 'Point'; data = @{ time = $K6Start.AddSeconds(90).ToString('o') } } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath $K6TimeseriesPath
        $global:LASTEXITCODE = 0
    }
    Invoke-Expression $startAssignment.Extent.Text
    Invoke-Expression $launchTry.Extent.Text
    Remove-Item Function:\k6
    $delayed = Get-Content -LiteralPath $K6TimeseriesPath -Raw | ConvertFrom-Json
    $captured = [DateTimeOffset]::Parse($Metadata.test_started_at_utc)
    Assert-True (($captured -eq $K6Start) -and
        ([DateTimeOffset]::Parse($Metadata.stable_window_start_utc) -eq $captured.AddSeconds(15)) -and
        ([DateTimeOffset]::Parse($Metadata.stable_window_end_utc) -eq $captured.AddSeconds(195)) -and
        ($Metadata.stable_window_start_unix -eq ($captured.ToUnixTimeMilliseconds() / 1000.0 + 15)) -and
        ([DateTimeOffset]::Parse($delayed.data.time) -eq $captured.AddSeconds(90))) 'Delayed k6 point shifted the stable window'
    $startAssignments = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -in @('$K6Start', '$StableStartUnix', '$StableEndUnix')
            }, $true))
    Assert-True ($startAssignments.Count -eq 3) 'Runner changes the captured start or window after launch'

    . (Join-Path $load 'publish-generated-file.ps1')
    $destination = Join-Path $temporaryRoot 'report.xlsx'
    $temporary = Join-Path $temporaryRoot 'next.xlsx'
    [IO.File]::WriteAllText($destination, 'old')
    Assert-Throws { Publish-GeneratedFile -TemporaryPath $temporary -DestinationPath $destination } 'not created'
    Assert-True ([IO.File]::ReadAllText($destination) -eq 'old') 'Old workbook was lost'
    [IO.File]::WriteAllText($temporary, 'new')
    Publish-GeneratedFile -TemporaryPath $temporary -DestinationPath $destination
    Assert-True ([IO.File]::ReadAllText($destination) -eq 'new') 'Workbook replacement failed'

    $config = Get-Content -LiteralPath (Join-Path $load 'benchmark.config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $runs = Join-Path $temporaryRoot 'runs'
    $out = Join-Path $temporaryRoot 'aggregated'
    $analysis = Join-Path $temporaryRoot 'analysis'
    New-Item -ItemType Directory -Path $runs, $out -Force | Out-Null
    foreach ($mode in @('disabled', 'enabled')) {
        $path = Join-Path $runs $mode
        New-Item -ItemType Directory -Path $path | Out-Null
        $metadata = @{
            test_id = $mode; experiment_name = $config.experimentName; namespace = $config.namespace
            repeat = 1; scenario = 'cpu'; vus = 1; service_mesh = $mode
            status = 'completed'; prometheus_status = 'completed'
            base_url = $config.baseUrl; prometheus_url = $config.prometheusUrl
            workload_model = 'closed_concurrency'; load_profile = 'ramping-vus'
            ramp_up_duration = $config.loadProfile.rampUp; hold_duration = $config.loadProfile.hold
            ramp_down_duration = $config.loadProfile.rampDown; hold_duration_seconds = 180
            cpu_rate_window_seconds = 60; prometheus_step_seconds = 15
            max_http_failure_rate = $config.maxHttpFailureRate; min_check_pass_rate = $config.minCheckPassRate
            stable_window_start_unix = 1767225600; stable_window_end_unix = 1767225780
            started_at = '2026-01-01'; started_at_utc = '2026-01-01'
        }
        $metadata | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $path 'metadata.json') -Encoding UTF8
        $lines = foreach ($entry in @(@('http_req_duration', 100), @('http_req_failed', 0), @('checks', 1))) {
            @{ type = 'Point'; metric = $entry[0]; data = @{ time = '2026-01-01T00:01:00Z'; value = $entry[1] } } | ConvertTo-Json -Compress
        }
        $lines | Set-Content -LiteralPath (Join-Path $path 'k6-timeseries.json') -Encoding UTF8
        $metrics = @{}
        foreach ($service in @('api', 'cpu', 'db', 'postgres')) {
            foreach ($metric in @('app_cpu_mcpu', 'pod_cpu_mcpu', 'app_memory_mib', 'pod_memory_mib')) {
                $metrics["${service}_${metric}"] = @{
                    result = @(@{ values = , @(1767225660, '2') })
                }
            }
        }
        @{ collection_status = 'completed'; metrics = $metrics } |
            ConvertTo-Json -Depth 10 |
            Set-Content -LiteralPath (Join-Path $path 'prometheus-metrics.json') -Encoding UTF8
    }

    foreach ($name in @('run-summary.csv', 'condition-summary.csv', 'timeseries.csv')) {
        [IO.File]::WriteAllText((Join-Path $out $name), 'old')
    }
    $badPrometheus = Join-Path (Join-Path $runs 'enabled') 'prometheus-metrics.json'
    $validPrometheus = [IO.File]::ReadAllText($badPrometheus)
    [IO.File]::WriteAllText($badPrometheus, 'invalid')
    $failed = $false
    try { & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out }
    catch { $failed = $true }
    Assert-True $failed 'Invalid Prometheus JSON was accepted'
    foreach ($name in @('run-summary.csv', 'condition-summary.csv', 'timeseries.csv')) {
        Assert-True ([IO.File]::ReadAllText((Join-Path $out $name)) -eq 'old') "Previous $name was changed"
    }
    [IO.File]::WriteAllText($badPrometheus, $validPrometheus)
    & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out
    & (Join-Path $load 'analyze-repeatability.ps1') -InputPath (Join-Path $out 'run-summary.csv') -OutputDir $analysis
    $stats = @(Import-Csv -LiteralPath (Join-Path $analysis 'repeatability-stats.csv') -Delimiter ';')
    Assert-True ($stats.Count -eq 46 -and $stats[0].StdDev -eq '' -and $stats[0].CVPct -eq '') 'Single-run statistics are invalid'
    $comparisons = @(Import-Csv -LiteralPath (Join-Path $analysis 'baseline-istio-comparison.csv') -Delimiter ';')
    Assert-True ($comparisons.Count -eq 23) 'Baseline/Istio comparison is incomplete'

    $workbookPath = Join-Path $load 'create-comparison-workbook.ps1'
    $outputWorkbook = Join-Path $temporaryRoot 'comparison.xlsx'
    [IO.File]::WriteAllText($outputWorkbook, 'previous workbook')
    function New-Object { throw 'Mock Excel unavailable' }
    try {
        Assert-Throws {
            & $workbookPath -InputPath (Join-Path $analysis 'baseline-istio-comparison.csv') `
                -RunDetailsPath (Join-Path $analysis 'run-details.csv') -OutputPath $outputWorkbook
        } 'Microsoft Excel desktop application is required'
    }
    finally { Remove-Item Function:\New-Object }
    Assert-True ([IO.File]::ReadAllText($outputWorkbook) -eq 'previous workbook') 'Workbook changed before successful save'

    $workbookAst = [System.Management.Automation.Language.Parser]::ParseFile($workbookPath, [ref]$tokens, [ref]$errors)
    foreach ($functionName in @('ConvertTo-OptionalNumber', 'Get-PairedResourceData')) {
        $definition = $workbookAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
            }, $true)
        Invoke-Expression $definition.Extent.Text
    }
    $paired = @(
        [pscustomobject]@{ Mode = 'Baseline'; Repeat = 1; TestId = 'b1'; app = 10; pod = 10 }
        [pscustomobject]@{ Mode = 'Istio'; Repeat = 1; TestId = 'i1'; app = 12; pod = 15 }
        [pscustomobject]@{ Mode = 'Baseline'; Repeat = 2; TestId = 'b2'; app = 20; pod = 20 }
        [pscustomobject]@{ Mode = 'Istio'; Repeat = 2; TestId = 'i2'; app = 25; pod = 31 }
    )
    $resource = Get-PairedResourceData -Runs $paired -AppField 'app' -PodField 'pod' -Context 'fixture'
    Assert-True ($resource.Count -eq 2 -and $resource.Proxy -eq 4.5 -and $resource.PodOverhead -eq 8 -and $resource.AppDelta -eq 3.5) 'Paired resource averages are incorrect'
    $paired[3].pod = $null
    Assert-Throws { Get-PairedResourceData -Runs $paired -AppField 'app' -PodField 'pod' -Context 'fixture' } 'Missing paired'
    $paired[3].pod = 31
    $paired[3].Repeat = 3
    Assert-Throws { Get-PairedResourceData -Runs $paired -AppField 'app' -PodField 'pod' -Context 'fixture' } 'Unpaired'
    $paired[3].Repeat = 1
    Assert-Throws { Get-PairedResourceData -Runs $paired -AppField 'app' -PodField 'pod' -Context 'fixture' } 'Duplicate'

    $detailRows = @(Import-Csv -LiteralPath (Join-Path $analysis 'run-details.csv') -Delimiter ';')
    $detailRows[0].api_app_cpu_mcpu_analysis_avg = ''
    $invalidDetails = Join-Path $temporaryRoot 'missing-details.csv'
    $detailRows | Export-Csv -LiteralPath $invalidDetails -Delimiter ';' -NoTypeInformation -Encoding UTF8
    Assert-Throws {
        & $workbookPath -InputPath (Join-Path $analysis 'baseline-istio-comparison.csv') `
            -RunDetailsPath $invalidDetails -OutputPath $outputWorkbook
    } 'Missing paired resource value'
    Assert-True ([IO.File]::ReadAllText($outputWorkbook) -eq 'previous workbook') 'Invalid details changed the old workbook'

    $analysisRollback = Join-Path $temporaryRoot 'analysis-rollback'
    New-Item -ItemType Directory -Path $analysisRollback, (Join-Path $analysisRollback 'baseline-istio-comparison.csv') -Force | Out-Null
    foreach ($name in @('run-details.csv', 'repeatability-stats.csv', 'skipped-runs.csv')) {
        [IO.File]::WriteAllText((Join-Path $analysisRollback $name), 'original')
    }
    $analysisFailed = $false
    try { & (Join-Path $load 'analyze-repeatability.ps1') -InputPath (Join-Path $out 'run-summary.csv') -OutputDir $analysisRollback }
    catch { $analysisFailed = $true }
    Assert-True $analysisFailed 'Expected analysis publication failure was not raised'
    foreach ($name in @('run-details.csv', 'repeatability-stats.csv', 'skipped-runs.csv')) {
        Assert-True ([IO.File]::ReadAllText((Join-Path $analysisRollback $name)) -eq 'original') "Analysis rollback failed for $name"
    }

    $summary = @(Import-Csv -LiteralPath (Join-Path $out 'run-summary.csv') -Delimiter ';')
    $enabledMetadataPath = Join-Path (Join-Path $runs 'enabled') 'metadata.json'
    $enabledMetadata = Get-Content -LiteralPath $enabledMetadataPath -Raw | ConvertFrom-Json
    $enabledMetadata.hold_duration = '5m'
    $enabledMetadata | ConvertTo-Json | Set-Content -LiteralPath $enabledMetadataPath -Encoding UTF8
    Assert-Throws { & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out } 'hold_duration'
    $enabledMetadata.hold_duration = $config.loadProfile.hold
    $enabledMetadata | ConvertTo-Json | Set-Content -LiteralPath $enabledMetadataPath -Encoding UTF8

    $k6Path = Join-Path (Join-Path $runs 'enabled') 'k6-timeseries.json'
    $validK6 = [IO.File]::ReadAllText($k6Path)
    Add-Content -LiteralPath $k6Path -Value 'not-json'
    & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out
    $condition = @(Import-Csv -LiteralPath (Join-Path $out 'condition-summary.csv') -Delimiter ';' | Where-Object { $_.service_mesh -eq 'enabled' })
    Assert-True ($condition.Count -eq 1 -and $condition[0].completed_runs -eq '0' -and $condition[0].k6_http_req_p95_ms_stable_median -eq '') 'Invalid k6 data affected condition summary'
    [IO.File]::WriteAllText($k6Path, $validK6)

    $missingValues = $validPrometheus | ConvertFrom-Json
    $missingValues.metrics.api_app_cpu_mcpu.result[0].values = $null
    $missingValues | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $badPrometheus -Encoding UTF8
    & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out
    $condition = @(Import-Csv -LiteralPath (Join-Path $out 'condition-summary.csv') -Delimiter ';' | Where-Object { $_.service_mesh -eq 'enabled' })
    Assert-True ($condition[0].completed_prometheus_runs -eq '0' -and $condition[0].k6_http_req_p95_ms_stable_median -eq '') 'Missing Prometheus values were treated as valid'
    [IO.File]::WriteAllText($badPrometheus, $validPrometheus)

    $summary[0].hold_duration = '5m'
    $profileInput = Join-Path $temporaryRoot 'profile.csv'
    $summary | Export-Csv -LiteralPath $profileInput -Delimiter ';' -NoTypeInformation -Encoding UTF8
    $previousAnalysis = @{}
    foreach ($name in @('run-details.csv', 'repeatability-stats.csv', 'baseline-istio-comparison.csv', 'skipped-runs.csv')) {
        $previousAnalysis[$name] = [IO.File]::ReadAllText((Join-Path $analysis $name))
    }
    Assert-Throws {
        & (Join-Path $load 'analyze-repeatability.ps1') -InputPath $profileInput -OutputDir $analysis
    } 'hold_duration'
    foreach ($name in $previousAnalysis.Keys) {
        Assert-True ([IO.File]::ReadAllText((Join-Path $analysis $name)) -ceq $previousAnalysis[$name]) "Analysis processing failure changed $name"
    }
    $summary[0].hold_duration = $config.loadProfile.hold
    $summary[0].k6_parse_errors = '1'
    $summary | Export-Csv -LiteralPath $profileInput -Delimiter ';' -NoTypeInformation -Encoding UTF8
    & (Join-Path $load 'analyze-repeatability.ps1') -InputPath $profileInput -OutputDir $analysis
    $skipped = @(Import-Csv -LiteralPath (Join-Path $analysis 'skipped-runs.csv') -Delimiter ';')
    Assert-True ($skipped.Count -eq 1 -and $skipped[0].Reason -like '*k6 data*') 'Malformed k6 run was not skipped'

    $duplicate = Join-Path $runs 'duplicate'
    New-Item -ItemType Directory -Path $duplicate | Out-Null
    $duplicateMetadata = Get-Content -LiteralPath (Join-Path (Join-Path $runs 'disabled') 'metadata.json') -Raw | ConvertFrom-Json
    $duplicateMetadata.test_id = 'duplicate'
    $duplicateMetadata | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $duplicate 'metadata.json') -Encoding UTF8
    Assert-Throws { & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out } 'Duplicate completed run'
    Assert-Throws { & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out -RunIds 'absent' } 'Selected run not found'
    & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $out -RunIds @('disabled', 'enabled')
    Assert-True (@(Import-Csv -LiteralPath (Join-Path $out 'run-summary.csv') -Delimiter ';').Count -eq 2) 'Explicit run selection failed'

    $rollbackOutput = Join-Path $temporaryRoot 'rollback'
    New-Item -ItemType Directory -Path $rollbackOutput, (Join-Path $rollbackOutput 'condition-summary.csv') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $rollbackOutput 'run-summary.csv'), 'original')
    $publicationFailed = $false
    try { & (Join-Path $load 'aggregate-results.ps1') -RunsPath $runs -OutputDir $rollbackOutput -RunIds @('disabled', 'enabled') }
    catch { $publicationFailed = $true }
    Assert-True $publicationFailed 'Expected publication failure was not raised'
    Assert-True ([IO.File]::ReadAllText((Join-Path $rollbackOutput 'run-summary.csv')) -eq 'original') 'CSV publication rollback failed'

    Write-Host 'PASS: query initialization, file publishing, staged aggregation, analysis and duplicate rejection.'
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot -PathType Container) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
    }
}
