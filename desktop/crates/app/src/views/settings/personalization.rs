//! Settings › Personalization, the phone's page: the model new chats start
//! with (or the server's), OpenRouter's image model, and for an Open WebUI
//! account "Your system prompt" and Memory (on or off, and the memories
//! themselves: add, edit, delete, clear all; type and path with Advanced).
//! With a LibreChat account in charge, its memories instead
//! ([`super::librechat_memories`]).

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Segment, Segmented, Switch};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{
    AccountSettingsDto, AppSettingsPatch, Event, MemoryDto, MemoryEdit, MemoryList, ModelList,
    NoParams, events, methods,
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
use crate::stores::connection::ConnectionEvent;
use crate::stores::memories::{Reading, Refused};
use crate::stores::prompts::{AnotherPerson, PromptAnswered, PromptOf};
use crate::stores::session::SessionEvent;
use crate::stores::unsaved::{self, Typist, goes_with, is_of};
use crate::views::forms;
use crate::views::not_loaded::{Unread, unread_section};

use super::controls::{self, Choice, popup};

/// Where the system prompt is kept ([`unsaved::keep`]).
const PROMPT: &str = "system-prompt";

/// A memory being written: a new one (`id` None) or an edit.
pub struct MemoryEditor {
    pub id: Option<String>,
    /// `user` or `context`.
    pub kind: String,
    /// The server refused what it holds.
    pub failed: bool,
    pub opened_with: String,
}

pub struct PersonalizationPane {
    pub(crate) stores: Stores,
    pub models: Option<ModelList>,
    models_asked: u64,
    pub account: Option<AccountSettingsDto>,
    account_unread: Option<Unread>,
    pub system_prompt: Entity<TextareaState>,
    /// What was read of it last, or sent: another text in the field is typed and not saved.
    stored_prompt: String,
    /// Whose Settings these are.
    typist: Typist,
    pub image_model: Entity<InputState>,
    /// The image model field holds the loaded settings' value.
    image_filled: bool,
    pub memory_input: Entity<TextareaState>,
    pub memory_path: Entity<InputState>,
    pub editor: Option<MemoryEditor>,
    /// Saved, or failed, under the system prompt.
    pub prompt_note: Option<bool>,
    /// A LibreChat account's memories, once shown.
    pub librechat: Option<Entity<super::librechat_memories::LibreChatMemoriesView>>,
}

impl PersonalizationPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let l10n = cx.l10n().clone();
        let system_prompt = cx.new(|cx| {
            TextareaState::new(window, cx)
                .auto_grow(3, 12)
                .placeholder(l10n.enter_system_prompt())
        });
        let memory_input = cx.new(|cx| {
            TextareaState::new(window, cx)
                .auto_grow(2, 8)
                .placeholder(l10n.memory_hint())
        });
        let image_model = forms::input("openai/gpt-5.4-image-2", false, window, cx);
        let memory_path = forms::input(l10n.memory_path_hint(), false, window, cx);
        // Opened before settings.get answered: the saved image model goes in
        // the field once it is in (not over what was typed since).
        cx.observe_in(
            &stores.app_settings,
            window,
            |this: &mut Self, store, window, cx| {
                if !this.image_filled && store.read(cx).loaded {
                    this.image_filled = true;
                    if this.image_model.read(cx).value().is_empty() {
                        let image = store
                            .read(cx)
                            .settings()
                            .open_router_image_generation_model
                            .clone()
                            .unwrap_or_default();
                        this.image_model
                            .update(cx, |s, cx| s.set_value(image, window, cx));
                    }
                }
                cx.notify()
            },
        )
        .detach();
        cx.observe_in(
            &stores.memories,
            window,
            |this: &mut Self, _, window, cx| {
                this.show_refused(window, cx);
                cx.notify();
            },
        )
        .detach();
        stores.connection.update(cx, |c, _| {
            c.subscribe(
                "settings-personalization",
                &[events::MODELS_CHANGED],
                vec![],
            )
        });
        // A Hermes or Direct connection's models can come after the list was first read.
        cx.subscribe(&stores.connection, |this: &mut Self, _, event, cx| {
            match event {
                // conduitd is back, or the Mac woke or has its network again.
                ConnectionEvent::Connected { .. }
                | ConnectionEvent::Gap
                | ConnectionEvent::Reachable => this.read_models(cx),
                ConnectionEvent::Daemon(event)
                    if matches!(event.as_ref(), Event::ModelsChanged) =>
                {
                    this.read_models(cx)
                }
                _ => {}
            }
        })
        .detach();
        // The server is back while the network never went.
        cx.subscribe(
            &stores.session,
            |this: &mut Self, _, event, cx| match event {
                SessionEvent::ServerBack => this.read_models(cx),
            },
        )
        .detach();
        cx.subscribe(
            &stores.prompts,
            |this: &mut Self, _, answered: &PromptAnswered, cx| {
                if answered.of == PromptOf::Own {
                    this.prompt_note = Some(answered.kept);
                    cx.notify();
                }
            },
        )
        .detach();
        cx.observe_in(&stores.prompts, window, |this: &mut Self, _, window, cx| {
            this.show_unsaved(window, cx)
        })
        .detach();
        cx.subscribe_in(
            &stores.prompts,
            window,
            |this: &mut Self, _, _: &AnotherPerson, window, cx| this.follow_typist(window, cx),
        )
        .detach();
        stores.prompts.update(cx, |p, _| {
            p.on_page.insert(PromptOf::Own);
        });
        let account = stores.memories.read(cx).account();
        cx.on_release(move |this: &mut Self, cx| {
            this.stores.prompts.update(cx, |p, _| {
                p.on_page.remove(&PromptOf::Own);
            });
            this.keep_refused(account, cx);
            this.keep_prompt(cx);
            this.stores.memories.update(cx, |m, _| m.left());
        })
        .detach();
        cx.observe_in(
            &stores.accounts,
            window,
            |this: &mut Self, _, window, cx| this.follow_typist(window, cx),
        )
        .detach();
        let typist = Typist::now(stores.accounts.read(cx), cx);
        let weak = cx.entity().downgrade();
        let holds = move |scope: Option<&str>, cx: &App| {
            weak.upgrade().is_some_and(|pane| {
                let pane = pane.read(cx);
                (pane.prompt_typed(cx) || pane.memory_typed(cx) || pane.image_typed(cx))
                    && is_of(pane.typist.scope.as_deref(), scope, cx)
            })
        };
        let weak = cx.entity().downgrade();
        // The field goes with its page. Until then it holds nothing of anybody's own.
        let forgets = move |account: Option<&str>, cx: &mut App| {
            let _ = weak.update(cx, |pane, cx| {
                if goes_with(pane.typist.scope.as_deref(), account) {
                    pane.stored_prompt = pane.system_prompt.read(cx).value().to_string();
                }
            });
        };
        unsaved::asks_in(PROMPT, holds, forgets, cx);
        let mut this = Self {
            stores,
            models: None,
            models_asked: 0,
            account: None,
            account_unread: None,
            system_prompt,
            stored_prompt: String::new(),
            typist,
            image_model,
            memory_input,
            memory_path,
            editor: None,
            image_filled: false,
            prompt_note: None,
            librechat: None,
        };
        this.take_prompt(window, cx);
        this.refresh(window, cx);
        this.show_refused(window, cx);
        this
    }

    fn prompt_typed(&self, cx: &App) -> bool {
        self.system_prompt.read(cx).value() != self.stored_prompt.as_str()
    }

    /// Somebody else can sign in to the same account while Settings is open: nothing that was
    /// typed or read for the one before stays.
    fn follow_typist(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let accounts = self.stores.accounts.read(cx);
        if accounts.known_scope().is_none() {
            return;
        }
        let now = Typist::now(accounts, cx);
        if !self.typist.is_another(&now) {
            // Known by now: what was kept for them is theirs again.
            if self.typist != now && now.person.is_some() {
                self.typist = now;
                if !self.prompt_typed(cx) {
                    self.take_prompt(window, cx);
                }
            }
            return;
        }
        self.editor = None;
        self.memory_input
            .update(cx, |s, cx| s.set_value("", window, cx));
        self.memory_path
            .update(cx, |s, cx| s.set_value("", window, cx));
        self.keep_prompt(cx);
        self.typist = now;
        self.stored_prompt.clear();
        self.prompt_note = None;
        self.account = None;
        (self.system_prompt).update(cx, |s, cx| s.set_value("", window, cx));
        self.take_prompt(window, cx);
        self.read_account(window, cx);
    }

    fn take_prompt(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some([typed, stored]) = unsaved::take(&self.typist, PROMPT, cx).as_deref() {
            self.stored_prompt = stored.clone();
            (self.system_prompt).update(cx, |s, cx| s.set_value(typed, window, cx));
        }
    }

    /// The memory editor holds other words than it opened with.
    fn memory_typed(&self, cx: &App) -> bool {
        (self.editor.as_ref()).is_some_and(|editor| {
            editor.failed || editor.opened_with != *self.memory_input.read(cx).value()
        })
    }

    fn image_typed(&self, cx: &App) -> bool {
        let settings = self.stores.app_settings.read(cx).settings();
        let saved = settings.open_router_image_generation_model.as_deref();
        self.image_filled && forms::text(&self.image_model, cx) != saved.unwrap_or_default().trim()
    }

    /// Settings closes, or is somebody else's now.
    fn keep_prompt(&self, cx: &mut App) {
        if self.prompt_typed(cx) {
            let typed = self.system_prompt.read(cx).value().to_string();
            let words = vec![typed, self.stored_prompt.clone()];
            unsaved::keep(self.typist.clone(), PROMPT, words, cx);
        }
    }

    fn rpc(&self, cx: &App) -> crate::stores::rpc::Rpc {
        self.stores.connection.read(cx).rpc()
    }

    pub fn refresh(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(view) = self.librechat.clone() {
            view.update(cx, |v, cx| v.refresh(window, cx));
        }
        let store = self.stores.app_settings.read(cx);
        self.image_filled = store.loaded;
        let image = store
            .settings()
            .open_router_image_generation_model
            .clone()
            .unwrap_or_default();
        self.image_model
            .update(cx, |s, cx| s.set_value(image, window, cx));
        self.read_models(cx);
        self.read_account(window, cx);
        self.stores.memories.update(cx, |m, cx| m.refresh(cx));
    }

    /// The models of Default Model. Of two answers on their way, the one asked last counts.
    fn read_models(&mut self, cx: &mut Context<Self>) {
        self.models_asked += 1;
        let asked = self.models_asked;
        let models = self
            .rpc(cx)
            .call::<methods::ModelsList>(&conduit_protocol::ModelListQuery::default());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let models = models.await;
            let _ = this.update(cx, |s, cx| {
                match models {
                    Ok(_) if s.models_asked != asked => return,
                    Ok(m) => s.models = Some(m),
                    Err(e) => log::warn!("models.list: {e}"),
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The account's own settings: the system prompt.
    fn read_account(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.account_unread = self.account_unread.map(|_| Unread::AskedAgain);
        let call = self.rpc(cx).call::<methods::SettingsGetAccount>(&NoParams);
        let typist = self.typist.clone();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let account = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    if typist.is_another(&s.typist) {
                        return;
                    }
                    match account {
                        Ok(a) => {
                            // What was sent and isn't taken yet, or was refused, is the
                            // store's; over what was typed since, neither comes.
                            let unsaved = s.stores.prompts.read(cx).unsaved(&PromptOf::Own, cx);
                            s.prompt_note = unsaved.is_some_and(|u| u.refused).then_some(false);
                            let prompt = match unsaved {
                                Some(unsaved) => unsaved.text.clone(),
                                None => a.system_prompt.clone().unwrap_or_default(),
                            };
                            if !s.prompt_typed(cx) {
                                s.system_prompt
                                    .update(cx, |i, cx| i.set_value(&prompt, window, cx));
                            }
                            s.stored_prompt = prompt;
                            s.account = Some(a);
                            s.account_unread = None;
                        }
                        Err(e) => {
                            log::warn!("settings.getAccount: {e}");
                            s.account_unread = s.account.is_none().then_some(Unread::Failed);
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
        cx.notify();
    }

    /// The Default Model pop-up's choice: `""` is the server's.
    pub fn choose_default_model(&mut self, value: &str, cx: &mut Context<Self>) {
        let patch = if value.is_empty() {
            AppSettingsPatch {
                clear: vec!["defaultModel".into()],
                ..Default::default()
            }
        } else {
            AppSettingsPatch {
                default_model: Some(value.to_string()),
                ..Default::default()
            }
        };
        self.stores
            .app_settings
            .update(cx, |s, cx| s.set(patch, cx));
    }

    pub fn save_image_model(&mut self, cx: &mut Context<Self>) {
        let model = forms::text(&self.image_model, cx);
        // Before the settings are in, an empty field is no choice: nothing
        // is cleared.
        if model.is_empty() && !self.stores.app_settings.read(cx).loaded {
            return;
        }
        let patch = if model.is_empty() {
            AppSettingsPatch {
                clear: vec!["openRouterImageGenerationModel".into()],
                ..Default::default()
            }
        } else {
            AppSettingsPatch {
                open_router_image_generation_model: Some(model),
                ..Default::default()
            }
        };
        self.stores
            .app_settings
            .update(cx, |s, cx| s.set(patch, cx));
    }

    pub fn save_system_prompt(&mut self, cx: &mut Context<Self>) {
        let prompt = self.system_prompt.read(cx).value().to_string();
        // The store has them from here on, also if they are refused.
        self.stored_prompt.clone_from(&prompt);
        self.prompt_note = None;
        let title = cx.l10n().your_system_prompt();
        self.stores
            .prompts
            .update(cx, |p, cx| p.save(PromptOf::Own, title, prompt, cx));
        cx.notify();
    }

    /// The page was opened before it was known whose the words are that wait: they are in
    /// the field after all, unless something else was typed there.
    fn show_unsaved(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(unsaved) = self.stores.prompts.read(cx).unsaved(&PromptOf::Own, cx) else {
            return;
        };
        if self.account.is_none() || self.prompt_typed(cx) {
            return;
        }
        let (text, refused) = (unsaved.text.clone(), unsaved.refused);
        self.prompt_note = refused.then_some(false);
        if self.stored_prompt != text {
            self.system_prompt
                .update(cx, |s, cx| s.set_value(&text, window, cx));
            self.stored_prompt = text;
        }
        cx.notify();
    }

    /// Words that the server refused are in the editor again, once nothing else is.
    fn show_refused(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.editor.is_some() {
            return;
        }
        if let Some(edit) = self.stores.memories.update(cx, |m, _| m.take_refused()) {
            self.show_editor(edit, true, window, cx);
        }
    }

    /// The editor makes way with refused words in it: they come back to it later.
    fn keep_refused(&mut self, account: u64, cx: &mut App) {
        if self.editor.as_ref().is_some_and(|e| e.failed)
            && let Some(words) = self.editor_edit(cx)
        {
            let memories = self.stores.memories.clone();
            memories.update(cx, |m, _| m.keep(words, account));
        }
    }

    pub fn set_memory_enabled(&mut self, on: bool, cx: &mut Context<Self>) {
        self.stores
            .memories
            .update(cx, |m, cx| m.set_enabled(on, cx));
    }

    /// Add Memory… (no memory) or Edit… on one.
    pub fn open_editor(
        &mut self,
        memory: Option<&MemoryDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let edit = MemoryEdit {
            id: memory.map(|m| m.id.clone()),
            content: memory.map(|m| m.content.clone()).unwrap_or_default(),
            r#type: memory.and_then(|m| m.r#type.clone()),
            path: memory.and_then(|m| m.path.clone()),
        };
        let account = self.stores.memories.read(cx).account();
        self.keep_refused(account, cx);
        self.show_editor(edit, false, window, cx);
        window.focus(
            &gpui_kit::Focusable::focus_handle(self.memory_input.read(cx), cx),
            cx,
        );
    }

    fn show_editor(
        &mut self,
        edit: MemoryEdit,
        failed: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.editor = Some(MemoryEditor {
            id: edit.id,
            kind: edit.r#type.unwrap_or_else(|| "user".into()),
            failed,
            opened_with: edit.content.clone(),
        });
        self.memory_input
            .update(cx, |s, cx| s.set_value(edit.content, window, cx));
        self.memory_path.update(cx, |s, cx| {
            s.set_value(edit.path.unwrap_or_default(), window, cx)
        });
        cx.notify();
    }

    /// Lets go of what the editor holds.
    pub fn close_editor(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.editor = None;
        self.show_refused(window, cx);
        cx.notify();
    }

    /// What the editor holds now, as Save would send it (None: no editor).
    fn editor_edit(&self, cx: &App) -> Option<MemoryEdit> {
        let editor = self.editor.as_ref()?;
        let advanced = self
            .stores
            .app_settings
            .read(cx)
            .settings()
            .advanced_features_enabled;
        Some(MemoryEdit {
            id: editor.id.clone(),
            content: self.memory_input.read(cx).value().trim().to_string(),
            r#type: advanced.then(|| editor.kind.clone()),
            path: advanced.then(|| forms::text(&self.memory_path, cx)),
        })
    }

    pub fn save_memory(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(edit) = self.editor_edit(cx) else {
            return;
        };
        if edit.content.is_empty() {
            return;
        }
        self.stores.memories.update(cx, |m, cx| m.save(edit, cx));
        self.close_editor(window, cx);
    }

    /// Delete…: asks with a sheet, as the phone does.
    pub fn delete_memory(&mut self, id: String, window: &mut Window, cx: &mut Context<Self>) {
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
                let _ = this.update(cx, |s, cx| {
                    s.stores.memories.update(cx, |m, cx| m.delete(id, cx));
                });
            },
        )
        .detach();
    }

    pub fn clear_memories(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let l10n = cx.l10n().clone();
        let spec = SheetSpec::new(
            l10n.clear_all_memories(),
            l10n.clear_all_memories_description(),
            l10n.desktop_clear_all(),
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
                let _ = this.update(cx, |s, cx| {
                    s.stores.memories.update(cx, |m, cx| m.clear(cx));
                });
            },
        )
        .detach();
    }

    pub fn choose_memory_kind(&mut self, kind: &str, cx: &mut Context<Self>) {
        if let Some(e) = self.editor.as_mut() {
            e.kind = kind.to_string();
            cx.notify();
        }
    }

    fn model_groups(
        &self,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<AnyElement> {
        let s = self.stores.app_settings.read(cx).settings().clone();
        let models = self.models.clone().unwrap_or_default();
        let selected = s.default_model.clone().unwrap_or_default();
        let open_webui = self.stores.accounts.read(cx).active().is_some();
        let choices = default_model_choices(self.models.as_ref(), &selected, open_webui, l10n);
        let default = popup(
            "default-model",
            &l10n.default_model(),
            choices,
            &selected,
            self.models.is_none(),
            window,
            cx,
        );
        let mut out = vec![
            settings_section(
                SharedString::default(),
                (s.default_model.is_none() && open_webui)
                    .then(|| l10n.auto_select_description().into()),
                vec![
                    settings_row(Some(IconName::Cpu), l10n.default_model(), None, default, cx)
                        .into_any_element(),
                ],
                cx,
            )
            .into_any_element(),
        ];
        // OpenRouter's image model, when one of its models makes images.
        if models.show_image_generation_model {
            let view = cx.entity().downgrade();
            out.push(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(8.))
                    .child(forms::form_group(
                        vec![
                            forms::field(
                                l10n.default_image_generation_model(),
                                &self.image_model,
                                None,
                                None,
                                window,
                                cx,
                            )
                            .into_any_element(),
                        ],
                        cx,
                    ))
                    .child(forms::group_footer(
                        l10n.default_image_generation_model_description(),
                        cx,
                    ))
                    .child(controls::buttons(vec![
                        Button::new("image-model-save", l10n.save())
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.save_image_model(cx));
                            }))
                            .into_any_element(),
                    ]))
                    .into_any_element(),
            );
        }
        out
    }

    fn prompt_group(&self, l10n: &L10n, cx: &mut Context<Self>) -> AnyElement {
        let view = cx.entity().downgrade();
        let note = self.prompt_note.map(|ok| {
            forms::form_note(
                if ok {
                    l10n.desktop_saved()
                } else {
                    l10n.desktop_action_failed()
                },
                ok,
                cx,
            )
        });
        div()
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(settings_section(
                l10n.your_system_prompt(),
                Some(l10n.your_system_prompt_description().into()),
                vec![
                    div()
                        .p(px(12.))
                        .child(Textarea::new(&self.system_prompt))
                        .into_any_element(),
                ],
                cx,
            ))
            .children(note)
            .child(controls::buttons(vec![
                Button::new("system-prompt-save", l10n.save())
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| v.save_system_prompt(cx));
                    }))
                    .into_any_element(),
            ]))
            .into_any_element()
    }

    fn memory_groups(
        &self,
        list: &MemoryList,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<AnyElement> {
        let t = cx.conduit().clone();
        let view = cx.entity().downgrade();
        let enabled = list.enabled;
        let failed = self.stores.memories.read(cx).failed;
        let toggle =
            Switch::new("memory-enabled", l10n.memory_title(), enabled).on_click(Rc::new({
                let view = view.clone();
                move |_, _, cx| {
                    let _ = view.update(cx, |v, cx| v.set_memory_enabled(!enabled, cx));
                }
            }));
        let mut out = vec![
            settings_section(
                SharedString::default(),
                Some(
                    if failed == Some(Refused::Switch) {
                        l10n.desktop_action_failed()
                    } else if enabled {
                        l10n.memory_enabled_description()
                    } else {
                        l10n.memory_disabled_description()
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
        ];
        let mut rows = vec![];
        for (i, m) in list.items.iter().enumerate() {
            let when =
                crate::views::dates::stamp(m.updated_at * 1000, &chrono::Local::now(), l10n).0;
            let mut subtitle = l10n.memory_updated_at(&when);
            match m.r#type.as_deref() {
                Some("user") => subtitle = format!("{subtitle} · {}", l10n.memory_type_user()),
                Some("context") => {
                    subtitle = format!("{subtitle} · {}", l10n.memory_type_context())
                }
                _ => {}
            }
            if let Some(path) = m.path.as_deref().filter(|p| !p.is_empty()) {
                subtitle = format!("{subtitle} · {path}");
            }
            let memory = m.clone();
            let edit = Button::new(
                ElementId::NamedInteger("memory-edit".into(), i as u64),
                l10n.desktop_edit_ellipsis(),
            )
            .on_click(Rc::new({
                let view = view.clone();
                move |_, window, cx| {
                    let memory = memory.clone();
                    let _ = view.update(cx, |v, cx| v.open_editor(Some(&memory), window, cx));
                }
            }));
            let id = m.id.clone();
            let delete = Button::new(
                ElementId::NamedInteger("memory-delete".into(), i as u64),
                l10n.desktop_delete_ellipsis(),
            )
            .ghost()
            .on_click(Rc::new({
                let view = view.clone();
                move |_, window, cx| {
                    let id = id.clone();
                    let _ = view.update(cx, |v, cx| v.delete_memory(id, window, cx));
                }
            }));
            rows.push(
                settings_row(
                    None,
                    m.content.clone(),
                    Some(subtitle.into()),
                    // Named by the memory: the row's own words are no node.
                    div()
                        .id(("memory", i))
                        .role(Role::Group)
                        .aria_label(m.content.clone())
                        .flex()
                        .gap(px(6.))
                        .child(edit)
                        .child(delete),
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
        let footer = if failed == Some(Refused::List) {
            l10n.desktop_action_failed()
        } else {
            l10n.manage_memories_description()
        };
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
                .child(controls::buttons(vec![
                    Button::new("memory-clear", l10n.desktop_clear_all_memories_ellipsis())
                        .danger()
                        .disabled(list.items.is_empty())
                        .on_click(Rc::new({
                            let view = view.clone();
                            move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| v.clear_memories(window, cx));
                            }
                        }))
                        .into_any_element(),
                    Button::new("memory-add", l10n.desktop_add_memory_ellipsis())
                        .disabled(self.editor.as_ref().is_some_and(|e| e.id.is_none()))
                        .on_click(Rc::new({
                            let view = view.clone();
                            move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| v.open_editor(None, window, cx));
                            }
                        }))
                        .into_any_element(),
                ]))
                .into_any_element(),
        );
        if let Some(editor) = &self.editor {
            out.push(self.editor_group(editor, l10n, window, cx));
        }
        out
    }

    fn editor_group(
        &self,
        editor: &MemoryEditor,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let advanced = self
            .stores
            .app_settings
            .read(cx)
            .settings()
            .advanced_features_enabled;
        let view = cx.entity().downgrade();
        let mut rows = vec![
            div()
                .p(px(12.))
                .child(Textarea::new(&self.memory_input))
                .into_any_element(),
        ];
        if advanced {
            let kinds = ["user", "context"];
            let kind = Segmented::new(
                "memory-type",
                l10n.memory_type_label(),
                vec![
                    Segment::new(l10n.memory_type_user()),
                    Segment::new(l10n.memory_type_context()),
                ],
                kinds.iter().position(|k| *k == editor.kind).unwrap_or(0),
            )
            .on_select(Rc::new({
                let view = view.clone();
                move |i, _, cx| {
                    let _ = view.update(cx, |v, cx| v.choose_memory_kind(kinds[i], cx));
                }
            }));
            let help = if editor.kind == "context" {
                l10n.personalization_memory_type_context_description()
            } else {
                l10n.personalization_memory_type_user_description()
            };
            rows.push(
                settings_row(None, l10n.memory_type_label(), Some(help.into()), kind, cx)
                    .into_any_element(),
            );
            rows.push(
                forms::field(
                    l10n.memory_path_label(),
                    &self.memory_path,
                    None,
                    None,
                    window,
                    cx,
                )
                .into_any_element(),
            );
        }
        let footer = if editor.failed {
            l10n.desktop_action_failed()
        } else {
            l10n.memory_editor_description()
        };
        let can_save = !self.memory_input.read(cx).value().trim().is_empty();
        div()
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(settings_section(
                if editor.id.is_some() {
                    l10n.edit_memory()
                } else {
                    l10n.add_memory()
                },
                Some(footer.into()),
                rows,
                cx,
            ))
            .child(controls::buttons(vec![
                Button::new("memory-cancel", l10n.cancel())
                    .on_click(Rc::new({
                        let view = view.clone();
                        move |_, window, cx| {
                            let _ = view.update(cx, |v, cx| v.close_editor(window, cx));
                        }
                    }))
                    .into_any_element(),
                Button::new("memory-save", l10n.save())
                    .primary()
                    .disabled(!can_save)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = view.update(cx, |v, cx| v.save_memory(window, cx));
                    }))
                    .into_any_element(),
            ]))
            .into_any_element()
    }
}

