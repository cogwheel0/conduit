part of 'api_service.dart';

/// Open WebUI's artifacts (0.14.1): pages a model made, which the server keeps.
mixin _ArtifactsApi on _ApiServiceBase {
  /// A page of the artifacts the account can open, last changed first, whose
  /// titles have every word of [query], and how many there are in all. A server
  /// without them answers its web page.
  Future<({List<SavedArtifact> items, int total})> searchArtifacts({
    required String query,
    required SavedArtifactsShown shown,
    required int page,
  }) => _refusingArtifact(() async {
    final data = (await _dio.get(
      '/api/v1/artifacts/search',
      queryParameters: {
        if (query.isNotEmpty) 'query': query,
        'view_option': ?shown.viewOption,
        'page': page,
      },
    )).data;
    final items = data is Map ? data['items'] : null;
    final total = data is Map ? data['total'] : null;
    if (items is! List || total is! int) {
      throw const ArtifactRefusedException(ArtifactRefusal.failed);
    }
    return (
      items: [for (final row in items) ?SavedArtifact.tryParse(row)],
      total: total,
    );
  });

  /// The id of the user artifact [id] belongs to.
  Future<String> getArtifactOwner(String id) => _refusingArtifact(() async {
    final data = (await _dio.get(_artifactAddress(id))).data;
    final owner = data is Map ? data['user_id'] : null;
    return owner is String
        ? owner
        : throw const ArtifactRefusedException(ArtifactRefusal.failed);
  });

  /// Deletes artifact [id] for everybody. The server lets its owner, and an
  /// admin.
  Future<void> deleteArtifact(String id) => _refusingArtifact(() async {
    if ((await _dio.delete('${_artifactAddress(id)}/delete')).data != true) {
      throw const ArtifactRefusedException(ArtifactRefusal.failed);
    }
  });

  /// Opens artifact [id] for the signed-in user, at its current version. The
  /// answer's address is good for as long as the session: neither it nor an
  /// error that could name it goes on from here.
  Future<ArtifactView> viewArtifact(String id) => _refusingArtifact(() async {
    final response = await _dio.post(
      '${_artifactAddress(id)}/view',
      // The page's own address, which the server cannot tell behind a proxy.
      data: {'origin': networkUri(Uri.parse(serverConfig.url)).origin},
    );
    final data = response.data;
    final path = data is Map ? data['path'] : null;
    // Read as text of our own server's address, so nothing but its own form.
    if (data is! Map || path is! String || !_artifactFolder.hasMatch(path)) {
      throw const ArtifactRefusedException(ArtifactRefusal.failed);
    }
    final state = data['state'];
    return ArtifactView(
      path: path,
      closed: data['closed'] != false,
      state: state is Map
          ? {for (final entry in state.entries) '${entry.key}': entry.value}
          : const {},
    );
  });

  /// The HTML of the page [view] opened, and the policies the server gives it.
  Future<({String html, List<String> policies})> getArtifactPage(
    ArtifactView view,
  ) => _refusingArtifact(() async {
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
    return (
      html: utf8.decode(bytes.takeBytes(), allowMalformed: true),
      policies: response.headers['content-security-policy'] ?? const [],
    );
  });

  /// What artifact [id] is called now, and whether this account may write to
  /// it.
  Future<({String title, bool mayWrite})> getArtifactAccess(String id) =>
      _refusingArtifact(() async {
        final data = (await _dio.get(_artifactAddress(id))).data;
        if (data is! Map) {
          throw const ArtifactRefusedException(ArtifactRefusal.failed);
        }
        return (
          title: artifactTitle(data['title']),
          mayWrite: data['write_access'] == true,
        );
      });

  /// What the page of artifact [id] saved, by key.
  Future<Map<String, dynamic>> getArtifactState(String id) =>
      _refusingArtifact(() async {
        final data = (await _dio.get('${_artifactAddress(id)}/state')).data;
        return data is Map
            ? {for (final entry in data.entries) '${entry.key}': entry.value}
            : throw const ArtifactRefusedException(ArtifactRefusal.failed);
      });

  /// Saves [value] under [key] for everybody who can open artifact [id]; null
  /// takes the key away. The server tells the open pages, but for [client].
  Future<void> saveArtifactState(
    String id,
    String key,
    Object? value, {
    required String client,
  }) => _refusingArtifact(
    () => _dio.post(
      '${_artifactAddress(id)}/state/update',
      // As text: from a map, every request leaves out what Conduit keeps in
      // chats for itself, by names a page can use for its own data.
      data: jsonEncode({
        'changes': {key: value},
        'client_id': client,
      }),
      options: Options(contentType: Headers.jsonContentType),
    ),
  );

  static String _artifactAddress(String id) =>
      '/api/v1/artifacts/${Uri.encodeComponent(id)}';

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
