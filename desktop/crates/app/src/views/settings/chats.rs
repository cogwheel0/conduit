//! Settings › Chat, the phone's Chat page: the composer's switches (Send
//! with Enter, Save Drafts as Notes, Start Temporary Chats), its Quick
//! Actions, the message actions shown below a response (Automatic, or a
//! chosen set in order), citation titles, the Computer, the models' own
//! system prompts (Prompt Overrides) and the Advanced switch.
//!
//! Every switch writes core's `AppSettings` through `settings.set`; the
//! pane shows what the daemon answers ([`AppSettingsStore`]).

mod tool_sign_ins;

use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton, Switch};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{
    AppSettingsDto, AppSettingsPatch, Event, ModelList, ModelPrompt, ModelPromptRef, NoParams,
    QuickPillOptions, events, methods,
};
use gpui_kit::component::input::{Textarea, TextareaState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, AsyncWindowContext, ClickEvent, Context, ElementId, Entity,
    SharedString, Task, WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::app_settings::AppSettingsStore;
use crate::stores::connection::ConnectionEvent;
use crate::stores::prompts::{AnotherPerson, PromptOf};
use crate::stores::session::SessionEvent;
use crate::stores::unsaved;
use crate::views::forms;

use super::controls::{self, Choice, checkbox, popup};
use tool_sign_ins::ToolSignInsSection;

/// What Settings search finds this page by.
pub fn search_terms(l: &L10n) -> Vec<String> {
    vec![
        l.chat_settings(),
        l.quick_actions_description(),
        l.message_actions_title(),
        l.tool_sign_ins_title(),
        l.prompt_overrides_title(),
        l.desktop_remote_content(),
        l.desktop_auto_generation_section(),
        l.desktop_scrolling_section(),
        l.desktop_default_parameters(),
        l.advanced_features(),
        l.message_actions_automatic(),
        l.computer_title(),
        l.show_composer_notes_button(),
        l.send_on_enter(),
        l.citation_show_titles(),
        l.show_model_name_in_composer(),
        l.temporary_chat_by_default(),
        l.new_chat_folder(),
    ]
}

/// The New Chats Go To menu, whose choice is a folder's id, or empty for none.
pub const NEW_CHAT_FOLDER_MENU: &str = "new-chat-folder";

/// A model's prompt open for editing under Prompt Overrides.
pub struct PromptEditor {
    pub model_id: String,
    pub model_name: String,
    /// What the server said, once it has.
    pub prompt: Option<ModelPrompt>,
    pub error: bool,
}

pub struct ChatsPane {
    stores: Stores,
    pub pills: Option<QuickPillOptions>,
    pub models: Option<ModelList>,
    pub editor: Option<PromptEditor>,
    pub prompt_input: Entity<TextareaState>,
    tool_sign_ins: Entity<ToolSignInsSection>,
    /// Image Compression's size fields (Open WebUI accounts).
    sizes: super::interface::SizeFields,
    /// The latest [`Self::refresh`]: a new one drops the one before.
    _read: Option<Task<()>>,
}

impl ChatsPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let l10n = cx.l10n().clone();
        let prompt_input = cx.new(|cx| {
            TextareaState::new(window, cx)
                .auto_grow(4, 14)
                .placeholder(l10n.enter_system_prompt())
        });
        cx.observe(&stores.app_settings, |_, _, cx| cx.notify())
            .detach();
        cx.observe(&stores.interface, |_, _, cx| cx.notify())
            .detach();
        // The folders New Chats Go To offers.
        cx.observe(&stores.chat_list, |_, _, cx| cx.notify())
            .detach();
        cx.observe(&stores.session, |_, _, cx| cx.notify()).detach();
        // A change made on the web or the phone since the last fetch.
        stores.interface.update(cx, |s, cx| s.refresh(cx));
        let sizes = super::interface::SizeFields::new(stores.interface.clone(), &l10n, window, cx);
        let tool_sign_ins = {
            let stores = stores.clone();
            cx.new(|cx| ToolSignInsSection::new(stores, cx))
        };
        cx.observe(&tool_sign_ins, |_, _, cx| cx.notify()).detach();
        stores.connection.update(cx, |c, _| {
            c.subscribe("settings-chats", &[events::MODELS_CHANGED], vec![])
        });
        // The server's tools and models are read again as the page opens.
        cx.subscribe(&stores.connection, |this: &mut Self, _, event, cx| {
            match event {
                ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => this.refresh(cx),
                ConnectionEvent::Daemon(event)
                    if matches!(event.as_ref(), Event::ModelsChanged) =>
                {
                    this.refresh(cx)
                }
                // The Mac woke, or its network is back.
                ConnectionEvent::Reachable => this.shown(cx),
                _ => {}
            }
        })
        .detach();
        // The server is back while the network never went. The daemon tells of
        // its models only where their list is another, and never of its tools.
        cx.subscribe(
            &stores.session,
            |this: &mut Self, _, event, cx| match event {
                SessionEvent::ServerBack => this.shown(cx),
            },
        )
        .detach();
        cx.observe_in(&stores.prompts, window, |this: &mut Self, _, window, cx| {
            this.show_refused(window, cx)
        })
        .detach();
        cx.subscribe(
            &stores.prompts,
            |this: &mut Self, _, _: &AnotherPerson, cx| {
                this.editor = None;
                cx.notify();
            },
        )
        .detach();
        cx.on_release(|this: &mut Self, cx| this.leaves_prompts(cx))
            .detach();
        let weak = cx.entity().downgrade();
        let holds = move |cx: &App| {
            weak.upgrade()
                .is_some_and(|pane| pane.read(cx).prompt_typed(cx))
        };
        unsaved::asks_in_open_web_ui("model-prompt", &stores.accounts, holds, |_| (), cx);
        let mut this = Self {
            stores,
            tool_sign_ins,
            pills: None,
            models: None,
            editor: None,
            prompt_input,
            sizes,
            _read: None,
        };
        this.refresh(cx);
        this
    }

    fn store(&self) -> Entity<AppSettingsStore> {
        self.stores.app_settings.clone()
    }

    fn signed_in(&self, cx: &App) -> bool {
        self.stores.accounts.read(cx).active().is_some()
    }

    /// The page is shown again, or the server can be reached again: what it
    /// offers is asked anew.
    pub fn shown(&mut self, cx: &mut Context<Self>) {
        self.refresh(cx);
        self.tool_sign_ins.update(cx, |s, cx| s.refresh(cx));
    }

    /// The pills on offer and the models (for Prompt Overrides).
    fn refresh(&mut self, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        let pills = rpc.call::<methods::SettingsQuickPills>(&NoParams);
        let models = rpc.call::<methods::ModelsList>(&conduit_protocol::ModelListQuery::default());
        self._read = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                // Each as it comes: the models can take long, and a new read
                // drops this one.
                let pills = pills.await;
                let _ = this.update(cx, |s, cx| {
                    match pills {
                        Ok(p) => s.pills = Some(p),
                        Err(e) => log::warn!("settings.quickPills: {e}"),
                    }
                    cx.notify();
                });
                let models = models.await;
                let _ = this.update(cx, |s, cx| {
                    match models {
                        Ok(m) => s.models = Some(m),
                        Err(e) => log::warn!("models.list: {e}"),
                    }
                    cx.notify();
                });
            }),
        );
    }

    fn set(&self, patch: AppSettingsPatch, cx: &mut App) {
        self.store().update(cx, |s, cx| s.set(patch, cx));
    }

    /// A switch row writing one boolean of `AppSettings`.
    fn switch_row(
        &self,
        id: &'static str,
        title: String,
        subtitle: Option<String>,
        on: bool,
        patch: fn(bool) -> AppSettingsPatch,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let store = self.store();
        let switch = Switch::new(id, title.clone(), on).on_click(Rc::new(move |_, _, cx| {
            store.update(cx, |s, cx| s.set(patch(!on), cx));
        }));
        settings_row(
            chat_icon(id),
            title,
            subtitle.map(SharedString::from),
            switch,
            cx,
        )
        .into_any_element()
    }

    /// Start Temporary Chats: on and fixed, as on the phone, for an account
    /// that may have no other chats.
    fn temporary_row(&self, s: &AppSettingsDto, l10n: &L10n, cx: &mut Context<Self>) -> AnyElement {
        let id = "temporary-by-default";
        let title = l10n.temporary_chat_by_default();
        let subtitle = l10n.temporary_chat_by_default_description();
        let session = self.stores.session.read(cx);
        if session.capabilities().temporary_chats_only {
            let switch = Switch::new(id, title.clone(), true).disabled(true);
            return settings_row(chat_icon(id), title, Some(subtitle.into()), switch, cx)
                .into_any_element();
        }
        // Off and fixed where no model may have them, as on the phone.
        if !crate::menus::temporary_offered(cx) {
            let why = l10n.temporary_chats_turned_off();
            let switch = Switch::new(id, title.clone(), false).disabled(true);
            return settings_row(chat_icon(id), title, Some(why.into()), switch, cx)
                .into_any_element();
        }
        let patch = |v| AppSettingsPatch {
            temporary_chat_by_default: Some(v),
            ..Default::default()
        };
        self.switch_row(
            id,
            title,
            Some(subtitle),
            s.temporary_chat_by_default,
            patch,
            cx,
        )
    }

    /// Turns a quick pill on or off, keeping the order they were chosen in.
    pub fn toggle_pill(&mut self, id: &str, cx: &mut Context<Self>) {
        let mut pills = self.store().read(cx).settings().quick_pills.clone();
        if let Some(i) = pills.iter().position(|p| p == id) {
            pills.remove(i);
        } else {
            pills.push(id.to_string());
        }
        self.set(
            AppSettingsPatch {
                quick_pills: Some(pills),
                ..Default::default()
            },
            cx,
        );
    }

    /// Automatic on: the default layout (null); off: core's defaults as a
    /// list to change from, as the phone writes them.
    pub fn set_automatic(&mut self, automatic: bool, cx: &mut Context<Self>) {
        let patch = if automatic {
            AppSettingsPatch {
                clear: vec!["inlineMessageActions".into()],
                ..Default::default()
            }
        } else {
            let defaults = self
                .store()
                .read(cx)
                .settings()
                .default_inline_message_actions
                .clone();
            AppSettingsPatch {
                inline_message_actions: Some(defaults),
                ..Default::default()
            }
        };
        self.set(patch, cx);
    }

    /// Shows `id` below responses (at the end) or moves it to More.
    pub fn toggle_action(&mut self, id: &str, cx: &mut Context<Self>) {
        let mut inline = self.store().read(cx).inline_message_actions();
        if let Some(i) = inline.iter().position(|a| a == id) {
            inline.remove(i);
        } else {
            inline.push(id.to_string());
        }
        self.write_actions(inline, cx);
    }

    /// Moves an inline action up (`-1`) or down (`1`) among those listed.
    pub fn move_action(&mut self, id: &str, by: isize, cx: &mut Context<Self>) {
        let inline = self.store().read(cx).inline_message_actions();
        if let Some(moved) = moved_action(&inline, id, by, crate::shell::share::OFFERED) {
            self.write_actions(moved, cx);
        }
    }

    fn write_actions(&self, inline: Vec<String>, cx: &mut App) {
        self.set(
            AppSettingsPatch {
                inline_message_actions: Some(inline),
                ..Default::default()
            },
            cx,
        );
    }

    /// Opens `model`'s prompt for editing, reading it from the server.
    pub fn edit_prompt(
        &mut self,
        model_id: String,
        model_name: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.editor = Some(PromptEditor {
            model_id: model_id.clone(),
            model_name,
            prompt: None,
            error: false,
        });
        // The words asked for last stand for what the server will have, or didn't take.
        let of = PromptOf::Model(model_id.clone());
        let unsaved = self.stores.prompts.read(cx).unsaved(&of, cx).cloned();
        self.leaves_prompts(cx);
        let text = unsaved.as_ref().map(|u| u.text.clone());
        self.prompt_input.update(cx, |s, cx| {
            s.set_value(text.unwrap_or_default(), window, cx)
        });
        cx.notify();
        if let (Some(unsaved), Some(editor)) = (unsaved, self.editor.as_mut()) {
            // Still on its way, this editor says what becomes of it.
            self.stores.prompts.update(cx, |p, _| p.on_page.insert(of));
            editor.error = unsaved.refused;
            editor.prompt = Some(ModelPrompt {
                model_id,
                editable: true,
                writable: true,
                prompt: unsaved.text,
            });
            return;
        }
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::SettingsModelPrompt>(&ModelPromptRef {
                model_id: model_id.clone(),
            });
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    // Another model's editor opened meanwhile: not its prompt.
                    let Some(editor) = s.editor.as_mut().filter(|e| e.model_id == model_id) else {
                        return;
                    };
                    match result {
                        Ok(prompt) => {
                            let text = prompt.prompt.clone();
                            editor.prompt = Some(prompt);
                            s.prompt_input
                                .update(cx, |i, cx| i.set_value(text, window, cx));
                            // Kept words may be shown since this was asked.
                            s.show_refused(window, cx);
                        }
                        Err(e) => {
                            log::warn!("settings.modelPrompt: {e}");
                            editor.error = true;
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    fn prompt_typed(&self, cx: &App) -> bool {
        let read = (self.editor.as_ref()).and_then(|editor| editor.prompt.as_ref());
        read.is_some_and(|read| read.prompt != *self.prompt_input.read(cx).value())
    }

    /// Saves the prompt typed. Its editor goes at once, and is there again with the words
    /// where the server refuses them.
    pub fn save_prompt(&mut self, cx: &mut Context<Self>) {
        let Some(editor) = self.editor.take() else {
            return;
        };
        let of = PromptOf::Model(editor.model_id);
        let title = cx.l10n().model_system_prompt_title(&editor.model_name);
        let prompt = self.prompt_input.read(cx).value().to_string();
        self.stores.prompts.update(cx, |p, cx| {
            p.on_page.insert(of.clone());
            p.save(of, title, prompt, cx);
        });
        cx.notify();
    }

    /// Refused words are in their editor again, unless another one is open. Where theirs
    /// is, it says so and keeps what was typed since.
    fn show_refused(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(editor) = &mut self.editor {
            let of = PromptOf::Model(editor.model_id.clone());
            let prompts = self.stores.prompts.read(cx);
            let read = editor.prompt.as_ref().map(|p| p.prompt.as_str());
            // Opened before it was known whose the words are that wait, and nothing typed.
            if !prompts.on_page.contains(&of)
                && prompts.unsaved(&of, cx).is_some()
                && read == Some(self.prompt_input.read(cx).value().as_ref())
            {
                let (id, name) = (editor.model_id.clone(), editor.model_name.clone());
                self.edit_prompt(id, name, window, cx);
                return;
            }
            if prompts.on_page.contains(&of)
                && prompts.unsaved(&of, cx).is_some_and(|u| u.refused)
                && !editor.error
            {
                editor.error = true;
                cx.notify();
            }
            return;
        }
        if let Some(id) = self.stores.prompts.read(cx).refused_on_page(cx) {
            let named = self.models.as_ref().and_then(|list| {
                let model = list.models.iter().find(|m| m.id == id)?;
                Some(model.name.clone())
            });
            self.edit_prompt(id.clone(), named.unwrap_or(id), window, cx);
        }
    }

    /// No page says any more what becomes of a model's prompt.
    fn leaves_prompts(&self, cx: &mut App) {
        self.stores.prompts.update(cx, |p, _| {
            p.on_page.retain(|of| *of == PromptOf::Own);
        });
    }

    /// New Chats Go To, for an account that has folders.
    fn folder_group(
        &self,
        s: &AppSettingsDto,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let (choices, chosen) = self.folder_choices(s, l10n, cx)?;
        let title = l10n.new_chat_folder();
        let row = settings_row(
            chat_icon("new-chat-folder"),
            title.clone(),
            None,
            popup(
                NEW_CHAT_FOLDER_MENU,
                &title,
                choices,
                &chosen,
                false,
                window,
                cx,
            ),
            cx,
        )
        .into_any_element();
        let footer = Some(l10n.new_chat_folder_description().into());
        Some(settings_section(SharedString::default(), footer, vec![row], cx).into_any_element())
    }

    /// What New Chats Go To offers, and which of it is chosen.
    fn folder_choices(
        &self,
        s: &AppSettingsDto,
        l10n: &L10n,
        cx: &App,
    ) -> Option<(Vec<Choice>, String)> {
        let list = self.stores.chat_list.read(cx);
        let folders = list.folders_for_new_chats();
        // Also with none left that takes chats: it says No Folder then.
        if folders.is_empty() && !list.has_folders() {
            return None;
        }
        // One that is gone, or takes none any more, is none.
        let chosen = (s.new_chat_folder.clone())
            .filter(|id| folders.iter().any(|(folder, _)| folder == id))
            .unwrap_or_default();
        let mut choices = vec![Choice::new("", l10n.no_folder())];
        choices.extend(folders.into_iter().map(|(id, path)| Choice::new(id, path)));
        Some((choices, chosen))
    }

    fn composer_group(
        &self,
        s: &AppSettingsDto,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let rows = vec![
            self.switch_row(
                "send-on-enter",
                l10n.send_on_enter(),
                Some(l10n.desktop_send_on_enter_description()),
                s.send_on_enter,
                |v| AppSettingsPatch {
                    send_on_enter: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            self.switch_row(
                "composer-notes-button",
                l10n.show_composer_notes_button(),
                Some(l10n.show_composer_notes_button_description()),
                s.show_composer_notes_button,
                |v| AppSettingsPatch {
                    show_composer_notes_button: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            // Mobile's #1053: the empty message box names the selected model.
            self.switch_row(
                "model-name-in-composer",
                l10n.show_model_name_in_composer(),
                Some(l10n.show_model_name_in_composer_description()),
                s.show_model_name_in_composer,
                |v| AppSettingsPatch {
                    show_model_name_in_composer: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            self.temporary_row(s, l10n, cx),
        ];
        settings_section(SharedString::default(), None, rows, cx).into_any_element()
    }

    fn pills_group(
        &self,
        s: &AppSettingsDto,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let pills = self.pills.as_ref()?;
        let chosen = |id: &str| s.quick_pills.iter().any(|p| p == id);
        let count = pills.options.iter().filter(|o| chosen(&o.id)).count();
        let rows = pills
            .options
            .iter()
            .enumerate()
            .map(|(i, option)| {
                let label = match option.kind.as_str() {
                    "web" => l10n.web(),
                    "image" => l10n.image_gen(),
                    _ => option.name.clone(),
                };
                let on = chosen(&option.id);
                let view = cx.entity().downgrade();
                let id = option.id.clone();
                let toggle = Rc::new(move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                    let id = id.clone();
                    let _ = view.update(cx, |v, cx| v.toggle_pill(&id, cx));
                });
                settings_row(
                    None,
                    label.clone(),
                    None,
                    checkbox(
                        ElementId::NamedInteger("quick-pill".into(), i as u64),
                        label,
                        on,
                        toggle,
                        window,
                        cx,
                    ),
                    cx,
                )
                .into_any_element()
            })
            .collect();
        Some(
            settings_section(
                l10n.quick_actions_description(),
                Some(l10n.quick_actions_selected_count(count as i64).into()),
                rows,
                cx,
            )
            .into_any_element(),
        )
    }

    fn action_label(id: &str, l10n: &L10n) -> String {
        match id {
            "copy" => l10n.copy(),
            "tts" => l10n.tts_listen(),
            "regenerate" => l10n.regenerate(),
            "retry-without-effort" => l10n.retry_without_reasoning_effort(),
            "merge" => l10n.chat_merge_responses_action(),
            "usage" => l10n.usage_info(),
            "fork" => l10n.chat_branch_fork_chat(),
            "share" => l10n.share_system_sheet(),
            "delete" => l10n.delete(),
            other => other.to_string(),
        }
    }

    fn actions_group(
        &self,
        s: &AppSettingsDto,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let automatic = s.inline_message_actions.is_none();
        let view = cx.entity().downgrade();
        let auto_switch = Switch::new(
            "message-actions-automatic",
            l10n.message_actions_automatic(),
            automatic,
        )
        .on_click(Rc::new(move |_, _, cx| {
            let _ = view.update(cx, |v, cx| v.set_automatic(!automatic, cx));
        }));
        let mut rows = vec![
            settings_row(
                Some(IconName::WandSparkles),
                l10n.message_actions_automatic(),
                None,
                auto_switch,
                cx,
            )
            .into_any_element(),
        ];
        let mut extra = vec![];
        if !automatic {
            let inline = self.store().read(cx).inline_message_actions();
            // Below Responses, in their order; then the rest, in More.
            let mut order: Vec<String> = inline.clone();
            order.extend(
                s.message_actions
                    .iter()
                    .filter(|a| !inline.contains(a))
                    .cloned(),
            );
            order.retain(|id| listed(id, crate::shell::share::OFFERED));
            let shown_inline: Vec<&String> = inline
                .iter()
                .filter(|id| listed(id, crate::shell::share::OFFERED))
                .collect();
            for (i, id) in order.iter().enumerate() {
                let on = inline.contains(id);
                let label = Self::action_label(id, l10n);
                let pos = shown_inline.iter().position(|a| *a == id);
                let mut trailing = div().flex().items_center().gap(px(4.));
                if let Some(pos) = pos {
                    for (by, icon, text, enabled) in [
                        (
                            -1isize,
                            IconName::ChevronUp,
                            l10n.desktop_move_up(),
                            pos > 0,
                        ),
                        (
                            1,
                            IconName::ChevronDown,
                            l10n.desktop_move_down(),
                            pos + 1 < shown_inline.len(),
                        ),
                    ] {
                        let view = cx.entity().downgrade();
                        let action = id.clone();
                        trailing = trailing.child(
                            IconButton::new(
                                ElementId::Name(format!("move-{by}-{id}").into()),
                                icon,
                                format!("{text}: {label}"),
                            )
                            .size(24., 13.)
                            .disabled(!enabled)
                            .on_click(Rc::new(move |_, _, cx| {
                                let action = action.clone();
                                let _ = view.update(cx, |v, cx| v.move_action(&action, by, cx));
                            })),
                        );
                    }
                }
                let view = cx.entity().downgrade();
                let action = id.clone();
                trailing = trailing.child(checkbox(
                    ElementId::NamedInteger("message-action".into(), i as u64),
                    label.clone(),
                    on,
                    Rc::new(move |_, _, cx| {
                        let action = action.clone();
                        let _ = view.update(cx, |v, cx| v.toggle_action(&action, cx));
                    }),
                    window,
                    cx,
                ));
                let subtitle = if on {
                    l10n.message_actions_inline()
                } else {
                    l10n.more()
                };
                rows.push(
                    settings_row(None, label, Some(subtitle.into()), trailing, cx)
                        .into_any_element(),
                );
            }
            let view = cx.entity().downgrade();
            extra.push(
                controls::buttons(vec![
                    Button::new("message-actions-reset", l10n.message_actions_reset())
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = view.update(cx, |v, cx| v.set_automatic(true, cx));
                        }))
                        .into_any_element(),
                ])
                .into_any_element(),
            );
        }
        div()
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(settings_section(
                l10n.message_actions_title(),
                Some(l10n.desktop_message_actions_footer().into()),
                rows,
                cx,
            ))
            .children(extra)
            .into_any_element()
    }

    fn prompts_group(
        &self,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let models = self.models.as_ref()?;
        if models.models.is_empty() {
            return None;
        }
        let mut rows = vec![];
        for (i, model) in models.models.iter().enumerate() {
            let view = cx.entity().downgrade();
            let (id, name) = (model.id.clone(), model.name.clone());
            let open = self.editor.as_ref().is_some_and(|e| e.model_id == model.id);
            rows.push(
                settings_row(
                    None,
                    model.name.clone(),
                    model.connection.clone().map(SharedString::from),
                    Button::new(
                        ElementId::NamedInteger("model-prompt".into(), i as u64),
                        l10n.desktop_edit_ellipsis(),
                    )
                    .disabled(open)
                    .on_click(Rc::new(move |_, window, cx| {
                        let (id, name) = (id.clone(), name.clone());
                        let _ = view.update(cx, |v, cx| v.edit_prompt(id, name, window, cx));
                    })),
                    cx,
                )
                .into_any_element(),
            );
        }
        let mut out = div().flex().flex_col().gap(px(12.)).child(settings_section(
            l10n.prompt_overrides_title(),
            Some(
                l10n.accessible_models_count(models.models.len() as i64)
                    .into(),
            ),
            rows,
            cx,
        ));
        if let Some(editor) = &self.editor {
            out = out.child(self.prompt_editor(editor, l10n, window, cx));
        }
        Some(out.into_any_element())
    }

    fn prompt_editor(
        &self,
        editor: &PromptEditor,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let writable = editor.prompt.as_ref().is_some_and(|p| p.writable);
        let editable = editor.prompt.as_ref().is_none_or(|p| p.editable);
        let title = l10n.model_system_prompt_title(&editor.model_name);
        let error = editor.error.then(|| match &editor.prompt {
            None => l10n.desktop_action_failed(),
            Some(_) => l10n.words_not_saved(&title),
        });
        let note: Option<SharedString> = match &editor.prompt {
            _ if error.is_some() => None,
            None => Some(l10n.desktop_loading().into()),
            Some(p) if !p.editable => Some(l10n.model_no_editable_server_record().into()),
            Some(p) if !p.writable => Some(l10n.model_no_write_access_description().into()),
            Some(_) => Some(l10n.model_system_prompt_editor_description().into()),
        };
        let view = cx.entity().downgrade();
        let cancel = Button::new("model-prompt-cancel", l10n.cancel()).on_click(Rc::new({
            let view = view.clone();
            move |_, _, cx| {
                let _ = view.update(cx, |v, cx| {
                    if let Some(editor) = v.editor.take() {
                        let of = PromptOf::Model(editor.model_id);
                        v.stores.prompts.update(cx, |p, cx| p.let_go(&of, cx));
                    }
                    cx.notify();
                });
            }
        }));
        let save = Button::new("model-prompt-save", l10n.save())
            .primary()
            .disabled(!writable)
            .on_click(Rc::new(move |_, _, cx| {
                let _ = view.update(cx, |v, cx| v.save_prompt(cx));
            }));
        let mut body = div().p(px(12.)).flex().flex_col().gap(px(10.));
        if editable {
            body = body.child(
                div()
                    .w_full()
                    .child(Textarea::new(&self.prompt_input).disabled(!writable)),
            );
        }
        let _ = (window, &t);
        let section = settings_section(
            title,
            note,
            vec![
                body.into_any_element(),
                div()
                    .px(px(12.))
                    .pb(px(12.))
                    .child(controls::buttons(vec![
                        cancel.into_any_element(),
                        save.into_any_element(),
                    ]))
                    .into_any_element(),
            ],
            cx,
        );
        div()
            .debug_selector(|| "model-prompt-editor".into())
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(section)
            .children(error.map(|error| forms::form_error("model-prompt-error", error, cx)))
            .into_any_element()
    }
}

/// Remote Content: the sites whose pictures and PDF previews load without
/// a click (Always Load Images from …), each with Remove. Kept on this Mac
/// for every account (see `prefs::Preferences::remote_image_hosts`).
fn remote_content_section(l10n: &crate::l10n::L10n, cx: &mut Context<ChatsPane>) -> AnyElement {
    let Some(settings) = cx
        .try_global::<crate::AppState>()
        .map(|s| s.settings.clone())
    else {
        return div().into_any_element();
    };
    let hosts = settings.read(cx).prefs.remote_image_hosts.clone();
    let t = cx.conduit().clone();
    let rows: Vec<AnyElement> = if hosts.is_empty() {
        vec![
            div()
                .id("remote-content-none")
                .w_full()
                .min_h(px(t.metrics.row_height + 16.))
                .px(px(12.))
                .flex()
                .items_center()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(l10n.desktop_remote_content_none()))
                .into_any_element(),
        ]
    } else {
        hosts
            .iter()
            .enumerate()
            .map(|(i, host)| {
                let settings = settings.clone();
                let forget = host.clone();
                let remove = Button::new(
                    ElementId::Name(format!("remote-content-remove-{i}").into()),
                    l10n.desktop_remove_site(),
                )
                .on_click(Rc::new(move |_, _, cx| {
                    settings.update(cx, |s, cx| s.forget_image_host(&forget, cx));
                }));
                settings_row(None, host.clone(), None, remove, cx).into_any_element()
            })
            .collect()
    };
    settings_section(
        l10n.desktop_remote_content(),
        Some(
            if hosts.is_empty() {
                l10n.desktop_remote_content_footer_empty()
            } else {
                l10n.desktop_remote_content_footer()
            }
            .into(),
        ),
        rows,
        cx,
    )
    .into_any_element()
}

impl Render for ChatsPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let s = self.store().read(cx).settings().clone();
        let signed_in = self.signed_in(cx);
        let mut sections = vec![self.composer_group(&s, &l10n, cx)];
        sections.extend(self.folder_group(&s, &l10n, window, cx));
        if signed_in && let Some(pills) = self.pills_group(&s, &l10n, window, cx) {
            sections.push(pills);
        }
        sections.push(self.actions_group(&s, &l10n, window, cx));
        if signed_in && !self.tool_sign_ins.read(cx).is_empty() {
            sections.push(self.tool_sign_ins.clone().into_any_element());
        }
        sections.push(
            settings_section(
                SharedString::default(),
                None,
                vec![
                    self.switch_row(
                        "citation-titles",
                        l10n.citation_show_titles(),
                        Some(l10n.citation_show_titles_description()),
                        s.citation_show_titles,
                        |v| AppSettingsPatch {
                            citation_show_titles: Some(v),
                            ..Default::default()
                        },
                        cx,
                    ),
                    // The phone's Highlight Citations (its Appearance page
                    // has it beside the titles switch).
                    self.switch_row(
                        "citation-background",
                        l10n.citation_background(),
                        Some(l10n.citation_background_description()),
                        s.citation_background,
                        |v| AppSettingsPatch {
                            citation_background: Some(v),
                            ..Default::default()
                        },
                        cx,
                    ),
                    self.switch_row(
                        "computer-enabled",
                        l10n.computer_title(),
                        Some(l10n.computer_enabled_description()),
                        s.computer_enabled,
                        |v| AppSettingsPatch {
                            computer_enabled: Some(v),
                            ..Default::default()
                        },
                        cx,
                    ),
                ],
                cx,
            )
            .into_any_element(),
        );
        let interface = self.stores.interface.read(cx).settings().clone();
        self.sizes.sync(&interface, window, cx);
        let stores = self.stores.clone();
        sections.extend(super::interface::chat_sections(
            &self.stores.interface,
            &self.sizes,
            Rc::new(move |window, cx| {
                crate::views::chat_settings::open_defaults(stores.clone(), window, cx)
            }),
            &l10n,
            window,
            cx,
        ));
        // The side pane's switch, where the side pane is offered (the Mac).
        if crate::views::side_pane::OFFERED
            && let Some(settings) = cx
                .try_global::<crate::AppState>()
                .map(|s| s.settings.clone())
        {
            sections.push(super::interface::detect_artifacts_section(
                &self.stores.interface,
                &settings,
                &l10n,
                cx,
            ));
        }
        sections.push(remote_content_section(&l10n, cx));
        if signed_in && let Some(prompts) = self.prompts_group(&l10n, window, cx) {
            sections.push(prompts);
        }
        sections.push(
            settings_section(
                SharedString::default(),
                Some(l10n.advanced_features_footer().into()),
                vec![self.switch_row(
                    "advanced-features",
                    l10n.advanced_features(),
                    Some(l10n.advanced_features_description()),
                    s.advanced_features_enabled,
                    |v| AppSettingsPatch {
                        advanced_features_enabled: Some(v),
                        ..Default::default()
                    },
                    cx,
                )],
                cx,
            )
            .into_any_element(),
        );
        div().flex().flex_col().gap(px(22.)).children(sections)
    }
}

/// Whether Message Actions lists action `id` on an OS with a Share menu
/// (`share_menu`) or without: Share… only where there is one.
fn listed(id: &str, share_menu: bool) -> bool {
    share_menu || id != crate::views::chat::actions::MessageAction::Share.id()
}

/// `inline` with `id` moved `by` places among the actions listed: one not
/// listed here (Share… off the Mac) keeps its place for the Mac. None when
/// it is not listed inline or would move past either end.
fn moved_action(inline: &[String], id: &str, by: isize, share_menu: bool) -> Option<Vec<String>> {
    let shown: Vec<usize> = (0..inline.len())
        .filter(|&i| listed(&inline[i], share_menu))
        .collect();
    let at = shown.iter().position(|&i| inline[i] == id)?;
    let to = usize::try_from(at as isize + by)
        .ok()
        .filter(|&to| to < shown.len())?;
    let mut moved = inline.to_vec();
    moved.swap(shown[at], shown[to]);
    Some(moved)
}

/// A Chat switch's glyph by its id; the option under Show Citation Page
/// Titles takes none of its own.
fn chat_icon(id: &str) -> Option<IconName> {
    Some(match id {
        "send-on-enter" => IconName::CornerDownLeft,
        "composer-notes-button" => IconName::NotebookPen,
        "model-name-in-composer" => IconName::Cpu,
        "temporary-by-default" => IconName::ClockFading,
        "new-chat-folder" => IconName::Folder,
        "citation-titles" => IconName::Link,
        "computer-enabled" => IconName::Monitor,
        "advanced-features" => IconName::FlaskConical,
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    /// Off the Mac Share… is not listed, and a move goes past it to the next
    /// action listed, keeping its place for the Mac; on the Mac it moves as
    /// any other.
    #[test]
    fn a_move_steps_over_an_action_not_listed() {
        let ids = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let inline = ids(&["copy", "share", "regenerate"]);
        assert!(!listed("share", false) && listed("share", true));
        assert_eq!(
            moved_action(&inline, "regenerate", -1, false),
            Some(ids(&["regenerate", "share", "copy"]))
        );
        assert_eq!(
            moved_action(&inline, "copy", 1, false),
            Some(ids(&["regenerate", "share", "copy"]))
        );
        assert_eq!(moved_action(&inline, "copy", -1, false), None);
        assert_eq!(moved_action(&inline, "regenerate", 1, false), None);
        assert_eq!(moved_action(&inline, "share", 1, false), None);
        assert_eq!(
            moved_action(&inline, "regenerate", -1, true),
            Some(ids(&["copy", "regenerate", "share"]))
        );
    }

    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A tool added on the server is offered without opening Settings again,
    /// also when the list asked for before it answers last, and once a server
    /// that was away is back.
    #[gpui_kit::test]
    fn quick_actions_follow_the_servers_tools(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let offers = |names: &[&str]| {
            let option = |n: &&str| serde_json::json!({"id": n, "kind": "tool", "name": n});
            let options: Vec<_> = names.iter().map(option).collect();
            let answer = serde_json::json!({ "options": options });
            daemon.on::<methods::SettingsQuickPills>(move |_| Ok(answer.clone()));
        };
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (connection, session) = (stores.connection.clone(), stores.session.clone());
        offers(&["ferry"]);
        let (view, vcx) = cx.add_window_view(move |window, cx| ChatsPane::new(stores, window, cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |p, _| {
                let options = &p.pills.as_ref().unwrap().options;
                options.iter().map(|o| o.name.clone()).collect::<Vec<_>>()
            })
        };
        assert_eq!(shown(vcx), ["ferry"]);

        let changed = |vcx: &mut gpui_kit::VisualTestContext| {
            connection.update(vcx, |_, cx| {
                cx.emit(ConnectionEvent::Daemon(Box::new(Event::ModelsChanged)))
            });
            vcx.run_until_parked();
        };
        let late = daemon.hold_one::<methods::SettingsQuickPills>(0);
        changed(vcx);
        offers(&["ferry", "lamp"]);
        changed(vcx);
        assert_eq!(shown(vcx), ["ferry", "lamp"]);
        late.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ["ferry", "lamp"]);

        // The list of models takes its time: the tools don't wait for it.
        let slow = daemon.hold::<methods::ModelsList>();
        offers(&["ferry", "lamp", "tide"]);
        changed(vcx);
        assert_eq!(shown(vcx), ["ferry", "lamp", "tide"]);
        slow.release();

        // The server was away, and has another tool now.
        offers(&["tide"]);
        session.update(vcx, |_, cx| cx.emit(SessionEvent::ServerBack));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ["tide"]);
        // The Mac slept, and the server has one more.
        offers(&["tide", "lamp"]);
        connection.update(vcx, |_, cx| cx.emit(ConnectionEvent::Reachable));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ["tide", "lamp"]);
    }

    /// The page is kept while Settings is open: coming back to it asks for
    /// the tools and the sign-ins again.
    #[gpui_kit::test]
    fn coming_back_to_chat_asks_the_server_again(cx: &mut TestAppContext) {
        use super::super::{SettingsStore, SettingsView, Tab};
        let daemon = FakeDaemon::new();
        let serve = |name: &str| {
            let pills = serde_json::json!({
                "options": [{"id": "t1", "kind": "tool", "name": name}]
            });
            daemon.on::<methods::SettingsQuickPills>(move |_| Ok(pills.clone()));
        };
        serve("Ferry");
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, Tab::Chats, window, cx)
        });
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |v, cx| {
                let pills = &v.chats.as_ref().unwrap().read(cx).pills;
                pills.as_ref().unwrap().options[0].name.clone()
            })
        };
        assert_eq!(shown(vcx), "Ferry");
        let sign_ins = || daemon.calls::<methods::ComposerOptions>().len();
        let asked = sign_ins();

        serve("Ferry times");
        view.update(vcx, |v, cx| v.show_tab(Tab::Audio, cx));
        vcx.run_until_parked();
        assert_eq!((shown(vcx).as_str(), sign_ins()), ("Ferry", asked));
        view.update(vcx, |v, cx| v.show_tab(Tab::Chats, cx));
        vcx.run_until_parked();
        assert_eq!(
            (shown(vcx).as_str(), sign_ins()),
            ("Ferry times", asked + 1)
        );
    }

    #[gpui_kit::test]
    fn a_late_prompt_never_lands_in_another_models_editor(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::SettingsModelPrompt>(|p| {
            let id = p["modelId"].as_str().unwrap_or_default().to_string();
            Ok(serde_json::json!({
                "modelId": id, "editable": true, "writable": true,
                "prompt": format!("Prompt of {id}"),
            }))
        });
        let held = daemon.hold_one::<methods::SettingsModelPrompt>(0);
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) = cx.add_window_view(move |window, cx| ChatsPane::new(stores, window, cx));
        view.update_in(vcx, |p, window, cx| {
            p.edit_prompt("alpha".into(), "Alpha".into(), window, cx);
            p.edit_prompt("beta".into(), "Beta".into(), window, cx);
        });
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |p, cx| {
            let editor = p.editor.as_ref().unwrap();
            assert_eq!(editor.model_id, "beta");
            assert_eq!(
                editor.prompt.as_ref().map(|p| p.model_id.as_str()),
                Some("beta")
            );
            assert_eq!(p.prompt_input.read(cx).value(), "Prompt of beta");
        });
    }

    /// A model's prompt is saved at the press, its editor gone. Refused, the editor is
    /// there again with the words, or that is said where another one is open, and the
    /// words wait for that model's.
    #[gpui_kit::test]
    fn a_refused_prompt_is_in_its_editor_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::SettingsModelPrompt>(|p| {
            Ok(serde_json::json!({
                "modelId": p["modelId"], "editable": true, "writable": true, "prompt": "Old",
            }))
        });
        daemon.on::<methods::SettingsSetModelPrompt>(|_| {
            Err(conduit_daemon::protocol::error("server.error", "no"))
        });
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            crate::stores::prompts::wire(&stores, cx);
            stores
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| ChatsPane::new(s, window, cx));
        vcx.run_until_parked();
        let open = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            view.update_in(vcx, |p, window, cx| {
                p.edit_prompt(id.into(), id.into(), window, cx)
            });
            vcx.run_until_parked();
        };
        let save = |text: &str, vcx: &mut gpui_kit::VisualTestContext| {
            view.update_in(vcx, |p, window, cx| {
                p.prompt_input
                    .update(cx, |i, cx| i.set_value(text.to_string(), window, cx));
                p.save_prompt(cx);
            });
            vcx.run_until_parked();
        };
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |p, cx| {
                let editor = p.editor.as_ref()?;
                let text = p.prompt_input.read(cx).value().to_string();
                Some((editor.model_id.clone(), text, editor.error))
            })
        };
        let told = |vcx: &mut gpui_kit::VisualTestContext| {
            stores.toasts.read_with(vcx, |t, _| t.toasts.len())
        };
        let of = |id: &str, text: &str, error| Some((id.to_string(), text.to_string(), error));
        let sign_in = |vcx: &mut gpui_kit::VisualTestContext| {
            use crate::stores::accounts::tests::{account, list};
            let list = list(vec![account("a", "Avery", true, true)]);
            (stores.accounts).update(vcx, |a, cx| a.adopt(list, cx));
            vcx.run_until_parked();
        };
        sign_in(vcx);
        open("alpha", vcx);
        assert_eq!(shown(vcx), of("alpha", "Old", false));
        let held = daemon.hold::<methods::SettingsSetModelPrompt>();
        save("Be curt.", vcx);
        assert_eq!(shown(vcx), None);
        // Opened again meanwhile, it has the words on their way.
        open("alpha", vcx);
        assert_eq!(shown(vcx), of("alpha", "Be curt.", false));
        save("Be curt.", vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), of("alpha", "Be curt.", true));
        assert_eq!(told(vcx), 0);

        // Refused with its editor open again: that says it.
        let held = daemon.hold::<methods::SettingsSetModelPrompt>();
        save("Be brief.", vcx);
        open("alpha", vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), of("alpha", "Be brief.", true));
        assert_eq!(told(vcx), 0);

        let held = daemon.hold::<methods::SettingsSetModelPrompt>();
        save("Be kind.", vcx);
        open("beta", vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), of("beta", "Old", false));
        let told = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts[0].message.clone());
        assert_eq!(
            told,
            "“alpha System Prompt” wasn't saved. Your words are still there."
        );
        open("alpha", vcx);
        assert_eq!(shown(vcx), of("alpha", "Be kind.", true));

        // Opened while it isn't known whose they are, the editor has them once it is.
        stores.accounts.update(vcx, |a, cx| {
            a.on_daemon(None);
            a.reset(cx);
        });
        open("alpha", vcx);
        assert_eq!(shown(vcx), of("alpha", "Old", false));
        sign_in(vcx);
        assert_eq!(shown(vcx), of("alpha", "Be kind.", true));

        // So it has where the server's own is read only after that.
        stores.accounts.update(vcx, |a, cx| {
            a.on_daemon(None);
            a.reset(cx);
        });
        let read = daemon.hold::<methods::SettingsModelPrompt>();
        open("alpha", vcx);
        sign_in(vcx);
        read.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), of("alpha", "Be kind.", true));
    }

    /// New Chats Go To follows the sidebar's folders. One that is gone, or takes
    /// no new chat any more, reads No Folder, which stays to be seen when no
    /// other folder is left.
    #[gpui_kit::test]
    fn the_folder_of_new_chats_follows_the_folders(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let folders = |folders: serde_json::Value| {
            serde_json::from_value(serde_json::json!({
                "chats": [], "folders": folders, "foldersEnabled": false
            }))
            .unwrap()
        };
        let boats = |can_write: bool| serde_json::json!({"id": "f-1", "name": "Boats", "canWrite": can_write});
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let s = stores.clone();
        let (view, vcx) = cx.add_window_view(move |window, cx| ChatsPane::new(s, window, cx));
        let drawn = std::rc::Rc::new(std::cell::Cell::new(0));
        let count = drawn.clone();
        let _watch = vcx.update(|_, cx| cx.observe(&view, move |_, _| count.set(count.get() + 1)));
        let settings = AppSettingsDto {
            new_chat_folder: Some("f-1".into()),
            ..Default::default()
        };
        for (listed, shown) in [
            (serde_json::json!([]), None),
            (
                serde_json::json!([boats(true)]),
                Some((vec!["No Folder", "Boats"], "f-1")),
            ),
            (
                serde_json::json!([boats(false)]),
                Some((vec!["No Folder"], "")),
            ),
        ] {
            daemon.returns::<methods::ChatsList>(folders(listed.clone()));
            let before = drawn.get();
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            assert!(drawn.get() > before, "{listed}: not drawn anew");
            let found = view.read_with(vcx, |v, cx| {
                v.folder_choices(&settings, cx.l10n(), cx)
                    .map(|(choices, chosen)| {
                        (
                            choices.into_iter().map(|c| c.label).collect::<Vec<_>>(),
                            chosen,
                        )
                    })
            });
            let shown = shown
                .map(|(labels, id)| (labels.iter().map(|l| l.to_string()).collect(), id.into()));
            assert_eq!(found, shown, "{listed}");
        }
    }
}
