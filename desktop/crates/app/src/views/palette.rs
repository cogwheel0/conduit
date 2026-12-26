//! The ⌘K palette over [`PaletteStore`], drawn by the
//! components' [`CommandPalette`].
//!
//! The query field keeps focus while ↑/↓ move the highlight (wrapping) and
//! ↩ opens the highlighted row; Esc or a click on the scrim closes it and
//! gives focus back to where it was. Rows: recent chats or search hits, then
//! the commands that match (see [`crate::stores::palette`]).
//!
//! It appears and leaves at once, with no fade: it is opened hundreds of
//! times a day, mostly from the keyboard (MOTION.md).
//!
//! [`PaletteStore`]: crate::stores::palette::PaletteStore

use std::rc::Rc;

use chrono::Local;
use conduit_components::assets::IconName;
use conduit_components::views::palette::{
    CommandPalette, PaletteItem, PaletteSection, RowHandler, palette_overlay,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, Entity, FocusHandle, KeyDownEvent, MouseButton, MouseDownEvent, SharedString,
    Subscription, Window, div,
};

use super::dates;
use super::sidebar_model::parse_snippet;
use crate::AppState;
use crate::actions::{
    FocusModelPicker, NewChat, NewTemporaryChat, OpenSettings, ShowShortcuts, StopGenerating,
};
use crate::keymap::{Keymap, describe};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::palette::{CommandItem, PaletteCommand, PaletteEntry, RECENT_COUNT, entries};

/// The palette's commands, labelled, with the chords that are bound.
pub fn commands(l: &L10n, keymap: Option<&Keymap>) -> Vec<CommandItem> {
    // No live keymap read yet: the defaults, so a bound command always
    // shows its chord.
    let fallback = Keymap::default();
    let keymap = Some(keymap.unwrap_or(&fallback));
    PaletteCommand::ALL
        .into_iter()
        .map(|command| CommandItem {
            command,
            label: match command {
                PaletteCommand::NewChat => l.new_chat(),
                PaletteCommand::NewTemporaryChat => l.desktop_new_temporary_chat(),
                PaletteCommand::ChooseModel => l.desktop_shortcut_focus_model_picker(),
                PaletteCommand::OpenSettings => l.desktop_settings_title(),
                PaletteCommand::ShowShortcuts => l.desktop_shortcuts_title(),
            },
            // Only a chord that works: an unbound one would teach nothing.
            // A fixed one (⇧⌘N) is always bound.
            shortcut: command
                .shortcut()
                .filter(|a| a.is_live())
                .zip(keymap)
                .map(|(a, k)| describe(&k.stroke(a), cfg!(target_os = "macos")))
                .or_else(|| {
                    command.fixed().map(|f| {
                        describe(&crate::keymap::fixed_stroke(f), cfg!(target_os = "macos"))
                    })
                }),
        })
        .collect()
}

fn command_icon(command: PaletteCommand) -> IconName {
    match command {
        PaletteCommand::NewChat => IconName::SquarePen,
        PaletteCommand::NewTemporaryChat => IconName::ClockFading,
        PaletteCommand::ChooseModel => IconName::Sparkles,
        PaletteCommand::OpenSettings => IconName::Settings,
        PaletteCommand::ShowShortcuts => IconName::Keyboard,
    }
}

pub struct PaletteView {
    stores: Stores,
    pub palette: Entity<CommandPalette>,
    /// The rows as last drawn.
    entries: Vec<PaletteEntry>,
    /// Where focus was before the palette opened.
    restore: Option<FocusHandle>,
    _subscriptions: Vec<Subscription>,
}

