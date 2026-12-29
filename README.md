# OctoMailKeep

Back up mail to S3-compatible storage with [Rustic](https://rustic.cli.rs/). Restore individual installations to a new directory or prepare a replacement Mailcow server. The default schedule is daily at 02:00 with seven days of history.

OctoMailKeep is a Bash 5 CLI. Rustic, written in Rust, handles encryption, deduplication, transfer and retention. The CLI uses Mailcow's own export helper and the system cron daemon. No resident service is required.

## Install

Linux prerequisites include Bash 5, jq, OpenSSL, util-linux, GNU coreutils, tar, zstd, findutils, diffutils, awk, grep, sed, gzip and cron or cronie. Use systemd-creds with host-key encryption by default. Installation alone never creates a repository, starts a backup or installs a schedule.

- **Docker** requires a local Docker daemon, Compose v2 or later and a running standard [Mailcow](https://docs.mailcow.email/) stack. OctoMailKeep pulls the official `ghcr.io/rustic-rs/rustic:v0.12.1` image when missing. Use a local Docker context. Remote daemons cannot bind local paths.
- **Native** uses [Rustic CLI](https://github.com/rustic-rs/rustic/releases) 0.12.1 or newer installed in the system path. It supports conventional mail storage without Docker. A database or other live service needs an appropriate exporter.

From a source checkout or unpacked source archive, choose one method. A local build needs GNU Make. CI also provides installable package artifacts.

| Platform | Build | Install |
|---|---|---|
| Debian / Ubuntu | `make deb` | `sudo apt install ./dist/octomailkeep_0.1.0-1_all.deb` |
| Arch Linux | `make arch` as a regular user with base-devel and package dependencies | `sudo pacman -U dist/octomailkeep-0.1.0-1-any.pkg.tar.zst` |
| Other Linux | No build step | `sudo make install` |

## First backup

Create a private bucket and issue a service account authorized for the dedicated prefix. It needs bucket listing and location access, object read, write and delete, and multipart upload operations. Use HTTPS and the S3 API endpoint, not a console URL. Choose the right signing region. Path-style requests work with RustFS. Select virtual hosting for providers that require it.

```sh
sudo octomailkeep setup
sudo octomailkeep init
sudo octomailkeep backup
sudo octomailkeep snapshots
sudo octomailkeep enable
```

The first manual backup is a smoke test. Skip it if the first run should wait for cron. Verify that cron or crond is active. The wizard accepts a permanent instance name and writes under `/octomailkeep/INSTANCE/` in the bucket. Use a separate name for each independent server. Never share a repository with another tool or apply a bucket rule to expire current objects by age.

### Keep a recovery copy

Run the wizard at a private terminal with session recording disabled. The generated passphrase consists of 32 random bytes displayed as 64 hexadecimal characters. Save it in an independent password manager. Paste it back and type `SAVED` before setup will store credentials. Record the endpoint, bucket, region, addressing style, instance name and mode. Keep independent access to your S3 account so you can issue replacement keys.

The S3 credentials grant storage access. The separate Rustic passphrase unlocks encrypted snapshots. **Losing the passphrase and the machine credential can make every backup unrecoverable.** The host-encrypted file alone is not a disaster recovery key. The CLI does not send a plaintext key to S3.

The private credential bundle uses [systemd-creds](https://www.freedesktop.org/software/systemd/man/latest/systemd-creds.html) with the local host key. Root on a running server can still decrypt it. A mode-0600 Rustic profile is rendered on tmpfs for each command and removed on exit. The configuration template in `config/rustic.toml` contains no secrets. For hosts without working systemd-creds, `setup --file-secrets`, `recover --file-secrets` and `rotate-keys --file-secrets` explicitly select a weaker, unencrypted root-only store. Use disk encryption and keep the credential directory outside all sources.

## Backup contents

**Docker mode** reads the checkout, including ignored configuration, TLS assets and the Compose environment, and the live named volume mounted at `/var/vmail`. Rustic receives read-only mounts, never the Docker socket. The Mailcow helper exports crypt keys, Redis, Rspamd, the Postfix queue and a prepared MariaDB backup. The script checks archives, architecture, Redis persistence and the copied configuration. Compatibility targets the Mailcow 2026-12b archive layout. Unexpected formats stop the job.

The stable snapshot root is `/source` with `project/`, `mail/` and `exports/`. No local archive of the mail volume is made. Allow disk space for component exports, temporary database preparation and failure diagnostics. Keep historical backup directories outside the checkout. Review external mounts and symlinks separately. The standard layout assumes a single Mailcow instance on the local daemon.

**Native mode** takes three absolute directories for mail, configuration and keys. An optional trusted executable receives a fresh private output directory as argument 1. It must perform application-consistent exports there, write nonempty regular files and exit zero. Install this executable outside writable mail directories. For example, the following exporter handles a dedicated MariaDB server with root socket authentication and transactional tables.

```bash
#!/usr/bin/env bash
set -euo pipefail
umask 077
mariadb-dump --single-transaction --all-databases --routines --events --triggers |
    zstd -q -o "$1/databases.sql.zst"
```

Adapt the database scope to the host and include any other required application state. Choosing `FILES` explicitly omits database exports. Native snapshots contain original paths plus `/var/lib/octomailkeep/work/exports/`. A scan of a live mail store is not atomic. Use a filesystem snapshot as the native source where a point-in-time view is required. Only trusted administrators should control the export program, Mailcow checkout and its configuration because the helper runs as root.

## Routine operation

```sh
sudo octomailkeep status
sudo octomailkeep schedule 02:30
sudo octomailkeep retention 7d
sudo octomailkeep plan
sudo octomailkeep check
sudo octomailkeep verify
sudo octomailkeep rotate-keys
sudo octomailkeep disable
```

Use a positive integer plus `h`, `d`, `mo` or `y`. For example, use `7d` for one week, `1mo` for a month or `1y` for a year. Preview shorter retention with `plan` before the next run. A successful backup checks its new snapshot and source listings before running `forget` and `prune`. A failed or partial backup stops before retention. A subsequent run keeps the previous failed export isolated until success. The lock prevents overlapping tasks.

[Retention](https://rustic.cli.rs/docs/commands/forget/remove_by_policy.html) is relative to the newest snapshot in each group of host, label and paths. Changing sources may leave an old group with retained snapshots. Review old groups when migrating. Mail still in Trash or Mailcow's recovery area is still part of the live data. Snapshot expiry cannot guarantee physical erasure within seven days. Rustic prunes in stages, and S3 versioning, replication or Object Lock may retain old versions longer.

Cron writes a private last-run log in `/var/lib/octomailkeep/last.log` and reports failures to syslog and cron stderr. Monitor root mail or the last-success timestamp. Sunday jobs also run a metadata check. `verify` reads referenced data and can incur S3 transfer charges. Periodically test a restore on an isolated machine.

## Recover after losing a server

Install the same version on a clean host. Use the original mode, instance, bucket, endpoint and saved passphrase. Replacement S3 keys may be used. Enter the existing retention period for future jobs. The schedule stays disabled and defaults to 02:00 until changed. Keep the replacement isolated from incoming and outgoing mail until you have verified its state.

```sh
sudo octomailkeep recover
sudo octomailkeep snapshots
sudo octomailkeep check
```

**Never initialize a replacement repository.** Choose a complete snapshot. Use a specific ID instead of `latest` for an earlier recovery point. Choose one of the following paths.

- **Inspect or retrieve files** with `sudo octomailkeep restore latest /srv/mail-review`. The destination must be new and its parent must exist. This restores a full copy for inspection and leaves running services alone.
- **Rebuild a Docker installation** with `sudo octomailkeep redeploy latest /srv/mail-recovery`. Use a fresh Docker host of the same architecture. The command stages the checkout and exports, checks the Compose layout, and restores five component archives plus mail directly to six fresh named volumes. Existing projects, nonstandard volumes and volume collisions stop the operation. No container serving mail starts automatically. On failure, keep the partial volumes offline and inspect them before retrying on a clean host.
- **Rebuild a native installation** with `sudo octomailkeep redeploy latest /srv/mail-recovery`. This stages the original paths. Reinstall the native services, match the original numeric owners, restore keys, mail and configuration with services stopped, then import the exported state using the matching native tools.

On a successful Docker redeployment, review `project/mailcow.conf`, host bindings, images, DNS, hooks and the restored mail queue before starting. Run the Compose command printed by the CLI from the restored project directory. Verify access, decryption, mailbox counts and delivery before routing production traffic. Retain the old recovery material until this works. Run `sudo octomailkeep sources` to select the recovered installation and `sudo octomailkeep enable` to resume backups.

## Development and removal

Run `make lint test` with ShellCheck installed. Tests use isolated sample files and simulated service boundaries. Read `man octomailkeep` for command details. Run `sudo octomailkeep disable` before removing the package or running `sudo make uninstall`. Configuration, credentials, state and remote data are preserved.

Licensed under Apache-2.0.
