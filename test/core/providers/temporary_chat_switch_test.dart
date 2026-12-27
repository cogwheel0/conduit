import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Right = ({bool allowed, bool only});

/// Whether the account may have temporary chats, and whether [_Right.only]
/// those.
final class _Rights extends Notifier<_Right> {
  @override
  _Right build() => (allowed: true, only: false);

  void set(_Right right) => state = right;
}

final class _Settings extends AppSettingsNotifier {
  _Settings(this._byDefault);
  final bool _byDefault;

  @override
  AppSettings build() => AppSettings(temporaryChatByDefault: _byDefault);
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => const Model(id: 'harbor', name: 'Harbor');
}

void main() {
  for (final (what, right, on) in <(String, _Right, bool)>[
    ('no longer may have one', (allowed: false, only: false), false),
    ('may have no other', (allowed: true, only: true), true),
  ]) {
    testWidgets(
      'a widget that is the first to read the switch once the account '
      '$what draws it right, and so does the one that slept',
      (tester) async {
        final rights = NotifierProvider<_Rights, _Right>(_Rights.new);
        late StateSetter update;
        var bar = false;
        Widget says(String name) => Consumer(
          builder: (_, ref, _) =>
              Text('$name ${ref.watch(temporaryChatEnabledProvider)}'),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appSettingsProvider.overrideWith(() => _Settings(!on)),
              selectedModelProvider.overrideWith(_Selected.new),
              temporaryChatAllowedProvider.overrideWith(
                (ref) => ref.watch(rights).allowed,
              ),
              temporaryChatEnforcedProvider.overrideWith(
                (ref) => ref.watch(rights).only,
              ),
            ],
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: StatefulBuilder(
                builder: (_, setState) {
                  update = setState;
                  return Column(
                    children: [
                      // Of a page that is not on screen, which hears nothing.
                      TickerMode(enabled: bar, child: says('page')),
                      if (bar) says('bar'),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        expect(find.text('page ${!on}'), findsOneWidget);

        ProviderScope.containerOf(tester.element(find.byType(Column)))
            .read(rights.notifier)
            .set(right);
        await tester.pump();
        update(() => bar = true);
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('bar $on'), findsOneWidget);
        await tester.pump();
        expect(find.text('page $on'), findsOneWidget);
      },
    );
  }
}
