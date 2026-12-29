//! An MCP server's request for input (`chatPrompts.elicit`), drawn inside
//! the chat's prompt card as Open WebUI's `ElicitationDialog` builds it:
//!
//! * **A form:** the server's message, then each field with its title
//!   ("Required" after a required one) and description: words and numbers
//!   in a text field, a date or a date-time through the date picker
//!   ([`dates`]), Yes or No and a list's choices as radio rows, several
//!   choices as check rows. Submit sends it; the daemon checks each value
//!   as the web form does and a field that fails is named under the form.
//! * **A link (URL mode):** "Open this link to continue:" and the address;
//!   Open in Browser opens it and answers that it was opened.
//! * **A form Conduit can't draw:** a line saying so; only Decline and
//!   Cancel answer it.
//!
//! Every word here is the MCP server's and is drawn as plain text, never as
//! markdown or a link. The daemon bounds its length.

pub mod dates;

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::focus::{ControlExt as _, Ring, pressed_fill};
use conduit_components::views::kit::{bare_input, field_frame, radio_dot};
use conduit_protocol::{
    ChatElicitationDto, ChatElicitationFieldDto, ChatElicitationFieldKind, ChatElicitationValueDto,
};
use gpui_kit::component::input::InputState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, ElementId, Entity, FontWeight, Role, SharedString, Toggled, Window,
    div, px, relative,
};

use self::dates::OnDate;
use crate::l10n::L10n;
use crate::views::forms;
use crate::views::hermes_cards::check_mark;

/// What the user has filled in so far, for one request.
pub struct ElicitDraft {
    /// The request it belongs to.
    pub prompt_id: String,
    /// Text and number fields.
    pub inputs: HashMap<String, Entity<InputState>>,
    /// Date and date-time fields that hold one, as it goes: the server's
    /// default as written, or what the picker wrote.
    pub dates: HashMap<String, String>,
    /// Yes-or-no fields: none until one is picked.
    pub booleans: HashMap<String, Option<bool>>,
    /// Choice fields: the picked options' indices. A field never picked
    /// has none; a list whose every choice was let go has an empty one.
    pub choices: HashMap<String, Vec<usize>>,
    /// Text fields the user typed in.
    pub touched: HashSet<String>,
}

/// Picks option `index` of `field` (for a yes-or-no field, 0 is Yes).
pub type OnPick = Rc<dyn Fn(String, usize, &mut Window, &mut App)>;

impl ElicitDraft {
    /// A draft holding the server's defaults.
    pub fn new<V: 'static>(
        prompt_id: &str,
        form: &ChatElicitationDto,
        window: &mut Window,
        cx: &mut Context<V>,
    ) -> Self {
        let mut inputs = HashMap::new();
        let mut dates = HashMap::new();
        let mut booleans = HashMap::new();
        let mut choices = HashMap::new();
        for field in &form.fields {
            match field.kind {
                _ if dates::is_date(field) => {
                    if let Some(text) = &field.default_text {
                        dates.insert(field.name.clone(), text.clone());
                    }
                }
                ChatElicitationFieldKind::Text | ChatElicitationFieldKind::Number => {
                    let state = forms::input("", false, window, cx);
                    if let Some(text) = &field.default_text {
                        let text = text.clone();
                        state.update(cx, |s, cx| s.set_value(text, window, cx));
                    }
                    inputs.insert(field.name.clone(), state);
                }
                ChatElicitationFieldKind::Boolean => {
                    booleans.insert(field.name.clone(), field.default_boolean);
                }
                ChatElicitationFieldKind::Choice
                | ChatElicitationFieldKind::Choices
                | ChatElicitationFieldKind::Unknown => {
                    let picked: Vec<usize> = field
                        .default_choices
                        .iter()
                        .filter_map(|&i| usize::try_from(i).ok())
                        .filter(|&i| i < field.options.len())
                        .collect();
                    if !picked.is_empty() {
                        choices.insert(field.name.clone(), picked);
                    }
                }
            }
        }
        Self {
            prompt_id: prompt_id.to_string(),
            inputs,
            dates,
            booleans,
            choices,
            touched: HashSet::new(),
        }
    }

    /// Picks option `index` of `field`: the one choice of a list (or Yes
    /// and No), or one more of several. Picked again, it is let go: the
    /// field is unset again, as the web form's "Select an option" leaves it.
    pub fn pick(&mut self, form: &ChatElicitationDto, field: &str, index: usize) {
        let Some(f) = form.fields.iter().find(|f| f.name == field) else {
            return;
        };
        match f.kind {
            ChatElicitationFieldKind::Boolean if index < 2 => {
                let value = index == 0;
                let now = self.booleans.entry(field.to_string()).or_default();
                *now = (*now != Some(value)).then_some(value);
            }
            ChatElicitationFieldKind::Choice if index < f.options.len() => {
                if self.choices.get(field) == Some(&vec![index]) {
                    self.choices.remove(field);
                } else {
                    self.choices.insert(field.to_string(), vec![index]);
                }
            }
            ChatElicitationFieldKind::Choices if index < f.options.len() => {
                let picked = self.choices.entry(field.to_string()).or_default();
                if let Some(at) = picked.iter().position(|&i| i == index) {
                    picked.remove(at);
                } else {
                    picked.push(index);
                    picked.sort_unstable();
                }
            }
            _ => {}
        }
    }

    /// What `chatPrompts.elicit` sends with an accept.
    pub fn values(&self, form: &ChatElicitationDto, cx: &App) -> Vec<ChatElicitationValueDto> {
        let typed = |name: &str| match self.inputs.get(name) {
            Some(input) => Some(forms::raw(input, cx)),
            None => self.dates.get(name).cloned(),
        };
        values(form, typed, &self.touched, &self.booleans, &self.choices)
    }
}

