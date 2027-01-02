// Writes the texts the iPhone shows from its own Swift code (Shortcuts,
// native sheets, the widget, CarPlay, the share extension) from the app's ARB
// files: `Localizable.strings` in each language folder of ios/Runner, which
// the widget and the share extension carry too, and `AppShortcuts.strings`,
// what is said to Siri.
//
//   dart run tool/generate_ios_app_strings.dart           # write them
//   dart run tool/generate_ios_app_strings.dart --check   # exit 1 when stale
//
// Only the keys in [iosAppStrings] and [iosShortcutPhrases] are written. The native screens have their
// strings in code instead (tool/generate_ios_strings.dart).
import 'dart:io';

import 'generate_ios_strings.dart' show appleLocalization;
import 'src/arb_messages.dart';

export 'src/arb_messages.dart' show StringsException;

/// The key Swift looks up → the ARB key. Texts that SwiftUI and App Intents
/// look up by their English have that as their key, so changing the English
/// of one means changing its key here and in Swift.
const Map<String, String> iosAppStrings = {
  // App Intents: Shortcuts, Spotlight and Siri (ConduitAppIntents.swift),
  // looked up by their English.
  'Ask Conduit': 'askConduitAction',
  'Start Voice Call': 'appIntentStartVoiceCallTitle',
  'Send to Conduit': 'appIntentSendTextTitle',
  'Send Link to Conduit': 'appIntentSendLinkTitle',
  'Send Image to Conduit': 'appIntentSendImageTitle',
  'Start a Conduit chat with an optional prompt.': 'appIntentAskDescription',
  'Start a live voice call with Conduit.': 'appIntentStartVoiceCallDescription',
  'Start a Conduit chat with provided text.': 'appIntentSendTextDescription',
  'Send a URL into Conduit for summary or analysis.':
      'appIntentSendLinkDescription',
  'Send an image into Conduit for analysis.': 'appIntentSendImageDescription',
  'Prompt': 'appIntentPromptField',
  'Text': 'appIntentTextField',
  'URL': 'appIntentUrlField',
  'Image': 'appIntentImageField',
  'What should Conduit answer?': 'appIntentAskPrompt',
  'What should Conduit process?': 'appIntentSendTextPrompt',
  'Which link should Conduit analyze?': 'appIntentSendLinkPrompt',
  'Choose an image for Conduit.': 'appIntentSendImagePrompt',

  // What an App Intent answers (ConduitAppIntents.swift,
  // AppIntentBridge.swift).
  'appIntent.appNotReady': 'appIntentAppNotReady',
  'appIntent.failed': 'appIntentFailed',
  'appIntent.onlyImagesSupported': 'appIntentOnlyImagesSupported',
  'appIntent.imageTooLarge': 'appIntentImageTooLarge',
  'appIntent.openingChat': 'appIntentOpeningChat',
  'appIntent.startingVoiceCall': 'appIntentStartingVoiceCall',
  'appIntent.sentToConduit': 'appIntentSentText',
  'appIntent.sentLinkToConduit': 'appIntentSentLink',
  'appIntent.sentImageToConduit': 'appIntentSentImage',
  'appIntent.unableOpenChat': 'appIntentUnableOpenChat',
  'appIntent.unableStartVoiceCall': 'appIntentUnableStartVoiceCall',
  'appIntent.unableSendText': 'appIntentUnableSendText',
  'appIntent.unableSendLink': 'appIntentUnableSendLink',
  'appIntent.unableSendImage': 'appIntentUnableSendImage',

  // Native sheets and menus (NativeSheetBridge.swift,
  // NativeDropdownBridge.swift). Most are what shows when Flutter sends no
  // text of its own.
  'native.add': 'settingsAddAction',
  'native.avatar': 'iosProfileAvatar',
  'native.bio': 'bioLabel',
  'native.cancel': 'cancel',
  'native.chooseModel': 'iosChooseModel',
  'native.clear': 'iosClear',
  'native.close': 'close',
  'native.customGender': 'iosProfileCustomGender',
  'native.dateOfBirth': 'iosProfileDateOfBirth',
  'native.done': 'iosDone',
  'native.editPhoto': 'editPhoto',
  'native.editProfile': 'iosProfileEdit',
  'native.gender': 'genderLabel',
  'native.genderCustom': 'genderCustom',
  'native.genderFemale': 'genderFemale',
  'native.genderMale': 'genderMale',
  'native.genderPreferNotToSay': 'iosProfileGenderPreferNotToSay',
  'native.initials': 'useInitials',
  'native.keepServerDetails': 'iosKeepServerDetails',
  'native.message': 'iosMessage',
  'native.missingDropdownOptions': 'iosDropdownNoOptions',
  'native.name': 'name',
  'native.noEmail': 'iosProfileNoEmail',
  'native.ok': 'iosOk',
  'native.photo': 'photo',
  'native.pin': 'pin',
  'native.remove': 'removeAvatar',
  'native.save': 'save',
  'native.saveProfile': 'iosProfileSave',
  'native.search': 'iosSearch',
  'native.select': 'iosSelect',
  'native.selectDate': 'selectBirthDate',
  'native.selectDateTitle': 'iosSelectDateTitle',
  'native.send': 'send',
  'native.sheet.code.tab': 'terminalKeyTab',
  'native.sheet.noResults': 'noResults',
  'native.sheet.pinned': 'pinned',
  'native.sheet.searches': 'iosStatusSearches',
  'native.sheet.sources': 'iosStatusSources',
  'native.unablePresentDropdown': 'iosDropdownUnavailable',
  'native.unpin': 'unpin',
  'native.upload': 'iosProfileUpload',
  'native.user': 'userFallbackName',

  // A push whose text this device cannot show: iOS reads these for the
  // relay's loc-keys.
  'push.fallback.title': 'pushFallbackTitle',
  'push.fallback.body': 'iosPushFallbackBody',

  // The home screen widget and the recording on the Lock Screen
  // (ios/ConduitWidget), looked up by their English.
  'Quick access to chat, camera, photos, and voice.': 'iosWidgetDescription',
  'Camera': 'camera',
  'Photos': 'composerAttachPhotos',
  'Voice': 'voiceShortcut',
  'Clipboard': 'homeWidgetClipboard',
  'Recording audio': 'iosRecordingAudio',
  'Recording interrupted': 'iosRecordingInterrupted',
  '%@ seconds saved': 'iosRecordingSecondsSaved',
  'Stop recording': 'iosRecordingStop',
  'Recording interrupted. Open Conduit to recover the saved audio.':
      'iosRecordingInterruptedDetail',

  // CarPlay (ConduitCarPlaySceneDelegate.swift). Keep the short ones short.
  'carplay.updateIOS': 'carPlayUpdateIos',
  'carplay.requiresIOS': 'carPlayRequiresIos',
  'carplay.starting': 'carPlayStarting',
  'carplay.startingShort': 'carPlayStartingShort',
  'carplay.listening': 'carPlayListening',
  'carplay.listeningShort': 'carPlayListeningShort',
  'carplay.paused': 'carPlayPaused',
  'carplay.pausedShort': 'voiceCallPaused',
  'carplay.openOnPhone': 'carPlayOpenOnPhone',
  'carplay.unavailable': 'carPlayUnavailable',
  'carplay.callNotAllowed': 'voiceCallNotAllowed',
  'carplay.start': 'carPlayStart',
  'carplay.pause': 'voiceCallPause',
  'carplay.resume': 'voiceCallResume',
  'carplay.end': 'carPlayEnd',

  // What the app says after a share that failed (ios/ShareExtension).
  'share.timedOut': 'shareExtensionTimedOut',
  'share.onlyFirstFiles': 'shareImportOnlyFirst',
  'share.onlyFirstItems': 'shareExtensionOnlyFirstItems',
  'share.noStorage': 'shareExtensionNoStorage',
  'share.imageOverLimit': 'shareExtensionImageOverLimit',
  'share.imageTooLarge': 'shareExtensionImageTooLarge',
  'share.attachmentFailedReason': 'shareExtensionAttachmentFailedReason',
  'share.attachmentFailed': 'shareExtensionAttachmentFailed',
  'share.textTooLarge': 'shareExtensionTextTooLarge',
  'share.textUnreadable': 'shareExtensionTextUnreadable',
  'share.urlTooLarge': 'shareExtensionUrlTooLarge',
  'share.totalOverLimit': 'shareExtensionTotalOverLimit',
  'share.fileOverLimit': 'shareExtensionFileOverLimit',
  'share.fileFailed': 'shareImportFailed',
};

