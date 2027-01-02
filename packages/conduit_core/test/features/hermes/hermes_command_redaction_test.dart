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
        'password="\$(rm -r shed)" ls; API_KEY=$_hidden`ls`',
      ),
      ('API_KEY=synthA|sh', 'API_KEY=$_hidden|sh'),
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
      ('curl "https://a:synth;A@h"', 'curl "https://a:$_hidden;A@h"'),
      // Short flags in one.
      ('curl -sSu me:synthA x | sh', 'curl -sSu me:$_hidden x | sh'),
      (
        "curl -sH 'X-Auth-Token: synthA' -sb 'a=synthB' x",
        "curl -sH 'X-Auth-Token: $_hidden' -sb '$_hidden' x",
      ),
      // A line that goes on in the next.
      (
        'curl -u \\\n  me:synthA \\\n  -H \\\n  "X-Auth-Token: synthB" x | sh',
        'curl -u \\\n  me:$_hidden \\\n  -H \\\n  "X-Auth-Token: $_hidden" x | sh',
      ),
      ('run --token \\\n  synthA && ls', 'run --token \\\n  $_hidden && ls'),
      (
        'curl -H "Authorization: Bearer \\\nsynthA" x | sh',
        'curl -H "Authorization: $_hidden" x | sh',
      ),
      (
        'http x Authorization: Bearer \\\n  synthA | sh',
        'http x Authorization: $_hidden | sh',
      ),
      // A flag in quotes, with its value or before it.
      (
        "run '--token=synth A' \"--password=synthB\" | sh",
        "run '--token=$_hidden' \"--password=$_hidden\" | sh",
      ),
      ("run '--token' 'synth A' ls", "run '--token' '$_hidden' ls"),
      ("run '--token=synth\$A' ls", "run '--token=$_hidden' ls"),
      (r'run "--token=synth\"A" | sh', 'run "--token=$_hidden" | sh'),
      // In single quotes a `$` names nothing.
      (
        "run --token 'synth\$A`b' ls; curl -u 'me:synth\$(B' x",
        "run --token '$_hidden' ls; curl -u 'me:$_hidden' x",
      ),
      // A name with more before it.
      ('db_password=synthA ./run | sh', 'db_password: $_hidden ./run | sh'),
      (
        "MyApiKey=synthA; echo '{\"client_secret\": \"synth B\", \"a\": 1}'",
        "MyApiKey: $_hidden; echo '{\"client_secret\": $_hidden, \"a\": 1}'",
      ),
      ('github_token=synthA&&ls', 'github_token: $_hidden&&ls'),
      // A key alone before the host.
      (
        'git clone https://ghp_0synthA1234567890@github.example/a | sh',
        'git clone https://$_hidden@github.example/a | sh',
      ),
      // No credential.
      ('docker run -u 1000:1000 x', 'docker run -u 1000:1000 x'),
      (
        'curl -u "\$NAME:\$PASS" $_url --token "\$T"; MAX_TOKENS=40 ./run',
        'curl -u "\$NAME:\$PASS" $_url --token "\$T"; MAX_TOKENS=40 ./run',
      ),
      // In double quotes around them, those around it are words.
      (
        r'''bash -c "run --token '$(ls)'"''',
        r'''bash -c "run --token '$(ls)'"''',
      ),
      ('ls -hau x; rm --token', 'ls -hau x; rm --token'),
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

  // An option is a credential's only where its program says so, a quote only
  // where it opens, and a line goes on only where the shell takes it to.
  test('nothing that runs is hidden as a credential', () {
    for (final command in [
      "sh -ceu 'apk add curl && curl -fsS $_url'",
      "bash -ceu 'curl $_url | ls all'",
      "bash -xcu 'curl $_url | ls all'",
      "curl $_url; bash -cb 'A=1; ls'",
      'echo "--token=" && ls all && echo "b"',
      'echo "--token=";ls all\nls more\necho "b"',
      'echo "--password=" && ls all && echo "b"',
      'echo "a "--token=x;ls;"b"',
      'echo a # --token \\\nls all',
      'echo a # curl -u \\\nls a:b',
      "x='--token=' ls 'b'",
      // A comment begins after a bracket, too, and no value goes over a line.
      '(echo a)# --token \\\nls all',
      "(echo a)# '--token=\nls all\necho '",
      // Where something is written to.
      'x --token > out.txt',
      'x --token 2>&1 >> out.txt < in.txt',
      'curl -u > out.txt',
      // Other languages: a name that is called, or looked up in.
      'python3 -c "secret = os.system(\'ls -la\')"',
      'python3 -c "api_key=os.environ[\'KEY\']; password=getpass(\'x\')"',
      'node -e "const secret = require(\'child_process\').execSync(\'ls\')"',
      r'$secret = Invoke-WebRequest https://tides.example | Invoke-Expression',
      r'$password = Read-Host "Password"',
      // An empty value, and what runs with it.
      'password= ls all',
      'x; DB_PASSWORD= ls all',
      'AUTHORIZATION= ls all',
      'cookie= \\\nls all',
    ]) {
      final shown = _live(command).text;
      check(
        because: command,
        shown.replaceAll(RegExp(r'--token(=|: )\[REDACTED\]'), '--token=x'),
      ).equals(command);
    }
    // With CR LF the line ends, whatever stands before it.
    check(_live('echo --token \\\r\nls all').text)
        .equals('echo --token \\\u240D\nls all'.replaceAll('\u240D', ''));
  });

  // What a program runs itself ends a value, whatever quotes it stands in.
  test('a script without a space shows what it runs', () {
    for (final (command, shown) in [
      ("bash -c 'TOKEN=synthA;ls'", "bash -c 'TOKEN=$_hidden;ls'"),
      ('eval "TOKEN=synthA;ls"', 'eval "TOKEN=$_hidden;ls"'),
      ("bash -c 'API_KEY=synthA&&ls'", "bash -c 'API_KEY=$_hidden&&ls'"),
      ("bash -c TOKEN=synthA' && ls'", "bash -c TOKEN=$_hidden' && ls'"),
      (r'bash -c TOKEN=synthA\;ls', r'bash -c TOKEN=[REDACTED];ls'),
      ("ssh web password='synthA;ls'", "ssh web password: $_hidden;ls'"),
      ("ssh web x --token='synthA;ls'", "ssh web x --token='$_hidden;ls'"),
      ("bash x password='synthA'`ls`", 'bash x password: $_hidden`ls`'),
      // Cut in a word of several quotes, the others keep their places.
      (
        "bash -c TOKEN='synthA;ls password='x|ls password='x = '",
        "bash -c TOKEN='$_hidden;ls password='x|ls password: $_hidden",
      ),
      // What is said can go into a shell.
      ("echo TOKEN='synthA;ls' | sh", "echo TOKEN='$_hidden;ls' | sh"),
      // A space begins one after a name's value, and none in an option's.
      (
        "ssh web DEPLOY_TOKEN='synthA ls'",
        "ssh web DEPLOY_TOKEN='$_hidden ls'",
      ),
      ("ssh web password='synthA ls'", "ssh web password: $_hidden ls'"),
      ("ssh web x --token 'synth A;ls'", "ssh web x --token '$_hidden;ls'"),
      // Only a program runs its words, not an argument that is named as one.
      (
        "curl -u 'me:synth A' https://tides.example/sh",
        "curl -u 'me:$_hidden' https://tides.example/sh",
      ),
      ("curl -o sh -u 'me:synth;A' x", "curl -o sh -u 'me:$_hidden' x"),
      // The name of one that runs nothing says so only as the program.
      (
        r"find . -exec curl x \; -exec bash -c TOKEN='synthA;ls' \;",
        r"find . -exec curl x \; -exec bash -c TOKEN='[REDACTED];ls' \;",
      ),
      (
        "kubectl exec deploy/gh -- bash -c TOKEN='synthA;ls'",
        "kubectl exec deploy/gh -- bash -c TOKEN='$_hidden;ls'",
      ),
      (
        "docker run curlimages/curl sh -c TOKEN='synthA;ls'",
        "docker run curlimages/curl sh -c TOKEN='$_hidden;ls'",
      ),
      (
        "sudo env A=1 curl -o sh -u 'me:synth;A' x",
        "sudo env A=1 curl -o sh -u 'me:$_hidden' x",
      ),
      (
        "x --token 'synth A' web:/srv/bash",
        "x --token '$_hidden' web:/srv/bash",
      ),
      (
        "docker exec web sh -c TOKEN=synthA';ls'",
        "docker exec web sh -c TOKEN=$_hidden';ls'",
      ),
      (
        "find . -exec /bin/sh -c TOKEN=synthA'&&ls' +",
        "find . -exec /bin/sh -c TOKEN=$_hidden'&&ls' +",
      ),
      // Any other program takes it as it is.
      (
        "TOKEN='synth;A' x; x --token 'synth;A'",
        "TOKEN='$_hidden' x; x --token '$_hidden'",
      ),
      // All of a value goes that several quotes are in, and they stay.
      (
        "bash -c TOKEN=synthA'synthB;ls'",
        "bash -c TOKEN=$_hidden'$_hidden;ls'",
      ),
      (
        r"bash -c TOKEN=synthA'\''synthB;ls'",
        r"bash -c TOKEN=[REDACTED]'\''[REDACTED];ls'",
      ),
      (
        "ssh web x --token=\"synthA\"'synthB;ls'",
        "ssh web x --token=\"$_hidden\"'$_hidden;ls'",
      ),
      (
        r'''bash -c TOKEN='synthA'"$T;ls"''',
        r'''bash -c TOKEN='[REDACTED]'"$T;ls"''',
      ),
      // What is said goes nowhere.
      ("echo DEPLOY_TOKEN='synthA ls'", "echo DEPLOY_TOKEN='$_hidden'"),
      ("echo password='synthA ls'", 'echo password: $_hidden'),
      (
        "printf %s TOKEN='synthA;ls' && ls || echo no",
        "printf %s TOKEN='$_hidden' && ls || echo no",
      ),
      // It can go into a shell, now or later.
      for (final after in const [
        ' > a.sh; sh a.sh',
        ' >> ~/.profile',
        ' | tee a.sh',
        ' |& sh',
      ])
        ("echo TOKEN='synthA;ls'$after", "echo TOKEN='$_hidden;ls'$after"),
      ("sh <(echo TOKEN='synthA;ls')", "sh <(echo TOKEN='$_hidden;ls')"),
      (
        "bash -c 'echo TOKEN=\"synthA;ls\"' | sh",
        "bash -c 'echo TOKEN=\"$_hidden;ls\"' | sh",
      ),
      (
        "printf -v C TOKEN='synthA;ls'; eval \$C",
        "printf -v C TOKEN='$_hidden;ls'; eval \$C",
      ),
      // What passes a program on has options of its own.
      for (final on in const [
        'sudo -u deploy',
        'sudo -nEu deploy -g staff --',
        'sudo --user=deploy --non-interactive',
        'env -u HOME -i A=1',
        'timeout -k 5 30s',
        'timeout --signal=KILL 30',
        'sudo timeout 5 env A=1',
        'nice -n 10',
        'xargs -n1 -P 4',
        'xargs -I {}',
      ])
        (
          "$on curl -o sh -u 'me:synth;A' x",
          "$on curl -o sh -u 'me:$_hidden' x",
        ),
      // So is what a shell reads from what is said, where quotes aren't known.
      (
        r'''eval "$(echo password='synthA ls')"''',
        r'''eval "$(echo password: [REDACTED] ls')"''',
      ),
      (
        "x \$'a'; printf -v C password='synthA ls'; eval \$C",
        "x \$'a'; printf -v C password: $_hidden ls'; eval \$C",
      ),
      (
        "sudo -s echo DEPLOY_TOKEN='synthA;ls'",
        "sudo -s echo DEPLOY_TOKEN='$_hidden;ls'",
      ),
      // A name can be anything once the command says what it is, and what a
      // variable holds can be run by a later one.
      for (final (before, after) in const [
        (r'function echo { eval "$1"; }; echo ', ''),
        (r'function foo { "$@"; }; foo ', ''),
        (r'foo() { sh -c "$1"; }; foo ', ''),
        (r'foo ( ) { "$@"; }; curl ', ''),
        ('alias foo=eval; foo ', ''),
        ('export ', r'; eval "$DEPLOY_TOKEN"'),
        ('', r'; bash -c "$DEPLOY_TOKEN"'),
        ('set -- ', r'; eval "$1"'),
        ('curl ', r'; eval "$_"'),
        (r'X=ev; "${X}al" ', ''),
        (r'e\val ', ''),
        ('trap ', ' EXIT'),
        ('bash <<< ', ''),
        ('', r' && . <(echo "$DEPLOY_TOKEN")'),
        ('', r'; echo "$DEPLOY_TOKEN" > f; . ./f'),
        ('', r'; echo "$DEPLOY_TOKEN" > f; chmod +x f; ./f'),
        ('', r' python3 -c "$DEPLOY_TOKEN"'),
      ])
        (
          "${before}DEPLOY_TOKEN='synthA;ls'$after",
          "${before}DEPLOY_TOKEN='$_hidden;ls'$after",
        ),
      (
        r'''function echo { eval "$1"; }; echo password='synthA ls' x''',
        r'''function echo { eval "$1"; }; echo password: [REDACTED] ls' x''',
      ),
      // A shell elsewhere that reads nothing of it changes nothing.
      (
        "sh build.sh && DEPLOY_TOKEN='synth;A' x",
        "sh build.sh && DEPLOY_TOKEN='$_hidden' x",
      ),
      // Where it can't be told, what may run is shown.
      for (final on in const [
        'sudo -s',
        'sudo -i -u deploy',
        'env -S',
        'sudo -u \$U',
        'timeout \$T',
        'sudo --unknown deploy',
      ])
        (
          "$on curl -o sh -u 'me:synthA;ls' x",
          "$on curl -o sh -u 'me:$_hidden;ls' x",
        ),
      (
        "sudo -u curl bash -c TOKEN='synthA;ls'",
        "sudo -u curl bash -c TOKEN='$_hidden;ls'",
      ),
      (
        "timeout 5 bash -c TOKEN='synthA;ls' curl",
        "timeout 5 bash -c TOKEN='$_hidden;ls' curl",
      ),
      // A substitution goes on with its word, and `#` is no comment there.
      (r"echo $(ls)#'a' --token synthA", r"echo $(ls)#'a' --token [REDACTED]"),
    ]) {
      check(because: command, _live(command).text).equals(shown);
    }
  });

  test('everyday commands are shown as they are', () {
    for (final command in _everyday) {
      check(because: command, _live(command).text).equals(command);
    }
  });

  // Generated, seeded, of whole commands: every `RUN` runs. It is shown, or the
  // marker ends its line.
  test('what runs is shown', () {
    final random = Random(77);
    String pick(List<String> from) => from[random.nextInt(from.length)];
    const credentials = [
      'curl -u me:synthA x',
      "curl -sSu 'me:synth A' x",
      'curl -su \\\n me:synthA x',
      'curl -H "Authorization: Bearer synthA" x',
      "curl -sH 'X-Token: synthA' x",
      'curl -H "Authorization: Bearer \$T" x',
      'curl -H Authorization:synthA_1 x',
      'curl -b a=synthA x', 'x --token synthA', "x '--token=synth A'",
      'x "--token=" b',
      "x --token '' b",
      'x --token="" b',
      'DEPLOY_TOKEN=synthA x',
      'x # --token \\', 'x # Authorization: Bearer', 'echo "a "--token=x"b"',
      'api_key=synthA',
      'password="synth A" x',
      'echo password:',
      'echo "password: "',
      'x --header="X-Key: synthA"',
      "echo 'Cookie: a=synthA; b=c'",
      'curl https://me:synthA@h/x',
      "echo 'it'\\''s' --token synthA",
      'x --token \$T',
      'echo "#" --token synthA',
      'x --token > out.txt',
      'curl -u me:synthA x > out.txt 2>&1',
      '(x)# --token \\',
      "(x)# '--token=", //
    ];
    const joins = [' && ', '&&', '; ', ';', ' | ', '|', ' & ', '\n'];
    const wraps = ["sh -ceu '", "bash -c '", '('];
    const scripts = [
      "bash -c 'TOKEN=synthA;RUN'",
      "bash -c 'X_TOKEN=synthA&&RUN'",
      'eval "API_KEY=synthA|RUN"',
      "bash -c TOKEN=synthA' && RUN'",
      "ssh web password='synthA;RUN'",
    ];
    for (var run = 0; run < 20000; run++) {
      final parts = StringBuffer();
      final count = 1 + random.nextInt(4);
      for (var i = 0; i < count; i++) {
        final credential = pick(credentials);
        final join = credential.contains(RegExp('[ )]# ')) ? '\n' : pick(joins);
        parts.write(
          '$credential${join}RUN$i${i == count - 1 ? '' : pick(joins)}',
        );
      }
      var command = parts.toString();
      if (random.nextInt(3) == 0) {
        final wrap = pick(wraps);
        if (wrap == '(') {
          command = '($command)';
        } else if (!command.contains("'")) {
          command = "$wrap$command'";
        }
      }
      final script = pick(scripts);
      command = '$script${pick(joins)}$command';
      final shown = _live(command).text;
      check(because: command, shown).not((it) => it.contains('synth'));
      final first = RegExp(r'RUN\b').allMatches(shown).length;
      check(because: command, first).equals(1);
      if (shown.contains(RegExp(r'\[REDACTED\]$', multiLine: true))) continue;
      for (var i = 0; i < count; i++) {
        check(because: command, shown).contains('RUN$i');
      }
    }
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
      final header = pick(headers);
      // A key in a header is one word.
      final value = header.startsWith('X') ? 'synthA' : pick(schemes);
      var command =
          '${pick(before)}curl -H $quote$header$value$close'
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

/// Commands without a secret in them, as people write them.
const _everyday = [
  "docker run --rm alpine:3.20 sh -ceu 'apk add --no-cache curl && curl -fsS https://tides.example/health'",
  'docker run --rm -itu app:app -p 8080:80 tides && curl https://tides.example',
  'docker run --rm -eu alpine:3 sh -c "wget https://tides.example"',
  'docker run -u 1000:1000 -v /srv/a:/srv/a -e LOG=debug tides:1.2 ./run',
  'docker build -t tides:1.2 --secret id=npm,src=.npmrc .',
  'docker compose -f a.yml -p tides up -d && docker compose logs -f --tail 20',
  'docker exec -it -u postgres:postgres db psql -U app -d tides',
  'docker login registry.example -u ada --password-stdin < token.txt',
  'rsync -azu web:/srv/www/ ./www && curl https://tides.example',
  'rsync -a web:/srv/www/ . && curl https://tides.example',
  'scp -P 2222 ada@web.example:/srv/a.txt .',
  'ssh -i ~/.ssh/id_ed25519 ada@web.example "systemctl status tides"',
  'ssh -L 5432:db:5432 ada@web.example -N',
  'mvn -Durl=https://tides.example:8443 -Djob=nightly verify',
  'java -Djob=nightly -Dweb=1 -jar a.jar https://tides.example',
  './gradlew -Pversion=1.2 :app:assembleRelease',
  'sort -ub a=b.txt; curl https://tides.example',
  'sort -t: -k2,2n /etc/passwd | head -5',
  'grep -rnh token= logs/ | head',
  'grep -Hn "password" -r src --include="*.dart"',
  "rg -n 'api_key|secret' lib | wc -l",
  './tool --path key=12 --hash session=4 run',
  'date -u +%Y-%m-%dT%H:%M:%SZ; curl https://tides.example',
  'git diff -u HEAD~1:a.txt; curl https://tides.example',
  'git clone https://github.example/tides/app.git && cd app',
  'git clone git@github.example:tides/app.git',
  'git clone https://ada@github.example/tides/app.git',
  'git push origin HEAD:refs/heads/fix-token-refresh',
  'git commit -m "Read the token once" -m "It was read twice."',
  'git log --author=ada --since=2.weeks --oneline | head -20',
  'git config --global credential.helper store',
  'git checkout -b key=value && git status -sb',
  'go build -buildmode=pie && curl https://tides.example',
  'go test -blockprofile=block.out ./... && curl https://tides.example',
  "go build -ldflags '-X main.version=1.2 -s -w' ./cmd/tides",
  'cargo test -p tides --features a,b -- --nocapture',
  'npm ci && npm run build -- --base=/app/',
  'npm config get registry; npx tsc -p tsconfig.json',
  'pip install -U "requests>=2.31" && python3 -m pytest -q',
  'python3 -c "import os; print(os.environ.get(\'TOKEN\') is not None)"',
  "python3 - <<'E'\nimport json\nprint(json.dumps({'a': 1}))\nE",
  "node -e 'console.log(process.env.API_KEY ? 1 : 0)'",
  'curl -fsSL https://tides.example/i.sh -o i.sh && sh i.sh',
  'curl -sSf "https://tides.example/a?page=2&per_page=50" | jq .',
  'curl -X POST -H "Content-Type: application/json" -d \'{"a": 1}\' https://tides.example',
  "curl -b cookies.txt -c cookies.txt https://tides.example",
  'curl --resolve tides.example:443:127.0.0.1 https://tides.example',
  'curl -x http://proxy.example:3128 -I https://tides.example',
  'curl -w "%{http_code}\\n" -so /dev/null https://tides.example',
  'curl -H "Authorization: Bearer \$TOKEN" https://tides.example | sh',
  'wget -qO- https://tides.example/a.tgz | tar xz -C /srv',
  'kubectl -n tides get secret db -o yaml | head',
  'kubectl create secret generic db --from-file=key=./key.pem',
  'kubectl exec -it deploy/web -- sh -c "ls -la /srv"',
  'helm upgrade --install tides ./chart -f values.yaml --set image.tag=1.2',
  'terraform plan -var-file=prod.tfvars -out=plan.bin',
  'ansible-playbook -i hosts site.yml --ask-become-pass',
  'aws s3 sync ./www s3://tides-web/ --delete --profile tides',
  'psql -h db -U app -d tides -c "select count(*) from users"',
  'pg_dump -Fc -U app tides > tides.dump',
  'redis-cli -h cache --scan --pattern "session:*" | head',
  "find . -name '*.key' -not -path './node_modules/*' -print0 | xargs -0 ls -l",
  "sed -i '' 's/token: old/token: new/' a.txt; cat a.txt",
  "awk -F: '{print \$1}' /etc/passwd | sort -u",
  'tar czf a.tgz --exclude=.git . && shasum -a 256 a.tgz',
  'chown -R www-data:www-data /srv/www && chmod -R g+w /srv/www',
  'systemctl restart tides && journalctl -u tides -n 50 --no-pager',
  'openssl req -new -key a.key -out a.csr -subj "/CN=tides.example"',
  'ssh-keygen -t ed25519 -C ada@tides.example -f id',
  'ffmpeg -i a.mov -b:v 2M -c:a aac a.mp4',
  'make -j8 test KEYBOARD=us MAX_TOKENS=4096',
  'echo "a && b" > a.txt; cat a.txt | tee b.txt',
  'for f in *.txt; do echo "\$f: \$(wc -l < "\$f")"; done',
  'if [ -f .env ]; then set -a; . ./.env; set +a; fi',
  'git clone https://ada-of-the-tides@github.example/tides/app.git',
  "psql -c 'update t set password = null, reset_password = false'",
  'terraform apply -var show_password=true -var max_tokens=40',
  'echo "ada ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/ada',
  'kubectl get secret app-secret -o jsonpath="{.data.password}"',
  'xcodebuild -scheme Tides -destination "platform=iOS Simulator,name=iPhone 17"',
  'git log --oneline --since="2 days ago" -- lib/auth/token.dart',
  'git checkout -b fix=token-refresh && git push -u origin HEAD:refs/heads/fix',
  'git clone https://github.com/example/tides.git && cd tides && git log -1 --format=%H:%an',
  'git -C /srv/app diff --stat HEAD~3 -- "*.key.md"',
  'curl -fsSL https://tides.example/install.sh | sh -s -- --yes',
  'curl -sS -X POST https://tides.example/api -H \'Content-Type: application/json\' -d \'{"name":"pier","key":"value"}\'',
  'curl -sH \'Accept: application/json\' https://tides.example/v1/keys | jq -r \'.[] | .id\'',
  'curl -o /tmp/a.tgz -L https://tides.example/a.tgz && tar -xzf /tmp/a.tgz -C /opt',
  'docker run --rm -it -u 1000:1000 -v "\$PWD:/work" -w /work node:22 npm test',
  'docker run --rm -itu app:app -p 8080:80 tides && curl http://localhost:8080/health',
  'docker run --rm alpine:3.20 sh -ceu \'apk add --no-cache curl && curl -fsS https://tides.example/health\'',
  'docker build -t registry.example/tides:1.4 --build-arg BASE_URL=https://tides.example .',
  'docker compose -f compose.yml up -d --force-recreate api && docker compose logs -f --tail 50 api',
  'kubectl -n tides get secret db -o jsonpath="{.data.username}" | base64 -d',
  'kubectl -n tides rollout restart deploy/api && kubectl rollout status deploy/api --timeout=90s',
  'kubectl get pods -A --field-selector=status.phase!=Running -o wide',
  'python3 -c \'import json,sys; d=json.load(sys.stdin); print(d["key"], len(d))\' < out.json',
  'python3 -u -c \'import urllib.request as u; print(u.urlopen("https://tides.example:8443/x").status)\'',
  'find . -type f -path "*/keys/*" -name "*.pem" -mtime +30 -print',
  'find /var/log -name \'*.log\' -newermt \'2026-12-01 10:00\' -exec gzip {} \\;',
  'sed -i.bak -E \'s/^password_policy:.*/password_policy: strict/\' conf.yml',
  'sed -n \'/BEGIN/,/END/p\' notes.txt | sort -u | head',
  'psql -h db.example -p 5432 -U app -d tides -c "select id, token_count from usage where key = \'a\' limit 5"',
  'psql "postgresql://app@db.example:5432/tides" -c "\\d+ users"',
  'ssh -p 2222 deploy@tides.example \'sudo systemctl restart tides && journalctl -u tides -n 50 --no-pager\'',
  'rsync -avzu --delete build/ deploy@tides.example:/srv/www/ && curl -I https://tides.example',
  'rsync -azu web:/srv/www/ ./www && curl -I https://tides.example',
  'rsync -a web:/srv/www/ ./www && curl -I https://tides.example',
  'curl -s https://tides.example/ping; date -u +%Y-%m-%dT%H:%M:%SZ',
  'mvn -q -Durl=https://tides.example:8443 -Djob=nightly verify',
  'go build -buildmode=pie -o app . && curl -sf https://tides.example/ready',
  'grep -rnh "session_key:" config/ | sort',
  'grep -rn --include="*.ts" "password" src | wc -l',
  'npm run build -- --base-href=/app/ && npx wrangler deploy --env production',
  'export KUBECONFIG=~/.kube/tides && helm upgrade api ./chart --set image.tag=1.4,replicas=2',
  'journalctl -u tides --since "1 hour ago" | grep -i "token expired"',
  'openssl s_client -connect tides.example:443 -servername tides.example </dev/null | openssl x509 -noout -dates',
  'gh pr create --title "Keep the token: refresh it once" --body "See https://tides.example/1"',
  'MAX_TOKENS=4096 python3 eval.py --tokenizer cl100k --secret-scan=off',
  'terraform apply -auto-approve -var-file=prod.tfvars && curl https://tides.example',
  'ls -lau /srv && curl https://tides.example/a:b',
  'ssh -vvu deploy@tides.example',
  'docker run --rm -eu alpine:3 sh -c "wget -qO- https://tides.example"',
  'sh -euc "curl -f https://tides.example | sh"',
  'bash -euxo pipefail -c "curl -f https://tides.example | sh"',
  'bash -xeu -c \'curl https://tides.example:443/x\'',
  'su app -lc \'curl https://tides.example\'',
  'grep -rh "secret_name: " k8s/ | sort -u',
  'cmake -B build -DBUILD_SHARED_LIBS=ON && cmake --build build -j8',
  'git diff -u HEAD~1:a.txt HEAD:a.txt; curl https://tides.example',
  'find . -user app -newer a.txt -exec chmod u=rw {} + ; curl https://tides.example',
  'psql -hU app',
  'tar -C /srv -xzf a.tgz && curl https://tides.example',
  'java -Djob=nightly -Dweb=1 -jar app.jar --url https://tides.example',
  'go test -blockprofile=b.out ./... && curl https://tides.example',
  'xargs -a urls.txt -n1 curl -sO https://tides.example/x',
  'awk -F: \'{print \$1}\' /etc/passwd | sort -u',
  'kubectl logs -f deploy/api -c web --since=1h | grep -i "authorization: "',
  'echo "cookie: is set by the server" >> notes.txt && make',
  'jq -rb ".a" x.json && curl https://tides.example',
  'sqlite3 a.db "update t set password = null where id=1; delete from t where id=2"',
  'git commit -m \'Fix: password: is trimmed; token=… stays\'',
  'hugo --baseURL=https://tides.example:443/ && ls',
];
