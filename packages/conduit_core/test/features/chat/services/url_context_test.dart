import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/url_context.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:test/test.dart';

/// Answers the two retrieval routes the way Open WebUI 0.13 does with
/// retrieval bypassed: the text under `file.data.content`.
class _RetrievalApi extends ApiService {
  _RetrievalApi(this.answer)
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Server A',
          url: 'https://server-a.example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'session-a',
      );

  final Map<String, dynamic>? answer;
  final calls = <String>[];

  @override
  Future<Map<String, dynamic>?> processWebpage({
    required String url,
    String? collectionName,
  }) async {
    calls.add('web $url');
    return answer;
  }

  @override
  Future<Map<String, dynamic>?> processYoutube({
    required String url,
    String? collectionName,
  }) async {
    calls.add('youtube $url');
    return answer;
  }
}

void main() {
  group('attachUrlContext', () {
    UrlContext page(String content, {bool youtube = false}) => (
      youtube: youtube,
      url: 'https://tides.example.test',
      displayName: 'Tides',
      content: content,
      collectionName: null,
    );

    test('an owner that changed while the page was read is said, whatever '
        'the read answered', () async {
      for (final read in <Future<UrlContext> Function(String)>[
        (_) async => page(''),
        (_) async => page('', youtube: true),
        (_) async => throw StateError('offline'),
        (_) async => page('High water at 06:10.'),
      ]) {
        var current = true;
        final attached = <String>[];
        final refusal = await attachUrlContext(
          'https://tides.example.test',
          ownerIsCurrent: () => current,
          read: (url) {
            current = false;
            return read(url);
          },
          attach: (page) => attached.add(page.content),
        );
        check(refusal).equals(UrlContextRefusal.ownerChanged);
        check(attached).isEmpty();
      }
    });

    test('with the owner still showing, each outcome is its own', () async {
      Future<UrlContextRefusal?> attach(
        String url,
        Future<UrlContext> Function(String)? read, {
        List<String>? into,
      }) => attachUrlContext(
        url,
        ownerIsCurrent: () => true,
        read: read,
        attach: (page) => into?.add(page.content),
      );
      final attached = <String>[];
      check(
        await attach(' https://tides.example.test ', (url) async {
          check(url).equals('https://tides.example.test');
          return page('High water at 06:10.');
        }, into: attached),
      ).isNull();
      check(attached).deepEquals(['High water at 06:10.']);
      check(await attach('tides', (_) async => page('x')))
          .equals(UrlContextRefusal.invalidUrl);
      check(await attach('https://tides.example.test', null))
          .equals(UrlContextRefusal.failed);
      check(await attach('https://tides.example.test', (_) async => page('')))
          .equals(UrlContextRefusal.noReadableContent);
      check(
        await attach(
          'https://youtu.be/x',
          (_) async => page('', youtube: true),
        ),
      ).equals(UrlContextRefusal.noTranscript);
      check(
        await attach(
          'https://tides.example.test',
          (_) async => throw StateError('offline'),
        ),
      ).equals(UrlContextRefusal.failed);
    });
  });

  test('a YouTube address is read for its transcript, any other page for '
      'its text', () async {
    check(isYoutubeUrl('https://youtu.be/abc')).isTrue();
    check(isYoutubeUrl('https://m.youtube.com/watch?v=abc')).isTrue();
    check(isYoutubeUrl('https://example.test/youtube.com')).isFalse();
    // The host decides, not how the address starts.
    check(isYoutubeUrl('https://youtube.com.example.test/watch')).isFalse();
    check(isYoutubeUrl('https://youtu.be.example.test/abc')).isFalse();
    check(isYoutubeUrl('https://www.youtube.community/watch')).isFalse();
    check(isYoutubeUrl('https://youtube.com/watch?v=abc')).isTrue();
    check(isYoutubeUrl('https://WWW.YouTube.com/watch?v=abc')).isTrue();
    check(isFetchableUrl(' https://example.test/a ')).isTrue();
    check(isFetchableUrl('ftp://example.test/a')).isFalse();
    check(isFetchableUrl('not a url')).isFalse();

    final api = _RetrievalApi({
      'collection_name': 'web-1',
      'file': {
        'data': {'content': 'Raised beds drain faster.'},
        'meta': {'name': 'Garden guide'},
      },
    });
    final page = await readUrlContext(api, 'https://example.test/beds');
    check(api.calls).deepEquals(['web https://example.test/beds']);
    check(page.youtube).isFalse();
    check(page.displayName).equals('Garden guide');
    check(page.content).equals('Raised beds drain faster.');
    check(page.collectionName).equals('web-1');

    final video = await readUrlContext(api, 'https://youtu.be/abc');
    check(api.calls.last).equals('youtube https://youtu.be/abc');
    check(video.youtube).isTrue();
  });

  test(
    'a page with nothing readable comes back empty, named by its host',
    () async {
      final page = await readUrlContext(
        _RetrievalApi(null),
        'https://example.test/empty',
      );
      check(page.content).isEmpty();
      check(page.displayName).equals('example.test');
    },
  );
}
