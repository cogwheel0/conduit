@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatRepliesRunProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart'
    show LibreChatAccount, LibreChatRegistry, LibreChatUnreadAccount;
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart'
    show LibreChatUser;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart'
    show LibreChatAuthService, LibreChatSignedIn;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show coreStringsProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:dio/dio.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart' show dropTestPreferences;

part 'librechat_sign_in_https_cases.dart';

/// A LibreChat sign-in step puts its account in charge only while it is the
/// sign-in under way, under the account in charge when it began: through
/// the core's real account storage and switch, against the core's fake
/// LibreChat server (an in-process Dio adapter). No network.
void main() {
  late _Bench bench;

  setUp(() async => bench = await _Bench.start());
  tearDown(() => bench.close());

  test('a sign-in overtaken while Open WebUI parks for it puts no account in '
      'charge', () async {
    LibreChatSignInResult? newer;
    // A newer sign-in begins (and is refused) while the first one's switch
    // parks Open WebUI.
    bench.auth.duringPark = () async {
      newer = await bench.service.signIn(
        LibreChatSignIn(url: bench.fake.baseUrl, email: _blake, password: 'x'),
      );
    };

    final first = await bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _avery,
        password: 'pw-avery',
      ),
    );

    expect(newer?.outcome, LibreChatSignInOutcome.rejected);
    expect(first.outcome, LibreChatSignInOutcome.expired);
    expect(bench.preferred(), PreferredBackend.owui);
    expect(await bench.activeLibreChat(), isNull);
    expect(bench.owuiSwitches, contains('owui'), reason: 'Open WebUI back');
  });

  test(
    'a code sent for a flow that is gone leaves the sign-in under way alone',
    () async {
      final asked = Completer<void>();
      final release = Completer<void>();
      bench.fake.beforeAnswer = (request) async {
        if (request.path.endsWith('/api/auth/login') && !release.isCompleted) {
          if (!asked.isCompleted) asked.complete();
          await release.future;
        }
      };
      final signingIn = bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _avery,
          password: 'pw-avery',
        ),
      );
      await asked.future;

      // A late code from a form that is long gone.
      final stale = await bench.service.verify(
        const LibreChatVerify(flowId: 'flow-from-before', code: '135790'),
      );
      expect(stale.outcome, LibreChatSignInOutcome.expired);

      release.complete();
      final done = await signingIn;
      expect(done.outcome, LibreChatSignInOutcome.signedIn);
      expect(bench.preferred(), PreferredBackend.libreChat);
    },
  );

  test('an account that cannot be read is listed by its host, and removed by '
      'its id', () async {
    final avery = await bench.saveLibreChatAccount();
    await bench.container.read(libreChatRegistryStoreProvider).update(
      (current) => LibreChatRegistry(
        accounts: current.accounts,
        unread: [
          LibreChatUnreadAccount(const {
            'server': {'baseUrl': 'https://tide.example.com'},
          }),
        ],
      ),
    );
    bench.container.invalidate(libreChatRegistryProvider);
    final unread = (await bench.accounts.list()).unreadLibreChatAccounts.single;
    expect(unread.host, 'tide.example.com');

    final done = await bench.accounts.remove(AccountRef(accountId: unread.id));

    expect(done.outcome, AccountChangeOutcome.done);
    expect(done.accounts.unreadLibreChatAccounts, isEmpty);
    expect(done.accounts.libreChatAccounts.single.id, avery);
    expect(done.accounts.libreChatAccounts.single.user?.greetingName, isNotEmpty);
  });

  test('a password held back from an http address says where it can be used, '
      'in the language of the app', () async {
    bench.fake.on(
      'GET',
      '/api/auth/login',
      (request, match) => FakeLibreChatResponse(
        301,
        headers: const {
          'location': 'https://chat.example.com:3443/api/auth/login',
        },
      ),
    );
    bench.fake.requests.clear();
    final refused = await bench.service.signIn(
      const LibreChatSignIn(
        url: 'http://chat.example.com:3080',
        email: _avery,
        password: 'pw-avery',
      ),
    );
    expect(refused.outcome, LibreChatSignInOutcome.needsHttps);
    expect(refused.httpsAddress, 'https://chat.example.com:3443');
    expect(
      refused.serverMessage,
      bench.container
          .read(coreStringsProvider)
          .signInHttpsNeeded('https://chat.example.com:3443'),
    );
    expect(bench.fake.requests.map((request) => request.method).toSet(), {
      'GET',
    });
  });

  _httpsAddressTests(() => bench);

  test('signing in again keeps how the saved server is reached', () async {
    final avery = await bench.saveLibreChatAccount(
      routing: ServerTailscaleRouting.always,
    );

    final again = await bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _avery,
        password: 'pw-avery',
      ),
    );

    expect(again.outcome, LibreChatSignInOutcome.signedIn);
    expect(again.accountId, avery);
    expect(
      (await bench.registry()).byId(avery)!.server.tailscaleRouting,
      ServerTailscaleRouting.always,
    );
  });

  Future<Map<String, String>> saved() async => {
    for (final account in (await bench.registry()).accounts)
      account.id: account.server.tailscaleRouting.name,
  };

  test('a sign-in that picked a Tailscale routing leaves that of a saved '
      'server, and its accounts, alone', () async {
    final avery = await bench.saveLibreChatAccount(
      routing: ServerTailscaleRouting.always,
    );
    await bench.service.probe(
      LibreChatProbe(url: bench.fake.baseUrl, tailscaleRouting: 'never'),
    );

    final blake = await bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _blake,
        password: 'pw-blake',
        tailscaleRouting: 'never',
      ),
    );

    expect(blake.outcome, LibreChatSignInOutcome.signedIn);
    expect(await saved(), {avery: 'always', blake.accountId: 'always'});
  });

  test('a code goes to the server as it is saved then, not as it was at the '
      'password', () async {
    final avery = await bench.saveLibreChatAccount();
    bench.fake.addUser(email: _casey, password: 'pw-casey', totpCode: '246810');
    final flow = await bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _casey,
        password: 'pw-casey',
      ),
    );
    final account = (await bench.registry()).byId(avery)!;
    await bench.container
        .read(libreChatRegistryProvider.notifier)
        .save(
          account.copyWith(
            server: LibreChatServer(
              baseUrl: account.server.baseUrl,
              customHeaders: const {'X-Gate': 'open'},
            ),
          ),
        );

    final done = await bench.service.verify(
      LibreChatVerify(flowId: flow.flowId!, code: '246810'),
    );

    expect(done.outcome, LibreChatSignInOutcome.signedIn);
    final sent = bench.fake.requests.lastWhere(
      (request) => request.path.endsWith('/2fa/verify-temp'),
    );
    expect(
      sent.headers.map((name, value) => MapEntry(name.toLowerCase(), value)),
      containsPair('x-gate', 'open'),
    );
  });

  for (final way in ['password', 'code', 'single sign-on']) {
    test('a new server signed in to by $way is saved with the routing that '
        'sign-in picked, not another window\'s', () async {
      final casey = bench.fake.addUser(
        email: _casey,
        password: 'pw-casey',
        totpCode: '246810',
      );
      bench.fake
        ..refreshTokens['refresh-from-the-browser'] = casey.id
        ..startupConfig['socialLoginEnabled'] = true
        ..startupConfig['openidLoginEnabled'] = true;
      final url = bench.fake.baseUrl;
      Future<void> probe(String routing) =>
          bench.service.probe(LibreChatProbe(url: url, tailscaleRouting: routing));

      await probe('never');
      await probe('auto');
      final LibreChatSignInResult done;
      switch (way) {
        case 'single sign-on':
          final plan = await bench.service.ssoStart(
            LibreChatSsoStart(
              url: url,
              provider: 'openid',
              tailscaleRouting: 'never',
            ),
          );
          await probe('auto');
          done = await bench.service.completeSso(
            LibreChatSsoCompletion(
              url: url,
              cookies: const {'refreshToken': 'refresh-from-the-browser'},
              startId: plan.startId,
            ),
          );
        default:
          final code = way == 'code';
          final first = await bench.service.signIn(
            LibreChatSignIn(
              url: url,
              email: code ? _casey : _avery,
              password: code ? 'pw-casey' : 'pw-avery',
              tailscaleRouting: 'never',
            ),
          );
          await probe('auto');
          done = code
              ? await bench.service.verify(
                  LibreChatVerify(flowId: first.flowId!, code: '246810'),
                )
              : first;
      }

      expect(done.outcome, LibreChatSignInOutcome.signedIn);
      expect(await saved(), {done.accountId: 'never'});
    });
  }

  group('a server saved at http that sends on to https now', () {
    late String http;

    setUp(() async {
      http = bench.fake.baseUrl.replaceFirst('https:', 'http:');
      await bench.container
          .read(libreChatRegistryProvider.notifier)
          .save(
            LibreChatAccount(
              id: 'librechat:from-before',
              server: LibreChatServer(
                baseUrl: http,
                customHeaders: const {'X-Gate': 'open'},
                tailscaleRouting: ServerTailscaleRouting.always,
              ),
              userId: 'from-before',
            ),
          );
    });

    // By the address its probe gave, or by the one typed.
    for (final typed in [false, true]) {
      final by = typed ? 'http' : 'https';
      for (final twoStep in [false, true]) {
        test('is signed in to at $by${twoStep ? ' with a code' : ''} and saved '
            'as it was reached before', () async {
          bench.fake.addUser(
            email: _casey,
            password: 'pw-casey',
            totpCode: twoStep ? '246810' : null,
          );
          if (!typed) {
            final found = await bench.service.probe(LibreChatProbe(url: http));
            expect(found.server?.baseUrl, bench.fake.baseUrl);
          }
          var done = await bench.service.signIn(
            LibreChatSignIn(
              url: typed ? http : bench.fake.baseUrl,
              email: _casey,
              password: 'pw-casey',
            ),
          );
          if (twoStep) {
            done = await bench.service.verify(
              LibreChatVerify(flowId: done.flowId!, code: '246810'),
            );
          }

          expect(done.outcome, LibreChatSignInOutcome.signedIn);
          final server = (await bench.registry()).byId(done.accountId!)!.server;
          expect(server.baseUrl, bench.fake.baseUrl);
          expect(server.tailscaleRouting, ServerTailscaleRouting.always);
          expect(server.customHeaders, const {'X-Gate': 'open'});
          for (final request in bench.fake.requests) {
            expect(request.header('X-Gate'), 'open', reason: request.path);
          }
        });
      }

      test('keeps its sign-in page shut at $by while Tailscale is not '
          'connected', () async {
        bench.fake.startupConfig
          ..['socialLoginEnabled'] = true
          ..['openidLoginEnabled'] = true;
        final router = bench.container.read(tailscaleRouterProvider);
        addTearDown(router.reset);
        if (!typed) await bench.service.probe(LibreChatProbe(url: http));
        router.updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
        await expectLater(
          withTailscaleRefusals(
            () => bench.service.ssoStart(
              LibreChatSsoStart(
                url: typed ? http : bench.fake.baseUrl,
                provider: 'openid',
              ),
            ),
          ),
          throwsA(
            isA<RpcError>().having((e) => e.args['routing'], 'routing', 'always'),
          ),
        );
      });
    }

    test('is signed in to with a code by the setting it has by then', () async {
      bench.fake.addUser(
        email: _casey,
        password: 'pw-casey',
        totpCode: '246810',
      );
      final flow = await bench.service.signIn(
        LibreChatSignIn(url: http, email: _casey, password: 'pw-casey'),
      );
      await bench.container
          .read(libreChatRegistryProvider.notifier)
          .setRouting(http, ServerTailscaleRouting.never);
      final done = await bench.service.verify(
        LibreChatVerify(flowId: flow.flowId!, code: '246810'),
      );

      final server = (await bench.registry()).byId(done.accountId!)!.server;
      expect(server.tailscaleRouting, ServerTailscaleRouting.never);
      expect(server.customHeaders, const {'X-Gate': 'open'});
    });

    test('goes by what is saved at https once it is saved there', () async {
      await bench.saveLibreChatAccount(routing: ServerTailscaleRouting.never);
      await bench.service.probe(LibreChatProbe(url: http));
      final blake = await bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _blake,
          password: 'pw-blake',
        ),
      );
      final server = (await bench.registry()).byId(blake.accountId!)!.server;
      expect(server.tailscaleRouting, ServerTailscaleRouting.never);
      expect(server.customHeaders, isEmpty);
    });
  });

  test('a server saved only at https is checked there as it is saved, when '
      'typed with http', () async {
    final fake = bench.fake;
    fake.on(
      'GET',
      '/api/config',
      (request, _) => request.header('X-Gate') == 'open'
          ? FakeLibreChatResponse.json(fake.startupConfig)
          : FakeLibreChatResponse.text('', statusCode: 403),
    );
    await bench.container
        .read(libreChatRegistryProvider.notifier)
        .save(
          LibreChatAccount(
            id: 'librechat:at-https',
            server: LibreChatServer(
              baseUrl: fake.baseUrl,
              customHeaders: const {'X-Gate': 'open'},
              tailscaleRouting: ServerTailscaleRouting.always,
            ),
            userId: 'at-https',
          ),
        );
    final http = fake.baseUrl.replaceFirst('https:', 'http:');

    final found = await bench.service.probe(LibreChatProbe(url: http));
    expect(found.server?.baseUrl, fake.baseUrl);
    final blake = await bench.service.signIn(
      LibreChatSignIn(url: http, email: _blake, password: 'pw-blake'),
    );

    final server = (await bench.registry()).byId(blake.accountId!)!.server;
    expect(server.tailscaleRouting, ServerTailscaleRouting.always);
    expect(server.customHeaders, const {'X-Gate': 'open'});
  });

  for (final twoStep in [false, true]) {
    test('Always saved by another window during a sign-in'
        '${twoStep ? ' waiting for its code' : ''} that picked nothing '
        'stays', () async {
      await bench.saveLibreChatAccount(routing: ServerTailscaleRouting.never);
      bench.fake.addUser(
        email: _casey,
        password: 'pw-casey',
        totpCode: twoStep ? '246810' : null,
      );
      Future<void> alwaysElsewhere() => bench.container
          .read(libreChatRegistryProvider.notifier)
          .setRouting(bench.fake.baseUrl, ServerTailscaleRouting.always);

      await bench.service.probe(LibreChatProbe(url: bench.fake.baseUrl));
      if (!twoStep) await alwaysElsewhere();
      var done = await bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _casey,
          password: 'pw-casey',
        ),
      );
      if (twoStep) {
        await alwaysElsewhere();
        done = await bench.service.verify(
          LibreChatVerify(flowId: done.flowId!, code: '246810'),
        );
      }

      expect(done.outcome, LibreChatSignInOutcome.signedIn);
      expect(
        [
          for (final account in done.accounts!.libreChatAccounts)
            account.tailscaleRouting,
        ],
        ['always', 'always'],
      );
    });
  }

  test('a routing is changed once the server answers, and asks before it '
      'stops an answer', () async {
    final avery = await bench.saveLibreChatAccount();
    Future<LibreChatSetRoutingResult> set(String to, {bool force = false}) =>
        bench.service.setRouting(
          LibreChatSetRouting(
            accountId: avery,
            tailscaleRouting: to,
            force: force,
          ),
        );
    String saved(LibreChatSetRoutingResult result) =>
        result.accounts.libreChatAccounts.single.tailscaleRouting;

    bench.replying = true;
    final asked = await set('never');
    expect(asked.outcome, LibreChatSetRoutingOutcome.blockedByActiveReply);
    expect(saved(asked), 'auto');

    final forced = await set('never', force: true);
    expect(forced.outcome, LibreChatSetRoutingOutcome.saved);
    expect(saved(forced), 'never');

    bench.replying = false;
    bench.fake.beforeAnswer = (_) async => throw const SocketException('away');
    final away = await set('auto');
    expect(away.outcome, LibreChatSetRoutingOutcome.unreachable);
    expect(saved(away), 'never');
    await expectLater(
      bench.service.setRouting(
        const LibreChatSetRouting(
          accountId: 'librechat:gone',
          tailscaleRouting: 'auto',
        ),
      ),
      throwsA(
        isA<RpcError>().having((e) => e.code, 'code', ConduitErrorCodes.notFound),
      ),
    );
  });

  test(
    'blank and refused codes keep a flow until a backup code consumes it',
    () async {
      bench.fake.addUser(
        email: _casey,
        password: 'pw-casey',
        totpCode: '246810',
        backupCodes: ['sample-spare'],
      );
      final flow = await bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _casey,
          password: 'pw-casey',
        ),
      );
      final id = flow.flowId!;
      for (final code in ['  ', '000000']) {
        final refused = await bench.service.verify(
          LibreChatVerify(flowId: id, code: code),
        );
        expect(refused.outcome, LibreChatSignInOutcome.invalidCode);
        expect(refused.flowId, id);
      }
      final backup = LibreChatVerify(
        flowId: id,
        code: ' sample-spare ',
        backupCode: true,
      );
      expect(
        (await bench.service.verify(backup)).outcome,
        LibreChatSignInOutcome.signedIn,
      );
      expect(
        (await bench.service.verify(backup)).outcome,
        LibreChatSignInOutcome.expired,
      );
    },
  );

  group('a server set to Always, while Tailscale is not connected', () {
    const always = TailscaleRouteRefused(
      TailscaleRefusalReason.off,
      always: true,
    );
    // A tailnet address set to Automatic keeps today's answers.
    const automatic = TailscaleRouteRefused(TailscaleRefusalReason.off);

    // dart:io refuses before it connects; Dio wraps what it threw.
    void refuse(String path, TailscaleRouteRefused refusal) {
      bench.fake.beforeAnswer = (request) async {
        if (request.path.endsWith(path)) throw refusal;
      };
    }

    Matcher saysWhy() => throwsA(
      isA<RpcError>()
          .having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.tailscaleNotConnected,
          )
          .having((e) => e.args['routing'], 'routing', 'always'),
    );

    test('librechat.probe says why', () async {
      final probe = LibreChatProbe(url: bench.fake.baseUrl);
      refuse('/api/config', always);
      await expectLater(
        withTailscaleRefusals(() => bench.service.probe(probe)),
        saysWhy(),
      );
      refuse('/api/config', automatic);
      expect(
        (await withTailscaleRefusals(() => bench.service.probe(probe))).outcome,
        LibreChatProbeOutcome.unreachable,
      );
    });

    test('librechat.probe goes by the routing picked for a new server',
        () async {
      // No fake in between: the real client asks the router.
      final real = ProviderContainer(
        parent: bench.container,
        overrides: [libreChatHttpAdapterProvider.overrideWithValue(null)],
      );
      addTearDown(real.dispose);
      final service = LibreChatService(
        real,
        events: EventBus(),
        accounts: bench.accounts,
      );
      addTearDown(real.read(tailscaleRouterProvider).reset);
      real.read(tailscaleRouterProvider).updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      );
      // Nothing listens there, should it be asked.
      const url = 'http://127.0.0.1:1';
      Future<LibreChatProbeResult> probe(String routing) =>
          withTailscaleRefusals(
            () => service.probe(
              LibreChatProbe(url: url, tailscaleRouting: routing),
            ),
          );

      await expectLater(probe('always'), saysWhy());
      expect((await probe('auto')).outcome, LibreChatProbeOutcome.unreachable);
    });

    test('nothing is asked of it, not even to check a new setting', () async {
      var asked = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        asked++;
        request.response
          ..statusCode = HttpStatus.notFound
          ..close();
      });
      final url = 'http://127.0.0.1:${server.port}';
      final real = ProviderContainer(
        parent: bench.container,
        overrides: [libreChatHttpAdapterProvider.overrideWithValue(null)],
      );
      addTearDown(real.dispose);
      final service = LibreChatService(
        real,
        events: EventBus(),
        accounts: bench.accounts,
      );
      addTearDown(real.read(tailscaleRouterProvider).reset);
      real.read(tailscaleRouterProvider).updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      );
      final account = LibreChatAccount(
        id: '${LibreChatAccount.idPrefix}wren',
        userId: 'wren',
        server: LibreChatServer(baseUrl: url),
      );
      await real.read(libreChatRegistryProvider.notifier).save(account);
      Future<LibreChatSetRoutingResult> set(String routing) =>
          withTailscaleRefusals(
            () => service.setRouting(
              LibreChatSetRouting(
                accountId: account.id,
                tailscaleRouting: routing,
              ),
            ),
          );

      await expectLater(set('always'), saysWhy());
      await expectLater(
        withTailscaleRefusals(
          () => service.probe(
            LibreChatProbe(url: '$url/new', tailscaleRouting: 'always'),
          ),
        ),
        saysWhy(),
      );
      expect(asked, 0);
      // Direct only is asked: the server above would have heard.
      expect(
        (await set('never')).outcome,
        LibreChatSetRoutingOutcome.notLibreChat,
      );
      expect(asked, greaterThan(0));
    });

    test('librechat.signIn says why', () async {
      final signIn = LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _avery,
        password: 'pw-avery',
      );
      refuse('/api/auth/login', always);
      await expectLater(
        withTailscaleRefusals(() => bench.service.signIn(signIn)),
        saysWhy(),
      );
      refuse('/api/auth/login', automatic);
      expect(
        (await withTailscaleRefusals(() => bench.service.signIn(signIn)))
            .outcome,
        LibreChatSignInOutcome.rejected,
      );
    });

    test('librechat.verify says why', () async {
      bench.fake.addUser(
        email: _casey,
        password: 'pw-casey',
        totpCode: '246810',
      );
      final flow = await bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _casey,
          password: 'pw-casey',
        ),
      );
      final verify = LibreChatVerify(flowId: flow.flowId!, code: '246810');
      refuse('/2fa/verify-temp', always);
      await expectLater(
        withTailscaleRefusals(() => bench.service.verify(verify)),
        saysWhy(),
      );
      refuse('/2fa/verify-temp', automatic);
      expect(
        (await withTailscaleRefusals(() => bench.service.verify(verify)))
            .outcome,
        LibreChatSignInOutcome.rejected,
      );
    });

    for (final saved in [true, false]) {
      test('librechat.ssoStart says why its window stays shut for a server '
          '${saved ? 'saved as' : 'not saved yet, picked to be'} '
          'Always', () async {
        bench.fake.startupConfig
          ..['socialLoginEnabled'] = true
          ..['openidLoginEnabled'] = true;
        final router = bench.container.read(tailscaleRouterProvider);
        addTearDown(router.reset);
        router
          ..updateState(
            config: const TailscaleConfig(),
            status: const TailscaleStatus(),
          )
          ..setServerOverrides([
            if (saved)
              (
                url: bench.fake.baseUrl,
                routing: ServerTailscaleRouting.always,
              ),
          ]);

        await expectLater(
          withTailscaleRefusals(
            () => bench.service.ssoStart(
              LibreChatSsoStart(
                url: bench.fake.baseUrl,
                provider: 'openid',
                tailscaleRouting: saved ? null : 'always',
              ),
            ),
          ),
          saysWhy(),
        );
      });
    }

    test('librechat.completeSso says why', () async {
      bench.fake.startupConfig
        ..['socialLoginEnabled'] = true
        ..['openidLoginEnabled'] = true;
      Future<LibreChatSignInResult> complete() async {
        final plan = await bench.service.ssoStart(
          LibreChatSsoStart(url: bench.fake.baseUrl, provider: 'openid'),
        );
        return bench.service.completeSso(
          LibreChatSsoCompletion(
            url: bench.fake.baseUrl,
            cookies: const {'refreshToken': 'refresh-from-the-browser'},
            startId: plan.startId,
          ),
        );
      }

      refuse('/api/auth/refresh', always);
      await expectLater(withTailscaleRefusals(complete), saysWhy());
      refuse('/api/auth/refresh', automatic);
      expect(
        (await withTailscaleRefusals(complete)).outcome,
        LibreChatSignInOutcome.rejected,
      );
    });
  });

  test('a code the server takes signs in although a wrong one was tried '
      'meanwhile', () async {
    bench.fake.addUser(email: _casey, password: 'pw-casey', totpCode: '246810');
    final flow = await bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _casey,
        password: 'pw-casey',
      ),
    );
    expect(flow.outcome, LibreChatSignInOutcome.twoFactorRequired);

    final asked = Completer<void>();
    final release = Completer<void>();
    var verifies = 0;
    bench.fake.beforeAnswer = (request) async {
      if (request.path.endsWith('/api/auth/2fa/verify-temp') &&
          ++verifies == 1) {
        asked.complete();
        await release.future;
      }
    };
    final right = bench.service.verify(
      LibreChatVerify(flowId: flow.flowId!, code: '246810'),
    );
    await asked.future;
    final wrong = await bench.service.verify(
      LibreChatVerify(flowId: flow.flowId!, code: '111111'),
    );
    expect(wrong.outcome, LibreChatSignInOutcome.invalidCode);

    release.complete();
    expect((await right).outcome, LibreChatSignInOutcome.signedIn);
  });

  test(
    'a two-step flow begun under one account takes no code under another',
    () async {
      bench.fake.addUser(
        email: _casey,
        password: 'pw-casey',
        totpCode: '246810',
      );
      final flow = await bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _casey,
          password: 'pw-casey',
        ),
      );
      expect(flow.outcome, LibreChatSignInOutcome.twoFactorRequired);

      // Another account is put in charge before the code is sent.
      await bench.useOtherOpenWebUi();

      final late = await bench.service.verify(
        LibreChatVerify(flowId: flow.flowId!, code: '246810'),
      );
      expect(late.outcome, LibreChatSignInOutcome.expired);
      expect(bench.preferred(), PreferredBackend.owui);
      expect((await bench.registry()).accounts, isEmpty);
    },
  );

  test('a single sign-on started under one account completes under no '
      'other', () async {
    bench.fake.startupConfig
      ..['socialLoginEnabled'] = true
      ..['openidLoginEnabled'] = true;
    final user = bench.fake.addUser(email: _casey, password: 'pw-casey');
    bench.fake.refreshTokens['refresh-from-the-browser'] = user.id;
    final plan = await bench.service.ssoStart(
      LibreChatSsoStart(url: bench.fake.baseUrl, provider: 'openid'),
    );

    await bench.useOtherOpenWebUi();

    final done = await bench.service.completeSso(
      LibreChatSsoCompletion(
        url: bench.fake.baseUrl,
        cookies: const {'refreshToken': 'refresh-from-the-browser'},
        startId: plan.startId,
      ),
    );
    expect(done.outcome, LibreChatSignInOutcome.expired);
    expect(bench.preferred(), PreferredBackend.owui);
    expect((await bench.registry()).accounts, isEmpty);
  });

  test('a Switch Anyway asked over one account switches nothing once '
      'another is in charge', () async {
    final avery = await bench.saveLibreChatAccount();
    // Asked over owui; owui-2 takes charge before the answer arrives.
    await bench.useOtherOpenWebUi();
    bench.owuiSwitches.clear();

    for (final target in <String>['owui-3', avery]) {
      await expectLater(
        bench.accounts.switchTo(
          AccountRef(accountId: target, force: true, askedOver: 'owui'),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    }
    expect(bench.owuiSwitches, isEmpty);
    expect(bench.preferred(), PreferredBackend.owui);
    expect(await bench.activeLibreChat(), isNull);
    expect(
      bench.container.read(primaryAccountProvider),
      const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui-2'),
    );

    // Asked over the account in charge, it goes ahead.
    await bench.accounts.switchTo(
      const AccountRef(accountId: 'owui-3', force: true, askedOver: 'owui-2'),
    );
    expect(bench.owuiSwitches, <String>['owui-3']);
  });

  test('cookies from an older single sign-on window put no account in '
      'charge', () async {
    bench.fake.startupConfig
      ..['socialLoginEnabled'] = true
      ..['openidLoginEnabled'] = true;
    final user = bench.fake.addUser(email: _casey, password: 'pw-casey');
    bench.fake.refreshTokens['refresh-from-the-first-window'] = user.id;
    bench.fake.refreshTokens['refresh-from-the-second-window'] = user.id;
    const start = LibreChatSsoStart(
      url: 'https://chat.example.com',
      provider: 'openid',
    );
    final first = await bench.service.ssoStart(start);
    final second = await bench.service.ssoStart(start);
    expect(first.startId, isNotNull);
    expect(second.startId, isNot(first.startId));

    // The first window finishes last: its cookies are not the newer start's.
    final stale = await bench.service.completeSso(
      LibreChatSsoCompletion(
        url: bench.fake.baseUrl,
        cookies: const {'refreshToken': 'refresh-from-the-first-window'},
        startId: first.startId,
      ),
    );
    expect(stale.outcome, LibreChatSignInOutcome.expired);
    expect((await bench.registry()).accounts, isEmpty);
    expect(bench.preferred(), PreferredBackend.owui);

    final done = await bench.service.completeSso(
      LibreChatSsoCompletion(
        url: bench.fake.baseUrl,
        cookies: const {'refreshToken': 'refresh-from-the-second-window'},
        startId: second.startId,
      ),
    );
    expect(done.outcome, LibreChatSignInOutcome.signedIn);
  });

  test('a forced switch that names no account it was asked over is '
      'refused', () async {
    await expectLater(
      bench.accounts.switchTo(
        const AccountRef(accountId: 'owui-3', force: true),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    expect(bench.owuiSwitches, isEmpty);
    expect(bench.stops, 0);
  });

  test('a forced switch whose account left charge while it waited its turn '
      'is refused at its turn, and stops nothing', () async {
    final signedIn = await bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _avery,
        password: 'pw-avery',
      ),
    );
    expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
    final avery = signedIn.accountId!;
    bench.owuiSwitches.clear();
    final stopsBefore = bench.stops;

    // Another switch holds the queue while both are asked for, over avery.
    final release = Completer<void>();
    final queued = bench.container
        .read(primaryAccountSwitcherProvider)
        .useOpenWebUi(
          'owui-2',
          mayLeave: () async {
            await release.future;
            return false;
          },
        );
    final first = bench.accounts.switchTo(
      AccountRef(accountId: 'owui-2', force: true, askedOver: avery),
    );
    final second = bench.accounts.switchTo(
      AccountRef(accountId: 'owui-3', force: true, askedOver: avery),
    );
    final refusedLater = expectLater(
      second,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    await pumpEventQueue();
    expect(bench.owuiSwitches, isEmpty, reason: 'both wait their turn');
    release.complete();
    expect(await queued, PrimarySwitchResult.blockedByActiveReply);

    await first;
    await refusedLater;
    expect(bench.owuiSwitches, <String>['owui-2']);
    expect(bench.stops - stopsBefore, 1, reason: 'the second stopped answers');
  });

  test('a sign-in overtaken while its backend choice is written leaves '
      'neither the choice nor its account in charge', () async {
    final release = bench.preferences.hold('libreChat');
    final first = bench.service.signIn(
      LibreChatSignIn(
        url: bench.fake.baseUrl,
        email: _avery,
        password: 'pw-avery',
      ),
    );
    await bench.preferences.asked;
    // A newer sign-in begins (and is refused) while the choice is written.
    final newer = await bench.service.signIn(
      LibreChatSignIn(url: bench.fake.baseUrl, email: _blake, password: 'x'),
    );
    expect(newer.outcome, LibreChatSignInOutcome.rejected);
    release.complete();

    expect((await first).outcome, LibreChatSignInOutcome.expired);
    expect(bench.preferred(), PreferredBackend.owui);
    expect(
      PreferencesStore.getString('preferred_backend_v1'),
      PreferredBackend.owui.name,
    );
    expect(await bench.activeLibreChat(), isNull);
    expect(bench.owuiSwitches, contains('owui'), reason: 'Open WebUI back');
  });

  // The saved backend choice is put back exactly as it was stored: Open
  // WebUI, Direct, Hermes or none at all.
  for (final prior in <String?>['owui', 'direct', 'hermes', null]) {
    test('a superseded sign-in leaves the saved backend choice '
        '${prior ?? 'unset'} as it was', () async {
      await PreferencesStore.put('preferred_backend_v1', prior);
      bench.container.invalidate(preferredBackendProvider);
      final before = bench.preferred();
      final release = bench.preferences.hold('libreChat');
      final first = bench.service.signIn(
        LibreChatSignIn(
          url: bench.fake.baseUrl,
          email: _avery,
          password: 'pw-avery',
        ),
      );
      await bench.preferences.asked;
      // A newer sign-in begins (and is refused) while the choice is written.
      await bench.service.signIn(
        LibreChatSignIn(url: bench.fake.baseUrl, email: _blake, password: 'x'),
      );
      release.complete();

      expect((await first).outcome, LibreChatSignInOutcome.expired);
      expect(PreferencesStore.getString('preferred_backend_v1'), prior);
      expect(bench.preferred(), before);
      expect(await bench.activeLibreChat(), isNull);
    });
  }
}

const _avery = 'avery@example.com';
const _blake = 'blake@example.com';
const _casey = 'casey@example.com';

/// Parks through storage alone, as the core's switch tests do.
final class _Auth extends AuthStateManager {
  _Auth(this.storage);

  final OptimizedStorageService storage;

  /// Runs while Open WebUI parks, as another step of the user's may.
  Future<void> Function()? duringPark;

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'owui');

  @override
  Future<bool> parkActiveAccount({String? only}) async {
    await duringPark?.call();
    final active = await storage.getEffectiveActiveServerId();
    if (only != null && active != only) return false;
    await storage.parkActiveServer(fromServerId: active);
    return true;
  }
}

final class _OpenWebUiAccounts extends OpenWebUiAccountsController {
  _OpenWebUiAccounts(super.ref, this.storage, this.switches);

  final OptimizedStorageService storage;
  final List<String> switches;

  @override
  Future<OpenWebUiAccountChangeResult> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) async {
    switches.add(accountId);
    await storage.switchActiveServer(
      fromServerId: await storage.getEffectiveActiveServerId(),
      toServerId: accountId,
    );
    return OpenWebUiAccountChangeResult.done;
  }
}

