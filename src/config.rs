// SPDX-License-Identifier: Apache-2.0
use crate::{ETC, STATE, engine::Engine};
use anyhow::{Context, Result, anyhow, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, Write},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
use zeroize::{ZeroizeOnDrop, Zeroizing};

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub mode: String,
    pub instance: String,
    pub endpoint: String,
    pub allow_http: bool,
    pub bucket: String,
    pub region: String,
    pub virtual_host: bool,
    pub project: String,
    pub mail_dir: String,
    pub keys_dir: String,
    pub exporter: String,
    pub retention: String,
    pub time: String,
}

// Avoid Debug so normal error reports cannot print the credential bundle.
#[derive(Serialize, Deserialize, ZeroizeOnDrop, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Credentials {
    pub access_key_id: String,
    pub secret_access_key: String,
    pub password: String,
}

fn valid_duration(value: &str) -> bool {
    let n = value.bytes().take_while(u8::is_ascii_digit).count();
    (1..=5).contains(&n) && !value.starts_with('0') && matches!(&value[n..], "h" | "d" | "mo" | "y")
}

pub fn validate(c: &Config) -> Result<()> {
    ensure!(
        matches!(c.mode.as_str(), "docker" | "native"),
        "Choose docker or native."
    );
    let identifier = |s: &str| {
        s.starts_with(|ch: char| ch.is_ascii_alphanumeric())
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
    };
    ensure!(
        identifier(&c.instance) && c.instance.len() <= 63,
        "Invalid repository name."
    );
    ensure!(
        identifier(&c.bucket.replace('.', "-")),
        "Invalid bucket name."
    );
    ensure!(
        !c.region.is_empty() && !c.region.contains(char::is_whitespace),
        "Invalid region."
    );
    let endpoint = c
        .endpoint
        .strip_prefix("https://")
        .or_else(|| c.endpoint.strip_prefix("http://").filter(|_| c.allow_http))
        .context("Use HTTPS or explicitly approve a private HTTP endpoint.")?;
    ensure!(
        !endpoint.contains(['/', '?', '#', '@', '\\'])
            && !endpoint.contains(char::is_whitespace)
            && url::Url::parse(&c.endpoint).is_ok_and(|u| u.has_host()),
        "Invalid S3 API endpoint."
    );
    ensure!(
        [
            &c.endpoint,
            &c.region,
            &c.project,
            &c.mail_dir,
            &c.keys_dir,
            &c.exporter
        ]
        .iter()
        .all(|s| !s.contains(char::is_control)),
        "Control character in settings."
    );
    ensure!(
        valid_duration(&c.retention),
        "Use a positive retention period such as 7d, 1mo or 1y."
    );
    ensure!(
        c.time.len() == 5 && chrono::NaiveTime::parse_from_str(&c.time, "%H:%M").is_ok(),
        "Expected HH:MM."
    );
    Ok(())
}

// Recovery and status must work on a fresh host before any sources exist.
pub fn check_paths(c: &Config) -> Result<()> {
    if c.mode == "docker" {
        ensure!(
            !c.project.contains(char::is_whitespace),
            "Mailcow needs a path without spaces."
        );
    } else {
        ensure!(
            !c.mail_dir.is_empty() && !c.keys_dir.is_empty(),
            "Set mail and key directories with sources."
        );
    }
    ensure!(
        !c.project.is_empty(),
        "Set the local paths with octomailkeep sources."
    );
    for value in [&c.project, &c.mail_dir, &c.keys_dir]
        .into_iter()
        .filter(|s| !s.is_empty())
    {
        let path = Path::new(value);
        ensure!(
            path.is_dir()
                && !value.contains(',')
                && path.canonicalize()?.as_os_str() == path.as_os_str(),
            "Use an existing, canonical absolute directory without commas: {value}"
        );
        for protected in [ETC, STATE, "/run", "/dev", "/proc", "/sys"].map(Path::new) {
            ensure!(
                !protected.starts_with(path) && !path.starts_with(protected),
                "Unsafe backup source: {value}"
            );
        }
    }
    Ok(())
}

