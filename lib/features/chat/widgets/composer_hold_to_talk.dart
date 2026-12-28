part of 'modern_chat_input.dart';

/// The dictation the microphone button is held for.
final class _DictationHold {
  final touch = ValueNotifier(HoldToTalkTouch.none);

  /// The dictation the press is about, and whether the press began it: else it
  /// was under way as the finger came down.
  ComposerDictation? pressed;
  bool down = false;

  /// Whether the finger is still on [run], which it began.
  bool holds(ComposerDictation run) => down && identical(run, pressed);
  OverlayEntry? hint;
  final _top = LayerLink();

  /// The top edge of the message box and the recordings listed over it, which
  /// the hint stays above as they come.
  late final Widget anchor = CompositedTransformTarget(
    link: _top,
    child: const SizedBox(width: double.infinity),
  );

  /// One the system took the finger from, as for a phone call: its words stay
  /// in the box.
  ComposerDictation? takenAway;

  /// Whether [pressed] is at its time limit: its recording waits to be sent to
  /// be transcribed, or thrown away.
  bool waits = false;

  /// The one held until it was let go of on the button: also what its time
  /// limit cut off goes. Never one that a tap began.
  ComposerDictation? letGo;

  /// The button is no longer held.
  static void lift(VoiceInputService voice) => voice
    ..onHeldAtLimit = null
    ..listensThroughPauses = false;

  void showHint(BuildContext context) {
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    final entry = OverlayEntry(
      builder: (_) => _DictationHoldHint(touch: touch, above: _top),
    );
    overlay.insert(hint = entry);
  }

  void hideHint() {
    hint
      ?..remove()
      ..dispose();
    hint = null;
  }

  void dispose(VoiceInputService? voice) {
    // The service outlives the message box.
    if (down && voice != null) lift(voice);
    hideHint();
    touch.dispose();
  }
}

/// Says above the message box what letting go does: the finger covers the
/// button, and the words that come fill the box.
class _DictationHoldHint extends StatelessWidget {
  const _DictationHoldHint({required this.touch, required this.above});

  final ValueNotifier<HoldToTalkTouch> touch;
  final LayerLink above;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return Positioned(
      left: 0,
      top: 0,
      child: CompositedTransformFollower(
        link: above,
        showWhenUnlinked: false,
        targetAnchor: Alignment.topCenter,
        followerAnchor: Alignment.bottomCenter,
        offset: const Offset(0, -Spacing.sm),
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(AppBorderRadius.large),
              border: Border.all(
                color: theme.cardBorder,
                width: BorderWidth.thin,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.md,
                vertical: Spacing.sm,
              ),
              child: ValueListenableBuilder(
                valueListenable: touch,
                // No page's text style reaches the overlay.
                builder: (context, touch, _) => DefaultTextStyle(
                  style: Theme.of(context).textTheme.bodyMedium!,
                  child: Text(
                    touch == HoldToTalkTouch.beside
                        ? l10n.voiceHoldBeside
                        : l10n.voiceHoldRelease,
                    textAlign: TextAlign.center,
                    style: AppTypography.labelStyle.copyWith(
                      color: theme.textPrimary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Holding the microphone button to dictate: down listens, up is Done.
extension _HoldToDictate on _ModernChatInputState {
  Widget _micTouches({required Widget child, required VoidCallback? onTap}) {
    final holds = ref.watch(
      appSettingsProvider.select((settings) => settings.voiceHoldToTalk),
    );
    final button = KeyedSubtree(
      key: ValueKey<String>(
        _isRecording ? 'composer-dictation-stop' : 'composer-dictation-start',
      ),
      child: child,
    );
    if (onTap == null || !holds) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: button,
      );
    }
    return HoldToTalkArea(
      onBegin: _beginHeldDictation,
      onTouch: (touch) {
        if (mounted) _hold.touch.value = touch;
      },
      onEnd: _endHeldDictation,
      child: button,
    );
  }

  void _beginHeldDictation() {
    if (_isRecording || _startingVoice) {
      _hold.pressed = _dictation;
      return;
    }
    ConduitHaptics.selectionClick();
    _hold.down = true;
    _voiceInputService
      ..listensThroughPauses = true
      ..onHeldAtLimit = _waitForFinger;
    // The keyboard would move the button from under the finger.
    unawaited(_startVoice(focus: false));
    _hold
      ..pressed = _dictation
      ..showHint(context);
  }

  void _endHeldDictation(HoldToTalkEnd end, {required bool takenAway}) {
    if (!mounted) return;
    final run = _hold.pressed;
    final began = _hold.down;
    _hold
      ..pressed = null
      ..down = false;
    _endPress(run, end, began: began, takenAway: takenAway);
    if (!began) return;
    // Only now: a recording at its time limit waits for what becomes of it.
    _DictationHold.lift(_voiceInputService);
    _hold
      ..waits = false
      ..hideHint();
  }

  void _endPress(
    ComposerDictation? run,
    HoldToTalkEnd end, {
    required bool began,
    required bool takenAway,
  }) {
    // Another took its place, as by the keyboard: that one is not the press's.
    // Its own may still wait, though.
    if (run == null || !identical(run, _dictation)) {
      if (end case HoldToTalkEnd.discard || HoldToTalkEnd.undo
          when _hold.waits && !takenAway) {
        unawaited(run?.cancel(_voiceInputService));
      }
      return;
    }
    if (!began) {
      // The press is the button's own, and stops the one it found, unless that
      // has ended by itself.
      if (end case HoldToTalkEnd.tap || HoldToTalkEnd.send when _isRecording) {
        unawaited(_stopVoice());
      }
      return;
    }
    // The listen may have ended by itself under the finger, at its time limit:
    // only now is it known what becomes of its words.
    final over = !_isRecording && !_startingVoice;
    if (end == HoldToTalkEnd.send) _hold.letGo = run;
    switch (end) {
      case HoldToTalkEnd.discard || HoldToTalkEnd.undo when takenAway:
        _hold.takenAway = run;
        _stopDictationForNativePage();
      case HoldToTalkEnd.tap || HoldToTalkEnd.send when over:
        _autoSend(run);
      case HoldToTalkEnd.tap:
        _ensureFocusedIfEnabled();
      case HoldToTalkEnd.send:
        _stopDictationForNativePage();
      case HoldToTalkEnd.discard || HoldToTalkEnd.undo when over:
        unawaited(run.cancel(_voiceInputService));
      case HoldToTalkEnd.discard || HoldToTalkEnd.undo:
        unawaited(_cancelVoice());
    }
  }
}
