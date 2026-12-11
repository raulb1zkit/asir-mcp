#!/usr/bin/env bash
# PostgreSQL 17 (pgvector) + PostgREST v13 aislados con identidades sintéticas. Solo loopback.
set -euo pipefail
cd "$(dirname "$0")/../.."

network=$(docker network create "asir-corpus-api-$RANDOM-$RANDOM")
db=
api=
cleanup() {
    if [[ -n "$api" ]]; then docker rm -f "$api" >/dev/null 2>&1 || true; fi
    if [[ -n "$db" ]]; then docker rm -f "$db" >/dev/null 2>&1 || true; fi
    docker network rm "$network" >/dev/null 2>&1 || true
}
trap cleanup EXIT

pg_image="${ASIR_CORPUS_API_TEST_PG_IMAGE:-pgvector/pgvector:0.8.2-pg17-bookworm}"
pgrst_image="${ASIR_CORPUS_API_TEST_PGRST_IMAGE:-postgrest/postgrest:v13.0.4}"

db=$(docker run -d --network "$network" --network-alias db \
    -e POSTGRES_HOST_AUTH_METHOD=trust -p 127.0.0.1::5432 "$pg_image")
for attempt in {1..60}; do
    if docker exec "$db" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then break; fi
    sleep .25
done

docker exec -i "$db" psql -v ON_ERROR_STOP=1 -U postgres <<'SQL' >/dev/null
CREATE ROLE anon NOLOGIN NOINHERIT;
CREATE ROLE authenticated NOLOGIN NOINHERIT;
CREATE ROLE service_role NOLOGIN NOINHERIT;
CREATE ROLE authenticator LOGIN NOINHERIT;
GRANT anon, authenticated, service_role TO authenticator;
CREATE ROLE asir_owner LOGIN NOSUPERUSER CREATEROLE NOCREATEDB;
GRANT CREATE ON DATABASE postgres TO asir_owner;
GRANT ALL ON SCHEMA public TO asir_owner;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS unaccent WITH SCHEMA extensions;
GRANT USAGE ON SCHEMA extensions TO PUBLIC;
SQL

pg_port=$(docker port "$db" 5432/tcp | sed 's/.*://')
jwt_secret=$(openssl rand -hex 32)

api=$(docker run -d --network "$network" -p 127.0.0.1::3000 \
    -e "PGRST_JWT_SECRET=$jwt_secret" \
    -e "PGRST_DB_URI=postgres://authenticator@db:5432/postgres" \
    -e "PGRST_DB_SCHEMAS=public" \
    -e "PGRST_DB_ANON_ROLE=anon" \
    "$pgrst_image")
api_port=$(docker port "$api" 3000/tcp | sed 's/.*://')
for attempt in {1..60}; do
    if curl -qfsS "http://127.0.0.1:$api_port/" >/dev/null 2>&1; then break; fi
    sleep .25
done

export ASIR_CORPUS_API_TEST_DSN="host=127.0.0.1 port=$pg_port user=postgres dbname=postgres"
export ASIR_CORPUS_API_TEST_OWNER_DSN="host=127.0.0.1 port=$pg_port user=asir_owner dbname=postgres"
export ASIR_CORPUS_API_TEST_URL="http://127.0.0.1:$api_port"
export ASIR_CORPUS_API_TEST_JWT_SECRET="$jwt_secret"
export PYTHONPATH="tests:."
"${RAG_TEST_PYTHON:-.venv/bin/python}" -m unittest tests.test_corpus_https -v
