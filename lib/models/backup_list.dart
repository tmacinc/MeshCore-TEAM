// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:typed_data';

/// Senders the radio repeats only if it doesn't hear their forwarders do so
/// first (CMD_SET_BACKUP_LIST, firmware docs/TEAM.md T-17).
class BackupList {
  static const int maxForwarders = 8;
  static const int maxSenders = 20;

  /// First 3 bytes of each forwarder's key.
  final List<Uint8List> forwarders;

  /// First 6 bytes of the sender's key, and which [forwarders] to listen for:
  /// bit n = forwarders[n].
  final List<(Uint8List, int)> senders;

  const BackupList(this.forwarders, this.senders);
}
