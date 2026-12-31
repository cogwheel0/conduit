import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Storage that only says which Open WebUI accounts are saved, which a switch
/// to one checks at its turn.
final class SavedAccounts extends Fake implements OptimizedStorageService {
  SavedAccounts(this.ids);

  final List<String> ids;

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Future<List<ServerConfig>> getServerConfigsStrict() async => [
    for (final id in ids)
      ServerConfig(id: id, name: id, url: 'https://$id.example'),
  ];
}
