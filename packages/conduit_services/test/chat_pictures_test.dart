import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/sync/id_remapper.dart' show RemapEvent;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/account_scope.dart';
import 'package:conduit_services/src/chat_pictures.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void next() => state = Object();
}

final _sessionProvider = NotifierProvider<_Session, Object>(_Session.new);

/// Tells of chats that get their server's id.
final class _Engine extends SyncEngine {
  final StreamController<RemapEvent> remaps =
      StreamController<RemapEvent>.broadcast(sync: true);

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => remaps.stream;
}

/// The account changes while a chat's pictures are named.
final class _Leaving extends ChatPictures {
  _Leaving(this.leave);

  final void Function() leave;

  @override
  Future<List<ChatMessageDto>> named(
    String chatId,
    List<ChatMessageDto> messages, {
    required AccountScope account,
  }) {
    final named = super.named(chatId, messages, account: account);
    leave();
    return named;
  }
}

const _png = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

Uint8List _bytes(int seed, {List<int> head = _png, int length = 90000}) {
  final random = Random(seed);
  return Uint8List.fromList([
    ...head,
    for (var i = head.length; i < length; i++) random.nextInt(256),
  ]);
}

String _url(List<int> bytes, {String type = 'image/png'}) =>
    'data:$type;base64,${base64.encode(bytes)}';

MessageBlockDto _filesOf(String url) => MessageBlockDto(
  kind: MessageBlockKind.files,
  files: [ChatFileDto(name: 'heron', image: true, dataUrl: url)],
);

