# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.0] - 2026-12-13

First stable release, for Marina 1.x.

### Added

- End-to-end test (`test/e2e/run.sh`) against Azurite, the Azure Storage emulator: a real Marina run backs
  up a MariaDB database and a volume, and the test checks that the blob decrypts to the original data, its
  tier, and that retention deletes exactly the expected blobs. CI runs it on every pull request, and a
  release is only built if it passes
- `test/azure.sh` for testing against a real Azure Storage account: creates a throwaway storage account,
  verifies a real Marina run (retention, tier, decrypt and restore) and deletes everything again. Version
  1.0.0 passed it
- Optional `BLOB_ENDPOINT` variable for custom blob endpoints (sovereign clouds, Azurite)
- The backend logs the `MARINA_HOSTNAME`, `MARINA_TIMESTAMP` and `MARINA_TARGETS` it gets from Marina

### Changed

- Compatibility with Marina 1.0.x. The README's config example now passes Marina 1.0's strict config
  validation (it was missing `targets`) and no longer sets `MARINA_INSTANCE_ID`, which Marina provides
- Only the current run's staging directory (`/backup/$MARINA_TIMESTAMP`) is archived, so leftovers from an
  interrupted earlier run are no longer included. The archive is streamed from `tar` into GPG instead of
  being written to disk unencrypted first
- The blob is uploaded directly into `BLOB_TIER` instead of being re-tiered after the upload
- The storage account key and the encryption password are no longer passed on the command line, where they
  were visible in the process list
- Retention rewritten: it is based on the timestamp in the blob name, counts months and years as calendar
  months/years including the current one, and always keeps the newest backup
- Updated the base image from Alpine 3.22 to 3.25 and pinned the Azure CLI to 2.94.1. It is now installed
  from prebuilt wheels in a separate build stage, which shrinks the image from 1.86 GB to about 1 GB
- Updated the GitHub Actions to their latest major versions

### Fixed

- `KEEP_DAYS` greater than 0 made every backup fail: busybox `date` doesn't understand `-N days`
- `KEEP_MONTHLY`/`KEEP_YEARLY` retention failed because `jq` was not installed
- Retention deleted blobs in the container that didn't belong to the instance, including other instances'
  backups and unrelated files
- With `KEEP_MONTHLY=0` and `KEEP_YEARLY` set, backups within `KEEP_DAYS` could be deleted

## [0.2.2] - 2025-11-19

### Fixed

- Fixed backup script run error

## [0.2.1] - 2025-11-19

### Fixed

- Fixed issue with retention policy when all KEEP_* variables are set to 0

## [0.2.0] - 2025-11-19

### Changed

- Updated backup script to use temporary files for archive and encryption
- Compatibility with Marina 0.7.x

## [0.1.1] - 2025-11-16

### Fixed

- Corrected build pipeline configuration

## [0.1.0] - 2025-11-16

### Added

- Initial release of Marina Encrypted Azure Blob Storage Backend

[Unreleased]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/compare/v0.2.2...v1.0.0
[0.2.2]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/polarfoxDev/marina-backend-encrypted-azure/releases/tag/v0.1.0
