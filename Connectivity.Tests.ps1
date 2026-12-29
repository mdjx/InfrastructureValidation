#Requires -Version 5.1
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.2.0' }

param(
    [string]$TargetsFile = (Join-Path $PSScriptRoot 'targets.json'),
    [string[]]$Tag,
    # Results that Run.ps1 has already collected. The checks are run here when this is omitted.
    [object[]]$Results
)

# The checks run during discovery so that their results can be shown in the test names.
BeforeDiscovery {
    if (-not $Results) {
        Import-Module (Join-Path $PSScriptRoot 'InfrastructureValidation.psm1')
        $Results = Import-ConnectivityTarget -Path $TargetsFile -Tag $Tag | ForEach-Object { Test-ConnectivityTarget $_ }
    }

    $Groups = foreach ($Type in ($Results.Type | Select-Object -Unique)) {
        @{
            Type   = $Type
            Checks = @($Results | Where-Object Type -eq $Type | ForEach-Object {
                    @{ Label = $_.Label; Detail = $_.Detail; Success = $_.Success }
                })
        }
    }
}

Describe "<Type>" -ForEach $Groups {
    It "<Label> - <Detail>" -ForEach $Checks {
        $Success | Should -BeTrue -Because $Detail
    }
}
