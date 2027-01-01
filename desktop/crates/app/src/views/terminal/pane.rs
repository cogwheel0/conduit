//! A terminal server's pane: its console or its files, as mobile's
//! Terminal tab shows them, with the listening ports below the console.
//!
//! The pane attaches to its server once (`terminal.attach`, the page scope
//! mobile's sidebar terminal uses), connects the console at once (mobile's
//! auto-connect), keeps the files and ports live (`terminal.watch`), and
//! lets the handle go when it closes (`terminal.detach`). A new daemon
//! session (a restart) attaches again.
//!
//! A port opens in a preview, or, where the server shows a machine's ports
//! only in its own browser (Open WebUI 0.14.2), in the Computer viewer on
//! that browser's tab at it; the daemon says which (`portsOpenIn`).

use std::cell::Cell;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::strings::ActiveStrings as _;
use conduit_components::theme::with_alpha;
use conduit_components::views::focus::ControlExt as _;
use conduit_components::views::kit::{Button, IconButton, Segment, Segmented, bare_input};
use conduit_protocol::{
    Event, TerminalAttach, TerminalAttached, TerminalHandleRef, TerminalPort, TerminalPortsOpen,
    TerminalShells, events, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClickEvent, Context, Entity, FocusHandle, Focusable, FontWeight, Role,
    SharedString, Subscription, Task, Window, div, px,
};

use super::console::{self, Console, ConsoleEvent, LinkStatus};
use super::files::{FilesView, NeedsTerminal, NotReadAgain};
use super::viewer::{SESSION_ENDED, handle_is_missing};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::connection::ConnectionEvent;
use crate::stores::navigation::AreaItem;
use crate::views::not_loaded;
use crate::views::sidebar_model::TerminalRow;

/// Settings › Keyboard › "Use Option as Meta Key".
fn option_as_meta(cx: &App) -> bool {
    cx.try_global::<crate::AppState>()
        .is_some_and(|s| s.settings.read(cx).prefs.desktop.terminal_option_as_meta)
}

/// The toolbar's commands, from the header's More once a narrow header
/// folds them: show the console or the files; connect or disconnect; the
/// shells that run.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_terminal, no_json)]
pub enum ToolbarCommand {
    Console,
    Files,
    Connect,
    Disconnect,
    Shells,
}

/// The toolbar title's server menu: opens server `0`'s pane.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_terminal, no_json)]
pub struct SwitchServer(pub String);

/// The server picker (mobile's, in the toolbar's title): every terminal
/// server the page can open (none that needs a saved chat), the one shown
/// checked.
pub fn server_menu(
    current: &str,
    position: gpui_kit::Point<gpui_kit::Pixels>,
    window: &mut Window,
    cx: &mut App,
) {
    let servers: Vec<(String, String)> = cx
        .try_global::<crate::AppState>()
        .map(|s| s.stores.areas.read(cx))
        .map(|a| {
            a.terminals
                .iter()
                .flatten()
                .filter(|t| !t.requires_saved_chat)
                .map(|t| {
                    let name = if t.name.trim().is_empty() {
                        t.id.clone()
                    } else {
                        t.name.clone()
                    };
                    (t.id.clone(), name)
                })
                .collect()
        })
        .unwrap_or_default();
    let mut menu = gpui_kit::component::native_menu::NativeMenu::new();
    for (id, name) in servers {
        menu = menu.menu_with_check(name, id == current, Box::new(SwitchServer(id)));
    }
    menu.show(position, window, cx);
}

/// What the pane shows: mobile's Console/Files switch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Console,
    Files,
}

/// The pane's hold on its server.
#[derive(Clone, Debug, PartialEq)]
pub enum Attach {
    Pending,
    Ready(TerminalAttached),
    Failed,
    /// Another account is in use: it goes on once its own is.
    Away,
}

impl Attach {
    fn failed(&self) -> bool {
        matches!(self, Self::Failed | Self::Away)
    }
}

/// How reading the listening ports went.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PortsRead {
    Pending,
    Done,
    /// There is no list: one with ports in it stays when it can't be read
    /// again.
    Failed,
}

pub struct TerminalPane {
    stores: Stores,
    server_id: String,
    attach: Attach,
    pub console: Entity<Console>,
    pub files: Entity<FilesView>,
    mode: Mode,
    ports: Vec<TerminalPort>,
    ports_read: PortsRead,
    /// The newest word on the ports, a read begun or what the daemon told: a
    /// read begun before it says nothing any more.
    ports_word: u64,
    ports_open: bool,
    /// Their section's height as last drawn.
    ports_height: Rc<Cell<f32>>,
    /// What the shell called itself (OSC 0/2), for the toolbar's subtitle.
    shell_title: Option<String>,
    find_input: Entity<InputState>,
    find_open: bool,
    /// Whether the console had focus when the pane last drew, and whether
    /// the keyboard brought it there (Tab, Go › Move Focus to Next Area):
    /// then the bar under it says how to leave, since Tab is the shell's.
    console_focused: bool,
    keyboard_entry: bool,
    /// Bumped by each attach and the release: an older one's late handle is
    /// let go.
    generation: u64,
    /// The account the page is of, which every attach names: the daemon refuses
    /// it once another is in use. While the window doesn't know it, the page
    /// waits.
    account: Option<String>,
    /// The last attach was the page's own, for a session that had ended: it
    /// makes no second one by itself.
    again: bool,
    /// The daemon's process that has the handle.
    daemon: Option<u32>,
    /// Handles let go whose `terminal.detach` failed (a transport that
    /// dropped again, say): each keeps the machine, Computer included, in
    /// a daemon that outlived it. Asked again at the next attach (a
    /// reconnect) and at release; the daemon takes a handle it no longer
    /// has.
    unretired: Vec<String>,
    _tasks: Vec<Task<()>>,
    esc_key: crate::views::esc_key::EscKey,
    _subscriptions: Vec<Subscription>,
}

