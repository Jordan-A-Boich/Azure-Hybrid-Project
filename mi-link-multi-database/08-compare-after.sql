-- 08-compare-after.sql
-- Read-only. Run on SQLLAB-SQL5 and SQLLAB-SQL6 after teardown.
-- This is the same capture as 00-capture-before.sql. Save every result set, then compare with
-- 08-compare-after.ps1.
--
-- Expected differences from the 00 capture:
--   none, if teardown restored the endpoint, dropped the link certificates, and set the mode back to 0.
--   Sales01, Sales02 and HR01 may show as resumed if they were resumed after the 00 capture and the
--   owner decided to leave them resumed. Note that rather than treating it as a fault.
--   The build stays at 16.0.4335.5. Do not roll back the CU.
--   After a failover and failback, result set 05 can briefly show SYNCHRONIZING. Wait until 11
--   reports OK on SQL5 and SQL6, and AG3 is synchronized, before running this capture.
--   A persistent difference, such as a changed primary replica, still needs review.

-- Connect to each instance directly, not through the listener, because the capture records
-- instance-specific state (endpoints, certificates, mode) for each replica.
-- Save every result set (Results to File, or 00-capture-before.ps1, which writes one CSV per result set).

-- Volatile values (synchronization state, suspend state, database state) are captured too. If they
-- differ afterward, check whether the difference is expected before treating it as a problem.
--
-- Result sets, in order:
--   01 server and version          08 endpoint permissions       15 server configuration
--   02 availability groups         09 certificates in master     16 trace flags
--   03 replicas                    10 database master key        17 multiple-database link mode
--   04 AG databases                11 logins                     18 distributed AG membership
--   05 database replica states     12 login server roles         19 databases on the instance
--   06 listeners                   13 server permissions
--   07 endpoints                   14 database permissions in master

-- Also run 00-hosts-dns.ps1 -Action Capture -OutputFolder .\capture\after.
-- All four DNS-*.csv files must match the before capture, with no temporary MI hosts entry left.
-- 00-capture-before.ps1 does this automatically unless -SkipDnsCapture is used.

SET NOCOUNT ON;
USE master;

-- 01 server and version
SELECT N'01 server' AS result_set, @@SERVERNAME AS server_name,
       CAST(SERVERPROPERTY('MachineName') AS nvarchar(128)) AS machine_name,
       CAST(SERVERPROPERTY('InstanceName') AS nvarchar(128)) AS instance_name,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS product_version,
       CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(128)) AS product_level,
       CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(128)) AS product_update_level,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
       SERVERPROPERTY('EngineEdition') AS engine_edition,
       SERVERPROPERTY('IsHadrEnabled') AS is_hadr_enabled,
       SERVERPROPERTY('Collation') AS collation,
       @@VERSION AS version_text;

-- 02 availability groups, including distributed AGs
SELECT N'02 availability groups' AS result_set, name, group_id, is_distributed, is_contained,
       cluster_type_desc, automated_backup_preference_desc, failure_condition_level, health_check_timeout,
       db_failover, required_synchronized_secondaries_to_commit
FROM sys.availability_groups
ORDER BY name;

-- 03 replicas and their settings
SELECT N'03 replicas' AS result_set, ag.name AS ag, ag.is_distributed, ar.replica_server_name,
       ar.endpoint_url, ar.availability_mode_desc, ar.failover_mode_desc, ar.seeding_mode_desc,
       ar.session_timeout, ar.secondary_role_allow_connections_desc, ar.backup_priority,
       ar.primary_role_allow_connections_desc, ar.read_only_routing_url
FROM sys.availability_replicas AS ar
JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id
ORDER BY ag.name, ar.replica_server_name;

-- 04 AG database membership
SELECT N'04 ag databases' AS result_set, ag.name AS ag, ag.is_distributed, adc.database_name
FROM sys.availability_databases_cluster AS adc
JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
ORDER BY ag.name, adc.database_name;

-- 05 database replica states
SELECT N'05 database replica states' AS result_set, ag.name AS ag, ar.replica_server_name,
       DB_NAME(drs.database_id) AS database_name, drs.is_local, drs.is_primary_replica,
       drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.is_suspended, drs.suspend_reason_desc, d.state_desc, d.recovery_model_desc
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id
LEFT JOIN sys.availability_replicas AS ar ON ar.replica_id = drs.replica_id
JOIN sys.databases AS d ON d.database_id = drs.database_id
ORDER BY ag.name, ar.replica_server_name, database_name;

-- 06 listeners
SELECT N'06 listeners' AS result_set, ag.name AS ag, l.dns_name, l.port, ip.ip_address,
       ip.ip_subnet_mask, ip.is_dhcp, ip.state_desc
FROM sys.availability_group_listeners AS l
JOIN sys.availability_groups AS ag ON ag.group_id = l.group_id
LEFT JOIN sys.availability_group_listener_ip_addresses AS ip ON ip.listener_id = l.listener_id
ORDER BY ag.name, l.dns_name, ip.ip_address;

