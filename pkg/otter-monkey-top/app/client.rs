//! `GET /activity` over the daemon's UNIX-socket HTTP/1.1 API.
//!
//! One request per connection, one `Content-Length` JSON body. This is the
//! same wire Monkey's own client and window use; no HTTP crate is needed.

use std::ffi::OsString;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::model::Snapshot;

pub const DEFAULT_INTERVAL_MS: u64 = 1000;
pub const IO_TIMEOUT: Duration = Duration::from_secs(2);
const MAX_RESPONSE: usize = 8 * 1024 * 1024;

/// The socket path per Monkey's own `default_state_root`: `$MONKEY_STATE`, else
/// `$XDG_DATA_HOME/monkey`, else `~/.local/share/monkey`, with `monkey.sock`
/// inside. `--socket` wins; `OTTER_MONKEY_SOCKET` / `MONKEY_SOCKET` select the
/// socket directly. A server install that runs `monkeyd --state
/// /var/lib/otter/monkey` is pointed at it with `--socket` (or those env vars).
pub fn resolve_socket_path(
    cli_socket: Option<&Path>,
    env: &dyn Fn(&str) -> Option<OsString>,
) -> PathBuf {
    if let Some(path) = cli_socket {
        return path.to_path_buf();
    }
    for name in ["OTTER_MONKEY_SOCKET", "MONKEY_SOCKET"] {
        if let Some(value) = env(name) {
            if !value.is_empty() {
                return PathBuf::from(value);
            }
        }
    }
    if let Some(state) = env("MONKEY_STATE") {
        if !state.is_empty() {
            return Path::new(&state).join("monkey.sock");
        }
    }
    if let Some(data) = env("XDG_DATA_HOME") {
        if !data.is_empty() {
            return Path::new(&data).join("monkey").join("monkey.sock");
        }
    }
    if let Some(home) = env("HOME") {
        if !home.is_empty() {
            return Path::new(&home)
                .join(".local")
                .join("share")
                .join("monkey")
                .join("monkey.sock");
        }
    }
    PathBuf::from("monkey-state/monkey.sock")
}

pub fn default_socket_path() -> PathBuf {
    resolve_socket_path(None, &|name| std::env::var_os(name))
}

/// One `GET /activity` poll. Errors are short, human-readable sentences that
/// name the socket, so the TUI can show why it is disconnected.
pub fn fetch_activity(socket: &Path) -> Result<Snapshot, String> {
    let mut stream = UnixStream::connect(socket)
        .map_err(|error| format!("monkeyd is not reachable at {}: {error}", socket.display()))?;
    let _ = stream.set_read_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));

    stream
        .write_all(b"GET /activity HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        .map_err(|error| format!("write to {} failed: {error}", socket.display()))?;

    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    let mut header_end: Option<usize> = None;
    let mut content_length: Option<usize> = None;
    loop {
        if header_end.is_none() {
            if let Some(pos) = find_header_end(&buf) {
                header_end = Some(pos);
                content_length = parse_content_length(&buf[..pos]);
            }
        }
        if let (Some(end), Some(length)) = (header_end, content_length) {
            if buf.len() >= end + 4 + length {
                break;
            }
        }
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => {
                buf.extend_from_slice(&chunk[..read]);
                if buf.len() > MAX_RESPONSE {
                    return Err(format!("response from {} is too large", socket.display()));
                }
            }
            Err(error) => {
                return Err(format!("read from {} failed: {error}", socket.display()));
            }
        }
    }

    let end = find_header_end(&buf)
        .ok_or_else(|| format!("truncated response from {}", socket.display()))?;
    let head = String::from_utf8_lossy(&buf[..end]);
    let status_line = head.lines().next().unwrap_or_default();
    let status = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|code| code.parse::<u16>().ok())
        .unwrap_or(0);
    let mut body = &buf[end + 4..];
    if let Some(length) = content_length {
        body = &body[..body.len().min(length)];
    }
    if status != 200 {
        let text = String::from_utf8_lossy(body);
        let text = text.trim();
        return Err(if text.is_empty() {
            format!("{} answered HTTP {status}", socket.display())
        } else {
            format!("{} answered HTTP {status}: {text}", socket.display())
        });
    }
    Snapshot::parse(body)
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|window| window == b"\r\n\r\n")
}

fn parse_content_length(head: &[u8]) -> Option<usize> {
    let head = String::from_utf8_lossy(head);
    for line in head.split("\r\n").skip(1) {
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("content-length") {
                return value.trim().parse().ok();
            }
        }
    }
    None
}
