//! The one network call a licence acquisition makes.
//!
//! A key is redeemed for Voice at the MyWare store once. The signed document that
//! comes back is checked with the baked-in public key and written to the file;
//! from then on verification is offline. There is deliberately no retry, no
//! polling and no later call home: a buyer who has unlocked Pro is finished with
//! the network for good.
//!
//! `curl` is the transport for the same reason [`crate::model`] and
//! [`crate::ollama`] use it: a small request does not justify a TLS stack in the
//! binary, and the timeout and error behaviour are known.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use serde::Deserialize;

use crate::licence;

/// Where keys are redeemed.
///
/// A build sets `MYWARE_STORE_URL` only for a mirror or a test; a release uses
/// the public store. This is not a runtime flag: a buyer should never have to
/// know it exists.
pub const STORE_URL: &str = match option_env!("MYWARE_STORE_URL") {
    Some(url) => url,
    None => "https://myware.org",
};

/// Canonical buyer-facing strings for redemption.
///
/// Source of truth: `myware-store/docs/decisions/0008-the-word-is-token.md` and
/// the canonical table in `0004-app-contract.md` as amended by it. Scribe renders
/// the same table, so a change here is a contract change and belongs in the ADR
/// first. Do not reword, and do not add or drop a full stop: the CLI and the
/// settings window both show these exact bytes.
pub const EMPTY_KEY_AND_EMAIL: &str = "Enter both the token and the checkout email.";
pub const EMPTY_KEY: &str = "Enter the token from your purchase email.";
pub const EMPTY_EMAIL: &str = "Enter the email you used at checkout.";
pub const MALFORMED_KEY: &str = "That does not look like a MyWare token. Check it and try again.";
pub const MALFORMED_EMAIL: &str = "That email address is not valid.";
pub const UNKNOWN_KEY: &str =
    "That token was not recognised. Check the token in your purchase email and try again.";
pub const REVOKED: &str =
    "That token has been revoked. Contact support if you did not ask for this.";
pub const EXHAUSTED: &str = "That token has no unlocks left. Each app needs its own unlock; \
                              another pack is at myware.org/pricing.";
pub const STORE_UNCONFIGURED: &str = "The MyWare store cannot issue tokens right now. Try again \
                                       later, or contact support.";
pub const RATE_LIMITED: &str = "Too many attempts. Wait a minute and try again.";
pub const TRANSPORT_FAILURE: &str =
    "Could not reach myware.org. Check your connection and try again.";
pub const TIMEOUT: &str = "The store did not answer in time. Check your connection and try again.";
pub const UNREADABLE_REPLY: &str = "myware.org sent an unreadable reply. Try again later.";
pub const SIGNATURE_VERIFY_FAILED: &str =
    "The token could not be verified. Update the app and try again.";

/// Seconds curl waits for the store to accept a connection.
const CONNECT_TIMEOUT: &str = "10";
/// Seconds curl waits for the whole request, body included.
const TOTAL_TIMEOUT: &str = "30";

