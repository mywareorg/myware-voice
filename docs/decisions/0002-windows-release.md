# 0002 — Windows release mirrors the transcribe pipeline

**Date:** 2026-12-08
**Status:** Decided
**Affects:** `.gitlab-ci.yml`, `scripts/build-windows.ps1`, `scripts/package-msix.ps1`, `packaging/`, `README.md`

## Contract — user wording, verbatim

The prompt this decision answers:

> I want to ship a windows build.  what must be done?

Asked how the build should be produced and what a finished artefact should
take. Free-text answer, verbatim:

> I only want to do this once.  What should we do for a finished finished product?

Offered options chosen verbatim: "Windows CI runner (Recommended)",
"MSIX + portable zip (Recommended)", "Azure Trusted Signing (Recommended)".
Asked where the Windows job runs — GitHub Actions on the public push mirror or
a GitLab runner — answer verbatim:

> GitLab self-hosted runner

Then, verbatim:

> I want the CI/CD pipeline to mirror the one for transcribe.  And I want to ensure that that pipeline is appropriately tuned/doesn't have bloat/isn't missing features.

"transcribe" is MyWare Scribe — `gitlab-librewarelive:mywareorg/myware-scribe`,
"Local, offline speaker diarization and transcription" (its README; its models
live at `librewarelive/myware-transcribe-models` (it was `hippo-transcribe-models`
`hippo_voice` build artefacts from before the rename). The mirror source named
here is `myware-scribe/.gitlab-ci.yml`. "That pipeline" is read as the mirror
source; the resulting pipeline is held to the same three tests.

## Decision

1. **Runners.** Builds run on GitLab self-hosted runners carrying the
   `windows` (MSVC, PowerShell, Rust, Windows SDK) and `linux` tags — the fleet
   requirements `myware-scribe/.gitlab-ci.yml` documents in its job comments.
   GitHub Actions on the public push mirror was offered and declined.
2. **Artefacts.** A signed MSIX (installable: Start Menu,
   `windows.startupTask` autostart, uninstall) plus the portable
   `voice-windows-x64.zip`, each with a `sha256sum`-format sidecar. The zip
   carries the three executables, the sherpa DLLs, the staged VC++ runtime,
   `README.md`/`LICENSE`/`models.lock`, and `install.ps1`/`uninstall.ps1`.
3. **Signing.** Azure Trusted Signing ("Artifact Signing") through
   `scripts/sign-azure.ps1`, with the six masked, Protected variables both
   repositories document. Merge-request builds fall back to the self-signed
   test certificate; a sign or verify failure fails the job.
4. **Pipeline.** `.gitlab-ci.yml` mirrors `myware-scribe/.gitlab-ci.yml` as
   below. Publication to the download host stays manual and outside the
   pipeline: `scripts/publish-release.mjs` in the myware-store repo uploads to
   the `myware-releases` R2 bucket served at myware.org `/releases/*`.

## The mirror — copied, kept, dropped

**Copied from `myware-scribe/.gitlab-ci.yml`:** one `build` stage with
`linux-build` and `windows-build`; rules of a tag always, or a merge request
whose diff touches `build-changes` (a docs-only commit builds nothing; a push
to the default branch builds nothing — the merge request is the gate and a tag
is the release); `interruptible: true` with a per-platform `resource_group`;
lint and tests inside the build jobs (`cargo fmt --all --check`,
`cargo lint-strict`, `cargo test --workspace` — stricter than the mirror
source, whose `cargo lint` keeps a warning backlog this project does not); artefacts `when: always`, `expire_in: 1 week`, with
sidecars beside every archive; the Azure Trusted Signing wiring and its
provisioning comment; runner requirements as job comments.

**Kept from this project's pipeline** (each catches a real failure class; none
of it is bloat):

- the extracted-tarball `install.sh --prefix` smoke with sandboxed XDG
  directories and asserted `doctor` output;
- `cargo fmt --all --check`, which the mirror source omits — a gap there, not
  bloat here;
- the baked-key binary assertions already in `scripts/package-linux.sh` and
  `scripts/build-windows.ps1`, with `MYWARE_VOICE_LICENCE_PUBKEY` named in the
  job variables as scribe names its own (the key is public: `11a1ac63…` is the
  shared store key).

**Dropped:**

- `windows-cross` (mingw) and `windows-msix` (manual) fold into
  `windows-build`, and `check` folds into `linux-build`. The GNU target loses
  its only build — MSVC is the shipped configuration — along with the mingw
  import-table assertion and the MSVC type-check line, which the real Windows
  build supersedes;
