-- 07-teardown.sql
-- Exact reverse of the link setup. Valid whether or not the link was failed over and back,
-- as long as SQL Server is the primary again before it starts.
--
-- Order:
--   1. If the MI is the primary, fail back to SQL Server first (10-failback), with the owner's OK.
--      Do not delete the MI while it is the primary.
--   2. Remove the link on every managed instance used by the demo: 07-teardown.ps1 -Action RemoveLink.
--   3. On the SQLLabAG3 primary: drop the distributed AG for the link (part A).
--   4. On SQL5 and SQL6: restore the endpoint authentication captured before the link (part B).
--   5. On SQL5 and SQL6: drop the MI certificates, the local link certificate, and any root
--      certificates that were imported for the link (part C). Drop the database master key only
--      if 03-certificates.sql created it (part D).
--   6. On SQL5 and SQL6: EXEC sys.sp_multidb_milink 0; (part E), after every link is gone.
--   7. Remove the uploaded SQL Server trust certificates from every managed instance used by the demo:
--      07-teardown.ps1 -Action RemoveSqlCerts. An instance that was already deleted is skipped.
--   8. Run 07-teardown.ps1 -Action RemoveDns on the laptop, in elevated PowerShell, to remove the
--      temporary hosts entries of the demo managed instances from SQL5, SQL6 and the laptop.
--      Also run part G on SQLLAB-SQL6 to re-enable the log backup job.
--   9. Run 08-compare-after, including the hosts files and DNS forwarders.
--  10. Azure side: after deleting every managed instance used by the demo, confirm the
--      virtual cluster on the managed instance subnet is gone with 07-teardown.ps1 -Action ShowVirtualCluster,
--      before deleting that subnet. This check only reads resources.
--
-- If a saved copy of the MI credential was kept for the demo, delete it when no further connection
-- to the MI is needed.

-- The endpoint is restored before the certificates are dropped, because a certificate that an
-- endpoint uses cannot be dropped.
-- Do not drop SQLLabAG3 or any database. Do not recreate DAGTEST-PERFILE.
-- Re-runnable: every drop is guarded.
-- Run part A through the SQLLabAG3 listener 192.168.100.58,1433 (current primary).
-- Run parts B to E on SQL5 and on SQL6 directly, because endpoints, certificates, the master key
-- and the link mode are instance-specific.

-------------------------------------------------------------------------------
-- A. Drop the distributed AG for the link. Run on the SQLLabAG3 primary.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
SET XACT_ABORT ON;
USE master;

DECLARE @link sysname = N'sqllabag3-mi-link';
-- Before changing this to 1, run in Azure PowerShell:
--   .\07-teardown.ps1 -Action ShowLink -ResourceGroup <resource-group> -ManagedInstance <mi-name>
-- For each managed instance it must print: Link sqllabag3-mi-link is not present on <managed instance>.
-- If the MI was already deleted, confirm that the MI no longer exists instead.
DECLARE @mi_link_removed_confirmed bit = 0;

IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @link AND is_distributed = 1)
   AND ISNULL(@mi_link_removed_confirmed, 0) <> 1
    THROW 50067, 'Confirm in Azure that the MI side of the link is removed (07-teardown.ps1 -Action ShowLink), then set @mi_link_removed_confirmed = 1.', 1;

-- The MI side must already be removed. If the link role on this instance is SECONDARY, the MI is
-- still the primary: stop and fail back first.
IF EXISTS
(
    SELECT 1
    FROM sys.availability_groups AS ag
    JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
    WHERE ag.name = @link AND rs.is_local = 1 AND rs.role_desc = N'SECONDARY'
)
AND EXISTS
(
    SELECT 1
    FROM sys.availability_groups AS ag
    JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
    WHERE ag.name = @link AND rs.is_local = 0 AND rs.role_desc = N'PRIMARY'
)
    THROW 50060, 'The managed instance is the primary of the link. Fail back to SQL Server first, with the owner''s OK.', 1;

IF EXISTS
(
    SELECT 1
    FROM sys.availability_groups AS ag
    JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
    WHERE ag.name = @link AND rs.is_local = 0 AND rs.connected_state_desc = N'CONNECTED'
)
    THROW 50068, 'The remote replica of the link is still connected. Check the MI side before dropping the distributed AG.', 1;

IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @link AND is_distributed = 1)
BEGIN
    DECLARE @drop nvarchar(max) = N'DROP AVAILABILITY GROUP ' + QUOTENAME(@link) + N';';
    EXEC sys.sp_executesql @drop;
    PRINT N'Distributed AG ' + @link + N' dropped.';
END
ELSE
    PRINT N'Distributed AG ' + @link + N' is not present.';

SELECT @@SERVERNAME AS server_name, name, is_distributed FROM sys.availability_groups ORDER BY name;
GO

-------------------------------------------------------------------------------
-- A2. Secondary replica only, after part A ran on the primary.
-- Connect directly to SQLLAB-SQL5 (or the other replica if SQL5 was the primary), because this
-- checks the metadata on that specific secondary. Drops only the link's distributed AG if it remains.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
SET XACT_ABORT ON;
USE master;

DECLARE @mi_link_removed_confirmed_secondary bit = 0;   -- set to 1 only after the same Azure ShowLink check as part A

SELECT @@SERVERNAME AS server_name, name, is_distributed
FROM sys.availability_groups
WHERE name = N'sqllabag3-mi-link' AND is_distributed = 1;

IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'sqllabag3-mi-link' AND is_distributed = 1)
BEGIN
    IF ISNULL(@mi_link_removed_confirmed_secondary, 0) <> 1
        THROW 50069, 'Confirm in Azure that the MI side of the link is removed, then set @mi_link_removed_confirmed_secondary = 1.', 1;

    DROP AVAILABILITY GROUP [sqllabag3-mi-link];
    PRINT N'Remaining distributed AG sqllabag3-mi-link dropped on this replica.';
END
ELSE
    PRINT N'Distributed AG sqllabag3-mi-link is not present on this replica.';
GO

-------------------------------------------------------------------------------
-- B. Restore the endpoint. Run on SQL5, then on SQL6.
-- Set the values from result set 07 of the 00 capture. As last recorded: NEGOTIATE, AES.
-------------------------------------------------------------------------------
USE master;
DECLARE @endpoint sysname = N'Hadr_endpoint';
DECLARE @original_auth nvarchar(60) = N'NEGOTIATE';   -- connection_auth_desc from the 00 capture
DECLARE @original_algo nvarchar(60) = N'AES';         -- encryption_algorithm_desc from the 00 capture

DECLARE @auth_clause nvarchar(200) =
    CASE @original_auth
        WHEN N'NEGOTIATE' THEN N'WINDOWS NEGOTIATE'
        WHEN N'NTLM' THEN N'WINDOWS NTLM'
        WHEN N'KERBEROS' THEN N'WINDOWS KERBEROS'
        ELSE NULL
    END;
IF @auth_clause IS NULL
    THROW 50061, 'The original endpoint authentication is not a Windows-only value. Restore it by hand from the 00 capture.', 1;
IF @original_algo <> N'AES'
    THROW 50062, 'The original encryption algorithm is not AES. Restore it by hand from the 00 capture.', 1;

DECLARE @cur_auth nvarchar(60), @cur_cert int;
SELECT @cur_auth = connection_auth_desc, @cur_cert = certificate_id
FROM sys.database_mirroring_endpoints WHERE name = @endpoint;

IF @cur_auth = @original_auth AND ISNULL(@cur_cert, 0) = 0
    PRINT N'Endpoint already matches the captured authentication.';
ELSE
BEGIN
    DECLARE @alter nvarchar(max) =
        N'ALTER ENDPOINT ' + QUOTENAME(@endpoint) + N'
          FOR DATABASE_MIRRORING (
              AUTHENTICATION = ' + @auth_clause + N',
              ENCRYPTION = REQUIRED ALGORITHM ' + @original_algo + N'
          );';
    EXEC sys.sp_executesql @alter;
    PRINT N'Endpoint restored.';
END;

SELECT @@SERVERNAME AS server_name, e.name, e.state_desc, te.port, e.connection_auth_desc,
       e.certificate_id, e.is_encryption_enabled, e.encryption_algorithm_desc
FROM sys.database_mirroring_endpoints AS e
LEFT JOIN sys.tcp_endpoints AS te ON te.endpoint_id = e.endpoint_id;
GO

