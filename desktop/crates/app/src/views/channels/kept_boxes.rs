//! The boxes of a channel and of its threads, as the device keeps them: what is
//! written there is in them again after a quit, with the message it answers. Their
//! files are not: those stay as long as the app runs.
//!
//! Nothing is written over what is stored of a box before that was read.

use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{DraftAnswerDto, DraftRef, DraftSave, methods};
use futures::FutureExt as _;
use futures::future::BoxFuture;
use gpui_kit::{App, Context, Entity, Subscription, Task, Window};

use super::words::ChannelWords;
use crate::stores::channel::ChannelStore;
use crate::stores::composer::DraftWords;
use crate::stores::rpc::Rpc;
use crate::views::chat::composer::ChatComposer;

/// From the last key until the words are stored.
const PAUSE: Duration = Duration::from_millis(400);
/// From a save that failed to the next.
const AGAIN: Duration = Duration::from_secs(5);
/// From a read that failed to the next; the last one from then on.
const READ_AGAIN: [Duration; 3] = [
    Duration::from_secs(2),
    Duration::from_secs(5),
    Duration::from_secs(10),
];

/// What a box holds, but for its files. Without words it answers nothing.
#[derive(Clone, Debug, Default)]
struct Held {
    words: DraftWords,
    answers: Option<DraftAnswerDto>,
}

impl Held {
    fn new(words: DraftWords, answers: Option<DraftAnswerDto>) -> Self {
        if words.trim().is_empty() {
            return Self::default();
        }
        Self { words, answers }
    }

    fn is_as(&self, other: &Self) -> bool {
        let id = |held: &Self| held.answers.as_ref().map(|a| a.id.clone());
        self.words == other.words && id(self) == id(other)
    }
}

/// The channel's box (`None`), or that of the thread of a message.
type Of = Option<String>;

#[derive(Default)]
struct KeptBox {
    /// What is stored of it. None before it was read.
    stored: Option<Held>,
    /// What was asked to be stored last, until that is answered.
    asked: Option<(u64, Held)>,
    saves: u64,
    /// What is stored once `_pause` is over.
    waits: Option<Held>,
    _read: Option<Task<()>>,
    _pause: Option<Task<()>>,
}

pub struct KeptBoxes {
    rpc: Rpc,
    channel_id: String,
    of: HashMap<Of, KeptBox>,
    /// The message that the words kept answer, as it was then.
    answers: Option<DraftAnswerDto>,
    _shown: Option<Subscription>,
}

impl KeptBoxes {
    pub fn new(rpc: Rpc, channel_id: &str) -> Self {
        Self {
            rpc,
            channel_id: channel_id.to_string(),
            of: HashMap::new(),
            answers: None,
            _shown: None,
        }
    }
}

fn in_box(composer: &Entity<ChatComposer>, cx: &App) -> DraftWords {
    let composer = composer.read(cx);
    DraftWords::new(composer.text(cx), &composer.mentions(cx))
}

impl ChannelWords {
    /// The channel is shown over these, by `store`.
    pub fn shows(&mut self, store: &Entity<ChannelStore>, cx: &mut Context<Self>) {
        self.shown = Some(store.downgrade());
        let (answers, chosen) = (self.boxes.answers.clone(), self.replying_to.clone());
        store.update(cx, |s, _| {
            (s.kept_answer, s.replying_to) = (answers, chosen)
        });
        // Another reply is chosen, or none.
        self.boxes._shown = Some(cx.observe(store, |w, _, cx| w.box_changed(false, cx)));
        self.keep_all(cx);
    }

    /// The message that the channel's next one answers.
    fn answered(&self, cx: &App) -> Option<DraftAnswerDto> {
        let shown = self.shown.as_ref().and_then(|s| s.upgrade());
        let id = match &shown {
            Some(store) => store.read(cx).replying_to.clone()?,
            None => self.replying_to.clone()?,
        };
        let there = shown.and_then(|store| {
            store.read(cx).message(&id).map(|m| DraftAnswerDto {
                id: id.clone(),
                name: m.user.as_ref().map(|u| u.name.clone()).unwrap_or_default(),
                text: m.display.clone(),
            })
        });
        let kept = self.boxes.answers.clone().filter(|a| a.id == id);
        Some(there.or(kept).unwrap_or(DraftAnswerDto {
            id,
            name: String::new(),
            text: String::new(),
        }))
    }