/// A phrase said to Siri, as Swift has it with the app's name as
/// `${applicationName}` (`AppShortcuts` in ConduitAppIntents.swift) → the ARB
/// key. iOS reads them from AppShortcuts.strings alone.
const Map<String, String> iosShortcutPhrases = {
  r'Ask with ${applicationName}': 'appIntentPhraseAsk',
  r'Start chat in ${applicationName}': 'appIntentPhraseStartChat',
  r'Open composer in ${applicationName}': 'appIntentPhraseOpenComposer',
  r'Start voice call in ${applicationName}': 'appIntentPhraseStartVoiceCall',
  r'Call with ${applicationName}': 'appIntentPhraseCall',
  r'Begin voice chat in ${applicationName}': 'appIntentPhraseVoiceChat',
  r'Send text to ${applicationName}': 'appIntentPhraseSendText',
  r'Share text with ${applicationName}': 'appIntentPhraseShareText',
  r'Summarize this in ${applicationName}': 'appIntentPhraseSummarizeText',
  r'Summarize link in ${applicationName}': 'appIntentPhraseSummarizeLink',
  r'Analyze link with ${applicationName}': 'appIntentPhraseAnalyzeLink',
  r'Send URL to ${applicationName}': 'appIntentPhraseSendLink',
  r'Send image to ${applicationName}': 'appIntentPhraseSendImage',
  r'Analyze image with ${applicationName}': 'appIntentPhraseAnalyzeImage',
  r'Share photo to ${applicationName}': 'appIntentPhraseSharePhoto',
};

