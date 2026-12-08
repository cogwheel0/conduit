//! The sidebar footer's account menu: the account's status, the accounts
//! on this device, Settings…, Admin Panel…, Keyboard Shortcuts and Sign
//! Out…. Each item is the action the app menu or Settings already offers,
//! under the same rule: the menu only gathers them in one place.
//!
//! A pick that belongs to an account names the account the menu was drawn
//! for, and does nothing once another account is in charge.

use conduit_components::chrome::ChromeStyle;
use conduit_components::views::model::Account;
use conduit_protocol::{NoticeLevel, ProfileDto, methods};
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
    /// Hermes alone. The connection switcher joins this menu's head in a
    /// later change; today the menu holds what every setup has.
    Hermes,
    /// No account (demo mode, or nothing set up yet).
    Other,
}

/// The account's status as the menu shows it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum MenuStatus {
    /// The server lets no account set one, or it is not known yet.
    #[default]
    Off,
    /// None set: Set Status….
    Unset,
    /// The status as one line: emoji, then message.
    Set(String),
}

/// What the menu is drawn from.
#[derive(Clone, Debug, PartialEq)]
pub struct MenuFacts {
    pub setup: MenuSetup,
    pub status: MenuStatus,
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
}

/// A pick that acts on an account (or on the account's status).
#[derive(Clone, Debug, PartialEq)]
pub enum Pick {
    /// Settings › Profile, where the status is edited.
    EditStatus,
    ClearStatus,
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
    /// The app menu's own actions, dispatched as they are.
    Settings,
    AdminPanel,
    KeyboardShortcuts,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Label {
    /// Text as it is: a status line or an account's name.
    Text(String),
    SetStatus,
    ClearStatus,
    AddAccount,
    Settings,
    AdminPanel,
    KeyboardShortcuts,
    SignOut,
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
    if facts.setup == MenuSetup::OpenWebUi {
        match &facts.status {
            MenuStatus::Off => {}
            MenuStatus::Unset => groups.push(vec![item(
                Label::SetStatus,
                Command::Pick(Pick::EditStatus),
            )]),
            MenuStatus::Set(line) => groups.push(vec![
                item(Label::Text(line.clone()), Command::Pick(Pick::EditStatus)),
                item(Label::ClearStatus, Command::Pick(Pick::ClearStatus)),
            ]),
        }
    }
    if accounts {
        let mut group: Vec<Entry> = facts
            .accounts
            .iter()
            .map(|a| {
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
                    label: Label::Text(a.name.to_string()),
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
    let mut app = vec![item(Label::Settings, Command::Settings)];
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
        Command::Settings => Box::new(OpenSettings),
        Command::AdminPanel => Box::new(OpenAdminPanel),
        Command::KeyboardShortcuts => Box::new(ShowShortcuts),
    }
}

fn label_text(label: &Label, l: &L10n) -> SharedString {
    match label {
        Label::Text(text) => text.clone().into(),
        Label::SetStatus => l.desktop_set_status_ellipsis().into(),
        Label::ClearStatus => l.desktop_clear_status().into(),
        Label::AddAccount => l.desktop_add_account_ellipsis().into(),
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
    }
}

/// The account's status, kept for the menu from the last `profile.get` or
/// `profile.setStatus` answer for the account in charge.
#[derive(Default)]
struct StatusCache {
    account_id: Option<String>,
    status: MenuStatus,
}

impl Global for StatusCache {}

/// Whether the profile carries a status (Settings › Profile's Clear Status
/// is offered for one).
pub fn has_status(emoji: Option<&str>, message: Option<&str>) -> bool {
    emoji.is_some_and(|e| !e.trim().is_empty()) || message.is_some_and(|m| !m.trim().is_empty())
}

/// The status of `p` as the menu shows it.
pub fn menu_status(p: &ProfileDto) -> MenuStatus {
    if !p.status_editable {
        return MenuStatus::Off;
    }
    let (emoji, message) = (p.status_emoji.as_deref(), p.status_message.as_deref());
    if !has_status(emoji, message) {
        return MenuStatus::Unset;
    }
    let line = [emoji, message]
        .into_iter()
        .flatten()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    MenuStatus::Set(line)
}

/// Keeps `profile`, read for `asked_for`, unless another account is in
/// charge by now.
pub fn note_profile(
    stores: &Stores,
    asked_for: Option<String>,
    profile: &ProfileDto,
    cx: &mut App,
) {
    if asked_for.is_none() || stores.accounts.read(cx).in_charge_id() != asked_for {
        return;
    }
    cx.set_global(StatusCache {
        account_id: asked_for,
        status: menu_status(profile),
    });
}

fn cached_status(stores: &Stores, cx: &App) -> MenuStatus {
    let id = stores.accounts.read(cx).in_charge_id();
    cx.try_global::<StatusCache>()
        .filter(|c| id.is_some() && c.account_id == id)
        .map(|c| c.status.clone())
        .unwrap_or_default()
}

/// Reads the status of the Open WebUI account in charge again.
pub fn refresh_status(stores: &Stores, cx: &mut App) {
    if setup(stores, cx) != MenuSetup::OpenWebUi {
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
        Ok(profile) => cx.update(|cx| note_profile(&stores, asked_for, &profile, cx)),
        Err(e) => log::info!("profile.get for the account menu: {e}"),
    })
    .detach();
}

/// Reads the status again whenever another account takes charge, so the
/// menu has it when it opens.
pub fn wire(stores: &Stores, cx: &mut App) {
    let s = stores.clone();
    let mut seen: Option<Option<String>> = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let now = accounts.read(cx).in_charge_id();
        if seen.as_ref() != Some(&now) {
            seen = Some(now);
            refresh_status(&s, cx);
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
    let sign_out = if accounts.libre_chat_in_charge() {
        accounts.libre_chat_active().map(|a| a.id.clone())
    } else {
        accounts.active().map(|a| a.id.clone())
    };
    MenuFacts {
        setup: setup(stores, cx),
        status: cached_status(stores, cx),
        accounts: crate::views::accounts::device_accounts(stores, cx),
        busy_account: accounts
            .busy
            .as_ref()
            .and_then(|c| c.account_id().map(str::to_string)),
        busy: accounts.busy.is_some(),
        admin_panel: crate::menus::admin_panel_offered(stores, cx),
        sign_out,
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
    // For the next opening: a status set elsewhere (the web, the phone).
    refresh_status(stores, cx);
}

/// Carries out `pick`, unless the account it was drawn for is no longer
/// the one in charge.
pub fn run(stores: &Stores, pick: &AccountMenuPick, window: &mut Window, cx: &mut App) {
    if stores.accounts.read(cx).scope_key() != pick.drawn_for {
        log::info!("account menu: the account changed since it opened; pick dropped");
        return;
    }
    use crate::views::accounts;
    use crate::views::settings::Tab;
    match &pick.pick {
        Pick::Current => {}
        Pick::EditStatus => crate::open_settings(Some(Tab::Profile), cx),
        Pick::ClearStatus => clear_status(stores, cx),
        Pick::Switch(id) => accounts::switch_to(stores, id, window, cx),
        Pick::SignIn(id) => accounts::sign_in_to(stores, id, window, cx),
        Pick::AddAccount => crate::start_adding_account(cx),
        Pick::SignOut(id) => accounts::remove_account(stores, id, window, cx),
    }
}

/// Settings › Profile's Clear Status: `profile.setStatus` with neither an
/// emoji nor a message.
fn clear_status(stores: &Stores, cx: &mut App) {
    if cached_status(stores, cx) == MenuStatus::Off {
        return;
    }
    let asked_for = stores.accounts.read(cx).in_charge_id();
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::ProfileSetStatus>(&crate::views::settings::profile::status_edit(
            true,
            String::new(),
            String::new(),
        ));
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| match call.await {
        Ok(profile) => cx.update(|cx| {
            note_profile(&stores, asked_for, &profile, cx);
            stores.accounts.update(cx, |a, cx| a.refresh(cx));
        }),
        Err(e) => {
            log::warn!("profile.setStatus: {e}");
            cx.update(|cx| {
                let text = cx.l10n().desktop_action_failed();
                stores
                    .toasts
                    .update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
            });
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_components::views::model::Backend as RowBackend;
    use conduit_protocol::{AccountChangeOutcome, AccountChangeResult};
    use gpui_kit::{Context, IntoElement, Render, TestAppContext, div};
    use serde_json::json;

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

    fn facts(setup: MenuSetup) -> MenuFacts {
        MenuFacts {
            setup,
            status: MenuStatus::Off,
            accounts: vec![row("a", true, false)],
            busy_account: None,
            busy: false,
            admin_panel: false,
            sign_out: Some("a".into()),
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
                        (Label::Text(_), Command::Pick(Pick::EditStatus)) => {
                            format!("status {label:?}")
                        }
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
    /// user menu: status, accounts, the app's items, Sign Out.
    #[test]
    fn the_menu_holds_what_each_setup_offers() {
        let app = ["Settings", "KeyboardShortcuts"];
        let mut one = facts(MenuSetup::OpenWebUi);
        assert_eq!(
            shape(&one),
            [
                "✓current",
                "AddAccount",
                "—",
                app[0],
                app[1],
                "—",
                "SignOut(\"a\")"
            ]
        );
        // An admin, with several accounts (one signed out, one being
        // switched to), and statuses on: none set, then one set.
        one.admin_panel = true;
        one.accounts = vec![
            row("a", true, false),
            row("b", false, false),
            row("c", false, true),
        ];
        one.busy_account = Some("b".into());
        one.busy = true;
        one.status = MenuStatus::Unset;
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
                "Settings",
                "AdminPanel",
                "KeyboardShortcuts",
                "—",
                "SignOut(\"a\")"
            ]
        );
        one.status = MenuStatus::Set("🌱 Planting".into());
        assert_eq!(
            shape(&one)[..3],
            ["status Text(\"🌱 Planting\")", "ClearStatus", "—"]
        );
        // LibreChat in charge: its accounts and Sign Out, no status, no
        // Admin Panel (an Open WebUI server's).
        let mut libre = facts(MenuSetup::LibreChat);
        libre.admin_panel = true;
        libre.status = MenuStatus::Unset;
        assert_eq!(
            shape(&libre),
            [
                "✓current",
                "AddAccount",
                "—",
                "Settings",
                "KeyboardShortcuts",
                "—",
                "SignOut(\"a\")"
            ]
        );
        // No account to show or leave.
        for setup in [MenuSetup::Direct, MenuSetup::Hermes, MenuSetup::Other] {
            assert_eq!(shape(&facts(setup)), app, "{setup:?}");
        }
    }

    /// The status the menu shows follows the profile's, and is offered
    /// only where Settings › Profile offers it.
    #[test]
    fn the_status_is_offered_where_profile_offers_it() {
        let profile = |v: serde_json::Value| -> ProfileDto { serde_json::from_value(v).unwrap() };
        let base = json!({"id": "u1", "name": "Avery", "email": "", "role": "user"});
        let with = |extra: serde_json::Value| {
            let mut v = base.clone();
            v.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            profile(v)
        };
        assert_eq!(
            menu_status(&with(json!({"statusMessage": "Away"}))),
            MenuStatus::Off
        );
        assert_eq!(
            menu_status(&with(json!({"statusEditable": true, "statusMessage": " "}))),
            MenuStatus::Unset
        );
        assert_eq!(
            menu_status(&with(
                json!({"statusEditable": true, "statusEmoji": "🌱", "statusMessage": "Planting"})
            )),
            MenuStatus::Set("🌱 Planting".into())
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
        });
        daemon.returns::<methods::AccountsRemove>(AccountChangeResult {
            outcome: AccountChangeOutcome::Done,
            accounts: list(vec![account("a", "Avery", true, true)]),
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

    /// A menu drawn for one account does nothing once another account is
    /// in charge: its Sign Out… would otherwise leave an account nobody
    /// picked from the menu shown.
    #[gpui_kit::test]
    fn a_pick_made_for_another_account_does_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::AccountsRemove>(AccountChangeResult {
            outcome: AccountChangeOutcome::Done,
            accounts: list(vec![account("b", "Blake", true, true)]),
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

    /// Clear Status sends Settings › Profile's clear, and the menu offers
    /// Set Status… next time.
    #[gpui_kit::test]
    fn clear_status_clears_it_as_profile_does(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ProfileSetStatus>(|_| {
            Ok(
                json!({"id": "u1", "name": "Avery", "email": "", "role": "user",
                      "statusEditable": true}),
            )
        });
        daemon.returns::<methods::AccountsList>(list(vec![
            account("a", "Avery", true, true),
            account("b", "Blake", false, true),
        ]));
        let (stores, _temp) = setup_two(&daemon, cx);
        let set: ProfileDto = serde_json::from_value(json!({"id": "u1", "name": "Avery",
            "email": "", "role": "user", "statusEditable": true, "statusMessage": "Away"}))
        .unwrap();
        cx.update(|cx| note_profile(&stores, Some("a".into()), &set, cx));
        cx.update(|cx| assert_eq!(cached_status(&stores, cx), MenuStatus::Set("Away".into())));
        let (_, vcx) = cx.add_window_view(move |_, _| Blank);
        vcx.update(|window, cx| run(&stores, &pick("a", Pick::ClearStatus), window, cx));
        vcx.run_until_parked();
        vcx.update(|_, cx| assert_eq!(cached_status(&stores, cx), MenuStatus::Unset));
        // A status read for Avery is not Blake's.
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        vcx.update(|_, cx| {
            note_profile(&stores, Some("a".into()), &set, cx);
            assert_eq!(cached_status(&stores, cx), MenuStatus::Off);
        });
    }
}
