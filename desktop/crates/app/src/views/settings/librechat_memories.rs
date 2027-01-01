//! Settings › Personalization for a LibreChat account in charge of the
//! chats: its memories, as the phone's Personalization page shows them
//! (`librechat.memories.*`). The assistant's use of them on or off (when
//! the role may opt out), each memory's key and value with Edit… and
//! Delete…, how much of the server's token budget they use, and Add
//! Memory…. Keys take lowercase letters and underscores, as LibreChat
//! requires; a refusal (a key taken, the budget full) shows in the server's
//! words.

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Switch};
use conduit_components::views::settings::settings_section;
use conduit_daemon::RpcError;
use conduit_protocol::{
    LibreChatMemories, LibreChatMemoryDto, LibreChatMemoryEdit, LibreChatMemoryRef,
    LibreChatMemoryToggle, NoParams, methods,
};
use gpui_kit::component::input::{InputState, Textarea, TextareaState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, AsyncWindowContext, Context, ElementId, Entity, Role, SharedString,
    WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::leaving::Leaving;
use crate::stores::pressed::Pressed;
use crate::stores::rpc::{Rpc, was_written};
use crate::views::chat::error_words::refusal_text;
use crate::views::forms;
use crate::views::not_loaded::{Unread, unread_section};

use super::controls;

/// The one switch there is, in [`Pressed`].
const OWN: &str = "memories";

/// A memory being written: a new one (`original` None) or an edit of the
/// memory `original` names.
pub struct LibreChatMemoryEditor {
    /// Which editor this is: a Save's answer goes only to the editor that
    /// sent it, never to one opened since.
    id: u64,
    pub original: Option<String>,
    pub saving: bool,
    /// What the server said when it refused, or a plain failure.
    pub error: Option<String>,
}

/// The LibreChat half of the Personalization pane.
pub struct LibreChatMemoriesView {
    stores: Stores,
    rpc: Rpc,
    pub memories: Option<LibreChatMemories>,
    pub key: Entity<InputState>,
    pub value: Entity<TextareaState>,
    pub editor: Option<LibreChatMemoryEditor>,
    /// Editors opened so far (each takes the next id).
    editors: u64,
    pub busy: bool,
    pub failed: bool,
    unread: Option<Unread>,
    pressed: Pressed,
    leaving: Leaving<LibreChatMemoryDto>,
    /// Why the switch went back, or a deleted memory came back.
    refused: Option<String>,
    /// What is said of a memory that could not be deleted.
    not_deleted: Option<String>,
}

impl LibreChatMemoriesView {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let rpc = stores.connection.read(cx).rpc();
        let l10n = cx.l10n().clone();
        let key = forms::input(l10n.libre_chat_memory_key_hint(), false, window, cx);
        let value = cx.new(|cx| {
            TextareaState::new(window, cx)
                .auto_grow(2, 8)
                .placeholder(l10n.memory_hint())
        });
        cx.observe(&value, |_, _, cx| cx.notify()).detach();
        let mut this = Self {
            stores,
            rpc,
            memories: None,
            key,
            value,
            editor: None,
            editors: 0,
            busy: false,
            failed: false,
            unread: None,
            pressed: Pressed::default(),
            leaving: Leaving::default(),
            refused: None,
            not_deleted: None,
        };
        this.refresh(window, cx);
        this
    }

    pub fn refresh(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.unread = self.unread.map(|_| Unread::AskedAgain);
        let call = self.rpc.call::<methods::LibrechatMemoriesList>(&NoParams);
        self.run(call, None, window, cx);
    }

    /// Runs a `librechat.memories.*` call and shows the list it answers.
    /// `saved` is an editor's Save: that editor's id, with what it sent.
    /// The editor closes only while it still holds that, so words typed
    /// meanwhile stay; another editor is never touched.
    fn run(
        &mut self,
        call: impl std::future::Future<Output = Result<LibreChatMemories, RpcError>> + 'static,
        saved: Option<(u64, LibreChatMemoryEdit)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let closes_editor = saved.is_some();
        self.busy = true;
        self.failed = false;
        if closes_editor && let Some(e) = self.editor.as_mut() {
            e.saving = true;
            e.error = None;
        }
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.busy = false;
                    let result = match result {
                        Err(e) if was_written(&e) => Ok(None),
                        result => result.map(Some),
                    };
                    match result {
                        Ok(list) => {
                            s.take(list);
                            if let Some((id, sent)) = &saved {
                                if s.holds(*id, sent, cx) {
                                    s.editor = None;
                                } else if let Some(e) = s.editor.as_mut().filter(|e| e.id == *id) {
                                    // The memory is saved under the key sent
                                    // (made, or renamed): this editor's next
                                    // Save updates it there.
                                    e.original = Some(sent.key.clone());
                                    e.saving = false;
                                }
                            }
                        }
                        Err(e) => {
                            log::warn!("librechat.memories: {e}");
                            let sender = saved.as_ref().map(|(id, _)| *id);
                            match s.editor.as_mut() {
                                Some(editor) if Some(editor.id) == sender => {
                                    editor.saving = false;
                                    let l10n = cx.l10n().clone();
                                    editor.error =
                                        Some(refusal_text(l10n.artifact_save_failed(), &e, &l10n));
                                }
                                _ => s.failed = true,
                            }
                            if s.memories.is_none() {
                                s.unread = Some(Unread::Failed);
                            }
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// The list a call answered, or none where a change was made and it could not be
    /// read after it.
    fn take(&mut self, mut list: Option<LibreChatMemories>) {
        if let Some(list) = &mut list {
            list.enabled = self.pressed.shown(OWN, list.enabled);
            self.leaving.hide(&mut list.memories, |m| &m.key);
        }
        self.unread = list.is_none().then_some(Unread::Failed);
        self.memories = list;
    }

    /// Turns the assistant's use of them on or off: shown at once, and as it was again
    /// where that is refused, with the reason.
    pub fn set_enabled(&mut self, on: bool, cx: &mut Context<Self>) {
        let number = self.pressed.press(OWN, on, !on);
        self.refused = None;
        self.show_enabled(on, cx);
        let call = self
            .rpc
            .call::<methods::LibrechatMemoriesSetEnabled>(&LibreChatMemoryToggle { enabled: on });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // An older press's answer, too, says where the server is.
                if let Ok(list) = &result {
                    s.pressed.confirmed(OWN, number, list.enabled);
                }
                let Some(said) = s.pressed.answered(OWN, number) else {
                    return;
                };
                match result {
                    Ok(list) => s.take(Some(list)),
                    Err(e) if was_written(&e) => s.take(None),
                    Err(e) => {
                        log::warn!("librechat.memories.setEnabled: {e}");
                        let l10n = cx.l10n().clone();
                        s.refused = Some(refusal_text(l10n.artifact_save_failed(), &e, &l10n));
                        s.show_enabled(said, cx);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn show_enabled(&mut self, on: bool, cx: &mut Context<Self>) {
        if let Some(list) = &mut self.memories {
            list.enabled = on;
        }
        cx.notify();
    }

    /// Editor `id` is open and still holds `sent`: the key and value sent.
    fn holds(&self, id: u64, sent: &LibreChatMemoryEdit, cx: &App) -> bool {
        self.editor.as_ref().is_some_and(|e| e.id == id)
            && forms::text(&self.key, cx) == sent.key
            && self.value.read(cx).value().trim() == sent.value
    }

    /// Add Memory… (none) or Edit… on one.
    pub fn open_editor(
        &mut self,
        memory: Option<&LibreChatMemoryDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.editors += 1;
        self.editor = Some(LibreChatMemoryEditor {
            id: self.editors,
            original: memory.map(|m| m.key.clone()),
            saving: false,
            error: None,
        });
        let key = memory.map(|m| m.key.clone()).unwrap_or_default();
        let value = memory.map(|m| m.value.clone()).unwrap_or_default();
        self.key.update(cx, |s, cx| s.set_value(key, window, cx));
        self.value
            .update(cx, |s, cx| s.set_value(value, window, cx));
        let field = gpui_kit::Focusable::focus_handle(self.key.read(cx), cx);
        window.focus(&field, cx);
        cx.notify();
    }

    pub fn save(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(editor) = self.editor.as_mut() else {
            return;
        };
        let id = editor.id;
        let key = forms::text(&self.key, cx);
        let value = self.value.read(cx).value().trim().to_string();
        if key.is_empty() {
            editor.error = Some(cx.l10n().libre_chat_memory_key_required());
            cx.notify();
            return;
        }
        if value.is_empty() {
            return;
        }
        let edit = LibreChatMemoryEdit {
            original_key: editor.original.clone(),
            key,
            value,
        };
        let call = self.rpc.call::<methods::LibrechatMemoriesSave>(&edit);
        self.run(call, Some((id, edit)), window, cx);
    }

    /// Delete…: asks with a sheet, as the phone does.
    pub fn delete(&mut self, key: String, window: &mut Window, cx: &mut Context<Self>) {
        let l10n = cx.l10n().clone();
        let spec = SheetSpec::new(
            l10n.delete_memory(),
            l10n.delete_memory_confirm(),
            l10n.delete(),
            l10n.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                if !ask.await {
                    return;
                }
                let _ = this.update(cx, |s, cx| s.send_delete(key, cx));
            },
        )
        .detach();
    }

    /// What went wrong with the memories, else how much of the server's budget they use.
    fn footer(&self, list: &LibreChatMemories, l10n: &L10n) -> String {
        if self.failed {
            l10n.desktop_action_failed()
        } else if let Some(said) = &self.not_deleted {
            said.clone()
        } else if let Some(limit) = list.token_limit {
            l10n.libre_chat_memory_usage(list.total_tokens, limit)
        } else {
            l10n.manage_memories_description()
        }
    }

    /// Gone at once, and back in its place where that is refused, with the reason.
    fn send_delete(&mut self, key: String, cx: &mut Context<Self>) {
        if !self.leaving.leave(&key) {
            return;
        }
        self.not_deleted = None;
        if let Some(list) = &mut self.memories {
            self.leaving.hide(&mut list.memories, |m| &m.key);
        }
        if (self.editor.as_ref()).is_some_and(|e| e.original.as_ref() == Some(&key)) {
            self.editor = None;
        }
        cx.notify();
        let sent = LibreChatMemoryRef { key: key.clone() };
        let call = (self.rpc).call::<methods::LibrechatMemoriesDelete>(&sent);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match result {
                    Ok(list) => {
                        s.leaving.gone(&key);
                        s.take(Some(list));
                    }
                    Err(e) if was_written(&e) => {
                        s.leaving.gone(&key);
                        s.take(None);
                    }
                    Err(e) => {
                        log::warn!("librechat.memories.delete: {e}");
                        match &mut s.memories {
                            Some(list) => {
                                s.leaving.back(&key, &mut list.memories, |m| &m.key);
                            }
                            None => {
                                s.leaving.gone(&key);
                            }
                        }
                        let l10n = cx.l10n().clone();
                        let sentence = l10n.delete_refused(&key);
                        let why = refusal_text(sentence.clone(), &e, &l10n);
                        // A reason of the server's own takes the sentence's place.
                        s.not_deleted = Some(if why.starts_with(&sentence) {
                            why
                        } else {
                            format!("{sentence}\n{why}")
                        });
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn editor_group(
        &self,
        editor: &LibreChatMemoryEditor,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let view = cx.entity().downgrade();
        let rows = vec![
            forms::field(
                l10n.libre_chat_memory_key_label(),
                &self.key,
                None,
                None,
                window,
                cx,
            )
            .into_any_element(),
            div()
                .p(px(12.))
                .child(Textarea::new(&self.value))
                .into_any_element(),
        ];
        let footer = editor
            .error
            .clone()
            .unwrap_or_else(|| l10n.memory_editor_description());
        let can_save = !self.value.read(cx).value().trim().is_empty() && !editor.saving;
        div()
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(settings_section(
                if editor.original.is_some() {
                    l10n.edit_memory()
                } else {
                    l10n.add_memory()
                },
                Some(footer.into()),
                rows,
                cx,
            ))
            .child(controls::buttons(vec![
                Button::new("librechat-memory-cancel", l10n.cancel())
                    .on_click(Rc::new({
                        let view = view.clone();
                        move |_, _, cx| {
                            let _ = view.update(cx, |v, cx| {
                                v.editor = None;
                                cx.notify();
                            });
                        }
                    }))
                    .into_any_element(),
                Button::new("librechat-memory-save", l10n.save())
                    .primary()
                    .disabled(!can_save)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.save(window, cx));
                    }))
                    .into_any_element(),
            ]))
            .into_any_element()
    }
}

impl Render for LibreChatMemoriesView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let Some(list) = self.memories.clone() else {
            let Some(unread) = self.unread else {
                return div().into_any_element();
            };
            let view = cx.entity().downgrade();
            return unread_section(
                "librechat-memories-retry",
                l10n.manage_memories(),
                l10n.desktop_action_failed(),
                unread,
                Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.refresh(window, cx));
                }),
                cx,
            );
        };
        let view = cx.entity().downgrade();
        let mut out: Vec<AnyElement> = vec![];
        if list.can_opt_out {
            let enabled = list.enabled;
            let toggle = Switch::new("librechat-memory-enabled", l10n.memory_title(), enabled)
                .on_click(Rc::new({
                    let view = view.clone();
                    move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| v.set_enabled(!enabled, cx));
                    }
                }));
            out.push(
                settings_section(
                    SharedString::default(),
                    Some(
                        match &self.refused {
                            Some(refused) => refused.clone(),
                            None if enabled => l10n.memory_enabled_description(),
                            None => l10n.memory_disabled_description(),
                        }
                        .into(),
                    ),
                    vec![
                        settings_row(Some(IconName::Brain), l10n.memory_title(), None, toggle, cx)
                            .into_any_element(),
                    ],
                    cx,
                )
                .into_any_element(),
            );
        }
        let mut rows = vec![];
        for (i, m) in list.memories.iter().enumerate() {
            let mut buttons = div()
                .id(("librechat-memory", i))
                .role(Role::Group)
                .aria_label(format!("{}: {}", m.key, m.value))
                .flex()
                .gap(px(6.));
            if list.can_update {
                let memory = m.clone();
                buttons = buttons.child(
                    Button::new(
                        ElementId::NamedInteger("librechat-memory-edit".into(), i as u64),
                        l10n.desktop_edit_ellipsis(),
                    )
                    .disabled(self.busy)
                    .on_click(Rc::new({
                        let view = view.clone();
                        move |_, window, cx| {
                            let memory = memory.clone();
                            let _ =
                                view.update(cx, |v, cx| v.open_editor(Some(&memory), window, cx));
                        }
                    })),
                );
            }
            let key = m.key.clone();
            buttons = buttons.child(
                Button::new(
                    ElementId::NamedInteger("librechat-memory-delete".into(), i as u64),
                    l10n.desktop_delete_ellipsis(),
                )
                .ghost()
                .disabled(self.busy || !list.can_update)
                .on_click(Rc::new({
                    let view = view.clone();
                    move |_, window, cx| {
                        let key = key.clone();
                        let _ = view.update(cx, |v, cx| v.delete(key, window, cx));
                    }
                })),
            );
            rows.push(
                settings_row(
                    None,
                    m.key.clone(),
                    Some(m.value.clone().into()),
                    buttons,
                    cx,
                )
                .into_any_element(),
            );
        }
        if rows.is_empty() {
            rows.push(
                div()
                    .px(px(12.))
                    .py(px(12.))
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.text_subtle)
                    .child(SharedString::from(l10n.no_memories_saved()))
                    .into_any_element(),
            );
        }
        let footer = self.footer(&list, &l10n);
        let mut buttons = vec![];
        if list.can_create {
            buttons.push(
                Button::new("librechat-memory-add", l10n.desktop_add_memory_ellipsis())
                    .disabled(
                        self.busy || self.editor.as_ref().is_some_and(|e| e.original.is_none()),
                    )
                    .on_click(Rc::new({
                        let view = view.clone();
                        move |_, window, cx| {
                            let _ = view.update(cx, |v, cx| v.open_editor(None, window, cx));
                        }
                    }))
                    .into_any_element(),
            );
        }
        out.push(
            div()
                .flex()
                .flex_col()
                .gap(px(10.))
                .child(settings_section(
                    l10n.manage_memories(),
                    Some(footer.into()),
                    rows,
                    cx,
                ))
                .child(controls::buttons(buttons))
                .into_any_element(),
        );
        if let Some(editor) = &self.editor {
            out.push(self.editor_group(editor, &l10n, window, cx));
        }
        div()
            .id("librechat-memories")
            .flex()
            .flex_col()
            .gap(px(22.))
            .children(out)
            .into_any_element()
    }
}

