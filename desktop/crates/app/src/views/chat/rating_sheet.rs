//! Rate This Answer: an answer's full rating, as Open WebUI's rating panel
//! (`RateComment.svelte`) saves it. It opens after a thumb (More › Good
//! Answer or Bad Answer), which is saved first and stands on its own: the
//! sheet adds a score out of ten (6 to 10 for a good answer, 1 to 5 for a
//! bad one, the other half dimmed as the web app has it), one reason and a
//! comment. It opens on what the server holds (`turns.feedback`); Save
//! sends the thumb with them (`turns.rate`), which updates the same
//! evaluation; Remove Rating takes the rating off (`turns.unrate`).
//!
//! The sheet belongs to the account it opened under: another account taking
//! over closes it, and nothing is saved for the first.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::a11y::A11yDisabledExt as _;
use conduit_components::theme::with_alpha;
use conduit_components::views::focus::ControlExt as _;
use conduit_components::views::kit::Button;
use conduit_protocol::RatingDetailsDto;
use gpui_kit::component::input::{InputEvent, Textarea, TextareaState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, ElementId, Entity, FocusHandle, Focusable, Role, SharedString, Subscription,
    Toggled, WeakEntity, Window, div, px, relative,
};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::chat::ChatStore;

pub const WIDTH: f32 = 460.;
pub const HEIGHT: f32 = 470.;

/// Open WebUI's reasons for a good answer, by key.
pub const GOOD_REASONS: &[&str] = &[
    "accurate_information",
    "followed_instructions_perfectly",
    "showcased_creativity",
    "positive_attitude",
    "attention_to_detail",
    "thorough_explanation",
    "other",
];

/// Open WebUI's reasons for a bad answer, by key.
pub const BAD_REASONS: &[&str] = &[
    "dont_like_the_style",
    "too_verbose",
    "not_helpful",
    "not_factually_correct",
    "didnt_fully_follow_instructions",
    "refused_when_it_shouldnt_have",
    "being_lazy",
    "other",
];

/// The scores a thumb allows, as the web app offers them.
pub fn score_fits(score: i64, rating: i64) -> bool {
    if rating == 1 {
        (6..=10).contains(&score)
    } else {
        (1..=5).contains(&score)
    }
}

fn reasons_for(rating: i64) -> &'static [&'static str] {
    if rating == 1 {
        GOOD_REASONS
    } else {
        BAD_REASONS
    }
}

/// A reason's words.
fn reason_label(key: &str, l10n: &crate::l10n::L10n) -> String {
    match key {
        "accurate_information" => l10n.desktop_rating_reason_accurate(),
        "followed_instructions_perfectly" => l10n.desktop_rating_reason_followed_instructions(),
        "showcased_creativity" => l10n.desktop_rating_reason_creative(),
        "positive_attitude" => l10n.desktop_rating_reason_positive(),
        "attention_to_detail" => l10n.desktop_rating_reason_detail(),
        "thorough_explanation" => l10n.desktop_rating_reason_thorough(),
        "dont_like_the_style" => l10n.desktop_rating_reason_style(),
        "too_verbose" => l10n.desktop_rating_reason_verbose(),
        "not_helpful" => l10n.desktop_rating_reason_not_helpful(),
        "not_factually_correct" => l10n.desktop_rating_reason_not_correct(),
        "didnt_fully_follow_instructions" => l10n.desktop_rating_reason_not_followed(),
        "refused_when_it_shouldnt_have" => l10n.desktop_rating_reason_refused(),
        "being_lazy" => l10n.desktop_rating_reason_lazy(),
        "other" => l10n.open_web_ui_prompt_other(),
        // A reason the web app saved that Conduit does not know: as stored.
        other => other.to_string(),
    }
}

