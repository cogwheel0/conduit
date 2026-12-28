//! Which copy may write the clipboard: one whose words are still being read,
//! or whose link is still being made, writes only while nothing was copied
//! since, and under the account session it began in.

use gpui_kit::{App, Global};

use crate::stores::accounts::InSession;

/// A copy that has begun.
pub struct CopyTurn {
    turn: u64,
    writes: u64,
    session: Option<InSession>,
}

/// The latest turn: a copy that ends with nothing to copy writes nothing, and
/// is later all the same.
#[derive(Default)]
struct Latest(u64);

impl Global for Latest {}

impl CopyTurn {
    pub fn begin(cx: &mut App) -> Self {
        let latest = &mut cx.default_global::<Latest>().0;
        *latest += 1;
        let turn = *latest;
        let state = cx.try_global::<crate::AppState>();
        Self {
            turn,
            writes: cx.clipboard_writes(),
            session: state.map(|s| InSession::now(&s.stores.accounts, cx)),
        }
    }

    pub fn may_write(&self, cx: &App) -> bool {
        cx.try_global::<Latest>().is_some_and(|l| l.0 == self.turn)
            && cx.clipboard_writes() == self.writes
            && self.session.as_ref().is_none_or(|s| s.lasts(cx))
    }
}
