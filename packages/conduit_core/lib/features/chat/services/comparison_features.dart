import '../../../models/model.dart';
import '../../../models/openwebui_chat_settings.dart';
import '../../../utils/server_version_compat.dart';

/// Which of a comparison's models search the web, and which make pictures,
/// with the composer's switch on: named only where others of them don't, so
/// that a composer can say so.
typedef ComparisonFeatures = ({List<String> webSearch, List<String> images});

const ComparisonFeatures noComparisonFeatures = (webSearch: [], images: []);

/// [models] are compared in one request, with one switch for each feature.
/// What the server does with it goes by Tool Calling: with Native it offers the
/// feature to a model that [searches] or [draws]; with Legacy it searches, or
/// makes a picture, for every model.
///
/// Tool Calling is the chat's own ([chatParams]), else the account's
/// ([globalParams]), else the model's, else the default of [serverVersion].
ComparisonFeatures comparisonFeatures(
  List<Model> models, {
  required bool Function(Model model) searches,
  required bool Function(Model model) draws,
  required Map<String, dynamic> chatParams,
  required Map<String, dynamic>? globalParams,
  required String? serverVersion,
}) {
  final nativeByDefault =
      ServerVersionCompat.knownAtLeast(
        serverVersion,
        ServerVersionCompat.nativeToolCallingVersion,
      ) ==
      true;
  bool isLegacy(Model model) {
    final info = model.metadata?['info'];
    final params = info is Map ? info['params'] : model.metadata?['params'];
    final set =
        chatParams[kChatParamFunctionCalling] ??
        globalParams?[kChatParamFunctionCalling] ??
        (params is Map ? params[kChatParamFunctionCalling] : null);
    return nativeByDefault ? set == 'legacy' : set != 'native';
  }

  List<String> onlySome(bool Function(Model model) can) {
    if (!models.any(can)) return const [];
    final gets = models.where((model) => can(model) || isLegacy(model));
    return gets.length == models.length
        ? const []
        : List.unmodifiable({for (final model in gets) model.id});
  }

  return (webSearch: onlySome(searches), images: onlySome(draws));
}
