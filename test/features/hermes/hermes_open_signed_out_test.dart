import 'dart:convert';

import 'package:conduit/features/hermes/services/hermes_dashboard_sign_in.dart';
import 'package:conduit/features/hermes/widgets/hermes_bot_tile.dart';
import 'package:conduit/features/hermes/widgets/hermes_session_tile.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _l10n = AppLocalizationsEn();

/// A dashboard that answers every request with [body].
final class _Refusing implements HermesDashboardBridge {
  _Refusing(this.body);

  final String body;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri uri, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async => (status: 401, body: this.body);

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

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

final class _SignIn extends HermesDashboardSignIn {
  var opened = 0;

  @override
  Future<HermesDashboardSignInOutcome> signIn(HermesConfig config) async {
    opened++;
    return HermesDashboardSignInOutcome.signedIn;
  }
}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

/// What a tap on a row still on screen says once the sign-in at its Hermes has
/// ended, from the dashboard's refusal on.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final bot in [false, true]) {
    for (final signedOut in [true, false]) {
      testWidgets('${bot ? 'a bot' : 'a chat'} can\'t be opened: '
          '${signedOut ? 'the sign-in ended' : 'a proxy refuses'}', (
        tester,
      ) async {
        final service = HermesDesktopApiService(
          config: const HermesConfig(
            enabled: true,
            baseUrl: 'https://hermes.example',
            mode: HermesBackendMode.desktopGateway,
            desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
          ),
          dio: Dio()..httpClientAdapter = _Gated(),
          dashboardBridgeFactory: ({required root, required accessHeaders}) =>
              _Refusing(signedOut ? '{"error":"session_expired"}' : 'Sign in'),
        );
        addTearDown(service.close);
        final signIn = _SignIn();
        late WidgetRef ref;
        final row = ValueNotifier(true);
        addTearDown(row.dispose);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              hermesApiServiceProvider.overrideWithValue(service),
              hermesActiveConnectionNameProvider.overrideWithValue('Gate pier'),
              hermesDashboardSignInProvider.overrideWithValue(signIn),
              modelsProvider.overrideWith(_NoModels.new),
              reviewerModeProvider.overrideWithValue(false),
            ],
            child: MaterialApp(
              localizationsDelegates: conduitLocalizationsDelegates,
              home: Scaffold(
                body: ValueListenableBuilder(
                  valueListenable: row,
                  builder: (_, listed, _) => listed
                      ? Consumer(
                          builder: (_, given, _) {
                            ref = given;
                            return const SizedBox.shrink();
                          },
                        )
                      : const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        final context = tester.element(find.byType(Consumer));
        final opening = bot
            ? openHermesBotChat(
                context,
                ref,
                const HermesBot(name: 'tides', title: 'Tides'),
              )
            : openHermesSessionSaying(
                context,
                ref,
                const HermesSessionSummary(id: 'chat-1', title: 'Tide tables'),
              );
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 500));
        expect(await opening, HermesSessionOpenOutcome.failed);
        final again = find.text(_l10n.hermesGatewaySignInAgain);
        expect(
          find.text(
            signedOut
                ? _l10n.answerErrorSignedOut('Gate pier')
                : _l10n.hermesSessionLoadFailed,
          ),
          findsOneWidget,
        );
        expect(again, signedOut ? findsOneWidget : findsNothing);
        if (signedOut) {
          // Its list was folded, or another page came.
          row.value = false;
          await tester.pump();
          expect(context.mounted, isFalse);
          await tester.tap(again);
          await tester.pump();
          expect(signIn.opened, 1);
        }
        await tester.pumpAndSettle(const Duration(seconds: 10));
      });
    }
  }
}
