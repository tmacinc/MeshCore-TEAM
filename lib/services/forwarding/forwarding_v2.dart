// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:math' as math;
import 'dart:typed_data';

/// What a phone reports in its #T: message: where it is, and whom it reliably
/// receives directly. The flags only mean something together with the member
/// list they refer to, which the message identifies by size and checksum.
class V2Record {
  final double latitude;
  final double longitude;
  final int memberCount;
  final Uint8List flags;
  final int checksum;

  const V2Record({
    required this.latitude,
    required this.longitude,
    required this.memberCount,
    required this.flags,
    required this.checksum,
  });

  /// The members it receives directly, or null if it refers to another member
  /// list than [members].
  Set<String>? directOf(List<String> members) {
    if (memberCount != members.length || checksum != checksumOf(members)) {
      return null;
    }
    return {
      for (var i = 0; i < members.length; i++)
        if (flags[i ~/ 8] >> (i % 8) & 1 == 1) members[i],
    };
  }

  /// One bit per member, in list order.
  static Uint8List flagsOf(List<String> members, Set<String> direct) {
    final flags = Uint8List((members.length + 7) ~/ 8);
    for (var i = 0; i < members.length; i++) {
      if (direct.contains(members[i])) flags[i ~/ 8] |= 1 << (i % 8);
    }
    return flags;
  }

  /// CRC-8 (polynomial 0x07) over the members' 6-byte keys in list order.
  static int checksumOf(List<String> members) {
    var crc = 0;
    for (final member in members) {
      for (var i = 0; i < member.length; i += 2) {
        crc ^= int.parse(member.substring(i, i + 2), radix: 16);
        for (var bit = 0; bit < 8; bit++) {
          crc = (crc & 0x80 != 0 ? (crc << 1) ^ 0x07 : crc << 1) & 0xFF;
        }
      }
    }
    return crc;
  }
}

/// What to tell the radio.
class V2Decision {
  /// 0 = no forwarding.
  final int maxHops;

  /// Senders to repeat at once; null = everyone.
  final Set<String>? repeat;

  /// Sender -> the forwarders to listen for before repeating.
  final Map<String, Set<String>> backup;

  /// Sender -> every phone that repeats its messages, backups included.
  final Map<String, Set<String>> repeaters;

  /// Repeating everyone because information is missing.
  final bool fallback;
  final String reason;

  const V2Decision(this.maxHops, this.repeat, this.backup, this.reason,
      {this.fallback = false, this.repeaters = const {}});
}

/// Which member list someone's #T: refers to.
enum V2List { same, differs, none, tracker }

/// What is known about one person, for the diagnostics.
class V2MemberStatus {
  final String id;
  final bool isMe;

  /// Heard within the last 10 intervals, so part of the member list.
  final bool isMember;
  final V2List list;

  /// Whom this phone says it receives directly; null if that can't be read.
  final Set<String>? direct;

  /// Location updates received directly, received repeated, and not received.
  final int heardDirect, heardRepeated, missed;
  final int? hops;

  /// Distance from this phone, by the positions last sent.
  final double? metres;
  final Duration? age;

  const V2MemberStatus({
    required this.id,
    required this.list,
    this.isMe = false,
    this.isMember = true,
    this.direct,
    this.heardDirect = 0,
    this.heardRepeated = 0,
    this.missed = 0,
    this.hops,
    this.metres,
    this.age,
  });
}

/// What is known about one fixed repeater, for the diagnostics.
class V2RepeaterStatus {
  /// As in a message's path: 1 to 3 bytes of its key.
  final String id;

  /// Whose messages it usually repeats, by what this phone hears.
  final Set<String> senders;

  /// It left out 5 messages in a row that it would have repeated.
  final bool stopped;
  final Duration age;

  const V2RepeaterStatus({
    required this.id,
    required this.senders,
    required this.stopped,
    required this.age,
  });
}

/// A fixed repeater this phone hears (3.6), called a ghost in the simulator.
class _Repeater {
  /// Sender -> whether its last five messages came through here.
  final Map<String, List<bool>> carries = {};

  /// Senders of the messages it left out since its last copy, held back until
  /// it is clear whether it has stopped.
  final List<String> missing = [];
  bool stopped = false;
  DateTime lastHeard;

  _Repeater(this.lastHeard);
}

