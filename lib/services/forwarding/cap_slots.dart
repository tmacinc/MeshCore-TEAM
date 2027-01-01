// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:convert';

/// How this phone knows a slot: announced in a #CAP, seen twice in a row in
/// the sending times, or seen once.
enum SlotSource { announced, observed, seenOnce }

/// Somebody whose slot is known.
class SlotHolder {
  /// Radio name, and the first 6 bytes of the radio's key in hex once known.
  String name;
  String? key;
  int? _confirmed, _tentative;
  bool _announced = false, _quietNoted = false;
  late DateTime _heard;

  SlotHolder._(this.name, this.key);

  int get _number => CapSlots.nameNumber(name);
}

/// CAP slots: every phone sends its location at its own time within the
/// minute, and announces that slot in its #CAP.
///
/// This is the app's copy of `CapSlots` in the simulator (LoRaSim,
/// `los/timing.py`), described in its `docs/cap-slots-design.md`; the rule
/// numbers below refer to it. George's `cap_slots_test.dart` replays the
/// simulator's choices. It only decides. ForwardingPolicyService runs the
/// timers, and the senders keep to the slot ([SlotSchedule]).
class CapSlots {
  static const int slotSeconds = 2;
  static const List<int> intervals = [30, 60, 120, 180];

  /// The supported interval for a setting: the same, or the next longer one.
  static int intervalFor(int seconds) =>
      intervals.firstWhere((i) => i >= seconds, orElse: () => intervals.last);

  final String Function() ownName;
  int _interval = 60;

  /// What it did and why, for the log.
  final void Function(String)? onLog;

  CapSlots({required this.ownName, this.onLog});

  final List<SlotHolder> _holders = [];

  /// This phone's slot; null until [choose].
  int? slot;

  /// Another phone holds this one's slot: call [move] after a short random
  /// wait, so that several don't move at once (rule 6).
  bool mustMove = false;
  bool _quiet = false;

  /// Seconds after which the slots repeat.
  int get period => periodFor(_interval);
  static int periodFor(int interval) => interval == 30 ? 30 : 60;
  int get count => period ~/ slotSeconds;

  set interval(int seconds) {
    if (periodFor(seconds) != period) release(); // the numbers change meaning
    _interval = seconds;
  }

  void release() {
    slot = null;
    mustMove = false;
  }

  /// FNV-1a, 32 bit: settles ties the same way on every phone.
  static int nameNumber(String name) {
    var h = 2166136261;
    for (final b in utf8.encode(name)) {
      h = ((h ^ b) * 16777619) & 0xFFFFFFFF;
    }
    return h;
  }

  /// Middle of the widest gap between [taken], out of [count] slots.
  static int widestGap(Set<int> taken, int count, int number) {
    if (taken.isEmpty) return number % count;
    final t = taken.toList()..sort();
    int size(int i) => (t[(i + 1) % t.length] - t[i] - 1) % count + 1;
    final sizes = [for (var i = 0; i < t.length; i++) size(i)];
    final widest = sizes.reduce((a, b) => a > b ? a : b);
    final ties = [
      for (var i = 0; i < t.length; i++)
        if (sizes[i] == widest) t[i] + widest ~/ 2,
    ];
    return ties[number % ties.length] % count;
  }

  int? _slotOf(SlotHolder h) {
    final s = h._confirmed ?? h._tentative;
    return s == null ? null : s % count;
  }

  /// Slots held by others.
  Set<int> get taken => {
        for (final h in _holders)
          if (_slotOf(h) case final s?) s,
      };

  List<(SlotHolder, int, SlotSource)> get holders => [
        for (final h in _holders)
          if (_slotOf(h) case final s?)
            (
              h,
              s,
              h._confirmed == null
                  ? SlotSource.seenOnce
                  : h._announced
                      ? SlotSource.announced
                      : SlotSource.observed
            ),
      ];

  // --- 3, 6, 8: choosing and moving

  void choose() {
    if (slot != null) return;
    final known = taken.length;
    slot = _pick();
    onLog?.call('Takes slot $slot: $known slots known to be taken');
  }

  int _pick() => widestGap(taken, count, nameNumber(ownName()));

  void move() {
    final from = slot;
    if (!mustMove || from == null) return;
    mustMove = false;
    if (!_quiet && !_holders.any((h) => h._confirmed == from)) {
      onLog?.call('Stays in slot $from: the other phone has already moved');
      return;
    }
    slot = _pick();
    onLog?.call('Moves from slot $from to $slot');
  }

