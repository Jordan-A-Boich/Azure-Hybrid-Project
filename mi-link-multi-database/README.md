# Multi-database Managed Instance link

Scripts for one Managed Instance link that replicates every database in an availability group (SQLLabAG3, 28 databases) from SQL Server 2022 to Azure SQL Managed Instance, including the planned failover to the MI and the failback to SQL Server.

These are lab and demo scripts, tested in one lab. They are not production-ready.

The examples use the lab names SQLLAB-SQL5 and SQLLAB-SQL6 (the AG replicas), SQLLab-DC (the lab DNS server) and the SQLLabAG3 listener 192.168.100.58. The managed instance is in the private subnet 10.20.3.0/24 at 10.20.3.9. DAGTEST-PERFILE is a lab example name for an earlier distributed AG, and DAG-TLogBackup-DAGTEST-PERFILE is its lab log backup job in 21-seeding-logbackup-job.sql. Remove any earlier distributed AG before starting, and change the job name in 21-seeding-logbackup-job.sql to your own log backup job. Replace these with your own names and addresses.

## Prerequisites

- SQL Server 2022 CU28 (16.0.4325.4) or later on every replica, Enterprise or Developer edition. Multiple-database link mode is not available on earlier builds. The lab ran 16.0.4335.5.
- An Always On availability group that is not contained, with a listener. A multiple-database link replicates every database in the AG, so one database that does not meet the requirements blocks the link.
- No other distributed availability group or link on the replicas. Single-database links and multiple-database links cannot be mixed on one instance.
- An Azure SQL Managed Instance with the SQL Server 2022 update policy. Failback to SQL Server 2022 is not supported from an MI with another update policy. The MI needs enough storage for all the AG databases.
- Network connectivity between SQL Server and the MI over the private endpoint: TCP 5022 for the mirroring endpoints, TCP 1433 for client connections, and the redirect ports 11000-11999.
- Name resolution for the MI FQDN from every replica. These scripts use temporary hosts entries, which 00-hosts-dns.ps1 adds and removes.
- Permissions: sysadmin on each SQL Server replica, the MI admin login (or an equivalent login) on the MI, and an Azure role that can manage the MI and its links, such as SQL Managed Instance Contributor. Changing the hosts file needs an elevated PowerShell window.
- Windows PowerShell 5.1 or PowerShell 7 with the SqlServer module (Invoke-Sqlcmd). The Azure steps use Az.Sql 7.1.0 or later (05-create-link.ps1 also needs Az 16.3.0 or later) after Connect-AzAccount. The DNS capture uses the DnsServer module.
- The CLI fallback scripts need Azure CLI 2.90.0 or later, after az login, and jq.
- SSMS with SQLCMD mode turned on (**Query** > **SQLCMD Mode**) for 03-certificates.sql. SSMS 22.12.1 or later is needed for the multiple-database link wizard.
- The Azure root certificates DigiCert Global Root G2 and Microsoft RSA Root Certificate Authority 2017.

## Values to set

Placeholders in angle brackets must be replaced before a script runs. The scripts stop with an error if a placeholder is left in place.

| Value | Where | Meaning |
| --- | --- | --- |
| `<mi-name>` | 01, 03, 04, 05, 05b, 06, 07, 09, 10, 12, 20 | Name of the managed instance |
| `<mi-name>.<dns-zone>.database.windows.net` | 00-hosts-dns.ps1 `-Fqdn`, 01, 03, 04, 05, 06, 07, 09, 10, 20, and `-MiServer` in 09 and 10 | FQDN of the managed instance. `<dns-zone>` is the DNS zone part of the FQDN |
| `<previous-mi-name>.<dns-zone>.database.windows.net` | 07-teardown.sql part C | FQDN of an earlier managed instance used by the same demo. `<previous-mi-name>` is that instance's name. Set @old_mi_fqdn to NULL if there was only one managed instance. |
| `<resource-group>` | 01, 03-certificates.ps1, 05-create-link.ps1, 05b, 07, 10-failback.ps1 `-MiResourceGroup`, 12 | Resource group of the managed instance |
| `MasterKeyPassword` | 03-certificates.sql | sqlcmd variable for the database master key password, used only if master has no master key |
| `CertFolder` | 03-certificates.sql | sqlcmd variable for the folder that holds the exported certificates and the `roots` subfolder |
| `<mi-endpoint-certificate-hex>` | 20-new-mi-prestage.sql | Public key of the MI endpoint certificate, as saved by 03-certificates.ps1 -Action GetMiCert, prefixed with 0x |
| `-MiCredential` | 09-planned-failover.ps1, 10-failback.ps1 | SQL login for the MI. If it is not passed, the script prompts for it |
| `-Credential`, `-SqlCredential`, `-RemoteCredential` | 00-capture-before.ps1, 00-hosts-dns.ps1, 09, 10 | Optional. Only needed when Windows authentication is not used |

