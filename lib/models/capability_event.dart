// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:meshcore_team/models/capability_message.dart';

/// A #CAP: received on the tracking channel.
class CapabilityEvent {
  final String senderName;

  /// 12-char lowercase hex (first 6 bytes of the radio's key), when known.
  final String? senderPubKeyHex;
  final CapabilityMessage message;
  final DateTime receivedAt;

  const CapabilityEvent({
    required this.senderName,
    required this.senderPubKeyHex,
    required this.message,
    required this.receivedAt,
  });
}
