//! The boxes of a channel and of its threads, as the device keeps them: what is
//! written there is in them again after a quit, with the message it answers. Their
//! files are not: those stay as long as the app runs.
//!
//! Nothing is written over what is stored of a box before that was read.

use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_protocol::{Draft, DraftAnswerDto, DraftRef, DraftSave, methods};
use futures::FutureExt as _;
use futures::future::{BoxFuture, Shared};
use gpui_kit::{AnyWindowHandle, App, Context, Entity, Subscription, Task, Window};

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

    /// What is stored, above what was typed meanwhile.
    fn above(self, typed: Self) -> Self {
        Self {
            words: self.words.above(typed.words),
            answers: typed.answers.or(self.answers),
        }
    }

    fn is_as(&self, other: &Self) -> bool {
        let id = |held: &Self| held.answers.as_ref().map(|a| a.id.clone());
        self.words == other.words && id(self) == id(other)
    }
}

impl From<Draft> for Held {
    fn from(draft: Draft) -> Self {
        let mentions = draft.mentions.unwrap_or_default();
        Self::new(DraftWords::new(draft.text, &mentions), draft.answers)
    }
}

fn save_of(box_: &DraftRef, held: &Held) -> DraftSave {
    let mentions = held.words.mentions().to_vec();
    DraftSave {
        channel_id: box_.channel_id.clone(),
        thread_id: box_.thread_id.clone(),
        account: box_.account.clone(),
        text: Some(held.words.to_string()),
        mentions: Some(mentions).filter(|m| !m.is_empty()),
        answers: held.answers.clone(),
        ..Default::default()
    }
}

/// A box read and stored with what was typed in it, without the window: what was stored,
/// both together, and whether the daemon has that now. None where it keeps nothing.
type ReadLate = Shared<BoxFuture<'static, Result<Option<(Held, Held, Has)>, RpcError>>>;

/// The channel's box (`None`), or that of the thread of a message.
type Of = Option<String>;

/// Whether the daemon has what it was told last.
#[derive(Clone, Copy, PartialEq)]
enum Has {
    Yes,
    /// It was told, and hasn't answered yet.
    Asked,
    /// It can have that, or anything it was told before.
    Unsure,
}

#[derive(Default)]
struct KeptBox {
    /// What the daemon said is stored of it, or was told since to store. None before it
    /// was read.
    last: Option<(Held, Has)>,
    saves: u64,
    /// What is stored once `_pause` is over.
    waits: Option<Held>,
    _read: Option<Task<()>>,
    late: Option<ReadLate>,
    _pause: Option<Task<()>>,
}

pub struct KeptBoxes {
    rpc: Rpc,
    channel_id: String,
    of: HashMap<Of, KeptBox>,
    /// The message that the words kept answer, as it was then.
    answers: Option<DraftAnswerDto>,
    window: Option<AnyWindowHandle>,
    _shown: Option<Subscription>,
}

impl KeptBoxes {
    pub fn new(rpc: Rpc, channel_id: &str) -> Self {
        Self {
            rpc,
            channel_id: channel_id.to_string(),
            of: HashMap::new(),
            answers: None,
            window: None,
            _shown: None,
        }
    }

    pub fn channel_id(&self) -> &str {
        &self.channel_id
    }
}

fn in_box(composer: &Entity<ChatComposer>, cx: &App) -> DraftWords {
    let composer = composer.read(cx);
    DraftWords::new(composer.text(cx), &composer.mentions(cx))
}

impl ChannelWords {
    /// The channel is shown over these, by `store`.
    pub fn shows(
        &mut self,
        store: &Entity<ChannelStore>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.shown = Some(store.downgrade());
        let (answers, chosen) = (self.boxes.answers.clone(), self.replying_to.clone());
        store.update(cx, |s, _| {
            (s.kept_answer, s.replying_to) = (answers, chosen)
        });
        // Another reply is chosen, or none.
        self.boxes._shown = Some(cx.observe(store, |w, _, cx| w.box_changed(false, cx)));
        self.keep_all(cx);
        // Not read yet, as another account came into use.
        for of in [None, self.thread_parent.clone()] {
            self.read_box(of, window, cx);
        }
    }

