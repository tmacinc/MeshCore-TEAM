// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:math' show Random;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart' as latlong2;
import 'package:rxdart/rxdart.dart';
import 'package:uuid/uuid.dart';
import 'package:meshcore_team/ble/ble_commands.dart';
import 'package:meshcore_team/ble/ble_connection_manager.dart';
import 'package:meshcore_team/ble/ble_constants.dart';
import 'package:meshcore_team/ble/ble_responses.dart';
import 'package:meshcore_team/ble/ble_service.dart';
import 'package:meshcore_team/database/database.dart';
import 'package:meshcore_team/database/daos/messages_dao.dart';
import 'package:meshcore_team/database/daos/channels_dao.dart';
import 'package:meshcore_team/database/daos/contacts_dao.dart';
import 'package:meshcore_team/repositories/contact_repository.dart';
import 'package:meshcore_team/services/message_notification_service.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/models/capability_event.dart';
import 'package:meshcore_team/models/capability_message.dart';
import 'package:meshcore_team/models/telemetry_message.dart';
import 'package:meshcore_team/models/waypoint.dart' as waypoint_model;
import 'package:meshcore_team/models/waypoint_mesh_message.dart';
import 'package:meshcore_team/models/route_payload.dart';
import 'package:meshcore_team/services/peer_directory.dart';
import 'package:meshcore_team/models/channel.dart' show ChannelDataKind;
import 'package:meshcore_team/models/telemetry_event.dart';
import 'package:meshcore_team/models/topology_event.dart';
import 'package:meshcore_team/models/topology_message.dart';
import 'package:drift/drift.dart' as drift;
import 'package:meshcore_team/l10n/app_localizations.dart';
import 'package:meshcore_team/models/app_language.dart';

/// Message Repository
/// Handles message sync, sending, and database operations
/// Matches Android MessageRepository.kt implementation
///
/// MeshCore limits channel messages to 172 bytes at the BLE frame level,
/// but the firmware adds routing/encryption overhead that reduces the
/// effective text payload. Empirically the receiver truncates around 148
/// characters, so we use 140 as a safe ceiling.
class MessageRepository {
  static const int maxMeshMessageBytes = 140;

  final BleConnectionManager _bleManager;
  final BleService _bleService;
  final AppDatabase _database;
  final MessagesDao _messagesDao;
  final ChannelsDao _channelsDao;
  final ContactsDao _contactsDao;
  final ContactRepository _contactRepository;
  final MessageNotificationService _notificationService;
  final SettingsService _settingsService;
  final PeerDirectory _peers;
  final Uuid _uuid = const Uuid();

  // Frame subscriptions
  StreamSubscription<Uint8List>? _frameSubscription;

  // Push notification tracking
  bool _isListeningForPushes = false;

  // Prevent concurrent message sync loops
  bool _isSyncingMessages = false;

  // Coalesce push-triggered sync requests.
  Timer? _syncDebounceTimer;
  bool _syncRequestedWhileSyncing = false;

  // In-flight DM retry state, keyed by message ID.
  final Map<String, _PendingRetry> _pendingRetries = {};

  static const int _dmMaxAttempts = 3;

  // Waypoint de-dupe guard: the same #WAY message may be delivered via PUSH and
  // then again via sync. Also protects against concurrent handling races.
  static const Duration _recentWaypointTtl = Duration(seconds: 10);
  final Map<String, int> _recentWaypointKeysMs = <String, int>{};

  // Multi-part waypoint route reassembly buffer.
  // Key: "senderName:meshId", Value: map of partNum -> routeChunk.
  final Map<String, _WaypointPartBuffer> _waypointPartBuffers =
      <String, _WaypointPartBuffer>{};

  // Telemetry de-dupe guard: #TEL messages may also be delivered via PUSH and
  // then again via sync. Duplicates are mostly harmless but can cause extra
  // work/log spam.
  static const Duration _recentTelemetryTtl = Duration(seconds: 5);
  final Map<String, int> _recentTelemetryKeysMs = <String, int>{};

  // Broadcast stream of parsed #TEL events.
  final StreamController<TelemetryEvent> _telemetryStreamController =
      StreamController<TelemetryEvent>.broadcast();

  /// Stream of parsed #TEL events.
  Stream<TelemetryEvent> get telemetryStream =>
      _telemetryStreamController.stream;

  // Broadcast stream of parsed #T: topology events.
  final StreamController<TopologyEvent> _topologyStreamController =
      StreamController<TopologyEvent>.broadcast();

  /// Stream of parsed #T: topology events. Each emission corresponds to one
  /// successfully parsed topology channel message after de-duplication.
  Stream<TopologyEvent> get topologyStream => _topologyStreamController.stream;

  final StreamController<Uint8List> _heardPacketController =
      StreamController<Uint8List>.broadcast();

  /// Every packet the radio hears, as it was on the air, repeats included.
  Stream<Uint8List> get heardPackets => _heardPacketController.stream;

  final StreamController<CapabilityRequest> _capabilityRequestController =
      StreamController<CapabilityRequest>.broadcast();

  /// Stream of `#CAP:R:` advert requests heard on a team channel. The
  /// capability publisher answers the ones aimed at this radio.
  final StreamController<CapabilityEvent> _capabilityController =
      StreamController<CapabilityEvent>.broadcast();

  /// #CAP: messages received on the tracking channel.
  Stream<CapabilityEvent> get capabilityStream => _capabilityController.stream;

  Stream<CapabilityRequest> get capabilityRequestStream =>
      _capabilityRequestController.stream;

  final Random _random = Random();

  MessageRepository({
    required BleConnectionManager bleManager,
    required BleService bleService,
    required AppDatabase database,
    required MessagesDao messagesDao,
    required ChannelsDao channelsDao,
    required ContactsDao contactsDao,
    required ContactRepository contactRepository,
    required MessageNotificationService notificationService,
    required SettingsService settingsService,
    required PeerDirectory peerDirectory,
  })  : _bleManager = bleManager,
        _bleService = bleService,
        _database = database,
        _messagesDao = messagesDao,
        _channelsDao = channelsDao,
        _contactsDao = contactsDao,
        _contactRepository = contactRepository,
        _notificationService = notificationService,
        _settingsService = settingsService,
        _peers = peerDirectory;

  // Expose messagesDao for backward compatibility
  // TODO: Remove this after migrating all screens to use repository methods
  MessagesDao get messagesDao => _messagesDao;

  ChannelsDao get channelsDao => _channelsDao;

  /// Watch messages for a channel, automatically filtered by current companion
  /// Auto-switches when currentCompanionPublicKey changes
  /// Matches Android MessageRepository.getMessagesByChannel()
  Stream<List<MessageData>> watchMessagesByChannel(int channelHash) {
    return _settingsService.currentCompanionPublicKeyStream.switchMap(
        (companionKey) => _watchChannelMessages(channelHash, companionKey));
  }

  /// A team channel's history belongs to the phone, so it is shown whichever
  /// radio received it — the channel hash comes from its key, so it means the
  /// same thing on every radio. Other channels stay scoped to their radio.
  Stream<List<MessageData>> _watchChannelMessages(
    int channelHash,
    String? companionKey,
  ) async* {
    final channel = await _channelsDao.getChannelByHash(channelHash);
    if (channel?.isTeam ?? false) {
      yield* _messagesDao.watchMessagesByChannelAnyCompanion(channelHash);
      return;
    }

    if (companionKey == null || companionKey.isEmpty) {
      yield const [];
      return;
    }
    yield* _messagesDao.watchMessagesByChannelForCompanion(
        channelHash, companionKey);
  }

  /// Watch private messages for a contact, automatically filtered by current companion
  /// Auto-switches when currentCompanionPublicKey changes
  /// Matches Android MessageRepository.getAllMessages() for DMs
  Stream<List<MessageData>> watchPrivateMessages(int contactHash) {
    return _settingsService.currentCompanionPublicKeyStream
        .switchMap((companionKey) {
      if (companionKey != null && companionKey.isNotEmpty) {
        return _messagesDao.watchPrivateMessagesForCompanion(
            contactHash, companionKey);
      } else {
        // No companion selected - return empty list
        return Stream.value([]);
      }
    });
  }

  /// Start listening for PUSH_MSG_WAITING (0x83) notifications
  /// When received, automatically triggers SYNC_NEXT_MESSAGE loop
  ///
  /// Matches Android implementation:
  /// - Device proactively sends PUSH_MSG_WAITING when new messages available
  /// - App responds with SYNC_NEXT_MESSAGE to retrieve each message
  /// - Continues until RESP_NO_MORE_MESSAGES received
  /// - Direct messages (code 16) are also pushed directly
  void beginNotificationSync() => _notificationService.beginSync();
  Future<void> endNotificationSync() => _notificationService.endSync();

