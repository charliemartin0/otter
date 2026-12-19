//! The UNIX-socket HTTP/1.1 client against a stub daemon on a real socket in
//! a temporary directory: a good snapshot, a wrong content length, non-200,
//! bad JSON, a dropped connection, and the missing socket.

use std::ffi::OsString;
use std::io::{Read, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use otter_monkey_top::client::{fetch_activity, resolve_socket_path};
use tempdir::TempDir;

const POPULATED: &str = include_str!("fixtures/populated.json");
const EMPTY: &str = include_str!("fixtures/empty.json");

mod tempdir {
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicUsize, Ordering};

    static NEXT: AtomicUsize = AtomicUsize::new(0);

    pub struct TempDir(PathBuf);

    impl TempDir {
        pub fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "otter-monkey-top-test-{name}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::SeqCst)
            ));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        pub fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
}

struct Stub {
    _dir: TempDir,
    socket: PathBuf,
    stop: Arc<AtomicBool>,
}

impl Drop for Stub {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

/// Serves one canned response per connection until stopped. The closure gets
/// the parsed request line and returns the raw bytes to write back.
fn stub(respond: impl Fn(&str) -> Vec<u8> + Send + Sync + 'static) -> Stub {
    let dir = TempDir::new("stub");
    let socket = dir.path().join("monkey.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::clone(&stop);
    let responder = Arc::new(respond);
    thread::spawn(move || {
        while !stop_flag.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 1024];
                    while !buf.windows(4).any(|window| window == b"\r\n\r\n") {
                        match stream.read(&mut chunk) {
                            Ok(0) | Err(_) => break,
                            Ok(read) => buf.extend_from_slice(&chunk[..read]),
                        }
                    }
                    let request = String::from_utf8_lossy(&buf);
                    let request_line = request.lines().next().unwrap_or_default().to_string();
                    let response = responder(&request_line);
                    let _ = stream.write_all(&response);
                    let _ = stream.flush();
                }
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
    });
    Stub {
        _dir: dir,
        socket,
        stop,
    }
}

fn http_response(status: &str, body: &str) -> Vec<u8> {
    format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .into_bytes()
}

#[test]
fn fetches_and_parses_a_snapshot_over_the_socket() {
    let stub = stub(|request_line| {
        assert_eq!(request_line, "GET /activity HTTP/1.1");
        http_response("200 OK", POPULATED)
    });
    let snapshot = fetch_activity(&stub.socket).expect("populated snapshot parses");
    assert_eq!(snapshot.snapshot_version, 1);
    assert_eq!(snapshot.health.version, "0.9.0");
    assert_eq!(snapshot.works.len(), 2);
    assert_eq!(snapshot.asks.open.len(), 2);
}

#[test]
fn fetches_the_empty_fixture() {
    let stub = stub(|_| http_response("200 OK", EMPTY));
    let snapshot = fetch_activity(&stub.socket).unwrap();
    assert_eq!(snapshot.roster.bots.len(), 1);
    assert!(snapshot.works.is_empty());
    assert!(!snapshot.routines.run_history_stored);
}

#[test]
fn a_response_without_content_length_is_read_to_close() {
    let stub = stub(|_| {
        format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{EMPTY}").into_bytes()
    });
    let snapshot = fetch_activity(&stub.socket).unwrap();
    assert_eq!(snapshot.health.version, "0.9.0");
}

#[test]
fn short_body_is_reported_as_bad_json() {
    let stub = stub(|_| http_response("200 OK", "{\"snapshot_version\": 1, \"health\": {"));
    let error = fetch_activity(&stub.socket).unwrap_err();
    assert!(error.contains("bad JSON from /activity"), "{error}");
}

#[test]
fn non_200_is_an_error_naming_the_status() {
    let stub = stub(|_| http_response("404 Not Found", "{\"error\":\"no such route\"}"));
    let error = fetch_activity(&stub.socket).unwrap_err();
    assert!(error.contains("HTTP 404"), "{error}");
    assert!(error.contains("no such route"), "{error}");
}