  /// At each update of our own. Silence frees no slot, but somebody last heard
  /// in this one may be sending at the same moment as we do.
  void checkQuiet(DateTime now) {
    for (final h in _holders) {
      if (slot != null &&
          !h._quietNoted &&
          now.difference(h._heard).inMilliseconds > 3500 * _interval &&
          (h._confirmed == slot || h._tentative == slot)) {
        h._quietNoted = true;
        _mustMove('Somebody went quiet in the same slot', quiet: true);
      }
    }
  }

  void _mustMove(String why, {bool quiet = false}) {
    if (mustMove) return;
    mustMove = true;
    _quiet = quiet;
    onLog?.call('$why: will move from slot $slot');
  }

  // --- 5: who holds what

  SlotHolder _heard(DateTime now, String name, String? key) {
    var h = _holders
        .where((h) => key != null && h.key == key || h.key == null && h.name == name)
        .firstOrNull;
    if (h == null && key == null) {
      h = _holders.where((h) => h.name == name).firstOrNull;
    }
    if (h == null) _holders.add(h = SlotHolder._(name, key));
    return h
      ..name = name
      ..key = key ?? h.key
      .._heard = now
      .._quietNoted = false;
  }

  /// A location update sent at [sentAt] (Unix seconds).
  void heardUpdate(DateTime now, String name, String? key, int sentAt) {
    final h = _heard(now, name, key);
    final s = sentAt % period ~/ slotSeconds;
    if (s == h._confirmed) {
      h._tentative = null;
    } else if (s == h._tentative) {
      h._confirmed = s;
      h._announced = false;
      h._tentative = null;
    } else {
      h._tentative = s;
    }
    if (h._confirmed == s) _checkClash(h);
  }

  /// A #CAP announcing [slot].
  void heardCap(DateTime now, String name, String? key, int slot) {
    final h = _heard(now, name, key);
    h._confirmed = slot % count;
    h._announced = true;
    h._tentative = null;
    _checkClash(h);
  }

  void _checkClash(SlotHolder h) {
    if (slot != null &&
        h._confirmed == slot &&
        nameNumber(ownName()) >= h._number) {
      _mustMove('Somebody else has the same slot, and stays');
    }
  }

  /// The user removed this person from the map (rule 8).
  void free(String? key, String? name) => _holders.removeWhere(
      (h) => h.key == null ? h.name == name : h.key == key);

  /// [keys] by slot; those without one last, by key. [me] is this phone.
  List<String> inOrder(Iterable<String> keys, String me) {
    final slots = {
      for (final h in _holders)
        if (h.key != null) h.key!: _slotOf(h),
      me: slot,
    };
    return keys.toList()
      ..sort((a, b) {
        final bySlot = (slots[a] ?? count).compareTo(slots[b] ?? count);
        return bySlot != 0 ? bySlot : a.compareTo(b);
      });
  }
}

/// When to send so as to keep to a slot. Times are Unix milliseconds. Android
/// has its own copy (SlotSchedule.kt): keep them the same.
class SlotSchedule {
  /// A phone sends at the middle of its slot, plus or minus this at random.
  static const int jitterMs = 500;
  static const int _slotMs = CapSlots.slotSeconds * 1000;

  final int slot;
  final int intervalSeconds;
  const SlotSchedule(this.slot, this.intervalSeconds);

  int get _periodMs => CapSlots.periodFor(intervalSeconds) * 1000;

  /// Middle of the slot's turn nearest to one interval after the last update.
  int first(int nowMs, int lastSentMs) {
    final offset = slot * _slotMs + _slotMs ~/ 2;
    final due = lastSentMs + intervalSeconds * 1000;
    return _after(nowMs,
        ((due - offset) / _periodMs).round() * _periodMs + offset, _periodMs);
  }

  /// The turn after the one at [middleMs].
  int next(int nowMs, int middleMs) {
    final step = intervalSeconds * 1000;
    return _after(nowMs, middleMs + step, step);
  }

  static int _after(int nowMs, int middleMs, int stepMs) {
    while (middleMs <= nowMs + jitterMs) {
      middleMs += stepMs;
    }
    return middleMs;
  }

  /// Middle of the next slot nobody else holds, for an update because of
  /// distance; null if every slot is taken.
  int? nextFree(int nowMs, Set<int> taken) {
    final count = _periodMs ~/ _slotMs;
    for (var i = nowMs ~/ _slotMs; i < nowMs ~/ _slotMs + 2 * count; i++) {
      final middle = i * _slotMs + _slotMs ~/ 2;
      final s = i % count;
      if (middle > nowMs + jitterMs && (s == slot || !taken.contains(s))) {
        return middle;
      }
    }
    return null;
  }
}
