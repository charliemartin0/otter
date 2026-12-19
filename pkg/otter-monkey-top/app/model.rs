//! The `GET /activity` snapshot contract (version 1), read permissively.
//!
//! Every struct carries `#[serde(default)]`, so a field a newer daemon adds is
//! ignored, a missing optional field reads as empty, and an older daemon still
//! renders. Only a document that is not JSON at all, or a section of the wrong
//! shape, is an error.

use serde::Deserialize;
use serde_json::Value;

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Snapshot {
    pub snapshot_version: u32,
    pub generated_at: String,
    pub health: Health,
    pub roster: Roster,
    pub works: Vec<Work>,
    pub dispatches: Dispatches,
    pub questions: Questions,
    pub asks: Asks,
    pub routines: RoutinesSection,
    pub recently_completed: Vec<Completed>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Health {
    pub version: String,
    pub uptime_ms: u64,
    pub started_at: Option<String>,
    pub live_turns: u64,
    pub engine: EngineHealth,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct EngineHealth {
    pub selected: Option<String>,
    pub managed: bool,
    pub omp_version_status: String,
    pub probe_ttl_secs: u64,
    pub config_error: Option<String>,
    pub states: Vec<EngineState>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct EngineState {
    pub kind: String,
    pub label: String,
    pub selected: bool,
    pub status: String,
    pub version: Option<String>,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Roster {
    pub bots: Vec<Bot>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Bot {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub is_root: bool,
    pub threads: Vec<ThreadRow>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct ThreadRow {
    pub id: String,
    pub project: Option<String>,
    pub status: String,
    pub open_asks: u64,
    pub unread: bool,
    pub unread_count: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Work {
    pub bot: String,
    pub thread: String,
    pub project: Option<String>,
    pub status: String,
    pub kind: String,
    pub view: LiveView,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct LiveView {
    pub work: Option<String>,
    pub message_id: Option<String>,
    pub streaming: bool,
    pub settled: bool,
    pub has_pending_async_work: bool,
    pub context_percent: Option<f64>,
    pub queued: Option<Value>,
    pub text: Option<String>,
    pub thinking: Option<String>,
    pub thinking_blocks: Vec<ThinkingBlock>,
    pub progress: Option<Progress>,
    pub tools: Vec<Tool>,
    pub started_at: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct ThinkingBlock {
    pub id: Option<String>,
    pub text: Option<String>,
    pub started_at: Option<String>,
    pub duration_ms: Option<u64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Progress {
    pub steps: u64,
    pub last_tool: Option<String>,
    pub last_activity: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Tool {
    pub call: Option<String>,
    pub call_id: Option<String>,
    pub name: String,
    pub summary: Option<String>,
    pub tail: Option<String>,
    pub lines: Option<Value>,
    pub done: bool,
    pub at: Option<String>,
    pub duration_ms: Option<u64>,
    pub exit_code: Option<i64>,
    pub status: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Dispatches {
    pub per_bot_limit: u64,
    pub bots: Vec<DispatchBot>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct DispatchBot {
    pub bot: String,
    pub name: String,
    pub kind: Option<String>,
    pub total: u64,
    pub active: Vec<Dispatch>,
    pub recent: Vec<Dispatch>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Dispatch {
    pub id: String,
    pub bot: String,
    pub thread: Option<String>,
    pub project: Option<String>,
    pub assignment: String,
    pub state: String,
    pub at: String,
    pub duration_ms: Option<u64>,
    pub branch: Option<String>,
    pub cost: Option<f64>,
    pub summary: Option<String>,
    pub reason: Option<String>,
    pub issue: Option<String>,
    pub issue_qualified_id: Option<String>,
    pub applied: bool,
    pub pull: Option<Pull>,
    pub progress: Option<DispatchProgress>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Pull {
    pub url: Option<String>,
    pub number: Option<u64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct DispatchProgress {
    pub text: Option<String>,
    pub tools: Vec<DispatchTool>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct DispatchTool {
    pub call: Option<String>,
    pub name: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Questions {
    pub pending_child_questions: Vec<ChildQuestion>,
    pub open_escalations: Vec<Ask>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct ChildQuestion {
    pub id: String,
    pub parent_bot: String,
    pub parent_thread: String,
    pub origin_bot: String,
    pub dispatch: Option<String>,
    pub thread: Option<String>,
    pub question: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Asks {
    pub open: Vec<Ask>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Ask {
    pub id: String,
    pub at: String,
    pub title: String,
    pub detail: Option<String>,
    pub options: Vec<String>,
    pub resolution: Option<String>,
    pub answer: Option<String>,
    pub answered_at: Option<String>,
    pub declined_at: Option<String>,
    pub bot: Option<String>,
    pub captain: Option<String>,
    pub project: Option<String>,
    pub thread: Option<String>,
    pub proposal: Option<Value>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct RoutinesSection {
    pub run_history_stored: bool,
    pub note: String,
    pub limit: u64,
    pub routines: Vec<Routine>,
    pub recent_wakes: Vec<Wake>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Routine {
    pub project: String,
    pub project_name: String,
    pub name: String,
    pub prompt: String,
    pub every_secs: u64,
    pub enabled: bool,
    pub due: bool,
    pub last_run_ms: Option<u64>,
    pub last_run_at: Option<String>,
    pub next_run_ms: Option<u64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Wake {
    pub project: String,
    pub bot: String,
    pub thread: String,
    pub entry: String,
    pub at: String,
    pub routine: Option<String>,
    pub prompt: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct Completed {
    pub project: String,
    pub project_name: String,
    pub qualified_id: String,
    pub id: String,
    pub title: String,
    pub status: String,
    pub assignee: Option<String>,
    pub pull_request: Option<String>,
    pub completed_at: Option<String>,
}

impl Snapshot {
    pub fn parse(bytes: &[u8]) -> Result<Self, String> {
        let value: Value = serde_json::from_slice(bytes)
            .map_err(|error| format!("bad JSON from /activity: {error}"))?;
        if !value.is_object() {
            return Err("bad JSON from /activity: the snapshot must be a JSON object".to_string());
        }
        serde_json::from_value(value).map_err(|error| format!("bad JSON from /activity: {error}"))
    }

    pub fn bot_name(&self, bot: &str) -> String {
        self.roster
            .bots
            .iter()
            .find(|row| row.id == bot)
            .map(|row| row.name.clone())
            .filter(|name| !name.is_empty())
            .unwrap_or_else(|| bot.to_string())
    }
}
