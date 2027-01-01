#!/usr/bin/env bash
# 05b-create-link-cli.sh
# Creates the Managed Instance side of the multiple-database link with Azure CLI (2.90.0 or later),
# following "Extend an Always On availability group to Azure SQL Managed Instance" (Azure CLI tab).
# Prerequisites already in place: multiple-database mode 1 on SQLLAB-SQL5 and SQLLAB-SQL6,
# certificate trust on both replicas and on the MI, Hadr_endpoint NEGOTIATE CERTIFICATE on both, and the
# distributed AG sqllabag3-mi-link on the SQLLabAG3 primary (SQLLAB-SQL6).
# Run once. Do not rerun after a failure without the owner's OK.
set -euo pipefail

ResourceGroupName="<resource-group>"
ManagedInstanceName="<mi-name>"
DAGName="sqllabag3-mi-link"                  # distributed AG name on SQL Server, also the link name
AGNameOnSQLServer="SQLLabAG3"
AGNameOnSQLMI="sqllabag3-mi-link_MI"         # must match the second replica name in the distributed AG on SQL6
DatabaseNames="[{database-name:App01},{database-name:App02},{database-name:App03},{database-name:App04},{database-name:App05},{database-name:App06},{database-name:App07},{database-name:App08},{database-name:App09},{database-name:App10},{database-name:App11},{database-name:App12},{database-name:App13},{database-name:App14},{database-name:App15},{database-name:HR01},{database-name:HR02},{database-name:HR03},{database-name:HR04},{database-name:MigrationDB1},{database-name:MigrationDB2},{database-name:MigrationDB3},{database-name:Sales01},{database-name:Sales02},{database-name:Sales03},{database-name:Sales04},{database-name:Sales05},{database-name:Sales06}]"
SQLEndpointIP="192.168.100.58"               # SQLLabAG3 listener IP, required for a multiple-node AG
EndpointPort="5022"
SQLPartnerEndpoint="TCP://${SQLEndpointIP}:${EndpointPort}"

for var in ResourceGroupName ManagedInstanceName DAGName AGNameOnSQLServer AGNameOnSQLMI DatabaseNames SQLEndpointIP EndpointPort SQLPartnerEndpoint; do
  if [[ "${!var}" == *"<"* ]]; then
    echo "$var still contains a placeholder. Set it before running this script." >&2
    exit 1
  fi
done

# Pre-checks: no link yet, no operation in progress on the MI.
if [ "$(az sql mi link list -g "$ResourceGroupName" --mi "$ManagedInstanceName" --query "length(@)" -o tsv)" != "0" ]; then
  echo "A link already exists on $ManagedInstanceName. Stop." >&2; exit 1
fi
if [ -n "$(az sql mi op list -g "$ResourceGroupName" --mi "$ManagedInstanceName" --query "[?state=='InProgress'].operation" -o tsv)" ]; then
  echo "An operation is in progress on $ManagedInstanceName. Wait and try again." >&2; exit 1
fi

az sql mi link create --resource-group "$ResourceGroupName" --instance-name "$ManagedInstanceName" \
  --name "$DAGName" --partner-availability-group-name "$AGNameOnSQLServer" \
  --instance-availability-group-name "$AGNameOnSQLMI" --databases "$DatabaseNames" \
  --partner-endpoint "$SQLPartnerEndpoint" --instance-link-role Secondary \
  --failover-mode Manual --seeding-mode Automatic --link-mode MultiDatabase --debug 2> create-link-debug.log

az sql mi link show -g "$ResourceGroupName" --mi "$ManagedInstanceName" -n "$DAGName" -o json
