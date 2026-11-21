local k = import 'k.libsonnet';
local g = (import 'github.com/jsonnet-libs/gateway-api-libsonnet/1.4/main.libsonnet').gateway;

local tk = import 'github.com/grafana/jsonnet-libs/tanka-util/main.libsonnet';
local helm = tk.helm.new(std.thisFile);

local image = import 'images.libsonnet';

local es = (import 'github.com/jsonnet-libs/external-secrets-libsonnet/1.1/main.libsonnet').nogroup.v1.externalSecret;
local cnpg = (import 'github.com/jsonnet-libs/cloudnative-pg-libsonnet/1.27.0/main.libsonnet').postgresql.v1;

local prom = import 'github.com/jsonnet-libs/prometheus-operator-libsonnet/0.86/main.libsonnet';
local pm = prom.monitoring.v1.podMonitor;
local endpoint = pm.spec.podMetricsEndpoints;

(import 'homelab.libsonnet') +
{
  _config+:: {
    helm_values: {
      controllers: {
        main: {
          containers: {
            main: {
              image: {
                image:: image.immich.server,

                repository: self.image.repo(),
                tag: self.image.version,
              },
              env: {
                TZ: 'America/New_York',

                IMMICH_METRICS: 'true',
                IMMICH_TELEMETRY_INCLUDE: 'all',

                DB_HOSTNAME: 'immich-db-rw',
                DB_USERNAME: 'immich',
                DB_DATABASE_NAME: 'immich',
                DB_PASSWORD: {
                  valueFrom: {
                    secretKeyRef: {
                      name: 'immich-db-user',
                      key: 'password',
                    },
                  },
                },
              },
              securityContext: {
                runAsNonRoot: true,
                runAsUser: $._config.media.uid,
                runAsGroup: $._config.media.gid,
              },
            },
          },

          pod+: {
            securityContext: {
              fsGroup: $._config.media.gid,
              fsGroupChangePolicy: 'OnRootMismatch',
            },
          },
        },
      },

      immich: {
        metrics: {
          // TODO: No metrics for machine-learning?
          enabled: true,
        },
        persistence: {
          library: {
            existingClaim: $.library.pvc.metadata.name,
          },
        },

        // https://immich.app/docs/install/config-file/
        // Handled in the UI
        configuration: {},
      },

      server: {
        enabled: true,
        controllers: {
          main: {
            containers: {
              main: {
                image: {
                  image:: image.immich.server,

                  repository: self.image.repo(),
                  tag: self.image.version,
                },
              },
            },
          },
        },
        ingress: {
          main: {
            enabled: false,
          },
        },

        serviceMonitor: {
          main: {
            enabled: false,
          },
        },

        podMonitor: {
          main: {
            enabled: true,
            podMetricsEndpoints: [
              { port: 'metrics-api', scheme: 'http' },
              { port: 'metrics-ms', scheme: 'http' },
            ],
          },
        },
      },

      'machine-learning': {
        enabled: true,
        controllers: {
          main: {
            containers: {
              main: {
                image: {
                  image:: image.immich['machine-learning'],

                  repository: self.image.repo(),
                  tag: self.image.version,
                },
                env: {
                  // TODO: Customize?
                  TRANSFORMERS_CACHE: '/cache',
                  HF_XET_CACHE: '/cache/huggingface-xet',
                  MPLCONFIGDIR: '/cache/matplotlib-config',

                  // Fuck off Microsoft
                  ORT_DISABLE_TELEMETRY: '1',
                },
              },
            },
          },
        },
        persistence: {
          cache: {
            enabled: true,
            type: 'persistentVolumeClaim',
            accessMode: 'ReadWriteMany',
            size: '10Gi',
            storageClass: 'nfs',
          },
        },
      },

      valkey: {
        enabled: true,
        controllers: {
          main: {
            containers: {
              main: {
                image: {
                  image:: image.immich.valkey,

                  repository: self.image.repo(),
                  tag: self.image.version,
                },
              },

              exporter: {
                image: {
                  image:: image.immich['redis-exporter'],

                  repository: self.image.repo(),
                  tag: self.image.version,
                },

                ports: [
                  { name: 'http-metrics', containerPort: 9121, protocol: 'TCP' },
                ],

                securityContext: {
                  runAsUser: 59000,
                  runAsGroup: 59000,
                  allowPrivilegeEscalation: false,
                  capabilities: {
                    drop: ['ALL'],
                  },
                },
              },
            },
          },
        },
        persistence: {
          data: {
            enabled: true,
            type: 'persistentVolumeClaim',
            accessMode: 'ReadWriteOnce',
            size: '1Gi',
            storageClass: 'iscsi',
          },
        },
      },
    },
  },

  namespace: k.core.v1.namespace.new('immich'),

  db: {
    labels:: { db: 'immich' },
    poolerLabels:: $.db.labels { app: 'pooler' },

    credentials:
      $._config.externalSecret.new('immich-db-user', $.namespace.metadata.name) +
      es.metadata.withLabels($.db.labels) +
      es.spec.withData([
        es.spec.data.withSecretKey('data') +
        es.spec.data.remoteRef.withKey('2e7b9c48-8efb-4999-ad1b-b4c60139e6da'),
      ]) +
      es.spec.target.template.metadata.withLabels(
        $.db.labels
        {
          'cnpg.io/reload': 'true',
        }
      ) +
      es.spec.target.template.withType('kubernetes.io/basic-auth') +
      es.spec.target.template.withEngineVersion('v2') +
      es.spec.target.template.withData({
        username: 'immich',
        password: '{{ .data }}',
      }),

    local cluster = cnpg.cluster,
    cluster:
      cluster.new('immich-db') +
      cluster.metadata.withNamespace($.namespace.metadata.name) +
      // Ubuntu 26.04 broke stacked profiles which prevents postgres from starting:
      // See: https://www.technowizardry.net/2026/08/upgrading-linux-broke-postgres/#only-for-postgres
      cluster.metadata.withAnnotations({
        'container.apparmor.security.beta.kubernetes.io/initdb': 'unconfined',
        'container.apparmor.security.beta.kubernetes.io/postgres': 'unconfined',
      }) +
      cluster.metadata.withLabels($.db.labels) +
      cluster.spec.seccompProfile.withType('Unconfined') +
      cluster.spec.withInstances(3) +
      cluster.spec.affinity.withPodAntiAffinityType('required') +
      cluster.spec.withImageName(image['pg-vectorchord'].ref()) +
      cluster.spec.storage.withSize('10Gi') +
      cluster.spec.storage.pvcTemplate.withAccessModes('ReadWriteOnce') +
      cluster.spec.storage.pvcTemplate.withStorageClassName('iscsi') +
      cluster.spec.postgresql.withShared_preload_libraries(['vchord']),

    // TODO: Use jsonnet-libs when it gets updated to use this resource
    role: {
      apiVersion: 'postgresql.cnpg.io/v1',
      kind: 'DatabaseRole',
      metadata: {
        name: 'immich',
        namespace: $.namespace.metadata.name,
        labels: $.db.labels,
      },
      spec: {
        cluster: {
          name: $.db.cluster.metadata.name,
        },

        name: 'immich',
        comment: 'immich Database Account',
        login: true,

        passwordSecret: {
          name: $.db.credentials.metadata.name,
        },
      },
    },

    local db = cnpg.database,
    local extension = db.spec.extensions,
    db:
      db.new('immich-db') +
      db.metadata.withNamespace($.namespace.metadata.name) +
      db.metadata.withLabels($.db.labels) +
      db.spec.withName('immich') +
      db.spec.withOwner($.db.role.spec.name) +
      db.spec.cluster.withName($.db.cluster.metadata.name) +
      db.spec.withExtensions([
        extension.withName('vector') +
        extension.withEnsure('present'),

        extension.withName('vchord') +
        extension.withEnsure('present'),

        extension.withName('earthdistance') +
        extension.withEnsure('present'),

        extension.withName('cube') +
        extension.withEnsure('present'),
      ]),

    local pooler = cnpg.pooler,
    local affinity = k.core.v1.podAffinityTerm,
    pooler:
      pooler.new('immich-pooler-rw') +
      pooler.metadata.withNamespace($.namespace.metadata.name) +
      pooler.metadata.withLabels($.db.poolerLabels) +
      pooler.spec.cluster.withName($.db.cluster.metadata.name) +
      pooler.spec.withInstances(3) +
      pooler.spec.deploymentStrategy.rollingUpdate.withMaxSurge(0) +
      pooler.spec.deploymentStrategy.rollingUpdate.withMaxUnavailable(1) +
      pooler.spec.withType('rw') +
      pooler.spec.pgbouncer.withPoolMode('session') +
      pooler.spec.pgbouncer.withParameters({
        max_client_conn: '1000',
        default_pool_size: '10',
      }) +
      pooler.spec.template.metadata.withLabels($.db.poolerLabels) +
      pooler.spec.template.spec.withContainers([/* not modified, but the field is required */]) +
      pooler.spec.template.spec.affinity.podAntiAffinity.withRequiredDuringSchedulingIgnoredDuringExecution([
        affinity.withTopologyKey('kubernetes.io/hostname') +
        affinity.labelSelector.withMatchLabels($.db.poolerLabels) +
        affinity.withMatchLabelKeys(['controller-revision-hash']),
      ]),

    podMonitor: {
      cluster:
        pm.new('immich-db') +
        pm.spec.withPodMetricsEndpoints([
          endpoint.withPort('metrics'),
        ]) +
        pm.spec.selector.withMatchLabels({
          'cnpg.io/cluster': 'immich-db',
        }),

      pooler:
        pm.new('immich-pooler-rw') +
        pm.metadata.withLabels($.db.poolerLabels) +
        pm.spec.withPodMetricsEndpoints([
          endpoint.withPort('metrics'),
        ]) +
        pm.spec.selector.withMatchLabels($.db.poolerLabels),
    },
  },

  library: {
    labels:: { app: 'immich', kind: 'library' },
    resources:: { storage: '1Ti' },

    local pv = k.core.v1.persistentVolume,
    pv:
      pv.new('immich-library') +
      pv.metadata.withNamespace($.namespace.metadata.name) +
      pv.metadata.withLabels($.library.labels) +
      pv.spec.withCapacity($.library.resources) +
      pv.spec.withAccessModes(['ReadWriteMany']) +
      pv.spec.withPersistentVolumeReclaimPolicy('Retain') +
      pv.spec.withMountOptions($._config.media.mount.options) +
      pv.spec.nfs.withServer($._config.media.server) +
      pv.spec.nfs.withPath($._config.media.mount.photos),

    local pvc = k.core.v1.persistentVolumeClaim,
    pvc:
      pvc.new('immich-library') +
      pvc.metadata.withNamespace($.namespace.metadata.name) +
      pvc.metadata.withLabels($.library.labels) +
      pvc.spec.withStorageClassName('') +
      pvc.spec.withAccessModes(['ReadWriteMany']) +
      pvc.spec.resources.withRequests($.library.resources) +
      pvc.spec.selector.withMatchLabels($.library.labels),
  },

  immich: helm.template('immich', '../../charts/immich', {
    namespace: $.namespace.metadata.name,
    values: $._config.helm_values,
  }) {
    service_monitor_immich_server:: null,
    pod_monitor_immich_server+: {
      spec+: {
        jobLabel:: null,
      },
    },

    valkey+: {
      podMonitor:
        pm.new('immich-valkey') +
        pm.spec.withPodMetricsEndpoints([
          endpoint.withPort('http-metrics'),
        ]) +
        pm.spec.selector.withMatchLabels({
          'app.kubernetes.io/instance': 'immich',
          'app.kubernetes.io/name': 'valkey',
        }),
    },
  },

  petTagger: {
    labels:: {
      'app.kubernetes.io/instance': 'immich',
      'app.kubernetes.io/name': 'pet-tagger',
    },

    apiKey:
      $._config.externalSecret.new('pet-tagger-api-key', $.namespace.metadata.name) +
      es.spec.withData([
        es.spec.data.withSecretKey('IMMICH_API_KEY') +
        es.spec.data.remoteRef.withKey('ee0031bd-9f01-4408-af86-b4fd000a8aa0'),
      ]),

    local svc = k.core.v1.service,
    local port = k.core.v1.servicePort,
    service: {
      app:
        svc.new('pet-tagger', $.petTagger.labels, [
          port.withName('http') +
          port.withPort(8000) +
          port.withTargetPort('http'),
        ]) +
        svc.metadata.withNamespace($.namespace.metadata.name) +
        svc.metadata.withLabels($.petTagger.labels),

      headless:
        $.petTagger.service.app +
        svc.metadata.withName('pet-tagger-headless') +
        svc.spec.withClusterIP('None'),
    },

    local container = k.core.v1.container,
    local env = k.core.v1.envVar,
    local envFrom = k.core.v1.envFromSource,
    local mount = k.core.v1.volumeMount,
    container::
      image.forContainer('pet-tagger', group=image.immich) +
      container.withPorts([
        { containerPort: 8000, name: 'http', protocol: 'TCP' },
      ]) +
      container.withEnv([
        env.new('IMMICH_URL', 'http://%s.%s.svc.cluster.local.:2283' % [
          $.immich.service_immich_server.metadata.name,
          $.namespace.metadata.name,
        ]),
        env.new('IMMICH_EXTERNAL_URL', 'https://immich.home.nlowe.dev'),
        env.new('TAG_NAME', 'immich-pet-tagger'),
        env.new('POLL_INTERVAL', '3600'),
        env.new('MODEL_WORKERS', '1'),
        env.new('YOLO_INPUT_SIZE', '640'),
        env.new('THRESHOLD', '0.8'),
        env.new('THRESHOLD_FALLBACK', '0.85'),
        env.new('YOLO_CONF', '0.2'),
      ]) +
      container.withEnvFrom([
        envFrom.secretRef.withName($.petTagger.apiKey.metadata.name),
      ]) +
      // TODO: Probes
      // TODO: Resources
      container.withVolumeMounts([
        mount.new('data', '/data'),
      ]),

    local pvc = k.core.v1.persistentVolumeClaim,
    pvcTemplate::
      pvc.new('data') +
      pvc.spec.withAccessModes(['ReadWriteOnce']) +
      // TODO: how much data does this need?
      pvc.spec.resources.withRequests({ storage: '10Gi' }),

    local sts = k.apps.v1.statefulSet,
    statefulSet:
      sts.new('pet-tagger', 1, [$.petTagger.container], [$.petTagger.pvcTemplate], null) +
      sts.metadata.withNamespace($.namespace.metadata.name) +
      sts.metadata.withLabels($.petTagger.labels) +
      sts.spec.withServiceName($.petTagger.service.headless.metadata.name) +
      sts.spec.selector.withMatchLabels($.petTagger.labels) +
      sts.spec.template.metadata.withLabels($.petTagger.labels),
  },

  local route = g.v1.httpRoute,
  local rule = route.spec.rules,
  route:
    route.new('immich') +
    route.metadata.withNamespace($.namespace.metadata.name) +
    $._config.cilium.gateway.route() +
    route.spec.withHostnames(['immich.home.nlowe.dev']) +
    route.spec.withRules([
      rule.withBackendRefs([
        rule.backendRefs.withName($.immich.service_immich_server.metadata.name) +
        rule.backendRefs.withNamespace($.immich.service_immich_server.metadata.namespace) +
        rule.backendRefs.withPort(2283),
      ]),
    ]),

  // No route for pet-tagger because it has no auth, need to figure out auth proxy
}
