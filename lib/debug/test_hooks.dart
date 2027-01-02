// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

// Test hooks for hardware-in-the-loop testing (F-006).
//
// Debug builds only: main.dart registers these when kDebugMode is true, so a
// release build contains none of them. A test PC calls them through the Dart
// VM service (`ext.team.<name>`), so a test can drive the app without anyone
// tapping the phone. Each hook does what the matching screen does.

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:meshcore_team/ble/ble_commands.dart';
import 'package:meshcore_team/ble/ble_connection_manager.dart';
import 'package:meshcore_team/ble/mesh_ble_device.dart';
import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/models/app_settings.dart';
import 'package:meshcore_team/models/channel.dart' show ChannelDataKind;
import 'package:meshcore_team/models/sync_status.dart';
import 'package:meshcore_team/models/tracker_alias.dart';
import 'package:meshcore_team/repositories/channel_repository.dart';
import 'package:meshcore_team/repositories/contact_repository.dart';
import 'package:meshcore_team/repositories/message_repository.dart';
import 'package:meshcore_team/services/forwarding_policy_service.dart';
import 'package:meshcore_team/services/peer_directory.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';

/// The hook names; each is registered as `ext.team.<name>`.
const testHookNames = [
  'state',
  'peers',
  'scan',
  'connect',
  'disconnect',
  'tracker',
  'send_channel',
  'rename',
  'reboot',
  'forwarding',
  'settings',
  'tracking_channel',
  'forget',
  'v2',
  'recording',
  'ignore',
];

typedef TestHookDispatch =
    Future<Map<String, Object?>> Function(
      String name,
      Map<String, String> params,
    );
typedef ExtensionRegistrar =
    void Function(String method, developer.ServiceExtensionHandler handler);

/// A request the hook can't carry out; the caller gets `{ok: false, error}`.
class TestHookError implements Exception {
  final String message;
  TestHookError(this.message);
  @override
  String toString() => message;
}

/// Registers every hook when [enabled] (main.dart passes kDebugMode). The
/// reply is always JSON: `{ok: true, ...}` or `{ok: false, error: ...}`.
void registerTestHooks({
  required bool enabled,
  required TestHookDispatch dispatch,
  ExtensionRegistrar registrar = developer.registerExtension,
}) {
  if (!enabled) return;
  for (final name in testHookNames) {
    registrar('ext.team.$name', (method, params) async {
      Map<String, Object?> reply;
      try {
        reply = {'ok': true, ...await dispatch(name, params)};
      } on TestHookError catch (e) {
        reply = {'ok': false, 'error': e.message};
      } catch (e) {
        reply = {'ok': false, 'error': 'unexpected: $e'};
      }
      debugPrint('[TestHook] $name($params) -> ${jsonEncode(reply)}');
      return developer.ServiceExtensionResponse.result(jsonEncode(reply));
    });
  }
  debugPrint('[TestHook] registered ${testHookNames.length} hooks');
}

// --- parameters (pure; tested in George tests/app) ---

int intParam(
  Map<String, String> p,
  String key, {
  int? fallback,
  int? min,
  int? max,
}) {
  final raw = p[key];
  if (raw == null || raw.isEmpty) {
    if (fallback != null) return fallback;
    throw TestHookError('missing $key');
  }
  final value = int.tryParse(raw);
  if (value == null) throw TestHookError('$key is not a number: $raw');
  if ((min != null && value < min) || (max != null && value > max)) {
    throw TestHookError('$key out of range: $value');
  }
  return value;
}

bool boolParam(Map<String, String> p, String key) {
  switch (p[key]) {
    case 'true':
    case '1':
      return true;
    case 'false':
    case '0':
      return false;
  }
  throw TestHookError('$key must be true or false');
}

String textParam(Map<String, String> p, String key) {
  final value = p[key];
  if (value == null || value.isEmpty) throw TestHookError('missing $key');
  return value;
}

/// `tracker`: enabled, plus optional channel (name; default: the tracking
/// channel), interval (s), distance (m) and alias (blank = radio name). The
/// defaults and ranges are the Tracker sheet's.
class TrackerRequest {
  final bool enabled;
  final String? channel;
  final int intervalSec;
  final int minDistanceMeters;
  final String alias;

