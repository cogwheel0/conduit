import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/check_changed.dart' show Workspace, appMember;
import '../../tool/sync_codegen.dart';

void main() {
  test('planSync skips everything when hashes match and all outputs exist', () {
    final hashes = {
      'pub': 'p1',
      'l10n': 'l1',
      'codegen:packages/conduit_protocol': 'cp1',
      'codegen:packages/conduit_core': 'cc1',
      'codegen:.': 'app1',
    };

    final plan = planSync(
      inputHashes: hashes,
      savedHashes: hashes,
      codegenOrder: const ['packages/conduit_protocol', 'packages/conduit_core', '.'],
      missingGeneratedPackages: const {},
      packageConfigExists: true,
      l10nOutputExists: true,
    );

    check(plan.isEmpty).isTrue();
    check(plan.pubGet).isFalse();
    check(plan.genL10n).isFalse();
    check(plan.codegenPackages).isEmpty();
  });

  test('planSync runs only packages whose inputs changed or outputs are missing', () {
    final plan = planSync(
      inputHashes: const {
        'pub': 'p1',
        'l10n': 'l2',
        'codegen:packages/conduit_protocol': 'cp1',
        'codegen:packages/conduit_core': 'cc2',
        'codegen:.': 'app1',
      },
      savedHashes: const {
        'pub': 'p1',
        'l10n': 'l1',
        'codegen:packages/conduit_protocol': 'cp1',
        'codegen:packages/conduit_core': 'cc1',
        'codegen:.': 'app1',
      },
      codegenOrder: const ['packages/conduit_protocol', 'packages/conduit_core', '.'],
      missingGeneratedPackages: const {'.'},
      packageConfigExists: true,
      l10nOutputExists: true,
    );

    check(plan.pubGet).isFalse();
    check(plan.genL10n).isTrue();
    check(plan.codegenPackages)
        .deepEquals(['packages/conduit_core', '.']);
  });

  test('missingGeneratedParts detects missing .g.dart and .freezed.dart siblings', () {
    final root = Directory.systemTemp.createTempSync('sync-codegen-test-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/lib/a.dart')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        "part 'a.g.dart';\npart 'a.freezed.dart';\n",
      );
    File('${root.path}/lib/a.g.dart').writeAsStringSync('// generated\n');

    check(missingGeneratedParts(root.path))
        .deepEquals(['lib/a.freezed.dart']);

    File('${root.path}/lib/a.freezed.dart').writeAsStringSync('// generated\n');
    check(missingGeneratedParts(root.path)).isEmpty();
  });

  test('computeInputHashes invalidates on corrupted generated files, non-codegen deps, third_party, and SDK changes', () {
    final root = Directory.systemTemp.createTempSync('sync-codegen-hashes-');
    addTearDown(() => root.deleteSync(recursive: true));
    void write(String path, String content) {
      File('${root.path}/$path')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(content);
    }

    write('pubspec.yaml', 'name: conduit\ndependencies:\n  conduit_services: any\n');
    write('pubspec.lock', 'packages: {}\n');
    write('.gitmodules', '[submodule "katex"]\n');
    write('third_party/vad/pubspec.yaml', 'name: vad\n');
    write('packages/conduit_services/pubspec.yaml', 'name: conduit_services\n');
    write('packages/conduit_services/lib/s.dart', 'const v = 1;\n');
    write('lib/a.dart', "part 'a.g.dart';\n");
    write('lib/a.g.dart', '// ok\n');

    final workspace = Workspace({
      appMember: {'packages/conduit_services'},
      'packages/conduit_services': const {},
    });
    final base = computeInputHashes(
      root.path,
      workspace,
      const [appMember],
      sdkVersion: 'sdk-1',
    );

    // Corrupted or hand-edited generated output invalidates codegen.
    write('lib/a.g.dart', '// corrupted\n');
    final corrupted = computeInputHashes(
      root.path,
      workspace,
      const [appMember],
      sdkVersion: 'sdk-1',
    );
    check(corrupted['codegen:.']).not((it) => it.equals(base['codegen:.']));
    write('lib/a.g.dart', '// ok\n');

    // Non-codegen workspace dependency edit invalidates dependent app codegen.
    write('packages/conduit_services/lib/s.dart', 'const v = 2;\n');
    final depChanged = computeInputHashes(
      root.path,
      workspace,
      const [appMember],
      sdkVersion: 'sdk-1',
    );
    check(depChanged['codegen:.']).not((it) => it.equals(base['codegen:.']));

    // third_party pubspec or .gitmodules edit invalidates pub hash.
    write('third_party/vad/pubspec.yaml', 'name: vad\nversion: 2.0.0\n');
    final thirdPartyChanged = computeInputHashes(
      root.path,
      workspace,
      const [appMember],
      sdkVersion: 'sdk-1',
    );
    check(thirdPartyChanged['pub']).not((it) => it.equals(base['pub']));

    // SDK version bump invalidates pub, l10n, and codegen.
    final sdkChanged = computeInputHashes(
      root.path,
      workspace,
      const [appMember],
      sdkVersion: 'sdk-2',
    );
    check(sdkChanged['pub']).not((it) => it.equals(base['pub']));
    check(sdkChanged['l10n']).not((it) => it.equals(base['l10n']));
    check(sdkChanged['codegen:.']).not((it) => it.equals(base['codegen:.']));
  });
}
