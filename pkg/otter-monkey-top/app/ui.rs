//! Application state and the ratatui rendering of every view.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph};
use ratatui::Frame;

use crate::model::{Ask, Completed, Dispatch, EngineState, Routine, Snapshot, Wake, Work};

pub const TAB_NAMES: [&str; 7] = [
    "Health",
    "Roster",
    "Works",
    "Dispatches",
    "Inbox",
    "Routines",
    "Done",
];

const MUTED: Color = Color::Rgb(154, 166, 173);
const COPPER: Color = Color::Rgb(201, 138, 94);
const OK: Color = Color::Rgb(127, 176, 105);
const DANGER: Color = Color::Rgb(226, 167, 154);
const SURFACE: Color = Color::Rgb(58, 72, 82);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    None,
    Refresh,
    Pause(bool),
    Quit,
}

pub struct App {
    pub socket: PathBuf,
    pub interval_ms: u64,
    pub snapshot: Option<Snapshot>,
    pub last_error: Option<String>,
    pub last_ok: Option<Instant>,
    pub last_attempt: Option<Instant>,
    pub paused: bool,
    pub tab: usize,
    pub scroll: [usize; 7],
    pub help: bool,
    pub quit: bool,
}

impl App {
    pub fn new(socket: PathBuf, interval_ms: u64) -> Self {
        Self {
            socket,
            interval_ms,
            snapshot: None,
            last_error: None,
            last_ok: None,
            last_attempt: None,
            paused: false,
            tab: 0,
            scroll: [0; 7],
            help: false,
            quit: false,
        }
    }

    pub fn set_result(&mut self, result: Result<Snapshot, String>) {
        self.last_attempt = Some(Instant::now());
        match result {
            Ok(snapshot) => {
                self.snapshot = Some(snapshot);
                self.last_ok = Some(Instant::now());
                self.last_error = None;
            }
            Err(error) => {
                self.last_error = Some(error);
            }
        }
    }

    pub fn connected(&self) -> bool {
        self.snapshot.is_some() && self.last_error.is_none()
    }

    pub fn handle_key(&mut self, key: KeyEvent) -> Action {
        if key.modifiers.contains(KeyModifiers::CONTROL)
            && matches!(key.code, KeyCode::Char('c') | KeyCode::Char('C'))
        {
            self.quit = true;
            return Action::Quit;
        }
        if self.help {
            match key.code {
                KeyCode::Char('?') | KeyCode::Esc | KeyCode::Char('q') | KeyCode::Enter => {
                    self.help = false;
                }
                _ => {}
            }
            return Action::None;
        }
        match key.code {
            KeyCode::Char('q') | KeyCode::Esc => {
                self.quit = true;
                Action::Quit
            }
            KeyCode::Char('c') if key.modifiers.contains(KeyModifiers::CONTROL) => {
                self.quit = true;
                Action::Quit
            }
            KeyCode::Char('?') | KeyCode::Char('h') => {
                self.help = true;
                Action::None
            }
            KeyCode::Char('r') => Action::Refresh,
            KeyCode::Char('p') | KeyCode::Char(' ') => {
                self.paused = !self.paused;
                Action::Pause(self.paused)
            }
            KeyCode::Tab => {
                self.tab = (self.tab + 1) % TAB_NAMES.len();
                Action::None
            }
            KeyCode::BackTab => {
                self.tab = (self.tab + TAB_NAMES.len() - 1) % TAB_NAMES.len();
                Action::None
            }
            KeyCode::Char(c @ '1'..='7') => {
                self.tab = (c as usize) - ('1' as usize);
                Action::None
            }
            KeyCode::Up | KeyCode::Char('k') => {
                self.scroll[self.tab] = self.scroll[self.tab].saturating_sub(1);
                Action::None
            }
            KeyCode::Down | KeyCode::Char('j') => {
                self.scroll[self.tab] = self.scroll[self.tab].saturating_add(1);
                Action::None
            }
            KeyCode::PageUp => {
                self.scroll[self.tab] = self.scroll[self.tab].saturating_sub(10);
                Action::None
            }
            KeyCode::PageDown => {
                self.scroll[self.tab] = self.scroll[self.tab].saturating_add(10);
                Action::None
            }
            KeyCode::Home => {
                self.scroll[self.tab] = 0;
                Action::None
            }
            KeyCode::End => {
                self.scroll[self.tab] = usize::MAX / 2;
                Action::None
            }
            _ => Action::None,
        }
    }
}

