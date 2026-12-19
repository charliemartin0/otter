//! otter-monkey-top - what Monkey is doing right now, on the server console.
//!
//! Polls `GET /activity` over the daemon's UNIX socket about once a second and
//! renders the snapshot with ratatui. Read-only: the only request it makes is
//! `GET /activity`. A daemon that is down or answers bad JSON is a visible
//! disconnected state that retries forever; the terminal is restored on quit,
//! on Ctrl-C, and on panic.

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use otter_monkey_top::client::{
    default_socket_path, fetch_activity, resolve_socket_path, DEFAULT_INTERVAL_MS,
};
use otter_monkey_top::ui::{self, Action, App};
use ratatui::backend::CrosstermBackend;
use ratatui::crossterm::event::{self, Event, KeyEventKind};
use ratatui::crossterm::execute;
use ratatui::crossterm::terminal::{
    disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen,
};
use ratatui::Terminal;

const USAGE: &str = "\
otter-monkey-top - read-only TUI over Monkey's GET /activity snapshot

USAGE:
    otter-monkey-top [--socket PATH] [--interval-ms MS] [--help] [--version]

OPTIONS:
    --socket PATH        monkeyd UNIX socket (default: $OTTER_MONKEY_SOCKET,
                         $MONKEY_SOCKET, else <state>/monkey.sock where state is
                         $MONKEY_STATE, $XDG_DATA_HOME/monkey, or
                         ~/.local/share/monkey)
    --interval-ms MS     poll interval in milliseconds (default 1000)
    --help, -h           print this help
    --version, -V        print the version
";

struct Options {
    socket: Option<PathBuf>,
    interval_ms: u64,
    help: bool,
    version: bool,
}

fn parse_args(args: impl IntoIterator<Item = String>) -> Result<Options, String> {
    let mut options = Options {
        socket: None,
        interval_ms: DEFAULT_INTERVAL_MS,
        help: false,
        version: false,
    };
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--help" | "-h" => options.help = true,
            "--version" | "-V" => options.version = true,
            "--socket" | "-s" => {
                let value = iter.next().ok_or("--socket needs a path")?;
                options.socket = Some(PathBuf::from(value));
            }
            "--interval-ms" => {
                let value = iter.next().ok_or("--interval-ms needs a number")?;
                let ms: u64 = value
                    .parse()
                    .map_err(|_| format!("--interval-ms: not a number: {value}"))?;
                if !(100..=600_000).contains(&ms) {
                    return Err(format!("--interval-ms: out of range (100..=600000): {ms}"));
                }
                options.interval_ms = ms;
            }
            other if other.starts_with("--socket=") => {
                options.socket = Some(PathBuf::from(&other["--socket=".len()..]));
            }
            other if other.starts_with("--interval-ms=") => {
                let value = &other["--interval-ms=".len()..];
                let ms: u64 = value
                    .parse()
                    .map_err(|_| format!("--interval-ms: not a number: {value}"))?;
                if !(100..=600_000).contains(&ms) {
                    return Err(format!("--interval-ms: out of range (100..=600000): {ms}"));
                }
                options.interval_ms = ms;
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(options)
}

static TERMINAL_ACTIVE: AtomicBool = AtomicBool::new(false);

struct TerminalGuard;

impl TerminalGuard {
    fn enter() -> io::Result<Self> {
        enable_raw_mode()?;
        if let Err(error) = execute!(io::stdout(), EnterAlternateScreen) {
            let _ = disable_raw_mode();
            return Err(error);
        }
        TERMINAL_ACTIVE.store(true, Ordering::SeqCst);
        Ok(Self)
    }

    fn leave() {
        if TERMINAL_ACTIVE.swap(false, Ordering::SeqCst) {
            let _ = disable_raw_mode();
            let _ = execute!(io::stdout(), LeaveAlternateScreen);
        }
    }
}

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        Self::leave();
    }
}

fn install_panic_hook() {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        TERMINAL_ACTIVE.store(false, Ordering::SeqCst);
        let _ = disable_raw_mode();
        let _ = execute!(io::stdout(), LeaveAlternateScreen);
        previous(info);
    }));
}