impl Focusable for TerminalPane {
    fn focus_handle(&self, cx: &App) -> FocusHandle {
        match self.mode {
            Mode::Console => self.console.read(cx).focus_handle(cx),
            Mode::Files => self.files.read(cx).focus_handle(cx),
        }
    }
}

impl TerminalPane {
    pub fn new(
        stores: Stores,
        server_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let console = cx.new(Console::new);
        let files = cx.new(|cx| FilesView::new(stores.clone(), window, cx));
        let hint = cx.l10n().desktop_terminal_find();
        let find_input = cx.new(|cx| InputState::new(window, cx).placeholder(hint));
        let meta = option_as_meta(cx);
        console.update(cx, |c, _| c.option_as_meta = meta);
        stores.connection.update(cx, |c, _| {
            c.subscribe("terminal", &[events::TERMINAL_CHANGED], vec![])
        });
        let intercept = super::console::intercept_keys(console.downgrade(), cx);
        let mut subscriptions = vec![
            intercept,
            cx.subscribe_in(
                &console,
                window,
                |this, _, e: &ConsoleEvent, window, cx| match e {
                    ConsoleEvent::Status(status) => {
                        // Lost with the connection that is back already.
                        // An attach under way brings a shell of its own.
                        let ended = matches!(status, LinkStatus::Disconnected | LinkStatus::Failed);
                        if ended && this.console.read(cx).choice_failed() {
                            this.list_shells(true, window, cx);
                        } else if ended
                            && this.handle().is_some()
                            && this.console.read(cx).lost_before_return()
                        {
                            this.connect(cx);
                        }
                        cx.notify();
                    }
                    ConsoleEvent::Title(title) => {
                        this.shell_title = title.clone().filter(|t| !t.trim().is_empty());
                        cx.notify();
                    }
                    ConsoleEvent::Notice(text) => {
                        let text = text.clone();
                        this.stores.toasts.update(cx, |t, cx| {
                            t.show(conduit_protocol::NoticeLevel::Info, text, cx)
                        });
                    }
                },
            ),
            cx.observe(&stores.accounts, |this, accounts, cx| {
                // The account is known now, or the switch that refused the
                // page before brought its own account.
                let own = accounts.read(cx).active().map(|a| &a.id) == this.account.as_ref();
                let waits = this.account.is_none() && this.attach == Attach::Pending;
                if waits || own && this.attach == Attach::Away {
                    this.attach_now(cx);
                }
            }),
            cx.subscribe(&files, |this, _, needs: &NeedsTerminal, cx| {
                if needs.asked || !this.again {
                    this.attach_again(cx);
                }
            }),
            cx.subscribe(&files, |this, files, _: &NotReadAgain, cx| {
                if this.shows_files(cx) {
                    files.update(cx, |f, cx| f.say_not_read(cx));
                }
            }),
            cx.subscribe(
                &stores.connection,
                |this, _, e: &ConnectionEvent, cx| match e {
                    ConnectionEvent::Connected { .. } => this.connected(cx),
                    ConnectionEvent::Daemon(event) => {
                        if let Event::TerminalChanged(changed) = event.as_ref()
                            && this.handle() == Some(changed.handle.as_str())
                        {
                            if changed.files {
                                this.files.update(cx, |f, cx| f.follow(cx));
                            }
                            if let Some(ports) = &changed.ports {
                                this.ports = ports.clone();
                                this.ports_read = PortsRead::Done;
                                this.ports_word += 1;
                                cx.notify();
                            }
                        }
                    }
                    _ => {}
                },
            ),
            cx.subscribe_in(
                &find_input,
                window,
                |this, input: &Entity<InputState>, e: &InputEvent, window, cx| match e {
                    InputEvent::Change => {
                        let query = input.read(cx).value().to_string();
                        this.console.update(cx, |c, cx| c.set_find(Some(query), cx));
                    }
                    InputEvent::PressEnter { shift, .. } => {
                        let forward = !*shift;
                        this.console.update(cx, |c, cx| c.find_step(forward, cx));
                        let _ = window;
                    }
                    _ => {}
                },
            ),
        ];
        if let Some(settings) = cx
            .try_global::<crate::AppState>()
            .map(|s| s.settings.clone())
        {
            subscriptions.push(cx.observe(&settings, |this, _, cx| {
                let meta = option_as_meta(cx);
                this.console.update(cx, |c, _| c.option_as_meta = meta);
            }));
        }
        let account = stores.accounts.read(cx).active().map(|a| a.id.clone());
        let mut pane = Self {
            stores,
            server_id,
            attach: Attach::Pending,
            console,
            files,
            mode: Mode::Console,
            ports: vec![],
            ports_read: PortsRead::Pending,
            ports_word: 0,
            ports_open: false,
            ports_height: Default::default(),
            shell_title: None,
            find_input,
            find_open: false,
            console_focused: false,
            keyboard_entry: false,
            generation: 0,
            account,
            again: false,
            daemon: None,
            unretired: vec![],
            _tasks: vec![],
            esc_key: crate::views::esc_key::EscKey::new(cx),
            _subscriptions: subscriptions,
        };
        pane.attach(cx);
        pane
    }

    pub fn server_id(&self) -> &str {
        &self.server_id
    }

    pub fn handle(&self) -> Option<&str> {
        match &self.attach {
            Attach::Ready(a) => Some(a.handle.as_str()),
            _ => None,
        }
    }

    pub fn attach_state(&self) -> &Attach {
        &self.attach
    }

    pub fn mode(&self) -> Mode {
        self.mode
    }

