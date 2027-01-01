#!/usr/bin/env bash
# 12-link-failover-cli.sh
# FALLBACK ONLY. Use this script only if the SSMS "Failover between SQL Server and Managed
# Instance" wizard fails AND the owner approves it.
# The approved failover mechanism is the SSMS wizard (Planned failover, keep the link).
#
# Usage:
#   OWNER_GO=yes ./12-link-failover-cli.sh failover    # SQL Server to MI; expects the MI to be Secondary
#   OWNER_GO=yes ./12-link-failover-cli.sh failback    # MI to SQL Server; expects the MI to be Primary
#
# Both run the documented planned failover:
#   az sql mi link failover -g <resource-group> --mi <mi-name> -n sqllabag3-mi-link --failover-type Planned
# ForcedAllowDataLoss is never used.
#
# Before the failover the script prints the link state from az sql mi link show and refuses if:
#   - OWNER_GO is not yes (the owner's live go is required),
#   - the MI role does not match the argument,
#   - the link is not in multiple-database mode,
#   - any managed instance operation is InProgress,
#   - the link does not show 28 databases, all HEALTHY.
# After the failover it prints the link state again.
#
# Learn's best-practices page states that a planned link failover temporarily switches replication
# to synchronous commit and returns to asynchronous afterward, so no manual T-SQL commit-mode
# change is made.
#
# Multiple-database mode gotcha: the distributed AG commit-mode change and FAILOVER statements in
# T-SQL are documented for single-database links only.
#
# The Azure sign-in must already be done (az login).

set -euo pipefail

ResourceGroupName="<resource-group>"
ManagedInstanceName="<mi-name>"
LinkName="sqllabag3-mi-link"
ExpectedDatabases=28

for var in ResourceGroupName ManagedInstanceName LinkName; do
  if [[ "${!var}" == *"<"* ]]; then
    echo "$var still contains a placeholder. Set it before running this script." >&2
    exit 1
  fi
done

usage() {
  echo "Usage: OWNER_GO=yes $0 failover|failback" >&2
  exit 1
}

[ "$#" -eq 1 ] || usage
case "$1" in
  failover) ExpectedRole="Secondary" ;;
  failback) ExpectedRole="Primary" ;;
  *) usage ;;
esac
Action="$1"

if [ "${OWNER_GO:-}" != "yes" ]; then
  echo "The owner's live go is required. Set OWNER_GO=yes only after the owner gives it." >&2
  exit 1
fi

command -v az >/dev/null 2>&1 || { echo "Azure CLI not found." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq not found." >&2; exit 1; }

# Prints the link summary. Sets ROLE, DBCOUNT, HEALTHYCOUNT, LINKMODE.
show_link() {
  local label="$1" json props
  json=$(az sql mi link show -g "$ResourceGroupName" --mi "$ManagedInstanceName" -n "$LinkName" -o json)
  # Accept both the flattened output and an output nested under properties.
  props=$(printf '%s' "$json" | jq -c 'if type == "object" and has("properties") then .properties else . end')
  ROLE=$(printf '%s' "$props" | jq -r '.instanceLinkRole // empty')
  LINKMODE=$(printf '%s' "$props" | jq -r '.linkMode // empty')
  DBCOUNT=$(printf '%s' "$props" | jq -r '(.databases // []) | length')
  HEALTHYCOUNT=$(printf '%s' "$props" | jq -r '[(.databases // [])[] | select(.synchronizationHealth == "HEALTHY")] | length')

  echo "== Link state ($label) =="
  printf '%s' "$props" | jq -r '"instanceLinkRole: \(.instanceLinkRole // "n/a")\npartnerLinkRole:  \(.partnerLinkRole // "n/a")\nreplicationMode:  \(.replicationMode // "n/a")\nlinkMode:         \(.linkMode // "n/a")"'
  echo "databases: $DBCOUNT (expected $ExpectedDatabases), HEALTHY: $HEALTHYCOUNT"
  printf '%s' "$props" | jq -r '[(.databases // [])[] | .replicaState // "n/a"] | group_by(.) | map("\(.[0])=\(length)") | join(", ") | "replicaState: " + .'
  printf '%s' "$props" | jq -r '[(.databases // [])[] | .synchronizationHealth // "n/a"] | group_by(.) | map("\(.[0])=\(length)") | join(", ") | "synchronizationHealth: " + .'
  printf '%s' "$props" | jq -r '(.databases // [])[] | [.databaseName, (.replicaState // "n/a"), (.synchronizationHealth // "n/a"), (.connectedState // "n/a")] | @tsv' | sort | awk -F '\t' '{ printf "  %-16s %-22s %-10s %s\n", $1, $2, $3, $4 }'
}

echo "FALLBACK ONLY: planned $Action of link $LinkName on $ManagedInstanceName."

show_link "before"

if [ "$ROLE" != "$ExpectedRole" ]; then
  echo "Refusing: $Action expects the MI link role $ExpectedRole, but it is '$ROLE'." >&2
  exit 1
fi
if [ "$LINKMODE" != "MultiDatabase" ]; then
  echo "Refusing: link mode is '$LINKMODE', expected MultiDatabase." >&2
  exit 1
fi

InProgress=$(az sql mi op list -g "$ResourceGroupName" --mi "$ManagedInstanceName" --query "[?state=='InProgress'].name" -o tsv)
if [ -n "$InProgress" ]; then
  echo "Refusing: an operation is in progress on $ManagedInstanceName:" >&2
  echo "$InProgress" >&2
  exit 1
fi

if [ "$DBCOUNT" != "$ExpectedDatabases" ]; then
  echo "Refusing: the link shows $DBCOUNT databases; $ExpectedDatabases expected." >&2
  exit 1
fi
if [ "$HEALTHYCOUNT" != "$ExpectedDatabases" ]; then
  echo "Refusing: $HEALTHYCOUNT of $DBCOUNT databases are HEALTHY; $ExpectedDatabases expected." >&2
  exit 1
fi

echo "Running planned $Action..."
az sql mi link failover -g "$ResourceGroupName" --mi "$ManagedInstanceName" -n "$LinkName" --failover-type Planned

show_link "after"
