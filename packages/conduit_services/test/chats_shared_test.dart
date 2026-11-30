@TestOn('vm')
library;

import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show libreChatFileBaseUrlProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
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

void main() {
  ProviderContainer containerFor(
    ApiService api, {
    PrimaryAccountKind kind = PrimaryAccountKind.openWebUi,
  }) {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => _session),
        primaryAccountKindProvider.overrideWithValue(kind),
        libreChatFileBaseUrlProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('lists every page of links, each with the link on the account\'s '
      'server', () async {
    final api = _SharedApi(<List<Map<String, dynamic>>>[
      [for (var n = 1; n <= 60; n++) _row(n)],
      [_row(61), _row(62, shareId: '')],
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
    // A row without a share id is still listed, to unshare; it has no link.
    expect(list.chats.last.chatId, 'chat-62');
    expect(list.chats.last.url, isNull);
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
}
