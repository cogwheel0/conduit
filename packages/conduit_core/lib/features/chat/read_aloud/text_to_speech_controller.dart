import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart'
    show stripAssistantContentPlaceholders;
import 'package:conduit_core/features/chat/views/transcript_actions.dart'
    show joinGroupedResponseText;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart'
    show chatVoiceModeControllerProvider;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/steady_stopwatch.dart';

import 'package:conduit_markdown/conduit_markdown.dart';

import 'spoken_word_estimate.dart';
import 'text_to_speech_service.dart';
import 'tts_manager.dart';

/// Whether the device engine reads aloud live, reporting each word as it
/// says it, rather than rendering audio clips the reading can scrub. The
/// phone renders clips (its bar seeks by time); the desktop speaks live
/// and moves from sentence to sentence. Server speech is clips either way.
final readAloudLiveDeviceSpeechProvider = Provider<bool>((ref) => false);

/// What reading [raw] (a reply's markdown) aloud says: the text without
/// markup, folded sections (thoughts, tool calls) or code fences' syntax.
String readAloudTextOf(String raw) {
  if (raw.trim().isEmpty) {
    return '';
  }

  final sanitized = ConduitMarkdownPreprocessor.sanitize(
    spokenAroundPluginDrawings(raw),
    wordsOnly: true,
  );
  final withoutDetails = withoutBlocks(sanitized, detailsBlocks);
  return ConduitMarkdownPreprocessor.cleanText(
    ConduitMarkdownPreprocessor.replyToSpeak(withoutDetails, growing: false),
  ).trim();
}

/// What reading the answer [messageIds] names in [messages] aloud says, as
/// an answer's footer reads it: the [version] shown in its place (an index
/// into its versions) or one message's text, without the placeholders older
/// streams left at its start, else a grouped response's rows joined as they
/// are stored, through [readAloudTextOf]. Empty when a message or the
/// version is not there.
String readAloudTextOfMessages(
  List<ChatMessage> messages,
  List<String> messageIds, {
  int? version,
}) {
  final byId = {for (final message in messages) message.id: message};
  final named = [for (final id in messageIds) byId[id]];
  if (named.isEmpty || named.contains(null)) return '';
  if (version != null) {
    final versions = named.length == 1 ? named.single!.versions : null;
    if (versions == null || version < 0 || version >= versions.length) {
      return '';
    }
    return readAloudTextOf(
      stripAssistantContentPlaceholders(versions[version].content),
    );
  }
  return readAloudTextOf(
    named.length == 1
        ? stripAssistantContentPlaceholders(named.single!.content)
        : joinGroupedResponseText([
            for (final message in named) message!.content,
          ]),
  );
}

/// Who wrote what is shown of answer [messageId] in [messages]: its
/// [version] (an index into its versions), or itself. A version can share the
/// answer's id and still have a model of its own.
AnswerWriter shownAnswerWriter(
  List<ChatMessage> messages,
  String messageId,
  int? version,
) {
  final answer = messages.firstWhere((m) => m.id == messageId);
  return version == null
      ? writerOf(answer)
      : writerOfVersion(answer.versions[version]);
}

enum TtsPlaybackStatus { idle, initializing, loading, speaking, paused, error }

enum ReadAloudToggle { start, stop, resume }

enum PlaybackAction { pause, resume, retry, stop }

class TextToSpeechState {
  final bool initialized;
  final bool available;
  final TtsPlaybackStatus status;
  final String? activeMessageId;

  /// The chat the reading's message belongs to, when the host names it.
  final String? activeChatId;
  final String? errorMessage;
  final Duration elapsed;
  final Duration duration;
  final bool canSeek;

  /// Whether the reading can move from sentence to sentence.
  final bool canSeekSentences;
  final bool seeking;
  final List<String> sentences;
  final List<int> sentenceOffsets; // start indices in full text
  final int activeSentenceIndex; // -1 when none
  // The word being spoken, as offsets in the active sentence: reported by the
  // device engine speaking live, estimated from the position for audio clips.
  final int? wordStartInSentence;
  final int? wordEndInSentence;

