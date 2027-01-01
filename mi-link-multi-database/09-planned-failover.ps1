<#
09-planned-failover.ps1
Read-only pre-check for the planned failover of all SQLLabAG3 databases to the managed instance.
This script does not change anything and does not fail over.

  1. Checks that SQL6 is the SQLLabAG3 primary and the link primary, and that both link replicas
     are CONNECTED.
  2. Checks that no user session is connected to a SQLLabAG3 database.
  3. Reads the per-database link state on SQL6 from the hidden per-database groups used in
     multiple-database mode: rows in sys.dm_hadr_database_replica_states with is_local = 0 whose
     group_id is not listed in sys.availability_groups. Expects 28 rows, all HEALTHY, none
     suspended, and queues at 0.
  4. Reads last_hardened_lsn for every database on SQL6 (hidden groups) and on the MI (local rows),
     twice, a few seconds apart. Every database must match on each side, and the values must not
     change between the two reads.
Any failed check stops the script with an error. When every check passes, the script prints
"PRE-CHECK PASSED".

The failover itself is performed by the approved mechanism: the SSMS "Failover between SQL Server
and Managed Instance" wizard (Planned failover, keep the link).
Fallback only, if the wizard fails and the owner approves: 12-link-failover-cli.sh failover.

Multiple-database mode gotcha: the distributed AG commit-mode change and FAILOVER statements are
documented for single-database links only, and the distributed AG's own group has no per-database
rows in multiple-database mode. This script does not change the commit mode. A planned link
failover temporarily switches replication to synchronous commit and returns to asynchronous
afterward.

-OwnerGoAhead and -WritesStoppedConfirmed are accepted for compatibility and recorded in the
output. They are not required, because this check runs before the owner's live go.

Connections use Windows authentication to SQL6 and SQL authentication to the MI with -MiCredential,
which is prompted for when not supplied and is never stored in this file.

Example:
  .\09-planned-failover.ps1 -MiServer <mi-name>.<dns-zone>.database.windows.net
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
    [int] $ExpectedDatabaseCount = 28,
    [int] $StabilitySeconds = 15
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($MiServer) -or $MiServer -match '[<>]') { throw 'Set -MiServer to the FQDN of <mi-name>.' }
if (-not $MiCredential) { $MiCredential = Get-Credential -Message 'SQL login for the managed instance' }
if (-not $MiCredential) { throw 'No managed instance credential was supplied. The credential prompt was cancelled or returned nothing.' }
Write-Host "Owner go-ahead switch: $([bool]$OwnerGoAhead). Writes stopped switch: $([bool]$WritesStoppedConfirmed). This check does not fail over."

$sqlAuth = @{}
if ($SqlCredential) { $sqlAuth.Credential = $SqlCredential }
function Invoke-Sql6 { param([string] $Query) Invoke-Sqlcmd -ServerInstance $SqlServer -Database master @sqlAuth -Query $Query -TrustServerCertificate -OutputAs DataRows -QueryTimeout 120 }
function Invoke-Mi { param([string] $Query) Invoke-Sqlcmd -ServerInstance $MiServer -Database master -Credential $MiCredential -Query $Query -TrustServerCertificate -OutputAs DataRows -QueryTimeout 120 }

# Hidden per-database groups on SQL Server, remote rows (is_local = 0), for the AG databases.
$sqlLinkRows = @"
SELECT DB_NAME(drs.database_id) AS database_name, drs.synchronization_state_desc,
       drs.synchronization_health_desc, drs.is_suspended,
       ISNULL(drs.log_send_queue_size, 0) AS log_send_queue_size, ISNULL(drs.redo_queue_size, 0) AS redo_queue_size,
       CONVERT(varchar(40), drs.last_hardened_lsn) AS lsn
FROM sys.dm_hadr_database_replica_states AS drs
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = N'$AvailabilityGroup' AND adc.database_name = DB_NAME(drs.database_id));
"@

$miLinkRows = @"
SELECT db.name AS database_name, drs.synchronization_state_desc, drs.synchronization_health_desc,
       db.state_desc, db.is_read_only, CONVERT(varchar(40), drs.last_hardened_lsn) AS lsn
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1;
"@

# Roles
$role = Invoke-Sql6 @"
SELECT
  (SELECT ags.primary_replica FROM sys.dm_hadr_availability_group_states ags JOIN sys.availability_groups ag ON ag.group_id = ags.group_id WHERE ag.name = N'$AvailabilityGroup') AS ag_primary,
  (SELECT rs.role_desc FROM sys.availability_groups ag JOIN sys.dm_hadr_availability_replica_states rs ON rs.group_id = ag.group_id WHERE ag.name = N'$LinkName' AND ag.is_distributed = 1 AND rs.is_local = 1) AS link_role;
