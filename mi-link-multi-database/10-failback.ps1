<#
10-failback.ps1
Read-only pre-check for the planned failback of all SQLLabAG3 databases from the managed instance
to SQL Server. This script does not change anything and does not fail back.

  1. Checks the MI update policy: ProductUpdateType must be CU, and databaseFormat from Azure must be
     SQLServer2022 when the Azure CLI is available (T-SQL cannot tell the 2022 and 2025 policies apart).
     Failback to SQL Server 2022 is not supported from an MI with another update policy.
  2. Checks the MI is the link primary.
  3. Checks no user session is connected to a user database on the MI.
  4. Reads last_hardened_lsn for every database on the MI (local rows) and on SQL6 (hidden
     per-database groups used in multiple-database mode), twice, a few seconds apart.
     Every database must match and the values must not change.
     Before the failback the MI is the link primary, so the hidden groups on SQL6 may carry local
     rows (is_local = 1) instead of remote rows (is_local = 0). The script uses the remote rows
     when there are 28 of them, otherwise the local rows, and prints which it used.
Any failed check stops the script with an error. When every check passes, the script prints
"PRE-CHECK PASSED".

The failback itself is performed by the approved mechanism: the SSMS "Failover between SQL Server
and Managed Instance" wizard (Planned failover, keep the link), after a separate owner go.
Fallback only, if the wizard fails and the owner approves: 12-link-failover-cli.sh failback.

Multiple-database mode gotcha: the distributed AG FAILOVER statement is documented for
single-database links only, and the distributed AG's own group has no per-database rows in
multiple-database mode.

-OwnerGoAhead and -WritesStoppedConfirmed are accepted for compatibility and recorded in the
output. They are not required, because this check runs before the owner's live go.

Example:
  .\10-failback.ps1 -MiResourceGroup <resource-group> -MiServer <mi-name>.<dns-zone>.database.windows.net
#>
[CmdletBinding()]
param(
    [switch] $OwnerGoAhead,
    [switch] $WritesStoppedConfirmed,
    [string] $SqlServer = 'SQLLAB-SQL6',
    [string] $MiServer = '<mi-name>.<dns-zone>.database.windows.net',
    [pscredential] $MiCredential,
    [pscredential] $SqlCredential,
    [string] $LinkName = 'sqllabag3-mi-link',
    [string] $AvailabilityGroup = 'SQLLabAG3',
    [Parameter(Mandatory)]
    [string] $MiResourceGroup,

    [int] $ExpectedDatabaseCount = 28,
    [int] $StabilitySeconds = 15
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($MiServer) -or $MiServer -match '[<>]') { throw 'Set -MiServer to the FQDN of <mi-name>.' }
if ([string]::IsNullOrWhiteSpace($MiResourceGroup) -or $MiResourceGroup -match '[<>]') { throw 'Set -MiResourceGroup to the resource group of the managed instance.' }
if (-not $MiCredential) { $MiCredential = Get-Credential -Message 'SQL login for the managed instance' }
if (-not $MiCredential) { throw 'No managed instance credential was supplied. The credential prompt was cancelled or returned nothing.' }
Write-Host "Owner go-ahead switch: $([bool]$OwnerGoAhead). Writes stopped switch: $([bool]$WritesStoppedConfirmed). This check does not fail back."

$sqlAuth = @{}
if ($SqlCredential) { $sqlAuth.Credential = $SqlCredential }
function Invoke-Sql6 { param([string] $Query) Invoke-Sqlcmd -ServerInstance $SqlServer -Database master @sqlAuth -Query $Query -TrustServerCertificate -OutputAs DataRows -QueryTimeout 120 }
function Invoke-Mi { param([string] $Query) Invoke-Sqlcmd -ServerInstance $MiServer -Database master -Credential $MiCredential -Query $Query -TrustServerCertificate -OutputAs DataRows -QueryTimeout 120 }

# Update policy
$policy = Invoke-Mi "SELECT CAST(SERVERPROPERTY('ProductUpdateType') AS varchar(20)) AS update_type, CAST(SERVERPROPERTY('ProductVersion') AS varchar(20)) AS product_version;"
Write-Host "MI update type: $($policy.update_type); version: $($policy.product_version) (an MI always reports 12.0.x; this is not the engine version)."
# ProductUpdateType CU means the SQL Server 2022 or SQL Server 2025 update policy; Continuous means Always-up-to-date.
if ($policy.update_type -ne 'CU') {
    throw "The MI update type is $($policy.update_type), not CU. Failback to SQL Server 2022 is not supported."
}
# T-SQL cannot tell the 2022 policy from the 2025 policy. Read databaseFormat from Azure when the CLI is available.
if (Get-Command az -ErrorAction SilentlyContinue) {
    $format = az sql mi show --resource-group $MiResourceGroup --name ($MiServer.Split('.')[0]) --query databaseFormat -o tsv 2>$null
    Write-Host "MI databaseFormat from Azure: $format"
    if ($format -and $format -ne 'SQLServer2022') { throw "The MI databaseFormat is $format, not SQLServer2022. Failback to SQL Server 2022 is not supported." }
    if (-not $format) { Write-Warning 'Could not read databaseFormat from Azure. Confirm the update policy is SQL Server 2022 in the portal before failback.' }
} else {
    Write-Warning 'Azure CLI not found. Confirm the update policy is SQL Server 2022 (Maintenance and updates in the portal) before failback.'
}

# Role
$miRole = Invoke-Mi "SELECT rs.role_desc FROM sys.availability_groups ag JOIN sys.dm_hadr_availability_replica_states rs ON rs.group_id = ag.group_id WHERE rs.is_local = 1 AND ag.is_distributed = 1 AND ag.name = N'$LinkName';"
if ($miRole.role_desc -ne 'PRIMARY') { throw "The MI is not the link primary (role: $($miRole.role_desc))." }

