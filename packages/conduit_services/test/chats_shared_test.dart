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

  @override
  Future<List<Map<String, dynamic>>> getSharedChats({int page = 1}) async {
    asked.add(page);
    return page <= pages.length ? pages[page - 1] : const [];
  }
}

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