pub fn render(frame: &mut Frame, app: &mut App) {
    let area = frame.area();
    if area.width == 0 || area.height == 0 {
        return;
    }
    if area.height <= 4 {
        let lines = if app.help {
            help_lines()
        } else {
            body_lines(app)
        };
        let visible = visible_lines(&lines, &mut app.scroll[app.tab], area.height as usize);
        frame.render_widget(Paragraph::new(visible), area);
        return;
    }

    let header_h = if area.height >= 10 { 3u16 } else { 1u16 };
    let tabs_h = if area.height >= 8 { 1u16 } else { 0u16 };
    let footer_h = 1u16;
    let body_h = area.height.saturating_sub(header_h + tabs_h + footer_h);

    let header = Rect::new(area.x, area.y, area.width, header_h);
    let tabs = Rect::new(area.x, area.y + header_h, area.width, tabs_h);
    let body = Rect::new(area.x, area.y + header_h + tabs_h, area.width, body_h);
    let footer = Rect::new(
        area.x,
        area.y + area.height - footer_h,
        area.width,
        footer_h,
    );

    frame.render_widget(Paragraph::new(header_lines(app)), header);
    if tabs_h > 0 {
        frame.render_widget(Paragraph::new(tab_lines(app)), tabs);
    }
    if app.help {
        let lines = help_lines();
        let visible = visible_lines(&lines, &mut app.scroll[app.tab], body.height as usize);
        frame.render_widget(Paragraph::new(visible), body);
        if area.width >= 40 && area.height >= 14 {
            let popup = centered(
                area,
                60.min(area.width.saturating_sub(2)),
                16.min(area.height.saturating_sub(2)),
            );
            frame.render_widget(Clear, popup);
            let block = Block::default()
                .borders(Borders::ALL)
                .border_style(Style::default().fg(COPPER))
                .title(" Keys ");
            frame.render_widget(Paragraph::new(help_lines()).block(block), popup);
        }
    } else {
        let lines = body_lines(app);
        let visible = visible_lines(&lines, &mut app.scroll[app.tab], body.height as usize);
        frame.render_widget(Paragraph::new(visible), body);
    }
    frame.render_widget(Paragraph::new(footer_line(app)), footer);
}

fn centered(area: Rect, width: u16, height: u16) -> Rect {
    Rect::new(
        area.x + (area.width.saturating_sub(width)) / 2,
        area.y + (area.height.saturating_sub(height)) / 2,
        width.min(area.width),
        height.min(area.height),
    )
}

fn visible_lines(lines: &[Line<'static>], scroll: &mut usize, height: usize) -> Vec<Line<'static>> {
    let max_scroll = lines.len().saturating_sub(height);
    if *scroll > max_scroll {
        *scroll = max_scroll;
    }
    if height == 0 {
        return Vec::new();
    }
    lines.iter().skip(*scroll).take(height).cloned().collect()
}

fn style(color: Color) -> Style {
    Style::default().fg(color)
}

fn bold(color: Color) -> Style {
    Style::default().fg(color).add_modifier(Modifier::BOLD)
}

fn dim() -> Style {
    style(MUTED)
}

fn line(spans: Vec<Span<'static>>) -> Line<'static> {
    Line::from(spans)
}

fn plain(text: impl Into<String>) -> Line<'static> {
    Line::from(text.into())
}

fn clean(text: &str) -> String {
    text.replace(['\r', '\n', '\t'], " ")
}

fn clip(text: &str, max: usize) -> String {
    let clean = clean(text);
    if clean.chars().count() <= max {
        return clean;
    }
    let mut out: String = clean.chars().take(max.saturating_sub(1)).collect();
    out.push('…');
    out
}

fn short(id: &str) -> String {
    if id.chars().count() > 12 {
        let prefix: String = id.chars().take(8).collect();
        format!("{prefix}…")
    } else {
        id.to_string()
    }
}

pub fn format_duration_ms(ms: u64) -> String {
    if ms < 1_000 {
        format!("{ms}ms")
    } else if ms < 60_000 {
        format!("{:.1}s", ms as f64 / 1_000.0)
    } else if ms < 3_600_000 {
        let mins = ms / 60_000;
        let secs = (ms % 60_000) / 1_000;
        format!("{mins}m{secs:02}s")
    } else {
        let hours = ms / 3_600_000;
        let mins = (ms % 3_600_000) / 60_000;
        format!("{hours}h{mins:02}m")
    }
}

fn format_every(secs: u64) -> String {
    if secs < 60 {
        format!("{secs}s")
    } else if secs < 3600 {
        format!("{}m", secs / 60)
    } else if secs.is_multiple_of(3600) {
        format!("{}h", secs / 3600)
    } else {
        format!("{}h{}m", secs / 3600, (secs % 3600) / 60)
    }
}

fn status_style(value: &str) -> Style {
    match value {
        "ok" | "settled" | "idle" | "done" => style(OK),
        "working" | "running" => bold(COPPER),
        "waiting" | "queued" => style(COPPER),
        "failed" | "missing_binary" | "logged_out" | "not_supported" | "incompatible"
        | "timeout" | "error" | "cancelled" => style(DANGER),
        _ => dim(),
    }
}

fn header_lines(app: &App) -> Vec<Line<'static>> {
    let mut lines = Vec::new();
    let connection = if app.connected() {
        Span::styled("connected", style(OK))
    } else if app.snapshot.is_some() {
        Span::styled("disconnected (showing last good snapshot)", style(DANGER))
    } else {
        Span::styled("disconnected", style(DANGER))
    };
    let mut first = vec![
        Span::styled("otter-monkey-top", bold(COPPER)),
        Span::raw("  "),
        connection,
        Span::raw("  "),
        Span::styled(app.socket.display().to_string(), dim()),
    ];
    if app.paused {
        first.push(Span::raw("  "));
        first.push(Span::styled("PAUSED", bold(COPPER)));
    }
    lines.push(line(first));

    if let Some(snapshot) = &app.snapshot {
        let health = &snapshot.health;
        let selected = health
            .engine
            .selected
            .clone()
            .unwrap_or_else(|| "none".to_string());
        let selected_state = health
            .engine
            .states
            .iter()
            .find(|state| state.selected)
            .map(|state| state.status.clone())
            .unwrap_or_else(|| "n/a".to_string());
        let mut spans = vec![
            Span::styled("monkeyd ", dim()),
            Span::styled(
                if health.version.is_empty() {
                    "?".to_string()
                } else {
                    health.version.clone()
                },
                bold(Color::Reset),
            ),
            Span::styled("  uptime ", dim()),
            Span::raw(format_duration_ms(health.uptime_ms)),
            Span::styled("  live ", dim()),
            Span::raw(health.live_turns.to_string()),
            Span::styled("  engine ", dim()),
            Span::raw(selected.clone()),
            Span::raw(" ("),
            Span::styled(selected_state.clone(), status_style(&selected_state)),
            Span::raw(")"),
        ];
        if !snapshot.generated_at.is_empty() {
            spans.push(Span::styled("  snapshot ", dim()));
            spans.push(Span::raw(snapshot.generated_at.clone()));
        }
        if let Some(error) = &app.last_error {
            spans.push(Span::raw("  "));
            spans.push(Span::styled(clip(error, 70), style(DANGER)));
        }
        lines.push(line(spans));
    } else {
        let mut spans = vec![Span::styled("waiting for monkeyd", dim())];
        if let Some(error) = &app.last_error {
            spans.push(Span::raw("  "));
            spans.push(Span::styled(clip(error, 100), style(DANGER)));
        }
        lines.push(line(spans));
    }
    lines
}

fn tab_lines(app: &App) -> Vec<Line<'static>> {
    let mut spans = Vec::new();
    for (index, name) in TAB_NAMES.iter().enumerate() {
        if index > 0 {
            spans.push(Span::raw("  "));
        }
        let label = format!(" {} {} ", index + 1, name);
        if index == app.tab {
            spans.push(Span::styled(
                label,
                Style::default()
                    .fg(Color::Black)
                    .bg(COPPER)
                    .add_modifier(Modifier::BOLD),
            ));
        } else {
            spans.push(Span::styled(label, dim()));
        }
    }
    vec![line(spans)]
}

