import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show selectedModelProvider;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/bold_text.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart'
    show conduitAdaptiveToolbarHeightOf;
import '../../../shared/widgets/native_chrome_visibility.dart';
import '../services/voice_input_service.dart';
import '../widgets/voice_input_refusal_notice.dart';
import 'chat_voice_mode_controller.dart';
import 'hold_to_talk_area.dart';
import 'voice_call_refused_notice.dart';
import 'voice_mode_error_text.dart';

part 'chat_voice_mode_waiting.dart';

/// What the call started at the given time was refused, read again for each
/// start: on Android the second refusal is another than the first.
final _callRefusalProvider = FutureProvider.autoDispose
    .family<VoiceInputRefusal?, DateTime?>(
      (ref, startedAt) => ref.watch(voiceInputServiceProvider).refusal(),
    );

class ChatVoiceModeOverlay extends ConsumerWidget {
  const ChatVoiceModeOverlay({
    super.key,
    required this.bottomOffset,
    this.panelKey,
  });

  final double bottomOffset;

  /// Held by the pill or the panel alone, whatever room lies around it.
  final GlobalKey? panelKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(
      chatVoiceModeControllerProvider.select((call) => call.noticeCount),
      (previous, next) {
        final notice = ref.read(chatVoiceModeControllerProvider).notice;
        if (next > (previous ?? 0) && notice != null) {
          final l10n = AppLocalizations.of(context)!;
          UiUtils.showMessage(
            context,
            voiceModeNoticeText(l10n, notice),
            isError: switch (notice) {
              ChatVoiceModeNotice.transcriptionFailed ||
              ChatVoiceModeNotice.replyIncomplete ||
              ChatVoiceModeNotice.wordsWait ||
              ChatVoiceModeNotice.transcriptNotSaved => true,
              ChatVoiceModeNotice.nothingHeard ||
              ChatVoiceModeNotice.holdTooLong => false,
            },
          );
        }
      },
    );
    final snapshot = ref.watch(chatVoiceModeControllerProvider);
    if (!snapshot.showsCall) {
      return const Positioned.fill(
        child: IgnorePointer(child: SizedBox.shrink()),
      );
    }

    final bottom = bottomOffset + Spacing.sm;
    if (PlatformUiCapabilities.usesNativeIOS26) {
      return Positioned(
        left: Spacing.inputPadding,
        right: Spacing.inputPadding,
        // Below the page's bar, which lies over the page.
        top:
            MediaQuery.viewPaddingOf(context).top +
            conduitAdaptiveToolbarHeightOf(context) +
            Spacing.sm,
        bottom: bottom,
        child: _VoiceIsland(snapshot: snapshot, panelKey: panelKey),
      );
    }
    return Positioned(
      left: Spacing.inputPadding,
      right: Spacing.inputPadding,
      bottom: bottom,
      child: KeyedSubtree(
        key: panelKey,
        child: AnimatedSize(
          key: const ValueKey('voice-mode-surface-size'),
          duration: context.motionDuration(const Duration(milliseconds: 180)),
          curve: Curves.easeOutCubic,
          alignment: Alignment.bottomCenter,
          clipBehavior: Clip.none,
          child: AnimatedSwitcher(
            key: const ValueKey('voice-mode-surface-switcher'),
            duration: context.motionDuration(
              AnimationDuration.microInteraction,
            ),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            layoutBuilder: (currentChild, previousChildren) {
              return Stack(
                alignment: Alignment.bottomCenter,
                children: <Widget>[...previousChildren, ?currentChild],
              );
            },
            transitionBuilder: (child, animation) {
              if (context.reduceMotion) {
                return child;
              }
              final scale = Tween<double>(begin: 0.98, end: 1).animate(
                CurvedAnimation(
                  parent: animation,
                  curve: Curves.easeOutCubic,
                  reverseCurve: Curves.easeInCubic,
                ),
              );
              return FadeTransition(
                opacity: animation,
                child: ScaleTransition(
                  scale: scale,
                  alignment: Alignment.bottomCenter,
                  child: child,
                ),
              );
            },
            child: snapshot.isCollapsed
                ? _CollapsedVoicePill(
                    key: const ValueKey('voice-mode-collapsed'),
                    snapshot: snapshot,
                  )
                : _ExpandedVoicePanel(
                    key: const ValueKey('voice-mode-expanded'),
                    snapshot: snapshot,
                  ),
          ),
        ),
      ),
    );
  }
}

/// The call on iOS 26: one Liquid Glass island that morphs between the pill
/// and the panel. The panel leaves the transcript and the reply to the chat,
/// which shows both sides of the call; only what a realtime call's voice says
/// shows here ([_VoiceCaption]), as it need not be in the chat.
///
/// The panel keeps room for what comes and goes in a call at the current text
/// size, a short error included, rather than growing with the call as it does
/// elsewhere: the native view grows with the glass, and SwiftUI then draws the
/// glass out of place for a few frames. So only a longer error makes it higher,
/// up to the room there is, and scrolls in it from there.
class _VoiceIsland extends StatelessWidget {
  const _VoiceIsland({required this.snapshot, required this.panelKey});

