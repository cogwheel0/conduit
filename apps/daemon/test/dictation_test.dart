@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';
import 'package:conduitd/src/local_whisper.dart';
import 'package:test/test.dart';

import '../../../packages/conduit_services/test/support/fake_openai.dart';
import 'support/runtime.dart';

/// Dictation's daemon side over a Direct connection kept on this computer:
/// which engine and backend dictation uses, a recording transcribed by the
/// chat's own backend (the Voice Provider), and recordings kept with the
/// draft as the phone keeps them.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOpenAi provider;
  late String modelId;
  late String connectionId;
  late VoiceService voice;
  late DictationService dictation;
  late DraftsService drafts;
  late RecordingsService recordings;

  /// [seconds] of 16 kHz mono PCM: a quiet ramp, never silence.
  Uint8List pcm(double seconds) {
    final samples = (16000 * seconds).round();
    final data = ByteData(samples * 2);
    for (var i = 0; i < samples; i++) {
      data.setInt16(i * 2, (i % 200) - 100, Endian.little);
    }
    return data.buffer.asUint8List();
  }

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('dictation-test');
    runtime = await startTestRuntime(temporary);
    provider = await FakeOpenAi.start();
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Fake',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['fake-model'],
      ),
    );
    connectionId = saved.connections.single.id;
    final models = ModelsService(runtime.container);
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    ModelSummary? offered;
    while (offered == null && DateTime.now().isBefore(deadline)) {
      offered = (await models.list()).models
          .where((m) => m.connection == 'Fake')
          .firstOrNull;
      if (offered == null) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    modelId = offered!.id;
    await models.select(modelId);
    voice = VoiceService(
      runtime.container,
      events: EventBus(),
      local: WhisperTranscriber(
        Directory('${temporary.path}/whisper'),
        library: '/nonexistent',
      ),
    );
    dictation = DictationService(runtime.container, voice: voice);
    drafts = DraftsService(runtime.container, temporary: TemporaryChats());
    recordings = RecordingsService(drafts: drafts, dictation: dictation);
  });

  tearDownAll(() async {
    await provider.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  AppSettingsNotifier settings() =>
      runtime.container.read(appSettingsProvider.notifier);

  test('the engine and language follow Settings › Audio', () async {
    await settings().setSttPreference(SttPreference.deviceOnly);
    await settings().setSttLanguageCode('de');
    await settings().setVoiceSilenceDuration(1200);
    var status = await dictation.status(DictationTarget(modelId: modelId));
    expect(status.engine, 'device');
    expect(status.language, 'de');
    expect(status.silenceMs, 1200);
    expect(status.localAvailable, isTrue, reason: 'a library path was given');
    expect(status.localReady, isFalse, reason: 'no model downloaded');
    expect(status.localUnavailable, LocalTranscriptionUnavailable.needsModel);

    await settings().setSttPreference(SttPreference.serverOnly);
    status = await dictation.status(DictationTarget(modelId: modelId));
    expect(status.engine, 'server');
    // A Direct model with no Voice Provider never goes to another backend: its
    // own is what is missing.
    expect(status.serverAvailable, isFalse);
    expect(status.serverSource, 'direct');
  });

  test('whisper with an English-only model listens in English, whatever '
      'language is chosen', () async {
    final whisper = _Whisper();
    final voice = VoiceService(runtime.container, local: whisper);
    final dictation = DictationService(runtime.container, voice: voice);
    addTearDown(() async {
      await voice.save(const VoiceSettingsEdit(sttEngine: 'server'));
      await settings().setSttLanguageCode('de');
      await settings().setSttPreference(SttPreference.serverOnly);
    });
    await settings().setSttPreference(SttPreference.serverOnly);
    for (final (engine, model, chosen, language) in [
      ('local', 'base.en', null, 'en'),
      ('local', 'base.en', 'de', 'en'),
      ('local', 'base', null, null),
      ('local', 'base', 'de', 'de'),
      // Not whisper's to say, though its model is there.
      ('server', 'base.en', null, null),
      ('server', 'base.en', 'de', 'de'),
    ]) {
      final what = '$engine, $model, chosen: $chosen';
      await voice.save(VoiceSettingsEdit(sttEngine: engine, localModel: model));
      await settings().setSttLanguageCode(chosen);
      final status = await dictation.status(DictationTarget(modelId: modelId));
      expect(status.language, language, reason: what);
      if (engine != 'local') continue;
      await dictation.transcribe(
        pcm16Wav(pcm(0.5)),
        contentType: 'audio/wav',
        engine: engine,
      );
      expect(whisper.told.removeLast(), language, reason: what);
    }

    // This computer's own recognizer has the language chosen, too.
    await voice.save(
      const VoiceSettingsEdit(sttEngine: 'local', localModel: 'base.en'),
    );
    await settings().setSttPreference(SttPreference.deviceOnly);
    final status = await dictation.status(DictationTarget(modelId: modelId));
    expect((status.engine, status.language), ('device', 'de'));
  });

  test('a Direct chat transcribes through its Voice Provider', () async {
    await settings().setDirectVoiceProvider(
      DirectVoiceProviderSettings(
        profileId: connectionId,
        transcriptionModel: 'whisper-1',
      ),
    );
    final status = await dictation.status(DictationTarget(modelId: modelId));
    expect(status.serverAvailable, isTrue);
    expect(status.serverSource, 'direct');

    final before = provider.transcriptions.length;
    final transcript = await dictation.transcribe(
      pcm16Wav(pcm(0.5)),
      contentType: 'audio/wav',
      engine: 'server',
      modelId: modelId,
    );
    expect(transcript.text, 'A fake transcript.');
    final sent = provider.transcriptions.skip(before).single;
    expect(sent.language, 'de');
    expect(sent.bytes, greaterThan(16000));

    // Another account signs in while the chat's model is read: the audio
    // goes to no backend, and Try Again can send it under the new one.
    final late = dictation.transcribe(
      pcm16Wav(pcm(0.5)),
      contentType: 'audio/wav',
      engine: 'server',
      modelId: modelId,
      session: dictation.session(),
    );
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    await expectLater(
      late,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
            .having((e) => e.retryable, 'retryable', isTrue),
      ),
    );
    expect(provider.transcriptions.length, before + 1);
  });

  test('whisper asked for by name must be ready', () async {
    await expectLater(
      dictation.transcribe(
        pcm16Wav(pcm(0.2)),
        contentType: 'audio/wav',
        engine: 'local',
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      ),
    );
    await expectLater(
      dictation.transcribe(Uint8List(0), engine: 'server'),
      throwsA(isA<RpcError>()),
    );
  });

  test('a recording is kept with the draft until it is discarded', () async {
    const target = RecordingTarget(folderId: 'dictation-folder');
    expect((await recordings.list(target)).recordings, isEmpty);
    final started = await recordings.begin(target, sessionId: 'window-1');
    final id = started.id!;
    expect(started.stored, isTrue);

    final chunk = base64Encode(pcm(1));
    var saved = await recordings.append(RecordingChunk(id: id, pcm: chunk));
    expect(saved.savedBytes, 32000);
    saved = await recordings.append(RecordingChunk(id: id, pcm: chunk));
    expect(saved.savedBytes, 64000);
    // Committed as it goes: listed while still open.
    final listed = (await recordings.list(target)).recordings.single;
    expect(listed.id, id);
    expect(listed.durationMs, 2000);

    saved = await recordings.close(RecordingRef(id: id));
    expect(saved.savedBytes, 64000);
    expect(saved.discarded, isFalse);

    final wav = await recordings.wav(
      RecordingRef(id: id, folderId: 'dictation-folder'),
    );
    expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
    expect(wav.length, 44 + 64000);
    // Another draft's id reads nothing.
    await expectLater(
      recordings.wav(RecordingRef(id: id, folderId: 'another-folder')),
      throwsA(isA<RpcError>()),
    );

    final transcript = await recordings.transcribe(
      RecordingTranscribe(
        id: id,
        folderId: 'dictation-folder',
        modelId: modelId,
      ),
    );
    expect(transcript.text, 'A fake transcript.');

    // Another account signs in while it is read: nothing reaches a backend.
    final sentBefore = provider.transcriptions.length;
    final late = recordings.transcribe(
      RecordingTranscribe(
        id: id,
        folderId: 'dictation-folder',
        modelId: modelId,
      ),
    );
    runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
    await expectLater(
      late,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(provider.transcriptions.length, sentBefore);

    final after = await recordings.discard(
      RecordingRef(id: id, folderId: 'dictation-folder'),
    );
    expect(after.recordings, isEmpty);
  });

  test('audio goes to its own chat\'s or note\'s backend when no model is '
      'named, or to none, whatever is selected elsewhere', () async {
    final direct = DirectService(runtime.container);
    final other = await FakeOpenAi.start();
    addTearDown(other.close);
    final listed = await direct.save(
      DirectConnectionEdit(
        name: 'Other',
        kind: DirectKind.openai,
        baseUrl: other.baseUrl,
        manualModelIds: const <String>['other-model'],
      ),
    );
    final otherConnection = listed.connections
        .firstWhere((c) => c.name == 'Other')
        .id;
    await settings().setDirectVoiceProvider(
      DirectVoiceProviderSettings(
        profileId: connectionId,
        transcriptionModel: 'whisper-1',
      ),
    );
    final models = ModelsService(runtime.container);
    final otherModel = (await models.list()).models
        .firstWhere((m) => m.connection == 'Other')
        .id;
    final turns = TurnsService(runtime.container, EventBus());
    addTearDown(turns.dispose);
    Future<RecordingTranscribe> recordedIn(String model) async {
      final chatId = (await turns.send(
        SendTurn(model: model, text: 'Any herons?'),
      )).chatId;
      final target = RecordingTarget(chatId: chatId);
      final id = (await recordings.begin(target, sessionId: 'w')).id!;
      await recordings.append(
        RecordingChunk(id: id, pcm: base64Encode(pcm(1))),
      );
      await recordings.close(RecordingRef(id: id));
      return RecordingTranscribe(id: id, chatId: chatId);
    }

    final refused = throwsA(
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.unsupported,
      ),
    );

    // Try Again on a recording, the words said just now, and what the window
    // is offered before.
    Future<void> heardBy(FakeOpenAi? backend, RecordingTranscribe kept) async {
      final before = [
        provider.transcriptions.length,
        other.transcriptions.length,
      ];
      for (final transcribe in [
        () => recordings.transcribe(kept),
        () => dictation.transcribe(
          pcm16Wav(pcm(0.5)),
          engine: 'server',
          chatId: kept.chatId,
        ),
      ]) {
        if (backend != null) {
          expect((await transcribe()).text, 'A fake transcript.');
        } else {
          await expectLater(transcribe(), refused);
        }
      }
      expect(
        [provider.transcriptions.length, other.transcriptions.length],
        [before[0] + (backend == provider ? 2 : 0), before[1]],
      );
      final offered = await dictation.status(
        DictationTarget(chatId: kept.chatId),
      );
      expect(offered.serverAvailable, backend != null);
    }

    final here = await recordedIn(modelId);
    final gone = await recordedIn(otherModel);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'elsewhere', name: 'Elsewhere'));
    addTearDown(() => models.select(modelId));
    await heardBy(provider, here);

    // Its connection is removed, and another chat's model is selected.
    await direct.remove(otherConnection);
    await models.select(modelId);
    await heardBy(null, gone);

    // The chat open in the phone's app goes by the model picked there since.
    final open = await drafts.contextFor(gone.chatId, null);
    final inApp = RecordingsService(
      drafts: drafts,
      dictation: dictation,
      appDraft: () => open,
    );
    final byApp = provider.transcriptions.length;
    final asked = inApp.transcribe(
      gone.copyWith(openChat: true, engine: 'server'),
    );
    // Another chat is opened while the sound is still read: it is not its.
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'elsewhere', name: 'Elsewhere'));
    await asked;
    expect(provider.transcriptions.length, byApp + 1);
    await models.select(modelId);

    // A note is its Open WebUI server's, and none is signed in to.
    final heard = provider.transcriptions.length;
    await expectLater(
      dictation.transcribe(pcm16Wav(pcm(0.5)), engine: 'server', forNote: true),
      refused,
    );
    expect(provider.transcriptions.length, heard);
  });

  test('an empty recording is not kept', () async {
    const target = RecordingTarget(folderId: 'empty-folder');
    final id = (await recordings.begin(target, sessionId: 'w')).id!;
    final saved = await recordings.close(RecordingRef(id: id));
    expect(saved.discarded, isTrue);
    expect((await recordings.list(target)).recordings, isEmpty);
    await expectLater(
      recordings.append(RecordingChunk(id: id, pcm: '')),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
  });

  test('a window that goes leaves its recording for the next launch', () async {
    const target = RecordingTarget(folderId: 'crash-folder');
    final id = (await recordings.begin(target, sessionId: 'gone')).id!;
    await recordings.append(RecordingChunk(id: id, pcm: base64Encode(pcm(1))));
    await recordings.closeOwnedBy('gone');
    // Its next session finds it, and can no longer append to it.
    final listed = (await recordings.list(target)).recordings.single;
    expect(listed.byteCount, 32000);
    await expectLater(
      recordings.append(RecordingChunk(id: id, pcm: '')),
      throwsA(isA<RpcError>()),
    );
    await recordings.discard(RecordingRef(id: id, folderId: 'crash-folder'));
  });

  test('services disposed before their windows close leave what was '
      'recording for the next launch', () async {
    final services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: runtime.window),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    services.attach(runtime.container);
    const target = RecordingTarget(folderId: 'disposed-folder');
    final id = (await services.recordings.begin(
      target,
      sessionId: 'still-open',
    )).id!;
    await services.recordings.append(
      RecordingChunk(id: id, pcm: base64Encode(pcm(1))),
    );

    await services.closeTransports();
    await services.dispose();

    expect((await recordings.list(target)).recordings.single.byteCount, 32000);
    await expectLater(
      services.recordings.append(RecordingChunk(id: id, pcm: '')),
      throwsA(isA<RpcError>()),
    );
    await recordings.discard(RecordingRef(id: id, folderId: 'disposed-folder'));
  });

  test('a recording still starting when everything closes is not left '
      'open', () async {
    final closing = RecordingsService(drafts: drafts, dictation: dictation);
    final starting = closing.begin(
      const RecordingTarget(folderId: 'starting-folder'),
      sessionId: 'quitting',
    );
    final refused = expectLater(
      starting,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.daemonUnavailable,
        ),
      ),
    );
    await closing.closeAll();

    await refused;
    expect(
      (await recordings.list(
        const RecordingTarget(folderId: 'starting-folder'),
      )).recordings,
      isEmpty,
    );
  });

  test('a temporary chat keeps no recordings', () async {
    const target = RecordingTarget(chatId: 'local:temp-voice');
    expect((await recordings.list(target)).stored, isFalse);
    final started = await recordings.begin(target, sessionId: 'w');
    expect(started.stored, isFalse);
    expect(started.id, isNull);
  });

  test('audio that is not base64 or not whole samples is refused', () async {
    const target = RecordingTarget(folderId: 'bad-folder');
    final id = (await recordings.begin(target, sessionId: 'w')).id!;
    addTearDown(
      () => recordings.discard(RecordingRef(id: id, folderId: 'bad-folder')),
    );
    await expectLater(
      recordings.append(RecordingChunk(id: id, pcm: '***')),
      throwsA(isA<RpcError>()),
    );
    await expectLater(
      recordings.append(
        RecordingChunk(id: id, pcm: base64Encode(<int>[1, 2, 3])),
      ),
      throwsA(isA<RpcError>()),
    );
  });

  group('on this device', () {
    late _DeviceTranscriber device;
    late DictationService here;
    late RecordingsService saved;

    setUp(() async {
      device = _DeviceTranscriber();
      here = DictationService(
        runtime.container,
        voice: VoiceService(
          runtime.container,
          events: EventBus(),
          local: device,
        ),
      );
      saved = RecordingsService(drafts: drafts, dictation: here);
      final before = runtime.container.read(appSettingsProvider);
      addTearDown(() async {
        await settings().setDirectVoiceProvider(before.directVoiceProvider);
        await settings().setSttLanguageCode(before.sttLanguageCode);
      });
      // The chat's backend transcribes too: nothing local may reach it.
      await settings().setDirectVoiceProvider(
        DirectVoiceProviderSettings(
          profileId: connectionId,
          transcriptionModel: 'whisper-1',
        ),
      );
    });

    Future<String> record(String folder) async {
      final target = RecordingTarget(folderId: folder);
      final id = (await saved.begin(target, sessionId: 'w')).id!;
      await saved.append(RecordingChunk(id: id, pcm: base64Encode(pcm(1))));
      await saved.close(RecordingRef(id: id));
      addTearDown(() => saved.discard(RecordingRef(id: id, folderId: folder)));
      return id;
    }

    test('an engine with nothing to download is ready, and says why when '
        'it cannot run', () async {
      await settings().setSttLanguageCode('de');
      var status = await here.status(DictationTarget(modelId: modelId));
      expect(status.localAvailable, isTrue);
      expect(status.localReady, isTrue);
      expect(status.localUnavailable, isNull);

      for (final reason in [
        LocalTranscriptionUnavailable.needsNewerSystem,
        LocalTranscriptionUnavailable.languageNotSupported,
        LocalTranscriptionUnavailable.permissionDenied,
      ]) {
        device.reason = reason;
        status = await here.status(DictationTarget(modelId: modelId));
        expect(status.localUnavailable, reason);
        expect(status.localReady, isFalse);
        expect(status.localAvailable, isTrue);
      }
      device.reason = LocalTranscriptionUnavailable.notInThisBuild;
      status = await here.status(DictationTarget(modelId: modelId));
      expect(status.localAvailable, isFalse);
      expect(
        status.localUnavailable,
        LocalTranscriptionUnavailable.notInThisBuild,
      );
      // Asked in the saved language.
      expect(device.askedFor.last, 'de');
    });

    test('a recording transcribed on the device reaches its engine and '
        'nothing else', () async {
      final id = await record('device-folder');
      final requests = provider.requests;
      final transcript = await saved.transcribe(
        RecordingTranscribe(
          id: id,
          folderId: 'device-folder',
          engine: 'local',
          modelId: modelId,
        ),
      );
      expect(transcript.text, 'Words said here.');
      expect(device.heard.single.length, 44 + 32000);
      expect(provider.requests, requests, reason: 'no request to a backend');
    });

    test('a failure stays beside its recording until it is transcribed or '
        'discarded', () async {
      final id = await record('failing-folder');
      const ref = RecordingTarget(folderId: 'failing-folder');
      Future<RecordingFailure?> listed() async =>
          (await saved.list(ref)).recordings.single.failure;
      expect(await listed(), isNull);

      device.failNext = StateError('the recognizer stopped');
      await expectLater(
        saved.transcribe(
          RecordingTranscribe(
            id: id,
            folderId: 'failing-folder',
            engine: 'local',
          ),
        ),
        throwsA(isA<RpcError>()),
      );
      expect(await listed(), RecordingFailure.transcription);

      await saved.transcribe(
        RecordingTranscribe(
          id: id,
          folderId: 'failing-folder',
          engine: 'local',
        ),
      );
      expect(await listed(), isNull);

      // The app notes what went wrong while dictating.
      final context = await drafts.contextFor(null, 'failing-folder');
      context.store!.recordings.noteFailure(
        id,
        ComposerRecordingFailure.capture,
      );
      expect(await listed(), RecordingFailure.capture);
      final first = (await saved.list(ref)).recordings.single.failureNoted!;
      context.store!.recordings.noteFailure(
        id,
        ComposerRecordingFailure.transcription,
      );
      // A count that only grows: the newer failure has the larger one.
      expect(
        (await saved.list(ref)).recordings.single.failureNoted,
        greaterThan(first),
      );

      await saved.discard(RecordingRef(id: id, folderId: 'failing-folder'));
      expect(context.store!.recordings.failureOf(id), isNull);
    });

    test('a recording transcribed elsewhere is over only with the failure '
        'its window saw', () async {
      final id = await record('mac-folder');
      const ref = RecordingTarget(folderId: 'mac-folder');
      final store = (await drafts.contextFor(null, 'mac-folder')).store!;
      Future<int?> noted() async =>
          (await saved.list(ref)).recordings.single.failureNoted;
      Future<RecordingList> clear(int noted, {String? folder}) =>
          saved.clearFailure(
            RecordingFailureRef(
              id: id,
              folderId: folder ?? 'mac-folder',
              noted: noted,
            ),
          );
      void fail() => store.recordings.noteFailure(
        id,
        ComposerRecordingFailure.transcription,
      );

      fail();
      final seen = (await noted())!;
      // Another draft's window has no say in it.
      await clear(seen, folder: 'other-folder');
      expect(await noted(), seen);
      expect((await clear(seen)).recordings.single.failure, isNull);
      expect(await noted(), isNull, reason: 'gone for every window');

      fail();
      expect((await clear(seen)).recordings.single.failure, isNotNull);
      expect(await noted(), greaterThan(seen));
    });

    test('a transcription that fails after its recording was discarded '
        'leaves no failure behind', () async {
      final id = await record('gone-folder');
      device.hold = Completer<void>();
      device.failNext = StateError('the recognizer stopped');
      final failing = saved.transcribe(
        RecordingTranscribe(id: id, folderId: 'gone-folder', engine: 'local'),
      );
      await device.entered.future;
      await saved.discard(RecordingRef(id: id, folderId: 'gone-folder'));
      device.hold!.complete();
      await expectLater(failing, throwsA(isA<RpcError>()));
      final context = await drafts.contextFor(null, 'gone-folder');
      expect(context.store!.recordings.failureOf(id), isNull);
    });
  });

  group("the app's open chat", () {
    late ProtocolServices phone;
    late RecordingsService open;

    /// A host over the app's own container, as the phone's is.
    ProtocolServices services({required bool sharesAppContainer}) {
      final built = ProtocolServices(
        events: EventBus(),
        system: SystemService(
          paths: testDaemonPaths,
          platform: 'ios',
          daemonVersion: '0.0.0-test',
          requestStop: (_) {},
        ),
        ports: ProtocolHostPorts(
          window: runtime.window,
          sharesAppContainer: sharesAppContainer,
        ),
      );
      addTearDown(built.dispose);
      addTearDown(built.closeTransports);
      built.attach(runtime.container);
      return built;
    }

    setUp(() async {
      phone = services(sharesAppContainer: true);
      open = phone.recordings;
      final app = runtime.container;
      final before = (
        folder: app.read(pendingFolderIdProvider),
        chat: app.read(activeConversationProvider),
        temporary: app.read(temporaryChatEnabledProvider),
        provider: app.read(appSettingsProvider).directVoiceProvider,
      );
      addTearDown(() async {
        app.read(pendingFolderIdProvider.notifier).set(before.folder);
        app.read(activeConversationProvider.notifier).set(before.chat);
        app.read(temporaryChatEnabledProvider.notifier).set(before.temporary);
        await settings().setDirectVoiceProvider(before.provider);
      });
      app.read(activeConversationProvider.notifier).set(null);
      app.read(temporaryChatEnabledProvider.notifier).set(false);
      // The app's new chat, started in the folder "trips".
      app.read(pendingFolderIdProvider.notifier).set('trips');
      await settings().setDirectVoiceProvider(
        DirectVoiceProviderSettings(
          profileId: connectionId,
          transcriptionModel: 'whisper-1',
        ),
      );
    });

    Future<String> record(String? folder) async {
      final target = RecordingTarget(folderId: folder);
      final id = (await recordings.begin(target, sessionId: 'w')).id!;
      await recordings.append(
        RecordingChunk(id: id, pcm: base64Encode(pcm(0.5))),
      );
      await recordings.close(RecordingRef(id: id));
      addTearDown(
        () => recordings.discard(RecordingRef(id: id, folderId: folder)),
      );
      return id;
    }

    test("lists, reads, transcribes and discards the open new chat's "
        "draft in its folder, and no other's", () async {
      final trip = await record('trips');
      final elsewhere = await record(null);

      final listed = await open.list(const RecordingTarget(openChat: true));
      expect(listed.recordings.map((r) => r.id), [trip]);

      final routes = ProtocolByteRoutes(
        services: () => phone,
        media: MediaService(ownServer: () async => null),
      );
      Future<ByteResponse> fetch(String id) async => (await routes.handle(
        ByteRequest(
          method: 'GET',
          url: Uri(path: 'recordings/$id', query: 'openChat=1'),
          headers: const <String, String>{},
          read: () => const Stream<List<int>>.empty(),
        ),
      ))!;
      final wav = await fetch(trip);
      expect(wav.status, 200);
      expect((wav.body! as Uint8List).length, 44 + 16000);
      expect((await fetch(elsewhere)).status, 404);
      // A chat the app does not show: refused with its reason, as the call is.
      final closed = (await routes.handle(
        ByteRequest(
          method: 'GET',
          url: Uri(
            path: 'recordings/$trip',
            query: 'openChat=1&chatId=another',
          ),
          headers: const <String, String>{},
          read: () => const Stream<List<int>>.empty(),
        ),
      ))!;
      expect(
        jsonDecode(closed.body! as String),
        containsPair('args', <String, Object?>{'reason': 'closed'}),
      );

      final transcript = await open.transcribe(
        RecordingTranscribe(id: trip, openChat: true, modelId: modelId),
      );
      expect(transcript.text, 'A fake transcript.');
      await expectLater(
        open.transcribe(
          RecordingTranscribe(id: elsewhere, openChat: true, modelId: modelId),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.notFound,
          ),
        ),
      );

      final after = await open.discard(RecordingRef(id: trip, openChat: true));
      expect(after.recordings, isEmpty);
      // The no-folder draft's recording is still there.
      expect(
        (await recordings.list(const RecordingTarget())).recordings
            .map((r) => r.id),
        contains(elsewhere),
      );
    });

    test("leaves an empty recording out of the open chat's list, and only "
        'there', () async {
      const trips = RecordingTarget(folderId: 'trips');
      final empty = (await recordings.begin(trips, sessionId: 'w')).id!;
      addTearDown(() => recordings.close(RecordingRef(id: empty)));
      final kept = await record('trips');
      final discarded = await record('trips');
      Iterable<String> ids(RecordingList list) =>
          list.recordings.map((r) => r.id);

      expect(ids(await open.list(const RecordingTarget(openChat: true))), [
        kept,
        discarded,
      ]);
      expect(ids(await recordings.list(trips)), [empty, kept, discarded]);
      final after = await open.discard(
        RecordingRef(id: discarded, openChat: true),
      );
      expect(ids(after), [kept]);
    });

    test('a temporary or read-only open chat keeps none', () async {
      final app = runtime.container;
      app.read(temporaryChatEnabledProvider.notifier).set(true);
      expect(
        (await open.list(const RecordingTarget(openChat: true))).stored,
        isFalse,
      );
      app.read(temporaryChatEnabledProvider.notifier).set(false);
      // Another user's chat, shared with this one.
      final shared = Conversation(
        id: 'shared-sunset',
        title: 'Sunset',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
        userId: 'someone-else',
      );
      app.read(activeConversationProvider.notifier).set(shared);
      expect(
        (await open.list(
          const RecordingTarget(chatId: 'shared-sunset', openChat: true),
        )).stored,
        isFalse,
      );
    });

    test(
      'names only the chat the app has open, and no folder of its own',
      () async {
        await expectLater(
          open.list(const RecordingTarget(chatId: 'another', openChat: true)),
          throwsA(
            isA<RpcError>()
                .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
                .having((e) => e.args['reason'], 'reason', 'closed'),
          ),
        );
        await expectLater(
          open.list(const RecordingTarget(folderId: 'trips', openChat: true)),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.invalidParams,
            ),
          ),
        );
      },
    );

    test("a host that follows no app's chat refuses it", () async {
      final desk = services(sharesAppContainer: false).recordings;
      await expectLater(
        desk.list(const RecordingTarget(openChat: true)),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.unsupported,
          ),
        ),
      );
    });
  });
}

