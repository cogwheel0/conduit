import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Gives `path_provider` a temporary folder until the test, or the file when
/// called from `setUpAll`, is over. One for each test process: the picture
/// cache locks a file in it, and two processes that share the folder fail on
/// each other's lock.
void useTemporaryFolder() {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final folder = Directory('${Directory.systemTemp.path}/conduit_test_$pid')
    ..createSync(recursive: true);
  messenger.setMockMethodCallHandler(channel, (_) async => folder.path);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}
