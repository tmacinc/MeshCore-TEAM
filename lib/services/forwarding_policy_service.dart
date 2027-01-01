// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/database/daos/contacts_dao.dart';
import 'package:meshcore_team/database/daos/channels_dao.dart';
import 'package:meshcore_team/models/app_settings.dart';
import 'package:meshcore_team/models/backup_list.dart';
import 'package:meshcore_team/models/topology_event.dart';
import 'package:meshcore_team/models/topology_message.dart';
import 'package:meshcore_team/database/daos/peers_dao.dart';
import 'package:meshcore_team/models/team_map_visibility.dart';
import 'package:meshcore_team/services/peer_directory.dart';
import 'package:meshcore_team/services/forwarding/forwarding_strategy.dart';
import 'package:meshcore_team/services/forwarding/forwarding_v1_strategy.dart';
import 'package:meshcore_team/services/forwarding/topology_forwarding_strategy.dart';
import 'package:meshcore_team/services/forwarding/forwarding_recorder.dart';
import 'package:meshcore_team/services/forwarding/forwarding_v2.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';
import 'package:meshcore_team/repositories/message_repository.dart';
import 'package:meshcore_team/models/telemetry_event.dart';

/// What a radio repeats at once (null = everyone) and backs up, by the first 6
/// bytes of each key in hex.
typedef AppliedRoles = ({
  int maxHops,
  Set<String>? repeat,
  Map<String, Set<String>> backup,
  String reason
});

class ForwardingPolicyService extends ChangeNotifier {
  static const Duration _periodicInterval = Duration(seconds: 60);
  static const Duration _minPushInterval = Duration(seconds: 20);

  /// Forwarding requires more than 2 group members (i.e. at least 2 other
  /// visible contacts besides yourself) to be useful.
  static const int _minGroupMembersForForwarding = 2;

  final SettingsService _settings;
  final ConnectionViewModel _connectionViewModel;
  final ContactsDao _contactsDao;
  final PeerDirectory _peers;
  final MessageRepository _messageRepository;
  final AppDatabase _database;

  late final ForwardingV1Strategy _v1Strategy;
  late final TopologyForwardingStrategy _topologyStrategy;

  bool _started = false;
  String? _activeCompanionKey;

  Timer? _periodicTimer;
  StreamSubscription<String?>? _companionKeySub;
  StreamSubscription<List<ContactData>>? _contactsSub;
  StreamSubscription<TelemetryEvent>? _telemetrySub;
  StreamSubscription<TopologyEvent>? _topologySub;
  StreamSubscription<List<PeerWithLocation>>? _locationsSub;

  /// Radio keys (upper-case hex) of map-visible peers. Null until locations
  /// and the tracking channel are known.
  Set<String>? _mapVisibleKeys;

  /// Number of peers on the map, including ones whose key isn't known yet.
  int _mapVisibleCount = 0;
  List<PeerWithLocation> _latestLocations = const [];

  List<ContactData> _latestContacts = const [];
  DateTime _lastPolicyPushAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastPolicySignature = '';
  String _lastModeLog = '';

  int? _lastAppliedMaxHops;
  int? get lastAppliedMaxHops => _lastAppliedMaxHops;

  int _lastAppliedPrefixCount = 0;
  int get lastAppliedPrefixCount => _lastAppliedPrefixCount;

  String? _lastAppliedTrigger;
  String? get lastAppliedTrigger => _lastAppliedTrigger;

  String _lastAppliedStrategy = ForwardingAlgorithmMode.forwardingV1;
  String get lastAppliedStrategy => _lastAppliedStrategy;

  DateTime? _lastAppliedAt;
  DateTime? get lastAppliedAt => _lastAppliedAt;

  /// Whether the radio took the last backup list; null if none was sent.
  bool? _backupListAccepted;
  bool? get backupListAccepted => _backupListAccepted;

  String? _lastPolicyError;
  String? get lastPolicyError => _lastPolicyError;

