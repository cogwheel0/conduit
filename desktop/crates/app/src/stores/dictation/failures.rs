//! A saved recording's failure as the daemon keeps it
//! (`RecordingDto.failure`): a transcription that failed says so above the
//! composer, in this window after it was closed and opened again and in
//! another one, until the recording is transcribed or discarded. A notice
//! the window raised itself stays the window's.

use conduit_daemon::RpcError;
use conduit_daemon::protocol::{codes, error};
use conduit_protocol::{
    RecordingDto, RecordingFailure, RecordingFailureRef, RecordingTarget, methods,
};
use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::{DictationStore, EndReason, InputError, Notice, SessionError, SessionEvent};
use crate::stores::rpc::{Rpc, file_needs_https};

/// The failure the daemon keeps of recording `id` of `draft` now. Asked as this
/// Mac's recognizer begins: this window may not have listed one that another
/// window, or its own last try, left since.
pub(super) async fn noted_now(rpc: &Rpc, draft: &RecordingTarget, id: &str) -> Option<i64> {
    match rpc.call::<methods::RecordingsList>(draft).await {
        Ok(list) => {
            let mut saved = list.recordings.into_iter();
            saved.find(|r| r.id == id)?.failure_noted
        }
        Err(e) => {
            log::warn!("recordings.list: {e}");
            None
        }
    }
}

/// What went wrong on this side of the daemon.
pub(super) fn other(e: impl ToString) -> RpcError {
    error(codes::INTERNAL, e.to_string())
}

impl Notice {
    /// Recording `id`, if it was kept, was not transcribed for `e`.
    pub(super) fn not_transcribed(id: Option<String>, e: &RpcError) -> Self {
        Self::failed(id, file_needs_https(e))
    }

    fn failed(id: Option<String>, needs_https: bool) -> Self {
        match needs_https {
            true => Self::NeedsHttps(id),
            false => Self::TranscriptionFailed(id),
        }
    }

    /// The saved recording that was not transcribed.
    pub(super) fn failed_recording(&self) -> Option<&str> {
        match self {
            Self::TranscriptionFailed(id) | Self::NeedsHttps(id) => id.as_deref(),
            _ => None,
        }
    }

    /// Whether it goes once a recording is discarded.
    pub(super) fn of_a_saved_recording(&self) -> bool {
        matches!(
            self,
            Self::TranscriptionFailed(_) | Self::NeedsHttps(_) | Self::DiscardFailed
        )
    }
}

impl DictationStore {
    /// Recording `id` was transcribed by this Mac's recognizer, of which the
    /// daemon heard nothing: the failure `noted` when that began is over.
    /// This window no longer says it, whatever the daemon answers.
    pub(super) fn transcribed_here(
        &mut self,
        id: &str,
        noted: Option<i64>,
        cx: &mut Context<Self>,
    ) {
        self.dismissed_failures.insert(id.to_string());
        let Some(noted) = noted else { return };
        let of = self.reference(id);
        let call = self
            .rpc
            .call::<methods::RecordingsClearFailure>(&RecordingFailureRef {
                id: of.id,
                chat_id: of.chat_id,
                folder_id: of.folder_id,
                noted,
                open_chat: false,
            });
        let (id, target) = (id.to_string(), self.target.clone());
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let answer = call.await;
            let _ = this.update(cx, |s, cx| match answer {
                Ok(list) if s.target.same_draft(&target) => {
                    // What the daemon lists now counts: it may be a failure
                    // noted since, by another window.
                    s.dismissed_failures.remove(&id);
                    s._list = None;
                    s.adopt_recordings(list.recordings);
                    cx.notify();
                }
                Ok(_) => {}
                Err(e) => log::warn!("recordings.clearFailure: {e}"),
            });
        })
        .detach();
    }

    /// Whether the notice is of a failure in the daemon's list, not the window's own.
    fn says_the_daemons(&self) -> bool {
        self.daemon_failure.as_ref().is_some_and(|id| {
            let said = self.notice.as_ref().and_then(Notice::failed_recording);
            said == Some(id)
        })
    }

    /// The draft's recordings as the daemon lists them. The notice says
    /// the failed transcription the daemon noted last, unless the window
    /// has one of its own.
    pub(super) fn adopt_recordings(&mut self, recordings: Vec<RecordingDto>) {
        self.recordings = recordings;
        let failed = |r: &&RecordingDto| r.failure == Some(RecordingFailure::Transcription);
        // Dismissed until the daemon clears it.
        let kept = &self.recordings;
        self.dismissed_failures
            .retain(|id| kept.iter().filter(failed).any(|r| r.id == *id));
        // The daemon's notice follows its list; the window's own stands.
        if !self.says_the_daemons() && (self.notice.is_some() || self.busy.is_some()) {
            return;
        }
        let newest = self
            .recordings
            .iter()
            .filter(failed)
            .filter(|r| !self.dismissed_failures.contains(&r.id))
            .max_by_key(|r| (r.failure_noted, r.created_at));
        let notice = newest.map(|r| Notice::failed(Some(r.id.clone()), r.failure_needs_https));
        self.daemon_failure = newest.map(|r| r.id.clone());
        self.notice = notice;
    }
}

