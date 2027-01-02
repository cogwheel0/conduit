
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/chat/voice_mode/chat_voice_mode_overlay.dart';
import 'package:conduit/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show conduitAdaptiveToolbarHeightOf;
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show selectedModelProvider;
import 'package:cupertino_native_better/cupertino_native_better.dart'
    show
        CNFloatingIsland,
        CNIcon,
        CNSymbolEffectType,
        CNSymbolReplaceTransition;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/floating_island.dart';
import '../../../support/native_platform_views.dart';

void main() {
  testWidgets('inactive overlay does not collapse a loose Stack', (
    tester,
  ) async {
    const stackKey = Key('chat-stack');
    const bodyKey = Key('chat-body');

    await tester.pumpWidget(
      const ProviderScope(
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 300,
              height: 500,
              child: Align(
                alignment: Alignment.topLeft,
                child: Stack(
                  key: stackKey,
                  children: [
                    Positioned.fill(
                      child: ColoredBox(key: bodyKey, color: Colors.black),
                    ),
                    ChatVoiceModeOverlay(bottomOffset: 0),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byKey(stackKey)), const Size(300, 500));
    expect(tester.getSize(find.byKey(bodyKey)), const Size(300, 500));
  });

  testWidgets('the microphone button is held to talk where the call has that, '
      'says what letting go does, and stays a toggle to VoiceOver', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    const muted = ChatVoiceModeSnapshot(
      phase: ChatVoiceModePhase.muted,
      isMuted: true,
      holdToTalk: true,
    );
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(muted),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildActiveHarness(container));
    await tester.pumpAndSettle();
    final controller = container.read(chatVoiceModeControllerProvider.notifier)
        as _TestVoiceModeController;
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatVoiceModeOverlay)),
    )!;
    expect(find.text(l10n.voiceHoldToTalk), findsOneWidget);
    final button = tester.getCenter(find.byIcon(Icons.mic_off_rounded));

    Future<void> hold({
      Offset? slide,
      bool cancel = false,
      bool tooLong = false,
    }) async {
      final finger = await tester.startGesture(button);
      controller.update(
        const ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.listening,
          holdToTalk: true,
          isHeld: true,
        ),
      );
      await tester.pump();
      expect(find.text(l10n.voiceCallHoldRelease), findsOneWidget);
      if (slide != null) {
        await finger.moveBy(slide);
        await tester.pump();
        expect(find.text(l10n.voiceHoldBeside), findsOneWidget);
      }
      if (tooLong) {
        // What was said has gone: letting go throws nothing away any more.
        controller.update(muted);
        await tester.pump();
        expect(find.text(l10n.voiceHoldBeside), findsNothing);
        expect(find.text(l10n.voiceHoldToTalk), findsOneWidget);
      }
      const after = Duration(seconds: 1);
      await (cancel
          ? finger.cancel(timeStamp: after)
          : finger.up(timeStamp: after));
      controller.update(muted);
      await tester.pumpAndSettle();
      expect(find.text(l10n.voiceHoldToTalk), findsOneWidget);
    }

    await hold();
    await hold(slide: const Offset(0, -200));
    await hold(cancel: true);
    await hold(slide: const Offset(0, -200), tooLong: true);
    expect(controller.asked, [
      ...['talk', 'send'],
      ...['talk', 'discard'],
      ...['talk', 'discard'],
      ...['talk', 'discard'],
    ]);

    controller.asked.clear();
    tester.semantics.tap(find.semantics.byLabel(l10n.unmute));
    expect(controller.asked, ['mute']);
    controller
      ..asked.clear()
      ..update(muted.copyWith(holdToTalk: false));
    await tester.pumpAndSettle();
    expect(find.text(l10n.voiceCallMuted), findsOneWidget);
    await tester.tapAt(button);
    expect(controller.asked, ['mute']);
    semantics.dispose();
  });

  testWidgets('live transcript updates directly and intensity avoids layout', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(
            const ChatVoiceModeSnapshot(
              phase: ChatVoiceModePhase.speaking,
              spokenResponse: 'First partial',
              intensity: 0,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildActiveHarness(container));
    final controller = container.read(
      chatVoiceModeControllerProvider.notifier,
    ) as _TestVoiceModeController;
    final dotFinder = find.byKey(const ValueKey('voice-status-dot'));
    final scaleFinder = find.byKey(const ValueKey('voice-status-dot-scale'));
    final initialSize = tester.getSize(dotFinder);
    expect(find.text('First partial', findRichText: true), findsOneWidget);
    expect(
      find.byKey(const ValueKey('voice-mode-surface-switcher')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('voice-overlay-expanded')),
        matching: find.byType(AnimatedSwitcher),
      ),
      findsNothing,
    );

    controller.update(
      const ChatVoiceModeSnapshot(
        phase: ChatVoiceModePhase.speaking,
        spokenResponse: 'Second partial',
        intensity: 10,
      ),
    );
    await tester.pump();

    expect(find.text('Second partial', findRichText: true), findsOneWidget);
    expect(tester.getSize(dotFinder), initialSize);
    expect(
      tester.widget<Transform>(scaleFinder).transform.getMaxScaleOnAxis(),
      greaterThan(1),
    );
  });

  testWidgets('an answer that waits in the chat is said in the state line, '
      'which opens the chat', (tester) async {
    const waits = ChatVoiceModeSnapshot(
      phase: ChatVoiceModePhase.sending,
      waitsInChat: true,
    );
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(waits),
        ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      chatVoiceModeControllerProvider.notifier,
    ) as _TestVoiceModeController;

    await tester.pumpWidget(_buildActiveHarness(container));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatVoiceModeOverlay)),
    )!;
    final line = find.text(l10n.notificationWaitingBody);
    expect(line, findsOneWidget);
    expect(find.text(l10n.voiceCallProcessing), findsNothing);
    final chevron = find.byIcon(Icons.chevron_right);
    expect(chevron, findsOneWidget);

    await tester.tap(line);
    await tester.pumpAndSettle();
    expect(
      container.read(chatVoiceModeControllerProvider).isCollapsed,
      isTrue,
    );
    expect(line, findsOneWidget);
    expect(chevron, findsNothing);

    controller.update(const ChatVoiceModeSnapshot(
      phase: ChatVoiceModePhase.sending,
    ));
    await tester.pumpAndSettle();
    expect(chevron, findsNothing);
    await tester.tap(find.text(l10n.voiceCallProcessing));
    await tester.pumpAndSettle();
    expect(
      container.read(chatVoiceModeControllerProvider).isCollapsed,
      isFalse,
    );

    controller.update(waits.copyWith(
      phase: ChatVoiceModePhase.paused,
    ));
    await tester.pumpAndSettle();
    expect(find.text(l10n.voiceCallPaused), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('at the largest text the line that an answer waits shortens, '
      'and its chevron stays beside it', (tester) async {
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(const ChatVoiceModeSnapshot(
            phase: ChatVoiceModePhase.sending,
            waitsInChat: true,
          )),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildActiveHarness(
      container,
      textScaler: const TextScaler.linear(3.1),
      width: 320,
    ));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatVoiceModeOverlay)),
    )!;
    final words = tester.getRect(find.text(l10n.notificationWaitingBody));
    final chevron = tester.getRect(find.byIcon(Icons.chevron_right));
    final minimize = tester.getRect(
      find.byIcon(Icons.keyboard_arrow_down_rounded),
    );
    expect(chevron.left, greaterThanOrEqualTo(words.right));
    expect(chevron.right, lessThanOrEqualTo(minimize.left));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an error is shown by its kind, never as an exception text', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(
            const ChatVoiceModeSnapshot(
              phase: ChatVoiceModePhase.error,
              errorMessage: 'Microphone permission denied.',
              errorKind: ChatVoiceModeError.microphoneDenied,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildActiveHarness(container));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatVoiceModeOverlay)),
    )!;

    expect(find.text(l10n.microphonePermissionDenied), findsOneWidget);

    final controller = container.read(
      chatVoiceModeControllerProvider.notifier,
    ) as _TestVoiceModeController;
    controller.update(
      const ChatVoiceModeSnapshot(
        phase: ChatVoiceModePhase.error,
        errorMessage: 'SocketException: connection refused',
        errorKind: ChatVoiceModeError.other,
      ),
    );
    await tester.pump();

    expect(find.text('SocketException: connection refused'), findsNothing);
    expect(find.text(l10n.voiceCallFailed), findsOneWidget);

    controller.update(
      const ChatVoiceModeSnapshot(
        phase: ChatVoiceModePhase.error,
        errorMessage: 'The server could not answer.',
        errorKind: ChatVoiceModeError.message,
      ),
    );
    await tester.pump();

    expect(find.text('The server could not answer.'), findsOneWidget);
  });

  for (final ios26 in [false, true]) {
    testWidgets('a call refused the microphone offers Open Settings once only '
        'they can undo it${ios26 ? ', in the iOS 26 island' : ''}', (
      tester,
    ) async {
      if (ios26) useNativeIOS26();
      final voice = _RefusedVoice();
      ChatVoiceModeSnapshot failed(int start) => ChatVoiceModeSnapshot(
        phase: ChatVoiceModePhase.error,
        startedAt: DateTime.utc(2026, 1, 1, 0, start),
        errorMessage: 'Microphone permission denied.',
        errorKind: ChatVoiceModeError.microphoneDenied,
      );
      final container = ProviderContainer(
        overrides: [
          voiceInputServiceProvider.overrideWithValue(voice),
          chatVoiceModeControllerProvider.overrideWith(
            () => _TestVoiceModeController(failed(1)),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildActiveHarness(container));
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(ChatVoiceModeOverlay)),
      )!;
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      ) as _TestVoiceModeController;
      final button = find.widgetWithText(AdaptiveButton, l10n.openSettings);
      expect(find.text(l10n.microphonePermissionDenied), findsOneWidget);
      expect(button, findsNothing, reason: 'the next call asks again');

      voice.refused = VoiceInputRefusal.microphone;
      controller.update(failed(2));
      await tester.pumpAndSettle();
      expect(find.text(l10n.microphonePermissionDenied), findsOneWidget);
      if (ios26) expectOnFloatingIslandGlass(tester, button);
      tester.widget<AdaptiveButton>(button).onPressed!();
      expect(voice.settingsOpened, 1);

      // Speech recognition is named only by a call that was refused it: one
      // that failed otherwise says so, though it is refused as well.
      voice.refused = VoiceInputRefusal.speechRecognition;
      for (final (kind, named) in [
        (ChatVoiceModeError.speechRecognitionDenied, findsOneWidget),
        (ChatVoiceModeError.other, findsNothing),
      ]) {
        controller.update(
          ChatVoiceModeSnapshot(
            phase: ChatVoiceModePhase.error,
            startedAt: DateTime.utc(2026, 1, 1, 0, 3),
            errorMessage: 'Speech could not start',
            errorKind: kind,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(l10n.speechRecognitionPermissionDenied), named);
        expect(button, named);
      }
      expect(find.text(l10n.voiceCallFailed), findsOneWidget);

      controller.update(
        const ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.error,
          errorMessage: 'Voice services timed out.',
          errorKind: ChatVoiceModeError.timeout,
        ),
      );
      await tester.pumpAndSettle();
      expect(button, findsNothing);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(
      ios26 ? TargetPlatform.iOS : TargetPlatform.android,
    ));
  }

  testWidgets('reduced motion makes voice surface changes spatially static', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(
            const ChatVoiceModeSnapshot(
              phase: ChatVoiceModePhase.listening,
              intensity: 10,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      _buildActiveHarness(container, disableAnimations: true),
    );

    final switcher = tester.widget<AnimatedSwitcher>(
      find.byKey(const ValueKey('voice-mode-surface-switcher')),
    );
    final size = tester.widget<AnimatedSize>(
      find.byKey(const ValueKey('voice-mode-surface-size')),
    );
    final scale = tester.widget<Transform>(
      find.byKey(const ValueKey('voice-status-dot-scale')),
    );
    expect(switcher.duration, Duration.zero);
    expect(size.duration, Duration.zero);
    expect(size.clipBehavior, Clip.none);
    expect(scale.transform.getMaxScaleOnAxis(), 1);
  });

  testWidgets(
    'shows Stop Speaking only while speaking and invokes cancelSpeaking',
    (tester) async {
      final container = ProviderContainer(
        overrides: [
          chatVoiceModeControllerProvider.overrideWith(
            () => _TestVoiceModeController(
              const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.listening),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildActiveHarness(container));
      final l10n = AppLocalizations.of(
        tester.element(find.byType(ChatVoiceModeOverlay)),
      )!;
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      ) as _TestVoiceModeController;

      Finder stopSpeakingButton() => find.descendant(
        of: find.byWidgetPredicate(
          (widget) =>
              widget is AdaptiveTooltip &&
              widget.message == l10n.voiceCallStopSpeaking,
        ),
        matching: find.byType(AdaptiveButton),
      );

      for (final phase in const [
        ChatVoiceModePhase.listening,
        ChatVoiceModePhase.sending,
        ChatVoiceModePhase.paused,
        ChatVoiceModePhase.muted,
      ]) {
        controller.update(
          ChatVoiceModeSnapshot(
            phase: phase,
            isMuted: phase == ChatVoiceModePhase.muted,
          ),
        );
        await tester.pump();
        expect(stopSpeakingButton(), findsNothing);
      }

      controller.update(
        const ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.speaking,
          spokenResponse: 'Reading the answer aloud.',
        ),
      );
      await tester.pump();

      expect(stopSpeakingButton(), findsOneWidget);
      await tester.tap(stopSpeakingButton());
      await tester.pump();

      expect(controller.cancelSpeakingCalls, 1);

      controller.update(
        const ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.muted,
          isMuted: true,
          isSpeaking: true,
          spokenResponse: 'Still speaking while muted.',
        ),
      );
      await tester.pump();

      expect(stopSpeakingButton(), findsOneWidget);
      await tester.tap(stopSpeakingButton());
      await tester.pump();

      expect(controller.cancelSpeakingCalls, 2);
    },
  );

  testWidgets('speaking controls fit a 320px viewport without overflow', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          () => _TestVoiceModeController(
            const ChatVoiceModeSnapshot(
              phase: ChatVoiceModePhase.speaking,
              spokenResponse: 'Reading the answer aloud.',
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildActiveHarness(container, width: 320));
    await tester.pump();

    expect(tester.takeException(), isNull);
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatVoiceModeOverlay)),
    )!;
    final panelRect = tester.getRect(
      find.byKey(const ValueKey('voice-overlay-expanded')),
    );
    final endRect = tester.getRect(
      find.descendant(
        of: find.byWidgetPredicate(
          (widget) =>
              widget is AdaptiveTooltip && widget.message == l10n.voiceCallEnd,
        ),
        matching: find.byType(AdaptiveButton),
      ),
    );
    expect(endRect.right, lessThanOrEqualTo(panelRect.right));
  });

  testWidgets(
    'iOS 26 toggles animate their native symbols in place as the call changes',
    (tester) async {
      stubNativePlatformViews();
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final container = ProviderContainer(
        overrides: [
          chatVoiceModeControllerProvider.overrideWith(
            () => _TestVoiceModeController(
              const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.listening),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_buildActiveHarness(container));
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      ) as _TestVoiceModeController;
      // Mute, speaker and pause, in that order. Minimize and End never change,
      // so they keep Flutter icons rather than a platform view each.
      final icons = find.byType(CNIcon);
      CNIcon icon(int index) => tester.widget<CNIcon>(icons.at(index));
      final views = [for (var i = 0; i < 3; i++) tester.state(icons.at(i))];

      expect(icons, findsNWidgets(3));
      expect(icon(0).symbol!.name, 'mic.fill');
      expect(icon(0).replaceTransition, CNSymbolReplaceTransition.magic);
      expect(icon(1).symbol!.name, 'speaker.wave.1');
      expect(icon(1).replaceTransition, CNSymbolReplaceTransition.replace);
      expect(icon(1).effect, isNull);
      expect(icon(2).symbol!.name, 'pause.fill');
      expect(icon(2).replaceTransition, CNSymbolReplaceTransition.replace);

      controller.update(
        const ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.speaking,
          spokenResponse: 'Here is the forecast.',
          isSpeakerphoneEnabled: true,
        ),
      );
      await tester.pump();

      expect(icon(1).symbol!.name, 'speaker.wave.3.fill');
      expect(icon(1).effect?.type, CNSymbolEffectType.variableColor);

      controller.update(
        const ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.muted,
          isMuted: true,
          isSpeakerphoneEnabled: true,
        ),
      );
      await tester.pump();

      expect(icon(0).symbol!.name, 'mic.slash.fill');
      expect(icon(1).effect, isNull);
      expect(icon(2).symbol!.name, 'play.fill');
      // A replace transition plays only inside the view that showed the old
      // symbol, so each toggle must update its view rather than replace it.
      expect([for (var i = 0; i < 3; i++) tester.state(icons.at(i))], views);
      await tester.pump(const Duration(milliseconds: 500));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final (ios26, scale) in [
    (false, 1.0),
    (false, 2.0),
    (true, 1.0),
    (true, 2.0),
  ]) {
    testWidgets(
      'a realtime call shows what its voice says, and when it answered by '
      'itself, ${ios26 ? 'in the island, ' : ''}at $scale text',
      (tester) async {
        if (ios26) useNativeIOS26();
        const reply =
            "I've created the note about the shelf on the balcony, with the "
            'length, the depth and the height of every board you told me, and '
            'a list of the screws that are still missing.';
        const said = ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.speaking,
          assistantPreview: reply,
          isSpeaking: true,
        );
        const own = ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.listening,
          transcript: 'Create a note about the shelf',
          assistantPreview: reply,
          answeredByVoice: true,
        );
        final controller = _TestVoiceModeController(said)..isRealtimeCall = true;
        final container = ProviderContainer(
          overrides: [
            chatVoiceModeControllerProvider.overrideWith(() => controller),
            selectedModelProvider.overrideWithValue(
              const Model(id: 'kestrel', name: 'Kestrel 8B Instruct Preview'),
            ),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          _buildActiveHarness(container, textScaler: TextScaler.linear(scale)),
        );
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(ChatVoiceModeOverlay)),
        )!;
        // A screen reader gets the whole name.
        final sentence = l10n.voiceCallAnsweredByVoice(
          'Kestrel 8B Instruct Preview',
        );
        final line = find.byWidgetPredicate(
          (widget) => widget is Text && widget.semanticsLabel == sentence,
        );
        final words = find.byWidgetPredicate(
          (widget) => widget is Text && widget.semanticsLabel == reply,
        );
        RenderParagraph paragraph(Finder text) => tester.renderObject(
          find.descendant(of: text, matching: find.byType(RichText)),
        );
        final end = find.byWidgetPredicate(
          (widget) =>
              widget is AdaptiveTooltip && widget.message == l10n.voiceCallEnd,
        );
        expect(words, findsOneWidget);
        expect(line, findsNothing);

        // Muted, the user hears it go on, and still reads it.
        controller.update(
          said.copyWith(phase: ChatVoiceModePhase.muted, isMuted: true),
        );
        await tester.pumpAndSettle();
        expect(words, findsOneWidget);

        // Everything stays where it is as the line comes and goes.
        controller.update(
          const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.listening),
        );
        await tester.pumpAndSettle();
        Rect at(Finder what) => tester.getRect(what);
        Finder dot() => find.byKey(const ValueKey('voice-status-dot'));
        final panel = at(find.byKey(const ValueKey('voice-overlay-expanded')));
        final minimize = find.byWidgetPredicate(
          (widget) =>
              widget is AdaptiveTooltip &&
              widget.message == l10n.voiceCallMinimize,
        );
        final before = (at(dot()), at(minimize), at(end));
        void nothingMoved() {
          expect(
            at(find.byKey(const ValueKey('voice-overlay-expanded'))),
            panel,
          );
          expect((at(dot()), at(minimize), at(end)), before);
        }

        controller.update(own);
        await tester.pumpAndSettle();
        expect(words, findsOneWidget);
        expect(line, findsOneWidget);
        // Text without room to paint in is found all the same.
        for (final shown in [words, line]) {
          expect(at(shown).width, greaterThan(panel.width / 2));
        }
        // Of a long reply its end is seen, two lines of it, over the line.
        final lastLines = tester.widget<Text>(words).data!;
        expect(reply, endsWith(lastLines));
        expect(lastLines.length, lessThan(reply.length));
        expect(paragraph(words).didExceedMaxLines, isFalse);
        expect(at(words).bottom, lessThan(at(line).top));
        // The test font is too wide for the whole name: it is cut, and what is
        // said of it is not.
        final drawn = tester.widget<Text>(line).data!;
        expect(drawn, startsWith('Answered by the voice. '));
        expect(drawn, endsWith("… wasn't asked."));
        if (scale == 1) {
          expect(drawn, contains('Kestrel'));
          expect(paragraph(line).didExceedMaxLines, isFalse);
        }
        expect(tester.takeException(), isNull);
        nothingMoved();
        expect(at(line).bottom, lessThanOrEqualTo(at(end).top));

        // A phone call holds this one: words and line stay together.
        controller.update(own.copyWith(phase: ChatVoiceModePhase.paused));
        await tester.pumpAndSettle();
        expect(words, findsOneWidget);
        expect(line, findsOneWidget);

        controller.update(
          const ChatVoiceModeSnapshot(
            phase: ChatVoiceModePhase.listening,
            transcript: 'And one about the table',
          ),
        );
        await tester.pumpAndSettle();
        expect(line, findsNothing);
        nothingMoved();

        // While the chat's model works, its request can be stopped, and the
        // call says when that model did not get what was said.
        const working = ChatVoiceModeSnapshot(
          phase: ChatVoiceModePhase.sending,
          transcript: 'No, stop',
          canStopWork: true,
          workRequest: 3,
        );
        final stopWork = find.widgetWithText(
          AdaptiveButton,
          l10n.voiceCallStopWork,
        );
        final missed = find.byWidgetPredicate(
          (widget) =>
              widget is Text &&
              widget.semanticsLabel ==
                  l10n.voiceCallModelMissedWords('Kestrel 8B Instruct Preview'),
        );
        expect(stopWork, findsNothing);
        controller.update(working);
        await tester.pumpAndSettle();
        expect(stopWork, findsOneWidget);
        expect(missed, findsNothing);
        nothingMoved();
        controller.update(working.copyWith(modelMissedWords: true));
        await tester.pumpAndSettle();
        expect(missed, findsOneWidget);
        expect(line, findsNothing);
        expect(at(missed).bottom, lessThanOrEqualTo(at(end).top));
        expect(at(missed).overlaps(at(stopWork)), isFalse);
        expect(at(stopWork).right, lessThanOrEqualTo(at(minimize).left));
        expect(tester.takeException(), isNull);
        nothingMoved();
        // It stays while the voice speaks or the user is muted.
        for (final phase in [
          ChatVoiceModePhase.speaking,
          ChatVoiceModePhase.muted,
          ChatVoiceModePhase.paused,
        ]) {
          controller.update(working.copyWith(phase: phase));
          await tester.pumpAndSettle();
          expect(stopWork, findsOneWidget, reason: phase.name);
        }
        // Pressed, it is off until it is known what came of it, also when the
        // call was minimized meanwhile.
        bool on() => tester.widget<AdaptiveButton>(stopWork).onPressed != null;
        Future<void> press() async {
          await tester.tap(stopWork);
          controller.update(controller.state.copyWith(stoppingWork: true));
          await tester.pumpAndSettle();
        }

        await press();
        expect(controller.stoppedWork, [3]);
        expect(on(), isFalse);
        nothingMoved();
        for (final collapsed in [true, false]) {
          controller.update(controller.state.copyWith(isCollapsed: collapsed));
          await tester.pumpAndSettle();
        }
        expect(on(), isFalse);
        controller.update(controller.state.copyWith(stoppingWork: false));
        await tester.pumpAndSettle();
        expect(on(), isTrue);
        // The next request can be stopped at once.
        await press();
        controller.update(working.copyWith(workRequest: () => 4));
        await tester.pumpAndSettle();
        expect(on(), isTrue);
        await press();
        expect(controller.stoppedWork, [3, 3, 4]);
        expect(on(), isFalse);

        // An error is told instead of it in the island, and beside it else.
        controller.update(
          own.copyWith(
            errorMessage: 'The line dropped.',
            errorKind: ChatVoiceModeError.message,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('The line dropped.'), findsOneWidget);
        expect(line, ios26 ? findsNothing : findsOneWidget);

        // A Standard call leaves its reply to the chat.
        controller
          ..isRealtimeCall = false
          ..update(said);
        await tester.pumpAndSettle();
        expect(words, findsNothing);
      },
      variant: ios26
          ? TargetPlatformVariant.only(TargetPlatform.iOS)
          : const DefaultTestVariant(),
    );
  }

  group('iOS 26 island', () {
    // A transcript, a reply and an error past the lines they may take.
    const transcript =
        'Please remind me to water the fern on the balcony tomorrow morning, '
        'then check whether the tomato seedlings need a bigger pot, and add '
        'potting soil, twine and a small watering can to the shopping list.';
    const reply =
        'The fern gets a reminder at eight tomorrow, and potting soil, twine '
        'and a small watering can are on the shopping list for Saturday.';
    const error =
        'The garden planner could not save the reminder because the shared '
        'list is read-only for this account; ask its owner for edit access.';
    const quiet = ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.listening);
    const listening = ChatVoiceModeSnapshot(
      phase: ChatVoiceModePhase.listening,
      transcript: transcript,
      errorMessage: error,
      errorKind: ChatVoiceModeError.message,
    );
    const speaking = ChatVoiceModeSnapshot(
      phase: ChatVoiceModePhase.speaking,
      spokenResponse: reply,
      spokenWordStart: 4,
      spokenWordEnd: 8,
      errorMessage: error,
      errorKind: ChatVoiceModeError.message,
    );

    Finder action(String tooltip) => find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is AdaptiveTooltip && widget.message == tooltip,
      ),
      matching: find.byType(AdaptiveButton),
    );

    /// Expects the panel to leave the transcript and the reply to the chat
    /// and to fit the error on the glass between the header and the
    /// controls.
    void expectErrorFitsWithoutCallText(
      WidgetTester tester,
      AppLocalizations l10n,
    ) {
      expect(find.text(transcript), findsNothing);
      expect(find.text(reply, findRichText: true), findsNothing);
      final controlsTop = tester.getRect(action(l10n.voiceCallEnd)).top;
      expectOnFloatingIslandGlass(tester, find.text(error));
      expect(
        tester.getRect(find.text(error)).bottom,
        lessThanOrEqualTo(controlsTop),
      );
      expectOnFloatingIslandGlass(tester, action(l10n.voiceCallEnd));
    }

    String refused(AppLocalizations l10n, String words) =>
        '${l10n.voiceCallFailed}\n'
        '${l10n.answerErrorServerSays('Harbour', words)}';

    /// Expects the panel on the screen, below its bar, with the state, the way
    /// to make it small, and the controls on it.
    void expectPanelInReach(WidgetTester tester, AppLocalizations l10n) {
      expect(
        floatingIslandGlass(tester).top,
        greaterThanOrEqualTo(_barBottom(tester)),
      );
      for (final tooltip in [
        l10n.voiceCallMinimize,
        l10n.mute,
        l10n.voiceCallEnd,
      ]) {
        expectOnFloatingIslandGlass(tester, action(tooltip));
      }
    }

    /// Shows the error about the Voice Provider, and why a server took no call,
    /// with what it said. All of each can be read, scrolled where there is no
    /// more room.
    Future<void> expectLongErrorsReadToTheirEnd(
      WidgetTester tester,
      AppLocalizations l10n,
      _TestVoiceModeController controller, {
      required bool scrolls,
    }) async {
      for (final (kind, text) in [
        (ChatVoiceModeError.voiceProviderNotSetUp, l10n.voiceProviderNotSetUp),
        (
          ChatVoiceModeError.message,
          refused(l10n, 'Check model, voice, and transcription model. ' * 2),
        ),
      ]) {
        controller.update(
          ChatVoiceModeSnapshot(
            phase: ChatVoiceModePhase.error,
            errorMessage: text,
            errorKind: kind,
          ),
        );
        await tester.pumpAndSettle();
        expectPanelInReach(tester, l10n);
        final sentence = find.text(text);
        expect(
          tester
              .renderObject<RenderParagraph>(
                find.descendant(of: sentence, matching: find.byType(RichText)),
              )
              .didExceedMaxLines,
          isFalse,
        );
        final position = Scrollable.of(tester.element(sentence)).position;
        expect(position.maxScrollExtent > 0, scrolls, reason: text);
        if (!scrolls) continue;
        final glass = floatingIslandGlass(tester);
        await tester.fling(
          find.ancestor(
            of: sentence,
            matching: find.byType(SingleChildScrollView),
          ),
          const Offset(0, -3000),
          5000,
        );
        await tester.pumpAndSettle();
        expect(floatingIslandGlass(tester), glass);
        expect(
          tester.getRect(sentence).bottom,
          lessThanOrEqualTo(tester.getRect(action(l10n.voiceCallEnd)).top),
        );
      }
    }

    testWidgets(
      'morphs between the pill and a panel that keeps room for an error but '
      'leaves the call text to the chat',
      (tester) async {
        useNativeIOS26();
        final container = ProviderContainer(
          overrides: [
            chatVoiceModeControllerProvider.overrideWith(
              () => _TestVoiceModeController(quiet),
            ),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(_buildActiveHarness(container));
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(ChatVoiceModeOverlay)),
        )!;
        final controller = container.read(
          chatVoiceModeControllerProvider.notifier,
        ) as _TestVoiceModeController;

        // The panel spans the composer's width with room to spare while the
        // call is quiet.
        final island = tester.state(find.byType(CNFloatingIsland));
        final panel = floatingIslandGlass(tester);
        expect(floatingIsland(tester).isExpanded, isTrue);
        expect(panel.width, 402 - 2 * Spacing.inputPadding);

        // Nothing that comes and goes in a call resizes it, nor does a short
        // error.
        for (final snapshot in [
          for (final phase in [
            ChatVoiceModePhase.sending,
            ChatVoiceModePhase.speaking,
            ChatVoiceModePhase.listening,
          ])
            ChatVoiceModeSnapshot(phase: phase, transcript: transcript),
          const ChatVoiceModeSnapshot(
            phase: ChatVoiceModePhase.error,
            errorMessage: 'no speech',
            errorKind: ChatVoiceModeError.noSpeech,
          ),
        ]) {
          controller.update(snapshot);
          await tester.pumpAndSettle();
          expect(floatingIslandGlass(tester), panel);
        }
        // Heard and spoken text never shows.
        for (final snapshot in [listening, speaking]) {
          controller.update(snapshot);
          await tester.pumpAndSettle();
          expect(tester.state(find.byType(CNFloatingIsland)), same(island));
          expectErrorFitsWithoutCallText(tester, l10n);
        }
        // A longer one makes the panel higher while it is there.
        await expectLongErrorsReadToTheirEnd(
          tester,
          l10n,
          controller,
          scrolls: false,
        );
        expect(
          floatingIslandGlass(tester).height,
          greaterThan(panel.height),
        );
        controller.update(quiet);
        await tester.pumpAndSettle();
        expect(floatingIslandGlass(tester), panel);
        expect(tester.state(find.byType(CNFloatingIsland)), same(island));
        controller.update(speaking);
        await tester.pumpAndSettle();

        tester
            .widget<AdaptiveButton>(action(l10n.voiceCallMinimize))
            .onPressed!();
        await tester.pumpAndSettle();

        // The pill: status, expand and end, on a narrower glass.
        expect(floatingIsland(tester).isExpanded, isFalse);
        expect(floatingIslandGlass(tester).width, lessThan(panel.width));
        expectOnFloatingIslandGlass(tester, find.text(l10n.voiceCallSpeaking));
        expectOnFloatingIslandGlass(tester, action(l10n.voiceCallExpand));
        expectOnFloatingIslandGlass(tester, action(l10n.voiceCallEnd));
        expect(tester.state(find.byType(CNFloatingIsland)), same(island));

        tester
            .widget<AdaptiveButton>(action(l10n.voiceCallExpand))
            .onPressed!();
        await tester.pumpAndSettle();

        expect(floatingIsland(tester).isExpanded, isTrue);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'a text size change mid-call resizes the same island for the larger '
      'error',
      (tester) async {
        useNativeIOS26();
        final container = ProviderContainer(
          overrides: [
            chatVoiceModeControllerProvider.overrideWith(
              () => _TestVoiceModeController(listening),
            ),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(_buildActiveHarness(container));
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(ChatVoiceModeOverlay)),
        )!;
        final island = tester.state(find.byType(CNFloatingIsland));
        final height = floatingIsland(tester).expandedHeight!;

        await tester.pumpWidget(
          _buildActiveHarness(
            container,
            textScaler: const TextScaler.linear(1.6),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.state(find.byType(CNFloatingIsland)), same(island));
        expect(floatingIsland(tester).expandedHeight, greaterThan(height));
        expectErrorFitsWithoutCallText(tester, l10n);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    for (final (locale, scale) in [
      for (final locale in ['en', 'de', 'fr'])
        for (final scale in [1.94, 3.12]) (locale, scale),
    ]) {
      testWidgets(
        'on a small iPhone with text $scale times as large, in $locale, the '
        'state and the controls stay on the screen',
        (tester) async {
          tester.view
            ..physicalSize = const Size(375, 667)
            ..devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          useNativeIOS26();
          final container = ProviderContainer(
            overrides: [
              chatVoiceModeControllerProvider.overrideWith(
                () => _TestVoiceModeController(quiet),
              ),
            ],
          );
          addTearDown(container.dispose);
          await tester.pumpWidget(
            _buildActiveHarness(
              container,
              textScaler: TextScaler.linear(scale),
              width: 375,
              locale: Locale(locale),
              // What the message box takes with one line of such text.
              bottomOffset: 90 + 24 * scale,
            ),
          );
          await tester.pumpAndSettle();
          final l10n = AppLocalizations.of(
            tester.element(find.byType(ChatVoiceModeOverlay)),
          )!;
          expectPanelInReach(tester, l10n);
          await expectLongErrorsReadToTheirEnd(
            tester,
            l10n,
            container.read(chatVoiceModeControllerProvider.notifier)
                as _TestVoiceModeController,
            scrolls: true,
          );
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );
    }

    testWidgets('under Reduce Motion the glass takes each new shape at once', (
      tester,
    ) async {
      useNativeIOS26();
      final container = ProviderContainer(
        overrides: [
          chatVoiceModeControllerProvider.overrideWith(
            () => _TestVoiceModeController(quiet),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildActiveHarness(container));
      await tester.pumpAndSettle();
      expect(floatingIsland(tester).springResponse, greaterThan(0));

      await tester.pumpWidget(
        _buildActiveHarness(container, disableAnimations: true),
      );
      await tester.pumpAndSettle();
      // SwiftUI's spring of no length is infinitely stiff.
      expect(floatingIsland(tester).springResponse, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });
}

/// Where the page's bar ends, which the panel must stay below.
double _barBottom(WidgetTester tester) =>
    conduitAdaptiveToolbarHeightOf(
      tester.element(find.byType(ChatVoiceModeOverlay)),
    ) +
    _statusBar;

const double _statusBar = 20;

Widget _buildActiveHarness(
  ProviderContainer container, {
  bool disableAnimations = false,
  TextScaler textScaler = TextScaler.noScaling,
  double width = 402,
  Locale? locale,
  double bottomOffset = 0,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      locale: locale,
      theme: AppTheme.light(TweakcnThemes.t3Chat),
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => LegacyDesignCompatibility(child: child!),
      home: Scaffold(
        body: MediaQuery(
          data: MediaQueryData(
            disableAnimations: disableAnimations,
            textScaler: textScaler,
            viewPadding: const EdgeInsets.only(top: _statusBar),
          ),
          child: SizedBox(
            width: width,
            height: 874,
            child: Stack(
              children: [
                const Positioned.fill(child: SizedBox.shrink()),
                ChatVoiceModeOverlay(bottomOffset: bottomOffset),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _RefusedVoice extends Fake implements VoiceInputService {
  VoiceInputRefusal refused = VoiceInputRefusal.microphoneThisTime;
  int settingsOpened = 0;

  @override
  Future<VoiceInputRefusal?> refusal() async => refused;

  @override
  Future<bool> openSystemSettings() async {
    settingsOpened++;
    return true;
  }
}

class _TestVoiceModeController extends ChatVoiceModeController {
  _TestVoiceModeController(this.initialState);

  final ChatVoiceModeSnapshot initialState;
  int cancelSpeakingCalls = 0;
  final stoppedWork = <int>[];

  @override
  Future<void> stopWork(int request) async => stoppedWork.add(request);

  @override
  bool isRealtimeCall = false;

  @override
  ChatVoiceModeSnapshot build() => initialState;

  void update(ChatVoiceModeSnapshot next) => state = next;

  /// What the microphone button asked for.
  final asked = <String>[];
  @override
  Future<void> toggleMute() async => asked.add('mute');
  @override
  Future<void> beginTalking() async => asked.add('talk');
  @override
  Future<void> endTalking(HoldToTalkEnd end) async => asked.add(end.name);

  @override
  Future<void> cancelSpeaking() async {
    cancelSpeakingCalls += 1;
  }
}
