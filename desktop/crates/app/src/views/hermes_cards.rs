//! What a Hermes agent asks, drawn inside the docked approvals card:
//!
//! * **A clarify form** ([`clarify_form`]): every question Hermes asked in
//!   one call (up to five), each with its choices (one, or several), an
//!   own-words field and Skip; one Send Response sends them all, as the
//!   phone's `HermesClarifyFormCard` does. A question answered on another
//!   device shows its answer, read-only.
//! * **A paid tool's cost** ([`cost_chips`]): what the call costs and what
//!   the chat has spent of its limit, with a warning when the call goes past
//!   it (the phone's `HermesApprovalCostChips`).
//! * **A sandbox's folder or site** ([`sandbox_wording`]): its access and
//!   what Always Allow saves, as the phone's approval card says them.
//!
//! The form's answers follow core's `HermesClarifyDraft`: a skipped question
//! answers nothing (null), a multi-select one its choices and own words as
//! a JSON array, any other its choice, else its own words.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::with_alpha;
use conduit_components::views::focus::{ControlExt as _, Ring, pressed_fill};
use conduit_components::views::kit::{badge, bare_input, field_frame, radio_dot};
use conduit_protocol::HermesClarifyAnswer;
use gpui_kit::component::input::InputState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ElementId, Entity, FontWeight, Role, SharedString, Toggled, Window, div, px,
    relative,
};

use crate::l10n::L10n;
use crate::stores::ui_requests::{ClarifyQuestion, FolderAccess, HermesCost, SandboxTarget};
use crate::views::forms;

/// `words` trimmed as the core trims them (Dart's `trim`): a byte-order mark
/// goes too, which Rust's keeps.
fn trimmed(words: &str) -> &str {
    words.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

/// One question's answer so far: the choices picked (their values), and
/// whether it is skipped. Its own words live in its field.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ClarifyDraft {
    pub choices: Vec<String>,
    pub skipped: bool,
}

impl ClarifyDraft {
    /// What Hermes takes for `question`, with `typed` the own-words field:
    /// none when skipped or empty; a multi-select question's choices and
    /// words as a JSON array string; else the choice, or the words.
    pub fn answer(&self, question: &ClarifyQuestion, typed: &str) -> Option<String> {
        if self.skipped {
            return None;
        }
        let typed = trimmed(typed);
        if question.multi {
            let mut values = self.choices.clone();
            if !typed.is_empty() {
                values.push(typed.to_string());
            }
            return (!values.is_empty())
                .then(|| serde_json::to_string(&values).unwrap_or_default());
        }
        if let Some(choice) = self.choices.first() {
            return Some(choice.clone());
        }
        (!typed.is_empty()).then(|| typed.to_string())
    }

    /// Answered, or skipped on purpose.
    pub fn settles(&self, question: &ClarifyQuestion, typed: &str) -> bool {
        self.skipped || self.answer(question, typed).is_some()
    }

    /// `value` picked (or unpicked). Returns whether the own words should be
    /// cleared: one choice or one's own words, never both, on a
    /// single-choice question.
    pub fn pick(&mut self, question: &ClarifyQuestion, value: &str) -> bool {
        if question.multi {
            if let Some(i) = self.choices.iter().position(|c| c == value) {
                self.choices.remove(i);
            } else {
                self.choices.push(value.to_string());
            }
            return false;
        }
        if self.choices.first().map(String::as_str) == Some(value) {
            self.choices.clear();
        } else {
            self.choices = vec![value.to_string()];
        }
        true
    }

    /// Own words typed on a single-choice question replace its choice.
    pub fn typed(&mut self, question: &ClarifyQuestion, typed: &str) {
        if !question.multi && !trimmed(typed).is_empty() {
            self.choices.clear();
        }
    }
}

/// How many of `questions` are settled, and whether all the open ones are.
pub fn progress(
    questions: &[ClarifyQuestion],
    draft: impl Fn(&ClarifyQuestion) -> (ClarifyDraft, String),
) -> (usize, usize, bool) {
    let mut settled = 0;
    let mut open = 0;
    let mut ready = true;
    for q in questions {
        if q.locked {
            settled += 1;
            continue;
        }
        open += 1;
        let (d, typed) = draft(q);
        if d.settles(q, &typed) {
            settled += 1;
        } else {
            ready = false;
        }
    }
    (settled, questions.len(), ready && open > 0)
}