fn footer_line(app: &App) -> Line<'static> {
    let offset = app.scroll[app.tab];
    let mut text = format!(
        "[1-7/Tab] view  [↑↓/PgUp/PgDn] scroll  [r] refresh  [p] {}  [?] help  [q] quit",
        if app.paused { "resume" } else { "pause" }
    );
    if offset > 0 {
        text.push_str(&format!("   offset {}", offset + 1));
    }
    if app.paused {
        text.push_str("   PAUSED");
    }
    Line::from(Span::styled(text, dim()))
}

fn help_lines() -> Vec<Line<'static>> {
    [
        (
            "1-7",
            "jump to a view (Health, Roster, Works, Dispatches, Inbox, Routines, Done)",
        ),
        ("Tab / Shift-Tab", "next / previous view"),
        ("Up/Down or k/j", "scroll one line"),
        ("PgUp/PgDn", "scroll ten lines"),
        ("Home/End", "top / bottom"),
        ("r", "poll /activity now"),
        ("p or Space", "pause / resume polling"),
        ("?", "toggle this help"),
        ("q / Esc / Ctrl-C", "quit and restore the terminal"),
    ]
    .into_iter()
    .map(|(key, what)| {
        line(vec![
            Span::styled(format!("{key:<18}"), bold(COPPER)),
            Span::raw(what),
        ])
    })
    .collect()
}

fn body_lines(app: &App) -> Vec<Line<'static>> {
    if app.help {
        return help_lines();
    }
    let Some(snapshot) = &app.snapshot else {
        return disconnected_lines(app);
    };
    let mut lines = Vec::new();
    match app.tab {
        0 => health_lines(snapshot, &mut lines),
        1 => roster_lines(snapshot, &mut lines),
        2 => works_lines(snapshot, &mut lines),
        3 => dispatches_lines(snapshot, &mut lines),
        4 => inbox_lines(snapshot, &mut lines),
        5 => routines_lines(snapshot, &mut lines),
        6 => done_lines(snapshot, &mut lines),
        _ => {}
    }
    lines
}

fn disconnected_lines(app: &App) -> Vec<Line<'static>> {
    let error = app
        .last_error
        .clone()
        .unwrap_or_else(|| "no snapshot yet".to_string());
    vec![
        plain(""),
        line(vec![Span::styled("DISCONNECTED", bold(DANGER))]),
        plain(format!("  socket:  {}", app.socket.display())),
        plain(format!("  error:   {}", clean(&error))),
        plain(format!(
            "  retrying every {}s (r = retry now, q = quit)",
            app.interval_ms as f64 / 1000.0
        )),
        plain(""),
        plain(
            "  The TUI keeps retrying and keeps the last good snapshot when one arrived before the outage.",
        ),
    ]
}

