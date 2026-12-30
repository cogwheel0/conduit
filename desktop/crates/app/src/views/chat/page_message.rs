//! A message a page in an answer asks to send for the person: the core's
//! `PageMessages`. It is decided here as the question, the chat on screen and
//! whether a follow-up can go are all the window's. `page_messages.json` in the
//! core's fixtures holds the two together.

use std::cell::RefCell;
use std::collections::HashSet;
use std::rc::{Rc, Weak};

use gpui_kit::{App, Task, Window};

use super::rows::RowHost;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetSpec, present_sheet};

/// The longest text a page may ask to send, in UTF-16 units.
pub const MOST: usize = 16000;

thread_local! {
    /// The app's own, for as long as it runs: one for all its windows.
    static APP: RefCell<PageMessages> = RefCell::new(PageMessages::default());
}

/// Asks the app's [`PageMessages`].
pub fn app<R>(of: impl FnOnce(&mut PageMessages) -> R) -> R {
    APP.with(|app| of(&mut app.borrow_mut()))
}

/// Names a page for [`PageMessages`]: its `place` in `chat` and what it `holds`.
/// Another version of the answer can have another page in the same place.
pub fn name_of(chat: Option<&str>, place: &str, holds: &[&str]) -> String {
    let chat = chat.unwrap_or_default();
    format!("{chat}:{place}\n{}", holds.join("\n"))
}

/// What a page wants to send. The question is open until this is dropped.
pub struct Question {
    /// The text the person is shown and, if they send it, what goes out.
    pub text: String,
    page: String,
    chat: String,
    open: Rc<()>,
}

impl Question {
    /// Puts it to the person: true once they chose to send it.
    pub fn put(&self, window: &Window, cx: &mut App) -> Task<bool> {
        let l10n = cx.l10n().clone();
        let spec = SheetSpec::new(
            l10n.answer_send_message_title(),
            self.text.clone(),
            l10n.send(),
            l10n.cancel(),
        );
        present_sheet(window, spec, cx)
    }
}

impl RowHost {
    /// The chat a row stands in while its window shows that chat.
    pub(super) fn chat_on_screen(&self, cx: &App) -> Option<String> {
        let store = self.store.upgrade()?;
        let chat = store.read(cx).chat_id().to_string();
        self.shows(&chat, cx).then_some(chat)
    }
}

#[derive(Default)]
pub struct PageMessages {
    declined: HashSet<String>,
    open: Weak<()>,
}

impl PageMessages {
    /// The question to put to the person about `text`, which `page` asks to
    /// send into `chat`, the one shown now. `can_send`: a follow-up could be
    /// sent there. None where they are not to be asked: then it is not sent.
    pub fn ask(
        &mut self,
        page: &str,
        text: Option<&str>,
        chat: Option<&str>,
        can_send: bool,
    ) -> Option<Question> {
        let (text, chat) = (text?, chat?);
        // As Dart trims.
        let words = text.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
        if words.is_empty()
            || text.encode_utf16().count() > MOST
            || !can_send
            || self.open.upgrade().is_some()
            || self.declined.contains(page)
        {
            return None;
        }
        let open = Rc::new(());
        self.open = Rc::downgrade(&open);
        Some(Question {
            text: words.to_string(),
            page: page.to_string(),
            chat: chat.to_string(),
            open,
        })
    }

    /// What to send now that `question` was answered. `send`: the person chose
    /// to send it, and didn't just close the question. `chat` and `can_send` as
    /// they are now.
    pub fn answered(
        &mut self,
        question: Question,
        send: bool,
        chat: Option<&str>,
        can_send: bool,
    ) -> Option<String> {
        if !Weak::ptr_eq(&self.open, &Rc::downgrade(&question.open)) {
            return None;
        }
        if !send {
            self.declined.insert(question.page);
            return None;
        }
        (can_send && chat == Some(question.chat.as_str())).then_some(question.text)
    }
}

#[cfg(test)]
mod tests {
    use serde_json::Value;

    use super::*;

    fn words(of: &Value) -> Option<String> {
        match of["times"].as_u64() {
            Some(times) => Some(of["text"].as_str().unwrap().repeat(times as usize)),
            None => of.as_str().map(str::to_string),
        }
    }

    #[test]
    fn a_page_sends_by_the_cores_cases() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../../../../packages/conduit_core/test/fixtures/web_embed/page_messages.json"
        ))
        .unwrap();
        assert_eq!(fixture["maxLength"], MOST);
        let cases = fixture["cases"].as_array().unwrap();
        assert!(!cases.is_empty());
        for case in cases {
            let mut messages = PageMessages::default();
            let mut open = None;
            for step in case["steps"].as_array().unwrap() {
                if step["gone"] == true {
                    drop(open.take());
                    continue;
                }
                let (chat, can_send) = (step["chat"].as_str(), step["canSend"] == true);
                let at = format!("{}: {step}", case["name"]);
                if let Some(page) = step["ask"].as_str() {
                    let text = words(step.get("fill").unwrap_or(&step["text"]));
                    let asked = messages.ask(page, text.as_deref(), chat, can_send);
                    let shown = asked.as_ref().map(|q| q.text.clone());
                    assert_eq!(shown, words(&step["shows"]), "{at}");
                    open = asked.or(open);
                } else {
                    let question = open.take().unwrap();
                    let send = step["answer"] == "send";
                    let sent = messages.answered(question, send, chat, can_send);
                    assert_eq!(sent, words(&step["sends"]), "{at}");
                }
            }
        }
    }

    #[test]
    fn a_question_that_went_with_its_window_holds_up_no_other() {
        let mut messages = PageMessages::default();
        let question = messages.ask("a", Some("Show June"), Some("c1"), true);
        assert!(question.is_some());
        drop(question);
        assert!(
            messages
                .ask("a", Some("Show June"), Some("c1"), true)
                .is_some()
        );
    }
}
