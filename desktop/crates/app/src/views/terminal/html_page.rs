//! An HTML file drawn as a page, in the viewer's sheet: Page, with its Source
//! a click away. Which files are, how long one may be and whether a page is
//! missing anything is the daemon's word ([`TerminalHtmlFile`]).
//!
//! The file's text is untrusted. Its page ([`preview::file_document`]) is held
//! as that of HTML a tool returned is
//! ([`crate::views::chat::embed`]): no host at all, a sandboxed frame, and a
//! link only through a click the app saw and a question. It is there only while it is shown:
//! Source, or the sheet's end, takes the web view and what runs in it away.

use std::rc::Rc;

use conduit_protocol::TerminalHtmlFile;
use futures::StreamExt as _;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, SharedString, Task, WeakEntity, Window};

use crate::stores::accounts::InSession;
use crate::stores::chat::AccountMark;
use crate::views::chat::embed::{PageMessage, page_message};
use crate::views::chat::inline_web::{InlineWebView, inline_web};
use crate::views::chat::link_question::LinkQuestion;
use crate::views::chat::preview;
use crate::views::chat::server_rule;

const HEIGHT: f32 = 440.;

/// What of the file is shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Side {
    Page,
    Source,
}

/// Esc was pressed in the page: its sheet closes, as from anywhere in it.
pub struct Left;

impl gpui_kit::EventEmitter<Left> for HtmlPage {}

pub struct HtmlPage {
    text: SharedString,
    file: TerminalHtmlFile,
    side: Side,
    /// It could not be shown, or not be held to no host.
    failed: bool,
    /// The rule of the server's admin it is under; the source stands alone
    /// while it isn't known.
    rule: Option<String>,
    account: AccountMark,
    _asks: Option<Task<()>>,
    web: Option<Rc<InlineWebView>>,
    question: LinkQuestion,
    /// The app's own message handler and UI delegate on `web`.
    #[cfg(target_os = "macos")]
    guard: Option<crate::views::chat::web_guard::Guard>,
    _made: Option<Task<()>>,
    _messages: Option<Task<()>>,
    _held: Option<Task<()>>,
}

impl HtmlPage {
    pub fn new(
        text: SharedString,
        file: TerminalHtmlFile,
        began: InSession,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut page = Self {
            text,
            file,
            side: Side::Page,
            failed: !InlineWebView::HELD,
            rule: server_rule::of_account(cx),
            account: AccountMark::now(cx),
            _asks: None,
            web: None,
            question: LinkQuestion::new(began),
            #[cfg(target_os = "macos")]
            guard: None,
            _made: None,
            _messages: None,
            _held: None,
        };
        if let Some(state) = cx.try_global::<crate::AppState>() {
            let session = state.stores.session.clone();
            cx.observe_in(&session, window, |page, _, window, cx| {
                // Another account's rule is none for it.
                if page.account != AccountMark::now(cx) {
                    page._asks = None;
                    return;
                }
                let rule = server_rule::of_account(cx);
                if rule != page.rule {
                    page.rule = rule;
                    page.ask_for_rule(cx);
                    page.drop_view(cx);
                    page.make(window, cx);
                    cx.notify();
                }
            })
            .detach();
        }
        page.ask_for_rule(cx);
        page.make(window, cx);
        cx.on_release(|page, cx| page.question.close(cx)).detach();
        page
    }

    /// Has the rule asked for while the page waits for it.
    fn ask_for_rule(&mut self, cx: &mut Context<Self>) {
        self._asks = self.waits().then(|| server_rule::wait(cx)).flatten();
    }

    /// What is shown now: the source alone where there is no page.
    pub fn side(&self) -> Side {
        if self.offers_page() {
            self.side
        } else {
            Side::Source
        }
    }

    /// Whether there is a page to choose beside the source.
    pub fn offers_page(&self) -> bool {
        !self.file.too_long && !self.failed && self.rule.is_some()
    }

    /// Whether the page waits for the server's rule.
    pub fn waits(&self) -> bool {
        !self.file.too_long && !self.failed && self.rule.is_none()
    }

    pub fn too_long(&self) -> bool {
        self.file.too_long
    }

    /// Whether the page shown lacks what it would load.
    pub fn misses_parts(&self) -> bool {
        self.side() == Side::Page && self.file.misses_parts
    }

    pub fn show(&mut self, side: Side, window: &mut Window, cx: &mut Context<Self>) {
        if side == self.side {
            return;
        }
        self.side = side;
        self.drop_view(cx);
        self.make(window, cx);
        cx.notify();
    }

    fn drop_view(&mut self, cx: &mut Context<Self>) {
        self.question.close(cx);
        #[cfg(target_os = "macos")]
        {
            self.guard = None;
        }
        self.web = None;
        self._made = None;
        self._messages = None;
        self._held = None;
    }

