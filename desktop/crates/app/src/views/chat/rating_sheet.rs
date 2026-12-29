//! Rate This Answer (More › Rate This Answer…, and each column of a
//! comparison): an answer's full rating, as Open WebUI's rating panel
//! (`RateComment.svelte`) saves it. Beside the thumb (Good Answer or Bad
//! Answer, which More also saves alone), a score out of ten (6 to 10 for a
//! good answer, 1 to 5 for a bad one, the other half dimmed as the web app
//! has it), one reason and a comment. It reads what the server holds
//! (`turns.feedback`) once a thumb still being saved has landed, and fills
//! every field the user has not set; Save and Remove Rating wait for that
//! read. Save sends the thumb with the rest (`turns.rate`), updating the
//! same evaluation; Remove Rating takes the rating off (`turns.unrate`).
//!
//! The sheet belongs to the account it opened under: another account taking
//! over closes it, and nothing is saved for the first.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::a11y::A11yDisabledExt as _;
use conduit_components::theme::with_alpha;
use conduit_components::views::focus::{RadioGroupExt as _, radio_option_id};
use conduit_components::views::kit::Button;
use conduit_protocol::RatingDetailsDto;
use gpui_kit::component::input::{InputEvent, Textarea, TextareaState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, Entity, FocusHandle, Focusable, Role, SharedString, Subscription, Toggled,
    WeakEntity, Window, div, px, relative,
};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::chat::ChatStore;
use crate::views::forms;

pub const WIDTH: f32 = 460.;
pub const HEIGHT: f32 = 450.;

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
    // Deferred: a menu's action or a row's button runs while its window is
    // being updated, and the sheet hangs from that window.
    cx.defer(move |cx| open_now(store, message_id, cx));
}

fn open_now(store: WeakEntity<ChatStore>, message_id: String, cx: &mut App) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let Some(window) = cx.active_window() else {
        return;
    };
    // Held while the sheet is open: another chat opened meanwhile lets the
    // pane drop this one, and Save or Remove Rating must still reach it.
    let Some(store) = store.upgrade() else {
        return;
    };
    if !store.read(cx).abilities().rate {
        return;
    }
    let shown = store.read(cx).rating_of(&message_id);
    let title = cx.l10n().desktop_rating_sheet_title();
    let _ = window.update(cx, |_, window, cx| {
        super::sheets::open(window, WIDTH, HEIGHT, &title, cx, move |window, cx| {
            RatingSheet::new(stores, store, message_id, shown, window, cx)
        })
    });
}

pub struct RatingSheet {
    store: Entity<ChatStore>,
    message_id: String,
    /// The account the sheet opened under.
    account: Option<String>,
    /// Nobody is known to be in charge: the service started again.
    account_unread: bool,
    stores: Stores,
    /// The thumb: 1 good, -1 bad; none yet (Save needs one).
    pub rating: Option<i64>,
    /// The server holds a rating to remove.
    pub rated: bool,
    pub score: Option<i64>,
    /// Open WebUI's reason key, kept as saved even when the sheet does not
    /// list it.
    pub reason: Option<String>,
    pub comment: Entity<TextareaState>,
    /// The server's rating has been read: until then Save and Remove Rating
    /// wait, since a Save would replace a score, reason and comment it never
    /// read.
    pub loaded: bool,
    /// What the user chose or typed here, field by field: the server's
    /// rating, read late, fills only the others.
    edited: Edited,
    /// The last read of the server's rating failed: said, with Try Again.
    pub load_failed: bool,
    /// Reads asked (the failure is heard again for each).
    reads: u64,
    /// The comment is being set from the server's rating, not typed.
    filling: bool,
    focus: FocusHandle,
    _subscriptions: Vec<Subscription>,
}

#[derive(Clone, Copy, Debug, Default)]
struct Edited {
    rating: bool,
    score: bool,
    reason: bool,
    comment: bool,
}