const ArbTarget _ios = ArbTarget(
  tool: 'tool/generate_ios_app_strings.dart',
  name: "the iPhone's own code",
);

/// The files by path in ios/Runner, for [names] (Swift's key → ARB key) of
/// [arbs] (ARB locale → the file's JSON).
Map<String, String> generateIosAppStrings(
  Map<String, Map<String, Object?>> arbs,
  Map<String, String> names,
) {
  checkListedKeys(
    arbs,
    names.values.toList(),
    keysFile: _ios.tool,
    target: _ios,
  );
  final en = arbs['en']!;
  final entries = {
    for (final MapEntry(key: name, value: key) in names.entries)
      name: MessageEntry.read(key, en, _ios),
  };
  return {
    for (final locale in orderedLocales(arbs.keys))
      '${appleLocalization(locale)}.lproj/Localizable.strings': _file(
        entries,
        arbs[locale]!,
        locale,
      ),
  };
}

/// The phrases' files, as [generateIosAppStrings]. A phrase without the app's
/// name, or with it twice, is one Siri never takes.
Map<String, String> generateIosShortcutPhrases(
  Map<String, Map<String, Object?>> arbs,
  Map<String, String> phrases,
) {
  checkListedKeys(
    arbs,
    phrases.values.toList(),
    keysFile: _ios.tool,
    target: _ios,
  );
  return {
    for (final locale in orderedLocales(arbs.keys))
      '${appleLocalization(locale)}.lproj/AppShortcuts.strings': [
        _header,
        for (final MapEntry(key: phrase, value: key) in phrases.entries)
          '"${_escape(phrase)}" = '
              '"${_escape(_phrase(arbs[locale]![key]! as String, key, locale))}";',
        '',
      ].join('\n'),
  };
}

