//! The account's profile as Settings › Profile saves it (`profile.update`,
//! `profile.setImage`, `profile.removeImage`). What was asked for last is kept here until
//! the server has it, also while Settings is closed: the page shows it from the press on,
//! and has the words again where they are refused.

use std::sync::Arc;

use conduit_daemon::RpcError;
use conduit_protocol::{
    ErrorCode, NoParams, NoticeLevel, ProfileDto, ProfileEdit, ProfileImageEdit, methods,
};
use futures::FutureExt as _;
use futures::channel::oneshot;
use gpui_kit::{App, AsyncApp, Context, Entity, EventEmitter, Image, RenderImage, WeakEntity};

use super::Stores;
use super::accounts::AccountsStore;
use super::composer::DraftsRead;
use super::prompts::AnotherPerson;
use super::rpc::{Rpc, outcome_unknown};
use super::unsaved;
use super::whose::{Sitting, Turn, Whose};
use crate::l10n::ActiveL10n as _;

/// The name, bio, gender and date of birth, those that are asked for.
pub type Details = [Option<String>; 4];

/// The largest picture that is shown before the server has it, as `conduitd` takes it.
const MAX_PHOTO_BYTES: u64 = 32 * 1024 * 1024;

pub struct Asked {
    pub value: String,
    /// The server didn't take it; else it is on its way.
    pub refused: bool,
    number: u64,
    typed_in: Sitting,
}

/// The user variables asked for last.
struct Rows {
    rows: Vec<(String, String)>,
    refused: bool,
    number: u64,
    typed_in: Sitting,
}

pub enum Photo {
    File(String),
    Initials,
    Remove,
}

/// A photo on its way.
#[derive(Clone)]
pub enum Picture {
    Initials,
    /// `None` until it is read, and where it can't be.
    File(Option<Arc<RenderImage>>),
}

pub enum Ended {
    Kept(Box<ProfileDto>),
    Refused,
    /// Nothing says whether the server has it.
    Unknown,
    /// It waited for the user variables, and those were refused.
    NotSent,
}

/// A change was answered.
pub struct ProfileAnswered {
    pub photo: bool,
    /// The chosen picture that the server has now, as it was shown.
    pub picture: Option<Arc<RenderImage>>,
    /// Which of the details it was the last word on.
    pub details: [bool; 4],
    pub ended: Ended,
    /// It is for the page to say, or a toast.
    pub tell: bool,
}

/// What was asked for can be shown again: the same person is known to be back.
pub struct ProfileRestored;

/// The account whose card has the new name before the server does.
struct Renamed {
    account: String,
    shown: String,
    before: Option<String>,
}

pub struct ProfileStore {
    rpc: Rpc,
    accounts: Entity<AccountsStore>,
    details: [Option<Asked>; 4],
    photo: Option<(u64, Picture, Sitting)>,
    rows: Option<Rows>,
    renamed: Option<Renamed>,
    /// The page is there to say what was refused.
    pub on_page: bool,
    /// Settings is on another page than that one.
    pub away: bool,
    last: u64,
    /// Ends once the save before has left.
    queue: Option<oneshot::Receiver<()>>,
    whose: Whose,
    /// How often another person had the account.
    turns: u64,
    /// Something was refused while it wasn't known whether its person is still there.
    untold: bool,
}

impl EventEmitter<ProfileAnswered> for ProfileStore {}
impl EventEmitter<AnotherPerson> for ProfileStore {}
impl EventEmitter<ProfileRestored> for ProfileStore {}

impl ProfileStore {
    pub fn new(rpc: Rpc, accounts: Entity<AccountsStore>, cx: &mut Context<Self>) -> Self {
        cx.observe(&accounts, |s: &mut Self, _, cx| s.follow(cx))
            .detach();
        cx.observe_global::<DraftsRead>(|s: &mut Self, cx| s.follow(cx))
            .detach();
        let mut whose = Whose::new(accounts.clone());
        whose.look(cx);
        Self {
            rpc,
            whose,
            turns: 0,
            untold: false,
            accounts,
            details: Default::default(),
            photo: None,
            rows: None,
            renamed: None,
            on_page: false,
            away: false,
            last: 0,
            queue: None,
        }
    }

    /// What was asked for last of a detail, until the server has it.
    pub fn asked(&self, detail: usize, cx: &App) -> Option<&Asked> {
        (self.details[detail].as_ref()).filter(|asked| asked.typed_in.lasts(cx))
    }

    pub fn photo(&self, cx: &App) -> Option<&Picture> {
        let (_, picture, asked_in) = self.photo.as_ref()?;
        asked_in.lasts(cx).then_some(picture)
    }

