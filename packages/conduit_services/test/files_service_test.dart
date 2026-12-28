@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart'
    show WorkspaceSessionChanged;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:fake_async/fake_async.dart';
import 'package:image/image.dart' as img;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/account_scope.dart'
    show accountSwitchCountProvider;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server',
  name: 'Home server',
  url: 'https://home.invalid',
);

/// `POST /upload`'s service over one signed-in account whose server
/// answers from memory.
void main() {
  late _Api api;
  late Object epoch;
  Object? detailFails;

  setUp(() {
    api = _Api();
    epoch = Object();
    detailFails = null;
  });
  tearDown(() => api.dispose());

  ProviderContainer container({
    bool attaching = true,
    Future<Map<String, dynamic>>? permissions,
  }) {
    final container = ProviderContainer(
      // A failed read stays failed (no retry timer left running).
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        authStateManagerProvider.overrideWith(_SignedIn.new),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        activeServerProvider.overrideWith((ref) async => _server),
        if (permissions == null)
          openWebUiAttachingSwitchedOnProvider.overrideWithValue(attaching),
        userPermissionsProvider.overrideWith(
          (_) => permissions ?? Future.value(const {}),
        ),
        workspaceModelDetailProvider.overrideWith((ref, id) async {
          if (detailFails case final error?) throw error;
          return null;
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('a file goes up under the account its request began with', () async {
    final c = container();
    await c.read(authStateManagerProvider.future);
    final files = FilesService(c);
    final began = files.session();
    // Another account signs in while the body is still arriving.
    epoch = Object();
    c.invalidate(openWebUiAuthSessionEpochProvider);
    await expectLater(
      files.upload(
        name: 'trail-map.pdf',
        bytes: Uint8List.fromList([1, 2, 3]),
        session: began,
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(api.uploaded, isEmpty, reason: 'it went to the next account');
    // Under the account it began with, it goes.
    final file = await files.upload(
      name: 'trail-map.pdf',
      bytes: Uint8List.fromList([1, 2, 3]),
      session: files.session(),
    );
    expect(file.name, 'trail-map.pdf');
    expect(api.uploaded, ['trail-map.pdf']);
  });

  test('a file goes only to the server of the account it names', () async {
    final c = container();
    await c.read(authStateManagerProvider.future);
    final files = FilesService(c);
    Future<UploadedFile> send(String? account) => files.upload(
      name: 'trail-map.pdf',
      bytes: Uint8List.fromList([1, 2, 3]),
      session: files.session(),
      account: account,
    );
    await expectLater(
      send('another'),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(api.uploaded, isEmpty);
    await send(api.serverConfig.id);
    await send(null);
    expect(api.uploaded, hasLength(2));
  });

  test('where the account may add no files to a message, a note still takes '
      'one', () async {
    final c = container(attaching: false);
    await c.read(authStateManagerProvider.future);
    final files = FilesService(c);
    Future<UploadedFile> send({required bool forMessage}) => files.upload(
      name: 'trail-map.pdf',
      bytes: Uint8List.fromList([1, 2, 3]),
      session: files.session(),
      forMessage: forMessage,
    );
    await expectLater(
      send(forMessage: true),
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['reason'],
          'why',
          'uploadsNotAllowed',
        ),
      ),
    );
    expect(api.uploaded, isEmpty);
    await send(forMessage: false);
    expect(api.uploaded, hasLength(1));
  });

  test('a file for a message waits until the server has said what the account '
      'may do, and goes to no account that came meanwhile', () {
    for (final another in [false, true]) {
      fakeAsync((clock) {
        final said = Completer<Map<String, dynamic>>();
        final c = container(permissions: said.future);
        unawaited(c.read(authStateManagerProvider.future));
        clock.flushMicrotasks();
        final files = FilesService(c);
        Object? refused;
        files
            .upload(
              name: 'trail-map.pdf',
              bytes: Uint8List.fromList([1, 2, 3]),
              session: files.session(),
              forMessage: true,
            )
            .then<void>((_) {}, onError: (Object error) => refused = error);
        clock.elapse(const Duration(seconds: 2));
        expect(refused, isNull);
        expect(api.uploaded, isEmpty);
        if (another) {
          epoch = Object();
          c.invalidate(openWebUiAuthSessionEpochProvider);
        }
        said.complete({
          'chat': {'file_upload': another},
        });
        clock.flushMicrotasks();
        expect(
          refused,
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            another
                ? ConduitErrorCodes.sessionExpired
                : ConduitErrorCodes.unsupported,
          ),
        );
        expect(api.uploaded, isEmpty);
      });
    }
  });

  test('a picture is scaled down to the account\'s Image Compression size, '
      'bounded by the server\'s limit, before it goes up', () async {
    api.uiSettings = <String, dynamic>{
      'imageCompression': true,
      'imageCompressionSize': <String, dynamic>{'width': 200, 'height': ''},
      'imageCompressionInChannels': false,
    };
    api.serverDefaults = const ServerInterfaceDefaults(
      imageCompressionLimit: (width: null, height: 150),
    );
    final c = container();
    await c.read(authStateManagerProvider.future);
    final files = FilesService(c);
    final photo = img.encodePng(img.Image(width: 800, height: 400));

    final file = await files.upload(
      name: 'harbour.png',
      bytes: photo,
      session: files.session(),
      contentType: 'image/png',
    );
    final sent = img.decodePng(Uint8List.fromList(api.bytes.last))!;
    expect((sent.width, sent.height), (200, 100));
    expect(file.size, api.bytes.last.length);

    // In a channel, without Compress Images in Channels, only the server's
    // limit applies.
    await files.upload(
      name: 'harbour.png',
      bytes: photo,
      session: files.session(),
      contentType: 'image/png',
      channelId: 'channel-1',
    );
    final inChannel = img.decodePng(Uint8List.fromList(api.bytes.last))!;
    expect((inChannel.width, inChannel.height), (300, 150));

    // The account's settings cannot be read: the server's limit still
    // applies.
    api.userSettingsFail = true;
    await files.upload(
      name: 'harbour.png',
      bytes: photo,
      session: files.session(),
      contentType: 'image/png',
    );
    final unread = img.decodePng(Uint8List.fromList(api.bytes.last))!;
    expect((unread.width, unread.height), (300, 150));
    api.userSettingsFail = false;

    // Nothing asks for a smaller picture: it goes as it is.
    api.uiSettings = const <String, dynamic>{};
    api.serverDefaults = const ServerInterfaceDefaults();
    await files.upload(
      name: 'harbour.png',
      bytes: photo,
      session: files.session(),
      contentType: 'image/png',
    );
    expect(api.bytes.last, photo);
  });

  // `GET /files/{server}/{file}`, as the native chat page opens a
  // question's file: by the account in use's id, through its client.
  test('a file of the account in use is handed over with its type; another '
      'account\'s is refused', () async {
    final c = container();
    await c.read(authStateManagerProvider.future);
    final files = FilesService(c);
    api.contents['file-tides'] = base64Encode(utf8.encode('%PDF-1.7 tides'));
    api.contents['file-heron'] = 'data:image/png;base64,iVBORw0KGgo=';

    final pdf = await files.download('server', 'file-tides');
    expect(utf8.decode(pdf.bytes), '%PDF-1.7 tides');
    expect(pdf.contentType, 'application/pdf');
    final png = await files.download('server', 'file-heron');
    expect(png.contentType, 'image/png');
    expect(png.bytes.take(4), [0x89, 0x50, 0x4E, 0x47]);

    await expectLater(
      files.download('another-server', 'file-tides'),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    expect(api.asked, ['file-tides', 'file-heron']);
  });

  test('a model\'s picture is not handed over once another account signs in '
      'while it loads', () async {
    final c = container();
    await c.read(authStateManagerProvider.future);
    // Settled, as in a running daemon: the account in charge is known.
    await c.read(activeServerProvider.future);
    c.read(primaryAccountProvider);
    c.read(accountSwitchCountProvider);
    final files = FilesService(c);
    final gate = Completer<void>();
    api.avatarGate = gate.future;
    final loading = files.modelImage('server', 'trail-guide');
    await api.avatarAsked.future;
    // Another account signs in while the picture is on its way.
    epoch = Object();
    c.invalidate(openWebUiAuthSessionEpochProvider);
    gate.complete();
    await expectLater(
      loading,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    // Under the account in charge, it is handed over.
    api.avatarAsked = Completer<void>();
    final image = await files.modelImage('server', 'trail-guide');
    expect(image.contentType, 'image/png');
  });

  test('a model\'s picture is not fetched once the session it was asked '
      'under has changed', () async {
    final c = container();
    await c.read(authStateManagerProvider.future);
    await c.read(activeServerProvider.future);
    c.read(primaryAccountProvider);
    c.read(accountSwitchCountProvider);
    final files = FilesService(c);
    detailFails = const WorkspaceSessionChanged();
    await expectLater(
      files.modelImage('server', 'trail-guide'),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(api.avatarAsked.isCompleted, isFalse, reason: 'it was fetched');
    // Unreadable for another reason (offline): the endpoint still answers.
    detailFails = StateError('offline');
    c.invalidate(workspaceModelDetailProvider);
    final image = await files.modelImage('server', 'trail-guide');
    expect(image.contentType, 'image/png');
  });
}

final class _SignedIn extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'token');
}

/// The account's server, answered from memory.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  final uploaded = <String>[];
  final bytes = <List<int>>[];
  Map<String, dynamic> uiSettings = const <String, dynamic>{};
  bool userSettingsFail = false;
  ServerInterfaceDefaults serverDefaults = const ServerInterfaceDefaults();

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (userSettingsFail) throw StateError('settings unread');
    return <String, dynamic>{'ui': uiSettings};
  }

  @override
  Future<ServerInterfaceDefaults> getServerInterfaceDefaults() async =>
      serverDefaults;
  Future<void>? avatarGate;
  var avatarAsked = Completer<void>();

  @override
  Future<List<int>?> getWorkspaceModelAvatar(
    String id, {
    String? imageUrl,
  }) async {
    avatarAsked.complete();
    final gate = avatarGate;
    avatarGate = null;
    if (gate != null) await gate;
    return const [0x89, 0x50, 0x4E, 0x47, 0, 0];
  }

  /// Each file's content as the core answers it: a data URL for an image,
  /// bare base64 for anything else.
  final contents = <String, String>{};
  final asked = <String>[];

  @override
  Future<String> getFileContent(
    String fileId, {
    int? maxBytes,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    asked.add(fileId);
    return contents[fileId]!;
  }

  @override
  Future<String> uploadFileBytes(
    String fileName,
    List<int> bytes, {
    void Function(int sent, int total)? onProgress,
    Map<String, dynamic>? metadata,
  }) async {
    uploaded.add(fileName);
    this.bytes.add(bytes);
    return 'file-${uploaded.length}';
  }
}
