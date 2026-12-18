# Working agreement

## Branches

- Work on `main`. Push directly and say what changed. There is one developer; a
  tag marks what is releasable, not a branch.
- **No merge requests.** The owner's words, verbatim: "why are we having Merge
  requests? don't have merge requests we own the damn thing". There is one
  developer and this repository is owned outright; an MR is a review nobody
  performs.
- Branching workflows beyond `main` are the owner's to institute if and when they want one. The owner's words, verbatim: "get rid of the dev before main rule. I will institute it manually as needed. again. purge it". Nothing in this file may reintroduce one.

## Commits

- Imperative subject, no prefix, no trailing period, under ~72 characters.
- The body says what changed and why; call out known gaps explicitly rather than
  letting the commit imply more than it delivers.
- Commit and push to `main` without being asked once a change is ready. There is
  no review step to wait for.

## Running

- `scripts/reload-daemon.sh` rebuilds the daemon and restarts the one that is
  running. Run it after any change to the daemon's code; a change to
  `config.toml` alone is picked up on the next idle tick, because the daemon
  reloads it when the stamp changes.

- The gate to run before committing, in the order `linux-build` runs it:
  `cargo fmt --all --check`, then `cargo lint-strict`, then
  `cargo test --workspace`. `cargo lint` runs clippy over every target,
  including the settings window and the integration tests, and
  `cargo lint-strict` is the same command with `-D warnings`, which CI treats
  as fatal. Mind the asymmetry: `windows-build` runs the tests but **no**
  formatting check, so rustfmt drift stays invisible until `linux-build` sees
  it -- four files sat unformatted across several commits that way, and only
  the Linux job ever complained.

- PowerShell scripts must stay pure ASCII (all of `scripts/*.ps1`). Windows
  PowerShell 5.1 reads a no-BOM UTF-8 script as ANSI, so a typographic dash or
  quote inside a string mojibakes into a smart quote that closes the string and
  breaks the parse -- it cost a sign-repair run. Typographic punctuation
  belongs in Markdown only. Check with
  `grep -lP '[^\x00-\x7F]' scripts/*.ps1` (no output = clean).
- **An XML comment may not contain `--`.** `packaging/AppxManifest.xml.template`
  is XML, and `--` inside a comment makes `makeappx` fail with `C00CEE23 ...
  '>' expected` — naming the line but not the cause (it cost the 2026-12-18
  retest). `make-msix.ps1` parses the rendered manifest with `[xml]` before
  packing; keep that check.

- **A green `package-msix.ps1` can still hand you an uninstallable MSIX.** When
  Azure Trusted Signing is not configured and there is no `$PfxPath`, it falls
  back to `Write-Warn "UNSIGNED MSIX: ..."` and carries on, exiting 0. The
  `throw` only fires when a signature is required (`-RequireSignature`, or a
  `CI_COMMIT_TAG`). Before writing copy that tells buyers the package installs
  with no certificate step, prove the signature on the actual bytes:
  `unzip -l <msix> | grep AppxSignature.p7x` must find it, and the CI log must
  show `Signed: ...\voice-windows-x64.msix`, not the fallback warning.
- `scripts/make-test-cert.ps1` / `scripts/remove-test-cert.ps1` are the local
  MSIX retest path: a self-signed certificate whose subject is read from
  `packaging/identity.json` (anything else is refused at install), trusted
  into the LocalMachine stores and removed again by thumbprint only. Developer
  tooling: never wire a test-cert fallback into `package-msix.ps1`; the
  honest-unsigned-smoke rule above stands.

## This app

A background daemon, not a window. The compositor owns the keybind; the daemon
owns the microphone, the model and the clipboard. The daemon must never take
focus, or paste lands in the wrong place.

Rules that have already cost time elsewhere:

- **Pin the native ABI.** `sherpa.lock` names one version. The struct layouts
  change between releases, and a mismatch is undefined behaviour that looks like
  a random crash. `size_of` assertions live in `src/sherpa/mod.rs`; `doctor`
  prints the version actually loaded.
- **Never type the transcript.** Copy, then send a paste chord. Typing is seconds
  of visible keystrokes and races the user.
- **Never inject Enter.** A trailing newline pasted into a terminal runs a
  command. Strip it before copying.
- **Start capture before loading the model.** The user is already talking by the
  time a 1.5 s load finishes.
- **Measure, then decide.** `transcribe --json` exists so latency and RSS
  decisions are numbers, not guesses.
- **Derive test fixtures from `CARGO_PKG_VERSION`, never literals.** The update
  test asserted that `0.2.1` was newer than `0.2.1` the moment the crate
  version reached it, and `windows-build` went red on a plain release bump with
  no product change anywhere near it. A version or a date written into an
  assertion is a time bomb; move the fixture with the value it is about.
- **MSIX and loose installs share one model store.**
  `desktop6:FileSystemWriteVirtualization` is disabled in
  `packaging/AppxManifest.xml.template` (with the `unvirtualizedResources`
  capability and `MinVersion` 18362 that it needs) so a packaged process writes
  the real `%LOCALAPPDATA%\myware-voice`, where `fetch-model.ps1` and a portable
  `myware-voice model download` write too; `src/dirs.rs` adopts anything an
  earlier package stranded in `Packages\...\LocalCache`. Do not re-enable
  virtualization: it splits the 640 MB model in two and the app reports it
  cannot find the model (2026-12-18).

## Scope

Linux targets sway/Wayland first; X11 is not a goal until someone needs it.
Windows compiles and is type-checked for `x86_64-pc-windows-msvc`, but has never
been run, so treat its runtime behaviour as unproven until someone exercises it
on a real machine. Development stays on Linux; Windows is the test target, and
`scripts/run-windows.ps1` is how a checkout starts the tray daemon there.
