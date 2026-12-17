import 'package:conduit_protocol/conduit_protocol.dart';

/// The samples of `notifications.*`, spread into `protocolFixtures` where
/// they have always stood.
final Map<String, Object> notificationFixtures = <String, Object>{
  'notificationSettingsDto': const NotificationSettingsDto(
    enabled: true,
    soundAlways: true,
    mentionsOnly: true,
    synced: true,
  ),
  'notificationSettingsPatch': const NotificationSettingsPatch(
    inAppBanner: false,
    channels: true,
  ),
  'notificationRouteParams': const NotificationRouteParams(
    kind: NotifyKind.channelMessage,
    foreground: true,
    mention: true,
  ),
  'notificationRoute': const NotificationRoute(
    surface: NotifySurface.banner,
    cue: true,
  ),
  'answerNotice': const AnswerNotice(
    chatId: 'tide-tables',
    messageId: 'reply-7',
    title: 'Tide tables',
  ),
  'waitingNotice': const WaitingNotice(
    key: 'owui:harbour-desk:tide-tables:3',
    chatId: 'tide-tables',
    open: true,
  ),
};
