# Patroni built from this checkout (the repros branch is v4.1.5, unmodified; a fix branch adds its fix) on the
# official PostgreSQL 16.6 image. Build context: the repository root (see docker-compose.yml).
# iproute2: tc netem for --dcs-delay; jq: reading Patroni's REST API.
FROM postgres:16.6-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends python3-venv curl iproute2 jq \
 && python3 -m venv /opt/venv && /opt/venv/bin/pip install --no-cache-dir "psycopg[binary]==3.2.3" \
 && rm -rf /var/lib/apt/lists/* && mkdir -p /data && chown postgres:postgres /data
ENV PATH=/opt/venv/bin:$PATH
COPY setup.py README.rst requirements.txt /src/
COPY patroni /src/patroni
RUN pip install --no-cache-dir "/src[etcd3]" && rm -rf /src
COPY repros/docker/entrypoint.sh repros/docker/patroni.yml.tpl /
USER postgres
ENTRYPOINT ["/entrypoint.sh"]
