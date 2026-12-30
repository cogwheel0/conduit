import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart'
    show getFileUrl;
import 'package:conduit_core/features/direct_connections/services/direct_chat_input.dart';
import 'package:conduit_core/features/direct_connections/services/direct_local_document_service.dart';
import 'package:conduit_core/features/direct_connections/services/openrouter_file_annotations.dart'
    show kOpenRouterFileAnnotationsMetadataKey;
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart'
    show kHermesLocalDocumentIdPrefix;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';

/// A file whose id means nothing where its message goes, because it was
/// attached for another model. Thrown before anything is stored or sent.
final class OtherModelFileException implements FileRefusalException {
  OtherModelFileException(
    String? name, {
    FileRefusalReason reason = FileRefusalReason.attachedForAnotherModel,
  }) : refusal = FileRefusal(reason, name: directShownFileName(name));

  @override
  final FileRefusal refusal;

  @override
  String toString() => '$refusal';
}

/// Whether [id] names a document only this device has: one kept here for a
/// Direct, Apple or Hermes model's own request. A server given the id finds
/// no file and answers without it. A picture is no such file: its id is its
/// data.
bool isDeviceDocumentId(String id) =>
    id.startsWith(kDirectLocalDocumentAttachmentPrefix) ||
    id.startsWith(kDirectOpenRouterPdfAttachmentPrefix) ||
    id.startsWith(kHermesLocalDocumentIdPrefix);

/// Whether no server holds [file], one of a message's: it was sent to a Hermes
/// agent, or kept here for a model's own request. What the message says of it
/// (name, type, size) is all there is, and there is nothing to open.
bool isFileOnNoServer(Object? file) =>
    file is Map &&
    (const {
          'hermes_local',
          'hermes_desktop_file',
          'hermes_responses_file',
          'direct_local',
          'direct_openrouter_pdf',
        }.contains(file['source']) ||
        isDeviceDocumentId(getFileUrl(file) ?? ''));

/// Whether [question] can be sent again as its message has it. A file that went
/// to Hermes as it was, or a PDF to OpenRouter, is there by its name alone; what
/// OpenRouter read in a PDF is in the [answer] it gave, which names those it read.
/// Whether that, and a document's text, is from here is asked as it is sent again.
bool questionGoesAgain(ChatMessage? question, {ChatMessage? answer}) =>
    !(question?.files ?? const <Map<String, dynamic>>[]).any(
      (file) => switch (file['source']) {
        'hermes_desktop_file' || 'hermes_responses_file' => true,
        'direct_openrouter_pdf' =>
          switch (answer?.metadata?[kOpenRouterFileAnnotationsMetadataKey]) {
            {'attachmentIds': final List read} => !read.contains(file['url']),
            _ => true,
          },
        _ => false,
      },
    );

/// [questionGoesAgain] of what answer [index] of [messages] replies to.
bool answerGoesAgain(List<ChatMessage> messages, int index) {
  for (var at = index - 1; at >= 0; at--) {
    if (messages[at].role == 'user') {
      return questionGoesAgain(messages[at], answer: messages[index]);
    }
  }
  return true;
}

/// Every id [message]'s files go by: its attachments, and the address in
/// each file it shows (a device document's own `id` is another).
Iterable<String> messageFileIds(ChatMessage message) => [
  ...?message.attachmentIds,
  for (final file in message.files ?? const <Map<String, dynamic>>[])
    if (file['url'] case final String url) url,
];

/// Refuses the first of [ids] that is not [taken] where the message goes. It
/// is named from [states], the files the send takes, or from [files], those
/// a message sent again shows. Never uploaded instead: the user attached it
/// for a model that may be private.
void refuseOtherModelFiles(
  Iterable<String>? ids, {
  required bool Function(String id) taken,
  Iterable<FileUploadState> states = const [],
  Iterable<Map<String, dynamic>> files = const [],
  FileRefusalReason reason = FileRefusalReason.attachedForAnotherModel,
}) {
  for (final id in ids ?? const <String>[]) {
    if (taken(id)) continue;
    final state = states.where((state) => state.fileId == id).firstOrNull;
    final file = files.where((file) => file['url'] == id).firstOrNull;
    throw OtherModelFileException(
      state?.fileName ?? file?['name']?.toString(),
      reason: reason,
    );
  }
}