impl PaletteView {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let palette = cx.new(|cx| {
            let mut p = CommandPalette::new("", vec![], window, cx);
            p.background_hint = false;
            p
        });
        let input = palette.read(cx).query.clone();
        let subscriptions = vec![
            cx.observe(&stores.palette, |_, _, cx| cx.notify()),
            cx.observe(&stores.chat_list, |_, _, cx| cx.notify()),
            cx.subscribe_in(
                &input,
                window,
                |this, input: &Entity<InputState>, e: &InputEvent, window, cx| match e {
                    InputEvent::Change => {
                        let q = input.read(cx).value().to_string();
                        this.stores.palette.update(cx, |p, cx| p.set_query(q, cx));
                    }
                    InputEvent::PressEnter { .. } => {
                        // The row drawn highlighted, though the rows may
                        // have shrunk since the index was set.
                        let index = this.stores.palette.read(cx).index;
                        let index = index.min(this.entries.len().saturating_sub(1));
                        this.choose(index, window, cx);
                    }
                    _ => {}
                },
            ),
        ];
        Self {
            stores,
            palette,
            entries: vec![],
            restore: None,
            _subscriptions: subscriptions,
        }
    }

    pub fn is_open(&self, cx: &App) -> bool {
        self.stores.palette.read(cx).open
    }

    /// The rows as last drawn.
    pub fn entries(&self) -> &[PaletteEntry] {
        &self.entries
    }

    /// Opens it empty, with the field focused.
    pub fn open(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.is_open(cx) {
            self.restore = window.focused(cx);
        }
        self.stores.palette.update(cx, |p, cx| p.show(cx));
        let input = self.palette.read(cx).query.clone();
        input.update(cx, |i, cx| {
            i.set_value("", window, cx);
            i.focus(window, cx);
        });
        cx.notify();
    }

    pub fn close(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.stores.palette.update(cx, |p, cx| p.hide(cx));
        if let Some(focus) = self.restore.take() {
            window.focus(&focus, cx);
        }
        cx.notify();
    }

    /// Types `query` into the field (the E2E and the fixture). A value set
    /// from code does not announce a change, so the query goes to the store
    /// too.
    pub fn type_query(&mut self, query: &str, window: &mut Window, cx: &mut Context<Self>) {
        let input = self.palette.read(cx).query.clone();
        let q = query.to_string();
        input.update(cx, |i, cx| i.set_value(q.clone(), window, cx));
        self.stores.palette.update(cx, |p, cx| p.set_query(q, cx));
    }

    /// Moves the highlight, and says where it landed (VoiceOver; the query
    /// field keeps focus).
    pub fn step(&mut self, down: bool, cx: &mut Context<Self>) {
        let count = self.entries.len();
        self.stores
            .palette
            .update(cx, |p, cx| p.move_selection(down, count, cx));
        let index = self.stores.palette.read(cx).index;
        let label = match self.entries.get(index) {
            // As the row's name says it: the title and its date.
            Some(PaletteEntry::Chat {
                title,
                updated_at_ms,
                ..
            }) => {
                let l = cx.l10n();
                let spoken = dates::stamp(*updated_at_ms, &Local::now(), l).1;
                format!("{}, {spoken}", chat_title(title, l))
            }
            Some(PaletteEntry::Command(c)) => c.label.clone(),
            None => return,
        };
        super::a11y::announce_row(&label, index, count, cx);
    }

    /// Opens row `index` (a chat, or runs a command) and closes.
    pub fn choose(&mut self, index: usize, window: &mut Window, cx: &mut Context<Self>) {
        // A click on the rows while they fade out.
        if !self.is_open(cx) {
            return;
        }
        let Some(entry) = self.entries.get(index).cloned() else {
            return;
        };
        self.close(window, cx);
        match entry {
            PaletteEntry::Chat { chat_id, .. } => {
                self.stores
                    .navigation
                    .update(cx, |n, cx| n.open(chat_id, cx));
            }
            PaletteEntry::Command(c) => match c.command {
                PaletteCommand::NewChat => window.dispatch_action(Box::new(NewChat), cx),
                // The main window's, as New Chat: it focuses the composer.
                PaletteCommand::NewTemporaryChat => {
                    window.dispatch_action(Box::new(NewTemporaryChat), cx)
                }
                // The chat view's model picker answers this.
                PaletteCommand::ChooseModel => {
                    window.dispatch_action(Box::new(FocusModelPicker), cx)
                }
                PaletteCommand::OpenSettings => window.dispatch_action(Box::new(OpenSettings), cx),
                PaletteCommand::ShowShortcuts => {
                    window.dispatch_action(Box::new(ShowShortcuts), cx)
                }
            },
        }
    }

    /// Recomputes the rows and hands them to the component.
    fn sync_component(&mut self, cx: &mut Context<Self>) {
        let l = cx.l10n().clone();
        let keymap = cx
            .try_global::<AppState>()
            .map(|s| s.settings.read(cx).keymap());
        let mut commands = commands(&l, keymap.as_ref());
        if !crate::menus::temporary_offered(cx) {
            commands.retain(|c| c.command != PaletteCommand::NewTemporaryChat);
        }
        let store = self.stores.palette.read(cx);
        let query = store.query().trim().to_string();
        let searching = store.searching;
        // Recent chats show only with no query (sorting the list costs).
        let recent = if query.is_empty() {
            self.stores.chat_list.read(cx).recent(RECENT_COUNT)
        } else {
            vec![]
        };
        // Hits for another query (a search still on its way, or one that
        // failed) are not this query's.
        let results = store.results.as_ref().filter(|_| store.searched() == query);
        self.entries = entries(&query, &commands, &recent, results);
        let selected = store.index.min(self.entries.len().saturating_sub(1));
        if selected != store.index {
            // Enter, the arrows and the highlight all go from the row drawn.
            self.stores.palette.update(cx, |p, _| p.index = selected);
        }

        let now = Local::now();
        let mut chats = vec![];
        let mut cmds = vec![];
        for entry in &self.entries {
            match entry {
                PaletteEntry::Chat {
                    chat_id,
                    title,
                    snippet,
                    updated_at_ms,
                } => {
                    let title = chat_title(title, &l);
                    let (date, spoken) = dates::stamp(*updated_at_ms, &now, &l);
                    let mut item =
                        PaletteItem::new(format!("chat-{chat_id}"), IconName::MessageSquare, title)
                            .trailing(date)
                            .trailing_spoken(spoken)
                            .matching(&query);
                    if let Some(s) = snippet {
                        let (text, ranges) = parse_snippet(s);
                        item.snippet = Some(text.into());
                        item.snippet_matches = ranges;
                    }
                    chats.push(item);
                }
                PaletteEntry::Command(c) => {
                    let mut item = PaletteItem::new(
                        format!("cmd-{:?}", c.command).to_lowercase(),
                        command_icon(c.command),
                        c.label.clone(),
                    )
                    .matching(&query);
                    if let Some(s) = &c.shortcut {
                        item = item.keys(s.clone());
                    }
                    cmds.push(item);
                }
            }
        }
        let mut sections = vec![];
        if !chats.is_empty() {
            sections.push(PaletteSection {
                label: if query.is_empty() {
                    l.desktop_palette_recent()
                } else {
                    l.desktop_palette_conversations()
                }
                .into(),
                items: chats,
            });
        }
        if !cmds.is_empty() {
            sections.push(PaletteSection {
                label: l.desktop_palette_commands().into(),
                items: cmds,
            });
        }
        let total = self.entries.len();
        let results_label: SharedString = l.desktop_palette_result_count(total as i64).into();
        let empty =
            (!query.is_empty() && !searching).then(|| l.desktop_palette_no_results().into());
        let this = cx.entity().downgrade();
        let choose: RowHandler = {
            let this = this.clone();
            Rc::new(move |i, window, cx| {
                this.update(cx, |v, cx| v.choose(i, window, cx)).ok();
            })
        };
        let hover: RowHandler = {
            let stores = self.stores.clone();
            Rc::new(move |i, _, cx| stores.palette.update(cx, |p, cx| p.set_index(i, cx)))
        };
        self.palette.update(cx, |p, _| {
            p.sections = sections;
            p.selected = selected;
            p.results_label = Some(results_label);
            p.empty = empty;
            p.on_choose = Some(choose);
            p.on_hover = Some(hover);
        });
    }
}

