import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show openWebUiSessionKeyProvider;
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachedFor, AttachmentDestination;
import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show ComposerAvailabilityRead;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show FileUploadState, FileUploadStatus;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider, selectedModelProvider;
import 'package:conduit_core/services/file_refusal.dart' show FileRefusalReason;

/// Where a file attached now for [model] goes.
AttachedFor attachedForNow(ComposerAvailabilityRead read, Model? model) {
  if (model != null && isHermesModel(model)) {
    return const AttachedFor(AttachmentDestination.hermes);
  }
  if (model != null && isLibreChatModel(model)) {
    return attachedAtNow(read, AttachmentDestination.libreChat);
  }
  if (model != null &&
      hasReservedDirectIdentity(model) &&
      read(directModelRegistryProvider).resolve(model)?.source !=
          DirectModelSource.openWebUi) {
    return const AttachedFor(AttachmentDestination.device);
  }
  return attachedAtNow(read, AttachmentDestination.openWebUi);
}

/// Whether [file] was attached for another place than the message box has now:
/// what its refusal ([FileRefusalReason.attachedForAnotherModel]) tells the
/// user to choose again is not chosen yet. A widget reads through `ref.watch`,
/// to follow the choice.
bool isForAnotherModelNow(ComposerAvailabilityRead read, FileUploadState file) {
  final attached =
      file.attachedFor ??
      (file.isRemote
          ? const AttachedFor(AttachmentDestination.openWebUi)
          : null);
  return attached == null ||
      attached.isElsewhere(attachedForNow(read, read(selectedModelProvider)));
}

/// Whether the message box offers to upload the failed [file] again: not while
/// it would be refused for the model chosen now.
bool offersUploadRetry(ComposerAvailabilityRead read, FileUploadState file) =>
    file.status == FileUploadStatus.failed &&
    !file.isRemote &&
    file.retriesUpload &&
    (file.refusal?.reason != FileRefusalReason.attachedForAnotherModel ||
        !isForAnotherModelNow(read, file));

/// [destination] with the account in use there now.
AttachedFor attachedAtNow(
  ComposerAvailabilityRead read,
  AttachmentDestination destination,
) => switch (destination) {
  AttachmentDestination.openWebUi => AttachedFor(
    destination,
    account: read(apiServiceProvider)?.serverConfig.id,
    session: read(openWebUiSessionKeyProvider),
  ),
  AttachmentDestination.libreChat => AttachedFor(
    destination,
    account: read(activeLibreChatAccountProvider)?.id,
  ),
  _ => AttachedFor(destination),
};