/// Opens Rate This Answer for `message_id` of `store`'s chat, over the
/// window in front, on the thumb the chat shows (one still being saved
/// included).
pub fn open(store: WeakEntity<ChatStore>, message_id: String, cx: &mut App) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let Some(window) = cx.active_window() else {
        return;
    };
    let Ok(shown) = store.read_with(cx, |s, _| s.rating_of(&message_id)) else {
        return;
    };
    let title = cx.l10n().desktop_rating_sheet_title();
    let _ = window.update(cx, |_, window, cx| {
        super::sheets::open(window, WIDTH, HEIGHT, &title, cx, move |window, cx| {
            RatingSheet::new(stores, store, message_id, shown, window, cx)
        })
    });
}

pub struct RatingSheet {
    store: WeakEntity<ChatStore>,
    message_id: String,
    /// The account the sheet opened under.
    account: Option<String>,
    stores: Stores,
    /// The thumb: 1 good, -1 bad; none yet (Save needs one).
    pub rating: Option<i64>,
    /// The answer has a rating to remove: shown when the sheet opened, or
    /// held by the server.
    pub rated: bool,
    pub score: Option<i64>,
    pub reason: Option<String>,
    pub comment: Entity<TextareaState>,
    /// Something was chosen or typed here: the saved rating, read late,
    /// does not replace it.
    touched: bool,
    focus: FocusHandle,
    _subscriptions: Vec<Subscription>,
}

impl RatingSheet {
    pub fn new(
        stores: Stores,
        store: WeakEntity<ChatStore>,
        message_id: String,
        rating: Option<i64>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let placeholder = cx.l10n().desktop_rating_comment_placeholder();
        let comment = cx.new(|cx| {
            TextareaState::new(window, cx)
                .auto_grow(3, 6)
                .placeholder(placeholder)
        });
        let account = stores.accounts.read(cx).scope_key();
        let subscriptions = vec![
            cx.subscribe_in(
                &comment,
                window,
                |this: &mut Self, _, e: &InputEvent, _, cx| {
                    if matches!(e, InputEvent::Change) {
                        this.touched = true;
                        cx.notify();
                    }
                },
            ),
            // Another account: the answer is not its own.
            cx.observe(&stores.accounts, |this: &mut Self, accounts, cx| {
                if accounts.read(cx).scope_key() != this.account {
                    super::sheets::close(cx);
                }
            }),
        ];
        // What the server holds, read once a thumb still being saved has
        // landed: never less than what the chat shows.
        let pending = store
            .read_with(cx, |s, _| s.rating_save(&message_id))
            .ok()
            .flatten();
        let (reader, id) = (store.clone(), message_id.clone());
        cx.spawn_in(window, async move |this, cx| {
            if let Some(pending) = pending {
                let _ = pending.await;
            }
            let Ok(read) = reader.read_with(cx, |s, _| s.feedback(&id)) else {
                return;
            };
            let result = read.await;
            let _ = this.update_in(cx, |s: &mut Self, window, cx| match result {
                Ok(saved) => s.adopt(saved, window, cx),
                Err(e) => log::warn!("turns.feedback: {e}"),
            });
        })
        .detach();
        Self {
            store,
            message_id,
            account,
            stores,
            rating,
            rated: rating.is_some(),
            score: None,
            reason: None,
            comment,
            touched: false,
            focus: cx.focus_handle(),
            _subscriptions: subscriptions,
        }
    }

    fn same_account(&self, cx: &App) -> bool {
        self.stores.accounts.read(cx).scope_key() == self.account
    }

    /// What the server holds, read after any save of this answer's thumb
    /// landed, so it is never older than what the chat showed: unless
    /// another account is in charge or something was chosen here meanwhile.
    fn adopt(
        &mut self,
        saved: conduit_protocol::TurnFeedback,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.touched || !self.same_account(cx) {
            return;
        }
        self.rating = saved.rating.filter(|r| *r == 1 || *r == -1);
        self.rated = self.rating.is_some();
        let rating = self.rating;
        self.score = saved
            .details
            .score
            .filter(|s| rating.is_some_and(|r| score_fits(*s, r)));
        self.reason = saved.details.reason.filter(|r| {
            r == "other" || rating.is_some_and(|t| reasons_for(t).contains(&r.as_str()))
        });
        if let Some(text) = saved.details.comment {
            self.comment
                .update(cx, |c, cx| c.set_value(text, window, cx));
        }
        // Setting the text is no choice of the user's.
        self.touched = false;
        cx.notify();
    }

