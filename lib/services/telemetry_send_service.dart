// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:meshcore_team/ble/ble_service.dart';
import 'package:meshcore_team/database/daos/channels_dao.dart';
import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/models/channel.dart' show ChannelDataKind;
import 'package:meshcore_team/models/telemetry_message.dart';
import 'package:meshcore_team/models/topology_message.dart';
import 'package:meshcore_team/services/phone_battery_service.dart';
import 'package:meshcore_team/models/app_settings.dart';
import 'package:meshcore_team/services/forwarding/cap_slots.dart';
import 'package:meshcore_team/services/companion_location_service.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/services/forwarding_policy_service.dart';
import 'package:meshcore_team/utils/location_settings.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';

/// Sends TEAM-compatible telemetry based on user settings.
///
/// The telemetry format is determined by the active forwarding strategy:
/// - `forwardingV1` → `#TEL:` (base64 payload, no topology bitmap)
/// - `topology`     → `#T:`   (raw binary payload with neighbor bitmap)
///
/// Mirrors Android TEAM's OR logic:
/// - TIME trigger: periodic send every N seconds (even if stationary)
/// - DISTANCE trigger: immediate send when moved >= threshold
///
/// Includes a 15s minimum send interval rate limiter to avoid GPS jitter.
///
/// Position follows [CompanionLocationService]: the companion's fix while it
/// has a fresh one, otherwise the phone. In companion mode phone GPS is only
/// switched on while the companion has no fix.
class TelemetrySendService extends ChangeNotifier {
  static const Duration _minSendInterval = Duration(seconds: 15);
  static const Duration _phoneBatteryCacheTtl = Duration(seconds: 60);
  static const MethodChannel _nativeTelemetryChannel =
      MethodChannel('com.meshcore.team/mesh_ble');

  final SettingsService _settings;
  final BleService _bleService;
  final ChannelsDao _channelsDao;
  final ConnectionViewModel _connectionViewModel;
  final CompanionLocationService _companionLocation;
  final PhoneBatteryService _phoneBatteryService;
  final ForwardingPolicyService? _forwardingPolicy;

  StreamSubscription<Position>? _positionSub;
  StreamSubscription<(double, double)>? _nativeSentSub;
  Timer? _periodicTimer;
  final Random _random = Random();

  double? _phoneLatitude;
  double? _phoneLongitude;

  /// Android: whether the native sender currently holds a companion position
  /// we gave it, so the clear is only sent once per fallback.
  bool _nativeHasCompanionLocation = false;

  int? _lastCompanionBatteryMv;
  int? _lastPhoneBatteryMv;
  DateTime? _lastPhoneBatteryReadAt;

  DateTime _lastSendTime = DateTime.fromMillisecondsSinceEpoch(0);
  (double, double)? _lastSentLocation;

  int _telemetryIntervalSeconds = 60;

  bool _started = false;
  bool _syncWasComplete = false;
  bool _radioWasTracker = false;

  TelemetrySendService({
    required SettingsService settings,
    required BleService bleService,
    required ChannelsDao channelsDao,
    required ConnectionViewModel connectionViewModel,
    required CompanionLocationService companionLocation,
    PhoneBatteryService? phoneBatteryService,
    ForwardingPolicyService? forwardingPolicy,
  })  : _settings = settings,
        _bleService = bleService,
        _channelsDao = channelsDao,
        _connectionViewModel = connectionViewModel,
        _companionLocation = companionLocation,
        _phoneBatteryService = phoneBatteryService ?? PhoneBatteryService(),
        _forwardingPolicy = forwardingPolicy;

  void start() {
    if (_started) return;
    _started = true;

    _settings.addListener(_onSettingsChanged);
    _bleService.addListener(_onConnectionChanged);
    _connectionViewModel.addListener(_onBatteryChanged);
    _companionLocation.addListener(_onCompanionLocationChanged);
    _forwardingPolicy?.addListener(_onForwardingPolicyChanged);
    if (!kIsWeb && Platform.isAndroid) {
      _nativeSentSub = _bleService.nativeTopologySent.listen(
          (at) => _forwardingPolicy?.onTopologySent(at.$1, at.$2));
    }

    _watchTrackingChannel();
    _applyConfigAndMaybeStart();
  }

  void _onSettingsChanged() {
    _watchTrackingChannel();
    _applyConfigAndMaybeStart();
  }