  /// Test override (F-006, set from debug builds' test hooks only): while set,
  /// these values are sent instead of the policy engine's decision, without
  /// the rate limit or the group-size check.
  ForwardingDecision? _debugOverride;
  bool get hasDebugOverride => _debugOverride != null;

  /// The needsForwarding and maxPathObserved values the active strategy wants
  /// broadcast in the next outgoing #TEL packet.
  bool get currentNeedsForwarding => _v1Strategy.currentNeedsForwarding;
  int get currentMaxPathObserved => _v1Strategy.currentMaxPathObserved;

  /// Number of members and the bytes after it for the next outgoing #T:;
  /// null if this phone doesn't send #T: now.
  (int, Uint8List)? get topologyRecord =>
      _lastAppliedStrategy == ForwardingAlgorithmMode.topology
          ? _topologyStrategy.outgoingRecord()
          : null;

  /// Called for each #T: of our own, with the position in it.
  void onTopologySent(double latitude, double longitude) {
    _topologyStrategy.onSent(latitude, longitude);
    final sent = _topologyStrategy.lastSent;
    if (sent == null) return;
    recorder.add('tx', {
      'members': _shorts(sent.$1),
      'direct': _shorts(sent.$2),
      'interval': _settings.settings.telemetryIntervalSeconds,
    });
  }

  /// The Android sender keeps a copy of [topologyRecord]: tell it when that
  /// changes.
  String _lastRecord = '';
  void _notifyIfRecordChanged() {
    final record = topologyRecord;
    final text = record == null ? '' : '${record.$1}:${record.$2}';
    if (text == _lastRecord) return;
    _lastRecord = text;
    notifyListeners();
  }

  bool get isPolicyEngineActive => _shouldRun;
  String get forwardingMode => _currentForwardingMode();
  String get selectedAlgorithmMode =>
      _settings.settings.forwardingAlgorithmMode;
  String get effectiveAlgorithmMode => _resolveStrategy().modeKey;

  /// True when the tracking channel has too few visible members for
  /// forwarding to be useful (≤2 total including yourself).
  bool get insufficientGroupMembers =>
      _mapVisibleCount < _minGroupMembersForForwarding;

  /// Diagnostics recording, off until started.
  final ForwardingRecorder recorder;

  List<V2MemberStatus> get v2Status => _topologyStrategy.status;

  ForwardingDecision? _lastApplied;

  /// What the radio was last told.
  AppliedRoles? get appliedRoles {
    final applied = _lastApplied;
    return applied == null ? null : _roles(applied);
  }

  AppliedRoles _roles(ForwardingDecision d) {
    String hex(Uint8List key) => _upperHex(key).toLowerCase();
    final own = _connectionViewModel.deviceCapabilities?.publicKey;
    final me = own == null ? null : hex(own).substring(0, 12);
    final ids = v2Status.map((m) => m.id).toList();
    final list = d.backup ?? const BackupList([], []);
    // The radio takes 3 bytes of a forwarder's key.
    final forwarders = [
      for (final f in list.forwarders)
        ids.firstWhere((id) => id.startsWith(hex(f)), orElse: () => hex(f)),
    ];
    return (
      maxHops: d.maxHops,
      // Its own key alone stands for nobody.
      repeat: d.prefixes.isEmpty
          ? null
          : {
              for (final p in d.prefixes)
                if (hex(p) != me) hex(p),
            },
      backup: {
        for (final (sender, mask) in list.senders)
          hex(sender): {
            for (var i = 0; i < forwarders.length; i++)
              if (mask >> i & 1 == 1) forwarders[i],
          },
      },
      reason: d.reason,
    );
  }

  Future<void> startRecording({required String appVersion}) async {
    final own = _connectionViewModel.deviceCapabilities?.publicKey;
    await recorder.start(own == null ? 'none' : _short(_upperHex(own)), {
      'app': appVersion,
      'strategy': effectiveAlgorithmMode,
      'interval': _settings.settings.telemetryIntervalSeconds,
    });
  }