fn health_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    let health = &snapshot.health;
    let engine = &health.engine;
    lines.push(section("Daemon"));
    lines.push(kv(
        "version",
        if health.version.is_empty() {
            "-"
        } else {
            &health.version
        },
    ));
    lines.push(kv("uptime", &format_duration_ms(health.uptime_ms)));
    lines.push(kv(
        "started_at",
        health.started_at.as_deref().unwrap_or("-"),
    ));
    lines.push(kv("live_turns", &health.live_turns.to_string()));
    if !snapshot.generated_at.is_empty() {
        lines.push(kv("generated_at", &snapshot.generated_at));
    }
    if !matches!(snapshot.snapshot_version, 0 | 1) {
        lines.push(kv(
            "snapshot_version",
            &format!(
                "{} (newer than this build understands)",
                snapshot.snapshot_version
            ),
        ));
    }
    lines.push(plain(""));
    lines.push(section("Engine"));
    let selected = engine
        .selected
        .as_deref()
        .unwrap_or("none (plain model endpoint)");
    lines.push(kv("selected", selected));
    lines.push(kv("managed", if engine.managed { "yes" } else { "no" }));
    lines.push(kv(
        "omp_version_status",
        if engine.omp_version_status.is_empty() {
            "-"
        } else {
            &engine.omp_version_status
        },
    ));
    lines.push(kv("probe_ttl_secs", &engine.probe_ttl_secs.to_string()));
    if let Some(error) = &engine.config_error {
        lines.push(line(vec![
            Span::styled("config_error:  ", bold(DANGER)),
            Span::styled(clean(error), style(DANGER)),
        ]));
    }
    lines.push(plain(""));
    lines.push(line(vec![
        Span::styled(
            format!(
                "  {:<14} {:<18} {:<14} {:<12} ",
                "kind", "label", "status", "version"
            ),
            bold(COPPER),
        ),
        Span::styled("detail", bold(COPPER)),
    ]));
    for state in &engine.states {
        lines.push(engine_line(state));
    }
    if engine.states.is_empty() {
        lines.push(plain("  no engine states in the snapshot"));
    }
    let working = snapshot
        .roster
        .bots
        .iter()
        .flat_map(|bot| bot.threads.iter())
        .filter(|thread| thread.status == "working")
        .count();
    let waiting = snapshot
        .roster
        .bots
        .iter()
        .flat_map(|bot| bot.threads.iter())
        .filter(|thread| thread.status == "waiting")
        .count();
    let unread: u64 = snapshot
        .roster
        .bots
        .iter()
        .flat_map(|bot| bot.threads.iter())
        .map(|thread| thread.unread_count)
        .sum();
    lines.push(plain(""));
    lines.push(section("At a glance"));
    lines.push(kv(
        "roster",
        &format!(
            "{} bots, {} threads ({} working, {} waiting, {} unread)",
            snapshot.roster.bots.len(),
            snapshot
                .roster
                .bots
                .iter()
                .map(|bot| bot.threads.len())
                .sum::<usize>(),
            working,
            waiting,
            unread
        ),
    ));
    lines.push(kv("works", &snapshot.works.len().to_string()));
    let active: usize = snapshot
        .dispatches
        .bots
        .iter()
        .map(|bot| bot.active.len())
        .sum();
    let recent: usize = snapshot
        .dispatches
        .bots
        .iter()
        .map(|bot| bot.recent.len())
        .sum();
    lines.push(kv(
        "dispatches",
        &format!("{active} active, {recent} recent shown"),
    ));
    lines.push(kv(
        "inbox",
        &format!(
            "{} child questions, {} escalations, {} open asks",
            snapshot.questions.pending_child_questions.len(),
            snapshot.questions.open_escalations.len(),
            snapshot.asks.open.len()
        ),
    ));
    lines.push(kv(
        "routines",
        &format!(
            "{} routines, {} recent wakes (run history stored: {})",
            snapshot.routines.routines.len(),
            snapshot.routines.recent_wakes.len(),
            if snapshot.routines.run_history_stored {
                "yes"
            } else {
                "no"
            }
        ),
    ));
    lines.push(kv(
        "recently_completed",
        &snapshot.recently_completed.len().to_string(),
    ));
}

fn engine_line(state: &EngineState) -> Line<'static> {
    let marker = if state.selected { "*" } else { " " };
    let label = if state.label.is_empty() {
        state.kind.clone()
    } else {
        state.label.clone()
    };
    let version = state.version.clone().unwrap_or_else(|| "-".to_string());
    let detail = state.detail.clone().unwrap_or_default();
    line(vec![
        Span::styled(
            format!(
                "{marker} {:<14} {:<18} ",
                clip(&state.kind, 14),
                clip(&label, 18)
            ),
            if state.selected {
                bold(OK)
            } else {
                Style::default()
            },
        ),
        Span::styled(
            format!("{:<18}", clip(&state.status, 18)),
            status_style(&state.status),
        ),
        Span::raw(format!(" {:<14} ", clip(&version, 14))),
        Span::styled(clip(&detail, 60), dim()),
    ])
}

