import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

/// An Open WebUI Interface switch Conduit acts on, by the path the web client
/// stores it at in the account's `ui` settings, and its value before anyone
/// sets it (`InterfaceSettings.svelte`, `Audio.svelte`).
enum InterfaceSwitch {
  // Auto-generation.
  titleAutoGenerate('title.auto', true),
  autoFollowUps('autoFollowUps', true),
  autoTags('autoTags', true),

  // Chat behaviour.
  scrollOnResponseGeneration('scrollOnResponseGeneration', true),
  scrollOnBranchChange('scrollOnBranchChange', true),

  // Display.
  chatBubble('chatBubble', true),
  widescreenMode('widescreenMode', false),
  showUsername('showUsername', false),
  multiModelTabs('displayMultiModelResponsesInTabs', false),

  // Rendering.
  renderMarkdownInUserMessages('renderMarkdownInUserMessages', true),
  collapseCodeBlocks('collapseCodeBlocks', false),
  expandDetails('expandDetails', false),
  detectArtifacts('detectArtifacts', true),

  // Copying.
  copyFormatted('copyFormatted', false),
  responseAutoCopy('responseAutoCopy', false),

  // Input.
  largeTextAsFile('largeTextAsFile', false),
  imageCompression('imageCompression', false),
  imageCompressionInChannels('imageCompressionInChannels', true),

  // Voice (Open WebUI's Audio settings).
  responseAutoPlayback('responseAutoPlayback', false),
  speechAutoSend('speechAutoSend', false);

  const InterfaceSwitch(this.path, this.fallback);

  /// Dot-separated keys under `ui`.
  final String path;

  /// The web client's value when neither the account nor the server's
  /// defaults hold one.
  final bool fallback;

  static InterfaceSwitch? byName(String name) =>
      values.firstWhereOrNull((s) => s.name == name);
}

/// Which way chat messages read (`ui.chatDirection`).
enum ChatTextDirection {
  /// Each message as its own text reads.
  auto('auto'),
  leftToRight('LTR'),
  rightToLeft('RTL');

  const ChatTextDirection(this.wire);

  /// As Open WebUI stores it.
  final String wire;

  static ChatTextDirection fromWire(Object? value) =>
      values.firstWhereOrNull((d) => d.wire == value) ?? auto;
}

/// The longest side an attached picture is scaled down to, in pixels; null
/// leaves that side alone.
typedef ImageCompressionSize = ({int? width, int? height});

/// The Interface settings Conduit acts on, as they apply to the account: the
/// account's own value, else the server's default for every user
/// (`ui.default_interface_settings` in `/api/config`), else the web client's.
@immutable
final class InterfaceSettings {
  const InterfaceSettings({
    this.switches = const <InterfaceSwitch, bool>{},
    this.chatDirection = ChatTextDirection.auto,
    this.imageCompressionSize = (width: null, height: null),
  });

  /// Only the switches that differ from [InterfaceSwitch.fallback] need be
  /// present.
  final Map<InterfaceSwitch, bool> switches;
  final ChatTextDirection chatDirection;
  final ImageCompressionSize imageCompressionSize;

  bool operator [](InterfaceSwitch s) => switches[s] ?? s.fallback;

  /// Reads them from the account's `ui` settings and the server's defaults.
  factory InterfaceSettings.resolve(
    Map<String, dynamic>? personalUi, {
    Map<String, dynamic>? serverDefaults,
  }) {
    Object? pick(String path) {
      final own = _lookup(personalUi, path);
      if (own.found) return own.value;
      return _lookup(serverDefaults, path).value;
    }

    final switches = <InterfaceSwitch, bool>{};
    for (final s in InterfaceSwitch.values) {
      if (pick(s.path) case final bool value) switches[s] = value;
    }
    final size = pick('imageCompressionSize');
    return InterfaceSettings(
      switches: Map<InterfaceSwitch, bool>.unmodifiable(switches),
      chatDirection: ChatTextDirection.fromWire(pick('chatDirection')),
      imageCompressionSize: size is Map
          ? (
              width: _dimension(size['width']),
              height: _dimension(size['height']),
            )
          : (width: null, height: null),
    );
  }

  /// Reads them out of a whole settings document (`GET .../user/settings`).
  factory InterfaceSettings.fromUserSettings(
    Map<String, dynamic>? settings, {
    Map<String, dynamic>? serverDefaults,
  }) {
    final ui = settings?['ui'];
    return InterfaceSettings.resolve(
      ui is Map ? Map<String, dynamic>.from(ui) : null,
      serverDefaults: serverDefaults,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is InterfaceSettings &&
      InterfaceSwitch.values.every((s) => this[s] == other[s]) &&
      other.chatDirection == chatDirection &&
      other.imageCompressionSize == imageCompressionSize;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(InterfaceSwitch.values.map((s) => this[s])),
    chatDirection,
    imageCompressionSize,
  );
}

/// A change to [InterfaceSettings]: only what is set is written.
@immutable
final class InterfaceSettingsChange {
  const InterfaceSettingsChange({
    this.switches = const <InterfaceSwitch, bool>{},
    this.chatDirection,
    this.imageCompressionSize,
  });

