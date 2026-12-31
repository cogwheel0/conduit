import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';

/// An invented LibreChat account.
LibreChatAccount testLibreChatAccount([String id = 'one']) => LibreChatAccount(
  id: id,
  server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
  userId: id,
);

/// That [account] is signed in, for a test that asks no server:
/// `libreChatSessionProvider.overrideWithBuild((_, _) => ...)`.
LibreChatSignedInState signedInToLibreChat([String account = 'one']) =>
    LibreChatSignedInState(
      testLibreChatAccount(account),
      LibreChatSessionHandle(
        session: LibreChatSession(
          accessToken: 'synthetic',
          user: LibreChatUser(id: account, name: account),
        ),
        store: InMemoryLibreChatSessionStore(),
        renew: (session) async => session,
      ),
    );
