-- 10-failback.sql
-- Read-only pre-checks for the planned failback of all SQLLabAG3 databases from the managed
-- instance to SQL Server. This file does not fail back anything.
-- The DBA stops any workload before this runs and confirms writes are stopped.
-- The lab has no application workload unless one was started for the demo.
--
-- The failback itself is performed by the approved mechanism: the SSMS "Failover between SQL Server
-- and Managed Instance" wizard (Planned failover, keep the link), started from the distributed AG
-- sqllabag3-mi-link. The failback needs its own separate owner go.
-- Fallback only, if the wizard fails and the owner approves: 12-link-failover-cli.sh failback.
--
-- Multiple-database mode gotcha: the distributed AG commit-mode change and
-- ALTER AVAILABILITY GROUP [<link>] FAILOVER are documented for single-database links only.
-- In multiple-database mode the distributed AG's own group has no per-database rows in
-- sys.dm_hadr_database_replica_states, so checks that join that view to the distributed AG return
-- no rows. The FAILOVER statement has been removed from this file.
--
-- Requirements:
--   The MI must use the SQL Server 2022 update policy. Failback to SQL Server 2022 is not supported
--   from an MI with the SQL Server 2025 or Always-up-to-date update policy.
--   Part A shows SERVERPROPERTY('ProductUpdateType') and SERVERPROPERTY('ProductVersion').
--   ProductUpdateType CU means the SQL Server 2022 or 2025 policy. T-SQL cannot tell them apart
--   (ProductVersion on an MI is always 12.0.x), so confirm SQL Server 2022 in the portal or with
--   az sql mi show --query databaseFormat (expected SQLServer2022).
--
-- After failback, the SQLLabAG3 primary is whichever replica is primary locally. If that is SQL5,
-- a local failover to SQL6 is a separate change and needs the owner's OK.
--
-- LSN comparison: part C lists last_hardened_lsn on the MI, and part E lists the hidden
-- per-database group values on SQL Server. 10-failback.ps1 compares both sides automatically and
-- stops with an error on any mismatch. To compare by hand, paste the two results side by side.

-- ===== BEGIN PART A =====
-- A. Update policy and roles. Run on the MI.
-------------------------------------------------------------------------------
-- Managed instance settings
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @mi_ag sysname = N'sqllabag3-mi-link_MI';

IF @@SERVERNAME NOT IN (@mi_name, @mi_fqdn)   -- an MI reports its FQDN in @@SERVERNAME
    THROW 50084, 'This connection is not the configured managed instance.', 1;

SELECT @mi_name AS managed_instance, @mi_fqdn AS managed_instance_fqdn, @mi_ag AS mi_availability_group;

SELECT SERVERPROPERTY('ProductUpdateType') AS product_update_type,
       SERVERPROPERTY('ProductVersion') AS product_version,
       SERVERPROPERTY('Edition') AS edition;

-- Expect PRIMARY before the failback.
SELECT ag.name AS link_name, rs.role_desc AS link_role
FROM sys.availability_groups AS ag
JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
WHERE rs.is_local = 1 AND ag.is_distributed = 1;
GO
-- ===== END PART A =====

-- ===== BEGIN PART B =====
-- B. Writes on the MI: user sessions in user databases. Run on the MI. Expect 0.
-------------------------------------------------------------------------------
SELECT COUNT(DISTINCT s.session_id) AS user_sessions_in_user_databases, 0 AS expected
FROM sys.dm_exec_sessions AS s
LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
WHERE s.is_user_process = 1
  AND s.session_id <> @@SPID
  AND s.login_name <> N'NT AUTHORITY\SYSTEM'   -- the MI's own automated backup sessions (program BackupService)
  AND COALESCE(r.database_id, s.database_id) > 4;
GO
-- ===== END PART B =====

-- ===== BEGIN PART C =====
-- C. Last hardened LSN per database on the MI, from the local rows. Run on the MI.
-- Compare with part E on SQL Server. Expect 28 rows.
-------------------------------------------------------------------------------
SELECT N'MI' AS side, db.name AS database_name, db.state_desc, db.is_read_only,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.last_hardened_lsn, drs.end_of_log_lsn
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1
ORDER BY db.name;

SELECT N'MI summary' AS result_set, COUNT(*) AS local_rows, 28 AS expected
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1;
GO
-- ===== END PART C =====

