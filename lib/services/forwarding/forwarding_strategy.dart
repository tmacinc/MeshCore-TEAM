// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:typed_data';

import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/models/backup_list.dart';
import 'package:meshcore_team/models/telemetry_event.dart';
import 'package:meshcore_team/models/topology_event.dart';
import 'package:meshcore_team/models/turn_list.dart';
import 'package:meshcore_team/services/peer_directory.dart';

class ForwardingDecision {
  final int maxHops;
  final List<Uint8List> prefixes;

  /// Senders this radio backs up; null if the strategy doesn't use backups.
  final BackupList? backup;

  /// The order of repeats; null if the strategy doesn't use turns.
  final TurnList? turns;
  final String strategyMode;
  final String reason;

  /// Whether this node currently needs forwarding — broadcast in outgoing #TEL.
  final bool needsForwarding;

  /// Max path length this node has observed — broadcast in outgoing #TEL.
  final int maxPathObserved;

  const ForwardingDecision({
    required this.maxHops,
    required this.prefixes,
    required this.strategyMode,
    required this.reason,
    this.backup,
    this.turns,
    this.needsForwarding = false,
    this.maxPathObserved = 0,
  });
}

class ForwardingStrategyInput {
  final List<ContactData> contacts;

  /// Peer identity, including capability flags learned from `#CAP:`.
  /// Missing or stale capability state must be treated as stock firmware.
  final PeerDirectory peers;

  const ForwardingStrategyInput({
    required this.contacts,
    required this.peers,
  });
}

abstract class ForwardingStrategy {
  String get modeKey;

  /// Called by [ForwardingPolicyService] for every parsed #TEL event while
  /// this strategy is active. Strategies that maintain reactive state
  /// (e.g. ForwardingV1Strategy) override this; the default is a no-op.
  void onTelemetry(TelemetryEvent event) {}

  /// Called by [ForwardingPolicyService] for every parsed #T: topology event
  /// while this strategy is active. The default is a no-op; topology-aware
  /// strategies override this to update their internal graph model.
  void onTopology(TopologyEvent event) {}

  /// Compute the current forwarding decision from the latest contact snapshot.
  /// Called periodically and on contact-list changes.
  ForwardingDecision compute(ForwardingStrategyInput input);

  /// Called when the companion switches or the engine stops, so the strategy
  /// can reset any accumulated state.
  void reset() {}
}
