// SPDX-License-Identifier: Apache-2.0
//! Discover live mailbox storage and stage only the application state.
use crate::{
    ETC, STATE,
    config::{Config, check_paths},
};
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use std::{
    fs::{self, File, OpenOptions, Permissions},
    io::{BufRead, BufReader},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
};

const HELPER: &str = "helper-scripts/backup_and_restore.sh";

fn has_payload(dir: &Path) -> Result<bool> {
    for item in fs::read_dir(dir)? {
        let item = item?;
        let kind = item.file_type()?;
        if (kind.is_file() && item.metadata()?.len() > 0)
            || (kind.is_dir() && has_payload(&item.path())?)
        {
            return Ok(true);
        }
    }
    Ok(false)
}

pub fn docker(project: &Path, args: &[&str]) -> Result<String> {
    let out = Command::new("docker")
        .current_dir(project)
        .env_remove("COMPOSE_PROJECT_NAME")
        .env_remove("COMPOSE_FILE")
        .args(args)
        .output()?;
    ensure!(
        out.status.success(),
        "docker {} failed in {}",
        args[0],
        project.display()
    );
    Ok(String::from_utf8(out.stdout)?.trim().to_owned())
}

pub fn require_local(project: &Path) -> Result<()> {
    if let Ok(host) = std::env::var("DOCKER_HOST") {
        ensure!(
            host.starts_with("unix:///"),
            "Expected a local Docker socket"
        );
    }
    let host = docker(
        project,
        &["context", "inspect", "-f", "{{.Endpoints.docker.Host}}"],
    )?;
    ensure!(
        host.starts_with("unix:///"),
        "Mailcow needs a local Docker daemon"
    );
    Ok(())
}

fn mailcow_dir(project: &Path) -> Result<PathBuf> {
    for file in [HELPER, "mailcow.conf", ".env", "docker-compose.yml"] {
        ensure!(project.join(file).is_file(), "Missing Mailcow file {file}");
    }
    require_local(project)?;
    let service = |name: &str| -> Result<String> {
        let id = docker(project, &["compose", "ps", "-q", name])?;
        ensure!(id.lines().count() == 1, "Expected one running {name}");
        Ok(id)
    };
    // Mailcow's helper addresses Redis by name across the whole daemon.
    let redis = service("redis-mailcow")?;
    ensure!(
        docker(project, &["ps", "--no-trunc", "-qf", "name=redis-mailcow"])?
            == docker(project, &["inspect", "-f", "{{.Id}}", &redis])?,
        "Missing or ambiguous Mailcow Redis container"
    );
    service("mysql-mailcow")?;
    let id = service("dovecot-mailcow")?;
    let mounts: Vec<Value> = serde_json::from_str(&docker(
        project,
        &["inspect", "-f", "{{json .Mounts}}", &id],
    )?)?;
    let mount = mounts
        .iter()
        .find(|m| m["Destination"] == "/var/vmail")
        .context("Missing Dovecot /var/vmail mount")?;
    ensure!(
        mount["Type"] == "bind" || (mount["Type"] == "volume" && mount["Driver"] == "local"),
        "Expected a local mailbox volume or bind mount"
    );
    let path = Path::new(
        mount["Source"]
            .as_str()
            .context("Missing mail mount source")?,
    );
    ensure!(
        path.is_absolute() && path.canonicalize()? == path,
        "Invalid mail mount source"
    );
    for protected in [
        project,
        Path::new(STATE),
        Path::new(ETC),
        Path::new("/proc"),
        Path::new("/dev"),
        Path::new("/sys"),
    ] {
        ensure!(
            !path.starts_with(protected) && !protected.starts_with(path),
            "Unsafe mail mount source"
        );
    }
    Ok(path.to_owned())
}

