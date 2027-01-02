// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:meshcore_team/models/app_language.dart';

/// Application settings model
/// Matches Android AppPreferences
class AppSettings {
  // UI theme
  final String appTheme; // 'system', 'light', 'dark', 'nighttime'

  // Language: an AppLanguage.code, or AppLanguage.systemDefault to follow the
  // device locale. See AppLanguage for why this is a sentinel and not null.
  final String localeCode;

  // True once the user has been through the first-launch language picker.
  // Distinct from localeCode == systemDefault, which is a legitimate choice.
  final bool languageChosen;

  // Ids of the settings-screen sections the user has collapsed. Stores the
  // collapsed ones rather than the expanded ones so a newly added section
  // defaults to expanded (visible) instead of silently hidden.
  // See SettingsSection in screens/settings_screen.dart.
  final List<String> collapsedSettingsSections;

  // Location settings
  final String locationSource; // 'phone' or 'companion'

  // Telemetry settings
  final bool telemetryEnabled;
  final String? telemetryChannelHash;
  final String? telemetryChannelName;

  /// In-app team name, broadcast in #CAP: on the tracking channel and visible
  /// only to members of it. Null or empty means "use the radio name", which
  /// everyone on the mesh can see anyway.
  final String? teamAlias;

  /// Show only team channels and team members in the lists.
  final bool teamOnlyFilter;

  /// The team-name prompt has been shown once (whether skipped or saved).
  final bool teamAliasPrompted;

  final int telemetryIntervalSeconds; // 30-180s
  final int telemetryMinDistanceMeters; // 50-500m

  // Notification settings
  final bool notificationsEnabled;
  final bool notificationSoundEnabled;
  final bool notificationVibrateEnabled;

  // Map settings
  final String mapProvider; // 'mapnik', 'satellite', etc.
  final bool mapTrackUpMode; // true = track-up, false = north-up
  final double mapZoomLevel; // 10.0-18.0
  final bool mapShowTrackedUserNames;
  final bool mapShowWaypointNames;
  final bool mapShowContactPaths;
  final bool mapShowRepeaters;
  final bool mapShowWaypoints;
  final bool distanceRingsEnabled;
  final String distanceRingInterval; // '500m', '1km', '2km'

  // Connection settings
  final String? lastConnectedDevice;
  final bool autoReconnectEnabled;
  final bool manualDisconnect;
  final String? currentCompanionPublicKey;
  final bool campModeEnabled;
  final bool smartForwardingEnabled;
  final String forwardingAlgorithmMode;

  /// Parts of forwarding V2 that can be switched off for tests.
  final bool v2SlotsEnabled;
  final bool v2TurnsEnabled;
  final bool v2FastDiscoveryEnabled;

  /// Fast discovery belongs to forwarding V2: not used with V1.
  bool get fastDiscoveryInUse =>
      v2FastDiscoveryEnabled &&
      (forwardingAlgorithmMode == ForwardingAlgorithmMode.topology ||
          forwardingAlgorithmMode == ForwardingAlgorithmMode.auto);


  // Background location
  final bool backgroundLocationEnabled;

  // Battery optimization
  final bool batteryOptimizationRequested;

  // Service state
  final bool serviceWasRunning;

  // Android: show over lock screen and keep screen on
  final bool keepScreenOnLock;
  final int contactAutoPurgeDays; // 0 = disabled

