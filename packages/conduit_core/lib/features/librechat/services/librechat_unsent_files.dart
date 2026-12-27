import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

final libreChatUnsentFilesProvider = Provider<LibreChatUnsentFiles>(
  LibreChatUnsentFiles.new,
);

/// Deletes on the LibreChat server what this app put there for a message and
/// the user then took out of it, as LibreChat's web app does. The server
/// forgets such a file by itself after a while, but keeps its bytes, and then
/// nobody can find them to delete them.
final class LibreChatUnsentFiles {
  LibreChatUnsentFiles(this._ref);

  final Ref _ref;

  /// The waits before each further try of a delete that failed.
  static const _retries = [Duration(seconds: 5), Duration(seconds: 30)];

  /// Deletes [fileId], if this app uploaded it for the account in use and no
  /// turn has named it ([LibreChatUploadedFiles.takeUnsent]).
  Future<void> delete(String fileId) async {
    final record = _ref
        .read(libreChatUploadedFilesProvider.notifier)
        .takeUnsent(fileId);
    if (record != null) await deleteUpload(record, account: _account);
  }

  /// Deletes the file of [record], which the server has just answered an
  /// upload to [account] with. Only while that account is in use: its session
  /// goes with it.
  Future<void> deleteUpload(
    Map<String, dynamic> record, {
    required String? account,
  }) async {
    for (final wait in [Duration.zero, ..._retries]) {
      if (wait > Duration.zero) await Future<void>.delayed(wait);
      if (!_ref.mounted || account == null || account != _account) return;
      final api = _ref.read(libreChatApiServiceProvider);
      // Its session is being loaded, as after a switch away and back.
      if (api == null) continue;
      try {
        return await api.deleteFiles([record]);
      } catch (error) {
        DebugLogger.warning(
          'unsent-file-not-deleted',
          scope: 'librechat/files',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
  }

  String? get _account => _ref.read(activeLibreChatAccountProvider)?.id;
}