"@
if ($role.ag_primary -ne $SqlServer) { throw "$SqlServer is not the $AvailabilityGroup primary (primary: $($role.ag_primary))." }
if ($role.link_role -ne 'PRIMARY') { throw "$SqlServer is not the link primary (role: $($role.link_role))." }

$replicas = Invoke-Sql6 "SELECT ar.replica_server_name, ars.role_desc, ars.connected_state_desc, ars.synchronization_health_desc FROM sys.availability_replicas ar JOIN sys.availability_groups ag ON ag.group_id = ar.group_id LEFT JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = ar.replica_id WHERE ag.name = N'$LinkName' AND ag.is_distributed = 1;"
$replicas | Format-Table -AutoSize
if (@($replicas).Count -ne 2) { throw "The link shows $(@($replicas).Count) replicas; 2 expected." }
$disconnected = @($replicas | Where-Object { $_.connected_state_desc -ne 'CONNECTED' })
if ($disconnected.Count -gt 0) { throw "Link replica not CONNECTED: $(($disconnected.replica_server_name) -join ', ')." }

# Writes stopped: no user session in an AG3 database
$sessions = Invoke-Sql6 @"
SELECT COUNT(DISTINCT s.session_id) AS user_sessions
FROM sys.dm_exec_sessions s
LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id
WHERE s.is_user_process = 1 AND s.session_id <> @@SPID
  AND COALESCE(r.database_id, s.database_id) IN
      (SELECT d.database_id FROM sys.databases d
       JOIN sys.availability_databases_cluster adc ON adc.database_name = d.name
       JOIN sys.availability_groups ag ON ag.group_id = adc.group_id AND ag.name = N'$AvailabilityGroup');
"@
Write-Host "User sessions in $AvailabilityGroup databases: $($sessions.user_sessions)"
if ([int]$sessions.user_sessions -gt 0) { throw 'User sessions are connected to SQLLabAG3 databases. Writes are not stopped.' }

function Get-LsnState {
    [pscustomobject]@{ Sql = @(Invoke-Sql6 $sqlLinkRows); Mi = @(Invoke-Mi $miLinkRows) }
}

function Test-LsnMatch { param($State)
    if ($State.Sql.Count -ne $ExpectedDatabaseCount) { throw "SQL6 shows $($State.Sql.Count) link database rows in the hidden groups; $ExpectedDatabaseCount expected." }
    if ($State.Mi.Count -ne $ExpectedDatabaseCount) { throw "The MI shows $($State.Mi.Count) local link database rows; $ExpectedDatabaseCount expected." }
    $bad = @($State.Sql | Where-Object { $_.synchronization_health_desc -ne 'HEALTHY' -or [int]$_.is_suspended -eq 1 })
    if ($bad.Count -gt 0) { throw "Not HEALTHY or suspended on SQL6: $(($bad.database_name) -join ', ')" }
    $queued = @($State.Sql | Where-Object { [long]$_.log_send_queue_size -gt 0 -or [long]$_.redo_queue_size -gt 0 })
    if ($queued.Count -gt 0) { throw "Queues not empty on SQL6: $(($queued.database_name) -join ', ')" }
    $miBad = @($State.Mi | Where-Object { $_.synchronization_health_desc -ne 'HEALTHY' })
    if ($miBad.Count -gt 0) { throw "Not HEALTHY on the MI: $(($miBad.database_name) -join ', ')" }
    foreach ($row in $State.Sql) {
        $m = @($State.Mi | Where-Object { $_.database_name -eq $row.database_name })
        if ($m.Count -ne 1) { throw "Database $($row.database_name) found $($m.Count) times on the MI." }
        if ([string]::IsNullOrEmpty([string]$row.lsn) -or [string]::IsNullOrEmpty([string]$m[0].lsn)) { throw "last_hardened_lsn is empty for $($row.database_name)." }
        if ($m[0].lsn -ne $row.lsn) { throw "last_hardened_lsn differs for $($row.database_name): SQL6 $($row.lsn), MI $($m[0].lsn)." }
    }
}

$first = Get-LsnState
Test-LsnMatch $first
Start-Sleep -Seconds $StabilitySeconds
$second = Get-LsnState
Test-LsnMatch $second
foreach ($row in $second.Sql) {
    $prev = $first.Sql | Where-Object { $_.database_name -eq $row.database_name }
    if ($prev.lsn -ne $row.lsn) { throw "last_hardened_lsn for $($row.database_name) changed between reads. Writes may still be running." }
}
$second.Sql | Sort-Object database_name | Format-Table database_name, synchronization_state_desc, synchronization_health_desc, log_send_queue_size, redo_queue_size, lsn -AutoSize
Write-Host "All $ExpectedDatabaseCount databases match on each side and are stable."
Write-Host 'PRE-CHECK PASSED. The failover itself is performed by the SSMS failover wizard.'
