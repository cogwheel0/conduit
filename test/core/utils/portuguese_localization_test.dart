import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_pt.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Focused tests for the Portuguese (Brazil) localization added in
/// https://github.com/cogwheel0/conduit/pull/994.
///
/// `pt` carries the Brazilian translation, the way `zh` carries Simplified
/// Chinese: device locales `pt` and `pt_BR` both resolve to it.
void main() {
  group('Portuguese locale registration', () {
    test('pt is listed in the supported locales', () {
      final supported = AppLocalizations.supportedLocales;
      check(supported.map((loc) => loc.languageCode)).contains('pt');
    });

    test('device locales pt and pt_BR resolve to Portuguese', () {
      final delegate = AppLocalizations.delegate;
      check(delegate.isSupported(const Locale('pt'))).isTrue();
      check(delegate.isSupported(const Locale('pt', 'BR'))).isTrue();

      check(lookupAppLocalizations(const Locale('pt')))
          .isA<AppLocalizationsPt>();
      check(lookupAppLocalizations(const Locale('pt', 'BR')))
          .isA<AppLocalizationsPt>();
    });

    test('the language selector label names the Brazilian variant', () {
      final l10n = AppLocalizationsPt();
      check(l10n.portugueseBrazilian).equals('Português (Brasil)');
    });
  });

  group('Portuguese resource completeness', () {
    test('app_pt.arb mirrors every key from app_en.arb', () {
      final en = _readArbKeys('lib/l10n/app_en.arb');
      final pt = _readArbKeys('lib/l10n/app_pt.arb');
      check(pt.difference(en)).isEmpty();
      check(en.difference(pt)).isEmpty();
    });

    test('Portuguese placeholders match the template metadata', () {
      final en = _readArb('lib/l10n/app_en.arb');
      final pt = _readArb('lib/l10n/app_pt.arb');
      final enMeta = _placeholdersByKey(en);
      final ptMeta = _placeholdersByKey(pt);
      for (final entry in enMeta.entries) {
        final ptPlaceholders = ptMeta[entry.key];
        check(ptPlaceholders).isNotNull();
        // Normalize to a sorted, comma-joined string: Dart List/Set equality
        // is identity-based, and package:checks does not deep-compare here.
        final ptJoined = (ptPlaceholders!.toList()..sort()).join(',');
        final enJoined = (entry.value.toList()..sort()).join(',');
        check(ptJoined).equals(enJoined);
      }
    });
  });

  group('Portuguese plural categories (one / other)', () {
    final l10n = AppLocalizationsPt();

    test('deleteMessagesMessage agrees with the count', () {
      check(l10n.deleteMessagesMessage(1)).equals('Excluir 1 mensagem?');
      check(l10n.deleteMessagesMessage(2)).equals('Excluir 2 mensagens?');
      check(l10n.deleteMessagesMessage(5)).equals('Excluir 5 mensagens?');
      check(l10n.deleteMessagesMessage(112)).equals('Excluir 112 mensagens?');
    });

    test('hermesToolCount pluralizes the noun', () {
      check(l10n.hermesToolCount(1)).equals('1 ferramenta');
      check(l10n.hermesToolCount(2)).equals('2 ferramentas');
      check(l10n.hermesToolCount(5)).equals('5 ferramentas');
    });

    test('markdownShowMoreLines pluralizes the noun', () {
      check(l10n.markdownShowMoreLines(1)).equals('Mostrar mais 1 linha');
      check(l10n.markdownShowMoreLines(3)).equals('Mostrar mais 3 linhas');
      check(l10n.markdownShowMoreLines(12)).equals('Mostrar mais 12 linhas');
    });

    test('hermesSchedulesSummary pluralizes the schedule count', () {
      check(l10n.hermesSchedulesSummary(2, 1)).equals('2 ativos · 1 agendamento');
      check(l10n.hermesSchedulesSummary(3, 2)).equals('3 ativos · 2 agendamentos');
      check(l10n.hermesSchedulesSummary(1, 5)).equals('1 ativos · 5 agendamentos');
    });
  });
}

Map<String, dynamic> _readArb(String path) {
  return json.decode(File(path).readAsStringSync()) as Map<String, dynamic>;
}

Set<String> _readArbKeys(String path) {
  return _readArb(path)
      .keys
      .where((k) => !k.startsWith('@'))
      .toSet();
}

Map<String, Set<String>> _placeholdersByKey(Map<String, dynamic> arb) {
  final result = <String, Set<String>>{};
  for (final entry in arb.entries) {
    if (!entry.key.startsWith('@')) continue;
    final meta = entry.value;
    if (meta is! Map<String, dynamic>) continue;
    final placeholders = meta['placeholders'];
    if (placeholders is! Map<String, dynamic>) continue;
    result[entry.key.substring(1)] = placeholders.keys.toSet();
  }
  return result;
}
