// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:flutter/foundation.dart';
import 'package:meshcore_team/models/backup_list.dart';
import 'package:meshcore_team/models/telemetry_event.dart';
import 'package:meshcore_team/models/topology_event.dart';
import 'package:meshcore_team/models/topology_message.dart';
import 'package:meshcore_team/models/turn_list.dart';
import 'package:meshcore_team/services/forwarding/forwarding_strategy.dart';
import 'package:meshcore_team/services/forwarding/forwarding_v2.dart';
import 'package:meshcore_team/services/forwarding/heard_packet.dart';

/// Forwarding V2 in the app: feeds [ForwardingV2] with what arrives, and turns
/// its decisions into the lists the radio takes. Off by default; chosen on the
/// Forwarding Debug screen.
class TopologyForwardingStrategy implements ForwardingStrategy {
  /// Key of the connected radio; null while it isn't known.
  final Uint8List? Function() ownKey;
  final Duration Function() interval;
  final DateTime Function() now;

  /// Puts keys in slot order; null while repeats don't go in turns.
  final List<String> Function(List<String> keys, String me)? Function()?
      slotOrder;

  /// Keys of the people in the group, as far as known, in lower-case hex.
  final Iterable<String> Function() team;

  /// See [ForwardingV2.onRepeater].
  final void Function(String id, bool works)? onRepeater;

  late ForwardingV2 _v2 = ForwardingV2(onRepeater: onRepeater);
  V2Decision? _last;

  TopologyForwardingStrategy({
    required this.ownKey,
    required this.interval,
    this.now = DateTime.now,
    this.slotOrder,
    this.team = _nobody,
    this.onRepeater,
  });

  static Iterable<String> _nobody() => const [];

  @override
  String get modeKey => 'topology';

  String? get _me {
    final key = ownKey();
    return key == null ? null : _hex6(key);
  }

  static String _hex6(List<int> key) =>
      key.take(6).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List _bytes(String hex, int length) => Uint8List.fromList([
        for (var i = 0; i < length; i++)
          int.parse(hex.substring(2 * i, 2 * i + 2), radix: 16),
      ]);

  /// A #TEL carries no record: it comes from a tracker, or from a phone that
  /// isn't on V2, which makes everyone repeat.
  @override
  void onTelemetry(TelemetryEvent event) {
    final key = event.radioPublicKey;
    _heard(
      key == null ? null : _hex6(key),
      event.senderName,
      event.pathLen,
      event.receivedAt,
      event.sentAt,
      isTracker: event.telemetry.isAutonomousDevice,
    );
  }

  @override
  void onTopology(TopologyEvent event) {
    final m = event.message;
    final checksum = m.memberChecksum;
    _heard(
      event.senderPubKeyHex,
      event.senderName,
      event.pathLen,
      event.receivedAt,
      event.sentAt,
      record: checksum == null || m.latitude == null || m.longitude == null
          ? null
          : V2Record(
              latitude: m.latitude!,
              longitude: m.longitude!,
              memberCount: m.nodeCount,
              flags: m.neighborBitmap,
              checksum: checksum,
            ),
    );
  }

  void _heard(
      String? key, String name, int pathLen, DateTime at, int? sentAt,
      {V2Record? record, bool isTracker = false}) {
    if (key == null) {
      _v2.heardStranger(at, name);
    } else if (key != _me) {
      _v2.heard(at, key,
          me: _me,
          pathLen: pathLen,
          name: name,
          interval: interval(),
          record: record,
          isTracker: isTracker,
          message: sentAt == null ? null : (key, sentAt, true));
    }
  }

  /// A copy of a message from [key] (first 6 bytes, hex), which may be this
  /// phone's own.
  void onCopy(String key, HeardPacket packet) {
    final me = _me;
    if (me == null) return;
    var sentAt = packet.sentAt;
    final own = _ownSentAt;
    if (key == me &&
        packet.isUpdate &&
        own != null &&
        (sentAt - own).abs() <= _ownClockSlack) {
      sentAt = own;
    }
    _v2.copy(now(), me, interval(), key, (key, sentAt, packet.isUpdate),
        packet.path,
        team: team());
  }

  /// When this phone's last update was sent (Unix seconds). The time in the
  /// message is set a moment earlier, and updates are at least 15 s apart.
  int? _ownSentAt;
  static const int _ownClockSlack = 5;