/// The answers a form sends: one per question still open (a skipped or
/// empty one as none); answered-elsewhere questions are left out so their
/// answer stands.
pub fn answers(
    questions: &[ClarifyQuestion],
    draft: impl Fn(&ClarifyQuestion) -> (ClarifyDraft, String),
) -> Vec<HermesClarifyAnswer> {
    questions
        .iter()
        .filter(|q| !q.locked)
        .map(|q| {
            let (d, typed) = draft(q);
            HermesClarifyAnswer {
                question_id: q.id.clone(),
                answer: d.answer(q, &typed),
            }
        })
        .collect()
}

/// Picks (or unpicks) a choice: question index, choice value.
pub type OnPick = Rc<dyn Fn(usize, String, &mut Window, &mut App)>;
/// Skips (or unskips) a question, by index.
pub type OnSkip = Rc<dyn Fn(usize, &mut Window, &mut App)>;
/// Turns a toggle on or off.
type Toggle = Rc<dyn Fn(&mut Window, &mut App)>;

/// One question of the form as drawn.
pub struct FormQuestion<'a> {
    pub question: &'a ClarifyQuestion,
    pub draft: ClarifyDraft,
    /// Its own-words field (none once answered elsewhere).
    pub input: Option<Entity<InputState>>,
    /// The question is the card's title: not shown again over its options,
    /// which still take it as their group's name.
    pub titled: bool,
}

