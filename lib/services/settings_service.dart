// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:meshcore_team/models/app_language.dart';
import 'package:meshcore_team/models/app_settings.dart';

/// Settings service managing app preferences via SharedPreferences
/// Matches Android AppPreferences functionality
class SettingsService extends ChangeNotifier {
  static const String _keyLocationSource = 'location_source';
  static const String _keyTelemetryEnabled = 'telemetry_enabled';
  static const String _keyTelemetryChannelHash = 'telemetry_channel_hash';
  static const String _keyTelemetryChannelName = 'telemetry_channel_name';
  static const String _keyTeamAlias = 'team_alias';
  static const String _keyTeamAliasPrompted = 'team_alias_prompted';
  static const String _keyTeamOnlyFilter = 'team_only_filter';
  static const String _keyTelemetryIntervalSeconds =
      'telemetry_interval_seconds';
  static const String _keyTelemetryMinDistanceMeters =
      'telemetry_min_distance_meters';
  static const String _keyNotificationsEnabled = 'notifications_enabled';
  static const String _keyNotificationSoundEnabled =
      'notification_sound_enabled';
  static const String _keyNotificationVibrateEnabled =
      'notification_vibrate_enabled';
  static const String _keyMapProvider = 'map_provider';
  static const String _keyMapTrackUpMode = 'map_track_up_mode';
  static const String _keyMapZoomLevel = 'map_zoom_level';
  static const String _keyMapShowTrackedUserNames =
      'map_show_tracked_user_names';
  static const String _keyMapShowWaypointNames = 'map_show_waypoint_names';
  static const String _keyMapShowContactPaths = 'map_show_contact_paths';
  static const String _keyMapShowRepeaters = 'map_show_repeaters';
  static const String _keyMapShowWaypoints = 'map_show_waypoints';
  static const String _keyDistanceRingsEnabled = 'distance_rings_enabled';
  static const String _keyDistanceRingInterval = 'distance_ring_interval';
  static const String _keyLastConnectedDevice = 'last_connected_device';
  static const String _keyAutoReconnectEnabled = 'auto_reconnect_enabled';
  static const String _keyManualDisconnect = 'manual_disconnect';
  static const String _keyCurrentCompanionPublicKey =
      'current_companion_public_key';
  static const String _keyCampModeEnabled = 'camp_mode_enabled';
  static const String _keySmartForwardingEnabled = 'smart_forwarding_enabled';
  static const String _keyForwardingAlgorithmMode = 'forwarding_algorithm_mode';
  static const String _keyV2Slots = 'forwarding_v2_slots';
  static const String _keyV2Turns = 'forwarding_v2_turns';
  static const String _keyV2FastDiscovery = 'forwarding_v2_fast_discovery';
  static const String _keyBackgroundLocationEnabled =
      'background_location_enabled';
  static const String _keyBatteryOptimizationRequested =
      'battery_optimization_requested';
  static const String _keyServiceWasRunning = 'service_was_running';
  static const String _keyKeepScreenOnLock = 'keep_screen_on_lock';
  static const String _keyContactAutoPurgeDays = 'contact_auto_purge_days';
  static const String _keyContactLastmod = 'contact_lastmod';
  static const String _keyAppTheme = 'app_theme';
  static const String _keyLocaleCode = 'locale_code';
  static const String _keyLanguageChosen = 'language_chosen';
  static const String _keyCollapsedSettingsSections =
      'collapsed_settings_sections';
  static const String _keyCleanStartV16 = 'clean_start_v16';
  static const String _keyWhatsNewSeen = 'whats_new_seen';

  final SharedPreferences _prefs;
  AppSettings _settings = const AppSettings();
  bool _autoReconnectInProgress = false;

  // Stream controller for companion key changes (for reactive repository filtering)
  final StreamController<String?> _companionKeyController =
      StreamController<String?>.broadcast();

  SettingsService(this._prefs) {
    _clearContactSyncCursorsOnce();
    _loadSettings();
  }

