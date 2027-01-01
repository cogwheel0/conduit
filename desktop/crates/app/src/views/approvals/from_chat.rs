//! Whose question a card is, where that isn't the chat on screen: it goes by the chat's
//! name, which opens it. Without it, a command of one chat reads as another's.

use super::*;
use crate::stores::ui_requests::named_chat;

impl ApprovalsView {
    /// The chat `top` came from, by its id and name, where that is to be said.
    pub(super) fn chat_of(&self, top: &UiRequest, cx: &App) -> Option<(String, String)> {
        // Quick Ask shows its own chat's alone.
        let id = named_chat(top).filter(|_| !self.quick_ask)?;
        let id = self.stores.router.read(cx).resolve(id);
        let open = self.stores.navigation.read(cx).selection().chat_id();
        if open.as_deref() == Some(id.as_str()) && !self.without_chats {
            return None;
        }
        let kept = || {
            let requests = self.stores.ui_requests.read(cx);
            requests.chat_name(&top.request_id).map(str::to_string)
        };
        let name = self.name_of(&id, cx).or_else(kept)?;
        Some((id, name))
    }

    /// As the sidebar names it: an untitled Hermes chat goes by its first words. None
    /// where no list has it.
    fn name_of(&self, id: &str, cx: &App) -> Option<String> {
        let (areas, rooms) = (&self.stores.areas, &self.stores.hermes_rooms);
        crate::desktop::hermes_chat_title(id, areas.read(cx), rooms.read(cx))
            .or_else(|| {
                let session = id.strip_prefix("local:hermes_")?;
                let session = areas.read(cx).hermes_session(session)?;
                Some(crate::views::sidebar::hermes_title(session, cx.l10n()))
            })
            .or_else(|| {
                let listed = self.stores.chat_list.read(cx).find(id)?;
                Some(match listed.title.trim() {
                    "" => cx.l10n().desktop_new_conversation(),
                    title => title.to_string(),
                })
            })
    }

    /// Remembers what the chats that wait are called, while they are listed.
    pub(super) fn keep_names(&self, cx: &mut Context<Self>) {
        let requests = self.stores.ui_requests.read(cx);
        let router = self.stores.router.read(cx);
        let named: Vec<_> = (requests.queue.iter())
            .filter_map(|r| {
                let name = self.name_of(&router.resolve(named_chat(r)?), cx)?;
                let known = requests.chat_name(&r.request_id) == Some(name.as_str());
                (!known).then(|| (r.request_id.clone(), name))
            })
            .collect();
        if !named.is_empty() {
            self.stores.ui_requests.update(cx, |u, _| {
                for (request, name) in named {
                    u.keep_chat_name(&request, name);
                }
            });
        }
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
            {"id": "s3", "chatId": "local:hermes_s3", "title": "Untitled session",
                "preview": "Is the tide out?\nAnd when is it in?"},
            {"id": "s4", "chatId": "local:hermes_s4", "title": ""},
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
        for (id, name) in [
            ("local:hermes_s1", "Tide tables"),
            ("local:hermes_s3", "Is the tide out?"),
            ("local:hermes_s4", "Untitled Conversation"),
        ] {
            let named = b.view.read_with(vcx, |v, cx| v.name_of(id, cx));
            assert_eq!(named.as_deref(), Some(name), "{id}");
        }
        // One that no list has is not called anything.
        let unlisted = b
            .view
            .read_with(vcx, |v, cx| v.name_of("local:hermes_s5", cx));
        assert_eq!(unlisted, None);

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

    /// A card fades out as it was drawn: a line less, and the rest of it jumps.
    #[gpui_kit::test]
    fn a_card_that_leaves_keeps_its_height(cx: &mut TestAppContext) {
        let (b, vcx) = bench(cx);
        let listed = json!({"sessions": [
            {"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"},
        ]});
        b.stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(serde_json::from_value(listed).unwrap(), cx)
        });
        b.stores
            .navigation
            .update(vcx, |n, cx| n.open("local:hermes_s2", cx));
        let question = |chat: Option<&str>| {
            request(
                "r1",
                UiRequestKind::HermesClarify,
                json!({"chatId": chat, "questions": [{"id": "q0", "text": "Which quay?", "choices": []}]}),
            )
        };
        // A question being answered is folded.
        for (chat, answering, folds) in [
            (None, false, false),
            (Some("local:hermes_s1"), false, false),
            (None, true, false),
            (Some("local:hermes_s1"), true, false),
            (Some("local:hermes_s1"), true, true),
        ] {
            let what = format!("from {chat:?}, answering: {answering}, folded: {folds}");
            b.stores.ui_requests.update(vcx, |u, cx| {
                u.on_request(
                    if folds {
                        question(chat)
                    } else {
                        asks("r1", chat)
                    },
                    cx,
                );
                if answering {
                    u.answering.insert("r1".into());
                }
                cx.notify();
            });
            assert!(drawn("approval-card", vcx), "{what}");
            assert_eq!(drawn("approval-chat", vcx), chat.is_some(), "{what}");
            let height = vcx.debug_bounds("approval-card").unwrap().size.height;

            b.stores
                .ui_requests
                .update(vcx, |u, cx| u.on_settled("r1", cx));
            let mut frames = 0;
            loop {
                vcx.executor()
                    .advance_clock(std::time::Duration::from_millis(16));
                vcx.update(|window, cx| {
                    window.refresh();
                    window.draw(cx).clear(cx)
                });
                vcx.run_until_parked();
                let Some(card) = vcx.debug_bounds("approval-card") else {
                    break;
                };
                assert_eq!(card.size.height, height, "{what}, frame {frames}");
                frames += 1;
                assert!(frames < 200, "{what}: it stays");
            }
            assert!(frames > 3, "{what}: seen in {frames} frames");
        }
    }
}
