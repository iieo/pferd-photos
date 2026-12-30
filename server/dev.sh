#!/usr/bin/env bash
# Starts a development server on 127.0.0.1:8080 with folder storage and its own Postgres
# container. `--fresh` first deletes the data of this development server: the database `photos`
# and server/.dev. Other databases in the container stay.
set -euo pipefail
cd "$(dirname "$0")/.."

name=photos-dev-db
data=server/.dev

if ! docker inspect "$name" >/dev/null 2>&1; then
    docker run -d --name "$name" -p 127.0.0.1:55433:5432 \
        -e POSTGRES_USER=photos -e POSTGRES_PASSWORD=photos -e POSTGRES_DB=photos \
        postgres:16 >/dev/null
fi
docker start "$name" >/dev/null
until docker exec "$name" pg_isready -q -h 127.0.0.1 -U photos; do sleep 0.5; done

if [[ "${1:-}" == "--fresh" ]]; then
    docker exec "$name" dropdb -U photos --maintenance-db=postgres --if-exists --force photos
    docker exec "$name" createdb -U photos --maintenance-db=postgres photos
    rm -rf server/.dev
fi
mkdir -p "$data"

export PHOTOS_DATABASE_URL=postgres://photos:photos@127.0.0.1:55433/photos
export PHOTOS_LISTEN="${PHOTOS_LISTEN:-127.0.0.1:8080}"
export PHOTOS_PUBLIC_URL="${PHOTOS_PUBLIC_URL:-http://localhost:8080}"
export PHOTOS_STORAGE="$data/storage"
export PHOTOS_REGISTRATION="${PHOTOS_REGISTRATION:-open}"
export PHOTOS_WEB_DIR=web/dist
# Only for development: codes in the log instead of a mail, and generous limits.
export PHOTOS_DEV_LOG_CODES=true
export PHOTOS_DEV_RATE_LIMIT_FACTOR=100

cargo build -p photo-server -j 4
exec target/debug/server