  const TextToSpeechState({
    this.initialized = false,
    this.available = false,
    this.status = TtsPlaybackStatus.idle,
    this.activeMessageId,
    this.activeChatId,
    this.errorMessage,
    this.elapsed = Duration.zero,
    this.duration = Duration.zero,
    this.canSeek = false,
    this.canSeekSentences = false,
    this.seeking = false,
    this.sentences = const [],
    this.sentenceOffsets = const [],
    this.activeSentenceIndex = -1,
    this.wordStartInSentence,
    this.wordEndInSentence,
  });

  bool get isSpeaking => status == TtsPlaybackStatus.speaking;
  bool get isBusy =>
      status == TtsPlaybackStatus.loading ||
      status == TtsPlaybackStatus.initializing;

  bool get hasPlayback =>
      status != TtsPlaybackStatus.idle && status != TtsPlaybackStatus.error;

  ReadAloudToggle toggleFor(String messageId) {
    if (!hasPlayback || activeMessageId != messageId) {
      return ReadAloudToggle.start;
    }
    return status == TtsPlaybackStatus.paused
        ? ReadAloudToggle.resume
        : ReadAloudToggle.stop;
  }

  bool get highlightsSentence =>
      activeMessageId != null &&
      activeSentenceIndex >= 0 &&
      hasPlayback &&
      status != TtsPlaybackStatus.initializing;

  PlaybackAction? get primaryAction {
    if (activeMessageId == null) return null;
    return switch (status) {
      TtsPlaybackStatus.idle => null,
      TtsPlaybackStatus.initializing ||
      TtsPlaybackStatus.loading => PlaybackAction.stop,
      TtsPlaybackStatus.speaking => PlaybackAction.pause,
      TtsPlaybackStatus.paused => PlaybackAction.resume,
      TtsPlaybackStatus.error => PlaybackAction.retry,
    };
  }

  bool get offersSkip =>
      activeMessageId != null && canSeek && hasPlayback && !isBusy;
  bool get offersScrubbing => offersSkip && duration > Duration.zero;

  /// Live speech has no clip duration. Estimate its progress from the
  /// sentence and the spoken word's UTF-16 end offset.
  double get progress {
    if (duration > Duration.zero) {
      return (elapsed.inMicroseconds / duration.inMicroseconds).clamp(0.0, 1.0);
    }
    if (sentences.isEmpty) return 0;
    final index = activeSentenceIndex;
    if (index < 0) return 0;
    if (index >= sentences.length) return 1;
    final length = sentences[index].length;
    final fraction = length == 0
        ? 0.0
        : (wordEndInSentence ?? 0).clamp(0, length) / length;
    return (index + fraction) / sentences.length;
  }

  TextToSpeechState copyWith({
    bool? initialized,
    bool? available,
    TtsPlaybackStatus? status,
    String? activeMessageId,
    bool clearActiveMessageId = false,
    String? activeChatId,
    String? errorMessage,
    bool clearErrorMessage = false,
    Duration? elapsed,
    Duration? duration,
    bool? canSeek,
    bool? canSeekSentences,
    bool? seeking,
    List<String>? sentences,
    List<int>? sentenceOffsets,
    int? activeSentenceIndex,
    bool clearWord = false,
    int? wordStartInSentence,
    int? wordEndInSentence,
  }) {
    return TextToSpeechState(
      initialized: initialized ?? this.initialized,
      available: available ?? this.available,
      status: status ?? this.status,
      activeMessageId: clearActiveMessageId
          ? null
          : activeMessageId ?? this.activeMessageId,
      // The chat goes with its message.
      activeChatId: clearActiveMessageId
          ? null
          : activeChatId ?? this.activeChatId,
      errorMessage: clearErrorMessage
          ? null
          : errorMessage ?? this.errorMessage,
      elapsed: elapsed ?? this.elapsed,
      duration: duration ?? this.duration,
      canSeek: canSeek ?? this.canSeek,
      canSeekSentences: canSeekSentences ?? this.canSeekSentences,
      seeking: seeking ?? this.seeking,
      sentences: sentences ?? this.sentences,
      sentenceOffsets: sentenceOffsets ?? this.sentenceOffsets,
      activeSentenceIndex: activeSentenceIndex ?? this.activeSentenceIndex,
      wordStartInSentence: clearWord
          ? null
          : (wordStartInSentence ?? this.wordStartInSentence),
      wordEndInSentence: clearWord
          ? null
          : (wordEndInSentence ?? this.wordEndInSentence),
    );
  }
}

