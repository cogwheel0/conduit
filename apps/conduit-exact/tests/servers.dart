import 'dart:convert';
import 'dart:io';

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
  final libre = await FakeLibreChatChat.start();
  libre.fake.addUser(email: user, password: password, name: 'Fern');
  stdout.writeln(jsonEncode({'open': open.url, 'libre': libre.url}));
  try {
    await stdin.drain<void>();
  } finally {
    await libre.close();
    await open.close();
  }
}