Passwords are never stored in these files.

## Run order

1. Capture the starting state: 00-capture-before.ps1, which runs 00-capture-before.sql on each replica and 00-hosts-dns.ps1 -Action Capture.
2. Add the temporary hosts entry for the MI and check name resolution: 00-hosts-dns.ps1 -Action Add, then -Action Check. Check that each replica can reach the MI on 1433 and 5022.
3. Check every AG database against the link requirements: 01-blocker-checks.sql.
4. Enable multiple-database link mode on each replica: 02-enable-multidb.sql.
5. Create the certificate trust: 03-certificates.sql parts A and B on each replica, 03-certificates.ps1 -Action UploadSqlCerts and -Action GetMiCert, then 03-certificates.sql parts E, F and G on each replica.
6. Add certificate authentication to the mirroring endpoint on each replica: 04-endpoint.sql.
7. Optional, if the MI was rebuilt after an earlier link: 20-new-mi-prestage.sql imports the new MI certificate on each replica.
8. Optional, if a log backup job for a distributed AG runs on the primary: 21-seeding-logbackup-job.sql, part Disable, before the MI side of the link is created.
9. Create the distributed AG on the SQL Server primary: 05-create-link.sql.
10. Create the MI side of the link: 05-create-link.ps1, or 05b-create-link-cli.sh with Azure CLI. SSMS-wizard.md describes the SSMS wizard as an alternative to steps 5, 6 and 9 on the primary.
11. Watch seeding until every database is synchronized: 06-monitor.sql. Re-enable the log backup job with 21-seeding-logbackup-job.sql, part Enable, after seeding finishes.
12. Planned failover to the MI: run the pre-checks in 09-planned-failover.ps1 or 09-planned-failover.sql, then fail over with the SSMS wizard (see SSMS-wizard.md). 12-link-failover-cli.sh failover is the fallback if the wizard fails.
13. Planned failback to SQL Server: run the pre-checks in 10-failback.ps1 or 10-failback.sql, then fail back with the SSMS wizard. 12-link-failover-cli.sh failback is the fallback if the wizard fails.
14. Check the AG after the failback: 11-post-failback-check.sql on each replica.
15. Remove the link and restore each replica with 07-teardown.ps1 and 07-teardown.sql: see Teardown below.
16. After the teardown, capture the end state and compare it with the starting state: 00-capture-before.ps1 with the after folder, then 08-compare-after.ps1.
17. Optional: delete the managed instance in Azure, then run 07-teardown.ps1 -Action ShowVirtualCluster before deleting its subnet.

## Scripts

