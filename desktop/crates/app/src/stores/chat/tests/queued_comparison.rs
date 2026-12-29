//! A comparison whose one request goes to the outbox.

use super::*;

#[gpui_kit::test]
fn a_comparison_handed_to_the_outbox_leaves_nothing_streaming(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsGet>(queued_in(QueuedCompletionDto {
        offline: true,
        ..Default::default()
    }));
    let (store, _) = open(&daemon, "c1", cx);
    let told: Rc<RefCell<Vec<String>>> = Rc::default();
    {
        let told = told.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                if let ChatStoreEvent::AnswerFinished { message_id, .. } = e {
                    told.borrow_mut().push(message_id.clone());
                }
            })
            .detach()
        });
    }
    let queued = |id: &str| {
        Event::TurnFinished(TurnFinished {
            chat_id: "c1".into(),
            message_id: id.into(),
            ok: true,
            code: None,
            queued: true,
            held: false,
            stopped_empty: false,
        })
    };
    store.update(cx, |s, cx| {
        s.awaiting = true;
        s.on_event(&turn_started("a1", &["b1", "b2"]), cx);
        s.awaiting = false;
        s.on_event(&queued("b1"), cx);
    });
    store.read_with(cx, |s, _| {
        let left: Vec<_> = s.companions.iter().map(|c| c.message_id.as_str()).collect();
        assert_eq!(left, ["b2"], "each ends on its own");
    });
    store.update(cx, |s, cx| {
        s.on_event(&queued("b2"), cx);
        s.on_event(&queued("a1"), cx);
    });
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(!s.writes());
        assert!(!s.is_streaming());
        assert!(s.answer_queued());
    });
    // Sent after all: every column is still an answer this window waited for.
    store.update(cx, |s, cx| {
        s.on_event(&turn_started("a1", &["b1", "b2"]), cx);
        for id in ["b1", "a1", "b2"] {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: id.into(),
                    text: "High water at six".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        }
    });
    cx.run_until_parked();
    assert_eq!(*told.borrow(), ["b1", "a1", "b2"]);
}