/// Two saved Open WebUI accounts, the first in charge; avery and blake on a
/// fake LibreChat server; the daemon's LibreChat service over the core's
/// real account storage.
final class _Bench {
  _Bench._(
    this._tempDir,
    this._workers,
    this.fake,
    this.container,
    this.auth,
    this.accounts,
    this.service,
    this.owuiSwitches,
    this._stops,
    this.preferences,
  );

  final Directory _tempDir;
  final WorkerManager _workers;
  final FakeLibreChatServer fake;
  final ProviderContainer container;
  final _Auth auth;
  final AccountsService accounts;
  final LibreChatService service;
  final List<String> owuiSwitches;

  /// Times a switch stopped the answers being written.
  int get stops => _stops.value;
  final _Count _stops;

  /// Whether an answer is being written on a LibreChat account.
  bool replying = false;

  /// The preferences store, whose next backend choice can be held.
  final _HeldPreferences preferences;

  PreferredBackend preferred() => container.read(preferredBackendProvider);

  Future<LibreChatRegistry> registry() =>
      container.read(libreChatRegistryProvider.future);

  Future<String?> activeLibreChat() async => (await registry()).activeId;

  /// Saves avery's LibreChat account (signed in, not in charge); its id.
  Future<String> saveLibreChatAccount({
    ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
  }) async {
    final server = LibreChatServer(
      baseUrl: 'https://chat.example.com',
      tailscaleRouting: routing,
    );
    final auth = LibreChatAuthService(server, adapter: fake);
    addTearDown(auth.close);
    final signedIn = await auth.signIn(
      email: _avery,
      password: 'pw-avery',
    ) as LibreChatSignedIn;
    final account = await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: server,
          session: signedIn.session,
          activate: false,
        );
    return account.id;
  }

  /// The user puts the other Open WebUI account in charge.
  Future<void> useOtherOpenWebUi() async {
    await container
        .read(primaryAccountSwitcherProvider)
        .useOpenWebUi('owui-2', force: true);
    container
      ..read(settledActiveAccountIdProvider)
      ..invalidate(activeServerProvider);
    await container.read(activeServerProvider.future);
    expect(
      container.read(primaryAccountProvider),
      const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui-2'),
    );
  }

  static Future<_Bench> start() async {
    final tempDir = await Directory.systemTemp.createTemp('lc-sign-in-test');
    Hive.init(tempDir.path);
    final boxes = HiveBoxes(
      preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
      caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
      attachmentQueue: await Hive.openBox<dynamic>(
        HiveBoxNames.attachmentQueue,
      ),
      metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
    );
    final preferences = _HeldPreferences();
    PreferencesStore.installLoader(() async => preferences);
    await PreferencesStore.ensureInitialized();
    final workers = WorkerManager(maxConcurrentTasks: 1);
    final storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: boxes,
      workerManager: workers,
    );
    await storage.saveServerConfigs(const [
      ServerConfig(id: 'owui', name: 'owui', url: 'https://owui.example.com'),
      ServerConfig(
        id: 'owui-2',
        name: 'owui-2',
        url: 'https://owui-2.example.com',
      ),
      ServerConfig(
        id: 'owui-3',
        name: 'owui-3',
        url: 'https://owui-3.example.com',
      ),
    ]);
    await storage.setActiveServerId('owui');
    await storage.saveAuthToken('owui-token');
    await PreferencesStore.put(
      'preferred_backend_v1',
      PreferredBackend.owui.name,
    );
    final fake = FakeLibreChatServer()
      ..addUser(email: _avery, password: 'pw-avery')
      ..addUser(email: _blake, password: 'pw-blake');
    final switches = <String>[];
    final stops = _Count();
    late _Auth auth;
    late final _Bench bench;
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        workerManagerProvider.overrideWithValue(workers),
        authStateManagerProvider.overrideWith(() => auth = _Auth(storage)),
        openWebUiAccountsControllerProvider.overrideWith(
          (ref) => _OpenWebUiAccounts(ref, storage, switches),
        ),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
        accountChangeStopRepliesProvider.overrideWithValue(() => stops.value++),
        libreChatHttpAdapterProvider.overrideWithValue(_SendsOnToHttps(fake)),
        libreChatRepliesRunProvider.overrideWithValue((_) => bench.replying),
      ],
      retry: (_, _) => null,
    );
    await container.read(authStateManagerProvider.future);
    container.read(openWebUiAccountsControllerProvider);
    final accounts = AccountsService(container, events: EventBus());
    final service = LibreChatService(
      container,
      events: EventBus(),
      accounts: accounts,
    );
    return bench = _Bench._(
      tempDir,
      workers,
      fake,
      container,
      auth,
      accounts,
      service,
      switches,
      stops,
      preferences,
    );
  }

  Future<void> close() async {
    container.dispose();
    _workers.dispose();
    dropTestPreferences();
    await Hive.close();
    if (_tempDir.existsSync()) _tempDir.deleteSync(recursive: true);
  }
}

