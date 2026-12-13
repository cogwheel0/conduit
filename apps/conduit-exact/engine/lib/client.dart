import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';

import 'transfers.dart';

typedef AppleWindow = ({
  Future<Map<String, dynamic>> Function() ready,
  Future<void> Function(Map<String, dynamic> payload) command,
});

final class EngineClient {
  final _files = FileTransfers();
  late final InProcessProtocolHost _host;
  late final InProcessSession _session;
  final _pending = <int, Completer<String>>{};
  int _id = 0;
  Map<String, dynamic>? _answer;
  final _frames = <String, Map<String, dynamic>>{};

  final CoreRuntime _runtime;
  final Future<void> Function(String topic) _changed;
  final AppleWindow? _apple;
  Future<void>? _registration;
  EngineClient._(this._runtime, this._changed, this._apple);

  static Future<EngineClient> start({
    required String path,
    required String master,
    required String sessionToken,
    required Future<void> Function(String topic) changed,
    AppleWindow? apple,
  }) async {
    final dirs = DaemonDirectories.create(path);
    final runtime = await CoreRuntime.start(
      host: await openDesktopCoreHost(
        config: BootstrapConfig(
          sessionToken: sessionToken,
          masterKey: master,
          userDataDir: path,
        ),
        directories: dirs,
      ),
      policy: const CoreHostPolicy(
        settingsDefaults: AppSettingsHostDefaults(),
        readAloudLiveDeviceSpeech: false,
      ),
    );
    final client = EngineClient._(runtime, changed, apple);
    final host = client._host = InProcessProtocolHost(
      container: runtime.container,
      paths: dirs,
      window: apple == null ? await WindowPorts.open() : runtime.window,
      offersAppleModels: apple != null,
      system: SystemService(
        paths: dirs.paths,
        platform: Platform.operatingSystem,
        daemonVersion: '0.1.0',
        requestStop: (_) {},
      ),
      sendBytes: client._files.receive,
      holdsDirectFiles: true,
    );
    client._files.send = host.receiveBytes;
    client._session = host.open('exact', send: client._receive);
    return client;
  }

  Future<void> dispose() async {
    await _host.dispose();
    await _files.closeImage();
    await _runtime.dispose();
  }

  Future<String> request(Map<String, dynamic> request) async {
    if (request['method'] == 'upload') {
      return _files.upload(request['params'] as Map<String, dynamic>);
    }
    if (request['method'] == 'previewImage') {
      return _files.preview(request['params'] as Map<String, dynamic>);
    }
    if (request['method'] == 'closeImage') {
      await _files.closeImage();
      return '{"result":{}}';
    }
    if (request['method'] == 'latest') {
      final params = request['params'] as Map?;
      final latest = _answer;
      final frame = _frames[params?['messageId']] ?? latest;
      return jsonEncode({
        'result': frame == null || _frames.isEmpty
            ? frame
            : {...frame, 'runningIds': _frames.keys.toList()},
      });
    }
    final id = ++_id;
    final result = _pending[id] = Completer<String>();
    try {
      _session.receive(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'method': request['method'],
          'params': request['params'],
        }),
      );
      final frame = await result.future.timeout(const Duration(seconds: 60));
      if (_apple != null &&
          request['method'] == ConduitMethods.systemHandshake &&
          jsonDecode(frame)['error'] == null) {
        await (_registration ??= _registerApple(_apple));
      }
      return frame;
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> _registerApple(AppleWindow apple) async {
    try {
      final report = await request({
        'method': ConduitMethods.appleReport,
        'params': await apple.ready(),
      });
      if (jsonDecode(report)['error'] != null) _registration = null;
    } on Object {
      // A missing window must not prevent sign-in to other backends.
      _registration = null;
    }
  }

  Future<void> _receive(String frame) async {
    final message = jsonDecode(frame) as Map<String, dynamic>;
    if (message['method'] != kEventNotification) {
      _pending.remove(message['id'])?.complete(frame);
      return;
    }
    final event = EventEnvelope.fromJson(
      message['params'] as Map<String, dynamic>,
    );
    switch (event.event) {
      case ConduitEvents.appleCommand:
        await _apple?.command(event.payload);
      case ConduitEvents.turnStarted:
        _frames.clear();
        _answer = null;
        await _changed('answer');
      case ConduitEvents.messagesMerge:
      case ConduitEvents.turnBlocks:
      case ConduitEvents.turnDelta:
      case ConduitEvents.turnCompleted:
      case ConduitEvents.turnFailed:
        if (_answer?['payload']?['chatId'] != event.payload['chatId'] ||
            event.event == ConduitEvents.messagesMerge) {
          _frames.clear();
        }
        final frame = _answer = message['params'] as Map<String, dynamic>;
        if (event.payload['messageId'] case final String id) {
          if (event.event == ConduitEvents.turnBlocks ||
              event.event == ConduitEvents.turnDelta) {
            _frames[id] = frame;
          } else {
            _frames.remove(id);
          }
        }
        await _changed('answer');
        if (event.event == ConduitEvents.turnCompleted ||
            event.event == ConduitEvents.turnFailed ||
            (event.event == ConduitEvents.messagesMerge &&
                event.payload['running'] == false)) {
          await _changed('thread');
        }
      case ConduitEvents.accountsChanged:
        _frames.clear();
        _answer = null;
        await _changed('answer');
        await _changed('accounts');
      case ConduitEvents.socketHealth:
        await _changed('connection');
      case ConduitEvents.chatsChanged:
        await _changed('history');
      case ConduitEvents.queueChanged:
        await _changed('queue');
      case ConduitEvents.notesChanged:
        await _changed('notes');
      case ConduitEvents.capabilitiesChanged:
      case ConduitEvents.settingsChanged:
        await _changed('settings');
      case ConduitEvents.modelsChanged:
        await _changed('models');
    }
  }
}