  TrackerRequest._(
    this.enabled,
    this.channel,
    this.intervalSec,
    this.minDistanceMeters,
    this.alias,
  );

  factory TrackerRequest.parse(Map<String, String> p) {
    final alias = p['alias'] ?? '';
    final problem = trackerAliasProblem(alias);
    if (problem != null) throw TestHookError('alias rejected: ${problem.name}');
    return TrackerRequest._(
      boolParam(p, 'enabled'),
      (p['channel'] ?? '').isEmpty ? null : p['channel'],
      intParam(p, 'interval', fallback: 60, min: 30, max: 180),
      intParam(p, 'distance', fallback: 50, min: 50, max: 500),
      alias,
    );
  }
}

/// `forwarding`: `mode=auto` hands back to the policy engine; otherwise
/// `max_hops` (0-127) and an optional `forward_list` of 12-hex-digit radio
/// key prefixes, comma-separated.
class ForwardingRequest {
  final bool auto;
  final int maxHops;
  final List<Uint8List> forwardList;

  ForwardingRequest._(this.auto, this.maxHops, this.forwardList);

  factory ForwardingRequest.parse(Map<String, String> p) {
    if (p['mode'] == 'auto') return ForwardingRequest._(true, 0, const []);
    final maxHops = intParam(p, 'max_hops', min: 0, max: 127);
    final list = <Uint8List>[];
    for (final item in (p['forward_list'] ?? '').split(',')) {
      final hex = item.trim().toLowerCase();
      if (hex.isEmpty) continue;
      if (!RegExp(r'^[0-9a-f]{12}$').hasMatch(hex)) {
        throw TestHookError('forward_list entry is not 12 hex digits: $item');
      }
      list.add(
        Uint8List.fromList([
          for (var i = 0; i < 12; i += 2)
            int.parse(hex.substring(i, i + 2), radix: 16),
        ]),
      );
    }
    return ForwardingRequest._(false, maxHops, list);
  }
}

/// `settings`: changes only what is given; replies with all of them.
class SettingsRequest {
  static const _strategies = [
    ForwardingAlgorithmMode.forwardingV1,
    ForwardingAlgorithmMode.topology,
    ForwardingAlgorithmMode.auto,
  ];

  final bool? tracking, slots, turns, fastDiscovery;
  final int? intervalSec, minDistanceMeters;
  final String? strategy;

  SettingsRequest._(
    this.tracking,
    this.slots,
    this.turns,
    this.fastDiscovery,
    this.intervalSec,
    this.minDistanceMeters,
    this.strategy,
  );

  factory SettingsRequest.parse(Map<String, String> p) {
    bool? flag(String key) => p.containsKey(key) ? boolParam(p, key) : null;
    final strategy = p['strategy'];
    if (strategy != null && !_strategies.contains(strategy)) {
      throw TestHookError('strategy must be one of $_strategies');
    }
    return SettingsRequest._(
      flag('tracking'),
      flag('slots'),
      flag('turns'),
      flag('fast_discovery'),
      p.containsKey('interval')
          ? intParam(p, 'interval', min: 30, max: 180)
          : null,
      p.containsKey('distance')
          ? intParam(p, 'distance', min: 50, max: 500)
          : null,
      strategy,
    );
  }
}

/// The bytes of a 12-hex-digit radio key prefix.
Uint8List keyPrefixOf(String hex) {
  final text = hex.trim().toLowerCase();
  if (!RegExp(r'^[0-9a-f]{12}$').hasMatch(text)) {
    throw TestHookError('not 12 hex digits: $hex');
  }
  return Uint8List.fromList([
    for (var i = 0; i < 12; i += 2)
      int.parse(text.substring(i, i + 2), radix: 16),
  ]);
}