  /// Number of members and the bytes that follow it in the next #T:; null
  /// while the radio's key isn't known.
  (int, Uint8List)? outgoingRecord() {
    final me = _me;
    if (me == null) return null;
    final (members, direct) = _v2.outgoing(now(), me, interval());
    final maxHops = _last?.maxHops ?? 0;
    return (
      members.length,
      TopologyMessage.tail(
        neighborBitmap: V2Record.flagsOf(members, direct),
        needsForwarding: maxHops > 0,
        maxPathObserved: maxHops > 0 ? maxHops - 1 : 0,
        memberChecksum: V2Record.checksumOf(members),
      ),
    );
  }

  /// This phone's own update was sent from here, with the latest
  /// [outgoingRecord].
  void onSent(double latitude, double longitude) {
    _v2.sent(latitude, longitude);
    final me = _me;
    if (me == null) return;
    final sentAt = _ownSentAt = now().millisecondsSinceEpoch ~/ 1000;
    _v2.copy(now(), me, interval(), me, (me, sentAt, true), const []);
  }

  /// For the diagnostics; empty while the radio's key isn't known.
  List<V2MemberStatus> get status {
    final me = _me;
    return me == null ? const [] : _v2.status(now(), me, interval());
  }

  List<V2RepeaterStatus> get repeaters => _v2.repeaterStatus(now());

  (List<String>, Set<String>)? get lastSent => _v2.lastSent;

  Map<String, double> metresFrom(String id) {
    final me = _me;
    return me == null ? const {} : _v2.metresFrom(id, me);
  }

  @override
  void reset() {
    _v2 = ForwardingV2(onRepeater: onRepeater);
    _last = null;
    _ownSentAt = null;
  }

  @override
  ForwardingDecision compute(ForwardingStrategyInput input) {
    final me = _me;
    if (me == null) return _decision(0, 'own key not known yet');

    final time = now();
    final d = _v2.decide(time, me, interval());
    if (d.reason != _last?.reason) debugPrint('[ForwardingV2] ${d.reason}');
    _last = d;

    final repeat = d.repeat?.toSet();
    if (repeat == null) return _decision(d.maxHops, d.reason);

    final members = _v2.members(time, me, interval());
    final backup = _backupList(d.backup, repeat, members);
    if (repeat.length > ForwardingV2.maxSenders) {
      return _decision(d.maxHops, d.reason);
    }
    // The radio takes an empty list for "repeat everyone". Its own key stands
    // for nobody.
    return _decision(d.maxHops, d.reason,
        prefixes: [for (final s in repeat.isEmpty ? [me] : repeat) _bytes(s, 6)],
        backup: backup,
        turns: _turnList(d.repeaters, members, me));
  }

  TurnList? _turnList(
      Map<String, Set<String>> repeaters, List<String> members, String me) {
    final inOrder = slotOrder?.call();
    if (inOrder == null || members.length > TurnList.maxMembers) return null;
    final order = inOrder(members, me);
    return TurnList(
      [for (final m in order) _bytes(m, 3)],
      [
        for (final sender in order)
          (repeaters[sender] ?? const {})
              .fold(0, (mask, r) => mask | 1 << order.indexOf(r)),
      ],
    );
  }

  /// The backups as the radio takes them. A sender it can't back up goes to
  /// [repeat] instead: an extra repeat costs airtime, a missing one a message.
  BackupList _backupList(Map<String, Set<String>> backups, Set<String> repeat,
      List<String> members) {
    final forwarders = <String>[];
    final senders = <(Uint8List, int)>[];
    for (final MapEntry(key: sender, value: waits) in backups.entries) {
      // By default a message's path holds one byte of each radio's key. If two
      // members share it, the radio could take one's repeat for the other's.
      final lookalike = waits.any((f) => members
          .any((m) => m != f && m.substring(0, 2) == f.substring(0, 2)));
      final added = waits.where((f) => !forwarders.contains(f)).toList();
      if (lookalike ||
          forwarders.length + added.length > BackupList.maxForwarders ||
          senders.length == BackupList.maxSenders) {
        repeat.add(sender);
        continue;
      }
      forwarders.addAll(added);
      final mask =
          waits.fold(0, (bits, f) => bits | 1 << forwarders.indexOf(f));
      senders.add((_bytes(sender, 6), mask));
    }
    return BackupList([for (final f in forwarders) _bytes(f, 3)], senders);
  }

  ForwardingDecision _decision(int maxHops, String reason,
          {List<Uint8List> prefixes = const [],
          BackupList? backup,
          TurnList? turns}) =>
      ForwardingDecision(
        maxHops: maxHops,
        prefixes: prefixes,
        strategyMode: modeKey,
        reason: reason,
        backup: backup ?? const BackupList([], []),
        turns: turns ?? const TurnList([], []),
      );
}