  final ChatVoiceModeSnapshot snapshot;
  final GlobalKey? panelKey;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final metrics = _VoiceIslandMetrics.of(
          context,
          constraints.maxWidth -
              AdaptiveFloatingIsland.expandedPadding.horizontal,
          waiting: snapshot.showsWaiting,
        );
        final collapsedSize = Size(
          math.min(constraints.maxWidth, metrics.pillWidth),
          metrics.pillHeight,
        );
        final expandedSize = Size(
          constraints.maxWidth,
          math.max(
            metrics.panelHeight(
                  context,
                  _errorOf(AppLocalizations.of(context)!, snapshot),
                  room:
                      constraints.maxHeight -
                      AdaptiveFloatingIsland.expandedPadding.vertical,
                ) +
                AdaptiveFloatingIsland.expandedPadding.vertical,
            collapsedSize.height,
          ),
        );
        final expanded = !snapshot.isCollapsed;
        return Align(
          alignment: Alignment.bottomCenter,
          child: NativeChromeWhileRouteVisible(
            key: panelKey,
            replacement: SizedBox.fromSize(
              size: expanded ? expandedSize : collapsedSize,
            ),
            child: AdaptiveFloatingIsland(
              key: const ValueKey('voice-mode-island'),
              isExpanded: expanded,
              collapsedSize: collapsedSize,
              expandedSize: expandedSize,
              collapsed: _CollapsedVoicePill(snapshot: snapshot, onGlass: true),
              expanded: _ExpandedVoicePanel(snapshot: snapshot, onGlass: true),
            ),
          ),
        );
      },
    );
  }
}

/// The voice island's sizes at the current text size and language.
@immutable
class _VoiceIslandMetrics {
  const _VoiceIslandMetrics({
    required this.pillWidth,
    required this.pillHeight,
    required this.panelWidth,
    required this.frameHeight,
    required this.errorHeight,
  });

  /// The pill's width, glass included: room for the longest status label.
  final double pillWidth;

  /// The pill's height.
  final double pillHeight;

  /// The width of the panel's content.
  final double panelWidth;

  /// The height of the panel's header and controls, and the gaps around what
  /// stands between them. They are always shown.
  final double frameHeight;

  /// The height every call keeps between the two: for a two-line error, one
  /// with its button, or the voice's caption.
  final double errorHeight;

  /// The panel's height inside its glass for a call with [error], in [room].
  double panelHeight(
    BuildContext context,
    ({String text, int? lines})? error, {
    required double room,
  }) {
    final height = error == null || error.lines != null
        ? errorHeight
        : math.max(
            errorHeight,
            _textHeight(context, AppTypography.small, error.text, panelWidth),
          );
    return math
        .max(frameHeight, math.min(frameHeight + height, room))
        .ceilToDouble();
  }

  /// The metrics last measured, with what they were measured for. The
  /// overlay rebuilds with every change of the call, such as the voice's
  /// intensity, and the text size and language rarely change.
  static (Object, _VoiceIslandMetrics)? _last;

  /// For a panel whose content is [panelWidth] wide. Only while the answer is
  /// [waiting] has the pill room for the line that says so, the longest.
  static _VoiceIslandMetrics of(
    BuildContext context,
    double panelWidth, {
    required bool waiting,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final labelStyle = AppTypography.labelStyle.copyWith(
      fontWeight: FontWeight.w700,
    );
    final smallStyle = AppTypography.small;
    final refusalStyle = Theme.of(context).textTheme.bodySmall!;
    final key = (
      scaler,
      MediaQuery.boldTextOf(context),
      direction,
      l10n.localeName,
      labelStyle,
      smallStyle,
      refusalStyle,
      panelWidth,
      waiting,
    );
    if (_last case (final lastKey, final metrics) when lastKey == key) {
      return metrics;
    }

    TextPainter layOut(TextStyle style, String text, int lines) => TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: direction,
      textScaler: scaler,
      maxLines: lines,
    )..layout();
    // Lines with an ascender, an accent and a descender.
    double linesHeight(TextStyle style, int lines) {
      final painter = layOut(style, List.filled(lines, 'Åg').join('\n'), lines);
      final height = painter.height;
      painter.dispose();
      return height;
    }

    double labelWidth = 0;
    for (final label in [
      l10n.voiceCallReady,
      l10n.voiceCallConnecting,
      l10n.voiceCallListening,
      l10n.voiceCallProcessing,
      l10n.voiceCallSpeaking,
      l10n.voiceCallPaused,
      l10n.voiceCallMuted,
      l10n.voiceCallDisconnected,
      l10n.error,
      if (waiting) l10n.notificationWaitingBody,
    ]) {
      final painter = layOut(labelStyle, label, 1);
      labelWidth = math.max(labelWidth, painter.width.ceilToDouble());
      painter.dispose();
    }
    labelWidth = math.min(labelWidth, _pillLabelMaxWidth);
    final labelLine = linesHeight(labelStyle, 1);
    final smallLine = linesHeight(smallStyle, 1);

    final pillHeight = math.max(
      _pillMinHeight,
      math.max(labelLine, TouchTarget.micro) + 2 * _pillVerticalPadding,
    );
    final pillWidth =
        AdaptiveFloatingIsland.collapsedPadding.horizontal +
        _StatusDot.compactExtent +
        Spacing.sm +
        labelWidth +
        Spacing.sm +
        TouchTarget.micro +
        Spacing.xxs +
        TouchTarget.micro;

    final header = [
      _StatusDot.envelopeExtent,
      labelLine + smallLine,
      TouchTarget.micro,
    ].reduce(math.max);
    final error = [
      linesHeight(smallStyle, _errorMaxLines),
      linesHeight(smallStyle, _captionMaxLines) +
          Spacing.xxs +
          linesHeight(smallStyle, _modelLineMaxLines),
      for (final refusal in [
        l10n.microphonePermissionDenied,
        l10n.speechRecognitionPermissionDenied,
      ])
        VoiceCallRefusedNotice.heightFor(
          context,
          refusal,
          refusalStyle,
          panelWidth,
        ),
    ].reduce(math.max);
    final metrics = _VoiceIslandMetrics(
      pillWidth: pillWidth,
      pillHeight: pillHeight,
      panelWidth: panelWidth,
      frameHeight: header + Spacing.sm + Spacing.md + TouchTarget.medium,
      errorHeight: error,
    );
    _last = (key, metrics);
    return metrics;
  }
}