    /// Whether the window shows this page's files: it is kept behind the others.
    fn shows_files(&self, cx: &App) -> bool {
        let opens = match self.stores.navigation.read(cx).selected_item() {
            Some(AreaItem::Terminal(id)) => *id == self.server_id,
            Some(AreaItem::TerminalServers) => matches!(
                crate::views::sidebar::terminal_state(&self.stores, cx),
                TerminalRow::Opens(id) if id == self.server_id
            ),
            _ => false,
        };
        opens && self.mode == Mode::Files
    }

    pub fn ports(&self) -> &[TerminalPort] {
        &self.ports
    }

    /// Whether the ports are listed under the console.
    #[cfg(test)]
    pub fn ports_open(&self) -> bool {
        self.ports_open
    }

    /// How reading the ports went. Without the terminal they can't be read,
    /// and that there were none before says nothing of now.
    pub fn ports_read(&self) -> PortsRead {
        match &self.attach {
            _ if !self.ports.is_empty() => self.ports_read,
            Attach::Ready(_) => self.ports_read,
            Attach::Pending => PortsRead::Pending,
            Attach::Failed | Attach::Away => PortsRead::Failed,
        }
    }

    /// Try Again: for the terminal, where it is that which is missing. Another
    /// account's is refused until its own is back, which attaches by itself.
    pub fn read_ports_again(&mut self, cx: &mut Context<Self>) {
        match self.attach {
            Attach::Away => {}
            Attach::Failed => self.reconnect(cx),
            _ if self.files.read(cx).is_handle_gone() => self.attach(cx),
            _ => self.load_ports(cx),
        }
    }

    /// How tall the ports under the console are, as last drawn.
    pub fn ports_height(&self) -> f32 {
        self.ports_height.get()
    }

    /// What the ports open in; a preview until the daemon says.
    pub fn ports_open_in(&self) -> TerminalPortsOpen {
        match &self.attach {
            Attach::Ready(a) => a.ports_open_in,
            _ => TerminalPortsOpen::Preview,
        }
    }

    /// Whether the bar under the console says how to leave it: the console
    /// has focus, and the keyboard brought it there.
    pub fn shows_leave_hint(&self) -> bool {
        self.console_focused && self.keyboard_entry
    }

    pub fn shell_title(&self) -> Option<&str> {
        self.shell_title.as_deref()
    }

    /// The window has a daemon again. The one that has this page's handle
    /// still has it, with the shell and what runs there: only what may have
    /// been missed is read. Any other has none.
    fn connected(&mut self, cx: &mut Context<Self>) {
        let daemon = self.stores.connection.read(cx).process();
        let Attach::Ready(attached) = &self.attach else {
            return self.attach(cx);
        };
        if daemon.is_none() || daemon != self.daemon {
            return self.attach(cx);
        }
        let supported = attached.supported;
        self.detach_unretired(cx);
        self.files.update(cx, |f, cx| f.reconnected(cx));
        self.load_ports(cx);
        let console = self.console.read(cx);
        let gone = match console.status() {
            LinkStatus::Connected | LinkStatus::Connecting => false,
            // One that ended by itself, or was let go, stays so.
            LinkStatus::Disconnected => console.lost(),
            // The files are asked for with a handle that is gone, and attach.
            LinkStatus::Failed => !console.taken_back(),
        } && !console.choice_failed();
        self.console.update(cx, |c, _| c.daemon_is_back());
        if supported && gone {
            self.connect(cx);
        }
    }

    /// Attaches to the server (again), then connects, lists and watches.
    pub fn attach(&mut self, cx: &mut Context<Self>) {
        self.again = false;
        self.attach_now(cx);
    }

    /// Attaches again after the terminal's session ended, as during a switch
    /// that brought this account.
    fn attach_again(&mut self, cx: &mut Context<Self>) {
        self.again = true;
        self.attach_now(cx);
    }

    fn fail(&mut self, how: Attach, cx: &mut Context<Self>) {
        self.attach = how;
        self.files.update(cx, |f, cx| f.lost(cx));
        cx.notify();
    }

    fn attach_now(&mut self, cx: &mut Context<Self>) {
        self.detach_unretired(cx);
        // The handle it replaces can still reach the machine, Computer
        // included, in a daemon that outlived the reconnect: let it go.
        if let Some(old) = self.handle().map(str::to_string) {
            self.retire(old, cx);
        }
        self.generation += 1;
        let generation = self.generation;
        self.attach = Attach::Pending;
        self.daemon = self.stores.connection.read(cx).process();
        self._tasks.clear();
        cx.notify();
        if self.account.is_none() {
            let accounts = self.stores.accounts.read(cx);
            self.account = accounts.active().map(|a| a.id.clone());
        }
        let Some(account) = self.account.clone() else {
            return;
        };
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<methods::TerminalAttach>(&TerminalAttach {
            server_id: self.server_id.clone(),
            scope_id: String::new(),
            model_id: None,
            account_id: Some(account),
        });
        // It goes on without the page: a handle that comes too late is let go.
        cx.spawn(async move |this, cx| {
            let result = call.await;
            let handle = result.as_ref().ok().map(|a| a.handle.clone());
            let taken = this.update(cx, |p, cx| {
                if p.generation != generation {
                    if let Ok(late) = result {
                        p.retire(late.handle, cx);
                    }
                    return;
                }
                match result {
                    Ok(attached) => p.ready(attached, cx),
                    Err(e) => {
                        log::warn!("terminal.attach: {e}");
                        match e.code.as_str() == SESSION_ENDED {
                            true if !p.again => p.attach_again(cx),
                            true => p.fail(Attach::Away, cx),
                            false => p.fail(Attach::Failed, cx),
                        }
                    }
                }
            });
            if let (Err(_), Some(handle)) = (taken, handle) {
                let detach = rpc.call::<methods::TerminalDetach>(&TerminalHandleRef { handle });
                if let Err(e) = detach.await {
                    log::warn!("terminal.detach: {e}");
                }
            }
        })
        .detach();
    }

