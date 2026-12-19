//! TestBackend renders over the contract fixtures: every tab at 80x24 and
//! 120x40, empty and populated daemons, bounded/overflowing lists, unknown
//! keys and missing optional fields, the disconnected state, tiny terminals,
//! and keyboard navigation.

use std::path::PathBuf;

use otter_monkey_top::model::Snapshot;
use otter_monkey_top::ui::{format_duration_ms, render, App, TAB_NAMES};
use ratatui::backend::TestBackend;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::Terminal;
use serde_json::{json, Value};

const EMPTY: &str = include_str!("fixtures/empty.json");
const POPULATED: &str = include_str!("fixtures/populated.json");

fn app_with(json: &str) -> App {
    let mut app = App::new(PathBuf::from("/tmp/monkey.sock"), 1000);
    app.set_result(Snapshot::parse(json.as_bytes()));
    app
}

fn render_text(app: &mut App, width: u16, height: u16) -> String {
    let backend = TestBackend::new(width, height);
    let mut terminal = Terminal::new(backend).unwrap();
    terminal
        .draw(|frame| render(frame, app))
        .expect("render must not fail");
    let buffer = terminal.backend().buffer().clone();
    let mut out = String::new();
    for y in 0..buffer.area.height {
        let mut line = String::new();
        for x in 0..buffer.area.width {
            line.push_str(buffer[(x, y)].symbol());
        }
        out.push_str(line.trim_end());
        out.push('\n');
    }
    out
}

fn key(code: KeyCode) -> KeyEvent {
    KeyEvent::new(code, KeyModifiers::NONE)
}

fn press(app: &mut App, code: KeyCode) {
    app.handle_key(key(code));
}

#[test]
fn empty_daemon_renders_every_tab_at_80x24_and_120x40() {
    for (width, height) in [(80, 24), (120, 40)] {
        let mut app = app_with(EMPTY);
        assert!(app.connected());
        for (index, name) in TAB_NAMES.iter().enumerate() {
            app.tab = index;
            let text = render_text(&mut app, width, height);
            assert!(
                text.contains("otter-monkey-top"),
                "header missing on {name} at {width}x{height}:\n{text}"
            );
            assert!(
                text.contains("connected"),
                "connection state missing on {name}:\n{text}"
            );
            assert!(
                !text.contains("DISCONNECTED"),
                "empty daemon should not look disconnected:\n{text}"
            );
        }
    }
}

#[test]
fn empty_daemon_shows_empty_states() {
    let mut app = app_with(EMPTY);
    app.tab = 2;
    assert!(render_text(&mut app, 120, 40).contains("nothing in flight"));
    app.tab = 3;
    assert!(render_text(&mut app, 120, 40).contains("no dispatches"));
    app.tab = 4;
    let inbox = render_text(&mut app, 120, 40);
    assert!(inbox.contains("Pending child questions (0)"));
    assert!(inbox.contains("Open escalations (0)"));
    assert!(inbox.contains("Open asks (0)"));
    app.tab = 5;
    let routines = render_text(&mut app, 120, 40);
    assert!(routines.contains("Run history stored: false"));
    app.tab = 6;
    assert!(render_text(&mut app, 120, 40).contains("no recently completed issues"));
}

#[test]
fn populated_health_header_and_engine_states() {
    let mut app = app_with(POPULATED);
    assert!(app.connected());
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("monkeyd 0.9.0"), "{text}");
    assert!(text.contains("uptime 1h02m"), "{text}");
    assert!(text.contains("live 2"), "{text}");
    assert!(text.contains("engine omp (ok)"), "{text}");
    assert!(text.contains("omp/19.6.1"), "{text}");
    assert!(text.contains("Claude Code"), "{text}");
    assert!(text.contains("logged_out"), "{text}");
    assert!(text.contains("incompatible"), "{text}");
    assert!(text.contains("selected"), "{text}");
    assert!(text.contains("managed"), "{text}");
}

#[test]
fn populated_roster_tab() {
    let mut app = app_with(POPULATED);
    app.tab = 1;
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("Monkey (root)"), "{text}");
    assert!(text.contains("Demo bot"), "{text}");
    assert!(text.contains("waiting"), "{text}");
    assert!(text.contains("working"), "{text}");
    assert!(text.contains("yes (2)"), "unread count should show: {text}");
    assert!(text.contains("open asks"), "{text}");
}

