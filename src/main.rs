// SPDX-License-Identifier: Apache-2.0
mod config;
mod engine;
mod restore;
mod sources;

use anyhow::{Context, Result, ensure};
use chrono::{Datelike, Local, Timelike, Weekday};
use clap::{Parser, Subcommand};
use config::Config;
use engine::Engine;
use std::{
    fs::{self, File, OpenOptions, Permissions},
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::ExitCode,
};

const ETC: &str = "/etc/octomailkeep";
const STATE: &str = "/var/lib/octomailkeep";
const JOB: &str = "/etc/cron.d/octomailkeep";

#[derive(Parser)]
#[command(
    version,
    about = "Encrypted mail backups and recovery with embedded Rustic"
)]
struct Cli {
    #[command(subcommand)]
    command: Action,
}

#[derive(clap::Args)]
struct Storage {
    /// Explicitly store credentials unencrypted, readable only by root.
    #[arg(long)]
    file_secrets: bool,
}

#[derive(Subcommand)]
enum Action {
    /// Configure a new backup and confirm the generated recovery key.
    #[command(visible_alias = "wizard")]
    Setup(Storage),
    /// Reconnect a replacement server using the saved passphrase.
    Recover(Storage),
    /// Initialize a new repository once.
    Init,
    /// Choose local paths without changing the backup destination.
    Sources,
    /// Test and replace the S3 access keys.
    RotateKeys(Storage),
    /// Enable daily backups using cron.
    Enable,
    /// Remove the cron entry.
    Disable,
    /// Show settings, schedule and last completed job.
    Status,
    /// Set daily backup time in server local time.
    Schedule { time: String },
    /// Change the retention window (examples: 168h, 7d, 1mo, 1y).
    Retention { period: String },
    /// Preview retention without deleting snapshots.
    Plan,
    /// Export state, back up, validate and apply retention.
    Backup,
    #[command(hide = true)]
    Cron,
    /// List available restore points.
    Snapshots,
    /// Check repository metadata.
    Check,
    /// Read and verify repository data.
    Verify,
    /// Restore a snapshot ID or latest to a new directory.
    Restore { id: String, destination: PathBuf },
    /// Prepare a replacement installation without starting services.
    Redeploy { id: String, destination: PathBuf },
}

fn private_dirs() -> Result<File> {
    for dir in [ETC, STATE] {
        fs::create_dir_all(dir)?;
        let meta = fs::symlink_metadata(dir)?;
        ensure!(meta.is_dir() && meta.uid() == 0, "Unsafe directory {dir}");
        fs::set_permissions(dir, Permissions::from_mode(0o700))?;
    }
    let lock = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(libc::O_NOFOLLOW)
        .open(Path::new(STATE).join("lock"))?;
    lock.try_lock()
        .context("Another OctoMailKeep command is running")?;
    Ok(lock)
}

fn enable(c: &Config) -> Result<()> {
    let time = chrono::NaiveTime::parse_from_str(&c.time, "%H:%M")?;
    let exe = std::env::current_exe()?;
    let exe = exe.to_str().context("Invalid binary path")?;
    ensure!(
        exe.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_./-".contains(&b)),
        "Use a standard executable path"
    );
    let mut entry =
        tempfile::NamedTempFile::new_in("/etc/cron.d").context("Install cron or cronie")?;
    writeln!(entry, "SHELL=/bin/sh\nMAILTO=root")?;
    writeln!(
        entry,
        "{} {} * * * root {exe} cron",
        time.minute(),
        time.hour()
    )?;
    entry
        .as_file()
        .set_permissions(Permissions::from_mode(0o644))?;
    entry.persist(JOB)?;
    println!(
        "Enabled for {} server time. Ensure cron or crond is running.",
        c.time
    );
    Ok(())
}

