#Requires -Version 5.1

<#
.SYNOPSIS
Tests the infrastructure defined in a targets file, once or repeatedly.
.DESCRIPTION
Runs once and shows the full Pester results by default. Use -Loop to keep testing, -ChangesOnly to see only what goes down or comes
back, and -SaveBaseline / -Baseline to compare against how things were before a change.

Without -Loop the exit code is 0 if everything passed, 1 if any check failed, and 2 if the checks could not be
run. With -Baseline, checks that were already failing in the baseline do not count as failures.
.PARAMETER TargetsFile
The targets file. Defaults to targets.json next to this script. Edits are picked up while running.
.PARAMETER Tag
Only run checks that have at least one of these tags.
.PARAMETER Loop
Keep testing until stopped with Ctrl+C.
.PARAMETER IntervalSeconds
How long to wait between cycles when using -Loop.
.PARAMETER ChangesOnly
Only show checks whose state has changed since the previous cycle.
.PARAMETER Baseline
A file made with -SaveBaseline. Only differences from it are shown.
.PARAMETER SaveBaseline
Run one cycle, save the results to this new file, and exit.
.PARAMETER LogPath
Append every result to this .csv or .jsonl (one JSON object per line) file.
.EXAMPLE
.\Run.ps1 -SaveBaseline before.json
.\Run.ps1 -Baseline before.json -Loop -ChangesOnly -LogPath upgrade.csv
#>
[CmdletBinding(DefaultParameterSetName = 'Watch')]
param(
    [string]$TargetsFile,
    [string[]]$Tag,
    [ValidatePattern('\.(csv|jsonl)$')][string]$LogPath,

    [Parameter(ParameterSetName = 'Watch')][switch]$Loop,
    [Parameter(ParameterSetName = 'Watch')][ValidateRange(1, 86400)][int]$IntervalSeconds = 10,
    [Parameter(ParameterSetName = 'Watch')][switch]$ChangesOnly,
    [Parameter(ParameterSetName = 'Watch')][string]$Baseline,

    [Parameter(ParameterSetName = 'SaveBaseline', Mandatory)][string]$SaveBaseline
)

$ErrorActionPreference = 'Stop'
# Set here because Windows PowerShell doesn't always have $PSScriptRoot in parameter defaults.
if (-not $TargetsFile) { $TargetsFile = Join-Path $PSScriptRoot 'targets.json' }

function Write-CheckState {
    param($Result, [string]$Note)
    # "Down" would be misleading for a certificate, or for something that is meant to be unreachable.
    $Words = if ($Result.Type -ne 'TLS' -and $Result.ShouldBeReachable) { 'UP', 'DOWN' } else { 'OK', 'FAIL' }
    $Text = '{0:HH:mm:ss}  {1,-4}  {2,-4}  {3} - {4}{5}' -f $Result.Timestamp, $Words[[int](-not $Result.Success)],
        $Result.Type, $Result.Label, $Result.Detail, $Note
    Write-Host $Text -ForegroundColor $(if ($Result.Success) { 'Green' } else { 'Red' })
}

function Format-Duration {
    param([timespan]$Duration)
    if ($Duration.TotalMinutes -lt 2) { return '{0:n0}s' -f $Duration.TotalSeconds }
    if ($Duration.TotalHours -lt 1) { return '{0}m {1}s' -f $Duration.Minutes, $Duration.Seconds }
    '{0}h {1}m' -f [math]::Floor($Duration.TotalHours), $Duration.Minutes
}

