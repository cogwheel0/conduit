@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/providers/host_ports.dart'
    show appLifecycleProvider;
import 'package:conduitd/conduitd.dart';
import 'package:test/test.dart';

import 'support/null_sink.dart';
import 'support/runtime.dart';

const String _token = 'cJkVQ1mEo3nT7pZs9YbXwF2gH5LdRaUvNi0KqMtBxCe';
final String _masterKey = base64.encode(List<int>.filled(32, 7));

/// A core that finishes starting after the daemon began to stop: what the
/// bin waits on before it exits covers it.
void main() {
  group('early stop signals', () {
    late Directory kernelDir;
    late String kernelPath;

    setUpAll(() async {
      if (Platform.isWindows) return;
      kernelDir = Directory.systemTemp.createTempSync('conduitd-kernel-');
      kernelPath = '${kernelDir.path}/conduitd.dill';
      // Compile once for both signal tests instead of compiling bin/conduitd.dart
      // from source twice in the same suite.
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        'bin/conduitd.dart',
        '-o',
        kernelPath,
      ]);
      expect(
        compiled.exitCode,
        0,
        reason: 'dart compile kernel failed:\n${compiled.stderr}',
      );
    });

    tearDownAll(() {
      if (!Platform.isWindows && kernelDir.existsSync()) {
        kernelDir.deleteSync(recursive: true);
      }
    });

    for (final signal in [
      ProcessSignal.sigint,
      if (!Platform.isWindows) ProcessSignal.sigterm,
    ]) {
      test(
        '$signal at readiness stops the daemon cleanly during startup',
        () async {
          final dir = Directory.systemTemp.createTempSync(
            'conduitd-early-stop',
          );
          addTearDown(() => dir.delete(recursive: true));
          final process = await Process.start(Platform.resolvedExecutable, [
            kernelPath,
          ]);
          addTearDown(() async {
            await process.stdin.close();
            await process.exitCode;
          });
          final logs = process.stderr.transform(utf8.decoder).join();
          process.stdin.writeln(
            jsonEncode({
              'sessionToken': _token,
              'masterKey': _masterKey,
              'userDataDir': dir.path,
            }),
          );
          final ready = await process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first;
          expect(jsonDecode(ready)['ready'], isTrue);
          expect(process.kill(signal), isTrue);
          expect(await process.exitCode, 0);
          expect(await logs, contains('exited cleanly'));
        },
        // Windows has no stop signal a child can catch: Process.kill ends it.
        skip: Platform.isWindows,
        // Compiles and starts a real `bin/conduitd.dart` kernel; on a loaded
        // shared CI runner startup can still approach Dart's 30 s default.
        timeout: const Timeout(Duration(minutes: 2)),
      );
    }
  });

  test('a core that arrives after the stop began is stopped, not '
      'served', () async {
    final dir = Directory.systemTemp.createTempSync('conduitd_late_core');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final config = BootstrapConfig(
      sessionToken: _token,
      masterKey: _masterKey,
      userDataDir: dir.path,
    );
    final directories = DaemonDirectories.create(dir.path);
    final stopping = DaemonServer(
      config: config,
      directories: directories,
      daemonVersion: '0.0.0-test',
      log: DaemonLog(level: 'error', sink: NullSink()),
    );
    stopping.coreStarting();
    final runtime = await startTestRuntime(
      dir,
      config: config,
      directories: directories,
    );
    var handedOver = false;
    addTearDown(() async {
      if (!handedOver) await runtime.dispose();
    });
    await stopping.stop();

    stopping.attachCore(runtime);
    handedOver = true;
    // What the bin waits on before it exits: by then the core has closed
    // its stores, so its folder can go at once.
    await stopping.onStopped;
    dir.deleteSync(recursive: true);
    await pumpEventQueue();

    expect(stopping.uiRequests, isNull, reason: 'no services were built');
    expect(
      () => runtime.container.read(appLifecycleProvider),
      throwsA(anything),
      reason: 'the core was disposed',
    );
  });
}