- the `cargo-registry` cache: its single `paths` entry is an absolute path,
  which GitLab does not cache, so it has been inert; the tagged shell runners
  persist their toolchains anyway. If this project returns to docker
  executors, put `CARGO_HOME` inside the project and cache that.

**Not copied** (and one bug not inherited):

- `publish-models` / `publish-briefing-model` — this project's models are
  upstream Hugging Face URLs by design (0001) and are never redistributed;
- `pages` — the privacy policy is published from myware-store, not from here;
- the mirror source's artefact bug: its header says the MSIX is signed in
  `windows-build`, but its `artifacts.paths` never lists `dist/*.msix`, so the
  package never leaves its runner. `windows-build` here collects `dist/*.msix`
  and its sidecar;
- `build-windows.log` in the artefact list — no script in this repo writes one
  (0 matches under `scripts/`); add it if a transcript is ever added.

## Preconditions

- The `windows` and `linux` tagged runners must be visible to **this** project
  (scribe's jobs assume the fleet; this project's jobs have run on docker
  images so far). Until they are, nothing builds: the mirrored rules skip
  branch pushes by design. Fallback if needed: `linux-build` keeps
  `image: rust:1-bookworm`, and the Windows job waits on runner registration.
- Validation therefore happens on a merge request or a tag, never on a plain
  push to `main`. To restore a default-branch `check` is one `rules:` entry.

## Phases (definition of done)

- **0 — Contract record** — this file committed.
- **1 — Pipeline mirror** — `.gitlab-ci.yml` matches "The mirror", and every
  call it makes does what this record says (the executables are signed before
  the zip).
- **2 — Runners and first green run** — tagged runners confirmed visible to
  this project; one merge-request or tag pipeline green, producing a signed
  MSIX, the zip and their sidecars, with a non-empty Windows test run; the
  README's CI paragraphs no longer describe `windows-cross`/`windows-msix`.
- **3 — Runtime proof and small fixes** — `doctor` clean and one full
  dictation round-trip (hotkey → capture → transcribe → clipboard → paste) on
  a real Windows machine; the integration suite enabled on Windows (most tests
  still carry `#[cfg(unix)]`); the stale cue line (`src/main.rs`), peak RSS
  (`src/main.rs`, `/proc`-only) and the UIPI elevated-target behaviour
  (`src/inject/windows.rs`) resolved. The three small fixes are done at HEAD:
  cue line and Windows RSS in `d34299b` (2026-12-08), UIPI in `0992741` +
  `d34299b`; the stale README notification note was corrected in `11423ab`.
  The runtime proof and the full integration-suite enablement stay open —
  Windows has never been run, only compiled and type-checked.
- **4 — Release mechanics** — a toolchain pin (none exists today), the three
  version literals bumped together (`Cargo.toml`, `settings/Cargo.toml`,
  `packaging/PKGBUILD`), a CHANGELOG, and one tag publishing through
  myware-store's `publish-release.mjs`. The publisher refuses any artefact
  without a matching name + sha256 entry in the store's `releases.json`, so that
  manifest is edited (with real hashes) and the worker redeployed before the
  first publish; `apps.voice.version` there is also what "Check for updates"
  compares against.

## Amendment — 2026-12-08: hosted runners, measured

Later wording, verbatim:

> give me a further breakdown of github vs gitlab.  I'm inclined to pick Git Lab. But I need to know more about the trade offs.

and the choice, verbatim: "GitLab hosted Windows beta".

**What changed.** Decision 1 is superseded: builds run on GitLab.com's hosted
runners, not self-hosted ones. `windows-build` takes the hosted Windows runner
(`tags: [saas-windows-medium-amd64]`); `linux-build` returns to the docker form
this project always used (`image: rust:1-bookworm`, untagged). Artefacts,
signing and the mirror shape are unchanged.

