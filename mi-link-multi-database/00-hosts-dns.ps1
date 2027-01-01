<#
00-hosts-dns.ps1
Temporary hosts entries and DNS capture for the Managed Instance link.

  -Action Capture   Read-only. Saves the hosts file and client DNS settings of SQL5, SQL6 and the
                    laptop, and the forwarders and zones of SQLLab-DC, as CSV files.
  -Action Add       Adds the temporary hosts entry on SQL5, SQL6 and the laptop.
  -Action Check     Checks that all three hosts resolve -Fqdn to -Ip.
  -Action Remove    Removes only the hosts entry added by this script for -Fqdn and -Ip.
                    With -AllEntries, removes every hosts entry marked # MI-link-temp.

  -Fqdn is the managed instance FQDN, <mi-name>.<dns-zone>.database.windows.net. -Ip defaults to 10.20.3.9. Run Add, Check or Remove
  once for each managed instance. Remove can run for the instances in either order.
  Pass -Fqdn with -Action Remove -AllEntries to also remove the conditional forwarder for that FQDN
  and its DNS zone.

Run on the laptop as an administrator to use PowerShell remoting for SQL5 and SQL6.
If remoting is not available, run locally with -Local -Label SQLLAB-SQL5, SQLLAB-SQL6 or Laptop,
then copy the resulting DNS CSV files into the same capture folder on the laptop.

The demo plan does not specify conditional forwarders, so this uses temporary hosts entries.
Use -RemoteCredential when SQL5, SQL6 and SQLLab-DC need explicit credentials, for example
SQLLAB\Administrator from a workgroup laptop. With -RemoteCredential, or when the DnsServer
module is not installed on the laptop, the DNS server settings are read on SQLLab-DC.
Use -SkipLocal to run Add, Check or Remove only on SQL5 and SQL6.
Before adding an entry, the script backs up the hosts file to hosts.milink-bak in the same folder.

SQLLab-DC settings are read. Remove deletes only a conditional forwarder for this MI that was
not present in the before capture.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Capture', 'Add', 'Check', 'Remove')]
    [string] $Action,

    [string] $OutputFolder = (Join-Path $PSScriptRoot 'capture\before'),
    [string] $DnsServer = 'SQLLab-DC',
    [switch] $Local,
    [string] $Label = 'Laptop',
    [pscredential] $RemoteCredential,
    [switch] $SkipLocal,
    [string] $BaselineFolder = (Join-Path $PSScriptRoot 'capture\before'),
    [ValidateNotNullOrEmpty()]
    [string] $Fqdn = '<mi-name>.<dns-zone>.database.windows.net',
    [ValidateNotNullOrEmpty()]
    [string] $Ip = '10.20.3.9',
    [switch] $AllEntries
)

$ErrorActionPreference = 'Stop'

if ($AllEntries -and $Action -ne 'Remove') { throw '-AllEntries is only valid with -Action Remove.' }
if ($Action -ne 'Capture' -and -not $AllEntries) {
    if ($Fqdn -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$') {
        throw "Invalid FQDN or unfilled placeholder: $Fqdn"
    }
    $parsedIp = $null
    if (-not [Net.IPAddress]::TryParse($Ip, [ref]$parsedIp) -or
        $parsedIp.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
        $Fqdn -match '[<>]') {
        throw "Invalid IPv4 address or unfilled placeholder: $Ip"
    }
}

