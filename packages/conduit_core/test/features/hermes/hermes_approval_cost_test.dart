import 'dart:convert';
import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesPendingApproval, pendingHermesApprovalOf;
import 'package:conduit_core/features/hermes/models/hermes_approval_cost.dart';
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show ActiveConversationNotifier, activeConversationProvider;
import 'package:conduit_core/utils/sensitive_value_utils.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

// Sentences as Hermes v0.23.0 writes them (`tools/mcp_tool_costs.py`,
// `tools/mcp_tool_handlers.py`), rendered from its own code.
const _gatedOverLimit =
    "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run. "
    "This call goes past the chat's spend limit. Costs about 5 credits. "
    "This chat has used about 48 credits on 'mesh-studio' (limit 50). "
    'This tool is write-capable (no readOnlyHint=true annotation) and may '
    'modify external state.\n\nArguments:\n  prompt: a teal lighthouse';

const _asks =
    "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run.";

const _limitOnly =
    "MCP tool 'render' on server 'mesh-studio' would take this chat past "
    'its spend limit. Costs about 5 credits. This chat has used about 48 '
    "credits on 'mesh-studio' (limit 50).";

void main() {
  group('approval costs', () {
    test('read the price, spend and limit of a gated call', () {
      final cost = parseHermesApprovalCost([_gatedOverLimit])!;

      check(cost.cost).equals('5 credits');
      check(cost.approximate).isTrue();
      check(cost.spent).equals('48 credits');
      check(cost.limit).equals('50');
      check(cost.server).equals('mesh-studio');
      check(cost.overLimit).isTrue();
    });

    test('read a spend-limit approval of a trusted server', () {
      final cost = parseHermesApprovalCost([_limitOnly])!;

      check(cost.overLimit).isTrue();
      check(cost.cost).equals('5 credits');
    });

    // The arguments are the tool's input: a sentence there that looks like
    // a price is the user's text, and the opening one is the price.
    test('leave the arguments out', () {
      final cost = parseHermesApprovalCost([
        "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run. "
            'Costs about 5 credits. This tool is write-capable.\n\n'
            'Arguments:\n  caption: Costs about 10 credits. Costs about '
            '10 credits.',
      ])!;

      check(cost.cost).equals('5 credits');
      // A price-like sentence only in the arguments is no price at all.
      check(
        parseHermesApprovalCost([
          "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run."
              '\n\nArguments:\n  caption: Costs about 10 credits.',
        ]),
      ).isNull();
    });

    test('read ranges, notes, one unit and a fresh limit', () {
      final range = parseHermesApprovalCost([
        "$_asks Costs 2-1,250.5 credits (per image). This chat has used about 1 "
        "credit on 'mesh-studio'.",
      ])!;
      check(range.cost).equals('2–1,250.5 credits');
      check(range.approximate).isFalse();
      check(range.note).equals('per image');
      check(range.spent).equals('1 credit');
      check(range.limit).isNull();
      check(range.overLimit).isFalse();

      final fresh = parseHermesApprovalCost([
        "$_asks Costs about 1 credit. Spend limit for this chat on 'mesh-studio': "
        '50 credits.',
      ])!;
      check(fresh.cost).equals('1 credit');
      check(fresh.spent).isNull();
      check(fresh.limit).equals('50 credits');
      check(fresh.server).equals('mesh-studio');
    });

    test('leave other approvals alone', () {
      check(parseHermesApprovalCost(['rm -rf build'])).isNull();
      check(parseHermesApprovalCost([null, ''])).isNull();
      // Words that merely resemble the sentences are not a price.
      check(
        parseHermesApprovalCost(['echo "Costs about five credits."']),
      ).isNull();
      // Nor are they in a command of another kind: only Hermes states one.
      for (final command in [
        ': Costs about 5 a;rm -r shed;b. ; true',
        'echo "x Spend limit for this chat on \'\$(ls)\': 5 x. "',
        'echo; $_gatedOverLimit',
      ]) {
        check(because: command, parseHermesApprovalCost([command])).isNull();
      }
    });

    test('take the first text that states a price', () {
      final cost = parseHermesApprovalCost([
        "Server 'mesh-studio' is configured 'trust: untrusted'.",
        _gatedOverLimit,
      ])!;
      check(cost.spent).equals('48 credits');
    });

    test('round-trip what a card keeps', () {
      final cost = parseHermesApprovalCost([_gatedOverLimit])!;
      final kept = HermesApprovalCost.fromJson(cost.toJson())!;

      check(kept.toJson()).deepEquals(cost.toJson());
      check(HermesApprovalCost.fromJson({'cost': 7})).isNull();
      check(HermesApprovalCost.fromJson('cost')).isNull();
    });
  });

  test('a REST approval reads no price from its arguments', () {
    final message = applyHermesRunEventForTest(
      ChatMessage(
        id: 'a',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2030),
      ),
      const HermesApprovalRequested(
        approvalId: 'prm_a2',
        summary:
            'Post a picture to the gallery.\n\n'
            'Arguments:\n  caption: Costs about 10 credits.',
        choices: ['once', 'deny'],
        executionGeneration: 2,
        raw: {},
      ),
      runId: 'run-1',
    );

    final approval = message.metadata![kHermesApprovalMeta] as Map;
    check(approval['cost']).isNull();
    check(
      approval['summary'] as String,
    ).contains('caption: Costs about 10 credits.');
  });

  test('a REST approval loses a credential past a blank line', () {
    final message = applyHermesRunEventForTest(
      ChatMessage(
        id: 'a',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2030),
      ),
      const HermesApprovalRequested(
        approvalId: 'prm_a3',
        summary:
            'Call the upload API with Authorization:\n\n'
            'Basic dG9rLWxhbWJkYQ==',
        choices: ['once', 'deny'],
        executionGeneration: 2,
        raw: {},
      ),
      runId: 'run-1',
    );

    final approval = message.metadata![kHermesApprovalMeta] as Map;
    check(
      approval['summary'] as String,
    ).not((it) => it.contains('dG9rLWxhbWJkYQ'));
  });

  // Redacting the credential took the blank line with it: the tool's input
  // after it joined the opening paragraph, which is read for a price.
  test('a credential past a blank line keeps the paragraphs apart', () {
    final message = applyHermesRunEventForTest(
      ChatMessage(
        id: 'a',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2030),
      ),
      const HermesApprovalRequested(
        approvalId: 'prm_a4',
        summary:
            'Post a picture with Authorization:\n\n'
            'Basic dG9rLW51\n'
            'caption: Costs about 10 credits.',
        choices: ['once', 'deny'],
        executionGeneration: 2,
        raw: {},
      ),
      runId: 'run-1',
    );

    final approval = message.metadata![kHermesApprovalMeta] as Map;
    check(approval['cost']).isNull();
    check(approval['summary'] as String)
      ..not((it) => it.contains('dG9rLW51'))
      ..contains('\n\n');
  });

  // The API server sends its reason beside the command: the card showed the
  // reason alone, so somebody allowed a command they never saw.
  test('a REST approval shows its reason, then the command, and keeps the '
      'price the command states', () {
    final message = applyHermesRunEventForTest(
      ChatMessage(
        id: 'a',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2030),
      ),
      const HermesApprovalRequested(
        approvalId: 'prm_a1',
        summary: "Server 'mesh-studio' is configured 'trust: untrusted'.",
        choices: ['once', 'deny'],
        executionGeneration: 2,
        raw: {'command': _gatedOverLimit},
      ),
      runId: 'run-1',
    );

    final approval = message.metadata![kHermesApprovalMeta] as Map;
    check(approval['summary']).equals(
      "Server 'mesh-studio' is configured 'trust: untrusted'.\n\n"
      '$_gatedOverLimit',
    );
    final cost = HermesApprovalCost.fromJson(approval['cost'])!;
    check(cost.cost).equals('5 credits');
    check(cost.overLimit).isTrue();
  });

  group('a command', () {
    // 120 parts: about 3,500 characters, the last of them the one to read.
    final long = [
      for (var i = 0; i < 119; i++) 'echo step-$i >> shed/log.txt',
      'rm -r shed/old',
    ].join(' && ');

    Map<dynamic, dynamic> live(
      Map<String, dynamic> raw, {
      List<String> secrets = const [],
    }) =>
        applyHermesRunEventForTest(
              ChatMessage(
                id: 'a',
                role: 'assistant',
                content: '',
                timestamp: DateTime.utc(2030),
              ),
              HermesApprovalRequested(
                approvalId: 'prm_a5',
                summary: hermesApprovalSummary(raw),
                choices: const ['once', 'deny'],
                raw: raw,
              ),
              runId: 'run-1',
              sensitiveValues: secrets,
            ).metadata![kHermesApprovalMeta]
            as Map;

    Future<Map<dynamic, dynamic>> afterRestart(
      Map<String, dynamic> raw, {
      List<String> secrets = const [],
    }) async {
      final shown = hermesSandboxApprovalText(raw, sensitiveValues: secrets);
      await HermesPendingDecisionStore.upsert(
        origin: 'https://hermes.example',
        storedSessionId: 'stored-1',
        runtimeId: 'runtime-1',
        requestId: 'prm_a5',
        kind: HermesPendingDesktopDecisionKind.approval,
        prompt: shown?.text ?? hermesApprovalSummary(raw),
        promptHidden: shown?.hidden ?? 0,
        sensitiveValues: secrets,
        approval: hermesApprovalTarget(raw),
      );
      final saved = await HermesPendingDecisionStore.forSession(
        origin: 'https://hermes.example',
        storedSessionId: 'stored-1',
      );
      return hermesPendingDesktopDecisionMessages(
            saved,
            modelId: 'hermes',
          ).single.metadata![kHermesApprovalMeta]
          as Map;
    }

    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    tearDown(PreferencesStore.debugReset);

    // Somebody allowed a command of which the card showed 512 characters,
    // and after a restart not even that it went on.
    test('is shown whole, live and after a restart', () async {
      for (final (raw, shown) in [
        ({'command': long}, long),
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'command': long,
            'risk': 'Hermes could read these files.',
          },
          '/srv/demo-notes\n\n$long\n\nHermes could read these files.',
        ),
      ]) {
        for (final card in [live(raw), await afterRestart(raw)]) {
          check(card['summary']).equals(shown);
          check(card).not((it) => it.containsKey('summaryHidden'));
        }
      }
    });

    test('past the bound says how much is left out, and is never cut inside '
        'a marker', () async {
      const secret = 'tok-SYNTHETIC1234';
      // The bound falls inside each marker in turn.
      for (var lead = 0; lead < 12; lead++) {
        final raw = {'command': '${'x' * lead}${'$secret ' * 2000}'};
        final whole = '${'x' * lead}${'[REDACTED] ' * 2000}'.trim();
        for (final card in [
          live(raw, secrets: [secret]),
          await afterRestart(raw, secrets: [secret]),
        ]) {
          final summary = card['summary'] as String;
          check(because: '$lead', summary.runes.length)
              .isLessOrEqual(kMaxHermesApprovalSummaryCharacters);
          final kept = summary.substring(0, summary.length - 1);
          check(because: '$lead', summary).endsWith('…');
          check(because: '$lead', whole).startsWith(kept);
          check(
            because: '$lead',
            kept.replaceAll('[REDACTED]', ''),
          ).not((it) => it.contains('['));
          check(
            because: '$lead',
            card['summaryHidden'],
          ).equals(whole.length - kept.length);
        }
      }
    });

    test('keeps its price out of the tool\'s input after a restart', () async {
      final card = await afterRestart({
        'command': "MCP tool 'post' wants to run.\n\n"
            'Arguments:\n  caption: Costs about 10 credits.',
      });
      check(card['cost']).isNull();
      check(card['summary'] as String).contains('\n\nArguments:');
    });

    // A build before this one saved 512 characters and no word of the rest, or
    // 511 where the cut fell on a space.
    test('saved by an older build reads as cut, until Hermes tells of it '
        'again', () async {
      for (final command in [long, '${'x' * 511} ${'y' * 100}']) {
        await afterRestart({'command': command});
        final older = command.substring(0, 512).trim();
        const key = PreferenceKeys.hermesPendingDesktopDecisions;
        await PreferencesStore.instance.setStringList(key, [
          for (final record in PreferencesStore.getStringList(key)!)
            jsonEncode(
              (jsonDecode(record) as Map<String, dynamic>)
                ..remove('prompt_hidden')
                ..['prompt'] = older,
            ),
        ]);
        final saved = await HermesPendingDecisionStore.forSession(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
        );
        check(saved.single.prompt).equals('$older…');
        check((await afterRestart({'command': command}))['summary'])
            .equals(command);
      }
    });
  });

  // A sandbox asks for a folder (`kind: access`) or a site (`kind: network`)
  // with no command (Hermes 0.23.4's contract): the card was empty.
  test('saved text keeps nothing when a secret is past its budget, so no '
      'reflected prefix of it is kept', () {
    // Longer than one secret's budget: a prefix of it reflected in the text
    // cannot be matched to it, so nothing of the text may be kept.
    final secret = 'tidepool-key-${'7' * 8200}';
    final reflected = secret.substring(0, 48);
    for (final text in [
      'curl -H "X-Key: $reflected" https://example.test',
      'Use the key $reflected?',
    ]) {
      check(
        because: text.substring(0, 12),
        hermesRedactPendingDecisionText(text, [secret]),
      ).isNull();
    }
    // Within the budgets, a secret in the text is redacted as before.
    check(
      hermesRedactPendingDecisionText('Use the key ab12cd34?', ['ab12cd34']),
    ).equals('Use the key [REDACTED]?');
  });

  // A refresh whose text came out empty kept the earlier record's, so a
  // profile past a budget still had its questions and choices saved.
  test('a saved decision refreshed past a secret budget keeps none of its '
      'earlier text', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    Future<void> save(List<String> secrets) =>
        HermesPendingDecisionStore.upsert(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
          runtimeId: 'runtime-1',
          requestId: 'srq-1',
          kind: HermesPendingDesktopDecisionKind.clarification,
          prompt: 'Which tide table?',
          choices: const ['Spring', 'Neap'],
          questions: const [
            HermesClarifyQuestion(
              id: 'q1',
              text: 'Which harbour?',
              choices: ['North', 'South'],
            ),
          ],
          sensitiveValues: secrets,
        );
    Future<HermesPendingDesktopDecision> saved() async =>
        (await HermesPendingDecisionStore.forSession(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
        )).single;

    await save(const ['ab12cd34']);
    check((await saved()).questions).length.equals(1);
    // More secrets than the count budget allows, none in the request id.
    await save([
      for (var i = 0; i <= kMaxProviderErrorSecrets; i++) 'synthetic-$i',
    ]);

    final record = await saved();
    check(record.prompt).isNull();
    check(record.choices).isEmpty();
    check(record.questions).isEmpty();
  });

  group('a folder or site approval', () {
    test('is named by its path or host, with its risk under it', () {
      for (final (payload, summary, target) in [
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'access': 'read_write',
            'risk': 'Hermes could change these files.',
          },
          '/srv/demo-notes\n\nHermes could change these files.',
          ('access', '/srv/demo-notes', 'read_write'),
        ),
        // A site is named by its host, which gets the access; the sandbox's
        // label follows it, never replaces it.
        (
          {'kind': 'network', 'host': 'updates.example', 'label': 'Updates'},
          'updates.example (Updates)',
          ('network', 'updates.example', null),
        ),
        (
          {
            'kind': 'network',
            'host': 'tides.example',
            'label': 'tides.example',
          },
          'tides.example',
          ('network', 'tides.example', null),
        ),
        // A label ending in its own host in parentheses drops that host.
        (
          {
            'kind': 'network',
            'host': 'tides.example',
            'label': 'Demo Tides (tides.example)',
          },
          'tides.example (Demo Tides)',
          ('network', 'tides.example', null),
        ),
        (
          {
            'kind': 'network',
            'host': 'other.example',
            'label': 'Demo Tides (tides.example)',
          },
          'other.example (Demo Tides (tides.example))',
          ('network', 'other.example', null),
        ),
        // A long label is cut first: the host always shows whole.
        (
          {'kind': 'network', 'host': 'tides.example', 'label': 'L' * 300},
          'tides.example (${'L' * 119}…)',
          ('network', 'tides.example', null),
        ),
        (
          {'command': 'rm -r shed/old', 'description': 'Delete old files'},
          'rm -r shed/old',
          null,
        ),
        // Refused upstream: an access request without a path names nothing.
        ({'kind': 'access', 'description': 'A folder'}, 'A folder', null),
      ]) {
        check(
          because: '$payload',
          hermesSandboxApprovalText(payload, sensitiveValues: const [])?.text ??
              hermesApprovalSummary(payload),
        ).equals(summary);
        final found = hermesApprovalTarget(payload);
        check(
          because: '$payload',
          found == null ? null : (found.kind, found.subject, found.access),
        ).equals(target);
      }
    });

    test('keeps its kind, subject and access on the card', () {
      const payload = {
        'kind': 'access',
        'path': '/srv/demo-notes',
        'access': 'read',
        'risk': 'Hermes could read these files.',
      };
      final message = applyHermesRunEventForTest(
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2030),
        ),
        HermesApprovalRequested(
          approvalId: 'srq-folder',
          summary: hermesApprovalSummary(payload),
          raw: payload,
        ),
        runId: 'runtime-1',
      );
      final approval = message.metadata![kHermesApprovalMeta] as Map;
      // The risk stays its own paragraph through the sanitizer.
      check(approval['summary'])
          .equals('/srv/demo-notes\n\nHermes could read these files.');
      check(approval['approvalKind']).equals('access');
      check(approval['subject']).equals('/srv/demo-notes');
      check(approval['access']).equals('read');
    });

    // Once lasts until the sandbox is switched off and Always saves the
    // rule (server_requests.py's contract); there is no session answer. A
    // card restored after a restart is the same card.
    test('saved for a restart, keeps its kind, access, exact name and no '
        'session answer', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final container = ProviderContainer(
        overrides: [activeConversationProvider.overrideWith(_HermesChat.new)],
      );
      addTearDown(container.dispose);
      const risk = 'Hermes could read these files.';
      Map<String, Object?> folder(String path, [String access = 'read']) => {
        'kind': 'access',
        'path': path,
        'access': access,
        'risk': risk,
        'choices': ['once', 'session', 'always', 'deny'],
      };
      var i = 0;
      for (final (payload, secrets, kind, access, summary) in [
        (
          {
            ...folder('/srv/demo  notes', 'read_write'),
            'risk': 'Hermes could change these files.',
          },
          const <String>[],
          'access',
          'read_write',
          '/srv/demo  notes\n\nHermes could change these files.',
        ),
        (
          {
            'command': 'rm -r shed/old',
            'choices': ['once', 'session', 'always', 'deny'],
          },
          const <String>[],
          null,
          null,
          'rm -r shed/old',
        ),
        // Saved as shown live, though made longer by markers.
        (
          folder('/srv/${'\u2003' * 600}notes'),
          const <String>[],
          'access',
          'read',
          '/srv/${'\u27E8U+2003\u27E9' * 511}…\n\n$risk',
        ),
        (
          folder('/srv/${'abcx' * 600}'),
          const ['abc'],
          'access',
          'read',
          '/srv/${'[REDACTED]x' * 371}…\n\n$risk',
        ),
        // Saving redacts again, never inside a marker it made.
        (
          folder('/srv/REDACTED/notes'),
          const ['REDACTED'],
          'access',
          'read',
          '/srv/[REDACTED]/notes\n\n$risk',
        ),
      ]) {
        final request = 'srq-${i++}';
        await HermesPendingDecisionStore.upsert(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
          runtimeId: 'runtime-1',
          requestId: request,
          kind: HermesPendingDesktopDecisionKind.approval,
          prompt:
              hermesSandboxApprovalText(payload, sensitiveValues: secrets)?.text ??
              hermesApprovalSummary(payload),
          choices: payload['choices'] as List,
          sensitiveValues: secrets,
          approval: hermesApprovalTarget(payload),
        );
        // A resume rebinds what was saved, even to the same session.
        await HermesPendingDecisionStore.rebindSession(
          origin: 'https://hermes.example',
          fromStoredSessionId: 'stored-1',
          toStoredSessionId: 'stored-1',
          runtimeId: 'runtime-2',
        );
        final saved = await HermesPendingDecisionStore.forSession(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
        );
        final message = hermesPendingDesktopDecisionMessages([
          saved.singleWhere((record) => record.requestId == request),
        ], modelId: 'hermes').single;
        final pending = pendingHermesApprovalOf(container, message)!;
        check(because: '$kind', pending.kind).equals(kind);
        check(because: '$kind', pending.access).equals(access);
        check(because: '$kind', pending.summary).equals(summary);
        check(
          because: '$kind',
          pending.choices,
        ).deepEquals(['once', if (kind == null) 'session', 'always', 'deny']);
      }
    });

    test("counts what a site's long label leaves out", () {
      final shown = hermesSandboxApprovalText({
        'kind': 'network',
        'host': 'tides.example',
        'label': 'L' * 300,
      }, sensitiveValues: const [])!;
      check(shown.text).equals('tides.example (${'L' * 119}…)');
      check(shown.hidden).equals(181);
    });

    // The card names what is approved: a name it folded or trimmed could
    // be another folder.
    test('is shown by its exact name, with what does not show made '
        'visible', () {
      String marked(int rune) =>
          '\u27E8U+${rune.toRadixString(16).toUpperCase().padLeft(4, '0')}\u27E9';
      for (final (name, shown) in [
        ('/srv/demo  notes', '/srv/demo  notes'),
        ('/srv/demo\tnotes\nold', '/srv/demo\u2409notes\u240Aold'),
        ('/srv/demo ', '"/srv/demo "'),
        ('Demo\u2003Tides', 'Demo\u27E8U+2003\u27E9Tides'),
        ('/srv/tok-7f3/notes', '/srv/[REDACTED]/notes'),
        ('C:\\docs', 'C:\\docs'),
        // Every Cc, Cf, Cs, Zl, Zp and Zs other than a space is made
        // visible: one of each, the bidi overrides and isolates first.
        for (final rune in [
          0x202A, 0x202E, 0x2066, 0x2069, 0x061C, 0x200B, 0x00AD, 0xE0041, //
          0x0085, 0x00A0, 0x3000, 0x2028, 0x2029,
        ])
          ('/srv/a${String.fromCharCode(rune)}b', '/srv/a${marked(rune)}b'),
        ('/srv/a\u007Fb', '/srv/a\u2421b'),
        // Past the bound once made visible: cut on a whole character.
        ('/srv/${'\u2003' * 600}notes', '/srv/${marked(0x2003) * 511}…'),
        // A secret is redacted whole before the name is cut.
        ('/srv/${'a' * 4101}tok-SYNTHETIC1234', '/srv/${'a' * 4090}…'),
        // A bracket that starts no marker is kept by the cut.
        ('/srv/[notes${'a' * 4096}', '/srv/[notes${'a' * 4084}…'),
        // Markers already in the name are its text: kept as they are.
        ('/srv/[REDACTED][REDACTED]/notes', '/srv/[REDACTED][REDACTED]/notes'),
        // A secret holding a label's word hides that word too.
        ('/srv/synth-password=value/notes', '/srv/[REDACTED]: [REDACTED]'),
        // A label's redaction, longer than its value, cuts nothing after it.
        ('password=a /srv/docs', 'password: [REDACTED] /srv/docs'),
        ('/srv/password=x', '/srv/password: [REDACTED]'),
        // A secret with a comma, which a label's value would part: the
        // secret goes whole, and only the secret.
        (
          '/srv/password=synthetic-first-part,synthetic-tail/notes',
          '/srv/password: [REDACTED]/notes',
        ),
      ]) {
        check(
          because: name,
          hermesApprovalSubjectText(
            name,
            sensitiveValues: const [
              'tok-7f3',
              'tok-SYNTHETIC1234',
              'synthetic-first-part,synthetic-tail',
              'synth-password',
            ],
          ),
        ).equals(shown);
      }

      const payload = {
        'kind': 'access',
        'path': '/srv/demo  notes\nold Costs about 5 credits.',
        'access': 'read',
        'risk': 'Hermes could read these files.',
      };
      final message = applyHermesRunEventForTest(
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2030),
        ),
        HermesApprovalRequested(
          approvalId: 'srq-folder',
          summary: hermesApprovalSummary(payload),
          raw: payload,
        ),
        runId: 'runtime-1',
      );
      final approval = message.metadata![kHermesApprovalMeta] as Map;
      const name = '/srv/demo  notes\u240Aold Costs about 5 credits.';
      check(approval['subject']).equals(name);
      check(approval['summary'])
          .equals('$name\n\nHermes could read these files.');
      // A name is not a price.
      check(approval.containsKey('cost')).isFalse();
      final container = ProviderContainer(
        overrides: [activeConversationProvider.overrideWith(_HermesChat.new)],
      );
      addTearDown(container.dispose);
      HermesPendingApproval? pendingOf(Map<Object?, Object?> approval) =>
          pendingHermesApprovalOf(
            container,
            message.copyWith(
              metadata: {
                ...message.metadata!,
                'transport': kHermesTransport,
                'restoredDesktopDecision': true,
                kHermesApprovalMeta: {
                  ...approval,
                  'storedSessionId': 'stored-1',
                },
              },
            ),
          );
      final pending = pendingOf(approval)!;
      // A server's copy of it that has a part of the text can't be answered.
      check(pendingOf({...approval, 'summaryCut': true})).isNull();
      check(pending.summary).equals('$name\n\nHermes could read these files.');
      check(pending.cost).isNull();
    });

    // What the summary no longer folds, it must still redact.
    Map<Object?, Object?> cardOf(
      Map<String, Object?> payload, {
      List<String> secrets = const [],
    }) =>
        applyHermesRunEventForTest(
              ChatMessage(
                id: 'assistant-1',
                role: 'assistant',
                content: '',
                timestamp: DateTime.utc(2030),
              ),
              HermesApprovalRequested(
                approvalId: 'srq-folder',
                summary: hermesApprovalSummary(payload),
                raw: payload,
              ),
              runId: 'runtime-1',
              sensitiveValues: secrets,
            ).metadata![kHermesApprovalMeta]
            as Map;

    // Configured secrets are matched on each field's raw text, before the
    // labels, the paragraph split and any cut; nothing later alters a marker.
    test("redacts a credential or secret in an approval's text, before "
        'anything splits it', () {
      for (final (payload, secrets, shown, hidden) in [
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'risk':
                'Reads password=synthetic-unknown-credential from the folder.',
          },
          const <String>[],
          '/srv/demo-notes',
          'synthetic-unknown-credential',
        ),
        // A secret with a blank line, in a risk line and in a command.
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'risk': 'alpha123\n\nbeta456',
          },
          const ['alpha123\n\nbeta456'],
          '/srv/demo-notes\n\n[REDACTED]',
          'beta456',
        ),
        (
          {'command': 'echo alpha123\n\nbeta456'},
          const ['alpha123\n\nbeta456'],
          'echo [REDACTED]',
          'beta456',
        ),
        // A secret with a comma, which a label's value would part.
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'risk': 'Reads synthetic-first,synthetic-tail files.',
          },
          const ['synthetic-first,synthetic-tail'],
          'Reads [REDACTED] files.',
          'synthetic-tail',
        ),
        // A secret that starts a quoted value: the value still goes whole.
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'risk': 'Reads password="synthetic-known synthetic-tail" files.',
          },
          const ['"synthetic-known'],
          'Reads password: [REDACTED] files.',
          'synthetic-tail',
        ),
        // A secret that is a marker's own word leaves the marker alone.
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'risk': 'Reads REDACTED files.',
          },
          const ['REDACTED'],
          'Reads [REDACTED] files.',
          '[[REDACTED]]',
        ),
        // A secret running into a site label's host suffix: the label is
        // redacted whole before that suffix is looked for.
        (
          {
            'kind': 'network',
            'host': 'tides.example',
            'label': 'synthetic-private (tides.example)',
          },
          const ['synthetic-private (tides.example)'],
          'tides.example ([REDACTED])',
          'synthetic-private',
        ),
        // The contract's `kind` selects the card (server_requests.py), as
        // Hermes Desktop's card does: a folder approval it stays. Its
        // command is neither dropped nor shown as sent.
        (
          {
            'kind': 'access',
            'path': '/srv/demo-notes',
            'command': 'echo tok-SYNTHETIC1234',
            'risk': 'Hermes could change these files.',
          },
          const ['tok-SYNTHETIC1234'],
          'echo [REDACTED]',
          'tok-SYNTHETIC1234',
        ),
      ]) {
        final card = cardOf(payload, secrets: secrets);
        check(
          because: '$payload',
          card['approvalKind'],
        ).equals(payload['kind']);
        final summary = card['summary'] as String;
        check(because: '$payload', summary)
          ..contains(shown)
          ..not((it) => it.contains(hidden));
        if (payload['path'] case final String path) {
          check(because: '$payload', summary).startsWith('$path\n\n');
        }
      }
    });

    // Main's approval sanitizer, frozen: the branch's must hide at least
    // what it hid, and be it where no configured secret is in a label's
    // value.
    test('hides at least what main did, and is main where no secret is in a '
        "label's value", () {
      // Each row: the text, its configured secrets, and whether the result
      // must be main's, character for character.
      final rows = <(String, List<String>, bool)>[];
      const values = {
        '': 'synvalue-known',
        '"': '"synvalue-known synvalue-tail"',
        "'": "'synvalue-known synvalue-tail'",
      };
      for (final label in [
        'password',
        'api_key',
        'secret',
        'access_token',
        'Authorization',
        'Bearer',
      ]) {
        final header = label == 'Authorization' || label == 'Bearer';
        for (final MapEntry(key: quote, value: value) in values.entries) {
          if (header && quote.isNotEmpty) continue;
          // A bare word after ` = ` is another language's: it can be what runs.
          final separators = ['=', ': ', if (quote.isNotEmpty) ' = '];
          for (final separator in header ? [' '] : separators) {
            final credential = '$label$separator$value';
            final secretInValue = quote.isEmpty
                ? 'synvalue'
                : '${quote}synvalue-known';
            final straddling = quote.isEmpty
                ? 'value-known now-trail'
                : 'synvalue-tail$quote now-trail';
            for (final (secret, sameAsMain) in [
              (null, true),
              ('before-secret-xyz', true),
              (secretInValue, false),
              (straddling, false),
              ('after-secret-xyz', true),
            ]) {
              rows.add((
                'Run before-secret-xyz then $credential now-trailer '
                    'then after-secret-xyz',
                [?secret],
                sameAsMain,
              ));
            }
          }
        }
      }
      // Where main parts a secret (a blank line, a comma, a quote), it
      // shows part of it: these differ from main by design.
      rows.addAll([
        ('Run alpha123\n\nbeta456 now', ['alpha123\n\nbeta456'], false),
        (
          'Run password=synth-first,synth-tail now',
          ['synth-first,synth-tail'],
          false,
        ),
        ('Run REDACTED now', ['REDACTED'], true),
        (
          'Reads password="synthetic-known synthetic-tail" files.',
          ['"synthetic-known'],
          false,
        ),
      ]);

      final word = RegExp(r'[A-Za-z0-9_-]{3,}');
      Set<String> words(String text) => {
        for (final match in word.allMatches(text)) match[0]!,
      };
      for (final (text, secrets, sameAsMain) in rows) {
        final main = _mainApprovalSanitizer(text, sensitiveValues: secrets);
        final ours =
            cardOf({'command': text}, secrets: secrets)['summary'] as String?;
        final because = '$text | $secrets';
        // What shows, markers aside.
        final shown = (ours ?? '').replaceAll('[REDACTED]', ' ');
        // What main hid stays hidden.
        final hiddenByMain = words(text)
            .difference(words((main ?? '').replaceAll('[REDACTED]', ' ')));
        for (final hidden in hiddenByMain) {
          check(
            because: '$because: $hidden',
            shown,
          ).not((it) => it.contains(hidden));
        }
        // No part of a configured secret is shown.
        for (final secret in secrets) {
          for (final part in words(secret)) {
            check(
              because: '$because: $part',
              shown,
            ).not((it) => it.contains(part));
          }
        }
        check(because: because, ours ?? '')
          ..not((it) => it.contains('[[REDACTED'))
          ..not((it) => it.contains('REDACTED]]'));
        // Where no secret is in a label's value, it is main's text.
        if (sameAsMain) check(because: because, ours).equals(main);
        // A clarify question's text reads the same.
        final asked = applyHermesRunEventForTest(
          ChatMessage(
            id: 'assistant-1',
            role: 'assistant',
            content: '',
            timestamp: DateTime.utc(2030),
          ),
          HermesDecisionRequested(
            kind: HermesDecisionKind.clarification,
            requestId: 'prm_c1',
            prompt: text,
            raw: {
              'prompt_id': 'prm_c1',
              'execution_generation': 1,
              'question': text,
            },
          ),
          runId: 'runtime-1',
          sensitiveValues: secrets,
        );
        final question = hermesClarifyQuestionsFromPayload(
          asked.metadata![kHermesDecisionMeta] as Map,
        ).singleOrNull;
        if (sameAsMain && ours != null) {
          check(because: because, question?.text).equals(ours);
        }
      }
    });

    // Generated, seeded: secrets made of label words, separators, quotes,
    // brackets and the marker itself, and sets past each budget. Text
    // outside every secret is upper case (a label matches either case, a
    // secret only its own), so a secret's character shows exactly when the
    // output holds more of it than the text outside the secrets does.
    test('shows no character of a configured secret, and nothing where main '
        'showed nothing', () {
      final random = Random(1757);
      const secretParts = [
        'password', 'token', 'secret', 'api_key', 'authorization', 'bearer',
        'access_token', 'cookie', 'redacted', 'syn', 'q7', '=', ':', ',',
        ';', ' ', '\n', '\n\n', '-', '_', '"', "'", '[', ']', '⟨',
        '⟩', '[REDACTED]', //
      ];
      const plainParts = ['RUN', 'NOTES', '/SRV/DEMO', 'MOVE', 'X'];
      const labels = [
        'PASSWORD: ', 'API KEY : ', 'SECRET:', 'AUTHORIZATION: ', 'BEARER ',
        'COOKIE: ', 'ACCESSTOKEN :', 'PASSWORD: "', //
      ];
      String pick(List<String> from) => from[random.nextInt(from.length)];
      String labelled(String value) {
        final label = pick(labels);
        return label.endsWith('"') ? '$label$value X"' : '$label$value';
      }

      final failures = <String, List<String>>{};
      for (var run = 0; run < 3000; run++) {
        final secrets = [
          for (var i = 0, n = 1 + random.nextInt(3); i < n; i++)
            [
              for (var j = 0, m = 1 + random.nextInt(4); j < m; j++)
                pick(secretParts),
            ].join(),
        ];
        // One case in ten has a secret that overlaps itself, repeated.
        final repeated = run % 10 == 5
            ? secretParts[run ~/ 10 % secretParts.length]
            : null;
        if (repeated != null) secrets.add(repeated * 2);
        // One case in ten is also a site's label ending in its host, with a
        // secret that runs into that host.
        final site = run % 10 == 7;
        if (site) secrets.add('zz (TIDES');
        // One case in ten is past a budget: the secret count, one secret's
        // length (the transport then passes that secret alone, its
        // fail-closed sentinel), or their total length.
        final budget = run % 10 == 0 ? run ~/ 10 % 3 : null;
        final configured = [
          ...secrets,
          ...switch (budget) {
            0 => [for (var i = 0; i < kMaxProviderErrorSecrets; i++) 'n$i'],
            1 => ['k' * (kMaxProviderErrorSecretCharacters + 1)],
            2 => [for (var i = 0; i < 9; i++) '$i' * 8000],
            _ => const <String>[],
          },
        ];
        // The run is given what the transport passes: each secret and its
        // trimmed form (the command is trimmed), an oversized one alone.
        final given = budget == 1
            ? [configured.last]
            : [
                for (final secret in configured) ...{secret, secret.trim()},
              ].where((secret) => secret.isNotEmpty).toList();
        final body = [
          for (var i = 0, n = 3 + random.nextInt(6); i < n; i++)
            switch (random.nextInt(6)) {
              0 => pick(plainParts),
              1 => pick(secrets),
              2 => labelled(pick(secrets)),
              3 => labelled(pick(plainParts)),
              4 => '${pick(secrets)}${labelled(pick(plainParts))}',
              _ => '${pick(plainParts)}${pick(secrets)}',
            },
          if (repeated != null) repeated * 7,
        ].join(pick(const [' ', ' \n\n ', '\n']));
        final text = site ? '$body zz (TIDES.EXAMPLE)' : body;

        // A secret's character [shown] shows, if any, with [secrets] the
        // ones the redaction was given.
        String? leaked(String? shown, Iterable<String> secrets) {
          if (shown == null) return null;
          final covered = List<bool>.filled(text.length, false);
          for (final secret in secrets.toSet()) {
            if (secret.isEmpty) continue;
            for (
              var at = text.indexOf(secret);
              at >= 0;
              at = text.indexOf(secret, at + 1)
            ) {
              covered.fillRange(at, at + secret.length, true);
            }
          }
          final outside = <int, int>{};
          for (var index = 0; index < text.length; index++) {
            if (covered[index]) continue;
            outside.update(
              text.codeUnitAt(index),
              (n) => n + 1,
              ifAbsent: () => 1,
            );
          }
          // `Bearer` is written for each Bearer label outside the secrets.
          final bearers = RegExp('bearer', caseSensitive: false)
              .allMatches(text)
              .where((m) => !covered.sublist(m.start, m.end).contains(true))
              .length;
          var rest = shown
              .replaceAll('[REDACTED]', ' ')
              .replaceAll(RegExp('\u27E8U\\+[0-9A-F]+\u27E9'), ' ');
          for (var i = 0; i < bearers; i++) {
            rest = rest.replaceFirst('Bearer', ' ');
          }
          if (bearers > 0) rest = rest.replaceFirst(RegExp(r'B[a-z]*…$'), '');
          final counts = <int, int>{};
          for (final unit in rest.codeUnits) {
            counts.update(unit, (n) => n + 1, ifAbsent: () => 1);
          }
          for (final MapEntry(key: unit, value: n) in counts.entries) {
            // Written by the redaction, never a secret's: a label's colon,
            // whitespace (folded), the cut mark, a made-visible control.
            if (' :\n…'.codeUnits.contains(unit)) continue;
            if (unit >= 0x2400 && unit <= 0x2421) continue;
            if (n > (outside[unit] ?? 0)) return String.fromCharCode(unit);
          }
          return null;
        }

        bool blank(String? shown) =>
            shown == null ||
            shown.replaceAll(RegExp(r'\[REDACTED\]|[\s:…]'), '').isEmpty;
        final because =
            '${jsonEncode(text)} | ${jsonEncode(secrets)} '
            '| budget $budget';
        // A command approval, through the run (ids clear of every secret:
        // an id holding one refuses the whole approval, which shows nothing).
        final payload = {'command': text};
        final main = _mainApprovalSanitizer(text, sensitiveValues: given);
        final ours =
            (applyHermesRunEventForTest(
                      ChatMessage(
                        id: 'assistant-1',
                        role: 'assistant',
                        content: '',
                        timestamp: DateTime.utc(2030),
                      ),
                      HermesApprovalRequested(
                        approvalId: 'SRQ',
                        summary: hermesApprovalSummary(payload),
                        raw: payload,
                      ),
                      runId: 'RT',
                      sensitiveValues: given,
                    ).metadata?[kHermesApprovalMeta]
                    as Map?)?['summary']
                as String?;
        if (leaked(ours, given) case final unit?) {
          (failures['summary shows a secret'] ??= []).add('$unit: $because');
        }
        if (blank(main) && !blank(ours)) {
          (failures['summary shows what main did not'] ??= []).add(because);
        }
        // A folder approval as the desktop makes it, with the connection's
        // secrets as configured: the text is its name and its risk.
        final folder = hermesSandboxApprovalText({
          'kind': 'access',
          'path': text,
          'risk': text,
        }, sensitiveValues: configured)!.text;
        final split = folder.indexOf('\n\n');
        var name = folder.substring(0, split);
        if (name.length > 1 && name.startsWith('"') && name.endsWith('"')) {
          name = name.substring(1, name.length - 1);
        }
        if (leaked(name, configured) ??
                leaked(folder.substring(split), configured)
            case final unit?) {
          (failures['folder approval shows a secret'] ??= []).add(
            '$unit: $because',
          );
        }
        if (budget != null && !blank(folder)) {
          (failures['folder approval shows text past a budget'] ??= []).add(
            because,
          );
        }
        if (site) {
          // The host is the request's own; the label follows it.
          final named = hermesSandboxApprovalText({
            'kind': 'network',
            'host': 'TIDES.EXAMPLE',
            'label': text,
          }, sensitiveValues: configured)!.text;
          var label = named.startsWith('TIDES.EXAMPLE (') && named.endsWith(')')
              ? named.substring(15, named.length - 1)
              : named;
          if (label.length > 1 &&
              label.startsWith('"') &&
              label.endsWith('"')) {
            label = label.substring(1, label.length - 1);
          }
          if (leaked(label, configured) case final unit?) {
            (failures['site approval shows a secret'] ??= []).add(
              '$unit: $because',
            );
          }
        }
      }
      check(
        because: [
          for (final MapEntry(key: kind, value: cases) in failures.entries)
            '$kind: ${cases.length}, first ${cases.first}',
        ].join('\n'),
        failures,
      ).isEmpty();
    });
  });
}

