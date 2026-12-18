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
6. **R6 — Versioned compile v0.2.0 post-gate** — ONE pipeline (~65 compute
   min).
7. **R7 — P4 licence-key test + store publish chain** — releases.json digests →
   publish-release.mjs → npm run deploy → smoke.

Current phase: **R5 in progress** (R1-R4 closed; R5's sign-chain proof DONE
2026-12-15 via the repair loop's Run 9 -- only the clean-box install test is
left in R5; R6 = versioned compile; R7 = P4 + publish).

## Progress

- 2026-12-14 — Contract recorded here; MR !1's content merged to main
  (`6620486`), which leaves !1 with an empty diff: build triggers are tags.
  P2/P5 static work landed (`cfc3942`, `7c26c71`, `e7870c2`, `4fd1277`;
  `ci/lint` `valid=true`): the build/sign job split with sign-only retry,
  tag-only `signing-preflight`, per-run Client Tools install, and the test-cert
  fallback dropped (0002 amended). Runtime proof is the first `v*` tag
  pipeline. P1's open item is the variables' flags and `v*` tag protection.
- 2026-12-18 — Clean-box fallout: "myware-voice on windows installed with msix
  cannot find parkeet model" is diagnosed and fixed as decision 0004 (AppData
  write virtualization off in the manifest, `LocalCache` adoption,
  `myware-voice` execution alias). The remaining R5 item is the retest on the
  clean box.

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
- RESOLVED (Run 3 probe) — the dlib's .NET prerequisite ambiguity is moot on
  this fleet: `dotnet --list-runtimes` shows 3.1.32, 8.0.33, 9.0.22 and
  10.0.16 side by side, so either prerequisite is satisfied.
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

## Amendment — 2026-12-15: model install UX (auto-download on first run)

Motivation, verbatim:

> from an end user standpoint. what does the model install experience look
> like/behave as? Do they download the .msix, double click, and it installs the
> models in the application? The reason I ask is that here we are using
> commandline commands to install the model. I want to make sure the end user
> experience is "clean"

The question asked (2026-12-15), verbatim: "How should first-run model install
work for end users?" The answer chosen, verbatim:

> Auto-download on first run with a status bar indicating download progress

What it replaces: the CLI-only model step. Today the flow is install MSIX ->
first launch -> notification "MyWare Voice has no model" naming
`myware-voice model download` (src/daemon.rs:1703, README:349) -> the user must
open a terminal. The settings window only displays state
(settings/src/main.rs:999) and has no download action.

Design shape:

1. The daemon owns the download (it owns the model): when the model is absent
   at startup it downloads automatically via `model::download` (resumable,
   checksummed, 640 MB) on a worker thread, instead of only notifying.
2. Progress is published for display: the settings window gains a status bar
   ("Downloading model -- 42%") driven by that state, and its `Model:` line
   flips to Present when done.
3. Failure UX: the existing "MyWare Voice has no model" notification returns
   on failure, the download retries on the next daemon start (resumable), and
   `myware-voice model download` stays as the manual path; `doctor` keeps
   naming it.
4. Out of scope: the streaming (word-by-word, Pro) model keeps its existing
   flow; bundling stays impossible per 0001 (models are never redistributed).

