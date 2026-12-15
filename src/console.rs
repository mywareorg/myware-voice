//! Keeping a terminal window out of the way.
//!
//! Every binary here is a GUI-subsystem executable on Windows, so launching one
//! from a Start tile, an MSIX app tile or a scheduled task never opens a console
//! window. That choice has one sharp edge: with no console behind the standard
//! handles, `println!` and `eprintln!` fail, and both panic on a write error.
//! Printing usage text would then be a crash.
//!
//! So the first thing a `main` does is claim somewhere to write to: the terminal
//! it was launched from when there is one, and otherwise a sink that swallows
//! output without failing. A terminal keeps working, and a double-click stays
//! silent and windowless.

/// Claim a destination for stdout and stderr. Call this before printing
/// anything. Off Windows it does nothing, because the terminal there is not
/// this program's to hide.
pub fn own() {
    #[cfg(windows)]
    platform::own();
}

#[cfg(windows)]
mod platform {
    use std::fs::OpenOptions;
    use std::os::windows::io::AsRawHandle;

    use windows_sys::Win32::System::Console::{
        AttachConsole, SetStdHandle, ATTACH_PARENT_PROCESS, STD_ERROR_HANDLE, STD_OUTPUT_HANDLE,
    };

    pub(super) fn own() {
        // Adopt the terminal we were started from. This succeeds for
        // `myware-voice status` typed into PowerShell and fails for a
        // double-click, which is the case the rest of this is for.
        if unsafe { AttachConsole(ATTACH_PARENT_PROCESS) } != 0 {
            return;
        }

        // No console anywhere. Point the handles at NUL so every write
        // succeeds and does nothing, instead of failing into a panic.
        let Ok(nul) = OpenOptions::new().read(true).write(true).open("NUL") else {
            return;
        };
        let handle = nul.as_raw_handle();
        unsafe {
            SetStdHandle(STD_OUTPUT_HANDLE, handle);
            SetStdHandle(STD_ERROR_HANDLE, handle);
        }
        // Dropping `nul` would close the handle the runtime is now writing
        // through, so it lives for the rest of the process.
        std::mem::forget(nul);
    }
}