/// Every question of a clarify form, scrolling past ~360 pt. With no
/// `on_skip` its questions have no Skip (a LibreChat question waits for its
/// answer).
#[allow(clippy::too_many_arguments)]
pub fn clarify_form(
    id: &str,
    questions: Vec<FormQuestion<'_>>,
    enabled: bool,
    on_pick: OnPick,
    on_skip: Option<OnSkip>,
    l10n: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let count = questions.len();
    let blocks: Vec<AnyElement> = questions
        .into_iter()
        .enumerate()
        .map(|(qi, fq)| {
            let q = fq.question;
            let skipped = fq.draft.skipped;
            let titled = fq.titled;
            let has_skip = on_skip.is_some() && !q.locked;
            let label: SharedString = if q.text.is_empty() {
                l10n.hermes_response().into()
            } else {
                q.text.clone().into()
            };
            let header = div()
                .flex()
                .items_start()
                .gap(px(8.))
                .when(count > 1, |d| {
                    d.child(
                        div()
                            .flex_none()
                            .min_w(px(14.))
                            .text_size(px(m.small))
                            .text_color(r.text_faint)
                            .child(SharedString::from(format!("{}.", qi + 1))),
                    )
                })
                .when(!titled, |d| {
                    d.child(
                        div()
                            .debug_selector(|| "clarify-question-text".into())
                            .flex_1()
                            .min_w_0()
                            .text_size(px(m.control))
                            .line_height(relative(1.4))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(if skipped { r.text_subtle } else { r.text })
                            .child(if q.text.is_empty() {
                                SharedString::default()
                            } else {
                                label.clone()
                            }),
                    )
                })
                .when_some(on_skip.clone().filter(|_| !q.locked), |d, on_skip| {
                    d.child(skip_toggle(
                        format!("hermes-skip-{id}-{qi}"),
                        skipped,
                        enabled,
                        Rc::new(move |w: &mut Window, cx: &mut App| on_skip(qi, w, cx)),
                        l10n,
                        window,
                        cx,
                    ))
                });
            let body: AnyElement = if q.locked {
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(icon(IconName::Check, 13., r.text_subtle))
                    .child(
                        div()
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(
                                q.locked_answer
                                    .clone()
                                    .unwrap_or_else(|| l10n.hermes_clarify_skipped()),
                            )),
                    )
                    .into_any_element()
            } else {
                let choices = q.choices.len() + usize::from(fq.input.is_some());
                let rows: Vec<AnyElement> = q
                    .choices
                    .iter()
                    .enumerate()
                    .map(|(ci, choice)| {
                        let on = fq.draft.choices.contains(&choice.value);
                        let value = choice.value.clone();
                        let on_pick = on_pick.clone();
                        let row_id =
                            ElementId::Name(format!("hermes-choice-{id}-{qi}-{ci}").into());
                        let mark: AnyElement = if q.multi {
                            check_mark(on, &t).into_any_element()
                        } else {
                            radio_dot(on, &t).into_any_element()
                        };
                        div()
                            .id(row_id)
                            .role(if q.multi {
                                Role::CheckBox
                            } else {
                                Role::RadioButton
                            })
                            .aria_label(SharedString::from(if choice.recommended {
                                format!("{}, {}", choice.label, l10n.hermes_clarify_recommended())
                            } else {
                                choice.label.clone()
                            }))
                            .aria_toggled(if on { Toggled::True } else { Toggled::False })
                            .aria_position_in_set(ci + 1)
                            .aria_size_of_set(choices)
                            .min_h(px(m.row_height + 6.))
                            .px(px(8.))
                            .py(px(4.))
                            .flex()
                            .items_center()
                            .gap(px(10.))
                            .rounded(px(7.))
                            .when(skipped || !enabled, |d| d.opacity(0.5))
                            .when(on, |d| d.bg(r.selected))
                            .when(!on && enabled && !skipped, |d| {
                                d.hover(|s| s.bg(r.hover))
                                    .active(|s| s.bg(pressed_fill(r.hover, &t)))
                                    .cursor_pointer()
                            })
                            .child(mark)
                            .child(
                                div()
                                    .min_w_0()
                                    .text_size(px(m.control))
                                    .text_color(r.text)
                                    .child(SharedString::from(choice.label.clone())),
                            )
                            .when(choice.recommended, |d| {
                                d.child(badge(
                                    l10n.hermes_clarify_recommended(),
                                    with_alpha(r.text, if t.dark { 0.14 } else { 0.07 }),
                                    r.text_subtle,
                                    cx,
                                ))
                            })
                            .when(enabled && !skipped, |d| {
                                d.on_click(move |_, w, cx| on_pick(qi, value.clone(), w, cx))
                            })
                            .keyboard_control(Ring::Inset(7.), window, cx)
                            .into_any_element()
                    })
                    .collect();
                let field = fq.input.as_ref().map(|state| {
                    let hint: SharedString = if q.choices.is_empty() {
                        l10n.hermes_response().into()
                    } else {
                        l10n.hermes_clarify_other_answer().into()
                    };
                    field_frame(false, m.control_height + 2., cx)
                        .when(skipped || !enabled, |d| d.opacity(0.5))
                        .child(div().flex_1().child(bare_input(state, hint, m.control)))
                        .into_any_element()
                });
                div()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .when(count > 1, |d| d.pl(px(22.)))
                    .child(
                        div()
                            .id(ElementId::Name(format!("hermes-question-{id}-{qi}").into()))
                            .role(if q.multi {
                                Role::Group
                            } else {
                                Role::RadioGroup
                            })
                            .aria_label(label.clone())
                            .flex()
                            .flex_col()
                            .gap(px(2.))
                            .children(rows),
                    )
                    .when_some(field, |d, f| d.child(div().pt(px(4.)).child(f)))
                    .into_any_element()
            };
            div()
                .flex()
                .flex_col()
                .gap(px(6.))
                .when(qi > 0, |d| {
                    d.pt(px(12.)).border_t_1().border_color(r.divider)
                })
                // Nothing left to head a titled question that has no number
                // and no Skip.
                .when(!titled || count > 1 || has_skip, |d| d.child(header))
                .child(body)
                .into_any_element()
        })
        .collect();
    div()
        .id(ElementId::Name(format!("hermes-form-{id}").into()))
        .role(Role::Group)
        .max_h(px(360.))
        .overflow_y_scroll()
        .flex()
        .flex_col()
        .gap(px(12.))
        .children(blocks)
        .into_any_element()
}

