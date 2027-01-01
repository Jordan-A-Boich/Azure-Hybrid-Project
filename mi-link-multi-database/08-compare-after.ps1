<#
08-compare-after.ps1
Compares the CSV files saved by 00-capture-before.ps1 before the link with the same capture run
after teardown. Any difference is listed. Exit code 1 means at least one difference was found.

Run the after capture first:
  .\00-capture-before.ps1 -OutputFolder .\capture\after
Then:
  .\08-compare-after.ps1 -BeforeFolder .\capture\before -AfterFolder .\capture\after

Volatile columns can be ignored with -IgnoreColumn, for example modify_date.
#>
[CmdletBinding()]
param(
    [string] $BeforeFolder = (Join-Path $PSScriptRoot 'capture\before'),
    [string] $AfterFolder = (Join-Path $PSScriptRoot 'capture\after'),
    [string[]] $Server = @('SQLLAB-SQL5', 'SQLLAB-SQL6'),
    [string[]] $IgnoreColumn = @(),
    [string] $ReportFile
)

$ErrorActionPreference = 'Stop'

function Read-Rows {
    param([string] $Path, [string[]] $Ignore)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $rows = @(Import-Csv -LiteralPath $Path)
    $out = foreach ($r in $rows) {
        $pairs = foreach ($p in $r.PSObject.Properties) {
            if ($Ignore -notcontains $p.Name) { '{0}={1}' -f $p.Name, $p.Value }
        }
        $pairs -join ' | '
    }
    return @($out | Sort-Object)
}

foreach ($folder in @($BeforeFolder, $AfterFolder)) {
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { throw "Capture folder not found: $folder" }
    $csv = @(Get-ChildItem -LiteralPath $folder -Filter '*.csv' -File)
    if ($csv.Count -eq 0) { throw "Capture folder has no CSV files: $folder" }
    $missing = foreach ($s in $Server) {
        foreach ($n in 1..19) {
            $expected = '{0}-{1:D2}.csv' -f $s, $n
            if ($csv.Name -notcontains $expected) { $expected }
        }
    }
    $missing = @($missing)
    foreach ($dns in @('DNS-Laptop.csv', 'DNS-SQLLAB-SQL5.csv', 'DNS-SQLLAB-SQL6.csv', 'DNS-SQLLab-DC.csv')) {
        if ($csv.Name -notcontains $dns) { $missing += $dns }
    }
    if (@($missing).Count -gt 0) {
        throw "Capture folder $folder is incomplete. Missing: $(@($missing) -join ', ')"
    }
}

$before = @(Get-ChildItem -LiteralPath $BeforeFolder -Filter '*.csv' -File | Sort-Object Name)
$afterNames = @(Get-ChildItem -LiteralPath $AfterFolder -Filter '*.csv' | ForEach-Object { $_.Name })
$diffs = New-Object System.Collections.Generic.List[object]
$dnsFolder = $AfterFolder
foreach ($dns in @(Get-ChildItem -LiteralPath $dnsFolder -Filter 'DNS-*.csv' -File)) {
    foreach ($row in @(Import-Csv -LiteralPath $dns.FullName)) {
        if ($row.Kind -eq 'hosts' -and $row.Value -like '*# MI-link-temp*') {
            $diffs.Add([pscustomobject]@{ File = $dns.Name; Change = 'temporary hosts entry remains'; Detail = $row.Value })
        }
    }
}

foreach ($f in $before) {
    $a = Join-Path $AfterFolder $f.Name
    if ($afterNames -notcontains $f.Name) {
        $diffs.Add([pscustomobject]@{ File = $f.Name; Change = 'missing after teardown'; Detail = '' })
        continue
    }
    # An empty capture file reads as no rows. Compare-Object rejects an empty input, so compare
    # the two row lists directly.
    $b = @(Read-Rows -Path $f.FullName -Ignore $IgnoreColumn | Where-Object { $null -ne $_ })
    $c = @(Read-Rows -Path $a -Ignore $IgnoreColumn | Where-Object { $null -ne $_ })
    $cmp = @(
        $b | Where-Object { $c -notcontains $_ } | ForEach-Object { [pscustomobject]@{ SideIndicator = '<='; InputObject = $_ } }
        $c | Where-Object { $b -notcontains $_ } | ForEach-Object { [pscustomobject]@{ SideIndicator = '=>'; InputObject = $_ } }
    )
    foreach ($d in $cmp) {
        $diffs.Add([pscustomobject]@{
            File = $f.Name
            Change = $(if ($d.SideIndicator -eq '<=') { 'only in before' } else { 'only in after' })
            Detail = $d.InputObject
        })
    }
}
foreach ($n in $afterNames) {
    if (-not ($before | Where-Object { $_.Name -eq $n })) {
        $diffs.Add([pscustomobject]@{ File = $n; Change = 'only in after'; Detail = 'file not in before capture' })
    }
}

if ($diffs.Count -eq 0) {
    Write-Host "Match: $($before.Count) files compared, no differences."
    if ($ReportFile) { 'Match: no differences.' | Set-Content -LiteralPath $ReportFile -Encoding UTF8 }
    exit 0
}

$diffs | Format-Table -AutoSize -Wrap
Write-Host "$($diffs.Count) difference(s) found. Review each one against the expected differences in 08-compare-after.sql."
if ($ReportFile) { $diffs | Export-Csv -LiteralPath $ReportFile -NoTypeInformation -Encoding UTF8 }
exit 1
