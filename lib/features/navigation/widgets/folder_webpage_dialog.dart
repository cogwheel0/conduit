import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/chat/services/url_context.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../../shared/widgets/themed_dialogs.dart';

/// Asks for the address of a web page or a YouTube video, and attaches what the
/// server reads there to the folder's draft. It waits for an account's client
/// on its way, and is dropped once another draft is open.
Future<void> promptFolderWebpage(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  if (openWebUiAccountGone(container)) return;
  final session = container.read(openWebUiAuthSessionEpochProvider);
  // Whose draft the composer holds, and which one: a folder's next draft is
  // kept under the same key.
  Object draft() => (
    composerDraftKey(container.read(composerDraftContextProvider)),
    container.read(chatPicksSessionProvider.notifier).conversation,
  );
  final asked = draft();

  final l10n = AppLocalizations.of(context)!;
  String url = '';
  bool submitting = false;
  String? errorText;
  await ThemedDialogs.showCustom<void>(
    context: context,
    builder: (dialogContext) {
      return StatefulBuilder(
        builder: (innerContext, setState) {
          void setError(String? message) {
            setState(() {
              errorText = message;
            });
          }

          return ThemedDialogs.buildBase(
            context: innerContext,
            title: l10n.webPage,
            content: SizedBox(
              width: 400,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.attachWebpageDescription,
                    style: Theme.of(innerContext).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  AdaptiveTextField(
                    placeholder: 'https://example.com/article',
                    decoration: innerContext.conduitInputStyles
                        .standard(
                          hint: 'https://example.com/article',
                          error: errorText,
                        )
                        .copyWith(labelText: l10n.webpageUrlLabel),
                    onChanged: (value) {
                      url = value;
                      if (errorText != null) {
                        setError(null);
                      }
                    },
                    autofocus: true,
                    keyboardType: TextInputType.url,
                  ),
                ],
              ),
            ),
            actions: [
              AdaptiveButton(
                onPressed: submitting
                    ? null
                    : () {
                        Navigator.of(dialogContext).pop();
                      },
                label: l10n.cancel,
                style: AdaptiveButtonStyle.plain,
              ),
              AdaptiveButton.child(
                style: AdaptiveButtonStyle.filled,
                onPressed: submitting
                    ? null
                    : () async {
                        setState(() {
                          submitting = true;
                          errorText = null;
                        });
                        final refusal = await attachUrlContext(
                          url,
                          ownerIsCurrent: () => draft() == asked,
                          read: (url) => sendInOpenWebUiSession(
                            container,
                            session,
                            (api) => readUrlContext(api, url),
                          ),
                          attach: container
                              .read(contextAttachmentsProvider.notifier)
                              .addUrlContext,
                        );
                        // Closed meanwhile: there is nothing to say it in.
                        if (!dialogContext.mounted) return;
                        final route = ModalRoute.of(dialogContext);
                        if (route == null || !route.isActive) return;
                        if (refusal == null) {
                          final navigator = Navigator.of(dialogContext);
                          // Under another screen, it goes from there.
                          route.isCurrent
                              ? navigator.pop()
                              : navigator.removeRoute(route);
                          return;
                        }
                        setState(() {
                          submitting = false;
                          errorText = switch (refusal) {
                            UrlContextRefusal.ownerChanged =>
                              l10n.attachmentOwnerChanged,
                            UrlContextRefusal.invalidUrl => l10n.invalidHttpUrl,
                            UrlContextRefusal.noTranscript =>
                              l10n.youtubeTranscriptFetchFailed,
                            UrlContextRefusal.noReadableContent =>
                              l10n.webpageNoReadableContent,
                            UrlContextRefusal.failed =>
                              l10n.failedToAttachContent,
                          };
                        });
                      },
                child: submitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: AdaptiveProgressIndicator(strokeWidth: 2),
                      )
                    : Text(l10n.attach),
              ),
            ],
          );
        },
      );
    },
  );
}