  StreamSubscription<ChannelData?>? _trackingChannelSub;
  String? _watchedChannelHash;
  bool? _trackingChannelOnRadio;

  /// Sending is skipped while the tracking channel isn't on the radio. When
  /// it is added (or lost), nothing about the settings or connection changes,
  /// so without this the sender only noticed at some later, unrelated event.
  void _watchTrackingChannel() {
    final hashHex = _settings.settings.telemetryChannelHash;
    if (hashHex == _watchedChannelHash) return;
    _watchedChannelHash = hashHex;
    _trackingChannelSub?.cancel();
    _trackingChannelSub = null;
    _trackingChannelOnRadio = null;

    final hash = hashHex == null ? null : _tryParseChannelHash(hashHex);
    if (hash == null) return;
    _trackingChannelSub = _channelsDao.watchChannel(hash).listen((channel) {
      final onRadio = channel?.isOnRadio;
      final changed =
          _trackingChannelOnRadio != null && onRadio != _trackingChannelOnRadio;
      _trackingChannelOnRadio = onRadio;
      if (changed) {
        debugPrint(
            '[TelemetrySend] 🔄 Tracking channel is ${onRadio == true ? 'now' : 'no longer'} on the radio');
        _applyConfigAndMaybeStart();
      }
    });
  }

  void _onConnectionChanged() {
    _applyConfigAndMaybeStart();
  }

  /// The CAP slot to send in, or null for the plain interval.
  SlotSchedule? get _slotSchedule {
    final slot = _forwardingPolicy?.slot;
    return slot == null ? null : SlotSchedule(slot, _intervalSetting);
  }

  int get _intervalSetting =>
      _forwardingPolicy?.intervalSeconds ??
      _settings.settings.telemetryIntervalSeconds;

  /// Slot the timer is set for, the middle of its next turn, and the timer for
  /// an update because of distance, which waits for a free slot.
  int? _timerSlot;
  int _slotTurnMs = 0;
  Timer? _distanceTimer;

  void _onForwardingPolicyChanged() {
    if (_periodicTimer != null && _forwardingPolicy?.slot != _timerSlot) {
      _restartPeriodicTimer();
    }
    // Push updated strategy / topology bitmap to the Android native sender.
    if (!kIsWeb && Platform.isAndroid) {
      _applyConfigAndMaybeStart();
    }
  }

  void _onBatteryChanged() {
    // The connected radio turning into a tracker (or back) starts or stops us.
    if (_radioIsTracker != _radioWasTracker) {
      _radioWasTracker = _radioIsTracker;
      _applyConfigAndMaybeStart();
    }

    // Re-apply config when sync first completes — channel lookup may have
    // failed at connect time because channels weren't synced yet.
    final syncNowComplete = _connectionViewModel.syncStatus.isComplete;
    if (syncNowComplete && !_syncWasComplete) {
      _syncWasComplete = true;
      _applyConfigAndMaybeStart();
    } else if (!syncNowComplete) {
      _syncWasComplete = false;
    }

    final voltage = _connectionViewModel.companionBatteryVoltage;
    if (voltage != null) {
      final mv = (voltage * 1000).round();
      if (_lastCompanionBatteryMv != mv) {
        _lastCompanionBatteryMv = mv;

        // On Android, push updated battery to the native telemetry sender.
        if (!kIsWeb && Platform.isAndroid) {
          _applyConfigAndMaybeStart();
        }
      }
    }
  }

  /// Runs on every companion position update and on every companion ↔ phone
  /// switch.
  void _onCompanionLocationChanged() {
    if (!kIsWeb && Platform.isAndroid) {
      _syncCompanionLocationToNative();
      return;
    }

    // iOS/other: the Dart sender reads the companion position at send time.
    _updatePhoneStream();
    final lat = _companionLocation.latitude;
    final lon = _companionLocation.longitude;
    if (lat != null && lon != null) {
      _maybeSendForDistance(lat, lon, source: 'companion');
    }
  }

