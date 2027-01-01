//! Open WebUI's question or approval waiting in the open chat
//! (`chatPrompts.*`), on a card docked above the composer like the
//! approvals card, as the phone's `OpenWebUiPromptOverlay` shows it:
//!
//! * **Questions** (`ask_user`, a coding agent's questions): one at a time,
//!   "1 of 2" in the corner; each a list of choices with their
//!   descriptions, and an Other field where the server takes the user's
//!   own words. Previous and Next walk the questions (Next once this one
//!   is answered), Submit sends every answer once all are, Cancel
//!   declines.
//! * **A tool approval:** "Allow Get Current Timestamp?" over the call's
//!   arguments; Deny or Approve.
//! * **A confirmation:** the server's title and message; Cancel or
//!   Confirm.
//! * **An MCP server's request for input:** the server's name, its message
//!   and its form ([`super::elicitation`]); Cancel, Decline or Submit (Open
//!   in Browser for a link). A value that does not pass is named on the
//!   card and nothing is sent.
//!
//! ⌥⌘↩ is the primary button (Submit, Approve, Confirm), ⌥⌘⌫ the other
//! one, as on the approvals card (which answers first when both show).
//! Answered, the card folds to the answer until that is taken; refused, it is
//! open again with what was chosen and says so. Where nothing says whether the
//! answer arrived, it stays folded with Send Again. The card comes and goes as
//! the approvals card does.

mod fold;

use std::collections::HashMap;
use std::rc::Rc;

use conduit_components::assets::IconName;
use conduit_components::motion::{self, specs};
use conduit_components::views::approval::{
    ALLOW_KEYS, ApprovalAction, ApprovalCard, ApprovalKind, DENY_KEYS, SelectOption,
};
use conduit_protocol::{
    ChatElicitationAction, ChatPromptAnswerItem, ChatPromptDto, ChatPromptKind,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClickEvent, Context, Entity, SharedString, Subscription, Window, div,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::date_picker::{PickerSpec, pick, wall_of};
use crate::stores::chat::{AccountMark, ChatStore, HeldEdits, PromptGiven};
use crate::views::approvals::folded::unconfirmed_words;
use crate::views::approvals::{ApprovalsView, tool_question};
use crate::views::chat::elicitation::dates::{self, DateAct, OnDate};
use crate::views::chat::elicitation::{self, ElicitDraft};
use crate::views::forms;

/// One question's answer so far.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Choice {
    pub option: Option<usize>,
    /// The user's own words are the answer.
    pub other: bool,
    pub text: String,
}

impl Choice {
    fn answered(&self) -> bool {
        (self.other && !self.text.trim().is_empty()) || (!self.other && self.option.is_some())
    }
}

/// Every question answered, each in a way it accepts.
pub fn complete(prompt: &ChatPromptDto, answers: &HashMap<String, Choice>) -> bool {
    !prompt.questions.is_empty()
        && prompt.questions.iter().all(|q| {
            answers.get(&q.id).is_some_and(|c| {
                if c.other {
                    q.allow_other && !c.text.trim().is_empty()
                } else {
                    c.option.is_some_and(|i| i < q.options.len())
                }
            })
        })
}

/// What `chatPrompts.answer` sends.
pub fn answer_items(
    prompt: &ChatPromptDto,
    answers: &HashMap<String, Choice>,
) -> Vec<ChatPromptAnswerItem> {
    prompt
        .questions
        .iter()
        .filter_map(|q| {
            let c = answers.get(&q.id)?;
            Some(if c.other {
                ChatPromptAnswerItem {
                    question_id: q.id.clone(),
                    option_index: None,
                    text: Some(c.text.trim().to_string()),
                }
            } else {
                ChatPromptAnswerItem {
                    question_id: q.id.clone(),
                    option_index: c.option.map(|i| i as i64),
                    text: None,
                }
            })
        })
        .collect()
}

/// What the user has filled in of a prompt whose chat is not the one shown.
struct Filled {
    chat_id: String,
    prompt_id: String,
    index: usize,
    answers: HashMap<String, Choice>,
    elicit: Option<ElicitDraft>,
    elicit_inputs: Vec<Subscription>,
}

pub struct PromptCard {
    /// The most height its card may take ([`ApprovalCard::room`]).
    pub room: Option<gpui_kit::Pixels>,
    store: Option<Entity<ChatStore>>,
    /// The prompt the state below belongs to.
    for_prompt: Option<String>,
    index: usize,
    answers: HashMap<String, Choice>,
    other: Entity<InputState>,
    /// The last prompt drawn, shown while its card leaves.
    last: Option<ChatPromptDto>,
    /// The prompt and question whose own words the Other field holds.
    other_for: Option<(String, usize)>,
    /// What an MCP server's form holds so far.
    elicit: Option<ElicitDraft>,
    /// Marks the form's text fields the user types in.
    _elicit_inputs: Vec<Subscription>,
    /// The prompts left waiting in other chats, one for each: `account`'s.
    aside: Vec<Filled>,
    account: AccountMark,
    _store: Option<Subscription>,
    _subscriptions: Vec<Subscription>,
}

impl PromptCard {
    pub fn new(window: &mut Window, cx: &mut Context<Self>) -> Self {
        // The phone's hint for a question's own answer, as Kit draws it: the
        // card's field is a bare Kit input, not a form `field`.
        let hint = cx.l10n().open_web_ui_prompt_answer_hint();
        let other = cx.new(|cx| InputState::new(window, cx).placeholder(hint));
        let mut subscriptions = vec![cx.subscribe_in(
            &other,
            window,
            |this: &mut Self, state, e: &InputEvent, _, cx| match e {
                InputEvent::Change | InputEvent::Focus => {
                    let text = forms::raw(state, cx);
                    if let Some(q) = this.question_id(cx) {
                        let choice = this.answers.entry(q).or_default();
                        // Typing (or focusing the field) picks the own
                        // words, as on the phone. A question's own text
                        // put back in the field changes nothing.
                        if matches!(e, InputEvent::Focus) {
                            choice.other = true;
                        } else if text != choice.text {
                            choice.other = !text.is_empty() || choice.other;
                            choice.text = text;
                        }
                        cx.notify();
                    }
                }
                InputEvent::PressEnter { .. } => {
                    this.primary(cx);
                }
                InputEvent::Blur => {}
            },
        )];
        // What somebody typed goes with their account.
        subscriptions.push(cx.observe_global::<HeldEdits>(|this: &mut Self, cx| {
            let now = AccountMark::now(cx);
            if this.account != now {
                this.account = now;
                this.aside.clear();
            }
        }));
        Self {
            room: None,
            store: None,
            for_prompt: None,
            index: 0,
            answers: HashMap::new(),
            other,
            last: None,
            other_for: None,
            elicit: None,
            _elicit_inputs: Vec::new(),
            aside: Vec::new(),
            account: AccountMark::now(cx),
            _store: None,
            _subscriptions: subscriptions,
        }
    }