/// Forwarding V2: for every sender, a phone that doesn't receive it directly
/// gets a forwarder, and a backup that waits. Both are its physically closest
/// direct neighbours. Every phone works that out for itself from the #T:
/// messages it has received, and so reaches the same answer.
///
/// This is the app's copy of `V2` in the simulator (LoRaSim,
/// `los/forwarding.py`), which is described in its
/// `docs/forwarding-v2-design.md`, Part 3; the section numbers below refer to
/// it. George's `forwarding_v2_test.dart` replays the simulator's decisions.
///
/// A fixed repeater repeats everything unasked, so what comes through it
/// without a teammate's help counts as received directly.
///
/// Members are 12 lower-case hex digits: the first 6 bytes of the radio's key.
class ForwardingV2 {
  static const int _window = 5, _on = 4, _off = 2; // 3.3
  static const double _memberFor = 10, _freshFor = 3.5, _lingerFor = 2;

  /// Intervals without a new member that end discovery (3.5).
  static const double _settle = 1.5;
  static const Duration _hold = Duration(minutes: 5);
  static const int _maxWireHops = 63;

  /// Later messages before a repeater's copy counts as missing, and missing
  /// copies in a row that mean it has stopped.
  static const int _pending = 4, _stoppedAfter = 5;
  static const int maxSenders = 20; // TEAM_FORWARD_LIST_MAX in the firmware

  /// A fixed repeater was found or works again (true), or has stopped.
  final void Function(String id, bool works)? onRepeater;

  ForwardingV2({this.onRepeater});

  /// Member -> whether its last five updates came without a teammate's help.
  final Map<String, List<bool>> _outcomes = {};

  /// The same, without what came through a fixed repeater.
  final Map<String, List<bool>> _near = {};

  final Map<String, _Repeater> _repeaters = {};

  /// Member -> the fixed repeaters that brought its messages.
  final Map<String, Set<String>> _through = {};

  /// Recent message -> its sender and the repeaters it was heard from.
  final Map<Object, (String, Set<String>)> _copies = {};

  /// Member -> the message of its last update.
  final Map<String, Object?> _counted = {};
  final Map<String, DateTime> _last = {};
  final Map<String, int> _path = {};
  final Map<String, bool> _direct = {};
  final Map<String, (DateTime, V2Record?)> _records = {};

  /// Phone -> its last report whose member list matched this phone's at some
  /// moment, with whom it receives directly.
  final Map<String, (DateTime, V2Record, Set<String>)> _understood = {};
  final Set<String> _trackers = {};
  final Map<String, DateTime> _strangers = {};
  final Map<String, DateTime> _linger = {};

  /// Sender -> see [chooseForwarders].
  final Map<String, Map<String, (String, String?)>> _held = {};
  final Set<String> _noRoute = {};

  /// Updates received directly, received repeated and missed; only for [status].
  final Map<String, (int, int, int)> _counts = {};

  List<String>? _outgoingMembers;
  Set<String> _outgoingDirect = const {};
  V2Record? _mine;
  Set<String> _mineDirect = const {};
  bool _discovering = true;
  DateTime? _grew;
  DateTime? _fullSince;

  double _intervals(Duration d, Duration interval) =>
      d.inMilliseconds / interval.inMilliseconds;

  // --- 3.2 to 3.4: who is here, who is direct, and telling the others

  /// This phone and everyone heard within the last 10 intervals, by key.
  List<String> members(DateTime now, String me, Duration interval) => [
        me,
        for (final e in _last.entries)
          if (_intervals(now.difference(e.value), interval) <= _memberFor)
            e.key,
      ]..sort();

  Set<String> get direct => {
        for (final e in _direct.entries)
          if (e.value) e.key,
      };

  /// Updates missed since the last one. One counts once it is half an
  /// interval late.
  int _missed(DateTime now, String m, Duration interval) =>
      math.min(_allMissed(now, m, interval), _window);

  int _allMissed(DateTime now, String m, Duration interval) => math.max(
      0, (_intervals(now.difference(_last[m]!), interval) - 0.5).floor());

  List<bool> _lastFive(List<bool> outcomes) => outcomes.length <= _window
      ? outcomes
      : outcomes.sublist(outcomes.length - _window);