try {
    Import-Module (Join-Path $PSScriptRoot 'InfrastructureValidation.psm1') -Force
    if (-not ($ChangesOnly -or $Baseline -or $SaveBaseline)) {
        # Not a "#Requires -Modules" line, because that makes "pwsh -File" always return exit code 0.
        Import-Module Pester -MinimumVersion 5.2.0
    }

    if ($SaveBaseline -and (Test-Path -LiteralPath $SaveBaseline)) {
        throw "'$SaveBaseline' already exists. Choose another name, or delete it first."
    }

    # Baseline state by check ID: $true if the check passed.
    $Before = @{}
    if ($Baseline) {
        foreach ($Item in (Get-Content -LiteralPath $Baseline -Raw -Encoding UTF8 | ConvertFrom-Json)) {
            if (-not $Item.Id -or $Item.Success -isnot [bool]) { throw "'$Baseline' is not a baseline file." }
            $Before[$Item.Id] = $Item.Success
        }
        if ($Before.Count -eq 0) { throw "'$Baseline' is not a baseline file." }
    }

    $LoadedVersion = (Get-Item -LiteralPath $TargetsFile).LastWriteTimeUtc
    $Checks = @(Import-ConnectivityTarget -Path $TargetsFile -Tag $Tag)

    if ($Baseline -and -not $Tag) {
        $Unmatched = @($Before.Keys | Where-Object { $_ -notin $Checks.Id })
        if ($Unmatched) { Write-Warning "In the baseline but not in the targets file: $($Unmatched -join ', ')" }
    }

    $Previous = $Before.Clone()
    $FailingSince = @{}
    $Unlogged = [System.Collections.Generic.List[object]]::new()
    $FirstCycle = $true

    while ($true) {
        $Results = @($Checks | ForEach-Object { Test-ConnectivityTarget $_ })
        $Failed = @($Results | Where-Object { -not $_.Success })

        if ($LogPath) {
            $Results | Select-Object @{ n = 'Timestamp'; e = { $_.Timestamp.ToString('o') } }, Type, Label, Address,
                Success, LatencyMs, Detail, @{ n = 'Tags'; e = { $_.Tags -join ';' } } | ForEach-Object { $Unlogged.Add($_) }
            try {
                if ($LogPath -like '*.csv') { $Unlogged | Export-Csv -LiteralPath $LogPath -Append -NoTypeInformation -Encoding UTF8 }
                else { $Unlogged | ForEach-Object { $_ | ConvertTo-Json -Compress } | Add-Content -LiteralPath $LogPath -Encoding UTF8 }
                $Unlogged.Clear()
            }
            catch {
                # Most likely the log is open in Excel. Keep monitoring, and write these rows next time.
                if (-not $Loop) { throw }
                Write-Warning "Could not write to '$LogPath', will retry: $($_.Exception.Message)"
            }
        }

        if ($SaveBaseline) {
            ConvertTo-Json @($Results | Select-Object Id, Success, Detail) | Set-Content -LiteralPath $SaveBaseline -Encoding UTF8
            Write-Host "Saved $($Results.Count) results to '$SaveBaseline' ($($Failed.Count) failing)."
            $Failed | ForEach-Object { Write-CheckState $_ }
            exit 0
        }

        if ($ChangesOnly) {
            if ($FirstCycle) {
                Write-Host ('{0:HH:mm:ss}  Watching {1} checks, {2} failing.' -f (Get-Date), $Results.Count, $Failed.Count)
            }
            foreach ($Result in $Results) {
                # A check that hasn't been seen before is only worth mentioning if it fails.
                if ($Result.Success -ne ($Previous[$Result.Id] -ne $false)) {
                    $Since = $FailingSince[$Result.Id]
                    $Note = if ($Result.Success -and $Since) { " (failed for $(Format-Duration ($Result.Timestamp - $Since)))" }
                    Write-CheckState $Result $Note
                }
            }
        }
        elseif ($Baseline) {
            $Different = @($Results | Where-Object { $_.Success -ne ($Before[$_.Id] -ne $false) })
            $Known = @($Failed | Where-Object { $Before[$_.Id] -eq $false })
            Write-Host ('{0:HH:mm:ss}  {1} of {2} checks differ from the baseline. {3} still failing as before.' -f
                (Get-Date), $Different.Count, $Results.Count, $Known.Count)
            $Different | ForEach-Object { Write-CheckState $_ }
            Write-Host ''
        }
        else {
            Write-Host "$(Get-Date)`n"
            $Container = New-PesterContainer -Path (Join-Path $PSScriptRoot 'Connectivity.Tests.ps1') -Data @{ Results = $Results }
            Invoke-Pester -Container $Container -Output Detailed
            Write-Host "`n$('-' * 100)`n"
        }

        if (-not $Loop) {
            $NewFailures = @($Failed | Where-Object { $Before[$_.Id] -ne $false })
            exit [int]($NewFailures.Count -gt 0)
        }

        $Previous = @{}
        foreach ($Result in $Results) {
            $Previous[$Result.Id] = $Result.Success
            if ($Result.Success) { $FailingSince.Remove($Result.Id) }
            elseif (-not $FailingSince[$Result.Id]) { $FailingSince[$Result.Id] = $Result.Timestamp }
        }
        $FirstCycle = $false

        Start-Sleep -Seconds $IntervalSeconds

        try {
            $Version = (Get-Item -LiteralPath $TargetsFile).LastWriteTimeUtc
            if ($Version -ne $LoadedVersion) {
                $LoadedVersion = $Version
                $Checks = @(Import-ConnectivityTarget -Path $TargetsFile -Tag $Tag)
                Write-Host "Reloaded '$TargetsFile'."
            }
        }
        catch {
            Write-Warning "Keeping the previous targets. $($_.Exception.Message)"
        }
    }
}
catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
