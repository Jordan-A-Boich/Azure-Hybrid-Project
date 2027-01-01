-- 04-endpoint.sql
-- Connect to SQLLAB-SQL5 and SQLLAB-SQL6 directly, because each instance has its own endpoint.
-- Run on SQLLAB-SQL5 and on SQLLAB-SQL6, after 03-certificates.sql has created the local certificate
-- and imported the MI certificate and root certificates on that replica.
--
-- Adds certificate authentication to the existing Hadr_endpoint so the local AG keeps Windows
-- authentication and the MI link uses certificate authentication. Encryption stays REQUIRED AES.
--
-- Original values, as last recorded for AG3 (confirm with result set 07 of 00-capture-before.sql
-- and save that output before running this script; 07-teardown.sql part B restores the captured values):
--   Hadr_endpoint, port 5022, connection_auth_desc NEGOTIATE, encryption_algorithm_desc AES,
--   is_encryption_enabled 1, certificate_id 0.
--
-- Re-runnable: if the endpoint already uses the local certificate with NEGOTIATE, CERTIFICATE and AES,
-- nothing is changed.
-- Changing endpoint authentication can briefly interrupt mirroring connections. Run it when the AG is healthy.

SET NOCOUNT ON;
SET XACT_ABORT ON;
USE master;

DECLARE @endpoint sysname = N'Hadr_endpoint';
DECLARE @cert sysname = N'Cert_' + @@SERVERNAME + N'_endpoint';
-- Managed instance settings
DECLARE @mi_name sysname = N'<mi-name>';
DECLARE @mi_fqdn sysname = N'<mi-name>.<dns-zone>.database.windows.net';

IF @mi_fqdn LIKE N'<%'
    THROW 50030, 'Set the managed instance FQDN.', 1;

IF NOT EXISTS (SELECT 1 FROM sys.database_mirroring_endpoints WHERE name = @endpoint)
    THROW 50031, 'Hadr_endpoint was not found on this instance.', 1;

IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = @cert)
BEGIN
    DECLARE @m1 nvarchar(400) = N'Certificate ' + @cert + N' is missing. Run 03-certificates.sql on this replica first.';
    THROW 50032, @m1, 1;
END;

IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = @mi_fqdn)
    THROW 50033, 'The MI certificate is not imported on this replica. Run part E of 03-certificates.sql first.', 1;

-- Before. Save this result.
SELECT N'before' AS stage, @@SERVERNAME AS server_name, e.name, e.state_desc, te.port,
       e.connection_auth_desc, e.certificate_id, c.name AS endpoint_certificate,
       e.is_encryption_enabled, e.encryption_algorithm_desc
FROM sys.database_mirroring_endpoints AS e
LEFT JOIN sys.tcp_endpoints AS te ON te.endpoint_id = e.endpoint_id
LEFT JOIN sys.certificates AS c ON c.certificate_id = e.certificate_id
WHERE e.name = @endpoint;

DECLARE @auth nvarchar(60), @algo nvarchar(60), @certid int, @port int;
SELECT @auth = e.connection_auth_desc, @algo = e.encryption_algorithm_desc,
       @certid = e.certificate_id, @port = te.port
FROM sys.database_mirroring_endpoints AS e
LEFT JOIN sys.tcp_endpoints AS te ON te.endpoint_id = e.endpoint_id
WHERE e.name = @endpoint;

IF @port <> 5022
    PRINT N'Note: the endpoint port is not 5022. Use the actual port in the link endpoints.';

IF @certid = CERT_ID(@cert) AND @auth = N'NEGOTIATE, CERTIFICATE' AND @algo = N'AES'
    PRINT N'Endpoint already uses NEGOTIATE, CERTIFICATE with the local certificate and AES. No change.';
ELSE
BEGIN
    IF @auth NOT IN (N'NEGOTIATE', N'NTLM', N'KERBEROS')
    BEGIN
        DECLARE @m2 nvarchar(400) = N'The endpoint authentication is ' + @auth + N'. Review it against the 00 capture before changing it.';
        THROW 50034, @m2, 1;
    END;

    DECLARE @alter nvarchar(max) =
        N'ALTER ENDPOINT ' + QUOTENAME(@endpoint) + N'
          FOR DATABASE_MIRRORING (
              AUTHENTICATION = WINDOWS NEGOTIATE CERTIFICATE ' + QUOTENAME(@cert) + N',
              ENCRYPTION = REQUIRED ALGORITHM AES
          );';
    EXEC sys.sp_executesql @alter;
    PRINT N'Endpoint altered.';
END;

-- After. Expect connection_auth_desc NEGOTIATE, CERTIFICATE, the local certificate, AES, STARTED.
SELECT N'after' AS stage, @@SERVERNAME AS server_name, e.name, e.state_desc, te.port,
       e.connection_auth_desc, e.certificate_id, c.name AS endpoint_certificate,
       e.is_encryption_enabled, e.encryption_algorithm_desc
FROM sys.database_mirroring_endpoints AS e
LEFT JOIN sys.tcp_endpoints AS te ON te.endpoint_id = e.endpoint_id
LEFT JOIN sys.certificates AS c ON c.certificate_id = e.certificate_id
WHERE e.name = @endpoint;

-- Local AG health after the change: every database on this replica should keep its previous state.
SELECT ag.name AS ag, ar.replica_server_name, DB_NAME(drs.database_id) AS database_name,
       drs.synchronization_state_desc, drs.synchronization_health_desc, drs.is_suspended
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id
LEFT JOIN sys.availability_replicas AS ar ON ar.replica_id = drs.replica_id
WHERE ag.is_distributed = 0
ORDER BY ag.name, ar.replica_server_name, database_name;

SELECT ag.name AS ag, ar.replica_server_name, ars.role_desc, ars.connected_state_desc
FROM sys.availability_replicas AS ar
JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
WHERE ag.is_distributed = 0
ORDER BY ag.name, ar.replica_server_name;
