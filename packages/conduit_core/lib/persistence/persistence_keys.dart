/// Keys previously stored in SharedPreferences. Centralized so Hive-based
/// storage and migration logic stay aligned.
final class PreferenceKeys {
  static const String reduceMotion = 'reduce_motion';
  static const String animationSpeed = 'animation_speed';
  static const String disableHapticsWhileStreaming =
      'disable_haptics_while_streaming';
  static const String citationShowTitles = 'citation_show_titles';
  static const String citationBackground = 'citation_background';
  static const String highContrast = 'high_contrast';
  static const String computerEnabled = 'computer_enabled';
  static const String showComposerNotesButton = 'show_composer_notes_button';
  static const String showModelNameInComposer = 'show_model_name_in_composer';

  /// Device-wide: whether the Hermes chat list shows scheduled job runs.
  static const String hermesShowScheduledSessions =
      'hermes_show_scheduled_sessions_v1';

  /// Device-wide: whether the Hermes chats stand under their projects.
  static const String hermesGroupByProject = 'hermes_group_by_project_v1';

  static const String darkMode = 'dark_mode';
  static const String slidingSidebarEnabled = 'sliding_sidebar_enabled';
  static const String defaultModel = 'default_model';

  /// Of an Open WebUI account: its Interface settings, as its server last said.
  static const String lastInterfaceSettings = 'last_interface_settings_v1';
  static const String openRouterImageGenerationModel =
      'openrouter_image_generation_model_v1';
  static const String voiceLocaleId = 'voice_locale_id';
  static const String voiceHoldToTalk = 'voice_hold_to_talk';

  /// Per account ([BegunShells]).
  static const String terminalShellsBegun = 'terminal_shells_begun';
  static const String assistantCallEndsAfterAnswer =
      'assistant_call_ends_after_answer';
  static const String voiceAutoSendFinal = 'voice_auto_send_final';
  static const String readFinishedAnswers = 'read_finished_answers_v1';
  static const String voiceBargeInEnabled = 'voice_barge_in_enabled';
  static const String voiceCallMode = 'voice_call_mode';
  static const String voiceSttPreference = 'voice_stt_preference';
  static const String voiceSttLanguageCode = 'voice_stt_language_code';
  static const String socketTransportMode = 'socket_transport_mode';
  static const String quickPills = 'quick_pills';
  static const String inlineMessageActions = 'inline_message_actions_v1';
  static const String chatWebSearchEnabled = 'chat_web_search_enabled';
  static const String chatImageGenerationEnabled =
      'chat_image_generation_enabled';
  // On-device web search for Direct models.
  static const String webSearchEngine = 'web_search_engine_v1';
  static const String webSearchSafeSearch = 'web_search_safe_search_v1';
  static const String webSearchRegion = 'web_search_region_v1';
  static const String directVoiceProvider = 'direct_voice_provider_v1';
  static const String sendOnEnterKey = 'send_on_enter';

  /// Holds the active Open WebUI *account* id. The key predates accounts:
  /// an account's id is the id its server config always had.
  static const String activeServerId = 'active_server_id';

  /// Non-secret display details of saved Open WebUI accounts (name, email,
  /// avatar, last use), so the account list renders without Keychain reads.
  static const String openWebUiAccountSummaries =
      'openwebui_account_summaries_v1';

  /// Set once the device-wide model and chat defaults were copied into the
  /// account that was active when per-account settings arrived.
  static const String accountScopedSettingsMigrated =
      'account_scoped_settings_migrated_v1';

  /// Which route each saved Open WebUI server was last reached through.
  static const String openWebUiEndpointHint = 'openwebui_endpoint_hint_v1';

  /// Fail-closed marker set before logout touches any remote or local state.
  /// It prevents bearer/credential restoration and proxy-cookie attachment
  /// after a process death or incomplete secure-storage cleanup.
  ///
  /// It is a full sign-out's, and one that names nobody: every saved sign-in
  /// goes. An account's own sign-out has [incompleteLogoutAccounts].
  static const String incompleteLogoutFence = 'incomplete_logout_fence_v1';

