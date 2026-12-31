import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/navigation/providers/listed_chat_name.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

const _marsh = PrimaryAccountRef.openWebUi('marsh');
const _harbour = PrimaryAccountRef.openWebUi('harbour');
const _loom = PrimaryAccountRef.libreChat('loom');
const _kiln = PrimaryAccountRef.libreChat('kiln');

/// The account in charge; its list has one chat, c1, called by the account.
final class _InCharge extends Notifier<PrimaryAccountRef> {
  _InCharge(this._first);
  final PrimaryAccountRef _first;

  @override
  PrimaryAccountRef build() => _first;

  void use(PrimaryAccountRef next) => state = next;
}

final class _List extends Conversations {
  _List(this._inCharge, this._gate);
  final NotifierProvider<_InCharge, PrimaryAccountRef> _inCharge;

  /// Holds every list after the first.
  final Completer<void> _gate;
  final _owners = Expando<String>();
  var _reads = 0;

  @override
  String? openWebUiAccountOf(List<Conversation> rows) => _owners[rows];

  @override
  Future<List<Conversation>> build() async {
    final account = ref.watch(_inCharge);
    if (_reads++ > 0) await _gate.future;
    final openWebUi = account == _marsh || account == _harbour;
    final rows = [
      withChatStorageProvenance(
        Conversation(
          id: 'c1',
          title: 'In ${account.id}',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        openWebUi ? ChatStorageKind.openWebUi : ChatStorageKind.libreChat,
      ),
    ];
    if (openWebUi) _owners[rows] = account.id;
    return rows;
  }
}

final class _Hermes extends Fake implements HermesBackendService {
  _Hermes(String id) : config = HermesConfig(connectionId: id);

  @override
  final HermesConfig config;
}

final class _Gateway extends Notifier<HermesBackendService?> {
  @override
  HermesBackendService? build() => _Hermes('home');

  void use(String id) => state = _Hermes(id);
}

final _gateway = NotifierProvider<_Gateway, HermesBackendService?>(
  _Gateway.new,
);

final class _Sessions extends HermesSessionsController {
  _Sessions(this._gate);
  final Completer<void> _gate;
  var _reads = 0;

  @override
  Future<List<HermesSessionSummary>> build() async {
    final service = ref.watch(hermesApiServiceProvider)!;
    if (_reads++ > 0) await _gate.future;
    return hermesReadFrom(service, [
      HermesSessionSummary(
        id: 's1',
        title: 'At ${service.config.connectionId}',
      ),
    ]);
  }
}

void main() {
  for (final (before, next) in [
    (_marsh, _harbour),
    (_marsh, _loom),
    (_loom, _marsh),
    (_loom, _kiln),
  ]) {
    for (final fails in [false, true]) {
      test(
        '$before, then $next${fails ? ', whose list fails' : ''}: a chat of the same id has the name its own '
        "account's list gives it, and none while that loads",
        () async {
          final inCharge = NotifierProvider<_InCharge, PrimaryAccountRef>(
            () => _InCharge(before),
          );
          final gate = Completer<void>();
          final app = ProviderContainer(
            retry: (_, _) => null,
            overrides: [
              primaryAccountProvider.overrideWith((ref) => ref.watch(inCharge)),
              conversationsProvider.overrideWith(() => _List(inCharge, gate)),
            ],
          );
          addTearDown(app.dispose);
          String name(PrimaryAccountRef? account) => app.read(
            Provider((ref) => listedChatName(ref.read, 'c1', account: account)),
          );
          app.listen(conversationsProvider, (_, _) {});
          await app.read(conversationsProvider.future);
          check(name(before)).equals('In ${before.id}');
          check(name(null)).equals('In ${before.id}');
          // Asked before the account is switched to.
          check(name(next)).equals('');

          app.read(inCharge.notifier).use(next);
          await pumpEventQueue();
          check(name(next)).equals('');
          check(name(null)).equals('');
          if (fails) {
            gate.completeError(StateError('away'));
            await pumpEventQueue();
            // The rows of the account before are still its value.
            check(app.read(conversationsProvider))
              ..has((list) => list.hasError, 'failed').isTrue()
              ..has((list) => list.value, 'rows').isNotNull();
            check(name(next)).equals('');
            check(name(null)).equals('');
            return;
          }
          gate.complete();
          await app.read(conversationsProvider.future);
          check(name(next)).equals('In ${next.id}');
          check(name(before)).equals('');
        },
      );
    }
  }

  test('a Hermes session of the same id has the name its own connection gives '
      'it, and none while that loads', () async {
    final gate = Completer<void>();
    final app = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => ref.watch(_gateway)),
        hermesSessionsProvider.overrideWith(() => _Sessions(gate)),
      ],
    );
    addTearDown(app.dispose);
    String name(String connection) => app.read(
      Provider((ref) => listedHermesName(ref, 's1', connectionId: connection)),
    );
    app.listen(hermesSessionsProvider, (_, _) {});
    await app.read(hermesSessionsProvider.future);
    check(name('home')).equals('At home');
    check(name('work')).equals('');

    app.read(_gateway.notifier).use('work');
    await pumpEventQueue();
    check(name('work')).equals('');
    gate.complete();
    await app.read(hermesSessionsProvider.future);
    check(name('work')).equals('At work');
    check(name('home')).equals('');
  });
}
