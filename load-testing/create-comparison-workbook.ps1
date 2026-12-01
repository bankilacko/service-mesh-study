[CmdletBinding()]
param(
    [string]$ExperimentName,
    [string]$ConfigPath,
    [string]$InputPath,
    [string]$RunDetailsPath,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'publish-generated-file.ps1')
. (Join-Path $PSScriptRoot 'benchmark-validation.ps1')

function Resolve-ProjectPath {
    param([Parameter(Mandatory)][string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path $projectRoot $Path))
}

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot 'benchmark.config.json'
}
else {
    $ConfigPath = Resolve-ProjectPath $ConfigPath
}

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    throw "Configuration file not found: $ConfigPath"
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

if ([string]::IsNullOrWhiteSpace($ExperimentName)) {
    $ExperimentName = [string]$config.experimentName
}

if (
    [string]::IsNullOrWhiteSpace($ExperimentName) -or
    $ExperimentName.Length -gt 63 -or
    $ExperimentName -notmatch '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
) {
    throw "Invalid experiment name: $ExperimentName"
}

$Scenarios = @(Get-ConfiguredScenarios -Values @($config.scenarios))
$VuLevels = @(ConvertTo-ConfiguredIntegers -Values @($config.vus) -Name 'VU levels' -Maximum 2147483647 | Sort-Object)
$RepeatNumbers = @(ConvertTo-ConfiguredIntegers -Values @($config.repeats) -Name 'Repeat numbers' -Maximum 10000)

if ($Scenarios.Count -eq 0 -or $VuLevels.Count -eq 0) {
    throw 'The benchmark configuration must define at least one scenario and one VU level.'
}

$experimentRoot = Join-Path (Join-Path $projectRoot 'results') $ExperimentName
$analysisDir = Join-Path $experimentRoot 'analysis'

if ([string]::IsNullOrWhiteSpace($InputPath)) {
    $InputPath = Join-Path $analysisDir 'baseline-istio-comparison.csv'
}
else {
    $InputPath = Resolve-ProjectPath $InputPath
}

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path $analysisDir 'service-mesh-comparison.xlsx'
}
else {
    $OutputPath = Resolve-ProjectPath $OutputPath
}

if ([string]::IsNullOrWhiteSpace($RunDetailsPath)) {
    $RunDetailsPath = Join-Path (Split-Path -Parent $InputPath) 'run-details.csv'
}
else {
    $RunDetailsPath = Resolve-ProjectPath $RunDetailsPath
}

if (-not (Test-Path -LiteralPath $InputPath -PathType Leaf)) {
    throw "Comparison input not found: $InputPath. Run analyze-repeatability.ps1 first."
}

if (-not (Test-Path -LiteralPath $RunDetailsPath -PathType Leaf)) {
    throw "Run details input not found: $RunDetailsPath. Run analyze-repeatability.ps1 first."
}
if ([System.IO.Path]::GetFullPath($InputPath) -eq [System.IO.Path]::GetFullPath($OutputPath) -or
    [System.IO.Path]::GetFullPath($RunDetailsPath) -eq [System.IO.Path]::GetFullPath($OutputPath)) {
    throw 'Input CSV and output workbook paths must be different.'
}

function ConvertTo-OptionalNumber {
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Field
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $null
    }

    $text = ([string]$Value).Trim().Replace(' ', '')
    $number = 0.0
    $styles = [System.Globalization.NumberStyles]::Float
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $hungarian = [System.Globalization.CultureInfo]::GetCultureInfo('hu-HU')

    if ([double]::TryParse($text, $styles, $invariant, [ref]$number)) {
        if (-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)) {
            return $number
        }
    }

    if ([double]::TryParse($text, $styles, $hungarian, [ref]$number)) {
        if (-not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)) {
            return $number
        }
    }

    throw "Invalid numeric value in '$Field': '$Value'"
}

function Get-RequiredNumber {
    param(
        [Parameter(Mandatory)][object]$Record,
        [Parameter(Mandatory)][string]$Property,
        [Parameter(Mandatory)][string]$Context
    )

    $value = ConvertTo-OptionalNumber -Value $Record.$Property -Field "$Context / $Property"
    if ($null -eq $value) {
        throw "Missing numeric value: $Context / $Property"
    }

    return [double]$value
}

function Get-RelativeChange {
    param(
        [double]$Baseline,
        [double]$Istio
    )

    if ([math]::Abs($Baseline) -lt 1e-12) {
        return $null
    }

    return (($Istio - $Baseline) / [math]::Abs($Baseline)) * 100.0
}