  void _refresh(DateTime now, Duration interval) {
    for (final e in _outcomes.entries) {
      // With its repeaters stopped, only what this phone hears itself counts.
      final by = _through[e.key] ?? const {};
      final alone =
          by.isNotEmpty && by.every((r) => _repeaters[r]!.stopped);
      final w = _lastFive([
        ...alone ? _near[e.key]! : e.value,
        ...List.filled(_missed(now, e.key, interval), false),
      ]);
      final heard = w.where((direct) => direct).length;
      if (heard >= _on) {
        _direct[e.key] = true;
      } else if (alone || w.length == _window && heard <= _off) {
        _direct[e.key] = false;
      }
    }
  }

  /// A location update from [peer]. [record] is null if it carried none this
  /// app can read, as from a tracker or a phone on V1. [message] is the one
  /// its copies were reported under. [me] is null while it isn't known.
  void heard(
    DateTime now,
    String peer, {
    required String? me,
    required int pathLen,
    required String name,
    required Duration interval,
    V2Record? record,
    bool isTracker = false,
    Object? message,
  }) {
    final direct = pathLen == 0;
    final unaided =
        direct || (_copies[message]?.$2.isNotEmpty ?? false);
    _notARepeater(peer);
    final last = _last[peer];
    final (heardDirect, heardRepeated, missed) = _counts[peer] ?? (0, 0, 0);
    _counts[peer] = (
      heardDirect + (direct ? 1 : 0),
      heardRepeated + (direct ? 0 : 1),
      missed + (last == null ? 0 : _allMissed(now, peer, interval)),
    );
    final List<bool> before, nearBefore;
    if (last != null &&
        _intervals(now.difference(last), interval) <= _memberFor) {
      final missing = List.filled(_missed(now, peer, interval), false);
      before = [..._outcomes[peer]!, ...missing];
      nearBefore = [..._near[peer]!, ...missing];
    } else {
      // The first update stands for the ones before it, so a neighbour counts
      // as direct at once.
      before = List.filled(_window, unaided);
      nearBefore = List.filled(_window, direct);
      _grew = now;
    }
    _outcomes[peer] = _lastFive([...before, unaided]);
    _near[peer] = _lastFive([...nearBefore, direct]);
    _counted[peer] = message;
    _last[peer] = now;
    _path[peer] = pathLen;
    _strangers.remove(name);
    isTracker ? _trackers.add(peer) : _trackers.remove(peer);
    if (!isTracker) _records[peer] = (now, record);
    // No longer on V2, so its earlier reports don't count either.
    if (record == null) _understood.remove(peer);
    if (me != null) _understand(members(now, me, interval));
    _refresh(now, interval);
  }

  void _understand(List<String> members) {
    for (final MapEntry(key: m, value: (at, record)) in _records.entries) {
      final direct = record?.directOf(members);
      if (direct != null) _understood[m] = (at, record!, direct);
    }
  }

  /// A location update from someone whose key isn't known yet.
  void heardStranger(DateTime now, String name) => _strangers[name] = now;

  // --- 3.6, fixed repeaters. They are found and judged from the messages this
  // phone hears, never by a timer: silence says nothing about a repeater.

  /// A copy of [message] from [sender] (this phone included) was heard, or it
  /// was sent. [path] holds the start of the key of each radio that repeated
  /// it. An entry that matches nobody in [team] or heard so far is a fixed
  /// repeater. One that looks like a teammate counts as one: the phones then
  /// repeat more than needed, never less.
  void copy(DateTime now, String me, Duration interval, String sender,
      Object message, List<String> path,
      {Iterable<String> team = const []}) {
    if (!_copies.containsKey(message)) {
      _copies[message] = (sender, {});
      if (_copies.length > _pending) {
        _judge(_copies.remove(_copies.keys.first)!);
      }
    }
    bool isTeammate(String entry) =>
        me.startsWith(entry) ||
        _last.keys.any((m) => m.startsWith(entry)) ||
        team.any((m) => m.startsWith(entry));
    if (path.isEmpty || path.any(isTeammate)) return;

    // The last one is the one this phone hears. The sender chooses how many
    // bytes of each key its messages' paths hold.
    final id = _repeaters.keys.firstWhere(
        (r) => r.startsWith(path.last) || path.last.startsWith(r),
        orElse: () => path.last);
    _copies[message]!.$2.add(id);
    final known = _repeaters[id];
    final repeater = _repeaters[id] = (known ?? _Repeater(now))
      ..lastHeard = now;
    if (known == null || known.stopped) onRepeater?.call(id, true);
    for (final s in repeater.missing) {
      _carried(repeater, s, false);
    }
    repeater.missing.clear();
    repeater.stopped = false;
    if (sender == me) return;
    (_through[sender] ??= {}).add(id);
    if (_counted[sender] == message) {
      // A later copy of an update already counted.
      _outcomes[sender]!.last = true;
      _refresh(now, interval);
    }
  }

