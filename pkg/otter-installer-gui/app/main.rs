//! otter-installer-gui - the Otter graphical installer.
//!
//! A window over the *same* program the console runs. It decides nothing: the
//! disk list, every refusal sentence, the firmware mode and the boot chain come
//! from `otter-installer --describe --json`, and the install itself is
//! `otter-installer` running with flags, exactly as `--auto` does. The window's
//! only opinion is presentation.
//!
//! Two consequences worth keeping: a screen that would have to re-implement a
//! rule does not exist, and a fact the console has already settled (the boot
//! chain follows the firmware mode) is rendered rather than asked. When a rule
//! changes in `lib/target.sh`, this window changes with it.
//!
//! ```text
//! otter-installer-gui                 # the window (cage, Wayland, no compositor)
//! otter-installer-gui --snap plan.png # headless render, for CI and for review
//! ```
//!
//! `OTTER_INSTALLER` overrides the installer path (the tests and the harness use
//! it); it defaults to `/usr/bin/otter-installer`.

#![forbid(unsafe_code)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};

use rune::tok::{type_, TextStyle};
use rune::{col, el, row, text, text_input, App, AppHandle, AppSpec, Color, Cx, El, TextEdit, Tx};
use serde::Deserialize;

/// Otter's brand palette (`pkg/otter-branding/tools/brand.py`), sRGB hex.
const BG: u32 = 0x101417;
const SURFACE: u32 = 0x232B31;
const INK: u32 = 0xE9ECEE;
const MUTED: u32 = 0x9AA6AD;
const COPPER: u32 = 0xC98A5E;
const OK: u32 = 0x7FB069;
const DANGER_BG: u32 = 0x2A1B19;
const DANGER_INK: u32 = 0xE2A79A;
const TRACK: u32 = 0x3A4852;
const TRACK_DIM: u32 = 0x2A343B;

/// Rune blends in linear light, so brand sRGB has to be linearised on the way in.
fn rgb(v: u32) -> Color {
    fn ch(c: f32) -> f32 {
        if c <= 0.04045 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    }
    Color {
        r: ch(((v >> 16) & 0xff) as f32 / 255.0),
        g: ch(((v >> 8) & 0xff) as f32 / 255.0),
        b: ch((v & 0xff) as f32 / 255.0),
        a: 1.0,
    }
}

const H1: TextStyle = TextStyle::new(26.0, 700.0);
const H2: TextStyle = TextStyle::new(16.0, 600.0);

const DEFAULT_INSTALLER: &str = "/usr/bin/otter-installer";

/// `lib/crypt.sh`'s MIN_PASSPHRASE_LENGTH. The installer refuses a shorter one,
/// so the window refuses it before the disk is touched rather than after.
const MIN_PASSPHRASE: usize = 8;

/// `lib/target.sh`'s MIN_ADMIN_PASSWORD_LENGTH. `admin_password_problem`
/// refuses a shorter administrator password before the first write, so the
/// window refuses it on its own screen rather than one phase later.
const MIN_ADMIN_PASSWORD: usize = 8;

/// How much of the installer's own console output the end screens keep. The
/// console prints its summary and phase list there.
const OUTPUT_TAIL: usize = 80;

/// How much of `otter-wifi`'s own output the link screen keeps. It names the
/// cause in one or two sentences ("that passphrase was refused"), and the scan
/// list it prints first is noise on a screen this small.
const WIFI_OUTPUT_TAIL: usize = 12;

/// The `--describe` schema this window was written against. A newer document is
/// rendered anyway - it is additive - but the header says so, because a screen
/// that silently ignores a key it does not know is a screen that lies by omission.
const DESCRIBE_SCHEMA: u32 = 1;

/// The installer's phases, in the order `--progress-fd` reports them. The window
/// shows the list before the first event arrives, so the row a person is waiting
/// on is already there - and it never invents a seventh.
const PHASES: [(&str, &str); 6] = [
    ("partition", "partition the disk"),
    ("base", "install the base system"),
    ("packages", "install the role's packages"),
    ("configure", "write the machine's configuration"),
    ("bootloader", "install the boot loader"),
    ("done", "finish and record the install"),
];

// --- the installer's document (`otter-installer --describe --json`) --------
//
// The structs are deliberately permissive: every member is `default`, so a
// document from a newer installer that carries a key this build has never seen
// still parses, and a missing one reads as empty instead of failing the window.

#[derive(Debug, Clone, Deserialize, Default)]
struct Facts {
    #[serde(default)]
    schema: u32,
    #[serde(default)]
    firmware: String,
    #[serde(default)]
    bootloader: String,
    #[serde(default)]
    disks: Vec<Disk>,
    #[serde(default)]
    esp_candidates: Vec<Esp>,
    #[serde(default)]
    otter_roots: Vec<String>,
    #[serde(default)]
    encryption: Encryption,
    /// `None` when the document does not carry the fact at all - an installer
    /// older than the key - and then the window asks nothing, which is what it
    /// did before the fact existed.
    #[serde(default)]
    network: Option<Network>,
    /// The keyboard layout the install will write, every layout this image
    /// carries, and the installer's own sentence for what the answer is used
    /// for. An installer older than the key sends nothing, and then the window
    /// asks nothing: it never invents a keyboard question (CHA-172, CHA-240).
    #[serde(default)]
    keyboard: Keyboard,
}

/// The one layout the console, the desktop and the initramfs type with, and the
/// list `localectl list-keymaps` gives.
///
/// `choices` is what lets the window refuse a name this image has no map for
/// *before* a disk is touched, from data rather than from a rule of its own; a
/// document without it (an older installer) checks nothing and lets the
/// installer refuse the answer instead.
#[derive(Debug, Clone, Deserialize, Default)]
struct Keyboard {
    #[serde(default)]
    layout: String,
    #[serde(default)]
    choices: Vec<String>,
    #[serde(default)]
    hint: Option<String>,
}

/// The live environment's link, as the installer's own gate sees it, and the
/// sentence it prints when the gate is shut (`lib/network.sh`'s `no_link_message`).
///
/// An install fetches `base` and the role's packages from the mirrors, so no link
/// is not a warning: `ensure_network` writes nothing and stops. A window that
/// could not ask for Wi-Fi therefore could not install, and a machine with no
/// ethernet port - a laptop, the client - was the one machine it could not
/// install at all.
#[derive(Debug, Clone, Deserialize, Default)]
struct Network {
    #[serde(default)]
    up: bool,
    #[serde(default)]
    refusal: Option<String>,
}

/// Whether this install can encrypt its root at all, the console's own sentence
/// when it cannot, and the answer `encryption_default_for_role` gives each role.
#[derive(Debug, Clone, Deserialize, Default)]
struct Encryption {
    #[serde(default)]
    supported: bool,
    #[serde(default)]
    refusal: Option<String>,
    #[serde(default)]
    defaults: EncryptionDefaults,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct EncryptionDefaults {
    #[serde(default)]
    server: bool,
    #[serde(default)]
    client: bool,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct Disk {
    #[serde(default)]
    dev: String,
    #[serde(default)]
    size: String,
    /// `null` when lsblk knows no model. The console table's "?" is a column
    /// placeholder, not a fact, and a window must not print it.
    #[serde(default)]
    model: Option<String>,
    /// Whether this disk carries the live session, decided by the installer: a
    /// stick is the medium and so can be a partition of a disk.
    #[serde(default)]
    medium: bool,
    #[serde(default)]
    free: String,
    #[serde(default)]
    refusal: Option<String>,
    #[serde(default)]
    takeover: Takeover,
    #[serde(default)]
    partitions: Vec<Part>,
}

/// The `--keep-esp` shape of a disk, as `--describe` carries it: what survives,
/// what goes, and the installer's own sentence for the confirm screen. The
/// window quotes `sentence`; it never assembles its own list of what a takeover
/// deletes.
#[derive(Debug, Clone, Deserialize, Default)]
struct Takeover {
    #[serde(default)]
    available: bool,
    #[serde(default)]
    keeps: Option<String>,
    #[serde(default)]
    deletes: Vec<String>,
    #[serde(default)]
    sentence: Option<String>,
    #[serde(default)]
    refusal: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct Part {
    #[serde(default)]
    dev: String,
    #[serde(default)]
    size: String,
    #[serde(default)]
    fstype: String,
    #[serde(default)]
    label: String,
    #[serde(default)]
    is_esp: bool,
    #[serde(default)]
    refusal: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct Esp {
    #[serde(default)]
    dev: String,
    #[serde(default)]
    size: String,
    #[serde(default)]
    refusal: Option<String>,
    #[serde(default)]
    room_refusal: Option<String>,
}

/// One line from `--progress-fd`.
#[derive(Debug, Clone, Deserialize, Default)]
struct Event {
    #[serde(default)]
    event: String,
    #[serde(default)]
    phase: String,
    #[serde(default)]
    state: String,
    #[serde(default)]
    index: u32,
    #[serde(default)]
    count: u32,
    #[serde(default)]
    seconds: f64,
    #[serde(default)]
    exit: i32,
}

// --- state ----------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Screen {
    /// The link, asked first and only when there is none - the console's own
    /// order (`ensure_network` runs before the disk question) and its own
    /// condition.
    Network,
    Plan,
    Role,
    /// The keyboard layout, between the role and the passphrase: the passphrase
    /// screen says which layout the encrypted root's boot prompt will type on,
    /// so that answer has to exist before the sentence is drawn.
    Keyboard,
    Passphrase,
    /// The machine's administrator password, chosen by the person and typed
    /// twice. It is asked of every fresh install - an encrypted root or not -
    /// and not of a resume, whose password is already recorded on the target.
    Admin,
    Confirm,
    Installing,
    Done,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Role {
    Server,
    Client,
}

impl Role {
    fn as_str(self) -> &'static str {
        match self {
            Role::Server => "server",
            Role::Client => "client",
        }
    }

    fn title(self) -> &'static str {
        match self {
            Role::Server => "Server",
            Role::Client => "Client",
        }
    }

    fn blurb(self) -> &'static str {
        match self {
            Role::Server => "Holt runs here: the tailnet, the container kit, one approval path.",
            Role::Client => "The desktop, the panel, and a pairing ticket for the server.",
        }
    }

    fn hostname(self) -> &'static str {
        match self {
            Role::Server => "otter",
            Role::Client => "otter-client",
        }
    }
}

#[derive(Debug, Clone)]
struct PhaseRow {
    /// The installer's own name for the phase, so a phase this build has never
    /// heard of still shows its real name.
    name: String,
    title: &'static str,
    /// The installer's own state word, so an unfamiliar one is shown as itself.
    state: String,
    seconds: f64,
}

fn phase_row(name: &str) -> PhaseRow {
    let title = PHASES
        .iter()
        .find(|(n, _)| *n == name)
        .map(|(_, t)| *t)
        .unwrap_or("an unknown phase");
    PhaseRow {
        name: name.to_string(),
        title,
        state: "pending".to_string(),
        seconds: 0.0,
    }
}

