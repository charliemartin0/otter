//! otter-monkey-top: a read-only ratatui TUI over Monkey's `GET /activity`
//! snapshot (activity contract version 1). Runs on the server console or over
//! SSH; the library half is exposed so the TestBackend tests can render every
//! view without a terminal.

pub mod client;
pub mod model;
pub mod ui;