  void startPushListener() {
    if (_isListeningForPushes) {
      debugPrint('[MessageSync] Already listening for push notifications');
      return;
    }

    debugPrint('[MessageSync] 🔔 Starting PUSH_MSG_WAITING listener...');
    _isListeningForPushes = true;

    _frameSubscription = _bleManager.receivedFrames.listen((frame) {
      if (frame.isEmpty) return;

      final responseCode = frame[0];

      // Check for PUSH_MSG_WAITING (0x83) - channel messages
      if (responseCode == BleConstants.pushCodeMsgWaiting) {
        debugPrint(
            '[MessageSync] 🔔 PUSH_MSG_WAITING received - new messages available');
        _requestMessageSync(delay: Duration.zero, reason: 'PUSH_MSG_WAITING');
      }

      // Check for PUSH_LOG_RX_DATA (0x88) - LoRa packet received
      // Trigger sync to retrieve queued messages (direct messages may not send PUSH_MSG_WAITING)
      if (responseCode == BleConstants.pushCodeLogRxData) {
        debugPrint(
            '[MessageSync] 📡 PUSH_LOG_RX_DATA received - triggering message sync');
        // After the code, signal-to-noise ratio and signal strength.
        if (frame.length > 3) _heardPacketController.add(frame.sublist(3));
        // Small delay to let firmware queue the message
        _requestMessageSync(
            delay: const Duration(milliseconds: 100),
            reason: 'PUSH_LOG_RX_DATA');
      }

      // Check for PUSH_ADVERT (0x80) - contact advertisement received.
      // Adverts carry contact info, so on receipt we do an incremental-first
      // contact sync (falling back to a full sync) to pick up new/updated
      // contacts. We do NOT send a reciprocal advert in response — replying to
      // an advert with an advert is not the intended behavior. Auto self-adverts
      // live only on the #Tel/#T unknown-sender paths.
      if (responseCode == BleConstants.pushCodeAdvert) {
        debugPrint('[🔍DISC] 📢 PUSH_ADVERT received - syncing contacts...');

        unawaited(() async {
          try {
            // Small delay to let firmware process the advert before we poll.
            await Future<void>.delayed(const Duration(milliseconds: 100));

            final companionKey =
                _settingsService.settings.currentCompanionPublicKey;
            final since = (companionKey != null && companionKey.isNotEmpty)
                ? _settingsService.getContactLastmod(companionKey)
                : 0;

            var result =
                await _contactRepository.syncContactsComplete(since: since);

            if (!result.success) {
              debugPrint('[🔍DISC] ❌ Contact sync failed or timed out');
              return;
            }

            // If we did an incremental sync and got nothing back, the firmware
            // may have the contact but outside the lastmod window. Retry full.
            if (since > 0 && result.mostRecentLastmod == 0) {
              debugPrint(
                  '[🔍DISC] ⚠️ Incremental sync returned nothing — retrying full sync');
              result = await _contactRepository.syncContactsComplete(since: 0);
              if (!result.success) {
                debugPrint('[🔍DISC] ❌ Full sync retry failed');
                return;
              }
            }

            if (result.mostRecentLastmod > 0 &&
                companionKey != null &&
                companionKey.isNotEmpty) {
              await _settingsService.setContactLastmod(
                  companionKey, result.mostRecentLastmod);
            }

            // If we did an incremental sync and got nothing back, the firmware
            // may have the contact but outside the lastmod window. Retry full.
            if (since > 0 && result.mostRecentLastmod == 0) {
              debugPrint(
                  '[🔍DISC] ⚠️ Incremental sync returned nothing — retrying full sync');
              result = await _contactRepository.syncContactsComplete(since: 0);
              if (!result.success) {
                debugPrint('[🔍DISC] ❌ Full sync retry failed');
                return;
              }
            }

            if (result.mostRecentLastmod > 0 &&
                companionKey != null &&
                companionKey.isNotEmpty) {
              await _settingsService.setContactLastmod(
                  companionKey, result.mostRecentLastmod);
            }

            debugPrint('[🔍DISC] ✓ Contact sync complete');
          } catch (e) {
            debugPrint('[🔍DISC] ⚠️ Advert contact sync failed: $e');
          }
        }());
      }

      // Check for PUSH_NEW_ADVERT (0x8A) - new advertisement notification.
      // Delayed, incremental-first contact sync (non-blocking). Like
      // PUSH_ADVERT, this only syncs contacts — it never sends a self-advert.
      if (responseCode == BleConstants.pushCodeNewAdvert) {
        debugPrint(
            '[🔍DISC] 📣 PUSH_NEW_ADVERT received - radio did not store it');
        unawaited(_handleNewAdvertPush(frame));
        unawaited(() async {
          try {
            await Future<void>.delayed(const Duration(milliseconds: 500));
            final companionKey =
                _settingsService.settings.currentCompanionPublicKey;
            final since = (companionKey != null && companionKey.isNotEmpty)
                ? _settingsService.getContactLastmod(companionKey)
                : 0;
            var result =
                await _contactRepository.syncContactsComplete(since: since);
            if (result.success && since > 0 && result.mostRecentLastmod == 0) {
              debugPrint(
                  '[🔍DISC] ⚠️ Incremental sync returned nothing — retrying full sync');
              result = await _contactRepository.syncContactsComplete(since: 0);
            }
            if (result.success &&
                result.mostRecentLastmod > 0 &&
                companionKey != null &&
                companionKey.isNotEmpty) {
              await _settingsService.setContactLastmod(
                  companionKey, result.mostRecentLastmod);
            }
          } catch (e) {
            debugPrint('[🔍DISC] ⚠️ New advert contact sync failed: $e');
          }
        }());
      }

      // Check for PUSH_SEND_CONFIRMED (0x82) - message ACK received
      if (responseCode == BleConstants.pushCodeSendConfirmed) {
        debugPrint('[MessageSync] ✅ PUSH_SEND_CONFIRMED received');
        final response = BleResponseParser.parse(frame);
        if (response is SendConfirmedPush) {
          _handleSendConfirmed(response);
        }
      }

      // Check for direct messages pushed directly (code 16)
      if (responseCode == BleConstants.respContactMsgRecvV3) {
        debugPrint('[MessageSync] 📩 Direct message received (pushed)');
        final response = BleResponseParser.parse(frame);
        if (response is ContactMessageReceivedResponse) {
          _handleContactMessage(response);
        }
      }

      // Check for channel messages pushed directly (code 17)
      if (responseCode == BleConstants.respChannelMsgRecvV3) {
        debugPrint('[MessageSync] 📩 Channel message received (pushed)');
        final response = BleResponseParser.parse(frame);
        if (response is ChannelMessageReceivedResponse) {
          _handleChannelMessage(response);
        }
      }
    });
  }

  /// Actively pull any queued messages from firmware right now.
  /// Safe to call even if the push listener is already running.
  Future<int> syncMessagesNow({String reason = 'direct'}) async {
    if (_isSyncingMessages) {
      debugPrint('[MessageSync] Message sync already in progress - skipping');
      return 0;
    }

    _isSyncingMessages = true;
    try {
      return await _syncMessagesInternal(reason: reason);
    } finally {
      _isSyncingMessages = false;

      // Pushes that arrived mid-sync can mean messages were queued after the
      // loop's last request; run one more pass for them. Done here rather
      // than only on push-triggered runs, so a direct call (the connect-time
      // sync) doesn't leave them on the radio until the next push.
      if (_syncRequestedWhileSyncing && _isListeningForPushes) {
        _syncRequestedWhileSyncing = false;
        _requestMessageSync(delay: Duration.zero, reason: 'TAIL($reason)');
      }
    }
  }

  /// Stop listening for push notifications
  void stopPushListener() {
    debugPrint('[MessageSync] 🛑 Stopping PUSH_MSG_WAITING listener');
    _isListeningForPushes = false;
    _syncDebounceTimer?.cancel();
    _syncDebounceTimer = null;
    _syncRequestedWhileSyncing = false;
    _frameSubscription?.cancel();
    _frameSubscription = null;
    // Cancel all pending DM retry timers (important on disconnect / iOS lifecycle).
    for (final retry in _pendingRetries.values) {
      retry.timer?.cancel();
    }
    _pendingRetries.clear();
  }

  void _requestMessageSync({required Duration delay, required String reason}) {
    // Coalesce multiple push triggers into a single sync run.
    if (_isSyncingMessages) {
      _syncRequestedWhileSyncing = true;
      return;
    }

    _syncDebounceTimer?.cancel();
    _syncDebounceTimer = Timer(delay, () {
      _syncDebounceTimer = null;
      unawaited(syncMessagesNow(reason: reason));
    });
  }

  /// Sync messages from firmware
  /// Loops SYNC_NEXT_MESSAGE until RESP_NO_MORE_MESSAGES
  Future<int> _syncMessagesInternal({required String reason}) async {
    debugPrint('[MessageSync] 🔄 Syncing messages from firmware ($reason)...');

    int messageCount = 0;
    // One timeout may be a dropped request or reply; retry once before
    // giving up, so a single hiccup doesn't strand the rest of the queue
    // until the next push. A late reply to the first request is still
    // handled by the push listener, so nothing is lost by re-asking.
    const maxConsecutiveTimeouts = 2;
    int consecutiveTimeouts = 0;

    while (true) {
      final result = await _requestNextMessage(timeoutMs: 2000);

      if (result.sendFailed) {
        debugPrint('[MessageSync] ❌ Failed to send SYNC_NEXT_MESSAGE');
        break;
      }

      if (result.timedOut) {
        // No frame arrived within the timeout — the firmware never answered
        // the request (dropped write, firmware busy, or a lost notification),
        // as opposed to an explicit "no more messages" reply.
        consecutiveTimeouts++;
        debugPrint('[MessageSync] ⏱️ TIMEOUT waiting for SYNC_NEXT_MESSAGE '
            'response (no frame received, '
            '$consecutiveTimeouts/$maxConsecutiveTimeouts)');
        if (consecutiveTimeouts >= maxConsecutiveTimeouts) break;
        continue;
      }
      consecutiveTimeouts = 0;

      if (result.noMore) {
        debugPrint('[MessageSync] ✅ No more messages (RESP_NO_MORE_MESSAGES)');
        break;
      }

      final response = result.response;
      if (response is ContactMessageReceivedResponse) {
        _handleContactMessage(response);
        messageCount++;
      } else if (response is ChannelMessageReceivedResponse) {
        _handleChannelMessage(response);
        messageCount++;
      } else {
        debugPrint('[MessageSync] ⚠️ Unexpected response '
            '${response?.runtimeType}; stopping sync');
        break;
      }

      // Small delay between requests
      await Future.delayed(const Duration(milliseconds: 100));
    }

    debugPrint(
        '[MessageSync] ✅ Message sync complete: $messageCount messages retrieved');

    return messageCount;
  }

  /// Send SYNC_NEXT_MESSAGE and wait for the firmware's reply.
  ///
  /// The subscription to [BleConnectionManager.receivedFrames] is attached
  /// **before** the command is sent. `receivedFrames` is a broadcast stream
  /// and does not buffer, so a listener attached *after* the write (the old
  /// behaviour) could miss a fast reply on iOS — the frame would be delivered
  /// to zero listeners and dropped, and the sync would then time out with
  /// "0 messages" even though a message was waiting.
  Future<
      ({
        BleResponse? response,
        bool noMore,
        bool timedOut,
        bool sendFailed,
      })> _requestNextMessage({required int timeoutMs}) async {
    final completer = Completer<
        ({
          BleResponse? response,
          bool noMore,
          bool timedOut,
          bool sendFailed,
        })>();

    StreamSubscription<Uint8List>? sub;
    Timer? timeoutTimer;

    void finish(
        {BleResponse? response,
        bool noMore = false,
        bool timedOut = false,
        bool sendFailed = false}) {
      if (completer.isCompleted) return;
      timeoutTimer?.cancel();
      sub?.cancel();
      completer.complete((
        response: response,
        noMore: noMore,
        timedOut: timedOut,
        sendFailed: sendFailed,
      ));
    }

    // Subscribe first so a fast reply cannot be missed.
    sub = _bleManager.receivedFrames.listen((frame) {
      if (frame.isEmpty) return;
      final responseCode = frame[0];

      if (responseCode == BleConstants.respContactMsgRecvV3 ||
          responseCode == BleConstants.respChannelMsgRecvV3) {
        finish(response: BleResponseParser.parse(frame));
      } else if (responseCode == BleConstants.respNoMoreMessages) {
        finish(noMore: true);
      }
    });

    // Now send the request. Use write-with-response so iOS CoreBluetooth can't
    // silently drop the command via write-without-response flow control — that
    // was causing the firmware to never receive SYNC_NEXT_MESSAGE and never
    // reply, surfacing as a timeout with no frame received.
    final success = await _bleManager.sendFrame(
      BleCommands.buildSyncNextMessage(),
      preferWithResponse: true,
    );
    if (!success) {
      finish(sendFailed: true);
      return completer.future;
    }

    timeoutTimer = Timer(Duration(milliseconds: timeoutMs), () {
      finish(timedOut: true);
    });

    return completer.future;
  }

  /// Wait for message response
  /// Wait for RESP_CODE_SENT response
  Future<MessageSentResponse?> _waitForSentResponse(
      {required int timeoutMs}) async {
    final completer = Completer<MessageSentResponse?>();

    StreamSubscription<Uint8List>? sub;
    sub = _bleManager.receivedFrames.listen((frame) {
      if (frame.isEmpty) return;

      final responseCode = frame[0];

      if (responseCode == BleConstants.respSent) {
        final response = BleResponseParser.parse(frame);
        if (response is MessageSentResponse && !completer.isCompleted) {
          completer.complete(response);
          sub?.cancel();
        }
        return;
      }
    });

    // Timeout
    Future.delayed(Duration(milliseconds: timeoutMs), () {
      if (!completer.isCompleted) {
        completer.complete(null);
        sub?.cancel();
      }
    });

    return completer.future;
  }