/// The choices of Default Model: none of one's own, which without an Open WebUI account
/// is no server's, then the models. One chosen that isn't there now stays the choice, and
/// is never shown as its id; before its service has said what it offers, no word stands
/// for it.
fn default_model_choices(
    read: Option<&ModelList>,
    selected: &str,
    open_webui: bool,
    l10n: &L10n,
) -> Vec<Choice> {
    let automatic = if open_webui {
        l10n.auto_select()
    } else {
        l10n.desktop_effort_automatic()
    };
    let mut choices = vec![Choice::new("", automatic)];
    let models = read.map(|m| m.models.as_slice()).unwrap_or_default();
    if !selected.is_empty() && !models.iter().any(|m| m.id == selected) {
        let label = (read.filter(|m| !m.default_unread))
            .map(|_| l10n.direct_connection_unavailable_label());
        choices.push(Choice::new(selected, label.unwrap_or_default()));
    }
    for (i, m) in models.iter().enumerate() {
        let label = match &m.connection {
            Some(c) => format!("{} — {c}", m.name),
            None => m.name.clone(),
        };
        let choice = Choice::new(m.id.clone(), label);
        choices.push(if i == 0 { choice.separated() } else { choice });
    }
    choices
}

impl Render for PersonalizationPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let mut sections = self.model_groups(&l10n, window, cx);
        if self.account.as_ref().is_some_and(|a| a.available) {
            sections.push(self.prompt_group(&l10n, cx));
        } else if let Some(unread) = self.account_unread {
            let view = cx.entity().downgrade();
            sections.push(unread_section(
                "system-prompt-retry",
                l10n.your_system_prompt(),
                l10n.desktop_action_failed(),
                unread,
                Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.read_account(window, cx));
                }),
                cx,
            ));
        }
        let memories = self.stores.memories.read(cx);
        let unread = match memories.reading {
            Reading::Said => None,
            Reading::Again => Some(Unread::AskedAgain),
            Reading::Failed => Some(Unread::Failed),
        };
        if let Some(list) = memories.list().filter(|m| m.available).cloned() {
            sections.extend(self.memory_groups(&list, &l10n, window, cx));
        } else if let Some(unread) = unread {
            let view = cx.entity().downgrade();
            sections.push(unread_section(
                "memories-retry",
                l10n.manage_memories(),
                l10n.desktop_action_failed(),
                unread,
                Rc::new(move |_, _, cx| {
                    let _ = view.update(cx, |v, cx| {
                        v.stores.memories.update(cx, |m, cx| m.refresh(cx))
                    });
                }),
                cx,
            ));
        }
        if super::librechat_memories::shown(&self.stores, cx) {
            let view = match self.librechat.clone() {
                Some(view) => view,
                None => {
                    let stores = self.stores.clone();
                    let view = cx.new(|cx| {
                        super::librechat_memories::LibreChatMemoriesView::new(stores, window, cx)
                    });
                    self.librechat = Some(view.clone());
                    view
                }
            };
            sections.push(view.into_any_element());
        } else {
            self.librechat = None;
        }
        div().flex().flex_col().gap(px(22.)).children(sections)
    }
}

