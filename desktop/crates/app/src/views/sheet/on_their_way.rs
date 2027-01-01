//! Changes sent once their sheet has closed: Quit waits for the answer, as nobody would
//! see a notice of an app that is gone.

use std::cell::Cell;
use std::rc::Rc;

use futures::FutureExt as _;
use futures::channel::oneshot;
use futures::future::{LocalBoxFuture, Shared};
use gpui_kit::{App, Global};

/// The changes not answered yet.
#[derive(Default)]
struct OnTheirWay {
    changes: Vec<Shared<oneshot::Receiver<()>>>,
    /// How many Quits wait for them now.
    quits: Rc<Cell<usize>>,
}

impl Global for OnTheirWay {}

/// One Quit that waits, until this is dropped: they are answered, or it waited long enough.
struct Waits(Rc<Cell<usize>>);

impl Waits {
    fn new(quits: &Rc<Cell<usize>>) -> Self {
        quits.set(quits.get() + 1);
        Self(quits.clone())
    }
}

impl Drop for Waits {
    fn drop(&mut self) {
        self.0.set(self.0.get() - 1);
    }
}

/// A change on its way, until this is dropped.
pub struct Held(#[allow(dead_code)] oneshot::Sender<()>);

/// Has Quit wait until what is returned is dropped.
pub fn hold_quit(cx: &mut App) -> Held {
    if cx.try_global::<OnTheirWay>().is_none() {
        super::save_before_quit(cx, |cx| {
            let on_their_way = cx.global_mut::<OnTheirWay>();
            (on_their_way.changes).retain(|change| change.clone().now_or_never().is_none());
            let changes = on_their_way.changes.clone();
            (!changes.is_empty()).then(|| {
                let waits = Waits::new(&on_their_way.quits);
                Box::pin(async move {
                    futures::future::join_all(changes).await;
                    drop(waits);
                }) as LocalBoxFuture<'static, ()>
            })
        });
    }
    let (answered, answer) = oneshot::channel();
    let on_their_way = cx.default_global::<OnTheirWay>();
    (on_their_way.changes).retain(|change| change.clone().now_or_never().is_none());
    on_their_way.changes.push(answer.shared());
    Held(answered)
}

/// Whether a Quit waits for one of them now: what it was refused for is shown at once, and
/// keeps the app.
pub fn quit_waits(cx: &App) -> bool {
    cx.try_global::<OnTheirWay>()
        .is_some_and(|on_their_way| on_their_way.quits.get() > 0)
}