/// A square check mark for a multi-select choice.
pub(crate) fn check_mark(on: bool, t: &conduit_components::ConduitTheme) -> gpui_kit::Div {
    let r = t.roles;
    div()
        .size(px(16.))
        .flex_none()
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(4.))
        .bg(if on {
            r.checked
        } else {
            conduit_components::views::kit::field_fill(t)
        })
        .when(!on, |d| d.border_1().border_color(r.control_edge))
        .when(on, |d| {
            d.child(icon(IconName::Check, 11., r.checked_foreground))
        })
}

/// Skip, a small toggle at the end of a question's line.
fn skip_toggle(
    id: String,
    on: bool,
    enabled: bool,
    toggle: Toggle,
    l10n: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let fill = if on {
        with_alpha(r.text, if t.dark { 0.16 } else { 0.08 })
    } else {
        gpui_kit::Hsla::transparent_black()
    };
    div()
        .id(ElementId::Name(id.into()))
        .role(Role::CheckBox)
        .aria_label(SharedString::from(l10n.hermes_clarify_skip()))
        .aria_toggled(if on { Toggled::True } else { Toggled::False })
        .flex_none()
        .h(px(22.))
        .px(px(8.))
        .flex()
        .items_center()
        .gap(px(4.))
        .rounded(px(6.))
        .border_1()
        .border_color(r.border)
        .bg(fill)
        .text_size(px(m.small))
        .text_color(if on { r.text } else { r.text_subtle })
        .when(on, |d| d.child(icon(IconName::Check, 11., r.text)))
        .child(SharedString::from(l10n.hermes_clarify_skip()))
        .when(!enabled, |d| d.opacity(0.5))
        .when(enabled, |d| {
            d.cursor_pointer()
                .hover(|s| s.bg(r.hover))
                .active(|s| s.bg(pressed_fill(fill, &t)))
                .on_click(move |_, w, cx| toggle(w, cx))
        })
        .keyboard_control(Ring::Outset(3.), window, cx)
        .into_any_element()
}

/// Its own words, as typed.
pub fn typed(input: Option<&Entity<InputState>>, cx: &App) -> String {
    input.map(|i| forms::raw(i, cx)).unwrap_or_default()
}

/// A Hermes approval's choice as its button says it: a folder or site
/// (`sandbox`) is allowed until the sandbox is switched off.
pub fn approval_label(choice: &str, sandbox: bool, l10n: &L10n) -> String {
    match choice {
        "once" if sandbox => l10n.hermes_approval_allow_until_sandbox_off(),
        "once" => l10n.desktop_allow_once(),
        "session" => l10n.desktop_allow_for_session(),
        "always" => l10n.desktop_always_allow(),
        "deny" => l10n.hermes_approval_deny_action(),
        other => other.to_string(),
    }
}

/// A Hermes approval's words, as the phone's card has them: the `detail`
/// (what it asks, or the fallback; for a sandbox's folder, then its access)
/// and, for a folder or site with Always Allow offered, the note on what it
/// saves.
pub fn sandbox_wording(
    summary: String,
    target: Option<SandboxTarget>,
    choices: &[String],
    l10n: &L10n,
) -> (String, Option<String>) {
    let shown = if summary.trim().is_empty() {
        l10n.hermes_approval_fallback()
    } else {
        summary
    };
    let access = match target {
        Some(SandboxTarget::Folder(Some(FolderAccess::Read))) => {
            Some(l10n.hermes_approval_access_read_only())
        }
        Some(SandboxTarget::Folder(Some(FolderAccess::ReadWrite))) => {
            Some(l10n.hermes_approval_access_read_write())
        }
        _ => None,
    };
    let detail = match access {
        Some(access) => format!("{shown}\n{access}"),
        None => shown,
    };
    let always = choices.iter().any(|c| c == "always");
    let note = match target {
        Some(SandboxTarget::Site) if always => Some(l10n.hermes_approval_always_site_note()),
        Some(SandboxTarget::Folder(_)) if always => Some(l10n.hermes_approval_always_folder_note()),
        _ => None,
    };
    (detail, note)
}