  void _carried(_Repeater r, String sender, bool heard) =>
      r.carries[sender] = _lastFive([...?r.carries[sender], heard]);

  bool _usuallyCarries(_Repeater r, String sender) =>
      (r.carries[sender] ?? const []).where((heard) => heard).length >= _on;

  /// Every message shows whether the repeaters still do their work.
  void _judge((String, Set<String>) copies) {
    final (sender, heardFrom) = copies;
    for (final MapEntry(key: id, value: r) in _repeaters.entries) {
      final heard = heardFrom.contains(id);
      if (heard || !_usuallyCarries(r, sender)) {
        _carried(r, sender, heard);
      } else {
        r.missing.add(sender);
      }
      if (r.missing.length >= _stoppedAfter && !r.stopped) {
        r.stopped = true;
        onRepeater?.call(id, false);
      }
    }
  }

  /// [peer] turns out to be a teammate.
  void _notARepeater(String peer) {
    for (final id in _repeaters.keys.where(peer.startsWith).toList()) {
      _repeaters.remove(id);
      for (final by in _through.values) {
        by.remove(id);
      }
    }
  }

  /// The member list and flags for the next #T:. [sent] goes by the latest.
  (List<String>, Set<String>) outgoing(
      DateTime now, String me, Duration interval) {
    _refresh(now, interval);
    _outgoingDirect = direct;
    return (_outgoingMembers = members(now, me, interval), _outgoingDirect);
  }

  /// This phone's own update went out from here.
  void sent(double latitude, double longitude) {
    final members = _outgoingMembers;
    if (members == null) return;
    // As it arrives at the others, so that all compare the same distances.
    double onAir(double degrees) => (degrees * 1e7).toInt() / 1e7;
    _mine = V2Record(
      latitude: onAir(latitude),
      longitude: onAir(longitude),
      memberCount: members.length,
      flags: V2Record.flagsOf(members, _outgoingDirect),
      checksum: V2Record.checksumOf(members),
    );
    _mineDirect = _outgoingDirect;
    lastSent = (members, _outgoingDirect);
  }

  /// Member list and direct ones in this phone's last #T:.
  (List<String>, Set<String>)? lastSent;

  // --- Diagnostics. They only read, so looking doesn't change a decision.

  /// This phone first, then everyone heard so far, by key.
  List<V2MemberStatus> status(DateTime now, String me, Duration interval) {
    final members = this.members(now, me, interval);
    final metres = metresFrom(me, me);
    return [
      V2MemberStatus(id: me, isMe: true, list: V2List.same, direct: direct),
      for (final m in _last.keys.toList()..sort())
        () {
          final record = _records[m]?.$2;
          final flags = record?.directOf(members);
          final (heardDirect, heardRepeated, missed) = _counts[m]!;
          return V2MemberStatus(
            id: m,
            isMember: members.contains(m),
            list: _trackers.contains(m)
                ? V2List.tracker
                : record == null
                    ? V2List.none
                    : flags == null
                        ? V2List.differs
                        : V2List.same,
            direct: _trackers.contains(m) ? null : flags,
            heardDirect: heardDirect,
            heardRepeated: heardRepeated,
            missed: missed + _allMissed(now, m, interval),
            hops: _path[m],
            metres: metres[m],
            age: now.difference(_last[m]!),
          );
        }(),
    ];
  }

  /// The fixed repeaters this phone has heard, by key.
  List<V2RepeaterStatus> repeaterStatus(DateTime now) => [
        for (final id in _repeaters.keys.toList()..sort())
          V2RepeaterStatus(
            id: id,
            senders: {
              for (final s in _repeaters[id]!.carries.keys)
                if (_usuallyCarries(_repeaters[id]!, s)) s,
            },
            stopped: _repeaters[id]!.stopped,
            age: now.difference(_repeaters[id]!.lastHeard),
          ),
      ];

