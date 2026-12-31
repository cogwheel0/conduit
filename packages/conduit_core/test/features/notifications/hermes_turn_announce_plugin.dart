part of 'hermes_turn_announce_test.dart';

/// What the plugin was sent while the first request was held, everything
/// it was sent, and whether the session counts as watched after.
typedef _Overlap = ({
  List<Object?> whileHeld,
  List<Object?> sent,
  bool watched,
});

_LiveCall _call(ProviderContainer container) =>
    container.read(chatVoiceModeControllerProvider.notifier) as _LiveCall;

/// Where the edited dashboard connection `conn-1` points.
final _dashboardAddress = NotifierProvider<_Address, String>(_Address.new);

final class _Address extends Notifier<String> {
  @override
  String build() => 'https://hermes.example/v1';

  void moveTo(String baseUrl) => state = baseUrl;
}

/// The daemon's host with one dashboard connection, `conn-1`, that the test
/// can edit ([_dashboardAddress]).
ProviderContainer _editableMac(
  _PluginFactory factory, {
  HermesPushWatches? watches,
}) => ProviderContainer(
  overrides: [
    ...hermesSessionWatchWithoutPush(),
    if (watches != null) hermesPushWatchesProvider.overrideWithValue(watches),
    pushBackendFactoryProvider.overrideWithValue(factory),
    hermesConnectionsProvider.overrideWith(
      (ref) => [_dashboardAt(ref.watch(_dashboardAddress))],
    ),
  ],
);

HermesConnectionProfile _dashboardAt(String baseUrl) => HermesConnectionProfile(
  id: 'conn-1',
  name: 'Workshop',
  documentTrustPrincipalId: 'principal-1',
  baseUrl: baseUrl,
  mode: HermesBackendMode.desktopGateway,
);

/// A call live in the test's host until [end] hangs it up.
final class _LiveCall extends ChatVoiceModeController {
  @override
  ChatVoiceModeSnapshot build() => ChatVoiceModeSnapshot(
    phase: ChatVoiceModePhase.listening,
    startedAt: DateTime.utc(2026, 12, 17, 9),
  );

  void end() =>
      state = const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.ended);

  /// A new call, started after the one before ended.
  void callAgain() => state = ChatVoiceModeSnapshot(
    phase: ChatVoiceModePhase.listening,
    startedAt: DateTime.utc(2026, 12, 17, 9, 5),
  );
}

/// The turn's reply finished, and not as a failure.
void _checkFinished(ProviderContainer container) {
  final reply = container.read(chatMessagesProvider).single;
  check(reply.isStreaming).isFalse();
  check(reply.error).isNull();
}

/// The Conduit plugin on a gateway's API server: what each request was
/// sent to and with, answered as the plugin does, or as a Hermes without it.
final class _PluginEndpoint implements HttpClientAdapter {
  final paths = <String>[];
  final bodies = <Object?>[];
  bool refuse = false;

  /// Answers as a plugin older than 1.2.0 does to `unwatch`.
  bool unknownOp = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add(options.uri.toString());
    final body = jsonDecode(options.data as String);
    bodies.add(body);
    final unknown = unknownOp && body is Map && body['op'] == 'unwatch';
    return ResponseBody.fromString(
      refuse
          ? '{"error":{"code":"platform_unavailable"}}'
          : unknown
          ? '{"ok":false,"error":"unknown_op"}'
          : '{"ok":true}',
      refuse ? 503 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The Conduit plugin behind a dashboard's sign-in. While [holding], a
/// request is answered only once it completes.
final class _PluginDashboard implements HermesDashboardClient {
  final bodies = <Object?>[];
  bool refuse = false;
  bool unknownOp = false;
  Future<void>? holding;

  @override
  Future<HermesDashboardResponse> request(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  }) async {
    if (path != '/api/plugins/conduit/v1/events') {
      return const HermesDashboardResponse(404, '{}');
    }
    bodies.add(body);
    await holding;
    if (unknownOp && body is Map && body['op'] == 'unwatch') {
      return const HermesDashboardResponse(
        200,
        '{"ok":false,"error":"unknown_op"}',
      );
    }
    return refuse
        ? const HermesDashboardResponse(503, '{}')
        : const HermesDashboardResponse(200, '{"ok":true}');
  }

  @override
  Future<bool> gatewayRunning() async => true;

  @override
  void close() {}
}

/// The daemon's host: no push subscription of its own, and one saved
/// Hermes connection, `conn-1`.
List<Override> _macHost(
  _PluginEndpoint endpoint,
  _PluginDashboard dashboard, {
  required bool desktop,
}) => [
  ...hermesSessionWatchWithoutPush(),
  pushBackendFactoryProvider.overrideWithValue(
    _PluginFactory(endpoint, dashboard),
  ),
  hermesConnectionsProvider.overrideWithValue([
    HermesConnectionProfile(
      id: 'conn-1',
      name: 'Workshop',
      documentTrustPrincipalId: 'principal-1',
      baseUrl: 'https://hermes.example/v1',
      mode: desktop
          ? HermesBackendMode.desktopGateway
          : HermesBackendMode.responsesApi,
    ),
  ]),
];

final class _PluginFactory implements PushBackendFactory {
  _PluginFactory(this._endpoint, this._dashboard);

  final _PluginEndpoint _endpoint;
  final _PluginDashboard _dashboard;

  /// How many clients were opened.
  int opens = 0;

  @override
  Future<PushBackend> open(PushTarget target) async {
    opens++;
    return switch (target) {
      HermesPushTarget(mode: HermesBackendMode.desktopGateway) =>
        HermesDashboardPushBackend(client: _dashboard, profile: 'default'),
      _ => HermesApiPushBackend(
        root: HermesApiPushBackend.rootOf(
          target is HermesPushTarget ? target.baseUrl : '',
        ),
        dio: Dio()..httpClientAdapter = _endpoint,
      ),
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}