  /// The database's v16 clean start empties the contacts table. The contact
  /// sync cursors have to go with it, or the next sync only fetches contacts
  /// the radio changed since the last one. Runs once per install; a fresh
  /// install has none to clear.
  void _clearContactSyncCursorsOnce() {
    if (_prefs.getBool(_keyCleanStartV16) ?? false) return;
    for (final key in _prefs.getKeys()) {
      if (key.startsWith('${_keyContactLastmod}_')) {
        unawaited(_prefs.remove(key));
      }
    }
    unawaited(_prefs.setBool(_keyCleanStartV16, true));
  }

  String _telemetryChannelHashKeyForCompanion(String companionPublicKeyHex) {
    return '${_keyTelemetryChannelHash}_$companionPublicKeyHex';
  }

  String _telemetryChannelNameKeyForCompanion(String companionPublicKeyHex) {
    return '${_keyTelemetryChannelName}_$companionPublicKeyHex';
  }

  String? _getTelemetryChannelHashForCompanion(String? companionPublicKeyHex) {
    if (companionPublicKeyHex == null || companionPublicKeyHex.isEmpty) {
      return _prefs.getString(_keyTelemetryChannelHash);
    }

    return _prefs.getString(
          _telemetryChannelHashKeyForCompanion(companionPublicKeyHex),
        ) ??
        _prefs.getString(_keyTelemetryChannelHash);
  }

  String? _getTelemetryChannelNameForCompanion(String? companionPublicKeyHex) {
    if (companionPublicKeyHex == null || companionPublicKeyHex.isEmpty) {
      return _prefs.getString(_keyTelemetryChannelName);
    }

    return _prefs.getString(
          _telemetryChannelNameKeyForCompanion(companionPublicKeyHex),
        ) ??
        _prefs.getString(_keyTelemetryChannelName);
  }

  /// Current settings
  AppSettings get settings => _settings;

  /// True while an automatic reconnect flow is actively trying to restore BLE.
  ///
  /// This is intentionally in-memory only (not persisted) so connection-time
  /// behavior can distinguish manual reconnects from background reconnects.
  bool get isAutoReconnectInProgress => _autoReconnectInProgress;

  void setAutoReconnectInProgress(bool isInProgress) {
    if (_autoReconnectInProgress == isInProgress) return;
    _autoReconnectInProgress = isInProgress;
    notifyListeners();
  }

  /// Stream of current companion public key changes
  /// Repositories use this to reactively filter data by companion
  /// Always emits current value immediately to new subscribers
  Stream<String?> get currentCompanionPublicKeyStream async* {
    // Emit current value immediately
    final currentKey = _settings.currentCompanionPublicKey;
    yield currentKey;

    // Then listen to updates
    await for (final key in _companionKeyController.stream) {
      yield key;
    }
  }

