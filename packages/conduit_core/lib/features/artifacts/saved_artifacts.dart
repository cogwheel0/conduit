import 'package:riverpod/riverpod.dart';

import '../../providers/app_providers.dart';
import '../../providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import '../../services/api_service.dart';
import '../auth/providers/unified_auth_providers.dart';
import 'artifact_opener.dart' show artifactGoneProvider;
import 'made_artifact.dart';
import 'saved_artifact.dart';

/// Whether the account may use artifacts; null while that is not known. An
/// Open WebUI before 0.14.1 has none and says nothing of them, which is a no.
/// Where the server has them on, an account may use them unless it is told
/// otherwise, but for an admin, who always may.
final artifactsAccessProvider = Provider<bool?>((ref) {
  if (ref.watch(primaryAccountKindProvider) != PrimaryAccountKind.openWebUi) {
    return false;
  }
  final server = ref.watch(
    apiServiceProvider.select((api) => api?.serverConfig.id),
  );
  final admin = ref.watch(
    currentUserProvider2.select((user) => user?.role == 'admin'),
  );
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  if (server == null || config == null || config.serverId != server) {
    return null;
  }
  if (config.enableArtifacts != true) return false;
  if (admin) return true;
  final permissions = ref.watch(accountPermissionsProvider);
  if (permissions == null) return null;
  final features = permissions['features'];
  return features is Map && features['artifacts'] == true;
});

/// Whether artifacts are offered: false while that is not known.
final artifactsAvailableProvider = Provider<bool>(
  (ref) => ref.watch(artifactsAccessProvider) ?? false,
);

/// Whose list it is. Not `openWebUiAuthSessionEpochProvider`: the sign-in's
/// own refresh moves that on, and would empty the list.
final _accountProvider =
    Provider<({String? user, String? session, String? server})>(
      (ref) => (
        user: ref.watch(currentUserProvider2.select((user) => user?.id)),
        session: ref.watch(openWebUiSessionKeyProvider),
        server: ref.watch(
          apiServiceProvider.select((api) => api?.serverConfig.id),
        ),
      ),
    );

/// The account's list of artifacts, as its server has it. Nothing of it is
/// kept on the device, nor for the next account. It fails with an
/// [ArtifactRefusedException].
///
/// Not an [AsyncNotifier]: one that is built again keeps its last value while
/// it loads and when it fails, which would be the last account's list.
final savedArtifactsProvider =
    NotifierProvider<SavedArtifacts, AsyncValue<SavedArtifactsData>>(
      SavedArtifacts.new,
    );

class SavedArtifacts extends Notifier<AsyncValue<SavedArtifactsData>> {
  /// Counts what is asked of the server for the list: only the answer to the
  /// last counts.
  int _asked = 0;

  /// The last [_read]. It never fails: the state says how it went.
  Future<void>? _loading;

  /// The [_asked] of the next page on its way.
  int? _more;

  String _query = '';
  SavedArtifactsShown _shown = SavedArtifactsShown.all;

  /// Whose are asked for, also while they are read.
  SavedArtifactsShown get shown => _shown;

  /// Deleted here or found gone: an answer sent before that still has them.
  final Set<String> _gone = {};

  /// One went since the last page was read, so the server's pages begin
  /// earlier now, and the next would leave one out.
  bool _moved = false;

  @override
  AsyncValue<SavedArtifactsData> build() {
    ref.watch(_accountProvider);
    // Known to have none ([_api]). Not known is for the server to say.
    ref.watch(artifactsAccessProvider.select((access) => access == false));
    final hears = ref.read(artifactGoneProvider)..add(gone);
    ref.onDispose(() {
      hears.remove(gone);
      _asked++;
    });
    _more = null;
    _query = '';
    _shown = SavedArtifactsShown.all;
    _gone.clear();
    _moved = false;
    _loading = _read(1);
    return const AsyncLoading();
  }

  /// Ends once nothing is read any more, whatever came of it.
  Future<void> settled() async {
    Future<void>? ended;
    while (ended != _loading) {
      await (ended = _loading);
    }
  }

  /// Shows the artifacts whose titles have every word of [query], of [shown]:
  /// what is left out stays as it is.
  Future<void> show({String? query, SavedArtifactsShown? shown}) async {
    final words = query?.trim() ?? _query;
    if (words == _query && (shown ?? _shown) == _shown) return;
    _query = words;
    _shown = shown ?? _shown;
    await _load(1);
  }

  /// Reads the list again, as far as it was read.
  Future<void> refresh() => _load(state.value?.page ?? 1);