/// What an unlock left behind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Installed {
    /// Where the document was written.
    pub path: PathBuf,
    /// The email the licence names, when the store or the document supplied it.
    pub subject: Option<String>,
    /// Unlocks left on the key after this redemption, when the store says.
    pub uses_remaining: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct RedeemReply {
    document: Option<String>,
    subject: Option<String>,
    #[serde(rename = "usesRemaining")]
    uses_remaining: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct ErrorReply {
    error: Option<String>,
}

/// Redeem `key` for Voice and install the document it returns.
///
/// The user sees the error sentence, so every failure has to be something they
/// can act on. The key is written to curl's stdin rather than its arguments: an
/// argument is visible in a process list for as long as curl runs.
pub fn install(key: &str, email: &str) -> Result<Installed, String> {
    let key = key.trim();
    let email = email.trim();
    if key.is_empty() && email.is_empty() {
        return Err(EMPTY_KEY_AND_EMAIL.to_string());
    }
    if key.is_empty() {
        return Err(EMPTY_KEY.to_string());
    }
    if email.is_empty() {
        return Err(EMPTY_EMAIL.to_string());
    }

    let reply = redeem(key, email)?;
    let document = reply
        .document
        .filter(|document| !document.trim().is_empty())
        .ok_or_else(|| "That token did not unlock Pro.".to_string())?;

    // Before writing: a document for another app, or one this build cannot
    // check, must not replace a working licence file.
    if licence::PUBLIC_KEY.is_some() {
        licence::verify(&document, licence::PUBLIC_KEY, licence::now()).map_err(|problem| {
            if licence::is_app_mismatch(&problem) {
                problem
            } else {
                SIGNATURE_VERIFY_FAILED.to_string()
            }
        })?;
    }

    let path = licence::path().map_err(|error| {
        format!("The licence was issued but its file location could not be resolved: {error:#}")
    })?;
    write_document(&path, &document)?;
    Ok(Installed {
        path,
        subject: reply.subject,
        uses_remaining: reply.uses_remaining,
    })
}

/// Install a document that was already obtained, without any network call.
///
/// A document is checked against the baked-in key when this build has one. A
/// build without a key cannot check it and says so by accepting it unchanged:
/// that is a development build, which grants nothing either way.
pub fn install_file(source: &Path) -> Result<Installed, String> {
    let text = std::fs::read_to_string(source)
        .map_err(|error| format!("Could not read {}: {error}", source.display()))?;
    let subject = if licence::PUBLIC_KEY.is_some() {
        let claims = licence::verify(&text, licence::PUBLIC_KEY, licence::now())
            .map_err(|problem| format!("That file is not a usable Voice licence: {problem}."))?;
        Some(claims.subject)
    } else {
        None
    };
    let path = licence::path()
        .map_err(|error| format!("The licence file location could not be resolved: {error:#}"))?;
    write_document(&path, &text)?;
    Ok(Installed {
        path,
        subject,
        uses_remaining: None,
    })
}

fn redeem(key: &str, email: &str) -> Result<RedeemReply, String> {
    let body = serde_json::json!({
        "key": key,
        "app": licence::APP,
        "email": email,
    })
    .to_string();
    let url = format!("{}/api/redeem", STORE_URL.trim_end_matches('/'));
    let (status, body) = post(&url, &body)?;
    if status != 200 {
        return Err(refusal(status, &body));
    }
    serde_json::from_str(&body).map_err(|_| UNREADABLE_REPLY.to_string())
}

/// One POST, with a bounded wait. No redirect following: the redeem endpoint is
/// not expected to move, and a redirect would send the key somewhere unintended.
fn post(url: &str, body: &str) -> Result<(u16, String), String> {
    request(
        "POST",
        url,
        Some(body),
        "Could not unlock: curl is not installed. Install curl and try again.",
    )
}

/// The one request path in the binary, shared with [`crate::update`].
///
/// `curl` is the transport for the reason the module doc gives. The bounded
/// timeout and the error sentences stay here so a caller cannot invent a second
/// set. `body` is written to curl's stdin rather than its arguments: an argument
/// is visible in a process list for as long as curl runs.
pub(crate) fn request(
    method: &str,
    url: &str,
    body: Option<&str>,
    missing_curl: &str,
) -> Result<(u16, String), String> {
    let mut command = crate::console::silent_command("curl");
    command.args([
        "--silent",
        "--show-error",
        "--connect-timeout",
        CONNECT_TIMEOUT,
        "--max-time",
        TOTAL_TIMEOUT,
        "--request",
        method,
    ]);
    if body.is_some() {
        command.args([
            "--header",
            "Content-Type: application/json",
            "--data-binary",
            "@-",
        ]);
    }
    command
        .args(["--write-out", "\n%{http_code}", url])
        .stdin(if body.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = command.spawn().map_err(|error| match error.kind() {
        std::io::ErrorKind::NotFound => missing_curl.to_string(),
        _ => unreachable_store(),
    })?;

    if let Some(body) = body {
        let mut stdin = child.stdin.take().ok_or_else(unreachable_store)?;
        if stdin.write_all(body.as_bytes()).is_err() {
            let _ = child.kill();
            let _ = child.wait();
            return Err(unreachable_store());
        }
        drop(stdin);
    }

    let output = child.wait_with_output().map_err(|_| unreachable_store())?;
    if !output.status.success() {
        return Err(if output.status.code() == Some(28) {
            TIMEOUT.to_string()
        } else {
            unreachable_store()
        });
    }

    let text = String::from_utf8_lossy(&output.stdout);
    let (body, code) = text
        .rsplit_once('\n')
        .ok_or_else(|| UNREADABLE_REPLY.to_string())?;
    let status = code
        .trim()
        .parse::<u16>()
        .map_err(|_| UNREADABLE_REPLY.to_string())?;
    Ok((status, body.to_string()))
}

fn unreachable_store() -> String {
    TRANSPORT_FAILURE.to_string()
}

/// Turn an HTTP refusal into a sentence the buyer can act on. Every sentence is
/// canonical (see the constants above); the server's own `error` is read only to
/// tell a malformed email apart from a malformed key, because the store reports
/// both as 400.
fn refusal(status: u16, body: &str) -> String {
    let server = serde_json::from_str::<ErrorReply>(body)
        .ok()
        .and_then(|reply| reply.error)
        .unwrap_or_default();
    match status {
        400 => {
            if server.to_ascii_lowercase().contains("email") {
                MALFORMED_EMAIL.to_string()
            } else {
                MALFORMED_KEY.to_string()
            }
        }
        403 => REVOKED.to_string(),
        404 => UNKNOWN_KEY.to_string(),
        409 => EXHAUSTED.to_string(),
        429 => RATE_LIMITED.to_string(),
        503 => STORE_UNCONFIGURED.to_string(),
        _ if (500..600).contains(&status) => {
            format!("The MyWare store had a problem ({status}). Try again later.")
        }
        _ => {
            "myware.org rejected the request. Check the token and email and try again.".to_string()
        }
    }
}

fn write_document(path: &Path, document: &str) -> Result<(), String> {
    let save_failed = |error: std::io::Error| {
        format!(
            "The licence was issued but could not be saved to {}: {error}. Run the same command \
             again to save it; the same token and email return the same document.",
            path.display()
        )
    };
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|error| {
            format!(
                "The licence could not be saved: cannot create {}: {error}",
                dir.display()
            )
        })?;
    }
    let mut text = document.to_string();
    // The signature line is followed by a newline in every document the store
    // issues. Keeping that shape means a document written here is identical to
    // one written by `licence sign`.
    if !text.ends_with('\n') {
        text.push('\n');
    }
    // Staged beside the target and renamed into place: the same-directory
    // rename is atomic, so the daemon's stamp poll never reads a half-written
    // document and a crash mid-write leaves the old licence, not a truncated
    // one.
    let mut staged = path.as_os_str().to_owned();
    staged.push(".tmp");
    let staged = std::path::PathBuf::from(staged);
    std::fs::write(&staged, text).map_err(&save_failed)?;
    std::fs::rename(&staged, path).map_err(&save_failed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_refusal_names_what_the_buyer_can_do() {
        let cases = [
            (403, "revoked"),
            (404, "not recognised"),
            (409, "no unlocks left"),
            (429, "Wait a minute"),
            (503, "cannot issue tokens"),
            (500, "problem (500)"),
        ];
        for (status, needle) in cases {
            let sentence = refusal(status, "");
            assert!(sentence.contains(needle), "{status}: {sentence}");
        }
    }

    #[test]
    fn a_validation_error_is_told_apart_by_field() {
        // The store reports both as 400 and names the field in `error`; the
        // canonical table has one sentence for each.
        assert_eq!(
            refusal(400, r#"{"error":"invalid email"}"#),
            MALFORMED_EMAIL
        );
        assert_eq!(
            refusal(400, r#"{"error":"invalid key format"}"#),
            MALFORMED_KEY
        );
    }

    #[test]
    fn the_licence_file_lands_whole_and_leaves_no_staging_file() {
        let dir =
            std::env::temp_dir().join(format!("myware-voice-redeem-write-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("dir");
        let path = dir.join("licence");
        write_document(&path, "subject = \"x\"\ntier = \"pro\"\n---\n00\n").expect("write");
        assert_eq!(
            std::fs::read_to_string(&path).expect("read"),
            "subject = \"x\"\ntier = \"pro\"\n---\n00\n"
        );
        let mut staged = path.as_os_str().to_owned();
        staged.push(".tmp");
        assert!(
            !std::path::PathBuf::from(staged).exists(),
            "the staging file was left behind"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_key_or_email_is_caught_before_any_request() {
        assert_eq!(install("", "").unwrap_err(), EMPTY_KEY_AND_EMAIL);
        assert_eq!(install("", "you@example.com").unwrap_err(), EMPTY_KEY);
        assert_eq!(
            install("MYWR-0000-0000-0000-0000", "").unwrap_err(),
            EMPTY_EMAIL
        );
    }
}
