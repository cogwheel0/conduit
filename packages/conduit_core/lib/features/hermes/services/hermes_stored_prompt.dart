/// A user prompt as a Hermes gateway stores it, split back into the words
/// the person typed and the files the gateway attached.
///
/// The gateway stores what it sent the model: the typed words, then a
/// reference per file in its own staging folders (`@file:` from
/// `file.attach`, `@image:` per staged image, a `[User attached PDF: …]`
/// line for a PDF sent as pages), the files' contents after
/// `--- Attached Context ---`, and, for images, `@image:` lines or
/// `[Image attached at: …]` hints after everything else
/// (`tui_gateway/session_history.py` `_build_persist_message_with_image_refs`,
/// `agent/context_references.py`, `agent/image_routing.py`).
library;

import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart'
    show sanitizeHermesDocumentFilename;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show kHermesFilesOnlyPrompt;

/// A stored user prompt split by [splitHermesStoredPrompt].
final class HermesStoredPrompt {
  const HermesStoredPrompt._(this.text, this.files);

  /// What the person typed. The stored text itself when the gateway added
  /// nothing this recognizes.
  final String text;

  /// A metadata-only descriptor (source `hermes_desktop_file`, a display
  /// name, no address) per file the gateway attached, in stored order.
  final List<Map<String, dynamic>> files;
}

/// [stored], a user row's text, as the words typed and the files attached.
///
/// Only the gateway's own additions are taken off: the attached context
/// and its warnings, references into folders named as its staging folders
/// are ([_hermesStagedFile], [_hermesStagedImage]) after the words, its
/// `[User attached …]` lines, and its stand-ins for no words. A reference
/// the person typed to anywhere else stays in the text. [carriedImages] is how
/// many images the row carries as data: when it is as many as the image
/// references, those references are the carried images and add no chip.
/// Carried images stay the row's pictures, a PDF's pages included: they
/// are what the model was shown, and what a replayed history shows it.
HermesStoredPrompt splitHermesStoredPrompt(
  String stored, {
  int carriedImages = 0,
}) {
  var begin = 0;
  var end = stored.length;

  // Images are named after everything else, each followed by a stand-in
  // where the store keeps text only.
  var placeholders = 0;
  for (var line = _lastLine(stored, end); _isImagePlaceholder(line.text);) {
    placeholders++;
    end = line.start;
    line = _lastLine(stored, end);
  }
  final tailImages = <_Attachment>[];
  for (var line = _lastLine(stored, end); ; line = _lastLine(stored, end)) {
    final image = _stagedImage(line.text);
    if (image == null) break;
    tailImages.add(image);
    end = line.start;
  }
  var changed = tailImages.isNotEmpty || placeholders > 0;
  if (placeholders > 0 && placeholders != tailImages.length) {
    end = stored.length;
    tailImages.clear();
    changed = false;
  }

  // The gateway writes these only after a prompt that references
  // something, so one typed after an address, or after nothing, is typed.
  final reference = _contextReference.firstMatch(stored)?.start ?? -1;
  for (final delimiter in const [_attachedContext, _contextWarnings]) {
    final at = reference < 0 ? -1 : stored.indexOf(delimiter, reference);
    if (at >= 0 && at < end) {
      end = at;
      changed = true;
    }
  }

  final attachments = <_Attachment>[];
  for (var line = _lastLine(stored, end); ; line = _lastLine(stored, end)) {
    final attachment = _stagedAttachment(line.text);
    if (attachment == null) break;
    attachments.add(attachment);
    end = line.start;
  }
  final leading = <_Attachment>[];
  while (begin < end) {
    final newline = stored.indexOf('\n', begin);
    final lineEnd = newline < 0 || newline > end ? end : newline;
    if (lineEnd - begin > _maxReferenceLine) break;
    final attachment = _attachedLine(
      stored.substring(begin, lineEnd).trim(),
      leadingOnly: true,
    );
    if (attachment == null) break;
    leading.add(attachment);
    begin = lineEnd == end ? end : lineEnd + 1;
  }
  // Both were read from the last line back.
  final found = [...leading, ...attachments.reversed, ...tailImages.reversed];
  // A picture's caption stands for the words of a prompt that had none;
  // the picture itself is the reference after it.
  final pictured = found.any(
    (a) => a.kind == _AttachmentKind.image || a.kind == _AttachmentKind.page,
  );
  final all = [
    for (final a in found)
      if (a.kind != _AttachmentKind.caption)
        a
      else if (!pictured)
        _Attachment(_AttachmentKind.file, a.name),
  ];
  if (all.isEmpty && !changed) {
    return HermesStoredPrompt._(stored, const []);
  }

  var text = stored.substring(begin, end).trimRight();
  // The stand-ins for no words: the client's for any file, the gateway's
  // for a picture. With a file that is no picture, the gateway's caption
  // is the person's own words.
  if (all.isNotEmpty &&
      (text.trim() == kHermesFilesOnlyPrompt ||
          (text.trim() == kHermesDefaultImageCaption &&
              (pictured || carriedImages > 0)))) {
    text = '';
  }

  final hasPdf = all.any((a) => a.kind == _AttachmentKind.pdf);
  final images = [
    for (final a in all)
      if (a.kind == _AttachmentKind.image || a.kind == _AttachmentKind.page) a,
  ];
  final carried = carriedImages > 0 && carriedImages == images.length;
  final files = <Map<String, dynamic>>[
    for (final a in all)
      if (switch (a.kind) {
        _AttachmentKind.file ||
        _AttachmentKind.pdf ||
        _AttachmentKind.caption => true,
        _AttachmentKind.image => !carried,
        _AttachmentKind.page => !carried && !hasPdf,
      })
        a.descriptor(),
  ];
  return HermesStoredPrompt._(text, List.unmodifiable(files));
}

