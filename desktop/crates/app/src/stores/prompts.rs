//! The system prompts saved in Settings, one's own and the models', until their server
//! has them (`settings.setAccount`, `settings.setModelPrompt`). The words asked for last
//! are kept here, also while Settings is closed: its pages start from them, and have
//! them again where the server refuses.

use std::collections::{HashMap, HashSet};

use conduit_protocol::{AccountSettingsPatch, ModelPromptEdit, NoticeLevel, methods};
use futures::FutureExt as _;
use gpui_kit::{App, AsyncApp, Context, EventEmitter, WeakEntity};

use super::Stores;
use super::accounts::InSession;
use super::rpc::{Rpc, was_written};
use crate::l10n::ActiveL10n as _;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum PromptOf {
    Own,
    Model(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Unsaved {
    pub text: String,
    /// The server didn't take it; else it is on its way.
    pub refused: bool,
    number: u64,
}

/// The newest save of a prompt was answered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PromptAnswered {
    pub of: PromptOf,
    pub kept: bool,
}

pub struct PromptsStore {
    rpc: Rpc,
    unsaved: HashMap<PromptOf, Unsaved>,
    /// Those a page would say the refusal of itself.
    pub on_page: HashSet<PromptOf>,
    last: u64,
    account_round: u64,
    session: Option<InSession>,
}

impl EventEmitter<PromptAnswered> for PromptsStore {}

impl PromptsStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc,
            unsaved: HashMap::new(),
            on_page: HashSet::new(),
            last: 0,
            account_round: 0,
            session: None,
        }
    }

    /// The words asked for last, until the server has them.
    pub fn unsaved(&self, of: &PromptOf) -> Option<&Unsaved> {
        self.unsaved.get(of)
    }

    /// A model whose words were refused, for its page to show again.
    pub fn refused_on_page(&self) -> Option<String> {
        self.on_page.iter().find_map(|of| match of {
            PromptOf::Model(id) => self.unsaved.get(of)?.refused.then(|| id.clone()),
            PromptOf::Own => None,
        })
    }

    /// Saves `text`. The daemon sends one save of a prompt after the other.
    pub fn save(&mut self, of: PromptOf, text: String, cx: &mut Context<Self>) {
        self.last += 1;
        let (number, account) = (self.last, self.account_round);
        let call = match &of {
            PromptOf::Own => self
                .rpc
                .call::<methods::SettingsSetAccount>(&AccountSettingsPatch {
                    system_prompt: Some(text.clone()),
                })
                .map(|answer| answer.map(|_| ()))
                .boxed(),
            PromptOf::Model(id) => self
                .rpc
                .call::<methods::SettingsSetModelPrompt>(&ModelPromptEdit {
                    model_id: id.clone(),
                    prompt: text.clone(),
                })
                .map(|answer| answer.map(|_| ()))
                .boxed(),
        };
        let unsaved = Unsaved {
            text,
            refused: false,
            number,
        };
        self.unsaved.insert(of.clone(), unsaved);
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let kept = match call.await {
                Err(e) if !was_written(&e) => {
                    log::warn!("a system prompt: {}", e.code.as_str());
                    false
                }
                _ => true,
            };
            let _ = this.update(cx, |s, cx| {
                // Saved once more since, it ends as that save does.
                let Some(unsaved) = s.unsaved.get_mut(&of).filter(|u| u.number == number) else {
                    return;
                };
                if s.account_round != account {
                    return;
                }
                unsaved.refused = !kept;
                if kept {
                    s.unsaved.remove(&of);
                }
                cx.emit(PromptAnswered { of, kept });
                cx.notify();
            });
        })
        .detach();
    }

    /// Refused words that are wanted no more.
    pub fn let_go(&mut self, of: &PromptOf, cx: &mut Context<Self>) {
        if self.unsaved.get(of).is_some_and(|u| u.refused) {
            self.unsaved.remove(of);
            cx.notify();
        }
    }

    /// Another account's from now on, or another session of it.
    fn follow(&mut self, session: InSession, cx: &mut Context<Self>) {
        let same = (self.session.as_ref()).is_none_or(|before| before.lasts(cx));
        self.session = Some(session);
        if !same {
            self.unsaved.clear();
            self.account_round += 1;
            cx.notify();
        }
    }
}

/// Follows the account for `stores.prompts`, and says a refusal that no page does.
pub fn wire(stores: &Stores, cx: &mut App) {
    let s = stores.prompts.clone();
    cx.observe(&stores.accounts, move |accounts, cx| {
        let session = InSession::now(&accounts, cx);
        s.update(cx, |s, cx| s.follow(session, cx));
    })
    .detach();
    let toasts = stores.toasts.clone();
    cx.subscribe(&stores.prompts, move |s, answered: &PromptAnswered, cx| {
        if answered.kept || s.read(cx).on_page.contains(&answered.of) {
            return;
        }
        let text = cx.l10n().desktop_action_failed();
        toasts.update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn refusal() -> conduit_daemon::RpcError {
        conduit_daemon::protocol::error("server.error", "no")
    }

    /// The words asked for last count, whatever becomes of the ones before them, and are
    /// kept where they are refused.
    #[gpui_kit::test]
    fn the_last_words_are_kept_until_the_server_has_them(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| PromptsStore::new(daemon.rpc()));
        let of = PromptOf::Model("m".into());
        let now = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                let unsaved = s.unsaved(&PromptOf::Model("m".into()));
                unsaved.map(|u| (u.text.clone(), u.refused))
            })
        };
        let save = |text: &str, cx: &mut TestAppContext| {
            let of = of.clone();
            store.update(cx, |s, cx| s.save(of, text.into(), cx));
            cx.run_until_parked();
        };
        let held = daemon.hold::<methods::SettingsSetModelPrompt>();
        daemon.once::<methods::SettingsSetModelPrompt>(Err(refusal()));
        save("Be curt.", cx);
        daemon.once::<methods::SettingsSetModelPrompt>(Err(refusal()));
        save("Be kind.", cx);
        assert_eq!(now(cx), Some(("Be kind.".into(), false)));
        held.release_one();
        cx.run_until_parked();
        assert_eq!(now(cx), Some(("Be kind.".into(), false)));
        held.release();
        cx.run_until_parked();
        assert_eq!(now(cx), Some(("Be kind.".into(), true)));

        // Written, with only its answer lost.
        let mut lost = refusal();
        lost.args.insert("written".into(), "true".into());
        daemon.once::<methods::SettingsSetModelPrompt>(Err(lost));
        save("Be kind.", cx);
        assert_eq!(now(cx), None);
    }
}
