-- 06-monitor.sql
-- Read-only monitoring for the link. Run sections 01 to 06 and 08 through the SQLLabAG3 listener
-- 192.168.100.58,1433, which connects to the current primary (SQLLAB-SQL6 as last recorded),
-- unless a section says otherwise. The MI sections run on the managed instance, connected to its FQDN.
-- Section 05 shows the local replica only. To see SQL5's local state, connect directly to SQL5.
--
-- Multiple-database mode: the distributed AG sqllabag3-mi-link has no rows of its own in
-- sys.dm_hadr_database_replica_states. On SQL Server each link database is tracked by a hidden
-- per-database group whose group_id is not listed in sys.availability_groups. While SQL Server is
-- the link primary, each hidden group has one row with is_local = 0, which describes the MI copy.
-- Sections 04 and 08 read those hidden groups. On the MI, each database has one local row
-- (is_local = 1) in its own group.
--
-- Sections:
--   01 link and local AG roles (SQL6)
--   02 distributed AG replica states (SQL6)
--   03 seeding progress (SQL6): sys.dm_hadr_automatic_seeding, sys.dm_hadr_physical_seeding_stats
--   04 per-database link state from the hidden per-database groups, with queues and LSNs (SQL6)
--   05 local AG3 database states on this replica (SQL6)
--   06 internal per-database replication groups (SQL6)
--   07 link role and local per-database link rows on the MI
--   08 per-database link queues and lag from the hidden per-database groups (SQL6), and MI lag (MI)
--   09 per-database health with sys.sp_milink_check (SQL6), one database at a time

SET NOCOUNT ON;
USE master;

DECLARE @link sysname = N'sqllabag3-mi-link';
DECLARE @ag sysname = N'SQLLabAG3';
-- Managed instance settings
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @mi_ip nvarchar(45) = N'10.20.3.9';
DECLARE @mi_ag sysname = N'sqllabag3-mi-link_MI';

SELECT N'00 expected managed instance' AS result_set, @mi_name AS managed_instance,
       @mi_fqdn AS managed_instance_fqdn, @mi_ip AS private_ip, @mi_ag AS mi_availability_group;

-- 01 link and local AG roles
SELECT N'01 roles' AS result_set, @@SERVERNAME AS server_name, ag.name, ag.is_distributed,
       ags.primary_replica, ags.synchronization_health_desc
FROM sys.availability_groups AS ag
LEFT JOIN sys.dm_hadr_availability_group_states AS ags ON ags.group_id = ag.group_id
ORDER BY ag.is_distributed, ag.name;

-- 02 distributed AG replica states
SELECT N'02 link replicas' AS result_set, ag.name AS link_name, ar.replica_server_name,
       ar.endpoint_url, ar.availability_mode_desc, ar.failover_mode_desc, ar.seeding_mode_desc,
       ars.role_desc, ars.connected_state_desc, ars.synchronization_health_desc, ars.is_local
FROM sys.availability_groups AS ag
JOIN sys.availability_replicas AS ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
WHERE ag.is_distributed = 1 AND ag.name = @link
ORDER BY ar.replica_server_name;

-- 03 seeding progress. No rows means seeding has not started or has already finished.
SELECT N'03 seeding' AS result_set, ps.local_database_name, s.current_state, s.is_source,
       ps.internal_state_desc,
       ps.database_size_bytes / 1024 / 1024 AS database_size_mb,
       ps.transferred_size_bytes / 1024 / 1024 AS transferred_mb,
       CAST(100.0 * ps.transferred_size_bytes / NULLIF(ps.database_size_bytes, 0) AS decimal(5, 1)) AS percent_transferred,
       ps.transfer_rate_bytes_per_second / 1024 / 1024 AS transfer_rate_mb_s,
       ps.is_compression_enabled, ps.start_time_utc, ps.estimate_time_complete_utc,
       s.completion_time, s.number_of_attempts, s.failure_state_desc
FROM sys.dm_hadr_physical_seeding_stats AS ps
JOIN sys.dm_hadr_automatic_seeding AS s ON s.operation_id = ps.local_physical_seeding_id
ORDER BY ps.local_database_name;

SELECT N'03b seeding history' AS result_set, ag.name AS ag, s.ag_db_id, s.start_time, s.completion_time,
       s.current_state, s.performed_seeding, s.is_source, s.number_of_attempts, s.failure_state_desc
FROM sys.dm_hadr_automatic_seeding AS s
LEFT JOIN sys.availability_groups AS ag ON ag.group_id = s.ag_id
ORDER BY s.start_time DESC;

-- 04 per-database link state on SQL Server, from the hidden per-database groups.
-- In asynchronous mode the MI copy shows SYNCHRONIZING; SYNCHRONIZED appears while the link is
-- synchronous, for example during a planned failover.
SELECT N'04 link databases' AS result_set, DB_NAME(drs.database_id) AS database_name, d.state_desc,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.last_hardened_lsn, drs.end_of_log_lsn,
       drs.log_send_queue_size, drs.log_send_rate, drs.redo_queue_size, drs.redo_rate,
       drs.secondary_lag_seconds, drs.last_commit_time,
       drs.is_suspended, drs.suspend_reason_desc, drs.group_id AS hidden_group_id
