@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show libreChatFileBaseUrlProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart' show openWebUiStorageOpenOverrides;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

/// Open WebUI's `/chats/shared`, a page at a time, recorded rather than
/// sent.
final class _SharedApi extends ApiService {
  _SharedApi(this.pages)
    : super(serverConfig: _server, workerManager: WorkerManager());

  final List<List<Map<String, dynamic>>> pages;
  final asked = <int>[];

  /// Runs as each page is answered (another sign-in, say).
  void Function(int page)? onPage;

  /// The chat's tags on the server, by chat id.
  final tags = <String, List<Map<String, dynamic>>>{};

  @override
  Future<List<Map<String, dynamic>>> getSharedChats({int page = 1}) async {
    asked.add(page);
    onPage?.call(page);
    return page <= pages.length ? pages[page - 1] : const [];
  }

  @override
  Future<List<Map<String, dynamic>>> getChatTags(String chatId) async {
    onPage?.call(0);
    return tags[chatId] ?? const [];
  }

  /// What a link that is made or deleted fails with.
  Object linkFails = StateError('no link asked for');

  /// The account's right to share as the server has it, and once it refused
  /// a link.
  bool mayShare = true;
  bool mayShareThen = true;

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async => {
    'chat': {'share': mayShare},
  };

  @override
  Future<String?> shareConversation(String id) async {
    mayShare = mayShareThen;
    throw linkFails;
  }

  @override
  Future<void> deleteSharedConversation(String id) async => throw linkFails;

  /// What choosing who may open a link fails with.
  Object? audienceFails;

  @override
  Future<List<Map<String, dynamic>>> getChatAccessGrants(
    String originalChatId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => const [];

  @override
  Future<void> updateChatAccessGrants(
    String originalChatId,
    List<Map<String, dynamic>> grants, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (audienceFails case final error?) throw error;
  }

  /// Each chat as the server holds it, by id; a chat not here is one the
  /// server cannot be reached for.
  final chats = <String, Map<String, dynamic>>{};

  /// The chats read whole, in order.
  final chatReads = <String>[];

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    chatReads.add(id);
    final chat = chats[id];
    if (chat == null) {
      throw DioException.connectionError(
        requestOptions: RequestOptions(path: '/api/v1/chats/$id'),
        reason: 'unreachable',
      );
    }
    return chat;
  }
}

/// The account's sign-in, which a test moves on as another one signs in on
/// the same client.
Object _session = Object();

Map<String, dynamic> _row(int n, {String? shareId}) => <String, dynamic>{
  'id': 'chat-$n',
  'chat_id': 'chat-$n',
  'title': 'Seed swap $n',
  'share_id': shareId ?? 'share-$n',
  'updated_at': 1758412800 + n,
  'created_at': 1758412800,
};

const _me = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.com',
  name: 'Ava',
  role: 'user',
);

