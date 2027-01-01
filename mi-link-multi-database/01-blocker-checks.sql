-- 01-blocker-checks.sql
-- Read-only. Run through the SQLLabAG3 listener 192.168.100.58,1433, which connects to the current primary.
-- Checks every database in SQLLabAG3 against the Managed Instance link requirements.
-- A multiple-database link replicates every database in the AG, so one blocked database blocks the link.
--
-- Result sets:
--   01 server, version, edition, role
--   02 AG properties (contained, distributed)
--   03 per-database checks
--   04 per-database summary: blocker / warning / OK
--   05 databases on the instance that are not in SQLLabAG3 (not replicated by the link)
--   06 overall result

SET NOCOUNT ON;
USE master;

-- Managed instance settings. Replace the angle-bracket placeholders before running.
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';
DECLARE @mi_ip nvarchar(45) = N'10.20.3.9';
DECLARE @mi_ag sysname = N'sqllabag3-mi-link_MI';

DECLARE @ag sysname = N'SQLLabAG3';
DECLARE @expected_databases int = 28;
-- Target: the paid managed instance @mi_name, next-gen General Purpose, 4 vCores, 32 GB storage.
-- GeneralPurpose is retained here because memory-optimized filegroups require Business Critical.
-- Target MI service tier: GeneralPurpose (default), NextGenGeneralPurpose or BusinessCritical.
DECLARE @mi_tier nvarchar(30) = N'GeneralPurpose';
-- Set to 1 only after every TDE protector of these databases has been migrated to the MI.
DECLARE @tde_protector_migrated bit = 0;

IF @mi_tier IS NULL OR @mi_tier NOT IN (N'GeneralPurpose', N'NextGenGeneralPurpose', N'BusinessCritical')
    THROW 50000, 'Set @mi_tier to GeneralPurpose, NextGenGeneralPurpose or BusinessCritical.', 1;

-- Documented database limits: 100 for General Purpose and Business Critical,
-- 500 for Next-gen General Purpose. The default uses the lower limit.
DECLARE @mi_database_limit int = CASE WHEN @mi_tier = N'NextGenGeneralPurpose' THEN 500 ELSE 100 END;
IF @mi_name LIKE N'<%' OR @mi_fqdn LIKE N'<%' OR @mi_ip LIKE N'<%'
    THROW 50002, 'Set the managed instance name, FQDN and private IP.', 1;

DECLARE @mi_storage_gb decimal(10, 2) = 32; -- storage of the target managed instance
DECLARE @target_version varchar(20) = '16.0.4335.5';
DECLARE @minimum_version varchar(20) = '16.0.4325.4';  -- SQL Server 2022 CU28

-- 01 server, version, edition, role
SELECT N'00 target managed instance' AS result_set, @mi_name AS managed_instance,
       @mi_fqdn AS managed_instance_fqdn, @mi_ip AS private_ip, @mi_ag AS mi_availability_group;

SELECT N'01 server' AS result_set, @@SERVERNAME AS server_name,
       CAST(SERVERPROPERTY('ProductVersion') AS varchar(20)) AS product_version,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
       CASE WHEN CAST(SERVERPROPERTY('ProductVersion') AS varchar(20)) = @target_version THEN N'OK: target build'
            WHEN PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(20)), 2) > PARSENAME(@minimum_version, 2)
              OR (PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(20)), 2) = PARSENAME(@minimum_version, 2)
                  AND PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS varchar(20)), 1) >= PARSENAME(@minimum_version, 1))
            THEN N'OK: CU28 or later'
            ELSE N'BLOCKER: below SQL Server 2022 CU28 (16.0.4325.4)' END AS version_check,
       CASE WHEN CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) LIKE N'%Enterprise%'
              OR CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) LIKE N'%Developer%'
            THEN N'OK' ELSE N'BLOCKER: multiple-database mode needs Enterprise or Developer' END AS edition_check,
       (SELECT ags.primary_replica
        FROM sys.dm_hadr_availability_group_states AS ags
        JOIN sys.availability_groups AS ag ON ag.group_id = ags.group_id
        WHERE ag.name = @ag) AS ag_primary_replica,
       CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups WHERE is_distributed = 1)
            THEN N'BLOCKER or review: a distributed AG is present (DAGTEST-PERFILE should be removed first)'
            ELSE N'OK: no distributed AG' END AS distributed_ag_check;

-- 02 AG properties
SELECT N'02 ag' AS result_set, ag.name, ag.is_contained, ag.is_distributed, ag.cluster_type_desc,
       CASE WHEN ag.is_contained = 1 THEN N'BLOCKER: contained availability groups are not supported'
            ELSE N'OK' END AS contained_check,
       (SELECT COUNT(*) FROM sys.availability_databases_cluster AS adc WHERE adc.group_id = ag.group_id) AS database_count,
       CASE WHEN (SELECT COUNT(*) FROM sys.availability_databases_cluster AS adc WHERE adc.group_id = ag.group_id) > @mi_database_limit
            THEN N'BLOCKER: more databases than the MI limit' ELSE N'OK' END AS count_check