/// The id Settings' Preview Voice is read under: the app's own sentence.
const kSpeechPreviewId = 'tts_preview';

class TextToSpeechController extends Notifier<TextToSpeechState> {
  /// How often audio clips publish their position and the word estimated
  /// from it.
  static const _audioProgressInterval = Duration(milliseconds: 150);

  late TextToSpeechService _service;
  bool _handlersBound = false;
  late Stopwatch _playbackClock;
  Timer? _playbackTicker;
  Future<bool>? _initializationFuture;
  int _requestEpoch = 0;

  /// The request that is not yet shown as loading. What the reading before it
  /// reports until then is not about it.
  int? _startingEpoch;
  bool get _starting => _startingEpoch == _requestEpoch;
  ({
    String messageId,
    String text,
    String? chatId,
    TtsVoiceSample? sample,
    AnswerOwner? owner,
  })?
  _lastRequest;
  Duration? _pendingSeek;

  @override
  TextToSpeechState build() {
    _playbackTicker?.cancel();
    _playbackClock = steadyStopwatch();
    _requestEpoch++;
    _lastRequest = null;
    _service = ref.watch(textToSpeechServiceProvider);

    if (!_handlersBound) {
      _handlersBound = true;
      _service.bindHandlers(
        onStart: _handleStart,
        onComplete: _handleCompletion,
        onCancel: _handleCancellation,
        onPause: _handlePause,
        onContinue: _handleContinue,
        onError: _handleError,
        onSentenceIndex: _handleSentenceIndex,
        onDeviceWordProgress: _handleDeviceWordProgress,
      );

      ref.onDispose(() {
        _stopPlaybackClock();
        unawaited(_service.stop());
      });
    }

    // Listen to settings changes and update TTS when initialized
    ref.listen<AppSettings>(appSettingsProvider, (previous, next) {
      if (_service.isInitialized && _service.isAvailable) {
        _service.updateSettings(
          voice: next.ttsVoice,
          serverVoice: next.ttsServerVoiceId,
          speed: next.ttsSpeed,
          pitch: next.ttsPitch,
          volume: next.ttsVolume,
          engine: next.ttsEngine,
        );
      }
    }, fireImmediately: false);

    return const TextToSpeechState();
  }

  Future<bool> _ensureInitialized() {
    final existing = _initializationFuture;
    if (existing != null) {
      return existing;
    }

    state = state.copyWith(
      status: TtsPlaybackStatus.initializing,
      clearErrorMessage: true,
    );

    final settings = ref.read(appSettingsProvider);
    final future = _service
        .initialize(
          deviceVoice: settings.ttsVoice,
          serverVoice: settings.ttsServerVoiceId,
          speed: settings.ttsSpeed,
          pitch: settings.ttsPitch,
          volume: settings.ttsVolume,
          engine: settings.ttsEngine,
        )
        .then((available) {
          if (!ref.mounted) {
            return available;
          }

          state = state.copyWith(
            initialized: true,
            available: available,
            status: _starting
                ? TtsPlaybackStatus.loading
                : TtsPlaybackStatus.idle,
          );
          return available;
        })
        .catchError((error, _) {
          if (!ref.mounted) {
            return false;
          }

          state = state.copyWith(
            initialized: true,
            available: false,
            status: TtsPlaybackStatus.error,
            errorMessage: error.toString(),
          );
          return false;
        });

    _initializationFuture = future;
    future.whenComplete(() {
      _initializationFuture = null;
    });

    return future;
  }

  /// The chat [readAloud] names for the reading it starts, and whose the
  /// answer is.
  String? _chatForNext;
  AnswerOwner? _ownerForNext;