  final Map<InterfaceSwitch, bool> switches;
  final ChatTextDirection? chatDirection;

  /// A side left null is cleared (no limit on it).
  final ImageCompressionSize? imageCompressionSize;

  bool get isEmpty =>
      switches.isEmpty && chatDirection == null && imageCompressionSize == null;

  /// [ui] with this change written where the web client keeps each value.
  /// Values under a nested path keep their siblings (`title.auto` keeps the
  /// rest of `title`).
  Map<String, dynamic> applyTo(Map<String, dynamic> ui) {
    final next = Map<String, dynamic>.of(ui);
    switches.forEach((s, value) => _write(next, s.path, value));
    if (chatDirection case final direction?) {
      next['chatDirection'] = direction.wire;
    }
    if (imageCompressionSize case final size?) {
      // The web client's modal keeps an unset side as ''.
      next['imageCompressionSize'] = <String, dynamic>{
        'width': size.width ?? '',
        'height': size.height ?? '',
      };
    }
    return next;
  }
}

/// What the server sets for every user: the admin's Interface defaults and
/// its own limit on attached pictures (`file.image_compression`).
@immutable
final class ServerInterfaceDefaults {
  const ServerInterfaceDefaults({
    this.ui = const <String, dynamic>{},
    this.imageCompressionLimit = (width: null, height: null),
    this.known = true,
  });

  /// False where the server couldn't be asked.
  final bool known;

  final Map<String, dynamic> ui;
  final ImageCompressionSize imageCompressionLimit;

  /// From `/api/config`.
  factory ServerInterfaceDefaults.fromConfig(Map<String, dynamic>? config) {
    final ui = config?['ui'];
    final defaults = ui is Map ? ui['default_interface_settings'] : null;
    final file = config?['file'];
    final limit = file is Map ? file['image_compression'] : null;
    return ServerInterfaceDefaults(
      ui: defaults is Map
          ? Map<String, dynamic>.unmodifiable(defaults)
          : const <String, dynamic>{},
      imageCompressionLimit: limit is Map
          ? (
              width: _dimension(limit['width']),
              height: _dimension(limit['height']),
            )
          : (width: null, height: null),
      known: config != null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ServerInterfaceDefaults &&
      other.known == known &&
      const DeepCollectionEquality().equals(other.ui, ui) &&
      other.imageCompressionLimit == imageCompressionLimit;

  @override
  int get hashCode => Object.hash(
    const DeepCollectionEquality().hash(ui),
    imageCompressionLimit,
    known,
  );
}

/// The size an attached picture is scaled down to before it is uploaded, or
/// null to upload it as it is, as the web composer decides: the account's
/// size when Image Compression is on (in a channel only with Compress Images
/// in Channels), with the server's limit as an upper bound either way.
ImageCompressionSize? imageCompressionTarget(
  InterfaceSettings settings,
  ServerInterfaceDefaults server, {
  bool channel = false,
}) {
  final own =
      settings[InterfaceSwitch.imageCompression] &&
      (!channel || settings[InterfaceSwitch.imageCompressionInChannels]);
  int? width = own ? settings.imageCompressionSize.width : null;
  int? height = own ? settings.imageCompressionSize.height : null;
  final limit = server.imageCompressionLimit;
  if (limit.width case final w? when width == null || width > w) width = w;
  if (limit.height case final h? when height == null || height > h) {
    height = h;
  }
  if (width == null && height == null) return null;
  return (width: width, height: height);
}

/// Pasted text longer than this becomes a file when Paste Large Text as
/// File is on (the web client's `PASTED_TEXT_CHARACTER_LIMIT`).
const int kPastedTextCharacterLimit = 1000;

({bool found, Object? value}) _lookup(Map<String, dynamic>? map, String path) {
  Object? current = map;
  for (final part in path.split('.')) {
    if (current is! Map || !current.containsKey(part)) {
      return (found: false, value: null);
    }
    current = current[part];
  }
  return (found: true, value: current);
}

void _write(Map<String, dynamic> map, String path, Object? value) {
  final parts = path.split('.');
  var target = map;
  for (final part in parts.take(parts.length - 1)) {
    final child = target[part];
    final copy = child is Map
        ? Map<String, dynamic>.from(child)
        : <String, dynamic>{};
    target[part] = copy;
    target = copy;
  }
  target[parts.last] = value;
}

/// A positive whole number of pixels, from a number or the text the web
/// client's fields keep; anything else is no limit.
int? _dimension(Object? value) {
  final n = switch (value) {
    final num v => v.round(),
    final String v => int.tryParse(v.trim()),
    _ => null,
  };
  return n != null && n > 0 ? n : null;
}
