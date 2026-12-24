import 'package:conduit/features/chat/widgets/composer_overflow_items.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/tools/tool_sign_in_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _ferry = Tool(
  id: 'server:mcp:ferry',
  name: 'Ferry desk',
  needsSignIn: true,
);

/// Each way to switch a tool on in the composer opens its sign-in first.
void main() {
  late WidgetRef composer;

  // Pinned as a quick button only where that is what is tapped: the row in
  // the menu is found by the same name.
  for (final (entry, pinned, choose)
      in <(String, bool, Future<void> Function(WidgetTester))>[
        (
          'its row in the menu',
          false,
          (tester) async {
            expect(find.text('Ferry desk'), findsNothing);
            await tester.tap(find.byIcon(Icons.add));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Ferry desk'));
          },
        ),
        (
          'its quick button',
          true,
          (tester) => tester.tap(find.text('Ferry desk')),
        ),
        // What the iPhone's own panel calls for a tapped row.
        (
          'the native panel',
          false,
          (_) async => toggleComposerOverflowSelection(
            composer,
            ComposerOverflowActionIds.tool(_ferry.id),
          ),
        ),
      ]) {
    testWidgets('a tool that wants a sign-in opens it from $entry, and is not '
        'on yet', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            selectedModelProvider.overrideWith(_Model.new),
            apiServiceProvider.overrideWithValue(_Api()),
            authTokenProvider3.overrideWithValue('token'),
            isAuthenticatedProvider2.overrideWithValue(true),
            appSettingsProvider.overrideWith(
              () => _Settings(pinned ? [_ferry.id] : const []),
            ),
            isChatStreamingProvider.overrideWithValue(false),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
            toolsListProvider.overrideWith(_Tools.new),
            userPermissionsProvider.overrideWith(
              (ref) async => const <String, dynamic>{},
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Consumer(
                builder: (_, ref, _) {
                  composer = ref;
                  return ModernChatInput(
                    onSendMessage: (_) {},
                    onFileAttachment: () {},
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await choose(tester);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.byType(ToolSignInPage), findsOneWidget);
      expect(composer.read(selectedToolIdsProvider), isEmpty);
    });
  }
}

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [_ferry];
}

final class _Model extends SelectedModel {
  @override
  Model build() => const Model(id: 'tide', name: 'Tide');
}

final class _Settings extends AppSettingsNotifier {
  _Settings(this.quickPills);

  final List<String> quickPills;

  @override
  AppSettings build() => AppSettings(quickPills: quickPills);
}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}
