part of 'native_sheet_hydration_service.dart';

extension _NativeNotificationSections on NativeSheetHydrationService {
  /// The toggle groups of the native Notifications sheet. They read only
  /// local settings.
  List<NativeSheetSectionConfig> _nativeNotificationToggleSections(
    AppLocalizations l10n,
  ) {
    final s = _ref.read(appSettingsProvider);
    final account = _ref.read(openWebUiAccountAvailableProvider);
    final localAlerts = drawLocalAlerts(_ref);
    final hermes = _ref.read(hermesConnectionsProvider).isNotEmpty;
    // Without an account the switch above is this one.
    final others = account && (hermes || localAlerts.isNotEmpty);
    final othersOn =
        others &&
        deviceNotificationsEnabled(activeValue: s.notificationsEnabled);
    final anyOn = s.notificationsEnabled || othersOn;
    final accountOn = account && s.notificationsEnabled;
    final refused =
        anyOn &&
        _ref.read(notificationPermissionProvider) ==
            NotificationPermission.refused;
    final masterItem = NativeSheetItemConfig(
      id: 'notifications-enabled',
      title: l10n.notificationsEnabledTitle,
      sfSymbol: 'bell',
      kind: NativeSheetItemKind.toggle,
      value: s.notificationsEnabled,
    );
    final masterSection = NativeSheetSectionConfig(
      footer: l10n.notificationsEnabledDescription,
      items: [
        masterItem,
        if (others)
          NativeSheetItemConfig(
            id: nativeNotificationOtherChatsId,
            title: l10n.notificationOtherChatsTitle,
            subtitle: l10n.notificationOtherChatsDescription,
            sfSymbol: 'bubble.left.and.text.bubble.right',
            kind: NativeSheetItemKind.toggle,
            value: othersOn,
          ),
        // Android lets each kind of notification be turned off in its own
        // settings; iOS keeps one switch per app there, so it has a row only
        // where that is off.
        if (refused || defaultTargetPlatform == TargetPlatform.android)
          NativeSheetItemConfig(
            id: nativeNotificationSystemSettingsId,
            title: l10n.notificationSystemSettingsTitle,
            subtitle: refused
                ? l10n.notificationsPermissionDenied
                : l10n.notificationSystemSettingsDescription,
            sfSymbol: refused ? 'bell.slash' : 'gearshape.2',
            showsDisclosure: true,
          ),
      ],
    );
    // Push stays with notifications off, so it can be turned off with them.
    final pushSections = buildNativePushSections(
      l10n,
      _ref.read(pushStateIfUsedProvider),
      blockedSaid: refused,
      localAlerts: localAlerts,
      android: defaultTargetPlatform == TargetPlatform.android,
      advanced: s.advancedFeaturesEnabled,
      distributors: _pushDistributors,
      distributorsFailed: _pushDistributorsFailed,
      autoUpdatePlugins: _ref.read(pushPluginUpdatesProvider).automatic,
    );
    // With notifications off the rest cannot do anything, so it is not
    // shown, as Settings hides an app's alert options until they are
    // allowed. Turning them on redraws the page with every option.
    if (!anyOn) return [masterSection, ...pushSections];
    final deliveryItems = <NativeSheetItemConfig>[
      NativeSheetItemConfig(
        id: 'notification-in-app-banner',
        title: l10n.notificationInAppBannerTitle,
        subtitle: l10n.notificationInAppBannerDescription,
        sfSymbol: 'rectangle.topthird.inset.filled',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationInAppBanner,
      ),
      NativeSheetItemConfig(
        id: 'notification-system',
        title: l10n.notificationSystemTitle,
        subtitle: l10n.notificationSystemDescription,
        sfSymbol: 'bell.badge',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationSystem,
      ),
    ];
    final soundItems = <NativeSheetItemConfig>[
      NativeSheetItemConfig(
        id: 'notification-sound',
        title: l10n.notificationSoundTitle,
        subtitle: l10n.notificationSoundDescription,
        sfSymbol: 'speaker.wave.2',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationSound,
      ),
      NativeSheetItemConfig(
        id: 'notification-sound-always',
        title: l10n.notificationSoundAlwaysTitle,
        subtitle: !s.notificationSound
            ? l10n.notificationRequiresSound
            : l10n.notificationSoundAlwaysDescription,
        sfSymbol: 'speaker.wave.3',
        kind: s.notificationSound
            ? NativeSheetItemKind.toggle
            : NativeSheetItemKind.info,
        value: s.notificationSoundAlways,
      ),
    ];
    final contentItems = <NativeSheetItemConfig>[
      NativeSheetItemConfig(
        id: 'notification-chat',
        title: l10n.notificationChatTitle,
        subtitle: l10n.notificationChatDescription,
        sfSymbol: 'bubble.left.and.bubble.right',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationChatEnabled,
      ),
      NativeSheetItemConfig(
        id: nativeNotificationWaitingId,
        title: l10n.notificationWaitingTitle,
        subtitle: l10n.notificationWaitingDescription,
        sfSymbol: 'hand.raised',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationWaitingEnabled,
      ),
      // Channels are Open WebUI's; without an account there are none.
      if (accountOn)
        NativeSheetItemConfig(
          id: 'notification-channel',
          title: l10n.notificationChannelTitle,
          subtitle: l10n.notificationChannelDescription,
          sfSymbol: 'number',
          kind: NativeSheetItemKind.toggle,
          value: s.notificationChannelEnabled,
        ),
      // Hermes's scheduled tasks; without a connection there are none.
      if (hermes && (!others || othersOn))
        NativeSheetItemConfig(
          id: 'notification-scheduled',
          title: l10n.notificationScheduledTitle,
          subtitle: l10n.notificationScheduledDescription,
          sfSymbol: 'clock',
          kind: NativeSheetItemKind.toggle,
          value: s.notificationScheduledEnabled,
        ),
      // The account's own choice, off until turned on here.
      if (accountOn)
        NativeSheetItemConfig(
          id: 'notification-owui-scheduled',
          title: l10n.notificationOpenWebUiScheduledTitle,
          subtitle: l10n.notificationOpenWebUiScheduledDescription,
          sfSymbol: 'clock.badge.checkmark',
          kind: NativeSheetItemKind.toggle,
          value: s.notificationOpenWebUiScheduledEnabled,
        ),
      // Reminders of the Open WebUI calendar, shown where the account can use
      // the calendar.
      if (s.notificationsEnabled && _ref.read(calendarAvailableProvider))
        NativeSheetItemConfig(
          id: 'notification-calendar',
          title: l10n.notificationCalendarTitle,
          subtitle: l10n.notificationCalendarDescription,
          sfSymbol: 'calendar',
          kind: NativeSheetItemKind.toggle,
          value: s.notificationCalendarEnabled,
        ),
      // Offered, never asked.
      if (_offersExactTiming(s) &&
          _ref.read(localNotificationServiceProvider).exactRemindersAllowed ==
              false)
        NativeSheetItemConfig(
          id: nativeNotificationCalendarExactId,
          title: l10n.notificationCalendarExactTitle,
          subtitle: l10n.notificationCalendarExactDescription,
          sfSymbol: 'clock',
          showsDisclosure: true,
        ),
    ];
    return [
      masterSection,
      ...pushSections,
      NativeSheetSectionConfig(
        // iOS asks an app whether it may badge its icon; Conduit never asks.
        footer: defaultTargetPlatform == TargetPlatform.iOS
            ? l10n.notificationNoAppBadge
            : null,
        items: deliveryItems,
      ),
      NativeSheetSectionConfig(items: soundItems),
      NativeSheetSectionConfig(items: contentItems),
    ];
  }

  /// Whether the page has a place for the Exact Timing row: Android delivers
  /// calendar reminders on the minute only with "Alarms & reminders", which
  /// is off for new installs since Android 14.
  bool _offersExactTiming(AppSettings s) =>
      defaultTargetPlatform == TargetPlatform.android &&
      s.notificationsEnabled &&
      s.notificationCalendarEnabled &&
      _ref.read(calendarAvailableProvider);
}
