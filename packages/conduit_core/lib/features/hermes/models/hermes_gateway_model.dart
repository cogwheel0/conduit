/// The Hermes gateway's default model (Settings › Hermes Agent › Model):
/// what is shown and the rules a change follows.
///
/// The model is set through POST `/api/model/set`, which may hold a pick
/// for a confirmation (`confirm_required`, with English text of its own),
/// refuses one while the process runs older code than its checkout (503),
/// and says ok on a package-managed install that saves nothing. So a
/// change's outcome is decided from a read made after it, and the
/// gateway's words are cleaned before they are shown.
library;

import 'package:meta/meta.dart';

/// A model as the gateway names it: its provider's slug and its id.
@immutable
final class HermesModelChoice {
  const HermesModelChoice({required this.provider, required this.model});

  final String provider;
  final String model;

  @override
  bool operator ==(Object other) =>
      other is HermesModelChoice &&
      other.provider == provider &&
      other.model == model;

  @override
  int get hashCode => Object.hash(provider, model);

  @override
  String toString() => 'HermesModelChoice($provider, $model)';
}

/// A model the gateway offers, with what it says of it.
@immutable
final class HermesGatewayModelOption {
  const HermesGatewayModelOption({
    required this.choice,
    required this.name,
    required this.providerName,
    this.reasoning,
    this.fast = false,
  });

  final HermesModelChoice choice;
  final String name;

  /// Its provider's name as the gateway gives it, else the provider's slug.
  final String providerName;

  /// Whether it takes a reasoning effort; null when the gateway doesn't
  /// say.
  final bool? reasoning;

  /// Whether it offers a faster, dearer tier.
  final bool fast;
}

/// The gateway's default model, the models it offers, and the context
/// length it detects for the default (null when it couldn't tell).
@immutable
final class HermesGatewayModel {
  const HermesGatewayModel({
    required this.current,
    required this.options,
    this.detectedContextLength,
  });

  /// Null when the gateway has none.
  final HermesModelChoice? current;
  final List<HermesGatewayModelOption> options;
  final int? detectedContextLength;
}

/// How a change of the default model ended.
enum HermesGatewayModelOutcome {
  /// The read after it shows the model asked for.
  made,

  /// Not made: the reason says why.
  refused,

  /// It isn't known whether it was made.
  unknown,

  /// Nothing was written: the gateway asks for a confirmation first
  /// (`HermesGatewayModelChange.warning` says why). Answered yes, the same
  /// pick is sent again, confirmed.
  confirm,
}

/// Why a change of the default model was refused, or what is known of one
/// whose outcome is not.
enum HermesGatewayModelReason {
  /// The gateway's default wasn't the one shown: nothing was sent.
  changedElsewhere,

  /// The gateway answered but kept the old model.
  notStored,

  /// The gateway refused the pick (it doesn't take it, or a confirmed
  /// pick was held again).
  rejected,

  /// The gateway runs older code than its checkout and must be restarted
  /// before its model can be changed. Nothing was written.
  restartRequired,

  /// The setting is fixed where the gateway's configuration is managed.
  locked,

  /// The gateway refused the request, or couldn't be asked first.
  failed,

  /// The outcome isn't known and the gateway couldn't be read again.
  unverified,
}

/// A change's end: its outcome and, after a made change, what the gateway
/// reported with it.
@immutable
final class HermesGatewayModelChange {
  const HermesGatewayModelChange(
    this.outcome, {
    this.reason,
    this.current,
    this.warning,
    this.staleTasks = const <String>[],
    this.routedTools = const <String>[],
    this.notice,
  });

  final HermesGatewayModelOutcome outcome;
  final HermesGatewayModelReason? reason;

  /// The default as read after the change (or before it, when refused
  /// unsent); null when no read came or the gateway has none.
  final HermesModelChoice? current;

  /// For [HermesGatewayModelOutcome.confirm]: the gateway's own words,
  /// cleaned ([cleanHermesGatewayText]); null when it gave none.
  final String? warning;

  /// Background tasks still pinned to another provider than the new one.
  final List<String> staleTasks;

  /// Tools the gateway now routes through Nous (a Nous model picked).
  final List<String> routedTools;

  /// A note the gateway gave with the change, cleaned.
  final String? notice;
}

/// How long a warning or note from the gateway may be, in characters.
const int kHermesGatewayTextLimit = 2000;

/// [text] from the gateway as plain text that can be shown: control
/// characters other than line breaks become spaces, a line the gateway
/// wrapped mid-sentence is joined to the next (its warnings are wrapped at
/// about 70 characters for a terminal), and past [limit] characters it is
/// cut between whole characters and ends with "…". Null for anything that
/// isn't text, or is blank.
String? cleanHermesGatewayText(
  Object? text, {
  int limit = kHermesGatewayTextLimit,
}) {
  if (text is! String) return null;
  final runes = <int>[
    for (final rune in text.runes)
      if (rune == 0x0A)
        rune
      else if (rune < 0x20 || (rune >= 0x7F && rune < 0xA0))
        0x20
      else
        rune,
  ];
  final cleaned = _unwrapped(String.fromCharCodes(runes)).trim();
  if (cleaned.isEmpty) return null;
  final kept = cleaned.runes.toList();
  if (kept.length <= limit) return cleaned;
  return '${String.fromCharCodes(kept.take(limit - 1))}…';
}