  /// The accounts whose own sign-out has not finished: what is left of their
  /// sign-ins goes, and no other account's.
  static const String incompleteLogoutAccounts = 'incomplete_logout_accounts_v1';

  /// Set by earlier builds when a sign-in window's web view store could not
  /// be wiped. Now only read: the phone keeps that debt in a file it syncs
  /// to disk, and an install with this set still owes one full clear, which
  /// clears it.
  static const String webViewFullClearOwed = 'webview_full_clear_owed_v1';

  /// Set when a user-requested full app-data clear failed part-way. Keeps
  /// surviving Direct profiles hidden and unusable across restarts until the
  /// logout fence is cleared.
  static const String incompleteAppDataClear = 'incomplete_app_data_clear_v1';

  /// Set from the moment a full sign-out clears the device until every Open
  /// WebUI account database is deleted. The next start deletes what is left
  /// before any can open.
  static const String pendingAccountDatabaseWipe =
      'pending_account_database_wipe_v1';

  /// [pendingAccountDatabaseWipe] for the LibreChat accounts' databases.
  static const String libreChatPendingDatabaseWipe =
      'librechat_pending_database_wipe_v1';

  /// [pendingAccountDatabaseWipe] for the chats kept on this device alone.
  static const String pendingDeviceDatabaseWipe =
      'pending_device_database_wipe_v1';

  /// Kept by the clear they stand for.
  static const Set<String> pendingDatabaseWipes = {
    pendingAccountDatabaseWipe,
    libreChatPendingDatabaseWipe,
    pendingDeviceDatabaseWipe,
  };

  /// Accounts signed out of whose data could not all be removed. The next
  /// start finishes removing what each left.
  static const String pendingAccountPurges = 'pending_account_purges_v1';

  /// Accounts still saved -- signed out of by the plain logout -- whose chats
  /// are being deleted or could not all be. Until they are gone, an owner
  /// marker of theirs certifies nothing, and the next start retries.
  static const String pendingAccountDataPurges =
      'pending_account_data_purges_v1';
  static const String appIntentInvocationLedger =
      'app_intent_invocation_ledger_v1';
  static const String themeMode = 'theme_mode';
  static const String themePalette = 'theme_palette_v1';
  static const String localeCode = 'locale_code_v1';
  static const String reviewerMode = 'reviewer_mode_v1';
  static const String lastSeenReleaseVersion = 'last_seen_release_version_v1';
  static const String releaseNotesExistingInstallAtBootstrap =
      'release_notes_existing_install_at_bootstrap_v1';

  /// Written by 4.5.0 and later, at the first start: whether an older version
  /// was in use without recording itself was looked at, and is not again.
  static const String releaseNotesUnrecordedUseChecked =
      'release_notes_unrecorded_use_checked_v1';
  static const String releaseNotesBannerPreviousVersion =
      'release_notes_banner_previous_version_v1';
  static const String serverVersionWarningDismissed =
      'server_version_warning_dismissed_v1';
  static const String ttsVoice = 'tts_voice';
  static const String ttsVoiceName = 'tts_voice_name';

  /// The device engine's rate saved before [ttsSpeed] replaced it; read once
  /// to carry an older install's pace over.
  static const String ttsSpeechRate = 'tts_speech_rate';
  static const String ttsSpeed = 'tts_speed';
  static const String ttsPitch = 'tts_pitch';
  static const String ttsVolume = 'tts_volume';
  static const String ttsEngine = 'tts_engine'; // 'device' | 'server'
  static const String ttsServerVoiceId = 'tts_server_voice_id';
  static const String ttsServerVoiceName = 'tts_server_voice_name';
  static const String voiceSilenceDuration = 'voice_silence_duration';
  static const String androidAssistantTrigger = 'android_assistant_trigger';
  static const String temporaryChatByDefault = 'temporary_chat_by_default';
  static const String newChatFolder = 'new_chat_folder';