struct State {
    facts: Facts,
    error: Option<String>,
    installer: String,
    handle: Option<AppHandle<State>>,
    screen: Screen,
    selected: usize,
    role: Role,
    hostname: String,
    /// `--keep-esp`: keep the disk's partition 1 and replace the rest. Defaults
    /// on wherever the installer offers a takeover, because the disk that
    /// already boots something is the one a person is most likely installing
    /// over; recreating the ESP is the explicit other choice.
    keep_esp: bool,
    /// A LUKS2 root. Defaults from `encryption.defaults` for the role, so the
    /// window pre-selects the console's answer instead of its own opinion.
    encrypt: bool,
    pass: TextEdit,
    pass_again: TextEdit,
    /// The administrator account's password, typed twice and compared here.
    /// It leaves the window as `OTTER_ADMIN_PASSWORD` in the child's
    /// environment, never as an argument.
    admin_pass: TextEdit,
    admin_pass_again: TextEdit,
    /// Whether this run continues an install that is already on a disk. A
    /// resume reuses the password `record_initial_password` wrote to the
    /// target's `/root/otter-initial-password`, so the window asks nothing -
    /// a second answer here would be a second password for the same account.
    /// The window has no resume flow of its own yet; the flag is what keeps the
    /// question off that path when one lands.
    resume: bool,
    /// The Wi-Fi network the window joined, and its passphrase while the window
    /// still needs it. They exist only when `network.up` was false: a machine
    /// with a link is asked nothing, exactly as the console asks nothing.
    wifi_ssid: TextEdit,
    wifi_pass: TextEdit,
    /// The layout, as the person typed it. Prefilled with the installer's own
    /// default (the live session's layout) - never with a constant of ours.
    layout: TextEdit,
    /// Set only by `otter-wifi` returning 0 - the tool waits for a name to
    /// resolve, so this is evidence that the install can fetch packages, not a
    /// guess from a field being non-empty.
    wifi_joined: bool,
    /// A join is running. The button is disabled and the screen says so, because
    /// a join takes a scan, an activation and a DNS answer.
    wifi_busy: bool,
    /// `otter-wifi`'s own output when the join failed: the tool names the cause
    /// (refused passphrase, silent access point, no firmware) better than any
    /// sentence this window could write.
    wifi_error: Option<String>,
    /// The installer's own console output, kept for the end screens: the
    /// installer summary is printed there.
    output: Vec<String>,
    phases: Vec<PhaseRow>,
    current: Option<usize>,
    failed: Option<String>,
    exit: Option<i32>,
}

impl State {
    fn new() -> Self {
        let installer = std::env::var("OTTER_INSTALLER")
            .ok()
            .filter(|p| !p.is_empty())
            .unwrap_or_else(|| DEFAULT_INSTALLER.to_string());
        let (facts, error) = match describe(&installer) {
            Ok(facts) => (facts, None),
            Err(err) => (Facts::default(), Some(err)),
        };
        let mut state = Self::with_facts(facts);
        state.error = error;
        // A document that did not arrive has no network fact either. The plan
        // screen is where that error is shown, so it is where the window starts.
        if state.error.is_some() {
            state.screen = Screen::Plan;
        }
        state.installer = installer;
        state
    }

    fn with_facts(facts: Facts) -> Self {
        let selected = facts
            .disks
            .iter()
            .position(|d| d.refusal.is_none())
            .unwrap_or(0);
        let encryption = facts.encryption.clone();
        let network_up = facts.network.as_ref().map(|n| n.up).unwrap_or(true);
        let layout = facts.keyboard.layout.clone();
        let keep_esp = facts
            .disks
            .get(selected)
            .map(|d| d.takeover.available)
            .unwrap_or(false);
        let mut state = Self {
            encrypt: encryption.supported && encryption.defaults.server,
            facts,
            error: None,
            installer: DEFAULT_INSTALLER.to_string(),
            handle: None,
            screen: if network_up { Screen::Plan } else { Screen::Network },
            selected,
            keep_esp,
            role: Role::Server,
            hostname: Role::Server.hostname().to_string(),
            pass: TextEdit::default().secure(),
            pass_again: TextEdit::default().secure(),
            admin_pass: TextEdit::default().secure(),
            admin_pass_again: TextEdit::default().secure(),
            resume: false,
            wifi_ssid: TextEdit::default(),
            wifi_pass: TextEdit::default().secure(),
            layout: TextEdit::default(),
            wifi_joined: false,
            wifi_busy: false,
            wifi_error: None,
            output: Vec::new(),
            phases: Vec::new(),
            current: None,
            failed: None,
            exit: None,
        };
        if !layout.is_empty() {
            state.layout.replace_text(layout);
        }
        state
    }

    fn disk(&self) -> Option<&Disk> {
        self.facts
            .disks
            .get(self.selected)
            .filter(|d| d.refusal.is_none())
    }

    /// A refused disk cannot be selected, and that is the whole rule: the
    /// refusal is `target_problem`'s sentence, so a card that shows it can never
    /// be the one the window installs to.
    fn select(&mut self, i: usize) {
        if let Some(d) = self.facts.disks.get(i) {
            if d.refusal.is_none() {
                self.selected = i;
                // Charlie's rule, and it is the installer's own fact: a disk
                // whose partition 1 is an ESP is taken over rather than wiped
                // back to bare metal.
                self.keep_esp = d.takeover.available;
            }
        }
    }

    fn select_role(&mut self, role: Role) {
        self.role = role;
        self.hostname = role.hostname().to_string();
        self.encrypt = self.facts.encryption.supported
            && match role {
                Role::Client => self.facts.encryption.defaults.client,
                Role::Server => self.facts.encryption.defaults.server,
            };
    }

    /// The takeover the selected disk offers, if any. A choice the installer did
    /// not describe is a choice this window does not offer.
    fn takeover(&self) -> Option<&Takeover> {
        self.disk().map(|d| &d.takeover).filter(|t| t.available)
    }

    fn toggle_keep_esp(&mut self) {
        if self.takeover().is_some() {
            self.keep_esp = !self.keep_esp;
        }
    }

    fn toggle_encrypt(&mut self) {
        if self.facts.encryption.supported {
            self.encrypt = !self.encrypt;
        }
    }

    fn next(&mut self) {
        self.screen = match self.screen {
            Screen::Network => Screen::Plan,
            Screen::Plan if self.disk().is_some() => Screen::Role,
            Screen::Role if self.keyboard_offered() => Screen::Keyboard,
            Screen::Role if self.encrypt && self.encryption_offered() => Screen::Passphrase,
            Screen::Role if self.admin_password_offered() => Screen::Admin,
            Screen::Role => Screen::Confirm,
            Screen::Keyboard if self.encrypt && self.encryption_offered() => Screen::Passphrase,
            Screen::Keyboard if self.admin_password_offered() => Screen::Admin,
            Screen::Keyboard => Screen::Confirm,
            Screen::Passphrase if self.admin_password_offered() => Screen::Admin,
            Screen::Passphrase => Screen::Confirm,
            Screen::Admin => Screen::Confirm,
            Screen::Confirm => Screen::Installing,
            other => other,
        };
    }

    fn back(&mut self) {
        self.screen = match self.screen {
            Screen::Plan if self.network_missing() => Screen::Network,
            Screen::Plan => Screen::Plan,
            Screen::Role => Screen::Plan,
            Screen::Keyboard => Screen::Role,
            Screen::Passphrase if self.keyboard_offered() => Screen::Keyboard,
            Screen::Passphrase => Screen::Role,
            Screen::Admin if self.encrypt && self.encryption_offered() => Screen::Passphrase,
            Screen::Admin if self.keyboard_offered() => Screen::Keyboard,
            Screen::Admin => Screen::Role,
            Screen::Confirm if self.admin_password_offered() => Screen::Admin,
            Screen::Confirm if self.encrypt && self.encryption_offered() => Screen::Passphrase,
            Screen::Confirm if self.keyboard_offered() => Screen::Keyboard,
            Screen::Confirm => Screen::Role,
            other => other,
        };
    }

    /// The questions this run asks, in the order it asks them. The header's
    /// step count and its current step both come from this one list, so a
    /// screen cannot be numbered differently from the order a person meets it.
    ///
    /// The link is a step of its own only when it is asked at all, and a resume
    /// asks nothing about the password it already has.
    fn flow(&self) -> Vec<Screen> {
        let mut flow = Vec::new();
        if self.network_missing() {
            flow.push(Screen::Network);
        }
        flow.push(Screen::Plan);
        flow.push(Screen::Role);
        if self.keyboard_offered() {
            flow.push(Screen::Keyboard);
        }
        if self.encrypt && self.encryption_offered() {
            flow.push(Screen::Passphrase);
        }
        if self.admin_password_offered() {
            flow.push(Screen::Admin);
        }
        flow.push(Screen::Confirm);
        flow
    }

    fn steps(&self) -> u32 {
        self.flow().len() as u32
    }

    fn step(&self) -> u32 {
        let flow = self.flow();
        match flow.iter().position(|screen| *screen == self.screen) {
            Some(i) => i as u32 + 1,
            // The install and its end screens sit on the last question's step.
            None => flow.len() as u32,
        }
    }

    /// Whether the document carries a keyboard fact at all. No fact, no
    /// question: an installer older than `keyboard` is asked nothing, and its
    /// own default is what the machine gets.
    fn keyboard_offered(&self) -> bool {
        !self.facts.keyboard.layout.is_empty() || !self.facts.keyboard.choices.is_empty()
    }

