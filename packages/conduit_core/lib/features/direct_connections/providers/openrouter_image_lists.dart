import 'dart:async';

import 'package:riverpod/riverpod.dart';

import '../../../utils/debug_logger.dart';
import '../models/direct_connection_profile.dart';
import '../services/openrouter_image_route.dart';
import 'direct_connection_providers.dart';

/// What OpenRouter lists of its image models, asked for once per connection and
/// address before it is needed, and kept while the app runs.
final openRouterImageListsProvider = Provider<OpenRouterImageLists>(
  OpenRouterImageLists.new,
);

final class OpenRouterImageLists {
  OpenRouterImageLists(this._ref);

  final Ref _ref;
  final _limits = <(String, String), Map<String, int>>{};
  final _asking = <(String, String)>{};

  /// An edited connection keeps its id: what another address said is not its.
  static (String, String) _keyOf(DirectConnectionProfile profile) =>
      (profile.id, profile.baseUrl);

  /// Asks for the list of [profile], unless it is known or on its way. One
  /// that can't be read is asked for again the next time.
  void ask(DirectConnectionProfile profile) {
    if (!profile.supportsOpenRouterImageGeneration ||
        _limits.containsKey(_keyOf(profile)) ||
        !_asking.add(_keyOf(profile))) {
      return;
    }
    unawaited(_read(profile));
  }

  Future<void> _read(DirectConnectionProfile profile) async {
    try {
      final adapter = _ref
          .read(directProviderAdapterRegistryProvider)
          .require(profile.adapterKey);
      if (adapter is OpenRouterImageInputs) {
        _limits[_keyOf(profile)] = await (adapter as OpenRouterImageInputs)
            .openRouterImageLimits(profile);
      }
    } catch (error) {
      DebugLogger.warning(
        'image-models-failed',
        scope: 'direct-connections/openrouter/image',
        data: {'errorType': error.runtimeType.toString()},
      );
    } finally {
      _asking.remove(_keyOf(profile));
    }
  }

  /// How many pictures [imageModel] takes, as far as is known now.
  int? limitOf(DirectConnectionProfile profile, String imageModel) =>
      _limits[_keyOf(profile)]?[imageModel];
}