    /// The user variables asked for last, until the server has them.
    pub fn rows(&self, cx: &App) -> Option<&Vec<(String, String)>> {
        let rows = self.rows.as_ref().filter(|rows| rows.typed_in.lasts(cx));
        rows.map(|rows| &rows.rows)
    }

    /// Whether [`Self::rows`] were refused.
    pub fn rows_refused(&self, cx: &App) -> bool {
        self.rows(cx).is_some() && self.rows.as_ref().is_some_and(|rows| rows.refused)
    }

    /// Whether details are on their way.
    pub fn saving(&self, cx: &App) -> bool {
        (0..self.details.len()).any(|i| self.asked(i, cx).is_some_and(|asked| !asked.refused))
    }

    /// Saves `edit`, which has `asked` in it, after the saves before it. With `after`, not
    /// until that says so: on a no it isn't sent.
    pub fn save(
        &mut self,
        edit: ProfileEdit,
        asked: Details,
        after: Option<oneshot::Receiver<bool>>,
        cx: &mut Context<Self>,
    ) {
        self.last += 1;
        let number = self.last;
        let typed_in = self.whose.sitting(cx);
        for (detail, value) in self.details.iter_mut().zip(asked) {
            if let Some(value) = value {
                *detail = Some(Asked {
                    value,
                    refused: false,
                    number,
                    typed_in: typed_in.clone(),
                });
            }
        }
        self.show_name(cx);
        cx.notify();
        // The save before, where it still has to leave.
        let before = (self.queue.take())
            .and_then(|mut left| matches!(left.try_recv(), Ok(None)).then_some(left));
        let turns = self.turns;
        let rpc = self.rpc.clone();
        let (sent, left) = oneshot::channel::<()>();
        let call = if before.is_none() && after.is_none() {
            let call = rpc.call::<methods::ProfileUpdate>(&edit);
            async move { Some(call.await) }.boxed()
        } else {
            self.queue = Some(left);
            async move {
                if let Some(before) = before {
                    let _ = before.await;
                }
                if let Some(after) = after
                    && !after.await.unwrap_or(false)
                {
                    return None;
                }
                let call = rpc.call::<methods::ProfileUpdate>(&edit);
                drop(sent);
                Some(call.await)
            }
            .boxed()
        };
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let answer = call.await;
            let _ = this.update(cx, |s, cx| {
                s.details_answered(number, turns, answer, cx);
            });
        })
        .detach();
    }

    fn details_answered(
        &mut self,
        number: u64,
        turns: u64,
        answer: Option<Result<ProfileDto, RpcError>>,
        cx: &mut Context<Self>,
    ) {
        let (ended, tell) = ended(answer);
        let last = (self.details.each_ref())
            .map(|detail| detail.as_ref().is_some_and(|asked| asked.number == number));
        // Another person's by now.
        if turns != self.turns && !last.contains(&true) {
            return;
        }
        let theirs = (self.details.iter().flatten())
            .any(|asked| asked.number == number && asked.typed_in.lasts(cx));
        for (detail, _) in self.details.iter_mut().zip(last).filter(|(_, last)| *last) {
            match ended {
                Ended::Kept(_) => *detail = None,
                _ => {
                    if let Some(asked) = detail {
                        asked.refused = true;
                    }
                }
            }
        }
        if let (Ended::Kept(profile), Some(renamed)) = (&ended, &mut self.renamed) {
            renamed.before = Some(profile.name.clone());
        }
        self.show_name(cx);
        // Where a newer save has its words, that one says how it ends.
        self.untold |= tell && !theirs && last.contains(&true);
        let tell = tell && theirs;
        self.answered(None, last, ended, tell, cx);
    }

    pub fn set_photo(&mut self, photo: Photo, cx: &mut Context<Self>) {
        self.last += 1;
        let number = self.last;
        let edit = |path: Option<String>| ProfileImageEdit {
            initials: path.is_none(),
            path,
        };
        let (call, picture) = match &photo {
            Photo::Remove => (
                (self.rpc.call::<methods::ProfileRemoveImage>(&NoParams)).boxed(),
                Picture::Initials,
            ),
            Photo::Initials => (
                (self.rpc.call::<methods::ProfileSetImage>(&edit(None))).boxed(),
                Picture::Initials,
            ),
            Photo::File(path) => (
                (self.rpc)
                    .call::<methods::ProfileSetImage>(&edit(Some(path.clone())))
                    .boxed(),
                Picture::File(None),
            ),
        };
        let asked_in = self.whose.sitting(cx);
        self.photo = Some((number, picture, asked_in));
        cx.notify();
        if let Photo::File(path) = photo {
            let renderer = cx.svg_renderer();
            let read = cx
                .background_executor()
                .spawn(async move { read_photo(&path, renderer) });
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let picture = read.await;
                let _ = this.update(cx, |s, cx| {
                    if let Some((_, shown, _)) = s.photo.as_mut().filter(|(n, ..)| *n == number) {
                        *shown = Picture::File(picture);
                        cx.notify();
                    }
                });
            })
            .detach();
        }
        let turns = self.turns;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let answer = call.await;
            let _ = this.update(cx, |s, cx| {
                let (ended, tell) = ended(Some(answer));
                let last = s.photo.take_if(|(n, ..)| *n == number);
                if turns != s.turns && last.is_none() {
                    return;
                }
                let tell = tell && last.as_ref().is_some_and(|(.., by)| by.lasts(cx));
                if last.is_some() || matches!(ended, Ended::Kept(_)) {
                    let picture = match last {
                        Some((_, Picture::File(picture), _)) => picture,
                        _ => None,
                    };
                    s.answered(Some(picture), [false; 4], ended, tell, cx);
                }
            });
        })
        .detach();
    }

    /// User variables are on their way. Their number.
    pub fn ask_rows(&mut self, rows: Vec<(String, String)>, cx: &App) -> u64 {
        self.last += 1;
        self.rows = Some(Rows {
            rows,
            refused: false,
            number: self.last,
            typed_in: self.whose.sitting(cx),
        });
        self.last
    }

    /// The page says what became of those asked for as `number`. Refused ones are kept for
    /// the next page all the same.
    pub fn rows_shown(&mut self, number: u64, refused: bool) {
        let ours = self.rows.take_if(|rows| rows.number == number);
        self.rows = (ours.filter(|_| refused))
            .map(|rows| Rows { refused, ..rows })
            .or(self.rows.take());
    }

    /// Refused ones that are wanted no more.
    pub fn let_go_rows(&mut self) {
        self.rows.take_if(|rows| rows.refused);
    }

    /// Those of a save whose page is gone, or not in view: kept for when there is one where
    /// they weren't taken.
    pub fn rows_answered(&mut self, number: u64, error: Option<&RpcError>, cx: &mut Context<Self>) {
        let Some(rows) = self.rows.as_mut().filter(|rows| rows.number == number) else {
            return;
        };
        let Some(e) = error else {
            self.rows = None;
            return;
        };
        rows.refused = true;
        let tell = e.code != ErrorCode::SessionExpired;
        let theirs = rows.typed_in.lasts(cx);
        self.untold |= tell && !theirs;
        let tell = tell && theirs;
        self.answered(None, [false; 4], Ended::Refused, tell, cx);
    }

    fn answered(
        &mut self,
        photo: Option<Option<Arc<RenderImage>>>,
        details: [bool; 4],
        ended: Ended,
        tell: bool,
        cx: &mut Context<Self>,
    ) {
        if let Ended::Kept(_) = ended {
            // The sidebar's and Settings' account cards follow.
            self.accounts.update(cx, |a, cx| a.refresh(cx));
        }
        cx.emit(ProfileAnswered {
            photo: photo.is_some(),
            picture: photo.flatten(),
            details,
            ended,
            tell,
        });
        cx.notify();
    }

    /// A detail that was refused and is wanted no more.
    pub fn let_go(&mut self, detail: usize) {
        self.details[detail].take_if(|asked| asked.refused);
    }

    /// The account's card has the name on its way, and the one before again where that
    /// was refused.
    fn show_name(&mut self, cx: &mut Context<Self>) {
        let to = (self.asked(0, cx))
            .filter(|asked| !asked.refused)
            .map(|asked| asked.value.clone());
        if to.is_none() && self.renamed.is_none() {
            return;
        }
        let renamed = &mut self.renamed;
        self.accounts.update(cx, |accounts, cx| {
            let Some(list) = &mut accounts.list else {
                return;
            };
            let Some(id) = list.active_account_id.clone() else {
                return;
            };
            let account = list.accounts.iter_mut().find(|account| account.id == id);
            let Some(user) = account.and_then(|account| account.user.as_mut()) else {
                return;
            };
            let there = user.name.clone();
            let ours =
                (renamed.take()).filter(|r| r.account == id && Some(&r.shown) == there.as_ref());
            user.name = match to {
                Some(to) => {
                    *renamed = Some(Renamed {
                        account: id,
                        shown: to.clone(),
                        before: ours.map_or(there.clone(), |ours| ours.before),
                    });
                    Some(to)
                }
                None => ours.map_or(there.clone(), |ours| ours.before),
            };
            if user.name != there {
                cx.notify();
            }
        });
    }

    /// The words go with another person, and stay with the same one ([`Whose`]).
    fn follow(&mut self, cx: &mut Context<Self>) {
        match self.whose.look(cx) {
            Turn::Unsure => {}
            Turn::Same => {
                let now = self.whose.sitting(cx);
                let whose = &self.whose;
                for detail in &mut self.details {
                    detail.take_if(|asked| !whose.typed(&asked.typed_in, cx));
                }
                self.photo
                    .take_if(|(.., asked_in)| !whose.typed(asked_in, cx));
                self.rows.take_if(|rows| !whose.typed(&rows.typed_in, cx));
                let details = self.details.iter_mut().flatten().map(|it| &mut it.typed_in);
                let photo = self.photo.iter_mut().map(|(.., asked_in)| asked_in);
                let rows = self.rows.iter_mut().map(|rows| &mut rows.typed_in);
                let mut hidden = false;
                for typed_in in details.chain(photo).chain(rows) {
                    hidden |= !typed_in.lasts(cx);
                    *typed_in = now.clone();
                }
                self.show_name(cx);
                if hidden {
                    cx.emit(ProfileRestored);
                    cx.notify();
                }
                let refused = self.details.iter().flatten().any(|asked| asked.refused)
                    || self.rows.as_ref().is_some_and(|rows| rows.refused);
                if std::mem::take(&mut self.untold) && refused {
                    self.answered(None, [false; 4], Ended::Refused, true, cx);
                }
            }
            Turn::Another => {
                self.turns += 1;
                self.untold = false;
                for detail in &mut self.details {
                    detail.take_if(|asked| !asked.typed_in.lasts(cx));
                }
                self.photo.take_if(|(.., asked_in)| !asked_in.lasts(cx));
                self.rows.take_if(|rows| !rows.typed_in.lasts(cx));
                self.renamed = None;
                self.show_name(cx);
                cx.emit(AnotherPerson);
                cx.notify();
            }
        }
    }
}

