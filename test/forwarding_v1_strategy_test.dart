// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/models/telemetry_event.dart';
import 'package:meshcore_team/models/telemetry_message.dart';
import 'package:meshcore_team/services/forwarding/forwarding_strategy.dart';
import 'package:meshcore_team/services/forwarding/forwarding_v1_strategy.dart';
import 'package:meshcore_team/services/peer_directory.dart';

/// V1 never reads the peer directory.
class _UnusedPeers extends Fake implements PeerDirectory {}

final _key = Uint8List.fromList(List<int>.filled(32, 1));

final _input = ForwardingStrategyInput(
  peers: _UnusedPeers(),
  contacts: [
    ContactData(
      publicKey: _key,
      hash: 1,
      name: 'Far',
      lastSeen: 0,
      isRepeater: false,
      isRoomServer: false,
      isDirect: false,
      hopCount: 0,
      isOutOfRange: false,
      isAutonomousDevice: false,
      isFavorite: false,
      hideOnMap: false,
    ),
  ],
);

TelemetryEvent _tel(int pathLen, {bool needsForwarding = true}) =>
    TelemetryEvent(
      senderName: 'Far',
      peerId: 1,
      radioPublicKey: _key,
      telemetry: TelemetryMessage(
        latitude: 0,
        longitude: 0,
        companionBatteryMilliVolts: null,
        phoneBatteryMilliVolts: null,
        needsForwarding: needsForwarding,
        maxPathObserved: pathLen,
      ),
      pathLen: pathLen,
      receivedAt: DateTime.now(),
    );

void main() {
  late ForwardingV1Strategy strategy;
  setUp(() => strategy = ForwardingV1Strategy());
  tearDown(() => strategy.reset());

  test('maxHops follows the observed path up and back down', () {
    for (final hops in [0, 1, 3, 4, 7, 12, 5, 2]) {
      strategy.onTelemetry(_tel(hops));
      expect(strategy.compute(_input).maxHops, hops + 1, reason: '$hops hops');
    }
  });

  test('maxHops never exceeds the 6-bit wire limit', () {
    strategy.onTelemetry(_tel(63));
    expect(strategy.compute(_input).maxHops, 63);
  });

  test('forwarding stays off when nobody needs it', () {
    strategy.onTelemetry(_tel(6, needsForwarding: false));
    expect(strategy.compute(_input).maxHops, 0);
  });
}
