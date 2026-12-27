import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_session.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _Store extends ComposerRecordingStore {
  _Store(super.database);

  @override
  Future<Uint8List> readWav(String id) async => Uint8List(4);
}

class _Speech extends Mock implements ServerSpeechProvider {
  _Speech(this.error);

  final Object error;

  @override
  bool get canTranscribe => true;

  @override
  Future<String> transcribe(
    Uint8List audio, {
    required String fileName,
    required String mimeType,
    String? language,
  }) async => throw error;
}

void main() {
  for (final (what, error, failure) in [
    (
      'the server takes files at https only',
      _sentOnToHttps(),
      ComposerRecordingFailure.needsHttps,
    ),
    (
      'the server fails',
      StateError('failed'),
      ComposerRecordingFailure.transcription,
    ),
  ]) {
    test('a recording not written down as $what keeps that', () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final store = _Store(database);
      await transcribeComposerRecording(
        store: store,
        id: 'high-water',
        current: () => true,
        insert: (_) {},
        device: null,
        server: _Speech(error),
        language: null,
      );
      check(store.failureOf('high-water')).equals(failure);
    });
  }
}

DioException _sentOnToHttps() {
  final options = RequestOptions(path: 'http://chat.example/api/v1/files/');
  return DioException.badResponse(
    statusCode: 301,
    requestOptions: options,
    response: Response<void>(
      requestOptions: options,
      statusCode: 301,
      headers: Headers.fromMap({
        'location': ['https://chat.example/api/v1/files/'],
      }),
    ),
  );
}
