import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/services/api_service.dart';

/// A server that holds none of the chats it is asked for.
mixin ReadsNoChat on ApiService {
  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => null;
}
