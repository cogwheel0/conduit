import 'dart:io';

// ignore: implementation_imports
import 'package:cached_network_image_ce/src/cache/default_cache_manager.dart'
    as cached_network_image_ce;
import 'package:cached_network_image_ce/cached_network_image.dart'
    show BaseCacheManager, CachedNetworkImageProvider, FileInfo;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit/core/network/self_signed_image_cache_manager_factory_io.dart';
import 'package:conduit/shared/widgets/jovial_svg_image.dart';
import 'package:conduit/shared/widgets/markdown/renderer/pdf_inline_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp(
      'self-signed-image-cache-manager-test',
    );
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('namespaces differ by host, port, and TLS mode', () {
    final selfSigned = _server(
      id: 'self-signed',
      url: 'https://alpha.example.test',
      allowSelfSignedCertificates: true,
    );
    final otherHost = _server(
      id: 'other-host',
      url: 'https://beta.example.test',
      allowSelfSignedCertificates: true,
    );
    final otherPort = _server(
      id: 'other-port',
      url: 'https://alpha.example.test:8443',
      allowSelfSignedCertificates: true,
    );
    final mutualTls = _server(
      id: 'mtls',
      url: 'https://alpha.example.test',
      mtlsCertificateChainPem: 'cert',
      mtlsPrivateKeyPem: 'key',
    );

    expect(
      buildSelfSignedImageCacheNamespace(selfSigned),
      'conduit-selfsigned-alpha.example.test:0',
    );
    expect(
      buildSelfSignedImageCacheNamespace(otherHost),
      isNot(buildSelfSignedImageCacheNamespace(selfSigned)),
    );
    expect(
      buildSelfSignedImageCacheNamespace(otherPort),
      isNot(buildSelfSignedImageCacheNamespace(selfSigned)),
    );
    expect(
      buildSelfSignedImageCacheNamespace(mutualTls),
      'conduit-mtls-alpha.example.test:0',
    );
  });

  test('isolates identical URLs across different TLS servers', () async {
    final managerA = buildSelfSignedImageCacheManager(
      _server(
        id: 'server-a',
        url: 'https://alpha.example.test',
        allowSelfSignedCertificates: true,
      ),
      cacheDirectoryProvider: () async => tempDir,
    );
    final managerB = buildSelfSignedImageCacheManager(
      _server(
        id: 'server-b',
        url: 'https://beta.example.test',
        allowSelfSignedCertificates: true,
      ),
      cacheDirectoryProvider: () async => tempDir,
    );

    expect(managerA, isNotNull);
    expect(managerB, isNotNull);

    try {
      const url = 'https://cdn.example.test/protected/avatar.png';

      await managerA!.putFile(url, [1, 2, 3], fileExtension: 'png');
      await managerB!.putFile(url, [4, 5, 6], fileExtension: 'png');

      final cachedA = await managerA.getFileFromCache(url);
      final cachedB = await managerB.getFileFromCache(url);

      expect(cachedA, isNotNull);
      expect(cachedB, isNotNull);
      expect(await cachedA!.file.readAsBytes(), orderedEquals([1, 2, 3]));
      expect(await cachedB!.file.readAsBytes(), orderedEquals([4, 5, 6]));
    } finally {
      await managerA?.dispose();
      await managerB?.dispose();
    }
  });

  test('does not share cache with the package default manager', () async {
    final tlsManager = buildSelfSignedImageCacheManager(
      _server(
        id: 'server-a',
        url: 'https://alpha.example.test',
        allowSelfSignedCertificates: true,
      ),
      cacheDirectoryProvider: () async => tempDir,
    );
    final defaultManager = cached_network_image_ce.DefaultCacheManager(
      cacheDirectoryProvider: () async => tempDir,
    );

    expect(tlsManager, isNotNull);

    try {
      const url = 'https://cdn.example.test/protected/avatar.png';

      await defaultManager.putFile(url, [9, 9, 9], fileExtension: 'png');
      await tlsManager!.putFile(url, [7, 7, 7], fileExtension: 'png');

      final defaultCached = await defaultManager.getFileFromCache(url);
      final tlsCached = await tlsManager.getFileFromCache(url);

      expect(defaultCached, isNotNull);
      expect(tlsCached, isNotNull);
      expect(await defaultCached!.file.readAsBytes(), orderedEquals([9, 9, 9]));
      expect(await tlsCached!.file.readAsBytes(), orderedEquals([7, 7, 7]));
    } finally {
      await tlsManager?.dispose();
      await defaultManager.dispose();
    }
  });

  // Open WebUI answers a picture's address with a redirect to the one its
  // owner gave, on any site.
  test('every loader leaves the server\'s own headers behind when a picture '
      'is on another site', () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => tempDir.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    final defaultManager = CachedNetworkImageProvider.defaultCacheManager;
    installDefaultImageCacheManager();
    addTearDown(() async {
      await CachedNetworkImageProvider.defaultCacheManager.dispose();
      CachedNetworkImageProvider.defaultCacheManager = defaultManager;
    });

    final atHome = <String?>[];
    final elsewhere = <String?>[];
    Future<String> site(
      List<String?> asked,
      void Function(HttpResponse response) answer,
    ) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        asked.add(request.headers.value('X-Proxy-Key'));
        answer(request.response);
        request.response.close();
      });
      return 'http://127.0.0.1:${server.port}';
    }

    const svg = '<svg xmlns="http://www.w3.org/2000/svg"/>';
    final away = await site(elsewhere, (response) => response.write(svg));
    final home = await site(
      atHome,
      (response) => response
        ..statusCode = HttpStatus.found
        ..headers.set(HttpHeaders.locationHeader, '$away/picture'),
    );
    final server = _server(
      id: 'home',
      url: home,
      allowSelfSignedCertificates: true,
    );
    final own = buildSelfSignedImageCacheManager(
      server,
      cacheDirectoryProvider: () async => tempDir,
    )!;
    addTearDown(own.dispose);
    final pdf = PdfHttpFileService(server);
    addTearDown(pdf.close);
    Future<void> cached(BaseCacheManager manager, String url, Headers headers) =>
        manager
            .getFileStream(url, headers: headers)
            .firstWhere((response) => response is FileInfo);

    final loaders = <String, Future<void> Function(String url, Headers headers)>{
      'the default picture cache': (url, headers) => cached(
        CachedNetworkImageProvider.defaultCacheManager,
        url,
        headers,
      ),
      'the picture cache of a server with its own certificate settings':
          (url, headers) => cached(own, url, headers),
      'an SVG': (url, headers) async =>
          await JovialSvgImage.network(url, headers: headers).loader(),
      'a PDF': (url, headers) async {
        final file = await pdf.get(url, headers: headers);
        await file.content.drain<void>();
      },
    };
    for (final MapEntry(key: name, value: load) in loaders.entries) {
      atHome.clear();
      elsewhere.clear();
      await load('$home/${loaders.keys.toList().indexOf(name)}', const {
        'X-Proxy-Key': 'synthetic',
      });
      expect(atHome, ['synthetic'], reason: name);
      expect(elsewhere, [null], reason: name);
    }
  });
}

typedef Headers = Map<String, String>;

ServerConfig _server({
  required String id,
  required String url,
  bool allowSelfSignedCertificates = false,
  String? mtlsCertificateChainPem,
  String? mtlsPrivateKeyPem,
}) {
  return ServerConfig(
    id: id,
    name: id,
    url: url,
    allowSelfSignedCertificates: allowSelfSignedCertificates,
    mtlsCertificateChainPem: mtlsCertificateChainPem,
    mtlsPrivateKeyPem: mtlsPrivateKeyPem,
  );
}