/// A chat's own pictures, as a window gets them that reads them by name.
void main() {
  late CoreRuntime runtime;

  setUp(() async {
    final root = Directory.systemTemp.createTempSync('conduit_chat_pictures');
    addTearDown(() => root.deleteSync(recursive: true));
    runtime = await startTestCore(
      root,
      overrides: [
        syncEngineProvider.overrideWith(_Engine.new),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_sessionProvider),
        ),
      ],
    );
    addTearDown(runtime.dispose);
  });

  (ProtocolServices, ProtocolByteRoutes) host({bool names = true}) {
    final services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(
        window: runtime.window,
        namesChatPictures: names,
      ),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    final media = MediaService(ownServer: () async => null);
    addTearDown(media.close);
    services.attach(runtime.container);
    return (
      services,
      ProtocolByteRoutes(services: () => services, media: media),
    );
  }

  Future<void> store(String id, List<String> urls) => runtime.container
      .read(directLocalDatabaseProvider)
      .chatsDao
      .upsertLocalOnlyChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: id,
          title: id,
          createdAt: 100,
          updatedAt: 100,
          blob: {
            'title': id,
            'history': {
              'currentId': '$id-m',
              'messages': {
                '$id-m': {
                  'id': '$id-m',
                  'parentId': null,
                  'childrenIds': <String>[],
                  'role': 'user',
                  'content': 'What are these?',
                  'timestamp': 100,
                  'files': [
                    for (final url in urls) {'type': 'image', 'url': url},
                  ],
                },
              },
            },
          },
        ),
      );

  Future<List<ChatFileDto>> files(ProtocolServices services, String id) async =>
      (await services.chats.get(id))!.messages.single.files;

  Future<ByteResponse> read(
    ProtocolByteRoutes routes,
    String chat,
    String name,
  ) => routes.handle(
    ByteRequest(
      method: 'GET',
      url: Uri.parse('chat-pictures/$name'),
      headers: {'x-conduit-chat': Uri.encodeComponent(chat)},
      read: () => const Stream<Uint8List>.empty(),
    ),
  )!;

  test('a large picture is named, and read by its name for its chat', () async {
    final (services, routes) = host();
    final heron = _bytes(1);
    final small = _url(_bytes(2, length: 300));
    final svg = _url(
      utf8.encode('<svg><!--${'x' * 90000}--></svg>'),
      type: 'image/svg+xml',
    );
    await store('direct-local:pier', [_url(heron), small, svg]);
    await store('direct-local:quay', [_url(_bytes(3))]);

    final [named, inline, drawing] = await files(services, 'direct-local:pier');
    check(named.dataUrl).isNull();
    check(named.inChat!.size).equals(heron.length);
    check((inline.dataUrl, inline.inChat)).equals((small, null));
    // A page could run what is in it: never given out by itself.
    check((drawing.dataUrl, drawing.inChat)).equals((svg, null));

    final name = named.inChat!.name;
    final answer = await read(routes, 'direct-local:pier', name);
    check(answer.status).equals(200);
    check(answer.body! as List<int>).deepEquals(heron);
    check(answer.headers)
      ..['content-type'].equals('image/png')
      ..['x-content-type-options'].equals('nosniff');
    // Its chat's alone, and by nothing but its name.
    for (final (chat, asked) in [
      ('direct-local:quay', name),
      ('direct-local:pier', '1-${'0' * 32}'),
      ('direct-local:nowhere', name),
    ]) {
      final refused = await read(routes, chat, asked);
      check(refused.status).equals(404);
      check('${refused.body}')
        ..not((it) => it.contains(chat))
        ..not((it) => it.contains(asked));
    }
    // And again, though another chat was read since.
    check((await files(services, 'direct-local:pier')).first).equals(named);
    check((await read(routes, 'direct-local:pier', name)).status).equals(200);
  });

  test('a picture is worked out once, and another in its place has another '
      'name', () async {
    final (services, routes) = host();
    final heron = _bytes(1);
    await store('direct-local:pier', [_url(heron)]);
    Future<ChatPictureDto> named() async =>
        (await files(services, 'direct-local:pier')).single.inChat!;
    final first = await named();
    for (var i = 0; i < 3; i++) {
      check(await named()).equals(first);
    }
    final pictures = services.chats.pictures!;
    check(pictures.worked).equals(1);

    // The same message, place and length: one byte in the middle differs.
    final egret = Uint8List.fromList(heron)..[heron.length ~/ 2] ^= 1;
    await store('direct-local:pier', [_url(egret)]);
    final second = await named();
    check(second.name).not((it) => it.equals(first.name));
    check(pictures.worked).equals(2);
    final answer = await read(routes, 'direct-local:pier', second.name);
    check(answer.body! as List<int>).deepEquals(egret);
    // The one before is no longer in the chat.
    check((await read(routes, 'direct-local:pier', first.name)).status)
        .equals(404);
  });

  test('what only says that it is a picture is not given out', () async {
    final (services, routes) = host();
    final page = utf8.encode('<html><script>${'x' * 90000}</script></html>');
    await store('direct-local:pier', [_url(page)]);
    final [file] = await files(services, 'direct-local:pier');
    final answer = await read(routes, 'direct-local:pier', file.inChat!.name);
    check(answer.status).equals(404);
  });

  test('no picture is given to another account', () async {
    final (services, routes) = host();
    await store('direct-local:pier', [_url(_bytes(1))]);
    final [file] = await files(services, 'direct-local:pier');
    final reading = read(routes, 'direct-local:pier', file.inChat!.name);
    runtime.container.read(_sessionProvider.notifier).next();
    check((await reading).status).equals(404);
  });

  test(
    'a chat whose account is gone while it is named is not given out',
    () async {
      final (services, _) = host();
      await store('direct-local:pier', [_url(_bytes(1)), _url(_bytes(2))]);
      services.chats.pictures = _Leaving(
        runtime.container.read(_sessionProvider.notifier).next,
      );
      check(await services.chats.get('direct-local:pier')).isNull();
    },
  );

  test('a picture is as large as what is read of it', () async {
    final (services, routes) = host();
    for (final length in [90000, 90001, 90002]) {
      final heron = _bytes(1, length: length);
      final url = _url(heron).replaceFirst(',', ', ');
      await store('direct-local:pier', ['$url\n']);
      final [file] = await files(services, 'direct-local:pier');
      check(file.inChat!.size).equals(length);
      final answer = await read(routes, 'direct-local:pier', file.inChat!.name);
      check(answer.body! as List<int>).length.equals(length);
    }
  });

  test('an account that is gone leaves no pictures behind', () async {
    final (services, _) = host();
    await store('direct-local:pier', [_url(_bytes(1))]);
    await files(services, 'direct-local:pier');
    final pictures = services.chats.pictures!;
    check(pictures.kept).deepEquals(['direct-local:pier']);
    runtime.container.read(_sessionProvider.notifier).next();
    await pumpEventQueue();
    // Nobody asked for a picture since.
    check(pictures.kept).isEmpty();
  });

  test('a picture that an answer brought goes with its chat to the id its '
      'server gives it', () async {
    final (services, _) = host();
    final pictures = services.chats.pictures!;
    final account = AccountScope.capture(runtime.container);
    String brings(String chat, int seed) => pictures
        .namedInAnswer(chat, [
          _filesOf(_url(_bytes(seed))),
        ], account: () => account)
        .single
        .files!
        .single
        .inChat!
        .name;
    ChatMessageDto message(int seed) => ChatMessageDto(
      id: 'm$seed',
      role: 'user',
      content: '',
      timestampMs: 1,
      files: _filesOf(_url(_bytes(seed))).files!,
    );

    final early = brings('local:pier', 1);
    // The chat is being read as it gets its id.
    final reading = pictures.named('local:pier', [
      message(2),
    ], account: account);
    final engine =
        runtime.container.read(syncEngineProvider.notifier) as _Engine;
    engine.remaps.add(
      const RemapEvent(
        fromId: 'local:pier',
        toId: 'c-pier',
        entityKind: 'chat',
      ),
    );
    final late = brings('c-pier', 3);
    final read = (await reading).single.files.single.inChat!.name;
    check(pictures.kept).deepEquals(['c-pier']);
    for (final name in [early, late, read]) {
      check(await services.chats.picture('c-pier', name)).isNotNull();
    }
  });

  test('a host that names none gives them inside the message', () async {
    final (services, routes) = host(names: false);
    final url = _url(_bytes(1));
    await store('direct-local:pier', [url]);
    final [file] = await files(services, 'direct-local:pier');
    check((file.dataUrl, file.inChat)).equals((url, null));
    final name = '${url.length}-${'0' * 32}';
    check((await read(routes, 'direct-local:pier', name)).status).equals(404);
  });

  test('a deleted chat gives out no picture, nor a temporary one that is '
      'over', () async {
    final (services, routes) = host();
    final pictures = services.chats.pictures!;
    await store('direct-local:pier', [_url(_bytes(1))]);
    final [file] = await files(services, 'direct-local:pier');
    final name = file.inChat!.name;
    check(pictures.has('direct-local:pier', name)).isTrue();
    await services.chats.delete('direct-local:pier');
    check(pictures.has('direct-local:pier', name)).isFalse();
    check((await read(routes, 'direct-local:pier', name)).status).equals(404);

    final temporary = services.turns.temporary..start('local:quay');
    pictures.namedInAnswer('local:quay', [
      MessageBlockDto(kind: MessageBlockKind.files, files: [file]),
      _filesOf(_url(_bytes(1))),
    ], account: () => AccountScope.capture(runtime.container));
    check(pictures.has('local:quay', name)).isTrue();
    temporary.forget('local:quay');
    check(pictures.has('local:quay', name)).isFalse();
  });

  test('a chat forgotten while its pictures are named keeps none', () async {
    final pictures = ChatPictures();
    final account = AccountScope.capture(runtime.container);
    Future<String> read(int seed) async {
      final message = ChatMessageDto(
        id: 'm',
        role: 'user',
        content: '',
        timestampMs: 1,
        files: _filesOf(_url(_bytes(seed))).files!,
      );
      final named = pictures.named('pier', [message], account: account);
      pictures.forget('pier');
      return (await named).single.files.single.inChat!.name;
    }

    // Nothing was kept of it before, and then something.
    check(pictures.has('pier', await read(1))).isFalse();
    pictures.namedInAnswer('pier', [
      _filesOf(_url(_bytes(2))),
    ], account: () => account);
    check(pictures.has('pier', await read(3))).isFalse();
  });

  test('a picture that an answer and its message both have is worked out '
      'once', () async {
    final pictures = ChatPictures();
    final [named] = await pictures.named('pier', [
      ChatMessageDto(
        id: 'm',
        role: 'assistant',
        content: '',
        timestampMs: 1,
        files: _filesOf(_url(_bytes(1))).files!,
        blocks: [_filesOf(_url(_bytes(1)))],
      ),
    ], account: AccountScope.capture(runtime.container));
    check(pictures.worked).equals(1);
    check(named.blocks.single.files!.single.inChat)
      ..isNotNull()
      ..equals(named.files.single.inChat);
  });

  test('a picture that an answer brings while the chat is read stays until a '
      'read has it', () async {
    final pictures = ChatPictures();
    final account = AccountScope.capture(runtime.container);
    ChatMessageDto message(int seed) => ChatMessageDto(
      id: 'm$seed',
      role: 'user',
      content: '',
      timestampMs: 1,
      files: _filesOf(_url(_bytes(seed))).files!,
    );
    Future<String> read(List<int> seeds) async => (await pictures.named(
      'pier',
      [for (final seed in seeds) message(seed)],
      account: account,
    )).first.files.single.inChat!.name;
    String brings(int seed) => pictures
        .namedInAnswer('pier', [
          _filesOf(_url(_bytes(seed))),
        ], account: () => account)
        .single
        .files!
        .single
        .inChat!
        .name;

    final first = await read([1]);
    final early = brings(2);
    // It waits for the new picture's name, and an answer brings one then.
    final reading = read([3]);
    final late = brings(4);
    final third = await reading;
    bool has(String name) => pictures.has('pier', name);
    check([early, late, third].every(has)).isTrue();
    check(because: 'it is no longer in the chat', has(first)).isFalse();
    // Neither is stored yet, however often the chat is read.
    await read([3]);
    check([early, late, third].every(has)).isTrue();
    // One is, and later no longer: it goes. The other still waits.
    await read([3, 4]);
    await read([3]);
    check([early, third].every(has)).isTrue();
    check(because: 'it was in the chat, and is not now', has(late)).isFalse();
  });

  test('a picture in an answer keeps its name while that is written', () async {
    final pictures = ChatPictures();
    final heron = _bytes(1);
    List<MessageBlockDto> answer(String words) => [
      MessageBlockDto(kind: MessageBlockKind.text, markdown: words),
      MessageBlockDto(
        kind: MessageBlockKind.files,
        files: [ChatFileDto(name: 'heron', image: true, dataUrl: _url(heron))],
      ),
    ];
    AccountScope account() => AccountScope.capture(runtime.container);
    ChatPictureDto? named(String words) => pictures
        .namedInAnswer('pier', answer(words), account: account)
        .last
        .files!
        .single
        .inChat;
    final first = named('A');
    check(first).isNotNull();
    check(named('A heron')).equals(first);
    final read = await pictures.read('pier', first!.name);
    check(read!.bytes).deepEquals(heron);
  });
}
