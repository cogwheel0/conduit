//! What a tool's page in the open chat asks to send.

use conduit_protocol::{MessageBlockDto, MessageBlockKind};
use gpui_kit::Context;
use serde_json::json;

use super::*;
use crate::shell::sheet::{AutoAnswer, AutoAnswered, HeldAnswers};
use crate::stores::chat::RowItem;
use crate::views::chat::embed::EmbedView;
use crate::views::chat::rows::{AssistantRow, RowFlags, RowHost, RowSink};

fn answer_with(embeds: serde_json::Value) -> RowItem {
    let block: MessageBlockDto =
        serde_json::from_value(json!({"kind": "embeds", "embeds": embeds})).unwrap();
    RowItem {
        key: "asks".into(),
        blocks: vec![block],
        ..Default::default()
    }
}

fn says(view: &Entity<EmbedView>, text: &str, vcx: &mut VisualTestContext) -> usize {
    let body = json!({"type": "sendMessage", "text": text}).to_string();
    vcx.update(|window, cx| view.update(cx, |v, cx| v.on_page(body, window, cx)));
    vcx.run_until_parked();
    vcx.read(|cx| cx.try_global::<AutoAnswered>().map_or(0, |a| a.0.len()))
}

fn opens(view: &Entity<EmbedView>, vcx: &mut VisualTestContext) {
    vcx.update(|window, cx| view.update(cx, |v, cx| v.open(window, cx)));
    vcx.run_until_parked();
}

fn only_words(sent: &serde_json::Value) {
    let files = &sent["fileIds"];
    assert!(files.is_null() || files == &json!([]), "{files}");
}

/// The person is asked each time, with the words it wants to send; a yes sends
/// them alone, and one no ends it for that page, also opened again. A page by its
/// address has no way to ask, and none asks where no message may go.
#[gpui_kit::test]
fn a_tools_page_sends_only_what_the_person_agrees_to(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::Pane(pane.downgrade()),
        server_id: None,
        composer: None,
    };
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store
            .update(cx, |c, _| c.attachments.push(uploaded("beds.pdf")));
        p.composer
            .update(cx, |c, cx| c.set_text("My own words", window, cx));
    });
    let box_is_kept = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            assert_eq!(p.composer.read(cx).text(cx), "My own words");
            assert_eq!(p.composer_store.read(cx).attachments.len(), 1);
        });
    };
    let may = || RowFlags {
        can_follow_up: true,
        ..Default::default()
    };
    let item = answer_with(json!([
        {"kind": "html", "source": "<button>June</button>"},
        {"kind": "url", "source": "https://tides.example/"},
        {"kind": "html", "source": "<button>July</button>"},
    ]));
    let row = vcx.new(|_| AssistantRow::new(host, item.clone(), may()));
    let drawn = |flags: RowFlags, vcx: &mut VisualTestContext| {
        let draw = |r: &mut AssistantRow, cx: &mut Context<AssistantRow>| {
            r.set(item.clone(), flags, cx);
            let embeds = item.blocks[0].embeds.clone().unwrap();
            let of = MessageBlockKind::Embeds as usize * 10_000;
            let view = |(k, embed)| r.embed_view(&format!("e{of}.{k}"), embed, true, cx);
            embeds.iter().enumerate().map(view).collect::<Vec<_>>()
        };
        vcx.update(|_, cx| row.update(cx, draw))
    };
    let answer = |yes: bool, vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(yes))));
    };
    let views = drawn(may(), vcx);
    let [june, site, july] = &views[..] else {
        panic!("three embeds")
    };
    for (view, asks) in [(june, true), (site, false)] {
        opens(view, vcx);
        let asked = daemon.calls::<methods::EmbedsDocument>();
        assert_eq!(asked.last().unwrap()["asksToSend"] == true, asks);
    }

    // With the chat's model list out nothing could go: not asked.
    answer(true, vcx);
    let listing = daemon.hold::<methods::ModelsList>();
    pane.update(vcx, |p, cx| {
        p.composer_store.update(cx, |c, cx| c.reconnected(cx))
    });
    assert_eq!(says(june, "Show June", vcx), 0, "asked with its list out");
    listing.release();
    vcx.run_until_parked();

    let sending = daemon.hold::<methods::TurnsSend>();
    assert_eq!(says(june, "Show June", vcx), 1);
    // On its way: no other, though the answer wasn't drawn again since.
    assert_eq!(says(june, "Show May", vcx), 1);
    sending.release();
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["text"], "Show June");
    only_words(&sent[0]);
    box_is_kept(vcx);

    // A page by its address, and an answer that takes no message: not asked.
    assert_eq!(says(site, "Show June", vcx), 1);
    drawn(RowFlags::default(), vcx);
    assert_eq!(says(june, "Show June", vcx), 1);
    let same = drawn(may(), vcx);
    assert_eq!(same, views);

    answer(false, vcx);
    assert_eq!(says(june, "Show July", vcx), 2);
    answer(true, vcx);
    opens(june, vcx);
    assert_eq!(says(june, "Show July", vcx), 2, "asked again after a no");
    assert_eq!(
        says(july, "Show July", vcx),
        3,
        "another page was held to it"
    );
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 2);

    // Another version of the answer can have another page in the same place.
    let turns_to = |source: &str, vcx: &mut VisualTestContext| {
        let other = serde_json::from_value(json!({"kind": "html", "source": source}));
        june.update(vcx, |v, cx| v.set(&other.unwrap(), cx));
        opens(june, vcx);
    };
    turns_to("<button>Next June</button>", vcx);
    assert_eq!(says(june, "Show July", vcx), 4, "held to the no before it");
    turns_to("<button>June</button>", vcx);
    assert_eq!(says(june, "Show July", vcx), 4, "asked again after a no");
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 3);

    // Another page by the time the person says yes: not what they were asked.
    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    says(july, "Show August", vcx);
    let other = serde_json::from_value(json!({"kind": "html", "source": "<p>August</p>"}));
    july.update(vcx, |v, cx| v.set(&other.unwrap(), cx));
    let held = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
    assert_eq!(held.len(), 1);
    for asked in held {
        asked.send(true).unwrap();
    }
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 3);

    // Taken by the chat, it leaves the box as it was, too.
    vcx.update(|_, cx| cx.remove_global::<HeldAnswers>());
    daemon.returns::<methods::TurnsSend>(conduit_protocol::SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u9".into(),
        assistant_message_id: "a9".into(),
    });
    turns_to("<button>September</button>", vcx);
    says(june, "Show September", vcx);
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 4);
    assert_eq!(sent[3]["text"], "Show September");
    only_words(&sent[3]);
    box_is_kept(vcx);
}
