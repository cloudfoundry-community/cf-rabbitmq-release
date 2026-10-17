# Cloud Foundry RabbitMQ Release

> **Community-maintained continuation.** This repository is the community-maintained
> continuation of [pivotal-cf/cf-rabbitmq-release](https://github.com/pivotal-cf/cf-rabbitmq-release),
> which is no longer maintained. The canonical home is
> [cloudfoundry-community/cf-rabbitmq-release](https://github.com/cloudfoundry-community/cf-rabbitmq-release).

This release packages RabbitMQ for Cloud Foundry and is deployable by BOSH in the
[usual way](https://bosh.io/docs/deploying.html). It uses BOSH v2
[job links](https://bosh.io/docs/links.html) and
[cloud config](https://bosh.io/docs/cloud-config.html), and requires at least
BOSH Director v255.5.

## Current Versions

| Component | Version | Notes |
|-----------|---------|-------|
| RabbitMQ | 4.2.6 (default), 3.13.7 | Selected via `rabbitmq-server.version` property |
| Erlang | 27.3.4.13 (default), 26.2.5.21 | Selected via `rabbitmq-server.erlang_major_version` property |
| Go | 1.26.4 | Used by rabbitmq-admin and rabbitmq-upgrade-preparation tools |
| HAProxy | 3.4.0 | |

**Version pairing:** Erlang 27 pairs with RabbitMQ 4.2 (both default). Erlang 26 pairs
with RabbitMQ 3.13 for the intermediate upgrade hop. Set both properties together when
pinning to 3.13:

```yaml
properties:
  rabbitmq-server:
    version: "3.13"
    erlang_major_version: 26
    default_queue_type: classic  # retain classic queues during migration window
```

## Process Supervision

Both `rabbitmq-server` and `rabbitmq-haproxy` jobs run under
[bpm](https://github.com/cloudfoundry/bpm-release). The monit unit starts and stops
bpm, which in turn manages the actual process. Lifecycle hooks (pre-start, post-start,
drain) run as bpm hooks or stand-alone scripts.

## Blobs and Blobstore

The release requires large binary blobs (Erlang, RabbitMQ, Go, HAProxy tarballs) stored
in an S3-compatible blobstore. The legacy Pivotal bucket is no longer available.

**Operator setup:**

1. Configure your own blobstore bucket in `config/final.yml`.

2. Add credentials to `config/private.yml` (not committed; gitignored).

3. Run `make download-blobs` to download upstream sources, repack them to the
   expected layout, and register them with `bosh add-blob`.

4. Run `make upload-blobs` to push blobs to your blobstore before creating a release.

Run `make` with no arguments to list all build targets. Use `make dev-release`
(optionally `make dev-release VERSION=x.y.z`) to build a release tarball.

## Contributing

Push changes to `main`. [The `release` branch is the default so that bosh.io can find
releases](https://github.com/bosh-io/releases#how-does-boshio-find-my-release) — do
not push directly to `release`.

## Deploying

With a [BOSH Lite director running locally](https://bosh.io/docs/bosh-lite), run
`scripts/deploy-to-bosh-lite`.

The example manifest in `manifests/cf-rabbitmq-template.yml` deploys three RabbitMQ 4.2 nodes on Erlang 27 behind one HAProxy, and it needs no Cloud Foundry deployment. It turns on AMQP TLS on port 5671 and management TLS on port 15671. A `variables:` block generates the CA, both certificates, the passwords, and the Erlang cookie, so the BOSH config server supplies them. The management certificate carries the name `rabbitmq-mgmt` that the errands verify, along with the management hostname from your vars file.

Copy `manifests/cf-rabbitmq-42.vars-file.example.yml`, then set the stemcell OS, network, availability zones, VM types, and persistent disk type to match your cloud config. The stemcell OS can be `ubuntu-jammy`, `ubuntu-noble`, or `ubuntu-resolute`.

The CA and certificates carry key usage extensions, because strict TLS clients such as Python 3.13 and later reject a CA without one. CredHub generates them, but the local `bosh` CLI cannot, since its generator accepts `extended_key_usage` and rejects `key_usage`. To check the manifest on a workstation, add `manifests/local-vars-store.yml`, which drops `key_usage` for local generation only, and never use it for a director deploy.

```sh
bosh interpolate \
  --var-errs \
  --vars-store=/tmp/cf-rabbitmq-vars.yml \
  --ops-file=manifests/local-vars-store.yml \
  --vars-file=manifests/cf-rabbitmq-42.vars-file.example.yml \
  manifests/cf-rabbitmq-template.yml
```

To deploy it, run the following command. The director needs a config server such as CredHub, which generates the variables itself.

```sh
bosh -d cf-rabbitmq deploy \
  --vars-file=manifests/cf-rabbitmq-42.vars-file.example.yml \
  manifests/cf-rabbitmq-template.yml
```

To register the management UI with a Cloud Foundry router, add `--ops-file=manifests/add-route-registrar.yml` and set `cf-deployment-name`, `system-domain`, `nats-client-cert`, and `nats-client-key`. The other ops files in `manifests/` add syslog forwarding, the loggregator agent, a vcap password, and IP addresses in place of DNS names.

The `scripts/generate-manifest` script generates a manifest for BOSH Lite from `manifests/lite-vars-file.yml`.

The release has been tested on manual networks (see [BOSH network
types](https://bosh.io/docs/networks/)).

## Testing

### Smoke Tests (colocated, fail-on-deploy)

The `smoke-tests` job is colocated on the RabbitMQ instance group. It runs automatically
as a post-deploy hook and fails the deployment if any check does not pass. Smoke tests
cover:

- AMQP connectivity and basic publish/consume round-trip

- Management HTTP API reachability

- Cluster health (all nodes joined and running)

- HAProxy load-balancer reachability

- Queue declaration and deletion via the management API

### Acceptance Tests (BOSH errand)

The `acceptance-tests` errand runs a full interface validation on demand:

```sh
bosh run-errand acceptance-tests
```

Coverage includes:

- AMQP and AMQPS authenticated publish/subscribe

- Management API administrative operations (vhosts, users, permissions, policies, queues)

- Cluster health and node membership

- HAProxy load-balancing across all RabbitMQ nodes

- Optional plugin interfaces (STOMP, MQTT, streams) where enabled

The errand exits with a non-zero code equal to the number of failed checks, so CI can
treat partial failures as failures.

### Management TLS in the test jobs

When management TLS is on, both test jobs verify the management certificate by name and never by IP. They connect to the real node or HAProxy address with `curl --resolve` and use a DNS name in the URL, so the certificate needs that name and does not need `127.0.0.1`, node IPs, or the HAProxy IP. The name defaults to `rabbitmq-mgmt` and is set with `smoke-tests.tls.server_name` for the smoke tests and `acceptance-tests.management_tls.server_name` for the errand. Set `smoke-tests.tls.enabled` or `acceptance-tests.management_tls.enabled` to turn verification on, and set the matching `cacert` property unless the certificate chains to a public CA.

The errand sends its HAProxy checks to port 15671 whenever management TLS is enabled, so `rabbitmq-server.ports` must list 15671 for HAProxy to forward it. Both jobs hand curl the operator credentials through a temporary file with mode 0600 that is removed on exit, so the password never appears in a process listing.

### Unit Tests

```sh
scripts/unit-test
```

Run `bundle exec rake --tasks` to list all test subsets. Requires Bundler:

```sh
bundle install
```

### Integration Tests

Integration tests require the release to be deployed into a BOSH director (see
[Deploying](#deploying) above):

```sh
scripts/integration-test
```

## Upgrading to 4.x

Upgrading from RabbitMQ 3.x to 4.2 involves a mandatory intermediate stop at 3.13 and
several breaking changes. Read the [4.x upgrade guide](docs/upgrade-to-4.x.md) before
changing the `rabbitmq-server.version` property.

Key breaking changes:

- Classic queue mirroring (`ha-mode`/`ha-params`/`ha-sync-mode` policies) is removed in
  4.0. Migrate to quorum queues before upgrading any node.

- All feature flags must be enabled on every 3.13 node before any node is upgraded to
  4.2.

- Khepri is the default metadata store on new 4.2 clusters. A 3.13 cluster that already
  enabled Khepri cannot be upgraded in place — use blue-green deployment instead.

See [docs/upgrade-to-4.x.md](docs/upgrade-to-4.x.md) for the full procedure.

## Dependencies

- [Bundler](http://bundler.io/)

- [BOSH CLI v2](https://bosh.io/docs/cli-v2.html#install)

- [BOSH Lite](https://bosh.io/docs/bosh-lite) (for local development)