  static String _short(String id) => id.substring(0, 4).toLowerCase();
  static List<String> _shorts(Iterable<String> ids) =>
      ids.map(_short).toList()..sort();

  void _recordReceived(String? id, int hops,
      {TopologyMessage? record, bool isTracker = false}) {
    if (!recorder.isRecording) return;
    final status = v2Status.where((m) => m.id == id).firstOrNull;
    recorder.add('rx', {
      'from': id == null ? null : _short(id),
      'hops': hops,
      if (isTracker) 'tracker': true,
      if (record != null) ...{
        'members': record.nodeCount,
        'sum': record.memberChecksum,
        'same': status?.list == V2List.same,
        if (status?.direct != null) 'direct': _shorts(status!.direct!),
        'metres': {
          if (id != null)
            for (final e in _topologyStrategy.metresFrom(id).entries)
              _short(e.key): e.value.round(),
        },
      },
    });
  }

  void _recordApplied(ForwardingDecision d, String trigger, {String? error}) {
    if (!recorder.isRecording) return;
    final roles = _roles(d);
    final repeat = roles.repeat;
    recorder.add('fwd', {
      'strategy': d.strategyMode,
      'max': d.maxHops,
      'repeat': repeat == null ? 'all' : _shorts(repeat),
      'backup': {
        for (final e in roles.backup.entries) _short(e.key): _shorts(e.value),
      },
      if (d.backup != null) 'backupOk': _backupListAccepted,
      'why': d.reason,
      'trigger': trigger,
      if (error != null) 'error': error,
    });
  }

  ForwardingPolicyService({
    required SettingsService settings,
    required ConnectionViewModel connectionViewModel,
    required ContactsDao contactsDao,
    required PeerDirectory peerDirectory,
    required MessageRepository messageRepository,
    required AppDatabase database,
    ForwardingRecorder? recorder,
  })  : recorder = recorder ?? ForwardingRecorder(),
        _settings = settings,
        _connectionViewModel = connectionViewModel,
        _contactsDao = contactsDao,
        _peers = peerDirectory,
        _messageRepository = messageRepository,
        _database = database {
    _v1Strategy = ForwardingV1Strategy(
      onStateChanged: _onStrategyStateChanged,
    );
    _topologyStrategy = TopologyForwardingStrategy(
      ownKey: () => _connectionViewModel.deviceCapabilities?.publicKey,
      interval: () =>
          Duration(seconds: _settings.settings.telemetryIntervalSeconds),
    );
  }

  late ForwardingStrategy _strategyInUse;

  void start() {
    if (_started) return;
    _started = true;
    _strategyInUse = _resolveStrategy();

    _settings.addListener(_onSettingsChanged);
    _connectionViewModel.addListener(_onConnectionChanged);

    _telemetrySub =
        _messageRepository.telemetryStream.listen(_onTelemetryEvent);

    _topologySub = _messageRepository.topologyStream.listen(_onTopologyEvent);

    _locationsSub =
        _database.peersDao.watchPeersWithLocation().listen((locations) {
      _latestLocations = locations;
      _rebuildMapVisibleKeys();
      if (_shouldRun) unawaited(_applyPolicyIfNeeded(trigger: 'locations'));
    });

    _companionKeySub =
        _settings.currentCompanionPublicKeyStream.listen((companionKey) {
      _switchCompanion(companionKey);
    });

    _refreshLifecycle(trigger: 'start');
  }

  void _onTelemetryEvent(TelemetryEvent event) {
    _resolveStrategy().onTelemetry(event);
    final key = event.radioPublicKey;
    _recordReceived(
      key == null ? null : _upperHex(key).substring(0, 12).toLowerCase(),
      event.pathLen,
      isTracker: event.telemetry.isAutonomousDevice,
    );
    _notifyIfRecordChanged();
    if (_shouldRun) {
      unawaited(_applyPolicyIfNeeded(trigger: 'telemetry'));
    }
  }