/// How a change ended, and whether to say so to this account.
fn ended(answer: Option<Result<ProfileDto, RpcError>>) -> (Ended, bool) {
    match answer {
        None => (Ended::NotSent, false),
        Some(Ok(profile)) => (Ended::Kept(Box::new(profile)), false),
        Some(Err(e)) => {
            log::warn!("profile: {}", e.code.as_str());
            let ended = if outcome_unknown(&e) {
                Ended::Unknown
            } else {
                Ended::Refused
            };
            (ended, e.code != ErrorCode::SessionExpired)
        }
    }
}

/// The picture at `path` as the page draws it, or none where only the daemon can read it.
fn read_photo(path: &str, renderer: gpui_kit::SvgRenderer) -> Option<Arc<RenderImage>> {
    use gpui_kit::ImageFormat as To;
    use image::ImageFormat as From;

    if std::fs::metadata(path).ok()?.len() > MAX_PHOTO_BYTES {
        return None;
    }
    let bytes = std::fs::read(path).ok()?;
    let format = match image::guess_format(&bytes).ok()? {
        From::Png => To::Png,
        From::Jpeg => To::Jpeg,
        From::Gif => To::Gif,
        From::WebP => To::Webp,
        From::Bmp => To::Bmp,
        From::Tiff => To::Tiff,
        _ => return None,
    };
    if super::media::too_many_pixels(&bytes) {
        return None;
    }
    let tile = super::media::decode_tile(&Image::from_bytes(format, bytes), renderer);
    tile.ok().map(|tile| tile.render)
}

