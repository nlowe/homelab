local k = import 'k.libsonnet';
local g = (import 'github.com/jsonnet-libs/gateway-api-libsonnet/1.5/main.libsonnet').gateway;

local tk = import 'github.com/grafana/jsonnet-libs/tanka-util/main.libsonnet';
local helm = tk.helm.new(std.thisFile);

local image = import 'images.libsonnet';

local es = (import 'github.com/jsonnet-libs/external-secrets-libsonnet/2.5/main.libsonnet').nogroup.v1.externalSecret;
local cnpg = (import 'github.com/jsonnet-libs/cloudnative-pg-libsonnet/1.27.0/main.libsonnet').postgresql.v1;
local pg = (import 'postgres.libsonnet');

local prom = import 'github.com/jsonnet-libs/prometheus-operator-libsonnet/0.94/main.libsonnet';
local pm = prom.monitoring.v1.podMonitor;
local endpoint = pm.spec.podMetricsEndpoints;

local container = k.core.v1.container;
local env = k.core.v1.envVar;
local envFrom = k.core.v1.envFromSource;
local mount = k.core.v1.volumeMount;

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

                DB_HOSTNAME: $.db.pooler.metadata.name,
                DB_USERNAME: $.db.role.spec.name,
                DB_DATABASE_NAME: $.db.db.spec.name,
                DB_PASSWORD: {
                  valueFrom: {
                    secretKeyRef: {
                      name: $.db.credentials.metadata.name,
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

  db: pg.newCluster(
    name='immich-db',
    namespace=$.namespace.metadata.name,
    externalSecretKey='2e7b9c48-8efb-4999-ad1b-b4c60139e6da',
    database='immich',
    user='immich',
  ) {
    local cluster = cnpg.cluster,
    cluster+:
      cluster.spec.withImageName(image['pg-vectorchord'].ref()) +
      cluster.spec.postgresql.withShared_preload_libraries(['vchord']),

    local db = cnpg.database,
    local extension = db.spec.extensions,
    db+:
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

    local deploy = k.apps.v1.deployment,
    local volume = k.core.v1.volume,
    deployment_immich_server+:
      deploy.mapContainersWithName('main', function(c) c + container.withVolumeMountsMixin([
        mount.new('cache', '/cache', readOnly=false),
      ])) +
      deploy.spec.template.spec.withVolumesMixin([
        volume.withName('cache') +
        volume.emptyDir.withSizeLimit('25Gi'),
      ]),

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
