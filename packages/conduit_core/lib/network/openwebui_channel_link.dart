import 'package:conduit_core/network/server_origin.dart';

/// A channel on the account's Open WebUI server, and the message whose thread
/// a link opens there, if it names one.
typedef OpenWebUiChannelLink = ({String channelId, String? threadId});

final RegExp _channelPath = RegExp(r'^/channels/([A-Za-z0-9_-]{1,128})/?$');

final RegExp _thread = RegExp(r'^thread=([A-Za-z0-9_-]{1,128})$');

/// The id the first `thread` of [query] holds, which is the one the web reads:
/// one that holds none opens no thread. [Uri] has decoded whatever an id can
/// hold.
String? _threadIn(String query) {
  for (final part in query.split('&')) {
    if (part == 'thread' || part.startsWith('thread=')) {
      return _thread.firstMatch(part)?.group(1);
    }
  }
  return null;
}

/// The channel a link in a message names on the account's own Open WebUI
/// server, whose saved addresses are [serverUrls]; null for any other link,
/// and with no address.
///
/// Such a link is `/channels/{id}`, with `?thread={message}` for the thread
/// under that message, alone or under one of the addresses in full
/// ([pathOnServer]). Open WebUI adds `message={id}` to scroll to one message
/// of the thread; that is not read. The text is untrusted, so only the ids
/// leave here.
///
/// The cases are in `test/fixtures/openwebui_channel_link.json`.
OpenWebUiChannelLink? openWebUiChannelLink(
  String link, {
  required Iterable<String> serverUrls,
}) {
  for (final address in serverUrls) {
    final path = pathOnServer(address, link);
    final id = path == null ? null : _channelPath.firstMatch(path)?.group(1);
    if (id == null) continue;
    return (
      channelId: id,
      threadId: _threadIn(Uri.parse(link.trim()).query),
    );
  }
  return null;
}