/// The widest the pill's status label gets.
const double _pillLabelMaxWidth = 220;

/// The pill's least height.
const double _pillMinHeight = 52;

/// The pill's room above and below its row.
const double _pillVerticalPadding = 10;

/// The lines an error may take in the panel.
const int _errorMaxLines = 2;

/// What the call in [snapshot] failed with, and the lines that may take: null
/// for all of one that says what to do, or what a server said.
({String text, int? lines})? _errorOf(
  AppLocalizations l10n,
  ChatVoiceModeSnapshot snapshot,
) {
  final message = snapshot.errorMessage;
  if (message == null) return null;
  return (
    text:
        voiceModeErrorText(
          l10n,
          kind: snapshot.errorKind,
          message: message,
          refusal: snapshot.refusal,
        ) ??
        message,
    lines: switch (snapshot.errorKind) {
      ChatVoiceModeError.onDeviceSttPowerSave ||
      ChatVoiceModeError.onDeviceSttPowerSaveUseServer ||
      ChatVoiceModeError.onDeviceSttFailed ||
      ChatVoiceModeError.onDeviceSttFailedUseServer ||
      ChatVoiceModeError.onDeviceSttLanguageMissing ||
      ChatVoiceModeError.voiceProviderNotSetUp ||
      ChatVoiceModeError.message => null,
      _ => _errorMaxLines,
    },
  );
}

/// The height of all of [text] at [width].
double _textHeight(
  BuildContext context,
  TextStyle style,
  String text,
  double width,
) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: _drawnStyle(context, style)),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    locale: Localizations.maybeLocaleOf(context),
  )..layout(maxWidth: width);
  final height = painter.height;
  painter.dispose();
  return height;
}

/// The lines the voice's words, and the line about the model, may take.
const int _captionMaxLines = 2;
const int _modelLineMaxLines = 2;

class _ExpandedVoicePanel extends ConsumerWidget {
  const _ExpandedVoicePanel({
    super.key,
    required this.snapshot,
    this.onGlass = false,
  });

  final ChatVoiceModeSnapshot snapshot;

  /// Whether the panel is the island's content, whose height is given: room
  /// for an error or the voice's caption sits under the header.
  final bool onGlass;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final controller = ref.read(chatVoiceModeControllerProvider.notifier);