    /// The open chat's store (none for a new chat).
    pub fn set_store(&mut self, store: Option<Entity<ChatStore>>, cx: &mut Context<Self>) {
        self.put_aside(cx);
        self._store = store
            .as_ref()
            .map(|s| cx.observe(s, |_, _, cx| cx.notify()));
        self.store = store;
        self.last = None;
        cx.notify();
    }

    /// Another chat is shown while this one's prompt waits: what is filled in
    /// stays for when the chat comes back, unless it is another account's by now.
    fn put_aside(&mut self, cx: &App) {
        let (Some(prompt_id), Some(last)) = (self.for_prompt.take(), self.last.as_ref()) else {
            return;
        };
        let chat_id = last.chat_id.clone();
        let filled = Filled {
            chat_id,
            prompt_id,
            index: self.index,
            answers: std::mem::take(&mut self.answers),
            elicit: self.elicit.take(),
            elicit_inputs: std::mem::take(&mut self._elicit_inputs),
        };
        let store = self.store.as_ref();
        if store.is_some_and(|s| s.read(cx).same_account(cx)) {
            self.aside.retain(|f| f.chat_id != filled.chat_id);
            self.aside.push(filled);
        }
    }

    /// [`Self::set_store`], when it is another chat's.
    pub fn follow(&mut self, store: Option<Entity<ChatStore>>, cx: &mut Context<Self>) {
        if self.store != store {
            self.set_store(store, cx);
        }
    }

    fn prompt(&self, cx: &App) -> Option<ChatPromptDto> {
        self.store.as_ref()?.read(cx).prompt.clone()
    }

    /// The waiting prompt, only while it is the one last drawn: a key
    /// answers what the user sees, never a prompt that replaced it since.
    fn drawn(&self, cx: &App) -> Option<ChatPromptDto> {
        self.prompt(cx)
            .filter(|p| self.for_prompt.as_deref() == Some(p.id.as_str()))
    }

    pub fn has_prompt(&self, cx: &App) -> bool {
        self.prompt(cx).is_some()
    }

    fn question_id(&self, cx: &App) -> Option<String> {
        self.prompt(cx)?
            .questions
            .get(self.index)
            .map(|q| q.id.clone())
    }

    /// Whether an answer is on its way, or can't be sent: the form waits for
    /// the connection ([`ChatPromptDto::reconnecting`]).
    fn busy(&self, cx: &App) -> bool {
        self.store.as_ref().is_some_and(|s| {
            let s = s.read(cx);
            s.prompt_busy || s.prompt.as_ref().is_some_and(|p| p.reconnecting)
        })
    }

    /// Starts over for a new prompt, or goes on with one put aside.
    fn sync(&mut self, prompt: &ChatPromptDto, window: &mut Window, cx: &mut Context<Self>) {
        if self.for_prompt.as_deref() == Some(prompt.id.as_str()) {
            return;
        }
        self.for_prompt = Some(prompt.id.clone());
        self.other_for = None;
        if let Some(at) = self.aside.iter().position(|f| f.chat_id == prompt.chat_id) {
            let filled = self.aside.swap_remove(at);
            if filled.prompt_id == prompt.id {
                self.index = filled.index;
                self.answers = filled.answers;
                self.elicit = filled.elicit;
                self._elicit_inputs = filled.elicit_inputs;
                return;
            }
        }
        self.index = 0;
        self.answers.clear();
        self.elicit = prompt
            .elicitation
            .as_ref()
            .filter(|_| prompt.kind == ChatPromptKind::Elicitation)
            .map(|form| ElicitDraft::new(&prompt.id, form, window, cx));
        self._elicit_inputs = self
            .elicit
            .iter()
            .flat_map(|d| d.inputs.iter())
            .map(|(name, state)| {
                let name = name.clone();
                cx.subscribe(state, move |this: &mut Self, _, e: &InputEvent, _| {
                    if matches!(e, InputEvent::Change)
                        && let Some(draft) = this.elicit.as_mut()
                    {
                        draft.touched.insert(name.clone());
                    }
                })
            })
            .collect();
    }

    /// Picks an option of the MCP form's field `field`.
    pub fn pick_field(&mut self, field: &str, index: usize, cx: &mut Context<Self>) {
        let Some(prompt) = self.drawn(cx) else {
            return;
        };
        if let (Some(form), Some(draft)) = (&prompt.elicitation, self.elicit.as_mut())
            && draft.prompt_id == prompt.id
        {
            draft.pick(form, field, index);
            cx.notify();
        }
    }

