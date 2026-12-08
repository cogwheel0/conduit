// lib/src/platform/native/inference/silero_v4_model.dart
// ignore_for_file: public_member_api_docs, avoid_print

// Dart imports:
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

// Package imports:
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

// Project imports:
import 'package:vad/src/core/vad_event.dart';
import 'package:vad/src/core/vad_log.dart';
import 'package:vad/src/core/vad_model.dart';
import 'package:vad/src/platform/native/onnxruntime/ort_threading_config.dart';
import 'package:vad/src/utils/model_utils.dart';

class SileroV4Model implements VadModel {
  final OrtSession _session;
  final OrtValue _srOrt;
  final String _inputName;
  final String _srName;
  final String _hInputName;
  final String _cInputName;
  final String _outputName;
  final String _hOutputName;
  final String _cOutputName;

  static const int _batch = 1;
  static const List<int> _stateShape = [2, _batch, 64];
  static final Float32List _zeroState = Float32List(2 * _batch * 64);

  final List<int> _inputShape = [_batch, 0];
  OrtValue? _hOrt;
  OrtValue? _cOrt;
  bool _stateNeedsReset = true;
  bool _released = false;
  Future<void> _serial = Future<void>.value();

  SileroV4Model._(
    this._session,
    this._srOrt,
    this._inputName,
    this._srName,
    this._hInputName,
    this._cInputName,
    this._outputName,
    this._hOutputName,
    this._cOutputName,
  ) {
    resetState();
  }

  static Future<SileroV4Model> create(
    String modelPath,
    int sampleRate,
    bool isDebug, {
    OrtThreadingConfig? threadingConfig,
    VadLogCallback? onLog,
  }) async {
    final log = onLog ?? print;
    final config = threadingConfig ?? OrtThreadingConfig.platformOptimal();
    final context =
        'model=v4 path=$modelPath sampleRate=$sampleRate '
        'intraOp=${config.intraOpNumThreads} interOp=${config.interOpNumThreads} '
        'os=${Platform.operatingSystem} osVersion=${Platform.operatingSystemVersion}';
    log('VadModel: creating OrtSession ($context)');

    OrtSession? session;
    OrtValue? srOrt;
    try {
      final sessionOptions = OrtSessionOptions(
        interOpNumThreads: config.interOpNumThreads,
        intraOpNumThreads: config.intraOpNumThreads,
      );

      session = await _createSession(modelPath, sessionOptions);
      final inputNames = getModelInputNames('v4');
      final outputNames = getModelOutputNames('v4');
      srOrt = await OrtValue.fromList(
        Int64List.fromList([sampleRate]),
        const <int>[],
      );

      if (isDebug) {
        print('SileroV4Model initialized from $modelPath');
        print('Model input names: ${session.inputNames}');
        print('Model output names: ${session.outputNames}');
        print(
            'Threading config: intraOp=${config.intraOpNumThreads}, interOp=${config.interOpNumThreads}');
      }

      return SileroV4Model._(
        session,
        srOrt,
        inputNames['input']!,
        inputNames['sr']!,
        inputNames['h']!,
        inputNames['c']!,
        outputNames['output']!,
        outputNames['h']!,
        outputNames['c']!,
      );
    } catch (e, st) {
      await _disposeQuietly(srOrt);
      if (session != null) {
        await session.close();
      }
      log('VadModel: OrtSession creation failed ($context): $e\n$st');
      rethrow;
    }
  }

  @override
  void resetState() {
    _stateNeedsReset = true;
  }

  @override
  Future<SpeechProbabilities> process(Float32List frame) {
    return _serialized(() => _processSerialized(frame));
  }