# Writes on the MI: no user session in a user database
$sessions = Invoke-Mi @"
SELECT COUNT(DISTINCT s.session_id) AS user_sessions
FROM sys.dm_exec_sessions s
LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id
WHERE s.is_user_process = 1 AND s.session_id <> @@SPID AND s.login_name <> N'NT AUTHORITY\SYSTEM'
  AND COALESCE(r.database_id, s.database_id) > 4;
"@
Write-Host "User sessions in user databases on the MI: $($sessions.user_sessions)"
if ([int]$sessions.user_sessions -gt 0) { throw 'User sessions are connected to user databases on the MI. Writes are not stopped.' }

$sqlHiddenRows = @"
SELECT DB_NAME(drs.database_id) AS database_name, drs.is_local, drs.synchronization_state_desc,
       drs.synchronization_health_desc, drs.is_suspended,
       CONVERT(varchar(40), drs.last_hardened_lsn) AS lsn
FROM sys.dm_hadr_database_replica_states AS drs
WHERE NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = N'$AvailabilityGroup' AND adc.database_name = DB_NAME(drs.database_id));
"@

# While the MI is the link primary, the hidden per-database groups on SQL Server can be empty.
# Then the SQL Server side of each link database is the local SQLLabAG3 row (it is the link secondary).
$sqlAg3LocalRows = @"
SELECT DB_NAME(drs.database_id) AS database_name, drs.is_local, drs.synchronization_state_desc,
       drs.synchronization_health_desc, drs.is_suspended,
       CONVERT(varchar(40), drs.last_hardened_lsn) AS lsn
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id
WHERE ag.name = N'$AvailabilityGroup' AND drs.is_local = 1;
"@

$miLinkRows = @"
SELECT db.name AS database_name, drs.synchronization_state_desc, drs.synchronization_health_desc,
       CONVERT(varchar(40), drs.last_hardened_lsn) AS lsn
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1;
"@

function Select-SqlRows { param($Rows)
    $remote = @($Rows | Where-Object { [int]$_.is_local -eq 0 })
    $local = @($Rows | Where-Object { [int]$_.is_local -eq 1 })
    if ($remote.Count -eq $ExpectedDatabaseCount) { return [pscustomobject]@{ Kind = 'is_local = 0'; Rows = $remote } }
    if ($local.Count -eq $ExpectedDatabaseCount) { return [pscustomobject]@{ Kind = 'is_local = 1'; Rows = $local } }
    throw "SQL6 hidden groups show $($remote.Count) remote rows and $($local.Count) local rows; $ExpectedDatabaseCount expected."
}

function Get-LsnState {
    $hidden = @(Invoke-Sql6 $sqlHiddenRows)
    if ($hidden.Count -eq 0) {
        Write-Host 'No hidden per-database group rows on SQL Server; using the local SQLLabAG3 rows.'
        $hidden = @(Invoke-Sql6 $sqlAg3LocalRows)
    }
    $pick = Select-SqlRows $hidden
    [pscustomobject]@{ Sql = @($pick.Rows); Kind = $pick.Kind; Mi = @(Invoke-Mi $miLinkRows) }
}

function Test-LsnMatch { param($State)
    if ($State.Mi.Count -ne $ExpectedDatabaseCount) { throw "The MI shows $($State.Mi.Count) local link database rows; $ExpectedDatabaseCount expected." }
    $bad = @($State.Sql | Where-Object { $_.synchronization_health_desc -ne 'HEALTHY' -or [int]$_.is_suspended -eq 1 })
    if ($bad.Count -gt 0) { throw "Not HEALTHY or suspended on SQL6: $(($bad.database_name) -join ', ')" }
    $miBad = @($State.Mi | Where-Object { $_.synchronization_health_desc -ne 'HEALTHY' })
    if ($miBad.Count -gt 0) { throw "Not HEALTHY on the MI: $(($miBad.database_name) -join ', ')" }
    foreach ($row in $State.Mi) {
        $s = @($State.Sql | Where-Object { $_.database_name -eq $row.database_name })
        if ($s.Count -ne 1) { throw "Database $($row.database_name) found $($s.Count) times on SQL6." }
        if ([string]::IsNullOrEmpty([string]$row.lsn) -or [string]::IsNullOrEmpty([string]$s[0].lsn)) { throw "last_hardened_lsn is empty for $($row.database_name)." }
        if ($s[0].lsn -ne $row.lsn) { throw "last_hardened_lsn differs for $($row.database_name): SQL6 $($s[0].lsn), MI $($row.lsn)." }
    }
}

$first = Get-LsnState
Write-Host "SQL6 hidden-group rows used: $($first.Kind)."
Test-LsnMatch $first
Start-Sleep -Seconds $StabilitySeconds
$second = Get-LsnState
Test-LsnMatch $second
foreach ($row in $second.Mi) {
    $prev = $first.Mi | Where-Object { $_.database_name -eq $row.database_name }
    if ($prev -and $prev.lsn -ne $row.lsn) { throw "last_hardened_lsn for $($row.database_name) changed on the MI between reads. Writes may still be running." }
}
$second.Sql | Sort-Object database_name | Format-Table database_name, is_local, synchronization_state_desc, synchronization_health_desc, lsn -AutoSize
Write-Host "All $ExpectedDatabaseCount databases match on each side and are stable."
Write-Host 'PRE-CHECK PASSED. The failback itself is performed by the SSMS failover wizard.'