    final oneLine = onGlass || controller.isRealtimeCall;
    final header = Row(
      children: [
        _StatusDot(snapshot: snapshot),
        const SizedBox(width: Spacing.sm),
        Expanded(
          child: _StateWithStopWork(
            request: snapshot.canStopWork ? snapshot.workRequest : null,
            stopping: snapshot.stoppingWork,
            onStopWork: controller.stopWork,
            state: _WaitingState(
              opensChat: snapshot.showsWaiting ? controller.collapse : null,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          _phaseLabel(
                            l10n,
                            snapshot,
                            ref.watch(callHoldTouchProvider),
                          ),
                          style: AppTypography.labelStyle.copyWith(
                            color: theme.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                          // The island's panel keeps room for one line, and in
                          // a realtime call Stop Work comes and goes beside it.
                          maxLines: oneLine ? 1 : null,
                          overflow: oneLine ? TextOverflow.ellipsis : null,
                        ),
                      ),
                      if (snapshot.showsWaiting)
                        Icon(
                          Platform.isIOS
                              ? CupertinoIcons.chevron_forward
                              : Icons.chevron_right,
                          color: theme.textPrimary,
                          size: IconSize.small,
                        ),
                    ],
                  ),
                  Text(
                    _formatElapsed(snapshot.elapsed),
                    style: AppTypography.small.copyWith(
                      color: theme.textSecondary,
                    ),
                    maxLines: oneLine ? 1 : null,
                  ),
                ],
              ),
            ),
          ),
        ),
        _AdaptiveVoiceAction(
          tooltip: l10n.voiceCallMinimize,
          onPressed: controller.collapse,
          icon: Platform.isIOS
              ? CupertinoIcons.chevron_down
              : Icons.keyboard_arrow_down_rounded,
          compact: true,
        ),
      ],
    );
    final failure = _errorOf(l10n, snapshot);
    // Android asks for the microphone again after a first refusal.
    final opensSettings = switch (snapshot.errorKind) {
      ChatVoiceModeError.speechRecognitionDenied => true,
      ChatVoiceModeError.microphoneDenied =>
        voiceInputRefusalNotice(
              l10n,
              ref.watch(_callRefusalProvider(snapshot.startedAt)).value,
            )?.opensSettings ??
            false,
      _ => false,
    };
    final error = failure == null
        ? null
        : opensSettings
        ? VoiceCallRefusedNotice(
            message: failure.text,
            style: Theme.of(context).textTheme.bodySmall!,
            onGlass: onGlass,
            onOpenSettings: () => unawaited(
              ref.read(voiceInputServiceProvider).openSystemSettings(),
            ),
          )
        : Text(
            failure.text,
            style: AppTypography.small.copyWith(
              color: Theme.of(context).colorScheme.error,
            ),
            maxLines: failure.lines,
            overflow: failure.lines == null ? null : TextOverflow.ellipsis,
          );
    final controls = LayoutBuilder(
      builder: (context, constraints) {
        final showStopSpeaking = snapshot.canStopSpeaking;
        final buttonCount = showStopSpeaking ? 5 : 4;
        final defaultWidth =
            buttonCount * TouchTarget.medium + (buttonCount - 1) * Spacing.sm;
        final tight =
            constraints.hasBoundedWidth && constraints.maxWidth < defaultWidth;
        final gap = tight ? Spacing.xs : Spacing.sm;
        final buttonSize = tight
            ? math.min(
                TouchTarget.medium,
                math.max(
                  TouchTarget.micro,
                  ((constraints.maxWidth - (buttonCount - 1) * gap) /
                          buttonCount)
                      .floorToDouble(),
                ),
              )
            : TouchTarget.medium;
        return Row(
          children: [
            // The three toggles draw native SF Symbols on iOS 26, which
            // animate each change of state.
            _MuteAction(
              snapshot: snapshot,
              controller: controller,
              tooltip: snapshot.isMuted ? l10n.unmute : l10n.mute,
              icon: snapshot.isMuted
                  ? (Platform.isIOS
                        ? CupertinoIcons.mic_slash_fill
                        : Icons.mic_off_rounded)
                  : (Platform.isIOS
                        ? CupertinoIcons.mic_fill
                        : Icons.mic_rounded),
              symbol: snapshot.isMuted ? 'mic.slash.fill' : 'mic.fill',
              symbolTransition: AdaptiveSymbolTransition.magic,
              targetSize: buttonSize,
            ),
            SizedBox(width: gap),
            _CircleAction(
              tooltip: snapshot.isSpeakerphoneEnabled
                  ? l10n.voiceCallSpeakerOff
                  : l10n.voiceCallSpeakerOn,
              icon: snapshot.isSpeakerphoneEnabled
                  ? (Platform.isIOS
                        ? CupertinoIcons.speaker_3_fill
                        : Icons.volume_up_rounded)
                  : (Platform.isIOS
                        ? CupertinoIcons.speaker_1
                        : Icons.volume_down_rounded),
              symbol: snapshot.isSpeakerphoneEnabled
                  ? 'speaker.wave.3.fill'
                  : 'speaker.wave.1',
              symbolTransition: AdaptiveSymbolTransition.replace,
              // The waves play while the assistant's voice does.
              symbolEffect: snapshot.phase == ChatVoiceModePhase.speaking
                  ? AdaptiveSymbolEffect.variableColor
                  : null,
              targetSize: buttonSize,
              onPressed: controller.toggleSpeakerphone,
            ),
            SizedBox(width: gap),
            _CircleAction(
              tooltip: snapshot.canResume
                  ? l10n.voiceCallResume
                  : l10n.voiceCallPause,
              icon: snapshot.canResume
                  ? (Platform.isIOS
                        ? CupertinoIcons.play_fill
                        : Icons.play_arrow_rounded)
                  : (Platform.isIOS
                        ? CupertinoIcons.pause_fill
                        : Icons.pause_rounded),
              symbol: snapshot.canResume ? 'play.fill' : 'pause.fill',
              symbolTransition: AdaptiveSymbolTransition.replace,
              targetSize: buttonSize,
              onPressed: snapshot.canResume
                  ? controller.resume
                  : (snapshot.canPause ? controller.pause : null),
            ),
            if (showStopSpeaking) ...[
              SizedBox(width: gap),
              _CircleAction(
                tooltip: l10n.voiceCallStopSpeaking,
                icon: Platform.isIOS
                    ? CupertinoIcons.forward_end_fill
                    : Icons.skip_next_rounded,
                targetSize: buttonSize,
                onPressed: controller.cancelSpeaking,
              ),
            ],
            const Spacer(),
            _CircleAction(
              tooltip: l10n.voiceCallEnd,
              destructive: true,
              icon: Platform.isIOS
                  ? CupertinoIcons.phone_down_fill
                  : Icons.call_end_rounded,
              targetSize: buttonSize,
              onPressed: controller.stop,
            ),
          ],
        );
      },
    );

    // A Standard call's reply is in the chat, and follows its speech below.
    final caption =
        controller.isRealtimeCall &&
            (snapshot.assistantPreview.trim().isNotEmpty ||
                snapshot.modelMissedWords)
        ? _VoiceCaption(snapshot: snapshot, onGlass: onGlass)
        : null;

    if (onGlass) {
      return Column(
        key: const ValueKey('voice-overlay-expanded'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          const SizedBox(height: Spacing.sm),
          // What is higher than the room there is scrolls rather than pushing
          // the controls.
          Expanded(
            child: SingleChildScrollView(
              // Each message from its beginning.
              key: ValueKey(failure?.text),
              primary: false,
              child: error ?? caption ?? const SizedBox.shrink(),
            ),
          ),
          const SizedBox(height: Spacing.md),
          controls,
        ],
      );
    }

    return DecoratedBox(
      key: const ValueKey('voice-overlay-expanded'),
      decoration: BoxDecoration(
        color: theme.cardBackground.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.cardBorder),
        boxShadow: ConduitShadows.messageBubble(context),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header,
            const SizedBox(height: Spacing.sm),
            if (controller.isRealtimeCall)
              _CaptionRoom(child: caption ?? _VoiceText(snapshot: snapshot))
            else
              _VoiceText(snapshot: snapshot),
            if (error != null) ...[const SizedBox(height: Spacing.xs), error],
            const SizedBox(height: Spacing.md),
            controls,
          ],
        ),
      ),
    );
  }
}

