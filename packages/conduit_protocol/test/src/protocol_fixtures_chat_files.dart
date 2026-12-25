import 'package:conduit_protocol/conduit_protocol.dart';

/// The files of a message, as `protocolFixtures` takes them.
const Map<String, Object> chatFileFixtures = <String, Object>{
  'chatFile': ChatFileDto(
    id: 'file-1',
    name: 'diagram.png',
    image: true,
    contentType: 'image/png',
  ),
  'chatFileLibrary': ChatFileDto(
    name: 'Tide chart sketch',
    libraryKind: 'canvas',
  ),
  'chatFileTerminal': ChatFileDto(
    name: 'tides.pdf',
    contentType: 'application/pdf',
    terminal: ChatFileTerminalDto(
      serverId: 'box',
      path: '/home/demo/tides.pdf',
      page: 2,
      modelId: 'nova-reply',
    ),
  ),
  'chatFileTerminalRef': ChatFileTerminalDto(
    serverId: 'box',
    path: '/home/demo/tides.html',
  ),
};