function Get-PairedResourceData {
    param([object[]]$Runs, [string]$AppField, [string]$PodField, [string]$Context)

    $pairs = @{ Baseline = @{}; Istio = @{} }
    foreach ($run in $Runs) {
        $repeat = 0
        if ($run.Mode -notin @('Baseline', 'Istio') -or
            -not [int]::TryParse([string]$run.Repeat, [ref]$repeat) -or $repeat -lt 1) {
            throw "Invalid mode or repeat in run details: $Context / $($run.TestId)"
        }
        if ($pairs[$run.Mode].ContainsKey($repeat)) {
            throw "Duplicate mode/repeat in run details: $Context / $($run.Mode) / $repeat"
        }
        $app = ConvertTo-OptionalNumber $run.$AppField "$Context / $($run.TestId) / $AppField"
        $pod = ConvertTo-OptionalNumber $run.$PodField "$Context / $($run.TestId) / $PodField"
        if ($null -eq $app -or $null -eq $pod) {
            throw "Missing paired resource value: $Context / $($run.TestId)"
        }
        $pairs[$run.Mode][$repeat] = @{ App = [double]$app; Pod = [double]$pod }
    }

    if ($pairs.Baseline.Count -eq 0 -or $pairs.Baseline.Count -ne $pairs.Istio.Count) {
        throw "Unpaired Baseline/Istio repetitions: $Context"
    }
    $baselineApp = 0.0; $istioApp = 0.0; $baselinePod = 0.0; $istioPod = 0.0
    $proxy = 0.0; $appDelta = 0.0; $podOverhead = 0.0
    foreach ($repeat in $pairs.Baseline.Keys) {
        if (-not $pairs.Istio.ContainsKey($repeat)) {
            throw "Unpaired Baseline/Istio repetition $repeat`: $Context"
        }
        $b = $pairs.Baseline[$repeat]
        $i = $pairs.Istio[$repeat]
        $baselineApp += $b.App; $istioApp += $i.App
        $baselinePod += $b.Pod; $istioPod += $i.Pod
        $proxy += $i.Pod - $i.App
        $appDelta += $i.App - $b.App
        $podOverhead += $i.Pod - $b.Pod
    }
    $count = $pairs.Baseline.Count
    return [pscustomobject]@{
        BaselineApp = $baselineApp / $count; IstioApp = $istioApp / $count
        BaselinePod = $baselinePod / $count; IstioPod = $istioPod / $count
        Proxy = $proxy / $count; AppDelta = $appDelta / $count
        PodOverhead = $podOverhead / $count; Count = $count
    }
}

function Get-ExcelColor {
    param([int]$R, [int]$G, [int]$B)
    return ($R + ($G -shl 8) + ($B -shl 16))
}

function Set-MergedText {
    param(
        $Sheet,
        [int]$Row,
        [int]$Columns,
        [string]$Text,
        [string]$Kind
    )

    $range = $Sheet.Range($Sheet.Cells($Row, 1), $Sheet.Cells($Row, $Columns))
    $null = $range.Merge()
    $Sheet.Cells($Row, 1).Value2 = $Text
    $range.VerticalAlignment = -4108
    $range.WrapText = $true
    $range.HorizontalAlignment = -4131
    $range.Font.Name = 'Calibri'

    switch ($Kind) {
        'title' {
            $range.Interior.Color = Get-ExcelColor 23 54 93
            $range.Font.Color = Get-ExcelColor 255 255 255
            $range.Font.Bold = $true
            $range.Font.Size = 18
            $range.RowHeight = 32
        }
        'subtitle' {
            $range.Interior.Color = Get-ExcelColor 234 242 248
            $range.Font.Color = Get-ExcelColor 75 85 99
            $range.Font.Italic = $true
            $range.Font.Size = 10
            $range.RowHeight = 23
        }
        'section' {
            $range.Interior.Color = Get-ExcelColor 217 234 247
            $range.Font.Color = Get-ExcelColor 23 54 93
            $range.Font.Bold = $true
            $range.Font.Size = 12
            $range.RowHeight = 24
        }
        'description' {
            $range.Interior.Color = Get-ExcelColor 243 246 249
            $range.Font.Color = Get-ExcelColor 31 41 55
            $range.Font.Size = 9
            $range.RowHeight = 43
        }
        'note' {
            $range.Font.Color = Get-ExcelColor 55 65 81
            $range.Font.Size = 9
            $range.RowHeight = 30
        }
    }
}

