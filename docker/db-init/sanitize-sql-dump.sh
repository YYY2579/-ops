#!/bin/sh
set -eu

if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
  echo "ERROR: a MySQL dump path is required" >&2
  exit 64
fi

sql_file="$1"
sanitized_file="${sql_file}.sanitized"

if ! awk '
  /^SET @MYSQLDUMP_TEMP_LOG_BIN =/ { next }
  /^SET @@SESSION\.SQL_LOG_BIN[ =]/ { next }
  /^SET @@GLOBAL\.GTID_PURGED=/ { skipping_gtid = 1 }
  skipping_gtid {
    if ($0 ~ /;[[:space:]]*$/) {
      skipping_gtid = 0
    }
    next
  }
  { print }
  END {
    if (skipping_gtid) {
      exit 1
    }
  }
' "${sql_file}" > "${sanitized_file}"; then
  rm -f "${sanitized_file}"
  echo "ERROR: failed to sanitize MySQL replication metadata" >&2
  exit 1
fi

if grep -Eq 'SQL_LOG_BIN|GTID_PURGED' "${sanitized_file}"; then
  rm -f "${sanitized_file}"
  echo "ERROR: privileged replication metadata remains in MySQL dump" >&2
  exit 1
fi

mv "${sanitized_file}" "${sql_file}"
