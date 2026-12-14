//! Which tier this copy is entitled to.
//!
//! A licence is a short document with an Ed25519 signature, checked against a
//! public key baked in at build time. Once a licence is installed nothing is
//! fetched and nothing phones home: the app works offline and keeps its mouth
//! shut. The one exception is the redemption that obtains the document in the
//! first place, in [`crate::redeem`]. The price of an offline check is that it is
//! honest rather than enforceable — the free tier is fully useful, and nobody is
//! going to be nagged for having a copy they did not pay for.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};

/// The public half of the store's licence keypair, committed so that a plain
/// `cargo build` produces a binary that can actually grant Pro.
///
/// A public key is not a secret: it ships inside every binary by design, and
/// that is what makes offline verification possible. It is the key that checks
/// the signed documents described in `myware-store`'s `docs/licensing.md`. The
/// private half never appears here — it lives only in the store's
/// `LICENCE_PRIVATE_KEY` secret and mints the documents.
///
/// Rotating this key means shipping a *new* public key in a new build of both
/// apps and revoking the old one in the store. Documents already issued keep
/// verifying offline against the key that signed them and cannot be recalled,
/// which is the one property that makes this different from ordinary config.
pub const LICENCE_PUBKEY_DEFAULT: &str =
    "11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6";

/// The key licences are checked against, compiled in at build time.
///
/// `MYWARE_VOICE_LICENCE_PUBKEY` overrides the committed default, for a build
/// against a rotated key or a key of one's own. With neither set the committed
/// default is used, so the failure mode is a build that verifies real licences
/// rather than one that fails closed for every document.
///
/// It stays an `Option` because [`verify`] takes one and the tests sign with a
/// key of their own. `Option::or` is not const-stable, so the fallback is
/// spelled as a `match`, which is the same value.
pub const PUBLIC_KEY: Option<&str> = match option_env!("MYWARE_VOICE_LICENCE_PUBKEY") {
    Some(key) => Some(key),
    None => Some(LICENCE_PUBKEY_DEFAULT),
};

/// The line between the signed document and its signature.
const SEAM: &str = "---";

/// The app id this token entitles. The store issues one document per app, and
/// a document for another product must not unlock this one.
pub const APP: &str = "voice";

/// The start of the sentence [`verify`] returns for a document issued to another
/// app. Kept as one string so a caller can recognise the failure without
/// restating the wording.
const WRONG_APP_PREFIX: &str = "That token was issued for ";

/// Whether `problem` is the other-app sentence from [`verify`].
pub fn is_app_mismatch(problem: &str) -> bool {
    problem.starts_with(WRONG_APP_PREFIX)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Tier {
    #[default]
    Free,
    Pro,
}

impl Tier {
    pub fn arg(self) -> &'static str {
        match self {
            Tier::Free => "free",
            Tier::Pro => "pro",
        }
    }

    pub fn is_pro(self) -> bool {
        self == Tier::Pro
    }
}

impl core::fmt::Display for Tier {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str(self.arg())
    }
}

/// The signed half of a licence file.
///
/// Unknown keys are ignored rather than refused. A field added by a future store
/// must not invalidate a perpetual token, and the one field that changes what a
/// document means here — `app` — is checked explicitly in [`verify`].
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Claims {
    /// Who it was issued to. Printed, never checked.
    pub subject: String,
    pub tier: Tier,
    /// Unix seconds, for a human reading the file.
    #[serde(default)]
    pub issued: Option<u64>,
    /// The app the document was issued for. Absent in documents written before
    /// this field existed, which are accepted: the only issuer before then was
    /// Voice itself. Present and not [`APP`] is another product's token.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    /// Unix seconds. Absent means no expiry, which is what a perpetual token is.
    #[serde(default)]
    pub expires: Option<u64>,
}

/// What is in force, and why it is not Pro when it is not.
#[derive(Debug, Clone)]
pub struct Entitlement {
    pub tier: Tier,
    pub subject: Option<String>,
    pub expires: Option<u64>,
    /// One sentence for `status` and `doctor`. `None` either because this is Pro
    /// or because there is simply no licence installed and nothing to report.
    pub note: Option<String>,
}