function Write-TableSection {
    param(
        $Sheet,
        [int]$StartRow,
        [string]$Title,
        [string]$Description,
        [string[]]$Headers,
        [System.Collections.Generic.List[object]]$Rows,
        [hashtable]$NumberFormats = @{}
    )

    $columnCount = $Headers.Count
    Set-MergedText -Sheet $Sheet -Row $StartRow -Columns $columnCount -Text $Title -Kind 'section'
    Set-MergedText -Sheet $Sheet -Row ($StartRow + 1) -Columns $columnCount -Text $Description -Kind 'description'

    $headerRow = $StartRow + 2
    $headerRange = $Sheet.Range(
        $Sheet.Cells($headerRow, 1),
        $Sheet.Cells($headerRow, $columnCount)
    )

    for ($column = 0; $column -lt $columnCount; $column++) {
        $Sheet.Cells($headerRow, $column + 1).Value2 = $Headers[$column]
    }

    $headerRange.Interior.Color = Get-ExcelColor 47 117 181
    $headerRange.Font.Color = Get-ExcelColor 255 255 255
    $headerRange.Font.Bold = $true
    $headerRange.Font.Name = 'Calibri'
    $headerRange.Font.Size = 9
    $headerRange.HorizontalAlignment = -4108
    $headerRange.VerticalAlignment = -4108
    $headerRange.WrapText = $true
    $headerRange.RowHeight = 38

    $dataStart = $headerRow + 1
    $dataCount = [math]::Max(1, $Rows.Count)
    $dataEnd = $dataStart + $dataCount - 1
    $dataRange = $Sheet.Range(
        $Sheet.Cells($dataStart, 1),
        $Sheet.Cells($dataEnd, $columnCount)
    )

    if ($Rows.Count -gt 0) {
        for ($row = 0; $row -lt $Rows.Count; $row++) {
            $rowValues = [object[]]$Rows[$row]
            for ($column = 0; $column -lt $columnCount; $column++) {
                $cell = $Sheet.Cells.Item([int]($dataStart + $row), [int]($column + 1))
                $value = $rowValues[$column]

                if ($null -eq $value) {
                    $cell.Value2 = $null
                }
                elseif ($value -is [string]) {
                    $cell.Value2 = [string]$value
                }
                elseif ($value -is [ValueType]) {
                    $cell.Value2 = [double]$value
                }
                else {
                    $cell.Value2 = [string]$value
                }
            }
        }

        for ($row = $dataStart; $row -le $dataEnd; $row++) {
            if ((($row - $dataStart) % 2) -eq 0) {
                $Sheet.Range(
                    $Sheet.Cells($row, 1),
                    $Sheet.Cells($row, $columnCount)
                ).Interior.Color = Get-ExcelColor 240 245 250
            }
        }

        foreach ($formatEntry in $NumberFormats.GetEnumerator()) {
            $Sheet.Range(
                $Sheet.Cells($dataStart, [int]$formatEntry.Key),
                $Sheet.Cells($dataEnd, [int]$formatEntry.Key)
            ).NumberFormat = [string]$formatEntry.Value
        }
    }
    else {
        $dataRange.Merge()
        $Sheet.Cells($dataStart, 1).Value2 = 'No comparable data is available for this section.'
        $dataRange.Interior.Color = Get-ExcelColor 243 246 249
        $dataRange.Font.Italic = $true
        $dataRange.Font.Color = Get-ExcelColor 100 110 125
        $dataRange.RowHeight = 24
    }

    $fullRange = $Sheet.Range(
        $Sheet.Cells($headerRow, 1),
        $Sheet.Cells($dataEnd, $columnCount)
    )
    $fullRange.Borders.LineStyle = 1
    $fullRange.Borders.Color = Get-ExcelColor 214 222 232
    $fullRange.Borders.Weight = 2

    $dataRange.VerticalAlignment = -4108
    $dataRange.Font.Name = 'Calibri'
    $dataRange.Font.Size = 9
    $dataRange.HorizontalAlignment = -4108
    $dataRange.RowHeight = 20
    $Sheet.Range($Sheet.Cells($dataStart, 1), $Sheet.Cells($dataEnd, 1)).HorizontalAlignment = -4131

    return ($dataEnd + 1)
}

function Add-WorksheetHeader {
    param(
        $Sheet,
        [string]$Title,
        [string]$Subtitle,
        [string]$Description,
        [int]$ColumnCount
    )

    Set-MergedText -Sheet $Sheet -Row 1 -Columns $ColumnCount -Text $Title -Kind 'title'
    Set-MergedText -Sheet $Sheet -Row 2 -Columns $ColumnCount -Text $Subtitle -Kind 'subtitle'
    Set-MergedText -Sheet $Sheet -Row 3 -Columns $ColumnCount -Text $Description -Kind 'description'
}

