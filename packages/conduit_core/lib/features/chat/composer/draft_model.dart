import 'package:riverpod/riverpod.dart';

import '../../../models/model.dart';
import '../../hermes/models/hermes_model.dart' show kHermesDefaultModelId;
import '../../hermes/providers/hermes_gone_drafts.dart'
    show hermesDraftOwnerProvider;
import '../../hermes/providers/hermes_providers.dart'
    show hermesDesktopModelsProvider;
import '../providers/chat_providers.dart';
import '../services/chat_model_service.dart';
import 'stored_composer_item.dart';

/// [model] as a new chat's draft keeps it, for its words to wait for. Its id says
/// whose it is where [listed] is false: it is in no list now. [usual]:
/// [StoredComposerModel.usual].
StoredComposerModel storedModel(
  ChatModelRead read,
  Model model, {
  bool listed = true,
  bool usual = false,
}) {
  final service = listed
      ? ModelService.of(model)
      : ModelService.saved(model.id, null);
  return StoredComposerModel(
    id: model.id,
    name: model.name,
    service: service.storedAs,
    hermesOwner: service.isHermes ? read(hermesDraftOwnerProvider) : null,
    usual: usual,
  );
}

/// Whether the model that a draft is for is offered now: by the service, and the
/// Hermes connection, that it was picked from, never by another that has one of
/// the same id. [NoModel] when it is gone, or nobody can say which it is: no
/// other takes its place by itself.
ChatModel draftModelNow(ChatModelRead read, StoredComposerModel draft) {
  final service = ModelService.stored(draft.service);
  if (draft.isUndecided ||
      service.isHermes && draft.hermesOwner != read(hermesDraftOwnerProvider)) {
    return const NoModel();
  }
  if (service.isHermes && draft.id != kHermesDefaultModelId) {
    final listed = read(hermesDesktopModelsProvider);
    // Its gateway was not to be reached: nobody can say that it is gone.
    if (listed.hasError) {
      return FindingModel(
        () => Future<void>.error(listed.error!, listed.stackTrace),
      );
    }
  }
  return switch (offeredNow(read, draft.id, service, byWireId: false)) {
    UsesModel(:final model?) when ModelService.of(model) == service =>
      UsesModel(model),
    // A Direct connection's is found without a question to the server, which
    // may have one of that id.
    final FindingModel finding when !service.isDirect || finding.loading =>
      finding,
    _ => const NoModel(),
  };
}
