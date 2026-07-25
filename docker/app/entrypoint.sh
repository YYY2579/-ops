#!/usr/bin/env bash
set -Eeuo pipefail

umask 027

data_dir="${HOME:-/var/lib/opscloud}/opscloud-data"
log_dir="${HOME:-/var/lib/opscloud}/logs"

if [[ "$(id -u)" == "0" ]]; then
  install -d -o opscloud -g opscloud -m 0750 "${data_dir}" "${log_dir}"
  chown opscloud:opscloud "${data_dir}" "${log_dir}"
fi

java_args=()
if [[ -n "${JAVA_OPTS:-}" ]]; then
  read -r -a java_args <<< "${JAVA_OPTS}"
fi

java_args+=(
  "-Dfile.encoding=UTF-8"
  "--add-opens=java.base/java.lang=ALL-UNNAMED"
  "--add-opens=java.base/sun.net.util=ALL-UNNAMED"
  "-jar"
  "/opt/opscloud/opscloud-manage-prod.jar"
)

if [[ "$(id -u)" == "0" ]]; then
  exec setpriv --reuid=10001 --regid=10001 --init-groups \
    java "${java_args[@]}"
fi

exec java "${java_args[@]}"
