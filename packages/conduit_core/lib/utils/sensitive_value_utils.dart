import 'dart:convert';

import 'unicode_prefix.dart';

/// Budgets for the configured secrets one provider error is checked against.
/// Exceeding any of them fails closed: a provider may reflect any substring
/// of a credential, and no bounded pattern can redact every substring of an
/// oversized one.
const int kMaxProviderErrorSecretCharacters = 8 * 1024;
const int kMaxProviderErrorSecrets = 128;
const int kMaxProviderErrorSecretTotalCharacters = 64 * 1024;

const String _redacted = '[REDACTED]';

/// Redacts common credential values in [text] even when they are not among
/// the configured secrets: `Authorization` and `Cookie` header values,
/// `password=`, `api_key:` and similar assignments (quoted ones whole), and
/// Bearer tokens. With [keepLines]
/// a label and its value must share a line, and line breaks are left alone,
/// so a diff keeps its lines.
String redactCredentialLabels(
  String text, {
  bool keepLines = false,
  bool keepParagraphs = false,
}) {
  var safe = text;
  for (final (pattern, replace) in _credentialLabelPasses(
    keepLines: keepLines,
    keepParagraphs: keepParagraphs,
  )) {
    safe = safe.replaceAllMapped(pattern, replace);
  }
  return safe;
}

/// Common credential labels and their values, also of a credential that was not
/// configured. A quoted key (`"password": ...`) counts, and a quoted value goes
/// whole, spaces and all.
RegExp credentialAssignment({required bool keepLines}) {
  final space = keepLines ? r'[ \t]' : r'\s';
  return RegExp(
    r'\b(api[-_ ]?key|access[-_ ]?token|password|secret|session[-_ ]?key)'
    r'''\b(["']?)'''
    '($space*)[:=]($space*(?:bearer$space+)?)'
    // A quoted value ends at its closing quote, not an escaped one.
    r'''(?:"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|[^\s,;]+)''',
    caseSensitive: false,
  );
}

/// What stands from [start] to [end] becomes [written], which ends with the
/// marker and can start with the label as it was.
typedef CredentialSpan = ({int start, int end, String written});

/// The credentials in a text, in order and apart.
typedef CredentialPass = List<CredentialSpan> Function(String text);

/// [redactCredentialLabels]'s passes, in order: each pattern and what a
/// match becomes.
List<(RegExp, String Function(Match))> _credentialLabelPasses({
  required bool keepLines,
  required bool keepParagraphs,
}) {
  final space = keepLines ? r'[ \t]' : r'\s';
  // A label and its value may sit on either side of a blank line. With
  // [keepParagraphs] the blank line stays where it was, ahead of the marker,
  // so the paragraphs around it stay apart.
  String gap(String? before, String? after) =>
      keepParagraphs &&
          RegExp(r'\n[ \t\r]*\n').hasMatch('${before ?? ''}${after ?? ''}')
      ? '\n\n'
      : ' ';
  return [
    // Authorization values can contain a scheme followed by whitespace-rich
    // credentials (for example Digest parameters), and a Cookie header holds
    // several. Redact the complete header value before applying the narrower
    // single-token rules below.
    (
      RegExp(
        '\\b(authorization|proxy-authorization|cookie|set-cookie)\\b'
        '($space*)[:=]($space*)'
        r'[^\r\n]*',
        caseSensitive: false,
      ),
      (match) =>
          '${match.group(1)}:${gap(match.group(2), match.group(3))}$_redacted',
    ),
    (
      credentialAssignment(keepLines: keepLines),
      (match) =>
          '${match.group(1)}${match.group(2)}:'
          '${gap(match.group(3), match.group(4))}$_redacted',
    ),
    (
      RegExp(
        '\\bbearer($space+)'
        r'[A-Za-z0-9._~+/=-]+',
        caseSensitive: false,
      ),
      (match) => 'Bearer${gap(match.group(1), null)}$_redacted',
    ),
  ];
}

