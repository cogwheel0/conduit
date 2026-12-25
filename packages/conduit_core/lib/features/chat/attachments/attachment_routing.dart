// Where an attached file goes, decided by the core and told to the client:
// the destination for a chat's next message ([attachmentRouteFor], over the
// facts a send is routed by), a Direct model's limits
// ([directAttachmentLimits]) and one file's verdict under them
// ([directFileVerdict]). Clients show these verdicts; one that must apply a
// rule itself runs the cases in `test/fixtures/transcript/attachment_route.json`.
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show ChatSendRefusal, ChatSendRouteFacts, chatSendRefusal;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectMaxDecodedImageBytes;
import 'package:conduit_core/features/direct_connections/services/direct_local_document_service.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelSource;
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:meta/meta.dart';

/// Where the next message's files go.
enum AttachmentDestination {
  /// Uploaded to the signed-in Open WebUI server when attached.
  openWebUi,

  /// Kept on this device and sent with the message to the Hermes
  /// connection in use, never to another backend.
  hermes,

  /// Kept on this device; the Direct (or Apple) model's own request carries
  /// them. Never uploaded to a server.
  device,

  /// Uploaded to the LibreChat account's server when attached.
  libreChat,

  /// Not known yet: keep the bytes on this device and send them nowhere.
  pending,

  /// Refused ([AttachmentRoute.refusal] says why).
  refused,
}

/// Where a file was going when it was attached: it goes there or nowhere,
/// whatever model is chosen later.
@immutable
final class AttachedFor {
  const AttachedFor(this.destination, {this.account, this.session});

  final AttachmentDestination destination;

  /// The account it is uploaded to; null for any other place, and while that
  /// is still loading.
  final String? account;

  /// The Open WebUI sign-in it is uploaded under, as [account].
  final String? session;

  /// This place, with what was not known of it yet taken from [now].
  AttachedFor settledBy(AttachedFor now) => AttachedFor(
    destination,
    account: account ?? now.account,
    session: session ?? now.session,
  );

  /// Whether a file attached [now] goes to another place, as far as both are
  /// known.
  bool isElsewhere(AttachedFor now) =>
      destination != now.destination || settledBy(now) != now.settledBy(this);

  @override
  bool operator ==(Object other) =>
      other is AttachedFor &&
      other.destination == destination &&
      other.account == account &&
      other.session == session;

  @override
  int get hashCode => Object.hash(destination, account, session);
}

/// Why a chat takes no files.
enum AttachmentRouteRefusal {
  /// A Hermes model in a chat that is not a Hermes chat of its own: the
  /// chat is stored on its server with its files.
  hermesNotItsOwnChat,

  /// The Hermes connection in use takes no files from this host.
  hermesTakesNoFiles,
}

/// The verdict on where a chat's next message's files go.
final class AttachmentRoute {
  const AttachmentRoute(this.destination, {this.refusal, this.sendRefusal});

  final AttachmentDestination destination;

  /// Why the files are refused when the message itself would be sent.
  final AttachmentRouteRefusal? refusal;

  /// Why the message itself would be refused ([chatSendRefusal]): its files
  /// are refused (or, with no model yet, wait) and go to no server.
  final ChatSendRefusal? sendRefusal;

  Map<String, Object?> toJson() => <String, Object?>{
    'destination': destination.name,
    if (refusal != null) 'refusal': refusal!.name,
    if (sendRefusal != null) 'sendRefusal': sendRefusal!.name,
  };

  @override
  bool operator ==(Object other) =>
      other is AttachmentRoute &&
      other.destination == destination &&
      other.refusal == refusal &&
      other.sendRefusal == sendRefusal;

  @override
  int get hashCode => Object.hash(destination, refusal, sendRefusal);

  @override
  String toString() => 'AttachmentRoute(${toJson()})';
}

