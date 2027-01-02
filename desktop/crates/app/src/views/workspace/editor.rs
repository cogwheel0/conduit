//! What every workspace editor shares: the events it sends the pane, the
//! frame around its form (a heading with the item's name and its Share
//! Access… and More buttons, the form scrolling under it, Revert and Save
//! along the bottom edge), and the error words.

use std::cell::RefCell;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::kit::{Button, IconButton};
use conduit_protocol::{ErrorCode, RpcError, WorkspaceDetail, WorkspaceItem, WorkspaceRef};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Entity, FontWeight, Role, SharedString, WeakEntity, Window, div, px,
    relative,
};

use super::{ItemCommand, WorkspaceMenu, WorkspacePane, display_name};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::navigation::WorkspaceSection;
use crate::views::chat::error_words::refusal_text;
use crate::views::chat_pane::send_refusal::or_by_code;
use crate::views::status::{EndRoom, with_notice};
use crate::views::{forms, not_loaded};

/// What an editor tells the pane.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EditorEvent {
    /// The editor shows its item as it was read.
    Adopted,
    /// A new item was made, with this id.
    Created(String),
    /// The item was saved.
    Saved(String),
    /// The item was deleted from its editor.
    Deleted(String),
    /// A new item's editor was cancelled.
    Closed,
}

/// The editor of one item.
pub trait ItemEditor {
    /// The item it edits; None while it makes a new one.
    fn item_id(&self) -> Option<String>;
    /// The item it edits, while that wasn't read, or not yet: there is no form
    /// then.
    fn unread(&self) -> Option<&String>;
    /// The form differs from what was loaded.
    fn is_dirty(&self, cx: &App) -> bool;
    /// Reads the item again.
    fn reload(&mut self, window: &mut Window, cx: &mut Context<Self>)
    where
        Self: Sized;
    /// Saves (or makes) the item.
    fn save(&mut self, window: &mut Window, cx: &mut Context<Self>)
    where
        Self: Sized;
    /// A pop-up of its form picked `value`.
    fn on_choice(
        &mut self,
        action: &crate::actions::SettingsChoice,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) where
        Self: Sized;
}

/// The id of the item `detail` holds.
pub fn detail_id(detail: &WorkspaceDetail) -> Option<String> {
    detail
        .model
        .as_ref()
        .map(|m| m.id.clone())
        .or_else(|| detail.knowledge.as_ref().map(|k| k.id.clone()))
        .or_else(|| detail.prompt.as_ref().map(|p| p.id.clone()))
        .or_else(|| detail.tool.as_ref().map(|t| t.id.clone()))
        .or_else(|| detail.skill.as_ref().map(|s| s.id.clone()))
}

/// [`refused_text`] for a call with no sentence of its own.
pub fn failure_text(e: &RpcError, l: &L10n) -> String {
    refused_text(e, l.error_message(), l)
}

/// What a failed workspace call says: that the server wasn't reached or the
/// session ended, where that is why; else that `what` did not work, with the
/// server's own reason when it gave one (a taken id, a limit).
pub fn refused_text(e: &RpcError, what: String, l: &L10n) -> String {
    if crate::stores::rpc::file_needs_https(e) {
        return l.server_takes_files_https_only();
    }
    let sentence = match e.code.as_str() {
        "rpc.unauthorized" | "auth.unauthorized" => l.desktop_workspace_denied(),
        "rpc.notFound" | "resource.notFound" => l.desktop_workspace_not_found(),
        _ => {
            let reason = e.args.get("reason").map(String::as_str);
            let failed = l.desktop_action_failed();
            let why = or_by_code(failed.clone(), Some(&e.code), reason, l);
            if why == failed { what } else { why }
        }
    };
    refusal_text(sentence, e, l)
}

/// What reading `item` gave, or why it wasn't read. The session looks for a
/// server that wasn't reached from then on, and says when it is there
/// ([`WorkspacePane::read_failed_again`]).
pub fn item_read(
    result: Result<WorkspaceDetail, RpcError>,
    item: WorkspaceRef,
    stores: &Stores,
    cx: &mut App,
) -> Result<WorkspaceDetail, String> {
    stores.session.update(cx, |s, cx| match &result {
        Ok(_) => s.item_read(&item),
        Err(e) => {
            log::warn!("workspace.get {:?}: {e}", item.kind);
            if e.code == ErrorCode::ConnectionFailed {
                s.look_for_server(item, cx);
            }
        }
    });
    result.map_err(|e| failure_text(&e, cx.l10n()))
}

/// A form row with its label over a full-width control (a text area, the
/// code editor), as Mail's signature editor.
pub fn stacked_row(
    label: impl Into<SharedString>,
    control: impl IntoElement,
    help: Option<SharedString>,
    cx: &App,
) -> gpui_kit::Div {
    let t = cx.conduit().clone();
    div()
        .w_full()
        .p(px(12.))
        .flex()
        .flex_col()
        .gap(px(6.))
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text)
                .child(label.into()),
        )
        .child(control)
        .when_some(help, |d, h| {
            d.child(
                div()
                    .text_size(px(t.metrics.small))
                    .line_height(relative(1.35))
                    .text_color(t.roles.text_subtle)
                    .child(h),
            )
        })
}

