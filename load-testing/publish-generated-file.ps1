function Publish-GeneratedFile {
    param(
        [Parameter(Mandatory)][string]$TemporaryPath,
        [Parameter(Mandatory)][string]$DestinationPath
    )

    if (-not (Test-Path -LiteralPath $TemporaryPath -PathType Leaf)) {
        throw "Generated file was not created: $TemporaryPath"
    }

    if (Test-Path -LiteralPath $DestinationPath -PathType Leaf) {
        [System.IO.File]::Replace(
            $TemporaryPath,
            $DestinationPath,
            [System.Management.Automation.Language.NullString]::Value
        )
    }
    else {
        [System.IO.File]::Move($TemporaryPath, $DestinationPath)
    }
}

function Publish-GeneratedFiles {
    param(
        [Parameter(Mandatory)][string]$StageDir,
        [Parameter(Mandatory)][string]$OutputDir,
        [Parameter(Mandatory)][string[]]$Names,
        [Parameter(Mandatory)][ref]$PreserveStage
    )

    $Published = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($Name in $Names) {
            $Destination = Join-Path $OutputDir $Name
            $Backup = Join-Path $StageDir ("backup-" + $Name)
            $Existed = Test-Path -LiteralPath $Destination -PathType Leaf
            if ($Existed) {
                [IO.File]::Copy($Destination, $Backup)
            }
            Publish-GeneratedFile -TemporaryPath (Join-Path $StageDir $Name) -DestinationPath $Destination
            $Published.Add([pscustomobject]@{ Destination = $Destination; Backup = $Backup; Existed = $Existed })
        }
    }
    catch {
        $PublicationError = $_
        try {
            for ($Index = $Published.Count - 1; $Index -ge 0; $Index--) {
                $Item = $Published[$Index]
                if ($Item.Existed) {
                    Publish-GeneratedFile -TemporaryPath $Item.Backup -DestinationPath $Item.Destination
                }
                else {
                    Remove-Item -LiteralPath $Item.Destination -Force -ErrorAction Stop
                }
            }
        }
        catch {
            $PreserveStage.Value = $true
            throw "CSV publication failed: $PublicationError. Rollback failed: $_. Backups retained in $StageDir"
        }
        throw $PublicationError
    }
}
