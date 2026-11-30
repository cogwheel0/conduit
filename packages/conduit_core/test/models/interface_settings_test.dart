import 'package:checks/checks.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:test/test.dart';

void main() {
  test('the account value wins, then the server default, then the web '
      "client's", () {
    final settings = InterfaceSettings.resolve(
      <String, dynamic>{
        'chatBubble': false,
        'title': <String, dynamic>{'auto': true},
      },
      serverDefaults: <String, dynamic>{
        'chatBubble': true,
        'title': <String, dynamic>{'auto': false},
        'widescreenMode': true,
        'chatDirection': 'RTL',
      },
    );

    check(settings[InterfaceSwitch.chatBubble]).isFalse();
    check(settings[InterfaceSwitch.titleAutoGenerate]).isTrue();
    check(settings[InterfaceSwitch.widescreenMode]).isTrue();
    check(settings[InterfaceSwitch.scrollOnBranchChange]).isTrue();
    check(settings[InterfaceSwitch.expandDetails]).isFalse();
    check(settings.chatDirection).equals(ChatTextDirection.rightToLeft);
  });

  test('the size fields read as the web client keeps them, an empty or '
      'non-positive side being no limit', () {
    final settings = InterfaceSettings.resolve(<String, dynamic>{
      'imageCompressionSize': <String, dynamic>{'width': '800', 'height': ''},
    });
    check(settings.imageCompressionSize).equals((width: 800, height: null));

    final zero = InterfaceSettings.resolve(<String, dynamic>{
      'imageCompressionSize': <String, dynamic>{'width': 0, 'height': 600.4},
    });
    check(zero.imageCompressionSize).equals((width: null, height: 600));
  });

  group('imageCompressionTarget', () {
    const server = ServerInterfaceDefaults(
      imageCompressionLimit: (width: 1600, height: null),
    );
    final own = InterfaceSettings.resolve(<String, dynamic>{
      'imageCompression': true,
      'imageCompressionSize': <String, dynamic>{'width': 2000, 'height': 900},
      'imageCompressionInChannels': false,
    });

    test("the account's size, bounded by the server's limit", () {
      check(
        imageCompressionTarget(own, server),
      ).equals((width: 1600, height: 900));
    });

    test("in a channel without Compress in Channels only the server's "
        'limit applies', () {
      check(
        imageCompressionTarget(own, server, channel: true),
      ).equals((width: 1600, height: null));
    });

    test('nothing set anywhere uploads the picture as it is', () {
      check(
        imageCompressionTarget(
          InterfaceSettings.resolve(null),
          const ServerInterfaceDefaults(),
        ),
      ).isNull();
    });
  });

  test('the server defaults and limit come from /api/config', () {
    final defaults = ServerInterfaceDefaults.fromConfig(<String, dynamic>{
      'ui': <String, dynamic>{
        'default_interface_settings': <String, dynamic>{'chatBubble': false},
      },
      'file': <String, dynamic>{
        'image_compression': <String, dynamic>{'width': 1280, 'height': null},
      },
    });
    check(defaults.ui).deepEquals({'chatBubble': false});
    check(
      defaults.imageCompressionLimit,
    ).equals((width: 1280, height: null));
  });
}