  /// Handle PUSH_SEND_CONFIRMED (ACK) response
  /// Matches ACK checksum against sent messages and updates delivery status
  void _handleSendConfirmed(SendConfirmedPush ack) async {
    try {
      final ackHashHex = _bytesToHex(ack.ackChecksum);
      debugPrint(
          '[MessageSync] 🎯 Processing ACK: checksum=$ackHashHex, RTT=${ack.roundTripTimeMs}ms');

      // Find message with matching checksum
      final matchingMessage =
          await _messagesDao.getMessageByAckChecksum(ack.ackChecksum);

      if (matchingMessage != null) {
        debugPrint(
            '[MessageSync] ✅ ACK matched message: ${matchingMessage.id.substring(0, 8)}...');
        debugPrint(
            '[MessageSync]    Content: \'${matchingMessage.content.substring(0, matchingMessage.content.length > 30 ? 30 : matchingMessage.content.length)}...\'');
        debugPrint(
            '[MessageSync]    Current status: ${matchingMessage.deliveryStatus}');
        debugPrint(
            '[MessageSync]    Heard by: ${matchingMessage.heardByCount} devices');

        // Increment heard-by count
        final newCount = matchingMessage.heardByCount + 1;
        await _messagesDao.incrementHeardByCount(matchingMessage.id);

        // Update status to DELIVERED if still SENT
        if (matchingMessage.deliveryStatus != 'DELIVERED') {
          await _messagesDao.updateDeliveryStatus(
              matchingMessage.id, 'DELIVERED');
        }

        // Cancel any pending retry timer — ACK received, no more retries needed.
        _pendingRetries.remove(matchingMessage.id)?.timer?.cancel();

        debugPrint(
            '[MessageSync] ✅ Message delivery confirmed: $newCount device(s) heard it');
      } else {
        debugPrint(
            '[MessageSync] ⚠️ No matching message found for ACK checksum: $ackHashHex');
      }
    } catch (e) {
      debugPrint('[MessageSync] ⚠️ Error handling ACK: $e');
    }
  }

  /// Handle received contact message (DM)
  void _handleContactMessage(ContactMessageReceivedResponse response) async {
    try {
      final companionKey = _settingsService.settings.currentCompanionPublicKey;

      const prefixLength = 6;
      final senderKey = response.senderPublicKey;

      // CONTACT_MSG_RECV_V3 only includes a 6-byte sender public-key prefix.
      // Our parser pads it to 32 bytes with zeros; exact matching will fail.
      final isPrefixOnly = senderKey.length >= prefixLength &&
          senderKey.sublist(prefixLength).every((b) => b == 0);

      final contact = isPrefixOnly
          ? await _contactsDao.getContactByPublicKeyPrefix(
              senderKey,
              prefixLength: prefixLength,
              companionKey: companionKey,
            )
          : await _contactsDao.getContactByPublicKey(senderKey);

      final resolvedSenderPublicKey = contact?.publicKey ?? senderKey;

      // For DMs, use the stored contact hash when available.
      // This keeps DM threads stable and avoids hashing the zero-padded prefix.
      final contactHash = contact?.hash ?? _calculateContactHash(senderKey);

      final senderName =
          contact?.name ?? 'User ${_bytesToHex(senderKey.sublist(0, 3))}';

      // Generate deterministic UUID to prevent duplicates
      // Same message (sender + timestamp + content) always gets same ID
      final messageId = _generateMessageId(
        // Use the raw sender key (prefix padded) for determinism across runs.
        senderId: senderKey,
        timestamp: response.timestamp,
        content: response.text,
        channelHash: contactHash,
      );

      final message = MessagesCompanion.insert(
        id: messageId,
        senderId: resolvedSenderPublicKey,
        senderName: drift.Value(senderName), // Store sender name in message
        senderPeerId: drift.Value(
            _peers.byRadioKey(resolvedSenderPublicKey.sublist(0, 6))?.id),
        channelHash: contactHash, // Use full contact hash for DMs
        content: response.text,
        timestamp: response.timestamp * 1000, // Convert to milliseconds
        isPrivate: true,
        isSentByMe: response.isFromSelf,
        isRead: drift.Value(response.isFromSelf), // Mark sent messages as read
        deliveryStatus: 'DELIVERED',
        companionDeviceKey:
            drift.Value(_settingsService.settings.currentCompanionPublicKey),
      );

      // Insert message (async, fire-and-forget)
      await _messagesDao.insertMessage(message).then((insertedMessage) async {
        // Show notification for received direct messages (not sent by me)
        if (!response.isFromSelf && insertedMessage != null) {
          await _notificationService.showMessageNotification(
            message: insertedMessage,
            channelName: senderName,
            isDirect: true,
          );
        }
      }).catchError((e) {
        if (!e.toString().contains('UNIQUE constraint')) {
          debugPrint('[MessageSync] ⚠️ Failed to save message: $e');
        }
      });
    } catch (e) {
      if (!e.toString().contains('UNIQUE constraint')) {
        debugPrint('[MessageSync] ⚠️ Failed to save message: $e');
      }
    }
  }

  /// Calculate contact hash from public key (matches ContactRepository hash calculation)
  int _calculateContactHash(Uint8List publicKey) {
    if (publicKey.isEmpty) return 0;

    // Use same hash algorithm as ContactRepository to ensure proper lookup
    int hash = 0;
    for (int i = 0; i < publicKey.length; i++) {
      hash = (hash * 31 + publicKey[i]) & 0xFFFFFFFF; // Keep as 32-bit int
    }
    return hash;
  }

  /// Handle received channel message
  /// Matches Android MessageViewModel.kt channel message handling
  void _handleChannelMessage(ChannelMessageReceivedResponse response) async {
    try {
      // Parse MeshCore format: "SENDER_NAME: MESSAGE"
      // The firmware prepends sender name/ID with colon separator
      String senderName;
      String messageContent;

      if (response.text.contains(': ')) {
        final separatorIndex = response.text.indexOf(': ');
        senderName = response.text.substring(0, separatorIndex);
        messageContent = response.text.substring(separatorIndex + 2);
      } else {
        // Fallback if no colon separator found
        senderName = lookupAppLocalizations(AppLanguage.localeFor(
                _settingsService.settings.localeCode))
            .meshUser;
        messageContent = response.text;
      }

      debugPrint(
          '[MessageSync] 📩 Channel message from \'$senderName\': \'$messageContent\'');

      // Advert requests ask one node to identify itself. Not stored in chat.
      // The same channel message can arrive twice (push and sync); positions
      // are already de-duplicated this way, and so are these now.
      if (CapabilityMessage.isCapabilityMessage(messageContent) &&
          _shouldSuppressTelemetryKey(
              'cap:$senderName:${response.channelIndex}:${messageContent.hashCode}')) {
        debugPrint('[Capability] 🔁 Duplicate #CAP suppressed');
        return;
      }

      if (CapabilityRequest.isRequest(messageContent)) {
        final request = CapabilityRequest.parse(messageContent);
        if (request != null) {
          debugPrint(
              '[Discovery] 📡 Advert request from \'$senderName\': $request');
          _askedAt[request.targetRadioName] = DateTime.now();
          _capabilityRequestController.add(request);
        }
        return;
      }

      // Peer capability messages update per-contact capability state.
      // Do not store in chat.
      if (CapabilityMessage.isCapabilityMessage(messageContent)) {
        debugPrint(
            '[Capability] 📡 #CAP message from \'$senderName\': \'$messageContent\'');
        await _handleCapabilityChannelMessage(
          senderName: senderName,
          content: messageContent,
          receivedChannelIdx: response.channelIndex,
        );
        return;
      }

      // #T: topology messages (v2 telemetry): forwarding strategy + contact DB.
      if (TopologyMessage.isTopologyMessage(messageContent)) {
        final key =
            'topo:$senderName:${response.channelIndex}:${messageContent.hashCode}';
        if (_shouldSuppressTelemetryKey(key)) {
          debugPrint('[Topology] 🔁 Duplicate #T: suppressed');
          return;
        }
        debugPrint(
            '[Topology] 🕸️ #T: message intercepted (not saved to chat)');
        await _handleTopologyChannelMessage(
          senderName: senderName,
          content: messageContent,
          pathLen: response.pathLength,
          receivedChannelIdx: response.channelIndex,
          sentAt: response.timestamp,
        );
        return;
      }

      // #TEL: telemetry messages (v1): update contact + map persistence.
      if (TelemetryMessage.isTelemetryMessage(messageContent)) {
        final key =
            'tel:$senderName:${response.channelIndex}:${messageContent.hashCode}';
        if (_shouldSuppressTelemetryKey(key)) {
          debugPrint('[TELREC] 🔁 Duplicate telemetry suppressed (recent key)');
          return;
        }
        debugPrint(
            '[TELREC] 📥 #TEL: message from $senderName on ch=${response.channelIndex} pathLen=${response.pathLength} payload=${messageContent}');
        await _handleTelemetryChannelMessage(
          senderName: senderName,
          content: messageContent,
          pathLen: response.pathLength,
          receivedChannelIdx: response.channelIndex,
          sentAt: response.timestamp,
        );
        return;
      }

      // TEAM waypoint sharing messages are sent as hidden structured payloads in channels.
      // Do not store them in chat; instead parse + store waypoint.
      if (WaypointMeshMessage.isWaypointMessage(messageContent)) {
        debugPrint(
            '[Waypoints] 📍 Waypoint message intercepted (not saved to chat)');
        await _handleWaypointChannelMessage(
          senderName: senderName,
          content: messageContent,
          isFromSelf: response.isFromSelf,
        );
        return;
      }

      // Multi-part route continuation messages.
      if (WaypointRouteContinuation.isContinuationMessage(messageContent)) {
        debugPrint('[Waypoints] 📍 Route continuation message intercepted');
        await _handleWaypointRouteContinuation(
          senderName: senderName,
          content: messageContent,
          isFromSelf: response.isFromSelf,
        );
        return;
      }

      // Look up channel by index to get actual channel hash
      final channel =
          await _channelsDao.getChannelByIndex(response.channelIndex);

      if (channel == null) {
        debugPrint(
            '[MessageSync] ⚠️ No channel found for index ${response.channelIndex} - message dropped');
        return;
      }

      // Generate deterministic UUID to prevent duplicates
      // Use senderName in ID since we don't have actual senderId for channel messages
      final messageId = _generateMessageId(
        senderId: Uint8List.fromList(senderName.codeUnits), // Use name as seed
        timestamp: response.timestamp,
        content: messageContent,
        channelHash: channel.hash,
      );

      final message = MessagesCompanion.insert(
        id: messageId,
        senderId: Uint8List(32), // Unknown sender - use empty array
        senderName: drift.Value(senderName), // Store sender name from message
        senderPeerId: drift.Value(_peers.uniqueByRadioName(senderName)?.id),
        channelHash: channel.hash, // Use actual channel hash, not index
        content: messageContent, // Content only, without sender prefix
        timestamp: response.timestamp * 1000, // Convert to milliseconds
        isPrivate:
            false, // Channel messages are never private (even in "private" channels)
        isSentByMe: response.isFromSelf,
        isRead: drift.Value(response.isFromSelf), // Mark sent messages as read
        deliveryStatus: 'RECEIVED',
        companionDeviceKey:
            drift.Value(_settingsService.settings.currentCompanionPublicKey),
      );

      // Insert message
      try {
        final insertedMessage = await _messagesDao.insertMessage(message);

        debugPrint(
            '[MessageSync] 💾 Saved channel message from $senderName (channel ${channel.name}, idx=${response.channelIndex})');

        // Show notification for received channel messages (not sent by me, not silenced/muted)
        if (!response.isFromSelf &&
            insertedMessage != null &&
            channel.notificationMode == 'normal') {
          await _notificationService.showMessageNotification(
            message: insertedMessage,
            channelName: channel.name,
            isDirect: false,
          );
          debugPrint(
              '[MessageSync] 🔔 Notification shown for channel message in ${channel.name}');
        }
      } catch (e) {
        // Silently ignore duplicate key errors (message already saved)
        if (!e.toString().contains('UNIQUE constraint')) {
          rethrow;
        } else {
          debugPrint(
              '[MessageSync] 🔄 Duplicate channel message ignored (already saved)');
          return;
        }
      }
    } catch (e) {
      debugPrint('[MessageSync] ⚠️ Error handling channel message: $e');
    }
  }

