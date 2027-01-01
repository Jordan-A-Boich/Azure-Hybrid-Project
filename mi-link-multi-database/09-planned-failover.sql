-- 09-planned-failover.sql
-- Read-only pre-checks for the planned, no-data-loss failover of all SQLLabAG3 databases to the
-- managed instance. This file does not fail over anything.
-- Run part A on the SQLLabAG3 primary (SQLLAB-SQL6 as last recorded) through the listener
-- 192.168.100.58,1433. Run part B on the MI. Select only the lines between BEGIN PART and END PART.
-- The DBA stops any workload before this runs and confirms writes are stopped.
-- The lab has no application workload unless one was started for the demo.
--
-- The failover itself is performed by the approved mechanism: the SSMS "Failover between SQL Server
-- and Managed Instance" wizard (Planned failover, keep the link), started from the distributed AG
-- sqllabag3-mi-link on the listener connection.
-- Fallback only, if the wizard fails and the owner approves: 12-link-failover-cli.sh failover.
--
-- Multiple-database mode gotcha: the distributed AG commit-mode change
-- (ALTER AVAILABILITY GROUP ... MODIFY AVAILABILITY GROUP ON ... SYNCHRONOUS_COMMIT) and
-- ALTER AVAILABILITY GROUP [<link>] FAILOVER are documented for single-database links only.
-- In multiple-database mode the distributed AG's own group has no per-database rows in
-- sys.dm_hadr_database_replica_states, so checks that join that view to the distributed AG return
-- no rows. Those statements have been removed from this file. No manual commit-mode change is
-- needed: a planned link failover temporarily switches replication to synchronous commit and
-- returns to asynchronous afterward.
--
-- Multiple-database mode: on SQL Server each link database is tracked by a hidden per-database
-- group whose group_id is not listed in sys.availability_groups. While SQL Server is the link
-- primary, each hidden group has one row with is_local = 0. On the MI each database has one local
-- row (is_local = 1). In asynchronous mode the SQL-side rows show SYNCHRONIZING, so the checks
-- below require HEALTHY, no suspended database, empty queues, and matching last_hardened_lsn,
-- not SYNCHRONIZED.
--
-- LSN comparison: one connection cannot read both sides. Part A lists last_hardened_lsn for the
-- 28 databases on SQL Server, and part B lists them on the MI. 09-planned-failover.ps1 compares
-- both sides automatically and stops with an error on any mismatch. To compare by hand, paste the
-- two results side by side.
--
-- Never use FORCE_FAILOVER_ALLOW_DATA_LOSS for this demo.

-- ===== BEGIN PART A =====
-- A. Read-only pre-checks. Run on SQL6 through the listener.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
USE master;

-- Managed instance settings
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @expected_mi_ag sysname = N'sqllabag3-mi-link_MI';

DECLARE @link sysname = N'sqllabag3-mi-link';
DECLARE @ag sysname = N'SQLLabAG3';
DECLARE @expected_databases int = 28;
DECLARE @owner_go_ahead bit = 0;          -- set to 1 only after the owner's explicit go-ahead at run time
DECLARE @writes_stopped_confirmed bit = 0; -- set to 1 only after confirming applications are stopped

-- The flags are recorded, not enforced, so this read-only check can run before the owner's go.
-- The failover itself waits for the owner's live go.
SELECT N'A0 flags' AS result_set, @owner_go_ahead AS owner_go_ahead,
       @writes_stopped_confirmed AS writes_stopped_confirmed;

-- A1 roles: SQL6 must be the SQLLabAG3 primary and the link primary. Expect PRIMARY for the link.
SELECT N'A1 roles' AS result_set, @@SERVERNAME AS server_name,
       (SELECT ags.primary_replica FROM sys.dm_hadr_availability_group_states AS ags
        JOIN sys.availability_groups AS ag ON ag.group_id = ags.group_id
        WHERE ag.name = @ag) AS ag3_primary,
       (SELECT rs.role_desc FROM sys.availability_groups AS ag
        JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
        WHERE ag.name = @link AND ag.is_distributed = 1 AND rs.is_local = 1) AS link_role_local;