    fn ready(&mut self, attached: TerminalAttached, cx: &mut Context<Self>) {
        self.attach = Attach::Ready(attached.clone());
        let handle = attached.handle.clone();
        self.files
            .update(cx, |f, cx| f.open(handle, attached.cwd.clone(), cx));
        if attached.supported {
            self.connect(cx);
        }
        self.load_ports(cx);
        cx.notify();
    }

    /// Connect (or Reconnect): a new shell session.
    pub fn connect(&mut self, cx: &mut Context<Self>) {
        // A terminal attached anew meanwhile: the choice still stands.
        let chosen = self.console.read(cx).choosing();
        self.connect_to(chosen, cx);
    }

    fn connect_to(&mut self, chosen: Option<String>, cx: &mut Context<Self>) {
        let Attach::Ready(attached) = &self.attach else {
            self.attach(cx);
            return;
        };
        let handle = attached.handle.clone();
        let Some(http) = self.stores.connection.read(cx).http().cloned() else {
            return;
        };
        self.console
            .update(cx, |c, cx| c.connect(&http, &handle, chosen, cx));
    }

    /// Connect, as somebody asks for it. A handle whose session is over opens
    /// no shell and doesn't say why: the files are asked for with it, and
    /// attach again then.
    fn reconnect(&mut self, cx: &mut Context<Self>) {
        self.connect(cx);
        if self.handle().is_some() {
            self.files.update(cx, |f, cx| f.refresh(cx));
        }
    }

    pub fn disconnect(&mut self, cx: &mut Context<Self>) {
        let label = cx.l10n().terminal_disconnected_status();
        self.console.update(cx, |c, cx| c.disconnect(&label, cx));
        // The shell goes on where the server keeps it, and that is said: of
        // this one, and while nothing else is on the screen.
        let console = self.console.read(cx);
        let (left, at) = (console.kept_shell().map(str::to_string), console.connects());
        let (Some(handle), Some(left)) = (self.shells_handle(), left) else {
            return;
        };
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<methods::TerminalShells>(&TerminalHandleRef { handle });
        self._tasks.push(cx.spawn(async move |this, cx| {
            let runs = |listed: TerminalShells| listed.shells.iter().any(|s| s.id == left);
            if call.await.is_ok_and(runs) {
                this.update(cx, |p, cx| {
                    let text = cx.l10n().terminal_shell_still_runs();
                    p.console.update(cx, |c, cx| {
                        if c.connects() == at {
                            c.say(&text, cx);
                        }
                    });
                })
                .ok();
            }
        }));
    }

    /// The handle, where the server can tell which of its shells are ours.
    fn shells_handle(&self) -> Option<String> {
        match &self.attach {
            Attach::Ready(a) if a.lists_shells => Some(a.handle.clone()),
            _ => None,
        }
    }

    /// Shells…: those that run on the server, shown here or not.
    pub fn show_shells(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.list_shells(false, window, cx);
    }

    /// With `failed`, the one chosen there could not be shown.
    fn list_shells(&mut self, failed: bool, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(handle) = self.shells_handle() {
            let (stores, this) = (self.stores.clone(), cx.entity().downgrade());
            super::shells::open(stores, this, handle, failed, window, cx);
        }
    }

    /// Shows `shell`, chosen in the list of `handle`, while that is the page's.
    pub fn join_shell(
        &mut self,
        handle: &str,
        shell: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.handle() == Some(handle) {
            self.set_mode(Mode::Console, window, cx);
            self.connect_to(Some(shell), cx);
        }
    }

    pub fn load_ports(&mut self, cx: &mut Context<Self>) {
        let Some(handle) = self.handle().map(str::to_string) else {
            return;
        };
        if self.ports.is_empty() {
            self.ports_read = PortsRead::Pending;
            cx.notify();
        }
        self.ports_word += 1;
        let word = self.ports_word;
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<methods::TerminalPorts>(&TerminalHandleRef { handle });
        self._tasks.push(cx.spawn(async move |this, cx| {
            let result = call.await;
            this.update(cx, |p, cx| {
                if p.ports_word != word {
                    return;
                }
                match result {
                    Ok(ports) => {
                        p.ports = ports.ports;
                        p.ports_read = PortsRead::Done;
                    }
                    Err(e) => {
                        log::warn!("terminal.ports: {e}");
                        if handle_is_missing(&e) || e.code.as_str() == SESSION_ENDED {
                            p.files.update(cx, |f, _| f.handle_went());
                        }
                        if p.ports.is_empty() {
                            p.ports_read = PortsRead::Failed;
                        }
                    }
                }
                cx.notify();
            })
            .ok();
        }));
    }

    pub fn set_mode(&mut self, mode: Mode, window: &mut Window, cx: &mut Context<Self>) {
        if self.mode == mode {
            return;
        }
        self.mode = mode;
        match mode {
            Mode::Console => {
                let focus = self.console.read(cx).focus_handle(cx);
                window.focus(&focus, cx);
            }
            Mode::Files => {
                self.find_open = false;
                self.console.update(cx, |c, cx| c.set_find(None, cx));
                self.files.update(cx, |f, cx| f.focus(window, cx));
            }
        }
        cx.notify();
    }

    pub fn toggle_ports(&mut self, cx: &mut Context<Self>) {
        self.ports_open = !self.ports_open;
        if self.ports_open {
            self.load_ports(cx);
        }
        cx.notify();
    }

    /// Opens a port in a preview window.
    pub fn open_port(&mut self, port: u16, cx: &mut Context<Self>) {
        let Some(handle) = self.handle().map(str::to_string) else {
            return;
        };
        match self.ports_open_in() {
            TerminalPortsOpen::Computer => {
                super::computer::open_port(self.stores.clone(), handle, port, cx)
            }
            TerminalPortsOpen::Listed => {}
            _ => super::preview::open(self.stores.clone(), handle, port, cx),
        }
    }

