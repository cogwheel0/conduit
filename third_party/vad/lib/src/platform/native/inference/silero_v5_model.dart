// lib/src/platform/native/inference/silero_v5_model.dart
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
import 'package:vad/src/platform/native/inference/silero_v5_context.dart';
import 'package:vad/src/platform/native/onnxruntime/ort_threading_config.dart';
import 'package:vad/src/utils/model_utils.dart';

class SileroV5Model implements VadModel {
  final OrtSession _session;
  final OrtValue _srOrt;
  final SileroV5Context _context;
  final String _inputName;
  final String _srName;
  final String _stateInputName;
  final String _outputName;
  final String _stateOutputName;

  static const int _batch = 1;
  static const List<int> _stateShape = [2, _batch, 128];
  static final Float32List _zeroState = Float32List(2 * _batch * 128);

  final List<int> _inputShape = [_batch, 0];
  Float32List? _inputBuffer;
  OrtValue? _stateOrt;
  bool _stateNeedsReset = true;
  bool _released = false;
  Future<void> _serial = Future<void>.value();

  SileroV5Model._(
    this._session,
    this._srOrt,
    int sampleRate,
    this._inputName,
    this._srName,
    this._stateInputName,
    this._outputName,
    this._stateOutputName,
  ) : _context = SileroV5Context(sampleRate) {
    resetState();
  }

  static Future<SileroV5Model> create(
    String modelPath,
    int sampleRate,
    bool isDebug, {
    OrtThreadingConfig? threadingConfig,
    VadLogCallback? onLog,
  }) async {
    final log = onLog ?? print;
    final config = threadingConfig ?? OrtThreadingConfig.platformOptimal();
    final context =
        'model=v5 path=$modelPath sampleRate=$sampleRate '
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
      final inputNames = getModelInputNames('v5');
      final outputNames = getModelOutputNames('v5');
      srOrt = await OrtValue.fromList(
        Int64List.fromList([sampleRate]),
        const <int>[],
      );

      if (isDebug) {
        print('SileroV5Model initialized from $modelPath');
        print('Model input names: ${session.inputNames}');
        print('Model output names: ${session.outputNames}');
        print(
            'Threading config: intraOp=${config.intraOpNumThreads}, interOp=${config.interOpNumThreads}');
      }

      return SileroV5Model._(
        session,
        srOrt,
        sampleRate,
        inputNames['input']!,
        inputNames['sr']!,
        inputNames['state']!,
        outputNames['output']!,
        outputNames['state']!,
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
    _context.reset();
  }

  @override
  Future<SpeechProbabilities> process(Float32List frame) {
    return _serialized(() => _processSerialized(frame));
  }

  Future<SpeechProbabilities> _processSerialized(Float32List frame) async {
    if (_released) {
      throw StateError('SileroV5Model has been released');
    }

    final requiredLength = _context.length + frame.length;
    var inputBuffer = _inputBuffer;
    if (inputBuffer == null || inputBuffer.length != requiredLength) {
      inputBuffer = Float32List(requiredLength);
      _inputBuffer = inputBuffer;
    }
    _context.prependInto(frame, inputBuffer);
    _inputShape[1] = requiredLength;

    OrtValue? inputOrt;
    OrtValue? runStateOrt;
    Map<String, OrtValue>? outputs;
    OrtValue? nextStateOrt;
    var nextStateKept = false;
    try {
      if (_stateNeedsReset || _stateOrt == null) {
        final stale = _stateOrt;
        _stateOrt = null;
        await _disposeQuietly(stale);
        final freshState = await OrtValue.fromList(_zeroState, _stateShape);
        if (_released) {
          await _disposeQuietly(freshState);
          throw StateError('SileroV5Model has been released');
        }
        _stateOrt = freshState;
        _stateNeedsReset = false;
      }
      runStateOrt = _stateOrt!;

      inputOrt = await OrtValue.fromList(inputBuffer, _inputShape);
      if (_released) {
        throw StateError('SileroV5Model has been released');
      }
      outputs = await _session.run({
        _inputName: inputOrt,
        _srName: _srOrt,
        _stateInputName: runStateOrt,
      });

      final outputOrt = outputs[_outputName];
      nextStateOrt = outputs[_stateOutputName];
      if (outputOrt == null || nextStateOrt == null) {
        throw Exception(
            'Invalid model outputs: expected $_outputName and $_stateOutputName, got ${outputs.keys.toList()}');
      }

      final values = await outputOrt.asFlattenedList();
      if (values.isEmpty) {
        throw Exception('Invalid model output: $_outputName tensor is empty');
      }
      final speechProb = (values.first as num).toDouble();

      if (!_released && !_stateNeedsReset) {
        _stateOrt = nextStateOrt;
        nextStateKept = true;
      } else {
        _stateOrt = null;
      }

      return SpeechProbabilities(
        isSpeech: speechProb,
        notSpeech: 1.0 - speechProb,
      );
    } finally {
      if (outputs != null) {
        for (final entry in outputs.entries) {
          if (nextStateKept && identical(entry.value, nextStateOrt)) {
            continue;
          }
          await _disposeQuietly(entry.value);
        }
      }
      if (runStateOrt != null &&
          (_released || !identical(runStateOrt, _stateOrt))) {
        if (identical(runStateOrt, _stateOrt)) {
          _stateOrt = null;
        }
        await _disposeQuietly(runStateOrt);
      }
      await _disposeQuietly(inputOrt);
    }
  }

  @override
  Future<void> release() {
    if (_released) return _serial;
    _released = true;
    return _serialized(() async {
      final state = _stateOrt;
      _stateOrt = null;
      await _disposeQuietly(state);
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
        final file = File('${tempDir.path}/silero_vad_v5.onnx');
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