fn main() -> ExitCode {
    let options = match parse_args(std::env::args().skip(1)) {
        Ok(options) => options,
        Err(message) => {
            eprintln!("otter-monkey-top: {message}\n\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    if options.help {
        print!("{USAGE}");
        return ExitCode::SUCCESS;
    }
    if options.version {
        println!("otter-monkey-top {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    let socket = match options.socket {
        Some(path) => resolve_socket_path(Some(&path), &|name| std::env::var_os(name)),
        None => default_socket_path(),
    };
    if !io::stdout().is_terminal() {
        eprintln!(
            "otter-monkey-top: stdout is not a terminal (socket {}); run it on a console or over ssh -t",
            socket.display()
        );
        return ExitCode::from(1);
    }

    install_panic_hook();
    let guard = match TerminalGuard::enter() {
        Ok(guard) => guard,
        Err(error) => {
            eprintln!("otter-monkey-top: cannot set up the terminal: {error}");
            return ExitCode::from(1);
        }
    };
    let backend = CrosstermBackend::new(io::stdout());
    let mut terminal = match Terminal::new(backend) {
        Ok(terminal) => terminal,
        Err(error) => {
            eprintln!("otter-monkey-top: cannot open the terminal: {error}");
            return ExitCode::from(1);
        }
    };

    let mut app = App::new(socket.clone(), options.interval_ms);
    app.set_result(fetch_activity(&app.socket));
    let result = run(&mut terminal, &mut app);
    drop(guard);
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("otter-monkey-top: {error}");
            ExitCode::from(1)
        }
    }
}

fn run(terminal: &mut Terminal<CrosstermBackend<io::Stdout>>, app: &mut App) -> io::Result<()> {
    let interval = Duration::from_millis(app.interval_ms);
    let mut last_poll = Instant::now();
    loop {
        terminal.draw(|frame| ui::render(frame, app))?;
        let elapsed = last_poll.elapsed();
        let wait = if app.paused || elapsed >= interval {
            Duration::from_millis(50)
        } else {
            (interval - elapsed).min(Duration::from_millis(100))
        };
        if event::poll(wait)? {
            match event::read()? {
                Event::Key(key) if key.kind == KeyEventKind::Press => match app.handle_key(key) {
                    Action::Quit => return Ok(()),
                    Action::Refresh => {
                        if !app.paused {
                            app.set_result(fetch_activity(&app.socket));
                            last_poll = Instant::now();
                        }
                        terminal.draw(|frame| ui::render(frame, app))?;
                    }
                    Action::Pause(paused) => {
                        if paused {
                            last_poll = Instant::now();
                        } else {
                            app.set_result(fetch_activity(&app.socket));
                            last_poll = Instant::now();
                        }
                        terminal.draw(|frame| ui::render(frame, app))?;
                    }
                    Action::None => {}
                },
                _ => {}
            }
        }
        if !app.paused && last_poll.elapsed() >= interval {
            app.set_result(fetch_activity(&app.socket));
            last_poll = Instant::now();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_defaults_and_flags() {
        let options = parse_args(Vec::<String>::new()).unwrap();
        assert!(options.socket.is_none());
        assert_eq!(options.interval_ms, DEFAULT_INTERVAL_MS);

        let options =
            parse_args(["--socket", "/tmp/m.sock", "--interval-ms", "250"].map(String::from))
                .unwrap();
        assert_eq!(options.socket.unwrap(), PathBuf::from("/tmp/m.sock"));
        assert_eq!(options.interval_ms, 250);

        let options =
            parse_args(["--socket=/run/monkey.sock", "--interval-ms=500"].map(String::from))
                .unwrap();
        assert_eq!(options.socket.unwrap(), PathBuf::from("/run/monkey.sock"));
        assert_eq!(options.interval_ms, 500);
    }

    #[test]
    fn refuses_bad_arguments() {
        assert!(parse_args(["--threads", "4"].map(String::from)).is_err());
        assert!(parse_args(["--interval-ms", "0"].map(String::from)).is_err());
        assert!(parse_args(["--interval-ms", "fast"].map(String::from)).is_err());
        assert!(parse_args(["--socket"].map(String::from)).is_err());
    }
}