    /// Another thumb: a score or reason said for the other one goes.
    pub fn set_rating(&mut self, rating: i64, cx: &mut Context<Self>) {
        if self.rating == Some(rating) {
            return;
        }
        self.rating = Some(rating);
        self.touched = true;
        self.score = self.score.filter(|s| score_fits(*s, rating));
        self.reason = None;
        cx.notify();
    }

    pub fn set_score(&mut self, score: i64, cx: &mut Context<Self>) {
        if self.rating.is_some_and(|r| score_fits(score, r)) {
            self.touched = true;
            self.score = Some(score);
            cx.notify();
        }
    }

    /// Chooses `reason`, or (chosen again) no reason.
    pub fn toggle_reason(&mut self, reason: &str, cx: &mut Context<Self>) {
        self.touched = true;
        self.reason = if self.reason.as_deref() == Some(reason) {
            None
        } else {
            Some(reason.to_string())
        };
        cx.notify();
    }

    /// What Save sends with the thumb.
    pub fn details(&self, cx: &App) -> RatingDetailsDto {
        let comment = self.comment.read(cx).value().trim().to_string();
        RatingDetailsDto {
            score: self.score,
            reason: self.reason.clone(),
            comment: (!comment.is_empty()).then_some(comment),
        }
    }

    /// Saves the thumb with what was said, and the sheet goes. Nothing
    /// without a thumb.
    pub fn save(&mut self, cx: &mut Context<Self>) {
        let Some(rating) = self.rating else {
            return;
        };
        if self.same_account(cx) {
            let (id, details) = (self.message_id.clone(), self.details(cx));
            let _ = self
                .store
                .update(cx, |s, cx| s.rate(&id, rating, Some(details), cx));
        }
        super::sheets::close(cx);
    }

    /// Takes the rating off, and the sheet goes.
    pub fn remove(&mut self, cx: &mut Context<Self>) {
        if self.same_account(cx) {
            let id = self.message_id.clone();
            let _ = self.store.update(cx, |s, cx| s.unrate(&id, cx));
        }
        super::sheets::close(cx);
    }
}

impl Focusable for RatingSheet {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

/// One choice of a row (a score, a reason): a radio button, dimmed when
/// the thumb does not allow it.
#[allow(clippy::too_many_arguments)]
fn choice(
    id: ElementId,
    label: SharedString,
    spoken: SharedString,
    on: bool,
    enabled: bool,
    square: bool,
    on_click: impl Fn(&mut Window, &mut App) + 'static,
    cx: &App,
) -> gpui_kit::AnyElement {
    let t = cx.conduit().clone();
    let (r, m) = (t.roles, t.metrics);
    let fill = if on {
        with_alpha(r.text, if t.dark { 0.18 } else { 0.10 })
    } else {
        gpui_kit::Hsla::transparent_black()
    };
    div()
        .id(id)
        .role(Role::RadioButton)
        .aria_label(spoken)
        .aria_toggled(if on { Toggled::True } else { Toggled::False })
        .h(px(26.))
        .when(square, |d| d.w(px(30.)).justify_center())
        .when(!square, |d| d.px(px(10.)))
        .flex()
        .items_center()
        .rounded_full()
        .border_1()
        .border_color(r.border)
        .bg(fill)
        .text_size(px(m.small))
        .text_color(if on { r.text } else { r.text_subtle })
        .child(label)
        .when(!enabled, |d| d.opacity(0.4))
        .when(enabled, |d| {
            d.cursor_pointer()
                .hover(|s| s.bg(r.hover))
                .on_click(move |_, window, cx| on_click(window, cx))
                .keyboard_border(cx)
        })
        .a11y_disabled(!enabled)
        .into_any_element()
}

impl Render for RatingSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let (r, m) = (t.roles, t.metrics);
        let weak = cx.entity().downgrade();
        let caption = |text: String| {
            div()
                .text_size(px(m.caption))
                .line_height(relative(1.35))
                .text_color(r.text_subtle)
                .child(SharedString::from(text))
        };