fn roster_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    if snapshot.roster.bots.is_empty() {
        lines.push(empty("no bots in roster"));
        return;
    }
    for bot in &snapshot.roster.bots {
        let kind = if bot.kind.is_empty() {
            "bot"
        } else {
            &bot.kind
        };
        lines.push(line(vec![
            Span::styled(
                format!(
                    "{} {}",
                    if bot.name.is_empty() {
                        "(unnamed)"
                    } else {
                        &bot.name
                    },
                    if bot.is_root { "(root)" } else { "" }
                ),
                bold(COPPER),
            ),
            Span::raw(format!("  [{}]  {}", kind, bot.id)),
            Span::styled(format!("  {} threads", bot.threads.len()), dim()),
        ]));
        if bot.threads.is_empty() {
            lines.push(plain("    (no threads)"));
        }
        for thread in &bot.threads {
            let project = thread.project.as_deref().unwrap_or("-");
            let unread = if thread.unread {
                format!("yes ({})", thread.unread_count)
            } else {
                format!("no ({})", thread.unread_count)
            };
            lines.push(line(vec![
                Span::raw("    thread "),
                Span::raw(thread.id.clone()),
                Span::styled("  project ", dim()),
                Span::raw(project.to_string()),
                Span::styled("  status ", dim()),
                Span::styled(
                    if thread.status.is_empty() {
                        "?".to_string()
                    } else {
                        thread.status.clone()
                    },
                    status_style(&thread.status),
                ),
                Span::styled("  unread ", dim()),
                Span::styled(unread, if thread.unread { style(COPPER) } else { dim() }),
                Span::styled("  open asks ", dim()),
                Span::styled(
                    thread.open_asks.to_string(),
                    if thread.open_asks > 0 {
                        style(COPPER)
                    } else {
                        dim()
                    },
                ),
            ]));
        }
        lines.push(plain(""));
    }
}

fn works_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    if snapshot.works.is_empty() {
        lines.push(empty("nothing in flight - no live turns or dispatch works"));
        return;
    }
    for work in &snapshot.works {
        push_work(snapshot, work, lines);
        lines.push(plain(""));
    }
}

fn push_work(snapshot: &Snapshot, work: &Work, lines: &mut Vec<Line<'static>>) {
    let view = &work.view;
    let kind = if work.kind.is_empty() {
        "work".to_string()
    } else {
        work.kind.clone()
    };
    let status = if work.status.is_empty() {
        "?".to_string()
    } else {
        work.status.clone()
    };
    let bot = snapshot.bot_name(&work.bot);
    lines.push(line(vec![
        Span::styled(format!("[{kind}] "), bold(COPPER)),
        Span::styled(
            format!("{bot} / {}", short(&work.thread)),
            bold(Color::Reset),
        ),
        Span::styled("  status ", dim()),
        Span::styled(status.clone(), status_style(&status)),
        if let Some(work_id) = &view.work {
            Span::raw(format!("  work {}", work_id))
        } else {
            Span::raw(String::new())
        },
        Span::styled(
            format!(
                "  streaming={} settled={} pending_async={}",
                view.streaming, view.settled, view.has_pending_async_work
            ),
            dim(),
        ),
    ]));
    let mut meta = Vec::new();
    if let Some(project) = &work.project {
        meta.push(format!("project {project}"));
    }
    if let Some(started) = &view.started_at {
        meta.push(format!("started {started}"));
    }
    if let Some(percent) = view.context_percent {
        meta.push(format!("context {:.0}%", percent));
    }
    if let Some(queued) = &view.queued {
        meta.push(format!("queued {queued}"));
    }
    if let Some(message) = &view.message_id {
        meta.push(format!("message {message}"));
    }
    if !meta.is_empty() {
        lines.push(plain(format!("  {}", meta.join("  "))));
    }
    if let Some(text) = view.text.as_deref().filter(|text| !text.is_empty()) {
        lines.push(line(vec![
            Span::styled("  text: ", dim()),
            Span::raw(clip(text, 160)),
        ]));
    }
    if let Some(thinking) = view.thinking.as_deref().filter(|text| !text.is_empty()) {
        lines.push(line(vec![
            Span::styled("  thinking: ", dim()),
            Span::styled(clip(thinking, 160), style(MUTED)),
        ]));
    }
    for block in &view.thinking_blocks {
        let duration = block
            .duration_ms
            .map(format_duration_ms)
            .unwrap_or_else(|| "-".to_string());
        lines.push(line(vec![
            Span::styled(format!("  thinking block ({duration}): "), dim()),
            Span::styled(
                clip(block.text.as_deref().unwrap_or("-"), 160),
                style(MUTED),
            ),
        ]));
    }
    if let Some(progress) = &view.progress {
        let mut parts = vec![format!("steps {}", progress.steps)];
        if let Some(last_tool) = &progress.last_tool {
            parts.push(format!("last_tool {last_tool}"));
        }
        if let Some(last_activity) = &progress.last_activity {
            parts.push(format!("last_activity {}", clip(last_activity, 80)));
        }
        lines.push(line(vec![
            Span::styled("  progress: ", dim()),
            Span::raw(parts.join("  ")),
        ]));
    }
    let done_tools = view.tools.iter().filter(|tool| tool.done).count();
    let failed_tools = view
        .tools
        .iter()
        .filter(|tool| tool.status.as_deref() == Some("failed") || tool.exit_code.unwrap_or(0) != 0)
        .count();
    lines.push(line(vec![
        Span::styled("  tools: ", dim()),
        Span::raw(format!(
            "{} total, {done_tools} done, {failed_tools} failed",
            view.tools.len()
        )),
    ]));
    for tool in &view.tools {
        let state = match (tool.done, tool.status.as_deref()) {
            (false, _) => "running".to_string(),
            (true, Some(status)) => status.to_string(),
            (true, None) => "done".to_string(),
        };
        let mut spans = vec![
            Span::styled("    ", dim()),
            Span::styled(format!("{:<10}", clip(&tool.name, 10)), bold(Color::Reset)),
            Span::raw(format!(
                " {:<32}",
                clip(tool.summary.as_deref().unwrap_or("-"), 32)
            )),
            Span::raw(" "),
            Span::styled(format!("{:<8}", state), status_style(&state)),
        ];
        if let Some(duration) = tool.duration_ms {
            spans.push(Span::raw(format!(" {}", format_duration_ms(duration))));
        }
        if let Some(exit) = tool.exit_code {
            spans.push(Span::raw(format!(" exit {exit}")));
        }
        if let Some(tail) = tool.tail.as_deref().filter(|tail| !tail.is_empty()) {
            spans.push(Span::styled(format!("  {}", clip(tail, 60)), dim()));
        }
        lines.push(line(spans));
    }
}

