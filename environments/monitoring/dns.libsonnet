local k = import 'k.libsonnet';

local image = import 'images.libsonnet';

local es = (import 'github.com/jsonnet-libs/external-secrets-libsonnet/1.1/main.libsonnet').nogroup.v1.externalSecret;
local cnpg = (import 'github.com/jsonnet-libs/cloudnative-pg-libsonnet/1.27.0/main.libsonnet').postgresql.v1;

local prom = import 'github.com/jsonnet-libs/prometheus-operator-libsonnet/0.86/main.libsonnet';
local pm = prom.monitoring.v1.podMonitor;
local endpoint = pm.spec.podMetricsEndpoints;

{
  dns: {
    queryLogs: {
      labels:: { db: 'technitium-query-logs' },
      poolerLabels:: $.dns.queryLogs.labels { app: 'pooler' },

      credentials:
        $._config.externalSecret.new('technitium-query-logs-user', $.namespace.metadata.name) +
        es.metadata.withLabels($.dns.queryLogs.labels) +
        es.spec.withData([
          es.spec.data.withSecretKey('data') +
          es.spec.data.remoteRef.withKey('c9264732-e3b2-4191-9d57-b5000126330e'),
        ]) +
        es.spec.target.template.metadata.withLabels(
          $.dns.queryLogs.labels
          {
            'cnpg.io/reload': 'true',
          }
        ) +
        es.spec.target.template.withType('kubernetes.io/basic-auth') +
        es.spec.target.template.withEngineVersion('v2') +
        es.spec.target.template.withData({
          username: 'technitium-query-logs',
          password: '{{ .data }}',
        }),

      local cluster = cnpg.cluster,
      cluster:
        cluster.new('technitium-query-logs') +
        cluster.metadata.withNamespace($.namespace.metadata.name) +
        // Ubuntu 26.04 broke stacked profiles which prevents postgres from starting:
        // See: https://www.technowizardry.net/2026/08/upgrading-linux-broke-postgres/#only-for-postgres
        cluster.metadata.withAnnotations({
          'container.apparmor.security.beta.kubernetes.io/initdb': 'unconfined',
          'container.apparmor.security.beta.kubernetes.io/postgres': 'unconfined',
        }) +
        cluster.metadata.withLabels($.dns.queryLogs.labels) +
        cluster.spec.seccompProfile.withType('Unconfined') +
        cluster.spec.withInstances(3) +
        cluster.spec.affinity.withPodAntiAffinityType('required') +
        cluster.spec.withImageName(image.pg.ref()) +
        cluster.spec.storage.withSize('10Gi') +
        cluster.spec.storage.pvcTemplate.withAccessModes('ReadWriteOnce') +
        cluster.spec.storage.pvcTemplate.withStorageClassName('iscsi'),

      // TODO: Use jsonnet-libs when it gets updated to use this resource
      role: {
        apiVersion: 'postgresql.cnpg.io/v1',
        kind: 'DatabaseRole',
        metadata: {
          name: 'technitium-query-logs',
          namespace: $.namespace.metadata.name,
          labels: $.dns.queryLogs.labels,
        },
        spec: {
          cluster: {
            name: $.dns.queryLogs.cluster.metadata.name,
          },

          name: 'technitium-query-logs',
          comment: 'technitium Database Account',
          login: true,

          passwordSecret: {
            name: $.dns.queryLogs.credentials.metadata.name,
          },
        },
      },

      local db = cnpg.database,
      db:
        db.new('technitium-query-logs') +
        db.metadata.withNamespace($.namespace.metadata.name) +
        db.metadata.withLabels($.dns.queryLogs.labels) +
        db.spec.withName('technitium') +
        db.spec.withOwner($.dns.queryLogs.role.spec.name) +
        db.spec.cluster.withName($.dns.queryLogs.cluster.metadata.name),


      local pooler = cnpg.pooler,
      local affinity = k.core.v1.podAffinityTerm,
      pooler:
        pooler.new('technitium-query-logs-pooler-rw') +
        pooler.metadata.withNamespace($.namespace.metadata.name) +
        pooler.metadata.withLabels($.dns.queryLogs.poolerLabels) +
        pooler.spec.cluster.withName($.dns.queryLogs.cluster.metadata.name) +
        pooler.spec.withInstances(3) +
        pooler.spec.deploymentStrategy.rollingUpdate.withMaxSurge(0) +
        pooler.spec.deploymentStrategy.rollingUpdate.withMaxUnavailable(1) +
        pooler.spec.withType('rw') +
        pooler.spec.pgbouncer.withPoolMode('session') +
        pooler.spec.pgbouncer.withParameters({
          max_client_conn: '1000',
          default_pool_size: '10',
        }) +
        { spec+: { serviceTemplate+: $._config.cilium.bgp.serviceMixins.technitium_query_logs_db } } +
        pooler.spec.template.metadata.withLabels($.dns.queryLogs.poolerLabels) +
        pooler.spec.template.spec.withContainers([/* not modified, but the field is required */]) +
        pooler.spec.template.spec.affinity.podAntiAffinity.withRequiredDuringSchedulingIgnoredDuringExecution([
          affinity.withTopologyKey('kubernetes.io/hostname') +
          affinity.labelSelector.withMatchLabels($.dns.queryLogs.poolerLabels) +
          affinity.withMatchLabelKeys(['controller-revision-hash']),
        ]),

      podMonitor: {
        cluster:
          pm.new('technitium-query-logs') +
          pm.metadata.withLabels($.dns.queryLogs.labels) +
          pm.spec.withPodMetricsEndpoints([
            endpoint.withPort('metrics'),
          ]) +
          pm.spec.selector.withMatchLabels({
            'cnpg.io/cluster': 'technitium-query-logs',
          }),

        pooler:
          pm.new('technitium-query-logs-pooler-rw') +
          pm.metadata.withLabels($.dns.queryLogs.poolerLabels) +
          pm.spec.withPodMetricsEndpoints([
            endpoint.withPort('metrics'),
          ]) +
          pm.spec.selector.withMatchLabels($.dns.queryLogs.poolerLabels),
      },
    },
  },
}