  void _onTopologyEvent(TopologyEvent event) {
    _resolveStrategy().onTopology(event);
    _recordReceived(event.senderPubKeyHex, event.pathLen,
        record: event.message);
    _notifyIfRecordChanged();
    if (_shouldRun) {
      unawaited(_applyPolicyIfNeeded(trigger: 'topology'));
    }
  }

  void _onStrategyStateChanged() {
    unawaited(_applyPolicyIfNeeded(trigger: 'hold_expired'));
  }

  void _onSettingsChanged() {
    final strategy = _resolveStrategy();
    if (!identical(strategy, _strategyInUse)) {
      // It has heard nothing while the other one was in use.
      _strategyInUse = strategy..reset();
    }
    _rebuildMapVisibleKeys();
    _refreshLifecycle(trigger: 'settings');
  }

  void _rebuildMapVisibleKeys() {
    final trackingHash =
        parseTrackingChannelHash(_settings.settings.telemetryChannelHash);
    if (trackingHash == null) {
      _mapVisibleKeys = null;
      _mapVisibleCount = 0;
      return;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final visible = _latestLocations.where((p) => isVisibleOnTeamMap(
          p.location,
          trackingChannelHash: trackingHash,
          nowMs: nowMs,
        ));

    _mapVisibleCount = visible.length;
    _mapVisibleKeys = {
      for (final p in visible)
        if (p.peer.radioPublicKey != null) _upperHex(p.peer.radioPublicKey!),
    };
  }

  static String _upperHex(List<int> bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();

  void _onConnectionChanged() {
    _refreshLifecycle(trigger: 'connection');
  }

  bool get _firmwareSupportsForwarding {
    final capabilities = _connectionViewModel.deviceCapabilities;
    return capabilities != null &&
        capabilities.isCustomFirmware &&
        capabilities.supportsForwarding;
  }

  bool get _shouldRun {
    final appSettings = _settings.settings;
    if (!_connectionViewModel.isConnected) return false;
    if (!_firmwareSupportsForwarding) return false;
    if (!appSettings.telemetryEnabled) return false;
    // Non-camp: engine always active for custom firmware — no toggle required.
    if (!appSettings.campModeEnabled) return true;
    // Camp: engine active only when the smart forwarding toggle is on.
    return appSettings.smartForwardingEnabled;
  }

  String _currentForwardingMode() {
    final appSettings = _settings.settings;

    if (!_connectionViewModel.isConnected) {
      return 'DISABLED_DISCONNECTED';
    }
    if (!appSettings.telemetryEnabled) {
      return 'DISABLED_TRACKING_OFF';
    }

    final selected = appSettings.forwardingAlgorithmMode;
    final effective = _resolveStrategy().modeKey;

    if (appSettings.campModeEnabled) {
      if (_firmwareSupportsForwarding && appSettings.smartForwardingEnabled) {
        return 'CAMP_POLICY_ENGINE[$selected->$effective]';
      }
      return 'CAMP_DEFAULT_ROUTING';
    }

    // Non-camp
    if (_firmwareSupportsForwarding) {
      return 'POLICY_ENGINE[$selected->$effective]';
    }
    return 'DEFAULT_ROUTING';
  }

  void _logModeIfChanged({required String trigger}) {
    final mode = _currentForwardingMode();
    if (_lastModeLog == mode) return;
    _lastModeLog = mode;
    notifyListeners();
    debugPrint('[ForwardingPolicy] MODE=$mode (trigger=$trigger)');
  }

  void _refreshLifecycle({required String trigger}) {
    _logModeIfChanged(trigger: trigger);

    if (_shouldRun) {
      _startPeriodicIfNeeded();
      unawaited(_applyPolicyIfNeeded(trigger: trigger));
    } else {
      _stopPeriodic();
    }
  }

  void _startPeriodicIfNeeded() {
    if (_periodicTimer != null) return;
    _periodicTimer = Timer.periodic(_periodicInterval, (_) {
      unawaited(_applyPolicyIfNeeded(trigger: 'periodic'));
      _notifyIfRecordChanged();
    });
  }

  void _stopPeriodic() {
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  void _switchCompanion(String? companionKey) {
    if (_activeCompanionKey == companionKey) return;
    _activeCompanionKey = companionKey;

    _contactsSub?.cancel();
    _contactsSub = null;
    _latestContacts = const [];
    _lastPolicySignature = '';
    _lastAppliedMaxHops = null;
    _lastAppliedPrefixCount = 0;
    _lastAppliedTrigger = null;
    _lastAppliedAt = null;
    _lastPolicyError = null;
    _lastApplied = null;
    _lastAppliedStrategy = ForwardingAlgorithmMode.forwardingV1;
    _resolveStrategy().reset();
    notifyListeners();

    if (companionKey == null || companionKey.isEmpty) {
      return;
    }

    _contactsSub =
        _contactsDao.watchContactsByCompanion(companionKey).listen((contacts) {
      _latestContacts = contacts;
      if (_shouldRun) {
        unawaited(_applyPolicyIfNeeded(trigger: 'topology'));
      }
    });
  }

  /// Forces [maxHops] and [forwardList] onto the radio until
  /// [clearDebugOverride] (F-006). Returns whether the radio accepted them.
  Future<bool> setDebugOverride({
    required int maxHops,
    List<Uint8List> forwardList = const [],
  }) async {
    _debugOverride = ForwardingDecision(
      maxHops: maxHops,
      prefixes: forwardList,
      strategyMode: 'debug-override',
      reason: 'test override',
    );
    _lastPolicySignature = '';
    await _applyPolicyIfNeeded(trigger: 'debug-override');
    return _canPushOverride &&
        _lastPolicyError == null &&
        _lastAppliedMaxHops == maxHops &&
        _lastAppliedStrategy == 'debug-override';
  }

  /// Ends the override and lets the policy engine push its own decision now.
  Future<void> clearDebugOverride() async {
    _debugOverride = null;
    _lastPolicySignature = '';
    _lastPolicyPushAt = DateTime.fromMillisecondsSinceEpoch(0);
    await _applyPolicyIfNeeded(trigger: 'debug-override-cleared');
  }

  /// A test override only needs a connected radio that can forward; unlike the
  /// engine, it doesn't depend on location tracking or camp-mode settings.
  bool get _canPushOverride =>
      _connectionViewModel.isConnected && _firmwareSupportsForwarding;

  /// Applies run one at a time: each waits for the one before it to finish,
  /// so the rate limit and the signature check see the last push (B-026).
  Future<void> _applyQueue = Future<void>.value();

  Future<void> _applyPolicyIfNeeded({required String trigger}) {
    final run = _applyQueue.then((_) => _applyPolicyNow(trigger: trigger));
    _applyQueue = run.catchError((Object _) {});
    return run;
  }

  Future<void> _applyPolicyNow({required String trigger}) async {
    final override = _debugOverride;
    if (override == null ? !_shouldRun : !_canPushOverride) return;

    final now = DateTime.now();
    if (override == null) {
      final sinceLastPush = now.difference(_lastPolicyPushAt);
      if (sinceLastPush < _minPushInterval && trigger != 'periodic') {
        return;
      }
    }

    // Forwarding requires more than 2 group members to be useful, so a group
    // too small turns it off on the radio (B-028).
    final decision = override ??
        (insufficientGroupMembers
            ? ForwardingDecision(
                maxHops: 0,
                prefixes: const [],
                strategyMode: _resolveStrategy().modeKey,
                reason: 'group too small',
              )
            : _computeDecision());
    final signature = _buildSignature(decision);

    if (signature == _lastPolicySignature && trigger != 'periodic') {
      return;
    }

    final maxHopsOk = await _connectionViewModel.setMaxHops(decision.maxHops);
    if (!maxHopsOk) {
      _lastPolicyError = 'Failed to set max hops';
      _recordApplied(decision, trigger, error: _lastPolicyError);
      notifyListeners();
      debugPrint('[ForwardingPolicy] ❌ Failed to set max hops');
      return;
    }

    // Before the forward list: a sender moving from that list to this one is
    // then never on neither. Firmware without backups refuses it; forwarders
    // work all the same.
    final backup = decision.backup;
    if (backup != null) {
      _backupListAccepted = await _connectionViewModel.setBackupList(backup);
    }

    final forwardListOk =
        await _connectionViewModel.setForwardList(decision.prefixes);
    if (!forwardListOk) {
      _lastPolicyError = 'Failed to set forward list';
      _recordApplied(decision, trigger, error: _lastPolicyError);
      notifyListeners();
      debugPrint('[ForwardingPolicy] ❌ Failed to set forward list');
      return;
    }

    _lastPolicyPushAt = now;
    _lastPolicySignature = signature;
    _lastAppliedMaxHops = decision.maxHops;
    _lastAppliedPrefixCount = decision.prefixes.length;
    _lastAppliedTrigger = trigger;
    _lastAppliedStrategy = decision.strategyMode;
    _lastAppliedAt = now;
    _lastApplied = decision;
    _lastPolicyError = null;
    _recordApplied(decision, trigger);
    notifyListeners();

    debugPrint(
      '[ForwardingPolicy] ✅ Applied policy: mode=${_currentForwardingMode()}, strategy=${decision.strategyMode}, reason=${decision.reason}, maxHops=${decision.maxHops}, prefixes=${decision.prefixes.length}, trigger=$trigger',
    );
  }

  ForwardingDecision _computeDecision() {
    final strategy = _resolveStrategy();
    final candidates = _mapVisibleContacts();
    return strategy.compute(ForwardingStrategyInput(
      contacts: candidates,
      peers: _peers,
    ));
  }

  /// Returns the map-visible subset of [_latestContacts].
  /// Falls back to the full list if display states haven't loaded yet.
  List<ContactData> _mapVisibleContacts() {
    final keys = _mapVisibleKeys;
    if (keys == null || keys.isEmpty) return const [];
    return _latestContacts.where((c) {
      return keys.contains(_upperHex(c.publicKey));
    }).toList(growable: false);
  }

  ForwardingStrategy _resolveStrategy() {
    final mode = _settings.settings.forwardingAlgorithmMode;

    switch (mode) {
      case ForwardingAlgorithmMode.topology:
        return _topologyStrategy;
      case ForwardingAlgorithmMode.auto:
        return _topologyStrategy;
      case ForwardingAlgorithmMode.forwardingV1:
      default:
        return _v1Strategy;
    }
  }

  String _buildSignature(ForwardingDecision decision) {
    final prefixHex = decision.prefixes
        .map((prefix) => prefix
            .map((value) => value.toRadixString(16).padLeft(2, '0'))
            .join())
        .join(',');
    final backup = decision.backup;
    final backups = backup == null
        ? ''
        : '|${backup.forwarders}|${backup.senders}';
    return '${decision.strategyMode}|${decision.maxHops}|$prefixHex$backups';
  }

  @override
  void dispose() {
    _stopPeriodic();
    _contactsSub?.cancel();
    _companionKeySub?.cancel();
    _telemetrySub?.cancel();
    _topologySub?.cancel();
    _locationsSub?.cancel();
    _resolveStrategy().reset();

    if (_started) {
      _settings.removeListener(_onSettingsChanged);
      _connectionViewModel.removeListener(_onConnectionChanged);
    }

    super.dispose();
  }
}