/// The system's recognizer as the phone's host offers it: one model,
/// nothing to download, and a reason when it cannot run.
final class _DeviceTranscriber extends LocalTranscriber {
  LocalTranscriptionUnavailable? reason;
  Object? failNext;

  /// When set, a transcription waits for it, once [entered] says it began.
  Completer<void>? hold;
  Completer<void> entered = Completer<void>();
  final List<Uint8List> heard = <Uint8List>[];
  final List<String?> askedFor = <String?>[];

  @override
  bool get available => true;

  @override
  bool get needsDownload => false;

  @override
  List<LocalSpeechModel> get models => const <LocalSpeechModel>[
    LocalSpeechModel(id: 'device', name: 'On this device', sizeBytes: 0),
  ];

  @override
  bool isDownloaded(String modelId) => true;

  @override
  int? receivedBytes(String modelId) => null;

  @override
  Future<void> download(
    String modelId, {
    required void Function() onProgress,
  }) async {}

  @override
  void delete(String modelId) {}

  @override
  void unload() {}

  @override
  Future<LocalTranscriptionUnavailable?> whyUnavailable(
    String? language,
  ) async {
    askedFor.add(language);
    return reason;
  }

  @override
  Future<String> transcribe(
    String modelId,
    Uint8List wav, {
    String? language,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await hold?.future;
    if (failNext case final error?) {
      failNext = null;
      throw error;
    }
    heard.add(wav);
    return 'Words said here.';
  }
}

/// Whisper with its models downloaded, which keeps what language it is told.
final class _Whisper extends LocalTranscriber {
  final List<String?> told = [];

  @override
  bool get available => true;

  @override
  List<LocalSpeechModel> get models => const [
    LocalSpeechModel(id: 'base', name: 'Base', sizeBytes: 1),
    LocalSpeechModel(
      id: 'base.en',
      name: 'Base (English)',
      sizeBytes: 1,
      englishOnly: true,
    ),
  ];

  @override
  bool isDownloaded(String modelId) => true;

  @override
  int? receivedBytes(String modelId) => null;

  @override
  Future<void> download(
    String modelId, {
    required void Function() onProgress,
  }) => throw UnimplementedError();

  @override
  void delete(String modelId) => throw UnimplementedError();

  @override
  void unload() {}

  @override
  Future<String> transcribe(
    String modelId,
    Uint8List wav, {
    String? language,
  }) async {
    told.add(language);
    return 'Herons.';
  }
}