/// The files of a [stored] prompt that a model has with it, by the names that
/// [splitHermesStoredPrompt] gives them: [texts] whose contents are in it, and [pdfs]
/// that are among its pictures. Of any other, Hermes writes down only where it lies on
/// its own machine (`_on_disk_reference_block` in `agent/context_references.py`).
/// [pictures] says of each picture that the prompt names, in order, which PDF it is a
/// page of; null for none, and for all where the pages don't add up.
({Set<String> texts, Set<String> pdfs, List<String?> pictures})
hermesFilesInPrompt(String stored) {
  final context = stored.indexOf(_attachedContext);
  final words = context < 0 ? stored : stored.substring(0, context);
  final named = [
    for (final line in stored.split('\n')) ?_stagedImage(line.trim()),
  ];
  final pages = named.where((one) => one.kind == _AttachmentKind.page).length;
  final pdfs = <String>{};
  // Never more of them than there are pictures, whatever a line claims.
  final pageOf = <String>[];
  var fits = true;
  for (final line in words.split('\n')) {
    final pdf = _attachedPdf.firstMatch(line.trim());
    if (pdf == null) continue;
    final name = sanitizeHermesDocumentFilename(pdf.group(1)!);
    pdfs.add(name);
    final count = int.parse(pdf.group(2)!);
    fits = fits && count <= pages - pageOf.length;
    if (fits) pageOf.addAll(Iterable.generate(count, (_) => name));
  }
  fits = fits && pageOf.length == pages;
  var page = 0;
  return (
    texts: {
      if (context >= 0)
        for (final match in _inlinedFile.allMatches(stored, context))
          ?_stagedAttachment(match.group(1)!)?.name,
    },
    pdfs: pdfs,
    pictures: [
      for (final one in named)
        fits && one.kind == _AttachmentKind.page ? pageOf[page++] : null,
    ],
  );
}

/// Whether [file], a message's file, is a PDF.
bool isHermesPdfFile(Map<String, dynamic> file) {
  final type = file['content_type'];
  final name = file['name'];
  return (type is String && type.toLowerCase() == 'application/pdf') ||
      (name is String && name.toLowerCase().endsWith('.pdf'));
}