/// What the chips of a paid tool show: its price, and what the chat has spent of
/// its limit and where.
fn cost_words(cost: &HermesCost, l10n: &L10n) -> (Option<String>, Option<String>) {
    let price = cost.price.as_ref().map(|price| {
        let shown = if cost.approximate {
            format!("\u{2248} {price}")
        } else {
            price.clone()
        };
        with_more(shown, cost.note.as_deref(), " \u{b7} ")
    });
    let spend =
        spend_words(cost, l10n).map(|spend| with_more(spend, cost.server.as_deref(), " \u{b7} "));
    (price, spend)
}

/// The same, as it is spoken: nothing the chips show is left out.
fn cost_label(cost: &HermesCost, l10n: &L10n) -> String {
    let price = cost.price.as_ref().map(|price| {
        l10n.hermes_approval_cost(&with_more(price.clone(), cost.note.as_deref(), ", "))
    });
    let spend = spend_words(cost, l10n).map(|spend| with_more(spend, cost.server.as_deref(), ", "));
    price
        .into_iter()
        .chain(spend)
        .collect::<Vec<_>>()
        .join(". ")
}

fn with_more(words: String, more: Option<&str>, between: &str) -> String {
    match more {
        Some(more) => format!("{words}{between}{more}"),
        None => words,
    }
}

fn spend_words(cost: &HermesCost, l10n: &L10n) -> Option<String> {
    match (&cost.spent, &cost.limit) {
        (Some(spent), Some(limit)) => Some(l10n.hermes_approval_spent_of_limit(spent, limit)),
        (Some(spent), None) => Some(l10n.hermes_approval_spent(spent)),
        (None, Some(limit)) => Some(l10n.hermes_approval_spend_limit(limit)),
        (None, None) => None,
    }
}

