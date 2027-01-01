<#
00-capture-before.ps1
Runs 00-capture-before.sql on SQLLAB-SQL5 and SQLLAB-SQL6 and saves each result set as a CSV file,
named by server and result set number, so 08-compare-after.ps1 can compare them later.
Read-only. Uses Windows authentication by default. For SQL authentication, pass -Credential with a
credential whose password comes from the credential store, never from this file.

After the SQL capture, runs 00-hosts-dns.ps1 -Action Capture. Use -SkipDnsCapture only when
collecting the hosts files locally, and then run that script on each host and copy its CSV files here.

Example:
  .\00-capture-before.ps1 -OutputFolder .\capture\before
#>
[CmdletBinding()]
param(
    [string[]] $Server = @('SQLLAB-SQL5', 'SQLLAB-SQL6'),
    [string] $SqlFile,
    [string] $OutputFolder = (Join-Path $PSScriptRoot 'capture\before'),
    [pscredential] $Credential,
    [switch] $SkipDnsCapture,
    [pscredential] $RemoteCredential
)

$ErrorActionPreference = 'Stop'
if (-not $SqlFile) { $SqlFile = Join-Path $PSScriptRoot '00-capture-before.sql' }
if (-not (Test-Path -LiteralPath $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null }

$text = Get-Content -LiteralPath $SqlFile -Raw
# Split on GO batch separators so each batch runs in order on one connection.
$batches = [regex]::Split($text, '(?im)^\s*GO\s*$') | Where-Object { $_.Trim() -ne '' }

foreach ($s in $Server) {
    $params = @{ ServerInstance = $s; Database = 'master'; TrustServerCertificate = $true; OutputAs = 'DataTables'; QueryTimeout = 120 }
    if ($Credential) { $params.Credential = $Credential }
    $tables = New-Object System.Collections.Generic.List[object]
    foreach ($b in $batches) {
        $r = Invoke-Sqlcmd @params -Query $b
        foreach ($t in @($r)) { if ($t -is [System.Data.DataTable]) { $tables.Add($t) } }
    }
    $i = 0
    foreach ($t in $tables) {
        $i++
        $label = '{0:D2}' -f $i
        $file = Join-Path $OutputFolder ("{0}-{1}.csv" -f $s, $label)
        if ($t.Rows.Count -eq 0) {
            # Keep a header-only file so every result set is present for the comparison.
            $header = ($t.Columns | ForEach-Object { '"' + $_.ColumnName.Replace('"', '""') + '"' }) -join ','
            Set-Content -LiteralPath $file -Value $header -Encoding UTF8
        }
        else {
            $t | Export-Csv -LiteralPath $file -NoTypeInformation -Encoding UTF8
        }
        Write-Host "Saved $file ($($t.Rows.Count) rows)"
    }
    if ($i -ne 19) { throw "$s returned $i result sets; 19 were expected. The capture is incomplete." }
}

if (-not $SkipDnsCapture) {
    $dnsOptions = @{}
    if ($RemoteCredential) { $dnsOptions.RemoteCredential = $RemoteCredential }
    & (Join-Path $PSScriptRoot '00-hosts-dns.ps1') -Action Capture -OutputFolder $OutputFolder @dnsOptions
}