  /// [toggleForMessage] for an answer in chat [chatId], which the reading
  /// keeps ([TextToSpeechState.activeChatId]): the desktop's playback bar
  /// shows in that chat only.
  Future<void> readAloud({
    required String messageId,
    required String text,
    required String chatId,
    AnswerOwner? owner,
  }) {
    _chatForNext = chatId;
    _ownerForNext = owner;
    return toggleForMessage(messageId: messageId, text: text);
  }

  /// [toggleForMessage] for answer [messageId] of the open chat as it is
  /// shown, whose words [text] are. [owner] is taken as it is pressed.
  Future<void> readShown({
    required String messageId,
    required AnswerOwner owner,
    required String text,
  }) {
    _ownerForNext = owner;
    return toggleForMessage(messageId: messageId, text: text);
  }

  /// Ends the reading of answer [messageId], also one still on its way, and
  /// leaves any other alone.
  Future<void> stopReading(String messageId) async {
    if (ref.mounted && state.activeMessageId == messageId) await stop();
  }

  static const _samplePrefix = 'tts_sample:';

  /// The voice list that asked for the last sample.
  Object? _sampleList;

  /// Says [text] in [voiceId] (null: the engine's default) without choosing
  /// it, or stops it while it does. It is a reading as any other: the next one
  /// ends it. Asked for from [list], the only one that ends it as it closes
  /// ([stopVoiceSample]). Not while a call has the speech
  /// ([voiceSamplesAllowedProvider]).
  Future<void> toggleVoiceSample({
    required String? voiceId,
    required String text,
    required Object list,
  }) async {
    if (!ref.read(voiceSamplesAllowedProvider)) return;
    final messageId = '$_samplePrefix${voiceId ?? ''}';
    if (state.hasPlayback && state.activeMessageId == messageId) return stop();
    _sampleList = list;
    return toggleForMessage(
      messageId: messageId,
      text: text,
      sample: (voice: voiceId),
    );
  }

  /// Ends the sample [list] asked for, also one still on its way, and leaves
  /// any other reading alone.
  Future<void> stopVoiceSample(Object list) async {
    if (!ref.mounted || !identical(list, _sampleList)) return;
    if (state.activeMessageId?.startsWith(_samplePrefix) ?? false) await stop();
  }