FROM sys.dm_hadr_database_replica_states AS drs
LEFT JOIN sys.databases AS d ON d.database_id = drs.database_id
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))
ORDER BY database_name;

-- 04b summary. Expect link_database_rows = 28, ag3_databases = 28, and missing_from_link = 0.
SELECT N'04b summary' AS result_set,
       (SELECT COUNT(*)
        FROM sys.dm_hadr_database_replica_states AS drs
        WHERE drs.is_local = 0
          AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
          AND EXISTS (SELECT 1
                      FROM sys.availability_databases_cluster AS adc
                      JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
                      WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))) AS link_database_rows,
       (SELECT COUNT(*)
        FROM sys.availability_databases_cluster AS adc
        JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
        WHERE ag.name = @ag) AS ag3_databases,
       (SELECT COUNT(*)
        FROM sys.availability_databases_cluster AS adc
        JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
        WHERE ag.name = @ag
          AND NOT EXISTS (SELECT 1
                          FROM sys.dm_hadr_database_replica_states AS drs
                          WHERE drs.is_local = 0
                            AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
                            AND DB_NAME(drs.database_id) = adc.database_name)) AS missing_from_link,
       28 AS expected;

-- 05 local AG3 states on this replica
SELECT N'05 ag3 local' AS result_set, DB_NAME(drs.database_id) AS database_name, drs.is_primary_replica,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.is_suspended, drs.suspend_reason_desc, d.state_desc
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id AND ag.name = @ag
JOIN sys.databases AS d ON d.database_id = drs.database_id
WHERE drs.is_local = 1
ORDER BY database_name;

-- 06 internal per-database replication groups used by multiple-database mode
SELECT N'06a internal groups' AS result_set, * FROM sys.dm_hadr_internal_availability_groups;
SELECT N'06b internal replicas' AS result_set, * FROM sys.dm_hadr_internal_availability_replicas;
GO

-------------------------------------------------------------------------------
-- 07 MI side. Run on the managed instance.
-- Each user database has one local row (is_local = 1) in its own per-database group.
-------------------------------------------------------------------------------
SELECT N'07 mi databases' AS result_set, db.name AS database_name, db.state_desc, db.is_read_only,
       drs.is_local, drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.last_hardened_lsn, drs.end_of_log_lsn, drs.redo_queue_size, drs.last_commit_time,
       drs.is_suspended, drs.group_id
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1
ORDER BY db.name;

-- 07a summary. Expect 28 local rows for 28 user databases.
SELECT N'07a mi summary' AS result_set,
       COUNT(*) AS local_rows,
       COUNT(DISTINCT drs.database_id) AS user_databases,
       SUM(CASE WHEN drs.synchronization_health_desc = N'HEALTHY' THEN 1 ELSE 0 END) AS healthy_rows,
       28 AS expected
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1;

SELECT N'07b mi link role' AS result_set, ag.name AS link_name, rs.role_desc AS link_role
FROM sys.availability_groups AS ag
JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.group_id = ag.group_id
WHERE rs.is_local = 1 AND ag.is_distributed = 1;
GO

-------------------------------------------------------------------------------
-- 08 Per-database link queues and lag on SQL Server. Run through the SQLLabAG3 listener.
-- Reads the hidden per-database groups, as in section 04.
-------------------------------------------------------------------------------
DECLARE @ag8 sysname = N'SQLLabAG3';

SELECT N'08 link queues' AS result_set, DB_NAME(drs.database_id) AS database_name,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.log_send_queue_size, drs.redo_queue_size, drs.secondary_lag_seconds,
       drs.last_hardened_lsn, drs.last_commit_time
FROM sys.dm_hadr_database_replica_states AS drs
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag8 AND adc.database_name = DB_NAME(drs.database_id))
ORDER BY database_name;

SELECT N'08b link queue summary' AS result_set, COUNT(*) AS link_database_rows,
       SUM(CASE WHEN drs.synchronization_health_desc = N'HEALTHY' THEN 1 ELSE 0 END) AS healthy_rows,
       MAX(drs.log_send_queue_size) AS max_log_send_queue_kb,
       MAX(drs.redo_queue_size) AS max_redo_queue_kb,
       MAX(drs.secondary_lag_seconds) AS max_secondary_lag_seconds,
       28 AS expected
FROM sys.dm_hadr_database_replica_states AS drs
WHERE drs.is_local = 0
  AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag8 AND adc.database_name = DB_NAME(drs.database_id));
GO

-------------------------------------------------------------------------------
-- 08c Replication lag on the MI. Run on the managed instance.
-- Uses the local per-database rows.
-------------------------------------------------------------------------------
SELECT N'08c mi lag' AS result_set, db.name AS database_name,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.redo_queue_size, drs.secondary_lag_seconds, drs.last_hardened_lsn, drs.last_commit_time
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS db ON db.database_id = drs.database_id
WHERE db.database_id > 4 AND drs.is_local = 1
ORDER BY db.name;
GO

-------------------------------------------------------------------------------
-- 09 Per-database health, SQL6. sys.sp_milink_check reports whether a database is seeding or
-- replicating. It requires @dag_name. Do not rely on the shape of its output.
-- Then call it once per database, for example for App01.
-------------------------------------------------------------------------------
