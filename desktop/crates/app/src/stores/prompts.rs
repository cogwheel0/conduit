//! The system prompts saved in Settings, one's own and the models', until their server
//! has them (`settings.setAccount`, `settings.setModelPrompt`). The words asked for last
//! are kept here, also while Settings is closed: its pages start from them, and have
//! them again where the server refuses.

use std::collections::{HashMap, HashSet};

use conduit_protocol::{AccountSettingsPatch, ModelPromptEdit, NoticeLevel, methods};
use futures::FutureExt as _;
use gpui_kit::{App, AsyncApp, Context, Entity, EventEmitter, WeakEntity};

use super::Stores;
use super::accounts::AccountsStore;
use super::composer::DraftsRead;
use super::rpc::{Rpc, was_written};
use super::unsaved;
use super::whose::{Sitting, Turn, Whose};
use crate::l10n::ActiveL10n as _;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum PromptOf {
    Own,
    Model(String),
}

#[derive(Clone)]
pub struct Unsaved {
    pub text: String,
    /// The server didn't take it; else it is on its way.
    pub refused: bool,
    number: u64,
    /// What its page calls it.
    title: String,
    /// Refused while it wasn't known whether its person is still there.
    untold: bool,
    typed_in: Sitting,
}

/// The newest save of a prompt was answered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PromptAnswered {
    pub of: PromptOf,
    pub kept: bool,
    /// What its page calls it.
    pub title: String,
    /// It is known that the person who asked is still there.
    pub theirs: bool,
}

/// Another person has the account: what a page shows of the last one's goes.
pub struct AnotherPerson;

pub struct PromptsStore {
    rpc: Rpc,
    unsaved: HashMap<PromptOf, Unsaved>,
    /// Those a page would say the refusal of itself.
    pub on_page: HashSet<PromptOf>,
    /// Whether Settings is on another page than that of one's own prompt, and than the
    /// models'. They are kept, with nobody to see what they say.
    pub away: [bool; 2],
    last: u64,
    whose: Whose,
}

impl EventEmitter<PromptAnswered> for PromptsStore {}
impl EventEmitter<AnotherPerson> for PromptsStore {}

impl PromptsStore {
    pub fn new(rpc: Rpc, accounts: Entity<AccountsStore>, cx: &mut Context<Self>) -> Self {
        cx.observe(&accounts, |s: &mut Self, _, cx| s.follow(cx))
            .detach();
        cx.observe_global::<DraftsRead>(|s: &mut Self, cx| s.follow(cx))
            .detach();
        let mut whose = Whose::new(accounts);
        whose.look(cx);
        Self {
            rpc,
            unsaved: HashMap::new(),
            on_page: HashSet::new(),
            away: [false; 2],
            last: 0,
            whose,
        }
    }

    /// The words asked for last, until the server has them.
    pub fn unsaved(&self, of: &PromptOf, cx: &App) -> Option<&Unsaved> {
        self.unsaved.get(of).filter(|u| u.typed_in.lasts(cx))
    }

    /// Whether a page that can be seen says what becomes of it.
    fn says(&self, of: &PromptOf) -> bool {
        let [own, models] = self.away;
        let away = if *of == PromptOf::Own { own } else { models };
        self.on_page.contains(of) && !away
    }

    /// A model whose words were refused, for its page to show again.
    pub fn refused_on_page(&self, cx: &App) -> Option<String> {
        self.on_page.iter().find_map(|of| match of {
            PromptOf::Model(id) => self.unsaved(of, cx)?.refused.then(|| id.clone()),
            PromptOf::Own => None,
        })
    }

