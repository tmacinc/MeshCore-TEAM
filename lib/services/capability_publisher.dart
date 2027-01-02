// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:meshcore_team/ble/ble_service.dart';
import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/database/daos/channels_dao.dart';
import 'package:meshcore_team/database/daos/contacts_dao.dart';
import 'package:meshcore_team/models/capability_message.dart';
import 'package:meshcore_team/models/channel.dart' show ChannelDataKind;
import 'package:meshcore_team/models/team_map_visibility.dart';
import 'package:meshcore_team/repositories/message_repository.dart';
import 'package:meshcore_team/services/app_identity_service.dart';
import 'package:meshcore_team/services/forwarding_policy_service.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';

/// Publishes `#CAP:` capability advertisements on the telemetry channel.
///
/// Publish triggers:
/// - **Post-discovery**: +2 min after a new/updated contact appears in the
///   contact list, detected by watching the DB (same mechanism as
///   [ForwardingPolicyService]). All devices see the same advert events so
///   all independently schedule and publish.
/// - **Change**: +20 s debounce after anything the message carries changes:
///   the alias, the radio name, the flags, the tracking channel, or the
///   connection itself. Unrelated notifications don't restart the wait.
/// - **Slot**: at once when this phone's CAP slot changes (forwarding V2).
/// - **Periodic**: hourly with jitter, so state can't go stale and members
///   who joined between events still learn our alias.
/// - **Request**: another member asked us to identify ourselves.
///
/// With fast discovery (forwarding V2), one advert goes out shortly after
/// connecting, so that it is already there when the first `#CAP:` names us.
///
/// Also answers `#CAP:R:` advert requests aimed at this radio.
class CapabilityPublisher {
  static const Duration _discoveryDelay = Duration(minutes: 2);
  static const Duration _changeDelay = Duration(seconds: 20);
  static const Duration _slotSpread = Duration(seconds: 10);
  static const Duration _periodicInterval = Duration(minutes: 60);
  static const Duration _periodicJitter = Duration(minutes: 5);

  /// Longest wait before the advert of fast discovery.
  static const Duration _firstAdvertSpread = Duration(seconds: 5);

  /// Spread on replies to an advert request. Everyone who can't resolve a
  /// sender hears the same packet at the same instant, so an immediate reply
  /// from each of them would collide.
  static const Duration _respondJitter = Duration(seconds: 3);

  /// Requests arriving inside this window share one reply.
  static const Duration _respondMergeWindow = Duration(seconds: 10);

  final SettingsService _settings;
  final ConnectionViewModel _connectionViewModel;
  final BleService _bleService;
  final ContactsDao _contactsDao;
  final ChannelsDao _channelsDao;
  final MessageRepository _messageRepository;
  final AppIdentityService _appIdentity;
  final ForwardingPolicyService? forwardingPolicy;

  final Random _random = Random();

  bool _started = false;
  String? _activeCompanionKey;

  StreamSubscription<String?>? _companionKeySub;
  StreamSubscription<List<ContactData>>? _contactsSub;

  final Set<String> _knownContactHashes = {};

  Timer? _discoveryTimer;
  Timer? _changeTimer;
  Timer? _periodicTimer;
  Timer? _respondTimer;
  Timer? _firstAdvertTimer;

  /// Radio and tracking channel already advertised for since the app started,
  /// so that a reconnect doesn't advertise again.
  final Set<String> _advertisedFor = {};
  DateTime? _lastRespondedAt;
  StreamSubscription<CapabilityRequest>? _requestSub;

  // Everything that goes out in a #CAP:, to suppress no-op publishes.
  String? _lastPublishedSignature;

  CapabilityPublisher({
    required SettingsService settings,
    required ConnectionViewModel connectionViewModel,
    required BleService bleService,
    required ContactsDao contactsDao,
    required ChannelsDao channelsDao,
    required MessageRepository messageRepository,
    required AppIdentityService appIdentity,
    this.forwardingPolicy,
  })  : _settings = settings,
        _connectionViewModel = connectionViewModel,
        _bleService = bleService,
        _contactsDao = contactsDao,
        _channelsDao = channelsDao,
        _messageRepository = messageRepository,
        _appIdentity = appIdentity;

