<#
03-certificates.ps1
Azure side of the certificate exchange for the Managed Instance link.

  -Action UploadSqlCerts   Uploads the SQL5 and SQL6 public certificates to the MI as server trust certificates.
  -Action GetMiCert        Saves the MI endpoint certificate public key to a .cer file for import on SQL5 and SQL6.
  -Action List             Lists the server trust certificates on the MI.
  -Action RemoveSqlCerts   Removes the uploaded SQL Server certificates from the MI (teardown, only if the MI is kept).
                           To remove all server trust certificates from dedicated demo instances, use 07-teardown.ps1 -Action RemoveSqlCerts -DedicatedDemoInstance.

Run from a machine with Az.Sql 7.1.0 or later, after Connect-AzAccount.
Upload the certificates of every replica, not only the primary, so the link keeps working after a local AG failover.
Uploads run one at a time; each upload must finish before the next starts.

Example:
  .\03-certificates.ps1 -Action UploadSqlCerts -ResourceGroup <resource-group> -ManagedInstance <mi-name> -SqlCertificatePath .\Cert_SQLLAB-SQL5_endpoint.cer, .\Cert_SQLLAB-SQL6_endpoint.cer
  .\03-certificates.ps1 -Action GetMiCert -ResourceGroup <resource-group> -ManagedInstance <mi-name> -ManagedInstanceFqdn <mi-name>.<dns-zone>.database.windows.net -OutputFolder .
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('UploadSqlCerts', 'GetMiCert', 'List', 'RemoveSqlCerts')]
    [string] $Action,

    [Parameter(Mandatory)]
    [string] $ResourceGroup,

    [Parameter(Mandatory)]
    [string] $ManagedInstance,

    [string[]] $SqlCertificatePath,

    [string] $ManagedInstanceFqdn,

    [string] $OutputFolder = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'

function ConvertTo-Hex {
    param([byte[]] $Bytes)
    '0x' + (($Bytes | ForEach-Object { $_.ToString('X2') }) -join '')
}

function ConvertFrom-Hex {
    param([string] $Hex)
    $h = $Hex.Trim()
    if ($h.StartsWith('0x')) { $h = $h.Substring(2) }
    $h = $h -replace '\s', ''
    $bytes = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }
    return $bytes
}

switch ($Action) {
    'UploadSqlCerts' {
        if (-not $SqlCertificatePath) { throw 'Pass -SqlCertificatePath with the exported .cer files from SQL5 and SQL6.' }
        foreach ($path in $SqlCertificatePath) {
            if (-not (Test-Path -LiteralPath $path)) { throw "File not found: $path" }
            $name = [IO.Path]::GetFileNameWithoutExtension($path)
            $hex = ConvertTo-Hex ([IO.File]::ReadAllBytes($path))
            $existing = Get-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq $name }
            if ($existing) {
                Write-Host "Server trust certificate $name already exists on $ManagedInstance."
                continue
            }
            New-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -Name $name -PublicKey $hex | Out-Null
            Write-Host "Uploaded $name to $ManagedInstance."
        }
    }
    'GetMiCert' {
        if ([string]::IsNullOrWhiteSpace($ManagedInstanceFqdn) -or $ManagedInstanceFqdn -match '[<>]') { throw 'Pass -ManagedInstanceFqdn. The certificate imported on SQL Server must be named exactly as the MI FQDN.' }
        if (-not (Test-Path -LiteralPath $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder | Out-Null }
        $cert = Get-AzSqlInstanceEndpointCertificate -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -EndpointType 'DATABASE_MIRRORING'
        $out = Join-Path $OutputFolder ($ManagedInstanceFqdn + '.cer')
        [IO.File]::WriteAllBytes($out, (ConvertFrom-Hex $cert.PublicKey))
        Write-Host "Saved the MI endpoint certificate to $out. Copy it to SQL5 and SQL6 and run part E of 03-certificates.sql."
    }
    'List' {
        Get-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance |
            Select-Object Name, Thumbprint
    }
    'RemoveSqlCerts' {
        if (-not $SqlCertificatePath) { throw 'Pass -SqlCertificatePath to identify the certificates to remove.' }
        foreach ($path in $SqlCertificatePath) {
            $name = [IO.Path]::GetFileNameWithoutExtension($path)
            $existing = Get-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq $name }
            if ($existing) {
                Remove-AzSqlInstanceServerTrustCertificate -ResourceGroupName $ResourceGroup -InstanceName $ManagedInstance -Name $name
                Write-Host "Removed $name from $ManagedInstance."
            }
            else { Write-Host "$name is not present on $ManagedInstance." }
        }
    }
}
