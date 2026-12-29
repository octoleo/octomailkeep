// SPDX-License-Identifier: Apache-2.0
//! The same in-process Rustic repository handles both local and Docker-mounted sources.
use crate::config::{Config, Credentials};
use anyhow::{Context, Result, anyhow, ensure};
use rustic_backend::BackendOptions;
use rustic_core::{
    BackupOptions, CheckOptions, ConfigOptions, Credentials as Key, ForgetGroups, Grouped,
    KeepOptions, KeyOptions, LocalDestination, LsOptions, OpenStatus, PathList, PruneOptions,
    Repository, RepositoryOptions, RestoreOptions, SnapshotGroupCriterion, SnapshotOptions,
    jiff::{Span, ZonedDateTime},
    repofile::SnapshotFile,
};
use std::{
    path::{Path, PathBuf},
    sync::OnceLock,
};

const LABEL: &str = "octomailkeep";

pub struct Engine<'a> {
    repo: Repository<()>,
    key: Key,
    unlocked: OnceLock<Key>,
    instance: &'a str,
    retention: &'a str,
    docker: bool,
}

impl<'a> Engine<'a> {
    pub fn new(config: &'a Config, credentials: &'a Credentials) -> Result<Self> {
        let mut backend = BackendOptions::default().repository("opendal:s3");
        backend.options = [
            ("root", format!("/octomailkeep/{}/", config.instance)),
            ("endpoint", config.endpoint.clone()),
            ("region", config.region.clone()),
            ("bucket", config.bucket.clone()),
            ("enable_virtual_host_style", config.virtual_host.to_string()),
            ("disable_config_load", "true".into()),
            ("disable_ec2_metadata", "true".into()),
            ("access_key_id", credentials.access_key_id.clone()),
            ("secret_access_key", credentials.secret_access_key.clone()),
        ]
        .into_iter()
        .map(|(name, value)| (name.to_owned(), value))
        .collect();
        // Never include the backend's options in a configuration error.
        let backends = backend
            .to_backends()
            .map_err(|_| anyhow!("Invalid S3 configuration"))?;
        Ok(Self {
            repo: Repository::new(&RepositoryOptions::default().no_cache(true), &backends)?,
            key: Key::password(&credentials.password),
            unlocked: OnceLock::new(),
            instance: &config.instance,
            retention: &config.retention,
            docker: config.mode == "docker",
        })
    }

    pub fn init(&self) -> Result<()> {
        self.repo
            .clone()
            .init(&self.key, &KeyOptions::default(), &ConfigOptions::default())?;
        Ok(())
    }

    fn open(&self) -> Result<Repository<OpenStatus>> {
        let repo = self
            .repo
            .clone()
            .open(self.unlocked.get().unwrap_or(&self.key))
            .context("Cannot open the repository. Check the S3 settings and recovery passphrase")?;
        // Reuse Rustic's unlocked key within one CLI invocation, including multi-volume restores.
        self.unlocked.get_or_init(|| Key::Masterkey(repo.key()));
        Ok(repo)
    }

    fn owns(&self, snapshot: &SnapshotFile) -> bool {
        snapshot.hostname == self.instance && snapshot.label == LABEL
    }

    pub fn snapshots(&self) -> Result<()> {
        let mut snapshots = self.open()?.get_matching_snapshots(|s| self.owns(s))?;
        snapshots.sort_unstable();
        for snap in snapshots {
            let state = if complete(&snap) {
                "complete"
            } else {
                "incomplete"
            };
            println!("{}  {}  {state}", snap.id.to_hex().as_str(), snap.time);
        }
        Ok(())
    }

    pub fn check(&self, full: bool) -> Result<()> {
        let results = self
            .open()?
            .check(CheckOptions::default().read_data(full))?;
        for (level, issue) in &results.0 {
            eprintln!("{level:?}: {issue}");
        }
        results.is_ok()?;
        Ok(())
    }