  /// Reads [text], or stops or resumes it. The server that may be given it is
  /// the one of the answer's owner ([readAloud], [readShown]), while the owner's
  /// accounts are in charge; once they are not, nobody reads it. The app's own
  /// sentence goes to the selected model's. Nothing else is given to a server.
  Future<void> toggleForMessage({
    required String messageId,
    required String text,
    TtsVoiceSample? sample,
  }) async {
    final chatId = _chatForNext;
    final owner = _ownerForNext;
    _chatForNext = null;
    _ownerForNext = null;
    switch (state.toggleFor(messageId)) {
      case ReadAloudToggle.resume:
        await resume();
        return;
      case ReadAloudToggle.stop:
        await stop();
        return;
      case ReadAloudToggle.start:
        break;
    }

    if (text.trim().isEmpty) {
      return;
    }

    final epoch = ++_requestEpoch;
    _startingEpoch = epoch;
    _lastRequest = (
      messageId: messageId,
      text: text,
      chatId: chatId,
      sample: sample,
      owner: owner,
    );
    _pendingSeek = null;
    state = state.copyWith(activeMessageId: messageId, activeChatId: chatId);
    // The device's engine first: only where a server is to speak is anybody
    // asked whose it is, which may take a request.
    _service.speakAs(null);
    final ready = await _ensureInitialized();
    if (!ref.mounted || epoch != _requestEpoch) return;
    final failed = !ready && state.status == TtsPlaybackStatus.error;
    bool anothers() => owner != null && !owner.isCurrent(ref.read);
    ServerSpeechProvider? speech;
    if (!failed && _service.mayUseServer && !anothers()) {
      // This can take a while: the reading before it, its words and its time
      // don't stand for this one meanwhile.
      if (!await _stopPlayback(epoch)) return;
      state = state.copyWith(
        elapsed: Duration.zero,
        duration: Duration.zero,
        canSeek: false,
        canSeekSentences: false,
        seeking: false,
        sentences: const [],
        sentenceOffsets: const [],
        activeSentenceIndex: -1,
        clearWord: true,
      );
      try {
        speech = await _speakerOf(messageId, sample, owner);
        if (!ref.mounted || epoch != _requestEpoch) return;
        _service.speakAs(speech);
        // How that server speaks: its default voice, and where it splits.
        if (speech != null) await _service.reloadBackendConfig();
      } catch (_) {
        // Nobody can say whose it is: the device says it. Or that server does
        // as far as is known of it.
      }
      if (!ref.mounted || epoch != _requestEpoch) return;
    }
    void refuse(String why) {
      _startingEpoch = null;
      state = state.copyWith(
        status: TtsPlaybackStatus.error,
        errorMessage: why,
        activeMessageId: messageId,
      );
    }

    if (failed ||
        !_service.deviceEngineAvailable && speech?.canSynthesize != true) {
      return refuse('Text-to-speech unavailable');
    }

    // Finish the previous cancellation before publishing the playing state;
    // its callback clears the active message id (issue #709).
    if (!await _stopPlayback(epoch)) return;
    _lastRequest = (
      messageId: messageId,
      text: text,
      chatId: chatId,
      sample: sample,
      owner: owner,
    );
    // Last, as the reading before this one can take a while to stop.
    if (anothers()) return refuse('The account changed');

    _playbackClock.reset();

    // Prepare sentence split for highlighting
    final cleanText = ConduitMarkdownPreprocessor.cleanText(text);
    final seekable =
        !(ref.read(readAloudLiveDeviceSpeechProvider) &&
            !_service.prefersServerEngine);
    final sentences = _service.splitTextForSpeech(
      cleanText,
      seekable: seekable,
    );
    final offsets = _computeOffsets(cleanText, sentences);

    _startingEpoch = null;
    state = state.copyWith(
      // Its own server may speak where the selected model's can't.
      available: true,
      status: TtsPlaybackStatus.loading,
      elapsed: Duration.zero,
      duration: Duration.zero,
      canSeek: false,
      canSeekSentences: false,
      seeking: false,
      activeMessageId: messageId,
      activeChatId: chatId,
      clearErrorMessage: true,
      sentences: sentences,
      sentenceOffsets: offsets,
      activeSentenceIndex: sentences.isEmpty ? -1 : 0,
      clearWord: true,
    );

    try {
      // Convert markdown to clean text for TTS
      if (cleanText.isEmpty) {
        // No speakable content
        if (!ref.mounted) {
          return;
        }
        _lastRequest = null;
        state = state.copyWith(
          status: TtsPlaybackStatus.idle,
          clearActiveMessageId: true,
        );
        return;
      }

      // Again, as a call may have named its own during the waits.
      _service.speakAs(speech);
      await _service.speak(cleanText, seekable: seekable, sample: sample);
      if (!ref.mounted || epoch != _requestEpoch) {
        return;
      }
      if (state.status == TtsPlaybackStatus.loading) {
        state = state.copyWith(
          status: TtsPlaybackStatus.speaking,
          canSeek: _service.canSeek,
          canSeekSentences: _sentenceSeekable,
        );
      }
    } catch (e) {
      if (!ref.mounted || epoch != _requestEpoch) {
        return;
      }
      _handleError(e.toString());
    }
  }

  List<int> _computeOffsets(String source, List<String> sentences) {
    if (sentences.isEmpty) return const [];
    final offsets = <int>[];
    var cursor = 0;
    for (final sentence in sentences) {
      final chunk = sentence.trim();
      if (chunk.isEmpty) {
        offsets.add(cursor);
        continue;
      }
      final index = source.indexOf(chunk, cursor);
      if (index == -1) {
        offsets.add(cursor);
        cursor += chunk.length;
      } else {
        offsets.add(index);
        cursor = index + chunk.length;
      }
    }
    return offsets;
  }