  /// Distance from [id] to every other phone, by the positions last sent.
  Map<String, double> metresFrom(String id, String me) {
    final positions = {
      if (_mine != null) me: _mine!,
      for (final e in _records.entries)
        if (e.value.$2 != null) e.key: e.value.$2!,
    };
    final from = positions[id];
    return {
      if (from != null)
        for (final e in positions.entries)
          if (e.key != id) e.key: _metres(from, e.value),
    };
  }

  // --- 3.5 and 3.7: is the information complete, and what to tell the radio

  V2Decision decide(DateTime now, String me, Duration interval) {
    _refresh(now, interval);
    bool fresh(DateTime t) =>
        _intervals(now.difference(t), interval) <= _freshFor;

    final members = this.members(now, me, interval);
    final others = [
      for (final m in members)
        if (m != me) m,
    ];
    if (others.length < 2) {
      _fullSince = null;
      return const V2Decision(
          0, null, {}, 'Forwarding off: fewer than 2 others heard');
    }
    final hops =
        (others.map((m) => _path[m]!).reduce(math.max) + 1).clamp(1, _maxWireHops);
    if (_discovering) {
      if (_intervals(now.difference(_grew!), interval) < _settle) {
        return const V2Decision(0, null, {},
            'No repeats during discovery: still hearing new members');
      }
      _discovering = false;
    }

    final phones = [
      for (final m in members)
        if (!_trackers.contains(m)) m,
    ];
    final positions = <String, V2Record>{};
    final direct = <String, Set<String>>{};
    final missing = <String>[];
    final silent = <String>[];
    _understand(members);
    for (final m in phones) {
      if (m == me) continue;
      final report = _understood[m];
      if (report != null && !fresh(_last[m]!)) {
        silent.add(m);
        positions[m] = report.$2;
      } else if (report != null && fresh(report.$1)) {
        // Its latest may refer to another list: lists differ for a moment
        // whenever somebody leaves them.
        positions[m] = report.$2;
        direct[m] = report.$3;
      } else {
        missing.add(m);
      }
    }
    // A silent phone is taken to be where it last was, with links only to
    // those who still say they hear it. This phone has missed too many of its
    // messages to be one of them.
    final heardBy = {
      for (final m in silent)
        m: {
          for (final e in direct.entries)
            if (e.value.contains(m)) e.key,
        },
    };
    final strangers = [
      for (final e in _strangers.entries)
        if (fresh(e.value)) e.key,
    ];
    final mine = _mine;
    if (missing.isNotEmpty || strangers.isNotEmpty || mine == null) {
      _fullSince = null;
      final why = missing.isNotEmpty
          ? 'no matching record from ${_list(missing)}'
          : strangers.isNotEmpty
              ? 'heard ${strangers.length} whose key is not known yet'
              : "hasn't sent its own record yet";
      return V2Decision(hops, null, const {}, 'Repeats everyone: $why',
          fallback: true);
    }
    positions[me] = mine;
    direct[me] = _mineDirect;
    direct.addAll(heardBy);

    final everyoneDirect = phones.every(
        (z) => members.every((a) => a == z || direct[z]!.contains(a)));
    if (everyoneDirect) {
      _fullSince ??= now;
      if (now.difference(_fullSince!) >= _hold) {
        return const V2Decision(0, null, {},
            'Forwarding off: everyone has received everyone directly for 5 min');
      }
    } else {
      _fullSince = null;
    }

    // Nobody hears them, so nobody can help them, nor can they help.
    direct.removeWhere((m, _) => heardBy[m]?.isEmpty ?? false);

    final repeat = <String>{};
    final backup = <String, Set<String>>{};
    final repeaters = <String, Set<String>>{};
    _noRoute.clear();
    for (final s in others) {
      final roles = chooseForwarders(s, members, positions, direct,
          held: _held.putIfAbsent(s, () => {}));
      // The phone furthest from the sender never has a role otherwise.
      if (roles.length == direct.length) _noRoute.add(s);
      repeaters[s] = roles.keys.toSet();
      final waits = roles[me];
      if (waits == null) continue;
      waits.isEmpty ? repeat.add(s) : backup[s] = waits;
    }
    final until = now.add(interval * _lingerFor);
    for (final s in repeat) {
      _linger[s] = until;
    }
    for (final e in _linger.entries) {
      if (e.value.isAfter(now)) {
        repeat.add(e.key);
        backup.remove(e.key);
      }
    }
    if (repeat.length > maxSenders) {
      return V2Decision(hops, null, const {},
          'Repeats everyone: more than $maxSenders senders to forward');
    }
    return V2Decision(hops, repeat, backup, _describe(repeat, backup),
        repeaters: repeaters);
  }

