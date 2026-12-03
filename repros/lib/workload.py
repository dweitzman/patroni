# Continuous-write workload. Runs inside the stay-up client container; writes uniquely numbered rows to table w on
# whichever node is primary, logging each COMMIT's outcome to stdout (the harness captures it):
#   ACK <id> <epoch>      COMMIT returned success (under synchronous replication, so a standby flushed it)
#   FAIL <id> <epoch>     a clear error, or a commit whose standby wait was cancelled after 10 s (not acknowledged)
#   UNKNOWN <id> <epoch>  connection lost around the commit; may or may not have committed -- never counted as loss
# Stops when /tmp/stop appears in the container. Optional arguments: a row-id prefix (default w), then the hosts to try
# (default every node); each ACK line also names the host that acknowledged it.
import os, sys, time, threading, psycopg

PREFIX = sys.argv[1] if len(sys.argv) > 1 else 'w'
NET = os.environ.get('PR_PG_NET', '172.28.0')  # this instance's replication subnet, passed by the harness
HOSTS = sys.argv[2:] or [f'{NET}.{10 + i}' for i in range(1, 5)]  # n1, n2, n3, n4

def find_primary():
    for h in HOSTS:
        try:
            c = psycopg.connect(f'host={h} user=postgres dbname=postgres connect_timeout=1', autocommit=True)
            if not c.execute('select pg_is_in_recovery()').fetchone()[0]:
                return c
            c.close()
        except Exception:
            pass
    return None

def emit(s):
    sys.stdout.write(s + '\n'); sys.stdout.flush()

seq = 0; conn = None; host = None; notices = []
while not os.path.exists('/tmp/stop'):
    if conn is None:
        conn = find_primary()
        if conn is not None:
            host = conn.info.host
        if conn is None:
            time.sleep(0.2); continue
        conn.add_notice_handler(lambda d: notices.append(d.message_primary))
        try:
            conn.execute('create table if not exists w (id text primary key, ts text)')
        except Exception:
            conn = None; continue
    if os.path.exists(f'/tmp/pause-{PREFIX}'):   # the client is idle (no commits) while this file exists
        time.sleep(0.05); continue
    seq += 1; rid = f'{PREFIX}{seq}'
    try:
        notices.clear()
        # statement_timeout does not bound the wait for the standby, so cancel from the client after 10 s.
        timer = threading.Timer(10, conn.cancel_safe); timer.start()
        try:
            conn.execute('insert into w values (%s, now()::text)', (rid,))  # autocommit: returns only after the ack
        finally:
            timer.cancel()
        if any('synchronous replication' in n for n in notices):
            emit(f'FAIL {rid} {time.time():.3f} commit not acknowledged within 10 s (wait cancelled)')
        else:
            emit(f'ACK {rid} {time.time():.3f} {host}')
    except psycopg.OperationalError as e:
        emit(f'UNKNOWN {rid} {time.time():.3f} {str(e).strip()[:80]}'); conn = None
    except Exception as e:
        emit(f'FAIL {rid} {time.time():.3f} {str(e).strip()[:80]}')
        try:
            conn.rollback()
        except Exception:
            conn = None
    time.sleep(0.2)
emit(f'STOPPED after {seq} attempts')