-- 07 database mirroring endpoints: record authentication and encryption for the teardown
SELECT N'07 endpoints' AS result_set, e.name, e.endpoint_id, e.protocol_desc, e.type_desc, e.state_desc,
       te.port, te.ip_address, e.role_desc, e.connection_auth_desc, e.certificate_id,
       c.name AS endpoint_certificate, e.is_encryption_enabled, e.encryption_algorithm_desc
FROM sys.database_mirroring_endpoints AS e
LEFT JOIN sys.tcp_endpoints AS te ON te.endpoint_id = e.endpoint_id
LEFT JOIN sys.certificates AS c ON c.certificate_id = e.certificate_id
ORDER BY e.name;

-- 08 endpoint permissions
SELECT N'08 endpoint permissions' AS result_set, e.name AS endpoint_name,
       pr.name AS grantee, pe.permission_name, pe.state_desc
FROM sys.server_permissions AS pe
JOIN sys.endpoints AS e ON e.endpoint_id = pe.major_id
JOIN sys.server_principals AS pr ON pr.principal_id = pe.grantee_principal_id
WHERE pe.class = 105
ORDER BY e.name, pr.name, pe.permission_name;

-- 09 certificates in master
SELECT N'09 certificates' AS result_set, name, certificate_id, principal_id, subject,
       start_date, expiry_date, pvt_key_encryption_type_desc, issuer_name, thumbprint
FROM sys.certificates
ORDER BY name;

-- 10 database master key in master
SELECT N'10 database master key' AS result_set,
       CASE WHEN EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
            THEN 1 ELSE 0 END AS master_key_exists,
       (SELECT create_date FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##') AS create_date;

-- 11 logins
SELECT N'11 logins' AS result_set, name, type_desc, is_disabled, default_database_name,
       create_date, modify_date
FROM sys.server_principals
WHERE type IN ('S', 'U', 'G', 'E', 'X', 'C', 'K')
ORDER BY name;

-- 12 login server role membership
SELECT N'12 server roles' AS result_set, r.name AS role_name, m.name AS member_name
FROM sys.server_role_members AS rm
JOIN sys.server_principals AS r ON r.principal_id = rm.role_principal_id
JOIN sys.server_principals AS m ON m.principal_id = rm.member_principal_id
ORDER BY r.name, m.name;

-- 13 server-level permissions other than the defaults
SELECT N'13 server permissions' AS result_set, pr.name AS grantee, pe.permission_name, pe.state_desc,
       pe.class_desc
FROM sys.server_permissions AS pe
JOIN sys.server_principals AS pr ON pr.principal_id = pe.grantee_principal_id
WHERE pe.class <> 105
ORDER BY pr.name, pe.permission_name;

-- 14 users and permissions in master (certificate logins created for the link live here)
SELECT N'14 master users' AS result_set, name, type_desc, authentication_type_desc, create_date
FROM sys.database_principals
WHERE type IN ('S', 'U', 'G', 'C', 'K', 'E', 'X')
ORDER BY name;

-- 15 server configuration
SELECT N'15 server configuration' AS result_set, name, value, value_in_use, is_dynamic, is_advanced
FROM sys.configurations
ORDER BY name;

-- 16 trace flags currently enabled
CREATE TABLE #tf (TraceFlag int, Status bit, Global bit, Session bit);
INSERT INTO #tf EXEC (N'DBCC TRACESTATUS WITH NO_INFOMSGS');
SELECT N'16 trace flags' AS result_set, TraceFlag, Status, Global, Session FROM #tf ORDER BY TraceFlag;
DROP TABLE #tf;

-- 17 multiple-database link mode. The procedure exists only on builds that support the mode
-- (SQL Server 2022 CU28 or later). It returns 1 when enabled and 0 when disabled.
IF OBJECT_ID(N'sys.sp_multidb_milink') IS NOT NULL
BEGIN
    CREATE TABLE #mode (multidb_milink int);
    INSERT INTO #mode EXEC sys.sp_multidb_milink;
    SELECT N'17 multiple-database link mode' AS result_set, multidb_milink FROM #mode;
    DROP TABLE #mode;
END
ELSE
    SELECT N'17 multiple-database link mode' AS result_set,
           CAST(NULL AS int) AS multidb_milink,
           N'sys.sp_multidb_milink is not available on this build' AS note;

-- 18 distributed AGs and their member AGs
SELECT N'18 distributed ag' AS result_set, dag.name AS distributed_ag,
       ar.replica_server_name AS member_ag, ar.endpoint_url, ar.availability_mode_desc,
       ar.failover_mode_desc, ar.seeding_mode_desc, ar.session_timeout
FROM sys.availability_groups AS dag
JOIN sys.availability_replicas AS ar ON ar.group_id = dag.group_id
WHERE dag.is_distributed = 1
ORDER BY dag.name, ar.replica_server_name;

-- 19 every database on the instance
SELECT N'19 databases' AS result_set, name, database_id, state_desc, recovery_model_desc,
       compatibility_level, containment_desc, is_read_only, is_encrypted, replica_id
FROM sys.databases
ORDER BY name;
