# 0003 — Windows store test: install, free version, admin keys

**Date:** 2026-12-14
**Status:** In progress (Phase 1)
**Affects:** `.gitlab-ci.yml`, `scripts/build-windows.ps1`, `scripts/package-msix.ps1`,
`scripts/make-test-cert.ps1`, `scripts/sign-azure.ps1`, downstream
`myware-store` `scripts/publish-release.mjs` and `releases.json`

This campaign covers 0002's Phases 2–4 seen from the store side: a real user
downloads, installs, runs free, and activates with an admin-generated key.
Purchased keys are a later round.

## Contract — user wording, verbatim

The goal this decision answers:

> I want to do a full test of the store for windows users beginning with myware-voice.  This means that a user can download and install the executable.  Run the free version.  and use an admin generated key (for now, purchased keys to be tested in the future) as of right now, we are blocked by windows code signing in the gitlab pipeline.  I have the output file. how do I attach it for you to analyze?

Diagnosis before any change, verbatim:

> the file is at ~/windows-pipeline.txt give me an explanation of why it is failing beore doing anything

Scope answers of 2026-12-14. Whether this round needs the MSIX package or
whether the portable zip suffices — choice: "MSIX required". The status of the
Azure Trusted Signing account behind the six `AZURE_*` variables, verbatim:

> I set the envirornmental variables on gitlab, but they may not be visible. they were set at the mywareorg group level, but I don't remember where

Pipeline efficiency, verbatim:

> It would also be good if the gitlab runner doens't recompile when it isn't necessary.  Is there a way we can only do code signing if the code hasn't changed?

Confirmed as "both": when the code has not changed, skip everything, and let a
signing-only re-run sign an existing build without recompiling. The literal
reading — "sign only when the code has NOT changed" — is flagged: taken
literally, a changed build would never be re-signed and the signature would not
match the code.

Store download surface, verbatim (2026-12-14):

> website's msix download will need to be updated

Read as: myware.org's Windows download surface must be updated to serve the
signed `voice-windows-x64.msix` from this release — links or buttons, the
store's `releases.json` name + sha256 entries, `publish-release.mjs`'s artefact
list and the worker redeploy. The exact shape is confirmed by recon over
myware-store / myware-ui before any change in those repos.

## What the failing run showed

2026-12-09, MR !1 (`ci/windows-smoke` → `main`, commit `7c70d02e`), hosted
Windows runner `saas-windows-medium-amd64`, log kept at `~/windows-pipeline.txt`:

- Build green: 97+1 unit, 14 integration, 3 settings tests pass (3 ignored,
  needing `MYWARE_VOICE_STREAMING_MODEL_DIR` and `MYWARE_VOICE_SMOKE_WAV`);
  release build 22 m 08 s; `voice-windows-x64.zip` + `.sha256` staged.
- `build-windows.ps1` logged "Azure Trusted Signing not configured (AZURE_…
  unset); shipping the executables unsigned" (log line 1113).
- `package-msix.ps1 -SkipBuild` fell back to `make-test-cert.ps1`, which died at
  `New-SelfSignedCertificate … Access denied. 0x80090010 (NTE_PERM)` (log line
  1125) — an OS key-container denial under the hosted runner's service account,
  not a script bug. Job exit 1; `dist/*.msix` never produced (log line 1148).
- The zip and sidecar uploaded anyway (`artifacts: when: always`).

## The design this failure sits inside

- 0002 decision 3 and `.gitlab-ci.yml`'s provisioning comment agree: the six
  variables are masked and **Protected**, and protected variables inject only on
  protected refs — "merge-request builds sign nothing and only main and tags get
  a production signature". An MR build seeing zero `AZURE_*` variables is
  therefore by design, consistent with the user's "they may not be visible".
- What the run contradicts is 0002's fallback clause ("Merge-request builds fall
  back to the self-signed test certificate"): the fallback cannot run at all on
  the hosted runner, so every MR package build is red today.
