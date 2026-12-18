# 0005 — The model downloads itself after install, or says why not

**Date:** 2026-12-18
**Status:** Accepted
**Affects:** `src/daemon.rs`, `src/model.rs`, `src/dirs.rs`, `settings/src/main.rs`,
`CHANGELOG.md`

## Contract — user wording, verbatim

> there is still an issue in myware-voice v0.2.7 for correctly downloading the
> models.  downloading manually is a stopgap for now, but it needs to be done
> automatically and correctly when installing using the msix.

Manual download (CLI or the settings button) is a stopgap. Installing the MSIX
must leave the machine with a usable model without the user doing anything, and
when it cannot, the app must say so.

## Diagnosis

The transfer itself is not the suspect: `accept_part` hashes every `.part`
against its pin and deletes mismatches before the rename into place, and the
mirror was measured serving 200s (0004). The gap is the automatic path around
it. Four findings, each verified against the code on 2026-12-18:

1. **A broken model reads healthy.** `unusable_reason` is presence-only by
   design (`src/model.rs`, the comment: never a hash at startup). A model split
   or truncated by the pre-0004 virtualization has every file *named*, so
   `model_problem` is `None` at daemon startup and `spawn_model_download` never
   runs again. The manual command heals because `download_with` hashes every
   target and re-fetches mismatches — the automatic trigger never asks it to.
2. **One shot per logon.** `spawn_model_download` starts one thread per daemon
   start. A first-boot failure (network not up yet, mirror hiccup, a 640 MB curl
   timing out) sets `last_error`, raises one tray balloon, and waits for the next
   logon to retry. The comment calls the next start "the retry"; a user meeting
   that once calls it a stopgap.
3. **The trigger is best-effort.** The MSIX startup task runs at logon only, so
   the first run's daemon comes from `ensure_daemon()` in the settings window,
   which logs and returns on a missing sibling, a failed spawn, or a 2 s probe
   timeout. No daemon means no download and nothing on screen.
4. **Nothing proves a download finished.** The only post-conditions are per-file
   hashes checked at fetch time. A state assembled any other way — stranded
   LocalCache copies merged in, a copy made by `fetch-model.ps1`, a machine
   restored from backup — is trusted as-is. There is no cheap "this store is
   complete and verified" fact to gate on.

What the checked-in evidence files do **not** show: `msix-error.txt` is the
0.2.6 `makeappx` build failure (the `--`-in-XML-comment bug); `doctor-output.txt`
and `windows-gate.txt` are UTF-16 captures of loose, unpackaged 0.2.0 runs;
`myware-voice-error.log` is Linux test noise. No captured failure of the MSIX
auto-download exists — the report is the evidence.

One claim was tested and rejected on the way: that `std::fs::rename` fails on
Windows when the destination exists (which would break both the `.part` rename
and "stranded copy wins"). The std implementation is `MoveFileExW` with
`MOVEFILE_REPLACE_EXISTING` (`library/std/src/sys/fs/windows.rs`), and the docs
say the destination file is replaced. The one collision it cannot perform is a
file onto an existing *directory*; `merge_up` swallowed that case in `let _ =`
and now handles it.

## Fix

1. **A verification stamp.** A successful `download` writes a stamp in the model
   directory recording the lock identity; it is removed when a run starts and
   written only when every file passed its hash. A store without a matching
   stamp is untrusted.
2. **Self-heal trigger.** The daemon starts the downloader when files are
   missing *or* the stamp is absent or foreign — not only when `unusable_reason`
   complains. The thread is the right place for the 640 MB hash: startup stays
   cheap (the reason `unusable_reason` never hashed), and `download` is already
   idempotent, fetching only mismatches.
3. **Bounded retries inside the thread.** Backoff between attempts within one
   run, so a first-boot network that comes up late heals without a logon. The
   download is resumable via `.part`, so a retry costs only the remainder.
4. **The streaming model follows, non-fatally** — the same contract as the
   settings button: the speech model is required, the streaming model is
   reported if it could not be fetched.
5. **The trigger is surfaced.** `ensure_daemon` failures reach the settings
   window, and the window re-drives daemon startup from its poll loop, so a
   first run that raced something recovers without a reinstall.

## Verification — real Windows box only

- **A — is `LOCALAPPDATA` real inside the package?** `myware-voice doctor` must
  print `…\AppData\Local\myware-voice\models\…`. If it prints
  `…\Packages\<family>\LocalCache\Local\…`, virtualization is still active on
  this sideload (the `unvirtualizedResources` capability is not granted to a
  test-signed package) and 0004's single-store premise fails at runtime.
- **B — does the first run reach the download?** The log must contain
  `model: downloading into …`. `settings: could not start the daemon` or the
  2 s timeout instead is trigger failure (finding 3).
- **C — does curl run from the daemon's context?** `model: fetching …` and a
  growing `.part`. A `run curl` error instead is spawn resolution under the
  packaged PATH.
- **D — do the served bytes match the pins?** `curl -I` the mirror file: 200.
  A 404 or checksum mismatch is a pin/mirror problem, not the downloader
  (0004's open `models.lock` manifest 404 stays open).
- **E — is a failure visible?** Simulate one: the balloon or the settings
  status must name the failure. Silence here is why this was reported as "it
  just doesn't work".

## Open

- The `models.lock` manifest at `base` is still 404 (from 0004): `refresh_lock`
  cannot correct a re-pinned hash until it is published.
- Probe A remains unproven from this desk; the code can only make the answer
  loud (`doctor`), not change what the OS does with the capability.
- 2026-12-18, later: the user reports the automatic download working again on
  the same MSIX install, with no cause identified ("it works now idk why").
  The shape fits finding 2 — a later start (logon, or the window's daemon
  start) completing what an earlier one-shot missed — but nothing verified it.
  Findings 1-4 stand as code-proven gaps regardless; the fixes above are
  deliberately not in 0.2.8, which ships what is already proven.
