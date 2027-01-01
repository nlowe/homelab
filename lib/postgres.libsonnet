local k = import 'k.libsonnet';

local image = import 'images.libsonnet';

local es = (import 'github.com/jsonnet-libs/external-secrets-libsonnet/2.5/main.libsonnet').nogroup.v1.externalSecret;
local cnpg = (import 'github.com/jsonnet-libs/cloudnative-pg-libsonnet/1.27.0/main.libsonnet').postgresql.v1;

local prom = import 'github.com/jsonnet-libs/prometheus-operator-libsonnet/0.94/main.libsonnet';
local pm = prom.monitoring.v1.podMonitor;
local endpoint = pm.spec.podMetricsEndpoints;

(import 'homelab.libsonnet') +
{
  newCluster(name, namespace, externalSecretKey, database=name, user=name, imageRef=image.pg.ref(), storage='10Gi'):: {
    local this = self,

    labels:: { db: name, app: 'postgres' },
    poolerLabels:: this.labels { app: 'pooler' },

    credentials:
      $._config.externalSecret.new('%s-user' % name, namespace) +
      es.metadata.withLabels(this.labels) +
      es.spec.withData([
        es.spec.data.withSecretKey('data') +
        es.spec.data.remoteRef.withKey(externalSecretKey),
      ]) +
      es.spec.target.template.metadata.withLabels(
        this.labels
        {
          'cnpg.io/reload': 'true',
        }
      ) +
      es.spec.target.template.withType('kubernetes.io/basic-auth') +
      es.spec.target.template.withEngineVersion('v2') +
      es.spec.target.template.withData({
        username: user,
        password: '{{ .data }}',
        uri: 'postgresql://%s:{{ .data | urlquery }}@%s.%s.svc.cluster.local.:5432/%s' % [
          user,
          this.pooler.metadata.name,
          namespace,
          database,
        ],
      }),

    local cluster = cnpg.cluster,
    cluster:
      cluster.new(name) +
      cluster.metadata.withNamespace(namespace) +
      // Ubuntu 26.04 broke stacked profiles which prevents postgres from starting:
      // See: https://www.technowizardry.net/2026/08/upgrading-linux-broke-postgres/#only-for-postgres
      cluster.metadata.withAnnotations({
        'container.apparmor.security.beta.kubernetes.io/initdb': 'unconfined',
        'container.apparmor.security.beta.kubernetes.io/postgres': 'unconfined',
      }) +
      cluster.metadata.withLabels(this.labels) +
      cluster.spec.seccompProfile.withType('Unconfined') +
      cluster.spec.withInstances(3) +
      cluster.spec.withPrimaryUpdateMethod('switchover') +
      cluster.spec.affinity.withPodAntiAffinityType('required') +
      cluster.spec.withImageName(imageRef) +
      cluster.spec.postgresql.synchronous.withMethod('any') +
      cluster.spec.postgresql.synchronous.withNumber(1) +
      cluster.spec.postgresql.synchronous.withDataDurability('required') +
      cluster.spec.storage.withSize(storage) +
      cluster.spec.storage.pvcTemplate.withAccessModes('ReadWriteOnce') +
      cluster.spec.storage.pvcTemplate.withStorageClassName('iscsi'),

    // TODO: Use jsonnet-libs when it gets updated to use this resource
    role: {
      apiVersion: 'postgresql.cnpg.io/v1',
      kind: 'DatabaseRole',
      metadata: {
        name: user,
        namespace: namespace,
        labels: this.labels,
      },
      spec: {
        cluster: {
          name: this.cluster.metadata.name,
        },

        name: user,
        comment: '%s Database Account' % database,
        login: true,

        passwordSecret: {
          name: this.credentials.metadata.name,
        },
      },
    },

    local db = cnpg.database,
    db:
      db.new(name) +
      db.metadata.withNamespace(namespace) +
      db.metadata.withLabels(this.labels) +
      db.spec.withName(database) +
      db.spec.withOwner(this.role.spec.name) +
      db.spec.cluster.withName(this.cluster.metadata.name),

    local pooler = cnpg.pooler,
    local affinity = k.core.v1.podAffinityTerm,
    pooler:
      pooler.new('%s-pooler-rw' % name) +
      pooler.metadata.withNamespace(namespace) +
      pooler.metadata.withLabels(this.poolerLabels) +
      pooler.spec.cluster.withName(this.cluster.metadata.name) +
      pooler.spec.withInstances(3) +
      pooler.spec.deploymentStrategy.rollingUpdate.withMaxSurge(0) +
      pooler.spec.deploymentStrategy.rollingUpdate.withMaxUnavailable(1) +
      pooler.spec.withType('rw') +
      pooler.spec.pgbouncer.withPoolMode('session') +
      pooler.spec.pgbouncer.withParameters({
        max_client_conn: '1000',
        default_pool_size: '10',
      }) +
      pooler.spec.template.metadata.withLabels(this.poolerLabels) +
      pooler.spec.template.spec.withContainers([/* not modified, but the field is required if the spec template is specified */]) +
      pooler.spec.template.spec.affinity.podAntiAffinity.withRequiredDuringSchedulingIgnoredDuringExecution([
        affinity.withTopologyKey('kubernetes.io/hostname') +
        affinity.labelSelector.withMatchLabels(this.poolerLabels) +
        affinity.withMatchLabelKeys(['controller-revision-hash']),
      ]),

    podMonitor: {
      cluster:
        pm.new(name) +
        pm.metadata.withLabels(this.labels) +
        pm.spec.withPodMetricsEndpoints([
          endpoint.withPort('metrics'),
        ]) +
        pm.spec.selector.withMatchLabels({
          'cnpg.io/cluster': this.cluster.metadata.name,
        }),

      pooler:
        pm.new('%s-pooler-rw' % name) +
        pm.metadata.withLabels(this.poolerLabels) +
        pm.spec.withPodMetricsEndpoints([
          endpoint.withPort('metrics'),
        ]) +
        pm.spec.selector.withMatchLabels(this.poolerLabels),
    },
  },
}
