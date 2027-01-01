// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:typed_data';

/// Who repeats whose messages, in the order in which they take turns
/// (CMD_SET_TURN_LIST, firmware docs/TEAM.md T-18). Empty: no turns.
class TurnList {
  static const int maxMembers = 24;

  /// First 3 bytes of each member's key, in slot order, with this radio.
  final List<Uint8List> members;

  /// For each of [members], who repeats its messages: bit n = members[n].
  final List<int> repeaters;

  const TurnList(this.members, this.repeaters);
}