pub fn check(c: &Config) -> Result<PathBuf> {
    check_paths(c)?;
    let project = Path::new(&c.project);
    let mail = if c.mode == "docker" {
        mailcow_dir(project)?
    } else {
        ensure!(has_payload(project)?, "Empty configuration directory");
        ensure!(has_payload(Path::new(&c.keys_dir))?, "Empty key directory");
        if !c.exporter.is_empty() {
            let path = Path::new(&c.exporter);
            ensure!(
                path.is_absolute()
                    && path.is_file()
                    && path.metadata()?.permissions().mode() & 0o111 != 0,
                "Expected an absolute path to an executable exporter"
            );
        }
        PathBuf::from(&c.mail_dir)
    };
    ensure!(
        fs::read_dir(&mail)?.next().transpose()?.is_some(),
        "Mail directory unavailable or empty"
    );
    Ok(mail)
}

pub fn prepare(c: &Config, exports: &Path) -> Result<()> {
    fs::DirBuilder::new().mode(0o700).create(exports)?;
    let project = Path::new(&c.project);
    let docker = c.mode == "docker";
    let mut cmd = if docker {
        // Required by Mailcow. The private parent remains inaccessible to other users.
        fs::set_permissions(exports, Permissions::from_mode(0o755))?;
        let mut cmd = Command::new(project.join(HELPER));
        cmd.current_dir(project)
            .env("MAILCOW_BACKUP_LOCATION", exports)
            .env("THREADS", "1")
            .args(["backup", "crypt", "redis", "rspamd", "postfix", "mysql"]);
        cmd
    } else if !c.exporter.is_empty() {
        let mut cmd = Command::new(&c.exporter);
        cmd.arg(exports);
        cmd
    } else {
        fs::write(
            exports.join("manifest.txt"),
            "Native files only. No state exporter configured.\n",
        )?;
        return Ok(());
    };
    let log = Path::new(STATE).join(if docker {
        "mailcow.log"
    } else {
        "exporter.log"
    });
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&log)?;
    let status = cmd
        .stdin(Stdio::null())
        .stdout(file.try_clone()?)
        .stderr(file)
        .status()?;
    ensure!(
        status.success(),
        "State export failed. See {}",
        log.display()
    );
    if docker {
        // The upstream script does not propagate redis-cli SAVE failures.
        ensure!(
            BufReader::new(File::open(log)?)
                .split(b'\n')
                .any(|line| line.is_ok_and(|s| s == b"OK")),
            "Redis SAVE was not acknowledged"
        );
        validate_exports(project, exports)?;
    } else {
        ensure!(has_payload(exports)?, "State exporter produced no data");
    }
    Ok(())
}

fn regular(path: &Path) -> Result<()> {
    ensure!(
        path.symlink_metadata()?.is_file(),
        "Expected regular file {}",
        path.display()
    );
    Ok(())
}

fn validate_archive(file: &Path, root: &str, required: &[&str]) -> Result<()> {
    regular(file)?;
    let mut archive = tar::Archive::new(zstd::Decoder::new(File::open(file)?)?);
    // Read through the compressed footer, including any data after tar end markers.
    archive.set_ignore_zeros(true);
    let mut missing = required.to_vec();
    let mut seen = false;
    let safe = |path: &Path| !path.components().any(|part| part == Component::ParentDir);
    for item in archive.entries()? {
        let item = item?;
        let path = item.path()?;
        let path = path.strip_prefix("/").unwrap_or(&path);
        ensure!(
            safe(path) && path.starts_with(root),
            "Unexpected archive path"
        );
        let kind = item.header().entry_type();
        if kind.is_symlink() || kind.is_hard_link() {
            let link = item.link_name()?.context("Missing link target")?;
            let valid = if kind.is_symlink() {
                link.is_relative()
            } else {
                link.strip_prefix("/").unwrap_or(&link).starts_with(root)
            };
            ensure!(safe(&link) && valid, "Unsafe archive link");
        }
        if kind.is_file() && item.size() > 0 {
            missing.retain(|name| path != Path::new(name));
        }
        seen = true;
    }
    ensure!(
        seen && missing.is_empty(),
        "Empty archive or missing files {missing:?}"
    );
    Ok(())
}