impl RatingSheet {
    pub fn new(
        stores: Stores,
        store: Entity<ChatStore>,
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
                    if matches!(e, InputEvent::Change) && !this.filling {
                        this.edited.comment = true;
                        cx.notify();
                    }
                },
            ),
            // Another account: the answer is not its own.
            cx.observe_in(
                &stores.accounts,
                window,
                |this: &mut Self, accounts, window, cx| {
                    let accounts = accounts.read(cx);
                    if accounts.is_another(&this.account) {
                        super::sheets::close(cx);
                    } else if accounts.known_scope().is_none() {
                        this.account_unread = true;
                    } else if std::mem::take(&mut this.account_unread) && !this.loaded {
                        // Asked of the service that ended.
                        this.read_again(window, cx);
                    }
                },
            ),
        ];
        // Focus starts in the sheet, so Tab, the arrows and Esc reach it at
        // once.
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        let mut sheet = Self {
            store,
            message_id,
            account,
            account_unread: false,
            stores,
            rating,
            rated: false,
            score: None,
            reason: None,
            comment,
            loaded: false,
            load_failed: false,
            reads: 0,
            edited: Edited::default(),
            filling: false,
            focus,
            _subscriptions: subscriptions,
        };
        sheet.read_saved(window, cx);
        sheet
    }

    /// Reads what the server holds, once a thumb still being saved has
    /// landed: never less than what the chat shows.
    fn read_saved(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.reads += 1;
        let round = self.reads;
        let pending = self.store.read(cx).rating_save(&self.message_id);
        let (reader, id) = (self.store.clone(), self.message_id.clone());
        cx.spawn_in(window, async move |this, cx| {
            if let Some(pending) = pending {
                let _ = pending.await;
            }
            let read = reader.read_with(cx, |s, _| s.feedback(&id));
            let result = read.await;
            let _ = this.update_in(cx, |s: &mut Self, window, cx| {
                if s.reads != round {
                    return;
                }
                match result {
                    Ok(saved) => s.adopt(saved, window, cx),
                    Err(e) => {
                        log::warn!("turns.feedback: {e}");
                        s.load_failed = true;
                        cx.notify();
                    }
                }
            });
        })
        .detach();
    }

    /// Try Again: reads the server's rating again.
    pub fn read_again(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.load_failed = false;
        cx.notify();
        self.read_saved(window, cx);
    }

    fn same_account(&self, cx: &App) -> bool {
        !self.stores.accounts.read(cx).is_another(&self.account)
    }

    /// What the server holds, read after any save of this answer's thumb
    /// landed (so it is never older than what the chat showed): it fills
    /// every field the user has not set here, and says whether there is a
    /// rating to remove.
    fn adopt(
        &mut self,
        saved: conduit_protocol::TurnFeedback,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.same_account(cx) {
            return;
        }
        let server_rating = saved.rating.filter(|r| *r == 1 || *r == -1);
        self.rated = server_rating.is_some();
        self.loaded = true;
        self.load_failed = false;
        if !self.edited.rating {
            self.rating = server_rating;
        }
        // A score and reason saved for the other thumb do not stand for the
        // one chosen here.
        let same_thumb = self.rating == server_rating;
        let rating = self.rating;
        if !self.edited.score && same_thumb {
            self.score = saved
                .details
                .score
                .filter(|s| rating.is_some_and(|r| score_fits(*s, r)));
        }
        if !self.edited.reason && same_thumb {
            self.reason = saved.details.reason;
        }
        if !self.edited.comment
            && let Some(text) = saved.details.comment
        {
            self.filling = true;
            self.comment
                .update(cx, |c, cx| c.set_value(text, window, cx));
            self.filling = false;
        }
        cx.notify();
    }

    /// Another thumb: a score or reason said for the other one goes. The
    /// thumb already shown, chosen again, is the user's too.
    pub fn set_rating(&mut self, rating: i64, cx: &mut Context<Self>) {
        if self.rating == Some(rating) {
            self.edited.rating = true;
            return;
        }
        let changed = self.rating.is_some();
        self.rating = Some(rating);
        self.edited.rating = true;
        // A thumb changed (not the first one chosen) takes what was said for
        // the other one with it.
        if changed {
            if self.score.is_some_and(|s| !score_fits(s, rating)) {
                self.score = None;
                self.edited.score = true;
            }
            self.reason = None;
            self.edited.reason = true;
        }
        cx.notify();
    }

    pub fn set_score(&mut self, score: i64, cx: &mut Context<Self>) {
        if self.rating.is_some_and(|r| score_fits(score, r)) {
            // A score is said with the thumb that allows it: it chooses that
            // thumb too, which the server's rating, read late, keeps.
            self.edited.rating = true;
            self.edited.score = true;
            self.score = Some(score);
            cx.notify();
        }
    }

    /// Chooses `reason`, or (chosen again) no reason.
    pub fn toggle_reason(&mut self, reason: &str, cx: &mut Context<Self>) {
        // Said with the thumb shown: the server's rating, read late, keeps
        // it.
        self.edited.rating = true;
        self.edited.reason = true;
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

    /// Save is offered: the server's rating was read, and a thumb chosen.
    pub fn can_save(&self) -> bool {
        self.loaded && self.rating.is_some()
    }

    /// Saves the thumb with what was said, and the sheet goes. Nothing
    /// without a thumb, or before the server's rating was read.
    pub fn save(&mut self, cx: &mut Context<Self>) {
        let Some(rating) = self.rating.filter(|_| self.loaded) else {
            return;
        };
        if self.same_account(cx) {
            let (id, details) = (self.message_id.clone(), self.details(cx));
            self.store
                .update(cx, |s, cx| s.rate(&id, rating, Some(details), cx));
        }
        super::sheets::close(cx);
    }

    /// Takes the rating off, and the sheet goes.
    pub fn remove(&mut self, cx: &mut Context<Self>) {
        if !(self.loaded && self.rated) {
            return;
        }
        if self.same_account(cx) {
            let id = self.message_id.clone();
            self.store.update(cx, |s, cx| s.unrate(&id, cx));
        }
        super::sheets::close(cx);
    }
}

