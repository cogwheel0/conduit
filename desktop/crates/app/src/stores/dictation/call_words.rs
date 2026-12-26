//! What a call's ears heard, as the daemon is told it.

use conduit_protocol::{CallReport, CallReportKind};

use super::{DictationStore, Phase};

impl DictationStore {
    /// Closes the microphone and lets what was said become words, also when
    /// it is being transcribed already.
    pub fn finish(&mut self, cx: &mut gpui_kit::Context<Self>) {
        if self.phase != Phase::Transcribing {
            self.stop(cx);
        }
    }

    /// `text`, heard in the daemon's listen `listen`.
    pub fn words_report(&self, listen: i64, text: &str, done: bool) -> CallReport {
        CallReport {
            kind: Some(CallReportKind::Words),
            listen,
            text: Some(text.to_string()),
            done,
            language: self.heard_in(),
            ..Default::default()
        }
    }

    /// The language this Mac listens in: the one chosen, else the Mac's for its
    /// own recognizer. For Whisper the daemon says it, English with a model that
    /// hears no other; without one Whisper finds it by itself, unsaid. None while
    /// a server transcribes.
    fn heard_in(&self) -> Option<String> {
        let chosen = self.status.as_ref().and_then(|s| s.language.clone());
        match self.engine.as_str() {
            "device" => {
                #[cfg(target_os = "macos")]
                let chosen = chosen.or_else(|| Some(crate::voice::mac::current_locale()));
                chosen
            }
            "local" => chosen,
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::DictationStatus;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    #[test]
    fn a_call_is_told_the_language_this_mac_listened_in() {
        let mut store = DictationStore::new(FakeDaemon::new().rpc(), None);
        store.engine = "device".into();
        store.status = Some(DictationStatus {
            language: Some("de".into()),
            ..Default::default()
        });
        let heard = store.words_report(3, "Ähm.", true);
        assert_eq!((heard.listen, heard.done), (3, true));
        assert_eq!(heard.text.as_deref(), Some("Ähm."));
        assert_eq!(heard.language.as_deref(), Some("de"));

        store.engine = "local".into();
        assert_eq!(
            store.words_report(3, "Ähm.", true).language.as_deref(),
            Some("de")
        );

        store.engine = "server".into();
        assert_eq!(store.words_report(3, "Ähm.", true).language, None);

        store.status = None;
        store.engine = "local".into();
        assert_eq!(store.heard_in(), None);
        #[cfg(target_os = "macos")]
        {
            store.engine = "device".into();
            assert_eq!(store.heard_in(), Some(crate::voice::mac::current_locale()));
        }
    }
}
