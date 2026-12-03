# Runs inside the final leader's container. Proves it is an active leader, then looks for the acknowledged commit
# (row acked) on the same connection.
# A marker commit must be acknowledged under synchronous_standby_names; retried for up to 3 minutes if it blocks.
# Postgres turns statement_timeout off before a commit waits for its standby, so each commit is bounded here by a
# client-side cancel after 30 s (a cancel does end the wait, with a warning, and the commit then counts as not acked).
import sys, time, threading, psycopg

run_id = sys.argv[1]
conn = psycopg.connect('host=127.0.0.1 user=postgres dbname=postgres connect_timeout=5', autocommit=True)
notices = []
conn.add_notice_handler(lambda d: notices.append(d.message_primary))
q = lambda s, *a: conn.execute(s, a).fetchall()
ex = lambda s, *a: conn.execute(s, a)

print('pg_is_in_recovery:', q('select pg_is_in_recovery()')[0][0])
t0 = time.time(); k = 0; acked = None
ex("set statement_timeout = '30s'")
def bounded(sql, *a):
    timer = threading.Timer(30, conn.cancel_safe); timer.start()
    try:
        return ex(sql, *a)
    finally:
        timer.cancel()
while time.time() - t0 < 180:
    k += 1; marker = f'marker-{run_id}-{k}'; notices.clear()
    ssn = q('show synchronous_standby_names')[0][0]
    try:
        bounded('insert into t values (%s, %s)', marker, 'marker committed on the final leader')
    except psycopg.Error as e:
        print(f'  attempt {k}: error {e}'.strip()); continue
    lsn = q('select pg_current_wal_lsn()')[0][0]
    if any('synchronous replication' in n for n in notices):
        print(f'  attempt {k} ({marker}) under {ssn}: NOT acknowledged within 30 s (wait cancelled: {notices[-1]})')
        continue
    time.sleep(1)  # let standbys report flush positions
    reps = q("select application_name, sync_state, flush_lsn from pg_stat_replication "
             "where flush_lsn >= %s::pg_lsn", lsn)
    acked = (marker, ssn, reps, round(time.time() - t0, 1)); break

print('pg_stat_replication:', q('select application_name, state, sync_state, flush_lsn from pg_stat_replication'))
if not acked:
    # Read-only evidence: is the acknowledged commit in this node's data? Not a loss verdict: not proven active.
    here = q("select count(*) from t where id = 'acked'")[0][0] == 1
    print(f'RESULT not-writable|acked-{"present" if here else "absent"}-in-data|no marker acknowledged within 180 s'); sys.exit(2)
marker, ssn, reps, secs = acked
holders = ', '.join(f'{r[0]} ({r[1]}, flush {r[2]})' for r in reps) or 'none listed'
print(f'marker {marker} acknowledged after {secs} s under {ssn}; standbys at or past it: {holders}')
rows = dict(q("select id, count(*) from t where id in ('acked', %s) group by id", marker))
print(f'same connection: marker present={rows.get(marker, 0) == 1}, acknowledged commit present={rows.get("acked", 0) == 1}')
print(f'RESULT {"acked-present" if rows.get("acked") else "acked-absent"}|{marker}|{holders}|{ssn}|{secs}')
