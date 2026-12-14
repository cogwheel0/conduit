import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompt_form.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:url_launcher/url_launcher.dart' show LaunchMode;

import '../../../shared/utils/external_link_launcher.dart';
import '../../prompts/widgets/prompt_variable_dialog.dart';

/// The composer's tool rows for a LibreChat model: the server's own tools,
/// then the user's MCP servers. Their ids map to the turn's
/// `ephemeralAgent` when it is sent.
List<Tool> libreChatComposerTools(
  AppLocalizations l10n,
  LibreChatComposerOptions options,
) => options.tools(
  webSearchLabel: l10n.webSearch,
  codeLabel: l10n.codeInterpreter,
  fileSearchLabel: l10n.libreChatFileSearch,
  fileSearchDescription: l10n.libreChatFileSearchDescription,
  connectDescription: l10n.libreChatMcpConnect,
  serverDescription: l10n.directMcpContentServer,
);

/// When [toolId] is a LibreChat MCP server that still needs signing in to,
/// opens the LibreChat web app, where that happens, and returns true: the
/// server cannot be used until then, so it is not switched on.
bool openLibreChatConnectionIfNeeded(WidgetRef ref, String toolId) {
  if (!toolId.startsWith(kLibreChatMcpToolIdPrefix)) return false;
  final options = ref.read(libreChatComposerOptionsProvider).asData?.value;
  if (options?.needsConnection(toolId) != true) return false;
  final baseUrl = ref.read(libreChatFileBaseUrlProvider);
  if (baseUrl != null) {
    // The system browser, where the user is signed in to LibreChat.
    unawaited(
      launchExternalLink(
        baseUrl,
        scope: 'librechat/mcp',
        mode: LaunchMode.externalApplication,
      ),
    );
  }
  return true;
}

/// Asks for the blanks in a LibreChat [prompt] and returns its text filled
/// in, LibreChat's way; null when the user cancels.
///
/// The form is the app's prompt-variable dialog, fed variables read with
/// LibreChat's grammar: `{{name}}` is a text field, `{{name:a|b}}` a choice.
/// Open WebUI's parser never reads a LibreChat prompt.
Future<String?> fillLibreChatPromptInteractively(
  BuildContext context,
  Prompt prompt, {
  String? userName,
}) async {
  final form = LibreChatPromptForm(prompt.content);
  final fields = form.fields;
  if (fields.isEmpty) return form.fill(const {}, userName: userName);
  final answers = await PromptVariableDialog.show(
    context,
    variables: fields,
    promptTitle: prompt.title,
  );
  return answers == null ? null : form.fill(answers, userName: userName);
}