$work = {
    param($Action, $Fqdn, $Ip, $AllEntries)

    $ErrorActionPreference = 'Stop'
    $hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $enc = [Text.Encoding]::GetEncoding(28591)
    $bytes = [IO.File]::ReadAllBytes($hostsPath)
    $text = $enc.GetString($bytes)
    $crlf = [string][char]13 + [string][char]10
    $lf = [string][char]10
    $entry = "$Ip $Fqdn # MI-link-temp"
    $entrySep = "$Ip $Fqdn # MI-link-temp-added-separator"

    # Remove marked demo entries. If the removed entry added the line break after an original file
    # that had no final newline, pass that responsibility to the next marked entry, or restore the file.
    $removeMarked = {
        param([string] $Content, [string] $TargetFqdn, [string] $TargetIp, [bool] $All)
        while ($true) {
            $found = $false
            $lines = [regex]::Matches($Content, '[^\r\n]+(?:\r\n|\n|\r)|[^\r\n]+\z|\r\n|\n|\r')
            foreach ($m in $lines) {
                $lm = [regex]::Match($m.Value, '^(?<ip>[^\s#]+) (?<fqdn>[^\s#]+) # MI-link-temp(?<sep>-added-separator)?\r\n\z')
                if (-not $lm.Success) { continue }
                if (-not $All) {
                    if ($lm.Groups['fqdn'].Value -ne $TargetFqdn -or $lm.Groups['ip'].Value -ne $TargetIp) { continue }
                }
                $before = $Content.Substring(0, $m.Index)
                $after = $Content.Substring($m.Index + $m.Length)
                if ($lm.Groups['sep'].Success) {
                    $next = [regex]::Match($after, '^(?<body>[^\s#]+ [^\s#]+ # MI-link-temp)\r\n')
                    if ($next.Success) {
                        $body = $next.Groups['body'].Value
                        $after = $body + '-added-separator' + $after.Substring($body.Length)
                    }
                    elseif ($before.EndsWith($crlf)) {
                        $before = $before.Substring(0, $before.Length - $crlf.Length)
                    }
                }
                $Content = $before + $after
                $found = $true
                break
            }
            if (-not $found) { break }
        }
        return $Content
    }

    if ($Action -eq 'Add' -or $Action -eq 'Remove') {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($id)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run this action in an elevated PowerShell window.'
        }
    }

    if ($Action -eq 'Add') {
        $existing = @($text -split '\r?\n' | ForEach-Object {
            $line = ($_ -split '#', 2)[0].Trim()
            if ($line) {
                $parts = @($line -split '\s+')
                if ($parts.Count -gt 1) {
                    if (@($parts[1..($parts.Count - 1)] | Where-Object { $_ -eq $Fqdn }).Count -gt 0) { $line }
                }
            }
        })
        if ($existing.Count -gt 0) {
            $wrong = @($existing | Where-Object { ($_ -split '\s+')[0] -ne $Ip })
            if ($wrong.Count -gt 0) { throw "The hosts file on $env:COMPUTERNAME already maps $Fqdn to another address." }
            Write-Output ([pscustomobject]@{ Kind = 'result'; Name = $env:COMPUTERNAME; Value = 'Hosts entry already present. No change.' })
        }
        else {
            $backup = $hostsPath + '.milink-bak'
            if (Test-Path -LiteralPath $backup) {
                $old = (Get-FileHash -LiteralPath $backup -Algorithm SHA256).Hash
                $current = (Get-FileHash -LiteralPath $hostsPath -Algorithm SHA256).Hash
                if ($old -ne $current) {
                    # Another demo entry may already be present. Keep the original backup if removing
                    # the marked demo entries reproduces it exactly.
                    $originalText = [string](& $removeMarked $text '' '' $true)
                    $sha = [Security.Cryptography.SHA256]::Create()
                    try {
                        $originalHash = (($sha.ComputeHash($enc.GetBytes($originalText)) | ForEach-Object { $_.ToString('X2') }) -join '')
                    }
                    finally { $sha.Dispose() }
                    if ($old -eq $originalHash) {
                        Write-Verbose "Keeping the original hosts backup $backup."
                    }
                    else {
                        throw "An existing backup differs from the hosts file: $backup. No change was made."
                    }
                }
            }
            else {
                [IO.File]::Copy($hostsPath, $backup, $false)
            }
            if ($text.Length -gt 0 -and -not $text.EndsWith($lf)) {
                $new = $text + $crlf + $entrySep + $crlf
            }
            else {
                $new = $text + $entry + $crlf
            }
            [IO.File]::WriteAllBytes($hostsPath, $enc.GetBytes($new))
            Clear-DnsClientCache
            Write-Output ([pscustomobject]@{ Kind = 'result'; Name = $env:COMPUTERNAME; Value = 'Temporary hosts entry added.' })
        }
    }
    elseif ($Action -eq 'Remove') {
        $new = [string](& $removeMarked $text $Fqdn $Ip ([bool]$AllEntries))
        if ($new -cne $text) {
            [IO.File]::WriteAllBytes($hostsPath, $enc.GetBytes($new))
            Clear-DnsClientCache
            Write-Output ([pscustomobject]@{ Kind = 'result'; Name = $env:COMPUTERNAME; Value = 'Temporary hosts entry removed.' })
        }
        else {
            Write-Output ([pscustomobject]@{ Kind = 'result'; Name = $env:COMPUTERNAME; Value = 'No temporary hosts entry from this demo is present.' })
        }
        if ($AllEntries -and $new -match '# MI-link-temp') {
            throw "The hosts file on $env:COMPUTERNAME still contains a marked MI link entry. Review it before changing it by hand."
        }
        if (-not $AllEntries -and $new -match [regex]::Escape($Fqdn)) {
            throw "The hosts file on $env:COMPUTERNAME still contains $Fqdn. Review it before changing it by hand."
        }
    }
    elseif ($Action -eq 'Check') {
        $answers = @(Resolve-DnsName -Name $Fqdn -Type A -ErrorAction Stop | Where-Object { $_.IPAddress } | ForEach-Object { [string]$_.IPAddress })
        $resolved = $answers -join ','
        if ($resolved -ne $Ip) { throw "$env:COMPUTERNAME resolves $Fqdn to '$resolved'; expected $Ip." }
        Write-Output ([pscustomobject]@{ Kind = 'result'; Name = $env:COMPUTERNAME; Value = "$Fqdn = $resolved" })
    }
    elseif ($Action -eq 'Capture') {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '') }
        finally { $sha.Dispose() }
        Write-Output ([pscustomobject]@{ Kind = 'hosts'; Name = 'sha256'; Value = $hash })
        $n = 0
        foreach ($line in ($text -split '\r?\n')) {
            $n++
            if ($line.Length -gt 0) {
                Write-Output ([pscustomobject]@{ Kind = 'hosts'; Name = ('line {0:D4}' -f $n); Value = $line })
            }
        }
        foreach ($d in @(Get-DnsClientServerAddress | Sort-Object InterfaceAlias, AddressFamily)) {
            Write-Output ([pscustomobject]@{ Kind = 'client-dns'; Name = "$($d.InterfaceAlias) $($d.AddressFamily)"; Value = (@($d.ServerAddresses) -join ',') })
        }
    }
}

