//! The account menu (the sidebar's monogram): Set Status…, the accounts
//! on this device, Sync Now, Settings…, Admin Panel…, Keyboard Shortcuts
//! and Sign Out…; with Hermes alone, the saved connections and Hermes Settings… first. Each
//! item is the action the app menu or Settings already offers, under the
//! same rule: the menu only gathers them in one place. It never shows or
//! changes the status itself; Set Status… opens Settings › Profile.
//!
//! A pick that belongs to an account names the account the menu was drawn
//! for, and does nothing once another account is in charge.

use conduit_components::chrome::ChromeStyle;
use conduit_components::views::model::Account;
use conduit_protocol::methods;
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::{Action, App, AsyncApp, Global, Pixels, Point, SharedString, Window};

use crate::actions::{OpenAdminPanel, OpenSettings, ShowShortcuts};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::session::Backend;

/// What the window runs on, as far as the menu goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MenuSetup {
    OpenWebUi,
    LibreChat,
    Direct,
    /// Hermes alone: the footer's row is the connection switcher, so the
    /// saved connections and Hermes Settings… lead this menu.
    Hermes,
    /// No account (demo mode, or nothing set up yet).
    Other,
}

/// What the menu is drawn from.
#[derive(Clone, Debug, PartialEq)]
pub struct MenuFacts {
    pub setup: MenuSetup,
    /// The server lets the account in charge set a status (as far as is
    /// known: unknown is no).
    pub status_editable: bool,
    /// The accounts on this device as Settings › Accounts lists them.
    pub accounts: Vec<Account>,
    /// The account an account change in flight is about; Settings greys
    /// that row's button.
    pub busy_account: Option<String>,
    /// An account change is in flight (Settings greys Add Account…).
    pub busy: bool,
    /// The app menu offers Admin Panel… ([`crate::menus::admin_panel_offered`]).
    pub admin_panel: bool,
    /// The account Sign Out… signs out of: the one in charge.
    pub sign_out: Option<String>,
    /// Hermes alone: the saved connections, in Settings' order (none while
    /// they are not read yet).
    pub hermes_connections: Vec<HermesChoice>,
}

/// A saved Hermes connection as the menu lists it.
#[derive(Clone, Debug, PartialEq)]
pub struct HermesChoice {
    pub id: String,
    pub name: String,
    /// The one in use.
    pub active: bool,
}

/// A pick that acts on an account.
#[derive(Clone, Debug, PartialEq)]
pub enum Pick {
    /// Settings › Profile, where the status is shown, set and cleared.
    EditStatus,
    /// The account already in charge: its row only carries the check.
    Current,
    Switch(String),
    /// An account whose session is gone: switch, then sign in.
    SignIn(String),
    AddAccount,
    SignOut(String),
}