| File | What it does |
| --- | --- |
| 00-capture-before.ps1 | Runs 00-capture-before.sql on each replica, saves each result set as a CSV file, and runs the DNS capture. Read-only. |
| 00-capture-before.sql | Read-only capture of each replica: version, AGs, replicas, endpoints, certificates, master key, logins, permissions, configuration, trace flags, link mode and distributed AGs. |
| 00-hosts-dns.ps1 | Captures the hosts files and DNS settings, and adds, checks or removes the temporary hosts entry for the MI FQDN. |
| 01-blocker-checks.sql | Read-only check of every AG database against the link requirements, with an overall result. |
| 02-enable-multidb.sql | Enables multiple-database link mode on one replica. Run it on every replica. |
| 03-certificates.sql | Creates the master key and the local endpoint certificate, exports the public key, and imports the MI certificate and the Azure root certificates. |
| 03-certificates.ps1 | Uploads the SQL Server certificates to the MI, saves the MI endpoint certificate, lists or removes the server trust certificates on the MI. |
| 04-endpoint.sql | Adds certificate authentication to the existing mirroring endpoint and keeps Windows authentication for the local AG. |
| 05-create-link.sql | Creates the distributed AG for the link on the SQL Server primary. |
| 05-create-link.ps1 | Creates the MI side of the multiple-database link with New-AzSqlInstanceLink. |
| 05b-create-link-cli.sh | Creates the MI side of the link with Azure CLI, as an alternative to 05-create-link.ps1. |
| 06-monitor.sql | Read-only monitoring of link roles, replicas, seeding, per-database link state, queues and lag, on SQL Server and on the MI. |
| 07-teardown.ps1 | Azure and DNS side of the teardown. Removes the MI side of the link, removes server trust certificates, removes hosts entries and conditional forwarders, and checks whether the virtual cluster is gone. Destructive. |
| 07-teardown.sql | SQL Server side of the teardown. Drops the distributed AG and the link certificates, restores the endpoint, and turns off multiple-database link mode. Destructive. |
| 08-compare-after.ps1 | Compares the CSV files from the before and after captures and lists any differences. |
| 08-compare-after.sql | The same capture as 00-capture-before.sql, run after teardown, with the expected differences listed. |
| 09-planned-failover.ps1 | Read-only pre-check for the planned failover to the MI: roles, connections, writes stopped, link health, and matching last_hardened_lsn on both sides. |
| 09-planned-failover.sql | The same pre-checks in T-SQL (parts A and B), plus the checks to run after the failover (part C). |
| 10-failback.ps1 | Read-only pre-check for the planned failback to SQL Server, including the MI update policy. |
| 10-failback.sql | The same pre-checks in T-SQL, run on the MI and on SQL Server. |
| 11-post-failback-check.sql | Read-only check on each replica after the failback. |
| 12-link-failover-cli.sh | Fallback planned failover or failback with Azure CLI. Runs only with OWNER_GO=yes. |
| 20-new-mi-prestage.sql | Imports the endpoint certificate of a new MI, and the root certificates if missing, on each replica. |
| 21-seeding-logbackup-job.sql | Disables the distributed AG log backup job on the primary before seeding and enables it again afterwards, keeping the original state in msdb. |
| SSMS-wizard.md | Steps for creating the link, failing over and failing back with the SSMS wizards. |

## Connections

- Use the AG listener for 01-blocker-checks.sql, 05-create-link.sql, monitoring on the primary, 07-teardown.sql part A, and 09 parts A and C.
- Connect directly to each replica for anything specific to one instance: the captures (00 and 08), 02, 03, 04, 07-teardown.sql parts A2 to G, and 11.
- Connect to the MI FQDN for the MI sections of 06, 09 part B and 10 parts A to D.

## Multiple-database mode and the failover checks

In multiple-database mode, the distributed AG has no per-database rows in sys.dm_hadr_database_replica_states. Each link database is tracked by a hidden per-database group whose group_id is not listed in sys.availability_groups. 09-planned-failover and 10-failback read those hidden per-database groups to compare last_hardened_lsn on SQL Server and the MI. If the hidden groups are empty, which can happen while the MI is the link primary, 10-failback.ps1 falls back to the local SQLLabAG3 rows on SQL Server.

## References

- [Extend an Always On availability group to Azure SQL Managed Instance](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/managed-instance-link-extend-availability-group?view=azuresql)
- [Managed Instance link overview](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/managed-instance-link-feature-overview?view=azuresql)
- [Configure link with SSMS](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/managed-instance-link-configure-how-to-ssms?view=azuresql)
- [Fail over link](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/managed-instance-link-failover-how-to?view=azuresql)
- [Managed Instance update policy](https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/update-policy?view=azuresql)