impl Render for PaletteView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // Opened and closed hundreds of times a day, mostly from the
        // keyboard: it appears and leaves at once (MOTION.md).
        if !self.is_open(cx) {
            return div().absolute().into_any_element();
        }
        self.sync_component(cx);
        let panel = div()
            .id("palette-panel")
            .relative()
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .child(self.palette.clone());
        palette_overlay(panel, cx)
            // Over the sidebar too: its list's faded ends would show
            // through the scrim as stripes.
            .child(conduit_components::views::overlays::overlay_marker())
            .id("palette-scrim")
            .occlude()
            .key_context("ConduitPalette")
            // Esc closes it, focus going back where it was. The field and
            // the app's Esc (Stop) would take the key first: the capture
            // phase reaches the palette before either.
            .capture_action(cx.listener(
                |this, _: &gpui_kit::component::input::Escape, window, cx| {
                    this.close(window, cx);
                    cx.stop_propagation();
                },
            ))
            .capture_action(cx.listener(|this, _: &StopGenerating, window, cx| {
                this.close(window, cx);
                cx.stop_propagation();
            }))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _: &MouseDownEvent, window, cx| this.close(window, cx)),
            )
            .capture_key_down(cx.listener(|this, ev: &KeyDownEvent, window, cx| {
                let k = &ev.keystroke;
                let ctrl = k.modifiers.control;
                match k.key.as_str() {
                    "up" => this.step(false, cx),
                    "down" => this.step(true, cx),
                    "p" if ctrl => this.step(false, cx),
                    "n" if ctrl => this.step(true, cx),
                    "escape" => this.close(window, cx),
                    _ => return,
                }
                cx.stop_propagation();
            }))
            .into_any_element()
    }
}