/// What an item runs.
#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    Pick(Pick),
    /// Sync Now: every list read again (the footer's sync button, before
    /// the account row became the monogram's menu).
    SyncNow,
    /// The app menu's own actions, dispatched as they are.
    Settings,
    AdminPanel,
    KeyboardShortcuts,
    /// Hermes alone: another saved connection into use (the one in use
    /// only carries the check, as the list's switcher has it).
    HermesSwitch(String),
    HermesSettings,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Label {
    /// An account's name, with what tells it apart from a namesake.
    Text(String),
    SetStatus,
    AddAccount,
    SyncNow,
    Settings,
    AdminPanel,
    KeyboardShortcuts,
    SignOut,
    HermesSettings,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Entry {
    Separator,
    Item {
        label: Label,
        command: Command,
        checked: bool,
        disabled: bool,
    },
}

fn item(label: Label, command: Command) -> Entry {
    Entry::Item {
        label,
        command,
        checked: false,
        disabled: false,
    }
}

/// The menu for `facts`, in order, with separators between its groups.
pub fn entries(facts: &MenuFacts) -> Vec<Entry> {
    let mut groups: Vec<Vec<Entry>> = vec![];
    let accounts = matches!(facts.setup, MenuSetup::OpenWebUi | MenuSetup::LibreChat);
    if facts.setup == MenuSetup::OpenWebUi && facts.status_editable {
        groups.push(vec![item(
            Label::SetStatus,
            Command::Pick(Pick::EditStatus),
        )]);
    }
    if facts.setup == MenuSetup::Hermes {
        let mut group: Vec<Entry> = facts
            .hermes_connections
            .iter()
            .map(|c| Entry::Item {
                label: Label::Text(c.name.clone()),
                command: Command::HermesSwitch(c.id.clone()),
                checked: c.active,
                disabled: false,
            })
            .collect();
        group.push(item(Label::HermesSettings, Command::HermesSettings));
        groups.push(group);
    }
    if accounts {
        let names = account_names(&facts.accounts);
        let mut group: Vec<Entry> = facts
            .accounts
            .iter()
            .zip(names)
            .map(|(a, name)| {
                let id = a.id.to_string();
                let busy = facts.busy_account.as_deref() == Some(id.as_str());
                let pick = if a.active {
                    Pick::Current
                } else if a.needs_sign_in {
                    Pick::SignIn(id)
                } else {
                    Pick::Switch(id)
                };
                Entry::Item {
                    label: Label::Text(name),
                    command: Command::Pick(pick),
                    checked: a.active,
                    disabled: busy && !a.active,
                }
            })
            .collect();
        group.push(Entry::Item {
            label: Label::AddAccount,
            command: Command::Pick(Pick::AddAccount),
            checked: false,
            disabled: facts.busy,
        });
        groups.push(group);
    }
    let mut app = vec![
        item(Label::SyncNow, Command::SyncNow),
        item(Label::Settings, Command::Settings),
    ];
    if facts.setup == MenuSetup::OpenWebUi && facts.admin_panel {
        app.push(item(Label::AdminPanel, Command::AdminPanel));
    }
    app.push(item(Label::KeyboardShortcuts, Command::KeyboardShortcuts));
    groups.push(app);
    if accounts && let Some(id) = &facts.sign_out {
        groups.push(vec![item(
            Label::SignOut,
            Command::Pick(Pick::SignOut(id.clone())),
        )]);
    }
    let mut out = vec![];
    for group in groups {
        if !out.is_empty() {
            out.push(Entry::Separator);
        }
        out.extend(group);
    }
    out
}

/// Each account's name as the menu reads it. A name another account on
/// this device shares gets the detail Settings › Accounts shows under it:
/// the email, else the host, and both when that still matches.
pub fn account_names(accounts: &[Account]) -> Vec<String> {
    let detail = |a: &Account| {
        if a.email.is_empty() {
            a.server.to_string()
        } else {
            a.email.to_string()
        }
    };
    accounts
        .iter()
        .map(|a| {
            let namesakes: Vec<&Account> = accounts.iter().filter(|b| b.name == a.name).collect();
            if namesakes.len() < 2 {
                return a.name.to_string();
            }
            let mine = detail(a);
            let shared = namesakes.iter().filter(|b| detail(b) == mine).count() > 1;
            if shared && !a.email.is_empty() {
                format!("{} ({}, {})", a.name, a.email, a.server)
            } else {
                format!("{} ({mine})", a.name)
            }
        })
        .collect()
}

/// A pick from the menu drawn while `drawn_for` was in charge (the
/// accounts store's scope).
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit, no_json)]
pub struct AccountMenuPick {
    pub drawn_for: Option<String>,
    pub pick: Pick,
}

