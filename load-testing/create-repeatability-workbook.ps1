[CmdletBinding()]
param(
    [string]$ExperimentName,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'publish-generated-file.ps1')
. (Join-Path $PSScriptRoot 'benchmark-validation.ps1')

$script:Culture = [System.Globalization.CultureInfo]::GetCultureInfo('hu-HU')

# =============================================================================
# PATHS AND SETTINGS
# =============================================================================

$projectRoot = Split-Path -Parent $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $PSScriptRoot 'benchmark.config.json'
}

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    throw "Configuration file not found: $ConfigPath"
}

$config = Get-Content -LiteralPath $ConfigPath -Raw |
    ConvertFrom-Json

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

if (
    $null -eq $config.scenarios -or
    @($config.scenarios).Count -eq 0 -or
    $null -eq $config.vus -or
    @($config.vus).Count -eq 0 -or
    $null -eq $config.repeats -or
    @($config.repeats).Count -eq 0
) {
    throw 'Scenarios, VUs and repeats must be configured.'
}

$experimentResultsRoot = Join-Path `
(Join-Path $projectRoot 'results') `
    $ExperimentName

$inputPath = Join-Path $experimentResultsRoot 'analysis\run-details.csv'
$outputDir = Join-Path $experimentResultsRoot 'analysis'
$outputPath = Join-Path $outputDir 'repeatability-analysis.xlsx'

$script:Scenarios = @(Get-ConfiguredScenarios -Values @($config.scenarios))
$script:VusLevels = @(ConvertTo-ConfiguredIntegers -Values @($config.vus) -Name 'VU levels' -Maximum 2147483647 | Sort-Object)
$script:RepeatNumbers = @(ConvertTo-ConfiguredIntegers -Values @($config.repeats) -Name 'Repeat numbers' -Maximum 10000 | Sort-Object)

# Repeatability thresholds based on coefficient of variation (CV).
$script:StableCvThresholdPct = 5.0
$script:ModerateCvThresholdPct = 10.0
$script:HighCvThresholdPct = 20.0

# Potential outlier screening thresholds.
$script:OutlierDeviationThresholdPct = 10.0
$script:PeerAgreementThresholdPct = 5.0

# Application services participating in each scenario.
# CPU and memory metrics always use app-container values only.
$script:ServicesByScenario = [ordered]@{
    'cpu'       = @('api', 'cpu')
    'db'        = @('api', 'db', 'postgres')
    'chain-cpu' = @('api', 'cpu', 'db', 'postgres')
    'chain-db'  = @('api', 'db', 'cpu')
}

$script:ServiceLabels = @{
    api      = 'API Service'
    cpu      = 'CPU Service'
    db       = 'DB Service'
    postgres = 'PostgreSQL'
}

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

function ConvertTo-Number {
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [object]$Value,

        [Parameter(Mandatory)]
        [string]$Field
    )

    if (
        $null -eq $Value -or
        [string]::IsNullOrWhiteSpace([string]$Value)
    ) {
        throw "Missing numeric value: $Field"
    }

    $text = ([string]$Value).Trim()
    $text = $text.Replace(' ', '')
    $text = $text.Replace([string][char]0x00A0, '')

    $number = 0.0
    $valid = [double]::TryParse(
        $text,
        [System.Globalization.NumberStyles]::Float,
        $script:Culture,
        [ref]$number
    )

    if (-not $valid) {
        $valid = [double]::TryParse(
            $text,
            [System.Globalization.NumberStyles]::Float,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [ref]$number
        )
    }

    if (-not $valid) {
        throw "Invalid numeric value: $Field = '$Value'"
    }

    if (
        [double]::IsNaN($number) -or
        [double]::IsInfinity($number)
    ) {
        throw "Non-finite numeric value: $Field = $Value"
    }

    return $number
}


function Get-Stats {
    param(
        [Parameter(Mandatory)]
        [double[]]$Values
    )

    $count = $Values.Count

    if ($count -eq 0) {
        throw 'At least one value is required for statistics.'
    }

    $sorted = [double[]]@($Values | Sort-Object)

    $sum = 0.0

    foreach ($value in $Values) {
        $sum += $value
    }

    $mean = $sum / $count

    if ($count % 2 -eq 0) {
        $middle = [int]($count / 2)
        $median = (
            $sorted[$middle - 1] + $sorted[$middle]
        ) / 2.0
    }
    else {
        $middle = [int][Math]::Floor($count / 2)
        $median = $sorted[$middle]
    }

    $minimum = $sorted[0]
    $maximum = $sorted[-1]
    $range = $maximum - $minimum

    $stdDev = $null
    $cvPct = $null

    if ($count -gt 1) {
        $sumSquared = 0.0

        foreach ($value in $Values) {
            $sumSquared += [Math]::Pow($value - $mean, 2)
        }

        # Sample standard deviation: n - 1 denominator.
        $stdDev = [Math]::Sqrt($sumSquared / ($count - 1))

        if ([Math]::Abs($mean) -gt 0) {
            $cvPct = ($stdDev / [Math]::Abs($mean)) * 100.0
        }
    }

    # Relative range is calculated using the absolute median.
    $spreadPct = $null

    if ([Math]::Abs($median) -gt 0) {
        $spreadPct = ($range / [Math]::Abs($median)) * 100.0
    }

    return [PSCustomObject]@{
        Count     = $count
        Mean      = $mean
        Median    = $median
        Min       = $minimum
        Max       = $maximum
        Range     = $range
        StdDev    = $stdDev
        CVPct     = $cvPct
        SpreadPct = $spreadPct
    }
}


