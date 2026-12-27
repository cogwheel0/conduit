import 'package:collection/collection.dart' show MapEquality;
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelRegistryProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/utils/model_display_name.dart'
    show displayNameForModel;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

Map<String, Model>? _lookup(ProviderContainer container) => chatModelLookup(
  container.read(modelsProvider).value,
  directModelRegistry: container.read(directModelRegistryProvider),
);

/// Calls [renamed] whenever an answer's model can go by another name than
/// before: the first list of models came, or one that names them otherwise.
List<ProviderSubscription<Object?>> watchAnswerNames(
  ProviderContainer container,
  void Function() renamed,
) {
  // What decides it ([chatModelPresentation]): every way to name a listed
  // model, and what it is called.
  Map<String, String> now() => {
    for (final MapEntry(:key, value: model)
        in (_lookup(container) ?? const <String, Model>{}).entries)
      key: displayNameForModel(model),
  };
  var last = now();
  void look() {
    // No answer yet, or for another account: nothing to name by.
    if (container.read(modelsProvider).value == null) return;
    final names = now();
    if (const MapEquality<String, String>().equals(last, names)) return;
    last = names;
    renamed();
  }

  return <ProviderSubscription<Object?>>[
    container.listen<Object?>(modelsProvider, (_, _) => look()),
    container.listen<Object?>(directModelRegistryProvider, (_, _) => look()),
  ];
}

/// The name for each of [answers], by the models on offer now.
List<String> answerNamesOf(
  ProviderContainer container,
  Iterable<AnswerToName> answers,
) {
  final models = container.read(modelsProvider).value;
  final lookup = _lookup(container);
  return [
    for (final answer in answers)
      chatModelPresentation(
            rawModel: answer.model,
            fallbackModelName: answer.modelName,
            models: models,
            modelLookup: lookup,
          ).displayName ??
          answer.model,
  ];
}