#[cfg(test)]
mod tests {
    use conduit_daemon::protocol::ErrorCode;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    #[test]
    fn a_default_that_is_not_there_is_no_id_and_without_an_account_there_is_no_server() {
        let l10n = L10n::new("en");
        let list: ModelList = serde_json::from_value(serde_json::json!({
            "models": [{"id": "reader", "name": "Reader"}]
        }))
        .unwrap();
        let labels = |read: Option<&ModelList>, selected: &str, open_webui: bool| -> Vec<String> {
            (default_model_choices(read, selected, open_webui, &l10n).iter())
                .map(|c| c.label.clone())
                .collect()
        };
        assert_eq!(
            labels(Some(&list), "", true),
            [l10n.auto_select(), "Reader".into()]
        );
        assert_eq!(
            labels(Some(&list), "reader", false),
            [l10n.desktop_effort_automatic(), "Reader".into()]
        );
        let gone = "hermes:agent:default";
        assert_eq!(
            labels(Some(&list), gone, false),
            [
                l10n.desktop_effort_automatic(),
                l10n.direct_connection_unavailable_label(),
                "Reader".into()
            ]
        );
        assert_eq!(
            labels(None, gone, false),
            [l10n.desktop_effort_automatic(), String::new()]
        );
        let unread = ModelList {
            default_unread: true,
            ..list
        };
        assert_eq!(
            labels(Some(&unread), gone, false),
            [
                l10n.desktop_effort_automatic(),
                String::new(),
                "Reader".into()
            ]
        );
    }