  void start() {
    if (_started) return;
    _started = true;

    _settings.addListener(_onSettingsOrCapabilityChanged);
    _connectionViewModel.addListener(_onSettingsOrCapabilityChanged);
    forwardingPolicy?.addListener(_onForwardingChanged);

    _companionKeySub =
        _settings.currentCompanionPublicKeyStream.listen(_switchCompanion);

    _requestSub = _messageRepository.capabilityRequestStream
        .listen(_onCapabilityRequest);

    _watchTrackingChannel();

    _schedulePeriodicPublish();
  }

  void dispose() {
    _discoveryTimer?.cancel();
    _changeTimer?.cancel();
    _periodicTimer?.cancel();
    _respondTimer?.cancel();
    _firstAdvertTimer?.cancel();
    _contactsSub?.cancel();
    _companionKeySub?.cancel();
    _requestSub?.cancel();
    _trackingChannelSub?.cancel();

    if (_started) {
      _settings.removeListener(_onSettingsOrCapabilityChanged);
      _connectionViewModel.removeListener(_onSettingsOrCapabilityChanged);
      forwardingPolicy?.removeListener(_onForwardingChanged);
    }
  }

  // --- Listeners ---

  /// What goes into a #CAP:, as last scheduled for. Both listeners fire for
  /// much more than CAP cares about (battery reports, sync progress, any
  /// setting); restarting the debounce on each of those starved it, so a
  /// name change could wait indefinitely. Only a change to this schedules.
  String? _scheduledInputs;

  void _onSettingsOrCapabilityChanged() {
    _watchTrackingChannel();
    final inputs = _capabilityInputs();
    if (inputs == _scheduledInputs) return;
    _scheduledInputs = inputs;
    _scheduleChangePublish();
  }

  /// The CAP slot last announced. A new one goes out at once: the others go by
  /// it to keep out of each other's way.
  int? _announcedSlot;

  void _onForwardingChanged() {
    final slot = forwardingPolicy?.slot;
    if (slot != null && _announcedSlot != null && slot != _announcedSlot) {
      _announcedSlot = slot;
      unawaited(_publish(trigger: 'slot'));
    } else if (slot == null) {
      _announcedSlot = null;
    }
    _onSettingsOrCapabilityChanged();
  }

  CapabilityMessage _buildMessage() {
    final caps = _connectionViewModel.deviceCapabilities;
    final appSettings = _settings.settings;
    return CapabilityMessage.fromLocalState(
      supportsForwarding: caps?.supportsForwarding ?? false,
      supportsAutonomous: caps?.supportsAutonomous ?? false,
      autonomousEnabled: _connectionViewModel.currentAutonomousEnabled ?? false,
      smartForwardingActive: appSettings.smartForwardingEnabled &&
          appSettings.campModeEnabled &&
          (caps?.supportsForwarding ?? false),
      slot: forwardingPolicy?.slot,
      radioKeyPrefix: _selfKeyPrefix(),
      appId: _appId(),
      alias: appSettings.teamAlias,
    );
  }

  /// This install's identity, the same one Team Link uses. Null if secure
  /// storage failed at startup; the message then goes out without it.
  String? _appId() {
    try {
      return _appIdentity.uploaderId
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    } on StateError {
      return null;
    }
  }

  /// Everything a published #CAP: depends on, including being able to send.
  String _capabilityInputs() {
    final msg = _buildMessage();
    return '${_connectionViewModel.isConnected}|${msg.flags}|'
        '${msg.radioKeyPrefix}|${msg.alias}|'
        '${_connectionViewModel.deviceName}|'
        '${_settings.settings.telemetryChannelHash}|'
        '${forwardingPolicy?.slotPeriod}';
  }

  StreamSubscription<ChannelData?>? _trackingChannelSub;
  String? _watchedChannelHash;
  bool? _trackingChannelOnRadio;