function Add-Notes {
    param(
        $Sheet,
        [int]$StartRow,
        [int]$ColumnCount,
        [string[]]$Notes
    )

    Set-MergedText -Sheet $Sheet -Row $StartRow -Columns $ColumnCount -Text 'METHODOLOGICAL NOTES' -Kind 'section'
    for ($index = 0; $index -lt $Notes.Count; $index++) {
        Set-MergedText -Sheet $Sheet -Row ($StartRow + $index + 1) -Columns $ColumnCount `
            -Text ('• ' + $Notes[$index]) -Kind 'note'
    }
    return ($StartRow + $Notes.Count)
}

# Read and validate the comparison data exported by analyze-repeatability.ps1.
$records = @(Import-Csv -LiteralPath $InputPath -Delimiter ';' -Encoding UTF8)
if ($records.Count -eq 0) {
    throw "Comparison CSV contains no data rows: $InputPath"
}

$requiredColumns = @(
    'Scenario', 'VUs', 'Metric',
    'BaselineRunCount', 'BaselineMean', 'BaselineMedian', 'BaselineCVPct',
    'IstioRunCount', 'IstioMean', 'IstioMedian', 'IstioCVPct',
    'AbsoluteDelta', 'PercentDelta'
)
$availableColumns = @($records[0].PSObject.Properties.Name)
$missingColumns = @($requiredColumns | Where-Object { $_ -notin $availableColumns })
if ($missingColumns.Count -gt 0) {
    throw "Missing column(s) in comparison CSV: $($missingColumns -join ', ')"
}

$comparisonMap = @{}
foreach ($record in $records) {
    $scenario = [string]$record.Scenario
    $vus = [int]$record.VUs
    $metric = [string]$record.Metric
    $key = "$scenario|$vus|$metric"

    if ($scenario -notin $Scenarios) {
        throw "Unexpected scenario in comparison CSV: $scenario"
    }
    if ($vus -notin $VuLevels) {
        throw "Unexpected VU level in comparison CSV: $vus"
    }
    if ($comparisonMap.ContainsKey($key)) {
        throw "Duplicate comparison row: $key"
    }

    foreach ($field in @('BaselineRunCount', 'BaselineMean', 'IstioRunCount', 'IstioMean')) {
        [void](Get-RequiredNumber -Record $record -Property $field -Context $key)
    }

    $comparisonMap[$key] = $record
}

$performanceDefinitions = @(
    [pscustomobject]@{ Metric = 'k6_http_req_avg_ms_stable'; Label = 'Average response time'; Group = 'Latency'; Format = '0.00' }
    [pscustomobject]@{ Metric = 'k6_http_req_p50_ms_stable'; Label = 'P50 response time'; Group = 'Latency'; Format = '0.00' }
    [pscustomobject]@{ Metric = 'k6_http_req_p95_ms_stable'; Label = 'P95 response time'; Group = 'Latency'; Format = '0.00' }
    [pscustomobject]@{ Metric = 'k6_requests_stable'; Label = 'Completed requests'; Group = 'Requests'; Format = '#,##0.00' }
    [pscustomobject]@{ Metric = 'k6_throughput_rps_stable'; Label = 'Throughput'; Group = 'Throughput'; Format = '0.00' }
    [pscustomobject]@{ Metric = 'k6_http_failure_rate_stable'; Label = 'HTTP failure rate'; Group = 'Reliability'; Format = '0.00%' }
    [pscustomobject]@{ Metric = 'k6_checks_pass_rate_stable'; Label = 'Checks pass rate'; Group = 'Reliability'; Format = '0.00%' }
)

$performanceGroups = @(
    [pscustomobject]@{ Key = 'Latency'; Title = '1. RESPONSE TIME'; Description = 'Average, P50 and P95 HTTP response-time values. Values are the arithmetic means and medians of the per-run metric across the completed repetitions. Lower response times indicate better performance.' }
    [pscustomobject]@{ Key = 'Requests'; Title = '2. COMPLETED REQUESTS'; Description = 'Mean number of HTTP requests completed during the stable measurement interval. This is a run-level count averaged across repetitions, not a request rate.' }
    [pscustomobject]@{ Key = 'Throughput'; Title = '3. THROUGHPUT'; Description = 'Mean HTTP requests per second during the stable measurement interval. Higher throughput indicates more requests processed per second.' }
    [pscustomobject]@{ Key = 'Reliability'; Title = '4. RELIABILITY'; Description = 'HTTP failure rate and k6 check pass rate. Rate values are stored as proportions from 0 to 1 and displayed as percentages. Lower failure rate and higher check pass rate are preferable.' }
)

$performanceRowsByGroup = @{}
foreach ($group in $performanceGroups) {
    $performanceRowsByGroup[$group.Key] = [System.Collections.Generic.List[object]]::new()
}

foreach ($scenario in $Scenarios) {
    foreach ($vus in $VuLevels) {
        foreach ($definition in $performanceDefinitions) {
            $key = "$scenario|$vus|$($definition.Metric)"
            if (-not $comparisonMap.ContainsKey($key)) {
                continue
            }

            $record = $comparisonMap[$key]
            $baselineMean = Get-RequiredNumber $record 'BaselineMean' $key
            $istioMean = Get-RequiredNumber $record 'IstioMean' $key
            $baselineMedian = ConvertTo-OptionalNumber $record.BaselineMedian "$key / BaselineMedian"
            $istioMedian = ConvertTo-OptionalNumber $record.IstioMedian "$key / IstioMedian"
            $baselineCv = ConvertTo-OptionalNumber $record.BaselineCVPct "$key / BaselineCVPct"
            $istioCv = ConvertTo-OptionalNumber $record.IstioCVPct "$key / IstioCVPct"
            $absoluteDelta = ConvertTo-OptionalNumber $record.AbsoluteDelta "$key / AbsoluteDelta"
            $percentDelta = ConvertTo-OptionalNumber $record.PercentDelta "$key / PercentDelta"

            if ($null -eq $absoluteDelta) { $absoluteDelta = $istioMean - $baselineMean }

            $row = [object[]]@(
                $scenario,
                [double]$vus,
                $definition.Label,
                $baselineMean,
                $istioMean,
                $absoluteDelta,
                $percentDelta,
                $baselineMedian,
                $istioMedian,
                $baselineCv,
                $istioCv,
                (Get-RequiredNumber $record 'BaselineRunCount' $key),
                (Get-RequiredNumber $record 'IstioRunCount' $key)
            )
            $performanceRowsByGroup[$definition.Group].Add($row)
        }
    }
}

$serviceDefinitions = @(
    [pscustomobject]@{ Key = 'api'; Label = 'API Service' }
    [pscustomobject]@{ Key = 'cpu'; Label = 'CPU Service' }
    [pscustomobject]@{ Key = 'db'; Label = 'DB Service' }
    [pscustomobject]@{ Key = 'postgres'; Label = 'PostgreSQL' }
)

$runDetails = @(Import-Csv -LiteralPath $RunDetailsPath -Delimiter ';' -Encoding UTF8)
if ($runDetails.Count -eq 0) {
    throw "Run details CSV contains no data rows: $RunDetailsPath"
}
$detailColumns = @('ExperimentName', 'Namespace', 'Mode', 'Scenario', 'VUs', 'Repeat', 'TestId')
foreach ($service in $serviceDefinitions) {
    foreach ($suffix in @('app_cpu_mcpu', 'pod_cpu_mcpu', 'app_memory_mib', 'pod_memory_mib')) {
        $detailColumns += "$($service.Key)_${suffix}_analysis_avg"
    }
}
$missingDetailColumns = @($detailColumns | Where-Object { $_ -notin $runDetails[0].PSObject.Properties.Name })
if ($missingDetailColumns.Count -gt 0) {
    throw "Missing column(s) in run details CSV: $($missingDetailColumns -join ', ')"
}
$runIds = @{}
$runsByCondition = @{}
foreach ($run in $runDetails) {
    $vu = 0; $repeat = 0
    if ($run.ExperimentName -cne $ExperimentName -or $run.Namespace -cne [string]$config.namespace -or
        $run.Scenario -notin $Scenarios -or $run.Mode -notin @('Baseline', 'Istio') -or
        -not [int]::TryParse([string]$run.VUs, [ref]$vu) -or $vu -notin $VuLevels -or
        -not [int]::TryParse([string]$run.Repeat, [ref]$repeat) -or $repeat -notin $RepeatNumbers -or
        [string]::IsNullOrWhiteSpace([string]$run.TestId)) {
        throw "Invalid or incompatible run details row: $($run.TestId)"
    }
    if ($runIds.ContainsKey($run.TestId)) {
        throw "Duplicate test ID in run details: $($run.TestId)"
    }
    $runIds[$run.TestId] = $true
    $conditionKey = "$($run.Scenario)|$vu"
    if (-not $runsByCondition.ContainsKey($conditionKey)) {
        $runsByCondition[$conditionKey] = [System.Collections.Generic.List[object]]::new()
    }
    $runsByCondition[$conditionKey].Add($run)
}

$cpuRows = [System.Collections.Generic.List[object]]::new()
$memoryRows = [System.Collections.Generic.List[object]]::new()

foreach ($scenario in $Scenarios) {
    foreach ($vus in $VuLevels) {
        $conditionKey = "$scenario|$vus"
        if (-not $runsByCondition.ContainsKey($conditionKey)) {
            continue
        }
        foreach ($service in $serviceDefinitions) {
            foreach ($kind in @(
                    @{ Name = 'CPU'; Suffix = 'cpu_mcpu'; Rows = $cpuRows },
                    @{ Name = 'memory'; Suffix = 'memory_mib'; Rows = $memoryRows }
                )) {
                $context = "$scenario / $vus / $($service.Key) / $($kind.Name)"
                $data = Get-PairedResourceData -Runs $runsByCondition[$conditionKey].ToArray() `
                    -AppField "$($service.Key)_app_$($kind.Suffix)_analysis_avg" `
                    -PodField "$($service.Key)_pod_$($kind.Suffix)_analysis_avg" -Context $context
                if ([math]::Abs($data.BaselineApp - $data.BaselinePod) -gt 0.02) {
                    throw "Baseline app/pod values differ unexpectedly: $context"
                }
                if ($data.IstioPod + 0.02 -lt $data.IstioApp) {
                    throw "Istio pod value is lower than application value: $context"
                }
                $kind.Rows.Add([object[]]@(
                        $scenario, [double]$vus, $service.Label,
                        $data.BaselineApp, $data.IstioApp, $data.AppDelta,
                        (Get-RelativeChange $data.BaselineApp $data.IstioApp), $data.Proxy,
                        $data.BaselinePod, $data.IstioPod, $data.PodOverhead,
                        (Get-RelativeChange $data.BaselinePod $data.IstioPod),
                        $data.Count, $data.Count
                    ))
            }
        }
    }
}

Write-Host '=== COMPARISON DATA VALIDATED ===' -ForegroundColor Cyan
Write-Host "Experiment: $ExperimentName"
Write-Host "Scenarios: $($Scenarios -join ', ')"
Write-Host "VU levels: $($VuLevels -join ', ')"
Write-Host "Performance rows: $((@($performanceRowsByGroup.Values | ForEach-Object { $_.Count }) | Measure-Object -Sum).Sum)"
Write-Host "CPU rows: $($cpuRows.Count)"
Write-Host "Memory rows: $($memoryRows.Count)"
Write-Host "Input: $InputPath"
Write-Host "Output: $OutputPath"

# Build the workbook. Requires the Microsoft Excel desktop application on Windows.
$excel = $null
$workbook = $null
$performanceSheet = $null
$cpuSheet = $null
$memorySheet = $null
$temporaryOutputPath = $null

try {
    try {
        $excel = New-Object -ComObject Excel.Application
    }
    catch {
        throw 'Microsoft Excel desktop application is required to create the workbook.'
    }

    $excel.Visible = $false
    $excel.DisplayAlerts = $false
    $workbook = $excel.Workbooks.Add()

    while ($workbook.Worksheets.Count -lt 3) {
        $null = $workbook.Worksheets.Add()
    }
    while ($workbook.Worksheets.Count -gt 3) {
        $workbook.Worksheets.Item($workbook.Worksheets.Count).Delete()
    }

    $performanceSheet = $workbook.Worksheets.Item(1)
    $cpuSheet = $workbook.Worksheets.Item(2)
    $memorySheet = $workbook.Worksheets.Item(3)

    $performanceSheet.Name = 'Performance'
    $cpuSheet.Name = 'CPU'
    $memorySheet.Name = 'Memory'

    # PERFORMANCE worksheet.
    $performanceHeaders = @(
        'Scenario', 'VU', 'Metric',
        'Baseline mean', 'Istio mean', 'Difference', 'Change (%)',
        'Baseline median', 'Istio median',
        'Baseline CV (%)', 'Istio CV (%)',
        'Baseline runs', 'Istio runs'
    )
    Add-WorksheetHeader -Sheet $performanceSheet `
        -Title 'SERVICE MESH – PERFORMANCE COMPARISON' `
        -Subtitle "Experiment: $ExperimentName | Baseline vs Istio | Stable measurement interval" `
        -Description 'Comparison of k6 run-level metrics across the configured scenarios, VU levels and completed repetitions. Means and medians describe the distribution of per-run metric values; P95 is the mean/median of run-level P95 values, not a percentile recalculated from all requests.' `
        -ColumnCount $performanceHeaders.Count

    $row = 5
    foreach ($group in $performanceGroups) {
        $formats = @{
            4 = '0.00'; 5 = '0.00'; 6 = '+0.00;-0.00;0.00'; 7 = '+0.0"%";-0.0"%";0.0"%"'
            8 = '0.00'; 9 = '0.00'; 10 = '0.0"%"'; 11 = '0.0"%"'; 12 = '0'; 13 = '0'
        }
        if ($group.Key -eq 'Reliability') {
            $formats[4] = '0.00%'
            $formats[5] = '0.00%'
            $formats[6] = '+0.00%;-0.00%;0.00%'
            $formats[7] = '+0.0"%";-0.0"%";0.0"%"'
            $formats[8] = '0.00%'
            $formats[9] = '0.00%'
        }
        elseif ($group.Key -eq 'Requests') {
            $formats[4] = '#,##0.00'; $formats[5] = '#,##0.00'; $formats[6] = '+#,##0.00;-#,##0.00;0.00'
            $formats[8] = '#,##0.00'; $formats[9] = '#,##0.00'
        }

        $row = Write-TableSection -Sheet $performanceSheet -StartRow $row `
            -Title $group.Title -Description $group.Description `
            -Headers $performanceHeaders -Rows $performanceRowsByGroup[$group.Key] `
            -NumberFormats $formats
        $row += 2
    }

    $row = Add-Notes -Sheet $performanceSheet -StartRow $row -ColumnCount $performanceHeaders.Count -Notes @(
        'Difference = Istio mean − Baseline mean. Relative change = difference / absolute Baseline mean × 100. Positive and negative changes must be interpreted according to the metric: higher throughput and check pass rate are generally favourable, while higher latency and failure rate are generally unfavourable.',
        'HTTP failure rate and check pass rate are proportions between 0 and 1 in the input data and are formatted as percentages in this workbook. The relative change column is already expressed in percent.',
        'CV (coefficient of variation) is provided by analyze-repeatability.ps1 for context on run-to-run variability. The repeatability workbook contains the more detailed repeatability and outlier analysis.',
        'Source: baseline-istio-comparison.csv generated by load-testing/analyze-repeatability.ps1.'
    )

    # CPU worksheet.
    $resourceHeaders = @(
        'Scenario', 'VU', 'Service',
        'Baseline app CPU (mCPU)', 'Istio app CPU (mCPU)',
        'App CPU difference (mCPU)', 'App CPU change (%)',
        'Estimated proxy CPU (mCPU)',
        'Baseline pod CPU (mCPU)', 'Istio pod CPU (mCPU)',
        'Pod CPU overhead (mCPU)', 'Pod overhead (%)',
        'Baseline runs', 'Istio runs'
    )
    Add-WorksheetHeader -Sheet $cpuSheet `
        -Title 'SERVICE MESH – CPU RESOURCE COMPARISON' `
        -Subtitle "Experiment: $ExperimentName | Application, estimated proxy and total pod CPU" `
        -Description 'CPU values are averages of per-run Prometheus analysis_avg values, expressed in millicores (mCPU). The estimated proxy value is derived as Istio total pod CPU minus Istio application-container CPU.' `
        -ColumnCount $resourceHeaders.Count

    $cpuNumberFormats = @{
        4 = '0.00'; 5 = '0.00'; 6 = '+0.00;-0.00;0.00'; 7 = '+0.0"%";-0.0"%";0.0"%"'
        8 = '0.00'; 9 = '0.00'; 10 = '0.00'; 11 = '+0.00;-0.00;0.00'
        12 = '+0.0"%";-0.0"%";0.0"%"'; 13 = '0'; 14 = '0'
    }
    $row = Write-TableSection -Sheet $cpuSheet -StartRow 5 `
        -Title 'CPU USAGE AND ISTIO POD OVERHEAD' `
        -Description 'Application change = Istio app CPU − Baseline app CPU. Estimated proxy CPU = Istio pod CPU − Istio app CPU. Total pod overhead = Istio pod CPU − Baseline pod CPU. The pod overhead includes the combined change in application and sidecar resource usage; it is not the proxy-only value.' `
        -Headers $resourceHeaders -Rows $cpuRows -NumberFormats $cpuNumberFormats

    $row = Add-Notes -Sheet $cpuSheet -StartRow ($row + 2) -ColumnCount $resourceHeaders.Count -Notes @(
        'Each Baseline/Istio pair uses the same repeat number; app and pod values come from the same run. All displayed resource means and differences use the same complete pairs.',
        'Estimated proxy CPU is the mean of per-run Istio pod minus application CPU; it is not a direct measurement of the proxy container alone.',
        'CPU values are Prometheus analysis_avg values for each run. The aggregation and analysis pipeline determines the measurement window and excludes the initial CPU rate warm-up interval.',
        'Percentage changes are calculated relative to the corresponding Baseline value. A positive overhead means the total Istio pod used more CPU than its Baseline counterpart.'
    )

    # MEMORY worksheet.
    $memoryHeaders = @(
        'Scenario', 'VU', 'Service',
        'Baseline app memory (MiB)', 'Istio app memory (MiB)',
        'App memory difference (MiB)', 'App memory change (%)',
        'Estimated proxy memory (MiB)',
        'Baseline pod memory (MiB)', 'Istio pod memory (MiB)',
        'Pod memory overhead (MiB)', 'Pod overhead (%)',
        'Baseline runs', 'Istio runs'
    )
    Add-WorksheetHeader -Sheet $memorySheet `
        -Title 'SERVICE MESH – MEMORY RESOURCE COMPARISON' `
        -Subtitle "Experiment: $ExperimentName | Application, estimated proxy and total pod memory" `
        -Description 'Memory values are averages of per-run Prometheus analysis_avg values, expressed in mebibytes (MiB). The estimated proxy value is derived as Istio total pod memory minus Istio application-container memory.' `
        -ColumnCount $memoryHeaders.Count

    $memoryNumberFormats = @{
        4 = '0.00'; 5 = '0.00'; 6 = '+0.00;-0.00;0.00'; 7 = '+0.0"%";-0.0"%";0.0"%"'
        8 = '0.00'; 9 = '0.00'; 10 = '0.00'; 11 = '+0.00;-0.00;0.00'
        12 = '+0.0"%";-0.0"%";0.0"%"'; 13 = '0'; 14 = '0'
    }
    $row = Write-TableSection -Sheet $memorySheet -StartRow 5 `
        -Title 'MEMORY USAGE AND ISTIO POD OVERHEAD' `
        -Description 'Application change = Istio app memory − Baseline app memory. Estimated proxy memory = Istio pod memory − Istio app memory. Total pod overhead = Istio pod memory − Baseline pod memory. Pod overhead represents the combined difference in application and sidecar memory usage.' `
        -Headers $memoryHeaders -Rows $memoryRows -NumberFormats $memoryNumberFormats

    $row = Add-Notes -Sheet $memorySheet -StartRow ($row + 2) -ColumnCount $memoryHeaders.Count -Notes @(
        'Each Baseline/Istio pair uses the same repeat number; app and pod values come from the same run. All displayed resource means and differences use the same complete pairs.',
        'Estimated proxy memory is the mean of per-run Istio pod minus application memory; it is not a direct proxy-container measurement.',
        'Percentage changes are calculated relative to the corresponding Baseline value. A positive overhead means the total Istio pod used more memory than its Baseline counterpart.',
        'Source: run-details.csv generated by load-testing/analyze-repeatability.ps1.'
    )

    # Consistent layout and print settings for all worksheets.
    $sheetSettings = @(
        @{ Sheet = $performanceSheet; Widths = @(16, 7, 25, 16, 16, 16, 13, 16, 16, 13, 13, 12, 12); LastColumn = 'M' },
        @{ Sheet = $cpuSheet; Widths = @(16, 7, 18, 19, 19, 19, 15, 19, 19, 19, 19, 14, 12, 12); LastColumn = 'N' },
        @{ Sheet = $memorySheet; Widths = @(16, 7, 18, 21, 21, 21, 16, 21, 21, 21, 21, 14, 12, 12); LastColumn = 'N' }
    )

    foreach ($setting in $sheetSettings) {
        for ($index = 0; $index -lt $setting.Widths.Count; $index++) {
            $setting.Sheet.Columns.Item($index + 1).ColumnWidth = $setting.Widths[$index]
        }
        $setting.Sheet.Cells.Font.Name = 'Calibri'
        $setting.Sheet.Activate()
        $excel.ActiveWindow.DisplayGridlines = $false
        $excel.ActiveWindow.Zoom = 80
        $setting.Sheet.PageSetup.Orientation = 2
        $setting.Sheet.PageSetup.Zoom = $false
        $setting.Sheet.PageSetup.FitToPagesWide = 1
        $setting.Sheet.PageSetup.FitToPagesTall = 0
        $setting.Sheet.PageSetup.PrintTitleRows = '$1:$3'
    }

    $outputDirectory = Split-Path -Parent $OutputPath
    if (-not (Test-Path -LiteralPath $outputDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
    }

    $temporaryOutputPath = Join-Path $outputDirectory ('.workbook-' + [guid]::NewGuid().ToString('N') + '.xlsx')
    $workbook.SaveAs($temporaryOutputPath, 51)
    $workbook.Close($false)
    Publish-GeneratedFile -TemporaryPath $temporaryOutputPath -DestinationPath $OutputPath
    $excel.Quit()

    Write-Host "`n=== COMPARISON WORKBOOK CREATED ===" -ForegroundColor Green
    Write-Host "Experiment: $ExperimentName"
    Write-Host "Performance rows: $((@($performanceRowsByGroup.Values | ForEach-Object { $_.Count }) | Measure-Object -Sum).Sum)"
    Write-Host "CPU rows: $($cpuRows.Count)"
    Write-Host "Memory rows: $($memoryRows.Count)"
    Write-Host "Worksheets: Performance, CPU, Memory"
    Write-Host "File: $OutputPath" -ForegroundColor Green
}
catch {
    if ($null -ne $workbook) {
        try { $workbook.Close($false) | Out-Null } catch { Write-Verbose "Workbook cleanup failed: $($_.Exception.Message)" }
    }
    if ($null -ne $excel) {
        try { $excel.Quit() | Out-Null } catch { Write-Verbose "Excel cleanup failed: $($_.Exception.Message)" }
    }
    throw
}
finally {
    foreach ($comObject in @($memorySheet, $cpuSheet, $performanceSheet, $workbook, $excel)) {
        if ($null -ne $comObject -and [System.Runtime.InteropServices.Marshal]::IsComObject($comObject)) {
            try {
                [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($comObject)
            }
            catch {
                Write-Verbose "COM reference cleanup failed: $($_.Exception.Message)"
            }
        }
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    if ($null -ne $temporaryOutputPath -and (Test-Path -LiteralPath $temporaryOutputPath -PathType Leaf)) {
        Remove-Item -LiteralPath $temporaryOutputPath -Force -ErrorAction Stop
    }
}
