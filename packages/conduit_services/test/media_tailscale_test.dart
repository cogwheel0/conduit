@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// A synthetic one-pixel PNG.
final Uint8List _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

/// MediaService through inbuilt Tailscale. A loopback site stands in for
/// the node's proxy (and, where a test says so, for a site): no daemon is
/// needed. The daemon's `/media` route keeps its own tests.
void main() {
  late HttpServer site;
  late List<HttpHeaders> seen;
  late Map<String, Future<void> Function(HttpRequest)> pages;

  setUp(() async {
    seen = <HttpHeaders>[];
    pages = <String, Future<void> Function(HttpRequest)>{};
    site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    site.listen((request) async {
      seen.add(request.headers);
      final page = pages[request.uri.path];
      if (page == null) {
        request.response.statusCode = 404;
      } else {
        await page(request);
      }
      await request.response.close();
    });
  });

  tearDown(() => site.close(force: true));

  Future<void> serve(HttpRequest request, List<int> body, String type) async {
    request.response.headers.contentType = ContentType.parse(type);
    request.response.add(body);
  }

  group('through inbuilt Tailscale', () {
    late TailscaleRouter tailscale;

    setUp(() {
      // The test site stands in for the node's loopback proxy.
      tailscale = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: TailscaleStatus(
            state: TailscaleConnectionState.connected,
            magicDnsSuffix: 'tail1234.ts.net',
            proxyPort: site.port,
            proxyUsername: 'u-session',
            proxyTailnetUsername: 'u-session-tailnet',
            proxyPassword: 'p-secret',
            peers: const [
              TailscalePeer(
                id: 'peer-1',
                hostName: 'homelab',
                dnsName: 'homelab.tail1234.ts.net',
                tailscaleIps: ['100.64.1.20'],
              ),
            ],
          ),
        );
      pages['/tide.png'] = (r) => serve(r, _png, 'image/png');
    });

    test(
      'a picture on a device of the tailnet comes through the node',
      () async {
        final media = MediaService(tailscale: tailscale);
        addTearDown(media.close);
        for (final url in [
          'http://homelab.tail1234.ts.net/tide.png',
          'http://100.64.1.20/tide.png',
        ]) {
          final got = await media.fetch(url, MediaKind.image);
          expect(got.bytes, _png, reason: url);
        }
        expect(
          seen.map((h) => h.value(HttpHeaders.proxyAuthorizationHeader)),
          everyElement(
            'Basic ${base64.encode(utf8.encode('u-session:p-secret'))}',
          ),
        );
      },
    );

    // #1864: the node reads a host its own way; a short spelling of a peer's
    // address is asked for by the address it names, as routing read it.
    test('a peer named by a short spelling of its address is asked for by '
        'that address', () async {
      final media = MediaService(tailscale: tailscale);
      addTearDown(media.close);
      // 100.64.276 is 100.64.1.20, as a browser reads it.
      final got = await media.fetch(
        'http://100.64.276/tide.png',
        MediaKind.image,
      );
      expect(got.bytes, _png);
      expect(seen.last.host, '100.64.1.20');
    });

    test('any other address keeps its checks: the node is never asked to '
        'reach it', () async {
      final media = MediaService(
        tailscale: tailscale,
        lookup: (host) async => [InternetAddress.loopbackIPv4],
      );
      addTearDown(media.close);
      // A short name, and the tailnet's suffix with no device by that name.
      for (final url in [
        'http://homelab/tide.png',
        'http://nas.tail1234.ts.net/tide.png',
      ]) {
        await expectLater(
          media.fetch(url, MediaKind.image),
          throwsA(_failure(MediaFailure.refused)),
          reason: url,
        );
      }
      expect(seen, isEmpty);
    });

    // The node reaches what it is asked, unvetted, and a link can name any
    // port on another account's server.
    test('another account\'s server saved as Always is not fetched through '
        'the node, nor direct', () async {
      tailscale.setServerOverrides([
        (
          url: 'http://notes.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ]);
      // An address a direct fetch would take: only the route refuses it.
      final looked = <String>[];
      final media = MediaService(
        tailscale: tailscale,
        ownServer: () async => Uri.parse('http://ai.internal.lan/'),
        lookup: (host) async {
          looked.add(host);
          return [InternetAddress('192.168.40.2')];
        },
      );
      addTearDown(media.close);
      for (final url in [
        'http://notes.internal.lan/tide.png',
        'http://notes.internal.lan:22/tide.png',
      ]) {
        await expectLater(
          media.fetch(url, MediaKind.image),
          throwsA(_failure(MediaFailure.refused)),
          reason: url,
        );
      }
      expect(looked, isEmpty);
      expect(seen, isEmpty);
    });

    test(
      'the account\'s own server takes the route the app reaches it by',
      () async {
        tailscale.setServerOverrides([
          (
            url: 'http://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
        final media = MediaService(
          tailscale: tailscale,
          ownServer: () async => Uri.parse('http://ai.internal.lan/'),
        );
        addTearDown(media.close);
        final got = await media.fetch(
          'http://ai.internal.lan/tide.png',
          MediaKind.image,
        );
        expect(got.bytes, _png);
      },
    );

    test('the account\'s server saved as a short form of a tailnet address '
        'set to Always takes its route under any spelling, its redirects '
        'included, and is refused while the node needs a login', () async {
      pages['/moved.png'] = (r) async {
        r.response.statusCode = HttpStatus.found;
        r.response.headers.set(HttpHeaders.locationHeader, '/tide.png');
      };
      for (final (saved, address) in [
        ('100.64.1', '100.64.0.1'),
        ('10.1', '10.0.0.1'),
      ]) {
        tailscale.setServerOverrides([
          (url: 'http://$saved', routing: ServerTailscaleRouting.always),
        ]);
        final media = MediaService(
          tailscale: tailscale,
          ownServer: () async => Uri.parse('http://$saved/'),
        );
        addTearDown(media.close);
        for (final url in [
          'http://$saved/tide.png',
          'http://$saved/moved.png',
          'http://$address/moved.png',
        ]) {
          seen.clear();
          final got = await media.fetch(url, MediaKind.image);
          expect(got.bytes, _png, reason: url);
          // The node is asked for the address, never the short spelling.
          expect(seen.map((h) => h.host), everyElement(address), reason: url);
        }
      }
      tailscale.updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
      seen.clear();
      for (final saved in ['100.64.1', '10.1']) {
        tailscale.setServerOverrides([
          (url: 'http://$saved', routing: ServerTailscaleRouting.always),
        ]);
        final media = MediaService(
          tailscale: tailscale,
          ownServer: () async => Uri.parse('http://$saved/'),
        );
        addTearDown(media.close);
        for (final path in ['/tide.png', '/moved.png']) {
          await expectLater(
            media.fetch('http://$saved$path', MediaKind.image),
            throwsA(
              isA<MediaFetchException>().having(
                (it) => it.detail,
                'detail',
                contains('TailscaleRouteRefused(needsLogin)'),
              ),
            ),
            reason: '$saved$path',
          );
        }
      }
      expect(seen, isEmpty);
    });

    test('a picture asked for while a saved-server list loads goes once the '
        'wait is over', () {
      fakeAsync((time) {
        tailscale.setServerOverrides(const [], complete: false);
        final looked = <String>[];
        final media = MediaService(
          tailscale: tailscale,
          lookup: (host) async {
            looked.add(host);
            throw const SocketException('test stops here');
          },
        );
        Object? failure;
        // With no client waiting process-wide: media waits by itself.
        media
            .fetch('http://pictures.example.org/tide.png', MediaKind.image)
            .then<void>((_) {}, onError: (Object e) => failure = e);
        time.elapse(const Duration(seconds: 9));
        expect(looked, isEmpty);
        time.elapse(const Duration(seconds: 2));
        expect(looked, ['pictures.example.org']);
        expect(failure, isNot(isA<TailscaleRouteRefused>()));
        media.close();
        time.flushMicrotasks();
      });
    });

    // #1860: never the ordinary network instead, even where a Direct only
    // connection is saved at this account's server's own address.
    test('while the node needs a login, an Always server of this account or '
        'another, and a tailnet device it has never seen, are refused before '
        'anything is looked up or sent', () async {
      tailscale
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.needsLogin,
          ),
        )
        ..setServerOverrides([
          (
            url: 'http://ai.internal.lan',
            routing: ServerTailscaleRouting.never,
          ),
          (
            url: 'http://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
          (
            url: 'https://notes.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
      final looked = <String>[];
      final media = MediaService(
        tailscale: tailscale,
        ownServer: () async => Uri.parse('http://ai.internal.lan/'),
        lookup: (host) async {
          looked.add(host);
          return [InternetAddress.loopbackIPv4];
        },
      );
      addTearDown(media.close);
      for (final url in [
        'http://ai.internal.lan/tide.png',
        'https://notes.internal.lan/tide.png',
        'http://100.64.1.20/tide.png',
      ]) {
        await expectLater(
          media.fetch(url, MediaKind.image),
          throwsA(
            isA<MediaFetchException>().having(
              (it) => it.detail,
              'detail',
              contains('TailscaleRouteRefused(needsLogin)'),
            ),
          ),
          reason: url,
        );
      }
      expect(looked, isEmpty);
      expect(seen, isEmpty);
    });
  });
}

Matcher _failure(MediaFailure failure) =>
    isA<MediaFetchException>().having((e) => e.failure, 'failure', failure);
