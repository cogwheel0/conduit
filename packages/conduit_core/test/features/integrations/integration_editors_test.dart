import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/integrations/personal_connection_drafts.dart';
import 'package:conduit_core/features/integrations/personal_connection_edits.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';
import 'package:conduit_core/features/notifications/models/notification_target.dart';
import 'package:conduit_core/features/notifications/models/webhook_draft.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/integration_editors.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  Iterable<Map<String, dynamic>> rows(String key) =>
      (fixture[key] as List).cast<Map<String, dynamic>>();
  test('only a blank replacement keeps the stored destination', () {
    for (final row in rows('urls')) {
      final url = row['value'] as String;
      check(webhookUrlIssue(url, creating: true)?.name)
          .equals(row['create'] as String?);
      check(webhookUrlIssue(url, creating: false)?.name)
          .equals(row['update'] as String?);
      check(PersonalTerminalDraft(url: url).validate()?.name)
          .equals(row['connection'] as String?);
      check(PersonalToolServerDraft(url: url).validate()?.name)
          .equals(row['connection'] as String?);
    }
  });
  test('URL and document errors are independent', () {
    for (final row in rows('fields')) {
      final issues = PersonalToolServerDraft(
        url: row['url'] as String,
        path: row['path'] as String,
        specType: row.containsKey('spec') ? 'json' : 'url',
        spec: row['spec'] as String? ?? '',
      ).issues;
      check([?issues.url?.name, ?issues.path?.name, ?issues.spec?.name])
          .deepEquals(row['issues']);
    }
  });
  test('event catalog, unsaved changes and sparse webhook updates', () {
    for (final row in rows('webhooks')) {
      final target = row['stored'] == null
          ? null
          : NotificationTarget.fromJson(row['stored'] as Map<String, dynamic>);
      final catalog = [
        for (final id in (row['catalog'] as List).cast<String>())
          NotificationEvent(event: id, label: id),
      ];
      final draft = WebhookDraft.from(target)
        ..url = row['url'] as String? ?? '';
      if (row['enabled'] case final bool value) draft.enabled = value;
      if (row['delivery'] case final String mode) draft.selectDelivery(mode);
      for (final field in ['select', 'remove']) {
        for (final id in (row[field] as List? ?? const []).cast<String>()) {
          draft.selectEvent(id, field == 'select', target, catalog);
        }
      }
      check(webhookEventChoices(target, catalog).map((e) => e.event))
          .deepEquals(row['choices']);
      check(draft.differsFrom(target)).equals(row['dirty'] as bool);
      final changes = draft.changes(target, catalog);
      check(<String, dynamic>{
        'url': ?changes.url,
        'enabled': ?changes.enabled,
        'delivery': ?changes.delivery,
        'events': ?changes.events,
      }).deepEquals(row['changes']);
    }
  });
  test('a switch waits for an available account and no pending action', () {
    for (final row in rows('switches')) {
      check(
        canTogglePersonalConnection(
          advanced: row['advanced'] as bool,
          available: row['available'] as bool,
          pending: row['pending'] as bool?,
          deleting: row['deleting'] == true,
        ),
      ).equals(row['allowed'] as bool);
    }
  });
  test('terminal exclusivity and conflict handling use the latest entry', () {
    const kind = PersonalConnectionKind.terminal;
    final original = rows('terminals').toList();
    for (final row in rows('edits')) {
      final index = row['index'] as int;
      final opened = original[index];
      final identity = personalTerminalIdentity(opened);
      final edit = row.containsKey('enable')
          ? SetPersonalConnectionEnabled(identity, row['enable'] as bool)
          : PatchPersonalConnection.fromEditor(
              identity: identity,
              opened: opened,
              patch: row['patch'] as Map<String, dynamic>,
            );
      final latest = [...original];
      if (row['concurrent'] case final Map<String, dynamic> concurrent) {
        latest[index] = {...opened, ...concurrent};
      }
      if (row['removed'] == true) latest.removeAt(index);
      PersonalConnectionEditFailure? failure;
      try {
        final result = edit.apply(kind, latest);
        check([
          for (final item in result.list)
            personalConnectionEnabled(item as Map<String, dynamic>, kind: kind),
        ]).deepEquals(row['enabled']);
      } on PersonalConnectionEditException catch (e) {
        failure = e.failure;
      }
      check(failure?.name).equals(row['failure'] as String?);
    }
  });
}
