//! The question before a page somebody else wrote leads out of the app: any
//! click in it lets a script of it ask for any address, one that carries what
//! the page holds among them. So the user sees where it leads, and says yes.

use gpui_kit::{App, Context, Task, Window};

use super::markdown::{open_web_link, web_link};
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetCloser, SheetSpec, present_sheet_closable};

/// A page's question about a link, one at a time. Dropped, it opens nothing.
#[derive(Default)]
pub struct LinkQuestion {
    asking: Option<SheetCloser>,
    _asked: Option<Task<()>>,
}

impl LinkQuestion {
    /// Asks over `window` whether `url` is to open. `of` finds the question
    /// again in the page it is of.
    pub fn ask<V: 'static>(
        &mut self,
        url: &str,
        of: fn(&mut V) -> &mut Self,
        window: &Window,
        cx: &mut Context<V>,
    ) {
        let Some(target) = web_link(url).filter(|_| self.asking.is_none()) else {
            return;
        };
        let l10n = cx.l10n();
        // Return may still be on its way to the page: it cancels.
        let question = SheetSpec::new(
            l10n.mcp_app_open_link_title(),
            target.to_string(),
            l10n.mcp_app_open_link_confirm(),
            l10n.cancel(),
        )
        .cancel_default();
        let (answer, closer) = present_sheet_closable(window, question, cx);
        self.asking = Some(closer);
        self._asked = Some(cx.spawn(async move |page, cx| {
            let yes = answer.await;
            page.update(cx, |page, cx| {
                of(page).asking = None;
                if yes {
                    open_web_link(target.as_str(), cx);
                }
            })
            .ok();
        }));
    }

    /// The page goes: its question with it, unanswered.
    pub fn close(&mut self, cx: &mut App) {
        self._asked = None;
        if let Some(asking) = self.asking.take() {
            asking.close(cx);
        }
    }
}