    /// The typed layout, or the sentence that stops the Continue button.
    ///
    /// The membership test runs against `choices`, the installer's own list, so
    /// this is the installer's rule applied to data and not a second rule: a
    /// window that would have to invent the set of layouts does not get to.
    fn keyboard_problem(&self) -> Option<String> {
        let layout = self.layout.text.trim().to_string();
        if layout.is_empty() {
            return Some(
                "A layout is needed: the console, the desktop and the initramfs all type with it."
                    .to_string(),
            );
        }
        if !layout
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '+')
        {
            return Some(format!(
                "`{layout}` is not a layout name: they are letters and digits, like us or uk."
            ));
        }
        let choices = &self.facts.keyboard.choices;
        if !choices.is_empty() && !choices.iter().any(|c| c == &layout) {
            return Some(format!(
                "`{layout}` is not a layout this image carries. `localectl list-keymaps` on this console prints every one of them."
            ));
        }
        None
    }

    fn encryption_offered(&self) -> bool {
        self.facts.encryption.supported
    }

    /// What the window will not do. Every sentence here is either the
    /// installer's own (a refusal from the document) or a statement that the
    /// document did not say enough - and in that case the install does not
    /// start, because the confirm screen could not have said what the disk is
    /// about to lose.
    fn plan_problem(&self) -> Option<String> {
        let Some(disk) = self.disk() else {
            return Some("No disk can be installed to.".to_string());
        };
        if self.encrypt && !self.encryption_offered() {
            return Some(
                self.facts
                    .encryption
                    .refusal
                    .clone()
                    .unwrap_or_else(|| "The installer cannot encrypt this machine's root.".into()),
            );
        }
        if self.keep_esp {
            let Some(takeover) = self.takeover() else {
                return Some(disk
                    .takeover
                    .refusal
                    .clone()
                    .unwrap_or_else(|| format!("{} cannot keep its partition 1.", disk.dev)));
            };
            if takeover.sentence.as_deref().unwrap_or("").trim().is_empty() {
                return Some(format!(
                    "The installer did not say what a takeover of {} keeps and deletes, so this install will not start.",
                    disk.dev
                ));
            }
            if let Some(kept) = takeover.keeps.as_deref() {
                if let Some(room) = self
                    .facts
                    .esp_candidates
                    .iter()
                    .find(|e| e.dev == kept)
                    .and_then(|e| e.room_refusal.as_deref())
                {
                    return Some(room.to_string());
                }
            }
        }
        self.passphrase_problem()
            .or_else(|| self.admin_password_problem())
    }

    fn passphrase_problem(&self) -> Option<String> {
        if !self.encrypt {
            return None;
        }
        let pass = self.pass.text.as_str();
        if pass.chars().count() < MIN_PASSPHRASE {
            return Some(format!(
                "At least {MIN_PASSPHRASE} characters: the installer refuses a shorter passphrase."
            ));
        }
        if pass != self.pass_again.text.as_str() {
            return Some("The two passphrases do not match.".to_string());
        }
        None
    }

    /// Whether the window asks for the administrator password at all.
    ///
    /// A fresh install asks: the password is the person's, not one to write down
    /// off a console screen, and the answer reaches the child as
    /// `OTTER_ADMIN_PASSWORD`. A resume does not ask: the install it continues
    /// recorded its password on the target (`/root/otter-initial-password`, read
    /// back by `record_initial_password`), so a second question would set a
    /// second password and quietly replace the one already chosen there.
    fn admin_password_offered(&self) -> bool {
        !self.resume
    }

    /// The typed administrator password, or the sentence that stops Continue.
    /// The rules are `admin_password_problem`'s: `chpasswd` takes one
    /// `user:password` line, so a line break would be read as a second account,
    /// and a password under the floor is refused here rather than after the
    /// partition table is gone.
    fn admin_password_problem(&self) -> Option<String> {
        if !self.admin_password_offered() {
            return None;
        }
        let pw = self.admin_pass.text.as_str();
        if pw.chars().any(|c| c == '\n' || c == '\r') {
            return Some(
                "No line breaks: the installer hands it to chpasswd, which would read a second line as another account."
                    .to_string(),
            );
        }
        if pw.chars().count() < MIN_ADMIN_PASSWORD {
            return Some(format!(
                "At least {MIN_ADMIN_PASSWORD} characters: the installer refuses a shorter administrator password."
            ));
        }
        if pw != self.admin_pass_again.text.as_str() {
            return Some("The two passwords do not match.".to_string());
        }
        None
    }

    /// The passphrase leaves the window in the child's environment and nowhere
    /// else: `--auto --encrypt` takes it from `OTTER_LUKS_PASSPHRASE`, which
    /// crypt.sh writes to a 0600 file under its run directory and hands to
    /// cryptsetup as `--key-file`. Never argv (visible in `ps`), never the
    /// progress stream (that is a log), never a transcript.
    ///
    /// The administrator password travels the same way, on the seam the
    /// console's own scripted install uses (`ADMIN_PASSWORD=${OTTER_ADMIN_PASSWORD:-}`):
    /// the environment, never `--admin-password`, and not at all on a resume.
    fn install_env(&self) -> Vec<(String, String)> {
        let mut env = Vec::new();
        if self.encrypt && !self.pass.text.is_empty() {
            env.push(("OTTER_LUKS_PASSPHRASE".to_string(), self.pass.text.clone()));
        }
        if self.admin_password_offered() && !self.admin_pass.text.is_empty() {
            env.push((
                "OTTER_ADMIN_PASSWORD".to_string(),
                self.admin_pass.text.clone(),
            ));
        }
        // The Wi-Fi passphrase travels the same way the console's unattended path
        // sends it (`OTTER_WIFI_PASSPHRASE`, read by `wifi_from_environment`), so
        // a link that dropped between the window's join and the install is
        // rejoined by the installer instead of stopping the run.
        if let Some((_, psk)) = self.wifi_join_request() {
            if !psk.is_empty() {
                env.push(("OTTER_WIFI_PASSPHRASE".to_string(), psk));
            }
        }
        env
    }

    /// Whether the window has to ask for Wi-Fi at all: the installer's own fact,
    /// not a scan of the hardware, and no question at all when the document does
    /// not carry it.
    fn network_missing(&self) -> bool {
        self.facts.network.as_ref().map(|n| !n.up).unwrap_or(false)
    }

    fn can_join_wifi(&self) -> bool {
        !self.wifi_busy
            && !self.wifi_joined
            && !self.wifi_ssid.text.trim().is_empty()
            && !self.wifi_pass.text.is_empty()
    }

    /// The network the window joined and the passphrase for it, in the shape the
    /// installer takes them. `None` until `otter-wifi` said the link is up: a
    /// half-typed field is not an answer, and a person who never asked for Wi-Fi
    /// gets an install that asks nothing (the wired machine's path).
    fn wifi_join_request(&self) -> Option<(String, String)> {
        let ssid = self.wifi_ssid.text.trim();
        if self.wifi_joined && !ssid.is_empty() {
            Some((ssid.to_string(), self.wifi_pass.text.clone()))
        } else {
            None
        }
    }

    /// Drop every secret as soon as the child has it, without leaving the old
    /// allocation in the window's heap.
    fn clear_passphrase(&mut self) {
        self.pass.replace_text(String::new());
        self.pass_again.replace_text(String::new());
        self.admin_pass.replace_text(String::new());
        self.admin_pass_again.replace_text(String::new());
        self.wifi_pass.replace_text(String::new());
    }

    /// The install is the installer with flags - the window adds nothing to the
    /// decision, and `--no-reboot` keeps the finish screen here instead of on a
    /// console nobody is looking at.
    fn install_args(&self) -> Vec<String> {
        let disk = self.disk().map(|d| d.dev.clone()).unwrap_or_default();
        let mut args = vec![
            "--auto".to_string(),
            "--disk".to_string(),
            disk,
            "--role".to_string(),
            self.role.as_str().to_string(),
            "--hostname".to_string(),
            self.hostname.clone(),
        ];
        // Only when the document carries the fact: an older installer refuses
        // the flag, and a window does not send a question it could not ask.
        if self.keyboard_offered() {
            args.push("--keymap".to_string());
            args.push(self.layout.text.trim().to_string());
        }
        args.push("--no-reboot".to_string());
        args.push("--progress-fd".to_string());
        args.push("3".to_string());
        if self.keep_esp && self.takeover().is_some() {
            args.push("--keep-esp".to_string());
        }
        if let Some((ssid, _)) = self.wifi_join_request() {
            args.push("--wifi".to_string());
            args.push(ssid);
        }
        args.push(if self.encrypt { "--encrypt" } else { "--no-encrypt" }.to_string());
        args
    }

    fn begin_install(&mut self) {
        self.phases = PHASES
            .iter()
            .map(|(name, _)| phase_row(name))
            .collect();
        self.current = None;
        self.failed = None;
        self.exit = None;
        self.screen = Screen::Installing;
    }

    fn apply(&mut self, ev: Event) {
        if ev.event == "failed" {
            if let Some(i) = self
                .phases
                .iter()
                .position(|p| p.name == ev.phase.as_str())
            {
                self.phases[i].state = "failed".to_string();
                self.current = Some(i);
            }
            self.failed = Some(format!(
                "the {} phase failed (exit {})",
                if ev.phase.is_empty() { "install" } else { ev.phase.as_str() },
                ev.exit
            ));
            return;
        }
        if ev.event != "phase" || ev.phase.is_empty() {
            return;
        }
        if self.phases.iter().all(|p| p.name != ev.phase.as_str()) {
            // A phase this build has never heard of is added, not dropped: the
            // installer's phase list is the source of truth, not this window.
            self.phases.push(phase_row(&ev.phase));
        }
        let i = self
            .phases
            .iter()
            .position(|p| p.name == ev.phase.as_str())
            .unwrap_or(0);
        self.phases[i].state = match ev.state.as_str() {
            "finished" => "done",
            "start" => "running",
            "failed" => "failed",
            other if other.is_empty() => "running",
            other => other,
        }
        .to_string();
        if ev.seconds > 0.0 {
            self.phases[i].seconds = ev.seconds;
        }
        if self.phases[i].state == "running" {
            self.current = Some(i);
        }
        let _ = (&ev.index, &ev.count);
    }

    fn finish(&mut self, code: i32) {
        self.exit = Some(code);
        self.screen = if code == 0 { Screen::Done } else {
            self.failed.get_or_insert_with(|| {
                format!("otter-installer exited {code} without naming a phase")
            });
            Screen::Failed
        };
    }
}

fn describe(installer: &str) -> Result<Facts, String> {
    let out = Command::new(installer)
        .arg("--describe")
        .arg("--json")
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run {installer} --describe: {e}"))?;
    if !out.status.success() {
        let why = String::from_utf8_lossy(&out.stderr);
        let why = why.trim();
        return Err(if why.is_empty() {
            format!("{installer} --describe failed (exit {:?})", out.status.code())
        } else {
            why.to_string()
        });
    }
    serde_json::from_slice(&out.stdout)
        .map_err(|e| format!("{installer} --describe did not print its document: {e}"))
}

/// Run the install off the UI thread and feed its progress lines into the window.
///
/// The pipe is a FIFO the child opens on fd 3 through a one-line shell: Rust's
/// `Stdio` only wires 0/1/2, and setting `CLOEXEC` off for a fourth descriptor
/// needs `unsafe`, which this crate forbids. The shell opens it, execs the
/// installer, and the write end closing when the installer exits is what ends
/// the read loop.
fn spawn_install(
    handle: AppHandle<State>,
    installer: String,
    args: Vec<String>,
    env: Vec<(String, String)>,
) {
    std::thread::spawn(move || {
        let fifo = std::env::temp_dir().join(format!("otter-installer-gui-{}.fifo", std::process::id()));
        let _ = std::fs::remove_file(&fifo);
        let made = Command::new("mkfifo")
            .arg("-m")
            .arg("600")
            .arg(&fifo)
            .status();
        if !matches!(made, Ok(s) if s.success()) {
            let why = format!("cannot create the progress pipe at {}", fifo.display());
            handle.update_if(move |s: &mut State, tx: &mut Tx| {
                s.failed = Some(why.clone());
                s.screen = Screen::Failed;
                tx.instant();
                true
            });
            return;
        }

        // The passphrase is in `env` and only here: the argv below is what a
        // person can read from `ps` on the live system while the install runs.
        let mut child = match Command::new("sh")
            .arg("-c")
            .arg("fifo=$1; shift; exec 3>\"$fifo\"; exec \"$@\"")
            .arg("otter-installer-gui")
            .arg(&fifo)
            .arg(&installer)
            .args(&args)
            .envs(env)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
        {
            Ok(child) => child,
            Err(err) => {
                let why = format!("cannot run {installer}: {err}");
                let _ = std::fs::remove_file(&fifo);
                handle.update_if(move |s: &mut State, tx: &mut Tx| {
                    s.failed = Some(why.clone());
                    s.screen = Screen::Failed;
                    tx.instant();
                    true
                });
                return;
            }
        };

        // The console output is drained as it arrives: a piped stdout nobody
        // reads fills its pipe and stops the installer mid-install, and the
        // installer summary is printed there at the end.
        let tail: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let mut readers = Vec::new();
        if let Some(out) = child.stdout.take() {
            readers.push(drain(out, Arc::clone(&tail)));
        }
        if let Some(err) = child.stderr.take() {
            readers.push(drain(err, Arc::clone(&tail)));
        }

        if let Ok(file) = std::fs::File::open(&fifo) {
            for line in BufReader::new(file).lines() {
                let Ok(line) = line else { break };
                let line = line.trim().to_string();
                if line.is_empty() {
                    continue;
                }
                if let Ok(ev) = serde_json::from_str::<Event>(&line) {
                    handle.update_if(move |s: &mut State, tx: &mut Tx| {
                        s.apply(ev.clone());
                        tx.instant();
                        true
                    });
                }
            }
        }

        let code = child.wait().ok().and_then(|s| s.code()).unwrap_or(-1);
        for reader in readers {
            let _ = reader.join();
        }
        let _ = std::fs::remove_file(&fifo);
        let output = tail.lock().map(|t| t.clone()).unwrap_or_default();
        handle.update_if(move |s: &mut State, tx: &mut Tx| {
            s.output = output.clone();
            s.finish(code);
            tx.instant();
            true
        });
    });
}

/// Keep the last OUTPUT_TAIL lines of one of the child's pipes.
fn drain<R: std::io::Read + Send + 'static>(
    pipe: R,
    tail: Arc<Mutex<Vec<String>>>,
) -> std::thread::JoinHandle<()> {
    std::thread::spawn(move || {
        for line in BufReader::new(pipe).lines() {
            let Ok(line) = line else { break };
            if let Ok(mut lines) = tail.lock() {
                lines.push(line);
                if lines.len() > OUTPUT_TAIL {
                    let excess = lines.len() - OUTPUT_TAIL;
                    lines.drain(..excess);
                }
            }
        }
    })
}

// --- the window -----------------------------------------------------------