/// Whether [line] is a reference to a file or an image by its path
/// (`@file:`, `@image:`, `[Image attached at: …]`), wherever it points.
bool isHermesPathReferenceLine(String line) =>
    _referenceValue(line, const ['@file:', '@image:']) != null ||
    _imageHint(line) != null;

const String _attachedContext = '\n\n--- Attached Context ---\n\n';
const String _contextWarnings = '\n\n--- Context Warnings ---\n';

/// Where a prompt read from a session keeps the text Hermes stored for it,
/// in its metadata, when the chat shows less: the model was given that
/// text, the files' context included, and is given it again when the
/// history is replayed.
const String kHermesStoredPromptMeta = 'hermesStoredPrompt';

/// What the gateway stores as the words of a picture sent with none.
const String kHermesDefaultImageCaption = 'What do you see in this image?';

/// A context reference as the gateway reads one in a prompt
/// (`REFERENCE_PATTERN` and its plugin fallback in
/// `agent/context_references.py`): `@diff`, `@staged`, or `@kind:value`,
/// not preceded by a word character, so not the `@` of an address.
final RegExp _contextReference = RegExp(
  r'(?<![\w/])@(?:(?:diff|staged)\b|[a-zA-Z][a-zA-Z0-9_-]*:\S)',
);
const int _maxReferenceLine = 4096;

/// The folders the gateway stages what a prompt attaches in: `file.attach`
/// and the desktop's long pastes ([_hermesStagedFile]); `image.attach_bytes`,
/// `pdf.attach`'s pages, a session authority's uploads and an API turn's
/// committed images ([_hermesStagedImage]). They sit under the gateway's
/// home, a profile's, or a workspace's `.hermes`, and the home is wherever
/// `HERMES_HOME` points (`~/.hermes`, the Docker image's `/opt/data`), so a
/// staged file is told by its folder's name, whatever is above it.
final RegExp _hermesStagedFile = RegExp(
  r'(?:^|/)(?:attachments|composer-pastes)/[^/]+$',
  caseSensitive: false,
);
final RegExp _hermesStagedImage = RegExp(
  r'(?:^|/)(?:images|image_cache|native-inputs/[^/]+)/[^/]+$',
  caseSensitive: false,
);

/// `pdf.attach`'s name for a rendered page.
final RegExp _hermesPdfPage = RegExp(r'^pdf_p\d+_');
final RegExp _attachedPdf = RegExp(
  r'^\[User attached PDF: ([^\n]{1,1024}) \((\d{1,4}) page\(s\)\)\]$',
);
final RegExp _attachedImageOrFile = RegExp(
  r'^\[User attached (image|file): ([^\]\n]{1,1024})\]$',
);
/// The head of a text file's contents (`_format_file_reference`).
final RegExp _inlinedFile = RegExp(
  r'^📄 (@file:[^\n]{1,4096}) \(\d+ tokens\)\n```',
  multiLine: true,
);
final RegExp _imagePlaceholder = RegExp(
  r'^\[screenshot(?: detail=(?:low|high|auto))?\]$',
);

enum _AttachmentKind { file, image, page, pdf, caption }

final class _Attachment {
  const _Attachment(this.kind, this.name);

  final _AttachmentKind kind;
  final String name;

  Map<String, dynamic> descriptor() {
    final type = _contentType(name, pdf: kind == _AttachmentKind.pdf);
    return <String, dynamic>{
      'type': 'file',
      'source': 'hermes_desktop_file',
      'name': name,
      'content_type': ?type,
    };
  }
}

/// The last line of `source[0, end)`, trimmed (empty when too long to be
/// a reference), and where the text before it ends.
({String text, int start}) _lastLine(String source, int end) {
  var stop = end;
  while (stop > 0 && _isSpace(source.codeUnitAt(stop - 1))) {
    stop--;
  }
  final newline = stop == 0 ? -1 : source.lastIndexOf('\n', stop - 1);
  final start = newline < 0 ? 0 : newline;
  if (stop - (newline + 1) > _maxReferenceLine) return (text: '', start: start);
  return (text: source.substring(newline + 1, stop).trim(), start: start);
}

