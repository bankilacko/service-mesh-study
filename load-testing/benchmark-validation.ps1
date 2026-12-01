function ConvertTo-ConfiguredIntegers {
    param([object[]]$Values, [string]$Name, [int]$Maximum)

    $Numbers = [System.Collections.Generic.List[int]]::new()
    foreach ($Value in $Values) {
        $Number = 0
        if (-not [int]::TryParse([string]$Value, [ref]$Number) -or
            $Number -lt 1 -or $Number -gt $Maximum) {
            throw "$Name must contain integers between 1 and $Maximum. Invalid value: $Value"
        }
        if ($Numbers.Contains($Number)) {
            throw "$Name contains a duplicate value: $Number"
        }
        $Numbers.Add($Number)
    }
    if ($Numbers.Count -eq 0) {
        throw "$Name must contain at least one value."
    }
    return $Numbers.ToArray()
}

function Get-ConfiguredScenarios {
    param([object[]]$Values)

    $Scenarios = @($Values | ForEach-Object { ([string]$_).Trim() })
    if ($Scenarios.Count -eq 0 -or
        @($Scenarios | Where-Object { $_ -notmatch '^[a-z0-9]+(-[a-z0-9]+)*$' }).Count -gt 0 -or
        @($Scenarios | Select-Object -Unique).Count -ne $Scenarios.Count) {
        throw 'Scenarios must be non-empty, unique and valid scenario names.'
    }
    return $Scenarios
}
