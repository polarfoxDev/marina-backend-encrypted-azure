# Marina Azure Blob Storage Backend (Encrypted)

Custom encrypted backup backend for [Marina](https://github.com/polarfoxDev/marina) that encrypts backups with GPG and uploads them to Azure Blob Storage.

This backend is designed to work with Marina's [custom backup backend system](https://github.com/polarfoxDev/marina?tab=readme-ov-file#custom-backup-backends).

## Project Status

Version 1.x of this backend works with Marina 1.x.

> [!WARNING]
> This backend is tested end to end against [Azurite](https://github.com/Azure/Azurite), Microsoft's Azure
> Storage emulator, on every change (see [Testing](#testing)): a real Marina run backs up a database and a
> volume, and the test checks that the uploaded blob decrypts to the original data and that retention
> deletes exactly the expected blobs. Against a real Azure Storage account it has only been tested manually,
> with `test/azure.sh` (last for version 1.0.0). Verify your first backups and a restore before relying on
> it. Feedback and contributions are welcome!

## Features

- 🔒 **GPG Encryption**: Encrypts backup files using AES-256 before upload
- ☁️ **Azure Blob Storage**: Stores encrypted backups in Azure Blob Storage
- 📦 **Automatic Archiving**: Bundles each run's backup data into a single tar archive
- 🗄️ **Flexible Retention**: Supports daily, monthly, and yearly retention policies
- 🔑 **Per-Instance or Per-Target Encryption**: Configurable encryption passwords
- 🏷️ **Blob Tier Management**: Configurable Azure Blob storage tiers (Hot, Cool, Archive)

## Prerequisites

- Docker
- Azure Storage Account with Blob Storage
- Marina instance

## Environment Variables

### Required

| Variable              | Description                                  |
| --------------------- | -------------------------------------------- |
| `ACCOUNT_KEY`         | Azure Storage Account access key                    |
| `ACCOUNT_NAME`        | Azure Storage Account name                          |
| `CONTAINER_NAME`      | Azure Blob Storage container name (must exist)      |
| `BLOB_TIER`           | Azure Blob storage tier (Hot, Cool, Cold, Archive)  |
| `ENCRYPTION_PASSWORD` | Password for GPG encryption                         |

### Optional

| Variable        | Description                                                                                  |
| --------------- | -------------------------------------------------------------------------------------------- |
| `BLOB_ENDPOINT` | Custom blob endpoint, e.g. for sovereign clouds or Azurite (`http://host:10000/account`)     |

### Provided by Marina

Marina sets these itself; don't put them in `env`:

| Variable             | Description                                                                    |
| -------------------- | ------------------------------------------------------------------------------ |
| `MARINA_INSTANCE_ID` | The instance `id` from `config.yml`; used as the prefix of the blob names       |
| `MARINA_TIMESTAMP`   | Timestamp of the current run; only `/backup/$MARINA_TIMESTAMP` is archived      |
| `MARINA_HOSTNAME`    | Name of the Marina node (logged only)                                           |
| `MARINA_TARGETS`     | The run's targets (logged only)                                                 |

### Retention Policy

| Variable       | Default | Description                                         |
| -------------- | ------- | --------------------------------------------------- |
| `KEEP_DAYS`    | 0       | Number of days to keep all backups                  |
| `KEEP_MONTHLY` | 0       | Number of months to keep first backup of each month |
| `KEEP_YEARLY`  | 0       | Number of years to keep first backup of each year   |

If all retention variables are set to `0`, no backups will be deleted. Marina's own `retention` setting has
no effect on custom backends; use these variables instead.

## Usage with Marina

### 1. Get the Docker Image

Marina pulls the image itself. It is published as `polarfoxdev/marina-backend-encrypted-azure` on Docker Hub
and `ghcr.io/polarfoxdev/marina-backend-encrypted-azure`. To build it yourself:

```bash
docker build -t marina-backend-encrypted-azure .
```

### 2. Configure Marina

Add an instance using this backend to your Marina configuration. Marina mounts the instance's staging
directory at `/backup` in the backend container.

Example `config.yml` configuration:

```yaml
instances:
  - id: cool-app
    customImage: polarfoxdev/marina-backend-encrypted-azure:1.0.0
    schedule: "0 3 * * *"
    env:
      ACCOUNT_KEY: ${AZURE_ACCOUNT_KEY}
      ACCOUNT_NAME: ${AZURE_ACCOUNT_NAME}
      CONTAINER_NAME: ${AZURE_CONTAINER_NAME}
      BLOB_TIER: Cool
      ENCRYPTION_PASSWORD: ${ENCRYPTION_PASSWORD}
      KEEP_DAYS: 7
      KEEP_MONTHLY: 6
      KEEP_YEARLY: 3
    targets:
      - db: app-postgres
      - volume: app-uploads
```

Marina 1.0 validates the config strictly: every instance needs a `schedule` and at least one target, and
unknown keys are rejected. The `${...}` references are expanded from Marina's own environment.

For complete Marina setup instructions, see the [Marina documentation](https://github.com/polarfoxDev/marina?tab=readme-ov-file#custom-backup-backends).

## How It Works

1. **Backup Creation**: Marina stages the run's database dumps and volume copies in `/backup/{timestamp}/`
2. **Archiving and Encryption**: That directory is streamed through `tar` into GPG (AES-256, symmetric)
3. **Upload**: The archive is uploaded as `{instance id}-{YYYYMMDDHHMM}.tar.gpg` (UTC) directly into `BLOB_TIER`
4. **Cleanup**: Old backups of this instance are deleted based on the retention policy

## Retention Policy Details

The retention policy works as follows:

- **Keep Days**: All backups from the last `KEEP_DAYS` days are kept
- **Keep Monthly**: The first backup of each of the last `KEEP_MONTHLY` calendar months (including the current one) is kept
- **Keep Yearly**: The first backup of each of the last `KEEP_YEARLY` calendar years (including the current one) is kept
- The newest backup is always kept

**Example**: With `KEEP_DAYS=7`, `KEEP_MONTHLY=6`, `KEEP_YEARLY=3`, run in December 2026:

- All backups from the last 7 days are kept
- The first backup of each month from July to December 2026 is kept
- The first backup of 2024, 2025 and 2026 is kept
- All other backups of this instance are deleted

Retention only considers blobs named `{instance id}-{YYYYMMDDHHMM}.tar.gpg` for the current instance. Other
files in the container, including other instances' backups, are never touched, so several instances can
share one container.

## Security Considerations

- Store encryption passwords securely (use Docker secrets or environment encryption)
- Use Azure Blob Storage with appropriate access controls
- Consider using Azure Storage immutable policies for compliance
- Regularly test backup restoration procedures
- Store decryption passwords in a secure location separate from backups

## Decryption Process

To restore a backup:

1. Download the encrypted archive from Azure Blob Storage (blobs in the Archive tier have to be rehydrated first)
2. Decrypt and extract it: `gpg -d archive.tar.gpg | tar -xvf -` (GPG prompts for the password)
3. The data is in `backup/{timestamp}/db/{container}/` and `backup/{timestamp}/volume/{volume}/`

## Troubleshooting

### "ERROR: ACCOUNT_KEY, ACCOUNT_NAME, CONTAINER_NAME, and BLOB_TIER environment variables must be set"

One or more required Azure configuration variables are missing.

### "ERROR: ENCRYPTION_PASSWORD environment variable must be set"

The `ENCRYPTION_PASSWORD` environment variable is not set.

## Testing

`test/e2e/run.sh` runs the end-to-end test that CI runs on every pull request and before every release.
It needs Docker, `jq` and `curl`, and starts Azurite, a MariaDB container, a test volume and Marina, then
triggers a backup through Marina's API and checks the result:

```bash
./test/e2e/run.sh
```

Set `MARINA_IMAGE` to test against another Marina image (default: `polarfoxdev/marina:1.0.0`), `SKIP_BUILD=1`
to reuse an already built `BACKEND_IMAGE`, and `KEEP=1` to leave everything running afterwards.

### Against real Azure

`test/azure.sh` sets up a throwaway storage account and checks a real Marina run against it. It only needs
Docker: the Azure CLI runs inside the backend image.

```bash
cd test
./azure.sh login      # device-code sign-in, kept in the docker volume "marina-azure-cli"
./azure.sh setup      # resource group "marina-azure-test" + storage account + container, writes .config.secret.yml
docker compose up -d  # Marina, MariaDB and a test volume; backs up every minute
# wait ~2 minutes
./azure.sh verify     # retention, blob tier, download + decrypt + check the restored data
docker compose down -v
./azure.sh teardown   # deletes the resource group
```

`setup` builds the backend as `marina-backend-encrypted-azure:dev`, and Marina uses that local image. Set
`LOCATION` to choose the region (default `germanywestcentral`) and `MARINA_IMAGE` for another Marina image.

## License

See [LICENSE](LICENSE) file for details.

## Contributing

Issues and pull requests are welcome!

## Related Projects

- [Marina](https://github.com/polarfoxDev/marina) - The main backup orchestration system
