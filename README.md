# OctoMailKeep

Back up Mailcow to RustFS, AWS S3 or another S3-compatible bucket. OctoMailKeep is one Linux executable built with [Rustic's Rust libraries](https://github.com/rustic-rs/rustic_core). It encrypts and deduplicates data locally and uploads it directly. The default schedule is daily at 02:00 with seven days of history.

**The backup command leaves Mailcow running.** It discovers where the existing Dovecot container stores mail on the host and reads that directory in place. Mailcow's own helper exports application state. There is no separate Rustic installation, Rustic image, local mailbox archive or OctoMailKeep daemon.

## Install

Choose one installation method. Prebuilt packages target x86-64 Linux.

### Debian 13 and Ubuntu 24.04 or 26.04

Use the signed OctoLeo APT repository. The [setup script](https://github.com/octoleo/octomailkeep/blob/main/scripts/configure-apt.sh) checks the signing key and scopes new subscriptions to amd64. Review the downloaded script before running it as root.

```sh
sudo apt update
sudo apt install ca-certificates curl gnupg
curl -fSL https://github.com/octoleo/octomailkeep/releases/latest/download/configure-apt.sh -o configure-apt.sh
sudo bash configure-apt.sh
sudo apt update
sudo apt install octomailkeep
```

### Cargo and direct downloads

With Rust 1.95 or newer, a C toolchain and CMake, install from [crates.io](https://crates.io/crates/octomailkeep). Copy the executable to a system path for root and cron.

```sh
cargo install --locked octomailkeep
sudo install -m 0755 "${CARGO_HOME:-$HOME/.cargo}/bin/octomailkeep" /usr/local/bin/octomailkeep
```

Alternatively, download a package and `SHA256SUMS` from [GitHub Releases](https://github.com/octoleo/octomailkeep/releases). In a clean download directory run `sha256sum --check --ignore-missing SHA256SUMS` and confirm that your file reports `OK`.

| Linux host | Command for 0.2.0 |
|---|---|
| Debian or Ubuntu | `sudo apt install ./octomailkeep_0.2.0-1_amd64.deb` |
| Arch Linux | `sudo pacman -U ./octomailkeep-0.2.0-1-x86_64.pkg.tar.zst` |
| Arch Linux with the signed OctoLeo repository enabled | `sudo pacman -Syu octoleo/octomailkeep` |
| Compatible x86-64 glibc system | `sudo install -m 0755 octomailkeep-linux-x86_64 /usr/local/bin/octomailkeep` |

Packages include `man octomailkeep`. The standalone binary includes `octomailkeep --help`. Use `systemd-creds` for local credential protection and install cron or cronie if you want scheduled runs. Installation does not enable backups.

- **Mailcow** uses the Docker CLI and Compose already on the Mailcow host. Run there as root with a local Docker context, access to the mail mount, and the [Mailcow backup helper](https://docs.mailcow.email/backup_restore/b_n_r-backup/) and its prerequisites. Recovery of component archives uses GNU tar and zstd. The tested helper layout is 2026-12b.
- **Native** takes directories for configuration, mail and keys. Docker is unnecessary. Use an exporter for databases and other live state, as described below.

## First backup

Use a private bucket. Create S3 credentials with list, read, write, multipart upload and delete permissions scoped to a dedicated repository. Use the S3 API endpoint, signing region and addressing style required by the provider. RustFS uses path-style by default in the wizard. Use HTTPS outside isolated test networks.

```sh
sudo octomailkeep setup
sudo octomailkeep init
sudo octomailkeep backup
sudo octomailkeep snapshots
sudo octomailkeep enable
```

Choose `docker` and enter the Mailcow checkout, or `native` and supply the host directories. The repository lives under `/octomailkeep/INSTANCE/` in the bucket. Give each installation a unique name. Run `init` once on a new repository. To wait for the scheduled run, skip the manual `backup` and `snapshots` commands. Check that cron or crond is running.

### Save the recovery key

Use a private terminal without session recording. The wizard generates 32 random bytes and displays a 64-character hexadecimal passphrase. Save it in a separate password manager with the instance name, endpoint, region, addressing style, bucket, mode, retention and schedule. Paste back the saved passphrase and type `SAVED`. Keep independent access to your S3 account so you can issue replacement access keys.

The S3 account controls access to storage. The Rustic passphrase unlocks the encrypted data. **Losing the server and the recovery passphrase can make every snapshot unrecoverable.**

OctoMailKeep stores settings in `/etc/octomailkeep/settings.json` and protects credentials with `systemd-creds` using the local host key. Root on that host can decrypt the credentials. The embedded engine receives them in memory. A host-bound credential file alone cannot recover a lost server. On systems without `systemd-creds`, the explicit `--file-secrets` option on `setup`, `recover` or `rotate-keys` selects weaker plaintext storage with mode 0600. Keep the credential directory outside every source.

## Recover on a replacement server

Install OctoMailKeep. Keep the replacement isolated from incoming and outgoing mail while verifying recovery.

```sh
sudo octomailkeep recover
sudo octomailkeep snapshots
sudo octomailkeep check
```

Enter the original repository details, retention window, valid S3 credentials and saved passphrase. **Do not run `init` during recovery.** Choose a complete snapshot. Use its ID in place of `latest` to select an earlier point.

- To inspect files, run `sudo octomailkeep restore latest /srv/mail-review`. Use a new absolute directory with an existing parent. Mailcow files are grouped into `project/`, `mail/` and `exports/`.
- On a clean Docker host of the same architecture, run `sudo octomailkeep redeploy latest /srv/mail-recovery`. This restores the checkout and component exports, checks the Compose layout and populates six new local volumes. Mail goes directly to the new vmail volume. Existing project resources and custom volume layouts stop redeployment. For custom mounts, use `restore` and review the destinations manually.
- On a native host, `redeploy` stages files under the chosen directory. Reinstall the mail services, match the original numeric owners, restore files while services are stopped and import exported state with the corresponding application tools.

A Docker redeployment leaves services stopped. Review the restored configuration, bindings, queue, hooks, images and DNS. After a successful restore, start Mailcow yourself from the recovered checkout.

```sh
cd /srv/mail-recovery/project
sudo docker compose up -d
```

If recovery failed, leave partial volumes offline. Verify mailbox login, message contents and delivery before routing traffic. Run `sudo octomailkeep sources`, adjust the schedule and enable backups again.

## What is included

Mailcow mode backs up the checkout including ignored configuration and TLS assets, the host source of `/var/vmail`, and Mailcow exports of crypt keys, Redis, Rspamd, Postfix and prepared MariaDB data. The mail mount may be a local named volume or a separate local bind directory. The helper needs a standard layout for the other five components. Keep old backups outside the checkout and review any external files referenced by symlinks. Allow temporary space for the state exports and database preparation. A live mail scan can span changes during a run.

Native mode includes configuration, mail and keys, plus output from an optional trusted executable. It receives one argument, a fresh private directory. Write application-consistent files there and exit successfully. For a dedicated transactional MariaDB server with root socket authentication, an example exporter is

```bash
#!/usr/bin/env bash
set -euo pipefail
umask 077
mariadb-dump --single-transaction --all-databases --routines --events --triggers |
    zstd -q -o "$1/databases.sql.zst"
```

Choosing `FILES` explicitly skips database exports. Native snapshots preserve the original directory paths and include `/var/lib/octomailkeep/work/exports/`. Only trusted administrators should control a Mailcow checkout or exporter executed as root.

## Daily operation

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

Use a positive integer followed by `h`, `d`, `mo` or `y`. Examples include `7d`, `1mo` and `1y`. Use `plan` to review the next retention decision. A backup verifies the new snapshot and its source listings before forgetting expired snapshots and pruning. A partial or failed backup skips retention. Successful Sunday runs also check repository metadata. `verify` reads the repository data and may incur transfer charges.

The [retention window](https://rustic.cli.rs/docs/commands/forget/remove_by_policy.html) is relative to the newest snapshot. Mailcow history follows the instance across host path changes. Native history is grouped by path set as well. Messages still in Trash or a recovery area can remain in new snapshots. Pruning, S3 versioning, replication and Object Lock can delay physical deletion. Do not apply an age-based deletion rule to current repository objects.

Monitor root mail and `/var/lib/octomailkeep/last-success`. Scheduled jobs write `last.log` there. Run periodic isolated restores. Disable the schedule before removing the package. Removal preserves settings, credentials and remote data.

## Build and test

Build from source with Rust 1.95 or newer, a C toolchain, CMake and GNU Make.

```sh
make build
sudo make install BINARY=target/release/octomailkeep
```

Use `make deb` or `make arch` for local packages. Arch builds run as a regular user with base-devel. `make test` runs Rust tests. `make lint` uses rustfmt, Clippy and ShellCheck.

The [recovery job](https://github.com/octoleo/octomailkeep/actions/workflows/ci.yml) runs on a disposable GitHub-hosted runner. It launches real Mailcow and RustFS, creates a mailbox through the API and appends three messages over IMAPS. It backs up and verifies the repository, removes the original stack, volumes, checkout and local OctoMailKeep state, then restores through the recovery wizard. It starts the restored Mailcow stack and compares all three messages byte for byte using the original mailbox login. The job exercises local storage and IMAP retrieval. It does not send mail externally.

## Publishing

A version change in `Cargo.toml` merged to `main` triggers a release after the tests pass. Commit the updated `Cargo.lock` with the version change. CI uploads the tested Linux binary, packages, source, APT setup script and SHA-256 checksums to GitHub Releases. Separate jobs publish to crates.io and the OctoLeo Debian and Arch repositories.

Set the `CARGO_REGISTRY_TOKEN` secret for `crates-io` and the `VDM_PACKAGES_USER` variable and `VDM_PACKAGES_TOKEN` secret for `vdm-packages`. The first crate publication requires permission to create a crate. To resume an interrupted release, rerun failed jobs on the original commit. For a fresh run on that same commit, dispatch CI on `main` with `publish` selected. Existing version tags must match the commit.

Licensed under Apache-2.0.