  /// Keeps the Android native sender's companion position in step with
  /// [CompanionLocationService].
  ///
  /// While the companion is in use, pushes on every update (even when the
  /// coordinates haven't changed) so the native timestamp stays fresh. When
  /// it isn't, clears the native copy so native switches to the phone
  /// straight away instead of waiting for the companion copy to age out.
  void _syncCompanionLocationToNative() {
    final lat = _companionLocation.latitude;
    final lon = _companionLocation.longitude;

    if (lat != null && lon != null) {
      _nativeHasCompanionLocation = true;
      unawaited(
          _nativeTelemetryChannel.invokeMethod('updateCompanionLocation', {
        'latitude': lat,
        'longitude': lon,
      }).catchError((Object e) {
        debugPrint('[TelemetrySend] ⚠️ updateCompanionLocation failed: $e');
      }));
      return;
    }

    if (!_nativeHasCompanionLocation) return;
    _nativeHasCompanionLocation = false;
    unawaited(_nativeTelemetryChannel
        .invokeMethod('clearCompanionLocation')
        .catchError((Object e) {
      debugPrint('[TelemetrySend] ⚠️ clearCompanionLocation failed: $e');
    }));
  }

  bool get _isEnabledInSettings {
    final s = _settings.settings;
    return s.telemetryEnabled && (s.telemetryChannelHash?.isNotEmpty ?? false);
  }

  /// A radio with autonomous mode on is a tracker with its own identity: the
  /// phone sends nothing of its own through it (F-002).
  bool get _radioIsTracker =>
      _connectionViewModel.currentAutonomousEnabled == true;

  void _applyConfigAndMaybeStart() {
    unawaited(_applyConfigAndMaybeStartAsync());
  }

  Future<void> _applyConfigAndMaybeStartAsync() async {
    final intervalChanged =
        _telemetryIntervalSeconds != _intervalSetting;
    _telemetryIntervalSeconds = _intervalSetting;

    // Android: delegate telemetry to the native foreground service so it
    // survives screen-off / Doze.  The Dart timer is only used on iOS.
    if (!kIsWeb && Platform.isAndroid) {
      await _applyAndroidNativeTelemetryConfig();
      _stopInternal();
      return;
    }

    // --- iOS / other: Dart-side telemetry sender ---

    if (!_isEnabledInSettings || !_bleService.isConnected || _radioIsTracker) {
      _stopInternal();
      return;
    }

    // Not yet running — start up. A location-source change needs no restart:
    // the phone stream runs in both modes and the source is chosen per send.
    final isRunning = _positionSub != null || _periodicTimer != null;
    if (!isRunning) {
      _startInternal();
      return;
    }

    if (intervalChanged || _forwardingPolicy?.slot != _timerSlot) {
      debugPrint(
          '[TelemetrySend] ⏱️ Interval or slot changed; restarting periodic timer');
      _restartPeriodicTimer();
    }
  }

  /// Configure the Android native foreground service telemetry sender.
  /// When telemetry is disabled or disconnected, tells the native side to stop.
  Future<void> _applyAndroidNativeTelemetryConfig() async {
    if (!_isEnabledInSettings || !_bleService.isConnected || _radioIsTracker) {
      try {
        await _nativeTelemetryChannel.invokeMethod('stopNativeTelemetry');
      } catch (e) {
        debugPrint('[TelemetrySend] ⚠️ stopNativeTelemetry failed: $e');
      }
      return;
    }

    final channelHashHex = _settings.settings.telemetryChannelHash;
    if (channelHashHex == null || channelHashHex.isEmpty) {
      return;
    }

    final channelHash = _tryParseChannelHash(channelHashHex);
    if (channelHash == null) {
      debugPrint('[TelemetrySend] ❌ Invalid channel hash: $channelHashHex');
      return;
    }

    final channel = await _channelsDao.getChannelByHash(channelHash);
    if (channel == null) {
      debugPrint(
          '[TelemetrySend] ❌ Channel not found for hash: $channelHashHex');
      return;
    }
    if (!channel.canBeTrackingChannel) {
      await _rejectIneligibleChannel(channel);
      return;
    }
    if (!channel.isOnRadio) {
      // Kept on the phone but not in a radio slot: there is no slot to send
      // on. Tracking resumes once the channel is added to the radio.
      debugPrint(
          '[TelemetrySend] ⏭️ "${channel.name}" is not on this radio; not sending');
      try {
        await _nativeTelemetryChannel.invokeMethod('stopNativeTelemetry');
      } catch (e) {
        debugPrint('[TelemetrySend] ⚠️ stopNativeTelemetry failed: $e');
      }
      return;
    }

    // Resolve topology data for current forwarding strategy.
    final record = _forwardingPolicy?.topologyRecord;
    final strategyMode = record != null
        ? ForwardingAlgorithmMode.topology
        : ForwardingAlgorithmMode.forwardingV1;

    try {
      await _nativeTelemetryChannel.invokeMethod('configureNativeTelemetry', {
        'enabled': true,
        'channelIndex': channel.channelIndex,
        'intervalSeconds': _intervalSetting,
        'minDistanceMeters': _settings.settings.telemetryMinDistanceMeters,
        'companionBatteryMilliVolts': _lastCompanionBatteryMv,
        'needsForwarding': _forwardingPolicy?.currentNeedsForwarding ?? false,
        'maxPathObserved': _forwardingPolicy?.currentMaxPathObserved ?? 0,
        'locationSource': _settings.settings.locationSource,
        'strategyMode': strategyMode,
        'neighborBitmap': record?.$2,
        'nodeCount': record?.$1 ?? 0,
        'slot': _forwardingPolicy?.slot,
        'takenSlots': _forwardingPolicy?.slot == null
            ? null
            : Int32List.fromList(_forwardingPolicy!.takenSlots.toList()),
      });
      debugPrint('[TelemetrySend] ✅ Native telemetry configured '
          '(channelIndex=${channel.channelIndex}, strategy=$strategyMode)');
    } catch (e) {
      debugPrint('[TelemetrySend] ❌ configureNativeTelemetry failed: $e');
    }
  }

