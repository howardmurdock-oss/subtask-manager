import 'toy/toy_remote.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/sync_message.dart';
import '../models/order_item.dart';
import '../models/order_pack.dart';
import '../models/active_order.dart';
import '../models/active_redemption.dart';
import '../models/partner_contact.dart';
import '../models/chat_message.dart';
import '../models/quest_item.dart';
import '../models/task_list.dart';
import '../core/security/encryption_helper.dart';
import '../core/security/pairing_crypto.dart';
import '../core/notifications/notification_service.dart';
import '../core/sound/sound_service.dart';
import 'order_engine.dart';
import 'partner_service.dart';
import 'push_service.dart';
import 'worker_socket_service.dart';
import 'chat_service.dart';
import 'quest_service.dart';
import 'task_list_service.dart';
import 'chastity_timer_service.dart';
import 'timer_notice.dart';
import 'patreon_sponsorship.dart';
import '../models/chastity_timer.dart';
import 'public_visitor_service.dart';
import 'visitor_notice.dart';

enum ConnectionRole { none, player, director }
enum ConnectionStatus { disconnected, listening, connecting, connected }
enum ConnectionTransport { cloudRelay, localWifi, directIp }

class SyncService extends ChangeNotifier {
  final OrderEngine _engine;
  PartnerService? _partnerService;
  ChatService? _chatService;
  QuestService? _questService;
  ChastityTimerService? _timerService;
  final StreamController<ActiveOrder> _incomingOrderController = StreamController<ActiveOrder>.broadcast();

  Stream<ActiveOrder> get onOrderReceived => _incomingOrderController.stream;
  QuestService? get questService => _questService;

  ConnectionRole _role = ConnectionRole.none;
  ConnectionStatus _status = ConnectionStatus.disconnected;
  ConnectionTransport _transport = ConnectionTransport.cloudRelay;
  String _statusMessage = 'Ready to pair';
  bool _autoConnect = false;

  String _deviceId = '';
  String _pairingCode = '';
  String _pairingSecret = '';
  String _nickname = '';
  String? _connectedPeerIp;
  String _customRelayHost = 'ntfy.envs.net';
  int _port = 8899;

  // Remote Submissive State (Observed by Director)
  List<ActiveOrder> _remoteActiveOrders = [];
  List<ActiveOrder> _remoteReviewOrders = [];
  /// Maps remote review order IDs to the sender's pairing code/id for routing approval responses
  final Map<String, String> _remoteReviewSenderCode = {};
  final Map<String, String> _remoteReviewSenderId = {};
  List<ActiveRedemption> _remotePendingRedemptions = [];
  int _remoteTokens = 0;
  int _remoteStreak = 0;

  // Keyed by the reporting player's pairing code. A single set of fields meant
  // a director with two players saw whichever had broadcast most recently.
  final Map<String, int> _remoteTokensByCode = {};
  final Map<String, int> _remoteStreakByCode = {};
  final Map<String, List<ActiveRedemption>> _remoteRedemptionsByCode = {};
  /// Set of order IDs and titles confirmed to be actively mounted on submissive's dashboard
  final Set<String> _confirmedOnPlayerOrderIds = <String>{};
  /// Set of quest IDs and titles confirmed to be received by player
  final Set<String> _confirmedOnPlayerQuestIds = <String>{};
  /// Set of order IDs and titles that have been recalled or cleared by Director (tombstone ledger)
  final Set<String> _recalledOrderIds = <String>{};
  final Set<String> _recalledOrderTitles = <String>{};

  // Local Wi-Fi / Direct IP socket
  HttpServer? _server;
  WebSocket? _socket;
  StreamSubscription? _socketSubscription;

  WebSocket? _cloudSocket;
  StreamSubscription? _cloudSubscription;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  Timer? _bgDrainTimer;
  final HttpClient _httpClient = HttpClient();
  final Set<String> _processedMessageIds = <String>{};
  final Set<String> _processedNtfyIds = <String>{};
  final Set<String> _pastPairingCodes = <String>{};
  final Set<String> _handledDirectiveIds = <String>{};
  int? _lastSyncTimestampMs;
  Timer? _saveProcessedIdsTimer;
  bool _isConnecting = false;
  bool _isPolling = false;

