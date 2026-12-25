#!/bin/sh
set -eu

# Idempotently create the OWASP Dependency-Track database on first Postgres initialization.
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${POSTGRES_DB}" <<-'EOSQL'
  SELECT 'CREATE DATABASE dtrack'
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'dtrack')\gexec
EOSQL
