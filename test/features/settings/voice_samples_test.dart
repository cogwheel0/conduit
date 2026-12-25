import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/tts_voice_utils.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart';
import 'package:conduit_core/features/chat/read_aloud/tts_manager.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Settings extends SettingsController {
  final changes = <(String, Object?)>[];

  @override
  void handle(
    NativeSheetEvent event, {
    SettingsEventSource source = SettingsEventSource.nativeSheet,
  }) {
    if (event case NativeSheetControlChanged(:final id, :final value)) {
      changes.add((id, value));
    }
  }
}

/// Reads aloud without an engine: what is asked for stays on its way.
final class _Speech extends TextToSpeechController {
  final said = <TtsVoiceSample?>[];
  int stops = 0;

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> toggleForMessage({
    required String messageId,
    required String text,
    TtsVoiceSample? sample,
  }) async {
    said.add(sample);
    state = TextToSpeechState(
      status: TtsPlaybackStatus.loading,
      activeMessageId: messageId,
    );
  }

  @override
  Future<void> stop() async {
    stops++;
    state = const TextToSpeechState();
  }

  void fail() => state = state.copyWith(status: TtsPlaybackStatus.error);
}

final class _Call extends ChatVoiceModeController {
  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  void begin() =>
      state = const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.starting);
}

void main() {
  late _Settings settings;
  late _Speech speech;
  late _Call call;

  Future<void> openList(WidgetTester tester) async {
    settings = _Settings();
    speech = _Speech();
    call = _Call();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsControllerProvider.overrideWithValue(settings),
          textToSpeechControllerProvider.overrideWith(() => speech),
          chatVoiceModeControllerProvider.overrideWith(() => call),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SettingsPageView(
            detail: NativeSheetDetailConfig(
              id: 'voice',
              title: 'Voice',
              items: [
                NativeSheetItemConfig(
                  id: 'tts-voice-picker',
                  title: 'Playback Voice',
                  kind: NativeSheetItemKind.searchablePicker,
                  value: 'heron',
                  options: [
                    const NativeSheetOptionConfig(
                      id: ttsSystemDefaultVoiceId,
                      label: 'System Default',
                    ),
                    const NativeSheetOptionConfig(id: 'heron', label: 'Heron'),
                    for (var i = 0; i < 9; i++)
                      NativeSheetOptionConfig(id: 'gull$i', label: 'Gull $i'),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('settings-row-tts-voice-picker')),
    );
    await tester.pumpAndSettle();
  }

  Finder row(String id) => find.byKey(ValueKey<String>('settings-option-$id'));
  Finder button(String id) => find.byKey(ValueKey<String>('voice-sample-$id'));
  final failure = find.byKey(const ValueKey<String>('voice-sample-failed'));
  final playing = find.descendant(
    of: find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('voice-sample-'),
    ),
    matching: find.byIcon(Icons.stop_rounded),
  );

  testWidgets('a voice is heard in the list, one at a time, without being '
      'chosen, and its button stops it', (tester) async {
    await openList(tester);
    await tester.tap(button(ttsSystemDefaultVoiceId));
    check(speech.said).deepEquals([(voice: null)]);
    await tester.enterText(find.byType(EditableText), 'gull');
    await tester.pumpAndSettle();

    await tester.tap(button('gull0'));
    await tester.pumpAndSettle();
    await tester.tap(button('gull1'));
    await tester.pumpAndSettle();
    check(speech.said.skip(1)).deepEquals([(voice: 'gull0'), (voice: 'gull1')]);
    check(playing.evaluate()).length.equals(1);
    check(find.descendant(of: button('gull1'), matching: playing).evaluate())
        .isNotEmpty();

    await tester.tap(button('gull1'));
    await tester.pumpAndSettle();
    check(playing.evaluate()).isEmpty();
    check(settings.changes).isEmpty();
    // The list is as it was, search included.
    check(row('gull2').evaluate()).isNotEmpty();
    check(row('heron').evaluate()).isEmpty();
  });

  final ways = <String, Future<void> Function(WidgetTester)>{
    'the list is closed': (tester) async {
      Navigator.of(tester.element(row('heron'))).pop();
      await tester.pump();
    },
    'a voice is chosen': (tester) async {
      await tester.tap(row('gull1'));
      await tester.pump();
      check(settings.changes).deepEquals([('tts-voice-picker', 'gull1')]);
    },
    'its page is taken away': (tester) async {
      unawaited(
        Navigator.of(tester.element(row('heron'))).pushAndRemoveUntil<void>(
          PageRouteBuilder(pageBuilder: (_, _, _) => const Text('Elsewhere')),
          (_) => false,
        ),
      );
      await tester.pumpAndSettle();
    },
    'a call begins': (tester) async {
      call.begin();
      await tester.pump();
      // Nor does another begin before the call is over.
      await tester.tap(button('gull1'));
      await tester.pump();
      check(speech.said).length.equals(1);
    },
  };
  for (final MapEntry(key: how, value: end) in ways.entries) {
    testWidgets('a sample ends when $how', (tester) async {
      await openList(tester);
      await tester.tap(button('gull0'));
      await tester.pump();
      await end(tester);
      check(speech.stops).equals(1);
      await tester.pumpAndSettle();
    });
  }

  testWidgets('a voice that can not be played is said once, until the next '
      'one', (tester) async {
    await openList(tester);
    check(failure.evaluate()).isEmpty();
    await tester.tap(button('gull0'));
    await tester.pump();
    speech.fail();
    await tester.pumpAndSettle();
    check(failure.evaluate()).length.equals(1);
    check(playing.evaluate()).isEmpty();

    await tester.tap(button('gull1'));
    await tester.pumpAndSettle();
    check(failure.evaluate()).isEmpty();
  });

  testWidgets('a screen reader hears the row and its button by their own '
      'names', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await openList(tester);
      String nameOf(Finder finder) => tester.getSemantics(finder).label;
      check(nameOf(row('heron'))).equals('Heron');
      check(nameOf(button('heron'))).equals('Play a sample of Heron');
      await tester.tap(button('heron'));
      await tester.pumpAndSettle();
      check(nameOf(button('heron'))).equals('Stop');
    } finally {
      semantics.dispose();
    }
  });
}