/// [`ElicitDraft::values`] from what each field holds, as the web form
/// sends it: a field never set is left out; a text field typed in (or given
/// a default) goes as it reads, emptied too; a date goes as it was written,
/// and one never picked or cleared is left out; a list whose every choice was
/// let go goes empty. An emptied number is left out (the web's would go as
/// `null`, which no number schema takes).
pub fn values(
    form: &ChatElicitationDto,
    typed: impl Fn(&str) -> Option<String>,
    touched: &HashSet<String>,
    booleans: &HashMap<String, Option<bool>>,
    choices: &HashMap<String, Vec<usize>>,
) -> Vec<ChatElicitationValueDto> {
    let empty = |name: &str| ChatElicitationValueDto {
        name: name.to_string(),
        text: None,
        boolean: None,
        choices: None,
    };
    form.fields
        .iter()
        .filter_map(|f| match f.kind {
            ChatElicitationFieldKind::Text | ChatElicitationFieldKind::Number => {
                let set = f.kind == ChatElicitationFieldKind::Text
                    && (touched.contains(&f.name) || f.default_text.is_some());
                let text = typed(&f.name).filter(|t| set || !t.is_empty())?;
                Some(ChatElicitationValueDto {
                    text: Some(text),
                    ..empty(&f.name)
                })
            }
            ChatElicitationFieldKind::Boolean => {
                let value = (*booleans.get(&f.name)?)?;
                Some(ChatElicitationValueDto {
                    boolean: Some(value),
                    ..empty(&f.name)
                })
            }
            ChatElicitationFieldKind::Choice | ChatElicitationFieldKind::Choices => {
                let picked = choices
                    .get(&f.name)
                    .filter(|p| f.kind == ChatElicitationFieldKind::Choices || !p.is_empty())?;
                Some(ChatElicitationValueDto {
                    choices: Some(picked.iter().map(|&i| i as i64).collect()),
                    ..empty(&f.name)
                })
            }
            ChatElicitationFieldKind::Unknown => None,
        })
        .collect()
}

/// The field `name`'s title, for the line naming a value that failed.
pub fn field_title(form: &ChatElicitationDto, name: &str) -> String {
    form.fields
        .iter()
        .find(|f| f.name == name)
        .map(|f| f.title.clone())
        .unwrap_or_else(|| name.to_string())
}

/// Plain text in the card: the server's words, wrapped, never parsed.
fn words(text: &str, size: f32, color: gpui_kit::Hsla) -> gpui_kit::Div {
    div()
        .min_w_0()
        .text_size(px(size))
        .line_height(relative(1.4))
        .text_color(color)
        .child(SharedString::from(text.to_string()))
}

