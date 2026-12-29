import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_http_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_rest_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

HermesConfig _config(String baseUrl) => HermesConfig(
  enabled: true,
  name: 'Gate pier',
  baseUrl: baseUrl,
  mode: HermesBackendMode.desktopGateway,
  desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
  connectionId: 'gate-pier',
);

/// What the gate of a real Hermes answers once the session is gone.
const _refusal =
    '{"error":"unauthenticated","detail":"Unauthorized",'
    '"reason":"no_cookie","login_url":"/login"}';

/// A web view's page on that dashboard. Reloaded, its document goes on for a
/// moment, still "complete", and takes the requests it began with it as it goes.
final class _Page implements HermesDashboardPage {
  _Page(this.wire);

  final List<String> wire;
  var _document = 1;
  var _state = 'complete';
  final _window = <String>{};

  static const _moment = Duration(milliseconds: 5);

  @override
  Future<void> get loaded async {}

  @override
  Future<Uri?> currentUrl() async => Uri.parse('https://hermes.example/login');

  @override
  Future<Object?> callAsyncJavaScript(
    String functionBody,
    Map<String, Object?> arguments,
  ) async {
    final document = _document;
    wire.add(
      '${arguments['method']} ${Uri.parse(arguments['url']! as String).path}',
    );
    await Future<void>.delayed(_moment * 2);
    // As `HermesDashboardRestBridge` tells a script that failed.
    if (document != _document) {
      throw StateError('Hermes dashboard request failed.');
    }
    return {'status': 401, 'body': _refusal};
  }

  @override
  Future<Object?> evaluateJavaScript(String source) async {
    final name = RegExp(r'window\.(\w+)').firstMatch(source)?[1];
    if (name != null && source.contains('$name = true')) {
      _window.add(name);
      return true;
    }
    return name != null && _window.contains(name) ? null : _state;
  }

  @override
  Future<void> reload() async {
    unawaited(
      Future<void>.delayed(_moment, () async {
        wire.add('page');
        _document++;
        _window.clear();
        _state = 'loading';
        await Future<void>.delayed(_moment);
        _state = 'complete';
      }),
    );
  }

  @override
  Future<void> dispose() async {}
}

/// The status a gated Hermes tells without a sign-in.
final class _Gated implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(jsonEncode({'auth_required': true}), 200);

  @override
  void close({bool force = false}) {}
}

final class _Connection extends HermesConfigController {
  _Connection(this.config);

  final HermesConfig config;

  @override
  HermesConfig build() => config;

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _Agent extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel(name: 'Gate pier');
}

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

/// The whole way from the dashboard's refusal to what the person is told: a
/// session that ran out while the app was closed.
void main() {
  late List<String> wire;
  late ProviderContainer app;
  late Future<void> Function() close;

  // The phones send from a hidden page, the Mac's service with the cookies.
  for (final page in [true, false]) {
    group(page ? 'over the page:' : 'with the cookies:', () {
      Future<void> open() async {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        HermesLocalDocumentTrustStore.debugResetRuntimeState();
        wire = [];
        var config = _config('https://hermes.example');
        if (!page) {
          final gate = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => gate.close(force: true));
          gate.listen((request) {
            final status = request.uri.path == '/api/status';
            if (!status) wire.add('${request.method} ${request.uri.path}');
            request.response
              ..statusCode = status ? 200 : 401
              ..write(status ? '{"auth_required":true}' : _refusal)
              ..close().ignore();
          });
          config = _config('http://127.0.0.1:${gate.port}');
        }
        final service = HermesDesktopApiService(
          config: config,
          dio: page ? (Dio()..httpClientAdapter = _Gated()) : null,
          dashboardBridgeFactory: ({required root, required accessHeaders}) =>
              page
              ? HermesDashboardRestSession(
                  root: root,
                  accessHeaders: accessHeaders,
                  openPage: (_, _) => _Page(wire),
                  readyStatePoll: const Duration(milliseconds: 1),
                )
              : HermesDashboardHttpSession(
                  root: root,
                  accessHeaders: accessHeaders,
                  jar: HermesDashboardCookieJar(),
                ),
        );
        final database = AppDatabase(NativeDatabase.memory());
        app = ProviderContainer(
          overrides: [
            openWebUiDatabaseAccessProvider.overrideWith(
              _OpenDatabaseAccess.new,
            ),
            appDatabaseProvider.overrideWithValue(database),
            directLocalDatabaseProvider.overrideWithValue(database),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            hermesConfigProvider.overrideWith(() => _Connection(config)),
            hermesApiServiceProvider.overrideWithValue(service),
            selectedModelProvider.overrideWith(_Agent.new),
            reviewerModeProvider.overrideWithValue(false),
          ],
        )..read(hermesConfigProvider);
        close = () async {
          app.dispose();
          service.close();
          await database.close();
          HermesLocalDocumentTrustStore.debugResetRuntimeState();
          PreferencesStore.debugReset();
        };
      }

      // The page's reload takes time, which is fake. A real socket can't have
      // that, and nothing waits on the clock there.
      void told(String description, Future<void> Function() body) {
        Future<void> whole() async {
          await open();
          try {
            await body();
          } finally {
            await close();
          }
        }

        test(description, page ? () => onFakeTime(whole) : whole);
      }

      told(
        'a message says that the sign-in ended, and its card offers the next',
        () async {
          ChatMessage? answer;
          app.listen(chatMessagesProvider, (_, messages) {
            answer = messages.where((m) => m.role == 'assistant').lastOrNull;
          });
          await durableSend(app, 'Which berth is free after the storm?', null);

          check(answer?.error?.failure?.code)
              .equals(AnswerErrorCode.signedOut.name);
          check(answer?.error?.failure?.name).equals('Gate pier');
          check(hermesErrorSurfaceOf(answer!)?.kind)
              .equals(HermesErrorKind.gatewaySignIn);
          check(wire).deepEquals([
            'POST /api/auth/ws-ticket',
            if (page) 'page',
            'POST /api/auth/ws-ticket',
          ]);
        },
      );

      told('the list of chats says so, too', () async {
        app.listen(hermesSessionsProvider, (_, _) {});
        await check(app.read(hermesSessionsProvider.future)).throws<Object>();
        check(hermesSignedOut(app.read(hermesSessionsProvider).error)).isTrue();
        check(wire.where((sent) => sent != 'page')).length.equals(2);
      });

      told('both at once, they wait for one another', () async {
        app.listen(hermesSessionsProvider, (_, _) {});
        ChatMessage? answer;
        app.listen(chatMessagesProvider, (_, messages) {
          answer = messages.where((m) => m.role == 'assistant').lastOrNull;
        });
        await durableSend(app, 'Which berth is free after the storm?', null);
        await check(app.read(hermesSessionsProvider.future)).throws<Object>();
        check(answer?.error?.failure?.code)
            .equals(AnswerErrorCode.signedOut.name);
        check(hermesSignedOut(app.read(hermesSessionsProvider).error)).isTrue();
      });
    });
  }
}