-------------------------------------------------------------------------------
-- C. Drop link certificates. Run on SQL5, then on SQL6.
-- Compare the current certificates with result set 09 of this replica's 00 capture before setting
-- @drop_roots. Set @drop_roots = 1 only if neither root certificate was present in the 00 capture.
-- If one root was already present, remove that root from the list below before running this part.
-- The result at the end lists the remaining certificates, including any the SSMS wizard created
-- under another name. Compare them with result set 09. Drop an extra certificate only after
-- confirming it was created for this link and no endpoint uses it.
-------------------------------------------------------------------------------
USE master;
-- Managed instance settings. Replace both placeholders before running this part.
-- Set @old_mi_fqdn to NULL if the demo used only one managed instance.
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @old_mi_fqdn sysname = N'<previous-mi-name>.<dns-zone>.database.windows.net';
DECLARE @local_cert sysname = N'Cert_' + @@SERVERNAME + N'_endpoint';
DECLARE @drop_roots bit = 0;

IF @mi_fqdn IS NULL OR @mi_fqdn LIKE N'%[<>]%' OR CHARINDEX(N'.', @mi_fqdn) = 0
    THROW 50063, 'Set the managed instance FQDN.', 1;
IF @old_mi_fqdn IS NOT NULL AND (@old_mi_fqdn LIKE N'%[<>]%' OR CHARINDEX(N'.', @old_mi_fqdn) = 0)
    THROW 50063, 'Set the earlier managed instance FQDN, or set @old_mi_fqdn to NULL if there was none.', 1;

DECLARE @certs TABLE (name sysname NOT NULL PRIMARY KEY);
INSERT INTO @certs (name)
SELECT v.name
FROM
(
    SELECT @mi_fqdn AS name WHERE @mi_fqdn IS NOT NULL AND @mi_fqdn NOT LIKE N'<%'
    UNION
    SELECT @old_mi_fqdn WHERE @old_mi_fqdn IS NOT NULL
    UNION
    SELECT @local_cert
) AS v;

IF EXISTS (SELECT 1 FROM sys.database_mirroring_endpoints AS e
           WHERE e.certificate_id <> 0
             AND e.certificate_id IN (SELECT c.certificate_id FROM sys.certificates AS c JOIN @certs AS x ON x.name = c.name))
    THROW 50064, 'An endpoint still uses a link certificate. Restore the endpoint first (part B).', 1;

IF @drop_roots = 1
    INSERT INTO @certs VALUES (N'DigiCert Global Root G2'), (N'Microsoft RSA Root Certificate Authority 2017');

DECLARE @c sysname, @d nvarchar(max);
DECLARE @dropped TABLE (name sysname NOT NULL);
WHILE (SELECT COUNT(*) FROM @certs) > (SELECT COUNT(*) FROM @dropped)
BEGIN
    SELECT TOP (1) @c = c.name FROM @certs AS c
    WHERE NOT EXISTS (SELECT 1 FROM @dropped AS x WHERE x.name = c.name)
    ORDER BY c.name;

    IF EXISTS (SELECT 1 FROM sys.certificates WHERE name = @c)
    BEGIN
        SET @d = N'DROP CERTIFICATE ' + QUOTENAME(@c) + N';';
        EXEC sys.sp_executesql @d;
        PRINT N'Dropped certificate ' + @c + N'.';
    END
    ELSE
        PRINT N'Certificate ' + @c + N' is not present.';

    INSERT INTO @dropped VALUES (@c);
END;

SELECT @@SERVERNAME AS server_name, name, subject, expiry_date FROM sys.certificates ORDER BY name;
GO

-------------------------------------------------------------------------------
-- D. Database master key. Run on SQL5, then on SQL6.
-- Check result set 10 of this replica's own 00 capture before changing the flag.
-- Set @drop_master_key = 1 only if result set 10 of the 00 capture shows the master key did not
-- exist before 03-certificates.sql or the demo created it. Leave it if it existed before.
-- If this demo created the master key, set the flag to 1 after part C has dropped every certificate
-- the wizard created.
-------------------------------------------------------------------------------
USE master;
DECLARE @drop_master_key bit = 0;
IF @drop_master_key = 1
BEGIN
    IF EXISTS (SELECT 1 FROM sys.certificates WHERE pvt_key_encryption_type = 'MK')
        THROW 50065, 'Certificates encrypted by the master key still exist. Drop them first.', 1;
    IF EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    BEGIN
        DROP MASTER KEY;
        PRINT N'Database master key dropped.';
    END
