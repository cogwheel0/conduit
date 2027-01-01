/// Compatibility gate for the Open WebUI server this app talks to.
///
/// Conduit tracks the Open WebUI API surface via the vendored `openwebui-src/`
/// submodule. When the upstream server jumps ahead of what this build has been
/// validated against, endpoints and payloads can drift in ways that silently
/// break the app. Rather than fail in confusing ways deep in a feature, the app
/// surfaces a clear compatibility warning for servers newer than
/// [maxSupportedVersion] while still allowing the user to continue.
///
/// This is a pure leaf utility with no Flutter dependencies so it can be unit
/// tested in isolation and reused from models, providers, and views alike.
class ServerVersionCompat {
  ServerVersionCompat._();

  /// The newest Open WebUI server version this app build is known to support.
  ///
  /// Servers reporting a `/api/config` `version` strictly greater than this are
  /// shown a compatibility warning. Bump this (and re-verify against
  /// `openwebui-src/`) whenever a newer server release is validated.
  static const String maxSupportedVersion = '0.14.3';

  /// Parsed [maxSupportedVersion] components: `[major, minor, patch]`.
  static const List<int> _maxSupported = [0, 14, 3];

  /// Whether [rawVersion] is within the supported range (<= [maxSupportedVersion]).
  ///
  /// Fails open: a `null`, empty, or unparseable version is treated as
  /// supported so no warning is shown for a server whose version string we
  /// simply don't understand. A warning is only shown when we can confidently
  /// determine the server is newer than we support.
  static bool isSupported(String? rawVersion) {
    final parsed = _parse(rawVersion);
    if (parsed == null) return true; // fail open on unknown versions
    return _compare(parsed, _maxSupported) <= 0;
  }

  /// Convenience inverse of [isSupported] for readable call sites.
  static bool isUnsupported(String? rawVersion) => !isSupported(rawVersion);

  /// The first Open WebUI release that stores a chat's turns itself, and so
  /// can continue a stored answer (`assistant_message_id`) where it ended.
  static const String continueResponseVersion = '0.9.0';

  /// The first Open WebUI release whose web client turns memory on for an
  /// account with no Memory setting of its own when the server's
  /// `features.enable_memories` is on. Servers from 0.7.0 send that flag
  /// too, but their web client leaves such an account's memory off.
  static const String memoryDefaultVersion = '0.10.0';

  /// The Open WebUI release whose list of chats was read for the length of its
  /// pages. An older one may page differently.
  static const String chatListReadVersion = '0.14.3';

  /// The first Open WebUI release with the admin's rule for embedded pages
  /// (`ui.iframe_csp`).
  static const String embedRuleVersion = '0.9.5';

  /// The first Open WebUI release that can mark a chat unread.
  static const String markChatUnreadVersion = '0.11.0';

  /// The first Open WebUI release with two-step verification
  /// (`/api/v1/auths/mfa/status`).
  static const String twoStepVersion = '0.12.0';

  /// The first Open WebUI release whose groups the admin panel can manage:
  /// before it there is no group hierarchy (`parent_group_id`) and no
  /// members route (`/api/v1/groups/id/{id}/members`), and an update
  /// writes the group's `data` whole.
  static const String adminGroupsVersion = '0.12.0';

  /// The first Open WebUI release that stores a note as pages, with its
  /// attachments as links in the page content.
  static const String notePagesVersion = '0.12.5';

  /// The first Open WebUI release that ties a temporary chat to the socket
  /// session that started it, and refuses one sent without a session.
  static const String temporaryChatSessionVersion = '0.13.0';

  /// The first Open WebUI release that limits the files a knowledge base
  /// holds, and lets its owner set limits of its own.
  static const String knowledgeLimitsVersion = '0.13.0';

  /// The first Open WebUI release that relays its terminals' events socket
  /// and browser sessions, and that makes port previews report where a link
  /// leads instead of following it.
  static const String terminalLiveFeaturesVersion = '0.13.0';

  /// The first Open WebUI release whose machines no longer show a page
  /// through a browser session (`browser/view/…/frame`), only through the
  /// port proxy.
  static const String machineBrowserFramesRemovedVersion = '0.14.1';