  /// Reads the next page, after a read of the list on its way: its answer
  /// would be dropped otherwise, and the page put under the old rows.
  Future<void> loadMore() async {
    await settled();
    if (!ref.mounted) return;
    final data = state.value;
    if (data == null || !data.hasMore || _more == _asked) return;
    final asked = _more = ++_asked;
    final next = data.page + 1;
    try {
      SavedArtifactsData? grown;
      if (!_moved) {
        final page = await _page(next);
        if (asked != _asked) return;
        final known = {for (final item in data.items) item.id};
        // An artifact made, changed or deleted moves the ones after it to
        // other pages: then one could be left out.
        if (page.total == data.total &&
            !page.items.any((item) => known.contains(item.id))) {
          grown = _data(
            [...data.items, ...page.items],
            total: page.total,
            page: next,
            exhausted: page.items.isEmpty,
          );
        }
      }
      grown ??= await _pages(next);
      if (asked == _asked) state = AsyncData(grown);
    } on ArtifactRefusedException catch (refused) {
      // As it is now: one can have left it meanwhile.
      final now = state.value;
      if (asked == _asked && now != null) {
        state = AsyncData(now.refused(refused.reason));
      }
    } finally {
      if (_more == asked) _more = null;
    }
  }

  /// Deletes artifact [id], for everybody it is shared with, when it is the
  /// account's own; otherwise it throws an [ArtifactNotOwnedException] and the
  /// server isn't asked to. One that is gone already counts as deleted. Any
  /// other refusal is an [ArtifactRefusedException].
  Future<void> delete(String id) async {
    final account = ref.read(_accountProvider);
    final api = _api();
    if (!isArtifactId(id)) {
      throw const ArtifactRefusedException(ArtifactRefusal.gone);
    }
    final listed = state.value?.items.where((item) => item.id == id);
    try {
      final owner = listed == null || listed.isEmpty
          ? await api.getArtifactOwner(id)
          : listed.first.ownerId;
      if (owner != account.user) throw const ArtifactNotOwnedException();
      if (!ref.mounted || ref.read(_accountProvider) != account) {
        throw const ArtifactRefusedException(ArtifactRefusal.signedOut);
      }
      await api.deleteArtifact(id);
    } on ArtifactRefusedException catch (refused) {
      if (refused.reason != ArtifactRefusal.gone) rethrow;
    }
    if (ref.mounted && ref.read(_accountProvider) == account) gone(id);
  }

  /// Artifact [id] is not on the server any more: it leaves the list.
  void gone(String id) {
    if (!_gone.add(id)) return;
    _moved = true;
    final data = state.value;
    if (data != null) state = AsyncData(data.without(id));
  }

  Future<void> _load(int pages) {
    final before = state.value;
    if (before?.query != _query || before?.shown != _shown) {
      state = const AsyncLoading();
    }
    return _loading = _read(pages);
  }

  /// Reads the first [pages] into the state, or why not, beside the list that
  /// stands there.
  Future<void> _read(int pages) async {
    final asked = ++_asked;
    try {
      final data = await _pages(pages);
      if (asked == _asked) state = AsyncData(data);
    } on Object catch (error, stackTrace) {
      if (asked != _asked) return;
      final refused = error is ArtifactRefusedException
          ? error
          : const ArtifactRefusedException(ArtifactRefusal.failed);
      final now = state.value;
      state = now == null
          ? AsyncError(refused, stackTrace)
          : AsyncData(now.refused(refused.reason));
    }
  }

  /// The first [pages] of the list, each artifact once. Where one went between two of
  /// them, the later ones had moved up: they are read again.
  Future<SavedArtifactsData> _pages(int pages) async {
    final asked = _asked;
    final items = <String, SavedArtifact>{};
    int total, last;
    bool exhausted;
    do {
      _moved = false;
      items.clear();
      total = 0;
      last = 1;
      exhausted = false;
      for (var page = 1; page <= pages && !exhausted; page++) {
        final read = await _page(page);
        if (asked != _asked) break;
        for (final item in read.items) {
          items.putIfAbsent(item.id, () => item);
        }
        total = read.total;
        last = page;
        exhausted = read.items.isEmpty;
      }
    } while (_moved && last > 1 && asked == _asked);
    return _data(
      [...items.values],
      total: total,
      page: last,
      exhausted: exhausted,
    );
  }

  SavedArtifactsData _data(
    List<SavedArtifact> items, {
    required int total,
    required int page,
    required bool exhausted,
  }) {
    final data = SavedArtifactsData(
      items: List.unmodifiable(items),
      total: total,
      query: _query,
      shown: _shown,
      page: page,
      exhausted: exhausted,
    );
    return _gone.fold(data, (data, id) => data.without(id));
  }

  /// One page, for the account it was asked for.
  Future<({List<SavedArtifact> items, int total})> _page(int page) async {
    final account = ref.read(_accountProvider);
    final read = await _api().searchArtifacts(
      query: _query,
      shown: _shown,
      page: page,
    );
    if (!ref.mounted || ref.read(_accountProvider) != account) {
      throw const ArtifactRefusedException(ArtifactRefusal.signedOut);
    }
    return read;
  }

  ApiService _api() {
    final api = ref.read(apiServiceProvider);
    if (api == null || ref.read(_accountProvider).user == null) {
      throw const ArtifactRefusedException(ArtifactRefusal.signedOut);
    }
    if (ref.read(artifactsAccessProvider) == false) {
      throw const ArtifactRefusedException(ArtifactRefusal.notAllowed);
    }
    return api;
  }
}