    /// A button of the MCP form's date field `name`: picks its day or time in
    /// a sheet, or clears it. What is picked after the form has gone is
    /// dropped.
    pub fn date_field(
        &mut self,
        name: &str,
        act: DateAct,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(prompt) = self.drawn(cx) else {
            return;
        };
        let field = prompt
            .elicitation
            .as_ref()
            .and_then(|form| form.fields.iter().find(|f| f.name == name));
        let draft = self.elicit.as_mut().filter(|d| d.prompt_id == prompt.id);
        let (Some(field), Some(draft)) = (field, draft) else {
            return;
        };
        let DateAct::Pick(mode) = act else {
            draft.dates.remove(name);
            cx.notify();
            return;
        };
        let format = field.format;
        let now = draft
            .dates
            .get(name)
            .and_then(|text| dates::shown(text, format, &chrono::Local));
        let Some(value) = now.or_else(|| wall_of(chrono::Local::now().timestamp())) else {
            return;
        };
        let l = cx.l10n();
        let spec = PickerSpec {
            title: field.title.clone(),
            mode,
            value,
            ok: l.done(),
            cancel: l.cancel(),
        };
        let asked = pick(window, spec, cx);
        let name = name.to_string();
        cx.spawn(async move |this, cx| {
            // Left as it is, a default goes as the server wrote it.
            let Some(picked) = asked.await.filter(|picked| Some(*picked) != now) else {
                return;
            };
            let _ = this.update(cx, |s, cx| {
                // Its chat may have been left while the sheet was up.
                let aside = s.aside.iter_mut().filter_map(|f| f.elicit.as_mut());
                let mut drafts = s.elicit.iter_mut().chain(aside);
                let draft = drafts.find(|d| d.prompt_id == prompt.id);
                if let (Some(draft), Some(text)) =
                    (draft, dates::wire(picked, format, &chrono::Local))
                {
                    draft.dates.insert(name, text);
                    cx.notify();
                }
            });
        })
        .detach();
    }

    /// Answers the MCP server's request on screen.
    fn elicit(&mut self, action: ChatElicitationAction, cx: &mut Context<Self>) -> bool {
        let Some(prompt) = self.drawn(cx) else {
            return false;
        };
        if self.busy(cx) {
            return true;
        }
        let (Some(store), Some(form)) = (self.store.clone(), prompt.elicitation.as_ref()) else {
            return false;
        };
        let values = match (&action, &form.url) {
            (ChatElicitationAction::Accept, Some(url)) => {
                cx.open_url(url);
                vec![]
            }
            (ChatElicitationAction::Accept, None) => {
                if !form.supported {
                    return true;
                }
                match self.elicit.as_ref().filter(|d| d.prompt_id == prompt.id) {
                    Some(draft) => draft.values(form, cx),
                    None => return true,
                }
            }
            _ => vec![],
        };
        store.update(cx, |s, cx| s.elicit_prompt(action, values, cx));
        true
    }

    /// Decline: the MCP server's request is refused.
    pub fn decline(&mut self, cx: &mut Context<Self>) -> bool {
        self.elicit(ChatElicitationAction::Decline, cx)
    }

    /// The Other field shows the question on screen's own words.
    fn load_other(&mut self, prompt: &ChatPromptDto, window: &mut Window, cx: &mut Context<Self>) {
        let text = prompt
            .questions
            .get(self.index)
            .and_then(|q| self.answers.get(&q.id))
            .map(|c| c.text.clone())
            .unwrap_or_default();
        self.other.update(cx, |i, cx| i.set_value(text, window, cx));
    }

    pub fn pick(&mut self, index: usize, cx: &mut Context<Self>) {
        let Some(prompt) = self.prompt(cx) else {
            return;
        };
        let Some(q) = prompt.questions.get(self.index) else {
            return;
        };
        let choice = self.answers.entry(q.id.clone()).or_default();
        if index < q.options.len() {
            choice.option = Some(index);
            choice.other = false;
        } else if q.allow_other {
            choice.other = true;
        }
        cx.notify();
    }

    pub fn step(&mut self, by: isize, window: &mut Window, cx: &mut Context<Self>) {
        let Some(prompt) = self.prompt(cx) else {
            return;
        };
        let next = self.index as isize + by;
        if next < 0 || next as usize >= prompt.questions.len() {
            return;
        }
        self.index = next as usize;
        let _ = (prompt, window);
        cx.notify();
    }

    /// ⌥⌘↩ (and Return in the Other field): Submit, Next, Approve or
    /// Confirm. Whether the card acted.
    pub fn primary(&mut self, cx: &mut Context<Self>) -> bool {
        let Some(prompt) = self.drawn(cx) else {
            return false;
        };
        if self.busy(cx) {
            return true;
        }
        let Some(store) = self.store.clone() else {
            return false;
        };
        if store.read(cx).prompt_unsure {
            store.update(cx, |s, cx| s.give_prompt_again(cx));
            return true;
        }
        match prompt.kind {
            ChatPromptKind::AskUser => {
                if complete(&prompt, &self.answers) {
                    let items = answer_items(&prompt, &self.answers);
                    store.update(cx, |s, cx| s.answer_prompt(items, cx));
                } else if let Some(q) = prompt.questions.get(self.index)
                    && self.answers.get(&q.id).is_some_and(Choice::answered)
                    && self.index + 1 < prompt.questions.len()
                {
                    // Answered this one: on to the next (the field takes
                    // its words as it draws).
                    self.index += 1;
                    cx.notify();
                }
            }
            ChatPromptKind::ToolApproval | ChatPromptKind::Confirmation => {
                store.update(cx, |s, cx| s.decide_prompt(true, cx));
            }
            ChatPromptKind::Elicitation => {
                return self.elicit(ChatElicitationAction::Accept, cx);
            }
            ChatPromptKind::Unknown => return false,
        }
        true
    }

    /// ⌥⌘⌫: Cancel or Deny. Whether the card acted.
    pub fn secondary(&mut self, cx: &mut Context<Self>) -> bool {
        let Some(prompt) = self.drawn(cx) else {
            return false;
        };
        if prompt.kind == ChatPromptKind::Elicitation {
            return self.elicit(ChatElicitationAction::Cancel, cx);
        }
        if self.busy(cx) {
            return true;
        }
        // Nothing goes after an answer that may have arrived ([`ChatStore`]).
        if let Some(store) = self.store.clone() {
            store.update(cx, |s, cx| s.decide_prompt(false, cx));
        }
        true
    }