FROM sys.availability_groups AS ag
WHERE ag.name = @ag;

IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @ag)
    THROW 50001, 'SQLLabAG3 is not present on this instance.', 1;

-- Per-database facts
IF OBJECT_ID('tempdb..#db') IS NOT NULL DROP TABLE #db;
CREATE TABLE #db
(
    database_name sysname NOT NULL PRIMARY KEY,
    database_id int NULL,
    state_desc nvarchar(60) NULL,
    recovery_model_desc nvarchar(60) NULL,
    compatibility_level tinyint NULL,
    containment_desc nvarchar(60) NULL,
    is_encrypted bit NULL,
    is_broker_enabled bit NULL,
    is_cdc_enabled bit NULL,
    is_published bit NULL,
    is_merge_published bit NULL,
    is_subscribed bit NULL,
    log_reuse_wait_desc nvarchar(60) NULL,
    is_accelerated_database_recovery_on bit NULL,
    data_mb decimal(18, 2) NULL,
    log_mb decimal(18, 2) NULL,
    filestream_files int NULL,
    memory_optimized_filegroups int NULL,
    memory_optimized_files int NULL,
    log_files int NULL,
    tde_state tinyint NULL,
    full_backups int NULL,
    pvs_filegroup_id smallint NULL,
    local_sync nvarchar(60) NULL,
    local_suspended bit NULL,
    secondary_not_synced int NULL,
    secondary_suspended int NULL
);

INSERT INTO #db (database_name, database_id)
SELECT adc.database_name, DB_ID(adc.database_name)
FROM sys.availability_databases_cluster AS adc
JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
WHERE ag.name = @ag;

UPDATE x
SET state_desc = d.state_desc,
    recovery_model_desc = d.recovery_model_desc,
    compatibility_level = d.compatibility_level,
    containment_desc = d.containment_desc,
    is_encrypted = d.is_encrypted,
    is_broker_enabled = d.is_broker_enabled,
    is_cdc_enabled = d.is_cdc_enabled,
    is_published = d.is_published,
    is_merge_published = d.is_merge_published,
    is_subscribed = d.is_subscribed,
    log_reuse_wait_desc = d.log_reuse_wait_desc,
    is_accelerated_database_recovery_on = d.is_accelerated_database_recovery_on
FROM #db AS x
JOIN sys.databases AS d ON d.database_id = x.database_id;

UPDATE x
SET data_mb = f.data_mb, log_mb = f.log_mb, filestream_files = f.filestream_files,
    memory_optimized_files = f.memory_optimized_files, log_files = f.log_files
FROM #db AS x
CROSS APPLY
(
    SELECT SUM(CASE WHEN mf.type = 0 THEN mf.size ELSE 0 END) * 8.0 / 1024 AS data_mb,
           SUM(CASE WHEN mf.type = 1 THEN mf.size ELSE 0 END) * 8.0 / 1024 AS log_mb,
           SUM(CASE WHEN mf.type = 2 THEN 1 ELSE 0 END) AS filestream_files,
           SUM(CASE WHEN mf.type = 4 THEN 1 ELSE 0 END) AS memory_optimized_files,
           SUM(CASE WHEN mf.type = 1 THEN 1 ELSE 0 END) AS log_files
    FROM sys.master_files AS mf
    WHERE mf.database_id = x.database_id
) AS f;

UPDATE x
SET tde_state = dek.encryption_state
FROM #db AS x
JOIN sys.dm_database_encryption_keys AS dek ON dek.database_id = x.database_id;

UPDATE x
SET full_backups = b.cnt
FROM #db AS x
CROSS APPLY
(
    SELECT COUNT(*) AS cnt
    FROM msdb.dbo.backupset AS bs
    WHERE bs.database_name = x.database_name AND bs.type = 'D'
) AS b;

-- Local replica state and the other replicas' state
UPDATE x
SET local_sync = drs.synchronization_state_desc, local_suspended = drs.is_suspended
FROM #db AS x
JOIN sys.dm_hadr_database_replica_states AS drs ON drs.database_id = x.database_id AND drs.is_local = 1
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id AND ag.name = @ag;

UPDATE x
SET secondary_not_synced = s.not_synced, secondary_suspended = s.suspended
FROM #db AS x
CROSS APPLY
(
    SELECT SUM(CASE WHEN drs.synchronization_state_desc <> N'SYNCHRONIZED' THEN 1 ELSE 0 END) AS not_synced,
           SUM(CASE WHEN drs.is_suspended = 1 THEN 1 ELSE 0 END) AS suspended
    FROM sys.dm_hadr_database_replica_states AS drs
    JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id AND ag.name = @ag
    JOIN sys.availability_databases_cluster AS adc
      ON adc.group_id = ag.group_id AND adc.group_database_id = drs.group_database_id
    WHERE drs.is_local = 0 AND adc.database_name = x.database_name
) AS s;

