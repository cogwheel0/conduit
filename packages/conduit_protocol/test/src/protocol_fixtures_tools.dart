import 'package:conduit_protocol/conduit_protocol.dart';

/// The tools of the composer, and signing in to one.
final Map<String, Object> toolFixtures = <String, Object>{
  'toolSummary': const ToolSummary(
    id: 'server:mcp:ferry',
    name: 'Ferry desk',
    description: 'Timetables and tickets',
    needsSignIn: true,
  ),
  'toolSummarySignedIn': const ToolSummary(
    id: 'server:mcp:ferry',
    name: 'Ferry desk',
    signedIn: true,
  ),
  'toolSignInStart': const ToolSignInStart(toolId: 'server:mcp:ferry'),
  'toolSignInStarted': const ToolSignInStarted(
    attemptId: 'a1',
    approvalUrl: 'https://login.example/authorize?state=s',
    callbackPrefix: 'https://chat.example/oauth/clients/mcp:ferry/callback',
  ),
  'toolSignInCancel': const ToolSignInCancel(attemptId: 'a1'),
  'toolSummaryDevice': const ToolSummary(
    id: 'server:tether:3f1c9a52-7d4e-4b8a-9c21-5e6f7a8b9c0d:garage_tools',
    name: 'Studio Mac · Garage tools',
    device: true,
  ),
};