END
ELSE
    PRINT N'Database master key left as it is.';
GO

-------------------------------------------------------------------------------
-- E. Turn multiple-database link mode off. Run on SQL5, then on SQL6, after every link is gone.
-------------------------------------------------------------------------------
USE master;
IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE is_distributed = 1)
    THROW 50066, 'A distributed AG is still present. Remove all links before disabling the mode.', 1;

IF OBJECT_ID(N'sys.sp_multidb_milink') IS NOT NULL
BEGIN
    EXEC sys.sp_multidb_milink 0;
    CREATE TABLE #mode (multidb_milink int);
    INSERT INTO #mode EXEC sys.sp_multidb_milink;
    SELECT @@SERVERNAME AS server_name, multidb_milink AS mode_after FROM #mode;   -- expect 0
END
GO

-------------------------------------------------------------------------------
-- F. Trace flags 1800 and 9567. Run on SQL5, then on SQL6, after the link is gone.
-- Run this part only if these trace flags were turned on for the demo. If they were off before and
-- are not startup parameters, turning them off restores the before state.
-------------------------------------------------------------------------------
IF EXISTS (SELECT 1 FROM sys.dm_server_registry
           WHERE value_name LIKE N'SQLArg%'
             AND (CONVERT(nvarchar(4000), value_data) LIKE N'-T1800%' OR CONVERT(nvarchar(4000), value_data) LIKE N'-T9567%'))
    THROW 50070, 'Trace flag 1800 or 9567 is a startup parameter. It should never be there for this demo. Remove it in SQL Server Configuration Manager and check with the owner.', 1;
DBCC TRACEOFF(1800, -1) WITH NO_INFOMSGS;
DBCC TRACEOFF(9567, -1) WITH NO_INFOMSGS;
DBCC TRACESTATUS(1800, 9567) WITH NO_INFOMSGS;
GO

-- ===== BEGIN PART G =====
-- G. Re-enable the log backup job. Run directly on SQLLAB-SQL6.
-- Performs the Enable part of 21-seeding-logbackup-job.sql.
-- No change if the job does not exist, or on any instance other than SQLLAB-SQL6.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @job sysname = N'DAG-TLogBackup-DAGTEST-PERFILE';
DECLARE @rc int;

IF @@SERVERNAME <> N'SQLLAB-SQL6'
    PRINT N'Part G applies to SQLLAB-SQL6 only. No change on this instance.';
ELSE IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job)
    PRINT N'SQL Agent job ' + @job + N' does not exist. No change.';
ELSE
BEGIN
    EXEC @rc = msdb.dbo.sp_update_job @job_name = @job, @enabled = 1;
    IF @rc <> 0
        THROW 50112, 'Could not enable the log backup job.', 1;
    PRINT N'SQL Agent job ' + @job + N' is enabled.';
    IF EXISTS (SELECT 1 FROM msdb.sys.extended_properties
               WHERE class = 0 AND name = N'MILink_DAG_TLogBackup_OriginalEnabled')
        EXEC msdb.sys.sp_dropextendedproperty @name = N'MILink_DAG_TLogBackup_OriginalEnabled';

    SELECT @@SERVERNAME AS server_name, name AS job_name, enabled
    FROM msdb.dbo.sysjobs
    WHERE name = @job;
END;
GO
-- Remove any saved state left if the job was deleted.
IF @@SERVERNAME = N'SQLLAB-SQL6'
   AND EXISTS (SELECT 1 FROM msdb.sys.extended_properties
               WHERE class = 0 AND name = N'MILink_DAG_TLogBackup_OriginalEnabled')
   AND NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'DAG-TLogBackup-DAGTEST-PERFILE')
    EXEC msdb.sys.sp_dropextendedproperty @name = N'MILink_DAG_TLogBackup_OriginalEnabled';
GO
-- ===== END PART G =====