  /// Device-local disclosure switch for additional chat tools and settings.
  static const String advancedFeaturesEnabled = 'advanced_features_enabled_v1';
  static const String pinnedModels = 'pinned_models';

  // Embedded Tailscale (non-secret preferences; auth key & tsnet keys live in
  // SecureKeyValueStore).
  static const String tailscaleEnabled = 'tailscale_enabled_v1';
  static const String tailscaleControlUrl = 'tailscale_control_url_v1';
  static const String tailscaleHostname = 'tailscale_hostname_v1';

  // Notifications. The first three mirror Open WebUI's user-settings fields and
  // are synced to the server; the rest are Conduit-only client preferences.
  static const String notificationsEnabled = 'notifications_enabled';

  /// Android only: this device was asked whether the app may notify.
  static const String notificationPermissionAsked =
      'notification_permission_asked';
  static const String notificationSound = 'notification_sound';
  static const String notificationSoundAlways = 'notification_sound_always';
  static const String notificationInAppBanner = 'notification_in_app_banner';
  static const String notificationSystem = 'notification_system';
  static const String notificationChatEnabled = 'notification_chat_enabled';
  static const String notificationChannelEnabled =
      'notification_channel_enabled';

  /// Device-wide: the scheduled tasks of every Hermes connection.
  static const String notificationScheduledEnabled =
      'notification_scheduled_enabled';

  /// Device-wide: a chat waiting for the person's approval or answer.
  static const String notificationWaitingEnabled =
      'notification_waiting_enabled';

  /// Per Open WebUI account, off until turned on there: its scheduled tasks.
  static const String notificationOpenWebUiScheduledEnabled =
      'notification_owui_scheduled_enabled';

  /// Device-wide: reminders of the Open WebUI calendar events.
  static const String notificationCalendarEnabled =
      'notification_calendar_enabled';

  /// Device-wide: the calendar reminders handed to the OS, per account, so
  /// one that already fired is not posted again.
  static const String calendarRemindersDelivered =
      'calendar_reminders_delivered';

  // Push notifications. Device-wide, never account-scoped: one toggle covers
  // every account and connection, and no key or token is stored here.
  /// The master push toggle.
  static const String pushEnabled = 'push_enabled_v1';

  /// A random id for this install, sent as each subscription's `did`.
  static const String pushDeviceId = 'push_device_id_v1';

  /// `fcm` or `unifiedPush`; absent means automatic.
  static const String pushAndroidTransport = 'push_android_transport_v1';

  /// The UnifiedPush distributor package; absent means the first installed.
  static const String pushAndroidDistributor = 'push_android_distributor_v1';

  /// Per-scope subscription records (`PushSubscriptionRecord`), as JSON.
  static const String pushTargets = 'push_targets_v1';

  /// Deleted subscriptions a server may still hold (`PushTombstone`), as JSON.
  static const String pushTombstones = 'push_tombstones_v1';

  /// Whether Conduit updates its push function or plugin on servers by
  /// itself; absent means yes.
  static const String pushAutoUpdatePlugins = 'push_auto_update_plugins_v1';

  /// Per scope, the plugin update that did not finish
  /// (`PushPluginUpdateFailure`), as JSON.
  static const String pushPluginUpdateFailures =
      'push_plugin_update_failures_v1';

  /// When every target was last checked against its server, in epoch ms.
  static const String pushLastFullReconcile = 'push_last_full_reconcile_v1';

  /// Channel messages alert only when they mention the user or arrive in a
  /// direct message. Local only; the desktop offers it.
  static const String notificationChannelMentionsOnly =
      'notification_channel_mentions_only';