function Get-RepeatAssessment {
    param(
        [Parameter(Mandatory)]
        [double[]]$Values,

        [Parameter(Mandatory)]
        [string[]]$TestIds,

        [Parameter(Mandatory)]
        [int[]]$RepeatNumbers
    )

    $count = $Values.Count

    if (
        $count -eq 0 -or
        $TestIds.Count -ne $count -or
        $RepeatNumbers.Count -ne $count
    ) {
        throw 'Repeatability assessment requires matching values, run IDs and repetition numbers.'
    }

    $stats = Get-Stats -Values $Values
    $medianAbs = [Math]::Abs($stats.Median)

    $deviations = @()

    for ($index = 0; $index -lt $count; $index++) {

        if ($medianAbs -gt 0) {
            $deviationPct = (
                [Math]::Abs($Values[$index] - $stats.Median) /
                $medianAbs
            ) * 100.0
        }
        else {
            if ($Values[$index] -eq 0) {
                $deviationPct = 0.0
            }
            else {
                $deviationPct = 100.0
            }
        }

        $deviations += [PSCustomObject]@{
            Index        = $index
            Repeat       = $RepeatNumbers[$index]
            DeviationPct = $deviationPct
        }
    }

    $largestDeviation = $deviations |
        Sort-Object -Property DeviationPct -Descending |
        Select-Object -First 1

    $candidateIndex = [int]$largestDeviation.Index
    $candidateRepeat = [int]$largestDeviation.Repeat

    $peerAgreementPct = $null
    $candidateIsOutlier = $false

    # Outlier detection requires at least three repetitions.
    if ($count -ge 3) {

        $peerValues = @(
            for ($index = 0; $index -lt $count; $index++) {
                if ($index -ne $candidateIndex) {
                    $Values[$index]
                }
            }
        )

        $peerMean = ($peerValues | Measure-Object -Average).Average
        $peerMinimum = ($peerValues | Measure-Object -Minimum).Minimum
        $peerMaximum = ($peerValues | Measure-Object -Maximum).Maximum
        $peerRange = $peerMaximum - $peerMinimum

        if ([Math]::Abs($peerMean) -gt 0) {
            $peerAgreementPct = (
                $peerRange / [Math]::Abs($peerMean)
            ) * 100.0
        }
        elseif ($peerRange -eq 0) {
            $peerAgreementPct = 0.0
        }
        else {
            $peerAgreementPct = 100.0
        }

        # A potential outlier is flagged only if:
        # 1. It differs from the median by at least 10%.
        # 2. All remaining repetitions agree within 5%.
        $candidateIsOutlier = (
            $largestDeviation.DeviationPct -ge $script:OutlierDeviationThresholdPct -and
            $peerAgreementPct -le $script:PeerAgreementThresholdPct
        )
    }

    $category = 'High'
    $status = ''
    $candidateIndexOutput = $null
    $candidateRepeatOutput = $null
    $cvText = 'not computable'

    if ($null -ne $stats.CVPct) {
        $cvText = (
            [Math]::Round($stats.CVPct, 1)
        ).ToString('0.0', $script:Culture) + '%'
    }

    $spreadText = 'not computable'

    if ($null -ne $stats.SpreadPct) {
        $spreadText = (
            [Math]::Round($stats.SpreadPct, 1)
        ).ToString('0.0', $script:Culture) + '%'
    }

    if ($candidateIsOutlier) {

        $status = (
            'POTENTIAL OUTLIER: repetition ' +
            $candidateRepeat +
            '; CV: ' +
            $cvText +
            '; relative range: ' +
            $spreadText
        )

        $category = 'Outlier'
        $candidateIndexOutput = $candidateIndex
        $candidateRepeatOutput = $candidateRepeat
    }
    elseif ($null -eq $stats.CVPct) {

        $status = (
            'NOT EVALUABLE BY CV; ' +
            'relative range: ' +
            $spreadText
        )

        $category = 'NotEvaluable'
    }
    elseif ($stats.CVPct -le $script:StableCvThresholdPct) {

        $status = (
            'STABLE; CV: ' +
            $cvText +
            '; relative range: ' +
            $spreadText
        )

        $category = 'Stable'
    }
    elseif ($stats.CVPct -le $script:ModerateCvThresholdPct) {

        $status = (
            'MINOR VARIATION; CV: ' +
            $cvText +
            '; relative range: ' +
            $spreadText
        )

        $category = 'Moderate'
    }
    elseif ($stats.CVPct -le $script:HighCvThresholdPct) {

        $status = (
            'SIGNIFICANT VARIABILITY; CV: ' +
            $cvText +
            '; relative range: ' +
            $spreadText
        )

        $category = 'High'
    }
    else {

        $status = (
            'HIGH VARIABILITY; CV: ' +
            $cvText +
            '; relative range: ' +
            $spreadText
        )

        $category = 'VeryHigh'
    }

    return [PSCustomObject]@{
        Category         = $category
        Status           = $status
        CandidateIndex   = $candidateIndexOutput
        CandidateRepeat  = $candidateRepeatOutput
        MaxDeviationPct  = $largestDeviation.DeviationPct
        PeerAgreementPct = $peerAgreementPct
        SpreadPct        = $stats.SpreadPct
        CVPct            = $stats.CVPct
    }
}


function Get-ExcelColor {
    param(
        [int]$R,
        [int]$G,
        [int]$B
    )

    return ($R + ($G -shl 8) + ($B -shl 16))
}


function Set-MergedRow {
    param(
        $Sheet,

        [int]$Row,

        [int]$ColumnCount,

        [string]$Text,

        [string]$Kind
    )

    $range = $Sheet.Range(
        $Sheet.Cells($Row, 1),
        $Sheet.Cells($Row, $ColumnCount)
    )

    $null = $range.Merge()

    $Sheet.Cells($Row, 1).Value2 = $Text

    $range.VerticalAlignment = -4108
    $range.HorizontalAlignment = -4131
    $range.WrapText = $true
    $range.Font.Name = 'Calibri'

    switch ($Kind) {

        'Title' {
            $range.Interior.Color = Get-ExcelColor 47 84 150
            $range.Font.Color = Get-ExcelColor 255 255 255
            $range.Font.Bold = $true
            $range.Font.Size = 14
            $range.RowHeight = 30
        }

        'Description' {
            $range.Interior.Color = Get-ExcelColor 234 242 248
            $range.Font.Color = Get-ExcelColor 55 65 81
            $range.Font.Size = 9
            $range.RowHeight = 38
        }

        'Method' {
            $range.Interior.Color = Get-ExcelColor 248 250 252
            $range.Font.Color = Get-ExcelColor 55 65 81
            $range.Font.Size = 9
            $range.RowHeight = 34
        }

        'Legend' {
            $range.Interior.Color = Get-ExcelColor 243 246 249
            $range.Font.Color = Get-ExcelColor 55 65 81
            $range.Font.Size = 9
            $range.Font.Italic = $true
            $range.RowHeight = 27
        }
    }
}


