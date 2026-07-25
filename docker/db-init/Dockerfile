# syntax=docker/dockerfile:1.7

FROM mysql:8.0

COPY init-db.sh /usr/local/bin/init-db
COPY sanitize-sql-dump.sh /usr/local/bin/sanitize-sql-dump
COPY opscloud-4.6.0-compat.sql /opt/opscloud/opscloud-4.6.0-compat.sql
COPY quartz-tables.sql /opt/opscloud/quartz-tables.sql
ADD --checksum=sha256:679f3617a81f485c3e18587b96dc57aad88bbf0bdb125f6419f331522e477ed2 \
  https://opscloud4-web.oss-eu-west-1.aliyuncs.com/package/4.6.0/opscloud4-github.sql \
  /opt/opscloud/opscloud4-github.sql

RUN chmod 0755 /usr/local/bin/init-db /usr/local/bin/sanitize-sql-dump \
  && /usr/local/bin/sanitize-sql-dump /opt/opscloud/opscloud4-github.sql

ENTRYPOINT ["/usr/local/bin/init-db"]
CMD []