fn private_file(directory: &Path, name: &str) -> Result<PathBuf> {
    let dir = directory.symlink_metadata()?;
    // SAFETY: geteuid has no arguments or preconditions.
    ensure!(
        dir.is_dir() && dir.uid() == unsafe { libc::geteuid() } && dir.mode() & 0o7777 == 0o700,
        "Configuration directory must be private (0700)."
    );
    let path = directory.join(name);
    match path.symlink_metadata() {
        Ok(m) => ensure!(
            m.is_file() && m.uid() == dir.uid() && m.nlink() == 1 && m.mode() & 0o7777 == 0o600,
            "Expected a private regular file (0600) at {}.",
            path.display()
        ),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        Err(e) => return Err(e.into()),
    }
    Ok(path)
}

fn store(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(path.parent().context("Missing directory")?)?;
    file.write_all(bytes)?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

pub fn load() -> Result<Config> {
    let file = File::open(private_file(Path::new(ETC), "settings.json")?)
        .context("Run octomailkeep setup or recover first.")?;
    let c = serde_json::from_reader(file)?;
    validate(&c)?;
    Ok(c)
}

pub fn save(c: &Config) -> Result<()> {
    validate(c)?;
    store(
        &private_file(Path::new(ETC), "settings.json")?,
        &serde_json::to_vec_pretty(c)?,
    )
}

// systemd-creds reads and writes pipes. Do not include its diagnostics in logs.
fn host_credential(encrypt: bool, input: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let mut command = Command::new("systemd-creds");
    if encrypt {
        command.args(["encrypt", "--with-key=host"]);
    } else {
        command.arg("decrypt");
    }
    let mut child = command
        .args(["--name=octomailkeep", "-", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .context("Cannot run systemd-creds.")?;
    let sent = child
        .stdin
        .take()
        .context("Missing credential pipe")?
        .write_all(input);
    let output = child.wait_with_output()?;
    let bytes = Zeroizing::new(output.stdout);
    ensure!(
        sent.is_ok() && output.status.success() && !bytes.is_empty(),
        "systemd-creds failed. Check the host key and credential store."
    );
    Ok(bytes)
}

fn decode(bytes: &[u8]) -> Result<Credentials> {
    // Old plaintext bundles and new ones both begin with JSON. Encrypted ones are base64.
    let decrypted;
    let json = if bytes.starts_with(b"{") {
        bytes
    } else {
        decrypted = host_credential(false, bytes)?;
        &decrypted
    };
    let c: Credentials =
        serde_json::from_slice(json).map_err(|_| anyhow!("Invalid credential bundle."))?;
    ensure!(
        [&c.access_key_id, &c.secret_access_key, &c.password]
            .iter()
            .all(|s| !s.is_empty() && !s.contains(char::is_control)),
        "Invalid credential value."
    );
    Ok(c)
}

pub fn load_secrets() -> Result<Credentials> {
    decode(&Zeroizing::new(fs::read(private_file(
        Path::new(ETC),
        "credentials",
    )?)?))
}

fn save_secrets(c: &Credentials, file_secrets: bool) -> Result<()> {
    let mut bytes = Zeroizing::new(serde_json::to_vec(c)?);
    if file_secrets {
        eprintln!("Warning: storing credentials without encryption, root only.");
    } else {
        bytes = host_credential(true, &bytes)?;
        ensure!(!bytes.starts_with(b"{"), "Host encryption failed.");
    }
    ensure!(decode(&bytes)? == *c, "Credential verification failed.");
    store(&private_file(Path::new(ETC), "credentials")?, &bytes)
}

// Never read prompted values from stdin or emit the recovery key to stdout.
fn terminal() -> Result<File> {
    Ok(OpenOptions::new().read(true).write(true).open("/dev/tty")?)
}

fn ask(prompt: &str, default: &str) -> Result<String> {
    let mut tty = terminal()?;
    write!(tty, "{prompt}")?;
    let mut input = String::new();
    ensure!(
        BufReader::new(tty).read_line(&mut input)? > 0,
        "Input cancelled."
    );
    let value = input.trim();
    Ok(if value.is_empty() { default } else { value }.to_owned())
}

fn hidden(prompt: &str) -> Result<String> {
    let value = rpassword::prompt_password(prompt)?;
    ensure!(
        !value.is_empty() && !value.contains(char::is_control),
        "Invalid secret."
    );
    Ok(value)
}

fn source_questions(c: &mut Config) -> Result<()> {
    if c.mode == "docker" {
        c.project = ask(
            "Absolute Mailcow checkout [/opt/mailcow-dockerized]: ",
            "/opt/mailcow-dockerized",
        )?;
    } else {
        c.project = ask("Configuration directory: ", "")?;
        c.mail_dir = ask("Mail storage directory: ", "")?;
        c.keys_dir = ask("Mail key directory: ", "")?;
        c.exporter = ask("State exporter executable (blank for files only): ", "")?;
        if c.exporter.is_empty() {
            ensure!(
                ask(
                    "No database export. Type FILES to confirm file-only backups: ",
                    ""
                )? == "FILES",
                "Cancelled."
            );
        }
    }
    crate::sources::check(c)?;
    Ok(())
}

pub fn sources(c: &mut Config) -> Result<()> {
    source_questions(c)?;
    save(c)?;
    println!("Sources verified and saved.");
    Ok(())
}

fn keys() -> Result<Credentials> {
    Ok(Credentials {
        access_key_id: hidden("S3 access key ID: ")?,
        secret_access_key: hidden("S3 secret access key: ")?,
        password: String::new(),
    })
}

pub fn rotate(c: &Config, file_secrets: bool) -> Result<()> {
    let mut creds = keys()?;
    creds.password = std::mem::take(&mut load_secrets()?.password);
    Engine::new(c, &creds)?.snapshots()?;
    save_secrets(&creds, file_secrets)?;
    println!("S3 keys replaced. The Rustic passphrase is unchanged.");
    Ok(())
}

pub fn setup(recover: bool, file_secrets: bool) -> Result<()> {
    let dir = Path::new(ETC);
    let credentials = private_file(dir, "credentials")?;
    ensure!(
        !credentials.try_exists()? && !private_file(dir, "settings.json")?.try_exists()?,
        "Already configured. Use sources, retention, schedule or rotate-keys."
    );
    let mut c = Config {
        mode: ask("Backup mode, docker or native [docker]: ", "docker")?,
        instance: ask("Permanent repository name [mailcow]: ", "mailcow")?,
        endpoint: ask(
            "S3 API endpoint including https:// (no bucket or path): ",
            "",
        )?
        .trim_end_matches('/')
        .to_owned(),
        time: "02:00".into(),
        ..Config::default()
    };
    ensure!(
        matches!(c.mode.as_str(), "docker" | "native"),
        "Choose docker or native."
    );
    if c.endpoint.starts_with("http://") {
        ensure!(
            ask(
                "Unencrypted connection. Type PRIVATE only on an isolated network: ",
                ""
            )? == "PRIVATE",
            "Use HTTPS."
        );
        c.allow_http = true;
    }
    c.bucket = ask("Existing dedicated bucket [mailcow]: ", "mailcow")?;
    c.region = ask("S3 region [us-east-1]: ", "us-east-1")?;
    c.virtual_host = match ask("Use virtual-host bucket addressing? [y/N]: ", "n")?
        .to_lowercase()
        .as_str()
    {
        "y" | "yes" => true,
        "n" | "no" => false,
        _ => bail!("Choose y or n."),
    };
    if recover {
        c.retention = ask(
            "Retention for future backups (enter the original policy, e.g. 7d, 1mo, 1y): ",
            "",
        )?;
    } else {
        source_questions(&mut c)?;
        c.retention = ask(
            "Keep snapshots for 7d, 1mo, 1y or another duration [7d]: ",
            "7d",
        )?;
        c.time = ask("Daily backup time in server local time [02:00]: ", "02:00")?;
    }
    validate(&c)?;
    let mut tty = terminal()?;
    writeln!(
        tty,
        "Recovery details: {}, {}, {}, {}, /octomailkeep/{}/, virtual host {}",
        c.mode, c.endpoint, c.region, c.bucket, c.instance, c.virtual_host
    )?;
    let mut creds = keys()?;
    if recover {
        creds.password = hidden("Original Rustic passphrase: ")?;
        Engine::new(&c, &creds)?.snapshots()?;
    } else {
        let mut random = Zeroizing::new([0u8; 32]);
        getrandom::fill(&mut *random).map_err(|_| anyhow!("System random source failed."))?;
        creds.password = hex::encode(&random[..]);
        writeln!(
            tty,
            "\nSave the recovery details, retention ({}), time ({}) and this passphrase in a separate password manager.",
            c.retention, c.time
        )?;
        writeln!(
            tty,
            "Keep S3 access available independently. The host credential cannot replace this passphrase.\n{}",
            creds.password
        )?;
        let repeat = Zeroizing::new(hidden(
            "Paste the saved passphrase back to confirm your copy: ",
        )?);
        ensure!(
            *repeat == creds.password,
            "Passphrases differ. Setup cancelled."
        );
        ensure!(
            ask(
                "Type SAVED to confirm your recovery copy is stored off this server: ",
                ""
            )? == "SAVED",
            "Setup cancelled."
        );
    }
    save_secrets(&creds, file_secrets)?;
    if let Err(error) = save(&c) {
        let _ = fs::remove_file(credentials);
        return Err(error);
    }
    if recover {
        println!("Repository opened. Restore before configuring sources or enabling cron.");
    } else {
        println!("Configured. Run octomailkeep init once, then octomailkeep enable.");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn validate_settings_before_asking_for_secrets() {
        let mut c = Config {
            mode: "docker".into(),
            instance: "mail".into(),
            bucket: "mail.example".into(),
            region: "us-east-1".into(),
            retention: "7d".into(),
            time: "02:00".into(),
            endpoint: "https://store.example.test:9000".into(),
            ..Config::default()
        };
        assert!(validate(&c).is_ok());
        assert!(check_paths(&c).is_err());
        for path in ["/", "/var", "/etc", "/dev", "/proc", "/sys"] {
            c.project = path.into();
            assert!(check_paths(&c).is_err());
        }
        for period in ["7d", "168h", "1mo", "1y"] {
            assert!(valid_duration(period));
        }
        for period in ["0d", "7", "01d", "1m", "-1y", "1mo\n", "1.5h"] {
            assert!(!valid_duration(period));
        }
        for endpoint in [
            "https://key@store",
            "https://store/path",
            "http://localhost:9000",
        ] {
            c.endpoint = endpoint.into();
            assert!(validate(&c).is_err());
        }
        c.allow_http = true;
        assert!(validate(&c).is_ok());
        c.time = "24:00".into();
        assert!(validate(&c).is_err());
    }

    #[test]
    fn credentials_are_private_and_reject_links() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let dir = temp.path();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        let path = private_file(dir, "credentials")?;
        let json =
            br#"{"access_key_id":"example","password":"test","secret_access_key":"test/key+"}"#;
        store(&path, json)?;
        assert_eq!(private_file(dir, "credentials")?, path);
        assert_eq!(decode(&fs::read(&path)?)?.secret_access_key, "test/key+");
        let bad = br#"{"access_key_id":"example","password":"","secret_access_key":"test/key+"}"#;
        assert!(decode(bad).is_err());
        symlink(&path, dir.join("link"))?;
        assert!(private_file(dir, "link").is_err());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644))?;
        assert!(private_file(dir, "credentials").is_err());
        Ok(())
    }
}
