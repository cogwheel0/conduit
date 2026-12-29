/// The scripts a visualization frame is given: DOMPurify, which every frame
/// needs, and Chart.js, for a visualization that asks for it.
///
/// They come from the user's own Open WebUI server, which serves them with
/// its web client (`/visualizations/`, Open WebUI 0.13.4+), through the API
/// client already set up for that server (its proxy and custom headers
/// included): never from anywhere else. They are kept for the account and
/// address in use; a change of either starts anew.
library;

import 'dart:async';

import 'package:dio/dio.dart' show Options, ResponseType;
import 'package:riverpod/riverpod.dart';

import '../../providers/app_providers.dart' show apiServiceProvider;

/// A script the frame is given.
enum VisualizationLibrary {
  purifier('purify.min.js'),
  chartjs('chart.umd.min.js');

  const VisualizationLibrary(this.file);

  /// Its file under the server's `/visualizations/`.
  final String file;
}

/// The server did not give a library: it is older than Open WebUI 0.13.4,
/// something in front of it answered instead, or it could not be reached.
final class VisualizationLibraryUnavailable implements Exception {
  const VisualizationLibraryUnavailable(this.library, [this.cause]);

  final VisualizationLibrary library;
  final Object? cause;

  @override
  String toString() => 'VisualizationLibraryUnavailable(${library.file})';
}

/// Fetches [path] (`/visualizations/<file>`) from the server, as text.
typedef VisualizationLibraryFetch = Future<String> Function(String path);

/// One server's libraries, each fetched at most once at a time and kept once
/// fetched. A failed fetch is forgotten, so the next visualization tries
/// again.
final class VisualizationLibraries {
  VisualizationLibraries(this._fetch);

  final VisualizationLibraryFetch? _fetch;
  final Map<VisualizationLibrary, Future<String>> _sources = {};

  /// [library]'s source, or a [VisualizationLibraryUnavailable].
  Future<String> load(VisualizationLibrary library) {
    final cached = _sources[library];
    if (cached != null) return cached;
    final fetch = _fetch;
    final Future<String> loading = fetch == null
        ? Future.error(VisualizationLibraryUnavailable(library))
        : Future.sync(() => fetch('/visualizations/${library.file}')).then(
            (source) => _checked(library, source),
            onError: (Object error) =>
                throw error is VisualizationLibraryUnavailable
                    ? error
                    : VisualizationLibraryUnavailable(library, error),
          );
    _sources[library] = loading;
    loading.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_sources[library], loading)) _sources.remove(library);
      },
    );
    return loading;
  }

  /// A page a proxy or an older server answers with in place of a script is
  /// not run as one.
  static String _checked(VisualizationLibrary library, String source) {
    final trimmed = source.trimLeft();
    if (trimmed.isEmpty || trimmed.startsWith('<')) {
      throw VisualizationLibraryUnavailable(library);
    }
    return source;
  }
}

/// The active Open WebUI server's [VisualizationLibraries]: a new set for
/// another account, of the same server too, or for one at another address.
final visualizationLibrariesProvider = Provider<VisualizationLibraries>((ref) {
  final server = ref.watch(
    apiServiceProvider.select(
      (api) => api == null ? null : (id: api.serverConfig.id, url: api.baseUrl),
    ),
  );
  if (server == null) return VisualizationLibraries(null);
  return VisualizationLibraries((path) async {
    final api = ref.read(apiServiceProvider);
    if (api == null ||
        api.serverConfig.id != server.id ||
        api.baseUrl != server.url) {
      throw StateError('The server changed.');
    }
    final response = await api.dio.get<String>(
      path,
      options: Options(responseType: ResponseType.plain),
    );
    return response.data ?? '';
  });
});