  Future<void> pause() async {
    if (!state.initialized || !state.available) {
      return;
    }
    final epoch = _requestEpoch;
    try {
      await _service.pause();
      if (ref.mounted &&
          epoch == _requestEpoch &&
          state.seeking &&
          (state.status == TtsPlaybackStatus.speaking ||
              state.status == TtsPlaybackStatus.paused)) {
        _handlePause(userInitiated: true);
      }
    } catch (error) {
      if (ref.mounted && epoch == _requestEpoch) {
        _handleError(error.toString());
      }
    }
  }

  Future<void> resume() async {
    if (!state.initialized || !state.available) {
      return;
    }
    final epoch = _requestEpoch;
    try {
      await _service.resume();
    } catch (e) {
      if (!ref.mounted || epoch != _requestEpoch) {
        return;
      }
      _handleError(e.toString());
    }
  }

  Future<void> stop() async {
    final epoch = ++_requestEpoch;
    _pendingSeek = null;
    if (!await _stopPlayback(epoch)) return;
    _lastRequest = null;
    _playbackClock.reset();
    state = state.copyWith(
      status: TtsPlaybackStatus.idle,
      elapsed: Duration.zero,
      canSeek: false,
      canSeekSentences: false,
      seeking: false,
      clearActiveMessageId: true,
      clearErrorMessage: true,
    );
  }

  Future<void> retry() async {
    final request = _lastRequest;
    if (state.status != TtsPlaybackStatus.error || request == null) return;
    _chatForNext = request.chatId;
    _ownerForNext = request.owner;
    await toggleForMessage(
      messageId: request.messageId,
      text: request.text,
      sample: request.sample,
    );
  }

  Future<ServerSpeechProvider?> _speakerOf(
    String messageId,
    TtsVoiceSample? sample,
    AnswerOwner? owner,
  ) async {
    if (owner != null) return owner.speech(ref.container);
    return sample != null || messageId == kSpeechPreviewId
        ? ref.read(serverSpeechProviderProvider)
        : null;
  }

  Future<bool> _stopPlayback(int epoch) async {
    try {
      await _service.stop();
    } catch (error) {
      if (ref.mounted && epoch == _requestEpoch) {
        _handleError(error.toString());
      }
      return false;
    }
    // The stopped reading's last event is delivered a microtask later. Heard
    // after the next reading is shown, it would clear that one.
    await null;
    return ref.mounted && epoch == _requestEpoch;
  }

  Future<void> skip(Duration offset) =>
      _seek(() => _service.seekRelative(offset));

  /// Moves the reading to [position], as when scrubbing. A position asked
  /// for while a seek runs replaces any earlier one and follows it.
  Future<void> seekTo(Duration position) async {
    if (state.seeking) {
      _pendingSeek = position;
      return;
    }
    await _seek(() => _service.seekTo(position));
    final pending = _pendingSeek;
    _pendingSeek = null;
    if (pending != null && ref.mounted) await seekTo(pending);
  }

  /// Whether the reading can move from sentence to sentence: a live device
  /// reading asks its engine; clips can once they are seekable.
  bool get _sentenceSeekable => ref.read(readAloudLiveDeviceSpeechProvider)
      ? _service.canSeekChunks
      : _service.canSeek;

  /// Moves the reading to the start of sentence [index]: what clicking a
  /// sentence does. A paused reading stays paused there.
  Future<void> seekToSentence(int index) async {
    if (state.seeking ||
        state.isBusy ||
        state.activeMessageId == null ||
        !_sentenceSeekable ||
        state.sentences.isEmpty) {
      return;
    }
    final target = index.clamp(0, state.sentences.length - 1);
    final epoch = _requestEpoch;
    final message = state.activeMessageId;
    state = state.copyWith(seeking: true);
    try {
      final moved = await _service.seekToChunk(target);
      if (ref.mounted &&
          epoch == _requestEpoch &&
          state.activeMessageId == message &&
          moved != null) {
        state = state.copyWith(
          activeSentenceIndex: moved,
          clearWord: true,
          elapsed: _service.playbackPosition ?? state.elapsed,
          duration: _service.playbackDuration ?? state.duration,
        );
      }
    } catch (error) {
      if (ref.mounted && epoch == _requestEpoch) {
        _handleError(error.toString());
      }
    } finally {
      if (ref.mounted && epoch == _requestEpoch) {
        state = state.copyWith(
          seeking: false,
          canSeek: _service.canSeek,
          canSeekSentences: _sentenceSeekable,
        );
      }
    }
  }

