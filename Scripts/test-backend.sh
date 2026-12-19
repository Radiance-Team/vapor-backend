#!/usr/bin/env bash
set -euo pipefail

# Each database suite migrates and reverts its schema. Never use a real catalog.
: "${DATABASE_NAME:?Set DATABASE_NAME to a disposable test database}"
: "${DATABASE_HOST:?Set DATABASE_HOST explicitly for the test database}"

# Reject DATABASE_URL because it takes precedence in configure() and could silently
# pointing destructive migration tests at a different database.
if [[ -n "${DATABASE_URL:-}" ]]; then
    echo 'Unset DATABASE_URL; this runner uses explicit DATABASE_* test settings' >&2
    exit 1
fi

# Application.make loads dotenv files. Export a complete test URL first so a
# DATABASE_URL in .env or .env.testing cannot override the disposable target.
urlencode() {
    local LC_ALL=C value=$1 encoded='' byte character index
    for ((index = 0; index < ${#value}; index++)); do
        character=${value:index:1}
        case "$character" in
            [a-zA-Z0-9.~_-]) encoded+=$character ;;
            *)
                printf -v byte '%d' "'$character"
                printf -v byte '%%%02X' "$((byte & 255))"
                encoded+=$byte
                ;;
        esac
    done
    printf '%s' "$encoded"
}

test_port=${DATABASE_PORT:-5432}
if [[ ! "$DATABASE_HOST" =~ ^[a-zA-Z0-9._:-]+$ ]] ||
   [[ ! "$test_port" =~ ^[0-9]{1,5}$ ]] ||
   ((10#$test_port < 1 || 10#$test_port > 65535)); then
    echo 'Set a valid test DATABASE_HOST and DATABASE_PORT (1–65535)' >&2
    exit 1
fi
test_host=$DATABASE_HOST
if [[ "$test_host" == *:* ]]; then test_host="[$test_host]"; fi
export DATABASE_URL="postgres://$(urlencode "${DATABASE_USERNAME:-vapor_username}"):$(urlencode "${DATABASE_PASSWORD:-vapor_password}")@$test_host:$test_port/$(urlencode "$DATABASE_NAME")?sslmode=disable"

# Pin integration settings before Vapor loads dotenv. Provider fixtures must opt in
# explicitly so developer credentials and feature flags never affect a suite.
export FIREBASE_REPLICATION_ENABLED=false CATALOG_IMPORT_ENABLED=false
export FIREBASE_SERVICE_ACCOUNT_JSON='' FIREBASE_PROJECT_ID='' FIREBASE_DATABASE_ID=''
export CLERK_ISSUER=https://issuer.example.test CLERK_SECRET_KEY='' CLERK_ADMIN_IDS=''
export CF_ACCOUNT_ID='' CF_API_KEY='' DISCORD_MODERATION_WEBHOOK_URL=''
export IMAGE_PROCESSING_DEFAULT_POLICY=standard
export DISCORD_PUBLICATION_WEBHOOK_URL=''
export OG_GEN_TOKEN='' OG_ENGINE_URL=https://engine.example.test/og

cd "$(dirname "$0")/.."
swift build --build-tests --jobs "${SWIFT_JOBS:-4}"
suite_file=$(mktemp)
trap 'rm -f "$suite_file"' EXIT
swift test list --skip-build |
    awk -F/ -v selected="${1:-}" '/^VaporBackendTests[.]/ {
        if (selected == "" || $1 == selected || $1 == "VaporBackendTests." selected) print $1
    }' |
    sort -u > "$suite_file"
if [[ ! -s "$suite_file" ]]; then
    echo 'No backend test suites discovered' >&2
    exit 1
fi

# Swift Testing suites can otherwise overlap their database migration/revert.
completed_suites=0
while IFS= read -r suite; do
    printf 'Running %s\n' "$suite"
    swift test --skip-build --no-parallel --filter "^${suite}/"
    completed_suites=$((completed_suites + 1))
done < "$suite_file"
printf 'Passed %d backend suites\n' "$completed_suites"