/// Where files attached now go, for the next message as [facts] route it
/// (`chatSendRouteFactsFor`, the one reading of which backend a send goes
/// to) in [chatId] (null: a new chat).
///
/// Decided after the send's own verdict ([chatSendRefusal], with
/// [directLocalChat] and [directModelUnbound] as `attachmentRouteForChat`
/// reads them): a file is never sent anywhere for a message the send will refuse.
/// With no model yet it waits; any other refusal refuses it.
///
/// [channel]: a channel's message, which goes to its Open WebUI server.
/// [hermesTakesFiles]: whether this host can carry files to the Hermes
/// connection in use (the phone reads them itself; `conduitd` only through
/// a Desktop Gateway that stages uploads, `hermesConnectionTakesFiles`);
/// null while that is not known.
///
/// A Direct connection reached through an Open WebUI server sends through
/// that server, so its files go there as the server's own models' do; one
/// reached from the device (Apple's models too) keeps them on the device.
AttachmentRoute attachmentRouteFor(
  ChatSendRouteFacts facts, {
  required String? chatId,
  required bool directLocalChat,
  required bool directModelUnbound,
  bool temporaryAllowed = true,
  bool channel = false,
  bool? hermesTakesFiles,
}) {
  if (channel) return const AttachmentRoute(AttachmentDestination.openWebUi);
  final sendRefusal = chatSendRefusal(
    facts,
    newChat: chatId == null,
    directLocalChat: directLocalChat,
    directModelUnbound: directModelUnbound,
    temporaryAllowed: temporaryAllowed,
  );
  if (sendRefusal != null) {
    return AttachmentRoute(
      sendRefusal == ChatSendRefusal.noModel
          ? AttachmentDestination.pending
          : AttachmentDestination.refused,
      sendRefusal: sendRefusal,
    );
  }
  if (facts.hermesModel) {
    if (!hermesFilesAllowedInChat(chatId)) {
      return const AttachmentRoute(
        AttachmentDestination.refused,
        refusal: AttachmentRouteRefusal.hermesNotItsOwnChat,
      );
    }
    return switch (hermesTakesFiles) {
      null => const AttachmentRoute(AttachmentDestination.pending),
      false => const AttachmentRoute(
        AttachmentDestination.refused,
        refusal: AttachmentRouteRefusal.hermesTakesNoFiles,
      ),
      true => const AttachmentRoute(AttachmentDestination.hermes),
    };
  }
  if (facts.libreChatModel) {
    return const AttachmentRoute(AttachmentDestination.libreChat);
  }
  if (facts.directBinding == DirectModelSource.device) {
    return const AttachmentRoute(AttachmentDestination.device);
  }
  // Open WebUI only on a positive answer: a Direct connection the server
  // sends through, or a model of the server's own (chosen, routed by no other
  // backend, not a minted Direct one without its connection: that was
  // refused above).
  if (facts.directBinding == DirectModelSource.openWebUi ||
      (facts.modelSelected &&
          !facts.hermesModel &&
          !facts.libreChatModel &&
          !facts.libreChatChat &&
          facts.directBinding == null)) {
    return const AttachmentRoute(AttachmentDestination.openWebUi);
  }
  return const AttachmentRoute(AttachmentDestination.pending);
}

/// What one message to a Direct (or Apple) model may carry.
final class DirectAttachmentLimits {
  const DirectAttachmentLimits({
    required this.images,
    required this.pdf,
    required this.maxImages,
    this.maxDocuments = kDirectMaxLocalDocuments,
    this.maxDocumentBytes = kDirectMaxLocalDocumentBytes,
    this.maxPdfBytesTotal = kDirectMaxAggregatePdfBytes,
    this.maxImageBytesTotal = kDirectMaxDecodedImageBytes,
    this.documentExtensions = kDirectLocalDocumentPickerExtensions,
  });

  /// The model reads images.
  final bool images;

  /// The model reads PDFs itself (OpenRouter's `pdf_input`).
  final bool pdf;

  final int maxImages;
  final int maxDocuments;
  final int maxDocumentBytes;
  final int maxPdfBytesTotal;
  final int maxImageBytesTotal;

  /// The documents read on this device, by extension (no dot).
  final List<String> documentExtensions;

  Map<String, Object?> toJson() => <String, Object?>{
    'images': images,
    'pdf': pdf,
    'maxImages': maxImages,
    'maxDocuments': maxDocuments,
    'maxDocumentBytes': maxDocumentBytes,
    'maxPdfBytesTotal': maxPdfBytesTotal,
    'maxImageBytesTotal': maxImageBytesTotal,
    'documentExtensions': documentExtensions,
  };
}

/// The PDFs of one message, together: two documents' worth.
const int kDirectMaxAggregatePdfBytes = 2 * kDirectMaxLocalDocumentBytes;

/// The limits for a Direct model that reads images or not ([images]), reads
/// PDFs itself or not ([pdfInput]), and takes [maxImages] images a request
/// (`effectiveDirectMaxImagesPerRequest`).
DirectAttachmentLimits directAttachmentLimits({
  required bool images,
  required bool pdfInput,
  required int maxImages,
}) =>
    DirectAttachmentLimits(images: images, pdf: pdfInput, maxImages: maxImages);

/// A file already attached to the same message, as the rules count it:
/// one not failed, other than the one being decided.
final class DirectTrayFile {
  const DirectTrayFile({
    required this.name,
    required this.isImage,
    required this.bytes,
  });

  final String name;
  final bool isImage;

  /// What it sends as: a document's size, an image's decoded bytes.
  final int bytes;
}