  /// Calculates a dynamic 'since' parameter based on when the app last synced.
  /// Protects against over-fetching 24 hours of messages on every launch.
  String getDynamicSinceParam() {
    if (_lastSyncTimestampMs == null || _lastSyncTimestampMs! <= 0) {
      return '24h';
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final diffMs = nowMs - _lastSyncTimestampMs!;
    final elapsedMinutes = diffMs > 0 ? (diffMs / 60000).floor() : 0;
    // Safety buffer: elapsed + 5 minutes, clamped between 5m and 1440m (24h)
    final safeMinutes = (elapsedMinutes + 5).clamp(5, 1440);
    if (safeMinutes >= 1440) return '24h';
    return '${safeMinutes}m';
  }

  void updateLastSyncTimestamp() {
    _lastSyncTimestampMs = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setInt('last_sync_timestamp_ms', _lastSyncTimestampMs!);
    }).catchError((_) {});
  }

  @visibleForTesting
  void setLastSyncTimestampForTesting(int? timestampMs) {
    _lastSyncTimestampMs = timestampMs;
  }

  // Broadcast throttling to prevent relay rate-limiting
  Timer? _broadcastDebounceTimer;
  DateTime? _lastBroadcastTime;
  // State broadcasts are the app's highest-volume relay traffic. At eight
  // seconds a single player could issue over 400 publishes an hour against a
  // shared public relay, which is what drove it to answer 429 and drop
  // directives on the floor. Player state is ambient information; a minute of
  // lag costs nothing. Directives, acks and chat are event-driven and are not
  // affected by this interval.
  static const _broadcastMinInterval = Duration(seconds: 60);
  static const _broadcastDebounceDelay = Duration(seconds: 10);

  SyncService(this._engine, {PartnerService? partnerService}) : _partnerService = partnerService {
    _deviceId = generateRandomId(8);
    _pairingCode = generateRandomCode(6);
    _pairingSecret = generateRandomCode(6);

    _httpClient.connectionTimeout = const Duration(seconds: 8);
    _httpClient.idleTimeout = const Duration(seconds: 15);
    _httpClient.maxConnectionsPerHost = 20;

    // Auto-broadcast when local player engine state changes (debounced)
    _engine.addListener(_onEngineChanged);
  }

  void setAppRole(ConnectionRole role) {
    if (_role != role) {
      _role = role;
      _savePairingSettings();
      if (_role == ConnectionRole.director) {
        requestStateFromPlayer();
      } else {
        _doBroadcastNow();
      }
      notifyListeners();
    }
  }

  /// Debounced handler: waits 10s after the last engine change before broadcasting.
  /// This prevents the per-second timer ticks from flooding the relay.
  void _onEngineChanged() {
    _broadcastDebounceTimer?.cancel();
    _broadcastDebounceTimer = Timer(_broadcastDebounceDelay, () {
      _doBroadcastNow();
    });
  }

  Future<void> init({bool deferNetwork = false}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedAuto = prefs.getBool('pairing_auto_connect') ?? false;
      final savedDeviceId = prefs.getString('pairing_device_id');
      final savedCode = prefs.getString('pairing_code');
      final savedSecret = prefs.getString('pairing_secret');
      final savedNickname = prefs.getString('pairing_nickname');
      final savedRole = prefs.getString('pairing_role');
      final savedTransport = prefs.getString('pairing_transport');
      final savedHost = prefs.getString('pairing_host_ip');
      final savedRelay = prefs.getString('pairing_custom_relay');
      final savedPort = prefs.getInt('pairing_port');

      if (savedDeviceId != null && savedDeviceId.isNotEmpty) {
        _deviceId = savedDeviceId;
      } else {
        await prefs.setString('pairing_device_id', _deviceId);
      }
      if (savedCode != null && savedCode.isNotEmpty) {
        _pairingCode = savedCode;
      } else {
        await prefs.setString('pairing_code', _pairingCode);
      }
      if (savedSecret != null && savedSecret.isNotEmpty) {
        _pairingSecret = savedSecret;
      } else {
        await prefs.setString('pairing_secret', _pairingSecret);
      }
      if (savedNickname != null) _nickname = savedNickname;
      if (savedHost != null) _connectedPeerIp = savedHost;
      if (savedRelay != null && savedRelay.isNotEmpty && savedRelay != 'ntfy.sh') {
        _customRelayHost = savedRelay;
      } else {
        _customRelayHost = 'ntfy.envs.net';
      }
      await prefs.setString('pairing_custom_relay', _customRelayHost);
      if (savedPort != null) _port = savedPort;

      if (savedTransport != null) {
        _transport = ConnectionTransport.values.firstWhere(
          (e) => e.name == savedTransport,
          orElse: () => ConnectionTransport.cloudRelay,
        );
      }

      if (savedRole != null) {
        _role = ConnectionRole.values.firstWhere(
          (e) => e.name == savedRole,
          orElse: () => ConnectionRole.none,
        );
      }

      final savedProcessedIdsV2 = prefs.getStringList('processed_sync_message_ids_v2');
      if (savedProcessedIdsV2 != null) {
        _processedMessageIds.addAll(savedProcessedIdsV2);
      }
      final savedProcessedIds = prefs.getStringList('processed_sync_message_ids');
      if (savedProcessedIds != null) {
        _processedMessageIds.addAll(savedProcessedIds);
      }
      final bgProcessedIds = prefs.getStringList('bg_processed_message_ids');
      if (bgProcessedIds != null) {
        _processedMessageIds.addAll(bgProcessedIds);
      }

      final savedHandledDirectives = prefs.getStringList('handled_directive_ids_v1');
      if (savedHandledDirectives != null) {
        _handledDirectiveIds.addAll(savedHandledDirectives);
      }
      // Pre-seed handled directive IDs with all current engine orders and completed history
      for (final o in _engine.activeOrders) {
        if (o.id.isNotEmpty) _handledDirectiveIds.add(o.id);
        if (o.order.id.isNotEmpty) _handledDirectiveIds.add(o.order.id);
        if (o.order.title.trim().isNotEmpty) {
          _handledDirectiveIds.add('title_${o.order.title.trim().toLowerCase()}');
        }
      }
      for (final h in _engine.stats.history) {
        if (h.id.isNotEmpty) _handledDirectiveIds.add(h.id);
        if (h.orderTitle.trim().isNotEmpty) {
          _handledDirectiveIds.add('title_${h.orderTitle.trim().toLowerCase()}');
        }
      }

      final savedPastCodes = prefs.getStringList('past_pairing_codes_v1');
      if (savedPastCodes != null) {
        _pastPairingCodes.addAll(savedPastCodes.map((c) => PartnerService.normalizeCode(c)));
      }
      if (_pairingCode.isNotEmpty) {
        _pastPairingCodes.add(PartnerService.normalizeCode(_pairingCode));
      }

      final rawRemoteActive = prefs.getStringList('director_remote_active_orders_v1');
      if (rawRemoteActive != null) {
        try {
          _remoteActiveOrders = rawRemoteActive
              .map((str) => ActiveOrder.fromJson(jsonDecode(str) as Map<String, dynamic>))
              .toList();
        } catch (_) {}
      }

      final rawRemoteReview = prefs.getStringList('director_remote_review_orders_v1');
      if (rawRemoteReview != null) {
        try {
          _remoteReviewOrders = rawRemoteReview
              .map((str) => ActiveOrder.fromJson(jsonDecode(str) as Map<String, dynamic>))
              .toList();
        } catch (_) {}
      }

      final savedConfirmed = prefs.getStringList('confirmed_player_order_ids_v1');
      if (savedConfirmed != null && savedConfirmed.isNotEmpty) {
        _confirmedOnPlayerOrderIds.addAll(savedConfirmed);
      }

      final savedConfirmedQuests = prefs.getStringList('confirmed_player_quest_ids_v1');
      if (savedConfirmedQuests != null && savedConfirmedQuests.isNotEmpty) {
        _confirmedOnPlayerQuestIds.addAll(savedConfirmedQuests);
      }

      final savedRecalledIds = prefs.getStringList('director_recalled_order_ids_v1');
      if (savedRecalledIds != null && savedRecalledIds.isNotEmpty) {
        _recalledOrderIds.addAll(savedRecalledIds);
      }
      final savedRecalledTitles = prefs.getStringList('director_recalled_order_titles_v1');
      if (savedRecalledTitles != null && savedRecalledTitles.isNotEmpty) {
        _recalledOrderTitles.addAll(savedRecalledTitles);
      }

      _autoConnect = savedAuto;
      _lastSyncTimestampMs = prefs.getInt('last_sync_timestamp_ms');

      // Drain and apply any directives or messages queued by the background isolate IMMEDIATELY
      // so active directives appear instantaneously on startup without multi-second delay.
      await processPendingBackgroundMessages();

      notifyListeners();

      // Start gentle periodic background drain timer (30s) while foreground app is active.
      // (Avoids running disk reloads every 3 seconds while user is typing or interacting).
      // The background isolate receives reliably — its notifications always
      // arrive — and queues what it cannot apply. Draining every 30s meant a
      // directive could sit queued for half a minute after its notification had
      // already fired, which looked exactly like the send having failed. The
      // drain is cheap and guarded against re-entry, so run it promptly.
      _bgDrainTimer?.cancel();
      _bgDrainTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        processPendingBackgroundMessages();
      });

      // Defer network connection and topic synchronization past the initial UI frame (1200ms)
      // if PIN is not required, so UI renders cleanly with zero dropped frames.
      // If PIN is required, network connection is deferred until PIN unlock.
      if (!deferNetwork) {
        Future.delayed(const Duration(milliseconds: 1200), () {
          startForegroundSync();
        });
      }
    } catch (e) {
      if (kDebugMode) print('Error initializing SyncService: $e');
    }
  }

  /// Connects cloud relay / inbox listener and triggers pollMissedMessages cleanly.
  /// Called once PIN is entered or when unthrottling foreground sync.
  void startForegroundSync() {
    if (_pairingCode.isNotEmpty) {
      if (_autoConnect && _pairingSecret.isNotEmpty && _role != ConnectionRole.none) {
        _startReconnectWatchdog();
        _performAutoConnect();
      } else {
        _ensureInboxListener();
      }
      pollMissedMessages();
      startHubTransport();
    }
  }

  /// Desktop's live channel to the Worker.
  ///
  /// Android receives over FCM; Windows and Linux have no implementation of it,
  /// so without this they depend on a shared public relay. Payloads arrive
  /// here in exactly the form the relay carries them, and go through the same
  /// decode path - the relay stays up alongside it until this is proven.
  void startHubTransport() {
    if (!WorkerSocketService.isSupported || _pairingCode.isEmpty) return;
    // Widget tests build the real service on a desktop host, where a genuine
    // connect attempt leaves a timer pending past the end of the test. The
    // transport's own tests drive it directly with a fake channel.
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    unawaited(_hub.start(
      topic: _getHashedTopic(_pairingCode),
      clientId: _deviceId,
      onPayload: _processIncomingRaw,
    ));
  }

  /// Called when app is brought back to the foreground from RAM / background on mobile / desktop
  void onAppResumed() {
    processPendingBackgroundMessages();
    _checkAndAutoReconnect();
    pollMissedMessages();
  }

  /// Removes exactly the entries this pass handled, leaving anything the
  /// background isolate appended while the drain was running still queued.
  /// Clearing the whole key instead would discard those orders outright.
  @visibleForTesting
  Future<void> consumeQueuedEntries(String key, List<String> handled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final current = prefs.getStringList(key) ?? const <String>[];
      final remaining = List<String>.from(current);
      for (final entry in handled) {
        remaining.remove(entry);
      }
      if (remaining.isEmpty) {
        await prefs.remove(key);
      } else {
        await prefs.setStringList(key, remaining);
      }
    } catch (e) {
      if (kDebugMode) print('Error consuming queued entries for $key: $e');
    }
  }

  /// Guards against the drain being entered twice (startup, resume, the 30s
  /// timer and the relay listener all call it) and mounting an order twice.
  bool _isDrainingPendingMessages = false;

  /// Ingests orders, chats, reviews, and pairings collected while the app was backgrounded
  Future<void> processPendingBackgroundMessages() async {
    if (_isDrainingPendingMessages) return;
    _isDrainingPendingMessages = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();

      // 1. Queued Directives / Orders
      final rawOrders = prefs.getStringList('pending_background_orders_v1');
      if (rawOrders != null && rawOrders.isNotEmpty) {
        for (final raw in rawOrders) {
          try {
            final data = jsonDecode(raw);
            if (data is! Map) continue;
            final rawOrder = data['order'];
            final Map<String, dynamic> orderData = (rawOrder is Map)
                ? Map<String, dynamic>.from(rawOrder)
                : <String, dynamic>{};
            if (orderData.isEmpty) continue;
            final order = OrderItem.fromJson(orderData);
            if (order.title.startsWith('Surprise Window') && order.description == 'Scheduled directive ready for execution.') {
              continue;
            }
            final senderCode = data['senderCode'] as String? ?? '';
            final senderName = data['senderName'] as String? ?? 'Director';
            final senderId = data['senderId'] as String? ?? '';
            final activeOrderId = data['activeOrderId'] as String?;
            final messageId = data['messageId'] as String?;

            if (messageId != null && messageId.isNotEmpty) {
              _processedMessageIds.add(messageId);
            }

            final isScheduled = data['isScheduled'] == true ||
                senderName == 'Scheduled Task' ||
                senderId == '__self__' ||
                senderName == 'Myself (Director)' ||
                data['assignedByDirector'] == false;

            final hasDeliveryId = activeOrderId != null && activeOrderId.isNotEmpty;
            final isAlreadyHandled = isDirectiveHandled(
              activeOrderId: activeOrderId,
              orderId: hasDeliveryId ? null : order.id,
              msgId: messageId,
              title: order.title,
              matchTitle: !hasDeliveryId,
            );

            final hasExplicitActiveId = activeOrderId != null && activeOrderId.isNotEmpty;
            final existingLiveOrder = _engine.activeOrders.cast<ActiveOrder?>().firstWhere(
              (o) {
                if (o == null) return false;
                final isLive = o.status == OrderStatus.active ||
                    o.status == OrderStatus.pending ||
                    o.status == OrderStatus.underReview;
                if (!isLive) return false;
                // When the sender named an active-order id, that id alone
                // decides identity. Two scheduled rules hand over the same
                // underlying task under different ids and both must mount;
                // matching on the shared template or title dropped one.
                if (hasExplicitActiveId) return o.id == activeOrderId;
                if (order.id.isNotEmpty && (o.id == order.id || o.order.id == order.id)) return true;
                return o.order.title.trim().toLowerCase() == order.title.trim().toLowerCase();
              },
              orElse: () => null,
            );

            final alreadyInHistory = hasDeliveryId
                ? _engine.stats.history.any((h) => h.id == activeOrderId)
                : _engine.stats.history.any((h) =>
                    h.orderTitle.trim().toLowerCase() == order.title.trim().toLowerCase());

            // A director rule aimed at "Myself (This Device)" is flagged
            // director-assigned, but the director and the player are the same
            // person - there is no one else to review it.
            final isDirectorAssigned =
                (data['assignedByDirector'] as bool? ?? (senderName != 'Self')) &&
                    !ActiveOrder.isSelfSender(senderId);
            DateTime? parsedAssignedAt;
            if (data['assignedAt'] is String) {
              parsedAssignedAt = DateTime.tryParse(data['assignedAt'] as String);
            }

            final shouldMount = isScheduled
                ? (existingLiveOrder == null)
                : (existingLiveOrder == null && !isAlreadyHandled && !alreadyInHistory);

            if (shouldMount) {
              final assigned = _engine.assignOrder(
                order,
                id: activeOrderId,
                assignedByDirector: isDirectorAssigned,
                assignedByPartnerCode: senderCode,
                assignedByPartnerId: senderId,
                assignedByPartnerName: senderName,
                assignedAt: parsedAssignedAt,
              );
              markDirectiveHandled(
                activeOrderId: assigned.id,
                orderId: hasDeliveryId ? null : order.id,
                msgId: messageId,
                title: hasDeliveryId ? null : order.title,
              );
              _incomingOrderController.add(assigned);
            } else {
              markDirectiveHandled(
                activeOrderId: existingLiveOrder?.id ?? activeOrderId,
                orderId: hasDeliveryId ? null : order.id,
                msgId: messageId,
                title: hasDeliveryId ? null : order.title,
              );
            }
          } catch (e) {
            if (kDebugMode) print('Error processing queued background order: $e');
          }
        }
        await consumeQueuedEntries('pending_background_orders_v1', rawOrders);
        broadcastPlayerState();
      }

      // 2. Queued Chat Messages
      final rawChats = prefs.getStringList('pending_background_chats_v1');
      if (rawChats != null && rawChats.isNotEmpty) {
        for (final raw in rawChats) {
          try {
            final data = jsonDecode(raw) as Map<String, dynamic>;
            final text = data['text'] as String? ?? '';
            final senderName = data['senderName'] as String? ?? 'Partner';
            final msgId = data['messageId'] as String? ?? '';
            final senderCode = data['senderCode'] as String? ?? '';
            final senderId = data['senderId'] as String? ?? '';

            PartnerContact? contact = (senderCode.isNotEmpty ? _partnerService?.findContactByCode(senderCode) : null) ??
                _partnerService?.findContactById(senderId);
            if (contact != null && !contact.isBlocked) {
              final incomingMsg = ChatMessage(
                id: msgId.isNotEmpty ? msgId : Uuid().v4(),
                partnerId: contact.id,
                senderId: senderId,
                senderName: senderName,
                text: text,
                timestamp: DateTime.now(),
                isOutgoing: false,
                isRead: false,
              );
              _chatService?.addMessage(incomingMsg);
              _partnerService?.incrementUnread(contact.id);
            }
          } catch (_) {}
        }
        await prefs.remove('pending_background_chats_v1');
      }

      // 3. Queued Reviews (Approvals / Rejections)
      final rawReviews = prefs.getStringList('pending_background_reviews_v1');
      if (rawReviews != null && rawReviews.isNotEmpty) {
        for (final raw in rawReviews) {
          try {
            final data = jsonDecode(raw) as Map<String, dynamic>;
            final approved = data['approved'] as bool? ?? false;
            final tokens = data['rewardTokens'] as int? ?? 0;
            final orderTitle = data['orderTitle'] as String? ?? 'Directive';
            if (approved && tokens > 0) {
              _engine.adjustTokens(tokens, 'Approved directive: $orderTitle');
            }
          } catch (_) {}
        }
        await prefs.remove('pending_background_reviews_v1');
      }

      // 4. Queued Pairing Requests
      final rawPairings = prefs.getStringList('pending_background_pairings_v1');
      if (rawPairings != null && rawPairings.isNotEmpty) {
        for (final raw in rawPairings) {
          try {
            // The background isolate already raised the notification.
            _receivePairingRequest(
              jsonDecode(raw) as Map<String, dynamic>,
              fallbackSenderId: '',
              timestamp: DateTime.now(),
              announce: false,
            );
          } catch (_) {}
        }
        await prefs.remove('pending_background_pairings_v1');
      }

      // 5. Queued Quests
      final rawQuests = prefs.getStringList('pending_background_quests_v1');
      if (rawQuests != null && rawQuests.isNotEmpty) {
        for (final raw in rawQuests) {
          try {
            final data = jsonDecode(raw);
            if (data is! Map) continue;
            final rawQuest = data['quest'];
            final Map<String, dynamic> questData = (rawQuest is Map)
                ? Map<String, dynamic>.from(rawQuest)
                : <String, dynamic>{};
            if (questData.isEmpty) continue;
            final quest = Quest.fromJson(questData);
            final senderCode = data['senderCode'] as String? ?? '';
            final senderName = data['senderName'] as String? ?? 'Director';

            _questService?.assignQuestFromDirector(
              quest,
              directorName: senderName,
              directorCode: senderCode,
            );
          } catch (e) {
            if (kDebugMode) print('Error processing queued background quest: $e');
          }
        }
        await prefs.remove('pending_background_quests_v1');
        broadcastPlayerState();
      }

      // 6. Anything Firebase delivered. These are raw encrypted payloads,
      //    identical to what the relay carries, so they go through the same
      //    decode-and-dispatch path rather than a parallel one.
      final rawPushed = prefs.getStringList('pending_background_push_v1');
      if (rawPushed != null && rawPushed.isNotEmpty) {
        for (final raw in rawPushed) {
          try {
            await _processIncomingRaw(raw);
          } catch (e) {
            if (kDebugMode) print('Error applying pushed message: $e');
          }
        }
        await consumeQueuedEntries('pending_background_push_v1', rawPushed);
        notifyListeners();
      }

      // 7. Whole messages the background isolate could not apply itself.
      //    Drained last so a recall lands after the directive it recalls.
      final rawMessages = prefs.getStringList('pending_background_messages_v1');
      if (rawMessages != null && rawMessages.isNotEmpty) {
        for (final raw in rawMessages) {
          try {
            final msg = SyncMessage.fromJson(
                Map<String, dynamic>.from(jsonDecode(raw) as Map));
            // The background isolate marked this id processed the moment it
            // arrived; leaving that in place would make the real handler skip it.
            _processedMessageIds.remove(msg.id);
            _replayingQueued = true;
            try {
              await _handleSyncMessage(msg);
            } finally {
              _replayingQueued = false;
            }
          } catch (e) {
            if (kDebugMode) print('Error applying handed-over background message: $e');
          }
        }
        await consumeQueuedEntries('pending_background_messages_v1', rawMessages);
        notifyListeners();
      }
    } catch (e) {
      if (kDebugMode) print('Error processing pending background messages: $e');
    } finally {
      _isDrainingPendingMessages = false;
    }
  }

  void _saveProcessedMessageIds() {
    _saveProcessedIdsTimer?.cancel();
    _saveProcessedIdsTimer = Timer(const Duration(milliseconds: 500), () {
      _saveProcessedMessageIdsNow();
    });
  }

  void _saveProcessedMessageIdsNow() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('processed_sync_message_ids_v2', _processedMessageIds.toList());
      await prefs.setStringList('processed_sync_message_ids', _processedMessageIds.toList());
      await prefs.setStringList('bg_processed_message_ids', _processedMessageIds.toList());
    } catch (_) {}
  }

  void _saveHandledDirectiveIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('handled_directive_ids_v1', _handledDirectiveIds.toList());
    } catch (_) {}
  }

  /// Whether this directive has already been dealt with.
  ///
  /// [matchTitle] exists because a title is not an identity. Tasks are meant to
  /// recur: "Drink Water" completed yesterday must be dispatchable again today.
  /// Treating the title as identity meant a directive could be delivered once
  /// ever, and every later send was refused while the notification still fired.
  /// Callers holding a real delivery id should leave it off.
  bool isDirectiveHandled({
    String? activeOrderId,
    String? orderId,
    String? msgId,
    String? title,
    bool matchTitle = true,
  }) {
    if (activeOrderId != null && activeOrderId.isNotEmpty && _handledDirectiveIds.contains(activeOrderId)) {
      return true;
    }
    if (orderId != null && orderId.isNotEmpty && _handledDirectiveIds.contains(orderId)) {
      return true;
    }
    if (msgId != null && msgId.isNotEmpty && _handledDirectiveIds.contains(msgId)) {
      return true;
    }
    if (matchTitle && title != null && title.trim().isNotEmpty) {
      final cleanTitle = 'title_${title.trim().toLowerCase()}';
      if (_handledDirectiveIds.contains(cleanTitle)) {
        return true;
      }
    }
    return false;
  }

  void markDirectiveHandled({String? activeOrderId, String? orderId, String? msgId, String? title}) {
    bool changed = false;
    if (activeOrderId != null && activeOrderId.isNotEmpty && !_handledDirectiveIds.contains(activeOrderId)) {
      _handledDirectiveIds.add(activeOrderId);
      changed = true;
    }
    if (orderId != null && orderId.isNotEmpty && !_handledDirectiveIds.contains(orderId)) {
      _handledDirectiveIds.add(orderId);
      changed = true;
    }
    if (msgId != null && msgId.isNotEmpty && !_handledDirectiveIds.contains(msgId)) {
      _handledDirectiveIds.add(msgId);
      changed = true;
    }
    if (title != null && title.trim().isNotEmpty) {
      final cleanTitle = 'title_${title.trim().toLowerCase()}';
      if (!_handledDirectiveIds.contains(cleanTitle)) {
        _handledDirectiveIds.add(cleanTitle);
        changed = true;
      }
    }
    if (changed) {
      if (_handledDirectiveIds.length > 500) {
        _handledDirectiveIds.remove(_handledDirectiveIds.first);
      }
      _saveHandledDirectiveIds();
    }
  }

  void _ensureInboxListener() {
    if (_pairingCode.isEmpty) return;
    if (_status == ConnectionStatus.connected && (_cloudSocket != null || _cloudSubscription != null)) {
      return; // Already actively connected and listening
    }
    if (_status == ConnectionStatus.connecting) return;
    connectViaCloudRelay(
      asRole: _role,
      code: _pairingCode,
      password: _pairingSecret,
      isAuto: true,
    );
  }

  void _startReconnectWatchdog() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _checkAndAutoReconnect();
    });
  }

  void _checkAndAutoReconnect() {
    if (_status == ConnectionStatus.disconnected && _pairingCode.isNotEmpty) {
      _ensureInboxListener();
    }
  }

  Future<void> _performAutoConnect() async {
    if (_status == ConnectionStatus.connecting || _status == ConnectionStatus.connected) return;

    if (_transport == ConnectionTransport.cloudRelay) {
      await connectViaCloudRelay(
        asRole: _role,
        code: _pairingCode,
        password: _pairingSecret,
        isAuto: true,
      );
    } else if (_transport == ConnectionTransport.localWifi && _role == ConnectionRole.player) {
      await startPlayerHost(port: _port, isAuto: true);
    } else if (_transport == ConnectionTransport.directIp && _connectedPeerIp != null && _role == ConnectionRole.director) {
      await connectAsDirector(_connectedPeerIp!, port: _port, isAuto: true);
    }
  }

  Future<void> _savePairingSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pairing_device_id', _deviceId);
      await prefs.setBool('pairing_auto_connect', _autoConnect);
      await prefs.setString('pairing_code', _pairingCode);
      await prefs.setString('pairing_secret', _pairingSecret);
      await prefs.setString('pairing_nickname', _nickname);
      await prefs.setString('pairing_role', _role.name);
      await prefs.setString('pairing_transport', _transport.name);
      await prefs.setString('pairing_custom_relay', _customRelayHost);
      await prefs.setInt('pairing_port', _port);
      if (_connectedPeerIp != null) {
        await prefs.setString('pairing_host_ip', _connectedPeerIp!);
      }
    } catch (_) {}
  }

  ConnectionRole get role => _role;
  ConnectionStatus get status => _status;
  ConnectionTransport get transport => _transport;
  String get statusMessage => _statusMessage;
  bool get autoConnect => _autoConnect;
  String get deviceId => _deviceId;
  String get pairingCode => _pairingCode;
  String get pairingSecret => _pairingSecret;
  String get nickname => _nickname;
  String? get connectedPeerIp => _connectedPeerIp;
  String get customRelayHost => _customRelayHost;
  int get port => _port;

  List<ActiveOrder> get remoteActiveOrders => _remoteActiveOrders;
  List<ActiveOrder> get remoteReviewOrders => _remoteReviewOrders;
  /// The selected player's figures when they have reported, otherwise the most
  /// recent report from anyone.
  List<ActiveRedemption> get remotePendingRedemptions =>
      _remoteRedemptionsByCode[_selectedPlayerCode()] ?? _remotePendingRedemptions;
  int get remoteTokens => _remoteTokensByCode[_selectedPlayerCode()] ?? _remoteTokens;
  int get remoteStreak => _remoteStreakByCode[_selectedPlayerCode()] ?? _remoteStreak;

  String _selectedPlayerCode() {
    final active = _partnerService?.activePartner;
    if (active == null || active.isSelf) return '';
    return PartnerService.normalizeCode(active.pairingCode);
  }

  // -------------------------------------------------------------------------
  // Recipient resolution. Every directed send goes to exactly one resolved
  // contact or to nobody. The fallbacks this replaces - "the first contact",
  // "every player", "every director" - are how directives, recalls, proofs and
  // approvals reached people they were never meant for.
  // -------------------------------------------------------------------------

  /// Code first: on the side that sent a pairing request, a contact's id is a
  /// random local id that never matches the other device's id, so id-only
  /// lookups quietly failed and fell through to a guess.
  PartnerContact? _contactFor({String? code, String? id}) {
    final ps = _partnerService;
    if (ps == null) return null;
    if (code != null && code.isNotEmpty) {
      final byCode = ps.findContactByCode(code);
      if (byCode != null) return byCode;
    }
    if (id != null && id.isNotEmpty) return ps.findContactById(id);
    return null;
  }

  Future<bool> _sendToContact(PartnerContact? c, SyncMessage msg) async {
    if (c == null || c.isSelf || c.pairingCode.isEmpty) return false;
    return sendDirectToTopic(
      c.pairingCode,
      c.pairingSecret,
      msg,
      relayHost: c.customRelayHost.isNotEmpty ? c.customRelayHost : _customRelayHost,
    );
  }

  /// Pairing code of the player holding a director-side order, or '' when it
  /// cannot be known. On the director's own dispatch copy `assignedByPartner*`
  /// names the player; on the player's copy (which replaces it at every state
  /// sync) it names this director - hence [ActiveOrder.heldByCode].
  String _holderCodeOf(ActiveOrder o) {
    final held = PartnerService.normalizeCode(o.heldByCode ?? '');
    if (held.isNotEmpty) return held;
    final assigned = PartnerService.normalizeCode(o.assignedByPartnerCode ?? '');
    if (assigned.isNotEmpty && assigned != PartnerService.normalizeCode(_pairingCode)) {
      return assigned;
    }
    return '';
  }

  PartnerContact? _holderOf(ActiveOrder o) {
    final code = _holderCodeOf(o);
    if (code.isNotEmpty) return _contactFor(code: code);
    return null;
  }

  /// With exactly one player contact, an order whose holder was never recorded
  /// can only be theirs. With more, there is no safe guess.
  List<PartnerContact> _players() =>
      _partnerService?.unblockedContacts
          .where((c) => c.role == PartnerRole.submissive && !c.isSelf && c.pairingCode.isNotEmpty)
          .toList() ??
      const <PartnerContact>[];

  PartnerContact? _onlyPlayer() {
    final players = _players();
    return players.length == 1 ? players.first : null;
  }

  /// Whether [o] belongs to the player with [code]. An order of unknown holder
  /// only counts when that player is the sole player contact.
  bool _isHeldBy(ActiveOrder o, String code) {
    final clean = PartnerService.normalizeCode(code);
    if (clean.isEmpty) return false;
    final holder = _holderCodeOf(o);
    if (holder.isNotEmpty) return holder == clean;
    final only = _onlyPlayer();
    return only != null && PartnerService.normalizeCode(only.pairingCode) == clean;
  }
  Set<String> get confirmedOnPlayerOrderIds => Set.unmodifiable(_confirmedOnPlayerOrderIds);
  Set<String> get confirmedOnPlayerQuestIds => Set.unmodifiable(_confirmedOnPlayerQuestIds);

  /// Keyed on the dispatch id alone. The template id and title are shared by
  /// every copy of a task, so one player confirming "Plank" made another
  /// player's undelivered "Plank" look confirmed, and never re-sent.
  bool isOrderConfirmedOnPlayer(ActiveOrder order) =>
      _confirmedOnPlayerOrderIds.contains(order.id);

  bool isQuestConfirmedOnPlayer(String questId, [String? questTitle]) {
    if (_confirmedOnPlayerQuestIds.contains(questId)) return true;
    if (questTitle != null && questTitle.isNotEmpty && _confirmedOnPlayerQuestIds.contains(questTitle.trim().toLowerCase())) {
      return true;
    }
    return false;
  }

  Future<void> _saveConfirmedOrders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('confirmed_player_order_ids_v1', _confirmedOnPlayerOrderIds.toList());
    } catch (_) {}
  }

  Future<void> _saveConfirmedQuests() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('confirmed_player_quest_ids_v1', _confirmedOnPlayerQuestIds.toList());
    } catch (_) {}
  }

  /// Keyed on the dispatch id alone. Matching the template id or title meant
  /// recalling "Plank" from one player tombstoned every player's "Plank", and
  /// the next state sync from any of them sent them a recall for it.
  bool isOrderRecalled(ActiveOrder order) => _recalledOrderIds.contains(order.id);

  Future<void> _saveRecalledOrders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('director_recalled_order_ids_v1', _recalledOrderIds.toList());
      await prefs.setStringList('director_recalled_order_titles_v1', _recalledOrderTitles.toList());
    } catch (_) {}
  }

  Future<void> _saveDirectorDispatchedOrders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        'director_remote_active_orders_v1',
        _remoteActiveOrders.map((o) => jsonEncode(o.toJson())).toList(),
      );
      await prefs.setStringList(
        'director_remote_review_orders_v1',
        _remoteReviewOrders.map((o) => jsonEncode(o.toJson())).toList(),
      );
    } catch (_) {}
  }

  void clearRemoteActiveOrder(String activeOrderId, {String? orderId, String? orderTitle, bool notifyRemote = true}) {
    // By id. Matching the template or title also removed other players'
    // copies of the same task. A caller that only has the name still gets a
    // match, but only where it cannot reach someone else's copy.
    var targets = _remoteActiveOrders.where((o) => o.id == activeOrderId).toList();
    if (targets.isEmpty) {
      final byName = _remoteActiveOrders.where((o) =>
          (orderId != null && orderId.isNotEmpty && o.order.id == orderId) ||
          (orderTitle != null &&
              orderTitle.isNotEmpty &&
              o.order.title.trim().toLowerCase() == orderTitle.trim().toLowerCase())).toList();
      final holders = byName.map(_holderCodeOf).toSet();
      if (byName.isNotEmpty &&
          ((holders.length == 1 && !holders.contains('')) || _players().length <= 1)) {
        targets = byName;
      }
    }
    final holder = targets.isNotEmpty ? _holderOf(targets.first) : null;
    _remoteActiveOrders.removeWhere((o) => targets.any((t) => identical(t, o)));

    _confirmedOnPlayerOrderIds.remove(activeOrderId);
    if (orderId != null && orderId.isNotEmpty) _confirmedOnPlayerOrderIds.remove(orderId);
    if (orderTitle != null && orderTitle.isNotEmpty) _confirmedOnPlayerOrderIds.remove(orderTitle.trim().toLowerCase());
    _saveConfirmedOrders();

    // Record in tombstone ledger so incoming state broadcasts from player do not resurrect this order
    if (activeOrderId.isNotEmpty) _recalledOrderIds.add(activeOrderId);
    if (orderId != null && orderId.isNotEmpty) _recalledOrderIds.add(orderId);
    if (orderTitle != null && orderTitle.trim().isNotEmpty) {
      _recalledOrderTitles.add(orderTitle.trim().toLowerCase());
    }
    _saveRecalledOrders();

    // Also remove from local engine active orders - this dispatch only. Title
    // matching removed the director's own tasks of the same name.
    _engine.removeActiveOrder(activeOrderId);
    _saveDirectorDispatchedOrders();
    notifyListeners();

    if (notifyRemote) {
      // Send recall message to player so their device also cleans up
      final title = orderTitle ?? 'Directive';
      final targetOrderId = orderId ?? '';
      final myDisplayName = _nickname.isNotEmpty
          ? _nickname
          : (_role == ConnectionRole.director ? 'Director' : 'Dominant');
      final msg = SyncMessage(
        id: const Uuid().v4(),
        type: SyncMessageType.orderStatusUpdate,
        senderId: _deviceId,
        payload: {
          'activeOrderId': activeOrderId,
          'orderId': targetOrderId,
          'orderTitle': title,
          'status': 'recalled',
          'senderCode': _pairingCode,
          'senderId': _deviceId,
          'senderName': myDisplayName,
        },
      );
      // To the player holding it. This used to go to every player contact,
      // and each removed any task sharing the title.
      _sendToContact(holder ?? _onlyPlayer(), msg);
      sendToLocalSocketOnly(msg);
    }
  }

  void recallDispatchedOrder(String activeOrderId, {String? orderId, String? orderTitle, String? partnerCode}) {
    final idx = _remoteActiveOrders.indexWhere((o) => o.id == activeOrderId);

    final active = idx != -1 ? _remoteActiveOrders[idx] : null;
    final title = active?.order.title ?? orderTitle ?? 'Directive';
    final targetOrderId = active?.order.id ?? orderId ?? '';
    final code = active?.assignedByPartnerCode ?? partnerCode;
    final partnerId = active?.assignedByPartnerId;

    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Dominant');

    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.orderStatusUpdate,
      senderId: _deviceId,
      payload: {
        'activeOrderId': activeOrderId,
        'orderId': targetOrderId,
        'orderTitle': title,
        'status': 'recalled',
        'senderCode': _pairingCode,
        'senderId': _deviceId,
        'senderName': myDisplayName,
      },
    );

    // Only the player holding it. This used to go to the selected partner and
    // every player contact too, and each of them removed any task with the
    // same title - including ones other directors, or they themselves, had set.
    final holder = (active != null ? _holderOf(active) : null) ??
        _contactFor(
          code: (code != null &&
                  PartnerService.normalizeCode(code) != PartnerService.normalizeCode(_pairingCode))
              ? code
              : null,
          id: partnerId,
        ) ??
        _onlyPlayer();
    _sendToContact(holder, msg);
    sendToLocalSocketOnly(msg);

    // Deep clean locally from both sync and engine, and record tombstone (notifyRemote: false since already broadcast above)
    clearRemoteActiveOrder(activeOrderId, orderId: targetOrderId, orderTitle: title, notifyRemote: false);
  }

  /// Notifies the Director and dominant contacts that the player has emergency-cleared a directive
  Future<void> notifyDirectiveEmergencyCleared(ActiveOrder activeOrder) async {
    // 1. Un-mark from local handled ledger so if Director intentionally re-sends, it can be assigned again
    _handledDirectiveIds.remove(activeOrder.id);
    if (activeOrder.order.id.isNotEmpty) _handledDirectiveIds.remove(activeOrder.order.id);
    _handledDirectiveIds.remove('title_${activeOrder.order.title.trim().toLowerCase()}');
    _saveHandledDirectiveIds();

    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Submissive');

    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.orderStatusUpdate,
      senderId: _deviceId,
      payload: {
        'activeOrderId': activeOrder.id,
        'orderId': activeOrder.order.id,
        'orderTitle': activeOrder.order.title,
        'status': 'emergencyCleared',
        'reason': 'Emergency Cleared by $myDisplayName',
        'senderCode': _pairingCode,
        'senderId': _deviceId,
        'senderName': myDisplayName,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
    );

    // Send direct to assigned partner code
    final code = activeOrder.assignedByPartnerCode;
    final partnerId = activeOrder.assignedByPartnerId;
    if (code != null && code.isNotEmpty) {
      final partner = _partnerService?.findContactByCode(code) ??
          _partnerService?.findContactById(partnerId ?? '');
      sendDirectToTopic(
        code,
        partner?.pairingSecret ?? _pairingSecret,
        msg,
        relayHost: partner != null && partner.customRelayHost.isNotEmpty ? partner.customRelayHost : _customRelayHost,
      );
    }

    // Only the director who assigned it. Every other director used to be told
    // as well, and marked any of their own tasks with that title as cleared.

    // Send via active local socket if connected
    sendToLocalSocketOnly(msg);

    // Broadcast updated state
    broadcastPlayerState();
    notifyListeners();
  }

  /// Tells the director who assigned [activeOrder] that it was forfeited.
  ///
  /// The dashboard used to publish this undirected on the player's own topic,
  /// which every contact subscribes to: every director was told, and each
  /// marked any task of theirs with the same title as failed.
  Future<void> notifyOrderFailed(ActiveOrder activeOrder, {required String reason}) async {
    if (!activeOrder.assignedByDirector) return;
    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.orderStatusUpdate,
      senderId: _deviceId,
      payload: {
        'activeOrderId': activeOrder.id,
        'status': 'failed',
        'orderTitle': activeOrder.order.title,
        'reason': reason,
        'senderName': _nickname.isNotEmpty ? _nickname : 'Player',
        'senderCode': _pairingCode,
      },
    );
    final director = _contactFor(
        code: activeOrder.assignedByPartnerCode, id: activeOrder.assignedByPartnerId);
    if (director != null) {
      await _sendToContact(director, msg);
    } else {
      // Not a contact (removed since, say): the code the order recorded.
      final code = activeOrder.assignedByPartnerCode ?? '';
      if (code.isNotEmpty &&
          PartnerService.normalizeCode(code) != PartnerService.normalizeCode(_pairingCode)) {
        await sendDirectToTopic(code, _pairingSecret, msg, relayHost: _customRelayHost);
      }
    }
    sendToLocalSocketOnly(msg);
  }

  void clearAllFailedRemoteOrders() {
    for (final o in _remoteActiveOrders.where((o) => o.status == OrderStatus.failed || o.status == OrderStatus.emergencyCleared)) {
      _confirmedOnPlayerOrderIds.remove(o.id);
      if (o.order.id.isNotEmpty) _confirmedOnPlayerOrderIds.remove(o.order.id);
      _confirmedOnPlayerOrderIds.remove(o.order.title.trim().toLowerCase());
    }
    _saveConfirmedOrders();

    _remoteActiveOrders.removeWhere((o) => o.status == OrderStatus.failed || o.status == OrderStatus.emergencyCleared);
    final failedEngineIds = _engine.activeOrders.where((o) => o.status == OrderStatus.failed || o.status == OrderStatus.emergencyCleared).map((o) => o.id).toList();
    for (final id in failedEngineIds) {
      _engine.removeActiveOrder(id);
    }
    _saveDirectorDispatchedOrders();
    notifyListeners();
  }

  void clearAllRemoteOrders() {
    for (final o in _remoteActiveOrders) {
      _recalledOrderIds.add(o.id);
      if (o.order.id.isNotEmpty) _recalledOrderIds.add(o.order.id);
      if (o.order.title.trim().isNotEmpty) {
        _recalledOrderTitles.add(o.order.title.trim().toLowerCase());
      }
    }
    _saveRecalledOrders();

    _remoteActiveOrders.clear();
    _confirmedOnPlayerOrderIds.clear();
    _saveConfirmedOrders();

    final allEngineIds = _engine.activeOrders.map((o) => o.id).toList();
    for (final id in allEngineIds) {
      _engine.removeActiveOrder(id);
    }
    _saveDirectorDispatchedOrders();
    notifyListeners();
  }

  void clearRemoteReviewOrder(String activeOrderId, {String? orderId, String? orderTitle}) {
    _remoteReviewOrders.removeWhere((o) =>
        o.id == activeOrderId ||
        (orderId != null && orderId.isNotEmpty && o.order.id == orderId) ||
        (orderTitle != null && orderTitle.isNotEmpty && o.order.title.trim().toLowerCase() == orderTitle.trim().toLowerCase()));
    final matchingUnderReview = _engine.underReviewOrders.where((o) =>
        o.id == activeOrderId ||
        (orderId != null && o.order.id == orderId) ||
        (orderTitle != null && o.order.title.trim().toLowerCase() == orderTitle.trim().toLowerCase())).map((o) => o.id).toList();
    for (final id in matchingUnderReview) {
      _engine.removeActiveOrder(id);
    }
    _saveDirectorDispatchedOrders();
    notifyListeners();
  }

  void clearAllRemoteReviews() {
    _remoteReviewOrders.clear();
    final matchingUnderReview = _engine.underReviewOrders.map((o) => o.id).toList();
    for (final id in matchingUnderReview) {
      _engine.removeActiveOrder(id);
    }
    _saveDirectorDispatchedOrders();
    notifyListeners();
  }

  /// Complete Directive Queue Purge (safe reset for stuck state)
  void purgeAllDirectivesAndReviews() {
    _remoteActiveOrders.clear();
    _remoteReviewOrders.clear();
    _recalledOrderIds.clear();
    _recalledOrderTitles.clear();
    _saveRecalledOrders();
    final allIds = _engine.activeOrders.map((o) => o.id).toList();
    for (final id in allIds) {
      _engine.removeActiveOrder(id);
    }
    _saveDirectorDispatchedOrders();
    notifyListeners();
  }

  static String generateRandomId(int length) {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rand = Random();
    return List.generate(length, (index) => chars[rand.nextInt(chars.length)]).join();
  }

  static String generateRandomCode([int length = 8]) {
    const chars = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
    final rand = Random.secure();
    final p1 = List.generate(4, (_) => chars[rand.nextInt(chars.length)]).join();
    final p2 = List.generate(4, (_) => chars[rand.nextInt(chars.length)]).join();
    return '$p1-$p2';
  }

  static String generateRandomSecret([int length = 10]) {
    const chars = '23456789abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ';
    final rand = Random.secure();
    return List.generate(length, (_) => chars[rand.nextInt(chars.length)]).join();
  }

  /// Regenerates the user's connection identity (pairing code & secret) and
  /// tells every contact the new code, so their friend lists follow it
  /// without breaking connectivity. The new secret is not sent anywhere.
  Future<void> regeneratePersonalIdentity({bool broadcastMigration = true}) async {
    final newCode = generateRandomCode();
    final newSecret = generateRandomSecret();
    await updatePersonalIdentity(
      newCode: newCode,
      newSecret: newSecret,
      broadcastMigration: broadcastMigration,
    );
  }

  /// Updates personal identity (pairing code and/or secret), and tells
  /// contacts when the code changes.
  ///
  /// Only the code goes out. The personal secret is the key for devices
  /// linked by typing this code and password in by hand. Partners paired
  /// through a pairing request each share their own key with this device and
  /// never need it. Sending it to every contact used to hand each of them a
  /// key that also opened the others' traffic, and a new password encrypted
  /// under the old one is no use if the old one is why it was changed.
  Future<void> updatePersonalIdentity({
    String? newCode,
    String? newSecret,
    String? newNickname,
    bool broadcastMigration = true,
  }) async {
    final oldCode = _pairingCode;
    final oldSecret = _pairingSecret;
    final cleanNewCode = (newCode != null && newCode.trim().isNotEmpty)
        ? newCode.trim().toUpperCase()
        : _pairingCode;
    final cleanNewSecret = (newSecret != null && newSecret.trim().isNotEmpty)
        ? newSecret.trim()
        : _pairingSecret;

    if (newNickname != null && newNickname.trim().isNotEmpty) {
      _nickname = newNickname.trim();
    }

    if (broadcastMigration && oldCode.isNotEmpty && cleanNewCode != oldCode) {
      // Each copy proves it came from someone holding the key that copy is
      // encrypted with. Without that, any other contact - who can also
      // produce messages this device will decrypt - could claim to be this
      // one and point its friends at a code of their choosing.
      SyncMessage migrationFor(String secret) => SyncMessage(
            type: SyncMessageType.identityMigrated,
            senderId: _deviceId,
            payload: {
              'deviceId': _deviceId,
              'oldPairingCode': oldCode,
              'newPairingCode': cleanNewCode,
              'nickname': _nickname,
              'timestamp': DateTime.now().millisecondsSinceEpoch,
              'proof': identityMigrationProof(secret, _deviceId, oldCode, cleanNewCode),
            },
          );

      // 1. Dispatch directly to each unblocked friend/contact
      if (_partnerService != null) {
        for (final contact in _partnerService!.unblockedContacts) {
          if (contact.pairingCode.isNotEmpty && contact.pairingSecret.isNotEmpty) {
            try {
              await sendDirectToTopic(
                contact.pairingCode,
                contact.pairingSecret,
                migrationFor(contact.pairingSecret),
                relayHost: contact.customRelayHost,
              );
            } catch (_) {}
          }
        }
      }

      // 2. Publish tombstone redirection beacon to the old personal channel,
      //    for devices linked with the old code and password.
      if (oldSecret.isNotEmpty) {
        try {
          await sendDirectToTopic(
            oldCode,
            oldSecret,
            migrationFor(oldSecret),
            relayHost: _customRelayHost,
          );
        } catch (_) {}
      }
    }

    // 3. Commit new credentials
    if (oldCode.isNotEmpty) {
      _pastPairingCodes.add(PartnerService.normalizeCode(oldCode));
    }
    _pastPairingCodes.add(PartnerService.normalizeCode(cleanNewCode));
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('past_pairing_codes_v1', _pastPairingCodes.toList());
    } catch (_) {}

    _pairingCode = cleanNewCode;
    _pairingSecret = cleanNewSecret;
    await _savePairingSettings();

    // 4. Resubscribe topics
    await resubscribeAllTopics();
    notifyListeners();
  }

  /// Re-evaluates all topic subscriptions and reconnects the WebSocket with updated partner channels
  Future<void> resubscribeAllTopics() async {
    if (_pairingCode.isEmpty) return;
    // Our own topic may have changed (identity migration); the hub follows it.
    startHubTransport();
    if (_transport == ConnectionTransport.cloudRelay && _cloudSocket != null) {
      try {
        final topics = <String>{_getHashedTopic(_pairingCode)};
        if (_partnerService != null) {
          for (final c in _partnerService!.contacts) {
            if (c.pairingCode.isNotEmpty) {
              topics.add(_getHashedTopic(c.pairingCode));
            }
          }
        }
        final combinedTopics = topics.join(',');
        final sinceParam = getDynamicSinceParam();
        final wsUrl = 'wss://$_customRelayHost/$combinedTopics/ws?since=$sinceParam';

        await _cloudSubscription?.cancel();
        _cloudSubscription = null;
        try {
          await _cloudSocket?.close();
        } catch (_) {}
        _cloudSocket = null;

        final socket = await WebSocket.connect(wsUrl).timeout(const Duration(seconds: 8));
        _cloudSocket = socket;
        _cloudSubscription = _cloudSocket!.listen(
          (data) async {
            try {
              final parsed = jsonDecode(data.toString());
              if (parsed is Map && parsed['event'] == 'message') {
                if (parsed['attachment'] is Map && parsed['attachment']['url'] != null) {
                  final fileUrl = parsed['attachment']['url'] as String;
                  final req = await _httpClient.getUrl(Uri.parse(fileUrl));
                  final res = await req.close();
                  final raw = await utf8.decodeStream(res);
                  _processIncomingRaw(raw);
                  return;
                }
                final raw = parsed['message'] as String?;
                if (raw != null) {
                  _processIncomingRaw(raw);
                }
              }
            } catch (e) {
              if (kDebugMode) print('Error parsing incoming relay message: $e');
            }
          },
          onError: (err) {
            if (kDebugMode) print('Cloud relay socket error: $err');
          },
          onDone: () {
            if (_status == ConnectionStatus.connected) {
              _startReconnectWatchdog();
            }
          },
        );
      } catch (e) {
        if (kDebugMode) print('Error resubscribing relay websocket: $e');
      }
    }
    await pollMissedMessages();
  }

  void setNickname(String name) {
    _nickname = name.trim();
    _savePairingSettings();
    notifyListeners();
  }

  void setPairingCode(String code) {
    _pairingCode = code.trim().toUpperCase();
    _savePairingSettings();
    resubscribeAllTopics();
    notifyListeners();
  }

  void setPairingSecret(String secret) {
    _pairingSecret = secret.trim();
    _savePairingSettings();
    notifyListeners();
  }

  void setCustomRelay(String host) {
    _customRelayHost = host.trim().isNotEmpty ? host.trim() : 'ntfy.envs.net';
    _savePairingSettings();
    resubscribeAllTopics();
    notifyListeners();
  }

  static String getHashedTopic(String code) {
    final bytes = utf8.encode('orders_relay_channel_v1_${code.trim().toUpperCase()}');
    final digest = sha256.convert(bytes);
    return 'orders_relay_${digest.toString().substring(0, 24)}';
  }

  String _getHashedTopic(String code) => getHashedTopic(code);

  /// 1. Connect via Global Encrypted Cloud Relay (Zero Configuration / HTTPS / WSS Port 443)
  Future<bool> connectViaCloudRelay({
    required ConnectionRole asRole,
    required String code,
    required String password,
    bool isAuto = false,
  }) async {
    if (_isConnecting) return false;
    _isConnecting = true;

    // Always cleanly cancel and tear down any existing subscription/socket
    await _cloudSubscription?.cancel();
    _cloudSubscription = null;
    await _cloudSocket?.close();
    _cloudSocket = null;

    if (!isAuto) await disconnect(explicit: false);

    _role = asRole;
    _transport = ConnectionTransport.cloudRelay;
    if (!isAuto || _pairingCode.isEmpty) {
      if (code.trim().isNotEmpty) _pairingCode = code.trim().toUpperCase();
      if (password.trim().isNotEmpty) _pairingSecret = password.trim();
    }
    _autoConnect = true;
    _status = ConnectionStatus.connecting;
    _statusMessage = 'Connecting to Global Cloud Relay (Port 443)...';
    _savePairingSettings();
    _startReconnectWatchdog();
    notifyListeners();

    try {
      final topics = <String>{_getHashedTopic(_pairingCode)};
      if (_partnerService != null) {
        for (final c in _partnerService!.contacts) {
          if (c.pairingCode.isNotEmpty) {
            topics.add(_getHashedTopic(c.pairingCode));
          }
        }
      }
      final combinedTopics = topics.join(',');
      final sinceParam = getDynamicSinceParam();
      final wsUrl = 'wss://$_customRelayHost/$combinedTopics/ws?since=$sinceParam';

      final socket = await WebSocket.connect(wsUrl).timeout(const Duration(seconds: 8));
      _cloudSocket = socket;
      _status = ConnectionStatus.connected;
      _statusMessage = 'Connected via Global Cloud Link (E2EE)';
      updateLastSyncTimestamp();
      notifyListeners();

      _cloudSubscription = _cloudSocket!.listen(
        (data) async {
          try {
            final parsed = jsonDecode(data.toString());
            if (parsed is Map && parsed['event'] == 'message') {
              final ntfyId = parsed['id'] as String?;
              if (ntfyId != null && ntfyId.isNotEmpty) {
                if (_processedNtfyIds.contains(ntfyId)) return;
                _processedNtfyIds.add(ntfyId);
                if (_processedNtfyIds.length > 500) {
                  _processedNtfyIds.remove(_processedNtfyIds.first);
                }
              }
              updateLastSyncTimestamp();

              if (parsed['attachment'] is Map && parsed['attachment']['url'] != null) {
                final fileUrl = parsed['attachment']['url'] as String;
                final req = await _httpClient.getUrl(Uri.parse(fileUrl));
                final res = await req.close();
                final raw = await utf8.decodeStream(res);
                _processIncomingRaw(raw);
                return;
              }
              final raw = parsed['message'] as String?;
              if (raw != null) {
                _processIncomingRaw(raw);
              }
            }
          } catch (e) {
            if (kDebugMode) print('Cloud frame parse error: $e');
          }
        },
        onDone: () {
          _status = ConnectionStatus.disconnected;
          _statusMessage = 'Relay disconnected (Reconnecting...)';
          _cloudSocket = null;
          _cloudSubscription = null;
          notifyListeners();
        },
        onError: (err) {
          _status = ConnectionStatus.disconnected;
          _statusMessage = 'Relay connection error (Reconnecting...)';
          _cloudSocket = null;
          _cloudSubscription = null;
          notifyListeners();
        },
      );

      // Periodic heartbeat & presence refresh
      _heartbeatTimer?.cancel();
      _heartbeatTimer = Timer.periodic(const Duration(seconds: 90), (_) {
        if (_status == ConnectionStatus.connected) {
          if (_role == ConnectionRole.player) {
            broadcastPlayerState();
          } else {
            sendMessage(SyncMessage(type: SyncMessageType.ping, senderId: _deviceId));
          }
        }
      });

      // Initial state synchronization handshake
      if (_role == ConnectionRole.director) {
        requestStateFromPlayer();
      } else {
        broadcastPlayerState();
      }

      return true;
    } catch (e) {
      if (kDebugMode) print('WebSocket failed ($e), attempting HTTPS SSE fallback...');
      try {
        final topic = _getHashedTopic(_pairingCode);
        final sinceParam = getDynamicSinceParam();
        final url = Uri.parse('https://$_customRelayHost/$topic/sse?since=$sinceParam');
        final req = await _httpClient.getUrl(url).timeout(const Duration(seconds: 8));
        req.headers.set('Accept', 'text/event-stream');
        final res = await req.close();

        if (res.statusCode == 200) {
          _status = ConnectionStatus.connected;
          _statusMessage = 'Connected via Global Cloud Link (SSE/E2EE)';
          updateLastSyncTimestamp();
          notifyListeners();

          _cloudSubscription = res.transform(utf8.decoder).transform(const LineSplitter()).listen(
            (line) async {
              try {
                if (line.startsWith('data:')) {
                  final jsonStr = line.substring(5).trim();
                  if (jsonStr.isNotEmpty) {
                    final parsed = jsonDecode(jsonStr);
                    if (parsed is Map && parsed['event'] == 'message') {
                      final ntfyId = parsed['id'] as String?;
                      if (ntfyId != null && ntfyId.isNotEmpty) {
                        if (_processedNtfyIds.contains(ntfyId)) return;
                        _processedNtfyIds.add(ntfyId);
                        if (_processedNtfyIds.length > 500) {
                          _processedNtfyIds.remove(_processedNtfyIds.first);
                        }
                      }
                      updateLastSyncTimestamp();

                      if (parsed['attachment'] is Map && parsed['attachment']['url'] != null) {
                        final fileUrl = parsed['attachment']['url'] as String;
                        final req = await _httpClient.getUrl(Uri.parse(fileUrl));
                        final res = await req.close();
                        final raw = await utf8.decodeStream(res);
                        _processIncomingRaw(raw);
                        return;
                      }
                      final raw = parsed['message'] as String?;
                      if (raw != null) _processIncomingRaw(raw);
                    }
                  }
                }
              } catch (_) {}
            },
            onDone: () {
              _status = ConnectionStatus.disconnected;
              _statusMessage = 'Relay disconnected (Reconnecting...)';
              _cloudSubscription = null;
              notifyListeners();
            },
            onError: (err) {
              _status = ConnectionStatus.disconnected;
              _statusMessage = 'Relay connection error (Reconnecting...)';
              _cloudSubscription = null;
              notifyListeners();
            },
          );

          // Initial state synchronization handshake
          if (_role == ConnectionRole.director) {
            requestStateFromPlayer();
          } else {
            broadcastPlayerState();
          }

          return true;
        }
      } catch (sseErr) {
        if (kDebugMode) print('HTTPS SSE fallback also failed: $sseErr');
      }

      _status = ConnectionStatus.disconnected;
      _statusMessage = 'Relay connection failed (Will retry)';
      _cloudSubscription = null;
      _cloudSocket = null;
      notifyListeners();
      return false;
    } finally {
      _isConnecting = false;
    }
  }

  /// 2. Start Player (Host) mode on Local Wi-Fi
  Future<bool> startPlayerHost({int port = 8899, bool isAuto = false}) async {
    if (!isAuto) await disconnect(explicit: false);

    _role = ConnectionRole.player;
    _transport = ConnectionTransport.localWifi;
    _port = port;
    _autoConnect = true;
    _status = ConnectionStatus.listening;
    _statusMessage = 'Listening for Director on local network...';
    _savePairingSettings();
    _startReconnectWatchdog();
    notifyListeners();

    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, _port);
      _server!.transform(WebSocketTransformer()).listen(_handleIncomingWebSocket);
      return true;
    } catch (e) {
      if (kDebugMode) print('Failed to bind server: $e');
      _status = ConnectionStatus.disconnected;
      _statusMessage = 'Failed to bind local port $port';
      notifyListeners();
      return false;
    }
  }

  void _handleIncomingWebSocket(WebSocket socket) {
    _socket = socket;
    _status = ConnectionStatus.connected;
    _statusMessage = 'Connected via Local Wi-Fi';
    notifyListeners();

    _socketSubscription = _socket!.listen(
      (data) {
        _processIncomingRaw(data.toString());
      },
      onDone: () {
        _status = ConnectionStatus.listening;
        _statusMessage = 'Partner disconnected. Listening...';
        _socket = null;
        notifyListeners();
      },
      onError: (err) {
        _status = ConnectionStatus.listening;
        _socket = null;
        notifyListeners();
      },
    );

    broadcastPlayerState();
  }

  /// 3. Connect as Director to Player IP / Direct IP
  Future<bool> connectAsDirector(String hostIp, {int port = 8899, bool isAuto = false}) async {
    if (!isAuto) await disconnect(explicit: false);

    _role = ConnectionRole.director;
    _transport = ConnectionTransport.directIp;
    _connectedPeerIp = hostIp;
    _port = port;
    _autoConnect = true;
    _status = ConnectionStatus.connecting;
    _statusMessage = 'Connecting to $hostIp:$port...';
    _savePairingSettings();
    _startReconnectWatchdog();
    notifyListeners();

    try {
      final wsUrl = 'ws://$hostIp:$port';
      final socket = await WebSocket.connect(wsUrl).timeout(const Duration(seconds: 5));
      _socket = socket;
      _status = ConnectionStatus.connected;
      _statusMessage = 'Connected to $hostIp';
      notifyListeners();

      _socketSubscription = _socket!.listen(
        (data) {
          _processIncomingRaw(data.toString());
        },
        onDone: () {
          _status = ConnectionStatus.disconnected;
          _statusMessage = 'Host disconnected (Reconnecting...)';
          _socket = null;
          notifyListeners();
        },
        onError: (err) {
          _status = ConnectionStatus.disconnected;
          _statusMessage = 'Connection error (Reconnecting...)';
          _socket = null;
          notifyListeners();
        },
      );

      requestStateFromPlayer();
      return true;
    } catch (e) {
      if (kDebugMode) print('Director connection error: $e');
      _status = ConnectionStatus.disconnected;
      _statusMessage = 'Could not connect to $hostIp:$port';
      notifyListeners();
      return false;
    }
  }

  // -------------------------------------------------------------------------
  // Task lists
  //
  // A director sends a run of a list; the player's device keeps it, closes
  // it when its time is up and starts the next run of a repeating one, and
  // reports how it stands after every change. Proof for a task travels on
  // its own, with its photo; the reports leave photos out.
  // -------------------------------------------------------------------------

  TaskListService? _taskLists;

  /// Applying a message the background isolate already announced: no second
  /// notification for it.
  bool _replayingQueued = false;
  TaskListService? get taskLists => _taskLists;

  void attachTaskLists(TaskListService service) {
    _taskLists = service;
    service.link = _TaskListBridge(this);
  }

  String get _myTaskName => _nickname.isNotEmpty ? _nickname : (_role == ConnectionRole.director ? 'Director' : 'Player');

  /// Sends [list] to [partner], starting at [startsAt] (now if null). To
  /// "Myself" it starts here as the player's own list. False if it could
  /// not be sent.
  Future<bool> sendTaskList(PartnerContact partner, TaskListTemplate list, {DateTime? startsAt}) async {
    final svc = _taskLists;
    if (svc == null || list.tasks.isEmpty) return false;
    if (partner.isSelf) return svc.startSelf(list, startsAt: startsAt) != null;
    final code = PartnerService.normalizeCode(partner.pairingCode);
    if (code.isEmpty) return false;
    final from = startsAt ?? DateTime.now();
    final run = TaskListRun(
      list: list,
      startsAt: from,
      endsAt: from.add(list.length),
      assignedByName: _myTaskName,
      assignedByCode: _pairingCode,
    );
    final sent = await _sendToContact(
      partner,
      SyncMessage(
        type: SyncMessageType.dispatchTaskList,
        senderId: _deviceId,
        payload: {'run': run.toJson(), 'senderCode': _pairingCode, 'senderName': _myTaskName},
      ),
    );
    if (sent) svc.recordRemote(code, run);
    return sent;
  }

  /// The director's decision on a partner's proof.
  Future<bool> reviewTaskProof(String code, TaskListRun run, TaskItem task, {required bool approved, String? note}) async {
    final contact = _contactFor(code: code);
    if (contact == null) return false;
    _taskLists?.markReviewed(code, run.id, task.id, approved: approved, note: note);
    return _sendToContact(
      contact,
      SyncMessage(
        type: SyncMessageType.taskListReview,
        senderId: _deviceId,
        payload: {
          'runId': run.id,
          'taskId': task.id,
          'approved': approved,
          'note': note,
          'taskTitle': task.title,
          'points': approved ? task.points : 0,
          'senderCode': _pairingCode,
          'senderName': _myTaskName,
        },
      ),
    );
  }

  /// Stops a partner's list repeating ('stop'), or calls it off now ('cancel').
  Future<bool> controlTaskList(String code, TaskListRun run, {required String action}) async {
    final contact = _contactFor(code: code);
    if (contact == null) return false;
    _taskLists?.markControlled(code, run.seriesId, action: action);
    return _sendToContact(
      contact,
      SyncMessage(
        type: SyncMessageType.taskListControl,
        senderId: _deviceId,
        payload: {
          'seriesId': run.seriesId,
          'action': action,
          'listTitle': run.list.title,
          'senderCode': _pairingCode,
          'senderName': _myTaskName,
        },
      ),
    );
  }

  /// The player's side: how a director's run stands now.
  void _reportTaskList(TaskListRun run) {
    final contact = _contactFor(code: run.assignedByCode);
    if (contact == null) return;
    _sendToContact(
      contact,
      SyncMessage(
        type: SyncMessageType.taskListState,
        senderId: _deviceId,
        payload: {'run': run.toJson(withImages: false), 'senderCode': _pairingCode, 'senderName': _myTaskName},
      ),
    );
  }

  void _sendTaskProof(TaskListRun run, TaskItem task, TaskEntry entry) {
    final contact = _contactFor(code: run.assignedByCode);
    if (contact == null) return;
    _sendToContact(
      contact,
      SyncMessage(
        type: SyncMessageType.taskListProof,
        senderId: _deviceId,
        payload: {
          'runId': run.id,
          'entry': entry.toJson(),
          'taskTitle': task.title,
          'listTitle': run.list.title,
          'senderCode': _pairingCode,
          'senderName': _myTaskName,
        },
      ),
    );
  }

  /// The partner a task list message came from, if they are one and not
  /// blocked; with their code.
  (PartnerContact, String)? _taskSender(SyncMessage msg) {
    final code = PartnerService.normalizeCode(msg.payload['senderCode'] as String? ?? '');
    final contact = _contactFor(code: code, id: msg.senderId);
    if (contact == null || contact.isBlocked || contact.isSelf) return null;
    return (contact, PartnerService.normalizeCode(contact.pairingCode));
  }

  Future<void> _onTaskListMessage(SyncMessage msg) async {
    final svc = _taskLists;
    final from = _taskSender(msg);
    if (svc == null || from == null) return;
    final (contact, code) = from;
    try {
      switch (msg.type) {
        case SyncMessageType.dispatchTaskList:
          final raw = msg.payload['run'];
          if (raw is! Map) return;
          final sent = TaskListRun.fromJson(Map<String, dynamic>.from(raw));
          // Whoever sent it is who it is from, whatever the run says.
          final run = TaskListRun(
            id: sent.id,
            seriesId: sent.seriesId,
            list: sent.list,
            startsAt: sent.startsAt,
            endsAt: sent.endsAt,
            period: sent.period,
            autoRepeat: sent.autoRepeat,
            assignedByName: contact.displayName.isNotEmpty ? contact.displayName : sent.assignedByName,
            assignedByCode: code,
          );
          final isNew = svc.runById(run.id) == null;
          svc.receive(run);
          if (isNew && !_replayingQueued) {
            try {
              NotificationService.showOrderDispatchedNotification(
                title: 'Task list: ${run.list.title}',
                description: '${run.list.tasks.length} tasks, ${taskListLengthLabel(run.list.lengthMinutes)}'
                    '${run.autoRepeat ? ', repeating' : ''}. Up to ${run.list.maxPoints} points.',
                assignerName: run.assignedByName,
                rewardTokens: run.list.maxPoints,
              );
              SoundService.playAlarm();
            } catch (_) {}
          }
          break;
        case SyncMessageType.taskListState:
          final raw = msg.payload['run'];
          if (raw is! Map) return;
          final run = TaskListRun.fromJson(Map<String, dynamic>.from(raw));
          // Only lists this device sent: a partner can't report one in its name.
          if (PartnerService.normalizeCode(run.assignedByCode ?? '') != PartnerService.normalizeCode(_pairingCode)) return;
          svc.recordRemote(code, run);
          break;
        case SyncMessageType.taskListProof:
          final raw = msg.payload['entry'];
          final runId = msg.payload['runId'] as String? ?? '';
          if (raw is! Map || runId.isEmpty) return;
          svc.recordProof(code, runId, TaskEntry.fromJson(Map<String, dynamic>.from(raw)));
          if (!_replayingQueued) try {
            NotificationService.showProofSubmittedNotification(
              title: '${msg.payload['listTitle'] ?? 'Task list'}: ${msg.payload['taskTitle'] ?? 'a task'}',
              senderName: contact.displayName,
            );
            SoundService.playAlarm();
          } catch (_) {}
          break;
        case SyncMessageType.taskListReview:
          final runId = msg.payload['runId'] as String? ?? '';
          final taskId = msg.payload['taskId'] as String? ?? '';
          final run = svc.runById(runId);
          // Only the director who sent the list decides on it.
          if (run == null || PartnerService.normalizeCode(run.assignedByCode ?? '') != code) return;
          final approved = msg.payload['approved'] == true;
          svc.applyReview(runId, taskId, approved: approved, note: msg.payload['note'] as String?);
          if (!_replayingQueued) try {
            NotificationService.showProofReviewedNotification(
              title: '${run.list.title}: ${msg.payload['taskTitle'] ?? 'a task'}',
              approved: approved,
              reviewerName: contact.displayName,
              tokensAwarded: approved ? (msg.payload['points'] as num?)?.toInt() : null,
            );
          } catch (_) {}
          break;
        case SyncMessageType.taskListControl:
          final seriesId = msg.payload['seriesId'] as String? ?? '';
          final action = msg.payload['action'] == 'cancel' ? 'cancel' : 'stop';
          final ours = svc.runs.where((r) => r.seriesId == seriesId).toList();
          if (ours.isEmpty || ours.any((r) => PartnerService.normalizeCode(r.assignedByCode ?? '') != code)) return;
          svc.applyControl(seriesId, action: action);
          if (!_replayingQueued) try {
            NotificationService.showGenericNotification(
              title: action == 'cancel' ? 'Task list called off' : 'Task list won\'t repeat',
              body: action == 'cancel'
                  ? '${contact.displayName} called off "${msg.payload['listTitle'] ?? 'a list'}". Nothing more is gained or lost.'
                  : '${contact.displayName} stopped "${msg.payload['listTitle'] ?? 'a list'}" repeating. The current one still counts.',
            );
          } catch (_) {}
          break;
        default:
          break;
      }
    } catch (e) {
      if (kDebugMode) print('Error handling ${msg.type.name}: $e');
    }
    notifyListeners();
  }

  // Features, and the chastity timer
  //
  // Paired copies of the app tell each other which features they have, so a
  // director is not offered a timer their player's copy cannot show. Anything
  // before 1.1 never says, and is taken to have none: an older copy reads an
  // unknown message type as a ping, which is harmless, so these can be sent
  // to anyone.
  // -------------------------------------------------------------------------

  /// What this copy of the app can do, as announced to partners.
  static const Set<String> myFeatures = {'chastityTimer', taskListsFeature};

  /// Announced by copies that can take task lists.
  static const String taskListsFeature = 'taskLists';
  static const String partnerFeaturesKey = 'partner_features_v1';

  /// Partner pairing code -> the features their copy announced. A code with
  /// no entry has never said, and is treated as having none.
  final Map<String, Set<String>> _partnerFeatures = {};

  void attachTimerService(ChastityTimerService timerService) {
    _timerService = timerService;
    ChastityTimerService.ownTopic = () => _pairingCode.isEmpty ? null : _getHashedTopic(_pairingCode);
    PublicVisitorService.ownTopic = ChastityTimerService.ownTopic;
    timerService.onReward = (view, tokens) {
      _engine.adjustTokens(tokens, 'Completed a chastity timer');
      // The director's dashboard shows the balance it was last sent.
      broadcastPlayerState();
    };
  }

  /// Loads what partners have announced, then tells them what this copy can
  /// do. Called once at startup, after [init].
  Future<void> startFeatureExchange() async {
    await _loadPartnerFeatures();
    await announceFeatures();
  }

  ChastityTimerService? get timerService => _timerService;

  /// The features [contact]'s copy announced, or null if it never has.
  Set<String>? featuresOf(PartnerContact contact) =>
      _partnerFeatures[PartnerService.normalizeCode(contact.pairingCode)];

  bool partnerHas(PartnerContact contact, String feature) =>
      featuresOf(contact)?.contains(feature) ?? false;

  Future<void> _loadPartnerFeatures() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(partnerFeaturesKey);
      if (raw == null) return;
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      _partnerFeatures
        ..clear()
        ..addAll(decoded.map((code, list) => MapEntry(code, Set<String>.from(list as List))));
    } catch (_) {}
  }

  Future<void> _savePartnerFeatures() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        partnerFeaturesKey,
        jsonEncode(_partnerFeatures.map((code, set) => MapEntry(code, set.toList()))),
      );
    } catch (_) {}
  }

  /// Tells every partner what this copy can do, asking them to say back.
  Future<void> announceFeatures() async {
    final contacts = _partnerService?.unblockedContacts
            .where((c) => !c.isSelf && c.pairingCode.isNotEmpty)
            .toList() ??
        const <PartnerContact>[];
    for (final c in contacts) {
      await _sendFeatureHello(c, askBack: true);
    }
  }

  /// [myFeatures], plus supporter status when this copy is unlocked: a
  /// supporter's directors may then use the Patreon features with them.
  Future<Set<String>> currentFeatures() async {
    try {
      // No reload: the unlock is written by this isolate, and a reload racing
      // a save drops that save from the cache.
      final prefs = await SharedPreferences.getInstance();
      if (PatreonSponsorship.ownUnlock(prefs)) return {...myFeatures, PatreonSponsorship.supporterFeature};
    } catch (_) {}
    return myFeatures;
  }

  Future<void> _sendFeatureHello(PartnerContact contact, {required bool askBack}) async =>
      _sendToContact(
        contact,
        SyncMessage(
          type: SyncMessageType.featureHello,
          senderId: _deviceId,
          payload: {
            'senderCode': _pairingCode,
            'features': (await currentFeatures()).toList(),
            'askBack': askBack,
          },
        ),
      );

  /// Whether [contact] has announced Patreon support - and so whether this
  /// device may use the Patreon features with them without its own code.
  bool isSupporter(PartnerContact contact) =>
      !contact.isSelf && partnerHas(contact, PatreonSponsorship.supporterFeature);

  /// Paired contacts whose Patreon support covers this device's use of the
  /// Patreon features with them.
  List<PartnerContact> supporterContacts() =>
      _partnerService?.unblockedContacts.where(isSupporter).toList() ?? const [];

  /// Hands [contact] their key to a timer this device just set up.
  Future<bool> shareTimer(PartnerContact contact, {required String timerId, required String key, required TimerRole theirRole}) =>
      _sendToContact(
        contact,
        SyncMessage(
          type: SyncMessageType.timerShare,
          senderId: _deviceId,
          payload: {
            'senderCode': _pairingCode,
            'senderName': _nickname,
            'timerId': timerId,
            'key': key,
            'role': theirRole.name,
          },
        ),
      );

  /// Tells [contact] a timer they share changed, so they fetch it again.
  /// A [notice] is a whole sentence for the player, saying who - shown as is.
  Future<bool> notifyTimerChanged(PartnerContact contact, String timerId,
          {String? summary, bool notice = false}) =>
      _sendToContact(
        contact,
        SyncMessage(
          type: SyncMessageType.timerChanged,
          senderId: _deviceId,
          payload: {
            'senderCode': _pairingCode,
            'senderName': _nickname,
            'timerId': timerId,
            if (summary != null) 'summary': summary,
            if (notice) 'notice': true,
          },
        ),
      );

  // -------------------------------------------------------------------------
  // Live toy control
  //
  // The control itself travels through a relay room (toy_remote.dart). These
  // messages only say "my toy is available to you now" / "not any more", so a
  // partner's screens can offer a Control button.
  // -------------------------------------------------------------------------

  static const String partnerToyKey = 'partner_toy_status_v1';

  /// Partner code -> what they last said about their toy.
  final Map<String, PartnerToyStatus> _partnerToys = {};
  bool _partnerToysLoaded = false;

  /// Starts this device's side of live toy control.
  Future<void> startToyRemote() async {
    await _loadPartnerToys();
    await ToyRemoteHost.instance.start(_SyncToyContext(this));
  }

  /// What [contact] last said about their toy, or null if never.
  PartnerToyStatus? partnerToy(PartnerContact contact) =>
      _partnerToys[PartnerService.normalizeCode(contact.pairingCode)];

  /// Partners whose toy is available to this device right now.
  List<PartnerContact> partnersWithToyOnline() =>
      _partnerService?.unblockedContacts
          .where((c) => !c.isSelf && (partnerToy(c)?.isOnline ?? false))
          .toList() ??
      const [];

  @visibleForTesting
  void debugSetPartnerToy(PartnerContact contact, PartnerToyStatus status) {
    _partnerToys[PartnerService.normalizeCode(contact.pairingCode)] = status;
    notifyListeners();
  }

  /// Partners who have shared a toy with this device at some point - online
  /// now or not - with the ones online first.
  List<PartnerContact> partnersWithToyShared() {
    final shared = _partnerService?.unblockedContacts.where((c) => !c.isSelf && partnerToy(c) != null).toList() ??
        <PartnerContact>[];
    int rank(PartnerContact c) => (partnerToy(c)?.isOnline ?? false) ? 0 : 1;
    shared.sort((a, b) => rank(a).compareTo(rank(b)));
    return shared;
  }

  Future<void> sendToyStatus(PartnerContact contact, {required bool online, String? toyName}) async {
    await _sendToContact(
      contact,
      SyncMessage(
        type: SyncMessageType.toyStatus,
        senderId: _deviceId,
        payload: {
          'senderCode': _pairingCode,
          'senderName': _nickname,
          'online': online,
          if (toyName != null) 'toyName': toyName,
          'at': DateTime.now().millisecondsSinceEpoch,
        },
      ),
    );
  }

  Future<void> _onToyStatus(SyncMessage msg) async {
    final code = PartnerService.normalizeCode(msg.payload['senderCode'] as String? ?? '');
    final contact = _contactFor(code: code, id: msg.senderId);
    if (contact == null || code.isEmpty) return;
    await _loadPartnerToys();
    final at = (msg.payload['at'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch;
    final previous = _partnerToys[code];
    // Messages can arrive out of order (a queued push after a live one).
    if (previous != null && previous.at.millisecondsSinceEpoch > at) return;
    _partnerToys[code] = PartnerToyStatus(
      online: msg.payload['online'] == true,
      toyName: msg.payload['toyName'] as String?,
      at: DateTime.fromMillisecondsSinceEpoch(at),
    );
    await _savePartnerToys();
    notifyListeners();
  }

  Future<void> _loadPartnerToys() async {
    if (_partnerToysLoaded) return;
    _partnerToysLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(partnerToyKey);
      if (raw == null) return;
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      decoded.forEach((code, v) {
        if (v is Map) _partnerToys[code] = PartnerToyStatus.fromJson(Map<String, dynamic>.from(v));
      });
    } catch (_) {}
  }

  Future<void> _savePartnerToys() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        partnerToyKey,
        jsonEncode(_partnerToys.map((code, s) => MapEntry(code, s.toJson()))),
      );
    } catch (_) {}
  }

  Future<void> _onFeatureHello(SyncMessage msg) async {
    final code = PartnerService.normalizeCode(msg.payload['senderCode'] as String? ?? '');
    final contact = _contactFor(code: code, id: msg.senderId);
    if (contact == null || code.isEmpty) return;
    final features = (msg.payload['features'] as List? ?? const []).whereType<String>().toSet();
    _partnerFeatures[code] = features;
    await _savePartnerFeatures();
    notifyListeners();
    if (msg.payload['askBack'] == true) await _sendFeatureHello(contact, askBack: false);
  }

  Future<void> _onTimerShare(SyncMessage msg) async {
    final timers = _timerService;
    final code = msg.payload['senderCode'] as String? ?? '';
    final contact = _contactFor(code: code, id: msg.senderId);
    final timerId = msg.payload['timerId'] as String?;
    final key = msg.payload['key'] as String?;
    // Only from someone this device is paired with.
    if (timers == null || contact == null || timerId == null || key == null) return;
    final role = msg.payload['role'] == 'director' ? TimerRole.director : TimerRole.player;

    // A player with a timer already running is asked first: two directors
    // must not be able to lock them up on top of each other unasked. The
    // same timer sent again (a key sent again) is not a new request.
    if (role == TimerRole.player && timers.recordOf(timerId) == null) {
      await timers.refreshAll();
      if (timers.runningAsPlayer().isNotEmpty) {
        await timers.addInvite(TimerInvite(
          id: timerId,
          key: key,
          partnerCode: contact.pairingCode,
          partnerName: contact.displayName,
          receivedAt: DateTime.now(),
        ));
        NotificationService.showGenericNotification(
          title: '${contact.displayName} wants to start a timer',
          body: 'You already have a timer running. Open the app to accept or decline.',
        );
        return;
      }
    }

    await timers.addShared(
      id: timerId,
      role: role,
      key: key,
      partnerCode: contact.pairingCode,
      partnerName: contact.displayName,
    );
    NotificationService.showGenericNotification(
      title: 'New timer from ${contact.displayName}',
      body: 'Open the app to see it.',
    );
  }

  /// Tells the director the player turned their timer down.
  Future<bool> declineTimer(TimerInvite invite) async {
    final contact = _contactFor(code: invite.partnerCode, id: null);
    if (contact == null) return false;
    return _sendToContact(
      contact,
      SyncMessage(
        type: SyncMessageType.timerDeclined,
        senderId: _deviceId,
        payload: {'senderCode': _pairingCode, 'senderName': _nickname, 'timerId': invite.id},
      ),
    );
  }

  /// The player turned down a timer this device sent: it is ended.
  Future<void> _onTimerDeclined(SyncMessage msg) async {
    final timers = _timerService;
    final timerId = msg.payload['timerId'] as String?;
    final contact = _contactFor(code: msg.payload['senderCode'] as String?, id: msg.senderId);
    final record = timerId == null ? null : timers?.recordOf(timerId);
    // Only the partner the timer was sent to can turn it down.
    if (timers == null || contact == null || record == null) return;
    if (record.role != TimerRole.director ||
        PartnerService.normalizeCode(record.partnerCode ?? '') != PartnerService.normalizeCode(contact.pairingCode)) {
      return;
    }
    await timers.markDeclined(record.id);
    NotificationService.showGenericNotification(
      title: '${contact.displayName} declined your timer',
      body: 'They already had one running. Your timer has been ended.',
    );
  }

  Future<void> _onTimerChanged(SyncMessage msg) async {
    // About someone else's public timer this app sent an order to or
    // watches: it holds no key to it, so the notice reads its public page.
    if (VisitorNotice.isFor(msg)) {
      await VisitorNotice.announce(msg);
      return;
    }
    final timers = _timerService;
    final timerId = msg.payload['timerId'] as String?;
    if (timers == null || timerId == null || timers.recordOf(timerId) == null) return;
    await timers.refresh(timerId);
    // The Worker's own wake-up for public additions comes from no contact;
    // anything else must be from the partner on the timer.
    final fromWorker = msg.senderId == 'timer-service' &&
        (msg.payload['check'] == 'public' || msg.payload['check'] == 'order' || msg.payload['check'] == 'review');
    final contact = _contactFor(code: msg.payload['senderCode'] as String?, id: msg.senderId);
    if (!fromWorker && contact == null) return;
    await TimerNotice.announce(SyncMessage(
      id: msg.id,
      type: msg.type,
      senderId: msg.senderId,
      payload: {...msg.payload, if (contact != null) 'senderName': contact.displayName},
    ));
  }

  void attachChatService(ChatService chatService) {
    _chatService = chatService;
  }

  void attachServices(PartnerService partnerService, ChatService chatService, {QuestService? questService}) {
    _partnerService = partnerService;
    _chatService = chatService;
    if (questService != null) {
      _questService = questService;
    }

    // Self-healing: if personal pairing code was corrupted by a past bug to match a partner contact's code,
    // regenerate a clean personal pairing code and re-establish the inbox listener.
    for (final contact in _partnerService!.contacts) {
      if (contact.pairingCode.isNotEmpty &&
          contact.pairingCode.toUpperCase() == _pairingCode.toUpperCase()) {
        _pairingCode = generateRandomCode(6);
        _savePairingSettings();
        _ensureInboxListener();
        break;
      }
    }
  }

  void attachQuestService(QuestService questService) {
    _questService = questService;
  }

  Future<bool> switchActivePartner(PartnerContact partner) async {
    await _partnerService?.setActivePartner(partner.id);
    if (partner.customRelayHost.isNotEmpty) {
      _customRelayHost = partner.customRelayHost;
      _savePairingSettings();
    }
    notifyListeners();
    return true;
  }

  /// Asks the owner of [targetCode] to pair.
  ///
  /// No secret goes with the request, or with anything else in the exchange:
  /// each side sends a public key and works the secret out for itself (see
  /// [PairingCrypto]). A build that predates this cannot take part, and
  /// ignores the request.
  Future<bool> sendPairingRequest({
    required String targetCode,
    String? targetName,
    required PartnerRole targetRole,
  }) async {
    final cleanCode = targetCode.trim().toUpperCase();

    if (_partnerService?.findContactByCode(cleanCode) == null) {
      final contactName = targetName != null && targetName.trim().isNotEmpty
          ? targetName.trim()
          : 'Partner ($cleanCode)';
      // Listed straight away so the user can see who they asked. Until the
      // exchange finishes the secret is a stand-in no one else holds, so
      // anything sent to them before then is unreadable to everyone, them
      // included, rather than readable by the relay.
      await _partnerService?.addContact(PartnerContact(
        displayName: contactName,
        pairingCode: cleanCode,
        pairingSecret: generateRandomSecret(24),
        role: targetRole,
      ));
    }

    return _startPairingExchange(cleanCode, targetRole);
  }

  /// Replaces the secret shared with [partner] by running a fresh private
  /// exchange. The current secret stays in use until the partner accepts.
  ///
  /// This is how a pair made by an older build - whose secret crossed the
  /// relay in the clear - becomes private.
  Future<bool> repairPartner(PartnerContact partner) =>
      _startPairingExchange(partner.pairingCode, partner.role);

  Future<bool> _startPairingExchange(String code, PartnerRole targetRole) async {
    final partners = _partnerService;
    if (partners == null) return false;

    final keys = PairingCrypto.generateKeyPair();
    final commitment = PairingCrypto.commitmentFor(keys.publicKey);
    await partners.addPendingExchange(PendingPairingExchange(
      commitment: commitment,
      isRequester: true,
      peerCode: code,
      privateKey: keys.privateKey,
      publicKey: keys.publicKey,
    ));

    final myRole = _role == ConnectionRole.director ? PartnerRole.dominant : PartnerRole.submissive;
    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Submissive');

    final msg = SyncMessage(
      type: SyncMessageType.pairingRequest,
      senderId: _deviceId,
      payload: {
        'senderId': _deviceId,
        'senderCode': _pairingCode,
        'senderName': myDisplayName,
        'senderRole': myRole.name,
        'targetRole': targetRole.name,
        'pairing': PairingCrypto.version,
        'commitment': commitment,
      },
    );

    return await sendDirectToTopic(code, '', msg);
  }

  /// Accepts [req] by sending this side's public key. The secret is settled
  /// when the requester's key arrives in the pairingConfirm that follows.
  ///
  /// A request from an older build carries its secret in the clear and cannot
  /// be accepted; the answer is always false.
  Future<bool> acceptPairingRequest(IncomingPairingRequest req, {String? customName}) async {
    final partners = _partnerService;
    if (req.isLegacy || partners == null) return false;

    await partners.markRequestHandled(req.senderCode, req.exchangeId);
    partners.removeIncomingRequest(req.senderId);
    partners.removeIncomingRequest(req.senderCode);

    final keys = PairingCrypto.generateKeyPair();
    await partners.addPendingExchange(PendingPairingExchange(
      commitment: req.exchangeId,
      isRequester: false,
      peerCode: req.senderCode,
      privateKey: keys.privateKey,
      publicKey: keys.publicKey,
    ));

    final name = customName != null && customName.trim().isNotEmpty ? customName.trim() : null;
    final existing = partners.findContactByCode(req.senderCode);
    if (existing == null) {
      // As when requesting: listed now, with a stand-in secret until the
      // exchange finishes.
      await partners.addContact(PartnerContact(
        id: req.senderId,
        displayName: name ?? (req.senderName.isNotEmpty ? req.senderName : 'Partner (${req.senderCode})'),
        pairingCode: req.senderCode,
        pairingSecret: generateRandomSecret(24),
        role: req.senderRole,
      ));
    } else if (name != null) {
      // Re-pairing: the current secret keeps working until the new one is
      // agreed.
      await partners.updateContact(existing.copyWith(displayName: name));
    }

    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Submissive');

    final msg = SyncMessage(
      type: SyncMessageType.pairingAccept,
      senderId: _deviceId,
      payload: {
        'senderId': _deviceId,
        'senderCode': _pairingCode,
        'senderName': myDisplayName,
        'pairing': PairingCrypto.version,
        'commitment': req.exchangeId,
        'publicKey': keys.publicKey,
      },
    );

    return await sendDirectToTopic(req.senderCode, '', msg);
  }

  Future<bool> declinePairingRequest(IncomingPairingRequest req) async {
    await _partnerService?.markRequestHandled(req.senderCode, req.exchangeId);
    _partnerService?.removeIncomingRequest(req.senderId);
    _partnerService?.removeIncomingRequest(req.senderCode);
    final msg = SyncMessage(
      type: SyncMessageType.pairingDecline,
      senderId: _deviceId,
      payload: {
        'senderId': _deviceId,
        'senderCode': _pairingCode,
      },
    );
    return await sendDirectToTopic(req.senderCode, '', msg);
  }

  Future<bool> sendChatMessage(
    PartnerContact partner,
    String text, {
    String? imageBase64,
    String? packType,
    String? packData,
    String? packTitle,
    int? packItemCount,
    bool isEncryptedPack = false,
  }) async {
    final msgId = const Uuid().v4();
    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Submissive');

    final localMsg = ChatMessage(
      id: msgId,
      partnerId: partner.id,
      senderId: _deviceId,
      senderName: myDisplayName,
      text: text,
      imageBase64: imageBase64,
      timestamp: DateTime.now(),
      isOutgoing: true,
      isRead: true,
      packType: packType,
      packData: packData,
      packTitle: packTitle,
      packItemCount: packItemCount,
      isEncryptedPack: isEncryptedPack,
    );

    await _chatService?.addMessage(localMsg);
    _processedMessageIds.add(msgId);
    _saveProcessedMessageIds();

    final syncMsg = SyncMessage(
      id: msgId,
      type: SyncMessageType.chatMessage,
      senderId: _deviceId,
      targetId: partner.id,
      timestamp: localMsg.timestamp,
      payload: {
        'messageId': msgId,
        'senderId': _deviceId,
        'senderCode': _pairingCode,
        'senderName': myDisplayName,
        'text': text,
        'imageBase64': imageBase64,
        'packType': packType,
        'packData': packData,
        'packTitle': packTitle,
        'packItemCount': packItemCount,
        'isEncryptedPack': isEncryptedPack,
      },
    );

    // Send direct to partner's topic with encryption
    return await sendDirectToTopic(
      partner.pairingCode,
      partner.pairingSecret,
      syncMsg,
      relayHost: partner.customRelayHost.isNotEmpty ? partner.customRelayHost : _customRelayHost,
    );
  }

  Future<bool> sendEditChatMessage(PartnerContact partner, String messageId, String newText) async {
    final editedTime = DateTime.now();
    await _chatService?.editMessage(partner.id, messageId, newText, editedTime: editedTime);

    final syncMsg = SyncMessage(
      type: SyncMessageType.chatEditMessage,
      senderId: _deviceId,
      targetId: partner.id,
      timestamp: editedTime,
      payload: {
        'messageId': messageId,
        'partnerId': _deviceId,
        'senderCode': _pairingCode,
        'newText': newText,
        'editedTimestamp': editedTime.toIso8601String(),
      },
    );

    return await sendDirectToTopic(
      partner.pairingCode,
      partner.pairingSecret,
      syncMsg,
      relayHost: partner.customRelayHost.isNotEmpty ? partner.customRelayHost : _customRelayHost,
    );
  }

  Future<bool> sendDeleteChatMessage(PartnerContact partner, String messageId) async {
    await _chatService?.deleteMessage(partner.id, messageId);

    final syncMsg = SyncMessage(
      type: SyncMessageType.chatDeleteMessage,
      senderId: _deviceId,
      targetId: partner.id,
      payload: {
        'messageId': messageId,
        'partnerId': _deviceId,
        'senderCode': _pairingCode,
      },
    );

    return await sendDirectToTopic(
      partner.pairingCode,
      partner.pairingSecret,
      syncMsg,
      relayHost: partner.customRelayHost.isNotEmpty ? partner.customRelayHost : _customRelayHost,
    );
  }

  /// Fetches historical messages from the relay topic(s) that arrived while app was closed or offline
  Future<void> pollMissedMessages() async {
    if (_isPolling || _pairingCode.isEmpty) return;
    _isPolling = true;

    try {
      final topics = <String>{_getHashedTopic(_pairingCode)};
      if (_partnerService != null) {
        for (final c in _partnerService!.contacts) {
          if (c.pairingCode.isNotEmpty) {
            topics.add(_getHashedTopic(c.pairingCode));
          }
        }
      }

      final host = _customRelayHost.isNotEmpty ? _customRelayHost : 'ntfy.envs.net';
      final sinceParam = getDynamicSinceParam();
      final combinedTopics = topics.join(',');

      try {
        final url = Uri.parse('https://$host/$combinedTopics/json?poll=1&since=$sinceParam');
        final req = await _httpClient.getUrl(url).timeout(const Duration(seconds: 8));
        final res = await req.close().timeout(const Duration(seconds: 8));
        if (res.statusCode == 200) {
          final lines = await res.transform(utf8.decoder).transform(const LineSplitter()).toList();
          for (final line in lines) {
            if (line.trim().isEmpty) continue;
            try {
              final parsed = jsonDecode(line);
              if (parsed is Map && parsed['event'] == 'message') {
                final ntfyId = parsed['id'] as String?;
                if (ntfyId != null && ntfyId.isNotEmpty) {
                  if (_processedNtfyIds.contains(ntfyId)) continue;
                  _processedNtfyIds.add(ntfyId);
                  if (_processedNtfyIds.length > 500) {
                    _processedNtfyIds.remove(_processedNtfyIds.first);
                  }
                }
                updateLastSyncTimestamp();

                if (parsed['attachment'] is Map && parsed['attachment']['url'] != null) {
                  final fileUrl = parsed['attachment']['url'] as String;
                  final aReq = await _httpClient.getUrl(Uri.parse(fileUrl));
                  final aRes = await aReq.close();
                  final raw = await utf8.decodeStream(aRes);
                  _processIncomingRaw(raw);
                  continue;
                }
                final raw = parsed['message'] as String?;
                if (raw != null) {
                  _processIncomingRaw(raw);
                }
              }
            } catch (_) {}
          }
        }
      } catch (e) {
        if (kDebugMode) print('Error polling missed messages on $host for topics $combinedTopics: $e');
      }
    } finally {
      _isPolling = false;
    }
  }

  Future<bool> sendDirectToTopic(
    String code,
    String secret,
    SyncMessage msg, {
    String? relayHost,
  }) async {
    final primaryHost = (relayHost != null && relayHost.isNotEmpty) ? relayHost : _customRelayHost;

    // Retry the SAME host. Falling over to a different relay used to look like
    // resilience, but a recipient only subscribes to their own configured host:
    // a directive republished to another server is delivered nowhere, while
    // this method still returned true and the sender believed it had gone. That
    // produced sends that silently vanished whenever the primary returned 429
    // or simply timed out, and worked on the retry a moment later.
    const attempts = 3;

    // An empty code hashes to a single fixed topic that every install sharing
    // this state would publish to and read from, so it is a cross-account
    // crossover channel rather than a private one. Refuse rather than send.
    if (PartnerService.normalizeCode(code).isEmpty) return false;

    // Address the message to whoever owns this topic. Doing it here rather than
    // at each call site means no directed send can be published unaddressed.
    final addressed = (msg.targetCode == null || msg.targetCode!.isEmpty)
        ? msg.withTargetCode(PartnerService.normalizeCode(code))
        : msg;

    final jsonStr = addressed.encode();
    final payload = secret.isNotEmpty ? EncryptionHelper.encryptString(jsonStr, secret) : jsonStr;
    final topic = _getHashedTopic(code);
    _recordOutboundCode(PartnerService.normalizeCode(code));
    debugSentMessages.add(addressed);
    if (debugSentMessages.length > 50) debugSentMessages.removeAt(0);

    // A payload too large for a data message is stored with the Worker and a
    // pointer sent in its place. Without this a proof photo could not travel
    // by push at all - it went to the relay, which a dozing Android device
    // does not hear, so the photo arrived whenever its recipient next opened
    // the app. The stored payload is the same ciphertext; the Worker can no
    // more read it there than it could in a message.
    var pushPayload = payload;
    if (utf8.encode(payload).length > PushService.maxDataMessageBytes) {
      final id = await PushService.uploadBlob(topic: topic, payload: payload);
      // Failing to store it is not failing to send: the relay still carries
      // the whole thing, as it did before any of this existed.
      pushPayload = id == null ? payload : PushService.pointerFor(id);
    }

    // Push first. It reaches a dozing Android device, which the relay cannot,
    // and it keeps directive traffic off a shared public server that has been
    // answering 429. A false here means no Android device holds this topic —
    // a desktop target, or one still on an older build — so fall through to the
    // relay rather than treating it as a delivery failure.
    if (await PushService.send(topic: topic, payload: pushPayload, kind: addressed.type.name)) {
      await _recordRelaySendResult(
          pushPayload == payload ? 'delivered via push' : 'delivered via push (stored payload)');
      return true;
    }

    String titleHeader = 'OrdersApp Alert';
    String priorityHeader = '4';
    String tagsHeader = 'bell';

    switch (msg.type) {
      case SyncMessageType.dispatchOrder:
        final orderData = msg.payload['order'] as Map<String, dynamic>?;
        final orderTitle = orderData?['title'] as String? ?? 'New Directive';
        final senderName = msg.payload['senderName'] as String? ?? 'Director';
        titleHeader = 'Directive from $senderName: $orderTitle';
        priorityHeader = '5';
        tagsHeader = 'warning,bell';
        break;
      case SyncMessageType.submitProof:
        final rawActiveOrder = msg.payload['activeOrder'] ?? msg.payload['order'];
        final Map<String, dynamic> actOrderMap = (rawActiveOrder is Map)
            ? Map<String, dynamic>.from(rawActiveOrder)
            : <String, dynamic>{};
        final innerOrderMap = (actOrderMap['order'] is Map)
            ? Map<String, dynamic>.from(actOrderMap['order'] as Map)
            : actOrderMap;
        final orderTitle = innerOrderMap['title'] as String? ?? 'Directive';
        final senderName = msg.payload['senderName'] as String? ?? 'Player';
        titleHeader = 'Proof Submitted: "$orderTitle" by $senderName';
        priorityHeader = '4';
        tagsHeader = 'camera,inbox_tray';
        break;
      case SyncMessageType.approveProof:
        final orderTitle = msg.payload['orderTitle'] as String? ?? 'Your directive';
        final senderName = msg.payload['senderName'] as String? ?? 'Director';
        final tokens = msg.payload['rewardTokens'] as int? ?? 0;
        titleHeader = 'Approved by $senderName: "$orderTitle" (+${tokens} tokens)';
        priorityHeader = '4';
        tagsHeader = 'white_check_mark';
        break;
      case SyncMessageType.rejectProof:
        final orderTitle = msg.payload['orderTitle'] as String? ?? 'Your directive';
        final senderName = msg.payload['senderName'] as String? ?? 'Director';
        titleHeader = 'Revision requested by $senderName: "$orderTitle"';
        priorityHeader = '4';
        tagsHeader = 'x';
        break;
      case SyncMessageType.chatMessage:
        final senderName = msg.payload['senderName'] as String? ?? 'Partner';
        titleHeader = 'Message from $senderName';
        priorityHeader = '4';
        tagsHeader = 'speech_balloon';
        break;
      case SyncMessageType.pairingRequest:
        final senderName = msg.payload['senderName'] as String? ?? 'Partner';
        titleHeader = 'Pairing request from $senderName';
        priorityHeader = '4';
        tagsHeader = 'link';
        break;
      case SyncMessageType.dispatchQuest:
        final rawQuest = msg.payload['quest'];
        final questTitle = (rawQuest is Map ? rawQuest['title'] : null) as String? ?? 'New Quest';
        final senderName = msg.payload['senderName'] as String? ?? 'Director';
        titleHeader = 'Quest from $senderName: $questTitle';
        priorityHeader = '5';
        tagsHeader = 'sparkles,bell';
        break;
      case SyncMessageType.questStepCompleted:
        final senderName = msg.payload['senderName'] as String? ?? 'Player';
        final stepIndex = (msg.payload['stepIndex'] as num?)?.toInt() ?? 0;
        final stepTitle = msg.payload['stepTitle'] as String? ?? 'Step';
        titleHeader = '$senderName completed step ${stepIndex + 1}: $stepTitle';
        priorityHeader = '4';
        tagsHeader = 'white_check_mark';
        break;
      case SyncMessageType.questCompleted:
        final questTitle = msg.payload['questTitle'] as String? ?? 'Quest';
        final senderName = msg.payload['senderName'] as String? ?? 'Player';
        final bonusTokens = (msg.payload['bonusTokens'] as num?)?.toInt() ?? 0;
        titleHeader = '🏆 $senderName Conquered Quest: $questTitle (+$bonusTokens tokens)';
        priorityHeader = '5';
        tagsHeader = 'trophy,star2';
        break;
      default:
        titleHeader = 'OrdersApp Sync Update';
        priorityHeader = '3';
        tagsHeader = 'bell';
        break;
    }

    final safeTitle = titleHeader.replaceAll(RegExp(r'[^\x20-\x7E]'), '').trim();
    String lastFailure = 'unknown';

    for (var attempt = 0; attempt < attempts; attempt++) {
      if (attempt > 0) {
        // Brief backoff: a 429 or a blip clears in well under a second.
        await Future.delayed(Duration(milliseconds: 400 * attempt));
      }
      final host = primaryHost;
      try {
        final url = Uri.parse('https://$host/$topic');
        final req = await _httpClient.postUrl(url).timeout(const Duration(seconds: 15));
        req.headers.set('X-Title', safeTitle.isNotEmpty ? safeTitle : 'OrdersApp');
        req.headers.set('X-Priority', priorityHeader);
        req.headers.set('X-Tags', tagsHeader);

        if (payload.length > 3500) {
          req.headers.set('X-Filename', 'payload.bin');
          req.headers.contentType = ContentType.binary;
          req.add(utf8.encode(payload));
        } else {
          req.headers.contentType = ContentType.text;
          req.write(payload);
        }

        final res = await req.close().timeout(const Duration(seconds: 20));
        await res.drain();
        if (res.statusCode == 200) {
          if (attempt > 0) {
            await _recordRelaySendResult('recovered on retry ${attempt + 1}');
          }
          return true;
        }
        lastFailure = 'HTTP ${res.statusCode} from $host';
        if (kDebugMode) {
          print('Relay $host returned ${res.statusCode}, retrying same host...');
        }
      } catch (e) {
        lastFailure = '$e';
        if (kDebugMode) print('Failed sending to $host: $e, retrying same host...');
      }
    }

    // Every attempt failed. Say so rather than reporting a phantom success:
    // the caller and the diagnostics panel are the only things that can tell
    // the user their directive never left the device.
    await _recordRelaySendResult('FAILED after $attempts attempts: $lastFailure');
    return false;
  }

  /// Last outcome of publishing to the relay, for the diagnostics panel.
  static const String relaySendStatusKey = 'relay_send_status_v1';

  Future<void> _recordRelaySendResult(String summary) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(relaySendStatusKey,
          '${DateTime.now().toIso8601String()} | $summary');
    } catch (_) {}
  }

  /// Last relay publish outcome, or a note that none have failed.
  static Future<String> lastRelaySendStatus() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getString(relaySendStatusKey) ?? 'No send failures recorded';
    } catch (_) {
      return 'unavailable';
    }
  }

  bool _isOwnMessage(SyncMessage? msg) {
    if (msg == null) return false;
    if (_deviceId.isNotEmpty && msg.senderId == _deviceId) return true;
    if (_deviceId.isNotEmpty && msg.payload['senderId'] == _deviceId) return true;
    final senderCode = msg.payload['senderCode'] as String?;
    if (senderCode != null && senderCode.isNotEmpty) {
      final clean = PartnerService.normalizeCode(senderCode);
      if (clean.isNotEmpty) {
        if (_pastPairingCodes.contains(clean) || clean == PartnerService.normalizeCode(_pairingCode)) {
          return true;
        }
      }
    }
    return false;
  }

  Future<void> _processIncomingRaw(String rawOrPointer) async {
    // A payload too large for a data message arrives as a reference to one
    // held by the Worker. Everything below this line sees the payload itself.
    final raw = await PushService.resolvePayload(rawOrPointer);
    SyncMessage? message;

    // 1. Try direct plain JSON (e.g. unencrypted pairingRequest, pairingAccept)
    try {
      final msg = SyncMessage.decode(raw);
      if (!_isOwnMessage(msg)) {
        message = msg;
      }
    } catch (_) {}

    // 2. Try decrypting with local personal _pairingSecret
    if (message == null && _pairingSecret.isNotEmpty) {
      try {
        final plainJson = EncryptionHelper.decryptString(raw, _pairingSecret);
        final msg = SyncMessage.decode(plainJson);
        if (!_isOwnMessage(msg)) {
          message = msg;
        }
      } catch (_) {}
    }

    // 3. Try decrypting with each saved partner's pairingSecret
    if (message == null && _partnerService != null) {
      for (final partner in _partnerService!.contacts) {
        if (partner.pairingSecret.isNotEmpty && partner.pairingSecret != _pairingSecret) {
          try {
            final plainJson = EncryptionHelper.decryptString(raw, partner.pairingSecret);
            final msg = SyncMessage.decode(plainJson);
            if (!_isOwnMessage(msg)) {
              message = msg;
              break;
            }
          } catch (_) {}
        }
      }
    }

    if (message != null && !_isOwnMessage(message)) {
      try {
        await _handleSyncMessage(message);
      } catch (e) {
        if (kDebugMode) print('Error handling sync message: $e');
      }
    }
  }

  /// Offers a pairing request to the user, whether it came from the relay
  /// or from the queue the background isolate filled.
  ///
  /// Never changes a secret by itself. Requests cross the relays in the clear
  /// and anyone who knows a code can send one, so the most a request can do
  /// is ask.
  void _receivePairingRequest(
    Map<String, dynamic> payload, {
    required String fallbackSenderId,
    required DateTime timestamp,
    required bool announce,
  }) {
    final partners = _partnerService;
    if (partners == null) return;

    final senderId = payload['senderId'] as String? ?? fallbackSenderId;
    final senderCode = payload['senderCode'] as String? ?? '';
    final senderName = payload['senderName'] as String? ?? 'Partner';
    final senderRole = PartnerRole.values.firstWhere(
      (e) => e.name == payload['senderRole'],
      orElse: () => PartnerRole.submissive,
    );
    final commitment = payload['pairing'] == PairingCrypto.version
        ? payload['commitment'] as String? ?? ''
        : '';
    final legacySecret = payload['sharedSecret'] as String? ?? '';

    final cleanSender = PartnerService.normalizeCode(senderCode);
    if (cleanSender.isEmpty) return;

    // This device, under its current identity, a past one, or its device id.
    if (_pastPairingCodes.contains(cleanSender) ||
        cleanSender == PartnerService.normalizeCode(_pairingCode) ||
        (senderId.isNotEmpty && senderId == _deviceId)) {
      return;
    }

    final existing = partners.findContactByCode(cleanSender) ??
        partners.findContactById(senderId);

    final IncomingPairingRequest req;
    if (commitment.isNotEmpty) {
      req = IncomingPairingRequest(
        senderId: senderId,
        senderCode: senderCode,
        senderName: senderName,
        senderRole: senderRole,
        exchangeId: commitment,
        timestamp: timestamp,
        isRepair: existing != null,
      );
    } else if (legacySecret.isNotEmpty && existing == null) {
      // Shown, so the user knows to ask them to update, but not acceptable:
      // its secret has already been read by every relay it crossed.
      req = IncomingPairingRequest(
        senderId: senderId,
        senderCode: senderCode,
        senderName: senderName,
        senderRole: senderRole,
        exchangeId: legacySecret,
        timestamp: timestamp,
        isLegacy: true,
      );
    } else {
      // An older build asking again about someone already paired. This used
      // to replace the shared secret with whatever the request carried and
      // reply with it in the clear, so anyone who knew a code could take
      // over a pairing. The existing pairing stands.
      return;
    }

    if (partners.isRequestHandled(cleanSender, req.exchangeId)) return;
    partners.addIncomingRequest(req, ownCode: _pairingCode, ownDeviceId: _deviceId);

    if (announce && partners.pendingRequests.contains(req)) {
      NotificationService.showPairingRequestNotification(
        senderName: senderName,
        senderCode: senderCode,
      );
      SoundService.playAlarm();
    }
  }

  /// The partner accepted a request sent from here: work out the secret,
  /// then reveal this side's key so they can do the same.
  Future<void> _onPairingAccepted(Map<String, dynamic> payload) async {
    final partners = _partnerService;
    if (partners == null) return;

    // An accept with no key is an older build answering in the clear. It used
    // to overwrite the stored secret with whatever it carried, which let
    // anyone who knew a code redirect a pairing. Only an answer to an
    // exchange started here can change anything.
    if (payload['pairing'] != PairingCrypto.version) return;
    final commitment = payload['commitment'] as String? ?? '';
    final accepterKey = payload['publicKey'] as String? ?? '';
    final exchange = partners.findPendingExchange(commitment, asRequester: true);
    if (exchange == null || accepterKey.isEmpty) return;

    final senderCode = payload['senderCode'] as String? ?? '';
    if (PartnerService.normalizeCode(senderCode) !=
        PartnerService.normalizeCode(exchange.peerCode)) {
      return;
    }

    final PairingResult result;
    try {
      result = PairingCrypto.derive(
        privateKey: exchange.privateKey,
        requesterKey: exchange.publicKey,
        accepterKey: accepterKey,
        isRequester: true,
      );
    } on FormatException {
      return;
    }

    final contact = partners.findContactByCode(exchange.peerCode);
    await partners.clearPendingExchanges(exchange.peerCode);
    if (contact == null) return; // Deleted while waiting.

    final senderName = payload['senderName'] as String? ?? '';
    await partners.updateContact(contact.copyWith(
      displayName: senderName.isNotEmpty ? senderName : contact.displayName,
      pairingSecret: result.secret,
      verificationCode: result.verificationCode,
      lastSeen: DateTime.now(),
    ));

    await sendDirectToTopic(
      exchange.peerCode,
      '',
      SyncMessage(
        type: SyncMessageType.pairingConfirm,
        senderId: _deviceId,
        payload: {
          'senderId': _deviceId,
          'senderCode': _pairingCode,
          'pairing': PairingCrypto.version,
          'commitment': commitment,
          'publicKey': exchange.publicKey,
          'acceptKey': accepterKey,
          'proof': result.proof,
        },
      ),
    );

    NotificationService.showGenericNotification(
      title: 'Paired with ${senderName.isNotEmpty ? senderName : contact.displayName}',
      body: 'Verification code ${result.verificationCode}',
    );
    notifyListeners();
  }

  /// The requester revealed its key after this side accepted: check it
  /// against the commitment it made at the start, then settle the secret.
  Future<void> _onPairingConfirmed(Map<String, dynamic> payload) async {
    final partners = _partnerService;
    if (partners == null) return;
    if (payload['pairing'] != PairingCrypto.version) return;

    final commitment = payload['commitment'] as String? ?? '';
    final requesterKey = payload['publicKey'] as String? ?? '';
    final exchange = partners.findPendingExchange(commitment, asRequester: false);
    if (exchange == null || requesterKey.isEmpty) return;

    final senderCode = payload['senderCode'] as String? ?? '';
    if (PartnerService.normalizeCode(senderCode) !=
        PartnerService.normalizeCode(exchange.peerCode)) {
      return;
    }

    // Another device sharing this pairing code accepted first and its key
    // was the one used. Nothing this device holds can complete the exchange.
    if (payload['acceptKey'] != exchange.publicKey) {
      await partners.clearPendingExchanges(exchange.peerCode);
      return;
    }

    final PairingResult result;
    try {
      if (PairingCrypto.commitmentFor(requesterKey) != commitment) return;
      result = PairingCrypto.derive(
        privateKey: exchange.privateKey,
        requesterKey: requesterKey,
        accepterKey: exchange.publicKey,
        isRequester: false,
      );
    } on FormatException {
      return;
    }
    if (!PairingCrypto.proofsMatch(result.proof, payload['proof'] as String? ?? '')) {
      return;
    }

    final contact = partners.findContactByCode(exchange.peerCode);
    await partners.clearPendingExchanges(exchange.peerCode);
    if (contact == null) return;

    await partners.updateContact(contact.copyWith(
      pairingSecret: result.secret,
      verificationCode: result.verificationCode,
      lastSeen: DateTime.now(),
    ));
    notifyListeners();
  }

  /// Ties an identityMigrated message to the key it was sent under, so only
  /// someone holding the key shared with a contact can move that contact to
  /// a new code.
  static String identityMigrationProof(
      String secret, String deviceId, String oldCode, String newCode) {
    final message = utf8.encode('orders-app/identity-migrated|$deviceId|'
        '${PartnerService.normalizeCode(oldCode)}|${PartnerService.normalizeCode(newCode)}');
    return base64Encode(Hmac(sha256, utf8.encode(secret)).convert(message).bytes);
  }

  @visibleForTesting
  Future<void> handleIncomingSyncMessage(SyncMessage msg) async {
    await _handleSyncMessage(msg);
  }

  Future<void> _handleSyncMessage(SyncMessage msg) async {
    if (_isOwnMessage(msg)) return;
    if (!_isAddressedToMe(msg)) return;

    if (msg.id.isNotEmpty) {
      if (_processedMessageIds.contains(msg.id)) return;
      _processedMessageIds.add(msg.id);
      if (_processedMessageIds.length > 500) {
        _processedMessageIds.remove(_processedMessageIds.first);
      }
      _saveProcessedMessageIds();
    }

    // 1. Check if sender is blocked
    if (_partnerService?.isSenderBlocked(msg.senderId) == true) return;
    final payloadSenderCode = msg.payload['senderCode'] as String?;
    if (payloadSenderCode != null && payloadSenderCode.isNotEmpty) {
      if (_partnerService?.isSenderBlocked(payloadSenderCode) == true) return;
    }

    switch (msg.type) {
      case SyncMessageType.pairingRequest:
        _receivePairingRequest(
          msg.payload,
          fallbackSenderId: msg.senderId,
          timestamp: msg.timestamp,
          announce: true,
        );
        break;

      case SyncMessageType.pairingAccept:
        await _onPairingAccepted(msg.payload);
        break;

      case SyncMessageType.pairingConfirm:
        await _onPairingConfirmed(msg.payload);
        break;

      case SyncMessageType.pairingDecline:
        final senderCode = msg.payload['senderCode'] as String? ?? '';
        if (senderCode.isNotEmpty) {
          _partnerService?.removeIncomingRequest(senderCode);
        }
        break;

      case SyncMessageType.identityMigrated:
        final senderDeviceId = msg.payload['deviceId'] as String? ?? msg.senderId;
        final oldCode = msg.payload['oldPairingCode'] as String? ?? '';
        final newCode = msg.payload['newPairingCode'] as String? ?? '';
        final senderName = msg.payload['nickname'] as String? ?? msg.payload['senderName'] as String? ?? '';
        final proof = msg.payload['proof'] as String?;

        final migrating = _partnerService?.findContactForMigration(
          deviceId: senderDeviceId,
          oldCode: oldCode,
        );
        // Older builds send no proof; their code change is still followed.
        // A proof that does not check out is someone else speaking for them.
        if (migrating != null &&
            proof != null &&
            !PairingCrypto.proofsMatch(
                proof,
                identityMigrationProof(
                    migrating.pairingSecret, senderDeviceId, oldCode, newCode))) {
          break;
        }

        // Only the code and name are taken. Older builds also send their
        // personal secret, which used to replace the key this device shares
        // with them - handing that pairing the same key as every other
        // contact of theirs, and one they no longer encrypt to it with.
        if (newCode.isNotEmpty && migrating != null && _partnerService != null) {
          final updated = await _partnerService!.updateContactPairingIdentity(
            deviceId: senderDeviceId,
            oldCode: oldCode,
            newCode: newCode,
            newDisplayName: senderName,
          );

          if (updated) {
            await resubscribeAllTopics();
            notifyListeners();
            NotificationService.showGenericNotification(
              title: 'Partner Connection Updated',
              body: '${senderName.isNotEmpty ? senderName : "Partner"} refreshed their connection code. Link updated automatically.',
            );

            // Send back acknowledgement to the new channel
            try {
              final ackMsg = SyncMessage(
                type: SyncMessageType.identityMigratedAck,
                senderId: _deviceId,
                payload: {
                  'status': 'migrated_ack',
                  'partnerId': _deviceId,
                  'senderCode': _pairingCode,
                  'recipientCode': newCode,
                },
              );
              await sendDirectToTopic(newCode, migrating.pairingSecret, ackMsg);
            } catch (_) {}
          }
        }
        break;

      case SyncMessageType.identityMigratedAck:
        if (kDebugMode) print('Partner acknowledged identity migration: ${msg.senderId}');
        break;

      case SyncMessageType.chatMessage:
        final text = msg.payload['text'] as String? ?? '';
        final image = msg.payload['imageBase64'] as String?;
        final senderName = msg.payload['senderName'] as String? ?? 'Partner';
        final msgId = msg.payload['messageId'] as String? ?? msg.id;
        final senderCode = msg.payload['senderCode'] as String? ?? '';
        final packType = msg.payload['packType'] as String?;
        final packData = msg.payload['packData'] as String?;
        final packTitle = msg.payload['packTitle'] as String?;
        final packItemCount = (msg.payload['packItemCount'] as num?)?.toInt();
        final isEncryptedPack = msg.payload['isEncryptedPack'] as bool? ?? false;

        PartnerContact? contact = (senderCode.isNotEmpty ? _partnerService?.findContactByCode(senderCode) : null) ??
            _partnerService?.findContactById(msg.senderId);

        if (contact == null) return; // Do NOT auto-add unknown senders as contacts!
        final partnerId = contact.id;
        if (contact.isBlocked) return;

        final incomingMsg = ChatMessage(
          id: msgId,
          partnerId: partnerId,
          senderId: msg.senderId,
          senderName: senderName,
          text: text,
          imageBase64: image,
          timestamp: msg.timestamp,
          isOutgoing: false,
          isRead: _chatService?.activeChatPartnerId == partnerId,
          packType: packType,
          packData: packData,
          packTitle: packTitle,
          packItemCount: packItemCount,
          isEncryptedPack: isEncryptedPack,
        );

        _chatService?.addMessage(incomingMsg);
        if (_chatService?.activeChatPartnerId == partnerId) {
          _partnerService?.resetUnread(partnerId);
        } else {
          _partnerService?.incrementUnread(partnerId);
        }
        break;

      case SyncMessageType.chatEditMessage:
        final msgId = msg.payload['messageId'] as String? ?? '';
        final newText = msg.payload['newText'] as String? ?? '';
        final editedStr = msg.payload['editedTimestamp'] as String?;
        final editedTime = editedStr != null ? DateTime.tryParse(editedStr) : msg.timestamp;
        final senderCode = msg.payload['senderCode'] as String? ?? '';

        PartnerContact? contact = (senderCode.isNotEmpty ? _partnerService?.findContactByCode(senderCode) : null) ??
            _partnerService?.findContactById(msg.senderId);
        final partnerId = contact?.id ?? msg.senderId;

        if (msgId.isNotEmpty) {
          _chatService?.editMessage(partnerId, msgId, newText, editedTime: editedTime);
        }
        break;

      case SyncMessageType.chatDeleteMessage:
        final msgId = msg.payload['messageId'] as String? ?? '';
        final senderCode = msg.payload['senderCode'] as String? ?? '';

        PartnerContact? contact = (senderCode.isNotEmpty ? _partnerService?.findContactByCode(senderCode) : null) ??
            _partnerService?.findContactById(msg.senderId);
        final partnerId = contact?.id ?? msg.senderId;

        if (msgId.isNotEmpty) {
          _chatService?.deleteMessage(partnerId, msgId);
        }
        break;

      case SyncMessageType.chatReadReceipt:
        final partnerId = msg.payload['partnerId'] as String? ?? msg.senderId;
        _chatService?.markAsRead(partnerId);
        break;

      case SyncMessageType.dispatchOrder:
        try {
          final rawOrder = msg.payload['order'];
          final Map<String, dynamic> orderData = (rawOrder is Map)
              ? Map<String, dynamic>.from(rawOrder)
              : <String, dynamic>{};
          if (orderData.isEmpty) break;
          final order = OrderItem.fromJson(orderData);
          final senderCode = msg.payload['senderCode'] as String? ?? msg.senderId;
          final senderName = msg.payload['senderName'] as String? ?? 'Director';
          final senderId = msg.senderId;
          final activeOrderId = msg.payload['activeOrderId'] as String?;
          final isResend = msg.payload['isResend'] == true || msg.payload['forceAssign'] == true;

          String assignedId = activeOrderId ?? order.id;

          // 1. Check if this directive has already been handled (active, completed, reviewed, or dismissed)
          // The sender named this delivery, so that id is its identity. The
          // title must not veto: re-dispatching a task the player has done
          // before is the normal case, not a duplicate.
          final hasDeliveryId = activeOrderId != null && activeOrderId.isNotEmpty;
          final isAlreadyHandled = isDirectiveHandled(
            activeOrderId: activeOrderId,
            orderId: hasDeliveryId ? null : order.id,
            msgId: msg.id,
            title: order.title,
            matchTitle: !hasDeliveryId,
          );

          // 2. Check if this directive already exists on this device in any state
          final existingOrder = _engine.activeOrders.cast<ActiveOrder?>().firstWhere(
            (o) {
              if (o == null) return false;
              if (hasDeliveryId) return o.id == activeOrderId;
              if (order.id.isNotEmpty && (o.id == order.id || o.order.id == order.id)) return true;
              return o.order.title.trim().toLowerCase() == order.title.trim().toLowerCase();
            },
            orElse: () => null,
          );

          // 3. Check if this directive is currently actively running or under review
          final isAlreadyActive = existingOrder != null &&
              (existingOrder.status == OrderStatus.active ||
               existingOrder.status == OrderStatus.pending ||
               existingOrder.status == OrderStatus.underReview);

          // 4. Check if this exact delivery is already in completed history.
          //    Matched by id only — a title in the history just means the player
          //    has done this task before, which is no reason to refuse a new one.
          final alreadyInHistory = hasDeliveryId
              ? _engine.stats.history.any((h) => h.id == activeOrderId)
              : _engine.stats.history.any((h) =>
                  h.orderTitle.trim().toLowerCase() == order.title.trim().toLowerCase());

          // If Director explicitly re-sent and it's not currently running, unblock it!
          final shouldMount = (!isAlreadyActive && isResend) ||
              (existingOrder == null && !isAlreadyHandled && !alreadyInHistory);

          if (shouldMount) {
            // Remove previous suppression if this is a deliberate re-send
            if (isResend) {
              if (activeOrderId != null) _handledDirectiveIds.remove(activeOrderId);
              if (order.id.isNotEmpty) _handledDirectiveIds.remove(order.id);
              _handledDirectiveIds.remove('title_${order.title.trim().toLowerCase()}');
            }

            DateTime? parsedAssignedAt;
            if (msg.payload['assignedAt'] is String) {
              parsedAssignedAt = DateTime.tryParse(msg.payload['assignedAt'] as String);
            }

            // A scheduled self-draw now arrives down this same path, by push.
            // Hardcoding director-assigned here made it look as though a
            // director called "Scheduled Task" had set it: the self-verify
            // option disappeared, and submitting proof fell back to whichever
            // contact happened to be first in the list. There is nobody to
            // review a task you assigned yourself, so it runs on honour.
            final selfAssigned = msg.payload['assignedByDirector'] == false ||
                ActiveOrder.isSelfSender(senderId);
            final assigned = _engine.assignOrder(
              order,
              id: activeOrderId,
              assignedByDirector: !selfAssigned,
              assignedByPartnerCode: senderCode,
              assignedByPartnerId: senderId,
              assignedByPartnerName: senderName,
              assignedAt: parsedAssignedAt,
            );
            assignedId = assigned.id;
            markDirectiveHandled(
              activeOrderId: assigned.id,
              orderId: hasDeliveryId ? null : order.id,
              msgId: msg.id,
              title: hasDeliveryId ? null : order.title,
            );
            _incomingOrderController.add(assigned);
            // If this arrived by push while the app was closed, the background
            // isolate has already raised the notification. Announcing again
            // here would double up on exactly the arrivals the user is most
            // likely to be watching for.
            final announcedByPush = await PushService.wasAnnouncedByPush(msg.id);
            try {
              if (!announcedByPush) {
                NotificationService.showOrderDispatchedNotification(
                  title: order.title,
                  description: order.description,
                  assignerName: senderName,
                  rewardTokens: order.rewardTokens,
                );
              }
            } catch (_) {}
            try {
              SoundService.playAlarm();
            } catch (_) {}
          } else {
            // Already handled, active, or completed — retain status and suppress re-notification
            assignedId = existingOrder?.id ?? activeOrderId ?? order.id;
            markDirectiveHandled(
              activeOrderId: assignedId,
              orderId: hasDeliveryId ? null : order.id,
              msgId: msg.id,
              title: hasDeliveryId ? null : order.title,
            );
          }

          // Acknowledge receipt to Director immediately
          if (senderCode.isNotEmpty) {
            final ackMsg = SyncMessage(
              type: SyncMessageType.dispatchOrderAck,
              senderId: _deviceId,
              payload: {
                'activeOrderId': assignedId,
                'orderId': order.id,
                'orderTitle': order.title,
                'senderCode': _pairingCode,
                'senderName': _nickname.isNotEmpty ? _nickname : 'Submissive',
              },
            );
            final contact = _partnerService?.findContactByCode(senderCode) ??
                _partnerService?.findContactById(senderId);
            sendDirectToTopic(
              senderCode,
              contact?.pairingSecret ?? _pairingSecret,
              ackMsg,
              relayHost: contact != null && contact.customRelayHost.isNotEmpty ? contact.customRelayHost : _customRelayHost,
            );
          }

          // Force immediate state broadcast
          _doBroadcastNow();
        } catch (e) {
          if (kDebugMode) print('Error processing dispatchOrder: $e');
        }
        break;

      case SyncMessageType.dispatchOrderAck:
        try {
          final activeOrderId = msg.payload['activeOrderId'] as String?;
          final orderId = msg.payload['orderId'] as String?;
          final orderTitle = msg.payload['orderTitle'] as String?;

          if (activeOrderId != null && activeOrderId.isNotEmpty) {
            _confirmedOnPlayerOrderIds.add(activeOrderId);
          }
          if (orderId != null && orderId.isNotEmpty) {
            _confirmedOnPlayerOrderIds.add(orderId);
          }
          if (orderTitle != null && orderTitle.isNotEmpty) {
            _confirmedOnPlayerOrderIds.add(orderTitle.trim().toLowerCase());
          }
          _saveConfirmedOrders();
          notifyListeners();
        } catch (e) {
          if (kDebugMode) print('Error processing dispatchOrderAck: $e');
        }
        break;

      case SyncMessageType.orderStatusUpdate:
        try {
          final activeOrderId = msg.payload['activeOrderId'] as String?;
          final statusStr = msg.payload['status'] as String?;
          final orderTitle = msg.payload['orderTitle'] as String? ?? 'Directive';
          final orderId = msg.payload['orderId'] as String? ?? '';
          final reason = msg.payload['reason'] as String?;
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          final statusSenderCode = msg.payload['senderCode'] as String? ?? '';

          // The sender's dispatch, by id. Matching by title marked other
          // players' tasks of the same name as failed, cleared or completed.
          bool isTheirs(ActiveOrder o) {
            if (activeOrderId != null && activeOrderId.isNotEmpty) return o.id == activeOrderId;
            if (!_isHeldBy(o, statusSenderCode)) return false;
            return (orderId.isNotEmpty && o.order.id == orderId) ||
                o.order.title.toLowerCase() == orderTitle.toLowerCase();
          }

          if (statusStr == 'failed') {
            final idx = _remoteActiveOrders.indexWhere(isTheirs);
            if (idx != -1) {
              _remoteActiveOrders[idx] = _remoteActiveOrders[idx].copyWith(
                status: OrderStatus.failed,
                directorNote: reason ?? 'Failed / Forfeited by Player',
                completedAt: DateTime.now(),
              );
              _saveDirectorDispatchedOrders();
            }
            NotificationService.showOrderFailedNotification(
              title: orderTitle,
              playerName: senderName,
              reason: reason,
            );
            try {
              SoundService.playAlarm();
            } catch (_) {}
            notifyListeners();
          } else if (statusStr == 'recalled') {
            // The recalled dispatch, by id. Matching the template id or title
            // removed every task with that name - whoever had assigned it,
            // scheduled and self-drawn tasks included. A recall without an id
            // (older director builds) is still honoured, but only for tasks
            // that same director assigned.
            final recallerCode = PartnerService.normalizeCode(msg.payload['senderCode'] as String? ?? '');
            bool recalled(ActiveOrder o) {
              if (activeOrderId != null && activeOrderId.isNotEmpty) return o.id == activeOrderId;
              if (!o.assignedByDirector || recallerCode.isEmpty) return false;
              if (PartnerService.normalizeCode(o.assignedByPartnerCode ?? '') != recallerCode) return false;
              return (orderId.isNotEmpty && o.order.id == orderId) ||
                  (orderTitle.isNotEmpty &&
                      o.order.title.trim().toLowerCase() == orderTitle.trim().toLowerCase());
            }

            final matchingIds = [
              ..._engine.activeOrders.where(recalled).map((o) => o.id),
              ..._engine.underReviewOrders.where(recalled).map((o) => o.id),
            ].toSet();
            if (matchingIds.isEmpty) break;

            for (final id in matchingIds) {
              _engine.removeActiveOrder(id);
            }

            try {
              NotificationService.showProofReviewedNotification(
                title: orderTitle.isNotEmpty ? orderTitle : 'Directive',
                approved: false,
                reviewerName: '$senderName (Directive Recalled)',
              );
            } catch (_) {}

            broadcastPlayerState();
            notifyListeners();
          } else if (statusStr == 'emergencyCleared' || statusStr == 'cleared') {
            final idx = _remoteActiveOrders.indexWhere(isTheirs);
            if (idx != -1) {
              _remoteActiveOrders[idx] = _remoteActiveOrders[idx].copyWith(
                status: OrderStatus.emergencyCleared,
                directorNote: reason ?? 'Emergency Cleared by ${senderName.isNotEmpty ? senderName : "Submissive"}',
              );
              _saveDirectorDispatchedOrders();
            }
            if (idx != -1) {
              _confirmedOnPlayerOrderIds.remove(_remoteActiveOrders[idx].id);
            }
            _saveConfirmedOrders();

            NotificationService.showGenericNotification(
              title: 'Directive Emergency Cleared',
              body: '${senderName.isNotEmpty ? senderName : "Submissive"} emergency-cleared "$orderTitle".',
            );
            try {
              SoundService.playAlertSound();
            } catch (_) {}
            notifyListeners();
          } else if (statusStr == 'completed') {
            _remoteActiveOrders.removeWhere(isTheirs);
            _saveDirectorDispatchedOrders();
            notifyListeners();
          }
        } catch (e) {
          if (kDebugMode) print('Error processing orderStatusUpdate: $e');
        }
        break;

      case SyncMessageType.submitProof:
        // Only Director / Dominant role processes and alerts on incoming submitted proofs
        if (_role != ConnectionRole.director) {
          break;
        }
        try {
          if (msg.payload['activeOrder'] != null) {
            final submitterCode = PartnerService.normalizeCode(msg.payload['senderCode'] as String? ?? '');
            final order = ActiveOrder.fromJson(msg.payload['activeOrder'] as Map<String, dynamic>)
                .copyWith(heldByCode: submitterCode.isNotEmpty ? submitterCode : null);
            // Only the submitter's own copy is replaced. Matching any task with
            // the same title filed one player's proof over another's.
            bool sameTask(ActiveOrder o) =>
                o.id == order.id ||
                (submitterCode.isNotEmpty &&
                    _isHeldBy(o, submitterCode) &&
                    ((o.order.id.isNotEmpty && o.order.id == order.order.id) ||
                        o.order.title.trim().toLowerCase() == order.order.title.trim().toLowerCase()));
            _remoteActiveOrders.removeWhere(sameTask);
            _remoteReviewOrders.removeWhere(sameTask);
            _remoteReviewOrders.insert(0, order);
            _saveDirectorDispatchedOrders();

            // Track who sent the proof so we can route approval/rejection back
            final proofSenderCode = msg.payload['senderCode'] as String?;
            final proofSenderId = msg.payload['senderId'] as String?;
            if (proofSenderCode != null && proofSenderCode.isNotEmpty) {
              _remoteReviewSenderCode[order.id] = proofSenderCode;
            }
            if (proofSenderId != null && proofSenderId.isNotEmpty) {
              _remoteReviewSenderId[order.id] = proofSenderId;
            }

            final senderName = _partnerService?.findContactByCode(proofSenderCode ?? '')?.displayName ??
                _partnerService?.findContactById(proofSenderId ?? '')?.displayName;

            final hasActionTimer = order.order.durationType == DurationType.actionTimer ||
                order.order.durationType == DurationType.actionWithDeadline;
            final isIncompleteTimer = hasActionTimer && !order.isActionTimerFinished && order.actionSecondsRemaining > 0;

            NotificationService.showProofSubmittedNotification(
              title: order.order.title,
              senderName: senderName,
              isIncompleteTimer: isIncompleteTimer,
              secondsRemaining: isIncompleteTimer ? order.actionSecondsRemaining : null,
            );
            SoundService.playAlarm();

            notifyListeners();
          }
        } catch (_) {}
        requestStateFromPlayer();
        break;

      case SyncMessageType.approveProof:
        final activeOrderId = msg.payload['activeOrderId'] as String;
        final note = msg.payload['directorNote'] as String?;
        _engine.approveProof(activeOrderId, directorNote: note);
        try {
          final approvedOrder = _engine.completedOrders.firstWhere(
            (o) => o.id == activeOrderId,
            orElse: () => _engine.activeOrders.firstWhere((o) => o.id == activeOrderId),
          );
          NotificationService.showProofReviewedNotification(
            title: approvedOrder.order.title,
            approved: true,
            reviewerName: approvedOrder.assignedByPartnerName,
            tokensAwarded: approvedOrder.order.rewardTokens,
          );
          SoundService.playAlarm();
        } catch (_) {}
        broadcastPlayerState();
        break;

      case SyncMessageType.rejectProof:
        final activeOrderId = msg.payload['activeOrderId'] as String;
        final reason = msg.payload['reason'] as String? ?? 'Rejected by Director';
        final returnToQueue = msg.payload['returnToQueue'] == true;

        if (returnToQueue) {
          _engine.returnProofToQueue(activeOrderId, reason: reason);
          try {
            final returnedOrder = _engine.activeOrders.firstWhere((o) => o.id == activeOrderId);
            NotificationService.showProofReviewedNotification(
              title: returnedOrder.order.title,
              approved: false,
              reviewerName: '${returnedOrder.assignedByPartnerName ?? "Director"} (Returned to Queue - Try Again)',
            );
            SoundService.playAlarm();
          } catch (_) {}
        } else {
          _engine.rejectProof(activeOrderId, reason: reason, penalize: true);
          try {
            final rejectedOrder = _engine.activeOrders.firstWhere((o) => o.id == activeOrderId);
            NotificationService.showProofReviewedNotification(
              title: rejectedOrder.order.title,
              approved: false,
              reviewerName: '${rejectedOrder.assignedByPartnerName ?? "Director"} (Penalized -${rejectedOrder.order.penaltyTokens} Tokens)',
            );
            SoundService.playAlarm();
          } catch (_) {}
        }
        broadcastPlayerState();
        break;

      case SyncMessageType.adjustTokens:
        final delta = (msg.payload['delta'] as num?)?.toInt() ?? 0;
        final reason = msg.payload['reason'] as String? ?? 'Director Adjustment';
        _engine.adjustTokens(delta, reason);
        broadcastPlayerState();
        break;

      case SyncMessageType.syncPacks:
        final packData = msg.payload['pack'] as Map<String, dynamic>;
        final pack = OrderPack.fromJson(packData);
        _engine.addPack(pack);
        broadcastPlayerState();
        break;

      case SyncMessageType.requestState:
        broadcastPlayerState();
        break;

      case SyncMessageType.sendState:
        try {
          // Who is reporting. Older player builds do not say, and an id lookup
          // fails on the side that sent the pairing request, so with a single
          // player the report is theirs by elimination. With several and no
          // way to tell, the report is merged without clearing anything:
          // guessing is what marked one player's tasks as emergency-cleared
          // whenever another player synced.
          var reporter = PartnerService.normalizeCode(msg.payload['senderCode'] as String? ?? '');
          if (reporter.isEmpty) {
            reporter = PartnerService.normalizeCode(
                _contactFor(id: msg.senderId)?.pairingCode ?? _onlyPlayer()?.pairingCode ?? '');
          }
          final attributable = reporter.isNotEmpty;
          // Unattributed but with at most one player contact, there is nobody
          // else the report could be about, so it is treated as covering
          // every directive - which is how a single player always worked.
          final soleSource = !attributable && _players().length <= 1;
          ActiveOrder tag(ActiveOrder o) => attributable ? o.copyWith(heldByCode: reporter) : o;
          bool mine(ActiveOrder o) => attributable ? _isHeldBy(o, reporter) : soleSource;
          bool sameTask(ActiveOrder a, ActiveOrder b) =>
              a.id == b.id ||
              (mine(a) &&
                  ((a.order.id.isNotEmpty && b.order.id.isNotEmpty && a.order.id == b.order.id) ||
                      a.order.title.trim().toLowerCase() == b.order.title.trim().toLowerCase()));

          final tokens = (msg.payload['tokens'] as num?)?.toInt() ?? 0;
          final streak = (msg.payload['streak'] as num?)?.toInt() ?? 0;
          _remoteTokens = tokens;
          _remoteStreak = streak;
          if (attributable) {
            _remoteTokensByCode[reporter] = tokens;
            _remoteStreakByCode[reporter] = streak;
          }

          if (msg.payload['underReviewOrders'] is List) {
            final incomingReviews = (msg.payload['underReviewOrders'] as List)
                .map((e) => tag(ActiveOrder.fromJson(e as Map<String, dynamic>)))
                .toList();

            // State omits proof images to stay small; keep the ones the proof
            // submission itself delivered.
            final List<ActiveOrder> preservedReviews = [];
            for (final inRev in incomingReviews) {
              final existingIdx = _remoteReviewOrders.indexWhere((r) => sameTask(r, inRev));
              if (existingIdx != -1 && (inRev.proofImageBase64 == null || inRev.proofImageBase64!.isEmpty)) {
                final existing = _remoteReviewOrders[existingIdx];
                preservedReviews.add(inRev.copyWith(
                  proofImageBase64: existing.proofImageBase64,
                  submissionProof: inRev.submissionProof ?? existing.submissionProof,
                ));
              } else {
                preservedReviews.add(inRev);
              }
            }

            // Replace this player's reviews; every other player's stay put.
            _remoteReviewOrders = (attributable || soleSource)
                ? [
                    ..._remoteReviewOrders.where((r) => !mine(r) && !preservedReviews.any((p) => p.id == r.id)),
                    ...preservedReviews,
                  ]
                : [
                    ..._remoteReviewOrders.where((r) => !preservedReviews.any((p) => p.id == r.id)),
                    ...preservedReviews,
                  ];

            for (final rev in preservedReviews) {
              _remoteActiveOrders.removeWhere((o) => sameTask(o, rev));
            }
          }

          if (msg.payload['activeOrders'] is List) {
            final incomingRaw = (msg.payload['activeOrders'] as List)
                .map((e) => tag(ActiveOrder.fromJson(e as Map<String, dynamic>)))
                .toList();

            final List<ActiveOrder> incomingActive = [];
            for (final inO in incomingRaw) {
              if (inO.status == OrderStatus.underReview) continue;
              if (_remoteReviewOrders.any((r) => sameTask(r, inO))) continue;
              // Recalled here but still on their dashboard: tell them again.
              if (isOrderRecalled(inO)) {
                final recipient = _contactFor(code: attributable ? reporter : null);
                if (recipient != null) {
                  final recallMsg = SyncMessage(
                    type: SyncMessageType.orderStatusUpdate,
                    senderId: _deviceId,
                    payload: {
                      'activeOrderId': inO.id,
                      'orderId': inO.order.id,
                      'orderTitle': inO.order.title,
                      'status': 'recalled',
                      'senderCode': _pairingCode,
                    },
                  );
                  _sendToContact(recipient, recallMsg);
                }
                continue;
              }
              incomingActive.add(inO);
            }

            final List<ActiveOrder> mergedList = [];
            for (final local in _remoteActiveOrders) {
              if (local.status == OrderStatus.underReview) continue;
              if (isOrderRecalled(local)) continue;
              if (_remoteReviewOrders.any((r) => sameTask(r, local))) continue;

              final isPresentOnPlayer = incomingActive.any((inO) => sameTask(local, inO));

              // Missing from this player's report means this player cleared it
              // - but only for tasks this player holds. Another player's tasks
              // are, of course, missing from this report.
              if (!isPresentOnPlayer &&
                  mine(local) &&
                  isOrderConfirmedOnPlayer(local) &&
                  local.status != OrderStatus.failed &&
                  local.status != OrderStatus.cancelled &&
                  local.status != OrderStatus.emergencyCleared) {
                mergedList.add(local.copyWith(
                  status: OrderStatus.emergencyCleared,
                  directorNote: 'Emergency Cleared by Submissive',
                ));
                _confirmedOnPlayerOrderIds.remove(local.id);
              } else {
                mergedList.add(local);
              }
            }

            for (final incoming in incomingActive) {
              final existingIdx = mergedList.indexWhere((o) => sameTask(o, incoming));
              if (existingIdx != -1) {
                // Freshest progress from the player who holds it.
                mergedList[existingIdx] = incoming;
              } else {
                mergedList.add(incoming);
              }
              _confirmedOnPlayerOrderIds.add(incoming.id);
            }

            _remoteActiveOrders = mergedList;
            _saveConfirmedOrders();
          }

          if (msg.payload['underReviewOrders'] is List) {
            for (final rev in _remoteReviewOrders.where(mine)) {
              _confirmedOnPlayerOrderIds.add(rev.id);
            }
            _saveConfirmedOrders();
          }

          if (msg.payload['pendingRedemptions'] is List) {
            _remotePendingRedemptions = (msg.payload['pendingRedemptions'] as List)
                .map((e) => ActiveRedemption.fromJson(e as Map<String, dynamic>))
                .toList();
            if (attributable) _remoteRedemptionsByCode[reporter] = _remotePendingRedemptions;
          }

          if (msg.payload['activeQuest'] is Map) {
            try {
              final activeQuestMap = Map<String, dynamic>.from(msg.payload['activeQuest'] as Map);
              final activeQuest = ActiveQuest.fromJson(activeQuestMap);
              _questService?.updateRemotePlayerQuestFromState(msg.senderId, activeQuest);
            } catch (e) {
              if (kDebugMode) print('Error parsing activeQuest from remote state: $e');
            }
          }

          _saveDirectorDispatchedOrders();
          notifyListeners();
        } catch (e) {
          if (kDebugMode) print('Error parsing remote state: $e');
        }
        break;

      case SyncMessageType.ping:
        if (_role == ConnectionRole.player) {
          broadcastPlayerState();
        } else {
          sendMessage(SyncMessage(type: SyncMessageType.pong, senderId: _deviceId));
        }
        break;

      case SyncMessageType.dispatchQuest:
        try {
          final rawQuest = msg.payload['quest'];
          final Map<String, dynamic> questData = (rawQuest is Map)
              ? Map<String, dynamic>.from(rawQuest)
              : <String, dynamic>{};
          final quest = Quest.fromJson(questData);
          final senderName = msg.payload['senderName'] as String? ?? 'Director';
          final senderCode = msg.payload['senderCode'] as String? ?? '';

          _questService?.assignQuestFromDirector(
            quest,
            directorName: senderName,
            directorCode: senderCode,
          );

          // Acknowledge receipt to Director immediately
          if (senderCode.isNotEmpty) {
            final ackMsg = SyncMessage(
              type: SyncMessageType.dispatchQuestAck,
              senderId: _deviceId,
              payload: {
                'questId': quest.id,
                'questTitle': quest.title,
                'senderCode': _pairingCode,
                'senderName': _nickname.isNotEmpty ? _nickname : 'Submissive',
              },
            );
            final contact = _partnerService?.findContactByCode(senderCode) ??
                _partnerService?.findContactById(msg.senderId);
            sendDirectToTopic(
              senderCode,
              contact?.pairingSecret ?? _pairingSecret,
              ackMsg,
              relayHost: contact?.customRelayHost.isNotEmpty == true ? contact!.customRelayHost : _customRelayHost,
            );
          }

          try {
            NotificationService.showOrderDispatchedNotification(
              title: 'Quest: ${quest.title}',
              description: '${quest.steps.length} chained directives assigned by $senderName. (${quest.totalPotentialTokens} total tokens)',
              assignerName: senderName,
              rewardTokens: quest.bonusTokensOnComplete,
            );
          } catch (_) {}
          try {
            SoundService.playAlarm();
          } catch (_) {}
          broadcastPlayerState();
        } catch (e) {
          if (kDebugMode) print('Error handling dispatchQuest: $e');
        }
        break;

      case SyncMessageType.dispatchQuestAck:
        try {
          final questId = msg.payload['questId'] as String? ?? '';
          if (questId.isNotEmpty) {
            _confirmedOnPlayerQuestIds.add(questId);
          }
          final questTitle = msg.payload['questTitle'] as String?;
          if (questTitle != null && questTitle.isNotEmpty) {
            _confirmedOnPlayerQuestIds.add(questTitle.trim().toLowerCase());
          }
          _saveConfirmedQuests();
          notifyListeners();
        } catch (e) {
          if (kDebugMode) print('Error processing dispatchQuestAck: $e');
        }
        break;

      case SyncMessageType.questStepCompleted:
        try {
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          final questTitle = msg.payload['questTitle'] as String? ?? 'Quest';
          final stepIndex = (msg.payload['stepIndex'] as num?)?.toInt() ?? 0;
          final stepTitle = msg.payload['stepTitle'] as String? ?? 'Step';
          final totalSteps = (msg.payload['totalSteps'] as num?)?.toInt() ?? 1;

          _questService?.updateRemotePlayerQuestProgress(
            senderId: msg.senderId,
            questId: msg.payload['questId'] as String? ?? '',
            questTitle: questTitle,
            stepIndex: stepIndex,
            stepTitle: stepTitle,
            totalSteps: totalSteps,
          );

          NotificationService.showProofReviewedNotification(
            title: '$questTitle (Step ${stepIndex + 1}/$totalSteps: $stepTitle)',
            approved: true,
            reviewerName: senderName,
            tokensAwarded: (msg.payload['tokensAwarded'] as num?)?.toInt(),
          );
        } catch (_) {}
        break;

      case SyncMessageType.questCompleted:
        try {
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          final questTitle = msg.payload['questTitle'] as String? ?? 'Quest';
          final bonusTokens = (msg.payload['bonusTokens'] as num?)?.toInt() ?? 0;

          _questService?.markRemotePlayerQuestCompleted(
            msg.senderId,
            msg.payload['questId'] as String? ?? '',
          );

          NotificationService.showProofReviewedNotification(
            title: 'CONQUERED: $questTitle',
            approved: true,
            reviewerName: senderName,
            tokensAwarded: bonusTokens,
          );
          SoundService.playAlarm();
        } catch (_) {}
        break;

      case SyncMessageType.pong:
        break;

      case SyncMessageType.featureHello:
        await _onFeatureHello(msg);
        break;

      case SyncMessageType.dispatchTaskList:
      case SyncMessageType.taskListState:
      case SyncMessageType.taskListProof:
      case SyncMessageType.taskListReview:
      case SyncMessageType.taskListControl:
        await _onTaskListMessage(msg);
        break;

      case SyncMessageType.timerShare:
        await _onTimerShare(msg);
        break;

      case SyncMessageType.timerChanged:
        await _onTimerChanged(msg);
        break;

      case SyncMessageType.timerDeclined:
        await _onTimerDeclined(msg);
        break;

      case SyncMessageType.toyStatus:
        await _onToyStatus(msg);
        break;

      default:
        break;
    }
  }

  /// Sends a specific completed proof to director for immediate review
  Future<bool> sendProofForReview(ActiveOrder activeOrder, {PartnerContact? targetPartner}) async {
    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.player ? 'Submissive' : 'Player');

    final msg = SyncMessage(
      id: Uuid().v4(),
      type: SyncMessageType.submitProof,
      senderId: _deviceId,
      payload: {
        'activeOrder': activeOrder.toJson(),
        'senderCode': _pairingCode,
        'senderId': _deviceId,
        'senderName': myDisplayName,
      },
    );

    // 1. If explicit targetPartner passed or assigned by a specific director partner
    PartnerContact? partner = targetPartner;
    if (partner == null && activeOrder.assignedByPartnerId != null && activeOrder.assignedByPartnerId!.isNotEmpty) {
      partner = _partnerService?.findContactById(activeOrder.assignedByPartnerId!);
    }
    if (partner == null && activeOrder.assignedByPartnerCode != null && activeOrder.assignedByPartnerCode!.isNotEmpty) {
      partner = _partnerService?.findContactByCode(activeOrder.assignedByPartnerCode!);
    }

    if (partner != null) {
      if (partner.isSelf) {
        // Self-assigned directive: nothing to send over remote relay
        return true;
      }
      if (partner.pairingCode.isNotEmpty) {
        return await sendDirectToTopic(
          partner.pairingCode,
          partner.pairingSecret,
          msg,
          relayHost: partner.customRelayHost.isNotEmpty ? partner.customRelayHost : _customRelayHost,
        );
      }
    }

    if (activeOrder.assignedByPartnerCode != null && activeOrder.assignedByPartnerCode!.isNotEmpty) {
      final clean = PartnerService.normalizeCode(activeOrder.assignedByPartnerCode!);
      if (clean.isNotEmpty && clean != PartnerService.normalizeCode(_pairingCode)) {
        return await sendDirectToTopic(
          activeOrder.assignedByPartnerCode!,
          _pairingSecret,
          msg,
        );
      }
    }

    // No further fallbacks. Proof - photos included - used to go next to the
    // selected partner, and failing that to every director contact. A proof
    // with no known reviewer is not sent anywhere.
    return false;
  }

  /// Throttled broadcast: enforces minimum interval between state broadcasts
  /// to avoid flooding relay servers and hitting rate limits.
  void broadcastPlayerState() {
    final now = DateTime.now();
    if (_lastBroadcastTime != null &&
        now.difference(_lastBroadcastTime!) < _broadcastMinInterval) {
      // Too soon — schedule a deferred broadcast if one isn't already pending
      _broadcastDebounceTimer?.cancel();
      _broadcastDebounceTimer = Timer(_broadcastMinInterval, () {
        _doBroadcastNow();
      });
      return;
    }
    _doBroadcastNow();
  }

  /// Immediate broadcast: sends state now without throttle checks.
  /// Used by explicit user actions (proof submit, dispatch response, etc.)
  void _doBroadcastNow() {
    _lastBroadcastTime = DateTime.now();
    _broadcastDebounceTimer?.cancel();

    SyncMessage stateFor(PartnerContact? director) {
      // Each director is sent the tasks they assigned, and nothing else. The
      // whole dashboard - every director's tasks, self-assigned ones, and the
      // notes submitted as proof - used to go to every director, and was also
      // published on this device's own topic, which every contact reads.
      bool theirs(ActiveOrder o) {
        if (director == null) return true; // local socket: one known peer
        if (!o.assignedByDirector) return false;
        final code = PartnerService.normalizeCode(o.assignedByPartnerCode ?? '');
        return (code.isNotEmpty && code == PartnerService.normalizeCode(director.pairingCode)) ||
            (o.assignedByPartnerId != null && o.assignedByPartnerId == director.id);
      }

      final quest = _questService?.activeQuest;
      final questCode = PartnerService.normalizeCode(quest?.assignedByPartnerCode ?? '');
      final shareQuest = quest != null &&
          (director == null ||
              questCode.isEmpty ||
              questCode == PartnerService.normalizeCode(director.pairingCode));

      return SyncMessage(
        id: Uuid().v4(),
        type: SyncMessageType.sendState,
        senderId: _deviceId,
        payload: {
          'senderCode': _pairingCode,
          'tokens': _engine.stats.tokens,
          'streak': _engine.stats.currentStreakDays,
          'score': _engine.stats.disciplineScore,
          'activeOrders': _engine.currentRunningOrders.where(theirs).map((o) => o.toStateJson()).toList(),
          'underReviewOrders': _engine.underReviewOrders.where(theirs).map((o) => o.toStateJson()).toList(),
          'pendingRedemptions': _engine.pendingRedemptions.map((r) => r.toJson()).toList(),
          if (shareQuest) 'activeQuest': quest.toJson(),
        },
      );
    }

    // Local socket transports are a single, known peer.
    sendToLocalSocketOnly(stateFor(null));

    final dominants = _partnerService?.unblockedContacts
            .where((c) => c.role == PartnerRole.dominant && !c.isSelf && c.pairingCode.isNotEmpty)
            .toList() ??
        [];
    if (dominants.isNotEmpty) {
      for (final partner in dominants) {
        _sendToContact(partner, stateFor(partner));
      }
    } else {
      final active = _partnerService?.activePartner;
      if (active != null && !active.isSelf && active.pairingCode.isNotEmpty) {
        _sendToContact(active, stateFor(active));
      }
    }
  }

  void requestStateFromPlayer({PartnerContact? targetPartner}) {
    final msg = SyncMessage(
      id: Uuid().v4(),
      type: SyncMessageType.requestState,
      senderId: _deviceId,
    );

    if (targetPartner != null) {
      sendDirectToTopic(
        targetPartner.pairingCode,
        targetPartner.pairingSecret,
        msg,
        relayHost: targetPartner.customRelayHost.isNotEmpty ? targetPartner.customRelayHost : _customRelayHost,
      );
      return;
    }

    final submissives = _partnerService?.unblockedContacts
        .where((c) => c.role == PartnerRole.submissive)
        .toList() ?? [];
    if (submissives.isNotEmpty) {
      for (final partner in submissives) {
        sendDirectToTopic(
          partner.pairingCode,
          partner.pairingSecret,
          msg,
          relayHost: partner.customRelayHost.isNotEmpty ? partner.customRelayHost : _customRelayHost,
        );
      }
      return;
    }

    final active = _partnerService?.activePartner;
    if (active != null) {
      sendDirectToTopic(
        active.pairingCode,
        active.pairingSecret,
        msg,
        relayHost: active.customRelayHost.isNotEmpty ? active.customRelayHost : _customRelayHost,
      );
    }
  }

  /// Asynchronous message dispatcher that prevents socket starvation
  Future<bool> sendMessageAsync(SyncMessage msg) async {
    try {
      final jsonStr = msg.encode();
      final payload = _pairingSecret.isNotEmpty
          ? EncryptionHelper.encryptString(jsonStr, _pairingSecret)
          : jsonStr;

      if (_transport == ConnectionTransport.cloudRelay) {
        if (_pairingCode.isEmpty) return false;
        final topic = _getHashedTopic(_pairingCode);
        _recordOutboundCode('SELF:${PartnerService.normalizeCode(_pairingCode)}');
        final url = Uri.parse('https://$_customRelayHost/$topic');
        final req = await _httpClient.postUrl(url).timeout(const Duration(seconds: 8));

        if (payload.length > 3500) {
          req.headers.set('X-Filename', 'payload.bin');
          req.headers.contentType = ContentType.binary;
          req.headers.set('X-Title', 'OrdersApp');
          req.add(utf8.encode(payload));
        } else {
          req.headers.contentType = ContentType.text;
          req.headers.set('X-Title', 'OrdersApp');
          req.write(payload);
        }

        final res = await req.close().timeout(const Duration(seconds: 8));
        await res.drain();
        return res.statusCode == 200;
      } else if (_socket != null && _status == ConnectionStatus.connected) {
        _socket!.add(payload);
        return true;
      }
      return false;
    } catch (e) {
      if (kDebugMode) print('Failed to send sync message: $e');
      return false;
    }
  }

  /// Sends a command to connected peer (via HTTPS POST relay or direct WebSocket)
  bool sendMessage(SyncMessage msg) {
    sendMessageAsync(msg);
    return true;
  }

  final WorkerSocketService _hub = WorkerSocketService();

  /// Codes that outbound relay messages were addressed to, oldest first.
  /// A `SELF:` entry marks an undirected publish to our own topic.
  @visibleForTesting
  final List<String> debugSentToCodes = [];

  /// Directed messages as sent, addressed. Lets tests check what each
  /// recipient was given, not just who received something.
  @visibleForTesting
  final List<SyncMessage> debugSentMessages = [];

  void _recordOutboundCode(String code) {
    debugSentToCodes.add(code);
    if (debugSentToCodes.length > 50) debugSentToCodes.removeAt(0);
  }

  /// Delivers [msg] over a live local socket only, never the cloud relay.
  ///
  /// [sendMessage] on the cloud relay publishes to *our own* topic, which every
  /// contact subscribes to in order to receive our state broadcasts. Using it to
  /// "also" deliver an already-targeted message therefore republished that
  /// message to the entire contact list: a directive meant for one partner
  /// arrived on every other partner's dashboard as well. Directed sends go
  /// through [sendDirectToTopic]; this covers only the local-socket transports,
  /// where no such fan-out exists.
  bool sendToLocalSocketOnly(SyncMessage msg) {
    if (_transport == ConnectionTransport.cloudRelay) return false;
    return sendMessage(msg);
  }

  /// Whether [msg] was addressed to this device.
  ///
  /// Messages with no target are undirected broadcasts (or come from a build
  /// predating addressing) and are still accepted; a target that names someone
  /// else is dropped even though it arrived on a topic we subscribe to.
  bool _isAddressedToMe(SyncMessage msg) {
    final target = msg.targetCode;
    if (target == null || target.isEmpty) return true;
    final clean = PartnerService.normalizeCode(target);
    if (clean.isEmpty) return true;
    if (clean == PartnerService.normalizeCode(_pairingCode)) return true;
    // A code we have since migrated away from is still legitimately ours.
    return _pastPairingCodes.contains(clean);
  }

  /// Director command helpers with targeted routing
  bool dispatchOrderToPlayer(
    OrderItem order, {
    PartnerContact? targetPartner,
    DateTime? assignedAt,
  }) {
    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Dominant');

    final assignedId = const Uuid().v4();
    _recalledOrderIds.remove(assignedId);
    if (order.id.isNotEmpty) _recalledOrderIds.remove(order.id);
    _recalledOrderTitles.remove(order.title.trim().toLowerCase());
    _saveRecalledOrders();

    // 0. Direct to Self (This Device)
    if (targetPartner != null && targetPartner.isSelf) {
      final assigned = _engine.assignOrder(
        order,
        id: assignedId,
        assignedByDirector: true,
        assignedByPartnerCode: _pairingCode,
        assignedByPartnerId: PartnerContact.selfId,
        assignedByPartnerName: myDisplayName.isNotEmpty ? '$myDisplayName (Self)' : 'Self (Director)',
        assignedAt: assignedAt,
      );
      _remoteActiveOrders.removeWhere(
        (o) => o.id == assigned.id || (o.order.title == order.title && o.assignedByPartnerId == PartnerContact.selfId),
      );
      _remoteActiveOrders.insert(0, assigned);
      _confirmedOnPlayerOrderIds.add(assignedId);
      if (order.id.isNotEmpty) _confirmedOnPlayerOrderIds.add(order.id);
      _confirmedOnPlayerOrderIds.add(order.title.trim().toLowerCase());
      _saveConfirmedOrders();
      _saveDirectorDispatchedOrders();
      try {
        NotificationService.showOrderDispatchedNotification(
          title: order.title,
          description: order.description,
          assignerName: myDisplayName.isNotEmpty ? '$myDisplayName (Self)' : 'Self (Director)',
          rewardTokens: order.rewardTokens,
        );
      } catch (_) {}
      try {
        SoundService.playAlarm();
      } catch (_) {}
      notifyListeners();
      return true;
    }

    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.dispatchOrder,
      senderId: _deviceId,
      payload: {
        'order': order.toJson(),
        'activeOrderId': assignedId,
        'senderCode': _pairingCode,
        'senderId': _deviceId,
        'senderName': myDisplayName,
        if (assignedAt != null) 'assignedAt': assignedAt.toIso8601String(),
      },
    );

    bool dispatched = false;

    // 1. Direct to selected partner contact if explicitly targeted
    if (targetPartner != null && !targetPartner.isSelf && targetPartner.pairingCode.isNotEmpty) {
      sendDirectToTopic(
        targetPartner.pairingCode,
        targetPartner.pairingSecret,
        msg,
        relayHost: targetPartner.customRelayHost.isNotEmpty ? targetPartner.customRelayHost : _customRelayHost,
      );
      dispatched = true;
    } else {
      // 2. Direct to active partner contact
      final active = _partnerService?.activePartner;
      if (active != null && active.pairingCode.isNotEmpty) {
        sendDirectToTopic(
          active.pairingCode,
          active.pairingSecret,
          msg,
          relayHost: active.customRelayHost.isNotEmpty ? active.customRelayHost : _customRelayHost,
        );
        dispatched = true;
      }

      // No longer followed by every other player contact: a directive with no
      // named recipient went to all of them.

      // 4. Send to shared personal pairing code if no contacts exist
      if (!dispatched && _pairingCode.isNotEmpty) {
        sendDirectToTopic(
          _pairingCode,
          _pairingSecret,
          msg,
          relayHost: _customRelayHost,
        );
        dispatched = true;
      }
    }

    // 5. Send via active local socket if available
    sendToLocalSocketOnly(msg);

    // Retain dispatched order copy on Director side
    final assigned = ActiveOrder(
      id: assignedId,
      order: order,
      status: OrderStatus.active,
      assignedByDirector: true,
      assignedByPartnerCode: targetPartner?.pairingCode ?? _partnerService?.activePartner?.pairingCode ?? _pairingCode,
      assignedByPartnerName: targetPartner?.displayName ?? _partnerService?.activePartner?.displayName ?? 'Submissive',
      assignedByPartnerId: targetPartner?.id ?? _partnerService?.activePartnerId,
      heldByCode: () {
        final to = (targetPartner != null && !targetPartner.isSelf && targetPartner.pairingCode.isNotEmpty)
            ? targetPartner
            : _partnerService?.activePartner;
        return (to != null && !to.isSelf && to.pairingCode.isNotEmpty)
            ? PartnerService.normalizeCode(to.pairingCode)
            : null;
      }(),
    );

    _remoteActiveOrders.removeWhere((o) => o.id == assigned.id);
    _remoteActiveOrders.insert(0, assigned);
    _saveDirectorDispatchedOrders();
    notifyListeners();

    return dispatched;
  }

  /// Re-sends a specific active directive to ensure delivery and triggers submissive dashboard sync
  Future<bool> resendDispatchedOrder(ActiveOrder activeOrder, {PartnerContact? targetPartner}) async {
    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Dominant');

    // 0. Reset directive status back to active on Director side if previously emergencyCleared or cancelled
    final idx = _remoteActiveOrders.indexWhere((o) =>
        o.id == activeOrder.id ||
        (o.order.id.isNotEmpty && o.order.id == activeOrder.order.id) ||
        o.order.title.trim().toLowerCase() == activeOrder.order.title.trim().toLowerCase());
    if (idx != -1) {
      _remoteActiveOrders[idx] = _remoteActiveOrders[idx].copyWith(
        status: OrderStatus.active,
        clearDirectorNote: true,
      );
      _saveDirectorDispatchedOrders();
    }
    _confirmedOnPlayerOrderIds.remove(activeOrder.id);
    if (activeOrder.order.id.isNotEmpty) _confirmedOnPlayerOrderIds.remove(activeOrder.order.id);
    _confirmedOnPlayerOrderIds.remove(activeOrder.order.title.trim().toLowerCase());
    _saveConfirmedOrders();

    _recalledOrderIds.remove(activeOrder.id);
    if (activeOrder.order.id.isNotEmpty) _recalledOrderIds.remove(activeOrder.order.id);
    _recalledOrderTitles.remove(activeOrder.order.title.trim().toLowerCase());
    _saveRecalledOrders();

    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.dispatchOrder,
      senderId: _deviceId,
      payload: {
        'order': activeOrder.order.toJson(),
        'activeOrderId': activeOrder.id,
        'senderCode': _pairingCode,
        'senderId': _deviceId,
        'senderName': myDisplayName,
        'isResend': true,
        'forceAssign': true,
      },
    );

    bool dispatched = false;

    // To the player holding it, and nobody else. This used to be re-sent to
    // every other player contact as well, flagged forceAssign - which skips
    // their duplicate checks - so every one of them mounted it.
    final partner = (targetPartner != null && !targetPartner.isSelf)
        ? targetPartner
        : (_holderOf(activeOrder) ?? _onlyPlayer());

    if (await _sendToContact(partner, msg)) {
      dispatched = true;
    }

    // 3. Send to shared personal pairing code
    if (!dispatched && _pairingCode.isNotEmpty) {
      await sendDirectToTopic(
        _pairingCode,
        _pairingSecret,
        msg,
        relayHost: _customRelayHost,
      );
      dispatched = true;
    }

    // 4. Send via active local socket
    sendToLocalSocketOnly(msg);

    // Also request fresh state from player
    requestStateFromPlayer(targetPartner: partner);

    notifyListeners();
    return dispatched;
  }

  /// Forces a complete re-sync of all active directives and requests the submissive's dashboard state
  Future<void> forceResyncDashboard({PartnerContact? targetPartner}) async {
    requestStateFromPlayer(targetPartner: targetPartner);

    // Re-transmit any unconfirmed active directives
    for (final active in List<ActiveOrder>.from(_remoteActiveOrders)) {
      if (isOrderConfirmedOnPlayer(active) || active.status == OrderStatus.failed) continue;
      // Each directive to the player who holds it. With a player named, only
      // theirs - this used to send every unconfirmed directive, whoever it
      // belonged to, to the named player.
      final holder = _holderOf(active) ?? _onlyPlayer();
      if (holder == null) continue;
      if (targetPartner != null &&
          PartnerService.normalizeCode(holder.pairingCode) !=
              PartnerService.normalizeCode(targetPartner.pairingCode)) {
        continue;
      }
      await resendDispatchedOrder(active, targetPartner: holder);
    }

    // Re-transmit any unconfirmed active quests
    if (_questService != null) {
      for (final entry in _questService!.remotePlayerQuests.entries) {
        final activeQuest = entry.value;
        if (!activeQuest.isCompleted && !isQuestConfirmedOnPlayer(activeQuest.quest.id, activeQuest.quest.title)) {
          resendDispatchedQuest(entry.key, activeQuest.quest, targetPartner: targetPartner);
        }
      }
    }

    notifyListeners();
  }

  bool dispatchQuestToPlayer(Quest quest, {PartnerContact? targetPartner}) {
    // A quest with no steps cannot be completed by anyone, and once sent it
    // could not be cleared from either dashboard.
    if (!QuestService.isRunnable(quest)) return false;
    final myDisplayName = _nickname.isNotEmpty
        ? _nickname
        : (_role == ConnectionRole.director ? 'Director' : 'Dominant');

    // 0. Direct to Self (This Device)
    final isDirectToSelf = (targetPartner != null && targetPartner.isSelf) ||
        (targetPartner == null &&
            _partnerService?.activePartner == null &&
            (_partnerService?.unblockedContacts.isEmpty ?? true) &&
            _pairingCode.isEmpty);

    if (isDirectToSelf) {
      _questService?.assignQuestFromDirector(
        quest,
        directorName: myDisplayName.isNotEmpty ? '$myDisplayName (Self)' : 'Self (Director)',
        directorCode: _pairingCode,
      );
      _confirmedOnPlayerQuestIds.add(quest.id);
      _confirmedOnPlayerQuestIds.add(quest.title.trim().toLowerCase());
      _saveConfirmedQuests();
      try {
        NotificationService.showOrderDispatchedNotification(
          title: 'Quest: ${quest.title}',
          description: '${quest.steps.length} chained directives assigned.',
          assignerName: myDisplayName.isNotEmpty ? '$myDisplayName (Self)' : 'Self (Director)',
          rewardTokens: quest.bonusTokensOnComplete,
        );
      } catch (_) {}
      try {
        SoundService.playAlarm();
      } catch (_) {}
      notifyListeners();
      return true;
    }

    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.dispatchQuest,
      senderId: _deviceId,
      payload: {
        'quest': quest.toJson(),
        'senderCode': _pairingCode,
        'senderId': _deviceId,
        'senderName': myDisplayName,
      },
    );

    bool dispatched = false;

    // 1. Direct to selected partner contact if explicitly targeted
    if (targetPartner != null && !targetPartner.isSelf && targetPartner.pairingCode.isNotEmpty) {
      sendDirectToTopic(
        targetPartner.pairingCode,
        targetPartner.pairingSecret,
        msg,
        relayHost: targetPartner.customRelayHost.isNotEmpty ? targetPartner.customRelayHost : _customRelayHost,
      );
      dispatched = true;
    } else {
      // 2. Direct to active partner contact
      final active = _partnerService?.activePartner;
      if (active != null && active.pairingCode.isNotEmpty) {
        sendDirectToTopic(
          active.pairingCode,
          active.pairingSecret,
          msg,
          relayHost: active.customRelayHost.isNotEmpty ? active.customRelayHost : _customRelayHost,
        );
        dispatched = true;
      }

      // No longer followed by every player and peer contact.

      // 4. Send to shared personal pairing code
      if (!dispatched && _pairingCode.isNotEmpty) {
        sendDirectToTopic(
          _pairingCode,
          _pairingSecret,
          msg,
          relayHost: _customRelayHost,
        );
        dispatched = true;
      }
    }

    sendToLocalSocketOnly(msg);

    // Retain dispatched quest copy on Director side for real-time progress monitoring
    final active = _partnerService?.activePartner;
    final recipientKey = targetPartner?.id ?? targetPartner?.pairingCode ?? active?.id ?? active?.pairingCode ?? 'remote_player';
    _questService?.recordDispatchedQuest(
      recipientKey,
      quest,
      partnerName: targetPartner?.displayName ?? active?.displayName ?? 'Submissive',
      partnerCode: targetPartner?.pairingCode ?? active?.pairingCode ?? '',
    );

    notifyListeners();
    return dispatched;
  }

  /// Re-transmits an unconfirmed quest playlist to a specific recipient
  bool resendDispatchedQuest(String partnerKey, Quest quest, {PartnerContact? targetPartner}) {
    PartnerContact? recipient = targetPartner;
    if (recipient == null && _partnerService != null) {
      recipient = _partnerService!.findContactById(partnerKey) ??
          _partnerService!.findContactByCode(partnerKey) ??
          _partnerService!.activePartner;
    }
    return dispatchQuestToPlayer(quest, targetPartner: recipient);
  }

  /// Sends quest step progression directly to Director's topic over relay
  Future<bool> notifyQuestStepCompleted(Quest quest, QuestStep step, int stepIndex, int totalSteps, {int tokensAwarded = 0}) async {
    final senderName = _nickname.isNotEmpty ? _nickname : 'Player';
    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.questStepCompleted,
      senderId: _deviceId,
      payload: {
        'questId': quest.id,
        'questTitle': quest.title,
        'stepIndex': stepIndex,
        'stepTitle': step.title,
        'totalSteps': totalSteps,
        'tokensAwarded': tokensAwarded,
        'senderName': senderName,
        'senderCode': _pairingCode,
      },
    );

    bool sent = false;

    // 1. Direct to assigning Director's code if recorded
    final assignerCode = _questService?.activeQuest?.assignedByPartnerCode;
    if (assignerCode != null && assignerCode.isNotEmpty) {
      final assignerContact = _partnerService?.findContactByCode(assignerCode);
      await sendDirectToTopic(
        assignerCode,
        assignerContact?.pairingSecret ?? _pairingSecret,
        msg,
        relayHost: assignerContact?.customRelayHost.isNotEmpty == true ? assignerContact!.customRelayHost : _customRelayHost,
      );
      sent = true;
    }

    // Progress is for the director who set the quest. It used to go to every
    // director and peer contact as well. The selected partner stands in only
    // when the quest does not record who set it.
    if (!sent) {
      sent = await _sendToContact(_partnerService?.activePartner, msg);
    }

    sendToLocalSocketOnly(msg);
    broadcastPlayerState();
    return sent;
  }

  /// Sends grand quest completion directly to Director's topic over relay
  Future<bool> notifyQuestCompleted(Quest quest, {int bonusTokens = 0}) async {
    final senderName = _nickname.isNotEmpty ? _nickname : 'Player';
    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.questCompleted,
      senderId: _deviceId,
      payload: {
        'questId': quest.id,
        'questTitle': quest.title,
        'totalSteps': quest.steps.length,
        'bonusTokens': bonusTokens,
        'senderName': senderName,
        'senderCode': _pairingCode,
      },
    );

    bool sent = false;

    // 1. Direct to assigning Director's code if recorded
    final assignerCode = _questService?.activeQuest?.assignedByPartnerCode;
    if (assignerCode != null && assignerCode.isNotEmpty) {
      final assignerContact = _partnerService?.findContactByCode(assignerCode);
      await sendDirectToTopic(
        assignerCode,
        assignerContact?.pairingSecret ?? _pairingSecret,
        msg,
        relayHost: assignerContact?.customRelayHost.isNotEmpty == true ? assignerContact!.customRelayHost : _customRelayHost,
      );
      sent = true;
    }

    // Progress is for the director who set the quest. It used to go to every
    // director and peer contact as well. The selected partner stands in only
    // when the quest does not record who set it.
    if (!sent) {
      sent = await _sendToContact(_partnerService?.activePartner, msg);
    }

    sendToLocalSocketOnly(msg);
    broadcastPlayerState();
    return sent;
  }

  bool sendPackToPlayer(OrderPack pack, {PartnerContact? targetPartner}) {
    final msg = SyncMessage(
      id: Uuid().v4(),
      type: SyncMessageType.syncPacks,
      senderId: _deviceId,
      payload: {'pack': pack.toJson()},
    );

    if (targetPartner != null) {
      sendDirectToTopic(
        targetPartner.pairingCode,
        targetPartner.pairingSecret,
        msg,
        relayHost: targetPartner.customRelayHost.isNotEmpty ? targetPartner.customRelayHost : _customRelayHost,
      );
      return true;
    }

    // activePartner never returns null: with no contacts it degrades to
    // PartnerContact.self(), whose pairing code is empty. Check the code.
    final active = _partnerService?.activePartner;
    if (active != null && !active.isSelf && active.pairingCode.isNotEmpty) {
      sendDirectToTopic(
        active.pairingCode,
        active.pairingSecret,
        msg,
        relayHost: active.customRelayHost.isNotEmpty ? active.customRelayHost : _customRelayHost,
      );
      return true;
    }

    // No contact to address. Publish on our own code for a device that shares
    // it — addressed, so contacts subscribed to this topic drop it rather than
    // mounting a directive that was never meant for them.
    if (_pairingCode.isNotEmpty) {
      sendDirectToTopic(_pairingCode, _pairingSecret, msg, relayHost: _customRelayHost);
      return true;
    }
    return sendToLocalSocketOnly(msg);
  }

  /// Internal helper to route proof review responses back to the original submitter
  void _sendToProofSender(String activeOrderId, SyncMessage msg, {PartnerContact? targetPartner}) {
    // 1. If explicit partner provided, send to them
    if (targetPartner != null && !targetPartner.isSelf) {
      sendDirectToTopic(
        targetPartner.pairingCode,
        targetPartner.pairingSecret,
        msg,
        relayHost: targetPartner.customRelayHost.isNotEmpty ? targetPartner.customRelayHost : _customRelayHost,
      );
      return;
    }

    // 2. Look up the sender who originally submitted the proof using tracked info
    PartnerContact? senderPartner;
    final trackedSenderId = _remoteReviewSenderId[activeOrderId];
    final trackedSenderCode = _remoteReviewSenderCode[activeOrderId];

    if (trackedSenderId != null && trackedSenderId.isNotEmpty) {
      senderPartner = _partnerService?.findContactById(trackedSenderId);
    }
    if (senderPartner == null && trackedSenderCode != null && trackedSenderCode.isNotEmpty) {
      senderPartner = _partnerService?.findContactByCode(trackedSenderCode);
    }

    // The player the proof is filed under.
    if (senderPartner == null) {
      final review = _remoteReviewOrders.cast<ActiveOrder?>().firstWhere(
            (o) => o!.id == activeOrderId,
            orElse: () => null,
          ) ??
          _remoteActiveOrders.cast<ActiveOrder?>().firstWhere(
            (o) => o!.id == activeOrderId,
            orElse: () => null,
          );
      if (review != null) senderPartner = _holderOf(review);
    }

    if (senderPartner != null) {
      sendDirectToTopic(
        senderPartner.pairingCode,
        senderPartner.pairingSecret,
        msg,
        relayHost: senderPartner.customRelayHost.isNotEmpty ? senderPartner.customRelayHost : _customRelayHost,
      );
      return;
    }

    // 3. If we have the sender's pairing code but couldn't find them in contacts,
    //    try sending directly using the code (less reliable but a good fallback)
    if (trackedSenderCode != null && trackedSenderCode.isNotEmpty) {
      sendDirectToTopic(
        trackedSenderCode,
        _pairingSecret,
        msg,
      );
      return;
    }

    // 4. The only player, if there is only one. This used to broadcast the
    //    verdict - reason and task title included - to every player contact.
    final only = _onlyPlayer();
    if (only != null) {
      _sendToContact(only, msg);
      return;
    }

    // 5. Last resort: active partner. Verdicts apply by exact id, so a wrong
    //    guess here changes nothing on the recipient.
    final active = _partnerService?.activePartner;
    if (active != null) {
      sendDirectToTopic(
        active.pairingCode,
        active.pairingSecret,
        msg,
        relayHost: active.customRelayHost.isNotEmpty ? active.customRelayHost : _customRelayHost,
      );
    }
  }

  bool approvePlayerProof(String activeOrderId, {String? note, PartnerContact? targetPartner}) {
    final msg = SyncMessage(
      id: Uuid().v4(),
      type: SyncMessageType.approveProof,
      senderId: _deviceId,
      payload: {
        'activeOrderId': activeOrderId,
        'directorNote': note,
      },
    );

    _sendToProofSender(activeOrderId, msg, targetPartner: targetPartner);

    _remoteReviewOrders.removeWhere((o) => o.id == activeOrderId);
    _remoteActiveOrders.removeWhere((o) => o.id == activeOrderId);
    _remoteReviewSenderCode.remove(activeOrderId);
    _remoteReviewSenderId.remove(activeOrderId);
    _saveDirectorDispatchedOrders();
    notifyListeners();
    return true;
  }

  bool rejectPlayerProof(
    String activeOrderId, {
    String reason = 'Rejected by Director',
    bool returnToQueue = false,
    PartnerContact? targetPartner,
  }) {
    final reviewIdx = _remoteReviewOrders.indexWhere((o) => o.id == activeOrderId);
    final reviewOrder = reviewIdx != -1 ? _remoteReviewOrders[reviewIdx] : null;

    final msg = SyncMessage(
      id: const Uuid().v4(),
      type: SyncMessageType.rejectProof,
      senderId: _deviceId,
      payload: {
        'activeOrderId': activeOrderId,
        'reason': reason,
        'returnToQueue': returnToQueue,
        'orderTitle': reviewOrder?.order.title,
      },
    );

    _sendToProofSender(activeOrderId, msg, targetPartner: targetPartner);

    _remoteReviewOrders.removeWhere((o) => o.id == activeOrderId);
    _remoteReviewSenderCode.remove(activeOrderId);
    _remoteReviewSenderId.remove(activeOrderId);

    if (returnToQueue && reviewOrder != null) {
      // Put back in remoteActiveOrders with status active and reset proof
      final returned = reviewOrder.returnedToQueue(reason: reason);
      _remoteActiveOrders.removeWhere((o) =>
          o.id == activeOrderId ||
          (o.order.id.isNotEmpty && o.order.id == returned.order.id) ||
          o.order.title.trim().toLowerCase() == returned.order.title.trim().toLowerCase());
      _remoteActiveOrders.insert(0, returned);
    } else {
      _remoteActiveOrders.removeWhere((o) =>
          o.id == activeOrderId ||
          (reviewOrder != null && reviewOrder.order.id.isNotEmpty && o.order.id == reviewOrder.order.id) ||
          (reviewOrder != null && o.order.title.trim().toLowerCase() == reviewOrder.order.title.trim().toLowerCase()));
    }

    _saveDirectorDispatchedOrders();
    notifyListeners();
    return true;
  }

  bool adjustPlayerTokens(int delta, String reason, {PartnerContact? targetPartner}) {
    final msg = SyncMessage(
      id: Uuid().v4(),
      type: SyncMessageType.adjustTokens,
      senderId: _deviceId,
      payload: {
        'delta': delta,
        'reason': reason,
      },
    );

    if (targetPartner != null) {
      sendDirectToTopic(
        targetPartner.pairingCode,
        targetPartner.pairingSecret,
        msg,
        relayHost: targetPartner.customRelayHost.isNotEmpty ? targetPartner.customRelayHost : _customRelayHost,
      );
      return true;
    }

    // activePartner never returns null: with no contacts it degrades to
    // PartnerContact.self(), whose pairing code is empty. Check the code.
    final active = _partnerService?.activePartner;
    if (active != null && !active.isSelf && active.pairingCode.isNotEmpty) {
      sendDirectToTopic(
        active.pairingCode,
        active.pairingSecret,
        msg,
        relayHost: active.customRelayHost.isNotEmpty ? active.customRelayHost : _customRelayHost,
      );
      return true;
    }

    // No contact to address. Publish on our own code for a device that shares
    // it — addressed, so contacts subscribed to this topic drop it rather than
    // mounting a directive that was never meant for them.
    if (_pairingCode.isNotEmpty) {
      sendDirectToTopic(_pairingCode, _pairingSecret, msg, relayHost: _customRelayHost);
      return true;
    }
    return sendToLocalSocketOnly(msg);
  }

  Future<void> disconnect({bool explicit = true}) async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;

    if (explicit) {
      _autoConnect = false;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('pairing_auto_connect', false);
      } catch (_) {}
    }

    await _socketSubscription?.cancel();
    await _socket?.close();
    await _server?.close(force: true);
    _socket = null;
    _server = null;

    await _cloudSubscription?.cancel();
    await _cloudSocket?.close();
    _cloudSocket = null;

    _remoteActiveOrders.clear();
    _remoteReviewOrders.clear();
    _remotePendingRedemptions.clear();

    _status = ConnectionStatus.disconnected;
    if (explicit) _role = ConnectionRole.none;
    _statusMessage = explicit ? 'Disconnected' : 'Reconnecting in background...';
    if (!_isDisposed) notifyListeners();
  }

  bool _isDisposed = false;

  @override
  void notifyListeners() {
    if (!_isDisposed) {
      super.notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    unawaited(_hub.stop());
    _reconnectTimer?.cancel();
    _bgDrainTimer?.cancel();
    if (_saveProcessedIdsTimer?.isActive == true) {
      _saveProcessedIdsTimer?.cancel();
      _saveProcessedMessageIdsNow();
    }
    _broadcastDebounceTimer?.cancel();
    _heartbeatTimer?.cancel();
    _engine.removeListener(_onEngineChanged);
    _incomingOrderController.close();
    _socketSubscription?.cancel();
    _socket?.close();
    _server?.close(force: true);
    _cloudSubscription?.cancel();
    _cloudSocket?.close();
    _httpClient.close(force: true);
    super.dispose();
  }
}

