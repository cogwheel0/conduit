part of 'web_content_embed.dart';

/// A way from a held page to the app: the page posts to [bridge], a JavaScript
/// expression, and is handed each answer by its global function [deliverName].
class WebContentChannel {
  WebContentChannel(this.receive);

  /// What to hand to the page for one message of it, in order.
  final Future<List<String>> Function(String message) receive;

  final String _handlerName = 'conduit_page_${_random()}';
  final String _token = _random();
  final String deliverName = 'conduitDeliver_${_random()}';

  String get bridge =>
      nativeBridgeScript(handlerName: _handlerName, token: _token);

  static String _random() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  void listen(InAppWebViewController controller, String origin) {
    controller.addJavaScriptHandler(
      handlerName: _handlerName,
      // Typed: the plugin hands a handler that takes any argument only the bare
      // arguments, without the origin checked here.
      callback: (JavaScriptHandlerFunctionData data) async {
        if (!directMcpAppBridgeMessageAllowed(
          data,
          expectedOrigin: origin,
          expectedToken: _token,
        )) {
          return false;
        }
        final messages = await receive(data.args[1] as String);
        if (messages.isEmpty) return true;
        // In one script: another answer's messages must not come between.
        await controller.evaluateJavascript(
          source: [
            for (final message in messages)
              '$deliverName(${jsonEncode(message)});',
          ].join('\n'),
        );
        return true;
      },
    );
  }
}