    /// Saves `text` as the prompt that its page calls `title`. The daemon sends one save of a prompt after the other.
    pub fn save(&mut self, of: PromptOf, title: String, text: String, cx: &mut Context<Self>) {
        self.last += 1;
        let number = self.last;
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
            title: title.clone(),
            untold: false,
            typed_in: self.whose.sitting(cx),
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
                unsaved.refused = !kept;
                if kept {
                    s.unsaved.remove(&of);
                }
                let theirs = s.unsaved.get_mut(&of).is_none_or(|u| {
                    u.untold = !u.typed_in.lasts(cx);
                    !u.untold
                });
                cx.emit(PromptAnswered {
                    of,
                    kept,
                    title,
                    theirs,
                });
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

    /// The words go with another person, and stay with the same one ([`Whose`]).
    fn follow(&mut self, cx: &mut Context<Self>) {
        match self.whose.look(cx) {
            Turn::Unsure => {}
            Turn::Same => {
                let now = self.whose.sitting(cx);
                let whose = &self.whose;
                self.unsaved.retain(|_, u| whose.typed(&u.typed_in, cx));
                for (of, unsaved) in &mut self.unsaved {
                    unsaved.typed_in = now.clone();
                    if std::mem::take(&mut unsaved.untold) {
                        cx.emit(PromptAnswered {
                            of: of.clone(),
                            kept: false,
                            title: unsaved.title.clone(),
                            theirs: true,
                        });
                    }
                }
            }
            Turn::Another => {
                self.unsaved.retain(|_, u| u.typed_in.lasts(cx));
                cx.emit(AnotherPerson);
            }
        }
        if !self.unsaved.is_empty() || !self.on_page.is_empty() {
            cx.notify();
        }
    }
}

/// Says a refusal that no page does. Quit asks about what was refused.
pub fn wire(stores: &Stores, cx: &mut App) {
    let (holds, forgets) = (stores.prompts.clone(), stores.prompts.clone());
    unsaved::asks_in_open_web_ui(
        "refused-prompts",
        &stores.accounts,
        move |cx| holds.read(cx).unsaved.values().any(|u| u.refused),
        move |cx| forgets.update(cx, |p, _| p.unsaved.retain(|_, u| !u.refused)),
        cx,
    );
    let toasts = stores.toasts.clone();
    cx.subscribe(&stores.prompts, move |s, answered: &PromptAnswered, cx| {
        if answered.kept || !answered.theirs || s.read(cx).says(&answered.of) {
            return;
        }
        let text = cx.l10n().words_not_saved(&answered.title);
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
        let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
        let store = cx.new(|cx| PromptsStore::new(daemon.rpc(), accounts, cx));
        let of = PromptOf::Model("m".into());
        let now = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, cx| {
                let unsaved = s.unsaved(&PromptOf::Model("m".into()), cx);
                unsaved.map(|u| (u.text.clone(), u.refused))
            })
        };
        let save = |text: &str, cx: &mut TestAppContext| {
            let of = of.clone();
            store.update(cx, |s, cx| {
                s.save(of, "m System Prompt".into(), text.into(), cx)
            });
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

    /// Refused words are there again after a new conduitd and for a sign-in that ran out,
    /// and go with the account.
    #[gpui_kit::test]
    fn refused_words_last_as_long_as_their_person(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};

        let daemon = FakeDaemon::new();
        let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
        let adopt = |id: &str, name: &str, signed_in: bool, cx: &mut TestAppContext| {
            let now = list(vec![account(id, name, true, signed_in)]);
            accounts.update(cx, |a, cx| a.adopt(now, cx));
            cx.run_until_parked();
        };
        adopt("a", "Avery", true, cx);
        let store = cx.new(|cx| PromptsStore::new(daemon.rpc(), accounts.clone(), cx));
        let words = |cx: &mut TestAppContext| {
            let unsaved = store.read_with(cx, |s, cx| s.unsaved(&PromptOf::Own, cx).cloned());
            unsaved.map(|u| (u.text, u.refused))
        };
        let refused = Some(("Be curt.".to_string(), true));
        let held = daemon.hold::<methods::SettingsSetAccount>();
        daemon.once::<methods::SettingsSetAccount>(Err(refusal()));
        store.update(cx, |s, cx| {
            s.save(PromptOf::Own, "System Prompt".into(), "Be curt.".into(), cx)
        });
        cx.run_until_parked();
        accounts.update(cx, |a, cx| {
            a.on_daemon(None);
            a.reset(cx);
        });
        held.release();
        adopt("a", "Avery", true, cx);
        assert_eq!(words(cx), refused, "a new conduitd");
        adopt("a", "Avery", false, cx);
        adopt("a", "Avery", true, cx);
        assert_eq!(words(cx), refused, "signed in again");
        adopt("b", "Blake", true, cx);
        adopt("a", "Avery", true, cx);
        assert_eq!(words(cx), None, "another account since");
    }

    /// A refusal that came while it wasn't known who has the account is told once it is,
    /// to the same person. What was typed meanwhile, in a sign-in that is over by then, can
    /// be another's.
    #[gpui_kit::test]
    fn a_refusal_waits_until_its_person_is_known(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};

        let daemon = FakeDaemon::new();
        let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
        let of = |word: &str| conduit_protocol::AccountList {
            in_charge: word.into(),
            ..list(vec![account("a", "Avery", true, true)])
        };
        let sign_in = |word: &str, cx: &mut TestAppContext| {
            accounts.update(cx, |a, cx| a.adopt(of(word), cx));
            cx.run_until_parked();
        };
        let read = |word: &'static str, cx: &mut TestAppContext| {
            daemon.returns::<methods::AccountsList>(of(word));
            let rpc = daemon.rpc();
            cx.update(|cx| {
                DraftsRead::signed_in("a", word, cx);
                cx.spawn(async move |cx| DraftsRead::say("a", word, "averys", &rpc, cx).await)
            })
            .detach();
            cx.run_until_parked();
        };
        sign_in("one", cx);
        let store = cx.new(|cx| PromptsStore::new(daemon.rpc(), accounts.clone(), cx));
        let told = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        cx.update(|cx| {
            let told = told.clone();
            cx.subscribe(&store, move |_, answered: &PromptAnswered, _| {
                told.borrow_mut()
                    .push((answered.title.clone(), answered.theirs));
            })
            .detach();
        });
        let save = |of: PromptOf, title: &str, cx: &mut TestAppContext| {
            let title = title.to_string();
            store.update(cx, |s, cx| s.save(of, title, "Be curt.".into(), cx));
            cx.run_until_parked();
        };
        let model = PromptOf::Model("m".into());
        let refused = |of: &PromptOf, cx: &mut TestAppContext| {
            store.read_with(cx, |s, cx| s.unsaved(of, cx).map(|u| u.refused))
        };
        read("one", cx);
        let held = daemon.hold::<methods::SettingsSetAccount>();
        daemon.once::<methods::SettingsSetAccount>(Err(refusal()));
        save(PromptOf::Own, "own", cx);
        sign_in("two", cx);
        held.release();
        cx.run_until_parked();
        assert_eq!(refused(&PromptOf::Own, cx), None);
        daemon.once::<methods::SettingsSetModelPrompt>(Err(refusal()));
        save(model.clone(), "model", cx);
        assert_eq!(refused(&model, cx), Some(true));