    pub fn backup(&self, paths: &[PathBuf]) -> Result<String> {
        ensure!(!paths.is_empty(), "No backup sources");
        for path in paths {
            ensure!(
                path.is_absolute() && path.is_dir() && path.canonicalize()? == *path,
                "Expected a real absolute source directory: {}",
                path.display()
            );
        }
        let source = PathList::from_iter(paths).sanitize()?;
        let mut options = SnapshotOptions::default()
            .host(self.instance.to_owned())
            .label(LABEL.to_owned());
        if self.docker {
            // Rustic sorts paths. Record their roles in encrypted snapshot metadata.
            ensure!(
                paths.len() == 3 && source.len() == 3,
                "Expected three distinct Mailcow sources"
            );
            options.description = Some(serde_json::to_string(paths)?);
        }
        let repo = self.open()?.to_indexed_ids()?;
        let snapshot = repo.backup(
            &BackupOptions::default().no_scan(true),
            &source,
            options.to_snapshot()?,
        )?;
        ensure!(
            complete(&snapshot),
            "Partial or empty backup. Skipping retention"
        );
        let id = snapshot.id.to_hex().to_string();

        // Read back the committed snapshot and its new index before allowing retention.
        let repo = repo.drop_index().to_indexed_ids()?;
        let saved = repo.get_snapshot_from_str(&id, |s| self.owns(s))?;
        ensure!(
            self.owns(&saved) && complete(&saved),
            "Saved snapshot incomplete"
        );
        if self.docker {
            ensure!(
                snapshot_paths(&saved, true)? == paths,
                "Mailcow source map changed"
            );
        }
        for path in paths {
            let node = repo.node_from_path(saved.tree, path)?;
            ensure!(
                node.is_dir()
                    && repo
                        .ls(&node, &LsOptions::default().recursive(false))?
                        .next()
                        .transpose()?
                        .is_some(),
                "Empty or unreadable snapshot source: {}",
                path.display()
            );
        }
        Ok(id)
    }

    fn retention_plan(&self, repo: &Repository<OpenStatus>) -> Result<ForgetGroups> {
        let snapshots = repo.get_matching_snapshots(|s| self.owns(s))?;
        // Docker can move its host-side volumes across redeployments.
        let criterion = SnapshotGroupCriterion::default().paths(!self.docker);
        let window = self.retention.parse::<Span>()?;
        ensure!(window.is_positive(), "Retention must be positive");
        Ok(ForgetGroups::from_grouped_snapshots_with_retention(
            Grouped::from_items(snapshots, criterion),
            &KeepOptions::default().keep_within(window),
            &ZonedDateTime::now(),
        )?)
    }

    pub fn plan(&self) -> Result<()> {
        for group in self.retention_plan(&self.open()?)?.0 {
            for item in group.items {
                let action = if item.keep { "keep" } else { "remove" };
                println!("{action}  {}  {}", item.snapshot.id, item.snapshot.time);
            }
        }
        Ok(())
    }

    pub fn maintain(&self) -> Result<()> {
        let repo = self.open()?;
        let expired = self.retention_plan(&repo)?.into_forget_ids();
        if !expired.is_empty() {
            repo.delete_snapshots(&expired)?;
        }
        let options = PruneOptions::default();
        repo.prune(&options, repo.prune_plan(&options)?)?;
        Ok(())
    }

    fn snapshot(&self, repo: &Repository<OpenStatus>, id: &str) -> Result<SnapshotFile> {
        ensure!(
            id == "latest"
                || ((8..=64).contains(&id.len()) && id.bytes().all(|c| c.is_ascii_hexdigit())),
            "Use latest or a snapshot ID (8 to 64 hex digits)"
        );
        let snap = repo.get_snapshot_from_str(&id.to_ascii_lowercase(), |s| self.owns(s))?;
        // Explicit IDs bypass Rustic's filter, so validate the result as well.
        ensure!(
            self.owns(&snap) && complete(&snap),
            "Incomplete or unrelated snapshot. Select a complete snapshot ID"
        );
        Ok(snap)
    }

    pub fn resolve(&self, id: &str) -> Result<(String, Vec<PathBuf>)> {
        let snap = self.snapshot(&self.open()?, id)?;
        let paths = snapshot_paths(&snap, self.docker)?;
        Ok((snap.id.to_hex().to_string(), paths))
    }