bool _isSpace(int unit) =>
    unit == 0x20 || unit == 0x0A || unit == 0x0D || unit == 0x09;

bool _isImagePlaceholder(String line) =>
    line.isNotEmpty && _imagePlaceholder.hasMatch(line);

/// An image the gateway named after the prompt: an `@image:` line or a
/// hint into its staging folders.
_Attachment? _stagedImage(String line) {
  final path =
      _referenceValue(line, const ['@image:']) ?? _imageHint(line) ?? '';
  final normalized = path.replaceAll(r'\', '/');
  if (normalized.isEmpty || !_hermesStagedImage.hasMatch(normalized)) {
    return null;
  }
  final name = sanitizeHermesDocumentFilename(normalized);
  return _Attachment(
    _hermesPdfPage.hasMatch(name)
        ? _AttachmentKind.page
        : _AttachmentKind.image,
    name,
  );
}

/// What the gateway adds after the words: a staged file's `@file:` line,
/// a staged image, or one of its `[User attached …]` lines.
_Attachment? _stagedAttachment(String line) {
  final file = _referenceValue(line, const ['@file:'])?.replaceAll(r'\', '/');
  if (file != null) {
    return _hermesStagedFile.hasMatch(file)
        ? _Attachment(
            _AttachmentKind.file,
            sanitizeHermesDocumentFilename(file),
          )
        : null;
  }
  return _stagedImage(line) ?? _attachedLine(line, leadingOnly: false);
}

/// A `[User attached …]` line: a PDF's (after the words), an image's or a
/// dropped file's (before or after them).
_Attachment? _attachedLine(String line, {required bool leadingOnly}) {
  if (line.length > _maxReferenceLine) return null;
  if (!leadingOnly) {
    final pdf = _attachedPdf.firstMatch(line);
    if (pdf != null) {
      return _Attachment(
        _AttachmentKind.pdf,
        sanitizeHermesDocumentFilename(pdf.group(1)!),
      );
    }
  }
  final other = _attachedImageOrFile.firstMatch(line);
  if (other == null) return null;
  return _Attachment(
    other.group(1) == 'image' ? _AttachmentKind.caption : _AttachmentKind.file,
    sanitizeHermesDocumentFilename(other.group(2)!),
  );
}

/// The path [line] references after one of [prefixes], unquoted the way
/// Hermes quotes one (`format_reference_value`): the whole line is the
/// reference, or it is none.
String? _referenceValue(String line, List<String> prefixes) {
  if (line.length > _maxReferenceLine) return null;
  for (final prefix in prefixes) {
    if (!line.startsWith(prefix)) continue;
    final value = line.substring(prefix.length);
    if (value.length >= 2) {
      final quote = value[0];
      if ((quote == '`' || quote == '"' || quote == "'") &&
          value.endsWith(quote) &&
          !value.substring(1, value.length - 1).contains(quote)) {
        return value.substring(1, value.length - 1);
      }
    }
    return value.isEmpty || value.contains(RegExp(r'\s')) ? null : value;
  }
  return null;
}

String? _imageHint(String line) {
  const open = '[Image attached at: ';
  if (line.length > _maxReferenceLine ||
      !line.startsWith(open) ||
      !line.endsWith(']')) {
    return null;
  }
  final path = line.substring(open.length, line.length - 1);
  return path.isEmpty || path.contains(']') ? null : path;
}

String? _contentType(String name, {required bool pdf}) {
  if (pdf) return 'application/pdf';
  final dot = name.lastIndexOf('.');
  return switch (dot < 0 ? '' : name.substring(dot + 1).toLowerCase()) {
    'pdf' => 'application/pdf',
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    _ => null,
  };
}
