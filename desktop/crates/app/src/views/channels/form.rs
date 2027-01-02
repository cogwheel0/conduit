//! New Channel and Edit Channel, as the phone's channel form
//! (`channel_form_dialog.dart`): a name, a description and, for a new
//! channel, whether it is private. A sheet on the main window; Return
//! saves, Esc cancels. A new channel is a group with its maker as a member
//! (`channels.save`, as mobile's New Channel), and opens once made. An edit
//! shows at once; refused, a notice opens the form again as it was filled in.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Switch};
use conduit_protocol::{ChannelEdit, ChannelSummary, NoticeLevel, methods};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, FontWeight, Role, SharedString, Subscription, Task,
    WeakEntity, Window, div, px, relative,
};

use super::display_title;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::navigation::{Area, AreaItem};
use crate::stores::toasts::Retry;
use crate::stores::unsaved::{self, Typist};
use crate::views::forms;
use crate::views::sheet::{self, SheetBody};

pub const WIDTH: f32 = 460.;

/// Where the words of `channel`'s form are kept ([`unsaved::keep`]), or a new one's.
fn place(channel: Option<&ChannelSummary>) -> String {
    channel.map_or("new-channel".into(), |c| format!("channel:{}", c.id))
}

/// New Channel… on `window`.
pub fn open_new(stores: Stores, window: &mut Window, cx: &mut App) {
    sheet::open(window, WIDTH, cx, move |w, cx| {
        ChannelForm::new(stores, None, w, cx)
    });
}

/// Edit Channel… for `channel` on `window`.
pub fn open_edit(stores: Stores, channel: ChannelSummary, window: &mut Window, cx: &mut App) {
    sheet::open(window, WIDTH, cx, move |w, cx| {
        ChannelForm::new(stores, Some(channel), w, cx)
    });
}

pub struct ChannelForm {
    stores: Stores,
    /// The channel being edited; `None` for a new one.
    pub channel: Option<ChannelSummary>,
    pub name: Entity<InputState>,
    pub description: Entity<InputState>,
    pub private: bool,
    pub error: Option<String>,
    pub saving: bool,
    _subscriptions: Vec<Subscription>,
    _save: Option<Task<()>>,
}

use gpui_kit::Entity;

impl ChannelForm {
    pub fn new(
        stores: Stores,
        channel: Option<ChannelSummary>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let l = cx.l10n().clone();
        let name = forms::input(l.channel_name(), false, window, cx);
        let description = forms::input(l.channel_description(), false, window, cx);
        if let Some(c) = &channel {
            name.update(cx, |s, cx| s.set_value(&c.name, window, cx));
            let text = c.description.clone().unwrap_or_default();
            description.update(cx, |s, cx| s.set_value(&text, window, cx));
        }
        let typist = Typist::in_open_web_ui(stores.accounts.read(cx), cx);
        let place = place(channel.as_ref());
        if let Some([n, d]) = unsaved::take(&typist, &place, cx).as_deref() {
            name.update(cx, |s, cx| s.set_value(n, window, cx));
            description.update(cx, |s, cx| s.set_value(d, window, cx));
        }
        name.update(cx, |s, cx| s.focus(window, cx));
        let on_input = |this: &mut Self,
                        _: &Entity<InputState>,
                        e: &InputEvent,
                        window: &mut Window,
                        cx: &mut Context<Self>| match e {
            InputEvent::Change => {
                this.error = None;
                cx.notify();
            }
            InputEvent::PressEnter { .. } => this.save(window, cx),
            _ => {}
        };
        // What it would make or change belongs to the account it opened for.
        let subscriptions = vec![
            cx.subscribe_in(&name, window, on_input),
            cx.subscribe_in(&description, window, on_input),
            sheet::keep_with_account(
                &stores,
                place,
                window,
                cx,
                |s: &Self, cx| {
                    let words = [&s.name, &s.description].map(|f| f.read(cx).value().to_string());
                    (s.unsaved(cx) && !s.saving).then(|| words.into())
                },
                |s, kept, window, cx| {
                    for (field, text) in [&s.name, &s.description].into_iter().zip(kept) {
                        field.update(cx, |f, cx| f.set_value(text, window, cx));
                    }
                },
            ),
            sheet::close_with_account(&stores, cx),
        ];
        Self {
            stores,
            private: channel.as_ref().is_some_and(|c| c.private),
            channel,
            name,
            description,
            error: None,
            saving: false,
            _subscriptions: subscriptions,
            _save: None,
        }
    }