    /// The channel is about to go: the message that is answered can't be looked up in it
    /// any more.
    pub fn goes(&mut self, cx: &App) {
        self.boxes.answers = self.answered(cx);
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

    fn box_ref(&self, of: &Of) -> DraftRef {
        DraftRef {
            channel_id: Some(self.boxes.channel_id.clone()),
            thread_id: of.clone(),
            account: self.account.clone(),
            ..Default::default()
        }
    }

    /// Gives a box what is stored of it, the first time it is shown. While another
    /// account is in use it isn't asked for.
    pub(super) fn read_box(&mut self, of: Of, window: &mut Window, cx: &mut Context<Self>) {
        self.boxes.window = Some(window.window_handle());
        let kept = self.boxes.of.entry(of.clone()).or_default();
        if kept._read.is_some() {
            return;
        }
        kept._read = Some(cx.spawn_in(window, async move |this, cx| {
            let mut waits = READ_AGAIN.into_iter();
            let mut wait = READ_AGAIN[0];
            loop {
                let Ok(Some(call)) = this.update(cx, |w, _| {
                    if w.is_away() {
                        let kept = w.boxes.of.get_mut(&of);
                        kept.and_then(|kept| kept._read.take());
                        return None;
                    }
                    Some(w.boxes.rpc.call::<methods::DraftsGet>(&w.box_ref(&of)))
                }) else {
                    return;
                };
                match call.await {
                    Ok(draft) => {
                        let _ = cx.update(|window, cx| {
                            let _ = this.update(cx, |w, cx| {
                                if draft.stored {
                                    w.box_read(of, draft.into(), None, window, cx);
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

    /// What is typed in a box that wasn't read yet, stored below what is there: to wait
    /// for, also where the window does nothing any more.
    fn read_late(
        &mut self,
        of: &Of,
        cx: &mut Context<Self>,
    ) -> Option<BoxFuture<'static, Result<(), RpcError>>> {
        let window = self.boxes.window?;
        let typed = self.held(of, cx);
        let (box_, rpc) = (self.box_ref(of), self.boxes.rpc.clone());
        let kept = self.boxes.of.get_mut(of)?;
        if kept.last.is_some() || typed.words.is_empty() {
            return None;
        }
        let late = kept.late.clone().unwrap_or_else(|| {
            let read = rpc.call::<methods::DraftsGet>(&box_);
            let late: ReadLate = async move {
                let draft = read.await?;
                if !draft.stored {
                    return Ok(None);
                }
                let stored = Held::from(draft);
                let both = stored.clone().above(typed);
                let save = rpc.call::<methods::DraftsSave>(&save_of(&box_, &both));
                let has = match save.await {
                    Ok(draft) if draft.stored => Has::Yes,
                    _ => Has::Unsure,
                };
                Ok(Some((stored, both, has)))
            }
            .boxed()
            .shared();
            let (of, answer) = (of.clone(), late.clone());
            // In place of the read under way, which would put the words there twice.
            kept._read = Some(cx.spawn(async move |this, cx| {
                let result = answer.await;
                let _ = window.update(cx, |_, window, cx| {
                    let _ = this.update(cx, |w, cx| {
                        let Some(kept) = w.boxes.of.get_mut(&of) else {
                            return;
                        };
                        kept.late = None;
                        match result {
                            Ok(Some((stored, both, has))) => {
                                w.box_read(of, stored, Some((both, has)), window, cx)
                            }
                            Ok(None) => {}
                            Err(_) => {
                                kept._read = None;
                                w.read_box(of, window, cx);
                            }
                        }
                    });
                });
            }));
            kept.late = Some(late.clone());
            late
        });
        Some(late.map(|r| r.map(|_| ())).boxed())
    }

    /// `stored` goes above what was typed meanwhile. The daemon has that, or what it was
    /// `told` since.
    fn box_read(
        &mut self,
        of: Of,
        stored: Held,
        told: Option<(Held, Has)>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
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
        let last = told.unwrap_or((stored, Has::Yes));
        self.boxes.of.entry(of.clone()).or_default().last = Some(last);
        self.keep(&of, cx);
    }

    /// Whether the daemon hasn't said of a box that it has what is in it: also nothing,
    /// where words were stored that were sent or cleared since.
    pub(super) fn owes_any(&self, cx: &App) -> bool {
        !self.gone && (self.boxes.of.keys()).any(|of| self.unconfirmed(of, cx).is_some())
    }

    /// What the box holds, unless the daemon said that it has just that.
    fn unconfirmed(&self, of: &Of, cx: &App) -> Option<Held> {
        let (last, has) = self.boxes.of.get(of)?.last.as_ref()?;
        let now = self.held(of, cx);
        (*has != Has::Yes || !now.is_as(last)).then_some(now)
    }

    /// The same, unless it was told just that and hasn't answered yet.
    fn untold(&self, of: &Of, cx: &App) -> Option<Held> {
        let now = self.unconfirmed(of, cx)?;
        let (last, has) = self.boxes.of.get(of)?.last.as_ref()?;
        (*has != Has::Asked || !now.is_as(last)).then_some(now)
    }

    /// Another account is in use, or these went with theirs.
    fn is_away(&self) -> bool {
        self.gone || self.away.load(Ordering::Relaxed)
    }

    fn save(
        &self,
        of: &Of,
        held: &Held,
    ) -> impl Future<Output = Result<conduit_protocol::Draft, RpcError>> + Send + 'static + use<>
    {
        let save = save_of(&self.box_ref(of), held);
        self.boxes.rpc.call::<methods::DraftsSave>(&save)
    }

    /// What is written there is stored now, if it isn't.
    pub(super) fn keep(&mut self, of: &Of, cx: &mut Context<Self>) {
        if !self.is_away()
            && let Some(now) = self.untold(of, cx)
        {
            drop(self.tell(of, now, cx));
        }
    }

    /// Stores `now`, and answers once the daemon has. What it says of an earlier save
    /// counts for nothing any more.
    fn tell(
        &mut self,
        of: &Of,
        now: Held,
        cx: &mut Context<Self>,
    ) -> BoxFuture<'static, Result<(), RpcError>> {
        let call = self.save(of, &now);
        let call = call.map(|r| r.map(|draft| draft.stored)).boxed().shared();
        let kept = self.boxes.of.entry(of.clone()).or_default();
        kept.waits = None;
        kept.saves += 1;
        kept.last = Some((now, Has::Asked));
        let (save, of, answer) = (kept.saves, of.clone(), call.clone());
        cx.spawn(async move |this, cx| {
            let result = answer.await;
            if let Err(e) = &result {
                log::warn!("drafts.save (channel): {e}");
            }
            let stored = result.unwrap_or(false);
            let _ = this.update(cx, |w, cx| {
                let Some(kept) = w.boxes.of.get_mut(&of).filter(|k| k.saves == save) else {
                    return;
                };
                if let Some((_, has)) = &mut kept.last {
                    *has = if stored { Has::Yes } else { Has::Unsure };
                }
                if !stored && kept.waits.is_none() {
                    w.keep_after(of, AGAIN, cx);
                }
            });
        })
        .detach();
        call.map(|r| r.map(|_| ())).boxed()
    }

    fn keep_after(&mut self, of: Of, wait: Duration, cx: &mut Context<Self>) {
        let waits = Some(self.held(&of, cx));
        let key = of.clone();
        let pause = cx.spawn(async move |this, cx| {
            cx.background_executor().timer(wait).await;
            let _ = this.update(cx, |w, cx| {
                // Also where nothing is to be stored any more.
                if let Some(kept) = w.boxes.of.get_mut(&key) {
                    kept.waits = None;
                }
                w.keep(&key, cx)
            });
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
        if self.is_away() {
            return;
        }
        match self.untold(&of, cx) {
            // The box tells of its blinking cursor, too.
            Some(now) if self.waits_with(&of, &now) => {}
            Some(now) if now.words.is_empty() => self.keep(&of, cx),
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

    /// The app quits, or the account is left: all that the daemon hasn't said it has, to
    /// wait for.
    pub fn keep_before_leaving(
        &mut self,
        cx: &mut Context<Self>,
    ) -> Vec<BoxFuture<'static, Result<(), RpcError>>> {
        if self.is_away() {
            return vec![];
        }
        let all: Vec<Of> = self.boxes.of.keys().cloned().collect();
        (all.iter())
            .filter_map(|of| match self.unconfirmed(of, cx) {
                Some(now) => Some(self.tell(of, now, cx)),
                None => self.read_late(of, cx),
            })
            .collect()
    }
}
