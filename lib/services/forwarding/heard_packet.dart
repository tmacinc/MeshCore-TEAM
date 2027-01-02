// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:cryptography/cryptography.dart'
    show Mac, MacAlgorithm, PaddingAlgorithm, SecretBox, SecretKeyData;
import 'package:cryptography/dart.dart' show DartAesCbc;

/// One copy of a team message as the radio heard it. The radio passes on every
/// copy (PUSH_LOG_RX_DATA), while the message itself arrives only once.
class HeardPacket {
  final String sender;

  /// When the sender sent it, by its clock (Unix seconds).
  final int sentAt;

  /// A location update: #T: or #TEL:.
  final bool isUpdate;

  /// Who repeated this copy, in order: the first 1 to 3 bytes of each radio's
  /// key, in lower-case hex. Empty if it came straight from the sender.
  final List<String> path;

  const HeardPacket({
    required this.sender,
    required this.sentAt,
    required this.isUpdate,
    required this.path,
  });

  static const int _groupText = 5; // PAYLOAD_TYPE_GRP_TXT
  static const int _macLength = 2, _blockLength = 16;

  /// Reads [raw] as the firmware does (`Packet::readFrom`,
  /// `Utils::MACThenDecrypt`). Null unless it is a text on the channel with
  /// this key.
  static Future<HeardPacket?> read(Uint8List raw, List<int> channelKey) async {
    if (raw.isEmpty) return null;
    final header = raw[0];
    final route = header & 3; // 0 = flood with transport codes, 1 = flood
    if (route > 1 || header >> 2 & 15 != _groupText) return null;
    final lengthAt = route == 0 ? 5 : 1;
    if (raw.length <= lengthAt) return null;
    final count = raw[lengthAt] & 63, size = (raw[lengthAt] >> 6) + 1;
    final pathAt = lengthAt + 1;
    final macAt = pathAt + count * size + 1; // after the channel's hash
    final cipherAt = macAt + _macLength;
    if (size > 3 || raw.length <= cipherAt) return null;

    final cipher = raw.sublist(cipherAt);
    if (cipher.length % _blockLength != 0) return null;
    final mac = Hmac(sha256, channelKey).convert(cipher).bytes;
    if (raw[macAt] != mac[0] || raw[macAt + 1] != mac[1]) return null;

    final plain = await _decrypt(cipher, channelKey);
    if (plain[4] >> 2 != 0) return null; // not plain text
    final end = plain.indexOf(0, 5);
    final text = utf8.decode(
      plain.sublist(5, end < 0 ? plain.length : end),
      allowMalformed: true,
    );
    final split = text.indexOf(': ');
    if (split < 0) return null;
    final content = text.substring(split + 2);
    return HeardPacket(
      sender: text.substring(0, split),
      sentAt: ByteData.sublistView(plain).getUint32(0, Endian.little),
      isUpdate: content.startsWith('#T:') || content.startsWith('#TEL:'),
      path: [
        for (var i = 0; i < count; i++)
          [
            for (final b in raw.sublist(
              pathAt + i * size,
              pathAt + (i + 1) * size,
            ))
              b.toRadixString(16).padLeft(2, '0'),
          ].join(),
      ],
    );
  }

  /// AES-128 in ECB mode, which the library only has as CBC: that adds the
  /// previous block to each, so this takes it off again.
  static Future<Uint8List> _decrypt(Uint8List cipher, List<int> key) async {
    const aes = DartAesCbc.with128bits(
      macAlgorithm: MacAlgorithm.empty,
      paddingAlgorithm: PaddingAlgorithm.zero,
    );
    final chained = await aes.decrypt(
      SecretBox(cipher, nonce: Uint8List(_blockLength), mac: Mac.empty),
      secretKey: SecretKeyData(key),
    );
    // The library drops zeros at the end.
    final plain = Uint8List(cipher.length)..setAll(0, chained);
    for (var i = _blockLength; i < plain.length; i++) {
      plain[i] ^= cipher[i - _blockLength];
    }
    return plain;
  }
}
