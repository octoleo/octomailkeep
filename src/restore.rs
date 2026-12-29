//! Restore into new paths only. Never start or stop the mail services.
use crate::{ETC, STATE, config::Config, engine::Engine, sources};
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use std::{
    fs,
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
    process::Command,
};

fn new_directory(c: &Config, dest: &Path) -> Result<()> {
    let parent = dest.parent().context("Provide a new absolute directory")?;
    ensure!(
        dest.is_absolute()
            && parent.canonicalize()?.as_os_str() == parent.as_os_str()
            && dest.file_name().is_some()
            && !dest.try_exists()?,
        "Use a new absolute directory with an existing, nonsymlink parent"
    );
    for protected in [
        ETC,
        STATE,
        "/var/lib/docker",
        "/run",
        "/proc",
        "/dev",
        "/sys",
        &c.project,
        &c.mail_dir,
        &c.keys_dir,
    ] {
        ensure!(
            protected.is_empty() || !dest.starts_with(protected),
            "Protected restore path"
        );
    }
    fs::DirBuilder::new().mode(0o700).create(dest)?;
    Ok(())
}

fn docker(project: &Path, args: &[&str]) -> Result<String> {
    let output = Command::new("docker")
        .current_dir(project)
        .env_remove("COMPOSE_PROJECT_NAME")
        .env_remove("COMPOSE_FILE")
        .args(args)
        .output()?;
    ensure!(
        output.status.success(),
        "docker {} failed during recovery",
        args[0]
    );
    Ok(String::from_utf8(output.stdout)?.trim().to_owned())
}

const VOLUMES: [(&str, &str, &str); 6] = [
    ("crypt", "dovecot", "/mail_crypt"),
    ("redis", "redis", "/data"),
    ("rspamd", "rspamd", "/var/lib/rspamd"),
    ("postfix", "postfix", "/var/spool/postfix"),
    ("mysql", "mysql", "/var/lib/mysql"),
    ("vmail", "dovecot", "/var/vmail"),
];

fn compose_name(model: &Value) -> Result<&str> {
    let name = model["name"]
        .as_str()
        .context("Missing Compose project name")?;
    ensure!(
        !name.is_empty()
            && name
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"_-".contains(&b)),
        "Invalid Compose project name"
    );
    for (part, service, target) in VOLUMES {
        let key = format!("{part}-vol-1");
        let volume = &model["volumes"][&key];
        let mounts = model["services"][format!("{service}-mailcow")]["volumes"]
            .as_array()
            .context("Missing Mailcow service volumes")?;
        ensure!(
            volume["name"] == format!("{name}_{key}")
                && volume["external"] != true
                && volume["driver"].as_str().unwrap_or("local") == "local"
                && volume["driver_opts"]
                    .as_object()
                    .is_none_or(|opts| opts.is_empty())
                && mounts.iter().any(|m| m["type"] == "volume"
                    && m["source"] == key
                    && m["target"]
                        .as_str()
                        .is_some_and(|t| t.trim_end_matches('/') == target)),
            "Redeploy requires standard local Mailcow volumes. Use restore to stage custom mounts"
        );
    }
    Ok(name)
}

fn empty_project(project: &Path) -> Result<String> {
    let config = project.join("mailcow.conf");
    ensure!(
        fs::symlink_metadata(&config)?.is_file()
            && project.join(".env").canonicalize()? == config
            && project
                .join("docker-compose.yml")
                .symlink_metadata()?
                .is_file(),
        "Unexpected Mailcow checkout"
    );
    ensure!(
        docker(
            project,
            &["context", "inspect", "-f", "{{.Endpoints.docker.Host}}"]
        )?
        .starts_with("unix:///"),
        "Recovery needs a local Docker daemon"
    );
    let model: Value = serde_json::from_str(&docker(
        project,
        &["compose", "config", "--format", "json"],
    )?)?;
    let name = compose_name(&model)?;
    let label = format!("label=com.docker.compose.project={name}");
    ensure!(
        docker(project, &["ps", "-aq", "--filter", &label])?.is_empty()
            && docker(project, &["volume", "ls", "-q", "--filter", &label])?.is_empty()
            && docker(
                project,
                &["volume", "ls", "-q", "--filter", &format!("name=^{name}_")]
            )?
            .is_empty(),
        "Existing Mailcow containers or volumes. Redeploy on a fresh server"
    );
    Ok(name.to_owned())
}

