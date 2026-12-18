# 0004 — One model store for MSIX and loose installs

**Date:** 2026-12-18
**Status:** Accepted
**Affects:** `packaging/AppxManifest.xml.template`, `src/dirs.rs`,
`scripts/package-msix.ps1`, `scripts/install.ps1`, `scripts/fetch-model.ps1`,
`README.md`

## Contract — user wording, verbatim

The bug this decision answers:

> myware-voice on windows installed with msix cannot find parkeet model

## Diagnosis

The model is downloaded, not bundled (0001: models are never redistributed), so
"cannot find" is about where the files are looked for and where they landed.
Four facts, each measured from this desk on 2026-12-18:

1. **The mirror serves.** `https://myware.org/releases/models/parakeet-v3-int8-v2/encoder.int8.onnx`
   and `tokens.txt` answer HTTP 200, and so does the GitLab fallback's encoder.
   The download is not the failure. (One gap found on the way: the `models.lock`
   manifest at `base` is 404, so `refresh_lock` always keeps the baked pins —
   recorded under *Open*, not the bug.)
2. **MSIX virtualizes AppData writes.** A packaged process's writes to
   `%LOCALAPPDATA%\myware-voice` land in
   `%LOCALAPPDATA%\Packages\<PackageFamilyName>\LocalCache\Local\myware-voice`
   and are visible only inside the package ("Default MSIX behavior", in
   [Flexible virtualization](https://learn.microsoft.com/en-us/windows/msix/desktop/flexible-virtualization)).
   Everything outside the package — `myware-voice model download` or `doctor`
   from the portable zip, `scripts\fetch-model.ps1`, a second install style —
   reads the real `%LOCALAPPDATA%\myware-voice` and cannot see the packaged
   copy. Reads merge private-first, so the two sides disagree asymmetrically and
   the model is "missing" depending on which process asks. This is the reported
   failure's mechanism, and the class is well attested in other apps' trackers
   (packaged/unpackaged builds silently reading different AppData).
3. **The MSIX installs no CLI.** Every model error in the app ends with "run
   `myware-voice model download`", but the package registers no PATH entry and
   no execution alias, and `C:\Program Files\WindowsApps` is ACL-locked — the
   named retry command does not exist under an MSIX install. The auto-download
   on first daemon launch (0003 amendment 2026-12-15) covers the happy path;
   the fallback named in the error text must exist beside it.
4. **Nothing adopts a stranded copy.** Once the virtualization is switched off,
   a model an earlier packaged build already wrote into `LocalCache\Local`
   would be left invisible to the real location. `src/dirs.rs` already adopts a
   directory from a previous app name (`compat::adopt_dir`); the copy-on-write
   store needs the same treatment.

## Decision

1. **Disable AppData write virtualization in the package.**
   `desktop6:FileSystemWriteVirtualization` = `disabled` under `<Properties>`
   in `packaging/AppxManifest.xml.template`, with the
   `unvirtualizedResources` restricted capability it requires
   ([element reference](https://learn.microsoft.com/en-us/uwp/schemas/appxpackage/uapmanifestschema/element-desktop6-filesystemwritevirtualization)).
   Packaged processes then read and write the real `%LOCALAPPDATA%\myware-voice`
   and `%APPDATA%\myware-voice` — the same store `install.ps1`,
   `fetch-model.ps1` and the portable CLI use. One store, every process.
   `MinVersion` rises to `10.0.18362.0` (Windows 10 1903), the first build that
   honors the element; below it the element is ignored and the split returns,
   and 1809 has been out of support since 2020. The Windows 11 fine-grained
   `virtualization:ExcludedDirectories` syntax is deliberately not used: it is
   Windows 11 only and every byte of this app's state wants the same
   treatment.
2. **Adopt what an earlier packaged build stranded.** `src/dirs.rs` merges
   `Packages\*\LocalCache\Local\<app>` (and `LocalCache\Roaming\<app>` for the
   config root) into the real app root on resolve — entry by entry, the
   stranded copy winning a file collision, because that copy is the one the
   packaged install was actually using. Runs on any Windows-family resolve, so
   a portable install on the same machine recovers the model too.
3. **Put the CLI back on the map.** `uap5:AppExecutionAlias` registers
   `myware-voice.exe` (`myware-voice model download`, `doctor`, `licence
   install`, `status` work from any terminal under the MSIX). The alias runs the
   CLI with package identity, which lands in the same store as the daemon now
   that virtualization is off.
4. **Fix the texts that name the old flow.** `package-msix.ps1 -Install` now
   launches the app (through `shell:AppsFolder`, so it runs with identity)
   instead of telling the user to run a command the package cannot run, and
   `install.ps1` / `fetch-model.ps1` stop pointing at the wrong model
   directory name or at a manual step the daemon performs itself.

## Deliberately not done

- **`desktop6:RegistryWriteVirtualization` stays enabled.** No state this app
  shares with unpackaged processes lives in HKCU: the loose installer's `Run`
  and `PATH` entries are installer mechanics, not app data.
- **No model bundling** — 0001 stands (models are never redistributed).
- **No version bump or tag here.** The release mechanics (R6 of 0003's
  campaign) are the owner's to run; this lands on `main` as a fix.

## Consequences

- Packaged and loose installs share `%LOCALAPPDATA%\myware-voice`; a user with
  both styles installs the 640 MB model once.
- With `unvirtualizedResources`, the model and history **survive uninstall**
  (documented MSIX behavior — unvirtualized writes are not cleaned up). The
  model is 640 MB the user downloaded; keeping it across reinstall is the
  lesser evil, and `uninstall.ps1` already names the loose data directory.
- Sideloading is unaffected by the restricted capability; a future Store
  submission would need Microsoft approval for `unvirtualizedResources`
  (noted for the store campaign, 0003).
- `desktop4:Subsystem` on the alias is deliberately unset: the binaries are
  GUI-subsystem and claim their console themselves (`src/console.rs`), which is
  the behavior already proven loose. If PowerShell returns the prompt before a
  long `model download` finishes, the fix is one attribute
  (`desktop4:Subsystem="console"`).

## Open

- **`models.lock` is not published beside the model files.** `refresh_lock`
  fetches `{base}/models.lock` so a corrected pin reaches installed binaries;
  the URL is 404, so installed binaries keep the baked pins until someone
  publishes the manifest through myware-store's `publish-models.mjs`. Harmless
  today (the baked pins match the served bytes — the encoder probe returned
  200 and `accept_part` verifies every file), but the documented self-heal is
  inert until the manifest is uploaded.
- Runtime behavior of the MSIX package is still unproven on a real machine
  until the next clean-box test (0003 R5). This decision is schema-verified
  against the manifest reference, not yet installed.