/// The action an item dispatches.
pub fn action_for(command: &Command, drawn_for: &Option<String>) -> Box<dyn Action> {
    match command {
        Command::Pick(pick) => Box::new(AccountMenuPick {
            drawn_for: drawn_for.clone(),
            pick: pick.clone(),
        }),
        Command::SyncNow => Box::new(crate::actions::SyncNow),
        Command::Settings => Box::new(OpenSettings),
        Command::AdminPanel => Box::new(OpenAdminPanel),
        Command::KeyboardShortcuts => Box::new(ShowShortcuts),
        Command::HermesSwitch(id) => Box::new(crate::actions::HermesSwitchConnection {
            connection_id: id.clone(),
        }),
        Command::HermesSettings => Box::new(crate::actions::OpenHermesSettings),
    }
}

fn label_text(label: &Label, l: &L10n) -> SharedString {
    match label {
        Label::Text(text) => text.clone().into(),
        Label::SetStatus => l.desktop_set_status_ellipsis().into(),
        Label::AddAccount => l.desktop_add_account_ellipsis().into(),
        Label::SyncNow => l.desktop_sync_now().into(),
        // GNOME's own word, as its header bar menu has it.
        Label::Settings => if ChromeStyle::native() == Some(ChromeStyle::Gnome) {
            l.desktop_menu_preferences()
        } else {
            l.desktop_menu_settings()
        }
        .into(),
        Label::AdminPanel => l.desktop_admin_panel_menu().into(),
        Label::KeyboardShortcuts => l.desktop_menu_keyboard_shortcuts().into(),
        Label::SignOut => l.desktop_sign_out_ellipsis().into(),
        Label::HermesSettings => l.desktop_hermes_settings_ellipsis().into(),
    }
}

/// Whether the server lets the account in charge set a status, as
/// `profile.get` last said for that account (Settings › Profile's own
/// rule). A flag read for another account is never used.
#[derive(Default)]
struct StatusFlag {
    account_id: Option<String>,
    editable: bool,
}

impl Global for StatusFlag {}

fn status_editable(stores: &Stores, cx: &App) -> Option<bool> {
    let id = stores.accounts.read(cx).in_charge_id()?;
    cx.try_global::<StatusFlag>()
        .filter(|f| f.account_id.as_deref() == Some(id.as_str()))
        .map(|f| f.editable)
}

/// Whether an opening of the menu asks again: until the answer is that
/// the account may set a status. A no is never kept as final here: the
/// profile also answers no while its lookup of the server's features
/// hasn't finished, and says yes once it has. (A server that turns
/// statuses on later is seen when the daemon reads the server's features
/// again, which it does when an account takes charge, as for every other
/// feature.)
fn asks_status_again(stores: &Stores, cx: &App) -> bool {
    status_editable(stores, cx) != Some(true)
}

/// Keeps `editable`, read for `asked_for`, unless another account is in
/// charge by now.
fn note_status_editable(stores: &Stores, asked_for: Option<String>, editable: bool, cx: &mut App) {
    if asked_for.is_none() || stores.accounts.read(cx).in_charge_id() != asked_for {
        return;
    }
    cx.set_global(StatusFlag {
        account_id: asked_for,
        editable,
    });
}

/// Reads whether the Open WebUI account in charge may set a status.
fn read_status_editable(stores: &Stores, cx: &mut App) {
    read_status_editable_tries(stores, 2, cx);
}

/// A read that fails while its account is still in charge is asked once
/// more: right after launch or a switch, the daemon's session can settle
/// under the first read ("the account changed while the profile was read").
fn read_status_editable_tries(stores: &Stores, tries: u8, cx: &mut App) {
    if tries == 0 || setup(stores, cx) != MenuSetup::OpenWebUi {
        return;
    }
    let asked_for = stores.accounts.read(cx).in_charge_id();
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::ProfileGet>(&conduit_protocol::NoParams);
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| match call.await {
        Ok(profile) => {
            cx.update(|cx| note_status_editable(&stores, asked_for, profile.status_editable, cx))
        }
        Err(e) => {
            log::info!("profile.get for the account menu: {e}");
            cx.update(|cx| {
                if stores.accounts.read(cx).in_charge_id() == asked_for {
                    read_status_editable_tries(&stores, tries - 1, cx);
                }
            });
        }
    })
    .detach();
}