#[test]
fn populated_works_tab_shows_live_progress() {
    let mut app = app_with(POPULATED);
    app.tab = 2;
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("[conversation]"), "{text}");
    assert!(text.contains("[dispatch]"), "{text}");
    assert!(text.contains("working on it"), "{text}");
    assert!(text.contains("thinking block (1.2s)"), "{text}");
    assert!(text.contains("considering the options"), "{text}");
    assert!(text.contains("steps 1"), "{text}");
    assert!(text.contains("list files"), "{text}");
    assert!(text.contains("read main.rs"), "{text}");
    assert!(text.contains("exit 0"), "{text}");
    assert!(text.contains("work dispatch-active"), "{text}");
    assert!(text.contains("2 total, 1 done, 0 failed"), "{text}");
}

#[test]
fn populated_dispatches_tab() {
    let mut app = app_with(POPULATED);
    app.tab = 3;
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("Demo bot"), "{text}");
    assert!(text.contains("total 4"), "{text}");
    assert!(text.contains("running"), "{text}");
    assert!(text.contains("failed"), "{text}");
    assert!(text.contains("settled"), "{text}");
    assert!(text.contains("4.2s"), "{text}");
    assert!(text.contains("omp/task/done"), "{text}");
    assert!(text.contains("$0.2500"), "{text}");
    assert!(text.contains("wrote notes"), "{text}");
    assert!(text.contains("the engine stopped"), "{text}");
    assert!(text.contains("the engine stopped"), "{text}");
    assert!(
        text.contains("issue: project00000000000000001/issue-1"),
        "{text}"
    );
    assert!(text.contains("applied"), "{text}");
    assert!(
        text.contains("#7 https://github.com/example/repo/pull/7"),
        "{text}"
    );
    assert!(text.contains("tools: read"), "{text}");
    assert!(text.contains("inspect the repository"), "{text}");
}

#[test]
fn populated_inbox_tab() {
    let mut app = app_with(POPULATED);
    app.tab = 4;
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("Pending child questions (1)"), "{text}");
    assert!(text.contains("Should I delete the tests?"), "{text}");
    assert!(text.contains("Open escalations (1)"), "{text}");
    assert!(text.contains("The child is stuck"), "{text}");
    assert!(text.contains("Open asks (2)"), "{text}");
    assert!(text.contains("Ship it now?"), "{text}");
    assert!(text.contains("details"), "{text}");
    assert!(text.contains("[Yes] [No]"), "{text}");
    assert!(text.contains("proposal: Docs bot (open)"), "{text}");
}

#[test]
fn populated_routines_tab() {
    let mut app = app_with(POPULATED);
    app.tab = 5;
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("Run history stored: false"), "{text}");
    assert!(text.contains("per-run history is not stored"), "{text}");
    assert!(text.contains("demo / morning"), "{text}");
    assert!(text.contains("every 1h"), "{text}");
    assert!(text.contains("2026-12-19T13:56:00.000Z"), "{text}");
    assert!(text.contains("1766156490000"), "{text}");
    assert!(text.contains("Recent wakes (1)"), "{text}");
    assert!(text.contains("read the notes"), "{text}");
}

#[test]
fn populated_recently_completed_tab() {
    let mut app = app_with(POPULATED);
    app.tab = 6;
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("Recently completed (1)"), "{text}");
    assert!(text.contains("Done thing"), "{text}");
    assert!(text.contains("demo"), "{text}");
    assert!(text.contains("assignee Demo bot"), "{text}");
    assert!(text.contains("pull/7"), "{text}");
}

#[test]
fn every_populated_tab_fits_80x24_without_panicking() {
    let mut app = app_with(POPULATED);
    for index in 0..TAB_NAMES.len() {
        app.tab = index;
        let text = render_text(&mut app, 80, 24);
        assert!(text.contains("otter-monkey-top"));
        assert!(text.lines().count() <= 24);
    }
}

#[test]
fn bound_and_overflowing_lists_scroll() {
    let mut value: Value = serde_json::from_str(POPULATED).unwrap();
    let recent: Vec<Value> = (0..25)
        .map(|index| {
            json!({
                "id": format!("bound-{index:02}"),
                "bot": "projectbot00000000000002",
                "thread": "projectthread0000000002",
                "project": "project00000000000000001",
                "assignment": format!("run {index}"),
                "state": "settled",
                "at": "2026-12-19T13:00:00.000Z",
                "duration_ms": 1000 + index,
                "branch": format!("omp/task/{index}"),
                "cost": 0.01,
                "summary": format!("result {index}"),
                "reason": null,
                "issue": null,
                "issue_qualified_id": null,
                "applied": false,
                "pull": null,
                "progress": null
            })
        })
        .collect();
    value["dispatches"]["bots"][1]["recent"] = json!(recent);
    value["dispatches"]["bots"][1]["total"] = json!(29);
    let app_json = value.to_string();
    let mut app = app_with(&app_json);
    app.tab = 3;

    let top = render_text(&mut app, 120, 24);
    assert!(top.contains("limit 25/bot"), "{top}");
    assert!(top.contains("recent 25"), "{top}");
    assert!(top.contains("bound-00"), "{top}");
    assert!(
        !top.contains("bound-24"),
        "the last row should be below the fold:\n{top}"
    );

    for _ in 0..60 {
        press(&mut app, KeyCode::PageDown);
    }
    let bottom = render_text(&mut app, 120, 24);
    assert!(bottom.contains("bound-24"), "{bottom}");
    assert!(bottom.contains("offset"), "{bottom}");
    assert!(
        !bottom.contains("bound-00"),
        "top rows should have scrolled off:\n{bottom}"
    );

    press(&mut app, KeyCode::Home);
    let home = render_text(&mut app, 120, 24);
    assert!(home.contains("bound-00"), "{home}");
}

