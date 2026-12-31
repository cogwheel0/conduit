part of '../modern_chat_input_dictation_test.dart';

/// The chat the composer holds, which a test can switch.
final _draftOwner = NotifierProvider<_DraftOwner, ComposerDraftContext>(
  () => throw UnimplementedError(),
);

ComposerDraftContext _newChatOf(ComposerDraftStore store) => (
  owner: (
    backend: 'example',
    account: 'paper',
    principal: 'reader',
    session: null,
  ),
  scope: 'new:',
  chatId: '',
  store: store,
  temporary: false,
);

class _DraftOwner extends Notifier<ComposerDraftContext> {
  _DraftOwner(this._first);

  final ComposerDraftContext _first;

  @override
  ComposerDraftContext build() => _first;

  void show(ComposerDraftContext next) => state = next;
}

class _TakesSpeech extends Fake implements ServerSpeechProvider {
  @override
  ServerSpeechSource get source => ServerSpeechSource.direct;

  @override
  bool get canTranscribe => true;
}

/// The app's own service, over an Android recognizer that takes some audio
/// and then fails with [code].
class _FailingRecognizerInput extends VoiceInputService {
  _FailingRecognizerInput(String code, {required bool server})
    : this._(code, _FailingRecognizer(), server);
  _FailingRecognizerInput._(this.code, this._recognizer, bool server)
    : super(
        nativeStt: _recognizer,
        serverSpeech: () => server ? _TakesSpeech() : null,
      );

  final String code;
  final _FailingRecognizer _recognizer;

  Future<void> get started => _recognizer.started.future;
  Future<void> get startedAgain => _recognizer.startedAgain.future;

  /// Holds the answer about permissions; [refusalAsked] says it was asked.
  Completer<void>? refusalGate;
  final refusalAsked = Completer<void>();

  /// Until the failed listen is over, its recording closed.
  Future<void> get stopped => textStream.drain<void>().catchError((Object _) {});

  void fail() => _recognizer.events
    ..add(NativeSttEvent(type: 'audio', pcm: Uint8List(640)))
    ..add(NativeSttEvent(type: 'error', code: code));

  @override
  PhoneVoiceHost get host => PhoneVoiceHost.android;
  @override
  Future<bool> checkPermissions() async => true;
  @override
  Future<VoiceInputRefusal?> refusal() async {
    if (!refusalAsked.isCompleted) refusalAsked.complete();
    await refusalGate?.future;
    return null;
  }
}

class _FailingRecognizer extends _RefusedRecognizer {
  _FailingRecognizer() : super(missing: false);

  final events = StreamController<NativeSttEvent>.broadcast();
  final started = Completer<void>();
  final startedAgain = Completer<void>();

  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = false,
    bool emitAudio = false,
  }) async {
    (started.isCompleted ? startedAgain : started).complete();
    return events.stream;
  }
}

/// The app's own service, over a recognizer iOS refuses, or with none.
class _RefusedRecognizerInput extends VoiceInputService {
  _RefusedRecognizerInput({this.missing = false})
    : super(nativeStt: _RefusedRecognizer(missing: missing));

  final bool missing;

  @override
  PhoneVoiceHost get host => PhoneVoiceHost.ios;
  @override
  Future<bool> checkPermissions() async => true;
  @override
  Future<VoiceInputRefusal?> refusal() async =>
      missing ? null : VoiceInputRefusal.speechRecognition;
}

class _RefusedRecognizer extends Fake implements NativeSttService {
  _RefusedRecognizer({required this.missing});

  final bool missing;

  @override
  bool get isSupportedPlatform => true;
  @override
  bool get audioRecoverySupported => true;
  @override
  Future<NativeSttAvailability> checkAvailability({
    String? localeId,
    bool allowOnlineFallback = false,
  }) async => NativeSttAvailability(available: !missing);
  @override
  Future<NativeSttLocales> getLocales({String? deviceLocaleId}) async =>
      const NativeSttLocales(locales: []);
  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = false,
    bool emitAudio = false,
  }) async =>
      throw const NativeSttException('Speech recognition permission was not granted');
  @override
  Future<void> stopListening() async {}
}

