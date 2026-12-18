import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/platform_ui_lint.dart';

void main() {
  test('resolved controls, conditional imports and feature barrels cannot bypass the seam', () async {
    final root = Directory.systemTemp.createTempSync('platform-ui-lint-');
    addTearDown(() => root.deleteSync(recursive: true));
    void write(String path, String source) {
      File('${root.path}/$path')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(source);
    }

    write('pubspec.yaml', 'name: conduit\nenvironment:\n  sdk: ^3.13.0\n');
    write(
      '.dart_tool/package_config.json',
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'conduit',
            'rootUri': '../',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
          {
            'name': 'material_ui',
            'rootUri': '../material/',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
          {
            'name': 'kit',
            'rootUri': '../kit/',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
        ],
      }),
    );
    write(
      'material/lib/material_ui.dart',
      'class ElevatedButton {}\nclass Theme {}\n',
    );
    write(
      'kit/lib/kit.dart',
      "import 'package:material_ui/material_ui.dart';\n"
          'typedef KitButton = ElevatedButton;\n',
    );
    write(
      'lib/uses_kit.dart',
      "import 'package:kit/kit.dart';\nfinal b = KitButton();\n",
    );
    write(
      'lib/shared/widgets/platform_ui/vocabulary.dart',
      "export 'package:material_ui/material_ui.dart' show Theme, ElevatedButton;\n"
          "import 'package:material_ui/material_ui.dart' as m;\n"
          'typedef SeamButtonAlias = m.ElevatedButton;\n',
    );
    write(
      'lib/use_seam.dart',
      "import 'shared/widgets/platform_ui/vocabulary.dart' as ui;\n"
          'ui.Theme? theme;\nui.ElevatedButton? button;\n'
          'typedef ButtonAlias = ui.ElevatedButton;\n'
          'ButtonAlias? alias;\nfinal constructed = ui.ElevatedButton();\n',
    );
    write(
      'lib/cross_file_alias.dart',
      "import 'shared/widgets/platform_ui/vocabulary.dart';\n"
          "import 'use_seam.dart';\n"
          'typedef TransitiveAlias = ButtonAlias;\n'
          'SeamButtonAlias? seamButton;\n'
          'TransitiveAlias? transitiveButton;\n',
    );
    write(
      'lib/clean.dart',
      "import 'shared/widgets/platform_ui/vocabulary.dart';\n"
          'Theme? themeOnly;\n',
    );
    write(
      'lib/direct.dart',
      "import 'package:material_ui/material_ui.dart' as m show Theme;\n"
          "// import 'package:cupertino_ui/cupertino_ui.dart';\n",
    );
    write(
      'lib/barrel.dart',
      "export 'package:material_ui/material_ui.dart' hide ElevatedButton;\n",
    );
    write('lib/indirect.dart', "export 'barrel.dart';\n");
    write(
      'lib/conditional.dart',
      "import 'shared/widgets/platform_ui/vocabulary.dart'\n"
          "  if (dart.library.io) 'package:flutter/cupertino.dart';\n",
    );
    write('lib/generated.g.dart', "part of 'owner.dart';\n");
    write(
      'lib/authored.g.dart',
      "import 'package:material_ui/material_ui.dart';\n",
    );
    final result = await Process.run('dart', [
      File('tool/platform_ui_lint.dart').absolute.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final counts = jsonDecode(result.stdout as String);
    expect(counts, {
      'lib/authored.g.dart|package|package:material_ui/material_ui.dart': 1,
      'lib/barrel.dart|package|package:material_ui/material_ui.dart': 1,
      'lib/conditional.dart|package|package:flutter/cupertino.dart': 1,
      'lib/cross_file_alias.dart|symbol|ElevatedButton': 3,
      'lib/direct.dart|package|package:material_ui/material_ui.dart': 1,
      'lib/indirect.dart|package|barrel:barrel.dart': 1,
      'lib/use_seam.dart|symbol|ElevatedButton': 4,
      'lib/uses_kit.dart|symbol|ElevatedButton': 1,
    });

    // Warm cache hit returns identical counts, and changing an imported
    // typedef invalidates the consumer's cached entry.
    final cacheFile = File(
      '${root.path}/.dart_tool/platform_ui_lint_cache.json',
    );
    expect(cacheFile.existsSync(), isTrue);
    final warmResult = await Process.run('dart', [
      File('tool/platform_ui_lint.dart').absolute.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(warmResult.exitCode, 0, reason: warmResult.stderr.toString());
    expect(jsonDecode(warmResult.stdout as String), counts);

    write(
      'lib/shared/widgets/platform_ui/vocabulary.dart',
      "export 'package:material_ui/material_ui.dart' show Theme, ElevatedButton;\n"
          "import 'package:material_ui/material_ui.dart' as m;\n"
          'typedef SeamButtonAlias = m.Theme;\n',
    );
    final invalidatedResult = await Process.run('dart', [
      File('tool/platform_ui_lint.dart').absolute.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(
      invalidatedResult.exitCode,
      0,
      reason: invalidatedResult.stderr.toString(),
    );
    final invalidated =
        jsonDecode(invalidatedResult.stdout as String) as Map<String, dynamic>;
    expect(invalidated['lib/cross_file_alias.dart|symbol|ElevatedButton'], 2);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('cache skips failing runs, broken files, and hashes generated dependencies', () async {
    final root = Directory.systemTemp.createTempSync('platform-ui-cache-a-');
    addTearDown(() => root.deleteSync(recursive: true));
    void write(String path, String source) {
      File('${root.path}/$path')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(source);
    }

    write('pubspec.yaml', 'name: conduit\nenvironment:\n  sdk: ^3.13.0\n');
    write(
      '.dart_tool/package_config.json',
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'conduit',
            'rootUri': '../',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
          {
            'name': 'material_ui',
            'rootUri': '../material/',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
        ],
      }),
    );
    write('material/lib/material_ui.dart', 'class ElevatedButton {}\n');
    write(
      'lib/shared/widgets/platform_ui/vocabulary.dart',
      "export 'package:material_ui/material_ui.dart' show ElevatedButton;\n",
    );
    write(
      'lib/a.dart',
      "import 'shared/widgets/platform_ui/vocabulary.dart';\n"
          'final b = ElevatedButton();\n',
    );
    write('tool/platform_ui_allowlist.yaml', 'version: 1\nexceptions: []\n');

    // A failing CLI run (new violation) must not write a cache file.
    final cacheFile = File(
      '${root.path}/.dart_tool/platform_ui_lint_cache.json',
    );
    final failing = await Process.run('dart', [
      File('tool/platform_ui_lint.dart').absolute.path,
      '--root',
      root.path,
    ]);
    expect(failing.exitCode, 1);
    expect(cacheFile.existsSync(), isFalse);

    // Broken files are not cached; generated dependencies parsed during barrel
    // checks still contribute their content hash to the closure digest.
    write(
      'lib/broken.dart',
      "import 'package:missing_pkg/missing.dart';\nfinal x = MissingButton();\n",
    );
    write('lib/l10n/app_localizations.dart', 'class AppLocalizations {}\n');
    write(
      'lib/uses_l10n.dart',
      "import 'l10n/app_localizations.dart';\nAppLocalizations? l;\n",
    );
    final firstInv = await Process.run('dart', [
      File('tool/platform_ui_lint.dart').absolute.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(firstInv.exitCode, 0, reason: firstInv.stderr.toString());
    final firstCached =
        jsonDecode(cacheFile.readAsStringSync())['files']
            as Map<String, dynamic>;
    expect(firstCached.containsKey('lib/broken.dart'), isFalse);
    final hashBeforeL10n =
        (firstCached['lib/uses_l10n.dart'] as Map<String, dynamic>)['hash'];

    write(
      'lib/l10n/app_localizations.dart',
      'class AppLocalizations { String get hello => "hi"; }\n',
    );
    final secondInv = await Process.run('dart', [
      File('tool/platform_ui_lint.dart').absolute.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(secondInv.exitCode, 0, reason: secondInv.stderr.toString());
    final hashAfterL10n =
        (jsonDecode(cacheFile.readAsStringSync())['files']['lib/uses_l10n.dart']
            as Map<String, dynamic>)['hash'];
    expect(hashAfterL10n, isNot(hashBeforeL10n));
  });

  test('cache invalidates on lint script or allowlist changes', () async {
    final root = Directory.systemTemp.createTempSync('platform-ui-cache-b-');
    addTearDown(() => root.deleteSync(recursive: true));
    void write(String path, String source) {
      File('${root.path}/$path')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(source);
    }

    write('pubspec.yaml', 'name: conduit\nenvironment:\n  sdk: ^3.13.0\n');
    write(
      '.dart_tool/package_config.json',
      jsonEncode({
        'configVersion': 2,
        'packages': [
          {
            'name': 'conduit',
            'rootUri': '../',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
          {
            'name': 'material_ui',
            'rootUri': '../material/',
            'packageUri': 'lib/',
            'languageVersion': '3.13',
          },
        ],
      }),
    );
    write('material/lib/material_ui.dart', 'class ElevatedButton {}\n');
    write(
      'lib/shared/widgets/platform_ui/vocabulary.dart',
      "export 'package:material_ui/material_ui.dart' show ElevatedButton;\n",
    );
    write(
      'lib/a.dart',
      "import 'shared/widgets/platform_ui/vocabulary.dart';\n"
          'final b = ElevatedButton();\n',
    );
    write('tool/platform_ui_allowlist.yaml', 'version: 1\nexceptions: []\n');

    final cacheFile = File(
      '${root.path}/.dart_tool/platform_ui_lint_cache.json',
    );
    final lintCopy = File('${root.path}/tool/platform_ui_lint.dart')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        File('tool/platform_ui_lint.dart').readAsStringSync(),
      );
    final firstRun = await Process.run('dart', [
      '--packages=${File('.dart_tool/package_config.json').absolute.path}',
      lintCopy.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(firstRun.exitCode, 0, reason: firstRun.stderr.toString());
    expect(jsonDecode(firstRun.stdout as String), {
      'lib/a.dart|symbol|ElevatedButton': 1,
    });

    final hashBeforeAllowlistChange =
        (jsonDecode(cacheFile.readAsStringSync())['files']['lib/a.dart']
            as Map<String, dynamic>)['hash'];
    write(
      'tool/platform_ui_allowlist.yaml',
      'version: 1\n# changed\nexceptions: []\n',
    );
    final afterAllowlist = await Process.run('dart', [
      '--packages=${File('.dart_tool/package_config.json').absolute.path}',
      lintCopy.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(afterAllowlist.exitCode, 0, reason: afterAllowlist.stderr.toString());
    final hashAfterAllowlistChange =
        (jsonDecode(cacheFile.readAsStringSync())['files']['lib/a.dart']
            as Map<String, dynamic>)['hash'];
    expect(hashAfterAllowlistChange, isNot(hashBeforeAllowlistChange));

    lintCopy.writeAsStringSync(
      lintCopy.readAsStringSync().replaceFirst(
        'record(name);',
        "record('CHANGED_\$name');",
      ),
    );
    final modifiedRun = await Process.run('dart', [
      '--packages=${File('.dart_tool/package_config.json').absolute.path}',
      lintCopy.path,
      '--root',
      root.path,
      '--inventory',
    ]);
    expect(modifiedRun.exitCode, 0, reason: modifiedRun.stderr.toString());
    expect(jsonDecode(modifiedRun.stdout as String), {
      'lib/a.dart|symbol|CHANGED_ElevatedButton': 1,
    });
  });

  test(
    'CLI enforces the committed baseline and reports malformed candidates',
    () async {
      final root = Directory.systemTemp.createTempSync('platform-ui-baseline-');
      addTearDown(() => root.deleteSync(recursive: true));
      void write(String path, String source) {
        File('${root.path}/$path')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(source);
      }

      Future<String> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: root.path,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        return (result.stdout as String).trim();
      }

      Future<String> commit() async {
        await git(['add', '.']);
        await git([
          '-c',
          'user.name=Lint test',
          '-c',
          'user.email=lint@example.invalid',
          '-c',
          'commit.gpgsign=false',
          'commit',
          '-m',
          'Record fixture baseline',
        ]);
        return git(['rev-parse', 'HEAD']);
      }

      void candidate(int count) {
        write(
          'lib/a.dart',
          [
            for (var i = 0; i < count; i++)
              "import 'package:material_ui/material_ui.dart' as m$i;",
          ].join('\n'),
        );
        write('tool/platform_ui_allowlist.yaml', '''
version: 1
exceptions:
  - path: lib/a.dart
    package: "package:material_ui/material_ui.dart"
    count: $count
    owner: settings
    reason: Existing control migration
    removal: platform-ui-migration
''');
      }

      Future<ProcessResult> lint(String base) => Process.run('dart', [
        File('tool/platform_ui_lint.dart').absolute.path,
        '--root',
        root.path,
        '--base-ref',
        base,
      ]);

      write('pubspec.yaml', 'name: conduit\nenvironment:\n  sdk: ^3.13.0\n');
      write(
        '.dart_tool/package_config.json',
        jsonEncode({
          'configVersion': 2,
          'packages': [
            {
              'name': 'conduit',
              'rootUri': '../',
              'packageUri': 'lib/',
              'languageVersion': '3.13',
            },
            {
              'name': 'material_ui',
              'rootUri': '../material/',
              'packageUri': 'lib/',
              'languageVersion': '3.13',
            },
          ],
        }),
      );
      write('material/lib/material_ui.dart', 'class Theme {}\n');
      write('lib/a.dart', '');
      await git(['init', '--quiet']);
      final withoutAllowlist = await commit();
      candidate(1);
      final baseline = await commit();
      final introduction = await lint(withoutAllowlist);
      expect(introduction.exitCode, 0, reason: introduction.stderr.toString());

      candidate(2);
      final growth = await lint(baseline);
      expect(growth.exitCode, 1);
      expect(growth.stderr, contains('Expanded exception:'));
      final largerBaseline = await commit();
      candidate(1);
      final shrinking = await lint(largerBaseline);
      expect(shrinking.exitCode, 0, reason: shrinking.stderr.toString());
      final invalidBase = await lint('missing-platform-ui-base');
      expect(invalidBase.exitCode, 1);
      expect(invalidBase.stderr, contains('Invalid baseline ref:'));

      final allowlist = File('${root.path}/tool/platform_ui_allowlist.yaml');
      allowlist.writeAsStringSync(
        allowlist.readAsStringSync().replaceFirst('count: 1', 'count: "1"'),
      );
      final malformed = await lint(baseline);
      expect(malformed.exitCode, 1);
      expect(malformed.stderr, contains('Invalid exception:'));
      expect(malformed.stderr, isNot(contains('Unhandled exception')));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('exceptions must match exact live counts and carry ownership', () {
    const source = '''
version: 1
exceptions:
  - path: lib/a.dart
    symbol: Slider
    count: 2
    owner: settings
    reason: Existing slider awaiting migration
    removal: platform-ui-migration
''';
    expect(checkAllowlist({'lib/a.dart|symbol|Slider': 2}, source), isEmpty);
    expect(
      checkAllowlistGrowth(
        source,
        source.replaceAll('count: 2', 'count: 3'),
      ).single,
      startsWith('Expanded exception:'),
    );
    expect(
      checkAllowlistGrowth(source, source.replaceAll('count: 2', 'count: 1')),
      isEmpty,
    );
    expect(
      checkAllowlist({'lib/a.dart|symbol|Slider': 3}, source).single,
      startsWith('Expanded violation:'),
    );
    expect(checkAllowlist({}, source).single, startsWith('Stale exception:'));
    expect(
      checkAllowlist({
        'lib/b.dart|symbol|Switch': 1,
      }, 'version: 1\nexceptions: []\n').single,
      startsWith('New violation:'),
    );
    expect(
      checkAllowlist({}, source.replaceAll('lib/a.dart', 'lib/*.dart')).single,
      startsWith('Invalid exception:'),
    );
    for (final field in ['owner', 'removal']) {
      final value = field == 'owner' ? 'settings' : 'platform-ui-migration';
      for (final invalid in ['', 'Settings', 'settings/UI']) {
        expect(
          checkAllowlist(
            {},
            source.replaceAll('$field: $value', '$field: $invalid'),
          ).single,
          startsWith('Invalid exception:'),
        );
      }
    }
    expect(
      checkAllowlist({
        'lib/a.dart|symbol|Slider': 2,
      }, '$source${source.substring(source.indexOf('  - path:'))}').single,
      startsWith('Duplicate exception:'),
    );
  });
}