/// A section heading over a group of rows in an editor.
pub fn group_heading(text: impl Into<SharedString>, cx: &App) -> gpui_kit::Stateful<gpui_kit::Div> {
    let t = cx.conduit();
    let text = text.into();
    conduit_components::views::kit::heading(
        gpui_kit::ElementId::Name(format!("editor-group-heading-{text}").into()),
        text,
        2,
        t.metrics.small + 0.5,
        FontWeight::SEMIBOLD,
        t.roles.text_subtle,
    )
    .px(px(12.))
    .pt(px(6.))
}

/// The frame's state, from the editor.
pub struct Frame {
    pub section: WorkspaceSection,
    pub title: String,
    pub subtitle: Option<String>,
    /// The item as listed, for the More menu; None while new.
    pub item: Option<WorkspaceItem>,
    pub dirty: bool,
    pub saving: bool,
    /// The default button may run (required fields filled).
    pub can_save: bool,
    pub read_only: bool,
    pub creating: bool,
    /// [`ItemEditor::unread`]: in place of the form stands `failure` with Try
    /// Again, or that it loads.
    pub unread: Option<String>,
    /// What the list called it last: a search or a filter leaves it out.
    pub listed: Rc<RefCell<Option<String>>>,
    pub failure: Option<String>,
    /// The body's scroll position, when the editor keeps one (to bring a
    /// section into view).
    pub scroll: Option<gpui_kit::ScrollHandle>,
}

/// The item of `section` that `detail` holds, as the pane lists it, or as
/// `detail` says.
pub fn listed_item(
    pane: &WeakEntity<WorkspacePane>,
    section: WorkspaceSection,
    detail: &WorkspaceDetail,
    cx: &App,
) -> Option<WorkspaceItem> {
    let id = detail_id(detail)?;
    let listed = pane.upgrade().and_then(|p| {
        p.read(cx)
            .lists
            .get(&section)
            .and_then(|l| l.item(&id))
            .cloned()
    });
    Some(listed.unwrap_or_else(|| {
        let (name, active, hidden) = match section {
            WorkspaceSection::Models => detail
                .model
                .as_ref()
                .map(|m| (m.name.clone(), Some(m.active), m.hidden))
                .unwrap_or_default(),
            WorkspaceSection::Knowledge => detail
                .knowledge
                .as_ref()
                .map(|k| (k.name.clone(), None, false))
                .unwrap_or_default(),
            WorkspaceSection::Prompts => detail
                .prompt
                .as_ref()
                .map(|p| (p.name.clone(), Some(p.active), false))
                .unwrap_or_default(),
            WorkspaceSection::Tools => detail
                .tool
                .as_ref()
                .map(|t| (t.name.clone(), t.active, false))
                .unwrap_or_default(),
            WorkspaceSection::Skills => detail
                .skill
                .as_ref()
                .map(|s| (s.name.clone(), Some(s.active), false))
                .unwrap_or_default(),
        };
        WorkspaceItem {
            kind: super::kind_of(section),
            id,
            name,
            subtitle: None,
            owner_name: detail.owner_name.clone(),
            write_access: detail.write_access,
            active,
            public: false,
            updated_at_ms: detail.updated_at_ms,
            tags: vec![],
            external: detail.knowledge.as_ref().is_some_and(|k| k.external),
            hidden,
            function_count: None,
        }
    }))
}

/// What an editor runs from the frame's buttons.
pub type EditorFn<V> = Rc<dyn Fn(&mut V, &mut Window, &mut Context<V>)>;

