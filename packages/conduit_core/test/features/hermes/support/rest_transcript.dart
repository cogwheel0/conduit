import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:dio/dio.dart';

/// An API server holding [rows] that records the sessions it makes.
class RestTranscript extends HermesApiService {
  RestTranscript(this.rows)
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
        ),
      );

  final created = <String?>[];
  final deleted = <String>[];
  int forks = 0;

  /// Runs once the new session is made, before it is answered.
  void Function()? onCreated;

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {
    deleted.add(id);
  }

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async => [for (final row in rows) Map<String, dynamic>.from(row)];

  final List<Map<String, Object?>> rows;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async {
    created.add(title);
    onCreated?.call();
    return 'api_copy';
  }

  @override
  Future<String> forkSession(String id) async {
    forks++;
    return 'api_fork';
  }

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => const [];
}
