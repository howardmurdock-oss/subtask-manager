import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/security/encryption_helper.dart';
import '../core/security/pairing_crypto.dart';
import '../core/notifications/notification_service.dart';
import '../models/sync_message.dart';
import '../models/order_item.dart';
import '../models/order_pack.dart';
import '../models/scheduled_order_rule.dart';
import 'storage_service.dart';
import 'schedule_coordinator.dart';
import 'push_service.dart';
import 'patreon_sponsorship.dart';
import 'timer_notice.dart';

// ---------------------------------------------------------------------------
// Background isolate entry point — must be top-level & annotated
// ---------------------------------------------------------------------------
@pragma('vm:entry-point')
void startBackgroundSyncCallback() {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterForegroundTask.setTaskHandler(DirectiveSyncTaskHandler());
}

// ---------------------------------------------------------------------------
// Self-contained, WebSocket-driven Background Task Handler
//
// Key improvements:
//   • Persistent WebSocket connection (0 HTTP polling requests -> NO HTTP 429!).
//   • Ongoing service notification is SILENT (LOW importance, no vibration/chime).
//   • Directives & messages trigger high-priority alerts via NotificationService.
//   • Multi-topic subscription in a single stream.
//   • Watchdog reconnects automatically on network drops.
// ---------------------------------------------------------------------------
class DirectiveSyncTaskHandler extends TaskHandler {
  final HttpClient _httpClient = HttpClient();
  WebSocket? _socket;
  StreamSubscription? _socketSub;
  Timer? _reconnectTimer;
  
  /// Guards the scheduled-rule pass so a slow repeat event cannot overlap the
  /// next one and process the same due rule twice.
  bool _isCheckingScheduledRules = false;

  /// When the HTTP safety-net poll may next run.
  ///
  /// This class exists to avoid HTTP polling entirely — the WebSocket is the
  /// transport. The fallback poll had crept to every repeat event, which is 240
  /// requests an hour per device against a public relay, the exact load the
  /// design note at the top of this file says causes 429s. Poll only when the
  /// socket is actually down, and back off hard when the relay pushes back.
  DateTime _nextPollAllowed = DateTime.fromMillisecondsSinceEpoch(0);
  static const Duration _pollFloor = Duration(minutes: 2);
  Duration _pollBackoff = _pollFloor;

  String _deviceId = '';
  String _pairingCode = '';
  String _pairingSecret = '';
  String _customRelayHost = 'ntfy.envs.net';
  String _role = '';
  Set<String> _processedIds = {};
  List<String> _partnerSecrets = [];
  List<String> _partnerCodes = [];
  Set<String> _handledPairings = {};
  Set<String> _handledDirectives = {};
  Set<String> _pastPairingCodes = {};
  
  int _msgCount = 0;
  String _connectionState = 'Initializing';
  String _lastError = 'None';
  String _lastMsgTime = 'None';

  static String _cleanCode(String code) =>
      code.trim().toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');

  bool _isOwnMessage(SyncMessage? msg) {
    if (msg == null) return false;
    if (_deviceId.isNotEmpty && msg.senderId == _deviceId) return true;
    if (_deviceId.isNotEmpty && msg.payload['senderId'] == _deviceId) return true;
    final senderCode = msg.payload['senderCode'] as String?;
    if (senderCode != null && senderCode.isNotEmpty) {
      final clean = _cleanCode(senderCode);
      if (clean.isNotEmpty) {
        if (_pastPairingCodes.contains(clean) || clean == _cleanCode(_pairingCode)) {
          return true;
        }
      }
    }
    return false;
  }

  // Topic hash identical to SyncService
  static String _hashTopic(String code) {
    final bytes = utf8.encode('orders_relay_channel_v1_${code.trim().toUpperCase()}');
    final digest = sha256.convert(bytes);
    return 'orders_relay_${digest.toString().substring(0, 24)}';
  }

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    WidgetsFlutterBinding.ensureInitialized();
    
    try {
      await NotificationService.init();
    } catch (_) {}