/// Reads it once for each account that takes charge.
pub fn wire(stores: &Stores, cx: &mut App) {
    let s = stores.clone();
    let mut seen: Option<Option<String>> = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let now = accounts.read(cx).in_charge_id();
        if seen.as_ref() != Some(&now) {
            seen = Some(now);
            read_status_editable(&s, cx);
        }
    })
    .detach();
}

pub fn setup(stores: &Stores, cx: &App) -> MenuSetup {
    match stores.session.read(cx).backend(cx) {
        Some(Backend::OpenWebUi) => MenuSetup::OpenWebUi,
        Some(Backend::LibreChat) => MenuSetup::LibreChat,
        Some(Backend::Direct) => MenuSetup::Direct,
        Some(Backend::Hermes) => MenuSetup::Hermes,
        Some(Backend::Demo) | None => MenuSetup::Other,
    }
}

/// The menu's facts as the stores hold them now.
pub fn facts(stores: &Stores, cx: &App) -> MenuFacts {
    let accounts = stores.accounts.read(cx);
    let admin = stores.hermes_admin.read(cx);
    let sign_out = if accounts.libre_chat_in_charge() {
        accounts.libre_chat_active().map(|a| a.id.clone())
    } else {
        accounts.active().map(|a| a.id.clone())
    };
    MenuFacts {
        setup: setup(stores, cx),
        status_editable: status_editable(stores, cx).unwrap_or(false),
        accounts: crate::views::accounts::device_accounts(stores, cx),
        busy_account: accounts
            .busy
            .as_ref()
            .and_then(|c| c.account_id().map(str::to_string)),
        busy: accounts.busy.is_some(),
        admin_panel: crate::menus::admin_panel_offered(stores, cx),
        sign_out,
        hermes_connections: admin
            .connections
            .as_ref()
            .map(|list| {
                list.connections
                    .iter()
                    .map(|c| HermesChoice {
                        id: c.id.clone(),
                        name: c.name.clone(),
                        active: admin.is_marked(&c.id),
                    })
                    .collect()
            })
            .unwrap_or_default(),
    }
}

/// Shows the menu at `position` (the account row: where it was clicked,
/// or its corner when opened from the keyboard).
pub fn show(stores: &Stores, position: Point<Pixels>, window: &mut Window, cx: &mut App) {
    let l = cx.l10n().clone();
    let drawn_for = stores.accounts.read(cx).scope_key();
    let mut menu = NativeMenu::new();
    for entry in entries(&facts(stores, cx)) {
        menu = match entry {
            Entry::Separator => menu.separator(),
            Entry::Item {
                label,
                command,
                checked,
                disabled,
            } => {
                let (label, action) = (label_text(&label, &l), action_for(&command, &drawn_for));
                if checked {
                    menu.menu_with_check(label, true, action)
                } else {
                    menu.menu_with_disabled(label, disabled, action)
                }
            }
        };
    }
    menu.show(position, window, cx);
    // For the next opening.
    if asks_status_again(stores, cx) {
        read_status_editable(stores, cx);
    }
}

/// Carries out `pick`, unless the account it was drawn for is no longer
/// the one in charge.
pub fn run(stores: &Stores, pick: &AccountMenuPick, window: &mut Window, cx: &mut App) {
    if stores.accounts.read(cx).is_another(&pick.drawn_for) {
        log::info!("account menu: the account changed since it opened; pick dropped");
        return;
    }
    use crate::views::accounts;
    use crate::views::settings::Tab;
    match &pick.pick {
        Pick::Current => stores.accounts.update(cx, |a, cx| a.take_back(cx)),
        Pick::EditStatus => crate::open_settings(Some(Tab::Profile), cx),
        Pick::Switch(id) => accounts::switch_to(stores, id, window, cx),
        Pick::SignIn(id) => accounts::sign_in_to(stores, id, window, cx),
        Pick::AddAccount => crate::start_adding_account(cx),
        Pick::SignOut(id) => accounts::remove_account(stores, id, window, cx),
    }
}