String _phrase(String text, String key, String locale) {
  const name = '{applicationName}';
  if (text.split(name).length != 2) {
    throw StringsException('$key ($locale): names the app not exactly once.');
  }
  return text.replaceFirst(name, r'${applicationName}');
}

const String _header =
    '/* Generated by tool/generate_ios_app_strings.dart from '
    'lib/l10n/app_*.arb.\n   Do not edit. */';

String _file(
  Map<String, MessageEntry> entries,
  Map<String, Object?> arb,
  String locale,
) {
  final out = StringBuffer()..writeln(_header);
  for (final MapEntry(key: name, value: entry) in entries.entries) {
    final nodes = parseMessage(
      arb[entry.key]! as String,
      entry.key,
      locale,
      _ios,
    );
    entry.validate(nodes, locale);
    out.writeln(
      '"${_escape(name)}" = "${_escape(_value(nodes, entry, locale))}";',
    );
  }
  return out.toString();
}

/// The text; with placeholders, a format for `String(format:)`, where `%`
/// doubles. One placeholder is written plainly, as SwiftUI looks it up
/// (`%@ seconds saved`); several keep their number, since a language may
/// reorder them.
String _value(List<MessageNode> nodes, MessageEntry entry, String locale) {
  final out = StringBuffer();
  for (final node in nodes) {
    switch (node) {
      case MessageText(:final text):
        out.write(entry.args.isEmpty ? text : text.replaceAll('%', '%%'));
      case MessageRef(:final name):
        final position = entry.position(name);
        final number = entry.args.length == 1 ? '' : '$position\$';
        final type = entry.args[position - 1].type;
        out.write('%$number${type == ArgType.int ? 'ld' : '@'}');
      case MessagePlural() || MessageHash():
        throw StringsException(
          '${entry.key} ($locale): a plural, which ${_ios.tool} does not '
          'write for ${_ios.name}.',
        );
    }
  }
  return out.toString();
}

String _escape(String text) =>
    text.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n');

void main(List<String> args) {
  final check = args.contains('--check');
  final root = Directory.fromUri(
    Platform.script.resolve('..'),
  ).path.replaceFirst(RegExp(r'/$'), '');
  final Map<String, String> files;
  try {
    final arbs = readArbDirectory('$root/lib/l10n');
    files = {
      for (final MapEntry(:key, :value) in {
        ...generateIosAppStrings(arbs, iosAppStrings),
        ...generateIosShortcutPhrases(arbs, iosShortcutPhrases),
      }.entries)
        'ios/Runner/$key': value,
    };
  } on StringsException catch (error) {
    stderr.writeln('error: $error');
    exitCode = 1;
    return;
  }
  final stale = <String>[];
  for (final MapEntry(key: path, value: text) in files.entries) {
    final file = File('$root/$path');
    if (file.existsSync() && file.readAsStringSync() == text) continue;
    stale.add(path);
    if (check) continue;
    file
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
  }
  // Only this tool makes these files there, so one for a language the ARB
  // files lack is left over.
  for (final folder in Directory(
    '$root/ios/Runner',
  ).listSync().whereType<Directory>()) {
    final part = folder.uri.pathSegments.lastWhere((it) => it.isNotEmpty);
    for (final name in ['Localizable', 'AppShortcuts']) {
      final path = 'ios/Runner/$part/$name.strings';
      final file = File('$root/$path');
      if (files.containsKey(path) || !file.existsSync()) continue;
      stale.add(path);
      if (!check) file.deleteSync();
    }
  }
  if (check) {
    if (stale.isEmpty) return;
    stderr.writeln(
      "The iPhone's own strings are stale or were edited by hand "
      '(${stale.join(', ')}): change the ARB files, run '
      '`dart run ${_ios.tool}` and commit what it writes.',
    );
    exitCode = 1;
    return;
  }
  stdout.writeln(
    stale.isEmpty
        ? "The iPhone's own strings are up to date."
        : 'Updated ${stale.length} files.',
  );
}