/// The card's body: the server's message and the form (or the link, or the
/// line saying the form can't be shown), scrolling past ~360 pt.
#[allow(clippy::too_many_arguments)]
pub fn body(
    id: &str,
    message: &str,
    form: &ChatElicitationDto,
    draft: &ElicitDraft,
    enabled: bool,
    on_pick: OnPick,
    on_date: OnDate,
    l10n: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let mut rows: Vec<AnyElement> = Vec::new();
    if !message.trim().is_empty() {
        rows.push(
            words(message, m.control, r.text)
                .id("elicitation-message")
                .into_any_element(),
        );
    }
    if let Some(url) = &form.url {
        rows.push(
            words(
                &l10n.desktop_elicitation_open_link_hint(),
                m.small,
                r.text_subtle,
            )
            .into_any_element(),
        );
        rows.push(
            words(url, m.small, r.text)
                .id("elicitation-url")
                .into_any_element(),
        );
    } else if !form.supported {
        rows.push(
            words(
                &l10n.desktop_elicitation_unsupported(),
                m.small,
                r.text_subtle,
            )
            .id("elicitation-unsupported")
            .role(Role::Alert)
            .aria_label(l10n.desktop_elicitation_unsupported())
            .into_any_element(),
        );
    } else {
        for (fi, field) in form.fields.iter().enumerate() {
            rows.push(field_block(
                id, fi, field, draft, enabled, &on_pick, &on_date, l10n, window, cx,
            ));
        }
    }
    div()
        .id(ElementId::Name(format!("elicitation-{id}").into()))
        .role(Role::Group)
        .max_h(px(360.))
        .overflow_y_scroll()
        .flex()
        .flex_col()
        .gap(px(12.))
        .children(rows)
        .into_any_element()
}

#[allow(clippy::too_many_arguments)]
fn field_block(
    id: &str,
    fi: usize,
    field: &ChatElicitationFieldDto,
    draft: &ElicitDraft,
    enabled: bool,
    on_pick: &OnPick,
    on_date: &OnDate,
    l10n: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let label: SharedString = field.title.clone().into();
    let header = div()
        .flex()
        .items_baseline()
        .gap(px(6.))
        .child(
            words(&field.title, m.control, r.text)
                .font_weight(FontWeight::MEDIUM)
                .flex_1(),
        )
        .when(field.required, |d| {
            d.child(
                div()
                    .flex_none()
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(l10n.desktop_valve_required())),
            )
        });
    let control: AnyElement = match field.kind {
        _ if dates::is_date(field) => dates::row(
            format!("elicitation-{id}-{fi}"),
            field,
            draft.dates.get(&field.name).map(String::as_str),
            enabled.then(|| on_date.clone()),
            l10n,
            cx,
        ),
        ChatElicitationFieldKind::Text | ChatElicitationFieldKind::Number => {
            match draft.inputs.get(&field.name) {
                Some(state) => field_frame(false, m.control_height + 2., cx)
                    .when(!enabled, |d| d.opacity(0.5))
                    .child(
                        div()
                            .flex_1()
                            .child(bare_input(state, label.clone(), m.control)),
                    )
                    .into_any_element(),
                None => div().into_any_element(),
            }
        }
        ChatElicitationFieldKind::Boolean => {
            let on = draft.booleans.get(&field.name).copied().flatten();
            let options = [
                l10n.desktop_elicitation_yes(),
                l10n.desktop_elicitation_no(),
            ];
            let picked: Vec<usize> = match on {
                Some(true) => vec![0],
                Some(false) => vec![1],
                None => vec![],
            };
            choice_rows(
                id, fi, field, &options, &picked, false, enabled, on_pick, window, cx,
            )
        }
        ChatElicitationFieldKind::Choice | ChatElicitationFieldKind::Choices => {
            let picked = draft.choices.get(&field.name).cloned().unwrap_or_default();
            choice_rows(
                id,
                fi,
                field,
                &field.options,
                &picked,
                field.kind == ChatElicitationFieldKind::Choices,
                enabled,
                on_pick,
                window,
                cx,
            )
        }
        ChatElicitationFieldKind::Unknown => div().into_any_element(),
    };
    div()
        .flex()
        .flex_col()
        .gap(px(4.))
        .when(fi > 0, |d| {
            d.pt(px(12.)).border_t_1().border_color(r.divider)
        })
        .child(header)
        .when(!field.description.trim().is_empty(), |d| {
            d.child(words(&field.description, m.small, r.text_subtle))
        })
        .child(control)
        .into_any_element()
}

