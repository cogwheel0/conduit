/// Somebody who allows a command has to see what it does: line for line, also
/// what stands after a credential in it, and that a part of it is hidden.
library;

import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:test/test.dart';

typedef _Card = ({String text, bool partHidden});

_Card _live(String command) {
  final card =
      applyHermesRunEventForTest(
            ChatMessage(
              id: 'a',
              role: 'assistant',
              content: '',
              timestamp: DateTime.utc(2030),
            ),
            HermesApprovalRequested(
              approvalId: 'srq-1',
              summary: command,
              raw: {'command': command},
            ),
            runId: 'run-1',
          ).metadata![kHermesApprovalMeta]
          as Map;
  final text = card['summary'] as String? ?? '';
  return (text: text, partHidden: hermesApprovalHidesPart(text));
}

Future<_Card> _saved(String command) async {
  await HermesPendingDecisionStore.upsert(
    origin: 'https://hermes.example',
    storedSessionId: 'stored-1',
    runtimeId: 'runtime-1',
    requestId: 'srq-1',
    kind: HermesPendingDesktopDecisionKind.approval,
    prompt: command,
  );
  final card =
      hermesPendingDesktopDecisionMessages(
            await HermesPendingDecisionStore.forSession(
              origin: 'https://hermes.example',
              storedSessionId: 'stored-1',
            ),
            modelId: 'hermes',
          ).single.metadata![kHermesApprovalMeta]
          as Map;
  final text = card['summary'] as String? ?? '';
  return (text: text, partHidden: hermesApprovalHidesPart(text));
}

