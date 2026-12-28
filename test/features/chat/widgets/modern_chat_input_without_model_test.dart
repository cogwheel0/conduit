import 'package:conduit/features/chat/widgets/composer_overflow_menu.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A chat kept on this device.
final class _KeptChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => annotateConversationStorage(
    Conversation(
      id: 'kept',
      title: 'Tides',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
    ChatStorageKind.directLocal,
  );
}

/// Files wait for the model of a chat that has none yet, or no more.
void main() {
  for (final (name, kept, allowed, offered) in [
    ('a new chat', false, true, true),
    ('a new chat of an account that may not add files', false, false, false),
    ('a chat kept on the device', true, false, true),
  ]) {
    testWidgets(
      'without a model, files and pictures are ${offered ? '' : 'not '}'
      'to be added in $name',
      (tester) async {
        final pressed = <String>[];
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              apiServiceProvider.overrideWithValue(null),
              openWebUiAttachingSwitchedOnProvider.overrideWithValue(allowed),
              if (kept) activeConversationProvider.overrideWith(_KeptChat.new),
            ],
            child: MaterialApp(
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: ModernChatInput(
                  onSendMessage: (_) {},
                  onFileAttachment: () => pressed.add('file'),
                  onServerFileAttachment: () => pressed.add('server file'),
                  onImageAttachment: () => pressed.add('photo'),
                  onCameraCapture: () => pressed.add('camera'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byIcon(Icons.add));
        await tester.pumpAndSettle();
        final keys = tester
            .widgetList<ComposerAttachmentKey>(
              find.byType(ComposerAttachmentKey),
            )
            .where((key) => key.onTap != null)
            .toList();
        for (final key in keys) {
          key.onTap!();
          await tester.pumpAndSettle();
        }
        // The open chat's draft is read a little later.
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
        expect(pressed, offered ? ['file', 'photo', 'camera'] : isEmpty);
      },
    );
  }
}
