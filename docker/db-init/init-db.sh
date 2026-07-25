#!/bin/sh
set -eu

required_vars="MYSQL_HOST MYSQL_PORT MYSQL_DATABASE MYSQL_USER MYSQL_PASSWORD OPSCLOUD_SQL_SHA256"
for name in ${required_vars}; do
  eval "value=\${${name}:-}"
  if [ -z "${value}" ]; then
    echo "ERROR: ${name} is required" >&2
    exit 64
  fi
done

case "${MYSQL_DATABASE}" in
  *[!A-Za-z0-9_-]*)
    echo "ERROR: MYSQL_DATABASE contains unsupported characters" >&2
    exit 64
    ;;
esac

export MYSQL_PWD="${MYSQL_PASSWORD}"

mysql_cmd() {
  mysql \
    --protocol=TCP \
    --host="${MYSQL_HOST}" \
    --port="${MYSQL_PORT}" \
    --user="${MYSQL_USER}" \
    --database="${MYSQL_DATABASE}" \
    --default-character-set=utf8mb4 \
    "$@"
}

echo "Waiting for MySQL at ${MYSQL_HOST}:${MYSQL_PORT}..."
attempt=1
while ! mysql_cmd --batch --skip-column-names --execute='SELECT 1' >/dev/null 2>&1; do
  if [ "${attempt}" -ge 60 ]; then
    echo "ERROR: MySQL did not become ready" >&2
    exit 1
  fi
  attempt=$((attempt + 1))
  sleep 2
done

marker_exists="$(mysql_cmd --batch --skip-column-names --execute="
  SELECT COUNT(*)
  FROM information_schema.tables
  WHERE table_schema = '${MYSQL_DATABASE}'
    AND table_name = '_opscloud_compose_init';
")"

if [ "${marker_exists}" = "1" ]; then
  echo "Database initialization marker exists; nothing to do."
  exit 0
fi

table_count="$(mysql_cmd --batch --skip-column-names --execute="
  SELECT COUNT(*)
  FROM information_schema.tables
  WHERE table_schema = '${MYSQL_DATABASE}';
")"

if [ "${table_count}" != "0" ]; then
  echo "ERROR: database ${MYSQL_DATABASE} is not empty and has no Compose initialization marker." >&2
  echo "Refusing to overwrite an existing or partially initialized database." >&2
  exit 65
fi

echo "Importing OpsCloud 4.6.0 business schema..."
mysql_cmd --binary-mode=1 < /opt/opscloud/opscloud4-github.sql

echo "Applying OpsCloud 4.6.0 schema compatibility..."
mysql_cmd < /opt/opscloud/opscloud-4.6.0-compat.sql

echo "Installing Quartz 2.3.2 tables..."
mysql_cmd < /opt/opscloud/quartz-tables.sql

echo "Recording successful initialization..."
mysql_cmd --execute="
  CREATE TABLE _opscloud_compose_init (
    id TINYINT NOT NULL PRIMARY KEY,
    opscloud_version VARCHAR(32) NOT NULL,
    sql_sha256 CHAR(64) NOT NULL,
    initialized_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
  ) ENGINE=InnoDB;
  INSERT INTO _opscloud_compose_init (id, opscloud_version, sql_sha256)
  VALUES (1, '4.6.0', '${OPSCLOUD_SQL_SHA256}');
"

echo "Database initialization completed successfully."