    /// Whether the name, and the description, are others than they were.
    fn changed(&self, cx: &App) -> [bool; 2] {
        let was = self.channel.as_ref();
        let name = was.map_or("", |c| c.name.trim());
        let about = was
            .and_then(|c| c.description.as_deref())
            .unwrap_or_default();
        [
            forms::text(&self.name, cx) != name,
            forms::text(&self.description, cx) != about.trim(),
        ]
    }

    pub fn set_private(&mut self, private: bool, cx: &mut Context<Self>) {
        self.private = private;
        cx.notify();
    }

    /// `channels.save`, then the sheet goes; a new channel opens.
    pub fn save(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.saving {
            return;
        }
        let l = cx.l10n().clone();
        let name = forms::text(&self.name, cx);
        if name.is_empty() {
            self.error = Some(l.desktop_channel_name_required());
            forms::focus_invalid(&self.name, window, cx);
            cx.notify();
            return;
        }
        let description = forms::text(&self.description, cx);
        let edit = ChannelEdit {
            id: self.channel.as_ref().map(|c| c.id.clone()),
            name: name.clone(),
            description: (!description.is_empty()).then_some(description),
            private: self.private,
        };
        if let Some(channel) = self.channel.clone() {
            save_edit(self.stores.clone(), channel, edit, cx);
            sheet::dismiss(cx);
            return;
        }
        let before: Vec<String> = self
            .stores
            .areas
            .read(cx)
            .channels
            .iter()
            .flatten()
            .map(|c| c.id.clone())
            .collect();
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::ChannelsSave>(&edit);
        let stores = self.stores.clone();
        self.saving = true;
        cx.notify();
        self._save = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                cx.update(|cx| match result {
                    Ok(list) => {
                        stores.areas.update(cx, |a, cx| {
                            a.refresh(crate::stores::navigation::Area::Channels, cx)
                        });
                        // The new channel is the one the list did not hold.
                        let made = (list.channels.iter())
                            .find(|c| !before.contains(&c.id) && c.name == name)
                            .map(|c| c.id.clone());
                        sheet::dismiss(cx);
                        if let Some(id) = made {
                            stores
                                .navigation
                                .update(cx, |n, cx| n.open_item(AreaItem::Channel(id), cx));
                        }
                    }
                    Err(e) => {
                        log::warn!("channels.save: {e}");
                        let _ = this.update(cx, |s, cx| {
                            s.saving = false;
                            s.error = Some(cx.l10n().desktop_channel_save_failed());
                            cx.notify();
                        });
                    }
                });
            }),
        );
    }
}