    fn card(
        &mut self,
        prompt: &ChatPromptDto,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> ApprovalCard {
        let id = prompt.id.clone();
        let this = cx.entity().downgrade();
        let busy = self.busy(cx);
        let act = |f: fn(&mut PromptCard, &mut Window, &mut Context<PromptCard>)| {
            let this = this.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = this.update(cx, |s, cx| f(s, window, cx));
            })
        };
        let primary = |label: String| {
            ApprovalAction::new(SharedString::from(format!("prompt-primary-{id}")), label)
                .primary()
                .shortcut(ALLOW_KEYS)
                .disabled(busy)
                .on_click(act(|s, _, cx| {
                    s.primary(cx);
                }))
        };
        let secondary = |label: String| {
            ApprovalAction::new(SharedString::from(format!("prompt-secondary-{id}")), label)
                .shortcut(DENY_KEYS)
                .disabled(busy)
                .on_click(act(|s, _, cx| {
                    s.secondary(cx);
                }))
        };
        let source = l10n.desktop_prompt_question();
        if prompt.kind == ChatPromptKind::Elicitation
            && let Some(form) = &prompt.elicitation
        {
            let mut actions = vec![
                secondary(l10n.cancel()),
                ApprovalAction::new(
                    SharedString::from(format!("prompt-decline-{id}")),
                    l10n.desktop_elicitation_decline(),
                )
                .disabled(busy)
                .on_click(act(|s, _, cx| {
                    s.decline(cx);
                })),
            ];
            if form.url.is_some() {
                actions.push(primary(l10n.desktop_preview_open_in_browser()));
            } else if form.supported {
                actions.push(primary(l10n.open_web_ui_prompt_submit()));
            }
            let on_pick: elicitation::OnPick = {
                let this = this.clone();
                Rc::new(
                    move |field: String, index: usize, _: &mut Window, cx: &mut App| {
                        let _ = this.update(cx, |s, cx| s.pick_field(&field, index, cx));
                    },
                )
            };
            let on_date: OnDate = {
                let this = this.clone();
                Rc::new(
                    move |field: String, act, window: &mut Window, cx: &mut App| {
                        let _ = this.update(cx, |s, cx| s.date_field(&field, act, window, cx));
                    },
                )
            };
            let body = match self.elicit.as_ref().filter(|d| d.prompt_id == prompt.id) {
                Some(draft) => elicitation::body(
                    &id,
                    &prompt.message,
                    form,
                    draft,
                    !busy,
                    on_pick,
                    on_date,
                    l10n,
                    window,
                    cx,
                ),
                None => div().into_any_element(),
            };
            return ApprovalCard::new(
                id.clone(),
                if prompt.title.trim().is_empty() {
                    source.clone()
                } else {
                    prompt.title.clone()
                },
                "",
                source,
                ApprovalKind::Message,
            )
            .tile(IconName::MessageSquare)
            .body(body)
            .actions(actions);
        }
        match prompt.kind {
            ChatPromptKind::AskUser => {
                let count = prompt.questions.len();
                let index = self.index.min(count.saturating_sub(1));
                let Some(q) = prompt.questions.get(index) else {
                    return ApprovalCard::new(
                        id.clone(),
                        source.clone(),
                        "",
                        source,
                        ApprovalKind::Message,
                    )
                    .actions(vec![secondary(l10n.cancel())]);
                };
                let choice = self.answers.get(&q.id).cloned().unwrap_or_default();
                let answered = choice.answered();
                let done = complete(prompt, &self.answers);
                let pick = {
                    let this = this.clone();
                    Rc::new(move |i: usize, _: &mut Window, cx: &mut App| {
                        let _ = this.update(cx, |s, cx| s.pick(i, cx));
                    })
                };
                let mut actions = vec![secondary(l10n.cancel())];
                if index > 0 {
                    actions.push(
                        ApprovalAction::new(
                            SharedString::from(format!("prompt-previous-{id}")),
                            l10n.desktop_prompt_previous(),
                        )
                        .disabled(busy)
                        .on_click(act(|s, window, cx| s.step(-1, window, cx))),
                    );
                }
                if index + 1 < count {
                    actions.push(
                        ApprovalAction::new(
                            SharedString::from(format!("prompt-next-{id}")),
                            l10n.next_label(),
                        )
                        .disabled(busy || !answered)
                        .on_click(act(|s, window, cx| s.step(1, window, cx))),
                    );
                }
                actions.push(primary(l10n.open_web_ui_prompt_submit()).disabled(busy || !done));
                let mut card = ApprovalCard::new(
                    id.clone(),
                    q.header.clone(),
                    q.question.clone(),
                    source,
                    ApprovalKind::Question {
                        question: SharedString::default(),
                        options: q
                            .options
                            .iter()
                            .map(|o| SelectOption {
                                label: o.label.clone().into(),
                                detail: (!o.description.is_empty())
                                    .then(|| o.description.clone().into()),
                            })
                            .collect(),
                        selected: (!choice.other).then_some(choice.option).flatten(),
                        other: q.allow_other.then(|| {
                            (
                                self.other.clone(),
                                SharedString::from(l10n.open_web_ui_prompt_other()),
                            )
                        }),
                        other_selected: choice.other,
                    },
                )
                .on_option(pick)
                .actions(actions);
                if count > 1 {
                    card = card.step(index, count);
                }
                card
            }
            ChatPromptKind::ToolApproval => ApprovalCard::new(
                id.clone(),
                tool_question(&prompt.title, l10n),
                "",
                source,
                ApprovalKind::Code {
                    caption: l10n.desktop_tool_input().into(),
                    code: if prompt.message.trim().is_empty() || prompt.message.trim() == "{}" {
                        SharedString::default()
                    } else {
                        prompt.message.clone().into()
                    },
                },
            )
            .actions(vec![
                secondary(l10n.hermes_approval_deny_action()),
                primary(l10n.hermes_approval_approve_action()),
            ]),
            ChatPromptKind::Confirmation
            | ChatPromptKind::Elicitation
            | ChatPromptKind::Unknown => {
                let mut actions = vec![secondary(l10n.cancel())];
                if confirms(prompt.kind) {
                    actions.push(primary(l10n.confirm()));
                }
                ApprovalCard::new(
                    id.clone(),
                    if prompt.title.trim().is_empty() {
                        l10n.confirm()
                    } else {
                        prompt.title.clone()
                    },
                    prompt.message.clone(),
                    source,
                    ApprovalKind::Message,
                )
                .tile(IconName::MessageSquare)
                .actions(actions)
            }
        }
    }
}

