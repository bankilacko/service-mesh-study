[CmdletBinding()]
param(
    [switch]$Check
)

$ErrorActionPreference = 'Stop'

Import-Module PSScriptAnalyzer -ErrorAction Stop

$ProjectRoot = Split-Path -Parent $PSScriptRoot

$Files = @(
    Get-ChildItem -Path $ProjectRoot -Filter '*.ps1' -File -Recurse |
        Where-Object {
            $_.FullName -notmatch '[\\/](results|node_modules|\.git|\.venv|venv)[\\/]'
        }
)

$NeedsFormatting = $false

foreach ($File in $Files) {
    $Original = [System.IO.File]::ReadAllText($File.FullName)
    $Formatted = Invoke-Formatter -ScriptDefinition $Original

    if ($Original -cne $Formatted) {
        if ($Check) {
            Write-Host "Needs formatting: $($File.FullName)" -ForegroundColor Yellow
            $NeedsFormatting = $true
        }
        else {
            $Bytes = [System.IO.File]::ReadAllBytes($File.FullName)
            $HasBom = (
                $Bytes.Length -ge 3 -and
                $Bytes[0] -eq 0xEF -and
                $Bytes[1] -eq 0xBB -and
                $Bytes[2] -eq 0xBF
            )

            $Encoding = [System.Text.UTF8Encoding]::new($HasBom)

            [System.IO.File]::WriteAllText(
                $File.FullName,
                $Formatted,
                $Encoding
            )

            Write-Host "Formatted: $($File.FullName)" -ForegroundColor Green
        }
    }
}

if ($Check -and $NeedsFormatting) {
    exit 1
}

Write-Host "PowerShell formatting complete. Files checked: $($Files.Count)" -ForegroundColor Green