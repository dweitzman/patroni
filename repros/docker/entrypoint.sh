#!/bin/sh
# Render the Patroni config from the environment, then run Patroni in the foreground.
sed -e "s/@NAME@/$NODE_NAME/g" -e "s/@IP@/$NODE_IP/g" \
    -e "s/@USE_PG_REWIND@/$USE_PG_REWIND/g" -e "s/@CHECK_TIMELINE@/$CHECK_TIMELINE/g" -e "s/@SYNC_COUNT@/${SYNC_COUNT:-1}/g" \
    -e "s/@TTL@/${TTL:-30}/g" -e "s/@LOOP_WAIT@/${LOOP_WAIT:-10}/g" -e "s/@RETRY_TIMEOUT@/${RETRY_TIMEOUT:-10}/g" \
    -e "s/@WATCHDOG_MODE@/${WATCHDOG_MODE:-automatic}/g" -e "s/@ETCD_HOST@/${ETCD_HOST:-172.29.0.2:2379}/g" \
    /patroni.yml.tpl > /tmp/patroni.yml
exec patroni /tmp/patroni.yml