#[test]
fn downward_key_does_not_scroll_past_the_end() {
    let mut app = app_with(POPULATED);
    app.tab = 0;
    for _ in 0..200 {
        press(&mut app, KeyCode::Down);
    }
    let text = render_text(&mut app, 120, 40);
    assert!(
        !text.contains("offset"),
        "short view should settle at offset 0:\n{text}"
    );
}

#[test]
fn disconnected_daemon_shows_a_clear_state() {
    let mut app = App::new(PathBuf::from("/run/monkey/monkey.sock"), 1000);
    app.set_result(Err(
        "monkeyd is not reachable at /run/monkey/monkey.sock: No such file or directory"
            .to_string(),
    ));
    assert!(!app.connected());
    let narrow = render_text(&mut app, 80, 24);
    assert!(narrow.contains("DISCONNECTED"), "{narrow}");
    assert!(narrow.contains("/run/monkey/monkey.sock"), "{narrow}");
    assert!(narrow.contains("retrying every 1s"), "{narrow}");
    let text = render_text(&mut app, 140, 30);
    assert!(text.contains("No such file or directory"), "{text}");
    for index in 0..TAB_NAMES.len() {
        app.tab = index;
        let text = render_text(&mut app, 80, 24);
        assert!(
            text.contains("DISCONNECTED"),
            "tab {index} lost the error state:\n{text}"
        );
    }
}

#[test]
fn transient_outage_keeps_the_last_good_snapshot_and_says_so() {
    let mut app = app_with(POPULATED);
    app.set_result(Err(
        "bad JSON from /activity: expected value at line 1 column 1".to_string(),
    ));
    assert!(!app.connected());
    let text = render_text(&mut app, 120, 40);
    assert!(
        text.contains("disconnected (showing last good snapshot)"),
        "{text}"
    );
    assert!(text.contains("bad JSON"), "{text}");
    assert!(
        text.contains("monkeyd 0.9.0"),
        "last snapshot should stay visible:\n{text}"
    );
    app.tab = 4;
    let inbox = render_text(&mut app, 120, 40);
    assert!(
        inbox.contains("Ship it now?"),
        "views keep working while disconnected:\n{inbox}"
    );
}

#[test]
fn unknown_keys_and_missing_optional_fields_are_tolerated() {
    let mut value: Value = serde_json::from_str(POPULATED).unwrap();
    value["future_top_level"] = json!({ "nested": [1, 2, 3] });
    value["health"]["future_field"] = json!("ignore me");
    value["health"]["engine"]["future_field"] = json!(true);
    value["health"]["engine"]["states"][0]["new_probe_field"] = json!(42);
    value["roster"]["bots"][0]["threads"][0]["extra"] = json!(null);
    value["works"][0]["view"]["future_progress_field"] = json!({ "x": 1 });
    value["works"][0]["view"]["tools"][0]["future_tool_field"] = json!("x");
    value["dispatches"]["bots"][1]["recent"][0]["future_dispatch_field"] = json!([]);
    value["asks"]["open"][0]["future_ask_field"] = json!("x");
    value["routines"]["future_routine_field"] = json!("x");
    value["recently_completed"][0]["future_completed_field"] = json!({});

    let snapshot = Snapshot::parse(value.to_string().as_bytes()).expect("unknown keys are ignored");
    assert_eq!(snapshot.snapshot_version, 1);
    assert_eq!(snapshot.health.version, "0.9.0");
    let mut app = App::new(PathBuf::from("/tmp/monkey.sock"), 1000);
    app.set_result(Ok(snapshot));
    assert!(app.connected());
    for index in 0..TAB_NAMES.len() {
        app.tab = index;
        let text = render_text(&mut app, 120, 40);
        assert!(text.contains("otter-monkey-top"));
    }

    // A minimal document: every optional field absent, only the required core.
    let minimal = r#"{
        "snapshot_version": 1,
        "health": { "version": "0.9.0", "engine": { "states": [ { "kind": "omp", "status": "ok" } ] } },
        "roster": { "bots": [ { "id": "b1", "name": "Root", "kind": "root", "threads": [ { "id": "t1", "status": "idle" } ] } ] },
        "works": [],
        "dispatches": { "bots": [] },
        "questions": {},
        "asks": {},
        "routines": { "routines": [], "recent_wakes": [] },
        "recently_completed": []
    }"#;
    let mut app = app_with(minimal);
    for index in 0..TAB_NAMES.len() {
        app.tab = index;
        let text = render_text(&mut app, 100, 30);
        assert!(
            text.contains("connected"),
            "minimal snapshot tab {index}:\n{text}"
        );
        if index == 1 {
            assert!(text.contains("Root"), "minimal roster tab:\n{text}");
        }
        if index == 0 {
            assert!(
                text.contains("polling") || text.contains("Health"),
                "{text}"
            );
        }
    }
}

