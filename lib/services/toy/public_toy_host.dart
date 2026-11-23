import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/cadence_config.dart';
import '../../models/partner_contact.dart';
import '../partner_service.dart';
import '../push_service.dart';
import '../worker_socket_service.dart' show HubConnector;
import 'toy_player.dart';
import 'toy_remote.dart';
import 'toy_service.dart';

// ---------------------------------------------------------------------------
// Toy control from your public page.
//
// While it is switched on, visitors to your page (subtaskmanager.com/p/<id>)
// queue up and take turns steering your toy. The Worker's room for your
// profile keeps the queue and says whose turn it is; this device carries out
// only that person's commands, under a strength cap of your own, and stops
// the toy the moment they go quiet or their turn ends.
//
// It switches off whenever the app closes - never when the toy drops its
// Bluetooth connection, which happens often enough on its own.
//
// Paired partners talk to this device, not to the room, so they reach the
// queue through here: they join it like anyone else, unless you let them
// take over (which pauses the visitor's turn while they have it).
// ---------------------------------------------------------------------------

/// Where this device learns about the profile it is the player of.
abstract class PublicToyContext {
  /// Null while there is no public page yet.
  String? get profileId;
  String? get profileKey;

  /// Says when the profile appears, goes, or moves.
  Listenable? get changes;
}

/// One person in the queue, as the player sees them: real names always.
class PublicQueueMember {
  const PublicQueueMember({
    required this.ref,
    required this.name,
    required this.showName,
    required this.partner,
    required this.connected,
  });

  final String ref;
  final String? name;
  final bool showName;
  final bool partner;
  final bool connected;

  String get label => name ?? 'Anonymous';

  static PublicQueueMember fromJson(Map<String, dynamic> m) => PublicQueueMember(
        ref: m['ref'] as String? ?? '',
        name: m['name'] as String?,
        showName: m['showName'] == true,
        partner: m['partner'] == true,
        connected: m['connected'] != false,
      );
}

/// The turn under way.
class PublicTurn {
  const PublicTurn({
    required this.n,
    required this.member,
    required this.endsAt,
    this.graceEndsAt,
    required this.idleAt,
  });

  final int n;
  final PublicQueueMember member;
  final DateTime endsAt;
  final DateTime? graceEndsAt;
  final DateTime idleAt;
}

/// How long each person gets, to pick from.
const List<int> publicTurnChoices = [60, 120, 300, 600];

class PublicToyHost extends ChangeNotifier implements ToyPublicGate {
  PublicToyHost({
    ToyPlayer? player,
    ToyService? toy,
    HubConnector? connector,
    this.quietLimit = const Duration(seconds: 6),
  })  : _player = player ?? ToyPlayer.instance,
        _toyService = toy ?? ToyService.instance,
        _connector = connector;

  static final PublicToyHost instance = PublicToyHost();

  static const String turnKey = 'public_toy_turn_secs_v1';
  static const String keepKey = 'public_toy_keep_v1';
  static const String capKey = 'public_toy_cap_v1';
  static const String overrideKey = 'public_toy_partner_override_v1';
  static const String showToysKey = 'public_toy_show_toys_v1';
  static const String toysKey = 'public_toy_known_toys_v1';

  final ToyPlayer _player;
  final ToyService _toyService;
  final HubConnector? _connector;

  /// How long the visitor in control may go silent before the toy stops.
  final Duration quietLimit;

  PublicToyContext? _context;
  ToyRoomSocket? _room;
  String? _roomFor;
  bool _started = false;
  Timer? _watchdog;
  Timer? _toyDebounce;
  Timer? _clock;

  // Settings, kept between runs.
  int _turnSecs = 300;
  bool _keepWhenIdle = true;
  int _cap = 20;
  bool _partnerOverride = false;
  bool _showToys = false;
  final List<String> _toys = [];

  // This run only: switching it on never outlives the app.
  bool _live = false;
  bool _paused = false;

  // As the room last told it.
  bool _roomLive = false;
  String? _hold;
  PublicTurn? _turn;
  List<PublicQueueMember> _waiting = const [];

  /// The turn whose commands this device is carrying out.
  int? _steering;
  DateTime? _lastHeard;

  /// A partner of yours has taken over from the public, by your leave.
  String? _partnerHolding;

  bool get live => _live;
  bool get paused => _paused;
  int get turnSecs => _turnSecs;
  bool get keepWhenIdle => _keepWhenIdle;
  int get cap => _cap;
  bool get partnerOverride => _partnerOverride;
  bool get showToys => _showToys;
  List<String> get toys => List.unmodifiable(_toys);
  bool get hasProfile => (_context?.profileId ?? '').isNotEmpty;
  bool get connected => _room?.isConnected ?? false;
  PublicTurn? get turn => _turn;
  List<PublicQueueMember> get waiting => _waiting;
  String? get hold => _hold;

