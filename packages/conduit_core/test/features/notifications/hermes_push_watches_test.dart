import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late HermesPushWatches watches;

  setUp(() {
    now = DateTime(2026, 10, 10, 12);
    watches = HermesPushWatches(now: () => now);
  });

  test('a session is watched from its record until its ttl ends', () {
    check(watches.isWatched('conn-1', 's-1')).isFalse();

    watches.record('conn-1', 's-1', ttl: const Duration(minutes: 10));
    check(watches.isWatched('conn-1', 's-1')).isTrue();

    now = now.add(const Duration(minutes: 9, seconds: 59));
    check(watches.isWatched('conn-1', 's-1')).isTrue();
    now = now.add(const Duration(seconds: 1));
    check(watches.isWatched('conn-1', 's-1')).isFalse();
  });

  test('a watch belongs to its connection and session', () {
    watches.record('conn-1', 's-1', ttl: const Duration(minutes: 10));

    check(watches.isWatched('conn-2', 's-1')).isFalse();
    check(watches.isWatched('conn-1', 's-2')).isFalse();
  });

  test('a later watch of the session extends it', () {
    watches.record('conn-1', 's-1', ttl: const Duration(minutes: 10));
    now = now.add(const Duration(minutes: 8));
    watches.record('conn-1', 's-1', ttl: const Duration(minutes: 10));

    now = now.add(const Duration(minutes: 5));
    check(watches.isWatched('conn-1', 's-1')).isTrue();
  });

  // A turn waits for its session's watch only when the one held runs out soon.
  test('a watch counts as held only for as long as asked', () {
    watches.record('conn-1', 's-1', ttl: const Duration(minutes: 30));
    check(
      watches.isWatched(
        'conn-1',
        's-1',
        forAtLeast: const Duration(minutes: 10),
      ),
    ).isTrue();
    now = now.add(const Duration(minutes: 21));
    check(watches.isWatched('conn-1', 's-1')).isTrue();
    check(
      watches.isWatched(
        'conn-1',
        's-1',
        forAtLeast: const Duration(minutes: 10),
      ),
    ).isFalse();
  });

  // The plugin decided the reply against what it held then: a watch taken
  // after the run started counts from the next turn.
  test('a turn counts the watch it started its run with', () {
    watches.startTurn('conn-1', 's-1');
    watches.record('conn-1', 's-1', ttl: const Duration(hours: 6));
    check(watches.watchedForTurn('conn-1', 's-1')).isFalse();
    watches.startTurn('conn-1', 's-1');
    check(watches.watchedForTurn('conn-1', 's-1')).isTrue();
    // And only while it lasts.
    now = now.add(const Duration(hours: 6));
    check(watches.watchedForTurn('conn-1', 's-1')).isFalse();
  });

  // The plugin decides a prompt against the devices that ask for `waiting`
  // as it opens: one asked for only later queued no push.
  test('a turn counts the waiting push subscribed as its run started', () {
    check(watches.waitingPushedForTurn('conn-1', 's-1')).isNull();
    watches.startTurn('conn-1', 's-1', waitingPushed: false);
    check(watches.waitingPushedForTurn('conn-1', 's-1')).equals(false);
    watches.startTurn('conn-1', 's-1', waitingPushed: true);
    check(watches.waitingPushedForTurn('conn-1', 's-1')).equals(true);
  });

  test('a turn started while the version is read does not count on it', () {
    watches.readingVersion('conn-1', reading: true);
    watches.startTurn('conn-1', 's-1');
    watches.startTurn('conn-2', 's-1');
    watches.readingVersion('conn-1', reading: false);
    check(watches.versionSettledForTurn('conn-1', 's-1')).isFalse();
    check(watches.versionSettledForTurn('conn-2', 's-1')).isTrue();
    watches.startTurn('conn-1', 's-1');
    check(watches.versionSettledForTurn('conn-1', 's-1')).isTrue();
  });

  // Only the active connection's socket is at hand when a reply is routed: a
  // connection seen on a legacy dashboard keeps its coverage when it is not.
  test('a connection keeps the wire its dashboard last said', () {
    check(watches.sessionAuthority('conn-1')).isNull();
    check(watches.sessionAuthority('conn-1', live: false)).equals(false);
    check(watches.sessionAuthority('conn-1')).equals(false);
    check(watches.sessionAuthority('conn-2')).isNull();
    // A dashboard restarted with a session authority says so next time.
    check(watches.sessionAuthority('conn-1', live: true)).equals(true);
    check(watches.sessionAuthority('conn-1')).equals(true);
  });

  group('hermesPushCovers', () {
    const api = HermesBackendMode.responsesApi;
    const desk = HermesBackendMode.desktopGateway;
    bool covers(
      HermesBackendMode mode, {
      bool watched = false,
      String? plugin = '1.1.1',
      bool? authority,
    }) => hermesPushCovers(
      mode: mode,
      watched: watched,
      pluginVersion: plugin,
      sessionAuthority: authority,
    );

    test('an API server session, only while watched, on any plugin', () {
      check(covers(api, watched: true, plugin: '1.0.0')).isTrue();
      check(covers(api)).isFalse();
    });

    // A dashboard without a session authority runs Conduit's chats as
    // `mobile`, which every plugin pushes: a failed watch adds no alert.
    test('a legacy dashboard session, watched or not, on any plugin', () {
      check(covers(desk, authority: false)).isTrue();
      check(covers(desk, authority: false, plugin: '1.0.0')).isTrue();
    });

    // A session authority runs them as `local`, which only plugin 1.1.1 and
    // newer pushes, and only while watched.
    test('a session authority session, watched, from plugin 1.1.1', () {
      check(covers(desk, authority: true, watched: true)).isTrue();
      check(covers(desk, authority: true)).isFalse();
      check(covers(desk, authority: true, watched: true, plugin: '1.1.0'))
          .isFalse();
      check(covers(desk, authority: true, watched: true, plugin: null))
          .isFalse();
      // A wire not known yet counts as a session authority.
      check(covers(desk, watched: true)).isTrue();
      check(covers(desk, watched: true, plugin: '1.1.0')).isFalse();
    });

    // Only a session authority's coverage depends on the plugin's version.
    test('a version being read again counts only on a session authority', () {
      bool unsettled(HermesBackendMode mode, {bool? authority}) =>
          hermesPushCovers(
            mode: mode,
            watched: true,
            pluginVersion: '1.1.1',
            sessionAuthority: authority,
            versionSettled: false,
          );
      check(unsettled(desk, authority: true)).isFalse();
      check(unsettled(desk)).isFalse();
      check(unsettled(desk, authority: false)).isTrue();
      check(unsettled(api)).isTrue();
    });
  });
}
