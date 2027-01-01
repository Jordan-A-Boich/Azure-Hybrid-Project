<#
05-create-link.ps1
Creates the managed instance side of the multiple-database link with New-AzSqlInstanceLink.
Run after 05-create-link.sql has created the distributed AG on the SQLLabAG3 primary.
Requires Az 16.3.0 or later and Az.Sql 7.1.0 or later, after Connect-AzAccount.

-PartnerEndpoint is the SQL Server AG listener IP and the mirroring endpoint port (192.168.100.58:5022),
not the MI address. The MI reaches the current primary through the listener.

-Database must list every database in SQLLabAG3. If -Database is omitted, the list is read from
-SqlServer with Invoke-Sqlcmd (SqlServer module), using Windows authentication.

Failover to the MI needs the owner's explicit OK. This script does not fail anything over.

Example:
  .\05-create-link.ps1 -ResourceGroup <resource-group> -ManagedInstance <mi-name> -SqlServer SQLLAB-SQL6
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $ResourceGroup,
    [Parameter(Mandatory)]
    [string] $ManagedInstance,
    [string] $LinkName = 'sqllabag3-mi-link',
    [string] $SqlAvailabilityGroup = 'SQLLabAG3',
    [string] $MiAvailabilityGroup = 'sqllabag3-mi-link_MI',
    [string] $ListenerEndpoint = 'TCP://192.168.100.58:5022',
    [string[]] $Database,
    [string] $SqlServer = '192.168.100.58,1433',
    [int] $ExpectedDatabaseCount = 28
)

$ErrorActionPreference = 'Stop'

if ($LinkName -cne $LinkName.ToLower() -or $LinkName.StartsWith('-') -or $LinkName.EndsWith('-')) {
    throw 'The link name must use lowercase letters, and cannot start or end with a hyphen.'
}

if (-not $Database -or $Database.Count -eq 0) {
    $q = @"
SET NOCOUNT ON;
SELECT adc.database_name
FROM sys.availability_databases_cluster AS adc
JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
WHERE ag.name = N'$SqlAvailabilityGroup'
ORDER BY adc.database_name;
"@
    $Database = @(Invoke-Sqlcmd -ServerInstance $SqlServer -Database master -Query $q -TrustServerCertificate | ForEach-Object { $_.database_name })
}

if ($Database.Count -ne $ExpectedDatabaseCount) {
    throw "The database list has $($Database.Count) names; $ExpectedDatabaseCount were expected."
}

$existing = Get-AzSqlInstanceLink -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -eq $LinkName }
if ($existing) {
    Write-Host "Link $LinkName already exists on $ManagedInstance. No change."
    $existing | Format-List Name, LinkMode, InstanceLinkRole, PartnerLinkRole, ReplicationMode, FailoverMode, SeedingMode
    return
}

Write-Host "Creating link $LinkName with $($Database.Count) databases, partner endpoint $ListenerEndpoint."
New-AzSqlInstanceLink -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -Name $LinkName -PartnerAvailabilityGroupName $SqlAvailabilityGroup -InstanceAvailabilityGroupName $MiAvailabilityGroup -Database $Database -PartnerEndpoint $ListenerEndpoint -InstanceLinkRole 'Secondary' -FailoverMode 'Manual' -SeedingMode 'Automatic' -LinkMode 'MultiDatabase'

Get-AzSqlInstanceLink -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -Name $LinkName |
    Format-List Name, LinkMode, InstanceLinkRole, PartnerLinkRole, ReplicationMode, FailoverMode, SeedingMode, PartnerEndpoint
