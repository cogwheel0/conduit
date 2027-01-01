import 'package:conduit_core/features/hermes/models/hermes_mcp.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/providers/unanswered_deletes.dart';
import 'package:conduit_core/providers/unanswered_switches.dart';
import 'package:riverpod/riverpod.dart';

/// The switches of the connection in use. What an agent may do beside them, such as
/// its commands, is what the server says.
final hermesSwitchesProvider = Provider<HermesSwitches>((ref) {
  ref.watch(hermesActiveConnectionIdProvider);
  return HermesSwitches();
});

/// A Desktop Gateway's toolsets and MCP servers whose switch it has not answered yet.
class HermesSwitches {
  final toolsets = UnansweredSwitches<String>();
  final mcpServers = UnansweredSwitches<String>();
  final _notReloaded = <String>{};

  /// The MCP servers being removed.
  final mcpRemovals = UnansweredDeletes<String, HermesMcpServer>(
    (server) => server.name,
  );

  /// Turns toolset [name] on or off for new chats. Answers as
  /// [UnansweredSwitches.press].
  Future<bool> setToolset(
    HermesDesktopApiService service,
    String name,
    bool on, {
    required void Function() shows,
  }) => toolsets.press(
    name,
    on,
    said: !on,
    send: (on) async {
      await service.configureTools([name], enabled: on);
      return on;
    },
    shows: (_) => shows(),
  );

  /// Turns MCP server [name] on or off. `last` is as [UnansweredSwitches.press]
  /// answers; `reloaded` is false where chats that are open may not have it.
  Future<({bool last, bool reloaded})> setMcpServer(
    HermesDesktopApiService service,
    String name,
    bool on, {
    required void Function() shows,
  }) async {
    final last = await mcpServers.press(
      name,
      on,
      said: !on,
      send: (on) async {
        _notReloaded.remove(name);
        try {
          await service.setMcpServerEnabled(name, on);
        } on HermesMcpNotReloadedException {
          _notReloaded.add(name);
        }
        return on;
      },
      shows: (_) => shows(),
    );
    return (last: last, reloaded: !_notReloaded.contains(name));
  }

  /// Removes MCP server [name]: [shows] is called at once, and once more where it is
  /// refused, which throws. Answers false where chats that are open may have it still.
  Future<bool> removeMcpServer(
    HermesDesktopApiService service,
    String name, {
    required void Function() shows,
  }) async {
    await mcpRemovals.press(
      name,
      send: () async {
        _notReloaded.remove(name);
        try {
          await service.removeMcpServer(name);
        } on HermesMcpNotReloadedException {
          _notReloaded.add(name);
        }
      },
      shows: shows,
    );
    return !_notReloaded.contains(name);
  }
}
