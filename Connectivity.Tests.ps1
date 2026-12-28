#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.2.0' }

param(
    [string]$TargetsFile = (Join-Path $PSScriptRoot 'targets.json'),
    [string[]]$Tag,
    # Results that Run.ps1 has already collected. The checks are run here when this is omitted.
    [object[]]$Results
)

# The checks run during discovery, in parallel, because Pester runs tests one at a time.
BeforeDiscovery {
    if (-not $Results) {
        Import-Module (Join-Path $PSScriptRoot 'InfrastructureValidation.psm1')
        $Results = Invoke-ConnectivityCheck -Check (Import-ConnectivityTarget -Path $TargetsFile -Tag $Tag)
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
