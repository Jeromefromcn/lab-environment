#!/bin/bash
# Creates one database per name in $POSTGRES_MULTIPLE_DATABASES (comma-separated),
# owned by $POSTGRES_USER. Runs once, on first container init, via
# docker-entrypoint-initdb.d.
set -euo pipefail

if [ -z "${POSTGRES_MULTIPLE_DATABASES:-}" ]; then
  exit 0
fi

IFS=',' read -ra DBS <<< "$POSTGRES_MULTIPLE_DATABASES"
for db in "${DBS[@]}"; do
  echo "Creating database '$db'"
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE DATABASE "$db" OWNER "$POSTGRES_USER";
EOSQL
done