fn dispatches_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    let any = snapshot
        .dispatches
        .bots
        .iter()
        .any(|bot| !bot.active.is_empty() || !bot.recent.is_empty());
    if !any {
        lines.push(empty("no dispatches in the snapshot"));
        return;
    }
    for bot in &snapshot.dispatches.bots {
        if bot.active.is_empty() && bot.recent.is_empty() {
            continue;
        }
        let name = if bot.name.is_empty() {
            format!("(unlisted bot {})", short(&bot.bot))
        } else if bot.bot.is_empty() {
            bot.name.clone()
        } else {
            format!("{} ({})", bot.name, short(&bot.bot))
        };
        lines.push(line(vec![
            Span::styled(name, bold(COPPER)),
            Span::styled(
                format!(
                    "  [{}]  total {}  active {}  recent {}  limit {}/bot",
                    bot.kind.as_deref().unwrap_or("-"),
                    bot.total,
                    bot.active.len(),
                    bot.recent.len(),
                    snapshot.dispatches.per_bot_limit
                ),
                dim(),
            ),
        ]));
        for dispatch in &bot.active {
            push_dispatch(dispatch, lines);
        }
        for dispatch in &bot.recent {
            push_dispatch(dispatch, lines);
        }
        lines.push(plain(""));
    }
}

fn push_dispatch(dispatch: &Dispatch, lines: &mut Vec<Line<'static>>) {
    let state = if dispatch.state.is_empty() {
        "?"
    } else {
        &dispatch.state
    };
    let mut spans = vec![
        Span::raw("  "),
        Span::styled(format!("{:<9}", state), status_style(state)),
        Span::raw(" "),
        Span::styled(dispatch.id.clone(), bold(Color::Reset)),
        Span::styled("  at ", dim()),
        Span::raw(if dispatch.at.is_empty() {
            "-".to_string()
        } else {
            dispatch.at.clone()
        }),
    ];
    if let Some(duration) = dispatch.duration_ms {
        spans.push(Span::styled("  dur ", dim()));
        spans.push(Span::raw(format_duration_ms(duration)));
    }
    if let Some(branch) = &dispatch.branch {
        spans.push(Span::styled("  branch ", dim()));
        spans.push(Span::raw(branch.clone()));
    }
    if let Some(cost) = dispatch.cost {
        spans.push(Span::styled("  cost ", dim()));
        spans.push(Span::raw(format!("${cost:.4}")));
    }
    if dispatch.applied {
        spans.push(Span::styled("  applied", style(OK)));
    }
    lines.push(line(spans));

    if let Some(issue) = dispatch
        .issue_qualified_id
        .as_deref()
        .or(dispatch.issue.as_deref())
    {
        lines.push(line(vec![
            Span::styled("    issue: ", dim()),
            Span::raw(issue.to_string()),
        ]));
    }
    lines.push(line(vec![
        Span::styled("    assignment: ", dim()),
        Span::raw(clip(&dispatch.assignment, 140)),
    ]));
    if let Some(summary) = dispatch.summary.as_deref().filter(|text| !text.is_empty()) {
        lines.push(line(vec![
            Span::styled("    result: ", dim()),
            Span::raw(clip(summary, 140)),
        ]));
    }
    if let Some(reason) = dispatch.reason.as_deref().filter(|text| !text.is_empty()) {
        lines.push(line(vec![
            Span::styled("    reason: ", bold(DANGER)),
            Span::styled(clip(reason, 140), style(DANGER)),
        ]));
    }
    if let Some(progress) = &dispatch.progress {
        let tools = progress
            .tools
            .iter()
            .map(|tool| tool.name.clone())
            .collect::<Vec<_>>()
            .join(", ");
        let mut spans = vec![Span::styled("    progress: ", dim())];
        if let Some(text) = progress.text.as_deref() {
            spans.push(Span::raw(clip(text, 100)));
        }
        if !tools.is_empty() {
            spans.push(Span::raw(format!(" (tools: {tools})")));
        }
        lines.push(line(spans));
    }
    if let Some(pull) = &dispatch.pull {
        lines.push(line(vec![
            Span::styled("    pull: ", dim()),
            Span::raw(format!(
                "{} {}",
                pull.number
                    .map(|number| format!("#{number}"))
                    .unwrap_or_else(|| "#?".to_string()),
                pull.url.clone().unwrap_or_default()
            )),
        ]));
    }
}