/// What a partner last said about their toy.
class PartnerToyStatus {
  const PartnerToyStatus({required this.online, required this.at, this.toyName});

  final bool online;
  final String? toyName;
  final DateTime at;

  /// An "online" that old is not trusted: the owner's app may have been
  /// closed without a chance to say so. The control panel checks for real.
  static const Duration staleAfter = Duration(hours: 12);

  bool get isOnline => online && DateTime.now().difference(at) < staleAfter;

  Map<String, dynamic> toJson() => {
        'online': online,
        if (toyName != null) 'toyName': toyName,
        'at': at.millisecondsSinceEpoch,
      };

  factory PartnerToyStatus.fromJson(Map<String, dynamic> json) => PartnerToyStatus(
        online: json['online'] == true,
        toyName: json['toyName'] as String?,
        at: DateTime.fromMillisecondsSinceEpoch((json['at'] as num?)?.toInt() ?? 0),
      );
}

class _SyncToyContext implements ToyRemoteContext {
  _SyncToyContext(this._sync);
  final SyncService _sync;

  @override
  String get myCode => _sync.pairingCode;

  @override
  String get myName => _sync.nickname;

  @override
  List<PartnerContact> get partners =>
      _sync._partnerService?.unblockedContacts.where((c) => !c.isSelf && c.pairingCode.isNotEmpty).toList() ??
      const [];

  @override
  Future<void> sendToyStatus(PartnerContact partner, {required bool online, String? toyName}) =>
      _sync.sendToyStatus(partner, online: online, toyName: toyName);

  @override
  String topicFor(String code) => SyncService.getHashedTopic(code);
}

/// Task lists' way to points and to the director.
class _TaskListBridge implements TaskListLink {
  _TaskListBridge(this.sync);
  final SyncService sync;

  @override
  void award(int delta, {required String title, required String listTitle, required bool success, required String reason}) {
    sync._engine.recordTaskResult(title: title, listTitle: listTitle, delta: delta, success: success, reason: reason);
    // The director's dashboard shows the balance it was last sent.
    sync.broadcastPlayerState();
  }

  @override
  void runChanged(TaskListRun run) => sync._reportTaskList(run);

  @override
  void proofSubmitted(TaskListRun run, TaskItem task, TaskEntry entry) => sync._sendTaskProof(run, task, entry);
}
