import 'dart:convert';
import 'dart:io';

import '../../../packages/conduit_services/test/support/fake_hermes_gateway.dart';
import '../../../packages/conduit_services/test/support/fake_librechat_chat.dart';
import '../../../packages/conduit_services/test/support/fake_owui_auth_server.dart';

Future<void> main() async {
  const user = 'fern@example.test';
  const password = 'synthetic-garden';
  final open = await FakeOwuiAuthServer.start(
    users: {user: (id: 'fern', name: 'Fern', password: password)},
    twoStep: {user},
  );
  open.directConnections = true;
  open.models = const ['elm'];
  open.modelCapabilities['elm'] = {
    'openrouter': true,
    'image_generation': true,
  };
  open.tools = const [
    {
      'id': 'garden',
      'name': 'Garden',
      'meta': {'description': 'Leaves'},
      'is_active': true,
      'created_at': 1700000000,
      'updated_at': 1700000000,
    },
  ];
  open.modelRecords['elm'] = {
    'id': 'elm',
    'name': 'Elm',
    'write_access': true,
    'params': {'temperature': 0.5},
  };
  final libre = await FakeLibreChatChat.start();
  libre.fake.addUser(email: user, password: password, name: 'Fern');
  final gateway = await FakeHermesGateway.start();
  gateway.answers['model.options'] = (_) => {
    'providers': [
      {
        'slug': 'garden',
        'authenticated': true,
        'models': ['iris', 'elm'],
        'capabilities': {
          'iris': {'fast': true, 'reasoning': true},
          'elm': {'fast': false, 'reasoning': true},
        },
      },
    ],
  };
  stdout.writeln(
    jsonEncode({
      'open': open.url,
      'libre': libre.url,
      'gateway': gateway.baseUrl,
    }),
  );
  try {
    await stdin.drain<void>();
  } finally {
    await gateway.close();
    await libre.close();
    await open.close();
  }
}
