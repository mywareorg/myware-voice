//! Push-to-talk dictation.
//!
//! The daemon owns the microphone and a warm recognizer; `myware-voice toggle`
//! is what the compositor keybind runs. Nothing here opens a window.

pub mod audio;
pub mod capture;
pub mod chord;
pub mod compat;
pub mod config;
pub mod console;
pub mod daemon;
pub mod dirs;
pub mod history;
#[cfg(windows)]
pub mod hotkey;
pub mod inject;
pub mod licence;
pub mod log;
pub mod model;
pub mod ollama;
#[cfg(windows)]
pub mod overlay;
#[cfg(target_os = "linux")]
pub mod popup;
pub mod redeem;
pub mod sherpa;
pub mod suggest;
pub mod text;
pub mod tone;
pub mod transport;
#[cfg(any(windows, target_os = "linux"))]
pub mod tray;
pub mod update;
