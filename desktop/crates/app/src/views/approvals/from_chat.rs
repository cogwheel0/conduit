//! Whose question a card is, where that isn't the chat on screen: it goes by the chat's
//! name, which opens it. Without it, a command of one chat reads as another's.

use super::*;
use crate::stores::ui_requests::named_chat;

impl ApprovalsView {
    /// `card`, the one for `top`, with the chat it came from.
    pub(super) fn with_chat(&self, top: &UiRequest, card: ApprovalCard, cx: &App) -> ApprovalCard {
        // Quick Ask shows its own chat's alone.
        let Some(id) = named_chat(top).filter(|_| !self.quick_ask) else {
            return card;
        };
        let id = self.stores.router.read(cx).resolve(id);
        let navigation = &self.stores.navigation;
        if navigation.read(cx).selection().chat_id().as_deref() == Some(id.as_str()) {
            return card;
        }
        let name = self.name_of(&id, cx);
        let navigation = navigation.clone();
        card.from(name, move |_, _, cx| {
            navigation.update(cx, |n, cx| n.open(id.clone(), cx))
        })
    }

    fn name_of(&self, id: &str, cx: &App) -> String {
        let (areas, rooms) = (&self.stores.areas, &self.stores.hermes_rooms);
        crate::desktop::hermes_chat_title(id, areas.read(cx), rooms.read(cx))
            .or_else(|| {
                let listed = self.stores.chat_list.read(cx).find(id)?;
                Some(listed.title.trim().to_string()).filter(|title| !title.is_empty())
            })
            .unwrap_or_else(|| cx.l10n().desktop_new_conversation())
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{HermesSessions, UiRequestKind, methods};
    use gpui_kit::{Modifiers, TestAppContext, VisualTestContext};
    use serde_json::json;

    use super::super::answer_tests::{bench, request};
    use super::*;

    fn asks(id: &str, chat: Option<&str>) -> UiRequest {
        request(
            id,
            UiRequestKind::HermesDecision,
            json!({"chatId": chat, "choices": ["once", "deny"]}),
        )
    }

    /// Whether `name` is on screen, once the card has come.
    fn drawn(name: &'static str, vcx: &mut VisualTestContext) -> bool {
        for _ in 0..4 {
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(100));
            vcx.update(|window, cx| {
                window.refresh();
                window.draw(cx).clear(cx)
            });
            vcx.run_until_parked();
        }
        vcx.debug_bounds(name).is_some()
    }

    #[gpui_kit::test]
    fn a_card_names_its_chat_where_another_is_open(cx: &mut TestAppContext) {
        let (b, vcx) = bench(cx);
        let listed: HermesSessions = serde_json::from_value(json!({"sessions": [
            {"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"},
            {"id": "s2", "chatId": "local:hermes_s2", "title": "Slipway"},
        ]}))
        .unwrap();
        b.stores
            .areas
            .update(vcx, |a, cx| a.adopt_hermes(listed, cx));
        let opens = |id: &str, vcx: &mut VisualTestContext| {
            b.stores.navigation.update(vcx, |n, cx| n.open(id, cx));
        };
        opens("local:hermes_s2", vcx);
        let ask = asks("r1", Some("local:hermes_s1"));
        b.stores
            .ui_requests
            .update(vcx, |u, cx| u.on_request(ask, cx));
        assert!(drawn("approval-chat", vcx), "another chat is open");
        let name = |vcx: &mut VisualTestContext| {
            b.view
                .read_with(vcx, |v, cx| v.name_of("local:hermes_s1", cx))
        };
        assert_eq!(name(vcx), "Tide tables");

        // It opens the chat, and answers nothing.
        let at = vcx.debug_bounds("approval-chat").unwrap().center();
        vcx.simulate_click(at, Modifiers::default());
        vcx.run_until_parked();
        b.stores.navigation.read_with(vcx, |n, _| {
            assert_eq!(n.selection().chat_id().as_deref(), Some("local:hermes_s1"))
        });
        assert!(b.daemon.calls::<methods::UiRespond>().is_empty());
        assert!(!drawn("approval-chat", vcx), "its own chat is open");
        assert!(drawn("approval-card", vcx), "it still waits");

        // Left again, it is named again. One that says no chat never is.
        opens("local:hermes_s2", vcx);
        assert!(drawn("approval-chat", vcx), "another chat is open again");
        b.stores.ui_requests.update(vcx, |u, cx| {
            u.on_settled("r1", cx);
            u.on_request(asks("r2", None), cx);
        });
        assert!(!drawn("approval-chat", vcx));
        assert!(drawn("approval-card", vcx));
    }
}
