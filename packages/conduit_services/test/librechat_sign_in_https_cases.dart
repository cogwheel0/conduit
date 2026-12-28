part of 'librechat_sign_in_test.dart';

/// A server saved at an `http` address that leads to `https`: what a sign-in
/// there offers, and how the server goes on at that address.
void _httpsAddressTests(_Bench Function() benchOf) {
  test('an address that leads to https on another port is offered with nothing '
      'of the saved server\'s, which goes on there once it is asked '
      'for', () async {
    final bench = benchOf();
    await bench.container
        .read(libreChatRegistryProvider.notifier)
        .save(
          LibreChatAccount.forUser(
            const LibreChatServer(
              baseUrl: 'http://chat.example.com:3080',
              customHeaders: {'X-Gate': 'synthetic'},
              tailscaleRouting: ServerTailscaleRouting.never,
            ),
            const LibreChatUser(id: 'u1'),
          ),
        );
    bench.fake
      ..requests.clear()
      ..on(
        'GET',
        '/api/config',
        (request, match) => request.uri.isScheme('http')
            ? FakeLibreChatResponse(
                301,
                headers: const {
                  'location': 'https://chat.example.com:3443/api/config',
                },
              )
            : FakeLibreChatResponse.json(bench.fake.startupConfig),
      );
    Iterable<String?> gates() => bench.fake.requests
        .where((request) => request.uri.isScheme('https'))
        .map((request) => request.header('X-Gate'));

    final offered = await bench.service.probe(
      const LibreChatProbe(url: 'http://chat.example.com:3080'),
    );
    expect(offered.outcome, LibreChatProbeOutcome.needsHttps);
    expect(offered.httpsAddress, 'https://chat.example.com:3443');
    expect(gates(), [null]);

    final found = await bench.service.probe(
      LibreChatProbe(url: offered.httpsAddress!),
    );
    expect(found.outcome, LibreChatProbeOutcome.found);
    expect(gates(), [null, 'synthetic']);

    // Reached as the server is that led there, unless another way is picked.
    Future<ServerTailscaleRouting?> savedBy(String? picked) async {
      final signedIn = await bench.service.signIn(
        LibreChatSignIn(
          url: offered.httpsAddress!,
          email: _avery,
          password: 'pw-avery',
          tailscaleRouting: picked,
        ),
      );
      final registry = await bench.container.read(
        libreChatRegistryProvider.future,
      );
      final routing = registry
          .byId(signedIn.accountId!)
          ?.server
          .tailscaleRouting;
      await bench.container
          .read(libreChatRegistryProvider.notifier)
          .remove(signedIn.accountId!);
      return routing;
    }

    expect(await savedBy(null), ServerTailscaleRouting.never);
    expect(await savedBy('auto'), ServerTailscaleRouting.auto);

    // Not any more, once its http address answers by itself.
    bench.fake
      ..requests.clear()
      ..on(
        'GET',
        '/api/config',
        (request, match) =>
            FakeLibreChatResponse.json(bench.fake.startupConfig),
      );
    await bench.service.probe(
      const LibreChatProbe(url: 'http://chat.example.com:3080'),
    );
    await bench.service.probe(LibreChatProbe(url: offered.httpsAddress!));
    expect(gates(), [null]);
  });

  test('a sign-in whose address was never checked says where to sign in, '
      'too', () async {
    final bench = benchOf();
    bench.fake.on(
      'GET',
      '/api/config',
      (request, match) => request.uri.isScheme('http')
          ? FakeLibreChatResponse(
              301,
              headers: const {
                'location': 'https://chat.example.com:3443/api/config',
              },
            )
          : FakeLibreChatResponse.json(bench.fake.startupConfig),
    );
    final held = await bench.service.signIn(
      const LibreChatSignIn(
        url: 'http://chat.example.com:3080',
        email: _avery,
        password: 'pw-avery',
      ),
    );
    expect(held.outcome, LibreChatSignInOutcome.needsHttps);
    expect(held.httpsAddress, 'https://chat.example.com:3443');
    expect(held.serverMessage, contains('https://chat.example.com:3443'));
    expect(
      bench.fake.requests.where((request) => request.method == 'POST'),
      isEmpty,
    );
  });

  test('single sign-on held back from an http address says so too, and its '
      'server goes on at https as it is saved', () async {
    final bench = benchOf();
    await bench.container
        .read(libreChatRegistryProvider.notifier)
        .save(
          LibreChatAccount.forUser(
            const LibreChatServer(
              baseUrl: 'http://chat.example.com:3080',
              customHeaders: {'X-Gate': 'synthetic'},
            ),
            const LibreChatUser(id: 'u1'),
          ),
        );
    bench.fake.startupConfig
      ..['socialLoginEnabled'] = true
      ..['openidLoginEnabled'] = true;
    bench.fake
      ..requests.clear()
      ..on(
        'GET',
        '/api/auth/refresh',
        (request, match) => FakeLibreChatResponse(
          301,
          headers: const {
            'location': 'https://chat.example.com:3443/api/auth/refresh',
          },
        ),
      );
    final plan = await bench.service.ssoStart(
      const LibreChatSsoStart(
        url: 'http://chat.example.com:3080',
        provider: 'openid',
      ),
    );
    final held = await bench.service.completeSso(
      LibreChatSsoCompletion(
        url: 'http://chat.example.com:3080',
        cookies: const {'refreshToken': 'synthetic-refresh'},
        startId: plan.startId,
      ),
    );
    expect(held.outcome, LibreChatSignInOutcome.needsHttps);
    expect(held.httpsAddress, 'https://chat.example.com:3443');
    expect(held.serverMessage, contains('https://chat.example.com:3443'));
    expect(
      bench.fake.requests.where((request) => request.method == 'POST'),
      isEmpty,
    );

    await bench.service.probe(LibreChatProbe(url: held.httpsAddress!));
    expect(bench.fake.requests.last.header('X-Gate'), 'synthetic');
  });
}