        // The thumb, which may be none yet: two radio buttons.
        let mut thumbs = vec![];
        for (value, label) in [
            (1i64, l10n.desktop_good_response()),
            (-1, l10n.desktop_bad_response()),
        ] {
            let s = weak.clone();
            let label = SharedString::from(label);
            thumbs.push(choice(
                ElementId::NamedInteger("rating-thumb".into(), (value + 1) as u64),
                label.clone(),
                label,
                self.rating == Some(value),
                true,
                false,
                move |_, cx| {
                    let _ = s.update(cx, |s, cx| s.set_rating(value, cx));
                },
                cx,
            ));
        }
        let thumb = div()
            .id("rating-thumb")
            .role(Role::RadioGroup)
            .aria_label(SharedString::from(l10n.desktop_rating_sheet_title()))
            .flex()
            .gap(px(6.))
            .children(thumbs);

        let mut scores = vec![];
        for score in 1..=10i64 {
            let s = weak.clone();
            scores.push(choice(
                ElementId::NamedInteger("rating-score".into(), score as u64),
                SharedString::from(score.to_string()),
                SharedString::from(l10n.desktop_rating_score_of(score)),
                self.score == Some(score),
                self.rating.is_some_and(|r| score_fits(score, r)),
                true,
                move |_, cx| {
                    let _ = s.update(cx, |s, cx| s.set_score(score, cx));
                },
                cx,
            ));
        }
        let score_row = div()
            .flex()
            .flex_col()
            .gap(px(4.))
            .child(
                div()
                    .id("rating-scores")
                    .role(Role::RadioGroup)
                    .aria_label(SharedString::from(l10n.desktop_rating_score()))
                    .flex()
                    .gap(px(5.))
                    .children(scores),
            )
            .child(
                div()
                    .flex()
                    .justify_between()
                    .child(caption(l10n.desktop_rating_awful()))
                    .child(caption(l10n.desktop_rating_amazing())),
            );

        let mut reasons = vec![];
        let reason_keys: &[&str] = self.rating.map_or(&[], reasons_for);
        for (ix, key) in reason_keys.iter().enumerate() {
            let s = weak.clone();
            let label = SharedString::from(reason_label(key, &l10n));
            reasons.push(choice(
                ElementId::NamedInteger("rating-reason".into(), ix as u64),
                label.clone(),
                label,
                self.reason.as_deref() == Some(*key),
                true,
                false,
                move |_, cx| {
                    let _ = s.update(cx, |s, cx| s.toggle_reason(key, cx));
                },
                cx,
            ));
        }

