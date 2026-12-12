//! A saved recording's failure as the daemon keeps it
//! (`RecordingDto.failure`): a transcription that failed says so above the
//! composer, in this window after it was closed and opened again and in
//! another one, until the recording is transcribed or discarded. A notice
//! the window raised itself stays the window's.

use conduit_protocol::{RecordingDto, RecordingFailure};

use super::{DictationStore, Notice};

impl DictationStore {
    /// Recording `id` was transcribed by this Mac's recognizer. The daemon
    /// heard nothing of it and may still keep an earlier failure, which
    /// this window no longer says.
    pub(super) fn transcribed_here(&mut self, id: &str) {
        self.dismissed_failure = Some(id.to_string());
    }

    /// The draft's recordings as the daemon lists them, with the newest
    /// failed transcription's notice when nothing else is said.
    pub(super) fn adopt_recordings(&mut self, recordings: Vec<RecordingDto>) {
        self.recordings = recordings;
        let failed = |id: &str| {
            self.recordings
                .iter()
                .any(|r| r.id == id && r.failure == Some(RecordingFailure::Transcription))
        };
        // Dismissed until the daemon clears it.
        if let Some(id) = &self.dismissed_failure
            && !failed(id)
        {
            self.dismissed_failure = None;
        }
        // What the daemon said goes once it no longer keeps it.
        if let Some(id) = self.daemon_failure.clone()
            && self.notice == Some(Notice::TranscriptionFailed(Some(id.clone())))
            && !failed(&id)
        {
            self.notice = None;
        }
        if self.notice.is_some() || self.busy.is_some() {
            return;
        }
        // The newest to have started.
        let newest = self
            .recordings
            .iter()
            .filter(|r| r.failure == Some(RecordingFailure::Transcription))
            .filter(|r| self.dismissed_failure.as_deref() != Some(r.id.as_str()))
            .max_by_key(|r| r.created_at)
            .map(|r| r.id.clone());
        if let Some(id) = newest {
            self.notice = Some(Notice::TranscriptionFailed(Some(id.clone())));
            self.daemon_failure = Some(id);
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{RecordingList, methods};
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::super::tests::{chat, recording};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn list(recordings: Vec<RecordingDto>) -> RecordingList {
        RecordingList {
            stored: true,
            recordings,
        }
    }

    fn failed(id: &str, created_at: i64) -> RecordingDto {
        RecordingDto {
            created_at,
            failure: Some(RecordingFailure::Transcription),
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
        store.update(cx, |s, _| {
            s.notice = None;
            s.transcribed_here("a");
        });
        reread(&store, cx);
        assert_eq!(notice(&store, cx), None);
    }

    /// A recording transcribed on this Mac that then fails on the server
    /// is said to have failed, and still is after another is discarded.
    #[gpui_kit::test]
    fn a_failure_after_a_transcription_on_this_mac_is_said(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::RecordingsList>(list(vec![recording("a"), recording("c")]));
        let store = opened(&daemon, cx);
        store.update(cx, |s, _| s.transcribed_here("a"));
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
}
