//! A Direct or Apple chat that a server should hear, with no Voice Provider set
//! up to transcribe.

use conduit_protocol::DictationStatus;

use super::Notice;

/// `notice`, unless what it is about only stood in for the Voice Provider the
/// chat lacks: that is what there is to put right.
pub(super) fn provider_first(notice: Notice, status: &DictationStatus) -> Notice {
    let lacks = status.engine == "server"
        && !status.server_available
        && status.server_source.as_deref() == Some("direct");
    match notice {
        Notice::SpeechDenied | Notice::NotOnThisMac(_) | Notice::ServerUnavailable if lacks => {
            Notice::VoiceProviderNotSetUp
        }
        notice => notice,
    }
}

#[cfg(test)]
mod tests {
    use super::super::engine_for;
    use super::*;

    #[test]
    fn a_missing_voice_provider_is_said_before_what_stood_in_for_it() {
        let status = |engine: &str, source: Option<&str>, available| DictationStatus {
            engine: engine.into(),
            server_source: source.map(str::to_string),
            server_available: available,
            ..Default::default()
        };
        let lacking = status("server", Some("direct"), false);
        for refused in [
            Notice::SpeechDenied,
            Notice::NotOnThisMac("cs".into()),
            Notice::ServerUnavailable,
        ] {
            assert_eq!(
                provider_first(refused, &lacking),
                Notice::VoiceProviderNotSetUp
            );
        }
        // The microphone is needed either way.
        let microphone = Notice::MicrophoneDenied;
        assert_eq!(provider_first(microphone.clone(), &lacking), microphone);
        for other in [
            status("device", Some("direct"), false),
            status("server", Some("openWebUi"), false),
            status("server", None, false),
            status("server", Some("direct"), true),
        ] {
            assert_eq!(
                provider_first(Notice::SpeechDenied, &other),
                Notice::SpeechDenied,
                "{other:?}"
            );
        }
        // This Mac still listens instead where it may, and nothing else does.
        assert_eq!(engine_for(&lacking, true), Ok("device"));
        assert_eq!(
            engine_for(&lacking, false),
            Err(Notice::VoiceProviderNotSetUp)
        );
    }
}