  Future<void> _startInternal() async {
    debugPrint('[TelemetrySend] ▶️ Starting telemetry sender'
        ' (locationSource=${_settings.settings.locationSource})');

    _restartPeriodicTimer();
    _updatePhoneStream();
  }

  /// Phone GPS runs only while it is needed: always with location source =
  /// phone, and with source = companion only while the companion has no fresh
  /// fix (the fallback).
  void _updatePhoneStream() {
    final senderRunning = _periodicTimer != null;
    if (senderRunning && !_companionLocation.usingCompanion) {
      _startPhoneStream();
    } else {
      _stopPhoneStream();
    }
  }

  void _startPhoneStream() {
    if (_positionSub != null) return;
    if (!Platform.isAndroid && !Platform.isIOS) return;

    debugPrint('[TelemetrySend] 📍 Phone GPS on');
    final locationSettings = buildAppLocationSettings(distanceFilter: 5);
    _positionSub =
        Geolocator.getPositionStream(locationSettings: locationSettings)
            .listen(_handlePosition, onError: (Object error) {
      debugPrint('[TelemetrySend] ⚠️ Location stream error: $error');
    });
    unawaited(_seedCurrentPosition());
  }

  void _stopPhoneStream() {
    if (_positionSub == null) return;

    debugPrint('[TelemetrySend] 📍 Phone GPS off');
    _positionSub?.cancel();
    _positionSub = null;
    // Would be stale by the time the next fallback needs it.
    _phoneLatitude = null;
    _phoneLongitude = null;
  }

  /// The position to send right now: the companion's while it has a fresh
  /// fix, otherwise the phone's.
  (double, double, String)? _currentLocation() {
    final companionLat = _companionLocation.latitude;
    final companionLon = _companionLocation.longitude;
    if (companionLat != null && companionLon != null) {
      return (companionLat, companionLon, 'companion');
    }

    final phoneLat = _phoneLatitude;
    final phoneLon = _phoneLongitude;
    if (phoneLat != null && phoneLon != null) {
      return (phoneLat, phoneLon, 'phone');
    }
    return null;
  }