#[cfg(test)]
mod tests {
    use conduit_components::views::model::Backend as RowBackend;
    use conduit_protocol::{AccountChangeOutcome, AccountChangeResult};
    use gpui_kit::{Context, IntoElement, Render, TestAppContext, div};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    fn row(id: &str, active: bool, needs_sign_in: bool) -> Account {
        Account {
            id: id.to_string().into(),
            name: id.to_uppercase().into(),
            email: Default::default(),
            server: "chat.example.org".into(),
            backend: RowBackend::OpenWebUi,
            active,
            needs_sign_in,
        }
    }

    fn facts_for(setup: MenuSetup) -> MenuFacts {
        MenuFacts {
            setup,
            status_editable: false,
            accounts: vec![row("a", true, false)],
            busy_account: None,
            busy: false,
            admin_panel: false,
            sign_out: Some("a".into()),
            hermes_connections: vec![],
        }
    }

    /// The menu as one line per item: `✓` checked, `~` greyed, `—` a
    /// separator; account items by the account's id.
    fn shape(facts: &MenuFacts) -> Vec<String> {
        entries(facts)
            .into_iter()
            .map(|e| match e {
                Entry::Separator => "—".into(),
                Entry::Item {
                    label,
                    command,
                    checked,
                    disabled,
                } => {
                    let mark = match (checked, disabled) {
                        (true, _) => "✓",
                        (_, true) => "~",
                        _ => "",
                    };
                    let what = match (&label, &command) {
                        (_, Command::Pick(Pick::Current)) => "current".into(),
                        (_, Command::Pick(p)) => format!("{p:?}"),
                        (_, c) => format!("{c:?}"),
                    };
                    format!("{mark}{what}")
                }
            })
            .collect()
    }

    /// Each setup gets what applies to it, in the order of Open WebUI's
    /// user menu: Set Status…, accounts, the app's items, Sign Out.
    #[test]
    fn the_menu_holds_what_each_setup_offers() {
        let app = ["SyncNow", "Settings", "KeyboardShortcuts"];
        let mut one = facts_for(MenuSetup::OpenWebUi);
        assert_eq!(
            shape(&one),
            [
                "✓current",
                "AddAccount",
                "—",
                app[0],
                app[1],
                app[2],
                "—",
                "SignOut(\"a\")"
            ]
        );
        // An admin, with several accounts (one signed out, one being
        // switched to), on a server that lets accounts set a status.
        one.admin_panel = true;
        one.accounts = vec![
            row("a", true, false),
            row("b", false, false),
            row("c", false, true),
        ];
        one.busy_account = Some("b".into());
        one.busy = true;
        one.status_editable = true;
        assert_eq!(
            shape(&one),
            [
                "EditStatus",
                "—",
                "✓current",
                "~Switch(\"b\")",
                "SignIn(\"c\")",
                "~AddAccount",
                "—",
                "SyncNow",
                "Settings",
                "AdminPanel",
                "KeyboardShortcuts",
                "—",
                "SignOut(\"a\")"
            ]
        );
        // LibreChat in charge: its accounts and Sign Out, no status, no
        // Admin Panel (an Open WebUI server's).
        let mut libre = facts_for(MenuSetup::LibreChat);
        libre.admin_panel = true;
        libre.status_editable = true;
        assert_eq!(
            shape(&libre),
            [
                "✓current",
                "AddAccount",
                "—",
                "SyncNow",
                "Settings",
                "KeyboardShortcuts",
                "—",
                "SignOut(\"a\")"
            ]
        );
        // No account to show or leave.
        for setup in [MenuSetup::Direct, MenuSetup::Other] {
            assert_eq!(shape(&facts_for(setup)), app, "{setup:?}");
        }
        // Hermes alone: the footer's row is the connection switcher. Its
        // saved connections (the one in use ticked) and Hermes Settings…
        // lead the menu, then the app's items; one saved connection is
        // listed too, so the app's items keep their place.
        let connection = |id: &str, active: bool| HermesChoice {
            id: id.into(),
            name: id.to_uppercase(),
            active,
        };
        let mut hermes = facts_for(MenuSetup::Hermes);
        hermes.hermes_connections = vec![
            connection("shed", true),
            connection("lab", false),
            connection("box", false),
        ];
        assert_eq!(
            shape(&hermes),
            [
                "✓HermesSwitch(\"shed\")",
                "HermesSwitch(\"lab\")",
                "HermesSwitch(\"box\")",
                "HermesSettings",
                "—",
                app[0],
                app[1],
                app[2]
            ]
        );
        hermes.hermes_connections.truncate(1);
        assert_eq!(
            shape(&hermes),
            [
                "✓HermesSwitch(\"shed\")",
                "HermesSettings",
                "—",
                app[0],
                app[1],
                app[2]
            ]
        );
        // The connections not read yet: Hermes Settings… still leads.
        hermes.hermes_connections.clear();
        assert_eq!(
            shape(&hermes),
            ["HermesSettings", "—", app[0], app[1], app[2]]
        );
    }