function Add-RunIdNote {
    param(
        $Cell,

        [string]$TestId,

        [int]$Repeat
    )

    try {
        $null = $Cell.AddComment(
            "Repetition: $Repeat`r`nRun ID: $TestId"
        )

        $Cell.Comment.Visible = $false
    }
    catch {
        Write-Warning "Could not add run ID note for ${TestId}: $($_.Exception.Message)"
    }
}


function Set-AssessmentColor {
    param(
        $Cell,

        [string]$Category,

        [bool]$IsCandidateOutlier = $false
    )

    if ($IsCandidateOutlier) {
        $Cell.Interior.Color = Get-ExcelColor 248 203 203
        $Cell.Font.Color = Get-ExcelColor 156 0 6
        return
    }

    switch ($Category) {

        'Stable' {
            $Cell.Interior.Color = Get-ExcelColor 226 239 218
            $Cell.Font.Color = Get-ExcelColor 0 97 0
        }

        'Moderate' {
            $Cell.Interior.Color = Get-ExcelColor 255 242 204
            $Cell.Font.Color = Get-ExcelColor 127 96 0
        }

        'High' {
            $Cell.Interior.Color = Get-ExcelColor 252 228 214
            $Cell.Font.Color = Get-ExcelColor 156 87 0
        }

        'VeryHigh' {
            $Cell.Interior.Color = Get-ExcelColor 248 203 203
            $Cell.Font.Color = Get-ExcelColor 156 0 6
        }

        'NotEvaluable' {
            $Cell.Interior.Color = Get-ExcelColor 230 230 230
            $Cell.Font.Color = Get-ExcelColor 89 89 89
        }

        default {
            $Cell.Interior.Color = Get-ExcelColor 252 228 214
            $Cell.Font.Color = Get-ExcelColor 156 87 0
        }
    }
}


# =============================================================================
# INPUT VALIDATION
# =============================================================================

if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) {
    throw (
        "Input file not found: $inputPath`n" +
        'Run analyze-repeatability.ps1 first.'
    )
}

Write-Host '=== VALIDATING INPUT DATA ===' -ForegroundColor Cyan

$runs = @(
    Import-Csv -LiteralPath $inputPath -Delimiter ';'
)

if ($runs.Count -eq 0) {
    throw "No completed runs found in: $inputPath"
}

foreach ($scenario in $script:Scenarios) {
    if (-not $script:ServicesByScenario.Contains($scenario)) {
        throw "No service mapping defined for scenario: $scenario"
    }
}

$requiredFields = @(
    'Mode',
    'Scenario',
    'VUs',
    'Repeat',
    'TestId',
    'TestStatus',
    'PrometheusStatus',
    'k6_http_req_p95_ms_stable',
    'k6_throughput_rps_stable'
)

foreach ($service in @('api', 'cpu', 'db', 'postgres')) {
    $requiredFields += "${service}_app_cpu_mcpu_analysis_avg"
    $requiredFields += "${service}_app_memory_mib_analysis_avg"
}

$availableFields = @(
    $runs[0].PSObject.Properties.Name
)

$missingFields = @(
    $requiredFields |
        Where-Object { $_ -notin $availableFields }
)

if ($missingFields.Count -gt 0) {
    throw (
        'Missing column(s) in run-details.csv: ' +
        ($missingFields -join ', ')
    )
}

$script:Modes = @('Baseline', 'Istio')
$script:RunGroups = @{}

foreach ($run in $runs) {

    if ($run.Mode -notin $script:Modes) {
        throw "Unknown test mode: $($run.Mode)"
    }

    if ($run.Scenario -notin $script:Scenarios) {
        throw "Unknown scenario: $($run.Scenario)"
    }

    try {
        $vu = [int]$run.VUs
        $repeatNumber = [int]$run.Repeat
    }
    catch {
        throw "Invalid VU or repetition number: $($run.TestId)"
    }

    if ($vu -notin $script:VusLevels) {
        throw "Unexpected VU value: $($run.VUs)"
    }

    if ($repeatNumber -notin $script:RepeatNumbers) {
        throw "Unexpected repetition number: $($run.Repeat)"
    }

    if ([string]::IsNullOrWhiteSpace([string]$run.TestId)) {
        throw 'An empty run ID was found in the CSV.'
    }

    if (
        $run.TestStatus -ne 'completed' -or
        $run.PrometheusStatus -ne 'completed'
    ) {
        throw "A run did not complete successfully: $($run.TestId)"
    }

    $key = "$($run.Mode)|$($run.Scenario)|$vu"

    if (-not $script:RunGroups.ContainsKey($key)) {
        $script:RunGroups[$key] = New-Object 'System.Collections.Generic.List[object]'
    }

    $duplicate = @(
        $script:RunGroups[$key] |
            Where-Object { [int]$_.Repeat -eq $repeatNumber }
    )

    if ($duplicate.Count -gt 0) {
        throw "Duplicate repetition $repeatNumber found for condition: $key"
    }

    [void]$script:RunGroups[$key].Add($run)
}

# Create every configured group, including groups without completed runs.
foreach ($mode in $script:Modes) {

    foreach ($scenario in $script:Scenarios) {

        foreach ($vu in $script:VusLevels) {

            $key = "$mode|$scenario|$vu"

            if ($script:RunGroups.ContainsKey($key)) {
                $script:RunGroups[$key] = @(
                    $script:RunGroups[$key].ToArray() |
                        Sort-Object { [int]$_.Repeat }
                )
            }
            else {
                $script:RunGroups[$key] = @()
            }
        }
    }
}

$baselineCount = @(
    $runs | Where-Object { $_.Mode -eq 'Baseline' }
).Count