    fn held(&self, of: &Of, cx: &App) -> Held {
        match of {
            None => Held::new(in_box(&self.composer, cx), self.answered(cx)),
            Some(_) if self.thread_parent == *of => {
                Held::new(in_box(&self.thread_composer, cx), None)
            }
            Some(parent) => {
                let left = self.thread_drafts.get(parent);
                let words = left.map(|(text, used)| DraftWords::new(text.clone(), &used.mentions));
                Held::new(words.unwrap_or_default(), None)
            }
        }
    }

    /// Gives a box what is stored of it, the first time it is shown.
    pub(super) fn read_box(&mut self, of: Of, window: &mut Window, cx: &mut Context<Self>) {
        let kept = self.boxes.of.entry(of.clone()).or_default();
        if kept._read.is_some() {
            return;
        }
        kept._read = Some(cx.spawn_in(window, async move |this, cx| {
            let mut waits = READ_AGAIN.into_iter();
            let mut wait = READ_AGAIN[0];
            loop {
                let Ok(call) = this.update(cx, |w, _| {
                    w.boxes.rpc.call::<methods::DraftsGet>(&DraftRef {
                        channel_id: Some(w.boxes.channel_id.clone()),
                        thread_id: of.clone(),
                        account: w.account.clone(),
                        ..Default::default()
                    })
                }) else {
                    return;
                };
                match call.await {
                    Ok(draft) => {
                        let _ = cx.update(|window, cx| {
                            let _ = this.update(cx, |w, cx| {
                                if draft.stored {
                                    let mentions = draft.mentions.unwrap_or_default();
                                    let words = DraftWords::new(draft.text, &mentions);
                                    w.box_read(of, Held::new(words, draft.answers), window, cx);
                                }
                            });
                        });
                        return;
                    }
                    Err(e) => log::warn!("drafts.get (channel): {e}"),
                }
                wait = waits.next().unwrap_or(wait);
                cx.background_executor().timer(wait).await;
            }
        }));
    }

    /// `stored` goes above what was typed meanwhile.
    fn box_read(&mut self, of: Of, stored: Held, window: &mut Window, cx: &mut Context<Self>) {
        if self.gone {
            return;
        }
        let (text, mentions) = stored.words.clone().into_parts();
        if !text.is_empty() {
            match &of {
                None => {
                    self.composer
                        .update(cx, |c, cx| c.restore_with(&text, &mentions, window, cx));
                }
                Some(_) if self.thread_parent == of => {
                    self.thread_composer
                        .update(cx, |c, cx| c.restore_with(&text, &mentions, window, cx));
                }
                Some(parent) => {
                    // That thread was left by now.
                    let (typed, used) = (self.thread_drafts.remove(parent))
                        .unwrap_or_else(|| (String::new(), self.thread_store.read(cx).text_only()));
                    let typed = DraftWords::new(typed, &used.mentions);
                    let (text, mentions) = stored.words.clone().above(typed).into_parts();
                    self.thread_drafts
                        .insert(parent.clone(), (text, used.with_mentions(mentions)));
                }
            }
        }
        let shown = self.shown.as_ref().and_then(|s| s.upgrade());
        if let Some(answers) = stored.answers.clone()
            && self.answered(cx).is_none()
        {
            self.boxes.answers = Some(answers.clone());
            match &shown {
                Some(store) => store.update(cx, |s, cx| {
                    let id = answers.id.clone();
                    s.kept_answer = Some(answers);
                    s.reply_to(Some(id), cx);
                }),
                None => self.replying_to = Some(answers.id),
            }
        }
        if let Some(store) = shown {
            // The box of a read-only channel comes with its words.
            store.update(cx, |_, cx| cx.notify());
        }
        self.boxes.of.entry(of.clone()).or_default().stored = Some(stored);
        self.keep(&of, cx);
    }

    /// Whether a box holds something else than what is stored of it: also nothing, where
    /// words are stored that were sent or cleared since.
    pub(super) fn owes_any(&self, cx: &App) -> bool {
        !self.gone && (self.boxes.of.keys()).any(|of| self.differs(of, false, cx).is_some())
    }

    /// What the box holds, where that isn't stored, nor `asked` to be, and can be now.
    fn unsaved(&self, of: &Of, asked: bool, cx: &App) -> Option<Held> {
        if self.gone || self.away.load(Ordering::Relaxed) {
            return None;
        }
        self.differs(of, asked, cx)
    }

