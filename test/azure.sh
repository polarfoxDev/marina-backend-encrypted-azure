#!/usr/bin/env bash
# Helper for testing against a real Azure Storage account (see README, "Testing").
#
#   test/azure.sh login      sign in to Azure (device code; once)
#   test/azure.sh setup      create resource group, storage account and container,
#                            seed blobs for the retention check, write .config.secret.yml
#   test/azure.sh verify     check retention, download + decrypt the latest backup
#   test/azure.sh teardown   delete the resource group (and with it everything above)
#
# The Azure CLI runs inside the backend image; the login is kept in the
# docker volume "marina-azure-cli". Settings: LOCATION (default germanywestcentral),
# RESOURCE_GROUP (default marina-azure-test), BACKEND_IMAGE, SKIP_BUILD=1.
set -euo pipefail

cd "$(dirname "$0")"

BACKEND_IMAGE=${BACKEND_IMAGE:-marina-backend-encrypted-azure:dev}
RESOURCE_GROUP=${RESOURCE_GROUP:-marina-azure-test}
LOCATION=${LOCATION:-germanywestcentral}
CONTAINER=backups
INSTANCE=azure
STATE=.azure-test.env # account name + password, gitignored

az() {
    docker run --rm -i \
        -v marina-azure-cli:/root/.azure \
        -v "$PWD:/work" -w /work \
        --entrypoint az "$BACKEND_IMAGE" "$@"
}

buildImage() {
    if [ -z "${SKIP_BUILD:-}" ]; then
        echo "Building $BACKEND_IMAGE"
        docker build -q -t "$BACKEND_IMAGE" .. >/dev/null
    fi
}

loadState() {
    [ -f "$STATE" ] || { echo "No $STATE found, run '$0 setup' first" >&2; exit 1; }
    # shellcheck source=/dev/null
    . "./$STATE"
    ACCOUNT_KEY=$(az storage account keys list -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" --query '[0].value' -o tsv)
}

# az storage calls with the account key
azStorage() {
    docker run --rm -i \
        -e AZURE_STORAGE_ACCOUNT="$ACCOUNT_NAME" -e AZURE_STORAGE_KEY="$ACCOUNT_KEY" \
        -v "$PWD:/work" -w /work \
        --entrypoint az "$BACKEND_IMAGE" storage "$@"
}

case "${1:-}" in
login)
    buildImage
    az login --use-device-code --output none
    az account show --query '{subscription:name, id:id, user:user.name}' -o table
    ;;