**Measured grounds, not declared.** Every `windows-build` and `linux-build` job
in myware-scribe's history — 25 of them — died at 0 s with no runner attached,
and `tags: [linux]` matched nothing on this instance: the only runner that ever
executed anything is the hosted Linux one (`k8s.saas-linux-small-amd64…`),
which takes untagged jobs. GitLab.com's hosted Windows runner is Beta ("not
recommended for production workloads"), uninvested for ~2 years per
gitlab-com/Product#5452, and draws compute minutes at a cost factor this record
does not verify — check Settings → Usage Quotas after the first run. GitHub
Actions was priced in the open (`docs.github.com`: "Public repositories: This
usage remains free") and declined again.

**Superseded precondition.** "The `windows` and `linux` tagged runners must be
visible to this project" is withdrawn. The operative risk is now the hosted
Windows image's toolset (MSVC, Rust, Windows SDK, Azure Client Tools): the
first run measures what is missing, and the scripts fetch what they can
(`fetch-sherpa.ps1` downloads 7-Zip, `windows-sdk.ps1` fetches the SDK tools).
Phase 2's definition of done stands: one merge-request or tag pipeline green,
signed MSIX and zip with sidecars, non-empty Windows test run.

## Amendment — 2026-12-14: no self-signed fallback, build and sign split

Later wording, verbatim:

> It would also be good if the gitlab runner doens't recompile when it isn't necessary.  Is there a way we can only do code signing if the code hasn't changed?

Confirmed back as "both": skip everything when the code is unchanged, and let a
signing-only re-run sign an existing build without recompiling. The full
contract and campaign live in 0003.

**What changed.** Decision 3's fallback clause is dropped: the self-signed test
certificate cannot be created on the hosted runner
(`New-SelfSignedCertificate … NTE_PERM`, run of 2026-12-09), and 0003's route is
the production-signed tag build. Merge-request pipelines now emit the unsigned
zip and an unsigned MSIX packaging smoke; a tag pipeline requires a signature
and fails without one. `scripts/make-test-cert.ps1` is deleted.

**Build and sign split.** `windows-build` compiles and stages
(`build-windows.ps1 -NoSign -NoZip`); `windows-sign` signs the restored stage and
packages it (`-StageOnly`, `package-msix.ps1 -SkipBuild`), so retrying the sign
job never recompiles. A tag-only `signing-preflight` asserts the six `AZURE_*`
names — values are never printed — before a 22-minute compile starts; their
presence on a protected ref also proves the `v*` tag pattern is protected.
Signing is idempotent (`signtool verify /pa` before signing), and
`ci-windows-bootstrap.ps1 -Signing` installs the Windows SDK Build Tools and the
Artifact Signing Client Tools per run.

## Amendment — 2026-12-14: no pipeline iteration — local pre-version gate, versioned compile once

Later wording, verbatim (the release-process contract):

> We need to pause and think about this, because we still need to compile and test the code for windows when we are iterating. this should involve building on a windows machine manually as an intermediate step. Then only once that compilation has been successful do we do a versioned compile in our pipeline.  The same should go for linux builds

> I want all signing to be done on gitlab.  Only "pre version compilation" should exist on a local machine

> Things are going to get expensive on our runners if we are constantly recompiling. it is urgent we don't do this!

**Derived policy.**

1. Iteration compiles happen ONLY as manual local "pre version compilation" on a
   Windows machine, and likewise on Linux — runners never see iteration.
2. The gate before any versioned pipeline compile = a local build + the full
   test suite + basic smoke (`doctor` + one dictation round-trip where
   possible), all green.
3. A versioned pipeline compile happens once per version, post-gate, with every
   fix batched (the anti-churn rule for Q3): a Windows compile happens only when
   the shipped binary must change, and then exactly once.
4. ALL signing stays on GitLab (`windows-sign` + Azure Trusted Signing); local
   machines never sign, no local certs. Sign-only job retries stay cheap via
   the build/sign split.

**v0.2.0-rc3 disposition (user decision).** rc3 is REHEARSAL + install-test
material: its signed artefacts prove the Azure signing chain end-to-end and
serve the clean-machine install test. The real v0.2.0 versioned compile is
minted only after the local gates pass.

**Retired by this amendment.** Shipping rc3 as the final release without a
post-gate build (rejected — rc3 was versioned without a prior local success),
and any local-repackage-with-signing variant (rejected by Q2).

**Sign-repair mechanism (2026-12-14).** The build/sign split's sign-only retry
is extended by a `windows-sign` repair job that re-signs an EXISTING build stage
with no recompile, fetched by job id (the anonymous `/jobs/<id>/artifacts`
endpoint — `needs:project` and ref-name fetches are Premium-only and mywareorg
is Free), gated on pipeline inputs (`sign_repair_job_id`/`sign_repair_ref`).
This keeps Q2's "all signing on GitLab" intact while a fix loop costs ≈6.3 min
instead of a ~65 min tag rebuild (see 0003 "Compute-minutes note").
