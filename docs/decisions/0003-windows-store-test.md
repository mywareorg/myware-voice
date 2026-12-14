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

## Phases (definition of done)

1. **P1 — Signing path and variable triage** — the six `AZURE_*` variables'
   location and flags confirmed, Azure Trusted Signing provisioning status
   known, and the route to the store artefact chosen: production-signed tag
   build, test-cert QA build first, or both in that order.
2. **P2 — Signing green in CI** — one CI run produces the exes and the MSIX with
   `signtool verify` passing on the intended certificate: the test-cert fallback
   made to work or deliberately dropped (dropping it amends 0002 decision 3) and,
   on a protected ref, Azure Trusted Signing. CI bootstrap lands on main first
   (see "Where work lands").
3. **P3 — MSIX installs on a clean Windows machine** — `dist/*.msix` + sidecar
   upload as artefacts and the package installs and runs on a clean Windows box;
   `myware-voice doctor` clean; the free version usable.
4. **P4 — Store user-flow test** — the goal quote satisfied end to end: download
   from the store, install, run the free version, activate with an
   admin-generated key. Purchased keys are out of scope for this round. First
   sub-step (the 2026-12-14 request quoted verbatim above): the store's Windows
   download surface serves the signed MSIX — links, `releases.json` name +
   sha256 entries, `publish-release.mjs` artefact list, worker redeploy, and
   `apps.voice.version` bumped for "Check for updates".
5. **P5 — Pipeline efficiency** — a commit that changes no build input runs no
   22-minute build (docs-only commits already skip both jobs via
   `rules: changes:` and the `build-changes` list), and a signing-only re-run
   signs and packages the existing build without recompiling: `windows-build`
   artefacts (including the staged dir, which the artefact list lacks today)
   consumed by a separately retry-able sign/package step. Exact meaning of the
   efficiency wording is confirmation-pending per the contract section.

Current phase: **P1**.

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
- `packaging/identity.json` `publisher` ("CN=MyWare Voice Test") must match the
  Azure certificate profile's subject exactly or the install is refused. The
  subject is only known from the certificate: confirm against
  `signtool verify /pa /v` on the first signed artefact before claiming P3.
- The dlib's .NET prerequisite is ambiguous (Learn says .NET 8; the NuGet page
  for Microsoft.ArtifactSigning.Client 1.0.151 says .NET 10). The bootstrap
  installs .NET 8 per Learn; a tag run shows which one the dlib wants.
- MSI silent install, NuGet SDK extraction, the dlib load and the fresh-VM
  `windows-sign` flow are unproven until the first `v*` tag pipeline. No
  `pwsh` exists on the editing desk, so the PowerShell parse check is open too;
  `.gitlab-ci.yml` passed `ci/lint` (`valid=true`).
- 0002 Phase 3 items — Windows integration suite (then `#![cfg(unix)]`), stale
  cue line and `/proc`-only RSS in `src/main.rs`, UIPI elevated targets in
  `src/inject/windows.rs` — are P3/P4 terrain and untouched here.