  // Hermes Agent (direct second backend) — non-secret config. The API key and
  // long-term memory session key are secrets and live in SecureCredentialStorage.
  /// Global master switch; applies to whichever saved connection is active.
  static const String hermesEnabled = 'hermes_enabled_v1';

  /// Saved, named Hermes connections (`HermesConnectionsDocument`). Kept in
  /// preferences rather than secure storage because the router reads it
  /// synchronously; it holds no secrets.
  static const String hermesConnections = 'hermes_connections_v1';

  /// Id of the saved Hermes connection the runtime uses.
  static const String hermesActiveConnectionId =
      'hermes_active_connection_id_v1';

  // Single-connection settings stored before saved connections existed. Only
  // read to migrate them into [hermesConnections], then removed.
  static const String hermesBaseUrl = 'hermes_base_url_v1';
  static const String hermesBackendMode = 'hermes_backend_mode_v1';
  static const String hermesDesktopAuthKind = 'hermes_desktop_auth_kind_v1';
  static const String hermesDesktopProfile = 'hermes_desktop_profile_v1';
  static const String hermesAllowSelfSignedCertificates =
      'hermes_allow_self_signed_certificates_v1';
  static const String hermesLocalDocumentTrust =
      'hermes_local_document_trust_v1';

  /// Legacy global trust principal; migrated into the first saved connection.
  static const String hermesLocalDocumentTrustPrincipal =
      'hermes_local_document_trust_principal_v1';
  static const String hermesMixedSessionBindingTrust =
      'hermes_mixed_session_binding_trust_v1';
  static const String hermesPendingDesktopDecisions =
      'hermes_pending_desktop_decisions_v1';

  /// Hermes chats hidden (or, on the API server, archived) from Conduit,
  /// which no Hermes session list returns.
  static const String hermesSetAsideSessions = 'hermes_set_aside_sessions_v1';

  /// Which project each listed Hermes chat is in, by connection.
  static const String hermesProjectPlaces = 'hermes_project_places_v1';

  /// The projects closed in the Hermes list, by connection.
  static const String hermesClosedProjects = 'hermes_closed_projects_v1';

  /// Keyed by origin, not by saved connection: the WebView cookie store is
  /// process-global, so two connections on one origin share dashboard cookies.
  static const String hermesDashboardCookieIdentities =
      'hermes_dashboard_cookie_identities_v1';

  /// Which backend onboarding completed against
  /// ('owui' | 'direct' | 'hermes' | unset).
  /// Read synchronously by the router for boot-deterministic routing.
  static const String preferredBackend = 'preferred_backend_v1';

  /// Set while Open WebUI is parked: its accounts and their sessions kept,
  /// none active, because another account backend owns the Chats tab. No
  /// account is then active by storage's single-account fallback either.
  static const String openWebUiParked = 'openwebui_parked_v1';

  /// A change of the account that owns the Chats tab, between Open WebUI and
  /// LibreChat, written before the old one is left and cleared once the new
  /// one has settled. Found at start, the change is finished or undone.
  static const String primarySwitchIntent = 'primary_switch_intent_v1';

  /// Set when a full sign-out could not forget the LibreChat accounts and
  /// their sessions. The next start forgets them before any can open.
  static const String libreChatClearPending = 'librechat_clear_pending_v1';

  /// The ids of the screens the person chose native in Labs
  /// (`NativeScreenEntry.id`). Device-wide; a build that cannot show them
  /// keeps the list and does not follow it.
  static const String nativeScreens = 'native_screens_v1';

  /// Non-secret boot hint only. Direct profile contents and credentials live
  /// exclusively in SecureCredentialStorage.
  static const String directConnectionsConfigured =
      'direct_connections_configured_v1';
  static const String directHistoryPolicy = 'direct_history_policy_v1';
  static const String applePccEnabled = 'apple_pcc_enabled_v1';
  static const String appleOnDeviceEnabled = 'apple_on_device_enabled_v1';
  static const String applePccOnDeviceFallback =
      'apple_pcc_on_device_fallback_v1';
  static const String directContextLengthOverrides =
      'direct_context_length_overrides_v1';
  static const String directMaxImagesPerRequest =
      'direct_max_images_per_request_v1';
  static const String reasoningEffortByModel = 'reasoning_effort_by_model_v1';

