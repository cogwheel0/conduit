import 'package:checks/checks.dart';
import 'package:conduit/core/utils/account_display.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';

/// What an account and its server are called wherever they are listed.
void main() {
  OpenWebUiServer server(String name, List<String> urls) => OpenWebUiServer(
    id: 'server',
    name: name,
    endpoints: [
      for (final (index, url) in urls.indexed)
        OpenWebUiEndpoint(id: 'route-$index', url: url),
    ],
  );

  group('the server an account config reaches', () {
    ServerConfig config(String name, String url) =>
        ServerConfig(id: 'account', name: name, url: url);
    List<OpenWebUiAccountEntry> listing(OpenWebUiServer saved) => [
      OpenWebUiAccountEntry(
        account: OpenWebUiAccount(id: 'account', serverId: saved.id),
        server: saved,
        summary: const OpenWebUiAccountSummary(),
        isActive: true,
        hasSession: true,
      ),
    ];

    // A config carries only the route in use. Whether the name connecting
    // gave the server is still the host of one of its routes takes the rest.
    test('is called what the account list calls its server', () {
      final saved = server('lan.example', [
        'http://lan.example',
        'http://100.64.0.7:8080',
      ]);
      check(
        configServerDisplayName(
          config('lan.example', 'http://100.64.0.7:8080'),
          listing(saved),
        ),
      ).equals('lan.example');
    });

    test('goes by the address it reaches until the account is listed', () {
      final edited = config('100.64.0.3', 'http://100.64.0.7:8080');
      check(configServerDisplayName(edited, null)).equals('100.64.0.7');
      check(configServerDisplayName(edited, const [])).equals('100.64.0.7');
      check(
        configServerDisplayName(config('Home Lab', 'http://10.0.0.2'), null),
      ).equals('Home Lab');
    });
  });

  group('the Settings account card', () {
    final l10n = lookupAppLocalizations(const Locale('en'));
    final local = server('127.0.0.1', ['http://127.0.0.1:8091']);
    OpenWebUiAccountEntry entry(String id, {bool isActive = false}) =>
        OpenWebUiAccountEntry(
          account: OpenWebUiAccount(id: id, serverId: local.id),
          server: local,
          summary: OpenWebUiAccountSummary(email: '$id@example.com'),
          isActive: isActive,
          hasSession: true,
        );

    // The card used to read "127.0.0.1": an address says nothing about whom
    // Settings is for.
    test('names the account by its email, then how many others there are', () {
      final card = accountCardSummary(
        l10n,
        signedInName: 'Robin Vale',
        signedInEmail: 'robin@example.com',
        accounts: [entry('robin', isActive: true), entry('sam')],
        hermesConnections: const [],
        hermesInUseId: null,
      );
      check(card.kind).equals(AccountCardKind.openWebUi);
      check(card.title).equals('Robin Vale');
      check(card.subtitle).equals('robin@example.com +1');
    });

    test('falls back to the saved email, then the server', () {
      final saved = accountCardSummary(
        l10n,
        signedInName: 'Robin Vale',
        accounts: [entry('robin', isActive: true)],
        hermesConnections: const [],
        hermesInUseId: null,
      );
      check(saved.subtitle).equals('robin@example.com');
      final named = accountCardSummary(
        l10n,
        signedInName: 'robin@example.com',
        signedInEmail: 'robin@example.com',
        accounts: [entry('robin', isActive: true)],
        hermesConnections: const [],
        hermesInUseId: null,
      );
      // The title already is the email, so the server says where.
      check(named.subtitle).equals('127.0.0.1');
    });
  });
}