  /// Publishing is skipped while the tracking channel isn't on the radio, so
  /// publish once it is added rather than waiting for the hourly refresh.
  void _watchTrackingChannel() {
    final hashHex = _settings.settings.telemetryChannelHash;
    if (hashHex == _watchedChannelHash) return;
    _watchedChannelHash = hashHex;
    _trackingChannelSub?.cancel();
    _trackingChannelSub = null;
    _trackingChannelOnRadio = null;

    final hash = parseTrackingChannelHash(hashHex);
    if (hash == null) return;
    _trackingChannelSub = _channelsDao.watchChannel(hash).listen((channel) {
      final onRadio = channel?.isOnRadio;
      final becameOnRadio =
          _trackingChannelOnRadio == false && onRadio == true;
      _trackingChannelOnRadio = onRadio;
      if (becameOnRadio) _scheduleChangePublish();
    });
  }

  void _switchCompanion(String? companionKey) {
    if (_activeCompanionKey == companionKey) return;
    _activeCompanionKey = companionKey;

    _contactsSub?.cancel();
    _contactsSub = null;
    _knownContactHashes.clear();

    if (companionKey == null || companionKey.isEmpty) return;

    _contactsSub =
        _contactsDao.watchContactsByCompanion(companionKey).listen(_onContacts);
  }

  void _onContacts(List<ContactData> contacts) {
    final incomingHashes = contacts.map((c) => _hexKey(c.publicKey)).toSet();

    final isNewContact = incomingHashes.any(
      (h) => !_knownContactHashes.contains(h),
    );

    _knownContactHashes
      ..clear()
      ..addAll(incomingHashes);

    if (isNewContact) {
      _scheduleDiscoveryPublish();
    }
  }

  // --- Scheduling ---

  void _scheduleDiscoveryPublish() {
    // Reset the discovery timer on every new contact; the 2 min window starts
    // fresh from the most recent discovery event.
    _discoveryTimer?.cancel();
    _discoveryTimer = Timer(_discoveryDelay, () {
      _discoveryTimer = null;
      _publish(trigger: 'discovery');
    });
    debugPrint(
        '[CapabilityPublisher] 🕑 Discovery publish scheduled in ${_discoveryDelay.inMinutes} min');
  }

  void _scheduleChangePublish() {
    _scheduleFirstAdvert();
    // Debounce: reset on every change within the window.
    _changeTimer?.cancel();
    // The first #CAP picks the CAP slot. Phones turned on together must not
    // all do that at the same moment.
    final spread = forwardingPolicy?.slotsInUse == true
        ? Duration(milliseconds: _random.nextInt(_slotSpread.inMilliseconds))
        : Duration.zero;
    _changeTimer = Timer(_changeDelay + spread, () {
      _changeTimer = null;
      _publish(trigger: 'change');
    });
  }

  /// Fast discovery: one advert for everyone, when this radio is first used
  /// with this tracking channel.
  void _scheduleFirstAdvert() {
    if (!_settings.settings.fastDiscoveryInUse) return;
    if (_firstAdvertTimer?.isActive ?? false) return;
    _firstAdvertTimer = Timer(
      Duration(milliseconds: _random.nextInt(_firstAdvertSpread.inMilliseconds)),
      () async {
        final key = _selfKeyPrefix();
        final channel = await _channelToPublishOn('first advert');
        if (key == null || channel == null) return;
        final use = '$key|${channel.hash}';
        if (!_advertisedFor.add(use)) return;
        debugPrint('[CapabilityPublisher] 📣 Advertising once to the team');
        if (!await _bleService.sendSelfAdvert()) _advertisedFor.remove(use);
      },
    );
  }

  /// Refreshes what members know about us, and gives
  /// members who joined between events a chance to learn our alias. Jittered
  /// so a whole group doesn't transmit at the same moment.
  void _schedulePeriodicPublish() {
    _periodicTimer?.cancel();
    final jitterMs = _random.nextInt(_periodicJitter.inMilliseconds * 2 + 1) -
        _periodicJitter.inMilliseconds;
    _periodicTimer = Timer(
      _periodicInterval + Duration(milliseconds: jitterMs),
      () {
        _periodicTimer = null;
        _publish(trigger: 'periodic', force: true);
        _schedulePeriodicPublish();
      },
    );
  }

  // --- Advert requests ---

