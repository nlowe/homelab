local k = import 'k.libsonnet';

local pg = (import 'postgres.libsonnet');

{
  dns: {
    queryLogs: pg.newCluster(
      name='technitium-query-logs',
      namespace=$.namespace.metadata.name,
      externalSecretKey='c9264732-e3b2-4191-9d57-b5000126330e',
      database='technitium',
    ) {
      pooler+: {
        spec+: {
          serviceTemplate+: $._config.cilium.bgp.serviceMixins.technitium_query_logs_db,
        },
      },
    },
  },
}