#[allow(clippy::too_many_arguments)]
fn choice_rows(
    id: &str,
    fi: usize,
    field: &ChatElicitationFieldDto,
    options: &[String],
    picked: &[usize],
    multi: bool,
    enabled: bool,
    on_pick: &OnPick,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let count = options.len();
    let rows: Vec<AnyElement> = options
        .iter()
        .enumerate()
        .map(|(ci, option)| {
            let on = picked.contains(&ci);
            let mark: AnyElement = if multi {
                check_mark(on, &t).into_any_element()
            } else {
                radio_dot(on, &t).into_any_element()
            };
            let name = field.name.clone();
            let on_pick = on_pick.clone();
            div()
                .id(ElementId::Name(
                    format!("elicitation-{id}-{fi}-{ci}").into(),
                ))
                .role(if multi {
                    Role::CheckBox
                } else {
                    Role::RadioButton
                })
                .aria_label(SharedString::from(option.clone()))
                .aria_toggled(if on { Toggled::True } else { Toggled::False })
                .aria_position_in_set(ci + 1)
                .aria_size_of_set(count)
                .min_h(px(m.row_height + 6.))
                .px(px(8.))
                .py(px(4.))
                .flex()
                .items_center()
                .gap(px(10.))
                .rounded(px(7.))
                .when(!enabled, |d| d.opacity(0.5))
                .when(on, |d| d.bg(r.selected))
                .when(!on && enabled, |d| {
                    d.hover(|s| s.bg(r.hover))
                        .active(|s| s.bg(pressed_fill(r.hover, &t)))
                        .cursor_pointer()
                })
                .child(mark)
                .child(words(option, m.control, r.text))
                .when(enabled, |d| {
                    d.on_click(move |_, w, cx| on_pick(name.clone(), ci, w, cx))
                })
                .keyboard_control(Ring::Inset(7.), window, cx)
                .into_any_element()
        })
        .collect();
    div()
        .id(ElementId::Name(format!("elicitation-{id}-{fi}").into()))
        .role(if multi { Role::Group } else { Role::RadioGroup })
        .aria_label(SharedString::from(field.title.clone()))
        .flex()
        .flex_col()
        .gap(px(2.))
        .children(rows)
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use conduit_protocol::ChatElicitationFormat;
    use serde_json::{Value, json};

    use super::*;
    use crate::shared_cases::{cases_at, verdict};

    fn field(
        name: &str,
        kind: ChatElicitationFieldKind,
        options: &[&str],
    ) -> ChatElicitationFieldDto {
        ChatElicitationFieldDto {
            name: name.into(),
            title: name.to_uppercase(),
            description: String::new(),
            required: false,
            kind,
            format: ChatElicitationFormat::None,
            integer: false,
            options: options.iter().map(|o| o.to_string()).collect(),
            min_length: None,
            max_length: None,
            minimum: None,
            maximum: None,
            min_items: None,
            max_items: None,
            default_text: None,
            default_boolean: None,
            default_choices: vec![],
        }
    }

    fn form() -> ChatElicitationDto {
        ChatElicitationDto {
            url: None,
            supported: true,
            fields: vec![
                field("vessel", ChatElicitationFieldKind::Text, &[]),
                field("pilot", ChatElicitationFieldKind::Boolean, &[]),
                field(
                    "berth",
                    ChatElicitationFieldKind::Choice,
                    &["North", "South"],
                ),
                field(
                    "extras",
                    ChatElicitationFieldKind::Choices,
                    &["Fuel", "Water"],
                ),
                field("crew", ChatElicitationFieldKind::Number, &[]),
            ],
        }
    }

    #[test]
    fn picking_follows_each_field_kind_and_emptied_fields_go_as_the_web_sends_them() {
        let mut form = form();
        form.fields
            .push(field("note", ChatElicitationFieldKind::Text, &[]));
        let mut draft = ElicitDraft {
            prompt_id: "p".into(),
            inputs: HashMap::new(),
            dates: HashMap::new(),
            booleans: HashMap::from([("pilot".to_string(), None)]),
            choices: HashMap::new(),
            touched: HashSet::from(["note".to_string()]),
        };
        draft.pick(&form, "berth", 0);
        draft.pick(&form, "berth", 1);
        draft.pick(&form, "extras", 1);
        draft.pick(&form, "extras", 0);
        draft.pick(&form, "extras", 1);
        draft.pick(&form, "pilot", 1);
        // An option past the list picks nothing.
        draft.pick(&form, "berth", 7);
        let typed = |name: &str| match name {
            "vessel" => Some("Kite".to_string()),
            _ => Some(String::new()),
        };
        let wire = |d: &ElicitDraft| {
            serde_json::to_value(values(&form, typed, &d.touched, &d.booleans, &d.choices)).unwrap()
        };
        // An untouched empty field is left out; one emptied by the user goes
        // empty.
        assert_eq!(
            wire(&draft),
            serde_json::json!([
                {"name": "vessel", "text": "Kite"},
                {"name": "pilot", "boolean": false},
                {"name": "berth", "choices": [1]},
                {"name": "extras", "choices": [0]},
                {"name": "note", "text": ""},
            ])
        );
        // Picked again, a choice and Yes/No are unset; a list's last choice
        // let go leaves it empty.
        draft.pick(&form, "berth", 1);
        draft.pick(&form, "pilot", 1);
        draft.pick(&form, "extras", 0);
        assert_eq!(
            wire(&draft),
            serde_json::json!([
                {"name": "vessel", "text": "Kite"},
                {"name": "extras", "choices": []},
                {"name": "note", "text": ""},
            ])
        );
        assert_eq!(field_title(&form, "crew"), "CREW");
    }

    /// What Submit sends after the steps of each shared case.
    #[gpui_kit::test]
    fn what_a_form_sends_is_the_shared_cases(cx: &mut gpui_kit::TestAppContext) {
        const FILE: &str = "transcript/elicitation_draft.json";
        cx.update(crate::views::test_globals);
        let mut results = vec![];
        for case in cases_at(FILE, "drafts") {
            let c = case.take(&["fields", "steps", "values"]).clone();
            let mut fields = c["fields"].clone();
            for field in fields.as_array_mut().unwrap() {
                field["title"] = field["name"].clone();
            }
            let form: ChatElicitationDto =
                serde_json::from_value(json!({"supported": true, "fields": fields})).unwrap();
            let (_, vcx) = cx.add_window_view(|_, _| gpui_kit::Empty);
            let sent = vcx.update(|window, cx| {
                let holder = cx.new(|_| ());
                holder.update(cx, |_, cx| {
                    let mut draft = ElicitDraft::new("p", &form, window, cx);
                    for step in c["steps"].as_array().unwrap() {
                        let name = step["field"].as_str().unwrap();
                        let text = || step["text"].as_str().unwrap().to_string();
                        match step["do"].as_str().unwrap() {
                            "type" => match draft.inputs.get(name) {
                                Some(input) => {
                                    input.update(cx, |s, cx| s.set_value(text(), window, cx));
                                    draft.touched.insert(name.to_string());
                                }
                                None => {
                                    draft.dates.insert(name.to_string(), text());
                                }
                            },
                            "clear" => {
                                draft.dates.remove(name);
                            }
                            "pickBoolean" => {
                                let no = step["value"] != Value::Bool(true);
                                draft.pick(&form, name, usize::from(no));
                            }
                            "pick" => {
                                let index = step["index"].as_u64().unwrap() as usize;
                                draft.pick(&form, name, index);
                            }
                            other => panic!("a step this test does not know: {other}"),
                        }
                    }
                    serde_json::to_value(draft.values(&form, cx)).unwrap()
                })
            });
            let result = (sent == c["values"])
                .then_some(())
                .ok_or_else(|| format!("{sent}, not {}", c["values"]));
            results.push((case.name.clone(), result));
        }
        verdict(FILE, results, &[]);
    }
}