/// Whether a prompt of `kind` offers Confirm (Approve): only the kinds this
/// app answers. One it doesn't know (a newer server's) can only be
/// cancelled, which answers it, rather than offer a button that does
/// nothing.
fn confirms(kind: ChatPromptKind) -> bool {
    matches!(
        kind,
        ChatPromptKind::Confirmation | ChatPromptKind::ToolApproval
    )
}

impl Render for PromptCard {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let prompt = self.prompt(cx);
        let shown = motion::appear(
            "prompt-card",
            prompt.is_some(),
            specs::CARD_IN,
            specs::CARD_OUT,
            window,
            cx,
        );
        let reduce = cx.reduce_motion();
        let l10n = cx.l10n().clone();
        let Some(prompt) = prompt else {
            self.for_prompt = None;
            if shown.visible
                && let Some(last) = self.last.clone()
            {
                // Leaving: the last card, as it was, its buttons shielded.
                let card = self.card(&last, &l10n, window, cx).room(self.room);
                let card = div()
                    .relative()
                    .w_full()
                    .child(card)
                    .child(div().id("prompt-leaving").absolute().inset_0().occlude())
                    .into_any_element();
                return ApprovalsView::docked(card, shown, ApprovalsView::DOCK_GAP, reduce);
            }
            self.last = None;
            return div().into_any_element();
        };
        self.sync(&prompt, window, cx);
        let at = (prompt.id.clone(), self.index);
        if self.other_for.as_ref() != Some(&at) {
            self.other_for = Some(at);
            self.load_other(&prompt, window, cx);
        }
        self.last = Some(prompt.clone());
        let (busy, unsure, failed, invalid) = self
            .store
            .as_ref()
            .map(|s| {
                let s = s.read(cx);
                let invalid = s.prompt_invalid.clone();
                (s.prompt_busy, s.prompt_unsure, s.prompt_failed, invalid)
            })
            .unwrap_or_default();
        let folded =
            (self.fold(cx)).map(|(given, unsure)| self.folded(&prompt, &given, unsure, &l10n, cx));
        let mut card = match folded {
            Some(card) => card,
            None => self.card(&prompt, &l10n, window, cx),
        }
        .room(self.room);
        let unsure = unsure && !busy;
        if unsure {
            let mut words = unconfirmed_words(true, &l10n);
            if failed {
                words = format!("{words}\n{}", l10n.libre_chat_answer_failed());
            }
            card = card.alert(words);
        } else if busy {
            card = card.note(l10n.prompt_answer_sending());
        } else if prompt.reconnecting {
            card = card.note(l10n.computer_reconnecting());
        } else if failed {
            card = card.note(l10n.desktop_approval_failed());
        } else if let (Some(field), Some(form)) = (invalid, &prompt.elicitation) {
            card = card.alert(
                l10n.desktop_elicitation_invalid_value(&elicitation::field_title(form, &field)),
            );
        }
        let card: AnyElement = div()
            .id("chat-prompt")
            .tab_group()
            .tab_index(conduit_components::views::shell::CARD_TAB_GROUP)
            .tab_stop(false)
            .w_full()
            .child(card)
            .into_any_element();
        ApprovalsView::docked(card, shown, ApprovalsView::DOCK_GAP, reduce)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use conduit_protocol::{ChatElicitationFormat, ChatPromptOptionDto, ChatPromptQuestionDto};

    fn question(id: &str, allow_other: bool) -> ChatPromptQuestionDto {
        ChatPromptQuestionDto {
            id: id.into(),
            header: "Departure".into(),
            question: "When?".into(),
            options: vec![
                ChatPromptOptionDto {
                    label: "Morning".into(),
                    description: "Calm".into(),
                },
                ChatPromptOptionDto {
                    label: "Evening".into(),
                    description: String::new(),
                },
            ],
            allow_other,
        }
    }

    fn prompt() -> ChatPromptDto {
        ChatPromptDto {
            id: "live:1".into(),
            chat_id: "c".into(),
            kind: ChatPromptKind::AskUser,
            title: String::new(),
            message: String::new(),
            questions: vec![question("when", true), question("crew", false)],
            expires_at_ms: None,
            elicitation: None,
            reconnecting: false,
        }
    }

    #[test]
    fn a_prompt_this_app_does_not_know_offers_only_cancel() {
        assert!(super::confirms(ChatPromptKind::Confirmation));
        assert!(super::confirms(ChatPromptKind::ToolApproval));
        assert!(!super::confirms(ChatPromptKind::Unknown));
    }

    #[test]
    fn every_question_needs_an_answer_it_accepts() {
        let p = prompt();
        let mut answers = HashMap::new();
        assert!(!complete(&p, &answers));
        answers.insert(
            "when".to_string(),
            Choice {
                option: None,
                other: true,
                text: " At noon ".into(),
            },
        );
        assert!(!complete(&p, &answers));
        // The crew question takes no own words.
        answers.insert(
            "crew".to_string(),
            Choice {
                option: None,
                other: true,
                text: "Six".into(),
            },
        );
        assert!(!complete(&p, &answers));
        answers.insert(
            "crew".to_string(),
            Choice {
                option: Some(1),
                other: false,
                text: String::new(),
            },
        );
        assert!(complete(&p, &answers));
        assert_eq!(
            answer_items(&p, &answers),
            vec![
                ChatPromptAnswerItem {
                    question_id: "when".into(),
                    option_index: None,
                    text: Some("At noon".into()),
                },
                ChatPromptAnswerItem {
                    question_id: "crew".into(),
                    option_index: Some(1),
                    text: None,
                },
            ]
        );
    }

    #[test]
    fn blank_own_words_do_not_answer() {
        let blank = Choice {
            option: Some(0),
            other: true,
            text: "  ".into(),
        };
        assert!(!blank.answered());
        let picked = Choice {
            option: Some(0),
            other: false,
            text: String::new(),
        };
        assert!(picked.answered());
    }