-- Memory-optimized filegroups, FileTables and the ADR persistent version store filegroup are per database.
DECLARE @name sysname, @sql nvarchar(max);
WHILE EXISTS (SELECT 1 FROM #db WHERE database_id IS NOT NULL AND state_desc = N'ONLINE' AND memory_optimized_filegroups IS NULL)
BEGIN
    SELECT TOP (1) @name = database_name FROM #db
    WHERE database_id IS NOT NULL AND state_desc = N'ONLINE' AND memory_optimized_filegroups IS NULL
    ORDER BY database_name;

    SET @sql = N'USE ' + QUOTENAME(@name) + N';
        UPDATE #db SET memory_optimized_filegroups = (SELECT COUNT(*) FROM sys.filegroups WHERE type = ''FX'')
        WHERE database_name = @n;
        UPDATE #db SET filestream_files = filestream_files + (SELECT COUNT(*) FROM sys.tables WHERE is_filetable = 1)
        WHERE database_name = @n;
        IF (SELECT is_accelerated_database_recovery_on FROM #db WHERE database_name = @n) = 1
            UPDATE #db SET pvs_filegroup_id =
                (SELECT TOP (1) pvs_filegroup_id FROM sys.dm_tran_persistent_version_store_stats)
            WHERE database_name = @n;';
    BEGIN TRY
        EXEC sys.sp_executesql @sql, N'@n sysname', @n = @name;
    END TRY
    BEGIN CATCH
        PRINT N'Could not read ' + @name + N': ' + ERROR_MESSAGE();
        UPDATE #db SET memory_optimized_filegroups = -1 WHERE database_name = @name;
    END CATCH;
END;

-- 03 per-database checks
SELECT N'03 per database' AS result_set, database_name, state_desc, recovery_model_desc,
       data_mb, log_mb, data_mb + log_mb AS total_mb,
       filestream_files, memory_optimized_filegroups, memory_optimized_files, log_files,
       is_encrypted, tde_state, full_backups, compatibility_level, containment_desc,
       is_accelerated_database_recovery_on, pvs_filegroup_id, is_broker_enabled,
       is_cdc_enabled, is_published, is_merge_published, is_subscribed, log_reuse_wait_desc,
       local_sync, local_suspended, secondary_not_synced, secondary_suspended
FROM #db
ORDER BY database_name;

-- 04 summary
IF OBJECT_ID('tempdb..#sum') IS NOT NULL DROP TABLE #sum;
SELECT database_name,
       CASE
         WHEN database_id IS NULL OR state_desc <> N'ONLINE' THEN N'BLOCKER'
         WHEN recovery_model_desc <> N'FULL' THEN N'BLOCKER'
         WHEN ISNULL(filestream_files, 0) > 0 THEN N'BLOCKER'
         WHEN ISNULL(log_files, 0) > 1 THEN N'BLOCKER'
         WHEN ISNULL(full_backups, 0) = 0 THEN N'BLOCKER'
         WHEN local_suspended = 1 OR ISNULL(secondary_suspended, 0) > 0 THEN N'BLOCKER'
         WHEN (ISNULL(memory_optimized_filegroups, 0) > 0 OR ISNULL(memory_optimized_files, 0) > 0) AND @mi_tier <> N'BusinessCritical' THEN N'BLOCKER'
         WHEN (ISNULL(tde_state, 0) IN (2, 3, 4, 5, 6) OR is_encrypted = 1) AND ISNULL(@tde_protector_migrated, 0) <> 1 THEN N'BLOCKER'
         WHEN memory_optimized_filegroups = -1 THEN N'BLOCKER'
         WHEN ISNULL(memory_optimized_filegroups, 0) > 0 OR ISNULL(memory_optimized_files, 0) > 0 THEN N'WARNING'
         WHEN ISNULL(secondary_not_synced, 0) > 0 THEN N'WARNING'
         WHEN is_accelerated_database_recovery_on = 1 AND ISNULL(pvs_filegroup_id, 1) <> 1 THEN N'WARNING'
         WHEN is_broker_enabled = 0 THEN N'WARNING'
         WHEN is_cdc_enabled = 1 OR is_published = 1 OR is_merge_published = 1 THEN N'WARNING'
         WHEN containment_desc <> N'NONE' THEN N'WARNING'
         ELSE N'OK'
       END AS result,
       STUFF(
         CASE WHEN database_id IS NULL OR state_desc <> N'ONLINE' THEN N'; database is not online on this instance' ELSE N'' END
       + CASE WHEN recovery_model_desc <> N'FULL' THEN N'; recovery model is not FULL' ELSE N'' END
       + CASE WHEN ISNULL(filestream_files, 0) > 0 THEN N'; FILESTREAM or FileTable present (not supported on MI)' ELSE N'' END
       + CASE WHEN ISNULL(log_files, 0) > 1 THEN N'; multiple log files (not supported on MI)' ELSE N'' END
       + CASE WHEN ISNULL(full_backups, 0) = 0 THEN N'; no full backup in msdb backup history' ELSE N'' END
       + CASE WHEN local_suspended = 1 OR ISNULL(secondary_suspended, 0) > 0 THEN N'; data movement suspended on a replica' ELSE N'' END
       + CASE WHEN ISNULL(memory_optimized_filegroups, 0) > 0 OR ISNULL(memory_optimized_files, 0) > 0
            THEN CASE WHEN @mi_tier <> N'BusinessCritical'
                      THEN N'; memory-optimized filegroup (needs Business Critical on MI; target is ' + @mi_tier + N')'
                      ELSE N'; memory-optimized filegroup (target is Business Critical; check memory capacity)' END
            ELSE N'' END
       + CASE WHEN memory_optimized_filegroups = -1 THEN N'; database could not be read for filegroup checks' ELSE N'' END
       + CASE WHEN ISNULL(tde_state, 0) IN (2, 3, 4, 5, 6) OR is_encrypted = 1
            THEN CASE WHEN ISNULL(@tde_protector_migrated, 0) <> 1
                      THEN N'; TDE: migrate the protector to MI before the link (blocker until done)'
                      ELSE N'; TDE: protector marked as migrated to MI' END
            ELSE N'' END
       + CASE WHEN ISNULL(secondary_not_synced, 0) > 0 THEN N'; a secondary replica is not SYNCHRONIZED' ELSE N'' END
       + CASE WHEN is_accelerated_database_recovery_on = 1 AND ISNULL(pvs_filegroup_id, 1) <> 1 THEN N'; ADR persistent version store is not in PRIMARY' ELSE N'' END
       + CASE WHEN is_broker_enabled = 0 THEN N'; Service Broker disabled (stays disabled on MI)' ELSE N'' END
       + CASE WHEN is_cdc_enabled = 1 OR is_published = 1 OR is_merge_published = 1 THEN N'; CDC or replication publisher (reconfigure after a failover)' ELSE N'' END
       + CASE WHEN containment_desc <> N'NONE' THEN N'; partial containment' ELSE N'' END
       , 1, 2, N'') AS reasons
INTO #sum
FROM #db;

SELECT N'04 summary' AS result_set, database_name, result, ISNULL(reasons, N'') AS reasons
FROM #sum
ORDER BY CASE result WHEN N'BLOCKER' THEN 1 WHEN N'WARNING' THEN 2 ELSE 3 END, database_name;

-- 05 user databases not in SQLLabAG3. The link does not replicate them.
SELECT N'05 not in ag' AS result_set, d.name AS database_name, d.state_desc, d.recovery_model_desc
FROM sys.databases AS d
WHERE d.database_id > 4
  AND NOT EXISTS (SELECT 1 FROM #db AS x WHERE x.database_name = d.name)
ORDER BY d.name;

-- 06 overall
DECLARE @total_gb decimal(18, 2) = (SELECT SUM(ISNULL(data_mb, 0) + ISNULL(log_mb, 0)) / 1024 FROM #db);
SELECT N'06 overall' AS result_set,
       @mi_tier AS target_mi_tier,
       @mi_database_limit AS mi_database_limit,
       (SELECT COUNT(*) FROM #db) AS database_count,
       @expected_databases AS expected_database_count,
       (SELECT COUNT(*) FROM #sum WHERE result = N'BLOCKER') AS blockers,
       (SELECT COUNT(*) FROM #sum WHERE result = N'WARNING') AS warnings,
       @total_gb AS total_gb,
       @mi_storage_gb AS mi_storage_gb,
       CASE WHEN (SELECT COUNT(*) FROM #db) <> @expected_databases THEN N'Review: database count differs from 28'
            WHEN (SELECT COUNT(*) FROM #sum WHERE result = N'BLOCKER') > 0 THEN N'BLOCKER: fix before creating the link'
            WHEN @total_gb >= @mi_storage_gb THEN N'Data exceeds MI storage: scale with az sql mi update -g <resource-group> -n ' + @mi_name + N' --storage <new size in GB>; a multi-database link cannot take a subset.'
            WHEN @total_gb > @mi_storage_gb * 0.5 THEN N'Review: databases use more than half of the managed instance storage'
            WHEN (SELECT COUNT(*) FROM #sum WHERE result = N'WARNING') > 0 THEN N'WARNING: review before creating the link'
            ELSE N'OK' END AS overall;