/// A paid tool's price and the chat's spend so far, as chips, with a
/// warning line when the call goes past the chat's limit.
pub fn cost_chips(cost: &HermesCost, l10n: &L10n, cx: &App) -> AnyElement {
    let t = cx.conduit();
    let r = t.roles;
    let m = t.metrics;
    let chip = |glyph: IconName, text: String, color: gpui_kit::Hsla, fill: gpui_kit::Hsla| {
        div()
            .flex_none()
            .h(px(22.))
            .px(px(8.))
            .flex()
            .items_center()
            .gap(px(5.))
            .rounded_full()
            .bg(fill)
            .text_size(px(m.small))
            .font_weight(FontWeight::MEDIUM)
            .text_color(color)
            .child(icon(glyph, 12., color))
            .child(SharedString::from(text))
    };
    let neutral = with_alpha(r.text, if t.dark { 0.12 } else { 0.06 });
    let (price, spend) = cost_words(cost, l10n);
    div()
        .flex()
        .flex_col()
        .gap(px(6.))
        .child(
            div()
                .id("hermes-cost")
                .role(Role::Group)
                .aria_label(SharedString::from(cost_label(cost, l10n)))
                .flex()
                .flex_wrap()
                .gap(px(6.))
                .when_some(price, |d, price| {
                    d.child(chip(IconName::Zap, price, r.text, neutral))
                })
                .when_some(spend, |d, spend| {
                    let (color, fill) = if cost.over_limit {
                        (r.text, with_alpha(r.text, 0.08))
                    } else {
                        (r.text_subtle, neutral)
                    };
                    d.child(chip(IconName::Database, spend, color, fill))
                }),
        )
        .when(cost.over_limit, |d| {
            d.child(
                div()
                    .flex()
                    .items_start()
                    .gap(px(6.))
                    .child(icon(IconName::TriangleAlert, 13., r.text))
                    .child(
                        div()
                            .text_size(px(m.small))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(r.text)
                            .child(SharedString::from(l10n.hermes_approval_over_limit())),
                    ),
            )
        })
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::ui_requests::ClarifyChoice;

    fn question(id: &str, choices: &[&str], multi: bool) -> ClarifyQuestion {
        ClarifyQuestion {
            id: id.into(),
            text: format!("Question {id}?"),
            choices: choices
                .iter()
                .map(|c| ClarifyChoice {
                    value: c.to_string(),
                    label: c.to_string(),
                    recommended: false,
                })
                .collect(),
            multi,
            locked: false,
            locked_answer: None,
        }
    }

    /// Which words each approval gets: a command keeps Allow Once and its
    /// name (or the fallback), a folder its access line, a folder or a site
    /// Allow Until the Sandbox Is Off and, only with Always offered, its note.
    #[test]
    fn an_approval_is_worded_by_its_target() {
        use crate::stores::ui_requests::{FolderAccess, SandboxTarget};
        let l = L10n::new("en");
        let with_always = vec!["once".to_string(), "always".into(), "deny".into()];
        let without = vec!["once".to_string(), "deny".into()];
        let folder = |access| Some(SandboxTarget::Folder(access));
        let cases = [
            (
                "rm -r build",
                None,
                &with_always,
                l.desktop_allow_once(),
                "rm -r build".to_string(),
                None,
            ),
            (
                " ",
                None,
                &without,
                l.desktop_allow_once(),
                l.hermes_approval_fallback(),
                None,
            ),
            (
                "/srv/garden",
                folder(Some(FolderAccess::Read)),
                &with_always,
                l.hermes_approval_allow_until_sandbox_off(),
                format!("/srv/garden\n{}", l.hermes_approval_access_read_only()),
                Some(l.hermes_approval_always_folder_note()),
            ),
            (
                "/srv/garden",
                folder(Some(FolderAccess::ReadWrite)),
                &without,
                l.hermes_approval_allow_until_sandbox_off(),
                format!("/srv/garden\n{}", l.hermes_approval_access_read_write()),
                None,
            ),
            (
                "/srv/garden",
                folder(None),
                &with_always,
                l.hermes_approval_allow_until_sandbox_off(),
                "/srv/garden".to_string(),
                Some(l.hermes_approval_always_folder_note()),
            ),
            (
                "docs.example.test",
                Some(SandboxTarget::Site),
                &with_always,
                l.hermes_approval_allow_until_sandbox_off(),
                "docs.example.test".to_string(),
                Some(l.hermes_approval_always_site_note()),
            ),
            (
                "docs.example.test",
                Some(SandboxTarget::Site),
                &without,
                l.hermes_approval_allow_until_sandbox_off(),
                "docs.example.test".to_string(),
                None,
            ),
        ];
        for (summary, target, choices, once, detail, note) in cases {
            assert_eq!(
                approval_label("once", target.is_some(), &l),
                once,
                "{summary} {target:?}"
            );
            assert_eq!(
                approval_label("always", target.is_some(), &l),
                l.desktop_always_allow()
            );
            assert_eq!(
                sandbox_wording(summary.to_string(), target, choices, &l),
                (detail, note),
                "{summary} {target:?} {choices:?}"
            );
        }
    }

    /// The chips are spoken with all they show: the note and the server, too.
    #[test]
    fn a_price_is_spoken_whole() {
        let l = L10n::new("en");
        let cost = HermesCost {
            price: Some("5 credits".into()),
            approximate: true,
            note: Some("per image".into()),
            spent: None,
            limit: Some("50 credits".into()),
            server: Some("demo_shop".into()),
            over_limit: false,
        };
        assert_eq!(
            cost_label(&cost, &l),
            format!(
                "{}. {}, demo_shop",
                l.hermes_approval_cost("5 credits, per image"),
                l.hermes_approval_spend_limit("50 credits")
            )
        );
    }

    /// The core's shared cases (`hermes_clarify_answers.json`, the core's
    /// `HermesClarifyDraft`): what each open question sends, whether it
    /// settles, and whether the form may go.
    #[test]
    fn the_core_shared_clarify_cases() {
        use crate::shared_cases::{bool_at, cases, same, str_at, strings_at, verdict};
        use serde_json::{Map, Value, json};

        // A choice reaches the desktop without its label, which the services
        // take off once (the core's `hermesClarifyBareChoice`).
        let bare = |choice: String| {
            let whole = trimmed(&choice);
            let at = whole.len().saturating_sub("(Recommended)".len());
            match whole.get(at..) {
                Some(end) if end.eq_ignore_ascii_case("(Recommended)") => {
                    trimmed(&whole[..at]).to_string()
                }
                _ => whole.to_string(),
            }
        };
        let results = cases("hermes_clarify_answers.json")
            .iter()
            .map(|case| {
                let f = case.take(&["questions", "drafts", "expected"]);
                let questions: Vec<ClarifyQuestion> = f["questions"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|q| {
                        let q = q.as_object().unwrap();
                        ClarifyQuestion {
                            locked: bool_at(q, "locked", false),
                            ..question(
                                str_at(q, "id").unwrap(),
                                &[],
                                bool_at(q, "multiSelect", false),
                            )
                        }
                    })
                    .collect();
                let draft = |q: &ClarifyQuestion| {
                    let Some(d) = f["drafts"].get(&q.id).and_then(Value::as_object) else {
                        return (ClarifyDraft::default(), String::new());
                    };
                    let choices = strings_at(d, "choices").into_iter().map(bare).collect();
                    let skipped = bool_at(d, "skipped", false);
                    let typed = str_at(d, "text").unwrap().to_string();
                    (ClarifyDraft { choices, skipped }, typed)
                };
                let sent: Map<String, Value> = answers(&questions, draft)
                    .into_iter()
                    .map(|a| (a.question_id, json!(a.answer)))
                    .collect();
                let settles: Map<String, Value> = questions
                    .iter()
                    .filter(|q| !q.locked)
                    .map(|q| {
                        let (d, typed) = draft(q);
                        (q.id.clone(), json!(d.settles(q, &typed)))
                    })
                    .collect();
                let ready = progress(&questions, draft).2;
                let got = json!({ "answers": sent, "settles": settles, "ready": ready });
                (case.name.clone(), same(got, f["expected"].clone()))
            })
            .collect();
        verdict("hermes_clarify_answers.json", results, &[]);
    }

    #[test]
    fn a_single_choice_is_a_choice_or_own_words_never_both() {
        let q = question("q0", &["Teal", "Amber"], false);
        let mut d = ClarifyDraft::default();
        assert!(!d.settles(&q, ""));
        assert!(d.pick(&q, "Teal"), "picking clears the own words");
        assert_eq!(d.answer(&q, ""), Some("Teal".into()));
        d.typed(&q, "\u{feff}");
        assert_eq!(d.answer(&q, "\u{feff}"), Some("Teal".into()), "no words");
        d.typed(&q, "Coral");
        assert_eq!(d.answer(&q, "Coral"), Some("Coral".into()));
        // Picking the chosen one again unpicks it.
        d.pick(&q, "Amber");
        d.pick(&q, "Amber");
        assert_eq!(d.answer(&q, ""), None);
    }

    #[test]
    fn several_choices_and_own_words_go_as_one_list() {
        let q = question("q1", &["Starter", "Main", "Dessert"], true);
        let mut d = ClarifyDraft::default();
        assert!(!d.pick(&q, "Main"));
        d.pick(&q, "Dessert");
        assert_eq!(
            d.answer(&q, " Cheese "),
            Some(r#"["Main","Dessert","Cheese"]"#.into())
        );
        d.pick(&q, "Main");
        assert_eq!(d.answer(&q, ""), Some(r#"["Dessert"]"#.into()));
    }

    #[test]
    fn a_skipped_question_settles_and_answers_nothing() {
        let q = question("q2", &[], false);
        let d = ClarifyDraft {
            choices: vec![],
            skipped: true,
        };
        assert!(d.settles(&q, "words"));
        assert_eq!(d.answer(&q, "words"), None);
    }

    #[test]
    fn the_form_is_ready_once_every_open_question_settles() {
        let a = question("a", &["Yes", "No"], false);
        let mut locked = question("b", &[], false);
        locked.locked = true;
        let qs = vec![a.clone(), locked];
        let unanswered = |_: &ClarifyQuestion| (ClarifyDraft::default(), String::new());
        assert_eq!(progress(&qs, unanswered), (1, 2, false));
        let picked = |_: &ClarifyQuestion| {
            (
                ClarifyDraft {
                    choices: vec!["No".into()],
                    skipped: false,
                },
                String::new(),
            )
        };
        assert_eq!(progress(&qs, picked), (2, 2, true));
        // The answered-elsewhere question is left out of what is sent.
        assert_eq!(
            answers(&qs, picked),
            vec![HermesClarifyAnswer {
                question_id: "a".into(),
                answer: Some("No".into()),
            }]
        );
    }
}