  String _describe(Set<String> repeat, Map<String, Set<String>> backup) {
    final chosen = repeat.difference(_noRoute);
    final lost = repeat.intersection(_noRoute);
    final parts = [
      if (chosen.isNotEmpty) 'Forwarder for ${_list(chosen)}',
      if (lost.isNotEmpty)
        'repeats ${_list(lost)}, as every phone does: nobody receives them reliably',
      for (final e in backup.entries)
        'backup for ${_list([e.key])}, behind ${_list(e.value)}',
    ];
    return parts.isEmpty
        ? 'Repeats nobody: others cover every sender'
        : parts.join('; ');
  }

  /// Short keys, so the log names nobody.
  String _list(Iterable<String> members) =>
      (members.map((m) => m.substring(0, 4)).toList()..sort()).join(', ');
}

/// 3.6: who repeats [sender]'s messages. Phone -> the forwarders it waits for;
/// an empty set means it repeats at once.
///
/// [positions] and [direct] hold every phone. Members without [direct] are
/// trackers, which only send, and silent phones that nobody hears.
///
/// The closest phone forwards. GPS error must not keep changing which one that
/// is, so phones at most [_sameDistance] further count as equally close, and
/// the first in the member list goes first. Whoever already has the role, by
/// [held], counts as equally close up to twice that.
///
/// [held]: phone that needs help -> its forwarder and backup from last time.
/// Updated here.
Map<String, Set<String>> chooseForwarders(
  String sender,
  List<String> members,
  Map<String, V2Record> positions,
  Map<String, Set<String>> direct, {
  Map<String, (String, String?)>? held,
}) {
  final phones = [
    for (final m in members)
      if (direct.containsKey(m)) m,
  ];
  bool hears(String z, String a) => direct[z]!.contains(a);

  final distance = {sender: 0};
  final order = [sender];
  for (var i = 0; i < order.length; i++) {
    final a = order[i];
    for (final z in phones) {
      if (!distance.containsKey(z) &&
          hears(z, a) &&
          (a == sender || hears(a, z))) {
        distance[z] = distance[a]! + 1;
        order.add(z);
      }
    }
  }
  if (distance.length == 1) {
    // Nobody receives the sender reliably: every phone repeats.
    return {for (final z in phones) z: <String>{}};
  }

  final role = <String, Set<String>>{};
  for (final z in phones) {
    final hopsToZ = distance[z];
    if (hopsToZ != null && hopsToZ < 2) continue;
    // Without a known route to z, the closest phones that get the message try.
    final able = [
      for (final r in phones)
        if (r != sender &&
            distance.containsKey(r) &&
            (hopsToZ == null ||
                distance[r]! < hopsToZ && hears(z, r) && hears(r, z)))
          r,
    ];
    if (able.isEmpty) continue;
    final metres = {
      for (final r in able) r: _metres(positions[r]!, positions[z]!),
    };
    String take(String? holder) {
      final closest = able.map((r) => metres[r]!).reduce(math.min);
      final best = able
          .where((r) =>
              metres[r]! <=
              closest + _sameDistance * (r == holder ? 2 : 1))
          .reduce((a, b) => a.compareTo(b) < 0 ? a : b);
      able.remove(best);
      return best;
    }

    final before = held?[z];
    final forwarder = take(before?.$1);
    final backup = able.isEmpty ? null : take(before?.$2);
    held?[z] = (forwarder, backup);
    role[forwarder] = {};
    if (backup != null && !(role[backup]?.isEmpty ?? false)) {
      (role[backup] ??= {}).add(forwarder);
    }
  }
  return role;
}

const double _sameDistance = 30; // metres

double _metres(V2Record a, V2Record b) {
  const radius = 6371000.0, rad = math.pi / 180;
  final dLat = (b.latitude - a.latitude) * rad;
  final dLon = (b.longitude - a.longitude) * rad;
  final h = math.pow(math.sin(dLat / 2), 2) +
      math.cos(a.latitude * rad) *
          math.cos(b.latitude * rad) *
          math.pow(math.sin(dLon / 2), 2);
  return 2 * radius * math.asin(math.min(1, math.sqrt(h)));
}