/// Draws an editor: its heading, `body` (rows and groups, scrolling), and
/// the buttons along the bottom. `revert` (Cancel for a new item) and
/// `save` run the editor's.
#[allow(clippy::too_many_arguments)]
pub fn frame<V: ItemEditor + 'static>(
    id: &'static str,
    frame: Frame,
    pane: WeakEntity<WorkspacePane>,
    body: Vec<AnyElement>,
    revert: EditorFn<V>,
    save: EditorFn<V>,
    cx: &mut Context<V>,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let l = cx.l10n().clone();
    let section = frame.section;
    let unread = frame.unread.is_some();
    // Headed as the list calls it, while it says nothing of itself.
    let listed = frame.unread.as_ref().and_then(|id| {
        let pane = pane.upgrade()?;
        if let Some(item) = pane.read(cx).lists.get(&section)?.item(id) {
            *frame.listed.borrow_mut() = Some(display_name(item));
        }
        frame.listed.borrow().clone()
    });
    let title = listed.unwrap_or_else(|| frame.title.clone());
    let item = frame.item.clone();
    let commands: Vec<Option<(String, ItemCommand)>> = match (&item, pane.upgrade()) {
        (Some(item), Some(p)) => p
            .read(cx)
            .item_commands(section, item, &l)
            .into_iter()
            .filter(|c| !matches!(c, Some((_, ItemCommand::Edit))))
            .collect(),
        _ => vec![],
    };
    let shareable = commands
        .iter()
        .any(|c| matches!(c, Some((_, ItemCommand::Share))));
    let item_id = item.as_ref().map(|i| i.id.clone()).unwrap_or_default();
    let heading = div()
        .flex_none()
        .px(px(24.))
        .pt(px(14.))
        .pb(px(10.))
        .flex()
        .items_start()
        .gap(px(10.))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .flex_col()
                .gap(px(2.))
                .child(
                    div()
                        .id("workspace-editor-title")
                        .role(Role::Heading)
                        .truncate()
                        .text_size(px(t.metrics.body + 4.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(r.text)
                        .child(title.clone()),
                )
                .when_some(frame.subtitle.clone(), |d, s| {
                    d.child(
                        div()
                            .truncate()
                            .text_size(px(t.metrics.small + 0.5))
                            .text_color(r.text_subtle)
                            .child(s),
                    )
                }),
        )
        .when(shareable, |d| {
            let action = WorkspaceMenu {
                section,
                id: item_id.clone(),
                command: ItemCommand::Share,
            };
            d.child(
                Button::new("workspace-editor-share", l.desktop_share_access_ellipsis())
                    .icon(IconName::Users)
                    .on_click(Rc::new(move |_, window, cx| {
                        window.dispatch_action(Box::new(action.clone()), cx)
                    })),
            )
        })
        .when(!commands.is_empty(), |d| {
            let id = item_id.clone();
            d.child(
                IconButton::new(
                    "workspace-editor-more",
                    IconName::Ellipsis,
                    l.workspace_editor_more_actions(),
                )
                .size(28., 15.)
                .on_click(Rc::new(move |e, window, cx| {
                    let mut menu = NativeMenu::new();
                    for entry in commands.clone() {
                        menu = match entry {
                            Some((label, command)) => menu.menu(
                                label,
                                Box::new(WorkspaceMenu {
                                    section,
                                    id: id.clone(),
                                    command,
                                }),
                            ),
                            None => menu.separator(),
                        };
                    }
                    menu.show(e.position(), window, cx);
                })),
            )
        });
    // In the bar with Save, which stays in view however long the form is. The
    // server's own reason can be long too: that scrolls.
    let failure = (frame.failure.clone()).filter(|_| !unread).map(|failure| {
        div()
            .id("workspace-editor-why")
            .mx(px(24.))
            .flex_none()
            .max_h(px(108.))
            .overflow_y_scroll()
            .child(
                forms::form_error("workspace-editor-failure", failure, cx)
                    .debug_selector(|| "workspace-editor-failure".into()),
            )
    });
    let scroll = div()
        .id(SharedString::from(format!("{id}-scroll")))
        .flex_1()
        .min_h_0()
        .overflow_y_scroll()
        .when_some(frame.scroll.clone(), |d, h| d.track_scroll(&h))
        .child(
            div()
                .w_full()
                .max_w(px(760.))
                .px(px(24.))
                .pb(px(24.) + EndRoom::of(cx))
                .flex()
                .flex_col()
                .gap(px(16.))
                .children(body),
        );
    let footer = (!frame.read_only && !unread).then(|| {
        let revert_view = cx.entity().downgrade();
        let save_view = cx.entity().downgrade();
        let revert_fn = revert.clone();
        let save_fn = save.clone();
        let left = if frame.creating {
            Button::new("workspace-editor-cancel", l.cancel())
                .disabled(frame.saving)
                .on_click(Rc::new(move |_, window, cx| {
                    let f = revert_fn.clone();
                    let _ = revert_view.update(cx, |v, cx| f(v, window, cx));
                }))
        } else {
            Button::new("workspace-editor-revert", l.desktop_workspace_revert())
                .disabled(!frame.dirty || frame.saving)
                .on_click(Rc::new(move |_, window, cx| {
                    let f = revert_fn.clone();
                    let _ = revert_view.update(cx, |v, cx| f(v, window, cx));
                }))
        };
        let label = if frame.saving {
            l.desktop_saving()
        } else if frame.creating {
            l.create()
        } else {
            l.save()
        };
        let edited = (frame.dirty && !frame.creating).then(|| {
            div()
                .id("workspace-editor-edited")
                .role(Role::Status)
                .flex()
                .items_center()
                .gap(px(6.))
                .text_size(px(t.metrics.small))
                .text_color(r.text_subtle)
                .child(icon(IconName::Pencil, 12., r.text_subtle))
                .says(l.desktop_workspace_edited())
                .into_any_element()
        });
        let save = Button::new("workspace-editor-save", label)
            .primary()
            .shortcut(crate::keymap::shown(&crate::keymap::area_stroke(
                crate::keymap::AreaKey::SaveWorkspaceItem,
            )))
            .disabled(!frame.can_save || frame.saving || (!frame.dirty && !frame.creating))
            .on_click(Rc::new(move |_, window, cx| {
                let f = save_fn.clone();
                let _ = save_view.update(cx, |v, cx| f(v, window, cx));
            }));
        footer_row(edited, left, save)
    });
    let bar = (failure.is_some() || footer.is_some()).then(|| {
        div()
            .debug_selector(|| "workspace-editor-bar".into())
            .flex_none()
            .py(px(12.))
            .flex()
            .flex_col()
            .gap(px(10.))
            .border_t_1()
            .border_color(r.divider)
            .children(failure)
            .children(footer)
    });
    let bar = with_notice(div().children(bar), cx);
    let save_key = save.clone();
    let key_view = cx.entity().downgrade();
    let retry = Rc::new(cx.listener(|v, _, window, cx| v.reload(window, cx)));
    div()
        .id(id)
        .role(Role::Form)
        .aria_label(SharedString::from(title))
        .size_full()
        .flex()
        .flex_col()
        // The grouped page tone, as Settings' and the sheets' forms: the
        // groups' cards show on it in light and dark.
        .bg(conduit_components::views::kit::grouped_tones(&t).0)
        // ⌘S saves, from any field of the form.
        .on_key_down(move |e: &gpui_kit::KeyDownEvent, window, cx| {
            let k = &e.keystroke;
            let m = &k.modifiers;
            if k.key == "s" && crate::keymap::held(m).only_primary() {
                if !unread {
                    let f = save_key.clone();
                    let _ = key_view.update(cx, |v, cx| f(v, window, cx));
                }
                cx.stop_propagation();
            }
        })
        .child(heading)
        .child(if unread {
            div()
                .flex_1()
                .flex()
                .items_center()
                .justify_center()
                .text_color(r.text_subtle)
                .map(|d| match frame.failure.clone() {
                    Some(why) => {
                        let line = not_loaded::line("workspace-editor-retry", why, retry, cx);
                        d.child(line.items_center().max_w(px(420.)).text_center())
                    }
                    None => d.child(l.desktop_loading()),
                })
                .into_any_element()
        } else {
            scroll.into_any_element()
        })
        .child(bar)
        .into_any_element()
}

