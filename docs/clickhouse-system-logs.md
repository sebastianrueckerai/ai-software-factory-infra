# Drop ClickHouse's system log tables once

The SigNoz HelmRelease turns off every system log of SigNoz's ClickHouse
(`config.d/system_log.xml`). ClickHouse then stops writing the tables but
keeps them: 8.3 GiB on sf-0's local-path volume on 2026-12-03. A human drops
them once, after the change is live. Nothing writes them again, so this runs
one time only.

1. Check that the change is live. The command prints `1`:

   ```sh
   kubectl -n platform exec chi-signoz-clickhouse-cluster-0-0-0 -c clickhouse -- \
     grep -c 'query_log remove' /etc/clickhouse-server/config.d/system_log.xml
   ```

2. Check that `query_log` takes no new rows. The command prints `0`:

   ```sh
   kubectl -n platform exec chi-signoz-clickhouse-cluster-0-0-0 -c clickhouse -- \
     clickhouse-client -q "SELECT count() FROM system.query_log WHERE event_time > now() - INTERVAL 10 MINUTE"
   ```

3. If either check prints another value, stop: the server still runs the old
   configuration, and a dropped table comes back at its next flush.

4. Drop the tables. `SYNC` frees the disk at once:

   ```sh
   kubectl -n platform exec -i chi-signoz-clickhouse-cluster-0-0-0 -c clickhouse -- \
     clickhouse-client --multiquery <<'SQL'
   DROP TABLE IF EXISTS system.aggregated_zookeeper_log SYNC;
   DROP TABLE IF EXISTS system.asynchronous_insert_log SYNC;
   DROP TABLE IF EXISTS system.asynchronous_metric_log SYNC;
   DROP TABLE IF EXISTS system.background_schedule_pool_log SYNC;
   DROP TABLE IF EXISTS system.backup_log SYNC;
   DROP TABLE IF EXISTS system.blob_storage_log SYNC;
   DROP TABLE IF EXISTS system.crash_log SYNC;
   DROP TABLE IF EXISTS system.delta_lake_metadata_log SYNC;
   DROP TABLE IF EXISTS system.error_log SYNC;
   DROP TABLE IF EXISTS system.iceberg_metadata_log SYNC;
   DROP TABLE IF EXISTS system.instrumentation_trace_log SYNC;
   DROP TABLE IF EXISTS system.latency_log SYNC;
   DROP TABLE IF EXISTS system.metric_log SYNC;
   DROP TABLE IF EXISTS system.opentelemetry_span_log SYNC;
   DROP TABLE IF EXISTS system.part_log SYNC;
   DROP TABLE IF EXISTS system.processors_profile_log SYNC;
   DROP TABLE IF EXISTS system.query_log SYNC;
   DROP TABLE IF EXISTS system.query_metric_log SYNC;
   DROP TABLE IF EXISTS system.query_thread_log SYNC;
   DROP TABLE IF EXISTS system.query_views_log SYNC;
   DROP TABLE IF EXISTS system.s3queue_log SYNC;
   DROP TABLE IF EXISTS system.session_log SYNC;
   DROP TABLE IF EXISTS system.text_log SYNC;
   DROP TABLE IF EXISTS system.trace_log SYNC;
   DROP TABLE IF EXISTS system.zookeeper_connection_log SYNC;
   DROP TABLE IF EXISTS system.zookeeper_log SYNC;
   SQL
   ```

5. Check that no log table is left. The command prints nothing:

   ```sh
   kubectl -n platform exec chi-signoz-clickhouse-cluster-0-0-0 -c clickhouse -- \
     clickhouse-client -q "SELECT name FROM system.tables WHERE database = 'system' AND match(name, '_log(_[0-9]+)?$')"
   ```

6. If step 5 prints a name, such as `query_log_0` (ClickHouse renames a log
   table whose schema changed), drop it with
   `DROP TABLE IF EXISTS system.<name> SYNC`.