  /// Load all settings from SharedPreferences
  void _loadSettings() {
    // Mirrored onto AppLanguage so code with no BuildContext and no reference
    // to this service (import services, background tasks) localizes into the
    // same language as the UI.
    AppLanguage.activeLocaleCode =
        _sanitizeLocaleCode(_prefs.getString(_keyLocaleCode));

    final currentCompanionKey = _prefs.getString(_keyCurrentCompanionPublicKey);
    final telemetryChannelHash =
        _getTelemetryChannelHashForCompanion(currentCompanionKey);
    final telemetryChannelName =
        _getTelemetryChannelNameForCompanion(currentCompanionKey);

    _settings = AppSettings(
      appTheme: _sanitizeAppTheme(_prefs.getString(_keyAppTheme)),
      localeCode: _sanitizeLocaleCode(_prefs.getString(_keyLocaleCode)),
      languageChosen: _prefs.getBool(_keyLanguageChosen) ?? false,
      collapsedSettingsSections:
          _prefs.getStringList(_keyCollapsedSettingsSections) ??
              const <String>[],
      locationSource:
          _prefs.getString(_keyLocationSource) ?? LocationSource.phone,
      telemetryEnabled: _prefs.getBool(_keyTelemetryEnabled) ?? false,
      telemetryChannelHash: telemetryChannelHash,
      telemetryChannelName: telemetryChannelName,
      teamAlias: _prefs.getString(_keyTeamAlias),
      teamAliasPrompted: _prefs.getBool(_keyTeamAliasPrompted) ?? false,
      teamOnlyFilter: _prefs.getBool(_keyTeamOnlyFilter) ?? false,
      telemetryIntervalSeconds:
          _prefs.getInt(_keyTelemetryIntervalSeconds) ?? 60,
      telemetryMinDistanceMeters:
          _prefs.getInt(_keyTelemetryMinDistanceMeters) ?? 100,
      notificationsEnabled: _prefs.getBool(_keyNotificationsEnabled) ?? true,
      notificationSoundEnabled:
          _prefs.getBool(_keyNotificationSoundEnabled) ?? true,
      notificationVibrateEnabled:
          _prefs.getBool(_keyNotificationVibrateEnabled) ?? true,
      mapProvider: _prefs.getString(_keyMapProvider) ?? MapProvider.mapnik,
      mapTrackUpMode: _prefs.getBool(_keyMapTrackUpMode) ?? false,
      mapZoomLevel: _prefs.getDouble(_keyMapZoomLevel) ?? 15.0,
      mapShowTrackedUserNames:
          _prefs.getBool(_keyMapShowTrackedUserNames) ?? true,
      mapShowWaypointNames: _prefs.getBool(_keyMapShowWaypointNames) ?? true,
      mapShowContactPaths: _prefs.getBool(_keyMapShowContactPaths) ?? false,
      mapShowRepeaters: _prefs.getBool(_keyMapShowRepeaters) ?? false,
      mapShowWaypoints: _prefs.getBool(_keyMapShowWaypoints) ?? true,
      distanceRingsEnabled: _prefs.getBool(_keyDistanceRingsEnabled) ?? false,
      distanceRingInterval:
          _prefs.getString(_keyDistanceRingInterval) ?? '500m',
      lastConnectedDevice: _prefs.getString(_keyLastConnectedDevice),
      autoReconnectEnabled: _prefs.getBool(_keyAutoReconnectEnabled) ?? true,
      manualDisconnect: _prefs.getBool(_keyManualDisconnect) ?? false,
      currentCompanionPublicKey: currentCompanionKey,
      campModeEnabled: _prefs.getBool(_keyCampModeEnabled) ?? false,
      smartForwardingEnabled:
          _prefs.getBool(_keySmartForwardingEnabled) ?? true,
      forwardingAlgorithmMode: _sanitizeForwardingAlgorithmMode(
          _prefs.getString(_keyForwardingAlgorithmMode)),
      v2SlotsEnabled: _prefs.getBool(_keyV2Slots) ?? true,
      v2TurnsEnabled: _prefs.getBool(_keyV2Turns) ?? true,
      v2FastDiscoveryEnabled: _prefs.getBool(_keyV2FastDiscovery) ?? true,
      backgroundLocationEnabled:
          _prefs.getBool(_keyBackgroundLocationEnabled) ?? false,
      batteryOptimizationRequested:
          _prefs.getBool(_keyBatteryOptimizationRequested) ?? false,
      serviceWasRunning: _prefs.getBool(_keyServiceWasRunning) ?? false,
      keepScreenOnLock: _prefs.getBool(_keyKeepScreenOnLock) ?? false,
      contactAutoPurgeDays:
          _prefs.getInt(_keyContactAutoPurgeDays) ?? 0,
    );
  }

  /// Set location source ('phone' or 'companion')
  Future<void> setBackgroundLocationEnabled(bool enabled) async {
    await _prefs.setBool(_keyBackgroundLocationEnabled, enabled);
    _settings = _settings.copyWith(backgroundLocationEnabled: enabled);
    notifyListeners();
  }

  Future<void> setLocationSource(String source) async {
    await _prefs.setString(_keyLocationSource, source);
    _settings = _settings.copyWith(locationSource: source);
    notifyListeners();
  }

  /// Set telemetry enabled state
  Future<void> setTelemetryEnabled(bool enabled) async {
    await _prefs.setBool(_keyTelemetryEnabled, enabled);
    _settings = _settings.copyWith(telemetryEnabled: enabled);
    notifyListeners();
  }