- Store artefacts get their production signature from a **tag build** (protected
  `v*` ref) → `sign-azure.ps1` → signed exes + MSIX → manual publish through
  myware-store's `publish-release.mjs` to the `myware-releases` bucket behind
  myware.org `/releases/*` (0002 decision 4).
- Before the first signed build (`.gitlab-ci.yml` lines 78–94): a Trusted
  Signing account and certificate profile (organisation validation takes days to
  weeks), an Entra app with a client secret and the "Artifact Signing Certificate
  Profile Signer" role, the Artifact Signing Client Tools present **per run**
  (`sign-azure.ps1` throws when `Azure.CodeSigning.Dlib.dll` is absent and
  `AZURE_CODESIGN_DLIB` is unset — the hosted VM is fresh every run and nothing
  installs the tools today), and the six masked + Protected variables.
- Unverified from this desk (token is read-only on CI settings, 403): the six
  variables' flags and environment scope at `mywareorg` level; whether the `v*`
  tag pattern is protected (`main` is).

## Where work lands

AGENTS.md: "Work on main … Commit and push to main without being asked once a
change is ready." MR !1 currently holds `scripts/ci-windows-bootstrap.ps1` and
the `build-windows.ps1` / `.gitlab-ci.yml` changes that every Windows build
needs. Resolution: land that content on main (merge !1 or re-land the same
commits), then use an MR or a tag purely as the build trigger, per 0002 ("the
merge request is the gate and a tag is the release"). Flagged: if the gate must
remain the merge request itself, the fixes continue on `ci/windows-smoke`
instead and main waits for that merge.

## Phases (current plan — reshaped 2026-12-14)

1. **R1 — Contract record** — the release-process contract in 0002 and this
   plan (this commit).
2. **R2 — KPG close-out** — licensing.md rotation/pair-check/new-app section in
   myware-store + the scribe AGENTS test-trap note + this record.
3. **R3 — Local Linux gate** — release build + full suite + `doctor`, zero
   GitLab cost.
4. **R4 — Local Windows gate** — on the user's box: `scripts/build-windows.ps1
   -NoSign` (build + full tests), then `doctor` + one dictation round-trip
   where possible.
5. **R5 — Rehearsal + install test on rc3's signed artefacts** — the
   `windows-sign` log (Client Tools install, dlib load, `signtool verify` on 3
   exes + MSIX, publisher `CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc, C=US`
   vs the fixed `identity.json`); then MSIX install + free run on the clean
   box.
6. **R6 — Versioned compile v0.2.0 post-gate** — ONE pipeline (~40 compute
   min).
7. **R7 — P4 licence-key test + store publish chain** — releases.json digests →
   publish-release.mjs → npm run deploy → smoke.

Current phase: **R2** (R1 lands with this commit).

## Progress

- 2026-12-14 — Contract recorded here; MR !1's content merged to main
  (`6620486`), which leaves !1 with an empty diff: build triggers are tags.
  P2/P5 static work landed (`cfc3942`, `7c26c71`, `e7870c2`, `4fd1277`;
  `ci/lint` `valid=true`): the build/sign job split with sign-only retry,
  tag-only `signing-preflight`, per-run Client Tools install, and the test-cert
  fallback dropped (0002 amended). Runtime proof is the first `v*` tag
  pipeline. P1's open item is the variables' flags and `v*` tag protection.

## Known gaps called out

- RESOLVED 2026-12-14 (0002 amendment): the NTE_PERM self-signed fallback is
  gone — MR packages are an honest unsigned packaging smoke, tags require
  signing; the Client Tools install per run (`ci-windows-bootstrap.ps1
  -Signing`); the sign-only path is `build-windows.ps1 -StageOnly` behind the
  build/sign job split.
- `packaging/identity.json` `publisher` must match the Azure certificate
  profile's subject exactly or the install is refused. `bd2f9d3` set it to the
  cert subject byte-for-byte (`CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc,
  C=US` — `S=nc` is lowercase; first suspect if an install still reports a
  Publisher mismatch). Still confirm against `signtool verify /pa /v` on the
  first signed artefact before claiming P3.
- The dlib's .NET prerequisite is ambiguous (Learn says .NET 8; the NuGet page
  for Microsoft.ArtifactSigning.Client 1.0.151 says .NET 10). The bootstrap
  installs .NET 8 per Learn; a tag run shows which one the dlib wants.
- MSI silent install, NuGet SDK extraction, the dlib load and the fresh-VM
  `windows-sign` flow are unproven until the first `v*` tag pipeline. No
  `pwsh` exists on the editing desk, so the PowerShell parse check is open too;
  `.gitlab-ci.yml` passed `ci/lint` (`valid=true`).
- 0002 Phase 3 items — the Windows integration suite (most tests still
  `#[cfg(unix)]`) stays P3/P4 terrain. The other three are resolved at HEAD:
  stale cue line and `/proc`-only RSS in `src/main.rs` (`d34299b`,
  2026-12-08), UIPI elevated targets in `src/inject/windows.rs` (`0992741` +
  `d34299b`); the stale README notification note was corrected in `11423ab`.
- Residual UIPI gaps, kept visible: the elevation query fails **open** (returns
  "not elevated") whenever `OpenProcess`/`OpenProcessToken` is denied
  (`src/inject/windows.rs:130-139`), and the refusal also fires when the daemon
  itself is elevated. Neither is verifiable on Linux — Windows has only been
  compiled and type-checked, never run.

## Session record — 2026-12-14 (release mechanics + P4 recon)

Appended while `v0.2.0-rc3` (pipeline 3198249403) queued behind rc2. Facts
reconciled against source at the cited paths; nothing below has been exercised
at runtime.

### P4 licence-key runbook (annex)

Admin side (myware-store):

- Mint path: https://myware.org/admin → /admin/keys → "Issue a key manually"
  (`src/admin.ts:2583-2592`), which POSTs `/keys/manual` (`admin.ts:3501`).
- The key is `MYWR-XXXX-XXXX-XXXX-XXXX`, 16 random characters from an
  unambiguous alphabet (`src/pricing.ts:10-16`).
- Issuance writes a $0 order with `status='manual'` (`admin.ts:3532`); the
  token is emailed best-effort at issue time (`admin.ts:3562-3563`) — delivery
  never throws, so a mail outage cannot fail issuance.
- The full key is re-displayable at /admin/orders/:id via "Show keys again"
  (`admin.ts:3190-3237`), which prints "No email delivery is configured. Copy
  the key and send it yourself." (`admin.ts:3233`).
- The panel is gated by a Cloudflare Access JWT, or a loopback-only
  `ADMIN_DEV_TOKEN` (`admin.ts:60-87`).

Tester side (myware-voice):

- `myware-voice licence install --key MYWR-… --email you@example.com`, or
  `--file ./licence` (`src/main.rs:399-402`; the `--file` branch is
  `main.rs:389-397`).
- Redemption POSTs `{key, app:"voice", email}` to `{STORE_URL}/api/redeem`
  (`src/redeem.rs:160-173`; `STORE_URL` defaults to https://myware.org,
  `redeem.rs:26-29`).
- The returned document is verified against the baked-in public key before it
  is written (`redeem.rs:114-122`).
- It lands at `%LOCALAPPDATA%\myware-voice\licence` on Windows
  (`src/dirs.rs:231-233`; the data dir resolves via `LOCALAPPDATA`,
  `dirs.rs:137-145`).
- The daemon hot-reloads the licence when the file stamp changes
  (`src/daemon.rs:1367-1393`). The settings window's Pro section offers the
  same redemption (`settings/src/main.rs:1004-1035`, `Message::UnlockPro`
  `:529-549`).

Behaviour contract (myware-voice):

- Free tier is fully functional, no nag (`src/licence.rs:6-9`).
- The only Pro feature is word-by-word streaming (`src/daemon.rs:537-539`,
  `stream_online && tier.is_pro()`); non-Pro streaming falls back to phrase
  chunks (`daemon.rs:593-595`).
- The offline check is honest, not enforceable (`licence.rs:7-9`).
- Store tokens are perpetual: `expires` exists Rust-side only, and its absence
  means no expiry (`licence.rs:110-112`).
- `app`, when present, must be `"voice"` (`licence.rs:198-206`); `subject` and
  `issued` are printed/kept but never checked (`licence.rs:99-104`).
- No revocation or machine binding. `entitlements.revoked_at` only blocks
  future redemptions (myware-store `src/worker.ts:587-605`).

Highest-risk unknown — RESOLVED 2026-12-14 (see "Keypair verification —
completed PASS" below): the deployed Worker secret `LICENCE_PRIVATE_KEY` is the
private half of the public key baked at `src/licence.rs:30-31` (`11a1ac63…`) and
`.gitlab-ci.yml:244` — one live signature verified against public material only
(Ed25519 unforgeability). The live /api/redeem round trip is now proven at
runtime (it ran and returned a well-formed document). Remaining untested on a
real machine: the Windows app's own install/verify path and `install_file`
(`redeem.rs:140-158`).

Suggested runbook: step 0 (pair check) — done 2026-12-14, PASS, see record
below → admin mints a key → tester installs
https://myware.org/releases/voice-windows-x64.msix → `myware-voice model
download` (the model is not bundled) → prove the free tier works → `licence
install --key … --email …` → verify the licence file is written and `licence
show`/`doctor` report Pro → Pro check: word-by-word streaming (needs `model
download --streaming`, the zipformer).

### Keypair verification — completed PASS (2026-12-14)

Contract (verbatim):

> we need to ensure these keys are indeed a pair.  but this is a sensitive security operation

The risk tested: the deployed Worker secret `LICENCE_PRIVATE_KEY` might not
derive the public key baked into the binaries
(`11a1ac6317afb8a5fbb53d47933a24b7dac94138b9b76b662ddfd479d6040cb6`,
`myware-voice/src/licence.rs:30-31`), in which case every redemption would fail
client-side with `SIGNATURE_VERIFY_FAILED` (`redeem.rs:114-122`).

Method — a "zero-knowledge round trip", chosen because Worker secrets are
write-only (nobody can read the private key back), so the only honest proof is
one real signature through the production code path, checked with public
material only:

1. Admin minted a throwaway key at /admin/keys (email
   `keypair-check@myware.test`, `Uses=1`, reason "keypair verification");
   synthetic address — `.test` is an undeliverable reserved TLD and `subject`
   is never checked at runtime.
2. One live round trip: `POST https://myware.org/api/redeem` with `{key,
   app:"voice", email:"keypair-check@myware.test"}` → response shape
   `{"document": …, "app":"voice", "subject":…, "usesRemaining":0}`; the
   document field carries `subject` = "keypair-check@myware.test" / `tier` =
   "pro" / `issued` = 1797277384 / `app` = "voice", then `---`, then a 128-hex
   Ed25519 signature.
3. The signature verified against the baked public key with
   `/tmp/opencode/verify-pair.mjs` (Node crypto, public material only),
   replicating the split semantics of `licence.rs:231-242` (payload = verbatim
   bytes before the `---` seam line, trailing newline included).

Verification evidence (all PASS, exit 0): the published-vector self-test
(`docs/licensing.md` worked example, test keypair `8fbaddf6…`) verifies; the
negative control — stripping the payload's trailing newline fails — holds for
both the vector and the live document; live invariants (128 lowercase hex
signature, 85-byte payload byte-identical to the expected construction) hold;
the LIVE signature verifies against `11a1ac63…`.

Conclusion: the deployed `LICENCE_PRIVATE_KEY` IS the private half of
`11a1ac63…` (Ed25519 unforgeability). Cost: one spent key use + one $0
order/entitlement row; the private key was never handled by anyone.

### KPG cross-repo record — "ensure this applies to all repositories" (2026-12-14)

The campaign's cross-repo keypin work. The driving quote lives in
myware-store/docs/licensing.md (reference there, not duplicated here).

- Scribe bakes the byte-identical key:
  `myware-scribe/core/src/license.rs:41-42` `LICENCE_PUBKEY_DEFAULT`; override
  `MYWARE_SCRIBE_LICENCE_PUBKEY` at `:76-82`, blank = const panic. Measured
  2026-12-14 — no divergence anywhere. Four in-repo copies exist:
  `core/src/license.rs:42` (authority), `scripts/build-windows.ps1:507`
  (log-only), `scripts/build-linux.sh:38`, `.gitlab-ci.yml:111`.
- Gap closed by literal key-pin tests:
  - `myware-voice/src/licence.rs:399-410` (commit `4592a9a`,
    `the_default_key_is_the_one_published_in_the_store_contract`).
  - the `myware-scribe` twin (commit `0678545` on `dev`, unmerged — merging
    needs user approval per its AGENTS.md).
  - `myware-store/test/licence-shipping-key.test.ts` +
    `scripts/licence-verify.mjs` (commit `d57260d`, unpushed).
- Validation trap: in myware-scribe, `cargo test <filter>` false-passes because
  `default-members = ["gui"]` (0 tests run, exit 0) — always pass
  `-p myware-scribe-core`.

### rc-tag timeline

- v0.2.0-rc1 → signing-preflight FAILED in 8 s; all six `AZURE_*` unset
  (protected+masked variables inject only on protected refs; the gate worked as
  designed, zero build burn). Cause: `v*` was not a protected tag.
- Protected tags are project-scoped — no group-level equivalent, branches only
  — so each signing project needs its own `v*` (myware-voice and myware-scribe
  have them now; myware-store/myware-ui don't sign).
- DELETE-TRAP: `git push origin :v0.2.0-rc1` is rejected on GitLab ("You can
  only delete protected tags using the web interface") but the same push
  SUCCEEDED on the GitHub mirror first — parity broke (rc1 missing on the
  GitHub mirror only).
- v0.2.0-rc2 → preflight GREEN in 16 s, all six set (definitive runtime proof
  the protected variables inject on a protected `v*` ref).
- Publisher fix `bd2f9d3` set `packaging/identity.json` publisher to the cert
  subject `CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc, C=US` (byte-for-byte
  — `S=nc` lowercase; first suspect if an install still reports a Publisher
  mismatch).
- v0.2.0-rc3 minted on `bd2f9d3` → pipeline 3198249403, queued on the shared
  `windows-build` resource_group behind rc2.

### Zombie-cancel quirk (ops note)

Canceling a running Windows job mid-compile left the process tree alive — the
job sat `canceling` while still building (~22 wasted compute minutes); the
runner never delivered the kill. No force-cancel exists, and job-level API
cancels 403 for non-member tokens. Lesson: a cancel of a running Windows job is
not instant — budget the full job duration before retrying.

### Compute-minutes note

GitLab SaaS Windows medium cost factor = 1× (Beta) (macOS 6–12×; Linux small
1×); usage = job duration/60 × cost factor. The Free tier is 400 compute
minutes/month per top-level namespace, resets the 1st; purchased packs are
consumed after the monthly quota. Group mywareorg measured:
`shared_runners_minutes_limit` 400, `extra_shared_runners_minutes_limit` 1000.
December spend so far ≈90 of 400 including the zombie (estimate). Usage UI
(token can't read it): https://gitlab.com/groups/mywareorg/-/usage_quotas.

One fix→tag→build loop ≈ 38–40 compute minutes (≈22 min Windows compile + ≈4
min sign + ≈12 min Linux) ≈ 10% of the 400-minute monthly quota.
`signing-preflight` fails in a stage before `build`, which skips BOTH builds
(measured on rc1: `linux-build` + `windows-build` `skipped`, total cost 16 s), so
config-mistake tags are cheap. The rc2 zombie cancel wasted ≈22 min (already
recorded above). Q3 ("it is urgent we don't do this") is the driver for the
R-phase local gate: runners see one versioned compile, not iteration.