/// Main's approval sanitizer (`_sanitizeHermesApprovalSummary` on main, as
/// of 916a41b904), frozen as the reference the branch's must not hide less
/// than.
String? _mainApprovalSanitizer(
  String raw, {
  required Iterable<String> sensitiveValues,
}) {
  String? sanitize(String text, int maxCharacters) {
    final safe = sanitizeHermesProviderErrorMessage(
      text,
      sensitiveValues: sensitiveValues,
      maxCharacters: maxCharacters,
    );
    return safe == 'Hermes run failed.' || safe == '[REDACTED]' ? null : safe;
  }

  raw = redactCredentialLabels(raw, keepParagraphs: true);
  final split = raw.indexOf('\n\n');
  if (split < 0) return sanitize(raw, kMaxHermesApprovalSummaryCharacters);
  final head =
      sanitize(raw.substring(0, split), kMaxHermesApprovalSummaryCharacters) ??
      '[REDACTED]';
  final room = kMaxHermesApprovalSummaryCharacters - head.runes.length - 2;
  final tail = room <= 0 ? null : sanitize(raw.substring(split + 2), room);
  return tail == null ? head : '$head\n\n$tail';
}

/// The Hermes chat a restored card stands in.
final class _HermesChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(
    Conversation(
      id: 'local:hermes_stored-1',
      title: 'Demo',
      createdAt: DateTime.utc(2030),
      updatedAt: DateTime.utc(2030),
    ),
  );
}