-- ===== BEGIN PART D =====
-- D. Guards and read-only role check. Run on the MI. This part does not fail back.
-- The failback itself is performed by the approved mechanism: the SSMS "Failover between SQL Server
-- and Managed Instance" wizard (Planned failover, keep the link).
-- Fallback only, if the wizard fails and the owner approves: 12-link-failover-cli.sh failback.
-- RUNS ONLY AFTER THE OWNER'S EXPLICIT GO-AHEAD AT RUN TIME.
-------------------------------------------------------------------------------
DECLARE @link sysname = N'sqllabag3-mi-link';
DECLARE @mi_name sysname = N'<mi-name>';   -- managed instance settings
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @owner_go_ahead bit = 0;       -- set to 1 only after the owner's explicit go-ahead at run time
DECLARE @lsn_match_confirmed bit = 0;  -- set to 1 only after every database LSN matches on each side

IF @owner_go_ahead <> 1
    THROW 50080, 'No owner go-ahead recorded. Stop here.', 1;
IF @lsn_match_confirmed <> 1
    THROW 50081, 'LSN match not confirmed. Stop here.', 1;
IF @@SERVERNAME NOT IN (@mi_name, @mi_fqdn)   -- an MI reports its FQDN in @@SERVERNAME
    THROW 50084, 'This connection is not the configured managed instance.', 1;
-- CU = SQL Server 2022 or 2025 update policy; Continuous = Always-up-to-date. ProductVersion on an MI is always 12.0.x.
IF CAST(SERVERPROPERTY('ProductUpdateType') AS varchar(20)) <> 'CU'
    THROW 50082, 'The MI is on the Always-up-to-date update policy. Failback to SQL Server 2022 is not supported.', 1;

IF NOT EXISTS
(
    SELECT 1 FROM sys.availability_groups AS ag
    JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
    WHERE rs.is_local = 1 AND ag.is_distributed = 1 AND ag.name = @link AND rs.role_desc = N'PRIMARY'
)
    THROW 50083, 'The MI is no longer the primary of the link.', 1;

SELECT ag.name AS link_name, rs.role_desc AS link_role,
       N'Checks passed. The failback itself is performed by the SSMS failover wizard.' AS next_step
FROM sys.availability_groups AS ag
JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
WHERE rs.is_local = 1 AND ag.is_distributed = 1 AND ag.name = @link;
GO
-- ===== END PART D =====

-- ===== BEGIN PART E =====
-- E. Last hardened LSN per database on SQL Server, from the hidden per-database groups.
-- Run on SQL6 through the SQLLabAG3 listener. Compare with part C on the MI.
-- Before the failback the MI is the link primary, so the hidden groups on SQL Server may carry
-- local rows (is_local = 1) instead of remote rows. is_local is shown for each row.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
USE master;
DECLARE @ag sysname = N'SQLLabAG3';

SELECT N'SQL6' AS side, DB_NAME(drs.database_id) AS database_name, drs.is_local,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.last_hardened_lsn, drs.end_of_log_lsn, drs.log_send_queue_size, drs.redo_queue_size
FROM sys.dm_hadr_database_replica_states AS drs
WHERE NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))
ORDER BY database_name, drs.is_local;

SELECT N'SQL6 summary' AS result_set, COUNT(DISTINCT drs.database_id) AS link_databases,
       SUM(CASE WHEN drs.is_local = 0 THEN 1 ELSE 0 END) AS remote_rows,
       SUM(CASE WHEN drs.is_local = 1 THEN 1 ELSE 0 END) AS local_rows,
       28 AS expected
FROM sys.dm_hadr_database_replica_states AS drs
WHERE NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id));

-- While the MI is the link primary, the hidden groups can show no rows at all (seen in this lab).
-- Then compare part C with the local SQLLabAG3 rows below: SQL Server is the link secondary.
SELECT N'SQL6 local SQLLabAG3' AS side, DB_NAME(drs.database_id) AS database_name, drs.is_local,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.last_hardened_lsn, drs.end_of_log_lsn, drs.log_send_queue_size, drs.redo_queue_size
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id
WHERE ag.name = @ag AND drs.is_local = 1
ORDER BY database_name;
GO
-- ===== END PART E =====
