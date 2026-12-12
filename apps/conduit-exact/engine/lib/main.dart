import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'client.dart';

const _channel = MethodChannel('app.conduit.exact/protocol');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  Future<EngineClient>? client;
  late final Future<String?> scratch;
  _channel.setMethodCallHandler((call) async {
    if (call.method != 'rpc') throw MissingPluginException();
    final request =
        jsonDecode(call.arguments as String) as Map<String, dynamic>;
    final current = client ??= _start(scratch);
    final EngineClient connected;
    try {
      connected = await current;
    } on Object {
      if (identical(client, current)) client = null;
      throw PlatformException(code: 'unavailable');
    }
    return connected.request(request);
  });
  scratch = _channel.invokeMethod<String>('ready');
}

String _randomKey() {
  final random = Random.secure();
  return base64.encode(List.generate(32, (_) => random.nextInt(256)));
}

Future<EngineClient> _start(Future<String?> scratch) async {
  final directory = await scratch;
  if (directory == null) throw StateError('Core directory unavailable');
  const storage = FlutterSecureStorage();
  final key = directory.isEmpty ? 'conduit.exact.store' : 'conduit.exact.agent';
  var master = await storage.read(key: key);
  if (master == null) {
    master = _randomKey();
    await storage.write(key: key, value: master);
  }
  final path = directory.isEmpty
      ? (await getApplicationSupportDirectory()).path
      : directory;
  return EngineClient.start(
    path: path,
    master: master,
    sessionToken: _randomKey(),
    changed: (topic) => _channel.invokeMethod<void>('changed', topic),
    apple: Platform.isIOS
        ? (
            ready: () async => (await _channel.invokeMapMethod<String, dynamic>(
              'appleReady',
            ))!,
            command: (payload) =>
                _channel.invokeMethod<void>('appleCommand', payload),
          )
        : null,
  );
}
