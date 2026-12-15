import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show pendingHermesApprovalOf;
import 'package:conduit_core/features/hermes/models/hermes_approval_cost.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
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
      // Everything else stays as Hermes wrote it.
      check(cost.remainder).equals(
        "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run. "
        'This tool is write-capable (no readOnlyHint=true annotation) and '
        'may modify external state.\n\nArguments:\n  prompt: a teal '
        'lighthouse',
      );
    });

    test('read a spend-limit approval of a trusted server', () {
      final cost = parseHermesApprovalCost([_limitOnly])!;

      check(cost.overLimit).isTrue();
      check(cost.cost).equals('5 credits');
      // The only sentence naming the tool and server stays: without it the
      // card would not say what it approves.
      check(cost.remainder).equals(
        "MCP tool 'render' on server 'mesh-studio' would take this chat "
        'past its spend limit.',
      );
    });

    // The arguments are the tool's input: a sentence there that looks like
    // a price is the user's text, and the opening one is the price.
    test('leave the arguments as they are', () {
      final cost = parseHermesApprovalCost([
        "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run. "
            'Costs about 5 credits. This tool is write-capable.\n\n'
            'Arguments:\n  caption: Costs about 10 credits. Costs about '
            '10 credits.',
      ])!;

      check(cost.cost).equals('5 credits');
      check(cost.remainder).equals(
        "MCP tool 'render' on UNTRUSTED server 'mesh-studio' wants to run. "
        'This tool is write-capable.\n\nArguments:\n  caption: Costs about '
        '10 credits. Costs about 10 credits.',
      );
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
        "Costs 2-1,250.5 credits (per image). This chat has used about 1 "
        "credit on 'mesh-studio'.",
      ])!;
      check(range.cost).equals('2–1,250.5 credits');
      check(range.approximate).isFalse();
      check(range.note).equals('per image');
      check(range.spent).equals('1 credit');
      check(range.limit).isNull();
      check(range.overLimit).isFalse();

      final fresh = parseHermesApprovalCost([
        "Costs about 1 credit. Spend limit for this chat on 'mesh-studio': "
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

  test('a REST approval keeps the price its command states', () {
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
    check(approval['summary'])
        .equals("Server 'mesh-studio' is configured 'trust: untrusted'.");
    final cost = HermesApprovalCost.fromJson(approval['cost'])!;
    check(cost.cost).equals('5 credits');
    check(cost.overLimit).isTrue();
  });

  // A sandbox asks for a folder (`kind: access`) or a site (`kind: network`)
  // with no command (Hermes 0.23.4's contract): the card was empty.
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
        (
          // Upstream's labels name the host themselves.
          {
            'kind': 'network',
            'host': 'tides.example',
            'label': 'Demo Tides (tides.example)',
          },
          'Demo Tides (tides.example)',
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
          hermesSandboxApprovalSummary(payload, sensitiveValues: const []) ??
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
      final container = ProviderContainer();
      addTearDown(container.dispose);
      for (final (payload, kind, access, summary) in [
        (
          {
            'kind': 'access',
            'path': '/srv/demo  notes',
            'access': 'read_write',
            'risk': 'Hermes could change these files.',
            'choices': ['once', 'session', 'always', 'deny'],
          },
          'access',
          'read_write',
          '/srv/demo  notes\n\nHermes could change these files.',
        ),
        (
          {
            'command': 'rm -r shed/old',
            'choices': ['once', 'session', 'always', 'deny'],
          },
          null,
          null,
          'rm -r shed/old',
        ),
      ]) {
        await HermesPendingDecisionStore.upsert(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
          runtimeId: 'runtime-1',
          requestId: 'srq-$kind',
          kind: HermesPendingDesktopDecisionKind.approval,
          prompt:
              hermesSandboxApprovalSummary(
                payload,
                sensitiveValues: const [],
              ) ??
              hermesApprovalSummary(payload),
          choices: payload['choices'] as List,
          approval: hermesApprovalTarget(payload),
        );
        final saved = await HermesPendingDecisionStore.forSession(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
        );
        final message = hermesPendingDesktopDecisionMessages([
          saved.singleWhere((record) => record.requestId == 'srq-$kind'),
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

    // The card names what is approved: a name it folded or trimmed could
    // be another folder.
    test('is shown by its exact name, with what does not show made '
        'visible', () {
      for (final (name, shown) in [
        ('/srv/demo  notes', '/srv/demo  notes'),
        ('/srv/demo\tnotes\nold', '/srv/demo\u2409notes\u240Aold'),
        ('/srv/demo ', '"/srv/demo "'),
        ('Demo\u2003Tides', 'Demo\u27E8U+2003\u27E9Tides'),
        ('/srv/tok-7f3/notes', '/srv/[REDACTED]/notes'),
        ('C:\\docs', 'C:\\docs'),
      ]) {
        check(
          because: name,
          hermesApprovalSubjectText(name, sensitiveValues: const ['tok-7f3']),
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
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final pending = pendingHermesApprovalOf(
        container,
        message.copyWith(
          metadata: {
            ...message.metadata!,
            'transport': kHermesTransport,
            'restoredDesktopDecision': true,
            kHermesApprovalMeta: {...approval, 'storedSessionId': 'stored-1'},
          },
        ),
      )!;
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

    test("redacts a credential in a folder approval's risk line", () {
      final card = cardOf({
        'kind': 'access',
        'path': '/srv/demo-notes',
        'risk': 'Reads password=synthetic-unknown-credential from the folder.',
      });
      check(card['summary'] as String)
        ..startsWith('/srv/demo-notes')
        ..not((it) => it.contains('synthetic-unknown-credential'));
    });

    // The contract's `kind` selects the card (server_requests.py), as
    // Hermes Desktop's card does: a folder approval it stays. Its command is
    // neither dropped nor shown as sent.
    test('shows a command a folder approval also carries, sanitized', () {
      final card = cardOf(
        {
          'kind': 'access',
          'path': '/srv/demo-notes',
          'command': 'echo tok-SYNTHETIC1234',
          'risk': 'Hermes could change these files.',
        },
        secrets: const ['tok-SYNTHETIC1234'],
      );
      check(card['approvalKind']).equals('access');
      check(card['summary'] as String)
        ..startsWith('/srv/demo-notes\n\n')
        ..contains('echo [REDACTED]')
        ..not((it) => it.contains('tok-SYNTHETIC1234'));
    });

    // Every Cc, Cf, Cs, Zl, Zp and Zs other than a space is made visible:
    // a sample of each, the bidi overrides and isolates first.
    test('makes every invisible, bidi and control character in a name '
        'visible, and bounds it after redaction and expansion', () {
      String shown(String name, [List<String> secrets = const []]) =>
          hermesApprovalSubjectText(name, sensitiveValues: secrets);
      for (final (rune, visible) in [
        (0x202A, '\u27E8U+202A\u27E9'), // LRE
        (0x202E, '\u27E8U+202E\u27E9'), // RLO
        (0x2066, '\u27E8U+2066\u27E9'), // LRI
        (0x2069, '\u27E8U+2069\u27E9'), // PDI
        (0x061C, '\u27E8U+061C\u27E9'), // Arabic letter mark (Cf)
        (0x200B, '\u27E8U+200B\u27E9'), // zero width space (Cf)
        (0x00AD, '\u27E8U+00AD\u27E9'), // soft hyphen (Cf)
        (0xE0041, '\u27E8U+E0041\u27E9'), // tag letter (Cf)
        (0x0085, '\u27E8U+0085\u27E9'), // next line (Cc, C1)
        (0x0009, '\u2409'), // tab (Cc, C0)
        (0x007F, '\u2421'), // delete (Cc)
        (0x00A0, '\u27E8U+00A0\u27E9'), // no-break space (Zs)
        (0x3000, '\u27E8U+3000\u27E9'), // ideographic space (Zs)
        (0x2028, '\u27E8U+2028\u27E9'), // line separator (Zl)
        (0x2029, '\u27E8U+2029\u27E9'), // paragraph separator (Zp)
      ]) {
        check(
          because: rune.toRadixString(16),
          shown('/srv/a${String.fromCharCode(rune)}b'),
        ).equals('/srv/a${visible}b');
      }

      // Expanded past the bound: cut on a whole character, never inside a
      // marker, and marked.
      final wide = shown('/srv/${'\u2003' * 70}notes');
      check(wide.runes.length).isLessOrEqual(241);
      check(wide).endsWith('\u27E9…');
      // A secret is redacted whole before the name is cut.
      final long = shown('/srv/${'a' * 245}tok-SYNTHETIC1234', const [
        'tok-SYNTHETIC1234',
      ]);
      check(long).not((it) => it.contains('tok-SY'));
      check(long).endsWith('…');
    });

    test('saves for a restart the text it shows live, within the stored '
        'bound', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      for (final (path, secrets) in [
        ('/srv/${'\u2003' * 70}notes', const <String>[]),
        ('/srv/${'abcx' * 60}', const ['abc']),
      ]) {
        final payload = {
          'kind': 'access',
          'path': path,
          'access': 'read',
          'risk': 'Hermes could read these files.',
        };
        final live = hermesSandboxApprovalSummary(
          payload,
          sensitiveValues: secrets,
        )!;
        check(live.runes.length).isLessOrEqual(512);
        await HermesPendingDecisionStore.upsert(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
          runtimeId: 'runtime-1',
          requestId: 'srq-bound',
          kind: HermesPendingDesktopDecisionKind.approval,
          prompt: live,
          sensitiveValues: secrets,
          approval: hermesApprovalTarget(payload),
        );
        final saved = await HermesPendingDecisionStore.forSession(
          origin: 'https://hermes.example',
          storedSessionId: 'stored-1',
        );
        check(because: path, saved.single.prompt).equals(live);
      }
    });
  });
}
