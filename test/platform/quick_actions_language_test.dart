import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/flutter_system_languages.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the home screen shortcuts follow the language of the device and '
      'the one chosen', (tester) async {
    const channel = MethodChannel('plugins.flutter.io/quick_actions');
    final titles = <List<Object?>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'setShortcutItems') {
        titles.add([
          for (final item in call.arguments as List<Object?>)
            (item! as Map<Object?, Object?>)['localizedTitle'],
        ]);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final device = tester.platformDispatcher
      ..localesTestValue = const [Locale('en')];
    addTearDown(device.clearLocalesTestValue);
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        systemLanguageTagsProvider.overrideWith(flutterSystemLanguageTags),
        chatEntryReadyProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_NoModel.new),
      ],
    );
    addTearDown(container.dispose);
    // Only read, as the app does.
    container.read(quickActionsCoordinatorProvider);
    Future<void> shown(Locale locale) async {
      await tester.pump(const Duration(milliseconds: 100));
      final l10n = lookupAppLocalizations(locale);
      check(titles.last).deepEquals([l10n.newChat, l10n.voiceCallTitle]);
    }

    await shown(const Locale('en'));

    device.localesTestValue = const [Locale('de')];
    await shown(const Locale('de'));

    await container
        .read(appLocaleProvider.notifier)
        .setLocale(const Locale('fr'));
    await shown(const Locale('fr'));
  });
}

class _NoModel extends SelectedModel {
  @override
  Model? build() => null;
}

final class _Storage extends Fake implements OptimizedStorageService {
  @override
  String? getLocaleCode() => null;

  @override
  Future<void> setLocaleCode(String? code) async {}
}