class _CollapsedVoicePill extends ConsumerWidget {
  const _CollapsedVoicePill({
    super.key,
    required this.snapshot,
    this.onGlass = false,
  });

  final ChatVoiceModeSnapshot snapshot;

  /// Whether the pill is the island's content, which has a fixed width: the
  /// status label then takes the room the island keeps for its longest one.
  final bool onGlass;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final controller = ref.read(chatVoiceModeControllerProvider.notifier);

    final label = Text(
      _phaseLabel(l10n, snapshot, ref.watch(callHoldTouchProvider)),
      style: AppTypography.labelStyle.copyWith(
        color: theme.textPrimary,
        fontWeight: FontWeight.w700,
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final row = Row(
      mainAxisSize: onGlass ? MainAxisSize.max : MainAxisSize.min,
      children: [
        _StatusDot(snapshot: snapshot, compact: true),
        const SizedBox(width: Spacing.sm),
        if (onGlass)
          Expanded(child: label)
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _pillLabelMaxWidth),
            child: label,
          ),
        const SizedBox(width: Spacing.sm),
        _AdaptiveVoiceAction(
          tooltip: l10n.voiceCallExpand,
          onPressed: controller.expand,
          icon: Platform.isIOS
              ? CupertinoIcons.chevron_up
              : Icons.keyboard_arrow_up_rounded,
          compact: true,
        ),
        const SizedBox(width: Spacing.xxs),
        _AdaptiveVoiceAction(
          tooltip: l10n.voiceCallEnd,
          onPressed: controller.stop,
          icon: Platform.isIOS
              ? CupertinoIcons.phone_down_fill
              : Icons.call_end_rounded,
          destructive: true,
          compact: true,
        ),
      ],
    );

    if (onGlass) {
      return KeyedSubtree(
        key: const ValueKey('voice-overlay-collapsed'),
        child: row,
      );
    }

    return Align(
      key: const ValueKey('voice-overlay-collapsed'),
      alignment: Alignment.center,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: _pillMinHeight),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.cardBackground.withValues(alpha: 0.96),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: theme.cardBorder),
            boxShadow: ConduitShadows.messageBubble(context),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              16,
              _pillVerticalPadding,
              10,
              _pillVerticalPadding,
            ),
            child: row,
          ),
        ),
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.snapshot, this.compact = false});

  final ChatVoiceModeSnapshot snapshot;
  final bool compact;

  /// The compact dot's side, in the pill.
  static const double compactExtent = 10;

  /// The room the full dot keeps for its largest pulse, in the panel.
  static const double envelopeExtent = 22;

  @override
  Widget build(BuildContext context) {
    final color = switch (snapshot.phase) {
      ChatVoiceModePhase.listening => context.conduitTheme.success,
      ChatVoiceModePhase.speaking => context.conduitTheme.accentGraphic,
      ChatVoiceModePhase.paused ||
      ChatVoiceModePhase.muted => context.conduitTheme.warning,
      ChatVoiceModePhase.error => Theme.of(context).colorScheme.error,
      _ => context.conduitTheme.textSecondary,
    };
    const baseSize = 14.0;
    const maxSize = envelopeExtent;
    final intensityScale =
        1.0 +
        (snapshot.intensity.clamp(0, 10).toDouble() / 10.0) *
            (maxSize / baseSize - 1.0);
    final coreSize = compact ? compactExtent : baseSize;
    final envelopeSize = compact ? coreSize : maxSize;

    return SizedBox.square(
      key: const ValueKey('voice-status-dot'),
      dimension: envelopeSize,
      child: Center(
        child: Transform.scale(
          key: const ValueKey('voice-status-dot-scale'),
          scale: compact || context.reduceMotion ? 1 : intensityScale,
          child: SizedBox.square(
            dimension: coreSize,
            child: DecoratedBox(
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          ),
        ),
      ),
    );
  }
}

/// What the voice of a realtime call says, and under it whom the user's latest
/// words did not reach: the chat's model was not asked, or works on without
/// them. Not announced: the call's microphone could
/// take a screen reader for the user.
class _VoiceCaption extends ConsumerWidget {
  const _VoiceCaption({required this.snapshot, required this.onGlass});