function Save-Rows {
    param([object[]] $Rows, [string] $File)
    $clean = @($Rows | Where-Object { $null -ne $_ } | Select-Object Kind, Name, Value)
    if ($clean.Count -eq 0) {
        Set-Content -LiteralPath $File -Value '"Kind","Name","Value"' -Encoding UTF8
    }
    else {
        $clean | Export-Csv -LiteralPath $File -NoTypeInformation -Encoding UTF8
    }
    Write-Host "Saved $File ($($clean.Count) rows)"
}

if ($Action -eq 'Capture' -and -not (Test-Path -LiteralPath $OutputFolder)) {
    New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
}

if ($Local) { $targets = @('') }
elseif ($SkipLocal) { $targets = @('SQLLAB-SQL5', 'SQLLAB-SQL6') }
else { $targets = @('', 'SQLLAB-SQL5', 'SQLLAB-SQL6') }

$removeAllEntries = [bool]$AllEntries
$remoteArgs = @{}
if ($RemoteCredential) { $remoteArgs.Credential = $RemoteCredential }
$dnsRemote = [bool]$RemoteCredential -or -not [bool](Get-Module -ListAvailable DnsServer)

foreach ($t in $targets) {
    if ($t -eq '') {
        $name = $Label
        $result = @(& $work $Action $Fqdn $Ip ([bool]$AllEntries))
    }
    else {
        $name = $t
        $result = @(Invoke-Command -ComputerName $t -ScriptBlock $work -ArgumentList $Action, $Fqdn, $Ip, $removeAllEntries @remoteArgs -ErrorAction Stop)
    }
    if ($Action -eq 'Capture') {
        Save-Rows -Rows $result -File (Join-Path $OutputFolder "DNS-$name.csv")
    }
    else {
        $result | Select-Object Kind, Name, Value | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
    }
}

