import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _session = NotifierProvider<_Session, Object>(_Session.new);
final _route = NotifierProvider<_Session, Object>(_Session.new);

void main() {
  late _Server server;
  var channelsAllowed = true;
  Object? permissionsFailure;
  var clientMissing = false;

  ProviderContainer signedIn({bool signedIn = true, Object? channels = true}) {
    server = _Server();
    addTearDown(server.dispose);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        socketServiceProvider.overrideWithValue(null),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        userPermissionsProvider.overrideWith((ref) async {
          ref
            ..watch(openWebUiAuthSessionEpochProvider)
            ..watch(_route);
          if (permissionsFailure case final failure?) throw failure;
          if (clientMissing) return {};
          return {
            'features': {'channels': channels ?? channelsAllowed},
          };
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  for (final (what, status, page, inAccount, channels, refused) in [
    ('a channel that is gone', 404, false, true, true, true),
    ('a channel closed to the account', 403, false, true, true, true),
    ('an account without channels', 401, false, true, false, true),
    ('a token that ran out', 401, false, true, true, false),
    ("a proxy's page", 403, true, true, true, false),
    ('a lost sign-in', 403, false, false, true, false),
    ('a server that fails', 500, false, true, true, false),
  ]) {
    test('$what ($status) is ${refused ? '' : 'not '}a refusal', () async {
      final container = signedIn(signedIn: inAccount, channels: channels);
      await container.read(userPermissionsProvider.future);
      check(channelRefused(container.read, _refusal(status, page: page)))
          .equals(refused);
    });
  }

  test('no answer is no refusal', () {
    final container = signedIn();
    check(channelRefused(container.read, _noConnection())).isFalse();
    check(channelRefused(container.read, StateError('other'))).isFalse();
  });

  final messages = channelMessagesProvider('c1');
  final thread = threadMessagesProvider('c1', 'root');
  for (final (name, invalidate, read, own) in [
    (
      'a channel',
      (ProviderContainer c) => c.invalidate(messages),
      (ProviderContainer c) => c.read(messages.future),
      (ProviderContainer c) => c.read(messages.notifier).holdsOwnMessages,
    ),
    (
      'a thread',
      (ProviderContainer c) => c.invalidate(thread),
      (ProviderContainer c) => c.read(thread.future),
      (ProviderContainer c) => c.read(thread.notifier).holdsOwnMessages,
    ),
  ]) {
    test("the messages of $name stay the account's until another sign-in, and "
        'a refusal stays until a read goes through', () async {
      final container = signedIn();
      bool refused() => container.read(channelRefusedProvider('c1'));
      Future<void> again(Object? failure) async {
        server.failure = failure;
        invalidate(container);
        await read(container).then<void>((_) {}, onError: (_) {});
      }

      await again(null);
      check(own(container)).isTrue();
      await again(_noConnection());
      check(own(container)).isTrue();
      check(refused()).isFalse();
      await again(_refusal(403));
      check(refused()).isTrue();
      check(container.read(channelRefusedProvider('c2'))).isFalse();
      await again(_noConnection());
      check(refused()).isTrue();
      // The sign-in ran out next: that says nothing of the channel.
      await again(_refusal(401));
      check(refused()).isTrue();
      await again(null);
      check(refused()).isFalse();
      check(own(container)).isTrue();

      await again(_refusal(403));
      server.failure = _noConnection();
      container.read(_session.notifier).change();
      await read(container).then<void>((_) {}, onError: (_) {});
      check(own(container)).isFalse();
      check(refused()).isFalse();
    });
  }

  test("a thread's answer says nothing against the channel's own", () {
    final container = signedIn();
    final refusals = container.read(refusedChannelsProvider.notifier);
    bool? threadOnly() =>
        container.read(refusedChannelsProvider)['c1']?.threadOnly;
    refusals.readEnded('c1', _refusal(404), true);
    check(threadOnly()).equals(true);
    refusals.readEnded('c1', _refusal(403));
    check(threadOnly()).equals(false);
    refusals
      ..readEnded('c1', _refusal(404), true)
      ..readEnded('c1', null, true);
    check(threadOnly()).equals(false);
    refusals.readEnded('c1');
    check(threadOnly()).isNull();
  });

  test('a 401 counts once the permissions say why, and the open channel is '
      'nobody\'s after another sign-in', () async {
    channelsAllowed = true;
    final container = signedIn(channels: null);
    await container.read(userPermissionsProvider.future);
    container.read(refusedChannelsProvider.notifier)
      ..readEnded('c1', _refusal(401))
      ..readEnded('c1', _noConnection());
    check(container.read(channelRefusedProvider('c1'))).isFalse();
    channelsAllowed = false;
    container.invalidate(userPermissionsProvider);
    await container.read(userPermissionsProvider.future);
    check(container.read(channelRefusedProvider('c1'))).isTrue();

    // Asked again by another route, for the same account: the no holds until
    // there is another answer.
    addTearDown(() => permissionsFailure = null);
    permissionsFailure = _noConnection();
    container.read(_route.notifier).change();
    check(container.read(channelRefusedProvider('c1'))).isTrue();
    await container
        .read(userPermissionsProvider.future)
        .then<void>((_) {}, onError: (_) {});
    check(container.read(channelRefusedProvider('c1'))).isTrue();
    permissionsFailure = null;
    // Nor is it one when there is no client to ask with for a moment.
    addTearDown(() => clientMissing = false);
    clientMissing = true;
    container.read(_route.notifier).change();
    await container.read(userPermissionsProvider.future);
    check(container.read(channelRefusedProvider('c1'))).isTrue();
    clientMissing = false;
    channelsAllowed = true;
    container.read(_route.notifier).change();
    await container.read(userPermissionsProvider.future);
    check(container.read(channelRefusedProvider('c1'))).isFalse();
    channelsAllowed = false;
    container.read(_route.notifier).change();
    await container.read(userPermissionsProvider.future);
    check(container.read(channelRefusedProvider('c1'))).isTrue();

    // Read anew for another account, it is not known yet.
    container.read(_session.notifier).change();
    container
        .read(refusedChannelsProvider.notifier)
        .readEnded('c1', _refusal(401));
    check(container.read(channelRefusedProvider('c1'))).isFalse();

    const open = Channel(id: 'c1', name: 'harbour');
    container.read(activeChannelProvider.notifier).set(open);
    check(container.read(activeChannelProvider)).equals(open);
    container.read(_session.notifier).change();
    check(container.read(activeChannelProvider)).isNull();
  });
}

final class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void change() => state = Object();
}

DioException _noConnection() => DioException.connectionError(
  requestOptions: RequestOptions(),
  reason: 'down',
);

DioException _refusal(int status, {bool page = false}) =>
    DioException.badResponse(
      statusCode: status,
      requestOptions: RequestOptions(),
      response: Response(
        requestOptions: RequestOptions(),
        statusCode: status,
        headers: Headers.fromMap({
          Headers.contentTypeHeader: [
            page ? 'text/html' : Headers.jsonContentType,
          ],
        }),
      ),
    );

final class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'garden',
          name: 'Garden',
          url: 'https://garden.example.test',
        ),
        workerManager: WorkerManager(),
      );

  Object? failure;

  List<Map<String, dynamic>> _answer() {
    if (failure case final failure?) throw failure;
    return [
      {'id': 'm1', 'channel_id': 'c1', 'user_id': 'u1', 'content': 'Low tide.'},
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => _answer();

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => _answer();
}