    /// Accounts that share a name read with the detail Settings shows
    /// for each (the email, else the host; both when that still matches);
    /// distinct names read alone.
    #[test]
    fn accounts_that_share_a_name_are_told_apart() {
        let named = |id: &str, name: &str, email: &str, server: &str| Account {
            name: name.to_string().into(),
            email: email.to_string().into(),
            server: server.to_string().into(),
            ..row(id, id == "a", false)
        };
        let menu_names = |accounts: Vec<Account>| -> Vec<String> {
            let mut f = facts_for(MenuSetup::OpenWebUi);
            f.accounts = accounts;
            entries(&f)
                .into_iter()
                .filter_map(|e| match e {
                    Entry::Item {
                        label: Label::Text(name),
                        ..
                    } => Some(name),
                    _ => None,
                })
                .collect()
        };
        // One name on two servers, no email.
        assert_eq!(
            menu_names(vec![
                named("a", "Avery", "", "chat.example.org"),
                named("b", "Avery", "", "lab.example.net"),
                named("c", "Casey", "", "chat.example.org"),
            ]),
            [
                "Avery (chat.example.org)",
                "Avery (lab.example.net)",
                "Casey"
            ]
        );
        // One name on three servers: each row its own host.
        assert_eq!(
            menu_names(vec![
                named("a", "Avery", "", "chat.example.org"),
                named("b", "Avery", "", "lab.example.net"),
                named("c", "Avery", "", "home.example.com"),
            ]),
            [
                "Avery (chat.example.org)",
                "Avery (lab.example.net)",
                "Avery (home.example.com)"
            ]
        );
        // One name on one server, two emails.
        assert_eq!(
            menu_names(vec![
                named("a", "Avery", "avery@example.org", "chat.example.org"),
                named("b", "Avery", "avery.r@example.org", "chat.example.org"),
            ]),
            ["Avery (avery@example.org)", "Avery (avery.r@example.org)"]
        );
        // One name and one email on two servers.
        assert_eq!(
            menu_names(vec![
                named("a", "Avery", "avery@example.org", "chat.example.org"),
                named("b", "Avery", "avery@example.org", "lab.example.net"),
            ]),
            [
                "Avery (avery@example.org, chat.example.org)",
                "Avery (avery@example.org, lab.example.net)"
            ]
        );
        // All names distinct: names alone.
        assert_eq!(
            menu_names(vec![
                named("a", "Avery", "avery@example.org", "chat.example.org"),
                named("b", "Blake", "blake@example.org", "chat.example.org"),
            ]),
            ["Avery", "Blake"]
        );
    }