    // ── Find ────────────────────────────────────────────────────────────

    pub fn find_open(&self) -> bool {
        self.find_open
    }

    pub fn open_find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.mode != Mode::Console {
            return;
        }
        self.find_open = true;
        self.find_input.update(cx, |s, cx| {
            s.focus(window, cx);
            s.select_all(window, cx);
        });
        let query = self.find_input.read(cx).value().to_string();
        self.console.update(cx, |c, cx| c.set_find(Some(query), cx));
        cx.notify();
    }

    pub fn close_find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.find_open {
            return;
        }
        self.find_open = false;
        self.console.update(cx, |c, cx| c.set_find(None, cx));
        let focus = self.console.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
        cx.notify();
    }

    pub fn find_step(&mut self, forward: bool, window: &mut Window, cx: &mut Context<Self>) {
        if !self.find_open {
            self.open_find(window, cx);
        }
        self.console.update(cx, |c, cx| c.find_step(forward, cx));
    }

    /// Types `text` into the find field, as typing would (E2E).
    pub fn type_find(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        if !self.find_open {
            self.open_find(window, cx);
        }
        let value = text.to_string();
        self.find_input
            .update(cx, |s, cx| s.set_value(value, window, cx));
        self.console
            .update(cx, |c, cx| c.set_find(Some(text.to_string()), cx));
    }

    /// Carries out a folded toolbar control's command.
    pub fn run_toolbar(
        &mut self,
        command: &ToolbarCommand,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match command {
            ToolbarCommand::Console => self.set_mode(Mode::Console, window, cx),
            ToolbarCommand::Files => self.set_mode(Mode::Files, window, cx),
            ToolbarCommand::Connect => self.reconnect(cx),
            ToolbarCommand::Disconnect => self.disconnect(cx),
            ToolbarCommand::Shells => self.show_shells(window, cx),
        }
    }

    /// The link's state as the toolbar's badge says it, and whether it is
    /// up (Disconnect) or not (Connect, offered when supported).
    fn link_state(&self, cx: &App) -> (String, gpui_kit::Hsla, bool, String, bool) {
        let t = cx.conduit();
        let l = cx.l10n();
        let status = self.console.read(cx).status().clone();
        let supported = matches!(&self.attach, Attach::Ready(a) if a.supported);
        let (label, tone) = match (&self.attach, &status) {
            (Attach::Failed | Attach::Away, _) | (_, LinkStatus::Failed) => {
                (l.desktop_terminal_connection_failed(), t.roles.danger)
            }
            (Attach::Pending, _) | (_, LinkStatus::Connecting) => {
                (l.desktop_terminal_connecting(), t.roles.text_subtle)
            }
            (_, LinkStatus::Connected) => (l.terminal_connected_status(), t.roles.success),
            (_, LinkStatus::Disconnected) => {
                (l.terminal_disconnected_status(), t.roles.text_subtle)
            }
        };
        let connected = matches!(status, LinkStatus::Connected | LinkStatus::Connecting);
        let link = if connected {
            l.terminal_disconnect_action()
        } else if matches!(status, LinkStatus::Disconnected) && self.console.read(cx).painted() > 0
        {
            l.desktop_terminal_reconnect()
        } else {
            l.terminal_connect_action()
        };
        let enabled = connected || supported || self.attach.failed();
        (label, tone, connected, link, enabled)
    }

    /// The toolbar's width as [`Self::toolbar`] draws it, from its known
    /// sizes (the badge's and segments' labels measured): for deciding when
    /// a narrow header folds it.
    pub fn toolbar_width(this: &Entity<Self>, window: &Window, cx: &App) -> f32 {
        let p = this.read(cx);
        let l = cx.l10n();
        let m = cx.conduit().metrics;
        let (badge, ..) = p.link_state(cx);
        let w = |text: &str, size: f32| {
            crate::views::panes::text_width(text, size, FontWeight::MEDIUM, window)
        };
        let badge = 8. + 6. + 6. + w(&badge, m.small) + 8.;
        let segment = |label: &str| 12. + 14. + 5. + w(label, m.control - 0.5) + 12.;
        let switch = 2. + segment(&l.terminal()) + 2. + segment(&l.files()) + 2.;
        let shells = p.shells_handle().map_or(0., |_| 30. + 8.);
        badge + 8. + 30. + 8. + shells + switch
    }

    /// The toolbar's controls as menu entries, for the header's More once a
    /// narrow header folds them: the link's state (as a caption), Connect
    /// or Disconnect, then Terminal and Files with the one shown checked.
    pub fn toolbar_menu(
        this: &Entity<Self>,
        cx: &App,
    ) -> gpui_kit::component::native_menu::NativeMenu {
        let p = this.read(cx);
        let l = cx.l10n();
        let (badge, _, connected, link, enabled) = p.link_state(cx);
        let menu = gpui_kit::component::native_menu::NativeMenu::new()
            .menu_with_disabled(badge, true, Box::new(ToolbarCommand::Connect))
            .menu_with_disabled(
                link,
                !enabled,
                Box::new(if connected {
                    ToolbarCommand::Disconnect
                } else {
                    ToolbarCommand::Connect
                }),
            );
        let menu = match p.shells_handle() {
            Some(_) => menu.menu(
                format!("{}\u{2026}", l.terminal_shells()),
                Box::new(ToolbarCommand::Shells),
            ),
            None => menu,
        };
        menu.separator()
            .menu_with_check(
                l.terminal(),
                p.mode == Mode::Console,
                Box::new(ToolbarCommand::Console),
            )
            .menu_with_check(
                l.files(),
                p.mode == Mode::Files,
                Box::new(ToolbarCommand::Files),
            )
    }

    // ── Drawing ─────────────────────────────────────────────────────────

    /// The toolbar's trailing controls: Console/Files, the link's badge
    /// with Connect or Disconnect, and the ports.
    pub fn toolbar(this: &Entity<Self>, window: &Window, cx: &App) -> AnyElement {
        let p = this.read(cx);
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let status = p.console.read(cx).status().clone();
        let supported = matches!(&p.attach, Attach::Ready(a) if a.supported);
        let weak = this.downgrade();
        let pick = Rc::new(move |i: usize, window: &mut Window, cx: &mut App| {
            let mode = if i == 0 { Mode::Console } else { Mode::Files };
            weak.update(cx, |p, cx| p.set_mode(mode, window, cx)).ok();
        });
        let switch = Segmented::new(
            "terminal-mode",
            l.desktop_terminal_view(),
            vec![
                Segment::new(l.terminal()).icon(IconName::SquareTerminal),
                Segment::new(l.files()).icon(IconName::Folder),
            ],
            usize::from(p.mode == Mode::Files),
        )
        .on_select(pick);
        let (label, tone) = match (&p.attach, &status) {
            (Attach::Failed | Attach::Away, _) | (_, LinkStatus::Failed) => {
                (l.desktop_terminal_connection_failed(), t.roles.danger)
            }
            (Attach::Pending, _) | (_, LinkStatus::Connecting) => {
                (l.desktop_terminal_connecting(), t.roles.text_subtle)
            }
            (_, LinkStatus::Connected) => (l.terminal_connected_status(), t.roles.success),
            (_, LinkStatus::Disconnected) => {
                (l.terminal_disconnected_status(), t.roles.text_subtle)
            }
        };
        let badge = div()
            .id("terminal-status")
            .role(Role::Status)
            .aria_label(SharedString::from(label.clone()))
            .flex()
            .items_center()
            .gap(px(6.))
            .px(px(8.))
            .h(px(22.))
            .rounded_full()
            .bg(with_alpha(tone, if t.dark { 0.18 } else { 0.12 }))
            .text_size(px(t.metrics.small))
            .font_weight(FontWeight::MEDIUM)
            .text_color(tone)
            .child(div().size(px(6.)).rounded_full().bg(tone))
            .child(SharedString::from(label));
        let connected = matches!(status, LinkStatus::Connected | LinkStatus::Connecting);
        let weak = this.downgrade();
        let link_button = if connected {
            IconButton::new(
                "terminal-disconnect",
                IconName::Unplug,
                l.terminal_disconnect_action(),
            )
            .size(30., 15.)
            .round()
            .on_click(Rc::new(move |_: &ClickEvent, _, cx: &mut App| {
                weak.update(cx, |p, cx| p.disconnect(cx)).ok();
            }))
        } else {
            let label =
                if matches!(status, LinkStatus::Disconnected) && p.console.read(cx).painted() > 0 {
                    l.desktop_terminal_reconnect()
                } else {
                    l.terminal_connect_action()
                };
            IconButton::new("terminal-connect", IconName::Plug, label)
                .size(30., 15.)
                .round()
                .disabled(!supported && !p.attach.failed())
                .on_click(Rc::new(move |_: &ClickEvent, _, cx: &mut App| {
                    weak.update(cx, |p, cx| p.reconnect(cx)).ok();
                }))
        };
        let _ = window;
        let shells = this.downgrade();
        div()
            .flex()
            .items_center()
            .gap(px(8.))
            .child(badge)
            .child(link_button)
            .children(p.shells_handle().map(|_| {
                IconButton::new(
                    "terminal-shells",
                    IconName::Layers,
                    format!("{}\u{2026}", l.terminal_shells()),
                )
                .size(30., 15.)
                .round()
                .on_click(Rc::new(move |_: &ClickEvent, window, cx: &mut App| {
                    shells.update(cx, |p, cx| p.show_shells(window, cx)).ok();
                }))
            }))
            .child(switch)
            .into_any_element()
    }

    fn find_bar(&self, window: &Window, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let mac = cfg!(target_os = "macos");
        let next_keys = crate::keymap::describe(&crate::keymap::KeyStroke::new("g").primary(), mac);
        let previous_keys =
            crate::keymap::describe(&crate::keymap::KeyStroke::new("g").primary().shift(), mac);
        let status = self
            .console
            .read(cx)
            .find()
            .map(|f| (f.current, f.matches.len()));
        let count = status.map_or(0, |(_, n)| n);
        let label = match status {
            None => String::new(),
            Some((_, 0)) => l.desktop_find_no_matches(),
            Some((Some(i), n)) => l.desktop_position_of(&(i + 1).to_string(), &n.to_string()),
            Some((None, n)) => l.desktop_position_of("0", &n.to_string()),
        };
        let this = cx.entity().downgrade();
        let step = move |forward: bool| {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                this.update(cx, |p, cx| p.find_step(forward, window, cx))
                    .ok();
            })
        };
        let done = {
            let this = cx.entity().downgrade();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                this.update(cx, |p, cx| p.close_find(window, cx)).ok();
            })
        };
        let focused = self.find_input.focus_handle(cx).is_focused(window);
        div()
            .id("terminal-find-bar")
            .role(Role::Search)
            .aria_label(SharedString::from(l.desktop_terminal_find()))
            .key_context("ConduitFindBar")
            .capture_action(cx.listener(
                |this, _: &gpui_kit::component::input::Escape, window, cx| {
                    this.close_find(window, cx);
                    cx.stop_propagation();
                },
            ))
            // Bound to Esc app-wide, it would take the key before the field.
            // As that key only: the menu's stops the reply.
            .capture_action(
                cx.listener(|this, _: &crate::actions::StopGenerating, window, cx| {
                    if this.esc_key.pressed() {
                        this.close_find(window, cx);
                        cx.stop_propagation();
                    }
                }),
            )
            .flex_none()
            .w_full()
            .h(px(40.))
            .px(px(14.))
            .flex()
            .items_center()
            .justify_end()
            .gap(px(8.))
            .border_b_1()
            .border_color(r.divider)
            .child(
                div()
                    .id("terminal-find-count")
                    .role(Role::Status)
                    .aria_label(SharedString::from(label.clone()))
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(label)),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .child(
                        IconButton::new(
                            "terminal-find-previous",
                            IconName::ChevronUp,
                            l.desktop_find_previous(),
                        )
                        .size(26., 14.)
                        .shortcut(Some(previous_keys.into()))
                        .disabled(count == 0)
                        .on_click(step(false)),
                    )
                    .child(
                        IconButton::new(
                            "terminal-find-next",
                            IconName::ChevronDown,
                            l.desktop_find_next(),
                        )
                        .size(26., 14.)
                        .shortcut(Some(next_keys.into()))
                        .disabled(count == 0)
                        .on_click(step(true)),
                    ),
            )
            .child(
                div()
                    .w(px(240.))
                    .child(conduit_components::views::sidebar::search_pill(
                        Some(
                            bare_input(&self.find_input, l.desktop_terminal_find(), m.control)
                                .accessibility_id("terminal-find-query")
                                .into_any_element(),
                        ),
                        focused,
                        &t,
                        cx.strings(),
                        None,
                    )),
            )
            .child(Button::new("terminal-find-done", l.done()).on_click(done))
            .into_any_element()
    }

    /// The listening ports under the console: a disclosure with the count,
    /// then one row per port, as mobile's. While the keyboard has brought
    /// focus into the console, the bar also says how to leave it.
    fn ports_section(&self, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let open = self.ports_open;
        let count = self.ports.len();
        let header_label = if count > 0 {
            format!("{} ({count})", l.terminal_ports_toggle())
        } else {
            l.terminal_ports_toggle()
        };
        let header = div()
            .id("terminal-ports-toggle")
            .role(Role::Button)
            .aria_label(SharedString::from(header_label.clone()))
            .aria_expanded(open)
            .flex()
            .items_center()
            .gap(px(6.))
            .h(px(28.))
            .px(px(10.))
            .cursor_pointer()
            .text_size(px(m.small))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(r.text_subtle)
            .hover(|s| s.text_color(r.text))
            .keyboard_shadow(cx)
            .on_click(cx.listener(|p, _, _, cx| p.toggle_ports(cx)))
            .child(icon(
                if open {
                    IconName::ChevronDown
                } else {
                    IconName::ChevronRight
                },
                12.,
                r.text_subtle,
            ))
            .child(SharedString::from(header_label));
        // Tab is the shell's in the console: the way out, beside the
        // disclosure (not in it: a click there toggles the ports).
        let hint = self.shows_leave_hint().then(|| {
            let (next, _) = console::leave_keys();
            div()
                .id("terminal-leave-hint")
                .flex_1()
                .min_w_0()
                .pr(px(10.))
                .flex()
                .justify_end()
                .text_size(px(m.small))
                .text_color(r.text_subtle)
                .child(
                    div()
                        .truncate()
                        .child(SharedString::from(l.desktop_terminal_leave_hint(&next))),
                )
        });
        let header = div().flex().items_center().child(header).children(hint);
        let mut section = div()
            .id("terminal-ports")
            .debug_selector(|| "terminal-ports".into())
            .role(Role::Group)
            .aria_label(SharedString::from(l.terminal_ports_section_label()))
            .flex_none()
            .flex()
            .flex_col()
            .border_t_1()
            .border_color(r.divider)
            .bg(t.roles.window)
            .relative()
            .child(self.ports_probe())
            .child(header);
        if open {
            let mut list = div().flex().flex_col().max_h(px(180.)).pb(px(6.));
            let read = self.ports_read();
            if read == PortsRead::Failed && self.attach == Attach::Away {
                list = list.child(
                    div()
                        .px(px(28.))
                        .py(px(6.))
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l.terminal_failed_to_load_ports())),
                );
            } else if read == PortsRead::Failed {
                let again = cx.listener(|p, _, _, cx| p.read_ports_again(cx));
                list = list.child(div().px(px(28.)).py(px(6.)).child(not_loaded::line(
                    "terminal-ports-retry",
                    l.terminal_failed_to_load_ports(),
                    Rc::new(again),
                    cx,
                )));
            } else if read == PortsRead::Pending {
                list = list.child(
                    div()
                        .px(px(28.))
                        .py(px(6.))
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l.desktop_terminal_loading_ports())),
                );
            } else if self.ports.is_empty() {
                list = list.child(
                    div()
                        .px(px(28.))
                        .py(px(6.))
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l.terminal_no_ports())),
                );
            }
            let opens = self.ports_open_in() != TerminalPortsOpen::Listed;
            for port in &self.ports {
                let number = port.port;
                let detail = [
                    port.process.clone().filter(|p| !p.trim().is_empty()),
                    port.pid.map(|pid| format!("PID {pid}")),
                ]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>()
                .join(" • ");
                let address = format!("localhost:{number}");
                let row = div()
                    .id(SharedString::from(format!("terminal-port-{number}")))
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .mx(px(6.))
                    .px(px(22.))
                    .h(px(30.))
                    .rounded(px(6.))
                    .child(icon(IconName::Globe, 14., r.text_subtle))
                    .child(
                        div()
                            .text_size(px(m.control))
                            .font_family(conduit_components::theme::mono_font())
                            .text_color(r.text)
                            .child(SharedString::from(address.clone())),
                    )
                    .when(!detail.is_empty(), |d| {
                        d.child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .truncate()
                                .text_size(px(m.small))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(detail)),
                        )
                    });
                // A number outside a port's range is listed, never opened.
                let openable = u16::try_from(number).ok().filter(|p| opens && *p > 0);
                list = list.child(match openable {
                    Some(number) => row
                        .role(Role::Button)
                        .aria_label(SharedString::from(l.desktop_terminal_open_port(&address)))
                        .cursor_pointer()
                        .hover(|s| s.bg(r.hover))
                        .active(|s| s.bg(r.selected))
                        .keyboard_shadow(cx)
                        .on_click(cx.listener(move |p, _, _, cx| p.open_port(number, cx)))
                        .child(icon(IconName::ArrowUpRight, 13., r.text_subtle)),
                    None => row,
                });
            }
            if !opens && !self.ports.is_empty() {
                list = list.child(
                    div()
                        .id("terminal-ports-no-browser")
                        .px(px(28.))
                        .py(px(6.))
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l.desktop_terminal_ports_no_browser())),
                );
            }
            section = section.child(list);
        }
        section.into_any_element()
    }

    /// Measures the ports' section, for what floats over the console.
    fn ports_probe(&self) -> impl IntoElement {
        let height = self.ports_height.clone();
        gpui_kit::canvas(
            move |bounds, window, _| {
                let now = f32::from(bounds.size.height);
                if (height.replace(now) - now).abs() > 0.5 {
                    // Measured in prepaint: the next frame draws with it.
                    window.request_animation_frame();
                }
            },
            |_, _, _, _| {},
        )
        .absolute()
        .inset_0()
    }

    /// The console's place while it has nothing to show: why.
    fn overlay(&self, cx: &App) -> Option<String> {
        let l = cx.l10n();
        match &self.attach {
            Attach::Failed | Attach::Away => Some(l.terminal_failed_to_connect()),
            Attach::Ready(a) if !a.supported => Some(l.terminal_feature_disabled()),
            _ => None,
        }
    }
}

