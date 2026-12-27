import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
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
  _Speech(this.error, this.source);

  final Object error;

  @override
  final ServerSpeechSource source;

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
  for (final (what, error, source, failure) in [
    (
      'the server takes files at https only',
      _sentOnToHttps(),
      ServerSpeechSource.openWebUi,
      ComposerRecordingFailure.needsHttps,
    ),
    (
      'the address of a Direct connection does, which is not among the '
          "accounts'",
      _sentOnToHttps(),
      ServerSpeechSource.direct,
      ComposerRecordingFailure.transcription,
    ),
    (
      'the server fails',
      StateError('failed'),
      ServerSpeechSource.openWebUi,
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
        server: _Speech(error, source),
        language: null,
      );
      check(store.failureOf('high-water')).equals(failure);
    });

    test('nor does the first try, as $what', () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final draft = ComposerDraftStore(database);
      final session = await ComposerRecordingSession.begin(
        (
          owner: (
            backend: 'account',
            account: 's',
            principal: '',
            session: null,
          ),
          scope: 'new:',
          chatId: '',
          store: draft,
          temporary: false,
        ),
        activity: _NoActivity(),
        stop: (_) async {},
        onSaveFailure: () {},
      );
      session.sink.add(Uint8List(3200));
      await session.close();
      check(await session.noteFailure(error, server: _Speech(error, source)))
          .isTrue();
      check(draft.recordings.failureOf(session.id)).equals(failure);
    });
  }
}

class _NoActivity implements RecordingActivityPort {
  @override
  Future<bool> start(
    String id,
    Future<void> Function() stop, {
    double Function()? savedSeconds,
  }) async => false;

  @override
  Future<void> end(String id) async {}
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
