#Requires -Version 5.1

Add-Type -AssemblyName System.Net.Http
# Windows PowerShell can default to outdated TLS versions, so let Windows choose instead.
[System.Net.ServicePointManager]::SecurityProtocol = 'SystemDefault'

# The first property of each type is its shorthand: a plain string in the targets file sets that property.
$CheckTypes = [ordered]@{
    Ping = @{ TimeoutMs = 1000; Properties = 'Target', 'ShouldBeReachable' }
    TCP  = @{ TimeoutMs = 500;  Properties = 'Target', 'Port', 'ShouldBeReachable' }
    HTTP = @{ TimeoutMs = 5000; Properties = 'Url', 'ExpectedStatus', 'SkipCertificateCheck' }
    TLS  = @{ TimeoutMs = 5000; Properties = 'Target', 'Port', 'MinDaysValid' }
}
$CommonProperties = 'Label', 'Tags', 'TimeoutMs'

function Get-FirstValue {
    # Returns the first argument that isn't null.
    foreach ($Value in $args) { if ($null -ne $Value) { return $Value } }
}

function Import-ConnectivityTarget {
    <#
    .SYNOPSIS
    Reads a targets file and returns one check object per thing to test.
    .DESCRIPTION
    Throws if the file is missing, invalid, or yields no checks, so that a broken configuration is never
    mistaken for a clean run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$Tag
    )

    try {
        $Config = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Could not read targets file '$Path': $($_.Exception.Message)"
    }

    foreach ($Key in $Config.PSObject.Properties.Name) {
        if ($Key -eq 'DNS') {
            Write-Warning "DNS checks are no longer supported. Ignoring the DNS section in '$Path'."
        }
        elseif ($Key -ne 'TimeoutMs' -and $Key -notin $CheckTypes.Keys) {
            throw "Unknown section '$Key' in '$Path'. Expected: $($CheckTypes.Keys -join ', '), TimeoutMs."
        }
    }

    $Checks = [ordered]@{}
    foreach ($Type in $CheckTypes.Keys) {
        $Allowed = $CheckTypes[$Type].Properties
        foreach ($Entry in $Config.$Type) {
            if ($Entry -is [string]) { $Entry = [pscustomobject]@{ $Allowed[0] = $Entry } }
            $Where = "$Type entry $($Entry | ConvertTo-Json -Compress)"

            $Unknown = $Entry.PSObject.Properties.Name | Where-Object { $_ -notin ($Allowed + $CommonProperties) }
            if ($Unknown) { throw "Unknown property '$($Unknown -join "', '")' in $Where." }
            if (-not $Entry.($Allowed[0])) { throw "Missing '$($Allowed[0])' in $Where." }
            foreach ($Flag in 'ShouldBeReachable', 'SkipCertificateCheck') {
                if ($null -ne $Entry.$Flag -and $Entry.$Flag -isnot [bool]) { throw "'$Flag' must be true or false in $Where." }
            }

            $TimeoutMs = Get-FirstValue $Entry.TimeoutMs $Config.TimeoutMs.$Type $CheckTypes[$Type].TimeoutMs
            if ($TimeoutMs -isnot [ValueType] -or $TimeoutMs -lt 1) { throw "'TimeoutMs' must be a positive number for $Where." }

            $Ports = @($null)
            if ($Type -in 'TCP', 'TLS') {
                $Ports = @(Get-FirstValue $Entry.Port $(if ($Type -eq 'TLS') { 443 }))
                if (-not $Ports) { throw "Missing 'Port' in $Where." }
                foreach ($Port in $Ports) {
                    if (($Port -as [int]) -notin 1..65535) { throw "'Port' must be between 1 and 65535 in $Where." }
                }
            }
            if ($Type -eq 'HTTP' -and ($Entry.Url -as [uri]).Scheme -notin 'http', 'https') {
                throw "'Url' must start with http:// or https:// in $Where."
            }

            foreach ($Port in $Ports) {
                $Suffix = if ($Port) { ":$Port" }
                $Address = $Entry.($Allowed[0]) + $Suffix
                $Id = "$Type $Address"
                if ($Checks.Contains($Id)) {
                    Write-Warning "Duplicate check '$Id' in '$Path'. Using the first one."
                    continue
                }

                $Checks[$Id] = [pscustomobject]@{
                    Id                   = $Id
                    Type                 = $Type
                    Label                = if ($Entry.Label) { "$($Entry.Label) ($Address)" } else { $Address }
                    Address              = $Address
                    Target               = $Entry.Target
                    Port                 = $Port
                    Url                  = $Entry.Url
                    ShouldBeReachable    = Get-FirstValue $Entry.ShouldBeReachable $true
                    ExpectedStatus       = @(Get-FirstValue $Entry.ExpectedStatus (200..299))
                    SkipCertificateCheck = Get-FirstValue $Entry.SkipCertificateCheck $false
                    MinDaysValid         = Get-FirstValue $Entry.MinDaysValid 14
                    TimeoutMs            = [int]$TimeoutMs
                    Tags                 = @($Entry.Tags | Where-Object { $_ })
                }
            }
        }
    }

    if ($Checks.Count -eq 0) { throw "No checks are defined in '$Path'." }

    # "pwsh -File Run.ps1 -Tag a,b" passes a single string, so split it here.
    $Tag = $Tag -split ',' | ForEach-Object Trim | Where-Object { $_ }
    if (-not $Tag) { return $Checks.Values }

    $Selected = $Checks.Values | Where-Object { $_.Tags | Where-Object { $_ -in $Tag } }
    if (-not $Selected) { throw "No checks in '$Path' are tagged '$($Tag -join "' or '")'." }
    $Selected
}