#[test]
fn bad_json_is_an_error_not_a_panic() {
    assert!(Snapshot::parse(b"not json").is_err());
    assert!(Snapshot::parse(b"[]").is_err());
    assert!(Snapshot::parse(br#"{"roster": "wrong shape"}"#).is_err());
}

#[test]
fn tiny_terminals_do_not_panic() {
    let mut app = app_with(POPULATED);
    for (width, height) in [
        (80, 24),
        (60, 15),
        (40, 10),
        (20, 5),
        (20, 4),
        (10, 2),
        (1, 1),
        (0, 0),
    ] {
        for index in 0..TAB_NAMES.len() {
            app.tab = index;
            let _ = render_text(&mut app, width, height);
            app.help = true;
            let _ = render_text(&mut app, width, height);
            app.help = false;
        }
    }
}

#[test]
fn help_overlay_and_dismiss() {
    let mut app = app_with(POPULATED);
    press(&mut app, KeyCode::Char('?'));
    assert!(app.help);
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("Keys"), "{text}");
    assert!(text.contains("pause / resume polling"), "{text}");
    assert!(text.contains("quit and restore the terminal"), "{text}");
    press(&mut app, KeyCode::Esc);
    assert!(!app.help);
    assert!(!app.quit, "Esc dismisses help before it quits");
    let text = render_text(&mut app, 120, 40);
    assert!(!text.contains("pause / resume polling"), "{text}");
}

#[test]
fn keyboard_navigation_tabs_and_pause() {
    let mut app = app_with(POPULATED);
    press(&mut app, KeyCode::Tab);
    assert_eq!(app.tab, 1);
    press(&mut app, KeyCode::BackTab);
    assert_eq!(app.tab, 0);
    press(&mut app, KeyCode::BackTab);
    assert_eq!(app.tab, TAB_NAMES.len() - 1);
    for (code, want) in [
        (KeyCode::Char('1'), 0),
        (KeyCode::Char('4'), 3),
        (KeyCode::Char('7'), 6),
    ] {
        press(&mut app, code);
        assert_eq!(app.tab, want);
    }
    assert!(!app.paused);
    press(&mut app, KeyCode::Char('p'));
    assert!(app.paused);
    let text = render_text(&mut app, 120, 40);
    assert!(text.contains("PAUSED"), "{text}");
    press(&mut app, KeyCode::Char(' '));
    assert!(!app.paused);
}

#[test]
fn quit_keys_set_quit() {
    for (key, modifiers) in [
        (KeyCode::Char('q'), KeyModifiers::NONE),
        (KeyCode::Esc, KeyModifiers::NONE),
        (KeyCode::Char('c'), KeyModifiers::CONTROL),
    ] {
        let mut app = app_with(POPULATED);
        let action = app.handle_key(KeyEvent::new(key, modifiers));
        assert_eq!(action, otter_monkey_top::ui::Action::Quit);
        assert!(app.quit);
    }
    let mut app = app_with(POPULATED);
    assert_eq!(
        app.handle_key(KeyEvent::new(KeyCode::Char('r'), KeyModifiers::NONE)),
        otter_monkey_top::ui::Action::Refresh
    );
    assert_eq!(
        app.handle_key(KeyEvent::new(KeyCode::Char('p'), KeyModifiers::NONE)),
        otter_monkey_top::ui::Action::Pause(true)
    );
}

#[test]
fn duration_formatting() {
    assert_eq!(format_duration_ms(0), "0ms");
    assert_eq!(format_duration_ms(999), "999ms");
    assert_eq!(format_duration_ms(1_200), "1.2s");
    assert_eq!(format_duration_ms(59_900), "59.9s");
    assert_eq!(format_duration_ms(125_000), "2m05s");
    assert_eq!(format_duration_ms(3_725_000), "1h02m");
}
