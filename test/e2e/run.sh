#!/usr/bin/env bash
# End-to-end test: Marina + this backend + Azurite (Azure Storage emulator).
#
#  1. Build the backend image (skip with SKIP_BUILD=1)
#  2. Start Azurite, create the container and seed it with old backups
#  3. Start a MariaDB container and a volume with test data
#  4. Start Marina with this backend as a customImage instance and trigger a run
#  5. Check that the run succeeded, the new blob decrypts to the staged data,
#     and retention deleted exactly the expected blobs
#  6. Check that the backend fails without ENCRYPTION_PASSWORD
#
# Usage: test/e2e/run.sh   (from anywhere; KEEP=1 leaves everything running)
set -euo pipefail

cd "$(dirname "$0")/../.."

MARINA_IMAGE=${MARINA_IMAGE:-polarfoxdev/marina:1.0.0}
BACKEND_IMAGE=${BACKEND_IMAGE:-marina-backend-encrypted-azure:e2e}
AZURITE_IMAGE=${AZURITE_IMAGE:-mcr.microsoft.com/azure-storage/azurite:3.38.0}
TIMEOUT=${TIMEOUT:-300}

P=marina-azure-e2e
INSTANCE=e2e
CONTAINER=backups
PASSWORD="e2e-secret passphrase"
# Azurite's well-known development account
ACCOUNT_NAME=devstoreaccount1
ACCOUNT_KEY="Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw=="

WORK=$(mktemp -d "${TMPDIR:-/tmp}/$P.XXXXXX")
FAIL=0

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { echo "FAIL: $*" >&2; FAIL=1; }

