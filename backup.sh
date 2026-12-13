#!/bin/bash
set -euo pipefail

echo "=============================================="
echo "Marina Encrypted Azure Blob Storage Backend"
echo "=============================================="
echo ""
echo "Instance ID: ${MARINA_INSTANCE_ID:-unknown}"
echo "Node:        ${MARINA_HOSTNAME:-unknown}"
echo "Run:         ${MARINA_TIMESTAMP:-unknown}"
echo "Targets:     ${MARINA_TARGETS:-unknown}"
echo ""

# --- Validate configuration -------------------------------------------------

if [ ! -d "/backup" ]; then
    echo "ERROR: /backup directory not found"
    exit 1
fi

if [ -z "${ACCOUNT_KEY:-}" ] || [ -z "${ACCOUNT_NAME:-}" ] || [ -z "${CONTAINER_NAME:-}" ] || [ -z "${BLOB_TIER:-}" ]; then
    echo "ERROR: ACCOUNT_KEY, ACCOUNT_NAME, CONTAINER_NAME, and BLOB_TIER environment variables must be set"
    exit 1
fi

if [ -z "${ENCRYPTION_PASSWORD:-}" ]; then
    echo "ERROR: ENCRYPTION_PASSWORD environment variable must be set"
    exit 1
fi

if [ -z "${MARINA_INSTANCE_ID:-}" ]; then
    echo "ERROR: MARINA_INSTANCE_ID is not set (it is provided by Marina)"
    exit 1
fi

# Retention values: unset, empty or "null" mean 0
retentionValue() {
    local name="$1" value="${!1:-0}"
    if [ -z "$value" ] || [ "$value" = "null" ]; then
        value=0
    fi
    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "ERROR: $name must be a non-negative integer, got '$value'" >&2
        exit 1
    fi
    echo "$((10#$value))"
}
keepDays=$(retentionValue KEEP_DAYS)
keepMonthly=$(retentionValue KEEP_MONTHLY)
keepYearly=$(retentionValue KEEP_YEARLY)

# Credentials go through the environment rather than the command line,
# so they don't show up in the process list.
export AZURE_STORAGE_ACCOUNT="$ACCOUNT_NAME"
export AZURE_STORAGE_KEY="$ACCOUNT_KEY"
azArgs=(--container-name "$CONTAINER_NAME")
if [ -n "${BLOB_ENDPOINT:-}" ]; then
    azArgs+=(--blob-endpoint "$BLOB_ENDPOINT")
fi

# --- Archive and encrypt ----------------------------------------------------

# Marina stages this run's data in /backup/$MARINA_TIMESTAMP. Only archive
# that directory, so leftovers from an interrupted earlier run aren't included.
if [ -n "${MARINA_TIMESTAMP:-}" ] && [ -d "/backup/$MARINA_TIMESTAMP" ]; then
    sourceDir="/backup/$MARINA_TIMESTAMP"
else
    sourceDir="/backup"
fi

echo "Backup source: $sourceDir"
ls -lah "$sourceDir"
echo ""

if [ -z "$(ls -A "$sourceDir")" ]; then
    echo "ERROR: $sourceDir is empty, nothing to back up"
    exit 1
fi

archive=$(mktemp /tmp/archive.XXXXXX.tar.gpg)
trap 'rm -f "$archive"' EXIT

echo "Creating encrypted archive..."
tar -cf - "$sourceDir" \
    | gpg --batch --yes --symmetric --cipher-algo AES256 \
        --passphrase-fd 3 -o "$archive" 3<<<"$ENCRYPTION_PASSWORD"
ls -lh "$archive"

# --- Upload -----------------------------------------------------------------

backupPrefix="$MARINA_INSTANCE_ID-"
backupName="$backupPrefix$(date -u '+%Y%m%d%H%M').tar.gpg"

echo "Uploading $backupName (tier: $BLOB_TIER)..."
az storage blob upload "${azArgs[@]}" \
    --name "$backupName" \
    --file "$archive" \
    --tier "$BLOB_TIER" \
    --no-progress \
    --output none
rm -f "$archive"

# --- Retention --------------------------------------------------------------

if [ "$keepDays" -eq 0 ] && [ "$keepMonthly" -eq 0 ] && [ "$keepYearly" -eq 0 ]; then
    echo "No retention configured (KEEP_DAYS, KEEP_MONTHLY and KEEP_YEARLY are 0), keeping all backups."
    echo "Backup process completed successfully."
    exit 0
fi

echo "Applying retention: all backups of the past $keepDays days," \
    "the first backup of each of the past $keepMonthly months," \
    "the first backup of each of the past $keepYearly years..."

now=$(date -u +%s)
dailyCutoff=$(( now - keepDays * 86400 ))
# Months/years are counted including the current one: KEEP_MONTHLY=6 in
# December keeps July to December.
monthlyCutoff=$(date -u -d "$(date -u -d "@$now" +%Y-%m-15) -$keepMonthly months" +%Y-%m)
yearlyCutoff=$(( $(date -u -d "@$now" +%Y) - keepYearly ))

# Only blobs this instance created: "<instance id>-<YYYYMMDDHHMM>.tar.gpg".
# Other files in the container, and other instances' backups, are left alone.
pattern="^${MARINA_INSTANCE_ID//./\\.}-([0-9]{12})\\.tar\\.gpg$"

mapfile -t blobs < <(
    az storage blob list "${azArgs[@]}" \
        --prefix "$backupPrefix" \
        --num-results '*' \
        --query '[].name' \
        --output json \
    | jq -r '.[]' \
    | grep -E "$pattern" \
    || true
)

# Oldest first, by the timestamp in the name, so the first backup of each
# month/year is the one that is kept.
mapfile -t blobs < <(
    for name in "${blobs[@]}"; do
        [[ "$name" =~ $pattern ]] && echo "${BASH_REMATCH[1]} $name"
    done | sort -k1,1 | cut -d' ' -f2-
)

declare -A keptMonths=()
declare -A keptYears=()
lastIndex=$(( ${#blobs[@]} - 1 ))
deleted=0

for i in "${!blobs[@]}"; do
    name="${blobs[$i]}"
    [[ "$name" =~ $pattern ]]
    ts="${BASH_REMATCH[1]}"
    blobTime=$(date -u -d "${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:8:2}:${ts:10:2}" +%s)
    month="${ts:0:4}-${ts:4:2}"
    year="${ts:0:4}"

    reason=""
    if [ "$i" -eq "$lastIndex" ]; then
        reason="latest backup"
    elif [ "$keepDays" -gt 0 ] && [ "$blobTime" -ge "$dailyCutoff" ]; then
        reason="within the past $keepDays days"
    elif [ "$keepMonthly" -gt 0 ] && [[ "$month" > "$monthlyCutoff" ]] && [ -z "${keptMonths[$month]:-}" ]; then
        reason="first backup of $month"
    elif [ "$keepYearly" -gt 0 ] && [ "$year" -gt "$yearlyCutoff" ] && [ -z "${keptYears[$year]:-}" ]; then
        reason="first backup of $year"
    fi

    if [ -n "$reason" ]; then
        echo "Keeping $name ($reason)"
        keptMonths[$month]=1
        keptYears[$year]=1
    else
        echo "Deleting $name"
        az storage blob delete "${azArgs[@]}" --name "$name" --output none
        deleted=$((deleted + 1))
    fi
done

echo "Retention done: ${#blobs[@]} backups found, $deleted deleted."
echo "Backup process completed successfully."
