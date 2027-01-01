//! A page a model made with Open WebUI's `manage_artifact`, in the side pane.
//! The server is asked for it at each click, and it goes with this: the page,
//! the address the server gave for this opening, what it stored and what runs
//! in it. The core says what it may load: from any site, or, when it may call
//! tools, its own files alone. It opens nothing by itself, and keeps the light or
//! dark look it opened in.
//!
//! What the page saves goes to the daemon, which asks back before the first:
//! everybody who can open the page gets it, and a model wrote the page.

use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton};
use conduit_protocol::{
    ArtifactDocument, ArtifactPageAnswer, ArtifactPageMessage, Event, MadeArtifactDto, NoticeLevel,
    TailscaleWebViewProxyDto, methods,
};
use futures::StreamExt as _;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, AsyncApp, AsyncWindowContext, Context, Entity, Role, SharedString, Subscription,
    Task, WeakEntity, Window, div, px,
};

use super::SidePane;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetCloser, SheetSpec, present_sheet_closable};
use crate::shell::sso::{NoPage, tailscale_proxy};
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::artifacts::SavedArtifactsStore;
use crate::stores::connection::ConnectionEvent;
use crate::stores::rpc::Rpc;
use crate::stores::toasts::ToastStore;
use crate::views::chat::blocks::spinner;
use crate::views::chat::inline_web::{InlineWebView, inline_web_fill};
use crate::views::chat::made_artifact_chip::{Refusal, blank, give_back, name_of, query};
use crate::views::chat::markdown::{open_web_link, web_link};
use crate::views::chat::web_guard::{Guard, deliver, guard_with_links, take_activation};

/// A page as it came, until its web view is made.
struct Arrived {
    page: ArtifactDocument,
    rule: Option<TailscaleWebViewProxyDto>,
}

enum State {
    Opening,
    Arrived(Box<Arrived>),
    Shown,
    Refused(Refusal),
}

/// What of the page is still needed once it is shown.
#[derive(Default)]
struct Kept {
    web_address: String,
    loads_other_sites: bool,
    /// Names the open page to the daemon.
    page_id: String,
}

impl Kept {
    fn of(page: &ArtifactDocument) -> Self {
        Self {
            web_address: page.web_address.clone(),
            loads_other_sites: page.loads_other_sites,
            page_id: page.page_id.clone(),
        }
    }
}

/// What the core tells a page of a `change` it doesn't know the end of
/// (`ArtifactSaving._notKnown`): the page keeps it, with `words` under it.
fn not_known(change: &str, words: &str) -> Option<[String; 2]> {
    let change: serde_json::Value = serde_json::from_str(change).ok()?;
    let id = change.get("id")?;
    Some([
        serde_json::json!({"type": "result", "id": id, "error": words, "kept": true}).to_string(),
        serde_json::json!({"type": "saving", "note": words}).to_string(),
    ])
}

/// What the page around it says once the model's page is gone from it
/// (`kArtifactPageEnded`). All else it sends is a change.
const PAGE_ENDED: &str = r#"{"type":"ended"}"#;

/// How long a save may wait for the user's word on the first.
const SAVE_WAIT: Duration = Duration::from_secs(60 * 60);

pub struct MadePage {
    pub artifact: MadeArtifactDto,
    rpc: Rpc,
    toasts: Entity<ToastStore>,
    artifacts: Entity<SavedArtifactsStore>,
    session: InSession,
    /// The daemon no longer has it.
    ended: bool,
    /// Refused because the server was away: how often it had given the list.
    away_at: Option<u64>,
    dark: bool,
    state: State,
    kept: Kept,
    _guard: Option<Guard>,
    view: Option<Rc<InlineWebView>>,
    /// The question over the page, while one is up.
    asking: Option<SheetCloser>,
    _asked: Option<Task<()>>,
    /// The daemon wants the user's word on saving, for the artifact so named.
    saving_asked: Option<String>,
    /// How many changes the daemon has given no last word on.
    unsettled: usize,
    /// The change the question about saving is for, as the page sent it.
    asked_for: Option<String>,
    _account: Subscription,
    _tailscale: Option<Subscription>,
    /// Asks for the rule again, for a page that waits to be drawn.
    _rule: Option<Task<()>>,
    _ended: Option<Task<()>>,
    _links: Option<Task<()>>,
    _messages: Option<Task<()>>,
    /// Waits for word that its content rules can't be set.
    _held: Option<Task<()>>,
    _follow: Option<tailscale_proxy::Following>,
}

impl SidePane {
    /// The pane opens on a page the model made, asked for anew.
    pub fn show_made(&mut self, artifact: MadeArtifactDto, cx: &mut Context<Self>) {
        let Some(rpc) = self.chat.as_ref().map(|c| c.read(cx).rpc()) else {
            return;
        };
        self.listed = false;
        self.show_page(artifact, rpc, cx);
        self.layout
            .update(cx, |l, cx| l.set_side_pane_open(true, cx));
    }

    /// The same beside the Artifacts page's list. The chats' pane stays open
    /// or closed as it was.
    pub fn show_listed(&mut self, artifact: MadeArtifactDto, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        self.listed = true;
        self.show_page(artifact, rpc, cx);
    }

    /// A page of the Artifacts page's list is open.
    pub fn has_listed(&self) -> bool {
        self.listed && self.made.is_some()
    }

    /// Lets go of a page of the Artifacts page's list: `id`'s, or any.
    pub fn close_listed(&mut self, id: Option<&str>, cx: &mut Context<Self>) {
        let of = |page: &MadePage| id.is_none_or(|id| page.artifact.id == id);
        let listed = self.listed;
        if (self.made.take_if(|(page, _)| listed && of(page.read(cx)))).is_some() {
            cx.notify();
        }
    }

