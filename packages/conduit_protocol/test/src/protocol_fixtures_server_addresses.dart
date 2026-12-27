import 'package:conduit_protocol/conduit_protocol.dart';

/// Checking, saving, removing and ordering a server's addresses.
final Map<String, Object> serverAddressFixtures = <String, Object>{
  'serverAddressHeader': const ServerAddressHeader(
    name: 'X-Conduit-Tenant',
    value: 'acme',
  ),
  'serverAddressForm': const ServerAddressForm(
    url: 'chat.home.example.net:8080',
    label: 'Tailnet',
    allowSelfSignedCertificates: true,
    headers: <ServerAddressHeader>[
      ServerAddressHeader(name: 'X-Conduit-Tenant'),
      ServerAddressHeader(name: 'X-Region', value: 'north'),
    ],
    mtlsCertificateLabel: 'home-client.pem',
    clearMutualTls: true,
  ),
  'serverAddressCheckRequest': const ServerAddressCheckRequest(
    serverId: 'b5e2c4d6-7f80-4a1b-9c2d-3e4f5a6b7c8d',
    endpointId: 'f0e1d2c3-b4a5-4697-8879-6a5b4c3d2e1f',
    form: ServerAddressForm(url: 'https://chat.example.com'),
    filledWith: ServerAddressForm(url: 'http://chat.example.com'),
  ),
  'serverAddressCheckAnswered': const ServerAddressCheckResult(
    outcome: ServerAddressCheckOutcome.answered,
    checkId: '5d4c3b2a-1908-4f7e-a6d5-c4b3a2918070',
    url: 'http://chat.home.example.net:8080',
    tailscaleRouting: 'never',
  ),
  'serverAddressCheckUnusable': const ServerAddressCheckResult(
    outcome: ServerAddressCheckOutcome.unusable,
    problem: ServerAddressProblemCode.headerNameReserved,
    headerName: 'Authorization',
  ),
  'serverAddressSaveRequest': const ServerAddressSaveRequest(
    checkId: '5d4c3b2a-1908-4f7e-a6d5-c4b3a2918070',
    sendSessionConfirmed: true,
    stopReplies: true,
    proxy: ExternalAuthCompletion(
      origin: 'https://chat.example.com',
      cookies: <String, String>{'_oauth2_proxy': 'synthetic-cookie'},
    ),
  ),
  'serverAddressSaveAsks': const ServerAddressSaveResult(
    outcome: ServerAddressChangeOutcome.needsConfirmation,
    confirmation: ServerAddressConfirmation.sendSession,
    host: 'chat.home.example.net:8080',
  ),
  'serverAddressSaveRefused': const ServerAddressSaveResult(
    outcome: ServerAddressChangeOutcome.notSaved,
    problem: ServerAddressProblemCode.differentServer,
  ),
  'serverAddressSavedElsewhere': const ServerAddressSaveResult(
    outcome: ServerAddressChangeOutcome.notSaved,
    problem: ServerAddressProblemCode.savedOnAnotherServer,
    savedAs: 'Annex',
  ),
  'serverAddressRemoveRequest': const ServerAddressRemoveRequest(
    serverId: 'b5e2c4d6-7f80-4a1b-9c2d-3e4f5a6b7c8d',
    endpointId: 'f0e1d2c3-b4a5-4697-8879-6a5b4c3d2e1f',
    stopReplies: true,
  ),
  'serverAddressReorderRequest': const ServerAddressReorderRequest(
    serverId: 'b5e2c4d6-7f80-4a1b-9c2d-3e4f5a6b7c8d',
    order: <String>[
      '0a1b2c3d-4e5f-4607-8819-2a3b4c5d6e7f',
      'f0e1d2c3-b4a5-4697-8879-6a5b4c3d2e1f',
    ],
  ),
  'serverAddressEditResult': const ServerAddressEditResult(
    outcome: ServerAddressChangeOutcome.needsConfirmation,
    confirmation: ServerAddressConfirmation.replyInProgress,
    addresses: ServerAddresses(
      serverId: 'b5e2c4d6-7f80-4a1b-9c2d-3e4f5a6b7c8d',
      name: 'Home',
    ),
  ),
  'serverHttpsOfferRequest': const ServerHttpsOfferRequest(
    url: 'http://chat.example',
    allowSelfSignedCertificates: true,
    tailscaleRouting: 'never',
    serverId: '7c1f0b2a-5e3d-4a9c-8b7e-1d2f3a4b5c6d',
    endpointId: 'route-home',
  ),
  'signInHttpsRequest': const SignInHttpsRequest(
    accountId: '0b9d7a52-1c1e-4b55-9a0e-6f0f4f3f2a11',
    ldap: true,
  ),
  'serverHttpsAddress': const ServerHttpsAddress(
    address: 'https://chat.example',
  ),
  'serverHttpsAddressNone': const ServerHttpsAddress(),
  'serverUseHttpsAsks': const ServerAddressSaveResult(
    outcome: ServerAddressChangeOutcome.needsConfirmation,
    confirmation: ServerAddressConfirmation.sendSession,
    host: 'chat.example',
    confirmationId: 'd1f6c1de-7a55-4a55-8f0e-2f5f3c1b9e64',
  ),
  'serverUseHttpsRequest': const ServerUseHttpsRequest(
    accountId: '0b9d7a52-1c1e-4b55-9a0e-6f0f4f3f2a11',
    address: 'https://chat.example',
    confirmationId: 'd1f6c1de-7a55-4a55-8f0e-2f5f3c1b9e64',
    sendSessionConfirmed: true,
    stopReplies: true,
  ),
  'serverUseHttpsRequestInUse': const ServerUseHttpsRequest(
    accountId: '0b9d7a52-1c1e-4b55-9a0e-6f0f4f3f2a11',
  ),
  'serverUseHttpsRequestAdding': const ServerUseHttpsRequest(
    server: ServerDraft(name: 'Lab', url: 'http://chat.example'),
    address: 'https://chat.example',
  ),
};
