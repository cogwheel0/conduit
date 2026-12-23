import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:test/test.dart';

void main() {
  const typed = 'http://b\u00fccher.example:8080/base';
  const network = 'http://xn--bcher-kva.example:8080/base';

  test('an international name is written in its network form, and nothing '
      'else changes', () {
    for (final (address, expected) in [
      (typed, network),
      ('http://B\u00dcCHER.example:8080/base', network),
      ('http://b%C3%BCcher.example:8080/base', network),
      ('https://stra\u00dfe.example', 'https://xn--strae-oqa.example'),
      ('https://b\u00fccher.example.', 'https://xn--bcher-kva.example.'),
      // Names of their own, never the plain one a browser reads: full-width
      // letters, an ideographic full stop, a decomposed \u00fc.
      (
        'https://\uff46\uff49\uff4c\uff45\uff53.example',
        'https://xn--qi7cbjm0b.example',
      ),
      ('https://nas\u3002example', 'https://xn--nasexample-ph3i'),
      ('https://bu\u0308cher.example', 'https://xn--bucher-xyd.example'),
    ]) {
      check(because: address, networkAddress(address)).equals(expected);
      check(because: address, networkAddress(expected)).equals(expected);
    }
    for (final address in [
      'HTTPS://NAS.Example:443/',
      'http://nas.example./a%20b?q=\u00fc',
      'http://10.77.5',
      'http://[FD7A:115C:A1E0::1]:9119',
      'http://[fe80::1%25en0]:9119',
      'http://x%40evil.example',
      'http://a%2541.example',
      'http://b\u00fc%2Fevil.example',
      'not an address',
      '',
    ]) {
      check(because: address, networkAddress(address)).equals(address);
    }
  });

  test('every backend\'s address, typed or saved, comes out in that form', () {
    DirectConnectionProfile direct(String url) => DirectConnectionProfile(
      id: 'direct',
      name: 'Demo',
      adapterKey: 'openai',
      baseUrl: url,
    );
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({PreferenceKeys.hermesBaseUrl: typed}),
    );
    addTearDown(PreferencesStore.debugReset);
    check({
      'Open WebUI, typed': formatServerAddressInput(typed),
      'Open WebUI, saved': OpenWebUiEndpoint.fromJson({
        'id': 'home',
        'url': typed,
      }).url,
      'LibreChat, typed': LibreChatServer.normalizeBaseUrl(typed),
      'LibreChat, saved': LibreChatServer.fromJson({
        // As its normaliser wrote it before.
        'baseUrl': 'http://b%C3%BCcher.example:8080/base',
      })?.baseUrl,
      'Direct': direct(typed).baseUrl,
      'Hermes, typed': buildHermesConnectionDraft(
        const HermesConfig(),
        const HermesConnectionForm(url: ' $typed '),
      ).config.baseUrl,
      'Hermes, saved': HermesConnectionProfile.fromJson({
        'id': HermesConnectionProfile.newId(),
        'base_url': typed,
      })?.baseUrl,
      'Hermes, saved as the older single connection':
          HermesConnectionStore.legacyProfile(now: DateTime(2026)).baseUrl,
      'a shared chat link': parseSharedChatLink('$typed/s/abc')?.server
          .toString(),
    }.entries.where((entry) => entry.value != network)).isEmpty();
    // What a form compares its typed text with the saved address by.
    check(DirectConnectionProfile.originOf(typed)).equals(direct(typed).origin);
    check(HermesConfig.connectionOrigin(typed))
        .equals('http://xn--bcher-kva.example:8080');
  });

  test('a connection saved under the typed name keeps its consent to plain '
      'http', () {
    final saved = HermesConnectionProfile.fromJson({
      'id': HermesConnectionProfile.newId(),
      'base_url': 'http://b\u00fccher.example',
      'plain_http_consent_origin': 'http://b%C3%BCcher.example:80',
    })!;
    check(
      HermesConfig(
        baseUrl: saved.baseUrl,
        plainHttpConsentOrigin: saved.plainHttpConsentOrigin,
      ).mayUsePlainHttp,
    ).isTrue();
  });

  test('a LibreChat account saved under the typed name is the one a new '
      'sign-in finds, under the id it has', () {
    const before = 'http://b%C3%BCcher.example';
    final id = LibreChatAccount.idFor(before, 'user-1');
    final saved = LibreChatAccount.fromJson({
      'id': id,
      'userId': 'user-1',
      'server': {'baseUrl': before},
    })!;
    final server = LibreChatServer(
      baseUrl: LibreChatServer.normalizeBaseUrl('http://b\u00fccher.example')!,
    );
    final registry = LibreChatRegistry(accounts: [saved]);
    check(registry.accountOn(server.baseUrl, 'user-1')?.id).equals(id);
    check(registry.accountOn(server.baseUrl, 'user-2')).isNull();
    // An ordinary address: found by the id a sign-in makes, as ever.
    final plain = LibreChatAccount.forUser(
      const LibreChatServer(baseUrl: 'https://chat.example'),
      const LibreChatUser(id: 'user-1'),
    );
    check(
      LibreChatRegistry(
        accounts: [plain],
      ).accountOn('https://chat.example', 'user-1')?.id,
    ).equals(LibreChatAccount.idFor('https://chat.example', 'user-1'));
  });
}
