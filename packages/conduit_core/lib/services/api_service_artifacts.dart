part of 'api_service.dart';

/// Open WebUI's artifacts (0.14): pages a model made, which the server keeps.
mixin _ArtifactsApi on _ApiServiceBase {
  /// Opens artifact [id] for the signed-in user, at its current version. The
  /// answer's address is good for as long as the session: neither it nor an
  /// error that could name it goes on from here.
  Future<ArtifactView> viewArtifact(String id) => _refusingArtifact(() async {
    final response = await _dio.post(
      '/api/v1/artifacts/${Uri.encodeComponent(id)}/view',
      // The page's own address, which the server cannot tell behind a proxy.
      data: {'origin': Uri.parse(serverConfig.url).origin},
    );
    final data = response.data;
    final path = data is Map ? data['path'] : null;
    // Read as text of our own server's address, so nothing but its own form.
    if (path is! String || !_artifactFolder.hasMatch(path)) {
      throw const ArtifactRefusedException(ArtifactRefusal.failed);
    }
    final state = (data as Map)['state'];
    return ArtifactView(
      path: path,
      state: state is Map
          ? {for (final entry in state.entries) '${entry.key}': entry.value}
          : const {},
    );
  });

  /// The HTML of the page [view] opened.
  Future<String> getArtifactPage(ArtifactView view) =>
      _refusingArtifact(() async {
        final cancel = CancelToken();
        final response = await _dio.get<ResponseBody>(
          view.path,
          options: Options(responseType: ResponseType.stream),
          cancelToken: cancel,
        );
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.data!.stream) {
          bytes.add(chunk);
          if (bytes.length > kArtifactPageMaxLength) {
            cancel.cancel();
            throw const ArtifactRefusedException(ArtifactRefusal.tooLarge);
          }
        }
        return utf8.decode(bytes.takeBytes(), allowMalformed: true);
      });

  Future<T> _refusingArtifact<T>(Future<T> Function() ask) async {
    try {
      return await ask();
    } on DioException catch (error) {
      throw ArtifactRefusedException(switch (error.response?.statusCode) {
        null => ArtifactRefusal.offline,
        401 => ArtifactRefusal.signedOut,
        403 => ArtifactRefusal.notAllowed,
        404 => ArtifactRefusal.gone,
        _ => ArtifactRefusal.failed,
      });
    }
  }

  static final _artifactFolder = RegExp(
    r'^/api/v1/artifacts/view/[A-Za-z0-9._-]+/$',
  );
}