#[test]
fn a_truncated_response_is_an_error() {
    let stub = stub(|_| b"HTTP/1.1 200 OK\r\nContent-Len".to_vec());
    let error = fetch_activity(&stub.socket).unwrap_err();
    assert!(error.contains("truncated response"), "{error}");
}

#[test]
fn a_missing_socket_names_the_path_and_does_not_hang() {
    let dir = TempDir::new("missing");
    let socket = dir.path().join("absent.sock");
    let started = Instant::now();
    let error = fetch_activity(&socket).unwrap_err();
    assert!(error.contains("not reachable at"), "{error}");
    assert!(error.contains(&socket.display().to_string()), "{error}");
    assert!(started.elapsed() < Duration::from_secs(3));
}

#[test]
fn a_server_that_closes_without_answering_is_an_error() {
    let dir = TempDir::new("close");
    let socket = dir.path().join("monkey.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    thread::spawn(move || {
        if let Ok((stream, _)) = listener.accept() {
            drop(stream);
        }
    });
    let error = fetch_activity(&socket).unwrap_err();
    assert!(
        error.contains(&socket.display().to_string()),
        "a closed connection must surface as a named error, not an empty snapshot: {error}"
    );
}

fn env_of<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<OsString> + 'a {
    move |name| {
        pairs
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| OsString::from(value))
    }
}

#[test]
fn socket_path_resolution_matches_monkey_defaults() {
    assert_eq!(
        resolve_socket_path(
            Some(Path::new("/run/x.sock")),
            &env_of(&[("HOME", "/home/otter")])
        ),
        PathBuf::from("/run/x.sock"),
        "--socket wins over every env var"
    );
    assert_eq!(
        resolve_socket_path(
            None,
            &env_of(&[
                ("OTTER_MONKEY_SOCKET", "/etc/otter/monkey.sock"),
                ("MONKEY_SOCKET", "/tmp/ignored.sock"),
                ("MONKEY_STATE", "/tmp/state"),
                ("HOME", "/home/otter"),
            ])
        ),
        PathBuf::from("/etc/otter/monkey.sock")
    );
    assert_eq!(
        resolve_socket_path(
            None,
            &env_of(&[("MONKEY_SOCKET", "/tmp/m.sock"), ("HOME", "/home/otter")])
        ),
        PathBuf::from("/tmp/m.sock")
    );
    assert_eq!(
        resolve_socket_path(
            None,
            &env_of(&[
                ("MONKEY_STATE", "/var/lib/otter/monkey"),
                ("XDG_DATA_HOME", "/home/otter/.local/share"),
                ("HOME", "/home/otter"),
            ])
        ),
        PathBuf::from("/var/lib/otter/monkey/monkey.sock"),
        "MONKEY_STATE is monkeyd's own first choice"
    );
    assert_eq!(
        resolve_socket_path(
            None,
            &env_of(&[("XDG_DATA_HOME", "/data"), ("HOME", "/home/otter")])
        ),
        PathBuf::from("/data/monkey/monkey.sock")
    );
    assert_eq!(
        resolve_socket_path(None, &env_of(&[("HOME", "/home/otter")])),
        PathBuf::from("/home/otter/.local/share/monkey/monkey.sock")
    );
    assert_eq!(
        resolve_socket_path(None, &env_of(&[])),
        PathBuf::from("monkey-state/monkey.sock")
    );
    assert_eq!(
        resolve_socket_path(
            None,
            &env_of(&[
                ("OTTER_MONKEY_SOCKET", ""),
                ("MONKEY_STATE", ""),
                ("HOME", "/home/otter")
            ])
        ),
        PathBuf::from("/home/otter/.local/share/monkey/monkey.sock"),
        "empty env vars are treated as unset"
    );
}