    fn differs(&self, of: &Of, asked: bool, cx: &App) -> Option<Held> {
        let kept = self.boxes.of.get(of)?;
        let stored = kept.stored.as_ref()?;
        let last = match &kept.asked {
            Some((_, last)) if asked => last,
            _ => stored,
        };
        let now = self.held(of, cx);
        (!now.is_as(last)).then_some(now)
    }

    fn save(
        &self,
        of: &Of,
        held: &Held,
    ) -> impl Future<Output = Result<conduit_protocol::Draft, RpcError>> + Send + 'static + use<>
    {
        let mentions = held.words.mentions().to_vec();
        self.boxes.rpc.call::<methods::DraftsSave>(&DraftSave {
            channel_id: Some(self.boxes.channel_id.clone()),
            thread_id: of.clone(),
            text: Some(held.words.to_string()),
            mentions: Some(mentions).filter(|m| !m.is_empty()),
            answers: held.answers.clone(),
            account: self.account.clone(),
            ..Default::default()
        })
    }

    /// What is written there is stored now, if it isn't.
    pub(super) fn keep(&mut self, of: &Of, cx: &mut Context<Self>) {
        let Some(now) = self.unsaved(of, true, cx) else {
            return;
        };
        let call = self.save(of, &now);
        let Some(kept) = self.boxes.of.get_mut(of) else {
            return;
        };
        kept.waits = None;
        kept.saves += 1;
        let save = kept.saves;
        kept.asked = Some((save, now.clone()));
        let of = of.clone();
        cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |w, cx| {
                let Some(kept) = w.boxes.of.get_mut(&of) else {
                    return;
                };
                let is_last = kept.asked.as_ref().is_some_and(|(last, _)| *last == save);
                if is_last {
                    kept.asked = None;
                }
                match result {
                    Ok(draft) if draft.stored => kept.stored = Some(now),
                    Ok(_) => {}
                    Err(e) => {
                        log::warn!("drafts.save (channel): {e}");
                        if is_last {
                            w.keep_after(of, AGAIN, cx);
                        }
                    }
                }
            });
        })
        .detach();
    }

    fn keep_after(&mut self, of: Of, wait: Duration, cx: &mut Context<Self>) {
        let waits = Some(self.held(&of, cx));
        let key = of.clone();
        let pause = cx.spawn(async move |this, cx| {
            cx.background_executor().timer(wait).await;
            let _ = this.update(cx, |w, cx| w.keep(&key, cx));
        });
        if let Some(kept) = self.boxes.of.get_mut(&of) {
            (kept.waits, kept._pause) = (waits, Some(pause));
        }
    }

    /// The channel's box changed, or that of the open thread. Empty, as once its
    /// message is sent, that is stored at once.
    pub(super) fn box_changed(&mut self, in_thread: bool, cx: &mut Context<Self>) {
        let of = match in_thread {
            false => None,
            true if self.thread_parent.is_some() => self.thread_parent.clone(),
            true => return,
        };
        match self.unsaved(&of, true, cx) {
            Some(now) if now.words.is_empty() => self.keep(&of, cx),
            // The box tells of its blinking cursor, too.
            Some(now) if self.waits_with(&of, &now) => {}
            Some(_) => self.keep_after(of, PAUSE, cx),
            None => {}
        }
    }

    /// Whether just `now` is to be stored, once a pause is over.
    fn waits_with(&self, of: &Of, now: &Held) -> bool {
        let waits = self.boxes.of.get(of).and_then(|kept| kept.waits.as_ref());
        waits.is_some_and(|waits| waits.is_as(now))
    }

    /// Stores what the pause after the last key still holds back.
    pub fn keep_all(&mut self, cx: &mut Context<Self>) {
        let all: Vec<Of> = self.boxes.of.keys().cloned().collect();
        for of in all {
            self.keep(&of, cx);
        }
    }

    /// The app quits: all that the daemon hasn't said it has, to wait for.
    pub fn keep_on_quit(&self, cx: &App) -> Vec<BoxFuture<'static, Result<(), RpcError>>> {
        let all = self.boxes.of.keys();
        all.filter_map(|of| {
            let call = self.save(of, &self.unsaved(of, false, cx)?);
            Some(async move { call.await.map(|_| ()) }.boxed())
        })
        .collect()
    }
}
