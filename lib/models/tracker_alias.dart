// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:convert';

import 'package:meshcore_team/models/capability_message.dart';

/// Why the radio would refuse a tracker name.
enum TrackerAliasProblem { tooLong, controlCharacter }

/// The name an autonomous tracker announces itself under in its own `#CAP:`
/// (custom firmware, CMD 203/204). The rules match the firmware's, which
/// rejects the whole settings command when one is broken: at most
/// [CapabilityMessage.maxAliasBytes] UTF-8 bytes, no control characters.
/// Empty means teammates see the radio name.
TrackerAliasProblem? trackerAliasProblem(String alias) {
  if (alias.codeUnits.any((c) => c < 0x20 || c == 0x7F)) {
    return TrackerAliasProblem.controlCharacter;
  }
  if (utf8.encode(alias).length > CapabilityMessage.maxAliasBytes) {
    return TrackerAliasProblem.tooLong;
  }
  return null;
}