  const AppSettings({
    this.appTheme = AppThemeMode.system,
    this.localeCode = AppLanguage.systemDefault,
    this.languageChosen = false,
    this.collapsedSettingsSections = const <String>[],
    this.locationSource = LocationSource.phone,
    this.telemetryEnabled = false,
    this.telemetryChannelHash,
    this.telemetryChannelName,
    this.teamAlias,
    this.teamOnlyFilter = false,
    this.teamAliasPrompted = false,
    this.telemetryIntervalSeconds = 60,
    this.telemetryMinDistanceMeters = 100,
    this.notificationsEnabled = true,
    this.notificationSoundEnabled = true,
    this.notificationVibrateEnabled = true,
    this.mapProvider = 'mapnik',
    this.mapTrackUpMode = false,
    this.mapZoomLevel = 15.0,
    this.mapShowTrackedUserNames = true,
    this.mapShowWaypointNames = true,
    this.mapShowContactPaths = false,
    this.mapShowRepeaters = false,
    this.mapShowWaypoints = true,
    this.distanceRingsEnabled = false,
    this.distanceRingInterval = '500m',
    this.lastConnectedDevice,
    this.autoReconnectEnabled = true,
    this.manualDisconnect = false,
    this.currentCompanionPublicKey,
    this.campModeEnabled = false,
    this.smartForwardingEnabled = true,
    this.forwardingAlgorithmMode = ForwardingAlgorithmMode.forwardingV1,
    this.v2SlotsEnabled = true,
    this.v2TurnsEnabled = true,
    this.v2FastDiscoveryEnabled = true,
    this.backgroundLocationEnabled = false,
    this.batteryOptimizationRequested = false,
    this.serviceWasRunning = false,
    this.keepScreenOnLock = false,
    this.contactAutoPurgeDays = 0,
  });

  AppSettings copyWith({
    String? appTheme,
    String? localeCode,
    bool? languageChosen,
    List<String>? collapsedSettingsSections,
    String? locationSource,
    bool? telemetryEnabled,
    String? telemetryChannelHash,
    bool clearTelemetryChannelHash = false,
    String? telemetryChannelName,
    bool clearTelemetryChannelName = false,
    String? teamAlias,
    bool clearTeamAlias = false,
    bool? teamOnlyFilter,
    bool? teamAliasPrompted,
    int? telemetryIntervalSeconds,
    int? telemetryMinDistanceMeters,
    bool? notificationsEnabled,
    bool? notificationSoundEnabled,
    bool? notificationVibrateEnabled,
    String? mapProvider,
    bool? mapTrackUpMode,
    double? mapZoomLevel,
    bool? mapShowTrackedUserNames,
    bool? mapShowWaypointNames,
    bool? mapShowContactPaths,
    bool? mapShowRepeaters,
    bool? mapShowWaypoints,
    bool? distanceRingsEnabled,
    String? distanceRingInterval,
    String? lastConnectedDevice,
    bool? autoReconnectEnabled,
    bool? manualDisconnect,
    String? currentCompanionPublicKey,
    bool? campModeEnabled,
    bool? smartForwardingEnabled,
    String? forwardingAlgorithmMode,
    bool? v2SlotsEnabled,
    bool? v2TurnsEnabled,
    bool? v2FastDiscoveryEnabled,
    bool? serviceWasRunning,
    bool? backgroundLocationEnabled,
    bool? batteryOptimizationRequested,
    bool? keepScreenOnLock,
    int? contactAutoPurgeDays,
  }) {
    return AppSettings(
      appTheme: appTheme ?? this.appTheme,
      localeCode: localeCode ?? this.localeCode,
      languageChosen: languageChosen ?? this.languageChosen,
      collapsedSettingsSections:
          collapsedSettingsSections ?? this.collapsedSettingsSections,
      locationSource: locationSource ?? this.locationSource,
      telemetryEnabled: telemetryEnabled ?? this.telemetryEnabled,
      telemetryChannelHash: clearTelemetryChannelHash
          ? null
          : (telemetryChannelHash ?? this.telemetryChannelHash),
      telemetryChannelName: clearTelemetryChannelName
          ? null
          : (telemetryChannelName ?? this.telemetryChannelName),
      teamAlias: clearTeamAlias ? null : (teamAlias ?? this.teamAlias),
      teamOnlyFilter: teamOnlyFilter ?? this.teamOnlyFilter,
      teamAliasPrompted: teamAliasPrompted ?? this.teamAliasPrompted,
      telemetryIntervalSeconds:
          telemetryIntervalSeconds ?? this.telemetryIntervalSeconds,
      telemetryMinDistanceMeters:
          telemetryMinDistanceMeters ?? this.telemetryMinDistanceMeters,
      notificationsEnabled: notificationsEnabled ?? this.notificationsEnabled,
      notificationSoundEnabled:
          notificationSoundEnabled ?? this.notificationSoundEnabled,
      notificationVibrateEnabled:
          notificationVibrateEnabled ?? this.notificationVibrateEnabled,
      mapProvider: mapProvider ?? this.mapProvider,
      mapTrackUpMode: mapTrackUpMode ?? this.mapTrackUpMode,
      mapZoomLevel: mapZoomLevel ?? this.mapZoomLevel,
      mapShowTrackedUserNames:
          mapShowTrackedUserNames ?? this.mapShowTrackedUserNames,
      mapShowWaypointNames: mapShowWaypointNames ?? this.mapShowWaypointNames,
      mapShowContactPaths: mapShowContactPaths ?? this.mapShowContactPaths,
      mapShowRepeaters: mapShowRepeaters ?? this.mapShowRepeaters,
      mapShowWaypoints: mapShowWaypoints ?? this.mapShowWaypoints,
      distanceRingsEnabled: distanceRingsEnabled ?? this.distanceRingsEnabled,
      distanceRingInterval: distanceRingInterval ?? this.distanceRingInterval,
      lastConnectedDevice: lastConnectedDevice ?? this.lastConnectedDevice,
      autoReconnectEnabled: autoReconnectEnabled ?? this.autoReconnectEnabled,
      manualDisconnect: manualDisconnect ?? this.manualDisconnect,
      currentCompanionPublicKey:
          currentCompanionPublicKey ?? this.currentCompanionPublicKey,
      campModeEnabled: campModeEnabled ?? this.campModeEnabled,
      smartForwardingEnabled:
          smartForwardingEnabled ?? this.smartForwardingEnabled,
      forwardingAlgorithmMode:
          forwardingAlgorithmMode ?? this.forwardingAlgorithmMode,
      v2SlotsEnabled: v2SlotsEnabled ?? this.v2SlotsEnabled,
      v2TurnsEnabled: v2TurnsEnabled ?? this.v2TurnsEnabled,
      v2FastDiscoveryEnabled:
          v2FastDiscoveryEnabled ?? this.v2FastDiscoveryEnabled,
      backgroundLocationEnabled:
          backgroundLocationEnabled ?? this.backgroundLocationEnabled,
      batteryOptimizationRequested:
          batteryOptimizationRequested ?? this.batteryOptimizationRequested,
      serviceWasRunning: serviceWasRunning ?? this.serviceWasRunning,
      keepScreenOnLock: keepScreenOnLock ?? this.keepScreenOnLock,
      contactAutoPurgeDays: contactAutoPurgeDays ?? this.contactAutoPurgeDays,
    );
  }
}