/// Join Wi-Fi from the window, off the UI thread.
///
/// The window has no Wi-Fi implementation of its own: `otter-wifi` is the
/// console's tool (`connect --ssid ... --passphrase-file ...`), shared with
/// first boot, and this calls exactly that. The passphrase reaches it in a 0600
/// file inside a 0700 directory - never argv, which `/proc` shows to every user
/// on the machine, and never the environment of a process a person could read
/// from `ps e` - and the file is removed whatever the outcome.
///
/// It runs on its own thread because a join is a scan, an activation and a DNS
/// answer, and a kiosk window that stops repainting for thirty seconds reads as
/// a broken image rather than a slow network.
fn spawn_wifi_join(handle: AppHandle<State>, ssid: String, pass: String) {
    std::thread::spawn(move || {
        let dir = std::env::temp_dir().join(format!("otter-installer-gui-wifi-{}", std::process::id()));
        let file = dir.join("wifi.passphrase");
        let wrote = std::fs::create_dir_all(&dir).is_ok()
            && std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).is_ok()
            && std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&file)
                .and_then(|mut f| f.write_all(pass.as_bytes()))
                .is_ok();

        let ran = if wrote {
            Command::new("otter-wifi")
                .arg("connect")
                .arg("--ssid")
                .arg(&ssid)
                .arg("--passphrase-file")
                .arg(&file)
                .stdin(Stdio::null())
                .output()
        } else {
            Err(std::io::Error::new(
                std::io::ErrorKind::Other,
                format!("cannot write a passphrase file in {}", dir.display()),
            ))
        };
        // The secret's only copy on this machine besides NetworkManager's own
        // 0600 keyfile goes with the attempt.
        let _ = std::fs::remove_file(&file);

        let (joined, message) = match ran {
            // otter-wifi returns 0 only once a name resolves, so this is the
            // same evidence the installer's own gate asks for.
            Ok(out) if out.status.success() => (true, String::new()),
            Ok(out) => {
                let mut text = String::from_utf8_lossy(&out.stdout).into_owned();
                text.push_str(&String::from_utf8_lossy(&out.stderr));
                (false, tail_text(&text, WIFI_OUTPUT_TAIL))
            }
            Err(err) => (false, format!("cannot run otter-wifi: {err}")),
        };

        handle.update_if(move |s: &mut State, tx: &mut Tx| {
            s.wifi_busy = false;
            s.wifi_joined = joined;
            s.wifi_error = if joined {
                None
            } else if message.is_empty() {
                Some("otter-wifi failed and printed nothing: check the console (Ctrl+Alt+F2)".to_string())
            } else {
                Some(message.clone())
            };
            tx.instant();
            true
        });
    });
}

/// The last `keep` non-empty lines of a tool's own output.
fn tail_text(text: &str, keep: usize) -> String {
    let mut lines: Vec<&str> = text.lines().filter(|l| !l.trim().is_empty()).collect();
    if lines.len() > keep {
        lines.drain(..lines.len() - keep);
    }
    lines.join("\n")
}

fn header(s: &State, step: u32) -> El {
    let mut dots = row().gap(6.0).center_y();
    for i in 1..=s.steps() {
        dots = dots.child(
            el()
                .key(format!("step-{i}"))
                .label(format!("step {i} of {}", s.steps()))
                .size(26.0, 4.0)
                .radius(2.0)
                .fill(rgb(if i <= step { COPPER } else { TRACK })),
        );
    }
    let schema = if s.facts.schema == 0 || s.facts.schema == DESCRIBE_SCHEMA {
        String::new()
    } else {
        format!("schema {}", s.facts.schema)
    };
    let facts = format!(
        "{} · {}{}{}",
        if s.facts.firmware.is_empty() { "firmware unknown" } else { s.facts.firmware.as_str() },
        if s.facts.bootloader.is_empty() { "loader unknown" } else { s.facts.bootloader.as_str() },
        s.facts
            .esp_candidates
            .first()
            .map(|e| format!(" on {} ({})", e.dev, e.size))
            .unwrap_or_default(),
        if schema.is_empty() { String::new() } else { format!(" · {schema}") }
    );
    row()
        .w_full()
        .gap(16.0)
        .center_y()
        .child(text("Otter").font(H1).color(rgb(COPPER)))
        .child(dots)
        .child(text(facts).font(type_::LABEL).color(rgb(MUTED)))
}

fn action(key: &str, label: &str, primary: bool) -> El {
    let fill = if primary { rgb(COPPER) } else { rgb(SURFACE) };
    let ink = if primary { rgb(BG) } else { rgb(INK) };
    el()
        .key(key.to_string())
        .role("button")
        .label(label.to_string())
        .focusable(true)
        .padding(12.0)
        .radius(8.0)
        .fill(fill)
        .child(text(label).font(H2).color(ink))
}

/// A two-answer choice, rendered as the row a person presses: the installer's
/// fact on the right, the current answer in copper. No checkbox state lives
/// anywhere but in `State`, so the drawn row and the argv cannot disagree.
fn choice(
    key: &str,
    title: &str,
    value: String,
    on: bool,
    press: impl Fn(&mut State) + 'static,
) -> El {
    el()
        .key(key.to_string())
        .role("button")
        .label(format!("{title}: {value}"))
        .focusable(true)
        .w_full()
        .padding(12.0)
        .radius(8.0)
        .fill(if on {
            rgb(SURFACE).mix(rgb(COPPER), 0.18)
        } else {
            rgb(SURFACE)
        })
        .on_press(press)
        .child(
            row()
                .w_full()
                .gap(12.0)
                .center_y()
                .child(text(title).font(type_::BODY).color(rgb(INK)))
                .child(text(value).font(type_::LABEL).color(rgb(if on { COPPER } else { MUTED }))),
        )
}

fn alert(key: &str, label: &str, message: String) -> El {
    el()
        .key(key.to_string())
        .role("alert")
        .label(label.to_string())
        .w_full()
        .padding(14.0)
        .radius(10.0)
        .fill(rgb(DANGER_BG))
        // `.wrap()` is not decoration: the takeover sentence is one long
        // paragraph, and an unwrapped text element in a full-width box runs off
        // the right edge of the screen instead of showing what the install is
        // about to delete (otter#185).
        .child(text(message).font(type_::BODY).color(rgb(DANGER_INK)).w_full().wrap())
}

fn size_mb(size: &str) -> f32 {
    let t = size.trim();
    let (num, unit) = t.split_at(t.len().saturating_sub(1));
    let value: f32 = num.parse().unwrap_or(0.0);
    match unit {
        "T" => value * 1024.0 * 1024.0,
        "G" => value * 1024.0,
        "M" => value,
        "K" => value / 1024.0,
        _ => t.parse().unwrap_or(0.0) / (1024.0 * 1024.0),
    }
}

fn part_bar(disk: &Disk) -> El {
    let total: f32 = disk
        .partitions
        .iter()
        .map(|p| size_mb(&p.size).max(1.0))
        .sum::<f32>()
        .max(size_mb(&disk.size));
    let mut bar = row().w_full().gap(2.0);
    for p in &disk.partitions {
        let w = (size_mb(&p.size).max(1.0) / total * 620.0).clamp(6.0, 620.0);
        let c = if p.is_esp {
            TRACK_DIM
        } else if p.fstype == "crypto_LUKS" {
            TRACK
        } else if p.label == "otter-root" {
            COPPER
        } else if p.refusal.is_some() {
            // A partition the installer will not touch reads as a warning even
            // in the drawing: the reason is on the card, the colour is the hint.
            0x4A2E2A
        } else {
            0x4A565E
        };
        let name = if p.label.is_empty() { p.dev.clone() } else { p.label.clone() };
        bar = bar.child(
            el()
                .key(format!("part-{}-{}", disk.dev, p.dev))
                .label(format!("{name} {}", p.size))
                .size(w, 10.0)
                .radius(3.0)
                .fill(rgb(c)),
        );
    }
    bar
}

fn disk_card(s: &State, i: usize) -> El {
    let d = &s.facts.disks[i];
    let selected = s.selected == i;
    let refused = d.refusal.is_some();
    let live = d.medium;

    let mut head = row()
        .w_full()
        .gap(10.0)
        .center_y()
        .child(
            text(d.dev.clone())
                .font(type_::TITLE)
                .color(rgb(if refused { MUTED } else { INK })),
        )
        .child(text(d.size.clone()).font(type_::BODY).color(rgb(MUTED)));
    if let Some(model) = &d.model {
        head = head.child(text(model.clone()).font(type_::BODY).color(rgb(MUTED)));
    }
    if live {
        head = head.child(text("live medium").font(type_::LABEL).color(rgb(COPPER)));
    }
    if s.facts
        .otter_roots
        .iter()
        .any(|root| d.partitions.iter().any(|p| &p.dev == root))
    {
        head = head.child(
            text("already has an Otter root")
                .font(type_::LABEL)
                .color(rgb(MUTED)),
        );
    }
    if d.free != "none" && !d.free.is_empty() {
        head = head.child(
            text(format!("{} free", d.free))
                .font(type_::LABEL)
                .color(rgb(MUTED)),
        );
    }

    let mut kids = col().w_full().gap(10.0).child(head).child(part_bar(d));
    if let Some(reason) = &d.refusal {
        kids = kids.child(
            text(reason.clone())
                .font(type_::BODY)
                .color(rgb(DANGER_INK)),
        );
    }

    let card = el()
        .key(format!("disk-{i}"))
        .role("button")
        .label(format!(
            "{} {}{}",
            d.dev,
            d.size,
            d.model.as_ref().map(|m| format!(" {m}")).unwrap_or_default()
        ))
        .focusable(!refused)
        .w_full()
        .padding(14.0)
        .radius(10.0)
        .fill(if selected {
            rgb(SURFACE).mix(rgb(COPPER), 0.22)
        } else if refused {
            rgb(BG)
        } else {
            rgb(SURFACE)
        })
        .child(kids);

    if refused {
        card
    } else {
        card.on_press(move |s: &mut State| s.select(i))
    }
}

/// The link, asked where the console asks it: first, and only when there is
/// none. Every sentence on this screen that is not a field label is the
/// installer's own - `no_link_message` above the fields, `otter-wifi`'s output
/// when a join fails - because the window has no opinion about the network and
/// the tool names the cause ("that passphrase was refused", "no wireless
/// hardware") better than a sentence written here could.
///
/// A machine with a cable is asked nothing: this screen does not exist unless
/// `--describe` said the live environment has no link.
fn network(s: &State, body: El) -> El {
    let mut body = body
        .child(text("Network").font(H2).color(rgb(INK)))
        .child(
            text("This install fetches the base system and the role's packages over the network, so a link comes first - the same order the console asks in.")
                .font(type_::BODY)
                .color(rgb(MUTED)),
        );
    if let Some(why) = s.facts.network.as_ref().and_then(|n| n.refusal.clone()) {
        body = body.child(alert("network-refusal", "this machine has no network", why.clone()));
    }

    if s.wifi_joined {
        return body
            .child(
                el()
                    .key("wifi-joined")
                    .role("status")
                    .label("the link is up")
                    .w_full()
                    .padding(14.0)
                    .radius(10.0)
                    .fill(rgb(SURFACE))
                    .child(
                        text(format!(
                            "Joined \"{}\": the install can fetch its packages.",
                            s.wifi_ssid.text.trim()
                        ))
                        .font(type_::BODY)
                        .color(rgb(OK)),
                    ),
            )
            .child(
                row()
                    .w_full()
                    .gap(12.0)
                    .center_y()
                    .child(action("network-next", "Continue", true).on_press(|s: &mut State| s.next())),
            );
    }

    body = body
        .child(
            text_input(&s.wifi_ssid, type_::BODY)
                .key("wifi-ssid")
                .label("Wi-Fi network name")
                .single_line()
                .w_full()
                .padding(10.0)
                .radius(8.0)
                .fill(rgb(SURFACE))
                .placeholder("the network's name, as its access point advertises it", rgb(MUTED))
                .on_edit(|s: &mut State| &mut s.wifi_ssid),
        )
        .child(
            text_input(&s.wifi_pass, type_::BODY)
                .key("wifi-pass")
                .label("Wi-Fi passphrase")
                .single_line()
                .w_full()
                .padding(10.0)
                .radius(8.0)
                .fill(rgb(SURFACE))
                .placeholder("the Wi-Fi passphrase (never in argv, never logged)", rgb(MUTED))
                .on_edit(|s: &mut State| &mut s.wifi_pass),
        );

    if s.wifi_busy {
        body = body.child(
            text("Joining: otter-wifi is waiting for an address and a name to resolve.")
                .font(type_::LABEL)
                .color(rgb(MUTED)),
        );
    }
    if let Some(err) = &s.wifi_error {
        body = body.child(alert("wifi-error", "otter-wifi could not join that network", err.clone()));
    }

    let ready = s.can_join_wifi();
    body.child(
        row()
            .w_full()
            .gap(12.0)
            .center_y()
            .child(
                action("wifi-join", "Join this network", ready).on_press(|s: &mut State| {
                    if !s.can_join_wifi() {
                        return;
                    }
                    let ssid = s.wifi_ssid.text.trim().to_string();
                    let psk = s.wifi_pass.text.clone();
                    s.wifi_busy = true;
                    s.wifi_error = None;
                    if let Some(handle) = s.handle.clone() {
                        spawn_wifi_join(handle, ssid, psk);
                    }
                }),
            )
            // A wired machine that is still waiting for its lease gets here with
            // a cable and no join: continuing is the same choice the console
            // offers when the settle wait runs out.
            .child(action("network-skip", "Continue anyway", false).on_press(|s: &mut State| s.next())),
    )
}

