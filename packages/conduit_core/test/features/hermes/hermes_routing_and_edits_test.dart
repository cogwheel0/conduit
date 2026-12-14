import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_editor.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';
import 'package:conduit_core/features/hermes/utils/hermes_schedule_validation.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  final file = jsonDecode(
    File('test/fixtures/hermes_routing_and_edits.json').readAsStringSync(),
  ) as _Json;
  void cases(String group, Object? Function(_Json) run) {
    for (final (i, c) in (file[group] as List).cast<_Json>().indexed) {
      test('$group $i', () => expect(run(c), c['expected']));
    }
  }

  final members = [
    for (final m in file['members'] as List) HermesRoomMember.fromJson(m)!,
  ];
  cases('routing', (c) {
    final modes = hermesRoomRoutingModes(
      HermesRoomRouting.parse(c['current']),
      (c['advertised'] as List?)
          ?.map((m) => HermesRoomRouting.parse(m)!)
          .toSet(),
    );
    return {
      'modes': modes.map((m) => m.name).toList(),
      if (modes.isNotEmpty)
        'nextLead': hermesRoomLeadOnRoutingChange(
          c['lead'] as String?,
          c['emptyRoster'] == true ? [] : members,
        ),
    };
  });
  cases('targets', (c) {
    final text = c['text'] as String;
    final targets = hermesRoomMentionTargets(
      members,
      hermesRoomMentionQuery(text, c['caret'] as int? ?? text.length),
      enabled: c['enabled'] != false,
    );
    return [
      for (final m in targets.members) m.handle,
      if (targets.everyone) 'everyone',
    ];
  });
  cases('composer', (c) {
    final actions = hermesRoomComposerActions(
      draft: c['text'] as String,
      enabled: c['enabled'] != false,
      sending: c['sending'] == true,
      canStop: c['canStop'] == true,
    );
    return {'send': actions.send, 'stop': actions.stop};
  });
  cases('deliveryRooms', (c) {
    final options = HermesDeliveryOptions.build(
      targets: (c['targets'] as List?)?.cast<_Json>() ?? [],
      rooms: [
        for (final room in c['rooms'] as List) HermesRoom.fromJson(room)!,
      ],
      roomProfile: c['profile'] as String,
    );
    final draft = HermesJobEditorDraft(
      editing: true,
      deliver: c['saved'] as String?,
    );
    final selected = parseHermesDeliveryTargets(draft.deliver);
    return [
      for (final option in options.checklist.withSelected(selected))
        [option.target, option.kind.name, option.available],
    ];
  });
  final fields = file['fields'] as _Json;
  cases('jobs', (c) {
    final draft = HermesJobEditorDraft(
      name: fields['name'] as String,
      prompt: fields['prompt'] as String,
      schedule: fields['schedule'] as String,
      editing: c['editing'] == true,
      deliveryEditable: c['deliveryEditable'] != false,
      notifyUnavailable: c['notifyUnavailable'] == true,
      notify: c['notify'] as bool?,
      deliver: c['deliver'] as String?,
      catchUp: HermesJobCatchUp.values.byName(
        c['catchUp'] as String? ?? 'hermesDefault',
      ),
    );
    final opened = draft.deliver;
    final change = c['change'] as _Json? ?? const <String, dynamic>{};
    if (change['deliver'] case final String value) draft.deliver = value;
    if (change['catchUp'] case final String value) {
      draft.catchUp = HermesJobCatchUp.values.byName(value);
    }
    if (change['notify'] case final bool value) draft.notify = value;
    if (change['name'] case final String value) draft.name = value;
    final result = draft.save(scheduling: c['scheduling'] != false)!;
    expect(result.name, draft.name.trim());
    expect(result.prompt, draft.prompt.trim());
    expect(result.schedule, draft.schedule.trim());
    return {
      'opened': opened,
      'reserved': draft.reservedCharacters,
      'edited': draft.edited,
      'deliver': result.deliver,
      'catchUp': result.catchUp?.name,
      'notify': result.notify,
      'notifyChange': draft.notifyChange,
    };
  });
  cases('validation', (c) {
    final draft = HermesJobEditorDraft(
      editing: false,
      name: (c['name'] as String) * (c['repeat'] as int? ?? 1),
      prompt: c['prompt'] as String? ?? fields['prompt'] as String,
      schedule: c['schedule'] as String,
    );
    final errors = validateHermesJobDraft(
      name: draft.name,
      prompt: draft.prompt,
      schedule: draft.schedule,
    );
    expect(draft.save(scheduling: true) != null, hermesJobDraftIsValid(errors));
    return {
      'name': errors.name?.name,
      'prompt': errors.prompt?.name,
      'schedule': errors.schedule?.name,
    };
  });
}