  /// Moves [delta] sentences on (back when negative): Next and Previous
  /// Sentence. Past the last sentence there is nowhere to go.
  Future<void> skipSentences(int delta) async {
    final current = state.activeSentenceIndex;
    if (current < 0) return;
    final target = current + delta;
    if (target >= state.sentences.length) return;
    await seekToSentence(target < 0 ? 0 : target);
  }

  Future<void> _seek(Future<Duration?> Function() seek) async {
    if (!state.canSeek || state.seeking || state.isBusy) return;
    final epoch = _requestEpoch;
    final message = state.activeMessageId;
    state = state.copyWith(seeking: true);
    try {
      final position = await seek();
      if (ref.mounted &&
          epoch == _requestEpoch &&
          state.activeMessageId == message &&
          position != null) {
        state = state.copyWith(
          elapsed: position,
          duration: _service.playbackDuration ?? Duration.zero,
        );
        if (!_service.reportsSpokenWords) {
          final word = _estimatedWord();
          state = state.copyWith(
            wordStartInSentence: word?.start,
            wordEndInSentence: word?.end,
          );
        }
      }
    } catch (error) {
      if (ref.mounted && epoch == _requestEpoch) {
        _handleError(error.toString());
      }
    } finally {
      if (ref.mounted && epoch == _requestEpoch) {
        state = state.copyWith(
          seeking: false,
          canSeek: _service.canSeek,
          canSeekSentences: _sentenceSeekable,
        );
      }
    }
  }

  void _startPlaybackClock() {
    if (state.activeMessageId == null || _playbackClock.isRunning) return;
    _playbackClock.start();
    // The device engine speaking live reports each word itself. Audio clips
    // report none, so they are followed closely enough to estimate the word.
    final interval = _service.reportsSpokenWords
        ? const Duration(seconds: 1)
        : _audioProgressInterval;
    _playbackTicker = Timer.periodic(interval, (_) => _publishProgress());
  }

  /// Publishes the playback position and, for audio clips, the word
  /// estimated from it.
  void _publishProgress() {
    if (!ref.mounted) return;
    final word = _service.reportsSpokenWords ? null : _estimatedWord();
    state = state.copyWith(
      elapsed: _service.playbackPosition ?? _playbackClock.elapsed,
      duration: _service.playbackDuration ?? Duration.zero,
      wordStartInSentence: word?.start,
      wordEndInSentence: word?.end,
    );
  }

  /// The word of the active sentence at the clip's position, weighted by
  /// characters; null while the clip and the sentence disagree.
  ({int start, int end})? _estimatedWord() {
    final progress = _service.chunkProgress;
    final index = state.activeSentenceIndex;
    if (progress == null ||
        progress.index != index ||
        index < 0 ||
        index >= state.sentences.length) {
      return null;
    }
    return estimateSpokenWord(
      state.sentences[index],
      progress.position.inMicroseconds / progress.duration.inMicroseconds,
    );
  }

  void _stopPlaybackClock() {
    _playbackClock.stop();
    _playbackTicker?.cancel();
    _playbackTicker = null;
  }

  void _handleStart() {
    if (!ref.mounted) {
      return;
    }
    state = state.copyWith(
      status: TtsPlaybackStatus.speaking,
      canSeek: _service.canSeek,
      canSeekSentences: _sentenceSeekable,
    );
    _startPlaybackClock();
  }

  void _handleCompletion() {
    if (!ref.mounted) {
      return;
    }
    _stopPlaybackClock();
    if (_starting) return;
    _lastRequest = null;
    state = state.copyWith(
      status: TtsPlaybackStatus.idle,
      clearActiveMessageId: true,
    );
  }

  void _handleCancellation() {
    if (!ref.mounted) {
      return;
    }
    _stopPlaybackClock();
    if (_starting) return;
    state = state.copyWith(
      status: TtsPlaybackStatus.idle,
      clearActiveMessageId: true,
    );
  }