/// Says a refusal that no page does. Quit asks about what was refused.
pub fn wire(stores: &Stores, cx: &mut App) {
    let (holds, forgets) = (stores.profile.clone(), stores.profile.clone());
    let refused = move |cx: &App| {
        let store = holds.read(cx);
        store.details.iter().flatten().any(|asked| asked.refused)
            || store.rows.as_ref().is_some_and(|rows| rows.refused)
    };
    let forgets = move |cx: &mut App| {
        forgets.update(cx, |p, _| {
            (0..p.details.len()).for_each(|detail| p.let_go(detail));
            p.let_go_rows();
        })
    };
    unsaved::asks_in_open_web_ui("refused-profile", &stores.accounts, refused, forgets, cx);
    let toasts = stores.toasts.clone();
    cx.subscribe(&stores.profile, move |s, answered: &ProfileAnswered, cx| {
        let store = s.read(cx);
        if !answered.tell || (store.on_page && !store.away) {
            return;
        }
        let (about, text) = match answered.photo {
            true => ("profile-photo", cx.l10n().avatar_upload_failed()),
            false => (
                "profile-words",
                cx.l10n().words_not_saved(&cx.l10n().profile_title()),
            ),
        };
        // The variables and the details of one save can both be refused.
        toasts.update(cx, |t, cx| {
            t.show_about(NoticeLevel::Error, about, text, cx)
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::AccountList;
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    /// A refusal that came while it wasn't known who has the account is told once it is,
    /// to the same person. What was typed meanwhile, in a sign-in that is over by then, can
    /// be another's.
    #[gpui_kit::test]
    fn a_refusal_waits_until_its_person_is_known(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
        let of = |word: &str| AccountList {
            in_charge: word.into(),
            ..list(vec![account("a", "Avery", true, true)])
        };
        let sign_in = |word: &str, cx: &mut TestAppContext| {
            daemon.returns::<methods::AccountsList>(of(word));
            accounts.update(cx, |a, cx| a.adopt(of(word), cx));
            cx.run_until_parked();
        };
        let read = |word: &'static str, cx: &mut TestAppContext| {
            let rpc = daemon.rpc();
            cx.update(|cx| {
                DraftsRead::signed_in("a", word, cx);
                cx.spawn(async move |cx| DraftsRead::say("a", word, "averys", &rpc, cx).await)
            })
            .detach();
            cx.run_until_parked();
        };
        sign_in("one", cx);
        let store = cx.new(|cx| ProfileStore::new(daemon.rpc(), accounts.clone(), cx));
        let told = std::rc::Rc::new(std::cell::Cell::new(0));
        cx.update(|cx| {
            let told = told.clone();
            cx.subscribe(&store, move |_, answered: &ProfileAnswered, _| {
                told.set(told.get() + usize::from(answered.tell));
            })
            .detach();
        });
        let save = |detail: usize, cx: &mut TestAppContext| {
            daemon.once::<methods::ProfileUpdate>(Err(RpcError::new(ErrorCode::ServerError)));
            let mut asked = Details::default();
            asked[detail] = Some("New".into());
            store.update(cx, |s, cx| s.save(ProfileEdit::default(), asked, None, cx));
            cx.run_until_parked();
        };
        let refused = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, cx| {
                [0, 1].map(|i| s.asked(i, cx).map(|a| a.refused))
            })
        };
        read("one", cx);
        let held = daemon.hold::<methods::ProfileUpdate>();
        save(0, cx);
        sign_in("two", cx);
        held.release();
        cx.run_until_parked();
        assert_eq!((refused(cx), told.get()), ([None, None], 0));
        save(1, cx);
        assert_eq!((refused(cx), told.get()), ([None, Some(true)], 1));
        sign_in("three", cx);
        read("three", cx);
        assert_eq!((refused(cx), told.get()), ([Some(true), None], 2));
    }

    /// A save that a newer one of the same detail has replaced says nothing, nor later.
    #[gpui_kit::test]
    fn a_refusal_is_told_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
        let sign_in = |cx: &mut TestAppContext| {
            let now = list(vec![account("a", "Avery", true, true)]);
            accounts.update(cx, |a, cx| a.adopt(now, cx));
            cx.run_until_parked();
        };
        sign_in(cx);
        let store = cx.new(|cx| ProfileStore::new(daemon.rpc(), accounts.clone(), cx));
        let told = std::rc::Rc::new(std::cell::Cell::new(0));
        cx.update(|cx| {
            let told = told.clone();
            cx.subscribe(&store, move |_, answered: &ProfileAnswered, _| {
                told.set(told.get() + usize::from(answered.tell));
            })
            .detach();
        });
        let held = daemon.hold::<methods::ProfileUpdate>();
        for name in ["One", "Two"] {
            daemon.once::<methods::ProfileUpdate>(Err(RpcError::new(ErrorCode::ServerError)));
            let asked = [Some(name.into()), None, None, None];
            store.update(cx, |s, cx| s.save(ProfileEdit::default(), asked, None, cx));
            cx.run_until_parked();
        }
        held.release();
        cx.run_until_parked();
        assert_eq!(told.get(), 1);
        sign_in(cx);
        store.update(cx, |s, cx| s.follow(cx));
        cx.run_until_parked();
        assert_eq!(told.get(), 1);
    }
}