/// [text] with each configured secret and each credential label's value
/// ([redactCredentialLabels]) replaced by `[REDACTED]`, both found on [text]
/// itself and replaced as one union: no pass reads another's output.
///
/// The labels are redacted exactly as [redactCredentialLabels] does (the
/// same passes, on the original text), and where a secret's characters
/// survive that (a label's word, which a label keeps, included), each run
/// of them becomes one `[REDACTED]`, or none beside a marker. So a secret
/// is found whole even when a label's value (which ends at a comma), a
/// blank line or a quote would part it; a label's quoted value goes whole
/// even when a secret begins inside it; and no marker is ever matched as a
/// secret or changed, one already in [text] included, so redacting the
/// result again changes nothing. With no secret in a label, this is `redactCredentialLabels` with each secret
/// then redacted, character for character. [passes], where given, stand in for
/// the labels'. Nothing is cut. Null when
/// [sensitiveValues] exceed their budgets ([sensitiveValuesExceedBudgets]):
/// the caller fails closed.
String? redactSecretsAndCredentialLabels(
  String text, {
  required Iterable<String> sensitiveValues,
  bool keepLines = false,
  bool keepParagraphs = false,
  List<CredentialPass>? passes,
}) {
  if (sensitiveValuesExceedBudgets(sensitiveValues)) return null;
  // Where in [text] each character of the working text came from; -1 for a
  // character a label pass wrote. A replacement starts with its label as
  // matched (`Bearer` in any case), then its value's marker: the label's
  // characters keep where they came from, so a secret holding a label's
  // word hides it.
  var working = text;
  var origin = List<int>.generate(text.length, (index) => index);
  for (final pass
      in passes ??
          [
            for (final (pattern, replace) in _credentialLabelPasses(
              keepLines: keepLines,
              keepParagraphs: keepParagraphs,
            ))
              (String text) => [
                for (final match in pattern.allMatches(text))
                  (start: match.start, end: match.end, written: replace(match)),
              ],
          ]) {
    final out = StringBuffer();
    final from = <int>[];
    var last = 0;
    for (final match in pass(working)) {
      out.write(working.substring(last, match.start));
      from.addAll(origin.sublist(last, match.start));
      final written = match.written;
      out.write(written);
      // The label, up to the marker its value became.
      final label = written.indexOf(_redacted);
      var kept = 0;
      while (kept < label &&
          kept < match.end - match.start &&
          _sameLetter(
            written.codeUnitAt(kept),
            working.codeUnitAt(match.start + kept),
          )) {
        kept++;
      }
      from.addAll(origin.sublist(match.start, match.start + kept));
      from.addAll(List<int>.filled(written.length - kept, -1));
      last = match.end;
    }
    out.write(working.substring(last));
    from.addAll(origin.sublist(last));
    working = out.toString();
    origin = from;
  }

  // Every occurrence of every secret in the original text.
  final secret = List<bool>.filled(text.length, false);
  for (final value in sensitiveValues.toSet()) {
    if (value.isEmpty) continue;
    // Occurrences can overlap: each position is written once.
    var filled = 0;
    for (
      var at = text.indexOf(value);
      at >= 0;
      at = text.indexOf(value, at + 1)
    ) {
      secret.fillRange(at < filled ? filled : at, at + value.length, true);
      filled = at + value.length;
    }
  }
  // A marker already in [text] (a pass before this one) stays as it is.
  for (
    var at = text.indexOf(_redacted);
    at >= 0;
    at = text.indexOf(_redacted, at + 1)
  ) {
    secret.fillRange(at, at + _redacted.length, false);
  }

  // Each run of a secret's characters becomes one marker, unless a marker
  // (a label's, or one already in [text]) is beside it: then that one
  // stands for both. Nothing else touches a marker.
  final out = StringBuffer();
  int? run;
  void endRun(int next) {
    final start = run;
    run = null;
    if (start == null) return;
    final besideMarker =
        (start >= _redacted.length &&
            working.startsWith(_redacted, start - _redacted.length)) ||
        working.startsWith(_redacted, next);
    if (!besideMarker) out.write(_redacted);
  }

  for (var index = 0; index < working.length; index++) {
    final source = origin[index];
    if (source >= 0 && secret[source]) {
      run ??= index;
      continue;
    }
    endRun(index);
    out.writeCharCode(working.codeUnitAt(index));
  }
  endRun(working.length);
  return out.toString();
}