    /// Settings…, Admin Panel… and Keyboard Shortcuts are the app menu's
    /// own items: the same actions, so the same handlers and guards.
    #[test]
    fn the_app_items_are_the_app_menus_actions() {
        let l = L10n::new("en");
        let state = crate::menus::MenuState {
            admin_panel: true,
            ..Default::default()
        };
        let actions: Vec<Box<dyn Action>> = crate::menus::build_menus(&l, &state)
            .into_iter()
            .flat_map(|m| m.items)
            .filter_map(|i| match i {
                gpui_kit::MenuItem::Action { action, .. } => Some(action),
                _ => None,
            })
            .collect();
        for command in [
            Command::Settings,
            Command::AdminPanel,
            Command::KeyboardShortcuts,
        ] {
            let ours = action_for(&command, &None);
            assert!(
                actions.iter().any(|a| a.partial_eq(&*ours)),
                "{command:?} is not the app menu's"
            );
        }
    }

    struct Blank;

    impl Render for Blank {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
        }
    }

    fn setup_two(daemon: &FakeDaemon, cx: &mut TestAppContext) -> (Stores, tempfile::TempDir) {
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", true, true),
                    account("b", "Blake", false, true),
                ]),
                cx,
            )
        });
        (stores, temp)
    }

    fn pick(drawn_for: &str, pick: Pick) -> AccountMenuPick {
        AccountMenuPick {
            drawn_for: Some(drawn_for.into()),
            pick,
        }
    }

    fn in_charge(stores: &Stores, cx: &mut gpui_kit::VisualTestContext) -> Option<String> {
        stores.accounts.read_with(cx, |a, _| a.in_charge_id())
    }

    /// Switch and Sign Out… from the menu do what Settings › Accounts'
    /// Switch and Sign Out do: the account changes, and signing out (once
    /// confirmed) hands over to the next account.
    #[gpui_kit::test]
    fn switch_and_sign_out_change_the_account_as_settings_does(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsSwitch>(AccountChangeResult {
            outcome: AccountChangeOutcome::Done,
            accounts: list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]),
            leaving: None,
        });
        daemon.returns::<methods::AccountsRemove>(AccountChangeResult {
            outcome: AccountChangeOutcome::Done,
            accounts: list(vec![account("a", "Avery", true, true)]),
            leaving: None,
        });
        let (stores, _temp) = setup_two(&daemon, cx);
        let s = stores.clone();
        let (_, vcx) = cx.add_window_view(move |_, _| Blank);
        vcx.update(|window, cx| run(&s, &pick("a", Pick::Switch("b".into())), window, cx));
        vcx.run_until_parked();
        assert_eq!(in_charge(&stores, vcx).as_deref(), Some("b"));
        vcx.update(|window, cx| run(&stores, &pick("b", Pick::SignOut("b".into())), window, cx));
        vcx.run_until_parked();
        assert_eq!(in_charge(&stores, vcx).as_deref(), Some("a"));
    }

    /// The account in charge, picked while a switch away from it runs, takes that back.
    #[gpui_kit::test]
    fn the_account_in_charge_takes_a_running_switch_back(cx: &mut TestAppContext) {
        use conduit_daemon::protocol::error;
        let daemon = FakeDaemon::new();
        daemon.once::<methods::AccountsSwitch>(Err(error("internal", "no")));
        let held = daemon.hold::<methods::AccountsSwitch>();
        let (stores, _temp) = setup_two(&daemon, cx);
        let (_, vcx) = cx.add_window_view(move |_, _| Blank);
        for picked in [Pick::Switch("b".into()), Pick::Current] {
            vcx.update(|window, cx| run(&stores, &pick("a", picked), window, cx));
            vcx.run_until_parked();
        }
        held.release();
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::AccountsSwitch>().len(), 1);
        assert!((stores.accounts).read_with(vcx, |a, _| a.notice.is_none()));
    }

    /// A menu drawn for one account does nothing once another account is
    /// in charge: its Sign Out… would otherwise leave an account nobody
    /// picked from the menu shown.
    #[gpui_kit::test]
    fn a_pick_made_for_another_account_does_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsRemove>(AccountChangeResult {
            outcome: AccountChangeOutcome::Done,
            accounts: list(vec![account("b", "Blake", true, true)]),
            leaving: None,
        });
        let (stores, _temp) = setup_two(&daemon, cx);
        let (_, vcx) = cx.add_window_view(move |_, _| Blank);
        // Drawn for Avery; Blake took over before the pick.
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        vcx.update(|window, cx| run(&stores, &pick("a", Pick::SignOut("a".into())), window, cx));
        vcx.run_until_parked();
        let ids: Vec<String> = stores.accounts.read_with(vcx, |a, _| {
            a.accounts().iter().map(|a| a.id.clone()).collect()
        });
        assert_eq!(ids, ["a", "b"], "Avery was signed out from a stale menu");
    }

    /// A read that fails while the account it was asked for is still in
    /// charge is asked once more: at launch the daemon's session settles
    /// under the first read ("the account changed while the profile was
    /// read"), and the menu's first opening then lacked Set Status….
    #[gpui_kit::test]
    fn a_read_that_fails_under_a_settling_session_is_asked_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ProfileGet>(Err(conduit_daemon::protocol::error(
            "auth.sessionExpired",
            "the account changed while the profile was read",
        )));
        daemon.on::<methods::ProfileGet>(|_| {
            Ok(serde_json::json!({"id": "u1", "name": "Avery", "email": "",
                                  "role": "admin", "statusEditable": true}))
        });
        let (stores, _temp) = setup_two(&daemon, cx);
        cx.update(|cx| read_status_editable(&stores, cx));
        cx.run_until_parked();
        assert_eq!(
            cx.update(|cx| status_editable(&stores, cx)),
            Some(true),
            "the failed read was never asked again"
        );
        assert_eq!(daemon.calls::<methods::ProfileGet>().len(), 2);
    }

    /// Set Status… is offered exactly when the server lets the account in
    /// charge set a status: a flag read for one account is never used for
    /// another, and an answer that comes back after a switch is dropped.
    #[gpui_kit::test]
    fn set_status_follows_the_account_in_charge(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (stores, _temp) = setup_two(&daemon, cx);
        let offered = |stores: &Stores, cx: &mut TestAppContext| {
            cx.update(|cx| super::facts(stores, cx).status_editable)
        };
        let asks = |stores: &Stores, cx: &mut TestAppContext| {
            cx.update(|cx| super::asks_status_again(stores, cx))
        };
        assert!(!offered(&stores, cx), "offered before it was read");
        assert!(asks(&stores, cx), "not asked while it isn't known");
        // A no may be a lookup that didn't finish in time (the profile
        // answers no then): not offered, and asked again at each opening.
        cx.update(|cx| note_status_editable(&stores, Some("a".into()), false, cx));
        assert!(!offered(&stores, cx));
        assert!(asks(&stores, cx), "a no was kept for the session");
        cx.update(|cx| note_status_editable(&stores, Some("a".into()), true, cx));
        assert!(offered(&stores, cx));
        assert!(!asks(&stores, cx), "asked again once the server said yes");
        stores.accounts.update(cx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        assert!(!offered(&stores, cx), "Avery's flag used for Blake");
        // Avery's answer, landing after the switch.
        cx.update(|cx| note_status_editable(&stores, Some("a".into()), true, cx));
        assert!(!offered(&stores, cx), "a late answer for Avery kept");
        cx.update(|cx| note_status_editable(&stores, Some("b".into()), true, cx));
        assert!(offered(&stores, cx));
    }
}