/// Location source constants
class LocationSource {
  static const String phone = 'phone';
  static const String companion = 'companion';
}

/// Map provider constants
class MapProvider {
  static const String mapnik = 'mapnik'; // OpenStreetMap
  static const String satellite = 'satellite'; // Satellite imagery (legacy)

  // Additional providers (mirrors TEAM map provider options)
  static const String topo = 'topo';
  static const String usgsSat = 'usgs_sat';
  static const String usgsTopo = 'usgs_topo';
  static const String hot = 'hot';
  static const String esriSat = 'esri_sat';
  static const String carto = 'carto';
  static const String noMap = 'no_map';

  // Legacy IDs from earlier Flutter iterations (normalized in UI/service)
  static const String openTopoLegacy = 'opentopo';
  static const String usgsSatelliteLegacy = 'usgs_satellite';
  static const String humanitarianLegacy = 'humanitarian';
  static const String esriSatelliteLegacy = 'esri_satellite';
  static const String cartoVoyagerLegacy = 'carto_voyager';
}

/// Distance ring interval constants
class DistanceRingInterval {
  static const String meters500 = '500m';
  static const String km1 = '1km';
  static const String km2 = '2km';
}

/// App theme mode constants
class AppThemeMode {
  static const String system = 'system';
  static const String light = 'light';
  static const String dark = 'dark';
  static const String nighttime = 'nighttime';

  static const Set<String> values = <String>{system, light, dark, nighttime};
}

class ForwardingAlgorithmMode {
  static const String forwardingV1 = 'forwardingV1';
  static const String topology = 'topology';
  static const String auto = 'auto';

  static const Set<String> values = <String>{
    forwardingV1,
    topology,
    auto,
  };
}
