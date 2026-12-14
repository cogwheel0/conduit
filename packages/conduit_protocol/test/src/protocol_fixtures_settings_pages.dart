import 'package:conduit_protocol/conduit_protocol.dart';

/// The samples of `settingsPages.*`, spread into `protocolFixtures` where
/// they have always stood.
final Map<String, Object> settingsPagesFixtures = <String, Object>{
  'settingsValueFlag': const SettingsValue(flag: true),
  'settingsValueText': const SettingsValue(text: 'newChat'),
  'settingsValueNumber': const SettingsValue(number: 1.25),
  'settingsValueOrder': const SettingsValue(
    order: <String>['message-action:copy', 'message-action:share'],
  ),
  'settingsOption': const SettingsOption(id: 'overlay', label: 'Show Overlay'),
  'settingsOptionFull': const SettingsOption(
    id: 'sample-palette',
    label: 'Sample Palette',
    subtitle: 'Warm and quiet',
    symbol: 'paintpalette',
    enabled: false,
    destructive: true,
    filterGroup: 'Samples',
    swatches: <int>[0xFFFFFFFF, 0xFF112233],
    darkSwatches: <int>[0xFF000000, 0xFFDDEEFF],
  ),
  'settingsRow': const SettingsRow(
    id: 'send-on-enter',
    kind: SettingsRowKind.toggle,
    title: 'Send with Enter',
    symbol: 'paperplane',
    value: SettingsValue(flag: false),
  ),
  'settingsRowFull': const SettingsRow(
    id: 'sample-speed',
    kind: SettingsRowKind.slider,
    title: 'Sample Speed',
    subtitle: 'How fast the sample goes',
    symbol: 'speedometer',
    value: SettingsValue(number: 1.5),
    placeholder: 'A speed',
    options: <SettingsOption>[SettingsOption(id: 'slow', label: 'Slow')],
    min: 0.5,
    max: 2,
    divisions: 6,
    keyboard: SettingsKeyboard.decimal,
    passwordRole: SettingsPasswordRole.newPassword,
    filterAllLabel: 'All',
    opens: 'sample-speed-help',
    showsDisclosure: false,
    destructive: true,
    accent: true,
    checked: true,
    disabled: true,
    pending: true,
    symbolTint: SettingsSymbolTint.positive,
    confirmMessage: 'Change the sample speed?',
  ),
  'settingsSection': const SettingsSection(
    title: 'Below Responses',
    footer: 'Drag to change the order.',
    reorderId: 'message-actions-reorder',
    rows: <SettingsRow>[
      SettingsRow(
        id: 'message-action:copy',
        kind: SettingsRowKind.toggle,
        title: 'Copy',
        symbol: 'square.on.square',
        value: SettingsValue(flag: true),
      ),
    ],
  ),
  'settingsDiscardPrompt': const SettingsDiscardPrompt(
    title: 'Discard Changes?',
    message: 'What you changed on this page is not saved.',
    discardLabel: 'Discard',
    keepLabel: 'Keep Editing',
  ),
  'settingsPage': const SettingsPage(
    id: 'chats',
    title: 'Chats',
    sections: <SettingsSection>[
      SettingsSection(
        rows: <SettingsRow>[
          SettingsRow(
            id: 'message-actions',
            kind: SettingsRowKind.navigation,
            title: 'Message Actions',
            symbol: 'ellipsis.circle',
            opens: 'message-actions',
          ),
        ],
      ),
      SettingsSection(
        footer: 'Choose what happens when you trigger the assistant.',
        rows: <SettingsRow>[
          SettingsRow(
            id: 'android-assistant-trigger',
            kind: SettingsRowKind.segment,
            title: 'Android Digital Assistant',
            symbol: 'sparkles',
            value: SettingsValue(text: 'overlay'),
            options: <SettingsOption>[
              SettingsOption(id: 'overlay', label: 'Show Overlay'),
              SettingsOption(id: 'newChat', label: 'Open a New Chat'),
            ],
          ),
        ],
      ),
    ],
  ),
  'settingsPageDraft': const SettingsPage(
    id: 'sample-draft',
    title: 'Sample Draft',
    confirmId: 'sample-draft-save',
    confirmLabel: 'Done',
    discardPrompt: SettingsDiscardPrompt(
      title: 'Discard Changes?',
      message: 'What you changed on this page is not saved.',
      discardLabel: 'Discard',
      keepLabel: 'Keep Editing',
    ),
    busy: true,
    edited: true,
  ),
  'settingsPageOpen': const SettingsPageOpen(
    pageId: 'chats',
    platform: SettingsPlatform.ios,
    kinds: <SettingsRowKind>[
      SettingsRowKind.navigation,
      SettingsRowKind.toggle,
      SettingsRowKind.info,
    ],
  ),
  'settingsPageAct': const SettingsPageAct(
    pageId: 'chats',
    rowId: 'send-on-enter',
    value: SettingsValue(flag: true),
  ),
  'settingsPageActTap': const SettingsPageAct(
    pageId: 'message-actions',
    rowId: 'message-actions-reset',
  ),
  'settingsPageRef': const SettingsPageRef(pageId: 'chats'),
};
