//! Changes sent once their sheet has closed: Quit waits for the answer, as nobody would
//! see a notice of an app that is gone.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use futures::FutureExt as _;
use futures::channel::oneshot;
use futures::future::{LocalBoxFuture, Shared};
use gpui_kit::{App, Global, Task};

type Changes = Rc<RefCell<Vec<Shared<oneshot::Receiver<()>>>>>;

#[derive(Default)]
struct OnTheirWay {
    /// The changes not answered yet.
    changes: Changes,
    /// How many Quits wait for them now.
    quits: Rc<Cell<usize>>,
}

impl Global for OnTheirWay {}

/// Those of `changes` not answered yet.
fn unanswered(changes: &Changes) -> Vec<Shared<oneshot::Receiver<()>>> {
    let mut changes = changes.borrow_mut();
    changes.retain(|change| change.clone().now_or_never().is_none());
    changes.clone()
}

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
            let on_their_way = cx.global::<OnTheirWay>();
            let changes = on_their_way.changes.clone();
            (!unanswered(&changes).is_empty()).then(|| {
                let waits = Waits::new(&on_their_way.quits);
                Box::pin(async move {
                    // One made while it waits counts, too.
                    loop {
                        let left = unanswered(&changes);
                        if left.is_empty() {
                            break;
                        }
                        futures::future::join_all(left).await;
                    }
                    drop(waits);
                }) as LocalBoxFuture<'static, ()>
            })
        });
    }
    let (answered, answer) = oneshot::channel();
    let changes = cx.default_global::<OnTheirWay>().changes.clone();
    unanswered(&changes);
    changes.borrow_mut().push(answer.shared());
    Held(answered)
}

/// Whether the sheet down now keeps the app: Quit would not close it without asking.
pub fn holds_quit(cx: &mut App) -> bool {
    super::holding_sheet(cx).is_some()
}

/// Closes the sheet down now, if any, and runs `then` once it has gone. Quit waits for that.
pub fn make_way(cx: &mut App, then: impl FnOnce(&mut App) + 'static) {
    let held = hold_quit(cx);
    super::dismiss(cx);
    super::once_sheet_window_gone(cx, move |cx| {
        let _held = held;
        then(cx)
    });
}

/// Whether a Quit waits for one of them now: what it was refused for is shown at once, and
/// keeps the app.
pub fn quit_waits(cx: &App) -> bool {
    cx.try_global::<OnTheirWay>()
        .is_some_and(|on_their_way| on_their_way.quits.get() > 0)
}

/// Runs the saves an end of the app waits for: done once they have landed, or after
/// [`super::SAVES_BEFORE_QUIT`]. None where nothing is waiting to be saved.
pub(crate) fn saves(cx: &mut App) -> Option<Task<()>> {
    let saves = cx.default_global::<super::BeforeQuit>().0.clone();
    let pending: Vec<_> = saves.iter().filter_map(|save| save(cx)).collect();
    (!pending.is_empty()).then(|| {
        cx.spawn(async move |cx| {
            let timer = cx.background_executor().timer(super::SAVES_BEFORE_QUIT);
            let all = futures::future::join_all(pending);
            let _ = futures::future::select(all, Box::pin(timer)).await;
        })
    })
}