void main() {
  ProviderContainer containerFor(
    ApiService api, {
    PrimaryAccountKind kind = PrimaryAccountKind.openWebUi,
    Map<String, Conversation> stored = const {},
    User user = _me,
    Future<Map<String, dynamic>> Function()? permissions,
    bool signedIn = false,
    bool asksPermissions = false,
  }) {
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        apiServiceProvider.overrideWithValue(api),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => _session),
        primaryAccountKindProvider.overrideWithValue(kind),
        libreChatFileBaseUrlProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) => user),
        if (!asksPermissions)
          userPermissionsProvider.overrideWith(
            (ref) => permissions?.call() ?? Future.value(const {}),
          ),
        // An audience is read by a signed-in session only.
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        loadConversationProvider.overrideWith((ref, id) async {
          final chat = stored[id];
          if (chat == null) throw StateError('no chat $id');
          return chat;
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('lists every page of links, each with the link on the account\'s '
      'server', () async {
    final api = _SharedApi(<List<Map<String, dynamic>>>[
      [for (var n = 1; n <= 60; n++) _row(n)],
      [
        {..._row(61), 'title': 'New Chat'},
        _row(62, shareId: ''),
      ],
    ]);
    final list = await ChatsService(containerFor(api)).sharedChats();
    expect(api.asked, <int>[1, 2]);
    expect(list.chats, hasLength(62));
    expect(
      list.chats.first,
      const SharedChatDto(
        chatId: 'chat-1',
        title: 'Seed swap 1',
        url: 'https://owui.example/s/share-1',
        updatedAtMs: 1758412801000,
      ),
    );
    // One still called New Chat has no title of its own.
    expect(list.chats[60].title, '');
    // A row without a share id is still listed, to unshare; it has no link.
    expect(list.chats.last.chatId, 'chat-62');
    expect(list.chats.last.url, isNull);
  });

  test('a title that holds a picked model shows its name, and comes as it is '
      'stored for Rename', () async {
    const stored = '<@M:tide|Tide bell> when?';
    ChatSummary summary(String title) => chatSummaryOf(
      Conversation(
        id: 'c1',
        title: title,
        createdAt: DateTime.utc(2026, 11),
        updatedAt: DateTime.utc(2026, 11),
      ),
      currentUserId: null,
    );
    final marked = summary(stored);
    expect((marked.title, marked.storedTitle), ('@Tide bell when?', stored));
    for (final title in ['New Chat', '', 'Tides']) {
      expect(summary(title).storedTitle, isNull, reason: title);
    }
    final api = _SharedApi([
      [
        {..._row(1), 'title': stored},
      ],
    ]);
    final list = await ChatsService(containerFor(api)).sharedChats();
    expect(list.chats.single.title, '@Tide bell when?');
  });

  test('every link is listed, however many pages they take', () async {
    final api = _SharedApi(<List<Map<String, dynamic>>>[
      for (var p = 0; p < 51; p++)
        [for (var n = 1; n <= 60; n++) _row(p * 60 + n)],
      [_row(9999)],
    ]);
    final list = await ChatsService(containerFor(api)).sharedChats();
    expect(list.chats, hasLength(51 * 60 + 1));
  });

  test('a server that answers every page alike is read once', () async {
    final page = [for (var n = 1; n <= 60; n++) _row(n)];
    final api = _SharedApi(<List<Map<String, dynamic>>>[page, page, page]);
    final list = await ChatsService(containerFor(api)).sharedChats();
    expect(api.asked, <int>[1, 2]);
    expect(list.chats, hasLength(60));
  });

  test('links read while another account signs in on the same client are '
      'refused', () async {
    final api = _SharedApi(<List<Map<String, dynamic>>>[
      [for (var n = 1; n <= 60; n++) _row(n)],
      [_row(61)],
    ]);
    final container = containerFor(api);
    api.onPage = (page) {
      if (page != 1) return;
      _session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };
    await expectLater(
      ChatsService(container).sharedChats(),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  test('a chat\'s tags are read from its server, by name', () async {
    final api = _SharedApi(const []);
    api.tags['chat-1'] = [
      {'id': 'work_notes', 'name': 'Work notes', 'user_id': 'u1'},
    ];
    final tags = await ChatsService(containerFor(api)).chatTags('chat-1');
    expect(tags.tags, const [TagDto(id: 'work_notes', name: 'Work notes')]);
  });

  test(
    'a chat\'s tags read while another account signs in are refused',
    () async {
      final api = _SharedApi(const []);
      final container = containerFor(api);
      api.onPage = (_) {
        _session = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
      };
      await expectLater(
        ChatsService(container).chatTags('chat-1'),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    },
  );

  test('a short first page is the whole list', () async {
    final api = _SharedApi(<List<Map<String, dynamic>>>[
      [_row(1)],
    ]);
    final list = await ChatsService(containerFor(api)).sharedChats();
    expect(api.asked, <int>[1]);
    expect(list.chats.single.chatId, 'chat-1');
  });

  test(
    'a LibreChat account is refused: its links are not Open WebUI\'s',
    () async {
      final api = _SharedApi(const []);
      await expectLater(
        ChatsService(containerFor(api, kind: PrimaryAccountKind.libreChat))
            .sharedChats(),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.unsupported,
          ),
        ),
      );
      expect(api.asked, isEmpty);
    },
  );

  test('a link that is not made or deleted says whether the server was '
      'reached', () async {
    final request = RequestOptions(path: '/api/v1/chats/chat-1/share');
    for (final (error, code) in [
      (
        DioException.connectionError(requestOptions: request, reason: 'away'),
        ConduitErrorCodes.connectionFailed,
      ),
      (
        DioException.badResponse(
          statusCode: 400,
          requestOptions: request,
          response: Response<Object?>(requestOptions: request, statusCode: 400),
        ),
        ConduitErrorCodes.serverError,
      ),
    ]) {
      final chats = ChatsService(
        containerFor(
          _SharedApi(const [])..linkFails = error,
          stored: {
            'chat-1': Conversation(
              id: 'chat-1',
              title: 'Seed swap',
              createdAt: DateTime.utc(2026, 9, 21),
              updatedAt: DateTime.utc(2026, 9, 21),
            ),
          },
        ),
      );
      for (final asked in [
        () => chats.share(const ShareChat(id: 'chat-1', publish: true)),
        () => chats.unshare('chat-1'),
      ]) {
        await expectLater(
          asked(),
          throwsA(isA<RpcError>().having((e) => e.code, 'code', code)),
        );
      }
    }
  });

  group('a chat\'s link, read for a share sheet', () {
    Conversation chat(String id, {String? shareId, String? userId}) =>
        Conversation(
          id: id,
          title: 'Seed swap',
          createdAt: DateTime.utc(2026, 9, 21),
          updatedAt: DateTime.utc(2026, 9, 21),
          shareId: shareId,
          userId: userId,
        );

    test(
      'is the one the server holds, which this device has not heard of',
      () async {
        final api = _SharedApi(const [])
          ..chats['chat-1'] = {'id': 'chat-1', 'share_id': 'share-9'};
        final share = await ChatsService(
          containerFor(api, stored: {'chat-1': chat('chat-1')}),
        ).share(const ShareChat(id: 'chat-1', publish: false));
        expect(api.chatReads, ['chat-1']);
        expect(share.shareId, 'share-9');
        expect(share.url, 'https://owui.example/s/share-9');
        expect(share.confirmed, isTrue);
        expect(share.canPublish, isTrue);
        expect(share.audienceOffered, isTrue);
        expect(share.unavailable, isNull);
      },
    );

    test('says of who may open it whether that may have been saved', () async {
      for (final (type, reason) in [
        (DioExceptionType.receiveTimeout, 'notConfirmed'),
        (DioExceptionType.connectionError, null),
      ]) {
        final api = _SharedApi(const [])
          ..chats['chat-1'] = {'id': 'chat-1', 'share_id': 'share-9'}
          ..audienceFails = DioException(
            requestOptions: RequestOptions(path: '/x', method: 'POST'),
            type: type,
          );
        await expectLater(
          ChatsService(
            containerFor(
              api,
              stored: {'chat-1': chat('chat-1')},
              signedIn: true,
            ),
          ).share(
            const ShareChat(
              id: 'chat-1',
              publish: false,
              audience: ShareAudience.public,
            ),
          ),
          throwsA(
            isA<RpcError>()
                .having((e) => e.code, 'code', ConduitErrorCodes.connectionFailed)
                .having((e) => e.args['reason'], 'reason', reason),
          ),
        );
      }
    });

    test('is none when the server says the link has gone', () async {
      final api = _SharedApi(const [])
        ..chats['chat-1'] = {'id': 'chat-1', 'share_id': null};
      final share = await ChatsService(
        containerFor(
          api,
          stored: {'chat-1': chat('chat-1', shareId: 'share-old')},
        ),
      ).share(const ShareChat(id: 'chat-1', publish: false));
      expect(share.shareId, isNull);
      expect(share.url, isNull);
      expect(share.confirmed, isTrue);
    });

    test('is the one this device holds, unconfirmed, when the server cannot '
        'answer', () async {
      final api = _SharedApi(const []);
      final share = await ChatsService(
        containerFor(
          api,
          stored: {'chat-1': chat('chat-1', shareId: 'share-old')},
        ),
      ).share(const ShareChat(id: 'chat-1', publish: false));
      expect(api.chatReads, ['chat-1']);
      expect(share.shareId, 'share-old');
      expect(share.confirmed, isFalse);
      expect(share.canPublish, isTrue);
    });

    group('may be made where the account may share', () {
      Future<ChatShare> read({
        User user = _me,
        Future<Map<String, dynamic>> Function()? permissions,
      }) {
        final api = _SharedApi(const [])
          ..chats['chat-1'] = {'id': 'chat-1', 'share_id': 'share-9'};
        return ChatsService(
          containerFor(
            api,
            stored: {'chat-1': chat('chat-1')},
            user: user,
            permissions: permissions,
          ),
        ).share(const ShareChat(id: 'chat-1', publish: false));
      }

      Future<Map<String, dynamic>> shares(bool allowed) async => {
        'chat': {'share': allowed},
      };

      test('not by a user without `chat.share`, who still has the link to '
          'copy', () async {
        final share = await read(permissions: () => shares(false));
        expect(share.canPublish, isFalse);
        expect(share.shareId, 'share-9');
        expect(share.url, 'https://owui.example/s/share-9');
        expect(share.confirmed, isTrue);
      });

      test('by a user with it', () async {
        final share = await read(permissions: () => shares(true));
        expect(share.canPublish, isTrue);
      });

      test('by an admin, whatever the permissions say', () async {
        final share = await read(
          user: const User(
            id: 'user-1',
            username: 'ava',
            email: 'ava@example.com',
            name: 'Ava',
            role: 'admin',
          ),
          permissions: () => shares(false),
        );
        expect(share.canPublish, isTrue);
      });

      test('a publish is refused where the account may not share', () async {
        final api = _SharedApi(const [])
          ..chats['chat-1'] = {'id': 'chat-1', 'share_id': 'share-9'};
        final service = ChatsService(
          containerFor(
            api,
            stored: {'chat-1': chat('chat-1', shareId: 'share-9')},
            permissions: () => shares(false),
          ),
        );
        await expectLater(
          service.share(const ShareChat(id: 'chat-1', publish: true)),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.unauthorized,
            ),
          ),
        );
      });

      for (final (status, mayShareThen, code) in [
        (401, false, ConduitErrorCodes.unauthorized),
        // The answer for a chat that is gone, too.
        (401, true, ConduitErrorCodes.serverError),
        (500, false, ConduitErrorCodes.serverError),
      ]) {
        test('a $status to a publish is '
            '${code == ConduitErrorCodes.unauthorized ? '' : 'not '}for want '
            'of the right where the server ${mayShareThen ? 'still' : 'no longer'}'
            ' gives it', () async {
          final asked = RequestOptions(path: '/api/v1/chats/chat-1/share');
          final api = _SharedApi(const [])
            ..chats['chat-1'] = {'id': 'chat-1', 'share_id': 'share-9'}
            ..mayShareThen = mayShareThen
            ..linkFails = DioException.badResponse(
              statusCode: status,
              requestOptions: asked,
              response: Response(requestOptions: asked, statusCode: status),
            );
          final service = ChatsService(
            containerFor(
              api,
              stored: {'chat-1': chat('chat-1', shareId: 'share-9')},
              asksPermissions: true,
            ),
          );
          await expectLater(
            service.share(const ShareChat(id: 'chat-1', publish: true)),
            throwsA(isA<RpcError>().having((e) => e.code, 'code', code)),
          );
        });
      }

      test('a publish is dropped when another account signs in while the '
          'permission is read', () {
        fakeAsync((async) {
          final api = _SharedApi(const [])
            ..chats['chat-1'] = {'id': 'chat-1', 'share_id': 'share-9'};
          final permitted = Completer<Map<String, dynamic>>();
          final container = containerFor(
            api,
            stored: {'chat-1': chat('chat-1', shareId: 'share-9')},
            permissions: () => permitted.future,
          );
          Object? refused;
          ChatsService(container)
              .share(const ShareChat(id: 'chat-1', publish: true))
              .then<void>((_) {}, onError: (Object error) => refused = error);
          async.flushMicrotasks();
          _session = Object();
          container.invalidate(openWebUiAuthSessionEpochProvider);
          permitted.complete({
            'chat': {'share': true},
          });
          // However long the read of the permission is given.
          async.elapse(const Duration(seconds: 30));
          expect(
            refused,
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          );
        });
      });

      test('also while the permissions cannot be read: the server '
          'decides', () async {
        final share = await read(
          permissions: () => Future.error(StateError('unreadable')),
        );
        expect(share.canPublish, isTrue);
        expect(share.shareId, 'share-9');
      });
    });

    test('is not offered for the temporary chat the app has open, which is '
        'never loaded', () async {
      final service = ChatsService(containerFor(_SharedApi(const [])))
        ..turns = _AppTemporary('local:open-1');
      final share = await service.share(
        const ShareChat(id: 'local:open-1', publish: false),
      );
      expect(share.unavailable, ChatShareUnavailable.temporary);
    });

    for (final (kind, id, why) in [
      (
        'kept on this device',
        'direct-local:chat-2',
        ChatShareUnavailable.onDevice,
      ),
      ('of a Hermes session', 'local:hermes_s1', ChatShareUnavailable.hermes),
      ('temporary', 'local:chat-3', ChatShareUnavailable.temporary),
      (
        'its server does not have yet',
        'local:unsent-5',
        ChatShareUnavailable.unsent,
      ),
    ]) {
      test('is not offered for a chat $kind, and no server is asked', () async {
        final api = _SharedApi(const []);
        // As the core loads it: a Direct chat is known by where it is kept.
        final stored = id.startsWith('direct-local:')
            ? withChatStorageProvenance(chat(id), ChatStorageKind.directLocal)
            : id.startsWith('local:unsent')
            ? withChatStorageProvenance(chat(id), ChatStorageKind.openWebUi)
            : chat(id);
        final service = ChatsService(containerFor(api, stored: {id: stored}));
        final share = await service.share(ShareChat(id: id, publish: false));
        expect(share.unavailable, why);
        expect(share.shareId, isNull);
        expect(share.canPublish, isFalse);
        expect(share.audienceOffered, isFalse);
        await expectLater(
          service.share(ShareChat(id: id)),
          throwsA(
            isA<RpcError>()
                .having((e) => e.code, 'code', ConduitErrorCodes.unsupported)
                .having((e) => e.args['reason'], 'reason', why.name),
          ),
        );
        expect(api.chatReads, isEmpty);
      });
    }

    test(
      'is not offered for another user\'s chat in a shared folder',
      () async {
        final api = _SharedApi(const []);
        final share = await ChatsService(
          containerFor(
            api,
            stored: {'chat-4': chat('chat-4', userId: 'user-2')},
          ),
        ).share(const ShareChat(id: 'chat-4', publish: false));
        expect(share.unavailable, ChatShareUnavailable.readOnly);
        expect(api.chatReads, isEmpty);
      },
    );
  });
}

/// The turns service as far as a share reads it: [chatId] is the app's
/// open chat, and a temporary one.
final class _AppTemporary implements ChatTurns {
  _AppTemporary(this.chatId);

  final String chatId;

  @override
  bool appChatTemporary(String id) => id == chatId;

  @override
  ProviderContainer? scopeOf(String id) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