/// [text] with each line break inside a sentence made a space: where the
/// line before ends without `.`, `!`, `?` or `:` and the next starts with a
/// lowercase letter or `(`. Blank lines, indented lines and lines that each
/// hold one fact ("Input tokens: …") stay apart.
String _unwrapped(String text) {
  final out = <String>[];
  for (final line in text.split('\n')) {
    final before = out.isEmpty ? '' : out.last.trimRight();
    final first = line.isEmpty ? '' : String.fromCharCode(line.runes.first);
    final continues =
        before.isNotEmpty &&
        !'.!?:'.contains(before[before.length - 1]) &&
        (first == '(' ||
            (first.toLowerCase() == first && first.toUpperCase() != first));
    if (continues) {
      out.last = '$before $line';
    } else {
      out.add(line);
    }
  }
  return out.join('\n');
}

/// A name the gateway gives a task or a tool, kept only when it looks like
/// one (letters, digits, `_`, `-`, `.`, `:`; at most 64 characters).
String? hermesGatewayName(Object? value) {
  if (value is! String) return null;
  final name = value.trim();
  if (name.isEmpty || name.length > 64) return null;
  return RegExp(r'^[A-Za-z0-9_.:\-]+$').hasMatch(name) ? name : null;
}

/// The models a `model.options` reply offers, from providers that are set
/// up (at most 1,000), and each provider's own endpoint (`api_url`), which
/// a pick of its models is sent with. The endpoints stay in core. Throws
/// when the reply holds no list of providers.
({List<HermesGatewayModelOption> options, Map<String, String> endpoints})
parseHermesGatewayCatalogue(Map<String, dynamic> result) {
  final options = <HermesGatewayModelOption>[];
  final endpoints = <String, String>{};
  final seen = <HermesModelChoice>{};
  final providers = result['providers'];
  // No list at all is no answer, unlike an empty one (nothing set up).
  if (providers is! List) {
    throw const FormatException('Hermes answered its models without a list.');
  }
  for (final raw in providers.take(1000)) {
    if (raw is! Map || raw['authenticated'] == false) continue;
    final provider = (raw['slug'] ?? raw['id'] ?? raw['name'])
        ?.toString()
        .trim();
    final models = raw['models'];
    if (provider == null || provider.isEmpty || models is! List) continue;
    final url = raw['api_url'];
    if (url is String && url.trim().isNotEmpty) {
      endpoints[provider] = url.trim();
    }
    final providerName =
        cleanHermesGatewayText(
          raw['name']?.toString().replaceAll('\n', ' '),
          limit: 200,
        ) ??
        provider;
    final capabilities = raw['capabilities'];
    for (final entry in models) {
      if (options.length >= 1000) break;
      final id = (entry is Map ? (entry['id'] ?? entry['name']) : entry)
          ?.toString()
          .trim();
      if (id == null || id.isEmpty) continue;
      final choice = HermesModelChoice(provider: provider, model: id);
      if (!seen.add(choice)) continue;
      final caps = capabilities is Map ? capabilities[id] : null;
      final name = entry is Map ? entry['name']?.toString().trim() : null;
      options.add(
        HermesGatewayModelOption(
          choice: choice,
          name: cleanHermesGatewayText(name, limit: 200) ?? id,
          providerName: providerName,
          reasoning: caps is Map && caps['reasoning'] is bool
              ? caps['reasoning'] as bool
              : null,
          fast: caps is Map && caps['fast'] == true,
        ),
      );
    }
  }
  return (options: options, endpoints: endpoints);
}

/// The default model a GET `/api/model/auxiliary` reply names (its
/// `main`), or null when the gateway has none.
HermesModelChoice? hermesGatewayMainModel(Object? reply) {
  if (reply is! Map) throw const FormatException('No model reply.');
  final main = reply['main'];
  if (main is! Map) throw const FormatException('No main model.');
  final model = main['model'];
  final provider = main['provider'];
  if (model is! String || provider is! String) {
    throw const FormatException('Unreadable main model.');
  }
  if (model.trim().isEmpty) return null;
  return HermesModelChoice(provider: provider.trim(), model: model.trim());
}

/// How the request that sent a change ended.
enum HermesGatewayModelSend {
  /// `ok: true` (which proves nothing about what was kept).
  answered,

  /// Refused before anything was written; the reason says why.
  refused,

  /// No answer, or a 5xx: it may or may not have been applied.
  unknown,
}

/// A change's outcome, decided from the read made after it ([after]):
/// the model asked for ([asked], or the one the gateway said it saved,
/// [saved]) read back is made; the one it replaced read back after an
/// answer is not stored; anything else is not known. With no read after
/// ([read] false), it is not known and unverified.
HermesGatewayModelChange hermesGatewayModelOutcome({
  required HermesGatewayModelSend send,
  required HermesModelChoice asked,
  required HermesModelChoice? before,
  required bool read,
  HermesModelChoice? saved,
  HermesModelChoice? after,
  List<String> staleTasks = const <String>[],
  List<String> routedTools = const <String>[],
  String? notice,
}) {
  if (!read) {
    return const HermesGatewayModelChange(
      HermesGatewayModelOutcome.unknown,
      reason: HermesGatewayModelReason.unverified,
    );
  }
  if (after != null && (after == asked || after == saved)) {
    return HermesGatewayModelChange(
      HermesGatewayModelOutcome.made,
      current: after,
      staleTasks: staleTasks,
      routedTools: routedTools,
      notice: notice,
    );
  }
  if (send == HermesGatewayModelSend.answered && after == before) {
    return HermesGatewayModelChange(
      HermesGatewayModelOutcome.refused,
      reason: HermesGatewayModelReason.notStored,
      current: after,
    );
  }
  return HermesGatewayModelChange(
    HermesGatewayModelOutcome.unknown,
    current: after,
  );
}