  Future<SpeechProbabilities> _processSerialized(Float32List frame) async {
    if (_released) {
      throw StateError('SileroV4Model has been released');
    }

    _inputShape[1] = frame.length;

    OrtValue? inputOrt;
    OrtValue? runHOrt;
    OrtValue? runCOrt;
    Map<String, OrtValue>? outputs;
    OrtValue? nextHOrt;
    OrtValue? nextCOrt;
    var nextStateKept = false;
    try {
      if (_stateNeedsReset || _hOrt == null || _cOrt == null) {
        final staleH = _hOrt;
        final staleC = _cOrt;
        _hOrt = null;
        _cOrt = null;
        await _disposeQuietly(staleH);
        await _disposeQuietly(staleC);
        final freshH = await OrtValue.fromList(_zeroState, _stateShape);
        OrtValue? freshC;
        try {
          freshC = await OrtValue.fromList(_zeroState, _stateShape);
        } catch (_) {
          await _disposeQuietly(freshH);
          rethrow;
        }
        if (_released) {
          await _disposeQuietly(freshH);
          await _disposeQuietly(freshC);
          throw StateError('SileroV4Model has been released');
        }
        _hOrt = freshH;
        _cOrt = freshC;
        _stateNeedsReset = false;
      }
      runHOrt = _hOrt!;
      runCOrt = _cOrt!;

      inputOrt = await OrtValue.fromList(frame, _inputShape);
      if (_released) {
        throw StateError('SileroV4Model has been released');
      }
      outputs = await _session.run({
        _inputName: inputOrt,
        _srName: _srOrt,
        _hInputName: runHOrt,
        _cInputName: runCOrt,
      });

      final outputOrt = outputs[_outputName];
      nextHOrt = outputs[_hOutputName];
      nextCOrt = outputs[_cOutputName];
      if (outputOrt == null || nextHOrt == null || nextCOrt == null) {
        throw Exception(
            'Invalid model outputs: expected $_outputName, $_hOutputName and $_cOutputName, got ${outputs.keys.toList()}');
      }

      final values = await outputOrt.asFlattenedList();
      if (values.isEmpty) {
        throw Exception('Invalid model output: $_outputName tensor is empty');
      }
      final speechProb = (values.first as num).toDouble();

      if (!_released && !_stateNeedsReset) {
        _hOrt = nextHOrt;
        _cOrt = nextCOrt;
        nextStateKept = true;
      } else {
        _hOrt = null;
        _cOrt = null;
      }

      return SpeechProbabilities(
        isSpeech: speechProb,
        notSpeech: 1.0 - speechProb,
      );
    } finally {
      if (outputs != null) {
        for (final entry in outputs.entries) {
          if (nextStateKept &&
              (identical(entry.value, nextHOrt) ||
                  identical(entry.value, nextCOrt))) {
            continue;
          }
          await _disposeQuietly(entry.value);
        }
      }
      if (runHOrt != null && (_released || !identical(runHOrt, _hOrt))) {
        if (identical(runHOrt, _hOrt)) {
          _hOrt = null;
        }
        await _disposeQuietly(runHOrt);
      }
      if (runCOrt != null && (_released || !identical(runCOrt, _cOrt))) {
        if (identical(runCOrt, _cOrt)) {
          _cOrt = null;
        }
        await _disposeQuietly(runCOrt);
      }
      await _disposeQuietly(inputOrt);
    }
  }

  @override
  Future<void> release() {
    if (_released) return _serial;
    _released = true;
    return _serialized(() async {
      final h = _hOrt;
      final c = _cOrt;
      _hOrt = null;
      _cOrt = null;
      await _disposeQuietly(h);
      await _disposeQuietly(c);
      await _disposeQuietly(_srOrt);
      await _session.close();
    });
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serial = _serial.whenComplete(() async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<void> _disposeQuietly(OrtValue? value) async {
    if (value == null) return;
    try {
      await value.dispose();
    } catch (_) {}
  }

  static Future<OrtSession> _createSession(
    String modelPath,
    OrtSessionOptions options,
  ) async {
    final ort = OnnxRuntime();
    if (modelPath.startsWith('http://') || modelPath.startsWith('https://')) {
      final client = HttpClient();
      Directory? tempDir;
      try {
        final request = await client.getUrl(Uri.parse(modelPath));
        final response = await request.close();
        if (response.statusCode != 200) {
          throw Exception(
              'HTTP ${response.statusCode}: Failed to download model from $modelPath');
        }
        final builder = BytesBuilder();
        await for (final chunk in response) {
          builder.add(chunk);
        }
        tempDir = await Directory.systemTemp.createTemp('conduit_vad_');
        final file = File('${tempDir.path}/silero_vad_legacy.onnx');
        await file.writeAsBytes(builder.takeBytes(), flush: true);
        return await ort.createSession(file.path, options: options);
      } finally {
        client.close();
        if (tempDir != null) {
          try {
            await tempDir.delete(recursive: true);
          } catch (_) {}
        }
      }
    }
    return ort.createSessionFromAsset(modelPath, options: options);
  }
}
