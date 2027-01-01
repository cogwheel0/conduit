import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/widgets/chat_branch_actions.dart';
import 'package:conduit/features/chat/widgets/chat_share_sheet.dart';
import 'package:conduit/features/chat/widgets/shared_link_notice.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

final _en = AppLocalizationsEn();

/// Who leaves while the server works: nobody, the account for another, or its session
/// by a sign-out, which leaves the account selected.
enum _Leaves { nobody, account, session }

final class _InCharge extends Notifier<(String, Object)> {
  @override
  (String, Object) build() => ('harbour', 'first session');

  void leave(_Leaves who) => state = switch (who) {
    _Leaves.nobody => state,
    _Leaves.account => ('orchard', state.$2),
    _Leaves.session => (state.$1, 'no session'),
  };
}

final _inCharge = NotifierProvider<_InCharge, (String, Object)>(_InCharge.new);

const _server = ServerConfig(
  id: 'test',
  name: 'Test',
  url: 'https://example.com',
);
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
  _Links({required this.refuses, this.linked = true})
    : super(serverConfig: _server, workerManager: WorkerManager());

  final bool refuses;
  final bool linked;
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
  }) async => {'id': id, 'share_id': linked ? 'existing-share' : null};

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
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef.openWebUi(ref.watch(_inCharge).$1),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_inCharge).$2,
        ),
        activeConversationProvider.overrideWith(_OpenChat.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWithValue(const AsyncData(_server)),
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

  /// The iPhone's own sheets: [press] names what is chosen in the Share Chat sheet,
  /// by how often that was shown.
  void onIPhone(String? Function(int count) press, {VoidCallback? onShare}) {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const sheets = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentResultSheet',
      NativeSheetHostApi.pigeonChannelCodec,
    );
    const share = MethodChannel('dev.fluttercommunity.plus/share');
    var count = 0;
    messenger.setMockDecodedMessageHandler<Object?>(sheets, (_) async {
      final action = press(++count);
      return [
        if (action == null)
          null
        else
          PlatformNativeSheetActionResult(actionId: action, values: const {}),
      ];
    });
    messenger.setMockMethodCallHandler(share, (_) async {
      onShare?.call();
      return 'dev.fluttercommunity.plus/share/dismissed';
    });
    addTearDown(() {
      messenger
        ..setMockDecodedMessageHandler<Object?>(sheets, null)
        ..setMockMethodCallHandler(share, null);
      NativeSheetBridge.instance.debugIsIOSOverride = null;
    });
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
  }

  for (final leaves in _Leaves.values) {
    final changed = leaves != _Leaves.nobody;
    final told = changed ? findsNothing : findsOne;
    final whose = switch (leaves) {
      _Leaves.nobody => 'the account that asked',
      _Leaves.account => 'no other account',
      _Leaves.session => 'nobody once it is signed out',
    };

    testWidgets('a Branch that failed is told to $whose', (tester) async {
      final app = await pump(tester, const SizedBox(key: Key('page')));
      final branched = forkChatFromMessage(
        tester.element(find.byKey(const Key('page'))),
        messageId: 'answer-1',
      );
      app.read(_inCharge.notifier).leave(leaves);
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
      app.read(_inCharge.notifier).leave(leaves);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(_en.hermesContinueInCopyFailed), told);
      await settle(tester);
    });

    for (final (native, refuses) in [
      (false, true),
      (false, false),
      (true, true),
      (true, false),
    ]) {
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
        testWidgets('$button${native ? " of the iPhone's sheet" : ''}, '
            '${refuses ? 'refused' : 'done'}, is told to '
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
            native
                ? const SizedBox(key: Key('page'))
                : ChatShareSheet(
                    conversation: _chat,
                    share: (_) async {
                      shared++;
                      return const ShareResult('', ShareResultStatus.success);
                    },
                  ),
            api: api,
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (native) {
            onIPhone(
              (_) => switch (button) {
                'chat-share-copy' => 'copy-link',
                'chat-share-system' => 'share-link',
                _ => 'delete-link',
              },
              onShare: () => shared++,
            );
            showChatShareSheet(
              context: tester.element(find.byKey(const Key('page'))),
              conversation: _chat,
            ).ignore();
            await tester.pump();
          } else {
            await tester.tap(find.byKey(Key(button)));
          }
          await tester.pump();
          expect(api.asked, 1);
          app.read(_inCharge.notifier).leave(leaves);
          api.held.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          if (said != null) expect(find.text(said), told);
          final gets = refuses || changed ? 0 : 1;
          expect(copied.length, button == 'chat-share-copy' ? gets : 0);
          expect(shared, button == 'chat-share-system' ? gets : 0);
          await settle(tester);
          PlatformUiCapabilities.resetDebugOverrides();
          debugDefaultTargetPlatformOverride = null;
        });
      }
    }

    testWidgets("the iPhone's sheet comes back with a first link for $whose", (
      tester,
    ) async {
      final api = _Links(refuses: false, linked: false);
      final app = await pump(
        tester,
        const SizedBox(key: Key('page')),
        api: api,
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final shown = <int>[];
      onIPhone((count) {
        shown.add(count);
        return count == 1 ? 'copy-link' : null;
      });
      showChatShareSheet(
        context: tester.element(find.byKey(const Key('page'))),
        conversation: _chat.copyWith(shareId: null),
      ).ignore();
      await tester.pump();
      await tester.pump();
      expect(api.asked, 1);
      app.read(_inCharge.notifier).leave(leaves);
      api.held.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(shown, changed ? [1] : [1, 2]);
      await settle(tester);
      PlatformUiCapabilities.resetDebugOverrides();
      debugDefaultTargetPlatformOverride = null;
    });
  }
}