-- A2 link replicas. Expect both CONNECTED and HEALTHY.
SELECT N'A2 link replicas' AS result_set, ag.name AS link_name, ar.replica_server_name, ar.endpoint_url,
       ar.availability_mode_desc, ars.role_desc, ars.connected_state_desc,
       ars.synchronization_health_desc, ars.is_local
FROM sys.availability_groups AS ag
JOIN sys.availability_replicas AS ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
WHERE ag.is_distributed = 1 AND ag.name = @link
ORDER BY ar.replica_server_name;

-- A3 the link points to the configured managed instance. Expect 1.
-- Prefix match: the stored URL can gain a ;Database=[...] suffix after the MI side joins.
SELECT N'A3 link target' AS result_set, COUNT(*) AS matching_mi_replica, 1 AS expected
FROM sys.availability_replicas AS ar
JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id
WHERE ag.name = @link AND ag.is_distributed = 1
  AND ar.replica_server_name = @expected_mi_ag
  AND ar.endpoint_url LIKE N'tcp://' + @mi_fqdn + N':5022;Server=[[]' + @mi_name + N']%';

-- A4 writes stopped: user sessions in the SQLLabAG3 databases. Expect 0.
SELECT N'A4 user sessions' AS result_set, @@SERVERNAME AS server_name,
       COUNT(DISTINCT s.session_id) AS user_sessions_in_ag3_databases, 0 AS expected
FROM sys.dm_exec_sessions AS s
LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
WHERE s.is_user_process = 1
  AND s.session_id <> @@SPID
  AND COALESCE(r.database_id, s.database_id) IN
      (SELECT d.database_id FROM sys.databases AS d
       JOIN sys.availability_databases_cluster AS adc ON adc.database_name = d.name
       JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id AND ag.name = @ag);

-- A5 per-database link state from the hidden per-database groups. Expect 28 rows, all HEALTHY,
-- none suspended, queues at 0.
SELECT N'A5 link databases' AS result_set, DB_NAME(drs.database_id) AS database_name,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.log_send_queue_size, drs.redo_queue_size, drs.secondary_lag_seconds,
       drs.last_hardened_lsn, drs.last_commit_time, drs.is_suspended, drs.suspend_reason_desc
FROM sys.dm_hadr_database_replica_states AS drs
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))
ORDER BY database_name;

-- A6 summary of A5. Expect link_database_rows = 28 and every problem count = 0.
SELECT N'A6 summary' AS result_set, COUNT(*) AS link_database_rows, @expected_databases AS expected,
       SUM(CASE WHEN ISNULL(drs.synchronization_health_desc, N'') <> N'HEALTHY' THEN 1 ELSE 0 END) AS not_healthy,
       SUM(CASE WHEN drs.is_suspended = 1 THEN 1 ELSE 0 END) AS suspended,
       SUM(CASE WHEN ISNULL(drs.log_send_queue_size, 0) > 0 OR ISNULL(drs.redo_queue_size, 0) > 0 THEN 1 ELSE 0 END) AS queues_not_empty
FROM sys.dm_hadr_database_replica_states AS drs
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id));

-- A7 last hardened LSN per database on SQL6, from the hidden per-database groups.
-- Compare with part B on the MI.
SELECT N'SQL6' AS side, DB_NAME(drs.database_id) AS database_name, drs.synchronization_state_desc,
       drs.last_hardened_lsn, drs.end_of_log_lsn
FROM sys.dm_hadr_database_replica_states AS drs
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))
ORDER BY database_name;
GO
-- ===== END PART A =====

-- ===== BEGIN PART B =====
-- B. Last hardened LSN per database on the MI, from the local rows. Run on the managed instance.
-- Expect 28 rows.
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
-- ===== END PART B =====

