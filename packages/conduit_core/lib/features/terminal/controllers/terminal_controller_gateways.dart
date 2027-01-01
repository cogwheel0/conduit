import 'package:riverpod/misc.dart';
import 'package:riverpod/riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeServerProvider,
        serverConfigsProvider,
        systemTerminalBrowserFramesProvider,
        systemTerminalLiveFeaturesProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/utils/undisguised_name.dart';

import '../models/terminal_models.dart';
import '../providers/terminal_providers.dart';
import '../services/computer_service.dart';
import '../services/terminal_port_preview.dart';
import '../services/terminal_service.dart';

/// Reads a provider: `WidgetRef.read` in either app, `Ref.read` in tests.
typedef TerminalProviderRead = T Function<T>(ProviderListenable<T> provider);

/// Listens to a provider until the subscription is closed:
/// `WidgetRef.listenManual` in either app, `ProviderContainer.listen` in
/// tests.
typedef TerminalProviderListen = ProviderSubscription<T> Function<T>(
  ProviderListenable<T> provider,
  void Function(T? previous, T next) listener,
);

abstract interface class TerminalBrowserGateway {
  TerminalService? get service;
  TerminalServerInfo? get selectedServer;
  String get sessionScopeId;
  String get currentPath;

  /// Whether the user or a chat went to [currentPath].
  bool get currentPathChosen;

  /// Whether the Open WebUI server relays its terminals' events socket and
  /// browser sessions (0.13 and later). Direct terminals do not go through
  /// it.
  bool get systemTerminalLiveFeatures;

  /// Whether the Open WebUI server shows its terminals' ports through
  /// browser sessions (0.13.0 until 0.14.1).
  bool get systemTerminalBrowserFrames;

  /// The host names of the app's Open WebUI servers, lower case.
  Set<String> get openWebUiHosts;

  void setCurrentPath(String path, {bool chosen});
  abstract TerminalList<TerminalFileEntry> files;
  abstract TerminalList<TerminalListeningPort> ports;
  void requestRefresh();
  WebSocketChannel openChannel(
    Uri uri, {
    required TerminalServerKind kind,
    required TerminalService service,
  });
}

abstract interface class TerminalSessionGateway {
  TerminalConnectionState get connectionState;

  WebSocketChannel openChannel(
    Uri uri, {
    required TerminalServerKind kind,
    required TerminalService service,
  });
  void setActiveSession(TerminalSessionInfo? session);
  void setConnectionState(TerminalConnectionState state);
}

abstract interface class TerminalContextGateway {
  bool get isActive;
  TerminalService? get service;
  List<TerminalServerInfo> get availableServers;
  String? get selectedTerminalId;
  TerminalServerInfo? get selectedServer;
  String get sessionScopeId;
  bool get autoConnect;
  String get currentPath;

  /// Whether the user or a chat went to [currentPath].
  bool get currentPathChosen;

  Future<void> selectServer(TerminalServerInfo server);
  void setCurrentPath(String path, {bool chosen});
  void setConnectionState(TerminalConnectionState state);
}