cleanup() {
    if [ -n "${KEEP:-}" ]; then
        log "KEEP set, leaving containers and $WORK in place"
        return
    fi
    log "Cleaning up"
    docker rm -f "$P-marina" "$P-db" "$P-app" "$P-azurite" >/dev/null 2>&1 || true
    docker volume rm -f "$P-data" "$P-marina-data" >/dev/null 2>&1 || true
    # Marina writes the staging directory as root
    docker run --rm -v "$WORK:/work" alpine:3.25 rm -rf /work/staging >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# Runs az inside the backend image against Azurite
az() {
    docker run --rm \
        -e AZURE_STORAGE_ACCOUNT="$ACCOUNT_NAME" \
        -e AZURE_STORAGE_KEY="$ACCOUNT_KEY" \
        -v "$WORK:/work" \
        --entrypoint az "$BACKEND_IMAGE" "$@" --blob-endpoint "$BLOB_ENDPOINT"
}

# GNU date from the backend image (macOS only has BSD date)
gnuDate() { docker run --rm --entrypoint date "$BACKEND_IMAGE" -u "$@"; }

# --- 1. Build ------------------------------------------------------------------

if [ -z "${SKIP_BUILD:-}" ]; then
    log "Building $BACKEND_IMAGE"
    docker build -q -t "$BACKEND_IMAGE" . >/dev/null
fi
docker pull -q "$MARINA_IMAGE" >/dev/null 2>&1 || docker image inspect "$MARINA_IMAGE" >/dev/null

# --- 2. Azurite ----------------------------------------------------------------

# All containers sit on the default bridge network, like the backend container
# Marina starts, so it can reach Azurite by IP.
log "Starting Azurite"
docker rm -f "$P-azurite" >/dev/null 2>&1 || true
docker run -d --name "$P-azurite" "$AZURITE_IMAGE" \
    azurite-blob --blobHost 0.0.0.0 --skipApiVersionCheck --loose >/dev/null
AZURITE_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-azurite")
BLOB_ENDPOINT="http://$AZURITE_IP:10000/$ACCOUNT_NAME"

for _ in $(seq 1 30); do
    az storage container create --name "$CONTAINER" --output none >/dev/null 2>&1 && break
    sleep 1
done
az storage container show --name "$CONTAINER" --output none

# Retention under test: KEEP_DAYS=7, KEEP_MONTHLY=3, KEEP_YEARLY=2.
# Times are pinned to the middle of the reference day/month so the test doesn't
# depend on the day of the month it runs on.
read -r recent prevMonthFirst prevMonthSecond lastYearFirst lastYearSecond < <(
    docker run --rm --entrypoint bash "$BACKEND_IMAGE" -c '
        month=$(date -u +%Y-%m-01); lastYear=$(( $(date -u +%Y) - 1 ))
        for d in "-2 days" "$month -1 month +1 day 10:00" "$month -1 month +2 days 10:00" \
            "$lastYear-01-10 10:00" "$lastYear-02-10 10:00"; do
            printf "%s " "'"$INSTANCE"'-$(date -u -d "$d" +%Y%m%d%H%M).tar.gpg"
        done; echo')
# recent:          within 7 days        -> keep
# prevMonthFirst:  first of last month  -> keep
# prevMonthSecond: second of last month -> delete
# lastYearFirst:   first of last year   -> keep
# lastYearSecond:  second of last year  -> delete
ancient="$INSTANCE-201903101000.tar.gpg"                    # outside every window -> delete
otherInstance="$INSTANCE-other-201903101000.tar.gpg"        # other instance -> untouched
unrelated="README.txt"                                      # not a backup -> untouched

log "Seeding old blobs"
echo "seed" > "$WORK/seed"
for name in "$recent" "$prevMonthFirst" "$prevMonthSecond" "$lastYearFirst" "$lastYearSecond" \
    "$ancient" "$otherInstance" "$unrelated"; do
    az storage blob upload --container-name "$CONTAINER" --name "$name" --file /work/seed --no-progress --output none
done

# --- 3. Backup targets ---------------------------------------------------------

log "Starting MariaDB and test volume"
docker rm -f "$P-db" "$P-app" >/dev/null 2>&1 || true
docker volume rm -f "$P-data" >/dev/null 2>&1 || true
docker run -d --name "$P-db" -e MARIADB_ROOT_PASSWORD=e2epass -e MARIADB_DATABASE=e2e mariadb:11 >/dev/null
docker volume create "$P-data" >/dev/null
docker run --rm -v "$P-data:/data" alpine:3.25 sh -c \
    'echo "volume test data" > /data/test.txt && head -c 1048576 /dev/urandom > /data/random.bin'
VOLUME_SUM=$(docker run --rm -v "$P-data:/data" alpine:3.25 sha256sum /data/random.bin | cut -d' ' -f1)

for _ in $(seq 1 60); do
    docker exec "$P-db" mariadb -uroot -pe2epass -e 'SELECT 1' e2e >/dev/null 2>&1 && break
    sleep 1
done
docker exec "$P-db" mariadb -uroot -pe2epass e2e -e \
    "CREATE TABLE marker (v VARCHAR(32)); INSERT INTO marker VALUES ('e2e-db-marker');"

# --- 4. Marina -----------------------------------------------------------------

mkdir -p "$WORK/staging"
cat > "$WORK/config.yml" <<EOF
instances:
  - id: $INSTANCE
    customImage: $BACKEND_IMAGE
    schedule: "0 0 1 1 *"
    env:
      ACCOUNT_NAME: $ACCOUNT_NAME
      ACCOUNT_KEY: "$ACCOUNT_KEY"
      CONTAINER_NAME: $CONTAINER
      BLOB_ENDPOINT: $BLOB_ENDPOINT
      BLOB_TIER: Cool
      ENCRYPTION_PASSWORD: "$PASSWORD"
      KEEP_DAYS: 7
      KEEP_MONTHLY: 3
      KEEP_YEARLY: 2
    targets:
      - db: $P-db
      - volume: $P-data
EOF

log "Starting Marina ($MARINA_IMAGE)"
docker rm -f "$P-marina" >/dev/null 2>&1 || true
docker volume rm -f "$P-marina-data" >/dev/null 2>&1 || true
docker run -d --name "$P-marina" \
    -v /var/run/docker.sock:/var/run/docker.sock:ro \
    -v "$WORK/staging:/backup" \
    -v "$P-marina-data:/var/lib/marina" \
    -v "$WORK/config.yml:/config.yml:ro" \
    -p 127.0.0.1::8080 \
    "$MARINA_IMAGE" >/dev/null
API="http://$(docker port "$P-marina" 8080/tcp | head -1)"

marinaLogs() { echo "----- marina logs -----"; docker logs "$P-marina" 2>&1 | tail -100; echo "-----------------------"; }

for _ in $(seq 1 60); do
    curl -fsS "$API/api/health" >/dev/null 2>&1 && break
    sleep 1
done
if ! curl -fsS "$API/api/health" >/dev/null; then
    marinaLogs
    echo "Marina API did not come up" >&2
    exit 1
fi

# The manager may need a moment to register the instance
log "Triggering backup"
for _ in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API/api/schedules/$INSTANCE/run")
    [ "$code" = "202" ] && break
    sleep 1
done
[ "$code" = "202" ] || { marinaLogs; echo "Triggering the run returned HTTP $code" >&2; exit 1; }

log "Waiting for the run to finish (up to ${TIMEOUT}s)"
status=""
deadline=$(( $(date +%s) + TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
    status=$(curl -fsS "$API/api/status/$INSTANCE" | jq -r 'max_by(.id) | select(.lastCompletedAt != null) | .status' 2>/dev/null || true)
    case "$status" in
        success|partial_success|failed|aborted) break ;;
    esac
    sleep 3
done

jobId=$(curl -fsS "$API/api/status/$INSTANCE" | jq -r 'max_by(.id) | .id')
echo "----- job log -----"
curl -fsS "$API/api/logs/job/$jobId?limit=500" | jq -r '.[] | "\(.level)\t\(.message)"' 2>/dev/null || true
echo "-------------------"

if [ "$status" != "success" ]; then
    marinaLogs
    echo "Backup run did not succeed (status: '${status:-timeout}')" >&2
    exit 1
fi
log "Backup run succeeded"

# --- 5. Verify -----------------------------------------------------------------

blobs=$(az storage blob list --container-name "$CONTAINER" --num-results '*' \
    --query '[].name' --output json | jq -r '.[]' | sort)
echo "Blobs after the run:"; echo "$blobs" | sed 's/^/  /'

has() { grep -qxF "$1" <<<"$blobs"; }
for name in "$recent" "$prevMonthFirst" "$lastYearFirst" "$otherInstance" "$unrelated"; do
    has "$name" && echo "[ok] kept $name" || fail "$name should have been kept"
done
for name in "$prevMonthSecond" "$lastYearSecond" "$ancient"; do
    has "$name" && fail "$name should have been deleted" || echo "[ok] deleted $name"
done

seeded=" $recent $prevMonthFirst $prevMonthSecond $lastYearFirst $lastYearSecond $ancient $otherInstance $unrelated "
newBlob=""
for name in $blobs; do
    [[ "$seeded" == *" $name "* ]] && continue
    newBlob="$name"
done
if [[ ! "$newBlob" =~ ^$INSTANCE-[0-9]{12}\.tar\.gpg$ ]]; then
    fail "no new backup blob found (got '$newBlob')"
else
    echo "[ok] new backup $newBlob"

    tier=$(az storage blob show --container-name "$CONTAINER" --name "$newBlob" --query properties.blobTier --output tsv)
    [ "$tier" = "Cool" ] && echo "[ok] blob tier is Cool" || fail "blob tier is '$tier', expected Cool"

    az storage blob download --container-name "$CONTAINER" --name "$newBlob" --file /work/backup.tar.gpg --no-progress --output none
    mkdir -p "$WORK/restore"
    docker run --rm -v "$WORK:/work" -e PASSWORD="$PASSWORD" --entrypoint bash "$BACKEND_IMAGE" -c '
        gpg --batch --quiet --passphrase-fd 3 -d /work/backup.tar.gpg 3<<<"$PASSWORD" | tar -xf - -C /work/restore
        chmod -R a+rwX /work/restore'

    restoreRoot=$(find "$WORK/restore/backup" -mindepth 1 -maxdepth 1 -type d | head -1)
    echo "Restored: $(cd "$WORK/restore" && find . -type f | sort | tr '\n' ' ')"

    content=$(cat "$restoreRoot/volume/$P-data/test.txt" 2>/dev/null || true)
    [ "$content" = "volume test data" ] && echo "[ok] volume file content" || fail "volume test.txt content is '$content'"

    sum=$(docker run --rm -v "$WORK:/work" alpine:3.25 sha256sum "/work/restore/${restoreRoot#"$WORK/restore/"}/volume/$P-data/random.bin" 2>/dev/null | cut -d' ' -f1 || true)
    [ "$sum" = "$VOLUME_SUM" ] && echo "[ok] volume binary checksum" || fail "random.bin checksum mismatch"

    if grep -rqs "e2e-db-marker" "$restoreRoot/db/$P-db"; then
        echo "[ok] database dump contains the marker row"
    else
        fail "database dump missing or without the marker row"
    fi

    if docker run --rm -v "$WORK:/work" --entrypoint bash "$BACKEND_IMAGE" -c \
        'gpg --batch --quiet --passphrase-fd 3 -d /work/backup.tar.gpg 3<<<"wrong" >/dev/null 2>&1'; then
        fail "archive decrypted with a wrong password"
    else
        echo "[ok] archive does not decrypt with a wrong password"
    fi
fi

# --- 6. Missing password -------------------------------------------------------

mkdir -p "$WORK/standalone/20260101-000000"
echo data > "$WORK/standalone/20260101-000000/file"
if out=$(docker run --rm -v "$WORK/standalone:/backup" \
    -e MARINA_INSTANCE_ID=standalone -e ACCOUNT_NAME=x -e ACCOUNT_KEY=x -e CONTAINER_NAME=x -e BLOB_TIER=Cool \
    "$BACKEND_IMAGE" 2>&1); then
    fail "backend succeeded without ENCRYPTION_PASSWORD"
elif ! grep -q "ENCRYPTION_PASSWORD environment variable must be set" <<<"$out"; then
    echo "$out"
    fail "backend failed without ENCRYPTION_PASSWORD, but not with the expected error"
else
    echo "[ok] backend fails without ENCRYPTION_PASSWORD"
fi

if [ "$FAIL" -ne 0 ]; then
    marinaLogs
    echo "E2E test FAILED" >&2
    exit 1
fi
echo "E2E test PASSED"
