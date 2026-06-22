#!/bin/bash -e

[ -z "$DEBUG" ] || set -x

set -u

# Enable all stable feature flags.
#
# UPGRADE REQUIREMENT — 3.13 -> 4.x path:
#   Every RabbitMQ 3.13 node MUST have all stable feature flags enabled
#   BEFORE any node in the cluster is upgraded to 4.x. This script must
#   be invoked (and succeed) on all 3.13 nodes as the final step of the
#   3.13 deployment, prior to beginning any 4.x rolling upgrade.
#
#   Failure to pre-enable flags on 3.13 will prevent 4.x nodes from
#   joining the cluster and may require a full cluster restart.
#
# KHEPRI (metadata store, 4.2+):
#   On a new 4.2 cluster, RabbitMQ initializes Khepri automatically.
#   On a cluster upgraded from 3.13 -> 4.2, 'enable_feature_flag all'
#   will include 'khepri_db' once ALL nodes are running 4.2, completing
#   the Khepri migration.
#
# WARNING — 3.13 + Khepri incompatibility:
#   A 3.13 cluster that already has the khepri_db feature flag enabled
#   CANNOT be upgraded to 4.x in place. Use a blue-green deployment
#   instead to migrate such clusters.
echo "Enabling all feature flags"
rabbitmqctl enable_feature_flag all
echo "Feature flags enabled"
