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
    pub original: Option<String>,
    /// What the server said when it refused, or a plain failure, and which of these
    /// it is: the same words can come again.
    pub error: Option<(String, u64)>,
}

/// The LibreChat half of the Personalization pane.
pub struct LibreChatMemoriesView {
    stores: Stores,
    rpc: Rpc,
    pub memories: Option<LibreChatMemories>,
    pub key: Entity<InputState>,
    pub value: Entity<TextareaState>,
    pub editor: Option<LibreChatMemoryEditor>,
    /// The memories as last read.
    said: Option<LibreChatMemories>,
    /// Those being saved, by the number of their Save: shown over every list that
    /// comes meanwhile.
    saving: Vec<(u64, LibreChatMemoryEdit)>,
    saves: u64,
    /// How often an editor has been told why it wasn't saved.
    errors: u64,
    /// Refused while another editor was open: each is opened after it, with why.
    unsaved: Vec<(LibreChatMemoryEdit, String)>,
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
            said: None,
            saving: vec![],
            saves: 0,
            errors: 0,
            unsaved: vec![],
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
        self.run(call, window, cx);
    }

    /// Runs a `librechat.memories.*` call and shows the list it answers.
    fn run(
        &mut self,
        call: impl std::future::Future<Output = Result<LibreChatMemories, RpcError>> + 'static,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.busy = true;
        self.failed = false;
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.busy = false;
                    match result {
                        Ok(list) => s.take(Some(list)),
                        Err(e) if was_written(&e) => s.take(None),
                        Err(e) => {
                            log::warn!("librechat.memories: {e}");
                            s.failed = true;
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
    fn take(&mut self, list: Option<LibreChatMemories>) {
        self.failed = false;
        self.said = list;
        self.show_said();
    }

    /// The memories as last read, with what was asked for since.
    fn show_said(&mut self) {
        let mut list = self.said.clone();
        if let Some(list) = &mut list {
            for (_, edit) in &self.saving {
                lay_over(&mut list.memories, edit);
            }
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

    /// Add Memory… (none) or Edit… on one.
    pub fn open_editor(
        &mut self,
        memory: Option<&LibreChatMemoryDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.editor = Some(LibreChatMemoryEditor {
            original: memory.map(|m| m.key.clone()),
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
        let key = forms::text(&self.key, cx);
        let value = self.value.read(cx).value().trim().to_string();
        if key.is_empty() {
            self.errors += 1;
            editor.error = Some((cx.l10n().libre_chat_memory_key_required(), self.errors));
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
        self.send_save(edit, window, cx);
    }

    /// Shown in the list at once, the editor gone. Refused, the list is as it was, and
    /// the editor is there again with what was typed and the reason.
    fn send_save(
        &mut self,
        edit: LibreChatMemoryEdit,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let call = self.rpc.call::<methods::LibrechatMemoriesSave>(&edit);
        self.saves += 1;
        let number = self.saves;
        if let Some(list) = &mut self.memories {
            lay_over(&mut list.memories, &edit);
        }
        self.saving.push((number, edit.clone()));
        self.editor = None;
        self.open_unsaved(window, cx);
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    s.saving.retain(|(n, _)| *n != number);
                    match result {
                        Ok(list) => s.take(Some(list)),
                        Err(e) if was_written(&e) => s.take(None),
                        Err(e) => {
                            log::warn!("librechat.memories.save: {e}");
                            if s.said.is_some() {
                                s.show_said();
                            }
                            let l10n = cx.l10n().clone();
                            let why = refusal_text(l10n.artifact_save_failed(), &e, &l10n);
                            s.unsaved.push((edit, why));
                            s.open_unsaved(window, cx);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Opens the editor with what was refused, unless one is open.
    fn open_unsaved(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.editor.is_some() || self.unsaved.is_empty() {
            return;
        }
        let (edit, why) = self.unsaved.remove(0);
        let memory = LibreChatMemoryDto {
            key: edit.key,
            value: edit.value,
            token_count: 0,
            updated_ms: None,
        };
        self.open_editor(Some(&memory), window, cx);
        // A memory that is gone by now can still be one of its own.
        let original = edit.original_key.filter(|key| {
            (self.memories.iter().flat_map(|list| &list.memories)).any(|memory| memory.key == *key)
        });
        self.errors += 1;
        self.editor = Some(LibreChatMemoryEditor {
            original,
            error: Some((why, self.errors)),
        });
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
        let error = (editor.error.clone()).map(|(why, number)| {
            forms::form_error_answered("librechat-memory-error", why, number, cx)
        });
        let can_save = !self.value.read(cx).value().trim().is_empty();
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
                Some(l10n.memory_editor_description().into()),
                rows,
                cx,
            ))
            .children(error)
            .child(controls::buttons(vec![
                Button::new("librechat-memory-cancel", l10n.cancel())
                    .on_click(Rc::new({
                        let view = view.clone();
                        move |_, window, cx| {
                            let _ = view.update(cx, |v, cx| {
                                v.editor = None;
                                v.open_unsaved(window, cx);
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

/// `memories` once `edit` is saved: on top, as the server lists them. As they are where
/// it would be refused, for a key that is taken or a memory that is gone.
fn lay_over(memories: &mut Vec<LibreChatMemoryDto>, edit: &LibreChatMemoryEdit) {
    let at = (edit.original_key.as_ref())
        .and_then(|key| memories.iter().position(|memory| memory.key == *key));
    let taken = (memories.iter().enumerate())
        .any(|(index, memory)| memory.key == edit.key && Some(index) != at);
    if taken || edit.original_key.is_some() && at.is_none() {
        return;
    }
    let edited = at.map(|at| memories.remove(at));
    memories.insert(
        0,
        LibreChatMemoryDto {
            key: edit.key.clone(),
            value: edit.value.clone(),
            token_count: edited.as_ref().map_or(0, |memory| memory.token_count),
            updated_ms: edited.and_then(|memory| memory.updated_ms),
        },
    );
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

    /// A memory saved is in the list at the press, over one read meanwhile too, and its
    /// editor is gone. Refused, both are as they were, with the reason; while another
    /// editor is open, that one first.
    #[gpui_kit::test]
    fn a_memory_saved_shows_at_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |rows: &[(&str, &str)]| LibreChatMemories {
            memories: (rows.iter())
                .map(|(key, value)| {
                    serde_json::from_value(serde_json::json!({"key": key, "value": value}))
                })
                .collect::<Result<_, _>>()
                .unwrap(),
            ..Default::default()
        };
        daemon.returns::<methods::LibrechatMemoriesList>(list(&[("home", "x"), ("work", "y")]));
        let refused = || RpcError::new(conduit_daemon::protocol::ErrorCode::ServerError);
        daemon.once::<methods::LibrechatMemoriesSave>(Err(refused()));
        daemon.once::<methods::LibrechatMemoriesSave>(Ok(list(&[("job", "z"), ("home", "x")])));
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |v, _| {
                let rows = (v.memories.iter().flat_map(|m| &m.memories))
                    .map(|m| format!("{}={}", m.key, m.value));
                rows.collect::<Vec<_>>().join(" ")
            })
        };
        let types = |key: &str, value: &str, vcx: &mut gpui_kit::VisualTestContext| {
            view.update_in(vcx, |v, window, cx| {
                v.key.update(cx, |s, cx| s.set_value(key, window, cx));
                v.value.update(cx, |s, cx| s.set_value(value, window, cx));
                v.save(window, cx);
            });
        };
        let held = daemon.hold::<methods::LibrechatMemoriesSave>();
        view.update_in(vcx, |v, window, cx| {
            let work = v.memories.as_ref().unwrap().memories[1].clone();
            v.open_editor(Some(&work), window, cx);
        });
        types("job", "z", vcx);
        assert_eq!(shown(vcx), "job=z home=x");
        view.update_in(vcx, |v, window, cx| {
            assert!(v.editor.is_none());
            v.refresh(window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "job=z home=x", "a list from before it");
        view.update_in(vcx, |v, window, cx| v.open_editor(None, window, cx));
        held.release_one();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "home=x work=y", "refused");
        view.read_with(vcx, |v, _| {
            let open = v.editor.as_ref().expect("the other editor");
            assert_eq!((&open.original, &open.error), (&None, &None));
        });

        // A key that is taken isn't shown. That editor gone, the refused one is there.
        types("home", "again", vcx);
        assert_eq!(shown(vcx), "home=x work=y");
        view.read_with(vcx, |v, cx| {
            let open = v.editor.as_ref().expect("the refused one");
            assert_eq!(open.original.as_deref(), Some("work"));
            assert!(open.error.is_some());
            assert_eq!(forms::text(&v.key, cx), "job");
            assert_eq!(v.value.read(cx).value(), "z");
        });
        drop(held);
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("librechat-memory-error").is_some());
    }

    /// The list can't be read again, which is said under it. Not any more once a memory
    /// was saved, whose answer has the list; still where that is refused.
    #[gpui_kit::test]
    fn a_failed_read_is_said_until_a_list_has_come(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let refused = || RpcError::new(conduit_daemon::protocol::ErrorCode::ServerError);
        daemon.once::<methods::LibrechatMemoriesList>(Ok(LibreChatMemories::default()));
        daemon.once::<methods::LibrechatMemoriesList>(Err(refused()));
        daemon.once::<methods::LibrechatMemoriesSave>(Err(refused()));
        daemon.once::<methods::LibrechatMemoriesSave>(Ok(LibreChatMemories::default()));
        cx.update(crate::views::test_globals);
        let stores = stores_of(&daemon, cx);
        let (view, vcx) =
            cx.add_window_view(move |window, cx| LibreChatMemoriesView::new(stores, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.refresh(window, cx));
        vcx.run_until_parked();
        for (saved, said) in [(false, true), (true, false)] {
            view.update_in(vcx, |v, window, cx| {
                v.open_editor(None, window, cx);
                v.key.update(cx, |s, cx| s.set_value("home", window, cx));
                v.value.update(cx, |s, cx| s.set_value("x", window, cx));
                v.save(window, cx);
            });
            vcx.run_until_parked();
            view.update(vcx, |v, cx| {
                let l10n = cx.l10n().clone();
                let footer = v.footer(v.memories.as_ref().expect("the list"), &l10n);
                let failed = footer == l10n.desktop_action_failed();
                assert_eq!(failed, said, "saved: {saved}");
            });
        }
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
