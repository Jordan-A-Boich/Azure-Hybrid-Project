<#
07-teardown.ps1
Azure side of the link teardown.

  -Action RemoveLink      Removes the link on every managed instance in -ManagedInstance (Remove-AzSqlInstanceLink). Run this before
                          dropping the distributed AG on SQL Server (07-teardown.sql part A).
  -Action ShowLink        Shows the link on each managed instance, if it still exists.
  -Action RemoveSqlCerts  Removes all server trust certificates from each listed dedicated demo managed
                          instances, one at a time, and verifies that none remain.
  -Action RemoveDns       Removes the temporary hosts entries of the demo managed instances from SQL5,
                          SQL6 and the laptop, and any conditional forwarder created for this demo. Run on the laptop
                          in elevated PowerShell. Use 00-hosts-dns.ps1 -Action Remove -Local
                          on each host if PowerShell remoting is unavailable.
                          Specify -Fqdn to remove all marked hosts entries and the conditional forwarder for that FQDN.
                          Specify both -Fqdn and -Ip to remove the hosts entry of only one managed instance.
  -Action ShowVirtualCluster
                          Read-only. Run after every managed instance in -ManagedInstance is deleted and before
                          the subnet in -SubnetId is deleted. Does not delete anything in the network
                          resource group.

Azure actions apply to every instance in -ManagedInstance. Pass every managed instance used by
the demo. Pass one name to limit an action to that instance. Instances that were already
deleted are skipped after confirming they are absent from the resource group.

Before running RemoveLink:
  - SQL Server must be the primary of the link. If the MI is the primary, fail back first (10-failback),
    with the owner's explicit OK.
  - Removing the link makes the MI copies independent read-write databases. They are deleted with the MI.

Example:
  .\07-teardown.ps1 -Action RemoveLink -ResourceGroup <resource-group> -ManagedInstance <mi-name>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('RemoveLink', 'ShowLink', 'RemoveSqlCerts', 'RemoveDns', 'ShowVirtualCluster')]
    [string] $Action,

    [string] $ResourceGroup,
    [ValidateNotNullOrEmpty()]
    [string[]] $ManagedInstance,
    [string] $LinkName = 'sqllabag3-mi-link',
    [pscredential] $RemoteCredential,
    [string] $BaselineFolder = (Join-Path $PSScriptRoot 'capture\before'),
    [string] $Fqdn,
    [string] $Ip,
    [string] $SubnetId,
    [string] $VirtualClusterResourceGroup,
    [string[]] $DedicatedDemoInstance
)

$ErrorActionPreference = 'Stop'

if ($Action -ne 'RemoveDns') {
    if ([string]::IsNullOrWhiteSpace($ResourceGroup) -or $ResourceGroup -match '[<>]') { throw 'Set -ResourceGroup to the resource group of the managed instance.' }
    if (-not $ManagedInstance -or @($ManagedInstance | Where-Object { [string]::IsNullOrWhiteSpace($_) -or $_ -match '[<>]' }).Count -gt 0) {
        throw 'Set -ManagedInstance to the name of each managed instance used by the demo.'
    }
}

if ($Action -eq 'RemoveDns') {
    $dnsOptions = @{ BaselineFolder = $BaselineFolder }
    if ($RemoteCredential) { $dnsOptions.RemoteCredential = $RemoteCredential }
    if ([string]::IsNullOrWhiteSpace($Fqdn) -or $Fqdn -match '[<>]' -or -not $Fqdn.Contains('.')) {
        throw 'Pass -Fqdn with the managed instance FQDN, <mi-name>.<dns-zone>.database.windows.net.'
    }
    if ($PSBoundParameters.ContainsKey('Ip')) {
        if ([string]::IsNullOrWhiteSpace($Ip)) { throw 'Specify both -Fqdn and -Ip to remove one managed instance entry.' }
        $dnsOptions.Fqdn = $Fqdn
        $dnsOptions.Ip = $Ip
    }
    else {
        $dnsOptions.AllEntries = $true
        $dnsOptions.Fqdn = $Fqdn
    }
    & (Join-Path $PSScriptRoot '00-hosts-dns.ps1') -Action Remove @dnsOptions
    return
}