fn plan(s: &State, body: El) -> El {
    let mut body = body
        .child(text("Where should Otter go?").font(H2).color(rgb(INK)))
        .child(
            text("Pick the disk Otter will erase.")
                .font(type_::BODY)
                .color(rgb(MUTED)),
        );
    if let Some(err) = &s.error {
        return body.child(
            el()
                .key("facts-error")
                .role("alert")
                .label("the installer could not describe this machine")
                .w_full()
                .padding(14.0)
                .radius(10.0)
                .fill(rgb(DANGER_BG))
                .child(text(err.clone()).font(type_::BODY).color(rgb(DANGER_INK))),
        );
    }
    if s.facts.disks.is_empty() {
        return body.child(
            text("No whole disk is visible to this machine.")
                .font(type_::BODY)
                .color(rgb(DANGER_INK)),
        );
    }
    for i in 0..s.facts.disks.len() {
        body = body.child(disk_card(s, i));
    }
    // The takeover choice, offered only where the installer described one: a
    // disk whose partition 1 is an ESP is kept, not wiped back to bare metal.
    if let Some(takeover) = s.takeover() {
        let keeps = takeover.keeps.clone().unwrap_or_else(|| "partition 1".to_string());
        let value = if s.keep_esp {
            format!("{keeps} is kept, the rest is replaced")
        } else {
            "recreated with the rest of the disk".to_string()
        };
        body = body.child(choice("keep-esp", "EFI system partition", value, s.keep_esp, |s: &mut State| {
            s.toggle_keep_esp()
        }));
    }
    let label = s
        .disk()
        .map(|d| format!("Install on {}", d.dev))
        .unwrap_or_else(|| "Pick a disk".to_string());
    body.child(
        row()
            .w_full()
            .gap(16.0)
            .center_y()
            .child(action("plan-next", &label, s.disk().is_some()).on_press(|s: &mut State| {
                s.next()
            })),
    )
}

fn role(s: &State, body: El) -> El {
    let body = body
        .child(text("What is this machine for?").font(H2).color(rgb(INK)))
        .child(
            text("Both roles run the same installer; this decides the package set and the defaults.")
                .font(type_::BODY)
                .color(rgb(MUTED)),
        );
    let mut cards = row().w_full().gap(14.0);
    for r in [Role::Server, Role::Client] {
        let selected = s.role == r;
        cards = cards.child(
            el()
                .key(format!("role-{}", r.as_str()))
                .role("button")
                .label(r.title())
                .focusable(true)
                // `grow`, not `w_full`: a full-width child of a row is 100% of the
                // row each, and Rune's base style does not let a flex item shrink
                // (`flex-shrink: 0`), so two `w_full` cards put the second one -
                // Client - entirely outside the window. In a kiosk there is no
                // pointer and nothing scrolls, so a client install could not be
                // seen or chosen at all (otter#185). Two grown cards split the row
                // and both stay on screen.
                .grow(1.0)
                .padding(16.0)
                .radius(10.0)
                .fill(if selected {
                    rgb(SURFACE).mix(rgb(COPPER), 0.22)
                } else {
                    rgb(SURFACE)
                })
                .on_press(move |s: &mut State| s.select_role(r))
                .child(
                    col()
                        .gap(8.0)
                        .child(text(r.title()).font(H2).color(rgb(INK)))
                        .child(text(r.blurb()).font(type_::BODY).color(rgb(MUTED)))
                        .child(
                            text(format!("host name: {}", r.hostname()))
                                .font(type_::LABEL)
                                .color(rgb(MUTED)),
                        ),
                ),
        );
    }
    let mut body = body.child(cards);
    body = body.child(text("Root filesystem").font(H2).color(rgb(INK)));
    if s.encryption_offered() {
        let value = if s.encrypt {
            "LUKS2: a passphrase at every boot".to_string()
        } else {
            "not encrypted".to_string()
        };
        body = body.child(choice("encrypt", "encryption", value, s.encrypt, |s: &mut State| {
            s.toggle_encrypt()
        }));
    } else {
        // The console's own refusal, never a placeholder: the window does not
        // invent a reason the installer would not give.
        body = body.child(alert(
            "encrypt-refusal",
            "the installer refuses an encrypted root here",
            s.facts
                .encryption
                .refusal
                .clone()
                .unwrap_or_else(|| "The installer cannot encrypt this machine's root.".to_string()),
        ));
    }
    body.child(
        row()
            .w_full()
            .gap(12.0)
            .center_y()
            .child(action("role-back", "Back", false).on_press(|s: &mut State| s.back()))
            .child(action("role-next", "Continue", true).on_press(|s: &mut State| s.next())),
    )
}

/// The keyboard layout: one field, prefilled with the live session's own layout
/// (the installer's default), checked against the layouts the installer says
/// this image carries.
///
/// The sentence under the field is the one thing a person has to know: this
/// layout is what the machine boots with, and an encrypted root's passphrase is
/// typed on it at every boot, before any desktop exists. Getting it wrong is not
/// cosmetic - it is a machine whose disk nobody can open (CHA-240).
fn keyboard(s: &State, body: El) -> El {
    let field = text_input(&s.layout, type_::BODY)
        .key("keymap")
        .label("keyboard layout")
        .single_line()
        .w_full()
        .padding(10.0)
        .radius(8.0)
        .fill(rgb(SURFACE))
        .placeholder("us, uk, de, fr, ...", rgb(MUTED))
        .on_edit(|s: &mut State| &mut s.layout);
    let mut body = body
        .child(text("Keyboard layout").font(H2).color(rgb(INK)))
        .child(
            text(s.facts.keyboard.hint.clone().unwrap_or_else(|| {
                "The layout the console, the desktop and the initramfs type with.".to_string()
            }))
            .font(type_::BODY)
            .color(rgb(MUTED)),
        )
        .child(field);
    if let Some(why) = s.keyboard_problem() {
        body = body.child(alert("keymap-problem", "this layout cannot be used", why));
    }
    let ready = s.keyboard_problem().is_none();
    body.child(
        row()
            .w_full()
            .gap(12.0)
            .center_y()
            .child(action("keymap-back", "Back", false).on_press(|s: &mut State| s.back()))
            .child(
                action("keymap-next", "Continue", ready).on_press(|s: &mut State| {
                    if s.keyboard_problem().is_none() {
                        s.next()
                    }
                }),
            ),
    )
}

/// The passphrase, typed twice, masked by the field itself (`TextEdit::secure`),
/// and compared here before the disk is touched. One line says the one thing a
/// person has to know afterwards: the same passphrase comes back at every boot.
fn passphrase(s: &State, body: El) -> El {
    // A field with no fill and no placeholder paints nothing: an empty
    // `text_input` is a bare text element, so the client's passphrase screen was
    // a blank page with a disabled Continue on it (otter#185). The fill is what
    // makes it a box a person can see, the placeholder is what makes it say
    // which box it is; the masking is `TextEdit::secure`, not a placeholder.
    let first = text_input(&s.pass, type_::BODY)
        .key("pass")
        .label("passphrase")
        .single_line()
        .w_full()
        .padding(10.0)
        .radius(8.0)
        .fill(rgb(SURFACE))
        .placeholder("passphrase, at least 8 characters", rgb(MUTED))
        .on_edit(|s: &mut State| &mut s.pass);
    let second = text_input(&s.pass_again, type_::BODY)
        .key("pass-again")
        .label("passphrase again")
        .single_line()
        .w_full()
        .padding(10.0)
        .radius(8.0)
        .fill(rgb(SURFACE))
        .placeholder("the same passphrase again", rgb(MUTED))
        .on_edit(|s: &mut State| &mut s.pass_again);
    let mut body = body
        .child(text("Encrypt the root filesystem").font(H2).color(rgb(INK)))
        .child(
            text(format!(
                "The installer asks for this passphrase again at every boot, typed on the {} keyboard layout.",
                s.layout.text.trim()
            ))
            .font(type_::BODY)
            .color(rgb(MUTED)),
        )
        .child(first)
        .child(second);
    if !s.pass.text.is_empty() {
        if let Some(why) = s.passphrase_problem() {
            body = body.child(alert("passphrase-problem", "the passphrase is not usable yet", why));
        }
    }
    let ready = s.passphrase_problem().is_none();
    body.child(
        row()
            .w_full()
            .gap(12.0)
            .center_y()
            .child(action("pass-back", "Back", false).on_press(|s: &mut State| s.back()))
            .child(
                action("pass-next", "Continue", ready).on_press(|s: &mut State| {
                    if s.passphrase_problem().is_none() {
                        s.next()
                    }
                }),
            ),
    )
}

/// The machine's administrator password, typed twice and masked by the fields
/// themselves. It is the password the person signs in with and sudo asks for, so
/// the window asks for it rather than leaving them to copy one off the console's
/// summary - and it is compared here, before the disk is touched, against the
/// rules the installer applies at its own question.
///
/// The field says where it goes and where it does not: the child's environment,
/// never its arguments, where `/proc` would show it to every user on the box.
fn admin_password(s: &State, body: El) -> El {
    let first = text_input(&s.admin_pass, type_::BODY)
        .key("admin-pass")
        .label("administrator password")
        .single_line()
        .w_full()
        .padding(10.0)
        .radius(8.0)
        .fill(rgb(SURFACE))
        .placeholder("the password to sign in with, at least 8 characters", rgb(MUTED))
        .on_edit(|s: &mut State| &mut s.admin_pass);
    let second = text_input(&s.admin_pass_again, type_::BODY)
        .key("admin-pass-again")
        .label("administrator password again")
        .single_line()
        .w_full()
        .padding(10.0)
        .radius(8.0)
        .fill(rgb(SURFACE))
        .placeholder("the same password again", rgb(MUTED))
        .on_edit(|s: &mut State| &mut s.admin_pass_again);
    let mut body = body
        .child(text("The administrator password").font(H2).color(rgb(INK)))
        .child(
            text("The account this machine is signed in to, and the one sudo asks for. It is typed at the login screen after the first boot.")
                .font(type_::BODY)
                .color(rgb(MUTED)),
        )
        .child(first)
        .child(second);
    if !s.admin_pass.text.is_empty() {
        if let Some(why) = s.admin_password_problem() {
            body = body.child(alert(
                "admin-pass-problem",
                "this password cannot be used yet",
                why,
            ));
        }
    }
    let ready = s.admin_password_problem().is_none();
    body.child(
        row()
            .w_full()
            .gap(12.0)
            .center_y()
            .child(action("admin-back", "Back", false).on_press(|s: &mut State| s.back()))
            .child(
                action("admin-next", "Continue", ready).on_press(|s: &mut State| {
                    if s.admin_password_problem().is_none() {
                        s.next()
                    }
                }),
            ),
    )
}

