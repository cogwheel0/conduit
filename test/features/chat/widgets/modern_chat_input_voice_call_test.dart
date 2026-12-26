import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Tray extends AttachedFilesNotifier {
  _Tray(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => files;
}

/// The round button and a voice call, by the cases the core's rule and every
/// other UI's message box are held to.
void main() {
  final cases =
      ((jsonDecode(
                File(
                  'packages/conduit_core/test/fixtures/chat_page/busy_composer.json',
                ).readAsStringSync(),
              ) as Map<String, dynamic>)['cases']
              as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .where((it) => (it['inputs'] as Map)['voiceCall'] == true)
          .toList();

  test('the fixture has voice-call cases', () {
    expect(cases, isNotEmpty);
  });

  for (final testCase in cases) {
    testWidgets(testCase['name'] as String, (tester) async {
      bool flag(String part, String key) =>
          (testCase[part] as Map<String, dynamic>)[key] as bool? ?? false;
      var calls = 0;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            voiceInputAvailableProvider.overrideWith((_) async => true),
            voiceCallAllowedProvider.overrideWithValue(true),
            composerBusyFactsProvider.overrideWithValue((
              answering: flag('facts', 'answering'),
              stop: flag('facts', 'stop'),
              queue: flag('facts', 'queue'),
              hermes: ComposerBusyHermes.none,
            )),
            attachedFilesProvider.overrideWith(
              () => _Tray([
                if (flag('inputs', 'files'))
                  FileUploadState(
                    file: File('/synthetic/tide-table.pdf'),
                    fileName: 'tide-table.pdf',
                    fileSize: 4,
                    progress: 1,
                    status: FileUploadStatus.completed,
                    fileId: 'file-1',
                  ),
              ]),
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(
                onSendMessage: (_) {},
                onVoiceCall: () => calls++,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      if (flag('inputs', 'typed')) {
        await tester.enterText(find.byType(TextField).first, 'Low tide?');
        await tester.pump();
      }

      final call = find.byKey(const ValueKey('primary-btn-voice-call'));
      if (call.evaluate().isNotEmpty) await tester.tap(call);
      await tester.pump();
      expect(calls, flag('expected', 'voiceCall') ? 1 : 0);
      expect(
        find.byKey(const ValueKey('primary-btn-stop')),
        flag('expected', 'stop') ? findsOneWidget : findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  }
}
