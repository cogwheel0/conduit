import '../../l10n/app_localizations.dart';

/// What a connection's form says of its saved headers and token [names], which
/// another server doesn't get, before [then]; [then] alone when there are none.
String? headersNotSent(
  AppLocalizations l10n,
  List<String> names, [
  String? then,
]) => names.isEmpty
    ? then
    : [l10n.savedHeadersNotSent(names.join(', ')), ?then].join('\n\n');
