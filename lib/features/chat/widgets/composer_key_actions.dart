part of 'modern_chat_input.dart';

/// What the app's keyboard shortcuts do in this message box.
extension _ComposerKeyActions on _ModernChatInputState {
  ComposerKeysPlace _takeKeyboardShortcuts() =>
      ref.read(composerKeysProvider).add((
        onScreen: () =>
            mounted &&
            !_isDeactivated &&
            TickerMode.valuesOf(context).enabled &&
            (ModalRoute.of(context)?.isCurrent ?? true),
        focus: () {
          ref.read(composerAutofocusEnabledProvider.notifier).set(true);
          _ensureFocusedIfEnabled();
        },
        dictate: _dictateFromKeyboard,
        call: _callFromKeyboard,
      ));

  /// Starts or stops dictation, as the microphone does.
  void _dictateFromKeyboard() {
    if (_startingVoice || (!widget.enabled && !_isRecording)) return;
    if (!_isRecording &&
        !(ref.read(dictationAllowedProvider) &&
            (ref.read(voiceInputAvailableProvider).value ?? false))) {
      _showComposerNotice(AppLocalizations.of(context)!.voiceInputUnavailable);
      return;
    }
    ConduitHaptics.selectionClick();
    unawaited(_toggleVoice());
  }

  /// Starts a call where the round button would.
  void _callFromKeyboard() {
    final offered =
        widget.enabled &&
        !_isRecording &&
        !_startingVoice &&
        !_isTranscribing &&
        !_isRecoveringRecording &&
        widget.onVoiceCall != null &&
        composerBusyActions(
          _busyFacts(ref.read),
          typed: _hasText,
          files: ref.read(attachedFilesProvider).isNotEmpty,
          sendingDraft: _sendingDraft,
          voiceCall: ref.read(voiceCallAllowedProvider),
        ).voiceCall;
    if (!offered) return;
    PlatformUtils.lightHaptic();
    widget.onVoiceCall!();
  }
}