if ($Action -eq 'ShowVirtualCluster') {
    if ([string]::IsNullOrWhiteSpace($SubnetId) -or $SubnetId -match '[<>]' -or -not $SubnetId.StartsWith('/subscriptions/') -or $SubnetId -notlike '*/virtualNetworks/*/subnets/*') {
        throw 'Set -SubnetId to the full resource ID of the managed instance subnet. Do not delete the subnet.'
    }
    if ($PSBoundParameters.ContainsKey('VirtualClusterResourceGroup') -and ([string]::IsNullOrWhiteSpace($VirtualClusterResourceGroup) -or $VirtualClusterResourceGroup -match '[<>]')) { throw 'Set -VirtualClusterResourceGroup or leave it out.' }
    $context = Get-AzContext
    if (-not $context -or -not $context.Subscription) { throw 'No Azure subscription is selected. Do not delete the subnet.' }
    $subnetSubscription = $SubnetId.Split('/')[2]
    $currentSubscription = [string]$context.Subscription.Id
    if (-not $subnetSubscription -or -not $currentSubscription -or $subnetSubscription -ne $currentSubscription) {
        throw 'The subscription in -SubnetId does not match the current Azure subscription. Switch to the subscription that contains the subnet and run this check again. Do not delete the subnet.'
    }
    $instances = @(Get-AzSqlInstance -ResourceGroupName $ResourceGroup -ErrorAction SilentlyContinue -ErrorVariable instanceErrors)
    foreach ($e in $instanceErrors) {
        if ([string]$e -notmatch 'NotFound|not found|does not exist|404') {
            throw "Could not check whether the demo managed instances were deleted. Do not delete the subnet. $e"
        }
    }
    $stillPresent = @($instances | Where-Object { $ManagedInstance -contains $_.Name } | ForEach-Object { $_.Name })
    if ($stillPresent.Count -gt 0) {
        throw "$($stillPresent -join ', ') still exists in $ResourceGroup. Wait until every demo managed instance is deleted."
    }

    # List the whole subscription so a cluster on this subnet is found in any resource group.
    $clusters = @(Get-AzSqlVirtualCluster -ErrorAction Stop)
    $remaining = @($clusters | Where-Object { [string]$_.SubnetId -eq $SubnetId })
    if ($VirtualClusterResourceGroup) {
        $core = @(Get-AzSqlVirtualCluster -ResourceGroupName $VirtualClusterResourceGroup -ErrorAction Stop)
        $remaining += @($core | Where-Object { [string]$_.SubnetId -eq $SubnetId })
    }

    if ($remaining.Count -gt 0) {
        $remaining | Select-Object -Property VirtualClusterName, SubnetId -Unique | Format-Table -AutoSize
        throw 'The virtual cluster still exists. Wait and run this check again. Do not delete the subnet and do not delete anything in the network resource group as part of this check.'
    }
    Write-Host "No virtual cluster uses $SubnetId. The subnet can now be removed."
    return
}

$existingInstances = @(Get-AzSqlInstance -ResourceGroupName $ResourceGroup -ErrorAction Stop)
$present = @()
foreach ($instance in $ManagedInstance) {
    if (@($existingInstances | Where-Object { $_.Name -eq $instance }).Count -eq 0) {
        Write-Host "$instance does not exist in $ResourceGroup. Nothing to remove on that instance."
    }
    else { $present += $instance }
}

if ($Action -eq 'RemoveSqlCerts') {
    foreach ($instance in $present) {
        if ([string]::IsNullOrWhiteSpace($instance) -or $instance -match '[<>]' -or $instance -notin @($DedicatedDemoInstance)) {
            throw "Refusing to remove all server trust certificates from $instance because it is not one of the demo managed instances. Use 03-certificates.ps1 -Action RemoveSqlCerts for selected certificates."
        }
    }
    foreach ($instance in $present) {
        $certs = @(Get-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $instance -ErrorAction Stop)
        if ($certs.Count -eq 0) {
            Write-Host "No server trust certificates are present on $instance."
            continue
        }
        foreach ($cert in $certs) {
            Remove-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $instance -Name $cert.Name -ErrorAction Stop
            Write-Host "Removed server trust certificate $($cert.Name) from $instance."
        }
        $left = @(Get-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $instance -ErrorAction Stop)
        if ($left.Count -gt 0) {
            $leftNames = ($left | ForEach-Object { $_.Name }) -join ', '
            throw "Server trust certificates remain on $instance : $leftNames"
        }
        Write-Host "No server trust certificates remain on $instance."
    }
    return
}

# Read every link first. Do not remove any link if a managed instance is the primary.
$links = @()
foreach ($instance in $present) {
    $linkErrors = @()
    $found = @(Get-AzSqlInstanceLink -ResourceGroupName $ResourceGroup -InstanceName $instance -ErrorAction SilentlyContinue -ErrorVariable linkErrors |
        Where-Object { $_.Name -eq $LinkName })

    # Treat the link as absent only if Azure reports that the link was not found.
    foreach ($e in $linkErrors) {
        if ([string]$e -notmatch 'NotFound|not found|does not exist|404') {
            throw "Could not read the links on $instance. Do not drop the distributed AG. $e"
        }
    }
    if ($found.Count -eq 0) {
        if ($Action -eq 'ShowLink') { Write-Host "Link $LinkName is not present on $instance." }
        else { Write-Host "Link $LinkName is not present on $instance. Nothing to remove." }
        continue
    }
    foreach ($link in $found) {
        if ($Action -eq 'ShowLink') {
            Write-Host "Managed instance: $instance"
            $link | Format-List Name, LinkMode, InstanceLinkRole, PartnerLinkRole, ReplicationMode, FailoverMode
        }
        else {
            if ($link.InstanceLinkRole -eq 'Primary') {
                throw "$instance is the primary of the link. Fail back to SQL Server first, with the owner's OK."
            }
            $links += [pscustomobject]@{ Instance = $instance; Link = $link }
        }
    }
}

if ($Action -eq 'ShowLink') { return }

foreach ($item in $links) {
    Remove-AzSqlInstanceLink -ResourceGroupName $ResourceGroup -InstanceName $item.Instance -Name $LinkName -Force
    Write-Host "Link $LinkName removal requested on $($item.Instance). Run -Action ShowLink to confirm it is gone. Then drop the distributed AG on the SQL Server primary."
}