setup)
    buildImage
    az account show --query '{subscription:name, id:id}' -o table
    if [ -f "$STATE" ]; then
        # shellcheck source=/dev/null
        . "./$STATE"
        echo "Reusing storage account $ACCOUNT_NAME from $STATE"
    else
        ACCOUNT_NAME="marinatest$(openssl rand -hex 4)"
        PASSWORD=$(openssl rand -hex 24)
        printf 'ACCOUNT_NAME=%s\nPASSWORD=%s\n' "$ACCOUNT_NAME" "$PASSWORD" > "$STATE"
    fi

    echo "Creating resource group $RESOURCE_GROUP in $LOCATION"
    az group create -n "$RESOURCE_GROUP" -l "$LOCATION" --tags purpose=marina-backend-test --output none
    echo "Creating storage account $ACCOUNT_NAME (Standard_LRS)"
    az storage account create -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" -l "$LOCATION" \
        --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
        --allow-blob-public-access false --output none
    ACCOUNT_KEY=$(az storage account keys list -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" --query '[0].value' -o tsv)

    echo "Creating container $CONTAINER"
    azStorage container create --name "$CONTAINER" --output none

    echo "Seeding blobs for the retention check"
    echo seed > .seed
    for name in "$INSTANCE-201903101000.tar.gpg" "$INSTANCE-other-201903101000.tar.gpg" "README.txt"; do
        azStorage blob upload --container-name "$CONTAINER" --name "$name" --file /work/.seed \
            --overwrite --no-progress --output none
    done
    rm -f .seed

    cat > .config.secret.yml <<EOF
instances:
  - id: $INSTANCE
    customImage: $BACKEND_IMAGE
    schedule: "* * * * *"
    env:
      ACCOUNT_KEY: "$ACCOUNT_KEY"
      ACCOUNT_NAME: $ACCOUNT_NAME
      CONTAINER_NAME: $CONTAINER
      BLOB_TIER: Cool
      ENCRYPTION_PASSWORD: "$PASSWORD"
      KEEP_DAYS: 1
    targets:
      - db: db
      - volume: test_data
EOF
    echo "Wrote .config.secret.yml. Next: docker compose up -d, wait two minutes, then '$0 verify'"
    ;;

verify)
    loadState
    fail=0
    blobs=$(azStorage blob list --container-name "$CONTAINER" --num-results '*' \
        --query '[].{name:name, tier:properties.blobTier, size:properties.contentLength}' -o tsv | sort)
    echo "Blobs:"; echo "$blobs" | sed 's/^/  /'
    names=$(cut -f1 <<<"$blobs")

    if grep -qxF "$INSTANCE-201903101000.tar.gpg" <<<"$names"; then
        echo "FAIL: old backup $INSTANCE-201903101000.tar.gpg was not deleted by retention"; fail=1
    else
        echo "[ok] old backup deleted by retention"
    fi
    for name in "$INSTANCE-other-201903101000.tar.gpg" README.txt; do
        if grep -qxF "$name" <<<"$names"; then echo "[ok] $name untouched"; else echo "FAIL: $name was deleted"; fail=1; fi
    done

    latest=$(grep -E "^$INSTANCE-[0-9]{12}\.tar\.gpg"$'\t' <<<"$blobs" | tail -1 || true)
    if [ -z "$latest" ]; then
        echo "FAIL: no backup from Marina found yet (is it running? 'docker compose logs marina')"; exit 1
    fi
    latestName=$(cut -f1 <<<"$latest")
    [ "$(cut -f2 <<<"$latest")" = "Cool" ] && echo "[ok] $latestName is in the Cool tier" \
        || { echo "FAIL: $latestName tier is $(cut -f2 <<<"$latest")"; fail=1; }

    echo "Downloading and decrypting $latestName"
    rm -rf .restore && mkdir -p .restore
    azStorage blob download --container-name "$CONTAINER" --name "$latestName" \
        --file /work/.restore/backup.tar.gpg --no-progress --output none
    docker run --rm -v "$PWD/.restore:/r" -e PASSWORD="$PASSWORD" --entrypoint bash "$BACKEND_IMAGE" -c '
        gpg --batch --quiet --passphrase-fd 3 -d /r/backup.tar.gpg 3<<<"$PASSWORD" | tar -xf - -C /r
        rm /r/backup.tar.gpg; chmod -R a+rwX /r'
    (cd .restore && find . -type f -exec ls -l {} \; | awk '{print "  " $5 "\t" $9}')
    if [ "$(cat .restore/backup/*/volume/test_data/test.txt 2>/dev/null)" = "volume test data" ] \
        && [ -s "$(ls .restore/backup/*/db/db/* 2>/dev/null | head -1)" ]; then
        echo "[ok] restored volume file and database dump"
    else
        echo "FAIL: restored data incomplete"; fail=1
    fi
    rm -rf .restore

    [ "$fail" -eq 0 ] && echo "Real Azure test PASSED" || { echo "Real Azure test FAILED"; exit 1; }
    ;;

teardown)
    echo "Deleting resource group $RESOURCE_GROUP and everything in it"
    az group delete -n "$RESOURCE_GROUP" --yes --output none
    rm -f "$STATE" .config.secret.yml
    echo "Done. To also sign out: docker volume rm marina-azure-cli"
    ;;

*)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
