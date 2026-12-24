import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_input.dart';
import 'package:conduit_core/features/direct_connections/services/direct_local_document_service.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart'
    show kHermesLocalDocumentIdPrefix;
import 'package:conduit_core/services/file_refusal.dart';

/// A file whose id means nothing where its message goes, because it was
/// attached for another model. Thrown before anything is stored or sent.
final class OtherModelFileException implements FileRefusalException {
  OtherModelFileException(String? name)
    : refusal = FileRefusal(
        FileRefusalReason.attachedForAnotherModel,
        name: directShownFileName(name),
      );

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

/// Refuses the first of [ids] that is not [taken] where the message goes. It
/// is named from [states], the files the send takes, or from [files], those
/// a message sent again shows. Never uploaded instead: the user attached it
/// for a model that may be private.
void refuseOtherModelFiles(
  Iterable<String>? ids, {
  required bool Function(String id) taken,
  Iterable<FileUploadState> states = const [],
  Iterable<Map<String, dynamic>> files = const [],
}) {
  for (final id in ids ?? const <String>[]) {
    if (taken(id)) continue;
    final state = states.where((state) => state.fileId == id).firstOrNull;
    final file = files.where((file) => file['url'] == id).firstOrNull;
    throw OtherModelFileException(state?.fileName ?? file?['name']?.toString());
  }
}