    /// Makes the page aside (it may be long), then shows it, if it is still
    /// wanted.
    fn make(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.side() == Side::Source {
            return;
        }
        let Some(rule) = self.rule.clone() else {
            return;
        };
        let text = self.text.clone();
        // The paper a browser puts behind a page that names no colour of its
        // own, in the dark too, as on the phones.
        let document = cx.background_spawn(async move { preview::file_document(&text, &rule) });
        self._made = Some(cx.spawn_in(window, async move |this, cx| {
            let document = document.await;
            this.update_in(cx, |page, window, cx| page.load(&document, window, cx))
                .ok();
        }));
    }

    fn load(&mut self, document: &str, window: &mut Window, cx: &mut Context<Self>) {
        let builder = wry::WebViewBuilder::new()
            .with_incognito(true)
            .with_devtools(false)
            .with_background_color((255, 255, 255, 255))
            .with_initialization_script_for_main_only(preview::ESCAPE_SCRIPT.to_string(), false)
            .with_navigation_handler(|url: String| preview::own_document(&url))
            .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
        let Some(web) = InlineWebView::held(builder, window, &[], &[]) else {
            return self.fail(cx);
        };
        let (tx, mut rx) = futures::channel::mpsc::unbounded::<String>();
        #[cfg(target_os = "macos")]
        {
            self.guard = crate::views::chat::web_guard::guard(web.webview(), move |body| {
                let _ = tx.unbounded_send(body);
            });
        }
        #[cfg(not(target_os = "macos"))]
        drop(tx);
        self._messages = Some(
            cx.spawn_in(window, async move |this: WeakEntity<Self>, cx| {
                while let Some(body) = rx.next().await {
                    let heard =
                        this.update_in(cx, |page, window, cx| page.heard(&body, window, cx));
                    if heard.is_err() {
                        break;
                    }
                }
            }),
        );
        self._held = web.refused().map(|refused| {
            cx.spawn(async move |this: WeakEntity<Self>, cx| {
                if refused.await.is_ok() {
                    this.update(cx, |page, cx| page.fail(cx)).ok();
                }
            })
        });
        web.load(document);
        self.web = Some(web);
        cx.notify();
    }

    fn fail(&mut self, cx: &mut Context<Self>) {
        self.drop_view(cx);
        self.failed = true;
        cx.notify();
    }

    /// What the page sent: Esc, or a link, which is asked about. Either only
    /// right after a key press or click in this page that the app saw itself.
    fn heard(&mut self, body: &str, window: &mut Window, cx: &mut Context<Self>) {
        if page_message(body) == Some(PageMessage::Escape) {
            if self.escaped() {
                cx.emit(Left);
            }
            return;
        }
        if let Some(url) = link_of(body, || self.user_activated()) {
            self.question.ask(&url, |p| &mut p.question, window, cx);
        }
    }

    #[cfg(test)]
    pub fn ask(&mut self, url: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.question.ask(url, |p| &mut p.question, window, cx);
    }

    fn user_activated(&self) -> bool {
        #[cfg(target_os = "macos")]
        return self
            .web
            .as_ref()
            .is_some_and(|web| crate::views::chat::web_guard::take_activation(web.webview()));
        #[cfg(not(target_os = "macos"))]
        false
    }

    fn escaped(&self) -> bool {
        #[cfg(target_os = "macos")]
        return self
            .web
            .as_ref()
            .is_some_and(|web| crate::views::chat::web_guard::take_escape(web.webview()));
        #[cfg(not(target_os = "macos"))]
        false
    }

    /// The page in its place; none while the source is shown.
    pub fn element(&self) -> Option<AnyElement> {
        (self.side() == Side::Page).then(|| match &self.web {
            Some(web) => inline_web(web.clone(), HEIGHT),
            None => gpui_kit::div()
                .w_full()
                .h(gpui_kit::px(HEIGHT))
                .into_any_element(),
        })
    }
}