fn backup(c: &Config, engine: &Engine<'_>) -> Result<String> {
    let mail = sources::check(c)?;
    engine.ensure_access()?;
    let state = Path::new(STATE);
    let work = state.join("work");
    let failed = state.join("failed");
    if work.exists() {
        if failed.exists() {
            fs::remove_dir_all(&failed)?;
        }
        fs::rename(&work, &failed)?;
    }
    fs::create_dir(&work)?;
    let exports = work.join("exports");
    sources::prepare(c, &exports)?;
    // Keep these three roles in order for recovery across different host layouts.
    let mut paths = vec![PathBuf::from(&c.project), mail, exports];
    if c.mode == "native" {
        paths.push(PathBuf::from(&c.keys_dir));
        // The key directory may already be inside a supplied configuration root.
        paths.sort();
        paths.dedup_by(|child, parent| child.starts_with(parent));
    }
    let id = engine.backup(&paths)?;
    fs::write(
        state.join("last-snapshot"),
        format!("{} {id}\n", Local::now().to_rfc3339()),
    )?;
    fs::remove_dir_all(work)?;
    if failed.exists() {
        fs::remove_dir_all(failed)?;
    }
    engine.maintain()?;
    if Local::now().weekday() == Weekday::Sun {
        engine.check(false)?;
    }
    fs::write(state.join("last-success"), Local::now().to_rfc3339())?;
    Ok(id)
}

fn run(action: Action) -> Result<()> {
    let _guard = private_dirs()?;
    let job = Path::new(JOB);
    match action {
        Action::Setup(s) => return config::setup(false, s.file_secrets),
        Action::Recover(s) => return config::setup(true, s.file_secrets),
        Action::Disable => {
            if job.try_exists()? {
                fs::remove_file(job)?;
            }
            println!("Disabled");
            return Ok(());
        }
        _ => {}
    }
    let mut c = config::load()?;
    match action {
        Action::Status => {
            println!(
                "{}\n{}",
                if job.is_file() { "Enabled" } else { "Disabled" },
                serde_json::to_string_pretty(&c)?
            );
            for name in ["last-snapshot", "last-success"] {
                if let Ok(value) = fs::read_to_string(Path::new(STATE).join(name)) {
                    println!("{name}: {}", value.trim());
                }
            }
            return Ok(());
        }
        Action::Sources => return config::sources(&mut c),
        Action::RotateKeys(s) => return config::rotate(&c, s.file_secrets),
        Action::Schedule { time } => {
            c.time = time;
            config::save(&c)?;
            if job.is_file() {
                enable(&c)?;
            }
            return Ok(());
        }
        Action::Retention { period } => {
            c.retention = period;
            return config::save(&c);
        }
        _ => {}
    }
    let credentials = config::load_secrets()?;
    let engine = Engine::new(&c, &credentials)?;
    match action {
        Action::Init => engine.init(),
        Action::Snapshots => engine.snapshots(),
        Action::Plan => engine.plan(),
        Action::Check => engine.check(false),
        Action::Verify => engine.check(true),
        Action::Enable => {
            sources::check(&c)?;
            engine.ensure_access()?;
            enable(&c)
        }
        Action::Backup | Action::Cron => {
            let id = backup(&c, &engine)?;
            if matches!(action, Action::Backup) {
                println!("Verified snapshot {id}");
            }
            Ok(())
        }
        Action::Restore { id, destination } => restore::run(&c, &engine, &id, &destination, false),
        Action::Redeploy { id, destination } => restore::run(&c, &engine, &id, &destination, true),
        _ => unreachable!(),
    }
}

fn main() -> ExitCode {
    let action = Cli::parse().command;
    // SAFETY: startup is single-threaded. Restrict files, subprocess search paths and core dumps.
    unsafe {
        if libc::geteuid() != 0 {
            eprintln!("Run as root.");
            return ExitCode::FAILURE;
        }
        libc::umask(0o077);
        libc::setrlimit(
            libc::RLIMIT_CORE,
            &libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            },
        );
        std::env::set_var(
            "PATH",
            "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        );
    }
    let cron = matches!(action, Action::Cron);
    let result = run(action);
    if cron {
        let message = match &result {
            Ok(()) => "Backup completed".to_owned(),
            Err(e) => format!("Backup failed: {e:#}"),
        };
        let _ = fs::write(
            Path::new(STATE).join("last.log"),
            format!("{} {message}\n", Local::now()),
        );
    }
    if let Err(error) = result {
        eprintln!("OctoMailKeep: {error:#}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
