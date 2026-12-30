part of 'chat_page_compare_test.dart';

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  _Messages([this.initial = const <ChatMessage>[]]);

  final List<ChatMessage> initial;

  @override
  List<ChatMessage> build() => initial;
}

class _PickedTools extends SelectedToolIds {
  _PickedTools(this.ids);

  final List<String> ids;

  @override
  List<String> build() => ids;
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Advanced extends AppSettingsNotifier {
  @override
  AppSettings build() =>
      const AppSettings(sendOnEnter: true, advancedFeaturesEnabled: true);
}

class _Personalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _IdleDirectDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

class _FixedDirectProfiles extends DirectConnectionProfilesController {
  _FixedDirectProfiles(this.profile);

  final DirectConnectionProfile profile;

  @override
  Future<List<DirectConnectionProfile>> build() async => [profile];
}

class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

FileUploadState _dataImageUpload(String name) {
  final dataUrl = 'data:image/png;base64,${base64Encode([1, 2, 3])}';
  return FileUploadState(
    file: File('${Directory.systemTemp.path}/sendpath-$name'),
    fileName: name,
    fileSize: 3,
    progress: 1,
    status: FileUploadStatus.completed,
    fileId: dataUrl,
    isImage: true,
    base64DataUrl: dataUrl,
  );
}

/// A file gone from the device, which it says once [answer] completes: the
/// real disk can answer after the test has looked.
class _GoneFile extends Fake implements File {
  final answer = Completer<void>();
  bool asked = false;

  @override
  String get path => '/sendpath/private/pond.txt';

  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    asked = true;
    await answer.future;
    throw FileSystemException('Cannot open file', path);
  }
}

FileUploadState _upload(
  String name, {
  required FileUploadStatus status,
  String? fileId,
  File? file,
}) => FileUploadState(
  file: file ?? File('${Directory.systemTemp.path}/sendpath-$name'),
  fileName: name,
  fileSize: 1,
  progress: status == FileUploadStatus.completed ? 1 : 0.5,
  status: status,
  fileId: fileId,
);

/// The composer's tray, starting with [initial].
class _Tray extends AttachedFilesNotifier {
  _Tray(this.initial);

  final List<FileUploadState> initial;

  @override
  List<FileUploadState> build() => initial;

  void put(FileUploadState file) => state = [...state, file];
}

class _NoDrainEngine extends SyncEngine {
  _NoDrainEngine({this.hold = false});
  final bool hold;
  final gate = Completer<void>();

  /// Completes once a drain was asked for.
  final asked = Completer<void>();
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    if (!asked.isCompleted) asked.complete();
    if (hold) await gate.future;
  }

  // A pull drains too, and would arm a retry that nothing cancels: the real
  // engine's build, left out here, is what ends it with the container.
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  @override
  Future<void> drainOutbox() async {}
}

/// The Hermes service in use, switched by a test.
final class _HermesService extends Notifier<HermesBackendService?> {
  _HermesService(this.initial);

  final HermesBackendService initial;

  @override
  HermesBackendService? build() => initial;

  void use(HermesBackendService service) => state = service;
}

final _hermesService = NotifierProvider<_HermesService, HermesBackendService?>(
  () => throw StateError('overridden by the test'),
);

/// Answers the settings read an admission makes, without a network.
class _QuietApi extends ApiService {
  _QuietApi({required super.serverConfig, required super.workerManager});

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}

/// A server drain that sends nothing: the turn stays exactly as admitted.

class _WaitingDirectAdapter implements DirectProviderAdapter {
  StreamController<DirectStreamEvent> events =
      StreamController<DirectStreamEvent>();
  Completer<void> done = Completer<void>();
  Completer<void> asked = Completer<void>();
  var runs = 0;

  void prepareNextRun() {
    events = StreamController<DirectStreamEvent>();
    done = Completer<void>();
    asked = Completer<void>();
  }

  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    runs++;
    if (!asked.isCompleted) asked.complete();
    return DirectCompletionRun(
      id: 'run-$runs',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: events.stream,
      cancelToken: CancelToken(),
      done: done.future,
    );
  }

  Future<void> finish() async {
    await events.close();
    if (!done.isCompleted) done.complete();
  }
}

class _WaitingDesktopHermesApi extends HermesApiService
    implements HermesDesktopTurnService {
  _WaitingDesktopHermesApi()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.test',
          mode: HermesBackendMode.desktopGateway,
        ),
        dio: Dio(),
      );

  final events = StreamController<HermesRunEvent>();
  final asked = Completer<void>();

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) async => 'desktop-session-1';

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    if (!asked.isCompleted) asked.complete();
    return HermesResponseStream(events: events.stream);
  }
}