  static const double _duplicateWaypointLocationRadiusMeters = 20;

  bool _shouldSuppressWaypointKey(String key) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    // Opportunistic cleanup.
    _recentWaypointKeysMs.removeWhere(
      (_, ts) => (nowMs - ts) > _recentWaypointTtl.inMilliseconds,
    );

    final last = _recentWaypointKeysMs[key];
    if (last != null && (nowMs - last) <= _recentWaypointTtl.inMilliseconds) {
      return true;
    }

    _recentWaypointKeysMs[key] = nowMs;
    return false;
  }

  bool _shouldSuppressTelemetryKey(String key) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    // Opportunistic cleanup.
    _recentTelemetryKeysMs.removeWhere(
      (_, ts) => (nowMs - ts) > _recentTelemetryTtl.inMilliseconds,
    );

    final last = _recentTelemetryKeysMs[key];
    if (last != null && (nowMs - last) <= _recentTelemetryTtl.inMilliseconds) {
      return true;
    }

    _recentTelemetryKeysMs[key] = nowMs;
    return false;
  }

  double _distanceMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const earthRadiusMeters = 6371000.0;

    final dLat = _degToRad(lat2 - lat1);
    final dLon = _degToRad(lon2 - lon1);

    final a = (math.sin(dLat / 2) * math.sin(dLat / 2)) +
        math.cos(_degToRad(lat1)) *
            math.cos(_degToRad(lat2)) *
            (math.sin(dLon / 2) * math.sin(dLon / 2));
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return earthRadiusMeters * c;
  }

  double _degToRad(double deg) => deg * (math.pi / 180.0);

  Future<void> _handleWaypointChannelMessage({
    required String senderName,
    required String content,
    required bool isFromSelf,
  }) async {
    debugPrint(
        '[WaypointRX] 📥 Raw content (${content.length} chars): $content');
    final msg = WaypointMeshMessage.parse(content);
    if (msg == null) {
      debugPrint('[WaypointRX] ⚠️ Failed to parse waypoint payload');
      return;
    }
    debugPrint(
        '[WaypointRX] ✅ Parsed: name=${msg.name}, type=${msg.type}, lat=${msg.latitude}, lon=${msg.longitude}, meshId=${msg.meshId}, routePoints=${msg.routePoints.length}, desc=${msg.description}');

    // If we sent this waypoint message ourselves, do not store it as a received
    // waypoint. We already have (or should have) a local copy and storing the
    // echo can create duplicates (especially when creator IDs differ).
    if (isFromSelf) {
      debugPrint('[Waypoints] ↩️ Ignoring self-sent waypoint message');
      return;
    }

    // Check for multi-part indicator (8th field like "1/3").
    final partInfo = WaypointMeshMessage.parsePartInfo(content);
    debugPrint('[WaypointRX] 🔍 partInfo=$partInfo');
    if (partInfo != null && partInfo.isMultiPart) {
      // This is part 1 of a multi-part route. Buffer it and wait for the rest.
      final meshId = (msg.meshId ?? '').trim();
      final bufferKey = '$senderName:$meshId';
      _waypointPartBuffers[bufferKey] = _WaypointPartBuffer(
        msg: msg,
        senderName: senderName,
        totalParts: partInfo.totalParts,
        receivedAt: DateTime.now(),
      );
      // Store part 1's raw route chunk text directly from the message
      // to preserve trailing '~' separators for correct reassembly.
      final contentParts =
          content.substring(WaypointMeshMessage.prefix.length).split('|');
      final rawRouteChunk = contentParts.length >= 7 ? contentParts[6] : '';
      _waypointPartBuffers[bufferKey]!.chunks[1] = rawRouteChunk;
      debugPrint(
          '[WaypointRX] 📦 Buffered part 1/${partInfo.totalParts} for meshId=$meshId, chunk="$rawRouteChunk"');
      _cleanupStalePartBuffers();
      return;
    }

    // Single-message waypoint (no multi-part). Process immediately.
    await _processReceivedWaypoint(msg: msg, senderName: senderName);
  }

  Future<void> _handleWaypointRouteContinuation({
    required String senderName,
    required String content,
    required bool isFromSelf,
  }) async {
    debugPrint(
        '[WaypointRX] 📥 #WRC raw content (${content.length} chars): $content');
    if (isFromSelf) return;

    final cont = WaypointRouteContinuation.parse(content);
    if (cont == null) {
      debugPrint('[Waypoints] ⚠️ Failed to parse #WRC payload');
      return;
    }

    final bufferKey = '$senderName:${cont.meshId}';
    final buffer = _waypointPartBuffers[bufferKey];
    if (buffer == null) {
      debugPrint(
          '[Waypoints] ⚠️ No buffer for continuation (meshId=${cont.meshId})');
      return;
    }

    buffer.chunks[cont.partNum] = cont.routeChunk;
    debugPrint(
        '[WaypointRX] 📦 Received part ${cont.partNum}/${cont.totalParts} for meshId=${cont.meshId}, chunk="${cont.routeChunk}"');
    debugPrint(
        '[WaypointRX] 📊 Buffer has ${buffer.chunks.length}/${buffer.totalParts} parts: keys=${buffer.chunks.keys.toList()}');

    // Check if all parts arrived.
    if (buffer.chunks.length >= buffer.totalParts) {
      _waypointPartBuffers.remove(bufferKey);

      // Reassemble route coordinates in order.
      final sortedKeys = buffer.chunks.keys.toList()..sort();
      final fullCoords = sortedKeys.map((k) => buffer.chunks[k]!).join();
      debugPrint(
          '[WaypointRX] 🔗 Joined coords (${fullCoords.length} chars): $fullCoords');
      // Remove trailing '~' if present from chunk boundaries.
      final trimmedCoords = fullCoords.endsWith('~')
          ? fullCoords.substring(0, fullCoords.length - 1)
          : fullCoords;
      debugPrint('[WaypointRX] ✂️ Trimmed coords: $trimmedCoords');
      final allPoints = decodeRouteCoordinatesFromMesh(trimmedCoords);
      debugPrint('[WaypointRX] 📍 Decoded ${allPoints.length} points');

      final reassembled = WaypointMeshMessage(
        meshId: buffer.msg.meshId,
        name: buffer.msg.name,
        latitude: buffer.msg.latitude,
        longitude: buffer.msg.longitude,
        description: buffer.msg.description,
        type: buffer.msg.type,
        routePoints: allPoints,
        colorValue: buffer.msg.colorValue,
      );

      debugPrint(
          '[WaypointRX] ✅ Reassembled ${allPoints.length} route points from ${buffer.totalParts} parts');
      debugPrint(
          '[WaypointRX] 📍 Reassembled msg: name=${reassembled.name}, type=${reassembled.type}, meshId=${reassembled.meshId}, points=${reassembled.routePoints.length}');
      await _processReceivedWaypoint(
        msg: reassembled,
        senderName: senderName,
      );
    }
  }

  /// Remove stale part buffers older than 60 seconds.
  void _cleanupStalePartBuffers() {
    final now = DateTime.now();
    _waypointPartBuffers.removeWhere(
      (_, buf) => now.difference(buf.receivedAt).inSeconds > 60,
    );
  }

  /// Core waypoint processing shared by single-message and reassembled
  /// multi-part waypoints.
  Future<void> _processReceivedWaypoint({
    required WaypointMeshMessage msg,
    required String senderName,
  }) async {
    debugPrint(
        '[WaypointRX] 🔧 _processReceivedWaypoint: name=${msg.name}, type=${msg.type}, meshId=${msg.meshId}, lat=${msg.latitude}, lon=${msg.longitude}, routePoints=${msg.routePoints.length}, desc="${msg.description}"');
    for (var i = 0; i < msg.routePoints.length; i++) {
      debugPrint(
          '[WaypointRX]   point[$i]: ${msg.routePoints[i].latitude}, ${msg.routePoints[i].longitude}');
    }
    // Suppress duplicates ASAP (before awaits) to avoid races.
    final meshIdKey = (msg.meshId ?? '').trim();
    final key = meshIdKey.isNotEmpty
        ? 'meshId:$senderName:$meshIdKey'
        : 'name:$senderName:${msg.name.hashCode}';
    if (_shouldSuppressWaypointKey(key)) {
      debugPrint('[Waypoints] 🔁 Duplicate waypoint suppressed (recent key)');
      return;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final waypointsDao = _database.waypointsDao;
    final allWaypoints = await waypointsDao.getAllWaypoints();

    final incomingMeshId = (msg.meshId != null && msg.meshId!.trim().isNotEmpty)
        ? msg.meshId!.trim()
        : null;

    // Smart update: meshId + creator match.
    WaypointData? existing;
    if (incomingMeshId != null) {
      for (final w in allWaypoints) {
        if (w.meshId == incomingMeshId && w.creatorNodeId == senderName) {
          existing = w;
          break;
        }
      }
    }

    // Detect meshId collision with different creator.
    String finalMeshId = incomingMeshId ?? _uuid.v4();
    if (incomingMeshId != null) {
      for (final w in allWaypoints) {
        if (w.meshId == incomingMeshId && w.creatorNodeId != senderName) {
          finalMeshId = _uuid.v4();
          debugPrint(
              '[Waypoints] ⚠️ MeshId collision detected; using local meshId=$finalMeshId');
          break;
        }
      }
    }

    final isRouteMessage = msg.type.trim().toUpperCase() ==
        waypoint_model.WaypointType.route.name.toUpperCase();
    final routePoints = isRouteMessage && msg.routePoints.isNotEmpty
        ? msg.routePoints
        : <latlong2.LatLng>[latlong2.LatLng(msg.latitude, msg.longitude)];
    final storedDescription = isRouteMessage
        ? encodeRoutePayload(
            description: msg.description,
            points: routePoints,
            colorValue: msg.colorValue)
        : msg.description;
    final anchorPoint = routePoints.first;

    if (existing != null) {
      await waypointsDao.updateWaypoint(
        existing.id,
        WaypointsCompanion(
          meshId: drift.Value(finalMeshId),
          name: drift.Value(msg.name),
          description: drift.Value(storedDescription),
          latitude: drift.Value(anchorPoint.latitude),
          longitude: drift.Value(anchorPoint.longitude),
          waypointType: drift.Value(msg.type.toUpperCase()),
          createdAt: drift.Value(nowMs),
          isNew: const drift.Value(true),
        ),
      );

      debugPrint(
          '[Waypoints] ✅ Updated existing waypoint: ${msg.name} (meshId=$finalMeshId)');
    } else {
      // Duplicate detection (inserts only):
      // - Same name (case-insensitive), OR
      // - Same location (within a small radius)
      final incomingNameNorm = msg.name.trim().toLowerCase();
      for (final w in allWaypoints) {
        final existingNameNorm = w.name.trim().toLowerCase();
        final nameMatch = incomingNameNorm.isNotEmpty &&
            existingNameNorm.isNotEmpty &&
            existingNameNorm == incomingNameNorm;

        final dist = _distanceMeters(
          w.latitude,
          w.longitude,
          msg.latitude,
          msg.longitude,
        );

        final locationMatch = dist <= _duplicateWaypointLocationRadiusMeters;

        if (nameMatch || locationMatch) {
          debugPrint(
              '[Waypoints] 🔄 Duplicate waypoint ignored (${dist.toStringAsFixed(1)}m)');
          return;
        }
      }

      final id = _uuid.v4();
      await waypointsDao.insertWaypoint(
        WaypointsCompanion.insert(
          id: id,
          meshId: drift.Value(finalMeshId),
          name: msg.name,
          description: drift.Value(storedDescription),
          latitude: anchorPoint.latitude,
          longitude: anchorPoint.longitude,
          waypointType: msg.type.toUpperCase(),
          creatorNodeId: senderName,
          createdAt: nowMs,
          isReceived: const drift.Value(true),
          isVisible: const drift.Value(true),
          isNew: const drift.Value(true),
        ),
      );

      debugPrint(
          '[Waypoints] ✅ Inserted received waypoint: ${msg.name} (meshId=$finalMeshId)');
    }

    // _processReceivedWaypoint is only called for non-self messages.
    final type = waypoint_model.WaypointType.fromString(msg.type);
    await _notificationService.showWaypointNotification(
      waypointName: msg.name,
      waypointType: type.displayName,
      creatorName: senderName,
    );
  }

  /// Send a TEAM-compatible waypoint share message (`#WAY:`) on the selected
  /// telemetry private channel. Does not store anything in chat.
  Future<bool> sendWaypointToMesh(WaypointData waypoint) async {
    final channelHashHex = _settingsService.settings.telemetryChannelHash;
    if (channelHashHex == null || channelHashHex.trim().isEmpty) {
      debugPrint('[Waypoints] ❌ No telemetry channel selected');
      return false;
    }

    int channelHash;
    try {
      final cleaned = channelHashHex.trim().toLowerCase().startsWith('0x')
          ? channelHashHex.trim().substring(2)
          : channelHashHex.trim();
      channelHash = int.parse(cleaned, radix: 16);
    } catch (e) {
      debugPrint(
          '[Waypoints] ❌ Invalid telemetry channel hash: $channelHashHex');
      return false;
    }

    final channel = await _channelsDao.getChannelByHash(channelHash);
    if (channel == null) {
      debugPrint('[Waypoints] ❌ Channel not found for hash: $channelHashHex');
      return false;
    }

    // Ensure waypoint has meshId (required for new format).
    String meshId = (waypoint.meshId ?? '').trim();
    if (meshId.isEmpty) {
      meshId = _uuid.v4();
      await _database.waypointsDao.updateWaypoint(
        waypoint.id,
        WaypointsCompanion(
          meshId: drift.Value(meshId),
        ),
      );
    }

    final isRoute = waypoint.waypointType.toUpperCase() ==
        waypoint_model.WaypointType.route.name.toUpperCase();

    final routePayload = decodeRoutePayload(
      waypoint.description,
      fallbackLatitude: waypoint.latitude,
      fallbackLongitude: waypoint.longitude,
    );

    final routePoints =
        isRoute ? routePayload.points : const <latlong2.LatLng>[];

    final routeAnchor = routePoints.isNotEmpty
        ? routePoints.first
        : latlong2.LatLng(waypoint.latitude, waypoint.longitude);

    final waypointMsg = WaypointMeshMessage(
      meshId: meshId,
      name: waypoint.name,
      latitude: routeAnchor.latitude,
      longitude: routeAnchor.longitude,
      description: isRoute ? routePayload.description : waypoint.description,
      type: waypoint.waypointType,
      routePoints: routePoints,
      colorValue: isRoute ? routePayload.colorValue : null,
    );

    final parts = waypointMsg.splitForMesh(maxMeshMessageBytes);

    debugPrint(
        '[Waypoints] 📤 Sending waypoint on channelIndex=${channel.channelIndex} (${parts.length} part(s))');

    for (var i = 0; i < parts.length; i++) {
      if (i > 0) {
        // Small delay between parts so the mesh can process each frame.
        await Future.delayed(const Duration(milliseconds: 200));
      }
      final ok =
          await _bleService.sendChannelMessage(channel.channelIndex, parts[i]);
      if (!ok) {
        debugPrint(
            '[Waypoints] ❌ Failed to send part ${i + 1}/${parts.length}');
        return false;
      }
    }
    return true;
  }

  /// Send multiple waypoints sequentially.
  ///
  /// In practice, rapid back-to-back BLE writes can fail/drop on some devices.
  /// This helper adds a small inter-send delay and retries per waypoint.
  Future<({int okCount, int failCount})> sendWaypointsToMesh(
    List<WaypointData> waypoints, {
    Duration interSendDelay = const Duration(milliseconds: 250),
    int maxAttemptsPerWaypoint = 3,
  }) async {
    var okCount = 0;
    var failCount = 0;

    for (final waypoint in waypoints) {
      var sent = false;

      for (var attempt = 1; attempt <= maxAttemptsPerWaypoint; attempt++) {
        final ok = await sendWaypointToMesh(waypoint);
        if (ok) {
          sent = true;
          break;
        }

        // Exponential-ish backoff.
        await Future.delayed(
          Duration(milliseconds: interSendDelay.inMilliseconds * attempt),
        );
      }

      if (sent) {
        okCount++;
      } else {
        failCount++;
      }

      // Always yield a bit between waypoints.
      await Future.delayed(interSendDelay);
    }

    return (okCount: okCount, failCount: failCount);
  }

  Future<void> _handleCapabilityChannelMessage({
    required String senderName,
    required String content,
    required int receivedChannelIdx,
  }) async {
    final msg = CapabilityMessage.parse(content);
    if (msg == null) {
      debugPrint(
          '[Capability] ⚠️ Failed to parse #CAP payload from "$senderName"');
      return;
    }
    // Settles it whatever radio it came in on: the advert is our own.
    if (_peers.isOwnAppId(msg.appId)) {
      debugPrint(
          '[Capability] ↩️ Ignoring our own #CAP, relayed back by "$senderName"');
      return;
    }
    final sender = await _resolveTeamSender(
      senderName: senderName,
      receivedChannelIdx: receivedChannelIdx,
      logTag: 'Capability',
      // An app id that isn't ours settles who is on that radio, even when the
      // radio is one we used to carry: they have it now. So does a tracker
      // speaking for itself, even one this phone set up (F-002).
      senderProvenForeign: msg.appId != null || msg.isFromTracker,
    );
    if (sender == null) return;

    final outcome = await _peers.recordCapability(sender.resolution.peer, msg);
    debugPrint('[Capability] ✅ Stored capability for "$senderName": $msg');
    if (_isTrackingChannel(sender.channel)) {
      final key = sender.resolution.peer.radioPublicKey;
      _capabilityController.add(CapabilityEvent(
        senderName: senderName,
        senderPubKeyHex: msg.radioKeyPrefix ??
            (key == null
                ? null
                : _bytesToHex(Uint8List.fromList(key.take(6).toList()))),
        message: msg,
        receivedAt: DateTime.now(),
      ));
    }

    if (outcome.keyMismatch && _isTrackingChannel(sender.channel)) {
      // Same name, different radio: our own advert wouldn't help them, so ask
      // them to advertise and give us the new key.
      debugPrint(
          '[Discovery] 🔑 "$senderName" is using a different radio than we have');
      _scheduleDiscovery(
        senderName: senderName,
        channel: sender.channel,
        peer: outcome.peer,
        forceRequest: true,
      );
    }
  }

  /// Resolves the sender of team traffic (#TEL, #T:, #CAP).
  ///
  /// Returns null when there is no companion context, or when the channel
  /// can't be a team channel (public or hashtag): team identity is only
  /// learned from private channels.
  ///
  /// A sender who isn't a contact on the current radio triggers a flood
  /// self-advert, but only on the tracking channel. That is how a new group
  /// finds each other: each side adverts on hearing the other's telemetry.
  Future<_TeamSender?> _resolveTeamSender({
    required String senderName,
    required int receivedChannelIdx,
    required String logTag,
    bool senderProvenForeign = false,
  }) async {
    final companionKey = _settingsService.settings.currentCompanionPublicKey;
    if (companionKey == null || companionKey.isEmpty) {
      debugPrint(
          '[$logTag] ⚠️ No companion context; ignoring message from $senderName');
      return null;
    }

    final channels = await _channelsDao.getChannelsByCompanion(companionKey);
    ChannelData? channel;
    for (final c in channels) {
      if (c.channelIndex == receivedChannelIdx) {
        channel = c;
        break;
      }
    }
    if (channel == null || !channel.canBeTrackingChannel) {
      debugPrint(
          '[$logTag] ⏭️ Ignoring message from $senderName: channel $receivedChannelIdx is not private');
      return null;
    }

    final contacts = await _contactsDao.getContactsByCompanion(companionKey);

    // Our own beacon, buffered by this radio while it had no phone and handed
    // back on connect. Resolving it would put us in the group as the radio we
    // used to carry.
    if (!senderProvenForeign && _peers.isOwnRadioName(senderName, contacts)) {
      debugPrint(
          '[$logTag] ↩️ Ignoring our own traffic, relayed back by "$senderName"');
      return null;
    }

    final resolution = await _peers.resolveChannelSender(
      radioName: senderName,
      radioContacts: contacts,
      channelHash: channel.hash,
      isTeamChannel: true,
    );

    if (!resolution.isOnRadio && _isTrackingChannel(channel)) {
      debugPrint(
          '[$logTag] 📍 Sender \'$senderName\' not on radio (${resolution.state.name})');
      _scheduleDiscovery(
        senderName: senderName,
        channel: channel,
        peer: resolution.peer,
      );
    } else if (resolution.isOnRadio) {
      _discovery.remove(senderName)?.timer?.cancel();
      // A tracker has no app behind it to name: don't keep asking (D-048).
      if (resolution.peer.appIdentityId == null &&
          !PeerDirectory.isTracker(resolution.peer) &&
          _isTrackingChannel(channel)) {
        _requestIdentity(
            senderName: senderName, channel: channel, peer: resolution.peer);
      }
    }
    _pruneDiscovery();

    return _TeamSender(resolution, channel, companionKey);
  }

  bool _isTrackingChannel(ChannelData channel) {
    final hex = _settingsService.settings.telemetryChannelHash;
    if (hex == null || hex.isEmpty) return false;
    final cleaned = hex.trim().toLowerCase().replaceFirst('0x', '');
    return int.tryParse(cleaned, radix: 16) == channel.hash;
  }

  Future<void> _handleTelemetryChannelMessage({
    required String senderName,
    required String content,
    required int pathLen,
    required int receivedChannelIdx,
    required int sentAt,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final telemetry = TelemetryMessage.parse(content);
    if (telemetry == null) {
      debugPrint('[TELREC] ⚠️ Failed to parse telemetry payload: $content');
      return;
    }

    debugPrint(
        '[TELREC] ✅ Parsed from=$senderName lat=${telemetry.latitude}, lon=${telemetry.longitude}, compBatt=${telemetry.companionBatteryMilliVolts}mV, phoneBatt=${telemetry.phoneBatteryMilliVolts}mV, needsFwd=${telemetry.needsForwarding}, maxPath=${telemetry.maxPathObserved}, autonomous=${telemetry.isAutonomousDevice}');

    final sender = await _resolveTeamSender(
      senderName: senderName,
      receivedChannelIdx: receivedChannelIdx,
      logTag: 'TELREC',
      // This app never sends the autonomous sentinel, so an autonomous beacon
      // is a tracker (perhaps one we configured), not our own traffic relayed
      // back by a radio we used to carry.
      senderProvenForeign: telemetry.isAutonomousDevice,
    );
    if (sender == null) return;
    final peer = sender.resolution.peer;
    final contact = sender.resolution.contact;

    // Emit to forwarding strategies before the remaining DB work.
    _telemetryStreamController.add(TelemetryEvent(
      senderName: senderName,
      peerId: peer.id,
      radioPublicKey: peer.radioPublicKey,
      telemetry: telemetry,
      pathLen: pathLen,
      receivedAt: DateTime.fromMillisecondsSinceEpoch(nowMs),
      sentAt: sentAt,
    ));

    if (contact != null) {
      debugPrint(
          '[TELREC] 👤 Matched contact name=\'${contact.name}\' hops=$pathLen channelIdx=$receivedChannelIdx');

      await _contactsDao.upsertContact(ContactsCompanion(
        publicKey: drift.Value(contact.publicKey),
        hash: drift.Value(contact.hash),
        name: drift.Value(senderName),
        latitude: telemetry.latitude != null
            ? drift.Value(telemetry.latitude)
            : const drift.Value.absent(),
        longitude: telemetry.longitude != null
            ? drift.Value(telemetry.longitude)
            : const drift.Value.absent(),
        lastSeen: drift.Value(nowMs),
        companionBatteryMilliVolts: telemetry.companionBatteryMilliVolts != null
            ? drift.Value(telemetry.companionBatteryMilliVolts)
            : const drift.Value.absent(),
        phoneBatteryMilliVolts: telemetry.phoneBatteryMilliVolts != null
            ? drift.Value(telemetry.phoneBatteryMilliVolts)
            : const drift.Value.absent(),
        isDirect: drift.Value(pathLen == 0),
        hopCount: drift.Value(pathLen),
        isAutonomousDevice: drift.Value(telemetry.isAutonomousDevice),
        lastTelemetryChannelIdx: drift.Value(receivedChannelIdx),
        lastTelemetryTimestamp: drift.Value(nowMs),
        companionDeviceKey: drift.Value(sender.companionKey),
      ));
      debugPrint('[TELREC] 💾 Contact updated (telemetry freshness + fields)');
    }

    await _recordPeerPosition(
      peerId: peer.id,
      nowMs: nowMs,
      latitude: telemetry.latitude,
      longitude: telemetry.longitude,
      channelHash: sender.channel.hash,
      pathLen: pathLen,
      companionBatteryMilliVolts: telemetry.companionBatteryMilliVolts,
      phoneBatteryMilliVolts: telemetry.phoneBatteryMilliVolts,
      isAutonomousDevice: telemetry.isAutonomousDevice,
    );
  }

  /// Updates the peer's last known location and position trail. Telemetry
  /// without a fix leaves both unchanged.
  Future<void> _recordPeerPosition({
    required int peerId,
    required int nowMs,
    required double? latitude,
    required double? longitude,
    required int channelHash,
    required int pathLen,
    int? companionBatteryMilliVolts,
    int? phoneBatteryMilliVolts,
    bool isAutonomousDevice = false,
  }) async {
    if (latitude == null || longitude == null) return;

    final dao = _database.peersDao;
    final existing = await dao.getLocation(peerId);
    await dao.upsertLocation(PeerLocationsCompanion(
      peerId: drift.Value(peerId),
      lastSeen: drift.Value(nowMs),
      lastLatitude: drift.Value(latitude),
      lastLongitude: drift.Value(longitude),
      lastChannelHash: drift.Value(channelHash),
      lastPathLen: drift.Value(pathLen),
      companionBatteryMilliVolts: companionBatteryMilliVolts != null
          ? drift.Value(companionBatteryMilliVolts)
          : const drift.Value.absent(),
      phoneBatteryMilliVolts: phoneBatteryMilliVolts != null
          ? drift.Value(phoneBatteryMilliVolts)
          : const drift.Value.absent(),
      isAutonomousDevice: drift.Value(isAutonomousDevice),
      isManuallyHidden: const drift.Value(false),
      hiddenAt: const drift.Value(null),
      firstSeen: drift.Value(existing?.firstSeen ?? nowMs),
      totalTelemetryReceived:
          drift.Value((existing?.totalTelemetryReceived ?? 0) + 1),
    ));

    await _addPositionHistoryPoint(
      peerId: peerId,
      timestamp: nowMs,
      latitude: latitude,
      longitude: longitude,
      channelHash: channelHash,
      pathLen: pathLen,
    );
    debugPrint('[TELREC] 🗺️ Location + history persisted for peer $peerId');
  }

  static const int _maxHistoryPoints = 50;
  static const double _stationaryGateMeters = 25.0;

  Future<void> _addPositionHistoryPoint({
    required int peerId,
    required int timestamp,
    required double latitude,
    required double longitude,
    required int channelHash,
    required int pathLen,
  }) async {
    final dao = _database.peersDao;

    // De-dupe history inserts only (push + sync can deliver the same telemetry twice).
    // Never suppress telemetry processing as a whole, to preserve high refresh rates.
    final lastRaw = await dao.getLatestPosition(peerId);

    if (lastRaw != null &&
        lastRaw.timestamp == timestamp &&
        lastRaw.latitude == latitude &&
        lastRaw.longitude == longitude &&
        lastRaw.channelHash == channelHash &&
        lastRaw.pathLen == pathLen) {
      debugPrint('[TELREC] 🔁 Duplicate position point skipped');
      return;
    }

    // Stationary gate: skip if within 25m of last known point.
    if (lastRaw != null) {
      final dist = _haversineMeters(
        lastRaw.latitude,
        lastRaw.longitude,
        latitude,
        longitude,
      );
      if (dist < _stationaryGateMeters) {
        debugPrint(
            '[TELREC] 📍 Stationary gate: ${dist.toStringAsFixed(1)}m < ${_stationaryGateMeters}m, skipped');
        return;
      }
    }

    await dao.insertPosition(PeerPositionHistoryCompanion.insert(
      peerId: peerId,
      timestamp: timestamp,
      latitude: latitude,
      longitude: longitude,
      channelHash: channelHash,
      pathLen: pathLen,
    ));

    await _thinPositionHistory(peerId);
  }

  /// Haversine distance in meters between two lat/lng points.
  static double _haversineMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const R = 6371000.0; // Earth radius in meters
    final dLat = (lat2 - lat1) * (math.pi / 180);
    final dLon = (lon2 - lon1) * (math.pi / 180);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * (math.pi / 180)) *
            math.cos(lat2 * (math.pi / 180)) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    return R * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  }

  /// Thin the position history for a peer to at most [_maxHistoryPoints]
  /// real GPS points, keeping the first (oldest) and last (newest) and
  /// evenly-spaced points in between.
  Future<void> _thinPositionHistory(int peerId) async {
    final dao = _database.peersDao;
    final all = await dao.getPositions(peerId);

    if (all.length <= _maxHistoryPoints) return;

    // Keep first and last; pick (_maxHistoryPoints - 2) points at evenly-
    // spaced *timestamps* so the history represents uniform time intervals.
    final keepIds = <int>{all.first.id, all.last.id};
    final innerCount = _maxHistoryPoints - 2;
    final tMin = all.first.timestamp;
    final tMax = all.last.timestamp;
    final tStep = (tMax - tMin) / (innerCount + 1);
    var searchStart = 1; // skip first, already kept
    for (var i = 1; i <= innerCount; i++) {
      final targetT = tMin + (i * tStep);
      // Find the point closest to targetT, scanning forward from the last match.
      var bestIdx = searchStart;
      var bestDiff = (all[bestIdx].timestamp - targetT).abs();
      for (var j = searchStart + 1; j < all.length - 1; j++) {
        final diff = (all[j].timestamp - targetT).abs();
        if (diff < bestDiff) {
          bestDiff = diff;
          bestIdx = j;
        } else {
          // Timestamps are sorted, so once diff starts growing we can stop.
          break;
        }
      }
      keepIds.add(all[bestIdx].id);
      searchStart = bestIdx + 1;
      if (searchStart >= all.length - 1) searchStart = all.length - 2;
    }

    final deleteIds =
        all.where((p) => !keepIds.contains(p.id)).map((p) => p.id).toList();
    if (deleteIds.isNotEmpty) {
      await dao.deletePositions(deleteIds);
    }
  }

  /// Convert bytes to hex string
  String _bytesToHex(Uint8List bytes) {
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Send direct message to contact
  /// Returns message ID if successful, null if failed
  Future<String?> sendDirectMessage({
    required String recipientPublicKey,
    required int recipientHash,
    required String content,
  }) async {
    try {
      debugPrint(
          '[MessageRepository] 📤 Sending direct message to ${recipientPublicKey.substring(0, 8)}... (hash: $recipientHash)');

      final companionKey = _settingsService.settings.currentCompanionPublicKey;
      if (companionKey != null && companionKey.isNotEmpty) {
        final contact = await _contactsDao.getContactByHashForCompanion(
            recipientHash, companionKey);
        if (contact != null && contact.isRepeater) {
          debugPrint(
              '[MessageRepository] 🚫 Blocked DM to repeater contact (hash: $recipientHash)');
          return null;
        }
      }

      // Generate message ID and timestamp
      final messageId = _uuid.v4();
      final timestamp = (DateTime.now().millisecondsSinceEpoch / 1000).floor();

      // Get selfInfo for sender public key (optional - for display purposes)
      final selfInfo = _bleService.selfInfo;
      final senderPubKeyBytes = selfInfo?.publicKey ??
          Uint8List(32); // Empty 32-byte array if not available

      // Create message in database with SENDING status
      // Note: ackChecksum will be populated after firmware responds with RESP_CODE_SENT
      final message = MessagesCompanion(
        id: drift.Value(messageId),
        senderId: drift.Value(senderPubKeyBytes),
        senderName: const drift.Value.absent(),
        channelHash: drift.Value(recipientHash), // Use recipient hash for DMs
        content: drift.Value(content),
        timestamp: drift.Value(timestamp * 1000), // Store as milliseconds
        isPrivate: const drift.Value(true),
        isRead: const drift.Value(true), // Sent messages are already read
        ackChecksum:
            const drift.Value.absent(), // Will be set after RESP_CODE_SENT
        deliveryStatus: const drift.Value('SENDING'),
        heardByCount: const drift.Value(0),
        attempt: const drift.Value(0),
        isSentByMe: const drift.Value(true),
        companionDeviceKey:
            drift.Value(_settingsService.settings.currentCompanionPublicKey),
      );

      await _messagesDao.insertMessage(message);
      debugPrint('[MessageRepository] 💾 Message stored with ID $messageId');

      // Send via BLE — firmware routes based on its stored path for this contact.
      // attempt=0 uses whatever path firmware currently has (direct if known, flood if not).
      final recipientBytes = _hexToBytes(recipientPublicKey);
      final frameSuccess = await _bleService.sendDirectMessage(
          recipientBytes, content,
          attempt: 0, timestamp: timestamp);

      if (!frameSuccess) {
        debugPrint('[MessageRepository] ❌ Failed to send BLE frame');
        await _messagesDao.updateDeliveryStatus(messageId, 'FAILED');
        return null;
      }

      // Wait for RESP_CODE_SENT from firmware (contains expectedAck and timeoutMs)
      debugPrint('[MessageRepository] ⏳ Waiting for RESP_CODE_SENT...');
      final sentResponse = await _waitForSentResponse(timeoutMs: 2000);

      if (sentResponse == null) {
        debugPrint('[MessageRepository] ⏱️ Timeout waiting for RESP_CODE_SENT');
        // No firmware confirmation at all — leave as SENDING, do not retry
        return messageId;
      }

      // Store ACK checksum so incoming PUSH_SEND_CONFIRMED (0x82) can match this send
      if (sentResponse.expectedAck != null) {
        await _messagesDao.updateMessageAckChecksum(
            messageId, sentResponse.expectedAck!);
        debugPrint(
            '[MessageRepository] 🔐 ACK checksum stored: ${_bytesToHex(sentResponse.expectedAck!)}');
      }

      await _messagesDao.updateDeliveryStatus(messageId, 'SENT');

      // Schedule a retry in case no PUSH_SEND_CONFIRMED arrives within the
      // firmware's estimated timeout. On timeout, CMD_RESET_PATH is issued to
      // clear stale path data, then the message is resent with flood routing.
      final timeoutMs = sentResponse.timeoutMs ?? 8000;
      final retry = _PendingRetry(
        attempt: 0,
        recipientBytes: recipientBytes,
        content: content,
        timestamp: timestamp,
        messageId: messageId,
      );
      _pendingRetries[messageId] = retry;
      _scheduleDmRetry(retry, Duration(milliseconds: timeoutMs));

      debugPrint(
          '[MessageRepository] ✅ DM sent (attempt 0, flood=${sentResponse.isFlood}), '
          'waiting for ACK (timeout=${timeoutMs}ms)');
      return messageId;
    } catch (e) {
      debugPrint('[MessageRepository] ⚠️ Error sending direct message: $e');
      return null;
    }
  }

  /// Schedule a DM retry timer. Cancels any existing timer on [retry].
  void _scheduleDmRetry(_PendingRetry retry, Duration timeout) {
    retry.timer?.cancel();
    retry.timer = Timer(timeout, () => unawaited(_onDmRetryTimeout(retry)));
  }

  /// Called when the ACK timer fires for a direct message.
  /// Issues CMD_RESET_PATH to clear the stale firmware path, then resends
  /// with flood routing. Repeats up to [_dmMaxAttempts] times before failing.
  Future<void> _onDmRetryTimeout(_PendingRetry retry) async {
    // Guard: message may have been delivered while the timer was pending.
    final msg = await _messagesDao.getMessageById(retry.messageId);
    if (msg == null || msg.deliveryStatus != 'SENT') {
      _pendingRetries.remove(retry.messageId);
      return;
    }

    final nextAttempt = retry.attempt + 1;

    if (nextAttempt > _dmMaxAttempts) {
      debugPrint(
          '[MessageRepository] ❌ DM failed after ${retry.attempt} attempt(s): ${retry.messageId.substring(0, 8)}');
      await _messagesDao.updateDeliveryStatus(retry.messageId, 'FAILED');
      _pendingRetries.remove(retry.messageId);
      return;
    }

    debugPrint('[MessageRepository] 🔄 DM retry $nextAttempt/$_dmMaxAttempts — '
        'clearing path, resending as flood: ${retry.messageId.substring(0, 8)}');

    // Clear the firmware's stored path so the next send uses flood routing.
    await _bleService.resetContactPath(retry.recipientBytes);

    retry.attempt = nextAttempt;

    final sent = await _bleService.sendDirectMessage(
        retry.recipientBytes, retry.content,
        attempt: nextAttempt, timestamp: retry.timestamp);

    if (!sent) {
      debugPrint('[MessageRepository] ❌ Failed to send retry BLE frame');
      await _messagesDao.updateDeliveryStatus(retry.messageId, 'FAILED');
      _pendingRetries.remove(retry.messageId);
      return;
    }

    final sentResponse = await _waitForSentResponse(timeoutMs: 2000);
    if (sentResponse == null) {
      debugPrint(
          '[MessageRepository] ⏱️ Timeout waiting for RESP_CODE_SENT on retry $nextAttempt');
      await _messagesDao.updateDeliveryStatus(retry.messageId, 'FAILED');
      _pendingRetries.remove(retry.messageId);
      return;
    }

    // Update ACK checksum for the new attempt so PUSH_SEND_CONFIRMED can match.
    if (sentResponse.expectedAck != null) {
      await _messagesDao.updateMessageAckChecksum(
          retry.messageId, sentResponse.expectedAck!);
      debugPrint('[MessageRepository] 🔐 Retry ACK checksum updated');
    }

    // Restart the timer with the firmware's new timeout estimate.
    final timeoutMs = sentResponse.timeoutMs ?? 8000;
    _scheduleDmRetry(retry, Duration(milliseconds: timeoutMs));
    debugPrint(
        '[MessageRepository] ⏳ Retry $nextAttempt sent (flood=${sentResponse.isFlood}), '
        'waiting for ACK (timeout=${timeoutMs}ms)');
  }

  /// Send channel message
  /// Returns message ID if successful, null if failed
  /// Note: Channel messages do NOT support ACK tracking (only direct messages do)
  Future<String?> sendChannelMessage({
    required int channelIndex,
    required int channelHash,
    required String content,
  }) async {
    try {
      debugPrint(
          '[MessageRepository] 📤 Sending channel message to channel $channelIndex');

      // Generate message ID and timestamp
      final messageId = _uuid.v4();
      final timestamp = (DateTime.now().millisecondsSinceEpoch / 1000).floor();

      // Get selfInfo for sender public key (optional - for display purposes)
      final selfInfo = _bleService.selfInfo;
      final senderPubKeyBytes = selfInfo?.publicKey ??
          Uint8List(32); // Empty 32-byte array if not available

      // Create message in database with SENDING status
      // Channel messages do NOT have ACK tracking
      final message = MessagesCompanion(
        id: drift.Value(messageId),
        senderId: drift.Value(senderPubKeyBytes),
        senderName: const drift.Value.absent(),
        channelHash: drift.Value(channelHash),
        content: drift.Value(content),
        timestamp: drift.Value(timestamp * 1000), // Store as milliseconds
        isPrivate: const drift.Value(false),
        isRead: const drift.Value(true), // Sent messages are already read
        ackChecksum: const drift.Value.absent(), // No ACK for channel messages
        deliveryStatus: const drift.Value('SENDING'),
        heardByCount: const drift.Value(0),
        attempt: const drift.Value(0),
        isSentByMe: const drift.Value(true),
        companionDeviceKey:
            drift.Value(_settingsService.settings.currentCompanionPublicKey),
      );

      await _messagesDao.insertMessage(message);
      debugPrint(
          '[MessageRepository] 💾 Channel message stored with ID $messageId');

      // Send via BLE
      final success =
          await _bleService.sendChannelMessage(channelIndex, content);

      if (success) {
        // Update status to SENT (no ACK tracking for channels)
        await _messagesDao.updateDeliveryStatus(messageId, 'SENT');
        debugPrint('[MessageRepository] ✅ Channel message sent successfully');
        return messageId;
      } else {
        debugPrint('[MessageRepository] ❌ Failed to send channel message');
        return null;
      }
    } catch (e) {
      debugPrint('[MessageRepository] ⚠️ Error sending channel message: $e');
      return null;
    }
  }

  /// Generate deterministic message ID to prevent duplicates
  /// Uses UUID v5 (name-based) with message properties as seed
  String _generateMessageId({
    required Uint8List senderId,
    required int timestamp,
    required String content,
    required int channelHash,
  }) {
    // Create a deterministic name string from message properties
    final senderHex = _bytesToHex(senderId);
    final name = '$senderHex:$timestamp:$channelHash:$content';

    // Use UUID v5 with DNS namespace (arbitrary choice, just need consistency)
    return _uuid.v5(Uuid.NAMESPACE_DNS, name);
  }

  /// Convert hex string to bytes
  Uint8List _hexToBytes(String hex) {
    if (hex.length % 2 != 0) {
      throw ArgumentError('Hex string length must be even');
    }

    final bytes = <int>[];
    for (int i = 0; i < hex.length; i += 2) {
      final hexByte = hex.substring(i, i + 2);
      bytes.add(int.parse(hexByte, radix: 16));
    }
    return Uint8List.fromList(bytes);
  }

  Future<void> _handleTopologyChannelMessage({
    required String senderName,
    required String content,
    required int pathLen,
    required int receivedChannelIdx,
    required int sentAt,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final msg = TopologyMessage.parse(content);
    if (msg == null) {
      debugPrint('[Topology] ⚠️ Failed to parse #T: payload');
      return;
    }

    debugPrint(
        '[Topology] ✅ Parsed lat=${msg.latitude}, lon=${msg.longitude}, nodeCount=${msg.nodeCount}');

    final sender = await _resolveTeamSender(
      senderName: senderName,
      receivedChannelIdx: receivedChannelIdx,
      logTag: 'Topology',
    );
    if (sender == null) return;
    final peer = sender.resolution.peer;
    final contact = sender.resolution.contact;

    // Emit to forwarding strategies. The contact doesn't have to be on this
    // radio.
    final radioKey = peer.radioPublicKey;
    _topologyStreamController.add(TopologyEvent(
      senderName: senderName,
      // 12-char lowercase hex = first 6 bytes of the sender's public key.
      senderPubKeyHex: radioKey == null
          ? null
          : _bytesToHex(Uint8List.fromList(radioKey.take(6).toList())),
      message: msg,
      pathLen: pathLen,
      receivedAt: DateTime.fromMillisecondsSinceEpoch(nowMs),
      sentAt: sentAt,
    ));

    if (contact != null) {
      // DB update — same contact fields as #TEL: handler.
      await _contactsDao.upsertContact(ContactsCompanion(
        publicKey: drift.Value(contact.publicKey),
        hash: drift.Value(contact.hash),
        name: drift.Value(senderName),
        latitude: msg.latitude != null
            ? drift.Value(msg.latitude)
            : const drift.Value.absent(),
        longitude: msg.longitude != null
            ? drift.Value(msg.longitude)
            : const drift.Value.absent(),
        lastSeen: drift.Value(nowMs),
        companionBatteryMilliVolts: msg.companionBatteryMilliVolts != null
            ? drift.Value(msg.companionBatteryMilliVolts)
            : const drift.Value.absent(),
        phoneBatteryMilliVolts: msg.phoneBatteryMilliVolts != null
            ? drift.Value(msg.phoneBatteryMilliVolts)
            : const drift.Value.absent(),
        isDirect: drift.Value(pathLen == 0),
        hopCount: drift.Value(pathLen),
        lastTelemetryChannelIdx: drift.Value(receivedChannelIdx),
        lastTelemetryTimestamp: drift.Value(nowMs),
        companionDeviceKey: drift.Value(sender.companionKey),
      ));
    }

    await _recordPeerPosition(
      peerId: peer.id,
      nowMs: nowMs,
      latitude: msg.latitude,
      longitude: msg.longitude,
      channelHash: sender.channel.hash,
      pathLen: pathLen,
      companionBatteryMilliVolts: msg.companionBatteryMilliVolts,
      phoneBatteryMilliVolts: msg.phoneBatteryMilliVolts,
    );
  }

  // --- Discovery ---

  /// How long after a sender's last packet we stop trying to identify them.
  /// Matches the forwarding staleness window: once they stop transmitting,
  /// there is nothing to resolve.
  static const Duration _discoveryStaleAfter = Duration(minutes: 5);

  /// Spread applied to discovery replies. Everyone who can't resolve a sender
  /// hears the same packet at the same instant; replying immediately would
  /// collide. It is not a backoff — the next packet retries straight away.
  static const Duration _discoveryJitter = Duration(seconds: 3);

  final Map<String, _DiscoveryAttempt> _discovery = {};

  // Fast discovery (forwarding V2): each phone advertises once by itself (see
  // CapabilityPublisher), adverts that come before the sender is known are
  // kept, and one phone's request serves everyone.

  /// Wait before asking, so that one phone asks and the others hear it.
  static const Duration _askDelay = Duration(seconds: 3);
  static const Duration _askSpread = Duration(seconds: 7);

  /// The answer goes to everyone, so nobody asks again this soon.
  static const Duration _askedRecently = Duration(seconds: 20);

  /// When somebody last asked for an advert, by the radio name asked for.
  final Map<String, DateTime> _askedAt = {};

  /// Adverts of people not heard on the tracking channel yet, by radio name.
  /// The radio drops a second copy, so they can't be had again by waiting.
  final Map<String, Uint8List> _keptAdverts = {};

  bool get _fastDiscovery => _settingsService.settings.fastDiscoveryInUse;

  /// Cap on the heard-nearby list, so a busy mesh can't grow it without end.
  static const int maxHeardAdverts = 100;

  /// Tries to identify an unresolved sender, one packet per packet received.
  ///
  /// Alternates between the two halves of discovery:
  /// - our own flood advert, so they can add us;
  /// - a `#CAP:R:` request, so they advertise and we can add them.
  ///
  /// [forceRequest] skips straight to the request: used when a known radio
  /// name turns up with a different key (they switched radios), where our own
  /// advert tells them nothing new.
  ///
  /// With fast discovery it uses an advert it already has, or else asks,
  /// unless somebody else just did.
  void _scheduleDiscovery({
    required String senderName,
    required ChannelData channel,
    required PeerData peer,
    bool forceRequest = false,
  }) {
    if (_fastDiscovery) {
      final advert = _takeKeptAdvert(senderName, peer);
      if (advert != null) {
        unawaited(_addFromAdvert(advert, senderName));
        return;
      }
    }

    final now = DateTime.now();
    final attempt = _discovery[senderName];

    if (attempt?.timer?.isActive ?? false) return;

    // A sender who went quiet and came back starts over.
    final stale = attempt == null ||
        now.difference(attempt.lastHeard) > _discoveryStaleAfter;
    final count = stale ? 0 : attempt.count;

    final fast = _fastDiscovery;
    final sendRequest = fast || forceRequest || count.isOdd;
    final next = _DiscoveryAttempt(count: count + 1, lastHeard: now);
    _discovery[senderName] = next;

    next.timer = Timer(
      fast
          ? _askDelay +
              Duration(milliseconds: _random.nextInt(_askSpread.inMilliseconds))
          : Duration(
              milliseconds: _random.nextInt(_discoveryJitter.inMilliseconds)),
      () async {
        // Resolution can land during the delay (their advert, or a contact
        // sync); don't transmit for a sender we can already see.
        // Someone who moved radios keeps their name, so the old radio's
        // contact would match by name alone: only the radio they named counts.
        final current = _peers.byId(peer.id);
        final movedTo = current != null && current.radioPublicKey == null
            ? current.radioKeyPrefix
            : null;
        if (await _isContactOnRadio(senderName, keyPrefix: movedTo)) {
          debugPrint(
              '[Discovery] ✅ "$senderName" resolved before sending; skipped');
          _discovery.remove(senderName);
          return;
        }
        if (fast) {
          final asked = _askedAt[senderName];
          if (asked != null &&
              DateTime.now().difference(asked) < _askedRecently) {
            debugPrint('[Discovery] 👂 "$senderName" was just asked; listening');
            return;
          }
          _askedAt[senderName] = DateTime.now();
        }
        if (sendRequest) {
          final request = CapabilityRequest(
            targetRadioName: senderName,
            targetKeyPrefix: peer.radioPublicKey == null
                ? null
                : _bytesToHex(
                    Uint8List.fromList(peer.radioPublicKey!.take(6).toList())),
          );
          debugPrint(
              '[Discovery] 📣 Asking "$senderName" to advertise: ${request.encode()}');
          await _bleService.sendChannelMessage(
              channel.channelIndex, request.encode());
        } else {
          debugPrint(
              '[Discovery] 📤 Advertising ourselves for "$senderName"');
          await _bleService.sendSelfAdvert();
        }
      },
    );
  }

  /// How often one sender is asked for its `#CAP:`. Older installs never send
  /// an app id, so the question can go unanswered; this bounds the airtime.
  static const Duration _identityRequestInterval = Duration(minutes: 30);

  final Map<int, DateTime> _identityRequestedAt = {};

  /// Asks a sender we can reach, but whose phone we don't know, for its
  /// `#CAP:`.
  ///
  /// A teammate who moves to a radio we already hold a contact for resolves
  /// straight to that contact, as a new peer with no alias, so discovery
  /// never runs for them. Their CAP carries the app id that folds that peer
  /// back into the person they are. They publish one shortly after
  /// connecting, but if we missed it the next is up to an hour away.
  void _requestIdentity({
    required String senderName,
    required ChannelData channel,
    required PeerData peer,
  }) {
    final now = DateTime.now();
    final last = _identityRequestedAt[peer.id];
    if (last != null && now.difference(last) < _identityRequestInterval) {
      return;
    }
    _identityRequestedAt[peer.id] = now;

    Timer(
      Duration(milliseconds: _random.nextInt(_discoveryJitter.inMilliseconds)),
      () async {
        // Their CAP may have landed during the delay.
        final latest = _peers.byId(peer.id);
        if (latest?.appIdentityId != null) return;
        if (latest != null && PeerDirectory.isTracker(latest)) return;
        final key = peer.radioPublicKey;
        final request = CapabilityRequest(
          targetRadioName: senderName,
          targetKeyPrefix: key == null
              ? null
              : _bytesToHex(Uint8List.fromList(key.take(6).toList())),
        );
        debugPrint(
            '[Discovery] 🪪 Asking "$senderName" who they are: ${request.encode()}');
        await _bleService.sendChannelMessage(
            channel.channelIndex, request.encode());
      },
    );
  }

  Future<bool> _isContactOnRadio(String radioName, {String? keyPrefix}) async {
    final companionKey = _settingsService.settings.currentCompanionPublicKey;
    if (companionKey == null || companionKey.isEmpty) return false;
    final contacts = await _contactsDao.getContactsByCompanion(companionKey);
    return contacts.any((c) =>
        c.name == radioName &&
        (keyPrefix == null ||
            _bytesToHex(Uint8List.fromList(c.publicKey.take(6).toList())) ==
                keyPrefix));
  }

  /// Drops discovery state for senders that have gone quiet.
  void _pruneDiscovery() {
    final now = DateTime.now();
    _discovery.removeWhere((_, attempt) {
      final expired =
          now.difference(attempt.lastHeard) > _discoveryStaleAfter * 2;
      if (expired) attempt.timer?.cancel();
      return expired;
    });
    _askedAt.removeWhere((_, at) => now.difference(at) > _askedRecently);
  }

  /// The advert kept under [radioName], unless it is from another radio than
  /// the one this person is known to use.
  Uint8List? _takeKeptAdvert(String radioName, PeerData peer) {
    final frame = _keptAdverts[radioName];
    if (frame == null) return null;
    final prefix = _bytesToHex(frame.sublist(1, 7));
    final key = peer.radioPublicKey;
    final expected = key == null
        ? peer.radioKeyPrefix
        : _bytesToHex(Uint8List.fromList(key.take(6).toList()));
    if (expected != null && expected != prefix) return null;
    return _keptAdverts.remove(radioName);
  }

  /// Handles PUSH_NEW_ADVERT (0x8A): an advert the radio did NOT store,
  /// because it is in manual-add mode, the advert came from too far, or the
  /// contact table is full. The push carries the whole contact record, so the
  /// contact can be added in software — but only for people we actually want:
  /// a peer we already know by key, or a sender we are currently trying to
  /// identify. Everyone else's advert is ignored, which is what manual-add
  /// mode is for.
  Future<void> _handleNewAdvertPush(Uint8List frame) async {
    final contact = BleResponseParser.parseContactRecord(frame);
    if (contact == null) return;

    final known = _peers.byRadioKey(contact.publicKey);
    final wanted = known != null && known.isTeamMember ||
        _discovery.containsKey(contact.name);

    if (!wanted) {
      // Not ours to add automatically, but not junk either: list it so the
      // user can add them by hand instead of the advert being dropped.
      debugPrint(
          '[Discovery] 📇 Listing unstored advert from "${contact.name}"');
      if (_fastDiscovery && !contact.isRepeater && !contact.isRoomServer) {
        _keptAdverts.remove(contact.name);
        _keptAdverts[contact.name] = frame;
        if (_keptAdverts.length > maxHeardAdverts) {
          _keptAdverts.remove(_keptAdverts.keys.first);
        }
      }
      await _database.heardAdvertsDao.record(
        publicKey: contact.publicKey,
        name: contact.name,
        advertType: contact.isRepeater
            ? 2
            : contact.isRoomServer
                ? 3
                : 1,
        lastAdvertTimestamp: contact.lastSeen,
        latitude: contact.latitude,
        longitude: contact.longitude,
      );
      await _database.heardAdvertsDao.trimTo(maxHeardAdverts);
      return;
    }
    await _addFromAdvert(frame, contact.name);
  }

  /// Puts the sender of an unstored advert on the radio as a contact.
  Future<void> _addFromAdvert(Uint8List frame, String name) async {
    debugPrint('[Discovery] ➕ Adding "$name" from an unstored advert');
    // Without its last field, lastmod, the radio uses its current time. With
    // that of a kept advert, the contact could be older than our last sync,
    // and the one below would skip it.
    final record = Uint8List.sublistView(frame, 0, frame.length - 4);
    final ok = await _bleManager
        .sendFrame(BleCommands.buildAddUpdateContactFromAdvert(record));
    if (!ok) {
      debugPrint('[Discovery] ❌ Failed to add contact "$name"');
      return;
    }

    _discovery.remove(name)?.timer?.cancel();
    await _database.heardAdvertsDao
        .remove(Uint8List.fromList(frame.sublist(1, 33)));

    // Pull the contact back so the peer picks up its key and route.
    final companionKey = _settingsService.settings.currentCompanionPublicKey;
    final since = (companionKey != null && companionKey.isNotEmpty)
        ? _settingsService.getContactLastmod(companionKey)
        : 0;
    await _contactRepository.syncContactsComplete(since: since);
  }

  /// Dispose resources
  void dispose() {
    stopPushListener();
    for (final attempt in _discovery.values) {
      attempt.timer?.cancel();
    }
    _discovery.clear();
    _telemetryStreamController.close();
    _topologyStreamController.close();
    _heardPacketController.close();
    _capabilityRequestController.close();
    _capabilityController.close();
  }
}

/// Tracks in-flight retry state for a single direct message.
class _PendingRetry {
  Timer? timer;
  int attempt;
  final List<int> recipientBytes;
  final String content;
  final int timestamp;
  final String messageId;

  _PendingRetry({
    required this.attempt,
    required this.recipientBytes,
    required this.content,
    required this.timestamp,
    required this.messageId,
  });
}

/// Buffer for reassembling multi-part waypoint route messages.
class _WaypointPartBuffer {
  final WaypointMeshMessage msg;
  final String senderName;
  final int totalParts;
  final DateTime receivedAt;
  final Map<int, String> chunks = <int, String>{};

  _WaypointPartBuffer({
    required this.msg,
    required this.senderName,
    required this.totalParts,
    required this.receivedAt,
  });
}

/// Resolved sender of team traffic, with the channel it arrived on.
class _TeamSender {
  final PeerResolution resolution;
  final ChannelData channel;
  final String companionKey;

  const _TeamSender(this.resolution, this.channel, this.companionKey);
}

/// One in-flight attempt to identify a sender we can't resolve.
class _DiscoveryAttempt {
  final int count;
  final DateTime lastHeard;
  Timer? timer;

  _DiscoveryAttempt({required this.count, required this.lastHeard});
}
