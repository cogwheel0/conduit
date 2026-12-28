//! `--e2e continue-shared`: Continue Response and shared chat links on the
//! local Open WebUI and its fake model:
//!
//! * an answer's More › Continue Response: the answer goes on in the same
//!   row, under its own id, and the stored copy is longer afterwards; one
//!   the model adds nothing to settles back into its row, actions and all;
//! * the chat's share link opened as a link clicked in a chat would be:
//!   the shared chat read-only with Clone Chat, which opens the copy;
//! * a link for a server no account is on: nothing opens (the browser is
//!   only offered, and declined here).
//!
//! Every chat this pass makes is deleted at the end.

use std::path::Path;
use std::time::Duration;

use conduit_protocol::{ChatRef, ShareChat, methods};
use gpui_kit::{AsyncApp, point, px};

use super::chat::{chat_store, in_pane, pane, send, sign_in, wait_answer, wait_models};
use super::*;
use crate::stores::chat::{ChatStoreEvent, Role as MessageRole, RowItem};
use crate::views::chat::actions::{RowCommand, RowContext};

fn open_id(cx: &mut App) -> String {
    chat_store(cx)
        .map(|s| s.read(cx).chat_id().to_string())
        .unwrap_or_default()
}

fn last_answer(cx: &mut App) -> Option<RowItem> {
    let store = chat_store(cx)?;
    let s = store.read(cx);
    s.rows()
        .iter()
        .filter_map(|r| s.item(*r))
        .rev()
        .find(|i| i.role == MessageRole::Assistant)
}

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let Some((url, email, password)) = inputs.owui() else {
        return ok(NO_SERVER, false);
    };
    let mut pass = sign_in(&url, &email, &password, cx).await;
    pass &= ok("models.list answered", wait_models(cx).await);
    let model = inputs.model();
    in_pane(cx, move |p, _, cx| {
        p.composer_store
            .update(cx, |c, cx| c.select_model(&model, cx))
    });
    let rpc = cx.update(|cx| cx.global::<AppState>().stores.connection.read(cx).rpc());
    let mut made: Vec<String> = vec![];
    pass &= scenario(dir, &rpc, &mut made, cx).await;

    // ── Clean up: on every way out ─────────────────────────────────────
    let nav = cx.update(|cx| cx.global::<AppState>().stores.navigation.clone());
    nav.update(cx, |n, cx| n.new_chat(false, cx));
    for id in made {
        let gone = rpc
            .call::<methods::ChatsDelete>(&ChatRef { id })
            .await
            .is_ok();
        pass &= ok("a chat this pass made is deleted", gone);
    }
    pass
}