fn inbox_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    lines.push(section(&format!(
        "Pending child questions ({})",
        snapshot.questions.pending_child_questions.len()
    )));
    if snapshot.questions.pending_child_questions.is_empty() {
        lines.push(plain("  none"));
    }
    for question in &snapshot.questions.pending_child_questions {
        lines.push(line(vec![
            Span::raw("  ? "),
            Span::styled(clean(&question.question), bold(Color::Reset)),
            Span::styled(format!("  [{}]", short(&question.id)), dim()),
        ]));
        lines.push(line(vec![
            Span::styled("    parent ", dim()),
            Span::raw(format!(
                "{}/{}",
                snapshot.bot_name(&question.parent_bot),
                short(&question.parent_thread)
            )),
            Span::styled("  origin ", dim()),
            Span::raw(snapshot.bot_name(&question.origin_bot)),
            Span::styled("  dispatch ", dim()),
            Span::raw(question.dispatch.clone().unwrap_or_else(|| "-".to_string())),
            Span::styled("  thread ", dim()),
            Span::raw(question.thread.clone().unwrap_or_else(|| "-".to_string())),
        ]));
    }
    lines.push(plain(""));
    lines.push(section(&format!(
        "Open escalations ({})",
        snapshot.questions.open_escalations.len()
    )));
    if snapshot.questions.open_escalations.is_empty() {
        lines.push(plain("  none"));
    }
    for ask in &snapshot.questions.open_escalations {
        push_ask(ask, lines, "  ! ");
    }
    lines.push(plain(""));
    lines.push(section(&format!(
        "Open asks ({})",
        snapshot.asks.open.len()
    )));
    if snapshot.asks.open.is_empty() {
        lines.push(plain("  none"));
    }
    for ask in &snapshot.asks.open {
        push_ask(ask, lines, "  - ");
    }
}

fn push_ask(ask: &Ask, lines: &mut Vec<Line<'static>>, marker: &str) {
    let mut spans = vec![
        Span::raw(marker.to_string()),
        Span::styled(clean(&ask.title), bold(Color::Reset)),
        Span::styled(format!("  [{}]", ask.id), dim()),
    ];
    if !ask.at.is_empty() {
        spans.push(Span::styled("  at ", dim()));
        spans.push(Span::raw(ask.at.clone()));
    }
    if let Some(answer) = &ask.answer {
        spans.push(Span::styled("  answer ", dim()));
        spans.push(Span::raw(answer.clone()));
    }
    lines.push(line(spans));
    let bot = ask.bot.clone().or_else(|| ask.captain.clone());
    let mut meta = Vec::new();
    if let Some(bot) = bot {
        meta.push(format!("bot {bot}"));
    }
    if let Some(project) = &ask.project {
        meta.push(format!("project {project}"));
    }
    if let Some(thread) = &ask.thread {
        meta.push(format!("thread {thread}"));
    }
    if let Some(resolution) = &ask.resolution {
        meta.push(format!("resolution {resolution}"));
    }
    if !meta.is_empty() {
        lines.push(plain(format!("    {}", meta.join("  "))));
    }
    if let Some(detail) = ask.detail.as_deref().filter(|text| !text.is_empty()) {
        lines.push(line(vec![
            Span::styled("    detail: ", dim()),
            Span::raw(clip(detail, 140)),
        ]));
    }
    if !ask.options.is_empty() {
        lines.push(line(vec![
            Span::styled("    options: ", dim()),
            Span::raw(
                ask.options
                    .iter()
                    .map(|option| format!("[{option}]"))
                    .collect::<Vec<_>>()
                    .join(" "),
            ),
        ]));
    }
    if let Some(proposal) = &ask.proposal {
        let name = proposal
            .get("name")
            .and_then(|value| value.as_str())
            .unwrap_or("?");
        let state = proposal
            .get("state")
            .and_then(|value| value.as_str())
            .unwrap_or("?");
        lines.push(line(vec![
            Span::styled("    proposal: ", dim()),
            Span::raw(format!("{name} ({state})")),
        ]));
    }
}

fn routines_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    let section = &snapshot.routines;
    if section.run_history_stored {
        lines.push(section_header("Run history stored: yes"));
    } else {
        lines.push(line(vec![
            Span::styled("Run history stored: ", bold(COPPER)),
            Span::styled("false", bold(DANGER)),
            Span::styled(" - ", dim()),
            Span::styled(clip(&section.note, 150), dim()),
        ]));
    }
    lines.push(plain(""));
    lines.push(section_header(&format!(
        "Routines ({})",
        section.routines.len()
    )));
    if section.routines.is_empty() {
        lines.push(plain("  none"));
    }
    for routine in &section.routines {
        push_routine(routine, lines);
    }
    lines.push(plain(""));
    lines.push(section_header(&format!(
        "Recent wakes ({})",
        section.recent_wakes.len()
    )));
    if section.recent_wakes.is_empty() {
        lines.push(plain("  none"));
    }
    for wake in &section.recent_wakes {
        push_wake(wake, lines);
    }
}