$captureDns = ($Action -eq 'Capture') -and ((-not $SkipLocal) -and ((-not $Local) -or $Label -eq 'Laptop'))
if ($captureDns) {
    $dnsRead = {
        param($DnsServer, $OnServer)
        $ErrorActionPreference = 'Stop'
        $dnsArgs = @{}
        if (-not $OnServer) { $dnsArgs.ComputerName = $DnsServer }
        Import-Module DnsServer -ErrorAction Stop
        $rows = New-Object System.Collections.Generic.List[object]
        $f = Get-DnsServerForwarder @dnsArgs -ErrorAction Stop
        $rows.Add([pscustomobject]@{ Kind = 'forwarder'; Name = $DnsServer; Value = ((@($f.IPAddress | ForEach-Object { [string]$_ }) | Sort-Object) -join ',') })
        $rows.Add([pscustomobject]@{ Kind = 'forwarder setting'; Name = 'UseRootHint'; Value = [string]$f.UseRootHint })
        $rows.Add([pscustomobject]@{ Kind = 'forwarder setting'; Name = 'Timeout'; Value = [string]$f.Timeout })

        foreach ($z in @(Get-DnsServerZone @dnsArgs -ErrorAction Stop | Sort-Object ZoneName)) {
            $master = @()
            if ($z.MasterServers) {
                $master = @($z.MasterServers | ForEach-Object {
                    if ($_.RecordData.IPv4Address) { [string]$_.RecordData.IPv4Address }
                    elseif ($_.RecordData.IPv6Address) { [string]$_.RecordData.IPv6Address }
                    else { [string]$_.RecordData }
                })
            }
            $rows.Add([pscustomobject]@{ Kind = 'zone'; Name = [string]$z.ZoneName; Value = ("{0}; masters={1}" -f $z.ZoneType, ($master -join ',')) })
        }
        $rows.ToArray()
    }
    if ($dnsRemote) {
        $dnsRows = @(Invoke-Command -ComputerName $DnsServer -ScriptBlock $dnsRead -ArgumentList $DnsServer, $true @remoteArgs -ErrorAction Stop)
    }
    else {
        $dnsRows = @(& $dnsRead $DnsServer $false)
    }
    Save-Rows -Rows $dnsRows -File (Join-Path $OutputFolder "DNS-$DnsServer.csv")
}

if ($Action -eq 'Remove' -and (-not $SkipLocal) -and ((-not $Local) -or $Label -eq 'Laptop')) {
    if ($dnsRemote) {
        $zones = @(Invoke-Command -ComputerName $DnsServer @remoteArgs -ErrorAction Stop -ScriptBlock {
            Import-Module DnsServer -ErrorAction Stop
            Get-DnsServerZone -ErrorAction Stop | Select-Object ZoneName, @{Name='ZoneType';Expression={[string]$_.ZoneType}}
        })
    }
    else {
        Import-Module DnsServer -ErrorAction Stop
        $zones = @(Get-DnsServerZone -ComputerName $DnsServer -ErrorAction Stop)
    }
    $dnsZones = @($Fqdn)
    # Remove -AllEntries also derives the zone when -Fqdn is the real managed instance FQDN.
    if ($Fqdn -and $Fqdn -notmatch '[<>]' -and $Fqdn.Contains('.')) {
        $dnsZones += $Fqdn.Substring($Fqdn.IndexOf('.') + 1)
    }
    $demoZones = @($zones | Where-Object {
        $_.ZoneType -eq 'Forwarder' -and
        ($dnsZones -contains $_.ZoneName)
    })
    if ($demoZones.Count -gt 0) {
        $baselineFile = Join-Path $BaselineFolder 'DNS-SQLLab-DC.csv'
        if (-not (Test-Path -LiteralPath $baselineFile)) {
            throw "Cannot check the original DNS forwarders because $baselineFile is missing. No forwarder was removed."
        }
        $baseline = @(Import-Csv -LiteralPath $baselineFile)
        foreach ($z in $demoZones) {
            $before = @($baseline | Where-Object { $_.Kind -eq 'zone' -and $_.Name -eq $z.ZoneName })
            if ($before.Count -gt 0) {
                Write-Host "Conditional forwarder $($z.ZoneName) existed before the demo. Left unchanged."
            }
            else {
                if ($dnsRemote) {
                    Invoke-Command -ComputerName $DnsServer @remoteArgs -ArgumentList $z.ZoneName -ErrorAction Stop -ScriptBlock {
                        param($ZoneName)
                        Import-Module DnsServer -ErrorAction Stop
                        Remove-DnsServerZone -Name $ZoneName -Force -ErrorAction Stop
                    }
                }
                else {
                    Remove-DnsServerZone -ComputerName $DnsServer -Name $z.ZoneName -Force -ErrorAction Stop
                }
                Write-Host "Removed conditional forwarder $($z.ZoneName), created for this demo, from $DnsServer."
            }
        }
    }
}
