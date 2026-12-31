import 'package:conduit_protocol/conduit_protocol.dart';

/// The files of a message, as `protocolFixtures` takes them.
const Map<String, Object> chatFileFixtures = <String, Object>{
  'chatFile': ChatFileDto(
    id: 'file-1',
    name: 'diagram.png',
    image: true,
    contentType: 'image/png',
  ),
  'chatFileInChat': ChatFileDto(
    name: 'heron.png',
    image: true,
    contentType: 'image/png',
    inChat: ChatPictureDto(
      name: '13981038-3c59dc048e8850243be8079a5c74d079',
      size: 10485760,
    ),
  ),
  'chatPicture': ChatPictureDto(
    name: '13981038-3c59dc048e8850243be8079a5c74d079',
    size: 10485760,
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
  'fileLinkRef': FileLinkRef(
    url: '/api/v1/files/file-2/content',
    accountId: 'garden',
  ),
  'fileLinkTarget': FileLinkTarget(
    file: ChatFileDto(
      id: 'file-2',
      name: 'Tide table.pdf',
      contentType: 'application/pdf',
    ),
  ),
  'htmlFileQuery': HtmlFileQuery(
    name: 'tides.html',
    contentType: 'text/html',
    text: '<h1>High water</h1>',
    withPage: false,
  ),
  'htmlFileDocument': HtmlFileDocument(
    html: '<!DOCTYPE html><h1>High water</h1>',
    baseUrl: 'https://embed.conduit.local/',
    frameScripts: 'start();',
    contentRules: '[]',
    missesParts: true,
  ),
};
