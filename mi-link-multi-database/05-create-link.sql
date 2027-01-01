-- 05-create-link.sql
-- Run directly on SQLLAB-SQL6, which must be the current SQLLabAG3 primary.
-- Run on SQLLAB-SQL6 only. Do not run this on SQLLAB-SQL5.
-- Creates the distributed availability group for the link. Run this before the MI side is created
-- with 05-create-link.ps1.
--
-- Endpoints:
--   SQL Server side: the AG3 listener IP and the mirroring endpoint port, tcp://192.168.100.58:5022.
--     Use the listener IP, not a node IP and not the listener client port 1433, so the link keeps
--     working after a local AG failover.
--   MI side: tcp://<mi-name>.<dns-zone>.database.windows.net:5022;Server=[<mi-name>].
--     Do not append ;Database=[...]: CREATE AVAILABILITY GROUP rejects that form with error 35232.
--     With multiple-database link mode on, SQL Server stores the URL with ;Database=[managed_model]
--     appended, which matches what the SSMS multiple-database wizard shows (build 16.0.4335.5).
--     The MI endpoint is its own FQDN on port 5022, not 192.168.100.58.
--
-- Settings: ASYNCHRONOUS_COMMIT on each side, FAILOVER_MODE MANUAL, SEEDING_MODE AUTOMATIC.
-- Failover to the MI needs the owner's explicit OK. This script does not fail anything over.
--
-- Optional, recommended before seeding many databases: trace flag 12381 keeps log records needed
-- for seeding. Record DBCC TRACESTATUS first, monitor log growth while it is on, and turn it off
-- when seeding of every database has finished: DBCC TRACEOFF (12381, -1);
--
-- Re-runnable: if the distributed AG already exists with the same name, it is left as it is.

SET NOCOUNT ON;
SET XACT_ABORT ON;
USE master;

DECLARE @link sysname = N'sqllabag3-mi-link';          -- lowercase letters and hyphens, no leading or trailing hyphen
DECLARE @ag sysname = N'SQLLabAG3';
DECLARE @mi_ag sysname = N'sqllabag3-mi-link_MI';              -- name of the AG on the MI; must be unique on the MI
DECLARE @listener_url nvarchar(256) = N'tcp://192.168.100.58:5022';
-- Managed instance settings. Replace the placeholders before running.
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn nvarchar(256) = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @expected_databases int = 28;

IF @mi_name LIKE N'<%' OR @mi_fqdn LIKE N'<%'
    THROW 50040, 'Set the managed instance name and FQDN.', 1;

IF @@SERVERNAME <> N'SQLLAB-SQL6'
    THROW 50051, 'Run this script on SQLLAB-SQL6 only.', 1;

IF @link COLLATE Latin1_General_BIN2 <> LOWER(@link) OR @link LIKE N'-%' OR @link LIKE N'%-'
    THROW 50041, 'The link name must use lowercase letters, and cannot start or end with a hyphen.', 1;

-- Must be the AG primary
DECLARE @primary sysname =
(
    SELECT ags.primary_replica
    FROM sys.dm_hadr_availability_group_states AS ags
    JOIN sys.availability_groups AS ag ON ag.group_id = ags.group_id
    WHERE ag.name = @ag
);
IF @primary IS NULL
    THROW 50042, 'SQLLabAG3 was not found on this instance.', 1;
IF @primary <> @@SERVERNAME
BEGIN
    DECLARE @m1 nvarchar(400) = N'This instance is not the SQLLabAG3 primary. The primary is ' + @primary + N'.';
    THROW 50043, @m1, 1;
END;

-- Multiple-database mode must be enabled
IF OBJECT_ID(N'sys.sp_multidb_milink') IS NULL
    THROW 50044, 'sys.sp_multidb_milink is not available. Check the installed cumulative update.', 1;
CREATE TABLE #mode (multidb_milink int);
INSERT INTO #mode EXEC sys.sp_multidb_milink;
IF NOT EXISTS (SELECT 1 FROM #mode WHERE multidb_milink = 1)
    THROW 50045, 'Multiple-database link mode is not enabled on this replica. Run 02-enable-multidb.sql on SQL5 and SQL6.', 1;

-- No other distributed AG
IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE is_distributed = 1 AND name <> @link)
BEGIN
    SELECT name AS other_distributed_ag FROM sys.availability_groups WHERE is_distributed = 1 AND name <> @link;
    THROW 50046, 'Another distributed AG is present. Resolve it before creating the link.', 1;
END;

-- Contained AG is not supported
IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @ag AND is_contained = 1)
    THROW 50047, 'SQLLabAG3 is a contained availability group, which the link does not support.', 1;

