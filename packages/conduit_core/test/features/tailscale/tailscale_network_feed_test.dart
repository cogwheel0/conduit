import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_network_feed.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  late StreamController<String> networks;
  late List<String> sent;
  late TailscaleNetworkFeed feed;

  setUp(() {
    networks = StreamController<String>.broadcast(sync: true);
    sent = [];
    feed = TailscaleNetworkFeed(networks.stream, sent.add);
    addTearDown(networks.close);
  });

  test('a start waits for the first list, and changes follow it', () async {
    var ready = false;
    final opened = feed.open().then((_) => ready = true);
    await pumpEventQueue();
    check(ready).isFalse();

    networks.add('wifi');
    await opened;
    networks.add('mobile');
    check(sent).deepEquals(['wifi', 'mobile']);
  });

  test('a change while the node starts is sent again once it runs', () async {
    final opened = feed.open();
    networks.add('wifi');
    await opened;
    networks.add('mobile');
    feed.resend();
    check(sent).deepEquals(['wifi', 'mobile', 'mobile']);
  });

  test('nothing is listened to or sent once the node has stopped', () async {
    final opened = feed.open();
    networks.add('wifi');
    await opened;
    feed.close();
    check(networks.hasListener).isFalse();
    feed.resend();
    check(sent).deepEquals(['wifi']);

    final again = feed.open();
    networks.add('mobile');
    await again;
    check(sent).deepEquals(['wifi', 'mobile']);
  });

  test('a start fails when the networks cannot be read', () async {
    final opened = check(feed.open()).throws<StateError>();
    networks.addError(StateError('refused'));
    await opened;
    check(networks.hasListener).isFalse();
  });

  test('a start fails with the reason the library did not take the list', () async {
    feed = TailscaleNetworkFeed(
      networks.stream,
      (_) => throw ArgumentError('no such symbol'),
    );
    final opened = check(feed.open()).throws<ArgumentError>(
      (error) =>
          error.has((e) => e.message, 'message').equals('no such symbol'),
    );
    networks.add('wifi');
    await opened;
    check(networks.hasListener).isFalse();
  });

  test('a start fails when no list ever comes, and can be tried again', () {
    fakeAsync((async) {
      Object? failure;
      unawaited(feed.open().catchError((Object error) => failure = error));
      async.elapse(const Duration(seconds: 4));
      check(failure).isNull();
      async.elapse(const Duration(seconds: 1));
      check(failure).isA<TimeoutException>();
      check(networks.hasListener).isFalse();

      var ready = false;
      unawaited(feed.open().then((_) => ready = true));
      networks.add('wifi');
      async.elapse(const Duration(minutes: 1));
      check(ready).isTrue();
      check(networks.hasListener).isTrue();
    });
  });
}