  final ChatVoiceModeSnapshot snapshot;
  final bool onGlass;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final model = ref.watch(selectedModelProvider)?.name;
    final words = snapshot.assistantPreview.trim();
    final sentence = snapshot.modelMissedWords
        ? l10n.voiceCallModelMissedWords
        : snapshot.answeredByVoice
        ? l10n.voiceCallAnsweredByVoice
        : null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (words.isNotEmpty)
          _LastLines(
            words,
            style:
                (onGlass ? AppTypography.small : AppTypography.bodyMediumStyle)
                    .copyWith(color: theme.textPrimary),
            lines: _captionMaxLines,
          ),
        if (sentence != null && model != null) ...[
          if (words.isNotEmpty) const SizedBox(height: Spacing.xxs),
          _ModelLine(
            sentence,
            model,
            style: AppTypography.small.copyWith(color: theme.textSecondary),
          ),
        ],
      ],
    );
  }
}

/// Every line as high as the next, whatever its script.
StrutStyle _evenLines(TextStyle style) =>
    StrutStyle.fromTextStyle(style, forceStrutHeight: true);

/// [style] as a [Text] in [context] draws it.
TextStyle _drawnStyle(BuildContext context, TextStyle style) =>
    DefaultTextStyle.of(context).style
        .merge(style)
        .withBoldText(MediaQuery.boldTextOf(context));

/// Measures what a [Text] in [context] draws in [_evenLines].
TextPainter _linesPainter(BuildContext context, TextStyle style) => TextPainter(
  strutStyle: _evenLines(style),
  textDirection: Directionality.of(context),
  textScaler: MediaQuery.textScalerOf(context),
  locale: Localizations.maybeLocaleOf(context),
);

/// The call's state, shortened for Stop Work beside it. The button is as wide
/// as its words, up to half the room, so that Minimize behind the two keeps
/// its place.
class _StateWithStopWork extends StatelessWidget {
  const _StateWithStopWork({
    required this.state,
    required this.request,
    required this.stopping,
    required this.onStopWork,
  });

  final Widget state;

  /// The request that can be stopped now.
  final int? request;

  /// Its stop was asked for already.
  final bool stopping;
  final Future<void> Function(int request) onStopWork;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Row(
      children: [
        Expanded(child: state),
        if (request case final request?)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Spacing.xs),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth / 2),
              child: _StopWorkButton(
                onPressed: stopping ? null : () => onStopWork(request),
              ),
            ),
          ),
      ],
    ),
  );
}

/// Stops the request the chat's model works on. Pressed, it is off until it is
/// known what came of that: the voice tells, and a request that goes on can be
/// stopped again. As high as the button beside it, so that the header stays as
/// it is.
class _StopWorkButton extends StatelessWidget {
  const _StopWorkButton({required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final opaque = conduitUsesOpaqueGlassFallback();
    return AdaptiveButton.child(
      onPressed: onPressed,
      style: opaque ? AdaptiveButtonStyle.filled : AdaptiveButtonStyle.glass,
      color: opaque ? theme.surfaceContainerHighest : null,
      size: AdaptiveButtonSize.small,
      minSize: const Size(TouchTarget.micro, TouchTarget.micro),
      padding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
      borderRadius: BorderRadius.circular(AppBorderRadius.circular),
      useSmoothRectangleBorder: false,
      child: Text(
        AppLocalizations.of(context)!.voiceCallStopWork,
        style: AppTypography.small.copyWith(
          color: onPressed == null
              ? theme.textPrimary.withValues(alpha: Alpha.disabled)
              : theme.textPrimary,
          fontWeight: FontWeight.w600,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// [sentence] about [model]. A long name is cut, so that the sentence around
/// it is read to its end.
class _ModelLine extends StatelessWidget {
  const _ModelLine(this.sentence, this.model, {required this.style});

  final String Function(String model) sentence;
  final String model;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final style = _drawnStyle(context, this.style);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = _linesPainter(context, style)
          ..maxLines = _modelLineMaxLines;
        bool fits(String name) {
          painter
            ..text = TextSpan(text: sentence(name), style: style)
            ..layout(maxWidth: constraints.maxWidth);
          return !painter.didExceedMaxLines;
        }

        var name = model;
        if (!fits(name)) {
          final characters = model.characters;
          String cut(int length) =>
              '${characters.take(length).toString().trimRight()}…';
          var fitting = 0;
          var tooLong = characters.length;
          while (tooLong - fitting > 1) {
            final middle = (fitting + tooLong) ~/ 2;
            fits(cut(middle)) ? fitting = middle : tooLong = middle;
          }
          name = cut(fitting);
        }
        painter.dispose();
        return Text(
          sentence(name),
          semanticsLabel: sentence(model),
          style: style,
          strutStyle: _evenLines(style),
          maxLines: _modelLineMaxLines,
          overflow: TextOverflow.ellipsis,
        );
      },
    );
  }
}

/// The last [lines] lines of [text], which follow what is being said. A screen
/// reader gets all of it.
class _LastLines extends StatelessWidget {
  const _LastLines(this.text, {required this.style, required this.lines});

  final String text;
  final TextStyle style;
  final int lines;

  @override
  Widget build(BuildContext context) {
    final style = _drawnStyle(context, this.style);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = _linesPainter(context, style)
          ..text = TextSpan(text: text, style: style)
          ..layout(maxWidth: constraints.maxWidth);
        final all = painter.computeLineMetrics();
        var from = 0;
        if (all.length > lines) {
          final first = all[all.length - lines];
          from = painter
              .getLineBoundary(
                painter.getPositionForOffset(
                  Offset(first.left + first.width / 2, first.baseline),
                ),
              )
              .start;
        }
        painter.dispose();
        // The lines before are left out, not clipped: marks may reach out of
        // their line.
        return Text(
          text.substring(from),
          semanticsLabel: text,
          style: style,
          strutStyle: _evenLines(style),
          maxLines: lines,
        );
      },
    );
  }
}

/// Room for the most a [_VoiceCaption] holds, so that nothing around it moves
/// as it comes and goes.
class _CaptionRoom extends StatelessWidget {
  const _CaptionRoom({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Visibility.maintain(
          visible: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Line breaks alone are as wide as nothing, and [child] with them.
              const SizedBox(width: double.infinity),
              Text(
                '\n' * (_captionMaxLines - 1),
                style: AppTypography.bodyMediumStyle,
                strutStyle: _evenLines(AppTypography.bodyMediumStyle),
              ),
              const SizedBox(height: Spacing.xxs),
              Text(
                '\n' * (_modelLineMaxLines - 1),
                style: AppTypography.small,
                strutStyle: _evenLines(AppTypography.small),
              ),
            ],
          ),
        ),
        Positioned.fill(
          child: Align(alignment: AlignmentDirectional.topStart, child: child),
        ),
      ],
    );
  }
}