    pub fn restore(&self, id: &str, source: Option<&Path>, dest: &Path) -> Result<()> {
        let repo = self.open()?;
        let snap = self.snapshot(&repo, id)?;
        let repo = repo.to_indexed()?;
        let node = repo.node_from_path(snap.tree, source.unwrap_or(Path::new("")))?;
        ensure!(node.is_dir(), "Expected a directory to restore");
        let target =
            LocalDestination::new(dest.to_str().context("Non-UTF-8 destination")?, true, false)?;
        let options = RestoreOptions::default().numeric_id(true);
        let nodes = repo.ls(&node, &LsOptions::default())?;
        let plan = repo.prepare_restore(&options, nodes.clone(), &target, false)?;
        repo.restore(plan, &options, nodes, &target)?;
        Ok(())
    }
}

fn complete(snap: &SnapshotFile) -> bool {
    snap.summary
        .as_ref()
        .is_some_and(|s| s.error_count == 0 && s.total_files_processed > 0)
}

fn snapshot_paths(snap: &SnapshotFile, docker: bool) -> Result<Vec<PathBuf>> {
    let actual: Vec<PathBuf> = snap.paths.iter().map(PathBuf::from).collect();
    // Version 0.1.0 used a single virtual /source mount.
    if !docker || actual == [Path::new("/source")] {
        return Ok(actual);
    }
    let roles: Vec<PathBuf> = serde_json::from_str(
        snap.description
            .as_deref()
            .context("Missing Mailcow source map")?,
    )?;
    let mut sorted = roles.clone();
    sorted.sort();
    let mut expected = actual;
    expected.sort();
    ensure!(
        roles.len() == 3 && sorted == expected,
        "Invalid Mailcow source map"
    );
    Ok(roles)
}

impl Drop for Engine<'_> {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        if let Key::Password(password) = &mut self.key {
            password.zeroize();
        }
        if let Some(Key::Masterkey(key)) = self.unlocked.get_mut() {
            key.encrypt.zeroize();
            key.mac.k.zeroize();
            key.mac.r.zeroize();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn local_round_trip_and_scoped_retention() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let base = dir.path().canonicalize()?;
        let backends = BackendOptions::default()
            .repository(base.join("repo").to_str().unwrap())
            .to_backends()?;
        let engine = Engine {
            repo: Repository::new(&RepositoryOptions::default().no_cache(true), &backends)?,
            key: Key::Masterkey(Default::default()),
            unlocked: OnceLock::new(),
            instance: "test",
            retention: "7d",
            docker: true,
        };
        engine.init()?;
        let paths = ["project", "mail", "exports"].map(|name| base.join(name));
        for path in &paths {
            fs::create_dir(path)?;
            fs::write(path.join("file"), path.as_os_str().as_encoded_bytes())?;
        }
        let id = engine.backup(&paths)?;
        assert_eq!(id.len(), 64);
        assert_eq!(engine.resolve("latest")?, (id.clone(), paths.to_vec()));
        engine.restore(&id[..8], Some(&paths[1]), &base.join("restored"))?;
        assert_eq!(
            fs::read(base.join("restored/file"))?,
            fs::read(paths[1].join("file"))?
        );

        let repo = engine.open()?;
        let original = engine.snapshot(&repo, &id)?;
        let mut older = original.clone();
        older.time = original.time.clone() - Span::new().days(8);
        older.paths = "/source".parse()?;
        older.description = None;
        assert_eq!(snapshot_paths(&older, true)?, [Path::new("/source")]);
        let mut foreign = older.clone();
        foreign.hostname = "unrelated".into();
        let mut recent = older.clone();
        recent.time = original.time.clone() - Span::new().days(6);
        repo.save_snapshots(vec![older, recent, foreign])?;
        assert_eq!(engine.retention_plan(&repo)?.into_forget_ids().len(), 1);
        engine.maintain()?;
        assert_eq!(repo.get_all_snapshots()?.len(), 3);
        engine.check(true)?;

        let mut broken = original;
        broken.description = Some(r#"["/project","/mail","/other"]"#.into());
        assert!(snapshot_paths(&broken, true).is_err());
        broken.summary.as_mut().unwrap().error_count = 1;
        assert!(!complete(&broken));
        Ok(())
    }
}