/// How a file goes in a message to a Direct model.
enum DirectFileKind {
  /// Its text is read on this device and sent (`direct-local:`).
  localDocument,

  /// The PDF itself goes in the request (`direct-openrouter-pdf:`).
  openRouterPdf,

  /// The image goes inline, within [DirectFileVerdict.imageBudgetBytes].
  inlineImage,
}

/// Why a message to a Direct model does not take a file; a client says it in
/// words of its own.
enum DirectAttachmentRefusal {
  unsupportedDocument,
  tooManyDocuments,
  documentTooLarge,
  pdfsTooLarge,
  noImages,
  tooManyImages,
  imagesTooLarge,
}

/// The verdict on one file for a message to a Direct model: how it goes,
/// or why it is refused and the limit it met.
final class DirectFileVerdict {
  const DirectFileVerdict.takes(this.kind, {this.imageBudgetBytes})
    : refusal = null,
      limit = null;

  const DirectFileVerdict.refused(this.refusal, {this.limit})
    : kind = null,
      imageBudgetBytes = null;

  final DirectFileKind? kind;

  /// For an image: the most bytes it may send as, alongside the others
  /// (the host scales it down to fit, or it is refused).
  final int? imageBudgetBytes;

  final DirectAttachmentRefusal? refusal;
  final int? limit;

  bool get refused => refusal != null;

  Map<String, Object?> toJson() => <String, Object?>{
    if (kind != null) 'kind': kind!.name,
    if (imageBudgetBytes != null) 'imageBudgetBytes': imageBudgetBytes,
    if (refusal != null) 'refusal': refusal!.name,
    if (limit != null) 'limit': limit,
  };

  @override
  bool operator ==(Object other) =>
      other is DirectFileVerdict &&
      other.kind == kind &&
      other.imageBudgetBytes == imageBudgetBytes &&
      other.refusal == refusal &&
      other.limit == limit;

  @override
  int get hashCode => Object.hash(kind, imageBudgetBytes, refusal, limit);

  @override
  String toString() => 'DirectFileVerdict(${toJson()})';
}

/// Whether [name] (a file of [bytes]) may go in a message to a Direct model
/// under [limits], with [others] already attached to it; checked in the
/// phone's order, the first refusal wins.
DirectFileVerdict directFileVerdict({
  required String name,
  required int bytes,
  required bool isImage,
  required DirectAttachmentLimits limits,
  List<DirectTrayFile> others = const <DirectTrayFile>[],
}) {
  if (!isImage) {
    final pdf = limits.pdf && isDirectOpenRouterPdfFileNameSupported(name);
    if (!pdf && !isDirectLocalDocumentFileNameSupported(name)) {
      return const DirectFileVerdict.refused(
        DirectAttachmentRefusal.unsupportedDocument,
      );
    }
    final documents = others.where((f) => !f.isImage).length + 1;
    if (documents > limits.maxDocuments) {
      return DirectFileVerdict.refused(
        DirectAttachmentRefusal.tooManyDocuments,
        limit: limits.maxDocuments,
      );
    }
    if (bytes > limits.maxDocumentBytes) {
      return DirectFileVerdict.refused(
        DirectAttachmentRefusal.documentTooLarge,
        limit: limits.maxDocumentBytes,
      );
    }
    if (pdf) {
      final pdfBytes = others
          .where(
            (f) => !f.isImage && isDirectOpenRouterPdfFileNameSupported(f.name),
          )
          .fold<int>(bytes, (sum, f) => sum + f.bytes);
      if (pdfBytes > limits.maxPdfBytesTotal) {
        return DirectFileVerdict.refused(
          DirectAttachmentRefusal.pdfsTooLarge,
          limit: limits.maxPdfBytesTotal,
        );
      }
      return const DirectFileVerdict.takes(DirectFileKind.openRouterPdf);
    }
    return const DirectFileVerdict.takes(DirectFileKind.localDocument);
  }
  if (!limits.images) {
    return const DirectFileVerdict.refused(DirectAttachmentRefusal.noImages);
  }
  final images = others.where((f) => f.isImage).toList(growable: false);
  if (images.length + 1 > limits.maxImages) {
    return DirectFileVerdict.refused(
      DirectAttachmentRefusal.tooManyImages,
      limit: limits.maxImages,
    );
  }
  final budget =
      limits.maxImageBytesTotal -
      images.fold<int>(0, (sum, f) => sum + f.bytes);
  if (budget <= 0) {
    return DirectFileVerdict.refused(
      DirectAttachmentRefusal.imagesTooLarge,
      limit: limits.maxImageBytesTotal,
    );
  }
  return DirectFileVerdict.takes(
    DirectFileKind.inlineImage,
    imageBudgetBytes: budget,
  );
}