/// The link the page's message `body` asks for, once `activated` says that the
/// user clicked or pressed a key in the page.
fn link_of(body: &str, activated: impl FnOnce() -> bool) -> Option<String> {
    let PageMessage::Open(url) = page_message(body)? else {
        return None;
    };
    if activated() {
        return Some(url);
    }
    log::warn!("a terminal's page asked to open a link without a click: refused");
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(too_long: bool) -> TerminalHtmlFile {
        TerminalHtmlFile {
            too_long,
            misses_parts: true,
        }
    }

    fn page_of(
        file: TerminalHtmlFile,
        cx: &mut gpui_kit::TestAppContext,
    ) -> (gpui_kit::Entity<HtmlPage>, &mut gpui_kit::VisualTestContext) {
        cx.update(crate::views::test_globals);
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let accounts = cx.new(|_| crate::stores::accounts::AccountsStore::new(daemon.rpc()));
        let vcx = cx.add_empty_window();
        let page = vcx.update(|window, cx| {
            let began = InSession::now(&accounts, cx);
            cx.new(|cx| HtmlPage::new("<p>High water</p>".into(), file, began, window, cx))
        });
        (page, vcx)
    }

    /// A page's word that Esc was pressed closes nothing by itself.
    #[gpui_kit::test]
    fn a_page_cannot_close_its_own_sheet(cx: &mut gpui_kit::TestAppContext) {
        let (page, vcx) = page_of(file(false), cx);
        let left = Rc::new(std::cell::Cell::new(false));
        let heard = left.clone();
        vcx.update(|_, cx| cx.subscribe(&page, move |_, _: &Left, _| heard.set(true)))
            .detach();
        page.update_in(vcx, |p, window, cx| {
            p.heard(r#"{"type":"escape"}"#, window, cx)
        });
        vcx.run_until_parked();
        assert!(!left.get());
    }

    /// Where no web view can be held, no page is ever offered.
    #[gpui_kit::test]
    fn a_page_is_offered_at_once_or_never(cx: &mut gpui_kit::TestAppContext) {
        let (page, vcx) = page_of(file(false), cx);
        page.read_with(vcx, |p, _| {
            assert_eq!(p.offers_page(), InlineWebView::HELD);
            assert_eq!(p._made.is_some(), InlineWebView::HELD);
        });
    }

    /// Page first; Source, or the sheet closed, while it is made ends it, and
    /// a long file has its source alone, with nothing said to be missing.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_page_is_made_only_while_it_is_shown(cx: &mut gpui_kit::TestAppContext) {
        let (page, vcx) = page_of(file(false), cx);
        page.update_in(vcx, |p, window, cx| {
            assert_eq!((p.side(), p.offers_page()), (Side::Page, true));
            assert!(p.misses_parts());
            p.show(Side::Source, window, cx);
            assert_eq!((p.side(), p.offers_page()), (Side::Source, true));
            assert!(!p.misses_parts() && p.element().is_none());
        });
        vcx.run_until_parked();
        // Made, it would have failed: a test's window takes no web view.
        page.read_with(vcx, |p, _| assert!(p.offers_page() && p._made.is_none()));

        page.update_in(vcx, |p, window, cx| p.show(Side::Page, window, cx));
        let (closed, shown) = (page.downgrade(), page);
        drop(shown);
        vcx.run_until_parked();
        assert!(closed.upgrade().is_none(), "kept after the sheet closed");
    }

    #[gpui_kit::test]
    fn a_long_file_has_its_source_alone(cx: &mut gpui_kit::TestAppContext) {
        let (page, vcx) = page_of(file(true), cx);
        page.read_with(vcx, |p, _| {
            assert_eq!((p.side(), p.offers_page()), (Side::Source, false));
            assert!(p.too_long() && !p.misses_parts() && p._made.is_none());
        });
    }

    /// Without a web view that can be held to no host, the source is shown.
    #[gpui_kit::test]
    fn a_page_that_cannot_be_held_shows_its_source(cx: &mut gpui_kit::TestAppContext) {
        let (page, vcx) = page_of(file(false), cx);
        vcx.run_until_parked();
        page.read_with(vcx, |p, _| {
            assert_eq!((p.side(), p.offers_page()), (Side::Source, false));
        });
    }

    /// A link asks first, one question at a time, and opens nothing once the
    /// page has gone.
    #[gpui_kit::test]
    fn a_link_asks_first(cx: &mut gpui_kit::TestAppContext) {
        use crate::shell::sheet::HeldAnswers;
        cx.update(|cx| cx.set_global(HeldAnswers::default()));
        let (page, vcx) = page_of(file(false), cx);
        let mut opened = None;
        for (url, yes, leaves, asks) in [
            ("https://refused.example/", false, false, 1),
            ("https://tides.example/", true, false, 1),
            ("file:///etc/hosts", true, false, 0),
            ("https://late.example/", true, true, 1),
        ] {
            for _ in 0..2 {
                page.update_in(vcx, |p, window, cx| {
                    p.question.ask(url, |p| &mut p.question, window, cx)
                });
            }
            let answers = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
            assert_eq!(answers.len(), asks, "{url}");
            if leaves {
                page.update(vcx, |p, cx| p.drop_view(cx));
            }
            for answer in answers {
                let _ = answer.send(yes);
            }
            vcx.run_until_parked();
            if yes && !leaves && asks == 1 {
                opened = Some(url.to_string());
            }
            assert_eq!(vcx.opened_url(), opened, "{url}");
        }
    }

    #[test]
    fn a_page_opens_a_link_only_by_a_click() {
        let open = r#"{"type":"open","url":"https://tides.example/"}"#;
        assert_eq!(link_of(open, || false), None);
        assert_eq!(
            link_of(open, || true).as_deref(),
            Some("https://tides.example/")
        );
        for other in [
            r#"{"type":"open","url":"file:///etc/hosts"}"#,
            r#"{"type":"height","height":10}"#,
            "no message",
        ] {
            assert_eq!(link_of(other, || true), None, "{other}");
        }
    }
}
