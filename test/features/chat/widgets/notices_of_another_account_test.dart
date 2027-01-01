import 'dart:async';

import 'package:conduit/features/chat/widgets/chat_branch_actions.dart';
import 'package:conduit/features/chat/widgets/chat_share_sheet.dart';
import 'package:conduit/features/chat/widgets/shared_link_notice.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show personInChargeProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

final _en = AppLocalizationsEn();

final class _InCharge extends Notifier<String> {
  @override
  String build() => 'harbour';

  void change() => state = 'orchard';
}

final _inCharge = NotifierProvider<_InCharge, String>(_InCharge.new);

final _at = DateTime.utc(2026, 4, 26);
final _chat = withChatStorageProvenance(
  Conversation(
    id: 'chat-1',
    title: 'Pond liner sizes',
    createdAt: _at,
    updatedAt: _at,
    shareId: 'existing-share',
  ),
  ChatStorageKind.openWebUi,
);

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => _chat;
}

final class _NoChats extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];

  @override
  Future<PullResult?> refresh({
    bool includeFolders = false,
    bool forceFresh = false,
  }) async => null;
}

/// Answers what is asked of a link once [held] completes.
final class _Links extends ApiService {
  _Links({required this.refuses})
    : super(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final bool refuses;
  final held = Completer<void>();
  int asked = 0;

  Future<void> _answer() async {
    asked++;
    await held.future;
    if (refuses) throw StateError('refused');
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => {'id': id, 'share_id': 'existing-share'};

  @override
  Future<String?> shareConversation(String id) async {
    await _answer();
    return 'new-share';
  }

  @override
  Future<void> deleteSharedConversation(String id) => _answer();
}

void main() {
  Future<ProviderContainer> pump(
    WidgetTester tester,
    Widget body, {
    ApiService? api,
  }) async {
    final container = ProviderContainer(
      overrides: [
        personInChargeProvider.overrideWith((ref) => ref.watch(_inCharge)),
        activeConversationProvider.overrideWith(_OpenChat.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        apiServiceProvider.overrideWithValue(api),
        openWebUiChatImportOfferedProvider.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.org',
            role: 'user',
          ),
        ),
        userPermissionsProvider.overrideWith((ref) async => const {}),
        conversationsProvider.overrideWith(_NoChats.new),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: body),
        ),
      ),
    );
    await tester.pump();
    addTearDown(container.dispose);
    return container;
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
  }

  for (final changed in [false, true]) {
    final told = changed ? findsNothing : findsOne;
    final whose = changed ? 'no other account' : 'the account that asked';

    testWidgets('a Branch that failed is told to $whose', (tester) async {
      final app = await pump(tester, const SizedBox(key: Key('page')));
      final branched = forkChatFromMessage(
        tester.element(find.byKey(const Key('page'))),
        messageId: 'answer-1',
      );
      if (changed) app.read(_inCharge.notifier).change();
      await branched;
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(_en.chatBranchUnavailable), told);
      await settle(tester);
    });

    testWidgets('a Clone that failed is told to $whose', (tester) async {
      final app = await pump(
        tester,
        const CloneSharedChatButton(chatId: 'shared:link-1'),
      );
      tester.widget<ConduitButton>(find.byType(ConduitButton)).onPressed!();
      if (changed) app.read(_inCharge.notifier).change();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(_en.hermesContinueInCopyFailed), told);
      await settle(tester);
    });

    for (final refuses in [true, false]) {
      for (final (button, said) in [
        (
          'chat-share-copy',
          refuses ? _en.chatShareFailed : _en.sharedChatCopied,
        ),
        ('chat-share-system', refuses ? _en.chatShareFailed : null),
        (
          'chat-share-delete',
          refuses ? _en.deleteSharedLinkFailed : _en.sharedLinkDeleted,
        ),
      ]) {
        testWidgets('$button, ${refuses ? 'refused' : 'done'}, is told to '
            '$whose, which alone gets the link', (tester) async {
          final copied = <Object?>[];
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'Clipboard.setData') copied.add(call.arguments);
            return null;
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );
          var shared = 0;
          final api = _Links(refuses: refuses);
          final app = await pump(
            tester,
            ChatShareSheet(
              conversation: _chat,
              share: (_) async {
                shared++;
                return const ShareResult('', ShareResultStatus.success);
              },
            ),
            api: api,
          );
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.byKey(Key(button)));
          await tester.pump();
          expect(api.asked, 1);
          if (changed) app.read(_inCharge.notifier).change();
          api.held.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          if (said != null) expect(find.text(said), told);
          final gets = refuses || changed ? 0 : 1;
          expect(copied.length, button == 'chat-share-copy' ? gets : 0);
          expect(shared, button == 'chat-share-system' ? gets : 0);
          await settle(tester);
        });
      }
    }
  }
}