  /// A visitor (or partner, through the queue) is steering the toy now.
  bool get steering => _steering != null;

  Future<void> start(PublicToyContext context) async {
    _context = context;
    if (_started) return;
    _started = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _turnSecs = (prefs.getInt(turnKey) ?? 300).clamp(30, 3600);
      _keepWhenIdle = prefs.getBool(keepKey) ?? true;
      _cap = (prefs.getInt(capKey) ?? 20).clamp(1, 20);
      _partnerOverride = prefs.getBool(overrideKey) ?? false;
      _showToys = prefs.getBool(showToysKey) ?? false;
      _toys
        ..clear()
        ..addAll(prefs.getStringList(toysKey) ?? const []);
    } catch (_) {}
    context.changes?.addListener(_reconsider);
    _toyService.addListener(_onToyChanged);
    _player.addListener(_scheduleToy);
    _onToyChanged();
    _reconsider();
  }

  Future<void> stopService() async {
    _context?.changes?.removeListener(_reconsider);
    _toyService.removeListener(_onToyChanged);
    _player.removeListener(_scheduleToy);
    _started = false;
    _live = false;
    _release(stopToy: true);
    await _closeRoom();
  }

  // ---- Settings -----------------------------------------------------------

  /// Opens your toy to your page's visitors, or closes it.
  Future<void> setLive(bool on) async {
    if (on && !hasProfile) return;
    _live = on;
    if (!on) {
      _paused = false;
      _release(stopToy: true);
    }
    _reconsider();
    _sendConfig();
    notifyListeners();
  }

  Future<void> setTurnSecs(int secs) async {
    _turnSecs = secs.clamp(30, 3600);
    await _save();
    _sendConfig();
    notifyListeners();
  }

  Future<void> setKeepWhenIdle(bool keep) async {
    _keepWhenIdle = keep;
    await _save();
    _sendConfig();
    notifyListeners();
  }

  Future<void> setCap(int cap) async {
    _cap = cap.clamp(1, 20);
    if (_steering != null) _toyService.outputCap = _cap;
    await _save();
    notifyListeners();
  }

  Future<void> setPartnerOverride(bool on) async {
    _partnerOverride = on;
    await _save();
    notifyListeners();
  }

  Future<void> setShowToys(bool show) async {
    _showToys = show;
    await _save();
    _reconsider();
    _sendConfig();
    notifyListeners();
  }

  /// Stops the toy and the turn clock, keeping everyone in the queue.
  void setPaused(bool paused) {
    _paused = paused;
    if (paused) _release(stopToy: true);
    _sendConfig();
    notifyListeners();
  }

  /// Ends the turn under way; the next in line gets the controls.
  void skip() {
    _release(stopToy: true);
    _send({'t': 'skip'});
  }

  /// Out of the queue and kept out until the session ends.
  void block(PublicQueueMember m) {
    if (_turn?.member.ref == m.ref) _release(stopToy: true);
    _send({'t': 'block', 'ref': m.ref});
  }

  /// Out of the queue, free to join again.
  void removeFromQueue(PublicQueueMember m) {
    if (_turn?.member.ref == m.ref) _release(stopToy: true);
    _send({'t': 'remove', 'ref': m.ref});
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(turnKey, _turnSecs);
      await prefs.setBool(keepKey, _keepWhenIdle);
      await prefs.setInt(capKey, _cap);
      await prefs.setBool(overrideKey, _partnerOverride);
      await prefs.setBool(showToysKey, _showToys);
      await prefs.setStringList(toysKey, _toys);
    } catch (_) {}
  }

  // ---- Partners (from ToyRemoteHost) --------------------------------------

  static String partnerRef(String code) => 'p_${code.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '')}';

  /// Whether a partner's commands may go to the toy right now - the second
  /// half of the decision ToyRemoteHost makes about partners.
  @override
  bool partnerMayControl(PartnerContact partner) {
    if (!_live) return true;
    if (_paused) return false;
    if (_partnerOverride) return true;
    final t = _turn;
    return t != null && t.member.partner && t.member.ref == partnerRef(PartnerService.normalizeCode(partner.pairingCode));
  }

  /// A partner is steering: by override, the visitor's turn waits.
  @override
  void partnerSteering(PartnerContact partner) {
    if (!_live) return;
    final ref = partnerRef(PartnerService.normalizeCode(partner.pairingCode));
    final t = _turn;
    if (t != null && t.member.partner && t.member.ref == ref) {
      _send({'t': 'pinput', 'ref': ref});
      return;
    }
    if (_partnerOverride && _partnerHolding == null) {
      _partnerHolding = ref;
      if (_steering != null) _release(stopToy: false);
      _send({'t': 'hold', 'on': true});
      notifyListeners();
    }
  }

  /// The partner who took over let go.
  @override
  void partnerReleased() {
    if (_partnerHolding == null) return;
    _partnerHolding = null;
    _send({'t': 'hold', 'on': false});
    notifyListeners();
  }

  @override
  void partnerJoin(PartnerContact partner, {required bool showName}) {
    if (!_live) return;
    _send({
      't': 'pjoin',
      'ref': partnerRef(PartnerService.normalizeCode(partner.pairingCode)),
      'name': partner.displayName,
      'showName': showName,
    });
  }

  @override
  void partnerLeave(PartnerContact partner) {
    if (!_live) return;
    _send({'t': 'pleave', 'ref': partnerRef(PartnerService.normalizeCode(partner.pairingCode))});
  }

  /// What a partner's panel shows about the public queue - names only where
  /// people chose to show them, as on the page.
  @override
  Map<String, dynamic>? partnerView(PartnerContact partner) {
    if (!_live) return null;
    final ref = partnerRef(PartnerService.normalizeCode(partner.pairingCode));
    final t = _turn;
    final place = _waiting.indexWhere((m) => m.ref == ref);
    String? shown(PublicQueueMember m) => m.showName ? m.name : null;
    return {
      'override': _partnerOverride,
      'paused': _paused || _hold == 'owner',
      'turn': t == null
          ? null
          : {
              'name': shown(t.member),
              'you': t.member.ref == ref,
              'endsAt': t.endsAt.millisecondsSinceEpoch,
              'graceEndsAt': t.graceEndsAt?.millisecondsSinceEpoch,
            },
      'waiting': [
        for (final m in _waiting) {'name': shown(m), 'you': m.ref == ref},
      ],
      'position': place >= 0 ? place + 1 : null,
      'yourTurn': t != null && t.member.ref == ref,
    };
  }

  // ---- The room -----------------------------------------------------------

  void _onToyChanged() {
    final name = _toyService.connectedToy?.name ?? _toyService.rememberedToyName;
    if (name != null && name.isNotEmpty && !_toys.contains(name)) {
      _toys.insert(0, name);
      if (_toys.length > 10) _toys.removeLast();
      _save();
      _sendConfig();
    }
    if (!_toyService.isConnected && _steering != null) {
      // The visitor keeps their turn; nothing reaches a toy that isn't there.
      _toyService.outputCap = null;
    }
    _scheduleToy();
  }

  /// Joins the room while there is something to show, leaves it otherwise.
  void _reconsider() {
    final id = _context?.profileId;
    final key = _context?.profileKey;
    final wanted = id != null && id.isNotEmpty && key != null && key.isNotEmpty && (_live || _showToys);
    if (!wanted || _roomFor != id) {
      if (_room != null) _closeRoom();
      if (id == null || id.isEmpty) _live = false;
    }
    if (wanted && _room == null) _openRoom(id, key);
  }

  void _openRoom(String profileId, String key) {
    final url = Uri.parse('${PushService.workerBaseUrl}/profile/$profileId/toy').replace(scheme: 'wss');
    _roomFor = profileId;
    _room = ToyRoomSocket(
      topic: profileId,
      role: 'owner',
      url: url,
      headers: {'X-Profile-Key': key},
      connector: _connector,
      onFrame: _onFrame,
      onConnectedChanged: (connected) {
        if (connected) {
          _send({'t': 'hello'});
          _sendConfig();
          _sendToyNow();
        } else {
          // Nobody's turn can be trusted without the room.
          _release(stopToy: true);
        }
        notifyListeners();
      },
    );
    _room!.open();
    _watchdog?.cancel();
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) => _checkQuiet());
    _clock?.cancel();
    // The time left on a turn, counting down in the panel.
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_turn != null) notifyListeners();
    });
  }

  Future<void> _closeRoom() async {
    _watchdog?.cancel();
    _clock?.cancel();
    final room = _room;
    _room = null;
    _roomFor = null;
    _turn = null;
    _waiting = const [];
    _roomLive = false;
    _release(stopToy: true);
    await room?.close();
  }

  void _sendConfig() {
    if (_room == null) return;
    _send({
      't': 'config',
      'live': _live,
      'paused': _paused,
      'settings': {'turnSecs': _turnSecs, 'keepWhenIdle': _keepWhenIdle},
      'showToys': _showToys,
      'toys': _toys,
    });
  }

  void _scheduleToy() {
    if (_room == null || _toyDebounce != null) return;
    // At most four a second, however busy the toy is.
    _toyDebounce = Timer(const Duration(milliseconds: 250), () {
      _toyDebounce = null;
      _sendToyNow();
    });
  }

  void _sendToyNow() {
    final toy = _toyService.connectedToy;
    _send({
      't': 'toy',
      'toy': toy == null
          ? null
          : {
              'name': toy.name,
              // The rest only while visitors can see it working.
              if (_live) ...{
                'battery': toy.batteryLevel,
                'activity': _player.activity.name,
                'level': _player.level,
                'pattern': _player.pattern?.name,
                'strength': _player.strength,
                'bpm': _player.currentBpm,
                'speed': _toyService.currentSpeed,
                'cap': _cap,
              },
            },
    });
  }

  void _send(Map<String, dynamic> body) => _room?.send(jsonEncode(body));

  @visibleForTesting
  void handleFrame(String frame) => _onFrame(frame);

  void _onFrame(String frame) {
    Map<String, dynamic> body;
    try {
      final decoded = jsonDecode(frame);
      if (decoded is! Map) return;
      body = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    switch (body['t']) {
      case 'queue':
        _onQueue(body);
        break;
      case 'hb':
        if (_steering != null && body['n'] == _steering) _lastHeard = DateTime.now();
        break;
      case 'cmd':
        _onCommand(body);
        break;
    }
  }

  void _onQueue(Map<String, dynamic> body) {
    _roomLive = body['live'] == true;
    _hold = body['hold'] as String?;
    final t = body['turn'];
    DateTime at(Object? ms) => DateTime.fromMillisecondsSinceEpoch((ms as num?)?.toInt() ?? 0);
    _turn = t is Map
        ? PublicTurn(
            n: (t['n'] as num?)?.toInt() ?? 0,
            member: PublicQueueMember.fromJson(Map<String, dynamic>.from(t)),
            endsAt: at(t['endsAt']),
            graceEndsAt: t['graceEndsAt'] == null ? null : at(t['graceEndsAt']),
            idleAt: at(t['idleAt']),
          )
        : null;
    _waiting = ((body['waiting'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => PublicQueueMember.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    // The room ended the session (the app was away too long): so does this.
    if (!_roomLive && _live && _room?.isConnected == true && body['live'] == false && _sawLive) {
      _live = false;
      _paused = false;
    }
    if (_roomLive) _sawLive = true;
    if (!_roomLive) _sawLive = false;

    final current = _turn;
    if (_steering != null &&
        (current == null || current.n != _steering || !current.member.connected || current.member.partner || _hold != null)) {
      _release(stopToy: true);
    }
    notifyListeners();
  }

  bool _sawLive = false;

  void _onCommand(Map<String, dynamic> body) {
    final n = (body['n'] as num?)?.toInt();
    final cmd = body['cmd'];
    final t = _turn;
    if (!_live || _paused || _hold != null || _partnerHolding != null) return;
    if (n == null || t == null || t.n != n || t.member.partner || cmd is! Map) return;
    if (!_toyService.isConnected) return;
    if (_steering != n) {
      _steering = n;
      notifyListeners();
    }
    _lastHeard = DateTime.now();
    _toyService.outputCap = _cap;
    final command = Map<String, dynamic>.from(cmd);
    if (command['t'] == 'metronome' || command['t'] == 'metronomeUpdate') {
      final cfg = command['cfg'];
      if (cfg is! Map) return;
      command['cfg'] = safeMetronome(Map<String, dynamic>.from(cfg)).toJson();
    }
    applyToyCommand(_player, command);
    _scheduleToy();
  }

  /// A visitor's metronome, within sensible bounds - and silent on this
  /// device: strangers don't get to make it click.
  static CadenceConfig safeMetronome(Map<String, dynamic> raw) {
    final c = CadenceConfig.fromJson(raw);
    final lo = c.minBpm.clamp(20, 240);
    final hi = c.maxBpm.clamp(lo, 240);
    return c.copyWith(
      bpm: c.bpm.clamp(20, 240),
      minBpm: lo,
      maxBpm: hi,
      waveCount: c.waveCount.clamp(1, 10),
      randomIntervalSeconds: c.randomIntervalSeconds.clamp(2, 120),
      enableAudio: false,
      enableHaptics: false,
      enableVisual: false,
      enableToy: true,
    );
  }

  void _checkQuiet() {
    final heard = _lastHeard;
    if (_steering != null && heard != null && DateTime.now().difference(heard) > quietLimit) {
      _release(stopToy: true);
    }
  }

  void _release({required bool stopToy}) {
    final had = _steering != null;
    _steering = null;
    _lastHeard = null;
    if (!had) return;
    _toyService.outputCap = null;
    if (stopToy) _player.stop();
    _scheduleToy();
    notifyListeners();
  }

  @override
  void dispose() {
    _watchdog?.cancel();
    _clock?.cancel();
    _toyDebounce?.cancel();
    super.dispose();
  }
}