  void _handlePause({bool userInitiated = false}) {
    if (!ref.mounted || (state.seeking && !userInitiated)) {
      return;
    }
    _stopPlaybackClock();
    state = state.copyWith(
      status: TtsPlaybackStatus.paused,
      elapsed: _service.playbackPosition ?? _playbackClock.elapsed,
      duration: _service.playbackDuration ?? Duration.zero,
    );
  }

  void _handleContinue() {
    if (!ref.mounted) {
      return;
    }
    state = state.copyWith(
      status: TtsPlaybackStatus.speaking,
      canSeek: _service.canSeek,
      canSeekSentences: _sentenceSeekable,
    );
    _startPlaybackClock();
  }

  void _handleError(String message) {
    if (!ref.mounted) {
      return;
    }
    _stopPlaybackClock();
    state = state.copyWith(
      status: TtsPlaybackStatus.error,
      errorMessage: message,
      activeMessageId: _lastRequest?.messageId,
      clearActiveMessageId: _lastRequest == null,
    );
  }

  void _handleSentenceIndex(int index) {
    if (!ref.mounted) return;
    final clamped = index.clamp(
      -1,
      state.sentences.isEmpty ? -1 : state.sentences.length - 1,
    );
    state = state.copyWith(
      activeSentenceIndex: clamped,
      // clear per-word highlight when sentence switches (server or device)
      clearWord: true,
      canSeekSentences: _sentenceSeekable,
    );
  }

  void _handleDeviceWordProgress(int start, int end) {
    if (!ref.mounted) return;
    // Word progress offsets are relative to the current chunk/sentence being
    // spoken, NOT the full original text. TtsChunkStarted already sets the
    // correct activeSentenceIndex, so we only update word highlighting here.
    state = state.copyWith(
      wordStartInSentence: start.clamp(0, 1 << 20),
      wordEndInSentence: end.clamp(0, 1 << 20),
    );
  }
}

final textToSpeechServiceProvider = Provider<TextToSpeechService>((ref) {
  BackendConfig? readBackendConfig() {
    return ref
        .read(backendConfigProvider)
        .maybeWhen(data: (value) => value, orElse: () => null);
  }

  final service = TextToSpeechService(
    selectedSpeech: () => ref.read(serverSpeechProviderProvider),
    backendConfig: readBackendConfig(),
    loadBackendConfig: () async {
      await ref.read(backendConfigProvider.notifier).refresh();
      return readBackendConfig();
    },
  );
  ref.listen(backendConfigProvider, (_, next) {
    service.setBackendConfig(
      next.maybeWhen(data: (value) => value, orElse: () => null),
    );
  });
  ref.onDispose(() {
    unawaited(service.dispose());
  });
  return service;
});

final textToSpeechControllerProvider =
    NotifierProvider<TextToSpeechController, TextToSpeechState>(
      TextToSpeechController.new,
    );

/// The voice sample asked for last: [voiceId] while it plays or is on its way,
/// null for the engine's default; or that it [failed].
typedef VoiceSampleState = ({bool playing, bool failed, String? voiceId});

/// Whether a voice sample may play: not during a call, which would lose its
/// speech to it and take the sample's end for its own.
final voiceSamplesAllowedProvider = Provider<bool>(
  (ref) => !ref.watch(
    chatVoiceModeControllerProvider.select((call) => call.isActive),
  ),
);

/// Null when no sample plays and none failed.
final voiceSampleProvider = Provider<VoiceSampleState?>((ref) {
  final (id, status) = ref.watch(
    textToSpeechControllerProvider.select(
      (reading) => (reading.activeMessageId, reading.status),
    ),
  );
  const prefix = TextToSpeechController._samplePrefix;
  if (id == null || !id.startsWith(prefix)) return null;
  final voice = id.substring(prefix.length);
  final failed = status == TtsPlaybackStatus.error;
  return (
    playing: !failed && status != TtsPlaybackStatus.idle,
    failed: failed,
    voiceId: voice.isEmpty ? null : voice,
  );
});
