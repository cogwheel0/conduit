import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/account_storage_isolation.dart'
    show conversationUsesOpenWebUiStorage;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';

/// Run on a code block, as Open WebUI's web client offers it with the
/// server's own engine (`CodeBlock.svelte`, `config.code.engine ===
/// 'jupyter'`): the code goes to `POST /api/v1/utils/code/execute`, runs
/// once in a new Jupyter kernel there, and its output comes back. Nothing
/// runs on this computer; where the web client would run the block in the
/// browser (Pyodide) there is no Run.

/// Whether [config], read from the server [serverId], runs code blocks on
/// the server: the one rule behind both the offer and the call's refusal.
bool codeExecutionAvailableFor({
  required BackendConfig? config,
  required String? serverId,
}) =>
    config != null &&
    serverId != null &&
    config.serverId == serverId &&
    config.runsCodeOnServer;

/// Whether the signed-in Open WebUI account's server runs code blocks now
/// ([codeExecutionAvailableFor] on the active server's config). False with
/// no signed-in Open WebUI account and while the config loads. Follows the
/// config as it is read again (another account, a refresh).
final codeExecutionAvailableProvider = Provider<bool>((ref) {
  final api = ref.watch(apiServiceProvider);
  if (api == null || !ref.watch(openWebUiAccountAvailableProvider)) {
    return false;
  }
  return codeExecutionAvailableFor(
    config: settledServerAnswer<BackendConfig?>(
      ref.watch(backendConfigProvider),
    ),
    serverId: api.serverConfig.id,
  );
});

/// Whether [conversation]'s code blocks may be run when its server allows:
/// an Open WebUI chat. A Direct, LibreChat or Hermes session's chat never
/// reaches the Open WebUI server, so it has no Run. A temporary chat keeps
/// no storage to tell by: it is a Direct or Hermes one when an answer came
/// that way.
bool chatRunsCode(Conversation? conversation, {bool temporary = false}) =>
    chatIsOpenWebUis(conversation, temporary: temporary);

/// Whether [conversation] is the Open WebUI account's, told as [chatRunsCode]
/// says.
bool chatIsOpenWebUis(Conversation? conversation, {bool temporary = false}) {
  if (!conversationUsesOpenWebUiStorage(conversation)) return false;
  if (!temporary) return true;
  return !conversation!.messages.any((message) {
    final transport = message.metadata?['transport'];
    return transport == kDirectTransport || transport == kHermesTransport;
  });
}

/// The most text of one kind (output, errors, result) kept from a run, in
/// UTF-16 code units (a character outside the Basic Multilingual Plane
/// counts two; a cut never splits one).
const int kCodeRunTextLimit = 100000;

/// The most pictures kept from a run, and their most bytes together.
const int kCodeRunImageLimit = 10;
const int kCodeRunImageBytesLimit = 16 * 1024 * 1024;

const String _pngDataPrefix = 'data:image/png;base64';

/// What a run on the server printed and returned, as the web client
/// splits it: the printed text, the errors (a traceback, or the server's
/// "Execution timed out."), the result's text, and the PNG pictures the
/// code drew (lines of `data:image/png;base64,…` in the printed text or the
/// result, taken out of the text).
@immutable
final class CodeRunOutput {
  const CodeRunOutput({
    this.stdout = '',
    this.stderr = '',
    this.result = '',
    this.images = const <String>[],
    this.truncated = false,
  });

  /// Plain text: terminal colour codes taken out.
  final String stdout;
  final String stderr;
  final String result;

  /// Each picture's PNG bytes, in base64.
  final List<String> images;

  /// Some of the output was left out: text past [kCodeRunTextLimit], or
  /// pictures past [kCodeRunImageLimit] or [kCodeRunImageBytesLimit].
  final bool truncated;

  /// The server's answer, as `execute_code_jupyter` gives it.
  factory CodeRunOutput.fromServer(Map<String, dynamic> body) {
    var truncated = false;
    var imageBytes = 0;
    final images = <String>[];

    String text(Object? value) {
      if (value is! String || value.isEmpty) return '';
      final kept = <String>[];
      for (final line in value.split('\n')) {
        if (!line.startsWith(_pngDataPrefix)) {
          kept.add(line);
          continue;
        }
        final comma = line.indexOf(',');
        final data = comma < 0 ? '' : line.substring(comma + 1).trim();
        if (data.isEmpty) continue;
        // Weighed from its base64 before anything is decoded, so a picture
        // past the limits is never held decoded.
        if (images.length >= kCodeRunImageLimit ||
            imageBytes + _decodedLength(data) > kCodeRunImageBytesLimit) {
          truncated = true;
          continue;
        }
        final int size;
        try {
          size = base64.decode(data).length;
        } on FormatException {
          continue;
        }
        if (size == 0) continue;
        imageBytes += size;
        images.add(data);
      }
      var plain = _withoutTerminalCodes(kept.join('\n')).trim();
      if (plain.length > kCodeRunTextLimit) {
        truncated = true;
        var end = kCodeRunTextLimit;
        // Never half of a UTF-16 pair, which no JSON reader takes.
        final last = plain.codeUnitAt(end - 1);
        if (last >= 0xD800 && last <= 0xDBFF) end--;
        plain = plain.substring(0, end);
      }
      return plain;
    }

    final stdout = text(body['stdout']);
    final result = text(body['result']);
    final stderr = text(body['stderr']);
    return CodeRunOutput(
      stdout: stdout,
      stderr: stderr,
      result: result,
      images: List.unmodifiable(images),
      truncated: truncated,
    );
  }
}

/// The bytes [data] (base64) decodes to: three per four characters, less
/// one per `=` of padding.
int _decodedLength(String data) {
  var padding = 0;
  for (var i = data.length - 1; i >= 0 && data[i] == '='; i--) {
    padding++;
  }
  return data.length * 3 ~/ 4 - padding;
}

/// ANSI escape sequences (Jupyter colours its tracebacks): the output is
/// drawn as plain text.
final RegExp _terminalCodes = RegExp(
  r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])',
);

String _withoutTerminalCodes(String text) =>
    text.contains('\x1B') ? text.replaceAll(_terminalCodes, '') : text;

/// Runs [code] on [api]'s server, sent only with [auth]'s sign-in. Throws
/// what the request throws (a refusal, a lost connection).
Future<CodeRunOutput> runCodeOnServer(
  ApiService api,
  String code, {
  required ApiAuthSnapshot auth,
}) async =>
    CodeRunOutput.fromServer(await api.executeCode(code, authSnapshot: auth));
