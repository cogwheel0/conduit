import '../../../models/model.dart';
import '../../../models/openwebui_chat_settings.dart';
import '../../../utils/server_version_compat.dart';

/// Which of a comparison's models search the web, and which make pictures,
/// with the composer's switch on: named only where others of them are known not
/// to, so that a composer can say so.
typedef ComparisonFeatures = ({List<String> webSearch, List<String> images});

const ComparisonFeatures noComparisonFeatures = (webSearch: [], images: []);

/// [models] are compared in one request, with one switch for each feature.
/// What the server does with it goes by Tool Calling: with Native it offers the
/// feature to a model that [searches] or [draws]; with Legacy it searches, or
/// makes a picture, for every model.
///
/// Tool Calling is the chat's own ([chatParams], where a null leaves it to the
/// model), else the account's ([globalParams], null while not read), else the
/// model's, as a [serverVersion] tells it. Whatever isn't known counts as
/// Legacy, which names nobody.
ComparisonFeatures comparisonFeatures(
  List<Model> models, {
  required bool Function(Model model) searches,
  required bool Function(Model model) draws,
  required Map<String, dynamic> chatParams,
  required Map<String, dynamic>? globalParams,
  required String? serverVersion,
}) {
  final ofChat = chatParams.containsKey(kChatParamFunctionCalling);
  final chosen = (ofChat
      ? chatParams
      : globalParams)?[kChatParamFunctionCalling];
  final modelsTell =
      (ofChat || globalParams != null) &&
      ServerVersionCompat.knownAtLeast(
            serverVersion,
            ServerVersionCompat.modelToolCallingToldVersion,
          ) ==
          true;
  bool isLegacy(Model model) {
    if (chosen != null) return chosen != 'native';
    final info = model.metadata?['info'];
    final params = info is Map ? info['params'] : model.metadata?['params'];
    return !modelsTell ||
        params is Map && params[kChatParamFunctionCalling] == 'legacy';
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
