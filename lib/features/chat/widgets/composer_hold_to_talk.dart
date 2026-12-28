part of 'modern_chat_input.dart';

/// The dictation the microphone button is held for.
final class _DictationHold {
  final touch = ValueNotifier(HoldToTalkTouch.none);

  /// Whether the finger is still on the dictation it began.
  bool down = false;

  /// The one under way as the finger came down, which the press didn't begin.
  ComposerDictation? found;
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
    if (down) voice?.listensThroughPauses = false;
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
      _hold.found = _dictation;
      return;
    }
    ConduitHaptics.selectionClick();
    _hold.down = true;
    _voiceInputService.listensThroughPauses = true;
    // The keyboard would move the button from under the finger.
    unawaited(_startVoice(focus: false));
    _hold.showHint(context);
  }

  void _endHeldDictation(HoldToTalkEnd end, {required bool takenAway}) {
    if (!mounted) return;
    if (!_hold.down) {
      // Another dictation was under way: the press is the button's own, and
      // stops that one, unless it has ended by itself.
      final found = _hold.found;
      _hold.found = null;
      if (end case HoldToTalkEnd.tap || HoldToTalkEnd.send
          when _isRecording && identical(found, _dictation)) {
        unawaited(_stopVoice());
      }
      return;
    }
    _hold.down = false;
    _voiceInputService.listensThroughPauses = false;
    _hold.hideHint();
    // The listen may have ended by itself under the finger, at its time limit:
    // only now is it known what becomes of its words.
    final run = !_isRecording && !_startingVoice ? _dictation : null;
    switch (end) {
      case HoldToTalkEnd.tap || HoldToTalkEnd.send when run != null:
        _autoSend(run);
      case HoldToTalkEnd.tap:
        _ensureFocusedIfEnabled();
      case HoldToTalkEnd.discard when takenAway:
        _hold.takenAway = _dictation;
        _stopDictationForNativePage();
      case HoldToTalkEnd.send:
        _stopDictationForNativePage();
      case HoldToTalkEnd.discard || HoldToTalkEnd.undo when run != null:
        unawaited(run.cancel(_voiceInputService));
      case HoldToTalkEnd.discard || HoldToTalkEnd.undo:
        unawaited(_cancelVoice());
    }
  }
}
