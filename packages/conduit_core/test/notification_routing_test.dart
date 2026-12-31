import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/features/notifications/services/notification_preview_text.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';
import 'package:conduit_core/features/notifications/services/notification_tap_router.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  final data = jsonDecode(
    File('test/fixtures/notification_routing.json').readAsStringSync(),
  ) as _Row;
  List<_Row> rows(String key) => (data[key] as List).cast<_Row>();
  for (final row in rows('delivery')) {
    test('delivery ${row["scope"]}', () async {
      final host = _Delivery();
      final scope = row['scope'] as String;
      var now = DateTime.utc(2030);
      late _Row step;
      final router = NotificationRouter(
        now: () => now,
        readSettings: () => const AppSettings(
          notificationsEnabled: true,
          notificationChatEnabled: true,
          notificationChannelEnabled: true,
          notificationSystem: true,
          notificationInAppBanner: true,
          notificationSound: true,
          notificationSoundAlways: true,
        ),
        readActiveView: () => const ActiveView(),
        isAppForeground: () => step['foreground'] == true,
        localNotifications: host,
        sound: host,
        showInAppBanner: (_) => host.effects.add('banner'),
        onChannelUnread: (_) => host.effects.add('unread'),
        pushCovers: (_) => step['covered'] == true,
        claim: (key, id) async {
          expect(key, '$scope|${step["key"]}');
          host.effects.add('claim:$id');
          host.signOut('claim');
          return step['claim'] != false;
        },
      );
      host.signOut = (at) {
        if (step['signOut'] == at) router.signedOut(scope);
      };
      for (final input in (row['steps'] as List).cast<_Row>()) {
        step = input;
        now = now.add(Duration(milliseconds: step['afterMs'] as int? ?? 0));
        host.effects.clear();
        final surface = await router.route(
          AppNotification(
            kind: NotificationKind.values.byName(row['kind'] as String),
            scope: scope,
            title: '',
            body: step['body'] as String? ?? '',
            // A message heard here, as the classifier makes it.
            pushBody: step['covered'] == true
                ? pushedChannelPreview(step['body'] as String)
                : null,
            sourceId: 'room',
            group: row['group'] as String?,
            dedupKey: '$scope|${step["key"]}',
            sharesPushDedupKey: step['covered'] != true,
          ),
          alreadyClaimed: step['claimed'] == true,
          alert: step['alert'] != false,
        );
        expect(surface.name, step['surface'], reason: step['key'] as String);
        expect(host.effects, step['effects']);
      }
    });
  }
  test('destination by kind and scope', () {
    for (final row in rows('destinations')) {
      expect(
        notificationDestination(
          NotificationKind.values.byName(row['kind'] as String),
          row['scope'] as String?,
        )?.destination.name,
        row['target'],
        reason: '$row',
      );
    }
  });
  test('account switch and force after confirmation', () async {
    for (final row in rows('switches')) {
      final accounts = _Accounts(
        (row['results'] as List).cast<String>().iterator,
      );
      final result = await pickAccountConfirming(
        ({required force, stillFrom}) =>
            accounts.switchTo('a', force: force, stillFrom: stillFrom),
        blocked: OpenWebUiAccountChangeResult.blockedByActiveReply,
        inCharge: () =>
            const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'b'),
        confirmStopReply: () async {
          accounts.events.add('confirm');
          return row['confirm'] == true;
        },
      );
      expect(result?.name, row['outcome']);
      expect(accounts.events, row['events']);
    }
  });
  test('auth after taking the Chats tab', () {
    for (final row in rows('auth')) {
      expect(
        notificationAdmission(
          AuthStatus.values.byName(row['status'] as String),
          accountInUse: row['current'] as bool,
        ).name,
        row['outcome'],
      );
    }
  });
  test('selection completion', () {
    for (final row in rows('selection')) {
      expect(
        notificationSelectionAction(
          ConversationSelectionDisposition.values.byName(
            row['result'] as String,
          ),
          direct: row['direct'] as bool,
        ).name,
        row['action'],
      );
    }
  });
}

class _Accounts implements OpenWebUiAccountsController {
  _Accounts(this.results);
  final Iterator<String> results;
  final events = <String>[];
  @override
  Future<OpenWebUiAccountChangeResult> switchTo(
    String id, {
    bool force = false,
    bool Function()? stillFrom,
  }) async {
    expect(id, 'a');
    events.add(force ? 'force' : 'switch');
    expect(results.moveNext(), isTrue);
    return OpenWebUiAccountChangeResult.values.byName(results.current);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Delivery implements NotificationDeliveryPort, NotificationSoundPort {
  final effects = <String>[];
  late void Function(String) signOut;
  int id = 0;
  @override
  int nextNotificationId() => ++id;
  @override
  Future<void> play() async {
    effects.add('sound');
    signOut('sound');
  }

  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    required int id,
  }) async {
    expect(playSound, isTrue);
    effects.add('post:$id');
    return true;
  }

  @override
  Future<void> cancel(int id, {required String tag}) async =>
      effects.add('cancel:$id');

  @override
  Future<bool> ready() async => true;
}