/// `ignore`: the frame for CMD_BENCH_IGNORE (240), which only bench firmware
/// knows: a count, then each radio's key prefix and name. [radios] is
/// `<12 hex digits>=<radio name>`, comma-separated; empty ends ignoring.
Uint8List ignoreFrame(String radios) {
  final items = [
    for (final r in radios.split(','))
      if (r.trim().isNotEmpty) r.trim(),
  ];
  if (items.length > 8) throw TestHookError('at most 8 radios');
  final frame = [240, items.length];
  for (final item in items) {
    final at = item.indexOf('=');
    if (at < 0) throw TestHookError('expected <key prefix>=<name>: $item');
    final name = utf8.encode(item.substring(at + 1));
    if (name.isEmpty || name.length > 31) {
      throw TestHookError('radio name must be 1 to 31 bytes: $item');
    }
    frame.addAll([...keyPrefixOf(item.substring(0, at)), name.length, ...name]);
  }
  return Uint8List.fromList(frame);
}

String hexOf(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

// --- the hooks themselves ---

class TestHooks {
  final ConnectionViewModel connection;
  final BleConnectionManager ble;
  final PeerDirectory peers;
  final ForwardingPolicyService forwarding;
  final MessageRepository messages;
  final SettingsService settings;
  final AppDatabase database;
  final ContactRepository contacts;
  final ChannelRepository channels;

  TestHooks({
    required this.connection,
    required this.ble,
    required this.peers,
    required this.forwarding,
    required this.messages,
    required this.settings,
    required this.database,
    required this.contacts,
    required this.channels,
  });

  Future<Map<String, Object?>> dispatch(
    String name,
    Map<String, String> p,
  ) async {
    switch (name) {
      case 'state':
        return _state();
      case 'peers':
        return _peers();
      case 'connect':
        return _connect(p);
      case 'scan':
        return _scan(p);
      case 'disconnect':
        await connection.manualDisconnect();
        return {};
      case 'tracker':
        return _tracker(TrackerRequest.parse(p));
      case 'send_channel':
        return _sendChannel(p['channel'], textParam(p, 'text'));
      case 'rename':
        _requireConnected();
        final ok = await connection.confirmIdentityName(textParam(p, 'name'));
        if (!ok) throw TestHookError('rename failed');
        return {};
      case 'reboot':
        _requireConnected();
        if (!await ble.sendFrame(BleCommands.buildReboot())) {
          throw TestHookError('reboot frame not sent');
        }
        return {};
      case 'forwarding':
        return _forwarding(ForwardingRequest.parse(p));
      case 'settings':
        return _settings(SettingsRequest.parse(p));
      case 'tracking_channel':
        return _setTrackingChannel(textParam(p, 'channel'));
      case 'forget':
        return _forget([
          for (final k in textParam(p, 'keys').split(',')) hexOf(keyPrefixOf(k)),
        ]);
      case 'v2':
        return _v2();
      case 'recording':
        return _recording(boolParam(p, 'on'));
      case 'ignore':
        _requireConnected();
        if (!await ble.sendFrame(ignoreFrame(p['radios'] ?? ''))) {
          throw TestHookError('ignore frame not sent');
        }
        return {};
    }
    throw TestHookError('unknown hook $name');
  }

  void _requireConnected() {
    if (!connection.isConnected) throw TestHookError('not connected');
  }

  Future<Map<String, Object?>> _state() async {
    final caps = connection.deviceCapabilities;
    final tracking = connection.isConnected
        ? await _trackingChannelOrNull()
        : null;
    return {
      'connected': connection.isConnected,
      'device_name': ble.deviceName,
      'device_address': ble.deviceAddress,
      'radio_name': caps?.name,
      'radio_key': caps == null ? null : hexOf(caps.publicKey),
      'custom_firmware': caps?.isCustomFirmware,
      'supports_forwarding': caps?.supportsForwarding,
      'supports_autonomous': caps?.supportsAutonomous,
      'autonomous_enabled': connection.currentAutonomousEnabled,
      'navigation_locked': connection.identityConfirmationRequired,
      'sync_complete': connection.syncStatus.phase == SyncPhase.complete,
      'tracking_channel': tracking?.name,
      'forwarding_mode': forwarding.forwardingMode,
      'forwarding_override': forwarding.hasDebugOverride,
      'last_max_hops': forwarding.lastAppliedMaxHops,
      'forwarding_error': forwarding.lastPolicyError,
    };
  }

  Map<String, Object?> _peers() => {
    'peers': [
      for (final p in peers.all)
        {
          'id': p.id,
          'name': peers.displayName(p),
          'radio_name': p.radioName,
          'alias': p.alias,
          'app_id': p.appIdentityId,
          'radio_key_prefix': p.radioKeyPrefix,
          'is_tracker': PeerDirectory.isTracker(p),
          'is_team_member': p.isTeamMember,
        },
    ],
  };

  /// The Disconnect button's logic, then a wait until it has really finished.
  /// It stops the connection service, and the native side completes that
  /// asynchronously; a connect started too soon gets cancelled by it.
  Future<void> _disconnectAndSettle() async {
    await connection.manualDisconnect();
    for (
      var i = 0;
      i < 50 && ble.state != BleConnectionState.disconnected;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await Future<void>.delayed(const Duration(milliseconds: 1500));
  }

  /// Lists the radios in range, as the connection screen's scan does.
  /// Disconnects first: the app only scans while disconnected.
  Future<Map<String, Object?>> _scan(Map<String, String> p) async {
    final seconds = intParam(p, 'timeout', fallback: 8, min: 1, max: 60);
    await _disconnectAndSettle();
    final found = <String, MeshBleDevice>{};
    final sub = ble
        .startScan(timeout: Duration(seconds: seconds))
        .listen((d) => found[d.address.toUpperCase()] = d);
    await Future<void>.delayed(Duration(seconds: seconds));
    await sub.cancel();
    await ble.stopScan();
    return {
      'devices': [
        for (final d in found.values) {'name': d.name, 'address': d.address},
      ],
    };
  }

  /// Connects to a radio: by address directly, as the app's own reconnect
  /// does (no scan: Android allows an app only a few scans per 30 s); by name
  /// after a scan, as tapping it in the connection screen's list does.
  /// `timeout` covers the connect, so it leaves time for a pairing dialog.
  Future<Map<String, Object?>> _connect(Map<String, String> p) async {
    final name = p['name'];
    final address = p['address']?.toUpperCase();
    if ((name == null || name.isEmpty) &&
        (address == null || address.isEmpty)) {
      throw TestHookError('missing name or address');
    }
    final timeout = Duration(
      seconds: intParam(p, 'timeout', fallback: 20, min: 1, max: 120),
    );
    // Always, as the Disconnect button does: it also stops the app's own
    // reconnect attempts (e.g. after `reboot`), which would race this.
    await _disconnectAndSettle();

    if (address != null && address.isNotEmpty) {
      final device = MeshBleDevice(address: address, name: name ?? '');
      if (!await ble.connect(device, timeout: timeout)) {
        throw TestHookError('connect failed: $address');
      }
      return {'device_name': ble.deviceName, 'device_address': address};
    }

    MeshBleDevice? found;
    try {
      found = await ble
          .startScan(timeout: timeout)
          .firstWhere((d) => d.name == name)
          .timeout(timeout);
    } on StateError {
      found = null; // the scan ended without a match
    } on TimeoutException {
      found = null;
    } finally {
      await ble.stopScan();
    }
    if (found == null) {
      throw TestHookError('radio not found: $name');
    }
    if (!await ble.connect(found, timeout: timeout)) {
      throw TestHookError('connect failed: ${found.name}');
    }
    return {'device_name': found.name, 'device_address': found.address};
  }

  /// What the Tracker sheet's Save does (connection_screen.dart _showTrackerSheet).
  Future<Map<String, Object?>> _tracker(TrackerRequest r) async {
    _requireConnected();
    final onRadio = await _channelsOnRadio();
    final ChannelData channel;
    if (r.channel != null) {
      channel = onRadio.firstWhere(
        (c) => !c.isPublic && c.name == r.channel,
        orElse: () => throw TestHookError(
          'no private channel ${r.channel} on this radio',
        ),
      );
    } else {
      channel = await _trackingChannel();
    }
    final hashByte = sha256.convert(channel.sharedKey).bytes[0];
    final ok = await connection.setAutonomousSettings(
      enabled: r.enabled,
      channelHash: hashByte,
      intervalSec: r.intervalSec,
      minDistanceMeters: r.minDistanceMeters,
      alias: r.alias,
    );
    if (!ok) {
      throw TestHookError(
        'radio refused (err=${connection.lastAutonomousSettingsErrorCode})',
      );
    }
    final key = connection.deviceCapabilities?.publicKey;
    if (!r.enabled && key != null) {
      await peers.removeTrackerForRadio(key);
    }
    return {'channel': channel.name, 'channel_hash_byte': hashByte};
  }

  /// [name] null: the tracking channel.
  Future<Map<String, Object?>> _sendChannel(String? name, String text) async {
    _requireConnected();
    final ChannelData channel;
    if (name == null || name.isEmpty) {
      channel = await _trackingChannel();
    } else {
      final onRadio = await _channelsOnRadio();
      channel = onRadio.firstWhere(
        (c) => c.name == name,
        orElse: () => throw TestHookError('no channel $name on this radio'),
      );
    }
    final id = await messages.sendChannelMessage(
      channelIndex: channel.channelIndex,
      channelHash: channel.hash,
      content: text,
    );
    if (id == null) throw TestHookError('send failed');
    return {'message_id': id, 'channel_index': channel.channelIndex};
  }

  Future<Map<String, Object?>> _forwarding(ForwardingRequest r) async {
    if (r.auto) {
      await forwarding.clearDebugOverride();
      return {'last_max_hops': forwarding.lastAppliedMaxHops};
    }
    _requireConnected();
    final ok = await forwarding.setDebugOverride(
      maxHops: r.maxHops,
      forwardList: r.forwardList,
    );
    if (!ok) {
      throw TestHookError(
        'not applied: ${forwarding.lastPolicyError ?? forwarding.forwardingMode}',
      );
    }
    return {
      'max_hops': r.maxHops,
      'forward_list': r.forwardList.map(hexOf).toList(),
    };
  }

  Future<Map<String, Object?>> _settings(SettingsRequest r) async {
    if (r.strategy != null) {
      await settings.setForwardingAlgorithmMode(r.strategy!);
    }
    if (r.slots != null) await settings.setV2SlotsEnabled(r.slots!);
    if (r.turns != null) await settings.setV2TurnsEnabled(r.turns!);
    if (r.fastDiscovery != null) {
      await settings.setV2FastDiscoveryEnabled(r.fastDiscovery!);
    }
    if (r.intervalSec != null) {
      await settings.setTelemetryIntervalSeconds(r.intervalSec!);
    }
    if (r.minDistanceMeters != null) {
      await settings.setTelemetryMinDistanceMeters(r.minDistanceMeters!);
    }
    if (r.tracking != null) await settings.setTelemetryEnabled(r.tracking!);
    final s = settings.settings;
    return {
      'tracking': s.telemetryEnabled,
      'interval': s.telemetryIntervalSeconds,
      'distance': s.telemetryMinDistanceMeters,
      'strategy': s.forwardingAlgorithmMode,
      'slots': s.v2SlotsEnabled,
      'turns': s.v2TurnsEnabled,
      'fast_discovery': s.v2FastDiscoveryEnabled,
      'camp_mode': s.campModeEnabled,
    };
  }

  /// [channel]: a name already on the phone, or a shared channel link. Puts
  /// the channel on the radio if it isn't there, and replies with its link so
  /// that the other phones can join.
  Future<Map<String, Object?>> _setTrackingChannel(String channel) async {
    _requireConnected();
    final ChannelData? wanted;
    if (channel.startsWith('meshcore://')) {
      wanted = await channels.importChannel(channel, '');
    } else {
      wanted = (await database.channelsDao.getVisibleChannels(
        settings.settings.currentCompanionPublicKey,
      )).where((c) => !c.isPublic && c.name == channel).firstOrNull;
    }
    if (wanted == null) throw TestHookError('no private channel $channel');
    final hash = wanted.hash;
    if (!(await _channelsOnRadio()).any((c) => c.hash == hash)) {
      final problem = await channels.addChannelToRadio(wanted);
      if (problem != null) {
        throw TestHookError('not added to the radio: ${problem.name}');
      }
    }
    await settings.setTelemetryChannelHash(hash.toRadixString(16));
    await settings.setTelemetryChannelName(wanted.name);
    return {
      'channel': wanted.name,
      'link': channels.exportChannelKey(wanted),
    };
  }

  /// Makes strangers of the radios whose keys start with [prefixes]: their
  /// contacts go, on the connected radio too, and the people behind them. The
  /// app still has those people in memory, so restart it afterwards.
  Future<Map<String, Object?>> _forget(List<String> prefixes) async {
    _requireConnected();
    bool listed(List<int>? key) =>
        key != null && prefixes.contains(hexOf(key.take(6).toList()));
    final known = (await database.contactsDao.getAllContacts())
        .where((c) => listed(c.publicKey))
        .toList();
    for (final c in known) {
      await contacts.deleteContact(c);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final people = peers.all
        .where((p) =>
            listed(p.radioPublicKey) || prefixes.contains(p.radioKeyPrefix))
        .toList();
    for (final p in people) {
      await database.peersDao.deletePeer(p.id);
    }
    return {'contacts': known.length, 'peers': people.length};
  }

  Map<String, Object?> _v2() {
    final roles = forwarding.appliedRoles;
    return {
      'in_use': forwarding.effectiveAlgorithmMode,
      'interval': forwarding.intervalSeconds,
      'slot': forwarding.slot,
      'slots': [
        for (final (holder, slot, source) in forwarding.slotHolders)
          {
            'name': holder.name,
            'key': holder.key,
            'slot': slot,
            'from': source.name,
          },
      ],
      'role': roles == null
          ? null
          : {
              'max_hops': roles.maxHops,
              'repeat': roles.repeat?.toList(),
              'backup': {
                for (final e in roles.backup.entries) e.key: e.value.toList(),
              },
              'reason': roles.reason,
            },
      'backup_accepted': forwarding.backupListAccepted,
      'turns_accepted': forwarding.turnListAccepted,
      'members': [
        for (final m in forwarding.v2Status)
          {
            'id': m.id,
            'me': m.isMe,
            'member': m.isMember,
            'list': m.list.name,
            'direct': m.direct?.toList(),
            'heard_direct': m.heardDirect,
            'heard_repeated': m.heardRepeated,
            'missed': m.missed,
            'hops': m.hops,
            'age_s': m.age?.inSeconds,
          },
      ],
      'repeaters': [for (final r in forwarding.v2Repeaters) r.id],
      'recording': forwarding.recorder.isRecording,
    };
  }

  Future<Map<String, Object?>> _recording(bool on) async {
    if (on) {
      await forwarding.startRecording(appVersion: 'hil');
    } else {
      forwarding.recorder.stop();
    }
    return {
      'files': [
        for (final f in await forwarding.recorder.recordings()) f.path,
      ],
    };
  }

  /// The app's tracking channel, if this radio holds it (as the Tracker sheet
  /// preselects it).
  Future<ChannelData?> _trackingChannelOrNull() async {
    final hash = int.tryParse(
      (settings.settings.telemetryChannelHash ?? '').toLowerCase().replaceFirst(
        '0x',
        '',
      ),
      radix: 16,
    );
    final onRadio = await _channelsOnRadio();
    return onRadio.where((c) => !c.isPublic && c.hash == hash).firstOrNull;
  }

  Future<ChannelData> _trackingChannel() async {
    final channel = await _trackingChannelOrNull();
    if (channel == null) {
      throw TestHookError('the tracking channel is not on this radio');
    }
    return channel;
  }

  /// The connected radio's channels, as the channel and Tracker screens list them.
  /// Right after switching radios the list may not have been loaded yet, so
  /// this gives up after a few seconds instead of hanging the hook.
  Future<List<ChannelData>> _channelsOnRadio() async {
    // The same list the screens watch (getAllChannels), read once from the
    // database: that stream only emits when the radio changes.
    final all = await database.channelsDao.getVisibleChannels(
      settings.settings.currentCompanionPublicKey,
    );
    return all.where((c) => c.isOnRadio).toList();
  }
}
