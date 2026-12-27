import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/core/services/background_streaming_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('builds typed platform lease payloads', () {
    final startedAt = DateTime.fromMillisecondsSinceEpoch(123456);

    final leases = buildBackgroundStreamLeasesForTesting(
      const ['voice-call'],
      requiresMicrophone: true,
      kind: BackgroundStreamKind.voice,
      startedAt: startedAt,
    );

    expect(leases, hasLength(1));
    final lease = leases.single.toPlatform();
    expect(lease.id, 'voice-call');
    expect(lease.kind, PlatformBackgroundStreamKind.voice);
    expect(lease.requiresMicrophone, isTrue);
    expect(lease.startedAtMillis, 123456);
  });

  test('filters socket keepalive before native lease creation', () {
    final leases = buildBackgroundStreamLeasesForTesting(
      const [BackgroundStreamingHandler.socketKeepaliveId, 'chat-stream-1'],
      requiresMicrophone: false,
      kind: BackgroundStreamKind.chat,
      startedAt: DateTime.fromMillisecondsSinceEpoch(1),
    );

    expect(leases.map((lease) => lease.id), ['chat-stream-1']);
  });

  test('does not create native leases for socket-only keepalive', () {
    final leases = buildBackgroundStreamLeasesForTesting(
      const [BackgroundStreamingHandler.socketKeepaliveId],
      requiresMicrophone: false,
      kind: BackgroundStreamKind.chat,
      startedAt: DateTime.fromMillisecondsSinceEpoch(1),
    );

    expect(leases, isEmpty);
  });

  test('only a reply being written counts as a reply in progress', () {
    final handler = BackgroundStreamingHandler.instance;
    addTearDown(() => handler.debugSetActiveLeases(const []));
    final startedAt = DateTime.fromMillisecondsSinceEpoch(1);
    // How read-aloud and a note recording hold the app open.
    final readAloud = buildBackgroundStreamLeasesForTesting(
      const ['tts-server-1'],
      requiresMicrophone: false,
      kind: BackgroundStreamKind.chat,
      startedAt: startedAt,
    );
    final recording = buildBackgroundStreamLeasesForTesting(
      const ['note-recording'],
      requiresMicrophone: true,
      kind: BackgroundStreamKind.voice,
      startedAt: startedAt,
    );

    handler.debugSetActiveLeases([...readAloud, ...recording]);
    check(handler.hasActiveStreams).isTrue();
    check(handler.hasActiveReplyStreams).isFalse();

    handler.debugSetActiveLeases([
      ...readAloud,
      ...buildBackgroundStreamLeasesForTesting(
        const ['chat-stream-assistant-1'],
        requiresMicrophone: false,
        kind: BackgroundStreamKind.chat,
        startedAt: startedAt,
        isReply: true,
      ),
    ]);
    check(handler.hasActiveReplyStreams).isTrue();
  });

  test('forwards native service failures with their exact stream owners', () {
    final handler = BackgroundStreamingHandler.instance;
    // Set by itself: only the first `initialize` counts, and the app's start,
    // run by another test, may have made it.
    final before = handler.onServiceFailed;
    addTearDown(() => handler.onServiceFailed = before);
    List<String>? failedStreamIds;
    handler.onServiceFailed = (_, _, streamIds) => failedStreamIds = streamIds;

    handler.serviceFailed(
      PlatformServiceFailureEvent(
        error: 'service stopped',
        errorType: 'native',
        streamIds: const <String>['chat-stream-assistant-1'],
      ),
    );

    check(failedStreamIds)
        .isNotNull()
        .deepEquals(const <String>['chat-stream-assistant-1']);
  });
}
