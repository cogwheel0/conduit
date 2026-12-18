import 'package:conduit_protocol/conduit_protocol.dart';

/// The samples of `computer.*`, spread into `protocolFixtures` where they
/// have always stood.
final Map<String, Object> computerFixtures = <String, Object>{
  'computerScope': const ComputerScope(chatId: 'c1'),
  'computerStatus': const ComputerStatus(
    enabled: true,
    desktop: true,
    browser: false,
  ),
  'computerScopeTerminal': const ComputerScope(terminalHandle: 'h1'),
  'computerOpen': const ComputerOpen(
    chatId: 'c1',
    surface: ComputerSurfaceKind.browser,
    tabId: 'tab-2',
    newTab: false,
  ),
  'computerOpenPort': const ComputerOpen(
    terminalHandle: 'h1',
    surface: ComputerSurfaceKind.browser,
    port: 5173,
  ),
  'computerView': const ComputerView(
    surface: ComputerSurfaceKind.desktop,
    state: ComputerViewState.live,
    handle: 'v1',
    streamUrl: 'ws://127.0.0.1:41235/s1/stream',
    transport: 'vnc',
    audio: true,
  ),
  'computerViewInactive': const ComputerView(
    surface: ComputerSurfaceKind.browser,
    state: ComputerViewState.inactive,
    tabId: 'tab-2',
    title: 'Docs',
    url: 'https://example.com/docs',
  ),
  'computerTab': const ComputerTab(
    id: 'tab-2',
    title: 'Docs',
    url: 'https://example.com/docs',
    selected: true,
  ),
  'computerTabs': const ComputerTabs(
    tabs: <ComputerTab>[ComputerTab(id: 'tab-1')],
  ),
  'computerTabRef': const ComputerTabRef(chatId: 'c1', tabId: 'tab-2'),
  'computerTabRefTerminal': const ComputerTabRef(
    terminalHandle: 'h1',
    tabId: 'tab-2',
  ),
  'computerShortcut': const ComputerShortcut(handle: 'v1', key: 'ctrl+c'),
  'computerHandleRef': const ComputerHandleRef(handle: 'v1'),
};
