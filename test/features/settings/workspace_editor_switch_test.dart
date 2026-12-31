import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/settings/pages/workspace_editor_switch.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_switches.dart';
import 'package:flutter_test/flutter_test.dart';

/// Skills whose switch is answered by hand, each press on its own.
final class _Skills extends WorkspaceSkills {
  final asked = <bool>[];
  final answers = <Completer<bool>>[];

  @override
  WorkspaceSwitch<WorkspaceSkillSummary> get itsSwitch =>
      WorkspaceSwitches().skills;

  @override
  Future<({bool last, WorkspaceSkillSummary? item})> setActive(
    String id,
    bool on,
  ) async {
    asked.add(on);
    final press = asked.length;
    final answer = Completer<bool>();
    answers.add(answer);
    final side = await answer.future;
    return (
      last: press == asked.length,
      item: WorkspaceSkillSummary(
        id: id,
        name: id,
        userId: 'ada',
        isActive: side,
      ),
    );
  }
}

void main() {
  late _Skills skills;
  late WorkspaceEditorSwitch active;
  late List<bool> drawn;
  WorkspaceSkillSummary? taken;

  setUp(() {
    skills = _Skills();
    active = WorkspaceEditorSwitch();
    drawn = [];
    taken = null;
  });

  bool again() => active.pressedAgain(
    skills,
    'tides',
    true,
    () async => drawn.add(active.shown(true)),
  );

  Future<void> ask() => active.ask(skills, 'tides', (it) => taken = it);

  test(
    'a press that follows shows, is asked for, and is the one that counts',
    () async {
      check(again()).isFalse();
      active.begin(false);
      // Not asked for yet: only the side changes.
      check(again()).isTrue();
      check(again()).isTrue();
      check(skills.asked).isEmpty();
      final done = ask();
      check(again()).isTrue();
      check(drawn).deepEquals([true, false, true]);
      check(skills.asked).deepEquals([false, true]);
      for (final answer in skills.answers) {
        answer.complete(true);
      }
      await done;
      check(taken?.isActive).equals(true);
      check(active.isTurning).isFalse();
    },
  );

  test('an item that is on the other side after all is a failure', () async {
    active.begin(false);
    final failed = check(ask()).throws<StateError>();
    skills.answers.single.complete(true);
    await failed;
    check(taken?.isActive).equals(true);
    check(active.shown(true)).isTrue();
  });

  test('it is on its way until the last press is answered, and the one before '
      'is no failure', () async {
    active.begin(false);
    final done = ask();
    check(again()).isTrue();
    skills.answers.first.complete(false);
    await pumpEventQueue();
    check(active.isTurning).isTrue();
    check(active.shown(true)).isTrue();
    check(taken).isNull();
    skills.answers.last.complete(true);
    await done;
    check(taken?.isActive).equals(true);
    check(active.isTurning).isFalse();
  });

  test('a press before that is refused says nothing', () async {
    active.begin(false);
    final done = ask();
    check(again()).isTrue();
    skills.answers.first.completeError(StateError('refused'));
    await pumpEventQueue();
    check(active.isTurning).isTrue();
    skills.answers.last.complete(true);
    await done;
    check(taken?.isActive).equals(true);
  });
}
