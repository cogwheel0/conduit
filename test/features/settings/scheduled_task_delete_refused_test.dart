import 'package:conduit/features/settings/pages/scheduled_task_settings_pages.dart';
import 'package:flutter_test/flutter_test.dart';

import '../automations/automation_harness.dart';

const _list = scheduledTasksPageId;
final _page = scheduledTaskPageId('a');
final _delete = scheduledTaskRowId('delete', 'a');

void main() {
  for (final from in [_list, _page]) {
    for (final listed in [true, false]) {
      testWidgets('a task deleted on $from is gone at once, and back with its '
          'name said when that is refused, the list '
          '${listed ? 'open' : 'left'}', (tester) async {
        final session = await pumpAutomations(tester);
        await session.open(_list);
        if (from == _page) await session.open(_page);
        session.wire.rejectWrites = (status: 403, detail: 'Not yours.');
        final hold = session.wire.hold(
          'DELETE',
          '/api/v1/automations/a/delete',
        );

        var done = false;
        final change = session.module
            .handleChange(_delete, true, automationL10n)
            .whenComplete(() => done = true);
        await reach(tester, hold);
        // Settings hands over no other press before that.
        expect(done, isTrue);
        expect(session.row(_list, _page), isNull);
        expect(session.closed, [if (from == _page) _page]);
        if (!listed) await session.leave(_list);
        hold.release();
        await session.settle(change);
        await session.idle();

        final told = automationL10n.deleteRefused('Digest');
        if (listed) {
          expect(session.page(_list).announcement, contains(told));
          expect(session.row(_list, _page), isNotNull);
        } else {
          expect(find.textContaining(told), findsOneWidget);
          await session.open(_list);
          expect(session.row(_list, _page), isNotNull);
        }
      });
    }
  }
}