-- Endpoint must accept certificate authentication with AES
IF NOT EXISTS
(
    SELECT 1 FROM sys.database_mirroring_endpoints
    WHERE connection_auth_desc LIKE N'%CERTIFICATE%'
      AND encryption_algorithm_desc LIKE N'%AES%'
      AND state_desc = N'STARTED'
)
    THROW 50048, 'The database mirroring endpoint is not started with certificate authentication and AES. Run 04-endpoint.sql on SQL5 and SQL6.', 1;

-- Database count
DECLARE @dbcount int =
(
    SELECT COUNT(*)
    FROM sys.availability_databases_cluster AS adc
    JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
    WHERE ag.name = @ag
);
IF @dbcount <> @expected_databases
BEGIN
    DECLARE @m2 nvarchar(400) = N'SQLLabAG3 has ' + CAST(@dbcount AS nvarchar(10)) + N' databases; ' + CAST(@expected_databases AS nvarchar(10)) + N' were expected.';
    THROW 50049, @m2, 1;
END;

-- Listener address must match the endpoint used below
IF NOT EXISTS
(
    SELECT 1
    FROM sys.availability_group_listeners AS l
    JOIN sys.availability_groups AS ag ON ag.group_id = l.group_id
    JOIN sys.availability_group_listener_ip_addresses AS ip ON ip.listener_id = l.listener_id
    WHERE ag.name = @ag AND @listener_url LIKE N'TCP://' + ip.ip_address + N':%'
)
    THROW 50050, 'The listener IP in @listener_url does not match a SQLLabAG3 listener address.', 1;

-- An existing distributed AG must point at the configured managed instance.
DECLARE @expected_mi_url nvarchar(512) = N'tcp://' + @mi_fqdn + N':5022;Server=[' + @mi_name + N']';
IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @link AND is_distributed = 1)
   AND
   (
       NOT EXISTS
       (
           SELECT 1 FROM sys.availability_groups AS dag
           JOIN sys.availability_replicas AS ar ON ar.group_id = dag.group_id
           WHERE dag.name = @link AND ar.replica_server_name = @mi_ag AND ar.endpoint_url = @expected_mi_url
       )
       OR EXISTS
       (
           SELECT 1 FROM sys.availability_groups AS dag
           JOIN sys.availability_replicas AS ar ON ar.group_id = dag.group_id
           WHERE dag.name = @link AND ar.availability_mode_desc <> N'ASYNCHRONOUS_COMMIT'
       )
   )
    THROW 50052, 'The existing distributed AG does not match these settings. Review it before continuing.', 1;

IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @link AND is_distributed = 1)
    PRINT N'Distributed AG ' + @link + N' already exists. No change.';
ELSE
BEGIN
    DECLARE @mi_url nvarchar(512) = N'tcp://' + @mi_fqdn + N':5022;Server=[' + @mi_name + N']';
    DECLARE @create nvarchar(max) =
        N'CREATE AVAILABILITY GROUP ' + QUOTENAME(@link) + N'
          WITH (DISTRIBUTED)
          AVAILABILITY GROUP ON
          ' + QUOTENAME(@ag, '''') + N' WITH
          (
              LISTENER_URL = ' + QUOTENAME(@listener_url, '''') + N',
              AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT,
              FAILOVER_MODE = MANUAL,
              SEEDING_MODE = AUTOMATIC,
              SESSION_TIMEOUT = 20
          ),
          ' + QUOTENAME(@mi_ag, '''') + N' WITH
          (
              LISTENER_URL = ' + QUOTENAME(@mi_url, '''') + N',
              AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT,
              FAILOVER_MODE = MANUAL,
              SEEDING_MODE = AUTOMATIC
          );';
    EXEC sys.sp_executesql @create;
    PRINT N'Distributed AG ' + @link + N' created.';
END;

-- Verify: SQLLabAG3 and the distributed AG are listed. is_distributed = 1 marks the link.
SELECT name, is_distributed, is_contained FROM sys.availability_groups ORDER BY is_distributed, name;

SELECT dag.name AS distributed_ag, ar.replica_server_name AS member_ag, ar.endpoint_url,
       ar.availability_mode_desc, ar.failover_mode_desc, ar.seeding_mode_desc
FROM sys.availability_groups AS dag
JOIN sys.availability_replicas AS ar ON ar.group_id = dag.group_id
WHERE dag.name = @link
ORDER BY ar.replica_server_name;

-- Database list to pass to 05-create-link.ps1. The MI side needs every database in the AG.
SELECT adc.database_name
FROM sys.availability_databases_cluster AS adc
JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
WHERE ag.name = @ag
ORDER BY adc.database_name;
