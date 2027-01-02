//! What is saved of the profile: shown from the press on, with the words again where
//! they are refused ([`crate::stores::profile`]).

use super::*;
use crate::stores::profile::{Ended, ProfileAnswered, ProfileRestored};

impl ProfilePane {
    pub(super) fn follow_saves(&self, window: &mut Window, cx: &mut Context<Self>) {
        let store = self.stores.profile.clone();
        cx.observe(&store, |_, _, cx| cx.notify()).detach();
        cx.subscribe_in(
            &store,
            window,
            |this: &mut Self, _, answered: &ProfileAnswered, window, cx| {
                this.answered(answered, window, cx)
            },
        )
        .detach();
        cx.subscribe_in(
            &store,
            window,
            |this: &mut Self, _, _: &ProfileRestored, window, cx| {
                this.show_asked_details(window, cx);
                this.show_asked_variables(window, cx);
            },
        )
        .detach();
        store.update(cx, |s, _| s.on_page = true);
        cx.on_release(move |_, cx| store.update(cx, |s, _| s.on_page = false))
            .detach();
    }

    fn answered(
        &mut self,
        answered: &ProfileAnswered,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if let Ended::Kept(profile) = &answered.ended {
            match &mut self.profile {
                // The rest of it can be from before another change.
                Some(shown) if answered.photo => shown.image = profile.image.clone(),
                _ => self.show((**profile).clone(), window, cx),
            }
            if let Some(picture) = &answered.picture {
                let url = profile.image.clone();
                self.chosen = url.map(|url| (url, picture.clone()));
            }
        }
        // It may be there now or not: the words stay, and Save sends them again, typed
        // back to what it was or not.
        let unknown = matches!(answered.ended, Ended::Unknown);
        let forget = |held: &mut [Option<String>; 4]| {
            for (held, lost) in held.iter_mut().zip(answered.details) {
                held.take_if(|_| unknown && lost);
            }
        };
        forget(&mut self.held);
        // Variables refused say nothing of the details: what was typed back since stays.
        let of_details =
            !matches!(answered.ended, Ended::Refused) || answered.details != [false; 4];
        if !answered.photo && of_details {
            self.fill_details(window, cx);
        }
        forget(&mut self.held);
        let note = match &answered.ended {
            Ended::NotSent => None,
            Ended::Kept(_) if answered.photo || self.stores.profile.read(cx).saving(cx) => None,
            Ended::Kept(_) => Some(ProfileNote::Saved),
            _ if answered.photo => Some(ProfileNote::PhotoFailed),
            Ended::Unknown => Some(ProfileNote::Failed),
            Ended::Refused => answered.tell.then_some(ProfileNote::Failed),
        };
        let failed = [ProfileNote::Failed, ProfileNote::PhotoFailed];
        if note.is_some() && !(self.details_note.as_ref()).is_some_and(|n| failed.contains(n)) {
            self.details_note = note;
        }
        cx.notify();
    }

    /// Takes `profile` for what the server has. The first one fills the page, whichever
    /// answer brings it.
    pub(super) fn show(
        &mut self,
        mut profile: ProfileDto,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.load_failed = false;
        let first = self.profile.is_none();
        match &self.profile {
            // The status has its own Set Status: only the first read fills it, never
            // another change over what is being typed there.
            None => self.fill_status(&profile, window, cx),
            // This one can be from before the status shown.
            Some(shown) => {
                profile.status_emoji = shown.status_emoji.clone();
                profile.status_message = shown.status_message.clone();
            }
        }
        self.profile = Some(profile);
        if first {
            self.show_asked_details(window, cx);
        }
        cx.notify();
    }

    /// Details asked for before this page was there, or before it was known that the same
    /// person is back; refused ones with the line that says so.
    fn show_asked_details(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        // What a lost answer left open stays open.
        let open = self.held.clone().map(|held| held.is_none());
        self.fill_details(window, cx);
        for (held, _) in self.held.iter_mut().zip(open).filter(|(_, open)| *open) {
            *held = None;
        }
        let store = self.stores.profile.read(cx);
        let refused = |i: usize| store.asked(i, cx).is_some_and(|asked| asked.refused);
        if self.profile.is_some() && (0..self.held.len()).any(refused) {
            self.details_note = Some(ProfileNote::Failed);
        }
    }

    /// The details' fields as the server has them, or as they were asked for since. One
    /// that is being typed in keeps the typing.
    pub(super) fn fill_details(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(profile) = &self.profile else {
            return;
        };
        let there = [
            Some(&profile.name),
            profile.bio.as_ref(),
            profile.gender.as_ref(),
            profile.date_of_birth.as_ref(),
        ]
        .map(|value| value.map_or(String::new(), |value| value.trim().to_string()));
        let typed = details(&self.typed(cx));
        let store = self.stores.profile.read(cx);
        let mut shown = there.clone();
        let mut held = there;
        for i in 0..shown.len() {
            if let Some(asked) = store.asked(i, cx) {
                shown[i] = asked.value.clone();
                if !asked.refused {
                    held[i] = asked.value.clone();
                }
            }
        }
        let fills = |i: usize| self.held[i].as_ref() == Some(&typed[i]) && shown[i] != typed[i];
        let mut values = vec![];
        for (i, input) in [(0, &self.name), (1, &self.bio), (3, &self.birth)] {
            if fills(i) {
                values.push((input.clone(), shown[i].clone()));
            }
        }
        // "In my own words", with none typed yet, is being typed in.
        if fills(2) && !(self.gender == "custom" && typed[2].is_empty()) {
            let (choice, custom) = match shown[2].as_str() {
                known @ ("" | "male" | "female") => (known, ""),
                own => ("custom", own),
            };
            values.push((self.custom_gender.clone(), custom.to_string()));
            self.gender = choice.to_string();
        }
        self.held = held.map(Some);
        for (input, value) in values {
            input.update(cx, |s, cx| s.set_value(value, window, cx));
        }
        cx.notify();
    }

    /// Sends the details, with the fields held for saved from now on. With `after`, not
    /// until that says so.
    pub(in crate::views::settings) fn send_details(
        &mut self,
        (edit, asked): (ProfileEdit, Details),
        after: Option<futures::channel::oneshot::Receiver<bool>>,
        cx: &mut Context<Self>,
    ) {
        for (held, asked) in self.held.iter_mut().zip(&asked) {
            if asked.is_some() {
                held.clone_from(asked);
            }
        }
        self.details_note = None;
        self.stores
            .profile
            .update(cx, |s, cx| s.save(edit, asked, after, cx));
        cx.notify();
    }

    /// The photo from a file, the initials, or none.
    pub fn set_photo(&mut self, photo: Photo, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        self.details_note = None;
        self.stores
            .profile
            .update(cx, |s, cx| s.set_photo(photo, cx));
        cx.notify();
    }
}