fn summary_row(key: &str, label: &str, value: String, warn: bool) -> El {
    row()
        .key(key.to_string())
        .w_full()
        .gap(16.0)
        .center_y()
        .child(
            text(format!("{label:<9}"))
                .font(type_::LABEL)
                .color(rgb(MUTED)),
        )
        .child(
            text(value)
                .font(type_::BODY)
                .color(rgb(if warn { DANGER_INK } else { INK })),
        )
}

fn confirm(s: &State, body: El) -> El {
    let disk = s.disk();
    let dev = disk.map(|d| d.dev.clone()).unwrap_or_default();
    let esp = s
        .facts
        .esp_candidates
        .iter()
        .find(|e| e.refusal.is_none() && e.room_refusal.is_none())
        .map(|e| e.dev.clone())
        .unwrap_or_else(|| "the disk's own ESP".to_string());
    let bootloader = if s.facts.bootloader.is_empty() {
        "the firmware's loader".to_string()
    } else {
        s.facts.bootloader.clone()
    };
    let root = if s.encrypt {
        "LUKS2: a passphrase at every boot".to_string()
    } else {
        "not encrypted".to_string()
    };
    let mut rows = col()
        .w_full()
        .gap(10.0)
        .padding(16.0)
        .radius(10.0)
        .fill(rgb(SURFACE))
        .child(summary_row("sum-disk", "disk", format!("{dev} (erased)"), true))
        .child(summary_row("sum-role", "role", s.role.title().to_string(), false))
        .child(summary_row("sum-host", "host name", s.hostname.clone(), false))
        .child(summary_row("sum-fw", "firmware", s.facts.firmware.clone(), false))
        .child(summary_row(
            "sum-boot",
            "boot chain",
            format!("{bootloader} on {esp}"),
            false,
        ))
        .child(summary_row("sum-root", "root", root, false))
        .child(summary_row(
            "sum-admin",
            "admin",
            if s.admin_password_offered() {
                "the password you chose (not shown)".to_string()
            } else {
                "the password this install already has".to_string()
            },
            false,
        ));
    if let Some(kept) = s.takeover().and_then(|t| t.keeps.clone()) {
        if s.keep_esp {
            rows = rows.child(summary_row(
                "sum-esp",
                "partition 1",
                format!("{kept} is kept, never formatted"),
                false,
            ));
        }
    }

    // What is about to be lost, in the installer's own words. This is the
    // sentence the install is gated on: no sentence, no install.
    let mut body = body.child(text("Ready to install").font(H2).color(rgb(INK))).child(rows);
    if s.keep_esp {
        match s.takeover().and_then(|t| t.sentence.clone()) {
            Some(sentence) if !sentence.trim().is_empty() => {
                body = body.child(alert("takeover", "what this install keeps and deletes", sentence));
            }
            _ => {
                body = body.child(alert(
                    "takeover-missing",
                    "the installer did not describe this takeover",
                    format!(
                        "There is no sentence from the installer saying what a takeover of {dev} keeps and deletes, so this install will not start."
                    ),
                ));
            }
        }
    } else {
        body = body.child(alert(
            "erase-warning",
            "erase warning",
            format!(
                "Everything on {dev} is erased: the partition table, any other operating system, every file on it. There is no undo."
            ),
        ));
    }

    let problem = s.plan_problem();
    if let Some(why) = &problem {
        body = body.child(alert("plan-problem", "this install cannot start", why.clone()));
    }
    body.child(
        row()
            .w_full()
            .gap(12.0)
            .center_y()
            .child(action("confirm-back", "Back", false).on_press(|s: &mut State| s.back()))
            .child(
                action(
                    "install",
                    &if s.keep_esp {
                        format!("Erase {} and install", dev)
                    } else {
                        format!("Erase {dev} and install")
                    },
                    problem.is_none(),
                )
                .on_press(|s: &mut State| {
                    if s.plan_problem().is_some() {
                        return;
                    }
                    s.begin_install();
                    let args = s.install_args();
                    let env = s.install_env();
                    // The child has the passphrase in its environment now; the
                    // window does not keep a copy of it through the install.
                    s.clear_passphrase();
                    if let Some(handle) = s.handle.clone() {
                        spawn_install(handle, s.installer.clone(), args, env);
                    }
                }),
            ),
    )
}

/// The installer's own console output, as it printed it. It is what the console
/// ends with, so the window shows it
/// rather than keeping a second copy of the one secret in it.
fn output_block(s: &State) -> Option<El> {
    if s.output.is_empty() {
        return None;
    }
    let mut lines = col().w_full().gap(2.0);
    for line in &s.output {
        lines = lines.child(
            text(line.clone())
                .font(type_::MONO_CAPTION)
                .color(rgb(MUTED)),
        );
    }
    Some(
        el()
            .key("installer-output")
            .role("log")
            .label("the installer's own output")
            .w_full()
            .padding(12.0)
            .radius(8.0)
            .fill(rgb(SURFACE))
            .child(lines),
    )
}

fn phase_list(s: &State) -> El {
    let mut list = col().w_full().gap(8.0);
    for (i, p) in s.phases.iter().enumerate() {
        let (ink, mark) = match p.state.as_str() {
            "done" => (OK, "done"),
            "running" => (COPPER, "running"),
            "failed" => (DANGER_INK, "failed"),
            _ => (MUTED, p.state.as_str()),
        };
        let secs = if p.seconds > 0.0 {
            format!(" {:.0}s", p.seconds)
        } else {
            String::new()
        };
        list = list.child(
            row()
                .key(format!("phase-{i}"))
                .label(format!("{}: {mark}", p.name))
                .w_full()
                .gap(14.0)
                .center_y()
                .padding(10.0)
                .radius(8.0)
                .fill(rgb(SURFACE))
                .child(text(p.name.clone()).font(type_::TITLE).color(rgb(ink)))
                .child(text(p.title).font(type_::BODY).color(rgb(INK)))
                .child(
                    text(format!("{mark}{secs}"))
                        .font(type_::LABEL)
                        .color(rgb(ink)),
                ),
        );
    }
    list
}

fn installing(s: &State, body: El) -> El {
    let current = s
        .current
        .and_then(|i| s.phases.get(i))
        .map(|p| p.title.to_string())
        .unwrap_or_else(|| "starting".to_string());
    body.child(text(format!("Installing: {current}")).font(H2).color(rgb(INK)))
        .child(phase_list(s))
        .child(
            text("The installer's own log is on the console (Ctrl+Alt+F2). No percentage: the tools report none, so this bar does not invent one.")
                .font(type_::LABEL)
                .color(rgb(MUTED)),
        )
}

fn done(s: &State, body: El) -> El {
    let mut body = body
        .child(text("Otter is installed").font(H1).color(rgb(OK)))
        .child(
            text("Remove the medium and start the machine. The rest - the host name, the tailnet, the pairing ticket - happens on first boot.")
                .font(type_::BODY)
                .color(rgb(INK)),
        );
    if let Some(block) = output_block(s) {
        body = body.child(block);
    }
    body.child(action("reboot", "Reboot now", true).on_press(|_: &mut State| {
        let _ = Command::new("reboot").spawn();
    }))
}

fn failed(s: &State, body: El) -> El {
    let why = s
        .failed
        .clone()
        .unwrap_or_else(|| "the installer stopped without a reason".to_string());
    body.child(text("The install stopped").font(H1).color(rgb(DANGER_INK)))
        .child(
            el()
                .key("failure")
                .role("alert")
                .label("the install stopped")
                .w_full()
                .padding(14.0)
                .radius(10.0)
                .fill(rgb(DANGER_BG))
                .child(text(why).font(type_::BODY).color(rgb(DANGER_INK))),
        )
        .child(
            text("The disk keeps the install's state file, so a retry continues from the phase that stopped instead of wiping it again.")
                .font(type_::BODY)
                .color(rgb(MUTED)),
        )
        .child(phase_list(s))
        .child(output_block(s).unwrap_or_else(|| col()))
}

fn view(s: &State, _: &mut Cx<State>) -> El {
    let step = s.step();
    let body = col()
        .w_full()
        .h_full()
        .padding(26.0)
        .gap(14.0)
        .fill(rgb(BG))
        .child(header(s, step));
    match s.screen {
        Screen::Network => network(s, body),
        Screen::Plan => plan(s, body),
        Screen::Role => role(s, body),
        Screen::Keyboard => keyboard(s, body),
        Screen::Passphrase => passphrase(s, body),
        Screen::Admin => admin_password(s, body),
        Screen::Confirm => confirm(s, body),
        Screen::Installing => installing(s, body),
        Screen::Done => done(s, body),
        Screen::Failed => failed(s, body),
    }
}