$istioCount = @(
    $runs | Where-Object { $_.Mode -eq 'Istio' }
).Count

Write-Host "Baseline runs: $baselineCount" -ForegroundColor Green
Write-Host "Istio runs:    $istioCount" -ForegroundColor Green
Write-Host "Scenarios:     $($script:Scenarios -join ', ')"
Write-Host "VU levels:     $($script:VusLevels -join ', ')"
Write-Host "Repetitions:   $($script:RepeatNumbers -join ', ')"

# =============================================================================
# METRIC DEFINITIONS
# =============================================================================

$metricDefinitions = @(
    [PSCustomObject]@{
        SectionTitle = '1. P95 LATENCY'
        Field        = 'k6_http_req_p95_ms_stable'
        Suffix       = $null
        Unit         = 'ms'
        UsesServices = $false
        Description  = 'The k6 P95 latency measured during the stable interval of each configured repetition. Baseline and Istio repetitions can be assessed separately.'
    }

    [PSCustomObject]@{
        SectionTitle = '2. THROUGHPUT (RPS)'
        Field        = 'k6_throughput_rps_stable'
        Suffix       = $null
        Unit         = 'req/s'
        UsesServices = $false
        Description  = 'The k6 requests-per-second value measured during the stable interval of each configured repetition.'
    }

    [PSCustomObject]@{
        SectionTitle = '3. APPLICATION CONTAINER CPU'
        Field        = $null
        Suffix       = 'app_cpu_mcpu_analysis_avg'
        Unit         = 'mCPU'
        UsesServices = $true
        Description  = 'Application container CPU usage only. Aggregate pod CPU and estimated Istio proxy usage are excluded from this analysis.'
    }

    [PSCustomObject]@{
        SectionTitle = '4. APPLICATION CONTAINER MEMORY'
        Field        = $null
        Suffix       = 'app_memory_mib_analysis_avg'
        Unit         = 'MiB'
        UsesServices = $true
        Description  = 'Application container memory usage only. Aggregate pod memory and estimated Istio proxy usage are excluded from this analysis.'
    }
)

# =============================================================================
# BUILD MODE METRIC DATA
# =============================================================================