fn push_routine(routine: &Routine, lines: &mut Vec<Line<'static>>) {
    let project = if routine.project_name.is_empty() {
        routine.project.clone()
    } else {
        routine.project_name.clone()
    };
    lines.push(line(vec![
        Span::styled(
            format!("  {} / {}", project, routine.name),
            bold(Color::Reset),
        ),
        Span::styled("  every ", dim()),
        Span::raw(format_every(routine.every_secs)),
        Span::styled("  enabled ", dim()),
        Span::styled(
            if routine.enabled { "yes" } else { "no" },
            if routine.enabled { style(OK) } else { dim() },
        ),
        Span::styled("  due ", dim()),
        Span::styled(
            if routine.due { "now" } else { "no" },
            if routine.due { bold(COPPER) } else { dim() },
        ),
    ]));
    lines.push(line(vec![
        Span::styled("    last run ", dim()),
        Span::raw(
            routine
                .last_run_at
                .clone()
                .or_else(|| routine.last_run_ms.map(|ms| format!("{ms}ms")))
                .unwrap_or_else(|| "never".to_string()),
        ),
        Span::styled("  next due ", dim()),
        Span::raw(
            routine
                .next_run_ms
                .map(|ms| format!("{ms} (epoch ms)"))
                .unwrap_or_else(|| "not scheduled yet".to_string()),
        ),
    ]));
    if !routine.prompt.is_empty() {
        lines.push(line(vec![
            Span::styled("    prompt: ", dim()),
            Span::raw(clip(&routine.prompt, 140)),
        ]));
    }
}

fn push_wake(wake: &Wake, lines: &mut Vec<Line<'static>>) {
    let routine = wake.routine.as_deref().unwrap_or("(unmatched routine)");
    lines.push(line(vec![
        Span::raw("  "),
        Span::raw(if wake.at.is_empty() {
            "-".to_string()
        } else {
            wake.at.clone()
        }),
        Span::styled("  ", dim()),
        Span::styled(routine.to_string(), bold(COPPER)),
        Span::styled(
            format!(
                "  project {}  bot {}  thread {}",
                wake.project,
                short(&wake.bot),
                short(&wake.thread)
            ),
            dim(),
        ),
    ]));
    lines.push(line(vec![
        Span::styled("    prompt: ", dim()),
        Span::raw(clip(&wake.prompt, 140)),
    ]));
}

fn done_lines(snapshot: &Snapshot, lines: &mut Vec<Line<'static>>) {
    if snapshot.recently_completed.is_empty() {
        lines.push(empty("no recently completed issues"));
        return;
    }
    lines.push(section_header(&format!(
        "Recently completed ({})",
        snapshot.recently_completed.len()
    )));
    for item in &snapshot.recently_completed {
        push_completed(snapshot, item, lines);
    }
}

fn push_completed(snapshot: &Snapshot, item: &Completed, lines: &mut Vec<Line<'static>>) {
    let project = if item.project_name.is_empty() {
        item.project.clone()
    } else {
        item.project_name.clone()
    };
    lines.push(line(vec![
        Span::styled("  ", dim()),
        Span::styled(
            item.completed_at
                .clone()
                .unwrap_or_else(|| "(no time)".to_string()),
            dim(),
        ),
        Span::styled("  ", dim()),
        Span::styled(clean(&item.title), bold(Color::Reset)),
        Span::styled(
            format!(
                "  [{}]  {}",
                if item.qualified_id.is_empty() {
                    &item.id
                } else {
                    &item.qualified_id
                },
                project
            ),
            dim(),
        ),
    ]));
    let mut meta = Vec::new();
    if let Some(assignee) = &item.assignee {
        meta.push(format!("assignee {}", snapshot.bot_name(assignee)));
    }
    if let Some(pull) = &item.pull_request {
        meta.push(format!("PR {pull}"));
    }
    if !item.status.is_empty() {
        meta.push(format!("status {}", item.status));
    }
    if !meta.is_empty() {
        lines.push(plain(format!("    {}", meta.join("  "))));
    }
}

fn section(title: &str) -> Line<'static> {
    line(vec![Span::styled(title.to_string(), bold(COPPER))])
}

fn section_header(title: &str) -> Line<'static> {
    line(vec![Span::styled(title.to_string(), bold(COPPER))])
}

fn kv(key: &str, value: &str) -> Line<'static> {
    line(vec![
        Span::styled(format!("  {key:<20}"), dim()),
        Span::raw(clean(value)),
    ])
}

fn empty(text: &str) -> Line<'static> {
    line(vec![Span::styled(text.to_string(), dim())])
}

pub fn status_summary(app: &App) -> Style {
    if app.connected() {
        style(OK)
    } else {
        style(DANGER)
    }
}

pub fn interval_text(interval_ms: u64) -> String {
    format!("{}s", interval_ms as f64 / 1000.0)
}

pub fn last_ok_age(app: &App) -> Option<Duration> {
    app.last_ok.map(|instant| instant.elapsed())
}

pub fn surface_style() -> Style {
    style(SURFACE)
}