  /// Prefix for the per-server account owner marker that guards reopening an
  /// OpenWebUI database after process restart.
  static const String openWebUiAccountOwnerPrefix =
      'openwebui_account_owner_v1';

  // Drawer section collapsed states
  static const String drawerShowPinned = 'drawer_show_pinned';
  static const String drawerShowFolders = 'drawer_show_folders';
  static const String drawerShowRecent = 'drawer_show_recent';

  /// Notes sidebar tab section visibility (separate from [drawerShowPinned] /
  /// [drawerShowRecent]).
  static const String notesListShowPinned = 'notes_list_show_pinned';
  static const String notesListShowRecent = 'notes_list_show_recent';
  static const String libraryShowsArtifacts = 'library_shows_artifacts';

  /// Bots section visibility in the sidebar Hermes tab.
  static const String hermesShowBots = 'hermes_show_bots';

  /// Rooms section visibility in the sidebar Hermes tab.
  static const String hermesShowRooms = 'hermes_show_rooms';

  /// Named for the desktop, where it began: kept, so nobody's rooms read as
  /// new.
  static const String hermesRoomSeen = 'desktop_hermes_room_seen_v1';

  static const String sidebarActiveTab = 'sidebar_active_tab';
  static const String sidebarTabletWidth = 'sidebar_tablet_width_v1';
  static const String serverFeatureAvailability =
      'server_feature_availability_v1';

  /// One-time gate for the SharedPreferences → Hive migration so returning
  /// launches do not have to open Hive just to confirm migration version.
  static const String persistenceMigrationV1 = 'persistence_migration_v1';

  /// One-time gate for the Hive `preferences_v1` → shared_preferences migration
  /// (PR-1 of the Hive removal). Set last, after every key is copied.
  static const String hiveToPrefsMigrationV1 = 'hive_to_prefs_migration_v1';

  /// Prefix for the per-server transport-options cache moved out of the Hive
  /// `caches` box (it needs a synchronous read). Combined with a safe-encoded
  /// server id: `transport_options:<safeServerId>`.
  static const String transportOptionsPrefix = 'transport_options';

  /// What an Open WebUI account may do, as its server last said, and to whom
  /// (stored per account): for the time until the server says it again.
  static const String accountPermissions = 'account_permissions_v1';

  /// The chats an Open WebUI MCP server's form waits in, by when the server
  /// stops waiting (chat id to milliseconds since the epoch), so a relaunch
  /// can join them again in time.
  static const String openWebUiWaitingForms = 'openwebui_waiting_forms';

  /// The message box a photo picker is open for (ids and a time), so a photo
  /// Android hands over only after a restart finds it again.
  static const String pendingPhotoPick = 'pending_photo_pick_v1';
}

/// The light or dark choice stored under [PreferenceKeys.themeMode].
enum StoredThemeMode {
  light,
  dark,
  system;

  /// The phone app stores Flutter's `ThemeMode.dark` and the shared settings
  /// service stores `dark`; on the phone both share one store, so either
  /// form reads the same. Anything else, a newer build's mode or a corrupted
  /// value, is [system] rather than an error.
  static StoredThemeMode parse(String? stored) => switch (stored) {
    'light' || 'ThemeMode.light' => light,
    'dark' || 'ThemeMode.dark' => dark,
    _ => system,
  };
}

final class LegacyPreferenceKeys {
  static const String attachmentUploadQueue = 'attachment_upload_queue';
  static const String taskQueue = 'outbound_task_queue_v1';
}