function Get-ModeMetricData {
    param(
        [object[]]$Group,

        [string]$Field
    )

    $valuesByRepeat = [object[]]::new($script:RepeatNumbers.Count)
    $idsByRepeat = [string[]]::new($script:RepeatNumbers.Count)

    $valuesForStats = [System.Collections.Generic.List[double]]::new()
    $idsForAssessment = [System.Collections.Generic.List[string]]::new()
    $repeatsForAssessment = [System.Collections.Generic.List[int]]::new()

    for ($index = 0; $index -lt $script:RepeatNumbers.Count; $index++) {
        $repeatNumber = [int]$script:RepeatNumbers[$index]

        $matchingRuns = @(
            $Group |
                Where-Object { [int]$_.Repeat -eq $repeatNumber }
        )

        if ($matchingRuns.Count -eq 0) {
            continue
        }

        $run = $matchingRuns[0]

        if (
            $null -eq $run.$Field -or
            [string]::IsNullOrWhiteSpace([string]$run.$Field)
        ) {
            continue
        }

        $value = ConvertTo-Number -Value $run.$Field -Field $Field

        $valuesByRepeat[$index] = $value
        $idsByRepeat[$index] = [string]$run.TestId

        $valuesForStats.Add($value)
        $idsForAssessment.Add([string]$run.TestId)
        $repeatsForAssessment.Add($repeatNumber)
    }

    $stats = $null

    $assessment = [PSCustomObject]@{
        Category         = 'NotEvaluable'
        Status           = 'NO DATA'
        CandidateIndex   = $null
        CandidateRepeat  = $null
        MaxDeviationPct  = $null
        PeerAgreementPct = $null
        SpreadPct        = $null
        CVPct            = $null
    }

    if ($valuesForStats.Count -gt 0) {
        $statsValues = [double[]]$valuesForStats.ToArray()

        $stats = Get-Stats -Values $statsValues

        $assessment = Get-RepeatAssessment `
            -Values $statsValues `
            -TestIds ([string[]]$idsForAssessment.ToArray()) `
            -RepeatNumbers ([int[]]$repeatsForAssessment.ToArray())
    }

    return [PSCustomObject]@{
        ValuesByRepeat = $valuesByRepeat
        IdsByRepeat    = $idsByRepeat
        Stats          = $stats
        Assessment     = $assessment
    }
}

# =============================================================================
# BUILD ALL DISPLAY ROWS
# =============================================================================

$metricRows = @{}

foreach ($definition in $metricDefinitions) {

    $displayRows = New-Object 'System.Collections.Generic.List[object]'

    foreach ($scenario in $script:Scenarios) {

        foreach ($vu in $script:VusLevels) {

            if ($definition.UsesServices) {
                $services = @($script:ServicesByScenario[$scenario])
            }
            else {
                $services = @('')
            }

            foreach ($service in $services) {

                if ($definition.UsesServices) {
                    $field = "${service}_$($definition.Suffix)"
                    $serviceLabel = $script:ServiceLabels[$service]
                }
                else {
                    $field = $definition.Field
                    $serviceLabel = ''
                }

                $baselineData = Get-ModeMetricData `
                    -Group @($script:RunGroups["Baseline|$scenario|$vu"]) `
                    -Field $field

                $istioData = Get-ModeMetricData `
                    -Group @($script:RunGroups["Istio|$scenario|$vu"]) `
                    -Field $field

                $displayRows.Add(
                    [PSCustomObject]@{
                        Scenario               = $scenario
                        VUs                    = $vu
                        Service                = $serviceLabel

                        BaselineValuesByRepeat = $baselineData.ValuesByRepeat
                        BaselineIdsByRepeat    = $baselineData.IdsByRepeat
                        BaselineStats          = $baselineData.Stats
                        BaselineAssessment     = $baselineData.Assessment

                        IstioValuesByRepeat    = $istioData.ValuesByRepeat
                        IstioIdsByRepeat       = $istioData.IdsByRepeat
                        IstioStats             = $istioData.Stats
                        IstioAssessment        = $istioData.Assessment
                    }
                )
            }
        }
    }

    $metricRows[$definition.SectionTitle] = $displayRows.ToArray()
}

# =============================================================================
# CREATE OUTPUT DIRECTORY
# =============================================================================

if (-not (Test-Path -LiteralPath $outputDir -PathType Container)) {
    New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
}

# =============================================================================
# EXCEL WORKBOOK GENERATION
# =============================================================================

$excel = $null
$workbook = $null
$sheet = $null
$temporaryOutputPath = $null

try {

    Write-Host "`n=== CREATING EXCEL WORKBOOK ===" -ForegroundColor Cyan

    try {
        $excel = New-Object -ComObject Excel.Application
    }
    catch {
        throw 'Could not start Microsoft Excel. The desktop Excel application must be installed.'
    }

    $excel.Visible = $false
    $excel.DisplayAlerts = $false
    $excel.ScreenUpdating = $false
    $excel.EnableEvents = $false

    # Do not change Application.Calculation.
    # All statistics are calculated in PowerShell; no Excel formulas are used.

    $workbook = $excel.Workbooks.Add()

    # Keep exactly one worksheet.
    while ($workbook.Worksheets.Count -gt 1) {
        $workbook.Worksheets.Item(
            $workbook.Worksheets.Count
        ).Delete()
    }

    $sheet = $workbook.Worksheets.Item(1)
    $sheet.Name = 'Repeatability'

    $repeatCount = $script:RepeatNumbers.Count

    # Dynamic column positions.
    $baselineStartColumn = 4
    $baselineStatsStartColumn = $baselineStartColumn + $repeatCount
    $baselineAssessmentColumn = $baselineStatsStartColumn + 7

    $istioStartColumn = $baselineAssessmentColumn + 1
    $istioStatsStartColumn = $istioStartColumn + $repeatCount
    $istioAssessmentColumn = $istioStatsStartColumn + 7

    $deltaColumn = $istioAssessmentColumn + 1
    $changeColumn = $deltaColumn + 1

    $columnCount = $changeColumn

    $headers = @(
        'Scenario',
        'VU',
        'Service'
    )

    foreach ($repeat in $script:RepeatNumbers) {
        $headers += "Repetition $repeat"
    }

    $headers += @(
        'Mean',
        'Median',
        'Minimum',
        'Maximum',
        'Range',
        'Sample standard deviation',
        'CV %',
        'Assessment'
    )

    foreach ($repeat in $script:RepeatNumbers) {
        $headers += "Repetition $repeat"
    }

    $headers += @(
        'Mean',
        'Median',
        'Minimum',
        'Maximum',
        'Range',
        'Sample standard deviation',
        'CV %',
        'Assessment',
        'Istio − Baseline mean',
        'Change %'
    )

    # Main colors.
    $darkBlue = Get-ExcelColor 47 84 150
    $baselineBlue = Get-ExcelColor 47 84 150
    $istioTeal = Get-ExcelColor 0 112 128
    $comparisonPurple = Get-ExcelColor 112 88 138

    $headerFill = Get-ExcelColor 217 225 242
    $headerFont = Get-ExcelColor 31 41 55

    $greenFill = Get-ExcelColor 226 239 218
    $greenFont = Get-ExcelColor 0 97 0

    $yellowFill = Get-ExcelColor 255 242 204
    $yellowFont = Get-ExcelColor 127 96 0

    $amberFill = Get-ExcelColor 252 228 214
    $amberFont = Get-ExcelColor 156 87 0

    $redFill = Get-ExcelColor 248 203 203
    $redFont = Get-ExcelColor 156 0 6

    $borderColor = Get-ExcelColor 214 222 232
    $bandFill = Get-ExcelColor 245 248 252

    # Column widths are shared by all four tables.
    $columnWidths = @{
        1 = 15
        2 = 6
        3 = 20
    }

    for ($index = 0; $index -lt $repeatCount; $index++) {
        $columnWidths[($baselineStartColumn + $index)] = 11
        $columnWidths[($istioStartColumn + $index)] = 11
    }

    $statsWidths = @(11, 11, 11, 11, 11, 12, 9, 38)

    for ($index = 0; $index -lt $statsWidths.Count; $index++) {
        $columnWidths[($baselineStatsStartColumn + $index)] = $statsWidths[$index]
        $columnWidths[($istioStatsStartColumn + $index)] = $statsWidths[$index]
    }

    $columnWidths[$deltaColumn] = 17
    $columnWidths[$changeColumn] = 12

    for ($column = 1; $column -le $columnCount; $column++) {
        $sheet.Columns.Item($column).ColumnWidth = [double]$columnWidths[$column]
    }

    # Start the first table at row 1. Each following table is placed below
    # the previous table with one blank row between sections.
    $nextSectionRow = 1

    $totalPotentialOutliers = 0
    $totalRows = 0

    for (
        $sectionIndex = 0;
        $sectionIndex -lt $metricDefinitions.Count;
        $sectionIndex++
    ) {

        $definition = $metricDefinitions[$sectionIndex]
        $displayRows = @($metricRows[$definition.SectionTitle])
        $rowCount = $displayRows.Count

        $titleRow = $nextSectionRow
        $descriptionRow = $titleRow + 1
        $methodRow = $titleRow + 2
        $legendRow = $titleRow + 3
        $groupHeaderRow = $titleRow + 4
        $columnHeaderRow = $titleRow + 5

        $dataStartRow = $columnHeaderRow + 1
        $dataEndRow = $dataStartRow + $rowCount - 1

        # ---------------------------------------------------------------------
        # Section title and descriptions
        # ---------------------------------------------------------------------

        Set-MergedRow `
            -Sheet $sheet `
            -Row $titleRow `
            -ColumnCount $columnCount `
            -Text $definition.SectionTitle `
            -Kind 'Title'

        $descriptionText = (
            "Unit: $($definition.Unit). " +
            $definition.Description
        )

        Set-MergedRow `
            -Sheet $sheet `
            -Row $descriptionRow `
            -ColumnCount $columnCount `
            -Text $descriptionText `
            -Kind 'Description'

        $methodText = (
            'CV-based assessment: green ≤ 5%; yellow > 5–10%; ' +
            'orange > 10–20%; red > 20%. ' +
            'CV = sample standard deviation / |mean| × 100. ' +
            'Relative range = (maximum − minimum) / |median| × 100. ' +
            'Potential outlier: at least 10% deviation from the median while the remaining repetitions agree within 5%. ' +
            'Outlier detection requires at least three available repetitions.'
        )

        Set-MergedRow `
            -Sheet $sheet `
            -Row $methodRow `
            -ColumnCount $columnCount `
            -Text $methodText `
            -Kind 'Method'

        $legendText = (
            'Run IDs are available in the comments on individual repetition value cells. ' +
            'CPU and memory data refer to application containers only. ' +
            'The Istio–Baseline difference is calculated from the available repetitions. ' +
            'Missing repetitions are left blank. ' +
            'Color coding indicates practical variability; it is not a statistical significance test.'
        )

        Set-MergedRow `
            -Sheet $sheet `
            -Row $legendRow `
            -ColumnCount $columnCount `
            -Text $legendText `
            -Kind 'Legend'

        # ---------------------------------------------------------------------
        # Group headers
        # ---------------------------------------------------------------------

        $groupA = $sheet.Range(
            $sheet.Cells($groupHeaderRow, 1),
            $sheet.Cells($groupHeaderRow, 3)
        )

        $null = $groupA.Merge()
        $sheet.Cells($groupHeaderRow, 1).Value2 = 'TEST CONDITION'

        $groupB = $sheet.Range(
            $sheet.Cells($groupHeaderRow, $baselineStartColumn),
            $sheet.Cells($groupHeaderRow, ($istioStartColumn - 1))
        )

        $null = $groupB.Merge()
        $sheet.Cells($groupHeaderRow, $baselineStartColumn).Value2 = (
            "BASELINE – $repeatCount CONFIGURED REPETITIONS"
        )

        $groupI = $sheet.Range(
            $sheet.Cells($groupHeaderRow, $istioStartColumn),
            $sheet.Cells($groupHeaderRow, ($deltaColumn - 1))
        )

        $null = $groupI.Merge()
        $sheet.Cells($groupHeaderRow, $istioStartColumn).Value2 = (
            "ISTIO – $repeatCount CONFIGURED REPETITIONS"
        )

        $groupD = $sheet.Range(
            $sheet.Cells($groupHeaderRow, $deltaColumn),
            $sheet.Cells($groupHeaderRow, $changeColumn)
        )

        $null = $groupD.Merge()
        $sheet.Cells($groupHeaderRow, $deltaColumn).Value2 = 'DIFFERENCE BETWEEN ENVIRONMENTS'

        foreach ($groupRange in @(
                $groupA,
                $groupB,
                $groupI,
                $groupD
            )) {
            $groupRange.Font.Name = 'Calibri'
            $groupRange.Font.Bold = $true
            $groupRange.Font.Size = 10
            $groupRange.Font.Color = Get-ExcelColor 255 255 255
            $groupRange.HorizontalAlignment = -4108
            $groupRange.VerticalAlignment = -4108
            $groupRange.RowHeight = 23
        }

        $groupA.Interior.Color = Get-ExcelColor 89 89 89
        $groupB.Interior.Color = $baselineBlue
        $groupI.Interior.Color = $istioTeal
        $groupD.Interior.Color = $comparisonPurple

        # ---------------------------------------------------------------------
        # Column headers
        # ---------------------------------------------------------------------

        for ($column = 1; $column -le $columnCount; $column++) {
            $sheet.Cells($columnHeaderRow, $column).Value2 = $headers[$column - 1]
        }

        $headerRange = $sheet.Range(
            $sheet.Cells($columnHeaderRow, 1),
            $sheet.Cells($columnHeaderRow, $columnCount)
        )

        $headerRange.Interior.Color = $headerFill
        $headerRange.Font.Color = $headerFont
        $headerRange.Font.Bold = $true
        $headerRange.Font.Name = 'Calibri'
        $headerRange.Font.Size = 9
        $headerRange.HorizontalAlignment = -4108
        $headerRange.VerticalAlignment = -4108
        $headerRange.WrapText = $true
        $headerRange.RowHeight = 38

        # ---------------------------------------------------------------------
        # Build the two-dimensional data matrix
        # ---------------------------------------------------------------------

        $matrix = [Array]::CreateInstance(
            [object],
            $rowCount,
            $columnCount
        )

        for ($rowIndex = 0; $rowIndex -lt $rowCount; $rowIndex++) {

            $item = $displayRows[$rowIndex]

            # Condition columns.
            $matrix.SetValue(
                [string]$item.Scenario,
                $rowIndex,
                0
            )

            $matrix.SetValue(
                [int]$item.VUs,
                $rowIndex,
                1
            )

            $matrix.SetValue(
                [string]$item.Service,
                $rowIndex,
                2
            )

            # Repetition values and statistics (blank when missing).
            $modeSpecs = @(
                [PSCustomObject]@{
                    Values           = $item.BaselineValuesByRepeat
                    Stats            = $item.BaselineStats
                    Assessment       = $item.BaselineAssessment
                    StartColumn      = $baselineStartColumn
                    StatsStartColumn = $baselineStatsStartColumn
                    StatusColumn     = $baselineAssessmentColumn
                }

                [PSCustomObject]@{
                    Values           = $item.IstioValuesByRepeat
                    Stats            = $item.IstioStats
                    Assessment       = $item.IstioAssessment
                    StartColumn      = $istioStartColumn
                    StatsStartColumn = $istioStatsStartColumn
                    StatusColumn     = $istioAssessmentColumn
                }
            )

            foreach ($spec in $modeSpecs) {

                for ($repeatIndex = 0; $repeatIndex -lt $repeatCount; $repeatIndex++) {
                    $value = $spec.Values[$repeatIndex]

                    if ($null -ne $value) {
                        $matrix.SetValue(
                            [double]$value,
                            $rowIndex,
                            ($spec.StartColumn - 1 + $repeatIndex)
                        )
                    }
                }

                if ($null -ne $spec.Stats) {
                    $statValues = @(
                        $spec.Stats.Mean,
                        $spec.Stats.Median,
                        $spec.Stats.Min,
                        $spec.Stats.Max,
                        $spec.Stats.Range,
                        $spec.Stats.StdDev,
                        $spec.Stats.CVPct
                    )

                    for ($statIndex = 0; $statIndex -lt $statValues.Count; $statIndex++) {
                        if ($null -ne $statValues[$statIndex]) {
                            $matrix.SetValue(
                                [double]$statValues[$statIndex],
                                $rowIndex,
                                ($spec.StatsStartColumn - 1 + $statIndex)
                            )
                        }
                    }
                }

                $matrix.SetValue(
                    [string]$spec.Assessment.Status,
                    $rowIndex,
                    ($spec.StatusColumn - 1)
                )
            }

            # The environment comparison requires data on both sides.
            if (
                $null -ne $item.BaselineStats -and
                $null -ne $item.IstioStats
            ) {
                $delta = (
                    $item.IstioStats.Mean -
                    $item.BaselineStats.Mean
                )

                $matrix.SetValue(
                    [double]$delta,
                    $rowIndex,
                    ($deltaColumn - 1)
                )

                if ([math]::Abs($item.BaselineStats.Mean) -gt 0) {
                    $changePct = (
                        $delta /
                        [math]::Abs($item.BaselineStats.Mean)
                    ) * 100.0

                    $matrix.SetValue(
                        [double]$changePct,
                        $rowIndex,
                        ($changeColumn - 1)
                    )
                }
            }
        }

        # Bulk assignment to Excel. This avoids cell-by-cell COM conversions.
        $dataRange = $sheet.Range(
            $sheet.Cells($dataStartRow, 1),
            $sheet.Cells($dataEndRow, $columnCount)
        )

        $dataRange.Value = $matrix

        $dataRange.Font.Name = 'Calibri'
        $dataRange.Font.Size = 9
        $dataRange.VerticalAlignment = -4108
        $dataRange.RowHeight = 30

        # ---------------------------------------------------------------------
        # Number formats
        # ---------------------------------------------------------------------

        $metricNumberFormat = '0,00'
        $percentageNumberFormat = '0,0"%"'

        $sheet.Range(
            $sheet.Cells($dataStartRow, $baselineStartColumn),
            $sheet.Cells($dataEndRow, ($baselineStatsStartColumn + 5))
        ).NumberFormatLocal = $metricNumberFormat

        $sheet.Range(
            $sheet.Cells($dataStartRow, $istioStartColumn),
            $sheet.Cells($dataEndRow, ($istioStatsStartColumn + 5))
        ).NumberFormatLocal = $metricNumberFormat

        # CV columns.
        $sheet.Range(
            $sheet.Cells($dataStartRow, ($baselineStatsStartColumn + 6)),
            $sheet.Cells($dataEndRow, ($baselineStatsStartColumn + 6))
        ).NumberFormatLocal = $percentageNumberFormat

        $sheet.Range(
            $sheet.Cells($dataStartRow, ($istioStatsStartColumn + 6)),
            $sheet.Cells($dataEndRow, ($istioStatsStartColumn + 6))
        ).NumberFormatLocal = $percentageNumberFormat

        # Environment difference columns.
        $sheet.Range(
            $sheet.Cells($dataStartRow, $deltaColumn),
            $sheet.Cells($dataEndRow, $deltaColumn)
        ).NumberFormatLocal = $metricNumberFormat

        $sheet.Range(
            $sheet.Cells($dataStartRow, $changeColumn),
            $sheet.Cells($dataEndRow, $changeColumn)
        ).NumberFormatLocal = '+0,0"%";-0,0"%";0,0"%"'

        # VU count.
        $sheet.Range(
            $sheet.Cells($dataStartRow, 2),
            $sheet.Cells($dataEndRow, 2)
        ).NumberFormatLocal = '0'

        # ---------------------------------------------------------------------
        # Row banding and repeatability colors
        # ---------------------------------------------------------------------

        for ($rowIndex = 0; $rowIndex -lt $rowCount; $rowIndex++) {

            $excelRow = $dataStartRow + $rowIndex
            $item = $displayRows[$rowIndex]

            # Alternating row background for non-repeat columns.
            if (($rowIndex % 2) -eq 1) {

                $sheet.Range(
                    $sheet.Cells($excelRow, 1),
                    $sheet.Cells($excelRow, 3)
                ).Interior.Color = $bandFill

                $sheet.Range(
                    $sheet.Cells($excelRow, $baselineStatsStartColumn),
                    $sheet.Cells($excelRow, $baselineAssessmentColumn)
                ).Interior.Color = $bandFill

                $sheet.Range(
                    $sheet.Cells($excelRow, $istioStatsStartColumn),
                    $sheet.Cells($excelRow, $changeColumn)
                ).Interior.Color = $bandFill
            }

            $assessmentSpecs = @(
                [PSCustomObject]@{
                    Assessment   = $item.BaselineAssessment
                    StartColumn  = $baselineStartColumn
                    StatusColumn = $baselineAssessmentColumn
                    Values       = $item.BaselineValuesByRepeat
                    Ids          = $item.BaselineIdsByRepeat
                }

                [PSCustomObject]@{
                    Assessment   = $item.IstioAssessment
                    StartColumn  = $istioStartColumn
                    StatusColumn = $istioAssessmentColumn
                    Values       = $item.IstioValuesByRepeat
                    Ids          = $item.IstioIdsByRepeat
                }
            )

            foreach ($assessmentInfo in $assessmentSpecs) {

                $assessment = $assessmentInfo.Assessment

                for ($repeatIndex = 0; $repeatIndex -lt $repeatCount; $repeatIndex++) {

                    $repeatNumber = [int]$script:RepeatNumbers[$repeatIndex]

                    $cell = $sheet.Cells(
                        $excelRow,
                        ($assessmentInfo.StartColumn + $repeatIndex)
                    )

                    if ($null -eq $assessmentInfo.Values[$repeatIndex]) {
                        $cell.Interior.Color = Get-ExcelColor 242 242 242
                        $cell.Font.Color = Get-ExcelColor 128 128 128
                        continue
                    }

                    $cell.Font.Bold = $true

                    $isCandidateOutlier = (
                        $assessment.Category -eq 'Outlier' -and
                        $null -ne $assessment.CandidateRepeat -and
                        $repeatNumber -eq [int]$assessment.CandidateRepeat
                    )

                    if ($assessment.Category -eq 'Outlier' -and -not $isCandidateOutlier) {
                        # The agreeing peer repetitions remain green.
                        Set-AssessmentColor -Cell $cell -Category 'Stable'
                    }
                    else {
                        Set-AssessmentColor `
                            -Cell $cell `
                            -Category $assessment.Category `
                            -IsCandidateOutlier $isCandidateOutlier
                    }

                    if (-not [string]::IsNullOrWhiteSpace([string]$assessmentInfo.Ids[$repeatIndex])) {
                        Add-RunIdNote `
                            -Cell $cell `
                            -TestId $assessmentInfo.Ids[$repeatIndex] `
                            -Repeat $repeatNumber
                    }
                }

                # Color the assessment cell.
                $statusCell = $sheet.Cells(
                    $excelRow,
                    $assessmentInfo.StatusColumn
                )

                $statusCell.WrapText = $true
                $statusCell.Font.Bold = $true
                $statusCell.Font.Size = 8

                Set-AssessmentColor `
                    -Cell $statusCell `
                    -Category $assessment.Category `
                    -IsCandidateOutlier ($assessment.Category -eq 'Outlier')
            }

            if (
                $item.BaselineAssessment.Category -eq 'Outlier' -or
                $item.IstioAssessment.Category -eq 'Outlier'
            ) {
                $totalPotentialOutliers++
            }
        }

        # ---------------------------------------------------------------------
        # Borders and alignment
        # ---------------------------------------------------------------------

        $tableRange = $sheet.Range(
            $sheet.Cells($groupHeaderRow, 1),
            $sheet.Cells($dataEndRow, $columnCount)
        )

        $tableRange.Borders.LineStyle = 1
        $tableRange.Borders.Color = $borderColor
        $tableRange.Borders.Weight = 2

        $sheet.Range(
            $sheet.Cells($dataStartRow, 1),
            $sheet.Cells($dataEndRow, 1)
        ).HorizontalAlignment = -4131

        $sheet.Range(
            $sheet.Cells($dataStartRow, 3),
            $sheet.Cells($dataEndRow, 3)
        ).HorizontalAlignment = -4131

        $sheet.Range(
            $sheet.Cells($dataStartRow, 2),
            $sheet.Cells($dataEndRow, $columnCount)
        ).HorizontalAlignment = -4108

        # Assessment columns need left alignment for readability.
        $sheet.Range(
            $sheet.Cells($dataStartRow, $baselineAssessmentColumn),
            $sheet.Cells($dataEndRow, $baselineAssessmentColumn)
        ).HorizontalAlignment = -4131

        $sheet.Range(
            $sheet.Cells($dataStartRow, $istioAssessmentColumn),
            $sheet.Cells($dataEndRow, $istioAssessmentColumn)
        ).HorizontalAlignment = -4131

        # Count the rows.
        $totalRows += $rowCount

        Write-Host (
            "{0}: created {1} rows." -f
            $definition.SectionTitle,
            $rowCount
        ) -ForegroundColor Green

        # The next section starts after one blank row.
        $nextSectionRow = $dataEndRow + 2
    }

    # -------------------------------------------------------------------------
    # Final worksheet settings
    # -------------------------------------------------------------------------

    $sheet.Cells.Font.Name = 'Calibri'
    $sheet.Activate() | Out-Null

    # No AutoFilter is applied to any table.
    # No PageSetup FitToPages settings are used, avoiding Excel COM issues.

    # -------------------------------------------------------------------------
    # Save workbook
    # -------------------------------------------------------------------------

    $temporaryOutputPath = Join-Path $outputDir ('.workbook-' + [guid]::NewGuid().ToString('N') + '.xlsx')
    $workbook.SaveAs($temporaryOutputPath, 51)
    $workbook.Close($false)
    Publish-GeneratedFile -TemporaryPath $temporaryOutputPath -DestinationPath $outputPath

    Write-Host "`n=== DONE ===" -ForegroundColor Green
    Write-Host "Experiment: $ExperimentName"
    Write-Host "Runs processed: $($runs.Count)"
    Write-Host 'Worksheets: 1 (Repeatability)'
    Write-Host 'Tables: 4 (P95, RPS, application CPU, application memory)'
    Write-Host "Configured repetitions: $($script:RepeatNumbers -join ', ')"
    Write-Host "Total data rows: $totalRows"
    Write-Host "Potential outlier alerts: $totalPotentialOutliers"
    Write-Host "Excel file: $outputPath" -ForegroundColor Green
}
finally {

    # Close workbook and Excel.
    if ($null -ne $workbook) {
        try {
            $workbook.Close($false) | Out-Null
        }
        catch {
        }
    }

    if ($null -ne $excel) {
        try {
            $excel.DisplayAlerts = $false
            $excel.Quit() | Out-Null
        }
        catch {
        }
    }

    # Release COM references.
    if ($null -ne $sheet) {
        try {
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($sheet)
        }
        catch {
        }
    }

    if ($null -ne $workbook) {
        try {
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($workbook)
        }
        catch {
        }
    }

    if ($null -ne $excel) {
        try {
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($excel)
        }
        catch {
        }
    }

    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    if ($null -ne $temporaryOutputPath -and (Test-Path -LiteralPath $temporaryOutputPath -PathType Leaf)) {
        Remove-Item -LiteralPath $temporaryOutputPath -Force -ErrorAction Stop
    }
}