/// Server dictation: no text while recording; stopping hands the speech to
/// the server, and its transcript reaches the listener before the stop
/// returns, as [VoiceInputService.stopListening] does.
class _DictatingVoiceInput extends VoiceInputService {
  StreamController<String>? _run;

  /// Listening fails to start with this, the person having refused
  /// [refused] in Settings.
  Object? beginError;
  VoiceInputRefusal? refused;
  int settingsOpened = 0;

  @override
  Future<VoiceInputRefusal?> refusal() async => refused;

  @override
  Future<bool> openSystemSettings() async {
    settingsOpened++;
    return true;
  }

  /// Another listen still has the microphone.
  bool busy = false;

  @override
  Future<Stream<String>> beginComposer(VoiceInputRecording sink) async =>
      busy ? throw const RecorderBusy() : await super.beginComposer(sink);

  String? transcriptOnStop;
  int stopCalls = 0;
  VoiceInputRecording? recording;
  Uint8List? tailOnStop;
  final recordingReady = Completer<void>();
  final stopped = Completer<void>();

  /// Holds the stop open, like a transcription still on its way.
  Completer<void>? stopGate;

  bool get listening => _run != null;

  /// A partial result while listening.
  void say(String text) => _run?.add(text);

  /// The listen ends by itself, after a pause or at its time limit.
  void end({bool complete = true, bool atLimit = false}) {
    _complete = complete;
    _atLimit = atLimit;
    unawaited(_run?.close());
    _run = null;
  }

  void fail(Object error) {
    _run?.addError(error);
    end();
  }

  bool _complete = true;
  bool _atLimit = false;

  @override
  bool get heardToTheEnd => _complete;

  @override
  bool get endedAtLimit => _atLimit;

  int cancelCalls = 0;

  @override
  Future<void> cancelListening() async {
    cancelCalls++;
    final run = _run;
    _run = null;
    await run?.close();
  }

  @override
  bool get isSupportedPlatform => true;

  @override
  bool get recordingRecoverySupported => true;

  int initializeCalls = 0;

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async {
    initializeCalls++;
    return true;
  }

  @override
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    if (beginError case final error?) throw error;
    final run = StreamController<String>.broadcast();
    _run = run;
    this.recording = recording;
    if (!recordingReady.isCompleted) recordingReady.complete();
    return run.stream;
  }

  @override
  Future<void> stopListening() async {
    stopCalls++;
    final run = _run;
    _run = null;
    if (run == null) return;
    await stopGate?.future;
    if (tailOnStop case final tail?) recording?.add(tail);
    final transcript = transcriptOnStop;
    if (transcript != null) run.add(transcript);
    await run.close();
    if (!stopped.isCompleted) stopped.complete();
  }

  @override
  Future<void> dispose() async {}
}

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model build() => model;
}

Conversation _stored(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: id,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
);

final class _Active extends ActiveConversationNotifier {
  _Active(this.id);

  final String id;

  @override
  Conversation? build() => _stored(id);
}

final class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const <ChatMessage>[];
}

final class _NotTemporary extends TemporaryChatEnabled {
  @override
  bool build() => false;
}

final class _WebSearchOff extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _ImageGenerationOff extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _Models extends Models {
  _Models(this.listed);

  final List<Model> listed;

  @override
  Future<List<Model>> build() async => listed;
}

final class _AutoSend extends DictationAutoSend {
  _AutoSend(this.on);

  final bool on;

  @override
  bool build() => on;
}

const ComposerBusyFacts _idle = (
  answering: false,
  stop: false,
  queue: false,
  hermes: ComposerBusyHermes.none,
);
const ComposerBusyFacts _answering = (
  answering: true,
  stop: true,
  queue: true,
  hermes: ComposerBusyHermes.none,
);

