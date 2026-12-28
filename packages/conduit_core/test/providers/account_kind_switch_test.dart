import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:test/test.dart';

import '../support/two_kinds_device.dart';

/// A switch between an Open WebUI account and a LibreChat one, over the
/// core's own sign-in, storage, databases, sync and routing rule.
void main() {
  late TwoKindsDevice device;

  setUp(() async => device = await TwoKindsDevice.open());
  tearDown(() => device.close());

  Future<(TwoKindsProcess, LibreChatAccount)> inOpenWebUi({
    bool hermes = false,
  }) async {
    final app = await device.start(save: ['owui'], hermes: hermes);
    await app.opened();
    await app.arrived();
    final account = await device.addLibreChat(app);
    app.backToChats();
    return (app, account);
  }

  for (final (what, hermes, away) in [
    ('', false, false),
    (' beside a Hermes agent', true, false),
    (' with a server that never answers', false, true),
  ]) {
    test('switching between Open WebUI and LibreChat$what shows no other page '
        'on the way', () async {
      final (app, account) = await inOpenWebUi(hermes: hermes);
      if (away) device.openWebUiHeld = Completer<void>();

      await app.switcher.useLibreChat(account.id);
      await app.arrived();
      check(because: 'to LibreChat', app.visited).isEmpty();
      check(app.primary.kind).equals(PrimaryAccountKind.libreChat);

      app.backToChats();
      await app.switcher.useOpenWebUi('owui');
      await app.arrived();
      check(because: 'to Open WebUI', app.visited).isEmpty();
      check(app.primary.kind).equals(PrimaryAccountKind.openWebUi);
    });
  }

  test('switching between two Open WebUI accounts shows no other page on the '
      'way', () async {
    final app = await device.start(save: ['owui', 'second']);
    await app.opened();
    await app.arrived();
    await app.switcher.useOpenWebUi('second', force: true);
    await app.arrived(Routes.authentication);
    app.backToChats();

    await app.switcher.useOpenWebUi('owui', force: true);
    await app.arrived();
    check(app.visited).isEmpty();
    check(app.primary.id).equals('owui');
  });

  test('a switch ends on the sign-in of an account whose session has run out, '
      'with no page before it', () async {
    final (app, account) = await inOpenWebUi();
    await app.parkExpired();
    app.backToChats();
    await app.switcher.useLibreChat(account.id);
    await app.arrived();
    app.backToChats();

    await app.switcher.useOpenWebUi('owui');
    await app.arrived(Routes.authentication);
    check(app.visited).deepEquals([Routes.authentication]);
  });

  test(
    'signing out of the last account ends on the page for new users',
    () async {
      final (app, account) = await inOpenWebUi();
      await app.switcher.useLibreChat(account.id);
      await app.arrived();
      await app.switcher.signOutOfOpenWebUi('owui', force: true);
      await app.arrived();
      app.backToChats();

      await app.switcher.signOutOfLibreChat(account.id);
      await app.arrived(Routes.backendChooser);
      check(app.visited).deepEquals([Routes.backendChooser]);
    },
  );
}