        sign_in("three", cx);
        read("three", cx);
        assert_eq!(refused(&PromptOf::Own, cx), Some(true));
        assert_eq!(refused(&model, cx), None);
        let own = |theirs| ("own".to_string(), theirs);
        let all = [own(false), ("model".to_string(), true), own(true)];
        assert_eq!(*told.borrow(), all);
    }

    /// What was typed while no list said who is signed in waits for the same person alone.
    #[gpui_kit::test]
    fn words_of_an_unknown_sign_in_wait_for_the_same_person(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};

        for (next, kept) in [
            (&["one"][..], true),
            (&["two"][..], false),
            (&["two", "averys"][..], true),
            (&["two", "blakes"][..], false),
            (&["two", "three", "averys"][..], false),
        ] {
            let daemon = FakeDaemon::new();
            let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
            let word = std::cell::RefCell::new("");
            // A list with the sign-in, or the stored drafts of whoever that is.
            let step = |now: &'static str, cx: &mut TestAppContext| {
                let drafts = ["averys", "blakes"].contains(&now);
                if !drafts {
                    word.replace(now);
                }
                let word = *word.borrow();
                let list = conduit_protocol::AccountList {
                    in_charge: word.into(),
                    ..list(vec![account("a", "Avery", true, true)])
                };
                if drafts {
                    daemon.returns::<methods::AccountsList>(list);
                    let rpc = daemon.rpc();
                    cx.spawn(async move |mut cx| {
                        DraftsRead::say("a", word, now, &rpc, &mut cx).await
                    })
                    .detach();
                } else {
                    cx.update(|cx| DraftsRead::signed_in("a", word, cx));
                    accounts.update(cx, |a, cx| a.adopt(list, cx));
                }
                cx.run_until_parked();
            };
            cx.update(|cx| cx.set_global(DraftsRead::default()));
            step("one", cx);
            let store = cx.new(|cx| PromptsStore::new(daemon.rpc(), accounts.clone(), cx));
            step("averys", cx);
            accounts.update(cx, |a, cx| {
                a.on_daemon(None);
                a.reset(cx);
            });
            daemon.once::<methods::SettingsSetAccount>(Err(refusal()));
            store.update(cx, |s, cx| {
                s.save(PromptOf::Own, "own".into(), "Be curt.".into(), cx)
            });
            cx.run_until_parked();
            let there = |cx: &mut TestAppContext| {
                store.read_with(cx, |s, cx| s.unsaved(&PromptOf::Own, cx).is_some())
            };
            assert!(there(cx), "nobody else is known yet");
            for now in next {
                step(now, cx);
            }
            assert_eq!(there(cx), kept, "{next:?}");
        }
    }
}