  /// Someone can't resolve us and is asking us to advertise. The advert is
  /// signed by the radio, which a CAP is not, so it is the only way for them
  /// to add us as a contact.
  ///
  /// Requests that arrive together are answered once, and after a short random
  /// delay: everyone who can't resolve a sender hears the same telemetry at
  /// the same moment, so replying immediately would collide.
  void _onCapabilityRequest(CapabilityRequest request) {
    final selfName = _connectionViewModel.deviceName.trim();
    if (selfName.isEmpty || request.targetRadioName.trim() != selfName) return;

    // A stale key prefix means they have our old radio: still us, still answer.
    final sinceLast = _lastRespondedAt == null
        ? null
        : DateTime.now().difference(_lastRespondedAt!);
    if (_respondTimer != null ||
        (sinceLast != null && sinceLast < _respondMergeWindow)) {
      debugPrint(
          '[CapabilityPublisher] 🔁 Advert request merged into a recent reply');
      return;
    }

    final delayMs = _random.nextInt(_respondJitter.inMilliseconds);
    debugPrint(
        '[CapabilityPublisher] 📣 Advert requested by a peer - replying in ${delayMs}ms');
    _respondTimer = Timer(Duration(milliseconds: delayMs), () async {
      _respondTimer = null;
      _lastRespondedAt = DateTime.now();
      if (!_connectionViewModel.isConnected) return;
      // A tracker radio answers for itself (F-002).
      if (_connectionViewModel.currentAutonomousEnabled == true) return;
      await _bleService.sendSelfAdvert();
      await _publish(trigger: 'request', force: true);
    });
  }

  // --- Publish ---

  /// The tracking channel, or null while this phone has nothing to announce.
  Future<ChannelData?> _channelToPublishOn(String trigger) async {
    if (!_connectionViewModel.isConnected) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): not connected');
      return null;
    }

    // A tracker radio announces itself with its own #CAP: (F-002). Ours would
    // tie this phone's person to it.
    if (_connectionViewModel.currentAutonomousEnabled == true) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): the radio is a tracker');
      return null;
    }

    final channelHashHex = _settings.settings.telemetryChannelHash;
    if (channelHashHex == null || channelHashHex.isEmpty) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): no telemetry channel');
      return null;
    }

    final channelHash = parseTrackingChannelHash(channelHashHex);
    if (channelHash == null) return null;

    final channel = await _channelsDao.getChannelByHash(channelHash);
    if (channel == null) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): channel not found');
      return null;
    }
    if (!channel.canBeTrackingChannel) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): channel is public or hashtag');
      return null;
    }
    if (!channel.isOnRadio) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): channel is not on this radio');
      return null;
    }
    return channel;
  }

  Future<void> _publish({required String trigger, bool force = false}) async {
    final channel = await _channelToPublishOn(trigger);
    if (channel == null) return;

    forwardingPolicy?.chooseSlot();
    _announcedSlot = forwardingPolicy?.slot;
    final msg = _buildMessage();

    // Suppress no-op publishes. The alias, radio name and channel are part of
    // the signature: a rename or an alias change has to reach the team even
    // though the flags are unchanged.
    final signature =
        '${msg.flags}|${msg.slot}|${msg.radioKeyPrefix}|${msg.alias}|${_connectionViewModel.deviceName}|${channel.hash}';
    if (!force && signature == _lastPublishedSignature) {
      debugPrint(
          '[CapabilityPublisher] ⏭️ Skip publish ($trigger): nothing changed');
      return;
    }

    final ok = await _bleService.sendChannelMessage(
      channel.channelIndex,
      msg.encode(),
    );

    if (ok) {
      _lastPublishedSignature = signature;
      debugPrint(
          '[CapabilityPublisher] ✅ Published #CAP ($trigger): ${msg.encode()}');
    } else {
      debugPrint('[CapabilityPublisher] ❌ Failed to publish #CAP ($trigger)');
    }
  }

  // --- Helpers ---

  /// First 6 bytes of our own radio key, as 12 lower-case hex chars.
  String? _selfKeyPrefix() {
    final key = _connectionViewModel.deviceCapabilities?.publicKey;
    if (key == null || key.length < 6) return null;
    return _hexKey(key.take(6).toList());
  }

  String _hexKey(List<int> key) =>
      key.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}