/// Whether `app`'s session shows LibreChat's memories: a LibreChat account
/// in charge whose role may read them.
pub fn shown(stores: &Stores, cx: &App) -> bool {
    stores
        .session
        .read(cx)
        .capabilities()
        .libre_chat
        .is_some_and(|f| f.memories)
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{LibreChatMemories, methods};
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn stores_of(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Stores {
        let scratch = crate::temp_dir_kept_for_test();
        cx.update(|cx| Stores::for_test(daemon.rpc(), &scratch, cx))
    }

    #[gpui_kit::test]
    fn memories_that_could_not_be_read_say_so_and_are_read_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::LibrechatMemoriesList>(Err(RpcError::new(
            conduit_daemon::protocol::ErrorCode::ConnectionFailed,
        )));
        daemon.returns::<methods::LibrechatMemoriesList>(LibreChatMemories::default());
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        let retry = vcx
            .debug_bounds("librechat-memories-retry")
            .expect("Try Again");
        vcx.simulate_click(retry.center(), Default::default());
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("librechat-memories-retry").is_none());
        view.read_with(vcx, |v, _| assert!(v.memories.is_some()));
    }

    /// A Save the server took, whose list then couldn't be read, is no failed one:
    /// its editor closes, and the list says so itself.
    #[gpui_kit::test]
    fn a_memory_saved_without_its_list_is_not_saved_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::LibrechatMemoriesList>(LibreChatMemories::default());
        let mut written = RpcError::new(conduit_daemon::protocol::ErrorCode::ServerError);
        written.args.insert("written".into(), "true".into());
        daemon.once::<methods::LibrechatMemoriesSave>(Err(written));
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            v.open_editor(None, window, cx);
            v.key
                .update(cx, |s, cx| s.set_value("trail_notes", window, cx));
            v.value
                .update(cx, |s, cx| s.set_value("Ridge loop", window, cx));
            v.save(window, cx);
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            assert!(v.editor.is_none(), "the editor offers it again");
            assert!(!v.failed);
        });
        assert!(vcx.debug_bounds("librechat-memories-retry").is_some());
    }

    /// The switch goes over with the press, over a list from before it too, and back with
    /// the server's reason.
    #[gpui_kit::test]
    fn the_switch_goes_over_with_the_press(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |enabled: bool| LibreChatMemories {
            enabled,
            can_opt_out: true,
            ..Default::default()
        };
        daemon.returns::<methods::LibrechatMemoriesList>(list(true));
        daemon.returns::<methods::LibrechatMemoriesSetEnabled>(list(false));
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |v, _| v.memories.as_ref().map(|m| m.enabled))
        };
        let press = |on: bool, vcx: &mut gpui_kit::VisualTestContext| {
            view.update(vcx, |v, cx| v.set_enabled(on, cx));
        };
        assert_eq!(shown(vcx), Some(true));
        let held = daemon.hold::<methods::LibrechatMemoriesSetEnabled>();
        press(false, vcx);
        press(true, vcx);
        press(false, vcx);
        assert_eq!(shown(vcx), Some(false));
        view.update_in(vcx, |v, window, cx| v.refresh(window, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some(false), "a list from before it");
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some(false));

        let mut refused = RpcError::new(conduit_daemon::protocol::ErrorCode::ServerError);
        refused.args.insert("name".into(), "LibreChat".into());
        refused
            .args
            .insert("detail".into(), "Not for this role.".into());
        daemon.once::<methods::LibrechatMemoriesSetEnabled>(Err(refused));
        press(true, vcx);
        assert_eq!(shown(vcx), Some(true));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some(false));
        view.read_with(vcx, |v, _| {
            let refused = v.refused.as_deref().unwrap_or_default();
            assert!(refused.contains("Not for this role."), "{refused}");
        });

        // On is taken and the off after it refused: it is on.
        daemon.once::<methods::LibrechatMemoriesSetEnabled>(Ok(list(true)));
        daemon.once::<methods::LibrechatMemoriesSetEnabled>(Err(RpcError::new(
            conduit_daemon::protocol::ErrorCode::ServerError,
        )));
        press(true, vcx);
        press(false, vcx);
        assert_eq!(shown(vcx), Some(false));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), Some(true));
    }

    /// Words typed while a Save is out stay: the answer closes the editor
    /// only when it still holds what was sent.
    #[gpui_kit::test]
    fn words_typed_while_a_memory_saves_stay(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::LibrechatMemoriesList>(LibreChatMemories::default());
        daemon.returns::<methods::LibrechatMemoriesSave>(LibreChatMemories::default());
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        let held = daemon.hold::<methods::LibrechatMemoriesSave>();
        view.update_in(vcx, |v, window, cx| {
            v.open_editor(None, window, cx);
            v.key
                .update(cx, |s, cx| s.set_value("trail_notes", window, cx));
            v.value
                .update(cx, |s, cx| s.set_value("Ridge loop", window, cx));
            v.save(window, cx);
            v.value.update(cx, |s, cx| {
                s.set_value("Ridge loop, then the lake", window, cx)
            });
        });
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |v, cx| {
            assert!(v.editor.is_some(), "the editor closed over the newer words");
            assert_eq!(v.value.read(cx).value(), "Ridge loop, then the lake");
            assert!(!v.editor.as_ref().unwrap().saving, "Save stays busy");
        });
        // Saved again: the memory made by the first Save is updated, not
        // made a second time.
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        let sent = |daemon: &FakeDaemon| {
            daemon
                .calls::<methods::LibrechatMemoriesSave>()
                .last()
                .map(|p| p["originalKey"].clone())
        };
        assert_eq!(
            sent(&daemon),
            Some(serde_json::json!("trail_notes")),
            "the second Save made the memory again"
        );

        // A rename with words typed while it saves: the next Save goes to
        // the new key.
        let held = daemon.hold::<methods::LibrechatMemoriesSave>();
        view.update_in(vcx, |v, window, cx| {
            let memory = LibreChatMemoryDto {
                key: "old_key".into(),
                value: "Lake loop".into(),
                token_count: 2,
                updated_ms: None,
            };
            v.open_editor(Some(&memory), window, cx);
            v.key
                .update(cx, |s, cx| s.set_value("lake_notes", window, cx));
            v.save(window, cx);
            v.value
                .update(cx, |s, cx| s.set_value("Lake loop, twice", window, cx));
        });
        held.release();
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            sent(&daemon),
            Some(serde_json::json!("lake_notes")),
            "the next Save went to the old key"
        );

        // A new memory's Save (A) is out; the opt-out switch answers
        // meanwhile; Cancel, Add Memory… (B), and B's own Save goes out too.
        // A's answer leaves B a new memory, still saving, with no error.
        daemon.returns::<methods::LibrechatMemoriesSetEnabled>(LibreChatMemories::default());
        let held = daemon.hold::<methods::LibrechatMemoriesSave>();
        view.update_in(vcx, |v, window, cx| {
            v.open_editor(None, window, cx);
            v.key
                .update(cx, |s, cx| s.set_value("camp_notes", window, cx));
            v.value
                .update(cx, |s, cx| s.set_value("Tent by the lake", window, cx));
            v.save(window, cx);
            v.set_enabled(false, cx);
        });
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| {
            // Cancel, then Add Memory… again.
            v.editor = None;
            v.open_editor(None, window, cx);
            v.key
                .update(cx, |s, cx| s.set_value("gear_notes", window, cx));
            v.value
                .update(cx, |s, cx| s.set_value("Stove and fuel", window, cx));
            v.save(window, cx);
        });
        held.release_one();
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| {
            let b = v.editor.as_ref().expect("the new editor closed");
            assert_eq!(
                b.original, None,
                "the new editor took the first memory's key"
            );
            assert!(b.saving, "the new editor's Save no longer shows as out");
            assert_eq!(b.error, None);
        });
        held.release();
        vcx.run_until_parked();
        assert_eq!(
            sent(&daemon),
            Some(serde_json::Value::Null),
            "the new memory's Save went to the closed editor's memory"
        );
    }

    /// A memory deleted is gone at the press, over a list read meanwhile too, and back in
    /// its place, with the reason, where that is refused.
    #[gpui_kit::test]
    fn a_memory_deleted_is_gone_at_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |keys: &[&str]| LibreChatMemories {
            memories: (keys.iter())
                .map(|key| serde_json::from_value(serde_json::json!({"key": key, "value": "x"})))
                .collect::<Result<_, _>>()
                .unwrap(),
            ..Default::default()
        };
        daemon.returns::<methods::LibrechatMemoriesList>(list(&["home", "work"]));
        let mut error = RpcError::new(conduit_daemon::protocol::ErrorCode::ServerError);
        for (key, value) in [("name", "LibreChat"), ("failure", "unreachable")] {
            error.args.insert(key.into(), value.into());
        }
        daemon.once::<methods::LibrechatMemoriesDelete>(Err(error));
        daemon.once::<methods::LibrechatMemoriesDelete>(Ok(list(&["work"])));
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |v, _| {
                let keys = (v.memories.iter().flat_map(|m| &m.memories)).map(|m| m.key.clone());
                keys.collect::<Vec<_>>().join(" ")
            })
        };
        let held = daemon.hold::<methods::LibrechatMemoriesDelete>();
        view.update(vcx, |v, cx| v.send_delete("home".into(), cx));
        assert_eq!(shown(vcx), "work");
        view.update_in(vcx, |v, window, cx| v.refresh(window, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "work", "a list from before it");
        held.release_one();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "home work", "refused");
        // Also for who may not turn them off.
        view.read_with(vcx, |v, _| {
            let said = v.footer(v.memories.as_ref().unwrap(), &L10n::new("en"));
            let lines: Vec<_> = said.lines().collect();
            assert!(lines.len() == 2 && lines[0].contains("home"), "{said}");
        });

        view.update(vcx, |v, cx| v.send_delete("home".into(), cx));
        drop(held);
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "work");
        view.read_with(vcx, |v, _| assert!(v.not_deleted.is_none()));
    }

    /// The question before a memory is deleted is one account's: LibreChat's next one
    /// can have a memory of the same name.
    #[gpui_kit::test]
    fn a_memory_is_deleted_for_the_account_that_was_asked(cx: &mut TestAppContext) {
        use crate::views::sheet::bench::{bench, libre_chat, wrongly_asked};
        let mut wrong = vec![];
        for next in [None, Some(libre_chat("m"))] {
            let (daemon, stores, vcx) = bench(cx);
            daemon.on::<methods::LibrechatMemoriesList>(|_| {
                Ok(serde_json::json!({"enabled": true, "memories": [
                    {"key": "trail_notes", "value": "Ridge loop"},
                ]}))
            });
            (stores.accounts).update(vcx, |a, cx| a.adopt(libre_chat("l"), cx));
            let s = stores.clone();
            let view =
                vcx.update(|window, cx| cx.new(|cx| LibreChatMemoriesView::new(s, window, cx)));
            vcx.run_until_parked();
            let sent = || daemon.calls::<methods::LibrechatMemoriesDelete>().len();
            wrong.extend(wrongly_asked(&stores, next, sent, vcx, |vcx| {
                view.update_in(vcx, |v, window, cx| {
                    v.delete("trail_notes".into(), window, cx)
                })
            }));
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
    }
}