impl Drop for TerminalPane {
    fn drop(&mut self) {
        // The handle (its watch and previews) goes with the pane; nothing
        // here can wait for the answer.
        let _ = &self.attach;
    }
}

impl TerminalPane {
    /// Lets the server's handle go (the pane is closing for good).
    pub fn release(&mut self, cx: &mut Context<Self>) {
        let label = cx.l10n().terminal_disconnected_status();
        self.console.update(cx, |c, cx| c.disconnect(&label, cx));
        self.generation += 1;
        self.detach_unretired(cx);
        if let Some(handle) = self.handle().map(str::to_string) {
            self.retire(handle, cx);
        }
    }

    /// Closes `handle`'s Computer window and lets the daemon's handle go.
    fn retire(&self, handle: String, cx: &mut Context<Self>) {
        super::computer::close_terminal(&handle, cx);
        self.detach(handle, cx);
    }

    /// Lets the daemon's `handle` go; kept to ask again if that fails.
    fn detach(&self, handle: String, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        let call = rpc.call::<methods::TerminalDetach>(&TerminalHandleRef {
            handle: handle.clone(),
        });
        cx.spawn(async move |this, cx| {
            if let Err(e) = call.await {
                log::warn!("terminal.detach: {e}");
                let _ = this.update(cx, |p, _| {
                    if !p.unretired.contains(&handle) {
                        p.unretired.push(handle);
                    }
                });
            }
        })
        .detach();
    }