/// The daemon lists what the form changed of `channel` at once, and as it was
/// again when the server refuses.
fn save_edit(stores: Stores, channel: ChannelSummary, edit: ChannelEdit, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let asked = stores.accounts.read(cx).scope_key();
    // Its pane goes by the list, which may have no row of it.
    let pane = super::current_pane(cx).filter(|p| p.read(cx).channel_id == channel.id);
    let open = pane.map(|p| p.read(cx).store.clone());
    let named = (edit.name.clone(), edit.description.clone());
    if let Some(open) = &open {
        open.update(cx, |s, cx| s.name(named.clone(), cx));
    }
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = rpc.call::<methods::ChannelsSave>(&edit).await;
        cx.update(|cx| {
            if let Some(open) = open {
                open.update(cx, |s, cx| s.named(&named, result.is_ok(), cx));
            }
            stores
                .areas
                .update(cx, |a, cx| a.refresh(Area::Channels, cx));
            let Err(e) = result else { return };
            log::warn!("channels.save: {e}");
            if stores.accounts.read(cx).is_another(&asked) {
                return;
            }
            let l = cx.l10n();
            let text = l.desktop_channel_edit_refused(&display_title(&channel, l));
            let label = l.desktop_channel_edit_menu();
            let about = format!("channel-edit:{}", channel.id);
            let toasts = stores.toasts.clone();
            // Pressed, its window is the active one, and busy until the press is over.
            let run = Retry::new(move |cx| {
                let (stores, channel, edit) = (stores.clone(), channel.clone(), edit.clone());
                let asked = asked.clone();
                cx.defer(move |cx| {
                    let same = !stores.accounts.read(cx).is_another(&asked);
                    let Some(window) = cx.active_window().filter(|_| same) else {
                        return;
                    };
                    let _ = window.update(cx, |_, window, cx| {
                        open_filled_in(stores, channel, edit, window, cx)
                    });
                })
            });
            toasts.update(cx, |t, cx| {
                t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
            });
        });
    })
    .detach();
}

/// Edit Channel… for `channel` with what `edit` says.
fn open_filled_in(
    stores: Stores,
    channel: ChannelSummary,
    edit: ChannelEdit,
    window: &mut Window,
    cx: &mut App,
) {
    sheet::open(window, WIDTH, cx, move |w, cx| {
        let form = ChannelForm::new(stores, Some(channel), w, cx);
        form.name.update(cx, |s, cx| s.set_value(&edit.name, w, cx));
        let description = edit.description.unwrap_or_default();
        form.description
            .update(cx, |s, cx| s.set_value(&description, w, cx));
        form
    });
}

impl SheetBody for ChannelForm {
    /// A name is soon typed again; a description can be longer.
    fn cancel(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.saving {
            let [name, description] = self.changed(cx);
            let asks = description || name && sheet::quit_asks(cx);
            sheet::leave(asks, window, cx);
        }
    }

    fn busy(&self, _: &App) -> bool {
        self.saving
    }

    fn unsaved(&self, cx: &App) -> bool {
        self.changed(cx).contains(&true)
    }

    fn label(&self, cx: &App) -> SharedString {
        let l = cx.l10n();
        if self.channel.is_some() {
            l.channel_edit()
        } else {
            l.desktop_new_channel_title()
        }
        .into()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let save = cx.entity().downgrade();
        let cancel = save.clone();
        let filled = !forms::text(&self.name, cx).is_empty();
        Some(
            div()
                .w_full()
                .flex()
                .items_center()
                .justify_end()
                .gap(px(8.))
                .child(
                    Button::new("channel-form-cancel", l.cancel()).on_click(Rc::new(
                        move |_, window, cx| {
                            let _ = cancel.update(cx, |v, cx| v.cancel(window, cx));
                        },
                    )),
                )
                .child(
                    Button::new(
                        "channel-form-save",
                        if self.channel.is_some() {
                            l.save()
                        } else {
                            l.create()
                        },
                    )
                    .primary()
                    .disabled(self.saving || !filled)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = save.update(cx, |v, cx| v.save(window, cx));
                    })),
                )
                .into_any_element(),
        )
    }
}

