//! A message sent in a new chat without a model, or before its folder has said the
//! model: it stays in the field until that is known, and goes then, once.

use super::*;
use crate::stores::composer::Composed;

pub(super) struct HeldMessage {
    text: String,
    with: Composed,
    /// It was the folder that it waited for.
    for_folder: bool,
}

/// In Send's place while a message is held.
pub(super) fn sending(cx: &App) -> AnyElement {
    let t = cx.conduit().clone();
    let (size, color) = (t.metrics.disc, t.roles.text_subtle);
    let busy = if cx.reduce_motion() {
        icon(IconName::Ellipsis, size * 0.5, color).into_any_element()
    } else {
        super::super::blocks::spinner("composer-sending-spinner", size * 0.5, color)
    };
    let disc = div()
        .id("composer-sending")
        .role(Role::Status)
        .aria_label(cx.l10n().desktop_sending())
        .size(px(size))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(t.roles.disc_empty)
        .child(busy);
    disc_slot(disc)
        .debug_selector(|| "composer-sending".into())
        .into_any_element()
}

impl ChatComposer {
    fn message_now(&self, cx: &App) -> (String, Composed) {
        (self.text(cx), self.composer.read(cx).composed())
    }

    /// Send, while nothing can be sent: the open chat's list is asked for again,
    /// or in a new chat the servers for a model, which the message waits for. So it does
    /// for its folder to say one.
    pub(super) fn send_waits(&mut self, cx: &mut Context<Self>) {
        // A file not placed yet waits for the same model.
        let sends = self.has_something_to_send(cx);
        let store = self.composer.read(cx);
        let for_folder = store.waits_for_folder();
        let holds = sends && (for_folder || store.needs_a_model());
        self.composer
            .update(cx, |c, cx| c.ask_list_again(sends, cx));
        if holds {
            let (text, with) = self.message_now(cx);
            self.held = Some(HeldMessage {
                text,
                with,
                for_folder,
            });
            cx.notify();
        }
    }

    /// The chat is left for another area: what is held stays in the field, and doesn't
    /// go behind that.
    pub fn leave(&mut self, cx: &mut Context<Self>) {
        // Also where its words were changed since: the servers are asked still.
        self.composer.update(cx, |c, _| c.message_left());
        if self.held.take().is_some() {
            cx.notify();
        }
    }

    /// What [`Self::submit`] sends nothing over, and what a lost connection is for a
    /// while.
    fn is_covered(&self, cx: &App) -> bool {
        self.offline
            || self.form.is_some()
            || self.panel.is_some()
            || self.menu.is_some() && self.menu_len(cx) > 0
            || self.dictating(cx)
    }

    /// Something changed: the message held goes if its model is there, and is
    /// held no more if it is another by now, or if none came.
    pub(super) fn send_held(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(held) = &self.held else { return };
        let (text, with) = self.message_now(cx);
        let same = held.text == text && held.with == with;
        let store = self.composer.read(cx);
        // Its model is there, and its files are on their way, or Send can't be pressed
        // for a moment.
        let soon = store.next_model().is_some() && (store.uploading() || self.is_covered(cx));
        // The folder can answer before the list it is looked up in.
        let out = store.waits_for_folder() || held.for_folder && store.waits_for_list();
        if same && (out || store.asks_for_model() || soon) {
            return;
        }
        let goes = same && self.can_send(cx);
        // The folder has none, and nor has the account.
        let asks = same && !goes && held.for_folder;
        self.held = None;
        cx.notify();
        if goes {
            self.submit(window, cx);
        } else if asks {
            self.send_waits(cx);
        }
    }
}
