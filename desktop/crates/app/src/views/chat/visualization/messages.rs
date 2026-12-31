//! What passes between a visualization's page and the app: the core's
//! `VisualizationFrameMessage` and `VisualizationHostMessage`. They are read and
//! made here because a drawing sends its height, and takes its next words, far
//! more often than a round trip to the daemon allows. `messages.json` in the
//! core's fixtures holds the two together.

use serde_json::{Value, json};

use crate::views::chat::page_message::MOST;

/// The most one message may be, in UTF-16 units, as are the others.
const MAX_MESSAGE: usize = 128 * 1024;
const MAX_ERROR: usize = 500;
const MAX_REQUEST: usize = 80;

/// What the page says.
#[derive(Clone, Debug, PartialEq)]
pub enum FromPage {
    /// The frame is listening: it gets [`init`].
    Connected,
    /// It has its sanitizer: it gets the content.
    Ready,
    /// It ran the accepted content.
    Initialized,
    /// The content's height, in points.
    Height(f64),
    /// Something in it failed, in its own words: untrusted, plain text only.
    Error(String),
    /// It asks to send `text` as the person's next message. None is refused
    /// without asking them.
    Send {
        request: String,
        text: Option<String>,
    },
}

fn units(text: &str) -> usize {
    text.encode_utf16().count()
}

/// `text`, no longer than `most` units.
fn cut(text: &str, most: usize) -> String {
    let mut left = most;
    text.chars()
        .take_while(|c| {
            let fits = c.len_utf16() <= left;
            left = if fits { left - c.len_utf16() } else { 0 };
            fits
        })
        .collect()
}

/// `payload` as one of the messages a page sends, or none for anything else.
pub fn from_page(payload: &str) -> Option<FromPage> {
    if units(payload) > MAX_MESSAGE {
        return None;
    }
    let message: Value = serde_json::from_str(payload).ok()?;
    match message.get("type")?.as_str()? {
        "connected" => Some(FromPage::Connected),
        "ready" => Some(FromPage::Ready),
        "initialized" => Some(FromPage::Initialized),
        "height" => {
            let height = message.get("value")?.as_f64()?;
            (height.is_finite() && height >= 0.).then_some(FromPage::Height(height))
        }
        "error" => {
            let words = message.get("message")?.as_str()?;
            Some(FromPage::Error(cut(words, MAX_ERROR)))
        }
        "send-message" => {
            let request = message.get("requestId")?.as_str()?;
            let text = message.get("text").and_then(Value::as_str);
            (units(request) <= MAX_REQUEST).then(|| FromPage::Send {
                request: request.to_string(),
                text: text
                    .filter(|text| !text.trim().is_empty() && units(text) <= MOST)
                    .map(str::to_string),
            })
        }
        _ => None,
    }
}

/// The page's surroundings. Colours are `#RRGGBBAA`.
#[derive(Clone, Debug, PartialEq)]
pub struct Around {
    pub dark: bool,
    /// A BCP 47 tag.
    pub language: String,
    pub right_to_left: bool,
    pub reduced_motion: bool,
    pub text_scale: f64,
    pub background: String,
    pub surface: String,
    pub text: String,
    pub muted: String,
    pub border: String,
    pub accent: String,
}

impl Around {
    fn context(&self) -> Value {
        json!({
            "theme": if self.dark { "dark" } else { "light" },
            "language": self.language,
            "direction": if self.right_to_left { "rtl" } else { "ltr" },
            "reducedMotion": self.reduced_motion,
            "textScale": format!("{}", (self.text_scale * 1000.).round() / 1000.),
        })
    }

    fn colors(&self) -> Value {
        json!({
            "background": self.background.to_lowercase(),
            "surface": self.surface.to_lowercase(),
            "text": self.text.to_lowercase(),
            "muted": self.muted.to_lowercase(),
            "border": self.border.to_lowercase(),
            "accent": self.accent.to_lowercase(),
        })
    }
}

