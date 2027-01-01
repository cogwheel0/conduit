import 'package:conduit_core/models/folder.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// Why the core changed no folder, as the windows are told.
RpcError folderActionRefusal(FolderActionException error) => switch (error.reason) {
    FolderActionFailure.unavailable => const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage: 'folders are off for this account or server',
    ),
    FolderActionFailure.notFound => const RpcError(
      code: ConduitErrorCodes.notFound,
      debugMessage: 'no such folder',
    ),
    FolderActionFailure.notOwner => const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage:
          "only a folder's owner may rename, move or delete it, "
          'and only into its own folders',
    ),
    FolderActionFailure.emptyName => const RpcError(
      code: ConduitErrorCodes.invalidParams,
      debugMessage: 'a folder name must not be empty',
    ),
    FolderActionFailure.nameTaken => const RpcError(
      code: ConduitErrorCodes.conflict,
      debugMessage: 'a folder of that name is already there',
    ),
    FolderActionFailure.intoItself => const RpcError(
      code: ConduitErrorCodes.invalidParams,
      debugMessage: 'a folder cannot go into itself or a subfolder',
    ),
  };