function Test-ConnectivityTarget {
    <#
    .SYNOPSIS
    Runs one check and returns its result. Problems are reported as a failed result rather than thrown.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Check)

    $TimeoutMs = $Check.TimeoutMs
    $Success = $false
    $LatencyMs = $null
    $Timestamp = Get-Date
    $Disposables = [System.Collections.Generic.List[System.IDisposable]]::new()

    try {
        if ($Check.Target) {
            # Resolved separately so that a DNS problem is an error, and can't pass as "not reachable".
            $Lookup = [System.Net.Dns]::GetHostAddressesAsync($Check.Target)
            if (-not $Lookup.Wait(5000)) { throw 'name resolution timed out' }
            $IP = @($Lookup.Result | Where-Object AddressFamily -eq 'InterNetwork')
            if (-not $IP) { $IP = @($Lookup.Result) }
        }

        $Timer = [System.Diagnostics.Stopwatch]::StartNew()

        if ($Check.Type -eq 'Ping') {
            $Ping = [System.Net.NetworkInformation.Ping]::new()
            $Disposables.Add($Ping)
            $Reply = $Ping.SendPingAsync([ipaddress]$IP[0], $TimeoutMs).GetAwaiter().GetResult()
            $Reachable = $Reply.Status -eq 'Success'
            if ($Reachable) { $LatencyMs = $Reply.RoundtripTime }
            $Detail = if ($Reachable) { "replied in $LatencyMs ms" }
            elseif ($Reply.Status -eq 'TimedOut') { "timed out after $TimeoutMs ms" }
            else { "$($Reply.Status)" }
        }

        if ($Check.Type -in 'TCP', 'TLS') {
            $Client = [System.Net.Sockets.TcpClient]::new()
            $Disposables.Add($Client)
            try {
                $Reachable = $Client.ConnectAsync([ipaddress[]]$IP, [int]$Check.Port).Wait($TimeoutMs)
                if ($Reachable) { $LatencyMs = $Timer.ElapsedMilliseconds }
                $Detail = if ($Reachable) { "connected in $LatencyMs ms" } else { "timed out after $TimeoutMs ms" }
            }
            catch {
                # Anything else, such as having no network at all, is an error rather than "not reachable".
                $Reason = $_.Exception.GetBaseException().SocketErrorCode
                if ($Reason -notin 'ConnectionRefused', 'HostUnreachable', 'TimedOut') { throw }
                $Reachable = $false
                $Detail = "$Reason"
            }
        }

        switch ($Check.Type) {
            { $_ -in 'Ping', 'TCP' } {
                $Success = $Reachable -eq $Check.ShouldBeReachable
                if (-not $Check.ShouldBeReachable) {
                    $Detail += if ($Success) { ', as expected' } else { ', but should not be reachable' }
                }
            }
            'TLS' {
                if (-not $Reachable) { break }
                $Client.ReceiveTimeout = $Client.SendTimeout = $TimeoutMs
                # Trust is deliberately not checked: only the dates matter here, and internal CAs are common.
                $Stream = [System.Net.Security.SslStream]::new($Client.GetStream(), $false, { $true })
                $Disposables.Add($Stream)
                $Stream.AuthenticateAsClient($Check.Target)
                $Certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]$Stream.RemoteCertificate
                $Now = Get-Date
                $DaysLeft = [math]::Floor(($Certificate.NotAfter - $Now).TotalDays)
                $Expiry = '{0:yyyy-MM-dd}' -f $Certificate.NotAfter
                $Success = $DaysLeft -ge $Check.MinDaysValid -and $Certificate.NotAfter -gt $Now -and $Certificate.NotBefore -le $Now
                $Detail = if ($Certificate.NotAfter -le $Now) { "certificate expired $Expiry" }
                elseif ($Certificate.NotBefore -gt $Now) { 'certificate is not valid until {0:yyyy-MM-dd}' -f $Certificate.NotBefore }
                else { "certificate expires $Expiry ($DaysLeft days left, minimum $($Check.MinDaysValid))" }
            }
            'HTTP' {
                $Handler = [System.Net.Http.HttpClientHandler]::new()
                # Follow redirects unless a redirect is itself the expected answer.
                $Handler.AllowAutoRedirect = -not ($Check.ExpectedStatus | Where-Object { $_ -in 300..399 })
                if ($Check.SkipCertificateCheck) {
                    # Compiled to a .NET function that returns true, because .NET calls this on a thread where
                    # script blocks can't run.
                    $Signature = [Func[System.Net.Http.HttpRequestMessage, System.Security.Cryptography.X509Certificates.X509Certificate2, System.Security.Cryptography.X509Certificates.X509Chain, System.Net.Security.SslPolicyErrors, bool]]
                    $Parameters = $Signature.GenericTypeArguments[0..3] | ForEach-Object { [System.Linq.Expressions.Expression]::Parameter($_) }
                    $AlwaysTrue = [System.Linq.Expressions.Expression]::Constant($true)
                    $Handler.ServerCertificateCustomValidationCallback = [System.Linq.Expressions.Expression]::Lambda($Signature, $AlwaysTrue, [System.Linq.Expressions.ParameterExpression[]]$Parameters).Compile()
                }
                $Http = [System.Net.Http.HttpClient]::new($Handler)
                $Disposables.Add($Http)
                $Http.Timeout = [timespan]::FromMilliseconds($TimeoutMs)
                $Http.DefaultRequestHeaders.UserAgent.ParseAdd('connectivity-check/1.0')
                $Http.DefaultRequestHeaders.ConnectionClose = $true
                $Response = $Http.GetAsync($Check.Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                $Disposables.Add($Response)
                $LatencyMs = $Timer.ElapsedMilliseconds
                $Status = [int]$Response.StatusCode
                $Success = $Status -in $Check.ExpectedStatus
                $Detail = "HTTP $Status in $LatencyMs ms"
            }
        }
    }
    catch {
        $Success = $false
        $Detail = $_.Exception.GetBaseException().Message
        for ($Exception = $_.Exception; $Exception; $Exception = $Exception.InnerException) {
            if ($Exception -is [System.OperationCanceledException]) { $Detail = "timed out after $TimeoutMs ms" }
        }
    }
    finally {
        foreach ($Item in $Disposables) { $Item.Dispose() }
    }

    [pscustomobject]@{
        Timestamp         = $Timestamp
        Id                = $Check.Id
        Type              = $Check.Type
        Label             = $Check.Label
        Address           = $Check.Address
        Success           = $Success
        LatencyMs         = $LatencyMs
        Detail            = $Detail
        ShouldBeReachable = $Check.ShouldBeReachable
        Tags              = $Check.Tags
    }
}

Export-ModuleMember -Function Import-ConnectivityTarget, Test-ConnectivityTarget