  Future<void> _seedCurrentPosition() async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      final position = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 10),
      );
      _handlePosition(position);
    } catch (e) {
      debugPrint('[TelemetrySend] ⚠️ Failed to seed current location: $e');
    }
  }

  void _restartPeriodicTimer() {
    final schedule = _slotSchedule;
    if (schedule != null) {
      final now = DateTime.now().millisecondsSinceEpoch;
      // After a turn the next one follows; a new slot starts from the last
      // update.
      _slotTurnMs = schedule.slot == _timerSlot && _periodicTimer != null
          ? schedule.next(now, _slotTurnMs)
          : schedule.first(now,
              _lastSentLocation == null ? now : _lastSendTime.millisecondsSinceEpoch);
      _timerSlot = schedule.slot;
      _periodicTimer?.cancel();
      _periodicTimer = Timer(_untilSlot(_slotTurnMs), _handlePeriodicTimer);
      return;
    }
    _timerSlot = null;
    _periodicTimer?.cancel();
    _periodicTimer = Timer(
      Duration(seconds: _telemetryIntervalSeconds),
      _handlePeriodicTimer,
    );
  }

  Duration _untilSlot(int middleMs) => Duration(
      milliseconds: middleMs -
          DateTime.now().millisecondsSinceEpoch +
          _random.nextInt(2 * SlotSchedule.jitterMs + 1) -
          SlotSchedule.jitterMs);

  Future<void> _handlePeriodicTimer() async {
    // Re-schedule first, to emulate a loop even if send takes time.
    _restartPeriodicTimer();

    final location = _currentLocation();
    if (location == null) {
      debugPrint('[TelemetrySend] ⚠️ No location for periodic send');
      return;
    }

    debugPrint(
        '[TelemetrySend] 📡 PERIODIC send (TIME trigger, source=${location.$3})');
    await _trySendTelemetry(
      latitude: location.$1,
      longitude: location.$2,
      reason: 'PERIODIC',
      resetPeriodicTimer: false,
    );
  }

  void _handlePosition(Position position) {
    // A seed that resolves after the stream was stopped is no longer wanted.
    if (_positionSub == null) return;

    _phoneLatitude = position.latitude;
    _phoneLongitude = position.longitude;
    _maybeSendForDistance(position.latitude, position.longitude,
        source: 'phone');
  }

  void _maybeSendForDistance(double latitude, double longitude,
      {required String source}) {
    final minDistanceMeters = _settings.settings.telemetryMinDistanceMeters;
    if (minDistanceMeters <= 0) return;

    final lastSent = _lastSentLocation;
    if (lastSent == null) return;

    final distance = Geolocator.distanceBetween(
      lastSent.$1,
      lastSent.$2,
      latitude,
      longitude,
    );

    if (distance >= minDistanceMeters) {
      final schedule = _slotSchedule;
      if (schedule != null && source != _freeSlot) {
        _waitForFreeSlot(schedule);
        return;
      }
      debugPrint(
          '[TelemetrySend] 📍 DISTANCE trigger ($source): moved ${distance.toInt()}m (threshold: ${minDistanceMeters}m)');
      unawaited(_trySendTelemetry(
        latitude: latitude,
        longitude: longitude,
        reason: 'DISTANCE',
        resetPeriodicTimer: schedule == null,
      ));
    }
  }

  static const String _freeSlot = 'free slot';

  void _waitForFreeSlot(SlotSchedule schedule) {
    if (_distanceTimer != null || _periodicTimer == null) return;
    final turn = schedule.nextFree(DateTime.now().millisecondsSinceEpoch,
        _forwardingPolicy!.takenSlots);
    if (turn == null) return;
    _distanceTimer = Timer(_untilSlot(turn), () {
      _distanceTimer = null;
      // The regular update may have covered it in the meantime.
      final at = _currentLocation();
      if (at != null) _maybeSendForDistance(at.$1, at.$2, source: _freeSlot);
    });
  }

  Future<int?> _getPhoneBatteryMvCached() async {
    final lastAt = _lastPhoneBatteryReadAt;
    final cached = _lastPhoneBatteryMv;
    if (lastAt != null && cached != null) {
      if (DateTime.now().difference(lastAt) <= _phoneBatteryCacheTtl) {
        return cached;
      }
    }

    try {
      final mv = await _phoneBatteryService.getEstimatedBatteryMilliVolts();
      _lastPhoneBatteryMv = mv;
      _lastPhoneBatteryReadAt = DateTime.now();
      return mv;
    } catch (_) {
      return cached;
    }
  }

  Future<void> _trySendTelemetry({
    required double latitude,
    required double longitude,
    required String reason,
    required bool resetPeriodicTimer,
  }) async {
    if (!_isEnabledInSettings) return;
    if (!_bleService.isConnected) return;
    if (_radioIsTracker) return;

    final now = DateTime.now();
    final sinceLast = now.difference(_lastSendTime);
    if (sinceLast < _minSendInterval) {
      debugPrint(
          '[TelemetrySend] ⏳ Rate-limited (${_minSendInterval.inSeconds}s): ${(_minSendInterval - sinceLast).inSeconds}s remaining');
      return;
    }

    final channelHashHex = _settings.settings.telemetryChannelHash;
    if (channelHashHex == null || channelHashHex.isEmpty) return;

    final channelHash = _tryParseChannelHash(channelHashHex);
    if (channelHash == null) {
      debugPrint('[TelemetrySend] ❌ Invalid channel hash: $channelHashHex');
      return;
    }

    final channel = await _channelsDao.getChannelByHash(channelHash);
    if (channel == null) {
      debugPrint(
          '[TelemetrySend] ❌ Channel not found for hash: $channelHashHex');
      return;
    }
    if (!channel.canBeTrackingChannel) {
      await _rejectIneligibleChannel(channel);
      return;
    }
    if (!channel.isOnRadio) {
      // Kept on the phone but not in a radio slot: there is no slot to send
      // on. Tracking resumes once the channel is added to the radio.
      debugPrint(
          '[TelemetrySend] ⏭️ "${channel.name}" is not on this radio; not sending');
      return;
    }

    final phoneBatteryMv = await _getPhoneBatteryMvCached();

    // Choose telemetry format based on the active forwarding strategy.
    final record = _forwardingPolicy?.topologyRecord;

    final String message;
    if (record != null) {
      message = TopologyMessage.createBinary(
        latitude: latitude,
        longitude: longitude,
        companionBatteryMilliVolts: _lastCompanionBatteryMv,
        phoneBatteryMilliVolts: phoneBatteryMv,
        neighborBitmap: record.$2,
        nodeCount: record.$1,
      );
    } else {
      message = TelemetryMessage.createBinary(
        latitude: latitude,
        longitude: longitude,
        companionBatteryMilliVolts: _lastCompanionBatteryMv,
        phoneBatteryMilliVolts: phoneBatteryMv,
        needsForwarding: _forwardingPolicy?.currentNeedsForwarding ?? false,
        maxPathObserved: _forwardingPolicy?.currentMaxPathObserved ?? 0,
      );
    }

    final ok =
        await _bleService.sendChannelMessage(channel.channelIndex, message);
    if (!ok) {
      debugPrint('[TelemetrySend] ❌ Send failed ($reason)');
      return;
    }

    _lastSendTime = now;
    _lastSentLocation = (latitude, longitude);
    if (record != null) _forwardingPolicy?.onTopologySent(latitude, longitude);

    if (resetPeriodicTimer) {
      _restartPeriodicTimer();
    }

    debugPrint(
        '[TelemetrySend] ✅ Sent ($reason) on channelIndex=${channel.channelIndex}');
  }

  /// Tracking must never broadcast on a channel anyone can join. Clearing the
  /// setting stops sending and shows "none" in the picker, so a tracking
  /// channel saved before this check existed gets reset rather than used.
  Future<void> _rejectIneligibleChannel(ChannelData channel) async {
    debugPrint(
        '[TelemetrySend] 🚫 "${channel.name}" is public or hashtag - clearing tracking channel');
    await _settings.setTelemetryChannelHash(null);
  }

  int? _tryParseChannelHash(String hashHex) {
    final cleaned = hashHex.trim().toLowerCase().replaceFirst('0x', '');
    if (cleaned.isEmpty) return null;

    final isHex = RegExp(r'^[0-9a-f]+$').hasMatch(cleaned);
    if (!isHex) return null;

    try {
      return int.parse(cleaned, radix: 16);
    } catch (_) {
      return null;
    }
  }

  void _stopInternal() {
    if (_positionSub == null && _periodicTimer == null) return;

    debugPrint('[TelemetrySend] ⏹️ Stopping telemetry sender');
    _positionSub?.cancel();
    _positionSub = null;

    _periodicTimer?.cancel();
    _periodicTimer = null;
    _distanceTimer?.cancel();
    _distanceTimer = null;

    // Keep last cached location/battery; Android TEAM keeps cached values.
  }

  @override
  void dispose() {
    _stopInternal();
    _trackingChannelSub?.cancel();
    _nativeSentSub?.cancel();

    if (_started) {
      _settings.removeListener(_onSettingsChanged);
      _bleService.removeListener(_onConnectionChanged);
      _connectionViewModel.removeListener(_onBatteryChanged);
      _companionLocation.removeListener(_onCompanionLocationChanged);
      _forwardingPolicy?.removeListener(_onForwardingPolicyChanged);
    }

    super.dispose();
  }
}