impl Entitlement {
    fn free() -> Self {
        Self {
            tier: Tier::Free,
            subject: None,
            expires: None,
            note: None,
        }
    }

    fn free_because(reason: impl Into<String>) -> Self {
        Self {
            tier: Tier::Free,
            subject: None,
            expires: None,
            note: Some(reason.into()),
        }
    }
}

/// The licence file, named outright by `MYWARE_VOICE_LICENCE` in a test.
pub fn path() -> anyhow::Result<PathBuf> {
    if let Some(path) = crate::compat::var_os("LICENCE") {
        return Ok(PathBuf::from(path));
    }
    crate::dirs::licence_file()
}

/// Read and check the installed licence. Never fails: a problem is a free tier
/// and a sentence explaining it, because nothing about licensing is worth
/// refusing to run over.
pub fn load() -> Entitlement {
    let path = match path() {
        Ok(path) => path,
        Err(error) => return Entitlement::free_because(format!("{error:#}")),
    };
    match std::fs::read_to_string(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Entitlement::free(),
        Err(error) => {
            Entitlement::free_because(format!("could not read {}: {error}", path.display()))
        }
        Ok(text) => match verify(&text, PUBLIC_KEY, now()) {
            Ok(claims) => Entitlement {
                tier: claims.tier,
                subject: Some(claims.subject),
                expires: claims.expires,
                note: None,
            },
            Err(problem) => Entitlement::free_because(problem),
        },
    }
}

/// Check a licence document against a public key.
///
/// The key is an argument rather than the constant so the tests can sign with a
/// key of their own; production passes [`PUBLIC_KEY`].
pub fn verify(text: &str, key: Option<&str>, now: u64) -> Result<Claims, String> {
    let (payload, signature) = split(text)?;
    let Some(key) = key else {
        return Err("this build has no licence key, so no licence can be verified".to_string());
    };
    let key = VerifyingKey::from_bytes(&key_bytes(key)?).map_err(|_| {
        "the built-in licence key is not a valid Ed25519 point; rebuild with the right one"
            .to_string()
    })?;
    let signature = Signature::from_bytes(&signature_bytes(signature)?);
    key.verify_strict(payload.as_bytes(), &signature)
        .map_err(|_| "the signature does not match this document".to_string())?;

    let claims: Claims =
        toml::from_str(payload).map_err(|error| format!("the licence does not parse: {error}"))?;
    if let Some(app) = claims.app.as_deref() {
        if app.trim() != APP {
            let issued_for = match app.trim() {
                "scribe" => "Scribe",
                other => other,
            };
            return Err(format!("{WRONG_APP_PREFIX}{issued_for}, not for Voice."));
        }
    }
    if let Some(expires) = claims.expires {
        if now >= expires {
            return Err(format!(
                "the licence expired on {}",
                crate::log::stamp(expires)
            ));
        }
    }
    Ok(claims)
}

/// Sign a licence. Used by `myware-voice licence sign`, which is how tokens are
/// issued; the key stays on the machine that issues them.
pub fn sign(claims: &Claims, key: &SigningKey) -> String {
    let payload = toml::to_string(claims).expect("a licence payload always serialises");
    let signature = key.sign(payload.as_bytes());
    format!("{payload}{SEAM}\n{}\n", hex::encode(signature.to_bytes()))
}

/// Split a document into the exact bytes that were signed and the signature.
///
/// The payload is taken verbatim rather than re-serialised, so the signature
/// covers what is in the file and a hand-edited field cannot mean something else
/// after a round trip through a parser.
fn split(text: &str) -> Result<(&str, &str), String> {
    let mut offset = 0;
    for line in text.split_inclusive('\n') {
        if line.trim_end() == SEAM {
            return Ok((&text[..offset], &text[offset + line.len()..]));
        }
        offset += line.len();
    }
    Err(format!(
        "the licence has no `{SEAM}` line between the document and its signature"
    ))
}

fn key_bytes(hex_text: &str) -> Result<[u8; 32], String> {
    let bytes = hex::decode(hex_text.trim())
        .map_err(|_| "the built-in licence key is not hex".to_string())?;
    bytes
        .try_into()
        .map_err(|_| "the built-in licence key is not 32 bytes".to_string())
}

