import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authStatusProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_tap.dart';
import 'package:conduit_core/features/notifications/services/notification_tap_router.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

typedef _Result = OpenWebUiAccountChangeResult;

final class _Settled extends SettledActiveAccountId {
  @override
  String? build() => 'home';

  void settle(String account) => state = account;
}

final class _Auth extends Notifier<AuthStatus> {
  @override
  AuthStatus build() => AuthStatus.authenticated;

  void set(AuthStatus status) => state = status;
}

final _auth = NotifierProvider<_Auth, AuthStatus>(_Auth.new);

/// Answers a switch once [gate] opens.
final class _Accounts extends Fake implements OpenWebUiAccountsController {
  final gate = Completer<Object>();
  final forced = <bool>[];

  @override
  Future<_Result> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) async {
    if (!(stillFrom?.call() ?? true)) throw const AccountChangeSuperseded();
    forced.add(force);
    return switch (await gate.future) {
      final _Result result => result,
      final error => throw error,
    };
  }
}

final class _Saved extends Fake implements OptimizedStorageService {
  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Future<List<ServerConfig>> getServerConfigsStrict() async => [
    for (final id in ['home', 'work', 'club'])
      ServerConfig(id: id, name: id, url: 'https://$id.example'),
  ];
}

final class _Navigator extends Fake implements NotificationTapNavigator {
  _Navigator(this.openings);

  final ChatOpenings Function() openings;
  final did = <String>[];
  final answer = Completer<bool>();

  @override
  Object? chatChoice() => null;

  @override
  Future<void>? untilWayClear() => null;

  @override
  Future<bool> confirmSwitchStopsReply() => answer.future;

  @override
  void openSignIn() => did.add('sign-in');

  @override
  void showTargetUnavailable() => did.add('unavailable');

  @override
  void showError() => did.add('error');

  @override
  void showChatGone(ChatGone why) => did.add('gone');

  @override
  Future<void> openServerChat(
    ChatOpening chat, {
    required Future<String?> Function(ChatOpenAttempt page) ready,
    required bool Function() wanted,
    PrimaryAccountRef? account,
  }) => openings().open(
    chat,
    wanted: wanted,
    account: account,
    onShown: () {},
    attempt: (page) async {
      final id = await ready(page);
      if (id == null) return ChatOpenTry.overtaken;
      return ChatOpenTry.opened;
    },
  );
}

/// One step a notification's chat waits at, and what comes once it goes on.
typedef _Step = ({
  String name,
  void Function() before,
  void Function() goesOn,
  String does,
  // Another account's pick waits for the switch before it to end.
  bool switched,
  // Its page says by then that this took too long, with Retry.
  bool tooLong,
});

