@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

void main() {
  test('accounts on two servers at one host name their servers with the port',
      () async {
    final temporary = Directory.systemTemp.createTempSync('server-names-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    await runtime.container
        .read(optimizedStorageServiceProvider)
        .saveServerConfigs([
          for (final (id, name, url) in [
            ('ada', '10.0.0.2', 'http://10.0.0.2:3000'),
            ('ben', '10.0.0.2', 'http://10.0.0.2:8080'),
            ('cleo', 'Home Lab', 'http://10.0.0.2:9090'),
          ])
            ServerConfig(id: id, name: name, url: url),
        ]);
    final service = AccountsService(runtime.container, events: EventBus());
    addTearDown(service.dispose);
    final list = await service.list();
    check([for (final account in list.accounts) account.connection.name])
        .deepEquals(['10.0.0.2:3000', '10.0.0.2:8080', 'Home Lab']);
  });
}