/// The pass itself; every chat it makes goes in `made`, which [`run`]
/// deletes however this ends.
async fn scenario(
    dir: &Path,
    rpc: &crate::stores::rpc::Rpc,
    made: &mut Vec<String>,
    cx: &mut AsyncApp,
) -> bool {
    let mut pass = true;

    // ── Continue Response ──────────────────────────────────────────────
    let nav = cx.update(|cx| cx.global::<AppState>().stores.navigation.clone());
    nav.update(cx, |n, cx| n.new_chat(false, cx));
    settle(cx, 400).await;
    send("Say the word: kiln", cx).await;
    pass &= ok(
        "a new chat answered",
        wait_answer(cx, Duration::from_secs(60)).await,
    );
    let offered = wait_until(cx, Duration::from_secs(30), |cx| {
        !open_id(cx).starts_with("local:")
            && chat_store(cx).is_some_and(|s| s.read(cx).abilities().continue_response)
    })
    .await;
    pass &= ok("the chat offers Continue Response", offered);
    let chat_id = cx.update(open_id);
    made.push(chat_id.clone());
    let Some(answer) = cx.update(last_answer) else {
        return ok("an answer to continue", false);
    };
    let before = answer.text.clone();
    let rows = cx.update(|cx| chat_store(cx).map_or(0, |s| s.read(cx).rows().len()));
    let Some(store) = cx.update(chat_store) else {
        return ok("the chat's store", false);
    };
    let ctx = RowContext {
        store: store.downgrade(),
        pane: cx.update(pane).map(|p| p.downgrade()),
        quick_ask: None,
        key: answer.key.clone(),
        target: answer.key.clone(),
        parts: vec![],
        mergeable: vec![],
        position: point(px(400.), px(300.)),
    };
    in_main(cx, move |_, window, cx| {
        crate::views::chat::actions::run(ctx, RowCommand::ContinueResponse, window, cx)
    });
    let streamed = wait_until(cx, Duration::from_secs(30), |cx| {
        chat_store(cx).is_some_and(|s| s.read(cx).is_streaming())
    })
    .await;
    pass &= ok("the answer streams again", streamed);
    pass &= ok(
        "it finishes",
        wait_answer(cx, Duration::from_secs(90)).await,
    );
    let longer = {
        let before = before.clone();
        let key = answer.key.clone();
        wait_until(cx, Duration::from_secs(30), move |cx| {
            last_answer(cx).is_some_and(|a| {
                a.key == key && a.text.len() > before.len() && a.text.starts_with(before.trim())
            })
        })
        .await
    };
    pass &= ok("the same answer is longer, its words kept", longer);
    let same_rows = cx.update(|cx| chat_store(cx).map_or(0, |s| s.read(cx).rows().len()));
    pass &= ok("no new row", same_rows == rows);
    shoot_main(dir, "continue-response", cx).await;

    // A continuation that adds nothing: the answer settles back into its
    // stored row, with its actions.
    send("Say the word: glaze, nothing to add", cx).await;
    pass &= ok(
        "a second question answered",
        wait_answer(cx, Duration::from_secs(60)).await,
    );
    let Some(second) = cx.update(last_answer) else {
        return ok("an answer to continue", false);
    };
    let ctx = RowContext {
        store: store.downgrade(),
        pane: cx.update(pane).map(|p| p.downgrade()),
        quick_ask: None,
        key: second.key.clone(),
        target: second.key.clone(),
        parts: vec![],
        mergeable: vec![],
        position: point(px(400.), px(300.)),
    };
    // The continuation must have run and ended well: a refused one leaves
    // the row unchanged too.
    let ended: std::rc::Rc<std::cell::RefCell<Option<bool>>> = Default::default();
    let _watch = {
        let (ended, key) = (ended.clone(), second.key.clone());
        cx.update(|cx| {
            cx.subscribe(&store, move |_, event: &ChatStoreEvent, _| match event {
                ChatStoreEvent::AnswerFinished { message_id, .. } if *message_id == key => {
                    *ended.borrow_mut() = Some(true);
                }
                ChatStoreEvent::Failed { .. } | ChatStoreEvent::AnswerFailed { .. } => {
                    *ended.borrow_mut() = Some(false);
                }
                _ => {}
            })
        })
    };
    in_main(cx, move |_, window, cx| {
        crate::views::chat::actions::run(ctx, RowCommand::ContinueResponse, window, cx)
    });
    let finished = {
        let ended = ended.clone();
        wait_until(cx, Duration::from_secs(60), move |_| {
            ended.borrow().is_some()
        })
        .await
    };
    pass &= ok(
        "the empty continuation ran and finished",
        finished && *ended.borrow() == Some(true),
    );
    let unchanged = {
        let (key, text) = (second.key.clone(), second.text.clone());
        wait_until(cx, Duration::from_secs(60), move |cx| {
            chat_store(cx).is_some_and(|s| s.read(cx).live.is_none() && !s.read(cx).is_streaming())
                && last_answer(cx)
                    .is_some_and(|a| a.key == key && a.text == text && a.stored && !a.streaming)
        })
        .await
    };
    pass &= ok(
        "an answer continued with nothing added settles, its actions back",
        unchanged,
    );

    // ── A shared chat's link ───────────────────────────────────────────
    let share = rpc
        .call::<methods::ChatsShare>(&ShareChat {
            id: chat_id.clone(),
            publish: true,
            audience: None,
            unconfirmed_share_id: None,
        })
        .await;
    let Some(link) = share.ok().and_then(|s| s.url) else {
        return ok("the chat has a share link", false);
    };
    cx.update(|cx| crate::views::shared_link::open(link.clone(), true, cx));
    let shown = wait_until(cx, Duration::from_secs(30), |cx| {
        chat_store(cx).is_some_and(|s| {
            let s = s.read(cx);
            s.chat_id().starts_with("shared:")
                && s.read_only()
                && s.shared_link().is_some_and(|l| l.can_clone)
                && !s.loading
        })
    })
    .await;
    pass &= ok(
        "the link opens the shared chat read-only, with Clone",
        shown,
    );
    let composer = cx.update(|cx| pane(cx).is_some_and(|p| p.read(cx).has_composer(cx)));
    pass &= ok("no message box under a shared chat", !composer);
    settle(cx, 400).await;
    shoot_main(dir, "shared-link", cx).await;
    in_pane(cx, |p, _, cx| p.clone_shared(cx));
    let cloned = wait_until(cx, Duration::from_secs(30), |cx| {
        chat_store(cx).is_some_and(|s| {
            let s = s.read(cx);
            !s.chat_id().starts_with("shared:")
                && !s.read_only()
                && s.title().is_some_and(|t| t.starts_with("Clone of"))
        })
    })
    .await;
    pass &= ok("Clone Chat opens a copy of the account's own", cloned);
    made.push(cx.update(open_id));

    // A server no account is on: offered the browser, declined; nothing
    // opens and the chat shown stays. Every sheet from here to the end of
    // the pass is declined, so a late one can never open the browser.
    let shown_before = cx.update(open_id);
    cx.update(|cx| cx.set_global(AutoAnswer(Some(false))));
    let elsewhere = "https://glaze.example.invalid/s/p1";
    // As a link opens (`shared_link::open`): its one lookup, whose answer is
    // recorded and then carried out (the browser offer, declined).
    let answered: std::rc::Rc<std::cell::RefCell<Option<Option<crate::views::shared_link::Plan>>>> =
        Default::default();
    {
        let answered = answered.clone();
        let stores = cx.update(|cx| cx.global::<AppState>().stores.clone());
        cx.update(|cx| {
            crate::views::shared_link::resolve(
                &stores,
                elsewhere.into(),
                false,
                move |plan, cx| {
                    *answered.borrow_mut() = Some(plan.clone());
                    if let Some(plan) = plan {
                        crate::views::shared_link::apply(plan, elsewhere.into(), cx);
                    }
                },
                cx,
            )
        });
    }
    let heard = {
        let answered = answered.clone();
        wait_until(cx, Duration::from_secs(30), move |_| {
            answered.borrow().is_some()
        })
        .await
    };
    settle(cx, 500).await;
    pass &= ok(
        "a link for a server with no account is offered the browser",
        heard
            && matches!(
                answered.borrow().clone().flatten(),
                Some(crate::views::shared_link::Plan::Browser {
                    no_account: true,
                    ..
                })
            ),
    );
    pass &= ok(
        "a link for a server with no account opens nothing here",
        cx.update(open_id) == shown_before,
    );

    pass
}