  /// The first Open WebUI release whose machines serve no port through its
  /// port proxy (`proxy/…` answers 403): a port opens only in the machine's
  /// own browser.
  static const String machinePortProxyRemovedVersion = '0.14.2';

  /// The first Open WebUI release that offers the coding agents on its
  /// terminals (Claude Code, Codex, Pi and others) as models.
  static const String terminalAgentsVersion = '0.13.1';

  /// The first Open WebUI whose sign-in token names a session the app renews,
  /// and which refuses a token from before it.
  static const String nativeSessionsVersion = '0.14.2';

  /// Whether a server that said [version] signs in with a pasted session
  /// token: Open WebUI 0.14.2 and later take none from an app (one lasts 15
  /// minutes, with nothing to renew). True while the version is unknown.
  static bool takesPastedToken(String? version) =>
      knownAtLeast(version, nativeSessionsVersion) != true;

  /// The first Open WebUI that tells a model's own Tool Calling with the model
  /// (`public_model_params`); an older one leaves it out. Where nothing sets it,
  /// it is Native there.
  static const String modelToolCallingToldVersion = '0.14.0';

  /// The first Open WebUI whose sign-in from an app opens a session that
  /// ends with its token, and whose session revocation drops every live
  /// connection of the user's.
  static const String expiringSignInSessionsVersion = '0.14.3';

  /// The first Open WebUI that takes the skills of a chat's terminal, named in
  /// a message.
  static const String terminalSkillsVersion = '0.11.4';

  /// The first Open WebUI release that runs a coding agent as a scheduled
  /// task, and lists the agents a task's terminal offers.
  static const String automationAgentsVersion = '0.13.3';

  /// The first Open WebUI release without Direct Connections and Direct
  /// Integrations: the models, tool servers and terminals a user kept in
  /// their own settings come from their Tether devices instead.
  static const String directConnectionsRemovedVersion = '0.13.4';

  /// The first Open WebUI release that keeps the terminal with each chat.
  static const String chatTerminalVersion = '0.13.4';

  /// The first Open WebUI release that no longer reads `model_item` and
  /// `tool_servers` from a chat request, and passes them on to the provider
  /// with the rest of it.
  static const String clientModelFieldsPassedOnVersion = '0.13.4';

  /// The first Open WebUI release that holds a message sent while a reply in
  /// its chat is still running, and that reads `regeneration_message_id`,
  /// which keeps a regeneration from being held. An older one passes that
  /// field on to the provider.
  static const String heldMessagesVersion = '0.13.4';

  /// The first Open WebUI release that holds such a message only when its
  /// request asks with `queue`, and that first moves it to the newest message
  /// below its parent.
  static const String queuedMessagesVersion = '0.13.5';

  /// The first Open WebUI release that lists its terminals, at
  /// `/api/v1/terminals`.
  static const String terminalsVersion = '0.8.6';

  /// The first Open WebUI release that serves its terminals as machines, at
  /// `/api/v1/machines` instead of `/api/v1/terminals`.
  static const String machinesVersion = '0.13.5';

  /// The first Open WebUI release that calls a reply still running a run:
  /// it lists, cancels and resumes them at `/api/v1/chats/{id}/runs` and
  /// `/api/v1/runs`, answers with `run_ids`, and serves titles, tags and
  /// merged answers at `/api/v1/system_model`. `/api/v1/tasks` there is a
  /// folder's task board.
  static const String runsVersion = '0.14.0';

  /// The oldest Open WebUI release tried with a saved chat's request that
  /// names a session no socket has: it writes the reply as a job, stores the
  /// text as it is written, and stops when told. A function that asks such a
  /// session something is refused at once. The same on 0.13.5, 0.14.0 and
  /// 0.14.3; older ones were not tried.
  static const String unconnectedSessionVersion = '0.13.2';

  /// The first Open WebUI release that shows an API key once, in the answer
  /// that makes it: it keeps the key hashed, and `GET /api/v1/auths/api_key`
  /// answers a hint of it (`sk-…abcd`) where an older server answers the key.
  static const String apiKeyShownOnceVersion = '0.14.0';

