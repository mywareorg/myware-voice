# Changelog

Notable changes to MyWare Voice. The version matches `Cargo.toml`,
`settings/Cargo.toml` and `packaging/PKGBUILD`; a release is a `v*` tag that
the Windows pipeline builds and signs.

## [Unreleased]

## [0.2.8] — 2026-12-18

### Added

- The settings window has a Download models button beside the model line: the
  same resumable download a first run performs, by hand — the speech model and
  the optional streaming model, fetching only what is missing or corrupt.

## [0.2.7] — 2026-12-18

### Windows / MSIX

- The MSIX package finds the Parakeet model (decision 0004). AppData write
  virtualization is disabled in the manifest, so packaged and loose processes
  share one model store under `%LOCALAPPDATA%\myware-voice\models`; a copy
  stranded in the package's `LocalCache` by an earlier build is adopted into
  place on the first resolve.
- The package registers a `myware-voice` command-line alias, so the
  `myware-voice model download` retry that the model errors name actually
  exists under an MSIX install.
- `package-msix.ps1 -Install` starts the app instead of naming a command the
  package cannot run; `install.ps1` and `scripts/fetch-model.ps1` stop pointing
  at the wrong model directory or at a manual step the daemon performs itself.
- `scripts/make-test-cert.ps1` / `scripts/remove-test-cert.ps1`: the local MSIX
  retest path — a self-signed certificate whose subject is read from
  `packaging/identity.json`, trusted into the LocalMachine stores, and removed
  again by thumbprint only.

## [0.2.0] — 2026-12-14

First release with a Windows build. The Windows binaries compile and type-check
for `x86_64-pc-windows-msvc` but have not been run on a real Windows machine.

### Windows release pipeline

- Compile and signing are split into two jobs so a failed sign never
  recompiles: `windows-build` stages the build and `windows-sign` signs and
  packages it (`build-windows.ps1 -StageOnly`, `package-msix.ps1 -SkipBuild`).
- A `signing-preflight` job asserts the six `AZURE_*` variables are set on a
  protected tag before any compile starts; Azure Trusted Signing signs the
  executables and the MSIX.
- A `v*` tag pipeline produces the signed MSIX and the portable zip, each with
  a `sha256sum` sidecar. Merge-request builds emit an unsigned packaging smoke.

### MSIX packaging

- `packaging/identity.json` publisher is matched byte-for-byte to the signing
  certificate subject (`CN=Sean Wu, O=Sean Wu, L=Hendersonville, S=nc, C=US`),
  which Windows requires or the install is refused.

### Windows runtime parity

- `doctor` prints the Windows cue player (`built in (PlaySoundW)`).
- Peak RSS is measured with `K32GetProcessMemoryInfo` on Windows instead of
  the Linux-only `/proc/self/status` read.
- Paste detects an elevated foreground window (UIPI) and refuses before
  injecting, leaving the transcript on the clipboard.