    await _loadConfig();
    await _connectWebSocket();
    await _saveDiagnostics();
  }

  @override
  void onRepeatEvent(DateTime timestamp) async {
    // Stamp every tick. Whether this isolate was alive and running at a given
    // moment is otherwise invisible: the message counter only moves when relay
    // traffic arrives, so a service that is running but never ticking looks
    // identical to a healthy one.
    _recordTick();

    // 1. Watchdog: ensure WebSocket is alive
    if (_socket == null) {
      await _loadConfig();
      await _connectWebSocket();
    }

    // 2. Safety-net poll, only while the socket is not carrying traffic and only
    //    at the backoff interval. The WebSocket is the real transport.
    final socketDown = _socket == null;
    final pollDue = DateTime.now().isAfter(_nextPollAllowed);
    if (_pairingCode.isNotEmpty && socketDown && pollDue) {
      _nextPollAllowed = DateTime.now().add(_pollBackoff);
      try {
        final topics = <String>{_hashTopic(_pairingCode)};
        for (final pc in _partnerCodes) {
          if (pc.isNotEmpty) topics.add(_hashTopic(pc));
        }
        final combinedTopics = topics.join(',');
        final url = Uri.parse('https://$_customRelayHost/$combinedTopics/json?poll=1&since=2m');
        final req = await _httpClient.getUrl(url).timeout(const Duration(seconds: 5));
        final res = await req.close().timeout(const Duration(seconds: 5));
        if (res.statusCode == 429) {
          // The relay is refusing us. Doubling the interval is the difference
          // between backing off and being shut out entirely.
          _pollBackoff = Duration(
              seconds: (_pollBackoff.inSeconds * 2).clamp(
                  _pollFloor.inSeconds, const Duration(minutes: 30).inSeconds));
          _nextPollAllowed = DateTime.now().add(_pollBackoff);
          _lastError = 'Relay rate-limited (429); backing off to '
              '${_pollBackoff.inMinutes}m';
          await _recordRelayStatus(429);
        } else if (res.statusCode != 200) {
          _lastError = 'Relay poll HTTP ${res.statusCode}';
          await _recordRelayStatus(res.statusCode);
        }
        if (res.statusCode == 200) {
          _pollBackoff = _pollFloor;
          final lines = await res.transform(utf8.decoder).transform(const LineSplitter()).toList();
          for (final line in lines) {
            if (line.trim().isEmpty) continue;
            try {
              final parsed = jsonDecode(line);
              if (parsed is Map && parsed['event'] == 'message') {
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
      } catch (_) {}
    }

    // 3. Process due scheduled rules in the background
    await _checkScheduledRules();

    await _saveDiagnostics();
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    _reconnectTimer?.cancel();
    await _socketSub?.cancel();
    await _socket?.close();
    _socket = null;
    _httpClient.close(force: true);
  }

  // ---- Config Loading ----

  Future<void> _loadConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      _deviceId = prefs.getString('pairing_device_id') ?? '';
      _pairingCode = prefs.getString('pairing_code') ?? '';
      _pairingSecret = prefs.getString('pairing_secret') ?? '';
      _customRelayHost = prefs.getString('pairing_custom_relay') ?? 'ntfy.envs.net';
      if (_customRelayHost.isEmpty) _customRelayHost = 'ntfy.envs.net';
      _role = prefs.getString('pairing_role') ?? '';

      final savedIdsV2 = prefs.getStringList('processed_sync_message_ids_v2');
      if (savedIdsV2 != null) {
        _processedIds.addAll(savedIdsV2);
      }
      final savedSyncIds = prefs.getStringList('processed_sync_message_ids');
      if (savedSyncIds != null) {
        _processedIds.addAll(savedSyncIds);
      }
      final savedIds = prefs.getStringList('bg_processed_message_ids');
      if (savedIds != null) {
        _processedIds.addAll(savedIds);
      }

      final savedPastCodes = prefs.getStringList('past_pairing_codes_v1');
      if (savedPastCodes != null) {
        _pastPairingCodes = savedPastCodes.map((c) => _cleanCode(c)).toSet();
      }
      if (_pairingCode.isNotEmpty) {
        _pastPairingCodes.add(_cleanCode(_pairingCode));
      }

      final savedHandledDirectives = prefs.getStringList('handled_directive_ids_v1');
      if (savedHandledDirectives != null) {
        _handledDirectives = savedHandledDirectives.toSet();
      }

      final rawActiveOrders = prefs.getString('storage_active_orders');
      if (rawActiveOrders != null && rawActiveOrders.isNotEmpty) {
        try {
          final List list = jsonDecode(rawActiveOrders);
          for (final item in list) {
            if (item is Map) {
              final id = item['id'] as String?;
              if (id != null && id.isNotEmpty) _handledDirectives.add(id);
              final order = item['order'] as Map?;
              if (order != null) {
                final oid = order['id'] as String?;
                if (oid != null && oid.isNotEmpty) _handledDirectives.add(oid);
                final otitle = order['title'] as String?;
                if (otitle != null && otitle.trim().isNotEmpty) {
                  _handledDirectives.add('title_${otitle.trim().toLowerCase()}');
                }
              }
            }
          }
        } catch (_) {}
      }

      final rawContacts = prefs.getString('partner_contacts_list') ?? prefs.getString('partner_contacts_v1');
      if (rawContacts != null && rawContacts.isNotEmpty) {
        try {
          final List list = jsonDecode(rawContacts);
          _partnerSecrets = list
              .map((c) => (c['pairingSecret'] as String?) ?? '')
              .where((s) => s.isNotEmpty)
              .toList();
          _partnerCodes = list
              .map((c) => (c['pairingCode'] as String?) ?? '')
              .where((s) => s.isNotEmpty)
              .toList();
        } catch (_) {}
      }

      final savedHandled = prefs.getStringList('handled_pairing_request_fingerprints_v1');
      if (savedHandled != null) {
        _handledPairings = savedHandled.toSet();
      }
    } catch (e) {
      _lastError = 'Config error: $e';
    }
  }

  // ---- WebSocket Persistent Connection ----

  Future<void> _connectWebSocket() async {
    if (_pairingCode.isEmpty) {
      _connectionState = 'No Pairing Code Set';
      _updateServiceNotification('Ready to pair • Open app to configure');
      return;
    }

    try {
      await _socketSub?.cancel();
      _socketSub = null;
      await _socket?.close();
      _socket = null;

      final topics = <String>{_hashTopic(_pairingCode)};
      for (final pc in _partnerCodes) {
        if (pc.isNotEmpty) topics.add(_hashTopic(pc));
      }

      final combinedTopics = topics.join(',');
      final wsUrl = 'wss://$_customRelayHost/$combinedTopics/ws?since=2h';

      _connectionState = 'Connecting to $_customRelayHost...';
      final socket = await WebSocket.connect(wsUrl).timeout(const Duration(seconds: 10));
      _socket = socket;
      _connectionState = 'Connected ($_customRelayHost)';
      _lastError = 'None';

      _updateServiceNotification('Listening for directives & sync updates');

      _socketSub = _socket!.listen(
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
            _lastError = 'Frame decode: $e';
          }
        },
        onError: (err) {
          _connectionState = 'Connection Error';
          _lastError = 'Socket error: $err';
          _socket = null;
          _scheduleReconnect();
        },
        onDone: () {
          _connectionState = 'Disconnected (Auto-reconnecting)';
          _socket = null;
          _scheduleReconnect();
        },
      );
    } catch (e) {
      _connectionState = 'Connect Failed';
      _lastError = 'Connect error: $e';
      _socket = null;
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 10), () async {
      await _loadConfig();
      await _connectWebSocket();
      await _saveDiagnostics();
    });
  }

  // ---- Message Processing & High Priority Alert Triggering ----

  SyncMessage? _tryDecode(String raw) {
    // 1. Plain JSON
    try {
      final msg = SyncMessage.decode(raw);
      if (!_isOwnMessage(msg)) return msg;
    } catch (_) {}

    // 2. Own secret
    if (_pairingSecret.isNotEmpty) {
      try {
        final plain = EncryptionHelper.decryptString(raw, _pairingSecret);
        final msg = SyncMessage.decode(plain);
        if (!_isOwnMessage(msg)) return msg;
      } catch (_) {}
    }

    // 3. Partner secrets
    for (final sec in _partnerSecrets) {
      try {
        final plain = EncryptionHelper.decryptString(raw, sec);
        final msg = SyncMessage.decode(plain);
        if (!_isOwnMessage(msg)) return msg;
      } catch (_) {}
    }

    return null;
  }

  void _processIncomingRaw(String rawOrPointer) async {
    // A payload too large for a data message arrives as a reference to one the
    // Worker is holding. Collect it before trying to make sense of it.
    final raw = await PushService.resolvePayload(rawOrPointer);
    SyncMessage? message = _tryDecode(raw);

    // If decoding failed, reload latest config from disk and retry
    if (message == null) {
      await _loadConfig();
      message = _tryDecode(raw);
    }

    if (message == null || _isOwnMessage(message)) return;
    if (message.id.isNotEmpty && _processedIds.contains(message.id)) return;

    if (message.id.isNotEmpty) {
      _processedIds.add(message.id);
      _persistProcessedIds();
    }

    _msgCount++;
    final now = DateTime.now();
    _lastMsgTime = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';

    _handleBackgroundMessage(message);
    _saveDiagnostics();
  }

  void _persistProcessedIds() {
    SharedPreferences.getInstance().then((prefs) {
      prefs.setStringList('processed_sync_message_ids_v2', _processedIds.toList());
      prefs.setStringList('bg_processed_message_ids', _processedIds.toList());
      prefs.setStringList('processed_sync_message_ids', _processedIds.toList());
    }).catchError((_) {});
  }

  bool _isDirectiveHandled({String? activeOrderId, String? orderId, String? msgId, String? title}) {
    if (activeOrderId != null && activeOrderId.isNotEmpty && _handledDirectives.contains(activeOrderId)) {
      return true;
    }
    if (orderId != null && orderId.isNotEmpty && _handledDirectives.contains(orderId)) {
      return true;
    }
    if (msgId != null && msgId.isNotEmpty && _handledDirectives.contains(msgId)) {
      return true;
    }
    if (title != null && title.trim().isNotEmpty) {
      final cleanTitle = 'title_${title.trim().toLowerCase()}';
      if (_handledDirectives.contains(cleanTitle)) {
        return true;
      }
    }
    return false;
  }

  void _markDirectiveHandled({String? activeOrderId, String? orderId, String? msgId, String? title}) {
    bool changed = false;
    if (activeOrderId != null && activeOrderId.isNotEmpty && !_handledDirectives.contains(activeOrderId)) {
      _handledDirectives.add(activeOrderId);
      changed = true;
    }
    if (orderId != null && orderId.isNotEmpty && !_handledDirectives.contains(orderId)) {
      _handledDirectives.add(orderId);
      changed = true;
    }
    if (msgId != null && msgId.isNotEmpty && !_handledDirectives.contains(msgId)) {
      _handledDirectives.add(msgId);
      changed = true;
    }
    if (title != null && title.trim().isNotEmpty) {
      final cleanTitle = 'title_${title.trim().toLowerCase()}';
      if (!_handledDirectives.contains(cleanTitle)) {
        _handledDirectives.add(cleanTitle);
        changed = true;
      }
    }
    if (changed) {
      if (_handledDirectives.length > 500) {
        _handledDirectives.remove(_handledDirectives.first);
      }
      SharedPreferences.getInstance().then((prefs) {
        prefs.setStringList('handled_directive_ids_v1', _handledDirectives.toList());
      }).catchError((_) {});
    }
  }

  /// Serializes every append to a pending-* queue.
  ///
  /// Each append is a read-modify-write over a whole StringList. Two of them
  /// running concurrently — which happens whenever a single repeat event has
  /// more than one directive or due rule to hand off — both read the same list
  /// and the later write silently discards the earlier entry. Chaining them
  /// makes each append see the previous one's result.
  Future<void> _prefsWriteLock = Future<void>.value();

  Future<void> _appendToQueue(String key, Map<String, dynamic> payload) {
    final completer = Completer<void>();
    _prefsWriteLock = _prefsWriteLock.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final list = prefs.getStringList(key) ?? <String>[];
        list.add(jsonEncode(payload));
        await prefs.setStringList(key, list);
      } catch (e) {
        if (kDebugMode) print('BackgroundLinkService: queue append error ($key): $e');
      }
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future;
  }

  Future<void> _queuePendingOrder(Map<String, dynamic> payload) =>
      _appendToQueue('pending_background_orders_v1', payload);

  Future<void> _queuePendingChat(Map<String, dynamic> payload) =>
      _appendToQueue('pending_background_chats_v1', payload);

  Future<void> _queuePendingReview(Map<String, dynamic> payload) =>
      _appendToQueue('pending_background_reviews_v1', payload);

  Future<void> _queuePendingPairing(Map<String, dynamic> payload) =>
      _appendToQueue('pending_background_pairings_v1', payload);

  Future<void> _queuePendingQuest(Map<String, dynamic> payload) =>
      _appendToQueue('pending_background_quests_v1', payload);

  /// Hands a whole message to the UI isolate to apply.
  ///
  /// This isolate marks every message it receives as processed *before*
  /// dispatching it, and the UI isolate skips anything already in that ledger.
  /// So any message this isolate can notify about but cannot act on — a recall,
  /// a proof submission, quest progress — was consumed and silently dropped:
  /// the notification appeared, the state change never happened. Queuing the
  /// message verbatim lets the UI isolate run its real handler later.
  Future<void> _queuePendingSyncMessage(SyncMessage msg) =>
      _appendToQueue('pending_background_messages_v1', msg.toJson());

  void _updateServiceNotification(String text) {
    try {
      FlutterForegroundTask.updateService(
        notificationTitle: '(sub)Task Manager Link Active',
        notificationText: text,
      );
    } catch (_) {}
  }

  Future<void> _checkScheduledRules() async {
    if (_isCheckingScheduledRules) return;
    _isCheckingScheduledRules = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();

      // The UI isolate runs due rules itself while it is awake. Stepping aside
      // keeps the two from racing over the same occurrence, and keeps the rule
      // list from being written by both at once.
      if (await ScheduleCoordinator.isForegroundAlive(prefs)) return;

      final savedRulesJson = prefs.getString('saved_scheduled_rules_v1');
      if (savedRulesJson == null || savedRulesJson.isEmpty) return;

      final List list = jsonDecode(savedRulesJson);
      final rules = list
          .map((r) => ScheduledOrderRule.fromJson(Map<String, dynamic>.from(r as Map)))
          .toList();
      final now = DateTime.now();
      bool hasUpdates = false;

      for (int i = 0; i < rules.length; i++) {
        final rule = rules[i];
        if (!rule.isEnabled) continue;
        if (now.isBefore(rule.nextTriggerTime)) continue;

        // Cheap guard against firing twice across consecutive 15s repeat events.
        if (rule.lastTriggeredAt != null &&
            now.difference(rule.lastTriggeredAt!).inSeconds < 45) {
          continue;
        }

        // Authoritative guard: claim this exact firing before doing any work so
        // the UI isolate cannot also deliver it after the device wakes.
        final claimed = await ScheduleCoordinator.claimOccurrence(
          prefs,
          ScheduleCoordinator.occurrenceKey(rule.id, rule.nextTriggerTime),
        );

        if (claimed) {
          await _executeBackgroundScheduledRule(rule, prefs);
        }

        // Anchor on the rule's own schedule rather than on `now`, so a rule
        // caught up late does not also skip its next legitimate occurrence.
        final nextRecurrence = rule.computeNextRecurrenceAfter(now);
        if (nextRecurrence != null) {
          final nextStaged = _drawBackgroundCandidateOrder(rule, prefs);
          rules[i] = rule.copyWith(
            lastTriggeredAt: now,
            nextTriggerTime: nextRecurrence,
            stagedOrder: nextStaged,
          );
          // Arm native OS exact alarm for next recurrence
          NotificationService.scheduleOrderNotification(rules[i]);
        } else {
          rules[i] = rule.copyWith(
            lastTriggeredAt: now,
            isEnabled: false,
            clearStagedOrder: true,
          );
          NotificationService.cancelOrderNotification(rule.id);
        }
        hasUpdates = true;
      }

      // One write for the whole pass, after every due rule has been handled.
      if (hasUpdates) {
        final encoded = jsonEncode(rules.map((r) => r.toJson()).toList());
        await prefs.setString('saved_scheduled_rules_v1', encoded);
      }
    } catch (e) {
      if (kDebugMode) print('BackgroundLinkService: scheduled rule check error: $e');
    } finally {
      _isCheckingScheduledRules = false;
    }
  }

  OrderItem? _drawBackgroundCandidateOrder(ScheduledOrderRule rule, SharedPreferences prefs) {
    if (rule.isSpecificOrder && rule.specificOrder != null) {
      return rule.specificOrder;
    }

    List<OrderPack> packs = [];
    try {
      final rawPacks = prefs.getString('storage_order_packs');
      if (rawPacks != null && rawPacks.isNotEmpty) {
        final List packList = jsonDecode(rawPacks);
        packs = packList
            .map((p) => OrderPack.fromJson(Map<String, dynamic>.from(p as Map)))
            .toList();
      }
    } catch (_) {}

    if (packs.isEmpty) {
      packs = StorageService.getDefaultPacks();
    }

    final ownedList = prefs.getStringList('storage_owned_equipment') ?? [];
    final ownedEquipment = ownedList
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();

    final catFilter = (rule.categoryFilter == null ||
            rule.categoryFilter!.isEmpty ||
            rule.categoryFilter!.trim().toLowerCase() == 'all')
        ? null
        : rule.categoryFilter!.trim().toLowerCase();

    final candidates = <OrderItem>[];
    for (final pack in packs.where((p) => p.isEnabled)) {
      for (final order in pack.orders) {
        if (!order.allowRandomDraw) continue;

        if (catFilter != null && order.category.trim().toLowerCase() != catFilter) {
          continue;
        }

        if (order.tier < rule.minTier || order.tier > rule.maxTier) {
          continue;
        }

        if (order.requiredEquipment.isNotEmpty) {
          final hasMissing = order.requiredEquipment.any(
            (eq) => !ownedEquipment.contains(eq.trim().toLowerCase()),
          );
          if (hasMissing) continue;
        }

        candidates.add(order);
      }
    }

    if (candidates.isEmpty) {
      for (final pack in packs.where((p) => p.isEnabled)) {
        for (final order in pack.orders) {
          if (!order.allowRandomDraw) continue;
          if (order.tier >= rule.minTier && order.tier <= rule.maxTier) {
            candidates.add(order);
          }
        }
      }
    }

    if (candidates.isEmpty) {
      for (final pack in packs.where((p) => p.isEnabled)) {
        for (final order in pack.orders) {
          if (order.allowRandomDraw) {
            candidates.add(order);
          }
        }
      }
    }

    if (candidates.isEmpty) {
      final defaultPacks = StorageService.getDefaultPacks();
      candidates.addAll(defaultPacks.expand((p) => p.orders));
    }

    if (candidates.isNotEmpty) {
      return candidates[Random().nextInt(candidates.length)];
    }
    return null;
  }

  Future<void> _executeBackgroundScheduledRule(ScheduledOrderRule rule, SharedPreferences prefs) async {
    // Set up through a player's Patreon support that is no longer announced:
    // skipped here too. The app says so when it next runs the rule.
    if (PatreonSponsorship.isPaused(rule, prefs)) return;
    final finalOrder = rule.stagedOrder ?? rule.specificOrder ?? _drawBackgroundCandidateOrder(rule, prefs);
    if (finalOrder == null) return;

    // Derived from the rule + trigger rather than the clock, so the UI isolate
    // recognises this as the same order if it also catches up on this firing.
    final activeOrderId =
        ScheduleCoordinator.activeOrderIdFor(rule.id, rule.nextTriggerTime);

    // A pre-armed alarm announces this occurrence by itself; this isolate is
    // usually woken *by* that alarm, so notifying again double-announces one task.
    final alreadyAnnounced = await NotificationService.alarmAlreadyAnnounced(
        rule.id, rule.nextTriggerTime);
    final isDirector = rule.targetType == ScheduleTargetType.directorDispatch;

    if (rule.targetType == ScheduleTargetType.playerSelfDraw ||
        (isDirector && (rule.targetPartnerId == '__self__' || rule.targetPartnerName == 'Myself (This Device)'))) {
      final senderName = isDirector ? 'Myself (Director)' : 'Scheduled Task';
      final payload = {
        'type': 'dispatchOrder',
        'isScheduled': true,
        'activeOrderId': activeOrderId,
        'order': finalOrder.toJson(),
        'senderName': senderName,
        'senderId': '__self__',
        'senderCode': '',
        'assignedByDirector': isDirector,
        'assignedAt': rule.nextTriggerTime.toIso8601String(),
      };
      // `storage_active_orders` is owned solely by the UI isolate's OrderEngine.
      // This isolate hands orders over through the append-only pending queue
      // instead: writing the active-order blob from both isolates meant
      // whichever one saved last silently erased the other's orders, which is
      // how a second due rule went missing.
      await _queuePendingOrder(payload);

      // High priority alert with sound, vibration, and banner
      if (!alreadyAnnounced) {
        NotificationService.showOrderDispatchedNotification(
          title: finalOrder.title,
          description: finalOrder.description,
          assignerName: senderName,
          rewardTokens: finalOrder.rewardTokens,
        );
      }
    } else if (rule.targetPartnerCode != null && rule.targetPartnerCode!.isNotEmpty) {
        // Dispatch over HTTP relay to submissive partner
        try {
          final targetTopic = _hashTopic(rule.targetPartnerCode!);
          final syncMsg = SyncMessage(
            id: 'sched_${DateTime.now().millisecondsSinceEpoch}',
            type: SyncMessageType.dispatchOrder,
            senderId: _deviceId,
            payload: {
              'order': finalOrder.toJson(),
              'senderCode': _pairingCode,
              'senderName': 'Director',
              'senderId': _deviceId,
              'assignedByDirector': true,
              'assignedAt': rule.nextTriggerTime.toIso8601String(),
            },
          );

          String outPayload = syncMsg.encode();
          final idx = _partnerCodes.indexOf(rule.targetPartnerCode!);
          if (idx >= 0 && idx < _partnerSecrets.length && _partnerSecrets[idx].isNotEmpty) {
            outPayload = EncryptionHelper.encryptString(outPayload, _partnerSecrets[idx]);
          } else if (_pairingSecret.isNotEmpty) {
            outPayload = EncryptionHelper.encryptString(outPayload, _pairingSecret);
          }

          final url = Uri.parse('https://$_customRelayHost/$targetTopic');
          final req = await _httpClient.postUrl(url);
          req.headers.contentType = ContentType.text;
          req.write(outPayload);
          await req.close();

          if (!alreadyAnnounced) {
            NotificationService.showGenericNotification(
              title: '⚡ Scheduled Directive Dispatched',
              body: 'Dispatched "${finalOrder.title}" to ${rule.targetPartnerName ?? "Partner"}.',
            );
          }
        } catch (e) {
          if (kDebugMode) print('Background dispatch error: $e');
        }
      }
  }

  /// Whether [msg] was addressed to this device. Mirrors the UI isolate: this
  /// isolate subscribes to every contact's topic too, so it sees directed
  /// traffic between other people and must ignore it.
  bool _isAddressedToMe(SyncMessage msg) {
    final target = msg.targetCode;
    if (target == null || target.isEmpty) return true;
    final clean = _cleanCode(target);
    if (clean.isEmpty) return true;
    if (clean == _cleanCode(_pairingCode)) return true;
    return _pastPairingCodes.contains(clean);
  }

  @visibleForTesting
  void handleBackgroundMessageForTest(SyncMessage msg) => _handleBackgroundMessage(msg);

  void _handleBackgroundMessage(SyncMessage msg) {
    if (_isOwnMessage(msg)) return;
    if (!_isAddressedToMe(msg)) return;
    try {
      switch (msg.type) {
        case SyncMessageType.dispatchOrder:
          final rawOrder = msg.payload['order'];
          final Map<String, dynamic> orderData = (rawOrder is Map)
              ? Map<String, dynamic>.from(rawOrder)
              : <String, dynamic>{};
          final title = orderData['title'] as String? ?? 'New Directive';
          final desc = orderData['description'] as String? ?? 'You have received a new directive.';
          final senderName = msg.payload['senderName'] as String? ?? 'Director';
          final tokens = (orderData['rewardTokens'] as num?)?.toInt();
          final activeOrderId = msg.payload['activeOrderId'] as String?;
          final orderId = orderData['id'] as String?;

          final isResend = msg.payload['isResend'] == true || msg.payload['forceAssign'] == true;

          // Check if directive was already handled or recorded in active orders / handled IDs (bypass if intentional re-send)
          // A title is not an identity: the same task dispatched again is a new
          // directive, not a repeat of the old one. Only fall back to the title
          // when the sender gave us no delivery id to go on.
          final hasDeliveryId = activeOrderId != null && activeOrderId.isNotEmpty;
          if (!isResend &&
              _isDirectiveHandled(
                activeOrderId: activeOrderId,
                orderId: orderId,
                msgId: msg.id,
                title: hasDeliveryId ? null : title,
              )) {
            break;
          }
          // Bank the delivery, not the task: orderId is the catalog id and the
          // title is shared by every task of that name, so recording either one
          // would block this task from ever being dispatched again.
          _markDirectiveHandled(
            activeOrderId: activeOrderId,
            orderId: hasDeliveryId ? null : orderId,
            msgId: msg.id,
            title: hasDeliveryId ? null : title,
          );

          final queuedPayload = Map<String, dynamic>.from(msg.payload);
          queuedPayload['messageId'] = msg.id;

          // Queue order for main app OrderEngine
          _queuePendingOrder(queuedPayload);

          // High priority alert with sound, vibration, and banner
          NotificationService.showOrderDispatchedNotification(
            title: title,
            description: desc,
            assignerName: senderName,
            rewardTokens: tokens,
          );
          break;

        case SyncMessageType.orderStatusUpdate:
          final statusStr = msg.payload['status'] as String?;
          final orderTitle = msg.payload['orderTitle'] as String? ?? 'Directive';
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          // Recalls, failures and clears all mutate state this isolate does not
          // own. Notify here, but let the UI isolate actually apply them.
          _queuePendingSyncMessage(msg);
          if (statusStr == 'emergencyCleared' || statusStr == 'cleared') {
            NotificationService.showGenericNotification(
              title: 'Directive Emergency Cleared',
              body: '$senderName emergency-cleared "$orderTitle".',
            );
          } else if (statusStr == 'failed') {
            final reason = msg.payload['reason'] as String?;
            NotificationService.showOrderFailedNotification(
              title: orderTitle,
              playerName: senderName,
              reason: reason,
            );
          }
          break;

        case SyncMessageType.approveProof:
          final orderTitle = msg.payload['orderTitle'] as String? ?? 'Your directive';
          final tokens = (msg.payload['rewardTokens'] as num?)?.toInt() ?? 0;
          final senderName = msg.payload['senderName'] as String? ?? 'Director';

          _queuePendingReview(msg.payload);

          NotificationService.showProofReviewedNotification(
            title: orderTitle,
            approved: true,
            tokensAwarded: tokens,
            reviewerName: senderName,
          );
          break;

        case SyncMessageType.rejectProof:
          final orderTitle = msg.payload['orderTitle'] as String? ?? 'Your directive';
          final senderName = msg.payload['senderName'] as String? ?? 'Director';
          final returnToQueue = msg.payload['returnToQueue'] == true;

          _queuePendingReview(msg.payload);

          NotificationService.showProofReviewedNotification(
            title: orderTitle,
            approved: false,
            reviewerName: returnToQueue ? '$senderName (Returned to Queue - Try Again)' : '$senderName (Rejected & Penalized)',
          );
          break;

        case SyncMessageType.chatMessage:
          final senderName = msg.payload['senderName'] as String? ?? 'Partner';
          final text = msg.payload['text'] as String? ?? 'New message received';

          _queuePendingChat(msg.payload);

          NotificationService.showChatMessageNotification(
            senderName: senderName,
            messageText: text,
          );
          break;

        case SyncMessageType.pairingRequest:
          final senderName = msg.payload['senderName'] as String? ?? 'Partner';
          final senderCode = msg.payload['senderCode'] as String? ?? '';
          final senderId = msg.payload['senderId'] as String? ?? msg.senderId;
          final isPrivate = msg.payload['pairing'] == PairingCrypto.version;
          final exchangeId = isPrivate
              ? msg.payload['commitment'] as String? ?? ''
              : msg.payload['sharedSecret'] as String? ?? '';

          final cleanSender = _cleanCode(senderCode);
          final isSelf = (cleanSender.isNotEmpty && cleanSender == _cleanCode(_pairingCode)) ||
              (senderId.isNotEmpty && senderId == _deviceId);
          final isHandled = exchangeId.isNotEmpty &&
              _handledPairings.contains('${cleanSender}_$exchangeId');
          // A private request from an existing partner is a re-pair and still
          // goes to the user. An older build's request from one never does.
          final isExistingPartner = _partnerCodes.any((c) => _cleanCode(c) == cleanSender);

          if (cleanSender.isEmpty ||
              exchangeId.isEmpty ||
              isSelf ||
              isHandled ||
              (isExistingPartner && !isPrivate)) {
            break;
          }

          _queuePendingPairing(msg.payload);

          NotificationService.showPairingRequestNotification(
            senderName: senderName,
            senderCode: senderCode,
          );
          break;

        case SyncMessageType.pairingAccept:
        case SyncMessageType.pairingConfirm:
          // A private pairing only finishes once these are applied, so they
          // must survive the app being closed when they arrive.
          _queuePendingSyncMessage(msg);
          break;

        case SyncMessageType.submitProof:
          if (_role != 'director') {
            break;
          }
          // The proof itself has to reach the review queue, not just the
          // notification shade.
          _queuePendingSyncMessage(msg);
          final rawOrder = msg.payload['activeOrder'] ?? msg.payload['order'];
          final Map<String, dynamic> orderData = (rawOrder is Map)
              ? Map<String, dynamic>.from(rawOrder)
              : <String, dynamic>{};
          final innerOrder = (orderData['order'] is Map)
              ? Map<String, dynamic>.from(orderData['order'] as Map)
              : orderData;
          final title = innerOrder['title'] as String? ?? 'Directive';
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          final isIncomplete = msg.payload['isIncompleteTimer'] as bool? ?? false;
          final secRemaining = (msg.payload['secondsRemaining'] as num?)?.toInt();

          NotificationService.showProofSubmittedNotification(
            title: title,
            senderName: senderName,
            isIncompleteTimer: isIncomplete,
            secondsRemaining: secRemaining,
          );
          break;

        case SyncMessageType.dispatchQuest:
          final rawQuest = msg.payload['quest'];
          final Map<String, dynamic> questData = (rawQuest is Map)
              ? Map<String, dynamic>.from(rawQuest)
              : <String, dynamic>{};
          final questTitle = questData['title'] as String? ?? 'New Quest Playlist';
          final senderName = msg.payload['senderName'] as String? ?? 'Director';
          final rawSteps = questData['steps'] as List? ?? [];
          final bonusTokens = (questData['bonusTokensOnComplete'] as num?)?.toInt() ?? 25;

          // Queue quest for main app QuestService
          _queuePendingQuest(msg.payload);

          // High priority alert with sound, vibration, and banner
          NotificationService.showOrderDispatchedNotification(
            title: 'Quest: $questTitle',
            description: '${rawSteps.length} chained directives assigned by $senderName. (+$bonusTokens bonus tokens)',
            assignerName: senderName,
            rewardTokens: bonusTokens,
          );
          break;

        case SyncMessageType.questStepCompleted:
          _queuePendingSyncMessage(msg);
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          final questTitle = msg.payload['questTitle'] as String? ?? 'Quest';
          final stepIndex = (msg.payload['stepIndex'] as num?)?.toInt() ?? 0;
          final stepTitle = msg.payload['stepTitle'] as String? ?? 'Step';
          final totalSteps = (msg.payload['totalSteps'] as num?)?.toInt() ?? 1;
          final tokens = (msg.payload['tokensAwarded'] as num?)?.toInt() ?? 0;

          NotificationService.showProofReviewedNotification(
            title: 'Step Completed: $stepTitle',
            approved: true,
            tokensAwarded: tokens,
            reviewerName: '$senderName (Step ${stepIndex + 1} of $totalSteps in "$questTitle")',
          );
          break;

        case SyncMessageType.questCompleted:
          _queuePendingSyncMessage(msg);
          final senderName = msg.payload['senderName'] as String? ?? 'Player';
          final questTitle = msg.payload['questTitle'] as String? ?? 'Quest';
          final bonusTokens = (msg.payload['bonusTokens'] as num?)?.toInt() ?? 0;

          NotificationService.showProofReviewedNotification(
            title: '🏆 Quest Conquered: "$questTitle"',
            approved: true,
            tokensAwarded: bonusTokens,
            reviewerName: '$senderName conquered all directives in the quest chain!',
          );
          break;

        case SyncMessageType.timerChanged:
          _queuePendingSyncMessage(msg);
          TimerNotice.announce(msg);
          break;

        // Task lists: the app applies them when it opens; the news can't wait.
        case SyncMessageType.dispatchTaskList:
          _queuePendingSyncMessage(msg);
          final rawRun = msg.payload['run'];
          final rawList = rawRun is Map ? rawRun['list'] : null;
          final listTitle = (rawList is Map ? rawList['title'] : null) as String? ?? 'Task list';
          final taskCount = (rawList is Map && rawList['tasks'] is List) ? (rawList['tasks'] as List).length : 0;
          NotificationService.showOrderDispatchedNotification(
            title: 'Task list: $listTitle',
            description: '$taskCount tasks from ${msg.payload['senderName'] ?? 'your director'}.',
            assignerName: msg.payload['senderName'] as String?,
          );
          break;

        case SyncMessageType.taskListProof:
          _queuePendingSyncMessage(msg);
          NotificationService.showProofSubmittedNotification(
            title: '${msg.payload['listTitle'] ?? 'Task list'}: ${msg.payload['taskTitle'] ?? 'a task'}',
            senderName: msg.payload['senderName'] as String?,
          );
          break;

        case SyncMessageType.taskListReview:
          _queuePendingSyncMessage(msg);
          final approved = msg.payload['approved'] == true;
          NotificationService.showProofReviewedNotification(
            title: msg.payload['taskTitle'] as String? ?? 'A task',
            approved: approved,
            reviewerName: msg.payload['senderName'] as String?,
            tokensAwarded: approved ? (msg.payload['points'] as num?)?.toInt() : null,
          );
          break;

        // Liveness and state chatter: stale by the time the app opens, which
        // asks for current state itself.
        case SyncMessageType.ping:
        case SyncMessageType.pong:
        case SyncMessageType.requestState:
        case SyncMessageType.sendState:
          break;

        default:
          // Anything this isolate has no handler for goes to the app, which
          // does. It used to be dropped - after its id had been marked
          // processed, so the push copy was skipped too - and a message type
          // added later was lost whenever it arrived with the app asleep: a
          // chastity timer's key never reached a partner in battery saver.
          _queuePendingSyncMessage(msg);
          break;
      }
    } catch (e) {
      _lastError = 'Background handler: $e';
    }
  }

  Future<void> _recordRelayStatus(int code) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('bg_last_relay_status',
          '${DateTime.now().toIso8601String()} | HTTP $code');
    } catch (_) {}
  }

  Future<void> _recordTick() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('bg_last_tick_iso', DateTime.now().toIso8601String());
      final count = (prefs.getInt('bg_tick_count') ?? 0) + 1;
      await prefs.setInt('bg_tick_count', count);
    } catch (_) {}
  }

  Future<void> _saveDiagnostics() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('bg_link_state', _connectionState);
      await prefs.setString('bg_link_host', _customRelayHost);
      await prefs.setString('bg_link_last_msg', _lastMsgTime);
      await prefs.setInt('bg_link_msg_count', _msgCount);
      await prefs.setString('bg_link_last_error', _lastError);
      await prefs.setString('bg_link_is_socket_live', (_socket != null).toString());
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// Public API for managing the background service
// ---------------------------------------------------------------------------
class BackgroundLinkService {
  static bool _isBatterySaver = false;
  static bool get isBatterySaver => _isBatterySaver;