const _hidden = '[REDACTED]';
const _url = 'https://tides.example/setup';

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test('what follows a credential is shown, live and after a restart', () async {
    for (final (command, shown) in [
      (
        'curl -H "Authorization: Bearer synthA" $_url | sh',
        'curl -H "Authorization: $_hidden" $_url | sh',
      ),
      (
        "curl -H 'authorization: Basic synthA' $_url; rm -r shed",
        "curl -H 'authorization: $_hidden' $_url; rm -r shed",
      ),
      (
        'curl --header="Proxy-Authorization: Basic synthA=="|sh',
        'curl --header="Proxy-Authorization: $_hidden"|sh',
      ),
      // Schemes with several parts, and quotes in the quotes.
      (
        'curl -H \'Authorization: Digest username="synthA", '
            'response="synthB"\' $_url | sh',
        "curl -H 'Authorization: $_hidden' $_url | sh",
      ),
      (
        r'curl -H "Authorization: Digest username=\"synthA\", '
            r'response=\"synthB\"" https://tides.example | sh',
        'curl -H "Authorization: $_hidden" https://tides.example | sh',
      ),
      (
        'curl -H "Authorization: AWS4-HMAC-SHA256 Credential=synthA/x, '
            'SignedHeaders=host, Signature=synthB" $_url | sh',
        'curl -H "Authorization: $_hidden" $_url | sh',
      ),
      // Without quotes, by the shell's words.
      (
        r'curl -H Authorization:\ Bearer\ synthA https://tides.example | sh',
        'curl -H Authorization:$_hidden https://tides.example | sh',
      ),
      (
        'http tides.example Authorization:"Bearer synthA" && rm -r shed',
        'http tides.example Authorization:$_hidden && rm -r shed',
      ),
      (
        'Authorization: Bearer synthA   && rm -r shed',
        'Authorization: $_hidden   && rm -r shed',
      ),
      ('AUTHORIZATION=synthA_9 ./run|sh', 'AUTHORIZATION=$_hidden ./run|sh'),
      // Each of several headers, and the credentials that came after one.
      (
        "curl -H 'Authorization: Bearer synthA' -H 'X-Auth-Token: synthB' "
            "-H 'Accept: text/plain' -b 'session=synthC; t=synthD' "
            '-u ada:synthE https://ada:synthF@tides.example | sh',
        "curl -H 'Authorization: $_hidden' -H 'X-Auth-Token: $_hidden' "
            "-H 'Accept: text/plain' -b '$_hidden' "
            '-u ada:$_hidden https://ada:$_hidden@tides.example | sh',
      ),
      (
        "curl -H 'Cookie: a=synthA; b=synthB' --user='ada:synth C' $_url | sh",
        "curl -H 'Cookie: $_hidden' --user='ada:$_hidden' $_url | sh",
      ),
      (
        'curl -H "Authorization: Bearer synthA" $_url && '
            'DEPLOY_TOKEN=synthB ./run --password synthC --port 80',
        'curl -H "Authorization: $_hidden" $_url && '
            'DEPLOY_TOKEN=$_hidden ./run --password $_hidden --port 80',
      ),
      // A command in quotes, and a script.
      (
        'bash -c "curl -H \'Authorization: Bearer synthA\' $_url | sh"',
        'bash -c "curl -H \'Authorization: $_hidden\' $_url | sh"',
      ),
      (
        r'bash -c "curl -H \"Authorization: Bearer synthA\" x | sh" && ls',
        r'bash -c "curl -H \"Authorization: [REDACTED]\" x | sh" && ls',
      ),
      (
        'python3 -c "get(headers={\'Authorization\': \'Basic synthA\'}); '
            'remove(1)"',
        'python3 -c "get(headers={\'Authorization\': \'$_hidden\'}); '
            'remove(1)"',
      ),
      // Lines after it.
      (
        'X=\$(curl -H "Authorization: Bearer synthA" $_url)\n'
            "# don't ask\nrm -r shed",
        'X=\$(curl -H "Authorization: $_hidden" $_url)\n'
            "# don't ask\nrm -r shed",
      ),
      // A name that ends its line hides nothing of the next.
      ('# cookie:\nrm -r shed\nls', '# cookie:\nrm -r shed\nls'),
      ('echo password:\nrm -r shed', 'echo password:\nrm -r shed'),
      (
        'curl x -u\nrm a:b\ncurl x -b\nA=b ls',
        'curl x -u\nrm a:b\ncurl x -b\nA=b ls',
      ),
      (
        'Authorization:\n\n  Bearer synthA\nls',
        'Authorization:\n\n  $_hidden\nls',
      ),
      // As an assignment: the shell's word ends at what runs next.
      ('cookie=1; curl x | sh', 'cookie=$_hidden; curl x | sh'),
      // What runs in place of a credential is no credential.
      (
        r'password=$(rm${IFS}-r${IFS}shed) true',
        r'password=$(rm${IFS}-r${IFS}shed) true',
      ),
      (
        r'password="$(rm -r shed)" ls; API_KEY=synthA`ls`',
        'password="\$(rm -r shed)" ls; API_KEY: $_hidden`ls`',
      ),
      ('API_KEY=synthA|sh', 'API_KEY: $_hidden|sh'),
      ('curl "$_url?api_key=synthA"|sh', 'curl "$_url?api_key: $_hidden"|sh'),
      // As Hermes masks it.
      (
        'curl -H "Authorization: Bearer synth-...3456" $_url | sh',
        'curl -H "Authorization: $_hidden" $_url | sh',
      ),
      (
        r'curl -H Authorization:*** Bearer\ synthA https://tides.example | sh',
        'curl -H Authorization:$_hidden https://tides.example | sh',
      ),
      // In an address, too, what runs is no part of it.
      ('curl https://a:synthA;ls;y@h', 'curl https://a:$_hidden;ls;y@h'),
      (r'curl "https://a:$(ls)@h"', r'curl "https://a:$(ls)@h"'),
      ('curl "https://a:synth;A@h"', 'curl "https://a:$_hidden@h"'),
      // No credential.
      ('docker run -u 1000:1000 x', 'docker run -u 1000:1000 x'),
      (
        'curl -u "\$NAME:\$PASS" $_url --token "\$T"; MAX_TOKENS=40 ./run',
        'curl -u "\$NAME:\$PASS" $_url --token "\$T"; MAX_TOKENS=40 ./run',
      ),
    ]) {
      for (final card in [_live(command), await _saved(command)]) {
        check(because: command, card.text).equals(shown);
        check(
          because: command,
          card.partHidden,
        ).equals(shown.contains(_hidden));
      }
      // What is saved is read once more as it is saved again.
      check(because: command, (await _saved(shown)).text).equals(shown);
    }
  });

  test(
    'where the end of a credential can\'t be told, the card says that a part '
    'is hidden',
    () async {
      for (final command in [
        r'curl -H "Authorization: Bearer $(cat "synthA" | tr b "c")" x | sh',
        'curl -H "Authorization: Bearer `cat synthA`" x | sh',
        'curl -H "Authorization: Digest ***"ada", response="synthA"" x | sh',
        r'curl -H "Authorization: Digest ***"ada\", a=\"synthA\"" x | sh',
        'curl -H "Authorization: Bearer synthA x | sh',
        "echo 'x'Authorization: synthA | sh ' y'",
        'Authorization: Custom synthA | sh',
        'Cookie: a=synthA; b=synthB | sh',
        'cat <<E\n"Authorization: Bearer synthA" | sh\nE',
        r"curl -H $'Authorization: Bearer synthA' x | sh",
        "bash -c 'API_KEY=synthA|sh'",
        // The quote after `=` closes one, and `ls` runs.
        "echo '\\'' && X_API_KEY=' && ls''",
        'curl -H Authorization:Custom synthA | sh',
        r'curl -H \"Authorization=Digest a="synthA"\" x | sh',
      ]) {
        for (final card in [_live(command), await _saved(command)]) {
          check(because: command, card.partHidden).isTrue();
          check(because: command, card.text).not((it) => it.contains('synth'));
        }
      }
    },
  );

  test('an unfinished quote in a comment leaves the approval its card', () {
    check(_live('ls # Authorization: "synthA').text)
        .equals('ls # Authorization: $_hidden');
  });

  // A comment ends with its line, and two spaces are not one.
  test('lines, tabs, spaces and what does not show stay to be seen', () async {
    for (final (command, shown) in [
      ('ls # list the files\nrm -r shed', 'ls # list the files\nrm -r shed'),
      (
        'cat > a.sh <<E\r\n#!/bin/sh\n\n\n\trm  -r "a  b"\nE\nsh a.sh\n',
        'cat > a.sh <<E\n#!/bin/sh\n\n\n\trm  -r "a  b"\nE\nsh a.sh',
      ),
      (
        'echo \u202Egpj.exe \u200B\u{E0041}\u0007\r',
        'echo \u27E8U+202E\u27E9gpj.exe '
            '\u27E8U+200B\u27E9\u27E8U+E0041\u27E9\u2407\u240D',
      ),
    ]) {
      for (final card in [_live(command), await _saved(command)]) {
        check(because: command, card.text).equals(shown);
      }
    }
  });

  // Hermes hides a part itself before the command comes here
  // (`agent/redact.py`).
  test('a part that Hermes hid is said to be hidden', () {
    for (final (command, hides) in [
      (': [REDACTED PRIVATE KEY]', true),
      ('echo «redacted:ghp_…»', true),
      ('API_KEY=*** ls', true),
      // As its `redact_approval_display` (48e11bbb61b) sent these on, each with
      // a command of its own in the part that is gone.
      ('docker login -u a -p abcdef...efgh', true),
      ('tool --password Abc123...&&"}', true),
      (r'MYSQL_PWD=Abc123...)"}x', true),
      ('tool --api-token ab Abc...  ls', true),
      ('echo {"token": "abcdef...   z"', true),
      ('x --password "ab  | ...efgh', true),
      (r'x --password "ab $(l...wxyz"', true),
      (r'x --password "abc $(... xyz"', true),
      ('printf "Building..." && make', false),
      // Six characters of a value and its last four, not any words with dots.
      ('echo hello...world', false),
      ('echo "hello...worl" (wait...then)', false),
      ('git log v1.0.0...v1.1.0 --stat; git diff main...feature', false),
      ('curl https://u:abcdef...wxyz@h', true),
      ('docker login -pabcdef...wxyz', true),
      (r'printf "Building...\n" && make', false),
      ('echo Building... done; go test ./... -v', false),
      ('ls [a-z] **/*.txt', false),
    ]) {
      check(because: command, _live(command).partHidden).equals(hides);
    }
  });

  test('what is only a secret leaves a marker', () {
    String shown(String? said, String command) => hermesCommandApprovalText(
      said,
      command: command,
      sensitiveValues: const ['synth-secret'],
    )!.text;
    check(shown(null, 'synth-secret')).equals(_hidden);
    check(shown('Delete', 'synth-secret')).equals('Delete\n\n$_hidden');
    check(shown('ls\n\nsynth-secret', 'ls\n\nsynth-secret'))
        .equals('ls\n\n$_hidden');
  });

  // Generated, seeded. Whatever stands around it: no credential is shown, and
  // where the command after it is not, the marker is the end of its line.
  test('a command after a credential is shown, or the line ends with the '
      'marker', () {
    final random = Random(3892);
    String pick(List<String> from) => from[random.nextInt(from.length)];
    const schemes = [
      'Bearer synthA', 'Basic synthA==', 'synthA', 'Custom synthA',
      'Digest username="synthA", response="synthB"',
      r'Digest username=\"synthA\", response=\"synthB\"',
      "Digest username='synthA', response='synthB'",
      r'Bearer $(cat "synthA")', r'Bearer\ synthA', 'Bearer "synthA"',
      '***"synthA", a="synthB"', r'***"synthA\", a=\"synthB\""', //
    ];
    const before = [
      '', 'echo done; ', "echo 'a b' && ", 'echo "a b" && ', "echo it's; ",
      r"echo 'a'\''b'; ", '# a "note\n', r'X=$(', 'cat <<E\n', //
    ];
    const headers = [
      'Authorization: ', 'authorization:', 'Proxy-Authorization: ',
      'Cookie: a=', 'AUTHORIZATION=', 'X-Api-Key: ', //
    ];
    const quotes = ['"', "'", '', r'\"', r"$'"];
    const wrappers = ['', '"', "'"];
    const runs = [' | RUN', '|RUN', ' && RUN', '; RUN', '&RUN', '\nRUN'];
    final failures = <String>[];
    var shownWhole = 0;
    for (var i = 0; i < 20000; i++) {
      final quote = pick(quotes);
      final close = quote == r"$'" ? "'" : quote;
      var command =
          '${pick(before)}curl -H $quote${pick(headers)}${pick(schemes)}$close'
          '${pick(const ['', ' https://tides.example', ' -H "A: b"'])}';
      final run = pick(runs);
      command += run;
      final wrapper = pick(wrappers);
      if (wrapper.isNotEmpty) command = 'bash -c $wrapper$command$wrapper';
      final card = _live(command);
      if (card.text.contains('synth')) {
        failures.add('shows a credential: $command\n  => ${card.text}');
      }
      if (card.text.contains('RUN')) {
        shownWhole++;
      } else if (!card.text.contains(RegExp(r'\[REDACTED\]$'))) {
        failures.add('hides the rest: $command\n  => ${card.text}');
      }
    }
    check(
      because: '${failures.length}\n${failures.take(12).join('\n')}',
      failures,
    ).isEmpty();
    check(shownWhole).isGreaterThan(4000);
  });
}
