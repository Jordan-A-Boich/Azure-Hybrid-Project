:setvar MasterKeyPassword "<master-key-password>"
-- 03-certificates.sql
-- Certificate trust for the Managed Instance link. Run the parts below on the replica named in each part.
-- Run on SQLLAB-SQL5 and SQLLAB-SQL6 separately. Certificates are local to each instance, so each
-- replica needs its own certificate, the MI certificate and the Azure root certificates.
-- Run in SQLCMD mode (SSMS: Query > SQLCMD Mode, or sqlcmd). Set MasterKeyPassword and CertFolder first.
--
-- Order:
--   A. On SQL5 and on SQL6: database master key (if missing) and the local endpoint certificate.
--   B. On SQL5 and on SQL6: export the local certificate public key to a .cer file.
--   C. Azure: upload the SQL5 and SQL6 public keys to the MI (03-certificates.ps1).
--   D. Azure: save the MI endpoint certificate public key to a file (03-certificates.ps1).
--   E. On SQL5 and on SQL6: import the MI certificate, named exactly as the MI FQDN.
--   F. On SQL5 and on SQL6: import the Azure-trusted root certificates.
--   G. On SQL5 and on SQL6: verify.
--
-- Record in the 00 capture whether the database master key already existed. 07-teardown.sql part D drops it
-- only if this script created it.
-- Re-runnable: every create is guarded with IF NOT EXISTS.
-- This script does not change the endpoint. That is 04-endpoint.sql.
-- Set the managed instance FQDN in part E before running.
-- For the second managed instance, 20-new-mi-prestage.sql replaces parts E and F.

-------------------------------------------------------------------------------
-- A. Database master key and local certificate. Run on SQL5, then on SQL6.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
SET XACT_ABORT ON;
USE master;

-- Set the sqlcmd variable MasterKeyPassword before running, only if no master key exists. Keep it in a safe place.
DECLARE @master_key_password nvarchar(128) = N'$(MasterKeyPassword)';
DECLARE @cert_expiry char(10) = '2028-12-31';   -- future date; rotate the certificate before it expires

IF (@master_key_password = N'$' + N'(MasterKeyPassword)' OR @master_key_password LIKE N'<%')
   AND NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    THROW 50020, 'Set the database master key password before creating the master key.', 1;

IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
BEGIN
    DECLARE @mk nvarchar(400) = N'CREATE MASTER KEY ENCRYPTION BY PASSWORD = ' + QUOTENAME(@master_key_password, '''') + N';';
    EXEC sys.sp_executesql @mk;
    PRINT N'Database master key created in master. Record that this demo created it.';
END
ELSE
    PRINT N'Database master key already exists. Record that it existed before the demo.';

-- Certificate name follows the documented pattern Cert_<server>_endpoint.
DECLARE @cert sysname = N'Cert_' + @@SERVERNAME + N'_endpoint';
IF @cert LIKE N'%\%'
    THROW 50021, 'The certificate name contains a backslash, which is not allowed.', 1;

IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = @cert)
BEGIN
    DECLARE @create nvarchar(max) =
        N'CREATE CERTIFICATE ' + QUOTENAME(@cert) +
        N' WITH SUBJECT = ' + QUOTENAME(N'Certificate for ' + @cert, '''') +
        N', EXPIRY_DATE = ' + QUOTENAME(@cert_expiry, '''') + N';';
    EXEC sys.sp_executesql @create;
    PRINT N'Certificate ' + @cert + N' created.';
END
ELSE
    PRINT N'Certificate ' + @cert + N' already exists.';

SELECT @@SERVERNAME AS server_name, name, subject, expiry_date, pvt_key_encryption_type_desc
FROM sys.certificates
WHERE name = @cert;
GO

-------------------------------------------------------------------------------
:setvar CertFolder "<scripts-folder>"
-- B. Export the public key. Run on SQL5, then on SQL6.
-- The SQL Server service account needs write access to the folder.
-- BACKUP CERTIFICATE fails if the .cer file already exists. Before a re-run, remove or rename
-- the old .cer file for this replica.
-- Copy the two .cer files to the machine that runs 03-certificates.ps1.
-------------------------------------------------------------------------------
USE master;
IF N'$(CertFolder)' LIKE N'<%' OR N'$(CertFolder)' = N'$' + N'(CertFolder)'
    THROW 50023, 'Set the sqlcmd variable CertFolder to the folder that holds the certificate files.', 1;
DECLARE @cert2 sysname = N'Cert_' + @@SERVERNAME + N'_endpoint';
DECLARE @file nvarchar(400) = N'$(CertFolder)\' + @cert2 + N'.cer';
DECLARE @backup nvarchar(max) = N'BACKUP CERTIFICATE ' + QUOTENAME(@cert2) + N' TO FILE = ' + QUOTENAME(@file, '''') + N';';
EXEC sys.sp_executesql @backup;

-- The same public key as binary, if copying a hex value is preferred.
SELECT @@SERVERNAME AS server_name, @cert2 AS certificate_name, @file AS exported_file,
       CERTENCODED(CERT_ID(@cert2)) AS public_key;
GO

-------------------------------------------------------------------------------
-- C and D run in Azure PowerShell: see 03-certificates.ps1.
--   C uploads <scripts-folder>\Cert_SQLLAB-SQL5_endpoint.cer and <scripts-folder>\Cert_SQLLAB-SQL6_endpoint.cer to the MI.
--   D saves the MI endpoint certificate as <scripts-folder>\<mi-name>.<dns-zone>.database.windows.net.cer.
-- Download the Azure root certificates to <scripts-folder>\roots on SQL5 and SQL6:
--   DigiCert Global Root G2 and Microsoft RSA Root Certificate Authority 2017 at minimum.
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- E. Import the MI certificate. Run on SQL5, then on SQL6.
-- The certificate name must be the MI FQDN. The link does not work with another name.
-------------------------------------------------------------------------------
USE master;
-- Managed instance settings
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
IF N'$(CertFolder)' LIKE N'<%' OR N'$(CertFolder)' = N'$' + N'(CertFolder)'
    THROW 50023, 'Set the sqlcmd variable CertFolder to the folder that holds the certificate files.', 1;
DECLARE @mi_cert_file nvarchar(400) = N'$(CertFolder)\' + @mi_fqdn + N'.cer';

IF @mi_fqdn LIKE N'<%'
    THROW 50022, 'Set the managed instance FQDN.', 1;

IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = @mi_fqdn)
BEGIN
    DECLARE @imp nvarchar(max) = N'CREATE CERTIFICATE ' + QUOTENAME(@mi_fqdn) +
                                 N' FROM FILE = ' + QUOTENAME(@mi_cert_file, '''') + N';';
    EXEC sys.sp_executesql @imp;
    PRINT N'MI certificate imported.';
END
ELSE
    PRINT N'MI certificate already present.';
GO

-------------------------------------------------------------------------------
-- F. Import the Azure-trusted root certificates. Run on SQL5, then on SQL6.
-- Add a row for each root certificate file placed in <scripts-folder>\roots.
-------------------------------------------------------------------------------
USE master;
IF N'$(CertFolder)' LIKE N'<%' OR N'$(CertFolder)' = N'$' + N'(CertFolder)'
    THROW 50023, 'Set the sqlcmd variable CertFolder to the folder that holds the certificate files.', 1;
DECLARE @roots TABLE (cert_name sysname NOT NULL, file_path nvarchar(400) NOT NULL);
INSERT INTO @roots (cert_name, file_path) VALUES
    (N'DigiCert Global Root G2', N'$(CertFolder)\roots\DigiCertGlobalRootG2.crt'),
    (N'Microsoft RSA Root Certificate Authority 2017', N'$(CertFolder)\roots\Microsoft RSA Root Certificate Authority 2017.crt');

DECLARE @rname sysname, @rpath nvarchar(400), @rsql nvarchar(max), @certid int;
DECLARE @done TABLE (cert_name sysname NOT NULL);
WHILE (SELECT COUNT(*) FROM @roots) > (SELECT COUNT(*) FROM @done)
BEGIN
    SELECT TOP (1) @rname = r.cert_name, @rpath = r.file_path
    FROM @roots AS r
    WHERE NOT EXISTS (SELECT 1 FROM @done AS d WHERE d.cert_name = r.cert_name)
    ORDER BY r.cert_name;

    IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = @rname)
    BEGIN
        SET @rsql = N'CREATE CERTIFICATE ' + QUOTENAME(@rname) + N' FROM FILE = ' + QUOTENAME(@rpath, '''') + N';';
        EXEC sys.sp_executesql @rsql;
        SELECT @certid = CERT_ID(@rname);
        EXEC sys.sp_certificate_add_issuer @certid, N'*.database.windows.net';
        PRINT N'Root certificate ' + @rname + N' imported.';
    END
    ELSE
        PRINT N'Root certificate ' + @rname + N' already present.';

    INSERT INTO @done VALUES (@rname);
END;
GO

-------------------------------------------------------------------------------
-- G. Verify. Run on SQL5, then on SQL6.
-- Expect: the local Cert_<server>_endpoint certificate, the MI FQDN certificate, and the root certificates.
-------------------------------------------------------------------------------
USE master;
SELECT @@SERVERNAME AS server_name, name, subject, issuer_name, expiry_date, pvt_key_encryption_type_desc
FROM sys.certificates
ORDER BY name;

SELECT @@SERVERNAME AS server_name,
       CASE WHEN EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
            THEN 1 ELSE 0 END AS master_key_exists;
GO
