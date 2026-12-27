import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_address_check.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:test/test.dart';

final _registry = OpenWebUiRegistry(
  servers: [
    OpenWebUiServer(
      id: 'home',
      name: 'Home',
      endpoints: [OpenWebUiEndpoint(id: 'lan', url: 'http://10.0.0.2:3000')],
    ),
    OpenWebUiServer(
      id: 'work',
      name: 'Work',
      endpoints: [OpenWebUiEndpoint(id: 'www', url: 'https://work.example')],
    ),
  ],
  accounts: [
    OpenWebUiAccount(id: 'ada', serverId: 'home', userId: 'user-ada'),
    OpenWebUiAccount(id: 'bob', serverId: 'home', userId: 'user-bob'),
    OpenWebUiAccount(id: 'cy', serverId: 'work', userId: 'user-cy'),
  ],
);

/// Whose account 'ada' is has not been recorded yet.
final _unrecorded = OpenWebUiRegistry(
  servers: _registry.servers,
  accounts: [OpenWebUiAccount(id: 'ada', serverId: 'home')],
);

const _from = ServerConfig(
  id: 'ada',
  name: 'Home',
  url: 'https://chat.example.com',
  customHeaders: {'X-Team': 'blue', 'cookie': 'proxy=ada'},
);

/// A JWT whose `exp` is [expiresAt], unsigned: only its claims are read.
String _jwt(DateTime expiresAt) {
  String part(Map<String, Object> claims) =>
      base64Url.encode(utf8.encode(jsonEncode(claims))).replaceAll('=', '');
  final exp = expiresAt.millisecondsSinceEpoch ~/ 1000;
  return '${part({'alg': 'HS256'})}.${part({'exp': exp})}.signature';
}