impl Render for ChannelForm {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let title = self.label(cx);
        let mut rows: Vec<AnyElement> = vec![
            forms::field(
                l.name(),
                &self.name,
                None,
                self.error.clone().map(Into::into),
                window,
                cx,
            )
            .into_any_element(),
            forms::field(
                l.channel_description(),
                &self.description,
                None,
                None,
                window,
                cx,
            )
            .into_any_element(),
        ];
        let new = self.channel.is_none();
        if new {
            let view = cx.entity().downgrade();
            let private = self.private;
            rows.push(
                forms::form_row(
                    l.channel_private(),
                    Switch::new("channel-private", l.channel_private(), private).on_click(Rc::new(
                        move |_, _, cx| {
                            let _ = view.update(cx, |v, cx| v.set_private(!private, cx));
                        },
                    )),
                    cx,
                )
                .into_any_element(),
            );
        }
        div()
            .id("channel-form")
            .flex()
            .flex_col()
            .gap(px(14.))
            .child(
                div()
                    .id("sheet-title")
                    .role(Role::Heading)
                    .text_size(px(t.metrics.body + 2.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title),
            )
            .child(forms::form_group(rows, cx))
            .when(new, |d| {
                d.child(
                    div()
                        .px(px(4.))
                        .text_size(px(t.metrics.small))
                        .line_height(relative(1.35))
                        .text_color(t.roles.text_subtle)
                        .child(SharedString::from(l.desktop_channel_private_footer())),
                )
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::views::sheet::bench::bench;

    /// The form goes at once. Refused, a notice names the channel, and its button
    /// brings the form back as it was filled in.
    #[gpui_kit::test]
    fn an_edit_closes_its_form_and_a_refusal_offers_it_again(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let channel = serde_json::from_value(serde_json::json!({
            "id": "c1", "name": "garden-club", "description": "Seeds",
        }))
        .unwrap();
        vcx.update(|window, cx| open_edit(stores.clone(), channel, window, cx));
        vcx.run_until_parked();
        let form = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<ChannelForm>(cx))
        };
        let held = daemon.hold::<methods::ChannelsSave>();
        let open = form(vcx).expect("the form");
        open.update_in(vcx, |f, window, cx| {
            f.name
                .update(cx, |s, cx| s.set_value("allotments", window, cx));
            f.save(window, cx);
        });
        vcx.run_until_parked();
        assert!(form(vcx).is_none(), "it waited");
        assert_eq!(
            daemon.calls::<methods::ChannelsSave>()[0]["name"],
            "allotments"
        );

        // No answer was given for `channels.save`: refused.
        held.release();
        vcx.run_until_parked();
        let toast = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.last().cloned())
            .expect("a notice");
        assert!(toast.message.contains("garden-club"), "{}", toast.message);
        vcx.update(|window, cx| {
            window.activate_window();
            (toast.retry.expect("a button").0)(cx)
        });
        vcx.run_until_parked();
        let filled = form(vcx).expect("the form again").read_with(vcx, |f, cx| {
            (
                f.name.read(cx).value().to_string(),
                f.description.read(cx).value().to_string(),
            )
        });
        assert_eq!(filled, ("allotments".into(), "Seeds".into()));
    }

    /// An edit refused once another account is in charge isn't told to that one, nor
    /// does the button of a notice from before open the form there.
    #[gpui_kit::test]
    fn a_refused_edit_is_its_own_accounts(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::sheet::bench::switch_account;
        for switched_before in [true, false] {
            let (daemon, stores, vcx) = bench(cx);
            let of = |name: &str| serde_json::json!({"id": "c1", "name": name});
            let channel = serde_json::from_value(of("garden-club")).unwrap();
            let edit = serde_json::from_value(of("allotments")).unwrap();
            let refusal = daemon.hold::<methods::ChannelsSave>();
            vcx.update(|_, cx| save_edit(stores.clone(), channel, edit, cx));
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ChannelsSave>().len(), 1);
            if switched_before {
                switch_account(&stores, vcx);
            }
            refusal.release();
            vcx.run_until_parked();
            let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
            assert_eq!(toasts.len(), usize::from(!switched_before));
            let Some(toast) = toasts.last().cloned() else {
                continue;
            };
            switch_account(&stores, vcx);
            vcx.update(|window, cx| {
                window.activate_window();
                (toast.retry.expect("a button").0)(cx)
            });
            vcx.run_until_parked();
            let form = vcx.update(|_, cx| sheet::current::<ChannelForm>(cx));
            assert!(form.is_none(), "the form of the last account's channel");
        }
    }
}
