# SSMS wizard path for the SQLLabAG3 Managed Instance link

SSMS 22.12.1 or later is required for multiple-database link mode. The wizard is an alternative to the scripted steps 03 to 05 on the replica where it runs. The wizard exchanges certificates with the current primary only, so the other replica still needs 03 and 04, unless the SSMS preview feature **Enable multi-node availability group support in the Managed Instance link wizard** is turned on (**Tools** > **Manage Preview Features**).

Before the wizard:
- SQL5 and SQL6 are on SQL Server 2022 build 16.0.4335.5, and any earlier distributed AG is removed.
- 00-capture-before and 01-blocker-checks are saved, with no blockers.
- Multiple-database mode is enabled on SQL5 and SQL6 (02-enable-multidb.sql). The wizard shows the mode but cannot turn it on.
- The managed instance uses the `SQLServer2022` update policy.
- The before capture includes the hosts files and DNS forwarders, and SQL5, SQL6 and the laptop resolve `<mi-name>.<dns-zone>.database.windows.net` to `10.20.3.9`.
- The VPN between the lab and Azure is up, and SQL5, SQL6 and the laptop can reach the managed instance on 1433 and 5022.

Connect SSMS to the SQLLabAG3 listener IP, `192.168.100.58,1433`, as the documentation specifies for a multiple-node AG. It connects to the current primary (SQLLAB-SQL6 as last recorded). Connect directly to SQL5 or SQL6 only for settings specific to one replica, such as its certificates, endpoint or link mode.

## Create the link

1. In **Object Explorer**, right-click a SQLLabAG3 database, point to **Azure SQL Managed Instance link**, and select **New...**. The **New SQL Managed Instance link** wizard opens.
2. **Introduction**: select **Next**.
3. **Specify Link Options**: check that multiple-database link mode shows as enabled. Enter the link name `sqllabag3-mi-link` (lowercase letters and hyphens). Select **Next**.
4. **Requirements**: wait for the checks. Fix anything that fails and select **Re-run Validation**. Select **Next**.
5. **Select Databases**: select **SQLLabAG3**, which includes all 28 databases. Do not select standalone databases. Select **Next**.
6. **Specify Secondary Replica**: select **Add secondary replica**, sign in to Azure, and choose the subscription, the resource group and the managed instance. When asked to connect to the MI, use `<mi-name>.<dns-zone>.database.windows.net,1433` and SQL authentication as `<mi-admin-login>`, with the MI admin password.
7. On the **Endpoints** tab, check the SQL Server endpoint is the listener IP and port 5022 (`TCP://192.168.100.58:5022`), and the MI endpoint uses its FQDN on port 5022. Review the other tabs. Select **Next**.
8. **Validation**: all checks succeed. Select **Next**.
9. **Summary**: review. Select **Script** to save the generated script for the record. Before selecting **Finish**, make sure a separate query window on the listener already contains the seeding query from section 03 of `06-monitor.sql`. Select **Finish**, then immediately run and capture that query, because small databases can finish seeding quickly.
10. **Results**: every action has a check mark.

After the wizard, on SQL5 (the replica the wizard did not configure):
- Run 03-certificates.sql parts A, B, E, F and G, and upload the SQL5 certificate with 03-certificates.ps1.
- Run 04-endpoint.sql.

Then check seeding with 06-monitor.sql.

## Planned failover to the MI

Failover to the MI needs the owner's explicit go-ahead at that moment.

1. Stop application writes and confirm they are stopped. Run the pre-checks in 09-planned-failover.sql.
2. In **Object Explorer** on the listener connection, right-click a linked database, point to **Azure SQL Managed Instance link**, and select **Failover...**. The **Failover between SQL Server and Managed Instance** wizard opens.
3. **Introduction**: **Next**.
4. **Choose failover type**: select **Planned failover**.
5. **Sign to Azure and Remote Instance**: sign in to Azure and to the MI. This is required for a planned failover.
6. **Post-Failover Operations**: leave **Remove link after successful failover** unchecked, so the link stays for the failback.
7. **Summary**: **Script** to save the script, then **Finish**.
8. **Results**: check marks.
9. Check the MI is the link primary (06-monitor.sql section 07b, run on the MI).

## Failback to SQL Server

Failback needs the owner's explicit go-ahead at that moment, and the MI must use the SQL Server 2022 update policy.

1. Stop writes on the MI and confirm they are stopped. Run the checks in 10-failback.sql.
2. Connect to the MI. In **Object Explorer**, right-click a linked database, point to **Azure SQL Managed Instance link**, and select **Failover...**.
3. **Choose failover type**: **Planned failover**.
4. Sign in to the remote SQL Server instance when asked.
5. **Post-Failover Operations**: leave the link in place.
6. **Summary**, **Finish**, **Results**.
7. Run 11-post-failback-check.sql on SQL5 and SQL6.

## Drop the link

Right-click the distributed AG for the link > **Delete...**, or right-click a linked database > **Azure SQL Managed Instance link** > **Delete...**. SQL Server must be the primary. The endpoint, certificates and mode still need 07-teardown.sql afterwards.
