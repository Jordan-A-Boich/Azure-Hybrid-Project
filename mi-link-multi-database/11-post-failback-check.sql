-- 11-post-failback-check.sql
-- Read-only. Run on SQLLAB-SQL5 and on SQLLAB-SQL6 after the failback, connecting to each instance
-- directly, because the check reads the local database states of each replica.
-- Expected:
--   SQLLabAG3 has 28 databases, all online.
--   SQLLAB-SQL6 is the SQLLabAG3 primary. If SQL5 is the primary, report it; a local failover needs the owner's OK.
--   Every database is SYNCHRONIZED and HEALTHY on each replica, and none is suspended.
--   The distributed AG for the link is still present, SQL Server is its primary, and the MI is its secondary.
--   Databases on the MI are read-only copies again.
--
-- Multiple-database mode: the distributed AG's own group has no per-database rows in
-- sys.dm_hadr_database_replica_states. Section 05 reads the hidden per-database groups instead:
-- rows whose group_id is not listed in sys.availability_groups, for the SQLLabAG3 databases.
-- While SQL Server is the link primary, each hidden group has one row with is_local = 0.
-- Expect 28 databases in section 05.

SET NOCOUNT ON;
USE master;

DECLARE @ag sysname = N'SQLLabAG3';
DECLARE @link sysname = N'sqllabag3-mi-link';
DECLARE @expected int = 28;

-- 01 roles
SELECT N'01 roles' AS result_set, @@SERVERNAME AS server_name,
       (SELECT ags.primary_replica FROM sys.dm_hadr_availability_group_states ags
        JOIN sys.availability_groups a ON a.group_id = ags.group_id WHERE a.name = @ag) AS ag3_primary,
       (SELECT rs.role_desc FROM sys.availability_groups a
        JOIN sys.dm_hadr_availability_replica_states rs ON rs.group_id = a.group_id
        WHERE a.name = @link AND rs.is_local = 1) AS link_role_local;

-- 02 AG3 membership count
SELECT N'02 membership' AS result_set, COUNT(*) AS database_count, @expected AS expected
FROM sys.availability_databases_cluster AS adc
JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
WHERE ag.name = @ag;

-- 03 local AG3 database states
SELECT N'03 ag3 databases' AS result_set, DB_NAME(drs.database_id) AS database_name, d.state_desc,
       d.is_read_only, drs.is_primary_replica, drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.is_suspended, drs.suspend_reason_desc
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id AND ag.name = @ag
JOIN sys.databases AS d ON d.database_id = drs.database_id
WHERE drs.is_local = 1
ORDER BY database_name;

-- 04 link replicas
SELECT N'04 link replicas' AS result_set, ag.name AS link_name, ar.replica_server_name,
       ar.availability_mode_desc, ars.role_desc, ars.connected_state_desc,
       ars.synchronization_health_desc, ars.is_local
FROM sys.availability_groups AS ag
JOIN sys.availability_replicas AS ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
WHERE ag.is_distributed = 1 AND ag.name = @link
ORDER BY ar.replica_server_name;

-- 05 link database states from the hidden per-database groups
SELECT N'05 link databases' AS result_set, DB_NAME(drs.database_id) AS database_name, drs.is_local,
       drs.synchronization_state_desc, drs.synchronization_health_desc, drs.secondary_lag_seconds,
       drs.last_hardened_lsn, drs.log_send_queue_size, drs.redo_queue_size, drs.last_commit_time,
       drs.is_suspended
FROM sys.dm_hadr_database_replica_states AS drs
WHERE NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
  AND EXISTS (SELECT 1
              FROM sys.availability_databases_cluster AS adc
              JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
              WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))
ORDER BY database_name, drs.is_local;

-- 06 summary
DECLARE @members int = (SELECT COUNT(*) FROM sys.availability_databases_cluster adc
                        JOIN sys.availability_groups ag ON ag.group_id = adc.group_id WHERE ag.name = @ag);
DECLARE @online int = (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states drs
                       JOIN sys.availability_groups ag ON ag.group_id = drs.group_id AND ag.name = @ag
                       JOIN sys.databases d ON d.database_id = drs.database_id
                       WHERE drs.is_local = 1 AND d.state_desc = N'ONLINE');
DECLARE @notsynced int = (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states drs
                          JOIN sys.availability_groups ag ON ag.group_id = drs.group_id AND ag.name = @ag
                          WHERE drs.is_local = 1 AND (drs.synchronization_state_desc <> N'SYNCHRONIZED'
                                                      OR drs.synchronization_health_desc <> N'HEALTHY'));
DECLARE @suspended int = (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states drs
                          JOIN sys.availability_groups ag ON ag.group_id = drs.group_id AND ag.name = @ag
                          WHERE drs.is_suspended = 1);
DECLARE @primary sysname = (SELECT ags.primary_replica FROM sys.dm_hadr_availability_group_states ags
                            JOIN sys.availability_groups a ON a.group_id = ags.group_id WHERE a.name = @ag);
DECLARE @linkrole nvarchar(60) = (SELECT rs.role_desc FROM sys.availability_groups a
                                  JOIN sys.dm_hadr_availability_replica_states rs ON rs.group_id = a.group_id
                                  WHERE a.name = @link AND rs.is_local = 1);
DECLARE @linkdbs int = (SELECT COUNT(DISTINCT drs.database_id)
                        FROM sys.dm_hadr_database_replica_states AS drs
                        WHERE drs.is_local = 0
                          AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
                          AND EXISTS (SELECT 1
                                      FROM sys.availability_databases_cluster AS adc
                                      JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
                                      WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id)));
DECLARE @linkbad int = (SELECT COUNT(*)
                        FROM sys.dm_hadr_database_replica_states AS drs
                        WHERE drs.is_local = 0
                          AND NOT EXISTS (SELECT 1 FROM sys.availability_groups AS h WHERE h.group_id = drs.group_id)
                          AND EXISTS (SELECT 1
                                      FROM sys.availability_databases_cluster AS adc
                                      JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
                                      WHERE ag.name = @ag AND adc.database_name = DB_NAME(drs.database_id))
                          AND (ISNULL(drs.synchronization_health_desc, N'') <> N'HEALTHY' OR drs.is_suspended = 1));

SELECT N'06 summary' AS result_set, @@SERVERNAME AS server_name, @members AS ag3_databases,
       @online AS online_on_this_replica, @notsynced AS not_synchronized_or_unhealthy,
       @suspended AS suspended, @primary AS ag3_primary, @linkrole AS link_role_local,
       @linkdbs AS link_databases, @expected AS link_databases_expected, @linkbad AS link_not_healthy_or_suspended,
       CASE WHEN @members = @expected AND @online = @expected AND @notsynced = 0 AND @suspended = 0
                 AND @primary = N'SQLLAB-SQL6'
                 -- The link and its hidden per-database groups exist only on the AG3 primary.
                 AND (@@SERVERNAME <> @primary OR (@linkrole = N'PRIMARY' AND @linkdbs = @expected AND @linkbad = 0))
            THEN N'OK'
            ELSE N'Review: one or more checks did not match the expected state' END AS result;