fn new_volume(project: &Path, stack: &str, part: &str) -> Result<PathBuf> {
    let volume = format!("{part}-vol-1");
    let name = format!("{stack}_{volume}");
    // Docker silently returns a pre-existing volume on create. Prove ownership before writing.
    let marker = fs::read_to_string("/proc/sys/kernel/random/uuid")?;
    let key = "org.octoleo.octomailkeep.restore";
    docker(
        project,
        &[
            "volume",
            "create",
            "--label",
            &format!("com.docker.compose.project={stack}"),
            "--label",
            &format!("com.docker.compose.volume={volume}"),
            "--label",
            &format!("{key}={}", marker.trim()),
            &name,
        ],
    )?;
    let inspect: Value = serde_json::from_str(&docker(project, &["volume", "inspect", &name])?)?;
    let volume = &inspect[0];
    let path = PathBuf::from(
        volume["Mountpoint"]
            .as_str()
            .context("Missing local volume path")?,
    );
    ensure!(
        volume["Labels"][key] == marker.trim()
            && volume["Driver"] == "local"
            && path.is_absolute()
            && path.canonicalize()? == path
            && fs::read_dir(&path)?.next().is_none(),
        "Refusing to write to an unverified or nonempty volume {name}"
    );
    Ok(path)
}

fn unpack(archive: &Path, destination: &Path) -> Result<()> {
    // Each validated Mailcow archive includes the volume root. Preserve its owner,
    // mode and hard links when mapping that root to the new volume.
    let status = Command::new("tar")
        .args([
            "--numeric-owner",
            "--same-owner",
            "--same-permissions",
            "--zstd",
            "--transform=flags=rh;s,^/*[^/]*,.,",
            "--extract",
            "--file",
        ])
        .arg(archive)
        .arg("--directory")
        .arg(destination)
        .status()?;
    ensure!(
        status.success(),
        "Incomplete volume restore. Leave services stopped"
    );
    Ok(())
}

pub fn run(
    c: &Config,
    engine: &Engine<'_>,
    requested: &str,
    dest: &Path,
    redeploy: bool,
) -> Result<()> {
    let (id, paths) = engine.resolve(requested)?;
    new_directory(c, dest)?;
    if c.mode == "native" {
        engine.restore(&id, None, dest)?;
        println!(
            "Restored {id} to {}. Review the files and import exported state before starting native services.",
            dest.display()
        );
        return Ok(());
    }
    let [project_src, mail_src, exports_src] = if paths == [Path::new("/source")] {
        // Backward compatibility with 0.1.0 snapshots.
        ["/source/project", "/source/mail", "/source/exports"].map(PathBuf::from)
    } else {
        paths
            .try_into()
            .ok()
            .context("Invalid Mailcow source map")?
    };
    let project = dest.join("project");
    let exports = dest.join("exports");
    engine.restore(&id, Some(&project_src), &project)?;
    engine.restore(&id, Some(&exports_src), &exports)?;
    if !redeploy {
        engine.restore(&id, Some(&mail_src), &dest.join("mail"))?;
        println!("Restored {id} to {}", dest.display());
        return Ok(());
    }
    let archives = sources::validate_exports(&project, &exports)?;
    let stack = empty_project(&project)?;
    for (part, _, _) in VOLUMES {
        let mount = new_volume(&project, &stack, part)?;
        if part == "vmail" {
            engine.restore(&id, Some(&mail_src), &mount)?;
        } else {
            let name = if part == "mysql" { "mariadb" } else { part };
            unpack(&archives.join(format!("backup_{name}.tar.zst")), &mount)?;
        }
    }
    println!(
        "Recovered {id}. Review {} before starting Mailcow. No services started.",
        project.display()
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn refuses_live_paths_and_existing_destinations() -> Result<()> {
        let root = tempfile::tempdir()?;
        let c = Config {
            project: root.path().join("live").display().to_string(),
            ..Config::default()
        };
        fs::create_dir(&c.project)?;
        let fresh = root.path().join("fresh");
        new_directory(&c, &fresh)?;
        assert!(new_directory(&c, &fresh).is_err());
        assert!(new_directory(&c, &root.path().join("live/mail")).is_err());
        std::os::unix::fs::symlink(&fresh, root.path().join("link"))?;
        assert!(new_directory(&c, &root.path().join("link/mail")).is_err());
        Ok(())
    }

    #[test]
    fn redeploy_rejects_external_volumes_and_bind_mounts() -> Result<()> {
        let mut model = json!({"name":"test"});
        for (part, service, target) in VOLUMES {
            let key = format!("{part}-vol-1");
            model["volumes"][&key] = json!({"name":format!("test_{key}")});
            let mounts = &mut model["services"][format!("{service}-mailcow")]["volumes"];
            if mounts.is_null() {
                *mounts = json!([]);
            }
            mounts
                .as_array_mut()
                .unwrap()
                .push(json!({"type":"volume","source":key,"target":target}));
        }
        assert_eq!(compose_name(&model)?, "test");
        model["volumes"]["vmail-vol-1"]["external"] = json!(true);
        assert!(compose_name(&model).is_err());
        model["volumes"]["vmail-vol-1"]["external"] = json!(false);
        model["services"]["mysql-mailcow"]["volumes"][0]["type"] = json!("bind");
        assert!(compose_name(&model).is_err());
        Ok(())
    }
}
