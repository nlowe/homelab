local k = import 'k.libsonnet';
local g = (import 'github.com/jsonnet-libs/gateway-api-libsonnet/1.4/main.libsonnet').gateway;

local image = import 'images.libsonnet';

local es = (import 'github.com/jsonnet-libs/external-secrets-libsonnet/1.1/main.libsonnet').nogroup.v1.externalSecret;
local pg = (import 'postgres.libsonnet');

(import 'homelab.libsonnet') +
{
  labels:: { app: 'conatus' },
  port:: 3000,

  namespace: k.core.v1.namespace.new('conatus'),

  db: pg.newCluster(
    name='conatus-db',
    namespace=$.namespace.metadata.name,
    externalSecretKey='717f1282-5e79-4b06-8583-b4d60125da54',
    database='conatus',
    user='conatus',
  ),

  authSecret:
    $._config.externalSecret.new('conatus-auth-secret', $.namespace.metadata.name) +
    es.spec.withData(
      es.spec.data.withSecretKey('AUTH_SECRET') +
      es.spec.data.remoteRef.withKey('453690b2-c9b1-4dc3-95df-b4d6012d23c9')
    ),

  s3Config:
    $._config.externalSecret.new('s3-config', $.namespace.metadata.name) +
    es.spec.withData([
      es.spec.data.withSecretKey('data') +
      es.spec.data.remoteRef.withKey('05dd6e75-8ca7-47b5-9c07-b4d601212aa1'),
    ]) +
    es.spec.target.template.withEngineVersion('v2') +
    es.spec.target.template.withData({
      S3_ENDPOINT: 'minio.home.nlowe.dev',
      S3_PORT: '9000',
      S3_USE_SSL: '1',
      S3_BUCKET: 'conatus',
      S3_ACCESS_KEY: 'conatus',
      S3_SECRET_KEY: '{{ .data }}',
    }),

  local container = k.core.v1.container,
  local env = k.core.v1.envVar,
  local envFrom = k.core.v1.envFromSource,
  containers:: {
    migrate:
      image.forContainer('conatus-ops', container_name='migrate', group=image.conatus) +
      container.withCommand(['npm', 'run', 'migrate']) +
      container.withEnv([
        env.fromSecretRef('DATABASE_URL', $.db.credentials.metadata.name, 'uri'),
      ]),

    app:
      image.forContainer('conatus', group=image.conatus) +
      container.withPorts([
        { containerPort: $.port, name: 'http', protocol: 'TCP' },
      ]) +
      // TODO: Tune resources
      container.livenessProbe.httpGet.withPath('/api/health') +
      container.livenessProbe.httpGet.withPort($.port) +
      container.withEnv([
        env.fromSecretRef('DATABASE_URL', $.db.credentials.metadata.name, 'uri'),

        env.new('AUTH_URL', 'https://todo.home.nlowe.dev'),
        env.new('PUBLIC_BASE_URL', 'https://todo.home.nlowe.dev'),

        env.new('REGISTRATION_MODE', 'invite-only'),
        env.new('CONATUS_DEV_MODE', '0'),

        // TODO: SMPT_* after we configure proton mail proxy
      ]) +
      container.withEnvFrom([
        envFrom.secretRef.withName($.authSecret.metadata.name),
        envFrom.secretRef.withName($.s3Config.metadata.name),
      ]),
  },

  local deploy = k.apps.v1.deployment,
  deployment:
    deploy.new('conatus', 1, [$.containers.app], $.labels) +
    deploy.metadata.withLabels($.labels) +
    deploy.spec.template.spec.withInitContainers([$.containers.migrate]),

  local svc = k.core.v1.service,
  local port = k.core.v1.servicePort,
  service:
    svc.new('conatus', $.labels, [
      port.withName('http') +
      port.withPort($.port) +
      port.withTargetPort('http'),
    ]) +
    svc.metadata.withNamespace($.namespace.metadata.name) +
    svc.metadata.withLabels($.labels),

  local route = g.v1.httpRoute,
  local rule = route.spec.rules,
  route:
    route.new('conatus') +
    route.metadata.withNamespace($.namespace.metadata.name) +
    $._config.cilium.gateway.route() +
    route.spec.withHostnames(['todo.home.nlowe.dev']) +
    route.spec.withRules([
      rule.withBackendRefs([
        rule.backendRefs.withName($.service.metadata.name) +
        rule.backendRefs.withNamespace($.service.metadata.namespace) +
        rule.backendRefs.withPort($.port),
      ]),
    ]),
}