  /// Dedicated SILENT channel ID for the ongoing foreground service
  static const _serviceChannelId = 'directive_link_service_v5';

  static Future<void> init() async {
    if (!Platform.isAndroid) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      _isBatterySaver = prefs.getBool('battery_saver_mode') ?? false;

      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: _serviceChannelId,
          channelName: 'Directive Background Link',
          channelDescription: 'Maintains background connection for directives and sync',
          channelImportance: NotificationChannelImportance.LOW,
          priority: NotificationPriority.LOW,
          enableVibration: false,
          playSound: false,
          showWhen: false,
          showBadge: false,
          visibility: NotificationVisibility.VISIBILITY_PUBLIC,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: false,
          playSound: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.repeat(15000), // 15 second watchdog & fallback poll
          autoRunOnBoot: true,
          allowWakeLock: true,
          allowAutoRestart: true,
          stopWithTask: false,
        ),
      );

      if (!_isBatterySaver) {
        await startService();
      }
    } catch (e) {
      if (kDebugMode) print('BackgroundLinkService.init error: $e');
    }
  }

  static Future<void> setBatterySaver(bool enabled) async {
    _isBatterySaver = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('battery_saver_mode', enabled);
      if (enabled) {
        await stopService();
      } else {
        await startService();
      }
    } catch (_) {}
  }

  static Future<bool> startService() async {
    if (!Platform.isAndroid) return false;
    try {
      // If service is already active in background, do not stop or sleep! Keep it running.
      if (await FlutterForegroundTask.isRunningService) {
        return true;
      }

      await FlutterForegroundTask.requestNotificationPermission();

      final result = await FlutterForegroundTask.startService(
        serviceId: 256,
        serviceTypes: [
          ForegroundServiceTypes.dataSync,
          ForegroundServiceTypes.remoteMessaging,
        ],
        notificationTitle: '(sub)Task Manager Link Active',
        notificationText: 'Listening for incoming directives & sync messages',
        callback: startBackgroundSyncCallback,
      );

      // Check battery optimization asynchronously in background without blocking startup
      Future.delayed(const Duration(seconds: 3), () async {
        try {
          if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
            await FlutterForegroundTask.requestIgnoreBatteryOptimization();
          }
        } catch (_) {}
      });

      return result is ServiceRequestSuccess;
    } catch (e) {
      if (kDebugMode) print('BackgroundLinkService.startService error: $e');
      return false;
    }
  }

  static Future<bool> stopService() async {
    if (!Platform.isAndroid) return false;
    try {
      if (await FlutterForegroundTask.isRunningService) {
        final result = await FlutterForegroundTask.stopService();
        return result is ServiceRequestSuccess;
      }
      return true;
    } catch (e) {
      if (kDebugMode) print('BackgroundLinkService.stopService error: $e');
      return false;
    }
  }

  /// Read live diagnostics saved by background isolate
  /// Diagnostics for the settings panel.
  ///
  /// Must never complete with an error. The panel renders this through a
  /// FutureBuilder that only distinguishes "has data" from "waiting", so a
  /// rejected future leaves the section stuck on "Loading..." forever. The
  /// foreground-service plugin is Android-only and throws when queried
  /// anywhere else, which is exactly what happened the first time this panel
  /// was shown on Windows.
  static Future<Map<String, String>> getDiagnostics() async {
    final out = <String, String>{
      'supported': Platform.isAndroid.toString(),
      'isRunning': 'false',
      'socketLive': 'false',
      'state': Platform.isAndroid
          ? 'Unknown'
          : 'No background service on this platform',
      'host': 'ntfy.envs.net',
      'lastMsg': 'None',
      'msgCount': '0',
      'lastError': 'None',
      'lastTick': 'Never',
      'tickCount': '0',
      'relayStatus': 'No errors',
    };
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      out['socketLive'] = prefs.getString('bg_link_is_socket_live') ?? 'false';
      out['state'] = prefs.getString('bg_link_state') ?? out['state']!;
      out['host'] = prefs.getString('bg_link_host') ?? 'ntfy.envs.net';
      out['lastMsg'] = prefs.getString('bg_link_last_msg') ?? 'None';
      out['msgCount'] = (prefs.getInt('bg_link_msg_count') ?? 0).toString();
      out['lastError'] = prefs.getString('bg_link_last_error') ?? 'None';
      out['lastTick'] = prefs.getString('bg_last_tick_iso') ?? 'Never';
      out['tickCount'] = (prefs.getInt('bg_tick_count') ?? 0).toString();
      out['relayStatus'] = prefs.getString('bg_last_relay_status') ?? 'No errors';
    } catch (e) {
      out['lastError'] = 'prefs unavailable: $e';
    }
    if (Platform.isAndroid) {
      try {
        out['isRunning'] =
            (await FlutterForegroundTask.isRunningService).toString();
      } catch (e) {
        out['lastError'] = 'service query failed: $e';
      }
      try {
        final power = await const MethodChannel('subtask/power_state')
            .invokeMapMethod<String, dynamic>('get');
        if (power != null) {
          out['batteryExempt'] = '${power['ignoringBatteryOptimizations']}';
          out['bgRestricted'] = '${power['backgroundRestricted'] ?? 'n/a'}';
          out['standbyBucket'] = _bucketName(power['standbyBucket']);
          out['device'] = '${power['manufacturer']} / SDK ${power['sdk']}';
        }
      } catch (_) {
        // Not reachable from a background isolate; the panel only calls this
        // from the UI, where it is.
      }
    }
    return out;
  }

  static String _bucketName(Object? bucket) {
    switch (bucket) {
      case 5:
        return 'exempted';
      case 10:
        return 'active';
      case 20:
        return 'working set';
      case 30:
        return 'frequent';
      case 40:
        return 'rare';
      case 45:
        return 'RESTRICTED';
      case null:
        return 'n/a';
      default:
        return '$bucket';
    }
  }
}
