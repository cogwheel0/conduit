import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/evidence.dart';

const String _ciYaml = r'''
      - id: diff
        run: |
          {
            echo "mobile=$(touches lib ':(exclude)lib/l10n/desktop' test tool assets packages pubspec.yaml analysis_options.yaml .github/actions/sqlite3-library)"
            echo "android=$(touches android native/tailscale pigeons)"
            echo "daemon=$(touches apps/daemon packages/conduit_core/lib)"
          } >> "$GITHUB_OUTPUT"
''';

const String _desktopYaml = '''
on:
  push:
    paths:
      - 'desktop/**'
      # A comment between paths.
      - 'lib/l10n/**'
      - 'pubspec.lock'
  pull_request:
    paths:
      - 'apps/daemon/native/**'
''';

Entry _entry(
  String target,
  String name, {
  String inputs = 'now',
  String outcome = 'pass',
  String head = 'aaaaaaaaaaaa',
}) => Entry(
  kind: target == sourceTarget ? 'check' : 'record',
  target: target,
  name: name,
  outcome: outcome,
  head: head,
  inputs: inputs,
);

void main() {
  group('target inputs', () {
    final targets = targetInputs(ciYaml: _ciYaml, desktopYaml: _desktopYaml);

    test('come from the CI filters, without tests, tools or CI', () {
      final ios = targets['ios-sim']!;
      check(ios.matches('lib/main.dart')).isTrue();
      check(ios.matches('ios/Runner/AppDelegate.swift')).isTrue();
      check(ios.matches('packages/conduit_core/lib/a.dart')).isTrue();
      check(ios.matches('pubspec.yaml')).isTrue();
      check(ios.matches('lib/l10n/desktop/app_en.arb')).isFalse();
      check(ios.matches('lib/l10n/app_en.arb')).isTrue();
      check(ios.matches('test/widget_test.dart')).isFalse();
      check(ios.matches('packages/conduit_core/test/a_test.dart')).isFalse();
      check(ios.matches('tool/check_changed.dart')).isFalse();
      check(ios.matches('analysis_options.yaml')).isFalse();
      check(ios.matches('.github/actions/sqlite3-library/action.yml'))
          .isFalse();
      check(ios.matches('android/app/build.gradle.kts')).isFalse();
      // A prefix is a directory, not the start of a name.
      check(ios.matches('library.txt')).isFalse();

      final android = targets['android-foss']!;
      check(android.matches('android/app/build.gradle.kts')).isTrue();
      check(android.matches('lib/main.dart')).isTrue();
      check(android.matches('ios/Runner/AppDelegate.swift')).isFalse();
    });

    test('of the Mac app are its workflow push paths and conduitd', () {
      final mac = targets['mac']!;
      check(mac.matches('desktop/crates/app/src/main.rs')).isTrue();
      check(mac.matches('desktop/crates/app/tests/a11y.rs')).isFalse();
      check(mac.matches('lib/l10n/app_en.arb')).isTrue();
      check(mac.matches('pubspec.lock')).isTrue();
      check(mac.matches('apps/daemon/bin/conduitd.dart')).isTrue();
      check(mac.matches('packages/conduit_core/lib/a.dart')).isTrue();
      check(mac.matches('lib/main.dart')).isFalse();
    });

    test('parse the workflows this repository has', () {
      final real = readTargetInputs();
      check(real.keys).unorderedEquals(rebuildCommands.keys);
      check(real['ios-sim']!.matches('lib/main.dart')).isTrue();
      check(real['android-play']!.matches('android/settings.gradle.kts'))
          .isTrue();
      check(real['mac']!.matches('desktop/Cargo.toml')).isTrue();
    });

    test('a workflow without the filter is an error, not an empty set', () {
      check(() => ciFilter('jobs: {}', 'mobile')).throws<FormatException>();
      check(() => desktopWorkflowFilter('on:\n  workflow_dispatch:\n'))
          .throws<FormatException>();
    });
  });

  group('input hash', () {
    test('ignores order and follows every path and blob', () {
      final hash = inputHash({'a': '1', 'b': '2'});
      check(inputHash({'b': '2', 'a': '1'})).equals(hash);
      check(inputHash({'a': '1', 'b': '3'})).not((it) => it.equals(hash));
      check(inputHash({'a': '1', 'c': '2'})).not((it) => it.equals(hash));
      check(inputHash({'a': '1'})).not((it) => it.equals(hash));
    });

    test('names what was added, removed and changed', () {
      check(
        changedFiles(
          {'a': '1', 'b': '2', 'c': '3'},
          {'a': '1', 'b': '9', 'd': '4'},
        ),
      ).deepEquals(['b (changed)', 'c (removed)', 'd (added)']);
    });
  });

  group('checkoutFiles', () {
    late Directory repo;

    setUp(() {
      repo = Directory.systemTemp.createTempSync('evidence_test');
      void git(List<String> args) {
        final result = Process.runSync(
          'git',
          args,
          workingDirectory: repo.path,
        );
        if (result.exitCode != 0) fail('git $args: ${result.stderr}');
      }

      git(['init', '-q']);
      File('${repo.path}/.gitignore').writeAsStringSync('ignored.txt\n');
      File('${repo.path}/kept.txt').writeAsStringSync('kept\n');
      File('${repo.path}/edited.txt').writeAsStringSync('before\n');
      File('${repo.path}/gone.txt').writeAsStringSync('gone\n');
      git(['add', '.']);
      git([
        '-c',
        'user.name=t',
        '-c',
        'user.email=t@example.invalid',
        'commit',
        '-qm',
        'init',
      ]);
    });

    tearDown(() => repo.deleteSync(recursive: true));

    test('reads edited and untracked files from disk and drops deleted', () {
      final before = checkoutFiles(repo.path);
      check(
        before.keys,
      ).unorderedEquals(['.gitignore', 'kept.txt', 'edited.txt', 'gone.txt']);

      File('${repo.path}/edited.txt').writeAsStringSync('after\n');
      File('${repo.path}/gone.txt').deleteSync();
      File('${repo.path}/new.txt').writeAsStringSync('new\n');
      File('${repo.path}/ignored.txt').writeAsStringSync('ignored\n');
      final after = checkoutFiles(repo.path);

      check(after.keys)
          .unorderedEquals(['.gitignore', 'kept.txt', 'edited.txt', 'new.txt']);
      check(after['kept.txt']).equals(before['kept.txt']);
      check(after['edited.txt']).not((it) => it.equals(before['edited.txt']));
      check(changedFiles(before, after)).deepEquals([
        'edited.txt (changed)',
        'gone.txt (removed)',
        'new.txt (added)',
      ]);

      // Putting the text back gives the committed blob again.
      File('${repo.path}/edited.txt').writeAsStringSync('before\n');
      check(checkoutFiles(repo.path)['edited.txt'])
          .equals(before['edited.txt']);
    });
  });

  group('staleness', () {
    const files = {'lib/a.dart': '1', 'lib/b.dart': '2'};

    test('is nothing for a receipt of the current files', () {
      check(staleness('mac', const Receipt('mac', 'abc', 'h', files), files))
          .isEmpty();
    });

    test('without a receipt asks for the build and its receipt', () {
      final lines = staleness('android-foss', null, files);
      check(lines.join('\n'))
        ..contains('No receipt for android-foss')
        ..contains(rebuildCommands['android-foss']!);
    });

    test('names what changed, up to the limit, and the rebuild', () {
      final now = {
        for (var i = 0; i < 4; i++) 'lib/new$i.dart': '$i',
        ...files,
        'lib/a.dart': '9',
      };
      final lines = staleness(
        'ios-sim',
        const Receipt('ios-sim', '0123456789abcdef', 'h', files),
        now,
        limit: 2,
      );
      check(lines.first).equals(
        'ios-sim was built at 0123456789; 5 of its input files changed since:',
      );
      check(lines).contains('  lib/a.dart (changed)');
      check(lines).contains('  and 3 more');
      check(lines).contains('  ${rebuildCommands['ios-sim']}');
    });
  });

  group('draft', () {
    String draftOf(
      List<Entry> ledger, {
      List<String> checks = const [],
      List<String> reached = const [],
      List<String> leftToCi = const [],
    }) => draft(
      ledger: ledger,
      hashes: const {sourceTarget: 'now', 'ios-sim': 'now', 'mac': 'now'},
      head: '0123456789abcdef',
      checks: checks,
      reached: reached,
      leftToCi: leftToCi,
    );

    test('splits current, stale and uncovered work', () {
      check(
        draftOf(
          [
            _entry(sourceTarget, 'Analyze app', inputs: 'old', outcome: 'FAIL'),
            _entry(sourceTarget, 'Analyze app'),
            _entry(sourceTarget, 'Test app (2 files)', inputs: 'old'),
            _entry('ios-sim', 'chat smoke', outcome: 'fail'),
            _entry('mac', 'settings pass', inputs: 'old', head: 'bbbbbbbbbbbb'),
          ],
          checks: ['Analyze app', 'Test app (2 files)', 'Platform UI seam'],
          reached: ['ios-sim', 'mac', 'android-play'],
          leftToCi: ['the full Dart test suites'],
        ),
      ).equals('''
Verified on these sources (0123456789):
- pass  Analyze app
- fail  ios-sim: chat smoke

Verified only on older sources:
- pass  Test app (2 files) (at aaaaaaaaaa)
- pass  mac: settings pass (at bbbbbbbbbb)

Not verified here:
- check: Platform UI seam
- real-app pass on android-play
- left to CI: the full Dart test suites''');
    });

    test('with an empty ledger says so', () {
      check(draftOf(const [])).equals('Nothing was verified.');
    });
  });

  test('a label cannot carry an address, a path or a command line', () {
    check(isPlainLabel('chat smoke')).isTrue();
    check(isPlainLabel('Test app (2 files)')).isTrue();
    check(isPlainLabel('https://chat.example.com')).isFalse();
    check(isPlainLabel('192.168.1.4')).isFalse();
    check(isPlainLabel('/Users/me/secret')).isFalse();
    check(isPlainLabel('a; curl x')).isFalse();
    check(isPlainLabel('user@example.com')).isFalse();
    check(isPlainLabel('x' * 61)).isFalse();
  });
}