    #[gpui_kit::test]
    fn a_key_never_answers_a_prompt_that_replaced_the_one_on_screen(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use std::rc::Rc;

        use gpui_kit::AppContext as _;

        use crate::stores::chat::{ChatStore, Subscribe};
        use crate::stores::rpc::fake::FakeDaemon;

        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        let confirmation = |id: &str| serde_json::json!({"id": id, "chatId": "c1", "kind": "confirmation", "title": "Proceed?"});
        daemon.on::<conduit_protocol::methods::ChatPromptsGet>(move |_| {
            Ok(serde_json::json!({"chatId": "c1", "prompt": confirmation("p1")}))
        });
        daemon.on::<conduit_protocol::methods::ChatPromptsDecide>(|_| {
            Ok(serde_json::json!({"accepted": true}))
        });
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let s = store.clone();
        let (card, vcx) = cx.add_window_view(move |window, cx| {
            let mut card = PromptCard::new(window, cx);
            card.set_store(Some(s), cx);
            card
        });
        vcx.run_until_parked();
        // p1 is on screen; p2 replaces it, and a key comes before the card
        // is drawn again.
        vcx.update(|_, cx| {
            store.update(cx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::ChatPromptsChanged(
                        serde_json::from_value(serde_json::json!({
                            "chatId": "c1",
                            "prompt": {"id": "p2", "chatId": "c1", "kind": "confirmation"},
                        }))
                        .unwrap(),
                    ),
                    cx,
                )
            });
            card.update(cx, |c, cx| {
                assert!(!c.primary(cx), "approved a prompt never shown");
                assert!(!c.secondary(cx), "cancelled a prompt never shown");
            });
        });
        assert!(
            daemon
                .calls::<conduit_protocol::methods::ChatPromptsDecide>()
                .is_empty()
        );
        // Once drawn, its keys answer it.
        vcx.run_until_parked();
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<conduit_protocol::methods::ChatPromptsDecide>()[0]["promptId"],
            "p2"
        );
    }

    /// Approved, the card folds to that. Refused, it is open again; with nothing
    /// known of it, it stays folded, takes no other answer and sends the same again.
    #[gpui_kit::test]
    fn an_answer_folds_the_card_and_goes_again_where_nothing_is_known(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use conduit_protocol::{methods, rpc_error_args};

        use crate::stores::chat::Subscribe;
        use crate::stores::rpc::fake::FakeDaemon;

        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatPromptsGet>(|_| {
            Ok(serde_json::json!({"chatId": "c1", "prompt": {
                "id": "p1", "chatId": "c1", "kind": "confirmation", "title": "Proceed?",
            }}))
        });
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let s = store.clone();
        let (card, vcx) = cx.add_window_view(move |window, cx| {
            let mut card = PromptCard::new(window, cx);
            card.set_store(Some(s), cx);
            card
        });
        vcx.run_until_parked();
        let fold = |vcx: &mut gpui_kit::VisualTestContext| card.read_with(vcx, |c, cx| c.fold(cx));
        assert_eq!(fold(vcx), None);

        let refused = conduit_daemon::protocol::error("rpc.serverError", "refused");
        daemon.once::<methods::ChatPromptsDecide>(Err(refused.clone()));
        let held = daemon.hold::<methods::ChatPromptsDecide>();
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        let given = PromptGiven::Decision(true);
        assert_eq!(fold(vcx), Some((given.clone(), false)));
        held.release();
        vcx.run_until_parked();
        assert_eq!(fold(vcx), None, "a refused answer left the card folded");

        let refused_again = refused.clone();
        let mut lost = refused;
        (lost.args).insert(rpc_error_args::UNCONFIRMED.into(), "true".into());
        daemon.once::<methods::ChatPromptsDecide>(Err(lost));
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        assert_eq!(fold(vcx), Some((given.clone(), true)));
        // That sending it again fails says nothing of the first.
        daemon.once::<methods::ChatPromptsDecide>(Err(refused_again));
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        assert_eq!(fold(vcx), Some((given, true)));
        assert!(store.read_with(vcx, |s, _| s.prompt_failed));
        daemon.returns::<methods::ChatPromptsDecide>(conduit_protocol::AcceptedResult {
            accepted: true,
        });
        card.update(vcx, |c, cx| assert!(c.secondary(cx)));
        vcx.run_until_parked();
        let calls = || daemon.calls::<methods::ChatPromptsDecide>();
        assert_eq!(calls().len(), 3, "another answer went after the first");
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        assert_eq!(calls().len(), 4);
        assert_eq!(calls()[3], calls()[1]);
    }

    /// An MCP server's form: Submit sends what it holds (its defaults
    /// included); a value the daemon refuses is named on the card and the
    /// request stays; Decline and Cancel send no values.
    #[gpui_kit::test]
    fn an_mcp_form_sends_its_values_and_names_a_refused_one(cx: &mut gpui_kit::TestAppContext) {
        use std::rc::Rc;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        use gpui_kit::AppContext as _;

        use crate::stores::chat::{ChatStore, Subscribe};
        use crate::stores::rpc::fake::FakeDaemon;

        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        daemon.on::<conduit_protocol::methods::ChatPromptsGet>(|_| {
            Ok(serde_json::json!({"chatId": "c1", "prompt": {
                "id": "p1", "chatId": "c1", "kind": "elicitation",
                "title": "Harbour Desk", "message": "Which berth?",
                "elicitation": {"fields": [
                    {"name": "berth", "title": "Berth", "kind": "choice",
                     "options": ["North", "South"], "defaultChoices": [1]},
                    {"name": "crew", "title": "Crew", "kind": "number", "defaultText": "40"},
                ]},
            }}))
        });
        let refuse = Arc::new(AtomicBool::new(true));
        let r = refuse.clone();
        daemon.on::<conduit_protocol::methods::ChatPromptsElicit>(move |_| {
            Ok(if r.load(Ordering::SeqCst) {
                serde_json::json!({"accepted": false, "invalidField": "crew"})
            } else {
                serde_json::json!({"accepted": true})
            })
        });
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let s = store.clone();
        let (card, vcx) = cx.add_window_view(move |window, cx| {
            let mut card = PromptCard::new(window, cx);
            card.set_store(Some(s), cx);
            card
        });
        vcx.run_until_parked();
        // While it waits for the connection, nothing is sent.
        let waits = |waits: bool| {
            move |s: &mut ChatStore, _: &mut gpui_kit::Context<ChatStore>| {
                s.prompt.as_mut().unwrap().reconnecting = waits
            }
        };
        store.update(vcx, waits(true));
        card.update(vcx, |c, cx| {
            assert!(c.primary(cx));
            assert!(c.decline(cx));
        });
        vcx.run_until_parked();
        assert!(
            daemon
                .calls::<conduit_protocol::methods::ChatPromptsElicit>()
                .is_empty()
        );
        store.update(vcx, waits(false));
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        store.read_with(vcx, |s, _| {
            assert_eq!(s.prompt_invalid.as_deref(), Some("crew"));
            assert!(!s.prompt_busy);
        });
        refuse.store(false, Ordering::SeqCst);
        card.update(vcx, |c, cx| {
            c.pick_field("berth", 0, cx);
            assert!(c.decline(cx));
        });
        vcx.run_until_parked();
        let calls = daemon.calls::<conduit_protocol::methods::ChatPromptsElicit>();
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[0]["action"], "accept");
        assert_eq!(
            calls[0]["values"],
            serde_json::json!([
                {"name": "berth", "choices": [1]},
                {"name": "crew", "text": "40"},
            ])
        );
        assert_eq!(calls[1]["action"], "decline");
        assert_eq!(calls[1]["values"], serde_json::json!([]));
    }

    /// A form's dates come from the picker: a field with none is left out, a
    /// day picked goes, one cleared does not, and a default opened and left
    /// as it was goes as the server wrote it. They stay while another chat is
    /// shown, the one picked as it was opened too.
    #[gpui_kit::test]
    fn an_mcp_forms_dates_are_picked_and_cleared(cx: &mut gpui_kit::TestAppContext) {
        use std::rc::Rc;

        use gpui_kit::AppContext as _;

        use crate::shell::date_picker::{AutoPick, PickerMode, WallClock};
        use crate::stores::chat::{ChatStore, Subscribe};
        use crate::stores::rpc::fake::FakeDaemon;

        const DAY: DateAct = DateAct::Pick(PickerMode::Date);
        const TIME: DateAct = DateAct::Pick(PickerMode::Time);
        const SAIL: &str = "2026-12-24T18:30:45Z";
        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        daemon.on::<conduit_protocol::methods::ChatPromptsGet>(|params| {
            if params["chatId"] != "c1" {
                return Ok(serde_json::json!({"chatId": params["chatId"]}));
            }
            Ok(serde_json::json!({"chatId": "c1", "prompt": {
                "id": "p1", "chatId": "c1", "kind": "elicitation",
                "title": "Harbour Desk", "message": "When?",
                "elicitation": {"fields": [
                    {"name": "arrival", "title": "Arrival", "kind": "text", "format": "date"},
                    {"name": "sail", "title": "Sail", "kind": "text", "format": "dateTime",
                     "defaultText": SAIL},
                ]},
            }}))
        });
        // Refused each time, so the form stays.
        daemon.on::<conduit_protocol::methods::ChatPromptsElicit>(|_| {
            Ok(serde_json::json!({"accepted": false}))
        });
        let chat = |id: &str, cx: &mut gpui_kit::TestAppContext| {
            let subscribe: Subscribe = Rc::new(|_, _| {});
            cx.new(|cx| ChatStore::new(daemon.rpc(), subscribe, id.into(), cx))
        };
        let (store, again, other) = (chat("c1", cx), chat("c1", cx), chat("c2", cx));
        cx.run_until_parked();
        let (card, vcx) = cx.add_window_view(move |window, cx| {
            let mut card = PromptCard::new(window, cx);
            card.set_store(Some(store), cx);
            card
        });
        vcx.run_until_parked();
        let mut sent = |field: &str, act: DateAct, answer: Option<WallClock>| {
            card.update_in(vcx, |c, window, cx| {
                cx.set_global(AutoPick(Some(answer)));
                c.date_field(field, act, window, cx);
            });
            vcx.run_until_parked();
            card.update(vcx, |c, cx| assert!(c.primary(cx)));
            vcx.run_until_parked();
            let calls = daemon.calls::<conduit_protocol::methods::ChatPromptsElicit>();
            calls.last().unwrap()["values"].clone()
        };
        let picked = WallClock {
            year: 2027,
            month: 3,
            day: 4,
            hour: 9,
            minute: 15,
        };
        let default = serde_json::json!({"name": "sail", "text": SAIL});
        let arrival = serde_json::json!({"name": "arrival", "text": "2027-03-04"});
        let shown = dates::shown(SAIL, ChatElicitationFormat::DateTime, &chrono::Local).unwrap();
        // The picker cancelled.
        assert_eq!(sent("arrival", DAY, None), serde_json::json!([default]));
        assert_eq!(
            sent("arrival", DAY, Some(picked)),
            serde_json::json!([arrival, default])
        );
        // Done on the default as it was, then another time of its day.
        assert_eq!(
            sent("sail", DAY, Some(shown)),
            serde_json::json!([arrival, default])
        );
        let moved = WallClock {
            hour: 9,
            minute: 15,
            ..shown
        };
        let moved = dates::wire(moved, ChatElicitationFormat::DateTime, &chrono::Local);
        assert_eq!(
            sent("sail", TIME, Some(picked)),
            serde_json::json!([arrival, {"name": "sail", "text": moved}])
        );
        assert_eq!(
            sent("sail", DateAct::Clear, None),
            serde_json::json!([arrival])
        );
        let later = WallClock { day: 5, ..picked };
        card.update_in(vcx, |c, window, cx| {
            cx.set_global(AutoPick(Some(Some(later))));
            c.date_field("arrival", DAY, window, cx);
            c.follow(Some(other), cx);
        });
        vcx.run_until_parked();
        card.update(vcx, |c, cx| c.follow(Some(again), cx));
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        card.update(vcx, |c, cx| assert!(c.primary(cx)));
        vcx.run_until_parked();
        let calls = daemon.calls::<conduit_protocol::methods::ChatPromptsElicit>();
        assert_eq!(
            calls.last().unwrap()["values"],
            serde_json::json!([{"name": "arrival", "text": "2027-03-05"}])
        );
    }

    /// Two questions of one prompt worded alike: Next and Back are each
    /// heard, with the question's place; a redraw says nothing more.
    #[gpui_kit::test]
    fn each_question_reached_is_heard_with_its_place(cx: &mut gpui_kit::TestAppContext) {
        use std::rc::Rc;

        use conduit_components::announce::AnnouncementLog;
        use gpui_kit::AppContext as _;

        use crate::stores::chat::{ChatStore, Subscribe};
        use crate::stores::rpc::fake::FakeDaemon;

        cx.update(crate::views::test_globals);
        cx.update(AnnouncementLog::install);
        let daemon = FakeDaemon::new();
        let mut asked = prompt();
        asked.chat_id = "c1".into();
        let asked = serde_json::to_value(&asked).unwrap();
        daemon.on::<conduit_protocol::methods::ChatPromptsGet>(move |_| {
            Ok(serde_json::json!({"chatId": "c1", "prompt": asked}))
        });
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        cx.run_until_parked();
        let s = store.clone();
        let (card, vcx) = cx.add_window_view(move |window, cx| {
            let mut card = PromptCard::new(window, cx);
            card.set_store(Some(s), cx);
            card
        });
        let draw = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        };
        draw(vcx);
        for by in [1, -1] {
            card.update_in(vcx, |c, window, cx| c.step(by, window, cx));
            draw(vcx);
            draw(vcx);
        }
        let said: Vec<String> = vcx.update(|_, cx| {
            AnnouncementLog::texts(cx)
                .iter()
                .map(ToString::to_string)
                .collect()
        });
        assert_eq!(
            said,
            [
                "Departure: When?, 1 of 2",
                "Departure: When?, 2 of 2",
                "Departure: When?, 1 of 2",
            ]
        );
    }

    /// Another chat, with a prompt or none, and back: a question's own words
    /// and a form's are still there. A new prompt starts empty.
    #[gpui_kit::test]
    fn what_was_filled_in_is_there_again_after_another_chat(cx: &mut gpui_kit::TestAppContext) {
        use std::rc::Rc;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        use gpui_kit::AppContext as _;

        use crate::stores::chat::{ChatStore, Subscribe};
        use crate::stores::rpc::fake::FakeDaemon;

        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        let asked_anew = Arc::new(AtomicBool::new(false));
        let anew = asked_anew.clone();
        daemon.on::<conduit_protocol::methods::ChatPromptsGet>(move |params| {
            let chat = params["chatId"].as_str().unwrap().to_string();
            let mut question = serde_json::to_value(prompt()).unwrap();
            question["chatId"] = chat.clone().into();
            Ok(match chat.as_str() {
                "ask" if anew.load(Ordering::SeqCst) => {
                    question["id"] = "live:2".into();
                    serde_json::json!({"chatId": chat, "prompt": question})
                }
                "ask" => serde_json::json!({"chatId": chat, "prompt": question}),
                "form" => serde_json::json!({"chatId": chat, "prompt": {
                    "id": "f1", "chatId": chat, "kind": "elicitation",
                    "title": "Harbour Desk", "message": "Which berth?",
                    "elicitation": {"fields": [
                        {"name": "crew", "title": "Crew", "kind": "text"},
                    ]},
                }}),
                _ => serde_json::json!({"chatId": chat}),
            })
        });
        let (card, vcx) = cx.add_window_view(PromptCard::new);
        let show = |chat: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let subscribe: Subscribe = Rc::new(|_, _| {});
            let store = vcx.new(|cx| ChatStore::new(daemon.rpc(), subscribe, chat.into(), cx));
            card.update(vcx, |c, cx| c.follow(Some(store), cx));
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.run_until_parked();
        };
        let own_words = |vcx: &mut gpui_kit::VisualTestContext| {
            card.read_with(vcx, |c, cx| forms::raw(&c.other, cx))
        };
        let crew = |vcx: &mut gpui_kit::VisualTestContext| {
            card.read_with(vcx, |c, _| {
                c.elicit.as_ref().map(|draft| draft.inputs["crew"].clone())
            })
        };
        show("ask", vcx);
        card.update_in(vcx, |c, window, cx| {
            c.other
                .update(cx, |i, cx| i.set_value("At noon", window, cx));
            c.answers.insert(
                "when".into(),
                Choice {
                    option: None,
                    other: true,
                    text: "At noon".into(),
                },
            );
        });
        show("form", vcx);
        let field = crew(vcx).expect("the form is shown");
        vcx.update(|window, cx| field.update(cx, |i, cx| i.set_value("Seven", window, cx)));
        show("none", vcx);
        show("ask", vcx);
        assert_eq!(own_words(vcx), "At noon");
        show("form", vcx);
        let field = crew(vcx).expect("the form is shown again");
        assert_eq!(vcx.update(|_, cx| forms::raw(&field, cx)), "Seven");
        asked_anew.store(true, Ordering::SeqCst);
        show("ask", vcx);
        assert_eq!(own_words(vcx), "");

        // Another account is in charge, which may have the same chat: neither
        // the form on screen nor the one put aside is filled in for it.
        show("none", vcx);
        card.read_with(vcx, |c, _| assert_eq!(c.aside.len(), 2));
        show("form", vcx);
        let field = crew(vcx).expect("the form is shown");
        assert_eq!(vcx.update(|_, cx| forms::raw(&field, cx)), "Seven");
        vcx.update(|_, cx| crate::stores::chat::forget_held_edits(cx));
        vcx.run_until_parked();
        card.read_with(vcx, |c, _| assert!(c.aside.is_empty()));
        show("none", vcx);
        card.read_with(vcx, |c, _| assert!(c.aside.is_empty()));
        show("form", vcx);
        let field = crew(vcx).expect("the form is shown for the other");
        assert_eq!(vcx.update(|_, cx| forms::raw(&field, cx)), "");
    }
}