    fn detach_unretired(&mut self, cx: &mut Context<Self>) {
        for handle in std::mem::take(&mut self.unretired) {
            self.detach(handle, cx);
        }
    }
}

impl Render for TerminalPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        // Focus that came into the console from the keyboard (not a click)
        // shows the way out until it leaves.
        // Find's placeholder in the language shown now.
        let hint = cx.l10n().desktop_terminal_find();
        crate::views::forms::follow_placeholder(&self.find_input, hint, window, cx);
        let focused = self.console.read(cx).is_focused(window);
        if focused && !self.console_focused {
            self.keyboard_entry = window.last_input_was_keyboard();
        } else if !focused {
            self.keyboard_entry = false;
        }
        self.console_focused = focused;
        let body = match self.mode {
            Mode::Console => {
                let overlay = self.overlay(cx);
                let mut column = div()
                    .id("terminal-console-pane")
                    .flex_1()
                    .min_h_0()
                    .flex()
                    .flex_col()
                    .on_action(
                        cx.listener(|p, _: &crate::actions::FindInChat, window, cx| {
                            p.open_find(window, cx)
                        }),
                    )
                    .on_action(cx.listener(|p, _: &crate::actions::FindNext, window, cx| {
                        p.find_step(true, window, cx)
                    }))
                    .on_action(
                        cx.listener(|p, _: &crate::actions::FindPrevious, window, cx| {
                            p.find_step(false, window, cx)
                        }),
                    );
                if self.find_open {
                    column = column.child(self.find_bar(window, cx));
                }
                let console = console::view(&self.console, &t, window, cx);
                column = column.child(
                    div()
                        .relative()
                        .flex_1()
                        .min_h_0()
                        .child(console)
                        .when_some(overlay, |d, text| {
                            d.child(
                                div()
                                    .absolute()
                                    .inset_0()
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .bg(with_alpha(r.content, 0.92))
                                    .child(
                                        div()
                                            .id("terminal-overlay")
                                            .role(Role::Status)
                                            .aria_label(SharedString::from(text.clone()))
                                            .max_w(px(420.))
                                            .text_center()
                                            .text_size(px(t.metrics.control))
                                            .text_color(r.text_subtle)
                                            .child(SharedString::from(text)),
                                    ),
                            )
                        }),
                );
                column.child(self.ports_section(cx)).into_any_element()
            }
            Mode::Files => div()
                .flex_1()
                .min_h_0()
                .child(self.files.clone())
                .into_any_element(),
        };
        div()
            .id("terminal-pane")
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .bg(r.content)
            .child(body)
    }
}

#[cfg(test)]
mod tests;