Sequencing: this changes the shipped binary, so it lands BEFORE R6 and the
gate policy applies -- a local pre-version compile + full suite + smoke on the
Windows box, the smoke now exercising the auto-download and one dictation
round-trip (which also closes R4's residual). rc3's rehearsal artefacts stay
valid as the sign-chain proof (Run 9); the release artefacts come from R6.

Cross-repo extension (user wording, verbatim, 2026-12-15):

> This should also be the behavior for scribe. The user should not have to
> interact with the app additionally by pressing a button to install

So the same auto-download-with-progress behavior is required in myware-scribe,
and the rule sharpens for BOTH apps: no button may be REQUIRED of the user --
the happy path is zero-touch, and fallbacks (the CLI, a manual retry) may only
exist beside it.

## Amendment — 2026-12-15: shared group CI (myware-ci) for the signing chain

Question asked, verbatim:

> scribe also needs to implement the signing portion of the pipeline if it
> hasn't been done already. Is there a way we can generalize this for the group
> rather than application by application?

Option chosen, verbatim: "A: shared repo + include (Recommended)".

Shape: a public `mywareorg/myware-ci` repo holds `templates/windows-ci.yml`
(`spec:inputs`: app name, stage glob, msix-or-not, scripts ref) and the
generic scripts -- `sign-azure.ps1` (the SafeSign-PE + psign-MSIX engine with
its pins and verify), `ci-windows-bootstrap.ps1`, and a parameterized
`ci-sign-repair-fetch.ps1` (stage glob instead of the voice-hardcoded path).
Consumers `include: {project: mywareorg/myware-ci, ref: v1, file:
/templates/windows-ci.yml}` and fetch the scripts at the same pinned ref into
their `scripts/` at job time, so existing call sites keep working unchanged;
app-owned files (build-windows.ps1, make-msix.ps1) stay per repo. A CI/CD
component can wrap the same template later without rework.

Scribe's signing state at decision time (measured): the pre-campaign vintage --
one monolithic windows-build job (so a signing retry recompiles), the broken
dlib engine, the NTE_PERM-dead make-test-cert fallback, and the missing
`dist/*.msix` artefact. Its migration is the first consumer application of
myware-ci, and it waits for the scribe model-UX lane to land (two writers must
not share the tree).

Manual step (user): create the empty PUBLIC repo `mywareorg/myware-ci` on
GitLab -- the desk token cannot create projects.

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
- v0.2.0-rc3 run (pipeline 3198249403, tag @ `bd2f9d3`): signing-preflight 12 s
  green; windows-build **success 43.6 min** (release compile 19m34s, 20 artefact
  files staged, "signing skipped (-NoSign)"); linux-build success 15.0 min;
  windows-sign **FAILED 6.3 min** at `scripts/sign-azure.ps1:91` — the idempotence
  guard ran `signtool verify /pa` on the UNSIGNED stage; signtool's expected
  "SignTool Error: No signature found." on stderr was wrapped into a terminating
  `NativeCommandError` by Windows PowerShell 5.1 (redirected native stderr +
  `$ErrorActionPreference='Stop'`) and aborted before Azure was contacted. Fix
  `af955fe` (localized `Continue` around native calls across 7 scripts).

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

CORRECTION (supersedes the "38–40 min" figure above, which measured only the
compile): one full tag attempt ≈ **65 compute minutes** (0.2 preflight + 43.6
windows-build + 15.0 linux-build + 6.3 windows-sign) ≈ **16% of the 400-minute
monthly quota**. `signing-preflight` fails in a stage before `build`, which skips
BOTH builds (measured on rc1: `linux-build` + `windows-build` `skipped`, total
cost 16 s), so config-mistake tags are cheap. The rc2 zombie cancel wasted ≈22
min (already recorded above). Local-first iteration is the cost control: the
Surface compiles the release in 6m19s for zero GitLab minutes; the repair-loop
iteration ≈ 6.3 min. Q3 ("it is urgent we don't do this") is the driver for the
R-phase local gate: runners see one versioned compile, not iteration.

### R4 — local Windows gate (2026-12-14, user's Surface)

Tree at `2a3e9dc`; evidence committed as `dd71d4e` + `73ace36`. Tests 7/7
`test result: ok` — 98+1+14+3 = **116 passed, 0 failed, 3 ignored**
(model-gated), exact CI-Windows parity. Debug 3m30s + **release 6m19s**.
`doctor` green (sherpa DLL staged beside exe, WASAPI, licence free,
`cue player built in (PlaySoundW)`). Residual: the dictation round-trip awaits
`myware-voice model download` (~640 MB).

### windows-sign repair job (the standing mechanism — all signing stays on GitLab)

Signs an EXISTING `windows-build` stage without recompiling. Designed after
measuring the walls: `needs:project` is **Tier: Premium, Ultimate**
(docs.gitlab.com/ci/yaml) and mywareorg is Free (`shared_runners_minutes_limit
400`); anonymous ref-name artefact fetch
(`/jobs/artifacts/<ref>/download?job=`) returns **404**; cross-pipeline fetch
with `CI_JOB_TOKEN` is Premium-only; the **per-job-id** endpoint
(`/jobs/<id>/artifacts`) is anonymous and proven (job 18966535354 → 302→200,
15,902,259 bytes, 20 entries). Gated on **pipeline inputs** (`spec:inputs`:
`sign_repair_job_id`, `sign_repair_ref`) because the Run-pipeline form on
GitLab.com 19.x exposes Inputs, not free variables — a variable-gated job
produced "Pipeline cannot be run. The resulting pipeline would have been
empty". Commits: `c797b88` (job + PS trap fixes), `0828b89` (job-id fetch),
`fd86950` (spec:inputs gate). Trigger: Run pipeline on `main` with the two
inputs (~6 min); a job Retry re-runs the OLD SHA — always a new pipeline after
a fix.

### Repair iterations (the cheap loop working as designed, ≈6.3 min each incl. ~3.5 min VM spin)

- Run 1 — mechanism proven (inputs ✓, fetch ✓, "signing prerequisites ready" ✓:
  SDK signtool, .NET 8 (resolving the earlier .NET 8-vs-10 ambiguity), Client
  Tools MSI, dlib located) then died at `sign-azure.ps1:166`: the dlib metadata
  template
  `{"Endpoint":"{0}","CodeSigningAccountName":"{1}","CertificateProfileName":"{2}"}`
  used as a `-f` composite format string — unescaped outer braces →
  `FormatError` every run (previously unreachable). Fix `44ce90e` (doubled
  `{{`/`}}`, byte-identical output to the `/dmdf` metadata file).
- Run 2 — the mechanism held (metadata fix `44ce90e` ✓, stage fetch ✓,
  bootstrap ✓: SDK signtool 10.0.26100.0 x64, .NET 8, Client Tools + dlib
  located) and the run died at the first real Azure call: `signtool sign`
  failed 3/3 with `SignTool Error: Access is denied.` (`sign-azure.ps1:183`).
  Diagnosis: that text is ERROR_ACCESS_DENIED/E_ACCESSDENIED rendered from the
  dlib's failure HRESULT — the same shape as the unresolved public reports
  (learn.microsoft.com/answers/6017478 and 5877886, forum.gitlab.com/t/105126),
  one of which proved by Process Monitor that no filesystem or registry denial
  occurred while a REST sign with the same identity returned 202. Learn's FAQ
  maps this class to a service-side 403: endpoint not the account's own region
  URI ("commonly"), account or profile name, role scope, profile state. Live
  branches here: (a) that 403 class, (b) a store or key-container denial under
  the hosted runner's account — the NTE_PERM precedent above — and both share
  the text. Excluded: target-file causes (fresh `Expand-Archive`, same-user
  ACLs; Go's zip writer and .NET's extraction carry no read-only bit).
  Fix: `sign-azure.ps1` now probes the branch points before signing (dlib
  machine type vs signtool, `dotnet --list-runtimes`, `CurrentUser\My` vs
  `LocalMachine\My` writes with their error text, a client-secret token probe
  against the ARM and codesigning scopes, endpoint and timestamp HTTP codes),
  normalises target attributes and proves each opens for write, writes
  `CorrelationId` (the CI pipeline/job id) and `ExcludeCredentials` into the
  `/dmdf` metadata (both Learn-supported; the exclusion also closes
  DefaultAzureCredential silently falling through to the fleet's managed
  identity on an Azure VM), and names the 403 checklist when signtool fails.
- Run 3 — the probes ran and the branch is now narrow. Clean where it matters:
  `probe dlib: x64`; `probe dotnet: 3.1.32 / 8.0.33 / 9.0.22 / 10.0.16` (moots
  the Learn-.NET-8-vs-NuGet-.NET-10 gap above); every target opened for write
  with no attribute warnings — the target-file cause is conclusively dead;
  `probe token identity: 200` — the service principal and secret are valid.
  Surprises: `Cert:\CurrentUser\My` refuses key creation with NTE_PERM "Access
  denied." while `LocalMachine\My` is writable (and that text is not the
  failure's "Access is denied.", so the crypto-denial branch (b) is weak);
  `AADSTS500011` on the codesigning token probe was a PROBE bug — the AAD
  resource is the global `https://codesigning.azure.net/.default`, not the
  per-region host (fixed); `probe net …: 403` on both hosts is the
  unauthenticated Application-Gateway front-door answer (verified identical
  from a second network — the FAQ's "curl timestamp → 200" check is stale), so
  reachability is proven. Outcome: same 3× `SignTool Error: Access is denied.`
  with the identity valid and everything local eliminated, which is exactly
  the documented 2026 service-side class: HTTP 403 at digest submission with
  every local check passing (Q&A 6042077, 2026-10, with the dlib stack
  `CertificateProfileRestClient.SignAsync`; siblings "403 (empty body) for all
  identities" and "HTTP 403 Forbidden when submitting digest", 2026-09). Those
  cases point at account/profile data-plane authorization or a
  identity-validation↔profile association fault needing a Microsoft backend
  investigation — 6042077 also flags MULTIPLE Completed identity validations
  for one individual as the suspect state (open question to the user).
- Run 4 — pending. Two branch tests in one run: (i) the REST `:sign` A/B probe
  (POST `/codesigningaccounts/{account}/certificateprofiles/{profile}:sign`,
  `api-version=2023-06-15-preview`, body `{"signatureAlgorithm":"RS256",
  "digest":<base64>}`, LRO poll) — a Succeeded operation proves the service
  signs for this identity, account and profile and the failing layer is the
  signtool/dlib bridge (then a REST signer ships rc3 without the bridge); a
  403 at digest submission confirms the service-side class and the move is the
  Microsoft ticket carrying the metadata's CorrelationId (template: 6042077's
  test matrix). (ii) the loader experiment: the dlib directory on PATH and as
  CWD for the signtool call (the dependent-DLL search-order trap). Still
  unproven after: makeappx/MSIX packing.
- Profile facts (2026-12-14, portal blade of `mywaresigning-public`): subject
  `CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc, C=US` — byte-for-byte the
  `packaging/identity.json` publisher, so the pin stands; bound identity
  validation `696011ee-8c2d-4209-a4be-c0d3908a11d2`; publisher-id EKU suffix
  `1.3.6.1.4.1.311.97.19161068.654438402.763689764.469646433`; 3 Active
  certificate versions with the rest Expired (3-day certs, normal rollover).
  Two **Completed** identity validations exist in the subscription — 6042077's
  suspect state. The Basic tier caps ONE certificate profile PER TYPE per
  account ("You have reached maximum limit of certificate profiles of selected
  type in this account" on create; Premium upsell in the error), and Q&A
  6023328 reports the counter sticking even at an empty list. Re-binding
  therefore means delete-then-create. Sequence: delete `mywaresigning-public`
  → recreate Public Trust bound to `696011ee-…` (same validation keeps the
  subject identical; a fresh profile resource forces a fresh binding record)
  → check the subject preview byte-for-byte → repoint `AZURE_CODESIGN_PROFILE`
  → Run 4.
- Run 4, attempt 1 (2026-12-14) — died in the FETCH, before any probe: the
  `sign_repair_job_id` input arrived as `18966535354,` (trailing comma pasted
  from a comma-separated instruction) → `.../jobs/18966535354,/artifacts` →
  API 400 → curl exit 22 → no stage. No signing evidence either way.
  MEASURED runner behaviour, new: the before_script block's `throw` did NOT
  stop the job — the inline `- |` failure printed and the run CONTINUED into
  the script steps (bootstrap and the Client Tools MSI install ran on), and
  only `build-windows.ps1 -StageOnly`'s non-zero exit code — a `-File` script
  — stopped it. Rule for this fleet: an inline block's `throw` does not
  reliably fail the job; fatal inline logic must live in a `-File` script.
  Fixes: `scripts/ci-sign-repair-fetch.ps1` (digits-only guard naming the
  got-value, fetch, stage check) replaces the inline fetch block in
  `.gitlab-ci.yml`.
- Run 4, attempt 2 (2026-12-14) -- the `-File` hardening behaved (the job
  stopped at the failure instantly, no stumbling on) but the new script failed
  to PARSE: a UTF-8 em-dash in a double-quoted string is read as ANSI by
  Windows PowerShell 5.1 and mojibakes to `â€”`, whose trailing U+201D is a
  double quote to the tokenizer and closes the string -- hence
  `Unexpected token 'digits'`. Root-cause class: non-ASCII bytes in a no-BOM
  UTF-8 `.ps1` decode as Windows-1252 and land as smart quotes.
  `sign-azure.ps1:322` carried the same landmine in a single-quoted string
  (would have fired on the REST-Succeeded path) -- defused before it ran.
  Fix: `scripts/*.ps1` purged to pure ASCII (asserted:
  `grep -lP '[^\x00-\x7F]' scripts/*.ps1` = no output) and AGENTS.md now
  carries the ASCII rule for scripts.
- Run 4, attempt 3 (2026-12-15) -- the fetch fixes proved out (digits guard +
  `-File` semantics: clean `stage:` line, instant stop at the real error) and
  the run died one layer later: `ArtifactSigningClientTools.msi exited with
  1603` (ERROR_INSTALL_FAILURE) in a step that installed fine in the four
  prior runs. Generic Windows Installer failure, flaky on a fresh autoscaled
  VM -- classically another installer (first-boot servicing, Windows Update)
  holding the MSI mutex; the competing reading, that the fixed download URL's
  MSI content changed, is only distinguishable from the msiexec verbose log,
  which was not captured. Fix: `ci-windows-bootstrap.ps1` retries the install
  3x (15s apart), logs with `/l*v`, and on final failure prints the log tail
  -- so a persistent 1603 names its cause.
- Run 4, attempt 4 (2026-12-15) -- THE VERDICT RUN. Every probe green where it
  counts: `probe token identity: 200`, `probe token codesigning: 200` (the
  corrected global scope) and `probe rest sign: HTTP 202 accepted` -- the
  service ACCEPTED a sign submission from this identity for
  `mywaresigning`/`mywaresigning-public`. The service-side 403 class (6042077)
  and the identity-association suspect are excluded; the loader experiment
  (dlib folder on PATH and as CWD) did not help; the same 3x
  `SignTool Error: Access is denied.` followed. CONCLUSION: the
  signtool/dlib bridge is the failing layer -- the unresolved public class
  (6017478, 5877886: REST 202 while the dlib is denied). Kept honest: the
  probe's LRO capture came back blank (`operation: `) so the operation's final
  state is unobserved -- 202 proves authorization, not completion.
  Engine decision (user; offered SafeSign / psign-tool / stay-first-party):
  "Wire SafeSign now". Field verified first: Microsoft's own `ArtifactSigning`
  and `AzureCodeSigning` PowerShell modules are signtool+dlib wrappers (their
  source runs signtool.exe with the dlib -- same bridge), `dotnet/sign` is Key
  Vault only; the REST-verified options were SafeSign (exact flags known,
  verify-before-replace) and psign-tool portable (Devolutions; heavier
  install). Landed: `sign-azure.ps1` signs via SafeSign's
  `azure-artifact-signing` provider with a token minted for
  https://codesigning.azure.net (client secret stays off the command line) and
  keeps `signtool verify /pa` as the independent check; the dlib lookup, the
  /dmdf metadata and the REST A/B probe are gone (git history keeps them); the
  bootstrap no longer installs the Client Tools MSI, taking the 1603 flake
  with it. Known gap: SafeSign is third-party MIT code in the signing chain
  and its version is unpinned -- the run prints "safesign:" with the resolved
  version; pin it after the first green run.
- Run 5 (2026-12-15) -- died at the SafeSign INSTALL, with two independent
  facts in hand: `dotnet tool install --global SafeSign` fails with "Settings
  file 'DotnetToolSettings.xml' was not found in the package" (the `SafeSign`
  NuGet package is not dotnet-tool-packaged -- an upstream packaging bug) and
  this VM's `probe dotnet` showed 3.1/8/9 with NO .NET 10 (fleet image drift;
  earlier VMs carried 10.0.16) against a net10.0 tool. Fix: the pinned Native
  AOT release binary -- `safesign-1.4.0-win-x64.zip` (17,437,062 bytes, tag
  v1.4.0, Authenticode signed) from GitHub Releases, size-checked and
  `signtool verify /pa`-checked before it runs. That also closes the version
  pin: the chain is now SafeSign 1.4.0 (third-party MIT -- the recorded gap
  narrows to trusting that maintainer's code) plus `signtool verify /pa` as
  the independent check.
- Run 6 (2026-12-15) -- the pinned SafeSign binary worked and the chain went
  ~95% green: all 3 PEs SIGNED (PE, azure-artifact-signing, SHA256) and
  `signtool verify /pa` VERIFIED 3/3 (chain Microsoft Identity Verification
  Root CA 2020 -> Microsoft ID Verified Code Signing PCA 2021 -> Microsoft ID
  Verified CS AOC CA 03 -> Sean Wu, the 3-day cert expiring 2026-12-17, RFC3161
  timestamp via Microsoft Public RSA Time Stamping Authority);
  `voice-windows-x64.zip` + sidecar written; package-msix.ps1 ran END-TO-END
  for the first time (makepri, makeappx 32 files, unpack-verify 33 files,
  SHA-256 6613469c...) and the artifacts uploaded on the failure path (zip 1,
  sha256 2, msix 1 -- the signed zip is downloadable from that run). One
  failure left: SafeSign's MSIX parser rejects the makeappx package --
  `error: Invalid ZIP local file header for 'AppxBlockMap.xml'` -- the msix
  went out packed but UNSIGNED. The bug is unreported upstream (SafeSign's
  open issues are renovate/VSIX only); the package itself is canonical enough
  for Windows (makeappx's own unpack-verify passes) and the suspect is
  SafeSign 1.4.0's "ZIP64 directory bounds" strictness against makeappx's
  ZIP64-extra-field-happy local headers (the jsign/osslsigncode threads
  document how non-canonical appx zips are). Engine decision (user; offered
  hybrid / all-psign / SafeSign-1.2.0 gamble): "Hybrid: psign for MSIX".
  psign-tool v0.11.0 (Devolutions) ships prebuilt `psign-tool-windows-x64.zip`
  + checksums.txt (sha256 bf124cd6db1103e069598931fbe6bd8bbb82ddad8839f04abe01aec079b24c3e),
  needs no runtime, and its portable signer's core case is flat MSIX over the
  same REST :sign with makeappx-parity zip handling. Landed: engine split in
  sign-azure.ps1 (PE -> SafeSign as proven, MSIX/AppX -> psign-tool pinned by
  sha256), each tool's download gated to the files it actually signs. Known
  gap updated: two third-party signers in the chain, each pinned and checked.
- Run 7 (2026-12-15) -- the hybrid pipeline ran its whole length except one
  flag name: PEs signed + `signtool verify /pa` verified 3/3 again, zip +
  sidecar written, makeappx pack + unpack-verify green (33 files, SHA-256
  2c0567e9...), psign-tool downloaded and sha256-verified at the pinned hash,
  then `psign-tool sign` rejected `--timestamp-hash` ("unexpected argument",
  exit 2). A flag-name bug in the wiring: psign's flag is `--timestamp-digest`
  (clap derive in Devolutions/psign `src/cli.rs`, visible alias `/td`);
  `--timestamp-hash` exists only as an internal serde field name. Everything
  else on the command line parsed. Verified against the source this round
  (the Strategic-question discipline's verify-flags rule): the sign args also
  carry `--description` (alias `/d`) and `--artifact-signing-correlation-id`
  -- both now passed, restoring the description and the support-ticket hook
  on the MSIX path. Note: psign REQUIRES `--timestamp-digest` alongside
  `--timestamp-url` for RFC3161 stamping.
- Run 8 (2026-12-15) -- same picture one layer further in: PEs signed +
  verified 3/3, zip + sidecar, MSIX packed + unpack-verified (33 files,
  SHA-256 a99aa2a0...), psign's flags all parsed this time, and the portable
  route then rejected `--d/--description` at its compatibility gate ("portable
  sign does not support --d/--description ... Azure Artifact Signing supports
  its documented native-shaped subset", exit 1). Lesson recorded: a flag can
  EXIST in the CLI (src/cli.rs) and still be rejected per route+provider --
  verify the reject list (src/portable_sign.rs), not just the arg
  definitions. `--artifact-signing-correlation-id` is a first-class option and
  stays. Also cross-checked against Learn's FAQ this round (user-directed):
  its documented MSIX failure (0x8007000b -- publisher in the manifest !=
  certificate subject) is pre-excluded -- `packaging/identity.json`'s
  publisher is byte-for-byte `CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc,
  C=US`, the subject Runs 6-8's `signtool verify` prints, and make-msix.ps1
  renders the AppxManifest `Publisher` from that one field (single source).
- Run 9 (2026-12-15) -- GREEN. The full chain works end-to-end on the hosted
  Windows runner: 3 PEs signed (SafeSign REST) and `signtool verify /pa` 3/3,
  MSIX signed (psign-tool portable REST, the documented native-shaped subset
  plus `--artifact-signing-correlation-id`), sidecars written, and every
  artifact uploaded on the success path. The campaign's original blocker --
  "we are blocked by windows code signing in the gitlab pipeline" -- is
  CLOSED. Engine of record: SafeSign v1.4.0 for PE (size-pinned,
  Authenticode-verified before use) + psign-tool v0.11.0 for MSIX/AppX
  (sha256-pinned), with `signtool verify /pa` as the independent check over
  both. R5's sign-chain proof is done; R5 stays open only for the clean-box
  install test (publisher check, free run, and the dictation round-trip R4
  left pending).
- Run 10 (2026-12-15) -- GREEN, the myware-ci consumer proof, and the first
  fully green sign job of the campaign. The `include:` + inputs rendered, the
  raw fetch pulled all four shared scripts at `myware-ci@v1`, the repair fetch
  located the stage by glob (`-StageGlob 'dist/*-win-x64'`), and the shared
  engine produced the COMPLETE set: 3 PEs and the MSIX all signed and
  `signtool verify /pa`-verified (the MSIX verification carrying the AppxSIP
  digest line and an RFC3161 timestamp), zip + both sidecars written, and
  every artifact uploaded on the SUCCESS path -- with the install hint
  (`Add-AppxPackage -Path ...voice-windows-x64.msix`) printed at the end.
  This closes the myware-ci proof: the template is proven and myware-scribe's
  migration (its 0004) is safe to exercise whenever scribe builds next.

### PowerShell 5.1 native-stderr trap class (hit three times today)

Same root each time — redirected native stderr wrapped into ErrorRecords +
`Stop`: `fetch-sherpa.ps1` curl (local run), `sign-azure.ps1` verify (rc3), and a
benign noise variant (curl progress meter wrapped at the outer wrapper during
R4). All fixed in `af955fe` + `44ce90e`. Lesson: never redirect a native
command's stderr in a `Stop` scope without localizing `Continue`.

### Housekeeping pending user decision

The two UTF-16 gate logs (`windows-gate.txt`, `doctor-output.txt`) are tracked at
the repo root — keep as record or untrack. `myware-scribe` `dev` holds the
key-pin + AGENTS trap commits awaiting merge approval.