pub fn validate_exports(project: &Path, exports: &Path) -> Result<PathBuf> {
    for path in [project, exports] {
        ensure!(
            path.symlink_metadata()?.is_dir(),
            "Expected real project and export directories"
        );
    }
    let mut entries = fs::read_dir(exports)?;
    let entry = entries.next().context("Missing Mailcow export")??;
    ensure!(
        entries.next().is_none()
            && entry.file_type()?.is_dir()
            && entry
                .file_name()
                .as_encoded_bytes()
                .starts_with(b"mailcow-"),
        "Unexpected export layout"
    );
    let dir = entry.path();
    ensure!(
        fs::read_dir(&dir)?.count() == 7,
        "Unexpected files in Mailcow export"
    );
    let arch = String::from_utf8(Command::new("uname").arg("-m").output()?.stdout)?;
    regular(&dir.join(format!(".{}", arch.trim())))
        .context("Missing or incompatible architecture marker")?;
    let config = project.join("mailcow.conf");
    let copy = dir.join("mailcow.conf");
    regular(&config)?;
    regular(&copy)?;
    ensure!(
        config.metadata()?.len() > 0 && fs::read(config)? == fs::read(copy)?,
        "Mailcow configuration mismatch"
    );
    for (name, root, required) in [
        (
            "crypt",
            "crypt",
            &["crypt/ecprivkey.pem", "crypt/ecpubkey.pem"][..],
        ),
        ("redis", "redis", &["redis/dump.rdb"][..]),
        (
            "mariadb",
            "backup_mariadb",
            &["backup_mariadb/xtrabackup_checkpoints"][..],
        ),
        ("rspamd", "rspamd", &[][..]),
        ("postfix", "postfix", &[][..]),
    ] {
        validate_archive(&dir.join(format!("backup_{name}.tar.zst")), root, required)
            .with_context(|| format!("Invalid Mailcow {name} archive"))?;
    }
    Ok(dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn native_files_only_needs_real_data_and_fresh_staging() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = |name: &str| -> Result<String> {
            let path = tmp.path().join(name);
            fs::create_dir(&path)?;
            Ok(path.to_string_lossy().into_owned())
        };
        let config = Config {
            mode: "native".into(),
            project: dir("config")?,
            mail_dir: dir("mail")?,
            keys_dir: dir("keys")?,
            ..Default::default()
        };
        fs::write(tmp.path().join("config/settings"), "example")?;
        fs::write(tmp.path().join("mail/message"), "example")?;
        symlink("../config/settings", tmp.path().join("keys/link"))?;
        assert!(check(&config).is_err());
        fs::write(tmp.path().join("keys/key"), "example")?;
        assert_eq!(check(&config)?, tmp.path().join("mail"));
        let exports = tmp.path().join("exports");
        prepare(&config, &exports)?;
        assert!(exports.join("manifest.txt").is_file());
        assert!(prepare(&config, &exports).is_err());
        Ok(())
    }

    #[test]
    fn archives_require_expected_root_files_and_intact_zstd_stream() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let file = tmp.path().join("backup_redis.tar.zst");
        fs::write(tmp.path().join("dump.rdb"), "example")?;
        let mut tar = tar::Builder::new(zstd::Encoder::new(File::create(&file)?, 1)?);
        tar.append_path_with_name(tmp.path().join("dump.rdb"), "redis/dump.rdb")?;
        tar.into_inner()?.finish()?;
        validate_archive(&file, "redis", &["redis/dump.rdb"])?;
        assert!(validate_archive(&file, "redis", &["redis/missing"]).is_err());
        assert!(validate_archive(&file, "crypt", &[]).is_err());
        let link = tmp.path().join("alias");
        symlink(&file, &link)?;
        assert!(validate_archive(&link, "redis", &[]).is_err());
        OpenOptions::new()
            .write(true)
            .open(&file)?
            .set_len(file.metadata()?.len() - 1)?;
        assert!(validate_archive(&file, "redis", &[]).is_err());
        Ok(())
    }
}