-- ===== BEGIN PART C =====
-- C. Read-only check after the failover. Run on SQL6 through the listener.
-- The failover itself is performed by the approved mechanism: the SSMS "Failover between SQL Server
-- and Managed Instance" wizard (Planned failover, keep the link).
-- Fallback only, if the wizard fails and the owner approves: 12-link-failover-cli.sh failover.
-- Expected after the failover (seen in this lab):
--   C1  the local link role is SECONDARY.
--   C1b the MI replica row shows NULL role, state and health: on a distributed AG secondary,
--       sys.dm_hadr_availability_replica_states has a row only for the local replica. Part B on
--       the MI shows the link from the primary side (MI PRIMARY, SQLLabAG3 CONNECTED).
--   C2  all 28 SQLLabAG3 databases ONLINE with Updateability READ_ONLY. sys.databases.is_read_only
--       stays 0 for availability database secondaries, so it is not used here.
--   C3  the hidden per-database groups show no rows while the MI is primary. The link databases
--       are checked through the SQLLabAG3 rows: 28 local (SQL6) and 28 remote (SQL5), all HEALTHY.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
USE master;

DECLARE @link2 sysname = N'sqllabag3-mi-link';
DECLARE @ag2 sysname = N'SQLLabAG3';
DECLARE @expected2 int = 28;

-- C1 link role on this instance. Expect SECONDARY after the failover.
SELECT N'C1 link role' AS result_set, @@SERVERNAME AS server_name, ag.name AS link_name,
       rs.role_desc AS link_role, rs.connected_state_desc, rs.synchronization_health_desc
FROM sys.availability_groups AS ag
JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
WHERE rs.is_local = 1 AND ag.is_distributed = 1 AND ag.name = @link2;

-- C1b link replicas. The remote (MI) row is NULL here by design; see part B on the MI.
SELECT N'C1b link replicas' AS result_set, ag.name AS link_name, ar.replica_server_name,
       ar.availability_mode_desc, ars.role_desc, ars.connected_state_desc,
       ars.synchronization_health_desc, ars.is_local
FROM sys.availability_groups AS ag
JOIN sys.availability_replicas AS ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
WHERE ag.is_distributed = 1 AND ag.name = @link2
ORDER BY ar.replica_server_name;

-- C2 SQLLabAG3 databases on this instance. After the failover they are read-only copies of the MI.
SELECT N'C2 ag3 databases' AS result_set, d.name AS database_name, d.state_desc,
       CAST(DATABASEPROPERTYEX(d.name, 'Updateability') AS varchar(20)) AS updateability
FROM sys.databases AS d
JOIN sys.availability_databases_cluster AS adc ON adc.database_name = d.name
JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id AND ag.name = @ag2
ORDER BY d.name;

-- C3 SQLLabAG3 rows for the link databases: local (SQL6) and remote (SQL5).
SELECT N'C3 ag3 rows' AS result_set, DB_NAME(drs.database_id) AS database_name, ar.replica_server_name,
       drs.is_local, drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.last_hardened_lsn, drs.log_send_queue_size, drs.redo_queue_size, drs.is_suspended
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id AND ag.name = @ag2
JOIN sys.availability_replicas AS ar ON ar.replica_id = drs.replica_id
ORDER BY database_name, drs.is_local DESC;

-- C3b summary. Expect 28 READ_ONLY, 28 local and 28 remote rows, 0 not healthy, 0 hidden rows.
SELECT N'C3b summary' AS result_set,
       (SELECT COUNT(*) FROM sys.databases AS d
          JOIN sys.availability_databases_cluster AS adc ON adc.database_name = d.name
          JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id AND ag.name = @ag2
         WHERE d.state_desc = N'ONLINE'
           AND DATABASEPROPERTYEX(d.name, 'Updateability') = 'READ_ONLY') AS read_only_databases,
       SUM(CASE WHEN drs.is_local = 1 THEN 1 ELSE 0 END) AS local_rows,
       SUM(CASE WHEN drs.is_local = 0 THEN 1 ELSE 0 END) AS remote_rows,
       SUM(CASE WHEN drs.synchronization_health_desc <> N'HEALTHY' OR drs.is_suspended = 1 THEN 1 ELSE 0 END) AS not_healthy_or_suspended,
       (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states AS h
         WHERE NOT EXISTS (SELECT 1 FROM sys.availability_groups AS g WHERE g.group_id = h.group_id)) AS hidden_group_rows,
       @expected2 AS expected
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id AND ag.name = @ag2;
GO
-- ===== END PART C =====