    fn show_page(&mut self, artifact: MadeArtifactDto, rpc: Rpc, cx: &mut Context<Self>) {
        let same = |page: &MadePage| page.opening() && page.artifact == artifact;
        if !self.made.as_ref().is_some_and(|(p, _)| same(p.read(cx))) {
            let session = InSession::now(&self.stores.accounts, cx);
            let stores = self.stores.clone();
            let page = cx.new(|cx| MadePage::new(artifact, &rpc, session, &stores, cx));
            let mut changes = cx.observe(&page, |this, _, cx| this.drop_ended(cx));
            if self.listed {
                let list = cx.observe(&stores.artifacts, |this, _, cx| this.open_again(cx));
                changes = Subscription::join(changes, list);
            }
            self.made = Some((page, changes));
        }
        self.drop_page();
        cx.notify();
    }

    /// The server has given the list since it was away for the page beside it:
    /// the page is asked for once more.
    fn open_again(&mut self, cx: &mut Context<Self>) {
        let reads = self.stores.artifacts.read(cx).reads;
        let again = (self.made.as_ref()).and_then(|(page, _)| {
            let page = page.read(cx);
            (page.away_at.is_some_and(|at| reads > at)).then(|| page.artifact.clone())
        });
        if let Some(artifact) = again {
            self.show_listed(artifact, cx);
        }
    }

    /// Takes away a page whose account is no longer the one in charge, and
    /// says so where a change of it may be lost.
    pub(super) fn drop_ended(&mut self, cx: &mut Context<Self>) {
        let gone = self.made.take_if(|(page, _)| !page.read(cx).lasts(cx));
        if let Some((page, _)) = gone {
            page.update(cx, |page, cx| page.say_unsettled(cx));
        }
        cx.notify();
    }

    #[cfg(test)]
    pub fn layout_for_test(&self) -> Entity<crate::stores::layout::LayoutStore> {
        self.layout.clone()
    }

    #[cfg(test)]
    pub fn has_made(&self) -> bool {
        self.made.is_some()
    }

    /// Another click came after the one that asked for the page still on its
    /// way.
    pub fn drop_opening(&mut self, cx: &mut Context<Self>) {
        if self
            .made
            .take_if(|(page, _)| page.read(cx).opening())
            .is_some()
        {
            cx.notify();
        }
    }
}

/// The web view `page` runs in, and what holds it: it stays in its place, and
/// the app hears its main document alone (`on_message`), and where it wants to
/// go (`on_link`).
pub fn page_view(
    page: &ArtifactDocument,
    rule: Option<&TailscaleWebViewProxyDto>,
    dark: bool,
    on_message: impl Fn(String) + 'static,
    on_link: impl Fn(String) + 'static,
    window: &Window,
) -> Option<(Rc<InlineWebView>, Guard)> {
    // As the core's page is behind its content.
    let ground = if dark { 0x12 } else { 0xff };
    let builder = wry::WebViewBuilder::new()
        .with_incognito(true)
        .with_devtools(false)
        .with_background_color((ground, ground, ground, 255))
        .with_initialization_script_for_main_only(page.frame_scripts.clone(), false);
    let rules = page.content_rules.as_deref();
    let address = page.base_url.as_str();
    let mut guard = None;
    let ready = |view: &wry::WebView| {
        guard = guard_with_links(
            view,
            address.to_string(),
            page.any_site,
            on_message,
            on_link,
        );
        guard.is_some() && tailscale_proxy::attach(view, rule)
    };
    let view = InlineWebView::at(address, rules, &page.html, builder, window, ready)?;
    Some((view, guard?))
}

