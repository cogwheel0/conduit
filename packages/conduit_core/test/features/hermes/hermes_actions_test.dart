import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/views/chat_page_rules.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_connection_coordinator.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  final file = jsonDecode(
    File('test/fixtures/hermes_actions.json').readAsStringSync(),
  ) as _Json;
  void cases(String group, Object? Function(_Json) run) {
    for (final (i, c) in (file[group] as List).cast<_Json>().indexed) {
      test('$group ${c['name'] ?? i}', () => expect(run(c), c['expected']));
    }
  }

  cases('sessions', (c) {
    final pinned = c['pinned'] == true;
    final archived = c['archived'] == true;
    final listed = c['unlisted'] != true;
    final readOnly = c['readOnly'] == true;
    final actions = hermesSessionAbilities(
      gateway: c['gateway'] == true,
      readOnly: readOnly,
    );
    return {
      if (listed)
        'row': hermesSessionRowItems(
          pinned: pinned,
          archived: archived,
        ).map((item) => item.name).toList(),
      'more': chatPageMoreItems(
        chat: true,
        hermes: true,
        hermesSessionListed: listed,
        readOnly: readOnly,
        pinned: pinned,
        archived: archived,
        unread: c['unread'] as bool?,
        export: actions.export,
      ).map((item) => item.name).toList(),
      'history': [
        if (actions.branch) 'branch',
        if (actions.undo) 'undo',
        if (actions.rollback) 'rollback',
      ],
    };
  });
  cases('renames', (c) => hermesSessionRename(c['input'] as String?));
  cases('flags', (c) {
    final change = c['change'] as _Json;
    final patch =
        HermesSessionSummary(
          id: 's',
          title: '',
          pinned: c['pinned'] == true,
        ).flagChange(
          archived: change['archived'] as bool?,
          hidden: change['hidden'] as bool?,
        );
    return {
      'pinned': ?patch.pinned,
      'archived': ?patch.archived,
      'hidden': ?patch.hidden,
    };
  });
  cases(
    'restores',
    (c) => hermesRestoreBlocker(
      requested: c['requested'] as String?,
      current: c['current'] as String,
      readOnly: c['readOnly'] == true,
    )?.name,
  );
  cases(
    'history',
    (c) => hermesRestoredHistory(
      success: c['success'] == true,
      removed: c['removed'] as int,
      sameGateway: c['sameGateway'] == true,
    ).name,
  );
  cases('rooms', (c) {
    final actions = hermesRoomActions(
      present: c['present'] == true,
      gone: c['gone'] == true,
      driver: c['driver'] == true,
      working: c['working'] == true,
      memberActive: c['memberActive'] == true,
    );
    return [
      if (actions.manage) 'manage',
      if (actions.discuss) 'discuss',
      if (actions.stop) 'stop',
    ];
  });
  cases(
    'create',
    (c) => hermesRoomFits(c['seats'] as int)
        ? hermesRoomName((c['title'] as String) * (c['repeat'] as int? ?? 1))
        : null,
  );
  cases('context', (c) {
    final repeat = c['repeat'] as int? ?? 1;
    final draft = HermesRoomContext(
      purpose: (c['purpose'] as String? ?? '') * repeat,
      notes: (c['notes'] as String? ?? '') * repeat,
      routing: HermesRoomRouting.parse(c['routing']),
      leadMemberId: c['lead'] as String?,
    ).normalized();
    return {
      'canSave': draft.canSaveOver(const HermesRoomContext()),
      'lead': draft.leadMemberId,
    };
  });
  cases(
    'settled',
    (c) => hermesRoomDraftSettled(
      previous: c['previous'] as String?,
      unsent: c['unsent'] as String?,
      sentSince: c['sentSince'] == true,
      wasSending: c['wasSending'] == true,
      sending: c['sending'] == true,
      draft: c['draft'] as String,
    ),
  );
  cases(
    'approvals',
    (c) => HermesRoomPendingAction(
      kind: 'approval',
      memberId: 'm',
      taskId: 't',
      executionGeneration: 1,
      requestId: c['request'] as String?,
      approval: HermesRoomApproval.fromJson(c['approval']),
    ).choices,
  );
  cases('jobs', (c) {
    final a = hermesJobActions(
      writable: c['writable'] == true,
      desktop: c['desktop'] == true,
      stopUnsupported: c['stopUnsupported'] == true,
      busy: c['busy'] == true,
      runInFlight: c['runInFlight'] == true,
      runPending: c['runPending'] == true,
      stopping: c['stopping'] == true,
    );
    return [
      if (a.live) 'live',
      if (a.run) 'run',
      if (a.showStop) 'showStop',
      if (a.stop) 'stop',
      if (a.edit) 'edit',
    ];
  });
  cases(
    'connections',
    (c) => canSwitchHermesConnection(
      picked: c['picked'] as String?,
      active: c['active'] as String?,
      saved: (c['saved'] as List).cast<String>(),
      switching: c['switching'] == true,
    ),
  );
  cases('profiles', (c) {
    final current = c['current'] as String;
    final listed = (c['listed'] as List).cast<String>();
    return {
      'options': hermesProfileOptions(current, listed).toList(),
      'refresh': hermesProfileAfterRefresh(
        listed,
        current,
        keepProfile: c['keepProfile'] == true,
      ),
      'change': hermesProfileChange(current, c['pick'] as String),
    };
  });
}