  /// Set telemetry channel hash (hex string)
  Future<void> setTelemetryChannelHash(String? hash) async {
    final companionKey = _settings.currentCompanionPublicKey;

    // Persist per-companion if possible.
    if (companionKey != null && companionKey.isNotEmpty) {
      final perKey = _telemetryChannelHashKeyForCompanion(companionKey);
      if (hash != null) {
        await _prefs.setString(perKey, hash);
      } else {
        await _prefs.remove(perKey);
      }
    }

    // Also persist the legacy/global key for backward compatibility.
    if (hash != null) {
      await _prefs.setString(_keyTelemetryChannelHash, hash);
    } else {
      await _prefs.remove(_keyTelemetryChannelHash);

      if (companionKey != null && companionKey.isNotEmpty) {
        await _prefs.remove(_telemetryChannelNameKeyForCompanion(companionKey));
      }
      await _prefs.remove(_keyTelemetryChannelName);
    }
    _settings = _settings.copyWith(
      telemetryChannelHash: hash,
      clearTelemetryChannelHash: hash == null,
      clearTelemetryChannelName: hash == null,
    );
    notifyListeners();
  }

  /// Sets the in-app team name. An empty value clears it, which means the
  /// radio name is shown instead.
  Future<void> setTeamAlias(String? alias) async {
    final trimmed = alias?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await _prefs.remove(_keyTeamAlias);
      _settings = _settings.copyWith(clearTeamAlias: true);
    } else {
      await _prefs.setString(_keyTeamAlias, trimmed);
      _settings = _settings.copyWith(teamAlias: trimmed);
    }
    notifyListeners();
  }

  /// One toggle shared by the channel and contact lists.
  Future<void> setTeamOnlyFilter(bool enabled) async {
    await _prefs.setBool(_keyTeamOnlyFilter, enabled);
    _settings = _settings.copyWith(teamOnlyFilter: enabled);
    notifyListeners();
  }

  Future<void> setTeamAliasPrompted(bool prompted) async {
    await _prefs.setBool(_keyTeamAliasPrompted, prompted);
    _settings = _settings.copyWith(teamAliasPrompted: prompted);
    notifyListeners();
  }

  /// The release whose What's New pages were last shown, or null if never.
  String? get whatsNewSeen => _prefs.getString(_keyWhatsNewSeen);

  Future<void> setWhatsNewSeen(String release) =>
      _prefs.setString(_keyWhatsNewSeen, release);

  Future<void> setTelemetryChannelName(String? name) async {
    final companionKey = _settings.currentCompanionPublicKey;

    if (companionKey != null && companionKey.isNotEmpty) {
      final perKey = _telemetryChannelNameKeyForCompanion(companionKey);
      if (name != null && name.isNotEmpty) {
        await _prefs.setString(perKey, name);
      } else {
        await _prefs.remove(perKey);
      }
    }

    if (name != null && name.isNotEmpty) {
      await _prefs.setString(_keyTelemetryChannelName, name);
    } else {
      await _prefs.remove(_keyTelemetryChannelName);
    }

    final hasName = name != null && name.isNotEmpty;
    _settings = _settings.copyWith(
      telemetryChannelName: hasName ? name : null,
      clearTelemetryChannelName: !hasName,
    );
    notifyListeners();
  }

  /// Set telemetry interval in seconds (30-180s)
  Future<void> setTelemetryIntervalSeconds(int seconds) async {
    final clamped = seconds.clamp(30, 180);
    await _prefs.setInt(_keyTelemetryIntervalSeconds, clamped);
    _settings = _settings.copyWith(telemetryIntervalSeconds: clamped);
    notifyListeners();
  }

  /// Set minimum distance to trigger telemetry update (50-500m)
  Future<void> setTelemetryMinDistanceMeters(int meters) async {
    final clamped = meters.clamp(50, 500);
    await _prefs.setInt(_keyTelemetryMinDistanceMeters, clamped);
    _settings = _settings.copyWith(telemetryMinDistanceMeters: clamped);
    notifyListeners();
  }

  /// Set notifications enabled state
  Future<void> setNotificationsEnabled(bool enabled) async {
    await _prefs.setBool(_keyNotificationsEnabled, enabled);
    _settings = _settings.copyWith(notificationsEnabled: enabled);
    notifyListeners();
  }

  /// Set notification sound enabled state
  Future<void> setNotificationSoundEnabled(bool enabled) async {
    await _prefs.setBool(_keyNotificationSoundEnabled, enabled);
    _settings = _settings.copyWith(notificationSoundEnabled: enabled);
    notifyListeners();
  }

  /// Set notification vibrate enabled state
  Future<void> setNotificationVibrateEnabled(bool enabled) async {
    await _prefs.setBool(_keyNotificationVibrateEnabled, enabled);
    _settings = _settings.copyWith(notificationVibrateEnabled: enabled);
    notifyListeners();
  }

  /// Set map provider ID
  Future<void> setMapProvider(String providerId) async {
    await _prefs.setString(_keyMapProvider, providerId);
    _settings = _settings.copyWith(mapProvider: providerId);
    notifyListeners();
  }

  /// Set map track-up mode (true = track-up, false = north-up)
  Future<void> setMapTrackUpMode(bool isTrackUp) async {
    await _prefs.setBool(_keyMapTrackUpMode, isTrackUp);
    _settings = _settings.copyWith(mapTrackUpMode: isTrackUp);
    notifyListeners();
  }

  /// Set map zoom level (10.0-18.0)
  Future<void> setMapZoomLevel(double zoom) async {
    await _prefs.setDouble(_keyMapZoomLevel, zoom);
    _settings = _settings.copyWith(mapZoomLevel: zoom);
    notifyListeners();
  }

  /// Set tracked-user labels on the map.
  Future<void> setMapShowTrackedUserNames(bool enabled) async {
    await _prefs.setBool(_keyMapShowTrackedUserNames, enabled);
    _settings = _settings.copyWith(mapShowTrackedUserNames: enabled);
    notifyListeners();
  }

  /// Set waypoint/route name labels on the map.
  Future<void> setMapShowWaypointNames(bool enabled) async {
    await _prefs.setBool(_keyMapShowWaypointNames, enabled);
    _settings = _settings.copyWith(mapShowWaypointNames: enabled);
    notifyListeners();
  }

  /// Set contact path trail visibility on the map.
  Future<void> setMapShowContactPaths(bool enabled) async {
    await _prefs.setBool(_keyMapShowContactPaths, enabled);
    _settings = _settings.copyWith(mapShowContactPaths: enabled);
    notifyListeners();
  }

  /// Set the repeater layer's visibility on the map.
  Future<void> setMapShowRepeaters(bool enabled) async {
    await _prefs.setBool(_keyMapShowRepeaters, enabled);
    _settings = _settings.copyWith(mapShowRepeaters: enabled);
    notifyListeners();
  }

  /// Show or hide all waypoints and routes on the map, without changing
  /// each one's own visibility.
  Future<void> setMapShowWaypoints(bool enabled) async {
    await _prefs.setBool(_keyMapShowWaypoints, enabled);
    _settings = _settings.copyWith(mapShowWaypoints: enabled);
    notifyListeners();
  }

  /// Set distance rings enabled state
  Future<void> setDistanceRingsEnabled(bool enabled) async {
    await _prefs.setBool(_keyDistanceRingsEnabled, enabled);
    _settings = _settings.copyWith(distanceRingsEnabled: enabled);
    notifyListeners();
  }

  /// Set distance ring interval ('500m', '1km', '2km')
  Future<void> setDistanceRingInterval(String interval) async {
    await _prefs.setString(_keyDistanceRingInterval, interval);
    _settings = _settings.copyWith(distanceRingInterval: interval);
    notifyListeners();
  }

  /// Set last connected device MAC address
  Future<void> setLastConnectedDevice(String? deviceAddress) async {
    if (deviceAddress != null) {
      await _prefs.setString(_keyLastConnectedDevice, deviceAddress);
    } else {
      await _prefs.remove(_keyLastConnectedDevice);
    }
    _settings = _settings.copyWith(lastConnectedDevice: deviceAddress);
    notifyListeners();
  }

  /// Set auto-reconnect enabled state
  Future<void> setAutoReconnectEnabled(bool enabled) async {
    await _prefs.setBool(_keyAutoReconnectEnabled, enabled);
    _settings = _settings.copyWith(autoReconnectEnabled: enabled);
    notifyListeners();
  }

  /// Set manual disconnect flag
  Future<void> setManualDisconnect(bool isManual) async {
    await _prefs.setBool(_keyManualDisconnect, isManual);
    _settings = _settings.copyWith(manualDisconnect: isManual);
    notifyListeners();
  }

  /// Set current companion device public key (hex string)
  Future<void> setCurrentCompanionPublicKey(String? publicKeyHex) async {
    // Update _settings synchronously FIRST so synchronous reads get new value immediately
    final telemetryHash = _getTelemetryChannelHashForCompanion(publicKeyHex);
    final telemetryName = _getTelemetryChannelNameForCompanion(publicKeyHex);
    _settings = _settings.copyWith(
      currentCompanionPublicKey: publicKeyHex,
      telemetryChannelHash: telemetryHash,
      clearTelemetryChannelHash: telemetryHash == null,
      telemetryChannelName: telemetryName,
      clearTelemetryChannelName: telemetryName == null,
    );
    _companionKeyController.add(publicKeyHex); // Notify repositories
    notifyListeners();

    // Save to SharedPreferences async (don't block on this)
    if (publicKeyHex != null) {
      await _prefs.setString(_keyCurrentCompanionPublicKey, publicKeyHex);
    } else {
      await _prefs.remove(_keyCurrentCompanionPublicKey);
    }
  }

  Future<void> setCampModeEnabled(bool enabled) async {
    await _prefs.setBool(_keyCampModeEnabled, enabled);
    _settings = _settings.copyWith(campModeEnabled: enabled);
    notifyListeners();
  }

  Future<void> setSmartForwardingEnabled(bool enabled) async {
    await _prefs.setBool(_keySmartForwardingEnabled, enabled);
    _settings = _settings.copyWith(smartForwardingEnabled: enabled);
    notifyListeners();
  }

  Future<void> setForwardingAlgorithmMode(String mode) async {
    final sanitized = _sanitizeForwardingAlgorithmMode(mode);
    await _prefs.setString(_keyForwardingAlgorithmMode, sanitized);
    _settings = _settings.copyWith(forwardingAlgorithmMode: sanitized);
    notifyListeners();
  }

  Future<void> setV2SlotsEnabled(bool enabled) async {
    await _prefs.setBool(_keyV2Slots, enabled);
    _settings = _settings.copyWith(v2SlotsEnabled: enabled);
    notifyListeners();
  }

  Future<void> setV2TurnsEnabled(bool enabled) async {
    await _prefs.setBool(_keyV2Turns, enabled);
    _settings = _settings.copyWith(v2TurnsEnabled: enabled);
    notifyListeners();
  }

  Future<void> setV2FastDiscoveryEnabled(bool enabled) async {
    await _prefs.setBool(_keyV2FastDiscovery, enabled);
    _settings = _settings.copyWith(v2FastDiscoveryEnabled: enabled);
    notifyListeners();
  }

  String _sanitizeForwardingAlgorithmMode(String? mode) {
    if (mode == null || !ForwardingAlgorithmMode.values.contains(mode)) {
      return ForwardingAlgorithmMode.forwardingV1;
    }
    return mode;
  }

  /// Set battery optimization requested flag
  Future<void> setBatteryOptimizationRequested(bool requested) async {
    await _prefs.setBool(_keyBatteryOptimizationRequested, requested);
    _settings = _settings.copyWith(batteryOptimizationRequested: requested);
    notifyListeners();
  }

  Future<void> setKeepScreenOnLock(bool enabled) async {
    await _prefs.setBool(_keyKeepScreenOnLock, enabled);
    _settings = _settings.copyWith(keepScreenOnLock: enabled);
    notifyListeners();
  }

  Future<void> setContactAutoPurgeDays(int days) async {
    await _prefs.setInt(_keyContactAutoPurgeDays, days);
    _settings = _settings.copyWith(contactAutoPurgeDays: days);
    notifyListeners();
  }

  /// Set service was running flag (for health check)
  Future<void> setServiceWasRunning(bool wasRunning) async {
    await _prefs.setBool(_keyServiceWasRunning, wasRunning);
    _settings = _settings.copyWith(serviceWasRunning: wasRunning);
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Contact incremental sync — per-companion lastmod timestamp
  // ---------------------------------------------------------------------------

  String _contactLastmodKeyForCompanion(String companionPublicKeyHex) =>
      '${_keyContactLastmod}_$companionPublicKeyHex';

  /// Returns the most-recent contact lastmod timestamp (seconds) previously
  /// stored for [companionPublicKeyHex], or 0 if not yet set.
  int getContactLastmod(String companionPublicKeyHex) {
    if (companionPublicKeyHex.isEmpty) return 0;
    return _prefs
            .getInt(_contactLastmodKeyForCompanion(companionPublicKeyHex)) ??
        0;
  }

  /// Persists the most-recent contact lastmod timestamp (seconds) so the next
  /// sync to the same companion can use it as the incremental `since` filter.
  Future<void> setContactLastmod(
      String companionPublicKeyHex, int lastmodSeconds) async {
    if (companionPublicKeyHex.isEmpty) return;
    await _prefs.setInt(
        _contactLastmodKeyForCompanion(companionPublicKeyHex), lastmodSeconds);
  }

  Future<void> setAppTheme(String theme) async {
    final sanitized = _sanitizeAppTheme(theme);
    await _prefs.setString(_keyAppTheme, sanitized);
    _settings = _settings.copyWith(appTheme: sanitized);
    notifyListeners();
  }

  String _sanitizeAppTheme(String? theme) {
    if (theme == null || !AppThemeMode.values.contains(theme)) {
      return AppThemeMode.system;
    }
    return theme;
  }

  /// Set the app language.
  ///
  /// [code] is an [AppLanguage.code] or [AppLanguage.systemDefault]. Takes
  /// effect immediately: MaterialApp is built inside a
  /// `Consumer<SettingsService>`, so notifyListeners() re-resolves the locale
  /// and relocalizes every screen.
  Future<void> setLocaleCode(String code) async {
    final sanitized = _sanitizeLocaleCode(code);
    await _prefs.setString(_keyLocaleCode, sanitized);
    _settings = _settings.copyWith(localeCode: sanitized);
    AppLanguage.activeLocaleCode = sanitized;
    notifyListeners();
  }

  /// Record that the user has been through the first-launch language picker,
  /// so it is not shown again on subsequent launches.
  Future<void> setLanguageChosen(bool chosen) async {
    await _prefs.setBool(_keyLanguageChosen, chosen);
    _settings = _settings.copyWith(languageChosen: chosen);
    notifyListeners();
  }

  /// Collapse or expand one settings-screen section, remembered across visits.
  ///
  /// Only collapsed ids are stored, so a section added in a later release shows
  /// up expanded rather than hidden behind a closed header.
  Future<void> setSettingsSectionCollapsed(String id, bool collapsed) async {
    final current = _settings.collapsedSettingsSections;
    if (current.contains(id) == collapsed) return;

    final updated = List<String>.from(current);
    if (collapsed) {
      updated.add(id);
    } else {
      updated.remove(id);
    }

    await _prefs.setStringList(_keyCollapsedSettingsSections, updated);
    _settings = _settings.copyWith(collapsedSettingsSections: updated);
    notifyListeners();
  }

  String _sanitizeLocaleCode(String? code) {
    if (!AppLanguage.isValidSetting(code)) {
      return AppLanguage.systemDefault;
    }
    return code!;
  }

  /// Clear all settings (reset to defaults)
  /// Clear all settings (reset to defaults)
  Future<void> clearAll() async {
    await _prefs.clear();
    _settings = const AppSettings();
    _companionKeyController.add(null);
    notifyListeners();
  }

  @override
  void dispose() {
    _companionKeyController.close();
    super.dispose();
  }
}