class _VoiceText extends StatelessWidget {
  const _VoiceText({required this.snapshot});

  final ChatVoiceModeSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    if (snapshot.phase == ChatVoiceModePhase.speaking ||
        snapshot.phase == ChatVoiceModePhase.sending) {
      final spoken = snapshot.spokenResponse.trim();
      if (spoken.isEmpty) {
        return const SizedBox(height: 36);
      }
      return _KaraokeResponseBar(snapshot: snapshot);
    }

    final text = snapshot.transcript;
    if (text.trim().isEmpty) {
      return const SizedBox(height: 20);
    }

    return Text(
      text.trim(),
      style: AppTypography.bodyMediumStyle.copyWith(
        color: context.conduitTheme.textPrimary,
      ),
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _KaraokeResponseBar extends StatelessWidget {
  const _KaraokeResponseBar({required this.snapshot});

  final ChatVoiceModeSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final rawText = snapshot.spokenResponse;
    final text = rawText.trim();
    final leadingTrim = rawText.length - rawText.trimLeft().length;
    final adjustedStart = snapshot.spokenWordStart == null
        ? null
        : snapshot.spokenWordStart! - leadingTrim;
    final adjustedEnd = snapshot.spokenWordEnd == null
        ? null
        : snapshot.spokenWordEnd! - leadingTrim;
    final boldText = MediaQuery.boldTextOf(context);
    final baseStyle = AppTypography.bodyMediumStyle
        .copyWith(
          color: theme.textPrimary.withValues(alpha: Alpha.strong),
          fontWeight: FontWeight.w500,
          height: 1.25,
        )
        .withBoldText(boldText);
    final highlightStyle = baseStyle.copyWith(
      color: theme.buttonPrimaryText,
      backgroundColor: theme.buttonPrimary,
      fontWeight: boldTextWeight(FontWeight.w800, boldText: boldText),
    );

    return Semantics(
      label: text,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.surfaceContainerHighest.withValues(alpha: 0.78),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: theme.cardBorder.withValues(alpha: 0.75),
            width: BorderWidth.thin,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
          child: RichText(
            text: _karaokeTextSpan(
              text: text,
              baseStyle: baseStyle,
              highlightStyle: highlightStyle,
              start: adjustedStart,
              end: adjustedEnd,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textScaler: MediaQuery.textScalerOf(context),
          ),
        ),
      ),
    );
  }

  TextSpan _karaokeTextSpan({
    required String text,
    required TextStyle baseStyle,
    required TextStyle highlightStyle,
    required int? start,
    required int? end,
  }) {
    if (start == null ||
        end == null ||
        start < 0 ||
        end <= start ||
        start >= text.length) {
      return TextSpan(text: text, style: baseStyle);
    }

    final safeStart = start.clamp(0, text.length).toInt();
    final safeEnd = end.clamp(safeStart, text.length).toInt();
    return TextSpan(
      children: [
        if (safeStart > 0)
          TextSpan(text: text.substring(0, safeStart), style: baseStyle),
        TextSpan(
          text: text.substring(safeStart, safeEnd),
          style: highlightStyle,
        ),
        if (safeEnd < text.length)
          TextSpan(text: text.substring(safeEnd), style: baseStyle),
      ],
    );
  }
}

