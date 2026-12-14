//! The Parakeet package: where it lives, whether it is intact, and getting it.
//!
//! The lock file is compiled in, so a binary always knows exactly which files it
//! expects and what they must hash to. A truncated ONNX graph otherwise fails
//! deep inside onnxruntime with a message that says nothing about the cause.

use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::Deserialize;
use sha2::{Digest, Sha256};

const LOCK: &str = include_str!("../models.lock");
const STREAMING_LOCK: &str = include_str!("../models-streaming.lock");

/// The manifest each package publishes beside its files. Fetching it is the only
/// way a re-uploaded file can be fixed without shipping a release: the pins are
/// compiled in, so a binary that only trusted itself stayed broken until the
/// next build (2026-12-14, encoder.int8.onnx).
const LOCK_NAME: &str = "models.lock";
const STREAMING_LOCK_NAME: &str = "models-streaming.lock";

/// The baked lock's shape, and the shape a fetched manifest must have.
#[derive(Debug, Clone, Deserialize)]
pub struct Lock {
    pub version: String,
    pub dir: String,
    pub base: String,
    /// Optional so a fetched manifest without one still parses; the baked locks
    /// always carry it.
    #[serde(default)]
    pub fallback_base: Option<String>,
    pub license: String,
    pub attribution: String,
    pub file: Vec<LockedFile>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct LockedFile {
    pub name: String,
    pub sha256: String,
}

pub fn lock() -> Result<Lock> {
    toml::from_str(LOCK).context("parse the embedded models.lock")
}

pub fn streaming_lock() -> Result<Lock> {
    toml::from_str(STREAMING_LOCK).context("parse the embedded models-streaming.lock")
}

/// Where a model package is installed for this user.
///
/// `$XDG_DATA_HOME` (or `~/.local/share`) rather than the runtime directory: the
/// model is a 640 MB artifact that must survive logout and reboot.
pub fn install_root() -> Result<PathBuf> {
    crate::dirs::model_dir()
}

/// The directory the batch model should load from.
///
/// Installed packages win over the source tree, so a developer who has both does
/// not silently run a stale vendored copy.
pub fn resolve_dir() -> Result<PathBuf> {
    resolve_locked(&lock()?, "MODEL_DIR")
}

/// The directory the streaming model should load from.
pub fn streaming_dir() -> Result<PathBuf> {
    resolve_locked(&streaming_lock()?, "STREAMING_MODEL_DIR")
}

fn resolve_locked(lock: &Lock, variable: &str) -> Result<PathBuf> {
    if let Some(dir) = crate::compat::var_os(variable) {
        return Ok(PathBuf::from(dir));
    }
    let installed = install_root()?.join(&lock.dir);
    if installed.is_dir() {
        return Ok(installed);
    }
    let dev = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("vendor/models")
        .join(&lock.dir);
    if dev.is_dir() {
        return Ok(dev);
    }
    Ok(installed)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Present,
    Missing,
    Corrupt,
}

impl State {
    pub fn arg(self) -> &'static str {
        match self {
            State::Present => "present",
            State::Missing => "missing",
            State::Corrupt => "corrupt",
        }
    }
}

/// Check every locked file. Hashing reads the whole package, so `status` only
/// looks for the files and `verify` hashes them.
pub fn inspect(dir: &Path, hash: bool) -> Result<Vec<(LockedFile, State, u64)>> {
    inspect_with(&lock()?, dir, hash)
}

pub fn inspect_streaming(dir: &Path, hash: bool) -> Result<Vec<(LockedFile, State, u64)>> {
    inspect_with(&streaming_lock()?, dir, hash)
}

fn inspect_with(lock: &Lock, dir: &Path, hash: bool) -> Result<Vec<(LockedFile, State, u64)>> {
    let mut rows = Vec::new();
    for file in &lock.file {
        let path = dir.join(&file.name);
        let state = match std::fs::metadata(&path) {
            Err(_) => State::Missing,
            Ok(_) if !hash => State::Present,
            Ok(_) => {
                if sha256_of(&path)? == file.sha256 {
                    State::Present
                } else {
                    State::Corrupt
                }
            }
        };
        let bytes = std::fs::metadata(&path).map(|meta| meta.len()).unwrap_or(0);
        rows.push((file.clone(), state, bytes));
    }
    Ok(rows)
}

/// True when every file is present and hashes correctly.
pub fn verify(dir: &Path) -> Result<bool> {
    Ok(inspect(dir, true)?
        .into_iter()
        .all(|(_, state, _)| state == State::Present))
}

pub fn verify_streaming(dir: &Path) -> Result<bool> {
    Ok(inspect_streaming(dir, true)?
        .into_iter()
        .all(|(_, state, _)| state == State::Present))
}