    #[gpui_kit::test]
    fn the_image_model_shows_once_settings_load_and_is_never_cleared_before(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| PersonalizationPane::new(s, window, cx));
        vcx.run_until_parked();
        // Saved before the settings are in: nothing is cleared.
        view.update(vcx, |p, cx| p.save_image_model(cx));
        vcx.run_until_parked();
        assert!(
            daemon.calls::<methods::SettingsSet>().is_empty(),
            "the saved model was cleared"
        );
        let mut loaded = stores
            .app_settings
            .read_with(vcx, |s, _| s.settings().clone());
        loaded.open_router_image_generation_model = Some("vendor/image-model".into());
        stores.app_settings.update(vcx, |s, cx| s.adopt(loaded, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, cx| {
            assert_eq!(p.image_model.read(cx).value(), "vendor/image-model");
        });
    }

    /// The name of a default whose models come late comes by itself.
    #[gpui_kit::test]
    fn the_models_are_read_again_as_they_change(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |unread: bool, models: serde_json::Value| -> ModelList {
            serde_json::from_value(serde_json::json!({
                "models": models, "defaultUnread": unread
            }))
            .unwrap()
        };
        daemon.returns::<methods::ModelsList>(list(true, serde_json::json!([])));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| PersonalizationPane::new(s, window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| {
            assert!(p.models.as_ref().is_some_and(|m| m.default_unread))
        });
        let reader = serde_json::json!([{"id": "reader", "name": "Reader"}]);
        daemon.returns::<methods::ModelsList>(list(false, reader));
        stores.connection.update(vcx, |_, cx| {
            cx.emit(ConnectionEvent::Daemon(Box::new(Event::ModelsChanged)))
        });
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| {
            let models = p.models.as_ref().expect("the models");
            assert!(!models.default_unread);
            assert_eq!(models.models[0].name, "Reader");
        });
        // conduitd or the network was away, or the server alone.
        type Back<'a> = &'a dyn Fn(&mut gpui_kit::VisualTestContext);
        let named = |name: &str, vcx: &mut gpui_kit::VisualTestContext, back: Back| {
            daemon.returns::<methods::ModelsList>(list(
                false,
                serde_json::json!([{"id": "reader", "name": name}]),
            ));
            back(vcx);
            vcx.run_until_parked();
            view.read_with(vcx, |p, _| {
                assert_eq!(p.models.as_ref().unwrap().models[0].name, name);
            });
        };
        let connection = stores.connection.clone();
        named("Gap", vcx, &|vcx| {
            connection.update(vcx, |_, cx| cx.emit(ConnectionEvent::Gap))
        });
        named("Network", vcx, &|vcx| {
            connection.update(vcx, |_, cx| cx.emit(ConnectionEvent::Reachable))
        });
        let session = stores.session.clone();
        named("Server", vcx, &|vcx| {
            session.update(vcx, |_, cx| cx.emit(SessionEvent::ServerBack))
        });
    }

    /// Each part that couldn't be read stays in its place and is asked for by
    /// itself.
    #[gpui_kit::test]
    fn what_could_not_be_read_says_so_and_is_read_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let failed = || conduit_daemon::RpcError::new(ErrorCode::ConnectionFailed);
        daemon.once::<methods::SettingsGetAccount>(Err(failed()));
        daemon.on::<methods::SettingsGetAccount>(|_| {
            Ok(serde_json::json!({"available": true, "systemPrompt": "Be brief"}))
        });
        daemon.once::<methods::MemoriesList>(Err(failed()));
        daemon.once::<methods::MemoriesList>(Err(failed()));
        daemon.on::<methods::MemoriesList>(|_| {
            Ok(serde_json::json!({"available": true, "enabled": true, "items": []}))
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| PersonalizationPane::new(stores, window, cx));
        vcx.run_until_parked();
        let press = |id: &'static str, vcx: &mut gpui_kit::VisualTestContext| {
            let button = vcx.debug_bounds(id).expect("Try Again");
            vcx.simulate_click(button.center(), Default::default());
            vcx.run_until_parked();
        };
        press("system-prompt-retry", vcx);
        assert!(vcx.debug_bounds("system-prompt-retry").is_none());
        view.read_with(vcx, |p, cx| {
            assert_eq!(p.system_prompt.read(cx).value().to_string(), "Be brief");
        });
        assert_eq!(daemon.calls::<methods::MemoriesList>().len(), 1);
        // It fails once more, and still offers it.
        press("memories-retry", vcx);
        press("memories-retry", vcx);
        assert!(vcx.debug_bounds("memories-retry").is_none());
        view.read_with(vcx, |p, cx| {
            assert!(p.stores.memories.read(cx).list().is_some());
        });
        assert_eq!(daemon.calls::<methods::SettingsGetAccount>().len(), 2);
    }

    /// One's own prompt refused once its page is closed: said, and there again with the
    /// words as the page is opened next.
    #[gpui_kit::test]
    fn a_refused_prompt_waits_for_its_page(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::SettingsGetAccount>(|_| {
            Ok(serde_json::json!({"available": true, "systemPrompt": "Old"}))
        });
        daemon.on::<methods::SettingsSetAccount>(|_| {
            Err(conduit_daemon::protocol::error("server.error", "no"))
        });
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::stores::prompts::wire(&stores, cx);
            stores
        });
        let (_, vcx) = cx.add_window_view(|_, _| gpui_kit::Empty);
        let page = |vcx: &mut gpui_kit::VisualTestContext| {
            let stores = stores.clone();
            let page =
                vcx.update(|window, cx| cx.new(|cx| PersonalizationPane::new(stores, window, cx)));
            vcx.run_until_parked();
            page
        };
        let shown = |page: &Entity<PersonalizationPane>, vcx: &mut gpui_kit::VisualTestContext| {
            page.read_with(vcx, |p, cx| {
                let text = p.system_prompt.read(cx).value().to_string();
                (text, p.prompt_note)
            })
        };
        let sign_in = |word: &str, vcx: &mut gpui_kit::VisualTestContext| {
            use crate::stores::accounts::tests::{account, list};
            let list = conduit_protocol::AccountList {
                in_charge: word.into(),
                ..list(vec![account("a", "Avery", true, true)])
            };
            (stores.accounts).update(vcx, |a, cx| a.adopt(list, cx));
            vcx.run_until_parked();
        };
        sign_in("one", vcx);
        let first = page(vcx);
        assert_eq!(shown(&first, vcx), ("Old".into(), None));
        let held = daemon.hold::<methods::SettingsSetAccount>();
        first.update_in(vcx, |p, window, cx| {
            p.system_prompt
                .update(cx, |i, cx| i.set_value("Be curt.", window, cx));
            p.save_system_prompt(cx);
        });
        drop(first);
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, 1);
        let again = page(vcx);
        assert_eq!(shown(&again, vcx), ("Be curt.".into(), Some(false)));

        // Opened while it isn't known whose they are, the page has them once it is: where
        // nothing else was typed meanwhile.
        drop(again);
        let mut open = None;
        for typed in [None, Some("Mine")] {
            stores.accounts.update(vcx, |a, cx| {
                a.on_daemon(None);
                a.reset(cx);
            });
            let page = page(vcx);
            assert_eq!(shown(&page, vcx), ("Old".into(), None));
            if let Some(typed) = typed {
                page.update_in(vcx, |p, window, cx| {
                    p.system_prompt
                        .update(cx, |i, cx| i.set_value(typed, window, cx))
                });
            }
            sign_in("one", vcx);
            let there = typed.map_or(("Be curt.".into(), Some(false)), |t| (t.into(), None));
            assert_eq!(shown(&page, vcx), there);
            open = Some(page);
        }
        let again = open.unwrap();

        // The page is still open as another person signs in to the account.
        sign_in("two", vcx);
        assert_eq!(shown(&again, vcx), ("Old".into(), None));
    }

    fn memories(items: serde_json::Value) -> serde_json::Value {
        serde_json::json!({"available": true, "enabled": true, "items": items})
    }

    /// VoiceOver reads a memory's words, before its buttons.
    #[gpui_kit::test]
    fn a_memorys_words_are_read_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let tea = serde_json::json!([{"id": "m1", "content": "Prefers tea", "updatedAt": 5}]);
        daemon.on::<methods::MemoriesList>(move |_| Ok(memories(tea.clone())));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (_, vcx) =
            cx.add_window_view(move |window, cx| PersonalizationPane::new(stores, window, cx));
        vcx.run_until_parked();
        let nodes = crate::views::test_nodes(vcx);
        assert!(
            nodes.iter().any(|(_, label)| label == "Prefers tea"),
            "{nodes:?}"
        );
    }

    /// Save closes the editor at once; what the server refuses is in it again, though
    /// not over what is being written by then.
    #[gpui_kit::test]
    fn refused_words_are_in_the_editor_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::MemoriesList>(|_| Ok(memories(serde_json::json!([]))));
        daemon.on::<methods::MemoriesAdd>(|_| {
            Err(conduit_daemon::RpcError::new(ErrorCode::ConnectionFailed))
        });
        let held = daemon.hold::<methods::MemoriesAdd>();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (mut view, mut vcx) =
            cx.add_window_view(move |window, cx| PersonalizationPane::new(s, window, cx));
        vcx.run_until_parked();
        type Pane = Entity<PersonalizationPane>;
        let write = |words: &'static str, view: &Pane, vcx: &mut gpui_kit::VisualTestContext| {
            view.update_in(vcx, |p, window, cx| {
                p.open_editor(None, window, cx);
                p.memory_input
                    .update(cx, |i, cx| i.set_value(words, window, cx));
            });
        };
        write("Prefers tea", &view, vcx);
        view.update_in(vcx, |p, window, cx| {
            p.save_memory(window, cx);
            assert!(p.editor.is_none());
        });
        write("Lives by the sea", &view, vcx);
        held.release();
        vcx.run_until_parked();
        let shown = |view: &Pane, vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |p, cx| {
                p.editor
                    .as_ref()
                    .map(|e| (p.memory_input.read(cx).value().to_string(), e.failed))
            })
        };
        assert_eq!(shown(&view, vcx), Some(("Lives by the sea".into(), false)));
        view.update_in(vcx, |p, window, cx| p.close_editor(window, cx));
        assert_eq!(shown(&view, vcx), Some(("Prefers tea".into(), true)));
        // Another one is written first.
        write("Grows beans", &view, vcx);
        assert_eq!(shown(&view, vcx), Some(("Grows beans".into(), false)));
        view.update_in(vcx, |p, window, cx| p.close_editor(window, cx));
        assert_eq!(shown(&view, vcx), Some(("Prefers tea".into(), true)));
        // Settings closed with them, or before they were refused: they are there when
        // it is opened again.
        for save_first in [false, true] {
            let held = daemon.hold::<methods::MemoriesAdd>();
            view.update_in(vcx, |p, window, cx| {
                if save_first {
                    p.save_memory(window, cx);
                }
            });
            vcx.update(|window, _| window.remove_window());
            let gone = view.downgrade();
            drop(view);
            vcx.run_until_parked();
            assert!(gone.upgrade().is_none());
            held.release();
            vcx.run_until_parked();
            let s = stores.clone();
            (view, vcx) =
                vcx.add_window_view(move |window, cx| PersonalizationPane::new(s, window, cx));
            vcx.run_until_parked();
            assert_eq!(shown(&view, vcx), Some(("Prefers tea".into(), true)));
        }
    }

    /// The question before a memory, or all of them, is deleted is one account's.
    #[gpui_kit::test]
    fn memories_are_deleted_for_the_account_that_was_asked(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::other;
        use crate::views::sheet::bench::{bench, wrongly_asked};
        let mut wrong = vec![];
        for all in [false, true] {
            for next in [None, Some(other())] {
                let (daemon, stores, vcx) = bench(cx);
                let s = stores.clone();
                let pane =
                    vcx.update(|window, cx| cx.new(|cx| PersonalizationPane::new(s, window, cx)));
                vcx.run_until_parked();
                let sent = || {
                    daemon.calls::<methods::MemoriesDelete>().len()
                        + daemon.calls::<methods::MemoriesClear>().len()
                };
                let found = wrongly_asked(&stores, next, sent, vcx, |vcx| {
                    pane.update_in(vcx, |p, window, cx| match all {
                        true => p.clear_memories(window, cx),
                        false => p.delete_memory("m1".into(), window, cx),
                    })
                });
                wrong.extend(found.map(|w| format!("all {all}, {w}")));
            }
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
    }
}