/// Sends each http request on to https, where [_server] is, but for port 3080,
/// where it is, too.
final class _SendsOnToHttps implements HttpClientAdapter {
  _SendsOnToHttps(this._server);

  final HttpClientAdapter _server;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => options.uri.isScheme('https') || options.uri.port == 3080
      ? _server.fetch(options, requestStream, cancelFuture)
      : ResponseBody.fromString(
          '',
          301,
          headers: {
            'location': ['${options.uri.replace(scheme: 'https')}'],
          },
        );

  @override
  void close({bool force = false}) {}
}

final class _Count {
  int value = 0;
}

/// Preferences whose next write of the chosen backend waits once [hold] is
/// called: [asked] completes as it arrives.
final class _HeldPreferences extends InMemoryKeyValueStore {
  Completer<void>? _release;
  Completer<void> _asked = Completer<void>();
  String? _value;

  Future<void> get asked => _asked.future;

  /// Holds the next write of [value] as the chosen backend.
  Completer<void> hold(String value) {
    _value = value;
    _asked = Completer<void>();
    return _release = Completer<void>();
  }

  @override
  Future<bool> setString(String key, String value) async {
    final release = _release;
    if (release != null && key == 'preferred_backend_v1' && value == _value) {
      _release = null;
      _asked.complete();
      await release.future;
    }
    return super.setString(key, value);
  }
}