bool _sameLetter(int a, int b) {
  if (a == b) return true;
  final lower = a | 0x20;
  return lower == (b | 0x20) && lower >= 0x61 && lower <= 0x7A;
}

/// [secrets], and each as JSON spells it where that needs escapes.
Set<String> secretsAsSpelled(Iterable<String> secrets) => {
  for (final secret in secrets) ...[
    secret,
    jsonEncode(secret).replaceAll(_quotes, ''),
  ],
};

/// The quotes around a JSON string.
final RegExp _quotes = RegExp(r'^"|"$');

/// Whether [sensitiveValues] exceed the budgets above. A redaction given
/// them must fail closed rather than drop any: a secret left out is shown.
bool sensitiveValuesExceedBudgets(Iterable<String> sensitiveValues) {
  final secrets = <String>{};
  var secretCharacters = 0;
  for (final value in sensitiveValues) {
    if (value.isEmpty) continue;
    if (value.length > kMaxProviderErrorSecretCharacters) return true;
    if (!secrets.add(value)) continue;
    secretCharacters += value.length;
    // A pathological profile must not turn an untrusted provider error into
    // either an amplification attack or a partially redacted log.
    if (secrets.length > kMaxProviderErrorSecrets ||
        secretCharacters > kMaxProviderErrorSecretTotalCharacters) {
      return true;
    }
  }
  return false;
}

/// Makes an error reported by a model provider safe to show and persist in a
/// chat: configured secrets and common credential values are redacted,
/// control characters are removed, and the result is capped at
/// [maxCharacters] Unicode scalars. Returns [fallback] when nothing safe is
/// left or when [sensitiveValues] exceed their budgets.
String sanitizeProviderErrorMessage(
  String raw, {
  required String fallback,
  Iterable<String> sensitiveValues = const <String>[],
  int maxCharacters = 512,
}) {
  if (maxCharacters <= 0) {
    throw RangeError.value(maxCharacters, 'maxCharacters');
  }

  if (sensitiveValuesExceedBudgets(sensitiveValues)) return fallback;
  final orderedSecrets = {
    for (final value in sensitiveValues)
      if (value.isNotEmpty) value,
  }.toList(growable: false)..sort((a, b) => b.length.compareTo(a.length));
  // Bound by Unicode scalar rather than UTF-16 code unit. Otherwise preceding
  // supplementary characters can make this prefix end inside a configured
  // secret, leaving a fragment that the exact-secret pass cannot recognize.
  var safe = redactSensitiveValuesInUnicodePrefix(
    raw,
    sensitiveValues: orderedSecrets,
    maxVisibleScalars: maxCharacters,
  );

  safe = redactCredentialLabels(safe);

  safe = safe
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F-\u009F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (safe.isEmpty) return fallback;

  final iterator = safe.runes.iterator;
  final prefix = <int>[];
  while (prefix.length < maxCharacters && iterator.moveNext()) {
    prefix.add(iterator.current);
  }
  if (!iterator.moveNext()) return String.fromCharCodes(prefix);
  if (maxCharacters == 1) return '…';
  return '${String.fromCharCodes(prefix.take(maxCharacters - 1))}…';
}

/// The values a client sends that it renews on its own (tokens, cookies):
/// all it sends now, and the last ones it sent before, since an error can
/// quote the one from before a renewal.
final class SentValues {
  static const int _keptFormer = 24;
  Set<String> _inUse = const {};
  final Set<String> _former = <String>{};

  /// [values] are what goes out from now on, in place of those before.
  void use(Iterable<String?> values) {
    final before = _inUse;
    _inUse = {
      for (final value in values)
        if (value != null && value.isNotEmpty) value,
    };
    for (final value in before) {
      _former
        ..remove(value)
        ..add(value);
    }
    _former.removeAll(_inUse);
    while (_former.length > _keptFormer) {
      _former.remove(_former.first);
    }
  }

  List<String> get values => [..._inUse, ..._former];
}