impl Focusable for RatingSheet {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

/// One option of a radio group (the thumb, a score, a reason): dimmed when
/// the thumb does not allow it. `stop` is the group's one key-view stop:
/// the chosen option, else the first that can be chosen.
#[allow(clippy::too_many_arguments)]
fn choice(
    group: &str,
    index: usize,
    label: SharedString,
    spoken: SharedString,
    on: bool,
    stop: bool,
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
    let chip = div()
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
        .when(enabled, |d| d.hover(|s| s.bg(r.hover)))
        .child(label);
    div()
        .id(radio_option_id(group, index, stop))
        .role(Role::RadioButton)
        .aria_label(spoken)
        .aria_toggled(if on { Toggled::True } else { Toggled::False })
        .rounded_full()
        .child(chip)
        .when(!enabled, |d| d.opacity(0.4))
        .when(enabled, |d| {
            d.cursor_pointer()
                .on_click(move |_, window, cx| on_click(window, cx))
                .radio_option_outline(stop, 13., cx)
        })
        .a11y_disabled(!enabled)
        .into_any_element()
}

/// What choosing an option of a [`radio_row`] does with its value.
type Pick<T> = Rc<dyn Fn(T, &mut Window, &mut App)>;

/// A radio group of `values` (one per option, in order), its options drawn
/// by `option`: one key-view stop, whose arrows choose among the options
/// that can be chosen (stopping at the ends of that range); with nothing
/// chosen yet, the stop is the first option that can be.
#[allow(clippy::too_many_arguments)]
fn radio_row<T: Clone + PartialEq + 'static>(
    id: &'static str,
    label: String,
    values: Vec<T>,
    chosen: Option<T>,
    enabled: impl Fn(&T) -> bool,
    pick: Pick<T>,
    option: impl Fn(usize, &T, bool, bool, bool) -> gpui_kit::AnyElement,
    wrap: bool,
    cx: &App,
) -> gpui_kit::AnyElement {
    let open: Vec<usize> = (0..values.len()).filter(|i| enabled(&values[*i])).collect();
    let on = chosen
        .as_ref()
        .and_then(|c| values.iter().position(|v| v == c));
    let stop = on.or_else(|| open.first().copied());
    let options: Vec<_> = values
        .iter()
        .enumerate()
        .map(|(i, v)| option(i, v, Some(i) == on, Some(i) == stop, open.contains(&i)))
        .collect();
    let row = div()
        .id(id)
        .role(Role::RadioGroup)
        .aria_label(SharedString::from(label))
        .flex()
        .when(wrap, |d| d.flex_wrap())
        .gap(px(6.))
        .children(options);
    let Some(stop) = stop else {
        return row.into_any_element();
    };
    // The arrows step through the options that can be chosen only.
    let at = open.iter().position(|i| *i == stop).unwrap_or(0);
    let step = {
        let (open, values, pick) = (open.clone(), values.clone(), pick.clone());
        Rc::new(move |i: usize, window: &mut Window, cx: &mut App| {
            if let Some(v) = open.get(i).and_then(|o| values.get(*o)) {
                pick(v.clone(), window, cx);
            }
        }) as conduit_components::views::kit::SelectHandler
    };
    // Space on the focused option is its own click (GPUI's key-up press),
    // as for any button: one choice, never two.
    row.radio_group(at, open.len(), Some(step), cx)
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

        // The thumb, which may be none yet.
        let thumb = {
            let s = weak.clone();
            let pick: Pick<i64> = Rc::new(move |v, _, cx| {
                let _ = s.update(cx, |s, cx| s.set_rating(v, cx));
            });
            let names = [l10n.desktop_good_response(), l10n.desktop_bad_response()];
            let click = pick.clone();
            radio_row(
                "rating-thumb",
                l10n.desktop_rating_sheet_title(),
                vec![1i64, -1],
                self.rating,
                |_| true,
                pick,
                |i, v, on, stop, enabled| {
                    let (v, click) = (*v, click.clone());
                    let label = SharedString::from(names[i].clone());
                    choice(
                        "rating-thumb",
                        i,
                        label.clone(),
                        label,
                        on,
                        stop,
                        enabled,
                        false,
                        move |window, cx| click(v, window, cx),
                        cx,
                    )
                },
                false,
                cx,
            )
        };

        let rating = self.rating;
        let scores = {
            let s = weak.clone();
            let pick: Pick<i64> = Rc::new(move |v, _, cx| {
                let _ = s.update(cx, |s, cx| s.set_score(v, cx));
            });
            let click = pick.clone();
            let l = l10n.clone();
            radio_row(
                "rating-scores",
                l10n.desktop_rating_score(),
                (1..=10i64).collect(),
                self.score,
                move |v| rating.is_some_and(|r| score_fits(*v, r)),
                pick,
                |i, v, on, stop, enabled| {
                    let (v, click) = (*v, click.clone());
                    choice(
                        "rating-score",
                        i,
                        SharedString::from(v.to_string()),
                        SharedString::from(l.desktop_rating_score_of(v)),
                        on,
                        stop,
                        enabled,
                        true,
                        move |window, cx| click(v, window, cx),
                        cx,
                    )
                },
                false,
                cx,
            )
        };
        let score_row = div().flex().flex_col().gap(px(4.)).child(scores).child(
            div()
                .flex()
                .justify_between()
                .child(caption(l10n.desktop_rating_awful()))
                .child(caption(l10n.desktop_rating_amazing())),
        );

        // The thumb's reasons, and a saved reason the sheet does not list.
        let mut keys: Vec<String> = self
            .rating
            .map_or(&[][..], reasons_for)
            .iter()
            .map(|k| k.to_string())
            .collect();
        if let Some(saved) = &self.reason
            && !keys.contains(saved)
        {
            keys.push(saved.clone());
        }
        let reasons = {
            let s = weak.clone();
            let click: Pick<String> = Rc::new(move |v, _, cx| {
                let _ = s.update(cx, |s, cx| s.toggle_reason(&v, cx));
            });
            let l = l10n.clone();
            // An arrow chooses a reason; it never clears one.
            let choose: Pick<String> = {
                let s = weak.clone();
                Rc::new(move |v, _, cx| {
                    let _ = s.update(cx, |s, cx| {
                        if s.reason.as_deref() != Some(v.as_str()) {
                            s.toggle_reason(&v, cx);
                        }
                    });
                })
            };
            radio_row(
                "rating-reasons",
                l10n.desktop_rating_why(),
                keys,
                self.reason.clone(),
                |_| true,
                choose,
                |i, v, on, stop, enabled| {
                    let (v, click) = (v.clone(), click.clone());
                    let label = SharedString::from(reason_label(&v, &l));
                    choice(
                        "rating-reason",
                        i,
                        label.clone(),
                        label,
                        on,
                        stop,
                        enabled,
                        false,
                        move |window, cx| click(v.clone(), window, cx),
                        cx,
                    )
                },
                true,
                cx,
            )
        };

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
                    .child(reasons),
            )
            .child(
                div()
                    .id("rating-comment")
                    .aria_label(SharedString::from(l10n.desktop_rating_comment()))
                    .child(
                        Textarea::new(&self.comment)
                            .aria_label(SharedString::from(l10n.desktop_rating_comment())),
                    ),
            )
            .when(self.load_failed, |d| {
                let s = weak.clone();
                d.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(8.))
                        .child(forms::form_error_answered(
                            "rating-load-failed",
                            l10n.desktop_rating_load_failed(),
                            self.reads,
                            cx,
                        ))
                        .child(div().flex().child(
                            Button::new("rating-try-again", l10n.desktop_try_again()).on_click(
                                Rc::new(move |_, window, cx| {
                                    let _ = s.update(cx, |s, cx| s.read_again(window, cx));
                                }),
                            ),
                        )),
                )
            });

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
                    .disabled(!(self.loaded && self.rated))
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
                    .disabled(!self.can_save())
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
        let (s, held) = (stores.clone(), store.clone());
        let (sheet, vcx) = cx.add_window_view(move |window, cx| {
            RatingSheet::new(s, held, "a1".into(), rating, window, cx)
        });
        vcx.run_until_parked();
        (daemon, stores, store, sheet, vcx)
    }

    /// A thumb saved with nothing said.
    fn rated(rating: i64) -> TurnFeedback {
        TurnFeedback {
            rating: Some(rating),
            details: RatingDetailsDto::default(),
        }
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

    /// The service starts again while the saved rating is read: what it still says
    /// is taken, and what it can't say is asked for once the account is known.
    #[gpui_kit::test]
    fn a_restarted_service_is_asked_for_the_rating_again(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};
        for lost in [false, true] {
            let mut held = None;
            let (daemon, stores, _store, sheet, vcx) = bench(cx, Some(1), |d| {
                d.returns::<methods::TurnsFeedback>(saved(1, 8, "positive_attitude", "Kind"));
                if lost {
                    d.once::<methods::TurnsFeedback>(Err(conduit_daemon::RpcError::new(
                        conduit_protocol::ErrorCode::ConnectionFailed,
                    )));
                }
                held = Some(d.hold::<methods::TurnsFeedback>());
            });
            stores.accounts.update(vcx, |a, cx| a.reset(cx));
            held.take().unwrap().release();
            vcx.run_until_parked();
            sheet.read_with(vcx, |s, _| assert_eq!(s.loaded, !lost));
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
            });
            vcx.run_until_parked();
            sheet.read_with(vcx, |s, _| {
                assert!(s.loaded && !s.load_failed, "lost: {lost}");
                assert_eq!(s.score, Some(8), "lost: {lost}");
            });
            let asked = daemon.calls::<methods::TurnsFeedback>().len();
            assert_eq!(asked, 1 + usize::from(lost));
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
        let (s, held_store) = (stores.clone(), store.clone());
        let (sheet, vcx) = cx.add_window_view(move |window, cx| {
            RatingSheet::new(s, held_store, "a1".into(), shown, window, cx)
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

    /// What is chosen before the saved rating arrives is kept; the rest is
    /// filled from it, and the answer counts as rated (Remove Rating).
    #[gpui_kit::test]
    fn a_choice_made_before_the_saved_rating_arrives_stays(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (_, _, _store, sheet, vcx) = bench(cx, None, |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(1, 9, "other", "Old words"));
        });
        sheet.update(vcx, |s, cx| {
            s.set_rating(1, cx);
            s.set_score(7, cx);
        });
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(s.score, Some(7));
            assert_eq!(s.reason.as_deref(), Some("other"));
            assert_eq!(s.comment.read(cx).value(), "Old words");
            assert!(s.rated, "the server's rating was dropped");
        });
    }

    /// A reason saved by another client that the sheet does not list is
    /// kept, shown, and sent back unless the user picks another.
    #[gpui_kit::test]
    fn a_reason_the_sheet_does_not_list_is_kept(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            d.returns::<methods::TurnsFeedback>(saved(1, 9, "custom_reason", "Kept"));
        });
        sheet.update(vcx, |s, cx| {
            assert_eq!(s.reason.as_deref(), Some("custom_reason"));
            s.set_score(8, cx);
            s.save(cx);
        });
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsRate>()[0]["details"]["reason"],
            "custom_reason"
        );
    }

    /// Another thumb chosen before the saved rating arrives keeps it; the
    /// score and reason saved for the other thumb are not taken, the
    /// comment is.
    #[gpui_kit::test]
    fn another_thumb_chosen_first_takes_no_reason_of_the_other(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (_, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(1, 9, "other", "Old words"));
        });
        sheet.update(vcx, |s, cx| s.set_rating(-1, cx));
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(s.rating, Some(-1));
            assert_eq!(s.score, None);
            assert_eq!(s.reason, None);
            assert_eq!(s.comment.read(cx).value(), "Old words");
            assert!(s.rated);
        });
    }

    /// A read that fails says so and offers Try Again, which reads again;
    /// Save waits until a read succeeds.
    #[gpui_kit::test]
    fn a_failed_read_is_told_and_read_again(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            d.once::<methods::TurnsFeedback>(Err(conduit_daemon::protocol::error(
                "server.error",
                "down",
            )));
            d.returns::<methods::TurnsFeedback>(saved(1, 9, "other", "Old words"));
        });
        sheet.read_with(vcx, |s, _| {
            assert!(s.load_failed);
            assert!(!s.can_save());
        });
        sheet.update_in(vcx, |s, window, cx| s.read_again(window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsFeedback>().len(), 2);
        sheet.read_with(vcx, |s, _| {
            assert!(!s.load_failed);
            assert!(s.can_save());
            assert_eq!(s.score, Some(9));
        });
    }

    /// A reason chosen before the saved rating arrives stays with the thumb
    /// it was chosen under, whatever thumb the server holds: never saved
    /// with the other one.
    #[gpui_kit::test]
    fn a_reason_chosen_first_keeps_its_thumb(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (_, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(-1, 3, "too_verbose", "Old words"));
        });
        sheet.update(vcx, |s, cx| s.toggle_reason("accurate_information", cx));
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| {
            assert_eq!(s.rating, Some(1));
            assert_eq!(s.reason.as_deref(), Some("accurate_information"));
            assert_eq!(s.score, None);
        });
    }

    /// The thumb already shown, chosen again while the saved rating is on
    /// its way, is the user's choice: the server's other thumb does not
    /// replace it.
    #[gpui_kit::test]
    fn the_shown_thumb_chosen_while_loading_is_kept(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (_, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(-1, 3, "too_verbose", "Old words"));
        });
        sheet.update(vcx, |s, cx| s.set_rating(1, cx));
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| {
            assert_eq!(s.rating, Some(1));
            assert_eq!(s.score, None);
            assert_eq!(s.reason, None);
        });
    }

    /// A score chosen before the saved rating arrives stays with the thumb
    /// that allowed it, whatever thumb the server holds.
    #[gpui_kit::test]
    fn a_score_chosen_first_keeps_its_thumb(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(-1, 3, "too_verbose", "Old words"));
        });
        sheet.update(vcx, |s, cx| s.set_score(8, cx));
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.update(vcx, |s, cx| {
            assert_eq!(s.rating, Some(1));
            assert_eq!(s.score, Some(8));
            assert_eq!(s.reason, None);
            s.save(cx);
        });
        vcx.run_until_parked();
        let sent = &daemon.calls::<methods::TurnsRate>()[0];
        assert_eq!(sent["rating"], 1);
        assert_eq!(sent["details"]["score"], 8);
    }

    /// Save waits for the saved rating: before it arrives (or if it never
    /// does) a Save would replace a score, reason and comment it never
    /// read, so nothing is sent.
    #[gpui_kit::test]
    fn save_sends_nothing_before_the_saved_rating_is_read(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            *held.borrow_mut() = Some(d.hold::<methods::TurnsFeedback>());
            d.returns::<methods::TurnsFeedback>(saved(1, 9, "other", "Old words"));
        });
        sheet.update(vcx, |s, cx| s.save(cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::TurnsRate>().is_empty());
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.update(vcx, |s, cx| s.save(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsRate>(),
            [serde_json::json!({
                "chatId": "c1", "messageId": "a1", "rating": 1,
                "details": {"score": 9, "reason": "other", "comment": "Old words"},
            })]
        );
    }

    /// Another thumb drops a score it does not allow and the reason (each
    /// thumb has its own); Save sends the thumb with what was said.
    #[gpui_kit::test]
    fn save_sends_the_thumb_with_its_score_reason_and_comment(cx: &mut TestAppContext) {
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            d.returns::<methods::TurnsFeedback>(rated(1));
        });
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
        let (daemon, _, _store, sheet, vcx) = bench(cx, Some(-1), |d| {
            d.returns::<methods::TurnsFeedback>(rated(-1));
        });
        sheet.update(vcx, |s, cx| s.remove(cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsUnrate>(),
            [serde_json::json!({"chatId": "c1", "messageId": "a1"})]
        );
        assert!(daemon.calls::<methods::TurnsRate>().is_empty());
    }

    /// Another chat opened while the sheet is open (its pane lets this
    /// chat go) loses nothing: Save and Remove Rating still go out.
    #[gpui_kit::test]
    fn leaving_the_chat_loses_nothing(cx: &mut TestAppContext) {
        for remove in [false, true] {
            let (daemon, _, store, sheet, vcx) = bench(cx, Some(1), |d| {
                d.returns::<methods::TurnsFeedback>(rated(1));
            });
            drop(store);
            vcx.run_until_parked();
            sheet.update(vcx, |s, cx| {
                if remove {
                    s.remove(cx);
                } else {
                    s.set_score(8, cx);
                    s.save(cx);
                }
            });
            vcx.run_until_parked();
            let sent = if remove {
                daemon.calls::<methods::TurnsUnrate>().len()
            } else {
                daemon.calls::<methods::TurnsRate>().len()
            };
            assert_eq!(sent, 1, "remove: {remove}");
        }
    }

    /// Another account taking over: nothing is saved for the first.
    #[gpui_kit::test]
    fn another_account_saves_nothing(cx: &mut TestAppContext) {
        let (daemon, stores, _store, sheet, vcx) = bench(cx, Some(1), |d| {
            d.returns::<methods::TurnsFeedback>(rated(1));
        });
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