class _CircleAction extends StatelessWidget {
  const _CircleAction({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.symbol,
    this.symbolEffect,
    this.symbolTransition,
    this.destructive = false,
    this.targetSize,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final String? symbol;
  final AdaptiveSymbolEffect? symbolEffect;
  final AdaptiveSymbolTransition? symbolTransition;
  final bool destructive;
  final double? targetSize;

  @override
  Widget build(BuildContext context) {
    return _AdaptiveVoiceAction(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: icon,
      symbol: symbol,
      symbolEffect: symbolEffect,
      symbolTransition: symbolTransition,
      destructive: destructive,
      targetSize: targetSize,
    );
  }
}

/// Mutes and unmutes, and in a call that has it, listens while it is held.
class _MuteAction extends ConsumerWidget {
  const _MuteAction({
    required this.snapshot,
    required this.controller,
    required this.tooltip,
    required this.icon,
    required this.symbol,
    required this.symbolTransition,
    required this.targetSize,
  });

  final ChatVoiceModeSnapshot snapshot;
  final ChatVoiceModeController controller;
  final String tooltip;
  final IconData icon;
  final String symbol;
  final AdaptiveSymbolTransition symbolTransition;
  final double targetSize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final button = _CircleAction(
      tooltip: tooltip,
      icon: icon,
      symbol: symbol,
      symbolTransition: symbolTransition,
      targetSize: targetSize,
      onPressed: controller.toggleMute,
    );
    if (!snapshot.holdToTalk) return button;
    final touch = ref.read(callHoldTouchProvider.notifier);
    return Semantics(
      button: true,
      label: tooltip,
      onTap: controller.toggleMute,
      child: HoldToTalkArea(
        onBegin: controller.beginTalking,
        onEnd: (end, {required takenAway}) => controller.endTalking(end),
        onTouch: touch.set,
        child: button,
      ),
    );
  }
}

class _AdaptiveVoiceAction extends StatelessWidget {
  const _AdaptiveVoiceAction({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.symbol,
    this.symbolEffect,
    this.symbolTransition,
    this.destructive = false,
    this.compact = false,
    this.targetSize,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  /// An SF Symbol for [icon], drawn natively on iOS 26 so that it can
  /// animate; null keeps [icon] everywhere.
  final String? symbol;
  final AdaptiveSymbolEffect? symbolEffect;
  final AdaptiveSymbolTransition? symbolTransition;
  final bool destructive;
  final bool compact;
  final double? targetSize;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final usesOpaqueFallback = conduitUsesOpaqueGlassFallback();
    final size =
        targetSize ?? (compact ? TouchTarget.micro : TouchTarget.medium);
    final iconSize = compact ? IconSize.sm : IconSize.medium;
    final color = destructive ? Theme.of(context).colorScheme.error : null;
    final iconColor = onPressed == null
        ? theme.iconDisabled
        : destructive
        ? Theme.of(context).colorScheme.onError
        : theme.iconSecondary;

    return AdaptiveTooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        label: tooltip,
        child: AdaptiveButton.child(
          onPressed: onPressed,
          enabled: onPressed != null,
          style: usesOpaqueFallback
              ? AdaptiveButtonStyle.filled
              : destructive
              ? AdaptiveButtonStyle.filled
              : AdaptiveButtonStyle.glass,
          color: destructive
              ? Theme.of(context).colorScheme.error
              : usesOpaqueFallback
              ? theme.surfaceContainerHighest
              : color,
          size: compact ? AdaptiveButtonSize.small : AdaptiveButtonSize.medium,
          minSize: Size(size, size),
          padding: EdgeInsets.zero,
          borderRadius: BorderRadius.circular(AppBorderRadius.circular),
          useSmoothRectangleBorder: false,
          child: switch (symbol) {
            final symbol? => AdaptiveSymbolIcon(
              symbol: symbol,
              fallbackIcon: icon,
              size: iconSize,
              color: iconColor,
              semanticLabel: tooltip,
              effect: symbolEffect,
              transition: symbolTransition,
            ),
            null => Icon(
              icon,
              size: iconSize,
              color: iconColor,
              semanticLabel: tooltip,
            ),
          },
        ),
      ),
    );
  }
}

String _phaseLabel(
  AppLocalizations l10n,
  ChatVoiceModeSnapshot snapshot,
  HoldToTalkTouch touch,
) {
  if (touch == HoldToTalkTouch.beside && snapshot.isHeld) {
    return l10n.voiceHoldBeside;
  }
  if (snapshot.isMuted) {
    return snapshot.holdToTalk ? l10n.voiceHoldToTalk : l10n.voiceCallMuted;
  }
  if (touch == HoldToTalkTouch.onButton &&
      snapshot.phase == ChatVoiceModePhase.listening) {
    return l10n.voiceCallHoldRelease;
  }
  if (snapshot.showsWaiting) return l10n.notificationWaitingBody;
  return switch (snapshot.phase) {
    ChatVoiceModePhase.idle => l10n.voiceCallReady,
    ChatVoiceModePhase.starting => l10n.voiceCallConnecting,
    ChatVoiceModePhase.listening => l10n.voiceCallListening,
    ChatVoiceModePhase.sending => l10n.voiceCallProcessing,
    ChatVoiceModePhase.speaking => l10n.voiceCallSpeaking,
    ChatVoiceModePhase.paused => l10n.voiceCallPaused,
    ChatVoiceModePhase.muted => l10n.voiceCallMuted,
    ChatVoiceModePhase.ending => l10n.voiceCallDisconnected,
    ChatVoiceModePhase.ended => l10n.voiceCallDisconnected,
    ChatVoiceModePhase.error => l10n.error,
  };
}

String _formatElapsed(Duration duration) {
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  final hours = duration.inHours;
  if (hours > 0) {
    return '$hours:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}