impl DictationStore {
    /// [`Self::ended`]. Where the microphone went, what was said before is used as after a
    /// Stop, and that it went is said. Nothing said, or in a call, whose next turn would
    /// hear nothing: that is a failure.
    pub(super) fn over(
        &mut self,
        generation: u64,
        reason: EndReason,
        text: String,
        heard: bool,
        pcm: Option<Vec<u8>>,
        cx: &mut Context<Self>,
    ) {
        // Another draft is shown by now: the recording stays with its own, and nothing is
        // said here.
        if self.active.as_ref().is_some_and(|active| active.keep) {
            return self.ended(generation, reason, text, heard, pcm, cx);
        }
        let lost = reason == EndReason::InputLost;
        if lost && (self.call || !heard) {
            let error = InputError::Unavailable("the microphone went".into());
            let failed = SessionEvent::Failed(SessionError::Input(error));
            return self.on_event(generation, failed, cx);
        }
        // An older recording's failure is said again later.
        if lost && self.says_the_daemons() {
            self.notice = None;
        }
        self.ended(generation, reason, text, heard, pcm, cx);
        if lost {
            self.notice.get_or_insert(Notice::MicrophoneDenied);
            cx.notify();
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{RecordingList, methods};
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::super::tests::{chat, recording};
    use super::super::{Active, DictationEvent, Phase};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn list(recordings: Vec<RecordingDto>) -> RecordingList {
        RecordingList {
            stored: true,
            recordings,
        }
    }

    /// Failed, its failure the `noted`-th the daemon noted. The later a
    /// failure was noted here, the earlier the recording was made.
    fn failed(id: &str, noted: i64) -> RecordingDto {
        RecordingDto {
            created_at: 100 - noted,
            failure: Some(RecordingFailure::Transcription),
            failure_noted: Some(noted),
            ..recording(id)
        }
    }

    fn opened(daemon: &FakeDaemon, cx: &mut TestAppContext) -> gpui_kit::Entity<DictationStore> {
        let store = cx.new(|_| DictationStore::new(daemon.rpc(), None));
        store.update(cx, |s, cx| s.set_target(chat("c1"), cx));
        cx.run_until_parked();
        store
    }

    fn reread(store: &gpui_kit::Entity<DictationStore>, cx: &mut TestAppContext) {
        store.update(cx, |s, cx| s.refresh_recordings(cx));
        cx.run_until_parked();
    }

    fn notice(store: &gpui_kit::Entity<DictationStore>, cx: &mut TestAppContext) -> Option<Notice> {
        store.read_with(cx, |s, _| s.notice.clone())
    }

    /// A window opened on a draft whose recording failed to transcribe
    /// says so, naming the newest such recording; once the daemon clears
    /// it (transcribed elsewhere), the notice goes.
    #[gpui_kit::test]
    fn a_failure_the_daemon_keeps_is_said_until_it_clears(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![
            failed("a", 1),
            failed("b", 2),
            recording("c"),
        ]));
        let store = opened(&daemon, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("b".into())))
        );
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1), recording("c")]));
        reread(&store, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a"), recording("c")]));
        reread(&store, cx);
        assert_eq!(notice(&store, cx), None);
    }

    /// Discarding the failed recording clears what was said of it, and
    /// another that failed is then said.
    #[gpui_kit::test]
    fn discarding_the_failed_recording_clears_its_notice(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1), failed("b", 2)]));
        daemon.returns::<methods::RecordingsDiscard>(list(vec![failed("a", 1)]));
        let store = opened(&daemon, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("b".into())))
        );
        store.update(cx, |s, cx| s.discard("b", cx));
        cx.run_until_parked();
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
        daemon.returns::<methods::RecordingsDiscard>(list(vec![]));
        store.update(cx, |s, cx| s.discard("a", cx));
        cx.run_until_parked();
        assert_eq!(notice(&store, cx), None);
    }

    /// A recording this Mac's recognizer transcribed is not said to have
    /// failed while the daemon still keeps its earlier failure.
    #[gpui_kit::test]
    fn a_recording_transcribed_on_this_mac_is_not_said_to_have_failed(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1)]));
        let store = opened(&daemon, cx);
        let done = |store: &gpui_kit::Entity<DictationStore>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.notice = None;
                s.transcribed_here("a", Some(1), cx);
            });
            cx.run_until_parked();
        };
        // Refused (the fake daemon does, unless told): not said here all the
        // same.
        done(&store, cx);
        reread(&store, cx);
        assert_eq!(notice(&store, cx), None);
        // Failed again since, from another window: that one is said.
        daemon.returns::<methods::RecordingsClearFailure>(list(vec![failed("a", 2)]));
        done(&store, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
        daemon.returns::<methods::RecordingsClearFailure>(list(vec![recording("a")]));
        done(&store, cx);
        assert_eq!(notice(&store, cx), None);
        let told = daemon.calls::<methods::RecordingsClearFailure>();
        assert_eq!(
            (&told[0]["id"], &told[0]["noted"]),
            (&"a".into(), &1.into())
        );
    }

    /// A window that listed the draft before another one's transcription
    /// failed names that failure as it transcribes on this Mac.
    #[gpui_kit::test]
    fn a_failure_this_window_has_not_listed_is_named_too(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a")]));
        let store = opened(&daemon, cx);
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 3), failed("b", 4)]));
        let draft = store.read_with(cx, |s, _| s.target.recordings());
        let rpc = daemon.rpc();
        let named = std::rc::Rc::new(std::cell::Cell::new(None));
        let seen = named.clone();
        cx.update(|cx| {
            cx.spawn(async move |_| seen.set(noted_now(&rpc, &draft, "a").await))
                .detach();
        });
        cx.run_until_parked();
        assert_eq!(named.get(), Some(3));
    }

    /// A recording transcribed on this Mac that then fails on the server
    /// is said to have failed, and still is after another is discarded.
    #[gpui_kit::test]
    fn a_failure_after_a_transcription_on_this_mac_is_said(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a"), recording("c")]));
        let store = opened(&daemon, cx);
        store.update(cx, |s, cx| s.transcribed_here("a", None, cx));
        // The fake daemon refuses `recordings.transcribe`.
        store.update(cx, |s, cx| s.transcribe_saved("a", false, cx));
        cx.run_until_parked();
        let said = Some(Notice::TranscriptionFailed(Some("a".into())));
        assert_eq!(notice(&store, cx), said);
        daemon.returns::<methods::RecordingsDiscard>(list(vec![failed("a", 1)]));
        store.update(cx, |s, cx| s.discard("c", cx));
        cx.run_until_parked();
        assert_eq!(notice(&store, cx), said);
    }

    /// Each dismissed failure stays dismissed while the daemon keeps it.
    #[gpui_kit::test]
    fn two_dismissed_failures_both_stay_dismissed(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1), failed("b", 2)]));
        let store = opened(&daemon, cx);
        store.update(cx, |s, cx| s.dismiss_notice(cx));
        reread(&store, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
        store.update(cx, |s, cx| s.dismiss_notice(cx));
        reread(&store, cx);
        assert_eq!(notice(&store, cx), None, "b said again");
    }

    /// A failure noted later replaces the daemon's notice already shown.
    #[gpui_kit::test]
    fn a_failure_noted_later_replaces_the_daemons_notice(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1)]));
        let store = opened(&daemon, cx);
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1), failed("b", 2)]));
        reread(&store, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("b".into())))
        );
    }

    /// A retry in this window that fails raises the window's own notice,
    /// which stays when the daemon no longer keeps that failure.
    #[gpui_kit::test]
    fn the_windows_notice_for_a_retry_outlives_the_daemons(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1)]));
        let store = opened(&daemon, cx);
        // The fake daemon refuses `recordings.transcribe`.
        store.update(cx, |s, cx| s.transcribe_saved("a", false, cx));
        cx.run_until_parked();
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a")]));
        reread(&store, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
    }

    /// A notice the window raised itself stays when the list is read, and
    /// a dismissed failure is not said again while the daemon still keeps it.
    #[gpui_kit::test]
    fn the_windows_own_notice_and_a_dismissal_stand(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a")]));
        let store = opened(&daemon, cx);
        store.update(cx, |s, _| s.notice = Some(Notice::SaveFailed));
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 1)]));
        reread(&store, cx);
        assert_eq!(notice(&store, cx), Some(Notice::SaveFailed));
        store.update(cx, |s, cx| s.dismiss_notice(cx));
        reread(&store, cx);
        assert_eq!(
            notice(&store, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
        store.update(cx, |s, cx| s.dismiss_notice(cx));
        reread(&store, cx);
        assert_eq!(notice(&store, cx), None, "said again after a dismissal");
    }
    /// A recording the server takes at its https address only says that, as
    /// this window is told, and as another one lists it.
    #[gpui_kit::test]
    fn a_failure_for_the_servers_address_says_so(cx: &mut TestAppContext) {
        let said = Some(Notice::NeedsHttps(Some("a".into())));
        let refused = RecordingDto {
            failure_needs_https: true,
            ..failed("a", 1)
        };
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a")]));
        let store = opened(&daemon, cx);
        let mut error = other("redirected");
        error.args.insert("httpsOnly".into(), "true".into());
        daemon.once::<methods::RecordingsTranscribe>(Err(error));
        store.update(cx, |s, cx| s.transcribe_saved("a", false, cx));
        cx.run_until_parked();
        assert_eq!(notice(&store, cx), said);

        daemon.returns::<methods::RecordingsList>(list(vec![refused]));
        let another = opened(&daemon, cx);
        assert_eq!(notice(&another, cx), said);
        // It follows the daemon's list, and stays away once dismissed.
        daemon.returns::<methods::RecordingsList>(list(vec![failed("a", 2)]));
        reread(&another, cx);
        assert_eq!(
            notice(&another, cx),
            Some(Notice::TranscriptionFailed(Some("a".into())))
        );
        another.update(cx, |s, cx| s.dismiss_notice(cx));
        reread(&another, cx);
        assert_eq!(notice(&another, cx), None);

        // Discarded, it is said no more.
        daemon.returns::<methods::RecordingsDiscard>(list(vec![]));
        store.update(cx, |s, cx| s.discard("a", cx));
        cx.run_until_parked();
        assert_eq!(notice(&store, cx), None);
    }

    /// It goes as another draft is shown already: that one hears nothing of it, and the
    /// recording stays with its own, whether anything was heard or not.
    #[gpui_kit::test]
    fn a_microphone_that_goes_after_the_draft_moved_says_nothing(cx: &mut TestAppContext) {
        for (call, heard) in [(false, false), (false, true), (true, true)] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::RecordingsList>(list(vec![]));
            let store = opened(&daemon, cx);
            store.update(cx, |s, cx| {
                s.call = call;
                s.engine = "device".into();
                s.active = Some(Active {
                    id: Some("r1".into()),
                    stored: true,
                    waiting: Default::default(),
                    keep: true,
                    target: chat("c0"),
                });
                let lost = SessionEvent::Ended {
                    reason: EndReason::InputLost,
                    text: String::new(),
                    heard,
                    pcm: None,
                };
                s.on_event(s.generation, lost, cx);
                assert_eq!(s.phase, Phase::Idle);
            });
            cx.run_until_parked();
            let case = format!("call: {call}, heard: {heard}");
            assert_eq!(notice(&store, cx), None, "{case}");
            assert_eq!(
                daemon.calls::<methods::RecordingsClose>().len(),
                1,
                "{case}"
            );
            assert!(
                daemon.calls::<methods::RecordingsDiscard>().is_empty(),
                "{case}"
            );
        }
    }

    /// The microphone goes in the middle: what was said is in the field and its recording
    /// stays. In a call, or where nothing was said, it is a failure. That it went is said,
    /// also over an older recording's failure.
    #[gpui_kit::test]
    fn a_microphone_that_goes_leaves_what_was_said(cx: &mut TestAppContext) {
        for (call, heard, older, stays) in [
            (false, true, false, true),
            (false, true, true, true),
            (false, false, false, false),
            (true, true, false, false),
        ] {
            let daemon = FakeDaemon::new();
            let listed = if older { vec![failed("a", 1)] } else { vec![] };
            daemon.returns::<methods::RecordingsList>(list(listed));
            let store = opened(&daemon, cx);
            assert_eq!(notice(&store, cx).is_some(), older);
            let said = std::rc::Rc::new(std::cell::RefCell::new(vec![]));
            let hears = said.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &DictationEvent, _| {
                    if let DictationEvent::Text { text, .. } = e {
                        hears.borrow_mut().push(text.clone());
                    }
                })
                .detach();
            });
            store.update(cx, |s, cx| {
                s.call = call;
                s.engine = "device".into();
                s.phase = Phase::Listening {
                    since: std::time::Instant::now(),
                };
                s.active = Some(Active {
                    id: Some("r1".into()),
                    stored: true,
                    waiting: Default::default(),
                    keep: false,
                    target: chat("c1"),
                });
                let lost = SessionEvent::Ended {
                    reason: EndReason::InputLost,
                    text: if heard { "hello".into() } else { String::new() },
                    heard,
                    pcm: None,
                };
                s.on_event(s.generation, lost, cx);
                assert_eq!(s.phase, Phase::Idle);
            });
            cx.run_until_parked();
            let case = format!("call: {call}, heard: {heard}, older: {older}");
            assert_eq!(said.borrow().len(), usize::from(stays), "{case}");
            assert_eq!(notice(&store, cx), Some(Notice::MicrophoneDenied), "{case}");
            let closed = daemon.calls::<methods::RecordingsClose>().len();
            let discarded = daemon.calls::<methods::RecordingsDiscard>().len();
            let expected = if stays { (1, 0) } else { (0, 1) };
            assert_eq!((closed, discarded), expected, "{case}");
        }
    }
}
