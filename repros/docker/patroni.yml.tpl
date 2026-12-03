# Baseline: quorum commit, strict, everything else at Patroni's defaults. See README.md "Configuration".
scope: demo
name: @NAME@
restapi:
  listen: 0.0.0.0:8008
  connect_address: @IP@:8008
etcd3:
  host: @ETCD_HOST@
bootstrap:
  dcs:
    ttl: @TTL@
    loop_wait: @LOOP_WAIT@
    retry_timeout: @RETRY_TIMEOUT@
    maximum_lag_on_failover: 1048576   # Patroni defaults (ttl, loop_wait, retry_timeout: 30, 10, 10 unless --fast-lease)
    synchronous_mode: quorum
    synchronous_mode_strict: true
    synchronous_node_count: @SYNC_COUNT@
    check_timeline: @CHECK_TIMELINE@
    postgresql:
      use_pg_rewind: @USE_PG_REWIND@
      parameters:
        synchronous_commit: "on"
  initdb:
    - encoding: UTF8
    - data-checksums
  pg_hba:
    - host all all 0.0.0.0/0 trust
    - host replication all 0.0.0.0/0 trust
postgresql:
  listen: 0.0.0.0:5432
  connect_address: @IP@:5432
  data_dir: /data/pgdata
  bin_dir: /usr/lib/postgresql/16/bin
  authentication:
    superuser: {username: postgres, password: pw}
    replication: {username: repl, password: pw}
    rewind: {username: rewind, password: pw}
watchdog:
  mode: @WATCHDOG_MODE@   # automatic (Patroni's default) uses /dev/watchdog if present; Docker has none