/// A chat row's title as drawn and as VoiceOver says it: an untitled chat
/// is New Chat.
fn chat_title(title: &str, l: &L10n) -> String {
    if title.trim().is_empty() {
        l.new_chat()
    } else {
        title.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keymap::ShortcutAction;

    /// Arrowing onto an untitled chat says the name its row shows, so
    /// VoiceOver never goes quiet on a row.
    #[gpui_kit::test]
    fn an_untitled_chat_is_said_by_the_name_its_row_shows(cx: &mut gpui_kit::TestAppContext) {
        use conduit_components::announce::AnnouncementLog;
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            AnnouncementLog::install(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| PaletteView::new(s, window, cx));
        view.update(vcx, |v, cx| {
            v.entries = vec![
                PaletteEntry::Chat {
                    chat_id: "c1".into(),
                    title: "Tide tables".into(),
                    snippet: None,
                    updated_at_ms: 0,
                },
                PaletteEntry::Chat {
                    chat_id: "c2".into(),
                    title: "  ".into(),
                    snippet: None,
                    updated_at_ms: 0,
                },
            ];
            v.stores.palette.update(cx, |p, _| p.index = 0);
            v.step(true, cx);
        });
        let said: Vec<String> = vcx.update(|_, cx| {
            AnnouncementLog::texts(cx)
                .iter()
                .map(ToString::to_string)
                .collect()
        });
        let date = dates::stamp(0, &Local::now(), &L10n::new("en")).1;
        assert_eq!(said, [format!("New Chat, {date}, 2 of 2")]);
    }

    #[test]
    fn commands_show_only_chords_that_work() {
        let l = L10n::new("en");
        let keymap = Keymap::new(Default::default());
        let cmds = commands(&l, Some(&keymap));
        let find = |c: PaletteCommand| cmds.iter().find(|i| i.command == c).unwrap();
        assert_eq!(find(PaletteCommand::NewChat).label, "New Chat");
        assert_eq!(
            find(PaletteCommand::NewChat).shortcut.as_deref(),
            ShortcutAction::NewChat
                .is_live()
                .then(|| describe(
                    &keymap.stroke(ShortcutAction::NewChat),
                    cfg!(target_os = "macos")
                ))
                .as_deref()
        );
        // A fixed chord shows as well (File › New Temporary Chat's).
        assert_eq!(
            find(PaletteCommand::NewTemporaryChat).shortcut.as_deref(),
            Some(describe(
                &crate::keymap::fixed_stroke(crate::keymap::FixedCommand::NewTemporaryChat),
                cfg!(target_os = "macos")
            ))
            .as_deref()
        );
        // Not bound until the chat view handles it.
        assert_eq!(
            find(PaletteCommand::ChooseModel).shortcut.is_some(),
            ShortcutAction::FocusModelPicker.is_live()
        );
        assert_eq!(cmds.len(), PaletteCommand::ALL.len());
        // No live keymap read yet (no app state): the default chords still
        // show, so every command with a binding shows it.
        let none = commands(&l, None);
        for c in [
            PaletteCommand::NewChat,
            PaletteCommand::OpenSettings,
            PaletteCommand::ShowShortcuts,
        ] {
            let item = none.iter().find(|i| i.command == c).unwrap();
            assert!(item.shortcut.is_some(), "{c:?} shows no chord");
        }
    }

    /// VoiceOver hears a row as it shows: a chat's title with its date
    /// (in the name, which is read with hints off too), a command with its
    /// shortcut, and the two sections' headings; arrowing onto a chat says
    /// its date as well.
    #[gpui_kit::test]
    fn the_palettes_rows_say_their_date_shortcut_and_section(cx: &mut gpui_kit::TestAppContext) {
        use conduit_components::announce::AnnouncementLog;
        use serde_json::Value;
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            AnnouncementLog::install(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<conduit_protocol::methods::ChatsList>(
            serde_json::from_value(serde_json::json!({
                "chats": [{"id": "c1", "title": "Tide tables", "updatedAtMs": 0}],
                "folders": [],
            }))
            .unwrap(),
        );
        stores.chat_list.update(cx, |c, cx| c.refresh(cx));
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| PaletteView::new(s, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.open(window, cx));
        vcx.run_until_parked();
        view.update(vcx, |v, cx| {
            v.step(true, cx);
            v.step(false, cx);
        });
        let date = dates::stamp(0, &Local::now(), &L10n::new("en")).1;
        vcx.update(|window, _| {
            window.simulate_a11y_activation();
            window.refresh();
        });
        vcx.run_until_parked();
        let json = vcx
            .update(|window, _| window.debug_a11y_tree_json())
            .expect("no tree");
        let tree: Value = serde_json::from_str(&json).unwrap();
        let nodes: Vec<(String, String, String)> = tree["nodes"]
            .as_object()
            .unwrap()
            .values()
            .map(|n| {
                let a = &n["aria"];
                let s = |k: &str| a[k].as_str().unwrap_or("").to_string();
                (s("role"), s("label"), s("keyboard_shortcut"))
            })
            .collect();
        let has = |role: &str, label: &str| nodes.iter().any(|n| n.0 == role && n.1 == label);
        assert!(
            has("ListBoxOption", &format!("Tide tables, {date}")),
            "{nodes:?}"
        );
        assert!(
            nodes
                .iter()
                .any(|n| n.0 == "ListBoxOption" && n.1 == "New Chat" && !n.2.is_empty()),
            "{nodes:?}"
        );
        assert!(
            has("Heading", "Recent Chats") && has("Heading", "Commands"),
            "{nodes:?}"
        );
        let said: Vec<String> = vcx.update(|_, cx| {
            AnnouncementLog::texts(cx)
                .iter()
                .map(ToString::to_string)
                .collect()
        });
        assert!(
            said.last()
                .is_some_and(|t| t.starts_with(&format!("Tide tables, {date}, 1 of "))),
            "{said:?}"
        );
    }

    /// The palette is modal to VoiceOver while it is open (its cursor
    /// stays inside), and no modal dialog stays in the tree once it closes.
    #[gpui_kit::test]
    fn the_palette_is_modal_only_while_open(cx: &mut gpui_kit::TestAppContext) {
        use serde_json::Value;
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| PaletteView::new(s, window, cx));
        vcx.update(|window, _| window.simulate_a11y_activation());
        let dialogs = |vcx: &mut gpui_kit::VisualTestContext| -> Vec<bool> {
            vcx.update(|window, _| window.refresh());
            vcx.run_until_parked();
            let json = vcx
                .update(|window, _| window.debug_a11y_tree_json())
                .expect("no tree");
            let tree: Value = serde_json::from_str(&json).unwrap();
            tree["nodes"]
                .as_object()
                .unwrap()
                .values()
                .filter(|n| n["aria"]["role"] == "Dialog")
                .map(|n| n["aria"]["modal"] == true)
                .collect()
        };
        view.update_in(vcx, |v, window, cx| v.open(window, cx));
        vcx.run_until_parked();
        assert_eq!(dialogs(vcx), [true], "the open palette is not modal");
        // Every way to act or leave (the field, each row) is inside it.
        let json = vcx
            .update(|window, _| window.debug_a11y_tree_json())
            .expect("no tree");
        let tree: Value = serde_json::from_str(&json).unwrap();
        let nodes = tree["nodes"].as_object().unwrap();
        let (modal, _) = nodes
            .iter()
            .find(|(_, n)| n["aria"]["modal"] == true)
            .unwrap();
        let mut inside = std::collections::HashSet::new();
        let mut next = vec![modal.clone()];
        while let Some(id) = next.pop() {
            for c in nodes[&id]["children"].as_array().into_iter().flatten() {
                let c = c.as_str().unwrap().to_string();
                inside.insert(c.clone());
                next.push(c);
            }
        }
        let outside: Vec<&Value> = nodes
            .iter()
            .filter(|(k, n)| {
                ["TextInput", "ListBoxOption", "Button"]
                    .contains(&n["aria"]["role"].as_str().unwrap_or(""))
                    && !inside.contains(*k)
            })
            .map(|(_, n)| &n["aria"])
            .collect();
        assert!(
            outside.is_empty(),
            "outside the palette's modal dialog: {outside:?}"
        );
        view.update_in(vcx, |v, window, cx| v.close(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            dialogs(vcx),
            Vec::<bool>::new(),
            "a dialog stayed after it closed"
        );
    }

    #[gpui_kit::test]
    fn enter_opens_the_row_drawn_when_the_rows_shrink(cx: &mut gpui_kit::TestAppContext) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| PaletteView::new(s, window, cx));
        view.update_in(vcx, |v, window, cx| v.open(window, cx));
        vcx.run_until_parked();
        let rows = view.read_with(vcx, |v, _| v.entries.len());
        assert!(rows > 0);
        // The highlight was on a row a search answer has since taken away.
        stores.palette.update(vcx, |p, _| p.index = rows + 5);
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.run_until_parked();
        assert_eq!(stores.palette.read_with(vcx, |p, _| p.index), rows - 1);
    }
}
