import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';

/// Whether [accountId] last signed in with a pasted token, for the sign-in
/// page's notice on a server that takes none (Open WebUI 0.14.2 and later):
/// its saved sign-in says so while it lasts, and once the core cleared a
/// refused one, the fact the account keeps does. Every UI asks this.
Future<bool> lastSignedInWithPastedToken(
  OptimizedStorageService storage,
  String accountId,
) async {
  final saved = await storage.getSavedCredentials();
  if (saved != null && saved['serverId'] == accountId) {
    return saved['authType'] == AuthTypes.token;
  }
  return storage.lastSignedInWithPastedToken(accountId);
}
