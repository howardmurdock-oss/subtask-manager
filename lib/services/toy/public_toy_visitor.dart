import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/cadence_config.dart';
import '../public_visitor_service.dart';
import '../worker_socket_service.dart' show HubConnector;
import 'toy_patterns.dart';
import 'toy_remote.dart';

/// This app as a visitor to someone's public page, taking a turn with their
/// toy: the same queue the page shows, joined as this verified device.
class PublicToyVisitor extends ChangeNotifier {
  PublicToyVisitor({
    required this.publicId,
    required this.visitorService,
    HubConnector? connector,
  }) : _connector = connector;

  final String publicId;
  final PublicVisitorService visitorService;
  final HubConnector? _connector;

  ToyRoomSocket? _room;
  Timer? _heartbeat;
  Timer? _clock;
  Timer? _levelTrailing;
  DateTime? _lastLevelSent;
  int? _pendingLevel;
  bool _disposed = false;

  Map<String, dynamic>? _queue;
  Map<String, dynamic>? _toy;
  String? _member;
  bool _blocked = false;
  bool _connected = false;

  bool get connected => _connected;
  bool get blocked => _blocked;
  bool get live => _queue?['live'] == true;
  String? get hold => _queue?['hold'] as String?;
  Map<String, dynamic>? get turn => _queue?['turn'] is Map ? Map<String, dynamic>.from(_queue!['turn'] as Map) : null;
  Map<String, dynamic> get you => _queue?['you'] is Map ? Map<String, dynamic>.from(_queue!['you'] as Map) : const {};
  bool get inQueue => you['inQueue'] == true;
  int? get position => (you['position'] as num?)?.toInt();
  bool get control => you['control'] == true && hold == null;
  List<Map<String, dynamic>> get waiting => [
        for (final m in (_queue?['waiting'] as List? ?? const []))
          if (m is Map) Map<String, dynamic>.from(m),
      ];
  Map<String, dynamic>? get toy => _toy;
  int get cap => (_toy?['cap'] as num?)?.toInt() ?? 20;

  static Uri urlFor(String publicId) =>
      Uri.parse('${PublicVisitorService.siteBase}/p/$publicId/toy').replace(scheme: 'wss');

  Future<void> open() async {
    _room = ToyRoomSocket(
      topic: publicId,
      role: 'visitor',
      url: urlFor(publicId),
      headers: visitorService.deviceHeaders,
      connector: _connector,
      onFrame: handleFrame,
      onConnectedChanged: (c) {
        _connected = c;
        if (c && _member != null) _send({'t': 'claim', 'member': _member});
        _notify();
      },
    );
    await _room!.open();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (turn != null) _notify();
    });
  }

  @visibleForTesting
  void handleFrame(String frame) {
    Map<String, dynamic> m;
    try {
      final d = jsonDecode(frame);
      if (d is! Map) return;
      m = Map<String, dynamic>.from(d);
    } catch (_) {
      return;
    }
    switch (m['t']) {
      case 'queue':
        final had = control;
        _queue = m;
        if (m['toy'] is Map) _toy = Map<String, dynamic>.from(m['toy'] as Map);
        if (control && !had) {
          _heartbeat?.cancel();
          _heartbeat = Timer.periodic(const Duration(seconds: 2), (_) => _send({'t': 'hb'}));
        } else if (!control && had) {
          _heartbeat?.cancel();
          _heartbeat = null;
        }
        break;
      case 'toy':
        _toy = m['toy'] is Map ? Map<String, dynamic>.from(m['toy'] as Map) : null;
        break;
      case 'blocked':
        _blocked = true;
        _member = null;
        break;
    }
    _notify();
  }

  /// Into the queue. Null when it worked, else why not.
  Future<String?> join({String? name, required bool showName}) async {
    final r = await visitorService.joinToyQueue(publicId, name: name, showName: showName);
    if (!r.ok) return r.error ?? 'offline';
    _member = r.body['member'] as String?;
    _send({'t': 'claim', 'member': _member});
    return null;
  }

  void leave() {
    _send({'t': 'leave'});
    _member = null;
  }

  void _send(Map<String, dynamic> body) => _room?.send(jsonEncode(body));
  void _cmd(Map<String, dynamic> cmd) => _send({'t': 'cmd', 'cmd': cmd});

  void setLevel(int level) {
    _pendingLevel = level.clamp(0, 20);
    final last = _lastLevelSent;
    final now = DateTime.now();
    if (last == null || now.difference(last) >= const Duration(milliseconds: 100)) {
      _flushLevel();
    } else {
      _levelTrailing ??= Timer(const Duration(milliseconds: 100) - now.difference(last), _flushLevel);
    }
  }

  void _flushLevel() {
    _levelTrailing?.cancel();
    _levelTrailing = null;
    final level = _pendingLevel;
    if (level == null) return;
    _pendingLevel = null;
    _lastLevelSent = DateTime.now();
    _cmd({'t': 'level', 'v': level});
  }

  void playPattern(ToyPattern p, int strength) => _cmd({'t': 'pattern', 'p': p.name, 'v': strength});
  void setStrength(int strength) => _cmd({'t': 'strength', 'v': strength});
  void startMetronome(CadenceConfig c, {required int seconds, required int strength}) =>
      _cmd({'t': 'metronome', 'cfg': c.toJson(), 'secs': seconds, 'v': strength});
  void updateMetronome(CadenceConfig c) => _cmd({'t': 'metronomeUpdate', 'cfg': c.toJson()});
  void stop() {
    _levelTrailing?.cancel();
    _pendingLevel = null;
    _cmd({'t': 'stop'});
  }

  Future<void> close() async {
    _heartbeat?.cancel();
    _clock?.cancel();
    _levelTrailing?.cancel();
    // Leaving the screen gives up your place: the page you came from works
    // the same way once it is closed.
    if (_member != null) _send({'t': 'leave'});
    await _room?.close();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _heartbeat?.cancel();
    _clock?.cancel();
    _levelTrailing?.cancel();
    super.dispose();
  }
}
