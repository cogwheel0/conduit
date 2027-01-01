import 'dart:async';
import 'dart:io' show SocketException;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/widgets/auth_grouped_form.dart';
import 'package:conduit/features/librechat/controllers/librechat_sign_in_controller.dart';
import 'package:conduit/features/librechat/views/librechat_account_form.dart';
import 'package:conduit/features/librechat/views/librechat_sso_page.dart';
import 'package:conduit/features/tailscale/widgets/tailscale_peer_picker.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart'
    show LibreChatUser;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart' hide ProgressCallback;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late FakeLibreChatServer fake;
  late List<LibreChatAccount> signedIn;

  setUp(() {
    addTearDown(PreferencesStore.debugReset);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    fake = FakeLibreChatServer();
    signedIn = <LibreChatAccount>[];
  });

  Future<ProviderContainer> pumpForm(
    WidgetTester tester, {
    SecureKeyValueStore? storage,
    Future<void> Function(LibreChatAccount account)? onSignedIn,
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (platform == TargetPlatform.iOS) {
      // The Flutter fallbacks of the native iOS 26 controls render in tests.
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    }
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          secureStorageProvider.overrideWithValue(
            storage ?? InMemorySecureKeyValueStore(),
          ),
          libreChatHttpAdapterProvider.overrideWithValue(fake),
        ],
        child: MaterialApp(
          theme: ThemeData(platform: platform),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: LibreChatAccountForm(
                onSignedIn:
                    onSignedIn ?? (account) async => signedIn.add(account),
              ),
            ),
          ),
        ),
      ),
    );
    return ProviderScope.containerOf(
      tester.element(find.byType(LibreChatAccountForm)),
    );
  }

  /// Types into a field and lets the step's action follow: it waits for
  /// what it needs to be typed.
  Future<void> type(WidgetTester tester, String key, String text) async {
    await tester.enterText(
      find.descendant(
        of: find.byKey(Key(key)),
        matching: find.byType(EditableText),
      ),
      text,
    );
    await tester.pump();
  }

  Future<void> tapKey(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
  }

  Future<void> probe(WidgetTester tester) async {
    await type(tester, 'librechat-server-field', 'chat.example.com');
    await tapKey(tester, 'librechat-continue');
  }

  String? issue(WidgetTester tester) {
    final finder = find.byKey(const Key('librechat-form-issue'));
    return finder.evaluate().isEmpty
        ? null
        : tester.widget<Text>(finder).data;
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('a password held back goes on at the https address with what '
        'was typed, on ${platform.name}', (tester) async {
      fake.addUser();
      fake.on(
        'GET',
        '/api/auth/login',
        (request, match) => request.uri.isScheme('https')
            ? FakeLibreChatResponse(404)
            : FakeLibreChatResponse(
                301,
                headers: const {
                  'location': 'https://chat.example.com:3443/api/auth/login',
                },
              ),
      );
      await pumpForm(tester, platform: platform);
      await type(
        tester,
        'librechat-server-field',
        'http://chat.example.com:3080',
      );
      await tapKey(tester, 'librechat-continue');
      await type(tester, 'librechat-email-field', 'dev@example.com');
      await type(tester, 'librechat-password-field', 'devpassword');
      await tapKey(tester, 'librechat-sign-in');

      final needed = lookupAppLocalizations(
        const Locale('en'),
      ).signInHttpsNeeded('https://chat.example.com:3443');
      check(find.text(needed).evaluate()).length.equals(1);
      check(
        find.byKey(const Key('librechat-password-field')).evaluate(),
      ).isEmpty();
      Iterable<Uri> posts() => fake.requests
          .where((request) => request.method == 'POST')
          .map((request) => request.uri);
      check(posts()).isEmpty();

      await tapKey(tester, 'librechat-use-https');
      check(find.text(needed).evaluate()).isEmpty();
      await tapKey(tester, 'librechat-sign-in');

      check(signedIn.single.server.baseUrl)
          .equals('https://chat.example.com:3443');
      check(posts().every((uri) => uri.isScheme('https'))).isTrue();
    });
  }

  for (final yes in [true, false]) {
    testWidgets('an address that leads to https is offered there: '
        '${yes ? 'Use https' : 'Keep http'}', (tester) async {
      fake.on(
        'GET',
        '/api/config',
        (request, match) => request.uri.isScheme('https')
            ? FakeLibreChatResponse.json(fake.startupConfig)
            : FakeLibreChatResponse(
                301,
                headers: const {
                  'location': 'https://chat.example.com:3443/api/config',
                },
              ),
      );
      await pumpForm(tester);
      await type(
        tester,
        'librechat-server-field',
        'http://chat.example.com:3080',
      );
      await tapKey(tester, 'librechat-continue');
      final l10n = lookupAppLocalizations(const Locale('en'));
      check(find.text(l10n.serverHttpsOfferTitle).evaluate()).isNotEmpty();
      // Asked once, for whether a server answers there.
      int atHttps() => fake.requests
          .where((request) => request.uri.isScheme('https'))
          .length;
      check(atHttps()).equals(1);

      await tester.tap(
        find.text(
          yes ? l10n.serverHttpsOfferAccept : l10n.serverHttpsOfferDecline,
        ),
      );
      await tester.pumpAndSettle();
      check(
        find.byKey(const Key('librechat-email-field')).evaluate(),
      ).length.equals(yes ? 1 : 0);
      check(issue(tester)).equals(
        yes ? null : l10n.signInHttpsNeeded('https://chat.example.com:3443'),
      );
      check(atHttps()).equals(yes ? 2 : 1);
    });
  }

  testWidgets('signs in with a password and saves the account', (
    tester,
  ) async {
    fake.addUser();
    final container = await pumpForm(tester);
    await probe(tester);
    check(
      find.byKey(const Key('librechat-email-field')).evaluate(),
    ).isNotEmpty();

    await type(tester, 'librechat-email-field', 'dev@example.com');
    await type(tester, 'librechat-password-field', 'devpassword');
    await tapKey(tester, 'librechat-sign-in');

    check(signedIn).length.equals(1);
    check(signedIn.single.email).equals('dev@example.com');
    final registry = await container.read(libreChatRegistryProvider.future);
    check(registry.byId(signedIn.single.id)).isNotNull();
    // Saved, not yet in use: the switch the form hands it to puts it in
    // use, asking first when that would stop a reply.
    check(registry.activeId).isNull();
  });

  testWidgets('a routing chosen is saved with a new server; a saved one shows '
      'its own, not to be changed', (tester) async {
    fake
      ..addUser()
      ..addUser(email: 'ops@example.com', password: 'opspassword');
    Future<void> signIn(String email, String password) async {
      await tapKey(tester, 'librechat-continue');
      await type(tester, 'librechat-email-field', email);
      await type(tester, 'librechat-password-field', password);
      await tapKey(tester, 'librechat-sign-in');
    }

    TailscaleServerRoutingSelector selector() => tester.widget(
      find.byKey(const Key('librechat-tailscale-routing')),
    );
    final container = await pumpForm(tester);
    Future<List<ServerTailscaleRouting>> saved() async => [
      for (final account
          in (await container.read(libreChatRegistryProvider.future)).accounts)
        account.server.tailscaleRouting,
    ];
    // Behind Advanced Settings, as for Open WebUI.
    check(find.byType(TailscaleServerRoutingSelector).evaluate()).isEmpty();
    final l10n = lookupAppLocalizations(const Locale('en'));
    await tester.tap(find.text(l10n.advancedSettings));
    await tester.pumpAndSettle();
    check(selector().value).equals(ServerTailscaleRouting.auto);
    selector().onChanged!(ServerTailscaleRouting.never);
    await type(tester, 'librechat-server-field', 'chat.example.com');
    check(selector().value).equals(ServerTailscaleRouting.never);
    await signIn('dev@example.com', 'devpassword');
    check(await saved()).deepEquals([ServerTailscaleRouting.never]);

    // Another address, another choice: then the saved server again, pasted
    // as a link to one of its pages.
    await tapKey(tester, 'librechat-change-server');
    await type(tester, 'librechat-server-field', 'other.example.com');
    selector().onChanged!(ServerTailscaleRouting.always);
    await tester.pump();
    check(selector().value).equals(ServerTailscaleRouting.always);
    // With http it is sent on to that server, too.
    for (final typed in ['http://chat.example.com', 'chat.example.com/c/1']) {
      await type(tester, 'librechat-server-field', typed);
      check(because: typed, selector().value)
          .equals(ServerTailscaleRouting.never);
      check(because: typed, selector().onChanged).isNull();
    }
    await signIn('ops@example.com', 'opspassword');
    check(await saved()).deepEquals([
      ServerTailscaleRouting.never,
      ServerTailscaleRouting.never,
    ]);

    // With its last account gone it is a new server again.
    await tapKey(tester, 'librechat-change-server');
    for (final account in signedIn) {
      await container
          .read(libreChatRegistryProvider.notifier)
          .remove(account.id);
    }
    await tester.pumpAndSettle();
    check(selector().value).equals(ServerTailscaleRouting.always);
    check(selector().onChanged).isNotNull();
  });

  for (final (picked, expected) in [
    (null, ServerTailscaleRouting.never),
    (ServerTailscaleRouting.auto, ServerTailscaleRouting.auto),
  ]) {
    testWidgets('the https address offered shows the routing it is asked and '
        'saved by, ${picked == null ? 'that of the server that led '
              'there' : 'Automatic once that is picked'}', (tester) async {
      const http = 'http://chat.example.com:3080';
      const https = 'https://chat.example.com:3443';
      fake.addUser();
      final container = await pumpForm(tester);
      Future<void> signIn() async {
        await tapKey(tester, 'librechat-continue');
        await type(tester, 'librechat-email-field', 'dev@example.com');
        await type(tester, 'librechat-password-field', 'devpassword');
        await tapKey(tester, 'librechat-sign-in');
      }

      await type(tester, 'librechat-server-field', http);
      await signIn();
      await container
          .read(libreChatRegistryProvider.notifier)
          .setRouting(http, ServerTailscaleRouting.never);
      for (final path in ['/api/config', '/api/auth/login']) {
        fake.on(
          'GET',
          path,
          (request, _) => request.uri.isScheme('http')
              ? FakeLibreChatResponse(301, headers: {'location': '$https$path'})
              : FakeLibreChatResponse.json(fake.startupConfig),
        );
      }
      await tapKey(tester, 'librechat-change-server');
      await tapKey(tester, 'librechat-continue');
      // Declined, and typed by hand after all.
      await tester.tap(
        find.text(
          lookupAppLocalizations(const Locale('en')).serverHttpsOfferDecline,
        ),
      );
      await tester.pumpAndSettle();
      await type(tester, 'librechat-server-field', https);

      TailscaleServerRoutingSelector selector() => tester.widget(
        find.byKey(const Key('librechat-tailscale-routing')),
      );
      check(selector().value).equals(ServerTailscaleRouting.never);
      if (picked != null) {
        selector().onChanged!(picked);
        await tester.pump();
      }
      check(selector().value).equals(expected);
      await signIn();

      final registry = container.read(libreChatRegistryProvider).requireValue;
      check(registry.accounts.single.server).equals(
        LibreChatServer(baseUrl: https, tailscaleRouting: expected),
      );
      check(signedIn.last.id).equals(signedIn.first.id);
    });
  }

  testWidgets('Always saved elsewhere during a sign-in that picked nothing '
      'stays', (tester) async {
    fake
      ..addUser()
      ..addUser(email: 'ops@example.com', password: 'opspassword');
    final container = await pumpForm(tester);
    Future<void> signIn(String email, String password) async {
      await type(tester, 'librechat-email-field', email);
      await type(tester, 'librechat-password-field', password);
      await tapKey(tester, 'librechat-sign-in');
    }

    await probe(tester);
    await signIn('dev@example.com', 'devpassword');
    await tapKey(tester, 'librechat-change-server');
    await probe(tester);
    await container
        .read(libreChatRegistryProvider.notifier)
        .setRouting(fake.baseUrl, ServerTailscaleRouting.always);
    await signIn('ops@example.com', 'opspassword');

    check(signedIn).length.equals(2);
    final registry = container.read(libreChatRegistryProvider).requireValue;
    check([
      for (final account in registry.accounts) account.server.tailscaleRouting,
    ]).deepEquals([
      ServerTailscaleRouting.always,
      ServerTailscaleRouting.always,
    ]);
  });

  for (final saved in [true, false]) {
    testWidgets('single sign-on at a server ${saved ? 'saved as' : 'picked to '
        'be'} Always says why its page stays shut while Tailscale is '
        'off', (tester) async {
      fake.startupConfig
        ..['socialLoginEnabled'] = true
        ..['openidLoginEnabled'] = true
        ..['openidLabel'] = 'Reef ID';
      final container = await pumpForm(tester);
      addTearDown(TailscaleRouter.instance.reset);
      container.read(tailscaleRouterProvider)
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        )
        ..setServerOverrides([
          if (saved)
            (url: fake.baseUrl, routing: ServerTailscaleRouting.always),
        ]);
      final l10n = lookupAppLocalizations(const Locale('en'));
      if (!saved) {
        await tester.tap(find.text(l10n.advancedSettings));
        await tester.pumpAndSettle();
        tester
            .widget<TailscaleServerRoutingSelector>(
              find.byKey(const Key('librechat-tailscale-routing')),
            )
            .onChanged!(ServerTailscaleRouting.always);
      }
      await probe(tester);

      await tester.tap(find.textContaining('Reef ID'));
      await tester.pumpAndSettle();

      check(find.byType(LibreChatSsoPage).evaluate()).isEmpty();
      check(issue(tester)).equals(l10n.tailscaleAlwaysNotConnected);
    });
  }

  testWidgets('single sign-on goes by the setting saved as its page '
      'opens', (tester) async {
    fake.startupConfig
      ..['socialLoginEnabled'] = true
      ..['openidLoginEnabled'] = true
      ..['openidLabel'] = 'Reef ID';
    final container = await pumpForm(tester);
    addTearDown(TailscaleRouter.instance.reset);
    container.read(tailscaleRouterProvider).updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
    );
    final accounts = container.read(libreChatRegistryProvider.notifier);
    await accounts.save(
      LibreChatAccount(
        id: 'librechat:wren',
        userId: 'wren',
        server: LibreChatServer(
          baseUrl: fake.baseUrl,
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ),
    );
    await probe(tester);
    await accounts.setRouting(fake.baseUrl, ServerTailscaleRouting.never);

    await tester.tap(find.textContaining('Reef ID'));
    await tester.pump();
    await tester.pump();

    final page = tester.widget<LibreChatSsoPage>(
      find.byType(LibreChatSsoPage, skipOffstage: false),
    );
    check(page.server.tailscaleRouting).equals(ServerTailscaleRouting.never);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a sign-in that cannot be saved says so', (tester) async {
    fake.addUser();
    await pumpForm(tester, storage: _FailingWrites());
    await probe(tester);
    await type(tester, 'librechat-email-field', 'dev@example.com');
    await type(tester, 'librechat-password-field', 'devpassword');
    await tapKey(tester, 'librechat-sign-in');
    check(signedIn).isEmpty();
    final l10n = lookupAppLocalizations(const Locale('en'));
    check(issue(tester)).equals(l10n.errorMessage);
  });

  testWidgets('an account that cannot be put in use says so', (
    tester,
  ) async {
    fake.addUser();
    await pumpForm(
      tester,
      onSignedIn: (_) async => throw StateError('switch failed'),
    );
    await probe(tester);
    await type(tester, 'librechat-email-field', 'dev@example.com');
    await type(tester, 'librechat-password-field', 'devpassword');
    await tapKey(tester, 'librechat-sign-in');
    final l10n = lookupAppLocalizations(const Locale('en'));
    check(issue(tester)).equals(l10n.errorMessage);
  });

  testWidgets('an address and code are sent without spaces around them', (
    tester,
  ) async {
    fake.addUser(totpCode: '123456');
    await pumpForm(tester);
    await probe(tester);
    // As autofill and paste can leave them; the sign-in service trims both.
    await type(tester, 'librechat-email-field', ' dev@example.com ');
    await type(tester, 'librechat-password-field', 'devpassword');
    await tapKey(tester, 'librechat-sign-in');
    await type(tester, 'librechat-code-field', '123456 ');
    await tapKey(tester, 'librechat-verify');
    check(signedIn).length.equals(1);
  });

  testWidgets('another server starts with nothing typed for the last one', (
    tester,
  ) async {
    fake.addUser();
    await pumpForm(tester);
    await probe(tester);
    await type(tester, 'librechat-email-field', 'dev@example.com');
    await type(tester, 'librechat-password-field', 'devpassword');
    await tapKey(tester, 'librechat-change-server');
    await probe(tester);

    String typed(String key) => tester
        .widget<EditableText>(
          find.descendant(
            of: find.byKey(Key(key)),
            matching: find.byType(EditableText),
          ),
        )
        .controller
        .text;
    check(typed('librechat-email-field')).isEmpty();
    check(typed('librechat-password-field')).isEmpty();
  });

  test('each step goes to the server as it is saved then', () async {
    fake.addUser();
    var gate = 'one';
    final controller = LibreChatSignInController(
      saveSignedIn: ({required server, required session, routing, info}) async =>
          LibreChatAccount.forUser(server, session.user),
      asSaved: (asked) async => LibreChatServer(
        baseUrl: asked.baseUrl,
        customHeaders: {'x-gate': gate},
      ),
      adapter: fake,
    );
    addTearDown(controller.dispose);

    await controller.startAt(fake.baseUrl);
    gate = 'two';
    controller.email.text = 'dev@example.com';
    controller.password.text = 'devpassword';
    await controller.signIn();

    check([
      for (final request in fake.requests) request.headers['x-gate'],
    ]).deepEquals(['one', 'two']);
  });

  test('a server typed with http that sends on to https is signed in to and '
      'saved there, as it is saved already', () async {
    fake.addUser();
    final http = fake.baseUrl.replaceFirst('https:', 'http:');
    final network = _SendsOnToHttps(fake);
    LibreChatServer? saved;
    final controller = LibreChatSignInController(
      saveSignedIn: ({required server, required session, routing, info}) async {
        saved = server;
        return LibreChatAccount.forUser(server, session.user);
      },
      asSaved: (asked) async => LibreChatServer(
        baseUrl: asked.baseUrl,
        tailscaleRouting: asked.baseUrl == fake.baseUrl
            ? ServerTailscaleRouting.always
            : ServerTailscaleRouting.auto,
      ),
      adapter: network,
    );
    addTearDown(controller.dispose);

    await controller.startAt(http);
    expect(controller.step, LibreChatSignInStep.methods);
    controller.email.text = 'dev@example.com';
    controller.password.text = 'devpassword';
    await controller.signIn();

    check(saved?.baseUrl).equals(fake.baseUrl);
    check(saved?.tailscaleRouting).equals(ServerTailscaleRouting.always);
    // The password's request among those at https.
    check(network.inTheClear).deepEquals(['GET $http/api/config']);
  });

  test('a server saved at http that sends on to https now is reached there as '
      'it was before', () async {
    fake.addUser();
    final registry = LibreChatRegistry(
      accounts: [
        LibreChatAccount(
          id: 'librechat:from-before',
          server: LibreChatServer(
            baseUrl: fake.baseUrl.replaceFirst('https:', 'http:'),
            customHeaders: const {'X-Gate': 'open'},
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
          userId: 'from-before',
        ),
      ],
    );
    LibreChatServer? saved;
    final controller = LibreChatSignInController(
      saveSignedIn: ({required server, required session, routing, info}) async {
        saved = server;
        return LibreChatAccount.forUser(server, session.user);
      },
      asSaved: (asked) async => registry.asSaved(asked),
      adapter: _SendsOnToHttps(fake),
    );
    addTearDown(controller.dispose);

    await controller.startAt(registry.accounts.single.server.baseUrl);
    controller.email.text = 'dev@example.com';
    controller.password.text = 'devpassword';
    await controller.signIn();

    check(saved?.baseUrl).equals(fake.baseUrl);
    check(saved?.tailscaleRouting).equals(ServerTailscaleRouting.always);
    check(saved?.customHeaders).isNotNull().deepEquals({'X-Gate': 'open'});
    for (final request in fake.requests) {
      check(because: request.path, request.header('X-Gate')).equals('open');
    }
  });

  test('the https address a server saved at http leads to is asked as that '
      'server is, once it is typed', () async {
    fake
      ..addUser()
      ..on(
        'GET',
        '/api/config',
        (request, _) => request.uri.isScheme('http')
            ? FakeLibreChatResponse(
                301,
                headers: const {
                  'location': 'https://chat.example.com:3443/api/config',
                },
              )
            : FakeLibreChatResponse.json(fake.startupConfig),
      );
    const before = LibreChatServer(
      baseUrl: 'http://chat.example.com:3080',
      customHeaders: {'X-Gate': 'open'},
      allowSelfSignedCertificates: true,
      tailscaleRouting: ServerTailscaleRouting.never,
    );
    const user = LibreChatUser(id: 'from-before');
    const https = LibreChatServer(baseUrl: 'https://chat.example.com:3443');
    final changed = LibreChatServer(
      baseUrl: before.baseUrl,
      tailscaleRouting: ServerTailscaleRouting.always,
    );
    for (final (at, later, picked, expected) in [
      ([before], [before], null, before.at(https.baseUrl)),
      // Saved there, too: as it is there.
      ([before, https], [before, https], null, https),
      // As it is by the time it is asked, not as it was when it led there.
      ([before], [changed], null, changed.at(https.baseUrl)),
      ([before], <LibreChatServer>[], null, https),
      (
        [before],
        [before],
        ServerTailscaleRouting.auto,
        before.at(https.baseUrl).withRouting(ServerTailscaleRouting.auto),
      ),
    ]) {
      LibreChatRegistry of(List<LibreChatServer> servers) => LibreChatRegistry(
        accounts: [
          for (final server in servers) LibreChatAccount.forUser(server, user),
        ],
      );
      var registry = of(at);
      LibreChatServer? saved;
      ServerTailscaleRouting? named;
      final controller = LibreChatSignInController(
        saveSignedIn: ({required server, required session, routing, info}) async {
          saved = server;
          named = routing;
          return LibreChatAccount.forUser(server, session.user);
        },
        asSaved: (asked) async => registry.asSaved(asked),
        adapter: fake,
      );
      addTearDown(controller.dispose);

      await controller.startAt(before.baseUrl);
      check(controller.issue).equals(LibreChatSignInIssue.needsHttps);
      registry = of(later);
      if (picked != null) controller.chooseRouting(picked);
      await controller.startAt(controller.httpsAddress!);
      controller.email.text = 'dev@example.com';
      controller.password.text = 'devpassword';
      await controller.signIn();

      check(saved?.toJson()).isNotNull().deepEquals(expected.toJson());
      check(named).equals(picked);
    }
  });

  for (final (what, now) in [
    ('answers by itself', 200),
    ('leads elsewhere', 301),
    ('is no LibreChat', 404),
    ('can\'t be reached', null),
  ]) {
    test('the https address a server saved at http led to is '
        '${now == null ? 'still' : 'no longer'} asked as that server is once '
        'its http one $what', () async {
      const http = 'http://chat.example.com:3080';
      const https = 'https://chat.example.com:3443';
      int? status = 301;
      var leadsTo = https;
      fake.on('GET', '/api/config', (request, _) {
        if (request.uri.isScheme('https') || status == 200) {
          return FakeLibreChatResponse.json(fake.startupConfig);
        }
        return status == 301
            ? FakeLibreChatResponse(
                301,
                headers: {'location': '$leadsTo/api/config'},
              )
            : FakeLibreChatResponse.text('Not Found', statusCode: status!);
      });
      fake.onRequest = (request) {
        if (status == null && request.uri.isScheme('http')) {
          throw const SocketException('synthetic');
        }
      };
      final registry = LibreChatRegistry(
        accounts: [
          LibreChatAccount.forUser(
            const LibreChatServer(
              baseUrl: http,
              customHeaders: {'X-Gate': 'open'},
            ),
            const LibreChatUser(id: 'from-before'),
          ),
        ],
      );
      final controller = LibreChatSignInController(
        saveSignedIn: ({required server, required session, routing, info}) =>
            fail('nothing to save'),
        asSaved: (asked) async => registry.asSaved(asked),
        adapter: fake,
      );
      addTearDown(controller.dispose);

      await controller.startAt(http);
      check(controller.httpsAddress).equals(https);
      status = now;
      leadsTo = 'https://chat.example.com:4443';
      await controller.startAt(http);
      if (controller.step == LibreChatSignInStep.methods) controller.back();
      await controller.startAt(https);

      check(controller.step).equals(LibreChatSignInStep.methods);
      check(fake.requests.last.header('X-Gate'))
          .equals(now == null ? 'open' : null);
    });
  }

  test('a server saved only at https is checked there as it is saved, when '
      'typed with http', () async {
    fake.addUser();
    fake.on(
      'GET',
      '/api/config',
      (request, _) => request.header('X-Gate') == 'open'
          ? FakeLibreChatResponse.json(fake.startupConfig)
          : FakeLibreChatResponse.text('', statusCode: 403),
    );
    final registry = LibreChatRegistry(
      accounts: [
        LibreChatAccount(
          id: 'librechat:at-https',
          server: LibreChatServer(
            baseUrl: fake.baseUrl,
            customHeaders: const {'X-Gate': 'open'},
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
          userId: 'at-https',
        ),
      ],
    );
    final controller = LibreChatSignInController(
      saveSignedIn: ({required server, required session, routing, info}) async =>
          fail('nothing to save'),
      asSaved: (asked) async => registry.asSaved(asked),
      adapter: _SendsOnToHttps(fake),
    );
    addTearDown(controller.dispose);

    await controller.startAt(fake.baseUrl.replaceFirst('https:', 'http:'));

    expect(controller.step, LibreChatSignInStep.methods);
    check(controller.server).identicalTo(registry.accounts.single.server);
  });

  test('saved accounts that cannot be read are said to be why, and nothing is '
      'sent', () async {
    var readable = false;
    final controller = LibreChatSignInController(
      saveSignedIn: ({required server, required session, routing, info}) async =>
          fail('nothing to save'),
      asSaved: (asked) async =>
          readable ? asked : throw StateError('the storage is locked'),
      adapter: fake,
    );
    addTearDown(controller.dispose);

    await controller.startAt(fake.baseUrl);
    expect(controller.issue, LibreChatSignInIssue.savedServersUnread);
    expect(controller.busy, isFalse);
    expect(fake.requests, isEmpty);

    readable = true;
    await controller.probe();
    expect(controller.issue, isNull);
    expect(controller.step, LibreChatSignInStep.methods);

    // Nor is a password sent once they can't be read any more.
    readable = false;
    final asked = fake.requests.length;
    controller.email.text = 'dev@example.com';
    controller.password.text = 'devpassword';
    await controller.signIn();
    expect(controller.issue, LibreChatSignInIssue.savedServersUnread);
    expect(fake.requests, hasLength(asked));
  });

  for (final backup in ['sample-backup', 'wrong-backup']) {
    test('back discards the late answer to $backup and resets sign-in', () async {
      fake.addUser(
        email: 'sample@example.test',
        password: 'sample-password',
        totpCode: '246802',
        backupCodes: ['sample-backup'],
      );
      final controller = LibreChatSignInController(
        saveSignedIn: ({required server, required session, routing, info}) async {
          fail('A cancelled sign-in must not save an account');
        },
        adapter: fake,
      );
      addTearDown(controller.dispose);
      await controller.startAt(fake.baseUrl);
      controller.email.text = 'sample@example.test';
      controller.password.text = 'sample-password';
      await controller.signIn();
      controller.toggleBackupCode();
      controller.code.text = backup;
      final sent = Completer<void>();
      final release = Completer<void>();
      fake.beforeAnswer = (request) async {
        if (request.path.endsWith('/2fa/verify-temp')) {
          sent.complete();
          await release.future;
        }
      };
      final verifying = controller.verifyCode();
      await sent.future;
      controller.back();
      release.complete();
      expect(await verifying, isNull);
      expect(controller.step, LibreChatSignInStep.methods);
      expect(controller.issue, isNull);
      await controller.signIn();
      expect(controller.step, LibreChatSignInStep.twoFactor);
      expect(controller.useBackupCode, isFalse);
      expect(controller.code.text, isEmpty);
    });
  }

  testWidgets('passes on a wrong password in the server\'s words', (
    tester,
  ) async {
    fake.addUser();
    await pumpForm(tester);
    await probe(tester);
    await type(tester, 'librechat-email-field', 'dev@example.com');
    await type(tester, 'librechat-password-field', 'nope');
    await tapKey(tester, 'librechat-sign-in');
    check(signedIn).isEmpty();
    check(issue(tester)).equals('Incorrect password.');
  });

  testWidgets('two-step verification by code, then by backup code', (
    tester,
  ) async {
    fake.addUser(totpCode: '123456', backupCodes: ['backup-1']);
    await pumpForm(tester);
    await probe(tester);
    await type(tester, 'librechat-email-field', 'dev@example.com');
    await type(tester, 'librechat-password-field', 'devpassword');
    await tapKey(tester, 'librechat-sign-in');
    check(find.byKey(const Key('librechat-code-field')).evaluate()).isNotEmpty();

    await type(tester, 'librechat-code-field', '000000');
    await tapKey(tester, 'librechat-verify');
    check(signedIn).isEmpty();
    check(issue(tester)).equals(
      "That code didn't work. Check it and try again.",
    );

    await tapKey(tester, 'librechat-toggle-backup');
    await type(tester, 'librechat-code-field', 'backup-1');
    await tapKey(tester, 'librechat-verify');
    check(signedIn).length.equals(1);
  });

  testWidgets('Google is refused before a web view opens', (tester) async {
    fake.startupConfig = {
      ...fake.startupConfig,
      'socialLoginEnabled': true,
      'socialLogins': ['google'],
      'googleLoginEnabled': true,
    };
    await pumpForm(tester);
    await probe(tester);
    await tapKey(tester, 'librechat-sso-google');
    check(issue(tester)).equals(
      "Google doesn't allow signing in inside apps. Use another way to sign in.",
    );
  });

  testWidgets('a server that offers only single sign-on says so', (
    tester,
  ) async {
    fake.startupConfig = {
      ...fake.startupConfig,
      'emailLoginEnabled': false,
      'socialLoginEnabled': true,
      'socialLogins': ['openid'],
      'openidLoginEnabled': true,
      'openidLabel': 'Company SSO',
    };
    await pumpForm(tester);
    await probe(tester);
    check(find.byKey(const Key('librechat-email-field')).evaluate()).isEmpty();
    expect(find.text('This server only allows single sign-on.'), findsOneWidget);
    expect(find.text('Company SSO'), findsOneWidget);
  });

  testWidgets('another kind of server is named', (tester) async {
    fake.on(
      'GET',
      '/api/config',
      (request, match) => FakeLibreChatResponse.json({
        'status': true,
        'name': 'Open WebUI',
        'version': '0.12.3',
        'features': <String, Object>{},
      }),
    );
    await pumpForm(tester);
    await probe(tester);
    check(issue(tester)).equals(
      'This is an Open WebUI server. Add it on the Open WebUI tab.',
    );

    fake.on(
      'GET',
      '/api/config',
      (request, match) => FakeLibreChatResponse.json({'hello': 'world'}),
    );
    await tapKey(tester, 'librechat-continue');
    check(issue(tester)).equals(
      "This server isn't LibreChat. Check the address.",
    );
  });

  group('a server set to Always, while Tailscale is not connected', () {
    const notConnected = TailscaleRouteRefused(
      TailscaleRefusalReason.off,
      always: true,
    );

    LibreChatSignInController controllerFor() {
      final controller = LibreChatSignInController(
        saveSignedIn: ({required server, required session, routing, info}) async =>
            LibreChatAccount.forUser(server, session.user),
        adapter: fake,
      );
      addTearDown(controller.dispose);
      return controller;
    }

    // dart:io refuses before it connects; Dio wraps what it threw.
    void refuseFrom(String path, TailscaleRouteRefused refusal) {
      fake.beforeAnswer = (request) async {
        if (request.path.endsWith(path)) throw refusal;
      };
    }

    test('checking the address says why', () async {
      for (final (refusal, expected) in [
        (notConnected, LibreChatSignInIssue.tailscaleAlwaysNotConnected),
        (
          const TailscaleRouteRefused(
            TailscaleRefusalReason.notInBuild,
            always: true,
          ),
          LibreChatSignInIssue.tailscaleAlwaysNotInBuild,
        ),
        (
          const TailscaleRouteRefused(
            TailscaleRefusalReason.noRoute,
            always: true,
          ),
          LibreChatSignInIssue.tailscaleAlwaysNoRoute,
        ),
        (
          const TailscaleRouteRefused(TailscaleRefusalReason.notAllowed),
          LibreChatSignInIssue.tailscaleNotAllowed,
        ),
        // A tailnet address set to Automatic keeps the usual words.
        (
          const TailscaleRouteRefused(TailscaleRefusalReason.off),
          LibreChatSignInIssue.unreachable,
        ),
      ]) {
        refuseFrom('/api/config', refusal);
        final controller = controllerFor();
        await controller.startAt(fake.baseUrl);
        check(because: '$refusal', controller.issue).equals(expected);
      }
    });

    test('signing in and the second step say why', () async {
      fake.addUser(totpCode: '123456');
      final controller = controllerFor();
      await controller.startAt(fake.baseUrl);
      controller.email.text = 'dev@example.com';
      controller.password.text = 'devpassword';

      refuseFrom('/login', notConnected);
      await controller.signIn();
      check(controller.issue)
          .equals(LibreChatSignInIssue.tailscaleAlwaysNotConnected);

      fake.beforeAnswer = null;
      await controller.signIn();
      check(controller.step).equals(LibreChatSignInStep.twoFactor);
      controller.code.text = '123456';
      refuseFrom('/2fa/verify-temp', notConnected);
      await controller.verifyCode();
      check(controller.issue)
          .equals(LibreChatSignInIssue.tailscaleAlwaysNotConnected);
    });

    test('finishing single sign-on says why', () async {
      final controller = controllerFor();
      await controller.startAt(fake.baseUrl);
      refuseFrom('', notConnected);
      await controller.completeSingleSignOn(
        LibreChatCookies.of(const [
          LibreChatCookie(
            name: LibreChatCookies.refreshTokenName,
            value: 'sample-refresh',
          ),
        ]),
      );
      check(controller.issue)
          .equals(LibreChatSignInIssue.tailscaleAlwaysNotConnected);
    });
  });

  testWidgets('a malformed address never reaches the network', (
    tester,
  ) async {
    await pumpForm(tester);
    await type(tester, 'librechat-server-field', 'ftp://chat.example.com');
    await tapKey(tester, 'librechat-continue');
    check(issue(tester)).equals(
      'Enter a server address, like chat.example.com.',
    );
    check(fake.requests).isEmpty();
  });

  testWidgets('Continue waits for an address', (tester) async {
    await pumpForm(tester);
    ConduitButton continueButton() => tester.widget<ConduitButton>(
      find.byKey(const Key('librechat-continue')),
    );
    check(continueButton().onPressed).isNull();
    await type(tester, 'librechat-server-field', 'chat.example.com');
    check(continueButton().onPressed).isNotNull();
  });

  /// On iOS the steps are the Open WebUI server and sign-in steps' grouped
  /// form: labelled rows, footers that guide and carry errors, the server as
  /// a row with Change, and a glass action that waits for what it needs.
  group('on iOS', () {
    AuthPrimaryButton action(WidgetTester tester) =>
        tester.widget<AuthPrimaryButton>(find.byType(AuthPrimaryButton));

    AuthGroupedTextField field(WidgetTester tester, String key) =>
        tester.widget<AuthGroupedTextField>(find.byKey(Key(key)));

    Finder inSection(String section, String text) => find.descendant(
      of: find.byKey(Key(section)),
      matching: find.text(text),
    );

    Future<void> signInStep(WidgetTester tester) async {
      await pumpForm(tester, platform: TargetPlatform.iOS);
      await probe(tester);
    }

    Future<void> enterPassword(WidgetTester tester, String password) async {
      await type(tester, 'librechat-email-field', 'dev@example.com');
      await type(tester, 'librechat-password-field', password);
      await tapKey(tester, 'librechat-sign-in');
    }

    testWidgets('the address is a labelled row with a footer, and Connect '
        'waits for it', (tester) async {
      await pumpForm(tester, platform: TargetPlatform.iOS);

      // No web-form label under an intro sentence.
      expect(find.text('Server Address'), findsNothing);
      expect(
        find.text('Enter the address of your LibreChat server.'),
        findsNothing,
      );
      final server = field(tester, 'librechat-server-field');
      check(server.label).equals('Server');
      check(server.placeholder).equals('https://chat.example.com');
      check(server.keyboardType).equals(TextInputType.url);
      check(server.textInputAction).equals(TextInputAction.go);
      // Not by default: in the account sheet a hidden tab's field would
      // take the keyboard.
      check(server.autofocus).isFalse();
      expect(
        inSection(
          'librechat-server-section',
          'Use the address you open in a web browser.',
        ),
        findsOneWidget,
      );

      check(action(tester).label).equals('Connect');
      check(action(tester).onPressed).isNull();
      await type(tester, 'librechat-server-field', 'chat.example.com');
      check(action(tester).onPressed).isNotNull();

      // Go on the keyboard connects, as Connect does.
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('librechat-email-field')), findsOneWidget);
    });

    testWidgets('a server that is not LibreChat is said in the footer\'s '
        'place', (tester) async {
      fake.on(
        'GET',
        '/api/config',
        (request, match) => FakeLibreChatResponse.json({'hello': 'world'}),
      );
      await signInStep(tester);
      expect(
        inSection(
          'librechat-server-section',
          "This server isn't LibreChat. Check the address.",
        ),
        findsOneWidget,
      );
      expect(
        find.text('Use the address you open in a web browser.'),
        findsNothing,
      );
      // Not also the Material line under the form.
      expect(find.byKey(const Key('librechat-form-issue')), findsNothing);
    });

    testWidgets('sign-in shows the server as a row with Change, labelled '
        'fields and Continue', (tester) async {
      fake.addUser();
      await signInStep(tester);

      final row = find.byKey(const Key('librechat-server-row'));
      for (final text in ['chat.example.com', 'LibreChat', 'Change']) {
        expect(
          find.descendant(of: row, matching: find.text(text)),
          findsOneWidget,
        );
      }
      final email = field(tester, 'librechat-email-field');
      final password = field(tester, 'librechat-password-field');
      check(email.label).equals('Email');
      check(email.placeholder).equals('name@example.com');
      check(email.textInputAction).equals(TextInputAction.next);
      check(password.label).equals('Password');
      check(password.placeholder).equals('Required');
      check(password.textInputAction).equals(TextInputAction.go);
      check(password.obscureText).isTrue();

      // The step takes the keyboard at its first field; Next moves on.
      check(email.focusNode!.hasFocus).isTrue();
      check(action(tester).label).equals('Continue');
      check(action(tester).onPressed).isNull();
      await type(tester, 'librechat-email-field', 'dev@example.com');
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pump();
      check(password.focusNode!.hasFocus).isTrue();
      check(action(tester).onPressed).isNull();

      await tester.tap(
        find.byKey(const Key('librechat-password-visibility')),
      );
      await tester.pump();
      check(field(tester, 'librechat-password-field').obscureText).isFalse();

      await type(tester, 'librechat-password-field', 'devpassword');
      check(action(tester).onPressed).isNotNull();
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      check(signedIn).length.equals(1);
    });

    testWidgets('a wrong password is said in the fields\' footer', (
      tester,
    ) async {
      fake.addUser();
      await signInStep(tester);
      await enterPassword(tester, 'nope');
      check(signedIn).isEmpty();
      expect(
        inSection('librechat-password-section', 'Incorrect password.'),
        findsOneWidget,
      );
    });

    testWidgets('two-step verification keeps the server row and asks in a '
        'group of its own', (tester) async {
      fake.addUser(totpCode: '123456', backupCodes: ['backup-1']);
      await signInStep(tester);
      await enterPassword(tester, 'devpassword');

      expect(find.byKey(const Key('librechat-server-row')), findsOneWidget);
      expect(
        inSection('librechat-code-section', 'Verify Your Sign-In'),
        findsOneWidget,
      );
      expect(
        inSection(
          'librechat-code-section',
          'Enter the six-digit code from your authenticator app.',
        ),
        findsOneWidget,
      );
      final code = field(tester, 'librechat-code-field');
      check(code.placeholder).equals('Authenticator Code');
      check(code.keyboardType).equals(TextInputType.number);
      check(code.focusNode!.hasFocus).isTrue();
      check(action(tester).onPressed).isNull();

      await type(tester, 'librechat-code-field', '000000');
      await tapKey(tester, 'librechat-verify');
      expect(
        inSection(
          'librechat-code-section',
          "That code didn't work. Check it and try again.",
        ),
        findsOneWidget,
      );

      await tapKey(tester, 'librechat-toggle-backup');
      check(
        field(tester, 'librechat-code-field').placeholder,
      ).equals('Recovery Code');
      await type(tester, 'librechat-code-field', 'backup-1');
      await tapKey(tester, 'librechat-verify');
      check(signedIn).length.equals(1);
    });

    testWidgets('Change goes back to the address from two-step verification, '
        'keeping nothing typed for that server', (tester) async {
      fake.addUser(totpCode: '123456');
      await signInStep(tester);
      await enterPassword(tester, 'devpassword');
      expect(find.byKey(const Key('librechat-code-field')), findsOneWidget);

      await tapKey(tester, 'librechat-change-server');
      check(
        field(tester, 'librechat-server-field').focusNode!.hasFocus,
      ).isTrue();
      await probe(tester);
      check(
        tester
            .widget<EditableText>(
              find.descendant(
                of: find.byKey(const Key('librechat-email-field')),
                matching: find.byType(EditableText),
              ),
            )
            .controller
            .text,
      ).isEmpty();
    });

    testWidgets('single sign-on is a group of rows, whose footer says when '
        'it is the only way', (tester) async {
      fake.startupConfig = {
        ...fake.startupConfig,
        'emailLoginEnabled': false,
        'socialLoginEnabled': true,
        'socialLogins': ['openid', 'google'],
        'openidLoginEnabled': true,
        'openidLabel': 'Company SSO',
        'googleLoginEnabled': true,
      };
      await signInStep(tester);

      expect(find.byKey(const Key('librechat-email-field')), findsNothing);
      // No password, so no Continue: the rows are the actions.
      expect(find.byType(AuthPrimaryButton), findsNothing);
      final openid = tester.widget<AuthGroupedRow>(
        find.byKey(const Key('librechat-sso-openid')),
      );
      check(openid.title).equals('Company SSO');
      check(openid.showChevron).isTrue();
      check(
        tester
            .widget<AuthGroupedRow>(
              find.byKey(const Key('librechat-sso-google')),
            )
            .title,
      ).equals('Continue with Google');
      expect(
        inSection(
          'librechat-sso-section',
          'This server only allows single sign-on.',
        ),
        findsOneWidget,
      );

      await tapKey(tester, 'librechat-sso-google');
      expect(
        inSection(
          'librechat-sso-section',
          "Google doesn't allow signing in inside apps. Use another way to "
              'sign in.',
        ),
        findsOneWidget,
      );
    });
  });
}

/// Secure storage whose writes fail, as a locked keychain's can.
final class _FailingWrites extends InMemorySecureKeyValueStore {
  @override
  Future<void> write({required String key, required String? value}) =>
      Future.error(StateError('secure storage unavailable'));
}

/// Sends every http request on to https, where [_server] answers.
final class _SendsOnToHttps implements HttpClientAdapter {
  _SendsOnToHttps(this._server);

  final HttpClientAdapter _server;
  final inTheClear = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.isScheme('https')) {
      return _server.fetch(options, requestStream, cancelFuture);
    }
    inTheClear.add('${options.method} ${options.uri}');
    return ResponseBody.fromString(
      '',
      301,
      headers: {
        'location': ['${options.uri.replace(scheme: 'https')}'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
