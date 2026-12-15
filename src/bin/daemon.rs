//! The daemon as its own binary.
//!
//! It exists so that start-on-login leaves no console window behind for the
//! life of the process: a GUI-subsystem executable on Windows in every build,
//! debug included. `console::own()` keeps stderr writable when a terminal is
//! there, so a startup failure can still be read during development, and the
//! log is the record when there is no terminal at all.
//! `myware-voice daemon` still works and is what a development build uses.
#![cfg_attr(windows, windows_subsystem = "windows")]

use std::process::ExitCode;

fn main() -> ExitCode {
    myware_voice::console::own();
    match myware_voice::daemon::run_process() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            // A release binary has no console, so stderr usually goes nowhere.
            // The log is the only record of why the process exited.
            let message = format!("daemon: startup failed: {error:#}");
            myware_voice::log::error(&message);
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}
