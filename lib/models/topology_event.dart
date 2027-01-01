// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:meshcore_team/models/topology_message.dart';

/// A parsed #T: event received from the channel.
///
/// Emitted by [MessageRepository.topologyStream] after every successfully
/// parsed topology channel message. Forwarding strategies subscribe to this
/// stream to maintain an up-to-date view of the network graph.
class TopologyEvent {
  /// Display name of the sender as reported in the channel message.
  final String senderName;

  /// 12-char lowercase hex (first 6 bytes of the sender's public key), or null
  /// for a sender only known by name.
  final String? senderPubKeyHex;

  /// Parsed topology payload including the raw neighbor bitmap and position.
  final TopologyMessage message;

  /// Number of hops the packet took to reach this device (0 = direct).
  final int pathLen;

  /// Wall-clock time this event was received.
  final DateTime receivedAt;

  /// When the sender sent it, by its clock (Unix seconds).
  final int? sentAt;

  const TopologyEvent({
    required this.senderName,
    required this.senderPubKeyHex,
    required this.message,
    required this.pathLen,
    required this.receivedAt,
    this.sentAt,
  });
}