fn signature_bytes(hex_text: &str) -> Result<[u8; 64], String> {
    let bytes = hex::decode(hex_text.trim()).map_err(|_| "the signature is not hex".to_string())?;
    bytes
        .try_into()
        .map_err(|_| "the signature is not 64 bytes".to_string())
}

/// Unix seconds, from the same clock the log stamps.
pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

/// A key pair, as the two hex strings an operator has to keep apart.
pub fn keygen() -> (String, String) {
    let key = SigningKey::generate(&mut rand_core::OsRng);
    (
        hex::encode(key.verifying_key().to_bytes()),
        hex::encode(key.to_bytes()),
    )
}

/// Read a signing key from a file holding 64 hex characters.
pub fn read_signing_key(path: &Path) -> anyhow::Result<SigningKey> {
    let text = std::fs::read_to_string(path)?;
    let bytes: [u8; 32] = hex::decode(text.trim())
        .map_err(|_| anyhow::anyhow!("{} is not a hex signing key", path.display()))?
        .try_into()
        .map_err(|_| anyhow::anyhow!("{} is not a 32-byte signing key", path.display()))?;
    Ok(SigningKey::from_bytes(&bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn signing_key() -> SigningKey {
        // Fixed bytes: a test key, never a real one.
        SigningKey::from_bytes(&[7u8; 32])
    }

    fn public_key(key: &SigningKey) -> Option<String> {
        Some(hex::encode(key.verifying_key().to_bytes()))
    }

    fn claims(expires: Option<u64>) -> Claims {
        Claims {
            subject: "someone@example.com".to_string(),
            tier: Tier::Pro,
            app: Some(APP.to_string()),
            issued: Some(1_700_000_000),
            expires,
        }
    }

    fn claims_for(app: Option<&str>, expires: Option<u64>) -> Claims {
        Claims {
            app: app.map(str::to_string),
            ..claims(expires)
        }
    }

    /// Sign a payload the `Claims` struct cannot express, so a document carrying
    /// a field from a future store can be tested.
    fn sign_payload(payload: &str, key: &SigningKey) -> String {
        let signature = key.sign(payload.as_bytes());
        format!("{payload}{SEAM}\n{}\n", hex::encode(signature.to_bytes()))
    }

    #[test]
    fn a_signed_licence_grants_pro() {
        let key = signing_key();
        let text = sign(&claims(None), &key);
        let verified = verify(&text, public_key(&key).as_deref(), 1_800_000_000).expect("verify");
        assert_eq!(verified.tier, Tier::Pro);
        assert_eq!(verified.subject, "someone@example.com");
        assert_eq!(verified.expires, None);
    }

    #[test]
    fn editing_the_document_invalidates_it() {
        let key = signing_key();
        let text = sign(&claims(None), &key).replace("tier = \"pro\"", "tier = \"free\"");
        assert!(
            verify(&text, public_key(&key).as_deref(), 1_800_000_000).is_err(),
            "a hand-edited tier still verified"
        );
    }

    #[test]
    fn an_expired_licence_is_reported_rather_than_honoured() {
        let key = signing_key();
        let text = sign(&claims(Some(1_700_000_000)), &key);
        let error = verify(&text, public_key(&key).as_deref(), 1_700_000_001)
            .expect_err("an expired licence verified");
        assert!(error.contains("expired"), "{error}");
        // And the day before it was fine.
        assert!(verify(&text, public_key(&key).as_deref(), 1_699_999_999).is_ok());
    }

    #[test]
    fn a_licence_for_another_app_is_refused() {
        let key = signing_key();
        let text = sign(&claims_for(Some("scribe"), None), &key);
        let error = verify(&text, public_key(&key).as_deref(), 1_800_000_000)
            .expect_err("a licence issued for scribe unlocked voice");
        assert_eq!(error, "That token was issued for Scribe, not for Voice.");
        // `redeem` uses this to pass the sentence through instead of calling it
        // a failed verification.
        assert!(is_app_mismatch(&error));
    }

    #[test]
    fn a_licence_for_voice_is_accepted() {
        let key = signing_key();
        let text = sign(&claims_for(Some(APP), None), &key);
        let verified = verify(&text, public_key(&key).as_deref(), 1_800_000_000).expect("verify");
        assert_eq!(verified.app.as_deref(), Some(APP));
        assert_eq!(verified.tier, Tier::Pro);
    }

    #[test]
    fn a_licence_without_an_app_still_verifies() {
        let key = signing_key();
        let text = sign(&claims_for(None, None), &key);
        let verified = verify(&text, public_key(&key).as_deref(), 1_800_000_000)
            .expect("an app-less licence was refused");
        assert_eq!(verified.app, None);
    }

    #[test]
    fn the_shape_the_store_emits_verifies() {
        let key = signing_key();
        // Exactly `buildEntitlementPayload` in the store: app after issued, and
        // no `expires`, which is the perpetual document terms.astro promises.
        let payload =
            "subject = \"you@example.com\"\ntier = \"pro\"\nissued = 1794947741\napp = \"voice\"\n";
        let text = sign_payload(payload, &key);
        let claims = verify(&text, public_key(&key).as_deref(), 1_800_000_000)
            .expect("the store's document shape did not verify");
        assert_eq!(claims.subject, "you@example.com");
        assert_eq!(claims.app.as_deref(), Some(APP));
        assert_eq!(claims.expires, None);
    }

    #[test]
    fn the_default_key_is_the_one_published_in_the_store_contract() {
        // myware-store/docs/licensing.md "Key management" publishes this key, and the
        // deployed LICENCE_PRIVATE_KEY was verified to be its private half on
        // 2026-12-14. Rotating the contract key means changing this pin in every app
        // in lockstep — a failure here is drift, not noise.
        assert_eq!(
            LICENCE_PUBKEY_DEFAULT,
            "11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6"
        );
    }

    #[test]
    fn a_field_from_a_future_store_does_not_invalidate_a_licence() {
        let key = signing_key();
        let payload = "subject = \"someone@example.com\"\ntier = \"pro\"\nissued = 1700000000\nfuture = \"value\"\n";
        let text = sign_payload(payload, &key);
        assert!(
            verify(&text, public_key(&key).as_deref(), 1_800_000_000).is_ok(),
            "an unknown field broke forward compatibility"
        );
    }

    #[test]
    fn a_build_without_a_key_grants_nothing() {
        let key = signing_key();
        let text = sign(&claims(None), &key);
        let error = verify(&text, None, 1_800_000_000).expect_err("a keyless build verified");
        assert!(error.contains("no licence key"), "{error}");
    }

    #[test]
    fn a_plain_build_carries_a_licence_key() {
        // The point of the committed default: with no MYWARE_VOICE_LICENCE_PUBKEY
        // in the environment the build still has a key, so a real licence can be
        // verified instead of every document failing closed.
        let key = PUBLIC_KEY.expect("a plain build has no licence key, so Pro cannot be granted");
        assert_eq!(key.len(), 64, "the built-in key is not 64 hex characters");
        let bytes = key_bytes(key).expect("the built-in key is not 64 hex characters");
        VerifyingKey::from_bytes(&bytes).expect("the built-in key is not an Ed25519 point");
        // And the fallback is the committed constant, not something else.
        if option_env!("MYWARE_VOICE_LICENCE_PUBKEY").is_none() {
            assert_eq!(PUBLIC_KEY, Some(LICENCE_PUBKEY_DEFAULT));
        }
    }

    #[test]
    fn a_document_without_a_seam_is_not_a_licence() {
        assert!(verify("subject = \"x\"\n", None, 0).is_err());
    }

    #[test]
    fn the_payload_is_taken_verbatim() {
        let key = signing_key();
        let text = sign(&claims(None), &key);
        let (payload, signature) = split(&text).expect("split");
        // Everything before the seam and nothing else: that is what the signature
        // covers, so a parser cannot be talked into a different meaning.
        assert!(payload.starts_with("subject = "));
        assert!(payload.ends_with('\n'));
        assert_eq!(signature.trim().len(), 128);
    }
}