## Teardown

The teardown scripts are destructive. They remove the link and its distributed AG, drop certificates, and can drop the database master key in master. Removing the link makes the copies on the MI independent read-write databases. The scripts do not drop SQLLabAG3, any AG database, or the managed instance itself.

SQL Server must be the primary of the link before teardown starts. If the MI is the primary, fail back first (10-failback). Run the steps of 07-teardown.ps1 and 07-teardown.sql in this order, and run 07-teardown.sql one part at a time:

1. 07-teardown.ps1 -Action RemoveLink removes the link on each managed instance. It refuses if a managed instance is the primary.
2. 07-teardown.ps1 -Action ShowLink confirms the link is gone. Set the confirmation flags in 07-teardown.sql and run part A on the primary, then part A2 on the secondary if the distributed AG remains there.
3. 07-teardown.sql part B on each replica restores the mirroring endpoint to the authentication recorded in the 00 capture.
4. Part C on each replica drops the link certificates. Drop the root certificates only if they were imported for the link.
5. Part D on each replica drops the database master key only if @drop_master_key is set to 1. Do this only if 03-certificates.sql created the master key.
6. Part E on each replica turns off multiple-database link mode.
7. Part F on each replica turns off trace flags 1800 and 9567, if they were turned on for the demo.
8. If a managed instance is kept, 07-teardown.ps1 -Action RemoveSqlCerts removes all server trust certificates from each listed dedicated demo instance.
9. Part G on SQLLAB-SQL6 re-enables the log backup job, if 21-seeding-logbackup-job.sql was used. In 07-teardown.sql the job is `DAG-TLogBackup-DAGTEST-PERFILE`, a lab example name; change it to your own job.
10. 07-teardown.ps1 -Action RemoveDns -Fqdn <mi-name>.<dns-zone>.database.windows.net, run in elevated PowerShell, removes every marked temporary hosts entry on SQL5, SQL6 and the laptop, because no -Ip is given, and removes the conditional forwarder for that FQDN and its DNS zone if it was not in the before capture. If the demo used managed instances in more than one DNS zone, run this command separately for one FQDN in each zone.
11. Run 00-capture-before.ps1 -OutputFolder .\capture\after, then 08-compare-after.ps1. 08-compare-after.sql is the same after capture for running by hand.
12. After the comparison, the managed instance can be deleted in Azure. Run 07-teardown.ps1 -Action ShowVirtualCluster and delete the subnet only after this check passes.

07-teardown.ps1 parameters:

| Parameter | Meaning |
| --- | --- |
| `-Action` | Required: RemoveLink, ShowLink, RemoveSqlCerts, RemoveDns or ShowVirtualCluster. |
| `-ResourceGroup`, `-ManagedInstance` | Required for every action except RemoveDns. -ManagedInstance takes one or more names. |
| `-LinkName` | Link name. Default sqllabag3-mi-link. |
| `-DedicatedDemoInstance` | Instances from which RemoveSqlCerts may remove every server trust certificate. List only instances dedicated to the demo. |
| `-Fqdn`, `-Ip` | RemoveDns. Without -Ip, -Fqdn removes every marked hosts entry and the conditional forwarder for that FQDN and its DNS zone. Run it once per DNS zone. Add -Ip to remove only that one hosts entry. |
| `-BaselineFolder` | Before capture used to keep conditional forwarders that existed before the demo. Default capture\before next to the script. |
| `-RemoteCredential` | Optional credential for PowerShell remoting during RemoveDns. |
| `-SubnetId` | ShowVirtualCluster. Full resource ID of the managed instance subnet, used to find its virtual cluster. |
| `-VirtualClusterResourceGroup` | Optional network resource group to check as well. ShowVirtualCluster always lists the whole subscription. |

Before running 07-teardown.sql part C, replace @mi_fqdn and @old_mi_fqdn. Set @old_mi_fqdn to NULL if the demo used only one managed instance. Part C stops if a placeholder is left in place. It drops only the certificates named exactly as those FQDNs, plus the local link certificate and, if @drop_roots is 1, the root certificates.
