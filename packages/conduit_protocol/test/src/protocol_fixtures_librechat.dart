import 'package:conduit_protocol/conduit_protocol.dart';

final libreChatFixtures = <String, Object>{
  // librechat.* and the LibreChat additions to accounts.* (1.62.0)
  'libreChatAccountList': const AccountList(
    libreChatAccounts: <LibreChatAccountSummary>[
      LibreChatAccountSummary(
        id: 'librechat:0f9d1c2e4b6a4d8f9a1b2c3d4e5f6071',
        baseUrl: 'https://chat.example.org',
        title: 'Harbour LibreChat',
        user: AccountUser(name: 'Rowan Vale', email: 'rowan@example.test'),
        isActive: true,
        hasSession: true,
        lastUsedMs: 1767225600000,
      ),
    ],
    primary: PrimaryAccount.libreChat,
    activeLibreChatAccountId: 'librechat:0f9d1c2e4b6a4d8f9a1b2c3d4e5f6071',
    libreChatSession: LibreChatSessionPhase.signedIn,
  ),
  'libreChatAccountSummary': const LibreChatAccountSummary(
    id: 'librechat:0f9d1c2e4b6a4d8f9a1b2c3d4e5f6071',
    baseUrl: 'https://chat.example.org/chat',
    title: 'chat.example.org',
  ),
  'libreChatUnreadAccountSummary': const LibreChatUnreadAccountSummary(
    id: 'librechat-unread:5b0f3a7c91de2468',
    host: 'tide.example.org',
  ),
  'unreadLibreChatAccountList': const AccountList(
    unreadLibreChatAccounts: <LibreChatUnreadAccountSummary>[
      LibreChatUnreadAccountSummary(id: 'librechat-unread:5b0f3a7c91de2468'),
    ],
  ),
  'libreChatFeatures': const LibreChatFeatures(
    prompts: true,
    memories: true,
    createMemories: true,
    webSearch: true,
    sharedLinks: true,
  ),
  'libreChatSsoProviderDto': const LibreChatSsoProviderDto(
    kind: 'openid',
    label: 'Harbour ID',
  ),
  'libreChatServerDto': const LibreChatServerDto(
    baseUrl: 'https://chat.example.org',
    title: 'Harbour LibreChat',
    ssoProviders: <LibreChatSsoProviderDto>[
      LibreChatSsoProviderDto(kind: 'openid', label: 'Harbour ID'),
      LibreChatSsoProviderDto(kind: 'github'),
    ],
  ),
  'libreChatProbe': const LibreChatProbe(url: 'chat.example.org'),
  'libreChatProbeResult': const LibreChatProbeResult(
    outcome: LibreChatProbeOutcome.found,
    server: LibreChatServerDto(
      baseUrl: 'https://chat.example.org',
      title: 'Harbour LibreChat',
      ldap: true,
      ldapUsesUsername: true,
    ),
    httpsAddress: 'https://chat.example.org:3443',
  ),
  'libreChatSignIn': const LibreChatSignIn(
    url: 'https://chat.example.org',
    email: 'rowan@example.test',
    password: 'pw',
    tailscaleRouting: 'always',
  ),
  'libreChatVerify': const LibreChatVerify(
    flowId: 'flow-1',
    code: '246810',
    force: true,
  ),
  'libreChatSsoStart': const LibreChatSsoStart(
    url: 'https://chat.example.org',
    provider: 'openid',
    tailscaleRouting: 'always',
  ),
  'libreChatSsoPlan': const LibreChatSsoPlan(
    startUrl: 'https://chat.example.org/oauth/openid',
    cookieUrl: 'https://chat.example.org/',
    serverOrigins: <String>['https://chat.example.org'],
    startId: 'sso-start-1',
  ),
  'libreChatSsoCompletion': const LibreChatSsoCompletion(
    url: 'https://chat.example.org',
    cookies: <String, String>{'refreshToken': 'r1', 'token_provider': 'openid'},
    startId: 'sso-start-1',
  ),
  'libreChatSetRouting': const LibreChatSetRouting(
    accountId: 'librechat:0f1e',
    tailscaleRouting: 'always',
  ),
  'libreChatSetRoutingResult': const LibreChatSetRoutingResult(
    outcome: LibreChatSetRoutingOutcome.blockedByActiveReply,
    accounts: AccountList(),
  ),
  'libreChatSignInResult': const LibreChatSignInResult(
    outcome: LibreChatSignInOutcome.twoFactorRequired,
    flowId: 'flow-1',
    httpsAddress: 'https://chat.example.org:3443',
  ),
  'libreChatComposerTarget': const LibreChatComposerTarget(
    modelId: 'librechat-model-1',
  ),
  'libreChatMcpServerDto': const LibreChatMcpServerDto(
    name: 'ledger_sync',
    toolId: 'librechat:mcp:ledger_sync',
    toolCount: 1,
    needsConnection: true,
  ),
  'libreChatComposer': const LibreChatComposer(
    libreChat: true,
    webSearchToolId: 'librechat:web_search',
    mcpServers: <LibreChatMcpServerDto>[
      LibreChatMcpServerDto(
        name: 'harbour_docs',
        toolId: 'librechat:mcp:harbour_docs',
        toolCount: 1,
      ),
    ],
    prompts: true,
    webUrl: 'https://chat.example.org',
  ),
  'libreChatMemoryDto': const LibreChatMemoryDto(
    key: 'favourite_tea',
    value: 'Smoky lapsang, no sugar',
    tokenCount: 4,
    updatedMs: 1767225600000,
  ),
  'libreChatMemories': const LibreChatMemories(
    memories: <LibreChatMemoryDto>[
      LibreChatMemoryDto(key: 'home_harbour', value: 'Port Wren'),
    ],
    totalTokens: 12,
    tokenLimit: 2000,
    usagePercent: 1,
    canCreate: true,
    canUpdate: true,
    canOptOut: true,
  ),
  'libreChatMemoryEdit': const LibreChatMemoryEdit(
    originalKey: 'home_harbour',
    key: 'home_port',
    value: 'Port Wren',
  ),
  'libreChatMemoryRef': const LibreChatMemoryRef(key: 'home_port'),
  'libreChatMemoryToggle': const LibreChatMemoryToggle(enabled: false),
};