/// The sole Riverpod adapter used by the terminal controllers.
///
/// Controllers depend on the typed gateway contracts above, keeping provider
/// lookup and mutation out of their orchestration and platform logic.
final class RiverpodTerminalControllerGateway
    implements
        TerminalBrowserGateway,
        TerminalSessionGateway,
        TerminalContextGateway {
  RiverpodTerminalControllerGateway({
    required TerminalProviderRead read,
    required bool Function() isActive,
  }) : _read = read,
       _isActive = isActive;

  final TerminalProviderRead _read;
  final bool Function() _isActive;

  @override
  bool get isActive => _isActive();

  @override
  TerminalService? get service => _read(terminalServiceProvider);

  @override
  List<TerminalServerInfo> get availableServers =>
      _read(terminalAvailableServersProvider).asData?.value ??
      const <TerminalServerInfo>[];

  @override
  String? get selectedTerminalId => _read(selectedTerminalIdProvider);

  @override
  TerminalServerInfo? get selectedServer =>
      _read(terminalSelectedServerProvider).asData?.value;

  @override
  String get sessionScopeId => _read(terminalSessionScopeIdProvider);

  @override
  String get currentPath => _read(terminalCurrentPathProvider);

  @override
  bool get autoConnect => _read(terminalAutoConnectProvider);

  @override
  bool get systemTerminalLiveFeatures =>
      _read(systemTerminalLiveFeaturesProvider);

  @override
  bool get systemTerminalBrowserFrames =>
      _read(systemTerminalBrowserFramesProvider);

  @override
  Set<String> get openWebUiHosts => {
    for (final config
        in _read(serverConfigsProvider).asData?.value ?? const <ServerConfig>[])
      ?_host(config.url),
    ?_host(_read(activeServerProvider).asData?.value?.url),
  };

  static String? _host(String? url) {
    final host = Uri.tryParse(url ?? '')?.host.toLowerCase() ?? '';
    return host.isEmpty ? null : host;
  }

  @override
  TerminalConnectionState get connectionState =>
      _read(terminalConnectionStateProvider);

  @override
  Future<void> selectServer(TerminalServerInfo server) async {
    // Asked for while a page is being drawn, too, when no provider may change.
    await null;
    await _read(terminalSelectionControllerProvider).select(server);
  }

  @override
  bool get currentPathChosen =>
      _read(terminalCurrentPathProvider.notifier).chosen;

  @override
  void setCurrentPath(String path, {bool chosen = false}) =>
      _read(terminalCurrentPathProvider.notifier).set(path, chosen: chosen);

  @override
  TerminalList<TerminalFileEntry> get files => _read(terminalEntriesProvider);

  @override
  set files(TerminalList<TerminalFileEntry> files) =>
      _read(terminalEntriesProvider.notifier).set(files);

  @override
  TerminalList<TerminalListeningPort> get ports =>
      _read(terminalListeningPortsProvider);

  @override
  set ports(TerminalList<TerminalListeningPort> ports) =>
      _read(terminalListeningPortsProvider.notifier).set(ports);

  @override
  void requestRefresh() =>
      _read(terminalSelectionControllerProvider).requestTerminalRefresh();

  @override
  WebSocketChannel openChannel(
    Uri uri, {
    required TerminalServerKind kind,
    required TerminalService service,
  }) => _read(terminalChannelConnectorProvider)(
    uri,
    kind: kind,
    service: service,
  );

  @override
  void setActiveSession(TerminalSessionInfo? session) =>
      _read(terminalActiveSessionProvider.notifier).set(session);

  @override
  void setConnectionState(TerminalConnectionState state) =>
      _read(terminalConnectionStateProvider.notifier).set(state);
}

/// A terminal's listening port, to show in the Computer page: the tab of the
/// machine's own browser at it ([ComputerService.openBrowserAt]).
final class TerminalComputerPort {
  const TerminalComputerPort({required this.service, required this.port});

  /// The terminal's Computer, in the scope its port was listed in.
  final ComputerService service;
  final int port;

  /// The terminal, as its ports' tabs are remembered
  /// (`ComputerPortAccess.open`'s `terminal`): the one selected, for its
  /// model, in its scope.
  String get terminal => [
    service.server.selectionId,
    service.server.modelId ?? '',
    service.scope,
  ].join('\n');
}

final class TerminalUploadFile {
  const TerminalUploadFile({required this.name, required this.path});

  final String name;
  final String path;
}

/// File picking, saving and port previews: plugin work the app supplies.
abstract interface class TerminalBrowserPlatformGateway {
  Future<TerminalUploadFile?> pickUploadFile();
  Future<void> saveDownload(TerminalDownloadedFile downloaded);

  /// Shows [preview]; false when it could not be shown.
  Future<bool> openPort(TerminalPortPreview preview);

  /// Shows [port] in the Computer page, on the machine's own browser; false
  /// when it could not be shown.
  Future<bool> openComputerPort(TerminalComputerPort port);

  /// Whether the preview's web view shares the app's cookies and web
  /// storage, single sign-on's included (Android), rather than keeping a
  /// store of its own (iOS).
  bool get previewSharesAppStore;
}

/// A file name from the server's `Content-Disposition` header, made safe to
/// save: separators and traversal cannot steer the save location.
String safeTerminalFileName(String fileName, {DateTime? now}) {
  // Only what can steer or break a path, or disguise a name, is replaced:
  // separators, reserved characters and what [undisguisedName] takes out.
  // Other characters, including non-ASCII letters, stay so two
  // different names do not collapse into one.
  final sanitized = undisguisedName(fileName)
      .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_')
      .trim();
  // `.` and `..` survive character sanitization but name a directory rather
  // than a file, so writing them throws instead of producing a download.
  if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
    final stamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return 'terminal_file_$stamp';
  }
  return sanitized;
}
