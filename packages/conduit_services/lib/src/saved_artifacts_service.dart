import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';

/// `artifacts.*`: the artifacts the account's Open WebUI server keeps, through
/// the core's [SavedArtifacts].
final class SavedArtifactsService {
  SavedArtifactsService(this._container);

  final ProviderContainer _container;

  SavedArtifacts get _artifacts =>
      _container.read(savedArtifactsProvider.notifier);

  Future<ArtifactList> list(ArtifactListQuery query) async {
    final shown = switch (query.shown) {
      null => null,
      final name =>
        SavedArtifactsShown.values.asNameMap()[name] ??
            (throw const RpcError(
              code: ConduitErrorCodes.invalidParams,
              debugMessage: 'shown is all, mine or shared',
            )),
    };
    final account = AccountScope.capture(_container);
    // Being read already, it needs no second time.
    final reading = _container.read(savedArtifactsProvider).isLoading;
    if (query.query != null || shown != null) {
      await _artifacts.show(query: query.query, shown: shown);
    }
    await _artifacts.settled();
    if (query.more) {
      await _artifacts.loadMore();
    } else if (query.refresh && !reading) {
      await _artifacts.refresh();
    }
    return _listOf(account);
  }

  Future<ArtifactList> delete(ArtifactRef artifact) async {
    final account = AccountScope.capture(_container);
    try {
      await _artifacts.delete(artifact.id);
    } on ArtifactNotOwnedException {
      throw const RpcError(
        code: ConduitErrorCodes.unauthorized,
        args: {'reason': 'notOwner'},
        debugMessage: 'only its owner deletes an artifact',
      );
    } on ArtifactRefusedException catch (refused) {
      throw RpcError(
        code: switch (refused.reason) {
          ArtifactRefusal.offline => ConduitErrorCodes.offline,
          ArtifactRefusal.signedOut => ConduitErrorCodes.unauthenticated,
          ArtifactRefusal.notAllowed => ConduitErrorCodes.unauthorized,
          ArtifactRefusal.gone => ConduitErrorCodes.notFound,
          _ => ConduitErrorCodes.serverError,
        },
        args: {'reason': refused.reason.name},
        debugMessage: 'the artifact was not deleted',
      );
    }
    await _artifacts.settled();
    return _listOf(account);
  }

  /// The list as it stands, for the [account] that asked for it alone.
  ArtifactList _listOf(AccountScope account) {
    if (!account.isSameAccount) {
      return ArtifactList(failure: ArtifactRefusal.signedOut.name);
    }
    final state = _container.read(savedArtifactsProvider);
    final data = state.value;
    final failure = switch (state.error) {
      null => data?.refusal,
      ArtifactRefusedException(:final reason) => reason,
      _ => ArtifactRefusal.failed,
    };
    if (data == null) return ArtifactList(failure: failure?.name);
    final me = _container.read(currentUserProvider2)?.id;
    return ArtifactList(
      query: data.query,
      shown: data.shown.name,
      items: [
        for (final item in data.items)
          SavedArtifactDto(
            id: item.id,
            title: item.title,
            updatedAtMs: item.updatedAt?.millisecondsSinceEpoch,
            mine: item.ownedBy(me),
            ownerName: item.ownedBy(me) || item.ownerName.isEmpty
                ? null
                : item.ownerName,
          ),
      ],
      total: data.total,
      hasMore: data.hasMore,
      failure: failure?.name,
    );
  }
}