        let body = div()
            .id("rating-body")
            .size_full()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap(px(14.))
            .pb(px(4.))
            .child(div().child(thumb))
            .child(score_row)
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.))
                    .child(caption(l10n.desktop_rating_why()))
                    .child(
                        div()
                            .id("rating-reasons")
                            .role(Role::RadioGroup)
                            .aria_label(SharedString::from(l10n.desktop_rating_why()))
                            .flex()
                            .flex_wrap()
                            .gap(px(6.))
                            .children(reasons),
                    ),
            )
            .child(
                div()
                    .id("rating-comment")
                    .aria_label(SharedString::from(l10n.desktop_rating_comment()))
                    .child(Textarea::new(&self.comment)),
            );

        let button = |id: &'static str, b: Button| {
            div()
                .debug_selector(move || id.into())
                .child(b)
                .into_any_element()
        };
        let remove = {
            let s = weak.clone();
            button(
                "rating-remove",
                Button::new("rating-remove", l10n.desktop_remove_rating())
                    .disabled(!self.rated)
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = s.update(cx, |s, cx| s.remove(cx));
                    })),
            )
        };
        let cancel = button(
            "rating-cancel",
            Button::new("rating-cancel", l10n.cancel())
                .on_click(Rc::new(|_, _, cx| super::sheets::close(cx))),
        );
        let save = {
            let s = weak.clone();
            button(
                "rating-save",
                Button::new("rating-save", l10n.save())
                    .primary()
                    .disabled(self.rating.is_none())
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = s.update(cx, |s, cx| s.save(cx));
                    })),
            )
        };
        super::sheets::frame(
            "rating-sheet",
            l10n.desktop_rating_sheet_title(),
            Some(l10n.desktop_rating_sheet_question()),
            body.into_any_element(),
            vec![remove, div().flex_1().into_any_element(), cancel, save],
            super::sheets::close,
            &t,
        )
        .track_focus(&self.focus)
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{RatedResult, TurnFeedback, methods};
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// An answer `a1` of chat `c1`, rated `rating` in a sheet; `prepare`
    /// sets up the daemon before it opens.
    fn bench(
        cx: &mut TestAppContext,
        rating: Option<i64>,
        prepare: impl FnOnce(&FakeDaemon),
    ) -> (
        FakeDaemon,
        Stores,
        Entity<ChatStore>,
        Entity<RatingSheet>,
        &mut VisualTestContext,
    ) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::TurnsRate>(RatedResult { rated: true });
        daemon.returns::<methods::TurnsUnrate>(RatedResult { rated: false });
        prepare(&daemon);
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        let (s, weak) = (stores.clone(), store.downgrade());
        let (sheet, vcx) = cx.add_window_view(move |window, cx| {
            RatingSheet::new(s, weak, "a1".into(), rating, window, cx)
        });
        vcx.run_until_parked();
        (daemon, stores, store, sheet, vcx)
    }

    fn saved(rating: i64, score: i64, reason: &str, comment: &str) -> TurnFeedback {
        TurnFeedback {
            rating: Some(rating),
            details: RatingDetailsDto {
                score: Some(score),
                reason: Some(reason.into()),
                comment: Some(comment.into()),
            },
        }
    }

    /// Reopened, the sheet shows what was saved with this thumb.
    #[gpui_kit::test]
    fn it_opens_on_what_was_saved(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            d.returns::<methods::TurnsFeedback>(saved(1, 8, "thorough_explanation", "Clear steps"));
        });
        assert_eq!(
            daemon.calls::<methods::TurnsFeedback>(),
            [serde_json::json!({"chatId": "c1", "messageId": "a1"})]
        );
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(s.score, Some(8));
            assert_eq!(s.reason.as_deref(), Some("thorough_explanation"));
            assert_eq!(s.comment.read(cx).value(), "Clear steps");
        });
    }

    /// The sheet that opens right after a thumb reads the server only once
    /// that thumb's own save has landed, so it never shows the rating from
    /// before it (or nothing at all).
    #[gpui_kit::test]
    fn the_sheet_reads_the_server_only_after_the_thumbs_save(cx: &mut TestAppContext) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::TurnsFeedback>(saved(1, 7, "positive_attitude", "Kind words"));
        let held = daemon.hold::<methods::TurnsRate>();
        daemon.returns::<methods::TurnsRate>(RatedResult { rated: true });
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        store.update(cx, |s, cx| s.rate("a1", 1, None, cx));
        let shown = store.read_with(cx, |s, _| s.rating_of("a1"));
        assert_eq!(shown, Some(1));
        let (s, weak) = (stores.clone(), store.downgrade());
        let (sheet, vcx) = cx.add_window_view(move |window, cx| {
            RatingSheet::new(s, weak, "a1".into(), shown, window, cx)
        });
        vcx.run_until_parked();
        assert!(
            daemon.calls::<methods::TurnsFeedback>().is_empty(),
            "read before the thumb was saved"
        );
        held.release();
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsFeedback>().len(), 1);
        sheet.read_with(vcx, |s, _| assert_eq!(s.score, Some(7)));
    }

    /// Opened on an answer with no rating, the sheet has no thumb, and
    /// Save sends nothing until one is chosen.
    #[gpui_kit::test]
    fn with_no_thumb_save_waits_for_one(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, None, |d| {
            d.returns::<methods::TurnsFeedback>(TurnFeedback::default());
        });
        sheet.update(vcx, |s, cx| {
            assert_eq!(s.rating, None);
            assert!(!s.rated);
            s.set_score(3, cx);
            assert_eq!(s.score, None, "no score without a thumb");
            s.save(cx);
        });
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsRate>().is_empty());
        sheet.update(vcx, |s, cx| {
            s.set_rating(-1, cx);
            s.set_score(3, cx);
            s.save(cx);
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsRate>(),
            [serde_json::json!({
                "chatId": "c1", "messageId": "a1", "rating": -1, "details": {"score": 3},
            })]
        );
    }

    /// A score or reason chosen before the saved rating arrives is kept.
    #[gpui_kit::test]
    fn a_choice_made_before_the_saved_rating_arrives_stays(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (_, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(1, 9, "other", "Old words"));
        });
        sheet.update(vcx, |s, cx| s.set_score(7, cx));
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(s.score, Some(7));
            assert!(s.comment.read(cx).value().is_empty());
        });
    }

    /// Another thumb drops a score it does not allow and the reason (each
    /// thumb has its own); Save sends the thumb with what was said.
    #[gpui_kit::test]
    fn save_sends_the_thumb_with_its_score_reason_and_comment(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |_| {});
        sheet.update(vcx, |s, cx| {
            s.set_score(8, cx);
            s.toggle_reason("accurate_information", cx);
            s.set_rating(-1, cx);
            assert_eq!(s.score, None);
            assert_eq!(s.reason, None);
            // A good answer's score is not offered for a bad one.
            s.set_score(8, cx);
            assert_eq!(s.score, None);
            s.set_score(2, cx);
            s.toggle_reason("too_verbose", cx);
        });
        sheet.update_in(vcx, |s, window, cx| {
            s.comment.update(cx, |c, cx| {
                c.set_value("  Half as long would do. ", window, cx)
            })
        });
        sheet.update(vcx, |s, cx| s.save(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsRate>(),
            [serde_json::json!({
                "chatId": "c1",
                "messageId": "a1",
                "rating": -1,
                "details": {"score": 2, "reason": "too_verbose", "comment": "Half as long would do."},
            })]
        );
    }

    #[gpui_kit::test]
    fn remove_rating_takes_it_off(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(-1), |_| {});
        sheet.update(vcx, |s, cx| s.remove(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsUnrate>(),
            [serde_json::json!({"chatId": "c1", "messageId": "a1"})]
        );
        assert!(daemon.calls::<methods::TurnsRate>().is_empty());
    }

    /// Another account taking over: nothing is saved for the first.
    #[gpui_kit::test]
    fn another_account_saves_nothing(cx: &mut TestAppContext) {
        let (daemon, stores, _store, sheet, vcx) = bench(cx, Some(1), |_| {});
        sheet.update(vcx, |s, cx| s.set_score(9, cx));
        crate::views::sheet::bench::switch_account(&stores, vcx);
        sheet.update(vcx, |s, cx| {
            s.save(cx);
            s.remove(cx);
        });
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsRate>().is_empty());
        assert!(daemon.calls::<methods::TurnsUnrate>().is_empty());
    }
}