final _busy = NotifierProvider<_Busy, ComposerBusyFacts>(_Busy.new);

class _Busy extends Notifier<ComposerBusyFacts> {
  @override
  ComposerBusyFacts build() => _idle;

  void become(ComposerBusyFacts next) => state = next;
}

/// Takes what is queued, as while an answer runs.
class _Queue extends ChatDraftQueueController {
  final queued = <String>[];

  @override
  QueuedChatDraft? enqueue(String text, {Model? model, bool alone = false}) {
    queued.add(text);
    return null;
  }
}

class _CoveringPage extends Fake implements NativeChatPageLink {
  @override
  NativeComposerPort? composer;
  @override
  bool get covered => true;

  /// Runs before the page is asked to send: what happens until it can.
  VoidCallback? meanwhile;
  final sent = <String>[];
  @override
  void sendDictation(String? Function() words) {
    meanwhile?.call();
    if (words() case final text?) sent.add(text);
  }
  @override
  bool composerNotice(
    String message, {
    String? action,
    void Function()? onAction,
  }) => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Settings extends AppSettingsNotifier {
  _Settings({this.holds = false});

  final bool holds;

  @override
  AppSettings build() => AppSettings(sendOnEnter: true, voiceHoldToTalk: holds);
}

final class _Personalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

final class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

/// Holds each draft save open while [gate] is pending.
final class _HeldDraftStore extends ComposerDraftStore {
  _HeldDraftStore(super.database);

  Completer<void>? gate;

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) async {
    await gate?.future;
    return super.saveOver(scope, chatId, content, instead: instead);
  }
}

class _PageApi implements NativeChatPageHostApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

final _noHandOffs = NativeChatPageHandOffs(
  openSidebar: () {},
  dragSidebar: () => false,
  pickModel: () {},
  newChat: () {},
  openSettings: () {},
  openComputer: () {},
  resolveChat: (_) => null,
  openChat: (_) async {},
  applyDraft: (_, _) => false,
  openAttachments: () {},
  startDictation: () {},
  stopDictation: () {},
  cancelDictation: () {},
  sendStarted: (_, _, {required queued}) {},
  sendSettled: (_, _) {},
  runAttachAction: (_) {},
  attachFiles: (_, _, _, _) {},
  pasteImages: (_, _, _) {},
  removeAttachment: (_) {},
  attachWebPage: (_, _) async => null,
  readAloud: (_, _) => false,
  stopReadAloud: () {},
  startVoiceCall: () {},
  keepReadingPosition: (_) {},
);

/// Holds a recording's start open while its gate is pending.
final class _HeldRecordingStore extends ComposerDraftStore {
  _HeldRecordingStore(this._database) : super(_database);

  final AppDatabase _database;
  late final held = _HeldRecordings(_database);

  @override
  ComposerRecordingStore get recordings => held;
}

final class _HeldRecordings extends ComposerRecordingStore {
  _HeldRecordings(super.database);

  Completer<void>? gate;

  @override
  Future<ComposerRecordingWriter> begin({
    required String id,
    required String scope,
    required String chatId,
    required void Function() onFailure,
  }) async {
    await gate?.future;
    return super.begin(
      id: id,
      scope: scope,
      chatId: chatId,
      onFailure: onFailure,
    );
  }
}

/// Records the composer's listings of the attach panel, by action id.
class _ListingPage extends NativeChatPage {
  _ListingPage() : super(api: _PageApi());

  final listed = <List<String>>[];

  @override
  void composerAttach(
    List<PlatformKeyboardAttachmentActionConfig>? actions,
    List<PlatformNativeChatTrayItem>? tray,
  ) {
    if (actions != null) listed.add([for (final a in actions) a.id]);
  }
}

final class _NotesOn extends NotesFeatureEnabledNotifier {
  @override
  bool build() => true;
}
