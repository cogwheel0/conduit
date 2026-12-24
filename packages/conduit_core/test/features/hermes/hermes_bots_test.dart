import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('a roster that could not be read is read again once, however often a '
      'bot is tapped meanwhile', () async {
    var reads = 0;
    final again = Completer<List<HermesBot>>();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesBotsProvider.overrideWith(
          (ref) async => reads++ == 0 ? throw StateError('gone') : again.future,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hermesBotsProvider, (_, _) {});
    await check(container.read(hermesBotsProvider.future)).throws<StateError>();

    for (var tap = 0; tap < 2; tap++) {
      readFailedHermesRosterAgain(container);
      container.read(hermesBotsProvider);
      await pumpEventQueue();
    }
    check(reads).equals(2);
    again.complete(const []);
    await container.read(hermesBotsProvider.future);
    readFailedHermesRosterAgain(container);
    container.read(hermesBotsProvider);
    check(reads).equals(2);
  });

  test('projects a bot roster row', () {
    final bot = HermesBot.fromJson({
      'name': 'researcher',
      'description': 'Reads papers',
      'has_avatar': true,
      'ui_meta': {
        'hermes-bots': {
          'title': 'Research',
          'chat': 'session-7',
          'shape': 'cloud',
          'color': '#14B8A6',
          'imageKind': 'shape',
        },
      },
      'last_session': {
        'preview': 'Found three candidates',
        'last_active': 1700000000,
      },
    });

    check(bot).isNotNull();
    check(bot!.name).equals('researcher');
    check(bot.title).equals('Research');
    check(bot.chatSessionId).equals('session-7');
    check(bot.preview).equals('Found three candidates');
    check(bot.hasAvatar).isTrue();
    check(bot.avatarShape).equals('cloud');
    check(bot.avatarColor).equals('#14b8a6');
    check(bot.avatarImageKind).equals('shape');
    check(bot.lastActive).isNotNull();
  });

  test('falls back to the profile name and tolerates missing meta', () {
    final bot = HermesBot.fromJson({'name': 'default'});

    check(bot).isNotNull();
    check(bot!.title).equals('default');
    check(bot.chatSessionId).isNull();
    check(bot.preview).isNull();
    check(bot.hasAvatar).isFalse();
  });

  test('rejects rows that cannot scope an RPC profile', () {
    // The name is interpolated into `profile` params; only valid profile ids
    // may become a bot.
    check(HermesBot.fromJson({'name': '../escape'})).isNull();
    check(HermesBot.fromJson({'name': 'Upper'})).isNull();
    check(HermesBot.fromJson({'name': ''})).isNull();
    check(HermesBot.fromJson(const {})).isNull();
  });

  test('falls back from invalid avatar metadata', () {
    final bot = HermesBot.fromJson({
      'name': 'bot',
      'ui_meta': {
        'hermes-bots': {
          'shape': '<script>',
          'color': 'red',
          'imageKind': 'remote-url',
        },
      },
    })!;

    check(bot.avatarShape).equals('squircle');
    check(bot.avatarColor).equals('#8b5cf6');
    check(bot.avatarImageKind).isNull();
  });

  test('ignores a hostile pinned chat id instead of routing to it', () {
    final bot = HermesBot.fromJson({
      'name': 'bot',
      'ui_meta': {
        'hermes-bots': {'chat': '../../etc/passwd'},
      },
    });

    check(bot).isNotNull();
    check(bot!.chatSessionId).isNull();
  });

  test('parses a real pre-Bot-Mode profiles.list row (Hermes 0.20.1)', () {
    // Captured verbatim from a live gateway that predates Bot Mode: no
    // ui_meta, no bot_mode_protocol flag. The row still has to parse, because
    // the same shape is what a Bot-Mode gateway returns for an un-themed bot.
    final bot = HermesBot.fromJson({
      'name': 'default',
      'path': '/data/.hermes',
      'is_default': true,
      'model': 'openai/gpt-5.5',
      'provider': 'auto',
      'description': '',
      'skill_count': 36,
      'last_session': {
        'id': '20260818_064357_f15a11',
        'title': 'Show approval prompt',
        'preview': 'Can you show me an approval prompt',
        'started_at': 1787035437.2407894,
        'last_active': 1787035453.3102949,
        'message_count': 4,
      },
      'has_avatar': false,
    });

    check(bot).isNotNull();
    check(bot!.name).equals('default');
    check(bot.title).equals('default');
    check(bot.description).isNull();
    check(bot.chatSessionId).isNull();
    check(bot.preview).equals('Can you show me an approval prompt');
    check(bot.hasAvatar).isFalse();
    check(bot.lastActive).isNotNull();
  });

  group('roster from profiles.list', () {
    Map<String, dynamic> listing({bool flag = true}) => {
      if (flag) 'bot_mode_protocol': true,
      'profiles': [
        {'name': 'default', 'is_default': true, 'ui_meta_revisions': {}},
        {
          'name': 'plain',
          'ui_meta': {
            'hermes-bots-groups': {'x': 1},
          },
        },
        {
          'name': 'researcher',
          'ui_meta': {
            'hermes-bots': {'title': 'Research'},
          },
        },
        {
          'name': 'bare-bot',
          'ui_meta': {'hermes-bots': <String, dynamic>{}},
        },
        {
          'name': 'scalar-meta',
          'ui_meta': {'hermes-bots': 'nope'},
        },
      ],
    };

    test('only profiles carrying ui_meta hermes-bots are bots', () {
      final bots = HermesBot.rosterFromProfilesList(listing());

      check(bots.map((bot) => bot.name).toList())
          .deepEquals(['researcher', 'bare-bot']);
      check(bots.first.title).equals('Research');
    });

    test('the default profile is a bot only once it carries the marker', () {
      final bots = HermesBot.rosterFromProfilesList({
        'bot_mode_protocol': true,
        'profiles': [
          {
            'name': 'default',
            'ui_meta': {
              'hermes-bots': {'title': 'Hermes'},
            },
          },
        ],
      });

      check(bots.single.name).equals('default');
    });

    test('a gateway without bot_mode_protocol has no roster', () {
      check(HermesBot.rosterFromProfilesList(listing(flag: false))).isEmpty();
    });
  });

  test('sorting an unmodifiable roster does not throw', () {
    // The Bot-Mode-off path returns `const []`; sorting that in place throws
    // UnsupportedError, which the provider's catch would mask as "no bots".
    check(sortHermesBotsByRecency(const <HermesBot>[])).isEmpty();
    check(
      sortHermesBotsByRecency(
        List<HermesBot>.unmodifiable([
          HermesBot(name: 'a', title: 'A'),
          HermesBot(name: 'b', title: 'B'),
        ]),
      ),
    ).length.equals(2);
  });

  test('roster is ordered most recently active first', () {
    final sorted = sortHermesBotsByRecency([
      HermesBot(
        name: 'stale',
        title: 'Stale',
        lastActive: DateTime(2026, 1, 1),
      ),
      const HermesBot(name: 'never', title: 'Never'),
      HermesBot(
        name: 'fresh',
        title: 'Fresh',
        lastActive: DateTime(2026, 8, 1),
      ),
    ]);

    check(sorted.map((bot) => bot.name).toList())
        .deepEquals(['fresh', 'stale', 'never']);
  });

  test('prefers the caller-pinned session over the newest one', () {
    final bot = HermesBot.fromJson({
      'name': 'bot',
      'preferred_session': {'preview': 'pinned chat'},
      'last_session': {'preview': 'some other chat'},
    });

    check(bot!.preview).equals('pinned chat');
  });

  test(
    'reads canonical_session resolved_id, preview, and last_active over legacy fields',
    () {
      final bot = HermesBot.fromJson({
        'name': 'researcher',
        'ui_meta': {
          'hermes-bots': {'title': 'Research', 'chat': 'legacy-pin'},
        },
        'canonical_session': {
          'id': 'bot-root-1',
          'resolved_id': 'bot-tip-9',
          'preview': 'Canonical summary',
          'last_active': 1767226000,
        },
        'last_session': {
          'id': 'other-chat',
          'preview': 'Unrelated chat preview',
          'last_active': 1767225000,
        },
      });

      check(bot).isNotNull();
      check(bot!.chatSessionId).equals('bot-tip-9');
      check(bot.ownsSession('bot-tip-9')).isTrue();
      check(bot.ownsSession('bot-root-1')).isTrue();
      check(bot.ownsSession('legacy-pin')).isTrue();
      check(bot.ownsSession('other-chat')).isFalse();
      check(bot.preview).equals('Canonical summary');
      check(bot.lastActive).equals(
        DateTime.fromMillisecondsSinceEpoch(1767226000 * 1000),
      );

      final canonicalRootFirst = HermesBot.fromJson(
        {
          'name': 'researcher',
          'ui_meta': {
            'hermes-bots': {'title': 'Research', 'chat': 'legacy-pin'},
          },
          'canonical_session': {
            'id': 'bot-root-1',
            'resolved_id': 'bot-tip-9',
            'preview': 'Canonical summary',
            'last_active': 1767226000,
          },
        },
        preferCanonicalRoot: true,
      );
      check(canonicalRootFirst!.chatSessionId).equals('bot-root-1');
      check(canonicalRootFirst.ownsSession('bot-root-1')).isTrue();
      check(canonicalRootFirst.ownsSession('bot-tip-9')).isTrue();
      check(canonicalRootFirst.ownsSession('legacy-pin')).isTrue();
    },
  );

  test(
    'falls back to canonical_session id and rejects hostile canonical ids',
    () {
      final rootOnly = HermesBot.fromJson({
        'name': 'scout',
        'ui_meta': {'hermes-bots': <String, dynamic>{}},
        'canonical_session': {
          'id': 'bot-root-2',
          'preview': 'Root preview',
          'last_active': 1767226000,
        },
      });
      check(rootOnly!.chatSessionId).equals('bot-root-2');

      final hostileResolved = HermesBot.fromJson({
        'name': 'scout',
        'ui_meta': {'hermes-bots': <String, dynamic>{}},
        'canonical_session': {
          'id': 'bot-root-3',
          'resolved_id': '../../etc/passwd',
        },
      });
      check(hostileResolved!.chatSessionId).equals('bot-root-3');

      final hostileAll = HermesBot.fromJson({
        'name': 'scout',
        'ui_meta': {'hermes-bots': <String, dynamic>{}},
        'canonical_session': {
          'id': '../../etc/passwd',
          'resolved_id': '../escape',
        },
      });
      check(hostileAll!.chatSessionId).isNull();

      final malformedCanonical = HermesBot.fromJson({
        'name': 'scout',
        'ui_meta': {
          'hermes-bots': {'chat': 'legacy-pin'},
        },
        'canonical_session': 'not-a-map',
        'last_session': {'preview': 'Fallback preview'},
      });
      check(malformedCanonical!.chatSessionId).equals('legacy-pin');
      check(malformedCanonical.preview).equals('Fallback preview');
    },
  );

  test('a persisted decision keeps its bot profile across a restart', () {
    // `_sessionProfiles` is in-memory only. A decision that outlives the
    // process must carry its own profile, or the restored response targets a
    // same-id decision in the CONNECTION profile.
    final stored = HermesPendingDesktopDecision(
      origin: 'https://hermes.example',
      storedSessionId: 'stored-bot',
      runtimeId: 'runtime-bot',
      requestId: 'req-1',
      kind: HermesPendingDesktopDecisionKind.approval,
      expiresAt: DateTime.utc(2030),
      profile: 'researcher',
    ).toStorage();

    final restored = HermesPendingDesktopDecision.fromStorage(stored);
    check(restored).isNotNull();
    check(restored!.profile).equals('researcher');
  });

  test('a tampered profile cannot redirect a restored decision', () {
    String withProfile(Object? value) => jsonEncode({
      'origin': 'https://hermes.example',
      'stored_session_id': 'stored-bot',
      'runtime_id': 'runtime-bot',
      'request_id': 'req-1',
      'kind': 'approval',
      'expires_at': DateTime.utc(2030).toIso8601String(),
      'profile': value,
    });

    // Same validation the RPC layer applies before a profile may scope a call.
    for (final hostile in <Object?>[
      '../../etc/passwd',
      'Upper',
      '',
      {'not': 'a string'},
    ]) {
      final restored = HermesPendingDesktopDecision.fromStorage(
        withProfile(hostile),
      );
      check(restored).isNotNull();
      check(
        restored!.profile,
        because: 'accepted hostile profile: $hostile',
      ).isNull();
    }
  });
}