/// The least a form's buttons have, in the smallest window with its sidebar open.
const LEAST_FOR_BUTTONS: f32 = 119.;

/// What a form ends with. In a narrow one the buttons stand below each other, the
/// margins give way, and then what the buttons say; a button is never cut.
fn footer_row(edited: Option<AnyElement>, left: Button, save: Button) -> gpui_kit::Div {
    let margin = || div().flex_basis(px(24.)).flex_shrink_1().min_w(px(12.));
    let whole = |button: Button| div().max_w_full().child(button.shrinks());
    div()
        .flex()
        .child(margin())
        .child(
            div()
                .flex_1()
                .min_w(px(LEAST_FOR_BUTTONS))
                .flex()
                .flex_wrap()
                .items_center()
                .justify_end()
                .gap(px(8.))
                .children(edited.map(|e| div().mr_auto().child(e)))
                .child(whole(left))
                .child(whole(save)),
        )
        .child(margin())
}

/// The subtitle under an item's name: its owner, and Read-only when the
/// account may only look.
pub fn subtitle(owner: Option<&str>, writable: bool, l: &L10n) -> Option<String> {
    let mut parts = vec![];
    if let Some(owner) = owner.filter(|o| !o.trim().is_empty()) {
        parts.push(l.desktop_workspace_owned_by(owner));
    }
    if !writable {
        parts.push(l.workspace_read_only_badge());
    }
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// Switches item `id` on or off through the pane (an editor's switch).
pub fn dispatch_toggle(section: WorkspaceSection, id: String, window: &mut Window, cx: &mut App) {
    window.dispatch_action(
        Box::new(WorkspaceMenu {
            section,
            id,
            command: ItemCommand::Toggle,
        }),
        cx,
    );
}

/// An input's text as typed.
pub fn value(state: &Entity<gpui_kit::component::input::InputState>, cx: &App) -> String {
    state.read(cx).value().to_string()
}

/// `item`'s name for messages.
pub fn item_name(item: &WorkspaceItem) -> String {
    display_name(item)
}

/// Splits comma-separated text into trimmed, non-empty parts.
pub fn split_list(text: &str) -> Vec<String> {
    text.split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

/// Editor tests' shared pieces.
#[cfg(test)]
pub mod bench {
    use conduit_protocol::{WorkspaceDetail, WorkspaceKind, WorkspaceSectionAccess};

    /// Rights to change a section.
    pub fn manage() -> WorkspaceSectionAccess {
        WorkspaceSectionAccess {
            manage: true,
            ..Default::default()
        }
    }

    /// Rights to change every section.
    pub fn manages_all() -> conduit_protocol::WorkspaceAccess {
        conduit_protocol::WorkspaceAccess {
            models: manage(),
            knowledge: manage(),
            prompts: manage(),
            tools: manage(),
            skills: manage(),
            allow_user_grants: false,
            admin: false,
        }
    }

    /// `kind`'s item as `workspace.get`/`save` answer it, from its JSON.
    pub fn detail(kind: WorkspaceKind, item: serde_json::Value) -> WorkspaceDetail {
        let field = match kind {
            WorkspaceKind::Models => "model",
            WorkspaceKind::Knowledge => "knowledge",
            WorkspaceKind::Prompts => "prompt",
            WorkspaceKind::Tools => "tool",
            WorkspaceKind::Skills => "skill",
            WorkspaceKind::Unknown => "unknown",
        };
        let mut json = serde_json::json!({"kind": kind, "writeAccess": true, "grants": []});
        json[field] = item;
        serde_json::from_value(json).expect("a workspace detail")
    }
}

impl WorkspacePane {
    /// The network or the server came back, or the machine woke: each section
    /// whose last read failed (and is not being read) is read once more, and
    /// so is an open item that has nothing to show.
    pub(super) fn read_failed_again(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let failed: Vec<WorkspaceSection> = self
            .lists
            .iter()
            .filter(|(_, l)| l.error.is_some() && !l.loading)
            .map(|(s, _)| *s)
            .collect();
        for section in failed {
            self.load(section, false, cx);
        }
        for editor in self.editors.values() {
            if editor.unread(cx) {
                editor.reload_if_clean(window, cx);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lists_split_on_commas_and_drop_blanks() {
        assert_eq!(split_list(" a, b ,,c "), ["a", "b", "c"]);
        assert!(split_list("  ").is_empty());
    }
    #[test]
    fn a_file_refused_for_the_servers_address_says_so() {
        let l = L10n::new("en");
        let mut refused = conduit_daemon::protocol::error("rpc.serverError", "redirected");
        assert_eq!(failure_text(&refused, &l), l.error_message());
        refused.args.insert("httpsOnly".into(), "true".into());
        assert_eq!(
            failure_text(&refused, &l),
            l.server_takes_files_https_only()
        );
    }

    /// What wasn't saved says why where that is known, in place of its own
    /// sentence; the server's reason for a refusal stays with that.
    #[test]
    fn a_failure_with_a_sentence_of_its_own_names_the_reason() {
        let l = L10n::new("en");
        let failed = l.workspace_model_save_failed();
        for (code, said) in [
            ("net.connectionFailed", l.desktop_couldnt_reach_server()),
            ("auth.sessionExpired", l.desktop_sign_in_again_body()),
            ("rpc.serverError", failed.clone()),
        ] {
            let e = conduit_daemon::protocol::error(code, "no");
            assert_eq!(refused_text(&e, failed.clone(), &l), said, "{code}");
        }
    }

    /// What is missing or wrong in an item, in a window too low for its form: in view on
    /// Save, whichever end of the form it is at.
    #[gpui_kit::test]
    fn what_is_missing_comes_into_view(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::navigation::WorkspaceSection::*;
        use crate::views::sheet::bench::drawn;
        use conduit_protocol::{WorkspaceKind, methods};
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::WorkspaceCapabilities>(bench::manages_all());
        let options = serde_json::json!({"baseModels": [{"id": "base", "name": "Base"}]});
        daemon.returns::<methods::WorkspaceModelOptions>(serde_json::from_value(options).unwrap());
        let (pane, page) = vcx
            .add_window_view(|window, cx| WorkspacePane::new(stores.clone(), Prompts, window, cx));
        page.simulate_resize(gpui_kit::size(px(800.), px(260.)));
        drawn(page);
        let long = "Bring a map.\n".repeat(40);
        let long = long.as_str();
        let (part, field) = ("part-error", "field-refused");
        let mut missed = vec![];
        // A new item, or a saved one; what is typed; what is then said, and whether the
        // form is at its end.
        for (section, saved, typed, place, at_end) in [
            (Prompts, None, [("name", "Trail"), ("", "")], part, false),
            (Prompts, None, [("content", long), ("", "")], field, true),
            (Skills, None, [("name", "Trail"), ("", "")], part, false),
            (Skills, None, [("content", long), ("", "")], field, true),
            (Tools, None, [("name", "Trail"), ("code", "")], part, false),
            (Tools, None, [("code", long), ("", "")], field, true),
            (Models, None, [("name", "Trail"), ("base", "")], part, false),
            (Models, None, [("system", long), ("", "")], field, true),
            (
                Models,
                Some(WorkspaceKind::Models),
                [("params", "{"), ("", "")],
                part,
                false,
            ),
            (
                Models,
                Some(WorkspaceKind::Models),
                [("builtin_tools", "{"), ("", "")],
                part,
                false,
            ),
            (
                Knowledge,
                Some(WorkspaceKind::Knowledge),
                [("name", ""), ("", "")],
                field,
                true,
            ),
        ] {
            if let Some(kind) = saved {
                let item = serde_json::json!({"id": "trail", "name": "Trail"});
                daemon.returns::<methods::WorkspaceGet>(bench::detail(kind, item));
            }
            pane.update_in(page, |p, window, cx| {
                p.section = section;
                p.editors.remove(&section);
                p.open_now(section, saved.map(|_| "trail".into()), window, cx);
            });
            drawn(page);
            pane.update_in(page, |p, window, cx| {
                for (field, text) in typed {
                    let editor = &p.editors[&section];
                    set(editor, field, text, window, cx);
                    if let (super::super::EditorView::Model(e), "base") = (editor, field) {
                        let none = crate::actions::SettingsChoice {
                            menu: "model-base".into(),
                            value: text.into(),
                        };
                        e.update(cx, |e, cx| e.on_choice(&none, window, cx));
                    }
                }
            });
            drawn(page);
            let down = if at_end { -4000. } else { 0. };
            page.simulate_event(gpui_kit::ScrollEvent {
                position: gpui_kit::point(px(780.), px(150.)),
                delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(px(0.), px(down))),
                ..Default::default()
            });
            drawn(page);
            pane.update_in(page, |p, window, cx| {
                p.editors[&section].clone().save(window, cx)
            });
            drawn(page);
            let case = format!("{section:?}, {}", typed[0].0);
            let Some(said) = page.debug_bounds(place) else {
                missed.push(format!("{case}: nothing is said"));
                continue;
            };
            let end = page.debug_bounds("workspace-editor-bar").unwrap().top();
            if said.top() < px(0.) || said.bottom() > end {
                missed.push(format!("{case}: {said:?} over {end:?}"));
            }
        }
        assert!(missed.is_empty(), "{missed:#?}");
    }

    /// However long the form is, a save that failed says so in view.
    #[gpui_kit::test]
    fn a_save_that_fails_says_so_in_view(cx: &mut gpui_kit::TestAppContext) {
        use conduit_protocol::{WorkspaceKind, methods};
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let mut access = bench::manages_all();
        access.skills.share = true;
        daemon.returns::<methods::WorkspaceCapabilities>(access);
        let (pane, page) = vcx.add_window_view(|window, cx| {
            WorkspacePane::new(stores.clone(), WorkspaceSection::Prompts, window, cx)
        });
        page.run_until_parked();
        daemon.on::<methods::WorkspaceSave>(|_| {
            Err(conduit_daemon::protocol::error(
                "net.connectionFailed",
                "away",
            ))
        });
        let long = "Bring a map.\n".repeat(200);
        for (section, kind, item) in [
            (
                WorkspaceSection::Models,
                WorkspaceKind::Models,
                serde_json::json!({"id": "trail", "name": "Trail", "baseModelId": "base"}),
            ),
            (
                WorkspaceSection::Knowledge,
                WorkspaceKind::Knowledge,
                serde_json::json!({"id": "trail", "name": "Trail"}),
            ),
            (
                WorkspaceSection::Prompts,
                WorkspaceKind::Prompts,
                serde_json::json!({"id": "trail", "name": "Trail", "command": "trail", "content": long}),
            ),
            (
                WorkspaceSection::Tools,
                WorkspaceKind::Tools,
                serde_json::json!({"id": "trail", "name": "Trail", "content": long}),
            ),
            (
                WorkspaceSection::Skills,
                WorkspaceKind::Skills,
                serde_json::json!({"id": "trail", "name": "Trail", "content": long}),
            ),
        ] {
            daemon.returns::<methods::WorkspaceGet>(bench::detail(kind, item));
            let before = daemon.calls::<methods::WorkspaceSave>().len();
            pane.update_in(page, |p, window, cx| {
                p.section = section;
                p.open_now(section, Some("trail".into()), window, cx);
            });
            page.run_until_parked();
            assert!(page.debug_bounds("workspace-editor-failure").is_none());
            pane.update_in(page, |p, window, cx| {
                rename(&p.editors[&section], window, cx);
                p.editors[&section].clone().save(window, cx)
            });
            page.run_until_parked();
            let saves = daemon.calls::<methods::WorkspaceSave>().len();
            assert_eq!(saves, before + 1, "{kind:?} wasn't saved");
            let said = page.debug_bounds("workspace-editor-failure");
            let said = said.unwrap_or_else(|| panic!("{kind:?} says nothing"));
            let height = page.update(|window, _| window.viewport_size().height);
            assert!(said.bottom() < height, "{kind:?}: {said:?} of {height:?}");
            // Reverted, nothing is left to save, and nothing to say.
            let revert = page.debug_bounds("workspace-editor-revert-button").unwrap();
            page.simulate_click(revert.center(), gpui_kit::Modifiers::none());
            page.run_until_parked();
            assert!(!pane.read_with(page, |p, cx| p.editors[&section].is_dirty(cx)));
            let said = page.debug_bounds("workspace-editor-failure");
            assert!(said.is_none(), "{kind:?} still says it after Revert");
        }

        // A server's reason of many lines, in a short window: it is all there,
        // and leaves Save and Revert in view.
        page.simulate_resize(gpui_kit::size(px(800.), px(420.)));
        daemon.on::<methods::WorkspaceSave>(|_| {
            let mut refused = conduit_daemon::protocol::error("rpc.serverError", "no");
            let reason = "Line 4 has no closing bracket. ".repeat(120);
            refused.args.insert("detail".into(), reason);
            Err(refused)
        });
        pane.update_in(page, |p, window, cx| {
            p.editors[&WorkspaceSection::Skills]
                .clone()
                .save(window, cx)
        });
        page.run_until_parked();
        let said = page.debug_bounds("workspace-editor-failure").unwrap();
        let bar = page.debug_bounds("workspace-editor-bar").unwrap();
        assert!(said.size.height > px(420.), "cut short: {said:?}");
        assert!(
            bar.bottom() <= px(420.) && bar.size.height < px(200.),
            "{bar:?}"
        );

        // The smallest window with its sidebar open, in German: 443 px are left
        // for the form, which the list gives way to.
        page.update(|_, cx| cx.set_global(L10n::new("de")));
        let (right, bottom) = (px(443.), px(420.));
        page.simulate_resize(gpui_kit::size(right, bottom));
        pane.update_in(page, |p, window, cx| {
            let editor = p.editors[&WorkspaceSection::Skills].clone();
            rename(&editor, window, cx);
            editor.save(window, cx);
        });
        page.run_until_parked();
        assert!(page.debug_bounds("workspace-editor-failure").is_some());
        for button in [
            "workspace-editor-share",
            "workspace-editor-revert",
            "workspace-editor-save",
        ] {
            let at = page
                .debug_bounds(format!("{button}-button").leak())
                .unwrap();
            assert!(
                at.left() >= px(24.) && at.right() < right - px(11.) && at.bottom() <= bottom,
                "{button}: {at:?}"
            );
            let says = page.debug_bounds(format!("{button}-label").leak()).unwrap();
            assert!(
                at.left() < says.left() && says.right() < at.right(),
                "{button}: {says:?} of {at:?}"
            );
        }
        // Back asks about the unsaved change first, and leaves it on No.
        let back = page.debug_bounds("workspace-back-button").unwrap().center();
        let shown = |page: &mut gpui_kit::VisualTestContext, answer: bool| {
            page.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(answer))));
            page.simulate_click(back, gpui_kit::Modifiers::none());
            page.run_until_parked();
            let list = page.debug_bounds("workspace-list").is_some();
            (list, page.debug_bounds("workspace-editor-bar").is_some())
        };
        assert!(page.debug_bounds("workspace-list").is_none());
        assert_eq!(shown(page, false), (false, true));
        assert_eq!(shown(page, true), (true, false));
        // With room for both, they stand beside each other.
        pane.update_in(page, |p, window, cx| {
            p.open_now(WorkspaceSection::Skills, Some("trail".into()), window, cx)
        });
        page.run_until_parked();
        assert!(page.debug_bounds("workspace-list").is_none());
        page.simulate_resize(gpui_kit::size(px(684.), bottom));
        page.run_until_parked();
        assert!(page.debug_bounds("workspace-list").is_some());
        assert!(page.debug_bounds("workspace-back-button").is_none());
    }

    /// The bar's ⋯ is heard by the pane, whatever had the keyboard before the click.
    #[gpui_kit::test]
    fn the_bars_menu_is_heard_from_outside_the_pane(cx: &mut gpui_kit::TestAppContext) {
        use conduit_protocol::{WorkspaceKind, methods};
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::WorkspaceCapabilities>(bench::manages_all());
        daemon.returns::<methods::WorkspaceGet>(bench::detail(
            WorkspaceKind::Prompts,
            serde_json::json!({"id": "trail", "name": "Trail", "command": "trail"}),
        ));
        let prompts = WorkspaceSection::Prompts;
        let (pane, page) = vcx
            .add_window_view(|window, cx| WorkspacePane::new(stores.clone(), prompts, window, cx));
        page.run_until_parked();
        pane.update_in(page, |p, window, cx| {
            p.open_now(prompts, Some("trail".into()), window, cx)
        });
        page.update(|window, cx| window.blur(cx));
        page.run_until_parked();
        let pick = WorkspaceMenu {
            section: prompts,
            id: "trail".into(),
            command: ItemCommand::Duplicate,
        };
        assert!(!page.update(|window, cx| window.is_action_available(&pick, cx)));
        let more = page.debug_bounds("workspace-editor-more-button").unwrap();
        page.simulate_click(more.center(), gpui_kit::Modifiers::none());
        page.run_until_parked();
        page.dispatch_action(pick);
        page.run_until_parked();
        assert_eq!(daemon.calls::<methods::WorkspaceDuplicate>().len(), 1);
    }

    /// `Ctrl+S`, and what stands there while it saves, are wider than `⌘S`.
    #[gpui_kit::test]
    fn wide_buttons_are_whole_in_the_narrowest_form(cx: &mut gpui_kit::TestAppContext) {
        use crate::keymap::{AreaKey, area_stroke, describe};
        struct Row(SharedString, f32);
        impl gpui_kit::Render for Row {
            fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
                let revert = Button::new(
                    "workspace-editor-revert",
                    cx.l10n().desktop_workspace_revert(),
                );
                let keys = describe(&area_stroke(AreaKey::SaveWorkspaceItem), false);
                let save = Button::new("workspace-editor-save", self.0.clone())
                    .primary()
                    .shortcut(keys);
                div().w(px(self.1)).child(footer_row(None, revert, save))
            }
        }
        crate::views::sheet::bench::bench(cx);
        cx.update(|cx| cx.set_global(L10n::new("de")));
        let l = L10n::new("de");
        let mut widths = vec![];
        for (label, room) in [
            (l.save(), 600.),
            (l.save(), 143.),
            (l.desktop_saving(), 143.),
        ] {
            let (_, row) = cx.add_window_view(|_, _| Row(label.into(), room));
            row.run_until_parked();
            for button in ["workspace-editor-revert", "workspace-editor-save"] {
                let at = row.debug_bounds(format!("{button}-button").leak()).unwrap();
                assert!(
                    at.left() >= px(12.) && at.right() <= px(room - 12.),
                    "{button} in {room}: {at:?}"
                );
                assert_eq!(at.size.height, px(28.), "{button} in {room}: {at:?}");
                // What it says stays inside of it, and the shortcut beside the words
                // or on the next line, which is out of sight.
                let words = row.debug_bounds(format!("{button}-label").leak()).unwrap();
                assert!(
                    words.left() >= at.left() + px(12.) && words.right() <= at.right() - px(12.),
                    "{button} in {room}: {words:?} of {at:?}"
                );
                if let Some(keys) = row.debug_bounds(format!("{button}-keys").leak()) {
                    assert!(
                        keys.right() <= at.right() - px(12.) || keys.top() >= words.bottom(),
                        "{button} in {room}: {keys:?} of {at:?}"
                    );
                    assert!(room < 600. || keys.top() < words.bottom(), "{keys:?}");
                }
            }
            widths.push(
                row.debug_bounds("workspace-editor-save-button")
                    .unwrap()
                    .size
                    .width,
            );
        }
        // With room for it, the shortcut is there.
        assert!(widths[0] > px(119.), "{widths:?}");
    }

    fn rename(editor: &super::super::EditorView, window: &mut Window, cx: &mut App) {
        set(editor, "name", "Trail Guide", window, cx)
    }

    fn set(
        editor: &super::super::EditorView,
        field: &str,
        text: &str,
        window: &mut Window,
        cx: &mut App,
    ) {
        use super::super::EditorView::*;
        match editor {
            Model(e) => e.update(cx, |e, cx| e.set_field(field, text, window, cx)),
            Knowledge(e) => e.update(cx, |e, cx| e.set_field(field, text, window, cx)),
            Prompt(e) => e.update(cx, |e, cx| e.set_field(field, text, window, cx)),
            Tool(e) => e.update(cx, |e, cx| e.set_field(field, text, window, cx)),
            Skill(e) => e.update(cx, |e, cx| e.set_field(field, text, window, cx)),
        }
    }

    /// An item that can't be read shows why, with Try Again, and no form that
    /// could be taken for an empty item. It is read by that button, or once
    /// the network or the server is back.
    #[gpui_kit::test]
    fn an_item_that_cannot_be_read_offers_try_again(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::connection::ConnectionEvent;
        use crate::stores::session::{SERVER_RECHECK, tests::server};
        use conduit_protocol::{ServerReachability, WorkspaceKind, methods};
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let (pane, page) = vcx.add_window_view(|window, cx| {
            WorkspacePane::new(stores.clone(), WorkspaceSection::Prompts, window, cx)
        });
        for (section, kind) in [
            (WorkspaceSection::Models, WorkspaceKind::Models),
            (WorkspaceSection::Knowledge, WorkspaceKind::Knowledge),
            (WorkspaceSection::Prompts, WorkspaceKind::Prompts),
            (WorkspaceSection::Tools, WorkspaceKind::Tools),
            (WorkspaceSection::Skills, WorkspaceKind::Skills),
        ] {
            // "answers": the server is there again by the time it is asked,
            // also for an item that was read since.
            for way in ["button", "network", "server", "answers", "answers"] {
                let away = conduit_daemon::protocol::error("net.connectionFailed", "away");
                daemon.once::<methods::WorkspaceGet>(Err(away));
                let answers = way == "answers";
                daemon.returns::<methods::ServersStatus>(server(if answers {
                    ServerReachability::Reachable
                } else {
                    ServerReachability::Unreachable
                }));
                if answers {
                    daemon.returns::<methods::WorkspaceGet>(bench::detail(
                        kind,
                        serde_json::json!({"id": "trail", "name": "Trail"}),
                    ));
                }
                pane.update_in(page, |p, window, cx| {
                    p.section = section;
                    p.open_now(section, Some("trail".into()), window, cx);
                });
                page.run_until_parked();
                if answers {
                    pane.read_with(page, |p, cx| {
                        assert!(!p.editors[&section].unread(cx), "{kind:?} {way}")
                    });
                    continue;
                }
                let retry = page.debug_bounds("workspace-editor-retry");
                let retry = retry.unwrap_or_else(|| panic!("{kind:?}: no Try Again"));
                daemon.returns::<methods::WorkspaceGet>(bench::detail(
                    kind,
                    serde_json::json!({"id": "trail", "name": "Trail"}),
                ));
                match way {
                    "button" => {
                        page.simulate_click(retry.center(), gpui_kit::Modifiers::none());
                    }
                    "network" => stores
                        .connection
                        .update(page, |_, cx| cx.emit(ConnectionEvent::Reachable)),
                    _ => {
                        let back = server(ServerReachability::Reachable);
                        daemon.returns::<methods::ServersStatus>(back);
                        page.executor().advance_clock(SERVER_RECHECK);
                    }
                }
                page.run_until_parked();
                pane.read_with(page, |p, cx| {
                    assert!(!p.editors[&section].unread(cx), "{kind:?} {way}")
                });
                assert!(page.debug_bounds("workspace-editor-retry").is_none());
            }
        }
    }

    /// A server that answers the check and never gives the items is asked for
    /// each once more, not in a circle, also for two of them, and again in
    /// another account.
    #[gpui_kit::test]
    fn an_item_is_read_once_more_where_only_the_check_is_answered(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::stores::session::{SERVER_RECHECK, tests::server};
        use conduit_protocol::{ServerReachability, methods};
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let (pane, page) = vcx.add_window_view(|window, cx| {
            WorkspacePane::new(stores.clone(), WorkspaceSection::Prompts, window, cx)
        });
        daemon.returns::<methods::ServersStatus>(server(ServerReachability::Reachable));
        // Another error after ten ends a circle, so that the count is what fails.
        let reads = std::sync::atomic::AtomicU32::new(0);
        daemon.on::<methods::WorkspaceGet>(move |_| {
            let code = if reads.fetch_add(1, std::sync::atomic::Ordering::Relaxed) >= 10 {
                "rpc.serverError"
            } else {
                "net.connectionFailed"
            };
            Err(conduit_daemon::protocol::error(code, "away"))
        });
        let kinds = || {
            let calls = daemon.calls::<methods::WorkspaceGet>();
            let mut kinds: Vec<String> = calls.iter().map(|c| c["kind"].to_string()).collect();
            kinds.sort();
            kinds
        };
        // What one account used up is open again for the next.
        let mut each = 0;
        for account in ["a", "b"] {
            if account == "b" {
                crate::views::sheet::bench::switch_account(&stores, page);
            }
            pane.update_in(page, |p, window, cx| {
                for section in [WorkspaceSection::Tools, WorkspaceSection::Prompts] {
                    p.open_now(section, Some("trail".into()), window, cx);
                }
            });
            page.run_until_parked();
            page.executor().advance_clock(SERVER_RECHECK * 3);
            page.run_until_parked();
            each += 2;
            let asked = [vec!["\"prompts\""; each], vec!["\"tools\""; each]].concat();
            assert_eq!(kinds(), asked, "account {account}");
        }
        assert!(page.debug_bounds("workspace-editor-retry").is_some());

        // Switched on or off meanwhile, the row says why it wasn't.
        daemon.once::<methods::WorkspaceToggle>(Err(conduit_daemon::protocol::error(
            "net.connectionFailed",
            "away",
        )));
        pane.update(page, |p, cx| {
            p.toggle(WorkspaceSection::Prompts, "trail".into(), cx)
        });
        page.run_until_parked();
        let said = stores.toasts.read_with(page, |t, _| {
            t.toasts.last().map(|toast| toast.message.to_string())
        });
        let reach = L10n::new("en").desktop_couldnt_reach_server();
        assert_eq!(said, Some(reach));
    }
}
