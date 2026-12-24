import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/url_context.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../../shared/widgets/themed_dialogs.dart';

/// Asks for the address of a web page or a YouTube video, and attaches what the
/// server reads there to the folder's draft.
Future<void> promptFolderWebpage(BuildContext context, WidgetRef ref) async {
  final api = ref.read(apiServiceProvider);
  if (api == null) {
    return;
  }

  final l10n = AppLocalizations.of(context)!;
  String url = '';
  bool submitting = false;
  await ThemedDialogs.showCustom<void>(
    context: context,
    builder: (dialogContext) {
      String? errorText;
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
                        final parsed = Uri.tryParse(url.trim());
                        if (parsed == null ||
                            !(parsed.isScheme('http') ||
                                parsed.isScheme('https'))) {
                          setError(l10n.invalidHttpUrl);
                          return;
                        }
                        setState(() {
                          submitting = true;
                          errorText = null;
                        });
                        try {
                          final trimmedUrl = url.trim();
                          final page = await readUrlContext(api, trimmedUrl);
                          if (page.content.isEmpty) {
                            setError(
                              page.youtube
                                  ? l10n.youtubeTranscriptFetchFailed
                                  : l10n.webpageNoReadableContent,
                            );
                            return;
                          }
                          ref
                              .read(contextAttachmentsProvider.notifier)
                              .addUrlContext(page);

                          if (!context.mounted || !dialogContext.mounted) {
                            return;
                          }
                          Navigator.of(dialogContext).pop();
                        } catch (_) {
                          setError(l10n.failedToAttachContent);
                        } finally {
                          if (context.mounted) {
                            setState(() => submitting = false);
                          }
                        }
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
