import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  final file = jsonDecode(
    File('test/fixtures/channel_actions.json').readAsStringSync(),
  ) as _Json;
  for (final (i, c) in (file['actions'] as List).cast<_Json>().indexed) {
    test('channel actions $i', () {
      final actions = channelActions(
        Channel.fromJson({'id': 'c', 'name': 'Fern', ...c['channel'] as _Json}),
        userId: c['viewer'] as String?,
        admin: c['admin'] == true,
      );
      expect([
        if (actions.ownerOrAdmin) 'ownerOrAdmin',
        if (actions.edit) 'edit',
        if (actions.post) 'post',
        if (actions.delete) 'delete',
        if (actions.leave) 'leave',
      ], c['expected']);
    });
  }
  Channel channel(Object? json) =>
      Channel.fromJson({'name': 'Fern', ...json as _Json});
  for (final c in (file['posting'] as List).cast<_Json>()) {
    test('posting: ${c['name']}', () {
      expect(
        channelAcceptsPosts(
          c['channelId'] as String,
          active: c['active'] == null ? null : channel(c['active']),
          listed: (c['listed'] as List?)?.map(channel).toList(),
          userId: c['viewer'] as String?,
        ),
        c['expected'],
      );
    });
  }
  for (final (i, c) in (file['fields'] as List).cast<_Json>().indexed) {
    test('channel fields $i', () {
      final fields = channelEditFields(
        c['name'] as String,
        c['description'] as String?,
      );
      expect(
        fields == null
            ? null
            : {'name': fields.name, 'description': fields.description},
        c['expected'],
      );
    });
  }
}