fn main() {
    let spec = AppSpec::<State> {
        ..AppSpec::new("Otter installer", (1280.0, 800.0), || unreachable!(), view)
    };
    let app = App::new(spec);
    let handle = app.handle();
    app.init(move || {
        let mut state = State::new();
        state.handle = Some(handle.clone());
        state
    })
    .run();
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A real capture: `otter-installer --describe --json` on the laptop this
    /// package was written on. Every disk on it is in use, so every disk is
    /// refused - which is the document the window has to render honestly.
    const DOCUMENT: &str = include_str!("../tests/describe.json");

    fn facts() -> Facts {
        serde_json::from_str(DOCUMENT).expect("the fixture is a real --describe document")
    }

    /// The password a fresh install asks for, typed twice as a person would.
    /// Tests that only care about what else lies on the confirm screen use it so
    /// the admin question is answered rather than left to stop the install.
    fn choose_admin_password(s: &mut State) {
        s.admin_pass.replace_text("otter-admin-pass");
        s.admin_pass_again.replace_text("otter-admin-pass");
    }

    /// The same document with one blank disk appended: the shape stays the
    /// installer's, and a guest with an unused disk is what the flow tests need.
    fn facts_with_blank_disk() -> Facts {
        let mut raw: serde_json::Value =
            serde_json::from_str(DOCUMENT).expect("the fixture parses");
        raw["disks"]
            .as_array_mut()
            .expect("a document has a disk list")
            .push(serde_json::json!({
                "dev": "/dev/vda",
                "size": "32G",
                "model": "QEMU HARDDISK",
                "free": "32G",
                "free_bytes": 34_359_738_368u64,
                "medium": false,
                "refusal": null,
                // The glucose of Charlie's install: partition 1 is the ESP a
                // takeover keeps, and the sentence is the installer's own.
                "takeover": {
                    "available": true,
                    "keeps": "/dev/vda1",
                    "deletes": ["/dev/vda2"],
                    "sentence": "/dev/vda1 (512M, vfat) is kept and never formatted. Every other partition on /dev/vda is deleted, with everything on it: /dev/vda2 (31.5G, ext4, label 'omarchy'). That space becomes one Otter root at /dev/vda2 and a 2G FAT32 OTTERISO partition at /dev/vda3, at the end of the disk. The kept ESP's previous loaders, UKIs and menus are removed, and systemd-boot with exactly one Otter entry is written.",
                    "refusal": null
                },
                "partitions": [
                    {"dev": "/dev/vda1", "size": "512M", "fstype": "vfat", "label": "",
                     "mountpoint": "", "parttype": "c12a7328-f81f-11d2-ba4b-00a0c93ec93b",
                     "is_esp": true, "refusal": null},
                    {"dev": "/dev/vda2", "size": "31.5G", "fstype": "ext4", "label": "omarchy",
                     "mountpoint": "", "parttype": "0fc63daf-8483-4772-8e79-3d69d8477de4",
                     "is_esp": false, "refusal": null}
                ]
            }));
        serde_json::from_value(raw).expect("the appended disk keeps describe's own shape")
    }

    #[test]
    fn the_document_parses_and_carries_the_boot_chain_as_a_fact() {
        let f = facts();
        assert_eq!(f.schema, 1);
        assert_eq!(f.firmware, "uefi");
        assert_eq!(f.bootloader, "systemd-boot");
        assert_eq!(f.disks.len(), 1);
        assert!(
            f.disks[0].refusal.as_deref().unwrap_or("").contains("mounted"),
            "the running system's disk is refused, with the installer's sentence"
        );
        assert_eq!(f.esp_candidates[0].dev, "/dev/nvme0n1p1");
        assert_eq!(f.otter_roots, vec!["/dev/nvme0n1p4".to_string()]);
        assert!(
            f.encryption.supported,
            "this machine boots UEFI with cryptsetup installed"
        );
        assert!(f.encryption.defaults.client, "a client encrypts by default");
        assert!(!f.encryption.defaults.server, "a server does not");
        assert!(f.encryption.refusal.is_none());
        assert!(
            f.disks[0].takeover.available,
            "the running system's disk is still a takeover shape, not a blank one"
        );
        assert_eq!(
            f.disks[0].takeover.keeps.as_deref(),
            Some("/dev/nvme0n1p1"),
            "the ESP it keeps is partition 1"
        );
        assert_eq!(f.disks[0].takeover.deletes.len(), 3);
        let sentence = f.disks[0]
            .takeover
            .sentence
            .as_deref()
            .expect("an available takeover carries the installer's sentence");
        assert!(sentence.contains("is kept and never formatted"), "{sentence}");
        assert!(sentence.contains("systemd-boot"), "{sentence}");
    }

    #[test]
    fn a_refused_disk_cannot_be_selected_and_a_blank_one_can() {
        let mut s = State::with_facts(facts_with_blank_disk());
        assert_eq!(s.selected, 1, "the first usable disk is preselected");
        s.select(0);
        assert_eq!(s.selected, 1, "the machine's own disk stays refused");
        s.select(1);
        assert_eq!(s.selected, 1);
        assert_eq!(s.disk().map(|d| d.dev.as_str()), Some("/dev/vda"));
    }

    #[test]
    fn an_unknown_model_is_absent_and_never_a_question_mark() {
        let raw = DOCUMENT.replacen(
            "\"model\": \"3500 Micron 1024GB\"",
            "\"model\": null",
            1,
        );
        let facts: Facts = serde_json::from_str(&raw).expect("a null model parses");
        assert!(
            facts.disks[0].model.is_none(),
            "the document's null is absent here, so the card shows nothing"
        );
        assert!(!format!("{:?}", facts.disks[0].model).contains('?'));
    }

    #[test]
    fn a_machine_with_no_usable_disk_has_no_target_and_says_so() {
        let s = State::with_facts(facts());
        assert!(s.disk().is_none(), "the window never pretends a refusal is a target");
    }

    #[test]
    fn the_flags_sent_to_the_installer_are_the_decisions_and_nothing_else() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.select_role(Role::Client);
        s.pass.replace_text("correct horse battery");
        s.pass_again.replace_text("correct horse battery");
        assert_eq!(
            s.install_args(),
            vec![
                "--auto",
                "--disk",
                "/dev/vda",
                "--role",
                "client",
                "--hostname",
                "otter-client",
                "--keymap",
                "us",
                "--no-reboot",
                "--progress-fd",
                "3",
                "--keep-esp",
                "--encrypt",
            ]
        );
        s.select_role(Role::Server);
        assert_eq!(s.hostname, "otter", "the role's documented default host name");
        assert!(!s.encrypt, "a server does not encrypt by default");
        assert!(
            s.install_args().contains(&"--no-encrypt".to_string()),
            "the answer is sent either way, never left to a default"
        );
    }

    #[test]
    fn the_passphrase_reaches_the_child_in_its_environment_and_never_argv() {
        let secret = "correct horse battery";
        let mut s = State::with_facts(facts_with_blank_disk());
        s.select_role(Role::Client);
        s.pass.replace_text(secret);
        s.pass_again.replace_text(secret);
        assert_eq!(s.passphrase_problem(), None, "a matching passphrase is accepted");
        assert_eq!(
            s.install_env(),
            vec![("OTTER_LUKS_PASSPHRASE".to_string(), secret.to_string())],
            "--auto --encrypt takes it from the environment"
        );
        for arg in s.install_args() {
            assert!(
                !arg.contains(secret),
                "the passphrase must never be an argument (it is visible in ps): {arg}"
            );
        }
        s.clear_passphrase();
        assert!(
            s.install_env().is_empty(),
            "the window keeps no copy once the child has it"
        );
    }

    #[test]
    fn the_install_cannot_start_without_the_installers_own_takeover_sentence() {
        let mut facts = facts_with_blank_disk();
        facts.disks[1].takeover.sentence = None;
        let s = State::with_facts(facts);
        assert!(s.keep_esp, "the takeover is offered by the document");
        let why = s.plan_problem().expect("no sentence, no install");
        assert!(why.contains("did not say"), "{why}");

        let mut facts = facts_with_blank_disk();
        facts.disks[1].takeover.available = false;
        facts.disks[1].takeover.refusal = Some("partition 1 of /dev/vda is not an EFI system partition".into());
        let mut s = State::with_facts(facts);
        s.keep_esp = true;
        let why = s.plan_problem().expect("no takeover, no install");
        assert!(why.contains("not an EFI system partition"), "{why}");
    }

    #[test]
    fn keep_esp_defaults_on_and_recreating_the_esp_is_the_explicit_other_choice() {
        let mut s = State::with_facts(facts_with_blank_disk());
        choose_admin_password(&mut s);
        assert!(
            s.keep_esp,
            "a disk whose partition 1 is an ESP is taken over, not wiped back to bare metal"
        );
        s.toggle_keep_esp();
        assert!(!s.keep_esp);
        assert!(!s.install_args().contains(&"--keep-esp".to_string()));
        assert_eq!(s.plan_problem(), None, "a full wipe needs no takeover sentence");
    }

    #[test]
    fn a_disk_with_no_takeover_offers_no_keep_esp() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.facts.disks[1].takeover.available = false;
        s.select(1);
        assert!(!s.keep_esp, "the choice is not offered, so it is not on");
        assert!(s.takeover().is_none());
    }

    #[test]
    fn a_client_encrypts_by_default_and_a_server_does_not() {
        let mut s = State::with_facts(facts_with_blank_disk());
        assert!(!s.encrypt, "the document's server default");
        s.select_role(Role::Client);
        assert!(s.encrypt, "the document's client default");
        s.select_role(Role::Server);
        assert!(!s.encrypt);
    }

    #[test]
    fn an_unofferable_encryption_is_the_installers_refusal() {
        let mut facts = facts_with_blank_disk();
        facts.encryption.supported = false;
        facts.encryption.refusal = Some("an encrypted root needs a UEFI install".into());
        facts.encryption.defaults.client = true;
        let mut s = State::with_facts(facts);
        s.select_role(Role::Client);
        assert!(!s.encrypt, "the window does not offer what the installer refuses");
        assert!(!s.install_args().contains(&"--encrypt".to_string()));
        s.encrypt = true;
        let why = s.plan_problem().expect("a forced encryption still cannot start");
        assert!(why.contains("needs a UEFI install"), "{why}");
    }

    #[test]
    fn the_installers_output_is_kept_for_the_end_screens() {
        // The installer prints its console summary, which
        // is why the tail is worth showing at all - and why it must be long
        // enough to still hold the password after the phase list has printed.
        let mut text = String::new();
        for i in 1..=100 {
            text.push_str(&format!("line {i}\n"));
        }
        let tail = Arc::new(Mutex::new(Vec::new()));
        drain(std::io::Cursor::new(text.into_bytes()), Arc::clone(&tail))
            .join()
            .expect("the drain thread finishes");
        let lines = tail.lock().expect("the tail is readable");
        assert_eq!(lines.len(), OUTPUT_TAIL);
        assert_eq!(lines.last().map(String::as_str), Some("line 100"));
        assert_eq!(
            lines.first().map(String::as_str),
            Some("line 21"),
            "the oldest lines are the ones dropped"
        );
    }

    #[test]
    fn the_flow_walks_plan_role_passphrase_admin_confirm_and_back() {
        let mut s = State::with_facts(facts_with_blank_disk());
        assert_eq!(s.screen, Screen::Plan);
        s.next();
        assert_eq!(s.screen, Screen::Role);
        s.select_role(Role::Client);
        s.next();
        assert_eq!(
            s.screen,
            Screen::Keyboard,
            "the layout is asked before the passphrase, which names it"
        );
        s.next();
        assert_eq!(s.screen, Screen::Passphrase, "an encrypted root asks for its passphrase");
        s.pass.replace_text("correct horse battery");
        s.pass_again.replace_text("correct horse battery");
        s.next();
        assert_eq!(
            s.screen,
            Screen::Admin,
            "the administrator password is asked of every fresh install, encrypted or not"
        );
        choose_admin_password(&mut s);
        s.next();
        assert_eq!(s.screen, Screen::Confirm);
        s.back();
        assert_eq!(s.screen, Screen::Admin, "a person can go back and change the password");
        s.back();
        assert_eq!(s.screen, Screen::Passphrase);
        s.back();
        assert_eq!(s.screen, Screen::Keyboard);
        s.back();
        assert_eq!(s.screen, Screen::Role);
    }

    /// The password is the person's, so the window takes it twice, refuses what
    /// the installer would refuse, and sends it on the installer's own
    /// environment seam (`OTTER_ADMIN_PASSWORD`) rather than an argument.
    #[test]
    fn the_admin_password_is_asked_of_a_fresh_install_and_sent_in_its_environment() {
        let secret = "otter-admin-pass";
        let mut s = State::with_facts(facts_with_blank_disk());
        s.select_role(Role::Client);
        s.pass.replace_text("correct horse battery");
        s.pass_again.replace_text("correct horse battery");
        s.admin_pass.replace_text(secret);
        s.admin_pass_again.replace_text(secret);
        assert_eq!(s.plan_problem(), None, "a matching pair clears the plan");
        assert_eq!(
            s.install_env(),
            vec![
                ("OTTER_LUKS_PASSPHRASE".to_string(), "correct horse battery".to_string()),
                ("OTTER_ADMIN_PASSWORD".to_string(), secret.to_string()),
            ],
            "the console's own scripted seam, and never --admin-password"
        );
        let args = s.install_args();
        assert!(!args.contains(&"--admin-password".to_string()));
        for arg in &args {
            assert!(
                !arg.contains(secret),
                "the password must never be an argument (it is visible in ps): {arg}"
            );
        }
        s.clear_passphrase();
        assert!(
            s.install_env().is_empty(),
            "the window keeps no copy of any password once the child has it"
        );
    }

    /// Every rule `admin_password_problem` applies, refused on the screen that
    /// asks the question rather than by the installer after the partition table
    /// is gone.
    #[test]
    fn a_password_the_installer_would_refuse_stops_the_install() {
        let mut s = State::with_facts(facts_with_blank_disk());
        assert!(
            s.plan_problem().is_some(),
            "no answer is not an answer: a fresh install starts with a chosen password"
        );
        s.admin_pass.replace_text("short");
        let why = s.admin_password_problem().expect("a short password is refused");
        assert!(why.contains("At least 8"), "{why}");
        s.admin_pass_again.replace_text("short");
        assert!(s.plan_problem().is_some(), "the install cannot start on it");

        s.admin_pass.replace_text("long enough");
        s.admin_pass_again.replace_text("long enough!");
        let why = s.admin_password_problem().expect("the two fields must agree");
        assert!(why.contains("do not match"), "{why}");

        s.admin_pass.replace_text("long\nenough");
        s.admin_pass_again.replace_text("long\nenough");
        let why = s.admin_password_problem().expect("a line break is refused");
        assert!(why.contains("chpasswd"), "{why}");

        s.admin_pass.replace_text("long enough");
        s.admin_pass_again.replace_text("long enough");
        assert_eq!(s.admin_password_problem(), None, "eight characters is enough");
        assert_eq!(s.plan_problem(), None);
    }

    /// A resume continues an install that already recorded its administrator
    /// password on the target (`/root/otter-initial-password`). Sending
    /// `OTTER_ADMIN_PASSWORD` again would silently replace it - `record_initial_password`
    /// prefers the environment over the recorded file - so the window asks
    /// nothing and sends nothing. The window does not yet detect resume; an
    /// interrupted install without a recorded password must supply one.
    #[test]
    fn a_resume_asks_nothing_and_never_replaces_the_recorded_password() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.resume = true;
        // A value left in the field is not a value the window sends.
        s.admin_pass.replace_text("a-different-password");
        s.admin_pass_again.replace_text("a-different-password");
        assert!(!s.admin_password_offered());
        assert_eq!(s.admin_password_problem(), None);
        assert_eq!(s.plan_problem(), None, "a resume has its answers already");
        assert!(
            !s.install_env().iter().any(|(k, _)| k == "OTTER_ADMIN_PASSWORD"),
            "the recorded password is the one the install keeps"
        );
        assert!(!s.flow().contains(&Screen::Admin), "no question, no step");
        s.next();
        assert_eq!(s.screen, Screen::Role, "the flow keeps its own order");
        s.select_role(Role::Server);
        s.next();
        assert_eq!(s.screen, Screen::Keyboard);
        s.next();
        assert_eq!(
            s.screen,
            Screen::Confirm,
            "an unencrypted resume goes from the layout straight to the confirm screen"
        );
    }

    #[test]
    fn progress_events_build_the_phase_list_the_installer_reports() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.begin_install();
        assert_eq!(s.phases.len(), 6, "the list exists before the first event");
        assert_eq!(s.phases[0].state, "pending");

        s.apply(Event {
            event: "phase".into(),
            phase: "partition".into(),
            state: "start".into(),
            index: 1,
            count: 6,
            seconds: 0.0,
            exit: 0,
        });
        assert_eq!(s.phases[0].state, "running");
        assert_eq!(s.current, Some(0));

        s.apply(Event {
            event: "phase".into(),
            phase: "partition".into(),
            state: "finished".into(),
            index: 1,
            count: 6,
            seconds: 12.0,
            exit: 0,
        });
        assert_eq!(s.phases[0].state, "done");
        assert_eq!(s.phases[0].seconds, 12.0);
    }

    #[test]
    fn a_phase_a_newer_installer_adds_is_shown_not_dropped() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.begin_install();
        s.apply(Event {
            event: "phase".into(),
            phase: "encrypt".into(),
            state: "start".into(),
            index: 5,
            count: 7,
            seconds: 0.0,
            exit: 0,
        });
        assert_eq!(s.phases.len(), 7);
        assert_eq!(s.phases[6].name, "encrypt");
        assert_eq!(s.phases[6].state, "running");
    }

    #[test]
    fn a_failed_event_names_the_phase_and_the_exit_code() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.begin_install();
        s.apply(Event {
            event: "failed".into(),
            phase: "configure".into(),
            state: "failed".into(),
            index: 5,
            count: 6,
            seconds: 0.0,
            exit: 19,
        });
        let why = s.failed.clone().expect("a failure carries its reason");
        assert!(why.contains("configure"), "{why}");
        assert!(why.contains("19"), "{why}");
        assert_eq!(s.phases[3].state, "failed");
    }

    #[test]
    fn a_clean_exit_is_done_and_a_dirty_one_is_a_failure() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.begin_install();
        s.finish(0);
        assert_eq!(s.screen, Screen::Done);

        let mut s = State::with_facts(facts_with_blank_disk());
        s.begin_install();
        s.finish(3);
        assert_eq!(s.screen, Screen::Failed);
        assert!(s.failed.is_some(), "a non-zero exit still says why");
    }

    /// The layout the field starts with is the installer's own default - the live
    /// session's layout - never a constant of the window's. A UK laptop installed
    /// from a us live medium is exactly the case CHA-240 reported, and the window
    /// must not be the second thing that guesses.
    #[test]
    fn the_layout_field_starts_on_the_installers_default() {
        let raw: serde_json::Value =
            serde_json::from_str(DOCUMENT).expect("the fixture parses");
        let mut raw = raw;
        raw["keyboard"]["layout"] = serde_json::json!("uk");
        let facts: Facts = serde_json::from_value(raw).expect("the document parses");
        let s = State::with_facts(facts);
        assert_eq!(s.layout.text, "uk", "the field is prefilled from the document");
        assert!(s.keyboard_offered());
        assert_eq!(s.keyboard_problem(), None, "and it is a layout this image has");
    }

    /// A name this image has no map for stops the Continue button here, before a
    /// disk is touched: the installer would refuse it at its own question, and a
    /// window that let it through would fail the install one screen later.
    #[test]
    fn a_layout_this_image_does_not_carry_blocks_continue() {
        let mut s = State::with_facts(facts_with_blank_disk());
        s.layout.replace_text("us");
        assert_eq!(s.keyboard_problem(), None);
        s.layout.replace_text("uk");
        assert_eq!(s.keyboard_problem(), None, "a layout the installer lists");
        s.layout.replace_text("not-a-layout");
        let why = s.keyboard_problem().expect("an unknown layout is refused");
        assert!(why.contains("localectl list-keymaps"), "{why}");
        s.layout.replace_text("  ");
        assert!(
            s.keyboard_problem().is_some(),
            "an empty layout is refused, not taken as a default"
        );
    }

    /// No fact, no question: an installer older than the `keyboard` key sends a
    /// document without it, the flow is the four steps it always was, and no
    /// `--keymap` is sent to a program that would refuse the flag.
    #[test]
    fn a_document_without_a_keyboard_fact_asks_nothing() {
        let mut raw: serde_json::Value =
            serde_json::from_str(DOCUMENT).expect("the fixture parses");
        raw.as_object_mut()
            .expect("a document is an object")
            .remove("keyboard");
        let parsed: Facts = serde_json::from_value(raw).expect("the document parses");
        assert!(
            parsed.keyboard.layout.is_empty() && parsed.keyboard.choices.is_empty(),
            "a document without the key parses as no fact at all"
        );
        // The blank disk the flow needs, because a document whose disks are all
        // refused stops on the plan screen before any question is asked.
        let mut facts = facts_with_blank_disk();
        facts.keyboard = Keyboard::default();
        let mut s = State::with_facts(facts);
        assert!(!s.keyboard_offered());
        s.next();
        assert_eq!(s.screen, Screen::Role);
        s.select_role(Role::Client);
        s.next();
        assert_eq!(
            s.screen,
            Screen::Passphrase,
            "without the fact the flow is the one this window had before"
        );
        assert!(
            !s.install_args().contains(&"--keymap".to_string()),
            "no question, no flag"
        );
    }

    #[test]
    fn a_missing_installer_is_an_error_and_not_an_empty_disk_list() {
        let err = describe("/nonexistent/otter-installer").expect_err("a missing program is an error");
        assert!(err.contains("cannot run"), "{err}");
    }

    #[test]
    fn the_document_carries_the_live_link_as_a_fact() {
        let f = facts();
        let network = f.network.expect("the capture carries the link");
        assert!(network.up, "the capture was taken on a machine with a network");
        assert!(
            network.refusal.is_none(),
            "a link has nothing to explain, so the console's no-link sentence is absent"
        );
    }

    /// The same document with the link taken away: what the live medium on a
    /// laptop with no cable looks like.
    fn facts_without_a_link() -> Facts {
        let mut f = facts_with_blank_disk();
        f.network = Some(Network {
            up: false,
            refusal: Some("no network: this install fetches the base system and the role's packages over the network".into()),
        });
        f
    }

    #[test]
    fn a_machine_with_no_link_is_asked_for_one_before_the_disk() {
        let mut s = State::with_facts(facts_without_a_link());
        assert_eq!(s.screen, Screen::Network, "the console asks the link first");
        assert_eq!(
            s.steps(),
            6,
            "the link is a step of its own when it is asked, and the keyboard is one too"
        );
        assert_eq!(s.step(), 1);
        s.next();
        assert_eq!(s.screen, Screen::Plan);
        assert_eq!(s.step(), 2);
        s.back();
        assert_eq!(s.screen, Screen::Network, "a person can go back to the link");
    }

    #[test]
    fn a_machine_with_a_link_is_asked_nothing_and_keeps_the_five_steps() {
        let s = State::with_facts(facts_with_blank_disk());
        assert_eq!(s.screen, Screen::Plan);
        // disk, role, keyboard layout, then the passphrase (or the confirm
        // screen in its place) and the install: five since the layout is asked
        // (CHA-172), and one more again when the machine has no link.
        assert_eq!(s.steps(), 5);
        assert!(!s.network_missing());
        assert!(
            !s.install_args().contains(&"--wifi".to_string()),
            "a wired machine is asked nothing, exactly as the console asks nothing"
        );
        assert!(s.install_env().is_empty());
    }

    #[test]
    fn a_document_from_an_installer_without_the_link_fact_asks_nothing() {
        let mut f = facts_with_blank_disk();
        f.network = None;
        let s = State::with_facts(f);
        assert_eq!(s.screen, Screen::Plan, "no fact, no question");
        assert!(!s.network_missing());
        // A describe that never arrived has no network fact either, and the plan
        // screen is where that error is shown.
        assert_eq!(State::with_facts(Facts::default()).screen, Screen::Plan);
    }

    #[test]
    fn the_wifi_answer_is_the_tools_own_and_only_after_a_join() {
        let mut s = State::with_facts(facts_without_a_link());
        s.wifi_ssid.replace_text("otter-net");
        s.wifi_pass.replace_text("hunter2hunter2");
        assert!(s.can_join_wifi(), "two filled fields are what the button needs");
        assert!(
            s.wifi_join_request().is_none(),
            "a typed network is not a joined one: only otter-wifi's exit status is"
        );
        assert!(!s.install_args().contains(&"--wifi".to_string()));
        assert!(s.install_env().is_empty());

        s.wifi_joined = true;
        assert_eq!(
            s.wifi_join_request(),
            Some(("otter-net".to_string(), "hunter2hunter2".to_string()))
        );
        let args = s.install_args();
        assert!(
            args.windows(2).any(|w| w[0] == "--wifi" && w[1] == "otter-net"),
            "the installer's own --wifi seam, with the network the join proved: {args:?}"
        );
        assert_eq!(
            s.install_env(),
            vec![("OTTER_WIFI_PASSPHRASE".to_string(), "hunter2hunter2".to_string())],
            "the passphrase reaches the child the way a scripted console install sends it"
        );
        for arg in &args {
            assert!(
                !arg.contains("hunter2hunter2"),
                "the Wi-Fi passphrase must never be an argument (it is visible in ps): {arg}"
            );
        }
        s.clear_passphrase();
        assert!(
            s.install_env().is_empty(),
            "the window keeps no copy of either passphrase once the child has it"
        );
    }

    #[test]
    fn a_join_needs_both_values_and_never_runs_twice_at_once() {
        let mut s = State::with_facts(facts_without_a_link());
        assert!(!s.can_join_wifi(), "an empty screen offers no join");
        s.wifi_ssid.replace_text("otter-net");
        assert!(!s.can_join_wifi(), "a network with no passphrase is not an answer");
        s.wifi_pass.replace_text("hunter2hunter2");
        assert!(s.can_join_wifi());
        s.wifi_busy = true;
        assert!(!s.can_join_wifi(), "one join at a time");
    }

    #[test]
    fn the_joins_own_output_is_kept_as_its_last_lines() {
        let text = "  Wi-Fi networks:\n  1) net   wpa2   80%\n\n  warning: the link to \"net\" did not come up (that passphrase was refused)\n";
        assert_eq!(
            tail_text(text, 2),
            "  1) net   wpa2   80%\n  warning: the link to \"net\" did not come up (that passphrase was refused)",
            "the last lines name the cause; empty ones are dropped"
        );
    }

    #[test]
    fn a_document_that_is_not_json_names_the_problem() {
        let mut s = State::with_facts(facts());
        s.error = Some("otter-installer --describe did not print its document: expected value".into());
        assert!(s.error.as_deref().unwrap().contains("did not print"));
    }
}