void main() {
  late ProviderContainer container;
  late _Navigator navigator;
  late _Accounts switcher;
  late _Settled settled;
  late AppDatabase db;
  late ChatDatabaseRepository chats;

  /// On the test's own clock.
  void build() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    chats = ChatDatabaseRepository(
      openWebUiDatabase: null,
      directLocalDatabase: db,
    );
    switcher = _Accounts();
    settled = _Settled();
    container = ProviderContainer(
      overrides: [
        settledActiveAccountIdProvider.overrideWith(() => settled),
        activeAccountHolderProvider.overrideWithBuild((_, _) => 0),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        openWebUiAccountsControllerProvider.overrideWithValue(switcher),
        optimizedStorageServiceProvider.overrideWithValue(_Saved()),
        accountSwitchAsksProvider.overrideWithValue(() => false),
        authStatusProvider.overrideWith((ref) => ref.watch(_auth)),
        activeConversationProvider.overrideWithBuild((_, _) => null),
        chatDatabaseRepositoryProvider.overrideWith((_) => chats),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
        isOnlineProvider.overrideWithValue(true),
        hermesApiServiceProvider.overrideWithValue(null),
        hermesActiveConnectionIdProvider.overrideWithValue('conn-home'),
      ],
    );
    navigator = _Navigator(() => container.read(chatOpeningProvider.notifier));
    container.read(settledActiveAccountIdProvider);
    addTearDown(() {
      container.dispose();
      unawaited(db.close());
      PreferencesStore.debugReset();
    });
  }

  void pick(String account) => unawaited(
    PreferencesStore.put(PreferenceKeys.activeServerId, account),
  );
  void openStore() {
    chats = ChatDatabaseRepository(
      openWebUiDatabase: db,
      directLocalDatabase: db,
    );
    container.invalidate(chatDatabaseRepositoryProvider);
  }

  void inUse() {
    pick('work');
    settled.settle('work');
  }

  final steps = <_Step>[
    (
      name: 'the question about a reply still being written',
      before: () => switcher.gate.complete(_Result.blockedByActiveReply),
      goesOn: () => navigator.answer.complete(true),
      does: 'switch',
      switched: false,
      tooLong: false,
    ),
    (
      name: 'a switch that fails',
      before: () {},
      goesOn: () => switcher.gate.complete(StateError('storage')),
      does: 'error',
      switched: false,
      tooLong: false,
    ),
    (
      name: 'a switch to an account that is gone',
      before: () {},
      goesOn: () => switcher.gate.complete(const AccountNotSaved()),
      does: 'unavailable',
      switched: false,
      tooLong: false,
    ),
    (
      name: 'a switch to an account in use that needs a sign-in',
      before: () {
        inUse();
        container.read(_auth.notifier).set(AuthStatus.unauthenticated);
      },
      goesOn: () => switcher.gate.complete(_Result.needsSignIn),
      does: 'sign-in',
      switched: false,
      tooLong: false,
    ),
    (
      name: 'the account settling',
      before: () {
        pick('work');
        switcher.gate.complete(_Result.done);
      },
      goesOn: () {
        openStore();
        // Nothing settles it once another was picked.
        if (PreferencesStore.getString(PreferenceKeys.activeServerId) ==
            'work') {
          inUse();
        }
      },
      does: 'gone',
      switched: true,
      tooLong: false,
    ),
    (
      name: 'the account settling after all',
      before: () {
        pick('work');
        switcher.gate.complete(_Result.done);
      },
      goesOn: () {
        openStore();
        // Nothing settles it once another was picked.
        if (PreferencesStore.getString(PreferenceKeys.activeServerId) ==
            'work') {
          inUse();
        }
      },
      does: 'gone',
      switched: true,
      tooLong: true,
    ),
    (
      name: 'the account\'s sign-in being looked at',
      before: () {
        inUse();
        container.read(_auth.notifier).set(AuthStatus.loading);
        switcher.gate.complete(_Result.needsSignIn);
      },
      goesOn: () =>
          container.read(_auth.notifier).set(AuthStatus.unauthenticated),
      does: 'sign-in',
      switched: true,
      tooLong: false,
    ),
    (
      name: 'the account\'s store opening',
      before: () {
        inUse();
        switcher.gate.complete(_Result.done);
      },
      goesOn: openStore,
      does: 'gone',
      switched: true,
      tooLong: false,
    ),
  ];

  final others = <(String, void Function())>[
    ('nobody', () {}),
    ('Back', () => container.read(chatOpeningProvider.notifier).leave()),
    (
      'another chat, or a new one',
      () => container.read(chatOpeningProvider.notifier).givesWay(),
    ),
    (
      'a Hermes chat',
      () => container.read(chatOpeningProvider.notifier).open(
        const ChatOpening(
          kind: ChatOpeningKind.hermes,
          id: 's-1',
          title: 'Tides',
        ),
        atOnce: true,
        onShown: () {},
        attempt: (_) => Completer<ChatOpenTry>().future,
      ),
    ),
    (
      'another notification',
      () => container.read(frontRequestsProvider).ask(),
    ),
    (
      'a third account',
      () {
        pick('club');
        settled.settle('club');
      },
    ),
    (
      'the account it switched from',
      () {
        pick('home');
        settled.settle('home');
      },
    ),
  ];

  for (final step in steps) {
    for (final (who, comes) in others) {
      final account = who.contains('account');
      if (account && !step.switched) continue;
      // Picked on a page of its own, which ends the one that waits.
      if (step.tooLong && who == 'the account it switched from') continue;
      fakeTimeTest('${step.name}: $who comes meanwhile', () async {
        build();
        // A `local:` id is looked up in the account's store.
        final opening = container
            .read(Provider((ref) => NotificationTapRouter(ref, navigator)))
            .openTap(
              const NotificationTap(
                kind: NotificationKind.chatCompletion,
                sourceId: 'local:ferry',
                scope: 'owui:work',
                thread: null,
              ),
            );
        step.before();
        await Future<void>.delayed(Duration(seconds: step.tooLong ? 31 : 1));
        check(navigator.did).isEmpty();
        check(
          container.read(chatOpeningProvider)?.failure != null,
        ).equals(step.tooLong);

        comes();
        final hermes = who == 'a Hermes chat';
        step.goesOn();
        await Future<void>.delayed(const Duration(seconds: 1));

        final page = container.read(chatOpeningProvider);
        if (who == 'nobody') {
          if (step.does == 'switch') {
            check(switcher.forced).deepEquals([false, true]);
          } else {
            check(navigator.did).deepEquals([step.does]);
          }
        } else {
          check(navigator.did).isEmpty();
          check(switcher.forced).deepEquals([false]);
          check(page?.kind).equals(hermes ? ChatOpeningKind.hermes : null);
          await opening;
        }
        container.read(chatOpeningProvider.notifier).leave();
      });
    }
  }
}