/// A shorter value without a scheme before it ("mode=app") is no secret, but a
/// piece of words: looking for it would tear holes into them.
const int kLeastSecretCharacters = 6;

/// What a server must not be quoted with of the custom [headers] it is sent:
/// each whole and, as it may quote one cookie of several or a token without
/// its scheme, in parts.
Iterable<String> headerSecrets(Iterable<String> headers) => {
  for (final header in headers) ...[
    header,
    // However short, what follows a scheme is a credential.
    ?_schemeCredential.firstMatch(header)?[1],
    for (final part in header.split(';'))
      for (final secret in [
        part,
        part.substring(part.indexOf('=') + 1),
        part.trim().split(RegExp(r'\s+')).last,
      ])
        if (secret.trim().length >= kLeastSecretCharacters) secret.trim(),
  ],
};

/// What a request to an Open WebUI server carries that no word of its may be
/// shown or stored with: the session's [token] and what is in the custom
/// [headers] ([headerSecrets]).
Set<String> serverSentSecrets(String? token, Map<String, String> headers) => {
  ?token,
  ...headerSecrets(headers.values),
};

final RegExp _schemeCredential = RegExp(
  r'^\s*(?:basic|bearer|token)\s+(\S+)\s*$',
  caseSensitive: false,
);

/// Derives bounded redaction candidates from one configured credential-bearing
/// header value.
///
/// Besides the complete value, this includes cookie pairs and their right-hand
/// sides (`session=token; csrf=token`) plus authorization payloads
/// (`Bearer token`, Digest parameters). Providers and transports sometimes
/// reflect only one of these components rather than the original header.
/// Returns `null` when the input or derived candidate count exceeds its budget
/// so callers can fail closed.
List<String>? boundedSensitiveValueVariants(
  String raw, {
  required int maxCharacters,
  required int maxVariants,
}) {
  if (maxCharacters <= 0) {
    throw RangeError.value(maxCharacters, 'maxCharacters');
  }
  if (maxVariants <= 0) {
    throw RangeError.value(maxVariants, 'maxVariants');
  }
  if (raw.length > maxCharacters) return null;

  final values = <String>{};
  var invalid = false;

  void add(String candidate) {
    if (invalid || candidate.isEmpty || values.contains(candidate)) return;
    if (candidate.length > maxCharacters || values.length >= maxVariants) {
      invalid = true;
      values.clear();
      return;
    }
    values.add(candidate);
  }

  void addWithOptionalQuotes(String candidate) {
    final trimmed = candidate.trim();
    add(trimmed);
    if (trimmed.length < 2) return;
    final first = trimmed.codeUnitAt(0);
    final last = trimmed.codeUnitAt(trimmed.length - 1);
    final isQuoted =
        (first == 0x22 && last == 0x22) || (first == 0x27 && last == 0x27);
    if (isQuoted) add(trimmed.substring(1, trimmed.length - 1));
  }

  // Preserve the exact value for full reflection, while also treating an
  // entirely quoted credential as sensitive without its transport quotes.
  add(raw);
  final trimmed = raw.trim();
  addWithOptionalQuotes(trimmed);
  if (invalid) return null;

  // Cookie and Digest headers use semicolon/comma-delimited key-value pairs.
  // Splitting is safe here because [raw] was bounded before any allocation.
  for (final component in trimmed.split(RegExp(r'[;,]'))) {
    final part = component.trim();
    add(part);
    final equals = part.indexOf('=');
    if (equals >= 0 && equals + 1 < part.length) {
      addWithOptionalQuotes(part.substring(equals + 1));
    }
    if (invalid) return null;
  }

  // Authorization-style values place a scheme before the credential. Retain
  // both the complete payload and its first token for custom schemes.
  final authorization = RegExp(r'^[A-Za-z][A-Za-z0-9_-]*\s+(.+)$')
      .firstMatch(trimmed);
  final payload = authorization?.group(1)?.trim();
  if (payload != null && payload.isNotEmpty) {
    addWithOptionalQuotes(payload);
    final token = payload.split(RegExp(r'\s+')).first;
    addWithOptionalQuotes(token);
  }

  return invalid ? null : List<String>.unmodifiable(values);
}