  /// The first Open WebUI release that unassigns folder tasks when a group
  /// change takes edit access away: a parent move, a member's removal or a
  /// group's deletion clears each task's assignee who can no longer edit its
  /// folder (`refresh_group_sessions`, `unassign_tasks_without_access`).
  static const String groupChangeUnassignsTasksVersion = '0.14.0';

  /// Whether a server that said [version] is known to keep the messages an
  /// update of a chat leaves out, and the fields a message in it leaves out:
  /// Open WebUI from 0.13.5 on. An older one loses them, so a version with
  /// anything beside its three numbers (a fork's, a pre-release) is not taken
  /// for one that does.
  static bool mergesMessageFields(String? version) =>
      _isReleaseFrom(version, '0.13.5');

  /// Whether a server that said [version] is known to keep an answer an update
  /// of a chat leaves out, and its own copy of one it holds as not done
  /// whatever the update says: Open WebUI from 0.12.0 on
  /// (`Chats.update_chat_by_id`). From 0.10.0 it does the first alone; before,
  /// what is left out is gone.
  static bool keepsAnswersLeftOut(String? version) =>
      _isReleaseFrom(version, '0.12.0');

  /// Whether a server that said [version] keeps the messages an update of a
  /// chat leaves out, and makes their lists of replies from their parents: Open
  /// WebUI from 0.10.0 on (`Chats.merge_history`), which also has a delete of
  /// one message. An older one has neither, and what is sent of a history takes
  /// its place. Null for a version that isn't three plain numbers.
  static bool? keepsMessagesLeftOut(String? version) =>
      version != null && _release.hasMatch(version)
      ? isAtLeast(version, '0.10.0')
      : null;

  static final RegExp _release = RegExp(r'^\d+\.\d+\.\d+$');

  static bool _isReleaseFrom(String? version, String minimum) =>
      version != null &&
      _release.hasMatch(version) &&
      isAtLeast(version, minimum);

  /// Whether [rawVersion] is [minimum] or newer, or null when [rawVersion]
  /// cannot be read. For a choice that must not guess either way.
  static bool? knownAtLeast(String? rawVersion, String minimum) {
    final parsed = _parse(rawVersion);
    final required = _parse(minimum);
    if (parsed == null || required == null) return null;
    return _compare(parsed, required) >= 0;
  }

  /// Whether [rawVersion] is [minimum] or newer.
  ///
  /// Fails open like [isSupported]: a `null`, empty, or unparseable version
  /// counts as new enough, so a feature is hidden only on a server we can
  /// confidently tell is older.
  static bool isAtLeast(String? rawVersion, String minimum) {
    final parsed = _parse(rawVersion);
    final required = _parse(minimum);
    if (parsed == null || required == null) return true;
    return _compare(parsed, required) >= 0;
  }

  /// Parses a semantic-ish version string into up to three numeric components.
  ///
  /// Tolerates a leading `v`/`V` and drops any pre-release or build metadata
  /// suffix (e.g. `0.10.2-dev`, `0.10.2+build.5`). Returns `null` when no
  /// leading numeric component can be found.
  static List<int>? _parse(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('v') || s.startsWith('V')) {
      s = s.substring(1);
    }
    // Strip pre-release / build metadata so `0.10.2-rc1` compares as `0.10.2`.
    final cut = s.indexOf(RegExp(r'[-+ ]'));
    if (cut != -1) {
      s = s.substring(0, cut);
    }
    final match = RegExp(r'^(\d+)(?:\.(\d+))?(?:\.(\d+))?').firstMatch(s);
    if (match == null) return null;
    final major = int.tryParse(match.group(1) ?? '');
    if (major == null) return null;
    final minor = int.tryParse(match.group(2) ?? '0') ?? 0;
    final patch = int.tryParse(match.group(3) ?? '0') ?? 0;
    return [major, minor, patch];
  }

  /// Compares two `[major, minor, patch]` triples, returning -1/0/1.
  static int _compare(List<int> a, List<int> b) {
    for (var i = 0; i < 3; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      if (av != bv) return av < bv ? -1 : 1;
    }
    return 0;
  }
}
