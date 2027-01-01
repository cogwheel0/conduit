part of 'hermes_desktop_api_service.dart';

/// Hermes looks at each folder it has not seen before, which took 12 seconds for 60.
const Duration _projectsTimeout = Duration(seconds: 45);

/// The list holds a hundred chats; those of messengers are in no tree.
const int _projectsSessionLimit = 200;

extension HermesDesktopProjects on HermesDesktopApiService {
  /// Which project each of the newest chats is in; null from a gateway that doesn't
  /// say ([hermesProjectPlacesFrom]).
  Future<HermesProjectPlaces?> readProjectPlaces() async {
    await _ensureConnected();
    try {
      return hermesProjectPlacesFrom(
        await _rpc.request<Object?>(
          'projects.tree',
          // Fewer chats of each are not to be had: it takes 0 for its own 3.
          params: const {
            'session_limit': _projectsSessionLimit,
            'preview_limit': 1,
          },
          timeout: _projectsTimeout,
        ),
      );
    } on HermesDesktopRpcException catch (error) {
      if (error.code == -32601) return null;
      rethrow;
    }
  }
}
