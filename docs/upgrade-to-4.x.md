# Upgrading to RabbitMQ 4.x

This guide covers the operator steps required to upgrade a cf-rabbitmq-release
deployment from RabbitMQ 3.12 (or earlier) to 4.2.

## Mandatory Upgrade Path

You cannot jump directly from RabbitMQ 3.12 to 4.x. The required path is:

```
3.12 → 3.13 → 4.2
```

Attempting to upgrade a 3.12 cluster to 4.2 in a single deploy will fail because
RabbitMQ 4.0 dropped internal migration code that 3.13 provides.

## Phase 1: Upgrade to 3.13.7

### 1.1 Set the version properties

```yaml
properties:
  rabbitmq-server:
    version: "3.13"
    erlang_major_version: 26
```

### 1.2 Deploy and verify

Deploy with `bosh deploy`. After all nodes are healthy, confirm the cluster:

```sh
bosh ssh rabbitmq/0 -- /var/vcap/packages/rabbitmq-server/sbin/rabbitmqctl cluster_status
```

All nodes should show `running`.

### 1.3 Enable all feature flags on every 3.13 node

This step is mandatory before any node is upgraded to 4.x. Run on each node (or
use `bosh ssh` with `--command` to fan out):

```sh
bosh ssh rabbitmq/0 -- /var/vcap/packages/rabbitmq-server/sbin/rabbitmqctl enable_feature_flag all
```

Repeat for every RabbitMQ VM in the instance group. Verify:

```sh
bosh ssh rabbitmq/0 -- /var/vcap/packages/rabbitmq-server/sbin/rabbitmqctl list_feature_flags
```

All flags should show `enabled`. Do not proceed to Phase 2 until every flag on
every node is enabled.

## Phase 2: Migrate Queues Before Upgrading to 4.x

### 2.1 Classic mirrored queues are removed in 4.0

Classic queue mirroring (`ha-mode`, `ha-params`, `ha-sync-mode`, `ha-promote-on-failure`
policy keys) was removed entirely in RabbitMQ 4.0. On a 4.x node, these policy keys
are silently ignored — the queue is created as a non-replicated classic queue with no
warning or error.

**If your `load_definitions` or runtime policies use any of these keys, migrate to quorum
queues before upgrading to 4.x.**

### 2.2 Migrate to quorum queues

Quorum queues are the recommended replacement. To declare a quorum queue:

```json
{
  "x-queue-type": "quorum"
}
```

In a policy, set `queue-type` to `quorum`:

```sh
rabbitmqctl set_policy ha-queues ".*" \
  '{"queue-type":"quorum"}' \
  --apply-to queues
```

Remove any remaining `ha-mode`, `ha-params`, or `ha-sync-mode` keys from all policies
and definitions before deploying 4.x.

### 2.3 Remove ha-mode keys from load_definitions

If you supply a `load_definitions` file via the `rabbitmq-server.load_definitions`
property, inspect every policy object in that file and remove the following keys:

- `ha-mode`

- `ha-params`

- `ha-sync-mode`

- `ha-promote-on-failure`

Replace affected policies with quorum-queue declarations as shown above.

### 2.4 Set the default queue type (optional, recommended)

The `rabbitmq-server.default_queue_type` property controls the queue type used when a
client does not specify one. The default is `quorum`. Set it explicitly to make intent
clear:

```yaml
properties:
  rabbitmq-server:
    default_queue_type: quorum
```

If your applications rely on classic queues and you have not yet migrated them, set this
to `classic` during the transition window, then switch to `quorum` after migration is
complete.

## Phase 3: Upgrade to 4.2.6

### 3.1 Check for deprecated configuration

The `mqtt.subscription_ttl` configuration key was removed in RabbitMQ 3.13. If you have
it in any override configuration, replace it:

| Removed key | Replacement key | Unit change |
|-------------|-----------------|-------------|
| `mqtt.subscription_ttl` | `mqtt.max_session_expiry_interval_seconds` | milliseconds → seconds (divide by 1000) |

Example: `mqtt.subscription_ttl = 1800000` (ms) becomes
`mqtt.max_session_expiry_interval_seconds = 1800` (seconds).

Similarly, if any operator-supplied configuration references:

| Removed key | Replacement |
|-------------|-------------|
| `mqtt.default_user` | `anonymous_login_user` |
| `mqtt.default_password` | `anonymous_login_pass` |
| `*.cacerts` (plural) | `*.cacertfile` (singular) |

### 3.2 Set the version properties

```yaml
properties:
  rabbitmq-server:
    version: "4.2"
    erlang_major_version: 27
```

### 3.3 Deploy

```sh
bosh deploy
```

BOSH performs a rolling upgrade. Each node restarts on 4.2 while the others continue
serving traffic. The `post-start` script re-runs `rabbitmqctl enable_feature_flag all`
after the full cluster reaches 4.2, which includes enabling `khepri_db` (see below).

### 3.4 Verify

```sh
bosh ssh rabbitmq/0 -- /var/vcap/packages/rabbitmq-server/sbin/rabbitmqctl cluster_status
bosh ssh rabbitmq/0 -- /var/vcap/packages/rabbitmq-server/sbin/rabbitmq-diagnostics check_running
```

Run the acceptance-tests errand for a full interface validation:

```sh
bosh run-errand acceptance-tests
```

## Khepri Metadata Store

### New clusters on 4.2

RabbitMQ 4.2 initializes Khepri as the default metadata store on new clusters. No
operator action is required.

### Clusters upgraded from 3.13 to 4.2

Khepri is not automatically enabled during a rolling upgrade. Once every node in the
cluster is running 4.2, the `post-start` script runs `rabbitmqctl enable_feature_flag all`,
which enables `khepri_db`. This is the expected behavior and completes the migration
to the Khepri metadata store automatically.

### Critical: 3.13 clusters with Khepri already enabled

If your 3.13 cluster already has `khepri_db` enabled (you can check with
`rabbitmqctl list_feature_flags | grep khepri`), an in-place rolling upgrade to 4.x
is not supported. Use a blue-green deployment instead:

1. Deploy a new 4.2 cluster alongside the existing 3.13 cluster.

2. Federate or replicate data to the new cluster.

3. Redirect client traffic to the new cluster.

4. Decommission the old cluster.

## Summary Checklist

- [ ] Confirm current version is 3.12 or later; upgrade to 3.13 first if on an earlier version

- [ ] Deploy 3.13.7 (`version: "3.13"`, `erlang_major_version: 26`)

- [ ] Run `rabbitmqctl enable_feature_flag all` on every 3.13 node and confirm all flags enabled

- [ ] Remove all `ha-mode`, `ha-params`, `ha-sync-mode`, and `ha-promote-on-failure` keys from policies and `load_definitions`

- [ ] Migrate affected queues to quorum queues (`x-queue-type: quorum`)

- [ ] Replace `mqtt.subscription_ttl` with `mqtt.max_session_expiry_interval_seconds` (value in seconds)

- [ ] Confirm no 3.13-with-Khepri condition that requires blue-green deployment

- [ ] Deploy 4.2.6 (`version: "4.2"`, `erlang_major_version: 27`)

- [ ] Run `bosh run-errand acceptance-tests` and confirm all checks pass