/// The first message: the sanitizer and the surroundings.
pub fn init(purifier: &str, around: &Around) -> Value {
    json!({
        "type": "init",
        "purifierSource": purifier,
        "context": around.context(),
        "colors": around.colors(),
    })
}

pub fn surroundings(around: &Around) -> Value {
    json!({"type": "context", "context": around.context(), "colors": around.colors()})
}

/// What there is so far, to show with its scripts off.
pub fn preview(html: &str) -> Value {
    json!({"type": "preview", "html": html})
}

/// The accepted whole, to run once.
pub fn finalize(html: &str, chart: Option<&str>) -> Value {
    let mut message = json!({"type": "finalize", "html": html, "executeScripts": true});
    if let Some(chart) = chart {
        message["chartSource"] = chart.into();
    }
    message
}

pub fn send_result(request: &str, sent: bool) -> Value {
    json!({"type": "send-message-result", "requestId": request, "sent": sent})
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cases() -> Value {
        serde_json::from_str(include_str!(
            "../../../../../../../packages/conduit_core/test/fixtures/visualizations/messages.json"
        ))
        .unwrap()
    }

    fn filled(object: &Value, fill: &Value) -> Value {
        let mut object = object.clone();
        if let Some(field) = fill["field"].as_str() {
            let times = fill["times"].as_u64().unwrap() as usize;
            object[field] = fill["text"].as_str().unwrap().repeat(times).into();
        }
        object
    }

    #[test]
    fn a_page_is_read_by_the_cores_cases() {
        let cases = cases();
        assert_eq!(cases["maxMessageLength"], MAX_MESSAGE);
        assert_eq!(cases["maxSendLength"], MOST);
        assert_eq!(cases["maxErrorLength"], MAX_ERROR);
        let each = cases["fromPage"].as_array().unwrap();
        assert!(!each.is_empty());
        for case in each {
            let payload = match case["payload"].as_str() {
                Some(payload) => payload.to_string(),
                None => filled(&case["object"], &case["fill"]).to_string(),
            };
            let read = match from_page(&payload) {
                None => Value::Null,
                Some(FromPage::Connected) => json!({"type": "connected"}),
                Some(FromPage::Ready) => json!({"type": "ready"}),
                Some(FromPage::Initialized) => json!({"type": "initialized"}),
                Some(FromPage::Height(value)) => json!({"type": "height", "value": value as i64}),
                Some(FromPage::Error(message)) => json!({"type": "error", "message": message}),
                Some(FromPage::Send { request, text }) => {
                    json!({"type": "send-message", "requestId": request, "text": text})
                }
            };
            let expected = filled(&case["message"], &case["messageFill"]);
            assert_eq!(read, expected, "{}", case["name"]);
        }
    }

    #[test]
    fn the_app_says_what_the_cores_cases_say() {
        let around = |from: &Value| {
            // The fixture's colours have their alpha first.
            let color = |name: &str| {
                let argb = from["colors"][name].as_str().unwrap();
                format!("#{}{}", &argb[2..], &argb[..2])
            };
            Around {
                dark: from["dark"] == true,
                language: from["language"].as_str().unwrap().into(),
                right_to_left: from["rightToLeft"] == true,
                reduced_motion: from["reducedMotion"] == true,
                text_scale: from["textScale"].as_f64().unwrap(),
                background: color("background"),
                surface: color("surface"),
                text: color("text"),
                muted: color("muted"),
                border: color("border"),
                accent: color("accent"),
            }
        };
        let cases = cases();
        let each = cases["toPage"].as_array().unwrap();
        assert!(!each.is_empty());
        for case in each {
            let make = &case["make"];
            let text = |field: &str| make[field].as_str().unwrap();
            let made = match text("message") {
                "init" => init(text("purifier"), &around(&make["context"])),
                "context" => surroundings(&around(&make["context"])),
                "preview" => preview(text("html")),
                "finalize" => finalize(text("html"), make["chart"].as_str()),
                "sendResult" => send_result(text("requestId"), make["sent"] == true),
                other => panic!("no message {other}"),
            };
            assert_eq!(made, case["json"], "{}", case["name"]);
        }
    }
}