/// A new address of a saved server must reach that server before it is
/// saved: every account on it may later send its session there.
void main() {
  Future<OpenWebUiAddressCheckResult> check0({
    required String? activeAccountId,
    String address = 'https://home.example.net',
    String? liveToken,
    Map<String, String> kept = const {},
    Set<String> sessions = const {},
    Map<String, String> usersByToken = const {},
    List<String>? asked,
    List<String>? askedFor,
    bool agrees = true,
    List<Uri>? confirmations,
    String? onlyAccountId,
    OpenWebUiRegistry? registry,
    String? liveUserId,
  }) => checkOpenWebUiAddress(
    registry: registry ?? _registry,
    serverId: 'home',
    address: address,
    activeAccountId: activeAccountId,
    onlyAccountId: onlyAccountId,
    liveToken: liveToken,
    liveUserId: liveUserId,
    keptTokenFor: (id) async => kept[id],
    accountsWithSession: sessions,
    confirmSendingSession: (address) async {
      confirmations?.add(address);
      return agrees;
    },
    userAt: (accountId, token) async {
      asked?.add(token);
      askedFor?.add(accountId);
      final user = usersByToken[token];
      if (user == null) throw StateError('401');
      return user;
    },
  );

  test('the active account checks it with its own token; a sign-in named '
      "for another account, with that account's alone", () async {
    final asked = <String>[];

    final found = await check0(
      activeAccountId: 'ada',
      liveToken: 'live-ada',
      kept: {'bob': 'kept-bob'},
      usersByToken: {'live-ada': 'user-ada'},
      asked: asked,
    );

    check(found.result).equals(OpenWebUiAddressCheck.sameServer);
    check(found.provedBy).equals('ada');
    check(asked).deepEquals(['live-ada']);

    // A proxy sign-in captured for Bob is his to prove: Ada's live token is
    // not sent, though she is active and would prove the address too.
    asked.clear();
    final named = await check0(
      activeAccountId: 'ada',
      liveToken: 'live-ada',
      kept: {'bob': 'kept-bob'},
      usersByToken: {'live-ada': 'user-ada', 'kept-bob': 'user-bob'},
      asked: asked,
      onlyAccountId: 'bob',
    );
    check(named.result).equals(OpenWebUiAddressCheck.sameServer);
    check(named.provedBy).equals('bob');
    check(asked).deepEquals(['kept-bob']);

    // Bob holds no token here: he signs in first; Ada's is never sent.
    asked.clear();
    final unproved = await check0(
      activeAccountId: 'ada',
      liveToken: 'live-ada',
      sessions: {'ada', 'bob'},
      usersByToken: {'live-ada': 'user-ada'},
      asked: asked,
      onlyAccountId: 'bob',
    );
    check(unproved.result).equals(OpenWebUiAddressCheck.needsSignIn);
    check(unproved.provedBy).isNull();
    check(asked).isEmpty();
  });

  test('a server whose accounts are all inactive is checked with a token '
      'kept for one of them', () async {
    final askedFor = <String>[];

    final found = await check0(
      activeAccountId: 'cy',
      liveToken: 'live-cy',
      kept: {'bob': 'kept-bob'},
      usersByToken: {'kept-bob': 'user-bob'},
      askedFor: askedFor,
    );

    // Told whose token it sends, so it can pass that account's own cookie.
    check(askedFor).deepEquals(['bob']);
    check(found.result).equals(OpenWebUiAddressCheck.sameServer);
    // Bob's token proved it, so a proxy cookie captured on the way is his.
    check(found.provedBy).equals('bob');
  });

  test('an address that names someone else, or refuses the token, is '
      'another server', () async {
    final namesSomeoneElse = await check0(
      activeAccountId: 'cy',
      kept: {'bob': 'kept-bob'},
      usersByToken: {'kept-bob': 'user-somebody-else'},
    );
    check(namesSomeoneElse.result)
        .equals(OpenWebUiAddressCheck.differentServer);
    check(namesSomeoneElse.provedBy).isNull();
    final refuses = await check0(
      activeAccountId: 'cy',
      kept: {'bob': 'kept-bob'},
    );
    check(refuses.result).equals(OpenWebUiAddressCheck.differentServer);
  });

  test('an expired token is not sent; another account\'s proves it', () async {
    final asked = <String>[];

    final found = await check0(
      activeAccountId: 'ada',
      liveToken: _jwt(DateTime.now().subtract(const Duration(days: 1))),
      kept: {'bob': 'kept-bob'},
      usersByToken: {'kept-bob': 'user-bob'},
      asked: asked,
    );

    check(found.result).equals(OpenWebUiAddressCheck.sameServer);
    check(found.provedBy).equals('bob');
    check(asked).deepEquals(['kept-bob']);
  });

  test('a refused token gives way to the next account\'s', () async {
    final asked = <String>[];

    final found = await check0(
      activeAccountId: 'ada',
      liveToken: 'live-ada',
      kept: {'bob': 'kept-bob'},
      sessions: {'ada', 'bob'},
      usersByToken: {'kept-bob': 'user-bob'},
      asked: asked,
    );

    check(found.result).equals(OpenWebUiAddressCheck.sameServer);
    check(asked).deepEquals(['live-ada', 'kept-bob']);
  });

  test('tokens that are all stale ask to sign in, never accept', () async {
    final found = await check0(
      activeAccountId: 'ada',
      liveToken: _jwt(DateTime.now().subtract(const Duration(days: 1))),
      kept: {'bob': 'kept-bob'},
      sessions: {'ada', 'bob'},
    );

    check(found.result).equals(OpenWebUiAddressCheck.needsSignIn);
  });

  test(
    'a saved sign-in with no token to check with asks to sign in first',
    () async {
      final found = await check0(
        activeAccountId: 'cy',
        sessions: {'bob', 'cy'},
      );
      check(found.result).equals(OpenWebUiAddressCheck.needsSignIn);
    },
  );

  test('a token goes to a new host only once the user agrees', () async {
    final asked = <String>[];
    final confirmations = <Uri>[];

    final found = await check0(
      activeAccountId: 'ada',
      liveToken: 'live-ada',
      usersByToken: {'live-ada': 'user-ada'},
      asked: asked,
      agrees: false,
      confirmations: confirmations,
    );

    check(found.result).equals(OpenWebUiAddressCheck.declined);
    check(asked).isEmpty();
    check(confirmations.single.host).equals('home.example.net');
  });

  // Right after a sign-in, or where recording it failed.
  test('a session whose user is not recorded is asked about like any other, '
      'and proves the address as the user signed in', () async {
    for (final (active, live, agrees, there, result) in [
      (true, 'user-ada', true, 'user-ada', OpenWebUiAddressCheck.sameServer),
      (true, 'user-ada', true, 'user-eve', OpenWebUiAddressCheck.differentServer),
      (true, 'user-ada', false, null, OpenWebUiAddressCheck.declined),
      // Nobody knows whose it is: it proves nothing, so it is not sent.
      (true, null, true, null, OpenWebUiAddressCheck.needsSignIn),
      (true, null, false, null, OpenWebUiAddressCheck.declined),
      (false, 'user-bob', true, null, OpenWebUiAddressCheck.needsSignIn),
      (false, 'user-bob', false, null, OpenWebUiAddressCheck.declined),
    ]) {
      final asked = <String>[];
      final confirmations = <Uri>[];
      final found = await check0(
        registry: _unrecorded,
        activeAccountId: active ? 'ada' : 'cy',
        liveToken: 'live',
        liveUserId: live,
        kept: {'ada': 'kept'},
        sessions: {'ada'},
        usersByToken: {'live': ?there},
        asked: asked,
        confirmations: confirmations,
        agrees: agrees,
      );
      final because = '$active $live $agrees $there';
      check(because: because, found.result).equals(result);
      check(because: because, confirmations).length.equals(1);
      check(because: because, asked)
          .deepEquals([if (there != null) 'live']);
    }
  });

  test('a host one of the routes already uses is not asked about', () async {
    final confirmations = <Uri>[];

    final found = await check0(
      activeAccountId: 'ada',
      address: 'http://10.0.0.2:3000/owui',
      liveToken: 'live-ada',
      usersByToken: {'live-ada': 'user-ada'},
      agrees: false,
      confirmations: confirmations,
    );

    check(found.result).equals(OpenWebUiAddressCheck.sameServer);
    check(confirmations).isEmpty();
  });

  test(
    'a server with nothing kept for its accounts has nothing to protect',
    () async {
      final found = await check0(activeAccountId: 'cy', sessions: {'cy'});
      check(found.result).equals(OpenWebUiAddressCheck.nothingToProtect);
    },
  );

  group('editing an address that sits behind a proxy', () {
    const proxyUrl = 'https://chat.example.com';
    final registry = OpenWebUiRegistry(
      servers: [
        OpenWebUiServer(
          id: 'home',
          name: 'Home',
          endpoints: [
            OpenWebUiEndpoint(id: 'lan', url: 'http://10.0.0.2:3000'),
            OpenWebUiEndpoint(id: 'proxy', url: proxyUrl),
          ],
        ),
        OpenWebUiServer(
          id: 'work',
          name: 'Work',
          endpoints: [
            OpenWebUiEndpoint(id: 'www', url: 'https://work.example'),
          ],
        ),
      ],
      accounts: [
        OpenWebUiAccount(id: 'ada', serverId: 'home'),
        OpenWebUiAccount(
          id: 'bob',
          serverId: 'home',
          capturedHeaders: const {
            'proxy': {'Cookie': 'session=bob'},
          },
        ),
        OpenWebUiAccount(
          id: 'cy',
          serverId: 'work',
          capturedHeaders: const {
            'proxy': {'Cookie': 'session=cy'},
          },
        ),
      ],
    );
    ServerConfig draft(String url) =>
        ServerConfig(id: 'draft', name: 'Home', url: url);
    Map<String, String> kept(
      ServerConfig draft, {
      String? endpointId = 'proxy',
      List<String> accountIds = const ['ada', 'bob'],
    }) => keptAddressSessionHeaders(
      registry: registry,
      serverId: 'home',
      endpointId: endpointId,
      draft: draft,
      accountIds: accountIds,
    );

    test('passes it with the first kept cookie while the address stays', () {
      check(kept(draft(proxyUrl))).deepEquals({'Cookie': 'session=bob'});
      check(kept(draft('$proxyUrl/'))).deepEquals({'Cookie': 'session=bob'});
      check(kept(draft(proxyUrl), accountIds: ['ada'])).isEmpty();
    });

    test('keeps the cookie off once the address reaches somewhere else', () {
      check(kept(draft('https://elsewhere.example.com'))).isEmpty();
      check(kept(draft('$proxyUrl/other'))).isEmpty();
      check(
        kept(
          draft(proxyUrl).copyWith(
            mtlsCertificateChainPem: 'chain',
            mtlsPrivateKeyPem: 'key',
          ),
        ),
      ).isEmpty();
    });

    test('never lends a cookie to a new address, over a fresh one, or from '
        'another server\'s account', () {
      check(kept(draft(proxyUrl), endpointId: null)).isEmpty();
      check(
        kept(
          draft(proxyUrl)
              .copyWith(customHeaders: const {'Cookie': 'session=fresh'}),
        ),
      ).isEmpty();
      check(kept(draft(proxyUrl), accountIds: ['cy'])).isEmpty();
    });
  });

  test('a connection\'s captured cookie goes on only to where it was '
      'captured', () {
    Map<String, String> sent(
      String url, {
      ServerConfig? from = _from,
      Map<String, String> typed = const {'X-Team': 'red'},
      String? key,
    }) => withSessionHeadersOf(
      from,
      ServerConfig(
        id: 'draft',
        name: 'Draft',
        url: url,
        customHeaders: typed,
        mtlsPrivateKeyPem: key,
      ),
    ).customHeaders;

    for (final url in ['https://chat.example.com/', 'HTTPS://Chat.Example.com']) {
      check(because: url, sent(url))
          .deepEquals({'X-Team': 'red', 'cookie': 'proxy=ada'});
    }
    for (final url in [
      'https://other.example.com',
      'https://chat.example.com:8443',
      'http://chat.example.com',
      'https://chat.example.com.other.example',
    ]) {
      check(because: url, sent(url)).deepEquals({'X-Team': 'red'});
    }
    const url = 'https://chat.example.com';
    check(sent(url, key: 'key')).deepEquals({'X-Team': 'red'});
    check(sent(url, from: null)).deepEquals({'X-Team': 'red'});
    check(sent(url, typed: const {'Cookie': 'proxy=fresh'}))
        .deepEquals({'Cookie': 'proxy=fresh'});
  });
}