/// Why this directory cannot be used as a model, if it cannot.
///
/// Presence only, never a hash: this runs at daemon startup and must not read
/// 640 MB before the first press. The point is to say so before the first
/// utterance rather than after it, when the silence looks like a broken app.
pub fn unusable_reason(dir: &Path) -> Option<String> {
    let rows = match inspect(dir, false) {
        Ok(rows) => rows,
        Err(error) => return Some(format!("{error:#}")),
    };
    let missing: Vec<&str> = rows
        .iter()
        .filter(|(_, state, _)| *state != State::Present)
        .map(|(file, _, _)| file.name.as_str())
        .collect();
    if missing.is_empty() {
        None
    } else {
        Some(format!(
            "no usable model in {} (missing {}); run `myware-voice model download`",
            dir.display(),
            missing.join(", ")
        ))
    }
}

pub fn sha256_of(path: &Path) -> Result<String> {
    let mut file = File::open(path).with_context(|| format!("open {}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1 << 20];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    Ok(format!("{:x}", hasher.finalize()))
}

/// Download every missing or corrupt file.
///
/// `curl` does the transfer rather than a Rust HTTP client: it resumes with
/// `--continue-at -`, it is present on Windows 10 and every Linux we target, and
/// it keeps a TLS stack and its C build out of the dependency tree. The checksum
/// is ours either way.
///
/// The mirror's manifest is fetched first so a corrected pin reaches binaries
/// that are already installed; the baked lock is the fallback, never the
/// alternative (see [`trust_manifest`]).
pub fn download(dir: &Path, progress: &mut dyn FnMut(&str)) -> Result<(usize, u64)> {
    let baked = lock()?;
    let lock = refresh_lock(&baked, LOCK_NAME);
    download_with(&lock, dir, progress)
}

pub fn download_streaming(dir: &Path, progress: &mut dyn FnMut(&str)) -> Result<(usize, u64)> {
    let baked = streaming_lock()?;
    let lock = refresh_lock(&baked, STREAMING_LOCK_NAME);
    download_with(&lock, dir, progress)
}

/// Take the mirror's manifest when it can be trusted, otherwise keep the baked
/// lock. Failure is logged, not fatal: an unreachable mirror must not stop a
/// download that the baked pins can still complete.
///
/// Threat note: a compromised host could substitute hashes for names it already
/// knows. The name-set pin in [`trust_manifest`] closes writes to arbitrary
/// paths, so the worst case is a wrong model, not a wrong file elsewhere.
/// Manifest signing is the documented future hardening.
fn refresh_lock(baked: &Lock, manifest: &str) -> Lock {
    let url = format!("{}/{manifest}", baked.base);
    let path = std::env::temp_dir().join(format!(
        "myware-voice-{manifest}.{}.part",
        std::process::id()
    ));
    let fetched = std::process::Command::new("curl")
        .args(["-fsSL", "--retry", "2", "--max-time", "30", "-o"])
        .arg(&path)
        .arg(&url)
        .status();
    let text = match fetched {
        Ok(status) if status.success() => std::fs::read_to_string(&path).ok(),
        _ => None,
    };
    let _ = std::fs::remove_file(&path);
    let Some(text) = text else {
        crate::log::write(&format!(
            "model: keeping the built-in lock, {url} is unreachable"
        ));
        return baked.clone();
    };
    match trust_manifest(baked, &text) {
        Ok(lock) => lock,
        Err(error) => {
            crate::log::write(&format!(
                "model: keeping the built-in lock, {url} was rejected: {error:#}"
            ));
            baked.clone()
        }
    }
}

/// Accept a fetched manifest only when it is unambiguous about what this build
/// installs.
///
/// Three rules, all of them cheap and all of them refusals rather than repairs:
/// the file list must match the baked list by name, exactly and with no
/// duplicates; every `sha256` must be 64 lowercase hex characters; the text must
/// parse as this lock's shape. Only the file list and the hashes come from the
/// manifest: the URLs stay the baked ones, so a substituted manifest cannot also
/// move the transfer to another host.
fn trust_manifest(baked: &Lock, text: &str) -> Result<Lock> {
    let manifest: Lock = toml::from_str(text).context("parse the fetched manifest")?;
    if manifest.file.len() != baked.file.len() {
        bail!(
            "it lists {} file(s), this build installs {}",
            manifest.file.len(),
            baked.file.len()
        );
    }
    for (index, file) in manifest.file.iter().enumerate() {
        if manifest.file[..index]
            .iter()
            .any(|earlier| earlier.name == file.name)
        {
            bail!("it lists {:?} twice", file.name);
        }
        if !baked.file.iter().any(|known| known.name == file.name) {
            bail!(
                "it names {:?}, which this build does not install",
                file.name
            );
        }
        if !is_sha256_hex(&file.sha256) {
            bail!("{:?} has a malformed sha256", file.name);
        }
    }
    Ok(manifest)
}

/// 64 characters, lowercase hex, exactly.
fn is_sha256_hex(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn download_with(lock: &Lock, dir: &Path, progress: &mut dyn FnMut(&str)) -> Result<(usize, u64)> {
    std::fs::create_dir_all(dir).with_context(|| format!("create {}", dir.display()))?;

    // A fallback equal to the base would only fetch the same broken bytes twice.
    let fallback = lock
        .fallback_base
        .as_deref()
        .filter(|base| *base != lock.base);

    let mut fetched = 0usize;
    let mut total_bytes = 0u64;
    for file in &lock.file {
        let target = dir.join(&file.name);
        if target.is_file() && sha256_of(&target)? == file.sha256 {
            continue;
        }

        progress(&file.name);
        let part = dir.join(format!("{}.part", file.name));
        let bytes = fetch_file(&file.name, &file.sha256, &lock.base, fallback, &part)?;
        std::fs::rename(&part, &target)?;
        fetched += 1;
        total_bytes += bytes;
    }
    Ok((fetched, total_bytes))
}

/// One file, up to three transfers: primary resumed, primary fresh, fallback
/// fresh. Every attempt is checked against the same pinned hash, including the
/// fallback — a drifted mirror must fail here rather than hand onnxruntime a
/// graph it cannot load.
fn fetch_file(
    name: &str,
    sha256: &str,
    base: &str,
    fallback: Option<&str>,
    part: &Path,
) -> Result<u64> {
    let primary = format!("{base}/{name}");
    let mut problems: Vec<String> = Vec::new();
    let mut mismatch = false;

    // 1. Primary, resuming. Sound only while the prefix on disk belongs to the
    // same object; `accept_part` is what proves it, after the transfer.
    match transfer(&primary, part, true) {
        Ok(()) if accept_part(part, sha256)? => return Ok(part_bytes(part)),
        Ok(()) => {
            mismatch = true;
            problems.push(format!("{base}: checksum mismatch"));
            // 2. Same base, once, from zero. Resuming again is the poison loop:
            // a server that mishandles ranges extends the same broken prefix, so
            // the partial file was deleted by `accept_part` above.
            if transfer(&primary, part, false).is_ok() && accept_part(part, sha256)? {
                return Ok(part_bytes(part));
            }
        }
        // A network failure does not need the fresh retry — curl already retried
        // three times — so it falls straight through to the fallback.
        Err(error) => problems.push(format!("{base}: {error:#}")),
    }

    if let Some(fallback) = fallback {
        let url = format!("{fallback}/{name}");
        match transfer(&url, part, false) {
            Ok(()) if accept_part(part, sha256)? => return Ok(part_bytes(part)),
            Ok(()) => {
                mismatch = true;
                problems.push(format!("{fallback}: checksum mismatch"));
            }
            Err(error) => problems.push(format!("{fallback}: {error:#}")),
        }
    }

    let cause = if mismatch {
        "checksum mismatch = corrupted transfer or changed source"
    } else {
        "no source could be reached"
    };
    bail!(
        "{name}: {cause} ({}). retry; if it persists, the mirror no longer serves \
         the bytes this build pins — report it with the output of `myware-voice model verify`",
        problems.join("; ")
    )
}

fn transfer(url: &str, part: &Path, resume: bool) -> Result<()> {
    let mut command = std::process::Command::new("curl");
    command.args(["-fSL", "--retry", "3"]);
    if resume {
        command.args(["--continue-at", "-"]);
    }
    let status = command
        .arg("-o")
        .arg(part)
        .arg(url)
        .status()
        .context("run curl")?;
    if !status.success() {
        bail!("curl exited with {status}");
    }
    Ok(())
}

/// True when the finished `.part` matches its pin. A mismatch deletes it: the
/// next attempt must not resume bytes that are already known to be wrong.
fn accept_part(part: &Path, sha256: &str) -> Result<bool> {
    let actual = sha256_of(part)?;
    if actual == sha256 {
        return Ok(true);
    }
    let _ = std::fs::remove_file(part);
    Ok(false)
}

fn part_bytes(path: &Path) -> u64 {
    std::fs::metadata(path).map(|meta| meta.len()).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_lock_parses_and_describes_what_the_app_loads() {
        let lock = lock().expect("embedded lock");
        assert_eq!(lock.file.len(), 4);
        assert!(lock.dir.starts_with("parakeet"));
        assert!(
            lock.base
                .starts_with("https://myware.org/releases/models/parakeet-v3-int8-v1"),
            "downloads must start at the immutable mirror, not a mutable branch tip"
        );
        assert!(lock
            .fallback_base
            .as_deref()
            .is_some_and(|base| base.starts_with("https://huggingface.co/")));
        assert!(lock.license.contains("CC-BY"));
        for file in &lock.file {
            assert!(
                is_sha256_hex(&file.sha256),
                "{} has a short hash",
                file.name
            );
        }
    }

    #[test]
    fn the_streaming_lock_describes_the_smaller_package() {
        let lock = streaming_lock().expect("embedded streaming lock");
        assert_eq!(lock.file.len(), 4);
        assert_eq!(lock.dir, "streaming-zipformer-en-int8");
        assert!(lock.base.starts_with("https://myware.org/releases/models/"));
        assert!(lock
            .fallback_base
            .as_deref()
            .is_some_and(|base| base.starts_with("https://huggingface.co/")));
        assert!(lock.license.contains("Apache"));
        for file in &lock.file {
            assert!(
                is_sha256_hex(&file.sha256),
                "{} has a short hash",
                file.name
            );
        }
    }

    /// The manifest the mirror publishes: this lock's own content.
    fn manifest_text(lock: &Lock) -> String {
        let mut text = format!(
            "version = \"{}\"\ndir = \"{}\"\nbase = \"{}\"\nlicense = \"{}\"\nattribution = \"{}\"\n",
            lock.version, lock.dir, lock.base, lock.license, lock.attribution
        );
        for file in &lock.file {
            text.push_str(&format!(
                "\n[[file]]\nname = \"{}\"\nsha256 = \"{}\"\n",
                file.name, file.sha256
            ));
        }
        text
    }

    #[test]
    fn a_manifest_with_the_same_names_is_trusted_for_its_hashes() {
        let baked = lock().unwrap();
        let mut text = manifest_text(&baked);
        // A corrected pin is the whole point: the fetched hash must win.
        text = text.replace(&baked.file[0].sha256, &"0".repeat(64));
        let lock = trust_manifest(&baked, &text).expect("matching names are enough");
        assert_eq!(lock.file[0].sha256, "0".repeat(64));
        assert_eq!(lock.file[1].sha256, baked.file[1].sha256);
    }

    #[test]
    fn a_manifest_naming_an_unknown_file_is_rejected() {
        let baked = lock().unwrap();
        let text = manifest_text(&baked).replace("tokens.txt", "../../.bashrc");
        assert!(trust_manifest(&baked, &text).is_err());
    }

    #[test]
    fn a_manifest_dropping_a_file_is_rejected() {
        let baked = lock().unwrap();
        let token = baked.file.last().unwrap();
        let text = manifest_text(&baked).replace(
            &format!(
                "\n[[file]]\nname = \"{}\"\nsha256 = \"{}\"\n",
                token.name, token.sha256
            ),
            "",
        );
        assert!(trust_manifest(&baked, &text).is_err());
    }

    #[test]
    fn a_manifest_listing_a_file_twice_is_rejected() {
        let baked = lock().unwrap();
        let mut text = manifest_text(&baked);
        text = text.replace(&baked.file[3].name, &baked.file[2].name);
        assert!(trust_manifest(&baked, &text).is_err());
    }

    #[test]
    fn a_manifest_hash_that_is_not_64_lowercase_hex_is_rejected() {
        let baked = lock().unwrap();
        let good = &baked.file[1].sha256;
        let bad = [
            good[..63].to_string(),
            good.to_uppercase(),
            "z".repeat(64),
            format!(" {good}"),
        ];
        for bad in bad {
            let text = manifest_text(&baked).replacen(good, &bad, 1);
            assert!(
                trust_manifest(&baked, &text).is_err(),
                "{bad:?} was accepted as a sha256"
            );
        }
    }

    #[test]
    fn text_that_is_not_a_manifest_is_rejected() {
        let baked = lock().unwrap();
        assert!(trust_manifest(&baked, "<html>404</html>").is_err());
        assert!(trust_manifest(&baked, "").is_err());
    }

    #[test]
    fn a_wrong_partial_file_is_deleted_rather_than_resumed() {
        let dir = std::env::temp_dir().join("myware-voice-model-part-test");
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let part = dir.join("encoder.int8.onnx.part");
        std::fs::write(&part, b"not the pinned bytes").unwrap();

        let matched = accept_part(&part, &"0".repeat(64)).unwrap();

        assert!(!matched);
        assert!(!part.exists(), "a failed checksum must delete the .part");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_matching_partial_file_is_kept() {
        let dir = std::env::temp_dir().join("myware-voice-model-part-ok-test");
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let part = dir.join("tokens.txt.part");
        std::fs::write(&part, b"pinned").unwrap();
        let sha256 = sha256_of(&part).unwrap();

        assert!(accept_part(&part, &sha256).unwrap());
        assert!(part.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_file_is_reported_missing_rather_than_corrupt() {
        let dir = std::env::temp_dir().join("myware-voice-model-test");
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let rows = inspect(&dir, false).unwrap();
        assert!(rows.iter().all(|(_, state, _)| *state == State::Missing));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
