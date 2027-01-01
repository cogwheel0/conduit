import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'auth_grouped_form.dart';

/// Under a sign-in form whose account's session has ended, and on the Welcome
/// page that Back leads to from there: opens the saved accounts. Another one may
/// still be signed in, and switching to it needs no sign-in here.
class ManageAccountsRow extends StatelessWidget {
  const ManageAccountsRow({super.key, this.enabled = true});

  final bool enabled;

  @override
  Widget build(BuildContext context) {
    const key = Key('sign-in-accounts');
    final title = AppLocalizations.of(context)!.accountsManage;
    final open = enabled ? () => context.push(Routes.accounts) : null;
    if (context.usesCupertinoChrome) {
      return Padding(
        padding: const EdgeInsets.only(top: Spacing.lg + Spacing.xs),
        child: AuthGroupedSection(
          children: [
            AuthGroupedRow(
              key: key,
              title: title,
              showChevron: true,
              onTap: open,
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.md),
      child: AdaptiveButton(
        key: key,
        label: title,
        style: AdaptiveButtonStyle.plain,
        useNative: false,
        onPressed: open,
      ),
    );
  }
}