impl MadePage {
    pub fn new(
        artifact: MadeArtifactDto,
        rpc: &Rpc,
        session: InSession,
        stores: &Stores,
        cx: &mut Context<Self>,
    ) -> Self {
        let query = query(&artifact, true, cx);
        let dark = query.theme == "dark";
        let asked = rpc.call::<methods::EmbedsArtifact>(&query);
        let daemon = rpc.clone();
        // Heard to its end, also when another click took its place meanwhile.
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let page = match asked.await {
                Ok(page) => page,
                Err(e) => {
                    let is = |reason: &str| e.args.get("reason").is_some_and(|r| r == reason);
                    let (gone, away) = (is("gone"), is("offline"));
                    let _ = this.update(cx, |s, cx| {
                        s.away_at = away.then(|| s.artifacts.read(cx).reads);
                        s.refuse(Refusal::of(&e, cx.l10n()), cx);
                        if gone {
                            // The daemon's list is without it by now.
                            s.artifacts.update(cx, |a, cx| a.read_again(cx));
                        }
                    });
                    return;
                }
            };
            let kept = Kept::of(&page);
            if this.update(cx, |s, _| s.kept = kept).is_err() {
                give_back(&daemon, &page.page_id);
                return;
            }
            Self::ask_rule(this, page, cx).await;
        })
        .detach();
        cx.on_release(|s, cx| {
            if let Some(question) = s.asking.take() {
                question.close(cx);
            }
            give_back(&s.rpc, &s.kept.page_id);
        })
        .detach();
        Self {
            artifact,
            rpc: rpc.clone(),
            toasts: stores.toasts.clone(),
            artifacts: stores.artifacts.clone(),
            session,
            ended: false,
            away_at: None,
            dark,
            state: State::Opening,
            kept: Kept::default(),
            _guard: None,
            view: None,
            asking: None,
            _asked: None,
            saving_asked: None,
            unsettled: 0,
            asked_for: None,
            _account: cx.subscribe(&stores.connection, |this, _, event, cx| {
                if let ConnectionEvent::Daemon(event) = event
                    && matches!(**event, Event::AccountsChanged(_) | Event::AuthChanged)
                {
                    this.ask_if_ended(cx);
                }
            }),
            _tailscale: Some(cx.observe(&stores.tailscale, |this, _, cx| this.ask_rule_again(cx))),
            _rule: None,
            _ended: None,
            _links: None,
            _messages: None,
            _held: None,
            _follow: None,
        }
    }

    /// Asks which way `page` is to load, and gives it to [`Self::arrived`].
    async fn ask_rule(this: WeakEntity<Self>, page: ArtifactDocument, cx: &mut AsyncApp) {
        let server = page.web_address.clone();
        let arrived = this.clone();
        let asking = cx.update(|cx| {
            tailscale_proxy::with_current_rule(
                server,
                None,
                cx,
                move |rule, cx| {
                    let _ = arrived.update(cx, |s, cx| s.arrived(page, rule, cx));
                    Task::ready(Ok(()))
                },
                Err,
            )
        });
        if let Err(e) = asking.await {
            log::warn!("artifact: no Tailscale rule, not loaded: {e:?}");
            let _ = this.update(cx, |s, cx| match e {
                NoPage::ServersUnread => s.refuse_for(cx.l10n().desktop_embed_servers_unread(), cx),
                NoPage::Rule(_) | NoPage::NotLoaded | NoPage::Blocked(_) => s.not_opened(cx),
            });
        }
    }

    /// Tailscale changed before the page was drawn, which can wait for a menu
    /// over it: it loads under no rule from before.
    fn ask_rule_again(&mut self, cx: &mut Context<Self>) {
        if !matches!(self.state, State::Arrived(_)) {
            return;
        }
        let State::Arrived(arrived) = std::mem::replace(&mut self.state, State::Opening) else {
            unreachable!()
        };
        self._rule = Some(cx.spawn(async move |this, cx| {
            Self::ask_rule(this, arrived.page, cx).await;
        }));
        cx.notify();
    }

    pub fn opening(&self) -> bool {
        matches!(self.state, State::Opening | State::Arrived(_))
    }

    /// Whether the account it was opened for is still the one in charge.
    pub fn lasts(&self, cx: &gpui_kit::App) -> bool {
        !self.ended && self.session.lasts(cx)
    }

    /// Something of the accounts changed, which can be less than who is signed
    /// in: the daemon says whether the page's account is gone.
    fn ask_if_ended(&mut self, cx: &mut Context<Self>) {
        if self.kept.page_id.is_empty() {
            return;
        }
        let asked = self
            .rpc
            .call::<methods::EmbedsArtifactMessage>(&self.blank());
        self._ended = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                if asked.await.is_ok_and(|answer| answer.closed) {
                    let _ = this.update(cx, |s, cx| s.end(cx));
                }
            }),
        );
    }

    fn end(&mut self, cx: &mut Context<Self>) {
        self.ended = true;
        cx.notify();
    }

    /// Says that changes with no last word may be lost, once.
    fn say_unsettled(&mut self, cx: &mut Context<Self>) {
        if std::mem::take(&mut self.unsettled) == 0 {
            return;
        }
        let about = format!("artifact-save-{}", self.artifact.id);
        let words = cx.l10n().artifact_save_unknown();
        self.toasts.update(cx, |t, cx| {
            t.show_about(NoticeLevel::Error, about, words, cx)
        });
    }

    fn refuse(&mut self, why: Refusal, cx: &mut Context<Self>) {
        // What still waits to be saved is not sent any more.
        give_back(&self.rpc, &std::mem::take(&mut self.kept.page_id));
        self.say_unsettled(cx);
        self._guard = None;
        self.view = None;
        self._links = None;
        self._messages = None;
        self._held = None;
        self._follow = None;
        self._asked = None;
        self.saving_asked = None;
        if let Some(question) = self.asking.take() {
            question.close(cx);
        }
        self.state = State::Refused(why);
        cx.notify();
    }

    fn not_opened(&mut self, cx: &mut Context<Self>) {
        let words = cx.l10n().artifact_not_opened();
        self.refuse_for(words, cx);
    }

    fn refuse_for(&mut self, words: String, cx: &mut Context<Self>) {
        let web_address = Some(self.kept.web_address.clone()).filter(|a| !a.is_empty());
        self.refuse(Refusal { words, web_address }, cx);
    }

    fn arrived(
        &mut self,
        page: ArtifactDocument,
        rule: Option<TailscaleWebViewProxyDto>,
        cx: &mut Context<Self>,
    ) {
        if rule
            .as_ref()
            .is_some_and(|rule| tailscale_proxy::refuses(rule, &page.web_address))
        {
            return self.refuse_for(cx.l10n().desktop_embed_needs_tailscale(), cx);
        }
        self.state = State::Arrived(Box::new(Arrived { page, rule }));
        cx.notify();
    }

    /// Makes the web view for the page that came, and loads it.
    fn show(&mut self, arrived: Arrived, window: &mut Window, cx: &mut Context<Self>) {
        let Arrived { page, rule } = arrived;
        let (tx, mut rx) = futures::channel::mpsc::unbounded::<String>();
        let (messages, mut said) = futures::channel::mpsc::unbounded::<String>();
        let on_message = move |payload| {
            let _ = messages.unbounded_send(payload);
        };
        let on_link = move |url| {
            let _ = tx.unbounded_send(url);
        };
        let rule = rule.as_ref();
        let Some((view, guard)) = page_view(&page, rule, self.dark, on_message, on_link, window)
        else {
            return self.not_opened(cx);
        };
        self._guard = Some(guard);
        self._held = view.refused().map(|refused| {
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                if refused.await.is_ok() {
                    let _ = this.update(cx, |s, cx| s.not_opened(cx));
                }
            })
        });
        self._follow = tailscale_proxy::follow_page(page.web_address, None, Self::take_rule, cx);
        self._links = Some(cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                while let Some(url) = rx.next().await {
                    let heard = this.update_in(cx, |s, window, cx| s.on_link(&url, window, cx));
                    if heard.is_err() {
                        break;
                    }
                }
            },
        ));
        self._messages = Some(cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                while let Some(payload) = said.next().await {
                    let heard = this.update_in(cx, |s, window, cx| {
                        let message = ArtifactPageMessage {
                            payload: Some(payload),
                            ..s.blank()
                        };
                        s.send(message, window, cx)
                    });
                    if heard.is_err() {
                        break;
                    }
                }
            },
        ));
        self.view = Some(view);
        self.state = State::Shown;
    }

    /// Tailscale changed while the page is open: it takes the rule as it is
    /// now, or ends when there is none to be had.
    fn take_rule(
        &mut self,
        rule: Result<Option<TailscaleWebViewProxyDto>, String>,
        cx: &mut Context<Self>,
    ) {
        let kept = rule.is_ok_and(|rule| {
            self.view
                .as_ref()
                .is_some_and(|view| tailscale_proxy::attach(view.webview(), rule.as_ref()))
        });
        if !kept {
            log::warn!("artifact: no current Tailscale rule, closed");
            self.not_opened(cx);
        }
    }

    /// The page wants to lead to `url`: only a click or key press in it that
    /// the app saw lets it ask.
    fn on_link(&mut self, url: &str, window: &mut Window, cx: &mut Context<Self>) {
        let view = self.view.as_ref();
        if view.is_some_and(|view| take_activation(view.webview())) {
            let message = ArtifactPageMessage {
                link: Some(url.into()),
                ..self.blank()
            };
            self.send(message, window, cx);
        } else {
            log::info!("an artifact asked to open a link without a click: refused");
        }
    }

    /// Asks before `url`, the daemon's word for where a link leads, opens: a
    /// script of the page can lead anywhere after any click. One question at a
    /// time.
    fn ask(&mut self, url: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(target) = web_link(url).filter(|_| self.asking.is_none()) else {
            return;
        };
        let l10n = cx.l10n();
        let question = SheetSpec::new(
            l10n.mcp_app_open_link_title(),
            target.to_string(),
            l10n.mcp_app_open_link_confirm(),
            l10n.cancel(),
        );
        self.question(question, window, cx, move |_, yes, _, cx| {
            if yes {
                open_web_link(target.as_str(), cx);
            }
        });
    }

    /// Asks `question` over the page, then goes on with `done`, and with the
    /// question about saving if that had to wait.
    fn question(
        &mut self,
        question: SheetSpec,
        window: &mut Window,
        cx: &mut Context<Self>,
        done: impl FnOnce(&mut Self, bool, &mut Window, &mut Context<Self>) + 'static,
    ) {
        // Return may still be on its way to the page.
        let question = question.cancel_default();
        let (answer, closer) = present_sheet_closable(window, question, cx);
        self.asking = Some(closer);
        self._asked = Some(cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let yes = answer.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    s.asking = None;
                    done(s, yes, window, cx);
                    s.ask_to_save(window, cx);
                });
            },
        ));
    }

    /// Asks whether the page may save, once no other question is up.
    fn ask_to_save(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.asking.is_some() {
            return;
        }
        let Some(mut title) = self.saving_asked.take() else {
            return;
        };
        let l10n = cx.l10n();
        if title.is_empty() {
            title = name_of(&self.artifact, l10n);
        }
        let question = SheetSpec::new(
            l10n.artifact_save_title(&title),
            l10n.artifact_save_message(),
            l10n.mcp_app_tool_call_allow(),
            l10n.direct_mcp_approval_deny(),
        );
        self.question(question, window, cx, |s, yes, window, cx| {
            let message = ArtifactPageMessage {
                allow: Some(yes),
                ..s.blank()
            };
            s.send(message, window, cx)
        });
    }

    /// What the daemon is told about the open page, still blank.
    fn blank(&self) -> ArtifactPageMessage {
        blank(&self.kept.page_id)
    }

    /// Tells the daemon `message`, and hands the page what comes back.
    fn send(&mut self, message: ArtifactPageMessage, window: &mut Window, cx: &mut Context<Self>) {
        let sent = message.payload.clone().filter(|p| p != PAGE_ENDED);
        let (change, word) = (sent.is_some(), message.allow.is_some());
        self.unsettled += usize::from(change);
        let rpc = &self.rpc;
        let asked = rpc.call_with_timeout::<methods::EmbedsArtifactMessage>(&message, SAVE_WAIT);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let answer = match asked.await {
                    Ok(answer) => answer,
                    Err(e) => {
                        log::warn!("artifact: a message of the page got no answer: {}", e.code);
                        if change || word {
                            let _ = this.update(cx, |s, cx| s.not_known(sent, cx));
                        }
                        return;
                    }
                };
                let _ = this.update_in(cx, |s, window, cx| {
                    // The change that raised the question is settled by the
                    // reply to the user's word.
                    if !answer.closed && (change && answer.ask.is_none() || word) {
                        s.unsettled = s.unsettled.saturating_sub(1);
                    }
                    if answer.ask.is_some() {
                        s.asked_for = sent;
                    }
                    s.answered(answer, window, cx)
                });
            },
        )
        .detach();
    }

    /// The call with a change, or with the user's word for one, failed. The
    /// change stays unsettled, and the page keeps it and says so. Where there is
    /// no page to say it, a notice does.
    fn not_known(&mut self, sent: Option<String>, cx: &mut Context<Self>) {
        let change = sent.or_else(|| self.asked_for.take());
        let told = change.and_then(|change| not_known(&change, &cx.l10n().artifact_save_unknown()));
        match (&self.view, told) {
            (Some(view), Some(told)) => deliver(view.webview(), &told),
            _ => self.say_unsettled(cx),
        }
    }

    fn answered(
        &mut self,
        answer: ArtifactPageAnswer,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if matches!(self.state, State::Refused(_)) {
            return;
        }
        if answer.closed {
            return self.end(cx);
        }
        if let Some(view) = &self.view {
            deliver(view.webview(), &answer.deliver);
        }
        if let Some(link) = &answer.link {
            self.ask(link, window, cx);
        }
        if answer.ask.is_some() {
            self.saving_asked = answer.ask;
            self.ask_to_save(window, cx);
        }
    }

    /// What the page is called, and Open in Browser.
    pub fn toolbar(&self, cx: &mut Context<Self>) -> AnyElement {
        let t = cx.conduit();
        let l10n = cx.l10n();
        let address = matches!(self.state, State::Shown).then(|| self.kept.web_address.clone());
        div()
            .flex_1()
            .min_w_0()
            .flex()
            .items_center()
            .gap(px(6.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.text)
                    .child(SharedString::from(name_of(&self.artifact, l10n))),
            )
            .when_some(address, |d, address| {
                d.child(
                    IconButton::new(
                        "side-pane-made-in-browser",
                        IconName::Globe,
                        l10n.terminal_open_in_browser_action(),
                    )
                    .size(28., 15.)
                    .round()
                    .on_click(Rc::new(move |_, _, cx| open_web_link(&address, cx))),
                )
            })
            .into_any_element()
    }

    /// The page. While something GPUI draws would lie under it (`covered`)
    /// it is hidden, not stopped: what was done in it stays.
    pub fn body(
        &mut self,
        covered: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        if !covered && matches!(self.state, State::Arrived(_)) {
            let State::Arrived(arrived) = std::mem::replace(&mut self.state, State::Opening) else {
                unreachable!()
            };
            self.show(*arrived, window, cx);
        }
        let t = cx.conduit();
        let (r, m) = (t.roles, t.metrics);
        let l10n = cx.l10n();
        let words = |id: &'static str, words: String| {
            div()
                .id(id)
                .role(Role::Status)
                .aria_label(SharedString::from(words.clone()))
                .text_color(r.text_subtle)
                .child(SharedString::from(words))
        };
        match &self.state {
            State::Opening | State::Arrived(_) => div()
                .id("side-pane-made-opening")
                .role(Role::Status)
                .aria_label(SharedString::from(l10n.desktop_loading()))
                .size_full()
                .flex()
                .items_center()
                .justify_center()
                .child(spinner("side-pane-made-spinner", 16., r.text_subtle))
                .into_any_element(),
            State::Refused(why) => div()
                .size_full()
                .p(px(20.))
                .flex()
                .flex_col()
                .items_start()
                .gap(px(12.))
                .child(words("side-pane-made-refused", why.words.clone()).text_size(px(m.body)))
                .when_some(why.web_address.clone(), |d, address| {
                    d.child(
                        Button::new(
                            "side-pane-made-refused-browser",
                            l10n.terminal_open_in_browser_action(),
                        )
                        .on_click(Rc::new(move |_, _, cx| open_web_link(&address, cx))),
                    )
                })
                .into_any_element(),
            State::Shown => {
                let page = self.view.clone().filter(|_| !covered).map(inline_web_fill);
                let missing = self.kept.loads_other_sites.then(|| {
                    words("side-pane-made-missing", l10n.html_file_missing_parts())
                        .px(px(12.))
                        .py(px(8.))
                        .text_size(px(m.small))
                });
                div()
                    .size_full()
                    .flex()
                    .flex_col()
                    .child(div().flex_1().min_h_0().children(page))
                    .children(missing)
                    .into_any_element()
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_daemon::protocol::{codes, error};
    use conduit_protocol::{TailscaleConfigDto, TailscaleSnapshotDto, TailscaleStatusDto};
    use gpui_kit::{TestAppContext, VisualTestContext};
    use serde_json::json;

    use super::*;
    use crate::shell::sheet::HeldAnswers;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::main_window::MainWindow;
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};

    const WEB: &str = "https://chat.example.com/artifacts/a1";

    fn tides() -> MadeArtifactDto {
        serde_json::from_value(json!({"id": "a1", "title": "Tides"})).unwrap()
    }

    fn answers_with_a_page(daemon: &FakeDaemon) {
        daemon.on::<methods::EmbedsArtifact>(|_| {
            Ok(json!({
                "html": "<p>Tides</p>",
                "baseUrl": "https://embed.conduit.local/",
                "webAddress": WEB,
                "pageId": "p1",
            }))
        });
    }

    fn page(view: &Entity<MainWindow>, vcx: &VisualTestContext) -> Option<Entity<MadePage>> {
        let pane = view.read_with(vcx, |v, _| v.side_pane.clone());
        pane.read_with(vcx, |p, _| p.made.as_ref().map(|(page, _)| page.clone()))
    }

    /// Opens the page; nothing draws in between, as a test window can make
    /// no web view.
    fn open(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
        let pane = view.read_with(vcx, |v, _| v.side_pane.clone());
        pane.update(vcx, |p, cx| p.show_made(tides(), cx));
    }

    fn sign_in_elsewhere(stores: &Stores, vcx: &mut VisualTestContext) {
        stores
            .accounts
            .update(vcx, |a, cx| a.told_active(Some("another"), cx));
        vcx.run_until_parked();
    }

    /// An open page goes with its account, its chat and the pane, which the
    /// daemon hears: a yes to saving holds no longer. A second click while it
    /// opens asks nothing more.
    #[gpui_kit::test]
    fn a_page_goes_with_its_account_its_chat_and_the_pane(cx: &mut TestAppContext) {
        let daemon = chats();
        answers_with_a_page(&daemon);
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        type Leave = fn(&Stores, &Entity<MainWindow>, &mut VisualTestContext);
        let leave: [(&str, Leave); 4] = [
            ("another account", |stores, _, vcx| {
                sign_in_elsewhere(stores, vcx)
            }),
            ("another chat", |stores, _, vcx| {
                stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
                vcx.run_until_parked();
                stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            }),
            ("the pane closed", |_, view, vcx| {
                let pane = view.read_with(vcx, |v, _| v.side_pane.clone());
                pane.update(vcx, |p, cx| p.close(cx));
            }),
            ("the window left", |_, view, vcx| {
                view.update(vcx, |v, cx| v.leaving_screen(cx))
            }),
        ];
        for (n, (case, leave)) in leave.into_iter().enumerate() {
            open(&view, vcx);
            open(&view, vcx);
            assert!(page(&view, vcx).is_some(), "{case}: not opened");
            vcx.run_until_parked();
            leave(&stores, &view, vcx);
            // As it is closed, not once the window has drawn without it: what
            // waits to be saved is not sent any more.
            let told = daemon.calls::<methods::EmbedsArtifactMessage>();
            assert_eq!(told.len(), n + 1, "{case}: not told at once");
            vcx.run_until_parked();
            let told = daemon.calls::<methods::EmbedsArtifactMessage>();
            assert_eq!(told.len(), n + 1, "{case}: not told, or more than once");
            assert_eq!(told[n]["closed"], true, "{case}");
            assert!(page(&view, vcx).is_none(), "{case}: still open");
            let asked = daemon.calls::<methods::EmbedsArtifact>();
            assert_eq!(asked.len(), n + 1, "{case}");
        }
    }

    /// A change nothing is known of is said where the page goes with its
    /// account, and not where the user closes it.
    #[gpui_kit::test]
    fn a_change_that_may_be_lost_is_said(cx: &mut TestAppContext) {
        for (case, reply, allow, user, said) in [
            ("on its way", None, false, false, true),
            ("on its way, the user closed", None, false, true, false),
            (
                "the page went",
                Some(json!({"closed": true})),
                false,
                false,
                true,
            ),
            ("saved", Some(json!({})), false, false, false),
            (
                "asked about",
                Some(json!({"ask": "Tides"})),
                false,
                false,
                true,
            ),
            (
                "allowed, saved",
                Some(json!({"ask": "Tides"})),
                true,
                false,
                false,
            ),
        ] {
            let daemon = chats();
            let _opening = daemon.hold::<methods::EmbedsArtifact>();
            let held = reply
                .is_none()
                .then(|| daemon.hold::<methods::EmbedsArtifactMessage>());
            daemon.on::<methods::EmbedsArtifactMessage>(move |asked| {
                Ok(match (&reply, asked["payload"].as_str()) {
                    (Some(reply), Some(_)) => reply.clone(),
                    _ => json!({}),
                })
            });
            let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
            vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
            open(&view, vcx);
            let made = page(&view, vcx).expect("not opened");
            made.update_in(vcx, |p, window, cx| {
                p.kept.page_id = "p1".into();
                let message = ArtifactPageMessage {
                    payload: Some("{}".into()),
                    ..p.blank()
                };
                p.send(message, window, cx);
            });
            drop(made);
            vcx.run_until_parked();
            // Dropped, one would be answered with No.
            let mut open =
                vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
            if allow {
                let _ = open.remove(0).send(true);
            }
            vcx.run_until_parked();
            if user {
                let pane = view.read_with(vcx, |v, _| v.side_pane.clone());
                pane.update(vcx, |p, cx| p.close(cx));
                vcx.run_until_parked();
            }
            sign_in_elsewhere(&stores, vcx);
            assert!(page(&view, vcx).is_none(), "{case}: still open");
            let words = vcx.update(|_, cx| cx.l10n().artifact_save_unknown());
            let toasts = stores.toasts.read_with(vcx, |t, _| {
                t.toasts.iter().filter(|t| t.message == words).count()
            });
            assert_eq!(toasts, usize::from(said), "{case}");
            drop((held, open));
        }
    }

    #[test]
    fn a_page_keeps_a_change_that_is_not_known() {
        let change = json!({"type": "set", "id": 7, "key": "done", "value": "socks"}).to_string();
        let told = not_known(&change, "Check \"it\"").expect("a change");
        let told = told.map(|m| serde_json::from_str::<serde_json::Value>(&m).unwrap());
        assert_eq!(
            told,
            [
                json!({"type": "result", "id": 7, "error": "Check \"it\"", "kept": true}),
                json!({"type": "saving", "note": "Check \"it\""}),
            ]
        );
        assert_eq!(not_known(PAGE_ENDED, ""), None);
    }

    /// A call that failed says at once that a change may not be saved, also the
    /// one with the user's word: by a notice where there is no page to tell, as in
    /// a test window, and then not again as the account goes. A link that failed
    /// says nothing, nor does the page's word that it ended.
    #[gpui_kit::test]
    fn a_failed_call_is_said_once(cx: &mut TestAppContext) {
        for (case, fails, payload, said) in [
            ("the change", "payload", "{}", 1),
            ("the word", "allow", "{}", 1),
            ("a link", "link", "", 0),
            ("the end", "payload", PAGE_ENDED, 0),
        ] {
            let daemon = chats();
            let _opening = daemon.hold::<methods::EmbedsArtifact>();
            daemon.on::<methods::EmbedsArtifactMessage>(move |asked| {
                if !asked[fails].is_null() {
                    return Err(error(codes::DISCONNECTED, "lost"));
                }
                Ok(match asked["payload"].as_str() {
                    Some(_) => json!({"ask": "Tides"}),
                    None => json!({}),
                })
            });
            let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
            vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
            open(&view, vcx);
            let made = page(&view, vcx).expect("not opened");
            made.update_in(vcx, |p, window, cx| {
                p.kept.page_id = "p1".into();
                let mut message = p.blank();
                if fails == "link" {
                    message.link = Some("https://harbour.example/".into());
                } else {
                    message.payload = Some(payload.into());
                }
                p.send(message, window, cx);
            });
            drop(made);
            vcx.run_until_parked();
            for question in
                vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0))
            {
                let _ = question.send(true);
            }
            vcx.run_until_parked();
            let words = vcx.update(|_, cx| cx.l10n().artifact_save_unknown());
            let toasts = |vcx: &mut VisualTestContext| {
                stores.toasts.read_with(vcx, |t, _| {
                    t.toasts.iter().filter(|t| t.message == words).count()
                })
            };
            assert_eq!(toasts(vcx), said, "{case}");
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            sign_in_elsewhere(&stores, vcx);
            assert!(page(&view, vcx).is_none(), "{case}: still open");
            assert_eq!(toasts(vcx), 0, "{case}: said again");
        }
    }

    /// A page refused while it is open is given back at once, not when the pane
    /// closes: nothing more of it is saved. What waited is said.
    #[gpui_kit::test]
    fn a_refused_page_is_given_back_once(cx: &mut TestAppContext) {
        let daemon = chats();
        let _opening = daemon.hold::<methods::EmbedsArtifact>();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        open(&view, vcx);
        let made = page(&view, vcx).expect("not opened");
        made.update(vcx, |p, cx| {
            p.kept.page_id = "p1".into();
            p.unsettled = 1;
            p.not_opened(cx);
        });
        drop(made);
        vcx.run_until_parked();
        let words = vcx.update(|_, cx| cx.l10n().artifact_save_unknown());
        let said = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.iter().any(|t| t.message == words));
        assert!(said);
        assert!(page(&view, vcx).is_some(), "the pane doesn't say why");
        for after in ["refused", "the pane closed"] {
            let told = daemon.calls::<methods::EmbedsArtifactMessage>();
            assert_eq!(told.len(), 1, "{after}");
            assert_eq!(told[0]["pageId"], "p1");
            assert_eq!(told[0]["closed"], true);
            let pane = view.read_with(vcx, |v, _| v.side_pane.clone());
            pane.update(vcx, |p, cx| p.close(cx));
            vcx.run_until_parked();
        }
        assert!(page(&view, vcx).is_none());
    }

    /// Tailscale changes while a page that came waits to be drawn: its rule is
    /// asked for again, and until that is there it is not drawn.
    #[gpui_kit::test]
    fn a_page_that_waits_takes_the_rule_of_now(cx: &mut TestAppContext) {
        let daemon = chats();
        answers_with_a_page(&daemon);
        let refusing = TailscaleWebViewProxyDto {
            enabled: true,
            host: "127.0.0.1".into(),
            port: 1,
            match_domains: vec!["chat.example.com".into()],
            ..Default::default()
        };
        daemon
            .once::<methods::TailscaleWebviewProxy>(Ok(TailscaleWebViewProxyDto::default()))
            .returns::<methods::TailscaleWebviewProxy>(refusing);
        let (stores, _view, vcx) = bench_on_a_chat(&daemon, cx);
        // In no window, so nothing draws it.
        let made = vcx.update(|_, cx| {
            let rpc = stores.connection.read(cx).rpc();
            let session = InSession::now(&stores.accounts, cx);
            cx.new(|cx| MadePage::new(tides(), &rpc, session, &stores, cx))
        });
        vcx.run_until_parked();
        made.read_with(vcx, |p, _| assert!(matches!(p.state, State::Arrived(_))));
        let slow = daemon.hold::<methods::TailscaleWebviewProxy>();
        stores.tailscale.update(vcx, |store, cx| {
            store.apply_event(
                TailscaleSnapshotDto {
                    config: TailscaleConfigDto::default(),
                    status: TailscaleStatusDto::default(),
                },
                cx,
            )
        });
        vcx.run_until_parked();
        made.read_with(vcx, |p, _| {
            assert!(matches!(p.state, State::Opening), "drawn by the old rule")
        });
        slow.release();
        vcx.run_until_parked();
        let words = vcx.update(|_, cx| cx.l10n().desktop_embed_needs_tailscale());
        made.read_with(vcx, |p, _| match &p.state {
            State::Refused(why) => assert_eq!(why.words, words),
            _ => panic!("not refused"),
        });
    }

    /// A page that can't load says that the saved servers can't be read where
    /// that is so, and not while they are only still loading.
    #[gpui_kit::test]
    fn a_page_kept_off_says_whether_the_saved_servers_are_unread(cx: &mut TestAppContext) {
        for servers_unread in [true, false] {
            let daemon = chats();
            answers_with_a_page(&daemon);
            daemon.returns::<methods::TailscaleWebviewProxy>(TailscaleWebViewProxyDto {
                enabled: true,
                host: "127.0.0.1".into(),
                port: 1,
                servers_unread,
                ..Default::default()
            });
            let (_stores, view, vcx) = bench_on_a_chat(&daemon, cx);
            open(&view, vcx);
            vcx.run_until_parked();
            let words = vcx.update(|_, cx| match servers_unread {
                true => cx.l10n().desktop_embed_servers_unread(),
                false => cx.l10n().desktop_embed_needs_tailscale(),
            });
            let made = page(&view, vcx).expect("not opened");
            made.read_with(vcx, |p, _| match &p.state {
                State::Refused(why) => assert_eq!(why.words, words),
                _ => panic!("not refused, unread: {servers_unread}"),
            });
        }
    }

    /// The accounts change for less than another sign-in (the server's
    /// address): the page goes only when the daemon says so.
    #[gpui_kit::test]
    fn a_change_of_the_accounts_ends_the_page_only_by_the_daemons_word(cx: &mut TestAppContext) {
        let daemon = chats();
        let _opening = daemon.hold::<methods::EmbedsArtifact>();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        open(&view, vcx);
        let made = page(&view, vcx).expect("not opened");
        made.update(vcx, |p, _| p.kept.page_id = "p1".into());
        drop(made);
        for closed in [false, true] {
            daemon.on::<methods::EmbedsArtifactMessage>(move |_| Ok(json!({"closed": closed})));
            stores.connection.update(vcx, |_, cx| {
                cx.emit(ConnectionEvent::Daemon(Box::new(Event::AuthChanged)))
            });
            vcx.run_until_parked();
            assert_eq!(page(&view, vcx).is_none(), closed);
        }
        let asked = &daemon.calls::<methods::EmbedsArtifactMessage>()[0];
        assert_eq!(asked["pageId"], "p1");
        assert_eq!(asked["closed"], false);
    }

    /// What the page leads to, in the daemon's words, opens only after a yes,
    /// and not once the page has gone.
    #[gpui_kit::test]
    fn a_link_asks_first(cx: &mut TestAppContext) {
        let daemon = chats();
        let _opening = daemon.hold::<methods::EmbedsArtifact>();
        daemon.on::<methods::EmbedsArtifactMessage>(|asked| {
            Ok(match asked["link"].as_str() {
                Some(link) if link.contains("own") => json!({"link": WEB}),
                Some(link) if link.starts_with("https:") => json!({"link": link}),
                _ => json!({}),
            })
        });
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        let harbour = "https://harbour.example/";
        for (link, yes, leaves, asks, opens) in [
            (harbour, true, false, 1, Some(harbour)),
            ("https://refused.example/", false, false, 1, None),
            ("https://own.example/", true, false, 1, Some(WEB)),
            ("https://late.example/", true, true, 1, None),
            ("other:thing", true, false, 0, None),
        ] {
            open(&view, vcx);
            let made = page(&view, vcx).expect("not opened");
            made.update_in(vcx, |p, window, cx| {
                p.kept.page_id = "p1".into();
                let message = ArtifactPageMessage {
                    link: Some(link.into()),
                    ..p.blank()
                };
                p.send(message.clone(), window, cx);
                p.send(message, window, cx);
            });
            drop(made);
            vcx.run_until_parked();
            let answers = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
            assert_eq!(answers.len(), asks, "{link}");
            if leaves {
                sign_in_elsewhere(&stores, vcx);
            }
            let before = vcx.opened_url();
            for answer in answers {
                let _ = answer.send(yes);
            }
            vcx.run_until_parked();
            let opened = opens.map(str::to_string).or(before);
            assert_eq!(vcx.opened_url(), opened, "{link}");
        }
    }

    /// Another click while a page is asked for takes its place. The page that
    /// comes too late is given back: the daemon keeps only so many, and would
    /// end one that is open.
    #[gpui_kit::test]
    fn a_page_that_comes_after_another_click_is_given_back(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.on::<methods::EmbedsArtifact>(|asked| {
            Ok(json!({
                "html": "<p>Tides</p>",
                "baseUrl": "https://embed.conduit.local/",
                "webAddress": WEB,
                "pageId": asked["artifact"]["id"],
            }))
        });
        let (_stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let late = daemon.hold_one::<methods::EmbedsArtifact>(0);
        open(&view, vcx);
        let harbour: MadeArtifactDto =
            serde_json::from_value(json!({"id": "a2", "title": "Harbour"})).unwrap();
        let pane = view.read_with(vcx, |v, _| v.side_pane.clone());
        pane.update(vcx, |p, cx| p.show_made(harbour.clone(), cx));
        late.release();
        vcx.run_until_parked();
        let told = daemon.calls::<methods::EmbedsArtifactMessage>();
        // The later one is given back as well: a test window can't show it.
        let back = |t: &&serde_json::Value| t["pageId"] == "a1" && t["closed"] == true;
        assert_eq!(told.iter().filter(back).count(), 1);
        let shown = page(&view, vcx).expect("the later one went");
        assert!(shown.read_with(vcx, |p, _| p.artifact == harbour));
    }

    /// A page taken away for want of a Tailscale rule takes its question with
    /// it, and asks no more.
    #[gpui_kit::test]
    fn a_page_that_can_not_go_on_asks_nothing(cx: &mut TestAppContext) {
        let daemon = chats();
        let _opening = daemon.hold::<methods::EmbedsArtifact>();
        daemon.on::<methods::EmbedsArtifactMessage>(|_| {
            Ok(json!({"link": "https://harbour.example/"}))
        });
        let (_stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        open(&view, vcx);
        let made = page(&view, vcx).expect("not opened");
        made.update_in(vcx, |p, window, cx| {
            p.kept.page_id = "p1".into();
            p.ask("https://harbour.example/", window, cx);
            p.not_opened(cx);
            p.send(p.blank(), window, cx);
        });
        vcx.run_until_parked();
        let questions = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
        assert_eq!(questions.len(), 1, "asked after the page had gone");
        for question in questions {
            let _ = question.send(true);
        }
        vcx.run_until_parked();
        assert_eq!(vcx.opened_url(), None);
    }

    /// The daemon's question about saving: asked once a question about a link
    /// is answered, named, and its answer sent. The page's end is told.
    #[gpui_kit::test]
    fn saving_asks_and_the_answer_and_the_end_are_told(cx: &mut TestAppContext) {
        let daemon = chats();
        let _opening = daemon.hold::<methods::EmbedsArtifact>();
        daemon.on::<methods::EmbedsArtifactMessage>(|asked| {
            Ok(match asked["payload"].as_str() {
                Some(_) => json!({"ask": ""}),
                None => json!({}),
            })
        });
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        let up = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0))
        };
        open(&view, vcx);
        let made = page(&view, vcx).expect("not opened");
        made.update_in(vcx, |p, window, cx| {
            p.kept.page_id = "p1".into();
            p.ask("https://harbour.example/", window, cx);
            let message = ArtifactPageMessage {
                payload: Some("{}".into()),
                ..p.blank()
            };
            p.send(message, window, cx);
        });
        drop(made);
        vcx.run_until_parked();
        let link = up(vcx);
        assert_eq!(link.len(), 1, "both questions at once");
        for answer in link {
            let _ = answer.send(false);
        }
        vcx.run_until_parked();
        let saving = up(vcx);
        assert_eq!(saving.len(), 1, "not asked after the first");
        for answer in saving {
            let _ = answer.send(true);
        }
        vcx.run_until_parked();
        sign_in_elsewhere(&stores, vcx);
        let told: Vec<_> = daemon
            .calls::<methods::EmbedsArtifactMessage>()
            .into_iter()
            .map(|m| {
                (
                    m["payload"].clone(),
                    m["allow"].clone(),
                    m["closed"].clone(),
                )
            })
            .collect();
        assert_eq!(
            told,
            [
                (json!("{}"), json!(null), json!(false)),
                (json!(null), json!(true), json!(false)),
                (json!(null), json!(null), json!(true)),
            ]
        );
    }
}
