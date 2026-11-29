//! The update check: one request, and only when the user asks for it.
//!
//! Contract: `myware-store/docs/decisions/0007-update-policy.md`. There is no
//! scheduled, startup or idle check, no retry and no telemetry. The call happens
//! because the user pressed the item, and its answer is the whole interaction.
//!
//! The install stays the user's act too: a newer version opens `/download` in
//! their own browser. Nothing is fetched, written or run from here.
//!
//! `curl` is the transport for the same reason [`crate::redeem`] uses it, and it
//! is the same helper: one request path, one bounded wait.

use std::cmp::Ordering;

use serde::Deserialize;

use crate::redeem;

/// The version this build reports and the manifest is compared against.
///
/// It is the crate's own version, so a build cannot claim a version its
/// `Cargo.toml` does not name.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// What a newer build is fetched from, by hand.
pub const DOWNLOAD_PAGE: &str = "https://myware.org/download";

/// What the manifest said about Voice.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// This build is the manifest's version or newer.
    Current,
    /// The manifest names a later version.
    Newer { latest: String },
}

impl Outcome {
    /// The one sentence the user sees. Canonical: ADR 0007, "Apps".
    pub fn sentence(&self) -> String {
        match self {
            Outcome::Current => format!("You're on the latest version ({VERSION})."),
            Outcome::Newer { latest } => format!(
                "{latest} is available (you have {VERSION}). Download it from myware.org/download."
            ),
        }
    }

    pub fn is_newer(&self) -> bool {
        matches!(self, Outcome::Newer { .. })
    }
}

#[derive(Debug, Deserialize)]
struct Manifest {
    apps: Apps,
}

#[derive(Debug, Deserialize)]
struct Apps {
    voice: Option<App>,
}

#[derive(Debug, Deserialize)]
struct App {
    version: String,
}

/// Ask myware.org what Voice's current version is.
///
/// The caller decides when this runs; nothing here schedules itself. ADR 0007
/// names `Could not reach myware.org…` as the fetch-failure sentence and says to
/// reuse the canonical transport strings from ADR 0004 where they fit, so a
/// timeout keeps its own sentence (`The store did not answer in time…`) and
/// every other failure — unreachable, or a reply that cannot be read — is the
/// transport sentence.
pub fn check() -> Result<Outcome, String> {
    let url = format!("{}/api/releases", redeem::STORE_URL.trim_end_matches('/'));
    let unreachable = || redeem::TRANSPORT_FAILURE.to_string();
    let (status, body) = redeem::request("GET", &url, None, redeem::TRANSPORT_FAILURE)?;
    if status != 200 {
        return Err(unreachable());
    }
    let manifest: Manifest = serde_json::from_str(&body).map_err(|_| unreachable())?;
    let latest = manifest
        .apps
        .voice
        .map(|app| app.version)
        .filter(|version| !version.trim().is_empty())
        .ok_or_else(unreachable)?;
    let newer = is_newer(&latest).ok_or_else(unreachable)?;
    Ok(if newer {
        Outcome::Newer { latest }
    } else {
        Outcome::Current
    })
}

/// Open the download page in the user's browser. Nothing is downloaded here.
pub fn open_download_page() -> Result<(), String> {
    open(DOWNLOAD_PAGE).map_err(|error| format!("Could not open the download page: {error}"))
}

#[cfg(target_os = "linux")]
fn open(url: &str) -> std::io::Result<()> {
    use std::process::{Command, Stdio};
    Command::new("xdg-open")
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map(|_| ())
}

#[cfg(windows)]
fn open(url: &str) -> std::io::Result<()> {
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    let verb: Vec<u16> = "open\0".encode_utf16().collect();
    let target: Vec<u16> = format!("{url}\0").encode_utf16().collect();
    // ShellExecuteW's return is an HINSTANCE; 32 and below are error codes.
    let result = unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            verb.as_ptr(),
            target.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            1,
        )
    };
    if result as usize <= 32 {
        Err(std::io::Error::new(
            std::io::ErrorKind::Other,
            "the shell refused to open the page",
        ))
    } else {
        Ok(())
    }
}

#[cfg(not(any(target_os = "linux", windows)))]
fn open(_url: &str) -> std::io::Result<()> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "opening a browser is not supported on this platform",
    ))
}

/// Whether `latest` names a later version than this build.
///
/// Dotted numeric parts, missing parts counting as zero, so a manifest entry
/// that is not a plain `MAJOR.MINOR.PATCH` is `None` rather than a guess.
fn is_newer(latest: &str) -> Option<bool> {
    let latest = parts(latest)?;
    let current = parts(VERSION)?;
    let width = latest.len().max(current.len());
    let at = |parts: &[u64], index: usize| parts.get(index).copied().unwrap_or(0);
    for index in 0..width {
        match at(&latest, index).cmp(&at(&current, index)) {
            Ordering::Equal => {}
            Ordering::Greater => return Some(true),
            Ordering::Less => return Some(false),
        }
    }
    Some(false)
}

fn parts(version: &str) -> Option<Vec<u64>> {
    let parts: Option<Vec<u64>> = version
        .trim()
        .split('.')
        .map(|part| part.trim().parse().ok())
        .collect();
    parts.filter(|parts| !parts.is_empty())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_two_sentences_are_the_canonical_ones() {
        assert_eq!(
            Outcome::Current.sentence(),
            format!("You're on the latest version ({VERSION}).")
        );
        assert_eq!(
            Outcome::Newer {
                latest: "0.3.0".to_string()
            }
            .sentence(),
            format!(
                "0.3.0 is available (you have {VERSION}). Download it from myware.org/download."
            )
        );
    }

    #[test]
    fn a_newer_manifest_version_is_recognised() {
        assert_eq!(is_newer("0.3.0"), Some(true));
        assert_eq!(is_newer("1.0.0"), Some(true));
        assert_eq!(is_newer("0.2.1"), Some(true));
        assert_eq!(is_newer("0.2.0"), Some(false));
        assert_eq!(is_newer("0.1.9"), Some(false));
        // Missing trailing parts count as zero.
        assert_eq!(is_newer("0.2"), Some(false));
        assert_eq!(is_newer("0.3"), Some(true));
    }

    #[test]
    fn a_manifest_version_that_is_not_numeric_is_not_guessed() {
        assert_eq!(is_newer(""), None);
        assert_eq!(is_newer("latest"), None);
        assert_eq!(is_newer("0.3.0-beta"), None);
    }
}
